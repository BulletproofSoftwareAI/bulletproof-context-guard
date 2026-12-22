#!/bin/bash
# Context Guard v3.0 — PreCompact Handler
# Reads last remaining_percentage from statusline's raw JSON dump,
# logs remaining=NN to compaction.log, then cleans per-session state.

# ── Path resolution ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# State lives OUTSIDE the plugin directory so plugin updates keep it (v3.8).
# shellcheck source=../hooks/state_dir.sh
. "${PLUGIN_ROOT}/hooks/state_dir.sh"

# ── Max remaining% that still counts as a real AUTO-compaction sample ──
# Manual/early /compact events (high remaining) must NOT feed the dynamic
# threshold or they inflate it and cause false escalations (see statusline.sh §2a).
CONFIG="${PLUGIN_ROOT}/plugin.json"
MAX_SAMPLE=30
if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
    CFG_MAX=$(jq -r '.configuration.dynamic_threshold.max_sample_remaining // 30' "$CONFIG" 2>/dev/null)
    [ -n "$CFG_MAX" ] && [ "$CFG_MAX" -gt 0 ] 2>/dev/null && MAX_SAMPLE=$CFG_MAX
fi

# ── Extract session_id for per-session state isolation ──
INPUT=$(cat)
# A subagent's compaction says nothing about the main thread: it must not clear
# the main thread's levels or feed the threshold with the main thread's figures.
if cg_in_subagent "$INPUT"; then exit 0; fi
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_ID=${SESSION_ID:-unknown}
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"

# ── Read last remaining_percentage, model, and window size from statusline's raw dump ──
REMAINING="unknown"
MODEL_DISPLAY="unknown"
WINDOW_SIZE="unknown"
if [ -f "${SESSION_DIR}/raw" ]; then
    REMAINING=$(jq -r '.context_window.remaining_percentage // "unknown"' < "${SESSION_DIR}/raw" 2>/dev/null)
    REMAINING=${REMAINING:-unknown}
    MODEL_DISPLAY=$(jq -r '.model.display_name // "unknown"' < "${SESSION_DIR}/raw" 2>/dev/null)
    MODEL_DISPLAY=${MODEL_DISPLAY:-unknown}
    RAW_WINDOW=$(jq -r '.context_window.context_window_size // -1' < "${SESSION_DIR}/raw" 2>/dev/null)
    # statusline.sh publishes figures rebased onto the effective auto-compact
    # window. Prefer them: the raw payload reports the MODEL window, so a real
    # compaction at the smaller window looks like a high-remaining manual
    # /compact and would be discarded by the MAX_SAMPLE filter below.
    # Guarded by a token fingerprint: an effective file left over from an
    # earlier turn must not override the current raw reading.
    if [ -f "${SESSION_DIR}/effective" ]; then
        RAW_TOKENS=$(jq -r '((.context_window.total_input_tokens // 0) + (.context_window.total_output_tokens // 0))' < "${SESSION_DIR}/raw" 2>/dev/null)
        EFF_TOKENS=$(jq -r '.tokens // -1' < "${SESSION_DIR}/effective" 2>/dev/null)
        if [ -n "$RAW_TOKENS" ] && [ "$EFF_TOKENS" = "$RAW_TOKENS" ] 2>/dev/null; then
            EFF_REMAINING=$(jq -r '.remaining_percentage // empty' < "${SESSION_DIR}/effective" 2>/dev/null)
            EFF_WINDOW=$(jq -r '.effective_window // empty' < "${SESSION_DIR}/effective" 2>/dev/null)
            [ -n "$EFF_REMAINING" ] && REMAINING="$EFF_REMAINING"
            [ -n "$EFF_WINDOW" ] && [ "$EFF_WINDOW" -gt 0 ] 2>/dev/null && RAW_WINDOW="$EFF_WINDOW"
        fi
    fi
    if [ "$RAW_WINDOW" != "-1" ] && [ "$RAW_WINDOW" -gt 0 ] 2>/dev/null; then
        if [ "$RAW_WINDOW" -ge 1000000 ]; then
            WINDOW_SIZE="$((RAW_WINDOW / 1000000))M"
        elif [ "$RAW_WINDOW" -ge 1000 ]; then
            WINDOW_SIZE="$((RAW_WINDOW / 1000))K"
        else
            WINDOW_SIZE="${RAW_WINDOW}"
        fi
    fi
fi

# ── Close the compaction cycle ──
if [ -d "$SESSION_DIR" ]; then
    cg_adopt_session "$SESSION_DIR"
    SAVED=no; STATE_CHARS=0
    cg_state_saved "$SESSION_DIR" && SAVED=yes
    [ -s "${SESSION_DIR}/session-state.md" ] && STATE_CHARS=$(wc -c < "${SESSION_DIR}/session-state.md" | tr -d ' ')
    cg_log "$SESSION_ID" "$SESSION_DIR" 0 compaction 0 "saved=${SAVED} state_chars=${STATE_CHARS}"
    cg_close_cycle "$SESSION_DIR"
    rm -f "${SESSION_DIR}/calls" "${SESSION_DIR}/l4_call" "${SESSION_DIR}/l4_reminded" "${SESSION_DIR}/saved_call"
fi

# ── Clean this session's state files ──
rm -f "${SESSION_DIR}/level"
rm -f "${SESSION_DIR}/notified"
rm -f "${SESSION_DIR}/velocity"
rm -f "${SESSION_DIR}/deesc"

# ── Log compaction event ──
# thread=main: up to 3.9 a subagent's compaction was logged with the main
# thread's figures, and sessions still running 3.9 go on doing so. Only tagged
# samples count.
# Only real auto-compaction samples (remaining<=MAX_SAMPLE) feed the dynamic
# threshold. Manual/early /compact events (high or unknown remaining) are routed
# to an audit log so they stay visible without poisoning the estimate.
LINE="[$(date '+%Y-%m-%d %H:%M:%S')] [${SESSION_ID}] remaining=${REMAINING} model=${MODEL_DISPLAY} window=${WINDOW_SIZE} thread=main"
TRIGGER=$(echo "$INPUT" | jq -r '.trigger // ""' 2>/dev/null)
IS_SAMPLE=0
case "$REMAINING" in
    ''|*[!0-9]*) ;;
    *) # Claude Code says whether it was automatic; without that, a low figure has to do.
       if [ "$TRIGGER" = "auto" ]; then IS_SAMPLE=1
       elif [ -z "$TRIGGER" ] && [ "$REMAINING" -le "$MAX_SAMPLE" ]; then IS_SAMPLE=1; fi ;;
esac
if [ "$IS_SAMPLE" -eq 1 ]; then
    echo "$LINE" >> "${STATE_DIR}/compaction.log"
else
    echo "$LINE reason=non-auto-compaction" >> "${STATE_DIR}/compaction-skipped.log"
fi

exit 0
