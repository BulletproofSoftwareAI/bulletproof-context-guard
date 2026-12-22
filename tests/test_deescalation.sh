#!/bin/bash
# Context Guard v3.3 — tier de-escalation tests
# Through v3.2 `notified` was a monotonic high-water mark reset only by
# pre_compact.sh, so any usage drop that did NOT fire PreCompact (Claude Code's
# time_based_microcompact, or a transient velocity bump) pinned the session at
# the higher tier permanently (e.g. a session enforcing L2 while its true level
# was 1).
# These tests prove the tier can now fall, that it falls only after
# DEESC_CONFIRM consecutive confirmations, and that falling is silent.

set -uo pipefail

# Pin the effective window to the fixtures' context_window_size so the tier math
# does not depend on the operator's real settings.json.
export CLAUDE_CODE_AUTO_COMPACT_WINDOW=1000000

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# v3.8: state lives outside the plugin directory. Every test runs against a
# fresh, isolated state dir so it can never touch a real user's state, even
# when CONTEXT_GUARD_STATE_DIR is set in the caller's environment.
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-state.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"
COMPACTION_LOG="${STATE_DIR}/compaction.log"
TEST_SESSION="testdeesc-$$-$(date +%s)"
SESSION_DIR="${STATE_DIR}/sessions/${TEST_SESSION}"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

[ -f "$COMPACTION_LOG" ] && cp "$COMPACTION_LOG" "${COMPACTION_LOG}.deesctest-bak"
cleanup() {
    rm -rf "$SESSION_DIR"
    if [ -f "${COMPACTION_LOG}.deesctest-bak" ]; then
        mv -f "${COMPACTION_LOG}.deesctest-bak" "$COMPACTION_LOG"
    else
        rm -f "$COMPACTION_LOG"
    fi
    rm -f "${STATE_DIR}/telemetry/${TEST_SESSION}-warning.json"
    if [ -f "${STATE_DIR}/warnings.log" ]; then
        grep -v "$TEST_SESSION" "${STATE_DIR}/warnings.log" > "${STATE_DIR}/warnings.log.tmp" 2>/dev/null || true
        mv -f "${STATE_DIR}/warnings.log.tmp" "${STATE_DIR}/warnings.log"
    fi
}
trap cleanup EXIT

run_statusline() { echo "$1" | bash "${PLUGIN_ROOT}/scripts/statusline.sh" >/dev/null 2>&1; }
tier_now()  { cat "${SESSION_DIR}/notified" 2>/dev/null || echo "none"; }
deesc_now() { cat "${SESSION_DIR}/deesc" 2>/dev/null || echo 0; }

# input: remaining%, total_input_tokens, window_size
make_input() {
    local r="$1" ti="$2" w="$3"
    printf '{"session_id":"%s","model":{"display_name":"Opus 4.8 (1M context)"},"context_window":{"remaining_percentage":%d,"used_percentage":%d,"total_input_tokens":%d,"total_output_tokens":0,"context_window_size":%d}}' \
        "$TEST_SESSION" "$r" "$((100 - r))" "$ti" "$w"
}

# Clean threshold fixture: samples 14 and 10 (0 is filtered out) → threshold 12.
printf '[t] [x] remaining=0 thread=main\n[t] [x] remaining=14 thread=main\n[t] [x] remaining=10 thread=main\n' > "$COMPACTION_LOG"

echo "Context Guard v3.3 — tier de-escalation"
echo "Session: ${TEST_SESSION}"
echo "────────────────────────────────────"

# ── Test 1: climb to L4 ──
echo ""
echo "Test 1: climbs to L4 at 3% remaining"
rm -rf "$SESSION_DIR"
run_statusline "$(make_input 3 970000 1000000)"
if [ "$(tier_now)" = "4" ]; then
    pass "escalated to L4"
else
    fail "climb" "expected notified=4, got $(tier_now)"
fi

# ── Test 2: one low reading is NOT enough (hysteresis) ──
echo ""
echo "Test 2: a single lower reading does not relax the tier"
rm -f "${SESSION_DIR}/level"          # consume the climb announcement
run_statusline "$(make_input 40 600000 1000000)"
if [ "$(tier_now)" = "4" ] && [ "$(deesc_now)" = "1" ]; then
    pass "still enforcing L4, drop pending (deesc=1)"
else
    fail "hysteresis" "notified=$(tier_now) deesc=$(deesc_now), want 4 / 1"
fi

# ── Test 3: second confirmation relaxes the tier ──
echo ""
echo "Test 3: second consecutive lower reading relaxes L4 → L1"
run_statusline "$(make_input 40 600000 1000000)"
if [ "$(tier_now)" = "1" ] && [ "$(deesc_now)" = "0" ]; then
    pass "relaxed to L1, counter cleared"
else
    fail "de-escalation" "notified=$(tier_now) deesc=$(deesc_now), want 1 / 0"
fi

# ── Test 4: relaxing is SILENT (no re-announcement) ──
echo ""
echo "Test 4: de-escalation writes no level flag"
if [ ! -f "${SESSION_DIR}/level" ]; then
    pass "no level flag written on the way down"
else
    fail "silent drop" "level flag present: $(cat "${SESSION_DIR}/level")"
fi

# ── Test 5: flapping does not relax prematurely ──
echo ""
echo "Test 5: a bounce back up cancels the pending drop"
rm -rf "$SESSION_DIR"
run_statusline "$(make_input 3 970000 1000000)"   # L4
rm -f "${SESSION_DIR}/level"
run_statusline "$(make_input 40 600000 1000000)"  # low  → deesc=1
run_statusline "$(make_input 3 970000 1000000)"   # back → cancel
BOUNCE_DEESC=$(deesc_now)
run_statusline "$(make_input 40 600000 1000000)"  # low  → deesc=1 again, NOT 2
if [ "$BOUNCE_DEESC" = "0" ] && [ "$(tier_now)" = "4" ] && [ "$(deesc_now)" = "1" ]; then
    pass "counter reset on bounce; still L4 after the next low reading"
else
    fail "flap guard" "bounce deesc=$BOUNCE_DEESC, notified=$(tier_now), deesc=$(deesc_now)"
fi

# ── Test 6: dropping to L0 removes the tier entirely ──
echo ""
echo "Test 6: falling to L0 clears notified"
rm -rf "$SESSION_DIR"
run_statusline "$(make_input 3 970000 1000000)"   # L4
rm -f "${SESSION_DIR}/level"
run_statusline "$(make_input 80 200000 1000000)"
run_statusline "$(make_input 80 200000 1000000)"
if [ "$(tier_now)" = "none" ]; then
    pass "notified removed at L0"
else
    fail "L0 clear" "expected no notified file, got $(tier_now)"
fi

# ── Test 7: integration — warn.sh goes quiet once the tier relaxes ──
# At L4 with nothing saved one reminder is due REMIND_AFTER calls after the
# announcement. A session that has relaxed to a lower tier must not get it.
echo ""
echo "Test 7: warn.sh goes silent after the tier relaxes"
rm -rf "$SESSION_DIR"
run_statusline "$(make_input 3 970000 1000000)"   # L4
rm -f "${SESSION_DIR}/level"
calls() { # $1 = number of tool calls; prints the last hook output
    local i out=""
    for ((i = 0; i < $1; i++)); do
        out=$(printf '{"session_id":"%s","tool_name":"Task"}' "$TEST_SESSION" | bash "${PLUGIN_ROOT}/hooks/warn.sh")
    done
    printf '%s' "$out"
}
echo 4 > "${SESSION_DIR}/level"
calls 5 >/dev/null                  # announcement and 4 more calls
run_statusline "$(make_input 3 971000 1000000)"   # a later model step
AT_L4=$(calls 1)                    # due now
rm -f "${SESSION_DIR}/l4_reminded"
echo 4 > "${SESSION_DIR}/level"     # a second climb into L4
calls 5 >/dev/null                  # the next call would remind
run_statusline "$(make_input 3 972000 1000000)"
run_statusline "$(make_input 80 200000 1000000)"
run_statusline "$(make_input 80 200000 1000000)"
AFTER=$(calls 1)
# Never a refusal, at either tier.
DENIED=$(printf '%s\n%s' "$AT_L4" "$AFTER" | grep -c 'permissionDecision' || true)
if [ -n "$AT_L4" ] && [ "$AT_L4" != '{}' ] && [ "$AFTER" = '{}' ] && [ "$DENIED" -eq 0 ]; then
    pass "reminder fires at L4, silent after relax, never a refusal"
else
    fail "stuck-L4 regression" "at L4='$AT_L4' after relax='$AFTER' denials=$DENIED"
fi

echo ""
echo "════════════════════════════════════"
TOTAL=$((PASS + FAIL))
echo "Results: ${PASS}/${TOTAL} passed, ${FAIL} failed"
if [ ${#ERRORS[@]} -gt 0 ]; then
    echo ""; echo "Failures:"; for err in "${ERRORS[@]}"; do echo "  - $err"; done
fi
echo "════════════════════════════════════"
[ "$FAIL" -gt 0 ] && exit 1
exit 0
