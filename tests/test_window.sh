#!/bin/bash
# The tiers must be measured against the point where THIS session compacts.
# Claude Code compacts about 33k tokens below the auto-compact window. From
# v2.1.336 on, used_percentage in the status line input is a percentage of that
# window, however it was set (default 400K on 1M models, /autocompact,
# --autocompact, settings); before, it was a percentage of the model window.

set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-window.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR CLAUDE_CONFIG_DIR="${CONTEXT_GUARD_STATE_DIR}/cfg"
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW
mkdir -p "$CLAUDE_CONFIG_DIR"

PASS=0; FAIL=0; ERRORS=()
check() {
    if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"
    else FAIL=$((FAIL + 1)); ERRORS+=("$1: want '$3', got '$2'"); printf '  ✗ %s — want %s, got %s\n' "$1" "$3" "$2"; fi
}
N=0
# One render in a fresh session. $1 version, $2 tokens, $3 window the percentage refers to
render() {
    N=$((N + 1)); SID="win-$N"; local u=$(($2 * 100 / $3))
    printf '{"session_id":"%s","version":"%s","model":{"display_name":"M"},"context_window":{"used_percentage":%d,"remaining_percentage":%d,"total_input_tokens":%d,"total_output_tokens":0,"context_window_size":1000000}}' \
        "$SID" "$1" "$u" "$((100 - u))" "$2" | bash "${PLUGIN_ROOT}/scripts/statusline.sh" >/dev/null 2>&1
}
tier()   { cat "${STATE_DIR}/sessions/${SID}/notified" 2>/dev/null || echo 0; }
window() { jq -r .effective_window "${STATE_DIR}/sessions/${SID}/effective"; }

echo "1. no window configured, 1M model, default compaction near 400K"
render 2.1.355 360000 400000; check "360k used: last level" "$(tier)" 4
check "window recognized" "$(window)" 400000
render 2.1.355 180000 400000; check "180k used: quiet" "$(tier)" 0

echo "2. a window set per model or for one launch beats the settings file"
echo '{"autoCompactWindow":500000}' > "${CLAUDE_CONFIG_DIR}/settings.json"
render 2.1.355 194000 230000; check "/autocompact 230k, 194k used: last level" "$(tier)" 4
render 2.1.355 440000 1000000; check "/autocompact 1M, 440k used: quiet" "$(tier)" 0

echo "3. the settings file is used exactly"
render 2.1.355 455000 500000; check "500K setting, 455k used: last level" "$(tier)" 4
check "exact window" "$(window)" 500000
render 2.1.355 350000 500000; check "500K setting, 350k used: not the last level" "$([ "$(tier)" -lt 4 ] && echo ok)" ok

echo "4. older Claude Code reports against the model window"
render 2.1.300 455000 1000000; check "500K setting, 455k used: last level" "$(tier)" 4
rm -f "${CLAUDE_CONFIG_DIR}/settings.json"
render 2.1.300 455000 1000000; check "no setting, 455k of 1M: quiet" "$(tier)" 0

echo "5. samples from another window do not move the point"
for _ in 1 2 3; do echo '[t] [x] remaining=28 model=M window=100K'; done > "${STATE_DIR}/compaction.log"
render 2.1.355 290000 400000; check "samples of a 100K window ignored" "$([ "$(tier)" -lt 4 ] && echo ok)" ok
for _ in 1 2 3; do echo '[t] [x] remaining=28 model=M window=400K'; done > "${STATE_DIR}/compaction.log"
render 2.1.355 290000 400000; check "samples of the same window used" "$(tier)" 4

echo "6. samples logged before 3.10 (mixed with subagent compactions) are set aside once"
printf '{"session_id":"up","hook_event_name":"SessionStart","source":"startup"}' | bash "${PLUGIN_ROOT}/hooks/session_start.sh"
check "old samples no longer used" "$([ -s "${STATE_DIR}/compaction.log" ] && echo used || echo aside)" aside
check "and kept" "$(grep -c remaining=28 "${STATE_DIR}/compaction-before-3.10.log" 2>/dev/null)" 3
echo '[t] [x] remaining=8 model=M window=400K' > "${STATE_DIR}/compaction.log"
printf '{"session_id":"up2","hook_event_name":"SessionStart","source":"startup"}' | bash "${PLUGIN_ROOT}/hooks/session_start.sh"
check "new samples stay" "$(grep -c remaining=8 "${STATE_DIR}/compaction.log" 2>/dev/null)" 1
rm -f "${STATE_DIR}/compaction.log"

echo "7. the text names the measured window, also while the status line is writing"
render 2.1.355 360000 400000
jq '.context_window.total_input_tokens = 361000' "${STATE_DIR}/sessions/${SID}/raw" > "${STATE_DIR}/r" && mv "${STATE_DIR}/r" "${STATE_DIR}/sessions/${SID}/raw"
T=$(printf '{"session_id":"%s","tool_name":"Read"}' "$SID" | bash "${PLUGIN_ROOT}/hooks/warn.sh" | jq -r '.hookSpecificOutput.additionalContext // ""')
check "400K, not the model's 1M" "$(grep -oE '[0-9]+[KM] window' <<< "$T")" "400K window"

echo "8. the context_budget tool uses the same point"
R=$(cd "${PLUGIN_ROOT}/mcp" && python3 -c 'import server
c = server.load_config()
print(server.determine_escalation_tier(10, c, 400000)["tier"], server.determine_escalation_tier(10, c, 200000)["distance_to_compaction"], server.determine_escalation_tier(30, c, 1000000)["distance_to_compaction"])')
check "33k below 400K, 200K and 1M" "$R" "4 0 27"

echo ""
echo "Results: ${PASS}/$((PASS + FAIL)) passed, ${FAIL} failed"
for e in ${ERRORS[@]+"${ERRORS[@]}"}; do echo "  - $e"; done
[ "$FAIL" -eq 0 ]
