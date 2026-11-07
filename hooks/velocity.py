#!/usr/bin/env python3
"""velocity.py — context-guard velocity detector (REQ-CTX-003).

Reads the rolling consumption log, computes tokens/operation over the last 3 samples,
and emits an early-escalation flag when sustained velocity exceeds the threshold.

Default threshold: >5 tokens/op triggers an early jump to the next warning tier.
Override with CONTEXT_VELOCITY_THRESHOLD env var.

Output: writes `state/telemetry/velocity.json` with:
  {window_size, samples_used, avg_tokens_per_op, threshold, early_escalate, computed_at}
Returns exit 0 always — never blocks the calling hook.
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
OUT_PATH = TELEMETRY_DIR / "velocity.json"


def _env_number(name: str, default, cast):
    """Parse a numeric env override; a bad value falls back to the default.

    Parsing used to run unguarded at import, so CONTEXT_VELOCITY_WINDOW=abc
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


WINDOW_SIZE = _env_number("CONTEXT_VELOCITY_WINDOW", 3, int)
DEFAULT_THRESHOLD = _env_number("CONTEXT_VELOCITY_THRESHOLD", 5.0, float)


def _read_recent_samples(n: int) -> list[float]:
    """Read up to n most recent tokens-per-op samples from consumption.log.

    Log format (one entry per line, oldest first):
        <ISO timestamp>\t<tokens_consumed>\t<tool_name>
    """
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


def compute_velocity(samples: list[float]) -> tuple[float, bool]:
    """Return (avg_tokens_per_op, early_escalate_flag)."""
    if not samples:
        return 0.0, False
    avg = sum(samples) / len(samples)
    return avg, avg > DEFAULT_THRESHOLD


def main() -> int:
    try:
        TELEMETRY_DIR.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        sys.stderr.write(f"velocity.py: cannot create {TELEMETRY_DIR}: {exc}\n")
        return 0
    samples = _read_recent_samples(WINDOW_SIZE)
    avg, early = compute_velocity(samples)
    payload = {
        "window_size": WINDOW_SIZE,
        "samples_used": len(samples),
        "samples": samples,
        "avg_tokens_per_op": round(avg, 2),
        "threshold": DEFAULT_THRESHOLD,
        "early_escalate": early,
        "computed_at": datetime.now(timezone.utc).isoformat(),
    }
    try:
        OUT_PATH.write_text(json.dumps(payload, indent=2))
    except OSError as exc:
        sys.stderr.write(f"velocity.py: write failed: {exc}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
