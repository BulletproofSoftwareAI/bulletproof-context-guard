# Administrator Guide — bulletproof-context-guard

This guide covers operational details: configuration surface, state files, telemetry,
environment overrides, testing, and troubleshooting.

## Configuration surface (`plugin.json`)

All tunables are under the `configuration` key and are read live via `jq` by
`scripts/statusline.sh` (thresholds, velocity, dynamic threshold, usage meter), `hooks/pre_compact.sh`
(`max_sample_remaining`), `hooks/warn.sh` (`level_N_distance`, quoted in the messages) and
`hooks/session_start.sh` (retention). The MCP server reads `level_N_distance` and the
`dynamic_threshold` keys.

```json
{
  "configuration": {
    "dynamic_threshold": { "log_entries": 10, "fallback": "auto", "max_sample_remaining": 30 },
    "thresholds":        { "level_1_distance": 30, "level_2_distance": 15, "level_3_distance": 7, "level_4_distance": 3, "deescalate_confirm": 2 },
    "velocity":          { "escalation_rate": 5 },
    "retention":         { "warnings_log_max_bytes": 1048576, "telemetry_max_age_days": 7 },
    "statusline":        { "usage_meter": true }
  }
}
```

| Key | Default | Meaning |
|-----|---------|---------|
| `thresholds.level_1_distance` | 30 | Distance-to-compaction (%) at which L1 fires. |
| `thresholds.level_2_distance` | 15 | L2 threshold. |
| `thresholds.level_3_distance` | 7 | L3 threshold. |
| `thresholds.level_4_distance` | 3 | L4 (CRITICAL) threshold. |
| `velocity.escalation_rate` | 5 | Burn rate (remaining-% drop/turn, over a fixed window of the last 3 readings) that bumps the tier up by one. |
| `dynamic_threshold.log_entries` | 10 | How many recent `compaction.log` samples are averaged into the threshold. |
| `dynamic_threshold.fallback` | `"auto"` | Threshold used when `compaction.log` has no sample for this window size: 33k tokens below the window, or a fixed percentage. |
| `dynamic_threshold.max_sample_remaining` | 30 | Highest remaining-% that counts when samples are averaged. With `fallback: "auto"` the limit is raised to 2 points above the computed point where that is higher (windows under about 120K). It also decides whether a compaction is logged when Claude Code does not say if it was automatic. |
| `thresholds.deescalate_confirm` | 2 | Consecutive lower readings before the enforced tier falls. |
| `retention.warnings_log_max_bytes` | 1048576 | Rotation size for `warnings.log` and `compaction-skipped.log`. |
| `retention.telemetry_max_age_days` | 7 | Telemetry JSON older than this is pruned on `SessionStart`. |
| `statusline.usage_meter` | `true` | Show the subscription usage meter in the status line. `false` hides it. |

Environment variables (state location, audit config) are in
[CONFIGURATION](CONFIGURATION.md).

## The dynamic compaction threshold

The compaction point is not assumed; it is learned. `pre_compact.sh` appends
`remaining=<pct> … thread=main` to `compaction.log` for every compaction of the main thread
that Claude Code reports as automatic (`trigger`), and never for a manual one. Without that
field it logs only `remaining <= max_sample_remaining`. `statusline.sh` takes the last
`log_entries` tagged samples of the current window size, averages those within the limit
and clamps the result to the limit. This is
the fix for the "poisoning" failure mode: a manual `/compact` at, say, 94% remaining would
otherwise drag the threshold up and cause spurious L3/L4 escalations at high headroom.
Those events are instead routed to `compaction-skipped.log` for visibility.

`tests/test_threshold_calibration.sh` proves this: a polluted log cannot inflate the
threshold, while genuine near-compaction states still escalate.

## State files

All paths are relative to the state directory,
`${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state` (or `CONTEXT_GUARD_STATE_DIR`).
Before 3.8.0 this was `<plugin root>/state`; see
[CONFIGURATION](CONFIGURATION.md#state-migration-37-and-earlier--38).

| Path | Written by | Purpose |
|------|-----------|---------|
| `sessions/<id>/raw` | statusline | Latest raw status-line JSON; read by `warn.sh`/`pre_compact.sh`/MCP server. |
| `sessions/<id>/effective` | statusline | Usage rebased onto the effective auto-compact window. |
| `sessions/<id>/level` | statusline | One-shot flag: a new tier to announce. Consumed+deleted by `warn.sh`. |
| `sessions/<id>/notified` | statusline | Current enforced tier (can fall, see `deescalate_confirm`). |
| `sessions/<id>/deesc` | statusline | Pending de-escalation counter. |
| `sessions/<id>/velocity` | statusline | Up to 3 recent remaining-% samples for burn-rate. |
| `sessions/<id>/state_saved` | sessions up to 3.9 | Old save marker; honoured once after the next compaction, then removed. |
| `sessions/<id>/format-3.10` | hooks | The session's files follow the 3.10 layout. |
| `sessions/<id>/saved_call` | warn | Tool-call number at which the state was last written. |
| `sessions/<id>/calls` | warn | One byte per main-thread tool call since the last compaction. |
| `sessions/<id>/l4_call`, `l4_reminded` | warn | When L4 was announced, and that its one reminder was sent. |
| `sessions/<id>/session-state.md` | assistant | The state of the current compaction cycle. At compaction it becomes `session-state.resume.md`, which the resume message names; the one before that is kept as `session-state.prev.md`. |
| `compaction.log` | pre_compact | Auto-compaction samples of the main thread (`thread=main`) feeding the dynamic threshold (never rotated). |
| `compaction-skipped.log` | pre_compact | Manual/early `/compact` events (audit only, non-poisoning). |
| `warnings.log` | all hooks | Every message: `[ts] [session] tier=N trigger=… chars=… call=… ctx=… model=…`, and each compaction with `saved=yes\|no`. The audit reads it for the guard's own cost. |
| `telemetry/<id>.json` | MCP server | `context_budget` telemetry event. |
| `telemetry/<id>-warning.json` | warn | `context_warning` telemetry event. |
| `telemetry/velocity.json` | `velocity.py` | Standalone velocity computation output. |
| `telemetry/thresholds.json` | `thresholds.py` | Standalone adaptive-threshold output. |
| `.migrated-from-plugin-root` | session_start / statusline | Records the one-time legacy-state copy: the directory copied (the most recently active candidate) and each older one skipped. |

Session directories without a file touched in the last 24h are pruned on `SessionStart`; one
that holds a saved state is kept for 14 days. Lines in `compaction.log` without `thread=main`
(versions before 3.10, which mixed in subagent compactions) are ignored. `warnings.log`,
`compaction-skipped.log` and telemetry are bounded by the `retention` settings. The whole
tree is safe to delete; it is rebuilt on the next session.

## Standalone Python helpers

`hooks/velocity.py` and `hooks/thresholds.py` are **not** wired into `hooks.json` — they
are standalone utilities that read `consumption.log` in the state directory
(tab-separated `<ISO-ts>\t<tokens_consumed>\t<tool_name>`, oldest first) and write
telemetry. Nothing in the plugin writes `consumption.log`; run them directly if you
maintain one:

```bash
python3 hooks/velocity.py     # -> <state dir>/telemetry/velocity.json
python3 hooks/thresholds.py   # -> <state dir>/telemetry/thresholds.json
```

Both exit 0 always and never block a caller. Environment overrides:

| Variable | Default | Used by | Effect |
|----------|---------|---------|--------|
| `CONTEXT_VELOCITY_WINDOW` | 3 | velocity.py | Samples in the burn-rate window. |
| `CONTEXT_VELOCITY_THRESHOLD` | 5.0 | velocity.py | tokens/op above which `early_escalate=true`. |
| `CONTEXT_THRESHOLD_WINDOW` | 10 | thresholds.py | Rolling window for adaptive tiers. |
| `CONTEXT_HARD_FLOOR` | 16 | thresholds.py | Absolute floor the Warning tier can never drop below. |
| `CONTEXT_TIER_WARNING` / `_ADVISORY` / `_YELLOW` / `_CRITICAL` | 30 / 15 / 7 / 3 | thresholds.py | Default tier boundaries before adaptive scaling. |

## MCP tool inventory (real)

The MCP server (`mcp/server.py`) advertises and dispatches exactly **one** tool:

| Tool | Description |
|------|-------------|
| `context_budget` | 5-compartment usage breakdown + prompt-cache behaviour + escalation tier + cost + thresholds. Optional `session_id`. |

`.mcp.json` declares exactly this one tool and registers the server under the
standard `mcpServers` key with a `${CLAUDE_PLUGIN_ROOT}`-based path, so the
declaration matches the implementation (`tests/test_mcp_server.sh` Test 4). The server
speaks newline-delimited JSON (MCP stdio) and still answers `Content-Length` framing, and
reports the plugin version in `serverInfo.version`.

**`session_id` is untrusted input.** It must be a single plain path segment and must
resolve inside the sessions directory (symlinks pointing outward are refused); the same
check guards the telemetry file name. `tests/test_mcp_server.sh` Tests 12–16 cover
`../`, deep and absolute paths, outward symlinks, and a crafted id in session data.

## Testing

```bash
bash tests/run_tests.sh
```

Each suite runs in its own temporary state directory, so the tests never touch real
state. Twelve suites run:

- `test_pipeline.sh` — end-to-end lifecycle (all tiers, velocity, logging, compaction,
  recovery, token precision).
- `test_threshold_calibration.sh` — the dynamic-threshold poisoning fix, and the
  `autoCompactWindow` lookup under `CLAUDE_CONFIG_DIR`.
- `test_warn_l4.sh` — L3/L4 announcements, advisory-only L4 with a single reminder, the
  state file named at L2–L4, no stop/restart language at any tier, and configured
  distances quoted in the text.
- `test_token_cost.sh` — each level announces once, one save request per compaction,
  silence once saved and inside subagents, one state per session, text length, and the
  audit's own-cost figures.
- `test_deescalation.sh` — tier hysteresis and silent de-escalation.
- `test_retention.sh` — log rotation and telemetry pruning (`compaction.log` exempt).
- `test_manifest.sh` — version agreement across `plugin.json`, the loader manifest,
  `marketplace.json` and `CHANGELOG.md`; hook scripts present; config keys present.
- `test_mcp_server.sh` — both framings, tool list vs `.mcp.json`, compartments, cache
  metrics, `session_id` path containment, server version, the escalation tier's
  dynamic-threshold rules and action wording, and `tokens_used` agreement.
- `test_state_dir.sh` — state-dir resolution (shell and Python agree), the one-time
  legacy migration (including the choice of the most recently active legacy directory),
  and the standalone helpers' exit-0 contract.
- `test_usage_meter.sh` — the status line's subscription usage meter: bars, colour
  thresholds, reset labels, absent `rate_limits`, and both opt-outs.
- `test_window.sh` — the window and compaction point: default, settings, `/autocompact`,
  older Claude Code, samples per window size, and untagged samples ignored.
- `test_audit.sh` — the optional audit's defaults, config handling and opt-in probe.

CI (`.github/workflows/ci.yml`) runs `bash tests/run_tests.sh` and, in warn-only mode,
`shellcheck -S error` over all `*.sh` files, on push/PR to `main`.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---------|--------------|-----|
| Status line shows `⟳ --` and stays there | No context telemetry yet, or `jq` missing. | Confirm `jq` is installed; telemetry appears after the first API call. |
| No tier warnings ever fire | Status-line sensor not wired. | Register `scripts/statusline.sh` as the Claude Code status line (see INSTALL). |
| Spurious L3/L4 at high headroom | `compaction.log` poisoned by manual `/compact` samples. | Check that recent lines carry `thread=main`; inspect `compaction-skipped.log`; delete `<state dir>/compaction.log` to reset. |
| `context_budget` returns `No active session found` | No `<state dir>/sessions/*/raw` exists yet, or the status line and MCP server see different state dirs. | Start a session with the status line wired; if you set `CONTEXT_GUARD_STATE_DIR`, export it where Claude Code starts so every component sees it. |
| Post-compaction message says no state was saved | `session-state.md` was not written after the previous compaction. | Nothing to repair; the session continues from the summary. Check that the assistant may write to the state directory. |
| Learned threshold reset after an update (pre-3.8) | State lived inside the versioned plugin directory. | Update to 3.8.0+; the first session copies the old state across. |

---

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](../LICENSE) and [NOTICE](../NOTICE).
