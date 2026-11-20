# bulletproof-context-guard

**Measures where your context window actually goes — and warns before you run out.**

![bulletproof-context-guard — overview](docs/media/infographic.png)

See [`docs/`](docs/) for full documentation and [`media/`](media/) for the generated
overview deck, video, and briefing. (The `media/` assets were generated for v3.1 and
predate the v3.7 behaviour change described below; `docs/` is current.)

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
  context (`hookSpecificOutput.additionalContext`) as well as shown to you.
- **Compaction-friendly by design** — every tier tells the model to save state and keep
  working *into* auto-compaction; nothing is refused. At L4 a subagent dispatch (the
  `Agent` tool, `Task` on older builds) gets a warning to keep the subagent's return small,
  not a block.
- **Compaction recovery** — state-save verification and post-compaction resume. State is
  saved with a `memory_scratch` tool if you have one, or to a plain `session-state.md`
  file in the session's state directory if you do not.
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

From Claude Code:

```text
/plugin marketplace add BulletproofSoftwareAI/bulletproof-context-guard
/plugin install context-guard@context-guard
```

The hooks (`SessionStart`, `PreToolUse`, `PreCompact`) and the `context_budget` MCP server
register themselves from `hooks/hooks.json` and `.mcp.json`.

**One manual step:** the escalation tiers are driven by the status-line sensor, which a
plugin cannot register for you. Point your status line at the installed script — see
[INSTALL](docs/INSTALL.md#wire-the-status-line-sensor-required). Without it the MCP tool
still works but no tier warning fires.

Requirements: `bash`, `jq`, Python ≥ 3.10 (standard library only).

## Updating

`/plugin marketplace update context-guard`, then restart Claude Code. Since **3.8.0** all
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

context-guard is one of the Claude Code plugins in release one (in progress) of the
[Bulletproof suite](https://github.com/BulletproofSoftwareAI/bulletproofsoftware), which is
not published yet. What the suite's `main` branch records today:

- `components.lock` pins this repository at tag `context-guard--v3.8.3`, commit
  `fa35b396431844e7c664478f5ed9632f93fb36d5`, for the `workspace` image. This repository's
  `main` is at that commit.
- `build/components/context-guard.files` lists the paths copied into that image: the plugin as
  Claude Code loads it, plus this README, the changelog, the licence files and the text
  documents in `docs/`. `tests/`, `media/` and `docs/media/` are left out.
- Inside the image the plugin comes from the suite's own local marketplace, `bulletproof`
  (`build/components/claude-seed.json`, `images/workspace/rootfs/opt/bp/libexec/bp-claude-plugins`),
  not from this repository's marketplace.
- The suite's seed settings (`images/workspace/rootfs/opt/bp/claude-seed/settings.json`) wire
  the status-line sensor to the seed copy of `scripts/statusline.sh` and set
  `CONTEXT_GUARD_STATE_DIR` to `/data/claude/context-guard/state`, so the one manual step in
  [Install](#install) is done for you there.
- The suite's managed settings (`images/workspace/rootfs/etc/claude-code/managed-settings.json`)
  set `allowedMcpServers` to an empty list and `allowManagedMcpServersOnly` to `true`. The
  suite's `docs/m4-test-rules.md` records that this blocks this plugin's `context-budget` MCP
  server, so the `context_budget` tool is not expected to be available there; that has not been
  run from this repository.

## License

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
