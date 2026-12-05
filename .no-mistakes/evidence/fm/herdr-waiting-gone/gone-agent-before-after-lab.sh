#!/usr/bin/env bash
# gone-agent-before-after-lab.sh - one exited-agent PR-waiting worker; status and reconcile from the code at FM_WT.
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
TMP_ROOT=$(fm_test_tmproot fm-hw-ba)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
fm_git_identity fmtest fmtest@example.invalid
FAKEBIN="$TMP_ROOT/fakebin"
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
AGENT_DIR="$TMP_ROOT/agent"
WAITING_LABEL='⏸ waiting'
mkdir -p "$FAKEBIN" "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$AGENT_DIR"

# A caller may name the lab session; it must still be one the helper accepts.
HERDR_LAB_SESSION=${HERDR_LAB_SESSION:-$("$HERDR_LAB_HELPER" name fm-hw-ba)}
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

printf 'code under test: %s\n' "$(git -C "$FM_WT" rev-parse --short HEAD 2>/dev/null || cat "$FM_WT/.commit")"
start_worker hwgoneA 31 2 "$ANCHOR_WS" firstmate
stop_agent "$PANE"
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.status"
printf 'pane reads: %s\n' "$(agent_state_of "$PANE")"
printf '$ fm-herdr-waiting.sh status\n%s\n' "$(production "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1)"
printf '$ fm-herdr-waiting.sh reconcile\n%s\n' "$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1)"
printf '$ fm-herdr-waiting.sh status\n%s\n' "$(production "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1)"
printf 'workspace of %s: %s\n' "$ID" "$(label_of_workspace "$(meta_value herdr_workspace_id)")"
