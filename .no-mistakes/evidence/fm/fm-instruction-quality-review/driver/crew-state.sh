#!/usr/bin/env bash
# Live check: the real fm-crew-state.sh (head, and base for before cases) on a
# worker really running in the private tmux lab, with synthetic no-mistakes
# `axi status` / `axi logs` answers shaped like the observed no-mistakes output.
# Scenario 6.
ROOT=$1 BASE=$2; . "$(dirname "$0")/lab.sh"; trap lab_cleanup EXIT
fm_env "$ROOT/bin/fm-brief.sh" w1 proj --mode no-mistakes >/dev/null; sed -i 's/{TASK}/Fix the display./g' "$HOME_DIR/data/w1/brief.md"
new_slot >/dev/null; fm_env "$ROOT/bin/fm-spawn.sh" w1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1 | grep '^spawned'
WT=$(sed -n 's/^worktree=//p' "$STATE_DIR/w1.meta" | tail -1)
git -C "$WT" checkout -q -b fm/w1 2>/dev/null || true
BR=$(git -C "$WT" rev-parse --abbrev-ref HEAD); HEADSHA=$(git -C "$WT" rev-parse HEAD)
echo "worker w1 in $(basename "$WT") on branch $BR at ${HEADSHA:0:8}; window: $(windows | grep fm-w1)"
ci_running() { cat <<EOF
run:
  id: "01RUN"
  branch: $BR
  status: running
  head: "$HEADSHA"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}
ci_skipped_terminal() { cat <<EOF
run:
  id: "01RUN"
  branch: $BR
  status: completed
  head: "$HEADSHA"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    review,completed,0,0
    push,completed,0,0
    pr,completed,0,0
    ci,skipped,0,0
outcome: $1
EOF
}
cs() {  # <label> <side> -- print the crew-state answer
  local root=$ROOT; [ "$2" = base ] && root=$BASE
  LAST_OUT=$(fm_env "$root/bin/fm-crew-state.sh" w1 2>&1)
  printf '  [%s] %s\n' "$2" "$(printf '%s' "$LAST_OUT" | grep -E '^(state|source|detail|run|  )' | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-330)"
}
has() { case "$LAST_OUT" in *"$1"*) true ;; *) false ;; esac; }
lacks() { ! has "$1"; }
status_line() { if [ -n "$1" ]; then printf '%s\n' "$1" > "$STATE_DIR/w1.status"; else rm -f "$STATE_DIR/w1.status"; fi; }

echo; echo "--- 6.1 checks never registered: no-mistakes reports 'no CI checks reported - still monitoring'"
ci_running > "$LAB/nm-status"; echo "no CI checks reported - still monitoring until merged or closed" > "$LAB/nm-logs"; status_line ''
cs before base; check "base reproduces the bug: absence of checks reported as green" has "checks green"
cs after head; check "head: done, names missing checks, never green" eval 'has "state: done" && has "no CI checks reported" && lacks "checks green"'

echo; echo "--- 6.2 same, worker stopped with needs-decision about CI that did not register"
status_line 'needs-decision: CI did not register for PR https://github.com/o/r/pull/2'
cs before base; check "base reproduces the bug: open decision shown as stale/done" eval 'has "superseded" || has "state: done"'
cs after head; check "head: parked on the open decision, not superseded" eval 'has "state: parked" && has "CI did not register" && lacks "superseded"'

echo; echo "--- 6.3 checks still registering ('no CI checks reported yet') with the same open decision"
echo "no CI checks reported yet, waiting for checks to register..." > "$LAB/nm-logs"
cs after head; check "head: parked on the open decision during the wait window" eval 'has "state: parked" && lacks "superseded"'
status_line 'done: PR https://github.com/o/r/pull/2 checks green'
cs after head; check "head: a stale green line cannot claim ready while checks have not registered" eval 'has "state: working" && lacks "state: done"'

echo; echo "--- 6.4 optional checks skipped: worker reports 'passed lint, test, skipped e2e' while the ci log is unreadable"
: > "$LAB/nm-logs"; status_line 'done: PR https://github.com/o/r/pull/2 passed lint, test, skipped e2e'
cs after head; check "head: worker's partial-skip report reads done and keeps the skips, never green" eval 'has "state: done" && has "skipped e2e" && lacks "checks green"'

echo; echo "--- 6.5 authorized no-CI run (--skip=ci) finished: outcome passed-with-skips, ci step skipped, PR still open"
ci_skipped_terminal passed-with-skips > "$LAB/nm-status"; status_line ''
cs before base; check "base reproduces the bug: claims the open PR merged/closed" has "merged/closed"
cs after head; check "head: done with ci skipped, claims neither merge nor green" eval 'has "state: done" && has "ci step skipped" && lacks "merged/closed" && lacks "checks green"'
status_line 'needs-decision: local verification failed on the final PR head'
cs after head; check "head: open decision after the skipped-CI run stays parked" eval 'has "state: parked" && lacks "superseded"'
status_line 'blocked: local verification failed on the final PR head'
cs after head; check "head: local-verification blocker after the skipped-CI run stays blocked" eval 'has "state: blocked" && lacks "superseded"'

echo; echo "--- 6.6 positive control: checks really passed"
ci_running > "$LAB/nm-status"; echo "CI checks passed" > "$LAB/nm-logs"; status_line ''
cs after head; check "head: real pass still reads checks green" eval 'has "state: done" && has "checks green"'
fm_env "$ROOT/bin/fm-control.sh" w1 exit >/dev/null 2>&1 || true
echo; echo "crew-state checks failed: $FAILS"; exit "$FAILS"
