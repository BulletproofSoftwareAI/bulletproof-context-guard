# Install — bulletproof-context-guard

`bulletproof-context-guard` is a Claude Code plugin. It has **no build step** and **no
external runtime dependencies** beyond what a normal Claude Code + shell environment
already has.

## Requirements

| Requirement | Why |
|-------------|-----|
| [Claude Code](https://docs.claude.com/en/docs/claude-code) | Host for the plugin hooks and MCP server. |
| `bash` | All three lifecycle hooks and the status-line sensor are Bash. |
| `jq` | The hooks parse Claude Code's JSON hook input with `jq`. If `jq` is missing the sensor degrades to `⟳ --` and the hooks fall back to safe defaults. |
| Python **≥ 3.10** | Runs `mcp/server.py` and the standalone `hooks/thresholds.py` / `hooks/velocity.py` helpers. Standard library only — no `pip install` required. |

Verify:

```bash
bash --version
jq --version
python3 --version   # must be 3.10 or newer
```

## Install as a Claude Code plugin

From inside Claude Code:

```text
/plugin marketplace add BulletproofSoftwareAI/bulletproof-marketplace
/plugin install context-guard@bulletproof
```

This installs context-guard only, from the Bulletproof plugin catalog; `context-guard@bulletproof`
is its one install name, whether you install it alone or with the rest of the suite. Then restart
Claude Code. To try a local checkout instead, run
`claude --plugin-dir /path/to/bulletproof-context-guard` (this repository is also a single-plugin
marketplace for development, which installs as `context-guard@context-guard`).

The hooks self-register through `hooks/hooks.json`. Three events are wired:

- `SessionStart` → `hooks/session_start.sh`
- `PreToolUse` → `hooks/warn.sh`
- `PreCompact` → `hooks/pre_compact.sh`

`${CLAUDE_PLUGIN_ROOT}` in `hooks/hooks.json` is expanded by Claude Code to the plugin's
install path, so no manual path editing is needed.

## Wire the status-line sensor (required)

The escalation logic is driven by `scripts/statusline.sh`, which must be registered as
your Claude Code **status line** so it receives the live context telemetry on every
render. A plugin cannot set your status line, so this is a one-time manual edit of
`~/.claude/settings.json` (or `$CLAUDE_CONFIG_DIR/settings.json`):

```json
{
  "statusLine": {
    "type": "command",
    "command": "<plugin-path>/scripts/statusline.sh"
  }
}
```

`<plugin-path>` is where Claude Code installed the plugin. For a marketplace install that
is a versioned directory under `~/.claude/plugins/cache/bulletproof/context-guard/`; run
`ls -d ~/.claude/plugins/cache/bulletproof/context-guard/*/` to see it, and update the
path after a plugin update (with the development marketplace the directory is
`~/.claude/plugins/cache/context-guard/context-guard/`).

Without the status-line wiring the hooks still run, but the escalation `level`/`notified`
flags are never written, so no tier warnings fire. The sensor also writes each session's
raw telemetry to `<state dir>/sessions/<id>/raw`, which `warn.sh`, `pre_compact.sh` and the
MCP server read.

## The MCP server

The `context_budget` tool is served by `mcp/server.py` over stdio and registers itself
from the plugin's `.mcp.json` (server name `context-budget`, path
`${CLAUDE_PLUGIN_ROOT}/mcp/server.py`). No manual MCP configuration is needed. Check it
with `/mcp` inside Claude Code.

If you previously registered the server by hand (for example in `~/.claude.json`), remove
that entry after installing the plugin so the tool is not listed twice.

## State directory

Since 3.8.0 runtime state lives **outside** the plugin, in
`${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/state` (override with
`CONTEXT_GUARD_STATE_DIR`), so plugin updates keep it:

- `sessions/<session_id>/` — per-session `raw` telemetry, `effective`, `level`,
  `notified`, `velocity`, `deesc`, `state_saved`, and the `session-state.md` fallback.
- `telemetry/` — structured JSON events for downstream consumers.
- `compaction.log` — auto-compaction samples feeding the dynamic threshold.
- `compaction-skipped.log` — manual/early `/compact` events (audit only).
- `warnings.log` — every warning fired, with tier + trigger.

The directory is safe to delete — it is rebuilt on the next session, at the cost of the
learned compaction threshold. Stale per-session directories older than 24h are
auto-pruned on `SessionStart`. Upgrading from 3.7 or earlier copies the old in-plugin
`state/` across once; see [CONFIGURATION](CONFIGURATION.md#state-migration-37-and-earlier--38).

## Verify the install

Run the bundled test suites (no Claude Code session required — they drive the hooks
directly via their state-file contract, each in its own temporary state directory, so
they never touch your real state):

```bash
bash tests/run_tests.sh
```

Expected last line: `Suite: 10/10 test files passed`.

---

Apache-2.0 © 2026 bulletproofsoftware-ai. See [LICENSE](../LICENSE) and [NOTICE](../NOTICE).
