#!/usr/bin/env python3
"""Context Budget MCP Server — exposes context window usage with 5-compartment breakdown.

Compartments (estimated from available telemetry):
  1. system_prompt    — System instructions, CLAUDE.md, plugin injections
  2. conversation     — User messages + assistant responses (historical turns)
  3. tool_results     — Output from tool calls (Read, Bash, Grep, etc.)
  4. file_contents    — Files read into context (Read tool payloads)
  5. working_memory   — Current turn working set (recent tool calls + response in progress)

Since Claude Code only provides aggregate token counts, compartments are estimated
by parsing the session transcript JSONL and categorizing each message type.

The same transcript pass also yields prompt-cache behaviour (see analyze_cache):
hit ratio, mid-session re-primes, and the share of effective input cost owed to
cache writes rather than replayed history.

Integrates with the existing 4-tier escalation thresholds and publishes telemetry
events for downstream consumers (for example an orchestrator).
"""

import json
import os
import re
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

# MCP protocol over stdio.
#
# FRAMING: this server originally spoke ONLY LSP-style `Content-Length:` framing.
# Current MCP stdio transport uses newline-delimited JSON (one object per line),
# so every inbound message fell through the header check and was discarded
# silently — no output, no error, exit 0. That is the real reason the server
# "did not respond to the initialize handshake", not a plugin-runtime dependency.
# We now auto-detect the client's framing from its first message and reply in
# kind, so both transports work.
_FRAMING = "ndjson"  # negotiated on the first inbound message


def _send(msg):
    out = json.dumps(msg)
    if _FRAMING == "lsp":
        sys.stdout.write(f"Content-Length: {len(out)}\r\n\r\n{out}")
    else:
        sys.stdout.write(out + "\n")
    sys.stdout.flush()


def send_response(id_, result):
    _send({"jsonrpc": "2.0", "id": id_, "result": result})


def send_error(id_, code, message):
    _send({"jsonrpc": "2.0", "id": id_, "error": {"code": code, "message": message}})


# ---------------------------------------------------------------------------
# Untrusted identifiers
# ---------------------------------------------------------------------------
_SAFE_SEGMENT = re.compile(r"\A[A-Za-z0-9._-]{1,255}\Z")


def safe_child(base: Path, identifier, suffix: str = "") -> Path:
    """Resolve base/<identifier><suffix>, or raise ValueError.

    session_id reaches this server as a tool argument, so it is untrusted.
    Joining it directly let "../.." escape the sessions directory, and let an
    absolute path replace the base entirely (pathlib discards the left operand
    when the right is absolute) — allowing an arbitrary JSON file to be read
    back to the caller, and an arbitrary path to be written by the telemetry
    writer. Requires a single plain path segment and confirms the resolved
    path stays inside base (which also blocks symlinks pointing outward).
    """
    if not isinstance(identifier, str) or not _SAFE_SEGMENT.match(identifier):
        raise ValueError(f"unsafe identifier: {identifier!r}")
    if identifier in (".", "..") or identifier.startswith("."):
        raise ValueError(f"unsafe identifier: {identifier!r}")
    candidate = base / f"{identifier}{suffix}"
    resolved_base = base.resolve()
    resolved = candidate.resolve()
    if resolved != resolved_base and resolved_base not in resolved.parents:
        raise ValueError(f"identifier escapes {base}: {identifier!r}")
    return resolved


# Paths
PLUGIN_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(PLUGIN_ROOT / "hooks"))
from state_dir import resolve_state_dir  # noqa: E402  (needs the path above)

# v3.8: state lives outside the plugin directory so plugin updates keep it.
STATE_DIR = resolve_state_dir()
SESSIONS_DIR = STATE_DIR / "sessions"
CONFIG_PATH = PLUGIN_ROOT / "plugin.json"
MANIFEST_PATH = PLUGIN_ROOT / ".claude-plugin" / "plugin.json"


def plugin_version():
    """Single version source: the loader manifest .claude-plugin/plugin.json."""
    try:
        with open(MANIFEST_PATH) as f:
            return str(json.load(f).get("version", "0.0.0"))
    except (OSError, ValueError):
        return "0.0.0"


# Load thresholds from plugin.json
def load_config():
    try:
        with open(CONFIG_PATH) as f:
            cfg = json.load(f)
        thresholds = cfg.get("configuration", {}).get("thresholds", {})
        return {
            "level_1_distance": thresholds.get("level_1_distance", 30),
            "level_2_distance": thresholds.get("level_2_distance", 15),
            "level_3_distance": thresholds.get("level_3_distance", 7),
            "level_4_distance": thresholds.get("level_4_distance", 3),
        }
    except Exception:
        return {"level_1_distance": 30, "level_2_distance": 15, "level_3_distance": 7, "level_4_distance": 3}


_DYNAMIC_THRESHOLD_DEFAULTS = {"log_entries": 10, "fallback": "auto", "max_sample_remaining": 30}


def load_dynamic_threshold_config():
    """Read configuration.dynamic_threshold the way statusline.sh does.

    Kept separate from load_config() so the `thresholds` block in the tool
    output keeps its documented shape. A missing, non-integer or non-positive
    value falls back to its default.
    """
    out = dict(_DYNAMIC_THRESHOLD_DEFAULTS)
    try:
        with open(CONFIG_PATH) as f:
            dt = json.load(f).get("configuration", {}).get("dynamic_threshold", {})
    except Exception:
        return out
    if not isinstance(dt, dict):
        return out
    for key in out:
        val = dt.get(key)
        if isinstance(val, int) and not isinstance(val, bool) and val > 0:
            out[key] = val
    return out


def _tokens_used(cw):
    """Tokens in the current window, with ONE fallback rule for every caller.

    The summary used to report 0 when used_percentage was missing while the
    compartments fell back to input+output tokens, so the two disagreed.
    """
    window_size = cw.get("context_window_size", 200000)
    used_pct = cw.get("used_percentage", 0) or 0
    if used_pct > 0:
        return int(window_size * used_pct / 100)
    return (cw.get("total_input_tokens", 0) or 0) + (cw.get("total_output_tokens", 0) or 0)


def get_latest_session():
    """Find the most recently updated session directory."""
    if not SESSIONS_DIR.exists():
        return None
    sessions = []
    for d in SESSIONS_DIR.iterdir():
        raw = d / "raw"
        if raw.exists():
            sessions.append((raw.stat().st_mtime, d))
    if not sessions:
        return None
    sessions.sort(key=lambda x: x[0], reverse=True)
    return sessions[0][1]


def read_session_data(session_dir):
    """Read statusline data for a session, rebased onto the EFFECTIVE window.

    The raw payload reports the MODEL window (e.g. 1M) while auto-compaction
    fires against `autoCompactWindow` (e.g. 500K). statusline.sh publishes the
    rebased figures to an `effective` file; every other component reads them, so
    this tool must too or it reports a different reality than the status line and
    the warnings (28% used against 1M is 56% against 500K).

    Guarded by the same token fingerprint pre_compact.sh uses: an `effective`
    file left over from an earlier turn must not override the current reading.
    """
    raw_path = session_dir / "raw"
    if not raw_path.exists():
        return None
    try:
        with open(raw_path) as f:
            data = json.load(f)
    except Exception:
        return None

    eff_path = session_dir / "effective"
    if eff_path.exists():
        try:
            with open(eff_path) as f:
                eff = json.load(f)
            cw = data.get("context_window", {})
            raw_tokens = cw.get("total_input_tokens", 0) + cw.get("total_output_tokens", 0)
            if eff.get("tokens") == raw_tokens:
                eff_window = eff.get("effective_window")
                if isinstance(eff_window, int) and eff_window > 0:
                    cw["context_window_size"] = eff_window
                    cw["used_percentage"] = eff.get("used_percentage", cw.get("used_percentage"))
                    cw["remaining_percentage"] = eff.get("remaining_percentage", cw.get("remaining_percentage"))
                    data["context_window"] = cw
        except Exception:
            pass  # stale or malformed effective file — fall back to raw
    return data


def estimate_compartments(session_data):
    """Estimate 5-compartment breakdown from session telemetry.

    Since Claude Code doesn't expose per-category breakdowns, we estimate:
    - system_prompt: ~15-25% of input tokens (system instructions, CLAUDE.md, plugin hooks)
    - conversation: ~20-30% of input tokens (user messages + cached assistant turns)
    - tool_results: ~25-35% of input tokens (tool output)
    - file_contents: ~15-20% of input tokens (Read tool results, counted separately from tool_results)
    - working_memory: remaining input tokens (current turn context)

    These are heuristic estimates refined by reading the session transcript when available.
    With a transcript, the four measured categories are scaled to sum to
    tokens_used, so working_memory holds only integer-rounding residue there.
    """
    cw = session_data.get("context_window", {})
    window_size = cw.get("context_window_size", 200000)
    remaining_pct = cw.get("remaining_percentage", 100)

    current_usage = cw.get("current_usage", {})
    cache_creation = current_usage.get("cache_creation_input_tokens", 0)
    cache_read = current_usage.get("cache_read_input_tokens", 0)
    current_input = current_usage.get("input_tokens", 0)
    current_output = current_usage.get("output_tokens", 0)

    # Total tokens in the current context window (same rule as the summary block)
    tokens_used = _tokens_used(cw)

    # Try to read transcript for more accurate breakdown
    transcript_path = session_data.get("transcript_path", "")
    transcript_breakdown = _analyze_transcript(transcript_path) if transcript_path else None

    if transcript_breakdown:
        # The transcript accumulates every message ever sent, while tokens_used
        # is the CURRENT window (post-compaction, post-cache). Its raw totals are
        # therefore not comparable to tokens_used — taking them literally made
        # the compartments overflow the window and pinned working_memory at 0.
        # Use the transcript for PROPORTIONS and scale them onto the real window,
        # so the compartments always sum to something meaningful.
        raw = (
            transcript_breakdown["system"]
            + transcript_breakdown["conversation"]
            + transcript_breakdown["tool_results"]
            + transcript_breakdown["file_contents"]
        )
        if raw > 0:
            scale = tokens_used / raw
            system_tokens = int(transcript_breakdown["system"] * scale)
            conversation_tokens = int(transcript_breakdown["conversation"] * scale)
            tool_result_tokens = int(transcript_breakdown["tool_results"] * scale)
            file_content_tokens = int(transcript_breakdown["file_contents"] * scale)
        else:
            system_tokens = conversation_tokens = tool_result_tokens = file_content_tokens = 0
        working_tokens = max(0, tokens_used - system_tokens - conversation_tokens - tool_result_tokens - file_content_tokens)
    else:
        # Heuristic estimation based on typical Claude Code sessions
        system_tokens = int(tokens_used * 0.20)       # System prompt + CLAUDE.md + hooks
        conversation_tokens = int(tokens_used * 0.25)  # User + assistant history
        tool_result_tokens = int(tokens_used * 0.30)   # Tool outputs
        file_content_tokens = int(tokens_used * 0.15)  # File reads (counted separately from tool_results)
        working_tokens = max(0, tokens_used - system_tokens - conversation_tokens - tool_result_tokens - file_content_tokens)

    return {
        "system_prompt": {
            "tokens": system_tokens,
            "percentage": round(system_tokens / window_size * 100, 2) if window_size > 0 else 0,
            "description": "System instructions, CLAUDE.md, plugin hook injections",
        },
        "conversation_history": {
            "tokens": conversation_tokens,
            "percentage": round(conversation_tokens / window_size * 100, 2) if window_size > 0 else 0,
            "description": "User messages and assistant responses from previous turns",
        },
        "tool_results": {
            "tokens": tool_result_tokens,
            "percentage": round(tool_result_tokens / window_size * 100, 2) if window_size > 0 else 0,
            "description": "Output from Bash, Grep, Read, and other tool calls",
        },
        "file_contents": {
            "tokens": file_content_tokens,
            "percentage": round(file_content_tokens / window_size * 100, 2) if window_size > 0 else 0,
            "description": "File content returned by Read/NotebookRead, counted separately from tool_results",
        },
        "working_memory": {
            "tokens": working_tokens,
            "percentage": round(working_tokens / window_size * 100, 2) if window_size > 0 else 0,
            "description": "Current turn working set and response generation",
        },
    }


# Tools whose results ARE file content rather than command output.
_FILE_READING_TOOLS = {"Read", "NotebookRead"}

# Attachment subtypes that genuinely enter the model's context. Everything else
# — chiefly `hook_success` — is an execution record for the transcript only.
# Typical ranking by cost, largest first: deferred_tools_delta (MCP tool
# schemas), skill_listing, agent_listing_delta, hook_system_message,
# total_tokens_reminder, hook_additional_context.
_CONTEXT_BEARING_ATTACHMENTS = {
    "hook_additional_context",
    "hook_system_message",
    "hook_blocking_error",
    "total_tokens_reminder",
    "deferred_tools_delta",
    "skill_listing",
    "agent_listing_delta",
    "mcp_instructions_delta",
    "edited_text_file",
    "command_permissions",
    "date_change",
}

# Approximate tokens from characters.
#
# This constant does NOT affect the reported figures. estimate_compartments uses
# the transcript only for PROPORTIONS and scales them onto the real tokens_used,
# so the divisor cancels: changing it from 4 to 7 to 13 moves each compartment
# by only a couple of tokens in a six-figure session — integer-division
# rounding. It survives only to keep the intermediate numbers in a
# token-ish range for debugging.
#
# The invariant that makes this true is pinned by test_mcp_server.sh Test 8
# (compartments sum to tokens_used). If normalisation is ever removed, that test
# fails and this note stops being true.
CHARS_PER_TOKEN = 4


def _block_chars(block):
    """Serialized size of one content block, counting only its payload."""
    if not isinstance(block, dict):
        return len(str(block))
    btype = block.get("type")
    if btype == "text":
        return len(str(block.get("text", "")))
    if btype == "thinking":
        return len(str(block.get("thinking", "")))
    if btype == "tool_use":
        return len(json.dumps(block.get("input", {}), default=str))
    if btype == "tool_result":
        return len(json.dumps(block.get("content", ""), default=str))
    return len(json.dumps(block, default=str))


def _analyze_transcript(transcript_path):
    """Parse a session transcript JSONL into compartment token estimates.

    The previous implementation assumed a schema this transcript format does not
    use, so three of four compartments were always zero. In a real transcript the
    top-level `type` values are, most frequent first:
        attachment, assistant, user, system, plus metadata rows
    There is NO "human" type, and NO top-level "tool_use"/"tool_result"/
    "tool_name" — tool traffic lives in `.message.content[]` blocks, and a
    tool_result identifies its tool only indirectly via `tool_use_id`.

    Consequences of the old assumptions:
      - `msg_type in ("human","assistant")` missed every user message
      - `msg_type == "tool_result"` / `"tool_use"` never matched, so
        tool_results and file_contents were pinned at 0 while working_memory
        absorbed the entire remainder
      - the Read-vs-other split keyed on a field that does not exist

    `attachment` rows are often the LARGEST category by serialized bytes (well
    over a third of a long transcript, mostly hook_success). They are hook and system
    injections, so they belong to the system_prompt compartment — which is
    exactly what a context guard should be surfacing.
    """
    try:
        path = Path(transcript_path)
        if not path.exists():
            return None

        system_chars = 0
        conversation_chars = 0
        tool_result_chars = 0
        file_content_chars = 0
        # tool_use_id -> tool name, so a tool_result can be attributed. tool_use
        # always precedes its result, so a single forward pass suffices.
        tool_names = {}

        with open(path, errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    entry = json.loads(line)
                except json.JSONDecodeError:
                    continue

                etype = entry.get("type", "")

                if etype == "system":
                    system_chars += len(json.dumps(entry.get("content", ""), default=str))
                    continue

                if etype == "attachment":
                    # NOT every attachment reaches the model. In long sessions
                    # most attachment bytes (often three quarters) are
                    # `hook_success` rows — command echo, stderr,
                    # durationMs, exitCode, toolUseID. They record THAT a hook
                    # ran; they are not injected. Claude Code emits a separate
                    # `hook_additional_context` subtype for genuine injections,
                    # which is the proof they travel different paths.
                    # Counting bookkeeping as context inflated system_prompt by
                    # a large share of a long session and produced the false
                    # headline that hooks were the largest consumer of the window.
                    sub = (entry.get("attachment") or {}).get("type", "")
                    if sub in _CONTEXT_BEARING_ATTACHMENTS:
                        system_chars += len(json.dumps(entry["attachment"], default=str))
                    continue

                if etype not in ("user", "assistant"):
                    continue  # metadata rows (mode, ai-title, file-history, …)

                content = (entry.get("message") or {}).get("content")
                if isinstance(content, str):
                    conversation_chars += len(content)
                    continue
                if not isinstance(content, list):
                    continue

                for block in content:
                    btype = block.get("type") if isinstance(block, dict) else None
                    chars = _block_chars(block)
                    if btype == "tool_use":
                        tool_names[block.get("id")] = block.get("name", "")
                        tool_result_chars += chars
                    elif btype == "tool_result":
                        name = tool_names.get(block.get("tool_use_id"), "")
                        if name in _FILE_READING_TOOLS:
                            file_content_chars += chars
                        else:
                            tool_result_chars += chars
                    else:
                        conversation_chars += chars

        return {
            "system": system_chars // CHARS_PER_TOKEN,
            "conversation": conversation_chars // CHARS_PER_TOKEN,
            "tool_results": tool_result_chars // CHARS_PER_TOKEN,
            "file_contents": file_content_chars // CHARS_PER_TOKEN,
        }
    except Exception:
        return None


# A turn is treated as a cache PRIME when it writes more than it reads and the
# write clears this floor. Incremental caching writes a small delta every turn
# (hundreds to a few thousand tokens on a warm session), so without a floor
# every ordinary turn would register as a break.
CACHE_PRIME_FLOOR_TOKENS = 10000

# Anthropic bills a cache write at a multiple of the base input rate that depends
# on the TTL tier, and a cache read at a fraction of it. The server cannot see
# which TTL the session negotiated, so cost SHARE is reported as a bounded range
# rather than a single fabricated number.
CACHE_WRITE_MULTIPLIER_5M = 1.25
CACHE_WRITE_MULTIPLIER_1H = 2.0
CACHE_READ_MULTIPLIER = 0.1


def analyze_cache(transcript_path):
    """Measure prompt-cache behaviour from the per-turn `usage` blocks.

    These fields were read into locals here and discarded, so the single largest
    component of a long session's input bill — history replayed as cache reads —
    was invisible to the guard. In a long session, cache reads typically outweigh
    fresh input by several orders of magnitude (hit ratios around 99%).

    The useful signal is NOT the hit ratio, which sits near 1.0 in any healthy
    session. It is (a) the count of mid-session re-primes, each of which recharges
    the whole resident window at write rates, and (b) how small the cache-creation
    share of effective cost is, which tells the operator whether hunting cache
    breaks is worth doing at all compared with shrinking the window.

    Returns None when the transcript is unavailable or carries no usage blocks.
    """
    try:
        path = Path(transcript_path)
        if not path.exists():
            return None

        fresh = creation = read = 0
        turns = 0
        primes = []  # token counts of turns that re-primed the cache

        with open(path, errors="replace") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    entry = json.loads(line)
                except json.JSONDecodeError:
                    continue

                usage = (entry.get("message") or {}).get("usage")
                if not isinstance(usage, dict):
                    continue

                t_fresh = usage.get("input_tokens") or 0
                t_creation = usage.get("cache_creation_input_tokens") or 0
                t_read = usage.get("cache_read_input_tokens") or 0

                turns += 1
                fresh += t_fresh
                creation += t_creation
                read += t_read

                if t_creation > t_read and t_creation >= CACHE_PRIME_FLOOR_TOKENS:
                    primes.append(t_creation)

        if turns == 0:
            return None

        total_input = fresh + creation + read
        hit_ratio = round(read / total_input, 4) if total_input > 0 else 0.0

        # The first prime is the unavoidable cost of starting a session. Every
        # one after it is a break — a model switch, an MCP toggle, a CC upgrade.
        breaks = primes[1:]

        def _share(write_multiplier):
            units = fresh + creation * write_multiplier + read * CACHE_READ_MULTIPLIER
            return round(creation * write_multiplier / units * 100, 1) if units > 0 else 0.0

        return {
            "turns_measured": turns,
            "fresh_input_tokens": fresh,
            "cache_creation_tokens": creation,
            "cache_read_tokens": read,
            "hit_ratio": hit_ratio,
            "mid_session_breaks": len(breaks),
            "break_tokens": sum(breaks),
            "creation_cost_share_pct": {
                "ttl_5m": _share(CACHE_WRITE_MULTIPLIER_5M),
                "ttl_1h": _share(CACHE_WRITE_MULTIPLIER_1H),
            },
            "description": (
                "cache_read is history replayed each turn and scales with "
                "window_size x turns; cache_creation is re-primes. When "
                "creation_cost_share_pct is small, shrink the window rather than "
                "chase cache breaks."
            ),
        }
    except Exception:
        return None


def window_label(size):
    """Same form as the status line writes into compaction.log."""
    if size >= 1000000:
        return f"{size // 1000000}M"
    return f"{size // 1000}K" if size >= 1000 else str(size)


def sample_window(line):
    found = re.search(r" window=(\d+[KM]?)", line)
    return found.group(1) if found else None


def determine_escalation_tier(remaining_pct, config, window_size=None):
    """Map remaining percentage to escalation tier.

    The compaction threshold follows the same rules as statusline.sh §2a:
    average the last `log_entries` samples of the main thread and this window
    size from compaction.log, keep only
    0 < remaining <= `max_sample_remaining` (manual /compact samples would
    otherwise inflate it), fall back to `fallback`, and clamp the result to
    `max_sample_remaining`. This used to hard-code fallback=16 and a last-10
    window and accept any 0<v<100 sample, so a poisoned log could put this tool
    at L4 while the status line stayed at L1.

    The tier is the instantaneous distance tier. Unlike the status line it does
    not apply the velocity bump or de-escalation hysteresis, so it can sit one
    tier away from the tier the warnings enforce.
    """
    dt = load_dynamic_threshold_config()
    max_sample = dt["max_sample_remaining"]
    label = window_label(window_size) if window_size else None
    compact_threshold = dt["fallback"]
    if compact_threshold == "auto":  # about 33k tokens below the window, as statusline.sh
        compact_threshold = 16
        if window_size:
            compact_threshold = min(50, (3300000 + window_size // 2) // window_size)
            max_sample = max(max_sample, compact_threshold + 2)
    compaction_log = STATE_DIR / "compaction.log"
    if compaction_log.exists():
        try:
            lines = [ln for ln in compaction_log.read_text(errors="replace").split("\n")
                     if " thread=main" in ln and sample_window(ln) in (None, label or sample_window(ln))]
            lines = lines[-dt["log_entries"]:]
        except OSError:
            lines = []
        values = []
        for line in lines:
            if "remaining=" not in line:
                continue
            try:
                val = int(line.split("remaining=")[1].split()[0])
            except (ValueError, IndexError):
                continue  # e.g. remaining=unknown: skip the sample, keep the rest
            if 0 < val <= max_sample:
                values.append(val)
        if values:
            compact_threshold = sum(values) // len(values)
    compact_threshold = min(compact_threshold, max_sample)

    distance = max(0, remaining_pct - compact_threshold)

    # v3.7 wording: every tier says keep working. Auto-compaction is the designed
    # handoff, and stop/wind-down instructions ended sessions before it fired.
    save = "write <state dir>/sessions/<id>/session-state.md"
    if distance <= config["level_4_distance"]:
        return {"tier": 4, "label": "CRITICAL", "distance_to_compaction": distance, "action": f"Auto-compaction is imminent and expected: save state now if not yet saved ({save}), then continue working - compaction is the handoff"}
    elif distance <= config["level_3_distance"]:
        return {"tier": 3, "label": "HIGH", "distance_to_compaction": distance, "action": f"Save state if not yet saved ({save}), then continue working - auto-compaction handles the handoff"}
    elif distance <= config["level_2_distance"]:
        return {"tier": 2, "label": "MEDIUM", "distance_to_compaction": distance, "action": f"Save state ({save}), summarize outputs, continue working"}
    elif distance <= config["level_1_distance"]:
        return {"tier": 1, "label": "LOW", "distance_to_compaction": distance, "action": "Optimize usage, delegate to subagents, use offset/limit"}
    else:
        return {"tier": 0, "label": "NORMAL", "distance_to_compaction": distance, "action": "Operating normally"}


def write_telemetry(session_id, budget_data):
    """Write a telemetry event to a shared file for downstream consumers."""
    telemetry_dir = STATE_DIR / "telemetry"
    telemetry_dir.mkdir(parents=True, exist_ok=True)

    event = {
        "type": "context_budget",
        "session_id": session_id,
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "data": {
            "used_percentage": budget_data["summary"]["used_percentage"],
            "remaining_percentage": budget_data["summary"]["remaining_percentage"],
            "escalation_tier": budget_data["escalation"]["tier"],
            "tokens_used": budget_data["summary"]["tokens_used"],
            "window_size": budget_data["summary"]["window_size"],
            "cache_hit_ratio": budget_data.get("cache", {}).get("hit_ratio"),
            "cache_mid_session_breaks": budget_data.get("cache", {}).get("mid_session_breaks"),
        },
    }

    # session_id originates from a tool argument or a session record, so it is
    # untrusted here: without this check a crafted id wrote JSON to an
    # arbitrary path.
    try:
        event_file = safe_child(telemetry_dir, session_id, ".json")
    except ValueError:
        return
    with open(event_file, "w") as f:
        json.dump(event, f, indent=2)


def handle_context_budget(params):
    """Main handler for the context_budget tool."""
    config = load_config()
    session_id = params.get("session_id")

    if session_id:
        # Untrusted tool argument: "../.." escaped SESSIONS_DIR and an
        # absolute path replaced it outright, so any readable JSON file could
        # be pulled back to the caller.
        try:
            session_dir = safe_child(SESSIONS_DIR, session_id)
        except ValueError:
            return {"error": "Invalid session_id"}
    else:
        session_dir = get_latest_session()

    if not session_dir:
        return {"error": "No active session found", "sessions_dir": str(SESSIONS_DIR)}

    session_data = read_session_data(session_dir)
    if not session_data:
        return {"error": f"Cannot read session data from {session_dir}"}

    cw = session_data.get("context_window", {})
    model = session_data.get("model", {})
    cost = session_data.get("cost", {})

    remaining_pct = cw.get("remaining_percentage", 100)
    used_pct = cw.get("used_percentage", 0)
    window_size = cw.get("context_window_size", 200000)
    tokens_used = _tokens_used(cw)

    compartments = estimate_compartments(session_data)
    escalation = determine_escalation_tier(remaining_pct, config, window_size if isinstance(window_size, int) and window_size > 0 else None)
    cache = analyze_cache(session_data.get("transcript_path", ""))

    result = {
        "session_id": session_data.get("session_id", "unknown"),
        "model": {
            "id": model.get("id", "unknown"),
            "display_name": model.get("display_name", "unknown"),
        },
        "summary": {
            "window_size": window_size,
            "tokens_used": tokens_used,
            "tokens_remaining": window_size - tokens_used,
            "used_percentage": used_pct,
            "remaining_percentage": remaining_pct,
        },
        "compartments": compartments,
        "cache": cache if cache else {"available": False, "reason": "no transcript usage blocks"},
        "escalation": escalation,
        "cost": {
            "total_cost_usd": cost.get("total_cost_usd", 0),
            "session_duration_ms": cost.get("total_duration_ms", 0),
        },
        "thresholds": config,
        "estimation_method": "transcript_analysis" if session_data.get("transcript_path") and Path(session_data["transcript_path"]).exists() else "heuristic",
        "timestamp": datetime.now(timezone.utc).isoformat(),
    }

    # Write telemetry for downstream consumers
    write_telemetry(result["session_id"], result)

    return result


def main():
    """MCP stdio server main loop. Accepts NDJSON or Content-Length framing."""
    global _FRAMING

    while True:
        line = sys.stdin.readline()
        if not line:
            break
        line = line.strip()
        if not line:
            continue

        if line.startswith("Content-Length:"):
            # LSP-style framing: header, blank line, then exactly N bytes.
            _FRAMING = "lsp"
            try:
                content_length = int(line.split(":", 1)[1].strip())
            except ValueError:
                continue
            sys.stdin.readline()  # consume the blank separator line
            body = sys.stdin.read(content_length)
        else:
            # Newline-delimited JSON: the line itself is the whole message.
            _FRAMING = "ndjson"
            body = line

        try:
            request = json.loads(body)
        except json.JSONDecodeError:
            continue

        method = request.get("method", "")
        id_ = request.get("id")

        if method == "initialize":
            send_response(id_, {
                "protocolVersion": "2024-11-05",
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": {"name": "context-guard-mcp", "version": plugin_version()},
            })
        elif method == "notifications/initialized":
            pass  # No response needed
        elif method == "tools/list":
            send_response(id_, {
                "tools": [{
                    "name": "context_budget",
                    "description": "Returns context window usage with 5-compartment breakdown (system_prompt, conversation_history, tool_results, file_contents, working_memory), prompt-cache behaviour (hit ratio, mid-session cache breaks, cache-creation cost share), escalation tier, and telemetry. Use to monitor context consumption and plan session strategy.",
                    "inputSchema": {
                        "type": "object",
                        "properties": {
                            "session_id": {
                                "type": "string",
                                "description": "Optional session ID. If omitted, uses the most recent active session.",
                            },
                        },
                    },
                }],
            })
        elif method == "tools/call":
            tool_name = request.get("params", {}).get("name", "")
            arguments = request.get("params", {}).get("arguments", {})
            if tool_name == "context_budget":
                try:
                    result = handle_context_budget(arguments)
                    send_response(id_, {
                        "content": [{
                            "type": "text",
                            "text": json.dumps(result, indent=2),
                        }],
                    })
                except Exception as e:
                    send_response(id_, {
                        "content": [{"type": "text", "text": json.dumps({"error": str(e)})}],
                        "isError": True,
                    })
            else:
                send_error(id_, -32601, f"Unknown tool: {tool_name}")
        elif method == "ping":
            send_response(id_, {})
        else:
            if id_ is not None:
                send_error(id_, -32601, f"Method not found: {method}")


if __name__ == "__main__":
    main()
