#!/usr/bin/env bash
# tests/fm-herdr-waiting-e2e.test.sh - the Herdr waiting space on a real
# Herdr. bin/fm-herdr-waiting.sh parks an idle worker whose only wait is its
# PR's merge as a tab of the shared waiting workspace and brings it back when
# firstmate acts on it, including through a real bin/fm-send.sh steer; the
# same process, terminal, and screen survive both moves, the task's endpoint
# follows the pane each time, the captain's focus never moves, and the waiting
# workspace closes with its last tab. Teardown of a parked worker closes its
# tab in place and leaves no empty waiting workspace. A worker holding only a
# version 1 presentation journal, beside a workspace the captain named helm,
# makes the same round trip and returns ordered right after helm. A worker
# whose agent exited, its pane left at the shell, parks and stays parked; a
# steer brings it back and types nothing into the shell; a revive brings it
# back first and starts its agent again in its own workspace; once that agent
# exits it parks again, stays parked through its PR's merge, and its teardown
# closes its waiting tab and the emptied waiting workspace.
# Every Herdr operation goes through bin/fm-herdr-lab.sh on one named
# non-default lab session, and lab teardown verifies the default session is
# untouched. The portable regression is tests/fm-herdr-waiting.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
HERDR_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}

command -v herdr >/dev/null 2>&1 || { echo 'skip: herdr not found'; exit 0; }
command -v jq >/dev/null 2>&1 || { echo 'skip: jq not found'; exit 0; }
command -v git >/dev/null 2>&1 || { echo 'skip: git not found'; exit 0; }
[ -x "$HERDR_LAB_HELPER" ] || { echo "skip: Herdr lab helper not executable at $HERDR_LAB_HELPER"; exit 0; }

unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
REAL_HERDR=$(command -v herdr)
HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-herdr-waiting-e2e)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
fm_git_identity fmtest fmtest@example.invalid
FAKEBIN="$TMP_ROOT/fakebin"
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
AGENT_DIR="$TMP_ROOT/agent"
WAITING_LABEL='⏸ waiting'
mkdir -p "$FAKEBIN" "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$AGENT_DIR"

# A caller may name the lab session; it must still be one the helper accepts.
HERDR_LAB_SESSION=${HERDR_LAB_SESSION:-$("$HERDR_LAB_HELPER" name fm-herdr-waiting-e2e)}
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

# One projected worker, bound by a version 2 presentation journal.
start_worker t1 7 2 "$ANCHOR_WS" firstmate
pass 'real named lab holds one idle projected worker waiting on its PR merge'

# Park.
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>"$TMP_ROOT/park.err") \
  || fail "the placement pass failed: $(cat "$TMP_ROOT/park.err")"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker was not parked: $OUT $(cat "$TMP_ROOT/park.err")" ;; esac
P_PANE=$(meta_value herdr_pane_id)
P_TAB=$(meta_value herdr_tab_id)
P_WS=$(meta_value herdr_workspace_id)
[ "$P_PANE" != "$PANE" ] || fail 'the endpoint still names the pre-park pane'
[ "$(meta_value window)" = "$HERDR_LAB_SESSION:$P_PANE" ] || fail 'window= did not follow the parked pane'
[ "$(lab pane get "$P_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$P_WS $P_TAB $TERMINAL" ] \
  || fail 'the recorded parked endpoint is not the same terminal'
[ "$(label_of_workspace "$P_WS")" = "$WAITING_LABEL" ] || fail 'the worker is not in the waiting workspace'
[ "$(label_of_tab "$P_WS" "$P_TAB")" = "$ID · PR $PR merge" ] || fail 'the waiting tab is not labelled with the task and the reason'
workspace_present "$WS" && fail 'the worker workspace outlived its last tab'
[ "$(lab agent get "$P_PANE" | jq -r '.result.agent.agent')" = claude ] || fail 'Herdr lost the agent across the park'
[ "$(screen_of "$P_PANE")" = "$SCREEN" ] || fail 'the screen changed across the park'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'parking moved the captain focus'
CREW=$(production "$ROOT/bin/fm-crew-state.sh" "$ID")
case "$CREW" in 'state: done'*) ;; *) fail "crew state did not read the parked worker: $CREW" ;; esac
pass 'park: the same terminal, agent, and screen moved into a labelled waiting tab, the endpoint followed, focus stayed'

# Idempotent.
BEFORE_META=$(cat "$STATE/$ID.meta")
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the second placement pass failed: $OUT"
[ -z "$OUT" ] || fail "a converged placement pass acted: $OUT"
[ "$(cat "$STATE/$ID.meta")" = "$BEFORE_META" ] || fail 'a converged placement pass rewrote the endpoint'
pass 'a second placement pass changes nothing'

# Return, as a steer or a lifecycle action asks for it.
production "$ROOT/bin/fm-herdr-waiting.sh" return "$ID" 2>"$TMP_ROOT/return.err" \
  || fail "the return failed: $(cat "$TMP_ROOT/return.err")"
R_PANE=$(meta_value herdr_pane_id)
R_TAB=$(meta_value herdr_tab_id)
R_WS=$(meta_value herdr_workspace_id)
[ "$R_PANE" != "$P_PANE" ] || fail 'the endpoint still names the parked pane'
[ "$(meta_value window)" = "$HERDR_LAB_SESSION:$R_PANE" ] || fail 'window= did not follow the returned pane'
[ "$(lab pane get "$R_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$R_WS $R_TAB $TERMINAL" ] \
  || fail 'the recorded returned endpoint is not the same terminal'
[ "$(label_of_workspace "$R_WS")" = "$LABEL" ] || fail 'the worker did not come back under its own presentation label'
[ "$(label_of_tab "$R_WS" "$R_TAB")" = "fm-$ID" ] || fail 'the returned tab lost its usual label'
[ "$(lab tab list --workspace "$R_WS" | jq '.result.tabs | length')" = 1 ] || fail 'the returned workspace is not the worker alone'
workspace_present "$P_WS" && fail 'the waiting workspace outlived its last tab'
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail 'a returned worker kept its waiting record'
[ "$(lab agent get "$R_PANE" | jq -r '.result.agent.agent')" = claude ] || fail 'Herdr lost the agent across the return'
[ "$(screen_of "$R_PANE")" = "$SCREEN" ] || fail 'the screen changed across the return'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the return moved the captain focus'
JOURNAL=$(
  # Not followed from a fixture subshell, as above.
  # shellcheck source=/dev/null
  . "$ROOT/bin/backends/herdr.sh"
  fm_backend_herdr_projection_journal_snapshot "$STATE/$ID.herdr-presentation" "$ID" || exit 1
  printf '%s %s %s' "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" "$FM_BACKEND_HERDR_JOURNAL_TAB_ID" "$FM_BACKEND_HERDR_JOURNAL_PANE_ID"
) || fail 'the presentation journal no longer reads'
[ "$JOURNAL" = "$R_WS $R_TAB $R_PANE" ] || fail 'the presentation journal does not bind the returned endpoint'
lab workspace list | jq -e --arg parent "$ANCHOR_WS" --arg ws "$R_WS" '
  [.result.workspaces[].workspace_id] | (index($parent) // -1) as $p | (index($ws) // -1) as $w
  | $p >= 0 and $w > $p' >/dev/null || fail 'the returned workspace is not after its parent'
pass 'return: the same terminal, agent, and screen came back under its own label, the endpoint and journal followed, the waiting workspace closed'

OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the post-return placement pass failed: $OUT"
[ -z "$OUT" ] || fail "a worker firstmate just acted on was parked again at once: $OUT"
pass 'a worker firstmate just acted on stays visible for the quiet window'

# Steer: park it again once the quiet window has passed, then steer it through
# the real send path. The worker is back in a workspace of its own when the
# send returns, as the same terminal.
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.herdr-waiting-hold"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the pre-steer park pass failed: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker did not park before the steer: $OUT" ;; esac
S_WS=$(meta_value herdr_workspace_id)
[ "$(label_of_workspace "$S_WS")" = "$WAITING_LABEL" ] || fail 'the worker is not parked before the steer'
production "$ROOT/bin/fm-send.sh" "$ID" --key Enter > "$TMP_ROOT/steer.out" 2>&1 \
  || fail "the steer failed: $(cat "$TMP_ROOT/steer.out")"
V_PANE=$(meta_value herdr_pane_id)
V_TAB=$(meta_value herdr_tab_id)
V_WS=$(meta_value herdr_workspace_id)
[ "$(meta_value window)" = "$HERDR_LAB_SESSION:$V_PANE" ] || fail 'window= did not follow the steered worker'
[ "$(lab pane get "$V_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$V_WS $V_TAB $TERMINAL" ] \
  || fail 'the steered endpoint is not the same terminal'
[ "$(label_of_workspace "$V_WS")" = "$LABEL" ] || fail 'the steer did not bring the worker back under its own label'
[ "$(label_of_tab "$V_WS" "$V_TAB")" = "fm-$ID" ] || fail 'the steered worker lost its usual tab label'
workspace_present "$S_WS" && fail 'the waiting workspace outlived the steered worker'
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail 'a steered worker kept its waiting record'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the steer moved the captain focus'
pass 'steer: a real steer brings a parked worker back to a workspace of its own before it returns'

# Teardown of a parked worker: park it again once the quiet window has passed,
# then tear it down. Its tab closes inside the waiting workspace, Herdr
# removes that workspace with its last tab, and every record retires.
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.herdr-waiting-hold"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the re-park pass failed: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker did not park again: $OUT" ;; esac
T_PANE=$(meta_value herdr_pane_id)
T_WS=$(meta_value herdr_workspace_id)
[ "$(label_of_workspace "$T_WS")" = "$WAITING_LABEL" ] || fail 'the worker is not parked before teardown'
touch "$STATE/.last-watcher-beat"
production "$ROOT/bin/fm-teardown.sh" "$ID" --force > "$TMP_ROOT/teardown.out" 2>&1 \
  || fail "teardown of a parked worker failed: $(cat "$TMP_ROOT/teardown.out")"
lab pane get "$T_PANE" >/dev/null 2>&1 && fail 'teardown left the parked pane running'
workspace_present "$T_WS" && fail 'teardown left an empty waiting workspace'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'teardown of a parked worker moved the captain focus'
for record in meta herdr-presentation herdr-waiting herdr-waiting-hold; do
  [ ! -e "$STATE/$ID.$record" ] || fail "teardown left the parked worker's $record record"
done
pass 'teardown of a parked worker closes its waiting tab in place, removes the emptied waiting workspace, and retires its records'

# An old-format worker beside a workspace the captain named themselves. Every
# spawn launched from such a workspace left only a version 1 journal, so Herdr
# itself must show the worker alone in the one workspace its token titles. It
# parks, comes back under that title ordered right after the launcher's own
# workspace, as a fresh spawn from that launcher would be, and its journal is
# never rewritten. Ordering moves the new workspace through the real mover,
# which talks to a session socket directly, so a wrapper lets it reach only
# this lab's socket.
LAB_SOCKET=$(lab session list --json 2>/dev/null \
  | jq -r --arg s "$HERDR_LAB_SESSION" '.sessions[]? | select(.name == $s) | .socket_path' 2>/dev/null)
[ -n "$LAB_SOCKET" ] || fail "could not read the lab session's socket path"
# shellcheck disable=SC2016 # the positional argument expands in the child shell
LAB_SOCKET=$(bash -c '. "$1/bin/backends/herdr.sh"; fm_backend_herdr_canonical_socket_path "$2"' _ "$ROOT" "$LAB_SOCKET") \
  || fail "the lab session's socket path is unusable"
MOVE_LOG="$TMP_ROOT/workspace-moves.log"
: > "$MOVE_LOG"
REAL_MOVER="$ROOT/bin/backends/herdr-workspace-move.py"
export LAB_SOCKET MOVE_LOG REAL_MOVER
cat > "$FAKEBIN/herdr-workspace-mover" <<'SH'
#!/usr/bin/env bash
set -u
[ "${1:-}" = "$LAB_SOCKET" ] || { printf 'refused: the mover was aimed at %s, not the lab socket\n' "${1:-}" >&2; exit 9; }
printf '%s\t%s\n' "${2:-}" "${3:-}" >> "$MOVE_LOG"
exec "$REAL_MOVER" "$@"
SH
chmod +x "$FAKEBIN/herdr-workspace-mover"
export FM_BACKEND_HERDR_WORKSPACE_MOVER="$FAKEBIN/herdr-workspace-mover"

HELM=$(lab workspace create --cwd "$TMP_ROOT" --label helm --focus) || fail 'could not create the helm workspace'
HELM_WS=$(printf '%s' "$HELM" | jq -r '.result.workspace.workspace_id')
HELM_TAB=$(printf '%s' "$HELM" | jq -r '.result.tab.tab_id')
HELM_PANE=$(printf '%s' "$HELM" | jq -r '.result.root_pane.pane_id')
FOCUS_BEFORE="$HELM_WS $HELM_TAB"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the helm workspace does not hold focus'
start_worker t2 8 1
JOURNAL_BEFORE=$(cat "$STATE/$ID.herdr-presentation")
[ "$(sed -n 's/^version=//p' "$STATE/$ID.herdr-presentation")" = 1 ] || fail 'the old-format worker does not start from a version 1 journal'
lab workspace create --cwd "$TMP_ROOT" --label notes --no-focus >/dev/null || fail 'could not create the notes workspace'
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1) || fail "status failed: $OUT"
case "$OUT" in *"$ID: visible - ready to park on the next pass"*) ;; *) fail "the old-format worker was not eligible to park: $OUT" ;; esac

OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>"$TMP_ROOT/old-park.err") \
  || fail "the old-format placement pass failed: $(cat "$TMP_ROOT/old-park.err")"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the old-format worker was not parked: $OUT $(cat "$TMP_ROOT/old-park.err")" ;; esac
P_WS=$(meta_value herdr_workspace_id)
P_PANE=$(meta_value herdr_pane_id)
[ "$(label_of_workspace "$P_WS")" = "$WAITING_LABEL" ] || fail 'the old-format worker is not in the waiting workspace'
[ "$(lab pane get "$P_PANE" | jq -r '.result.pane.terminal_id')" = "$TERMINAL" ] || fail 'the parked old-format endpoint is not the same terminal'
workspace_present "$WS" && fail "the old-format worker's own workspace outlived its last tab"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'parking the old-format worker moved the captain focus'
pass 'old format: a worker with only a version 1 journal, alone under its token title beside helm, parks'

OUT=$(production env HERDR_ENV=1 HERDR_PANE_ID="$HELM_PANE" HERDR_SESSION="$HERDR_LAB_SESSION" HERDR_SOCKET_PATH="$LAB_SOCKET" \
  "$ROOT/bin/fm-herdr-waiting.sh" return "$ID" 2>&1) || fail "the old-format return failed: $OUT"
R_WS=$(meta_value herdr_workspace_id)
R_TAB=$(meta_value herdr_tab_id)
R_PANE=$(meta_value herdr_pane_id)
[ "$(lab pane get "$R_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$R_WS $R_TAB $TERMINAL" ] \
  || fail 'the returned old-format endpoint is not the same terminal'
[ "$(label_of_workspace "$R_WS")" = "$LABEL" ] || fail 'the old-format worker did not come back under its token title'
[ "$(label_of_tab "$R_WS" "$R_TAB")" = "fm-$ID" ] || fail 'the returned old-format tab lost its usual label'
[ "$(lab tab list --workspace "$R_WS" | jq '.result.tabs | length')" = 1 ] || fail 'the returned old-format workspace is not the worker alone'
workspace_present "$P_WS" && fail 'the waiting workspace outlived the returned old-format worker'
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail 'the returned old-format worker kept its waiting record'
[ "$(screen_of "$R_PANE")" = "$SCREEN" ] || fail 'the screen changed across the old-format round trip'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the old-format return moved the captain focus'
[ "$(label_of_workspace "$HELM_WS")" = helm ] || fail 'the captain-named helm workspace was renamed'
[ "$(cat "$STATE/$ID.herdr-presentation")" = "$JOURNAL_BEFORE" ] || fail "the old-format worker's journal was rewritten"
case "$OUT" in *unreadable*|*'could not be rebound'*|*'could not be resolved'*) fail "the old-format return warned falsely: $OUT" ;; esac
if command -v python3 >/dev/null 2>&1; then
  lab workspace list | jq -e --arg helm "$HELM_WS" --arg ws "$R_WS" '
    [.result.workspaces[].workspace_id] | (index($helm) // -1) as $h | (index($ws) // -1) as $w
    | $h >= 0 and $w == $h + 1' >/dev/null \
    || fail "the old-format worker was not ordered right after helm: $(lab workspace list | jq -c '[.result.workspaces[].label]')"
  [ -s "$MOVE_LOG" ] || fail 'the old-format return never ordered its workspace'
else
  printf 'note: python3 is absent, so ordering is unavailable and its position is not checked\n'
fi
pass 'old format: it comes back as the same terminal under its token title, right after the launcher helm workspace, journal untouched'

# Teardown of a parked old-format worker retires its journal like any other.
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.herdr-waiting-hold"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the old-format re-park pass failed: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the returned old-format worker did not park again: $OUT" ;; esac
T_PANE=$(meta_value herdr_pane_id)
T_WS=$(meta_value herdr_workspace_id)
touch "$STATE/.last-watcher-beat"
production "$ROOT/bin/fm-teardown.sh" "$ID" --force > "$TMP_ROOT/old-teardown.out" 2>&1 \
  || fail "teardown of a parked old-format worker failed: $(cat "$TMP_ROOT/old-teardown.out")"
lab pane get "$T_PANE" >/dev/null 2>&1 && fail 'teardown left the parked old-format pane running'
workspace_present "$T_WS" && fail 'teardown left an empty waiting workspace behind the old-format worker'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'teardown of the old-format worker moved the captain focus'
for record in meta herdr-presentation herdr-waiting herdr-waiting-hold; do
  [ ! -e "$STATE/$ID.$record" ] || fail "teardown left the parked old-format worker's $record record"
done
pass 'old format: a parked worker parks again once quiet, and its teardown retires every record'

# A worker whose agent exited, the clutter the waiting space exists to clear:
# its stand-in exits and leaves the pane at the shell, as a real agent the
# captain quits does. Its local copy is a pool slot leased to its own claim, so
# a revive can prove the copy is its own.
start_worker hwgone 9 2 "$ANCHOR_WS" firstmate leased
FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$ID")
mkdir -p "$HOME_DIR/data/$ID"
printf '# %s\n\nKeep waiting on PR %s.\n' "$ID" "$PR" > "$HOME_DIR/data/$ID/brief.md"
stop_agent "$PANE"
[ "$(lab pane get "$PANE" | jq -r '.result.pane.terminal_id')" = "$TERMINAL" ] || fail 'the exited agent took its terminal with it'
# A revive types its launch line into this shell; make sure it starts the
# stand-in, never a real agent.
WHICH="$TMP_ROOT/which-claude-$ID"
lab pane run "$PANE" "export PATH='$AGENT_DIR':\"\$PATH\"; command -v claude > '$WHICH'" >/dev/null \
  || fail "could not point the shell of $ID at the stand-in agent"
attempt=0
while [ ! -s "$WHICH" ] && [ "$attempt" -lt 40 ]; do
  sleep 0.25
  attempt=$((attempt + 1))
done
[ "$(cat "$WHICH" 2>/dev/null)" = "$AGENT_DIR/claude" ] \
  || fail "the shell of $ID does not resolve claude to the stand-in: $(cat "$WHICH" 2>/dev/null)"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1) || fail "status failed: $OUT"
case "$OUT" in *"$ID: visible - ready to park on the next pass"*) ;; *) fail "the worker whose agent exited was not ready to park: $OUT" ;; esac
pass 'gone agent: a worker whose agent exited, its pane at the shell, reads as ready to park'

OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>"$TMP_ROOT/gone-park.err") \
  || fail "the gone-agent placement pass failed: $(cat "$TMP_ROOT/gone-park.err")"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker whose agent exited was not parked: $OUT $(cat "$TMP_ROOT/gone-park.err")" ;; esac
G_PANE=$(meta_value herdr_pane_id)
G_WS=$(meta_value herdr_workspace_id)
[ "$(label_of_workspace "$G_WS")" = "$WAITING_LABEL" ] || fail 'the worker whose agent exited is not in the waiting workspace'
[ "$(lab pane get "$G_PANE" | jq -r '.result.pane.terminal_id')" = "$TERMINAL" ] || fail 'the parked shell is not the same terminal'
[ "$(agent_state_of "$G_PANE")" = no-agent ] || fail 'the parked pane no longer reads as a bare shell'
workspace_present "$WS" && fail "the gone-agent worker's own workspace outlived its last tab"
grep -qx 'agent=gone' "$STATE/$ID.herdr-waiting" || fail "the waiting record does not say the agent exited: $(cat "$STATE/$ID.herdr-waiting")"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'parking the gone-agent worker moved the captain focus'
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1) || fail "status failed: $OUT"
case "$OUT" in *"$ID: parked in $G_WS since "*"(PR $PR merge) - its agent has exited"*) ;; *) fail "status did not report the parked worker whose agent exited: $OUT" ;; esac
CREW=$(production "$ROOT/bin/fm-crew-state.sh" "$ID")
case "$CREW" in 'state: done'*) ;; *) fail "crew state did not read the parked worker whose agent exited: $CREW" ;; esac
pass 'gone agent: it parks as the same shell in a waiting tab, its record and status say its agent exited, focus stayed'

printf '%s\n' 'paused: still waiting on the captain merge' \
  "note: firstmate: rechecked; PR $PR still waits on the captain merge" >> "$STATE/$ID.status"
BEFORE_META=$(cat "$STATE/$ID.meta")
BEFORE_RECORD=$(cat "$STATE/$ID.herdr-waiting")
G_SCREEN=$(screen_of "$G_PANE")
for pass_no in 1 2 3; do
  OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "hold pass $pass_no failed: $OUT"
  [ -z "$OUT" ] || fail "hold pass $pass_no moved the parked worker whose agent exited: $OUT"
  sleep 1
done
[ "$(cat "$STATE/$ID.meta")" = "$BEFORE_META" ] || fail 'holding the parked worker rewrote its endpoint'
[ "$(cat "$STATE/$ID.herdr-waiting")" = "$BEFORE_RECORD" ] || fail 'holding the parked worker rewrote its waiting record'
[ "$(meta_value herdr_pane_id)" = "$G_PANE" ] && [ "$(label_of_workspace "$G_WS")" = "$WAITING_LABEL" ] \
  || fail 'the worker whose agent exited left the waiting space while held'
[ "$(screen_of "$G_PANE")" = "$G_SCREEN" ] || fail 'holding the parked worker changed its screen'
pass 'gone agent: three passes, a pause, and a note leave the parked worker exactly where it is'

# A steer brings it back first; the send then refuses to type into the bare
# shell and names the revive that would start its agent again.
RC=0
production "$ROOT/bin/fm-send.sh" "$ID" "please rebase onto main" > "$TMP_ROOT/gone-steer.out" 2>&1 || RC=$?
[ "$RC" = 1 ] || fail "a steer to a worker whose agent exited exited $RC: $(cat "$TMP_ROOT/gone-steer.out")"
if ! grep -q 'agent has exited' "$TMP_ROOT/gone-steer.out" \
  || ! grep -qF "bin/fm-control.sh $ID revive" "$TMP_ROOT/gone-steer.out"; then
  fail "the steer did not say the agent exited and name revive: $(cat "$TMP_ROOT/gone-steer.out")"
fi
V_PANE=$(meta_value herdr_pane_id)
V_TAB=$(meta_value herdr_tab_id)
V_WS=$(meta_value herdr_workspace_id)
[ "$(lab pane get "$V_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$V_WS $V_TAB $TERMINAL" ] \
  || fail 'the steered endpoint is not the same terminal'
[ "$(label_of_workspace "$V_WS")" = "$LABEL" ] || fail 'the steer did not bring the worker whose agent exited back under its own label'
[ "$(label_of_tab "$V_WS" "$V_TAB")" = "fm-$ID" ] || fail 'the steered worker lost its usual tab label'
workspace_present "$G_WS" && fail 'the waiting workspace outlived the steered worker'
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail 'the steered worker kept its waiting record'
case "$(screen_of "$V_PANE")" in *'please rebase'*) fail 'the steer typed into the bare shell' ;; esac
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the steer moved the captain focus'
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the post-steer pass failed: $OUT"
[ -z "$OUT" ] || fail "a worker firstmate just steered was parked again at once: $OUT"
pass 'gone agent: a steer brings it back to its own workspace first and types nothing into the shell'

# Revive: park it again once the quiet window has passed, then revive it. It
# comes back first, and its agent starts again in its own workspace.
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.status" "$STATE/$ID.herdr-waiting-hold"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the pre-revive park pass failed: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker whose agent exited did not park before the revive: $OUT" ;; esac
G_WS=$(meta_value herdr_workspace_id)
G_PANE=$(meta_value herdr_pane_id)
production env FM_CONTROL_POLL=0.2 "$ROOT/bin/fm-control.sh" "$ID" revive > "$TMP_ROOT/revive.out" 2>&1 \
  || fail "revive of the parked worker failed: $(cat "$TMP_ROOT/revive.out")"
grep -q "revived $ID via=fresh" "$TMP_ROOT/revive.out" || fail "the revive did not start the agent again: $(cat "$TMP_ROOT/revive.out")"
R_PANE=$(meta_value herdr_pane_id)
R_TAB=$(meta_value herdr_tab_id)
R_WS=$(meta_value herdr_workspace_id)
[ "$R_PANE" != "$G_PANE" ] || fail 'the revive acted on the parked pane'
[ "$(lab pane get "$R_PANE" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"')" = "$R_WS $R_TAB $TERMINAL" ] \
  || fail 'the revived endpoint is not the same terminal'
[ "$(label_of_workspace "$R_WS")" = "$LABEL" ] || fail 'the revived worker is not back under its own label'
workspace_present "$G_WS" && fail 'the waiting workspace outlived the revived worker'
[ ! -e "$STATE/$ID.herdr-waiting" ] || fail 'the revived worker kept its waiting record'
[ "$(agent_state_of "$R_PANE")" = live ] || fail "the revived pane holds no agent: $(agent_state_of "$R_PANE")"
[ "$(lab agent get "$R_PANE" | jq -r '.result.agent.agent')" = claude ] || fail 'Herdr does not read the revived agent as claude'
case "$(screen_of "$R_PANE")" in *'fake claude ready'*) ;; *) fail 'the revived agent did not draw its screen' ;; esac
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'the revive moved the captain focus'
pass 'gone agent: a revive brings the parked worker back first, then starts its agent again in its own workspace'

# Its agent exits again; once quiet it parks again, its PR merges, and passes
# keep it parked until teardown closes its tab and the emptied waiting space.
stop_agent "$R_PANE"
touch -t 202001010000 "$STATE/$ID.meta" "$STATE/$ID.status" "$STATE/$ID.herdr-waiting-hold"
OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "the post-revive park pass failed: $OUT"
case "$OUT" in *"parked $ID (PR $PR merge)"*) ;; *) fail "the worker did not park once its revived agent exited: $OUT" ;; esac
T_PANE=$(meta_value herdr_pane_id)
T_WS=$(meta_value herdr_workspace_id)
[ "$(label_of_workspace "$T_WS")" = "$WAITING_LABEL" ] || fail 'the worker is not parked before its merge'
grep -qx 'agent=gone' "$STATE/$ID.herdr-waiting" || fail "the re-parked record does not say the agent exited: $(cat "$STATE/$ID.herdr-waiting")"
production "$ROOT/bin/fm-herdr-waiting.sh" pr-outcome "$ID" merged > "$TMP_ROOT/pr-outcome.out" 2>&1 \
  || fail "pr-outcome refused the merge: $(cat "$TMP_ROOT/pr-outcome.out")"
(
  # shellcheck source=bin/fm-pr-lib.sh
  . "$ROOT/bin/fm-pr-lib.sh"
  fm_pr_poll_snapshot_capture "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh" \
    && fm_pr_poll_retirement_publish "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh" merged \
    && fm_pr_poll_retirement_recover_one "$STATE" "$ID" "$ROOT/bin/fm-pr-poll.sh"
) || fail 'could not retire the merged PR watch as the watcher does'
for pass_no in 1 2 3; do
  OUT=$(production "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1) || fail "post-merge pass $pass_no failed: $OUT"
  [ -z "$OUT" ] || fail "post-merge pass $pass_no moved the merged worker: $OUT"
done
[ "$(meta_value herdr_pane_id)" = "$T_PANE" ] && [ "$(label_of_workspace "$T_WS")" = "$WAITING_LABEL" ] \
  || fail 'the merged worker left the waiting space before teardown'
grep -qx 'pr_outcome=merged' "$STATE/$ID.herdr-waiting" || fail 'the waiting record did not keep the merge'
touch "$STATE/.last-watcher-beat"
production "$ROOT/bin/fm-teardown.sh" "$ID" --force > "$TMP_ROOT/gone-teardown.out" 2>&1 \
  || fail "teardown of the parked worker whose agent exited failed: $(cat "$TMP_ROOT/gone-teardown.out")"
lab pane get "$T_PANE" >/dev/null 2>&1 && fail 'teardown left the parked shell running'
workspace_present "$T_WS" && fail 'teardown left an empty waiting workspace behind the worker whose agent exited'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'teardown of the worker whose agent exited moved the captain focus'
for record in meta herdr-presentation herdr-waiting herdr-waiting-hold; do
  [ ! -e "$STATE/$ID.$record" ] || fail "teardown left the gone-agent worker's $record record"
done
pass 'gone agent: it parks again once its revived agent exits, stays parked through the merge, and teardown leaves no waiting workspace'
