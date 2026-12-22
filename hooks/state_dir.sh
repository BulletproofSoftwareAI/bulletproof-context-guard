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
# plugin cache (<cache>/<marketplace>/<plugin>/<version>/state).
# Only the candidate with the most recent activity (newest file anywhere inside
# it) is copied; the others are skipped and listed in the marker. Neither the
# directory's own mtime nor a merge of every candidate is used: both let an old
# version's state (say an untouched 3.0.0 cache dir) win over, or fill gaps in,
# the live data, and the run-once marker then hid the live data for good.
# Non-destructive: files already in STATE_DIR win (cp -n), the legacy
# directories are left in place, and a marker file makes this run once.
cg_newest_file() { # $1 = dir → prints its most recently modified file, or nothing
    local f newest=""
    while IFS= read -r f; do
        if [ -z "$newest" ] || [ "$f" -nt "$newest" ]; then newest="$f"; fi
    done < <(find "$1" -type f ! -name '.migrated-from-plugin-root' 2>/dev/null)
    printf '%s' "$newest"
}

cg_migrate_legacy_state() {
    local marker="${STATE_DIR}/.migrated-from-plugin-root"
    [ -f "$marker" ] && return 0
    mkdir -p "$STATE_DIR" 2>/dev/null || return 0
    local dst_real src src_real seen="" newest best="" best_file="" others=""
    dst_real=$(cd "$STATE_DIR" 2>/dev/null && pwd -P)
    local candidates="${PLUGIN_ROOT}/state"
    # Sibling scan ONLY inside the plugin cache: for a directory install the
    # parent holds unrelated plugins whose state/ must never be copied here.
    case "$PLUGIN_ROOT" in
        */plugins/cache/*)
            # shellcheck disable=SC2012  # names are plugin version dirs
            candidates="${candidates} $(ls -d "$(dirname "$PLUGIN_ROOT")"/*/state 2>/dev/null | tr '\n' ' ')"
            ;;
    esac
    for src in $candidates; do
        [ -d "$src" ] || continue
        src_real=$(cd "$src" 2>/dev/null && pwd -P)
        [ -n "$src_real" ] && [ "$src_real" != "$dst_real" ] || continue
        case " $seen " in *" $src_real "*) continue ;; esac
        seen="${seen} ${src_real}"
        newest=$(cg_newest_file "$src_real")
        [ -n "$newest" ] || continue   # empty dir: nothing to migrate
        if [ -z "$best" ] || [ "$newest" -nt "$best_file" ]; then
            [ -n "$best" ] && others="${others} ${best}|${best_file}"
            best="$src_real"; best_file="$newest"
        else
            others="${others} ${src_real}|${newest}"
        fi
    done
    if [ -n "$best" ]; then
        cp -Rpn "${best}/." "${STATE_DIR}/" 2>/dev/null
        {
            printf 'migrated from: %s (newest file %s, modified %s) on %s\n' \
                "$best" "${best_file#"${best}"/}" "$(date -r "$best_file" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" \
                "$(date '+%Y-%m-%d %H:%M:%S')"
            local entry
            for entry in $others; do
                printf 'skipped (older activity): %s (newest file modified %s)\n' \
                    "${entry%%|*}" "$(date -r "${entry#*|}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null)"
            done
        } > "$marker"
    else
        printf 'no legacy state found (checked %s)\n' "$(date '+%Y-%m-%d %H:%M:%S')" > "$marker"
    fi
}

# ── Shared by warn.sh, pre_compact.sh and session_start.sh ──

# Hook input carries agent_id only when the hook fires inside a subagent (or an
# in-process teammate). Levels, state and compaction samples describe the MAIN
# thread's window, so every hook stays silent and writes nothing there.
cg_in_subagent() { # $1 = hook input JSON
    printf '%s' "$1" | jq -e '(.agent_id // "") != ""' >/dev/null 2>&1
}

# Is the state of the current compaction cycle saved? A non-empty
# session-state.md is the proof, because every compaction moves it away
# (cg_close_cycle). `state_saved` is the marker sessions wrote up to 3.9.
cg_state_saved() { # $1 = session dir
    [ -s "$1/session-state.md" ] || [ -f "$1/state_saved" ]
}

# First contact with a session that ran under 3.9 or older: a state file there may
# be from any earlier cycle, so it does not count as this cycle's save. A
# `state_saved` marker stays and is honoured once after the next compaction.
cg_adopt_session() { # $1 = session dir
    [ -e "$1/format-3.10" ] && return 0
    [ -s "$1/session-state.md" ] && mv -f "$1/session-state.md" "$1/session-state.prev.md"
    : > "$1/format-3.10"
}

# End a cycle: this cycle's state becomes the one to resume from, and the path
# is free for the next save. A state that was already resumed from, or belongs
# to a compaction that never finished, is kept as the previous one.
cg_close_cycle() { # $1 = session dir
    if [ -s "$1/session-state.md" ]; then
        mv -f "$1/session-state.md" "$1/session-state.resume.md"
        rm -f "$1/state_saved"
    elif [ -s "$1/session-state.resume.md" ]; then
        mv -f "$1/session-state.resume.md" "$1/session-state.prev.md"
    fi
}

# Tool calls of the main thread since the last compaction (one byte per call).
cg_calls() { # $1 = session dir
    local n=0
    [ -f "$1/calls" ] && n=$(wc -c < "$1/calls" 2>/dev/null | tr -d ' ')
    echo "${n:-0}"
}

# One line per message. chars and call let the audit work out what the guard
# itself costs: the text once, and again with every later call until compaction.
cg_log() { # $1 session id, $2 session dir, $3 tier, $4 trigger, $5 chars, $6 extra fields
    printf '[%s] [%s] tier=%s trigger=%s chars=%s call=%s %s\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$3" "$4" "$5" "$(cg_calls "$2")" "$6" \
        >> "${STATE_DIR}/warnings.log"
}

# Up to 3.9 a subagent's compaction was logged as a sample of the main thread's
# window, which moved the learned compaction point up and made the last level
# fire far too early. Those lines cannot be told apart, so the old log is set
# aside once. noclobber makes the marker the claim when sessions start together.
cg_retire_old_samples() {
    local marker="${STATE_DIR}/.samples-main-thread-only"
    [ -e "$marker" ] && return 0
    (set -C; : > "$marker") 2>/dev/null || return 0
    [ -s "${STATE_DIR}/compaction.log" ] && mv -n "${STATE_DIR}/compaction.log" "${STATE_DIR}/compaction-before-3.10.log"
    return 0
}
