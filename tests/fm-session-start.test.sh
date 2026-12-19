#!/usr/bin/env bash
# tests/fm-session-start.test.sh - behavior tests for bin/fm-session-start.sh,
# the single command that collapses AGENTS.md sections 3 (bootstrap) and 5
# (recovery) into one ordered digest.
#
# Coverage:
#   - absent-file markers vs empty-but-present files in the context digest
#   - the lock-refusal read-only path: banner leads, every mutating step is
#     skipped (including bootstrap's five mutating sweeps, verified by their
#     ABSENCE), the digest still completes
#   - the board-answer inbox record (state/primary-inbox) is published by the
#     lock holder only: a read-only session and a session with no inbox socket
#     both leave none
#   - the board wake-up registration (state/board-session.json) follows the same
#     lock-holder-only rule, an unregisterable session says so and writes
#     nothing, and a primary on any other harness writes and says nothing
#   - output section ordering: the safety preamble leads unchanged, live fleet
#     state precedes the curated memory a truncated tail may take, and the
#     read-once contract precedes both
#   - context-aware next-step guidance for read-only, AFK, X mode, and normal
#     watcher ownership
#   - status-tail bounding, default and FM_SESSION_START_STATUS_TAIL override
#   - the per-line status-tail cap and its truncation marker
#   - startup backlog projection: done rows dropped, in-flight, blocked, and
#     live captain-hold rows listed with capped fields, lapsed holds counted
#     with the commands that list them, other held rows counted, the dispatchable queued listing bounded with
#     an exact disclosed remainder, and the busy-fixture digest's byte bound
#   - the lean re-emit after a compaction on the busy fixture: the read-all
#     instruction in its first 2 KB, everything the turn after a compaction acts
#     on printed whole, every other source one line with its fetch command, the
#     ids of status logs without a meta with a listing command past the bound,
#     and its size bound; and the /clear re-emit on the same fixture, which
#     reprints the full fleet inventory and context with no lean pointer
#   - orphan status logs whose task meta has already disappeared
#   - per-task endpoint-liveness lines for a live and a dead recorded target,
#     tmux and herdr both
#   - composition: the script invokes the real fm-lock.sh/fm-bootstrap.sh/
#     fm-wake-drain.sh (their real, distinctive output appears verbatim), it
#     does not reimplement their logic
#   - the deferred network stage: an unreachable host delays a reported check
#     rather than the digest, the sweeps it defers still run and land, a result
#     surfaces exactly once (inline or as a wake, never both), a read-only
#     session declares the checks it skipped, and the tasks-axi compatibility
#     verdict is paid for once per session start
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=tests/session-start-fixture.sh
. "$(dirname "${BASH_SOURCE[0]}")/session-start-fixture.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-session-start-tests)
SESSION_START_TEST_HARNESS_PID=$$
SESSION_START_SECOND_MATE_ID="fmtest-sm-${TMP_ROOT##*.}"
SESSION_START_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_SECOND_MATE_ID"
SESSION_START_HERDR_SECOND_MATE_ID="fmtest-herdr-${TMP_ROOT##*.}"
SESSION_START_HERDR_SECOND_MATE_TMP="/tmp/fm-$SESSION_START_HERDR_SECOND_MATE_ID"
FM_TEST_CLEANUP_DIRS+=("$TMP_ROOT" "$SESSION_START_SECOND_MATE_TMP" "$SESSION_START_HERDR_SECOND_MATE_TMP")
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

# --- world builders ----------------------------------------------------------

# new_world <name>: a real, throwaway git repo on `main` (so the worktree-tangle
# and default-branch checks behave exactly as they do against the real
# firstmate repo) to use as FM_ROOT_OVERRIDE, plus an empty FM_HOME with
# state/, data/, config/, and a fakebin. Echoes "<root-dir>|<home-dir>|<fakebin>".
new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

# make_fake_toolchain <fakebin>: every tool fm-bootstrap.sh detects, present
# and compatible, so its own detect-only section stays quiet except where a
# test deliberately breaks one. Mirrors fm-bootstrap.test.sh's fixture.
make_fake_toolchain() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = --version ] && { printf '%s\n' 'gh version 2.99.0 (fake)'; exit 0; }
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.62.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
  printf '%s\n' manual > "${fakebin%/*}/home-placeholder" 2>/dev/null || true
}

# make_fake_tasks_axi_compact <fakebin>: a tasks-axi boundary that answers the
# five group filters the startup listing composes (in-flight, held, blocked
# queued, the queued rows the lapsed-hold check reads, and the dispatchable
# ready set) and REFUSES anything the recovery listing must never ask for: a
# body field, an unfiltered whole-backlog listing, or done rows.
# FM_FAKE_TASKS_AXI_READY sizes the ready set so the queued bound can be driven
# past its limit. FM_FAKE_TASKS_AXI_LAPSED names captain holds whose deadline has
# passed, and reproduces what tasks-axi 0.2.5 really does with one: it leaves the
# held group, keeps hold_kind and hold_until beside `held: no`, and turns up in
# the dispatchable ready set. FM_FAKE_TASKS_AXI_FLIGHT_LAPSED names in-flight
# captain holds whose deadline has passed, which leave the held group the same
# way. FM_FAKE_TASKS_AXI_TIME_GATES names kindless time
# gates whose date has passed, which tasks-axi reports the same way minus the
# hold kind. FM_FAKE_TASKS_AXI_HELD_EXTRA=1 adds the held rows the projection
# must collapse or shorten: parked, external, time-gated, open-ended kindless,
# and in-flight parked rows with reasons that must never print, a captain hold whose title tasks-axi
# already truncated, one whose reason runs past the ask cap, and a multibyte
# title past the title cap. FM_FAKE_TASKS_AXI_FOLLOWUPS sets the ready set's
# delivery-ready public follow-up count.
make_fake_tasks_axi_compact() {
  local fakebin=$1
  cat > "$fakebin/tasks-axi" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_TASKS_AXI_LOG:-}
[ -n "$log" ] && printf '%s\n' "$*" >> "$log"
ready_count=${FM_FAKE_TASKS_AXI_READY:-2}
lapsed_ids=${FM_FAKE_TASKS_AXI_LAPSED:-}
flight_lapsed_ids=${FM_FAKE_TASKS_AXI_FLIGHT_LAPSED:-}
time_gate_ids=${FM_FAKE_TASKS_AXI_TIME_GATES:-}
held_extra=${FM_FAKE_TASKS_AXI_HELD_EXTRA:-0}
followups=${FM_FAKE_TASKS_AXI_FOLLOWUPS:-0}
require_file() {
  case "$*" in *'--file '*) return 0 ;; esac
  printf '%s\n' 'missing explicit backlog file' >&2
  exit 9
}
task_header() {
  printf 'count: %s\n' "$1"
  printf 'tasks[%s]{id,state,kind,repo,title,blocked_by,hold_kind,hold_reason,hold_until,held}:\n' "$1"
}
list_help() {
  printf 'help[1]:\n'
  printf '%s\n' '  - Run `tasks-axi show <id> --full` for full notes on a task'
}
case "${1:-}" in
  --version|-v|-V)
    printf '%s\n' '0.2.5'
    exit 0
    ;;
  update)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi update <id> [--archive-body]'
      exit 0
    fi
    ;;
  mv)
    if [ "${2:-}" = --help ]; then
      printf '%s\n' 'usage: tasks-axi mv <dest> [<id>...]'
      exit 0
    fi
    ;;
  ready)
    require_file "$@"
    lapsed_count=0
    for lapsed in $lapsed_ids $time_gate_ids; do lapsed_count=$((lapsed_count + 1)); done
    printf 'count: %s\n' "$((ready_count + lapsed_count))"
    printf 'ready[%s]{id,state,kind,repo,title}:\n' "$((ready_count + lapsed_count))"
    i=1
    while [ "$i" -le "$ready_count" ]; do
      printf '  ready-%s,queued,ship,firstmate,Ready item %s\n' "$i" "$i"
      i=$((i + 1))
    done
    for lapsed in $lapsed_ids; do
      printf '  %s,queued,captain,firstmate,Lapsed captain question %s\n' "$lapsed" "$lapsed"
    done
    for gate in $time_gate_ids; do
      printf '  %s,queued,ship,firstmate,Time gated work %s\n' "$gate" "$gate"
    done
    printf 'ready_public_followups: %s delivery-ready obligations\n' "$followups"
    printf 'help[1]:\n'
    printf '%s\n' '  - Run `tasks-axi start <id>` to dispatch one of these'
    exit 0
    ;;
  list)
    case "$*" in
      *'--fields '*'body'*|*'--fields='*'body'*)
        printf '%s\n' 'unexpected body field requested' >&2
        exit 9
        ;;
    esac
    require_file "$@"
    case "$*" in
      *'--state done'*)
        printf '%s\n' 'startup recovery must never list done rows' >&2
        exit 9
        ;;
      *'--state in_flight'*)
        flight_count=1
        for lapsed in $flight_lapsed_ids; do flight_count=$((flight_count + 1)); done
        task_header "$flight_count"
        printf '%s\n' '  compact-startup,in_flight,ship,firstmate,Compact startup digest,none,captain,captain choice pending,"-",yes'
        for lapsed in $flight_lapsed_ids; do
          printf '  %s,in_flight,ship,firstmate,Flight question %s,none,captain,captain choice pending,2020-01-01,no\n' \
            "$lapsed" "$lapsed"
        done
        ;;
      *'--state held'*)
        if [ "$held_extra" = 1 ]; then
          task_header 10
        else
          task_header 1
        fi
        printf '%s\n' '  held-queued,queued,ship,firstmate,Held queued work,none,captain,captain choice pending,"-",yes'
        if [ "$held_extra" = 1 ]; then
          printf '%s\n' '  parked-a,queued,ship,alpha,Parked alpha,none,parked,PARKED-REASON-LINE one,"-",yes'
          printf '%s\n' '  parked-b,queued,scout,beta,"Parked, with a comma",none,parked,"PARKED-REASON-LINE, quoted","-",yes'
          printf '%s\n' '  gate-c,queued,ship,alpha,Gate c,none,"-",GATE-REASON-LINE waiting on release,2099-06-01,yes'
          printf '%s\n' '  external-d,queued,ship,alpha,External d,none,external,EXTERNAL-REASON-LINE,"-",yes'
          printf '%s\n' '  open-e,queued,ship,beta,Open e,none,"-",OPEN-REASON-LINE,"-",yes'
          printf '%s\n' '  flight-held,in_flight,ship,alpha,Flight held,none,parked,FLIGHT-PARKED-REASON-LINE,"-",yes'
          printf '%s\n' '  long-ask,queued,captain,alpha,"Which way for the rollout\n... (truncated, 300 chars total - use show long-ask --full to see complete text)",none,captain,"First sentence asks, with a comma. SECOND-SENTENCE-LINE never prints.","-",yes'
          printf '  long-reason,queued,ship,alpha,Long reason,none,captain,%s.,"-",yes\n' "$(printf 'x%.0s' $(seq 1 300))"
          printf '  wide-title,queued,ship,alpha,%s,none,captain,Pick one.,"-",yes\n' "$(printf '\303\251%.0s' $(seq 1 100))"
        fi
        ;;
      *'--state queued'*'--blocked'*)
        task_header 1
        printf '%s\n' '  blocked-followup,queued,scout,firstmate,Follow compact startup,compact-startup,"-","-","-",no'
        ;;
      *'--state queued'*'hold_until,held'*)
        lapsed_count=0
        for lapsed in $lapsed_ids $time_gate_ids; do lapsed_count=$((lapsed_count + 1)); done
        printf 'count: %s\n' "$((lapsed_count + 1))"
        printf 'tasks[%s]{id,state,kind,repo,title,blocked_by,hold_reason,hold_kind,hold_until,held}:\n' \
          "$((lapsed_count + 1))"
        printf '%s\n' '  held-queued,queued,ship,firstmate,Held queued work,none,captain choice pending,captain,"-",yes'
        for lapsed in $lapsed_ids; do
          printf '  %s,queued,captain,firstmate,Lapsed captain question %s,none,captain choice pending,captain,2020-01-01,no\n' \
            "$lapsed" "$lapsed"
        done
        for gate in $time_gate_ids; do
          printf '  %s,queued,ship,firstmate,Time gated work %s,none,waiting on release,"-",2020-01-01,no\n' \
            "$gate" "$gate"
        done
        ;;
      *)
        printf '%s\n' 'startup recovery must not request an unfiltered whole-backlog listing' >&2
        exit 9
        ;;
    esac
    list_help
    exit 0
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tasks-axi"
}

# make_fake_ps_claude <fakebin>: harness_pid()/holder_alive() (fm-lock.sh) walk
# `ps` output looking for a harness command name; this fake reports EVERY
# queried pid as a live `claude` harness unless a stable harness pid is set.
make_fake_ps_claude() {
  local fakebin=$1
  make_fake_ps_harness "$fakebin" claude
}

make_fake_ps_harness() {
  local fakebin=$1 harness=$2
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
harness=${FM_FAKE_HARNESS:-claude}
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '/usr/local/bin/%s\n' "$harness"
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ] \
      || [ "$pid" = "${FM_FAKE_LIVE_HOLDER_PID:-}" ]; then
      printf '%s\n' "$harness"
    else
      printf 'bash\n'
    fi
    exit 0
    ;;
  *"ppid="*)
    [ -n "${FM_FAKE_HARNESS_PID:-}" ] || exit 1
    /bin/ps -o ppid= -p "$pid"
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
  printf '%s\n' "$harness" > "$fakebin/.harness-name"
}

make_fake_ps_pi_holder() {
  local fakebin=$1 holder_pid=$2
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
set -u
pid=""
prev=""
for arg in "\$@"; do
  [ "\$prev" = "-p" ] && pid="\$arg"
  prev="\$arg"
done
case "\$*" in
  *"comm="*)
    if [ "\$pid" = "$holder_pid" ]; then
      printf '/usr/local/bin/pi\n'
    else
      printf '/bin/zsh\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ "\$pid" = "$holder_pid" ]; then
      printf 'pi\n'
    else
      printf 'zsh\n'
    fi
    exit 0
    ;;
  *"ppid="*) printf '%s\n' "$holder_pid"; exit 0 ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
}

# make_fake_tmux <fakebin> <live-target>: display-message succeeds only for
# the given "session:window" target - the exact primitive
# fm_backend_target_exists uses for a tmux endpoint liveness read.
make_fake_tmux() {
  local fakebin=$1 live=$2
  cat > "$fakebin/tmux" <<SH
#!/usr/bin/env bash
set -u
case "\${1:-}" in
  display-message)
    target=""
    prev=""
    for a in "\$@"; do
      [ "\$prev" = "-t" ] && target="\$a"
      prev="\$a"
    done
    [ "\$target" = "$live" ] && { printf '%%1\n'; exit 0; }
    exit 1
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/tmux"
}

# make_fake_tmux_secondmate_recovery <fakebin>: a stateful tmux boundary
# fixture for the real session-start -> bootstrap -> spawn path.
# FM_FAKE_TMUX_MODE selects missing, ambiguous, unreadable, or shell; missing
# reproduces real tmux's active-window fallback while inventory omits the mate.
make_fake_tmux_secondmate_recovery() {
  local fakebin=$1
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
mode=${FM_FAKE_TMUX_MODE:?}
log=${FM_FAKE_TMUX_LOG:?}
spawned=${FM_FAKE_TMUX_SPAWNED:?}
killed=${spawned}.killed
mate_home=${FM_FAKE_SECOND_MATE_HOME:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
mate_window="fm-$mate_id"
case "${1:-}" in
  display-message)
    target=
    format=
    prev=
    for arg in "$@"; do
      [ "$prev" = -t ] && target=$arg
      prev=$arg
      case "$arg" in '#{'*) format=$arg ;; esac
    done
    if [ "${target#%}" != "$target" ]; then
      case "$format" in
        *pane_current_path*) printf '%s\n' "$mate_home" ;;
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%s\n' "$target" ;;
      esac
      exit 0
    fi
    if [ -e "$spawned" ]; then
      case "$format" in
        *pane_current_command*) printf '%s\n' node ;;
        *) printf '%%1\n' ;;
      esac
      exit 0
    fi
    case "$mode" in
      ambiguous)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      shell)
        case "$format" in *pane_current_command*) printf '%s\n' zsh ;; *) printf '%%1\n' ;; esac
        exit 0
        ;;
      missing)
        case "$format" in *pane_current_command*) printf '%s\n' node ;; *) printf '%%fallback\n' ;; esac
        exit 0
        ;;
      unreadable) exit 1 ;;
    esac
    ;;
  list-windows)
    if [ "$mode" = unreadable ] && [ ! -e "$spawned" ] && [ ! -e "$killed" ]; then
      exit 1
    fi
    if [ -e "$spawned" ]; then
      printf '%s\n' "$mate_window"
    elif [ ! -e "$killed" ] && { [ "$mode" = ambiguous ] || [ "$mode" = shell ]; }; then
      printf '%s\n' "$mate_window"
    else
      printf '%s\n' main
    fi
    exit 0
    ;;
  has-session) exit 0 ;;
  kill-window)
    printf '%s\n' "$*" >> "$log"
    : > "$killed"
    exit 0
    ;;
  new-window)
    printf '%s\n' "$*" >> "$log"
    : > "$spawned"
    printf '%%1\n'
    exit 0
    ;;
  set-window-option|send-keys) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
}

make_fake_herdr_secondmate_recovery() {
  local fakebin=$1
  # The recovery kill now requires the shared named-session lock and an exact
  # focus snapshot. Keep a focused sibling tab so this test's husk close is
  # provably non-workspace-emptying and never needs to signal a fake shell pid.
  cat > "$fakebin/herdr" <<'SH'
#!/usr/bin/env bash
set -u
log=${FM_FAKE_HERDR_LOG:?}
state=${FM_FAKE_HERDR_STATE:?}
mate_id=${FM_FAKE_SECOND_MATE_ID:?}
killed="${state}.killed"
spawned="${state}.spawned"
printf '%s\n' "$*" >> "$log"
case "${1:-} ${2:-}" in
  "status --json")
    printf '%s\n' '{"client":{"protocol":14,"version":"test"},"server":{"running":true}}'
    ;;
  "session list")
    printf '{"sessions":[{"name":"default","running":true,"socket_path":"%s.sock"}]}\n' "$state"
    ;;
  "workspace list")
    printf '{"result":{"workspaces":[{"workspace_id":"ws1","label":"2ndmate-%s","focused":true,"active_tab_id":"t-focus"}]}}\n' "$mate_id"
    ;;
  "tab list")
    if [ -e "$spawned" ]; then
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-new","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    elif [ -e "$killed" ]; then
      printf '%s\n' '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true}]}}'
    else
      printf '{"result":{"tabs":[{"tab_id":"t-focus","workspace_id":"ws1","label":"captain","focused":true},{"tab_id":"t-old","workspace_id":"ws1","label":"fm-%s","focused":false}]}}\n' "$mate_id"
    fi
    ;;
  "tab create")
    : > "$spawned"
    printf '%s\n' '{"result":{"tab":{"tab_id":"t-new"},"root_pane":{"pane_id":"p-new"}}}'
    ;;
  "pane list")
    if [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-new","tab_id":"t-new"}]}}'
    elif [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"panes":[{"pane_id":"p-old","tab_id":"t-old"}]}}'
    else
      printf '%s\n' '{"result":{"panes":[]}}'
    fi
    ;;
  "pane get")
    pane=${3:-}
    if [ "$pane" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-new","tab_id":"t-new","workspace_id":"ws1"}}}'
    elif [ "$pane" = p-old ] && [ ! -e "$killed" ]; then
      printf '%s\n' '{"result":{"pane":{"pane_id":"p-old","tab_id":"t-old","workspace_id":"ws1"}}}'
    else
      printf '%s\n' '{"error":{"code":"pane_not_found"}}' >&2
      exit 1
    fi
    ;;
  "agent get")
    if [ "${3:-}" = p-new ] && [ -e "$spawned" ]; then
      printf '%s\n' '{"result":{"agent":{"agent_status":"idle"}}}'
    else
      printf '%s\n' '{"error":{"code":"agent_not_found"}}' >&2
      exit 1
    fi
    ;;
  "pane close")
    [ "${3:-}" = p-old ] && : > "$killed"
    ;;
  "pane run"|"pane send-text"|"pane send-keys"|"tab close")
    ;;
  *)
    exit 1
    ;;
esac
exit 0
SH
  chmod +x "$fakebin/herdr"
}

# make_fake_herdr <fakebin> <live-pane>: `herdr pane get <pane>` succeeds only
# for the given pane id - the exact primitive fm_backend_target_exists uses
# for a herdr endpoint liveness read. No version/server-start calls: a
# liveness check must never auto-start a server (fm-backend.sh's contract).
make_fake_herdr() {
  local fakebin=$1 live=$2
  cat > "$fakebin/herdr" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = pane ] && [ "\${2:-}" = get ]; then
  [ "\${3:-}" = "$live" ] && exit 0
  exit 1
fi
exit 1
SH
  chmod +x "$fakebin/herdr"
}

# run_session_start <home> <root> <path>
# Drop every harness env marker from bin/fm-harness.sh detect_own so the
# surrounding interactive shell cannot leak past the suite's fake ps harness.
# Markers today: CLAUDECODE (claude), PI_CODING_AGENT plus FM_PI_HARNESS
# (Pi family), GROK_AGENT (grok).
# codex and opencode have no env markers (ancestry only). Without this, a local
# claude/pi/grok session fails cases that pin a different fake harness while CI
# (no ambient markers) still passes.
# CLAUDE_CODE_SESSION_ID and CLAUDE_PID go with them: the board wake-up
# registration reads the session's own identity out of those, so a suite run
# from inside a real session would otherwise register THAT session's id from
# every fixture home. A case that drives the environment route sets them itself.
run_session_start() {
  local home=$1 root=$2 path=$3 pi_harness=${4:-}
  if [ -n "$pi_harness" ]; then
    env -u CLAUDECODE -u GROK_AGENT -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
      PI_CODING_AGENT=true FM_PI_HARNESS="$pi_harness" \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
      "$SESSION_START"
  else
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
      -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
      FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
      "$SESSION_START"
  fi
}

# run_session_start, but keeping CLAUDE_CODE_SESSION_ID and CLAUDE_PID as the
# caller set them: the one case that drives the board registration's environment
# route needs the variables run_session_start exists to drop.
run_session_start_with_session_env() {  # <home> <root> <path>
  local home=$1 root=$2 path=$3
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START"
}

run_pi_session_start() {  # <home> <root> <path> [fm-session-start args...]
  local home=$1 root=$2 path=$3
  shift 3
  env -u CLAUDECODE -u GROK_AGENT -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    PI_CODING_AGENT=true FM_PI_HARNESS=pi \
    FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START" "$@"
}

run_named_harness_session_start() {  # <harness> <home> <root> <path> [fm-session-start args...]
  local harness=$1 home=$2 root=$3 path=$4
  shift 4
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_FAKE_HARNESS="$harness" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START" "$@"
}

# prepare_session_start_secondmate <name>: a throwaway main home and Pi
# secondmate home wired to the real spawn implementation through the fixture
# root. Echoes root|home|fakebin|mate|log|spawned.
prepare_session_start_secondmate() {
  local name=$1 rec root home fakebin w mate log spawned id=$SESSION_START_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/tmux.log"
  spawned="$w/tmux.spawned"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' pi > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=firstmate:fm-%s\n' "$id"
    printf 'kind=secondmate\n'
    printf 'harness=pi\n'
    printf 'home=%s\n' "$mate"
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" pi
  make_fake_tmux_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$spawned"
}

run_session_start_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 spawned=$6 mode=$7
  TMUX='' FM_BACKEND=tmux FM_FAKE_TMUX_MODE="$mode" FM_FAKE_TMUX_LOG="$log" \
    FM_FAKE_TMUX_SPAWNED="$spawned" FM_FAKE_SECOND_MATE_HOME="$mate" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

prepare_session_start_herdr_secondmate() {
  local name=$1 rec root home fakebin w mate log state id=$SESSION_START_HERDR_SECOND_MATE_ID
  rec=$(new_world "$name")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  w=${root%/root}
  mate="$w/secondmate-$id"
  log="$w/herdr.log"
  state="$w/herdr.state"
  mkdir -p "$mate/bin" "$mate/data" "$mate/state" "$mate/config" "$mate/projects"
  printf '%s\n' "$id" > "$mate/.fm-secondmate-home"
  printf '# Firstmate\n' > "$mate/AGENTS.md"
  printf 'Second mate charter.\n' > "$mate/data/charter.md"
  printf '%s\n' herdr > "$home/config/backend"
  printf '%s\n' pi > "$home/config/secondmate-harness"
  printf '%s\n' manual > "$home/config/backlog-backend"
  touch "$home/state/.last-watcher-beat"
  {
    printf 'window=default:p-old\n'
    printf 'kind=secondmate\n'
    printf 'harness=pi\n'
    printf 'home=%s\n' "$mate"
    printf 'backend=herdr\n'
    printf 'herdr_session=default\n'
    printf 'herdr_workspace_id=ws1\n'
    printf 'herdr_tab_id=t-old\n'
    printf 'herdr_pane_id=p-old\n'
  } > "$home/state/$id.meta"
  ln -s "$ROOT/bin" "$root/bin"
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" pi
  make_fake_herdr_secondmate_recovery "$fakebin"
  : > "$log"
  printf '%s|%s|%s|%s|%s|%s\n' "$root" "$home" "$fakebin" "$mate" "$log" "$state"
}

run_session_start_herdr_secondmate() {
  local root=$1 home=$2 fakebin=$3 mate=$4 log=$5 state=$6
  FM_BACKEND=herdr FM_FAKE_HERDR_LOG="$log" FM_FAKE_HERDR_STATE="$state" \
    FM_FAKE_SECOND_MATE_ID="$SESSION_START_HERDR_SECOND_MATE_ID" \
    FM_FAKE_HARNESS_PID=$$ \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH"
}

# wait_for_network_stage <home> <root> [seconds]
# Block until the deferred network stage this home's session start launched has
# published. Only a TEST does this: the digest itself is required never to wait,
# which is exactly why the sweeps it used to run inline have to be re-asserted
# here instead of straight off the digest's own output.
wait_for_network_stage() {
  local home=$1 root=$2 limit=${3:-30}
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" \
    "$ROOT/bin/fm-startup-network.sh" wait "$limit"
}

wait_for_network_wake() {
  local home=$1 limit=${2:-30} waited=0
  while ! grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null \
    && [ "$waited" -lt "$limit" ]; do
    sleep 1
    waited=$((waited + 1))
  done
  grep -Fq $'check\tstartup-network' "$home/state/.wake-queue" 2>/dev/null
}

network_stage_report() {
  local home=$1 root=$2
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" "$ROOT/bin/fm-startup-network.sh" report
}

hash_file_for_test() {
  local file=$1
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print "sha256:" $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print "sha256:" $1}'
  else
    cksum "$file" | awk '{print "cksum:" $1 ":" $2}'
  fi
}

install_pi_turnend_extension_fixture() {
  local root=$1
  mkdir -p "$root/.pi/extensions"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$root/.pi/extensions/fm-primary-turnend-guard.ts"
}

install_pi_watch_extension_fixture() {
  local root=$1
  mkdir -p "$root/.pi/extensions"
  cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$root/.pi/extensions/fm-primary-pi-watch.ts"
}

write_pi_watch_loaded_marker() {
  local home=$1 root=$2 pid=$3 version
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-pi-watch.ts")
  printf '%s\n%s\n' "$version" "$pid" > "$home/state/.pi-watch-extension-loaded"
}

write_pi_turnend_loaded_marker() {
  local home=$1 root=$2 pid=$3 version
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-turnend-guard.ts")
  printf '%s\n%s\n' "$version" "$pid" > "$home/state/.pi-turnend-extension-loaded"
}

write_pi_loaded_markers() {
  local home=$1 root=$2 pid=$3
  write_pi_watch_loaded_marker "$home" "$root" "$pid"
  write_pi_turnend_loaded_marker "$home" "$root" "$pid"
}

# --- context digest: absent vs empty vs present -----------------------------

test_context_digest_absent_empty_present() {
  local rec root home fakebin out
  rec=$(new_world context-digest)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  printf '%s\n' '- demo [no-mistakes] - a demo project (added 2026-07-01)' > "$home/data/projects.md"
  : > "$home/data/captain.md"
  # secondmates.md, captain-shared.md, and learnings.md deliberately absent

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "data/projects.md" "digest did not label the projects.md section"
  assert_contains "$out" "- demo [no-mistakes] - a demo project (added 2026-07-01)" "digest did not print projects.md content"

  assert_contains "$out" "data/captain.md" "digest did not label the captain.md section"
  assert_contains "$out" "data/captain-shared.md (shared, main-authoritative, read-only in secondmate homes)" \
    "digest did not label the shared captain section"

  assert_contains "$out" "data/secondmates.md" "digest did not label the secondmates.md section"
  assert_contains "$out" "data/learnings.md" "digest did not label the learnings.md section"

  # Exactly four context ABSENT markers (secondmates.md, captain-shared.md,
  # learnings.md; backlog.md is covered by its own test) - and the
  # present-but-empty captain.md must NOT print ABSENT.
  absent_count=$(printf '%s\n' "$out" | grep -c '^ABSENT$')
  [ "$absent_count" -eq 4 ] || fail "expected 4 ABSENT markers (secondmates.md, captain-shared.md, learnings.md, backlog.md), got $absent_count: $out"

  cap_section=$(printf '%s\n' "$out" | awk '/^data\/captain\.md$/{flag=1;next}/^data\//{flag=0}flag')
  assert_contains "$cap_section" "(present, empty)" "empty-but-present captain.md was not distinguished from ABSENT"

  pass "context digest distinguishes ABSENT, empty-but-present, and populated files"
}

# --- lock refusal: read-only path --------------------------------------------

test_lock_refusal_read_only_path() {
  local rec root home fakebin holder_pid out status
  rec=$(new_world lock-refusal)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  # A live secondmate meta with a window pointed at nothing real - if the
  # bootstrap sweep's secondmate_sync ran (a MUTATING step), it would try to
  # fast-forward this "home" and/or report a SECONDMATE_SYNC/NUDGE_SECONDMATES
  # line. Absence of any such line is this test's proof that
  # FM_BOOTSTRAP_DETECT_ONLY=1 actually suppressed the mutating sweep.
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-x.meta" "$home/other-secondmate" "firstmate:fm-sm-x" alpha
  append_wake "$home/state" signal sm-x "done: surfaced before refusal" || fail "seed wake failed"
  git -C "$root" checkout -q -B fm/read-only-tangle

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  expect_code 0 "$status" "fm-session-start.sh must exit 0 even on a lock refusal"
  assert_contains "$out" "READ-ONLY SESSION" "read-only banner missing on lock refusal"
  assert_contains "$out" "another live firstmate session holds the lock" "read-only banner did not surface fm-lock.sh's own error text"
  assert_contains "$out" "Skipping every mutating step" "read-only banner did not explain what was skipped"
  assert_contains "$out" "skipped (read-only session)" "wake-queue section did not report itself skipped"
  assert_contains "$out" "WATCHER DOWN - SUPERVISION IS OFF" "read-only guard did not surface watcher-liveness alarm"
  assert_contains "$out" "queued wakes pending - left untouched because this session lacks verified fleet-lock ownership" "read-only guard did not leave queued wakes untouched without verified lock ownership"
  assert_contains "$out" "TANGLE: primary checkout on feature branch 'fm/read-only-tangle'" "read-only bootstrap did not surface the tangle diagnostic"
  assert_contains "$out" "read-only session must leave restore work" "read-only tangle diagnostic did not explain restore ownership"
  assert_contains "$out" "Stay read-only: do not arm" "read-only next step did not block direct watcher repair"
  assert_not_contains "$out" "handle them with bin/fm-wake-handle.sh" "read-only guard printed a mutating drain instruction"
  assert_not_contains "$out" "After draining queued wakes" "read-only guard printed a drain-then-rearm instruction"
  assert_not_contains "$out" "run bin/fm-watch-arm.sh" "read-only guard printed a mutating watcher-arm instruction"
  assert_not_contains "$out" "git -C $root checkout main" "read-only bootstrap printed a state-changing checkout remediation"

  # Detect-only bootstrap diagnostics still ran (the fakebin's PATH excludes
  # tasks-axi, so bootstrap's own read-only tool-detection line fires
  # deterministically regardless of what is installed on the test host).
  assert_contains "$out" "MISSING: tasks-axi (install:" "detect-only bootstrap diagnostics did not run on the read-only path"

  # The mutating secondmate sweep must NOT have run: no SECONDMATE_SYNC/
  # NUDGE_SECONDMATES line, and the sowed secondmate meta's target dir is
  # untouched (fm-ff-lib would have tried to fast-forward it otherwise).
  assert_not_contains "$out" "SECONDMATE_SYNC" "mutating secondmate sweep ran during a lock refusal"
  assert_not_contains "$out" "NUDGE_SECONDMATES" "mutating secondmate sweep ran during a lock refusal"

  # The rest of the digest (read-only-safe) still completed.
  assert_contains "$out" "FLEET STATE" "fleet-state digest section missing on the read-only path"
  assert_contains "$out" "NEXT STEP" "closing reminder missing on the read-only path"

  pass "a lock refusal prints a loud read-only banner, skips every mutating step, and still completes the digest"
}

test_lock_write_failure_read_only_path() {
  local rec root home fakebin out status
  rec=$(new_world lock-write-failure)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  append_wake "$home/state" signal task-a "done: must remain queued" || fail "seed wake failed"
  chmod 0500 "$home/state"

  status=0
  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  chmod 0700 "$home/state"

  expect_code 0 "$status" "fm-session-start.sh must exit 0 when lock publication fails"
  assert_contains "$out" "cannot write session lock" "lock publication failure was not surfaced"
  assert_contains "$out" "READ-ONLY SESSION" "lock publication failure did not force a read-only session"
  assert_contains "$out" "FLEET LOCK OWNERSHIP WAS NOT VERIFIED" "lock publication failure was misreported as a live holder"
  assert_contains "$out" "lacks verified fleet-lock ownership" "lock publication failure did not explain why queued wakes remain untouched"
  assert_not_contains "$out" "ANOTHER LIVE FIRSTMATE SESSION HOLDS THE FLEET LOCK" "lock publication failure falsely claimed a live lock holder"
  [ -s "$home/state/.wake-queue" ] || fail "lock publication failure allowed the wake queue to mutate"

  pass "session start stays read-only when lock ownership cannot be published"
}

# The board-answer nudge reaches whichever session published state/primary-inbox,
# so the record must come from the lock holder and from nobody else: several
# sessions can share a home's cwd and nothing in the harness registry
# distinguishes the real primary among them. Drive the real digest against a
# scratch registry naming a real live pid, and pin both halves of that rule.
test_lock_holder_publishes_inbox_and_read_only_session_does_not() {
  local rec root home fakebin cfg live_pid sock holder_pid out status
  rec=$(new_world inbox-publish)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  # A real live pid and the registry entry a harness writes for it, in a
  # scratch CLAUDE_CONFIG_DIR so the operator's own sessions are never read.
  cfg="$TMP_ROOT/inbox-publish-cfg"
  mkdir -p "$cfg/sessions"
  sleep 300 &
  live_pid=$!
  sock="$TMP_ROOT/inbox-publish.sock"
  printf '{"pid":%s,"sessionId":"11111111-2222-3333-4444-555555555555","peerProtocol":1,"messagingSocketPath":"%s","name":"fm-test"}\n' \
    "$live_pid" "$sock" > "$cfg/sessions/$live_pid.json"

  # Lock acquired: the digest publishes the record naming that session.
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" CLAUDE_CODE_MESSAGING_SOCKET="$sock" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  expect_code 0 "$status" "fm-session-start.sh must exit 0 when it publishes the inbox"
  assert_contains "$out" "lock acquired" "the publishing run did not hold the lock"
  assert_present "$home/state/primary-inbox" "the lock holder published no inbox record"
  assert_grep "socket=$sock" "$home/state/primary-inbox" "the record does not name the session socket"
  assert_grep "pid=$live_pid" "$home/state/primary-inbox" "the record does not name the session pid"
  assert_grep 'peer_protocol=1' "$home/state/primary-inbox" "the record does not carry the peer protocol"

  # Lock refused by another live holder: the record is NOT written, so a
  # sibling session in the same home can never redirect the nudge to itself.
  rm -f "$home/state/primary-inbox"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" CLAUDE_CODE_MESSAGING_SOCKET="$sock" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  expect_code 0 "$status" "fm-session-start.sh must exit 0 on a lock refusal"
  assert_contains "$out" "READ-ONLY SESSION" "the refused run did not go read-only"
  assert_absent "$home/state/primary-inbox" "a read-only session published an inbox record"

  # No inbox in this environment (any harness but claude): the lock holder
  # publishes nothing and the digest is otherwise unaffected.
  rm -f "$home/state/.lock"
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" CLAUDE_CODE_MESSAGING_SOCKET='' \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$live_pid" 2>/dev/null || true
  wait "$live_pid" 2>/dev/null || true
  expect_code 0 "$status" "fm-session-start.sh must exit 0 without an inbox to publish"
  assert_contains "$out" "lock acquired" "the inbox-less run did not hold the lock"
  assert_absent "$home/state/primary-inbox" "a session with no inbox socket published a record"

  pass "only the lock holder publishes state/primary-inbox; a read-only or inbox-less session leaves none"
}

# A board wakes this session by session id, so the session has to register that
# id itself: a session name only counts when a person set one, and the derived
# name a session gets otherwise is redrawn on every start. The identity is READ
# out of the harness session registry under the lock's own harness pid - never
# asserted - so an unregistered session must say so and register nothing rather
# than publish a guess a wake would silently miss.
# bin/fm-board-session-lib.sh's own suite owns the record's shape; this pins
# that session start writes it exactly when it holds the lock.
test_lock_holder_registers_this_session_for_board_wakeups() {
  local rec root home fakebin cfg out status record holder_pid
  rec=$(new_world board-session)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  record="$home/state/board-session.json"

  # The lock pid is this suite's own process, so the registry entry the harness
  # would have written for it is written here, in a scratch CLAUDE_CONFIG_DIR so
  # the operator's own sessions are never read.
  cfg="$TMP_ROOT/board-session-cfg"
  mkdir -p "$cfg/sessions"
  printf '{"pid":%s,"sessionId":"7f3d1a2b-0000-4000-8000-abcdefabcdef","cwd":"%s","kind":"interactive","name":"firstmate-7c","nameSource":"derived"}\n' \
    "$SESSION_START_TEST_HARNESS_PID" "$home" \
    > "$cfg/sessions/$SESSION_START_TEST_HARNESS_PID.json"

  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  expect_code 0 "$status" "fm-session-start.sh must exit 0 when it registers the session"
  assert_contains "$out" "lock acquired" "the registering run did not hold the lock"
  assert_present "$record" "the lock holder registered no session for board wake-ups"
  assert_grep '"session_id":"7f3d1a2b-0000-4000-8000-abcdefabcdef"' "$record" \
    "the record does not carry the session id a board selects on"
  assert_grep "\"pid\":$SESSION_START_TEST_HARNESS_PID" "$record" \
    "the record does not name the harness pid the lock holds"
  assert_not_contains "$out" "not registered for board wake-ups" \
    "a successful registration still reported itself as unregistered"

  # Lock refused by another live holder: nothing is written, so a sibling
  # session in the same home can never redirect the board's wakes to itself.
  rm -f "$record"
  sleep 300 >/dev/null 2>&1 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" FM_FAKE_LIVE_HOLDER_PID="$holder_pid" \
    FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  expect_code 0 "$status" "fm-session-start.sh must exit 0 on a lock refusal"
  assert_contains "$out" "READ-ONLY SESSION" "the refused run did not go read-only"
  assert_absent "$record" "a read-only session registered itself for board wake-ups"

  # No registry entry for this session: the digest says what it could not
  # confirm, as a no-action fact, and registers nothing.
  rm -f "$home/state/.lock" "$cfg/sessions/$SESSION_START_TEST_HARNESS_PID.json"
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  expect_code 0 "$status" "fm-session-start.sh must exit 0 when it cannot register"
  assert_contains "$out" "lock acquired" "the unregistered run did not hold the lock"
  assert_contains "$out" "BOOTSTRAP_INFO: this session is not registered for board wake-ups" \
    "an unregisterable session did not say so"
  assert_absent "$record" "an unregisterable session wrote a record anyway"

  # The environment route: inside a tool call the session states its own id, so
  # a start with no registry entry at all still registers, and the record says
  # which route answered.
  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" FM_FAKE_HARNESS_PID="$SESSION_START_TEST_HARNESS_PID" \
    CLAUDE_CODE_SESSION_ID=4c1f9e70-1111-4000-8000-0123456789ab \
    CLAUDE_PID="$SESSION_START_TEST_HARNESS_PID" \
    run_session_start_with_session_env "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  expect_code 0 "$status" "fm-session-start.sh must exit 0 on the environment route"
  assert_present "$record" "the environment route registered nothing"
  assert_grep '"session_id":"4c1f9e70-1111-4000-8000-0123456789ab"' "$record" \
    "the record does not carry the session id the session itself stated"
  assert_grep '"source":"environment"' "$record" \
    "the record does not say the environment route produced it"
  assert_not_contains "$out" "not registered for board wake-ups" \
    "the environment route reported itself as unregistered"

  pass "only the lock holder registers this session for board wake-ups, by either route, and an unregisterable one says so"
}

# The registry the registration reads exists only on Claude Code, so a primary
# on any other harness neither registers nor reports itself unregistered: that
# line would name a directory the harness never writes, on every start, with
# nothing anyone could do about it. Drive a locked codex primary against the
# very registry entry a Claude primary registers from, so the harness is the
# only thing that separates the two outcomes.
test_a_non_claude_primary_registers_nothing_for_board_wakeups() {
  local rec root home fakebin cfg out status
  rec=$(new_world board-session-codex)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex
  cfg="$TMP_ROOT/board-session-codex-cfg"
  mkdir -p "$cfg/sessions"
  printf '{"pid":%s,"sessionId":"9a8b7c6d-0000-4000-8000-fedcbafedcba","cwd":"%s","kind":"interactive","name":"firstmate-2e","nameSource":"derived"}\n' \
    "$SESSION_START_TEST_HARNESS_PID" "$home" \
    > "$cfg/sessions/$SESSION_START_TEST_HARNESS_PID.json"

  status=0
  out=$(CLAUDE_CONFIG_DIR="$cfg" \
    run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH") || status=$?
  expect_code 0 "$status" "fm-session-start.sh must exit 0 on a codex primary"
  assert_contains "$out" "lock acquired" "the codex run did not hold the lock"
  assert_contains "$out" "primary harness: codex" "the fixture did not run as a codex primary"
  assert_absent "$home/state/board-session.json" "a codex primary registered itself for board wake-ups"
  assert_not_contains "$out" "not registered for board wake-ups" \
    "a codex primary reported a registration it can never have"

  pass "a locked non-Claude primary neither registers for board wake-ups nor reports itself unregistered"
}

test_trace_context_effective_state_is_frozen_after_lock() {
  local rec root home fakebin out frozen
  rec=$(new_world trace-context-session-state)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/config/trace-context"

  FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = off ] \
    || fail "session start must freeze an env-off override over a present config flag"

  rm "$home/config/trace-context"
  FM_TRACE_CONTEXT=on run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  [ "$(awk '{print $2}' "$home/state/.trace-context-effective")" = on ] \
    || fail "a new session start must freeze an env-on override over an absent config flag"
  frozen=$(cat "$home/state/.trace-context-effective")

  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  out=$(FM_TRACE_CONTEXT=off run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
  assert_contains "$out" "READ-ONLY SESSION" "trace-context refusal fixture did not enter read-only mode"
  [ "$(cat "$home/state/.trace-context-effective")" = "$frozen" ] \
    || fail "a lock-refused session must not mutate the frozen trace-context state"

  pass "locked session start freezes trace context and lock refusal leaves it unchanged"
}

test_session_lock_concurrent_single_winner() {
  local rec root home fakebin ready completed winners pids i pid count
  rec=$(new_world lock-concurrency)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  ready="$home/ready"
  completed="$home/done"
  winners="$home/winners"
  mkdir -p "$ready" "$completed"
  : > "$winners"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' /usr/local/bin/claude
    else
      printf '%s\n' /bin/bash
    fi
    ;;
  *"args="*)
    if [ -f "$FM_FAKE_LOCK_STATE/harness-$pid" ]; then
      printf '%s\n' claude
    else
      printf '%s\n' bash
    fi
    ;;
  *"ppid="*) printf '%s\n' "$FM_FAKE_HARNESS_PID" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  pids=
  i=1
  while [ "$i" -le 40 ]; do
    (
      harness_pid=$(sh -c 'printf "%s\n" "$PPID"')
      : > "$home/state/harness-$harness_pid"
      : > "$ready/$i"
      while [ "$(find "$ready" -type f | wc -l | tr -d ' ')" -lt 40 ]; do
        sleep 0.01
      done
      if FM_HOME="$home" FM_FAKE_LOCK_STATE="$home/state" \
        FM_FAKE_HARNESS_PID="$harness_pid" PATH="$fakebin:$BASE_PATH" \
        "$ROOT/bin/fm-lock.sh" >/dev/null 2>&1; then
        printf '%s\n' "$harness_pid" >> "$winners"
      fi
      : > "$completed/$i"
      while [ "$(find "$completed" -type f | wc -l | tr -d ' ')" -lt 40 ]; do
        sleep 0.01
      done
    ) &
    pids="$pids $!"
    i=$((i + 1))
  done
  for pid in $pids; do
    wait "$pid" 2>/dev/null || true
  done
  count=$(awk 'NF { count++ } END { print count + 0 }' "$winners")
  [ "$count" -eq 1 ] || fail "concurrent session-lock acquisition produced $count winners"

  pass "concurrent session-lock acquisition admits exactly one live harness"
}

# --- output ordering ----------------------------------------------------------

# The digest is delivered through a harness that truncates from the TAIL, so
# section order decides what a truncated startup loses. The safety preamble
# still leads, live fleet identity now outranks curated memory, and the
# read-once contract arrives before the payload it governs.
test_output_ordering_diagnostics_lead() {
  local rec root home fakebin out lock_line boot_line wake_line read_once_line
  local context_line fleet_line next_line inventory_line missing_line
  rec=$(new_world ordering)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  # Force a MISSING diagnostic line so the bootstrap section is non-trivial.
  rm -f "$fakebin/node"

  printf 'window=fm-sess:w1\nkind=ship\n' > "$home/state/task-a.meta"
  printf 'Captain memory that may be truncated away safely.\n' > "$home/data/captain.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  lock_line=$(printf '%s\n' "$out" | grep -n '^LOCK$' | head -1 | cut -d: -f1)
  boot_line=$(printf '%s\n' "$out" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  wake_line=$(printf '%s\n' "$out" | grep -n '^WAKE QUEUE$' | head -1 | cut -d: -f1)
  read_once_line=$(printf '%s\n' "$out" | grep -n '^READ-ONCE CONTRACT$' | head -1 | cut -d: -f1)
  context_line=$(printf '%s\n' "$out" | grep -n '^CONTEXT$' | head -1 | cut -d: -f1)
  fleet_line=$(printf '%s\n' "$out" | grep -n '^FLEET STATE$' | head -1 | cut -d: -f1)
  next_line=$(printf '%s\n' "$out" | grep -n '^NEXT STEP$' | head -1 | cut -d: -f1)
  inventory_line=$(printf '%s\n' "$out" | grep -n '^--- task-a ---$' | head -1 | cut -d: -f1)

  if [ -z "$lock_line" ] || [ -z "$boot_line" ] || [ -z "$wake_line" ] \
    || [ -z "$read_once_line" ] || [ -z "$context_line" ] || [ -z "$fleet_line" ] \
    || [ -z "$next_line" ] || [ -z "$inventory_line" ]; then
    fail "one or more section headers missing from digest: $out"
  fi

  # The safety preamble's order is unchanged: mutation authority, then
  # diagnostics, then this turn's work queue, before anything bulky is read.
  [ "$lock_line" -lt "$boot_line" ] || fail "LOCK did not precede BOOTSTRAP"
  [ "$boot_line" -lt "$wake_line" ] || fail "BOOTSTRAP did not precede WAKE QUEUE"
  [ "$wake_line" -lt "$read_once_line" ] || fail "WAKE QUEUE did not precede the read-once contract"

  [ "$read_once_line" -lt "$fleet_line" ] || fail "the read-once contract did not precede FLEET STATE"
  [ "$fleet_line" -lt "$context_line" ] || fail "FLEET STATE did not precede CONTEXT"
  [ "$context_line" -lt "$next_line" ] || fail "CONTEXT did not precede NEXT STEP"

  # The live-task inventory - the record recovery actually depends on - must sit
  # ahead of the curated memory a truncated tail is allowed to take.
  [ "$inventory_line" -lt "$context_line" ] \
    || fail "the live-task inventory was buried behind the curated memory files"
  assert_contains "$out" "Captain memory that may be truncated away safely." \
    "the ordering fixture did not actually print a memory file"

  missing_line=$(printf '%s\n' "$out" | grep -n 'MISSING: node' | head -1 | cut -d: -f1)
  [ -n "$missing_line" ] || fail "MISSING diagnostic did not appear at all"
  [ "$missing_line" -lt "$fleet_line" ] || fail "actionable MISSING diagnostic was buried after the bulk fleet-state digest"

  pass "digest sections are ordered safety-preamble first, live fleet state before curated memory"
}

# The contract has to survive tail truncation and stay honest once it precedes
# the sections it governs, so it carries the truncated-stage escape itself.
test_read_once_contract_is_stated_once_before_its_subject() {
  local rec root home fakebin out contract_count
  rec=$(new_world read-once)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "Do NOT re-read any of them after reading this digest" \
    "the read-once contract lost its core instruction"
  assert_contains "$out" "STARTUP TRUNCATED banner named the stage that would have printed it" \
    "the read-once contract does not void itself for a stage that never ran"
  assert_contains "$out" "The READ-ONCE CONTRACT" \
    "the closing reminder does not point back at the contract"

  contract_count=$(printf '%s\n' "$out" | grep -c 'Do NOT re-read any of them')
  [ "$contract_count" -eq 1 ] \
    || fail "the read-once contract is stated $contract_count times instead of once: $out"

  pass "the read-once contract is stated once, ahead of the sources it governs"
}

test_herdr_backend_diagnostics_follow_real_session_start() {
  local mode rec root home fakebin mask out
  for mode in configured autodetected; do
    rec=$(new_world "herdr-$mode")
    IFS='|' read -r root home fakebin <<EOF
$rec
EOF
    make_fake_toolchain "$fakebin"
    make_fake_ps_claude "$fakebin"
    rm -f "$fakebin/tmux"
    fm_fake_exit0 "$fakebin" herdr jq
    printf '%s\n' manual > "$home/config/backlog-backend"
    mask="$home/mask-tmux.bash"
    cat > "$mask" <<'SH'
command() {
  if [ "${1:-}" = -v ] && [ "${2:-}" = tmux ]; then
    return 1
  fi
  builtin command "$@"
}
SH
    if [ "$mode" = configured ]; then
      printf '%s\n' herdr > "$home/config/backend"
      out=$(TMUX='' HERDR_ENV='' BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_not_contains "$out" "NOTICE: auto-detected herdr runtime" \
        "an explicit Herdr home should not be reported as auto-detected"
    else
      out=$(TMUX='' HERDR_ENV=1 BASH_ENV="$mask" run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
      assert_contains "$out" "NOTICE: auto-detected herdr runtime (HERDR_ENV=1)" \
        "session start did not preserve the Herdr runtime auto-detection fallback"
    fi
    assert_contains "$out" "SESSION START - $home" "the real session-start path did not run in the throwaway home"
    assert_not_contains "$out" "MISSING: tmux" "Herdr session start falsely required masked tmux"
    assert_not_contains "$out" "MISSING: herdr" "Herdr session start missed its available session CLI"
    assert_not_contains "$out" "MISSING: jq" "Herdr session start missed its available JSON dependency"
    assert_not_contains "$out" "MISSING: treehouse" "Herdr session start missed its available worktree provider"
  done
  pass "session start: configured and auto-detected Herdr homes never require tmux"
}

# --- status tail bounding -----------------------------------------------------

test_status_tail_bounding() {
  local rec root home fakebin out
  rec=$(new_world status-tail)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-a.meta"
  printf 'working: step 1\nworking: step 2\nworking: step 3\nworking: step 4\nworking: step 5\nworking: step 6\nworking: step 7\n' \
    > "$home/state/task-a.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "status: working: step 7" "default status tail missing the most recent line"
  assert_not_contains "$out" "working: step 6" "default status tail (1 line) leaked an older line"
  assert_contains "$out" "fetch: older lines with tail -n 20 $home/state/<id>.status" \
    "digest did not print the command that reads older status lines"
  assert_contains "$out" "the last line of every" "read-once contract does not distinguish the bounded status lines"

  out=$(FM_SESSION_START_STATUS_TAIL=2 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "status: working: step 7" "FM_SESSION_START_STATUS_TAIL=2 tail missing the most recent line"
  assert_contains "$out" "status: working: step 6" "FM_SESSION_START_STATUS_TAIL=2 tail missing its second line"
  assert_not_contains "$out" "working: step 5" "FM_SESSION_START_STATUS_TAIL=2 did not bound the tail to 2 lines"

  pass "status tail is bounded to the configured line count, with the older-line fetch command always printed"
}

# A crewmate writes its own status lines, so nothing upstream bounds their
# length: an observed one ran 865 characters. The tail is a wake-EVENT view
# whose full log path is printed beside it, so a long line is cut, marked, and
# left recoverable rather than allowed to scale the digest with fleet load.
test_status_tail_line_cap() {
  local rec root home fakebin out lede longest capped tail_section
  rec=$(new_world status-line-cap)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  lede='needs-decision: [key=cap] pick the rendering strategy'
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-cap.meta"
  {
    printf '%s' "$lede"
    awk 'BEGIN { while (i++ < 400) printf " padding" }'
    printf '\n'
    printf 'working: short line kept whole\n'
  } > "$home/state/task-cap.status"

  out=$(FM_SESSION_START_STATUS_TAIL=2 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "$lede" "the cap discarded the lede that carries the state word and decision key"
  assert_contains "$out" " [truncated]" "an over-long status line was not marked as truncated"
  assert_contains "$out" "working: short line kept whole" "the cap mangled a status line already under it"
  assert_contains "$out" "each capped at 220 characters" "the status tail header does not disclose its per-line cap"
  assert_contains "$out" "tail -n 20 $home/state/<id>.status" "a capped tail dropped the command that recovers the rest"

  # Nothing the tail emits may exceed the cap, and the padded line really was
  # long enough to exercise it.
  tail_section=$(printf '%s\n' "$out" | sed -n 's/^status: //p')
  longest=$(printf '%s\n' "$tail_section" | awk '{ if (length($0) > max) max = length($0) } END { print max + 0 }')
  [ "$longest" -le 220 ] || fail "a status tail line ran $longest characters past the 220-character cap"
  capped=$(printf '%s\n' "$tail_section" | grep -c ' \[truncated\]$')
  [ "$capped" -eq 1 ] || fail "expected exactly one truncated tail line, got $capped: $tail_section"

  pass "status tail lines are capped with a truncation marker while the full log stays reachable"
}

test_orphan_status_logs_are_printed() {
  local rec root home fakebin out matched_count orphan_count
  rec=$(new_world orphan-status)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  printf 'kind=ship\n' > "$home/state/task-a.meta"
  printf 'matched: surfaced once\n' > "$home/state/task-a.status"
  printf 'orphan: step 1\norphan: step 2\norphan: step 3\norphan: step 4\norphan: step 5\norphan: step 6\n' \
    > "$home/state/task-orphan.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "Orphan status logs (state/*.status without matching .meta)" "digest did not label orphan status logs"
  assert_contains "$out" "--- task-orphan ---" "digest did not print the orphan status id"
  assert_contains "$out" "status: orphan: step 6" "orphan status tail missing the newest line"
  assert_not_contains "$out" "orphan: step 5" "orphan status tail was not bounded"
  assert_contains "$out" "tail -n 20 $home/state/<id>.status" "orphan status tail did not print the older-line fetch command"

  matched_count=$(printf '%s\n' "$out" | grep -F -c 'matched: surfaced once')
  orphan_count=$(printf '%s\n' "$out" | grep -F -c 'orphan: step 6')
  [ "$matched_count" -eq 1 ] || fail "matched status log was printed $matched_count times: $out"
  [ "$orphan_count" -eq 1 ] || fail "orphan status log was printed $orphan_count times: $out"

  pass "orphan status logs are printed once with bounded tails"
}

# Per task the digest prints the fields recovery reads first and leaves every
# other meta field one printed command away. A task whose worker last reported
# done, paused, or captain-held is waiting, and prints as one line instead.
test_work_under_way_prints_recovery_fields_and_fetches_the_rest() {
  local rec root home fakebin out block waiting
  rec=$(new_world work-under-way)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live"

  {
    printf 'window=fm-sess:dead\nendpoint_task_id=task-w\nworktree=%s/pool/3/proj\n' "$home"
    printf 'project=%s/projects/proj\nharness=claude\nkind=ship\nmode=no-mistakes\nyolo=off\n' "$home"
    printf 'tasktmp=/tmp/fm-task-w\nmodel=claude-opus-5-5\neffort=high\nbusy_gen=BUSY-GEN-FIELD\n'
    printf 'lease_holder=LEASE-HOLDER-FIELD\npr=https://example.invalid/o/r/pull/7\npr_head=PR-HEAD-FIELD\n'
  } > "$home/state/task-w.meta"
  printf 'working: started\nworking: implementing\n' > "$home/state/task-w.status"
  printf 'kind=scout\n' > "$home/state/task-nowin.meta"
  printf 'window=fm-sess:live\nkind=ship\n' > "$home/state/task-live.meta"
  # Waiting: done with a firstmate memo after it, which the classification reads
  # past and the line still shows; and a paused worker whose endpoint is alive.
  printf 'window=fm-sess:dead\nkind=ship\nmode=direct-PR\nyolo=on\npr=https://example.invalid/o/r/pull/9\nworktree=%s/pool/4/proj\n' \
    "$home" > "$home/state/task-merge.meta"
  printf 'working: started\ndone: PR https://example.invalid/o/r/pull/9\nnote: firstmate: rechecked: PR 9 unchanged; waits on the captain\n' \
    > "$home/state/task-merge.status"
  printf 'window=fm-sess:live\nkind=scout\nworktree=%s/pool/5/proj\n' "$home" > "$home/state/task-wait.meta"
  printf 'paused: waiting on the upstream release\n' > "$home/state/task-wait.status"
  # Not waiting: an open decision stays a block even with a memo after it.
  printf 'window=fm-sess:dead\nkind=ship\nworktree=%s/pool/6/proj\n' "$home" > "$home/state/task-ask.meta"
  printf 'needs-decision: which shape\nnote: firstmate: asked the captain\n' > "$home/state/task-ask.status"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  block=$(printf '%s\n' "$out" | awk '/^--- task-w ---$/ { on = 1; next } on && /^$/ { exit } on')

  assert_contains "$block" "kind=ship mode=no-mistakes yolo=off pr=https://example.invalid/o/r/pull/7" \
    "the task block dropped its kind, mode, yolo, or PR"
  assert_contains "$block" "worktree=$home/pool/3/proj" "the task block dropped where its work lives"
  assert_contains "$block" "endpoint: dead (backend=tmux window=fm-sess:dead)" "the task block dropped its endpoint presence"
  assert_contains "$block" "status: working: implementing" "the task block dropped its last status line"
  assert_not_contains "$out" "BUSY-GEN-FIELD" "a meta field recovery does not read first leaked into the digest"
  assert_not_contains "$out" "LEASE-HOLDER-FIELD" "a meta field recovery does not read first leaked into the digest"
  assert_not_contains "$out" "PR-HEAD-FIELD" "a meta field recovery does not read first leaked into the digest"
  assert_contains "$out" "every meta field with cat $home/state/<id>.meta" \
    "the work section did not print the command that reads every meta field"
  assert_contains "$out" "current state with bin/fm-crew-state.sh <id>" \
    "the work section did not point at the current-state owner"
  block=$(printf '%s\n' "$out" | awk '/^--- task-nowin ---$/ { on = 1; next } on && /^$/ { exit } on')
  assert_contains "$block" "kind=scout" "a sparse meta lost its kind"
  assert_contains "$block" "endpoint: unknown (no window recorded)" "a meta with no window was not flagged for recovery"
  assert_contains "$block" "status: (no status file yet)" "a task with no status log was not disclosed"
  assert_contains "$out" "endpoint: alive (backend=tmux window=fm-sess:live)" "the live task's endpoint was not read as alive"
  block=$(printf '%s\n' "$out" | awk '/^--- task-ask ---$/ { on = 1; next } on && /^$/ { exit } on')
  assert_contains "$block" "worktree=$home/pool/6/proj" "a task with an open decision lost its block behind a memo"

  waiting=$(printf '%s\n' "$out" | awk '/^Waiting [(]/ { on = 1; next } on && /^$/ { exit } on')
  assert_contains "$waiting" "- task-merge: kind=ship mode=direct-PR yolo=on pr=https://example.invalid/o/r/pull/9; endpoint dead; note: firstmate: rechecked: PR 9 unchanged; waits on the captain" \
    "a task whose worker reported done was not one line with its PR, endpoint, and last status"
  assert_contains "$waiting" "- task-wait: kind=scout; endpoint alive; paused: waiting on the upstream release" \
    "a paused task was not one line with its endpoint and last status"
  assert_contains "$waiting" "the rest of its block: cat $home/state/<id>.meta" \
    "the waiting lines did not point at the command that reads their worktree"
  assert_not_contains "$out" "--- task-merge ---" "a waiting task still printed a block"
  assert_not_contains "$out" "--- task-wait ---" "a waiting task still printed a block"
  assert_not_contains "$out" "$home/pool/4/proj" "a waiting task's line carried its worktree"
  assert_not_contains "$waiting" "task-w:" "a working task was listed as waiting"
  assert_not_contains "$waiting" "task-ask" "a task with an open decision was listed as waiting"

  pass "work under way prints the recovery fields per task, one line per waiting task, and the commands that fetch the rest"
}

# The registry prints one line per project: the entry's name and posture as
# written, the first clause of its description, and its short sub lines.
test_context_projects_one_line_per_project() {
  local rec root home fakebin out section
  rec=$(new_world projects-compact)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  cat > "$home/data/projects.md" <<'EOF'
# Fleet project registry (firstmate-private)

- alpha [direct-PR +yolo] - A local board that firstmate drives; FIRST-CLAUSE-TAIL standalone tool. (added 2026-01-01)
  sub widget | Widget | feat/widget
- beta [no-mistakes +captain-merge] - A review console (local web UI): BETA-PROSE orders a diff.
- gamma - a legacy entry. GAMMA-PROSE (added 2026-02-02)
EOF

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  section=$(printf '%s\n' "$out" | awk '/^data\/projects\.md$/ { on = 1; next } on && /^data\// { exit } on')

  assert_contains "$section" "- alpha [direct-PR +yolo] - A local board that firstmate drives" \
    "a project line lost its name, posture, or first clause"
  assert_contains "$section" "  sub widget | Widget | feat/widget" "a project's sub routing line was dropped"
  assert_contains "$section" "- beta [no-mistakes +captain-merge] - A review console (local web UI)" \
    "a project's posture flags were not kept as written"
  assert_contains "$section" "- gamma - a legacy entry" "a project without a posture bracket was dropped"
  assert_not_contains "$section" "FIRST-CLAUSE-TAIL" "a project line printed past its first clause"
  assert_not_contains "$section" "BETA-PROSE" "a project line printed past its first clause"
  assert_not_contains "$section" "GAMMA-PROSE" "a project line printed past its first clause"
  assert_contains "$section" "full registry prose: cat $home/data/projects.md" \
    "the registry section did not print the command that reads the full file"
  assert_contains "$section" "(1 other line(s) omitted)" "the registry section did not count the lines it left out"

  pass "the project registry prints one line per project with a fetch command for the full prose"
}

# The digest is read whole into the first turn and again after every
# compaction, so its size on a busy home is a guarantee, not an accident. The
# fixture (tests/session-start-fixture.sh) is shaped like a busy real home, with
# memory sized to config/startup-memory-budget's default, the state /stow is
# required to keep. The token bound is checked through bytes at 2.5 bytes per
# token, below the 2.58 measured for this fixture's digest; the opt-in replay
# guard measures real tokens. docs/verification/supervision.md records both.
test_digest_stays_bounded_on_a_busy_fixture_home() {
  local rec root home fakebin out tool bytes memory_bytes rest file last id
  for tool in node tasks-axi; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      printf '# skip - busy-fixture digest bound: %s is not installed, so the real tasks-axi projection cannot run\n' "$tool"
      return 0
    fi
  done
  rec=$(new_world busy-fixture)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  rm -f "$fakebin/node"
  ln -s "$(command -v node)" "$fakebin/node"
  ln -s "$(command -v tasks-axi)" "$fakebin/tasks-axi"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "no-such:window"
  FM_SSFIX_MEMORY=budget fm_ssfix_build "$ROOT" "$home" || fail "the busy fixture home could not be built"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # Nothing the first turn needs is lost.
  assert_contains "$out" "lock acquired" "the busy digest lost its lock result"
  assert_contains "$out" "WAKE_ACK_REQUIRED:" "the busy digest lost its wake queue acknowledgement"
  assert_contains "$out" "harbor-flight-f1	needs-decision: [key=harbor-flight-f1-gate]" "the busy digest lost a queued wake"
  assert_contains "$out" "OPEN DECISIONS" "the busy digest lost its open decisions"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "the busy digest lost its supervision block"
  assert_contains "$out" "bounded backlog projection (tasks-axi;" "the busy digest did not use the real tasks-axi projection"
  assert_contains "$out" "in_flight[20]{" "the busy digest did not list every in-flight row"
  assert_contains "$out" "decisions_waiting[18]{" "the busy digest did not list every live captain decision"
  assert_contains "$out" "lapsed: 20 (20 queued, 0 in flight)" "the busy digest did not count every lapsed captain hold"
  assert_contains "$out" "held_other[74] (parked 69, external 1, time-gated 4;" "the busy digest did not count the other held rows"
  assert_contains "$out" "blocked[8]{" "the busy digest did not list every blocked row"
  assert_contains "$out" "(1 more queued - bin/fm-ready.sh" "the busy digest did not bound the ready rows"
  [ "$(printf '%s\n' "$out" | grep -c -e '^endpoint: dead ' -e '^- [^ ]*: .*; endpoint dead; ')" -eq 32 ] \
    || fail "the busy digest did not report every one of the 32 task endpoints"
  for file in captain.md learnings.md; do
    last=$(tail -n 1 "$home/data/$file")
    assert_contains "$out" "$last" "the busy digest did not print data/$file in full"
  done
  assert_not_contains "$out" "(hold: " "the busy digest printed a raw backlog hold reason"
  id=$(grep -m1 '^  ' "$home/data/backlog.md")
  assert_not_contains "$out" "$id" "the busy digest printed a backlog body line"

  bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  memory_bytes=$(cat "$home/data/captain.md" "$home/data/learnings.md" | LC_ALL=C wc -c | tr -d ' ')
  rest=$((bytes - memory_bytes))
  printf '# busy-fixture digest: %s bytes, %s of them memory files, %s everything else\n' "$bytes" "$memory_bytes" "$rest"
  [ "$bytes" -le 62500 ] || fail "the busy digest ran $bytes bytes, past 62500 (25k tokens at 2.5 bytes per token)"
  [ "$rest" -le 42000 ] || fail "the busy digest's non-memory part ran $rest bytes, past 42000 (about 16.8k tokens)"

  pass "the digest of a busy home with budget-sized memory stays under 25k tokens and keeps what the first turn needs"
}

# A re-emit as the run wrapper delivers it, on a fixture home whose lock this
# test process holds: <home> <root> <fakebin> [fm-session-start.sh args...].
run_busy_reemit() {
  local home=$1 root=$2 fakebin=$3
  shift 3
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    "$SESSION_START" --reemit "$@"
}

# After a compaction the re-emit is the one copy of the digest the model gets
# back, and Claude Code delivers a hook output over its inline limit as a saved
# file plus a short preview. So the re-emit reprints only what the turn after a
# compaction acts on, puts the instruction to read all of it in its first
# lines, and leaves every other source as one line with its fetch command. The
# fixture's uncurated memory is the realistic worst case for its size.
test_reemit_stays_lean_on_a_busy_fixture_home() {
  local rec root home fakebin out out_absent bytes captain_bytes rest file label learned n shown expected cmd listed
  rec=$(new_world busy-reemit)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "no-such:window"
  fm_ssfix_build "$ROOT" "$home" || fail "the busy fixture home could not be built"
  printf 'note: the captain chose the coastal route\n' >> "$home/state/harbor-flight-f1.status"
  printf 'done: a task whose meta is already gone\n' > "$home/state/stray-o00.status"
  printf '# Shared\n\n- shared preference: keep replies short\n' > "$home/data/captain-shared.md"
  : > "$home/data/secondmates.md"

  out=$(run_busy_reemit "$home" "$root" "$fakebin" --source compact)

  # The instruction to read all of it survives a 2 KB preview.
  printf '%s\n' "$out" | head -c 2048 | grep -q 'READ ALL OF THIS RE-EMIT BEFORE ACTING' \
    || fail "the re-emit's first 2 KB do not tell the model to read all of it"
  printf '%s\n' "$out" | head -c 2048 | grep -q 'read that whole file first' \
    || fail "the re-emit's first 2 KB do not say to read the saved file when only a preview arrived"

  # Everything the turn after a compaction acts on is still printed whole.
  assert_contains "$out" "lock acquired" "the re-emit lost its lock result"
  assert_contains "$out" "WAKE_ACK_REQUIRED:" "the re-emit lost its wake queue acknowledgement"
  assert_contains "$out" "harbor-flight-f1	needs-decision: [key=harbor-flight-f1-gate]" "the re-emit lost a queued wake"
  assert_contains "$out" "OPEN DECISIONS" "the re-emit lost its open decisions"
  assert_contains "$out" "UNREAD STATUS" "the re-emit lost its unread status"
  assert_contains "$out" "harbor-flight-f1 note: the captain chose the coastal route" "the re-emit lost an unread status line"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "the re-emit lost its supervision block"
  assert_contains "$out" "$(tail -n 1 "$home/data/captain.md")" "the re-emit did not print data/captain.md in full"
  assert_contains "$out" "shared preference: keep replies short" "the re-emit did not print data/captain-shared.md"
  assert_contains "$out" "NETWORK CHECKS" "the re-emit lost its network checks"
  assert_contains "$out" "NEXT STEP" "the re-emit lost its closing reminder"

  # What a compaction leaves unchanged is one line with its exact command.
  assert_contains "$out" "work under way: 32 task(s) recorded in $home/state/*.meta, plus 1 status log(s) without a meta: stray-o00" \
    "the re-emit did not count the recorded work and name the status log without a meta"
  assert_contains "$out" "FM_HOME=$home $ROOT/bin/fm-bearings-snapshot.sh" "the re-emit did not point at the fleet and backlog"
  assert_contains "$out" "FM_HOME=$home $ROOT/bin/fm-crew-state.sh <id>" "the re-emit did not point at a task's current state"
  assert_contains "$out" "FM_HOME=$home $ROOT/bin/fm-ready.sh" "the re-emit did not point at the dispatchable set"
  assert_contains "$out" "cat $home/state/<id>.meta; tail -n 20 $home/state/<id>.status" \
    "the re-emit did not point at a task's record and wake events"
  for file in projects.md learnings.md; do
    label="data/$file: $(LC_ALL=C wc -c < "$home/data/$file" | tr -d ' ') bytes - cat $home/data/$file"
    assert_contains "$out" "$label" "the re-emit did not point at data/$file with its size and command"
  done
  assert_contains "$out" "data/secondmates.md: (present, empty)" "the re-emit lost an empty file's marker"

  # Past ten status logs without a meta the line names the first ten, counts the
  # rest, and prints a command that lists every one of them.
  for n in $(seq 1 11); do
    printf 'done: another task whose meta is gone\n' > "$home/state/stray-o$(printf '%02d' "$n").status"
  done
  shown=$(for n in $(seq 0 9); do printf ' stray-o%02d' "$n"; done)
  expected=$(for n in $(seq 0 11); do printf 'stray-o%02d\n' "$n"; done)
  learned=$(tail -n 1 "$home/data/learnings.md")
  rm -f "$home/data/learnings.md"
  out_absent=$(run_busy_reemit "$home" "$root" "$fakebin" --source compact)
  assert_contains "$out_absent" "data/learnings.md: ABSENT" "the re-emit lost an absent file's marker"
  assert_contains "$out_absent" "plus 12 status log(s) without a meta:$shown (2 more; list all: " \
    "the re-emit did not bound the status logs without a meta and disclose the rest"
  cmd=$(printf '%s\n' "$out_absent" | sed -n 's/^work under way: .*(2 more; list all: \(.*\))$/\1/p')
  [ -n "$cmd" ] || fail "the re-emit printed no command that lists the status logs without a meta"
  listed=$(bash -c "$cmd")
  [ "$listed" = "$expected" ] || fail "the printed listing command did not list exactly the status logs without a meta: $listed"

  # And none of it is reprinted.
  assert_not_contains "$out" "bounded backlog projection" "the re-emit reprinted the backlog projection"
  assert_not_contains "$out" "in_flight[" "the re-emit reprinted backlog rows"
  printf '%s\n' "$out" | grep -q '^endpoint: ' && fail "the re-emit probed task endpoints"
  printf '%s\n' "$out" | grep -q '^--- harbor-flight-f1 ---$' && fail "the re-emit reprinted the per-task inventory"
  assert_not_contains "$out" "$(tail -n 1 "$home/data/projects.md")" "the re-emit reprinted data/projects.md"
  assert_not_contains "$out" "$learned" "the re-emit reprinted data/learnings.md"

  bytes=$(printf '%s\n' "$out" | LC_ALL=C wc -c | tr -d ' ')
  captain_bytes=$(cat "$home/data/captain.md" "$home/data/captain-shared.md" | LC_ALL=C wc -c | tr -d ' ')
  rest=$((bytes - captain_bytes))
  printf '# busy-fixture re-emit: %s bytes, %s of them captain preferences, %s everything else\n' "$bytes" "$captain_bytes" "$rest"
  [ "$rest" -le 14000 ] || fail "the re-emit's part outside the captain's preferences ran $rest bytes, past 14000"

  pass "the re-emit after a compaction reprints only what the next turn acts on and says to read all of it"
}

# A /clear keeps no conversation summary, so its re-emit is the model's only
# picture of the fleet: it reprints the full FLEET STATE and CONTEXT sections as
# startup does, keeps the read-all instruction in its first 2 KB, and prints
# none of the compaction form's one-line pointers.
test_clear_reemit_reprints_the_full_fleet_and_context() {
  local rec root home fakebin out row
  rec=$(new_world busy-clear-reemit)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "no-such:window"
  fm_ssfix_build "$ROOT" "$home" || fail "the busy fixture home could not be built"
  printf 'done: a task whose meta is already gone\n' > "$home/state/stray-o00.status"

  out=$(run_busy_reemit "$home" "$root" "$fakebin" --source clear)

  printf '%s\n' "$out" | head -c 2048 | grep -q 'READ ALL OF THIS RE-EMIT BEFORE ACTING' \
    || fail "the /clear re-emit's first 2 KB do not tell the model to read all of it"
  printf '%s\n' "$out" | head -c 2048 | grep -q 'read that whole file first' \
    || fail "the /clear re-emit's first 2 KB do not say to read the saved file when only a preview arrived"
  assert_contains "$out" "SESSION START (CONTEXT RE-EMIT) - $home" "the /clear re-emit did not label itself"
  assert_contains "$out" "WAKE_ACK_REQUIRED:" "the /clear re-emit lost its wake queue acknowledgement"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "the /clear re-emit lost its supervision block"
  assert_contains "$out" "Everything below is printed for this session start" "the /clear re-emit did not carry the startup read-once contract"

  # The full fleet inventory: the backlog projection, every task's recovery
  # block with its endpoint line, and the status log without a meta.
  row=$(sed -n 's/^- \[ \] \([^ ]*\) - .*blocked-by: .*/\1/p' "$home/data/backlog.md" | head -n 1)
  [ -n "$row" ] && [ ! -e "$home/state/$row.meta" ] || fail "the fixture backlog has no blocked row without a task record"
  assert_contains "$out" "$row" "the /clear re-emit did not print the backlog projection"
  printf '%s\n' "$out" | grep -q '^--- harbor-flight-f1 ---$' || fail "the /clear re-emit did not print the per-task inventory"
  [ "$(printf '%s\n' "$out" | grep -c -e '^endpoint: dead ' -e '^- [^ ]*: .*; endpoint dead; ')" -eq 32 ] \
    || fail "the /clear re-emit did not report every one of the 32 task endpoints"
  printf '%s\n' "$out" | grep -q '^--- stray-o00 ---$' || fail "the /clear re-emit did not print the status log without a meta"
  assert_contains "$out" "done: a task whose meta is already gone" "the /clear re-emit did not print that log's last line"

  # The full context: the project registry listing and data/learnings.md whole.
  assert_contains "$out" "(one line per project: name, posture, first clause of the description; full registry prose: cat $home/data/projects.md)" \
    "the /clear re-emit did not print the project registry listing"
  assert_contains "$out" "$(grep -m1 '^- ' "$home/data/projects.md" | sed 's/ - .*//')" "the /clear re-emit did not list a registered project"
  assert_contains "$out" "$(sed -n '4p' "$home/data/learnings.md")" "the /clear re-emit did not print data/learnings.md"
  assert_contains "$out" "$(tail -n 1 "$home/data/learnings.md")" "the /clear re-emit did not print data/learnings.md in full"
  assert_contains "$out" "$(tail -n 1 "$home/data/captain.md")" "the /clear re-emit did not print data/captain.md in full"

  # None of the compaction form's pointers.
  assert_not_contains "$out" "work under way: " "the /clear re-emit printed the compaction form's task count"
  assert_not_contains "$out" "fm-bearings-snapshot.sh" "the /clear re-emit pointed at the fleet snapshot instead of printing the fleet"
  assert_not_contains "$out" "Not reprinted after a compaction" "the /clear re-emit left a source as a pointer"
  assert_not_contains "$out" "bytes - cat $home/data/" "the /clear re-emit left a context file as a one-line pointer"
  assert_not_contains "$out" "What a compaction leaves unchanged" "the /clear re-emit's banner described the compaction form"

  pass "the re-emit after a /clear reprints the full fleet inventory and context and keeps the read-all instruction first"
}

# --- session-start secondmate recovery boundary -----------------------------

test_session_start_relaunches_missing_pi_secondmate() {
  local rec root home fakebin mate log spawned out first_calls second_calls
  rec=$(prepare_session_start_secondmate secondmate-missing-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing)

  # The relaunch now runs off the blocking path, so the digest's own liveness
  # read may legitimately still show the pre-relaunch endpoint. What must NOT
  # happen is silence: the section names the relaunch as either done or not yet
  # confirmed.
  assert_contains "$out" "NETWORK CHECKS" "the digest lost its deferred network-check section"
  assert_contains "$out" "dead-secondmate relaunch" \
    "the digest never accounted for the dead-secondmate relaunch"

  wait_for_network_stage "$home" "$root" \
    || fail "the deferred network stage never published: $(network_stage_report "$home" "$root")"

  assert_not_contains "$(network_stage_report "$home" "$root")" "SECONDMATE_LIVENESS:" \
    "successful missing-window recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "new-window" "the deferred stage did not relaunch the missing Pi secondmate"
  assert_not_contains "$(cat "$log")" "kill-window" "the deferred stage tried to kill an already-absent window"
  assert_grep 'harness=pi' "$home/state/$SESSION_START_SECOND_MATE_ID.meta" \
    "the real respawn path did not preserve the Pi harness: $(cat "$home/state/$SESSION_START_SECOND_MATE_ID.meta")"

  first_calls=$(grep -c 'new-window' "$log" || true)
  rm -f "$home/state/.lock"
  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" \
    || fail "the second pass's deferred network stage never published"
  second_calls=$(grep -c 'new-window' "$log" || true)
  [ "$first_calls" -eq 1 ] && [ "$second_calls" -eq 1 ] \
    || fail "a second session-start pass duplicated the relaunched Pi secondmate: $(cat "$log")"
  pass "session start: an absent recorded tmux window relaunches its Pi secondmate exactly once, off the blocking path"
}

# The relaunch is the sharpest deferral: it mutates the very endpoint record the
# digest printed moments earlier. Silence would leave that stale record looking
# authoritative, so the deferred pass reports it whether or not verbose facts are
# on, and the report says the digest's records are now behind.
test_deferred_relaunch_is_always_reported() {
  local rec root home fakebin mate log spawned report
  rec=$(prepare_session_start_secondmate secondmate-relaunch-reported)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  report=$(network_stage_report "$home" "$root")
  assert_contains "$report" "secondmate $SESSION_START_SECOND_MATE_ID relaunched" \
    "a relaunch performed after the digest was composed went unreported"
  assert_contains "$report" "re-read any record" \
    "the report did not tell the reader the digest's records are now behind"
  pass "session start: a deferred relaunch is always reported, so the digest's stale endpoint record cannot stand"
}

test_session_start_preserves_ambiguous_pi_process() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-ambiguous-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" ambiguous)
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  assert_contains "$(network_stage_report "$home" "$root")" \
    "SECONDMATE_LIVENESS: secondmate $SESSION_START_SECOND_MATE_ID: skipped: existing endpoint has ambiguous agent process (backend=tmux)" \
    "session start did not distinguish an existing Pi-shaped process from a missing window"
  [ ! -s "$log" ] || fail "session start touched an ambiguous existing Pi process: $(cat "$log")"
  assert_contains "$out" "endpoint: alive (backend=tmux window=firstmate:fm-$SESSION_START_SECOND_MATE_ID)" \
    "the later fleet read should still see the ambiguous endpoint"
  pass "session start: an existing ambiguous Pi process prevents duplicate recovery"
}

test_session_start_preserves_transiently_unreadable_tmux() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-unreadable-pi)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" unreadable)
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  assert_contains "$(network_stage_report "$home" "$root")" \
    "SECONDMATE_LIVENESS: secondmate $SESSION_START_SECOND_MATE_ID: skipped: endpoint probe unreadable (backend=tmux)" \
    "session start did not distinguish transient unreadability from absence"
  [ ! -s "$log" ] || fail "session start touched a transiently unreadable target: $(cat "$log")"
  assert_contains "$out" "endpoint: dead (backend=tmux window=firstmate:fm-$SESSION_START_SECOND_MATE_ID)" \
    "the later cheap presence read should preserve the visible offline symptom"
  pass "session start: transient tmux unreadability never licenses a relaunch"
}

test_session_start_preserves_proven_bare_shell_recovery() {
  local rec root home fakebin mate log spawned out
  rec=$(prepare_session_start_secondmate secondmate-bare-shell)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" shell >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful bare-shell recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "kill-window -t =firstmate:=fm-$SESSION_START_SECOND_MATE_ID" \
    "the proven bare-shell path did not remove its existing dead endpoint"
  assert_contains "$(cat "$log")" "new-window" "the proven bare-shell path did not relaunch"
  pass "session start: the proven bare-shell recovery path remains intact"
}

test_session_start_relaunches_herdr_husk_secondmate() {
  local rec root home fakebin mate log state out
  rec=$(prepare_session_start_herdr_secondmate secondmate-herdr-husk)
  IFS='|' read -r root home fakebin mate log state <<EOF
$rec
EOF

  run_session_start_herdr_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$state" >/dev/null
  wait_for_network_stage "$home" "$root" || fail "the deferred network stage never published"

  out=$(network_stage_report "$home" "$root")
  assert_not_contains "$out" "SECONDMATE_LIVENESS:" "successful Herdr husk recovery should stay non-actionable"
  assert_contains "$(cat "$log")" "pane close p-old" "session start did not close the confirmed Herdr husk"
  assert_contains "$(cat "$log")" "tab create" "session start did not relaunch the Herdr secondmate"
  assert_grep 'herdr_pane_id=p-new' "$home/state/$SESSION_START_HERDR_SECOND_MATE_ID.meta" \
    "the real respawn path did not record the replacement Herdr pane"
  pass "session start: a confirmed Herdr husk is closed and relaunched"
}

# --- endpoint liveness: tmux and herdr, live and dead ------------------------

test_endpoint_liveness_tmux() {
  local rec root home fakebin out
  rec=$(new_world liveness-tmux)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tmux "$fakebin" "fm-sess:live-window"

  printf 'window=fm-sess:live-window\nkind=ship\n' > "$home/state/task-live.meta"
  printf 'window=fm-sess:dead-window\nkind=ship\n' > "$home/state/task-dead.meta"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "endpoint: alive (backend=tmux window=fm-sess:live-window)" "live tmux endpoint not reported alive"
  assert_contains "$out" "endpoint: dead (backend=tmux window=fm-sess:dead-window)" "dead tmux endpoint not reported dead"

  pass "tmux endpoint liveness is reported per task: alive for a live window, dead for a gone one"
}

test_endpoint_liveness_herdr() {
  local rec root home fakebin out
  rec=$(new_world liveness-herdr)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_herdr "$fakebin" "p-live"

  printf 'window=sess:p-live\nkind=ship\nbackend=herdr\n' > "$home/state/task-live.meta"
  printf 'window=sess:p-dead\nkind=ship\nbackend=herdr\n' > "$home/state/task-dead.meta"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "endpoint: alive (backend=herdr window=sess:p-live)" "live herdr endpoint not reported alive"
  assert_contains "$out" "endpoint: dead (backend=herdr window=sess:p-dead)" "dead herdr endpoint not reported dead"

  pass "herdr endpoint liveness is reported per task: alive for a live pane, dead for a gone one"
}

# --- composition: real scripts run, not reimplemented ------------------------

test_composition_invokes_real_scripts() {
  local rec root home fakebin out
  rec=$(new_world composition)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  rm -f "$fakebin/node"

  printf 'needs-decision: pick a library\n' > "$home/state/task-z.status"
  append_wake "$home/state" signal task-z.status "needs-decision: pick a library"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # fm-lock.sh's own exact success text.
  assert_contains "$out" "lock acquired: harness pid" "fm-lock.sh's real output did not appear (composition, not reimplementation)"
  # fm-bootstrap.sh's own exact MISSING-tool line format.
  assert_contains "$out" "MISSING: node (install:" "fm-bootstrap.sh's real detect line did not appear verbatim"
  # fm-wake-drain.sh's real drained record (raw tab-separated queue line).
  assert_contains "$out" "$(printf 'signal\ttask-z.status\tneeds-decision: pick a library')" "fm-wake-drain.sh's real drained record did not appear"
  assert_contains "$out" "wake annotation: latest wake-EVENT observed at drain, not current state: task-z.status: needs-decision: pick a library" "fm-session-start.sh did not preserve the drain's separate annotation line"

  pass "fm-session-start.sh composes the real fm-lock.sh, fm-bootstrap.sh, and fm-wake-drain.sh output verbatim"
}

# --- deferred network stage -------------------------------------------------

# install_slow_gh <fakebin> <seconds>: one external-network call the digest used
# to make directly. Making it pathologically slow is how a test stands in for an
# unreachable host without touching one: if any part of the blocking path still
# waits on the network, the digest cannot finish before this does.
install_slow_gh() {
  local fakebin=$1 seconds=$2 finished_marker=${3:-}
  cat > "$fakebin/gh" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = --version ] && { printf '%s\n' 'gh version 2.99.0 (fake)'; exit 0; }
if [ "\${1:-}" = auth ]; then
  sleep $seconds
  [ -z '$finished_marker' ] || : > '$finished_marker'
  exit 1
fi
exit 0
SH
  chmod +x "$fakebin/gh"
}

# The headline guarantee: an unreachable host delays a reported CHECK, never the
# startup. The fake host hangs for 12s; the digest must be done long before that,
# must say so rather than implying the checks passed, and the sweeps must still
# run and land afterwards.
test_unreachable_network_never_blocks_the_digest() {
  local rec root home fakebin mate log spawned network_finished out started elapsed
  rec=$(prepare_session_start_secondmate secondmate-slow-network)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF
  network_finished="${root%/root}/network-finished"
  install_slow_gh "$fakebin" 12 "$network_finished"

  started=$(date +%s)
  out=$(run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing)
  elapsed=$(( $(date +%s) - started ))

  [ ! -e "$network_finished" ] \
    || fail "the digest waited for the 12s unreachable-host probe instead of returning from local state (${elapsed}s)"
  assert_contains "$out" "SESSION START" "the digest did not complete"
  assert_contains "$out" "IN PROGRESS - the deferred network checks have not finished yet." \
    "the digest did not disclose that its network checks were still running"
  assert_contains "$out" "NOT yet confirmed: GitHub authentication, dead-secondmate relaunch" \
    "the digest did not name the checks it has not confirmed"
  assert_not_contains "$out" "NEEDS_GH_AUTH" \
    "the digest reported a GitHub-auth verdict it could not yet have"

  # ... and the work itself still happens, off the blocking path.
  wait_for_network_stage "$home" "$root" 60 \
    || fail "the deferred stage never finished: $(network_stage_report "$home" "$root")"
  assert_contains "$(network_stage_report "$home" "$root")" "NEEDS_GH_AUTH" \
    "the deferred stage lost the GitHub-auth verdict it was deferring"
  assert_contains "$(cat "$log")" "new-window" \
    "the deferred stage lost the dead-secondmate relaunch"
  pass "session start: an unreachable host delays a reported check, not the digest"
}

# A result the digest could not print must still reach the agent by itself. The
# opposite half of the handshake - a printed result never ALSO queuing a wake -
# is asserted deterministically in tests/fm-startup-network.test.sh, where the
# claim can be set up directly instead of raced against digest composition.
test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it() {
  local rec root home fakebin mate log spawned queue
  rec=$(prepare_session_start_secondmate secondmate-wake-once)
  IFS='|' read -r root home fakebin mate log spawned <<EOF
$rec
EOF
  install_slow_gh "$fakebin" 8
  queue="$home/state/.wake-queue"

  run_session_start_secondmate "$root" "$home" "$fakebin" "$mate" "$log" "$spawned" missing >/dev/null
  wait_for_network_stage "$home" "$root" 60 || fail "the deferred stage never finished"
  wait_for_network_wake "$home" 60 || fail "the deferred stage never settled wake delivery"
  assert_grep 'check	startup-network' "$queue" \
    "a result the digest could not print never reached the agent: $(cat "$queue" 2>/dev/null)"
  pass "session start: a deferred result the digest outran still reaches the agent as a wake"
}

# A read-only session has no lock, so it neither owns the mutating sweeps nor has
# any action a GitHub-auth verdict would gate. It must say that plainly instead of
# quietly dropping the checks.
test_read_only_session_declares_skipped_network_checks() {
  local rec root home fakebin out
  rec=$(new_world network-read-only)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '999999\n' > "$home/state/.lock"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
case "$*" in
  *"-p 999999"*) printf 'claude\n'; exit 0 ;;
  *"comm="*|*"args="*) printf 'bash\n'; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/ps"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "READ-ONLY SESSION" "the read-only fixture did not actually refuse the lock"
  assert_contains "$out" "skipped (read-only session) - GitHub authentication" \
    "a read-only session did not declare its skipped network checks"
  assert_absent "$home/state/.startup-network.status" \
    "a read-only session started the deferred stage it has no authority for"
  pass "session start: a read-only session declares its skipped network checks rather than dropping them"
}

# The compatibility verdict costs three tasks-axi subprocesses and one session
# start needs it twice. The digest must pay for it once.
test_tasks_axi_compatibility_is_probed_once() {
  local rec root home fakebin log probes
  rec=$(new_world tasks-axi-once)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  log="$home/tasks-axi.log"
  printf '# Backlog\n\n## In flight\n\n## Queued\n' > "$home/data/backlog.md"

  FM_FAKE_TASKS_AXI_LOG="$log" run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null

  probes=$(grep -c -- '--version' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "tasks-axi was version-probed $probes times in one session start: $(cat "$log")"
  probes=$(grep -c -- 'update --help' "$log" || true)
  [ "$probes" -eq 1 ] \
    || fail "tasks-axi update --help ran $probes times in one session start: $(cat "$log")"
  assert_grep 'ready --file' "$log" "the backlog listing never ran, so the verdict was not actually reused"
  pass "session start: the tasks-axi compatibility verdict is computed once and reused"
}

# --- fleet-state digest: compact backlog rendering --------------------------

# A backlog whose Done section, held row, blocked row, and plain queued rows can
# each be told apart in the rendered digest. DONE-ROW-LINE and the *-BODY-LINE
# markers exist so a leak is unmistakable.
write_long_body_backlog() {
  local path=$1 i=1
  cat > "$path" <<'EOF'
# Backlog

## In flight
- [ ] compact-startup - Compact startup digest (repo: firstmate) (kind: ship) (since 2026-07-15) (hold: captain choice pending) (hold-kind: captain)
  OVERSIZED-BODY-LINE current startup leaks task note bodies into the session digest.
  Another long body line that should not be printed after the fix.

## Queued
- [ ] blocked-followup - Follow compact startup blocked-by: compact-startup - waits for implementation (repo: firstmate) (kind: scout) (since 2026-07-15)
  QUEUED-BODY-LINE this is another long multiline note.
- [ ] held-queued - Held queued work (repo: firstmate) (kind: ship) (hold: captain choice pending) (hold-kind: captain)
EOF
  while [ "$i" -le 25 ]; do
    printf -- '- [ ] plain-%s - Plain queued item %s (repo: firstmate) (kind: ship)\n' "$i" "$i" >> "$path"
    i=$((i + 1))
  done
  cat >> "$path" <<'EOF'

## Done
- [x] landed-earlier - DONE-ROW-LINE already landed and torn down (repo: firstmate) (kind: ship)
EOF
}

test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata() {
  local rec root home fakebin out log
  rec=$(new_world backlog-compact-tasks-axi)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"
  mkdir -p "$home/projects/firstmate"
  printf 'window=fm-sess:compact\nworktree=%s\nproject=firstmate\nkind=ship\n' "$home/projects/firstmate" \
    > "$home/state/compact-startup.meta"
  log="$home/tasks-axi.log"

  out=$(FM_FAKE_TASKS_AXI_LOG="$log" FM_FAKE_TASKS_AXI_READY=3 FM_FAKE_TASKS_AXI_FOLLOWUPS=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "bounded backlog projection (tasks-axi; done rows and task bodies omitted; titles capped at 80 bytes)" \
    "compatible tasks-axi backend did not render the bounded backlog projection"
  assert_contains "$out" "in_flight[1]{id,kind,repo,hold,title}:" \
    "the projection omitted the in-flight table header"
  assert_contains "$out" "  compact-startup,ship,firstmate,captain,Compact startup digest" \
    "the projection omitted in-flight identity or its hold kind"
  assert_contains "$out" "decisions_waiting[1]{id,repo,title,ask}:" \
    "the projection omitted the captain decisions table"
  assert_contains "$out" "  held-queued,firstmate,Held queued work,captain choice pending" \
    "the projection omitted a waiting captain decision or its ask"
  assert_contains "$out" "blocked[1]{id,repo,blocked_by,title}:" \
    "the projection omitted the blocked table header"
  assert_contains "$out" "  blocked-followup,firstmate,compact-startup,Follow compact startup" \
    "the projection omitted a blocked row or its blocker"
  assert_contains "$out" "  ready-3,firstmate,Ready item 3" \
    "the projection omitted a dispatchable queued row inside the bound"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "tasks-axi compact digest leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "tasks-axi compact digest leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "tasks-axi compact digest listed a done row at startup"
  assert_contains "$out" "--- compact-startup ---" "in-flight meta identity disappeared from startup recovery digest"
  assert_contains "$out" "worktree=$home/projects/firstmate" "in-flight recovery worktree identity disappeared from startup digest"
  assert_contains "$out" "fetch any full row: tasks-axi show <id> --full --file $home/data/backlog.md" \
    "the projection omitted the full-row fetch command"
  assert_contains "$out" "ready_public_followups: 2 delivery-ready obligations" \
    "the projection dropped a real signal from the dispatchable set"
  # One section fetch line, not one repeated help block per composed group.
  assert_not_contains "$out" "help[1]:" \
    "the composed listing repeated tasks-axi's per-group help block"

  # The fake refuses a body field, an unfiltered listing, and a done listing, so
  # a clean render already proves those were never asked for; pin the group
  # filters the listing is built from.
  assert_grep "--state in_flight --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the in-flight group"
  assert_grep "--state held --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the held group"
  assert_grep "--state queued --blocked --fields blocked_by,hold_kind,hold_reason" "$log" \
    "session start did not ask tasks-axi for the blocked queued group"
  assert_grep "ready --file $home/data/backlog.md" "$log" \
    "session start did not ask tasks-axi for the dispatchable queued set"

  pass "compatible tasks-axi backlog projection drops done rows and bodies and keeps every in-flight, decision, and blocked row"
}

# Parked, external, time-gated, and open-ended kindless rows collapse to counts
# by kind with a fetch command, and a kindless hold is a time gate only when it
# has a deadline;
# captain decisions keep a short title and the first sentence of their reason;
# every cap is a byte cap that never splits a UTF-8 character.
test_backlog_projection_collapses_held_rows_and_caps_fields() {
  local rec root home fakebin out decisions ask title
  rec=$(new_world backlog-projection-caps)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_FAKE_TASKS_AXI_HELD_EXTRA=1 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "held_other[5] (parked 2, time-gated 1, external 1, unkinded 1; not in flight, not captain decisions) by repo: alpha 3, beta 2" \
    "parked, external, time-gated, and unkinded rows were not collapsed to counts by kind and repo"
  assert_contains "$out" "fetch those rows: tasks-axi list --file $home/data/backlog.md --state held --fields hold_kind,hold_reason" \
    "the collapsed held rows did not print the command that fetches them"
  assert_not_contains "$out" "PARKED-REASON-LINE" "a parked row's hold reason leaked into the digest"
  assert_not_contains "$out" "GATE-REASON-LINE" "a time gate's hold reason leaked into the digest"
  assert_not_contains "$out" "EXTERNAL-REASON-LINE" "an external hold's reason leaked into the digest"
  assert_not_contains "$out" "OPEN-REASON-LINE" "an open-ended kindless hold's reason leaked into the digest"
  assert_not_contains "$out" "FLIGHT-PARKED-REASON-LINE" "an in-flight parked row's reason leaked into the digest"

  decisions=$(printf '%s\n' "$out" | awk '/^decisions_waiting\[/ { on = 1; next } on && !/^  / { exit } on')
  assert_contains "$out" "decisions_waiting[4]{id,repo,title,ask}:" \
    "the decisions table did not count every live captain hold"
  assert_contains "$decisions" '  long-ask,alpha,Which way for the rollout…,"First sentence asks, with a comma."' \
    "a captain decision did not keep its shortened title and the first sentence of its reason"
  assert_not_contains "$out" "SECOND-SENTENCE-LINE" "a decision printed more than the first sentence of its reason"
  assert_not_contains "$out" "(truncated, 300 chars total" "the projection kept tasks-axi's own truncation notice"
  ask=$(printf '%s\n' "$decisions" | sed -n 's/^  long-reason,alpha,Long reason,//p')
  [ "$(printf '%s' "$ask" | LC_ALL=C wc -c | tr -d ' ')" -eq 160 ] \
    || fail "an over-long decision ask was not capped at 160 bytes: $ask"
  title=$(printf '%s\n' "$decisions" | sed -n 's/^  wide-title,alpha,\([^,]*\),Pick one\.$/\1/p')
  [ -n "$title" ] || fail "the multibyte decision title did not render: $decisions"
  [ "$(printf '%s' "$title" | LC_ALL=C wc -c | tr -d ' ')" -le 60 ] \
    || fail "a multibyte decision title ran past its 60-byte cap: $title"
  printf '%s' "$out" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1 \
    || fail "a byte cap split a multibyte character into invalid UTF-8"

  pass "the backlog projection collapses non-decision holds to counts and caps every field on a character boundary"
}

# The digest must hold a lapsed captain hold back from the dispatchable group
# and keep it out of reach of the queued bound, and must count an in-flight one,
# which tasks-axi drops from the held group, as lapsed too.
test_backlog_lapsed_captain_hold_stays_held_and_never_dispatchable() {
  local rec root home fakebin out ready_group
  rec=$(new_world backlog-lapsed-hold)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_FAKE_TASKS_AXI_READY=2 \
    FM_FAKE_TASKS_AXI_LAPSED="stale-captain-question older-captain-question" \
    FM_FAKE_TASKS_AXI_FLIGHT_LAPSED="flight-captain-question" \
    FM_SESSION_START_QUEUED_LIMIT=1 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # The bound is one row wide here, so a lapsed hold that survives it is not
  # merely listed - it is exempt from the cut, exactly as a held row is.
  # A count, not every id: the captain chose it so a busy home's many lapsed
  # questions stop costing every start, and the commands that list them stay.
  assert_contains "$out" "lapsed: 3 (2 queued, 1 in flight)" \
    "the digest did not count every lapsed captain hold, in flight and queued apart"
  assert_not_contains "$out" "stale-captain-question" "the digest listed a lapsed captain hold by id"
  assert_contains "$out" "(captain holds past their deadline: still unanswered, never dispatchable)" \
    "the digest did not present lapsed captain holds as still unanswered"
  assert_contains "$out" "list the queued ones: bin/fm-ready.sh --file $home/data/backlog.md --lapsed" \
    "the lapsed count did not print the command that lists its queued rows"
  assert_contains "$out" "list the in-flight ones (held: no): tasks-axi list --file $home/data/backlog.md --state in_flight --fields hold_kind,hold_reason,hold_until,held" \
    "the lapsed count did not print the command that lists its in-flight rows"

  ready_group=$(printf '%s\n' "$out" | awk '
    /^ready\[/ { on = 1; next }
    on && /^fetch any full row/ { exit }
    on
  ')
  assert_not_contains "$ready_group" "stale-captain-question" \
    "an unanswered captain question was offered as dispatchable work"
  assert_not_contains "$ready_group" "older-captain-question" \
    "an unanswered captain question was offered as dispatchable work"
  assert_contains "$out" "ready[1]{id,repo,title}:" \
    "the dispatchable table header did not count the rows it lists"
  assert_contains "$ready_group" "  ready-1,firstmate,Ready item 1" \
    "withholding the lapsed holds also dropped genuinely dispatchable work"
  assert_contains "$ready_group" "(1 more queued - bin/fm-ready.sh --file $home/data/backlog.md)" \
    "the dispatchable bound counted the withheld captain holds as remainder"
  # The disclosure has to point at something this digest really renders: the
  # lapsed count above, not the `--state held` set tasks-axi has already
  # dropped these rows from.
  assert_contains "$ready_group" "(2 lapsed captain hold(s) withheld from this group; counted under lapsed above)" \
    "the digest withheld lapsed captain holds without pointing at where it counts them"

  pass "a lapsed captain hold stays counted as unanswered and is never dispatchable work"
}

# The withholding is for the captain's unanswered questions only. A time gate
# whose date has passed is work that became startable, so the digest must keep
# offering it and must not count or list it as a lapsed hold.
test_backlog_opened_time_gate_stays_dispatchable() {
  local rec root home fakebin out ready_group
  rec=$(new_world backlog-opened-time-gate)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_FAKE_TASKS_AXI_READY=1 \
    FM_FAKE_TASKS_AXI_LAPSED="stale-captain-question" \
    FM_FAKE_TASKS_AXI_TIME_GATES="opened-time-gate" \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  ready_group=$(printf '%s\n' "$out" | awk '
    /^ready\[/ { on = 1; next }
    on && /^fetch any full row/ { exit }
    on
  ')
  assert_contains "$ready_group" "  opened-time-gate,firstmate,Time gated work opened-time-gate" \
    "a time gate that opened was withheld as if it were a captain question"
  assert_not_contains "$ready_group" "stale-captain-question" \
    "an unanswered captain question was offered as dispatchable work"
  assert_contains "$out" "ready[2]{id,repo,title}:" \
    "the dispatchable count is not the ready row plus the opened time gate"
  assert_contains "$ready_group" "(1 lapsed captain hold(s) withheld from this group;" \
    "the withheld count included a time gate or missed the captain hold"
  assert_contains "$out" "lapsed: 1 (1 queued, 0 in flight)" \
    "the lapsed count counted a row that is not a captain hold"

  pass "an opened time gate stays dispatchable and is never counted as a lapsed captain hold"
}

# The bound may only ever cut the dispatchable-now listing, and whatever it cuts
# must be disclosed with an exact count and the command that shows the rest.
test_backlog_queued_bound_discloses_its_remainder() {
  local rec root home fakebin out
  rec=$(new_world backlog-queued-bound)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_tasks_axi_compact "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_FAKE_TASKS_AXI_READY=7 FM_SESSION_START_QUEUED_LIMIT=3 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "  ready-3,firstmate,Ready item 3" \
    "the queued bound dropped a row inside its own limit"
  assert_not_contains "$out" "ready-4," "the queued bound did not actually bound the ready listing"
  assert_contains "$out" "ready[3]{id,repo,title}:" \
    "the bounded queued listing did not report what it showed"
  assert_contains "$out" "(4 more queued - bin/fm-ready.sh --file $home/data/backlog.md)" \
    "the bounded queued listing did not disclose an exact remainder and how to see it"
  # The pointer to the rest may not send the reader back to the raw ready set,
  # which would hand back the lapsed captain holds this group withholds.
  assert_not_contains "$out" "more queued - tasks-axi ready" \
    "the queued remainder pointer sent the reader to the unfiltered ready set"

  # The bound is for dispatchable work only: decision, blocked, and in-flight
  # rows stay listed.
  assert_contains "$out" "  held-queued,firstmate,Held queued work,captain choice pending" \
    "the queued bound swallowed a captain decision"
  assert_contains "$out" "  blocked-followup,firstmate,compact-startup,Follow compact startup" \
    "the queued bound swallowed a blocked row"
  assert_contains "$out" "  compact-startup,ship,firstmate,captain,Compact startup digest" \
    "the queued bound swallowed an in-flight row"

  pass "the startup backlog bound cuts only dispatchable queued rows and discloses the remainder exactly"
}

test_backlog_compact_manual_backend_skips_indented_bodies() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-manual)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  printf '%s\n' manual > "$home/config/backlog-backend"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(FM_SESSION_START_QUEUED_LIMIT=4 run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "compact backlog listing (manual backend; done rows omitted; every in-flight, held, and blocked title line kept; other queued bounded to 4; indented task bodies omitted)" \
    "manual backend did not use compact title-line rendering"
  assert_contains "$out" "## In flight" "manual compact rendering omitted the in-flight section heading"
  assert_contains "$out" "- [ ] compact-startup - Compact startup digest" \
    "manual compact rendering omitted the in-flight title line"
  assert_contains "$out" "(hold: captain choice pending) (hold-kind: captain)" \
    "manual compact rendering omitted hold metadata"
  assert_contains "$out" "blocked-by: compact-startup - waits for implementation" \
    "manual compact rendering omitted blocker metadata"
  assert_contains "$out" "- [ ] held-queued - Held queued work" \
    "manual compact rendering dropped a held queued title line"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "manual compact digest leaked an in-flight task body"
  assert_not_contains "$out" "QUEUED-BODY-LINE" "manual compact digest leaked a queued task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "manual compact digest listed a done row at startup"
  assert_not_contains "$out" "## Done" "manual compact digest printed the done heading it never fills"
  assert_contains "$out" "- [ ] plain-4 - Plain queued item 4" \
    "manual compact rendering dropped a queued title line inside its bound"
  assert_not_contains "$out" "- [ ] plain-5 - Plain queued item 5" \
    "manual compact rendering did not bound its plain queued listing"
  assert_contains "$out" "(shown 1 in-flight, 2 held or blocked queued, 4 of 25 other queued title line(s); 1 done row(s) omitted)" \
    "manual compact rendering did not report its bound accounting"
  assert_contains "$out" "(21 more queued - raise FM_SESSION_START_QUEUED_LIMIT or read data/backlog.md for the rest)" \
    "manual compact rendering did not disclose an exact queued remainder"
  assert_contains "$out" "or data/backlog.md" "manual compact digest omitted the data/backlog.md full-body pointer"

  pass "manual backlog rendering drops done rows, keeps every held or blocked title line, and bounds the rest"
}

test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback() {
  local rec root home fakebin out
  rec=$(new_world backlog-compact-unavailable)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  write_long_body_backlog "$home/data/backlog.md"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "compact backlog listing (tasks-axi unavailable or incompatible; done rows omitted;" \
    "unavailable tasks-axi did not fall back to compact title-line rendering"
  assert_contains "$out" "- [ ] compact-startup - Compact startup digest" \
    "unavailable tasks-axi fallback omitted a backlog title line"
  assert_not_contains "$out" "OVERSIZED-BODY-LINE" "unavailable tasks-axi fallback leaked an in-flight task body"
  assert_not_contains "$out" "DONE-ROW-LINE" "unavailable tasks-axi fallback listed a done row at startup"

  pass "unavailable or incompatible tasks-axi falls back to compact manual backlog rendering"
}

# --- runtime bound -----------------------------------------------------------
#
# The digest runs on a session-open hook that blocks session initialization, so
# it must have a guaranteed upper bound. These cases drive REAL processes that
# really hang, and assert the outcome the hook depends on: whatever the digest
# already emitted survives, the agent is told exactly what it never saw, and
# the command still exits 0 so the session can open.

# make_hanging_tool <fakebin> <name>: a real, unkillable-by-timeout-alone
# subprocess of the digest. `git` is the honest choice - the bootstrap stage
# shells out to it - and it also proves the bound reaches a GRANDCHILD, because
# bootstrap runs it inside its own command substitution.
make_hanging_tool() {
  local fakebin=$1 name=$2
  cat > "$fakebin/$name" <<'SH'
#!/usr/bin/env bash
trap '' TERM
sleep 600
SH
  chmod +x "$fakebin/$name"
}

make_term_escalating_timeout() {
  local fakebin=$1
  cat > "$fakebin/timeout" <<'SH'
#!/usr/bin/env perl
use strict;
use warnings;
(shift @ARGV) eq '-k' or exit 64;
my $kill_after = shift @ARGV;
my $seconds = shift @ARGV;
my $pid = fork;
defined $pid or die "fork failed";
if (!$pid) {
  setpgrp(0, 0);
  exec @ARGV;
}
local $SIG{ALRM} = sub {
  kill 'TERM', -$pid;
  select undef, undef, undef, $kill_after;
  kill 'KILL', -$pid;
  waitpid $pid, 0;
  exit 137;
};
alarm $seconds;
waitpid $pid, 0;
alarm 0;
exit($? >> 8);
SH
  chmod +x "$fakebin/timeout"
}

test_runtime_bound_truncates_loudly_and_exits_zero() {
  local rec root home fakebin out status=0 stray mechanism
  rec=$(new_world runtime-bound)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  make_hanging_tool "$fakebin" git

  mechanism=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c '. "$1"; fm_timeout_mechanism' \
    _ "$ROOT/bin/fm-timeout-lib.sh")
  [ "$mechanism" = bash ] || fail "the forced pure-Bash timeout fixture selected '$mechanism'"

  out=$(FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_SESSION_START_TIMEOUT=3 FM_STARTUP_NETWORK_TIMEOUT=2 \
    run_session_start "$home" "$root" "$fakebin:$BASE_PATH") || status=$?

  expect_code 0 "$status" "a truncated session start must still exit 0 so the session can open"
  assert_contains "$out" "SESSION START - $home" "the truncated digest lost the output it had already produced"
  assert_contains "$out" "LOCK" "the truncated digest lost a stage that had completed"
  assert_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" "a truncated session start did not say so"
  assert_contains "$out" "RUNTIME BOUND" "the truncation banner did not name the bound it hit"
  assert_contains "$out" 'stopped during the "bootstrap" stage' "the truncation banner did not name the incomplete stage"
  assert_contains "$out" "RECONCILE these stages" "the truncation banner did not tell the agent what to reconcile"
  assert_contains "$out" "wake-queue supervision-instructions read-once fleet-state network-checks context next-step" \
    "the truncation banner did not list every stage that never ran"
  assert_not_contains "$out" "NEXT STEP" "a truncated digest claimed to have reached its closing reminder"
  assert_absent "$home/state/.session-start-complete" \
    "a truncated startup recorded itself as complete"

  # The bound must reach the whole process group: a hung grandchild that
  # outlives the digest would keep holding whatever the digest was waiting on.
  # There are now TWO bounds, deliberately independent - the digest's, and the
  # deferred network stage's own - because a truncated digest must not kill work
  # it was never waiting for. So the guarantee asserted here is the one that
  # actually matters: once BOTH deadlines have passed, nothing hung is left.
  FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_STARTUP_NETWORK_TIMEOUT=2 \
    "$ROOT/bin/fm-startup-network.sh" wait 30 >/dev/null || true
  sleep 1
  stray=$(pgrep -f "$fakebin/git" 2>/dev/null | wc -l | tr -d ' ')
  [ "$stray" -eq 0 ] || fail "the runtime bound left $stray hung subprocess(es) behind"

  status=0
  FM_TIMEOUT_MECHANISM_OVERRIDE=bash bash -c \
    '. "$1"; fm_run_timed 2 bash -c "exit 137"' _ "$ROOT/bin/fm-timeout-lib.sh" || status=$?
  expect_code 137 "$status" "pure-Bash natural command exit 137"

  pass "the pure-Bash watchdog bounds session start, kills its hung grandchild, and emits the truncation contract"
}

test_portable_timeout_escalates_term_resistant_process() {
  local fakebin="$TMP_ROOT/portable-kill-after" driver status=0
  mkdir -p "$fakebin"
  make_term_escalating_timeout "$fakebin"
  driver="$TMP_ROOT/portable-kill-after-driver.sh"
  cat > "$driver" <<'SH'
#!/usr/bin/env bash
. "$1"
shift
fm_run_timed 1 "$@"
SH
  chmod +x "$driver"

  perl -e '
    my $pid = fork;
    die "fork failed" unless defined $pid;
    if (!$pid) { setpgrp(0, 0); exec @ARGV }
    local $SIG{ALRM} = sub { kill "KILL", -$pid; waitpid $pid, 0; exit 99 };
    alarm 5;
    waitpid $pid, 0;
    exit($? >> 8);
  ' env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    perl -e '$SIG{TERM} = "IGNORE"; sleep 600' || status=$?

  expect_code 124 "$status" "portable timeout TERM-resistant escalation"
  status=0
  env PATH="$fakebin:$BASE_PATH" "$driver" "$ROOT/bin/fm-timeout-lib.sh" \
    bash -c 'exit 137' || status=$?
  expect_code 137 "$status" "natural command exit 137"
  pass "the portable timeout path force-kills a command that ignores TERM"
}

test_runtime_bound_leaves_a_healthy_digest_untouched() {
  local rec root home fakebin out
  rec=$(new_world runtime-bound-healthy)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  # The banner line itself, not the phrase: the read-once contract names the
  # banner as the condition that voids it, and that mention is not a banner.
  assert_not_contains "$out" "STARTUP TRUNCATED - SESSION START HIT ITS" \
    "a digest that finished in time reported itself truncated"
  assert_contains "$out" "NEXT STEP" "a digest that finished in time lost its closing reminder"
  assert_absent "${TMPDIR:-/tmp}/fm-session-start-stage" "the stage breadcrumb leaked a fixed-name file"

  pass "a session start inside its budget prints no truncation banner"
}

test_runtime_bound_leaves_harness_ancestry_headroom() {
  local rec root home fakebin nest out
  rec=$(new_world runtime-bound-ancestry)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  # Only ONE pid in the whole tree is the harness, and it sits at the very top.
  # fm-session-lock-lib.sh walks a BOUNDED sixteen parents to find it, and the
  # runtime bound spends some of that budget on its own wrapper processes, so
  # this pins that the budget still reaches a realistically deep session.
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' /usr/local/bin/claude
    else printf '%s\n' /bin/bash; fi
    ;;
  *"args="*)
    if [ "$pid" = "${FM_FAKE_HARNESS_PID:-}" ]; then printf '%s\n' claude
    else printf '%s\n' bash; fi
    ;;
  *"ppid="*) /bin/ps -o ppid= -p "$pid" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fakebin/ps"

  # Each level forks rather than execs, so the counter really is process depth.
  nest="$home/nest.sh"
  cat > "$nest" <<'SH'
#!/usr/bin/env bash
set -u
levels=$1
shift
if [ "$levels" -gt 0 ]; then
  bash "$0" $((levels - 1)) "$@"
  exit $?
fi
exec "$@"
SH
  chmod +x "$nest"

  # shellcheck disable=SC2016 # $$ must expand in the launched shell, not here.
  out=$(env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    bash -c 'export FM_FAKE_HARNESS_PID=$$; exec "$1" 8 "$2"' _ "$nest" "$SESSION_START")

  assert_contains "$out" "lock acquired: harness pid" \
    "the runtime bound's wrapper processes pushed the harness out of the bounded ancestry walk"
  assert_not_contains "$out" "READ-ONLY SESSION" \
    "a session start eight shells below its harness was wrongly refused the lock"

  pass "the runtime bound leaves enough ancestry headroom for a deeply nested session to take the lock"
}

# --- context re-emit (--reemit) ----------------------------------------------

test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain() {
  local rec root home fakebin network_report reemit sequence generation
  rec=$(new_world reemit)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  mkdir -p "$home/other-secondmate/state"
  fm_write_secondmate_meta "$home/state/sm-r.meta" "$home/other-secondmate" "firstmate:fm-sm-r" alpha
  append_wake "$home/state" signal task-r "done: queued after startup" || fail "seed wake failed"

  # A full startup reconciles the secondmate sweep and reports it.
  FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH" >/dev/null
  wait_for_network_stage "$home" "$root" \
    || fail "the full startup fixture's deferred network stage never published"
  network_report=$(network_stage_report "$home" "$root")
  assert_contains "$network_report" "SECONDMATE_LIVENESS" \
    "the full startup fixture did not exercise a mutating sweep"

  append_wake "$home/state" signal task-r "done: queued after the re-emit too" || fail "seed second wake failed"
  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  assert_contains "$reemit" "SESSION START (CONTEXT RE-EMIT) - $home" "--reemit did not label itself"
  assert_not_contains "$reemit" "SECONDMATE_LIVENESS" "--reemit repeated a mutating sweep startup already ran"
  assert_contains "$reemit" "done: queued after the re-emit too" "--reemit did not drain the wake queue"
  [ -s "$home/state/.wake-queue" ] || fail "--reemit removed the wake before its handling acknowledgement"
  sequence=$(printf '%s\n' "$reemit" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' | tail -1)
  generation=$(printf '%s\n' "$reemit" | sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' | tail -1)
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "--reemit omitted the generation-bound wake acknowledgement"
  FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$sequence" \
    --recovery-generation "$generation" || fail "--reemit wake acknowledgement failed"
  [ ! -s "$home/state/.wake-queue" ] || fail "--reemit acknowledgement left queued wakes behind"
  assert_contains "$reemit" "CONTEXT" "--reemit dropped the context digest"
  assert_contains "$reemit" "FLEET STATE" "--reemit dropped the fleet-state digest"
  assert_contains "$reemit" "NEXT STEP" "--reemit dropped the closing reminder"

  pass "--reemit reprints the digest without repeating startup's mutating sweeps and still drains queued wakes"
}

test_agents_baseline_stays_at_true_start_and_reemits_on_every_drifted_pi_compact() {
  local rec root home fakebin startup compact_equal compact_first compact_second clear_out resume_out reset_out baseline baseline_after expected_hash refresh_line bootstrap_line
  rec=$(new_world agents-refresh)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  cat > "$root/AGENTS.md" <<'EOF'
FIRSTMATE_TEST_INSTRUCTION=original
Keep this original instruction.
EOF

  startup=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
  assert_contains "$startup" "SESSION START - $home" "true startup did not run the full digest"
  assert_present "$home/state/.session-start-agents-baseline" "true startup did not record an AGENTS baseline"
  baseline=$(cat "$home/state/.session-start-agents-baseline")
  expected_hash=$(hash_file_for_test "$root/AGENTS.md")
  [ "$(printf '%s\n' "$baseline" | sed -n '2p')" = "$expected_hash" ] \
    || fail "true startup baseline did not record the original AGENTS hash: $baseline"

  compact_equal=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$compact_equal" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "an unchanged AGENTS file was unnecessarily re-emitted"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a no-drift compact rewrote the true-start baseline"

  cat > "$root/AGENTS.md" <<'EOF'
FIRSTMATE_TEST_INSTRUCTION=updated
The complete updated instruction must survive every stale rebuild.
EOF
  resume_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source resume)
  assert_not_contains "$resume_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a context-preserving continuation emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a context-preserving continuation rebased the true-start baseline"

  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a drifted Pi compact did not emit the replacement instructions"
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a drifted Pi compact did not emit the complete current AGENTS content"
  refresh_line=$(printf '%s\n' "$compact_first" | grep -n '^CURRENT AGENTS.md - INSTRUCTION REFRESH$' | head -1 | cut -d: -f1)
  bootstrap_line=$(printf '%s\n' "$compact_first" | grep -n '^BOOTSTRAP$' | head -1 | cut -d: -f1)
  [ -n "$refresh_line" ] && [ -n "$bootstrap_line" ] && [ "$refresh_line" -lt "$bootstrap_line" ] \
    || fail "replacement instructions were not emitted before the bulky digest"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a drifted compact rebased the original-session baseline"

  compact_second=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_second" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a second drifted compact suppressed the required replacement instructions"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a repeated compact rebased the original-session baseline"

  clear_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source clear)
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "a Pi clear, which creates a fresh runtime, unnecessarily emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "a clear rebuild rebased the original-session baseline"

  reset_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source reset)
  assert_not_contains "$reset_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "an unrecognized reset source emitted a replacement contract"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "reset rebased the original-session baseline"

  rm -f "$home/state/.session-start-agents-baseline"
  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a missing baseline did not trigger first-post-fix replacement instructions"
  assert_absent "$home/state/.session-start-agents-baseline" \
    "a rebuild fabricated a baseline instead of preserving true-start-only ownership"

  printf 'wrong-session\n%s\n' "$(hash_file_for_test "$root/AGENTS.md")" > "$home/state/.session-start-agents-baseline"
  compact_first=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_first" "FIRSTMATE_TEST_INSTRUCTION=updated" \
    "a wrong-session baseline did not trigger replacement instructions"
  baseline_after=$(cat "$home/state/.session-start-agents-baseline")
  [ "$baseline_after" = "wrong-session
$(hash_file_for_test "$root/AGENTS.md")" ] \
    || fail "a wrong-session baseline was rewritten during a rebuild"

  pass "true-start AGENTS baselines stay immutable while every drifted Pi compact re-emits the current contract"
}

test_read_only_pi_compact_refreshes_against_its_own_session_identity() {
  local rec root home fakebin holder_pid out baseline_before completion_before
  rec=$(new_world agents-refresh-read-only)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  printf '%s\n' 'READ_ONLY_AGENTS=current' > "$root/AGENTS.md"
  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null

  sleep 300 &
  holder_pid=$!
  printf '%s\n%s\n' "$holder_pid" "$(hash_file_for_test "$root/AGENTS.md")" \
    > "$home/state/.session-start-agents-baseline"
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  baseline_before=$(cat "$home/state/.session-start-agents-baseline")
  completion_before=$(cat "$home/state/.session-start-complete")

  out=$(FM_FAKE_HARNESS=pi FM_FAKE_LIVE_HOLDER_PID="$holder_pid" \
    run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "READ-ONLY SESSION" "competing live lock owner did not force read-only mode"
  assert_contains "$out" "READ_ONLY_AGENTS=current" \
    "read-only compact trusted another session's equal baseline"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline_before" ] \
    || fail "read-only compact mutated the competing session's baseline"
  [ "$(cat "$home/state/.session-start-complete")" = "$completion_before" ] \
    || fail "read-only compact mutated startup completion state"

  pass "read-only Pi compact refreshes against the rebuilding session identity without mutation"
}

test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh() {
  local rec root home fakebin startup baseline clear_out compact_out
  rec=$(new_world codex-instruction-refresh)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" codex
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=original' > "$root/AGENTS.md"

  startup=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --source startup)
  assert_contains "$startup" "primary harness: codex" "codex fixture did not select the codex run tier"
  baseline=$(cat "$home/state/.session-start-agents-baseline")
  printf '%s\n' 'CODEX_TEST_INSTRUCTION=updated' > "$root/AGENTS.md"

  clear_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source clear)
  compact_out=$(run_named_harness_session_start codex "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_not_contains "$clear_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex clear claimed an instruction-refresh channel unavailable to the tracked transport"
  assert_not_contains "$compact_out" "CURRENT AGENTS.md - INSTRUCTION REFRESH" \
    "Codex compact claimed an instruction-refresh channel unavailable to the tracked transport"
  [ "$(cat "$home/state/.session-start-agents-baseline")" = "$baseline" ] \
    || fail "an unsupported Codex rebuild rewrote the true-start baseline"

  pass "Codex reset sources do not claim an unavailable instruction-refresh channel"
}

test_agents_baseline_requires_sha256_and_successful_completion() {
  local rec root home fakebin compact_out
  rec=$(new_world agents-baseline-failures)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi
  printf '%s\n' 'AGENTS_SHA_TEST=original' > "$root/AGENTS.md"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/shasum"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$fakebin/sha256sum"
  chmod +x "$fakebin/shasum" "$fakebin/sha256sum"

  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded a non-SHA-256 instruction baseline when both SHA-256 tools failed"
  printf '%s\n' 'AGENTS_SHA_TEST=updated' > "$root/AGENTS.md"
  compact_out=$(FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --reemit --source compact)
  assert_contains "$compact_out" "AGENTS_SHA_TEST=updated" \
    "a missing SHA-256 baseline did not conservatively refresh a supported rebuild"

  rm -f "$fakebin/shasum" "$fakebin/sha256sum" "$home/state/.session-start-complete"
  cat > "$fakebin/mv" <<SH
#!/usr/bin/env bash
case "\${*: -1}" in
  "$home/state/.session-start-complete") exit 1 ;;
esac
exec /bin/mv "\$@"
SH
  chmod +x "$fakebin/mv"
  FM_FAKE_HARNESS=pi run_pi_session_start "$home" "$root" "$fakebin:$BASE_PATH" --source startup >/dev/null
  assert_absent "$home/state/.session-start-complete" \
    "startup published completion despite the atomic completion write failure"
  assert_absent "$home/state/.session-start-agents-baseline" \
    "startup recorded an instruction baseline after completion publication failed"

  pass "instruction baselines require SHA-256 and successful startup completion"
}

test_reemit_keeps_repair_ownership_with_the_lock_holder() {
  local rec root home fakebin reemit readonly_out holder_pid
  rec=$(new_world reemit-tangle)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  git -C "$root" checkout -q -B fm/reemit-tangle

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)

  # A re-emit skips the sweeps because it ALREADY ran them, not because it lacks
  # the lock, so it must still own repair rather than deferring to a lock holder.
  assert_contains "$reemit" "restore the primary with: git -C $root checkout main" \
    "--reemit disowned a repair it is entitled to perform"
  assert_not_contains "$reemit" "must leave restore work to the session holding the fleet lock" \
    "--reemit misreported itself as an unlocked read-only session"

  rm -f "$home/state/.lock"
  sleep 300 &
  holder_pid=$!
  printf '%s\n' "$holder_pid" > "$home/state/.lock"
  readonly_out=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$readonly_out" "READ-ONLY SESSION" \
    "--reemit assumed lock ownership instead of re-verifying it"
  assert_contains "$readonly_out" "must leave restore work to the session holding the fleet lock" \
    "a lock-refused --reemit still claimed repair ownership"

  pass "--reemit re-verifies lock ownership and keeps repair ownership with whoever holds it"
}

# --- fleet-state digest: no in-flight tasks ----------------------------------

test_fleet_digest_empty_fleet() {
  local rec root home fakebin out
  rec=$(new_world empty-fleet)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_contains "$out" "(none)" "empty fleet did not report (none) for in-flight tasks"
  assert_contains "$out" "absent" "empty fleet's AFK section did not report absent"

  pass "an empty fleet reports (none) for in-flight tasks and an absent AFK flag"
}

test_next_step_sources_x_mode_cadence() {
  local rec root home fakebin out
  rec=$(new_world next-step-x)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  fm_fake_exit0 "$fakebin" curl jq
  printf 'FMX_PAIRING_TOKEN=tok-next-step\n' > "$home/.env"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "FMX: X mode on" "bootstrap did not activate X mode"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude" "supervision block missing"
  assert_contains "$out" "- X mode: active" "supervision block did not mention X cadence"
  assert_contains "$out" "Follow the supervision operating instructions block above" "next step did not point back to the emitted supervision block"

  pass "session start emits X-mode cadence guidance in the harness supervision block"
}

test_next_step_afk_delegates_to_daemon() {
  local rec root home fakebin out
  rec=$(new_world next-step-afk)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  : > "$home/state/.afk"

  out=$(run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  assert_contains "$out" "away-mode supervision is active" "AFK digest did not report away mode"
  assert_contains "$out" "Away mode is active" "next step did not switch to AFK guidance"
  assert_contains "$out" "daemon owns the watcher" "next step did not delegate watcher ownership to the daemon"
  assert_contains "$out" "- Away mode: active" "supervision block did not include active AFK state"
  assert_not_contains "$out" "  bin/fm-watch-arm.sh" "AFK next step still told the agent to arm the watcher directly"

  pass "next step delegates watcher ownership to the AFK daemon"
}

test_supervision_block_exactly_one_and_pi_diagnostic() {
  local rec root home fakebin out block_count wake_line sup_line context_line
  rec=$(new_world pi-supervision-block)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")

  block_count=$(printf '%s\n' "$out" | grep -c '^SUPERVISION OPERATING INSTRUCTIONS - primary harness:')
  [ "$block_count" -eq 1 ] || fail "expected exactly one supervision block, got $block_count"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: pi" "pi supervision block missing"
  assert_contains "$out" "Mode: Pi extension background wake." "pi snippet missing from session start"
  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi extension load diagnostic missing"
  assert_contains "$out" "restart plain pi so $root/.pi/extensions/fm-primary-turnend-guard.ts and $root/.pi/extensions/fm-primary-pi-watch.ts auto-load" "pi extension load diagnostic omits the turn-end guard extension"

  wake_line=$(printf '%s\n' "$out" | grep -n '^WAKE QUEUE$' | head -1 | cut -d: -f1)
  sup_line=$(printf '%s\n' "$out" | grep -n '^SUPERVISION OPERATING INSTRUCTIONS' | head -1 | cut -d: -f1)
  context_line=$(printf '%s\n' "$out" | grep -n '^CONTEXT$' | head -1 | cut -d: -f1)
  [ "$wake_line" -lt "$sup_line" ] || fail "supervision block did not follow wake queue"
  [ "$sup_line" -lt "$context_line" ] || fail "supervision block did not precede context"

  pass "session start emits exactly one detected harness block and reports Pi extension load state"
}

test_pi_signed_primary_uses_pi_extensions_without_identity_normalization() {
  local rec root home fakebin out
  rec=$(new_world pi-signed-supervision-block)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_harness "$fakebin" pi-signed

  out=$(FM_FAKE_HARNESS=pi-signed run_session_start "$home" "$root" "$fakebin:$BASE_PATH" pi-signed)

  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS - primary harness: pi-signed" \
    "session start normalized a pi-signed primary to pi"
  assert_contains "$out" "Mode: Pi extension background wake." \
    "pi-signed primary did not reuse Pi's supervision protocol"
  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" \
    "pi-signed primary skipped Pi extension validation"
  assert_contains "$out" "restart pi-signed so $root/.pi/extensions/fm-primary-turnend-guard.ts and $root/.pi/extensions/fm-primary-pi-watch.ts auto-load" \
    "pi-signed extension diagnostic did not preserve the executable identity"

  pass "session start preserves pi-signed primary identity while applying Pi extension guarantees"
}

test_pi_diagnostic_rejects_stale_loaded_marker() {
  local rec root home fakebin out marker holder_pid
  rec=$(new_world pi-stale-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"
  marker="$home/state/.pi-watch-extension-loaded"
  printf 'stale-extension-version\n%s\n' "$holder_pid" > "$marker"
  write_pi_turnend_loaded_marker "$home" "$root" "$holder_pid"
  touch -t 203001010000 "$marker" 2>/dev/null || touch "$marker"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a stale loaded marker"

  pass "session start rejects stale Pi loaded markers"
}

test_pi_diagnostic_accepts_prelock_loaded_marker() {
  local rec root home fakebin out holder_pid
  rec=$(new_world pi-prelock-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"

  write_pi_loaded_markers "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_not_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic rejected a current pre-lock loaded marker"

  pass "session start accepts current Pi markers written before lock acquisition"
}

test_pi_diagnostic_rejects_missing_turnend_guard_marker() {
  local rec root home fakebin out holder_pid
  rec=$(new_world pi-missing-turnend-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"

  write_pi_watch_loaded_marker "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a session without the turn-end guard extension"

  pass "session start rejects Pi sessions missing the turn-end guard marker"
}

test_pi_diagnostic_rejects_previous_session_loaded_marker() {
  local rec root home fakebin out marker version holder_pid
  rec=$(new_world pi-previous-session-loaded-marker)
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"

  sleep 300 &
  holder_pid=$!
  make_fake_ps_pi_holder "$fakebin" "$holder_pid"
  install_pi_turnend_extension_fixture "$root"
  install_pi_watch_extension_fixture "$root"
  marker="$home/state/.pi-watch-extension-loaded"
  version=$(hash_file_for_test "$root/.pi/extensions/fm-primary-pi-watch.ts")
  printf '%s\n999999\n' "$version" > "$marker"
  write_pi_turnend_loaded_marker "$home" "$root" "$holder_pid"

  out=$(FM_FAKE_HARNESS=pi run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true

  assert_contains "$out" "PI_WATCH_EXTENSION: not loaded" "pi diagnostic trusted a marker from a previous Pi process"

  pass "session start rejects Pi loaded markers from previous sessions"
}

test_context_digest_absent_empty_present
test_lock_refusal_read_only_path
test_lock_write_failure_read_only_path
test_lock_holder_publishes_inbox_and_read_only_session_does_not
test_lock_holder_registers_this_session_for_board_wakeups
test_a_non_claude_primary_registers_nothing_for_board_wakeups
test_trace_context_effective_state_is_frozen_after_lock
test_session_lock_concurrent_single_winner
test_output_ordering_diagnostics_lead
test_read_once_contract_is_stated_once_before_its_subject
test_herdr_backend_diagnostics_follow_real_session_start
test_session_start_relaunches_missing_pi_secondmate
test_deferred_relaunch_is_always_reported
test_unreachable_network_never_blocks_the_digest
test_deferred_result_reaches_the_agent_when_the_digest_cannot_print_it
test_read_only_session_declares_skipped_network_checks
test_tasks_axi_compatibility_is_probed_once
test_session_start_preserves_ambiguous_pi_process
test_session_start_preserves_transiently_unreadable_tmux
test_session_start_preserves_proven_bare_shell_recovery
test_session_start_relaunches_herdr_husk_secondmate
test_status_tail_bounding
test_status_tail_line_cap
test_orphan_status_logs_are_printed
test_work_under_way_prints_recovery_fields_and_fetches_the_rest
test_context_projects_one_line_per_project
test_digest_stays_bounded_on_a_busy_fixture_home
test_reemit_stays_lean_on_a_busy_fixture_home
test_clear_reemit_reprints_the_full_fleet_and_context
test_endpoint_liveness_tmux
test_endpoint_liveness_herdr
test_composition_invokes_real_scripts
test_backlog_compact_tasks_axi_omits_bodies_and_keeps_metadata
test_backlog_projection_collapses_held_rows_and_caps_fields
test_backlog_lapsed_captain_hold_stays_held_and_never_dispatchable
test_backlog_opened_time_gate_stays_dispatchable
test_backlog_queued_bound_discloses_its_remainder
test_backlog_compact_manual_backend_skips_indented_bodies
test_backlog_compact_tasks_axi_unavailable_uses_manual_fallback
test_fleet_digest_empty_fleet
test_next_step_sources_x_mode_cadence
test_next_step_afk_delegates_to_daemon
test_supervision_block_exactly_one_and_pi_diagnostic
test_pi_signed_primary_uses_pi_extensions_without_identity_normalization
test_pi_diagnostic_rejects_stale_loaded_marker
test_pi_diagnostic_accepts_prelock_loaded_marker
test_pi_diagnostic_rejects_missing_turnend_guard_marker
test_pi_diagnostic_rejects_previous_session_loaded_marker
test_runtime_bound_truncates_loudly_and_exits_zero
test_portable_timeout_escalates_term_resistant_process
test_runtime_bound_leaves_a_healthy_digest_untouched
test_runtime_bound_leaves_harness_ancestry_headroom
test_reemit_skips_startup_sweeps_but_keeps_the_wake_drain
test_agents_baseline_stays_at_true_start_and_reemits_on_every_drifted_pi_compact
test_read_only_pi_compact_refreshes_against_its_own_session_identity
test_codex_unreachable_reset_sources_do_not_claim_instruction_refresh
test_agents_baseline_requires_sha256_and_successful_completion
test_reemit_keeps_repair_ownership_with_the_lock_holder

echo "# fm-session-start.test.sh: all assertions passed"
