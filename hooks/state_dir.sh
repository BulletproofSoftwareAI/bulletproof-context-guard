#!/bin/bash
# Context Guard — state directory resolution (sourced, not executed).
#
# Callers set PLUGIN_ROOT, then `. "${PLUGIN_ROOT}/hooks/state_dir.sh"`.
# Sets STATE_DIR and defines cg_migrate_legacy_state.
#
# Through v3.7 all state lived in "${PLUGIN_ROOT}/state". A marketplace install
# puts the plugin in a versioned cache directory, so every update started from
# an empty state dir: the compaction.log that calibrates the dynamic threshold,
# warnings.log and telemetry were all lost on upgrade.
#
# Resolution order (identical in hooks/state_dir.py — keep them in sync):
#   1. CONTEXT_GUARD_STATE_DIR                         explicit override
#   2. ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/context-guard/state
#
# CLAUDE_PLUGIN_DATA is deliberately NOT used. Claude Code exports it to plugin
# hooks and plugin MCP servers only; the statusline (the sensor that writes the
# per-session files every hook reads) runs from settings.json outside plugin
# context and never receives it. Using it would split the state across two
# directories and silently disable every warning tier.

if [ -n "${CONTEXT_GUARD_STATE_DIR:-}" ]; then
    STATE_DIR="${CONTEXT_GUARD_STATE_DIR}"
else
    STATE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/context-guard/state"
fi

# One-time copy of pre-3.8 in-plugin state into STATE_DIR.
# Candidates: "${PLUGIN_ROOT}/state" (directory/symlink installs) and, for
# marketplace installs, the state dirs of sibling version directories in the
# plugin cache (<cache>/<marketplace>/<plugin>/<version>/state), newest first.
# Non-destructive: files already in STATE_DIR win (cp -n), the legacy
# directories are left in place, and a marker file makes this run once.
cg_migrate_legacy_state() {
    local marker="${STATE_DIR}/.migrated-from-plugin-root"
    [ -f "$marker" ] && return 0
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    local dst_real src src_real copied=""
    dst_real=$(cd "$STATE_DIR" 2>/dev/null && pwd -P)
    local candidates="${PLUGIN_ROOT}/state"
    # Sibling scan ONLY inside the plugin cache: for a directory install the
    # parent holds unrelated plugins whose state/ must never be copied here.
    case "$PLUGIN_ROOT" in
        */plugins/cache/*)
            # shellcheck disable=SC2012  # names are plugin version dirs
            candidates="${candidates} $(ls -td "$(dirname "$PLUGIN_ROOT")"/*/state 2>/dev/null | tr '\n' ' ')"
            ;;
    esac
    for src in $candidates; do
        [ -d "$src" ] || continue
        src_real=$(cd "$src" 2>/dev/null && pwd -P)
        [ -n "$src_real" ] && [ "$src_real" != "$dst_real" ] || continue
        case " $copied " in *" $src_real "*) continue ;; esac
        cp -Rpn "${src_real}/." "${STATE_DIR}/" 2>/dev/null
        copied="${copied} ${src_real}"
    done
    if [ -n "$copied" ]; then
        printf 'migrated from:%s on %s\n' "$copied" "$(date '+%Y-%m-%d %H:%M:%S')" > "$marker"
    else
        printf 'no legacy state found (checked %s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$marker"
    fi
}
