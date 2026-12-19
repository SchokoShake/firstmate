#!/usr/bin/env bash
# fm-session-start.sh - one command for the whole session start.
#
# Collapses AGENTS.md sections 3 (bootstrap) and 5 (recovery) into ONE script
# producing ONE ordered digest, so a session starts in one or two turns
# instead of the six-plus separate reads the old docs required: run
# fm-bootstrap.sh, then separately read data/projects.md, data/secondmates.md,
# data/captain.md, data/captain-shared.md, data/learnings.md, then run
# fm-lock.sh, fm-wake-drain.sh, then read data/backlog.md, every state/*.meta,
# and every state/*.status.
# Every one of those reads is UNCONDITIONAL at every session start, so they
# belong in a script, not in N agent turns.
#
# COMPOSITION, NOT DUPLICATION: this script calls fm-lock.sh, fm-bootstrap.sh,
# fm-wake-drain.sh, and fm-startup-network.sh as real subprocesses and prints
# their real output. It never re-implements their logic; all
# sequencing/formatting logic added here stays local to this file. Those four
# scripts remain fully working
# standalone with unchanged default behavior - other flows (fm-bootstrap.sh
# install <tools> after consent, /updatefirstmate, the afk daemon, existing
# tests) still call them directly. The one seam this script needed -
# bootstrap running its detect-only diagnostics without its seven mutating
# sweeps - is an opt-in FM_BOOTSTRAP_DETECT_ONLY=1 flag on fm-bootstrap.sh
# itself (default unset/0 = unchanged behavior), not a fork.
#
# ORDERING, and why LOCK now runs before BOOTSTRAP (the old AGENTS.md order
# was bootstrap-then-lock):
#
#   1. lock          - acquire the per-home session lock FIRST, before any
#                       mutating step runs. Holding it is also what authorizes
#                       publishing this session's cross-session inbox
#                       (bin/fm-inbox-post.sh --publish), so a board can nudge
#                       the real primary rather than a sibling session.
#   2. bootstrap      - home-local stale Herdr projection cleanup runs only
#                       when this session actually holds the lock. Detect-only
#                       diagnostics always run. Bootstrap's seven MUTATING sweeps
#                       (legacy PR-check migration, secondmate convergence,
#                       secondmate liveness, pending remote handoff retry,
#                       X-mode artifact writes, the logbook notify-command
#                       write, fleet sync) also run only when
#                       locked; the four network sweeps run in the deferred
#                       stage rather than this synchronous bootstrap section.
#   3. inactive outcomes + wake-drain - runs the local bounded inactive-outcome
#                       reconciliation before presenting durable wakes and advancing
#                       recovery handling state, so both only run when locked.
#   4. supervision-instructions - the one emitted operating block for the
#                       detected primary harness.
#   5. read-once contract - the do-not-re-read contract covering every source
#                       represented by the two digests below.
#   6. fleet digest   - a MACHINE RESTART section when one applies (below),
#                       then a bounded data/backlog.md projection, the recovery
#                       fields of every state/*.meta, each task's last
#                       state/*.status line, state/.afk, and a cheap per-task
#                       endpoint-liveness read: read-only, always runs.
#   7. network checks - the result of the deferred network stage started back at
#                       step 1, harvested WITHOUT waiting for it.
#   8. context digest - one line per data/projects.md project, then
#                       data/secondmates.md, data/captain.md,
#                       data/captain-shared.md, data/learnings.md in full:
#                       read-only, always safe, always runs.
#   9. closing reminder - prints the context-specific watcher next step; this
#                       script points back to the emitted harness supervision
#                       block and deliberately never arms the watcher itself.
#
# Those nine names are also the runtime-bound stage list below, so a truncated
# startup can name exactly which of them never ran. A re-emit after a
# compaction keeps all nine in this order but shortens steps 5, 6, and 8: see
# --reemit below.
#
# NO NETWORK ON THE BLOCKING PATH. This digest runs on a session-open hook that
# blocks session initialization, so anything it waits for is time the captain
# waits before the first turn - and every external-network call it used to make
# was individually unbounded. One unreachable remote secondmate could burn the
# entire FM_SESSION_START_TIMEOUT and truncate the digest, so a slow network
# could cost the work queue itself.
# So no step between here and the last line below makes an external-network
# call. The five that did - `gh auth status`, secondmate liveness, secondmate
# convergence, pending remote handoff delivery, and the fleet-sync fetch - are
# started as one detached bounded worker right after the lock (step 1) and
# harvested at step 7 without ever blocking on it. bin/fm-startup-network.sh
# owns that stage and its safety argument; bin/fm-bootstrap.sh remains the owner
# of the sweeps themselves and still runs every one of them.
# The digest is therefore composed from local reads and local subprocesses only,
# and an unreachable host now delays a reported check rather than the startup.
# What this deliberately trades: on a slow network the digest prints "IN
# PROGRESS" and names exactly which checks are not yet confirmed, instead of
# waiting for them. It never reports an unconfirmed check as passed.
#
# ORDERING, and why FLEET STATE now runs before CONTEXT: this digest is
# delivered through a harness that truncates an oversized payload from the TAIL,
# and it has really been truncated in practice - a 70KB digest arrived as lines
# 1-435 of 578, cutting off eight lines before the live-task inventory. What a
# truncated tail drops must therefore be the CHEAPEST thing to lose. Curated
# memory is stable session to session, is already governed by a captain-set
# budget (config/startup-memory-budget), and is recoverable with one targeted
# read; live fleet identity - which tasks exist, their windows, worktrees,
# backends, and endpoint liveness - changes every session and is exactly what
# recovery depends on. So fleet state goes first and the memory files absorb the
# truncation. The read-once contract moves ahead of both for the same reason: a
# contract that only arrives after the payload it governs is the first thing a
# truncated digest loses, and it carries the truncation caveat that keeps it
# honest when a stage below it never ran.
# The LOCK/BOOTSTRAP/WAKE-QUEUE safety preamble keeps its order: it establishes
# mutation authority and this turn's work queue before anything else is read.
#
# On a Pi primary, the supervision-block step also checks whether Pi's two
# tracked primary extensions are loaded and prints a PI_WATCH_EXTENSION
# reminder line when one is missing.
#
# Why lock first: the old documented order (bootstrap, THEN lock) let a
# SECOND concurrent session run bootstrap's mutating sweeps - converging
# secondmate homes, retrying pending handoff outboxes, writing X-mode artifacts,
# and fetching or fast-forwarding every project clone - before ever discovering
# another session already holds the lock. Two sessions racing those sweeps is
# exactly the hazard the lock exists to prevent, so locking first closes the
# hole outright: only the session that actually wins the lock ever touches
# shared mutable state.
#
# The tradeoff this ordering accepts: a refused (read-only) session must not
# go dark. So on refusal, bootstrap still runs (in FM_BOOTSTRAP_DETECT_ONLY=1
# mode) for its local read-only detect lines - missing tools, the worktree-tangle
# check, the harness override, crew-dispatch validation, tasks-axi and quota-axi
# tool checks, and tasks-axi availability - none of which mutate shared state
# and all of which are safe to compute without verified lock ownership.
# It deliberately skips the network-only GitHub-auth probe because a read-only
# session has no dispatch, spawn, steer, or merge action for that verdict to gate.
# Only projection cleanup, the seven bootstrap mutating sweeps, and wake-queue
# presentation are skipped.
# The context and fleet-state digests
# below are always read-only, so they run unconditionally in both modes.
#
# state/board-session.json - THIS HEADER IS ITS ONE OWNER.
# Written mode 0600 and atomically at every LOCKED session start, never in
# read-only mode, so a board can wake this session by session id instead of by a
# name a person has to set by hand and re-set on every start. One line of JSON:
#
#   schema         "fm-board-session.v1"
#   session_id     the harness session id - the selector; survives a resume
#   pid            the session process this record was resolved against
#   cwd kind name  the registry's own values, informational; null when absent
#   name_source    the registry's nameSource as written, not a closed set. Seen
#                  today: "user", "derived", "auto" (a background job's
#                  auto-name), "collision" (suffixed because another live
#                  session held the name). null when the registry omits it,
#                  which is NOT "nobody named it": the harness omits the field
#                  for a name set through CLAUDE_CODE_SESSION_NAME
#   registered_at  ISO-8601 UTC, when this start wrote the record
#   source         which route produced the id: "environment" or "registry"
#
# Identity is READ, never asserted, by two routes. Preferred is the environment
# the session itself exports inside a tool call (CLAUDE_CODE_SESSION_ID, with
# CLAUDE_PID as the session process); the fallback looks the lock's harness pid
# up in the Claude session registry. When neither answers, this writes nothing
# and prints one BOOTSTRAP_INFO: line naming what it could not confirm - a
# no-action fact, since the board keeps polling. Nothing removes the file - a
# reader detects a stale one from the pid and the session id.
# The file exists only on a Claude-harness home, the one harness with such a
# registry; every other harness neither writes it nor reports its absence.
# bin/fm-board-session-lib.sh owns both routes and the registry liveness rule.
#
# BOUNDED PROJECTION: the digest is read whole into the first turn, so every
# section that grows with the fleet prints a bounded projection of its source
# plus the one command that fetches the rest, in the bin/fm-bearings-snapshot.sh
# shape: TOON-style tables, capped fields, and a disclosed remainder. The
# read-once contract tells the agent to trust the projection and run a fetch
# command only when a turn needs that detail. What stays whole is what the first
# turn acts on and cannot rediscover cheaply: the lock, bootstrap, wake queue,
# OPEN DECISIONS, UNREAD STATUS, and supervision block print exactly as their
# owners emit them, and data/secondmates.md, data/captain.md,
# data/captain-shared.md, and data/learnings.md print in full
# (config/startup-memory-budget and the /stow skill own their size). A re-emit
# after a compaction is leaner still: see --reemit below.
#
# BACKLOG DIGEST: the startup listing is a RECOVERY input, not a reporting
# surface, so it carries what this turn can act on and nothing else.
#   - `done` rows are never listed. Retained completion history belongs to the
#     reporting surfaces (bin/fm-bearings-snapshot.sh, /ahoy).
#   - Every in-flight row: id, kind, repo, hold kind, and title.
#   - Every live captain hold, in flight or queued, under decisions_waiting:
#     id, repo, a shorter title, and the first sentence of its hold reason.
#   - A captain hold whose deadline has passed, in flight or queued, is counted
#     under lapsed with the commands that list it (bin/fm-ready.sh --lapsed for
#     the queued ones), never dropped, and withheld from the dispatchable-now
#     listing through the ready path bin/fm-ready.sh owns. A count rather than
#     every id, because a busy home carried 84 of them and they are captain
#     questions this turn does not answer.
#   - Every other held row not in flight - parked, external, time-gated, or
#     unkinded with no deadline - is a count by hold kind and by repo, because none of them is actionable at
#     startup and their reasons were the largest part of the old digest.
#   - Every blocked queued row: id, repo, blocked_by, and title.
#   - The plain dispatchable-now listing is bounded by
#     FM_SESSION_START_QUEUED_LIMIT, default 20, with an exact remainder count.
#   Titles and reasons are byte-capped (TITLE_CAP and its siblings below), and
#   each collapsed group prints the tasks-axi or bin/fm-ready.sh command that
#   shows it whole.
# When compatible tasks-axi is selected and available, the shared tasks-axi
# backend probe remains the compatibility owner and this script asks
# `tasks-axi list` for the compact identity fields plus blocked_by, hold_kind,
# hold_reason, hold_until, and held, never body. The groups are the tool's own filters
# (`--state in_flight`, `--state held`, `--state queued --blocked`, and the ready
# set underneath fm_captain_hold_ready), so this script never reimplements task
# state; it only projects the rows those filters return, reading each row by
# the field names in its TOON header.
# The lapsed group is the tool's own verdict too, read through
# bin/fm-captain-hold-lib.sh for queued rows and from the in-flight listing's
# own held field for in-flight ones.
# When manual mode is selected, or tasks-axi is unavailable or incompatible,
# this script prints only backlog section headings and item title lines, so
# title-line hold and blocked-by metadata remain visible while indented bodies
# stay out of the startup digest; every in-flight, held, and blocked title line
# is kept there, recognized from the title line's own hold/blocked-by markers -
# which a lapsed hold still carries, so it is kept there too.
# Full bodies are targeted follow-up only: `tasks-axi show <id> --full` when
# compatible tasks-axi is available, or `data/backlog.md` when the file body is
# truly needed.
#
# WORK UNDER WAY: per task, the fields recovery reads first (kind, mode, yolo,
# pr, worktree or home, endpoint presence) and its last status line. An
# endpoint that exists but holds no agent (a Herdr pane restored after a
# restart, bin/fm-backend.sh fm_backend_endpoint_agentless) reads dead.
# A ship or scout whose worker last reported done, paused, or captain-held
# (read past firstmate's own memos, bin/fm-classify-lib.sh last_status_line)
# is waiting on a merge, the captain, or an external event, so it prints as ONE
# line under Waiting - kind, mode, yolo, pr, endpoint presence, and its last
# status line capped at WAITING_STATUS_CAP - instead of a block; its worktree
# is one printed command away. Every other task keeps its block.
# FM_SESSION_START_STATUS_TAIL, default 1, sets how many status lines a block
# prints and bin/fm-line-cap-lib.sh bounds how long each may be. Both bounds
# are safe because the section prints the commands that read every meta field
# and older status lines, and AGENTS.md section 8 treats a status line as a
# wake EVENT rather than current state - bin/fm-crew-state.sh owns current state.
#
# MACHINE RESTART: printed first in the fleet digest, and only when the machine
# restarted since the last locked start or a restart's stopped workers are still
# stopped. bin/fm-restart-lib.sh owns the detection (the kernel boot id, never
# uptime), the durable stopped list, and which tasks count as still stopped; a
# locked start records them, a read-only one only observes. The section says the
# machine restarted, lists each still-stopped ship or scout the restart stopped
# with its kind, mode, PR, whether it comes back in its own conversation (an
# agent-view pilot resumes its background session; any other worker resumes
# its recorded conversation when bin/fm-harness-session.sh allows it), the
# validation state no-mistakes reported for its branch when the restart was
# recorded, and its last status line, capped like every status line here; it
# names the secondmates the startup secondmate check brings back; and it prints
# the exact bin/fm-control.sh revive commands that bring back all of them or
# chosen ones, adding the --fresh hint only when a listed worker is not an
# agent-view pilot (revive refuses --fresh for a pilot) and, when pilots are
# listed too, that it is given only the others' ids. It lists apart, in the
# same shape, the tasks already stopped before the restart (a deliberate stop
# retired their busy generation) and the tasks whose harness keeps no busy
# generation, for which it says it cannot tell the two apart; `revive --stopped-by-restart` brings back neither, and
# revive <id> brings back a chosen one. Nothing here brings a worker back.
# A lean re-emit prints each of those groups as one line of ids plus the same
# revive commands, because the conversation summary still holds the per-task
# detail and the restart section repeats on every compaction until the workers
# are back.
#
# PROJECT REGISTRY: one line per data/projects.md entry - its name and posture
# as written plus the first clause of its description - and its short "sub"
# routing lines; the full prose is one printed command away.
#
# RUNTIME BOUND: the digest is now executed on a session-open hook (see
# bin/fm-sessionstart-run.sh), which blocks session initialization while it
# runs, so an unbounded digest is no longer merely slow - it can strand a whole
# session behind one hung subprocess. Every remaining step is local, but local is
# not the same as bounded: tool version probes, the backlog listing, and the
# per-task endpoint reads are all unbounded subprocesses. So the whole digest
# still runs as ONE bounded child of this script (FM_SESSION_START_TIMEOUT,
# default 120s). The deferred network stage deliberately sits OUTSIDE that bound,
# in its own process group under its own aggregate deadline, so a truncated
# digest neither waits for it nor orphans it unbounded. The
# child writes the digest straight to this script's stdout, so everything it
# emitted before the bound was hit is already delivered; the parent then prints
# a loud STARTUP TRUNCATED banner naming the stage that did not finish and the
# sections that were therefore never emitted, and still exits 0. The child
# records its progress in FM_SESSION_START_STAGE_FILE, which is also the flag
# that tells a child it is the child - the parent never recurses.
# Hosts without timeout, gtimeout, or perl use the shared pure-Bash watchdog, so
# the digest never runs without the same hard bound and process-group cleanup.
#
# Usage: fm-session-start.sh [--reemit] [--source <source>]
#   Prints the full ordered digest to stdout and always exits 0: this is a
#   reporting command, not a gate. A lock refusal is reported as a loud
#   banner inline, never a silent failure or a non-zero exit that would make
#   an agent skip the rest of the digest.
#
#   --reemit  This process ALREADY took the helm at its own startup and has
#             only lost its context (a /clear or a compaction). Skip the
#             mutating sweeps that startup already reconciled - the stale Herdr
#             projection cleanup and bootstrap's seven mutating sweeps (fleet
#             sync, secondmate convergence and liveness, PR-check migration,
#             pending remote handoff retry, X-mode artifact writes, the
#             logbook notify-command write) - and
#             re-emit the rest. Wake-queue presentation is NOT skipped: queued
#             records are this turn's work queue, they arrived after startup,
#             and a session that owns the lock is exactly the session that must
#             handle and acknowledge them. Lock acquisition still runs, because
#             ownership must be re-verified rather than assumed: fm-lock.sh already treats a lock
#             this session's own harness holds as its own, so the re-emit
#             proceeds, while a lock another live session took meanwhile still
#             produces the ordinary read-only path.
#             A re-emit after a compaction (`--source compact`, or no --source)
#             is also LEAN, because a compaction changes no durable record, its
#             conversation summary still describes the fleet, and the turn after
#             it acts on very little: it reprints the lock, bootstrap, wake queue
#             with its OPEN DECISIONS and UNREAD STATUS, the supervision block,
#             any MACHINE RESTART section (its stopped workers as ids), the AFK
#             line, public commitments,
#             network checks, data/captain.md, and data/captain-shared.md, and
#             nothing else. FLEET STATE becomes a count of the recorded work, the
#             ids of status logs without a meta (bounded, with the command that
#             lists the rest), and the exact commands that show them, with no
#             backlog listing and no endpoint probe, and CONTEXT prints
#             data/projects.md, data/secondmates.md, and data/learnings.md as one
#             line each: ABSENT, present but empty, or size and the exact command
#             that prints it. A re-emit after a /clear (`--source clear`)
#             reprints the full FLEET STATE and CONTEXT sections and the startup
#             read-once contract, because no conversation summary survives a
#             /clear. Both forms' first lines tell the model to read the whole
#             re-emit, and the saved file when only a preview arrived: Claude Code
#             delivers a hook output over its inline limit as a saved file plus
#             a short preview, and UNREAD STATUS lines are presented only once
#             (docs/verification/supervision.md records the measurement).
#
#   --source  The native session-open source, supplied only by
#             fm-sessionstart-run.sh. A genuine `startup` that owns the active
#             session lock records AGENTS.md's SHA-256 baseline only after the
#             digest completion record is published, keyed to that lock's
#             harness pid. No resume, clear, reset, compact, or other rebuild
#             creates or replaces it. Pi and pi-signed compaction are the only
#             supported stale-cache rebuild pair: a missing baseline, a baseline
#             for another harness pid, or a changed hash causes the complete
#             current AGENTS.md to print before the bulky digest. The baseline
#             remains immutable so every later drifted compaction refreshes
#             again, while an equal baseline emits no instruction refresh.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"
CONFIG="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"
COMPLETION_FILE="$STATE/.session-start-complete"
AGENTS_BASELINE_FILE="$STATE/.session-start-agents-baseline"

REEMIT=0
SESSION_SOURCE=
while [ "$#" -gt 0 ]; do
  case "$1" in
    --reemit)
      REEMIT=1
      shift
      ;;
    --source)
      SESSION_SOURCE=${2:-}
      if [ "$#" -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*)
      SESSION_SOURCE=${1#--source=}
      shift
      ;;
    -h|--help)
      sed -n '2,/^set -u$/p' "$SCRIPT_DIR/fm-session-start.sh" | sed 's/^# \{0,1\}//; $d'
      exit 0
      ;;
    *)
      printf 'fm-session-start: unknown argument: %s\n' "$1" >&2
      printf 'usage: fm-session-start.sh [--reemit] [--source <source>]\n' >&2
      exit 2
      ;;
  esac
done

# --- 0. runtime bound ---------------------------------------------------------
# The ordered stage list is the contract behind the truncation banner: the child
# names the stage it is entering, and the parent reports every stage at or after
# that one as never emitted. Keep it in the exact order the digest prints.
SESSION_START_STAGES='lock bootstrap wake-queue supervision-instructions read-once fleet-state network-checks context next-step'

stage() {  # <stage-name>: breadcrumb for the parent's truncation banner
  [ -n "${FM_SESSION_START_STAGE_FILE:-}" ] || return 0
  printf '%s\n' "$1" > "$FM_SESSION_START_STAGE_FILE" 2>/dev/null || true
}

# shellcheck source=bin/fm-timeout-lib.sh
. "$SCRIPT_DIR/fm-timeout-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$SCRIPT_DIR/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-board-session-lib.sh
. "$SCRIPT_DIR/fm-board-session-lib.sh"

if [ -z "${FM_SESSION_START_STAGE_FILE:-}" ]; then
  SESSION_START_BUDGET=${FM_SESSION_START_TIMEOUT:-120}
  # A non-positive or non-numeric budget is not a budget (`timeout 0` disables
  # the deadline outright), so an unusable value falls back to the default
  # rather than silently removing the bound.
  case "$SESSION_START_BUDGET" in ''|*[!0-9]*|0) SESSION_START_BUDGET=120 ;; esac
  SESSION_START_STAGE_FILE=$(mktemp "${TMPDIR:-/tmp}/fm-session-start-stage.XXXXXX" 2>/dev/null) || SESSION_START_STAGE_FILE=
  if [ -z "$SESSION_START_STAGE_FILE" ]; then
    # Without a breadcrumb the bound still holds; only the banner's precision
    # is lost, so the child still runs bounded.
    SESSION_START_STAGE_FILE=/dev/null
  fi
  if [ "$REEMIT" -eq 1 ]; then
    if [ -n "$SESSION_SOURCE" ]; then
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit --source "$SESSION_SOURCE"
    else
      fm_run_timed "$SESSION_START_BUDGET" \
        env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
        "$SCRIPT_DIR/fm-session-start.sh" --reemit
    fi
  elif [ -n "$SESSION_SOURCE" ]; then
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh" --source "$SESSION_SOURCE"
  else
    fm_run_timed "$SESSION_START_BUDGET" \
      env FM_SESSION_START_STAGE_FILE="$SESSION_START_STAGE_FILE" \
      "$SCRIPT_DIR/fm-session-start.sh"
  fi
  SESSION_START_RC=$?
  if [ "$SESSION_START_RC" -eq 124 ]; then
    SESSION_START_LAST_STAGE=$(cat "$SESSION_START_STAGE_FILE" 2>/dev/null) || SESSION_START_LAST_STAGE=
    [ -n "$SESSION_START_LAST_STAGE" ] || SESSION_START_LAST_STAGE=unknown
    SESSION_START_PENDING=$(
      printf '%s\n' "$SESSION_START_STAGES" | tr ' ' '\n' |
        awk -v from="$SESSION_START_LAST_STAGE" '$0 == from {seen = 1} seen' | tr '\n' ' '
    )
    [ -n "${SESSION_START_PENDING# }" ] || SESSION_START_PENDING='(unknown - the digest may be incomplete anywhere)'
    BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
    printf '\n%s\n' "$BAR"
    printf '●  STARTUP TRUNCATED - SESSION START HIT ITS %ss RUNTIME BOUND\n' "$SESSION_START_BUDGET"
    printf '●  It stopped during the "%s" stage, so everything above is COMPLETE\n' "$SESSION_START_LAST_STAGE"
    printf '●  only up to that point.\n'
    printf '●  RECONCILE these stages before acting on anything they would have shown:\n'
    printf '●    %s\n' "${SESSION_START_PENDING% }"
    printf '●  Rerun bin/fm-session-start.sh now to finish taking the helm. If it truncates\n'
    printf '●  again, raise FM_SESSION_START_TIMEOUT and report the slow stage - a stage that\n'
    printf '●  cannot finish inside the bound is a fleet problem, not a reporting detail.\n'
    printf '%s\n' "$BAR"
  fi
  rm -f "$SESSION_START_STAGE_FILE" 2>/dev/null || true
  exit 0
fi

PRIMARY_HARNESS=$("$SCRIPT_DIR/fm-harness.sh" 2>/dev/null || printf unknown)

# shellcheck source=bin/fm-backend.sh
. "$SCRIPT_DIR/fm-backend.sh"
# shellcheck source=bin/fm-tasks-axi-lib.sh
. "$SCRIPT_DIR/fm-tasks-axi-lib.sh"
# shellcheck source=bin/fm-public-followup-lib.sh
. "$SCRIPT_DIR/fm-public-followup-lib.sh"
# shellcheck source=bin/fm-trace-context-lib.sh
. "$SCRIPT_DIR/fm-trace-context-lib.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$SCRIPT_DIR/fm-wake-lib.sh"
# shellcheck source=bin/fm-line-cap-lib.sh
. "$SCRIPT_DIR/fm-line-cap-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
# shellcheck source=bin/fm-captain-hold-lib.sh
. "$SCRIPT_DIR/fm-captain-hold-lib.sh"
# shellcheck source=bin/fm-nm-run-lib.sh
. "$SCRIPT_DIR/fm-nm-run-lib.sh"
# shellcheck source=bin/fm-restart-lib.sh
. "$SCRIPT_DIR/fm-restart-lib.sh"
# shellcheck source=bin/fm-harness-session.sh
. "$SCRIPT_DIR/fm-harness-session.sh"

# One tasks-axi compatibility verdict per session start. The probe costs three
# tasks-axi subprocesses and this digest needs the same answer twice - here for
# the backlog listing and again inside the fm-bootstrap.sh child, which reports
# an incompatible build as MISSING. Computing it once and handing it to that
# child collapses six subprocesses to three. fm-tasks-axi-lib.sh owns both reuse
# layers and the one-hop consumption rule that keeps the verdict out of any
# agent's environment.
if fm_tasks_axi_compatible; then TASKS_AXI_COMPATIBLE=1; else TASKS_AXI_COMPATIBLE=0; fi

STATUS_TAIL=${FM_SESSION_START_STATUS_TAIL:-1}
case "$STATUS_TAIL" in ''|*[!0-9]*) STATUS_TAIL=1 ;; esac
QUEUED_LIMIT=${FM_SESSION_START_QUEUED_LIMIT:-20}
case "$QUEUED_LIMIT" in ''|*[!0-9]*|0) QUEUED_LIMIT=20 ;; esac
BACKLOG_FIELDS=blocked_by,hold_kind,hold_reason,hold_until,held
# Where THIS digest shows a withheld row: tasks-axi has already dropped it from
# `--state held`, so the pointer names the digest's own lapsed count.
LAPSED_POINTER='counted under lapsed above'
# Per-field byte caps for the backlog projection (see BACKLOG DIGEST above).
TITLE_CAP=80
DECISION_TITLE_CAP=60
DECISION_ASK_CAP=160
PROJECT_CLAUSE_CAP=100
# Status logs without a meta named by id in the lean re-emit's FLEET STATE.
ORPHAN_ID_LIMIT=10
# The status cap on a waiting task's one line (see WORK UNDER WAY above).
WAITING_STATUS_CAP=120

RULE='================================================================================'
SUBRULE='--------------------------------------------------------------------------------'

section() { printf '\n%s\n%s\n%s\n' "$RULE" "$1" "$RULE"; }
subsection() { printf '\n%s\n%s\n' "$1" "$SUBRULE"; }

# print_file_or_absent <path> <label>: full contents under a labeled
# subsection, or an explicit ABSENT marker. Absence is semantically
# meaningful for every one of these files (captain.md absent = firstmate
# repo built-in defaults, projects.md absent = rebuild from clones, etc. -
# AGENTS.md section 3) and must never be confused with an empty-but-present
# file, so the two cases print differently.
print_file_or_absent() {
  local path=$1 label=$2
  subsection "$label"
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      cat "$path"
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

# print_file_pointer <path> <label>: the lean re-emit's one line for a file it
# does not reprint, keeping absence as explicit as print_file_or_absent does.
print_file_pointer() {
  local path=$1 label=$2 bytes
  if [ ! -f "$path" ]; then
    printf '%s: ABSENT\n' "$label"
  elif [ ! -s "$path" ]; then
    printf '%s: (present, empty)\n' "$label"
  else
    bytes=$(LC_ALL=C wc -c < "$path" | tr -d ' ')
    printf '%s: %s bytes - cat %q\n' "$label" "$bytes" "$path"
  fi
}

# The byte cap both projections below share, for an LC_ALL=C awk program:
# cut(s, n) keeps s whole when it fits in n bytes, and otherwise cuts it to
# n - 3 bytes plus an ellipsis without leaving half a UTF-8 sequence behind.
# shellcheck disable=SC2016  # the awk program is single-quoted on purpose
AWK_CUT_LIB='
BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
function cut(s, n,    t, i, b, need) {
  if (length(s) <= n) return s
  t = substr(s, 1, n - 3)
  # Never leave half a UTF-8 sequence behind the cut.
  for (i = length(t); i > 0; i--) {
    b = ord[substr(t, i, 1)]
    if (b < 128) break
    if (b >= 192) {
      need = (b >= 240) ? 4 : ((b >= 224) ? 3 : 2)
      if (length(t) - i + 1 < need) t = substr(t, 1, i - 1)
      break
    }
  }
  return t "\342\200\246"
}
'

# data/projects.md as one line per registered project: the entry line's name
# and bracketed posture exactly as written (bin/fm-project-mode.sh owns that
# grammar) plus the first clause of its description, then any indented "sub"
# line, which is short routing data. Other lines - headings, prose - are
# counted, not printed, and the full file is one printed command away.
print_projects_compact() {
  local path=$1
  subsection "data/projects.md"
  if [ ! -f "$path" ]; then
    printf 'ABSENT\n'
    return 0
  fi
  if [ ! -s "$path" ]; then
    printf '(present, empty)\n'
    return 0
  fi
  printf '(one line per project: name, posture, first clause of the description; full registry prose: cat %s)\n' "$path"
  LC_ALL=C awk -v cap="$PROJECT_CLAUSE_CAP" "$AWK_CUT_LIB"'
    /^- [^ ]+( \[[^]]*\])? - / {
      head = $0
      sub(/ - .*$/, "", head)
      desc = substr($0, length(head) + 4)
      if (match(desc, /;|[.] |: /)) desc = substr(desc, 1, RSTART - 1)
      print head " - " cut(desc, cap)
      shown++
      next
    }
    /^  sub / { print cut($0, cap + 20); next }
    /[^[:space:]]/ { other++ }
    END {
      if (!shown) print "(no project entry lines found)"
      if (other) printf "(%d other line(s) omitted)\n", other
    }
  ' "$path"
}

print_backlog_pointer() {
  printf 'Full task bodies remain available on demand: tasks-axi show <id> --full when compatible tasks-axi is available, or data/backlog.md.\n'
}

# A queued title line whose own text already marks it held or blocked. The
# manual renderer has no task model, so this is the only signal it gets, and it
# is the one tasks-axi's markdown backend writes: "(hold: ...)", "(hold-kind:
# ...)", and "blocked-by: ...". Bracket expressions rather than backslashes,
# because awk's -v applies escape processing before the regex is ever compiled.
MANUAL_KEEP_RE='[(]hold|blocked-by:'

print_backlog_manual_compact() {
  local path=$1 reason=$2
  printf 'compact backlog listing (%s; done rows omitted; every in-flight, held, and blocked title line kept; other queued bounded to %s; indented task bodies omitted)\n' \
    "$reason" "$QUEUED_LIMIT"
  awk -v max="$QUEUED_LIMIT" -v keep_re="$MANUAL_KEEP_RE" '
    function state_for_heading(line, heading) {
      heading = line
      sub(/^##[[:space:]]+/, "", heading)
      sub(/[[:space:]]+$/, "", heading)
      if (heading == "In flight") return "in_flight"
      if (heading == "Queued") return "queued"
      if (heading == "Done") return "done"
      return ""
    }
    /^##[[:space:]]+/ {
      state = state_for_heading($0)
      # The Done heading is recognized so its items are skipped, never printed.
      if (state != "" && state != "done") print $0
      next
    }
    state == "in_flight" && /^[-*][[:space:]]+/ { in_flight++; print $0; next }
    state == "done" && /^[-*][[:space:]]+/ { done_total++; next }
    state == "queued" && /^[-*][[:space:]]+/ {
      queued_total++
      if ($0 ~ keep_re) { gated++; print $0; next }
      if (plain_shown < max) { plain_shown++; print $0 }
      next
    }
    END {
      plain_total = queued_total - gated
      if (in_flight + queued_total + done_total == 0) {
        print "(no backlog item title lines found)"
      } else {
        printf "(shown %d in-flight, %d held or blocked queued, %d of %d other queued title line(s); %d done row(s) omitted)\n", \
          in_flight, gated, plain_shown, plain_total, done_total
        if (plain_total > plain_shown) {
          printf "(%d more queued - raise FM_SESSION_START_QUEUED_LIMIT or read data/backlog.md for the rest)\n", plain_total - plain_shown
        }
      }
    }
  ' "$path"
}

# The bounded projection over the tasks-axi group listings, in one LC_ALL=C awk
# pass so every cap is a byte cap on every platform awk. Input is the listings
# themselves, each introduced by an "@@group <name>" line; the TOON header of
# each listing names its fields, so a row is read by field name, never by
# position, and a quoted title or hold reason that carries a comma cannot shift
# a column. tasks-axi already truncates a title and appends its own
# "(truncated, N chars total - use show <id> --full ...)" notice; the projection
# trims that to a plain ellipsis because the section prints the fetch command
# once. Rendering stays TOON-shaped like bin/fm-bearings-snapshot.sh, with a
# one-line note before each table and the fetch command after it.
# shellcheck disable=SC2016  # the awk program is single-quoted on purpose
BACKLOG_PROJECTION_AWK='
function flat(s) {
  gsub(/[[:cntrl:]]+/, " ", s)
  gsub(/  +/, " ", s)
  sub(/^ /, "", s)
  sub(/ $/, "", s)
  return s
}
function q(s) {
  if (s == "" || s ~ /^ | $/ || s == "true" || s == "false" || s == "null" ||
      s ~ /^-?[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/ || s ~ /[]:"\\[{},]/ || s ~ /^-/) {
    gsub(/\\/, "\\\\", s)
    gsub(/"/, "\\\"", s)
    return "\"" s "\""
  }
  return s
}
function toon_split(line, out,    n, i, c, field, inq, esc, len) {
  sub(/^[[:space:]]+/, "", line)
  n = 0; field = ""; inq = 0; esc = 0; len = length(line)
  for (i = 1; i <= len; i++) {
    c = substr(line, i, 1)
    if (inq) {
      if (esc) { field = field ((c == "n" || c == "r" || c == "t") ? "\n" : c); esc = 0 }
      else if (c == "\\") esc = 1
      else if (c == "\"") inq = 0
      else field = field c
    } else if (c == "\"") inq = 1
    else if (c == ",") { out[++n] = field; field = "" }
    else field = field c
  }
  out[++n] = field
  return n
}
function val(name) { return (name in col) ? row[col[name]] : "-" }
function title_of(raw, n,    t) {
  t = raw
  if (match(t, /\n[.][.][.] [(]truncated, [0-9]+ chars total/)) t = substr(t, 1, RSTART - 1) "\342\200\246"
  t = flat(t)
  return cut(t, n)
}
function first_sentence(raw,    s) {
  s = flat(raw)
  if (match(s, /[.!?]( |$)/)) s = substr(s, 1, RSTART)
  return cut(s, ask_cap)
}
function empty(v) { return v == "" || v == "-" || v == "none" }
BEGIN {
  nl = split(ENVIRON["FM_SESSION_START_LAPSED_IDS"], lapsed_list, "\n")
  for (i = 1; i <= nl; i++) if (lapsed_list[i] != "") lapsed_n++
}
/^@@group / { group = $2; rows = 0; skip = 0; next }
skip { next }
/^help\[/ { skip = 1; next }
/^[a-z_]+\[[0-9]+\]\{.*\}:$/ {
  header = $0
  sub(/^[^{]*\{/, "", header)
  sub(/\}:$/, "", header)
  nf = split(header, names, ",")
  delete col
  for (i = 1; i <= nf; i++) col[names[i]] = i
  rows = 1
  next
}
rows && /^  / {
  delete row
  toon_split($0, row)
  id = val("id"); kind = val("kind"); repo = val("repo"); state = val("state")
  hold = val("hold_kind")
  if (group == "in_flight") {
    in_flight[++in_flight_n] = q(id) "," q(kind) "," q(repo) "," q(empty(hold) ? "-" : hold) "," q(title_of(val("title"), title_cap))
    if (hold == "captain" && val("held") == "no" && !empty(val("hold_until"))) flight_lapsed_n++
  } else if (group == "held") {
    if (hold == "captain") {
      decisions[++decisions_n] = q(id) "," q(repo) "," q(title_of(val("title"), decision_title_cap)) "," q(first_sentence(val("hold_reason")))
    } else if (state != "in_flight") {
      other_n++
      if (empty(hold)) hold = empty(val("hold_until")) ? "unkinded" : "time-gated"
      if (!(hold in other_kind)) kind_order[++kinds_n] = hold
      other_kind[hold]++
      if (!(repo in other_repo)) repo_order[++repos_n] = repo
      other_repo[repo]++
    }
  } else if (group == "blocked") {
    blocked[++blocked_n] = q(id) "," q(repo) "," q(val("blocked_by")) "," q(title_of(val("title"), title_cap))
  } else if (group == "ready") {
    ready_total++
    if (ready_total <= queued_limit) ready[++ready_n] = q(id) "," q(repo) "," q(title_of(val("title"), title_cap))
  }
  next
}
{ rows = 0 }
/^count: / || /^(tasks|ready): 0 / { next }
group == "ready" && NF { ready_notes[++ready_notes_n] = $0 }
END {
  fetch_held = "tasks-axi list --file " path " --state held --fields hold_kind,hold_reason"
  printf "bounded backlog projection (tasks-axi; done rows and task bodies omitted; titles capped at %d bytes)\n", title_cap
  if (in_flight_n) {
    printf "in_flight[%d]{id,kind,repo,hold,title}:\n", in_flight_n
    for (i = 1; i <= in_flight_n; i++) print "  " in_flight[i]
  } else print "in_flight: []"
  if (decisions_n) {
    print "(live captain holds, in flight or queued; ask is the first sentence of the hold reason)"
    printf "decisions_waiting[%d]{id,repo,title,ask}:\n", decisions_n
    for (i = 1; i <= decisions_n; i++) print "  " decisions[i]
    print "fetch full hold reasons: " fetch_held
  } else print "decisions_waiting: []"
  if (flight_lapsed_n + lapsed_n) {
    print "(captain holds past their deadline: still unanswered, never dispatchable)"
    printf "lapsed: %d (%d queued, %d in flight)\n", flight_lapsed_n + lapsed_n, lapsed_n, flight_lapsed_n
    if (lapsed_n) print "list the queued ones: bin/fm-ready.sh --file " path " --lapsed"
    if (flight_lapsed_n) print "list the in-flight ones (held: no): tasks-axi list --file " path " --state in_flight --fields hold_kind,hold_reason,hold_until,held"
  }
  if (other_n) {
    line = ""
    for (i = 1; i <= kinds_n; i++) line = line (i > 1 ? ", " : "") kind_order[i] " " other_kind[kind_order[i]]
    printf "held_other[%d] (%s; not in flight, not captain decisions) by repo:", other_n, line
    for (i = 1; i <= repos_n; i++) printf " %s %d%s", repo_order[i], other_repo[repo_order[i]], (i < repos_n ? "," : "")
    printf "\nfetch those rows: %s\n", fetch_held
  }
  if (blocked_n) {
    printf "blocked[%d]{id,repo,blocked_by,title}:\n", blocked_n
    for (i = 1; i <= blocked_n; i++) print "  " blocked[i]
  } else print "blocked: []"
  if (ready_n) {
    print "(dispatchable now)"
    printf "ready[%d]{id,repo,title}:\n", ready_n
    for (i = 1; i <= ready_n; i++) print "  " ready[i]
    if (ready_total > ready_n) printf "(%d more queued - bin/fm-ready.sh --file %s)\n", ready_total - ready_n, path
  } else print "ready: []"
  for (i = 1; i <= ready_notes_n; i++) if (ready_notes[i] !~ /^ready_public_followups: 0 /) print ready_notes[i]
  print "fetch any full row: tasks-axi show <id> --full --file " path
}
'

print_backlog_tasks_axi_compact() {
  local path=$1 in_flight held blocked lapsed lapsed_ids ready err=
  if ! in_flight=$(tasks-axi list --file "$path" --state in_flight --fields "$BACKLOG_FIELDS" 2>&1); then
    err=${in_flight:-tasks-axi list --state in_flight failed}
  elif ! held=$(tasks-axi list --file "$path" --state held --fields "$BACKLOG_FIELDS" 2>&1); then
    err=${held:-tasks-axi list --state held failed}
  elif ! blocked=$(tasks-axi list --file "$path" --state queued --blocked --fields "$BACKLOG_FIELDS" 2>&1); then
    err=${blocked:-tasks-axi list --state queued --blocked failed}
  elif ! lapsed=$(fm_captain_hold_lapsed_rows "$path"); then
    err=${lapsed:-the lapsed captain hold listing failed}
  else
    lapsed_ids=$(fm_captain_hold_lapsed_row_ids "$lapsed")
    if ! ready=$(fm_captain_hold_ready "$path" "$LAPSED_POINTER" "$lapsed_ids"); then
      err=${ready:-the ready listing failed}
    fi
  fi
  if [ -z "$err" ]; then
    printf '@@group in_flight\n%s\n@@group held\n%s\n@@group blocked\n%s\n@@group ready\n%s\n' \
      "$in_flight" "$held" "$blocked" "$ready" |
      FM_SESSION_START_LAPSED_IDS="$lapsed_ids" LC_ALL=C awk \
        -v path="$path" -v queued_limit="$QUEUED_LIMIT" -v title_cap="$TITLE_CAP" \
        -v decision_title_cap="$DECISION_TITLE_CAP" -v ask_cap="$DECISION_ASK_CAP" \
        "$AWK_CUT_LIB$BACKLOG_PROJECTION_AWK"
    return 0
  fi
  printf 'tasks-axi compact listing failed; falling back to title-line rendering.\n'
  printf '%s\n' "$err"
  print_backlog_manual_compact "$path" "fallback"
  print_backlog_pointer
}

print_backlog_compact() {
  local path=$1 label=$2
  subsection "$label"
  if [ -f "$path" ]; then
    if [ -s "$path" ]; then
      if fm_tasks_axi_backend_available "$CONFIG"; then
        print_backlog_tasks_axi_compact "$path"
      elif fm_backlog_backend_manual "$CONFIG"; then
        print_backlog_manual_compact "$path" "manual backend"
        print_backlog_pointer
      else
        print_backlog_manual_compact "$path" "tasks-axi unavailable or incompatible"
        print_backlog_pointer
      fi
    else
      printf '(present, empty)\n'
    fi
  else
    printf 'ABSENT\n'
  fi
}

# The last STATUS_TAIL line(s) of one status log, each prefixed "status: ". The
# section heading printed by print_work_heading carries the cap, the
# wake-EVENT caveat, and the full log path pattern once for every task.
print_status_tail() {
  local status=$1 line
  # A crewmate writes its own status lines, so their length is unbounded: one
  # observed line ran 865 characters. Cap each one the way the wake digest's
  # OPEN DECISIONS section does; the lede carries the state word and the key,
  # and the full log path in the section heading reaches the rest.
  while IFS= read -r line || [ -n "$line" ]; do
    fm_cap_line_var "$line"
    printf 'status: %s\n' "$FM_LINE_CAP_LINE"
  done < <(tail -n "$STATUS_TAIL" "$status")
}

# One task's recovery fields from its meta in a single pass, with
# fm_meta_get's semantics (the last line for a key wins, its value is everything
# after the first "="), because a busy home has dozens of metas and a getter per
# field would cost several processes each inside a hook-bound startup.
# With "line" it prints only the first line: kind, mode, yolo, and pr.
print_meta_recovery_fields() {  # <meta-file> [line]
  LC_ALL=C awk -v only_line="${2:-}" '
    { key = $0; sub(/=.*/, "", key); last[key] = substr($0, length(key) + 2) }
    END {
      line = "kind=" ((last["kind"] != "") ? last["kind"] : "-")
      n = split("mode yolo pr", fields, " ")
      for (i = 1; i <= n; i++) if (last[fields[i]] != "") line = line " " fields[i] "=" last[fields[i]]
      print line
      if (only_line == "line") exit
      if (last["worktree"] != "") print "worktree=" last["worktree"]
      if (last["home"] != "") print "home=" last["home"]
    }
  ' "$1"
}

print_work_heading() {  # <label>
  subsection "$1"
  printf 'per task: the last %s status line(s), each capped at %s characters - wake-EVENT history, not current state\n' \
    "$STATUS_TAIL" "$FM_LINE_CAP_DEFAULT"
  printf 'fetch: older lines with tail -n 20 %s/<id>.status; every meta field with cat %s/<id>.meta; current state with bin/fm-crew-state.sh <id>\n' \
    "$STATE" "$STATE"
}

# print_fleet_pointers: the lean re-emit's FLEET STATE. Startup printed the
# inventory and the backlog projection, and a compaction changes neither, so
# this counts the recorded work, names the status logs without a meta, and
# prints the exact commands that show them, without listing the backlog or
# probing an endpoint.
print_fleet_pointers() {
  local meta status id tasks=0 orphans=0 orphan_ids='' home
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] && tasks=$((tasks + 1))
  done
  for status in "$STATE"/*.status; do
    [ -f "$status" ] || continue
    id=$(basename "$status" .status)
    [ -f "$STATE/$id.meta" ] && continue
    orphans=$((orphans + 1))
    [ "$orphans" -gt "$ORPHAN_ID_LIMIT" ] || orphan_ids="$orphan_ids $id"
  done
  printf 'work under way: %s task(s) recorded in %s/*.meta' "$tasks" "$STATE"
  if [ "$orphans" -gt 0 ]; then
    printf ', plus %s status log(s) without a meta:%s' "$orphans" "$orphan_ids"
    if [ "$orphans" -gt "$ORPHAN_ID_LIMIT" ]; then
      # shellcheck disable=SC2016 # The printed command expands in the reader's shell, not here.
      printf ' (%s more; list all: for s in %q/*.status; do [ -f "${s%%.status}.meta" ] || basename "$s" .status; done)' \
        "$((orphans - ORPHAN_ID_LIMIT))" "$STATE"
    fi
  fi
  printf '\nNot reprinted after a compaction; run one only when this turn needs it:\n'
  home=$(printf 'FM_HOME=%q' "$FM_HOME")
  printf '  fleet and backlog, bounded and local:  %s %q\n' "$home" "$SCRIPT_DIR/fm-bearings-snapshot.sh"
  printf '  one task'\''s current state:            %s %q <id>\n' "$home" "$SCRIPT_DIR/fm-crew-state.sh"
  printf '  dispatchable now:                     %s %q\n' "$home" "$SCRIPT_DIR/fm-ready.sh"
  printf '  one task'\''s record and wake events:   cat %q/<id>.meta; tail -n 20 %q/<id>.status\n' "$STATE" "$STATE"
  print_backlog_pointer
}

# endpoint_verdict <meta-file> <id>: one cheap presence read of the task's
# recorded endpoint. Sets ENDPOINT_WORD (alive, dead, or unknown) and
# ENDPOINT_DETAIL (the backend and window it read, or why it read none).
endpoint_verdict() {
  local meta=$1 id=$2 window target backend
  window=$(fm_meta_get "$meta" window)
  if [ -z "$window" ]; then
    ENDPOINT_WORD=unknown
    ENDPOINT_DETAIL='no window recorded'
    return 0
  fi
  target=$(fm_backend_target_of_meta "$meta")
  backend=$(fm_backend_of_meta "$meta")
  ENDPOINT_DETAIL="backend=$backend window=$window"
  if ! fm_backend_target_exists "$backend" "${target:-$window}" "fm-$id"; then
    ENDPOINT_WORD=dead
  elif fm_backend_endpoint_agentless "$backend" "${target:-$window}"; then
    ENDPOINT_WORD=dead
    ENDPOINT_DETAIL="$ENDPOINT_DETAIL, no agent in it"
  else
    ENDPOINT_WORD=alive
  fi
}

# task_is_waiting <meta-file> <status-file>: 0 when a ship or scout's worker
# last reported done, paused, or captain-held, read past firstmate's own memos
# through bin/fm-classify-lib.sh, so it is waiting on a merge, the captain, or
# an external event rather than asking this turn for anything.
task_is_waiting() {
  local line
  [ "$(fm_meta_get "$1" kind)" != secondmate ] || return 1
  line=$(last_status_line "$2")
  [ -n "$line" ] || return 1
  [ "$(status_line_verb "$line")" = 'done' ] || status_is_paused_or_captain_held "$line"
}

# print_fleet_inventory: the full digest's FLEET STATE - the bounded backlog
# projection, then every task's recovery fields, endpoint presence, and last
# status line, then the status logs that have no meta.
print_fleet_inventory() {
  local meta id status line META_FOUND ORPHAN_STATUS_FOUND
  local -a waiting=()
  print_backlog_compact "$DATA/backlog.md" "data/backlog.md"

  # The fields recovery reads first (AGENTS.md section 5): what the task is, how
  # it ships, its PR, where its work lives, whether its endpoint is there, and its
  # last wake event. Every other meta field is one printed command away.
  print_work_heading "Work under way (state/*.meta: kind, mode, yolo, pr, worktree, endpoint presence, last status)"
  META_FOUND=0
  for meta in "$STATE"/*.meta; do
    [ -f "$meta" ] || continue
    META_FOUND=1
    id=$(basename "$meta" .meta)
    status="$STATE/$id.status"
    endpoint_verdict "$meta" "$id"
    if [ -f "$status" ] && task_is_waiting "$meta" "$status"; then
      line=$(tail -n 1 "$status")
      fm_cap_line_var "$line" "$WAITING_STATUS_CAP"
      waiting+=("- $id: $(print_meta_recovery_fields "$meta" line); endpoint $ENDPOINT_WORD; $FM_LINE_CAP_LINE")
      continue
    fi
    printf '\n--- %s ---\n' "$id"
    print_meta_recovery_fields "$meta"
    printf 'endpoint: %s (%s)\n' "$ENDPOINT_WORD" "$ENDPOINT_DETAIL"
    if [ -f "$status" ]; then
      print_status_tail "$status"
    else
      printf 'status: (no status file yet)\n'
    fi
  done
  [ "$META_FOUND" -eq 1 ] || printf '(none)\n'
  if [ "${#waiting[@]}" -gt 0 ]; then
    subsection "Waiting (the worker last reported done, paused, or captain-held): one line each"
    printf 'per task: kind, mode, yolo, pr, endpoint presence, and its last status line capped at %s characters; its worktree and the rest of its block: cat %s/<id>.meta\n' \
      "$WAITING_STATUS_CAP" "$STATE"
    printf '%s\n' "${waiting[@]}"
  fi

  ORPHAN_STATUS_FOUND=0
  for status in "$STATE"/*.status; do
    [ -f "$status" ] || continue
    id=$(basename "$status" .status)
    [ -f "$STATE/$id.meta" ] && continue
    if [ "$ORPHAN_STATUS_FOUND" -eq 0 ]; then
      print_work_heading "Orphan status logs (state/*.status without matching .meta)"
    fi
    ORPHAN_STATUS_FOUND=1
    printf '\n--- %s ---\n' "$id"
    print_status_tail "$status"
  done
  if [ "$ORPHAN_STATUS_FOUND" -eq 0 ]; then
    subsection "Orphan status logs (state/*.status without matching .meta)"
    printf '(none)\n'
  fi
}

# print_restart_task: one task's lines in the MACHINE RESTART section.
print_restart_task() {  # <id>
  local id=$1 meta kind mode pr validation conv last
  meta="$STATE/$id.meta"
  kind=$(fm_meta_get "$meta" kind)
  mode=$(fm_meta_get "$meta" mode)
  pr=$(fm_meta_get "$meta" pr)
  if [ -n "$(fm_meta_get "$meta" agent_view_id)" ]; then
    conv="resumes its background session"
  elif fm_harness_session_resumable "$STATE" "$id"; then
    conv="resumes its conversation"
  else
    conv="starts fresh: $FM_HARNESS_SESSION_REASON"
  fi
  printf -- '- %s: %s%s%s; %s\n' "$id" "${kind:-ship}" "${mode:+ $mode}" "${pr:+ pr=$pr}" "$conv"
  validation=$(fm_restart_record_get "$STATE" "validation.$id")
  case "$validation" in
    '') ;;
    unchecked) printf '  validation: not checked at startup; revive asks no-mistakes and tells the worker what to run first\n' ;;
    none,none) printf '  validation: no run on its branch\n' ;;
    *) printf '  validation: run %s, next action %s (revive tells the worker exactly what to run first)\n' "${validation%%,*}" "${validation#*,}" ;;
  esac
  if [ -f "$STATE/$id.status" ]; then
    last=$(tail -n 1 "$STATE/$id.status" 2>/dev/null)
    fm_cap_line_var "$last"
    printf '  last status: %s\n' "$FM_LINE_CAP_LINE"
  fi
}

# print_restart_section: the MACHINE RESTART section (see the header). Silent
# when the machine did not restart and no restart's workers are still stopped.
print_restart_section() {
  local locked=1 rec detected id key pilots=0 others=0
  local -a stopped=() secondmates=() before=() unarmed=()
  [ "$READ_ONLY" -eq 0 ] || locked=0
  fm_restart_observe "$STATE" "$locked"
  rec=$(fm_restart_record_path "$STATE")
  if [ "$FM_RESTART_VERDICT" = restarted ] && [ "$locked" -eq 0 ]; then
    section "MACHINE RESTART"
    printf 'The machine restarted since the last locked session start (kernel boot id changed).\n'
    printf 'This read-only session records nothing; the session holding the lock lists the\n'
    printf 'workers it stopped. Work under way below shows each stopped endpoint as dead.\n'
    return 0
  fi
  [ -f "$rec" ] || return 0
  for key in task stopped_before unarmed; do
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if [ "$(fm_meta_get "$STATE/$id.meta" kind)" = secondmate ]; then
        secondmates+=("$id")
      else
        if [ -n "$(fm_meta_get "$STATE/$id.meta" agent_view_id)" ]; then pilots=1; else others=1; fi
        case "$key" in
          task) stopped+=("$id") ;;
          stopped_before) before+=("$id") ;;
          unarmed) unarmed+=("$id") ;;
        esac
      fi
    done < <(fm_restart_stopped_tasks "$STATE" "$key")
  done
  [ "${#stopped[@]}" -gt 0 ] || [ "${#secondmates[@]}" -gt 0 ] \
    || [ "${#before[@]}" -gt 0 ] || [ "${#unarmed[@]}" -gt 0 ] || return 0
  detected=$(fm_restart_record_get "$STATE" detected)
  section "MACHINE RESTART"
  printf 'The machine restarted (noticed %s). Every local copy is untouched, and\n' "${detected:-at an earlier session start}"
  printf 'nothing brings a worker back on its own.\n'
  if [ "$LEAN_REEMIT" -eq 1 ]; then
    # After a compaction the conversation summary still holds the per-task
    # detail the session start printed, so the list is ids only.
    [ "${#stopped[@]}" -eq 0 ] || printf 'still stopped by it: %s\n' "${stopped[*]}"
    [ "${#secondmates[@]}" -eq 0 ] \
      || printf 'secondmates: %s - the startup secondmate check brings these back.\n' "${secondmates[*]}"
    [ "${#before[@]}" -eq 0 ] \
      || printf 'already stopped before it (revive --stopped-by-restart leaves these): %s\n' "${before[*]}"
    [ "${#unarmed[@]}" -eq 0 ] \
      || printf 'stopped, by it or before it cannot be told (revive --stopped-by-restart leaves these): %s\n' "${unarmed[*]}"
    printf 'per task: kind and PR with cat %s/<id>.meta, last status with tail -n 1 %s/<id>.status; revive tells each worker what to run first\n' \
      "$STATE" "$STATE"
  else
    print_restart_lists
  fi
  print_restart_commands
}

# print_restart_lists: the session start's per-task MACHINE RESTART listing.
print_restart_lists() {
  local id
  if [ "${#stopped[@]}" -gt 0 ]; then
    printf 'These workers stopped with it and are still stopped:\n'
    for id in "${stopped[@]}"; do
      print_restart_task "$id"
    done
  fi
  if [ "${#secondmates[@]}" -gt 0 ]; then
    printf 'secondmates: %s - the startup secondmate check brings these back (NETWORK CHECKS below).\n' "${secondmates[*]}"
  fi
  if [ "${#before[@]}" -gt 0 ]; then
    printf 'Already stopped before the restart (a deliberate stop retired its busy generation),\n'
    printf 'so revive --stopped-by-restart leaves these alone:\n'
    for id in "${before[@]}"; do
      print_restart_task "$id"
    done
  fi
  if [ "${#unarmed[@]}" -gt 0 ]; then
    printf 'Stopped, but whether by the restart or already before it cannot be told, because\n'
    printf 'its harness keeps no busy generation, so revive --stopped-by-restart leaves these alone:\n'
    for id in "${unarmed[@]}"; do
      print_restart_task "$id"
    done
  fi
}

# print_restart_commands: the revive commands both MACHINE RESTART forms end with.
print_restart_commands() {
  if [ "${#stopped[@]}" -gt 0 ]; then
    printf 'bring every one back: FM_HOME=%q %q revive --stopped-by-restart\n' "$FM_HOME" "$SCRIPT_DIR/fm-control.sh"
  fi
  if [ "${#stopped[@]}" -gt 0 ] || [ "${#before[@]}" -gt 0 ] || [ "${#unarmed[@]}" -gt 0 ]; then
    printf 'bring chosen ones back: FM_HOME=%q %q revive <id> [<id>...]\n' "$FM_HOME" "$SCRIPT_DIR/fm-control.sh"
  fi
  [ "$others" -eq 0 ] || printf 'add --fresh to start a worker from its instructions instead of its conversation.\n'
  [ "$others" -eq 0 ] || [ "$pilots" -eq 0 ] \
    || printf '%s\n' '--fresh does not apply to agent-view pilot workers, so give it only the chosen ids of the others.'
}

hash_file_sha256() {
  local file=$1 digest
  [ -f "$file" ] || return 1
  if command -v shasum >/dev/null 2>&1; then
    digest=$(shasum -a 256 "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$file" 2>/dev/null | awk '
      length($1) == 64 && $1 !~ /[^[:xdigit:]]/ { print "sha256:" $1; found=1; exit }
      END { if (!found) exit 1 }
    ') && [ -n "$digest" ] && { printf '%s\n' "$digest"; return 0; }
  fi
  return 1
}

# The baseline describes instructions this true session started with, not the
# most recently emitted instructions. It is intentionally immutable for this
# lock owner: every later stale-context rebuild needs the current file again.
write_agents_baseline() {  # <lock-pid> <agents-hash>
  local lock_pid=$1 agents_hash=$2 tmp
  [ -n "$lock_pid" ] && [ -n "$agents_hash" ] || return 1
  tmp=$(mktemp "$STATE/.session-start-agents-baseline.XXXXXX" 2>/dev/null) || return 1
  if printf '%s\n%s\n' "$lock_pid" "$agents_hash" > "$tmp" 2>/dev/null \
    && mv -f "$tmp" "$AGENTS_BASELINE_FILE" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

agents_baseline_drifted() {  # <rebuilding-session-pid>
  local lock_pid=$1 baseline_pid baseline_hash current_hash
  [ -f "$AGENTS_BASELINE_FILE" ] && [ ! -L "$AGENTS_BASELINE_FILE" ] || return 0
  baseline_pid=$(sed -n '1p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  baseline_hash=$(sed -n '2p' "$AGENTS_BASELINE_FILE" 2>/dev/null || true)
  current_hash=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
  [ -n "$current_hash" ] || return 0
  [ "$baseline_pid" = "$lock_pid" ] && [ "$baseline_hash" = "$current_hash" ] && return 1
  return 0
}

# Only run-tier source pairs with both a stale native instruction cache and a
# working Firstmate delivery path arrive here. Claude fresh-reads on reset, and
# Codex has no tracked interactive reset delivery path.
agents_refresh_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  case "$PRIMARY_HARNESS:$SESSION_SOURCE" in
    pi:compact|pi-signed:compact) ;;
    *) return 1 ;;
  esac
  agents_baseline_drifted "$lock_pid"
}

print_agents_refresh_if_required() {  # <rebuilding-session-pid>
  local lock_pid=$1
  agents_refresh_required "$lock_pid" || return 0
  section "CURRENT AGENTS.md - INSTRUCTION REFRESH"
  if [ -f "$FM_ROOT/AGENTS.md" ]; then
    cat <<'EOF'
The complete on-disk AGENTS.md below supersedes the instruction copy this session
started with. Apply it as the current Firstmate instruction contract.

EOF
    cat "$FM_ROOT/AGENTS.md"
  else
    printf 'The original AGENTS.md baseline no longer matches, but the current file is absent.\n'
  fi
}

AGENTS_START_HASH=
if [ "$REEMIT" -eq 0 ] && [ "$SESSION_SOURCE" = startup ]; then
  AGENTS_START_HASH=$(hash_file_sha256 "$FM_ROOT/AGENTS.md" 2>/dev/null || true)
fi

LEAN_REEMIT=0
if [ "$REEMIT" -eq 1 ]; then
  case "$SESSION_SOURCE" in ''|compact) LEAN_REEMIT=1 ;; esac
fi

if [ "$REEMIT" -eq 1 ]; then
  section "SESSION START (CONTEXT RE-EMIT) - $FM_HOME"
  # First, so it survives a preview: see --reemit in the header.
  cat <<'EOF'
This session already took the helm at its own startup and has only lost its
context. READ ALL OF THIS RE-EMIT BEFORE ACTING: it carries this turn's queued
wakes, status lines printed only once, the supervision block, and the captain's
preferences. If only a preview of it arrived and the full output was saved to a
file, read that whole file first.
Lock ownership is re-verified below, but the sweeps startup already reconciled -
project clone refresh, secondmate convergence and liveness, PR-check migration,
pending remote handoff retry, X-mode artifact writes, and stale Herdr child
cleanup - are NOT repeated. Queued wakes ARE still drained: they arrived after
startup and are this turn's work.
EOF
  if [ "$LEAN_REEMIT" -eq 1 ]; then
    printf 'What a compaction leaves unchanged is a pointer here, with the command that\nprints it.\n'
  else
    printf 'No conversation summary survives a /clear, so the durable records below are\nreprinted as at startup.\n'
  fi
else
  section "SESSION START - $FM_HOME"
fi
# --- 1. lock -----------------------------------------------------------
stage lock
subsection "LOCK"
LOCK_OUT=$("$SCRIPT_DIR/fm-lock.sh" 2>&1)
LOCK_RC=$?
printf '%s\n' "$LOCK_OUT"
READ_ONLY=0
if [ "$LOCK_RC" -ne 0 ]; then
  READ_ONLY=1
  BAR='●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━'
  {
    printf '%s\n' "$BAR"
    printf '●  READ-ONLY SESSION - FLEET LOCK OWNERSHIP WAS NOT VERIFIED\n'
    printf '●  %s\n' "$LOCK_OUT"
    printf '●  Skipping every mutating step: PR-check migration, stale Herdr child cleanup,\n'
    printf '●  secondmate convergence, secondmate liveness, pending remote handoff retry,\n'
    printf '●  X-mode artifacts, fleet sync, and wake-queue drain. Detect-only bootstrap\n'
    printf '●  diagnostics and the rest of this read-only-safe digest still ran below.\n'
    printf '●  Operate read-only until this resolves - do not spawn, steer, merge, or\n'
    printf '●  otherwise mutate fleet state from this session.\n'
    printf '%s\n' "$BAR"
  }
fi
# The harness pid this session is identified by: the same value fm-lock.sh just
# wrote into the lock, from the same ancestry walk.
SESSION_HARNESS_PID=$(fm_harness_ancestry_pid 2>/dev/null || true)
print_agents_refresh_if_required "$SESSION_HARNESS_PID"

if [ "$READ_ONLY" -eq 0 ]; then
  if [ "$REEMIT" -eq 0 ]; then
    rm -f "$COMPLETION_FILE" 2>/dev/null || true
  fi
  fm_trace_context_session_start "$CONFIG" "$STATE/.trace-context-effective"
  # Publish this session's cross-session inbox so a board that records a
  # captain's answer can nudge this session awake instead of leaving the answer
  # for the next board poll. ONLY THE LOCK HOLDER PUBLISHES, which is why the
  # call sits inside this block: several sessions can share one home's cwd and
  # nothing in the harness registry distinguishes the real primary among them,
  # so lock ownership is the one signal that already answers it. Silent and
  # non-fatal on every path - a harness with no such inbox publishes nothing,
  # and the board poll remains the answer's only content path either way
  # (bin/fm-inbox-post.sh owns the record format and the wire frame).
  "$SCRIPT_DIR/fm-inbox-post.sh" --publish >/dev/null 2>&1 || true
  # Register this session's identity for the same board, for the same reason and
  # under the same lock-holder-only rule (see the record's contract in the header
  # above). A decline prints what could not be confirmed and writes nothing.
  if [ "$PRIMARY_HARNESS" = claude ]; then
    if ! BOARD_SESSION_OUT=$(fm_board_session_publish \
      "$STATE" "$SESSION_HARNESS_PID" 2>/dev/null); then
      printf 'BOOTSTRAP_INFO: this session is not registered for board wake-ups: %s\n' \
        "${BOARD_SESSION_OUT:-the session registry could not be read}"
    fi
  fi
  # Every network call this session start owes is launched HERE, detached and
  # bounded, so it runs concurrently with the whole digest below instead of in
  # front of it. Step 7 harvests whatever it has finished, without ever waiting.
  # --reemit passes --locked 0 for the same reason it runs bootstrap detect-only:
  # this process already ran the mutating sweeps at its own startup, so only the
  # read-only GitHub-auth probe is owed. A read-only session starts nothing at
  # all: it holds no mutation authority for the sweeps, and it must not spawn,
  # steer, or merge anyway, so it has no action left for an auth verdict to gate.
  NETWORK_STAGE_LOCKED=1
  [ "$REEMIT" -eq 0 ] || NETWORK_STAGE_LOCKED=0
  "$SCRIPT_DIR/fm-startup-network.sh" start \
    --locked "$NETWORK_STAGE_LOCKED" --harvest-pid $$ >/dev/null 2>&1 || true
fi

# --- 2. bootstrap --------------------------------------------------------
# FM_BOOTSTRAP_NETWORK=skip on every path: bootstrap's own network half is what
# the deferred stage above is running right now, and running it twice would both
# re-block this digest and race the worker's sweeps against themselves.
stage bootstrap
subsection "BOOTSTRAP"
if [ "$READ_ONLY" -eq 1 ]; then
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
elif [ "$REEMIT" -eq 1 ]; then
  BOOT_OUT=$(FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_LOCKED=1 FM_BOOTSTRAP_NETWORK=skip \
    FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1)
else
  BOOT_OUT=$(
    "$SCRIPT_DIR/fm-herdr-session-cleanup.sh" 2>&1 || true
    FM_BOOTSTRAP_NETWORK=skip FM_TASKS_AXI_COMPATIBLE="$TASKS_AXI_COMPATIBLE" \
      "$SCRIPT_DIR/fm-bootstrap.sh" 2>&1
  )
fi
if [ -n "$BOOT_OUT" ]; then
  printf '%s\n' "$BOOT_OUT"
else
  printf '(silent - all good)\n'
fi

# --- 3. inactive outcomes + wake-drain -----------------------------------
# The existing locked session-start path runs the same local inactive-outcome
# reconciliation as the watcher poll before it presents the resulting durable
# wake, without adding a daemon or external-network call.
# Presented records are this turn's first work queue and remain durable until
# post-handling acknowledgement. The drain's separate OPEN DECISIONS section
# remains actionable even when that queue is empty (AGENTS.md sections 3 and 8).
# The drain also runs fm-guard.sh internally on the locked path, so the
# tangle/watcher-liveness alarms land right here too, ahead of the bulk digest
# below. The read-only path never touches the queue because it lacks mutation
# authority, and another session may be actively handling it. It still runs
# fm-guard.sh directly with non-mutating advisory text, so the same alarms
# surface without repair commands.
stage wake-queue
subsection "WAKE QUEUE"
if [ "$READ_ONLY" -eq 1 ]; then
  QLEN=0
  [ -s "$STATE/.wake-queue" ] && QLEN=$(grep -c . "$STATE/.wake-queue" 2>/dev/null || printf '0')
  printf 'skipped (read-only session) - %s record(s) remain queued because this session lacks verified fleet-lock ownership.\n' "$QLEN"
  GUARD_OUT=$(FM_GUARD_READ_ONLY=1 "$SCRIPT_DIR/fm-guard.sh" 2>&1)
  [ -n "$GUARD_OUT" ] && printf '%s\n' "$GUARD_OUT"
else
  INACTIVE_OUT=$(FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$SCRIPT_DIR/fm-inactive-reconcile.sh" scan --startup 2>&1) || INACTIVE_OUT=
  if [ -n "$INACTIVE_OUT" ]; then
    printf 'inactive outcome reconciliation: %s\n' "$INACTIVE_OUT"
  fi
  DRAIN_OUT=$("$SCRIPT_DIR/fm-wake-drain.sh" 2>&1)
  if [ -n "$DRAIN_OUT" ]; then
    printf '%s\n' "$DRAIN_OUT"
  else
    printf '(no queued wakes)\n'
  fi
fi

# --- 4. supervision operating instructions ----------------------------------
stage supervision-instructions
AFK_PRESENT=0
[ -e "$STATE/.afk" ] && AFK_PRESENT=1
X_MODE_PRESENT=0
[ -f "$CONFIG/x-mode.env" ] && X_MODE_PRESENT=1

if [ "$PRIMARY_HARNESS" = pi ] || [ "$PRIMARY_HARNESS" = pi-signed ]; then
  PI_EXT="$FM_ROOT/.pi/extensions/fm-primary-pi-watch.ts"
  PI_TURNEND_EXT="$FM_ROOT/.pi/extensions/fm-primary-turnend-guard.ts"
  PI_WATCH_MARKER="$STATE/.pi-watch-extension-loaded"
  PI_TURNEND_MARKER="$STATE/.pi-turnend-extension-loaded"
  PI_LOCK="$STATE/.lock"
  PI_RESTART_COMMAND=$PRIMARY_HARNESS
  [ "$PRIMARY_HARNESS" != pi ] || PI_RESTART_COMMAND='plain pi'
  PI_WATCH_VERSION=$(fm_pi_extension_version "$PI_EXT" || printf '')
  PI_TURNEND_VERSION=$(fm_pi_extension_version "$PI_TURNEND_EXT" || printf '')
  if ! fm_pi_extension_loaded "$PI_WATCH_MARKER" "$PI_WATCH_VERSION" "$PI_LOCK" \
    || ! fm_pi_extension_loaded "$PI_TURNEND_MARKER" "$PI_TURNEND_VERSION" "$PI_LOCK"; then
    printf 'PI_WATCH_EXTENSION: not loaded - approve Pi project trust once per clone, then restart %s so %s and %s auto-load for turn-end guard and background wake coverage; use -e %s -e %s only if project hooks are not trusted\n' "$PI_RESTART_COMMAND" "$PI_TURNEND_EXT" "$PI_EXT" "$PI_TURNEND_EXT" "$PI_EXT"
  fi
fi
"$SCRIPT_DIR/fm-supervision-instructions.sh" \
  --harness "$PRIMARY_HARNESS" \
  --read-only "$READ_ONLY" \
  --afk "$AFK_PRESENT" \
  --x-mode "$X_MODE_PRESENT"

# --- 5. read-once contract -------------------------------------------------
# Ahead of the two digests it governs, not after them: a truncated tail is
# exactly what drops a closing reminder, and this contract is what stops the
# next turn from re-reading everything the digest just printed. Because it now
# arrives BEFORE its subject, it also names the one condition that voids it -
# a stage that never ran, which the truncation banner names by stage.
stage read-once
section "READ-ONCE CONTRACT"
if [ "$LEAN_REEMIT" -eq 1 ]; then
  cat <<'EOF'
This re-emit prints in full only what the turn after a compaction acts on:
the lock, bootstrap, wake queue, supervision block, any machine-restart recovery,
away mode, public commitments, network checks, data/captain.md, and
data/captain-shared.md. Trust them and do NOT re-read those sources.
The fleet inventory, the backlog, data/projects.md, data/secondmates.md, and
data/learnings.md are NOT reprinted: each has one line below with the exact
command that prints it. Run one only when this turn needs that detail.
If a STARTUP TRUNCATED banner named a stage that never ran, that stage's sources
were never emitted and must be reconciled before acting on anything they show.
EOF
else
cat <<'EOF'
Everything below is printed for this session start, in full or as a bounded
projection: the recovery fields of every state/*.meta, the last line of every
state/*.status, a bounded data/backlog.md projection, one line per
data/projects.md project, and data/secondmates.md, data/captain.md,
data/captain-shared.md, and data/learnings.md in full.
Trust it. Do NOT re-read any of them after reading this digest, and do NOT
bulk-read data/backlog.md or state/*.status: re-reading everything defeats the
entire point of this command.
Every bounded section prints the one command that fetches what it left out;
run that command on demand, only when this turn needs that detail.

Go to a source directly only when:
  - this digest flagged it ABSENT (then rebuild or create it per AGENTS.md),
  - its contents looked unparseable or corrupt,
  - this turn needs detail a bounded section left out (run its printed fetch
    command: full task bodies and hold reasons, parked rows, lapsed holds,
    queued rows past the bound, older or capped status lines, other meta
    fields, or the full project registry prose),
  - the NETWORK CHECKS section reported its checks still IN PROGRESS and this
    turn needs their verdict (bin/fm-startup-network.sh report),
  - or a STARTUP TRUNCATED banner named the stage that would have printed it, in
    which case that stage's sources were never emitted and must be reconciled.
EOF
fi

# --- 6. fleet-state digest ---------------------------------------------
# Before CONTEXT: see this file's ORDERING note. Live fleet identity is what a
# truncated tail must never take.
stage fleet-state
print_restart_section
section "FLEET STATE"
if [ "$LEAN_REEMIT" -eq 1 ]; then
  print_fleet_pointers
else
  print_fleet_inventory
fi

subsection "AFK"
if [ -e "$STATE/.afk" ]; then
  printf 'present - away-mode supervision is active; the daemon owns the watcher.\n'
else
  printf 'absent\n'
fi

# Public commitments made through the myfirstmate relay. A promise to reply in a
# public thread must survive compaction and restart, so it is surfaced from disk
# here rather than from conversation memory. fm-public-followup-lib.sh owns both
# gates: a home that never opted into the relay runs one [ -f ] test, prints no
# subsection, and never reaches fm-public-followup.sh.
if fm_pf_relay_active "$FM_HOME" \
  && { fm_pf_has_registrations "$STATE" || fm_pf_has_events "$STATE"; }; then
  PUBLIC_FOLLOWUP=$("$SCRIPT_DIR/fm-public-followup.sh" pending 2>/dev/null) || PUBLIC_FOLLOWUP=
  if [ -n "$PUBLIC_FOLLOWUP" ]; then
    subsection "Public commitments awaiting delivery"
    printf '%s\n' "$PUBLIC_FOLLOWUP"
    printf '\nEach line is a public reply this home still owes. Reconcile terminal results with\n'
    printf '%s/bin/fm-public-followup.sh consume, then deliver a ready one with\n' "$FM_ROOT"
    printf '%s/bin/fm-public-followup.sh deliver <id>. Load fmx-respond for the procedure.\n' "$FM_ROOT"
  fi
fi

# --- 7. network checks ------------------------------------------------------
# Deliberately here and not later: these lines are actionable (a stuck clone, a
# secondmate that could not be relaunched, broken GitHub auth), and the section
# after this one is the curated memory a truncated tail is meant to take first.
# Deliberately here and not earlier: this is the last point in the digest, so the
# worker started at step 1 has had the whole composition above to finish in. It
# is a NON-BLOCKING read either way - whatever the worker has published by now is
# printed, and whatever it has not is named as not yet confirmed.
stage network-checks
section "NETWORK CHECKS"
if [ "$READ_ONLY" -eq 1 ]; then
  printf 'skipped (read-only session) - GitHub authentication, project clone refresh,\n'
  printf 'secondmate liveness and convergence, and pending handoff delivery were not run.\n'
  printf 'They need the fleet lock, and this session must not spawn, steer, or merge, so it\n'
  printf 'has no action they would gate. The session holding the lock runs them.\n'
else
  "$SCRIPT_DIR/fm-startup-network.sh" harvest --pid $$ 2>&1 || true
fi

# --- 8. context digest -----------------------------------------------------
# Last of the bulk sections deliberately: curated memory is stable session to
# session, already governed by config/startup-memory-budget, and recoverable
# with one targeted read, so it is the cheapest thing for a truncated tail to
# take (see this file's ORDERING note).
stage context
section "CONTEXT"
if [ "$LEAN_REEMIT" -eq 1 ]; then
  printf 'Not reprinted after a compaction; each is one command away:\n'
  print_file_pointer "$DATA/projects.md" "data/projects.md"
  print_file_pointer "$DATA/secondmates.md" "data/secondmates.md"
  print_file_pointer "$DATA/learnings.md" "data/learnings.md"
else
  print_projects_compact "$DATA/projects.md"
  print_file_or_absent "$DATA/secondmates.md" "data/secondmates.md"
fi
print_file_or_absent "$DATA/captain.md" "data/captain.md"
print_file_or_absent "$DATA/captain-shared.md" "data/captain-shared.md (shared, main-authoritative, read-only in secondmate homes)"
[ "$LEAN_REEMIT" -eq 1 ] || print_file_or_absent "$DATA/learnings.md" "data/learnings.md"

# --- 9. closing reminder -----------------------------------------------
stage next-step
section "NEXT STEP"
if [ "$READ_ONLY" -eq 1 ]; then
  cat <<'EOF'
This session did not acquire the fleet lock. Stay read-only: do not arm,
drain, spawn, steer, merge, or repair fleet state from here. Only a session
with verified fleet-lock ownership may perform mutable follow-up.

EOF
elif [ "$AFK_PRESENT" -eq 1 ]; then
  cat <<'EOF'
Away mode is active. Follow the supervision operating instructions block above:
load /afk and ensure the daemon is running, because the daemon owns watcher
supervision.

EOF
elif [ -f "$CONFIG/x-mode.env" ]; then
  cat <<EOF
Follow the supervision operating instructions block above for harness '$PRIMARY_HARNESS'.
X mode is active, so the emitted block's cadence instruction applies.
This script never starts supervision itself.

EOF
else
cat <<EOF
Follow the supervision operating instructions block above for harness '$PRIMARY_HARNESS'.
This script never starts supervision itself.

EOF
fi
cat <<'EOF'
The digest above is complete for this session start. The READ-ONCE CONTRACT
section near the top of it governs what may still be read from disk.
EOF

if [ "$READ_ONLY" -eq 0 ] && [ "$REEMIT" -eq 0 ]; then
  COMPLETION_RECORDED=0
  COMPLETION_PID=$(cat "$STATE/.lock" 2>/dev/null || true)
  case "$COMPLETION_PID" in
    ''|*[!0-9]*) COMPLETION_PID= ;;
  esac
  COMPLETION_TMP=$(mktemp "$STATE/.session-start-complete.XXXXXX" 2>/dev/null || true)
  if [ -n "$COMPLETION_PID" ] && [ -n "$COMPLETION_TMP" ] \
    && printf '%s\n' "$COMPLETION_PID" > "$COMPLETION_TMP" 2>/dev/null \
    && mv -f "$COMPLETION_TMP" "$COMPLETION_FILE" 2>/dev/null; then
    COMPLETION_RECORDED=1
  else
    [ -z "$COMPLETION_TMP" ] || rm -f "$COMPLETION_TMP" 2>/dev/null || true
    printf '\nSESSION_START_COMPLETION: not recorded - the next clear or compact will run a full startup.\n'
  fi
  if [ "$SESSION_SOURCE" = startup ] && [ "$COMPLETION_RECORDED" -eq 1 ] && [ -n "$AGENTS_START_HASH" ]; then
    if ! write_agents_baseline "$COMPLETION_PID" "$AGENTS_START_HASH"; then
      printf '\nSESSION_START_AGENTS_BASELINE: not recorded - a later supported rebuild will re-emit AGENTS.md.\n'
    fi
  fi
fi

exit 0
