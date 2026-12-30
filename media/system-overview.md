# Briefing Document: bulletproof-context-guard 3.10.1

This document describes bulletproof-context-guard 3.10.1, released 2026-12-27, public at github.com/BulletproofSoftwareAI/bulletproof-context-guard, open for anyone to install.

## What it is

A Claude Code plugin that shows how full a session's context is and helps the session survive compaction. When the context window is nearly full, Claude Code compacts it: the conversation is replaced by a summary, and details are lost. The guard measures how far away that point is, tells the model in time to save its state, and points it to the saved state afterwards.

It advises. It never refuses a tool call.

## What it measures

- **Distance to compaction.** The remaining context minus the point where this session is expected to compact. That point is learned from earlier automatic compactions of the main thread with the same window size. Until there are samples, it is taken as 33k tokens below the window.
- **Compartments.** An estimate of what fills the context: system prompt (tool definitions included), conversation history, tool results, file contents and working memory. The estimate comes from the transcript, or from a fixed split when there is none. It is meant for comparing, not for billing.
- **Prompt cache.** Hit ratio, breaks and the share of writes.
- **Subscription usage.** The status line shows the five-hour and weekly windows when Claude Code passes them on.

## The four levels

| Level | Distance to compaction | What the model is told |
|---|---|---|
| L1 | 30% or less | Use less context: delegate, read parts of files, cap search results |
| L2 | 15% or less | Save the session state to `session-state.md`, and keep working |
| L3 | 7% or less | The same request, only if the state is not saved |
| L4 | 3% or less | As L3, and one reminder after 5 more tool calls if it is still not saved |

Each level speaks once. The distances can be changed. Since 3.10.1 these messages go to the model only and are not shown on your screen; the status line shows the level. Inside a subagent the guard is silent.

## Recovery

A saved state is a file with text in it; no confirm command is needed. Each session has its own file. After a compaction the guard points the model to it. A saved state is kept for 14 days.

## The audit

`/context-guard:audit` measures what every session loads before the first prompt: `CLAUDE.md`, the skill and agent listings and the hooks. With `--probe` it also measures the MCP tool catalogue, which starts one short headless Claude session. It reports what the guard itself cost, from the guard's own log.

## What is new since 3.8

- **3.10.1:** the messages are no longer shown on your screen.
- **3.10.0:** each level speaks once and the texts are shorter. The guard measures against the point where the session really compacts: subagent compactions no longer count as samples, and the window comes from what Claude Code reports (2.1.336 or later).
- **3.9.0:** the subscription usage meter in the status line.

## Install

```
/plugin marketplace add BulletproofSoftwareAI/bulletproof-marketplace
/plugin install context-guard@bulletproof
```

One step is manual: connect the status line sensor, as the README describes. Without it the guard gets no numbers and gives no warnings. It needs bash, jq and Python 3.10 or later. Its state is kept in `~/.claude/context-guard/state`, or under `CLAUDE_CONFIG_DIR` if that is set.

## Known limits

- The compartments are estimates.
- The messages are advice. A model can ignore them.
- Without the status line sensor there are no warnings.
- The guard does not prevent compaction and cannot bring back what was never saved.
