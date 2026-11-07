#!/bin/bash
# Context Guard v3.0 — SessionStart Handler
# Cleans per-session state for fresh session. Detects post-compaction resume
# and checks state_saved verification file to branch between good recovery
# and degraded recovery. Auto-cleans stale session dirs.

# ── Path resolution ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# State lives OUTSIDE the plugin directory so plugin updates keep it (v3.8).
# shellcheck source=../hooks/state_dir.sh
. "${PLUGIN_ROOT}/hooks/state_dir.sh"
cg_migrate_legacy_state
mkdir -p "$STATE_DIR"

INPUT=$(cat)

# ── Extract session_id for per-session state isolation ──
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"
mkdir -p "$SESSION_DIR"

# ── Detect source before cleanup (compact check needs state_saved) ──
SOURCE=$(echo "$INPUT" | jq -r '.source // "startup"' 2>/dev/null)
SOURCE=${SOURCE:-startup}

# ── Clean escalation state files ──
# On a compact resume there is nothing left to clean: PreCompact already removed
# level/notified/velocity/deesc, and the tier is re-derived by the next status
# line render. On a fresh startup clear any leftovers here.
if [ "$SOURCE" != "compact" ]; then
    rm -f "${SESSION_DIR}/level"
    rm -f "${SESSION_DIR}/notified"
fi
# Always clean velocity on compact (velocity samples are invalid after compaction)
rm -f "${SESSION_DIR}/velocity"
# A pending de-escalation is measured against pre-compaction readings; those are
# meaningless once the window is rebuilt, so never carry the counter across.
rm -f "${SESSION_DIR}/deesc"

# ── Clean legacy flat state files (backward compat on first run after upgrade) ──
rm -f "${STATE_DIR}/level"
rm -f "${STATE_DIR}/notified"
rm -f "${STATE_DIR}/velocity"
rm -f "${STATE_DIR}/raw"

# ── Auto-clean stale session dirs (>24h old) ──
if [ -d "${STATE_DIR}/sessions" ]; then
    find "${STATE_DIR}/sessions" -maxdepth 1 -type d -mmin +1440 -not -path "${STATE_DIR}/sessions" -exec rm -rf {} \; 2>/dev/null
fi

# ── Retention: warnings.log and telemetry grew without bound ──
# Session dirs were already pruned above, but warnings.log and state/telemetry/
# were never touched, so both grew to hundreds of kilobytes and hundreds of
# files over a few weeks of use. Housekeeping runs here because SessionStart fires once per session —
# cheap, and off the per-tool-call hot path.
# compaction.log is deliberately EXEMPT: it is the dynamic-threshold learning
# corpus and statusline.sh reads its last N entries on every render.
CONFIG="${PLUGIN_ROOT}/plugin.json"
WARN_MAX_BYTES=1048576
TELEMETRY_MAX_AGE_DAYS=7
if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
    CFG_BYTES=$(jq -r '.configuration.retention.warnings_log_max_bytes // empty' "$CONFIG" 2>/dev/null)
    CFG_DAYS=$(jq -r '.configuration.retention.telemetry_max_age_days // empty' "$CONFIG" 2>/dev/null)
    [ -n "$CFG_BYTES" ] && [ "$CFG_BYTES" -gt 0 ] 2>/dev/null && WARN_MAX_BYTES=$CFG_BYTES
    [ -n "$CFG_DAYS" ] && [ "$CFG_DAYS" -gt 0 ] 2>/dev/null && TELEMETRY_MAX_AGE_DAYS=$CFG_DAYS
fi

# Rotate the append-only logs at the size cap, keeping ONE previous generation.
# compaction-skipped.log is the audit trail for compactions rejected as non-auto
# samples; it grows on the same events warnings.log does, so it needs the same
# bound. compaction.log is NOT in this list — see the note above.
for LOG_NAME in warnings.log compaction-skipped.log; do
    LOG_PATH="${STATE_DIR}/${LOG_NAME}"
    [ -f "$LOG_PATH" ] || continue
    LOG_SIZE=$(wc -c < "$LOG_PATH" 2>/dev/null | tr -d ' ')
    if [ -n "$LOG_SIZE" ] && [ "$LOG_SIZE" -gt "$WARN_MAX_BYTES" ] 2>/dev/null; then
        mv -f "$LOG_PATH" "${LOG_PATH}.1" 2>/dev/null
        : > "$LOG_PATH"
    fi
done

# Telemetry events are one small JSON per session; drop the aged-out ones.
if [ -d "${STATE_DIR}/telemetry" ]; then
    find "${STATE_DIR}/telemetry" -maxdepth 1 -type f -name '*.json' \
        -mtime "+${TELEMETRY_MAX_AGE_DAYS}" -delete 2>/dev/null
fi

# ── Recovery instruction emitter ──
# v3.2: these are instructions FOR THE MODEL, so they must ride
# hookSpecificOutput.additionalContext ("Text injected into model context").
# v3.1 sent them as systemMessage only, which the Claude Code hook reference
# defines as "Display a message to the user" — the model never received the
# resume directive, so post-compaction recovery silently did nothing.
# systemMessage is kept so the user still sees that recovery kicked in.
emit_resume() { # $1 = message
    jq -cn --arg m "$1" '{
        systemMessage: $m,
        hookSpecificOutput: {
            hookEventName: "SessionStart",
            additionalContext: $m
        }
    }'
}

# ── Post-compaction resume ──
if [ "$SOURCE" = "compact" ]; then
    if [ -f "${SESSION_DIR}/state_saved" ]; then
        # Good recovery — state was confirmed saved
        rm -f "${SESSION_DIR}/state_saved"
        emit_resume "SESSION RESUMED AFTER COMPACTION. You previously saved investigation state before compacting. IMMEDIATELY: (1) Use memory_scratch(operation='read', key='session-state') to retrieve your saved progress — if memory_scratch is unavailable, read the fallback file ${SESSION_DIR}/session-state.md instead. (2) Briefly tell the user what you were working on and where you left off. (3) Resume the task from where you stopped. Do NOT ask the user to re-explain — your saved state has everything."
    else
        # Degraded recovery — state_saved was never confirmed
        emit_resume "SESSION RESUMED AFTER COMPACTION — WARNING: State save was NOT confirmed before compaction. Recovery may be incomplete. IMMEDIATELY: (1) Try memory_scratch(operation='read', key='session-state') anyway — or read the fallback file ${SESSION_DIR}/session-state.md if it exists; the save may have happened without confirmation. (2) If nothing found and a memory search tool is available, search it for recent session context. (3) Ask the user: 'I just resumed after compaction but my saved state may be incomplete. Can you remind me what we were working on and where we left off?' (4) Do NOT pretend you remember — be honest about the gap."
    fi
else
    # Fresh session — clean state_saved (only for non-compact starts)
    rm -f "${SESSION_DIR}/state_saved"
fi

exit 0
