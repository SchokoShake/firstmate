#!/usr/bin/env bash
# Behavior tests for bin/fm-crew-state.sh - the deterministic crew-current-state
# helper.
#
# The status file (state/<id>.status) is a best-effort append-only EVENT LOG, so
# `tail -1` of it reports the last event, not the current state. fm-crew-state
# reads the AUTHORITATIVE source (a matching no-mistakes run-step, else the
# semantic busy-state contract) and reconciles the possibly-stale log against it. These
# cases pin every branch of that logic, hermetically, over real throwaway git
# repos with a fake `no-mistakes` (run-step source) and a fake `tmux` (pane
# source):
#   (a) active run-step is authoritative                          -> run-step
#   (b) needs-decision/blocked log + resumed run = SUPERSEDED     -> run-step
#   (c) genuine parked run + needs-decision log = NOT superseded  -> run-step
#   (d) terminal run-step (passed*/failed/ci-monitor-interrupted)  -> run-step
#   (e) another branch's run (this branch has none) is never attributed
#   (f) no run + semantic busy                                    -> pane
#   (g) no run + semantic idle falls to the status-log verb       -> status-log
#   (h) dead pane: no run -> unknown/none; with a run -> run-step (not the shell)
#   (i) kind=scout skips the run lookup                           -> pane/status-log
#   (j) torn-down worktree / missing meta                         -> unknown/none
#   (k) crew_is_provably_working end-to-end over the REAL helper (not a canned
#       fake fm-crew-state.sh verdict): a resumed validation's live run ->
#       absorbed; genuinely no run anywhere + idle pane -> surfaced.
#   (l) code-identity binding: only the branch's newest run, and only when it
#       matches the current head - by local history or by no-mistakes' push
#       provenance - is attributed; an older run on the branch never is.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

CREW_STATE="$ROOT/bin/fm-crew-state.sh"
TMP_ROOT=$(fm_test_tmproot fm-crew-state)
fm_git_identity fmtest fmtest@example.invalid

# A real git repo checked out on <branch>, so the helper's branch attribution
# (git symbolic-ref) resolves like it would for a live crew worktree.
make_repo_on_branch() {  # <dir> <branch>
  local dir=$1 branch=$2
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" commit -q --allow-empty -m init
  git -C "$dir" checkout -q -b "$branch"
  # Real worktree HEAD for run head-binding (fixtures read FM_FAKE_RUN_HEAD).
  FM_FAKE_RUN_HEAD=$(git -C "$dir" rev-parse HEAD)
  export FM_FAKE_RUN_HEAD
}

# A fakebin with a fake `no-mistakes` (serves the env-driven run output) and a
# fake `tmux` (serves a busy or idle pane). The fake no-mistakes mirrors the real
# command surface: `axi status` and `axi status --run <id>` (the `axi` surface
# has no runs-listing subcommand), `axi logs`, and the top-level plain-text
# run listing, `no-mistakes runs --limit N` - no run id, no quoting - serving
# FM_FAKE_RUNS_LIST verbatim. The helper reads only the structured `axi`
# answers; cases still serve the listing so that an older run it offers is
# visibly never used.
make_fakebin() {  # <dir> -> echoes fakebin path
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  axi)
    shift
    case "${1:-}" in
      status)
        shift
        if [ "${1:-}" = --run ]; then printf '%s\n' "${FM_FAKE_AXI_STATUS_RUN:-}"
        else printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"; fi ;;
      logs)
        printf '%s\n' "${FM_FAKE_CI_LOGS:-}" ;;
    esac
    ;;
  runs)
    printf '%s\n' "${FM_FAKE_RUNS_LIST:-}" ;;
esac
exit 0
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  display-message)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    printf '%%1\n' ;;
  capture-pane)
    [ "${FM_FAKE_TMUX_MISSING:-0}" = 1 ] && exit 1
    if [ "${FM_FAKE_BUSY:-0}" = 1 ]; then printf 'work in progress\n%s\n' "${FM_FAKE_BUSY_TEXT:-esc to interrupt}"
    else printf 'all quiet\n> \n'; fi ;;
esac
exit 0
SH
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  status)
    [ "${2:-}" = --json ] && {
      printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n'
      exit 0
    } ;;
  server)
    exit 0 ;;
  pane)
    case "${2:-}" in
      get)
        [ "${FM_FAKE_HERDR_MISSING:-0}" = 1 ] && { printf '{"error":{"code":"pane_not_found"}}\n'; exit 1; }
        printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "${3:-}"
        exit 0 ;;
      read)
        [ "${FM_FAKE_HERDR_MISSING:-0}" = 1 ] && exit 1
        if [ "${FM_FAKE_HERDR_BUSY:-0}" = 1 ]; then printf 'work in progress\nesc to interrupt\n'
        else printf 'all quiet\n> \n'; fi
        exit 0 ;;
    esac ;;
  agent)
    case "${2:-}" in
      get)
        # none: the pane holds no registered agent, as after the harness exits.
        case "${FM_FAKE_HERDR_AGENT_STATUS:-}" in
          '') exit 1 ;;
          none) printf '{"error":{"code":"agent_not_found"}}\n'; exit 1 ;;
        esac
        printf '{"result":{"agent":{"agent_status":"%s"}}}\n' "$FM_FAKE_HERDR_AGENT_STATUS"
        exit 0 ;;
    esac ;;
esac
exit 0
SH
  chmod +x "$fb/no-mistakes" "$fb/tmux" "$fb/herdr"
  printf '%s\n' "$fb"
}

make_no_timeout_toolbin() {  # <dir> -> echoes toolbin path
  local dir=$1 tb="$1/notimeoutbin" tool real
  mkdir -p "$tb"
  for tool in bash git grep sed head cut tail dirname perl; do
    real=$(command -v "$tool" || true)
    [ -n "$real" ] || fail "missing tool for no-timeout path: $tool"
    ln -s "$real" "$tb/$tool"
  done
  printf '%s\n' "$tb"
}

# Run the helper for one case dir. FM_FAKE_* env (run output, busy flag) are read
# from the caller's environment by the fakes above.
run_crew_state() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_STATE_OVERRIDE="$1/state" "$CREW_STATE" "$2"
}

new_case() {  # <name> -> echoes case dir with an empty state/
  local d="$TMP_ROOT/$1"
  mkdir -p "$d/state"
  printf '%s\n' "$d"
}

arm_idle_record() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" idle --gen "$gen" \
    --source claude-hook --event stop
}

# Clear the fake-driver vars and (re-)mark them exported, so the per-test plain
# assignments below stay exported into the fakes without an `export VAR=$(...)`
# command-substitution assignment (SC2155).
reset_fakes() {
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_AXI_STATUS_RUN=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  FM_FAKE_BUSY_TEXT=
  FM_FAKE_TMUX_MISSING=0
  FM_FAKE_HERDR_BUSY=0
  FM_FAKE_HERDR_MISSING=0
  FM_FAKE_HERDR_AGENT_STATUS=""
  FM_FAKE_CI_LOGS=""
  export FM_FAKE_AXI_STATUS FM_FAKE_AXI_STATUS_RUN FM_FAKE_RUNS_LIST FM_FAKE_BUSY FM_FAKE_BUSY_TEXT FM_FAKE_TMUX_MISSING
  export FM_FAKE_HERDR_BUSY FM_FAKE_HERDR_MISSING FM_FAKE_HERDR_AGENT_STATUS FM_FAKE_CI_LOGS
}

# --- run-object fixtures (TOON, as `no-mistakes axi status` emits) -----------

run_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
EOF
}

run_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
EOF
}

run_top_level_ci() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: ci
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
EOF
}

run_parked() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: awaiting_approval
  awaiting_agent: parked 2m10s
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[2]{id,severity,file,line,action,description}:
    r1,warning,a.go,,auto-fix,ignored error
    r2,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_scalar_gate_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate: review
EOF
}

run_parked_in_gate_block() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings[1]{id,severity,file,line,action,description}:
    r1,error,b.go,,ask-user,changes product behavior
gate:
  step: review
  status: fix_review
steps[3]{step,status,findings,duration_ms}:
  intent,completed,0,0
  review,fix_review,1,0
  test,pending,0,0
EOF
}

run_passed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/1"
  findings: none
outcome: passed
EOF
}

run_outcome() {  # <branch> <outcome>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/1"
  findings: none
outcome: $2
EOF
}

# An explicit per-run CI skip finishes with a terminal outcome while its ci step
# reads skipped, as an observed no-mistakes run with --skip=ci did.
run_outcome_ci_skipped() {  # <branch> <outcome>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/1"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    review,completed,0,0
    push,completed,0,0
    pr,completed,0,0
    ci,skipped,0,0
outcome: $2
EOF
}

run_failed() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: completed
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: ""
  findings: none
outcome: failed
EOF
}

run_ci_monitoring() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_fixing_ci_running() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,running,0,0
EOF
}

run_ci_fixing() {  # <branch>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: fixing
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/2"
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,completed,0,0
    push,completed,0,0
    ci,fixing,0,0
EOF
}

# --- pipeline-owned run heads (a resumed validation) ------------------------

# A run head the pipeline authored, made the way no-mistakes makes one: the
# worktree's commit is pushed to a separate gate repository, and the pipeline
# commits there - a review fix on top of the submission, or with <shape>=rebase
# a replay of the submission onto a newer base. Nothing reaches the worktree's
# object store unless <reach>=fetched, so by default the head does not resolve
# in the worktree at all. Echoes the pipeline head's full sha.
make_pipeline_head() {  # <case-dir> <worktree> <fix|rebase> [fetched]
  local wt=$2 gate="$1/gate.git" pipe="$1/pipeline"
  git init -q --bare "$gate"
  git -C "$wt" push -q "$gate" HEAD:refs/heads/submitted
  git clone -q -b submitted "$gate" "$pipe"
  if [ "$3" = rebase ]; then
    git -C "$pipe" reset -q --hard HEAD~1
    git -C "$pipe" commit -q --allow-empty -m 'main advanced'
    git -C "$pipe" commit -q --allow-empty -m 'feature (replayed onto the new base)'
  fi
  git -C "$pipe" commit -q --allow-empty -m 'no-mistakes(review): apply review fix'
  if [ "${4:-}" = fetched ]; then
    git -C "$pipe" push -q origin HEAD:refs/heads/pipeline
    git -C "$wt" fetch -q "$gate" refs/heads/pipeline:refs/remotes/gate/pipeline
  fi
  git -C "$pipe" rev-parse HEAD
}

# A validation run parked at its review gate after a fix round, in the shape
# `no-mistakes axi status` prints it: the run object, then no-mistakes' own
# push-provenance record (branch_sync) for that same run when the arguments
# name one, then the gate. <submitted> is the commit the run was submitted from.
run_parked_after_fix() {  # <branch> <run-id> <head> [<local-head> <submitted>]
  cat <<EOF
run:
  id: "$2"
  branch: $1
  status: running
  awaiting_agent: parked 4m10s
  head: ${3:0:8}
  findings: 1 awaiting
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,7
    rebase,completed,0,941
    review,awaiting_approval,1,812000
    test,pending,0,0
EOF
  [ -z "${5:-}" ] || branch_sync_block "$1" "$2" "$4" "$5" "$3"
  cat <<'EOF'
gate:
  step: review
  status: awaiting_approval
  summary: one finding needs a decision
  findings[1]{id,severity,file,action,description}:
    r1,warning,a.go,ask-user,changes product behavior
help[1]: Run `no-mistakes axi respond --action approve` to accept this step and continue
EOF
}

# The same kind of run while its pipeline step is still running.
run_running_after_fix() {  # <branch> <run-id> <head> [<local-head> <submitted>]
  cat <<EOF
run:
  id: "$2"
  branch: $1
  status: running
  head: ${3:0:8}
  findings: none
  steps[4]{step,status,findings,duration_ms}:
    intent,completed,0,7
    rebase,completed,0,941
    review,completed,0,812000
    test,running,0,0
EOF
  [ -z "${5:-}" ] || branch_sync_block "$1" "$2" "$4" "$5" "$3"
}

branch_sync_block() {  # <branch> <run-id> <local-head> <submitted> <current-head>
  cat <<EOF
branch_sync:
  state: pipeline_owned
  changed: false
  local:
    branch: $1
    head: $3
    clean: true
  pipeline:
    run: "$2"
    status: running
    phase: pre_push
    submitted_head: $4
    current_head: $5
    pushed_head: ""
    pushed_at: 0
    push_generation: 0
  target:
    kind: ""
    remote: origin
    url: https://github.com/o/r.git
    ref: ""
  remote:
    observed_head: ""
    freshness: pipeline_push
    observed_at: 0
  relation: unknown
  safety: blocked_pipeline_owned
  pr_state: none
  note: the pipeline head has moved but has not been successfully pushed; do not make local follow-up commits yet
  next_action:
    code: continue_active_run
    command: no-mistakes axi status
EOF
}

# ---------------------------------------------------------------------------
# (a) active run-step is authoritative
test_active_run_is_authoritative() {
  reset_fakes
  local d; d=$(new_case active)
  make_repo_on_branch "$d/wt" fm/feat-a
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-a.meta" "window=fm:fm-feat-a" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-a)"
  local out; out=$(run_crew_state "$d" feat-a)
  assert_contains "$out" "state: working" "active run -> working"
  assert_contains "$out" "source: run-step" "active run -> run-step source"
  assert_contains "$out" "validating (running)" "active run reports the step"
  pass "active run-step is authoritative"
}

# (b) needs-decision log + a resumed (running/fixing) run = SUPERSEDED
test_stale_needs_decision_superseded() {
  reset_fakes
  local d; d=$(new_case superseded)
  make_repo_on_branch "$d/wt" fm/feat-b
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-b.meta" "window=fm:fm-feat-b" "worktree=$d/wt" "kind=ship"
  printf 'working: started\nneeds-decision: pick A or B\n' > "$d/state/feat-b.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-b)"
  local out; out=$(run_crew_state "$d" feat-b)
  assert_contains "$out" "state: working" "resumed run -> working despite needs-decision log"
  assert_contains "$out" "source: run-step" "resumed run -> run-step source"
  assert_contains "$out" "superseded" "stale needs-decision log flagged superseded"
  pass "stale needs-decision over active run is superseded"
}

# blocked log + a resumed run is also superseded
test_stale_blocked_superseded() {
  reset_fakes
  local d; d=$(new_case superseded-blocked)
  make_repo_on_branch "$d/wt" fm/feat-bb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-bb.meta" "window=fm:fm-feat-bb" "worktree=$d/wt" "kind=ship"
  printf 'blocked: waiting on review answer\n' > "$d/state/feat-bb.status"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-bb)"
  local out; out=$(run_crew_state "$d" feat-bb)
  assert_contains "$out" "state: working" "resumed run -> working despite blocked log"
  assert_contains "$out" "superseded" "stale blocked log flagged superseded"
  pass "stale blocked over active run is superseded"
}

# (c) genuine parked run + needs-decision log AGREE -> parked, NOT superseded
test_genuine_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked)
  make_repo_on_branch "$d/wt" fm/feat-c
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-c.meta" "window=fm:fm-feat-c" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-c.status"
  FM_FAKE_AXI_STATUS="$(run_parked fm/feat-c)"
  local out; out=$(run_crew_state "$d" feat-c)
  assert_contains "$out" "state: parked" "genuine parked run -> parked"
  assert_contains "$out" "source: run-step" "parked -> run-step source"
  assert_contains "$out" "2 finding(s)" "parked includes gate finding count"
  assert_contains "$out" "ask-user" "parked surfaces ask-user finding"
  assert_not_contains "$out" "superseded" "agreeing parked+needs-decision not flagged stale"
  pass "genuine parked run is not flagged superseded"
}

test_scalar_gate_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-scalar-gate)
  make_repo_on_branch "$d/wt" fm/feat-cs
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cs.meta" "window=fm:fm-feat-cs" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cs.status"
  FM_FAKE_AXI_STATUS="$(run_parked_scalar_gate_running fm/feat-cs)"
  local out; out=$(run_crew_state "$d" feat-cs)
  assert_contains "$out" "state: parked" "scalar gate wait -> parked"
  assert_contains "$out" "source: run-step" "scalar gate wait -> run-step source"
  assert_contains "$out" "parked at review" "scalar gate wait names the gate"
  assert_contains "$out" "1 finding(s)" "scalar gate wait includes finding count"
  assert_not_contains "$out" "superseded" "scalar gate wait not flagged stale"
  pass "scalar gate parked run is not flagged superseded"
}

test_gate_block_parked_not_superseded() {
  reset_fakes
  local d; d=$(new_case parked-gate-block)
  make_repo_on_branch "$d/wt" fm/feat-cb
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cb.meta" "window=fm:fm-feat-cb" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: review gate\n' > "$d/state/feat-cb.status"
  FM_FAKE_AXI_STATUS="$(run_parked_in_gate_block fm/feat-cb)"
  local out; out=$(run_crew_state "$d" feat-cb)
  assert_contains "$out" "state: parked" "gate block wait -> parked"
  assert_contains "$out" "source: run-step" "gate block wait -> run-step source"
  assert_contains "$out" "parked at review" "gate block wait names the gate"
  assert_contains "$out" "1 finding(s)" "gate block wait includes finding count"
  assert_not_contains "$out" "superseded" "gate block wait not flagged stale"
  pass "gate block parked run is not flagged superseded"
}

test_ci_ready_done_log_beats_monitoring_run() {
  reset_fakes
  local d; d=$(new_case ci-ready)
  make_repo_on_branch "$d/wt" fm/feat-ci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ci.meta" "window=fm:fm-feat-ci" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-ci.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ci)"
  local out; out=$(run_crew_state "$d" feat-ci)
  assert_contains "$out" "state: done" "ci-ready status log -> done"
  assert_contains "$out" "source: status-log" "ci-ready state comes from the status log"
  assert_contains "$out" "checks green" "ci-ready detail preserves the report"
  assert_not_contains "$out" "state: working" "ci-ready is not hidden by monitoring run"
  pass "ci-ready status log beats monitoring run"
}

# Regression for the PR #252 incident: the crew's own status log never got a
# "done: ... checks green" line (log_reports_ci_ready above does not apply),
# but the ci step's log tail shows CI is actually green and only waiting on
# merge/close. fm-crew-state must surface this as done, not "validating
# (running)", so a green PR is never silently absorbed as still-in-progress.
test_ci_monitoring_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-green)
  make_repo_on_branch "$d/wt" fm/feat-cigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cigreen.meta" "window=fm:fm-feat-cigreen" "worktree=$d/wt" "kind=ship"
  # No status-log line at all: the crew never reported its own checks-green line.
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cigreen)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
CI checks running, waiting for results...
all CI checks passed - still monitoring until merged or closed
EOF
)
  local out; out=$(run_crew_state "$d" feat-cigreen)
  assert_contains "$out" "state: done" "green ci-monitor run -> done"
  assert_contains "$out" "source: run-step" "green ci-monitor -> run-step source"
  assert_contains "$out" "checks green" "green ci-monitor detail mentions checks green"
  assert_not_contains "$out" "state: working" "green ci-monitor must not read as still validating"
  pass "ci-monitoring run with checks already green surfaces done"
}

test_top_level_ci_checks_green_surfaces_done() {
  reset_fakes
  local d; d=$(new_case top-level-ci-green)
  make_repo_on_branch "$d/wt" fm/feat-topcigreen
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topcigreen.meta" "window=fm:fm-feat-topcigreen" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_top_level_ci fm/feat-topcigreen)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topcigreen)
  assert_contains "$out" "state: done" "top-level ci with green log -> done"
  assert_contains "$out" "source: run-step" "top-level ci green -> run-step source"
  assert_contains "$out" "checks green" "top-level ci green detail mentions checks green"
  assert_not_contains "$out" "state: working" "top-level ci green must not stay working"
  pass "top-level ci status uses ci log green marker"
}

test_ci_monitoring_no_checks_terminal_surfaces_done() {
  reset_fakes
  local d; d=$(new_case ci-nochecks)
  make_repo_on_branch "$d/wt" fm/feat-cinochecks
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecks.meta" "window=fm:fm-feat-cinochecks" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecks)"
  FM_FAKE_CI_LOGS="no CI checks reported - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cinochecks)
  assert_contains "$out" "state: done" "terminal no-checks ci-monitor run -> done"
  assert_contains "$out" "no CI checks reported" "terminal no-checks ci-monitor detail names missing checks"
  assert_not_contains "$out" "checks green" "absence of checks is not a pass"
  pass "terminal no-checks ci-monitor marker surfaces done"
}

# The no-mistakes brief tells a worker whose checks never registered to stop with
# needs-decision, and no-mistakes keeps monitoring, so the run has not moved past
# that decision: it stays open rather than reading done or superseded.
test_ci_no_checks_open_decision_stays_parked() {
  reset_fakes
  local d; d=$(new_case ci-nochecks-decision)
  make_repo_on_branch "$d/wt" fm/feat-cinodecision
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinodecision.meta" "window=fm:fm-feat-cinodecision" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: CI did not register for PR https://github.com/o/r/pull/2\n' > "$d/state/feat-cinodecision.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinodecision)"
  FM_FAKE_CI_LOGS="no CI checks reported - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cinodecision)
  assert_contains "$out" "state: parked" "an open decision on missing checks must read as waiting on it"
  assert_contains "$out" "CI did not register" "the parked detail must carry the worker's decision"
  assert_not_contains "$out" "superseded" "an open decision on missing checks was flagged stale"
  assert_not_contains "$out" "state: done" "missing checks with an open decision must not read as ready"
  pass "terminal no-checks run with an open needs-decision stays parked on it"
}

# The no-mistakes brief's partial-skip finish line is the same CI-ready report as
# checks green, so an unreadable ci log must not hide the stopped worker.
test_ci_ready_partial_skip_log_beats_monitoring_run() {
  reset_fakes
  local d; d=$(new_case ci-ready-skips)
  make_repo_on_branch "$d/wt" fm/feat-ciskips
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ciskips.meta" "window=fm:fm-feat-ciskips" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 passed lint, test, skipped e2e\n' > "$d/state/feat-ciskips.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ciskips)"
  local out; out=$(run_crew_state "$d" feat-ciskips)
  assert_contains "$out" "state: done" "a partial-skip ready report -> done"
  assert_contains "$out" "source: status-log" "partial-skip ready state comes from the status log"
  assert_contains "$out" "skipped e2e" "partial-skip detail keeps the skipped checks"
  assert_not_contains "$out" "checks green" "skipped checks must never read as green"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  out=$(run_crew_state "$d" feat-ciskips)
  assert_contains "$out" "state: working" "a partial-skip report must not mask checks still running"
  pass "partial-skip ready status log beats a monitoring run"
}

test_ci_monitoring_green_then_rearm_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-rearm)
  make_repo_on_branch "$d/wt" fm/feat-cirearm
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirearm.meta" "window=fm:fm-feat-cirearm" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirearm)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirearm)
  assert_contains "$out" "state: working" "base-advance rearm marker -> working"
  assert_not_contains "$out" "state: done" "base-advance rearm marker must not read as done"
  assert_not_contains "$out" "checks green" "base-advance rearm marker must not read as checks green"
  pass "base-advance rearm after green stays working"
}

test_ci_monitoring_no_checks_yet_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-nochecks-yet)
  make_repo_on_branch "$d/wt" fm/feat-cinochecksyet
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cinochecksyet.meta" "window=fm:fm-feat-cinochecksyet" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cinochecksyet)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
no CI checks reported - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
no CI checks reported yet, waiting for checks to register...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cinochecksyet)
  assert_contains "$out" "state: working" "pending no-checks marker -> working"
  assert_not_contains "$out" "state: done" "pending no-checks marker must not read as done"
  assert_not_contains "$out" "checks green" "pending no-checks marker must not read as checks green"
  pass "pending no-checks ci-monitor marker stays working"
}

# While checks have yet to register, an open decision about them is the current
# state, and without one a stale ready line still cannot claim the PR is ready.
test_ci_checks_registration_wait_keeps_decision_open() {
  reset_fakes
  local d; d=$(new_case ci-registration-wait)
  make_repo_on_branch "$d/wt" fm/feat-ciregwait
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ciregwait.meta" "window=fm:fm-feat-ciregwait" "worktree=$d/wt" "kind=ship"
  printf 'needs-decision: CI checks did not register for PR https://github.com/o/r/pull/2\n' > "$d/state/feat-ciregwait.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ciregwait)"
  FM_FAKE_CI_LOGS="no CI checks reported yet, waiting for checks to register..."
  local out; out=$(run_crew_state "$d" feat-ciregwait)
  assert_contains "$out" "state: parked" "an open decision while checks have yet to register must read as waiting on it"
  assert_contains "$out" "did not register" "the parked detail must carry the worker's decision"
  assert_not_contains "$out" "superseded" "an open decision while checks have yet to register was flagged stale"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-ciregwait.status"
  out=$(run_crew_state "$d" feat-ciregwait)
  assert_contains "$out" "state: working" "a stale ready line must not override checks that have yet to register"
  assert_not_contains "$out" "state: done" "checks that have yet to register must not read as ready"
  pass "checks registration wait keeps an open decision and ignores a stale ready line"
}

test_ci_monitoring_still_waiting_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-waiting)
  make_repo_on_branch "$d/wt" fm/feat-ciwait
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-ciwait.meta" "window=fm:fm-feat-ciwait" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-ciwait)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  local out; out=$(run_crew_state "$d" feat-ciwait)
  assert_contains "$out" "state: working" "ci step still red -> working"
  assert_not_contains "$out" "checks green" "no green marker present -> no checks-green detail"
  pass "ci-monitoring run with checks not yet green stays working"
}

# A later merge-conflict auto-fix round after an earlier green reading must
# not be masked: the MOST RECENT marker in the log tail wins.
test_ci_monitoring_green_then_new_issue_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-green-then-issue)
  make_repo_on_branch "$d/wt" fm/feat-cirelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cirelapse.meta" "window=fm:fm-feat-cirelapse" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cirelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
issues detected: merge conflict - auto-fixing (attempt 2/10)...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cirelapse)
  assert_contains "$out" "state: working" "a later relapse marker must win over an earlier green one"
  assert_not_contains "$out" "state: done" "relapsed ci run must not read as done"
  pass "a fresh issue after an earlier green reading is not masked"
}

test_ci_ready_done_log_relapse_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-ready-then-relapse)
  make_repo_on_branch "$d/wt" fm/feat-cireadyrelapse
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cireadyrelapse.meta" "window=fm:fm-feat-cireadyrelapse" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cireadyrelapse.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/feat-cireadyrelapse)"
  FM_FAKE_CI_LOGS=$(cat <<'EOF'
all CI checks passed - still monitoring until merged or closed
base branch advanced (aaaaaaa..bbbbbbb), re-arming CI monitor timeout
CI checks running, waiting for results...
EOF
)
  local out; out=$(run_crew_state "$d" feat-cireadyrelapse)
  assert_contains "$out" "state: working" "a stale ready status must not mask a later CI relapse"
  assert_contains "$out" "source: run-step" "relapsed ci run remains run-step sourced"
  assert_not_contains "$out" "state: done" "relapsed ci run with stale done log must not read as done"
  pass "stale checks-green status log does not mask CI relapse"
}

test_ci_fixing_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case ci-fixing-after-green)
  make_repo_on_branch "$d/wt" fm/feat-cifixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cifixing.meta" "window=fm:fm-feat-cifixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-cifixing.status"
  FM_FAKE_AXI_STATUS="$(run_ci_fixing fm/feat-cifixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-cifixing)
  assert_contains "$out" "state: working" "ci fixing step must stay working"
  assert_contains "$out" "source: run-step" "ci fixing remains run-step sourced"
  assert_not_contains "$out" "state: done" "ci fixing must not read as checks-green done"
  pass "ci fixing is not overridden by an earlier green marker"
}

test_top_level_fixing_ci_running_after_green_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-ci-running)
  make_repo_on_branch "$d/wt" fm/feat-topfixingci
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixingci.meta" "window=fm:fm-feat-topfixingci" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_fixing_ci_running fm/feat-topfixingci)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixingci)
  assert_contains "$out" "state: working" "top-level fixing with ci running must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing with ci running remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not use stale green marker"
  pass "top-level fixing is not overridden by a stale ci running row"
}

test_top_level_fixing_done_log_stays_working() {
  reset_fakes
  local d; d=$(new_case top-level-fixing-done-log)
  make_repo_on_branch "$d/wt" fm/feat-topfixing
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-topfixing.meta" "window=fm:fm-feat-topfixing" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/2 checks green\n' > "$d/state/feat-topfixing.status"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-topfixing)"
  FM_FAKE_CI_LOGS="all CI checks passed - still monitoring until merged or closed"
  local out; out=$(run_crew_state "$d" feat-topfixing)
  assert_contains "$out" "state: working" "top-level fixing must stay working"
  assert_contains "$out" "source: run-step" "top-level fixing remains run-step sourced"
  assert_contains "$out" "validating (fixing)" "top-level fixing keeps fixing detail"
  assert_not_contains "$out" "state: done" "top-level fixing must not read as stale checks-green done"
  pass "top-level fixing is not overridden by a stale done log"
}

# (d) terminal run-step is authoritative
test_terminal_passed() {
  reset_fakes
  local d; d=$(new_case passed)
  make_repo_on_branch "$d/wt" fm/feat-d
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-d.meta" "window=fm:fm-feat-d" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-d)"
  local out; out=$(run_crew_state "$d" feat-d)
  assert_contains "$out" "state: done" "passed run -> done"
  assert_contains "$out" "source: run-step" "passed -> run-step source"
  assert_not_contains "$out" "merged/closed" "a passed run says nothing about its PR, which may still be open"
  pass "terminal passed run is authoritative"
}

test_terminal_failed() {
  reset_fakes
  local d; d=$(new_case failed)
  make_repo_on_branch "$d/wt" fm/feat-e
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-e.meta" "window=fm:fm-feat-e" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_failed fm/feat-e)"
  local out; out=$(run_crew_state "$d" feat-e)
  assert_contains "$out" "state: failed" "failed run -> failed"
  assert_contains "$out" "source: run-step" "failed -> run-step source"
  pass "terminal failed run is authoritative"
}

# As no-mistakes v1.106.1 printed runs 01M8V5BX... and 01M8RECJ...: every step
# done, then the wait for CI ended by a stopping daemon or by a new push.
run_ended_in_ci() {  # <branch> <failed|cancelled> <error> [<ci-status>]
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: $2
  head: "${FM_FAKE_RUN_HEAD:-abc1234}"
  pr: "https://github.com/o/r/pull/1"
  steps[4]{step,status,findings,duration_ms}:
    review,completed,0,0
    push,completed,0,0
    pr,completed,0,0
    ci,${4:-failed},0,0
outcome: $2
error: $3
EOF
}

test_run_that_ended_without_a_verdict_is_not_failed() {
  local d error out gen ci
  reset_fakes
  d=$(new_case no-verdict)
  make_repo_on_branch "$d/wt" fm/feat-nv
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-nv.meta" "window=fm:fm-feat-nv" "worktree=$d/wt" "kind=ship" "harness=claude"
  for error in "daemon shutting down" "daemon crashed during execution"; do
    FM_FAKE_AXI_STATUS="$(run_ended_in_ci fm/feat-nv failed "$error")"
    out=$(run_crew_state "$d" feat-nv)
    assert_contains "$out" "state: blocked" "a stopped daemon was reported as a failed validation ($error)"
    assert_contains "$out" "check its CI and merge state" "nobody is told to look at the unwatched PR ($error)"
  done
  FM_FAKE_AXI_STATUS="$(run_ended_in_ci fm/feat-nv failed "daemon shutting down" pending)"
  assert_contains "$(run_crew_state "$d" feat-nv)" "state: failed" "a run stopped before its ci step passed as validated"
  FM_FAKE_AXI_STATUS="$(run_ended_in_ci fm/feat-nv failed "ci: checks failed")"
  assert_contains "$(run_crew_state "$d" feat-nv)" "state: failed" "a real ci failure was excused"

  # A cancelled run, before its ci step or in it, judged nothing, so neither the
  # run nor the worker's own "checks green" may make the task read failed or done.
  printf 'done: PR https://github.com/o/r/pull/1 checks green\n' > "$d/state/feat-nv.status"
  for ci in pending failed; do
    FM_FAKE_AXI_STATUS="$(run_ended_in_ci fm/feat-nv cancelled '"cancelled: superseded by new push"' "$ci")"
    FM_FAKE_BUSY=1
    gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-nv)
    "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-nv busy --gen "$gen" \
      --source claude-hook --event user-prompt-submit
    out=$(run_crew_state "$d" feat-nv)
    assert_contains "$out" "state: working" "a worker that replaced its run was not reported working (ci $ci)"
    assert_contains "$out" "run cancelled, not validated" "a busy worker hid its cancelled run (ci $ci)"
    arm_idle_record "$d/state" feat-nv
    FM_FAKE_BUSY=0
    out=$(run_crew_state "$d" feat-nv)
    assert_contains "$out" "run cancelled, not validated" "a cancelled run was not called unvalidated (ci $ci)"
    assert_not_contains "$out" "state: done" "a cancelled run read as done from the worker's own report (ci $ci)"
    assert_not_contains "$out" "state: failed" "a cancelled run was reported as a failed validation (ci $ci)"
  done
  pass "a cancelled run is neither failed nor done, and a daemon that stopped during ci is no failed validation"
}

# Newer no-mistakes result words must never read as unknown.
test_terminal_newer_outcomes() {
  local outcome n=0
  for outcome in passed-with-override passed-with-skips; do
    n=$((n + 1))
    reset_fakes
    local d; d=$(new_case "newer-outcome-$n")
    make_repo_on_branch "$d/wt" "fm/feat-newer-$n"
    make_fakebin "$d" >/dev/null
    fm_write_meta "$d/state/feat-newer-$n.meta" "window=fm:fm-feat-newer-$n" "worktree=$d/wt" "kind=ship"
    FM_FAKE_AXI_STATUS="$(run_outcome "fm/feat-newer-$n" "$outcome")"
    local out; out=$(run_crew_state "$d" "feat-newer-$n")
    assert_contains "$out" "state: done" "$outcome run -> done"
    assert_contains "$out" "source: run-step" "$outcome -> run-step source"
    assert_contains "$out" "run $outcome" "$outcome is named in the detail"
  done
  pass "passed-with-override and passed-with-skips read as done"
}

# With the ci step skipped nothing watched the PR's checks or its merge, so a
# terminal outcome must not be reported as a merge or as green checks, and an
# open decision about that skip stays open.
test_terminal_ci_skipped_claims_no_merge_or_green() {
  local outcome n=0 d out
  for outcome in passed passed-with-skips; do
    n=$((n + 1))
    reset_fakes
    d=$(new_case "ci-skipped-$n")
    make_repo_on_branch "$d/wt" "fm/feat-ciskip-$n"
    make_fakebin "$d" >/dev/null
    fm_write_meta "$d/state/feat-ciskip-$n.meta" "window=fm:fm-feat-ciskip-$n" "worktree=$d/wt" "kind=ship"
    FM_FAKE_AXI_STATUS="$(run_outcome_ci_skipped "fm/feat-ciskip-$n" "$outcome")"
    out=$(run_crew_state "$d" "feat-ciskip-$n")
    assert_contains "$out" "state: done" "$outcome with ci skipped -> done"
    assert_contains "$out" "ci step skipped" "$outcome with ci skipped must say the ci step was skipped"
    assert_not_contains "$out" "merged/closed" "$outcome with ci skipped claimed a merge nothing monitored"
    assert_not_contains "$out" "checks green" "$outcome with ci skipped claimed green checks"
    printf 'needs-decision: local verification failed on the final PR head\n' > "$d/state/feat-ciskip-$n.status"
    out=$(run_crew_state "$d" "feat-ciskip-$n")
    assert_contains "$out" "state: parked" "an open decision after a skipped-CI run must read as waiting on it"
    assert_contains "$out" "local verification failed" "the parked detail must carry the worker's decision"
    assert_not_contains "$out" "superseded" "an open decision after a skipped-CI run was flagged stale"
    printf 'blocked: local verification failed on the final PR head\n' > "$d/state/feat-ciskip-$n.status"
    out=$(run_crew_state "$d" "feat-ciskip-$n")
    assert_contains "$out" "state: blocked" "a local-verification blocker after a skipped-CI run must read as blocked"
    assert_contains "$out" "local verification failed" "the blocked detail must carry the worker's report"
    assert_not_contains "$out" "superseded" "a blocker after a skipped-CI run was flagged stale"
  done
  pass "terminal run with a skipped ci step claims no merge or green checks"
}

test_terminal_ci_monitor_interrupted() {
  reset_fakes
  local d; d=$(new_case ci-monitor-interrupted)
  make_repo_on_branch "$d/wt" fm/feat-cmi
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-cmi.meta" "window=fm:fm-feat-cmi" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_outcome fm/feat-cmi ci-monitor-interrupted)"
  local out; out=$(run_crew_state "$d" feat-cmi)
  assert_contains "$out" "state: blocked" "interrupted CI monitoring needs firstmate to check the PR"
  assert_contains "$out" "source: run-step" "ci-monitor-interrupted -> run-step source"
  assert_contains "$out" "PR still open" "detail says the PR is still open"
  pass "ci-monitor-interrupted reads as blocked, not unknown"
}

# (e) another branch's run: `axi status` in the worktree is branch-scoped - it
# answers with the checked-out branch's active run, else that branch's most
# recent run, and with another branch's run only when this branch has none (the
# routine answer while other crews validate the same underlying repo, since they
# share ONE no-mistakes repo registration). That answer never stands in for this
# crew: not its step, and not its ci log, which here would read as still running.
# Nor is the plain `no-mistakes runs` listing parsed for a run the structured
# answer did not give, so its row naming this branch changes nothing.
test_other_branch_run_ignored() {
  reset_fakes
  local d short; d=$(new_case otherbranch)
  make_repo_on_branch "$d/wt" fm/feat-g
  short=$(git -C "$d/wt" rev-parse --short=7 HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-g.meta" "window=fm:fm-feat-g" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'done: implemented, ready to validate\n' > "$d/state/feat-g.status"
  FM_FAKE_AXI_STATUS="$(run_ci_monitoring fm/some-other)"
  FM_FAKE_CI_LOGS="CI checks running, waiting for results..."
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/some-other aaaaaaa  2026-07-02 22:10
  running    fm/feat-g ${short}  2026-07-02 22:05
EOF
)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-g
  local out; out=$(run_crew_state "$d" feat-g)
  assert_not_contains "$out" "source: run-step" "another branch's run not misattributed"
  assert_not_contains "$out" "state: working" "another branch's ci log does not read as this crew's work"
  assert_contains "$out" "source: status-log" "no own run -> falls back to status-log"
  assert_contains "$out" "state: done" "falls back to the log verb"
  pass "another branch's run is ignored, falls back"
}

# (f) no run for this crew + a busy pane -> working via pane
test_no_run_busy_pane() {
  reset_fakes
  local d; d=$(new_case busy)
  make_repo_on_branch "$d/wt" fm/feat-h
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h.meta" "window=fm:fm-feat-h" "worktree=$d/wt" "kind=ship" "harness=claude"
  # No matching run anywhere. The busy verdict comes from the crew's own
  # semantic lifecycle record (bin/fm-busy-lib.sh), not from rendered text.
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-h)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-h busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-h)
  assert_contains "$out" "state: working" "busy record -> working"
  assert_contains "$out" "source: pane" "busy record -> pane source"
  assert_contains "$out" "claude-hook" "the working verdict names its semantic source"
  pass "no run + a busy semantic record reads working, attributed to its source"
}

# A converted adapter must NOT read working from rendered footer text: the
# redesign removed that dependency, so a pane painting "esc to interrupt" with
# no semantic record is unknown, never working and never silently idle.
test_no_run_footer_text_alone_is_not_working() {
  reset_fakes
  local d; d=$(new_case busy-footer-only)
  make_repo_on_branch "$d/wt" fm/feat-h2
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h2.meta" "window=fm:fm-feat-h2" "worktree=$d/wt" "kind=ship" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  printf 'done: stale completion event\n' > "$d/state/feat-h2.status"
  local out; out=$(run_crew_state "$d" feat-h2)
  assert_not_contains "$out" "state: working" "a footer alone must not read working for a converted adapter"
  assert_contains "$out" "state: unknown" "no semantic record -> unknown"
  assert_not_contains "$out" "source: status-log" "unknown semantic state must not fall through to a stale log"
  pass "a converted adapter never reads working from rendered footer text"
}

# Grok keeps its isolated temporary rendered-tail fallback until its structured
# lifecycle is live-verified, so a grok crew still reads working from its own
# verified signature.
test_no_run_grok_uses_isolated_fallback() {
  reset_fakes
  local d; d=$(new_case busy-grok)
  make_repo_on_branch "$d/wt" fm/feat-h3
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-h3.meta" "window=fm:fm-feat-h3" "worktree=$d/wt" "kind=ship" "harness=grok"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=1
  FM_FAKE_BUSY_TEXT='Ctrl+c:cancel'
  export FM_FAKE_BUSY_TEXT
  local out; out=$(run_crew_state "$d" feat-h3)
  assert_contains "$out" "state: working" "grok busy tail -> working"
  assert_contains "$out" "grok-regex" "the grok verdict names its isolated fallback source"
  pass "grok still reads working through its isolated rendered-tail fallback"
}

test_no_run_herdr_unknown_uses_backend_capture() {
  command -v jq >/dev/null 2>&1 || { pass "herdr pane fallback skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-busy)
  make_repo_on_branch "$d/wt" fm/feat-herdr
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr.meta" "window=default:w1:p2" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_BUSY=1
  FM_FAKE_HERDR_AGENT_STATUS=working
  local out; out=$(run_crew_state "$d" feat-herdr)
  assert_contains "$out" "state: working" "herdr native busy -> working"
  assert_contains "$out" "source: pane" "herdr native busy -> pane source"
  assert_contains "$out" "herdr-native" "the herdr verdict names its native source"
  pass "herdr's native busy verdict reads working with no record present"
}

# Herdr reads a Claude turn only a moment after its UserPromptSubmit hook has
# written busy, so a fresh busy record outranks a native idle. An older one
# yields to it: Claude fires no hook when a turn is interrupted, and that
# leftover record would otherwise keep an idle worker reading working.
test_no_run_herdr_idle_ends_only_a_settled_claude_record() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle record test skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-busy-record)
  make_repo_on_branch "$d/wt" fm/feat-herdr-idle
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-idle.meta" "window=default:w1:p3" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-idle)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-idle busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-herdr-idle)
  assert_contains "$out" "state: working" "a turn that just opened stays working while herdr still reads idle"
  assert_contains "$out" "claude-hook" "the fresh record decides"
  printf 'v1 gen=%s seq=9 state=busy source=claude-hook event=user-prompt-submit ts=%s\n' \
    "$gen" "$(( $(date +%s) - 60 ))" > "$d/state/feat-herdr-idle.busy-state"
  out=$(run_crew_state "$d" feat-herdr-idle)
  assert_not_contains "$out" "state: working" "an interrupted turn's leftover busy record must not read working"
  assert_contains "$out" "state: unknown" "with no status log the idle worker reads unknown"
  pass "herdr's idle ends a Claude busy record only once it is past the turn-start lag"
}

# An open question or permission prompt keeps Claude's turn, and so its busy
# record, open; only Herdr's native blocked tells it apart from work. Herdr
# reports a Cursor pane blocked in every state, so the reading is Claude's only.
test_no_run_herdr_claude_question_reads_blocked() {
  command -v jq >/dev/null 2>&1 || { pass "herdr blocked test skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-blocked)
  make_repo_on_branch "$d/wt" fm/feat-herdr-q
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-q.meta" "window=default:w1:p5" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_HERDR_AGENT_STATUS=blocked
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-q)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-q busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-herdr-q)
  assert_contains "$out" "state: blocked" "an open Claude question reads blocked, not working"
  assert_contains "$out" "source: pane" "the verdict comes from the pane"
  fm_write_meta "$d/state/feat-herdr-q.meta" "window=default:w1:p5" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=cursor"
  out=$(run_crew_state "$d" feat-herdr-q)
  assert_not_contains "$out" "state: blocked" "herdr's constant blocked for a Cursor pane is not a question"
  pass "a Claude worker with an open question reads blocked, a Cursor pane's constant blocked does not"
}

# A Herdr pane that outlives its agent (the harness exited or was killed) is an
# exited worker, even while a leftover busy record or status log says working.
# A log that already says how the worker stopped still wins, so a reported
# outcome is never hidden. A secondmate keeps its status-log reading, so its
# watcher still re-surfaces a declared pause.
test_no_run_herdr_agentless_pane_reads_exited() {
  command -v jq >/dev/null 2>&1 || { pass "herdr exited test skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-exited)
  make_repo_on_branch "$d/wt" fm/feat-herdr-x
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-x.meta" "window=default:w1:p6" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  printf 'working: implementing\n' > "$d/state/feat-herdr-x.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_HERDR_AGENT_STATUS=none
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-x)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-x busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" feat-herdr-x)
  assert_contains "$out" "state: exited" "a pane with no agent reads exited"
  assert_contains "$out" "source: pane" "the verdict comes from the pane"
  printf 'done: report ready\n' >> "$d/state/feat-herdr-x.status"
  out=$(run_crew_state "$d" feat-herdr-x)
  assert_contains "$out" "state: done" "an agent-less pane whose log says done still reads done"
  assert_contains "$out" "source: status-log" "the reported outcome comes from the status log"
  fm_write_meta "$d/state/feat-herdr-x.meta" "window=default:w1:p6" "worktree=$d/wt" "kind=secondmate" \
    "backend=herdr" "harness=claude" "home=$d/wt"
  printf 'paused: holding for the upstream tool release\n' > "$d/state/feat-herdr-x.status"
  out=$(run_crew_state "$d" feat-herdr-x)
  assert_contains "$out" "state: paused" "an agent-less secondmate pane keeps its status-log pause"
  assert_contains "$out" "source: status-log" "a secondmate is read from its status log"
  pass "an agent-less Herdr pane reads exited, never working from a leftover record or log; a reported outcome or a secondmate keeps its log"
}

# The record must not mask a genuinely idle or human-blocked agent: an idle
# record with idle agent_status still reads not-busy.
test_no_run_herdr_idle_agent_status_and_idle_record_stays_idle() {
  command -v jq >/dev/null 2>&1 || { pass "herdr idle+idle-record skipped without jq"; return; }
  reset_fakes
  local d; d=$(new_case herdr-idle-idle-record)
  make_repo_on_branch "$d/wt" fm/feat-herdr-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-herdr-stopped.meta" "window=default:w1:p4" "worktree=$d/wt" "kind=ship" \
    "backend=herdr" "harness=claude"
  printf 'working: implementing\n' > "$d/state/feat-herdr-stopped.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  FM_FAKE_HERDR_AGENT_STATUS=idle
  FM_FAKE_HERDR_BUSY=0
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-herdr-stopped)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-herdr-stopped idle --gen "$gen" \
    --source claude-hook --event stop
  local out; out=$(run_crew_state "$d" feat-herdr-stopped)
  assert_not_contains "$out" "source: pane" "an idle record must not read as busy"
  assert_contains "$out" "source: status-log" "an idle record falls to the status log"
  pass "an idle record with idle agent_status stays not-busy (no regression for a human-blocked agent)"
}

# (g) no run + idle pane -> the status-log verb, as-is
test_no_run_idle_pane_uses_log() {
  reset_fakes
  local d; d=$(new_case idle)
  make_repo_on_branch "$d/wt" fm/feat-i
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-i.meta" "window=fm:fm-feat-i" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'needs-decision: which database?\n' > "$d/state/feat-i.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-i
  local out; out=$(run_crew_state "$d" feat-i)
  assert_contains "$out" "state: parked" "needs-decision log -> parked"
  assert_contains "$out" "source: status-log" "idle pane -> status-log source"
  pass "no run + idle pane uses the status-log verb"
}

test_no_run_idle_pane_uses_keyed_log() {
  reset_fakes
  local d; d=$(new_case keyed-idle)
  make_repo_on_branch "$d/wt" fm/feat-keyed
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-keyed.meta" "window=fm:fm-feat-keyed" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'needs-decision [key=q1]: which database?\n' > "$d/state/feat-keyed.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-keyed
  local out; out=$(run_crew_state "$d" feat-keyed)
  assert_contains "$out" "state: parked" "keyed needs-decision log -> parked"
  assert_contains "$out" "which database?" "key token is excluded from status detail"
  pass "no run + idle pane parses keyed status syntax"
}

# (g') no run + idle pane on a DECLARED external-wait pause -> state: paused, so a
# supervisor reading the crew sees a distinct pause (and its reason) rather than a
# wedge-suspect idle. This is the reader half the watcher/daemon build on.
test_no_run_idle_pane_paused() {
  reset_fakes
  local d; d=$(new_case paused)
  make_repo_on_branch "$d/wt" fm/feat-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-pause.meta" "window=fm:fm-feat-pause" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'paused: holding for the upstream tool release\n' > "$d/state/feat-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-pause
  local out; out=$(run_crew_state "$d" feat-pause)
  assert_contains "$out" "state: paused" "paused log -> paused"
  assert_contains "$out" "source: status-log" "idle pause -> status-log source"
  assert_contains "$out" "holding for the upstream tool release" "the pause reason is carried in the detail"
  pass "no run + idle pane on a paused: status reports state: paused with its reason"
}

test_no_run_idle_pane_custom_paused_verb() {
  reset_fakes
  local d; d=$(new_case custom-paused)
  make_repo_on_branch "$d/wt" fm/feat-custom-pause
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-custom-pause.meta" "window=fm:fm-feat-custom-pause" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'awaiting: vendor maintenance window\n' > "$d/state/feat-custom-pause.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" feat-custom-pause
  local out; out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: paused" "custom paused verb -> paused"
  assert_contains "$out" "source: status-log" "custom paused verb -> status-log source"
  assert_contains "$out" "vendor maintenance window" "custom pause preserves its reason"
  printf 'paused: default verb no longer selected\n' > "$d/state/feat-custom-pause.status"
  out=$(FM_CLASSIFY_PAUSED_VERB=awaiting run_crew_state "$d" feat-custom-pause)
  assert_contains "$out" "state: unknown" "custom paused verb replaces the default"
  pass "no run + idle pane honors the configured paused verb"
}

# A trailing keyed resolved: event is a decision-CLOSING event, not a run-state
# verb. It must never become the current state or leak its resolution prose as the
# detail: a healthy idle secondmate that just closed a keyed decision falls through
# to the idle default (unknown/none), not `unknown` with the resolution note as its
# `doing`. Regression for the bearings render bug where such a secondmate showed
# state=unknown with resolution prose. The one-owner keyed fold in fm-classify-lib.sh
# is untouched; this only stops the deriver from reading a non-state event as state.
test_no_run_idle_secondmate_resolved_event_not_state() {
  reset_fakes
  local d; d=$(new_case resolved-idle)
  mkdir -p "$d/wt"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/mate.meta" "window=fm:fm-mate" "worktree=$d/wt" "kind=secondmate" "home=$d/wt"
  printf 'needs-decision [key=race]: pick subscribe order\n' > "$d/state/mate.status"
  printf 'resolved [key=race]: went with subscribe-before-write\n' >> "$d/state/mate.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_BUSY=0
  local out; out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: unknown" "resolved-then-idle secondmate is not a spurious run-state"
  assert_contains "$out" "source: none" "a resolved event is not treated as a status-log state source"
  assert_not_contains "$out" "subscribe-before-write" "resolution prose must not leak into the detail"
  # A bare (non-keyed) resolved: closes the default key and behaves the same.
  printf 'blocked: waiting on infra\nresolved: infra access granted\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "source: none" "a bare resolved: is not a state source either"
  assert_not_contains "$out" "infra access granted" "bare resolution prose must not leak into the detail"
  # Control: a genuine trailing state verb still renders from the log.
  printf 'working: reconciling routed items\n' > "$d/state/mate.status"
  out=$(run_crew_state "$d" mate)
  assert_contains "$out" "state: working" "a real trailing state verb still renders"
  assert_contains "$out" "reconciling routed items" "a real state line still carries its detail"
  pass "a trailing resolved: event does not corrupt state render (idle stays idle)"
}

test_dead_window_ignores_stale_status_log() {
  reset_fakes
  local d; d=$(new_case dead-window)
  make_repo_on_branch "$d/wt" fm/feat-dead
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead.meta" "window=fm:fm-feat-dead" "worktree=$d/wt" "kind=ship"
  printf 'done: old completion event\n' > "$d/state/feat-dead.status"
  FM_FAKE_AXI_STATUS=""
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead)
  assert_contains "$out" "state: unknown" "dead window -> unknown"
  assert_contains "$out" "source: none" "dead window -> none source"
  assert_not_contains "$out" "source: status-log" "dead window does not reuse stale log"
  pass "dead window ignores stale status log"
}

# A closed/unreadable pane must NOT mask an authoritative run-step: judge by the
# run-step, not the shell. The common case is a finished crew whose agent has
# exited and closed its window (the normal gap between completion and teardown) -
# it must still report its terminal run-step state (e.g. done), never unknown.
test_dead_window_still_reports_terminal_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-done)
  make_repo_on_branch "$d/wt" fm/feat-dead-done
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-done.meta" "window=fm:fm-feat-dead-done" "worktree=$d/wt" "kind=ship"
  printf 'done: PR https://github.com/o/r/pull/3 checks green\n' > "$d/state/feat-dead-done.status"
  FM_FAKE_AXI_STATUS="$(run_passed fm/feat-dead-done)"
  FM_FAKE_TMUX_MISSING=1   # the crew's window has closed
  local out; out=$(run_crew_state "$d" feat-dead-done)
  assert_contains "$out" "state: done" "closed pane still reports terminal run-step done"
  assert_contains "$out" "source: run-step" "closed pane does not mask the run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with a run must never be unknown"
  pass "closed pane still reports a terminal run-step"
}

# The same for an active run: an agent pane that crashed mid-validation while the
# daemon-backed run continues must report the live run-step, not unknown.
test_dead_window_still_reports_active_run_step() {
  reset_fakes
  local d; d=$(new_case dead-window-active)
  make_repo_on_branch "$d/wt" fm/feat-dead-act
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-dead-act.meta" "window=fm:fm-feat-dead-act" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS="$(run_running fm/feat-dead-act)"
  FM_FAKE_TMUX_MISSING=1
  local out; out=$(run_crew_state "$d" feat-dead-act)
  assert_contains "$out" "state: working" "closed pane still reports active run-step"
  assert_contains "$out" "source: run-step" "closed pane does not mask the active run-step"
  assert_not_contains "$out" "state: unknown" "closed pane with an active run must never be unknown"
  pass "closed pane still reports an active run-step"
}

test_no_timeout_uses_perl_bound() {
  reset_fakes
  local d toolbin out start elapsed calls_file calls
  d=$(new_case no-timeout)
  make_repo_on_branch "$d/wt" fm/feat-timeout
  make_fakebin "$d" >/dev/null
  calls_file="$d/no-mistakes.calls"
  : > "$calls_file"
  cat > "$d/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_NM_CALLS:-/dev/null}"
while :; do :; done
SH
  chmod +x "$d/fakebin/no-mistakes"
  toolbin=$(make_no_timeout_toolbin "$d")
  fm_write_meta "$d/state/feat-timeout.meta" "window=fm:fm-feat-timeout" "worktree=$d/wt" "kind=ship" \
    "harness=claude"
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" feat-timeout)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" feat-timeout busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  start=$SECONDS
  out=$(FM_FAKE_NM_CALLS="$calls_file" PATH="$d/fakebin:$toolbin" FM_STATE_OVERRIDE="$d/state" FM_CREW_STATE_NM_TIMEOUT=1 "$CREW_STATE" feat-timeout)
  elapsed=$((SECONDS - start))
  assert_contains "$out" "state: working" "timed-out no-mistakes falls back to pane"
  assert_contains "$out" "source: pane" "timed-out no-mistakes -> pane source"
  [ "$elapsed" -lt 5 ] || fail "perl timeout did not bound no-mistakes calls (elapsed ${elapsed}s)"
  calls=$(awk 'END { print NR + 0 }' "$calls_file" 2>/dev/null || echo 0)
  [ "$calls" -eq 1 ] || fail "empty no-mistakes status triggered extra lookups ($calls calls)"
  pass "no timeout command uses perl bound"
}

# (i) kind=scout skips the run lookup entirely (its deliverable is a report).
test_scout_skips_run_lookup() {
  reset_fakes
  local d; d=$(new_case scout)
  make_repo_on_branch "$d/wt" fm/scout-j
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/scout-j.meta" "window=fm:fm-scout-j" "worktree=$d/wt" "kind=scout" \
    "harness=claude"
  # Even if a run existed on this branch, a scout must not read it.
  FM_FAKE_AXI_STATUS="$(run_running fm/scout-j)"
  FM_FAKE_BUSY=1
  local gen; gen=$("$ROOT/bin/fm-busy-event.sh" arm "$d/state" scout-j)
  "$ROOT/bin/fm-busy-event.sh" apply "$d/state" scout-j busy --gen "$gen" \
    --source claude-hook --event user-prompt-submit
  local out; out=$(run_crew_state "$d" scout-j)
  assert_not_contains "$out" "source: run-step" "scout ignores no-mistakes run-step"
  assert_contains "$out" "source: pane" "scout reads its semantic busy state"
  pass "scout skips the run lookup"
}

# (j) torn-down worktree and missing meta are graceful (unknown/none, exit 0)
test_torn_down_worktree() {
  reset_fakes
  local d; d=$(new_case torndown)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/gone-k.meta" "window=fm:fm-gone-k" "worktree=$d/no-such-worktree" "kind=ship"
  local out rc
  out=$(run_crew_state "$d" gone-k); rc=$?
  expect_code 0 "$rc" "torn-down worktree exits 0"
  assert_contains "$out" "state: unknown" "torn-down -> unknown"
  assert_contains "$out" "source: none" "torn-down -> none source"
  pass "torn-down worktree is handled gracefully"
}

test_missing_meta() {
  reset_fakes
  local d; d=$(new_case nometa)
  make_fakebin "$d" >/dev/null
  local out rc
  out=$(run_crew_state "$d" ghost-z); rc=$?
  expect_code 0 "$rc" "missing meta exits 0"
  assert_contains "$out" "state: unknown" "missing meta -> unknown"
  assert_contains "$out" "source: none" "missing meta -> none source"
  pass "missing meta is handled gracefully"
}

# (k) crew_is_provably_working end-to-end over the REAL fm-crew-state.sh (not a
# canned fake verdict, unlike tests/fm-watch-triage.test.sh's classifier
# coverage). A resumed validation - an earlier failed run on the branch, and a
# live run still validating after the pipeline moved its head - must be absorbed
# by the watcher as working, never surfaced as the earlier failure; while a crew
# with genuinely no run and an idle pane must still surface (the safety property
# the absorb rule must never widen away).
test_provably_working_resumed_validation() {
  reset_fakes
  local d local_head pipe_head; d=$(new_case provably-working-resumed)
  make_repo_on_branch "$d/wt" fm/feat-provable
  local_head=$(git -C "$d/wt" rev-parse HEAD)
  pipe_head=$(make_pipeline_head "$d" "$d/wt" fix)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-provable.meta" "window=fm:fm-feat-provable" "worktree=$d/wt" "kind=ship"
  FM_FAKE_AXI_STATUS=$(run_running_after_fix fm/feat-provable 01LIVE "$pipe_head" "$local_head" "$local_head")
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running    fm/feat-provable ${pipe_head:0:8}  2026-09-02 19:13
  failed     fm/feat-provable ${local_head:0:8}  2026-09-02 16:05
EOF
)"
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-provable \
    || fail "a resumed validation's live run was not treated as provably working"
  pass "crew_is_provably_working absorbs a resumed validation's live run"
}

test_not_provably_working_when_stopped() {
  reset_fakes
  local d; d=$(new_case provably-working-stopped)
  make_repo_on_branch "$d/wt" fm/feat-stopped
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/feat-stopped.meta" "window=fm:fm-feat-stopped" "worktree=$d/wt" "kind=ship"
  # The only run `axi status` can offer belongs to someone else, so this branch
  # has none (it never validated) - the only remaining signal is the pane,
  # which is idle.
  FM_FAKE_AXI_STATUS="$(run_running fm/other-crew)"
  FM_FAKE_RUNS_LIST="$(cat <<'EOF'
  running    fm/other-crew aaaaaaa  2026-07-02 22:10
EOF
)"
  FM_FAKE_BUSY=0
  PATH="$d/fakebin:$PATH" FM_STATE_OVERRIDE="$d/state" crew_is_provably_working feat-stopped \
    && fail "a stopped crew with no run anywhere and an idle pane was treated as provably working"
  pass "crew_is_provably_working still surfaces a genuinely stopped crew (safety property preserved)"
}

# Usage error (no id) is the one non-zero exit.
test_usage_error() {
  reset_fakes
  local rc
  "$CREW_STATE" >/dev/null 2>&1; rc=$?
  expect_code 2 "$rc" "no-arg usage error exits 2"
  pass "usage error exits 2"
}

# Head-binding: same branch name with a rewritten/diverged worktree tip must not
# attribute a historical no-mistakes run (multi-stage branch reuse incident).
test_historical_same_branch_rewritten_head_not_current() {
  reset_fakes
  local d old_head new_head out
  d=$(new_case rewritten-head)
  make_repo_on_branch "$d/wt" fm/todo-flag
  old_head=$(git -C "$d/wt" rev-parse HEAD)
  # Simulate a rebase rewrite: orphan new history on the same branch name.
  git -C "$d/wt" checkout -q --orphan tmp-rewrite
  git -C "$d/wt" commit -q --allow-empty -m 'rewritten tip'
  git -C "$d/wt" branch -q -M fm/todo-flag
  new_head=$(git -C "$d/wt" rev-parse HEAD)
  [ "$old_head" != "$new_head" ] || fail "rewrite did not produce a new head"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/wishlist.meta" "window=fm:fm-wishlist" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: stage 2 setup complete rebased onto merged #76\n' > "$d/state/wishlist.status"
  # Historical run still reports the pre-rewrite head on the reused branch.
  FM_FAKE_RUN_HEAD="$old_head"
  FM_FAKE_AXI_STATUS="$(run_parked fm/todo-flag)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" wishlist
  out=$(run_crew_state "$d" wishlist)
  assert_not_contains "$out" "source: run-step" "historical rewritten head must not use run-step"
  assert_not_contains "$out" "parked at" "historical parked run must not mask current state"
  assert_contains "$out" "source: status-log" "falls back to status-log after head mismatch"
  assert_contains "$out" "state: working" "status-log working: remains current"
  pass "historical same-branch rewritten head is not attributed as current"
}

# Head-binding: an active pipeline whose run head is a descendant of the local
# tip (fix commits on the same history) remains current.
test_active_run_descendant_fix_head_remains_current() {
  reset_fakes
  local d base_head fix_head out
  d=$(new_case pipeline-descendant)
  make_repo_on_branch "$d/wt" fm/feat-pipeline
  base_head=$(git -C "$d/wt" rev-parse HEAD)
  git -C "$d/wt" commit -q --allow-empty -m 'pipeline fix commit'
  fix_head=$(git -C "$d/wt" rev-parse HEAD)
  # Worktree still at the pre-fix tip; run reports the pipeline fix head.
  git -C "$d/wt" reset -q --hard "$base_head"
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/pipe.meta" "window=fm:fm-pipe" "worktree=$d/wt" "kind=ship"
  FM_FAKE_RUN_HEAD="$fix_head"
  FM_FAKE_AXI_STATUS="$(run_fixing fm/feat-pipeline)"
  out=$(run_crew_state "$d" pipe)
  assert_contains "$out" "source: run-step" "descendant pipeline fix head remains run-step"
  assert_contains "$out" "state: working" "active fixing run remains working"
  pass "active run with valid descendant fix head remains current"
}

# Head-binding: local work that advanced past the run head invalidates the run.
test_local_advanced_past_run_head_invalidates() {
  reset_fakes
  local d run_head out
  d=$(new_case local-advanced)
  make_repo_on_branch "$d/wt" fm/feat-adv
  run_head=$(git -C "$d/wt" rev-parse HEAD)
  git -C "$d/wt" commit -q --allow-empty -m 'local stage-2 work after prior run'
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/adv.meta" "window=fm:fm-adv" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: stage 2 implementation in progress\n' > "$d/state/adv.status"
  FM_FAKE_RUN_HEAD="$run_head"
  FM_FAKE_AXI_STATUS="$(run_parked fm/feat-adv)"
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" adv
  out=$(run_crew_state "$d" adv)
  assert_not_contains "$out" "source: run-step" "local-advanced tip must not use historical run"
  assert_contains "$out" "source: status-log" "falls back after local advanced past run"
  assert_contains "$out" "state: working" "status-log working: is current"
  pass "local work advanced past run head invalidates attribution"
}

test_missing_run_head_falls_back_to_current_state() {
  reset_fakes
  local d out
  d=$(new_case missing-run-head)
  make_repo_on_branch "$d/wt" fm/feat-no-head
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/no-head.meta" "window=fm:fm-no-head" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: current stage still in progress\n' > "$d/state/no-head.status"
  FM_FAKE_AXI_STATUS=$(run_parked fm/feat-no-head | grep -v '^  head:')
  FM_FAKE_RUNS_LIST=""
  FM_FAKE_BUSY=0
  arm_idle_record "$d/state" no-head
  out=$(run_crew_state "$d" no-head)
  assert_not_contains "$out" "source: run-step" "missing run head must not permit branch-only attribution"
  assert_contains "$out" "source: status-log" "missing run head falls back to current state sources"
  assert_contains "$out" "state: working" "status-log remains current after missing run head"
  pass "missing run head falls back instead of matching by branch"
}

# Regression for a task stopped mid-validation and resumed: its branch carries
# two runs - an earlier failed or cancelled one whose head is still the worktree
# HEAD, and the live one, whose head the pipeline moved with commits the
# worktree has not fetched (or, once fetched, a rebase that is not its
# descendant). Branch-scoped `axi status` answers with the live run and
# no-mistakes' push provenance names the worktree HEAD as its submission, so the
# live run's step is the task's state. The plain runs listing still offers the
# earlier run's matching row, and it must never stand in for the live run.
test_resumed_validation_reports_newest_run() {
  local scenario earlier live shape reach d local_head pipe_head out
  for scenario in failed:parked:fix: cancelled:working:rebase: failed:working:rebase:fetched; do
    IFS=: read -r earlier live shape reach <<< "$scenario"
    reset_fakes
    d=$(new_case "resumed-$earlier-$live-$shape$reach")
    make_repo_on_branch "$d/wt" fm/feat-resume
    git -C "$d/wt" commit -q --allow-empty -m 'feature'
    local_head=$(git -C "$d/wt" rev-parse HEAD)
    pipe_head=$(make_pipeline_head "$d" "$d/wt" "$shape" "$reach")
    if [ -z "$reach" ]; then
      git -C "$d/wt" rev-parse -q --verify "$pipe_head^{commit}" >/dev/null \
        && fail "fixture: the pipeline head reached the worktree ($scenario)"
    else
      git -C "$d/wt" merge-base --is-ancestor "$local_head" "$pipe_head" \
        && fail "fixture: the fetched pipeline head descends from the worktree HEAD ($scenario)"
    fi
    make_fakebin "$d" >/dev/null
    fm_write_meta "$d/state/resume.meta" "window=fm:fm-resume" "worktree=$d/wt" "kind=ship" "harness=claude"
    printf 'resolved: pipeline agent limit reset; reran validation\n' > "$d/state/resume.status"
    if [ "$live" = parked ]; then
      FM_FAKE_AXI_STATUS=$(run_parked_after_fix fm/feat-resume 01LIVE "$pipe_head" "$local_head" "$local_head")
    else
      FM_FAKE_AXI_STATUS=$(run_running_after_fix fm/feat-resume 01LIVE "$pipe_head" "$local_head" "$local_head")
    fi
    FM_FAKE_RUNS_LIST="$(cat <<EOF
  running      fm/feat-resume ${pipe_head:0:8}  2026-09-02 19:13
  $earlier     fm/feat-resume ${local_head:0:8}  2026-09-02 16:05
EOF
)"
    out=$(run_crew_state "$d" resume)
    assert_contains "$out" "state: $live" "the live run's step is the state ($scenario)"
    assert_contains "$out" "source: run-step" "the live run stays run-step sourced ($scenario)"
    assert_not_contains "$out" "state: failed" "the earlier $earlier run must not stand in for the live run ($scenario)"
  done
  pass "a resumed validation reports its newest run, never the earlier terminal run"
}

# The other half of the rule: a newest run that cannot be bound to the current
# head is not attributed, and the search never moves on to an older run that
# can. Without push provenance a pipeline-moved head proves nothing; provenance
# naming another submission (a run left behind while the branch moved on) or
# another run proves the run is not this code's. Each falls back to the crew's
# own current-state sources instead of any run-step verdict.
test_newest_run_not_matching_current_head_is_not_attributed() {
  local d local_head submitted pipe_head out
  reset_fakes
  d=$(new_case newest-unbound)
  make_repo_on_branch "$d/wt" fm/feat-unbound
  local_head=$(git -C "$d/wt" rev-parse HEAD)
  pipe_head=$(make_pipeline_head "$d" "$d/wt" fix)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/unbound.meta" "window=fm:fm-unbound" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'needs-decision [key=r1]: review gate finding r1 needs an authority decision\n' > "$d/state/unbound.status"
  arm_idle_record "$d/state" unbound
  FM_FAKE_AXI_STATUS=$(run_parked_after_fix fm/feat-unbound 01LIVE "$pipe_head")
  FM_FAKE_RUNS_LIST="$(cat <<EOF
  running      fm/feat-unbound ${pipe_head:0:8}  2026-09-02 19:13
  failed       fm/feat-unbound ${local_head:0:8}  2026-09-02 16:05
EOF
)"
  out=$(run_crew_state "$d" unbound)
  assert_not_contains "$out" "source: run-step" "an unbound newest run is not attributed"
  assert_not_contains "$out" "state: failed" "the older failed run must not be attributed instead"
  assert_contains "$out" "state: parked" "the crew's own report remains its current state"
  assert_contains "$out" "source: status-log" "an unbound newest run falls back to the status log"

  reset_fakes
  d=$(new_case newest-other-submission)
  make_repo_on_branch "$d/wt" fm/feat-moved-on
  submitted=$(git -C "$d/wt" rev-parse HEAD)
  pipe_head=$(make_pipeline_head "$d" "$d/wt" fix)
  git -C "$d/wt" commit -q --allow-empty -m 'stage 2 work after that run was submitted'
  local_head=$(git -C "$d/wt" rev-parse HEAD)
  make_fakebin "$d" >/dev/null
  fm_write_meta "$d/state/moved.meta" "window=fm:fm-moved" "worktree=$d/wt" "kind=ship" "harness=claude"
  printf 'working: stage 2 implementation in progress\n' > "$d/state/moved.status"
  arm_idle_record "$d/state" moved
  FM_FAKE_AXI_STATUS=$(run_parked_after_fix fm/feat-moved-on 01STALE "$pipe_head" "$local_head" "$submitted")
  out=$(run_crew_state "$d" moved)
  assert_not_contains "$out" "source: run-step" "provenance naming another submission is not this code's run"
  assert_not_contains "$out" "parked at" "a run left behind must not mask the current state"
  assert_contains "$out" "state: working" "the crew's own report remains its current state"

  FM_FAKE_AXI_STATUS=$(run_parked_after_fix fm/feat-moved-on 01STALE "$pipe_head" "$local_head" "$local_head" \
    | sed 's/^    run: "01STALE"$/    run: "01OTHER"/')
  out=$(run_crew_state "$d" moved)
  assert_not_contains "$out" "source: run-step" "provenance recorded for another run binds nothing"
  pass "a newest run not matching the current head is never attributed, and no older run is"
}

test_active_run_is_authoritative
test_stale_needs_decision_superseded
test_stale_blocked_superseded
test_genuine_parked_not_superseded
test_scalar_gate_parked_not_superseded
test_gate_block_parked_not_superseded
test_ci_ready_done_log_beats_monitoring_run
test_ci_monitoring_checks_green_surfaces_done
test_top_level_ci_checks_green_surfaces_done
test_ci_monitoring_no_checks_terminal_surfaces_done
test_ci_no_checks_open_decision_stays_parked
test_ci_ready_partial_skip_log_beats_monitoring_run
test_ci_monitoring_green_then_rearm_stays_working
test_ci_monitoring_no_checks_yet_stays_working
test_ci_checks_registration_wait_keeps_decision_open
test_ci_monitoring_still_waiting_stays_working
test_ci_monitoring_green_then_new_issue_stays_working
test_ci_ready_done_log_relapse_stays_working
test_ci_fixing_after_green_stays_working
test_top_level_fixing_ci_running_after_green_stays_working
test_top_level_fixing_done_log_stays_working
test_terminal_passed
test_terminal_failed
test_run_that_ended_without_a_verdict_is_not_failed
test_terminal_newer_outcomes
test_terminal_ci_skipped_claims_no_merge_or_green
test_terminal_ci_monitor_interrupted
test_other_branch_run_ignored
test_no_run_busy_pane
test_no_run_footer_text_alone_is_not_working
test_no_run_grok_uses_isolated_fallback
test_no_run_herdr_unknown_uses_backend_capture
test_no_run_herdr_idle_ends_only_a_settled_claude_record
test_no_run_herdr_claude_question_reads_blocked
test_no_run_herdr_agentless_pane_reads_exited
test_no_run_herdr_idle_agent_status_and_idle_record_stays_idle
test_no_run_idle_pane_uses_log
test_no_run_idle_pane_uses_keyed_log
test_no_run_idle_pane_paused
test_no_run_idle_pane_custom_paused_verb
test_no_run_idle_secondmate_resolved_event_not_state
test_dead_window_ignores_stale_status_log
test_dead_window_still_reports_terminal_run_step
test_dead_window_still_reports_active_run_step
test_no_timeout_uses_perl_bound
test_scout_skips_run_lookup
test_torn_down_worktree
test_missing_meta
test_provably_working_resumed_validation
test_not_provably_working_when_stopped
test_usage_error
test_historical_same_branch_rewritten_head_not_current
test_active_run_descendant_fix_head_remains_current
test_local_advanced_past_run_head_invalidates
test_missing_run_head_falls_back_to_current_state
test_resumed_validation_reports_newest_run
test_newest_run_not_matching_current_head_is_not_attributed

echo "all fm-crew-state tests passed"
