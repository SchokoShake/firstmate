#!/usr/bin/env bash
# failed-turn-wait.sh <case> <src>: run inside its own pid namespace.
set -u
LAB=$(cd "$(dirname "$0")/.." && pwd); CASE=$1 SRC=$LAB/$2; D="$LAB/cases/$CASE"
export PATH="$LAB/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 HARNESS="$LAB/harness/claude"
setup() { rm -rf "$D/$1"; mkdir -p "$D/$1"; cp -a "$SRC" "$D/$1/home"; H="$D/$1/home"; mkdir -p "$H/state"; printf 'project=fixture\n' > "$H/state/task.meta"
  printf '%s\n' fm-pr-check-migration-scan-v1 > "$H/state/.pr-check-migration-scan-v1"; printf '%s\n' fm-pr-check-migration-v1 > "$H/state/.pr-check-migration-v1"; chmod 0600 "$H/state/.pr-check-migration-"*; export FM_HOME="$H"; cd "$H" || exit 1; }
PAYLOAD_FAIL='{"session_id":"s","hook_event_name":"StopFailure","error":"unknown"}'
PAYLOAD_STOP='{"session_id":"s","stop_hook_active":false}'
HOOK_FAILED=$(jq -r '.hooks.StopFailure[0].hooks[0].command' "$SRC/.claude/settings.json")
HOOK_STOP=$(jq -r '.hooks.Stop[] | .hooks[] | select(.asyncRewake == true) | .command | select(test("fm-claude-stop-autoarm"))' "$SRC/.claude/settings.json")
echo "StopFailure entry: $HOOK_FAILED"
echo "Stop auto-arm entry: $HOOK_STOP"
export CLAUDE_PROJECT_DIR HOOK_FAILED HOOK_STOP PAYLOAD_FAIL PAYLOAD_STOP

echo "== W1: a normal Stop arms while a failed turn's firing is still waiting"
setup w1; CLAUDE_PROJECT_DIR=$H; T0=$(date +%s); export T0
"$HARNESS" -c '
  echo $$ > state/.lock
  ( printf "%s\n" "$PAYLOAD_FAIL" | FM_CLAUDE_TURN_FAILED_DELAY=4 bash -c "$HOOK_FAILED" > ../failed.out 2>&1; echo "failed-turn firing exit $? at t=$(( $(date +%s) - T0 ))s" ) &
  sleep 1
  ( printf "%s\n" "$PAYLOAD_STOP" | bash -c "$HOOK_STOP" > ../stop.out 2>&1; echo "normal Stop firing exit $? at t=$(( $(date +%s) - T0 ))s" ) &
  sleep 6
  echo "at t=$(( $(date +%s) - T0 ))s: arm processes running: $(ps -eo args | grep -c "^bash .*bin/fm-watch-arm.sh$")  epoch: $(cat state/.claude-autoarm-epoch)"
  echo "  failed-turn firing output: [$(cat ../failed.out)]"
  FM_STATE_OVERRIDE=state bash -c ". bin/fm-wake-lib.sh; fm_wake_append signal lab \"signal: lab event\""
  wait
  echo "  normal Stop firing rewake banner: $(grep -E "^(signal|check|stale):" ../stop.out | head -2 | paste -sd" ")"
  exit 0'
echo "  watcher cycles recorded: $(grep -c . state/.watch-cycle-exits.log)"

echo "== W2: default wait with no FM_CLAUDE_TURN_FAILED_DELAY set"
setup w2; CLAUDE_PROJECT_DIR=$H
"$HARNESS" -c '
  echo $$ > state/.lock
  printf "%s\n" "$PAYLOAD_FAIL" | env -u FM_CLAUDE_TURN_FAILED_DELAY bash -c "$HOOK_FAILED" > ../failed.out 2>&1 &
  hook=$!
  sleep 3
  echo "  3s after the failed turn: process tree under the hook:"
  ps -eo pid,ppid,args | awk -v h="$hook" "\$1==h || \$2==h" | sed -E "s|/[^ ]*/home/||g; s/^/    /"
  echo "  arm processes: $(ps -eo args | grep -c "^bash .*bin/fm-watch-arm.sh$")  epoch file: $([ -e state/.claude-autoarm-epoch ] && cat state/.claude-autoarm-epoch || echo none)  auto-arm lock: $([ -e state/.claude-autoarm.lock ] && echo held || echo none)"
  kill "$hook"; exit 0'
