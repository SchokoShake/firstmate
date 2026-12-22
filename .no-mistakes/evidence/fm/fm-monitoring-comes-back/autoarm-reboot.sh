#!/usr/bin/env bash
# autoarm-reboot.sh <case> <src>
# Boot 1: a Claude session's Stop hook (bin/fm-claude-stop-autoarm.sh) holds the
# auto-arm lock while it foregrounds the real arm and watcher; then a power cut.
# Boot 2: unrelated programs receive both dead pids; the next turn end runs the
# synchronous guard and the Stop auto-arm hook exactly as .claude/settings.json does.
set -u
LAB=$(cd "$(dirname "$0")/.." && pwd); CASE=$1 SRC=$LAB/$2
H="$LAB/cases/$CASE/home"; D="$LAB/cases/$CASE"
rm -rf "$D"; mkdir -p "$D"; cp -a "$SRC" "$H"; mkdir -p "$H/state"
printf 'project=fixture\n' > "$H/state/task.meta"
export FM_HOME="$H" PATH="$LAB/fakebin:$PATH" FM_POLL=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
HARNESS="$LAB/harness/claude"; export HARNESS
cd "$H" || exit 1
echo "== boot 1 ($2 code): a Claude Stop hook arms the watcher"
unshare --user --map-current-user --pid --fork --mount-proc bash -c '
  printf "{\"session_id\":\"boot1\",\"stop_hook_active\":false}\n" | "$HARNESS" -c "echo \$\$ > state/.lock; bin/fm-claude-stop-autoarm.sh; exit \$?" > "$1/boot1-hook.out" 2>&1 &
  for _ in $(seq 1 100); do [ -s state/.claude-autoarm.lock/pid ] && [ -s state/.watch.lock/pid-identity ] && [ -e state/.last-watcher-beat ] && break; sleep 0.2; done
  sleep 1
  echo "auto-arm hook pid: $(cat state/.claude-autoarm.lock/pid) ($(tr "\0" " " < /proc/$(cat state/.claude-autoarm.lock/pid)/cmdline | sed "s|$PWD/||"))"
  echo "watcher pid: $(cat state/.watch.lock/pid)"
  echo "power cut: SIGKILL every process in boot 1"
' _ "$D"
echo "leftover locks:"
for l in .claude-autoarm.lock .watch.lock; do for f in "$H/state/$l"/pid "$H/state/$l"/pid-start "$H/state/$l"/role; do [ -e "$f" ] && printf '  %s/%s: %s\n' "$l" "$(basename "$f")" "$(cat "$f")"; done; done
A=$(cat "$H/state/.claude-autoarm.lock/pid"); W=$(cat "$H/state/.watch.lock/pid")
echo "== boot 2"
unshare --user --map-current-user --pid --fork --mount-proc bash -c '
  A=$1 W=$2 D=$3
  take() { local p=0; while [ "$p" -lt $(($1 - 1)) ]; do sleep 0 & p=$!; wait "$p"; done; sleep 600 & [ "$!" = "$1" ] || { echo "SETUP: pid $1 not reused (got $!)"; exit 3; }; }
  take "$A"; take "$W"; sleep 0.3
  echo "unrelated programs now hold pid $A ($(tr "\0" " " < /proc/$A/cmdline)) and pid $W ($(tr "\0" " " < /proc/$W/cmdline))"
  echo "-- turn end, synchronous guard: bin/fm-turnend-guard.sh --claude"
  printf "{\"stop_hook_active\":false,\"session_id\":\"boot2\"}" | CLAUDECODE=1 bin/fm-turnend-guard.sh --claude > "$D/guard.out" 2>&1; g=$?
  echo "   exit $g; first lines:"; head -3 "$D/guard.out" | cut -c1-160 | sed "s/^/     /"
  echo "-- turn end, Stop auto-arm hook: bin/fm-claude-stop-autoarm.sh"
  printf "{\"session_id\":\"boot2\",\"stop_hook_active\":false}\n" | timeout 60 "$HARNESS" -c "echo \$\$ > state/.lock; bin/fm-claude-stop-autoarm.sh; exit \$?" > "$D/hook.out" 2>&1; h=$?
  echo "   exit $h; output:"; sed "s/^/     /" "$D/hook.out" | cut -c1-200
  echo "   watcher cycles recorded in state/.watch-cycle-exits.log after boot 2: $(awk -F"\t" "{for(i=1;i<=NF;i++) if(\$i ~ /^lock_before=pid:$W\\|/) n++} END{print n+0}" state/.watch-cycle-exits.log 2>/dev/null) started over the leftover lock of pid $W"
  echo "   state/.claude-autoarm-epoch: $(cat state/.claude-autoarm-epoch 2>/dev/null || echo none)"
  kill -0 "$A" && kill -0 "$W" && echo "   unrelated programs still alive: yes"
  if [ "$g" = 2 ] && [ "$h" = 2 ] && grep -q "check: rearm-resurface" "$D/hook.out"; then echo "RESULT: monitoring came back (guard refused a blind turn end; auto-arm re-armed and rewoke)"; else echo "RESULT: monitoring did NOT come back (guard exit $g, hook exit $h)"; fi
' _ "$A" "$W" "$D"
