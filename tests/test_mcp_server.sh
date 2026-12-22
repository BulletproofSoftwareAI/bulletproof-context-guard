#!/bin/bash
# Context Guard v3.4 — MCP stdio server tests
# The server spoke ONLY LSP-style `Content-Length:` framing. Current MCP stdio
# transport is newline-delimited JSON, so every message fell through the header
# check and was discarded silently — no output, no error, exit 0. That is why
# the server appeared not to respond to `initialize`; it was NOT a plugin-runtime
# dependency, which is what the earlier diagnosis assumed.
# These tests pin both framings and keep .mcp.json honest about what exists.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
SERVER="${PLUGIN_ROOT}/mcp/server.py"
# v3.8: state lives outside the plugin directory. Every test runs against a
# fresh, isolated state dir so it can never touch a real user's state, even
# when CONTEXT_GUARD_STATE_DIR is set in the caller's environment.
CONTEXT_GUARD_STATE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-state.XXXXXX")"
export CONTEXT_GUARD_STATE_DIR
STATE_DIR="$CONTEXT_GUARD_STATE_DIR"

PASS=0; FAIL=0; ERRORS=()
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); ERRORS+=("$1: $2"); printf '  ✗ %s — %s\n' "$1" "$2"; }

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}'
LIST='{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
CALL='{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"context_budget","arguments":{}}}'

echo "Context Guard v3.4 — MCP stdio server"
echo "────────────────────────────────────"

# ── Test 1: NDJSON initialize (the framing that was silently dropped) ──
echo ""
echo "Test 1: responds to initialize over NDJSON"
OUT=$(printf '%s\n' "$INIT" | timeout 10 python3 "$SERVER" 2>/dev/null | head -1)
if echo "$OUT" | jq -e '.result.serverInfo.name == "context-guard-mcp"' >/dev/null 2>&1; then
    pass "NDJSON initialize answered"
else
    fail "NDJSON initialize" "no valid response, got: '${OUT:0:120}'"
fi

# ── Test 2: Content-Length framing still works (no regression) ──
echo ""
echo "Test 2: still answers Content-Length (LSP) framing"
OUT=$(printf 'Content-Length: %d\r\n\r\n%s' "${#INIT}" "$INIT" | timeout 10 python3 "$SERVER" 2>/dev/null | tail -1)
if echo "$OUT" | jq -e '.result.serverInfo.name == "context-guard-mcp"' >/dev/null 2>&1; then
    pass "LSP initialize answered"
else
    fail "LSP initialize" "no valid response, got: '${OUT:0:120}'"
fi

# ── Test 3: reply framing matches the client's framing ──
echo ""
echo "Test 3: LSP client gets a Content-Length reply, NDJSON client does not"
LSP_RAW=$(printf 'Content-Length: %d\r\n\r\n%s' "${#INIT}" "$INIT" | timeout 10 python3 "$SERVER" 2>/dev/null)
ND_RAW=$(printf '%s\n' "$INIT" | timeout 10 python3 "$SERVER" 2>/dev/null)
if echo "$LSP_RAW" | grep -q '^Content-Length:' && ! echo "$ND_RAW" | grep -q '^Content-Length:'; then
    pass "reply framing mirrors the request"
else
    fail "framing mirror" "lsp_has_header=$(echo "$LSP_RAW" | grep -c '^Content-Length:') ndjson_has_header=$(echo "$ND_RAW" | grep -c '^Content-Length:')"
fi

# ── Test 4: tools/list returns exactly what .mcp.json advertises ──
# .mcp.json previously declared 4 tools while only 1 existed.
echo ""
echo "Test 4: .mcp.json tool list matches tools/list"
DECLARED=$(jq -r '.mcpServers["context-budget"].tools | sort | join(",")' "${PLUGIN_ROOT}/.mcp.json")
ACTUAL=$(printf '%s\n%s\n' "$INIT" "$LIST" | timeout 10 python3 "$SERVER" 2>/dev/null \
    | tail -1 | jq -r '[.result.tools[].name] | sort | join(",")')
if [ -n "$ACTUAL" ] && [ "$DECLARED" = "$ACTUAL" ]; then
    pass "manifest and server agree: [$ACTUAL]"
else
    fail "manifest drift" "declared=[$DECLARED] implemented=[$ACTUAL]"
fi

# ── Test 5: tools/call returns a real payload ──
# The isolated state dir starts empty, so seed one minimal session for the
# no-argument call (it picks the most recent session) to find.
LATEST_DIR="${STATE_DIR}/sessions/testlatest-$$"
mkdir -p "$LATEST_DIR"
printf '{"session_id":"testlatest-%s","model":{"display_name":"Test"},"context_window":{"used_percentage":12,"remaining_percentage":88,"context_window_size":200000}}' "$$" \
    > "${LATEST_DIR}/raw"
echo ""
echo "Test 5: context_budget round-trips a usable result"
PAYLOAD=$(printf '%s\n%s\n' "$INIT" "$CALL" | timeout 10 python3 "$SERVER" 2>/dev/null \
    | tail -1 | jq -r '.result.content[0].text' 2>/dev/null)
if echo "$PAYLOAD" | jq -e '(.escalation.tier != null) and ((.compartments | keys | length) == 5)' >/dev/null 2>&1; then
    pass "returns escalation tier + 5 compartments"
else
    fail "tools/call" "unusable payload: '${PAYLOAD:0:120}'"
fi

# ── Test 6: unknown method does not crash the loop ──
echo ""
echo "Test 6: unknown method yields an error, not a crash"
OUT=$(printf '%s\n%s\n%s\n' "$INIT" '{"jsonrpc":"2.0","id":9,"method":"no/such"}' "$LIST" \
    | timeout 10 python3 "$SERVER" 2>/dev/null)
if echo "$OUT" | jq -se 'map(select(.id == 9)) | .[0].error.code == -32601' >/dev/null 2>&1 \
   && echo "$OUT" | jq -se 'map(select(.id == 2)) | length == 1' >/dev/null 2>&1; then
    pass "error returned and the loop kept serving"
else
    fail "unknown method" "got: '${OUT:0:160}'"
fi

# ── Tests 7-9: compartment analysis, on a deterministic fixture ──
# The analyzer assumed a transcript schema Claude Code does not use ("human"
# type, top-level tool_use/tool_result/tool_name), so tool_results and
# file_contents were ALWAYS 0 and working_memory absorbed everything.
FIX_SESSION="testmcp-$$-$(date +%s)"
FIX_DIR="${STATE_DIR}/sessions/${FIX_SESSION}"
FIX_TRANSCRIPT="${FIX_DIR}/transcript.jsonl"
mkdir -p "$FIX_DIR"
cleanup_fixture() { rm -rf "$FIX_DIR"; }
trap cleanup_fixture EXIT

# Real schema: tool traffic in .message.content[]; tool_result keyed by
# tool_use_id; attachment rows are hook/system injections.
{
  printf '{"type":"system","content":"SYSTEM PROMPT %s"}\n' "$(head -c 400 /dev/zero | tr '\0' 's')"
  printf '{"type":"attachment","attachment":{"type":"hook_success","stdout":"%s"}}\n' "$(head -c 400 /dev/zero | tr '\0' 'h')"
  printf '{"type":"user","message":{"content":[{"type":"text","text":"%s"}]}}\n' "$(head -c 400 /dev/zero | tr '\0' 'u')"
  printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu_read","name":"Read","input":{"file_path":"/x"}}]}}\n'
  printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu_read","content":"%s"}]}}\n' "$(head -c 800 /dev/zero | tr '\0' 'f')"
  printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"tu_bash","name":"Bash","input":{"command":"ls"}}]}}\n'
  printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"tu_bash","content":"%s"}]}}\n' "$(head -c 600 /dev/zero | tr '\0' 'b')"
  printf '{"type":"ai-title","title":"ignored metadata row"}\n'
  # ── cache fixture (Tests 10-11) ──
  # Content is empty so these rows add no compartment chars; only `usage` counts.
  # Turn 1 primes the cache (unavoidable). Turn 3 re-primes it — that is the one
  # mid-session BREAK. Turns 2 and 4 are ordinary warm turns.
  printf '{"type":"assistant","message":{"content":[],"usage":{"input_tokens":5,"cache_creation_input_tokens":50000,"cache_read_input_tokens":0,"output_tokens":10}}}\n'
  printf '{"type":"assistant","message":{"content":[],"usage":{"input_tokens":2,"cache_creation_input_tokens":500,"cache_read_input_tokens":50000,"output_tokens":10}}}\n'
  printf '{"type":"assistant","message":{"content":[],"usage":{"input_tokens":2,"cache_creation_input_tokens":30000,"cache_read_input_tokens":1000,"output_tokens":10}}}\n'
  printf '{"type":"assistant","message":{"content":[],"usage":{"input_tokens":2,"cache_creation_input_tokens":400,"cache_read_input_tokens":81000,"output_tokens":10}}}\n'
} > "$FIX_TRANSCRIPT"

printf '{"transcript_path":"%s","model":{"display_name":"Opus 5"},"context_window":{"total_input_tokens":100000,"total_output_tokens":0,"context_window_size":1000000,"used_percentage":10,"remaining_percentage":90}}' \
    "$FIX_TRANSCRIPT" > "${FIX_DIR}/raw"
printf '{"remaining_percentage":80,"used_percentage":20,"effective_window":500000,"tokens":100000}' > "${FIX_DIR}/effective"

FIX_CALL="{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"context_budget\",\"arguments\":{\"session_id\":\"${FIX_SESSION}\"}}}"
FIX_OUT=$(printf '%s\n%s\n' "$INIT" "$FIX_CALL" | timeout 10 python3 "$SERVER" 2>/dev/null \
    | tail -1 | jq -r '.result.content[0].text' 2>/dev/null)

echo ""
echo "Test 7: tool_results and file_contents are no longer pinned at zero"
if echo "$FIX_OUT" | jq -e '.compartments.tool_results.tokens > 0 and .compartments.file_contents.tokens > 0' >/dev/null 2>&1; then
    pass "Read result → file_contents, Bash result → tool_results"
else
    fail "compartment regression" "$(echo "$FIX_OUT" | jq -c '.compartments|to_entries|map({(.key):.value.tokens})|add' 2>/dev/null)"
fi

echo ""
echo "Test 8: compartments sum to tokens_used"
if echo "$FIX_OUT" | jq -e '([.compartments[].tokens]|add) == .summary.tokens_used' >/dev/null 2>&1; then
    pass "sum == tokens_used ($(echo "$FIX_OUT" | jq -r '.summary.tokens_used'))"
else
    fail "normalisation" "sum=$(echo "$FIX_OUT" | jq -r '[.compartments[].tokens]|add') used=$(echo "$FIX_OUT" | jq -r '.summary.tokens_used')"
fi

echo ""
echo "Test 9: reports the EFFECTIVE window, not the model window"
if echo "$FIX_OUT" | jq -e '.summary.window_size == 500000 and .summary.used_percentage == 20' >/dev/null 2>&1; then
    pass "500K effective window honoured (raw said 1M)"
else
    fail "window rebasing" "$(echo "$FIX_OUT" | jq -c '.summary' 2>/dev/null)"
fi

echo ""
echo "Test 10: cache totals are measured, not discarded"
# cache_creation/cache_read were read into locals and thrown away, so the largest
# component of a long session's input bill was invisible.
if echo "$FIX_OUT" | jq -e '.cache.turns_measured == 4 and .cache.cache_creation_tokens == 80900 and .cache.cache_read_tokens == 132000' >/dev/null 2>&1; then
    pass "4 turns totalled (creation=80900 read=132000 hit=$(echo "$FIX_OUT" | jq -r '.cache.hit_ratio'))"
else
    fail "cache totals" "$(echo "$FIX_OUT" | jq -c '.cache|{turns_measured,cache_creation_tokens,cache_read_tokens}' 2>/dev/null)"
fi

echo ""
echo "Test 11: the initial prime is not counted as a break, a re-prime is"
if echo "$FIX_OUT" | jq -e '.cache.mid_session_breaks == 1 and .cache.break_tokens == 30000' >/dev/null 2>&1; then
    pass "1 break of 30000 tokens; turn-1 prime excluded"
else
    fail "break detection" "$(echo "$FIX_OUT" | jq -c '.cache|{mid_session_breaks,break_tokens}' 2>/dev/null)"
fi

# ── Tests 12-16: untrusted session_id is contained (security fix, v3.8) ──
# session_id is a tool argument. Live v3.7 joined it straight onto SESSIONS_DIR,
# so "../x" escaped the state dir and an absolute path replaced it outright,
# returning any readable JSON file to the caller; the same id reached the
# telemetry writer as an arbitrary file write. safe_child() must refuse both.
OUTSIDE_DIR="${STATE_DIR}/outside-secret"
mkdir -p "$OUTSIDE_DIR"
printf '{"session_id":"leaked","marker":"OUTSIDE-SENTINEL","context_window":{"used_percentage":1,"remaining_percentage":99,"context_window_size":1000}}' \
    > "${OUTSIDE_DIR}/raw"

call_with_session() { # $1 = JSON-encoded session_id
    printf '%s\n%s\n' "$INIT" \
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"context_budget\",\"arguments\":{\"session_id\":$1}}}" \
        | timeout 10 python3 "$SERVER" 2>/dev/null | tail -1 | jq -r '.result.content[0].text' 2>/dev/null
}

echo ""
echo "Test 12: '../' session_id is refused, outside file is not read"
OUT=$(call_with_session '"../outside-secret"')
if echo "$OUT" | jq -e '.error == "Invalid session_id"' >/dev/null 2>&1 && ! echo "$OUT" | grep -q 'OUTSIDE-SENTINEL\|leaked'; then
    pass "../outside-secret → Invalid session_id"
else
    fail "traversal ../" "got: '${OUT:0:160}'"
fi

echo ""
echo "Test 13: deep '../../..' and absolute session_ids are refused"
OUT_DEEP=$(call_with_session '"../../../../etc"')
OUT_ABS=$(call_with_session "\"${OUTSIDE_DIR}\"")
if echo "$OUT_DEEP" | jq -e '.error == "Invalid session_id"' >/dev/null 2>&1 \
   && echo "$OUT_ABS" | jq -e '.error == "Invalid session_id"' >/dev/null 2>&1; then
    pass "../../../../etc and absolute path → Invalid session_id"
else
    fail "traversal deep/absolute" "deep='${OUT_DEEP:0:80}' abs='${OUT_ABS:0:80}'"
fi

echo ""
echo "Test 14: a symlink inside sessions/ pointing outward is refused"
LINK_ID="testlink-$$"
ln -s "$OUTSIDE_DIR" "${STATE_DIR}/sessions/${LINK_ID}"
OUT=$(call_with_session "\"${LINK_ID}\"")
rm -f "${STATE_DIR}/sessions/${LINK_ID}"
if echo "$OUT" | jq -e '.error == "Invalid session_id"' >/dev/null 2>&1 && ! echo "$OUT" | grep -q 'OUTSIDE-SENTINEL\|leaked'; then
    pass "symlinked session dir → Invalid session_id"
else
    fail "symlink escape" "got: '${OUT:0:160}'"
fi

echo ""
echo "Test 15: safe_child unit checks (direct import)"
UNIT=$(cd "${PLUGIN_ROOT}/mcp" && python3 - "$STATE_DIR" <<'PY' 2>&1
import sys
from pathlib import Path
import server
base = Path(sys.argv[1]) / "sessions"
bad = ["..", ".", "../x", "a/b", "/etc", "", ".hidden", "x\x00y", None, 5, "a" * 300]
refused = 0
for ident in bad:
    try:
        server.safe_child(base, ident)
    except ValueError:
        refused += 1
ok = server.safe_child(base, "abc-123_X.y")
assert ok.parent == base.resolve(), ok
print(f"refused={refused}/{len(bad)} accepted_plain=1")
PY
)
if [ "$UNIT" = "refused=11/11 accepted_plain=1" ]; then
    pass "11/11 unsafe ids refused, plain id accepted"
else
    fail "safe_child unit" "$UNIT"
fi

echo ""
echo "Test 16: a crafted session_id in session data cannot write telemetry outside telemetry/"
EVIL_SESSION="testevil-$$"
EVIL_DIR="${STATE_DIR}/sessions/${EVIL_SESSION}"
mkdir -p "$EVIL_DIR"
printf '{"session_id":"../../evil-write-%s","context_window":{"used_percentage":1,"remaining_percentage":99,"context_window_size":1000}}' "$$" > "${EVIL_DIR}/raw"
call_with_session "\"${EVIL_SESSION}\"" >/dev/null
if [ ! -e "${STATE_DIR}/../evil-write-$$.json" ] && [ ! -e "${STATE_DIR}/evil-write-$$.json" ]; then
    pass "telemetry write refused for ../../evil-write-$$"
else
    fail "telemetry escape" "evil-write-$$.json was created outside telemetry/"
    rm -f "${STATE_DIR}/../evil-write-$$.json" "${STATE_DIR}/evil-write-$$.json"
fi
rm -f "${EVIL_DIR}/raw"; rmdir "$EVIL_DIR" 2>/dev/null
rm -f "${OUTSIDE_DIR}/raw"; rmdir "$OUTSIDE_DIR" 2>/dev/null

echo ""
echo "Test 17: serverInfo.version matches the plugin manifest"
SV=$(printf '%s\n' "$INIT" | timeout 10 python3 "$SERVER" 2>/dev/null | head -1 | jq -r '.result.serverInfo.version')
PV=$(jq -r '.version' "${PLUGIN_ROOT}/.claude-plugin/plugin.json")
if [ -n "$SV" ] && [ "$SV" = "$PV" ]; then
    pass "serverInfo.version = plugin version ($SV)"
else
    fail "server version drift" "server=$SV plugin=$PV"
fi

# ── Tests 18-19: the MCP tier follows the sensor's dynamic-threshold rules ──
# determine_escalation_tier hard-coded fallback=16 and a last-10 window, and
# accepted any 0<remaining<100 sample with no max_sample_remaining filter or
# clamp. A compaction.log poisoned by manual /compact samples (pre-3.1 logs are
# still copied in by the 3.8 migration) therefore drove context_budget to L4
# while the status line, which filters them, stayed at L1.
echo ""
echo "Test 18: a poisoned compaction.log does not raise the context_budget tier"
POISON_SESSION="testpoison-$$"
POISON_DIR="${STATE_DIR}/sessions/${POISON_SESSION}"
mkdir -p "$POISON_DIR"
printf '{"session_id":"%s","context_window":{"used_percentage":60,"remaining_percentage":40,"context_window_size":200000}}' \
    "$POISON_SESSION" > "${POISON_DIR}/raw"
for _ in 1 2 3 4 5 6 7 8 9 10; do echo "[t] [x] remaining=94 model=x window=200K thread=main"; done > "${STATE_DIR}/compaction.log"
OUT=$(call_with_session "\"${POISON_SESSION}\"")
rm -f "${STATE_DIR}/compaction.log" "${POISON_DIR}/raw"; rmdir "$POISON_DIR" 2>/dev/null
# Every sample is above max_sample_remaining (30), so the fallback applies ("auto" at
# 200K: 33k tokens = 17%): distance 40-17 = 23 → L1, exactly what statusline.sh computes.
if echo "$OUT" | jq -e '.escalation.tier == 1 and .escalation.distance_to_compaction == 23' >/dev/null 2>&1; then
    pass "remaining=94 samples rejected → L1 (distance 23), as the sensor does"
else
    fail "MCP threshold poisoning" "$(echo "$OUT" | jq -c '.escalation' 2>/dev/null)"
fi

echo ""
echo "Test 19: dynamic_threshold.fallback / log_entries / max_sample_remaining are honoured"
DT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/cg-test-dt.XXXXXX")"
UNIT=$(cd "${PLUGIN_ROOT}/mcp" && python3 - "$DT_TMP" <<'PY' 2>&1
import json, sys
from pathlib import Path
import server
tmp = Path(sys.argv[1])
def cfg(dt):
    p = tmp / "plugin.json"
    p.write_text(json.dumps({"configuration": {"dynamic_threshold": dt}}))
    server.CONFIG_PATH = p
    server.STATE_DIR = tmp
    return server.load_config()
log = tmp / "compaction.log"
out = []
# fallback=25, no log: distance 40-25 = 15 → L2 (was 16 → 24 → L1)
log.unlink(missing_ok=True)
out.append(server.determine_escalation_tier(40, cfg({"fallback": 25}))["tier"])
# log_entries=2: 8 older samples at 28, 2 newest at 10 → threshold 10 → distance 20 → L1
# (a hard-coded last-10 window averages to 24 → distance 6 → L3)
log.write_text("".join(f"[t] [x] remaining={v} thread=main\n" for v in [28] * 8 + [10, 10]))
out.append(server.determine_escalation_tier(30, cfg({"log_entries": 2}))["tier"])
# fallback above max_sample_remaining is clamped to it: fallback 50, max 30 → 30
log.unlink()
out.append(server.determine_escalation_tier(60, cfg({"fallback": 50, "max_sample_remaining": 30}))["distance_to_compaction"])
# an unparseable sample is skipped, not allowed to discard the whole log
log.write_text("[t] [x] remaining=unknown thread=main\n[t] [x] remaining=10 thread=main\n")
out.append(server.determine_escalation_tier(30, cfg({}))["distance_to_compaction"])
print(" ".join(map(str, out)))
PY
)
rm -f "${DT_TMP}/plugin.json" "${DT_TMP}/compaction.log"; rmdir "$DT_TMP" 2>/dev/null
if [ "$UNIT" = "2 1 30 20" ]; then
    pass "fallback→L2, log_entries→L1, clamp→30, bad sample skipped→20"
else
    fail "dynamic_threshold config" "want '2 1 30 20', got '$UNIT'"
fi

# v3.7 removed every stop/wind-down instruction from the hooks because the model
# obeyed them and ended sessions before auto-compaction could fire. The MCP
# tool's `action` text kept the old wording ("complete only current operation",
# "avoid chaining steps") and named memory_scratch with no fallback.
echo ""
echo "Test 20: escalation actions carry the v3.7 continue-working guidance"
UNIT=$(cd "${PLUGIN_ROOT}/mcp" && python3 - "$STATE_DIR" <<'PY' 2>&1
import re, sys
from pathlib import Path
import server
server.STATE_DIR = Path(sys.argv[1]) / "no-such-dir"
cfg = server.load_config()
bad = re.compile(r"complete only|avoid chaining|\bstop\b|new session|wind down|pause", re.I)
problems = []
for remaining, tier in [(17, 4), (21, 3), (29, 2)]:
    esc = server.determine_escalation_tier(remaining, cfg)
    if esc["tier"] != tier:
        problems.append(f"remaining={remaining} tier={esc['tier']}")
    act = esc["action"]
    if bad.search(act):
        problems.append(f"L{tier} stop wording: {act!r}")
    if "session-state.md" not in act:
        problems.append(f"L{tier} no fallback")
    if "continue" not in act.lower():
        problems.append(f"L{tier} no continue")
print("ok" if not problems else "; ".join(problems))
PY
)
if [ "$UNIT" = "ok" ]; then
    pass "L2-L4 actions say continue, name the session-state.md fallback, no stop wording"
else
    fail "stale action text" "$UNIT"
fi

echo ""
echo "Test 21: summary.tokens_used matches the compartments when used_percentage is absent"
# estimate_compartments fell back to input+output tokens while the summary
# reported 0, so the documented "compartments sum to tokens_used" broke.
NOPCT_SESSION="testnopct-$$"
NOPCT_DIR="${STATE_DIR}/sessions/${NOPCT_SESSION}"
mkdir -p "$NOPCT_DIR"
printf '{"session_id":"%s","context_window":{"total_input_tokens":30000,"total_output_tokens":2000,"context_window_size":200000}}' \
    "$NOPCT_SESSION" > "${NOPCT_DIR}/raw"
OUT=$(call_with_session "\"${NOPCT_SESSION}\"")
rm -f "${NOPCT_DIR}/raw"; rmdir "$NOPCT_DIR" 2>/dev/null
if echo "$OUT" | jq -e '.summary.tokens_used == 32000 and ([.compartments[].tokens]|add) == .summary.tokens_used and .summary.tokens_remaining == 168000' >/dev/null 2>&1; then
    pass "tokens_used 32000 == compartment sum"
else
    fail "tokens_used drift" "summary=$(echo "$OUT" | jq -c '.summary' 2>/dev/null) sum=$(echo "$OUT" | jq -r '[.compartments[].tokens]|add' 2>/dev/null)"
fi

echo ""
echo "Test 22: file_contents is described as separate from tool_results"
# Read results are counted ONLY in file_contents and summed with tool_results,
# so calling them a "subset" told the reader the totals double-count.
if echo "$FIX_OUT" | jq -e '(.compartments.file_contents.description | test("subset") | not) and (.compartments.file_contents.description | test("separately"))' >/dev/null 2>&1; then
    pass "description: counted separately from tool_results"
else
    fail "file_contents description" "$(echo "$FIX_OUT" | jq -r '.compartments.file_contents.description' 2>/dev/null)"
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
