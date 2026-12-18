#!/usr/bin/env bash
# Claude primary prompt-cache keep-warm (asyncRewake Stop hook).
#
# Registered in tracked .claude/settings.json as a Stop command hook with
# "asyncRewake": true, beside the turn-end guard and the watcher auto-arm.
# Claude Code starts it in the background at every Stop of a Claude session.
#
# WHY: on a Claude subscription within its included usage, Claude Code caches
# the conversation prefix for one hour, and each request that reads the cache
# restarts that hour. The first request after a longer pause rewrites the whole
# context at the cache-write price, many times the cache-read price. This hook
# delivers one minimal turn shortly before the hour ends, so the next real wake
# reads the cache instead of rewriting it.
#
# WHAT IT NEVER DOES: it never touches the watcher, the wake queue, or the
# auto-arm's records, and it never prints to stdout. It is not a second
# supervision cycle: it rides the same Stop boundary as the auto-arm and only
# ever asks for a turn that reads the cache. The watcher keeps running across
# that turn, the turn's own Stop finds the auto-arm owner still holding its
# lock, and the turn-end guard judges that Stop exactly like any other.
#
# GATES, checked when the hook starts, in this order:
#   - host: a Cursor-delivered payload stands down (bin/fm-hook-host-lib.sh).
#   - interactive (early): a CLAUDE_CODE_ENTRYPOINT other than `cli` stands
#     down before anything is written; the transcript check below decides.
#   - scope: only a genuine primary checkout or valid secondmate home
#     (bin/fm-primary-scope-lib.sh), never a crew or scout worktree.
#   - identity: only while THIS session's harness ancestor holds state/.lock.
#     Stale-lock recovery belongs to bin/fm-claude-stop-autoarm.sh, not here.
#   - baton: the instance that passes identity writes state/.claude-keepwarm-owner,
#     so every older instance still sleeping exits at its next poll. The newest
#     Stop always owns the one pending keep-warm.
#   - switch: config/claude-keepwarm.env (below) must leave it on.
#   - away mode: while state/.afk exists the away daemon owns supervision, so
#     the hook schedules nothing.
#   - interactive: the latest main-thread transcript entry must carry
#     `"entrypoint": "cli"`, Claude Code's mark for an interactive terminal
#     session. A print-mode or SDK session (`claude -p` records `sdk-cli`) waits
#     for every pending asyncRewake hook before it exits and counts each notice
#     toward Claude Code's consecutive Stop-block cap, so a keep-warm there would
#     hold a finished run open for most of an hour. The environment variable
#     alone is not proof, because a session started from inside another one
#     inherits it; a missing mark stands down too.
#   - cache tier: the Stop payload's transcript must show that the latest
#     main-thread request wrote its cache to the one-hour tier
#     (message.usage.cache_creation.ephemeral_1h_input_tokens > 0 on the latest
#     main-thread assistant entry that wrote any cache). A five-minute tier,
#     an unreadable transcript, or missing jq stands down: a keep-warm turn on
#     the five-minute tier would itself pay a full rewrite.
#   - cap: see CHAIN below.
#
# CHAIN AND CAP: state/.claude-keepwarm-chain records, per session, when the
# current idle stretch began, when the last keep-warm fired, and how many fired
# in it. A Stop that comes within FM_CLAUDE_KEEPWARM_CONT_WINDOW seconds of a
# firing in the same session is that keep-warm turn's own Stop and continues the
# stretch; any other Stop starts a new stretch at that Stop. A keep-warm that
# would fire more than the cap after the stretch began is never scheduled, so an
# idle session stops costing anything after the cap and the next request pays
# one rewrite (Claude Code's own idle compaction may shrink it first). A real
# turn landing inside that window is counted as part of the stretch, which only
# ends it sooner: every misjudgment errs toward fewer keep-warm turns.
#
# FIRE-TIME CHECKS, after sleeping until this Stop plus the interval: the baton
# is still ours, away mode is still absent, the lock is still ours, the switch
# is still on, and the transcript shows no main-thread user or assistant entry
# newer than this Stop. A newer entry means a turn ran or is running; its own
# Stop starts the next instance, so this one exits without firing. A wake-up
# later than the one-hour lifetime minus FM_CLAUDE_KEEPWARM_TTL/60 seconds (a
# suspended machine) means the cache is already cold, so it does not fire either.
#
# FIRING: record the chain, append one line to state/.claude-keepwarm.log, print
# the fixed banner below on stderr, and exit 2, which Claude Code delivers as a
# "Stop hook feedback" turn. The supervision protocol for Claude
# (docs/supervision-protocols/claude.md) tells the model to answer that banner
# with the one fixed reply and no tool calls when it arrives alone. The banner
# itself says it never displaces anything delivered beside it: a real wake that
# races this firing into the same turn is still handled exactly as usual.
#
# CONFIGURATION: config/claude-keepwarm.env, local and gitignored, read by
# pattern and never executed; a value may be quoted and may carry a trailing
# `# comment`. Each key in the environment overrides the file.
#   FM_CLAUDE_KEEPWARM=on|off            default on; off, OFF, Off, 0, false,
#                                        or no turns it off, any other value on
#   FM_CLAUDE_KEEPWARM_INTERVAL=<secs>   idle seconds after a Stop before the
#                                        keep-warm turn; default 3000, accepted
#                                        from TTL/12 to TTL-TTL/12 (300-3300)
#   FM_CLAUDE_KEEPWARM_CAP=<secs>        idle stretch after which no keep-warm
#                                        is scheduled; default 43200, accepted
#                                        from TTL to 48*TTL (3600-172800)
# A value outside its range or not a plain integer falls back to its default.
# The interval counts from the end of the turn while the cache hour counts from
# the start of that turn's last request, so the default leaves ten minutes for
# that request to have run and the upper bound five.
# Test seams, environment only: FM_CLAUDE_KEEPWARM_TTL (cache lifetime in
# seconds, default 3600, at least 12), FM_CLAUDE_KEEPWARM_POLL (seconds between
# baton checks while sleeping, default 30), and FM_CLAUDE_KEEPWARM_CONT_WINDOW
# (default 300).
#
# LOG: state/.claude-keepwarm.log keeps the newest lines of `fired`, `capped`,
# `expired`, and `standdown` records with their reason, so the effect can be
# measured. Superseded and activity-skipped instances write nothing.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
CONFIG_FILE="$CONFIG/claude-keepwarm.env"
BATON="$STATE/.claude-keepwarm-owner"
CHAIN="$STATE/.claude-keepwarm-chain"
LOG="$STATE/.claude-keepwarm.log"
LOG_KEEP=200
TAIL_BYTES=8388608

# shellcheck source=bin/fm-primary-scope-lib.sh
. "$SCRIPT_DIR/fm-primary-scope-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-hook-host-lib.sh
. "$SCRIPT_DIR/fm-hook-host-lib.sh"

START=$(date +%s)
PAYLOAD=$(cat 2>/dev/null || true)

fm_hook_payload_is_foreign_host "$PAYLOAD" && exit 0
case "${CLAUDE_CODE_ENTRYPOINT-}" in
  ''|cli) ;;
  *) exit 0 ;;
esac
fm_primary_scope_matches "$FM_ROOT" "$STATE" || exit 0
fm_session_lock_owned_by_self "$STATE" || exit 0

# A plain non-negative integer short enough for shell arithmetic, which also
# covers epoch seconds.
is_uint() {
  case "${1:-}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  [ "${#1}" -le 15 ]
}

# The value of one key: the environment first, then the config file by pattern.
setting() {  # <key>
  local key=$1 value
  value=$(printenv "$key" 2>/dev/null || true)
  if [ -z "$value" ] && [ -f "$CONFIG_FILE" ] && [ ! -L "$CONFIG_FILE" ]; then
    value=$(sed -n "s/^[[:space:]]*\(export[[:space:]]\{1,\}\)\{0,1\}$key=\([\"']\{0,1\}\)\([A-Za-z0-9]\{1,\}\)\2\([[:space:]]\{1,\}#.*\)\{0,1\}[[:space:]]*\$/\3/p" \
      "$CONFIG_FILE" 2>/dev/null | tail -n 1)
  fi
  printf '%s' "$value"
}

TTL=${FM_CLAUDE_KEEPWARM_TTL:-3600}
{ is_uint "$TTL" && [ "$TTL" -ge 12 ]; } || TTL=3600
POLL=${FM_CLAUDE_KEEPWARM_POLL:-30}
{ is_uint "$POLL" && [ "$POLL" -ge 1 ]; } || POLL=30
CONT_WINDOW=${FM_CLAUDE_KEEPWARM_CONT_WINDOW:-300}
is_uint "$CONT_WINDOW" || CONT_WINDOW=300

keepwarm_enabled() {
  case "$(setting FM_CLAUDE_KEEPWARM)" in
    off|OFF|Off|0|false|no) return 1 ;;
  esac
  return 0
}

INTERVAL=$(setting FM_CLAUDE_KEEPWARM_INTERVAL)
if ! is_uint "$INTERVAL" || [ "$INTERVAL" -lt $((TTL / 12)) ] || [ "$INTERVAL" -gt $((TTL - TTL / 12)) ]; then
  INTERVAL=$((TTL * 5 / 6))
fi
CAP=$(setting FM_CLAUDE_KEEPWARM_CAP)
if ! is_uint "$CAP" || [ "$CAP" -lt "$TTL" ] || [ "$CAP" -gt $((TTL * 48)) ]; then
  CAP=$((TTL * 12))
fi

log_event() {  # <event> [details]
  local tmp
  printf '%s %s%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "${2:+ $2}" >> "$LOG" 2>/dev/null || return 0
  if [ "$(wc -l < "$LOG" 2>/dev/null || printf 0)" -gt $((LOG_KEEP * 2)) ]; then
    tmp="$LOG.tmp.$$"
    tail -n "$LOG_KEEP" "$LOG" > "$tmp" 2>/dev/null && mv -f "$tmp" "$LOG" 2>/dev/null
    rm -f "$tmp" 2>/dev/null || true
  fi
}

# Log a stand-down only when it differs from the last stand-down logged, so a
# session that cannot prove the one-hour tier does not write a line per Stop.
log_standdown() {  # <reason>
  local last
  last=$(grep ' standdown ' "$LOG" 2>/dev/null | tail -n 1)
  case "$last" in
    *" standdown reason=$1") return 0 ;;
  esac
  log_event standdown "reason=$1"
}

write_atomic() {  # <path> <content>
  local tmp="$1.tmp.$$" rc=1
  printf '%s\n' "$2" > "$tmp" 2>/dev/null && mv -f "$tmp" "$1" 2>/dev/null && rc=0
  rm -f "$tmp" 2>/dev/null || true
  return "$rc"
}

# --- baton: the newest genuine Stop owns the one pending keep-warm ------------
TOKEN="$$-$START-$RANDOM"
write_atomic "$BATON" "$TOKEN"
baton_is_mine() {
  [ "$(cat "$BATON" 2>/dev/null)" = "$TOKEN" ]
}

keepwarm_enabled || exit 0
[ -e "$STATE/.afk" ] && exit 0

command -v jq >/dev/null 2>&1 || { log_standdown no-jq; exit 0; }
TRANSCRIPT=$(printf '%s' "$PAYLOAD" | jq -r 'if type == "object" then (.transcript_path // "") else "" end' 2>/dev/null)
SESSION_ID=$(printf '%s' "$PAYLOAD" | jq -r 'if type == "object" then (.session_id // "") else "" end' 2>/dev/null)
# The chain key. A payload without a usable session id still chains under one
# fixed key, so the cap can never be dodged by a missing field.
case "$SESSION_ID" in
  ''|*[!A-Za-z0-9._-]*) SESSION_ID=unknown ;;
esac
{ [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ] && [ -r "$TRANSCRIPT" ]; } \
  || { log_standdown transcript-unreadable; exit 0; }

# "1h" or "5m" for the tier the latest main-thread cache write went to, or
# nothing when the transcript tail shows no cache write at all.
cache_tier() {
  tail -c "$TAIL_BYTES" "$TRANSCRIPT" 2>/dev/null | jq -R -r '
    fromjson? | select(type == "object" and .type == "assistant" and .isSidechain != true)
    | .message.usage.cache_creation? // empty | select(type == "object")
    | [(.ephemeral_1h_input_tokens // 0), (.ephemeral_5m_input_tokens // 0)]
    | select(.[0] + .[1] > 0)
    | if .[0] > 0 then "1h" else "5m" end
  ' 2>/dev/null | tail -n 1
}

# The launch mark of the latest main-thread entry that carries one, or nothing.
session_entrypoint() {
  tail -c "$TAIL_BYTES" "$TRANSCRIPT" 2>/dev/null | jq -R -r '
    fromjson? | select(type == "object" and (.type == "user" or .type == "assistant") and .isSidechain != true)
    | .entrypoint? | select(type == "string")
  ' 2>/dev/null | tail -n 1
}

# Epoch seconds of the latest main-thread user or assistant entry, or nothing.
last_activity() {
  tail -c "$TAIL_BYTES" "$TRANSCRIPT" 2>/dev/null | jq -R -r '
    fromjson? | select(type == "object" and (.type == "user" or .type == "assistant") and .isSidechain != true)
    | .timestamp? | select(type == "string")
    | sub("\\.[0-9]+"; "") | (fromdateiso8601? // empty)
  ' 2>/dev/null | tail -n 1
}

[ "$(session_entrypoint)" = cli ] || { log_standdown not-interactive; exit 0; }

case "$(cache_tier)" in
  1h) ;;
  5m) log_standdown cache-5m; exit 0 ;;
  *) log_standdown cache-tier-unproven; exit 0 ;;
esac

# --- chain and cap -------------------------------------------------------------
chain_field() {  # <field>
  sed -n "s/.*[[:space:]]$1=\([0-9][0-9]*\).*/\1/p" "$CHAIN" 2>/dev/null | head -n 1
}
CHAIN_START=$START
COUNT=0
if [ -f "$CHAIN" ] && [ ! -L "$CHAIN" ] \
  && [ "$(sed -n 's/^session=\([A-Za-z0-9._-]*\) .*/\1/p' "$CHAIN" 2>/dev/null)" = "$SESSION_ID" ]; then
  fired_at=$(chain_field fired_at)
  if is_uint "$fired_at" && [ "$START" -ge "$fired_at" ] && [ $((START - fired_at)) -le "$CONT_WINDOW" ]; then
    stretch_start=$(chain_field chain_start)
    count=$(chain_field count)
    if is_uint "$stretch_start" && [ "$stretch_start" -le "$START" ]; then
      CHAIN_START=$stretch_start
      is_uint "$count" && COUNT=$count
    fi
  fi
fi
DEADLINE=$((START + INTERVAL))
if [ $((DEADLINE - CHAIN_START)) -gt "$CAP" ]; then
  log_event capped "idle=$((START - CHAIN_START))s fired=$COUNT cap=${CAP}s interval=${INTERVAL}s"
  exit 0
fi

# --- sleep until the deadline, yielding to any newer Stop ----------------------
while :; do
  now=$(date +%s)
  [ "$now" -lt "$DEADLINE" ] || break
  step=$((DEADLINE - now))
  [ "$step" -le "$POLL" ] || step=$POLL
  sleep "$step"
  baton_is_mine || exit 0
  [ ! -e "$STATE/.afk" ] || exit 0
done

# --- fire-time checks ------------------------------------------------------------
baton_is_mine || exit 0
[ ! -e "$STATE/.afk" ] || exit 0
fm_session_lock_owned_by_self "$STATE" || exit 0
keepwarm_enabled || exit 0
now=$(date +%s)
if [ $((now - START)) -ge $((TTL - TTL / 60)) ]; then
  log_event expired "late=$((now - DEADLINE))s"
  exit 0
fi
latest=$(last_activity)
is_uint "$latest" || exit 0
[ "$latest" -le $((START + 2)) ] || exit 0

# The chain record is what bounds the stretch, so a keep-warm whose record
# cannot be written never fires: it could not be capped.
COUNT=$((COUNT + 1))
write_atomic "$CHAIN" "session=$SESSION_ID chain_start=$CHAIN_START fired_at=$now count=$COUNT" \
  || { log_standdown chain-unwritable; exit 0; }
log_event fired "count=$COUNT idle=$((now - CHAIN_START))s interval=${INTERVAL}s"
{
  printf 'firstmate keep-warm - not a wake and no event: this turn only re-reads the prompt cache before its one-hour lifetime ends.\n'
  printf 'If it arrived alone, reply exactly "Captain, shipshape." with no tool calls; anything that arrived with it is handled as usual.\n'
} >&2
exit 2
