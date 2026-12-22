#!/usr/bin/env bash
# fm-crew-state.sh - deterministic read of a crew's CURRENT state.
#
# Why this exists: state/<id>.status is an append-only, best-effort EVENT LOG.
# Crews append only wake-worthy transitions (done/needs-decision/blocked/paused/failed)
# and nothing when they silently resume, so `tail -1` of that log reports the
# last EVENT, not the current STATE. After firstmate resolves a needs-decision
# or blocked and the crew resumes (responds to the gate, the pipeline fixes, it
# re-validates), the log's last line stays stale. This helper never infers the
# current state from a tail of the log: it reads the authoritative source (a
# no-mistakes run-step attributed to this crew's branch and current code
# identity, else the pane busy-signature) and reconciles the possibly-stale log
# against it.
#
# The determinism lives entirely here - only run-step / pane / log reads plus
# fixed mapping logic, no heuristics and no LLM. Output is one stable, parseable,
# token-tight line firstmate can read every heartbeat:
#
#   state: <working|parked|done|blocked|paused|failed|exited|unknown> · source: <run-step|pane|status-log|none> · <detail>
#
# Logic, in order:
#   1. Resolve worktree + backend target + kind from state/<id>.meta.
#   2. The branch's newest no-mistakes run, active or terminal, matching this
#      crew's current code identity? `axi status` run in the worktree is
#      branch-scoped: it answers with the checked-out branch's active run, else
#      that branch's most recent run, and with another branch's run only when
#      this branch has none. That one run is the only candidate - an older run on
#      the same branch is never consulted, so a superseded failed or cancelled
#      run can never stand in for the live run of a resumed validation.
#      Branch name alone is not enough: a historical run on a reused branch whose
#      head was rewritten or diverged must not be attributed.
#      A run matches when its head equals the worktree HEAD, or the worktree HEAD
#      is an ancestor of the run head (pipeline fix commits advanced the run on
#      the same line of history), or no-mistakes' push provenance for that run
#      names the worktree HEAD as its submitted head (the pipeline moved the head
#      with commits the worktree does not have, or rebased it). Local work
#      committed after the run's submission, or a rewritten local branch,
#      invalidates attribution.
#      bin/fm-nm-run-lib.sh's fm_nm_status_run_matches_worktree owns that rule.
#      A newest run that does not match leaves this crew with no run. So does a
#      cancelled one, which is no verdict on the code: its worker aborted it, or a
#      new push replaced it. When it matches, every line then says the run was
#      cancelled and not validated, and never reads done.
#      The run-step is AUTHORITATIVE: running/fixing -> working, ci -> working,
#      awaiting_approval/fix_review -> parked (with gate findings), terminal
#      passed/passed-with-override/passed-with-skips/checks-passed -> done
#      (its detail never claims a merge, which only the PR can tell, and with a
#      skipped ci step no green checks either),
#      failed -> failed, ci-monitor-interrupted (daemon restart left the PR open
#      and unmonitored) -> blocked, and so is a run recorded as failed because
#      the daemon stopped during its ci step. EXCEPT: while
#      the active step is ci, `axi status` alone cannot tell "still waiting on
#      checks" from "checks green, waiting on merge" (see nm_ci_checks_state) -
#      a ci-step log-tail check distinguishes passed checks from a terminal
#      no-checks report. Both are done, only a pass is green. A no-checks report,
#      checks not yet registered, or a skipped ci step with an open
#      needs-decision log is parked on that decision instead, and a skipped ci
#      step with a blocked log stays blocked.
#   3. Reconcile the status log: if its last line says needs-decision/blocked but
#      the run-step shows the run moved on, the log is deterministically stale and
#      is flagged superseded. A genuinely parked run plus a needs-decision log
#      agree, and are reported as parked.
#   4. No run for this crew (pre-validation, or kind=scout): fall back to the
#      recorded backend's pane busy state, then the status log's last line only
#      when its verb maps to a recognized run-state. Decision-only events such as
#      `resolved` never become current state or detail. On Herdr, a crew other
#      than a secondmate whose pane has no registered agent reports its status
#      log's state when that is neither working nor absent, and exited
#      otherwise; a Claude crew whose native state is blocked (an open question
#      or prompt) reports blocked.
#   5. Missing meta or torn-down worktree: report unknown · none. If no run is
#      attributed to this crew, a dead endpoint also reports unknown · none rather
#      than trusting a stale status log.
#
# Read-only and side-effect free. Always exits 0 on a successful read regardless
# of state; exit 2 only on a usage error (no id).
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"

# shellcheck source=bin/fm-tmux-lib.sh
. "$SCRIPT_DIR/fm-tmux-lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$SCRIPT_DIR/fm-busy-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"

ID=${1:-}
[ -n "$ID" ] || { echo "usage: fm-crew-state.sh <id>" >&2; exit 2; }

META="$STATE/$ID.meta"
LOG="$STATE/$ID.status"
NM_TIMEOUT=${FM_CREW_STATE_NM_TIMEOUT:-10}
case "$NM_TIMEOUT" in ''|*[!0-9]*) NM_TIMEOUT=10 ;; esac
SEP=' · '
RUN_CANCELLED=0

# Emit the one canonical line and exit 0. Detail is optional.
emit() {  # <state> <source> [detail]
  local state=$1 detail=${3:-} line
  if [ "$RUN_CANCELLED" = 1 ]; then
    [ "$state" != "done" ] || state=unknown
    detail="run cancelled, not validated${detail:+$SEP$detail}"
  fi
  line="state: $state${SEP}source: $2"
  [ -n "$detail" ] && line="$line${SEP}$detail"
  printf '%s\n' "$line"
  exit 0
}

# --- meta resolution --------------------------------------------------------

[ -f "$META" ] || emit unknown none "no metadata for $ID"

meta_value() {  # <key>
  grep "^$1=" "$META" 2>/dev/null | tail -1 | cut -d= -f2- || true
}

WT=$(meta_value worktree)
KIND=$(meta_value kind)
HARNESS=$(meta_value harness)
[ -n "$KIND" ] || KIND=ship

# A torn-down (or never-created) worktree has no current state to read.
if [ -z "$WT" ] || [ ! -d "$WT" ]; then
  emit unknown none "worktree gone (torn down?)"
fi

# --- status log ------------------------------------------------------------

# Map a status-log verb onto a canonical state for the fallback path. `paused` is
# the deliberate-external-wait verb (fm-classify-lib.sh's FM_CLASSIFY_PAUSED_VERB):
# a crew with no active run and an idle pane that declared a known external wait
# reports `paused` distinctly, so a supervisor reading this sees a declared pause
# and its reason rather than a wedge-suspect idle.
map_log_state() {  # <line>
  if status_is_paused "$1"; then
    echo paused
    return
  fi
  case "$(status_line_verb "$1")" in
    working)        echo working ;;
    needs-decision) echo parked ;;
    blocked)        echo blocked ;;
    done)           echo "done" ;;
    failed)         echo failed ;;
    *)              echo unknown ;;
  esac
}

# Last status line (fm-classify-lib.sh's last_status_line), and its leading verb
# (the word before the colon).
LOG_LINE=$(last_status_line "$LOG")
LOG_VERB=$(status_line_verb "$LOG_LINE")

# pane_readable is consulted ONLY in the no-run fallback below. The run-step path
# stays authoritative regardless of pane liveness - judge by the run-step, not the
# shell - so a finished crew whose endpoint has closed still reports its run-step
# state (e.g. done) instead of being masked as unknown. Backend-aware
# (fm_backend_of_meta defaults absent backend= to tmux, the P1 contract): a
# herdr task is read through fm_backend_capture instead of a bare tmux probe.
TASK_BACKEND=$(fm_backend_of_meta "$META")
BACKEND_TARGET=$(fm_backend_target_of_meta "$META")
EXPECTED_LABEL="fm-$ID"
pane_readable() {  # <target>
  case "$TASK_BACKEND" in
    tmux) tmux display-message -p -t "$1" '#{pane_id}' >/dev/null 2>&1 ;;
    *) fm_backend_capture "$TASK_BACKEND" "$1" 1 "$EXPECTED_LABEL" >/dev/null 2>&1 ;;
  esac
}
# crew_busy_verdict: the crew's semantic busy state from the one contract
# owner (bin/fm-busy-lib.sh), as "<busy|idle|unknown> <source>". A converted
# adapter answers from its own lifecycle record; Grok answers from its
# isolated rendered-tail fallback; that owner also decides how far a herdr
# crew's native verdict is trusted.
crew_busy_verdict() {  # <target>
  local tail40=''
  case "$HARNESS" in
    grok*) tail40=$(fm_backend_capture "$TASK_BACKEND" "$1" 40 "$EXPECTED_LABEL" 2>/dev/null) || tail40='' ;;
  esac
  fm_busy_classify "$TASK_BACKEND" "$1" "$HARNESS" "$ID" "$STATE" "$tail40"
}

# --- no-mistakes run lookup (authoritative when a run matches this branch) --
# trim, strip_quotes, the bounded nm_run call, nm_field's TOON parse, and the
# code-identity attribution rule below are thin wrappers over the ONE owner in
# bin/fm-nm-run-lib.sh, shared with fm-teardown.sh's pre-teardown run abort.

trim() { fm_nm_trim "$@"; }
strip_quotes() { fm_nm_strip_quotes "$@"; }
nm_run() {  # <args...>
  fm_nm_run "$WT" "$NM_TIMEOUT" "$@"
}

# Scalar value of a TOON key in the captured run output ($RUN_OUT).
RUN_OUT=""
nm_field() {  # <key>
  fm_nm_field "$RUN_OUT" "$1"
}
# Finding count from a findings[N]{...} table header; empty when none.
nm_findings_count() {
  printf '%s\n' "$RUN_OUT" | grep -oE 'findings\[[0-9]+\]' | head -1 | grep -oE '[0-9]+'
}
nm_gate_step_row() {
  local row step rest status findings
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*[^,]+,[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  step=$(trim "${row%%,*}")
  rest=${row#*,}
  status=$(strip_quotes "$(trim "${rest%%,*}")")
  rest=${rest#*,}
  findings=$(trim "${rest%%,*}")
  printf '%s|%s|%s' "$step" "$status" "$findings"
}
nm_gate_status() {
  local s row
  s=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*(status|state):[[:space:]]*"?(awaiting_approval|fix_review)"?[[:space:]]*$' | head -1)
  if [ -n "$s" ]; then
    s=$(strip_quotes "$(trim "${s#*:}")")
    printf '%s' "$s"
    return
  fi
  row=$(nm_gate_step_row)
  [ -n "$row" ] && { row=${row#*|}; printf '%s' "${row%%|*}"; }
}
nm_has_gate() {
  printf '%s\n' "$RUN_OUT" | grep -Eq '^[[:space:]]*gate:[[:space:]]*'
}
nm_gate_line_name() {
  local gate step
  gate=$(strip_quotes "$(nm_field gate)")
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  step=$(printf '%s\n' "$RUN_OUT" | sed -n '/^[[:space:]]*gate:[[:space:]]*$/,/^[^[:space:]][^:]*:/s/^[[:space:]]*step:[[:space:]]*\(.*\)/\1/p' | head -1)
  step=$(strip_quotes "$step")
  [ -n "$step" ] && printf '%s' "$step"
}
nm_gate_name() {
  local gate row
  gate=$(nm_gate_line_name)
  [ -n "$gate" ] && { printf '%s' "$gate"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] && printf '%s' "${row%%|*}"
}
nm_gate_findings_count() {
  local f row rest
  f=$(nm_findings_count)
  [ -n "$f" ] && { printf '%s' "$f"; return; }
  row=$(nm_gate_step_row)
  [ -n "$row" ] || return 0
  rest=${row#*|}
  rest=${rest#*|}
  rest=${rest%%|*}
  case "$rest" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' "$rest"
}
log_reports_ci_ready() {
  [ "$LOG_VERB" = "done" ] || return 1
  case "$(status_line_note "$LOG_LINE")" in
    *PR*"checks green"*|*"checks green"*PR*|*PR*" passed "*", skipped "*) return 0 ;;
    *) return 1 ;;
  esac
}

nm_ci_step_skipped() {
  printf '%s\n' "$RUN_OUT" | grep -Eq '^[[:space:]]*ci,[[:space:]]*"?skipped"?[[:space:]]*,'
}

# Every step before ci passed, or ci would not have run.
nm_daemon_stopped_in_ci() {
  case "$(strip_quotes "$(nm_field error)")" in "daemon shutting down"*|"daemon crashed"*) ;; *) return 1 ;; esac
  printf '%s\n' "$RUN_OUT" | grep -Eq '^[[:space:]]*ci,[[:space:]]*"?failed"?[[:space:]]*,'
}

nm_ci_step_status() {
  local row rest
  row=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*ci,[[:space:]]*"?(running|fixing)"?[[:space:]]*,' | head -1)
  [ -n "$row" ] || return 0
  row=$(trim "$row")
  rest=${row#*,}
  strip_quotes "$(trim "${rest%%,*}")"
}

nm_effective_ci_step_status() {
  local step_status
  if [ "${RUN_STATUS:-}" = fixing ]; then
    printf 'fixing'
    return 0
  fi
  step_status=$(nm_ci_step_status)
  if [ -n "$step_status" ]; then
    printf '%s' "$step_status"
    return 0
  fi
  if [ "${RUN_STATUS:-}" = ci ]; then
    printf 'running'
  fi
}

# Root cause of the PR #252 incident (2026-07): for a repo where merge is left
# to the captain, no-mistakes' ci step (and therefore top-level status/outcome)
# stays "running" for the ENTIRE CI-monitor phase, including long after GitHub
# reports every check green - it only reaches outcome=passed once the PR is
# actually merged (or failed/cancelled if closed). `axi status`'s steps[] table
# never distinguishes "still waiting on checks" from "checks green, waiting on
# merge": both read as plain `ci,running,...`. The only place that transition is
# recorded is the ci step's own log text, e.g. "all CI checks passed - still
# monitoring until merged or closed" or "no CI checks reported - still
# monitoring until merged or closed" (verified against 360+ real run logs under
# ~/.no-mistakes/logs/*/ci.log on the installed v1.32.2 binary, including the
# actual PR #252 run). Reads the ci step's log tail via `axi logs` and scans it
# for the MOST RECENT recognized marker (the log is append-only/chronological,
# so the last match is current): green with nothing red after it means CI is
# green right now, still only waiting on merge/close.
nm_ci_checks_state() {
  local run_id log_tail marker
  run_id=$(strip_quotes "$(nm_field id)")
  [ -n "$run_id" ] || { printf 'unknown'; return; }
  log_tail=$(nm_run axi logs --step ci --run "$run_id") || true
  [ -n "$log_tail" ] || { printf 'unknown'; return; }
  marker=$(printf '%s\n' "$log_tail" \
    | grep -E 'CI checks passed|no CI checks reported - still monitoring|no CI checks reported yet|checks failed|issues detected|CI checks running|base branch advanced.*re-arming CI monitor timeout' \
    | tail -1)
  case "$marker" in
    *"checks passed"*) printf 'green' ;;
    *"no CI checks reported - still monitoring"*) printf 'absent' ;;
    *"no CI checks reported yet"*) printf 'pending-none' ;;
    *"checks failed"*|*"issues detected"*|*"CI checks running"*|*"base branch advanced"*"re-arming CI monitor timeout"*) printf 'not-ready' ;;
    *) printf 'unknown' ;;
  esac
}
# CREW_BRANCH is empty at detached HEAD (a just-spawned crew, or a scout's
# scratch worktree); with no branch there is no run to attribute to this crew.
CREW_BRANCH=$(git -C "$WT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)

HAVE_RUN=0
# Scouts and secondmates never drive a no-mistakes validation of their own
# worktree, so skip the lookup for them and read state from pane/log directly.
# The one branch-scoped `axi status` answer is the whole lookup (header, step 2):
# another branch's run means this branch has none, and a same-branch run that
# does not match the current code leaves this crew with no run. Nothing looks
# further back through the branch's history, and no plain-text run listing is
# parsed, because the next row back is an older run that a resumed validation
# has already superseded.
if [ "$KIND" = ship ] && [ -n "$CREW_BRANCH" ] && command -v no-mistakes >/dev/null 2>&1; then
  RUN_OUT=$(nm_run axi status)
  run_branch=$(strip_quotes "$(nm_field branch)")
  if [ -n "$run_branch" ] && [ "$run_branch" = "$CREW_BRANCH" ] \
    && fm_nm_status_run_matches_worktree "$WT" "$RUN_OUT"; then
    if [ "$(strip_quotes "$(nm_field status)")" = cancelled ] \
      || [ "$(strip_quotes "$(nm_field outcome)")" = cancelled ]; then
      RUN_CANCELLED=1
    else
      HAVE_RUN=1
    fi
  fi
fi

# --- run-step authoritative path -------------------------------------------

if [ "$HAVE_RUN" = 1 ]; then
  RUN_STATE=working
  RUN_DETAIL=""
  CI_STEP_STATUS=""
  CI_LOG_STATE=""
  RUN_STATUS=""
  status=$(strip_quotes "$(nm_field status)")
  RUN_STATUS=$status
  outcome=$(strip_quotes "$(nm_field outcome)")
  ! nm_daemon_stopped_in_ci || outcome=ci-monitor-interrupted
  awaiting=$(printf '%s\n' "$RUN_OUT" | grep -E '^[[:space:]]*awaiting_agent:' | head -1 || true)
  gate_status=$(nm_gate_status)
  has_gate=0
  nm_has_gate && has_gate=1

  if [ -n "$outcome" ]; then
    case "$outcome" in
      passed|passed-with-override|passed-with-skips)
                     RUN_STATE="done"; RUN_DETAIL="run $outcome: validation finished, PR merge state not checked" ;;
      checks-passed) RUN_STATE="done"; RUN_DETAIL="checks green: PR ready for review" ;;
      failed)        RUN_STATE=failed; RUN_DETAIL="run failed" ;;
      # A daemon restart stopped CI monitoring of a still-open PR: the pipeline
      # no longer rebases or fixes it, so firstmate must check the PR itself.
      ci-monitor-interrupted)
                     RUN_STATE=blocked; RUN_DETAIL="CI monitoring interrupted: PR still open, check its CI and merge state" ;;
      *)             RUN_STATE=unknown; RUN_DETAIL="outcome: $outcome" ;;
    esac
    if [ "$RUN_STATE" = "done" ] && nm_ci_step_skipped; then
      CI_LOG_STATE=skipped
      RUN_DETAIL="run $outcome with the ci step skipped: checks and merge state not monitored"
    fi
  elif [ -n "$awaiting" ] || [ "$status" = awaiting_approval ] || [ "$status" = fix_review ] || [ -n "$gate_status" ] || [ "$has_gate" = 1 ]; then
    if [ "$has_gate" = 1 ]; then
      gate=$(nm_gate_line_name)
    else
      gate=$(nm_gate_name)
    fi
    [ -n "$gate" ] || gate=$status
    [ -n "$gate" ] || gate=gate
    RUN_STATE=parked
    RUN_DETAIL="parked at $gate"
    fcount=$(nm_gate_findings_count)
    [ -n "$fcount" ] && RUN_DETAIL="$RUN_DETAIL: $fcount finding(s)"
    if printf '%s\n' "$RUN_OUT" | grep -q 'ask-user'; then
      RUN_DETAIL="$RUN_DETAIL (ask-user: authority decision)"
    fi
  else
    case "$status" in
      ci)             RUN_STATE=working; RUN_DETAIL="ci running" ;;
      running|fixing) RUN_STATE=working; RUN_DETAIL="validating ($status)" ;;
      completed)      RUN_STATE="done"; RUN_DETAIL="run completed" ;;
      failed)         RUN_STATE=failed;  RUN_DETAIL="run failed" ;;
      "")             RUN_STATE=working; RUN_DETAIL="run active" ;;
      *)              RUN_STATE=working; RUN_DETAIL="run active ($status)" ;;
    esac
    if [ "$RUN_STATE" = working ]; then
      CI_STEP_STATUS=$(nm_effective_ci_step_status)
      case "$CI_STEP_STATUS" in
        running)
          CI_LOG_STATE=$(nm_ci_checks_state)
          if [ "$CI_LOG_STATE" = green ]; then
            RUN_STATE="done"
            RUN_DETAIL="checks green: PR ready for review (still monitoring for merge/close)"
          elif [ "$CI_LOG_STATE" = absent ]; then
            RUN_STATE="done"
            RUN_DETAIL="no CI checks reported (still monitoring for merge/close)"
          fi
          ;;
        fixing)
          CI_LOG_STATE=not-ready
          ;;
      esac
    fi
  fi

  if [ "$RUN_STATE" = working ] && log_reports_ci_ready; then
    [ -n "$CI_STEP_STATUS" ] || CI_STEP_STATUS=$(nm_effective_ci_step_status)
    if [ "$RUN_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    elif [ "$CI_STEP_STATUS" = running ] && [ -z "$CI_LOG_STATE" ]; then
      CI_LOG_STATE=$(nm_ci_checks_state)
    elif [ "$CI_STEP_STATUS" = fixing ]; then
      CI_LOG_STATE=not-ready
    fi
    case "$CI_LOG_STATE" in
      not-ready|pending-none) ;;
      *) emit "done" status-log "$(status_line_note "$LOG_LINE")${SEP}run still monitoring PR" ;;
    esac
  fi

  # Reconcile the status log. A needs-decision/blocked log line that the run-step
  # has moved past (anything but a genuinely parked run) is deterministically
  # stale: the gate resolved and the run resumed or finished.
  case "$CI_LOG_STATE:$LOG_VERB" in
    absent:needs-decision|pending-none:needs-decision|skipped:needs-decision)
      RUN_STATE=parked
      RUN_DETAIL="$RUN_DETAIL, awaiting decision: $(status_line_note "$LOG_LINE")"
      ;;
    skipped:blocked)
      RUN_STATE=blocked
      RUN_DETAIL="$RUN_DETAIL, blocked: $(status_line_note "$LOG_LINE")"
      ;;
    *:needs-decision|*:blocked)
      if [ "$RUN_STATE" != parked ]; then
        if [ "$RUN_STATE" = working ]; then
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded by active run"
        else
          RUN_DETAIL="$RUN_DETAIL${SEP}status-log superseded (run $RUN_STATE)"
        fi
      fi
      ;;
  esac

  emit "$RUN_STATE" run-step "$RUN_DETAIL"
fi

# --- fallback: no run attributed to this crew ------------------------------
# The run-step path above already handled any crew with a run, regardless of pane
# liveness, so a finished-but-pane-closed crew never reaches here. Down here there
# is no run to consult, so a dead/unreadable target means the crew is gone: report
# unknown rather than trusting a possibly-stale status log as the current state.
[ -n "$BACKEND_TARGET" ] || emit unknown none "no backend target recorded"
pane_readable "$BACKEND_TARGET" || emit unknown none "backend target gone: $BACKEND_TARGET"

# Herdr sees the agent in the pane itself: a pane with no registered agent is a
# worker that exited, unless its status log already says how it stopped, and
# Claude's native blocked is an open question or prompt that its busy record
# cannot tell apart from work.
if [ "$TASK_BACKEND" = herdr ] && [ "$KIND" != secondmate ]; then
  if [ "$(fm_backend_agent_state herdr "$BACKEND_TARGET")" = dead ]; then
    LOG_STATE=$(map_log_state "$LOG_LINE")
    case "$LOG_STATE" in
      working|unknown) emit exited pane "no agent in its Herdr pane" ;;
      *) emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")" ;;
    esac
  fi
  case "$HARNESS" in
    claude*)
      [ "$(fm_backend_agent_status herdr "$BACKEND_TARGET")" != blocked ] \
        || emit blocked pane "waiting on a question or prompt (herdr-native)"
      ;;
  esac
fi

# Secondmates idle on their own watcher (idle pane = healthy), so the busy
# state is not meaningful for them; read their state from the status log only.
# Only an exact busy verdict reports working here, and only an exact idle
# verdict permits the status-log fallback below. Missing, malformed, stale, or
# unverified semantic state remains unknown.
if [ "$KIND" != secondmate ]; then
  BUSY_VERDICT=$(crew_busy_verdict "$BACKEND_TARGET")
  case "${BUSY_VERDICT%% *}" in
    busy) emit working pane "harness busy (${BUSY_VERDICT#* })" ;;
    idle) ;;
    *) emit unknown pane "harness state unavailable ($BUSY_VERDICT)" ;;
  esac
fi

# Fall back to the status log's last line, but ONLY when its verb maps to a real
# run-state. A decision-closing event - resolved: (fm-classify-lib.sh's
# FM_CLASSIFY_RESOLVE_VERB), and any future decision-only sibling - is NOT a state:
# it exists solely to CLOSE a keyed decision in the durable fold, so a trailing
# resolved: must never become the current state or leak its resolution prose as the
# detail. Skipping it lets a just-resolved idle crew (typically a secondmate, which
# has no busy check above) fall through to the idle default instead of rendering
# `unknown` with the resolution note as `doing`. map_log_state is the single owner of
# the verb->state mapping (including the configurable paused verb), so reusing its
# `unknown` verdict as the "not a state" test needs no second verb list here.
if [ -n "$LOG_VERB" ]; then
  LOG_STATE=$(map_log_state "$LOG_LINE")
  if [ "$LOG_STATE" != unknown ]; then
    emit "$LOG_STATE" status-log "$(status_line_note "$LOG_LINE")"
  fi
fi

emit unknown none "no current-state source available"
