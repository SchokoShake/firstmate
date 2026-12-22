#!/usr/bin/env bash
# Drive the real bin/fm-supervise-daemon.sh of one checkout against a private
# tmux server whose supervisor pane runs screen.sh.
# usage: run.sh <checkout-root> <label> <scenario>
#   scenario: echo | turn | codex | sigterm
set -u
CO=$1 LABEL=$2 SCEN=$3
HERE=$(cd "$(dirname "$0")" && pwd)
DAEMON="$CO/bin/fm-supervise-daemon.sh"
REAL_TMUX=$(command -v tmux)
SOCKET="fmval-$$"
LAB=$(mktemp -d /tmp/fmval-lab.XXXXXX)
STATE="$LAB/state"; mkdir -p "$STATE"
SUB="$LAB/submitted.log"; : > "$SUB"
STOP="$LAB/turn-ended"
DPID=
unset FM_HOME
say() { printf '[%s +%ss] %s\n' "$LABEL" "$(( $(date +%s) - T0 ))" "$*"; }
cleanup() {
  [ -n "$DPID" ] && { kill "$DPID" 2>/dev/null; wait "$DPID" 2>/dev/null; }
  "$REAL_TMUX" -L "$SOCKET" kill-server 2>/dev/null
  rm -rf "$LAB"
}
trap cleanup EXIT
T0=$(date +%s)

mkdir -p "$LAB/shim"
cat > "$LAB/shim/tmux" <<SHIM
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SHIM
chmod +x "$LAB/shim/tmux"

case "$SCEN" in
  echo) MODE=claude-echo HARNESS=claude ;;
  turn|sigterm) MODE=claude-turn HARNESS=claude ;;
  codex) MODE=codex-still HARNESS=codex ;;
esac
"$REAL_TMUX" -L "$SOCKET" new-session -d -s supervisor -x 120 -y 40 \
  "bash '$HERE/screen.sh' $MODE '$SUB' '$STOP'"
PANE=$("$REAL_TMUX" -L "$SOCKET" display-message -p -t supervisor '#{pane_id}')
"$REAL_TMUX" -L "$SOCKET" new-window -d -n fm-fake-c1 -t supervisor
sleep 1

# shellcheck source=/dev/null
. "$DAEMON"
afk_enter "$STATE"
PATH="$LAB/shim:$PATH" FM_STATE_OVERRIDE="$STATE" FM_SUPERVISOR_TARGET="$PANE" \
  FM_SUPERVISOR_BACKEND=tmux FM_DAEMON_PRIMARY_HARNESS=$HARNESS \
  FM_ESCALATE_BATCH_SECS=0 FM_HOUSEKEEPING_TICK=1 FM_POLL=1 FM_SIGNAL_GRACE=1 \
  FM_HEARTBEAT=999999 FM_CHECK_INTERVAL=999999 FM_INJECT_CONFIRM_SLEEP=0.3 \
  FM_INJECT_CONFIRM_RETRIES=5 FM_STALE_ESCALATE_SECS=999999 \
  nohup "$DAEMON" >"$LAB/daemon.out" 2>"$LAB/daemon.err" &
DPID=$!
for _ in $(seq 30); do [ -f "$STATE/.supervise-daemon.pid" ] && break; sleep 0.2; done
[ -f "$STATE/.supervise-daemon.pid" ] || { say "daemon did not start"; cat "$LAB/daemon.err"; exit 2; }
say "daemon pid $DPID up (primary harness=$HARNESS, screen=$MODE)"

show_screen() {
  say "supervisor screen:"
  "$REAL_TMUX" -L "$SOCKET" capture-pane -p -t "$PANE" | grep -v '^[[:space:]]*$' | sed 's/^/    | /'
}
delivered() { grep -q 'injection$' "$SUB"; }
wait_delivered() {  # <secs>
  local i=0
  while [ "$i" -lt "$1" ]; do delivered && return 0; sleep 1; i=$((i + 1)); done
  return 1
}
log_tail() {
  say "daemon log (inject lines, counted):"
  grep -E 'inject' "$STATE/.supervise-daemon.log" 2>/dev/null | sed -E 's/^\[[^]]*\] //' | sort | uniq -c | sed 's/^/    /'
}

echo "done: PR https://example.test/pr/100" > "$STATE/fake-c1.status"
say "worker status written: done: PR https://example.test/pr/100"
RC=0
case "$SCEN" in
  echo)
    show_screen
    if wait_delivered 25; then say "RESULT delivered: $(cut -f2 "$SUB" | head -1 | cut -c1-90)"
    else say "RESULT held back for 25s"; RC=1; fi
    log_tail; show_screen ;;
  codex)
    show_screen
    if wait_delivered 15; then say "RESULT delivered (busy codex footer ignored)"; RC=1
    else say "RESULT held back for 15s"; fi
    log_tail
    # Time one busy check against the real pane (no Claude recheck expected).
    s=$(date +%s%N)
    if PATH="$LAB/shim:$PATH" FM_DAEMON_PRIMARY_HARNESS=codex pane_is_busy "$PANE" tmux; then v=busy; else v=idle; fi
    say "direct pane_is_busy on the codex pane: $v in $(( ($(date +%s%N) - s) / 1000000 ))ms" ;;
  turn)
    show_screen
    if wait_delivered 15; then say "RESULT(phase 1) delivered INTO a running turn"; RC=1
    else say "RESULT(phase 1) held back for 15s while firstmate's own turn runs"; fi
    log_tail
    touch "$STOP"; say "firstmate's turn ends; idle screen keeps the worker's frozen timer"
    sleep 1; show_screen
    if wait_delivered 25; then say "RESULT(phase 2) delivered after the turn ended: $(cut -f2 "$SUB" | head -1 | cut -c1-90)"
    else say "RESULT(phase 2) held back for 25s after the turn ended"; RC=1; fi
    log_tail ;;
  sigterm)
    sleep 6
    grep -q 'pane busy' "$STATE/.supervise-daemon.log" && say "daemon is deferring on the busy pane"
    s=$(date +%s%N); kill -TERM "$DPID"
    wait "$DPID"; ec=$?
    say "RESULT daemon exited (status $ec) $(( ($(date +%s%N) - s) / 1000000 ))ms after SIGTERM"
    DPID= ;;
esac
say "submissions logged by the supervisor pane: $(wc -l < "$SUB")"
exit $RC
