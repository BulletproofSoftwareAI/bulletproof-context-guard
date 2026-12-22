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

raw_render() { N=$((N + 1)); SID="win-$N"; printf '{"session_id":"%s","version":"%s","context_window":{"used_percentage":%s,"remaining_percentage":%s,"total_input_tokens":366000,"total_output_tokens":%s,"context_window_size":1000000}}' "$SID" "$1" "$2" "$3" "$4" | bash "${PLUGIN_ROOT}/scripts/statusline.sh" 2>&1; }
raw_render 2.1.355 91.5 8.5 0 > "${STATE_DIR}/err"; check "a fractional percentage still warns" "$(tier)" 4
check "without shell errors" "$(grep -c 'error\|expected' "${STATE_DIR}/err")" 0
raw_render 2.09.336 91 9 0 >/dev/null; check "a leading zero in the version is no error" "$(tier)" 4
raw_render 2.2.08 91 9 0 >/dev/null; check "nor in the last part" "$(tier)" 4
raw_render 2.1.355 91 "\"a[\$(touch ${STATE_DIR}/ran)]\"" "\"a[\$(touch ${STATE_DIR}/ran)]\"" >/dev/null
check "text in a number field is never evaluated" "$([ -e "${STATE_DIR}/ran" ] && echo ran || echo no)" no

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
for _ in 1 2 3; do echo '[t] [x] remaining=28 model=M window=100K thread=main'; done > "${STATE_DIR}/compaction.log"
render 2.1.355 290000 400000; check "samples of a 100K window ignored" "$([ "$(tier)" -lt 4 ] && echo ok)" ok
for _ in 1 2 3; do echo '[t] [x] remaining=28 model=M window=400K thread=main'; done > "${STATE_DIR}/compaction.log"
render 2.1.355 290000 400000; check "samples of the same window used" "$(tier)" 4

echo "6. samples without the main-thread tag do not count (3.9 logged subagent compactions)"
{ echo '[t] [x] remaining=7 model=M window=400K thread=main'
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do echo '[t] [x] remaining=28 model=M window=400K'; done; } > "${STATE_DIR}/compaction.log"
render 2.1.355 290000 400000; check "12 untagged samples after a tagged one: ignored" "$([ "$(tier)" -lt 4 ] && echo ok)" ok
R=$(cd "${PLUGIN_ROOT}/mcp" && python3 -c 'import server; print(server.determine_escalation_tier(30, server.load_config(), 400000)["distance_to_compaction"])')
check "context_budget reads the log the same way" "$R" 23
printf '{"session_id":"%s","trigger":"auto"}' "$SID" | bash "${PLUGIN_ROOT}/hooks/pre_compact.sh"
check "a main-thread compaction is logged with the tag" "$(tail -1 "${STATE_DIR}/compaction.log" | grep -c 'window=400K thread=main$')" 1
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

printf '[t] [x] remaining=28 model=M window=100K thread=main\n' > "${STATE_DIR}/compaction.log"
R=$(cd "${PLUGIN_ROOT}/mcp" && python3 -c 'import server; c = server.load_config()
print(server.determine_escalation_tier(30, c, 400000)["distance_to_compaction"], server.determine_escalation_tier(30, c, 100000)["distance_to_compaction"])')
check "and skips samples of another window size" "$R" "22 2"
rm -f "${STATE_DIR}/compaction.log"

echo "9. which versions report against the window in force"
render 2.1.336 360000 400000; check "2.1.336 does" "$(tier)" 4
check "a window worked out from it keeps the reported percentage" "$(jq .remaining_percentage "${STATE_DIR}/sessions/${SID}/effective")" 10
render 2.1.335 360000 400000; check "2.1.335 does not" "$(tier)" 0

echo "10. only automatic compactions are samples"
render 2.1.355 288000 400000
for T in manual auto; do printf '{"session_id":"%s","trigger":"%s"}' "$SID" "$T" | bash "${PLUGIN_ROOT}/hooks/pre_compact.sh"; echo "$T $(grep -c . "${STATE_DIR}/compaction.log" 2>/dev/null)"; done > "${STATE_DIR}/n"
check "manual /compact at 28% is not, an automatic one is" "$(tr '\n' ' ' < "${STATE_DIR}/n" | sed 's/manual $/manual 0/;s/manual  *auto/manual 0 auto/')" "manual 0 auto 1 "
rm -f "${STATE_DIR}/compaction.log"

echo "11. a 100K window warns before its compaction point (67k)"
render 2.1.355 65000 100000; check "65k used: last level" "$(tier)" 4
render 2.1.355 50000 100000; check "50k used: not yet the last level" "$([ "$(tier)" -lt 4 ] && echo ok)" ok

echo ""
echo "Results: ${PASS}/$((PASS + FAIL)) passed, ${FAIL} failed"
for e in ${ERRORS[@]+"${ERRORS[@]}"}; do echo "  - $e"; done
[ "$FAIL" -eq 0 ]
