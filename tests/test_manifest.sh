#!/bin/bash
# Context Guard v3.4 — manifest consistency tests
# The plugin carries TWO plugin.json files by design:
#   .claude-plugin/plugin.json — the loader manifest, deliberately minimal
#                                (a `hooks` key here causes silent rejection)
#   plugin.json                — context-guard's own config, read by
#                                statusline.sh / pre_compact.sh / mcp/server.py
# Their `version` fields are synced BY HAND, which drifted in practice. This
# pins them together, and pins the hook events the plugin claims to provide.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

echo "Context Guard v3.4 — manifest consistency"
echo "────────────────────────────────────"

# ── Test 1: the two manifests carry the same version ──
echo ""
echo "Test 1: plugin.json and .claude-plugin/plugin.json versions match"
ROOT_V=$(jq -r '.version' "${PLUGIN_ROOT}/plugin.json")
MANIFEST_V=$(jq -r '.version' "${PLUGIN_ROOT}/.claude-plugin/plugin.json")
# v3.8: marketplace.json drifted too (3.0.0 while the plugin was 3.7.0), so the
# marketplace listing advertised a version users could never update past.
MARKET_V=$(jq -r '.plugins[] | select(.name == "context-guard") | .version' "${PLUGIN_ROOT}/.claude-plugin/marketplace.json")
if [ -n "$ROOT_V" ] && [ "$ROOT_V" = "$MANIFEST_V" ] && [ "$ROOT_V" = "$MARKET_V" ]; then
    pass "plugin.json, loader manifest and marketplace.json all at ${ROOT_V}"
else
    fail "version drift" "root=${ROOT_V} manifest=${MANIFEST_V} marketplace=${MARKET_V}"
fi

# ── Test 1b: CHANGELOG documents the shipped version ──
echo ""
echo "Test 1b: CHANGELOG.md has an entry for the manifest version"
if grep -qE "^## \[?${MANIFEST_V}\]?( |$)" "${PLUGIN_ROOT}/CHANGELOG.md" 2>/dev/null; then
    pass "CHANGELOG entry for ${MANIFEST_V} present"
else
    fail "changelog" "no '## ${MANIFEST_V}' heading in CHANGELOG.md"
fi

# ── Test 2: loader manifest stays minimal ──
# A `hooks` key in .claude-plugin/plugin.json causes silent loader rejection;
# hooks are auto-discovered from hooks/hooks.json instead.
echo ""
echo "Test 2: loader manifest declares no hooks key"
if ! jq -e 'has("hooks")' "${PLUGIN_ROOT}/.claude-plugin/plugin.json" >/dev/null 2>&1; then
    pass "no hooks key in the loader manifest"
else
    fail "manifest rejection risk" ".claude-plugin/plugin.json declares a hooks key"
fi

# ── Test 3: every hook script the plugin registers exists and is executable ──
echo ""
echo "Test 3: registered hook scripts exist and are executable"
MISSING=""
while IFS= read -r cmd; do
    path="${cmd//\$\{CLAUDE_PLUGIN_ROOT\}/$PLUGIN_ROOT}"
    path="${path//\"/}"   # commands quote the placeholder so paths with spaces work
    [ -x "$path" ] || MISSING="${MISSING} ${path}"
done < <(jq -r '.hooks | to_entries[] | .value[].hooks[].command' "${PLUGIN_ROOT}/hooks/hooks.json")
if [ -z "$MISSING" ]; then
    pass "all hook scripts present and executable"
else
    fail "missing hook scripts" "${MISSING}"
fi

# ── Test 4: config keys the scripts read are actually present ──
echo ""
echo "Test 4: plugin.json carries the config the scripts read"
MISSING_KEYS=""
for k in \
    .configuration.thresholds.level_1_distance \
    .configuration.thresholds.level_4_distance \
    .configuration.thresholds.deescalate_confirm \
    .configuration.dynamic_threshold.fallback \
    .configuration.dynamic_threshold.max_sample_remaining \
    .configuration.velocity.escalation_rate ; do
    jq -e "$k" "${PLUGIN_ROOT}/plugin.json" >/dev/null 2>&1 || MISSING_KEYS="${MISSING_KEYS} ${k}"
done
if [ -z "$MISSING_KEYS" ]; then
    pass "all referenced config keys present"
else
    fail "missing config keys" "${MISSING_KEYS}"
fi

echo ""
echo "════════════════════════════════════"
# ── Test T: hook timeouts are seconds (Claude Code reads `timeout` in seconds) ──
echo ""
echo "Test T: every hook timeout is set and between 1 and 120 seconds"
BAD=$(jq -r '[.hooks[][] | .hooks[] | select((.timeout // 0) < 1 or (.timeout // 0) > 120) | .command] | join(", ")' "${PLUGIN_ROOT}/hooks/hooks.json")
if [ -z "$BAD" ]; then
    pass "all hook timeouts are 1-120 s"
else
    fail "hook timeout" "out of range (ms written as s?): $BAD"
fi

TOTAL=$((PASS + FAIL))
echo "Results: ${PASS}/${TOTAL} passed, ${FAIL} failed"
if [ ${#ERRORS[@]} -gt 0 ]; then
    echo ""; echo "Failures:"; for err in "${ERRORS[@]}"; do echo "  - $err"; done
fi
echo "════════════════════════════════════"
[ "$FAIL" -gt 0 ] && exit 1
exit 0
