#!/usr/bin/env bash
# live-holder.sh <src>: a lock whose holder is genuinely still alive is never taken.
set -u
LAB=$(cd "$(dirname "$0")/.." && pwd); SRC=$LAB/$1
export PATH="$LAB/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
new_home() { rm -rf "$LAB/cases/$1"; mkdir -p "$LAB/cases/$1"; cp -a "$SRC" "$LAB/cases/$1/home"; mkdir -p "$LAB/cases/$1/home/state"; echo "$LAB/cases/$1/home"; }
# Completed PR-check migration (as on a home that already ran it), so the watcher's own lock claim decides.
migrated() { printf '%s\n' fm-pr-check-migration-scan-v1 > state/.pr-check-migration-scan-v1; printf '%s\n' fm-pr-check-migration-v1 > state/.pr-check-migration-v1; chmod 0600 state/.pr-check-migration-scan-v1 state/.pr-check-migration-v1; }
verdict() { # <home> <holder>
  local lp; lp=$(cat "$1/state/.watch.lock/pid" 2>/dev/null)
  if [ "$lp" = "$2" ] && kill -0 "$2" 2>/dev/null; then echo "  RESULT: lock still held by live pid $2 (not taken)"; else echo "  RESULT: lock TAKEN (now ${lp:-none})"; fi
}

echo "== A1: a running watcher, then a second arm and a second watcher start"
H=$(new_home a1); cd "$H" || exit 1; export FM_HOME=$H
bin/fm-watch-arm.sh > ../arm1.out 2>&1 & arm1=$!
for _ in $(seq 1 100); do grep -q '^watcher: started' ../arm1.out && break; sleep 0.2; done
W=$(cat state/.watch.lock/pid); echo "  first arm: $(head -1 ../arm1.out); lock pid-start: $(cat state/.watch.lock/pid-start)"
timeout 20 bin/fm-watch-arm.sh > ../arm2.out 2>&1 & arm2=$!
for _ in $(seq 1 50); do grep -q '^watcher: \(started\|attached\|FAILED\)' ../arm2.out && break; sleep 0.2; done
echo "  second arm: $(grep '^watcher:' ../arm2.out | head -1)"
timeout 10 bin/fm-watch.sh > ../watch2.out 2>&1; echo "  direct second bin/fm-watch.sh (exit $?): $(head -1 ../watch2.out)"
verdict "$H" "$W"
kill "$arm2" 2>/dev/null; wait "$arm2" 2>/dev/null
kill "$W" 2>/dev/null; wait "$arm1" 2>/dev/null

echo "== A2: lock from before this change (pid-identity only) whose live holder has since exec'd another command"
H=$(new_home a2); cd "$H" || exit 1; export FM_HOME=$H; migrated
mkdir state/.watch.lock
bash -c '. bin/fm-wake-lib.sh; echo $$ > state/.watch.lock/pid; fm_pid_identity $$ > state/.watch.lock/pid-identity; exec sleep 600' & P=$!
sleep 1
printf '%s\n' "$H" > state/.watch.lock/fm-home; printf '%s\n' "$H/bin/fm-watch.sh" > state/.watch.lock/watcher-path
echo "  holder $P now runs: $(tr '\0' ' ' < /proc/$P/cmdline); recorded identity: $(cut -c1-60 state/.watch.lock/pid-identity)...; pid-start file: $([ -e state/.watch.lock/pid-start ] && echo present || echo absent)"
timeout 10 bin/fm-watch.sh > ../watch.out 2>&1; echo "  bin/fm-watch.sh exit $?: $(head -1 ../watch.out)"
verdict "$H" "$P"; kill "$P"; wait "$P" 2>/dev/null

echo "== A3: live pid with no start-time evidence at all (pid only)"
H=$(new_home a3); cd "$H" || exit 1; export FM_HOME=$H; migrated
sleep 600 & P=$!; mkdir state/.watch.lock; echo "$P" > state/.watch.lock/pid
timeout 10 bin/fm-watch.sh > ../watch.out 2>&1; echo "  bin/fm-watch.sh exit $?: $(head -1 ../watch.out)"
verdict "$H" "$P"

echo "== A4: live pid whose pid-start file is unreadable"
H=$(new_home a4); cd "$H" || exit 1; export FM_HOME=$H; migrated
mkdir state/.watch.lock; echo "$P" > state/.watch.lock/pid; echo 'linux-starttime=1' > state/.watch.lock/pid-start; chmod 000 state/.watch.lock/pid-start
timeout 10 bin/fm-watch.sh > ../watch.out 2>&1; echo "  bin/fm-watch.sh exit $?: $(head -1 ../watch.out)"
verdict "$H" "$P"; chmod 600 state/.watch.lock/pid-start; kill "$P"; wait "$P" 2>/dev/null
