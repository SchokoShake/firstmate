# shellcheck shell=bash
# fm-herdr-waiting-lib.sh - the durable records of the Herdr waiting space.
# bin/fm-herdr-waiting.sh owns when a worker parks and comes back; this library
# owns the two per-task records that placement leaves behind, so the placement
# owner and bin/fm-teardown.sh read and retire them the same way.
#
# state/<id>.herdr-waiting - present exactly while the worker is parked or one
# of its moves is in flight. Fifteen key=value lines in this order:
#   version=2
#   task_id=<id>
#   home=<physical path of the firstmate home that parked it>
#   session=<named Herdr session>
#   phase=parking|parked|returning
#   workspace_id=<id>     where the pane is (parked) or was before the move in
#   tab_id=<id>           flight (parking, returning); these three always equal
#   pane_id=<id>          the task metadata's endpoint when the record is written
#   terminal_id=<id>      Herdr's terminal id, which a move keeps, or empty
#   waiting_workspace_id= the waiting workspace (empty while the first parking
#                         move is creating it)
#   reason=<tab label suffix, for example "PR 1107 merge">
#   status_bytes=<size of state/<id>.status when the worker parked>
#   parked_epoch=<seconds since the epoch when the worker parked>
#   pr_outcome=           empty, or merged once the watcher saw the PR merge
#   agent=live|gone       whether Herdr read an agent in the pane when the
#                         worker parked or, for gone, at any pass since; an
#                         agent in a pane recorded gone has started again
# A version 1 record, written before agent= existed, holds the first fourteen
# lines and reads as agent=live, the only state that version parked.
# A record whose phase is parking or returning marks a move whose bookkeeping
# may not have finished; the placement owner settles it from where Herdr says
# the pane is before it does anything else for that task.
#
# state/<id>.herdr-waiting-hold - an empty file whose mtime is the last time
# firstmate acted on the worker (bin/fm-send.sh, bin/fm-control.sh). It keeps a
# visible worker out of the waiting space for the quiet window and asks a
# parked one to come back. fm_herdr_waiting_note_action below writes it.

FM_HERDR_WAITING_RECORD_SUFFIX=".herdr-waiting"
FM_HERDR_WAITING_HOLD_SUFFIX=".herdr-waiting-hold"
FM_HERDR_WAITING_RECORD_KEYS='version task_id home session phase workspace_id tab_id pane_id terminal_id waiting_workspace_id reason status_bytes parked_epoch pr_outcome agent'

fm_herdr_waiting_record_path() {  # <state> <task-id>
  printf '%s/%s%s' "$1" "$2" "$FM_HERDR_WAITING_RECORD_SUFFIX"
}

fm_herdr_waiting_hold_path() {  # <state> <task-id>
  printf '%s/%s%s' "$1" "$2" "$FM_HERDR_WAITING_HOLD_SUFFIX"
}

# fm_herdr_waiting_record_parse <record> <task-id>: validate one record without
# sourcing it. Sets FM_HW_HOME, FM_HW_SESSION, FM_HW_PHASE, FM_HW_WORKSPACE_ID,
# FM_HW_TAB_ID, FM_HW_PANE_ID, FM_HW_TERMINAL_ID, FM_HW_WAITING_WORKSPACE_ID,
# FM_HW_REASON, FM_HW_STATUS_BYTES, FM_HW_PARKED_EPOCH, FM_HW_PR_OUTCOME, and
# FM_HW_AGENT.
fm_herdr_waiting_record_parse() {  # <record> <task-id>
  local record=$1 id=$2 key line want value count=0 version=
  FM_HW_HOME=""
  FM_HW_SESSION=""
  FM_HW_PHASE=""
  FM_HW_WORKSPACE_ID=""
  FM_HW_TAB_ID=""
  FM_HW_PANE_ID=""
  FM_HW_TERMINAL_ID=""
  FM_HW_WAITING_WORKSPACE_ID=""
  FM_HW_REASON=""
  FM_HW_STATUS_BYTES=""
  FM_HW_PARKED_EPOCH=""
  FM_HW_PR_OUTCOME=""
  FM_HW_AGENT=""
  [ -f "$record" ] && [ ! -L "$record" ] || return 1
  # shellcheck disable=SC2086 # The key list splits into one positional per key.
  set -- $FM_HERDR_WAITING_RECORD_KEYS
  while IFS= read -r line || [ -n "$line" ]; do
    [ $# -gt 0 ] || return 1
    want=$1
    shift
    key=${line%%=*}
    [ "$key" = "$want" ] && [ "$key" != "$line" ] || return 1
    value=${line#*=}
    case "$value" in *$'\r'*|*$'\t'*) return 1 ;; esac
    count=$((count + 1))
    case "$key" in
      version)
        case "$value" in 1|2) version=$value ;; *) return 1 ;; esac
        ;;
      task_id) [ "$value" = "$id" ] || return 1 ;;
      home) FM_HW_HOME=$value ;;
      session) FM_HW_SESSION=$value ;;
      phase) FM_HW_PHASE=$value ;;
      workspace_id) FM_HW_WORKSPACE_ID=$value ;;
      tab_id) FM_HW_TAB_ID=$value ;;
      pane_id) FM_HW_PANE_ID=$value ;;
      terminal_id) FM_HW_TERMINAL_ID=$value ;;
      waiting_workspace_id) FM_HW_WAITING_WORKSPACE_ID=$value ;;
      reason)
        # shellcheck disable=SC2034 # Output global is consumed by sourcing callers.
        FM_HW_REASON=$value
        ;;
      status_bytes) FM_HW_STATUS_BYTES=$value ;;
      parked_epoch) FM_HW_PARKED_EPOCH=$value ;;
      pr_outcome) FM_HW_PR_OUTCOME=$value ;;
      agent) FM_HW_AGENT=$value ;;
    esac
  done < "$record"
  case "$version:$count" in
    1:14) FM_HW_AGENT=live ;;
    2:15) ;;
    *) return 1 ;;
  esac
  case "$FM_HW_AGENT" in live|gone) ;; *) return 1 ;; esac
  case "$FM_HW_HOME" in /*) ;; *) return 1 ;; esac
  case "$FM_HW_PHASE" in parking|parked|returning) ;; *) return 1 ;; esac
  case "$FM_HW_STATUS_BYTES:$FM_HW_PARKED_EPOCH" in *[!0-9:]*|:*|*:) return 1 ;; esac
  case "$FM_HW_PR_OUTCOME" in ''|merged) ;; *) return 1 ;; esac
  for value in "$FM_HW_SESSION" "$FM_HW_WORKSPACE_ID" "$FM_HW_TAB_ID" "$FM_HW_PANE_ID"; do
    case "$value" in ''|*[[:space:]]*) return 1 ;; esac
  done
  case "$FM_HW_TERMINAL_ID$FM_HW_WAITING_WORKSPACE_ID" in *[[:space:]]*) return 1 ;; esac
  [ "$FM_HW_PHASE" != parked ] || [ "$FM_HW_WAITING_WORKSPACE_ID" = "$FM_HW_WORKSPACE_ID" ]
}

# fm_herdr_waiting_record_write <record> <task-id> <home> <session> <phase>
#   <workspace> <tab> <pane> <terminal> <waiting-workspace> <reason>
#   <status-bytes> <parked-epoch> <pr-outcome> <agent>
# Atomically publish one version 2 record. The caller holds the task's
# metadata lock.
fm_herdr_waiting_record_write() {
  local record=$1 id=$2 dir tmp
  dir=${record%/*}
  [ "$dir" != "$record" ] || dir=.
  tmp=$(mktemp "$dir/.${id}.herdr-waiting.XXXXXX") || return 1
  if ! {
    printf 'version=2\n'
    printf 'task_id=%s\n' "$id"
    printf 'home=%s\n' "$3"
    printf 'session=%s\n' "$4"
    printf 'phase=%s\n' "$5"
    printf 'workspace_id=%s\n' "$6"
    printf 'tab_id=%s\n' "$7"
    printf 'pane_id=%s\n' "$8"
    printf 'terminal_id=%s\n' "$9"
    printf 'waiting_workspace_id=%s\n' "${10}"
    printf 'reason=%s\n' "${11}"
    printf 'status_bytes=%s\n' "${12}"
    printf 'parked_epoch=%s\n' "${13}"
    printf 'pr_outcome=%s\n' "${14}"
    printf 'agent=%s\n' "${15:-}"
  } > "$tmp" || ! fm_herdr_waiting_record_parse "$tmp" "$id" || ! mv -f "$tmp" "$record"; then
    rm -f "$tmp"
    return 1
  fi
}

# fm_herdr_waiting_parked_binding <state> <task-id> <session> <workspace> <tab> <pane>:
# 0 when the task is parked and its record binds exactly that endpoint. This is
# how bin/fm-teardown.sh recognizes a worker it must close inside the waiting
# workspace.
fm_herdr_waiting_parked_binding() {  # <state> <task-id> <session> <workspace> <tab> <pane>
  fm_herdr_waiting_record_parse "$(fm_herdr_waiting_record_path "$1" "$2")" "$2" || return 1
  [ "$FM_HW_PHASE" = parked ] \
    && [ "$FM_HW_SESSION" = "$3" ] \
    && [ "$FM_HW_WORKSPACE_ID" = "$4" ] \
    && [ "$FM_HW_TAB_ID" = "$5" ] \
    && [ "$FM_HW_PANE_ID" = "$6" ]
}

# fm_herdr_waiting_in_scope <meta>: the waiting space only ever places this
# home's own crewmates and scouts: a regular metadata file with no remote route
# and a kind other than secondmate. Needs bin/fm-backend.sh's fm_meta_get.
fm_herdr_waiting_in_scope() {  # <meta>
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  [ -z "$(fm_meta_get "$1" remote_host)" ] || return 1
  [ "$(fm_meta_get "$1" kind)" != secondmate ]
}

# fm_herdr_waiting_note_action <state> <task-id>: bin/fm-send.sh and
# bin/fm-control.sh call this before they act on a Herdr task. For a task out
# of the waiting space's scope it does nothing and fails. Otherwise it records
# the action in the task's hold and succeeds when the task has a waiting record,
# which the caller then hands to `bin/fm-herdr-waiting.sh return` so a parked
# worker is back before its endpoint is read. A park that already passed its
# activity check holds the task's metadata lock until its move is recorded, so
# the record is looked for again once that lock is free: an action and a park
# that race never miss each other. With nothing parked this starts no process
# and takes one uncontended lock, which keeps steers and lifecycle actions as
# fast as before. A lock held past five seconds gives up with a warning, and
# the caller acts on the endpoint the metadata records. Needs
# bin/fm-wake-lib.sh's lock helpers.
fm_herdr_waiting_note_action() {  # <state> <task-id>
  local state=$1 id=$2 record lock attempt=1
  fm_herdr_waiting_in_scope "$state/$id.meta" || return 1
  record=$(fm_herdr_waiting_record_path "$state" "$id")
  touch -- "$(fm_herdr_waiting_hold_path "$state" "$id")" 2>/dev/null || true
  [ ! -e "$record" ] || return 0
  lock=$(fm_meta_lock_path "$state/$id.meta") || return 1
  while ! fm_lock_try_acquire "$lock"; do
    if [ "$attempt" -ge 50 ]; then
      echo "warning: herdr waiting space: $id: its record is busy; acting on it where it is" >&2
      return 1
    fi
    attempt=$((attempt + 1))
    sleep 0.1
  done
  fm_lock_release "$lock" || true
  [ -e "$record" ]
}

# fm_herdr_waiting_record_files <state> <task-id>: both per-task paths, for a
# caller that retires a task's records.
fm_herdr_waiting_record_files() {  # <state> <task-id>
  fm_herdr_waiting_record_path "$1" "$2"
  printf '\n'
  fm_herdr_waiting_hold_path "$1" "$2"
  printf '\n'
}
