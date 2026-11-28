# Briefing Document: bulletproof-context-guard 3.8.3

This document describes bulletproof-context-guard 3.8.3 in Bulletproof suite v1.0.0, released 2026-11-28, public at github.com/BulletproofSoftwareAI/bulletproof-context-guard, open for anyone to install.

---

## Executive Summary

**bulletproof-context-guard** is a plugin for Claude Code that measures context window usage and provides early warnings before context space is exhausted. While Claude Code natively handles auto-compaction and large context windows, it lacks detailed visibility into what specific content consumes context. `bulletproof-context-guard` addresses this gap by serving as a diagnostic instrument that breaks down real-time usage into five distinct compartments: system prompt, conversation history, tool results, file contents, and working memory.

In addition to context breakdown analysis, the plugin features a 4-tier advisory escalation system (L1 through L4) driven by a dynamically learned compaction threshold, token-level precision, moving-average velocity tracking, and silent tier de-escalation hysteresis. Designed around non-blocking operation, every warning tier guides the AI model to save state and continue working into auto-compaction without refusing operations or blocking subagent dispatches. Runtime state is stored isolated outside the plugin installation directory to ensure persistence across marketplace updates.

The plugin comprises three cooperating components: a Bash hook-driven context monitor, a Python Model Context Protocol (MCP) server providing the `context_budget` tool, and an optional static audit script (`/context-guard:audit`) that measures pre-prompt context loading and MCP tool overhead.

---

## Detailed Analysis of Key Themes

### 1. What It Is
`bulletproof-context-guard` is an open-source observability and advisory plugin designed for Claude Code. It answers the fundamental diagnostic question: *what is consuming this session's context?*

#### Primary Core Purpose
* **Measurement over Alarms:** Claude Code natively executes auto-compaction when context fills. `bulletproof-context-guard` acts primarily as a relative measurement instrument, enabling users to analyze token allocations across workspace activities (such as scoping tools per node or trimming MCP servers).
* **Prompt-Cache Measurement:** Tracks prompt-cache hit ratios, mid-session cache re-primes ("breaks" exceeding a 10,000-token threshold), and the proportion of effective input cost resulting from cache writes across time-to-live (TTL) tiers.
* **Advisory Escalation:** Injects context-awareness warnings directly into the AI model's prompt stream (`hookSpecificOutput.additionalContext`) as well as user-facing system notifications (`systemMessage`).

#### The Three Cooperating Components
1. **Hook-Driven Context Monitor:** A status-line sensor (`scripts/statusline.sh`) and three Bash lifecycle hooks (`SessionStart`, `PreToolUse`, `PreCompact`) that monitor context telemetry, compute escalation tiers, and handle post-compaction state recovery.
2. **MCP Server:** A standard stdio MCP server (`mcp/server.py`) exposing the `context_budget` tool to deliver real-time compartment breakdowns, cache metrics, dynamic threshold statistics, and session cost data.
3. **Optional Static Audit:** A standalone tool (`scripts/context-audit.py` / `/context-guard:audit`) that analyzes static files loaded at session startup (`CLAUDE.md`, skill/agent listings, hooks) and optionally probes the token footprint of configured MCP tool catalogues.

---

### 2. How It Works

#### Telemetry Processing and Threshold Calculation
The escalation system relies on `scripts/statusline.sh`, which runs on every status-line render. The sensor calculates the session's **distance to compaction**:

$$\text{Distance to Compaction} = \text{Remaining Context \%} - \text{Dynamic Compaction Threshold}$$

* **Token Basis-Point Precision:** When raw token counts are provided by the host environment, distance is computed in basis points (hundredths of a percent) for sub-percent accuracy, falling back to integer percentages when token counts are unavailable.
* **Velocity Tracking:** Tracks a moving average of context consumption burn rate (remaining percentage drop per turn over the last 3 readings). If consumption accelerates beyond `velocity.escalation_rate` (default 5% drop/turn), the enforced tier is bumped up by one level early.

#### The Four Advisory Escalation Tiers
All escalation guidance is non-blocking and instructs the model to carry on working into auto-compaction:

| Tier | Label | Trigger Distance | Guidance & System Behavior |
| :--- | :--- | :--- | :--- |
| **L1** | LOW | $\le 30\%$ | Nudge to optimize context: delegate exploration to subagents, apply `offset`/`limit` on `Read`, cap `Grep` with `head_limit`, and summarize instead of quoting large texts. |
| **L2** | MEDIUM | $\le 15\%$ | Silently save session state (via `memory_scratch` or to `<session dir>/session-state.md`), summarize outputs, and keep working. |
| **L3** | HIGH | $\le 7\%$ | Save final state with explicit resume steps and continue working; auto-compaction is treated as the designed handoff. |
| **L4** | CRITICAL | $\le 3\%$ | Auto-compaction imminent. Re-emits a persistent reminder on every tool call. Subagent dispatches (`Agent` tool, or `Task` on older builds) receive an advisory warning to keep returned payloads compact. **No tools are ever blocked.** |

#### Compaction Recovery Lifecycle
1. **Pre-Compaction Event:** When auto-compaction triggers, `hooks/pre_compact.sh` captures the event. If the remaining percentage is $\le 30\%$ (`max_sample_remaining`), it appends the sample to `compaction.log` to calibrate the dynamic threshold. Higher remaining values (manual `/compact`) are diverted to `compaction-skipped.log`. Session escalation flags (`level`, `notified`, `velocity`, `deesc`) are cleared.
2. **Post-Compaction Bootstrap:** On the subsequent `SessionStart` event (with `source=compact`), the hook checks for the presence of a confirmation file written by the model (`echo saved > <state dir>/sessions/<session_id>/state_saved`).
   * **Good Recovery:** If `state_saved` exists, the plugin instructs the model to retrieve its saved state and resume smoothly.
   * **Degraded Recovery:** If `state_saved` is missing, the plugin alerts the model that state saving was unconfirmed and prompts for user guidance.

---

### 3. Design and Safety Properties

* **Compaction-Friendly Non-Blocking Architecture:** Since v3.7, the plugin no longer denies subagent dispatches or instructs the model to pause/stop sessions. By encouraging continuous operation into auto-compaction, it allows Claude Code’s built-in state handoff mechanisms to function as intended.
* **Dynamic Threshold Calibration and Anti-Poisoning:** The compaction boundary is learned dynamically from the last 10 auto-compaction samples in `compaction.log` (default fallback is 16%). Manual `/compact` commands executed at high remaining context headroom (e.g., 94% remaining) are filtered out via `max_sample_remaining` (30%) and logged separately to prevent threshold inflation ("threshold poisoning").
* **Tier Hysteresis and Silent De-escalation:** If context usage drops without triggering a compaction (such as micro-compactions or transient velocity bursts), the enforced tier drops only after `thresholds.deescalate_confirm` (default 2) consecutive lower readings. Tier de-escalation occurs silently without re-announcing warnings.
* **Runtime State Isolation:** All runtime state is kept outside the plugin installation directory in `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state` (configurable via `CONTEXT_GUARD_STATE_DIR`). This prevents marketplace updates from wiping learned compaction thresholds, telemetry, or warning histories. Legacy state directories from pre-3.8 versions are migrated once automatically.
* **Input Containment & Path Validation:** The MCP server strictly validates the untrusted `session_id` argument. It requires a single plain path segment (`[A-Za-z0-9._-]`, no leading dot) resolving strictly inside the `sessions/` directory. Outward symlinks, absolute paths, and parent path traversals (`../`) are refused to prevent arbitrary file reading or writing.
* **Zero Vendored Dependencies:** Built entirely with Bash and standard Python $\ge 3.10$ libraries (`json`, `pathlib`, `subprocess`, `re`, `os`, etc.) along with `jq`. It requires no external package installation, Docker containers, or build steps.

---

### 4. Installation

#### Prerequisites
* **Claude Code Host Environment**
* **Bash Interpreter**
* **jq Utility:** Required for parsing JSON hook payloads (degrades gracefully if absent).
* **Python $\ge 3.10$:** Standard library only.

#### Installation Steps
Execute the following commands from within Claude Code:

```text
/plugin marketplace add BulletproofSoftwareAI/bulletproof-marketplace
/plugin install context-guard@bulletproof
```

After installing, restart Claude Code.

#### Status-Line Wiring (Mandatory Manual Step)
Because plugins cannot modify user settings files automatically, `scripts/statusline.sh` must be manually configured as the status line sensor in `~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`):

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.claude/plugins/cache/bulletproof/context-guard/<version-dir>/scripts/statusline.sh"
  }
}
```

The plugin path points to the versioned directory within `~/.claude/plugins/cache/bulletproof/context-guard/`. Without this wiring, context telemetry is not processed, and escalation tier warnings will not fire.

#### Verification
Verification can be executed using the offline test suite:

```bash
bash tests/run_tests.sh
```

All 9 test suites execute within isolated temporary state directories without modifying production state files.

---

### 5. Usage, Configuration, and Administration

#### Day-to-Day Status Line Interface
When configured, the status line displays real-time session stats and urgency indicators:

$$\text{\texttt{<model>  <used>\% used (<tokens>)/<window>  <urgency>}}$$

* **Urgency Markers:** `◆` (L1), `◆◆` (L2), `◆◆◆` (L3), `CRITICAL` (L4), or blank for L0 (Normal). Displays `⟳ --` prior to receiving initial API telemetry.

#### The `context_budget` MCP Tool
Served over stdio by `mcp/server.py` and auto-registered via `.mcp.json`.

* **Estimation Methods:**
  * **Transcript Analysis Mode:** When session transcripts are readable, content blocks and attachment rows are parsed. `tool_result` blocks are attributed to originating tools (`Read` calls count as `file_contents`). Non-context hook records are excluded. Proportions are scaled onto the effective auto-compact window so compartments sum exactly to total tokens used. `working_memory` holds only rounding residue (a few tokens).
  * **Heuristic Mode:** If transcripts are unavailable, a fixed estimation split is applied: system prompt (20%), conversation history (25%), tool results (30%), file contents (15%), and working memory (10%).

* **Known Gap:** MCP and tool schema definitions are grouped inside `system_prompt`. There is no separate `tool_definitions` compartment in `context_budget`.

#### Static Session-Load Audit (`/context-guard:audit`)
Executes `scripts/context-audit.py` to evaluate pre-prompt context loading:
* **Default Audit:** Measures static token weight of `CLAUDE.md`, skill listings, agent listings, and active hooks.
* **Opt-In MCP Probe (`--probe`):** Spawns a single headless `claude -p` session to measure MCP tool names loaded per server.
* **Dead-Weight Analysis:** When configured with a skill usage JSONL log, identifies unused personal skills across a configurable lookback window (default 45 days).

#### Configuration Reference (`plugin.json` -> `configuration`)

| Key | Default | Description |
| :--- | :--- | :--- |
| `thresholds.level_1_distance` | `30` | Distance-to-compaction (%) for L1 LOW warning. |
| `thresholds.level_2_distance` | `15` | Distance-to-compaction (%) for L2 MEDIUM warning. |
| `thresholds.level_3_distance` | `7` | Distance-to-compaction (%) for L3 HIGH warning. |
| `thresholds.level_4_distance` | `3` | Distance-to-compaction (%) for L4 CRITICAL warning. |
| `thresholds.deescalate_confirm` | `2` | Consecutive lower readings required before tier de-escalates. |
| `velocity.escalation_rate` | `5` | Burn-rate drop (%/turn over 3 readings) triggering +1 tier escalation. |
| `dynamic_threshold.log_entries` | `10` | Recent auto-compaction samples averaged for threshold learning. |
| `dynamic_threshold.fallback` | `16` | Compaction threshold percentage used when no samples exist. |
| `dynamic_threshold.max_sample_remaining` | `30` | Maximum remaining percentage accepted for auto-compaction samples. |
| `retention.warnings_log_max_bytes` | `1048576` | Size boundary (1 MB) for rotating `warnings.log` and `compaction-skipped.log`. |
| `retention.telemetry_max_age_days` | `7` | Retention window in days for pruning old telemetry JSON files on `SessionStart`. |

#### Administrative Environment Overrides
* `CONTEXT_GUARD_STATE_DIR`: Overrides runtime state storage directory (default: `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`).
* `CLAUDE_CONFIG_DIR`: Claude Code configuration directory (default: `~/.claude`).
* `CLAUDE_CODE_AUTO_COMPACT_WINDOW`: Overrides auto-compact window evaluation size.
* `CONTEXT_GUARD_AUDIT_CONFIG`: Path to audit configuration file (default: `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json`).

#### Runtime State File Structures
Stored in `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`:
* `sessions/<id>/raw`: Raw status line JSON payload.
* `sessions/<id>/effective`: Rebased usage metrics against effective window.
* `sessions/<id>/level` & `notified`: Escalation flags and current enforced tier.
* `sessions/<id>/state_saved`: Marker file written by model confirming state save.
* `sessions/<id>/session-state.md`: Plain-file state fallback when `memory_scratch` is unavailable.
* `compaction.log`: Unrotated auto-compaction dataset feeding dynamic threshold.
* `compaction-skipped.log`: Audit log for manual `/compact` events.
* `warnings.log`: Historical record of emitted warnings (rotated at 1 MB).
* `telemetry/`: Structured JSON telemetry output (`context_budget` events and warning events).

---

### 6. What Is New in 3.8.3 (and the 3.8.x Series)

#### Version 3.8.3 Specifics
* **Repository Alignment:** Updated all repository links, documentation references, and plugin install commands to point at the official `BulletproofSoftwareAI` organization. No changes were introduced to the core hooks, MCP server, or audit script logic.

#### Key Enhancements Across the 3.8.x Release Series
* **State Directory Relocation (3.8.0):** Moved all runtime state out of the plugin installation directory into `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state`, enabling state and dynamic thresholds to persist across plugin updates. Included automatic one-time migration for pre-3.8 state directories.
* **Hook Timeout Realignment (3.8.0):** Corrected hook timeout definitions from milliseconds to seconds to match Claude Code specifications (`SessionStart`: 30 s, `PreToolUse`: 10 s, `PreCompact`: 30 s).
* **Security & Path Traversal Fix (3.8.0):** Re-instated path validation on `session_id` arguments in `context_budget` to strictly enforce resolution within the `sessions/` directory, preventing arbitrary path reads and outward symlink traversal.
* **Static Session Load Audit (3.8.0):** Introduced `/context-guard:audit` and `scripts/context-audit.py` to analyze pre-prompt overhead and probe MCP tool catalogues.
* **Robust UTF-8 Log Handling (3.8.2):** Standardized log reading in standalone helpers (`velocity.py` and `thresholds.py`) using `errors="replace"` to handle corrupted or non-UTF-8 bytes without breaking the zero-exit-code contract.
* **Dynamic Threshold Synchronization (3.8.1):** Aligned `context_budget` escalation logic with status-line dynamic-threshold rules, unified token count calculation across summary and compartment outputs, and expanded `autoCompactWindow` lookup path resolution.

---

## Important Quotes with Context

> **"Measures where your context window actually goes — and warns before you run out."**
> — *README.md*  
> **Context:** Defines the core mission of `bulletproof-context-guard`. It highlights that monitoring context allocation is just as vital as receiving high-watermark alarms.

> **"Measurement is the primary job. Claude Code now handles the warning case natively — auto-compaction and much larger windows mean 'you are running out' is far less useful than it once was. What no first-party feature reports is the breakdown: which category of content is buying how much of your window."**
> — *README.md*  
> **Context:** Clarifies the product's architectural shift. As base LLM platforms add built-in auto-compaction, the plugin's primary value shifts to structural context breakdown and telemetry.

> **"The guard no longer ends sessions before compaction can fire... Every tier now says to keep working; compaction is the designed handoff and the post-compaction resume replays the saved state."**
> — *CHANGELOG.md (v3.7.0)*  
> **Context:** Explains the design change introduced in v3.7.0. Earlier versions issued hard `deny` decisions on subagent dispatches and instructed models to halt sessions, which prevented auto-compaction from running and broke session continuity.

> **"session_id is untrusted input. It must be a single plain path segment and must resolve inside the sessions directory (outward symlinks refused)..."**
> — *docs/ADMINISTRATOR.md*  
> **Context:** Details the security model of the `context_budget` MCP tool. Because `session_id` can be supplied by external callers or model prompts, strict path sanitization prevents directory traversal attacks.

> **"Treat the numbers as a relative instrument — good for 'what changed after I scoped tools per node,' not for billing."**
> — *README.md*  
> **Context:** Sets expectations regarding compartment breakdown accuracy. Because Claude Code does not expose native per-category token accounting, transcript-derived percentages serve as operational benchmarks rather than exact financial accounting.

---

## Actionable Insights

### For System Administrators and Operators
1. **Complete the Manual Status-Line Wiring:** Immediately after installing `context-guard@bulletproof`, add `scripts/statusline.sh` to `~/.claude/settings.json`. Without this step, status line context rendering will not supply telemetry, rendering tier escalations inactive.
2. **Export State Directory Variable for Custom Configurations:** If `CLAUDE_CONFIG_DIR` or a custom `CONTEXT_GUARD_STATE_DIR` is used, export it within the global shell environment. This guarantees that the status line sensor, lifecycle hook scripts, and Python MCP server resolve the exact same state path.
3. **Audit Status Line Path Following Marketplace Updates:** When updating the plugin via marketplace commands, verify that the `statusLine.command` path in `settings.json` points to the updated versioned directory under `~/.claude/plugins/cache/bulletproof/context-guard/`.

### For Developers and Model Users
1. **Leverage `context_budget` for MCP Server Optimization:** Use the MCP `context_budget` tool to evaluate context growth during long sessions. If `system_prompt` dominates usage, consider trimming unused MCP tools or scoping tool definitions per node.
2. **Execute Static Session Audits:** Run `/context-guard:audit --probe` periodically to measure the pre-prompt token footprint generated by `CLAUDE.md`, active hooks, and MCP tool catalogues.
3. **Verify Post-Compaction State Saves:** Ensure assistants respond to L2–L4 escalation nudges by executing the marker command (`echo saved > <state dir>/sessions/<session_id>/state_saved`). This marker guarantees that sessions recover gracefully following auto-compaction.