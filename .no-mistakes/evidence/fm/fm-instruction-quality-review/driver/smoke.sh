#!/usr/bin/env bash
ROOT=$1; . "$(dirname "$0")/lab.sh"; trap lab_cleanup EXIT
fm_env "$ROOT/bin/fm-brief.sh" k1 proj --mode no-mistakes >/dev/null; echo "brief exit=$?"
sed -i 's/{TASK}/Fix the display./g' "$HOME_DIR/data/k1/brief.md"
new_slot >/dev/null
out=$(fm_env "$ROOT/bin/fm-spawn.sh" k1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1); echo "spawn exit=$?"; printf '%s\n' "$out" | tail -15
sleep 2; windows; echo "launches=$(launches)"; cat "$LAB/claude/calls.log" 2>/dev/null | cut -c1-400; cat "$HOME_DIR/data/k1/.brief-launch"
