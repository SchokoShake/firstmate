#!/usr/bin/env bash
# Live check: the real fm-spawn.sh (head, and base for the before case) on a
# real private tmux server with a stand-in worker. Scenarios 2 and 3.
ROOT=$1 BASE=$2; . "$(dirname "$0")/lab.sh"; trap lab_cleanup EXIT
B() { printf '%s' "$HOME_DIR/data/$1/brief.md"; }
fill() { sed -i "s/{TASK}/$2/g" "$(B "$1")"; }
no_record() { [ ! -f "$STATE_DIR/$1.meta" ]; }
no_window() { ! windows | grep -q "^fm-$1 "; }
contains() { case "$LAST_OUT" in *"$1"*) true ;; *) false ;; esac; }
spawn_ship() { local id=$1; shift; new_slot >/dev/null; run "$ROOT/bin/fm-spawn.sh" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off "$@"; }

echo "################ Scenario 2: launch check on fresh briefs ################"
echo; echo "--- 2.0 BEFORE (base fm-brief + base fm-spawn): an unfilled scaffold launches a worker on the marker"
before=$(launches)
run "$BASE/bin/fm-brief.sh" b0 proj --mode no-mistakes
new_slot >/dev/null; run "$BASE/bin/fm-spawn.sh" b0 "$PROJ_DIR" --mode no-mistakes --yolo off; observe 2 b0
grep -c '{TASK}' "$LAB/claude/launch-$(launches)-brief.md" 2>/dev/null | sed 's/^/  base worker launched with this many {TASK} markers in its brief: /'
check "base reproduces the bug: worker launched on an unfilled brief" test "$(launches)" -gt "$before"

echo; echo "--- 2.1 head: unfilled scaffold is refused"
run "$ROOT/bin/fm-brief.sh" u1 proj --mode no-mistakes
before=$(launches); spawn_ship u1; observe 1 u1
check "refusal names the unfilled slot" contains "unfilled {TASK}"
check "no record, no window, no worker" eval 'no_record u1 && no_window u1 && [ "$(launches)" = "$before" ]'
run "$ROOT/bin/fm-spawn.sh" u1 "$PROJ_DIR" --mode no-mistakes --yolo off --redispatch
check "--redispatch still refuses an unfilled request" contains "unfilled {TASK}"

echo; echo "--- 2.2 head: captain request left blank, coordinator notes filled"
run "$ROOT/bin/fm-brief.sh" e1 proj --scout
awk '$0=="{TASK}"{print "   "; next} {print} /^## Firstmate.s interpretation$/{print "I think this is a CSS regression in the list view."}' "$(B e1)" > "$LAB/t" && cp "$LAB/t" "$(B e1)"
sed -n '/^# Task$/,/^# Herdr/p' "$(B e1)" | sed 's/^/    | /'
before=$(launches); new_slot >/dev/null; run "$ROOT/bin/fm-spawn.sh" e1 "$PROJ_DIR" --scout; observe 1 e1
check "blank request refused even with coordinator notes" eval 'contains "empty request" && no_record e1 && [ "$(launches)" = "$before" ]'

echo; echo "--- 2.3 head: coordinator deletes the interpretation heading (separation skipped)"
run "$ROOT/bin/fm-brief.sh" m1 proj --mode no-mistakes; fill m1 'Fix the display.'
sed -i '/^## Firstmate.s interpretation$/d' "$(B m1)"
before=$(launches); spawn_ship m1; observe 1 m1
check "missing interpretation section refused" eval 'contains "missing, duplicate or misplaced" && no_record m1 && [ "$(launches)" = "$before" ]'

echo; echo "--- 2.4 head: a second request heading pasted in (duplicated task)"
run "$ROOT/bin/fm-brief.sh" d1 proj --mode no-mistakes; fill d1 'Fix the display.'
awk '{print} /^## Firstmate.s interpretation$/{print "## Captain'"'"'s request and accepted behaviour"; print "Fix the display."}' "$(B d1)" > "$LAB/t" && cp "$LAB/t" "$(B d1)"
before=$(launches); spawn_ship d1; observe 1 d1
check "duplicate request section refused" eval 'contains "missing, duplicate or misplaced" && no_record d1 && [ "$(launches)" = "$before" ]'

echo; echo "--- 2.5 head: properly filled brief launches, worker reads both sections"
run "$ROOT/bin/fm-brief.sh" ok1 proj --mode no-mistakes; fill ok1 'Fix the display of the tour list; the captain accepted hiding empty tours.'
sed -i '/^This section gives firstmate.s reading/a Likely cause: the list filter drops tours with zero stops.' "$(B ok1)"
before=$(launches); spawn_ship ok1; observe 2 ok1
lb="$LAB/claude/launch-$(launches)-brief.md"
check "worker launched" eval '[ "$(launches)" -gt "$before" ] && [ -f "$STATE_DIR/ok1.meta" ]'
grep -q 'FIRSTMATE_OP: v1 launch-brief:' "$LAB/claude/calls.log" && tail -1 "$LAB/claude/calls.log" | grep -o "# Task ## Captain's request and accepted behaviour [^#]*## Firstmate's interpretation [^#]*" | sed 's/^/  worker launch prompt: /'
check "launch record closed after dispatch" test "$(cat "$HOME_DIR/data/ok1/.brief-launch")" = closed

echo; echo "################ Scenario 3: reused task id / stale brief ################"
echo; echo "--- 3.1 record retired after a dispatch; same-id fresh spawn"
run "$ROOT/bin/fm-control.sh" ok1 exit; sleep 1
rm -f "$STATE_DIR/ok1.meta"
before=$(launches); spawn_ship ok1; observe 1 ok1
check "used brief is refused as stale" eval 'contains "stale brief" && no_record ok1 && [ "$(launches)" = "$before" ]'
"$REAL_TMUX" -L "$SOCKET" kill-window -t firstmate:fm-ok1 2>/dev/null || true
run "$ROOT/bin/fm-spawn.sh" ok1 "$PROJ_DIR" --mode no-mistakes --yolo off --redispatch; observe 2 ok1
check "deliberate --redispatch spawns the recorded task afresh" eval '[ "$LAST_RC" = 0 ] && [ -f "$STATE_DIR/ok1.meta" ] && [ "$(launches)" -gt "$before" ]'
run "$ROOT/bin/fm-spawn.sh" "ok1=$PROJ_DIR" --harness claude --mode no-mistakes --yolo off --redispatch
check "batch --redispatch refused" contains "--redispatch is single-task only"

echo; echo "--- 3.2 filled, never dispatched; coordinator re-runs the scaffold for the same id without --mode"
run "$ROOT/bin/fm-brief.sh" r1 proj --mode no-mistakes; fill r1 'Old request from last week.'
cp "$(B r1)" "$LAB/r1.saved"
run "$ROOT/bin/fm-brief.sh" r1 proj
check "overwrite refused and saved brief untouched" eval '[ "$LAST_RC" != 0 ] && cmp -s "$LAB/r1.saved" "$(B r1)"'
before=$(launches); spawn_ship r1; observe 1 r1
check "the old brief is no longer launchable as fresh work" eval 'contains "stale brief" && no_record r1 && [ "$(launches)" = "$before" ]'

echo; echo "--- 3.3 legacy saved brief (no launch record) of an already completed task"
mkdir -p "$HOME_DIR/data/c1"; printf '# Task\nRestore the view.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' > "$(B c1)"
printf '%s\n' '- [x] c1 - restored the view (done 2026-12-01)' > "$HOME_DIR/data/done-archive.md"
before=$(launches); spawn_ship c1; observe 1 c1
check "completed task id refused" eval 'contains "stale brief for completed task" && no_record c1 && [ "$(launches)" = "$before" ]'
rm -f "$HOME_DIR/data/done-archive.md"

echo; echo "--- 3.4 saved briefs stay valid: legacy hand-written brief and a base-era scaffold filled globally"
mkdir -p "$HOME_DIR/data/l1"; printf '# Task\nRestore the view.\n\n# Herdr lifecycle declaration - NOT ENABLED\nOld warning that mentions {TASK} inline.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' > "$(B l1)"
before=$(launches); spawn_ship l1; observe 2 l1
check "legacy brief launches" eval '[ "$LAST_RC" = 0 ] && [ "$(launches)" -gt "$before" ]'
FM_HOME="$HOME_DIR" "$BASE/bin/fm-brief.sh" l2 proj --mode no-mistakes >/dev/null; fill l2 'Restore the map view.'
before=$(launches); spawn_ship l2; observe 2 l2
check "base-era scaffold (filled) launches" eval '[ "$LAST_RC" = 0 ] && [ "$(launches)" -gt "$before" ]'
for id in b0 ok1 l1 l2; do fm_env "$ROOT/bin/fm-control.sh" "$id" exit >/dev/null 2>&1 || true; done
echo; echo "launch-gate checks failed: $FAILS"
exit "$FAILS"
