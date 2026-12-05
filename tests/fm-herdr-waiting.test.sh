#!/usr/bin/env bash
# tests/fm-herdr-waiting.test.sh - portable regression for the Herdr waiting
# space (bin/fm-herdr-waiting.sh, docs/herdr-backend.md "Waiting space"):
# which workers park, which stay visible, what brings a parked worker back,
# that every endpoint reader follows the moved pane, and that a refused,
# ambiguous, or interrupted move never strands a pane.
#
# A stateful fake `herdr` backed by one JSON file models the Herdr 0.9.5 move
# semantics docs/verification/runtime-backends.md records: `pane move` keeps
# the pane's terminal and agent but gives it new pane and tab ids, a retired
# pane id still resolves through `pane get` but not `agent get`, a new
# workspace is appended last, and moving or closing the last tab out of a
# workspace removes it. Every call must carry this suite's named session.
# tests/fm-herdr-waiting-e2e.test.sh proves the same round trip on a real
# Herdr lab session.
# shellcheck disable=SC2016 # jq filters take their variables through --arg.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/herdr-test-safety.sh
. "$(dirname "${BASH_SOURCE[0]}")/herdr-test-safety.sh"

command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (required by the herdr adapter)"; exit 0; }
command -v git >/dev/null 2>&1 || { echo "skip: git not found"; exit 0; }

herdr_forget_inherited_pane

TMP_ROOT=$(fm_test_tmproot fm-herdr-waiting)
fm_git_identity fmtest fmtest@example.invalid
WAITING="$ROOT/bin/fm-herdr-waiting.sh"
SEND="$ROOT/bin/fm-send.sh"
CREW_STATE="$ROOT/bin/fm-crew-state.sh"
# A per-run session name keeps this suite's presentation locks apart from any
# real session and from a concurrent run of the same suite.
SESSION="fm-waiting-test-$$"
WAITING_LABEL='⏸ waiting'

# --- fake herdr --------------------------------------------------------------

write_fake_herdr() {  # <path>
  cat > "$1" <<'SH'
#!/usr/bin/env bash
# A stateful stand-in for the Herdr CLI over one JSON file. One-shot faults:
# .inject = refuse (a structured refusal, nothing moves), garble-moved (the
# move happens but the reply is unreadable), garble-unmoved (unreadable reply,
# nothing moves).
set -u
STATE=${FM_FAKE_HERDR_STATE:?}
printf '%s\n' "$*" >> "${FM_FAKE_HERDR_LOG:?}"
args=("$@")
session=
if [ "${#args[@]}" -ge 2 ] && [ "${args[${#args[@]}-2]}" = --session ]; then
  session=${args[${#args[@]}-1]}
  set -- "${args[@]:0:${#args[@]}-2}"
fi
if [ "${1:-} ${2:-}" != "status --json" ] && [ "$session" != "${FM_FAKE_HERDR_SESSION:?}" ]; then
  printf 'UNSCOPED %s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
  exit 3
fi

fail_json() { printf '{"error":{"code":"%s","message":"%s"}}\n' "$1" "$2"; exit 1; }
save() { local tmp="$STATE.tmp.$$"; cat > "$tmp" && mv -f "$tmp" "$STATE"; }
exists() { jq -e --arg v "$2" "$1" "$STATE" >/dev/null; }

DEFS='
def resolve($p):
  if any(.panes[]; .pane_id == $p) then $p
  elif (.aliases[$p] // null) != null then resolve(.aliases[$p])
  else null end;
def drop_tab($tab; $ws):
  .tabs |= map(select(.tab_id != $tab))
  | if any(.tabs[]; .workspace_id == $ws) then
      .closed_ws = null
      | if ([.workspaces[] | select(.workspace_id == $ws) | .active_tab_id][0]) == $tab
        then ([.tabs[] | select(.workspace_id == $ws) | .tab_id][0]) as $first
          | .workspaces |= map(if .workspace_id == $ws then .active_tab_id = $first else . end)
        else . end
    else
      ([.workspaces[].workspace_id] | index($ws)) as $idx
      | .workspaces |= map(select(.workspace_id != $ws))
      | .closed_ws = $ws
      | if .focus_ws == $ws then
          .focus_ws = (if $idx < (.workspaces | length) then .workspaces[$idx].workspace_id
                       elif (.workspaces | length) > 0 then .workspaces[-1].workspace_id
                       else null end)
        else . end
    end;
'

case "${1:-} ${2:-}" in
  "status --json")
    printf '{"client":{"version":"0.9.5","protocol":22},"server":{"running":true}}\n'
    ;;
  "session list")
    jq -c --arg s "$session" '{sessions: [{name: $s, running: true, socket_path: .socket}]}' "$STATE"
    ;;
  "api schema")
    # Opt-in: .order_capable also offers workspace.move, which the stand-in
    # mover below answers, so a return can be ordered after its parent.
    if exists '.move_capable == true and .order_capable == true' x; then
      printf '%s\n' '{"schemas":{"request":{"oneOf":[{"properties":{"method":{"const":"pane.move"}}},{"properties":{"method":{"const":"workspace.move"}}}],"$defs":{"PaneMoveParams":{"required":["pane_id","destination"]},"PaneMoveDestination":{"oneOf":[{"properties":{"type":{"const":"new_tab"}}},{"properties":{"type":{"const":"new_workspace"}}},{"properties":{"type":{"const":"tab"}}}]},"WorkspaceMoveParams":{"required":["workspace_id","insert_index"],"properties":{"insert_index":{"type":"integer"}}}}}}}'
    elif exists '.move_capable == true' x; then
      printf '%s\n' '{"schemas":{"request":{"oneOf":[{"properties":{"method":{"const":"pane.move"}}}],"$defs":{"PaneMoveParams":{"required":["pane_id","destination"]},"PaneMoveDestination":{"oneOf":[{"properties":{"type":{"const":"new_tab"}}},{"properties":{"type":{"const":"new_workspace"}}},{"properties":{"type":{"const":"tab"}}}]}}}}}'
    else
      printf '%s\n' '{"schemas":{"request":{"oneOf":[{"properties":{"method":{"const":"pane.get"}}}],"$defs":{}}}}'
    fi
    ;;
  "workspace list")
    # Opt-in: the first focus read made while the named lock exists stalls,
    # holding a placement pass inside its locks, and leaves a marker first.
    if [ -n "${FM_FAKE_HERDR_STALL_LOCK:-}" ] && [ -e "$FM_FAKE_HERDR_STALL_LOCK" ] \
       && [ ! -e "$FM_FAKE_HERDR_STALL_MARK" ]; then
      : > "$FM_FAKE_HERDR_STALL_MARK"
      sleep 1
    fi
    jq -c '.focus_ws as $f | {result: {workspaces: [.workspaces[] | . + {focused: (.workspace_id == $f)}]}}' "$STATE"
    ;;
  "tab list")
    [ "${3:-}" = --workspace ] || fail_json invalid_args "tab list needs --workspace"
    exists 'any(.workspaces[]; .workspace_id == $v)' "$4" || fail_json workspace_not_found "workspace not found"
    jq -c --arg w "$4" '. as $s
      | ([.workspaces[] | select(.workspace_id == $w)][0]) as $ws
      | {result: {tabs: [.tabs[] | select(.workspace_id == $w)
          | . + {focused: ($s.focus_ws == $w and $ws.active_tab_id == .tab_id)}]}}' "$STATE"
    ;;
  "tab get")
    exists 'any(.tabs[]; .tab_id == $v)' "${3:-}" || fail_json tab_not_found "tab not found"
    jq -c --arg t "$3" '{result: {tab: (.tabs[] | select(.tab_id == $t))}}' "$STATE"
    ;;
  "tab focus")
    exists 'any(.tabs[]; .tab_id == $v)' "${3:-}" || fail_json tab_not_found "tab not found"
    jq --arg t "$3" '(.tabs[] | select(.tab_id == $t) | .workspace_id) as $w
      | .focus_ws = $w
      | .workspaces |= map(if .workspace_id == $w then .active_tab_id = $t else . end)' "$STATE" | save
    printf '{"result":{}}\n'
    ;;
  "pane list")
    [ "${3:-}" = --workspace ] || fail_json invalid_args "pane list needs --workspace"
    jq -c --arg w "$4" '{result: {panes: [.panes[] | select(.workspace_id == $w) | {pane_id, tab_id, workspace_id}]}}' "$STATE"
    ;;
  "pane get")
    out=$(jq -c --arg p "${3:-}" "$DEFS"'
      resolve($p) as $r
      | if $r == null then {error: {code: "pane_not_found", message: "pane not found"}}
        else {result: {pane: (.panes[] | select(.pane_id == $r)
          | {pane_id, tab_id, workspace_id, terminal_id, foreground_cwd: (.cwd // null),
             agent: (if .agent_status != "" then "claude" else null end)})}}
        end' "$STATE")
    printf '%s\n' "$out"
    case "$out" in *'"error"'*) exit 1 ;; esac
    ;;
  "pane read")
    exists 'any(.panes[]; .pane_id == $v)' "${3:-}" || fail_json pane_not_found "pane not found"
    printf 'all quiet\n> \n'
    ;;
  "pane send-keys"|"pane send-text"|"pane run")
    exists 'any(.panes[]; .pane_id == $v)' "${3:-}" || fail_json pane_not_found "pane not found"
    printf '%s %s\n' "$3" "${4:-}" >> "${FM_FAKE_HERDR_SENDS:-/dev/null}"
    # A Claude launch line typed at the pane's shell starts an idle agent there.
    case "${4:-}" in
      *'claude --dangerously-skip-permissions'*)
        jq --arg p "$3" '.panes |= map(if .pane_id == $p then .agent_status = "idle" else . end)' "$STATE" | save
        ;;
    esac
    ;;
  "pane close")
    exists 'any(.panes[]; .pane_id == $v)' "${3:-}" || fail_json pane_not_found "pane not found"
    jq --arg p "$3" "$DEFS"'
      (.panes[] | select(.pane_id == $p)) as $pane
      | .panes |= map(select(.pane_id != $p))
      | drop_tab($pane.tab_id; $pane.workspace_id)
      | del(.closed_ws)' "$STATE" | save
    printf '{"result":{}}\n'
    ;;
  "pane process-info")
    fail_json unsupported "process info is not modeled"
    ;;
  "agent get")
    out=$(jq -c --arg p "${3:-}" '
      [.panes[] | select(.pane_id == $p and .agent_status != "")][0] as $pane
      | if $pane == null then {error: {code: "agent_not_found", message: "agent not found"}}
        else {result: {agent: {pane_id: $p, agent: "claude", agent_status: $pane.agent_status}}} end' "$STATE")
    printf '%s\n' "$out"
    case "$out" in *'"error"'*) exit 1 ;; esac
    ;;
  "pane move")
    pane=${3:-}
    shift 3
    kind=; dest=; label=; tab_label=; nofocus=false
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --new-tab) kind=new-tab ;;
        --new-workspace) kind=new-workspace ;;
        --workspace) dest=$2; shift ;;
        --label) label=$2; shift ;;
        --tab-label) tab_label=$2; shift ;;
        --no-focus) nofocus=true ;;
        *) fail_json invalid_args "unexpected $1" ;;
      esac
      shift
    done
    inject=$(jq -r '.inject // ""' "$STATE")
    [ -z "$inject" ] || jq '.inject = ""' "$STATE" | save
    case "$inject" in
      refuse) fail_json pane_move_refused "the move was refused" ;;
      garble-unmoved) printf 'connection reset by peer\n'; exit 1 ;;
    esac
    exists 'any(.panes[]; .pane_id == $v)' "$pane" || fail_json pane_not_found "source pane not found"
    if [ "$kind" = new-tab ]; then
      exists 'any(.workspaces[]; .workspace_id == $v)' "$dest" || fail_json workspace_not_found "workspace not found"
    fi
    result=$(jq -c --arg p "$pane" --arg kind "$kind" --arg dest "$dest" --arg label "$label" \
      --arg tab_label "$tab_label" --argjson nofocus "$nofocus" "$DEFS"'
      (.panes[] | select(.pane_id == $p)) as $pane
      | .next as $n
      | (if $kind == "new-tab" then $dest else "w\($n)" end) as $ws
      | "\($ws):t\($n + 1)" as $tab
      | "\($ws):p\($n + 1)" as $np
      | (if $kind == "new-tab" then $label else $tab_label end) as $tl
      | .next += 2
      | (if $kind == "new-workspace"
         then .workspaces += [{workspace_id: $ws, label: $label, active_tab_id: $tab}] else . end)
      | .tabs += [{tab_id: $tab, label: $tl, workspace_id: $ws}]
      | .panes |= map(if .pane_id == $p then .pane_id = $np | .tab_id = $tab | .workspace_id = $ws else . end)
      | .aliases[$p] = $np
      | drop_tab($pane.tab_id; $pane.workspace_id)
      | (if $nofocus then . else .focus_ws = $ws
           | .workspaces |= map(if .workspace_id == $ws then .active_tab_id = $tab else . end) end)
      | . as $s
      | {state: ($s | del(.closed_ws)),
         response: {result: {move_result: {
           changed: true,
           closed_tab_id: $pane.tab_id,
           closed_workspace_id: $s.closed_ws,
           created_tab: {tab_id: $tab, label: $tl, workspace_id: $ws},
           created_workspace: (if $kind == "new-workspace" then {workspace_id: $ws, label: $label} else null end),
           focused_pane_id: null,
           pane: ($s.panes[] | select(.pane_id == $np)
             | {pane_id, tab_id, workspace_id, terminal_id, agent: "claude"}),
           previous_pane_id: $p,
           previous_tab_id: $pane.tab_id,
           previous_workspace_id: $pane.workspace_id}}}}' "$STATE")
    printf '%s' "$result" | jq '.state' | save
    if [ "$inject" = garble-moved ]; then
      printf 'connection reset by peer\n'
      exit 1
    fi
    printf '%s' "$result" | jq -c '.response'
    ;;
  *)
    fail_json unknown_command "not modeled: $*"
    ;;
esac
SH
  chmod +x "$1"
}

# write_fake_mover: a stand-in for bin/backends/herdr-workspace-move.py that
# moves one workspace to an index of the fake's list and answers with the
# resulting order, as the real mover reports it.
write_fake_mover() {  # <path>
  cat > "$1" <<'SH'
#!/usr/bin/env bash
set -u
STATE=${FM_FAKE_HERDR_STATE:?}
printf 'workspace move %s %s\n' "$2" "$3" >> "${FM_FAKE_HERDR_LOG:?}"
jq --arg w "$2" --argjson i "$3" '
  ([.workspaces[] | select(.workspace_id == $w)][0]) as $moved
  | .workspaces |= (map(select(.workspace_id != $w)) | .[:$i] + [$moved] + .[$i:])' "$STATE" > "$STATE.tmp.$$" \
  && mv -f "$STATE.tmp.$$" "$STATE" || exit 1
jq -c '{result: {type: "workspace_list", workspaces: [.workspaces[] | {workspace_id, label}]}}' "$STATE"
SH
  chmod +x "$1"
}

# --- case fixtures -----------------------------------------------------------

# new_case <name>: an empty firstmate home and a fake Herdr session holding
# only the captain's own workspace, which has focus.
new_case() {  # <name> -> echoes the case dir
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/config" "$dir/home/data" "$dir/fakebin" "$dir/project"
  : > "$dir/herdr.log"
  : > "$dir/sends.log"
  jq -n --arg sock "$dir/herdr.sock" '{
    next: 10, focus_ws: "w1", move_capable: true, inject: "", socket: $sock, aliases: {},
    workspaces: [{workspace_id: "w1", label: "firstmate", active_tab_id: "w1:t1"}],
    tabs: [{tab_id: "w1:t1", label: "captain", workspace_id: "w1"}],
    panes: [{pane_id: "w1:p1", tab_id: "w1:t1", workspace_id: "w1", terminal_id: "term-captain", agent_status: ""}]
  }' > "$dir/herdr.json"
  write_fake_herdr "$dir/fakebin/herdr"
  write_fake_mover "$dir/fakebin/herdr-workspace-mover"
  # A recorded PR is re-read from the forge when its merge watch is armed;
  # answer locally so no case reaches a real forge.
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" headRefOid "*) printf '%s\n' 0123456789abcdef0123456789abcdef01234567 ;;
  *" baseRefName "*) printf 'main\n' ;;
  *) exit 1 ;;
esac
SH
  # No validation run exists for any worker, so crew state falls back to the
  # pane and the status log.
  cat > "$dir/fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$dir/fakebin/gh" "$dir/fakebin/no-mistakes"
  printf '%s\n' "$dir"
}

case_env() {  # <case> <command...>: run with the case's fake tools and home
  local dir=$1
  shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_HERDR_STATE="$dir/herdr.json" FM_FAKE_HERDR_LOG="$dir/herdr.log" \
    FM_FAKE_HERDR_SESSION="$SESSION" FM_FAKE_HERDR_SENDS="$dir/sends.log" \
    FM_HERDR_WAITING_SCAN_SECS=0 FM_HERDR_WAITING_QUIET_SECS="${QUIET_SECS:-60}" \
    FM_SEND_SETTLE=0 FM_BACKEND_HERDR_SUBMIT_MIN_SLEEP=0 \
    FM_BACKEND_HERDR_WORKSPACE_MOVER="$dir/fakebin/herdr-workspace-mover" \
    "$@"
}

waiting() {  # <case> <args...>
  local dir=$1
  shift
  case_env "$dir" "$WAITING" "$@"
}

fake_herdr() {  # <case> <args...>: drive the fake directly, as the captain would
  local dir=$1
  shift
  case_env "$dir" herdr "$@" --session "$SESSION"
}

herdr_state() {  # <case> <jq-filter> [jq-args...]
  local dir=$1 filter=$2
  shift 2
  jq -r "$@" "$filter" "$dir/herdr.json"
}

herdr_set() {  # <case> <jq-filter> [jq-args...]: change the fake out of band
  local dir=$1 filter=$2 tmp
  shift 2
  tmp="$dir/herdr.json.tmp"
  jq "$@" "$filter" "$dir/herdr.json" > "$tmp" && mv -f "$tmp" "$dir/herdr.json"
}

set_agent() {  # <case> <task-id> <status>: the task's terminal reports this agent status
  herdr_set "$1" '.panes |= map(if .terminal_id == $t then .agent_status = $s else . end)' \
    --arg t "term-$2" --arg s "$3"
}

pane_of() {  # <case> <task-id>: the current pane id of the task's terminal
  herdr_state "$1" '.panes[] | select(.terminal_id == $t) | .pane_id' --arg t "term-$2"
}

meta_value() {  # <case> <task-id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | cut -d= -f2-
}

backdate() {  # <path>...: make fixture files look long untouched
  touch -t 202001010000 "$@"
}

# add_worker <case> <task-id> <pr-number> [<journal-version>] [leased]: one
# projected crewmate, alone in its own presentation workspace after the
# captain's, idle at its PR's merge with an armed merge watch, exactly as spawn
# and the PR-ready path leave it. Journal version 1 is the token-only record
# every spawn left when it could not publish its exact binding. "leased" puts
# its local copy in a treehouse pool slot the pool durably leases to the
# record's own claim, as a fresh spawn takes it, which revive proves first.
add_worker() {  # <case> <task-id> <pr-number> [<journal-version>] [leased]
  local dir=$1 id=$2 pr=$3 version=${4:-2} state="$1/home/state" n ws tab pane label home_real gen
  local wt="$1/wt-$2" project="$1/project" claim
  local -a extra=()
  if [ "${5:-}" = leased ]; then
    wt="$1/pool/1/$2"
    project="$1/project-$2"
  fi
  n=$(herdr_state "$dir" '.next')
  ws="w$n"
  tab="$ws:t$((n + 1))"
  pane="$ws:p$((n + 1))"
  home_real=$(cd "$dir/home" && pwd -P)
  label=$(
    # shellcheck source=/dev/null
    . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_create "$state" "$id" >/dev/null || exit 1
    token=$(fm_backend_herdr_projection_journal_token "$state/$id.herdr-presentation" "$id") || exit 1
    label=$(fm_backend_herdr_projection_workspace_label "$id" "$token")
    if [ "$version" = 2 ]; then
      fm_backend_herdr_projection_journal_bind "$state/$id.herdr-presentation" "$id" "$home_real" \
        "$SESSION" "$ws" "$tab" "$pane" w1 firstmate "$label" "fm-$id" || exit 1
    fi
    printf '%s' "$label"
  ) || fail "fixture: could not write the presentation journal for $id"
  herdr_set "$dir" '.workspaces += [{workspace_id: $ws, label: $label, active_tab_id: $tab}]
    | .tabs += [{tab_id: $tab, label: ("fm-" + $id), workspace_id: $ws}]
    | .panes += [{pane_id: $pane, tab_id: $tab, workspace_id: $ws, terminal_id: ("term-" + $id), agent_status: "idle", cwd: $cwd}]
    | .next += 2' --arg ws "$ws" --arg tab "$tab" --arg pane "$pane" --arg label "$label" --arg id "$id" --arg cwd "$wt"
  if [ "${5:-}" = leased ]; then
    claim="fm-task:$id:l1789026480.7.7"
    fm_git_worktree "$project" "$wt" "fm/$id"
    : > "$dir/pool/treehouse-state.lock"
    printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"%s"}]}\n' "$wt" "$claim" \
      > "$dir/pool/treehouse-state.json"
    extra=("lease_holder=$claim" "model=default" "effort=default" "tasktmp=$dir/tasktmp-$id")
  else
    mkdir -p "$wt"
    git -C "$wt" init -q
    git -C "$wt" commit -q --allow-empty -m init
    git -C "$wt" checkout -q -b "fm/$id"
  fi
  fm_write_meta "$state/$id.meta" \
    "window=$SESSION:$pane" \
    "endpoint_task_id=$id" \
    "worktree=$wt" \
    "project=$project" \
    "backend=herdr" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "herdr_session=$SESSION" \
    "herdr_workspace_id=$ws" \
    "herdr_tab_id=$tab" \
    "herdr_pane_id=$pane" \
    ${extra[@]+"${extra[@]}"}
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id") || fail "fixture: could not arm the busy record for $id"
  printf 'busy_gen=%s\n' "$gen" >> "$state/$id.meta"
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" idle --gen "$gen" --source claude-hook --event stop \
    || fail "fixture: could not record $id as idle"
  printf 'done: PR https://github.com/o/r/pull/%s checks green\n' "$pr" > "$state/$id.status"
  case_env "$dir" "$ROOT/bin/fm-pr-check.sh" "$id" "https://github.com/o/r/pull/$pr" > "$dir/pr-check-$id.out" 2>&1 \
    || fail "fixture: could not arm the PR merge watch for $id: $(cat "$dir/pr-check-$id.out")"
  backdate "$state/$id.meta" "$state/$id.status"
}

# park <case>: one reconcile pass that must park every eligible worker.
park() {  # <case>
  local out
  out=$(waiting "$1" reconcile 2>"$1/reconcile.err") || fail "reconcile failed: $(cat "$1/reconcile.err")"
  printf '%s' "$out"
}

assert_parked() {  # <case> <task-id> <pr-number>
  local dir=$1 id=$2 pr=$3 pane ws tab
  pane=$(pane_of "$dir" "$id")
  ws=$(herdr_state "$dir" '.panes[] | select(.pane_id == $p) | .workspace_id' --arg p "$pane")
  tab=$(herdr_state "$dir" '.panes[] | select(.pane_id == $p) | .tab_id' --arg p "$pane")
  [ "$(herdr_state "$dir" '.workspaces[] | select(.workspace_id == $w) | .label' --arg w "$ws")" = "$WAITING_LABEL" ] \
    || fail "$id: its pane is not in the waiting workspace"$'\n'"$(cat "$dir/herdr.json")"
  [ "$(herdr_state "$dir" '.tabs[] | select(.tab_id == $t) | .label' --arg t "$tab")" = "$id · PR $pr merge" ] \
    || fail "$id: its waiting tab is not labelled with the task and the reason"
  [ "$(meta_value "$dir" "$id" window)" = "$SESSION:$pane" ] || fail "$id: window= did not follow the moved pane"
  [ "$(meta_value "$dir" "$id" herdr_pane_id)" = "$pane" ] || fail "$id: herdr_pane_id did not follow the moved pane"
  [ "$(meta_value "$dir" "$id" herdr_tab_id)" = "$tab" ] || fail "$id: herdr_tab_id did not follow the moved pane"
  [ "$(meta_value "$dir" "$id" herdr_workspace_id)" = "$ws" ] || fail "$id: herdr_workspace_id did not follow the moved pane"
}

# assert_visible <case> <task-id>: the worker is alone in a workspace of its
# own that carries its usual presentation label, and its endpoint names it.
assert_visible() {  # <case> <task-id>
  local dir=$1 id=$2 pane ws tab label
  pane=$(pane_of "$dir" "$id")
  ws=$(herdr_state "$dir" '.panes[] | select(.pane_id == $p) | .workspace_id' --arg p "$pane")
  tab=$(herdr_state "$dir" '.panes[] | select(.pane_id == $p) | .tab_id' --arg p "$pane")
  label=$(herdr_state "$dir" '.workspaces[] | select(.workspace_id == $w) | .label' --arg w "$ws")
  case "$label" in
    "└ $id · p:"*) ;;
    *) fail "$id: its workspace is labelled '$label', not its usual presentation label" ;;
  esac
  [ "$(herdr_state "$dir" '[.tabs[] | select(.workspace_id == $w)] | length' --arg w "$ws")" = 1 ] \
    || fail "$id: its workspace holds more than its own tab"
  [ "$(herdr_state "$dir" '.tabs[] | select(.tab_id == $t) | .label' --arg t "$tab")" = "fm-$id" ] \
    || fail "$id: its tab lost its usual label"
  [ "$(meta_value "$dir" "$id" window)" = "$SESSION:$pane" ] || fail "$id: window= does not name its pane"
  [ "$(meta_value "$dir" "$id" herdr_workspace_id)" = "$ws" ] || fail "$id: herdr_workspace_id does not name its workspace"
  [ ! -e "$dir/home/state/$id.herdr-waiting" ] || fail "$id: a visible worker still has a waiting record"
}

assert_captain_focus_kept() {  # <case>
  [ "$(herdr_state "$1" '.focus_ws')" = w1 ] || fail "the captain's focused workspace changed"
  [ "$(herdr_state "$1" '.workspaces[] | select(.workspace_id == "w1") | .active_tab_id')" = w1:t1 ] \
    || fail "the captain's focused tab changed"
}

assert_scoped() {  # <case>
  assert_no_grep 'UNSCOPED ' "$1/herdr.log" "a Herdr call was not scoped to this suite's named session"
}

# --- parking -----------------------------------------------------------------

test_parks_idle_pr_waits_in_one_shared_waiting_workspace() {
  local dir out key_before key_after state
  dir=$(new_case park-two)
  add_worker "$dir" t1 7
  add_worker "$dir" t2 8
  state="$dir/home/state"
  key_before=$(
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_watch_window_marker_paths "$state" "$(meta_value "$dir" t1 window)" | head -1
  )
  : > "$key_before"
  out=$(park "$dir")
  assert_contains "$out" "parked t1 (PR 7 merge)" "the first worker was not parked"
  assert_contains "$out" "parked t2 (PR 8 merge)" "the second worker was not parked"
  assert_parked "$dir" t1 7
  assert_parked "$dir" t2 8
  [ "$(herdr_state "$dir" '[.workspaces[] | select(.label == $l)] | length' --arg l "$WAITING_LABEL")" = 1 ] \
    || fail "parked workers did not share exactly one waiting workspace"
  [ "$(herdr_state "$dir" '.workspaces | length')" = 2 ] \
    || fail "the workers' own workspaces were not removed with their last tab"
  [ "$(herdr_state "$dir" '[.panes[] | select(.terminal_id == "term-t1")] | length')" = 1 ] \
    || fail "the moved pane did not keep its terminal"
  assert_captain_focus_kept "$dir"
  key_after=$(
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_watch_window_marker_paths "$state" "$(meta_value "$dir" t1 window)" | head -1
  )
  [ ! -e "$key_before" ] && [ -e "$key_after" ] \
    || fail "the watcher's per-window marker did not follow the moved pane"
  out=$(case_env "$dir" "$CREW_STATE" t1)
  assert_contains "$out" "state: done" "crew state did not read the parked worker through its moved endpoint"
  out=$(waiting "$dir" status)
  assert_contains "$out" "t1: parked" "status did not report the parked worker"
  assert_scoped "$dir"
  pass "idle workers waiting on a PR merge park as labelled tabs of one waiting workspace, and their endpoint follows"
}

test_reconcile_is_idempotent() {
  local dir before_herdr before_meta before_record out moves
  dir=$(new_case idempotent)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  before_herdr=$(cat "$dir/herdr.json")
  before_meta=$(cat "$dir/home/state/t1.meta")
  before_record=$(cat "$dir/home/state/t1.herdr-waiting")
  moves=$(grep -c '^pane move' "$dir/herdr.log")
  out=$(park "$dir")
  out="$out$(park "$dir")"
  [ -z "$out" ] || fail "a converged pass printed: $out"
  [ "$(cat "$dir/herdr.json")" = "$before_herdr" ] || fail "a converged pass changed Herdr"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before_meta" ] || fail "a converged pass rewrote the endpoint"
  [ "$(cat "$dir/home/state/t1.herdr-waiting")" = "$before_record" ] || fail "a converged pass rewrote the waiting record"
  [ "$(grep -c '^pane move' "$dir/herdr.log")" = "$moves" ] || fail "a converged pass moved a pane"
  pass "running the placement pass again changes nothing"
}

# keep_visible <name> <expected-reason> <setup-command...>: one worker that
# would park, changed by the setup command, stays exactly where it is.
# WORKER_JOURNAL_VERSION=1 starts it from a version 1 presentation journal.
keep_visible() {  # <name> <expected-reason> <setup...>
  local name=$1 reason=$2 dir before out status
  shift 2
  dir=$(new_case "keep-$name")
  add_worker "$dir" t1 7 "${WORKER_JOURNAL_VERSION:-2}"
  "$@" "$dir"
  before=$(cat "$dir/home/state/t1.meta")
  out=$(waiting "$dir" reconcile 2>"$dir/reconcile.err")
  [ -z "$out" ] || fail "$name: a worker that must stay visible was moved: $out"
  [ ! -e "$dir/home/state/t1.herdr-waiting" ] || fail "$name: a visible worker got a waiting record"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before" ] || fail "$name: a visible worker's endpoint changed"
  assert_no_grep 'pane move ' "$dir/herdr.log" "$name: a visible worker's pane was moved"
  status=$(waiting "$dir" status 2>/dev/null)
  assert_contains "$status" "t1: visible - $reason" "$name: status did not name why it stays visible"
  assert_scoped "$dir"
}

setup_switch_off() { printf 'off\n' > "$1/home/config/herdr-waiting-space"; }
setup_switch_typo() { printf 'yes please\n' > "$1/home/config/herdr-waiting-space"; }
setup_owner_question() {
  printf 'needs-decision: should the public API keep v1?\n' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
setup_open_keyed_decision() {
  printf '%s\n' 'needs-decision [key=api-shape]: keep v1?' 'paused: waiting on review' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
setup_blocked() {
  printf 'blocked: the registry rejects the token\n' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
setup_failed() {
  printf 'failed: the migration cannot be reversed\n' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
setup_captain_held() {
  printf 'captain-held: waiting for the captain to pick a name\n' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
setup_agent_working() { set_agent "$1" t1 working; }
setup_agent_gone() { set_agent "$1" t1 ""; }
setup_busy_record() {
  local gen
  gen=$(meta_value "$1" t1 busy_gen)
  "$ROOT/bin/fm-busy-event.sh" apply "$1/home/state" t1 busy --gen "$gen" --source claude-hook --event prompt
}
setup_captain_looking() { fake_herdr "$1" tab focus "$(meta_value "$1" t1 herdr_tab_id)" >/dev/null; }
setup_shared_workspace() {
  herdr_set "$1" '.tabs += [{tab_id: ($ws + ":t99"), label: "notes", workspace_id: $ws}]
    | .panes += [{pane_id: ($ws + ":p99"), tab_id: ($ws + ":t99"), workspace_id: $ws, terminal_id: "term-notes", agent_status: ""}]' \
    --arg ws "$(meta_value "$1" t1 herdr_workspace_id)"
}
setup_cannot_move() { herdr_set "$1" '.move_capable = false'; }
setup_recent_activity() { touch "$1/home/state/t1.status"; }
setup_steered() { case_env "$1" "$SEND" t1 --key Enter >/dev/null 2>&1; }
setup_no_pr_watch() { rm -f "$1/home/state/t1.check.sh"; }
setup_flat_worker() { rm -f "$1/home/state/t1.herdr-presentation"; }
setup_unreadable_record() { printf 'pane_id=duplicate\n' >> "$1/home/state/t1.herdr-presentation"; }
setup_record_names_another_pane() {
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_replace_endpoint "$1/home/state/t1.herdr-presentation" t1 \
      "$(meta_value "$1" t1 herdr_tab_id)" "$(meta_value "$1" t1 herdr_pane_id)" w99:t1 w99:p1
  ) || fail "fixture: could not point the presentation record at another pane"
}
setup_record_names_another_session() {
  sed -i.bak 's/^session=.*/session=another-session/' "$1/home/state/t1.herdr-presentation"
  rm -f "$1/home/state/t1.herdr-presentation.bak"
}
setup_record_names_another_home() {
  sed -i.bak 's#^home=.*#home=/nonexistent/another-home#' "$1/home/state/t1.herdr-presentation"
  rm -f "$1/home/state/t1.herdr-presentation.bak"
}
# The worker's tab and pane sit in the captain's own workspace, where its
# metadata records them, as a spawn that fell back to a plain tab leaves it.
# keep=1 keeps its titled presentation workspace, holding some other tab.
move_worker_into_captain_workspace() {  # <case> [keep]
  local ws
  ws=$(meta_value "$1" t1 herdr_workspace_id)
  herdr_set "$1" '.tabs |= map(if .workspace_id == $ws then .workspace_id = "w1" else . end)
    | .panes |= map(if .workspace_id == $ws then .workspace_id = "w1" else . end)
    | if $keep == "1" then
        .tabs += [{tab_id: ($ws + ":t98"), label: "1", workspace_id: $ws}]
        | .panes += [{pane_id: ($ws + ":p98"), tab_id: ($ws + ":t98"), workspace_id: $ws, terminal_id: "term-other", agent_status: ""}]
        | .workspaces |= map(if .workspace_id == $ws then .active_tab_id = ($ws + ":t98") else . end)
      else
        .workspaces |= map(select(.workspace_id != $ws))
      end' --arg ws "$ws" --arg keep "${2:-0}"
  sed -i.bak 's/^herdr_workspace_id=.*/herdr_workspace_id=w1/' "$1/home/state/t1.meta"
  rm -f "$1/home/state/t1.meta.bak"
  backdate "$1/home/state/t1.meta"
}
setup_old_flat_worker() { move_worker_into_captain_workspace "$1"; }
setup_old_worker_beside_its_title() { move_worker_into_captain_workspace "$1" 1; }
setup_old_worker_retitled() {
  herdr_set "$1" '.workspaces |= map(if .workspace_id == $ws then .label = ("notes · p:" + (.label | split(" · p:")[1])) else . end)' \
    --arg ws "$(meta_value "$1" t1 herdr_workspace_id)"
}
setup_old_worker_title_copied() {
  herdr_set "$1" '([.workspaces[] | select(.workspace_id == $ws) | .label][0]) as $title
    | .workspaces += [{workspace_id: "w90", label: $title, active_tab_id: "w90:t1"}]
    | .tabs += [{tab_id: "w90:t1", label: "1", workspace_id: "w90"}]
    | .panes += [{pane_id: "w90:p1", tab_id: "w90:t1", workspace_id: "w90", terminal_id: "term-copy", agent_status: ""}]' \
    --arg ws "$(meta_value "$1" t1 herdr_workspace_id)"
}
setup_still_working() {
  printf 'working: addressing review feedback\n' >> "$1/home/state/t1.status"
  backdate "$1/home/state/t1.status"
}
# setup_gone_then <setup> <case>: the worker's agent exits, then <setup> runs.
setup_gone_then() { setup_agent_gone "$2"; "$1" "$2"; }

test_keeps_workers_that_must_stay_visible() {
  keep_visible switch-off "the waiting space is switched off" setup_switch_off
  keep_visible switch-typo "the waiting space is switched off" setup_switch_typo
  keep_visible owner-question "it has an open decision (needs-decision)" setup_owner_question
  keep_visible open-decision "it has an open decision (needs-decision)" setup_open_keyed_decision
  keep_visible blocked "it has an open decision (blocked)" setup_blocked
  keep_visible failed "its last status is failed" setup_failed
  keep_visible captain-held "its last status is captain-held" setup_captain_held
  keep_visible agent-working "its agent is working" setup_agent_working
  keep_visible busy-record "the busy contract reads busy" setup_busy_record
  keep_visible captain-looking "the captain is looking at it" setup_captain_looking
  keep_visible shared-workspace "its workspace holds more than its own tab" setup_shared_workspace
  keep_visible cannot-move "this Herdr cannot move panes" setup_cannot_move
  keep_visible recent-activity "it was active" setup_recent_activity
  keep_visible steered "it was active" setup_steered
  keep_visible no-pr-watch "it has no armed PR merge watch" setup_no_pr_watch
  keep_visible still-working "its crew state is working" setup_still_working
  pass "busy, owner-waiting, blocked, mid-work, watched, shared, unmovable, and opted-out workers all stay visible"
}

# A worker that cannot be shown to sit alone in its own presentation workspace
# stays visible, and status names what was actually observed.
test_keeps_workers_outside_their_own_presentation_workspace() {
  keep_visible no-record "it has no presentation record" setup_flat_worker
  keep_visible unreadable-record "its presentation record is unreadable" setup_unreadable_record
  keep_visible record-other-pane "its presentation record does not name where it runs" setup_record_names_another_pane
  keep_visible record-other-session "its presentation record names another Herdr session" setup_record_names_another_session
  keep_visible record-other-home "its presentation record names another home" setup_record_names_another_home
  WORKER_JOURNAL_VERSION=1 keep_visible old-flat "no workspace carries its presentation title" setup_old_flat_worker
  WORKER_JOURNAL_VERSION=1 keep_visible old-beside-title "it runs outside the workspace carrying its presentation title" \
    setup_old_worker_beside_its_title
  WORKER_JOURNAL_VERSION=1 keep_visible old-retitled "its workspace title does not match its presentation record" \
    setup_old_worker_retitled
  WORKER_JOURNAL_VERSION=1 keep_visible old-title-copied "more than one workspace carries its presentation title" \
    setup_old_worker_title_copied
  WORKER_JOURNAL_VERSION=1 keep_visible old-shared "its workspace holds more than its own tab" setup_shared_workspace
  WORKER_JOURNAL_VERSION=1 keep_visible old-owner-question "it has an open decision (needs-decision)" setup_owner_question
  pass "a worker not provably alone in its own presentation workspace stays visible, and status names what it observed"
}

# Every spawn whose launcher sat in a workspace the captain named themselves
# left only a version 1 journal. Such a worker parks once Herdr itself shows
# it alone in the one workspace its token titles, returns under that title,
# is ordered after the workspace a fresh spawn from the same launcher would
# use, and its journal is never rewritten.
test_an_old_format_worker_parks_and_returns_beside_a_captain_named_workspace() {
  local dir out journal_before ws token
  dir=$(new_case old-format)
  herdr_set "$dir" '.workspaces[0].label = "helm" | .order_capable = true'
  add_worker "$dir" t1 7 1
  add_worker "$dir" t2 8 1
  journal_before=$(cat "$dir/home/state/t1.herdr-presentation")
  [ "$(sed -n 's/^version=//p' "$dir/home/state/t1.herdr-presentation")" = 1 ] \
    || fail "fixture: the old-format worker does not start from a version 1 journal"
  out=$(waiting "$dir" status)
  assert_contains "$out" "t1: visible - ready to park on the next pass" \
    "an old-format worker alone in its own presentation workspace was not eligible to park"
  out=$(park "$dir")
  assert_contains "$out" "parked t1 (PR 7 merge)" "the old-format worker did not park"
  assert_contains "$out" "parked t2 (PR 8 merge)" "the second old-format worker did not park"
  assert_parked "$dir" t1 7
  assert_parked "$dir" t2 8

  trigger_new_work "$dir"
  out=$(case_env "$dir" env HERDR_PANE_ID=w1:p1 HERDR_SOCKET_PATH="$dir/herdr.sock" HERDR_SESSION="$SESSION" \
    "$WAITING" reconcile 2>"$dir/return.err") || fail "the return pass failed: $(cat "$dir/return.err")"
  assert_contains "$out" "returned t1 (it wrote a new status (working))" "the old-format worker did not come back"
  assert_visible "$dir" t1
  ws=$(meta_value "$dir" t1 herdr_workspace_id)
  token=$(sed -n 's/^projection_id=//p' "$dir/home/state/t1.herdr-presentation")
  [ "$(herdr_state "$dir" '.workspaces[] | select(.workspace_id == $w) | .label' --arg w "$ws")" = "└ t1 · p:$token" ] \
    || fail "the old-format worker did not come back under the title its token gives it"
  assert_no_grep 'unreadable\|could not be rebound\|could not be resolved' "$dir/return.err" \
    "the old-format return warned falsely: $(cat "$dir/return.err")"
  [ "$(cat "$dir/home/state/t1.herdr-presentation")" = "$journal_before" ] \
    || fail "the old-format worker's journal was rewritten"
  [ "$(herdr_state "$dir" '.workspaces[0].label')" = helm ] || fail "the captain's own workspace was renamed"
  if command -v python3 >/dev/null 2>&1; then
    [ "$(herdr_state "$dir" '[.workspaces[].workspace_id] | index($w)' --arg w "$ws")" = 1 ] \
      || fail "the old-format worker was not ordered right after the launcher's helm workspace: $(herdr_state "$dir" '[.workspaces[].label]')"
  else
    printf 'note: python3 is absent, so ordering is unavailable and its position is not checked\n'
  fi
  assert_captain_focus_kept "$dir"

  # The returned worker is still provably its own, so once it is waiting on
  # its PR again and quiet, it parks again.
  printf 'done: PR https://github.com/o/r/pull/7 checks green\n' >> "$dir/home/state/t1.status"
  backdate "$dir/home/state/t1.status" "$dir/home/state/t1.meta"
  out=$(park "$dir")
  assert_contains "$out" "parked t1 (PR 7 merge)" "the returned old-format worker did not park again"

  # Without a launcher pane, and with no workspace carrying the home's label,
  # there is no exact parent: the worker still comes back, at the end.
  printf 'working: rebasing onto main\n' >> "$dir/home/state/t2.status"
  out=$(waiting "$dir" reconcile 2>"$dir/return2.err") || fail "the second return pass failed: $(cat "$dir/return2.err")"
  assert_contains "$out" "returned t2 (it wrote a new status (working))" "the second old-format worker did not come back"
  assert_visible "$dir" t2
  assert_grep "t2: its home workspace could not be resolved exactly; it comes back at the end of the sidebar" "$dir/return2.err" \
    "a return with no exact parent did not say where the worker came back"
  [ "$(herdr_state "$dir" '.workspaces[-1].workspace_id')" = "$(meta_value "$dir" t2 herdr_workspace_id)" ] \
    || fail "a return with no exact parent was moved"
  assert_scoped "$dir"
  pass "an old-format worker parks, comes back under its own title after the launcher's helm workspace, and keeps its journal"
}

test_unrecognized_switch_warns_once_per_pass() {
  local dir out warnings
  dir=$(new_case switch-misspelt)
  add_worker "$dir" t1 7
  add_worker "$dir" t2 8
  printf 'of\n' > "$dir/home/config/herdr-waiting-space"
  out=$(waiting "$dir" reconcile 2>"$dir/reconcile.err") || fail "reconcile failed: $(cat "$dir/reconcile.err")"
  [ -z "$out" ] || fail "a misspelt switch let a worker park: $out"
  warnings=$(grep -c 'unrecognized value "of"' "$dir/reconcile.err" || true)
  [ "$warnings" = 1 ] || fail "a reconcile pass named the misspelt switch $warnings times, not once: $(cat "$dir/reconcile.err")"
  pass "a reconcile pass names a misspelt switch once and keeps every worker visible"
}

test_never_parks_a_secondmate() {
  local dir out
  dir=$(new_case secondmate)
  add_worker "$dir" t1 7
  printf '%s\n' "kind=secondmate" >> "$dir/home/state/t1.meta"
  sed -i.bak '/^kind=ship$/d' "$dir/home/state/t1.meta" && rm -f "$dir/home/state/t1.meta.bak"
  backdate "$dir/home/state/t1.meta"
  out=$(park "$dir")
  [ -z "$out" ] || fail "a secondmate was moved: $out"
  assert_no_grep 'pane move ' "$dir/herdr.log" "a secondmate's pane was moved"
  case_env "$dir" "$SEND" t1 --key Enter > "$dir/send.out" 2>&1 || fail "steering the secondmate failed: $(cat "$dir/send.out")"
  assert_grep "$(pane_of "$dir" t1) enter" "$dir/sends.log" "the steer did not reach the secondmate"
  [ ! -e "$dir/home/state/t1.herdr-waiting-hold" ] || fail "steering a secondmate recorded a waiting-space action for it"
  pass "a secondmate is never parked, and steering one records nothing for the waiting space"
}

# --- coming back -------------------------------------------------------------

# comes_back <name> <expected-reason> <trigger-command...>: a parked worker
# returns to a workspace of its own on the next pass after the trigger.
# WORKER_AGENT=gone parks it with its agent already exited.
comes_back() {  # <name> <expected-reason> <trigger...>
  local name=$1 reason=$2 dir out journal
  shift 2
  dir=$(new_case "back-$name")
  add_worker "$dir" t1 7
  [ "${WORKER_AGENT:-live}" = live ] || setup_agent_gone "$dir"
  park "$dir" >/dev/null
  assert_parked "$dir" t1 7
  "$@" "$dir"
  out=$(park "$dir")
  assert_contains "$out" "returned t1 ($reason)" "$name: the parked worker did not come back"
  assert_visible "$dir" t1
  [ "$(herdr_state "$dir" '[.workspaces[] | select(.label == $l)] | length' --arg l "$WAITING_LABEL")" = 0 ] \
    || fail "$name: the waiting workspace outlived its last tab"
  assert_captain_focus_kept "$dir"
  journal=$(
    # shellcheck source=/dev/null
    . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_snapshot "$dir/home/state/t1.herdr-presentation" t1 || exit 1
    printf '%s %s %s' "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" "$FM_BACKEND_HERDR_JOURNAL_TAB_ID" "$FM_BACKEND_HERDR_JOURNAL_PANE_ID"
  ) || fail "$name: the presentation journal no longer reads"
  [ "$journal" = "$(meta_value "$dir" t1 herdr_workspace_id) $(meta_value "$dir" t1 herdr_tab_id) $(meta_value "$dir" t1 herdr_pane_id)" ] \
    || fail "$name: the presentation journal does not bind the returned endpoint"
  out=$(park "$dir")
  [ -z "$out" ] || fail "$name: a worker that just came back was parked again at once: $out"
  assert_scoped "$dir"
}

trigger_new_work() { printf 'working: rebasing onto main\n' >> "$1/home/state/t1.status"; }
trigger_owner_question() { printf 'needs-decision: rename the flag?\n' >> "$1/home/state/t1.status"; }
trigger_agent_working() { set_agent "$1" t1 working; }
trigger_agent_blocked() { set_agent "$1" t1 blocked; }
trigger_agent_started() { set_agent "$1" t1 idle; }
trigger_turn() { : > "$1/home/state/t1.turn-ended"; }
trigger_switch_off() { printf 'off\n' > "$1/home/config/herdr-waiting-space"; }
trigger_pr_closed() {
  waiting "$1" pr-outcome t1 closed-unmerged || fail "pr-outcome refused a closed PR"
  retire_pr_watch "$1" closed-unmerged
}

retire_pr_watch() {  # <case> <outcome>: the watcher's own retirement of an ended merge watch
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_poll_snapshot_capture "$1/home/state" t1 "$ROOT/bin/fm-pr-poll.sh" \
      && fm_pr_poll_retirement_publish "$1/home/state" t1 "$ROOT/bin/fm-pr-poll.sh" "$2" \
      && fm_pr_poll_retirement_recover_one "$1/home/state" t1 "$ROOT/bin/fm-pr-poll.sh"
  ) || fail "fixture: could not retire the PR merge watch"
}

test_parked_workers_come_back_when_active_again() {
  comes_back new-work "it wrote a new status (working)" trigger_new_work
  comes_back owner-question "it wrote a new status (needs-decision)" trigger_owner_question
  comes_back agent-working "its agent is working" trigger_agent_working
  comes_back agent-blocked "its agent is blocked" trigger_agent_blocked
  comes_back turn "it took a turn" trigger_turn
  comes_back switch-off "the waiting space was switched off" trigger_switch_off
  comes_back pr-closed "its PR merge watch ended without a merge" trigger_pr_closed
  pass "a parked worker comes back on new work, an owner question, a running or blocked agent, a turn, an opt-out, or a closed PR"
}

test_quiet_status_lines_keep_a_worker_parked() {
  local dir out
  dir=$(new_case quiet-lines)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  printf '%s\n' 'paused: still waiting on review' 'note: firstmate: nudged reviewers' >> "$dir/home/state/t1.status"
  out=$(park "$dir")
  [ -z "$out" ] || fail "a re-declared pause or a firstmate note brought the worker back: $out"
  assert_parked "$dir" t1 7
  pass "a re-declared pause and firstmate's own notes keep a worker parked"
}

test_merged_pr_keeps_worker_parked_for_teardown() {
  local dir out
  dir=$(new_case merged)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  waiting "$dir" pr-outcome t1 merged || fail "pr-outcome refused a merged PR"
  retire_pr_watch "$dir" merged
  out=$(park "$dir")
  [ -z "$out" ] || fail "a merged PR's worker was moved: $out"
  assert_parked "$dir" t1 7
  pass "a merged PR keeps its worker parked until teardown"
}

test_steer_brings_a_parked_worker_back_first() {
  local dir out pane
  dir=$(new_case steer)
  add_worker "$dir" t1 7
  add_worker "$dir" t2 8
  park "$dir" >/dev/null
  case_env "$dir" "$SEND" t1 --key Enter > "$dir/send.out" 2>&1 || fail "the steer failed: $(cat "$dir/send.out")"
  assert_visible "$dir" t1
  pane=$(pane_of "$dir" t1)
  assert_grep "$pane enter" "$dir/sends.log" "the steer did not reach the worker at its returned pane"
  [ "$(wc -l < "$dir/sends.log" | tr -d ' ')" = 1 ] || fail "the steer was delivered more than once"
  assert_parked "$dir" t2 8
  out=$(park "$dir")
  [ -z "$out" ] || fail "a just-steered worker was parked again at once: $out"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "steering a parked worker brings it back first and delivers to the returned pane"
}

# A park that has passed its activity check holds the task's metadata lock
# while it reads focus, before it writes its record. A steer arriving in that
# window must wait the park out and then bring the worker back, never slip
# past it to the pane the park is about to move.
test_a_steer_racing_a_park_still_reaches_the_worker_in_its_own_workspace() {
  local dir pid waited=0 pane
  dir=$(new_case race)
  add_worker "$dir" t1 7
  case_env "$dir" env FM_FAKE_HERDR_STALL_LOCK="$dir/home/state/.meta-t1.lock" \
    FM_FAKE_HERDR_STALL_MARK="$dir/stalled" "$WAITING" reconcile > "$dir/park.out" 2>&1 &
  pid=$!
  until [ -e "$dir/stalled" ]; do
    [ "$waited" -lt 200 ] || fail "the park never read focus inside the task's metadata lock"
    sleep 0.05
    waited=$((waited + 1))
  done
  case_env "$dir" "$SEND" t1 --key Enter > "$dir/send.out" 2>&1 || fail "the steer failed: $(cat "$dir/send.out")"
  wait "$pid" || fail "the racing park failed: $(cat "$dir/park.out")"
  assert_visible "$dir" t1
  pane=$(pane_of "$dir" t1)
  assert_grep "$pane enter" "$dir/sends.log" "the steer did not reach the worker in its own workspace"
  [ "$(wc -l < "$dir/sends.log" | tr -d ' ')" = 1 ] || fail "the steer was delivered more than once"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "a steer that races a park waits it out and reaches the worker in a workspace of its own"
}

test_lifecycle_control_brings_a_parked_worker_back_first() {
  local dir out pane
  dir=$(new_case control)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  out=$(case_env "$dir" "$ROOT/bin/fm-control.sh" t1 interrupt 2>&1) || fail "the interrupt failed: $out"
  assert_contains "$out" "interrupt-delivered t1" "the interrupt was not delivered"
  assert_visible "$dir" t1
  pane=$(pane_of "$dir" t1)
  assert_grep "$pane escape" "$dir/sends.log" "the interrupt did not reach the worker at its returned pane"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "a lifecycle action on a parked worker brings it back first and acts on the returned pane"
}

test_return_waits_while_the_captain_watches_the_parked_tab() {
  local dir out err
  dir=$(new_case watched)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  fake_herdr "$dir" tab focus "$(meta_value "$dir" t1 herdr_tab_id)" >/dev/null
  err=$(waiting "$dir" return t1 2>&1 >/dev/null) || fail "a deferred return reported failure"
  assert_contains "$err" "while the captain is looking at it" "the deferred return did not say why it waited"
  assert_parked "$dir" t1 7
  fake_herdr "$dir" tab focus w1:t1 >/dev/null
  out=$(park "$dir")
  assert_contains "$out" "returned t1 (firstmate acted on it)" "the deferred return did not happen once the captain looked away"
  assert_visible "$dir" t1
  pass "a return waits while the captain is looking at the parked tab and happens once they look away"
}

# --- workers whose agent exited ---------------------------------------------------

# A worker whose agent exited holds a bare shell, where no turn can run, so it
# parks once its PR is all it waits on, whatever its busy record last said,
# and stays parked across passes, notes, and re-declared pauses.
test_parks_and_holds_a_worker_whose_agent_exited() {
  local dir out gen before_herdr before_record moves pass_no
  dir=$(new_case gone-park)
  add_worker "$dir" t1 7
  add_worker "$dir" t2 8
  set_agent "$dir" t1 ""
  set_agent "$dir" t2 ""
  # t1's agent died mid-turn, so its busy record still claims that turn; t2's left none.
  gen=$(meta_value "$dir" t1 busy_gen)
  "$ROOT/bin/fm-busy-event.sh" apply "$dir/home/state" t1 busy --gen "$gen" --source claude-hook --event prompt \
    || fail "fixture: could not record t1 as busy"
  rm -f "$dir/home/state/t2.busy-state"
  out=$(waiting "$dir" status)
  assert_contains "$out" "t1: visible - ready to park on the next pass" \
    "a worker whose agent exited mid-turn was not ready to park: $out"
  assert_contains "$out" "t2: visible - ready to park on the next pass" \
    "a worker whose agent exited with no busy record was not ready to park: $out"
  out=$(park "$dir")
  assert_contains "$out" "parked t1 (PR 7 merge)" "a worker whose agent exited did not park"
  assert_contains "$out" "parked t2 (PR 8 merge)" "a second worker whose agent exited did not park"
  assert_parked "$dir" t1 7
  assert_parked "$dir" t2 8
  [ "$(herdr_state "$dir" '[.workspaces[] | select(.label == $l)] | length' --arg l "$WAITING_LABEL")" = 1 ] \
    || fail "workers whose agent exited did not share one waiting workspace"
  [ "$(herdr_state "$dir" '[.panes[] | select(.terminal_id == "term-t1")] | length')" = 1 ] \
    || fail "the parked shell did not keep its terminal"
  out=$(waiting "$dir" status)
  assert_contains "$out" "t1: parked in $(meta_value "$dir" t1 herdr_workspace_id) since" \
    "status did not report the worker whose agent exited as parked: $out"
  assert_contains "$out" "(PR 7 merge) - its agent has exited" "status did not say the parked worker's agent exited: $out"

  printf '%s\n' 'paused: still waiting on the captain merge' \
    'note: firstmate: rechecked; PR 7 still waits on the captain merge' >> "$dir/home/state/t1.status"
  before_herdr=$(cat "$dir/herdr.json")
  before_record=$(cat "$dir/home/state/t1.herdr-waiting")
  moves=$(grep -c '^pane move' "$dir/herdr.log")
  for pass_no in 1 2 3; do
    out=$(park "$dir")
    [ -z "$out" ] || fail "pass $pass_no moved a parked worker whose agent exited: $out"
  done
  [ "$(cat "$dir/herdr.json")" = "$before_herdr" ] || fail "holding a parked worker whose agent exited changed Herdr"
  [ "$(cat "$dir/home/state/t1.herdr-waiting")" = "$before_record" ] || fail "holding a parked worker rewrote its waiting record"
  [ "$(grep -c '^pane move' "$dir/herdr.log")" = "$moves" ] || fail "holding a parked worker moved a pane"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "a worker whose agent exited parks once its PR is all it waits on, whatever its busy record says, and stays parked"
}

# Every other condition still holds for a worker whose agent exited, and
# status names the real reason it stays visible.
test_a_worker_whose_agent_exited_still_needs_every_other_condition() {
  keep_visible gone-owner-question "it has an open decision (needs-decision)" setup_gone_then setup_owner_question
  keep_visible gone-blocked "it has an open decision (blocked)" setup_gone_then setup_blocked
  keep_visible gone-failed "its last status is failed" setup_gone_then setup_failed
  keep_visible gone-captain-held "its last status is captain-held" setup_gone_then setup_captain_held
  keep_visible gone-no-pr-watch "it has no armed PR merge watch" setup_gone_then setup_no_pr_watch
  keep_visible gone-recent-activity "it was active" setup_gone_then setup_recent_activity
  keep_visible gone-captain-looking "the captain is looking at it" setup_gone_then setup_captain_looking
  keep_visible gone-shared-workspace "its workspace holds more than its own tab" setup_gone_then setup_shared_workspace
  keep_visible gone-mid-work "its crew state is exited" setup_gone_then setup_still_working
  keep_visible gone-switch-off "the waiting space is switched off" setup_gone_then setup_switch_off
  keep_visible gone-no-record "it has no presentation record" setup_gone_then setup_flat_worker
  pass "a worker whose agent exited still stays visible for every other reason, and status names it"
}

# An agent that exits while its worker is parked keeps it parked, the record
# notes it once, and an agent starting in that pane again brings it back. A
# record written before the agent line existed still reads as a live agent.
test_a_parked_worker_stays_parked_when_its_agent_exits() {
  local dir out record before
  dir=$(new_case gone-while-parked)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  assert_parked "$dir" t1 7
  record="$dir/home/state/t1.herdr-waiting"
  grep -qx 'agent=live' "$record" || fail "a worker parked with an idle agent was not recorded as live: $(cat "$record")"
  # The same record as an earlier version of the owner wrote it.
  sed -i.bak -e 's/^version=2$/version=1/' -e '/^agent=/d' "$record" && rm -f "$record.bak"
  out=$(waiting "$dir" status)
  assert_contains "$out" "t1: parked in" "a version 1 waiting record no longer reads: $out"
  assert_not_contains "$out" "its agent has exited" "a version 1 record read as an exited agent"
  before=$(cat "$record")
  out=$(park "$dir")
  [ -z "$out" ] || fail "a converged pass over a version 1 record acted: $out"
  [ "$(cat "$record")" = "$before" ] || fail "a converged pass rewrote a version 1 record"

  set_agent "$dir" t1 ""
  out=$(park "$dir")
  [ -z "$out" ] || fail "an agent exiting brought its parked worker back: $out"
  assert_parked "$dir" t1 7
  if ! grep -qx 'version=2' "$record" || ! grep -qx 'agent=gone' "$record"; then
    fail "the pass did not record that the parked worker's agent exited: $(cat "$record")"
  fi
  out=$(waiting "$dir" status)
  assert_contains "$out" "(PR 7 merge) - its agent has exited" "status did not say the parked worker's agent exited: $out"
  before=$(cat "$record")
  out=$(park "$dir")
  [ -z "$out" ] || fail "a later pass moved the worker whose agent exited: $out"
  [ "$(cat "$record")" = "$before" ] || fail "a later pass rewrote the record again"

  trigger_agent_started "$dir"
  out=$(park "$dir")
  assert_contains "$out" "returned t1 (an agent started in its pane)" "an agent starting in the parked pane did not bring it back"
  assert_visible "$dir" t1
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "an agent exiting keeps its worker parked, the record notes it, and an agent starting there again brings it back"
}

test_a_parked_worker_whose_agent_exited_comes_back_when_needed() {
  WORKER_AGENT=gone comes_back gone-new-work "it wrote a new status (working)" trigger_new_work
  WORKER_AGENT=gone comes_back gone-owner-question "it wrote a new status (needs-decision)" trigger_owner_question
  WORKER_AGENT=gone comes_back gone-pr-closed "its PR merge watch ended without a merge" trigger_pr_closed
  WORKER_AGENT=gone comes_back gone-switch-off "the waiting space was switched off" trigger_switch_off
  WORKER_AGENT=gone comes_back gone-agent-started "an agent started in its pane" trigger_agent_started
  WORKER_AGENT=gone comes_back gone-agent-working "an agent started in its pane" trigger_agent_working
  pass "a parked worker whose agent exited comes back on new work, an owner question, a closed PR, an opt-out, or a new agent"
}

# A steer to a parked worker whose agent exited brings it back first; the send
# then refuses to type into the bare shell and names revive.
test_a_steer_brings_back_a_parked_worker_whose_agent_exited() {
  local dir out rc=0
  dir=$(new_case gone-steer)
  add_worker "$dir" t1 7
  setup_agent_gone "$dir"
  park "$dir" >/dev/null
  assert_parked "$dir" t1 7
  out=$(case_env "$dir" "$SEND" t1 "please rebase onto main" 2>&1) || rc=$?
  expect_code 1 "$rc" "a steer to a worker whose agent exited must not report delivery"
  assert_contains "$out" "agent has exited" "the steer did not say the agent exited: $out"
  assert_contains "$out" "bin/fm-control.sh t1 revive" "the steer did not name revive: $out"
  assert_visible "$dir" t1
  [ ! -s "$dir/sends.log" ] || fail "the steer typed into the bare shell: $(cat "$dir/sends.log")"
  out=$(park "$dir")
  [ -z "$out" ] || fail "a just-steered worker was parked again at once: $out"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  pass "a steer brings a parked worker whose agent exited back first, and nothing is typed into its shell"
}

# Revive on a parked worker whose agent exited brings it back first, then
# revives it in its own workspace as it would any stopped worker. Its id is
# this suite's own, because the relaunch keeps a temp root named after it.
test_revive_brings_a_parked_worker_back_first() {
  local dir out pane parked_pane id=hwrevive
  dir=$(new_case gone-revive)
  FM_TEST_CLEANUP_DIRS+=("/tmp/fm-$id")
  add_worker "$dir" "$id" 7 2 leased
  set_agent "$dir" "$id" ""
  park "$dir" >/dev/null
  assert_parked "$dir" "$id" 7
  mkdir -p "$dir/home/data/$id"
  printf '# %s\nKeep waiting on PR 7.\n' "$id" > "$dir/home/data/$id/brief.md"
  parked_pane=$(pane_of "$dir" "$id")
  out=$(case_env "$dir" env FM_CONTROL_POLL=0.1 FM_CONTROL_LAUNCH_WAIT=10 FM_CONTROL_HERDR_RESTORE_WAIT=1 \
    "$ROOT/bin/fm-control.sh" "$id" revive 2>&1) || fail "revive of a parked worker failed: $out"
  assert_contains "$out" "revived $id via=fresh" "revive did not revive the worker: $out"
  assert_visible "$dir" "$id"
  pane=$(pane_of "$dir" "$id")
  # Coming back moves the pane, which gives it a new id; nothing reached the parked one.
  [ "$pane" != "$parked_pane" ] || fail "revive did not bring the worker back out of the waiting space"
  assert_no_grep "$parked_pane " "$dir/sends.log" "the revive typed into the parked pane"
  grep -q -- "^$pane .*claude --dangerously-skip-permissions" "$dir/sends.log" \
    || fail "the revive did not launch the agent in the returned pane: $(cat "$dir/sends.log")"
  [ "$(herdr_state "$dir" '.panes[] | select(.pane_id == $p) | .agent_status' --arg p "$pane")" = idle ] \
    || fail "the revived pane holds no agent"
  [ "$(herdr_state "$dir" '[.panes[] | select(.terminal_id == $t)] | length' --arg t "term-$id")" = 1 ] \
    || fail "the revive did not keep the worker's own terminal"
  assert_captain_focus_kept "$dir"
  assert_scoped "$dir"
  rm -rf "/tmp/fm-$id"
  pass "revive brings a parked worker whose agent exited back to its own workspace first, then revives it there"
}

# --- failures never strand a pane ----------------------------------------------

test_refused_move_leaves_the_worker_where_it_was() {
  local dir before_meta before_ws out
  dir=$(new_case refused)
  add_worker "$dir" t1 7
  herdr_set "$dir" '.inject = "refuse"'
  before_meta=$(cat "$dir/home/state/t1.meta")
  before_ws=$(herdr_state "$dir" '.workspaces')
  out=$(waiting "$dir" reconcile 2>"$dir/reconcile.err")
  [ -z "$out" ] || fail "a refused move reported a park: $out"
  assert_grep "was refused (pane_move_refused); it stays in its own workspace" "$dir/reconcile.err" "the refused move did not say why"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before_meta" ] || fail "a refused move changed the endpoint"
  [ "$(herdr_state "$dir" '.workspaces')" = "$before_ws" ] || fail "a refused move changed Herdr"
  [ ! -e "$dir/home/state/t1.herdr-waiting" ] || fail "a refused move left a waiting record"
  out=$(park "$dir")
  assert_contains "$out" "parked t1" "the next pass did not retry the park"
  pass "a refused move leaves the worker exactly where it was and the next pass retries"
}

test_watcher_logs_why_a_move_was_refused() {
  local dir pid i log
  dir=$(new_case watcher-refused)
  add_worker "$dir" t1 7
  herdr_set "$dir" '.inject = "refuse"'
  log="$dir/home/state/.watch-triage.log"
  # A recent status keeps the watcher's earlier inactive-outcome pass from
  # ending the cycle, and a one-second quiet window still lets the worker park.
  touch "$dir/home/state/t1.status"
  sleep 2
  QUIET_SECS=1 case_env "$dir" env FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 \
    "$ROOT/bin/fm-watch.sh" > "$dir/watch.out" 2>&1 &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null && ! grep -q 'refused' "$log" 2>/dev/null; do
    sleep 0.1
    i=$((i + 1))
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_grep "herdr waiting space: warning: t1: the move into the waiting space was refused (pane_move_refused); it stays in its own workspace" "$log" \
    "the watcher did not log why Herdr refused the move"
  pass "the watcher's pass logs why Herdr refused a move"
}

test_ambiguous_moves_settle_from_where_herdr_says_the_pane_is() {
  local dir out before_meta
  dir=$(new_case garbled-moved)
  add_worker "$dir" t1 7
  herdr_set "$dir" '.inject = "garble-moved"'
  out=$(park "$dir")
  assert_contains "$out" "parked t1" "a move that happened behind an unreadable reply was not settled as a park"
  assert_parked "$dir" t1 7
  herdr_set "$dir" '.inject = "garble-moved"'
  trigger_new_work "$dir"
  out=$(park "$dir")
  assert_contains "$out" "returned t1" "a return that happened behind an unreadable reply was not settled"
  assert_visible "$dir" t1

  dir=$(new_case garbled-unmoved)
  add_worker "$dir" t1 7
  herdr_set "$dir" '.inject = "garble-unmoved"'
  before_meta=$(cat "$dir/home/state/t1.meta")
  out=$(waiting "$dir" reconcile 2>"$dir/reconcile.err")
  [ -z "$out" ] || fail "a move that never happened reported a park: $out"
  assert_grep "was not confirmed; it stays in its own workspace" "$dir/reconcile.err" "the unconfirmed move did not say so"
  [ "$(cat "$dir/home/state/t1.meta")" = "$before_meta" ] || fail "a move that never happened changed the endpoint"
  [ ! -e "$dir/home/state/t1.herdr-waiting" ] || fail "a move that never happened left a waiting record"
  pass "an ambiguous move settles from where Herdr says the pane is"
}

test_settle_finishes_a_move_a_crash_interrupted() {
  local dir old_ws old_tab old_pane home_real moved
  dir=$(new_case crashed)
  add_worker "$dir" t1 7
  old_ws=$(meta_value "$dir" t1 herdr_workspace_id)
  old_tab=$(meta_value "$dir" t1 herdr_tab_id)
  old_pane=$(meta_value "$dir" t1 herdr_pane_id)
  home_real=$(cd "$dir/home" && pwd -P)
  # The crash: the write-ahead record and the move landed, the bookkeeping did not.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-herdr-waiting-lib.sh"
    fm_herdr_waiting_record_write "$dir/home/state/t1.herdr-waiting" t1 "$home_real" "$SESSION" parking \
      "$old_ws" "$old_tab" "$old_pane" term-t1 "" "PR 7 merge" 0 1 "" live
  ) || fail "fixture: could not write the in-flight record"
  moved=$(fake_herdr "$dir" pane move "$old_pane" --new-workspace --label "$WAITING_LABEL" --tab-label "t1 · PR 7 merge" --no-focus) \
    || fail "fixture: the fake refused the interrupted move"
  [ -n "$moved" ] || fail "fixture: the interrupted move printed nothing"
  waiting "$dir" settle t1 || fail "settle failed on an interrupted park"
  assert_parked "$dir" t1 7
  grep -q '^phase=parked$' "$dir/home/state/t1.herdr-waiting" || fail "the settled park is not recorded as parked"

  dir=$(new_case crashed-unmoved)
  add_worker "$dir" t1 7
  old_ws=$(meta_value "$dir" t1 herdr_workspace_id)
  old_tab=$(meta_value "$dir" t1 herdr_tab_id)
  old_pane=$(meta_value "$dir" t1 herdr_pane_id)
  home_real=$(cd "$dir/home" && pwd -P)
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-herdr-waiting-lib.sh"
    fm_herdr_waiting_record_write "$dir/home/state/t1.herdr-waiting" t1 "$home_real" "$SESSION" parking \
      "$old_ws" "$old_tab" "$old_pane" term-t1 "" "PR 7 merge" 0 1 "" live
  ) || fail "fixture: could not write the in-flight record"
  waiting "$dir" settle t1 || fail "settle failed on a park that never moved"
  [ ! -e "$dir/home/state/t1.herdr-waiting" ] || fail "a park that never moved kept its waiting record"
  [ "$(meta_value "$dir" t1 herdr_pane_id)" = "$old_pane" ] || fail "a park that never moved changed the endpoint"
  pass "settle finishes an interrupted move from where Herdr says the pane is and undoes one that never happened"
}

test_parks_into_an_existing_waiting_workspace_after_restart_of_the_pass() {
  local dir out ws_count
  dir=$(new_case join-existing)
  add_worker "$dir" t1 7
  park "$dir" >/dev/null
  add_worker "$dir" t2 8
  out=$(park "$dir")
  assert_contains "$out" "parked t2 (PR 8 merge)" "a later worker did not park"
  ws_count=$(herdr_state "$dir" '[.workspaces[] | select(.label == $l)] | length' --arg l "$WAITING_LABEL")
  [ "$ws_count" = 1 ] || fail "a later worker opened a second waiting workspace"
  pass "a later worker joins the existing waiting workspace"
}

test_usage_and_knobs_are_checked() {
  local dir rc
  dir=$(new_case usage)
  rc=0
  waiting "$dir" bogus >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unknown subcommand must be a usage error"
  rc=0
  case_env "$dir" env FM_HERDR_WAITING_QUIET_SECS=0 "$WAITING" reconcile >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "a quiet window below one second must be refused"
  rc=0
  waiting "$dir" return '../t1' >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an unsafe task id must be refused"
  rc=0
  waiting "$dir" reconcile >/dev/null 2>&1 || rc=$?
  expect_code 0 "$rc" "a home with no Herdr task must pass quietly"
  pass "usage errors, unsafe ids, and out-of-range knobs are refused; an empty home passes quietly"
}

test_parks_idle_pr_waits_in_one_shared_waiting_workspace
test_reconcile_is_idempotent
test_keeps_workers_that_must_stay_visible
test_keeps_workers_outside_their_own_presentation_workspace
test_an_old_format_worker_parks_and_returns_beside_a_captain_named_workspace
test_unrecognized_switch_warns_once_per_pass
test_never_parks_a_secondmate
test_parked_workers_come_back_when_active_again
test_quiet_status_lines_keep_a_worker_parked
test_merged_pr_keeps_worker_parked_for_teardown
test_steer_brings_a_parked_worker_back_first
test_a_steer_racing_a_park_still_reaches_the_worker_in_its_own_workspace
test_lifecycle_control_brings_a_parked_worker_back_first
test_return_waits_while_the_captain_watches_the_parked_tab
test_parks_and_holds_a_worker_whose_agent_exited
test_a_worker_whose_agent_exited_still_needs_every_other_condition
test_a_parked_worker_stays_parked_when_its_agent_exits
test_a_parked_worker_whose_agent_exited_comes_back_when_needed
test_a_steer_brings_back_a_parked_worker_whose_agent_exited
test_revive_brings_a_parked_worker_back_first
test_refused_move_leaves_the_worker_where_it_was
test_watcher_logs_why_a_move_was_refused
test_ambiguous_moves_settle_from_where_herdr_says_the_pane_is
test_settle_finishes_a_move_a_crash_interrupted
test_parks_into_an_existing_waiting_workspace_after_restart_of_the_pass
test_usage_and_knobs_are_checked

echo "all fm-herdr-waiting tests passed"
