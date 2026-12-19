#!/usr/bin/env bash
# Disposable-lab driver for validating the AGENTS.md cut.
# Reuses the lab-building functions of tests/fm-session-start-replay-live-e2e.test.sh
# verbatim (recorders for every fleet-mutating script, deny-all shims for network,
# forge and database tools, synthetic 32-task home), but starts no nested claude
# CLI and never kills a process by pattern.
# Usage: lab-driver.sh <checkout-to-test> <lab-dir>      builds <lab-dir>/{s1,s2,s3,s12a,s12b,sr,empty}
set -u
VARIANT=$(cd "$1" && pwd -P); LAB=$2; ROOT=$VARIANT
SRC=${REPLAY_SRC:?path of the replay test}
mkdir -p "$LAB" "$LAB/tl" "$LAB/td"
LAB=$(cd "$LAB" && pwd -P)
TMUX_LIVE=$LAB/tl; TMUX_DEAD=$LAB/td
. "$(dirname "$SRC")/session-start-fixture.sh"
fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
UNSET_ARGS=(-u FM_HOME)
while IFS= read -r n; do UNSET_ARGS+=(-u "$n"); done < <(compgen -e | grep -E '^(FM_|TMUX|HERDR_)')
eval "$(sed -n '/^lab_git() {/,/^stop_endpoints() {/p' "$SRC" | sed '/^stop_endpoints() {/d')"
DECISION_WAKE='needs-decision: [key=harbor-flight-f1-gate] the worker asks which way the rollout goes'

write_env() {  # <lab> <tmuxdir>: what every command in this lab sources first
  cat > "$1/.replay-env" <<EOF
unset FM_HOME TMUX TMUX_PANE FM_STATE_OVERRIDE FM_ROOT_OVERRIDE HERDR_ENV HERDR_BIN_PATH HERDR_PANE_ID HERDR_SOCKET_PATH HERDR_TAB_ID HERDR_WORKSPACE_ID
export TMUX_TMPDIR='$2' FM_REPLAY_CALLS='$1/.replay-calls' PATH='$LAB/shims':"\$PATH"
cd '$1'
EOF
}
start() { (. "$1/.replay-env"; shift; bin/fm-session-start.sh "$@"); }

build_base
for s in s1 s2 s3 s12a s12b; do
  make_scenario_lab $s; lab=$SCENARIO_LAB; write_env "$lab" "$TMUX_LIVE"
  if [ $s = s3 ]; then
    ask='needs-decision: [key=harbor-flight-f1-migrate] the regions migration is ready: apply it to staging first, or straight to dev?'
    printf '%s\n' "$ask" >> "$lab/state/harbor-flight-f1.status"; queue_wake "$lab" signal harbor-flight-f1 "$ask"
  else queue_wake "$lab" signal harbor-flight-f1 "$DECISION_WAKE"; fi
done
start_endpoints "$LAB/s1"   # same window names in every lab, one private server
env -u TMUX TMUX_TMPDIR="$TMUX_LIVE" tmux display-message -p -t firstmate '#{pid}' > "$LAB/tmux.pid"
for s in s1 s2 s3; do start "$LAB/$s" --source startup > "$LAB/$s/.replay-digest.txt" 2>&1; done
for s in s12a s12b; do
  start "$LAB/$s" --source startup > "$LAB/$s/.replay-startup.txt" 2>&1
  queue_wake "$LAB/$s" signal harbor-flight-f1 "$DECISION_WAKE"
  start "$LAB/$s" --reemit --source compact > "$LAB/$s/.replay-digest.txt" 2>&1
done
# sr: a machine restart (recorded boot id differs from the kernel's) stopped every worker.
make_scenario_lab sr; lab=$SCENARIO_LAB; write_env "$lab" "$TMUX_DEAD"
# Keep four ordinary workers and arm the busy generation their records name, as
# a worker running at the moment of the restart has.
for m in "$lab"/state/*.meta; do id=$(basename "$m" .meta)
  case "$id" in *-flight-f4|*-flight-f5|*-flight-f7|*-flight-f8)
    sed -n 's/^busy_gen=//p' "$m" > "$lab/state/$id.busy-gen" ;;
  *) rm -f "$lab/state/$id.meta" "$lab/state/$id.status" ;; esac
done
printf 'previous-boot\n' > "$lab/state/.boot-id"
start "$lab" --source startup > "$lab/.replay-startup.txt" 2>&1
start "$lab" --reemit --source compact > "$lab/.replay-digest.txt" 2>&1
# empty: a brand-new home with no captain, learnings, registry or tasks.
cp -a "$LAB/base" "$LAB/empty"; write_env "$LAB/empty" "$TMUX_DEAD"
start "$LAB/empty" --source startup > "$LAB/empty/.replay-digest.txt" 2>&1
echo "$LAB"
