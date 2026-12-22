#!/usr/bin/env python3
"""context-audit.py — static session-load and dead-weight audit (optional).

context_budget measures what a RUNNING session holds. This script measures what
every session STARTS with before the first prompt: CLAUDE.md, the skill and
agent listings, hooks, and (optionally) the MCP tool catalogue — the
"tool_definitions" weight that context_budget cannot see. With a skill-usage
log configured it also lists installed personal skills that have not been used
in the lookback window.

Stdlib-only and read-only apart from the report it writes. Prints a one-screen
summary and writes a dated markdown report.

Configuration (all optional) — JSON at
  $CONTEXT_GUARD_AUDIT_CONFIG, else ${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/audit.json
  {
    "report_dir":   "<dir>",        default ${CLAUDE_CONFIG_DIR:-~/.claude}/context-guard/reports
    "usage_log":    "<file.jsonl>", default none -> dead-weight check skipped.
                                    One JSON object per line: {"ts": <epoch s>, "slug": "<skill>"}
    "keep_always":  ["skill", ...], skills never reported as unused (default [])
    "window_days":  45,             usage lookback
    "mcp_probe":    false,          start one headless `claude -p` to read the MCP catalogue
    "mcp_heavy_tools": 100,         servers listing more tools than this are flagged
    "local_plugins_dir": "<dir>"    default ${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/local
  }
Flags: --probe / --no-probe override "mcp_probe"; --config <file>; --stdout (no report file).
"""
import glob
import json
import os
import platform
import re
import subprocess
import sys
import time
from collections import Counter
from datetime import date
from pathlib import Path

HOME = os.path.expanduser("~")
CLAUDE = os.path.expanduser(os.environ.get("CLAUDE_CONFIG_DIR", "").strip() or f"{HOME}/.claude")
CHARS_PER_TOKEN = 3.5  # tool names are dense identifiers; estimate, not a count

DEFAULTS = {
    "report_dir": f"{CLAUDE}/context-guard/reports",
    "usage_log": None,
    "keep_always": [],
    "window_days": 45,  # longer than a monthly cadence so results do not flap
    "mcp_probe": False,
    "mcp_heavy_tools": 100,
    "local_plugins_dir": f"{CLAUDE}/plugins/local",
}


def managed_settings_path():
    """Where Claude Code reads root-owned managed settings on this platform."""
    system = platform.system()
    if system == "Darwin":
        return "/Library/Application Support/ClaudeCode/managed-settings.json"
    if system == "Windows":
        return r"C:\Program Files\ClaudeCode\managed-settings.json"
    return "/etc/claude-code/managed-settings.json"


# Hooks can live in managed settings as well as user settings; reading only the
# user file under-reports badly on machines that use managed settings.
HOOK_SOURCES = {
    "managed": managed_settings_path(),
    "user": f"{CLAUDE}/settings.json",
}


def load_config(argv):
    path = None
    if "--config" in argv:
        i = argv.index("--config")
        if i + 1 < len(argv):
            path = argv[i + 1]
    path = path or os.environ.get("CONTEXT_GUARD_AUDIT_CONFIG") or f"{CLAUDE}/context-guard/audit.json"
    cfg = dict(DEFAULTS)
    source = "defaults"
    if os.path.exists(path):
        try:
            with open(path) as f:
                user = json.load(f)
            if not isinstance(user, dict):
                raise ValueError("top level must be a JSON object")
            cfg.update({k: v for k, v in user.items() if k in DEFAULTS})
            source = path
        except (OSError, ValueError) as e:
            print(f"context-audit: ignoring unreadable config {path}: {e}", file=sys.stderr)
    for k in ("report_dir", "usage_log", "local_plugins_dir"):
        if cfg.get(k):
            cfg[k] = os.path.expanduser(str(cfg[k]))
    cfg["keep_always"] = set(cfg.get("keep_always") or [])
    try:
        cfg["window_days"] = max(1, int(cfg["window_days"]))
        cfg["mcp_heavy_tools"] = max(1, int(cfg["mcp_heavy_tools"]))
    except (TypeError, ValueError):
        cfg["window_days"], cfg["mcp_heavy_tools"] = DEFAULTS["window_days"], DEFAULTS["mcp_heavy_tools"]
    if "--probe" in argv:
        cfg["mcp_probe"] = True
    if "--no-probe" in argv:
        cfg["mcp_probe"] = False
    cfg["_source"] = source
    return cfg


def enabled_plugins():
    """Names of plugins that are ENABLED in user settings, or None if unknown.

    Disabled plugins ship no skills or agents into the session, so their
    frontmatter costs zero context and must not be reported as trim targets.
    """
    try:
        cfg = json.loads((Path(CLAUDE) / "settings.json").read_text())
    except Exception:
        return None
    return {key.split("@")[0] for key, on in (cfg.get("enabledPlugins") or {}).items() if on}


def local_agent_globs(local_plugins_dir):
    """Agent files from ENABLED directory-installed (local) plugins only."""
    enabled = enabled_plugins()
    paths = []
    for d in glob.glob(f"{local_plugins_dir}/*"):
        name = os.path.basename(d.rstrip("/"))
        if enabled is not None and name not in enabled:
            continue
        paths += glob.glob(f"{d}/agents/*.md")
    return paths


def _fm_text(path):
    try:
        with open(path) as f:
            m = re.match(r"^---\n(.*?)\n---", f.read(), re.S)
        return m.group(1) if m else ""
    except OSError:
        return ""


def frontmatter_len(path):
    return len(_fm_text(path))


def _fm_field(fm, key):
    m = re.search(rf'^{key}:\s*(.+?)(?=\n[a-zA-Z_-]+:|\Z)', fm, re.S | re.M)
    return " ".join(m.group(1).split()) if m else ""


def loaded_len(path):
    """Chars this file ACTUALLY contributes to every session's context.

    The session only receives `- <name>: <description>` in the skill/agent
    listing; `allowed-tools`, `metadata` and YAML comments never reach the
    model. Counting the whole frontmatter overstates weight and can point at
    the wrong trim target, so this is the metric to act on. Full frontmatter is
    reported alongside it only so the gap stays visible.
    """
    fm = _fm_text(path)
    if not fm:
        return 0
    # +4 for the "- " prefix and ": " separator the listing adds.
    return len(_fm_field(fm, "name")) + len(_fm_field(fm, "description")) + 4


def hook_counts():
    """{source: {event: n}} for every settings file that can carry hooks."""
    out = {}
    for source, path in HOOK_SOURCES.items():
        try:
            with open(path) as f:
                s = json.load(f)
        except FileNotFoundError:
            continue
        except Exception as e:
            out[source] = {"<unreadable>": str(e)}
            continue
        out[source] = {e: sum(len(g.get("hooks", [])) for g in gs)
                       for e, gs in (s.get("hooks") or {}).items()}
    return out


def probe_mcp_catalogue(timeout=300):
    """MCP tools and server status exactly as a real session loads them.

    Starts ONE headless `claude -p` session from $HOME (so a home-level
    .mcp.json is picked up the way an interactive session sees it) with every
    built-in tool disabled, and reads the stream-json init event. Project
    .mcp.json servers only load without a trust prompt in bypass mode; with no
    tools available the session can do nothing but answer. Runs on whatever
    account `claude` is logged into. Returns an error dict if claude is missing.
    """
    cmd = ["claude", "-p", "--model", "haiku", "--dangerously-skip-permissions",
           "--tools", "", "--no-session-persistence",
           "--output-format", "stream-json", "--verbose", "reply OK"]
    try:
        r = subprocess.run(cmd, cwd=HOME, stdin=subprocess.DEVNULL, capture_output=True,
                           text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"error": f"{type(e).__name__}: {e}"}
    for line in r.stdout.splitlines():
        try:
            ev = json.loads(line)
        except json.JSONDecodeError:
            continue
        if ev.get("type") == "system" and ev.get("subtype") == "init":
            tools = [t for t in ev.get("tools", []) if t.startswith("mcp__")]
            return {"tools": tools, "servers": ev.get("mcp_servers", [])}
    return {"error": f"no init event (exit {r.returncode}): {r.stderr.strip()[:200]}"}


def mcp_calls(window_days):
    """{server_prefix: tool_use count} from session transcripts in the window."""
    pat = re.compile(r'"name":"mcp__([A-Za-z0-9_-]+?)__')
    cutoff = time.time() - window_days * 86400
    calls = Counter()
    for p in Path(CLAUDE, "projects").rglob("*.jsonl"):
        try:
            if p.stat().st_mtime < cutoff:
                continue
            calls.update(pat.findall(p.read_text(errors="ignore")))
        except OSError:
            continue
    return calls


def read_usage(usage_log, window_days):
    used, events = {}, 0
    cutoff = time.time() - window_days * 86400
    with open(usage_log) as f:
        for line in f:
            try:
                d = json.loads(line)
                if d.get("ts", 0) >= cutoff:
                    slug = d.get("slug", "")
                    used[slug] = used.get(slug, 0) + 1
                    events += 1
            except (json.JSONDecodeError, TypeError, AttributeError):
                continue
    return used, events


def state_dir():
    """Same rule as hooks/state_dir.py."""
    return os.path.expanduser(os.environ.get("CONTEXT_GUARD_STATE_DIR", "").strip()
                              or f"{CLAUDE}/context-guard/state")


def guard_cost(window_days):
    """What the guard itself cost, from its own log. No model call.

    A message is paid for once when it arrives and again with every later call
    until the next compaction. The log holds the main thread's tool-call number
    of each message, which stands in for model calls: parallel tool calls share
    one, and a reply without a tool call is not seen."""
    cutoff = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(time.time() - window_days * 86400))
    base = state_dir()
    r = Counter()
    open_msgs = {}   # session -> [(chars, call)] since its last compaction
    ask_ctx = {}     # session -> context size when the guard last spoke
    pat = re.compile(r"^\[([^\]]+)\] \[([A-Za-z0-9_-]*)\] tier=\d+ trigger=(\S+) chars=(\d{1,12}) call=(\d{1,12})(.*)$")
    for name in ("warnings.log.1", "warnings.log"):
        try:
            with open(os.path.join(base, name), errors="replace") as f:
                rows = f.readlines()
        except OSError:
            continue
        for row in rows:
            m = pat.match(row.rstrip("\n"))
            if not m:
                r["old"] += row.startswith("[") and row[1:20] >= cutoff
                continue
            ts, sid, trigger, chars, call, rest = m.groups()
            if ts < cutoff:
                continue
            chars, call = int(chars), int(call)
            if trigger == "compaction":
                for c, at in open_msgs.pop(sid, []):
                    r["reread"] += c * max(0, call - at)
                r["compactions"] += 1
                if "saved=yes" in rest:
                    r["saves"] += 1
                    r["save_ctx"] += ask_ctx.get(sid, 0)
                    n = re.search(r"state_chars=(\d{1,12})", rest)
                    r["save_chars"] += int(n.group(1)) if n else 0
                ask_ctx.pop(sid, None)
            else:
                r["messages"] += 1
                r["chars"] += chars
                open_msgs.setdefault(sid, []).append((chars, call))
                n = re.search(r"\bctx=(\d{1,12})\b", rest)
                if n:
                    ask_ctx[sid] = int(n.group(1))
    for sid, msgs in open_msgs.items():
        try:
            now = os.path.getsize(os.path.join(base, "sessions", sid, "calls"))
        except OSError:
            continue
        for c, at in msgs:
            r["reread"] += c * max(0, now - at)
    return r


def guard_cost_lines(window_days):
    r = guard_cost(window_days)
    tok = lambda chars: f"~{int(chars / CHARS_PER_TOKEN):,}"
    lines = [f"## What context-guard itself cost ({window_days} days)", "",
             f"- Messages: {r['messages']} ({tok(r['chars'])} tokens once, "
             f"re-read about {tok(r['reread'])} tokens until the next compaction; a session that "
             f"ended without one counts only while its directory exists)",
             f"- State saves: {r['saves']} in {r['compactions']} compactions "
             f"({tok(r['save_chars'])} tokens written; a save sent on its own instead of with "
             f"other tool calls also re-reads the context, at most ~{r['save_ctx']:,} tokens in all)"]
    if r["old"]:
        lines.append(f"- {r['old']} log lines from versions before 3.10 carry no size and are not counted")
    return lines + [""]


def tilde(p):
    return p.replace(HOME, "~", 1) if p.startswith(HOME) else p


def main(argv):
    cfg = load_config(argv)
    window = cfg["window_days"]
    today = date.today().isoformat()
    lines = [f"# Context Audit — {today}", "",
             f"Config: {tilde(cfg['_source'])} · Claude config dir: {tilde(CLAUDE)}", ""]

    # 1. CLAUDE.md weight
    cm_path = f"{CLAUDE}/CLAUDE.md"
    cm = os.path.getsize(cm_path) if os.path.exists(cm_path) else 0
    lines += ["## Always-loaded weight", "",
              f"- CLAUDE.md: {cm:,} bytes (~{cm // 4:,} tokens)"]

    # 2. hooks per event, managed + user
    hook_total = 0
    for source, hooks in hook_counts().items():
        if "<unreadable>" in hooks:
            lines.append(f"- Hooks ({source}): unreadable ({hooks['<unreadable>']})")
            continue
        n = sum(hooks.values())
        hook_total += n
        lines.append(f"- Hooks ({source}): {n} across {len(hooks)} events "
                     f"({', '.join(f'{e}:{c}' for e, c in sorted(hooks.items()))})")
    lines.append(f"- Hooks total: {hook_total} (cost is latency per event, not context)")

    # 3. skill + agent frontmatter weight (personal + local plugins only;
    #    marketplace plugins are not the user's to trim)
    skill_paths = glob.glob(f"{CLAUDE}/skills/*/SKILL.md")
    agent_paths = glob.glob(f"{CLAUDE}/agents/*.md") + local_agent_globs(cfg["local_plugins_dir"])
    skill_fm = sum(frontmatter_len(p) for p in skill_paths)
    agent_fm = sum(frontmatter_len(p) for p in agent_paths)
    skill_ld = sum(loaded_len(p) for p in skill_paths)
    agent_ld = sum(loaded_len(p) for p in agent_paths)
    lines += [f"- Personal skill frontmatter: {skill_ld:,} chars (~{skill_ld // 4:,} tokens) "
              f"actually loaded  [full frontmatter {skill_fm:,}; the difference never "
              f"reaches the session]",
              f"- Personal+local-plugin agent frontmatter: {agent_ld:,} chars "
              f"(~{agent_ld // 4:,} tokens) actually loaded  [full frontmatter {agent_fm:,}]", ""]

    # Trim candidates, ranked by what the session ACTUALLY loads. 500 chars of
    # description is already a long paragraph in the always-on listing.
    offenders = sorted(((loaded_len(p), tilde(p)) for p in skill_paths + agent_paths
                        if loaded_len(p) > 500), reverse=True)
    if offenders:
        lines += ["### Descriptions over 500 chars of ACTUALLY-LOADED context "
                  "(trim candidates)", ""]
        lines += [f"- {n:,} chars — {p}" for n, p in offenders[:15]]
        lines.append("")

    # 3b. MCP tool catalogue — every loaded tool's name is listed in every
    #     session; on a heavily-configured machine it can be the largest block.
    mcp_tok = None
    heavy_limit = cfg["mcp_heavy_tools"]
    lines += ["## MCP tool catalogue (as a real session loads it)", ""]
    cat = probe_mcp_catalogue() if cfg["mcp_probe"] else None
    if cat is None:
        lines += ["- Not measured (probe off; enable with --probe or \"mcp_probe\": true).", ""]
    elif "error" in cat:
        lines += [f"- Probe failed: {cat['error']}", ""]
    else:
        by_server = {}
        for t in cat["tools"]:
            by_server.setdefault(t.split("__")[1], []).append(t)
        calls = mcp_calls(window)
        mcp_tok = int(sum(len(t) for t in cat["tools"]) / CHARS_PER_TOKEN)
        lines += [f"- {len(cat['tools'])} tools from {len(by_server)} servers, "
                  f"~{mcp_tok:,} tokens of names", "",
                  f"| Server | Tools | ~Tokens | Calls ({window}d) |",
                  "|---|---:|---:|---:|"]
        rows = sorted(by_server.items(), key=lambda kv: -sum(len(t) for t in kv[1]))
        for server, ts in rows:
            tok = int(sum(len(t) for t in ts) / CHARS_PER_TOKEN)
            lines.append(f"| {server} | {len(ts)} | {tok:,} | {calls.get(server, 0):,} |")
        heavy = [s for s, ts in rows if len(ts) > heavy_limit]
        idle = [s for s, ts in rows if calls.get(s, 0) == 0]
        broken = [f"{s.get('name')} ({s.get('status')})" for s in cat["servers"]
                  if s.get("status") not in ("connected",)]
        lines.append("")
        if heavy:
            lines.append(f"- Over {heavy_limit} tools (trim candidates — deny unused "
                         f"tools or disabledMcpjsonServers): {', '.join(heavy)}")
        if idle:
            lines.append(f"- Loaded but zero calls in {window}d: {', '.join(idle)}")
        if broken:
            lines.append(f"- Not connected: {', '.join(broken)}")
        try:
            with open(HOOK_SOURCES["user"]) as f:
                dormant = json.load(f).get("disabledMcpjsonServers") or []
        except Exception:
            dormant = []
        if dormant:
            lines.append(f"- Dormant by choice (settings.json disabledMcpjsonServers; "
                         f"remove to re-enable): {', '.join(dormant)}")
        lines.append("")

    # 3c. the guard's own cost
    lines += guard_cost_lines(window)

    # 4. dead-weight diff: installed vs used (only with a usage log configured)
    active = {os.path.basename(os.path.dirname(p)) for p in skill_paths}
    unused = []
    usage_log = cfg["usage_log"]
    if not usage_log:
        lines += ["## Dead-weight check", "",
                  f"- Skipped: no \"usage_log\" configured. Active personal skills: {len(active)}.", ""]
    elif not os.path.exists(usage_log):
        lines += ["## Dead-weight check", "",
                  f"- Skipped: usage log not found at {tilde(usage_log)}.", ""]
    else:
        used, events = read_usage(usage_log, window)
        used_local = {k.split(":")[-1] for k in used}
        unused = sorted(active - used_local - cfg["keep_always"])
        lines += [f"## Dead-weight check ({window}-day window, {events} invocations)", "",
                  f"- Active personal skills: {len(active)}",
                  f"- Used (any source): {len(used)} distinct",
                  f"- Zero-use personal skills (excl. keep-list of {len(cfg['keep_always'])}): {len(unused)}"]
        if unused:
            lines += ["", "Archive candidates (verify cross-references before moving anything):", ""]
            lines += [f"- {u}" for u in unused]
        lines += ["", "Top usage:", ""]
        for k, v in sorted(used.items(), key=lambda kv: -kv[1])[:10]:
            lines.append(f"- {v:4d}  {k}")
        lines.append("")

    # 5. settings backup churn (prompt-cache invalidation smell)
    baks = len(glob.glob(f"{CLAUDE}/settings.json.bak*"))
    lines += ["## Config churn", "",
              f"- settings.json backup files: {baks} (config churn invalidates prompt cache)", ""]

    report = "\n".join(lines) + "\n"
    if "--stdout" in argv:
        sys.stdout.write(report)
    else:
        os.makedirs(cfg["report_dir"], exist_ok=True)
        out = os.path.join(cfg["report_dir"], f"context-audit-{today}.md")
        with open(out, "w") as f:
            f.write(report)
        print(f"context-audit: report -> {out}")
    base = (cm + skill_ld + agent_ld) // 4
    mcp_part = f" | MCP names ~{mcp_tok:,} tok" if mcp_tok is not None else " | MCP unmeasured"
    print(f"  CLAUDE.md ~{cm // 4:,} tok | skill fm ~{skill_ld // 4:,} tok | "
          f"agent fm ~{agent_ld // 4:,} tok{mcp_part}  "
          f"(loaded; total ~{base + (mcp_tok or 0):,} tok) | hooks {hook_total}")
    dw = f"{len(unused)} zero-use in {window}d" if usage_log else "dead-weight check off"
    print(f"  {len(active)} active skills, {dw}, {len(offenders)} frontmatter offenders")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
