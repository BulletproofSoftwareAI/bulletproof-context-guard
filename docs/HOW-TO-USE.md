# How to Use — bulletproof-context-guard

Once [installed](INSTALL.md), the plugin runs automatically. This guide explains the
day-to-day behavior you will see, how to use the MCP tool, and the optional
`/context-guard:audit` command.

`<state dir>` below means `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`, or
`CONTEXT_GUARD_STATE_DIR` if you set it (see [CONFIGURATION](CONFIGURATION.md)).

## The status line

With `scripts/statusline.sh` wired as your status line, every render shows:

```
<model>  <used>% used (<tokens>)/<window>  <urgency>  │  <usage meter>
```

The urgency marker reflects the current tier: `◆` (L1), `◆◆` (L2), `◆◆◆` (L3),
`CRITICAL` (L4), or nothing at L0 (normal). Before any API telemetry is available the
sensor prints `⟳ --`.

The usage meter shows your subscription's rate-limit windows when Claude Code passes
them to the status line (`rate_limits.five_hour` and `rate_limits.seven_day`), for
example `5h ▰▰▱▱▱ 42% · wk ▰▰▰▰▰ 98% ↻Fri 8pm`: one bar block per 20%, yellow from 70%,
red from 85%, and the time the weekly window resets (the 5-hour reset when it is the only
window). Either window may be missing; with no `rate_limits` in the input nothing is
shown. Turn it off with `CONTEXT_GUARD_USAGE_METER=0` or
`configuration.statusline.usage_meter: false` ([CONFIGURATION](CONFIGURATION.md)).

## Escalation warnings

You do not trigger these — the `PreToolUse` hook injects them into the model's context
(`hookSpecificOutput.additionalContext`) when the session crosses into a higher tier. They
are instructions for the model and are not shown on your screen; the status line shows you
the level. Each tier fires **once**:

- **L1 (≤30% to compaction)** — a nudge to optimize: delegate exploration to subagents,
  use `offset`/`limit` on Read, cap Grep with `head_limit`, summarize instead of quoting.
- **L2 (≤15%)** — write the session state (task, findings, next steps, key paths) to the
  session's state file, along with other tool calls, and keep working.
- **L3 (≤7%)** — state saved: keep working. Not saved: the same request.
- **L4 (≤3%)** — as L3, and auto-compaction is next. A save more than 40 tool calls old:
  one request to add what changed since. If the state is still not saved after
  5 more tool calls and a new model step, one reminder follows. **No tool is ever refused.**

Once the state is saved nothing more is asked until the next compaction. Tool calls made
inside a subagent get no message and do not use up the main thread's (this needs a Claude
Code version that sends `agent_id` in the hook input).

The distances above are the defaults; each message quotes the configured
`thresholds.level_N_distance`.

Since v3.7 no tier tells the model to stop, wind down or start a new session. Earlier
releases did, and hard-blocked subagent dispatch at L4; the model complied and ended the
session before auto-compaction could run, so the "compaction recovery" path rarely
happened at all.

State is saved to `<state dir>/sessions/<session_id>/session-state.md`, one file per
session. Up to 3.9 the messages named one `memory_scratch` key, `session-state`, for all
sessions, so two sessions on one machine could overwrite each other's state. A save
confirmed that way before the update is still read once after the next compaction.

The messages say that the user need not be told, and they are not shown on your screen.

### How a save is recognized

There is no confirm step: a non-empty `session-state.md` is the save. At compaction it is
renamed to `session-state.resume.md`, which the resume message names, so the next cycle
starts without one.

The default state directory is under `~/.claude`, which Claude Code protects: outside
`bypassPermissions` mode the write can bring up a permission prompt. If it is refused the
session simply continues from the summary. To avoid the prompt, set
`CONTEXT_GUARD_STATE_DIR` to a directory outside `~/.claude` and allow writes there.

### How much a save is worth

Little, as far as it was measured. In 300 main-session compactions of one user, 209 had a
save before them, and in 24 of those (11%) the saved state was read within the next 15 tool
calls. Claude Code writes its own summary at every compaction and the work mostly continues
from that. This is why a save is not asked for again once it is there, and never in a call of its own.

## Compaction recovery

When Claude Code compacts (auto or `/compact`):

1. `pre_compact.sh` records the event. If it was automatic (Claude Code says so; without
   that, remaining ≤ `max_sample_remaining`, default 30) it is appended to `compaction.log` and
   feeds the dynamic threshold; otherwise it is routed to `compaction-skipped.log` so
   manual `/compact` events do not poison the estimate.
   It then clears the session's escalation state (`level`, `notified`, `velocity`,
   `deesc`), so the tier is re-derived from the first status-line render after
   compaction.
2. On the next `SessionStart` with `source=compact`, velocity samples and any pending
   de-escalation are discarded (invalid after compaction). The recovery message points at
   the saved file, or says that nothing was saved and to continue from the summary. It goes to
   the model and is not shown on your screen.

Compactions inside a subagent change none of this: they neither clear the main thread's
levels nor feed the threshold.

## The `context_budget` MCP tool

The MCP server exposes one tool:

### `context_budget`

Returns the current context-window usage with a 5-compartment breakdown, prompt-cache
behaviour, escalation tier, cost, and the active thresholds.

**Input** (all optional):

| Field | Type | Description |
|-------|------|-------------|
| `session_id` | string | A specific session ID. If omitted, the most recently updated session is used. Must be a single plain path segment (`[A-Za-z0-9._-]`, not starting with `.`); anything else, or an ID that resolves outside the sessions directory, returns `{"error": "Invalid session_id"}`. |

**Output** (abridged shape):

```json
{
  "session_id": "…",
  "model": { "id": "…", "display_name": "…" },
  "summary": {
    "window_size": 200000,
    "tokens_used": 0,
    "tokens_remaining": 200000,
    "used_percentage": 0,
    "remaining_percentage": 100
  },
  "compartments": {
    "system_prompt":        { "tokens": 0, "percentage": 0.0, "description": "…" },
    "conversation_history": { "tokens": 0, "percentage": 0.0, "description": "…" },
    "tool_results":         { "tokens": 0, "percentage": 0.0, "description": "…" },
    "file_contents":        { "tokens": 0, "percentage": 0.0, "description": "…" },
    "working_memory":       { "tokens": 0, "percentage": 0.0, "description": "…" }
  },
  "cache": { "hit_ratio": 0.99, "mid_session_breaks": 0, "break_tokens": 0, "creation_cost_share_pct": { "…": "…" }, "…": "…" },
  "escalation": { "tier": 0, "label": "NORMAL", "distance_to_compaction": 84, "action": "…" },
  "cost": { "total_cost_usd": 0, "session_duration_ms": 0 },
  "thresholds": { "level_1_distance": 30, "level_2_distance": 15, "level_3_distance": 7, "level_4_distance": 3 },
  "estimation_method": "transcript_analysis | heuristic",
  "timestamp": "…"
}
```

**How the compartments are estimated.** Claude Code only exposes aggregate token counts,
so the server estimates the split. When a `transcript_path` is available it parses the
session transcript JSONL, walks each message's content blocks, attributes every
`tool_result` to the tool that produced it via `tool_use_id` (Read results count as file
contents, separately from `tool_results`), counts only context-bearing attachment rows (hook execution records that never
reach the model are excluded), and scales the proportions onto the effective window so the
compartments sum to `tokens_used`, reporting `estimation_method: "transcript_analysis"`.
In that mode the four measured categories absorb the whole of `tokens_used`, so
`working_memory` holds only integer-rounding residue (a few tokens); it carries a real
share only under the heuristic. When no transcript is available it falls back to fixed heuristic
ratios (`estimation_method: "heuristic"`). Treat the compartment figures as **estimates**,
not exact accounting — the summary token totals are authoritative; the per-compartment
split is indicative.

The `escalation` tier uses the same dynamic threshold as the status line (the
`dynamic_threshold.*` settings, the `max_sample_remaining` filter and clamp). It is the
instantaneous distance tier: it applies neither the velocity bump nor the de-escalation
hysteresis, so it can differ from the tier the warnings enforce. Its `action`
text follows the v3.7 rule: save state, then continue working.

The `cache` block is read from the `usage` fields of the transcript's assistant turns:
`hit_ratio` is cache reads over all input, a "break" is a mid-session turn that re-primes
the cache (writes more than it reads, above a 10,000-token floor; the first prime is not a
break), and `creation_cost_share_pct` is a range because the server cannot see which cache
TTL tier the session used.

Calling `context_budget` also writes a `context_budget` telemetry event to
`<state dir>/telemetry/<session_id>.json` for downstream consumers.

`.mcp.json` and the server's `tools/list` both declare exactly this one tool; a test keeps
them in agreement. Velocity and adaptive-threshold data come from the standalone
`hooks/velocity.py` and `hooks/thresholds.py` helpers, not from MCP — see
[ADMINISTRATOR](ADMINISTRATOR.md).

## The `/context-guard:audit` command (optional)

`context_budget` measures a running session. `/context-guard:audit` measures what every
session loads before the first prompt — `CLAUDE.md`, the skill and agent listings, hooks
and, with `--probe`, the MCP tool catalogue per server — and writes a dated report. With a
skill-usage log configured it also lists skills you have not used in the lookback window.
It recommends; it never archives or edits anything. Configuration:
[CONFIGURATION](CONFIGURATION.md#static-audit).

## Tuning behavior

All tunables live in `plugin.json` under `configuration` and are read live by the sensor,
hooks and MCP server — no restart of the plugin is needed, just start a fresh session:

- `thresholds.level_{1..4}_distance` — how close (in remaining-%) each tier fires.
- `velocity.escalation_rate` — velocity sensitivity (the burn-rate window is fixed at
  the last 3 readings).
- `dynamic_threshold.fallback` / `.max_sample_remaining` / `.log_entries` — the adaptive
  compaction-threshold window and its guardrails.
- `thresholds.deescalate_confirm` — readings needed before the tier falls again.
- `retention.*` — log rotation size and telemetry age.

The standalone Python helpers additionally honor environment variables
(`CONTEXT_VELOCITY_THRESHOLD`, `CONTEXT_HARD_FLOOR`, `CONTEXT_TIER_*`, etc.) documented in
[ADMINISTRATOR](ADMINISTRATOR.md).

---

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](../LICENSE) and [NOTICE](../NOTICE).
