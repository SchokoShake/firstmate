#!/usr/bin/env bash
# fm-herdr-waiting.sh - the one owner of Herdr waiting-space placement: it parks
# a worker whose only wait is a pull request's review or merge, and whose agent
# is idle or has exited, as one tab of this home's shared waiting workspace,
# and brings it back to a workspace of its own as soon as it is active again
# (docs/herdr-backend.md "Waiting space").
#
# Usage:
#   fm-herdr-waiting.sh reconcile
#   fm-herdr-waiting.sh return <task-id>
#   fm-herdr-waiting.sh pr-outcome <task-id> merged|closed-unmerged
#   fm-herdr-waiting.sh settle <task-id>
#   fm-herdr-waiting.sh status
#
# reconcile  bin/fm-watch.sh runs it every poll cycle. At most once per
#            FM_HERDR_WAITING_SCAN_SECS (default 30, 0..3600; 0 is every call)
#            it reads each task of this home from current state and converges
#            its placement, within an aggregate FM_HERDR_WAITING_BUDGET_SECS
#            (default 10, 1..60) that resumes after the last task visited.
#            It prints one line per park or return and nothing on a quiet
#            pass, and never wakes firstmate.
# return     bin/fm-send.sh before any message or key and bin/fm-control.sh
#            before any lifecycle verb record their action first through
#            fm_herdr_waiting_note_action (bin/fm-herdr-waiting-lib.sh), which
#            keeps a visible worker out of the waiting space for the quiet
#            window, and call this only when the task has a waiting record. It
#            records the action too and brings a parked worker back before the
#            action reads its endpoint. A failed return leaves the worker where
#            it was, prints why, and exits 1; the caller still acts on the
#            endpoint the metadata records.
# pr-outcome bin/fm-watch.sh calls it when a PR merge watch ends. A merged PR
#            keeps its parked worker in place, so teardown closes its tab from
#            the waiting space; any other outcome brings the worker back.
# settle     bin/fm-teardown.sh calls it before it locks the task. It finishes
#            or undoes the bookkeeping of a move a crash interrupted, from where
#            Herdr says the pane is, and never moves a pane. Exit 1 means the
#            move is still unsettled; teardown then refuses.
# status     Read-only: one line per Herdr task of this home naming where it is
#            and, for a visible worker, the first thing keeping it visible; a
#            parked worker whose agent exited says so.
#
# A worker parks only when every one of these holds:
#   - config/herdr-waiting-space is on (the default) and Herdr supports pane.move;
#   - it is a crewmate or scout this home records on Herdr, never a secondmate
#     or a remote route;
#   - it sits alone in its own presentation workspace: its version 2
#     presentation journal binds that endpoint exactly, or, for an old version
#     1 journal, which records only its token, Herdr shows the recorded
#     workspace as the one workspace carrying exactly the title that token
#     gives it;
#   - its recorded PR has an armed, valid merge watch (bin/fm-pr-lib.sh);
#   - nothing touched its status log, turn-end marker, or metadata, and
#     firstmate did not act on it, for FM_HERDR_WAITING_QUIET_SECS (default
#     300, 1..86400; the floor keeps activity in the second a worker parks
#     distinguishable from activity before it);
#   - its status log holds no open decision and its last line is not
#     needs-decision, blocked, failed, or a captain hold, so a worker waiting
#     on the captain stays visible;
#   - Herdr reads no agent in its pane, because its agent exited and nothing
#     can be mid-turn at a bare shell, or reads its agent as registered and
#     idle or done while the busy contract reads idle;
#   - bin/fm-crew-state.sh reads done or paused;
#   - the captain is not looking at its workspace.
# Its waiting record keeps whether it parked with its agent gone, and a pass
# that finds a parked worker's agent gone records that too.
# A parked worker comes back when firstmate acts on it, it writes a status line
# other than paused: or resolved, it takes a turn, an open decision appears,
# its PR watch ends without a merge, an agent starts in a pane its record
# marks gone, Herdr reads its agent as working or blocked, the busy contract
# reads busy, or the switch is off. An agent that exits while parked keeps the
# worker parked: a gone agent is a state it may park in. It returns to a
# recreated workspace with its own label, ordered after its parent like a
# fresh projection: the parent a version 2 journal records, or for a version 1
# journal the one a fresh spawn from this process would use
# (fm_backend_herdr_projection_parent_workspace); with no exact parent it stays
# last, where Herdr appends it. A return whose tab is the captain's active tab
# waits until the captain looks away.
#
# Every move holds the task's metadata lock and then the named session's
# presentation lock, captures focus first and restores it after, and keeps the
# pane's process, screen, and scrollback. A verified move rebinds the task's
# endpoint (bin/fm-backend.sh), a version 2 presentation journal on return
# (bin/backends/herdr.sh), the watcher's per-window markers
# (bin/fm-wake-lib.sh), and its push-transition marker to the new pane id. A
# refused move changes nothing. A move whose outcome is ambiguous, or whose
# bookkeeping a crash interrupted, stays recorded as in flight
# (bin/fm-herdr-waiting-lib.sh) and is settled from where Herdr then says the
# pane is before anything else happens to that task. Only this home's recorded
# direct reports are ever moved.
set -u
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
SCAN_MARKER="$STATE/.herdr-waiting-scan"
SCAN_LOCK="$STATE/.herdr-waiting-scan.lock"

# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-herdr-waiting-lib.sh
. "$SCRIPT_DIR/fm-herdr-waiting-lib.sh"

usage() {
  sed -n '2,/^set -u$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

die() {
  printf 'fm-herdr-waiting: %s\n' "$*" >&2
  exit 2
}

hw_warn() {
  printf 'warning: herdr waiting space: %s\n' "$*" >&2
}

hw_move_failure() {
  if [ -n "${FM_BACKEND_HERDR_MOVE_ERROR:-}" ]; then
    printf 'refused (%s)' "$FM_BACKEND_HERDR_MOVE_ERROR"
  else
    printf 'not confirmed'
  fi
}

hw_knob() {  # <variable> <default> <min> <max>
  local name=$1 value
  value=${!name:-$2}
  case "$value" in
    ''|*[!0-9]*) die "$name must be a whole number from $3 to $4" ;;
  esac
  [ "$value" -ge "$3" ] && [ "$value" -le "$4" ] || die "$name must be a whole number from $3 to $4"
  printf '%s' "$value"
}

QUIET_SECS=$(hw_knob FM_HERDR_WAITING_QUIET_SECS 300 1 86400) || exit 2
SCAN_SECS=$(hw_knob FM_HERDR_WAITING_SCAN_SECS 30 0 3600) || exit 2
BUDGET_SECS=$(hw_knob FM_HERDR_WAITING_BUDGET_SECS 10 1 60) || exit 2

[ -d "$STATE" ] || exit 0
fm_backend_source herdr || die "the Herdr adapter could not be loaded"

HOME_REAL=
HW_META_LOCK=
HW_META_LOCK_HELD=0
HW_SESSION_LOCK=
HW_SESSION_LOCK_HELD=0
HW_SCAN_LOCK_HELD=0
HW_CAPABLE_SESSION=
HW_CAPABLE=
HW_SWITCH=
HW_WHY=

hw_release_task_locks() {
  if [ "$HW_SESSION_LOCK_HELD" = 1 ]; then
    fm_lock_release "$HW_SESSION_LOCK" || true
    HW_SESSION_LOCK_HELD=0
  fi
  if [ "$HW_META_LOCK_HELD" = 1 ]; then
    fm_lock_release "$HW_META_LOCK" || true
    HW_META_LOCK_HELD=0
  fi
}

hw_cleanup() {
  hw_release_task_locks
  if [ "$HW_SCAN_LOCK_HELD" = 1 ]; then
    fm_lock_release "$SCAN_LOCK" || true
    HW_SCAN_LOCK_HELD=0
  fi
}
trap hw_cleanup EXIT

hw_try_lock() {  # <lock> <attempts>
  local attempt=1
  while ! fm_lock_try_acquire "$1"; do
    [ "$attempt" -lt "$2" ] || return 1
    attempt=$((attempt + 1))
    sleep 0.1
  done
}

hw_home_real() {
  [ -n "$HOME_REAL" ] || HOME_REAL=$(fm_backend_herdr_projection_home_identity "$FM_HOME" 2>/dev/null) || HOME_REAL=
  [ -n "$HOME_REAL" ]
}

hw_switch_on() {
  [ "$HW_SWITCH" = on ]
}

hw_capable() {  # <session>, cached per session for this run
  if [ "$HW_CAPABLE_SESSION" != "$1" ]; then
    HW_CAPABLE_SESSION=$1
    if fm_backend_herdr_pane_move_capable "$1"; then HW_CAPABLE=1; else HW_CAPABLE=0; fi
  fi
  [ "$HW_CAPABLE" = 1 ]
}

hw_task_ids() {
  local meta id
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && [ ! -L "$meta" ] || continue
    id=${meta##*/}
    id=${id%.meta}
    fm_pr_task_id_valid "$id" || continue
    printf '%s\n' "$id"
  done
}

# hw_load <task-id>: read one task fresh. Succeeds only for a crewmate or scout
# this home records on Herdr with a valid exact endpoint.
hw_load() {  # <task-id>
  HW_ID=$1
  HW_META="$STATE/$1.meta"
  HW_RECORD=$(fm_herdr_waiting_record_path "$STATE" "$1")
  HW_HOLD=$(fm_herdr_waiting_hold_path "$STATE" "$1")
  HW_JOURNAL=$(fm_backend_herdr_projection_journal_path "$STATE" "$1")
  HW_STATUS="$STATE/$1.status"
  HW_SESSION=
  HW_WS=
  HW_TAB=
  HW_PANE=
  HW_WINDOW=
  HW_AGENT=
  HW_AGENT_STATUS=
  fm_herdr_waiting_in_scope "$HW_META" || return 1
  fm_backend_validate_task_endpoint "$HW_META" "$1" 2>/dev/null || return 1
  [ "$FM_BACKEND_VALIDATED_BACKEND" = herdr ] || return 1
  HW_WINDOW=$FM_BACKEND_VALIDATED_TARGET
  HW_SESSION=$(fm_backend_meta_exact_value "$HW_META" herdr_session) || return 1
  HW_WS=$(fm_backend_meta_exact_value "$HW_META" herdr_workspace_id) || return 1
  HW_TAB=$(fm_backend_meta_exact_value "$HW_META" herdr_tab_id) || return 1
  HW_PANE=$(fm_backend_meta_exact_value "$HW_META" herdr_pane_id) || return 1
}

hw_record_present() {
  [ -e "$HW_RECORD" ] || [ -L "$HW_RECORD" ]
}

hw_status_size() {
  if [ -f "$HW_STATUS" ]; then
    wc -c < "$HW_STATUS" 2>/dev/null | tr -d '[:space:]'
  else
    printf '0'
  fi
}

hw_latest_activity() {
  local latest=0 path mtime
  for path in "$HW_STATUS" "$STATE/$HW_ID.turn-ended" "$HW_META" "$HW_HOLD"; do
    mtime=$(fm_path_mtime "$path") || continue
    [ "$mtime" -le "$latest" ] || latest=$mtime
  done
  printf '%s' "$latest"
}

hw_reason() {
  fm_pr_metadata_identity_parse "$HW_META" || return 1
  case "$FM_PR_META_PROVIDER" in
    gitlab) printf 'MR %s merge' "$FM_PR_META_NUMBER" ;;
    *) printf 'PR %s merge' "$FM_PR_META_NUMBER" ;;
  esac
}

# hw_presentation_blocker: why this worker is not known to sit in its own
# presentation workspace, or nothing. A version 2 journal must bind the
# recorded endpoint exactly. An old version 1 journal records only its
# 128-bit token, so Herdr itself must show the recorded workspace as the one
# workspace titled exactly as that token titles it; with the full check below
# that the workspace holds only this worker's tab and pane, that is the same
# ownership a version 2 binding records. Every reason names only what was
# observed, never a guessed cause.
hw_presentation_blocker() {
  local token shape
  if [ ! -e "$HW_JOURNAL" ] && [ ! -L "$HW_JOURNAL" ]; then
    printf 'it has no presentation record'
    return 0
  fi
  fm_backend_herdr_projection_journal_snapshot "$HW_JOURNAL" "$HW_ID" \
    || { printf 'its presentation record is unreadable'; return 0; }
  token=$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID
  if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ]; then
    if ! hw_home_real || [ "$FM_BACKEND_HERDR_JOURNAL_HOME" != "$HOME_REAL" ]; then
      printf 'its presentation record names another home'
    elif [ "$FM_BACKEND_HERDR_JOURNAL_SESSION" != "$HW_SESSION" ]; then
      printf 'its presentation record names another Herdr session'
    elif [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID:$FM_BACKEND_HERDR_JOURNAL_TAB_ID:$FM_BACKEND_HERDR_JOURNAL_PANE_ID" \
         != "$HW_WS:$HW_TAB:$HW_PANE" ]; then
      printf 'its presentation record does not name where it runs'
    fi
    return 0
  fi
  shape=$(fm_backend_herdr_projection_title_shape "$HW_SESSION" "$token" "$HW_WS" \
    "$(fm_backend_herdr_projection_workspace_label "$HW_ID" "$token")") || shape=
  case "$shape" in
    own) ;;
    missing) printf 'no workspace carries its presentation title' ;;
    elsewhere) printf 'it runs outside the workspace carrying its presentation title' ;;
    retitled) printf 'its workspace title does not match its presentation record' ;;
    duplicate) printf 'more than one workspace carries its presentation title' ;;
    *) printf 'Herdr could not be read to find its presentation workspace' ;;
  esac
}

# hw_status_blocker: why the status log keeps this worker visible, or nothing.
hw_status_blocker() {
  local open last verb
  open=$(status_open_decisions "$HW_STATUS" 2>/dev/null)
  if [ -n "$open" ]; then
    verb=$(printf '%s\n' "$open" | tail -n 1 | cut -f2)
    printf 'it has an open decision (%s)' "$verb"
    return 0
  fi
  last=$(last_status_line "$HW_STATUS")
  verb=$(status_line_verb "$last")
  case "$verb" in
    needs-decision|blocked|failed|"${FM_CLASSIFY_CAPTAIN_HELD_VERB:-$FM_CLASSIFY_CAPTAIN_HELD_VERB_DEFAULT}")
      printf 'its last status is %s' "$verb"
      ;;
  esac
}

hw_agent_read() {
  HW_AGENT=$(fm_backend_herdr_pane_agent_state "$HW_SESSION" "$HW_PANE")
  HW_AGENT_STATUS=
  [ "$HW_AGENT" != live ] || HW_AGENT_STATUS=$(fm_backend_herdr_agent_status_raw "$HW_SESSION" "$HW_PANE")
}

# hw_agent_blocker: why the agent state hw_agent_read last read keeps this
# worker visible, or nothing. No agent in the pane means its agent exited: a
# bare shell holds no turn, and the busy contract has no agent to read there.
hw_agent_blocker() {
  local busy
  case "$HW_AGENT" in
    no-agent) return 0 ;;
    live) ;;
    *) printf 'its agent reads %s' "$HW_AGENT"; return 0 ;;
  esac
  case "$HW_AGENT_STATUS" in
    idle|done) ;;
    *) printf 'its agent is %s' "${HW_AGENT_STATUS:-unreadable}"; return 0 ;;
  esac
  busy=$(fm_busy_classify_meta "$HW_META" "$HW_ID" "$STATE")
  [ "${busy%% *}" = idle ] || printf 'the busy contract reads %s' "${busy%% *}"
}

hw_crew_state() {
  local out
  out=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" "$SCRIPT_DIR/fm-crew-state.sh" "$HW_ID" 2>/dev/null) || out=
  out=${out#state: }
  printf '%s' "${out%% *}"
}

# hw_park_blocker <cheap|full>: print the first reason this visible worker
# must stay visible, or nothing when it may park. "cheap" rereads only the
# durable records, plus the one Herdr read an old version 1 presentation
# record needs in place of the binding it lacks, for the recheck under the
# locks.
hw_park_blocker() {  # <cheap|full>
  local depth=$1 now latest blocker focus crew
  hw_switch_on || { printf 'the waiting space is switched off'; return 0; }
  blocker=$(hw_presentation_blocker)
  [ -z "$blocker" ] || { printf '%s' "$blocker"; return 0; }
  fm_pr_poll_artifacts_valid "$STATE" "$HW_ID" "$SCRIPT_DIR/fm-pr-poll.sh" \
    || { printf 'it has no armed PR merge watch'; return 0; }
  hw_reason >/dev/null || { printf 'its PR record is unreadable'; return 0; }
  now=$(date +%s)
  latest=$(hw_latest_activity)
  if [ $((now - latest)) -lt "$QUIET_SECS" ]; then
    printf 'it was active %ss ago' "$((now - latest))"
    return 0
  fi
  blocker=$(hw_status_blocker)
  [ -z "$blocker" ] || { printf '%s' "$blocker"; return 0; }
  [ "$depth" = full ] || return 0
  hw_capable "$HW_SESSION" || { printf 'this Herdr cannot move panes'; return 0; }
  focus=$(fm_backend_herdr_projection_focus_snapshot "$HW_SESSION") \
    || { printf 'the captain'"'"'s focus could not be read'; return 0; }
  [ "${focus%%$'\t'*}" != "$HW_WS" ] || { printf 'the captain is looking at it'; return 0; }
  fm_backend_herdr_workspace_holds_only "$HW_SESSION" "$HW_WS" "$HW_TAB" "$HW_PANE" \
    || { printf 'its workspace holds more than its own tab'; return 0; }
  hw_agent_read
  blocker=$(hw_agent_blocker)
  [ -z "$blocker" ] || { printf '%s' "$blocker"; return 0; }
  crew=$(hw_crew_state)
  case "$crew" in
    done|paused) ;;
    *) printf 'its crew state is %s' "${crew:-unreadable}"; return 0 ;;
  esac
}

# hw_new_status_activity: the verb of the first status line written since the
# worker parked that shows it acting, or nothing. Re-declared pauses,
# decision closures, and firstmate's own notes are not activity.
hw_new_status_activity() {
  local size line verb
  size=$(hw_status_size)
  [ "$size" -ge "$FM_HW_STATUS_BYTES" ] || { printf 'rewritten'; return 0; }
  [ "$size" -gt "$FM_HW_STATUS_BYTES" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      ''|'note: firstmate:'*) continue ;;
    esac
    verb=$(status_line_verb "$line")
    case "$verb" in
      "${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}"|resolved) continue ;;
    esac
    printf '%s' "${verb:-an unrecognized line}"
    return 0
  done <<FMEOF
$(tail -c +"$((FM_HW_STATUS_BYTES + 1))" "$HW_STATUS" 2>/dev/null)
FMEOF
}

# hw_return_reason <cheap|full>: why this parked worker must come back now, or
# nothing while it may stay. Needs a parsed parked record, and for full the
# agent state hw_agent_read last read (hw_return_why reads it). A marker
# stamped in the second the worker parked counts as activity: the quiet window
# of at least one second guarantees every marker read before the park is older
# than that.
hw_return_reason() {  # <cheap|full>
  local depth=$1 hold turn activity busy
  hw_switch_on || { printf 'the waiting space was switched off'; return 0; }
  hold=$(fm_path_mtime "$HW_HOLD") || hold=0
  [ "$hold" -lt "$FM_HW_PARKED_EPOCH" ] || { printf 'firstmate acted on it'; return 0; }
  activity=$(hw_new_status_activity)
  [ -z "$activity" ] || { printf 'it wrote a new status (%s)' "$activity"; return 0; }
  turn=$(fm_path_mtime "$STATE/$HW_ID.turn-ended") || turn=0
  [ "$turn" -lt "$FM_HW_PARKED_EPOCH" ] || { printf 'it took a turn'; return 0; }
  [ -z "$(status_open_decisions "$HW_STATUS" 2>/dev/null)" ] || { printf 'it has an open decision'; return 0; }
  if [ "$FM_HW_PR_OUTCOME" != merged ] \
     && [ ! -e "$STATE/$HW_ID.pr-poll" ] && [ ! -e "$STATE/$HW_ID.check.sh" ]; then
    printf 'its PR merge watch ended without a merge'
    return 0
  fi
  [ "$depth" = full ] || return 0
  # No agent is where a worker whose agent exited may stay, and a pane Herdr
  # cannot read decides nothing.
  [ "$HW_AGENT" = live ] || return 0
  [ "$FM_HW_AGENT" != gone ] || { printf 'an agent started in its pane'; return 0; }
  case "$HW_AGENT_STATUS" in
    working|blocked) printf 'its agent is %s' "$HW_AGENT_STATUS"; return 0 ;;
  esac
  busy=$(fm_busy_classify_meta "$HW_META" "$HW_ID" "$STATE")
  [ "${busy%% *}" != busy ] || printf 'the busy contract reads busy'
}

# hw_return_why: set HW_WHY to hw_return_reason, reading Herdr's agent state
# only once the durable records alone would keep the worker parked.
hw_return_why() {
  HW_WHY=$(hw_return_reason cheap)
  [ -z "$HW_WHY" ] || return 0
  hw_agent_read
  HW_WHY=$(hw_return_reason full)
}

# hw_note_agent_gone: record that a worker parked with a live agent now has
# none, so an agent starting in its pane later brings it back. Takes only the
# task's metadata lock, because it moves nothing.
hw_note_agent_gone() {
  HW_META_LOCK=$(fm_meta_lock_path "$HW_META") || return 0
  hw_try_lock "$HW_META_LOCK" 1 || return 0
  HW_META_LOCK_HELD=1
  if hw_load "$HW_ID" && hw_record_present && hw_parse_record && [ "$FM_HW_PHASE" = parked ] \
     && hw_record_binds_endpoint && [ "$FM_HW_AGENT" = live ]; then
    hw_agent_read
    if [ "$HW_AGENT" = no-agent ]; then
      FM_HW_AGENT=gone
      hw_write_record parked "$FM_HW_WORKSPACE_ID" "$FM_HW_TAB_ID" "$FM_HW_PANE_ID" "$FM_HW_WAITING_WORKSPACE_ID" \
        || hw_warn "$HW_ID: its agent exited, but its waiting record could not note that"
    fi
  fi
  hw_release_task_locks
}

# hw_record_binds_endpoint: the parsed record names exactly the recorded endpoint.
hw_record_binds_endpoint() {
  [ "$FM_HW_SESSION" = "$HW_SESSION" ] && [ "$FM_HW_WORKSPACE_ID" = "$HW_WS" ] \
    && [ "$FM_HW_TAB_ID" = "$HW_TAB" ] && [ "$FM_HW_PANE_ID" = "$HW_PANE" ] \
    && [ "$FM_HW_HOME" = "$HOME_REAL" ]
}

hw_write_record() {  # <phase> <workspace> <tab> <pane> <waiting-workspace>
  fm_herdr_waiting_record_write "$HW_RECORD" "$HW_ID" "$HOME_REAL" "$HW_SESSION" "$1" \
    "$2" "$3" "$4" "$FM_HW_TERMINAL_ID" "$5" "$FM_HW_REASON" \
    "$FM_HW_STATUS_BYTES" "$FM_HW_PARKED_EPOCH" "$FM_HW_PR_OUTCOME" "$FM_HW_AGENT"
}

# hw_follow <new-workspace> <new-tab> <new-pane>: point every per-endpoint
# record at the pane's new ids. The metadata compare-and-swap refuses unless
# it still names the ids loaded into HW_*, so a rerun after success is a no-op.
hw_follow() {  # <new-workspace> <new-tab> <new-pane>
  local new_window="$HW_SESSION:$3"
  if [ "$HW_PANE" != "$3" ] || [ "$HW_WS" != "$1" ] || [ "$HW_TAB" != "$2" ]; then
    fm_backend_meta_rebind_herdr_endpoint "$HW_META" "$HW_ID" "$HW_WS" "$HW_TAB" "$HW_PANE" "$1" "$2" "$3" \
      || return 1
  fi
  fm_watch_window_markers_rekey "$STATE" "$HW_WINDOW" "$new_window" || true
  fm_backend_rekey_transition herdr "$STATE" "$HW_WINDOW" "$new_window" || true
  HW_WS=$1
  HW_TAB=$2
  HW_PANE=$3
  HW_WINDOW=$new_window
}

# hw_rebind_journal: point a version 2 journal at the returned pane. An old
# version 1 journal records only its token, whose title the return recreates,
# so there is nothing to follow.
hw_rebind_journal() {  # <new-workspace> <new-tab> <new-pane>
  fm_backend_herdr_projection_journal_snapshot "$HW_JOURNAL" "$HW_ID" || return 1
  [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ] || return 0
  [ "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID:$FM_BACKEND_HERDR_JOURNAL_TAB_ID:$FM_BACKEND_HERDR_JOURNAL_PANE_ID" != "$1:$2:$3" ] \
    || return 0
  fm_backend_herdr_projection_journal_rebind "$HW_JOURNAL" "$HW_ID" \
    "$FM_BACKEND_HERDR_JOURNAL_WORKSPACE_ID" "$FM_BACKEND_HERDR_JOURNAL_TAB_ID" \
    "$FM_BACKEND_HERDR_JOURNAL_PANE_ID" "$1" "$2" "$3"
}

# hw_waiting_workspace: this home's live waiting workspace, taken from the
# exact id another parked worker's record holds and confirmed by its label, or
# nothing when no worker of this home is parked. Callers run it in a command
# substitution, so the record parses here leave their own FM_HW_* untouched.
hw_waiting_workspace() {
  local id record label want
  want=$(fm_backend_herdr_waiting_workspace_label)
  for record in "$STATE"/*"$FM_HERDR_WAITING_RECORD_SUFFIX"; do
    [ -f "$record" ] && [ ! -L "$record" ] || continue
    id=${record##*/}
    id=${id%"$FM_HERDR_WAITING_RECORD_SUFFIX"}
    [ "$id" != "$HW_ID" ] || continue
    fm_herdr_waiting_record_parse "$record" "$id" || continue
    [ "$FM_HW_PHASE" = parked ] && [ "$FM_HW_SESSION" = "$HW_SESSION" ] \
      && [ "$FM_HW_HOME" = "$HOME_REAL" ] || continue
    label=$(fm_backend_herdr_workspace_label_of "$HW_SESSION" "$FM_HW_WAITING_WORKSPACE_ID") || continue
    if [ "$label" = "$want" ]; then
      printf '%s' "$FM_HW_WAITING_WORKSPACE_ID"
      return 0
    fi
  done
  return 0
}

# hw_settle: finish or undo a move the record marks in flight, from where Herdr
# says the pane is. Needs both locks and a parsed in-flight record.
hw_settle() {
  local rc=0 located_pane located_tab located_ws label want
  fm_backend_herdr_pane_locate "$FM_HW_SESSION" "$FM_HW_PANE_ID" || rc=$?
  if [ "$rc" -eq 2 ]; then
    hw_warn "$HW_ID: could not read where its pane is; its interrupted move stays recorded for the next pass"
    return 1
  fi
  if [ "$rc" -eq 1 ]; then
    # The pane is gone: keep teardown's view consistent with the endpoint the
    # metadata now records.
    if [ "$HW_WS:$HW_TAB:$HW_PANE" = "$FM_HW_WORKSPACE_ID:$FM_HW_TAB_ID:$FM_HW_PANE_ID" ] \
       && [ "$FM_HW_PHASE" = parking ]; then
      rm -f -- "$HW_RECORD"
    else
      hw_write_record parked "$HW_WS" "$HW_TAB" "$HW_PANE" "$HW_WS" || return 1
    fi
    return 0
  fi
  located_pane=$FM_BACKEND_HERDR_LOCATED_PANE_ID
  located_tab=$FM_BACKEND_HERDR_LOCATED_TAB_ID
  located_ws=$FM_BACKEND_HERDR_LOCATED_WORKSPACE_ID
  if [ -n "$FM_HW_TERMINAL_ID" ] && [ -n "$FM_BACKEND_HERDR_LOCATED_TERMINAL_ID" ] \
     && [ "$FM_HW_TERMINAL_ID" != "$FM_BACKEND_HERDR_LOCATED_TERMINAL_ID" ]; then
    hw_warn "$HW_ID: the pane its record names now holds another terminal; leaving its records for inspection"
    return 1
  fi
  if [ "$located_pane" = "$FM_HW_PANE_ID" ] && [ "$located_ws" = "$FM_HW_WORKSPACE_ID" ]; then
    # The move never happened.
    if [ "$FM_HW_PHASE" = parking ]; then
      rm -f -- "$HW_RECORD"
    else
      hw_write_record parked "$FM_HW_WORKSPACE_ID" "$FM_HW_TAB_ID" "$FM_HW_PANE_ID" "$FM_HW_WORKSPACE_ID" || return 1
    fi
    return 0
  fi
  # The move happened. The metadata must still name the pre-move ids or
  # already name the destination; anything else is not this owner's to fix.
  if [ "$HW_WS:$HW_TAB:$HW_PANE" != "$FM_HW_WORKSPACE_ID:$FM_HW_TAB_ID:$FM_HW_PANE_ID" ] \
     && [ "$HW_WS:$HW_TAB:$HW_PANE" != "$located_ws:$located_tab:$located_pane" ]; then
    hw_warn "$HW_ID: its endpoint record matches neither side of its interrupted move; leaving its records for inspection"
    return 1
  fi
  HW_WINDOW="$FM_HW_SESSION:$FM_HW_PANE_ID"
  HW_WS=$FM_HW_WORKSPACE_ID
  HW_TAB=$FM_HW_TAB_ID
  HW_PANE=$FM_HW_PANE_ID
  if [ "$(fm_backend_meta_exact_value "$HW_META" herdr_pane_id)" = "$located_pane" ]; then
    HW_WS=$located_ws
    HW_TAB=$located_tab
    HW_PANE=$located_pane
  fi
  hw_follow "$located_ws" "$located_tab" "$located_pane" || {
    hw_warn "$HW_ID: its pane moved but its endpoint record could not follow; it stays recorded as in flight"
    return 1
  }
  if [ "$FM_HW_PHASE" = parking ]; then
    label=$(fm_backend_herdr_workspace_label_of "$HW_SESSION" "$located_ws") || label=
    want=$(fm_backend_herdr_waiting_workspace_label)
    if [ "$label" = "$want" ]; then
      hw_write_record parked "$located_ws" "$located_tab" "$located_pane" "$located_ws" || return 1
    else
      rm -f -- "$HW_RECORD"
    fi
  else
    hw_rebind_journal "$located_ws" "$located_tab" "$located_pane" \
      || hw_warn "$HW_ID: returned, but its presentation journal could not be rebound"
    rm -f -- "$HW_RECORD"
  fi
  return 0
}

# hw_park: move one visible worker into the waiting space. Needs both locks
# and a fresh hw_load. Prints the outcome line.
hw_park() {
  local waiting_ws label tab_label focus rc=0
  label=$(fm_backend_herdr_waiting_workspace_label)
  FM_HW_REASON=$(hw_reason) || return 1
  tab_label="$(fm_backend_herdr_projection_concise_task_label "$HW_ID") · $FM_HW_REASON"
  fm_backend_herdr_pane_locate "$HW_SESSION" "$HW_PANE" || return 1
  [ "$FM_BACKEND_HERDR_LOCATED_PANE_ID:$FM_BACKEND_HERDR_LOCATED_TAB_ID:$FM_BACKEND_HERDR_LOCATED_WORKSPACE_ID" \
    = "$HW_PANE:$HW_TAB:$HW_WS" ] || return 1
  FM_HW_TERMINAL_ID=$FM_BACKEND_HERDR_LOCATED_TERMINAL_ID
  # The agent is read again under the locks, and the record keeps whether one
  # is left in the pane.
  hw_agent_read
  [ -z "$(hw_agent_blocker)" ] || return 1
  FM_HW_AGENT=live
  [ "$HW_AGENT" != no-agent ] || FM_HW_AGENT=gone
  FM_HW_STATUS_BYTES=$(hw_status_size)
  FM_HW_PARKED_EPOCH=$(date +%s)
  FM_HW_PR_OUTCOME=
  waiting_ws=$(hw_waiting_workspace)
  focus=$(fm_backend_herdr_projection_focus_snapshot "$HW_SESSION") || return 1
  [ "${focus%%$'\t'*}" != "$HW_WS" ] || return 1
  FM_HW_SESSION=$HW_SESSION
  FM_HW_WORKSPACE_ID=$HW_WS
  FM_HW_TAB_ID=$HW_TAB
  FM_HW_PANE_ID=$HW_PANE
  FM_HW_PHASE=parking
  hw_write_record parking "$HW_WS" "$HW_TAB" "$HW_PANE" "$waiting_ws" || return 1
  if [ -n "$waiting_ws" ]; then
    fm_backend_herdr_pane_move "$HW_SESSION" "$HW_PANE" new-tab "$waiting_ws" "$tab_label" || rc=$?
  else
    fm_backend_herdr_pane_move "$HW_SESSION" "$HW_PANE" new-workspace "$label" "$tab_label" || rc=$?
  fi
  fm_backend_herdr_projection_focus_restore "$HW_SESSION" "$focus" "waiting-space park" || true
  if [ "$rc" -ne 0 ]; then
    hw_settle || true
    if hw_record_present && fm_herdr_waiting_record_parse "$HW_RECORD" "$HW_ID" && [ "$FM_HW_PHASE" = parked ]; then
      printf 'parked %s (%s)\n' "$HW_ID" "$FM_HW_REASON"
      return 0
    fi
    hw_warn "$HW_ID: the move into the waiting space was $(hw_move_failure); it stays in its own workspace"
    return 1
  fi
  hw_follow "$FM_BACKEND_HERDR_MOVED_WORKSPACE_ID" "$FM_BACKEND_HERDR_MOVED_TAB_ID" "$FM_BACKEND_HERDR_MOVED_PANE_ID" || {
    hw_warn "$HW_ID: moved into the waiting space, but its endpoint record could not follow yet; the next pass settles it"
    return 1
  }
  hw_write_record parked "$HW_WS" "$HW_TAB" "$HW_PANE" "$HW_WS" || {
    hw_warn "$HW_ID: parked, but its waiting record could not be finalized; the next pass settles it"
    return 1
  }
  printf 'parked %s (%s)\n' "$HW_ID" "$FM_HW_REASON"
}

# hw_return <why>: bring one parked worker back to a workspace of its own.
# Needs both locks, a fresh hw_load, and a parsed parked record that binds the
# endpoint. Returns 3 when the captain's active tab is the worker's.
hw_return() {  # <why>
  local why=$1 focus label tab_label parent_label parent_ws journal_ok=0 rc=0 new_ws
  focus=$(fm_backend_herdr_projection_focus_snapshot "$HW_SESSION") || {
    hw_warn "$HW_ID: could not read the captain's focus; it stays in the waiting space for now"
    return 1
  }
  [ "${focus#*$'\t'}" != "$HW_TAB" ] || return 3
  if fm_backend_herdr_projection_journal_snapshot "$HW_JOURNAL" "$HW_ID"; then
    journal_ok=1
    label=$(fm_backend_herdr_projection_workspace_label "$HW_ID" "$FM_BACKEND_HERDR_JOURNAL_PROJECTION_ID")
    tab_label="fm-$HW_ID"
    if [ "$FM_BACKEND_HERDR_JOURNAL_VERSION" = 2 ]; then
      parent_label=$FM_BACKEND_HERDR_JOURNAL_PARENT_LABEL
      parent_ws=$FM_BACKEND_HERDR_JOURNAL_PARENT_WORKSPACE_ID
    else
      # An old version 1 journal records no parent, so the worker is ordered
      # the way a fresh spawn from this process would be, and stays where
      # Herdr appends it when that parent cannot be resolved exactly.
      parent_label=$(fm_backend_herdr_workspace_label)
      parent_ws=$(fm_backend_herdr_projection_parent_workspace "$HW_SESSION" "$parent_label" 2>/dev/null) || parent_ws=
      [ -n "$parent_ws" ] \
        || hw_warn "$HW_ID: its home workspace could not be resolved exactly; it comes back at the end of the sidebar"
    fi
  else
    label="fm-$HW_ID"
    tab_label="fm-$HW_ID"
    hw_warn "$HW_ID: its presentation journal is unreadable; it comes back under its plain task label"
  fi
  hw_write_record returning "$HW_WS" "$HW_TAB" "$HW_PANE" "$HW_WS" || return 1
  FM_HW_PHASE=returning
  fm_backend_herdr_pane_move "$HW_SESSION" "$HW_PANE" new-workspace "$label" "$tab_label" || rc=$?
  fm_backend_herdr_projection_focus_restore "$HW_SESSION" "$focus" "waiting-space return" || true
  if [ "$rc" -ne 0 ]; then
    hw_settle || true
    if ! hw_record_present; then
      printf 'returned %s (%s)\n' "$HW_ID" "$why"
      return 0
    fi
    hw_warn "$HW_ID: the move back out of the waiting space was $(hw_move_failure); it stays parked"
    return 1
  fi
  new_ws=$FM_BACKEND_HERDR_MOVED_WORKSPACE_ID
  if [ "$journal_ok" = 1 ] && [ -n "$parent_ws" ]; then
    fm_backend_herdr_projection_order_best_effort "$HW_SESSION" "$new_ws" "$parent_label" "$parent_ws"
  fi
  hw_follow "$new_ws" "$FM_BACKEND_HERDR_MOVED_TAB_ID" "$FM_BACKEND_HERDR_MOVED_PANE_ID" || {
    hw_warn "$HW_ID: moved out of the waiting space, but its endpoint record could not follow yet; the next pass settles it"
    return 1
  }
  if [ "$journal_ok" = 1 ]; then
    hw_rebind_journal "$HW_WS" "$HW_TAB" "$HW_PANE" \
      || hw_warn "$HW_ID: returned, but its presentation journal could not be rebound"
  fi
  rm -f -- "$HW_RECORD"
  printf 'returned %s (%s)\n' "$HW_ID" "$why"
}

# hw_lock_task <meta-attempts>: take the task's metadata lock, then the named
# session's presentation lock, and reload the task under them.
hw_lock_task() {  # <meta-attempts>
  local path verified
  HW_META_LOCK=$(fm_meta_lock_path "$HW_META") || return 1
  hw_try_lock "$HW_META_LOCK" "$1" || return 1
  HW_META_LOCK_HELD=1
  hw_load "$HW_ID" || { hw_release_task_locks; return 1; }
  path=$(fm_backend_herdr_presentation_session_lock_path "$HW_SESSION") || { hw_release_task_locks; return 1; }
  hw_try_lock "$path" 50 || { hw_release_task_locks; return 1; }
  HW_SESSION_LOCK=$path
  HW_SESSION_LOCK_HELD=1
  verified=$(fm_backend_herdr_presentation_session_lock_path "$HW_SESSION") || verified=
  [ "$verified" = "$path" ] || { hw_release_task_locks; return 1; }
}

hw_parse_record() {
  fm_herdr_waiting_record_parse "$HW_RECORD" "$HW_ID"
}

# hw_reconcile_one <task-id>: converge one task's placement.
hw_reconcile_one() {  # <task-id>
  hw_load "$1" || return 0
  if hw_record_present; then
    hw_parse_record || { hw_warn "$1: its waiting record is malformed; leaving it for inspection"; return 0; }
    [ "$FM_HW_HOME" = "$HOME_REAL" ] || return 0
    if [ "$FM_HW_PHASE" = parked ]; then
      hw_record_binds_endpoint || {
        hw_warn "$1: its waiting record and its endpoint disagree; leaving both for inspection"
        return 0
      }
      hw_return_why
      if [ -z "$HW_WHY" ]; then
        [ "$FM_HW_AGENT:$HW_AGENT" != live:no-agent ] || hw_note_agent_gone
        return 0
      fi
    fi
    hw_lock_task 1 || return 0
    if hw_record_present && hw_parse_record; then
      if [ "$FM_HW_PHASE" != parked ]; then
        hw_settle || true
      elif hw_record_binds_endpoint; then
        hw_return_why
        if [ -n "$HW_WHY" ]; then
          hw_return "$HW_WHY" || true
        fi
      fi
    fi
    hw_release_task_locks
    return 0
  fi
  [ -z "$(hw_park_blocker full)" ] || return 0
  hw_lock_task 1 || return 0
  if ! hw_record_present && [ -z "$(hw_park_blocker cheap)" ]; then
    hw_park || true
  fi
  hw_release_task_locks
}

cmd_reconcile() {
  local ids cursor id ordered deadline started=0 visited=
  [ "$#" -eq 0 ] || die "reconcile takes no arguments"
  ids=$(hw_task_ids)
  [ -n "$ids" ] || exit 0
  if [ "$SCAN_SECS" -gt 0 ] && [ -e "$SCAN_MARKER" ] && [ "$(fm_path_age "$SCAN_MARKER")" -lt "$SCAN_SECS" ]; then
    exit 0
  fi
  fm_lock_try_acquire "$SCAN_LOCK" || exit 0
  HW_SCAN_LOCK_HELD=1
  hw_home_real || exit 0
  HW_SWITCH=$(fm_backend_herdr_waiting_preference "$CONFIG")
  cursor=$(cat "$SCAN_MARKER" 2>/dev/null || true)
  ordered=$( { printf '%s\n' "$ids" | awk -v c="$cursor" '$0 > c'; printf '%s\n' "$ids" | awk -v c="$cursor" '$0 <= c'; } )
  deadline=$(( $(date +%s) + BUDGET_SECS ))
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if [ "$started" = 1 ] && [ "$(date +%s)" -ge "$deadline" ]; then
      break
    fi
    started=1
    hw_reconcile_one "$id" || true
    visited=$id
  done <<FMEOF
$ordered
FMEOF
  [ -n "$visited" ] || visited=$cursor
  printf '%s\n' "$visited" > "$SCAN_MARKER.tmp.$$" && mv -f "$SCAN_MARKER.tmp.$$" "$SCAN_MARKER"
}

cmd_return() {
  local id=${1:-} rc=0 why
  [ "$#" -eq 1 ] && [ -n "$id" ] || die "usage: fm-herdr-waiting.sh return <task-id>"
  fm_pr_task_id_valid "$id" || die "'$id' is not a valid task id"
  hw_load "$id" || exit 0
  hw_home_real || exit 0
  HW_META_LOCK=$(fm_meta_lock_path "$HW_META") || exit 0
  if ! hw_try_lock "$HW_META_LOCK" 50; then
    hw_warn "$id: its record is busy; acting on it where it is"
    exit 1
  fi
  HW_META_LOCK_HELD=1
  touch "$HW_HOLD" 2>/dev/null || hw_warn "$id: could not record that firstmate acted on it"
  if ! hw_record_present; then
    exit 0
  fi
  hw_release_task_locks
  if ! hw_lock_task 50; then
    hw_warn "$id: could not lock its Herdr session; it stays in the waiting space and is acted on there"
    exit 1
  fi
  hw_record_present || exit 0
  hw_parse_record || { hw_warn "$id: its waiting record is malformed; acting on it where it is"; exit 1; }
  if [ "$FM_HW_PHASE" != parked ]; then
    hw_settle || exit 1
    hw_record_present || exit 0
    hw_parse_record || exit 1
  fi
  if ! hw_record_binds_endpoint; then
    hw_warn "$id: its waiting record and its endpoint disagree; acting on it where it is"
    exit 1
  fi
  why='firstmate acted on it'
  hw_return "$why" >/dev/null || rc=$?
  case "$rc" in
    0) exit 0 ;;
    3)
      printf 'note: %s stays in the waiting space while the captain is looking at it; it comes back once they look away\n' "$id" >&2
      exit 0
      ;;
    *) exit 1 ;;
  esac
}

cmd_pr_outcome() {
  local id=${1:-} outcome=${2:-}
  [ "$#" -eq 2 ] || die "usage: fm-herdr-waiting.sh pr-outcome <task-id> merged|closed-unmerged"
  fm_pr_task_id_valid "$id" || die "'$id' is not a valid task id"
  case "$outcome" in merged|closed-unmerged) ;; *) die "unknown PR outcome '$outcome'" ;; esac
  [ "$outcome" = merged ] || exit 0
  hw_load "$id" || exit 0
  hw_home_real || exit 0
  hw_record_present || exit 0
  HW_META_LOCK=$(fm_meta_lock_path "$HW_META") || exit 1
  hw_try_lock "$HW_META_LOCK" 50 || exit 1
  HW_META_LOCK_HELD=1
  hw_parse_record || exit 1
  [ "$FM_HW_PHASE" = parked ] || exit 0
  [ "$FM_HW_PR_OUTCOME" != merged ] || exit 0
  FM_HW_PR_OUTCOME=merged
  hw_write_record parked "$FM_HW_WORKSPACE_ID" "$FM_HW_TAB_ID" "$FM_HW_PANE_ID" "$FM_HW_WAITING_WORKSPACE_ID"
}

cmd_settle() {
  local id=${1:-}
  [ "$#" -eq 1 ] && [ -n "$id" ] || die "usage: fm-herdr-waiting.sh settle <task-id>"
  fm_pr_task_id_valid "$id" || die "'$id' is not a valid task id"
  hw_load "$id" || exit 0
  hw_home_real || exit 0
  hw_record_present || exit 0
  if ! hw_lock_task 50; then
    hw_warn "$id: could not lock it to settle its interrupted move"
    exit 1
  fi
  hw_record_present || exit 0
  hw_parse_record || { hw_warn "$id: its waiting record is malformed"; exit 1; }
  [ "$FM_HW_PHASE" != parked ] || exit 0
  hw_settle
}

cmd_status() {
  local id blocker agent
  [ "$#" -eq 0 ] || die "status takes no arguments"
  hw_home_real || exit 0
  HW_SWITCH=$(fm_backend_herdr_waiting_preference "$CONFIG")
  printf 'switch: %s\n' "$HW_SWITCH"
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    hw_load "$id" || continue
    if hw_record_present; then
      if ! hw_parse_record; then
        printf '%s: waiting record malformed\n' "$id"
      elif [ "$FM_HW_PHASE" = parked ]; then
        agent=
        [ "$FM_HW_AGENT" != gone ] || agent=' - its agent has exited'
        printf '%s: parked in %s since %s (%s)%s\n' "$id" "$FM_HW_WORKSPACE_ID" "$FM_HW_PARKED_EPOCH" "$FM_HW_REASON" "$agent"
      else
        printf '%s: move in flight (%s)\n' "$id" "$FM_HW_PHASE"
      fi
      continue
    fi
    blocker=$(hw_park_blocker full)
    printf '%s: visible - %s\n' "$id" "${blocker:-ready to park on the next pass}"
  done <<FMEOF
$(hw_task_ids)
FMEOF
}

case "${1:-}" in
  reconcile) shift; cmd_reconcile "$@" ;;
  return) shift; cmd_return "$@" ;;
  pr-outcome) shift; cmd_pr_outcome "$@" ;;
  settle) shift; cmd_settle "$@" ;;
  status) shift; cmd_status "$@" ;;
  -h|--help|help) usage ;;
  *) usage >&2; exit 2 ;;
esac
