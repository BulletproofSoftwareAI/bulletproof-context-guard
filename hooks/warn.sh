#!/bin/bash
# Context Guard — PreToolUse warnings (compaction-friendly, advisory only)
#
# Each level announces ONCE when the session climbs into it, then stays silent.
# The state save is asked for once per compaction cycle, at the first level from
# L2 up that finds nothing saved; L4 asks for an update when the save is
# UPDATE_AFTER calls old. At L4, if there is still no save after
# REMIND_AFTER more calls, one reminder follows. Nothing after the state is saved.
# Every text is re-read by every later call until compaction, so texts are short;
# docs/HOW-TO-USE.md has the long version.
#
# Every tier says keep working: compaction is the designed handoff (v3.7).
# The texts are for the model (additionalContext); the user sees none of them.
# Silent in subagents: the levels describe the main thread's window, and a
# subagent call must not use up the main thread's one-shot announcement.
# Fast path: no session dir or no flag file = exit without emitting a warning.

# ── Path resolution ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# State lives OUTSIDE the plugin directory so plugin updates keep it (v3.8).
# shellcheck source=../hooks/state_dir.sh
. "${PLUGIN_ROOT}/hooks/state_dir.sh"

REMIND_AFTER=5     # calls after the L4 announcement before the one reminder
UPDATE_AFTER=40    # calls after a save before L4 asks for what changed since

emit_warn() { # $1 = tier, $2 = trigger, $3 = message
    cg_log "$SESSION_ID" "$SESSION_DIR" "$1" "$2" "${#3}" "ctx=${RAW_TOKENS:-0} model=${MODEL_CTX}"

    # Structured telemetry event for downstream consumers
    mkdir -p "${STATE_DIR}/telemetry"
    # Written by jq, because a model name may hold a quote. Without jq no name was read.
    # Renamed into place, so that a parallel call or a reader finds a whole record.
    local now record="${STATE_DIR}/telemetry/${SESSION_ID}-warning.json"
    now=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
    { jq -cn --arg s "$SESSION_ID" --arg t "$now" --argjson l "$1" --arg w "$2" --arg m "$MODEL_CTX" \
        '{type: "context_warning", session_id: $s, timestamp: $t, tier: $l, trigger: $w, model: $m}' \
        2>/dev/null \
        || printf '{"type":"context_warning","session_id":"%s","timestamp":"%s","tier":%s,"trigger":"%s","model":"unknown (unknown window)"}\n' \
            "$SESSION_ID" "$now" "$1" "$2"
    } > "${record}.$$" && mv -f "${record}.$$" "$record"

    # jq rather than printf: the text carries quotes, percent signs and non-ASCII.
    jq -cn --arg m "$3" '{
        hookSpecificOutput: { hookEventName: "PreToolUse", additionalContext: $m }
    }'
}

INPUT=$(cat)
if cg_in_subagent "$INPUT"; then echo '{}'; exit 0; fi

# ── Extract session_id from stdin ──
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_ID=${SESSION_ID:-unknown}
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"

# If session dir doesn't exist yet (first tool use before statusline runs), allow
[ ! -d "$SESSION_DIR" ] && echo '{}' && exit 0
cg_adopt_session "$SESSION_DIR"
printf . >> "${SESSION_DIR}/calls"
STATE_FILE="${SESSION_DIR}/session-state.md"
# Remember at which call the state was last written (no forks unless it changed).
if [ -s "$STATE_FILE" ] && { [ ! -e "${SESSION_DIR}/saved_call" ] || [ "$STATE_FILE" -nt "${SESSION_DIR}/saved_call" ]; }; then
    cg_calls "$SESSION_DIR" > "${SESSION_DIR}/saved_call"
fi

# ── Read model and window info from last statusline raw dump ──
# The tiers are computed against the EFFECTIVE auto-compact window, so the label
# must report that window, not the model window the raw payload advertises.
MODEL_DISPLAY="unknown"
WINDOW_LABEL="unknown"
if [ -f "${SESSION_DIR}/raw" ]; then
    MODEL_DISPLAY=$(jq -r '.model.display_name // "unknown" | gsub("[[:cntrl:]]"; " ")' < "${SESSION_DIR}/raw" 2>/dev/null)
    WINDOW_SIZE=$(jq -r '.context_window.context_window_size // -1' < "${SESSION_DIR}/raw" 2>/dev/null)

    RAW_TOKENS=$(jq -r '((.context_window.total_input_tokens // 0) + (.context_window.total_output_tokens // 0))' < "${SESSION_DIR}/raw" 2>/dev/null)

    # The window statusline measured against. No freshness check: `raw` is written
    # a moment before `effective`, and the window does not change between the two.
    if [ -f "${SESSION_DIR}/effective" ]; then
        EFF_WINDOW=$(jq -r '.effective_window // empty' < "${SESSION_DIR}/effective" 2>/dev/null)
        [ -n "$EFF_WINDOW" ] && [ "$EFF_WINDOW" -gt 0 ] 2>/dev/null && WINDOW_SIZE="$EFF_WINDOW"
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
WINDOW_NOTE=""
[ "$WINDOW_LABEL" != "unknown" ] && WINDOW_NOTE=", ${WINDOW_LABEL} window"

# ── Tier distances quoted in the messages ──
# Read from plugin.json exactly as statusline.sh does, so a tuned
# level_N_distance is what the warning states. Loaded only on the paths that
# emit a message, keeping the silent fast path free of the extra jq call.
# shellcheck disable=SC2034  # read indirectly through DIST_VAR
L1_DIST=30; L2_DIST=15; L3_DIST=7; L4_DIST=3
# shellcheck disable=SC2034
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

SAVE_ASK="In your next step, with your other tool calls, write task, findings, next steps and key paths to ${STATE_FILE}"

# Where L4 began: call number and context size. The reminder waits for a later
# model step, not only for more calls, because a parallel batch is one step.
note_l4() {
    [ -e "${SESSION_DIR}/l4_reminded" ] && return 0
    printf '%s %s\n' "$(cg_calls "$SESSION_DIR")" "${RAW_TOKENS:-0}" > "${SESSION_DIR}/l4_call.$$" \
        && mv -f "${SESSION_DIR}/l4_call.$$" "${SESSION_DIR}/l4_call"
}

# ── A. New escalation: announce once ──
# statusline writes `level` when context climbs into a higher tier. The rename is
# the claim: of several parallel tool calls exactly one announces. Each call claims
# under a name of its own, so a level that follows at once does not replace this one.
if mv "${SESSION_DIR}/level" "${SESSION_DIR}/level.claimed.$$" 2>/dev/null; then
    LEVEL=$(cat "${SESSION_DIR}/level.claimed.$$" 2>/dev/null)
    rm -f "${SESSION_DIR}/level.claimed.$$"
    # A call that was stopped here left its claim. One made in the last minute may be in use.
    find "$SESSION_DIR" -name 'level.claimed.*' -cmin +1 -exec rm -f {} + 2>/dev/null
    case "$LEVEL" in 1|2|3|4) ;; *) echo '{}'; exit 0 ;; esac
    load_distances
    DIST_VAR="L${LEVEL}_DIST"
    PREFIX="CONTEXT GUARD [≤${!DIST_VAR}% to compaction${WINDOW_NOTE}]:"
    SINCE_SAVE=0; SAVED_AT=""
    if [ "$LEVEL" = 4 ]; then
        note_l4
        [ -s "$STATE_FILE" ] && SAVED_AT=$(cat "${SESSION_DIR}/saved_call" 2>/dev/null)
        case "$SAVED_AT" in ''|*[!0-9]*) ;; *) SINCE_SAVE=$(($(cg_calls "$SESSION_DIR") - SAVED_AT)) ;; esac
    fi
    if [ "$LEVEL" = 1 ]; then
        MSG="Save context: delegate broad searches, read files in parts, cap search output, summarize instead of quoting. Keep working; no need to tell the user."
    elif [ "$SINCE_SAVE" -ge "$UPDATE_AFTER" ]; then
        MSG="State was saved ${SINCE_SAVE} calls ago. With your other tool calls, add what changed since to ${STATE_FILE}. Keep working; compaction is next. No need to tell the user."
    elif cg_state_saved "$SESSION_DIR"; then
        MSG="State is saved. Compaction is the expected handoff. Keep working, keep outputs and subagent replies short; no need to tell the user."
    else
        MSG="${SAVE_ASK} (no confirmation needed). Keep working; compaction resumes from it. No need to tell the user."
    fi
    emit_warn "$LEVEL" "new-escalation" "${PREFIX} ${MSG}"
    exit 0
fi

# ── B. L4 and still not saved: one reminder, then silence ──
if [ "$CURRENT_NOTIFIED" -ge 4 ] && [ ! -e "${SESSION_DIR}/l4_reminded" ] && ! cg_state_saved "$SESSION_DIR"; then
    [ -e "${SESSION_DIR}/l4_call" ] || note_l4    # session updated while already at L4
    L4_AT=""; L4_TOKENS=""
    read -r L4_AT L4_TOKENS 2>/dev/null < "${SESSION_DIR}/l4_call"
    case "$L4_AT" in ''|*[!0-9]*|0?*) echo '{}'; exit 0 ;; esac   # a parallel call took it
    if [ $(($(cg_calls "$SESSION_DIR") - L4_AT)) -ge "$REMIND_AFTER" ] \
       && { [ "${RAW_TOKENS:-0}" = 0 ] || [ "${RAW_TOKENS:-0}" != "$L4_TOKENS" ]; } \
       && mv "${SESSION_DIR}/l4_call" "${SESSION_DIR}/l4_reminded" 2>/dev/null; then
        load_distances
        emit_warn 4 "unsaved-reminder" "CONTEXT GUARD [≤${L4_DIST}% to compaction${WINDOW_NOTE}]: State is still not saved. ${SAVE_ASK}, then keep working."
        exit 0
    fi
fi

# ── C. Nothing changed: silence ──
echo '{}'
exit 0
