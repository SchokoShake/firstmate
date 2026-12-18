#!/usr/bin/env bash
# fm-wake-handle.sh - drain, show, and settle durable wakes in one call.
#
# Usage: fm-wake-handle.sh
#
# The supervising session's one command per wake. It runs bin/fm-wake-drain.sh
# and passes its presentation through unchanged - the deduped records, status
# annotations, UNREAD STATUS, OPEN DECISIONS, and the liveness guard - then adds
# what the handling turn needs to decide without further reads:
#
#   CONTEXT <task>: one block per task a drained record names, giving its kind,
#     delivery mode, and window, its current state from bin/fm-crew-state.sh,
#     its last three worker status lines, its recorded PR, the PR activity its
#     last declared-pause recheck carried, its consecutive wedge escalations,
#     and, for a signal or stale record, the last FM_WAKE_HANDLE_PANE_LINES
#     (default 12) non-blank lines of its pane through bin/fm-peek.sh, bounded by
#     FM_WAKE_HANDLE_PANE_TIMEOUT seconds (default 10). The pane tail is shown
#     as captured and never interpreted.
#
#   SETTLED: printed instead of WAKE_ACK_REQUIRED when the whole presentation is
#     routine, after this script ran that exact generation-bound acknowledgement
#     itself; each settled item is also logged to state/.watch-triage.log.
#
# A presentation is routine only when it has no UNREAD STATUS and no OPEN
# DECISIONS section and either of these holds:
#   - every drained record is an inactive-outcome record whose exact terminal
#     status line an earlier task-specific wake already carried, which the shared
#     classifier proves (bin/fm-classify-lib.sh inactive_outcome_repeats_surfaced);
#   - the drain printed nothing at all, so the acknowledgement only closes a
#     monitoring-recovery episode that has nothing to present.
# Any other record, including one of a kind this script does not know, and
# anything unreadable need the turn: the drain's WAKE_ACK_REQUIRED line is
# printed unchanged, and the turn acknowledges after handling exactly as with
# bin/fm-wake-drain.sh. While away mode is active this
# script never settles anything, because the away-mode daemon owns triage.
#
# Exit status is the drain's own. A failed self-acknowledgement prints the
# drain's WAKE_ACK_REQUIRED line after all, so nothing is acknowledged unhandled
# and nothing is lost.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-push-transition-lib.sh
. "$SCRIPT_DIR/fm-push-transition-lib.sh"

case "${1:-}" in
  '') ;;
  -h|--help) sed -n '2,/^set -u$/p' "$0" | sed -e '$d' -e 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: fm-wake-handle.sh" >&2; exit 2 ;;
esac

TAB=$(printf '\t')
LINE_CAP=300
PANE_LINES=${FM_WAKE_HANDLE_PANE_LINES:-12}
PANE_TIMEOUT=${FM_WAKE_HANDLE_PANE_TIMEOUT:-10}
case "$PANE_LINES" in ''|*[!0-9]*) PANE_LINES=12 ;; esac
case "$PANE_TIMEOUT" in ''|*[!0-9]*|0) PANE_TIMEOUT=10 ;; esac

handle_tmp=$(mktemp "${TMPDIR:-/tmp}/fm-wake-handle.XXXXXX") || exit 1
trap 'rm -f "$handle_tmp"' EXIT

drain_rc=0
drain_out=$("$SCRIPT_DIR/fm-wake-drain.sh" 2> "$handle_tmp") || drain_rc=$?
drain_err=$(cat "$handle_tmp" 2>/dev/null || true)
[ -z "$drain_out" ] || printf '%s\n' "$drain_out"

cap() {  # <text>
  printf '%s' "$1" | tr '\t\r\n' '   ' | cut -c1-"$LINE_CAP"
}

meta_field() {  # <task> <field>
  grep "^$2=" "$STATE/$1.meta" 2>/dev/null | tail -1 | cut -d= -f2-
}

window_key() {  # <window>
  printf '%s' "$1" | tr ':/.' '___'
}

# The terminal-outcome record behind an inactive-outcome:<fingerprint> key,
# pending or already presented.
outcome_record() {  # <fingerprint>
  local fp=$1 phase
  case "$fp" in ''|*[!A-Fa-f0-9]*) return 1 ;; esac
  for phase in pending presented; do
    if [ -f "$STATE/terminal-outcomes/$fp.$phase" ] && [ ! -L "$STATE/terminal-outcomes/$fp.$phase" ]; then
      printf '%s' "$STATE/terminal-outcomes/$fp.$phase"
      return 0
    fi
  done
  return 1
}

outcome_value() {  # <record> <key>
  grep "^$2=" "$1" 2>/dev/null | tail -1 | cut -d= -f2-
}

# The task a drained record names, or nothing.
row_task() {  # <kind> <key>
  local kind=$1 key=$2 record
  case "$kind" in
    signal)
      case "$key" in
        *.status) printf '%s' "${key%.status}" ;;
        *.turn-ended) printf '%s' "${key%.turn-ended}" ;;
      esac
      ;;
    stale) window_to_task "$key" "$STATE" ;;
    check)
      case "$key" in
        inactive-outcome:*)
          record=$(outcome_record "${key#inactive-outcome:}") || return 0
          outcome_value "$record" task_id
          ;;
        *.check.sh) basename "$key" .check.sh ;;
      esac
      ;;
  esac
}

# Why a drained record is routine, or nothing when it needs the turn.
row_routine_reason() {  # <kind> <key>
  local kind=$1 key=$2 record task state via
  [ "$kind" = check ] || return 0
  case "$key" in
    inactive-outcome:*)
      record=$(outcome_record "${key#inactive-outcome:}") || return 0
      task=$(outcome_value "$record" task_id)
      state=$(outcome_value "$record" state)
      valid_task "$task" || return 0
      inactive_outcome_repeats_surfaced "$STATE" "$task" "$state" || return 0
      via=$(surfaced_facts_value "$(surfaced_facts_path "$STATE" "$task")" via)
      printf 'inactive %s outcome of %s repeats the terminal line an earlier %s wake already carried' \
        "$state" "$task" "${via:-task}"
      ;;
  esac
}

valid_task() {
  case "$1" in ''|*[!A-Za-z0-9._-]*) return 1 ;; esac
  return 0
}

print_context() {  # <task> <show-pane:0|1>
  local task=$1 show_pane=$2 kind mode win verdict pr key line presented escalations pane
  valid_task "$task" || return 0
  [ -f "$STATE/$task.meta" ] || [ -f "$STATE/$task.status" ] || return 0
  kind=$(meta_field "$task" kind)
  mode=$(meta_field "$task" mode)
  win=$(meta_field "$task" window)
  printf 'CONTEXT %s: %s\n' "$task" "$(cap "${kind:-task} · ${mode:-mode unrecorded} · window ${win:-unrecorded}")"
  if [ -f "$STATE/$task.meta" ]; then
    verdict=$(crew_state_line "$task")
    printf '  now: %s\n' "$(cap "${verdict:-state unreadable}")"
  fi
  if [ -f "$STATE/$task.status" ]; then
    grep -v -e '^[[:space:]]*$' -e '^note: firstmate:' "$STATE/$task.status" 2>/dev/null | tail -3 \
      | while IFS= read -r line; do printf '  status: %s\n' "$(cap "$line")"; done
  fi
  pr=$(meta_field "$task" pr)
  [ -z "$pr" ] || printf '  pr: %s\n' "$(cap "$pr")"
  [ -n "$win" ] || return 0
  key=$(window_key "$win")
  presented=$(grep '^pr_activity=' "$STATE/.paused-presented-$key" 2>/dev/null | tail -1 | cut -d= -f2-)
  [ -z "$presented" ] || printf '  pr activity at this recheck: %s\n' "$(cap "$presented")"
  escalations=$(cat "$STATE/.wedge-escalations-$key" 2>/dev/null || true)
  case "$escalations" in
    ''|*[!0-9]*|0) ;;
    *) printf '  wedge: %s consecutive escalation(s) with no proven progress\n' "$escalations" ;;
  esac
  [ "$show_pane" -eq 1 ] && [ "$PANE_LINES" -gt 0 ] || return 0
  # Read-only guard: the drain above already ran the liveness guard and its
  # output was re-printed, so this pane read must not claim or clear its
  # watcher-down episode and swallow that banner.
  pane=$(FM_GUARD_READ_ONLY=1 fm_run_timed "$PANE_TIMEOUT" "$SCRIPT_DIR/fm-peek.sh" "$task" 40 2>/dev/null \
    | grep -v '^[[:space:]]*$' | tail -n "$PANE_LINES") || true
  if [ -n "$pane" ]; then
    printf '  pane (last %s non-blank lines, as captured):\n' "$PANE_LINES"
    printf '%s\n' "$pane" | while IFS= read -r line; do printf '  | %s\n' "$(cap "$line")"; done
  else
    printf '  pane: unreadable or empty\n'
  fi
}

rows=$(printf '%s\n' "$drain_out" | grep -E "^[0-9]+${TAB}[0-9]+${TAB}[^${TAB}]+${TAB}" || true)
row_count=0
[ -z "$rows" ] || row_count=$(printf '%s\n' "$rows" | grep -c .)

tasks=''
pane_tasks=''
routine=''
all_routine=1
if [ -e "$STATE/.afk" ] \
  || printf '%s\n' "$drain_out" | grep -q -e '^UNREAD STATUS' -e '^OPEN DECISIONS'; then
  all_routine=0
fi
if [ "$row_count" -gt 0 ]; then
  while IFS="$TAB" read -r _epoch seq kind key _payload; do
    [ -n "$kind" ] || continue
    task=$(row_task "$kind" "$key")
    if [ -n "$task" ]; then
      case " $tasks " in *" $task "*) ;; *) tasks="$tasks $task" ;; esac
      case "$kind" in
        signal|stale) case " $pane_tasks " in *" $task "*) ;; *) pane_tasks="$pane_tasks $task" ;; esac ;;
      esac
    fi
    reason=
    [ "$all_routine" -eq 0 ] || reason=$(row_routine_reason "$kind" "$key")
    if [ -n "$reason" ]; then
      routine="${routine}${seq}${TAB}${kind} ${key}${TAB}${reason}
"
    else
      all_routine=0
    fi
  done <<EOF
$rows
EOF
elif [ -z "$drain_out" ]; then
  routine="-${TAB}monitoring recovery${TAB}no record, unread status line, or open decision to present
"
else
  all_routine=0
fi

for task in $tasks; do
  case " $pane_tasks " in
    *" $task "*) print_context "$task" 1 ;;
    *) print_context "$task" 0 ;;
  esac
done

ack_line=$(printf '%s\n' "$drain_err" | grep '^WAKE_ACK_REQUIRED:' | tail -1)
ack_seq=$(printf '%s\n' "$ack_line" | sed -n 's/.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p')
ack_gen=$(printf '%s\n' "$ack_line" | sed -n 's/.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p')

settled=0
if [ "$drain_rc" -eq 0 ] && [ "$all_routine" -eq 1 ] && [ -n "$ack_seq" ] && [ -n "$ack_gen" ]; then
  if ack_out=$("$SCRIPT_DIR/fm-wake-drain.sh" --ack-through "$ack_seq" --recovery-generation "$ack_gen" 2>&1); then
    settled=1
    printf 'SETTLED: nothing here needs a decision, so fm-wake-handle.sh ran the acknowledgement through %s itself:\n' "$ack_seq"
    while IFS="$TAB" read -r seq what reason; do
      [ -n "$seq" ] || continue
      printf '  %s %s - %s\n' "$seq" "$what" "$reason"
      triage_log "settled $what at handling: $reason"
    done <<EOF
$routine
EOF
    [ -z "$ack_out" ] || printf '%s\n' "$ack_out"
  else
    printf 'fm-wake-handle.sh: its own acknowledgement did not complete, so this wake needs the turn:\n%s\n' "$ack_out" >&2
  fi
fi

if [ "$settled" -eq 1 ]; then
  printf '%s\n' "$drain_err" | grep -v -e '^WAKE_ACK_REQUIRED:' -e '^WARNING: queued wakes pending' >&2 || true
else
  [ -z "$drain_err" ] || printf '%s\n' "$drain_err" >&2
fi
exit "$drain_rc"
