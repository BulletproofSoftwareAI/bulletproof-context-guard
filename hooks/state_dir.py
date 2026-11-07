"""Context Guard — state directory resolution (Python side).

Mirrors hooks/state_dir.sh; keep the two in sync. Resolution order:
  1. CONTEXT_GUARD_STATE_DIR                          explicit override
  2. ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/context-guard/state

CLAUDE_PLUGIN_DATA is not used: the statusline that writes per-session state
runs outside plugin context and never receives it (see state_dir.sh).
"""
from __future__ import annotations

import os
from pathlib import Path


def resolve_state_dir() -> Path:
    override = os.environ.get("CONTEXT_GUARD_STATE_DIR", "").strip()
    if override:
        return Path(override).expanduser()
    config_dir = os.environ.get("CLAUDE_CONFIG_DIR", "").strip()
    base = Path(config_dir).expanduser() if config_dir else Path.home() / ".claude"
    return base / "context-guard" / "state"
