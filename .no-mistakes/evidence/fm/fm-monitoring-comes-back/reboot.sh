#!/usr/bin/env bash
# reboot.sh <case> <boot1-src> <boot2-src> [migrate]
# Boot 1: a real watcher armed with bin/fm-watch-arm.sh in its own pid namespace,
# then the namespace is torn down with SIGKILL (power cut: no cleanup runs).
# Boot 2: a fresh pid namespace, where an unrelated program is started until it
# receives the dead watcher's pid number, then the operator re-arms.
set -u
LAB=$(cd "$(dirname "$0")/.." && pwd)
CASE=$1 SRC1=$LAB/$2 SRC2=$LAB/$3 MIGRATE=${4:-}
H="$LAB/cases/$CASE/home"
rm -rf "$LAB/cases/$CASE"; mkdir -p "$LAB/cases/$CASE"
cp -a "$SRC1" "$H"; mkdir -p "$H/state"
export FM_HOME="$H" PATH="$LAB/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
cd "$H" || exit 1
echo "== boot 1 ($(git -C "$SRC1" log -1 --format=%s | cut -c1-60) code: $(basename "$SRC1"))"
unshare --user --map-current-user --pid --fork --mount-proc bash -c '
  bin/fm-watch-arm.sh > "$1/boot1-arm.out" 2>&1 &
  for _ in $(seq 1 100); do grep -q "^watcher: started" "$1/boot1-arm.out" 2>/dev/null && break; sleep 0.2; done
  cat "$1/boot1-arm.out"
  echo "watcher pid in boot 1: $(cat state/.watch.lock/pid)  cmdline: $(tr "\0" " " < /proc/$(cat state/.watch.lock/pid)/cmdline)"
  echo "power cut: SIGKILL every process in boot 1"
' _ "$LAB/cases/$CASE"
echo "leftover state/.watch.lock after the power cut:"
for f in "$H"/state/.watch.lock/*; do printf '  %s: %s\n' "$(basename "$f")" "$(cut -c1-80 "$f")"; done
N=$(cat "$H/state/.watch.lock/pid")
if [ "$SRC2" != "$SRC1" ]; then
  echo "== upgrade the checkout in place to $(basename "$SRC2") before boot 2"
  rm -rf "$H/bin" "$H/.claude"; cp -a "$SRC2/bin" "$SRC2/.claude" "$H/"
fi
if [ "$MIGRATE" = migrate ]; then
  rm -f "$H/state/.pr-check-migration-scan-v1" "$H/state/.pr-check-migration-v1"
  echo "PR-check migration markers removed: the migration runs before the watcher claims its lock"
fi
echo "== boot 2"
unshare --user --map-current-user --pid --fork --mount-proc bash -c '
  N=$1 D=$2 MIGRATE=$3
  p=0; while [ "$p" -lt $((N - 1)) ]; do sleep 0 & p=$!; wait "$p"; done
  sleep 600 & other=$!
  [ "$other" = "$N" ] || { echo "SETUP: could not reuse pid $N (got $other)"; exit 3; }
  echo "unrelated program now holds pid $N: $(tr "\0" " " < /proc/$N/cmdline)"
  if [ "$MIGRATE" = migrate ]; then
    bin/fm-pr-check-migrate.sh --checks-safe; echo "fm-pr-check-migrate.sh --checks-safe exit=$?"
  fi
  bin/fm-watch-arm.sh > "$D/boot2-arm.out" 2>&1 & arm=$!
  for _ in $(seq 1 150); do grep -q "^watcher: \(started\|attached\|FAILED\)" "$D/boot2-arm.out" 2>/dev/null && break; kill -0 $arm 2>/dev/null || break; sleep 0.2; done
  echo "first bin/fm-watch-arm.sh after the reboot said:"; sed "s/^/  /" "$D/boot2-arm.out"
  kill -0 $arm 2>/dev/null && echo "  (arm still running)" || { wait $arm; echo "  arm exited $?"; }
  echo "watcher cycle ledger (state/.watch-cycle-exits.log), key fields:"
  awk -F"\t" "{o=\"\"; for(i=1;i<=NF;i++) if(\$i ~ /^(watcher_pid|origin|reason|exit_code)=/) o=o \" \" \$i; else if(\$i ~ /^lock_before=/){split(\$i,a,\"|\"); o=o \" \" a[1]} print \" \" o}" state/.watch-cycle-exits.log 2>/dev/null
  [ -s state/.watch-cycle-exits.log ] || echo "  (no watcher cycle was recorded)"
  # The operator handles the surfaced wake and re-arms, as on any wake.
  bin/fm-wake-drain.sh > "$D/drain.out" 2> "$D/drain.err"
  ack=$(sed -n "s|^WAKE_ACK_REQUIRED:.* run \\(bin/fm-wake-drain.sh --ack-through .*\\)$|\\1|p" "$D/drain.err")
  echo "operator drained the wake ($(head -1 "$D/drain.out")) and ran: ${ack:-<no ack required>}"
  [ -z "$ack" ] || eval "$ack" >/dev/null 2>&1
  bin/fm-watch-arm.sh > "$D/boot2-rearm.out" 2>&1 & rearm=$!
  for _ in $(seq 1 150); do grep -q "^watcher: \(started\|attached\|FAILED\)" "$D/boot2-rearm.out" 2>/dev/null && break; kill -0 $rearm 2>/dev/null || break; sleep 0.2; done
  sleep 2
  echo "re-arm after handling that wake said:"; sed "s/^/  /" "$D/boot2-rearm.out"
  kill -0 $rearm 2>/dev/null && echo "  (arm still running: watching)" || { wait $rearm; echo "  arm exited $?"; }
  lp=$(cat state/.watch.lock/pid 2>/dev/null)
  echo "state/.watch.lock/pid now: ${lp:-none} ($(tr "\0" " " < /proc/${lp:-0}/cmdline 2>/dev/null | sed "s|$PWD/||"))"
  kill -0 "$N" 2>/dev/null && echo "unrelated program pid $N still alive: yes" || echo "unrelated program pid $N still alive: NO"
  if grep -q "^watcher: started" "$D/boot2-rearm.out" && kill -0 $rearm 2>/dev/null && [ -n "$lp" ] && [ "$lp" != "$N" ] && kill -0 "$N" 2>/dev/null; then echo "RESULT: monitoring came back"; else echo "RESULT: monitoring did NOT come back"; fi
' _ "$N" "$LAB/cases/$CASE" "$MIGRATE"
