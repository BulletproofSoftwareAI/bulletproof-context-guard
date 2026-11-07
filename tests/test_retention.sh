#!/bin/bash
# Context Guard v3.4 — state retention tests
# Session dirs were pruned at 24h, but warnings.log and state/telemetry/ were
# never touched, so before the fix both grew without bound: hundreds of
# kilobytes of warnings and hundreds of telemetry files, most older than a week.
# Housekeeping now runs in session_start.sh. compaction.log must stay exempt —
# it is the dynamic-threshold learning corpus.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# v3.8: state lives outside the plugin directory. Every test runs against a
# fresh, isolated state dir so it can never touch a real user's state, even
# when CONTEXT_GUARD_STATE_DIR is set in the caller's environment.
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-state.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"
CONFIG="${PLUGIN_ROOT}/plugin.json"
WARN_LOG="${STATE_DIR}/warnings.log"
TEST_SESSION="testret-$$-$(date +%s)"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

# Preserve everything this test perturbs.
#
# INCIDENT 2026-08-22: an earlier version backed up only warnings.log, but Test 4
# drives the rotation with a 1-byte cap — which rotates EVERY log in the loop,
# not just the one under test. compaction-skipped.log was rotated away and its
# 13,593 bytes of real audit history were lost (the file is gitignored, so there
# was no second copy). Snapshot every file this test can touch, restore all of
# them unconditionally, and never assume a low cap only affects the file you are
# currently asserting on.
PERTURBED=(
    "$CONFIG"
    "${STATE_DIR}/warnings.log"          "${STATE_DIR}/warnings.log.1"
    "${STATE_DIR}/compaction-skipped.log" "${STATE_DIR}/compaction-skipped.log.1"
    "${STATE_DIR}/compaction.log"         "${STATE_DIR}/compaction.log.1"
)
for f in "${PERTURBED[@]}"; do
    [ -f "$f" ] && cp -p "$f" "${f}.rettest-bak"
done
cleanup() {
    for f in "${PERTURBED[@]}"; do
        if [ -f "${f}.rettest-bak" ]; then
            mv -f "${f}.rettest-bak" "$f"
        else
            rm -f "$f"          # did not exist before the test
        fi
    done
    rm -rf "${STATE_DIR}/sessions/${TEST_SESSION}"
    rm -f "${STATE_DIR}/telemetry/${TEST_SESSION}-aged.json" "${STATE_DIR}/telemetry/${TEST_SESSION}-fresh.json"
}
trap cleanup EXIT

fire_session_start() {
    printf '{"session_id":"%s","source":"startup"}' "$TEST_SESSION" \
        | bash "${PLUGIN_ROOT}/hooks/session_start.sh" >/dev/null 2>&1
}

echo "Context Guard v3.4 — state retention"
echo "────────────────────────────────────"

# ── Test 1: warnings.log rotates once it exceeds the cap ──
echo ""
echo "Test 1: oversized warnings.log rotates to .1"
jq '.configuration.retention.warnings_log_max_bytes = 512' "${CONFIG}.rettest-bak" > "$CONFIG"
rm -f "${WARN_LOG}.1"
head -c 4096 /dev/zero | tr '\0' 'x' > "$WARN_LOG"
fire_session_start
NEW_SIZE=$(wc -c < "$WARN_LOG" 2>/dev/null | tr -d ' ')
if [ -f "${WARN_LOG}.1" ] && [ "$NEW_SIZE" = "0" ]; then
    pass "rotated: live log truncated, previous generation preserved ($(wc -c < "${WARN_LOG}.1" | tr -d ' ') bytes)"
else
    fail "rotation" "warnings.log.1 exists=$([ -f "${WARN_LOG}.1" ] && echo y || echo n), live size=${NEW_SIZE}"
fi

# ── Test 2: a log under the cap is left alone ──
echo ""
echo "Test 2: under-cap log is not rotated"
jq '.configuration.retention.warnings_log_max_bytes = 1048576' "${CONFIG}.rettest-bak" > "$CONFIG"
rm -f "${WARN_LOG}.1"
printf 'small log line\n' > "$WARN_LOG"
fire_session_start
if [ ! -f "${WARN_LOG}.1" ] && [ "$(wc -c < "$WARN_LOG" | tr -d ' ')" -gt 0 ]; then
    pass "left intact below the cap"
else
    fail "premature rotation" "rotated a $(wc -c < "$WARN_LOG" | tr -d ' ')-byte log"
fi

# ── Test 3: aged telemetry pruned, fresh telemetry kept ──
echo ""
echo "Test 3: telemetry older than the window is pruned, recent kept"
mkdir -p "${STATE_DIR}/telemetry"
AGED="${STATE_DIR}/telemetry/${TEST_SESSION}-aged.json"
FRESH="${STATE_DIR}/telemetry/${TEST_SESSION}-fresh.json"
printf '{"type":"context_warning"}' > "$AGED"
printf '{"type":"context_warning"}' > "$FRESH"
touch -t "$(date -v-30d '+%Y%m%d%H%M' 2>/dev/null || date -d '30 days ago' '+%Y%m%d%H%M')" "$AGED"
fire_session_start
if [ ! -f "$AGED" ] && [ -f "$FRESH" ]; then
    pass "30-day-old event pruned, today's event kept"
else
    fail "telemetry prune" "aged exists=$([ -f "$AGED" ] && echo y || echo n), fresh exists=$([ -f "$FRESH" ] && echo y || echo n)"
fi

# ── Test 3b: compaction-skipped.log is bounded too ──
# It is the audit trail for compactions rejected as non-auto samples, and grows
# on the same events warnings.log does.
echo ""
echo "Test 3b: compaction-skipped.log rotates at the same cap"
SKIPPED="${STATE_DIR}/compaction-skipped.log"
jq '.configuration.retention.warnings_log_max_bytes = 512' "${CONFIG}.rettest-bak" > "$CONFIG"
rm -f "${SKIPPED}.1"
head -c 4096 /dev/zero | tr '\0' 'y' > "$SKIPPED"
fire_session_start
SK_SIZE=$(wc -c < "$SKIPPED" 2>/dev/null | tr -d ' ')
if [ -f "${SKIPPED}.1" ] && [ "$SK_SIZE" = "0" ]; then
    pass "rotated to .1, live log truncated"
else
    fail "skipped-log rotation" ".1 exists=$([ -f "${SKIPPED}.1" ] && echo y || echo n), live size=${SK_SIZE}"
fi

# ── Test 4: compaction.log is EXEMPT (it is the learning corpus) ──
echo ""
echo "Test 4: compaction.log is never rotated or pruned"
COMPACT_BEFORE=$(wc -l < "${STATE_DIR}/compaction.log" 2>/dev/null | tr -d ' ')
jq '.configuration.retention.warnings_log_max_bytes = 1' "${CONFIG}.rettest-bak" > "$CONFIG"
fire_session_start
COMPACT_AFTER=$(wc -l < "${STATE_DIR}/compaction.log" 2>/dev/null | tr -d ' ')
if [ "$COMPACT_BEFORE" = "$COMPACT_AFTER" ] && [ ! -f "${STATE_DIR}/compaction.log.1" ]; then
    pass "compaction.log untouched (${COMPACT_AFTER} lines) even at a 1-byte cap"
else
    fail "corpus damaged" "before=${COMPACT_BEFORE} after=${COMPACT_AFTER}"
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
