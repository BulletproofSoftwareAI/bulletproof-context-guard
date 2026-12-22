# Configuration — bulletproof-context-guard

Everything has a working default. Nothing here is required except wiring the status line
([INSTALL](INSTALL.md#wire-the-status-line-sensor-required)).

## Environment variables

| Variable | Default | Read by | Effect |
|----------|---------|---------|--------|
| `CONTEXT_GUARD_STATE_DIR` | `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state` | all hooks, status line, MCP server, Python helpers | Where all runtime state lives. Set it in the environment Claude Code starts from so every component sees the same value. |
| `CLAUDE_CONFIG_DIR` | `~/.claude` | as above, and the audit | Claude Code's own config-dir override; the default state and audit paths follow it, and the status line reads `autoCompactWindow` from `settings.local.json` then `settings.json` in this directory. |
| `CLAUDE_CODE_AUTO_COMPACT_WINDOW` | unset | status line | Claude Code's auto-compact window override. When set it wins over `autoCompactWindow` in the settings files. Which window the tiers use: see [below](#how-the-tiers-find-the-window). |
| `CONTEXT_GUARD_USAGE_METER` | unset (meter on) | status line | `0`, `false`, `off` or `no` hides the subscription usage meter. Wins over `statusline.usage_meter` and, unlike `plugin.json`, survives plugin updates. |
| `CONTEXT_GUARD_AUDIT_CONFIG` | `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json` | `scripts/context-audit.py` | Path of the optional audit config file. |
| `CONTEXT_VELOCITY_*`, `CONTEXT_THRESHOLD_WINDOW`, `CONTEXT_HARD_FLOOR`, `CONTEXT_TIER_*` | see [ADMINISTRATOR](ADMINISTRATOR.md#standalone-python-helpers) | standalone `hooks/velocity.py` / `hooks/thresholds.py` | Unchanged from earlier releases. |

[`.env.example`](../.env.example) lists `CONTEXT_GUARD_STATE_DIR`, `CLAUDE_CONFIG_DIR` and `CONTEXT_GUARD_AUDIT_CONFIG`, commented out, with placeholder values. The plugin does not
read a `.env` file itself; export the variables in your shell profile or launcher.

### Why not `CLAUDE_PLUGIN_DATA`?

Claude Code gives plugin hooks and plugin MCP servers a per-plugin data directory in
`CLAUDE_PLUGIN_DATA`. context-guard does not use it, because its sensor is the **status
line**, which runs from your settings file outside plugin context and never receives that
variable. Hooks and sensor must agree on one directory, or no warning can fire, so the
state directory is derived only from values every component can see.

### State migration (3.7 and earlier → 3.8)

Up to 3.7.0 state lived in `<plugin root>/state`. A marketplace install keeps each
version in its own cache directory, so every update started with an empty state
directory and the learned compaction threshold was lost.

On the first 3.8.0 run, the `SessionStart` hook and the status line copy any legacy
state into the new directory **once**. The candidates are:

- `<plugin root>/state` (directory or symlink installs), and
- for marketplace installs only, the `state/` of sibling version directories in the
  plugin cache.

Only the candidate with the most recent activity (the newest file anywhere inside it) is
copied; older candidates, such as the state of a version you stopped using months ago,
are skipped rather than merged in. The copy never overwrites a file that already exists
in the new directory, leaves the legacy directories untouched, and records in
`<state dir>/.migrated-from-plugin-root` which directory it copied, its newest file and
that file's time, and each skipped directory. To redo it, delete that marker file. To start
fresh instead, delete the new state directory; it is rebuilt on the next session.

## `plugin.json` → `configuration`

Read live by the status line, the hooks and the MCP server; start a new session after
editing. `context_budget` reads `thresholds.level_N_distance` and the three
`dynamic_threshold` keys.

| Key | Default | Meaning |
|-----|---------|---------|
| `thresholds.level_1_distance` … `level_4_distance` | 30 / 15 / 7 / 3 | Distance to compaction (remaining-% points) at which each tier fires. |
| `thresholds.deescalate_confirm` | 2 | Consecutive lower readings required before the enforced tier falls (prevents flapping on a boundary). |
| `velocity.escalation_rate` | 5 | Burn rate (remaining-% per turn, averaged over the last 3 readings; the window is fixed) that bumps the tier by one. |
| `dynamic_threshold.log_entries` | 10 | Recent auto-compaction samples averaged into the threshold. |
| `dynamic_threshold.fallback` | `"auto"` | Compaction point (remaining-%) used before a sample for this window size exists. `"auto"`: 33k tokens below the window. A number fixes it. |
| `dynamic_threshold.max_sample_remaining` | 30 | Highest remaining-% that counts when samples are averaged. With `fallback: "auto"` the limit is raised to 2 points above the computed point where that is higher (windows under about 120K). |
| `retention.warnings_log_max_bytes` | 1048576 | `warnings.log` and `compaction-skipped.log` rotate at this size (one `.1` generation kept). |
| `retention.telemetry_max_age_days` | 7 | Telemetry JSON older than this is pruned on `SessionStart`. |
| `statusline.usage_meter` | `true` | Show the subscription usage meter (`rate_limits` 5-hour and weekly windows) after the context figures. `false` hides it. |

`compaction.log` is never rotated — it is the dynamic threshold's learning corpus.

Note that `plugin.json` sits inside the installed plugin, so a plugin update replaces
edits made there. If you change thresholds, keep a note of your values and re-apply them
after updating.

## Compacting earlier (opt-in)

Every model call re-reads the whole context, so where compaction happens decides far more
tokens than anything this plugin says. context-guard does not change that point. To compact
earlier, set Claude Code's own setting in `~/.claude/settings.json`:

```json
{ "autoCompactWindow": 235000 }
```

Compaction runs about 33k tokens below the window (467k was measured with a 500k window),
so 235000 compacts at roughly 200k. The minimum is 100000; remove the key to go back.

Simulated on the recorded calls of 195 main sessions (78,100 calls), against compaction at
467k. "Price" weights cache reads 0.1, cache writes 1.25 and output 5. The range is an
optimistic case (6k-token summary) to a pessimistic one (12k-token summary and 10 extra
calls after each compaction):

| Compaction at | All tokens | Price-weighted | Compactions |
|---:|---:|---:|---:|
| 300k | -25 to -28% | -18 to -22% | about 2× |
| **200k** | **-39 to -46%** | **-26 to -34%** | about 4-5× |
| 150k | -42 to -54% | -22 to -36% | about 8-11× |
| 100k | -33 to -61% | +9 to -24% | about 22-31× |

200k is the suggested value: below it the price gain stops while compactions multiply.
Limits: a simulation from one user's sessions; what is lost in quality when a session is
summarized more often was **not** measured.

### How the tiers find the window

From Claude Code v2.1.336 on, the status line input gives usage as a percentage of the
auto-compact window in force, and context-guard follows it: the default (400K on current 1M
models), the settings files, `/autocompact` and `--autocompact`. Older versions report
against the model window; there only the settings files and
`CLAUDE_CODE_AUTO_COMPACT_WINDOW` are seen, not `/autocompact` or `--autocompact`.

A window that is in neither place is worked out from the percentage and rounded to 10K, so
the label can be off by one step (240K for 235000). Usage is still the reported percentage,
but the compaction point can shift by about a percentage point while the label changes.

The compaction point is 33k tokens below that window until real compactions were recorded
for the same window size; then their average is used. Samples from another window size are
ignored, so changing the window needs no reset.

## Static audit

`/context-guard:audit` (or `python3 <plugin>/scripts/context-audit.py`) reports what every
session loads before the first prompt. It is read-only apart from the report it writes.
The section "What context-guard itself cost" is computed from the plugin's own log,
without a model call: messages and state saves, their tokens once, and an estimate for
re-reading them until the next compaction (3.5 characters per token).
All settings are optional; with no config file it measures `CLAUDE.md`, the skill and
agent listings and hooks, and skips the two optional sections.

Config file: `$CONTEXT_GUARD_AUDIT_CONFIG`, else
`${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json`
(example: [`audit.example.json`](../audit.example.json)).

| Key | Default | Meaning |
|-----|---------|---------|
| `report_dir` | `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/reports` | Where `context-audit-YYYY-MM-DD.md` is written. |
| `usage_log` | unset → dead-weight check **off** | JSONL of skill invocations, one `{"ts": <epoch seconds>, "slug": "<skill or plugin:skill>"}` per line, e.g. written by your own `PostToolUse` hook on the `Skill` tool. With it, the audit lists personal skills unused in the window. |
| `keep_always` | `[]` | Skill names never reported as unused (seasonal or wired-in skills). |
| `window_days` | 45 | Usage lookback. |
| `mcp_probe` | `false` | Measure the MCP tool catalogue by starting ONE headless `claude -p` session (haiku, all built-in tools disabled, `--dangerously-skip-permissions` so project `.mcp.json` servers load as they would interactively, no session persistence). Runs on the account `claude` is logged into. Override per run with `--probe` / `--no-probe`. |
| `mcp_heavy_tools` | 100 | Servers listing more tools than this are flagged. |
| `local_plugins_dir` | `${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/local` | Directory-installed plugins whose agent listings count as "yours to trim". |

Flags: `--probe`, `--no-probe`, `--config <file>`, `--stdout` (print the report instead of
writing it).

To run it on a schedule, call the script from cron, launchd or systemd; the plugin does
not install a scheduler.

---

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](../LICENSE) and [NOTICE](../NOTICE).
