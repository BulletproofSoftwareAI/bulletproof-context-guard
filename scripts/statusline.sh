#!/bin/bash
# Context Guard v3.0 — Status Line Sensor
# Dynamic compaction threshold from historical data, token-based precision
# via basis points, 3-sample moving average velocity tracking.
# Each render forks jq several times, so expect a few hundred ms, not tens.

# ── Path resolution ──
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
PLUGIN_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
# State lives OUTSIDE the plugin directory so plugin updates keep it (v3.8).
# shellcheck source=../hooks/state_dir.sh
. "${PLUGIN_ROOT}/hooks/state_dir.sh"
cg_migrate_legacy_state
mkdir -p "$STATE_DIR"

# ── Read thresholds from plugin.json (with fallback defaults) ──
CONFIG="${PLUGIN_ROOT}/plugin.json"
if [ -f "$CONFIG" ] && command -v jq >/dev/null 2>&1; then
    L1_DIST=$(jq -r '.configuration.thresholds.level_1_distance // 30' "$CONFIG")
    L2_DIST=$(jq -r '.configuration.thresholds.level_2_distance // 15' "$CONFIG")
    L3_DIST=$(jq -r '.configuration.thresholds.level_3_distance // 7' "$CONFIG")
    L4_DIST=$(jq -r '.configuration.thresholds.level_4_distance // 3' "$CONFIG")
    FALLBACK_THRESH=$(jq -r '.configuration.dynamic_threshold.fallback // "auto"' "$CONFIG")
    VELOCITY_RATE=$(jq -r '.configuration.velocity.escalation_rate // 5' "$CONFIG")
    LOG_ENTRIES=$(jq -r '.configuration.dynamic_threshold.log_entries // 10' "$CONFIG")
    MAX_SAMPLE=$(jq -r '.configuration.dynamic_threshold.max_sample_remaining // 30' "$CONFIG")
    DEESC_CONFIRM=$(jq -r '.configuration.thresholds.deescalate_confirm // 2' "$CONFIG")
    # `// true` would turn an explicit false into true, so test for false directly.
    USAGE_METER=$(jq -r 'if .configuration.statusline.usage_meter == false then "false" else "true" end' "$CONFIG")
else
    L1_DIST=30; L2_DIST=15; L3_DIST=7; L4_DIST=3; FALLBACK_THRESH=auto; VELOCITY_RATE=5; LOG_ENTRIES=10; MAX_SAMPLE=30; DEESC_CONFIRM=2
    USAGE_METER=true
fi
# Environment opt-out wins over plugin.json (survives plugin updates).
case "${CONTEXT_GUARD_USAGE_METER:-}" in
    0|false|off|no) USAGE_METER=false ;;
esac
# Consecutive lower readings required before the enforced tier is relaxed.
[ -n "${DEESC_CONFIRM:-}" ] && [ "$DEESC_CONFIRM" -ge 1 ] 2>/dev/null || DEESC_CONFIRM=2
# Basis point equivalents (distance * 100)
L1_BP=$((L1_DIST * 100)); L2_BP=$((L2_DIST * 100)); L3_BP=$((L3_DIST * 100)); L4_BP=$((L4_DIST * 100))

INPUT=$(cat)

# ── Extract session_id for per-session state isolation ──
SESSION_ID=$(echo "$INPUT" | jq -r '.session_id // "unknown"' 2>/dev/null)
SESSION_ID=${SESSION_ID:-unknown}
SESSION_ID=$(echo "$SESSION_ID" | tr -cd 'a-zA-Z0-9_-')
SESSION_ID=${SESSION_ID:-unknown}
SESSION_DIR="${STATE_DIR}/sessions/${SESSION_ID}"
mkdir -p "$SESSION_DIR"

# Save raw input for debugging and pre_compact.sh consumption (per-session)
echo "$INPUT" > "${SESSION_DIR}/raw"

# ── Subscription usage meter (rate_limits) ──
# Claude Code passes plan limits as rate_limits.{five_hour,seven_day}
# .{used_percentage,resets_at}; either window may be absent, and the whole
# object is absent on plans without limits (nothing is shown then).
# Rendered as "5h ▰▰▱▱▱ 42% · wk ▰▰▰▰▰ 98% ↻Fri 8pm".
# Colour: yellow >=70%, red >=85%. Opt out with configuration.statusline
# .usage_meter=false in plugin.json or CONTEXT_GUARD_USAGE_METER=0.
# One jq call emits "pct5h reset5h pct7d reset7d"; "-" marks an absent field.
# Reset labels are pre-formatted: "3pm" within 24h, else "Sat_3pm" ("_" keeps
# read's field split intact). No subshells below; the sensor runs every turn.
USAGE_PART=""
RL=""
if [ "$USAGE_METER" = "true" ]; then
    RL=$(echo "$INPUT" | jq -r '
        def lbl: if . == null then "-" else
            (if (. - now) < 86400 then strflocaltime("%-l%p") else strflocaltime("%a_%-l%p") end)
            | sub("AM$"; "am") | sub("PM$"; "pm") end;
        def pct: if . == null then "-" else floor | tostring end;
        (.rate_limits // {}) as $r
        | [($r.five_hour.used_percentage | pct), ($r.five_hour.resets_at | lbl),
           ($r.seven_day.used_percentage | pct), ($r.seven_day.resets_at | lbl)] | join(" ")' 2>/dev/null)
fi
usage_seg() { # $1 = label, $2 = integer percent → appends coloured segment to USAGE_PART
    local filled=$(( ($2 + 10) / 20 )) i bar="" colour="" reset=""
    [ "$filled" -gt 5 ] && filled=5
    for i in 1 2 3 4 5; do
        if [ "$i" -le "$filled" ]; then bar="${bar}▰"; else bar="${bar}▱"; fi
    done
    [ "$2" -ge 70 ] && colour=$'\033[33m'
    [ "$2" -ge 85 ] && colour=$'\033[31m'
    [ -n "$colour" ] && reset=$'\033[0m'
    USAGE_PART="${USAGE_PART}${colour}${1} ${bar} ${2}%${reset}"
}
if [ -n "$RL" ]; then
    read -r RL_5H RL_5H_RESET RL_7D RL_7D_RESET <<< "$RL"
    if [ "$RL_5H" != "-" ] 2>/dev/null && [ "$RL_5H" -ge 0 ] 2>/dev/null; then
        usage_seg 5h "$RL_5H"
        # Show the 5h reset only when it is the sole window (keeps the line short).
        [ "$RL_7D" = "-" ] && [ "$RL_5H_RESET" != "-" ] && USAGE_PART="${USAGE_PART} ↻${RL_5H_RESET//_/ }"
    fi
    if [ "$RL_7D" != "-" ] 2>/dev/null && [ "$RL_7D" -ge 0 ] 2>/dev/null; then
        [ -n "$USAGE_PART" ] && USAGE_PART="${USAGE_PART} · "
        usage_seg wk "$RL_7D"
        [ "$RL_7D_RESET" != "-" ] && USAGE_PART="${USAGE_PART} ↻${RL_7D_RESET//_/ }"
    fi
fi
USAGE_SUFFIX="${USAGE_PART:+  │  ${USAGE_PART}}"

# ── Extract model info ──
MODEL_ID=$(echo "$INPUT" | jq -r '.model.id // "unknown"' 2>/dev/null)
MODEL_DISPLAY=$(echo "$INPUT" | jq -r '.model.display_name // "unknown"' 2>/dev/null)

# ── Extract percentages and token counts via jq ──
# Whole numbers only: a fraction is cut, anything else counts as missing (-1),
# so nothing but digits reaches the shell arithmetic below.
number() { # $1 = field of context_window
    local v
    v=$(echo "$INPUT" | jq -r --arg k "$1" '.context_window[$k] | if type == "number" and . >= 0 and . < 1e12 then floor else -1 end' 2>/dev/null)
    case "$v" in ''|*[!0-9]*) echo -1 ;; *) echo "$v" ;; esac
}
REMAINING=$(number remaining_percentage)
USED=$(number used_percentage)
TOTAL_INPUT=$(number total_input_tokens)
TOTAL_OUTPUT=$(number total_output_tokens)
WINDOW_SIZE=$(number context_window_size)

# ── Effective window resolution (autoCompactWindow) ──
# Claude Code reports the MODEL window here, not the auto-compact window
# (e.g. the payload says 1000000 while autoCompactWindow is 500000).
# Auto-compaction fires against the smaller of
# the two, so every tier calculation below must track the effective window or
# the alarm never lines up with the event it is warning about.
# From v2.1.336 on used_percentage is already a percentage of the auto-compact
# window in force (default 400K on 1M models, /autocompact, --autocompact,
# settings, env), so it decides; the settings only supply the exact size when
# they agree with it. Older versions report against the model window, and the
# settings are the only source.
# Precedence there: env CLAUDE_CODE_AUTO_COMPACT_WINDOW > settings.local.json >
# settings.json > payload. The settings files are read from the Claude Code
# config dir, ${CLAUDE_CONFIG_DIR:-$HOME/.claude}, the same base state_dir.sh uses.
EFFECTIVE_WINDOW="$WINDOW_SIZE"
ACW="${CLAUDE_CODE_AUTO_COMPACT_WINDOW:-}"
CC_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [ -z "$ACW" ] && command -v jq >/dev/null 2>&1; then
    for SETTINGS_FILE in "${CC_CONFIG_DIR}/settings.local.json" "${CC_CONFIG_DIR}/settings.json"; do
        [ -f "$SETTINGS_FILE" ] || continue
        ACW=$(jq -r '.autoCompactWindow // empty' "$SETTINGS_FILE" 2>/dev/null)
        [ -n "$ACW" ] && break
    done
fi
case "$ACW" in *[!0-9]*) ACW="" ;; esac
near() { local d=$(($1 - $2)); [ "$d" -ge -1 ] && [ "$d" -le 1 ]; }
WINDOW_DERIVED=0
REPORTS_EFFECTIVE=0
CC_VERSION=$(echo "$INPUT" | jq -r '.version // ""' 2>/dev/null)
if [[ "$CC_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+) ]]; then
    [ $((10#${BASH_REMATCH[1]} * 1000000 + 10#${BASH_REMATCH[2]} * 10000 + 10#${BASH_REMATCH[3]})) -ge 2010336 ] && REPORTS_EFFECTIVE=1
fi
if [ "$REPORTS_EFFECTIVE" -eq 1 ] && [ "$USED" -ge 1 ] 2>/dev/null \
   && [ "$TOTAL_INPUT" -gt 0 ] 2>/dev/null && [ "$WINDOW_SIZE" -gt 0 ] 2>/dev/null; then
    if [ -n "$ACW" ] && [ "$ACW" -gt 0 ] 2>/dev/null && [ "$ACW" -le "$WINDOW_SIZE" ] \
       && near $((TOTAL_INPUT * 100 / ACW)) "$USED"; then
        EFFECTIVE_WINDOW="$ACW"
    elif ! near $((TOTAL_INPUT * 100 / WINDOW_SIZE)) "$USED"; then
        # Whole percent only: the size is good to about 1%, the percentage exact.
        DERIVED=$(((TOTAL_INPUT * 100 / USED + 5000) / 10000 * 10000))
        if [ "$DERIVED" -gt 0 ] && [ "$DERIVED" -lt "$WINDOW_SIZE" ]; then
            EFFECTIVE_WINDOW="$DERIVED"
            WINDOW_DERIVED=1
        fi
    fi
elif [ -n "$ACW" ] && [ "$ACW" -gt 0 ] 2>/dev/null; then
    if [ "$WINDOW_SIZE" = "-1" ] || [ "$ACW" -lt "$WINDOW_SIZE" ] 2>/dev/null; then
        EFFECTIVE_WINDOW="$ACW"
    fi
fi

# Rebase used/remaining onto the effective window when it is the binding limit.
if [ "$WINDOW_DERIVED" -eq 0 ] && [ "$EFFECTIVE_WINDOW" != "-1" ] && [ "$EFFECTIVE_WINDOW" -gt 0 ] 2>/dev/null \
   && [ "$TOTAL_INPUT" != "-1" ] && [ "$TOTAL_OUTPUT" != "-1" ] 2>/dev/null; then
    EW_USED=$(( (TOTAL_INPUT + TOTAL_OUTPUT) * 100 / EFFECTIVE_WINDOW ))
    [ "$EW_USED" -gt 100 ] && EW_USED=100
    [ "$EW_USED" -lt 0 ] && EW_USED=0
    USED=$EW_USED
    REMAINING=$((100 - EW_USED))
fi
WINDOW_SIZE="$EFFECTIVE_WINDOW"

# Publish the rebased figures for pre_compact.sh. It must sample on the same
# scale the tiers use, or real compactions get misfiled as non-auto events and
# the dynamic threshold stops learning.
# "tokens" fingerprints the reading this was derived from, so a consumer can
# detect a stale file rather than trusting figures for a different turn.
EFF_TOKENS=-1
if [ "$TOTAL_INPUT" != "-1" ] && [ "$TOTAL_OUTPUT" != "-1" ] 2>/dev/null; then
    EFF_TOKENS=$((TOTAL_INPUT + TOTAL_OUTPUT))
fi
printf '{"remaining_percentage":%s,"used_percentage":%s,"effective_window":%s,"tokens":%s}\n' \
    "$REMAINING" "$USED" "$EFFECTIVE_WINDOW" "$EFF_TOKENS" > "${SESSION_DIR}/effective.tmp" 2>/dev/null \
    && mv -f "${SESSION_DIR}/effective.tmp" "${SESSION_DIR}/effective" 2>/dev/null

# ── Format window size for display (e.g. 200K, 1M) ──
WINDOW_LABEL=""
if [ "$WINDOW_SIZE" != "-1" ] && [ "$WINDOW_SIZE" -gt 0 ] 2>/dev/null; then
    if [ "$WINDOW_SIZE" -ge 1000000 ]; then
        WINDOW_LABEL="$((WINDOW_SIZE / 1000000))M"
    elif [ "$WINDOW_SIZE" -ge 1000 ]; then
        WINDOW_LABEL="$((WINDOW_SIZE / 1000))K"
    else
        WINDOW_LABEL="${WINDOW_SIZE}"
    fi
fi

# ── Short model label (strip "Claude " prefix, compact) ──
MODEL_LABEL=""
case "$MODEL_DISPLAY" in
    "unknown"|"") MODEL_LABEL="" ;;
    *) MODEL_LABEL="$MODEL_DISPLAY" ;;
esac

# Fallback: compute used from remaining if used_percentage missing
if [ "$REMAINING" != "-1" ] && [ "$USED" = "-1" ]; then
    USED=$((100 - REMAINING))
fi

# No valid data yet (session just started, no API calls yet)
if [ "$REMAINING" = "-1" ] || [ -z "$REMAINING" ]; then
    echo "⟳ --${USAGE_SUFFIX}"
    exit 0
fi

# ── 2a. Dynamic compaction threshold ──
# Running average of last N remaining= entries from compaction.log. The
# threshold represents the remaining% at which AUTO-compaction fires, so it must
# be LOW. Samples are filtered to remaining<=MAX_SAMPLE and the result is clamped
# to MAX_SAMPLE — this rejects manual/early /compact events (e.g. remaining=94)
# that would otherwise inflate the threshold and cause false L3/L4 escalations at
# high headroom. Only samples of the main thread and of this window size count:
# the same point is a different percentage in another window.
# Without samples: "auto" is the documented point, about 33k tokens below the
# window (367K at 400K, 967K at 1M); 16 when the window is unknown.
case "$FALLBACK_THRESH" in
    ''|*[!0-9]*)
        FALLBACK_THRESH=16
        if [ "$WINDOW_SIZE" -gt 0 ] 2>/dev/null; then
            FALLBACK_THRESH=$(((3300000 + WINDOW_SIZE / 2) / WINDOW_SIZE))
            [ "$FALLBACK_THRESH" -gt 50 ] && FALLBACK_THRESH=50
            # In a small window the real point lies above the sample limit.
            [ "$MAX_SAMPLE" -lt $((FALLBACK_THRESH + 2)) ] && MAX_SAMPLE=$((FALLBACK_THRESH + 2))
        fi ;;
esac
COMPACT_THRESHOLD=$FALLBACK_THRESH
COMPACTION_LOG="${STATE_DIR}/compaction.log"
if [ -f "$COMPACTION_LOG" ]; then
    DYNAMIC_THRESH=$(grep ' thread=main' "$COMPACTION_LOG" | awk -F'remaining=' -v win="$WINDOW_LABEL" '!(win!="" && match($0,/ window=[0-9]+[KM]?/) && substr($0,RSTART+8,RLENGTH-8)!=win)' | tail -n "$LOG_ENTRIES" | awk -F'remaining=' -v max="$MAX_SAMPLE" '{if(NF>1){v=int($2); if(v>0 && v<=max){sum+=v; n++}}} END{if(n>0) print int(sum/n); else print 0}')
    if [ -n "$DYNAMIC_THRESH" ] && [ "$DYNAMIC_THRESH" -gt 0 ] 2>/dev/null; then
        COMPACT_THRESHOLD=$DYNAMIC_THRESH
    fi
fi
# Defensive clamp: the threshold can never exceed MAX_SAMPLE, regardless of data.
if [ "$COMPACT_THRESHOLD" -gt "$MAX_SAMPLE" ] 2>/dev/null; then
    COMPACT_THRESHOLD=$MAX_SAMPLE
fi

# ── Distance to compaction (integer %) ──
DISTANCE=$((REMAINING - COMPACT_THRESHOLD))
[ "$DISTANCE" -lt 0 ] && DISTANCE=0

# ── 2b. Token-based precision via basis points ──
# Basis points = hundredths of a percent (10000 bp = 100%)
# Only used for tier boundary accuracy — display stays integer.
USE_TOKEN_PRECISION=0
DISTANCE_BP=0
if [ "$WINDOW_DERIVED" -eq 0 ] && [ "$TOTAL_INPUT" != "-1" ] && [ "$TOTAL_OUTPUT" != "-1" ] && [ "$WINDOW_SIZE" != "-1" ] && [ "$WINDOW_SIZE" -gt 0 ] 2>/dev/null; then
    TOKENS_USED=$((TOTAL_INPUT + TOTAL_OUTPUT))
    # remaining tokens
    TOKENS_REMAINING=$((WINDOW_SIZE - TOKENS_USED))
    [ "$TOKENS_REMAINING" -lt 0 ] && TOKENS_REMAINING=0
    # remaining percentage in basis points (hundredths of %)
    REMAINING_BP=$((TOKENS_REMAINING * 10000 / WINDOW_SIZE))
    # compact threshold in basis points
    THRESHOLD_BP=$((COMPACT_THRESHOLD * 100))
    # distance in basis points
    DISTANCE_BP=$((REMAINING_BP - THRESHOLD_BP))
    [ "$DISTANCE_BP" -lt 0 ] && DISTANCE_BP=0
    USE_TOKEN_PRECISION=1
fi

# ── Determine level ──
# When token data available, use basis points for sub-percent accuracy.
# Thresholds from plugin.json (basis points = distance * 100)
if [ "$USE_TOKEN_PRECISION" -eq 1 ]; then
    if [ "$DISTANCE_BP" -le "$L4_BP" ]; then
        LEVEL=4
    elif [ "$DISTANCE_BP" -le "$L3_BP" ]; then
        LEVEL=3
    elif [ "$DISTANCE_BP" -le "$L2_BP" ]; then
        LEVEL=2
    elif [ "$DISTANCE_BP" -le "$L1_BP" ]; then
        LEVEL=1
    else
        LEVEL=0
    fi
else
    # Fallback: integer percentage tiers from plugin.json
    if [ "$DISTANCE" -le "$L4_DIST" ]; then
        LEVEL=4
    elif [ "$DISTANCE" -le "$L3_DIST" ]; then
        LEVEL=3
    elif [ "$DISTANCE" -le "$L2_DIST" ]; then
        LEVEL=2
    elif [ "$DISTANCE" -le "$L1_DIST" ]; then
        LEVEL=1
    else
        LEVEL=0
    fi
fi

# ── 2c. 3-sample moving average velocity ──
VELOCITY_FILE="${SESSION_DIR}/velocity"
BURN_RATE=0
if [ -f "$VELOCITY_FILE" ]; then
    # Read existing samples (up to 3 lines, newest last)
    SAMPLES=()
    while IFS= read -r line; do
        SAMPLES+=("$line")
    done < "$VELOCITY_FILE"

    SAMPLE_COUNT=${#SAMPLES[@]}
    if [ "$SAMPLE_COUNT" -gt 0 ]; then
        OLDEST=${SAMPLES[0]}
        # Burn rate = average change per sample over the window
        BURN_RATE=$(( (OLDEST - REMAINING) / SAMPLE_COUNT ))
    fi
fi

# Append current reading, keep max 3 lines (atomic write)
{
    if [ -f "$VELOCITY_FILE" ]; then
        tail -2 "$VELOCITY_FILE"
    fi
    echo "$REMAINING"
} > "${VELOCITY_FILE}.tmp"
mv -f "${VELOCITY_FILE}.tmp" "$VELOCITY_FILE"

# Velocity escalation: if avg burn rate >= configured rate per turn and level > 0, bump by 1
if [ "$BURN_RATE" -ge "$VELOCITY_RATE" ] && [ "$LEVEL" -gt 0 ] && [ "$LEVEL" -lt 4 ]; then
    LEVEL=$((LEVEL + 1))
fi

# ── Escalation / de-escalation (per-session) ──
# `notified` is the tier warn.sh enforces against. Through v3.2 it was a
# MONOTONIC high-water mark, reset only by pre_compact.sh. Anything that lowered
# usage WITHOUT firing PreCompact therefore pinned the session at the old tier
# for the rest of its life. Two real paths do that:
#   1. Claude Code's time_based_microcompact drops stale tool results without a
#      PreCompact event.
#   2. The velocity bump above is transient by nature, but a single fast turn
#      persisted it into the permanent high-water mark.
# In practice a session could sit at notified=2 while its true level was 1. Once warnings actually reach the model (v3.2), a stuck tier is no
# longer harmless.
# Fix: allow `notified` to fall, gated by DEESC_CONFIRM consecutive lower
# readings so a session oscillating on a tier boundary does not flap. Falling
# NEVER writes the `level` flag, so de-escalation is silent — announcements
# remain one-shot and only fire on a genuine climb.
CURRENT_NOTIFIED=0
[ -f "${SESSION_DIR}/notified" ] && CURRENT_NOTIFIED=$(cat "${SESSION_DIR}/notified" 2>/dev/null)
CURRENT_NOTIFIED=${CURRENT_NOTIFIED:-0}
DEESC_FILE="${SESSION_DIR}/deesc"

if [ "$LEVEL" -gt "$CURRENT_NOTIFIED" ] && [ "$LEVEL" -gt 0 ]; then
    # Climb: announce once, raise the enforced tier, cancel any pending drop.
    echo "$LEVEL" > "${SESSION_DIR}/level.tmp" && mv -f "${SESSION_DIR}/level.tmp" "${SESSION_DIR}/level"
    echo "$LEVEL" > "${SESSION_DIR}/notified"
    rm -f "$DEESC_FILE"
elif [ "$LEVEL" -lt "$CURRENT_NOTIFIED" ]; then
    # Drop: require DEESC_CONFIRM consecutive confirmations before relaxing.
    DEESC=0
    [ -f "$DEESC_FILE" ] && DEESC=$(cat "$DEESC_FILE" 2>/dev/null)
    DEESC=$((${DEESC:-0} + 1))
    if [ "$DEESC" -ge "$DEESC_CONFIRM" ]; then
        rm -f "${SESSION_DIR}/level"   # an announcement not delivered yet is out of date
        if [ "$LEVEL" -gt 0 ]; then
            echo "$LEVEL" > "${SESSION_DIR}/notified"
        else
            rm -f "${SESSION_DIR}/notified"
        fi
        rm -f "$DEESC_FILE"
    else
        echo "$DEESC" > "$DEESC_FILE"
    fi
else
    # Holding steady at the enforced tier — clear any half-finished drop.
    rm -f "$DEESC_FILE"
fi

# ── Build prefix: model + window ──
PREFIX=""
if [ -n "$MODEL_LABEL" ] && [ -n "$WINDOW_LABEL" ]; then
    PREFIX="${MODEL_LABEL} ${WINDOW_LABEL} "
elif [ -n "$MODEL_LABEL" ]; then
    PREFIX="${MODEL_LABEL} "
elif [ -n "$WINDOW_LABEL" ]; then
    PREFIX="${WINDOW_LABEL} "
fi

# ── Format live token count ──
TOKEN_LABEL=""
if [ "$TOTAL_INPUT" != "-1" ] && [ "$TOTAL_OUTPUT" != "-1" ] 2>/dev/null; then
    TOKENS_USED=$((TOTAL_INPUT + TOTAL_OUTPUT))
    if [ "$TOKENS_USED" -ge 1000000 ]; then
        TOKEN_LABEL="$(awk "BEGIN{printf \"%.1fM\", $TOKENS_USED/1000000}")"
    elif [ "$TOKENS_USED" -ge 1000 ]; then
        TOKEN_LABEL="$(awk "BEGIN{printf \"%.0fK\", $TOKENS_USED/1000}")"
    else
        TOKEN_LABEL="${TOKENS_USED}"
    fi
fi

# ── Build display: model | used% | tokens | urgency ──
CTX_PART="${USED}% used"
[ -n "$TOKEN_LABEL" ] && CTX_PART="${CTX_PART} (${TOKEN_LABEL})"
[ -n "$WINDOW_LABEL" ] && CTX_PART="${CTX_PART}/${WINDOW_LABEL}"

URGENCY=""
case "$LEVEL" in
    4) URGENCY=" CRITICAL" ;;
    3) URGENCY=" ◆◆◆" ;;
    2) URGENCY=" ◆◆" ;;
    1) URGENCY=" ◆" ;;
esac

if [ -n "$MODEL_LABEL" ]; then
    echo "${MODEL_LABEL}  ${CTX_PART}${URGENCY}${USAGE_SUFFIX}"
else
    echo "${CTX_PART}${URGENCY}${USAGE_SUFFIX}"
fi

exit 0
