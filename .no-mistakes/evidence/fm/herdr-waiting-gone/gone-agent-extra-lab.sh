#!/usr/bin/env bash
# gone-agent-extra-lab.sh - supplementary live validation (test phase) of the
# Herdr waiting space for workers whose agent exited. The lab harness below
# (lines up to HOME_REAL=) is copied verbatim from
# tests/fm-herdr-waiting-e2e.test.sh at the change under test, with only the
# lib.sh path, lab label, and temp prefix changed; the scenarios after it are
# adversarial cases the shipped e2e test does not drive on a real Herdr.
# Usage: FM_WT=<worktree> bash gone-agent-extra-lab.sh
set -u

# shellcheck source=tests/lib.sh
. "$FM_WT/tests/lib.sh"
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}

command -v herdr >/dev/null 2>&1 || { echo 'skip: herdr not found'; exit 0; }
command -v jq >/dev/null 2>&1 || { echo 'skip: jq not found'; exit 0; }
command -v git >/dev/null 2>&1 || { echo 'skip: git not found'; exit 0; }
[ -x "$HERDR_LAB_HELPER" ] || { echo "skip: Herdr lab helper not executable at $HERDR_LAB_HELPER"; exit 0; }

unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
REAL_HERDR=$(command -v herdr)
HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-hw-extra)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
fm_git_identity fmtest fmtest@example.invalid
FAKEBIN="$TMP_ROOT/fakebin"
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
AGENT_DIR="$TMP_ROOT/agent"
WAITING_LABEL='⏸ waiting'
mkdir -p "$FAKEBIN" "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$AGENT_DIR"

# A caller may name the lab session; it must still be one the helper accepts.
HERDR_LAB_SESSION=${HERDR_LAB_SESSION:-$("$HERDR_LAB_HELPER" name fm-hw-extra)}
export HERDR_LAB_HELPER HERDR_LAB_SESSION REAL_HERDR HERDR_ORIGINAL_PATH
cleanup() {
  local status=$?
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || status=1
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || fail 'could not provision the named lab session'

# Keep the lab helper as the only CLI transport. Production adapter calls have
# already appended the exact session; this shim strips that pair, refuses every
# other caller-supplied session, and delegates the command to helper run.
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] \
  && [ "${args[$flag]}" = --session ] \
  && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do
  case "$arg" in --session|--session=*) exit 9 ;; esac
done
if [ "${1:-}" = --version ]; then
  exec env PATH="$HERDR_ORIGINAL_PATH" "$REAL_HERDR" "$@" --session "$HERDR_LAB_SESSION"
fi
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
# The PR merge watch re-reads the PR from the forge when it is armed; answer
# locally. No validation run exists, so crew state reads the pane and the log.
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" headRefOid "*) printf '%s\n' 0123456789abcdef0123456789abcdef01234567 ;;
  *" baseRefName "*) printf 'main\n' ;;
  *) exit 1 ;;
esac
SH
cat > "$FAKEBIN/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
# Forced teardown's own neighbours: the pool return and the forge lookups it
# makes after the Herdr close succeed without reaching anything real.
cat > "$FAKEBIN/treehouse" <<'SH'
#!/usr/bin/env bash
exit 0
SH
cat > "$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ;;
  *) exit 1 ;;
esac
SH
cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$FAKEBIN/treehouse" "$FAKEBIN/gh-axi" "$FAKEBIN/tmux"
# A stand-in worker Herdr detects as a Claude agent: a script named after the
# agent stays the foreground process, so its name is what Herdr reads. It must
# not exec its sleep, which would rename the process. It exits, leaving its
# pane at the shell, once a file named for its --name appears beside it.
cat > "$AGENT_DIR/claude" <<'SH'
#!/bin/sh
name=
while [ "$#" -gt 0 ]; do
  [ "$1" != --name ] || name=${2:-}
  shift
done
stop="$(dirname "$0")/exit-${name:-unnamed}"
i=1
while [ "$i" -le 30 ]; do
  printf 'worker scrollback line %s\n' "$i"
  i=$((i + 1))
done
printf 'fake claude ready\n'
while [ ! -e "$stop" ]; do
  sleep 1
done
SH
chmod +x "$FAKEBIN/herdr" "$FAKEBIN/gh" "$FAKEBIN/no-mistakes" "$AGENT_DIR/claude"

lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }
# The waiting space needs Herdr's pane move; an older release keeps every
# worker in place, which tests/fm-herdr-waiting.test.sh pins portably.
# shellcheck disable=SC2016 # the positional arguments expand in the child shell
if ! env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" bash -c '
  . "$1/bin/backends/herdr.sh"
  fm_backend_herdr_pane_move_capable "$2"
' _ "$ROOT" "$HERDR_LAB_SESSION"; then
  echo "skip: $("$REAL_HERDR" --version 2>/dev/null | head -n 1) has no pane move"
  exit 0
fi
production() {  # <command...>: run production code against the lab session
  env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" FM_HOME="$HOME_DIR" \
    FM_HERDR_WAITING_SCAN_SECS=0 FM_HERDR_WAITING_QUIET_SECS=60 "$@"
}
meta_value() { grep "^$1=" "$STATE/$ID.meta" | cut -d= -f2-; }
screen_of() { lab pane read "$1" --source recent --lines 200 | tail -n 40; }
focus_of() {
  lab workspace list | jq -r '[.result.workspaces[] | select(.focused == true)] | select(length == 1) | .[0] | "\(.workspace_id) \(.active_tab_id)"'
}
label_of_workspace() {
  lab workspace list | jq -r --arg w "$1" '.result.workspaces[] | select(.workspace_id == $w) | .label'
}
label_of_tab() {
  lab tab list --workspace "$1" | jq -r --arg t "$2" '.result.tabs[] | select(.tab_id == $t) | .label'
}
workspace_present() {
  lab workspace list | jq -e --arg w "$1" 'any(.result.workspaces[]; .workspace_id == $w)' >/dev/null
}
# agent_state_of <pane>: the adapter's own read of a pane, dead, no-agent,
# live, or unknown, which is what the waiting space parks on.
agent_state_of() {  # <pane>
  # shellcheck disable=SC2016 # the positional arguments expand in the child shell
  env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" bash -c '
    . "$1/bin/backends/herdr.sh"
    fm_backend_herdr_pane_agent_state "$2" "$3"
  ' _ "$ROOT" "$HERDR_LAB_SESSION" "$1"
}
# stop_agent <pane>: the current worker's stand-in agent exits, as a real one
# the captain quits does, and leaves its pane at the shell.
stop_agent() {  # <pane>
  local attempt=0
  : > "$AGENT_DIR/exit-fm-$ID"
  while [ "$(agent_state_of "$1")" != no-agent ]; do
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 60 ]; then
      rm -f "$AGENT_DIR/exit-fm-$ID"
      fail "Herdr still reads an agent in the pane of $ID after it exited: $(agent_state_of "$1")"
    fi
    sleep 0.5
  done
  rm -f "$AGENT_DIR/exit-fm-$ID"
}

# start_worker <id> <pr> <journal-version> [<parent-ws> <parent-label> [leased]]:
# one projected worker, as spawn leaves it: alone in its own presentation
# workspace, idle at its PR's merge with an armed merge watch. Version 2 binds
# it beneath <parent-ws>; version 1 is the token-only journal every spawn left
# when it could not publish its exact binding. "leased" puts its local copy in
# a pool slot the pool durably leases to its record's own claim, as a fresh
# spawn takes it, which a revive proves first. Sets ID, PR, WT, LABEL, WS, TAB,
# PANE, TERMINAL, and SCREEN for the assertions that follow.
start_worker() {  # <id> <pr> <journal-version> [<parent-ws> <parent-label> [leased]]
  local version=$3 parent_ws=${4:-} parent_label=${5:-} token worker gen attempt claim=
  ID=$1
  PR=$2
  WT="$TMP_ROOT/wt-$ID"
  if [ "${6:-}" = leased ]; then
    WT="$TMP_ROOT/pool/1/$ID"
    claim="fm-task:$ID:l1789026480.7.7"
  fi
  fm_git_worktree "$TMP_ROOT/project-$ID" "$WT" "fm/$ID"
  if [ -n "$claim" ]; then
    : > "$TMP_ROOT/pool/treehouse-state.lock"
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"%s"}]}\n' "$WT" "$claim" \
      > "$TMP_ROOT/pool/treehouse-state.json"
  fi
  token=$(
    # Not followed: the adapter read from a fixture subshell would make
    # ShellCheck treat every later use of STATE as modified in a subshell.
    # shellcheck source=/dev/null
    . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_create "$STATE" "$ID" >/dev/null || exit 1
    fm_backend_herdr_projection_journal_token "$STATE/$ID.herdr-presentation" "$ID"
  ) || fail "could not create the presentation journal for $ID"
  LABEL="└ $ID · p:$token"
  worker=$(lab workspace create --cwd "$WT" --label "$LABEL" --no-focus) || fail "could not create the workspace for $ID"
  WS=$(printf '%s' "$worker" | jq -r '.result.workspace.workspace_id')
  TAB=$(printf '%s' "$worker" | jq -r '.result.tab.tab_id')
  PANE=$(printf '%s' "$worker" | jq -r '.result.root_pane.pane_id')
  if [ "$version" = 2 ]; then
    (
      # Not followed from a fixture subshell, as above.
      # shellcheck source=/dev/null
      . "$ROOT/bin/backends/herdr.sh"
      fm_backend_herdr_projection_journal_bind "$STATE/$ID.herdr-presentation" "$ID" "$HOME_REAL" \
        "$HERDR_LAB_SESSION" "$WS" "$TAB" "$PANE" "$parent_ws" "$parent_label" "$LABEL" "fm-$ID"
    ) || fail "could not bind the presentation journal for $ID"
  fi
  lab pane run "$PANE" "$AGENT_DIR/claude --name fm-$ID" >/dev/null || fail "could not start the stand-in agent for $ID"
  attempt=0
  while [ "$attempt" -lt 60 ]; do
    [ "$(lab agent get "$PANE" 2>/dev/null | jq -r '.result.agent.agent_status // empty')" = idle ] && break
    sleep 0.5
    attempt=$((attempt + 1))
  done
  [ "$attempt" -lt 60 ] || fail "Herdr never read the stand-in agent for $ID as idle"
  TERMINAL=$(lab pane get "$PANE" | jq -r '.result.pane.terminal_id')
  [ -n "$TERMINAL" ] && [ "$TERMINAL" != null ] || fail "the pane of $ID has no terminal id"
  SCREEN=$(screen_of "$PANE")
  case "$SCREEN" in *'fake claude ready'*) ;; *) fail "the stand-in agent for $ID did not draw its screen" ;; esac
  {
    printf '%s\n' "window=$HERDR_LAB_SESSION:$PANE" "endpoint_task_id=$ID" "worktree=$WT" \
      "project=$TMP_ROOT/project-$ID" "backend=herdr" "harness=claude" "kind=ship" "mode=no-mistakes" \
      "herdr_session=$HERDR_LAB_SESSION" "herdr_workspace_id=$WS" "herdr_tab_id=$TAB" "herdr_pane_id=$PANE"
    [ -z "$claim" ] || printf '%s\n' "lease_holder=$claim" "model=default" "effort=default" "tasktmp=/tmp/fm-$ID"
  } > "$STATE/$ID.meta"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$STATE" "$ID") || fail "could not arm the busy record for $ID"
  printf 'busy_gen=%s\n' "$gen" >> "$STATE/$ID.meta"
  "$ROOT/bin/fm-busy-event.sh" apply "$STATE" "$ID" idle --gen "$gen" --source claude-hook --event stop \
    || fail "could not record $ID as idle"
  printf 'done: PR https://github.com/o/r/pull/%s checks green\n' "$PR" > "$STATE/$ID.status"
  production "$ROOT/bin/fm-pr-check.sh" "$ID" "https://github.com/o/r/pull/$PR" > "$TMP_ROOT/pr-check-$ID.out" 2>&1 \
    || fail "could not arm the PR merge watch for $ID: $(cat "$TMP_ROOT/pr-check-$ID.out")"
  touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.status"
}

# The captain's own workspace has focus and is the worker's presentation parent.
ANCHOR=$(lab workspace create --cwd "$TMP_ROOT" --label firstmate --focus) || fail 'could not create the captain workspace'
ANCHOR_WS=$(printf '%s' "$ANCHOR" | jq -r '.result.workspace.workspace_id')
ANCHOR_TAB=$(printf '%s' "$ANCHOR" | jq -r '.result.tab.tab_id')
FOCUS_BEFORE="$ANCHOR_WS $ANCHOR_TAB"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the captain workspace does not hold focus'
HOME_REAL=$(cd "$HOME_DIR" && pwd -P)

# ---- supplementary scenarios (test phase) ----------------------------------
hw() { production "$ROOT/bin/fm-herdr-waiting.sh" "$@"; }
quiet() { touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.status"; [ ! -e "$STATE/$ID.herdr-waiting-hold" ] || touch -t 202001010000 "$STATE/$ID.herdr-waiting-hold"; }
log() { printf '    | %s\n' "$@"; }
wait_agent_live() {  # <pane>
  local attempt=0
  while [ "$(agent_state_of "$1")" != live ] || [ "$(lab agent get "$1" 2>/dev/null | jq -r '.result.agent.agent_status // empty')" != idle ]; do
    attempt=$((attempt + 1)); [ "$attempt" -lt 60 ] || fail "Herdr never read a live idle agent in $1"; sleep 0.5
  done
}
# park_gone <id> <pr>: a worker whose agent exited, parked by a real pass.
park_gone() {
  start_worker "$1" "$2" 2 "$ANCHOR_WS" firstmate
  stop_agent "$PANE"
  quiet
  OUT=$(hw reconcile 2>&1) || fail "the park pass for $ID failed: $OUT"
  log "reconcile: $OUT"
  case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "$ID whose agent exited did not park: $OUT" ;; esac
  G_PANE=$(meta_value herdr_pane_id); G_WS=$(meta_value herdr_workspace_id)
  [ "$(label_of_workspace "$G_WS")" = "$WAITING_LABEL" ] || fail "$ID is not in the waiting workspace"
  grep -qx 'agent=gone' "$STATE/$ID.herdr-waiting" || fail "$ID's record does not say agent=gone"
}
assert_returned() {  # <why-fragment>
  case "$OUT" in *"returned $ID ($1"*) ;; *) fail "$ID did not return for '$1': $OUT" ;; esac
  R_PANE=$(meta_value herdr_pane_id); R_WS=$(meta_value herdr_workspace_id); R_TAB=$(meta_value herdr_tab_id)
  [ "$(lab pane get "$R_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$R_WS $R_TAB $TERMINAL" ] \
    || fail "$ID's returned endpoint is not the same terminal"
  [ "$(label_of_workspace "$R_WS")" = "$LABEL" ] || fail "$ID did not come back under its own label"
  [ ! -e "$STATE/$ID.herdr-waiting" ] || fail "$ID kept its waiting record after returning"
  [ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail "returning $ID moved the captain focus"
}

# A. Owner-question guard: a gone-agent worker waiting on the owner's answer
# stays visible, and status names that reason rather than the agent.
start_worker hwask 21 2 "$ANCHOR_WS" firstmate
stop_agent "$PANE"
printf 'needs-decision: squash or merge PR %s?\n' "$PR" >> "$STATE/$ID.status"
quiet
ASK_WS=$WS
OUT=$(hw status 2>&1); log "status: $(printf '%s' "$OUT" | grep "^$ID:")"
case "$OUT" in *"$ID: visible - it has an open decision"*) ;; *) fail "status did not name the open decision for $ID: $OUT" ;; esac
case "$OUT" in *"$ID: visible - its agent reads"*) fail "status still blames the gone agent for $ID" ;; esac
for n in 1 2; do
  OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"
  case "$OUT" in *"parked $ID "*) fail "a gone-agent worker waiting on the owner was parked: $OUT" ;; esac
done
[ "$(meta_value herdr_workspace_id)" = "$ASK_WS" ] && [ ! -e "$STATE/$ID.herdr-waiting" ] || fail "$ID left its own workspace"
pass 'A. owner question: a gone-agent worker with needs-decision stays visible across passes, and status names the open decision'

# B. An agent starting again in a parked gone-agent pane brings it back.
park_gone hwback 22
OUT=$(hw status 2>&1); log "status: $(printf '%s' "$OUT" | grep "^$ID:")"
case "$OUT" in *"$ID: parked in $G_WS since "*" - its agent has exited"*) ;; *) fail "status did not report $ID parked with its agent exited: $OUT" ;; esac
lab pane run "$G_PANE" "$AGENT_DIR/claude --name fm-$ID" >/dev/null || fail "could not start an agent in the parked pane"
wait_agent_live "$G_PANE"
OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"; log "reconcile: $OUT"
assert_returned 'an agent started in its pane'
[ "$(lab agent get "$R_PANE" | jq -r '.result.agent.agent')" = claude ] || fail 'Herdr lost the restarted agent across the return'
: > "$AGENT_DIR/exit-fm-$ID"
pass 'B. agent restarts: an agent started by hand in a parked gone-agent pane brings the worker back as the same terminal'

# C. A blocked status line written while parked brings it back.
park_gone hwblk 23
printf 'blocked: CI needs a secret the captain must add\n' >> "$STATE/$ID.status"
OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"; log "reconcile: $OUT"
assert_returned 'it wrote a new status (blocked)'
pass 'C. new status: a blocked line written while parked brings the gone-agent worker back'

# D. The PR closes without a merge: the watcher retires the watch, and the
# parked gone-agent worker comes back.
park_gone hwpr 24
(
  # shellcheck source=bin/fm-pr-lib.sh
  . "$ROOT/bin/fm-pr-lib.sh"
  fm_pr_poll_snapshot_capture "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh" \
    && fm_pr_poll_retirement_publish "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh" closed-unmerged \
    && fm_pr_poll_retirement_recover_one "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh"
) || fail 'could not retire the closed PR watch as the watcher does'
hw pr-outcome "$ID" closed-unmerged || fail 'pr-outcome refused closed-unmerged'
OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"; log "reconcile: $OUT"
assert_returned 'its PR merge watch ended without a merge'
pass 'D. PR closed unmerged: retiring the watch brings the parked gone-agent worker back'

# E. A worker parked with a live idle agent whose agent then exits stays
# parked; the record and status learn the agent is gone; an interrupt from
# fm-control then brings it back first.
start_worker hwlive 25 2 "$ANCHOR_WS" firstmate
OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"; log "reconcile: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "$ID with a live idle agent did not park: $OUT" ;; esac
L_PANE=$(meta_value herdr_pane_id); L_WS=$(meta_value herdr_workspace_id)
grep -qx 'agent=live' "$STATE/$ID.herdr-waiting" || fail "$ID's record does not say agent=live"
stop_agent "$L_PANE"
for n in 1 2 3; do
  OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"
  case "$OUT" in *"$ID"*) fail "pass $n moved $ID after its agent exited while parked: $OUT" ;; esac
done
[ "$(meta_value herdr_pane_id)" = "$L_PANE" ] && [ "$(label_of_workspace "$L_WS")" = "$WAITING_LABEL" ] || fail "$ID left the waiting space when its agent exited"
grep -qx 'agent=gone' "$STATE/$ID.herdr-waiting" || fail "the record did not learn the agent exited: $(cat "$STATE/$ID.herdr-waiting")"
log "record after exit: $(tr '\n' ' ' < "$STATE/$ID.herdr-waiting" | sed 's#home=[^ ]*#home=<tmp>#')"
OUT=$(hw status 2>&1); log "status: $(printf '%s' "$OUT" | grep "^$ID:")"
case "$OUT" in *"$ID: parked in $L_WS since "*" - its agent has exited"*) ;; *) fail "status did not say $ID's agent exited: $OUT" ;; esac
pass 'E1. agent exits while parked: three passes keep it parked, its record flips to agent=gone, status says its agent has exited'
RC=0
production env FM_CONTROL_POLL=0.2 "$ROOT/bin/fm-control.sh" "$ID" interrupt > "$TMP_ROOT/int.out" 2>&1 || RC=$?
log "fm-control interrupt exit=$RC: $(head -c 300 "$TMP_ROOT/int.out" | tr '\n' ' ')"
R_PANE=$(meta_value herdr_pane_id); R_WS=$(meta_value herdr_workspace_id)
[ "$(label_of_workspace "$R_WS")" = "$LABEL" ] || fail "fm-control interrupt did not bring $ID back first"
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail "$ID kept its waiting record after the interrupt"
workspace_present "$L_WS" && [ "$(label_of_workspace "$L_WS")" = "$WAITING_LABEL" ] && \
  [ "$(lab tab list --workspace "$L_WS" | jq '[.result.tabs[] | select(.label | startswith("hwlive"))] | length')" != 0 ] \
  && fail "the waiting space still holds $ID"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the interrupt moved the captain focus'
pass 'E2. fm-control interrupt brings the parked gone-agent worker back to its own workspace first'

# F. Scope: another home's eligible gone-agent worker, and a bare-shell helm
# workspace, are never touched by this home's passes.
HELM=$(lab workspace create --cwd "$TMP_ROOT" --label helm --no-focus) || fail 'could not create helm'
HELM_WS=$(printf '%s' "$HELM" | jq -r '.result.workspace.workspace_id')
SAVE_HOME=$HOME_DIR SAVE_STATE=$STATE SAVE_REAL=$HOME_REAL
HOME_DIR="$TMP_ROOT/home2"; STATE="$HOME_DIR/state"; mkdir -p "$STATE" "$HOME_DIR/config" "$HOME_DIR/data"
HOME_REAL=$(cd "$HOME_DIR" && pwd -P)
start_worker hwother 26 2 "$ANCHOR_WS" firstmate
stop_agent "$PANE"
quiet
O_META=$(cat "$STATE/$ID.meta"); O_WS=$WS; O_LABEL=$LABEL
OUT=$(hw status 2>&1); log "home2 status: $(printf '%s' "$OUT" | grep "^$ID:")"
case "$OUT" in *"$ID: visible - ready to park on the next pass"*) ;; *) fail "control: home2's gone-agent worker is not eligible in its own home: $OUT" ;; esac
OTHER_STATE=$STATE
HOME_DIR=$SAVE_HOME; STATE=$SAVE_STATE; HOME_REAL=$SAVE_REAL
for n in 1 2 3; do
  OUT=$(hw reconcile 2>&1) || fail "reconcile failed: $OUT"
  case "$OUT" in *hwother*|*helm*) fail "home1's pass touched another home's worker or helm: $OUT" ;; esac
done
[ "$(cat "$OTHER_STATE/hwother.meta")" = "$O_META" ] || fail "home1's passes rewrote home2's worker endpoint"
[ ! -e "$OTHER_STATE/hwother.herdr-waiting" ] || fail "home1's passes parked home2's worker"
[ "$(label_of_workspace "$O_WS")" = "$O_LABEL" ] || fail "home2's worker workspace changed"
[ "$(label_of_workspace "$HELM_WS")" = helm ] || fail 'the helm workspace changed'
OUT=$(hw status 2>&1); log "home1 status (no foreign ids): $(printf '%s' "$OUT" | tr '\n' ';')"
case "$OUT" in *hwother*) fail "home1 status lists home2's worker" ;; esac
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'scope passes moved the captain focus'
pass "F. scope: three home1 passes leave home2's eligible gone-agent worker and the helm workspace untouched"
