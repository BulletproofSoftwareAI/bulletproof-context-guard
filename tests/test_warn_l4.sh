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
    rm -rf "$SESSION_DIR"
    rm -f "${STATE_DIR}/telemetry/${TEST_SESSION}-warning.json"
    if [ -f "${STATE_DIR}/warnings.log" ]; then
        grep -v "$TEST_SESSION" "${STATE_DIR}/warnings.log" > "${STATE_DIR}/warnings.log.tmp" 2>/dev/null || true
        mv -f "${STATE_DIR}/warnings.log.tmp" "${STATE_DIR}/warnings.log"
    fi
}
trap cleanup EXIT

pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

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
if echo "$OUT" | grep -q '≤7%' && echo "$OUT" | grep -q 'systemMessage'; then
    pass "L3 announcement delivered (≤7%)"
else
    fail "L3 announcement" "expected ≤7% systemMessage, got: '$OUT'"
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
   && echo "$OUT" | grep -q 'state_saved' \
   && echo "$OUT" | grep -q 'CARRY ON'; then
    pass "L4 announcement delivered (continue-into-compaction + state save)"
else
    fail "L4 announcement" "expected ≤3%/state_saved/CARRY ON, got: '$OUT'"
fi

# ── Test 3: L4 + Task → WARN, NOT blocked (v3.7 inversion) ──
echo ""
echo "Test 3: L4 warns on subagent dispatch but does not refuse it"
rm -f "${SESSION_DIR}/level"            # no new escalation pending
echo 4 > "${SESSION_DIR}/notified"      # high-water mark at L4
OUT=$(run_warn "Task")
# Through v3.6 this was a hard permissionDecision:"deny". That existed to stop a
# returning subagent from tipping the thread into compaction — but compaction is
# now the intended handoff, so refusing delegation at the moment it best conserves
# context was backwards. It is a warning now.
if ! is_deny "$OUT" \
   && echo "$OUT" | jq -e '.hookSpecificOutput.additionalContext | test("dispatch is ALLOWED")' >/dev/null 2>&1; then
    pass "L4 Task dispatch allowed with a warning, not denied"
else
    fail "L4 Task warn" "expected non-deny warning, got: '$OUT'"
fi

# ── Test 3b: the deprecated block schema is gone ──
echo ""
echo "Test 3b: no deprecated top-level decision:block"
if ! echo "$OUT" | jq -e 'has("decision")' >/dev/null 2>&1; then
    pass "deprecated decision field not emitted"
else
    fail "deprecated schema" "still emitting top-level decision: '$OUT'"
fi

# ── Test 4: L4 + non-Task → persistent reminder, NOT blocked (Fix #3) ──
echo ""
echo "Test 4: L4 persistent reminder on non-Task tools"
rm -f "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Read")
if echo "$OUT" | grep -q '≤3% to compaction' \
   && echo "$OUT" | jq -e '.hookSpecificOutput.additionalContext | test("expected handoff")' >/dev/null 2>&1 \
   && ! is_deny "$OUT"; then
    pass "L4 non-Task gets persistent reminder (model-visible), not blocked"
else
    fail "L4 persistent reminder" "got: '$OUT'"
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

# ── Test 6: New L4 escalation announces before the block kicks in ──
echo ""
echo "Test 6: pending L4 escalation announces even for a Task call"
rm -f "${SESSION_DIR}/notified"
echo 4 > "${SESSION_DIR}/level"          # fresh escalation flag present
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Task")
if echo "$OUT" | grep -q 'systemMessage' && echo "$OUT" | grep -q 'CARRY ON'; then
    pass "fresh L4 flag announced (one-shot) ahead of the persistent reminder"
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

# ── Test 8: the L4 dispatch warning is logged to warnings.log ──
echo ""
echo "Test 8: L4 dispatch warning is audited"
rm -f "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
run_warn "Task" >/dev/null
if grep "$TEST_SESSION" "${STATE_DIR}/warnings.log" | grep -q 'trigger=task-dispatch-at-l4'; then
    pass "task-dispatch-at-l4 recorded in warnings.log"
else
    fail "dispatch audit" "no task-dispatch-at-l4 entry in warnings.log"
fi

# ── Test 8b: current subagent tool name "Agent" gets the same dispatch warning ──
# Claude Code renamed the subagent tool Task → Agent. v3.7 matched only "Task",
# so on current builds the dispatch branch never fired.
echo ""
echo "Test 8b: L4 dispatch warning fires for tool_name=Agent"
rm -f "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
OUT=$(run_warn "Agent")
if ! is_deny "$OUT" \
   && echo "$OUT" | jq -e '.hookSpecificOutput.additionalContext | test("dispatch is ALLOWED")' >/dev/null 2>&1; then
    pass "Agent dispatch warned (not denied), same as Task"
else
    fail "Agent tool name" "expected dispatch warning, got: '$OUT'"
fi

# ── Test 8c: state-save instructions work without the memory_scratch tool ──
# memory_scratch comes from an optional external MCP server. Every tier that asks
# for a state save must also name the plain-file fallback in the session dir.
echo ""
echo "Test 8c: L2-L4 name the session-state.md fallback"
MISSING_FB=""
for LVL in 2 3 4; do
    echo "$LVL" > "${SESSION_DIR}/level"
    CTX=$(run_warn "Read" | jq -r '.hookSpecificOutput.additionalContext // ""')
    echo "$CTX" | grep -qF "${SESSION_DIR}/session-state.md" || MISSING_FB="${MISSING_FB} L${LVL}"
done
rm -f "${SESSION_DIR}/level"
echo 4 > "${SESSION_DIR}/notified"
CTX=$(run_warn "Read" | jq -r '.hookSpecificOutput.additionalContext // ""')
echo "$CTX" | grep -qF "${SESSION_DIR}/session-state.md" || MISSING_FB="${MISSING_FB} L4-reminder"
if [ -z "$MISSING_FB" ]; then
    pass "fallback path present in L2, L3, L4 and the L4 reminder"
else
    fail "memory_scratch fallback" "missing in:${MISSING_FB}"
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
run_tuned "Read" | grep -q '≤5% to compaction' || TUNED_MISS="${TUNED_MISS} L4-reminder"
run_tuned "Agent" | grep -q '≤5% to compaction' || TUNED_MISS="${TUNED_MISS} L4-dispatch"
rm -f "${TUNED_ROOT}/hooks/warn.sh" "${TUNED_ROOT}/hooks/state_dir.sh" "${TUNED_ROOT}/plugin.json"
rmdir "${TUNED_ROOT}/hooks" "$TUNED_ROOT" 2>/dev/null
if [ -z "$TUNED_MISS" ]; then
    pass "≤40/20/10/5% quoted in all six messages"
else
    fail "configured distances" "default distance still quoted in:${TUNED_MISS}"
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
