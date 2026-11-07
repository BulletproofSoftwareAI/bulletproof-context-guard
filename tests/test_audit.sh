#!/bin/bash
# Context Guard v3.8 — optional static session-load audit (scripts/context-audit.py)
# Runs entirely against a synthetic CLAUDE_CONFIG_DIR; a fake `claude` on PATH
# proves the MCP probe stays off unless asked for.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
AUDIT="${PLUGIN_ROOT}/scripts/context-audit.py"
SANDBOX="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cg-test-audit.XXXXXX")" && pwd -P)"
CFG="${SANDBOX}/claude"
FAKEBIN="${SANDBOX}/bin"
PROBE_MARK="${SANDBOX}/probe-called"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

mkdir -p "${CFG}/skills/heavy" "${CFG}/skills/used" "${CFG}/skills/kept" "$FAKEBIN"
printf -- '---\nname: heavy\ndescription: %s\nallowed-tools: Bash\n---\nbody\n' "$(head -c 600 /dev/zero | tr '\0' 'x')" \
    > "${CFG}/skills/heavy/SKILL.md"
printf -- '---\nname: used\ndescription: short\n---\n' > "${CFG}/skills/used/SKILL.md"
printf -- '---\nname: kept\ndescription: short\n---\n' > "${CFG}/skills/kept/SKILL.md"
printf '# test\n' > "${CFG}/CLAUDE.md"
printf '#!/bin/sh\ntouch "%s"\nexit 1\n' "$PROBE_MARK" > "${FAKEBIN}/claude"
chmod +x "${FAKEBIN}/claude"

run_audit() { CLAUDE_CONFIG_DIR="$CFG" PATH="${FAKEBIN}:${PATH}" python3 "$AUDIT" "$@" 2>&1; }

echo "Context Guard v3.8 — context audit"
echo "────────────────────────────────────"

echo ""
echo "Test 1: default run writes a report under the Claude config dir, no probe, no dead-weight"
OUT=$(run_audit)
REPORT=$(ls "${CFG}/context-guard/reports/"context-audit-*.md 2>/dev/null | head -1)
if [ -n "$REPORT" ] && [ ! -e "$PROBE_MARK" ] \
   && grep -q 'Skipped: no "usage_log" configured' "$REPORT" \
   && grep -q 'probe off' "$REPORT"; then
    pass "report at context-guard/reports, probe and dead-weight check off by default"
else
    fail "defaults" "report='${REPORT}' probe=$([ -e "$PROBE_MARK" ] && echo called || echo no) out='${OUT:0:160}'"
fi

echo ""
echo "Test 2: loaded-description metric flags the 600-char skill only"
if grep -q 'chars — .*skills/heavy/SKILL.md' "$REPORT" && ! grep -q 'skills/used/SKILL.md' "$REPORT"; then
    pass "heavy flagged, short skills not"
else
    fail "offenders" "$(grep -A3 'trim candidates' "$REPORT" | tr '\n' ' ')"
fi

echo ""
echo "Test 3: usage_log + keep_always come from config"
printf '{"ts":%s,"slug":"plugin:used"}\n{"ts":1,"slug":"heavy"}\n' "$(date +%s)" > "${SANDBOX}/usage.jsonl"
printf '{"usage_log":"%s","keep_always":["kept"],"report_dir":"%s/r2"}' "${SANDBOX}/usage.jsonl" "$SANDBOX" \
    > "${SANDBOX}/audit.json"
OUT=$(CONTEXT_GUARD_AUDIT_CONFIG="${SANDBOX}/audit.json" run_audit)
R2=$(ls "${SANDBOX}/r2/"context-audit-*.md 2>/dev/null | head -1)
# heavy's only use is outside the window, used is used, kept is on the keep-list.
if [ -n "$R2" ] && grep -q '^- heavy$' "$R2" && ! grep -q '^- used$' "$R2" && ! grep -q '^- kept$' "$R2"; then
    pass "unused = [heavy]; in-window use and keep-list respected"
else
    fail "dead-weight" "out='${OUT:0:160}' report=$(grep -A6 'Archive candidates' "$R2" 2>/dev/null | tr '\n' ' ')"
fi

echo ""
echo "Test 4: --probe is the only way the MCP probe runs"
rm -f "$PROBE_MARK"
OUT=$(run_audit --probe --stdout)
if [ -e "$PROBE_MARK" ] && echo "$OUT" | grep -q 'Probe failed'; then
    pass "--probe invoked claude (fake) and reported the failure cleanly"
else
    fail "probe opt-in" "probe=$([ -e "$PROBE_MARK" ] && echo called || echo no) out='${OUT:0:160}'"
fi

echo ""
echo "Test 5: a malformed config is ignored, not fatal"
printf 'not json' > "${SANDBOX}/bad.json"
OUT=$(CONTEXT_GUARD_AUDIT_CONFIG="${SANDBOX}/bad.json" run_audit --stdout)
RC=$?
if [ "$RC" -eq 0 ] && echo "$OUT" | grep -q 'ignoring unreadable config'; then
    pass "warning printed, exit 0, defaults used"
else
    fail "bad config" "rc=$RC out='${OUT:0:160}'"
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
