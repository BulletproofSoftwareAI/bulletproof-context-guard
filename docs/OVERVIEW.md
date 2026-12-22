# Overview — bulletproof-context-guard

`bulletproof-context-guard` is a [Claude Code](https://docs.claude.com/en/docs/claude-code)
plugin that watches your context window during a session and escalates through four
advisory tiers as you approach the auto-compaction boundary, steering the model to save
state and carry on into compaction. It also ships an MCP server that breaks current usage
into five compartments estimated from the session transcript and reports prompt-cache
behaviour, plus an optional audit of what every session loads at start.

## What it does

There are three cooperating parts in this repo:

1. **A hook-driven context monitor** (the plugin proper). A status-line sensor reads
   Claude Code's live context telemetry on every render, computes how close the session
   is to auto-compaction, and writes a per-session escalation flag. Three lifecycle hooks
   then act on that flag — announcing tier changes to the model, reminding it at the
   critical tier, and handling save/recovery around compaction. Nothing is ever blocked.

2. **An MCP server** (`mcp/server.py`) exposing the `context_budget` tool, which returns
   the current usage split across five compartments (system prompt, conversation history,
   tool results, file contents, working memory), prompt-cache behaviour, the current
   escalation tier, and cost.

3. **An optional static audit** (`/context-guard:audit`, `scripts/context-audit.py`) that
   measures `CLAUDE.md`, skill/agent listings, hooks and, opt-in, the MCP tool catalogue.

## The four escalation tiers

The monitor measures the **distance to compaction** — the remaining-context percentage
minus a dynamically-calibrated compaction threshold — and maps it to a tier. Default tier
distances (configurable in `plugin.json`):

| Tier | Label | Fires when distance ≤ | Guidance injected |
|------|-------|----------------------|-------------------|
| L1 | LOW | 30% | Optimize usage — delegate to subagents, use `offset`/`limit` on Read, cap Grep results, summarize instead of quoting. |
| L2 | MEDIUM | 15% | Not saved in this cycle: write the session state to `session-state.md`, along with other tool calls. Keep working. |
| L3 | HIGH | 7% | State saved: just keep working. Not saved: the same request again. |
| L4 | CRITICAL | 3% | As L3; if the state is still not saved after 5 more tool calls, one reminder. |

Each tier fires **once** per escalation, then the hook is silent. Every text it adds is
re-read by every later call until the next compaction, so texts are short and nothing is
said once the state is saved. Subagents get no messages: the tiers describe the main
thread's window. Up to 3.9 L4 repeated its reminder on every tool call. Through v3.6 L4
hard-blocked subagent dispatch and L2–L4 told the model to stop; v3.7 removed both
because the model ended sessions before auto-compaction could run. The tier also falls
again (after `deescalate_confirm` lower readings) when usage drops without a compaction.

## Key design properties

- **Dynamic compaction threshold.** Rather than assuming a fixed compaction point, the
  sensor keeps a rolling average of the remaining-percentage at which real
  auto-compactions fired (from `compaction.log`) and calibrates the threshold to it.
  Manual/early `/compact` events (high remaining%) are filtered out and clamped so they
  cannot inflate the threshold into false escalations.

- **Token-based precision.** When the model exposes token counts, the sensor computes
  distance in basis points (hundredths of a percent) for sub-percent tier accuracy;
  otherwise it falls back to integer percentages.

- **3-sample velocity tracking.** A moving average of the burn rate (remaining-% drop per
  turn) can bump the tier up by one when consumption is accelerating, giving earlier
  warnings during rapid sessions. Spikes are smoothed by the window so a single large
  operation does not cause a false escalation.

- **Compaction recovery.** A `PreCompact` hook records the compaction event; the next
  `SessionStart` detects the `compact` source and branches on whether
  the state was saved in this compaction cycle: it points at the saved file, or says that
  nothing was saved. Each session has its own file.

- **Telemetry for downstream consumers.** Both the MCP server and the warning hook emit
  structured JSON telemetry events under `<state dir>/telemetry/` (a `context_budget` event and
  `context_warning` events) intended for consumption by an orchestrator or other
  downstream tooling.

## Repository layout

| Path | Purpose |
|------|---------|
| `plugin.json` / `.claude-plugin/plugin.json` | Plugin manifest + tunable `configuration` (thresholds, velocity, dynamic-threshold). |
| `.claude-plugin/marketplace.json` | Marketplace descriptor. |
| `hooks/hooks.json` | Registers the `SessionStart`, `PreToolUse`, and `PreCompact` hooks. |
| `hooks/session_start.sh` | Session bootstrap + post-compaction recovery branching. |
| `hooks/warn.sh` | PreToolUse tier announcements and one reminder at L4 while the state is not saved (advisory only). |
| `hooks/state_dir.sh` / `hooks/state_dir.py` | Shared state-directory resolution and one-time legacy migration. |
| `hooks/pre_compact.sh` | PreCompact event logging (feeds the dynamic threshold). |
| `hooks/thresholds.py` | Standalone adaptive-threshold calculator (writes `telemetry/thresholds.json`). |
| `hooks/velocity.py` | Standalone velocity detector (writes `telemetry/velocity.json`). |
| `scripts/statusline.sh` | Status-line sensor — computes tier, velocity, dynamic threshold. |
| `mcp/server.py` | MCP stdio server exposing the `context_budget` tool. |
| `scripts/context-audit.py` / `commands/audit.md` | Optional static session-load audit and its `/context-guard:audit` command. |
| `.mcp.json` | MCP bundle descriptor. |
| `tests/` | Bash test suites (pipeline, threshold calibration, L4 behaviour, de-escalation, retention, token cost, manifests, MCP server incl. path containment, state dir, audit). |

## What this repo is NOT

Scoped honestly to what exists in the tree:

- The monitor itself needs no command — it is hook + MCP driven. The one slash command,
  `/context-guard:audit`, is optional. (The `scripts/statusline.sh` sensor must be wired as
  your Claude Code status line for the monitor to receive telemetry; see
  [INSTALL](INSTALL.md).)
- There is **no build step, package registry artifact, or Docker image** — it is plain
  Bash + Python 3 (stdlib only) that runs in place.
- The MCP server implements a **single** tool, `context_budget`, and `.mcp.json` declares
  exactly that one.

---

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](../LICENSE) and [NOTICE](../NOTICE).
