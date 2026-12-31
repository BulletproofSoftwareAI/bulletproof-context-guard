# Changelog

Versions 3.2.0–3.7.0 were developed and run in the maintainer's environment and are
published here for the first time as part of 3.8.0. Every version listed below is
included in 3.8.0.

## Unreleased

### Changed

- **New overview picture, briefing and slide deck.** They describe 3.10.1 (before: 3.8.3). The video is still the one for 3.8.3.

### Fixed
- When a second level is reached while a parallel tool call is still reading the first one,
  both are announced. One of them could be lost.
- The record in `telemetry/<id>-warning.json` stays valid JSON when the model's name has a
  quote or a backslash in it, and when two calls write it at the same time.

## 3.10.1 — 2026-12-27

### Changed
- The level announcements and the message after a compaction are no longer shown on your
  screen. They are instructions for the model, which still gets each of them. The status line
  shows the level as before.

## 3.10.0 — 2026-12-22

The guard spends fewer tokens and measures against the point where the session really
compacts. Every level still announces, and asks for the state until it is saved.

### Changed
- Each level speaks once, then silence. The L4 reminder on every tool call and the
  per-dispatch warning are gone; at L4 one reminder follows after 5 more tool calls, only
  while the state is not saved.
- The state save is asked for at L2, L3 and L4 while it is missing, to be sent along with
  other tool calls. No confirm command: a non-empty `session-state.md` is the proof. L4 asks once
  for an update when the save is more than 40 tool calls old.
- `dynamic_threshold.fallback` is `"auto"`: 33k tokens below the window instead of a fixed
  16%, which fits a 200K window only. A number still works.
- Shorter texts, also after a compaction. Without a saved state the resume message no
  longer tells the model to stop and ask the user first.

### Fixed
- The last level fired far too early. Every subagent compaction was logged as a sample of
  the main thread's window, which pushed the learned compaction point up; in one session
  "≤3%" appeared from about 350k tokens on, with compaction at 467k. Subagent compactions
  are no longer sampled, samples count only for the same window size, and only lines tagged
  `thread=main` are used, so old samples and sessions still running 3.9 do no harm.
- Sessions without a configured window were measured against the 1M model window, although
  Claude Code compacts such models near 400K, so no level was ever announced. The window
  is now taken from what Claude Code reports (v2.1.336 or later), which also covers
  `/autocompact` and `--autocompact`.
- A manual `/compact` near the limit no longer counts as a sample of where auto-compaction
  fires. In small windows (100K) the compaction point is no longer capped at 30%.
- Messages sometimes named the model window (1M) while the status line was writing.
- The 24-hour cleanup removed the state of a session that was only idle; a saved state is
  now kept for 14 days.
- Subagents: hooks that fire inside a subagent are silent and change nothing. Before, a
  subagent's tool call could use up the main thread's announcement, and a subagent's
  compaction cleared the main thread's levels and saved-state marker and was logged as a
  main-thread threshold sample.
- Sessions no longer share one `memory_scratch` key for their state; each has its own file.
- Parallel tool calls can no longer announce the same level twice.

### Added
- `/context-guard:audit` reports what the guard itself cost, from its own log.
- Docs: compacting earlier as an opt-in, with measured numbers and their limits.

## 3.9.0 — 2026-12-07

### Added
- Subscription usage meter in the status line. When Claude Code passes
  `rate_limits.five_hour` / `rate_limits.seven_day` (`used_percentage`, `resets_at`), the
  line ends with e.g. `5h ▰▰▱▱▱ 42% · wk ▰▰▰▰▰ 98% ↻Fri 8pm`: yellow from 70%, red from
  85%, either window optional, nothing shown without `rate_limits`. On by default; turn it
  off with `configuration.statusline.usage_meter: false` or `CONTEXT_GUARD_USAGE_METER=0`.
  `tests/test_usage_meter.sh` (6).

### Fixed
- The one-time legacy-state migration could import a stale directory and hide the live
  one. Cache candidates were ordered by the `state/` directory's own mtime and every
  candidate was merged in (`cp -n`), so an old version's state (for example an unused
  3.0.0 cache directory) could win over, or fill gaps in, the most recent data, and the
  run-once marker then stopped the live data from ever being copied. Only the candidate
  with the newest file is copied now; older ones are skipped, and the marker records the
  choice and each skipped directory. `tests/test_state_dir.sh` Test 10.

## 3.8.3 — 2026-11-14

No change to the hooks, the MCP server or the audit script.

### CI
- The Linux jobs in `ci.yml` and the `gate` job in `codeql.yml` run on the self-hosted
  runner named by the repository variable `BP_RUNNER_LINUX`, and on `ubuntu-latest` when
  the variable is not set. CodeQL `analyze` stays GitHub-hosted. The shellcheck install
  only runs when the tool is missing (#2).
- CodeQL analysis is skipped while the repository is private, where code scanning cannot
  upload its results; it starts by itself once the repository is public, or with the
  repository variable `CODEQL_ON_PRIVATE=true` (#1).

### Docs
- Repository links and install commands (README, SECURITY.md, `docs/INSTALL.md`) point at
  the `BulletproofSoftwareAI` organization.

## 3.8.2 — 2026-11-04

### Fixed
- `hooks/velocity.py` and `hooks/thresholds.py` exited 1 with `UnicodeDecodeError` when
  `consumption.log` held bytes that are not valid UTF-8, despite the documented exit-0
  contract. The log is now read with `errors="replace"`: a garbage line is skipped like
  any other unparseable line, valid lines around it still count, and both exit 0.
- `docs/CONFIGURATION.md` said `.env.example` lists "the first three" variables of the
  table, which since 3.8.1 named `CLAUDE_CODE_AUTO_COMPACT_WINDOW` (not in the file) and
  left out `CONTEXT_GUARD_AUDIT_CONFIG` (in the file). It now names the three it lists.

## 3.8.1 — 2026-11-04

### Fixed
- `context_budget` escalation tier now follows the status line's dynamic-threshold rules:
  it reads `dynamic_threshold.fallback`, `log_entries` and `max_sample_remaining`, drops
  samples above `max_sample_remaining`, clamps the threshold to it, and skips unparseable
  samples instead of discarding the whole log. Before, a `compaction.log` holding manual
  `/compact` samples (older logs are copied in by the 3.8.0 migration) put the tool at L4
  while the warnings stayed at L1.
- `context_budget` `action` text no longer says "complete only current operation" (L4) or
  "avoid chaining steps" (L2); L2-L4 now say to save state, naming the `session-state.md`
  fallback, and continue working, as the hooks have since 3.7.0.
- `summary.tokens_used` used 0 when `used_percentage` was missing while the compartments
  used input+output tokens, so the two disagreed. Both now use the same rule.
- The status line read `autoCompactWindow` only from `$HOME/.claude`; it now reads
  `${CLAUDE_CONFIG_DIR:-~/.claude}/settings.local.json` and `settings.json`, so a custom
  config dir no longer computes every tier against the model window.
- Tier warnings hard-coded `≤30/15/7/3%`; they now quote the configured
  `thresholds.level_N_distance`.
- `hooks/velocity.py` and `hooks/thresholds.py` exited 1 on a non-numeric env override or
  an unwritable state dir. Bad values now fall back to the defaults with a stderr note,
  and both exit 0 as documented.

### Removed
- `configuration.velocity.sample_count`: nothing read it. The status line's burn-rate
  window is fixed at the last 3 readings; the docs now say so.

### Docs
- Corrected: compaction clears `level`/`notified` (PreCompact), it does not preserve them;
  `working_memory` is only rounding residue in transcript mode; `file_contents` is counted
  separately from `tool_results`, not as a subset; `--probe` measures tool names, not
  schemas; the list of `plugin.json` readers; CI action dependencies and shell utilities in
  the SBOM; `CLAUDE_CODE_AUTO_COMPACT_WINDOW` and the `autoCompactWindow` lookup order.
- The scan reports under `docs/scan/` are now labelled as a 2026-07-24 (3.1.0-era) scan.
- Code comments and docs no longer quote measurements, dates or session identifiers from
  the maintainer's own sessions.

## 3.8.0 — 2026-10-29

### Fixed
- Hook `timeout` values were written as milliseconds (10000/5000) but Claude Code reads seconds, so a hung hook could block for hours. Now SessionStart 30 s, PreToolUse 10 s, PreCompact 30 s (https://code.claude.com/docs/en/hooks).

### Upgrade notes (action may be needed)
- **State moved out of the plugin directory.** All runtime state now lives in
  `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state` (override:
  `CONTEXT_GUARD_STATE_DIR`). Through 3.7.0 it lived in `<plugin root>/state`, so every
  marketplace update discarded the learned compaction threshold, warnings and telemetry.
  The first 3.8.0 session copies the old state across **once**, without overwriting and
  without deleting the old directory (from `<plugin root>/state`, and for marketplace
  installs from sibling version directories in the plugin cache). Nothing to do unless you
  set `CONTEXT_GUARD_STATE_DIR`, in which case export it where Claude Code starts so the
  status line, hooks and MCP server all see it. See `docs/CONFIGURATION.md`.
- **MCP server registers from the plugin.** `.mcp.json` uses the standard `mcpServers`
  form with `${CLAUDE_PLUGIN_ROOT}`. If you registered `mcp/server.py` by hand (for
  example in `~/.claude.json`), remove that entry to avoid a duplicate server.
- **Status line path.** If your `statusLine.command` points into a versioned plugin cache
  directory, update it after this (and every) plugin update.

### Security
- `context_budget` validates the untrusted `session_id` argument again: a single plain
  path segment that must resolve inside the sessions directory (outward symlinks refused).
  The fix shipped in this repository in 3.1.0 but was missing from 3.2–3.7, where
  `session_id: "../x"` or an absolute path read any JSON file back to the caller and a
  crafted id in session data reached the telemetry writer as an arbitrary file write.
  New tests cover `../`, deep and absolute paths, outward symlinks and the telemetry path,
  and fail against the unguarded code.

### Fixed
- The L4 subagent-dispatch warning never fired on current Claude Code, which names the
  subagent tool `Agent`; it matched only `Task`. Both names are handled.
- Every state-save instruction (L2, L3, L4, the L4 reminder and the dispatch warning) and
  both post-compaction resume messages offer the plain-file fallback
  `<session dir>/session-state.md` again when no `memory_scratch` tool is available
  (shipped in 3.1.0, lost in 3.2–3.7). The degraded-resume message no longer names a
  specific memory tool.
- `serverInfo.version` reports the plugin version (was hard-coded `1.0.0`);
  `marketplace.json` was stuck at `3.0.0`. One version source:
  `.claude-plugin/plugin.json`, with `plugin.json`, `marketplace.json` and this changelog
  pinned to it by `tests/test_manifest.sh`.
- The telemetry directory is created with its parents, so `context_budget` works on a
  fresh state directory.

### Added
- Optional `/context-guard:audit` command and `scripts/context-audit.py`: measures what
  every session loads before the first prompt (`CLAUDE.md`, skill and agent listings by
  the characters actually loaded, hooks from managed and user settings) and, opt-in with
  `--probe`, the MCP tool catalogue per server via one headless `claude -p`. With a
  configured `usage_log` it lists personal skills unused in the lookback window, minus a
  configurable keep-list. Off by default: no probe and no dead-weight check unless
  configured. Config: `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json`.
- `docs/CONFIGURATION.md`, `.env.example`, `audit.example.json`.
- Tests: `test_state_dir.sh` (7), `test_audit.sh` (5), MCP containment and version
  (Tests 12–17), `Agent` dispatch and fallback-text checks in `test_warn_l4.sh`. Every
  suite now runs in its own temporary state directory and never touches real state.

### Changed
- README and docs describe the advisory (no-block) behaviour, prompt-cache measurement,
  the new state location and marketplace install; the stale "L4 hard-block" claim and the
  "`.mcp.json` lists four tools" note are gone. `media/system-overview.md` (generated for
  3.1) carries a banner marking its superseded statements.
- Manifest author is the organisation.

## 3.7.0 — 2026-09-14

### Changed (behaviour)
- **The guard no longer ends sessions before compaction can fire.** L2 told the model to
  pause for user input, L3 to stop and suggest a new session, and L4 to stop, with a hard
  `permissionDecision: "deny"` on every subagent dispatch. The model complied and the
  session ended before auto-compaction ran (many sessions reached L3/L4 while only a
  handful of compactions were logged). Every tier now says to keep working; compaction is the
  designed handoff and the post-compaction resume replays the saved state.
- L4 subagent dispatch is warned, not refused. Nothing in the plugin refuses a tool any
  more.

## 3.6.0 — 2026-09-01

### Added
- `context_budget` reports prompt-cache behaviour from usage fields it previously read and
  discarded: `hit_ratio`, `mid_session_breaks` / `break_tokens` (a re-prime above a
  10,000-token floor; the first prime is not a break), and `creation_cost_share_pct` as a
  range across the 5-minute and 1-hour cache TTL tiers, plus a `description` explaining
  what the numbers do and do not imply.

## 3.5.2 — 2026-08-22

### Fixed
- Hook execution records (`hook_success` attachment rows) are no longer counted as
  context. They record that a hook ran and never reach the model; counting them inflated
  `system_prompt` by a large share of a long session.

## 3.5.1 — 2026-08-22

### Fixed
- `compaction-skipped.log` is bounded by the same rotation cap as `warnings.log`.
- The retention test snapshots and restores every file it can touch (an earlier version
  rotated away real audit history).

## 3.5.0 — 2026-08-22

### Fixed
- Compartment analysis rewritten against Claude Code's real transcript schema (content
  blocks, `tool_result` resolved to its tool via `tool_use_id`, attachment rows as system
  context). `tool_results` and `file_contents` were previously always zero.
- Compartments are proportions scaled onto the effective window, so they sum to
  `tokens_used` instead of overflowing it.

## 3.4.0 — 2026-08-22

### Fixed
- The MCP server auto-detects newline-delimited JSON or `Content-Length` framing and
  replies in kind (it previously spoke only `Content-Length`, so standard MCP clients got
  no response).
- The MCP bundle declares only the implemented `context_budget` tool.

### Added
- Retention: `warnings.log` rotates at `retention.warnings_log_max_bytes` (one generation
  kept) and telemetry older than `retention.telemetry_max_age_days` is pruned on
  `SessionStart`. `compaction.log` is exempt.
- `tests/test_manifest.sh`, `tests/test_mcp_server.sh`, `tests/test_retention.sh`.

## 3.3.0 — 2026-08-22

### Fixed
- The enforced tier can fall again. `notified` was a monotonic high-water mark, so a
  session whose usage dropped without a `PreCompact` event (time-based microcompaction, or
  a transient velocity bump) stayed at the old tier for life. It now falls after
  `thresholds.deescalate_confirm` (default 2) consecutive lower readings; falling is
  silent and never re-announces.
- `tests/test_deescalation.sh`.

## 3.2.0 — 2026-08-22

### Fixed
- **Warnings reach the model.** Every tier emitted only `systemMessage`, which Claude Code
  shows to the user but does not give the model; the model never received an instruction.
  Warnings and post-compaction resume messages now also carry
  `hookSpecificOutput.additionalContext`.
- Warnings are labelled with the effective auto-compact window instead of the model's raw
  window, and `pre_compact.sh` records compactions against the effective window.
- JSON output is built with `jq` (messages contain `%`, quotes and non-ASCII).

## 3.1.0 — 2026-07-24

### Fixed
- `.mcp.json` now uses the standard `mcpServers` key with a
  `${CLAUDE_PLUGIN_ROOT}`-based server path, so the MCP server registers on a
  real plugin install; it declares only the implemented `context_budget` tool.
- First-run test failure: `tests/test_pipeline.sh` now creates the state
  directory before writing to it, so the suite passes from a clean clone.
- Version alignment: `plugin.json`, `.claude-plugin/marketplace.json`, and the
  MCP server's `serverInfo` all report `3.1.0`.

### Changed
- The `memory_scratch` soft dependency is now explicit: every hook message that
  asks for a state save offers a plain-file fallback
  (`<session dir>/session-state.md`) when the tool is absent, and the
  post-compaction resume messages point at the same fallback.

## 3.1.0 (plugin logic) — earlier
- Repaired L3/L4 announcements, L4 hard-block on subagent dispatch, persistent
  L4 reminder, dynamic-threshold poisoning fix (see `plugin.json` description).

## 3.0.0
- 4-tier escalation, dynamic threshold, token-based precision, velocity
  tracking, state-save verification, warning telemetry, compaction recovery.
