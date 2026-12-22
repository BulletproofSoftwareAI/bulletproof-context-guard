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
# A subagent that was compacted resumes from its own summary; the saved state
# belongs to the main thread and must stay in place for it.
if cg_in_subagent "$INPUT"; then exit 0; fi

# ── Extract session_id for per-session state isolation ──
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_ID=${SESSION_ID:-unknown}
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"
mkdir -p "$SESSION_DIR"

cg_adopt_session "$SESSION_DIR"

# ── Detect source before cleanup (compact check needs state_saved) ──
SOURCE=$(echo "$INPUT" | jq -r '.source // "startup"' 2>/dev/null)
SOURCE=${SOURCE:-startup}

# ── Clean escalation state files ──
# Also after a compaction: a status line render with the old figures may have
# come between PreCompact and here. The next render derives the tier again.
rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified" "${SESSION_DIR}/l4_call" "${SESSION_DIR}/l4_reminded" "${SESSION_DIR}/saved_call"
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
# Kept: a directory with any file touched in the last 24h (the directory time
# alone does not show use), and a saved state for 14 days, for a session that is
# left open over a weekend.
if [ -d "${STATE_DIR}/sessions" ]; then
    find "${STATE_DIR}/sessions" -maxdepth 1 -type d -mmin +1440 -not -path "${STATE_DIR}/sessions" -not -path "$SESSION_DIR" \
        ! -exec sh -c '[ -n "$(find "$1" -type f \( -mmin -1440 -o -name "session-state*.md" -mtime -14 \) 2>/dev/null | head -1)" ]' sh {} \; \
        -exec rm -rf {} \; 2>/dev/null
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
emit_resume() { # $1 = message, $2 = trigger
    cg_log "$SESSION_ID" "$SESSION_DIR" 0 "$2" "${#1}" ""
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
    # Normally PreCompact has closed the cycle; if it did not run, do it here.
    [ -s "${SESSION_DIR}/session-state.md" ] && cg_close_cycle "$SESSION_DIR"
    WHERE=""
    if [ -s "${SESSION_DIR}/session-state.resume.md" ]; then
        WHERE="Read ${SESSION_DIR}/session-state.resume.md first"
        : > "${SESSION_DIR}/resumed"
    elif [ -f "${SESSION_DIR}/state_saved" ]; then
        # Saved up to 3.9 under one memory_scratch key that all sessions shared.
        # Read once; the marker is gone afterwards.
        WHERE="Your state was saved with memory_scratch, key session-state; read it first and ignore it if it is about another session's task"
        [ -s "${SESSION_DIR}/session-state.prev.md" ] && WHERE="${WHERE} (if it is not there: ${SESSION_DIR}/session-state.prev.md)"
    fi
    rm -f "${SESSION_DIR}/state_saved"
    if [ -n "$WHERE" ]; then
        emit_resume "Context was compacted. ${WHERE}; where it differs from the summary, the summary is newer. Then continue the task where you left off. Do not ask the user to explain it again." resume
    else
        OLDER=""
        [ -s "${SESSION_DIR}/session-state.prev.md" ] && OLDER=" An older state, from before an earlier compaction, is in ${SESSION_DIR}/session-state.prev.md."
        emit_resume "Context was compacted and no state was saved before it. Continue from the summary.${OLDER} Do not guess what is missing: look it up, and ask the user only for what you cannot find." resume-unsaved
    fi
else
    # Fresh session — clean state_saved (only for non-compact starts)
    rm -f "${SESSION_DIR}/state_saved"
    # /clear starts over: the state of the conversation before it is not this one's.
    if [ "$SOURCE" = "clear" ] && [ -s "${SESSION_DIR}/session-state.md" ]; then
        mv -f "${SESSION_DIR}/session-state.md" "${SESSION_DIR}/session-state.prev.md"
    fi
fi

exit 0
