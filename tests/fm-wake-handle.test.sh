#!/usr/bin/env bash
# tests/fm-wake-handle.test.sh - bin/fm-wake-handle.sh, the supervising session's
# one command per wake. It must pass the drain's presentation through, add the
# current context each drained record's task needs, and run the acknowledgement
# itself only when nothing in the presentation needs a decision: every record a
# proven repeat, or no record and nothing to present. Anything captain-relevant,
# unproven, unread, or open keeps the drain's WAKE_ACK_REQUIRED for the turn, and
# away mode never settles anything.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

HANDLE="$ROOT/bin/fm-wake-handle.sh"
DRAIN="$ROOT/bin/fm-wake-drain.sh"
RECON="$ROOT/bin/fm-inactive-reconcile.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-handle-tests)

# handle <dir> <out> <err>: one fm-wake-handle.sh run against the case's home,
# reading the case's canned current-state verdict.
handle() {
  local dir=$1
  PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" \
    FM_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" "$HANDLE" > "$2" 2> "$3"
}

# outcome_case <name> <status-line>: a case home with one inactive finished
# task, child, whose terminal outcome the reconciler has just queued for
# presentation, exactly as the watcher's periodic scan does. Echoes the dir.
outcome_case() {
  local dir state stamp f
  dir=$(make_case "$1"); state="$dir/state"
  mkdir -p "$dir/root" "$dir/data" "$dir/config" "$dir/projects/child"
  cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'idle\n> \n' ;;
esac
SH
  chmod +x "$dir/fakebin/tmux"
  fm_write_meta "$state/child.meta" \
    'window=firstmate:fm-child' "worktree=$dir/projects/child" 'project=alpha' \
    'harness=codex' 'kind=ship' 'mode=no-mistakes' 'yolo=off' \
    "spawn_gen=s$$.$RANDOM" 'pr=https://example.test/owner/repo/pull/1'
  printf '%s\n' "$2" > "$state/child.status"
  : > "$state/child.turn-ended"
  stamp=$(( $(date +%s) - 120 ))
  for f in "$state/child.meta" "$state/child.status" "$state/child.turn-ended"; do
    touch -t "$(date -d "@$stamp" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$stamp" +%Y%m%d%H%M.%S)" "$f"
  done
  PATH="$dir/fakebin:$PATH" FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir" \
    FM_STATE_OVERRIDE="$state" FM_DATA_OVERRIDE="$dir/data" FM_CONFIG_OVERRIDE="$dir/config" \
    FM_INACTIVE_RECONCILE_SECS=60 FM_INACTIVE_CREW_STATE_BIN="$dir/fakebin/fm-crew-state.sh" \
    FM_FAKE_CREW_STATE='state: done · source: status-log · finished' \
    "$RECON" scan --startup >/dev/null || fail "the reconciler scan failed for $1"
  grep -q "$(printf '\tcheck\tinactive-outcome:')" "$state/.wake-queue" 2>/dev/null \
    || fail "the reconciler did not queue $1's outcome for presentation"
  printf '%s\n' "$dir"
}

# A task-specific wake that already carried child's current status, recorded as
# the watcher records it.
record_surfaced_signal() {  # <dir>
  ( . "$ROOT/bin/fm-classify-lib.sh"; surfaced_facts_record "$1/state" child signal )
}

test_empty_queue_prints_nothing() {
  local dir rc=0
  dir=$(make_case empty)
  handle "$dir" "$dir/out" "$dir/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "an empty queue failed: $(cat "$dir/err")"
  [ ! -s "$dir/out" ] || fail "an empty queue printed a presentation: $(cat "$dir/out")"
  grep -q 'WAKE_ACK_REQUIRED\|SETTLED' "$dir/out" "$dir/err" && fail "an empty queue asked for or ran an acknowledgement"
  pass "with nothing queued the command prints nothing and acknowledges nothing"
}

test_judgment_record_keeps_ack_and_shows_context() {
  local dir state key
  dir=$(make_case judgment); state="$dir/state"
  printf 'window=test:fm-alpha\nkind=ship\nmode=no-mistakes\npr=https://example.test/owner/repo/pull/5\n' > "$state/alpha.meta"
  printf 'working: wiring the parser\nworking: tests green\nneeds-decision: keep the legacy flag or drop it\n' > "$state/alpha.status"
  printf 'window=test:fm-gamma\nkind=ship\nmode=direct-PR\n' > "$state/gamma.meta"
  printf 'paused: waiting on the captain review\n' > "$state/gamma.status"
  key=test_fm-gamma
  printf '2\n' > "$state/.wedge-escalations-$key"
  printf 'at=1\nstatus=x\nturn=none\ncrew=y\npr=\npr_activity=OPEN 2026-12-01T00:00:00Z abc REVIEW_REQUIRED 0 0\n' > "$state/.paused-presented-$key"
  append_wake "$state" signal alpha.status "signal: $state/alpha.status" || fail "could not queue the decision signal"
  append_wake "$state" stale test:fm-gamma "stale: test:fm-gamma (paused 900s, awaiting external)" || fail "could not queue the recheck"

  printf 'Should I keep the legacy flag?\n\n  1. keep it\n  2. drop it\n' > "$dir/pane.txt"
  FM_FAKE_TMUX_WINDOW=test:fm-alpha FM_FAKE_TMUX_CAPTURE="$dir/pane.txt" \
  FM_FAKE_CREW_STATE_alpha='state: parked · source: status-log · needs a decision' \
  FM_FAKE_CREW_STATE_gamma='state: paused · source: status-log · waiting on the captain review' \
    handle "$dir" "$dir/out" "$dir/err" || fail "the command failed: $(cat "$dir/err")"
  grep -q "$(printf '\tsignal\talpha.status\t')" "$dir/out" || fail "the drained decision record was not passed through"
  grep -q "$(printf '\tstale\ttest:fm-gamma\t')" "$dir/out" || fail "the drained recheck record was not passed through"
  grep -Fq 'CONTEXT alpha: ship · no-mistakes · window test:fm-alpha' "$dir/out" || fail "no context block for the decision's task: $(cat "$dir/out")"
  grep -Fq '  now: state: parked · source: status-log · needs a decision' "$dir/out" || fail "the context lacks the current state"
  grep -Fq '  status: needs-decision: keep the legacy flag or drop it' "$dir/out" || fail "the context lacks the latest status line"
  grep -Fq '  status: working: wiring the parser' "$dir/out" || fail "the context lacks the earlier status lines"
  grep -Fq '  pr: https://example.test/owner/repo/pull/5' "$dir/out" || fail "the context lacks the recorded PR"
  grep -Fq 'CONTEXT gamma: ship · direct-PR · window test:fm-gamma' "$dir/out" || fail "no context block for the stale window's task"
  grep -Fq '  pr activity at this recheck: OPEN 2026-12-01T00:00:00Z abc REVIEW_REQUIRED 0 0' "$dir/out" \
    || fail "the context lacks the PR activity the recheck carried"
  grep -Fq '  wedge: 2 consecutive escalation(s) with no proven progress' "$dir/out" || fail "the context lacks the wedge count"
  grep -Fq '  | Should I keep the legacy flag?' "$dir/out" || fail "the context lacks the worker's pane tail: $(cat "$dir/out")"
  grep -Fq '  |   2. drop it' "$dir/out" || fail "the pane tail lost its last line"
  grep -q SETTLED "$dir/out" && fail "a decision was settled without the turn"
  grep -q '^WAKE_ACK_REQUIRED: .*--ack-through [0-9]* --recovery-generation ' "$dir/err" \
    || fail "the decision did not keep the drain's acknowledgement for the turn: $(cat "$dir/err")"
  grep -q "$(printf '\tsignal\talpha.status\t')" "$state/.wake-queue" || fail "the unhandled decision left the durable queue"
  ack_drain_err "$state" "$dir/err" >/dev/null || fail "the kept acknowledgement did not work"
  pass "a record that needs judgment keeps the turn's acknowledgement and arrives with its task's current context"
}

# The watcher keys its per-window records on the task's backend target
# (bin/fm-backend.sh fm_backend_target_of_meta), which for an Orca task is its
# terminal, not its window: the context must read the presented recheck and the
# escalation count under that key, while its header still names the window.
test_orca_task_context_reads_its_backend_target_records() {
  local dir state key
  dir=$(make_case orca-context); state="$dir/state"
  printf 'window=fm-sigma\nterminal=term-sigma\nbackend=orca\nkind=ship\nmode=direct-PR\n' > "$state/sigma.meta"
  printf 'paused: waiting on the captain review\n' > "$state/sigma.status"
  key=term-sigma
  printf '2\n' > "$state/.wedge-escalations-$key"
  printf 'at=1\nstatus=x\nturn=none\ncrew=y\npr=\npr_activity=OPEN 2026-12-01T00:00:00Z abc REVIEW_REQUIRED 0 0\n' > "$state/.paused-presented-$key"
  append_wake "$state" check sigma.check.sh "check: sigma probe reported" || fail "could not queue the check record"
  FM_FAKE_CREW_STATE_sigma='state: paused · source: status-log · waiting on the captain review' \
    handle "$dir" "$dir/out" "$dir/err" || fail "the command failed: $(cat "$dir/err")"
  grep -Fq 'CONTEXT sigma: ship · direct-PR · window fm-sigma' "$dir/out" || fail "no context block naming the window: $(cat "$dir/out")"
  grep -Fq '  pr activity at this recheck: OPEN 2026-12-01T00:00:00Z abc REVIEW_REQUIRED 0 0' "$dir/out" \
    || fail "the Orca task's context lacks the PR activity its recheck carried: $(cat "$dir/out")"
  grep -Fq '  wedge: 2 consecutive escalation(s) with no proven progress' "$dir/out" \
    || fail "the Orca task's context lacks its wedge count: $(cat "$dir/out")"
  ack_drain_err "$state" "$dir/err" >/dev/null || fail "the kept acknowledgement did not work"
  pass "an Orca task's context reads its records under its backend target and still names its window"
}

test_repeated_outcome_record_is_settled() {
  local dir state
  dir=$(outcome_case repeated-outcome 'done: PR https://example.test/owner/repo/pull/1 checks green'); state="$dir/state"
  record_surfaced_signal "$dir"
  FM_FAKE_CREW_STATE='state: done · source: status-log · finished' \
    handle "$dir" "$dir/out" "$dir/err" || fail "the command failed: $(cat "$dir/err")"
  grep -Fq 'SETTLED: nothing here needs a decision' "$dir/out" || fail "a proven repeat was not settled: $(cat "$dir/out" "$dir/err")"
  grep -Fq 'inactive done outcome of child repeats the terminal line an earlier signal wake already carried' "$dir/out" \
    || fail "the settled line does not say why the record was routine"
  grep -q WAKE_ACK_REQUIRED "$dir/err" && fail "a settled presentation still asked the turn to acknowledge"
  grep -q "$(printf '\tcheck\t')" "$state/.wake-queue" 2>/dev/null && fail "the settled record stayed queued"
  find "$state/terminal-outcomes" -name '*.presented' | grep -q . || fail "the settled outcome received no presented receipt"
  grep -Fq 'settled check inactive-outcome:' "$state/.watch-triage.log" || fail "the settlement left no triage record"
  pass "an inactive-outcome record that only repeats an already surfaced result is acknowledged by the command itself"
}

test_unproven_outcome_record_needs_the_turn() {
  local dir state variant
  for variant in unsurfaced mid-turn unread-note afk; do
    dir=$(outcome_case "outcome-$variant" 'done: PR https://example.test/owner/repo/pull/1 checks green'); state="$dir/state"
    case "$variant" in
      mid-turn)
        touch -t "$(date -d "@$(( $(date +%s) - 300 ))" +%Y%m%d%H%M.%S 2>/dev/null \
          || date -r "$(( $(date +%s) - 300 ))" +%Y%m%d%H%M.%S)" "$state/child.turn-ended"
        record_surfaced_signal "$dir"
        ;;
      unread-note)
        record_surfaced_signal "$dir"
        printf 'note: the captain asked for a changelog line\n' > "$state/other.status"
        ;;
      afk)
        record_surfaced_signal "$dir"
        date '+%s' > "$state/.afk"
        ;;
    esac
    FM_FAKE_CREW_STATE='state: done · source: status-log · finished' \
      handle "$dir" "$dir/out" "$dir/err" || fail "$variant: the command failed: $(cat "$dir/err")"
    if [ "$variant" = unread-note ]; then
      grep -q '^UNREAD STATUS' "$dir/out" || fail "the fixture did not present an unread status line: $(cat "$dir/out")"
    fi
    grep -q SETTLED "$dir/out" && fail "$variant: the outcome was settled without the turn"
    grep -q '^WAKE_ACK_REQUIRED: ' "$dir/err" || fail "$variant: the acknowledgement was not kept for the turn"
    grep -q "$(printf '\tcheck\tinactive-outcome:')" "$state/.wake-queue" || fail "$variant: the unhandled outcome left the queue"
    grep -Fq 'CONTEXT child: ship · no-mistakes · window firstmate:fm-child' "$dir/out" \
      || fail "$variant: the outcome's task context is missing: $(cat "$dir/out")"
  done
  pass "an outcome not yet surfaced, surfaced only mid-turn, beside an unread status line, or in away mode keeps the turn's acknowledgement"
}

test_recovery_with_nothing_to_present_is_settled() {
  local dir state
  dir=$(make_case recovery-only); state="$dir/state"
  printf 'pending:handling:fixture\n' > "$state/.watcher-down"
  handle "$dir" "$dir/out" "$dir/err" || fail "the command failed: $(cat "$dir/err")"
  grep -Fq 'monitoring recovery - no record, unread status line, or open decision to present' "$dir/out" \
    || fail "a recovery with nothing to present was not settled: $(cat "$dir/out" "$dir/err")"
  grep -q WAKE_ACK_REQUIRED "$dir/err" && fail "the settled recovery still asked the turn to acknowledge"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$dir/again.out" 2> "$dir/again.err" || fail "the follow-up drain failed"
  grep -q WAKE_ACK_REQUIRED "$dir/again.err" && fail "the recovery episode was not retired"

  dir=$(make_case recovery-with-decision); state="$dir/state"
  printf 'pending:handling:fixture\n' > "$state/.watcher-down"
  printf 'window=test:fm-delta\nkind=ship\n' > "$state/delta.meta"
  printf 'needs-decision [key=schema]: keep the v1 schema or migrate\n' > "$state/delta.status"
  handle "$dir" "$dir/out" "$dir/err" || fail "the command failed: $(cat "$dir/err")"
  grep -q '^OPEN DECISIONS' "$dir/out" || fail "the fixture did not present an open decision: $(cat "$dir/out")"
  grep -q SETTLED "$dir/out" && fail "a recovery with an open decision was settled without the turn"
  grep -q '^WAKE_ACK_REQUIRED: .*--ack-through 0 ' "$dir/err" || fail "the recovery acknowledgement was not kept for the turn"
  pass "a monitoring recovery with nothing to present is acknowledged by the command, and one with an open decision is not"
}

test_empty_queue_prints_nothing
test_judgment_record_keeps_ack_and_shows_context
test_orca_task_context_reads_its_backend_target_records
test_repeated_outcome_record_is_settled
test_unproven_outcome_record_needs_the_turn
test_recovery_with_nothing_to_present_is_settled

echo "all fm-wake-handle tests passed"
