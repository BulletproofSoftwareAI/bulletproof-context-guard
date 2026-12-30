# bulletproof-context-guard

**Measures where your context window actually goes — and warns before you run out.**

![bulletproof-context-guard — overview](docs/media/infographic.png)

See [`docs/`](docs/) for full documentation and [`media/`](media/) for the generated
overview deck, video, and briefing. The infographic above and the `media/` assets describe 3.8.3
as shipped in Bulletproof suite v1.0.0 (2026-11-28).

`context-guard` answers a question most tooling cannot: *what is consuming this session's
context?* Its MCP server breaks current usage into compartments — system prompt,
conversation history, tool results, file contents, and working memory — estimated from the
session transcript where one is available and by heuristic where it is not. It also
reports prompt-cache behaviour, and escalates through four warning tiers as the window fills.

> [!NOTE]
> **Measurement is the primary job.** Claude Code now handles the warning case natively —
> auto-compaction and much larger windows mean "you are running out" is far less useful than
> it once was. What no first-party feature reports is the *breakdown*: which category of
> content is buying how much of your window. That is what this plugin is for, and it is why
> it belongs alongside your metrics tooling rather than as a standalone alarm.

## Features

- **Compartment breakdown** via MCP (`mcp/server.py` → `context_budget`) — tokens and
  percentage per category, plus window size, usage, escalation tier, and session cost.
  The analysis follows Claude Code's real transcript schema and is normalised onto the
  effective auto-compact window, so compartments always sum to tokens used.
- **Prompt-cache measurement** — cache hit ratio, mid-session cache re-primes ("breaks"),
  and the share of effective input cost owed to cache writes, as a range across both cache
  TTL tiers.
- **4-tier advisory escalation** (L1→L4) with a dynamic threshold learned from your real
  auto-compactions, token-based precision, 3-sample velocity tracking, and hysteresis so
  the tier can fall again when usage drops. Warnings are injected into the **model's**
  context (`hookSpecificOutput.additionalContext`); the status line shows you the level.
- **Compaction-friendly by design** — every tier tells the model to save state and keep
  working *into* auto-compaction; nothing is refused.
- **Cheap by design** — each level speaks once, the save is asked for at each level until it is
  there, not after, and tool calls inside subagents get no message (Claude Code versions that send
  `agent_id`). `/context-guard:audit` shows what the guard itself cost.
- **Compaction recovery** — state-save verification and post-compaction resume. State is
  saved to a plain `session-state.md` file in the session's own state directory.
- **Static session-load audit (optional)** — `/context-guard:audit` measures what every
  session loads before the first prompt: `CLAUDE.md`, the skill and agent listings, hooks
  and, opt-in, the MCP tool catalogue. See [CONFIGURATION](docs/CONFIGURATION.md#static-audit).

## Accuracy, stated honestly

Claude Code does not expose per-category token counts, so compartments are **estimates**:

| Condition | Method |
|---|---|
| Session transcript readable | Derived from the transcript — tool results and file contents are attributed to the calls that produced them; hook execution records that never reach the model are excluded. Working memory is then only rounding residue (a few tokens) |
| No transcript | Fixed heuristic split (system 20% · conversation 25% · tool results 30% · file contents 15% · remainder working memory) |

Treat the numbers as a **relative** instrument — good for "what changed after I scoped tools
per node," not for billing.

### Known gap — tool definitions are not a separate compartment

Tool and MCP schema definitions are counted inside `system_prompt`, together with the system
instructions, `CLAUDE.md`, and plugin hook injections. There is **no `tool_definitions`
compartment in `context_budget`**.

That matters because tool-definition cost is exactly the quantity you need to justify scoping
tools per node or trimming an MCP server. The optional `/context-guard:audit --probe` run
counts the MCP tools a fresh session loads, per server, and the token weight of their
**names** (as a deferred-tool session lists them); full input schemas are not measured.
A live per-session `tool_definitions` compartment is not available either, so do not read
`system_prompt` as a proxy for tool cost.

## Install

From Claude Code, through the Bulletproof plugin catalog (this installs context-guard only):

```text
/plugin marketplace add BulletproofSoftwareAI/bulletproof-marketplace
/plugin install context-guard@bulletproof
```

`context-guard@bulletproof` is the plugin's one install name, alone or with the rest of the suite.
This repository is also a single-plugin marketplace for development
(`/plugin marketplace add /path/to/this/checkout`, then `context-guard@context-guard`); use one
install id or the other, not both. Ports and install names of every Bulletproof product:
[PORTS.md](https://github.com/BulletproofSoftwareAI/bulletproof-marketplace/blob/main/PORTS.md).

The hooks (`SessionStart`, `PreToolUse`, `PreCompact`) and the `context_budget` MCP server
register themselves from `hooks/hooks.json` and `.mcp.json`.

**One manual step:** the escalation tiers are driven by the status-line sensor, which a
plugin cannot register for you. Point your status line at the installed script — see
[INSTALL](docs/INSTALL.md#wire-the-status-line-sensor-required). Without it the MCP tool
still works but no tier warning fires.

Requirements: `bash`, `jq`, Python ≥ 3.10 (standard library only).

## Updating

`/plugin marketplace update bulletproof`, then restart Claude Code. Since **3.8.0** all
state (the learned compaction threshold, warnings and telemetry) lives outside the plugin
directory, in `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`, so updates keep it.
The first 3.8.0 session copies any state from an older in-plugin `state/` directory across
once. See [CHANGELOG](CHANGELOG.md) for what changed in each release.

## Configuration

- Escalation thresholds, velocity, dynamic threshold and retention: `plugin.json` under
  `configuration`.
- State location: `CONTEXT_GUARD_STATE_DIR` (default
  `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`).
- Optional audit: `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json`
  (example: [`audit.example.json`](audit.example.json)).

Full reference: [docs/CONFIGURATION.md](docs/CONFIGURATION.md).

## Place in the Bulletproof suite

[bulletproofsoftware](https://github.com/BulletproofSoftwareAI/bulletproofsoftware) runs
the Bulletproof tools as one Docker Compose stack.
[Bulletproof suite v1.1.0](https://github.com/BulletproofSoftwareAI/bulletproofsoftware/releases/tag/v1.1.0)
records:

- **Pinned release.** `components.lock` pins this repo at tag `context-guard--v3.10.1`, commit
  `c7369357d0ee2306fc5e5e32fdae42c0dac410dc`, for the `workspace` image.
- **What goes into the image.** `build/components/context-guard.files` lists the paths copied in:
  the plugin as Claude Code loads it (hooks, scripts, `.mcp.json` and `mcp/`), with its
  README, changelog, `SECURITY.md`, licence files and the documents in `docs/`. `tests/`,
  `media/`, `docs/media/` and `.github/` are left out.
- **How it is installed there.** In the workspace container, `bp-claude-plugins` installs
  the seven suite plugins from the image's own `bulletproof` marketplace, with no network,
  `conductor-kernel` first because conductor-dev depends on it. The managed settings allow only the
  image's two local marketplaces (`strictKnownMarketplaces`): `bulletproof`, and
  `bulletproof-policy`, which supplies the managed `recheck` plugin.
- **Settings there.** The suite's seed settings (`/opt/bp/claude-seed/settings.json` in the
  workspace image) point the status line at the seed copy of `scripts/statusline.sh` and
  set `CONTEXT_GUARD_STATE_DIR` to `/data/claude/context-guard/state`, so the one manual
  step in [Install](#install) is already done there.
- **MCP server there.** The suite's managed settings allow one MCP server in
  `allowedMcpServers`, the suite's own memory server, and set `allowManagedMcpServersOnly`
  to `true`. That blocks this plugin's
  `context-budget` MCP server (the suite's `docs/m4-test-rules.md`), so the
  `context_budget` tool is not available there; the hooks and the status line still run.

The install steps above are for using context-guard on its own, outside the suite.

## License

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
