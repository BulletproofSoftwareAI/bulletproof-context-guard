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
# The learned point is pinned at 16% remaining so the levels fall at fixed figures.
pin()     { printf '[t] [pin] remaining=16 thread=main\n[t] [pin] remaining=16 thread=main\n' > "${STATE_DIR}/compaction.log"; }
fresh()   { SID="$1"; AGENT=""; start startup >/dev/null; pin; }
save()    { printf 'state of %s\n' "$SID" > "$(dir)/session-state.md"; }
step()    { sl "$1"; }   # a later model step at the same level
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
check "no reminder inside the same model step (parallel calls)" "$(count 12)" 0
step 17; check "one reminder in the next 40 calls" "$(count 40)" 1
sl 60; sl 60; sl 17; text >/dev/null; step 16; check "no second reminder after falling and climbing again" "$(count 12)" 0
fresh cost-saved-late
sl 18; text >/dev/null; save; step 17
check "no reminder once the file is written, without a confirm call" "$(count 40)" 0
fresh cost-empty
sl 18; text >/dev/null; : > "$(dir)/session-state.md"; step 17
check "an empty file is not a save" "$(count 40)" 1

fresh cost-stale
sl 28; text >/dev/null; save; count 45 >/dev/null
sl 18; T=$(text); check "3% level asks for an update of a save 45 calls old" "$(asks "$T")" asks
grep -q 'saved 4[0-9] calls ago' <<< "$T" && pass "and says how old it is" || fail "age" "$T"
check "asked once" "$(count 12)" 0
fresh cost-parallel; sl 18
IN=$(printf '{"session_id":"%s","tool_name":"Read"}' "$SID")
for I in 1 2 3 4 5 6; do bash "${PLUGIN_ROOT}/hooks/warn.sh" <<< "$IN" > "${STATE_DIR}/par.$I" & done; wait
check "six parallel calls: one announcement" "$(cat "${STATE_DIR}"/par.* | grep -c 'CONTEXT GUARD')" 1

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
sl 28; text >/dev/null; save; compact
R=$(resume)
check "resume points at the saved file" "$(cat "$(grep -oE '/[^ ]*/session-state[a-z.]*\.md' <<< "$R" | head -1)" 2>/dev/null)" "state of cost-cycle"
grep -qi 'no state was saved' <<< "$R" && fail "good resume" "$R" || pass "resume says nothing about a missing save"
sl 28; check "next cycle asks again" "$(asks "$(text)")" asks
check "asking again leaves the resumed state where the model was sent" "$(cat "$(dir)/session-state.resume.md" 2>/dev/null)" "state of cost-cycle"
[ -e "$(dir)/session-state.md" ] && fail "path is free" "an old file would make a new Write fail" || pass "path is free for a new Write"
compact; R_RAW=$(start compact); jq -e '(.hookSpecificOutput.additionalContext | test("no state was saved"; "i")) and (has("systemMessage") | not)' <<< "$R_RAW" >/dev/null 2>&1 && pass "the resume message reaches the model only" || fail "model-only resume" "$R_RAW"
sl 28; text >/dev/null; compact; grep -qi 'no state was saved' <<< "$(resume)" && pass "a cycle without a save says so" || fail "degraded resume" "not reported"

fresh cost-stale-render
sl 18; save; compact; sl 18
check "a late render before the resume leaves no warning behind" "$(resume >/dev/null; text)" ""
fresh cost-aborted
sl 28; text >/dev/null; save; compact            # PreCompact ran, no compaction followed
sl 28; check "after an aborted compaction the state is asked for again" "$(asks "$(text)")" asks
R=$(compact; resume); check "without a new one, that save is still what the resume names" "$(cat "$(grep -oE '/[^ ]*/session-state\.resume\.md' <<< "$R" | head -1)" 2>/dev/null)" "state of cost-aborted"
grep -qi 'no state was saved' <<< "$R" && fail "aborted compaction" "the resume denies the save" || pass "and the resume does not deny it"
sl 28; text >/dev/null; compact; grep -qi 'no state was saved' <<< "$(resume)" && pass "but only once" || fail "aborted" "offered twice"
fresh cost-idle; sl 28; save; touch -t "$(date -v-2d +%Y%m%d%H%M 2>/dev/null || date -d '2 days ago' +%Y%m%d%H%M)" "$(dir)"/* "$(dir)"
IDLE=$(dir); fresh cost-other
check "a session idle for two days keeps its saved state" "$(cat "$IDLE/session-state.md" 2>/dev/null)" "state of cost-idle"
SID="cost-old"; mkdir -p "$(dir)"; echo x > "$(dir)/raw"; touch -t 202001010000 "$(dir)/raw" "$(dir)"; OLD=$(dir); fresh cost-other2
check "an old directory without state is still pruned" "$([ -e "$OLD" ] && echo there || echo gone)" gone

pin; SID="cost-39"; AGENT=""; mkdir -p "$(dir)"; save       # as 3.9 left it: file of an earlier cycle
sl 18; check "a state file from before the update does not count as saved" "$(asks "$(text)")" asks
check "and is kept" "$(cat "$(dir)/session-state.prev.md" 2>/dev/null)" "state of cost-39"
fresh cost-clear; save; start clear >/dev/null
sl 28; check "after /clear the old state does not count" "$(asks "$(text)")" asks

fresh cost-self; save; touch -t 202001010000 "$(dir)"/* "$(dir)"; start resume >/dev/null
check "a session resumed after weeks does not prune itself" "$(cat "$(dir)/session-state.md" 2>/dev/null)" "state of cost-self"

fresh cost-noprecompact; save; R=$(resume)     # PreCompact did not run
check "resume closes the cycle itself" "$(cat "$(dir)/session-state.resume.md" 2>/dev/null)" "state of cost-noprecompact"
fresh cost-gone; sl 28; text >/dev/null; save; count 45 >/dev/null; start clear >/dev/null
sl 18; T=$(text); grep -q 'calls ago' <<< "$T" && fail "age of a save that is gone" "$T" || check "no age of a save that is gone, a plain request" "$(asks "$T")" asks
fresh cost-lost; sl 28; text >/dev/null; save; count 45 >/dev/null; rm -f "$(dir)/session-state.md"
sl 18; T=$(text); grep -q 'calls ago' <<< "$T" && fail "file removed by hand" "$T" || check "a save whose file is gone is asked for as missing" "$(asks "$T")" asks
back() { date -v-"$1"d +%Y%m%d%H%M 2>/dev/null || date -d "$1 days ago" +%Y%m%d%H%M; }
for DAYS in 10 20; do SID="cost-age$DAYS"; mkdir -p "$(dir)"; save; touch -t "$(back "$DAYS")" "$(dir)"/* "$(dir)"; done
fresh cost-other3; check "saved state: kept at 10 days, pruned at 20" "$(cd "${STATE_DIR}/sessions" && echo cost-age*)" "cost-age10"
fresh cost-drop; sl 18; sl 80; sl 80; check "an undelivered warning is dropped when usage has fallen" "$(text)" ""
fresh cost-count; sl 28; text >/dev/null; count 9 >/dev/null; compact; resume >/dev/null; sl 28; text >/dev/null
check "the call count starts again after a compaction" "$(grep '\[cost-count\]' "${STATE_DIR}/warnings.log" | tail -1 | grep -o 'call=[0-9]*')" "call=1"

echo "6. two sessions save, each reads its own"
fresh cost-one; sl 28; T1=$(text); save; fresh cost-two; sl 28; T2=$(text); save
for S in one two; do
    SID="cost-$S"; compact; R=$(resume)
    F=$(grep -oE "/[^ ]*/session-state[a-z.]*\.md" <<< "$R" | head -1)
    check "session $S resumes from its own state" "$(cat "$F" 2>/dev/null)" "state of cost-$S"
done
grep -qE "session-state'|session-state\"" <<< "$T1$T2" && fail "shared key" "still asks for the key all sessions share" || pass "no save goes to the key all sessions share"
fresh cost-legacy; echo saved > "$(dir)/state_saved"; compact
grep -q "memory_scratch" <<< "$(resume)" && pass "a save confirmed under the old scheme is still found" || fail "old key" "not mentioned"
grep -q "memory_scratch" <<< "$(resume)" && fail "old key" "mentioned more than once" || pass "the old key is read once only"

echo "7. texts are short (path not counted)"
LONG=""
for S in saved unsaved; do for L in 28 21 18 40; do
    fresh "cost-len-$S-$L"; [ "$S" = saved ] && save
    sl "$L"; T=$(text); T=${T//$(dir)/}
    [ -n "$T" ] && [ ${#T} -le 260 ] || LONG="$LONG $S/$L=${#T}"
    grep -qiE 'keep working|carry on' <<< "$T" || LONG="$LONG $S/$L=no-keep-working"
done; done
check "at most 260 characters with prefix, all say keep working" "$LONG" ""

echo "8. the guard counts its own cost"
fresh cost-audit; sl 28; text >/dev/null; save; count 9 >/dev/null; compact; resume >/dev/null
LINE=$(grep '\[cost-audit\]' "${STATE_DIR}/warnings.log" | grep 'tier=2')
grep -qE ' chars=[0-9]+ call=1( |$)' <<< "$LINE" && pass "message size and position logged" || fail "log" "$LINE"
grep '\[cost-audit\]' "${STATE_DIR}/warnings.log" > "${STATE_DIR}/w" && mv "${STATE_DIR}/w" "${STATE_DIR}/warnings.log"
mkdir -p "${STATE_DIR}/fakebin"; printf '#!/bin/bash\ntouch "%s/called"\n' "$STATE_DIR" > "${STATE_DIR}/fakebin/claude"; chmod +x "${STATE_DIR}/fakebin/claude"
A=$(PATH="${STATE_DIR}/fakebin:$PATH" CLAUDE_CONFIG_DIR="${STATE_DIR}/cfg" python3 "${PLUGIN_ROOT}/scripts/context-audit.py" --stdout)
grep -q '^- Messages: 2 ' <<< "$A" && pass "audit counts both messages" || fail "audit messages" "$(grep -i 'message' <<< "$A")"
grep -qE '^- State saves: 1 in 1 compactions?' <<< "$A" && pass "audit counts the save" || fail "audit saves" "$(grep -i 'save' <<< "$A")"
C=$(sed -n 's/.* chars=\([0-9]*\) .*/\1/p' <<< "$LINE")
grep -q "re-read about ~$(python3 -c "print(f'{int((${C:-0}*9)/3.5):,}')") tokens" <<< "$A" && pass "re-read cost = size x later calls" || fail "re-read" "$(grep -i 're-read' <<< "$A")"
printf '[2099-01-01 00:00:00] [x\0y] tier=1 trigger=t chars=1 call=1 \n[2099-01-01 00:00:00] [x] tier=1 trigger=t chars=%s call=1 \n' "$(printf '9%.0s' $(seq 5000))" >> "${STATE_DIR}/warnings.log"
CLAUDE_CONFIG_DIR="${STATE_DIR}/cfg" python3 "${PLUGIN_ROOT}/scripts/context-audit.py" --stdout 2>/dev/null | grep -q '^- Messages: 2 ' && pass "damaged log lines are skipped" || fail "damaged log" "audit failed or counted them"
[ -e "${STATE_DIR}/called" ] && fail "model call" "audit started claude" || pass "no model call"

echo ""
echo "Results: ${PASS}/$((PASS + FAIL)) passed, ${FAIL} failed"
for e in ${ERRORS[@]+"${ERRORS[@]}"}; do echo "  - $e"; done
[ "$FAIL" -eq 0 ]
