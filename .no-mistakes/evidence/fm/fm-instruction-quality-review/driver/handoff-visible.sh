#!/usr/bin/env bash
# Live check: what the coordinator's crew-state view shows for the brief's
# intermediate hand-off line, before any validation run exists.
ROOT=$1; . "$(dirname "$0")/lab.sh"; trap lab_cleanup EXIT
fm_env "$ROOT/bin/fm-brief.sh" h1 proj --mode no-mistakes >/dev/null; sed -i 's/{TASK}/Fix the display./g' "$HOME_DIR/data/h1/brief.md"
new_slot >/dev/null; fm_env "$ROOT/bin/fm-spawn.sh" h1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1 | grep '^spawned'
line=$(grep -o 'append `done: implementation committed, ready for validation`' "$HOME_DIR/data/h1/brief.md" | sed 's/append `//; s/`$//')
echo "worker appends exactly what its brief says: $line"; printf '%s\n' "$line" >> "$STATE_DIR/h1.status"
WT=$(sed -n 's/^worktree=//p' "$STATE_DIR/h1.meta" | tail -1)
# The worker ends its turn: fire the Stop hooks fm-spawn installed in its worktree.
payload=$(jq -nc --arg c "$WT" '{session_id:"s1",transcript_path:"/dev/null",cwd:$c,hook_event_name:"Stop"}')
( cd "$WT" && jq -r '.hooks.Stop[]?.hooks[]?.command' .claude/settings.local.json | while IFS= read -r cmd; do printf '%s' "$payload" | sh -c "$cmd" >/dev/null 2>&1 || true; done )
echo '$ fm-crew-state.sh h1'; fm_env "$ROOT/bin/fm-crew-state.sh" h1 2>&1 | grep -v '^●'
fm_env "$ROOT/bin/fm-control.sh" h1 exit >/dev/null 2>&1 || true
