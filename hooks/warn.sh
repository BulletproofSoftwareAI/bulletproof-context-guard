#!/bin/bash
# Context Guard v3.7 — PreToolUse Warnings (compaction-friendly)
# 4-tier actionable warnings calibrated to auto-compaction threshold.
# L1-L3 fire ONCE per escalation. L4 additionally emits a persistent reminder
# on every other tool use.
#
# v3.7 — THE GUARD WAS PREVENTING THE COMPACTION IT MEASURES AGAINST.
# L2 said "pause for user input", L3 said "then stop / suggest continuing in a
# new session", L4 said "do NOT start anything new / then stop" and hard-DENIED
# Task dispatch. The model complied, the session ended, and auto-compaction never
# got the chance to fire: warnings.log showed many sessions reaching L3/L4 while
# compaction.log recorded only a handful of compactions over the same period. In
# use this looked like "autocompact never happens, I just get told to start a
# new session" — and diagnosing it from compaction.log alone hides the cause,
# because that log undercounts by construction.
# Every tier now says CONTINUE WORKING. Compaction is the designed handoff:
# session_start.sh already detects source=compact and replays the memory_scratch
# 'session-state' key, so running INTO compaction loses nothing. The state-save
# instructions are kept precisely because they are what makes that handoff good.
# The L4 Task deny is relaxed to a warning — denying delegation at the moment
# delegation best conserves context was backwards once compaction became welcome.
#
# v3.1 fix: the NEW-ESCALATION announcement now runs BEFORE the silence gate, so
# L3/L4 are no longer swallowed (the v3.0 regression: warnings.log held only
# tier=1/tier=2 because `notified >= 3` returned early before the level flag was read).
#
# v3.2 fix — THE WARNINGS NEVER REACHED THE MODEL. Per the Claude Code hook
# reference:
#   `systemMessage` - Display a message to the user (all hooks)
#   `additionalContext` - Text injected into model context
#   `decision` - "block" ... (deprecated for PreToolUse, use
#                hookSpecificOutput.permissionDecision instead)
# v3.1 emitted ONLY `systemMessage`, so every tier fired, logged telemetry, and
# changed nothing: the model never saw a single instruction and kept burning
# context at the same rate. The L4 subagent block used the deprecated top-level
# `decision:"block"`, so Task dispatch was not reliably denied either.
# Every warning now carries hookSpecificOutput.additionalContext (model-facing)
# alongside systemMessage (user-facing), and the L4 block uses
# permissionDecision:"deny".
#
# v3.2 also fixes the window label: warn.sh read context_window_size straight
# from the raw payload (the MODEL window, 1M) while the tiers are computed
# against the effective auto-compact window (500K), so every log line and every
# warning was stamped "(1M window)" for a 500K alarm. It now prefers the
# `effective` file statusline publishes, gated on the same token fingerprint
# pre_compact.sh uses so a stale file can't override a fresher reading.
#
# All warnings logged to warnings.log with tier and trigger type.
# Fast path: no session dir or no flag file = exit without emitting a warning.

# ── Path resolution ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# State lives OUTSIDE the plugin directory so plugin updates keep it (v3.8).
# shellcheck source=../hooks/state_dir.sh
. "${PLUGIN_ROOT}/hooks/state_dir.sh"

# ── Warning logger + telemetry emitter ──
log_warning() {
    local tier="$1"
    local trigger="$2"
    local session="$3"
    local model="$4"
    printf '[%s] [%s] tier=%s trigger=%s model=%s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$session" "$tier" "$trigger" "$model" \
        >> "${STATE_DIR}/warnings.log"

    # Emit a structured telemetry event for downstream consumers
    local TELEMETRY_DIR="${STATE_DIR}/telemetry"
    mkdir -p "$TELEMETRY_DIR"
    printf '{"type":"context_warning","session_id":"%s","timestamp":"%s","tier":%s,"trigger":"%s","model":"%s"}\n' \
        "$session" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$tier" "$trigger" "$model" \
        > "${TELEMETRY_DIR}/${session}-warning.json"
}

# ── JSON emitters ──
# Built with jq rather than printf: the message bodies carry quotes, percent
# signs and non-ASCII (≤, —) that a printf format string escapes badly.
# emit_warn  → advisory. systemMessage reaches the user, additionalContext
#              reaches the MODEL (this is the half v3.1 was missing).
# v3.7 removed emit_deny along with its only caller, the L4 Task hard-block.
# This hook no longer refuses any tool — it is advisory end to end. If a future
# tier needs to refuse, the supported shape for PreToolUse is
# hookSpecificOutput.permissionDecision:"deny" + permissionDecisionReason (the
# deprecated top-level decision:"block" does not work); see v3.6 in git history.
emit_warn() {
    local tier="$1" trigger="$2" msg="$3"
    log_warning "$tier" "$trigger" "$SESSION_ID" "$MODEL_CTX"
    jq -cn --arg m "$msg" '{
        systemMessage: $m,
        hookSpecificOutput: {
            hookEventName: "PreToolUse",
            additionalContext: $m
        }
    }'
}


# ── Extract session_id from stdin ──
INPUT=$(cat)
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"

# ── Tool being gated (L4 warns on subagent dispatch — Agent/Task; nothing is refused) ──
TOOL_NAME=$(echo "$INPUT" | jq -r '.tool_name // ""' 2>/dev/null)

# ── Read model and window info from last statusline raw dump ──
# The tiers are computed against the EFFECTIVE auto-compact window, so the label
# must report that window, not the model window the raw payload advertises.
MODEL_DISPLAY="unknown"
WINDOW_LABEL="unknown"
if [ -f "${SESSION_DIR}/raw" ]; then
    MODEL_DISPLAY=$(jq -r '.model.display_name // "unknown"' < "${SESSION_DIR}/raw" 2>/dev/null)
    WINDOW_SIZE=$(jq -r '.context_window.context_window_size // -1' < "${SESSION_DIR}/raw" 2>/dev/null)

    # Prefer statusline's rebased effective window, fingerprint-gated on the
    # token count so an effective file from an earlier turn is ignored.
    if [ -f "${SESSION_DIR}/effective" ]; then
        RAW_TOKENS=$(jq -r '((.context_window.total_input_tokens // 0) + (.context_window.total_output_tokens // 0))' < "${SESSION_DIR}/raw" 2>/dev/null)
        EFF_TOKENS=$(jq -r '.tokens // -1' < "${SESSION_DIR}/effective" 2>/dev/null)
        if [ -n "$RAW_TOKENS" ] && [ "$EFF_TOKENS" = "$RAW_TOKENS" ] 2>/dev/null; then
            EFF_WINDOW=$(jq -r '.effective_window // empty' < "${SESSION_DIR}/effective" 2>/dev/null)
            [ -n "$EFF_WINDOW" ] && [ "$EFF_WINDOW" -gt 0 ] 2>/dev/null && WINDOW_SIZE="$EFF_WINDOW"
        fi
    fi

    if [ "$WINDOW_SIZE" != "-1" ] && [ "$WINDOW_SIZE" -gt 0 ] 2>/dev/null; then
        if [ "$WINDOW_SIZE" -ge 1000000 ]; then
            WINDOW_LABEL="$((WINDOW_SIZE / 1000000))M"
        elif [ "$WINDOW_SIZE" -ge 1000 ]; then
            WINDOW_LABEL="$((WINDOW_SIZE / 1000))K"
        else
            WINDOW_LABEL="${WINDOW_SIZE}"
        fi
    fi
fi
MODEL_CTX="${MODEL_DISPLAY} (${WINDOW_LABEL} window)"

# If session dir doesn't exist yet (first tool use before statusline runs), allow
[ ! -d "$SESSION_DIR" ] && echo '{}' && exit 0

# ── Tier distances quoted in the messages ──
# Read from plugin.json exactly as statusline.sh does, so a tuned
# level_N_distance is what the warning states. Loaded only on the paths that
# emit a message, keeping the silent fast path free of the extra jq call.
L1_DIST=30; L2_DIST=15; L3_DIST=7; L4_DIST=3
load_distances() {
    local cfg="${PLUGIN_ROOT}/plugin.json" vals d1 d2 d3 d4
    [ -f "$cfg" ] && command -v jq >/dev/null 2>&1 || return 0
    vals=$(jq -r '.configuration.thresholds | [.level_1_distance // 30, .level_2_distance // 15, .level_3_distance // 7, .level_4_distance // 3] | map(tostring) | join(" ")' "$cfg" 2>/dev/null) || return 0
    read -r d1 d2 d3 d4 <<< "$vals"
    case "$d1" in ''|*[!0-9]*) ;; *) L1_DIST=$d1 ;; esac
    case "$d2" in ''|*[!0-9]*) ;; *) L2_DIST=$d2 ;; esac
    case "$d3" in ''|*[!0-9]*) ;; *) L3_DIST=$d3 ;; esac
    case "$d4" in ''|*[!0-9]*) ;; *) L4_DIST=$d4 ;; esac
}

# ── Current escalation high-water mark (set by statusline on each new tier) ──
CURRENT_NOTIFIED=0
[ -f "${SESSION_DIR}/notified" ] && CURRENT_NOTIFIED=$(cat "${SESSION_DIR}/notified" 2>/dev/null)
CURRENT_NOTIFIED=${CURRENT_NOTIFIED:-0}

# ── A. NEW-ESCALATION announcement (one-shot per tier) ──
# statusline writes a `level` flag whenever context crosses into a higher tier.
# This is consumed FIRST — before any persistent/silence gate — so the L3/L4
# announcements are never swallowed.
if [ -f "${SESSION_DIR}/level" ]; then
    LEVEL=$(cat "${SESSION_DIR}/level" 2>/dev/null)
    rm -f "${SESSION_DIR}/level"
    load_distances
    case "$LEVEL" in
        1)
            emit_warn 1 "new-escalation" \
"CONTEXT GUARD [≤${L1_DIST}% to compaction] [${MODEL_CTX}]: Approaching compaction zone. Optimize remaining usage: (1) Delegate research and exploration to subagents (Agent tool) — use haiku model for simple lookups. (2) Use offset/limit params on Read tool for large files. (3) Use head_limit on Grep to cap results. (4) Summarize findings instead of quoting full output. Continue working normally but be efficient. Do NOT mention context limits to the user."
            ;;
        2)
            emit_warn 2 "new-escalation" \
"CONTEXT GUARD [≤${L2_DIST}% to compaction] [${MODEL_CTX}]: Getting close. All Level 1 strategies apply PLUS: (1) SILENTLY save session state via memory_scratch (key: 'session-state', content: current task, key findings, next steps, important paths/values) — or, if the memory_scratch tool is not available, Write the same state to ${SESSION_DIR}/session-state.md. (2) After saving, confirm by running: echo saved > ${SESSION_DIR}/state_saved (3) Summarize, do not quote. (4) Keep responses to essential information only. CONTINUE WORKING NORMALLY — do NOT pause, do NOT hand back to the user, and do NOT suggest a new session. Do NOT mention context limits to the user."
            ;;
        3)
            emit_warn 3 "new-escalation" \
"CONTEXT GUARD [≤${L3_DIST}% to compaction] [${MODEL_CTX}]: Context nearly full. SILENTLY save final state via memory_scratch (key: 'session-state', content: task, all findings, exact resume steps) — or, if the memory_scratch tool is not available, Write the same state to ${SESSION_DIR}/session-state.md. After saving, confirm by running: echo saved > ${SESSION_DIR}/state_saved. Then CONTINUE WORKING NORMALLY. Auto-compaction will fire on its own and this session resumes automatically from the state you just saved — that handoff is the designed path. Do NOT stop, do NOT wind down, and do NOT suggest starting a new session. Do NOT mention context limits to the user."
            ;;
        4)
            emit_warn 4 "new-escalation" \
"CONTEXT GUARD [≤${L4_DIST}% to compaction] [${MODEL_CTX}]: Auto-compaction is imminent and is the EXPECTED, DESIRED outcome — it is not a failure and not something to avoid. If you have NOT already saved state, do it NOW: memory_scratch(operation='write', key='session-state', content=<your state>) — or, if the memory_scratch tool is not available, Write the same state to ${SESSION_DIR}/session-state.md. After saving, confirm by running: echo saved > ${SESSION_DIR}/state_saved. Then CARRY ON with the task. Compaction will fire and the session resumes automatically from your saved state. Do NOT stop, do NOT wind down, and do NOT suggest starting a new session. Do NOT mention context limits to the user."
            ;;
        *)
            echo '{}'
            ;;
    esac
    exit 0
fi

# ── B. No new escalation pending. L4 EMERGENCY persistent enforcement. ──
# Persistent behavior is scoped to L4 ONLY — the flooding concern that justifies
# silence at L1-L3 does not apply to the single most critical tier.
if [ "$CURRENT_NOTIFIED" -ge 4 ]; then
    load_distances
    # Subagent dispatch is ALLOWED at L4 (v3.7 — was a hard deny through v3.6).
    # The old block existed to stop a returning subagent from tipping the thread
    # into auto-compaction. Compaction is now the intended handoff, not a failure
    # to avoid, so the tradeoff inverted: denying Task stranded the orchestrator
    # at the exact moment delegation is most valuable for saving context.
    # Dispatch is warned, not refused.
    # v3.8: Claude Code renamed the subagent tool from "Task" to "Agent"; the
    # v3.7 check matched only "Task", so the dispatch warning never fired on
    # current builds. Match both names; older builds still send Task.
    if [ "$TOOL_NAME" = "Task" ] || [ "$TOOL_NAME" = "Agent" ]; then
        emit_warn 4 "task-dispatch-at-l4" \
"CONTEXT GUARD [≤${L4_DIST}% to compaction — ${MODEL_CTX}]: Subagent dispatch is ALLOWED, but this subagent's full output returns into this thread and will likely trigger auto-compaction. That is acceptable — compaction resumes the session automatically. Keep the subagent's return SMALL: ask for a short cited conclusion, not file dumps. Save state first via memory_scratch (key: session-state) — or, if the memory_scratch tool is not available, Write the same state to ${SESSION_DIR}/session-state.md if you have not, then confirm with: echo saved > ${SESSION_DIR}/state_saved. Do NOT mention context limits unless asked."
        exit 0
    fi
    # Persistent reminder on every other tool use at L4.
    emit_warn 4 "persistent-reminder" \
"CONTEXT GUARD [≤${L4_DIST}% to compaction — ${MODEL_CTX}]: Auto-compaction is imminent and is the expected handoff. If state is not already saved, save it NOW via memory_scratch — or, if the memory_scratch tool is not available, Write the same state to ${SESSION_DIR}/session-state.md, then run: echo saved > ${SESSION_DIR}/state_saved. Then CONTINUE the task normally — do NOT stop, do NOT wind down, and do NOT suggest starting a new session. Do NOT mention context limits to the user."
    exit 0
fi

# ── C. L1-L3 with no pending escalation → stay quiet (avoid UI flood). ──
echo '{}'
exit 0
