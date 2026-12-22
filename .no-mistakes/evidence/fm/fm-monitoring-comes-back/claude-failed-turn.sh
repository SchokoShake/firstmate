#!/usr/bin/env bash
# claude-failed-turn.sh <case> <src>: run inside its own pid namespace (see outer call).
# A real interactive Claude Code session on the product's tracked .claude/settings.json,
# whose every turn ends in a refused API connection (nothing listens on 127.0.0.1:9,
# dummy key, isolated HOME and CLAUDE_CONFIG_DIR, so no model or account is reached).
set -u
LAB=$(cd "$(dirname "$0")/.." && pwd); CASE=$1 SRC=$LAB/$2; D="$LAB/cases/$CASE"
rm -rf "$D"; mkdir -p "$D"; cp -a "$SRC" "$D/project"; P="$D/project"; FMH="$D/fmhome"
mkdir -p "$FMH/state" "$FMH/config" "$D/chome" "$D/claude-config"
printf 'project=fixture\n' > "$FMH/state/task.meta"
# Lab substitution (as in tests/fm-claude-stop-autoarm-live-e2e.test.sh): session start only claims the session lock.
printf '#!/usr/bin/env bash\nexec "$(dirname "$0")/fm-lock.sh" >/dev/null\n' > "$P/bin/fm-sessionstart-run.sh"
KEY=sk-ant-dummy-000000000000000000000000
jq -n --arg key "${KEY: -20}" '{hasCompletedOnboarding: true, theme: "dark", customApiKeyResponses: {approved: [$key], rejected: []}}' > "$D/claude-config/.claude.json"
SOCK="nm-lab-$CASE-$$"; pane() { tmux -L "$SOCK" capture-pane -p -t failed 2>/dev/null; }
echo "registered hook events in this checkout's .claude/settings.json: $(jq -c '.hooks|keys' "$P/.claude/settings.json")"
env -i HOME="$D/chome" PATH="$PATH" TERM=xterm-256color LANG=C.UTF-8 \
  tmux -L "$SOCK" -f /dev/null new-session -d -s failed -x 160 -y 50 -c "$P" \
  env CLAUDE_CONFIG_DIR="$D/claude-config" FM_HOME="$FMH" FM_CLAUDE_TURN_FAILED_DELAY=3 \
  ANTHROPIC_API_KEY="$KEY" ANTHROPIC_BASE_URL=http://127.0.0.1:9 CLAUDE_CODE_MAX_RETRIES=0 \
  DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 claude || { echo "could not start claude"; exit 1; }
for _ in $(seq 1 60); do
  [ ! -s "$FMH/state/.lock" ] || break
  case "$(pane)" in *'❯ Yes, I trust'*) tmux -L "$SOCK" send-keys -t failed Enter ;; *'Yes, I trust'*) tmux -L "$SOCK" send-keys -t failed Down ;; esac
  sleep 0.5
done
echo "session lock claimed by SessionStart: $([ -s "$FMH/state/.lock" ] && echo yes || echo no)"
sleep 3
T0=$(date +%s)
tmux -L "$SOCK" send-keys -t failed -l 'say ahoy'; sleep 1; tmux -L "$SOCK" send-keys -t failed Enter
echo "-- prompt sent at t=0; waiting for a watcher to come up"
up=0
for _ in $(seq 1 40); do
  w=$(cat "$FMH/state/.watch.lock/pid" 2>/dev/null)
  if [ -n "$w" ] && kill -0 "$w" 2>/dev/null && [ -e "$FMH/state/.last-watcher-beat" ]; then up=1; break; fi
  sleep 0.5
done
echo "watcher up after the failed turn: $([ $up = 1 ] && echo "yes, pid $w at t=$(( $(date +%s) - T0 ))s" || echo no)"
echo "process chain that armed it:"
ps -eo pid,ppid,args | grep -E 'fm-claude-stop-autoarm|fm-watch-arm|fm-watch.sh|^ *[0-9]+ +[0-9]+ claude$' | grep -v grep | sed -E "s|/[^ ]*/cases/$CASE/project/||g" | sed 's/^/  /'
echo "-- screen after the failed turn:"; pane | grep -v '^\s*$' | tail -12 | sed 's/^/  | /'
if [ "$up" = 1 ]; then
  echo "-- a supervision event arrives while the API is still down"
  FM_STATE_OVERRIDE="$FMH/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_wake_append signal lab-wake "signal: lab event while the API is down"' _ "$P"
  echo "   event queued at t=$(( $(date +%s) - T0 ))s"
  for _ in $(seq 1 60); do c=$(grep -c . "$FMH/state/.watch-cycle-exits.log" 2>/dev/null); [ "${c:-0}" -ge 3 ] && break; sleep 0.5; done
  echo "watcher cycles (state/.watch-cycle-exits.log): started_at relative to t=0, reason"
  awk -F'\t' -v t0="$T0" '{s="";r="";for(i=1;i<=NF;i++){if($i~/^started_at=/){split($i,a,"=");s=a[2]-t0} if($i~/^reason=/)r=$i} print "  cycle " NR ": started t=" s "s " r}' "$FMH/state/.watch-cycle-exits.log"
  echo "auto-arm epoch: $(cat "$FMH/state/.claude-autoarm-epoch" 2>/dev/null)"
  echo "-- screen after the rewakes:"; pane | grep -v '^\s*$' | tail -14 | sed 's/^/  | /'
fi
n=$(grep -c . "$FMH/state/.watch-cycle-exits.log" 2>/dev/null); n=${n:-0}
if [ "$up" = 1 ] && [ "$n" -ge 2 ]; then echo "RESULT: monitoring came back after API-error turns ($n watcher cycles armed by StopFailure firings)"; else echo "RESULT: monitoring did NOT come back after the API-error turn (watcher up: $up, cycles: $n)"; fi
tmux -L "$SOCK" kill-server 2>/dev/null
