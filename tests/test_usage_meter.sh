#!/bin/bash
# Context Guard — status line subscription usage meter
# Claude Code passes plan limits to the status line as
# rate_limits.{five_hour,seven_day}.{used_percentage,resets_at}. The sensor
# renders them after the context figures, coloured yellow >=70% and red >=85%,
# shows nothing when rate_limits is absent, and can be switched off.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REAL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SANDBOX="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cg-test-usage.XXXXXX")" && pwd -P)"
trap 'rm -rf "$SANDBOX"' EXIT
# Every run uses the sandbox for state and config, never the caller's.
export CONTEXT_GUARD_STATE_DIR="${SANDBOX}/state"
export CLAUDE_CONFIG_DIR="${SANDBOX}/cfg"
unset CLAUDE_CODE_AUTO_COMPACT_WINDOW CONTEXT_GUARD_USAGE_METER
export TZ=UTC

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

NOW=$(date +%s)
CTX='"context_window":{"used_percentage":10,"remaining_percentage":90,"context_window_size":200000,"total_input_tokens":20000,"total_output_tokens":0}'
YELLOW=$'\033[33m'; RED=$'\033[31m'

# $1 = rate_limits JSON (or empty for none), $2 = optional plugin root
render() {
    local rl="" root="${2:-$REAL_ROOT}"
    [ -n "$1" ] && rl=",\"rate_limits\":$1"
    printf '{"session_id":"usage-%s","model":{"display_name":"Test"},%s%s}' "$$" "$CTX" "$rl" \
        | bash "${root}/scripts/statusline.sh" 2>/dev/null
}

echo "Context Guard — usage meter"
echo "────────────────────────────────────"

# ── Test 1: both windows, weekly reset more than a day away ──
echo ""
echo "Test 1: 5h and weekly windows render with bars, colours and the weekly reset"
OUT=$(render "{\"five_hour\":{\"used_percentage\":42.7,\"resets_at\":$((NOW + 3600))},\"seven_day\":{\"used_percentage\":98,\"resets_at\":$((NOW + 3 * 86400))}}")
if [[ "$OUT" == "Test  10% used (20K)/200K  │  5h ▰▰▱▱▱ 42% · ${RED}wk ▰▰▰▰▰ 98%"$'\033[0m ↻'* ]] \
   && [[ "$OUT" =~ ↻[A-Z][a-z]{2}\ [0-9]{1,2}(am|pm)$ ]]; then
    pass "42% → 2/5 uncoloured, 98% → 5/5 red, reset shown as weekday and hour"
else
    fail "both windows" "$(printf '%q' "$OUT")"
fi

# ── Test 2: colour thresholds ──
echo ""
echo "Test 2: yellow from 70%, red from 85%"
O69=$(render '{"seven_day":{"used_percentage":69}}')
O70=$(render '{"seven_day":{"used_percentage":70}}')
O85=$(render '{"seven_day":{"used_percentage":85}}')
if [[ "$O69" != *$'\033['* ]] && [[ "$O70" == *"${YELLOW}wk ▰▰▰▰▱ 70%"* ]] && [[ "$O85" == *"${RED}wk ▰▰▰▰▱ 85%"* ]]; then
    pass "69% plain, 70% yellow, 85% red"
else
    fail "colours" "69=$(printf '%q' "$O69") 70=$(printf '%q' "$O70") 85=$(printf '%q' "$O85")"
fi

# ── Test 3: only the 5h window, reset within a day ──
echo ""
echo "Test 3: a lone 5h window shows its reset as an hour"
OUT=$(render "{\"five_hour\":{\"used_percentage\":5,\"resets_at\":$((NOW + 7200))}}")
if [[ "$OUT" =~ │\ \ 5h\ ▱▱▱▱▱\ 5%\ ↻[0-9]{1,2}(am|pm)$ ]]; then
    pass "5h segment only, reset as hour"
else
    fail "5h only" "$(printf '%q' "$OUT")"
fi

# ── Test 4: no rate_limits → no meter ──
echo ""
echo "Test 4: nothing is added when rate_limits is absent"
OUT=$(render "")
if [ "$OUT" = "Test  10% used (20K)/200K" ]; then
    pass "line unchanged"
else
    fail "absent" "$(printf '%q' "$OUT")"
fi

# ── Test 5: opt-out via environment and via plugin.json ──
echo ""
echo "Test 5: CONTEXT_GUARD_USAGE_METER=0 and configuration.statusline.usage_meter=false hide the meter"
RLJ='{"seven_day":{"used_percentage":50}}'
OUT_ENV=$(CONTEXT_GUARD_USAGE_METER=0 render "$RLJ")
P5="${SANDBOX}/plugin-optout"
mkdir -p "$P5"
cp -R "${REAL_ROOT}/hooks" "${REAL_ROOT}/scripts" "$P5/"
jq '.configuration.statusline.usage_meter = false' "${REAL_ROOT}/plugin.json" > "${P5}/plugin.json"
OUT_CFG=$(render "$RLJ" "$P5")
OUT_ON=$(render "$RLJ")
if [ "$OUT_ENV" = "Test  10% used (20K)/200K" ] && [ "$OUT_CFG" = "Test  10% used (20K)/200K" ] \
   && [[ "$OUT_ON" == *"wk ▰▰▰▱▱ 50%" ]]; then
    pass "both opt-outs hide it; default shows it"
else
    fail "opt-out" "env=$(printf '%q' "$OUT_ENV") cfg=$(printf '%q' "$OUT_CFG") on=$(printf '%q' "$OUT_ON")"
fi

# ── Test 6: the meter also shows before the first context reading ──
echo ""
echo "Test 6: meter appended to the no-data placeholder"
OUT=$(printf '{"session_id":"usage-nodata-%s","rate_limits":{"seven_day":{"used_percentage":20}}}' "$$" \
    | bash "${REAL_ROOT}/scripts/statusline.sh" 2>/dev/null)
if [ "$OUT" = "⟳ --  │  wk ▰▱▱▱▱ 20%" ]; then
    pass "placeholder carries the meter"
else
    fail "no-data line" "$(printf '%q' "$OUT")"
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
