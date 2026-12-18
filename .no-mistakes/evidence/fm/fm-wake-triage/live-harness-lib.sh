# Live harness for firstmate watcher triage: private tmux server + disposable state.
R={run-worktree}
T=${T:?}
export FM_HOME=$T/home FM_STATE_OVERRIDE=$T/home/state TMUX_TMPDIR=$T/tmux
unset TMUX TMUX_PANE FM_ROOT_OVERRIDE
mkdir -p "$T/bin" "$FM_STATE_OVERRIDE" "$TMUX_TMPDIR"
ln -sf ~/.local/bin/jq "$T/bin/jq"
export PATH=$T/bin:/usr/local/bin:/usr/bin:/bin
S=$FM_STATE_OVERRIDE
SESS=fmlive
log() { printf '\n### %s\n' "$*"; }
new_window() { # <task> [harness]
  local task=$1 h=${2:-grok}
  if ! tmux has-session -t $SESS 2>/dev/null; then
    tmux new-session -d -s $SESS -n "fm-$task" -x 150 -y 30 "env PS1='crew\$ ' bash --norc --noprofile"
  else
    tmux new-window -d -t $SESS -n "fm-$task" "env PS1='crew\$ ' bash --norc --noprofile"
  fi
  git init -q "$T/wt-$task" && git -C "$T/wt-$task" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  printf 'window=%s\nkind=ship\nharness=%s\nbackend=tmux\nworktree=%s\nbranch=fm/%s\nmode=delivery\n' \
    "$SESS:fm-$task" "$h" "$T/wt-$task" "$task" > "$S/$task.meta"
}
pane_show() { # <task> <text>
  tmux send-keys -t "$SESS:fm-$1" "clear; printf '%b\\n' '$2'" Enter
}
start_watch() { # extra env assignments
  : > "$T/watch.out"
  env "$@" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    bash "$R/bin/fm-watch.sh" > "$T/watch.out" 2> "$T/watch.err" &
  WPID=$!
  echo "watcher started pid=$WPID"
}
wait_exit() { # <secs>: 0 if the watcher exited within secs
  local i=0 lim=$(( $1 * 10 ))
  while [ $i -lt $lim ]; do
    if ! kill -0 "$WPID" 2>/dev/null; then wait "$WPID"; echo "watcher EXITED (rc=$?) stdout: $(cat "$T/watch.out")"; return 0; fi
    sleep 0.1; i=$((i+1))
  done
  echo "watcher STILL RUNNING after ${1}s (no wake)"; return 1
}
stop_watch() { kill "$WPID" 2>/dev/null; wait "$WPID" 2>/dev/null; echo "watcher stopped by harness"; }
handle() { # run the one-call handler; ack if it asks
  local rc ack
  bash "$R/bin/fm-wake-handle.sh" > "$T/h.out" 2> "$T/h.err"; rc=$?
  echo "--- fm-wake-handle.sh (rc=$rc) stdout:"; cat "$T/h.out"
  echo "--- stderr:"; cat "$T/h.err"
  ack=$(grep '^WAKE_ACK_REQUIRED:' "$T/h.err" | sed -n 's/.*\(--ack-through [0-9]* --recovery-generation [A-Za-z0-9._-]*\)$/\1/p' | tail -1)
  if [ -n "$ack" ]; then echo "--- turn handled; running ack: fm-wake-drain.sh $ack"; bash "$R/bin/fm-wake-drain.sh" $ack 2>&1 | tail -3; fi
}
queue_count() { ls "$S"/wake-queue* "$S"/.wake-queue* 2>/dev/null | head -3; }
triage_tail() { echo "--- .watch-triage.log (tail):"; tail -n "${1:-5}" "$S/.watch-triage.log" 2>/dev/null; }
crew() { bash "$R/bin/fm-crew-state.sh" "$1"; }
