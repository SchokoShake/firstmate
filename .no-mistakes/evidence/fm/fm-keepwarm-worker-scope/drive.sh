#!/usr/bin/env bash
# drive.sh <source repo> <commit> <tag>: drives one commit's firstmate through the
# whole life of a pool slot with real Claude sessions and reports what each got.
set -u
LABDIR=$(cd "$(dirname "$0")" && pwd); . "$LABDIR/lab-lib.sh"
SRC=$1 COMMIT=$2 T=$3
W0=kw$T-old W1=kw$T-worker W2=kw$T-worker2 M1=kw$T-mate M2=kw$T-newmate C1=kw$T-child
finish() { lab_down; sleep 3; rm -rf /tmp/fm-kw"$T"-*; [ "${KEEP:-0}" = 1 ] || rm -rf "$LAB"; }
trap finish EXIT
say() { printf '\n=== %s\n' "$*"; }
res() { printf 'RESULT %-58s %s\n' "$1" "$2"; }
run() { printf '$ %s\n' "$*" | sed "s#$LAB#<lab>#g"; lab "$@" 2>&1 | sed "s#$LAB#<lab>#g"; local rc=${PIPESTATUS[0]}; echo "[exit $rc]"; return "$rc"; }
wait_for() { local n=$1; shift; while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 1; n=$((n-1)); done; return 1; }
named() { jq -r --arg c "$1" --arg w "$2" 'select(.cwd==$c and .kind=="watcher wake" and (.reason|join(" ")|contains($w)))|.t' "$LAB/api.jsonl" | wc -l; }
ge() { [ "$(turns "$1" "$2")" -ge "$3" ]; }
marker() { if [ -f "$1/.fm-secondmate-home" ]; then cat "$1/.fm-secondmate-home"; else echo absent; fi; }
brief() { mkdir -p "$1/data/$2"; printf 'Reply READY and wait.\n' > "$1/data/$2/brief.md"; }
say_to() { lab tmux send-keys -t "$1" -l "$2"; sleep 1; lab tmux send-keys -t "$1" Enter; }
snap() { ( cd "$1" && find data state config projects .fm-secondmate-parent -type f 2>/dev/null | LC_ALL=C sort | xargs -d '\n' sha256sum ); }
shot() { lab tmux capture-pane -p -t "$1" -S -120 | grep -v '^ *$' | tail -"${2:-25}"; }

lab_up "$SRC" "$COMMIT" "$(mktemp -d /tmp/fmkw.XXXX)"
echo "firstmate commit: $(git -C "$FM" rev-parse HEAD)"
echo "claude: $(lab claude --version)   treehouse: $(lab treehouse --version)   $(lab tmux -V)"

say "1. A worker uses a fresh slot; the pool then takes the slot back while its record stays behind"
brief "$FM" "$W0"
run bin/fm-spawn.sh "$W0" "$FM" --mode direct-PR --yolo off
SLOT=$(sed -n 's/^worktree=//p' "$FM/state/$W0.meta")
run env FM_HOME="$FM" bin/fm-control.sh "$W0" exit
run treehouse return --force "$SLOT"

say "2. A secondmate is seeded into that slot, seeded again in place, and launched"
run env FM_SECONDMATE_CHARTER="charter of the mate" FM_SECONDMATE_SCOPE="scope of the mate" bin/fm-home-seed.sh "$M1" - alpha
MH=$(sed -n 's/.*home: \([^;)]*\).*/\1/p' "$FM/data/secondmates.md" | head -1)
[ "$MH" = "$SLOT" ] && res "secondmate home is the slot the worker used" yes || res "secondmate home is the slot the worker used" "no ($MH)"
run bin/fm-home-seed.sh "$M1" "$SLOT" alpha && res "re-seeding a live home in place" accepted || res "re-seeding a live home in place" REFUSED
run bin/fm-spawn.sh "$M1" --secondmate
wait_for 40 ge "$SLOT" "keep-warm notice" 3
res "live secondmate: marker after spawn" "$(marker "$SLOT")"
res "live secondmate: keep-warm turns delivered" "$(turns "$SLOT" "keep-warm notice")"

say "3. The stale worker record tries to relaunch into the live secondmate's home"
lab tmux has-session -t "firstmate:fm-$W0" 2>/dev/null || true
lab tmux list-windows -t firstmate -F '#{window_name}' | grep -qx "fm-$W0" || lab tmux new-window -d -t firstmate: -n "fm-$W0" -c "$SLOT"
run bin/fm-spawn.sh "$W0" --relaunch; res "stale record: spawn --relaunch exit" "$?"
run env FM_HOME="$FM" bin/fm-control.sh "$W0" revive; res "stale record: revive exit" "$?"
res "live secondmate: marker after the refused relaunch" "$(marker "$SLOT")"
lab tmux kill-window -t "firstmate:fm-$W0" 2>/dev/null
run bin/fm-teardown.sh "$W0" --retire-record

say "4. The live secondmate is relaunched, then supervises a child of its own"
old=$(cat "$SLOT/state/.lock"); before=$(turns "$SLOT" "keep-warm notice")
run env FM_HOME="$FM" bin/fm-control.sh "$M1" relaunch
wait_for 40 ge "$SLOT" "keep-warm notice" $((before+3))
res "live secondmate: marker after relaunch" "$(marker "$SLOT")"
res "live secondmate: new session holds the lock" "$([ "$(cat "$SLOT/state/.lock")" != "$old" ] && echo yes || echo no)"
res "live secondmate: keep-warm turns since relaunch" "$(( $(turns "$SLOT" "keep-warm notice") - before ))"
brief "$SLOT" "$C1"
printf '$ (from the secondmate home) bin/fm-spawn.sh %s projects/alpha --mode direct-PR --yolo off\n' "$C1"
( cd "$SLOT" && env -i "${ENVV[@]}" FM_HOME="$SLOT" FM_SPAWN_NO_GUARD=1 bin/fm-spawn.sh "$C1" "$SLOT/projects/alpha" --mode direct-PR --yolo off 2>&1 | sed "s#$LAB#<lab>#g" )
say_to "firstmate:fm-$M1" "a child is in flight"
wait_for 20 grep -q . "$SLOT/state/.claude-autoarm-epoch" 2>/dev/null
printf 'done: child finished\n' >> "$SLOT/state/$C1.status"
wait_for 60 ge "$SLOT" "watcher wake" 1
res "live secondmate: auto-arm watcher wakes delivered" "$(turns "$SLOT" "watcher wake")"
( cd "$SLOT" && env -i "${ENVV[@]}" FM_HOME="$SLOT" bin/fm-teardown.sh "$C1" --force 2>&1 | tail -3 | sed "s#$LAB#<lab>#g" )

say "5. The secondmate is retired; its home goes back to the pool"
printf 'work queued for the retired mate\n' > "$SLOT/data/backlog.md"
run bin/fm-teardown.sh "$M1" || run bin/fm-teardown.sh "$M1" --force
res "retired home: marker left in the pool slot" "$(marker "$SLOT")"
lab treehouse status 2>&1 | sed "s#$LAB#<lab>#g"

say "6. The primary session starts, idles, and gets keep-warm turns"
lab tmux new-session -d -s primary -c "$FM" "claude --dangerously-skip-permissions 'take the helm'"
wait_for 40 ge "$FM" "keep-warm notice" 3
res "primary: keep-warm turns delivered" "$(turns "$FM" "keep-warm notice")"

say "7. A worker is launched into the retired home's slot, finishes, and sits idle for 30s"
brief "$FM" "$W1"; snap "$SLOT" > "$LAB/before"
api0=$(wc -l < "$LAB/api.jsonl")
run bin/fm-spawn.sh "$W1" "$FM" --mode direct-PR --yolo off
res "worker landed in the retired home's slot" "$([ "$(sed -n 's/^worktree=//p' "$FM/state/$W1.meta")" = "$SLOT" ] && echo yes || echo no)"
res "worker slot: marker after launch" "$(marker "$SLOT")"
say_to primary "a worker is in flight"
ends=0 last=
for _ in $(seq 1 150); do
  now=$(stat -c %y "$FM/state/$W1.turn-ended" 2>/dev/null)
  [ "$now" = "$last" ] || { ends=$((ends+1)); last=$now; }
  sleep 0.2
done
kw() { tail -n +$((api0+1)) "$LAB/api.jsonl" | jq -r --arg c "$1" --arg k "$2" 'select(.cwd==$c and .kind==$k and .tools>0)|.t' | wc -l; }
res "worker: real prompt turns" "$(kw "$SLOT" prompt)"
res "worker: keep-warm turns while idle" "$(kw "$SLOT" "keep-warm notice")"
res "worker: turn-end signals sent to the primary" "$ends"
res "worker: holds the retired home's session lock" "$([ -s "$SLOT/state/.lock" ] && lab ps -o args= -p "$(cat "$SLOT/state/.lock")" 2>/dev/null | grep -q "fm-$W1" && echo yes || echo no)"
res "primary: auto-arm outcome record" "$(sed 's/ owner_pid=[0-9]*//; s/ updated_at.*//' "$FM/state/.claude-autoarm-epoch" 2>/dev/null || echo none)"
wait_for 45 ge "$FM" "watcher wake" 1
res "primary: watcher wakes delivered in all" "$(turns "$FM" "watcher wake")"
res "primary: watcher wakes that name the idle worker" "$(named "$FM" "$W1")"
jq -r --arg c "$FM" 'select(.cwd==$c and .kind=="watcher wake")|"  primary woken "+.t+"  "+(.reason|join(" | "))' "$LAB/api.jsonl" | sed "s#$LAB#<lab>#g"
echo "--- worker pane"; shot "firstmate:fm-$W1" 24 | sed "s#$LAB#<lab>#g"
shot "firstmate:fm-$W1" 24 > "$LABDIR/pane-worker-$T.txt"; sed -i "s#$LAB#<lab>#g" "$LABDIR/pane-worker-$T.txt"
lab tmux capture-pane -e -p -t "firstmate:fm-$W1" > "$LABDIR/pane-worker-$T.ansi"; sed -i "s#$LAB#<lab>#g" "$LABDIR/pane-worker-$T.ansi"
snap "$SLOT" > "$LAB/after"
res "leftover data/config/projects/parent record changed" "$(diff <(grep -v '  state/' "$LAB/before") <(grep -v '  state/' "$LAB/after") | grep -c '^[<>]')"
res "leftover state/ files changed or added" "$(diff <(grep '  state/' "$LAB/before") <(grep '  state/' "$LAB/after") | grep '^[<>]' | awk '{print $3}' | sort -u | wc -l)"

say "8. The worker is torn down and a new secondmate asks for that slot"
run bin/fm-teardown.sh "$W1" --force | tail -4
for target in - "$SLOT"; do
  run env FM_SECONDMATE_CHARTER="charter of the new mate" FM_SECONDMATE_SCOPE="scope of the new mate" bin/fm-home-seed.sh "$M2" "$target" alpha; rc=$?
  name=slot; [ "$target" = - ] && name=-
  res "new secondmate seeded with home '$name': exit" "$rc"
done
res "retired mate's backlog" "$(cat "$SLOT/data/backlog.md")"
res "retired mate's charter kept" "$(grep -c 'charter of the mate' "$SLOT/data/charter.md")"

say "9. Auto-arm: a worker launched into a retired home that still holds a task record"
printf '%s\n' "$M1" > "$SLOT/.fm-secondmate-home"; rm -f "$SLOT/state/.claude-autoarm-epoch"
printf 'window=firstmate:fm-kw%s-leftover\nendpoint_task_id=kw%s-leftover\nworktree=%s\nproject=%s\nkind=ship\nharness=claude\n' "$T" "$T" "$LAB/gone" "$FM" > "$SLOT/state/kw$T-leftover.meta"
brief "$FM" "$W2"; w0=$(turns "$SLOT" "watcher wake")
run bin/fm-spawn.sh "$W2" "$FM" --mode direct-PR --yolo off
sleep 12; printf 'done: leftover\n' >> "$SLOT/state/kw$T-leftover.status"; sleep 28
res "worker: auto-arm record inside its copy" "$(sed 's/ owner_pid=[0-9]*//; s/ updated_at.*//' "$SLOT/state/.claude-autoarm-epoch" 2>/dev/null || echo none)"
res "worker: fleet watcher wakes delivered to it" "$(( $(turns "$SLOT" "watcher wake") - w0 ))"
res "leftover task record still there" "$([ -f "$SLOT/state/kw$T-leftover.meta" ] && echo yes || echo no)"

say "10. A worker already running in a marked slot (launched before the fix) is relaunched"
printf '%s\n' "$M1" > "$SLOT/.fm-secondmate-home"; rm -f "$SLOT/state/kw$T-leftover".*
k0=$(turns "$SLOT" "keep-warm notice")
run env FM_HOME="$FM" bin/fm-control.sh "$W2" relaunch --note "carry on"
res "relaunched worker: marker" "$(marker "$SLOT")"
sleep 20
res "relaunched worker: keep-warm turns while idle" "$(( $(turns "$SLOT" "keep-warm notice") - k0 ))"
lab tmux capture-pane -p -t primary -S -200 | grep -v '^ *$' | tail -30 | sed "s#$LAB#<lab>#g" > "$LABDIR/pane-primary-$T.txt"
sed "s#$LAB#<lab>#g" "$LAB/api.jsonl" > "$LABDIR/model-turns-$T.jsonl"
echo; echo "done"
