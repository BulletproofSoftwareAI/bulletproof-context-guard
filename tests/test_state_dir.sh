#!/bin/bash
# Context Guard v3.8 — state directory resolution + legacy migration tests
# Through v3.7 state lived in <plugin>/state, so every marketplace update (new
# versioned cache dir) silently discarded the compaction.log that calibrates the
# dynamic threshold. v3.8 moves state to ${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state
# and copies a legacy in-plugin state dir across once.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
REAL_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SANDBOX="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/cg-test-statedir.XXXXXX")" && pwd -P)"
unset CONTEXT_GUARD_STATE_DIR

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

# Build a disposable plugin copy at $1 (hooks/, scripts/, mcp/, manifests).
make_plugin() {
    mkdir -p "$1"
    cp -R "${REAL_ROOT}/hooks" "${REAL_ROOT}/scripts" "${REAL_ROOT}/mcp" "$1/"
    cp "${REAL_ROOT}/plugin.json" "$1/"
    mkdir -p "$1/.claude-plugin"
    cp "${REAL_ROOT}/.claude-plugin/plugin.json" "$1/.claude-plugin/"
}

echo "Context Guard v3.8 — state directory"
echo "────────────────────────────────────"

# ── Test 1: default location follows CLAUDE_CONFIG_DIR, shell and Python agree ──
echo ""
echo "Test 1: shell and Python resolve the same default state dir"
CFG="${SANDBOX}/cfg1"
SH_DIR=$(CLAUDE_CONFIG_DIR="$CFG" PLUGIN_ROOT="$REAL_ROOT" bash -c '. "$PLUGIN_ROOT/hooks/state_dir.sh"; echo "$STATE_DIR"')
PY_DIR=$(cd "${REAL_ROOT}/hooks" && CLAUDE_CONFIG_DIR="$CFG" python3 -c 'from state_dir import resolve_state_dir; print(resolve_state_dir())')
if [ "$SH_DIR" = "${CFG}/context-guard/state" ] && [ "$PY_DIR" = "$SH_DIR" ]; then
    pass "both → \$CLAUDE_CONFIG_DIR/context-guard/state"
else
    fail "resolution" "sh=$SH_DIR py=$PY_DIR"
fi

# ── Test 2: CONTEXT_GUARD_STATE_DIR overrides, in both languages ──
echo ""
echo "Test 2: CONTEXT_GUARD_STATE_DIR overrides the default"
OVR="${SANDBOX}/override"
SH_DIR=$(CONTEXT_GUARD_STATE_DIR="$OVR" PLUGIN_ROOT="$REAL_ROOT" bash -c '. "$PLUGIN_ROOT/hooks/state_dir.sh"; echo "$STATE_DIR"')
PY_DIR=$(cd "${REAL_ROOT}/hooks" && CONTEXT_GUARD_STATE_DIR="$OVR" python3 -c 'from state_dir import resolve_state_dir; print(resolve_state_dir())')
if [ "$SH_DIR" = "$OVR" ] && [ "$PY_DIR" = "$OVR" ]; then
    pass "override honoured by shell and Python"
else
    fail "override" "sh=$SH_DIR py=$PY_DIR"
fi

# ── Test 3: legacy <plugin>/state is migrated once, non-destructively ──
echo ""
echo "Test 3: legacy in-plugin state is copied on first SessionStart"
P3="${SANDBOX}/dirinstall/context-guard"
make_plugin "$P3"
mkdir -p "${P3}/state/telemetry"
printf '[t] [legacy] remaining=12\n' > "${P3}/state/compaction.log"
printf 'legacy-warning\n' > "${P3}/state/warnings.log"
CFG3="${SANDBOX}/cfg3"
printf '{"session_id":"mig-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG3" bash "${P3}/hooks/session_start.sh" >/dev/null 2>&1
NEW="${CFG3}/context-guard/state"
if grep -q 'legacy' "${NEW}/compaction-before-3.10.log" 2>/dev/null \
   && [ -f "${NEW}/.migrated-from-plugin-root" ] \
   && [ -f "${P3}/state/compaction.log" ]; then
    pass "compaction.log copied (then set aside as pre-3.10 samples), marker written, legacy dir left in place"
else
    fail "migration" "new=$(ls -A "$NEW" 2>/dev/null | tr '\n' ' ')"
fi

# ── Test 4: migration runs once and never clobbers newer state ──
echo ""
echo "Test 4: second run does not overwrite state written after migration"
printf '[t] [new] remaining=14\n' > "${NEW}/compaction.log"
printf '[t] [legacy-changed] remaining=99\n' > "${P3}/state/compaction.log"
printf '{"session_id":"mig2-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG3" bash "${P3}/hooks/session_start.sh" >/dev/null 2>&1
if grep -q '\[new\]' "${NEW}/compaction.log" && ! grep -q 'legacy-changed' "${NEW}/compaction.log"; then
    pass "post-migration state preserved"
else
    fail "re-migration" "$(cat "${NEW}/compaction.log")"
fi

# ── Test 5: directory installs never copy an UNRELATED sibling plugin's state ──
echo ""
echo "Test 5: sibling scan is limited to the plugin cache layout"
P5="${SANDBOX}/plugins-dir/context-guard"
make_plugin "$P5"
mkdir -p "${SANDBOX}/plugins-dir/other-plugin/state"
printf 'NOT-OURS\n' > "${SANDBOX}/plugins-dir/other-plugin/state/compaction.log"
CFG5="${SANDBOX}/cfg5"
printf '{"session_id":"sib-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG5" bash "${P5}/hooks/session_start.sh" >/dev/null 2>&1
if ! grep -rq 'NOT-OURS' "${CFG5}/context-guard/state" 2>/dev/null; then
    pass "unrelated sibling state ignored"
else
    fail "sibling leak" "other-plugin state was copied"
fi

# ── Test 6: marketplace cache upgrade carries state from the previous version ──
echo ""
echo "Test 6: cache install inherits state from the previous version dir"
CACHE="${SANDBOX}/home/.claude/plugins/cache/mkt/context-guard"
mkdir -p "${CACHE}/3.7.0/state"
printf '[t] [prev-version] remaining=13\n' > "${CACHE}/3.7.0/state/compaction.log"
make_plugin "${CACHE}/3.8.0"
CFG6="${SANDBOX}/cfg6"
printf '{"session_id":"cache-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG6" bash "${CACHE}/3.8.0/hooks/session_start.sh" >/dev/null 2>&1
if grep -q 'prev-version' "${CFG6}/context-guard/state/compaction-before-3.10.log" 2>/dev/null; then
    pass "3.7.0 cache state carried into the shared state dir"
else
    fail "cache migration" "$(ls -A "${CFG6}/context-guard/state" 2>/dev/null | tr '\n' ' ')"
fi

# ── Test 4b: FIRST migration never overwrites state already in STATE_DIR ──
# Test 4 is guarded by the run-once marker; this one has no marker, so only the
# no-overwrite copy (cp -n) protects the existing file.
echo ""
echo "Test 4b: first-run migration keeps pre-existing state"
P4B="${SANDBOX}/dirinstall-4b/context-guard"
make_plugin "$P4B"
mkdir -p "${P4B}/state"
printf '[t] [legacy4b] remaining=11\n' > "${P4B}/state/compaction.log"
CFG4B="${SANDBOX}/cfg4b"
mkdir -p "${CFG4B}/context-guard/state"
printf '[t] [preexisting] remaining=15\n' > "${CFG4B}/context-guard/state/compaction.log"
printf '{"session_id":"mig4b-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG4B" bash "${P4B}/hooks/session_start.sh" >/dev/null 2>&1
if grep -q 'preexisting' "${CFG4B}/context-guard/state/compaction-before-3.10.log" \
   && ! grep -q 'legacy4b' "${CFG4B}/context-guard/state/compaction-before-3.10.log"; then
    pass "existing compaction.log kept on first migration"
else
    fail "first-run overwrite" "$(cat "${CFG4B}/context-guard/state/compaction-before-3.10.log")"
fi

# ── Test 7: statusline (outside plugin context) and MCP server see the same session ──
echo ""
echo "Test 7: statusline writes where the MCP server reads"
CFG7="${SANDBOX}/cfg7"
SID="agree-$$"
printf '{"session_id":"%s","model":{"display_name":"Test"},"context_window":{"used_percentage":10,"remaining_percentage":90,"context_window_size":200000,"total_input_tokens":20000,"total_output_tokens":0}}' "$SID" \
    | CLAUDE_CONFIG_DIR="$CFG7" bash "${P3}/scripts/statusline.sh" >/dev/null 2>&1
INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}'
CALL="{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"context_budget\",\"arguments\":{\"session_id\":\"${SID}\"}}}"
OUT=$(printf '%s\n%s\n' "$INIT" "$CALL" | CLAUDE_CONFIG_DIR="$CFG7" timeout 10 python3 "${P3}/mcp/server.py" 2>/dev/null \
    | tail -1 | jq -r '.result.content[0].text' 2>/dev/null)
if [ -f "${CFG7}/context-guard/state/sessions/${SID}/raw" ] \
   && echo "$OUT" | jq -e --arg s "$SID" '.session_id == $s' >/dev/null 2>&1 \
   && [ ! -d "${P3}/state/sessions/${SID}" ]; then
    pass "session written to and read from the shared state dir, not the plugin dir"
else
    fail "component agreement" "out='${OUT:0:120}'"
fi

# ── Test 8: the standalone helpers exit 0 on bad input ──
# ADMINISTRATOR.md promises velocity.py / thresholds.py "exit 0 always and never
# block a caller", but env parsing ran at import with no guard (int("abc")
# raised) and the telemetry mkdir was unguarded, so both died with exit 1.
echo ""
echo "Test 8: velocity.py / thresholds.py exit 0 on bad env and an unwritable state dir"
HSTATE="${SANDBOX}/helpers-state"
mkdir -p "$HSTATE"
NOTDIR="${SANDBOX}/not-a-dir"
: > "$NOTDIR"
RC=""
CONTEXT_GUARD_STATE_DIR="$HSTATE" CONTEXT_VELOCITY_WINDOW=abc CONTEXT_VELOCITY_THRESHOLD=x \
    python3 "${REAL_ROOT}/hooks/velocity.py" >/dev/null 2>&1; RC="${RC}$?"
CONTEXT_GUARD_STATE_DIR="$HSTATE" CONTEXT_THRESHOLD_WINDOW=abc CONTEXT_HARD_FLOOR=x CONTEXT_TIER_WARNING=y \
    python3 "${REAL_ROOT}/hooks/thresholds.py" >/dev/null 2>&1; RC="${RC}$?"
CONTEXT_GUARD_STATE_DIR="${NOTDIR}/state" python3 "${REAL_ROOT}/hooks/velocity.py" >/dev/null 2>&1; RC="${RC}$?"
CONTEXT_GUARD_STATE_DIR="${NOTDIR}/state" python3 "${REAL_ROOT}/hooks/thresholds.py" >/dev/null 2>&1; RC="${RC}$?"
VW=$(jq -r '.window_size' "${HSTATE}/telemetry/velocity.json" 2>/dev/null)
TW=$(jq -r '.window_size' "${HSTATE}/telemetry/thresholds.json" 2>/dev/null)
if [ "$RC" = "0000" ] && [ "$VW" = "3" ] && [ "$TW" = "10" ]; then
    pass "all four runs exit 0; bad values fall back to the defaults (3, 10)"
else
    fail "helper exit codes" "rc=$RC velocity.window=$VW thresholds.window=$TW (want 0000, 3, 10)"
fi

# ── Test 9: the standalone helpers exit 0 on a consumption.log that is not UTF-8 ──
# read_text() raised UnicodeDecodeError (a ValueError, not an OSError) on bytes
# that are not valid UTF-8, so both helpers exited 1. A garbage line must be
# skipped like any other unparseable line; valid lines around it still count.
echo ""
echo "Test 9: velocity.py / thresholds.py exit 0 on a non-UTF-8, mixed or empty consumption.log"
T9_OUT=""
t9_case() {   # $1 = case name; consumption.log content comes from stdin (not a pipe: T9_OUT must survive)
    local st="${SANDBOX}/helpers-utf8-$1"
    mkdir -p "$st"
    cat > "${st}/consumption.log"
    CONTEXT_GUARD_STATE_DIR="$st" python3 "${REAL_ROOT}/hooks/velocity.py" >/dev/null 2>&1
    local rv=$?
    CONTEXT_GUARD_STATE_DIR="$st" python3 "${REAL_ROOT}/hooks/thresholds.py" >/dev/null 2>&1
    local rt=$?
    local vs ts vs_list
    vs=$(jq -r '.samples_used' "${st}/telemetry/velocity.json" 2>/dev/null)
    vs_list=$(jq -c '.samples' "${st}/telemetry/velocity.json" 2>/dev/null)
    ts=$(jq -r '.samples_used' "${st}/telemetry/thresholds.json" 2>/dev/null)
    T9_OUT="${T9_OUT}$1:rc=${rv}${rt},v=${vs}${vs_list},t=${ts} "
}
t9_case garbage < <(printf '\xff\xfe\x80\x81 not utf-8\n\xc3\x28\t\xe2\x82\n')
t9_case mixed < <(printf '2026-01-01T00:00:00Z\t4\tRead\n\xff\xfe\x80 garbage\n2026-01-01T00:00:01Z\t1\xff\tEdit\n2026-01-01T00:00:02Z\t8\tBash\n')
t9_case empty < /dev/null
T9_WANT="garbage:rc=00,v=0[],t=0 mixed:rc=00,v=2[4.0,8.0],t=2 empty:rc=00,v=0[],t=0 "
if [ "$T9_OUT" = "$T9_WANT" ]; then
    pass "all three logs exit 0; garbage lines skipped, valid lines kept"
else
    fail "non-UTF-8 consumption.log" "got '${T9_OUT}' want '${T9_WANT}'"
fi

# ── Test 10: migration imports the most recently ACTIVE legacy dir, never a stale one ──
# Candidates used to be ordered by the state directory's own mtime and all
# merged with cp -n, so an old version's state dir whose directory entry was
# touched later (a cache re-extraction, a stray file) won over the live one,
# and its stale files filled every gap. The run-once marker then hid the live
# data for good. The newest file inside each candidate decides now, only that
# candidate is copied, and the marker records the choice and what was skipped.
echo ""
echo "Test 10: the most recently active legacy dir wins; older ones are not merged in"
CACHE10="${SANDBOX}/home10/.claude/plugins/cache/mkt/context-guard"
mkdir -p "${CACHE10}/3.0.0/state/sessions/old" "${CACHE10}/3.7.0/state"
printf '[t] [stale] remaining=40\n' > "${CACHE10}/3.0.0/state/compaction.log"
printf 'stale-only\n' > "${CACHE10}/3.0.0/state/sessions/old/raw"
printf '[t] [live] remaining=12\n' > "${CACHE10}/3.7.0/state/compaction.log"
touch -t 202604071200 "${CACHE10}/3.0.0/state/compaction.log" "${CACHE10}/3.0.0/state/sessions/old/raw"
touch -t 202611301200 "${CACHE10}/3.7.0/state/compaction.log"
# Directory mtimes the other way round: the stale dir looks newer.
touch -t 202611011200 "${CACHE10}/3.7.0/state"
touch -t 202612011200 "${CACHE10}/3.0.0/state"
make_plugin "${CACHE10}/3.8.0"
CFG10="${SANDBOX}/cfg10"
printf '{"session_id":"stale-%s","source":"startup"}' "$$" \
    | CLAUDE_CONFIG_DIR="$CFG10" bash "${CACHE10}/3.8.0/hooks/session_start.sh" >/dev/null 2>&1
NEW10="${CFG10}/context-guard/state"
M10="${NEW10}/.migrated-from-plugin-root"
if grep -q '\[live\]' "${NEW10}/compaction-before-3.10.log" 2>/dev/null \
   && [ ! -e "${NEW10}/sessions/old/raw" ] \
   && grep -q "migrated from: ${CACHE10}/3.7.0/state " "$M10" 2>/dev/null \
   && grep -q "skipped (older activity): ${CACHE10}/3.0.0/state " "$M10" 2>/dev/null; then
    pass "3.7.0 (newest activity) imported alone; 3.0.0 skipped and logged"
else
    fail "stale candidate" "compaction=$(cat "${NEW10}/compaction-before-3.10.log" 2>/dev/null) stale-raw=$([ -e "${NEW10}/sessions/old/raw" ] && echo copied || echo absent) marker=$(tr '\n' '|' < "$M10" 2>/dev/null)"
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
