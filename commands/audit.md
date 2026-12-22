---
description: Audit what every session loads before the first prompt (CLAUDE.md, skill/agent listings, hooks, optional MCP catalogue) and, if configured, list unused skills
argument-hint: "[--probe] [--no-probe] [--config <file>] [--stdout]"
allowed-tools: Bash(python3:*), Read
---

# Context Guard — static session-load audit

`context_budget` measures what a running session holds. This audit measures the fixed
cost every session starts with. For MCP tools (`--probe`) it counts the tools per server
and the token weight of their names, as a deferred-tool session lists them; full input
schemas are not measured.

1. Run the audit (read-only apart from the report file it writes):

   ```bash
   python3 "${CLAUDE_PLUGIN_ROOT}/scripts/context-audit.py" $ARGUMENTS
   ```

   - `--probe` additionally starts ONE headless `claude -p` session (haiku, all built-in
     tools disabled, no session persistence) to read the MCP tool catalogue exactly as a
     session loads it. It is off by default; enable it per run with `--probe` or
     permanently with `"mcp_probe": true` in the config file.
   - The dead-weight (unused skills) section only runs when a `usage_log` is configured.
     Configuration: `${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json`
     (see `docs/CONFIGURATION.md` in the plugin).

2. Read the report file whose path the script prints.

3. Reply with a one-screen summary:
   - a table of the always-loaded blocks (CLAUDE.md, skill listing, agent listing,
     MCP names if measured, hook count),
   - the largest trim candidates with their measured size,
   - what context-guard itself cost (messages, state saves),
   - unused skills, if the dead-weight check ran,
   - recommended actions. Trim levers: shorten skill/agent `description` fields;
     `permissions.deny` on individual MCP tools; `disabledMcpjsonServers` for a whole
     `.mcp.json` server.

   Link the report file; do not paste it.

Do NOT archive, edit or delete any skill, agent, setting or MCP server as part of this
command. Recommend only; the user decides and asks for changes separately.
