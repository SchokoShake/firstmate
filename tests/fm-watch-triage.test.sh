#!/usr/bin/env bash
# tests/fm-watch-triage.test.sh - the always-on wake triage built into
# bin/fm-watch.sh and the shared classifier (bin/fm-classify-lib.sh). The watcher
# now absorbs the benign majority of wakes in bash and exits ONLY on an actionable
# wake, so firstmate's LLM re-arms once per actionable event instead of once per
# wake. These tests cover the classifier predicates as pure functions, then drive
# a real fm-watch.sh subprocess to assert the behavioral contract:
# provably-working no-verb wakes absorbed (no exit, no queue entry, suppressor
# advanced, beacon fresh), stopped-crew no-verb wakes surfaced (queue + exit),
# provably-working stale panes absorbed-then-escalated past the threshold,
# terminal-looking stale status lines overridden by an active run, the heartbeat
# backstop fail-safe, and afk coherence (no double-triage while the away-mode
# daemon owns supervision).
#
# Daemon-side classification/injection lives in fm-daemon.test.sh; watcher/lock
# liveness in fm-watcher-lock.test.sh; the durable-queue safety matrix in
# fm-wake-queue.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-classify-lib.sh"

WATCH="$ROOT/bin/fm-watch.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-watch-triage-tests)

ack_stopped_cycle() {  # <state>
  local state=$1 err sequence generation
  err="$state/.test-cycle-drain.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2> "$err" || return 1
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  rm -f "$err"
  [ -n "$sequence" ] && [ -n "$generation" ] || return 1
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" \
    --recovery-generation "$generation"
}

# Common watcher knobs: tight poll/grace, no check or heartbeat cadence unless a
# test overrides them, so a test only exercises the path it targets. FM_CREW_STATE_BIN
# points at the case's hermetic fake fm-crew-state.sh (installed by make_case) so the
# absorb-only-when-provably-working triage reads a canned verdict; a test fixes that
# verdict via FM_FAKE_CREW_STATE in its environment before calling watch_bg.
watch_bg() {  # <state> <fakebin> <out> [extra env assignments...]
  local state=$1 fakebin=$2 out=$3
  shift 3
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
}

# Wait up to <limit> 0.1s ticks while <pid> stays alive; 0 if still alive, 1 if it died.
wait_live() {
  local pid=$1 limit=${2:-30} i=0
  while [ "$i" -lt "$limit" ]; do
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
    i=$((i + 1))
  done
  return 0
}

wait_numeric_file() {
  local file=$1 limit=${2:-30} i=0 value
  while [ "$i" -lt "$limit" ]; do
    value=$(cat "$file" 2>/dev/null || true)
    case "$value" in
      ''|*[!0-9]*) ;;
      *) return 0 ;;
    esac
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# Portable mtime in epoch seconds. Platform-detected, never the `stat -f || stat -c`
# fallback (which writes a partial filesystem dump on Linux; see fm-watch.sh).
file_mtime() {
  if [ "$(uname)" = Darwin ]; then stat -f %m "$1" 2>/dev/null; else stat -c %Y "$1" 2>/dev/null; fi
}

# Set <file>'s mtime to exactly <epoch> seconds, for aging a busy-turn marker by
# a precise amount (touch -t takes a local-time stamp, not an epoch, on both
# platforms, so convert via BSD `date -r` or GNU `date -d @`).
set_mtime() {  # <epoch> <file>
  local epoch=$1 f=$2 stamp
  if stamp=$(date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$f"
  else
    stamp=$(date -d "@$epoch" +%Y%m%d%H%M.%S)
    touch -t "$stamp" "$f"
  fi
}

# Signature a primed .seen-* marker must hold so the per-poll signal scan does not
# fire on a pre-existing status (mirrors fm-watch.sh's stat_sig exactly).
seen_sig() {
  if [ "$(uname)" = Darwin ]; then stat -f '%z:%Fm' "$1" 2>/dev/null; else stat -c '%s:%Y' "$1" 2>/dev/null; fi
}

# Prime <file>'s .seen-* suppressor to its CURRENT signature, so the per-poll
# no-verb signal scan (which watches every *.turn-ended for a size:mtime change)
# treats a just-created or just-backdated turn-ended marker as already seen.
# Busy-turn-age fixtures create/backdate turn-ended directly (there is no real
# harness touching it), so without this the marker's own first sighting would
# fire an unrelated "signal:" wake and mask the busy-turn-age assertion under
# test. Call again after any further touch/set_mtime on the same file.
prime_turnend_seen() {  # <file>
  local f=$1 base
  base=$(basename "$f" | tr '.' '_')
  printf '%s' "$(seen_sig "$f")" > "$(dirname "$f")/.seen-$base"
}

record_pi_busy() {  # <state-dir> <id>
  local state=$1 id=$2 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" busy --gen "$gen" \
    --source pi-ext --event agent-start
}

reap() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

# --- pure classifier predicates (fm-classify-lib.sh) ------------------------

test_signal_reason_is_actionable_classifier() {
  local dir state
  dir=$(make_case classify-signal); state="$dir/state"
  printf 'working: step 1\nworking: step 2\n' > "$state/a.status"
  signal_reason_is_actionable "$state/a.status" && fail "benign working: signal classified actionable"
  printf 'working: x\nneeds-decision: pick A or B\n' > "$state/b.status"
  signal_reason_is_actionable "$state/b.status" || fail "captain-relevant signal classified benign"
  : > "$state/c.turn-ended"
  signal_reason_is_actionable "$state/c.turn-ended" && fail "a bare turn-ended marker classified actionable"
  # Coalesced batch: one benign + one captain-relevant -> actionable.
  signal_reason_is_actionable "$state/a.status" "$state/b.status" || fail "coalesced benign+actionable not actionable"
  # A failure and a merge result are captain-relevant and must always wake.
  printf 'failed: build broke on main\n' > "$state/d.status"
  signal_reason_is_actionable "$state/d.status" || fail "a failed: line was not actionable"
  printf 'merged\n' > "$state/e.status"
  signal_reason_is_actionable "$state/e.status" || fail "a legacy merged line was not actionable"
  pass "signal_reason_is_actionable: benign absorbed, captain verbs and coalesced batches surfaced"
}

test_stale_is_terminal_classifier() {
  local dir state
  dir=$(make_case classify-stale); state="$dir/state"
  printf 'done: ready in branch fm/x\n' > "$state/term.status"
  stale_is_terminal "sess:fm-term" "$state" || fail "terminal stale status not classified terminal"
  fm_write_meta "$state/herdr-term.meta" "window=default:w1:p2" "backend=herdr"
  printf 'done: ready in branch fm/herdr\n' > "$state/herdr-term.status"
  stale_is_terminal "default:w1:p2" "$state" || fail "terminal herdr stale status not resolved through metadata"
  printf 'working: compiling\n' > "$state/nonterm.status"
  stale_is_terminal "sess:fm-nonterm" "$state" && fail "non-terminal stale classified terminal"
  stale_is_terminal "sess:fm-missing" "$state" && fail "stale with no status classified terminal"
  pass "stale_is_terminal: terminal status surfaces, non-terminal and no-status are benign"
}

test_scan_captain_relevant_statuses_classifier() {
  local dir state out
  dir=$(make_case classify-scan); state="$dir/state"
  printf 'working: a\n' > "$state/one.status"
  printf 'blocked: no perms\n' > "$state/two.status"
  printf 'done: PR https://x/y/pull/1\n' > "$state/three.status"
  out=$(scan_captain_relevant_statuses "$state")
  printf '%s' "$out" | grep -F "two.status" >/dev/null || fail "scan missed a blocked: status"
  printf '%s' "$out" | grep -F "three.status" >/dev/null || fail "scan missed a done: status"
  printf '%s' "$out" | grep -F "one.status" >/dev/null && fail "scan surfaced a benign working: status"
  pass "scan_captain_relevant_statuses lists only captain-relevant statuses"
}

test_classifier_primitives() {
  local dir state open activity
  dir=$(make_case classify-primitives); state="$dir/state"
  printf 'working: a\n\ndone: b\n\n' > "$state/x.status"
  [ "$(last_status_line "$state/x.status")" = "done: b" ] || fail "last_status_line did not return the last non-blank line"
  status_is_captain_relevant "done: b" || fail "done: not recognized as captain-relevant"
  status_is_captain_relevant "needs-decision [key=q1]: b" || fail "keyed needs-decision not recognized as captain-relevant"
  status_is_captain_relevant "working: b" && fail "working: wrongly recognized as captain-relevant"
  # Incident regression: free-text "merged" inside a nonterminal working: line must
  # not become captain-relevant (AFK false-terminal path).
  status_is_captain_relevant \
    "working: stage 2 setup complete on PR #74 exact source branch rebased onto merged #76; task dates preserved" \
    && fail "working: ... merged #N wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: rebased onto predecessor #76" \
    && fail "working: predecessor prose wrongly recognized as captain-relevant"
  status_is_captain_relevant "working: PR ready checks green merged ready in branch" \
    && fail "working: free-text tokens wrongly recognized as captain-relevant"
  status_is_captain_relevant "done: PR https://x/pull/76 checks green" \
    || fail "genuine done: checks green not captain-relevant"
  status_is_terminal_verb "done: PR https://x/pull/76 checks green" \
    || fail "done: not a terminal verb"
  status_is_terminal_verb "working: rebased onto merged #76" \
    && fail "working: wrongly classed as terminal verb"
  status_is_captain_relevant "merged" || fail "legacy bare merged free-text not captain-relevant"
  status_is_captain_relevant "PR ready https://x/pull/2" \
    || fail "legacy bare PR ready free-text not captain-relevant"
  [ "$(window_to_task "sess:fm-fix-login-k3")" = "fix-login-k3" ] || fail "window_to_task did not strip session+fm- prefix"
  fm_write_meta "$state/herdr-task.meta" "window=default:w1:p2" "backend=herdr"
  [ "$(window_to_task "default:w1:p2" "$state")" = "herdr-task" ] || fail "window_to_task did not resolve opaque backend target through metadata"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" || fail "FM_CAPTAIN_RE override not honored"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "done: x" && fail "FM_CAPTAIN_RE override did not replace the default verb set"
  FM_CAPTAIN_RE='merged|custom-verb:' status_is_captain_relevant "working: rebased onto merged #76" \
    && fail "FM_CAPTAIN_RE override bypassed working: suppression"
  FM_CAPTAIN_RE='checks green|custom-verb:' status_is_captain_relevant "paused: checks green pending approval" \
    && fail "FM_CAPTAIN_RE override bypassed paused: suppression"
  FM_CAPTAIN_RE='custom-verb:' status_is_captain_relevant "custom-verb: x" \
    || fail "nonterminal suppression weakened custom bare-line behavior"
  printf 'needs-decision: should docs mention [key=prose]?\nneeds-decision [key=q1]: real choice\nresolved: docs still mention [key=q1]\nneeds-decision [key=bad key]: malformed\n' > "$state/keys.status"
  open=$(status_open_decisions "$state/keys.status")
  printf '%s' "$open" | grep -F $'q1\t' >/dev/null \
    || fail "a key token in resolved note prose closed the keyed decision"
  printf '%s' "$open" | grep -F $'prose\t' >/dev/null \
    && fail "a key token in note prose changed the decision key"
  printf '%s' "$open" | grep -F $'bad key\t' >/dev/null \
    && fail "an invalid key slug entered the open-decision set"
  cat > "$state/activity.status" <<'EOF'
working [key=phase7]: Phase 7 started
working [key=phase6]: Phase 6 started
working [key=legal]: reviewing legal dependency
done [key=phase6]: Phase 6 completed
resolved [key=phase7]: Phase 7 completed and moved to Done
paused [key=legal]: awaiting external counsel
resolved [key=legal]: legal item returned to the queue
working [key=phase8]: Phase 8 started
EOF
  activity=$(status_open_activities "$state/activity.status")
  printf '%s' "$activity" | grep -F $'phase8\tworking\tPhase 8 started' >/dev/null \
    || fail "the current keyed working phase was not retained"
  printf '%s' "$activity" | grep -F $'phase7\t' >/dev/null \
    && fail "a keyed resolved event did not close the older working phase"
  printf '%s' "$activity" | grep -F $'phase6\t' >/dev/null \
    && fail "a same-key terminal event did not supersede the older working phase"
  printf '%s' "$activity" | grep -F $'legal\t' >/dev/null \
    && fail "a keyed resolved event did not close the declared pause"
  printf 'working: legacy start\ndone: legacy completion\n' > "$state/legacy-activity.status"
  [ -z "$(status_open_activities "$state/legacy-activity.status")" ] \
    || fail "a legacy terminal event did not supersede the default working phase"
  pass "classifier primitives: keyed decisions and activity phases, captain relevance, window-to-task, and overrides"
}

# crew_is_provably_working: the absorb-only-when-provably-working predicate. It is
# benign (absorb) ONLY when fm-crew-state.sh reports the crew as working from an
# actively-running pipeline step (source run-step) or a busy pane (source pane);
# everything else - a stale working: status-log line, a finished/parked/failed run,
# an unknown/torn-down crew, or an empty id - is NOT provable, so it surfaces. The
# fake fm-crew-state.sh (FM_CREW_STATE_BIN) returns a canned verdict per case.
# The monitor runs these for every window against every task record, so with no
# program on PATH they must still answer: each one they start is paid N squared times.
test_record_lookups_start_no_programs() {
  local state="$TMP_ROOT/record-lookups" i got
  mkdir -p "$state"
  for i in 1 2 3; do
    printf 'window=old:%s\nmode=a=b\nwindow=default:w1:p%s\nterminal=term-%s\nyolo=' "$i" "$i" "$i" > "$state/task$i.meta"
  done
  got=$(bash -s "$ROOT/bin" "$state" 2>&1 <<'EOF'
    . "$1/fm-backend.sh"
    . "$1/fm-classify-lib.sh"
    state=$2
    PATH=/nonexistent
    window_to_task default:w1:p2 "$state"; echo
    window_to_task term-3 "$state"; echo
    window_to_task old:1 "$state"; echo
    fm_backend_meta_for_window term-2 "$state"; echo
    fm_backend_meta_for_window old:1 "$state" || echo none
    fm_meta_get "$state/task1.meta" mode
    fm_meta_get "$state/task1.meta" window
    echo "[$(fm_meta_get "$state/task1.meta" yolo)$(fm_meta_get "$state/task1.meta" absent)$(fm_meta_get "$state/gone.meta" mode)]"
EOF
  )
  [ "$got" = "task2
task3
1
$state/task2.meta
none
a=b
default:w1:p1
[]" ] || fail "record lookups without any program gave: $got"
  pass "record lookups read the task records without starting a program"
}

test_crew_is_provably_working_classifier() {
  local dir fakebin
  dir=$(make_case provably-working); fakebin="$dir/fakebin"
  # Point the predicate at this case's hermetic fake and drive its verdict per case.
  # export marks the var for the fake subprocess; it is unset again at the end so it
  # cannot leak into a later test (every behavioral test sets its own verdict anyway).
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  crew_is_provably_working a || fail "active run-step not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  crew_is_provably_working a || fail "busy pane not treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  ! crew_is_provably_working a || fail "stale status-log working: treated as provably working"
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green'
  ! crew_is_provably_working a || fail "finished run treated as provably working"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review'
  ! crew_is_provably_working a || fail "parked run treated as provably working"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  ! crew_is_provably_working a || fail "failed run treated as provably working"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  ! crew_is_provably_working a || fail "unknown crew treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: run-step · x'
  ! crew_is_provably_working "" || fail "empty id treated as provably working"
  unset FM_FAKE_CREW_STATE
  pass "crew_is_provably_working: only working+run-step/pane is provable; idle/finished/parked/failed/unknown surface"
}

# status_is_paused: the shared pause verb test both consumers read (so neither
# hardcodes the literal). Matches only the verb before the first colon, so a reason
# that merely mentions "paused" does not false-match, and a genuine blocker stays a
# blocker.
test_status_is_paused_classifier() {
  status_is_paused 'paused: holding for the upstream release' || fail "paused verb not recognized"
  status_is_paused '  paused:   waiting on a rate-limit reset' || fail "leading-space paused verb not recognized"
  status_is_paused 'blocked: the build is paused upstream' && fail "a blocked line mentioning paused false-matched"
  status_is_paused 'working: paused the animation loop' && fail "a working line mentioning paused false-matched"
  status_is_paused 'done: shipped' && fail "done classified as paused"
  status_is_paused '' && fail "empty line classified as paused"
  # A pause is deliberately NOT captain-relevant: it is a stop-nagging signal, not
  # work to keep surfacing.
  status_is_captain_relevant 'paused: holding for the upstream release' && fail "paused is captain-relevant (should not be)"
  status_is_paused_or_captain_held 'paused: holding for the upstream release' \
    || fail "declared pause not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'captain-held [key=route]: tracked by task-decision-route' \
    || fail "captain-held transfer not recognized by the bounded-idle classifier"
  status_is_paused_or_captain_held 'resolved [key=route]: captain answered' \
    && fail "resolved decision remained classed as captain-held"
  pass "status_is_paused: only the leading paused verb matches, and paused is not captain-relevant"
}

# crew_absorb_class: the single fm-crew-state.sh read that returns BOTH absorb
# reasons - working (active run/busy pane), paused (declared external wait), or none
# (surface it) - so the watcher's stale path gets both for one bounded call.
# crew_is_paused delegates to it exactly as crew_is_provably_working does.
# The optional second argument is the caller's already-read last status line: with a
# standing declared wait on it, a `done` verdict classes paused, and without it the
# same verdict classes none.
test_crew_absorb_class_classifier() {
  local dir fakebin
  dir=$(make_case absorb-class); fakebin="$dir/fakebin"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  [ "$(crew_absorb_class a)" = working ] || fail "active run-step not classed working"
  FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  [ "$(crew_absorb_class a)" = working ] || fail "busy pane not classed working"
  FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting upstream'
  [ "$(crew_absorb_class a)" = paused ] || fail "declared pause not classed paused"
  crew_is_paused a || fail "crew_is_paused did not recognize a paused verdict"
  ! crew_is_provably_working a || fail "a paused crew was treated as provably working"
  FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling'
  [ "$(crew_absorb_class a)" = none ] || fail "stale working: status-log classed absorbable"
  FM_FAKE_CREW_STATE='state: unknown · source: none · worktree gone'
  [ "$(crew_absorb_class a)" = none ] || fail "unknown crew classed absorbable"
  ! crew_is_paused a || fail "unknown crew classed paused"
  [ "$(crew_absorb_class "")" = none ] || fail "empty id not classed none"
  # A run-attributed done verdict: absorbable only while the caller's line still
  # declares the wait, and never for a line that demands firstmate.
  FM_FAKE_CREW_STATE='state: done · source: run-step · checks green: PR ready for review'
  [ "$(crew_absorb_class a)" = none ] || fail "done crew classed absorbable with no declared wait"
  [ "$(crew_absorb_class a 'paused: awaiting the captain merge')" = paused ] \
    || fail "done crew under a declared wait not classed paused"
  [ "$(crew_absorb_class a 'captain-held [key=route]: tracked in the backlog')" = paused ] \
    || fail "done crew under a captain-held transfer not classed paused"
  [ "$(crew_absorb_class a 'blocked: the merge needs a credential')" = none ] \
    || fail "a blocked: line was treated as a declared wait"
  FM_FAKE_CREW_STATE='state: parked · source: run-step · parked at review: 2 finding(s)'
  [ "$(crew_absorb_class a 'paused: awaiting the captain merge')" = none ] \
    || fail "a parked gate was absorbed under a declared wait"
  FM_FAKE_CREW_STATE='state: failed · source: run-step · run failed'
  [ "$(crew_absorb_class a 'paused: awaiting the captain merge')" = none ] \
    || fail "a failed run was absorbed under a declared wait"
  unset FM_FAKE_CREW_STATE
  pass "crew_absorb_class: working/paused/none from one read, done absorbing only under a declared wait"
}

# signal_crew_provably_working: a no-verb "signal:" wake is benign ONLY when EVERY
# task it references is provably working; if any crew has stopped or rests on a
# declared pause, or no task can be resolved, it surfaces. Files map to ids by
# stripping .status / .turn-ended.
test_signal_crew_provably_working_classifier() {
  local dir fakebin state
  dir=$(make_case signal-provably-working); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  export FM_FAKE_CREW_STATE_a='state: working · source: run-step · running'
  export FM_FAKE_CREW_STATE_b='state: done · source: run-step · run passed'
  export FM_FAKE_CREW_STATE_p='state: paused · source: status-log · waiting on upstream'
  printf 'paused: waiting on upstream\n' > "$state/p.status"
  signal_crew_provably_working "$state/a.status" "$state/a.turn-ended" \
    || fail "a single provably-working crew (status+turn-end) was not benign"
  ! signal_crew_provably_working "$state/a.status" "$state/b.turn-ended" \
    || fail "a coalesced batch including a stopped crew was treated as benign"
  ! signal_crew_provably_working "$state/b.turn-ended" \
    || fail "a stopped crew's bare turn-end was treated as benign"
  ! signal_crew_provably_working "$state/p.status" "$state/p.turn-ended" \
    || fail "a crew's own new paused: declaration was treated as benign"
  ! signal_crew_provably_working "$state/a.meta" \
    || fail "a non-signal file resolved to a benign verdict"
  ! signal_crew_provably_working \
    || fail "an empty signal file list was treated as benign"
  unset FM_FAKE_CREW_STATE_a FM_FAKE_CREW_STATE_b FM_FAKE_CREW_STATE_p
  pass "signal_crew_provably_working: benign only when every referenced crew is provably working"
}

test_secondmate_status_signal_never_absorbed_classifier() {
  local dir fakebin state
  dir=$(make_case secondmate-signal-classify); fakebin="$dir/fakebin"; state="$dir/state"
  export FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh"
  # Even PROVABLY working, a secondmate's .status signal is its routed-reply
  # channel and must surface; its bare turn-ended keeps the ordinary absorb.
  export FM_FAKE_CREW_STATE_sm='state: working · source: run-step · running'
  printf 'kind=secondmate\n' > "$state/sm.meta"
  printf 'working: routed reply for the parent\n' > "$state/sm.status"
  ! signal_crew_provably_working "$state/sm.status" \
    || fail "a working secondmate's status signal was treated as absorbable"
  signal_crew_provably_working "$state/sm.turn-ended" \
    || fail "a working secondmate's bare turn-end lost its ordinary absorb"
  # An ordinary crewmate with the same verdict stays absorbable: the rule is
  # keyed on recorded kind, not on task naming or content guessing.
  export FM_FAKE_CREW_STATE_crew='state: working · source: run-step · running'
  printf 'kind=ship\n' > "$state/crew.meta"
  printf 'working: progress\n' > "$state/crew.status"
  signal_crew_provably_working "$state/crew.status" \
    || fail "the secondmate rule leaked onto an ordinary crewmate status"
  unset FM_FAKE_CREW_STATE_sm FM_FAKE_CREW_STATE_crew
  pass "a secondmate's status signal is never absorbed as provably working; crewmates are unaffected"
}

# --- benign wakes are absorbed ONLY when the crew is provably working ---------

test_provably_working_signal_absorbed() {
  local dir state fakebin out status_file pid
  dir=$(make_case provably-working-signal); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # The crew's pipeline is in an actively-running step: positive evidence it is
  # still working, so a no-verb working: signal is absorbed (the original low-churn
  # case during a long validation).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a working: signal whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working signal printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working signal enqueued a durable wake record"
  [ -s "$state/.seen-task_status" ] || fail "provably-working signal did not advance its .seen-* suppressor"
  [ -e "$state/.last-watcher-beat" ] || fail "watcher beacon was not touched while absorbing"
  reap "$pid"
  pass "a no-verb signal whose crew is provably working is absorbed (no exit, no queue, suppressor advanced, beacon present)"
}

test_turn_ended_provably_working_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case turn-ended-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  : > "$state/task.turn-ended"
  # A busy pane is the second form of positive evidence (covers a queued
  # continuation right after the turn-end).
  export FM_FAKE_CREW_STATE='state: working · source: pane · harness busy'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a turn-end whose crew is provably working (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "provably-working turn-end printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "provably-working turn-end enqueued a durable wake record"
  reap "$pid"
  pass "a bare turn-end whose crew is provably working (busy pane) is absorbed"
}

# --- a no-verb signal whose crew is NOT provably working SURFACES -------------
# This is the swallowed-finish fix: a crew that finished (or stopped and waits)
# reports its final turn-end with no captain-relevant status and no running
# pipeline, so the wake must surface instead of being absorbed.

test_turn_ended_not_working_surfaced() {
  local dir state fakebin out drain_out pid
  dir=$(make_case turn-ended-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  : > "$state/task.turn-ended"
  # No running pipeline, no busy pane: the crew has stopped (e.g. it finished via
  # an interactive menu and wrote no done: status). Default unknown verdict.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a turn-end whose crew is not provably working"
  grep -F "signal: $state/task.turn-ended" "$out" >/dev/null || fail "watcher did not print the surfaced turn-end signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced turn-end failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/task.turn-ended" >/dev/null || fail "surfaced turn-end was not queued"
  pass "a bare turn-end whose crew is not provably working is surfaced (the swallowed-finish fix)"
}

test_working_note_not_working_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case working-note-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # A non-no-mistakes crew (no run) whose pane went idle: fm-crew-state falls back
  # to the stale working: status-log line. That is NOT positive evidence, so the
  # wake must surface - these users must never be left hanging.
  export FM_FAKE_CREW_STATE='state: working · source: status-log · working: compiling step 2'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a working: note whose crew has no running pipeline and an idle pane"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the surfaced working: signal"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced working: note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "surfaced working: note was not queued"
  [ -s "$state/.seen-task_status" ] || fail "surfaced working: note did not advance its .seen-* suppressor"
  pass "a no-verb working: note whose crew is idle with no running pipeline is surfaced"
}

test_secondmate_status_note_surfaced_despite_busy_agent() {
  local dir state fakebin out drain_out pid
  dir=$(make_case secondmate-note-surfaced); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  printf 'kind=secondmate\n' > "$state/mate.meta"
  printf 'working: routed reply landed in the parent stream\n' > "$state/mate.status"
  # Busy evidence that would absorb an ordinary crewmate's no-verb note must
  # not absorb a secondmate's: its status stream is the routed-reply channel.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · running'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher absorbed a busy secondmate's routed status note"
  grep -F "signal: $state/mate.status" "$out" >/dev/null \
    || fail "watcher did not print the surfaced secondmate note"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the surfaced note failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$state/mate.status" >/dev/null \
    || fail "surfaced secondmate note was not queued"
  pass "a secondmate's status note surfaces even while its own agent is busy"
}

test_self_announced_close_does_not_rewake_but_next_note_does() {
  local dir state fakebin out status_file pid rc
  dir=$(make_case self-close-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'needs-decision [key=k1]: pick one\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  # The home's own bookkeeping close, written through the guarded
  # self-announced append this home's answerers use.
  rc=0
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fm_wake_status_append_self_announced "$2" "$3" "resolved [key=k1]: answered: closed by this home"
  ' _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$status_file" || rc=$?
  [ "$rc" -eq 0 ] || fail "the bookkeeping close was not self-announced (rc=$rc)"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the home's own bookkeeping close re-woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "self-announced close printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "self-announced close enqueued a durable wake"; }
  # A later, different note on the SAME task still wakes: dedup is keyed on the
  # exact announced bytes, never on task identity.
  printf 'needs-decision [key=k2]: a genuinely new decision\n' >> "$status_file"
  wait_for_exit "$pid" 40 || fail "a later different note after a self-announced close was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the later note did not surface as a signal"
  pass "a self-announced close never wakes its own home, and the next real note still does"
}

# Firstmate's own memo and by-hand decision close, written through
# bin/fm-status-note.sh, never wake the watcher of the home that wrote them,
# while a worker's line appended afterwards to the same log still does.
test_status_note_does_not_rewake_but_worker_line_does() {
  local dir state fakebin out status_file pid
  dir=$(make_case status-note-quiet); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'blocked [key=k1]: need the staging credential\n' > "$status_file"
  prime_status_seen "$state" "$status_file" || fail "could not prime the announced baseline"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-status-note.sh" task 'captain asked to hold until Monday' \
    || fail "the firstmate memo was not written"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-status-note.sh" --resolve k1 task 'credential provided out of band' \
    || fail "the firstmate decision close was not written"
  grep -Fxq 'note: firstmate: captain asked to hold until Monday' "$status_file" \
    || fail "the memo line was not appended as a firstmate note"
  grep -Fxq 'resolved [key=k1]: firstmate: credential provided out of band' "$status_file" \
    || fail "the close line was not appended as a firstmate resolution"
  export FM_FAKE_CREW_STATE='state: unknown · source: none · idle worker'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "firstmate's own status notes woke its own watcher: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "firstmate's own status notes printed a wake reason: $(cat "$out")"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "firstmate's own status notes enqueued a durable wake"; }
  printf 'working: resumed with the credential\n' >> "$status_file"
  wait_for_exit "$pid" 40 || fail "a worker line after firstmate's own notes was swallowed"
  grep -F "signal: $status_file" "$out" >/dev/null \
    || fail "the worker line did not surface as a signal"
  pass "firstmate's own notes never wake its home, and the next worker line still does"
}

# --- actionable wakes are surfaced (queue + exit) ---------------------------

test_actionable_signal_surfaced() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case actionable-signal); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: setup\nneeds-decision: pick A or B\n' > "$status_file"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for an actionable needs-decision signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "watcher did not print the actionable signal reason"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the actionable signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null || fail "actionable signal was not queued"
  [ -s "$state/.hb-surfaced-task" ] || fail "actionable signal did not record the surfaced marker"
  pass "captain-relevant signal is surfaced (queue + exit) and marked surfaced"
}

test_terminal_stale_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-done"
  printf 'finished, awaiting review' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/done.meta"
  printf 'done: PR https://example.test/pr/3\n' > "$state/done.status"
  sig=$(seen_sig "$state/done.status"); printf '%s' "$sig" > "$state/.seen-done_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "finished, awaiting review")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not exit for a stale pane on a terminal status"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the terminal stale wake"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the terminal stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "terminal stale was not queued"
  pass "a stale pane sitting on a terminal status is surfaced (queue + exit)"
}

# --- stale pane, STALE terminal status overridden by an active run: absorbed ---
# Regression for the 2026-07 herdr false-surface incidents: a crew's own status
# log gets no new entry once firstmate hands it to a no-mistakes validation
# (AGENTS.md's sparse status-reporting contract), so the log keeps showing its
# pre-validation "done:" line as the LAST line for the run's entire (possibly
# many-minutes) duration. stale_is_terminal alone has no run-step awareness and
# would treat that leftover as still-current every time the pane goes quiet,
# immediately surfacing a crew that is actively validating. crew_is_provably_working
# must get a chance to override a captain-relevant-but-stale status line, exactly
# as it already does for a plain non-terminal one.
test_stale_terminal_status_overridden_by_active_run() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case terminal-stale-overridden); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-validating"
  printf 'no-mistakes axi run: validating...' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/validating.meta"
  # The crew reported done BEFORE firstmate triggered no-mistakes validation;
  # this line never gets superseded by a newer status-log entry while the
  # pipeline itself runs.
  printf 'done: implementation complete, ready to validate\n' > "$state/validating.status"
  sig=$(seen_sig "$state/validating.status"); printf '%s' "$sig" > "$state/.seen-validating_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "no-mistakes axi run: validating...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Phase A: a high escalation threshold means the first sighting is absorbed,
  # not surfaced, despite the captain-relevant "done:" status-log line.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a stale terminal-looking status the run-step overrides (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the overridden stale terminal status printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "the overridden stale terminal status enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  [ ! -e "$state/.hb-surfaced-validating" ] || fail "an absorbed wake must not mark the status line as surfaced"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the run genuinely
  # wedges and the next poll escalates exactly like the non-terminal case.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate an overridden stale terminal status past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  unset FM_FAKE_CREW_STATE
  pass "a stale terminal-looking status is overridden and absorbed while a run is actively working, then wedge-escalated"
}

# --- non-terminal stale, crew provably working: absorbed, then wedge-escalated ---
# A provably-working crew (an actively-running pipeline) legitimately sits on a
# static pane (e.g. waiting on CI), so a non-terminal stale is absorbed and only
# the wedge timer eventually escalates it - the low-churn behavior preserved.

test_nonterminal_stale_provably_working_absorbed_then_escalated() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet.meta"
  # Non-terminal status, and prime .seen-* so the signal scan does not pre-empt
  # the stale path.
  printf 'working: still compiling\n' > "$state/quiet.status"
  sig=$(seen_sig "$state/quiet.status"); printf '%s' "$sig" > "$state/.seen-quiet_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · ci running'

  # Phase A: a high escalation threshold means the first sighting is absorbed.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh provably-working non-terminal stale (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh provably-working stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh provably-working stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on absorb"
  [ -s "$state/.stale-since-$key" ] || fail "stale-since escalation timer was not recorded on absorb"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional phase-A watcher stop"

  # Phase B: backdate the idle timer past the threshold; the next run escalates.
  # (The subsequent-sight timer path does not re-read the crew state.)
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not escalate a provably-working non-terminal stale past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "escalation did not print a stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "escalation did not flag a possible wedge"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer was not cleared after escalation"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the wedge escalation failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "wedge escalation was not queued"
  pass "provably-working non-terminal stale is absorbed on first sight, then wedge-escalated past the threshold"
}

# --- non-terminal stale, crew NOT provably working: surfaced immediately ------
# The key requirement: a crew with no running pipeline that has gone quiet (and is
# not busy) has stopped - it may be done via interactive menus, waiting, or wedged.
# It must surface at once, never wait out the wedge timer, so these users (a
# non-no-mistakes crew, or any crew with no running pipeline) are never left hanging.

test_nonterminal_stale_not_working_surfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-stale-stopped); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-stopped"
  printf 'idle prompt, finished' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/stopped.meta"
  # Non-terminal status (the crew never wrote a captain-relevant verb), .seen-*
  # primed so the signal scan does not pre-empt the stale path.
  printf 'working: implementing\n' > "$state/stopped.status"
  sig=$(seen_sig "$state/stopped.status"); printf '%s' "$sig" > "$state/.seen-stopped_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle prompt, finished")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No running pipeline; the pane is idle. NOT provably working.
  export FM_FAKE_CREW_STATE='state: unknown · source: none · no current-state source available'

  # Even with a high wedge threshold, a not-provably-working stale surfaces at once.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface a not-provably-working non-terminal stale at once"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "watcher did not print the immediate stale wake"
  grep -F "possible wedge" "$out" >/dev/null && fail "an immediate stopped-crew stale was mislabeled a wedge"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor was not advanced on surface"
  [ ! -e "$state/.stale-since-$key" ] || fail "stale-since timer should not be set when surfacing immediately"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the immediate stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "immediate stale wake was not queued"
  pass "a not-provably-working non-terminal stale is surfaced immediately (never left to wait out the timer)"
}

# --- non-terminal stale, crew DECLARED a pause: absorbed, re-surfaced on a long
#     cadence, never wedge-escalated ------------------------------------------
# The live 2026-07-09/10 case: a crew intentionally held awaiting an upstream tool
# release (paused: ...) whose idle pane tripped repeated possible-wedge escalations
# all day. With the paused verb, its stale is absorbed like a working crew but never
# uses the wedge timer; it re-surfaces once past PAUSE_RESURFACE_SECS (anchored on
# the pause's own status-file age, so a churny idle pane cannot reset the cadence)
# for a recheck, so a forgotten pause cannot rot invisibly.
test_nonterminal_stale_paused_absorbed_then_resurfaced() {
  local dir state fakebin out drain_out capture_file window key pane_hash sig pid back statusf
  dir=$(make_case nonterminal-stale-paused); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-held"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held.meta"
  statusf="$state/held.status"
  # A DECLARED pause (not captain-relevant), .seen-* primed so the signal scan does
  # not pre-empt the stale path.
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # crew_absorb_class reads the declared pause from fm-crew-state.sh.
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  # Phase A: a fresh pause (status file just written) under a high re-surface
  # threshold is absorbed - no wake, no wedge timer.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a fresh declared pause (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "fresh paused stale printed a wake reason during absorb"
  [ ! -s "$state/.wake-queue" ] || fail "fresh paused stale enqueued a wake during absorb"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$pane_hash" ] || fail "stale suppressor not advanced on paused absorb"
  [ -e "$state/.paused-$key" ] || fail "paused flag not recorded on absorb"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused absorb must not start the wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional paused phase-A stop"

  # Phase B: age the pause past the (now normal) threshold by backdating its
  # status file, re-prime .seen-* to the new signature so the signal scan stays
  # quiet, and confirm it re-surfaces as a paused recheck - never a wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a declared pause past the threshold"
  grep -F "stale: $window" "$out" >/dev/null || fail "re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "re-surface was not labeled a paused/awaiting-external recheck"
  grep -F "possible wedge" "$out" >/dev/null && fail "a declared pause was mislabeled a possible wedge"
  [ -e "$state/.paused-resurfaced-$key" ] || fail "the paused re-surface throttle marker was not recorded"
  [ ! -e "$state/.stale-since-$key" ] || fail "a paused re-surface must not use the wedge timer"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the paused re-surface failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "$window" >/dev/null || fail "paused re-surface was not queued"
  pass "a declared pause is absorbed on first sight, then re-surfaced as a recheck past the threshold, never wedge-escalated"
}

# The production default re-surface cadence for a declared pause is four hours:
# a pause idle for two hours, which the old hourly default re-surfaced, stays
# absorbed, and one idle past four hours re-surfaces as a recheck.
# FM_PAUSE_RESURFACE_SECS is unset so the default is what runs.
test_declared_pause_default_resurface_is_four_hours() {
  local dir state fakebin out capture_file window key pane_hash sig pid statusf
  dir=$(make_case paused-default-cadence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-held-default"
  statusf="$state/held-default.status"
  printf 'idle, holding for upstream' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/held-default.meta"
  printf 'paused: holding for the upstream tool release\n' > "$statusf"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle, holding for upstream")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · holding for the upstream tool release'

  set_mtime $(( $(date +%s) - 7200 )) "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-default_status"
  env -u FM_PAUSE_RESURFACE_SECS PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a two-hour declared pause re-surfaced under the default cadence (default is not four hours): $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "the two-hour pause never reached the paused absorb"; }
  [ ! -e "$state/.paused-resurfaced-$key" ] || { reap "$pid"; fail "a two-hour pause recorded a re-surface"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional two-hour absorb stop"

  set_mtime $(( $(date +%s) - 14520 )) "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held-default_status"
  : > "$out"
  printf 'idle, holding for upstream (token 2)' > "$capture_file"
  env -u FM_PAUSE_RESURFACE_SECS PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" \
    FM_FAKE_TMUX_CAPTURE="$capture_file" FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a declared pause idle past four hours did not re-surface under the default cadence"
  grep -F "stale: $window" "$out" >/dev/null || fail "the four-hour re-surface did not print a stale wake"
  grep -F "awaiting external" "$out" >/dev/null || fail "the four-hour re-surface was not labeled an awaiting-external recheck"
  pass "the production default pause re-surface cadence is four hours (two hours stays absorbed, past four re-surfaces)"
}

# A captain-held crew can leave a stable backend endpoint after its agent exits.
# fm-crew-state then authoritatively reports unknown rather than paused, but the
# confirmed-dead agent plus the declared wait or captain-held transfer must retain
# bounded pause handling.
# A STILL-LIVE agent under the same declared wait gets the same bounded cadence:
# an idle pane is exactly what a declared external wait looks like, so it is
# absorbed rather than surfaced, and an unchanged hash must not append the same
# wake on every watcher re-arm.
test_declared_pause_is_bounded_whether_agent_exited_or_live() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back round wakes bare
  dir=$(make_case exited-declared-pause); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after agent exit\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'paused: held per captain while an external decision is pending\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after agent exit")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  round=1
  while [ "$round" -le 6 ]; do
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
    pid=$!
    if wait_live "$pid" 45; then reap "$pid"; else wait "$pid" || fail "dead-agent watcher round $round failed"; fi
    round=$((round + 1))
  done
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue")
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue")
  [ "$wakes" -le 1 ] || fail "dead-agent declared pause flooded $wakes stale wakes across six unchanged polls"
  [ "$bare" -eq 0 ] || fail "dead-agent declared pause surfaced as $bare bare stopped-crew wakes"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "dead-agent declared pause did not use the bounded paused recheck"

  dir=$(make_case exited-captain-held); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/held.status"
  window="test:fm-held"
  printf 'idle bare shell after captain-held transfer\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/held.meta"
  printf 'captain-held [key=route]: tracked by held-decision-route\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-held_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle bare shell after captain-held transfer")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "captain-held dead-agent pane did not re-surface on the bounded cadence"
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "captain-held dead-agent pane surfaced as a stopped crew"

  dir=$(make_case alive-decision-gate); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/gate.status"
  window="test:fm-gate"
  printf 'idle external-decision gate\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/gate.meta"
  printf 'paused: waiting at an active external-decision gate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-gate_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle external-decision gate")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  # First sight must be ABSORBED: the agent being alive is not counter-evidence
  # against a wait it declared itself, so a fresh pause under a high re-surface
  # threshold stays quiet.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "a live declared wait surfaced instead of being absorbed: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live declared wait did not record its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a live declared wait must not start the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional live-wait absorb stop"

  # Re-arm with the stale timer already beyond the wedge threshold. This is the
  # exact unchanged-hash fallback: it must retain the pause cadence and discard
  # any residual wedge timer instead of emitting a possible-wedge wake.
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting at an active external-decision gate' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"
    fail "live declared wait escalated on the wedge timer: $(cat "$out")"
  fi
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "live declared wait lost its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "live declared wait retained the wedge timer"; }
  reap "$pid"
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || fail "a live declared wait queued $wakes stale wakes below its re-surface threshold"
  [ "$bare" -eq 0 ] || fail "a live declared wait queued $bare bare stale wakes"
  pass "exited and still-live declared-pause and captain-held panes all use the bounded pause cadence"
}

# The reported defect, driven end to end: a finished PR parked awaiting the
# captain's own merge. The crew declared the wait, its agent is alive and idle at
# the prompt, and its idle harness footer redraws between supervision rounds - so
# every round presents a FRESH stale hash. Each fresh hash used to be a first
# sighting that surfaced a bare "stale: <window>" wake, one burned supervision turn
# per redraw, unbounded across the days a captain merge can take.
# Six rounds, drained and acknowledged between each exactly as a supervision turn
# does, must produce no stale wake at all while the wait stands.
test_live_parked_pr_never_floods_stale_wakes() {
  local dir state fakebin out capture_file statusf window key pid round wakes bare pane_text
  dir=$(make_case live-parked-pr); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/parked.status"
  window="test:fm-parked"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/parked.meta"
  printf 'done: PR https://example.invalid/pull/1 checks green\npaused: awaiting the captain merge on PR 1\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-parked_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')

  round=1
  while [ "$round" -le 6 ]; do
    # A different footer every round: the idle pane redraws its context counter.
    pane_text="idle at the prompt, awaiting captain merge (ctx $((99 - round))%)"
    printf '%s\n' "$pane_text" > "$capture_file"
    rm -f "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok \
      FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the captain merge on PR 1' \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
    pid=$!
    wait_live "$pid" 45 || fail "round $round of a live parked PR exited instead of absorbing its declared wait: $(cat "$out")"
    reap "$pid"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 0 ] || fail "round $round of a live parked PR queued $wakes stale wakes: $(cat "$out")"
    [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text "$pane_text")" ] \
      || fail "round $round of a live parked PR did not reach the declared-wait absorb path and record its redrawn pane hash: $(cat "$out")"
    ack_stopped_cycle "$state" >/dev/null 2>&1 || true
    round=$((round + 1))
  done
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$bare" -eq 0 ] || fail "a live parked PR queued $bare bare stale wakes across six rounds"
  [ -e "$state/.paused-$key" ] || fail "a live parked PR lost its pause cadence marker"
  [ ! -e "$state/.stale-since-$key" ] || fail "a live parked PR started a wedge timer"
  pass "a live crew parked on a declared wait never floods stale wakes as its idle pane redraws"
}

# A memo firstmate leaves on a parked crew, through bin/fm-status-note.sh, must not
# mask the crew's standing declared wait: the next redrawn pane still absorbs on
# the pause cadence instead of surfacing a stale wake, even when the memo's prose
# carries a captain-relevant token such as "merged".
test_status_note_keeps_declared_wait_absorbed() {
  local dir state fakebin out capture_file statusf window key pid round wakes pane_text
  local done_state='state: done · source: run-step · checks green: PR ready for review'
  dir=$(make_case status-note-declared-wait); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/memo.status"
  window="test:fm-memo"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/memo.meta"
  printf 'paused: awaiting the captain merge on PR 9\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-memo_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')

  round=1
  while [ "$round" -le 2 ]; do
    if [ "$round" -eq 2 ]; then
      FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-status-note.sh" memo 'captain will have merged PR 9 by Monday' \
        || fail "the firstmate memo on a parked crew was not written"
    fi
    pane_text="idle at the prompt, awaiting captain merge (ctx $((99 - round))%)"
    printf '%s\n' "$pane_text" > "$capture_file"
    rm -f "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE="$done_state" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
    pid=$!
    wait_live "$pid" 45 || fail "round $round of a parked crew given a firstmate memo exited instead of absorbing its declared wait: $(cat "$out")"
    reap "$pid"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 0 ] || fail "round $round of a parked crew given a firstmate memo queued $wakes stale wakes: $(cat "$out")"
    [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text "$pane_text")" ] \
      || fail "round $round of a parked crew given a firstmate memo did not reach the declared-wait absorb path: $(cat "$out")"
    ack_stopped_cycle "$state" >/dev/null 2>&1 || true
    round=$((round + 1))
  done
  [ -e "$state/.paused-$key" ] || fail "a firstmate memo dropped the parked crew's pause cadence marker"
  pass "a firstmate memo never masks a parked crew's declared wait"
}

# The same parked PR, read through its own no-mistakes run instead of its log.
# fm-crew-state.sh gives an attributed run precedence, so a crew whose PR is up and
# green reports `done · run-step` while its log's last line is still the standing
# `paused:` - the shape the log-verdict case above never reaches. It must absorb on
# the same declared-wait cadence, still come back once that wait has gone silent
# past PAUSE_RESURFACE_SECS, and still escalate the moment the crew says `blocked:`.
test_run_attributed_done_under_declared_wait() {
  local dir state fakebin out capture_file statusf window key pid round wakes bare back pane_text
  local done_state='state: done · source: run-step · checks green: PR ready for review'
  dir=$(make_case run-done-declared-wait); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/merged.status"
  window="test:fm-merged"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/merged.meta"
  printf 'paused: awaiting the captain merge on PR 7\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-merged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')

  round=1
  while [ "$round" -le 6 ]; do
    pane_text="idle at the prompt, PR 7 green (ctx $((99 - round))%)"
    printf '%s\n' "$pane_text" > "$capture_file"
    rm -f "$state/.hash-$key"
    printf '1\n' > "$state/.count-$key"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE="$done_state" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
      FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
    pid=$!
    wait_live "$pid" 45 || fail "round $round of a run-attributed done PR exited instead of absorbing its declared wait: $(cat "$out")"
    reap "$pid"
    wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
    [ "$wakes" -eq 0 ] || fail "round $round of a run-attributed done PR queued $wakes stale wakes: $(cat "$out")"
    [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text "$pane_text")" ] \
      || fail "round $round of a run-attributed done PR did not reach the declared-wait absorb path: $(cat "$out")"
    ack_stopped_cycle "$state" >/dev/null 2>&1 || true
    round=$((round + 1))
  done
  [ -e "$state/.paused-$key" ] || fail "a run-attributed done PR lost its pause cadence marker"
  [ ! -e "$state/.stale-since-$key" ] || fail "a run-attributed done PR started a wedge timer"

  # The wait has now gone silent past its own timer. Absorbing must not be forever:
  # the same standing declaration comes back as the bounded recheck, never as a bare
  # stale wake and never as a possible wedge.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-merged_status"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE="$done_state" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=240 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 90 || { reap "$pid"; fail "a run-attributed done PR never came back once its wait aged past the cadence: $(cat "$out")"; }
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "the aged run-attributed done PR did not surface as a declared-pause recheck"
  grep -F "possible wedge" "$state/.wake-queue" >/dev/null \
    && fail "an aged declared wait over a done verdict was escalated as a possible wedge"
  bare=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w && $5 == "stale: " w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$bare" -eq 0 ] || fail "a run-attributed done PR queued $bare bare stale wakes"

  # The crew then says the merge is blocked. `blocked:` means firstmate must act, so
  # it must escalate against the very same done verdict that absorbs a declared wait.
  dir=$(make_case run-done-then-blocked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/merged.status"
  printf 'idle after the merge turned into a blocker\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/merged.meta"
  printf 'paused: awaiting the captain merge on PR 7\nblocked: PR 7 needs a branch protection override\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-merged_status"
  printf '%s' "$(hash_text "idle after the merge turned into a blocker")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE="$done_state" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" \
    FM_PAUSE_RESURFACE_SECS=999999 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "a blocked: line over a done verdict was absorbed as a declared wait"; }
  wakes=$(awk -F '\t' -v w="$window" '$4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -ge 1 ] || fail "a blocked: line over a done verdict queued no wake"
  [ ! -e "$state/.paused-$key" ] || fail "a blocked: line took the declared-wait pause cadence"
  pass "a run-attributed done PR under a declared wait absorbs, still rechecks once the wait ages, and never absorbs blocked:"
}

# The other direction, and the property a reviewer cannot read off the diff:
# absorbing a declared wait must not blind the watcher to a real failure. Each
# case below keeps the SAME declared pause on the status log and a live agent -
# only the authoritative crew state, the status verb, the freshness of the bounded
# recheck cache, or whether the pane still redraws changes.
test_declared_wait_absorb_still_surfaces_real_failures() {
  local dir state fakebin out capture_file statusf window key pid wakes back pane_hash

  # (a) The wait turned into a real blocker. `blocked:` means firstmate must act,
  #     so it is captain-relevant and must never be absorbed by the pause path.
  dir=$(make_case wait-then-blocked); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/wedged.status"
  window="test:fm-wedged"
  printf 'idle after the wait turned into a blocker\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/wedged.meta"
  printf 'paused: awaiting the captain merge\nblocked: the merge needs a credential I do not have\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-wedged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "idle after the wait turned into a blocker")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: blocked · source: status-log · needs a credential' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "a blocked: line under a prior declared wait was absorbed"; }
  grep -F "$window" "$state/.wake-queue" >/dev/null || fail "a blocked: line under a prior declared wait queued no wake"

  # (b) The worker lost its declared-wait verdict while its agent is still alive -
  #     an inconclusive state the pause cadence must NOT cover. It surfaces at once.
  dir=$(make_case wait-verdict-lost); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/lost.status"
  window="test:fm-lost"
  printf 'a bare shell prompt where the agent used to be\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/lost.meta"
  printf 'paused: awaiting the captain merge\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-lost_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "a bare shell prompt where the agent used to be")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999999 \
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "a live crew whose declared-wait verdict was lost stayed absorbed"; }
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -ge 1 ] || fail "a live crew whose declared-wait verdict was lost queued no stale wake"

  # (c) The worker resumed real work under the same declared pause. Run-step
  #     precedence reads it as working, so the wedge timer comes back and a frozen
  #     run still escalates past the threshold - the pause never parks it forever.
  dir=$(make_case wait-then-working); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/run.status"
  window="test:fm-run"
  printf 'a static pane while the pipeline runs CI\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/run.meta"
  printf 'paused: awaiting the captain merge\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-run_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "a static pane while the pipeline runs CI")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # First sighting: run-step precedence outranks the declared pause, so this is
  # absorbed as working and STARTS the wedge timer rather than the pause cadence.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: working · source: run-step · ci' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  if ! wait_live "$pid" 45; then
    reap "$pid"; fail "an actively-running crew under a declared pause was surfaced instead of absorbed: $(cat "$out")"
  fi
  [ -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "an actively-running crew under a declared pause did not start the wedge timer"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "an actively-running crew took the pause cadence instead of the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional working-absorb stop"

  # Age that timer past the threshold: the run is frozen, so it must escalate as a
  # possible wedge even though the status log still carries the declared pause.
  wait_numeric_file "$state/.stale-since-$key" 30 || fail "wedge timer never became readable"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: working · source: run-step · ci' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 60 || { reap "$pid"; fail "a frozen run under a declared pause never wedge-escalated"; }
  grep -F "possible wedge" "$state/.wake-queue" >/dev/null \
    || fail "a frozen run under a declared pause did not escalate as a possible wedge"

  # (d) The same lost verdict, but reached from a PRIMED recheck cache rather than
  #     a cold one. The cached paused verdict is replayed while the entry is fresh,
  #     so the surface is bounded by STALE_ESCALATE_SECS instead of immediate, and
  #     it must actually arrive once that entry has aged out.
  dir=$(make_case wait-verdict-lost-cached); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/cached.status"
  window="test:fm-cached"
  printf 'idle under a cached declared wait\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/cached.meta"
  printf 'paused: awaiting the captain merge\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-cached_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "idle under a cached declared wait")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  date +%s > "$state/.paused-rechecked-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  if ! wait_live "$pid" 45; then
    reap "$pid"; fail "a fresh recheck cache did not replay its paused verdict for a lost wait verdict: $(cat "$out")"
  fi
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || { reap "$pid"; fail "a fresh recheck cache queued $wakes stale wakes instead of replaying its paused verdict"; }
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text "idle under a cached declared wait")" ] \
    || { reap "$pid"; fail "a fresh recheck cache never classified the idle pane as stale: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional cached-pause absorb stop"

  # Age that cache entry past STALE_ESCALATE_SECS and redraw the pane: the next
  # fresh read of the authoritative state sees the lost verdict and surfaces it.
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$state/.paused-rechecked-$key"
  else touch -m -d "@$back" "$state/.paused-rechecked-$key"; fi
  printf 'idle under an expired cached wait\n' > "$capture_file"
  rm -f "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=999999 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 90 || { reap "$pid"; fail "an expired recheck cache kept absorbing a lost declared-wait verdict: $(cat "$out")"; }
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -ge 1 ] || fail "an expired recheck cache queued no stale wake for a lost declared-wait verdict"

  # (e) The same lost verdict on a FROZEN pane, where the hash never changes, so no
  #     fresh stale hash ever arrives to expire the recheck cache into a surface. It
  #     starts with a residual wedge timer and escalation count that the pause path
  #     must discard, must stay quiet below the cadence, and must still come back for
  #     a recheck once the declared wait itself is old.
  dir=$(make_case wait-verdict-lost-frozen); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/frozen.status"
  window="test:fm-frozen"
  printf 'a frozen pane under a standing declared wait\n' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=grok\nbackend=tmux\n' "$window" > "$state/frozen.meta"
  printf 'paused: awaiting the captain merge\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-frozen_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "a frozen pane under a standing declared wait")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  : > "$state/.paused-rechecked-$key"
  back=$(( $(date +%s) - 500 ))
  printf '%s\n' "$back" > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$state/.paused-rechecked-$key"
  else touch -m -d "@$back" "$state/.paused-rechecked-$key"; fi
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" 2>&1 &
  pid=$!
  if ! wait_live "$pid" 45; then
    reap "$pid"; fail "a frozen pane under a standing declared wait surfaced ahead of its pause cadence: $(cat "$out")"
  fi
  wakes=$(awk -F '\t' -v w="$window" '$3 == "stale" && $4 == w { n++ } END { print n + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$wakes" -eq 0 ] || { reap "$pid"; fail "a frozen pane under a standing declared wait queued $wakes stale wakes below its cadence"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "a frozen pane under a declared wait never recorded its pause cadence marker"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "a frozen pane under a declared wait kept a residual wedge timer"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "a frozen pane under a declared wait kept a residual escalation count"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional frozen-pane absorb stop"

  # Age the declared wait itself past PAUSE_RESURFACE_SECS. The pane is still frozen
  # and the recheck cache is still expired, so the cadence is what brings it back.
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-frozen_status"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=grok FM_FAKE_CREW_STATE='state: unknown · source: pane · harness state unavailable (unknown: bare shell)' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 \
    FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" >> "$out" 2>&1 &
  pid=$!
  wait_for_exit "$pid" 90 || { reap "$pid"; fail "a frozen pane under an aged declared wait never came back for its recheck: $(cat "$out")"; }
  grep -F "awaiting external" "$state/.wake-queue" >/dev/null \
    || fail "the frozen-pane recheck did not surface as a declared-pause recheck"
  grep -F "possible wedge" "$state/.wake-queue" >/dev/null \
    && fail "a frozen pane under a declared wait was escalated as a possible wedge"
  pass "absorbing a declared wait still surfaces a real blocker, a lost wait verdict cold, cached or frozen, and a frozen run"
}

test_secondmate_paused_resurfaces_in_normal_mode() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid back
  dir=$(make_case secondmate-paused-resurface); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-held.status"
  window="test:fm-secondmate-held"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-held.meta"
  printf 'paused: awaiting the upstream release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-held_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not re-surface a paused secondmate"
  grep -F "stale: $window" "$out" >/dev/null || fail "paused secondmate did not emit a stale recheck"
  grep -F "awaiting external" "$out" >/dev/null || fail "paused secondmate recheck omitted its external-wait reason"
  grep -F "possible wedge" "$out" >/dev/null && fail "paused secondmate was mislabeled a wedge"
  unset FM_FAKE_CREW_STATE
  pass "a declared paused secondmate re-surfaces on the bounded normal-mode cadence"
}

test_secondmate_nonpaused_stale_remains_suppressed() {
  local dir state fakebin out capture_file statusf window key pane_hash sig pid
  dir=$(make_case secondmate-stale-suppressed); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; statusf="$state/secondmate-working.status"
  window="test:fm-secondmate-working"
  printf 'idle while the parent supervises\n' > "$capture_file"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-working.meta"
  printf 'working: the parent supervises this secondmate\n' > "$statusf"
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-secondmate-working_status"
  key=$(printf '%s' "$window" | tr '.:/' '___')
  pane_hash=$(hash_text "idle while the parent supervises")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher surfaced an ordinary secondmate stale pane: $(cat "$out")"
  fi
  [ ! -s "$out" ] || { reap "$pid"; fail "ordinary secondmate stale pane printed a wake reason: $(cat "$out")"; }
  reap "$pid"
  pass "a non-paused secondmate retains normal stale suppression"
}

test_secondmate_unpause_clears_pause_tracking() {
  local dir state fakebin out statusf window key pid
  dir=$(make_case secondmate-unpause-clears); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; statusf="$state/secondmate-resumed.status"; window="test:fm-secondmate-resumed"
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/secondmate-resumed.meta"
  printf 'working: upstream landed\n' > "$statusf"
  printf '%s' "$(seen_sig "$statusf")" > "$state/.seen-secondmate-resumed_status"
  key=${window//:/_}
  key=${key//\//_}
  key=${key//./_}
  : > "$state/.paused-$key"
  : > "$state/.paused-rechecked-$key"
  : > "$state/.paused-resurfaced-$key"
  : > "$state/.stale-$key"
  : > "$state/.stale-since-$key"
  : > "$state/.wedge-escalations-$key"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 20 || fail "watcher exited while reconciling a resumed secondmate: $(cat "$out")"
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "resumed secondmate retained the pause marker"; }
  [ ! -e "$state/.stale-$key" ] || { reap "$pid"; fail "resumed secondmate retained stale tracking"; }
  [ ! -e "$state/.wedge-escalations-$key" ] || { reap "$pid"; fail "resumed secondmate retained wedge tracking"; }
  reap "$pid"
  pass "a resumed secondmate clears pause and stale tracking before stale exemption"
}

test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash() {
  local dir state fakebin out capture_file window key pane_hash sig pid i
  dir=$(make_case nonterminal-stale-pause-transition); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-transition"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/transition.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s\n' $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream release'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ -e "$state/.paused-$key" ] && [ ! -e "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  [ -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash did not enter paused mode"; }
  [ ! -e "$state/.stale-since-$key" ] || { reap "$pid"; fail "pause transition retained its wedge timer"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that entered pause was wedge-escalated: $(cat "$out")"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional entered-pause watcher stop"

  printf 'working: upstream landed, resuming\n' > "$state/transition.status"
  sig=$(seen_sig "$state/transition.status"); printf '%s' "$sig" > "$state/.seen-transition_status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  i=0
  while [ "$i" -lt 100 ] && kill -0 "$pid" 2>/dev/null; do
    [ ! -e "$state/.paused-$key" ] && [ -s "$state/.stale-since-$key" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  kill -0 "$pid" 2>/dev/null || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "unchanged stale hash retained paused mode after resume"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "unchanged stale hash did not restart wedge tracking after resume"; }
  wait_live "$pid" 30 || { reap "$pid"; fail "a stale hash that left pause did not resume wedge tracking: $(cat "$out")"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "unchanged stale hashes reclassify when a crew enters or leaves pause"
}

test_nonterminal_paused_rechecks_authoritative_state() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case nonterminal-paused-recheck); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-pause-recheck"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/pause-recheck.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/pause-recheck.status"
  sig=$(seen_sig "$state/pause-recheck.status"); printf '%s' "$sig" > "$state/.seen-pause-recheck_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "an active run behind a declared pause surfaced instead of resuming wedge tracking: $(cat "$out")"
  fi
  [ ! -e "$state/.paused-$key" ] || { reap "$pid"; fail "authoritative active run retained paused mode"; }
  [ -s "$state/.stale-since-$key" ] || { reap "$pid"; fail "authoritative active run did not resume wedge tracking"; }
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a declared pause is periodically rechecked against authoritative active-run state"
}

test_paused_authoritative_working_preserves_wedge_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case paused-working-preserves-wedge-timer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-paused-working"
  printf 'idle awaiting external\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/paused-working.meta"
  printf 'paused: awaiting the upstream release\n' > "$state/paused-working.status"
  sig=$(seen_sig "$state/paused-working.status"); printf '%s' "$sig" > "$state/.seen-paused-working_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle awaiting external")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"
  printf '1\n' > "$state/.count-$key"
  : > "$state/.paused-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "authoritative working state did not start wedge tracking"; }
  since=$(cat "$state/.stale-since-$key")
  sleep 2
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || { reap "$pid"; fail "repeat authoritative working recheck reset the wedge timer"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional authoritative-working stop"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "authoritative working state did not wedge-escalate past the threshold"
  grep -F "possible wedge" "$out" >/dev/null || fail "authoritative working wedge escalation omitted its reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "wedge timer remained after authoritative working escalation"
  unset FM_FAKE_CREW_STATE
  pass "a paused status overridden by authoritative working preserves its wedge timer and escalates"
}

# --- consecutive wedge escalations on the same pane demand deep inspection ----
# Root cause of the PR #252 incident's ~20 minutes of unnoticed green: each
# wedge escalation fires, gets classified as "still validating" one poll later
# (the timer restarts, see wedge_timer_check), and repeats forever on a pane
# that never changes. A single escalation reason looks identical every round,
# so nothing in the payload itself signals "this has now happened N times in a
# row" - that judgment call was left entirely to the supervisor noticing the
# repetition on its own. This is the safety-net fix: past
# FM_WEDGE_DEMAND_INSPECT_COUNT consecutive escalations on the SAME pane, the
# wake reason itself carries a "demand-deep-inspection" marker.

test_wedge_escalation_marks_demand_deep_inspection_after_threshold() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case wedge-escalation); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged.status"
  sig=$(seen_sig "$state/wedged.status"); printf '%s' "$sig" > "$state/.seen-wedged_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # The crew's pipeline is actively running: a static pane is normal (waiting on CI).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # Priming round: first sighting of this stale hash classifies and absorbs it
  # (establishing .stale-$key and starting the wedge timer) without going
  # through wedge_timer_check at all - mirrors the existing wedge tests' Phase A.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on the priming round (should absorb): $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    # Backdate the wedge timer past the threshold before each round, mirroring
    # the existing wedge-escalation tests' Phase B (the subsequent-sight timer
    # path does not re-read the crew state).
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 40 || fail "watcher did not escalate on consecutive wedge round $n: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge wedge escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "escalation counter did not persist across consecutive rounds"
  unset FM_FAKE_CREW_STATE
  pass "consecutive wedge escalations on the same pane accumulate and demand deep inspection at the threshold"
}

test_wedge_escalation_resets_when_pane_becomes_active() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case wedge-escalation-reset); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-wedged-reset"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/wedged-reset.meta"
  printf 'working: still monitoring ci\n' > "$state/wedged-reset.status"
  sig=$(seen_sig "$state/wedged-reset.status"); printf '%s' "$sig" > "$state/.seen-wedged-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # Pre-seed one escalation as if a prior wedge round already fired.
  printf '1\n' > "$state/.wedge-escalations-$key"
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'

  # The pane content changes (the crew is active again): the hash no longer
  # matches, so the watcher resets escalation bookkeeping instead of escalating.
  printf 'new output, crew active again' > "$capture_file"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited on a fresh (changed) pane hash: $(cat "$out")"
  fi
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a changed pane hash did not reset the wedge-escalation counter"
  reap "$pid"
  unset FM_FAKE_CREW_STATE
  pass "a pane becoming active again resets the consecutive wedge-escalation counter"
}

# --- busy pane duration bound: a completed-turn age gate on top of busy -----
# 2026-07 hibit-agent-focus-nonsteal-r1 incident: a busy pane (herdr "working"
# and/or the harness's rendered busy footer) is unconditional, unbounded proof
# of liveness in every existing classifier, so a genuinely hung foreground tool
# call behind a busy signature ran undetected for 25h. BUSY_TURN_MAX_SECS bounds
# how long a busy pane may run with no completed turn (state/<id>.turn-ended, or
# the task's spawn record before any turn completes); past the bound the SAME
# wedge_timer_check already used for a provably-working non-busy stale takes
# over, so escalation reuses the identical stale reason, escalation counter, and
# demand-deep-inspection marker - never an automatic interrupt or restart.

test_busy_pane_below_turn_age_bound_is_absorbed() {
  local dir state fakebin out capture_file window key sig pid
  dir=$(make_case busy-below-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-fresh"
  printf 'Working... (12.3s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-fresh.meta"
  record_pi_busy "$state" busy-fresh
  printf 'working: setup complete\n' > "$state/busy-fresh.status"
  sig=$(seen_sig "$state/busy-fresh.status"); printf '%s' "$sig" > "$state/.seen-busy-fresh_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch "$state/busy-fresh.turn-ended"
  prime_turnend_seen "$state/busy-fresh.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=999 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a busy pane below the turn-age bound was escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a busy pane below the turn-age bound printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a busy pane below the turn-age bound started a wedge timer"
  reap "$pid"
  pass "a busy worker below the turn-age bound remains working with no escalation"
}

test_busy_pane_stable_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-stable-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-stable"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-stable.meta"
  record_pi_busy "$state" busy-stable
  printf 'working: setup complete\n' > "$state/busy-stable.status"
  sig=$(seen_sig "$state/busy-stable.status"); printf '%s' "$sig" > "$state/.seen-busy-stable_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # No completed turn ever recorded for this task: age the spawn record itself.
  touch -t 200001010000 "$state/busy-stable.meta"

  # Phase A: past the bound, the stable-hash busy pane is absorbed but starts
  # the wedge timer (mirrors the existing provably-working-stale Phase A/B).
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a stable-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a stable-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional stable-hash phase-A stop"

  # Phase B: backdate the wedge timer past the threshold; the next poll escalates.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a stable-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation did not flag a possible wedge"
  pass "a busy worker with a stable pane hash still escalates once its completed-turn age reaches the bound"
}

# Regression fixture for the incident's actual masking condition: Pi's rendered
# elapsed-time footer changes every poll, so the pane hash never repeats and the
# watcher always takes the "new hash" branch, never the stable-hash one above.
test_busy_pane_changing_hash_escalates_past_turn_age_bound() {
  local dir state fakebin out capture_file window key pid
  dir=$(make_case busy-changing-hash-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-ticking"
  printf 'Working... (3600.1s)' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-ticking.meta"
  record_pi_busy "$state" busy-ticking
  printf 'working: setup complete\n' > "$state/busy-ticking.status"
  sig=$(seen_sig "$state/busy-ticking.status"); printf '%s' "$sig" > "$state/.seen-busy-ticking_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  touch -t 200001010000 "$state/busy-ticking.meta"
  # No pre-seeded .hash-<key>: with a real ticking elapsed footer, every poll
  # lands here (h != prev) - the reproduction's actual masking condition.

  # Phase A: first sight past the bound absorbs and starts the wedge timer,
  # without ever needing the "genuinely stale" hash-match path.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a changing-hash busy pane past the turn-age bound escalated before the wedge threshold: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a changing-hash busy pane past the turn-age bound did not start a wedge timer"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional changing-hash phase-A stop"

  # Phase B: another tick (still a fresh, never-before-seen hash) plus a
  # backdated wedge timer escalates exactly as the stable-hash case does.
  printf 'Working... (3601.2s)' > "$capture_file"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "a changing-hash busy pane did not wedge-escalate past the turn-age bound"
  grep -F "stale: $window" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not print the stale wake"
  grep -F "possible wedge" "$out" >/dev/null || fail "busy turn-age escalation (changing hash) did not flag a possible wedge"
  pass "a busy worker whose pane hash changes every poll still escalates once its completed-turn age reaches the bound"
}

test_busy_pane_turn_end_touch_resets_age() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-turn-end-resets-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-reset"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-reset.meta"
  record_pi_busy "$state" busy-reset
  printf 'working: setup complete\n' > "$state/busy-reset.status"
  sig=$(seen_sig "$state/busy-reset.status"); printf '%s' "$sig" > "$state/.seen-busy-reset_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  # A wedge is already mid-escalation, as if several over-age polls already ran.
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  printf '1\n' > "$state/.wedge-escalations-$key"
  # The worker's most recent turn just completed: touching turn-ended resets age.
  touch "$state/busy-reset.turn-ended"
  prime_turnend_seen "$state/busy-reset.turn-ended"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=3600 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a freshly completed turn on a busy pane was still escalated: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "a freshly completed turn on a busy pane printed a wake reason"
  [ ! -e "$state/.stale-since-$key" ] || fail "a freshly completed turn did not clear the wedge timer"
  [ ! -e "$state/.wedge-escalations-$key" ] || fail "a freshly completed turn did not clear the escalation counter"
  reap "$pid"
  pass "touching a busy worker's completed-turn marker resets the age and prevents an old-age escalation"
}

test_busy_pane_repeated_escalation_reaches_demand_deep_inspection() {
  local dir state fakebin out capture_file window key pane_hash sig pid n
  dir=$(make_case busy-turn-age-demand-inspect); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-demand-inspect"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-demand.meta"
  record_pi_busy "$state" busy-demand
  printf 'working: setup complete\n' > "$state/busy-demand.status"
  sig=$(seen_sig "$state/busy-demand.status"); printf '%s' "$sig" > "$state/.seen-busy-demand_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  touch -t 200001010000 "$state/busy-demand.turn-ended"
  prime_turnend_seen "$state/busy-demand.turn-ended"

  # Priming round: first sighting past the turn-age bound absorbs and starts
  # the wedge timer, mirroring the existing provably-working wedge tests.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "priming round for busy turn-age escalation was not absorbed: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional busy-wedge priming stop"

  n=1
  while [ "$n" -le 3 ]; do
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    : > "$out"
    PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
      FM_STATE_OVERRIDE="$state" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_POLL=1 FM_SIGNAL_GRACE=1 \
      FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
    pid=$!
    wait_for_exit "$pid" 40 || fail "busy turn-age escalation round $n did not escalate: $(cat "$out")"
    grep -F "escalation $n" "$out" >/dev/null || fail "busy turn-age round $n did not report escalation count $n: $(cat "$out")"
    if [ "$n" -lt 3 ]; then
      grep -F "demand-deep-inspection" "$out" >/dev/null && fail "busy turn-age round $n escalated to demand-deep-inspection before the threshold: $(cat "$out")"
    else
      grep -F "demand-deep-inspection" "$out" >/dev/null || fail "busy turn-age round $n (threshold) did not demand deep inspection: $(cat "$out")"
    fi
    ack_stopped_cycle "$state" || fail "could not acknowledge busy turn-age escalation round $n"
    n=$((n + 1))
  done
  [ "$(cat "$state/.wedge-escalations-$key" 2>/dev/null || echo 0)" = 3 ] || fail "busy turn-age escalation counter did not persist across consecutive rounds"
  pass "repeated busy turn-age escalations reuse the existing escalation counter and demand deep inspection at the threshold"
}

# Behavioral proof that the production default (no FM_BUSY_TURN_MAX_SECS override
# anywhere in this env) is 3600s: a completed turn 5 minutes old must not start a
# wedge timer, while one 66 minutes old must - bracketing the default around 3600
# without waiting a literal hour.
test_busy_pane_default_turn_age_bound_is_3600s() {
  local dir state fakebin out capture_file window key pane_hash sig pid
  dir=$(make_case busy-default-turn-age); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"; window="test:fm-busy-default"
  printf 'Working...' > "$capture_file"
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/busy-default.meta"
  record_pi_busy "$state" busy-default
  printf 'working: setup complete\n' > "$state/busy-default.status"
  sig=$(seen_sig "$state/busy-default.status"); printf '%s' "$sig" > "$state/.seen-busy-default_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "Working...")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"

  set_mtime $(( $(date +%s) - 300 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 5-minute-old completed turn tripped the default busy-turn-age bound: $(cat "$out")"
  fi
  [ ! -e "$state/.stale-since-$key" ] || fail "a 5-minute-old completed turn started a wedge timer under the default bound"
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional five-minute-bound stop"

  set_mtime $(( $(date +%s) - 4000 )) "$state/busy-default.turn-ended"
  prime_turnend_seen "$state/busy-default.turn-ended"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a 66-minute-old completed turn escalated before the wedge threshold under the default bound: $(cat "$out")"
  fi
  [ -s "$state/.stale-since-$key" ] || fail "a 66-minute-old completed turn did not start a wedge timer under the default bound (default is not 3600s)"
  reap "$pid"
  pass "the production default busy-turn-age bound is 3600s (5min under does not wedge, 66min over does)"
}

test_nonterminal_stale_repairs_missing_or_corrupt_timer() {
  local dir state fakebin out capture_file window key pane_hash sig pid since
  dir=$(make_case nonterminal-stale-timer-repair); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture_file="$dir/pane.txt"
  window="test:fm-quiet-timer"
  printf 'idle building output' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/quiet-timer.meta"
  printf 'working: still compiling\n' > "$state/quiet-timer.status"
  sig=$(seen_sig "$state/quiet-timer.status"); printf '%s' "$sig" > "$state/.seen-quiet-timer_status"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  pane_hash=$(hash_text "idle building output")
  printf '%s' "$pane_hash" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
  printf '%s' "$pane_hash" > "$state/.stale-$key"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with missing timer did not initialize stale-since"; }
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    fail "watcher exited while repairing a missing stale-since timer: $(cat "$out")"
  fi
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "missing stale-since repair enqueued a wake"; }
  reap "$pid"
  ack_stopped_cycle "$state" || fail "could not acknowledge the intentional missing-timer repair stop"

  printf 'corrupt\n' > "$state/.stale-since-$key"
  : > "$out"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_STATE_OVERRIDE="$state" FM_STALE_ESCALATE_SECS=999 FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_numeric_file "$state/.stale-since-$key" 30 || { reap "$pid"; fail "matching stale suppressor with corrupt timer did not repair stale-since"; }
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || true)
  [ "$since" != "corrupt" ] || { reap "$pid"; fail "corrupt stale-since value was left in place"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "corrupt stale-since repair enqueued a wake"; }
  reap "$pid"
  pass "matching non-terminal stale suppressors repair missing or corrupt stale-since timers"
}

# --- triage debug log stays size capped -------------------------------------

test_triage_log_size_cap_accepts_spaced_wc_counts() {
  local dir state fakebin out status_file pid lines i real_wc
  dir=$(make_case triage-log-spaced-wc); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  i=1
  while [ "$i" -le 3000 ]; do
    printf 'old line %04d\n' "$i" >> "$state/.watch-triage.log"
    i=$((i + 1))
  done
  # A wc whose byte count carries leading spaces, as BSD wc prints it; every other
  # read of a file size (the status presentation cursor's, too) stays correct.
  real_wc=$(command -v wc) || fail "could not locate wc for the spaced-count fixture"
  cat > "$fakebin/wc" <<SH
#!/usr/bin/env bash
set -u
if [ "\${1:-}" = "-c" ]; then
  n=\$("$real_wc" "\$@" | awk '{ print \$1 }') || exit 1
  printf '   %s\\n' "\$n"
  exit 0
fi
exec "$real_wc" "\$@"
SH
  chmod +x "$fakebin/wc"
  status_file="$state/task.status"
  printf 'working: compiling step 2\n' > "$status_file"
  # Provably working so the no-verb signal is absorbed (which is what writes the
  # triage log line under test).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 FM_WATCH_TRIAGE_LOG_MAX_BYTES=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a benign signal while testing log capping: $(cat "$out")"
  fi
  i=0
  while [ "$i" -lt 30 ]; do
    lines=$(awk 'END { print NR + 0 }' "$state/.watch-triage.log")
    [ "$lines" -le 2000 ] && break
    sleep 0.1
    i=$((i + 1))
  done
  [ "$lines" -le 2000 ] || { reap "$pid"; fail "triage log was not capped when wc emitted a spaced byte count (lines=$lines)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "benign signal enqueued a wake while testing log capping"; }
  reap "$pid"
  pass "triage log capping handles wc byte counts with leading spaces"
}

# --- process-event delivery -------------------------------------------------
# A durably captured process-event result publishes an ordinary `check` wake on
# the durable queue. The watcher must deliver that queued wake proactively -
# print an actionable reason and exit into the same rewake path every other
# actionable wake uses - rather than leaving it to be found by a manual drain.

# Run the runner against a case home. FM_ROOT_OVERRIDE (exported by the shared
# wake harness to keep the drain's tangle check inert) is pointed at a case-local
# root holding one fixture adapter with no terminal knowledge, and the claim root
# must stay inside the case so nothing here can observe a real home's source
# ownership.
pe_case() {  # <dir> <command>...
  local dir=$1
  shift
  mkdir -p "$dir/adapter-root/bin"
  printf '#!/usr/bin/env bash\nexit 2\n' > "$dir/adapter-root/bin/fm-procevent-fixture.sh"
  chmod +x "$dir/adapter-root/bin/fm-procevent-fixture.sh"
  FM_ROOT_OVERRIDE="$dir/adapter-root" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" FM_HOME="$dir" \
    "$ROOT/bin/fm-procevent.sh" "$@"
}

# Capture one real process-event result into <dir>'s home, then retire the
# source so the fixture holds exactly the reported end state: one durably
# captured, unhandled, queued result and no remaining poll work.
seed_captured_procevent_result() {  # <dir>
  local dir=$1 i=0
  pe_case "$dir" register fixture delivery-src -- \
    /bin/sh -c 'printf "fixture result\n"' >/dev/null || return 1
  pe_case "$dir" reconcile >/dev/null || return 1
  while [ "$i" -lt 100 ]; do
    [ -s "$dir/state/.wake-queue" ] && break
    sleep 0.1
    i=$((i + 1))
  done
  pe_case "$dir" retire delivery-src >/dev/null || return 1
  [ -s "$dir/state/.wake-queue" ]
}

# The watcher, scoped by FM_HOME rather than FM_STATE_OVERRIDE, so the
# per-cycle reconcile it launches resolves the same home's state.
procevent_watch_bg() {  # <dir> <out>
  local dir=$1 out=$2
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
}

test_procevent_captured_result_surfaces_proactively() {
  local dir state out drain_out pid beacon_age
  dir=$(make_case procevent-delivery); state="$dir/state"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"
  grep -F "procevent fixture delivery-src 1" "$state/.wake-queue" >/dev/null \
    || fail "the captured result was never published to the durable queue"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "a healthy watcher never surfaced a durably captured process-event result: $(cat "$out")"
  grep -F "check:" "$out" >/dev/null \
    || fail "the process-event wake was not reported as an actionable check: $(cat "$out")"
  grep -F "procevent:delivery-src:1" "$out" >/dev/null \
    || fail "the actionable reason did not name the queued result: $(cat "$out")"
  beacon_age=$(FM_STATE_OVERRIDE="$state" bash -c \
    '. "$1/bin/fm-wake-lib.sh"; fm_path_age "$2"' _ "$ROOT" "$state/.last-watcher-beat")
  [ "$beacon_age" -lt 60 ] || fail "the surfacing watcher was not a healthy one (beacon age ${beacon_age}s)"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the process-event wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F "procevent fixture delivery-src 1" >/dev/null \
    || fail "the process-event result was not queued for the drain that follows the wake"
  pass "a captured process-event result wakes a healthy watcher proactively, with no manual drain"
}

test_procevent_unacknowledged_result_redrains_until_handled() {
  local dir state out replay_out replay_err pid before after sequence generation
  dir=$(make_case procevent-redrain); state="$dir/state"
  out="$dir/watch.out"; replay_out="$dir/replay.out"; replay_err="$dir/replay.err"
  seed_captured_procevent_result "$dir" || fail "the fixture captured no process-event result"

  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "the first proactive wake never happened: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "drain after the first process-event wake failed"

  # An interrupted handler leaves the captured result durable. The successor
  # must re-surface it through recovery, then its drain must print the same row.
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged process-event result was not re-surfaced on re-arm: $(cat "$out")"
  grep -F 'check: rearm-resurface' "$out" >/dev/null \
    || fail "the successor did not report recovery for the unacknowledged result: $(cat "$out")"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$replay_out" 2> "$replay_err" \
    || fail "the successor could not re-drain the unacknowledged process-event result"
  grep "$(printf '\tcheck\t')" "$replay_out" | grep -F 'procevent fixture delivery-src 1' >/dev/null \
    || fail "the successor drain did not re-print the durable process-event row"

  pe_case "$dir" handled delivery-src 1 >/dev/null || fail "could not acknowledge the captured result"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "the replay drain omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "completed process-event handling could not acknowledge the replay"
  [ ! -s "$state/.wake-queue" ] || fail "acknowledged process-event replay remained durable"

  before=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  : > "$out"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  if ! wait_live "$pid" 40; then
    fail "a handled process-event result woke the watcher: $(cat "$out")"
  fi
  reap "$pid"
  after=$(awk 'END { print NR + 0 }' "$state/.wake-queue" 2>/dev/null || echo 0)
  [ "$after" = "$before" ] || fail "a handled result was announced again ($before -> $after queued records)"
  pass "an unacknowledged process-event result re-drains until handling is acknowledged"
}

test_procevent_marker_keys_are_injective() {
  local dir state out pid marker_count
  dir=$(make_case procevent-marker-identity); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:a.b:1" "check: procevent fixture a.b 1"
  append_wake "$state" check "procevent:a_b:1" "check: procevent fixture a_b 1"
  procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "colliding-looking process-event keys were not surfaced"
  grep -F "procevent:a.b:1" "$out" >/dev/null || fail "the dotted queue key was suppressed"
  grep -F "procevent:a_b:1" "$out" >/dev/null || fail "the underscored queue key was suppressed"
  marker_count=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | awk 'END { print NR + 0 }')
  [ "$marker_count" = 2 ] || fail "distinct queue keys produced $marker_count seen markers"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker identity fixture drain failed"
  pass "complete process-event queue keys map to distinct seen markers"
}

install_marker_mv_fault() {  # <dir>
  local dir=$1
  REAL_MV=$(command -v mv)
  export REAL_MV
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
dest=${!#}
case "$dest" in
  */.seen-procevent-*)
    case "${FM_MARKER_MV_MODE:-}" in
      pause)
        printf '1\n' > "$FM_MARKER_MV_READY"
        while [ ! -e "$FM_MARKER_MV_RELEASE" ]; do sleep 0.02; done
        ;;
      kill-before) kill -KILL "$PPID"; exit 1 ;;
      kill-after) "$REAL_MV" "$@" || exit; kill -KILL "$PPID"; exit 1 ;;
      fail) exit 1 ;;
    esac
    ;;
esac
exec "$REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
}

test_procevent_surface_serializes_with_drain() {
  local dir state out drain_out ready release pid drain_pid
  dir=$(make_case procevent-drain-race); state="$dir/state"; out="$dir/watch.out"
  drain_out="$dir/drain.out"; ready="$dir/marker-ready"; release="$dir/marker-release"
  append_wake "$state" check "procevent:drain-race:1" "check: procevent fixture drain-race 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=pause FM_MARKER_MV_READY="$ready" FM_MARKER_MV_RELEASE="$release" \
    procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_numeric_file "$ready" 100 || fail "the watcher never reached its marker commit boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" &
  drain_pid=$!
  wait_live "$drain_pid" 10 || fail "a concurrent drain split the surfacing transition"
  [ -s "$state/.wake-queue" ] || fail "the concurrent drain consumed the record before marker commit"
  touch "$release"
  wait "$pid" || fail "the paused watcher did not finish surfacing"
  wait "$drain_pid" || fail "the concurrent drain failed after surfacing committed"
  grep -F "procevent:drain-race:1" "$drain_out" >/dev/null \
    || fail "the serialized drain lost the process-event record"
  pass "queue revalidation, proactive output, and marker commit serialize with drain"
}

test_procevent_surface_crash_boundaries() {
  local dir state out fifo pid reader marker exit_status replay_err sequence generation
  dir=$(make_case procevent-output-fail); state="$dir/state"; out="$dir/watch.out"; fifo="$dir/output.fifo"
  append_wake "$state" check "procevent:output-fail:1" "check: procevent fixture output-fail 1"
  mkfifo "$fifo"
  sh -c ': < "$1"' _ "$fifo" & reader=$!
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$fifo" &
  pid=$!
  wait "$reader" || true
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived a failed actionable output write"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "failed output committed a suppression marker"
  [ -s "$state/.wake-queue" ] || fail "failed output consumed the durable queue record"
  procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100 || fail "the record was not replayable after output failure"
  grep -F "procevent:output-fail:1" "$out" >/dev/null || fail "output failure lost proactive replay"

  dir=$(make_case procevent-before-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:before-marker:1" "check: procevent fixture before-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-before procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected pre-marker crash"
  grep -F "procevent:before-marker:1" "$out" >/dev/null || fail "the pre-marker crash happened before output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "a pre-marker crash committed suppression"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 || fail "a pre-marker crash was not replayable"

  dir=$(make_case procevent-after-marker); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:after-marker:1" "check: procevent fixture after-marker 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=kill-after procevent_watch_bg "$dir" "$out"; pid=$!
  wait_for_exit "$pid" 100
  exit_status=$?
  [ "$exit_status" -ne 124 ] || fail "the watcher survived the injected post-marker crash"
  grep -F "procevent:after-marker:1" "$out" >/dev/null || fail "the post-marker crash lost actionable output"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -n "$marker" ] || fail "the post-marker crash did not reach marker commit"
  : > "$out.replay"
  procevent_watch_bg "$dir" "$out.replay"; pid=$!
  wait_for_exit "$pid" 100 \
    || fail "an unacknowledged delivered record was not re-surfaced on re-arm: $(cat "$out.replay")"
  grep -F 'check: rearm-resurface' "$out.replay" >/dev/null \
    || fail "the successor did not recover the delivered-but-unacknowledged record: $(cat "$out.replay")"
  replay_err="$out.replay.err"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out.replay.drain" 2> "$replay_err" \
    || fail "post-marker successor drain failed"
  grep "$(printf '\tcheck\t')" "$out.replay.drain" | grep -F 'procevent fixture after-marker 1' >/dev/null \
    || fail "post-marker successor did not re-drain the durable record"
  sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$replay_err")
  generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$replay_err")
  [ -n "$sequence" ] && [ -n "$generation" ] \
    || fail "post-marker replay omitted its post-handling acknowledgement boundary"
  FM_STATE_OVERRIDE="$state" "$DRAIN" --ack-through "$sequence" --recovery-generation "$generation" \
    || fail "post-marker replay acknowledgement failed"
  [ ! -s "$state/.wake-queue" ] || fail "post-marker acknowledgement left the durable record queued"
  pass "surfacing failures replay until post-handling acknowledgement"
}

test_procevent_marker_failure_exits_and_replays() {
  local dir state out pid marker output_count
  dir=$(make_case procevent-marker-failure); state="$dir/state"; out="$dir/watch.out"
  append_wake "$state" check "procevent:marker-failure:1" "check: procevent fixture marker-failure 1"
  install_marker_mv_fault "$dir"
  FM_MARKER_MV_MODE=fail procevent_watch_bg "$dir" "$out"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not end the actionable watcher cycle successfully"
  output_count=$(grep -Fc "procevent:marker-failure:1" "$out" || true)
  [ "$output_count" = 1 ] || fail "marker failure printed the actionable reason $output_count times"
  marker=$(find "$state" -maxdepth 1 -name '.seen-procevent-*' -type f | head -1)
  [ -z "$marker" ] || fail "marker failure committed suppression"
  [ ! -e "$state/.wake-queue.lock" ] && [ ! -L "$state/.wake-queue.lock" ] \
    || fail "marker failure left the queue lock held"
  procevent_watch_bg "$dir" "$out.replay"
  pid=$!
  wait_for_exit "$pid" 100 || fail "marker failure did not leave the durable record replayable"
  grep -F "procevent:marker-failure:1" "$out.replay" >/dev/null \
    || fail "marker failure lost the later proactive replay"
  FM_STATE_OVERRIDE="$state" "$DRAIN" >/dev/null 2>&1 || fail "marker-failure fixture drain failed"
  pass "marker failure exits through the shared wake owner, releases its lock, and replays later"
}

# --- logbook boards: the one inbound channel an empty fleet still has -------
#
# A home with a logbook enabled and NOTHING in flight is the exposed case: the
# board poll is the only way a card answer reaches firstmate, and the watcher's
# own check sweep is the only thing that runs it. Before this pair, an empty
# fleet asked for no watcher at all, so the watcher was free to lapse exactly
# where the board was the sole inbound channel. The two cases below pin both
# halves - the guard demands a watcher, and that watcher delivers the wake.

# Arm one registered board poll under the reserved state/logbook-*.check.sh
# namespace, the way the connector's enable step leaves it behind.
arm_logbook_board() {  # <dir> <shim-id> <line-it-prints>
  local dir=$1 id=$2 line=$3 state
  state="$dir/state"
  cat > "$state/$id.check.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "$line"
EOF
  chmod 0700 "$state/$id.check.sh" || return 1
  FM_HOME="$dir" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null
}

test_logbook_only_home_demands_a_watcher() {
  local dir state root out status
  dir=$(make_case logbook-guard); state="$dir/state"
  root="$dir/root"; mkdir -p "$root"
  arm_logbook_board "$dir" logbook-watch 'logbook-response card-17' \
    || fail "could not arm the logbook board poll fixture"
  [ -z "$(find "$state" -maxdepth 1 -name '*.meta' -print -quit)" ] \
    || fail "the logbook fixture must leave the fleet empty"

  out=$(FM_ROOT_OVERRIDE="$root" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-guard.sh" 2>&1); status=$?
  expect_code 0 "$status" "the guard warns about a lapsed watcher, it never blocks"
  assert_contains "$out" "WATCHER DOWN - SUPERVISION IS OFF" \
    "an enabled logbook board with no watcher must raise the supervision alarm"
  assert_contains "$out" "Logbook board polling needs supervision" \
    "the alarm must name the board poll as the supervision need"
  assert_not_contains "$out" "X-mode relay polling" \
    "a logbook-only home must not be reported as a Relay home"

  rm -f "$state/logbook-watch.check.sh" "$state/logbook-watch.check-trust" \
    "$state/.guard-watcher-stale-banner"
  out=$(FM_ROOT_OVERRIDE="$root" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-guard.sh" 2>&1)
  [ -z "$out" ] || fail "the same empty home stayed loud after the board poll was removed: $out"
  pass "an enabled logbook board makes an empty fleet demand a watcher; removing it goes quiet again"
}

test_logbook_board_wake_reaches_an_empty_fleet() {
  local dir state out drain_out pid
  dir=$(make_case logbook-wake); state="$dir/state"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  arm_logbook_board "$dir" logbook-watch 'logbook-response card-17' \
    || fail "could not arm the logbook board poll fixture"
  [ -z "$(find "$state" -maxdepth 1 -name '*.meta' -print -quit)" ] \
    || fail "the logbook fixture must leave the fleet empty"

  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_POLL=0.2 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=0 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 100 \
    || fail "the watcher never surfaced a board answer on an empty fleet: $(cat "$out")"
  grep -F "check: $state/logbook-watch.check.sh: logbook-response card-17" "$out" >/dev/null \
    || fail "the board poll did not run on the normal check cadence: $(cat "$out")"
  # The watcher runs the non-executing legacy-check migration before it sweeps
  # anything, so a registered board shim must come out the other side still
  # armed - an unregistered one would be quarantined and take the supervision
  # need down with it.
  [ -f "$state/logbook-watch.check.sh" ] \
    || fail "the registered board poll did not survive the watcher's startup migration"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null \
    || fail "drain after the logbook wake failed"
  grep "$(printf '\tcheck\t')" "$drain_out" | grep -F 'logbook-response card-17' >/dev/null \
    || fail "the board answer was not durably queued for the drain: $(cat "$drain_out")"
  pass "a logbook board answer wakes the watcher and reaches the durable queue with no task in flight"
}

# --- heartbeat: no-change absorbed, backstop surfaces a missed status --------

test_heartbeat_no_change_absorbed() {
  local dir state fakebin out pid
  dir=$(make_case heartbeat-absorb); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  # A truly quiet fleet (no windows, no statuses) with a fast heartbeat cadence.
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "watcher exited for a no-change heartbeat (should absorb): $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "no-change heartbeat printed a wake reason: $(cat "$out")"
  [ ! -s "$state/.wake-queue" ] || fail "no-change heartbeat enqueued a durable wake record"
  [ "$(cat "$state/.heartbeat-streak" 2>/dev/null || echo 0)" -ge 1 ] || fail "heartbeat backoff streak did not advance while absorbing"
  reap "$pid"
  pass "a heartbeat with no captain-relevant change is absorbed and backs off the cadence"
}

test_heartbeat_backstop_surfaces_unsurfaced_status() {
  local dir state fakebin out drain_out sig pid
  dir=$(make_case heartbeat-backstop); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  # A captain-relevant status whose .seen-* signature ALREADY matches (so the
  # per-poll signal scan stays quiet) but which was never surfaced (no
  # .hb-surfaced-* marker). This stands in for a per-wake-path miss; the heartbeat
  # fleet-scan backstop must catch it and wake firstmate.
  printf 'done: PR https://example.test/pr/5\n' > "$state/miss.status"
  sig=$(seen_sig "$state/miss.status"); printf '%s' "$sig" > "$state/.seen-miss_status"
  PATH="$fakebin:$PATH" FM_STATE_OVERRIDE="$state" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=1 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "heartbeat backstop did not surface an unsurfaced captain-relevant status"
  grep -Fx "heartbeat" "$out" >/dev/null || fail "backstop did not exit with a heartbeat wake"
  [ "$(cat "$state/.hb-surfaced-miss" 2>/dev/null || true)" = "done: PR https://example.test/pr/5" ] \
    || fail "backstop did not record the status as surfaced (would re-fire next heartbeat)"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the backstop heartbeat failed"
  grep "$(printf '\theartbeat\t')" "$drain_out" >/dev/null || fail "backstop heartbeat was not queued"
  pass "heartbeat backstop fail-safe surfaces a captain-relevant status the per-wake path missed"
}

# --- beacon stays fresh while absorbing -------------------------------------

test_beacon_stays_fresh_while_absorbing() {
  local dir state fakebin out status_file pid m1 m2 now
  dir=$(make_case beacon-fresh); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  status_file="$state/task.status"
  printf 'working: a\n' > "$status_file"
  # Provably working so the working: notes are absorbed (the path that must keep the
  # beacon fresh).
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_live "$pid" 15 || { reap "$pid"; fail "watcher exited while absorbing the first benign signal"; }
  m1=$(file_mtime "$state/.last-watcher-beat")
  # A second benign signal keeps it absorbing; the beacon must keep advancing.
  printf 'working: b\n' >> "$status_file"
  wait_live "$pid" 20 || { reap "$pid"; fail "watcher exited while absorbing a second benign signal"; }
  m2=$(file_mtime "$state/.last-watcher-beat")
  now=$(date +%s)
  if [ -z "$m1" ] || [ -z "$m2" ]; then
    reap "$pid"
    fail "watcher beacon missing while absorbing"
  fi
  [ "$m2" -ge "$m1" ] || { reap "$pid"; fail "beacon mtime regressed while absorbing"; }
  [ "$(( now - m2 ))" -lt 10 ] || { reap "$pid"; fail "beacon went stale while absorbing (age $(( now - m2 ))s)"; }
  [ ! -s "$state/.wake-queue" ] || { reap "$pid"; fail "absorbing benign signals enqueued a wake"; }
  reap "$pid"
  pass "the liveness beacon stays fresh while the watcher absorbs benign wakes (fm-guard never false-alarms)"
}

# --- afk coherence: the daemon owns triage; the watcher does not double-triage ---

test_afk_present_reverts_watcher_to_one_shot() {
  local dir state fakebin out drain_out status_file pid
  dir=$(make_case afk-coherence); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"
  status_file="$state/task.status"
  printf 'working: routine note\n' > "$status_file"
  date '+%s' > "$state/.afk"   # away mode: the supervise-daemon owns triage
  # Set a PROVABLY-WORKING verdict: if afk failed to bypass the provably-working
  # check, this no-verb signal would be absorbed (not surfaced). The test asserting
  # a surface therefore also proves afk reverts to one-shot and skips the costly read.
  export FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)'
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "with .afk present the watcher did not exit one-shot for a benign signal"
  grep -F "signal: $status_file" "$out" >/dev/null || fail "afk-mode watcher did not surface the signal for the daemon"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after the afk-mode signal failed"
  grep "$(printf '\tsignal\t')" "$drain_out" | grep -F "$status_file" >/dev/null \
    || fail "afk-mode benign signal was not queued for the daemon to classify"
  pass "with .afk present the watcher reverts to one-shot so the daemon owns triage (no double-triage)"
}

# A paused pane can first appear as a changed hash. In AFK mode that initial path
# must still hand off the plain window identity to the daemon, rather than running
# the normal-mode pause re-surface and decorating the stale identity.
test_afk_paused_changed_pane_hands_off_plain_stale() {
  local dir state fakebin out drain_out capture_file statusf window key sig pid back
  dir=$(make_case afk-paused-changed-pane); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; drain_out="$dir/drain.out"; capture_file="$dir/pane.txt"
  window="test:fm-afk-held"
  printf 'idle, awaiting upstream\n' > "$capture_file"
  printf 'window=%s\nkind=ship\n' "$window" > "$state/afk-held.meta"
  statusf="$state/afk-held.status"
  printf 'paused: awaiting the upstream tool release\n' > "$statusf"
  back=$(( $(date +%s) - 500 ))
  if [ "$(uname)" = Darwin ]; then touch -mt "$(date -r "$back" '+%Y%m%d%H%M.%S')" "$statusf"
  else touch -m -d "@$back" "$statusf"; fi
  sig=$(seen_sig "$statusf"); printf '%s' "$sig" > "$state/.seen-afk-held_status"
  date '+%s' > "$state/.afk"
  key=$(printf '%s' "$window" | tr '.:/' '___')

  # Deliberately do not seed .hash-*: this is the changed-pane path that used to
  # call handle_paused_stale before AFK's one-shot daemon handoff.
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture_file" \
    FM_FAKE_CREW_STATE='state: paused · source: status-log · awaiting the upstream tool release' \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_PAUSE_RESURFACE_SECS=240 FM_POLL=0.2 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$WATCH" > "$out" &
  pid=$!
  wait_for_exit "$pid" 40 || fail "AFK paused changed pane did not hand off a stale wake"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "AFK paused stale did not preserve its plain window identity: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null && fail "AFK watcher decorated a stale identity instead of handing it to the daemon"
  [ ! -e "$state/.paused-$key" ] || fail "AFK watcher recorded normal-mode pause tracking instead of handing off"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$drain_out" 2>/dev/null || fail "drain after AFK paused stale failed"
  grep "$(printf '\tstale\t')" "$drain_out" | grep -F "stale: $window" >/dev/null \
    || fail "AFK paused stale was not queued with the plain window identity"
  pass "AFK changed paused panes hand off plain stale identities for daemon-owned pause triage"
}

# --- repeat proofs: routine wakes settled in bash, captain-relevant ones kept ---
# The always-on watcher settles a wake that only repeats what firstmate already
# saw (fm-classify-lib.sh "Repeat proofs"), logs what it absorbed and why, and
# still wakes for every captain-relevant verb and every fact it cannot prove
# unchanged. Away mode keeps its one-shot hand-off.

# run_watch_case <state> <fakebin> <out> <window> <capture-file> [env...]: one
# watcher cycle against <window>'s fake pane, in the background.
run_watch_case() {
  local state=$1 fakebin=$2 out=$3 window=$4 capture=$5
  shift 5
  env PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$window" FM_FAKE_TMUX_CAPTURE="$capture" \
    FM_STATE_OVERRIDE="$state" FM_CREW_STATE_BIN="$fakebin/fm-crew-state.sh" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$WATCH" > "$out" &
}

# prime_stale_hash <state> <window> <pane-text>: record <pane-text> as already
# seen once, so the next poll of an unchanged pane is a fresh stale sighting.
prime_stale_hash() {
  local state=$1 window=$2 text=$3 key
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '%s' "$(hash_text "$text")" > "$state/.hash-$key"
  printf '1\n' > "$state/.count-$key"
}

# surface_done_signal <dir> <task> <window> <status-text> [open]: let a real
# watcher cycle surface <task>'s captain-relevant status as a signal wake, then
# acknowledge it, so its surfaced facts are on record exactly as in production.
# The worker's turn ends after it writes the line, unless "open" keeps the turn
# that wrote it running, so its last turn end is older than the line.
surface_done_signal() {
  local dir=$1 task=$2 window=$3 text=$4 turn=${5:-ended} state fakebin out pid now
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/surface.out"
  now=$(date +%s)
  printf 'window=%s\nkind=ship\n' "$window" > "$state/$task.meta"
  printf '%s\n' "$text" > "$state/$task.status"
  : > "$state/$task.turn-ended"
  if [ "$turn" = open ]; then
    set_mtime $((now - 300)) "$state/$task.turn-ended"
  else
    set_mtime $((now - 60)) "$state/$task.status"
    set_mtime $((now - 30)) "$state/$task.turn-ended"
  fi
  prime_turnend_seen "$state/$task.turn-ended"
  watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "watcher did not surface $task's captain-relevant line: $(cat "$out")"
  grep -F "signal: $state/$task.status" "$out" >/dev/null || fail "the captain-relevant line was not surfaced as a signal"
  [ -s "$(surfaced_facts_path "$state" "$task")" ] || fail "surfacing $task's line recorded no surfaced facts"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge $task's surfaced signal"
}

test_resting_stale_repeat_absorbed() {
  local dir state fakebin out capture window key pid
  dir=$(make_case resting-stale-repeat); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-shipped"
  surface_done_signal "$dir" shipped "$window" 'done: PR https://example.test/pr/7'
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'pane redrawn after the finish' > "$capture"
  prime_stale_hash "$state" "$window" 'pane redrawn after the finish'
  FM_FAKE_CREW_STATE='state: done · source: status-log · PR https://example.test/pr/7' \
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a redrawn pane of a finished task whose facts already reached firstmate woke it: $(cat "$out")"
  fi
  reap "$pid"
  [ ! -s "$out" ] || fail "the repeated resting stale printed a wake reason"
  grep -F "$(printf '\tstale\t')" "$state/.wake-queue" >/dev/null 2>&1 && fail "the repeated resting stale was enqueued"
  [ "$(cat "$state/.stale-$key" 2>/dev/null || true)" = "$(hash_text 'pane redrawn after the finish')" ] \
    || fail "the absorbed hash was not recorded as classified"
  grep -F "absorbed stale (done, unchanged since its last surfaced wake): $window" "$state/.watch-triage.log" >/dev/null \
    || fail "the absorbed resting stale left no triage record"
  pass "a resting task's redrawn pane whose facts already reached firstmate is absorbed with a triage record"
}

test_resting_stale_with_new_facts_surfaced() {
  local dir state fakebin out capture window pid case_name crew
  for case_name in turn-ended run-step blocked afk; do
    dir=$(make_case "resting-stale-new-$case_name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-rest-$case_name"
    if [ "$case_name" = blocked ]; then
      surface_done_signal "$dir" rest "$window" 'blocked: need the staging credential'
    else
      surface_done_signal "$dir" rest "$window" 'done: PR https://example.test/pr/8'
    fi
    printf 'pane after %s' "$case_name" > "$capture"
    prime_stale_hash "$state" "$window" "pane after $case_name"
    crew='state: done · source: status-log · PR https://example.test/pr/8'
    case "$case_name" in
      turn-ended)
        # A turn that ended after the surfaced wake is a fact firstmate has not seen.
        touch "$state/rest.turn-ended"
        prime_turnend_seen "$state/rest.turn-ended"
        ;;
      run-step) crew='state: parked · source: run-step · awaiting approval at review' ;;
      blocked) crew='state: blocked · source: status-log · need the staging credential' ;;
      afk) date '+%s' > "$state/.afk" ;;
    esac
    FM_FAKE_CREW_STATE="$crew" run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
    pid=$!
    wait_for_exit "$pid" 40 || fail "a resting stale with new facts ($case_name) did not wake firstmate"
    grep -Fx "stale: $window" "$out" >/dev/null || fail "the $case_name stale did not print its wake reason: $(cat "$out")"
    grep -F "$(printf '\tstale\t')$window" "$state/.wake-queue" >/dev/null || fail "the $case_name stale was not enqueued"
  done
  pass "a resting stale still wakes firstmate after a later turn end, a run-step verdict, a blocked state, or in away mode"
}

# A worker that writes its done: line and keeps working in the same turn, then
# stops mid-turn at a permission prompt with no turn end, never rested after that
# line: its new idle screen wakes firstmate though its status, turn-end mark, and
# current state all match the surfaced wake. Once its turn ends, the wake that
# carries the turn end records it at rest, and an unchanged redraw is settled.
test_done_then_mid_turn_stop_wakes_until_turn_ends() {
  local dir state fakebin out capture window pid
  dir=$(make_case done-mid-turn); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-midturn"
  surface_done_signal "$dir" midturn "$window" 'done: PR https://example.test/pr/12' open
  export FM_FAKE_CREW_STATE='state: done · source: status-log · PR https://example.test/pr/12'

  printf 'Allow edit to src/app.ts?  1. Yes  2. No' > "$capture"
  prime_stale_hash "$state" "$window" 'Allow edit to src/app.ts?  1. Yes  2. No'
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  wait_for_exit "$pid" 40 || fail "a worker stopped mid-turn after its done: line was absorbed as a resting repeat"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "the mid-turn stop did not print its stale reason: $(cat "$out")"
  grep -F "$(printf '\tstale\t')$window" "$state/.wake-queue" >/dev/null || fail "the mid-turn stop was not enqueued"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the mid-turn stop"

  touch "$state/midturn.turn-ended"
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  wait_for_exit "$pid" 40 || fail "the turn end after the done: line did not wake firstmate"
  grep -F "signal: $state/midturn.turn-ended" "$out" >/dev/null || fail "the turn end did not print its signal: $(cat "$out")"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the turn end"

  printf 'idle prompt after the finish' > "$capture"
  prime_stale_hash "$state" "$window" 'idle prompt after the finish'
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a redraw after the turn end was surfaced again: $(cat "$out")"
  fi
  reap "$pid"
  grep -F "absorbed stale (done, unchanged since its last surfaced wake): $window" "$state/.watch-triage.log" >/dev/null \
    || fail "the redraw after the turn end was not absorbed as a resting repeat"
  unset FM_FAKE_CREW_STATE
  pass "a worker stopped mid-turn after its done: line wakes firstmate, and once its turn ends a redraw is settled"
}

# A firstmate memo written after the worker's turn ended is not the worker's own
# line: the next wake that records the same status content still finds the worker
# at rest, so a redraw after it is settled.
test_firstmate_note_after_turn_end_keeps_rest() {
  local dir state fakebin out capture window pid
  dir=$(make_case note-after-rest); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-noted"
  surface_done_signal "$dir" noted "$window" 'done: PR https://example.test/pr/13'
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-status-note.sh" noted 'relayed the PR to the captain' 2>/dev/null \
    || fail "could not write firstmate's memo"
  export FM_FAKE_CREW_STATE='state: parked · source: run-step · awaiting approval at review'

  # A run-step verdict the surfaced signal never read is new, so this screen wakes.
  printf 'gate pane 1' > "$capture"
  prime_stale_hash "$state" "$window" 'gate pane 1'
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  wait_for_exit "$pid" 40 || fail "a run-step verdict the surfaced wake never read did not wake firstmate"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "the new verdict did not print its stale reason: $(cat "$out")"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the new verdict's stale"

  printf 'gate pane 2' > "$capture"
  prime_stale_hash "$state" "$window" 'gate pane 2'
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "firstmate's memo after the turn end made a resting worker's redraw wake: $(cat "$out")"
  fi
  reap "$pid"
  grep -F "absorbed stale (parked, unchanged since its last surfaced wake): $window" "$state/.watch-triage.log" >/dev/null \
    || fail "the redraw after firstmate's memo was not absorbed as a resting repeat"
  unset FM_FAKE_CREW_STATE
  pass "a firstmate memo after the worker's turn ended does not stop its redraws from being settled"
}

# A paused worker is not provably working, so its signals reach firstmate at
# once: a new paused: declaration (for example its answer to firstmate's
# "confirm the wait still holds"), and a later bare turn-end after it, which
# may follow a re-engagement that stopped on a question.
test_paused_worker_signals_wake() {
  local dir state fakebin out pid case_name
  for case_name in declaration lone-turn-end; do
    dir=$(make_case "paused-signal-$case_name"); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    printf 'window=test:fm-waiter\nkind=ship\n' > "$state/waiter.meta"
    printf 'working: suite started\npaused: waiting on the three smoke arms\n' > "$state/waiter.status"
    [ "$case_name" = declaration ] || prime_status_seen "$state" "$state/waiter.status"
    : > "$state/waiter.turn-ended"
    FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting on the three smoke arms' \
      watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_exit "$pid" 40 || fail "a paused worker's $case_name signal was absorbed"
    grep -F "signal: " "$out" >/dev/null || fail "the $case_name signal did not print its reason: $(cat "$out")"
    grep -F "$(printf '\tsignal\t')waiter.turn-ended" "$state/.wake-queue" >/dev/null \
      || fail "the $case_name signal's turn-end was not enqueued"
    if [ "$case_name" = declaration ]; then
      grep -F "$(printf '\tsignal\t')waiter.status" "$state/.wake-queue" >/dev/null \
        || fail "the new paused: declaration was not enqueued"
    fi
  done
  pass "a paused worker's new paused: declaration and its later bare turn-end both wake firstmate"
}

# A worker firstmate re-engages after its finish was surfaced can stop mid-turn,
# at an interactive menu say, with no new status line and no turn end, so its
# recorded facts still match. Seeing its pane busy drops that record, so the idle
# pane that follows wakes firstmate. The same fixture never seen busy is
# absorbed, so the wake comes from the busy sighting alone.
test_reengaged_resting_task_wakes_after_busy() {
  local dir state fakebin out capture window gen pid
  dir=$(make_case reengaged-resting); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-rework"
  surface_done_signal "$dir" rework "$window" 'done: PR https://example.test/pr/11'
  printf 'harness=pi\n' >> "$state/rework.meta"
  export FM_FAKE_CREW_STATE='state: done · source: status-log · PR https://example.test/pr/11'

  printf 'finished pane redrawn' > "$capture"
  prime_stale_hash "$state" "$window" 'finished pane redrawn'
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the redrawn pane of a finished task woke firstmate: $(cat "$out")"
  fi
  reap "$pid"
  grep -F "absorbed stale (done, unchanged since its last surfaced wake): $window" "$state/.watch-triage.log" >/dev/null \
    || fail "the redrawn pane of a finished task was not absorbed as a resting repeat"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the absorbed redraw's stop"

  # Firstmate re-engages the worker, and the watcher sees its pane busy.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" rework) || fail "could not record the worker busy"
  printf 'Working on the rework' > "$capture"
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=999
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a busy re-engaged worker woke firstmate: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the busy round's stop"

  # It stops mid-turn on a new screen: same status, no turn end, same verdict.
  "$ROOT/bin/fm-busy-event.sh" apply "$state" rework idle --gen "$gen" --source pi-ext --event agent-end \
    || fail "could not record the worker idle"
  printf 'Pick one: 1. keep the old API  2. migrate the callers' > "$capture"
  prime_stale_hash "$state" "$window" 'Pick one: 1. keep the old API  2. migrate the callers'
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture"
  pid=$!
  wait_for_exit "$pid" 40 || fail "a re-engaged worker that stopped mid-turn was absorbed as a resting repeat"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "the stopped re-engaged worker did not print its stale reason: $(cat "$out")"
  grep -F "$(printf '\tstale\t')$window" "$state/.wake-queue" >/dev/null || fail "the stopped re-engaged worker was not enqueued"
  unset FM_FAKE_CREW_STATE
  pass "a finished task's worker seen busy again, then idle on a new screen with unchanged facts, wakes firstmate"
}

# A crew whose run step reports it done or parked while its last status line is a
# routine working: line has no repeat proof on the stale path: every new screen
# wakes firstmate, as it does on main, even when its status, turn end, and current
# state are all unchanged since the previous stale wake. Each new screen still
# costs one current-state read.
test_resting_crew_under_working_line_wakes_on_every_new_screen() {
  local dir state fakebin out capture window pid round reads verdict name
  for verdict in 'state: done · source: run-step · checks green' \
    'state: parked · source: run-step · awaiting approval at review'; do
    name=${verdict#state: }; name=${name%% *}
    dir=$(make_case "working-line-$name"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-gated"; reads="$dir/crew-reads"
    cat > "$fakebin/fm-crew-state.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "${1:-}" >> "$FM_TEST_CREW_READS"
printf '%s\n' "$FM_FAKE_CREW_STATE"
SH
    chmod +x "$fakebin/fm-crew-state.sh"
    printf 'window=%s\nkind=ship\n' "$window" > "$state/gated.meta"
    printf 'working: validating the branch\n' > "$state/gated.status"
    prime_status_seen "$state" "$state/gated.status"
    export FM_FAKE_CREW_STATE="$verdict"
    for round in 1 2; do
      printf 'gate pane %s' "$round" > "$capture"
      prime_stale_hash "$state" "$window" "gate pane $round"
      : > "$out"; : > "$reads"
      run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_TEST_CREW_READS="$reads"
      pid=$!
      wait_for_exit "$pid" 40 || fail "screen $round of a $name crew under a working: line did not wake firstmate"
      grep -Fx "stale: $window" "$out" >/dev/null || fail "screen $round of the $name crew did not print its reason: $(cat "$out")"
      [ "$(grep -c . "$reads")" -eq 1 ] \
        || fail "screen $round of the $name crew read the crew state $(grep -c . "$reads") times, not once"
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge screen $round of the $name crew"
    done
    unset FM_FAKE_CREW_STATE
  done
  pass "a done or parked crew under a working: line wakes firstmate on every new screen, one state read each"
}

# record_pi_state <state-dir> <id> <busy|idle>: the Pi extension's busy verdict
# for <id>, as its agent_start and agent_settled events record it.
record_pi_state() {
  local state=$1 id=$2 to=$3 gen
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" "$id")
  "$ROOT/bin/fm-busy-event.sh" apply "$state" "$id" "$to" --gen "$gen" \
    --source pi-ext --event "agent-$to"
}

# busy_turn_case <name>: a Pi crew in a busy turn past FM_BUSY_TURN_MAX_SECS (no
# completed turn, spawn record aged) under away mode. Echoes the case dir.
busy_turn_case() {
  local dir state
  dir=$(make_case "$1"); state="$dir/state"
  printf 'window=test:fm-longbusy\nkind=ship\nharness=pi\n' > "$state/longbusy.meta"
  printf 'working: long refactor\n' > "$state/longbusy.status"
  prime_status_seen "$state" "$state/longbusy.status"
  touch -t 200001010000 "$state/longbusy.meta"
  date '+%s' > "$state/.afk"
  printf '%s\n' "$dir"
}

# Away mode keeps main's busy-turn wedge timer: when a long busy turn's busy
# verdict drops for one poll while its screen moves, that move restarts the
# timer, so the first busy poll after it starts a fresh FM_STALE_ESCALATE_SECS
# wait instead of escalating on the timer from before the move.
test_away_mode_moved_idle_screen_restarts_busy_turn_timer() {
  local dir state fakebin out capture window key pid i moved since
  dir=$(busy_turn_case afk-busy-turn-move); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-longbusy"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  prime_stale_hash "$state" "$window" 'turn screen 1'
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  record_pi_state "$state" longbusy idle
  printf 'turn screen 2' > "$capture"
  moved=$(hash_text 'turn screen 2')
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240
  pid=$!
  i=0
  while [ "$(cat "$state/.hash-$key" 2>/dev/null || true)" != "$moved" ] && [ "$i" -lt 100 ]; do
    sleep 0.1; i=$((i + 1))
  done
  reap "$pid"
  [ "$i" -lt 100 ] || fail "the watcher never polled the moved screen"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the moved-screen poll"

  record_pi_busy "$state" longbusy
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the first busy poll after the screen moved escalated on the timer from before the move: $(cat "$out")"
  fi
  reap "$pid"
  since=$(cat "$state/.stale-since-$key" 2>/dev/null || echo 0)
  [ "$since" -ge $(( $(date +%s) - 60 )) ] || fail "the busy-turn wedge timer was not restarted after the screen moved (since=$since)"
  pass "away mode: a long busy turn whose verdict drops for one poll while its screen moves restarts its wedge timer"
}

# Away mode keeps main's busy-turn wedge timer through a stably idle screen: the
# stale path hands that screen to the daemon without touching the running timer.
test_away_mode_idle_screen_keeps_busy_turn_timer() {
  local dir state fakebin out capture window key pid since
  dir=$(busy_turn_case afk-busy-turn-idle); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-longbusy"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  record_pi_state "$state" longbusy idle
  printf 'turn screen' > "$capture"
  prime_stale_hash "$state" "$window" 'turn screen'
  since=$(( $(date +%s) - 100 ))
  printf '%s\n' "$since" > "$state/.stale-since-$key"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240
  pid=$!
  wait_for_exit "$pid" 40 || fail "away mode did not hand the idle screen to the daemon"
  grep -Fx "stale: $window" "$out" >/dev/null || fail "the idle screen did not print its stale reason: $(cat "$out")"
  [ "$(cat "$state/.stale-since-$key" 2>/dev/null || true)" = "$since" ] \
    || fail "a stably idle screen in away mode dropped the running busy-turn wedge timer"
  pass "away mode: a stably idle screen does not drop a running busy-turn wedge timer"
}

test_captain_verbs_wake_despite_resting_crew() {
  local dir state fakebin out pid line verb
  for line in 'done: PR https://example.test/pr/9' 'needs-decision: pick A or B' \
    'blocked: need the staging credential' 'failed: build broke on main'; do
    verb=${line%%:*}
    dir=$(make_case "captain-verb-$verb"); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
    printf 'window=test:fm-verb\nkind=ship\n' > "$state/verb.meta"
    printf 'paused: waiting on review\n%s\n' "$line" > "$state/verb.status"
    FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting on review' \
      watch_bg "$state" "$fakebin" "$out"
    pid=$!
    wait_for_exit "$pid" 40 || fail "a $verb: line did not wake firstmate under a resting crew verdict"
    grep -F "$(printf '\tsignal\t')verb.status" "$state/.wake-queue" >/dev/null || fail "the $verb: line was not enqueued"
  done
  pass "done:, needs-decision:, blocked:, and failed: lines wake firstmate even when the crew rests"
}

# A routine line landing in the same grace window as a captain-relevant one must
# not shadow it: the signal classification reads only the newest line, so the
# watcher also refuses to absorb while any line past the drain's presentation
# cursor is captain-relevant. Once a drain presented that line, a later routine
# line is absorbed again.
test_unread_captain_line_never_shadowed() {
  local dir state fakebin out pid
  dir=$(make_case shadowed-decision-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  printf 'window=test:fm-shadow\nkind=ship\n' > "$state/shadow.meta"
  printf 'needs-decision: pick A or B\nworking: running the suite meanwhile\n' > "$state/shadow.status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "a provably-working line shadowed an unread needs-decision line"
  grep -F "$(printf '\tsignal\t')shadow.status" "$state/.wake-queue" >/dev/null || fail "the shadowed decision was not enqueued"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the shadowed decision"

  # The drain presented both lines, so the next routine line is absorbed again.
  printf 'working: suite half done\n' >> "$state/shadow.status"
  : > "$out"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    watch_bg "$state" "$fakebin" "$out"
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "a routine line after a presented decision woke firstmate: $(cat "$out")"
  fi
  reap "$pid"
  grep -F "absorbed benign signal:" "$state/.watch-triage.log" >/dev/null \
    || fail "the later routine line was not absorbed"

  dir=$(make_case shadowed-blocked-working); state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"
  printf 'window=test:fm-shadow\nkind=ship\n' > "$state/shadow.meta"
  printf 'blocked: need the staging credential\nworking: retrying with the cached one\n' > "$state/shadow.status"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    watch_bg "$state" "$fakebin" "$out"
  pid=$!
  wait_for_exit "$pid" 40 || fail "a provably-working line shadowed an unread blocked line"
  grep -F "$(printf '\tsignal\t')shadow.status" "$state/.wake-queue" >/dev/null || fail "the shadowed blocker was not enqueued"
  pass "an unread captain-relevant line wakes firstmate even when a later routine line would be absorbed"
}

# fake_gh <fakebin>: a gh stand-in for PR activity reads. It prints
# $FM_FAKE_GH_ACTIVITY, or fails when FM_FAKE_GH_FAIL=1.
fake_gh() {
  cat > "$1/gh" <<'SH'
#!/usr/bin/env bash
[ "${FM_FAKE_GH_FAIL:-0}" = 1 ] && exit 1
printf '%s\n' "${FM_FAKE_GH_ACTIVITY:-OPEN 2026-12-01T00:00:00Z abc123 REVIEW_REQUIRED 0 0}"
SH
  chmod +x "$1/gh"
}

# age_file <seconds> <file>: backdate <file>'s mtime.
age_file() {
  set_mtime $(( $(date +%s) - $1 )) "$2"
}

test_paused_recheck_repeat_absorbed_until_facts_move() {
  local dir state fakebin out capture window key pid round phase shown_at
  dir=$(make_case paused-recheck-repeat); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-prwait"
  fake_gh "$fakebin"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'window=%s\nkind=ship\npr=https://github.com/example/repo/pull/42\n' "$window" > "$state/prwait.meta"
  printf 'paused: PR https://github.com/example/repo/pull/42 waits on the captain review\n' > "$state/prwait.status"
  age_file 600 "$state/prwait.status"
  prime_status_seen "$state" "$state/prwait.status"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · PR waits on the captain review'

  # The first recheck of a pause always reaches firstmate and records its facts.
  # An unchanged recheck is absorbed while the recheck firstmate was last shown is
  # under a day old, and reaches firstmate again once that shown recheck is a day old.
  round=0
  for phase in first repeat day-old activity unreadable; do
    round=$((round + 1))
    printf 'idle pane %s' "$round" > "$capture"
    prime_stale_hash "$state" "$window" "idle pane $round"
    [ ! -e "$state/.paused-resurfaced-$key" ] || age_file 600 "$state/.paused-resurfaced-$key"
    if [ "$phase" = day-old ]; then
      shown_at=$(( $(date +%s) - 86400 ))
      if ! sed "s/^at=.*/at=$shown_at/" "$state/.paused-presented-$key" > "$state/.paused-presented-$key.tmp" \
        || ! mv "$state/.paused-presented-$key.tmp" "$state/.paused-presented-$key"; then
        fail "could not age the presented recheck"
      fi
    fi
    case "$phase" in
      first|repeat|day-old) export FM_FAKE_GH_ACTIVITY='OPEN 2026-12-01T00:00:00Z abc123 REVIEW_REQUIRED 0 0'; unset FM_FAKE_GH_FAIL ;;
      activity) export FM_FAKE_GH_ACTIVITY='OPEN 2026-12-02T09:00:00Z abc123 APPROVED 1 0' ;;
      unreadable) export FM_FAKE_GH_FAIL=1 ;;
    esac
    : > "$out"
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_PAUSE_RESURFACE_SECS=240 \
      FM_FAKE_TMUX_CURRENT_COMMAND=zsh
    pid=$!
    if [ "$phase" = repeat ]; then
      if ! wait_live "$pid" 30; then
        reap "$pid"; fail "an unchanged paused recheck woke firstmate again: $(cat "$out")"
      fi
      reap "$pid"
      grep -F "$(printf '\tstale\t')$window" "$state/.wake-queue" >/dev/null 2>&1 \
        && fail "the unchanged paused recheck was enqueued"
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the absorbed recheck's stop"
      grep -F "absorbed paused recheck (nothing changed since the recheck it last presented" "$state/.watch-triage.log" >/dev/null \
        || fail "the absorbed recheck left no triage record"
      continue
    fi
    wait_for_exit "$pid" 40 || fail "the $phase paused recheck did not wake firstmate: $(cat "$out")"
    grep -F "awaiting external" "$out" >/dev/null || fail "the $phase recheck was not labeled a declared-pause recheck"
    case "$phase" in
      first)
        grep -Fx 'pr_activity=OPEN 2026-12-01T00:00:00Z abc123 REVIEW_REQUIRED 0 0' "$state/.paused-presented-$key" >/dev/null \
          || fail "the first recheck did not record the PR activity it presented"
        ;;
      day-old)
        shown_at=$(sed -n 's/^at=//p' "$state/.paused-presented-$key")
        [ "$shown_at" -gt $(( $(date +%s) - 600 )) ] \
          || fail "the recheck shown after a day did not become the new presented record (at=$shown_at)"
        ;;
      unreadable)
        [ ! -e "$state/.paused-presented-$key" ] || fail "a recheck with unreadable PR activity kept a presented-facts record"
        ;;
    esac
    ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the $phase recheck"
  done
  unset FM_FAKE_CREW_STATE FM_FAKE_GH_ACTIVITY FM_FAKE_GH_FAIL
  pass "a declared-pause recheck reaches firstmate first, is absorbed while nothing moves for under a day, and wakes again after a day, on PR activity, or on an unreadable PR"
}

# A paused secondmate is the one paused path the watcher still runs in away mode.
# Outside away mode a real first recheck records the facts it presented, and the
# unchanged second recheck is absorbed; the same unchanged recheck in away mode
# still reaches firstmate.
test_paused_recheck_afk_unchanged() {
  local dir state fakebin out capture window key pid mode
  dir=$(make_case paused-recheck-afk); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-mate"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'window=%s\nkind=secondmate\n' "$window" > "$state/mate.meta"
  printf 'paused: waiting on the captain\n' > "$state/mate.status"
  age_file 600 "$state/mate.status"
  prime_status_seen "$state" "$state/mate.status"
  printf 'idle mate' > "$capture"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting on the captain'
  for mode in first repeat afk; do
    prime_stale_hash "$state" "$window" 'idle mate'
    [ ! -e "$state/.paused-resurfaced-$key" ] || age_file 600 "$state/.paused-resurfaced-$key"
    [ "$mode" != afk ] || date '+%s' > "$state/.afk"
    : > "$out"
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_PAUSE_RESURFACE_SECS=240
    pid=$!
    if [ "$mode" = repeat ]; then
      if ! wait_live "$pid" 30; then
        reap "$pid"; fail "outside away mode an unchanged paused recheck woke firstmate: $(cat "$out")"
      fi
      reap "$pid"
      grep -F "absorbed paused recheck (nothing changed since the recheck it last presented" "$state/.watch-triage.log" >/dev/null \
        || fail "outside away mode the unchanged recheck was not absorbed"
    else
      wait_for_exit "$pid" 40 || fail "the $mode paused recheck did not reach firstmate"
      grep -F "awaiting external" "$out" >/dev/null || fail "the $mode paused recheck was not delivered: $(cat "$out")"
    fi
    [ "$mode" = afk ] || ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the $mode recheck"
  done
  unset FM_FAKE_CREW_STATE
  pass "away mode delivers a due declared-pause recheck that outside away mode is absorbed as unchanged"
}

# make_send_stub <dir>: a tmux stand-in for bin/fm-send.sh alone, on its own PATH
# entry so the watcher keeps the case's pane fake. It confirms a delivery the way
# a live agent's empty composer does, and logs every send-keys call.
make_send_stub() {
  local bin="$1/sendbin"
  mkdir -p "$bin"
  cat > "$bin/tmux" <<'SH'
#!/usr/bin/env bash
set -u
case "${1:-}" in
  send-keys) printf 'send-keys %s\n' "$*" >> "$FM_TMUX_LOG"; exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) printf 'claude\n'; exit 0 ;;
        *pane_tty*) exit 0 ;;
      esac
    done
    printf '%%1\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) printf '%s\n' "${FM_FAKE_TMUX_WINDOW#*:}"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$bin/tmux"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$bin/sleep"
  chmod +x "$bin/sleep"
  printf '%s\n' "$bin"
}

# A steer firstmate sends after a declared-pause recheck re-engages the worker.
# If it stops again before the watcher ever sees its pane busy - at a permission
# prompt, say - its status, turn end, and current state are unchanged, so the
# next due recheck must still reach firstmate rather than read as a repeat of
# the recheck it answered.
test_steer_reengages_paused_recheck() {
  local dir state fakebin sendbin out capture window key pid
  dir=$(make_case paused-recheck-steer); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-steered"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'window=%s\nkind=ship\nharness=claude\n' "$window" > "$state/steered.meta"
  printf 'paused: waiting on the upstream release\n' > "$state/steered.status"
  age_file 600 "$state/steered.status"
  prime_status_seen "$state" "$state/steered.status"
  printf 'idle pane' > "$capture"
  export FM_FAKE_CREW_STATE='state: paused · source: status-log · waiting on the upstream release'

  prime_stale_hash "$state" "$window" 'idle pane'
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_PAUSE_RESURFACE_SECS=240 \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude
  pid=$!
  wait_for_exit "$pid" 40 || fail "the first declared-pause recheck did not wake firstmate: $(cat "$out")"
  grep -F "awaiting external" "$out" >/dev/null || fail "the first recheck was not delivered: $(cat "$out")"
  [ -s "$state/.paused-presented-$key" ] || fail "the first recheck recorded no presented facts"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the first recheck"

  sendbin=$(make_send_stub "$dir")
  PATH="$sendbin:$PATH" FM_HOME="$dir" FM_ROOT_OVERRIDE="$dir" FM_STATE_OVERRIDE="$state" \
    FM_TMUX_LOG="$dir/tmux.log" FM_FAKE_TMUX_WINDOW="$window" FM_SEND_SETTLE=0 FM_GUARD_READ_ONLY=1 \
    "$ROOT/bin/fm-send.sh" steered "upstream is released, continue" >/dev/null 2>"$dir/send.err" \
    || fail "the steer was not delivered: $(cat "$dir/send.err")"
  grep -F "Enter" "$dir/tmux.log" >/dev/null || fail "the steer was never submitted"

  age_file 600 "$state/.paused-resurfaced-$key"
  prime_stale_hash "$state" "$window" 'idle pane'
  : > "$out"
  run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_PAUSE_RESURFACE_SECS=240 \
    FM_FAKE_TMUX_CURRENT_COMMAND=claude
  pid=$!
  wait_for_exit "$pid" 40 || fail "the recheck after a delivered steer was absorbed as a repeat"
  grep -F "awaiting external" "$out" >/dev/null || fail "the recheck after the steer was not delivered: $(cat "$out")"
  unset FM_FAKE_CREW_STATE
  pass "a due declared-pause recheck still wakes firstmate after a delivered steer the watcher never saw start"
}

# A hung PR read must not stall the watcher's poll loop: the activity read has a
# fixed 20-second bound, so a due recheck whose gh never answers (it sleeps a
# minute here) surfaces well inside that minute with its PR activity unreadable.
test_paused_recheck_hung_pr_read_surfaces_promptly() {
  local dir state fakebin out capture window key pid
  dir=$(make_case paused-recheck-hung-gh); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-prhang"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf '#!/usr/bin/env bash\nsleep 60\n' > "$fakebin/gh"
  chmod +x "$fakebin/gh"
  printf 'window=%s\nkind=ship\npr=https://github.com/example/repo/pull/43\n' "$window" > "$state/prhang.meta"
  printf 'paused: PR https://github.com/example/repo/pull/43 waits on the captain review\n' > "$state/prhang.status"
  age_file 600 "$state/prhang.status"
  prime_status_seen "$state" "$state/prhang.status"
  printf 'idle pane' > "$capture"
  prime_stale_hash "$state" "$window" 'idle pane'
  FM_FAKE_CREW_STATE='state: paused · source: status-log · PR waits on the captain review' \
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_PAUSE_RESURFACE_SECS=240 \
    FM_FAKE_TMUX_CURRENT_COMMAND=zsh
  pid=$!
  wait_for_exit "$pid" 400 || fail "a hung PR activity read stalled the watcher past its bound"
  grep -F "awaiting external" "$out" >/dev/null || fail "the recheck behind a hung PR read was not surfaced: $(cat "$out")"
  [ ! -e "$state/.paused-presented-$key" ] || fail "a recheck whose PR read hung kept a presented-facts record"
  pass "a declared-pause recheck whose PR read hangs surfaces within the bound, with its PR activity unreadable"
}

# wedge_progress_case <name>: a provably-working crew on a static pane whose
# recorded worktree is a real git repository, primed so the next rounds reach
# the wedge timer. Echoes the case dir.
wedge_progress_case() {
  local dir state fakebin out capture window pid
  dir=$(make_case "$1"); state="$dir/state"; fakebin="$dir/fakebin"
  out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-longturn"
  fm_git_init_commit "$dir/wt" >/dev/null 2>&1 || fail "could not create the fixture worktree"
  printf 'window=%s\nkind=ship\nworktree=%s\n' "$window" "$dir/wt" > "$state/longturn.meta"
  printf 'working: long refactor\n' > "$state/longturn.status"
  prime_status_seen "$state" "$state/longturn.status"
  printf 'static building output' > "$capture"
  prime_stale_hash "$state" "$window" 'static building output'
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_STALE_ESCALATE_SECS=999
  pid=$!
  if ! wait_live "$pid" 30; then
    reap "$pid"; fail "the wedge priming round woke firstmate: $(cat "$out")"
  fi
  reap "$pid"
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the wedge priming stop"
  printf '%s\n' "$dir"
}

# wedge_round <dir>: one wedge check past the threshold; 0 when it escalated.
wedge_round() {
  local dir=$1 state fakebin out window key pid
  state="$dir/state"; fakebin="$dir/fakebin"; out="$dir/watch.out"; window="test:fm-longturn"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  : > "$out"
  FM_FAKE_CREW_STATE='state: working · source: run-step · validating (running)' \
    run_watch_case "$state" "$fakebin" "$out" "$window" "$dir/pane.txt" FM_STALE_ESCALATE_SECS=240
  pid=$!
  if wait_live "$pid" 30; then
    reap "$pid"
    ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge an absorbed wedge check's stop"
    return 1
  fi
  wait "$pid" 2>/dev/null || true
  ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge a wedge escalation"
  return 0
}

test_wedge_check_absorbed_on_proven_progress() {
  local dir state out key
  dir=$(wedge_progress_case wedge-progress); state="$dir/state"; out="$dir/watch.out"
  key=$(printf '%s' "test:fm-longturn" | tr ':/.' '___')
  # The first check of a streak always reaches firstmate.
  wedge_round "$dir" || fail "the first wedge check of a streak was absorbed"
  grep -F "escalation 1" "$out" >/dev/null || fail "the first wedge check did not escalate as escalation 1: $(cat "$out")"
  # A worktree edit since that check is proven progress: absorbed and logged.
  printf 'more work\n' >> "$dir/wt/README.md"
  wedge_round "$dir" && fail "a wedge check after a worktree edit still woke firstmate: $(cat "$out")"
  grep -F "wedge check (progress proven since the last check: files)" "$state/.watch-triage.log" >/dev/null \
    || fail "the absorbed wedge check left no triage record naming what moved"
  [ "$(cat "$state/.wedge-escalations-$key")" = 0 ] || fail "proven progress did not reset the consecutive escalation count"
  # A commit is progress too.
  git -C "$dir/wt" commit -qam 'checkpoint' >/dev/null 2>&1 || fail "could not commit in the fixture worktree"
  wedge_round "$dir" && fail "a wedge check after a commit still woke firstmate"
  grep -F "progress proven since the last check: head files" "$state/.watch-triage.log" >/dev/null \
    || fail "a commit was not reported as moving the head"
  # No progress since the last check escalates again, counting afresh.
  wedge_round "$dir" || fail "a wedge check with no progress since the last check was absorbed"
  grep -F "escalation 1" "$out" >/dev/null || fail "the escalation after progress did not count afresh: $(cat "$out")"
  wedge_round "$dir" || fail "a second check with no progress was absorbed"
  grep -F "escalation 2" "$out" >/dev/null || fail "consecutive checks with no progress did not accumulate: $(cat "$out")"
  pass "a repeated wedge check is absorbed only on proven worktree progress, and no progress still escalates and counts toward deep inspection"
}

test_wedge_check_without_worktree_proof_escalates() {
  local dir out
  dir=$(wedge_progress_case wedge-no-proof); out="$dir/watch.out"
  wedge_round "$dir" || fail "the first wedge check was absorbed"
  # An unreadable worktree is no proof, so the repeat escalates.
  rm -rf "$dir/wt"
  wedge_round "$dir" || fail "a wedge check with an unreadable worktree was absorbed"
  grep -F "escalation 2" "$out" >/dev/null || fail "the unproven repeat did not escalate as escalation 2: $(cat "$out")"
  pass "a wedge check with no readable progress proof escalates exactly as before"
}

# The wedge progress proof counts only the worker's own status lines. A line
# firstmate writes into the task's status log - an answered decision's close
# (bin/fm-send.sh --resolve-key), a by-hand close or memo (bin/fm-status-note.sh),
# a pending-reply close (bin/fm-pending-reply-lib.sh), or a captain-held transfer
# (bin/fm-decision-hold.sh), each in its writer's exact shape - is no progress, so
# a worker with no commit, no worktree change, and no line of its own still
# escalates on every check and keeps its consecutive count.
test_wedge_check_ignores_firstmate_status_lines() {
  local dir state out n line
  dir=$(wedge_progress_case wedge-firstmate-lines); state="$dir/state"; out="$dir/watch.out"
  wedge_round "$dir" || fail "the first wedge check of a streak was absorbed"
  n=1
  for line in \
    'resolved [key=pick-db]: answered: use postgres' \
    'resolved [key=pick-cache]: firstmate: closed by hand, the captain chose redis' \
    'resolved [key=pending-reply-q1]: pending-reply-resolved: task=longturn pending-reply-id=q1 via=reply' \
    'note: firstmate: checked the CI run, still queued' \
    'captain-held [key=pick-ui]: tracked by longturn/pick-ui'; do
    printf '%s\n' "$line" >> "$state/longturn.status"
    prime_status_seen "$state" "$state/longturn.status"
    n=$((n + 1))
    wedge_round "$dir" || fail "a wedge check whose only status change was firstmate's line was absorbed as progress: $line"
    grep -F "escalation $n" "$out" >/dev/null \
      || fail "firstmate's line broke the consecutive escalation count ($line): $(cat "$out")"
  done
  pass "a firstmate-written status line is no wedge progress: the worker still escalates and keeps its consecutive count"
}

# The busy-turn wedge timer runs in away mode too. There a repeated check must
# escalate as before even when outside away mode the same facts would prove
# progress and absorb it.
test_busy_wedge_check_progress_absorbed_except_in_away_mode() {
  local dir state fakebin out capture window key pid mode
  for mode in normal afk; do
    dir=$(make_case "busy-wedge-progress-$mode"); state="$dir/state"; fakebin="$dir/fakebin"
    out="$dir/watch.out"; capture="$dir/pane.txt"; window="test:fm-busy-long"
    fm_git_init_commit "$dir/wt" >/dev/null 2>&1 || fail "could not create the fixture worktree"
    printf 'Working...' > "$capture"
    printf 'window=%s\nkind=ship\nharness=pi\nworktree=%s\n' "$window" "$dir/wt" > "$state/busy-long.meta"
    record_pi_busy "$state" busy-long
    printf 'working: long refactor\n' > "$state/busy-long.status"
    prime_status_seen "$state" "$state/busy-long.status"
    prime_stale_hash "$state" "$window" 'Working...'
    touch -t 200001010000 "$state/busy-long.meta"
    key=$(printf '%s' "$window" | tr ':/.' '___')
    # An earlier check of this streak already reached firstmate, and the worktree
    # has moved since the baseline it recorded.
    printf '1\n' > "$state/.wedge-escalations-$key"
    printf 'head=earlier files=earlier status=earlier turn=none\n' > "$state/.wedge-progress-$key"
    echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    [ "$mode" = normal ] || date '+%s' > "$state/.afk"
    run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240
    pid=$!
    if [ "$mode" = normal ]; then
      if ! wait_live "$pid" 30; then
        reap "$pid"; fail "a long busy turn with proven progress woke firstmate: $(cat "$out")"
      fi
      reap "$pid"
      grep -F "absorbed busy (no completed turn) wedge check (progress proven since the last check: head files status)" \
        "$state/.watch-triage.log" >/dev/null || fail "the absorbed busy wedge check left no triage record: $(cat "$state/.watch-triage.log" 2>/dev/null)"
    else
      wait_for_exit "$pid" 40 || fail "away mode absorbed a busy wedge check"
      grep -F "escalation 2" "$out" >/dev/null || fail "away mode did not escalate the repeated busy wedge check: $(cat "$out")"
      # The worktree moved before away mode; the first check after it must not
      # count that as progress since the check away mode escalated.
      rm -f "$state/.afk"
      ack_stopped_cycle "$state" >/dev/null || fail "could not acknowledge the away-mode escalation"
      echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
      : > "$out"
      run_watch_case "$state" "$fakebin" "$out" "$window" "$capture" FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240
      pid=$!
      wait_for_exit "$pid" 40 || fail "the first wedge check after away mode was absorbed against a baseline from before it"
      grep -F "escalation 3" "$out" >/dev/null || fail "the first wedge check after away mode did not escalate: $(cat "$out")"
    fi
  done
  pass "a long busy turn with proven worktree progress is absorbed, while away mode escalates it and the first check after it compares afresh"
}

# repeat_round <dir> <window> <wake|quiet|redrawn> <what> <pane-text> [env...]: one watcher
# cycle that sees <pane-text> as a settled screen, then acknowledges it.
# redrawn is quiet, but the first poll sees <pane-text> replace the previous screen.
repeat_round() {
  local dir=$1 window=$2 want=$3 what=$4 text=$5 seen=$5 polls=30 pid
  shift 5
  if [ "$want" = redrawn ]; then
    seen=$(cat "$dir/pane.txt"); want=quiet; polls=60
  fi
  printf '%s' "$text" > "$dir/pane.txt"
  prime_stale_hash "$dir/state" "$window" "$seen"
  : > "$dir/watch.out"
  run_watch_case "$dir/state" "$dir/fakebin" "$dir/watch.out" "$window" "$dir/pane.txt" "$@"
  pid=$!
  if [ "$want" = wake ]; then
    wait_for_exit "$pid" 40 || fail "$what did not wake firstmate"
  elif ! wait_live "$pid" "$polls"; then
    reap "$pid"; fail "$what woke firstmate: $(cat "$dir/watch.out")"
  else
    reap "$pid"
  fi
  ack_stopped_cycle "$dir/state" >/dev/null || fail "could not acknowledge the cycle for: $what"
}

test_busy_declared_wait_reported_once_never_as_wedge() {
  local dir state key window="test:fm-holding"
  local -a waiting=(FM_BUSY_TURN_MAX_SECS=1 FM_STALE_ESCALATE_SECS=240 FM_PAUSE_RESURFACE_SECS=999999
    'FM_FAKE_CREW_STATE=state: working · source: pane · harness busy (pi-ext)')
  dir=$(make_case busy-declared-wait); state="$dir/state"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'window=%s\nkind=ship\nharness=pi\n' "$window" > "$state/holding.meta"
  touch -t 200001010000 "$state/holding.meta"
  record_pi_busy "$state" holding
  printf 'paused: watching the release build in the foreground\n' > "$state/holding.status"
  age_file 600 "$state/holding.status"
  prime_status_seen "$state" "$state/holding.status"

  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  repeat_round "$dir" "$window" wake "a busy declared wait at the stuck limit" 'waiting 1s' "${waiting[@]}"
  if ! grep -F "awaiting external" "$dir/watch.out" >/dev/null || grep -F "possible wedge" "$dir/watch.out" >/dev/null; then
    fail "a busy declared wait at the stuck limit was not reported as its declared wait: $(cat "$dir/watch.out")"
  fi
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  repeat_round "$dir" "$window" redrawn "an unchanged busy declared wait on a redrawn screen" 'waiting 2s' "${waiting[@]}"
  grep -F "wedge check (declared wait, unchanged" "$state/.watch-triage.log" >/dev/null \
    || fail "the unchanged busy declared wait never reached its stuck limit: $(cat "$state/.watch-triage.log" 2>/dev/null)"

  task_reengaged "$state" holding "$window"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  repeat_round "$dir" "$window" wake "a busy declared wait after a steer" 'steered 1s' "${waiting[@]}"
  grep -F "awaiting external" "$dir/watch.out" >/dev/null \
    || fail "a busy declared wait after a steer was not reported again as its declared wait: $(cat "$dir/watch.out")"

  printf 'captain-held [key=release]: tracked by holding-decision-release\n' >> "$state/holding.status"
  prime_status_seen "$state" "$state/holding.status"
  echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
  repeat_round "$dir" "$window" wake "a busy turn under firstmate's captain-held line" 'steered 2s' "${waiting[@]}"
  grep -F "possible wedge" "$dir/watch.out" >/dev/null \
    || fail "a busy turn under firstmate's captain-held line was not escalated as a wedge: $(cat "$dir/watch.out")"

  printf 'working: the release build passed\n' >> "$state/holding.status"
  prime_status_seen "$state" "$state/holding.status"
  repeat_round "$dir" "$window" wake "a hung busy pane whose declared wait ended" 'waiting 3s' \
    "${waiting[@]}" FM_STALE_ESCALATE_SECS=1
  grep -F "possible wedge" "$dir/watch.out" >/dev/null || fail "the wedge bound did not return once the wait ended"
  pass "a busy worker under a wait it declared is reported once at the stuck limit as that wait, again after a steer, and as a wedge once firstmate holds it or the wait ends"
}

test_unabsorbed_declared_wait_reported_once_per_state() {
  local dir state key window="test:fm-gatewait"
  local gate='FM_FAKE_CREW_STATE=state: parked · source: run-step · parked at review'
  dir=$(make_case declared-wait-gate); state="$dir/state"
  key=$(printf '%s' "$window" | tr ':/.' '___')
  printf 'window=%s\nkind=ship\nharness=grok\n' "$window" > "$state/gatewait.meta"
  printf 'paused: waiting for the review answer\n' > "$state/gatewait.status"
  prime_status_seen "$state" "$state/gatewait.status"
  repeat_round "$dir" "$window" wake "a gate under a declared wait" 'gate 12:00' "$gate" FM_FAKE_TMUX_CURRENT_COMMAND=grok
  age_file 600 "$state/.paused-rechecked-$key"
  repeat_round "$dir" "$window" redrawn "the same gate on a redrawn screen" 'gate 12:20' "$gate" FM_FAKE_TMUX_CURRENT_COMMAND=grok
  grep -F "absorbed non-terminal stale (declared wait, unchanged" "$state/.watch-triage.log" >/dev/null \
    || fail "the redrawn gate never settled into a stale poll: $(cat "$state/.watch-triage.log" 2>/dev/null)"
  age_file 600 "$state/.paused-rechecked-$key"
  repeat_round "$dir" "$window" wake "a run that failed under the same declared wait" 'gate 12:40' \
    'FM_FAKE_CREW_STATE=state: failed · source: run-step · run failed' FM_FAKE_TMUX_CURRENT_COMMAND=grok
  pass "a declared wait whose current state needs firstmate wakes once per state, not once per redrawn screen"
}

test_exited_agent_reported_once() {
  local dir state key window case_name status screen first="test:fm-exited"
  local parked='FM_FAKE_CREW_STATE=state: parked · source: run-step · parked at review'
  for case_name in working failed busy; do
    dir=$(make_case "exited-$case_name"); state="$dir/state"; window=$first
    key=$(printf '%s' "$window" | tr ':/.' '___')
    local -a gone=(FM_STALE_ESCALATE_SECS=240 FM_BUSY_TURN_MAX_SECS=1 FM_FAKE_TMUX_CURRENT_COMMAND=zsh
      'FM_FAKE_CREW_STATE=state: exited · source: pane · no agent in its Herdr pane')
    status='working: building'
    screen='shell 120 columns'
    [ "$case_name" != failed ] || { status='failed: the build cannot run here'; screen='shell 110 columns'; }
    printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=s1\n' "$window" > "$state/exited.meta"
    printf '%s\n' "$status" > "$state/exited.status"
    prime_status_seen "$state" "$state/exited.status"
    if [ "$case_name" = busy ]; then
      # Killed mid-turn, so its busy record outlives it and only the turn bound sees it.
      touch -t 200001010000 "$state/exited.meta"
      record_pi_busy "$state" exited
      echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    fi
    repeat_round "$dir" "$window" wake "the first sight of an exited worker ($case_name)" 'shell 80 columns' "${gone[@]}"
    grep -F "possible wedge" "$dir/watch.out" >/dev/null && fail "an exited worker ($case_name) was reported as a wedge"
    [ "$case_name" = failed ] || echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    repeat_round "$dir" "$window" quiet "the same exited worker ($case_name) past the wedge threshold" 'shell 80 columns' "${gone[@]}"
    [ "$case_name" = failed ] || echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    repeat_round "$dir" "$window" quiet "the same exited worker ($case_name) on a redrawn screen" 'shell 120 columns' "${gone[@]}"
    [ "$case_name" = failed ] || echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    repeat_round "$dir" "$window" wake "an exited worker ($case_name) whose run parked at a gate" "$screen" "${gone[@]}" "$parked"
    [ "$case_name" = failed ] || echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    repeat_round "$dir" "$window" quiet "the same parked exit ($case_name) on a redrawn screen" 'shell 90 columns' "${gone[@]}" "$parked"
    # A relaunched worker that exits too is a new event.
    printf 'window=%s\nkind=ship\nharness=pi\nspawn_gen=s2\n' "$window" > "$state/exited.meta"
    touch -t 200001010000 "$state/exited.meta"
    [ "$case_name" = failed ] || echo $(( $(date +%s) - 500 )) > "$state/.stale-since-$key"
    repeat_round "$dir" "$window" wake "a relaunched worker's own exit ($case_name)" 'shell 100 columns' "${gone[@]}" "$parked"
  done
  pass "a worker whose agent exited is reported once per current state, across redrawn screens and the wedge threshold, until it is relaunched"
}

test_signal_reason_is_actionable_classifier
test_stale_is_terminal_classifier
test_scan_captain_relevant_statuses_classifier
test_classifier_primitives
test_record_lookups_start_no_programs
test_crew_is_provably_working_classifier
test_status_is_paused_classifier
test_crew_absorb_class_classifier
test_signal_crew_provably_working_classifier
test_secondmate_status_signal_never_absorbed_classifier
test_provably_working_signal_absorbed
test_turn_ended_provably_working_absorbed
test_turn_ended_not_working_surfaced
test_working_note_not_working_surfaced
test_secondmate_status_note_surfaced_despite_busy_agent
test_self_announced_close_does_not_rewake_but_next_note_does
test_status_note_does_not_rewake_but_worker_line_does
test_actionable_signal_surfaced
test_terminal_stale_surfaced
test_stale_terminal_status_overridden_by_active_run
test_nonterminal_stale_provably_working_absorbed_then_escalated
test_wedge_escalation_marks_demand_deep_inspection_after_threshold
test_wedge_escalation_resets_when_pane_becomes_active
test_busy_pane_below_turn_age_bound_is_absorbed
test_busy_pane_stable_hash_escalates_past_turn_age_bound
test_busy_pane_changing_hash_escalates_past_turn_age_bound
test_busy_pane_turn_end_touch_resets_age
test_busy_pane_repeated_escalation_reaches_demand_deep_inspection
test_busy_pane_default_turn_age_bound_is_3600s
test_nonterminal_stale_not_working_surfaced
test_nonterminal_stale_paused_absorbed_then_resurfaced
test_declared_pause_default_resurface_is_four_hours
test_declared_pause_is_bounded_whether_agent_exited_or_live
test_live_parked_pr_never_floods_stale_wakes
test_run_attributed_done_under_declared_wait
test_status_note_keeps_declared_wait_absorbed
test_declared_wait_absorb_still_surfaces_real_failures
test_secondmate_paused_resurfaces_in_normal_mode
test_secondmate_nonpaused_stale_remains_suppressed
test_secondmate_unpause_clears_pause_tracking
test_nonterminal_stale_pause_transitions_reclassify_unchanged_hash
test_nonterminal_paused_rechecks_authoritative_state
test_paused_authoritative_working_preserves_wedge_timer
test_nonterminal_stale_repairs_missing_or_corrupt_timer
test_triage_log_size_cap_accepts_spaced_wc_counts
test_procevent_captured_result_surfaces_proactively
test_procevent_unacknowledged_result_redrains_until_handled
test_procevent_marker_keys_are_injective
test_procevent_surface_serializes_with_drain
test_procevent_surface_crash_boundaries
test_procevent_marker_failure_exits_and_replays
test_logbook_only_home_demands_a_watcher
test_logbook_board_wake_reaches_an_empty_fleet
test_heartbeat_no_change_absorbed
test_heartbeat_backstop_surfaces_unsurfaced_status
test_beacon_stays_fresh_while_absorbing
test_afk_present_reverts_watcher_to_one_shot
test_afk_paused_changed_pane_hands_off_plain_stale
test_resting_stale_repeat_absorbed
test_resting_stale_with_new_facts_surfaced
test_done_then_mid_turn_stop_wakes_until_turn_ends
test_firstmate_note_after_turn_end_keeps_rest
test_resting_crew_under_working_line_wakes_on_every_new_screen
test_away_mode_moved_idle_screen_restarts_busy_turn_timer
test_away_mode_idle_screen_keeps_busy_turn_timer
test_paused_worker_signals_wake
test_reengaged_resting_task_wakes_after_busy
test_captain_verbs_wake_despite_resting_crew
test_unread_captain_line_never_shadowed
test_paused_recheck_repeat_absorbed_until_facts_move
test_paused_recheck_afk_unchanged
test_steer_reengages_paused_recheck
test_paused_recheck_hung_pr_read_surfaces_promptly
test_wedge_check_absorbed_on_proven_progress
test_wedge_check_without_worktree_proof_escalates
test_wedge_check_ignores_firstmate_status_lines
test_busy_wedge_check_progress_absorbed_except_in_away_mode
test_busy_declared_wait_reported_once_never_as_wedge
test_unabsorbed_declared_wait_reported_once_per_state
test_exited_agent_reported_once
