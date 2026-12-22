#!/usr/bin/env bash
# Live check: the real fm-control.sh relaunch on workers really running in a
# private tmux server. Scenario 4.
ROOT=$1; . "$(dirname "$0")/lab.sh"; trap lab_cleanup EXIT
B() { printf '%s' "$HOME_DIR/data/$1/brief.md"; }
contains() { case "$LAST_OUT" in *"$1"*) true ;; *) false ;; esac; }
agent_alive() { windows | grep -q "^fm-$1 pane_cmd=claude$"; }
spawn_ship() { local id=$1; new_slot >/dev/null; run "$ROOT/bin/fm-spawn.sh" "$id" "$PROJ_DIR" --mode no-mistakes --yolo off; }

echo "--- setup: one worker on a new-format filled brief, one on a legacy saved brief"
run "$ROOT/bin/fm-brief.sh" n1 proj --mode no-mistakes; sed -i 's/{TASK}/Fix the display./g' "$(B n1)"
spawn_ship n1
mkdir -p "$HOME_DIR/data/g1"; printf '# Task\nRestore the view.\n\n# Herdr lifecycle declaration - NOT ENABLED\nOld warning that mentions {TASK} inline.\n\n# Definition of done\nDelivery contract: mode=no-mistakes\n' > "$(B g1)"
spawn_ship g1
sleep 2; sync_pool_leases; observe 0 n1

echo; echo "--- 4.1 relaunch a running worker on its new-format saved brief"
before=$(launches)
run "$ROOT/bin/fm-control.sh" n1 relaunch --note "context window full; continue from the last commit"; observe 2 n1
check "relaunch succeeded and a replacement worker launched" eval '[ "$LAST_RC" = 0 ] && [ "$(launches)" -gt "$before" ] && agent_alive n1'
check "the brief kept both sections after the relaunch note" eval 'grep -q "^## Captain.s request and accepted behaviour$" "$(B n1)" && grep -q "^## Firstmate.s interpretation$" "$(B n1)"'

echo; echo "--- 4.2 relaunch a running worker on a legacy saved brief (no launch record)"
before=$(launches)
run "$ROOT/bin/fm-control.sh" g1 relaunch --note "harness upgrade"; observe 2 g1
check "legacy relaunch succeeded" eval '[ "$LAST_RC" = 0 ] && [ "$(launches)" -gt "$before" ] && agent_alive g1'

echo; echo "--- 4.3 the coordinator breaks the instructions of a running worker, then relaunches it"
for how in unfilled duplicate-interpretation; do
  cp "$(B n1)" "$LAB/n1.good"
  case $how in
    unfilled) printf '{TASK}\n' >> "$(B n1)" ;;
    duplicate-interpretation) awk '{print} /^## Firstmate.s interpretation$/{print "Read it as a layout bug."; print ""; print}' "$LAB/n1.good" > "$(B n1)" ;;
  esac
  cp "$(B n1)" "$LAB/n1.broken"; cp "$STATE_DIR/n1.meta" "$LAB/n1.meta"
  rm -f "$LAB/n1.journal"; [ ! -e "$STATE_DIR/n1.control-relaunch" ] || { cp "$STATE_DIR/n1.control-relaunch" "$LAB/n1.journal"; echo "  (a journal from the earlier successful relaunch exists: $(head -c 120 "$STATE_DIR/n1.control-relaunch" | tr '\n' ' '))"; }
  before=$(launches)
  run "$ROOT/bin/fm-control.sh" n1 relaunch --note "x"; observe 2 n1
  check "$how: relaunch refused before stopping anything" eval '[ "$LAST_RC" != 0 ] && contains "before anything is stopped"'
  check "$how: the running worker is still running (no stop, no replacement)" eval 'agent_alive n1 && [ "$(launches)" = "$before" ]'
  check "$how: durable record untouched" cmp -s "$LAB/n1.meta" "$STATE_DIR/n1.meta"
  check "$how: instructions untouched (no note appended)" cmp -s "$LAB/n1.broken" "$(B n1)"
  check "$how: the transaction journal is unchanged by the refusal" eval 'cmp -s "$LAB/n1.journal" "$STATE_DIR/n1.control-relaunch" 2>/dev/null || { [ ! -e "$LAB/n1.journal" ] && [ ! -e "$STATE_DIR/n1.control-relaunch" ]; }'
  cp "$LAB/n1.good" "$(B n1)"
done
for id in n1 g1; do fm_env "$ROOT/bin/fm-control.sh" "$id" exit >/dev/null 2>&1 || true; done
echo; echo "relaunch checks failed: $FAILS"
exit "$FAILS"
