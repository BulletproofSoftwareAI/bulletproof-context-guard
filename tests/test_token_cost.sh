#!/bin/bash
# Token-cost contract: the guard must not cost more context than it protects.
# Real hooks, real inputs. Each level still announces once and the state is still
# asked for, but only once per compaction cycle, never inside a subagent, and
# never again once it is saved.

set -uo pipefail
export CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# Isolated state in the system temp directory (left there for inspection).
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-cost.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "want '$3', got '$2'"; fi; }

SID="cost-a"; AGENT=""
agent_part() { [ -n "$AGENT" ] && printf ',"agent_id":"%s","agent_type":"general-purpose"' "$AGENT"; }
dir()     { printf '%s/sessions/%s' "$STATE_DIR" "$SID"; }
sl()      { printf '{"session_id":"%s","model":{"display_name":"M"},"context_window":{"remaining_percentage":%d,"used_percentage":%d,"total_input_tokens":%d,"total_output_tokens":0,"context_window_size":1000000}}' \
                "$SID" "$1" "$((100 - $1))" "$(((100 - $1) * 10000))" | bash "${PLUGIN_ROOT}/scripts/statusline.sh" >/dev/null 2>&1; }
hook()    { printf '{"session_id":"%s","hook_event_name":"PreToolUse","tool_name":"%s"%s}' "$SID" "${1:-Read}" "$(agent_part)" | bash "${PLUGIN_ROOT}/hooks/warn.sh"; }
text()    { hook "${1:-Read}" | jq -r '.hookSpecificOutput.additionalContext // ""'; }
compact() { printf '{"session_id":"%s","hook_event_name":"PreCompact","trigger":"auto"%s}' "$SID" "$(agent_part)" | bash "${PLUGIN_ROOT}/hooks/pre_compact.sh"; }
start()   { printf '{"session_id":"%s","hook_event_name":"SessionStart","source":"%s"%s}' "$SID" "$1" "$(agent_part)" | bash "${PLUGIN_ROOT}/hooks/session_start.sh"; }
resume()  { start compact | jq -r '.hookSpecificOutput.additionalContext // ""'; }
fresh()   { SID="$1"; AGENT=""; start startup >/dev/null; }
save()    { printf 'state of %s\n' "$SID" > "$(dir)/session-state.md"; }
# Make everything written so far look older than what follows (mtime is in seconds).
age()     { find "$(dir)" -type f -exec touch -t 202001010000 {} +; }
count()   { local i n=0; for ((i = 0; i < $1; i++)); do [ -n "$(text Bash)" ] && n=$((n + 1)); done; echo "$n"; }
asks()    { grep -qF "$(dir)/session-state.md" <<< "$1" && echo asks || echo quiet; }

echo "Context Guard — token cost"

echo "1. every level announces exactly once"
fresh cost-levels
for P in 40:30 28:15 21:7 18:3; do
    rm -f "$(dir)/velocity"; sl "${P%%:*}"
    T=$(text)
    grep -q "≤${P##*:}% to compaction" <<< "$T" && pass "level at ${P##*:}% announced" || fail "level at ${P##*:}%" "got '$T'"
    [ "${P##*:}" = 15 ] && save
    check "silent after the ${P##*:}% announcement (state saved from 15% on)" "$(count 12)" 0
done

echo "2. the save is asked for once, and not again when it is there"
fresh cost-once
sl 28; check "15% level asks for the state file" "$(asks "$(text)")" asks
save
sl 21; check "7% level does not ask again" "$(asks "$(text)")" quiet
sl 18; check "3% level does not ask again" "$(asks "$(text)")" quiet

echo "3. not saved: the 3% level asks, then exactly one reminder"
fresh cost-unsaved
sl 21; check "7% level asks while nothing is saved" "$(asks "$(text)")" asks
sl 18; check "3% level asks while nothing is saved" "$(asks "$(text)")" asks
check "one reminder in the next 40 calls" "$(count 40)" 1
fresh cost-saved-late
sl 18; text >/dev/null; save
check "no reminder once the file is written, without a confirm call" "$(count 40)" 0
fresh cost-empty
sl 18; text >/dev/null; : > "$(dir)/session-state.md"
check "an empty file is not a save" "$(count 40)" 1

echo "4. subagents: no text, and the main thread keeps its warning and state"
fresh cost-sub
sl 18; AGENT=a1
check "subagent call gets no text" "$(text)" ""
check "subagent compaction resume gets no text" "$(resume)" ""
AGENT=""; echo saved > "$(dir)/state_saved"; AGENT=a1; compact; start compact >/dev/null
AGENT=""
check "subagent compaction leaves the main thread's files" "$(find "$(dir)" -name level -o -name notified -o -name state_saved | wc -l | tr -d ' ')" 3
check "subagent compaction is not a threshold sample" "$(cat "${STATE_DIR}"/compaction*.log 2>/dev/null | grep -c cost-sub)" 0
rm -f "$(dir)/state_saved"
check "main thread still gets its warning" "$(asks "$(text)")" asks

echo "5. a save counts for its own compaction cycle only"
fresh cost-cycle
sl 28; text >/dev/null; save; age; compact
R=$(resume)
check "resume points at the saved file" "$(asks "$R")" asks
grep -qi 'no state was saved' <<< "$R" && fail "good resume" "$R" || pass "resume says nothing about a missing save"
sl 28; check "next cycle asks again" "$(asks "$(text)")" asks
[ -e "$(dir)/session-state.md" ] && fail "old file moved aside" "still in the way of a new Write" || pass "old file moved aside, a new Write is not refused"
check "the old state is kept" "$(cat "$(dir)/session-state.prev.md" 2>/dev/null)" "state of cost-cycle"
compact; grep -qi 'no state was saved' <<< "$(resume)" && pass "a cycle without a save says so" || fail "degraded resume" "not reported"

echo "6. two sessions save, each reads its own"
fresh cost-one; sl 28; T1=$(text); save; fresh cost-two; sl 28; T2=$(text); save
for S in one two; do
    SID="cost-$S"; age; compact; R=$(resume)
    F=$(grep -oE "/[^ ]*/session-state\.md" <<< "$R" | head -1)
    check "session $S resumes from its own state" "$(cat "$F" 2>/dev/null)" "state of cost-$S"
done
grep -qE "session-state'|session-state\"" <<< "$T1$T2" && fail "shared key" "still asks for the key all sessions share" || pass "no save goes to the key all sessions share"
fresh cost-legacy; echo saved > "$(dir)/state_saved"; compact
grep -q "memory_scratch" <<< "$(resume)" && pass "a save confirmed under the old scheme is still found" || fail "old key" "not mentioned"
grep -q "memory_scratch" <<< "$(resume)" && fail "old key" "mentioned more than once" || pass "the old key is read once only"

echo "7. texts are short (path not counted)"
rm -f "${STATE_DIR}/compaction.log"   # back to the default threshold
LONG=""
for S in saved unsaved; do for L in 28 21 18 40; do
    fresh "cost-len-$S-$L"; [ "$S" = saved ] && save
    sl "$L"; T=$(text); T=${T//$(dir)/}
    [ -n "$T" ] && [ ${#T} -le 260 ] || LONG="$LONG $S/$L=${#T}"
    grep -qiE 'keep working|carry on' <<< "$T" || LONG="$LONG $S/$L=no-keep-working"
done; done
check "at most 260 characters with prefix, all say keep working" "$LONG" ""

echo "8. the guard counts its own cost"
rm -f "${STATE_DIR}/compaction.log"
fresh cost-audit; sl 28; text >/dev/null; save; count 9 >/dev/null; age; compact; resume >/dev/null
LINE=$(grep '\[cost-audit\]' "${STATE_DIR}/warnings.log" | grep 'tier=2')
grep -qE ' chars=[0-9]+ call=1( |$)' <<< "$LINE" && pass "message size and position logged" || fail "log" "$LINE"
grep '\[cost-audit\]' "${STATE_DIR}/warnings.log" > "${STATE_DIR}/w" && mv "${STATE_DIR}/w" "${STATE_DIR}/warnings.log"
mkdir -p "${STATE_DIR}/fakebin"; printf '#!/bin/bash\ntouch "%s/called"\n' "$STATE_DIR" > "${STATE_DIR}/fakebin/claude"; chmod +x "${STATE_DIR}/fakebin/claude"
A=$(PATH="${STATE_DIR}/fakebin:$PATH" CLAUDE_CONFIG_DIR="${STATE_DIR}/cfg" python3 "${PLUGIN_ROOT}/scripts/context-audit.py" --stdout)
grep -q '^- Messages: 2 ' <<< "$A" && pass "audit counts both messages" || fail "audit messages" "$(grep -i 'message' <<< "$A")"
grep -qE '^- State saves: 1 in 1 compactions?' <<< "$A" && pass "audit counts the save" || fail "audit saves" "$(grep -i 'save' <<< "$A")"
C=$(sed -n 's/.* chars=\([0-9]*\) .*/\1/p' <<< "$LINE")
grep -q "re-read at most ~$(python3 -c "print(f'{int((${C:-0}*9)/3.5):,}')") tokens" <<< "$A" && pass "re-read cost = size x later calls" || fail "re-read" "$(grep -i 're-read' <<< "$A")"
[ -e "${STATE_DIR}/called" ] && fail "model call" "audit started claude" || pass "no model call"

echo ""
echo "Results: ${PASS}/$((PASS + FAIL)) passed, ${FAIL} failed"
for e in ${ERRORS[@]+"${ERRORS[@]}"}; do echo "  - $e"; done
[ "$FAIL" -eq 0 ]
