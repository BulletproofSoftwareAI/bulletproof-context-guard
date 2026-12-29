#!/bin/bash
# Context Guard v3.1 — warn.sh unit tests (L3/L4 repair + L4 enforcement)
# Drives warn.sh directly via its state-file contract (level / notified) so the
# tests are isolated from statusline.sh level-computation. Exit 0 = all pass.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# v3.8: state lives outside the plugin directory. Every test runs against a
# fresh, isolated state dir so it can never touch a real user's state, even
# when CONTEXT_GUARD_STATE_DIR is set in the caller's environment.
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-state.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"
TEST_SESSION="testwarn-$$-$(date +%s)"
SESSION_DIR="${STATE_DIR}/sessions/${TEST_SESSION}"

PASS=0
FAIL=0
ERRORS=()

cleanup() {
    rm -rf "$STATE_DIR"   # the folder that mktemp made above
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

next_step() { # a later model step: the status line has written another context size
    jq '.context_window.total_input_tokens += 100' "${SESSION_DIR}/raw" > "${SESSION_DIR}/raw.t" && mv "${SESSION_DIR}/raw.t" "${SESSION_DIR}/raw"
}
run_warn() { # $1 = tool_name
    printf '{"session_id":"%s","tool_name":"%s"}' "$TEST_SESSION" "$1" \
        | bash "${PLUGIN_ROOT}/hooks/warn.sh"
}

# True when the hook output denies the call, under either the current schema or
# the deprecated one — so "not blocked" assertions can't pass by accident.
is_deny() { # $1 = hook output
    echo "$1" | jq -e '.hookSpecificOutput.permissionDecision == "deny"' >/dev/null 2>&1 \
        || echo "$1" | jq -e '.decision == "block"' >/dev/null 2>&1
}

# Establish a session dir with a raw dump so MODEL_CTX resolves.
# raw advertises the MODEL window (1M); `effective` carries the auto-compact
# window the tiers are actually computed against (500K). The token counts are
# the fingerprint warn.sh uses to decide the effective file is fresh.
mkdir -p "$SESSION_DIR"
printf '{"model":{"display_name":"Opus 4.8 (1M context)"},"context_window":{"context_window_size":1000000,"total_input_tokens":480000,"total_output_tokens":1000}}' \
    > "${SESSION_DIR}/raw"
printf '{"remaining_percentage":4,"used_percentage":96,"effective_window":500000,"tokens":481000}' \
    > "${SESSION_DIR}/effective"

echo "Context Guard v3.2 — warn.sh L3/L4 tests"
echo "Session: ${TEST_SESSION}"
echo "────────────────────────────────────"

# ── Test 1: L3 new-escalation fires (v3.0 regression repair) ──
echo ""
echo "Test 1: L3 escalation is announced"
rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified"
echo 3 > "${SESSION_DIR}/level"
echo 3 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Read")
if echo "$OUT" | grep -q '≤7%'; then
    pass "L3 announcement delivered (≤7%)"
else
    fail "L3 announcement" "expected ≤7%, got: '$OUT'"
fi

# ── Test 1a: no announcement is shown to the user ──
# The texts are instructions for the model. systemMessage would print each of them
# on the user's screen as well.
echo ""
echo "Test 1a: no level shows its text to the user"
SHOWN=""
for LVL in 1 2 3 4; do
    echo "$LVL" > "${SESSION_DIR}/level"
    echo "$LVL" > "${SESSION_DIR}/notified"
    LVL_OUT=$(run_warn "Read")
    echo "$LVL_OUT" | jq -e '(.hookSpecificOutput.additionalContext | length > 0) and (has("systemMessage") | not)' \
        >/dev/null 2>&1 || SHOWN="${SHOWN} L${LVL}"
done
if [ -z "$SHOWN" ]; then
    pass "L1-L4 reach the model only"
else
    fail "model-only announcement" "systemMessage present or text missing in:${SHOWN}"
fi

# ── Test 1b: the announcement actually REACHES THE MODEL (v3.2 regression) ──
# v3.1 emitted systemMessage only, which the Claude Code hook reference defines
# as "Display a message to the user". Nothing was injected into model context,
# so every tier was inert. additionalContext is the model-facing channel.
echo ""
echo "Test 1b: L3 announcement is injected into model context"
if echo "$OUT" | jq -e '.hookSpecificOutput.hookEventName == "PreToolUse"' >/dev/null 2>&1 \
   && echo "$OUT" | jq -e '.hookSpecificOutput.additionalContext | test("≤7%")' >/dev/null 2>&1; then
    pass "L3 carries hookSpecificOutput.additionalContext"
else
    fail "L3 additionalContext" "warning never reaches the model, got: '$OUT'"
fi

# ── Test 1c: window label reports the EFFECTIVE window, not the model window ──
echo ""
echo "Test 1c: warning is stamped with the effective (500K) window"
if echo "$OUT" | grep -q '500K window' && ! echo "$OUT" | grep -q '1M window'; then
    pass "labelled 500K window (effective), not 1M (model)"
else
    fail "window label" "expected '500K window', got: '$OUT'"
fi

# ── Test 2: L4 new-escalation fires (v3.0 regression repair) ──
echo ""
echo "Test 2: L4 escalation is announced"
rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified"
echo 4 > "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Read")
# v3.7: the L4 announcement must tell the model to CARRY ON into compaction, and
# must still demand the state-save that makes the post-compaction resume good.
if echo "$OUT" | grep -q '≤3% to compaction' \
   && echo "$OUT" | grep -q 'session-state.md' \
   && echo "$OUT" | grep -qi 'keep working'; then
    pass "L4 announcement delivered (continue-into-compaction + state save)"
else
    fail "L4 announcement" "expected ≤3%/session-state.md/keep working, got: '$OUT'"
fi

# ── Test 3: at L4 with nothing saved: silence, one reminder, silence ──
# Replaces the reminder on every call and the per-dispatch warning (Task/Agent):
# the L4 announcement already asks for short subagent replies.
echo ""
echo "Test 3: L4 reminds once while unsaved, for any tool, and never refuses"
SEQ=""; DENY=0; REMINDER=""
for TOOL in Read Agent Task Bash Read Agent Bash Read; do
    next_step
    OUT=$(run_warn "$TOOL")
    is_deny "$OUT" && DENY=1
    if [ "$OUT" = '{}' ]; then SEQ="${SEQ}."; else SEQ="${SEQ}R"; REMINDER="$OUT"; fi
done
if [ "$SEQ" = "....R..." ] && [ "$DENY" -eq 0 ]; then
    pass "one reminder on the 5th call after the announcement, nothing refused"
else
    fail "L4 reminder" "sequence=$SEQ deny=$DENY"
fi

# ── Test 4: the reminder reaches the model, names the file, is logged ──
echo ""
echo "Test 4: the reminder is model-visible and logged"
if echo "$REMINDER" | jq -e '.hookSpecificOutput.additionalContext | test("≤3% to compaction.*still not saved")' >/dev/null 2>&1 \
   && echo "$REMINDER" | grep -qF "${SESSION_DIR}/session-state.md" \
   && grep "$TEST_SESSION" "${STATE_DIR}/warnings.log" | grep -q 'trigger=unsaved-reminder'; then
    pass "reminder carries additionalContext, the path and a log line"
else
    fail "L4 reminder text" "got: '$REMINDER'"
fi

# ── Test 5: L4 keeps state-saving tools usable (Bash not blocked) ──
echo ""
echo "Test 5: L4 does NOT block state-saving (Bash)"
rm -f "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Bash")
if ! is_deny "$OUT"; then
    pass "Bash allowed at L4 (state-save path open)"
else
    fail "L4 Bash" "Bash was blocked: '$OUT'"
fi

# ── Test 6: a pending L4 escalation announces on a subagent dispatch too ──
echo ""
echo "Test 6: pending L4 escalation announces even for a Task call"
rm -f "${SESSION_DIR}/notified"
echo 4 > "${SESSION_DIR}/level"          # fresh escalation flag present
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Task")
if echo "$OUT" | grep -q '≤3% to compaction'; then
    pass "fresh L4 flag announced on a Task call"
else
    fail "L4 announce-before-reminder" "got: '$OUT'"
fi

# ── Test 7: L1/L2 still one-shot, then quiet ──
echo ""
echo "Test 7: L1 one-shot then silence"
rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified"
echo 1 > "${SESSION_DIR}/level"
echo 1 > "${SESSION_DIR}/notified"
OUT1=$(run_warn "Read")
OUT2=$(run_warn "Read")
if echo "$OUT1" | grep -q '≤30%' && [ "$OUT2" = '{}' ]; then
    pass "L1 fires once, silent thereafter"
else
    fail "L1 one-shot" "OUT1='$OUT1' OUT2='$OUT2'"
fi

# ── Test 8: L2-L4 name the plain state file, which needs no extra tool ──
echo ""
echo "Test 8: L2-L4 ask for session-state.md while nothing is saved"
MISSING_FB=""
for LVL in 2 3 4; do
    echo "$LVL" > "${SESSION_DIR}/level"
    CTX=$(run_warn "Read" | jq -r '.hookSpecificOutput.additionalContext // ""')
    echo "$CTX" | grep -qF "${SESSION_DIR}/session-state.md" || MISSING_FB="${MISSING_FB} L${LVL}"
done
if [ -z "$MISSING_FB" ]; then
    pass "state file named at L2, L3 and L4"
else
    fail "state file" "missing in:${MISSING_FB}"
fi

# ── Test 9: NO tier tells the model to end the session (the v3.7 regression) ──
# This is the bug that made the operator restart by hand: every tier ended with
# "then stop" / "suggest continuing in a new session", so the session died before
# auto-compaction could fire. Guard every tier against its return.
echo ""
echo "Test 9: no tier instructs a session restart"
RESTART_HITS=""
for LVL in 1 2 3 4; do
    rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified"
    echo "$LVL" > "${SESSION_DIR}/level"
    echo "$LVL" > "${SESSION_DIR}/notified"
    CTX=$(run_warn "Read" | jq -r '.hookSpecificOutput.additionalContext // ""')
    # Strip the negated forms ("do NOT suggest ... a new session") before looking
    # for a genuine instruction to restart.
    STRIPPED=$(echo "$CTX" | sed -E 's/do NOT[^.]*(new session|wind down|stop)[^.]*\.//gi')
    if echo "$STRIPPED" | grep -qiE 'suggest .*new session|continue in a (new|fresh) session|then stop'; then
        RESTART_HITS="${RESTART_HITS} L${LVL}"
    fi
done
if [ -z "$RESTART_HITS" ]; then
    pass "no tier instructs stopping or starting a new session"
else
    fail "restart language" "tiers still telling the model to end the session:${RESTART_HITS}"
fi

# ── Test 10: tier text states the CONFIGURED distances ──
# The messages hard-coded ≤30/15/7/3%, so after a user tuned level_N_distance
# (as the docs invite) every warning quoted the wrong distance. Runs a
# disposable plugin copy so the real plugin.json is never edited.
echo ""
echo "Test 10: warnings quote the configured level_N_distance values"
TUNED_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-tuned.XXXXXX")"
mkdir -p "${TUNED_ROOT}/hooks"
cp "${PLUGIN_ROOT}/hooks/warn.sh" "${PLUGIN_ROOT}/hooks/state_dir.sh" "${TUNED_ROOT}/hooks/"
jq '.configuration.thresholds.level_1_distance = 40
    | .configuration.thresholds.level_2_distance = 20
    | .configuration.thresholds.level_3_distance = 10
    | .configuration.thresholds.level_4_distance = 5' "${PLUGIN_ROOT}/plugin.json" > "${TUNED_ROOT}/plugin.json"
run_tuned() { # $1 = tool_name
    printf '{"session_id":"%s","tool_name":"%s"}' "$TEST_SESSION" "$1" | bash "${TUNED_ROOT}/hooks/warn.sh"
}
TUNED_MISS=""
for PAIR in 1:40 2:20 3:10 4:5; do
    LVL=${PAIR%%:*}; DIST=${PAIR##*:}
    rm -f "${SESSION_DIR}/level" "${SESSION_DIR}/notified"
    echo "$LVL" > "${SESSION_DIR}/level"
    echo "$LVL" > "${SESSION_DIR}/notified"
    run_tuned "Read" | grep -q "≤${DIST}% to compaction" || TUNED_MISS="${TUNED_MISS} L${LVL}-announce"
done
rm -f "${SESSION_DIR}/level"; echo 4 > "${SESSION_DIR}/notified"
REM=""; rm -f "${SESSION_DIR}/l4_reminded"; echo 4 > "${SESSION_DIR}/level"; run_tuned "Read" >/dev/null
for _ in 1 2 3 4 5; do next_step; REM="${REM}$(run_tuned "Read")"; done
echo "$REM" | grep -q '≤5% to compaction' || TUNED_MISS="${TUNED_MISS} L4-reminder"
rm -f "${TUNED_ROOT}/hooks/warn.sh" "${TUNED_ROOT}/hooks/state_dir.sh" "${TUNED_ROOT}/plugin.json"
rmdir "${TUNED_ROOT}/hooks" "$TUNED_ROOT" 2>/dev/null
if [ -z "$TUNED_MISS" ]; then
    pass "≤40/20/10/5% quoted in all five messages"
else
    fail "configured distances" "default distance still quoted in:${TUNED_MISS}"
fi

# ── Test 11: a level that arrives while another call reads its own is not lost ──
# A `cat` in front of the real one writes the next level and runs a second call
# just before the first call reads what it has claimed.
echo ""
echo "Test 11: two levels in quick succession are both announced"
STUB="${STATE_DIR}/stub"
mkdir -p "$STUB"
cat > "${STUB}/cat" <<EOF
#!/bin/bash
PATH="${PATH}"
case "\${1:-}" in */level.claimed*)
    echo 3 > "${SESSION_DIR}/level"
    printf '{"session_id":"${TEST_SESSION}","tool_name":"Read"}' \\
        | bash "${PLUGIN_ROOT}/hooks/warn.sh" > "${STATE_DIR}/second.out" ;;
esac
exec cat "\$@"
EOF
chmod +x "${STUB}/cat"
echo 2 > "${SESSION_DIR}/level"; echo 2 > "${SESSION_DIR}/notified"
OUT=$(PATH="${STUB}:${PATH}" run_warn "Read")
if echo "$OUT" | grep -q '≤15%' && grep -q '≤7%' "${STATE_DIR}/second.out" \
   && ! ls "${SESSION_DIR}"/level* >/dev/null 2>&1; then
    pass "L2 and L3 both announced, no claim left behind"
else
    fail "two levels" "first: '$OUT' second: '$(cat "${STATE_DIR}/second.out" 2>/dev/null)' files: $(ls "$SESSION_DIR" | tr '\n' ' ')"
fi

# ── Test 12: the telemetry record is JSON whatever the model is called ──
echo ""
echo "Test 12: a quote or a backslash in the model name keeps the telemetry record readable"
RECORD="${STATE_DIR}/telemetry/${TEST_SESSION}-warning.json"
cp "${SESSION_DIR}/raw" "${SESSION_DIR}/raw.t"
jq '.model.display_name = "Model \"Preview\" \\ x"' "${SESSION_DIR}/raw.t" > "${SESSION_DIR}/raw"
echo 3 > "${SESSION_DIR}/level"
run_warn "Read" >/dev/null
if [ "$(jq -r '[.type, .session_id, .tier, .trigger, .model] | map(tostring) | join("|")' "$RECORD" 2>&1)" \
     = "context_warning|${TEST_SESSION}|3|new-escalation|Model \"Preview\" \\ x (500K window)" ]; then
    pass "record parses and has the whole name"
else
    fail "telemetry record" "got: '$(cat "$RECORD" 2>/dev/null)'"
fi
mv "${SESSION_DIR}/raw.t" "${SESSION_DIR}/raw"

# ── Test 12b: the record is replaced as a whole ──
# A `jq` in front of the real one copies the record while the next one is being made.
cat > "${STUB}/jq" <<EOF
#!/bin/bash
case "\$*" in *context_warning*) cp "${RECORD}" "${STATE_DIR}/during.json" ;; esac
exec "$(command -v jq)" "\$@"
EOF
chmod +x "${STUB}/jq"
rm -f "${STUB}/cat"
echo 2 > "${SESSION_DIR}/level"
PATH="${STUB}:${PATH}" run_warn "Read" >/dev/null
if [ "$(jq -r .tier "${STATE_DIR}/during.json" 2>&1) $(jq -r .tier "$RECORD" 2>&1)" = "3 2" ] \
   && [ "$(ls "${STATE_DIR}/telemetry")" = "${TEST_SESSION}-warning.json" ]; then
    pass "the old record stays whole until the new one is there"
else
    fail "record in parts" "during: '$(cat "${STATE_DIR}/during.json" 2>/dev/null)' files: $(ls "${STATE_DIR}/telemetry" | tr '\n' ' ')"
fi
rm -f "${STUB}/jq"

# ── Test 12c: the claim of a call that was stopped does not stay for good ──
# Its age cannot be set from here, so a `find` in front of the real one asks for young files.
echo 2 > "${SESSION_DIR}/level.claimed.1"
echo 3 > "${SESSION_DIR}/level"
run_warn "Read" >/dev/null
YOUNG=$(ls "${SESSION_DIR}" | grep -c '^level.claimed')
printf '#!/bin/bash\nexec "%s" "${@/#+1/-2}"\n' "$(command -v find)" > "${STUB}/find"
chmod +x "${STUB}/find"
echo 4 > "${SESSION_DIR}/level"
PATH="${STUB}:${PATH}" run_warn "Read" >/dev/null
OLD=$(ls "${SESSION_DIR}" | grep -c '^level.claimed')
if [ "$YOUNG $OLD" = "1 0" ]; then
    pass "a young claim stays, an old one is removed"
else
    fail "claims left" "young: $YOUNG (want 1), old: $OLD (want 0)"
fi

# ── Test 13: without jq the hook still ends well and still writes a record ──
echo ""
echo "Test 13: a missing jq does not make the hook fail"
NOJQ="${STATE_DIR}/nojq"
mkdir -p "$NOJQ" "${STATE_DIR}/sessions/unknown"
for TOOL in bash cat tr mv rm mkdir date wc dirname ls sed cp find head stat; do
    ln -sf "$(command -v "$TOOL")" "${NOJQ}/${TOOL}"
done
echo 2 > "${STATE_DIR}/sessions/unknown/level"
printf '{"session_id":"x"}' | PATH="$NOJQ" bash "${PLUGIN_ROOT}/hooks/warn.sh" >/dev/null 2>&1
RC=$?
if [ "$RC" = 0 ] && [ "$(jq -r '"\(.tier) \(.trigger) \(.model)"' "${STATE_DIR}/telemetry/unknown-warning.json" 2>&1)" \
     = "2 new-escalation unknown (unknown window)" ]; then
    pass "exit 0 and a readable record"
else
    fail "missing jq" "rc=$RC record: '$(cat "${STATE_DIR}/telemetry/unknown-warning.json" 2>/dev/null)'"
fi

echo ""
echo "════════════════════════════════════"
TOTAL=$((PASS + FAIL))
echo "Results: ${PASS}/${TOTAL} passed, ${FAIL} failed"
if [ ${#ERRORS[@]} -gt 0 ]; then
    echo ""
    echo "Failures:"
    for err in "${ERRORS[@]}"; do
        echo "  - $err"
    done
fi
echo "════════════════════════════════════"
[ "$FAIL" -gt 0 ] && exit 1
exit 0
