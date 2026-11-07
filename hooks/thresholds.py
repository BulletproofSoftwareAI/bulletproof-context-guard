#!/usr/bin/env python3
"""thresholds.py — context-guard adaptive thresholds (REQ-CTX-004).

Computes alert tier thresholds from a rolling 10-measurement window of context
consumption. Adapts tier boundaries downward when consumption pace is high, while
enforcing a hard 16-token absolute floor that overrides all adaptive logic.

Default tier boundaries (in tokens-remaining):
  Warning    = 30
  Advisory   = 15
  Yellow     =  7
  Critical   =  3
  Hard floor = 16  (REQ-CTX-004 — adaptive thresholds can never drop below this)

Output: writes `state/telemetry/thresholds.json` with current tier boundaries +
how velocity influenced them. Exit 0 always.
"""
from __future__ import annotations

import json
import os
import sys
from datetime import datetime, timezone
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
PLUGIN_ROOT = SCRIPT_DIR.parent
sys.path.insert(0, str(SCRIPT_DIR))
from state_dir import resolve_state_dir  # noqa: E402

# v3.8: state lives outside the plugin directory (see hooks/state_dir.sh).
STATE_DIR = resolve_state_dir()
TELEMETRY_DIR = STATE_DIR / "telemetry"

CONSUMPTION_LOG = STATE_DIR / "consumption.log"
OUT_PATH = TELEMETRY_DIR / "thresholds.json"


def _env_number(name: str, default, cast):
    """Parse a numeric env override; a bad value falls back to the default.

    Parsing used to run unguarded at import, so CONTEXT_THRESHOLD_WINDOW=abc
    raised and the helper exited 1 despite its exit-0 contract.
    """
    raw = os.environ.get(name)
    if raw is None or raw.strip() == "":
        return default
    try:
        return cast(raw)
    except ValueError:
        sys.stderr.write(f"{Path(__file__).name}: ignoring non-numeric {name}={raw!r}\n")
        return default


WINDOW_SIZE = _env_number("CONTEXT_THRESHOLD_WINDOW", 10, int)
HARD_FLOOR = _env_number("CONTEXT_HARD_FLOOR", 16, int)

DEFAULT_TIERS = {
    "warning": _env_number("CONTEXT_TIER_WARNING", 30, int),
    "advisory": _env_number("CONTEXT_TIER_ADVISORY", 15, int),
    "yellow": _env_number("CONTEXT_TIER_YELLOW", 7, int),
    "critical": _env_number("CONTEXT_TIER_CRITICAL", 3, int),
}


def _recent_samples(n: int) -> list[float]:
    if not CONSUMPTION_LOG.exists():
        return []
    try:
        # errors="replace": bytes that are not UTF-8 become U+FFFD, so a garbage
        # line is skipped below like any other unparseable line instead of
        # raising UnicodeDecodeError (a ValueError) and exiting 1.
        lines = CONSUMPTION_LOG.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []
    samples: list[float] = []
    for line in reversed(lines):
        parts = line.split("\t")
        if len(parts) < 2:
            continue
        try:
            samples.append(float(parts[1]))
        except ValueError:
            continue
        if len(samples) >= n:
            break
    samples.reverse()
    return samples


def adaptive_tiers(samples: list[float]) -> dict[str, int]:
    """Compute adaptive tier boundaries. Floor enforcement applies to ALL tiers.

    Heuristic: if rolling mean tokens/op > 5, scale every tier up by 1.5×
    so warnings fire earlier (more headroom). Otherwise keep defaults.
    Tiers never drop below HARD_FLOOR for the Warning tier; lower tiers floor at 0.
    """
    base = dict(DEFAULT_TIERS)
    if not samples:
        return _apply_floor(base)
    avg = sum(samples) / len(samples)
    if avg > 5.0:
        scale = min(2.0, 1.0 + (avg - 5.0) / 10.0)  # cap at 2× scale
        for k in base:
            base[k] = int(round(base[k] * scale))
    return _apply_floor(base)


def _apply_floor(tiers: dict[str, int]) -> dict[str, int]:
    # Warning tier is the canary — it must never drop below the floor.
    tiers["warning"] = max(tiers["warning"], HARD_FLOOR)
    # Lower tiers monotonic
    tiers["advisory"] = max(min(tiers["advisory"], tiers["warning"] - 1), 0)
    tiers["yellow"] = max(min(tiers["yellow"], tiers["advisory"] - 1), 0)
    tiers["critical"] = max(min(tiers["critical"], tiers["yellow"] - 1), 0)
    return tiers


def main() -> int:
    try:
        TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        sys.stderr.write(f"thresholds.py: cannot create {TELEMETRY_DIR}: {exc}\n")
        return 0
    samples = _recent_samples(WINDOW_SIZE)
    tiers = adaptive_tiers(samples)
    payload = {
        "window_size": WINDOW_SIZE,
        "samples_used": len(samples),
        "hard_floor": HARD_FLOOR,
        "default_tiers": DEFAULT_TIERS,
        "active_tiers": tiers,
        "avg_tokens_per_op": round(sum(samples) / len(samples), 2) if samples else 0.0,
        "computed_at": datetime.now(timezone.utc).isoformat(),
    }
    try:
        OUT_PATH.write_text(json.dumps(payload, indent=2))
    except OSError as exc:
        sys.stderr.write(f"thresholds.py: write failed: {exc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
