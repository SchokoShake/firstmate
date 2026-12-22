#!/usr/bin/env bash
# fm-control.sh relaunch: the transactional replace-the-agent verb.
#
# Relaunch is the only control verb that changes durable records, so these
# tests pin the transaction itself, hermetically (stubbed session provider, no
# real agent):
#   1. A same-harness relaunch keeps every identity axis and reuses the SAME
#      endpoint and worktree - it replaces an agent, it never forks a task.
#   2. A harness switch is one ordinary relaunch: the record follows, the
#      previous harness's per-task wiring is cleared, and profile axes chosen
#      for the old harness do not silently carry to the new one.
#   3. The progress note is required where the replacement needs it, lands in
#      the instructions the replacement reads, and never rewrites a charter.
#   4. A refusal before the agent is stopped changes nothing.
#   5. A launch failure after the agent is stopped keeps the prior record,
#      reports the concrete state, and preserves the work.
#   6. fm-spawn --relaunch refuses on its own: a live agent, a contradicting
#      flag, an extra positional, a backend that cannot prove the previous
#      agent exited, or a treehouse slot whose durable lease does not prove the
#      record still owns it.
#   7. A task that records a PR keeps its merge poll armed through the relaunch,
#      with no moment the watcher could quarantine it, and a poll that cannot be
#      re-armed refuses the relaunch before the agent is stopped.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-trace-context-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
X_LINK="$ROOT/bin/fm-x-link.sh"
PR_CHECK="$ROOT/bin/fm-pr-check.sh"
MIGRATE="$ROOT/bin/fm-pr-check-migrate.sh"
FORGE_HEAD=0123456789abcdef0123456789abcdef01234567
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control-relaunch)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
TASK_TMPS=()

relaunch_cleanup() {
  local d
  for d in "${TASK_TMPS[@]:-}"; do
    [ -n "$d" ] && rm -rf "$d"
  done
  rm -rf "$TMP_ROOT"
}
trap relaunch_cleanup EXIT

# The same lifecycle-modelling tmux stub as tests/fm-control.test.sh: the
# harness's exit command stops the agent, and a launch-brief literal starts the
# harness named in `becomes`.
make_tmux_stub() {  # <dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      printf '%s\n' "$payload" >> "$D/literal"
      case "$payload" in
        /exit|/quit)
          printf 'zsh' > "$D/command"
          [ -z "${FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP:-}" ] || exit 1
          ;;
        *'encode launch-brief'*)
          cat "$D/becomes" > "$D/command"
          [ -z "${FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START:-}" ] || exit 1
          ;;
      esac
    else
      printf '%s\n' "$payload" >> "$D/keys"
      case "$payload" in
        'export GOTMPDIR='*)
          if [ -n "${FM_FAKE_TRACE_PREPARE:-}" ]; then
            : > "$FM_FAKE_TRACE_PREPARE"
            while [ ! -e "$FM_FAKE_META_WRITER_READY" ]; do /bin/sleep 0.01; done
          fi
          ;;
        'export TRACEPARENT='*)
          [ -z "${FM_FAKE_TRACE_EXPORTED:-}" ] || : > "$FM_FAKE_TRACE_EXPORTED"
          ;;
      esac
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*) printf '1\n'; exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*)
          if [ -n "${FM_FAKE_CWD_RACE_READY:-}" ]; then
            : > "$FM_FAKE_CWD_RACE_READY"
            /bin/sleep 1
          fi
          cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane) printf '╭────╮\n│    │\n╰────╯\n'; exit 0 ;;
  list-windows) [ -f "$D/windows" ] && cat "$D/windows"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fb/sleep"
  # A recorded PR is re-read from the forge when its merge poll is armed; answer
  # locally so no case ever reaches a real forge.
  cat > "$fb/gh" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$FM_FAKE_DIR/gh.log"
case " \$* " in
  *" headRefOid "*) printf '%s\n' $FORGE_HEAD ;;
  *" baseRefName "*) printf 'main\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fb/gh"
}

# new_case <name> [id] -> echoes a case dir with a live claude ship task.
new_case() {
  local id=${2:-t1} dir="$TMP_ROOT/$1-$RANDOM"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  : > "$dir/fake/gh.log"
  printf 'claude' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  make_tmux_stub "$dir"
  printf '%s\n' "$dir"
}

# write_pool_record <case-dir> [extra-json-fields]: the treehouse pool's own
# record for slot 1 at <case-dir>/pool, which bin/fm-slot-lib.sh reads.
write_pool_record() {
  mkdir -p "$1/pool"
  : > "$1/pool/treehouse-state.lock"
  printf '{"worktrees":[{"name":"1","path":"%s"%s}]}\n' "$1/pool/1/wt" "${2:-}" \
    > "$1/pool/treehouse-state.json"
}

# write_ship_record <case-dir> <id> <harness> [key=value...]: a ship task's
# durable record naming pool slot 1, its brief, and the fake endpoint's window
# and cwd; the slot itself is created once per case by add_ship_task.
write_ship_record() {
  local dir=$1 id=$2 harness=$3 home="$1/home" wt="$1/pool/1/wt"
  shift 3
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n\nDo the thing.\n' "$id" > "$home/data/$id/brief.md"
  fm_write_meta "$home/state/$id.meta" \
    "window=fmses:fm-$id" "endpoint_task_id=$id" "worktree=$wt" "project=$dir/proj" \
    "harness=$harness" "kind=ship" "mode=no-mistakes" "yolo=off" \
    "tasktmp=/tmp/fm-$id" "model=default" "effort=default" "$@"
  printf '%s\n' "fm-$id" >> "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
  TASK_TMPS+=("/tmp/fm-$id")
}

# ship_claim <id>: the lease holder label a task's record carries as its claim.
ship_claim() {
  printf 'fm-task:%s:l1789026480.7.7\n' "$1"
}

# add_ship_task <case-dir> <id> [harness]: a live ship task that owns its slot:
# its worktree is pool slot 1, its record carries its lease claim, and the pool
# leases the slot to that claim, so the relaunch verdict reads own.
add_ship_task() {
  local dir=$1 id=$2 harness=${3:-claude} label
  label=$(ship_claim "$id")
  [ -d "$dir/pool/1/wt" ] || fm_git_worktree "$dir/proj" "$dir/pool/1/wt" "task-$id"
  write_ship_record "$dir" "$id" "$harness" "lease_holder=$label"
  write_pool_record "$dir" ",\"leased\":true,\"lease_holder\":\"$label\""
}

# state_fingerprint <case-dir>: every file under the home's state/ with its
# checksum, so a refusal can be shown to have changed nothing there.
state_fingerprint() {
  (cd "$1/home/state" && find . -type f | LC_ALL=C sort | xargs -r cksum)
}

run_control() {  # <case-dir> <args...>
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_REAL_GIT="${FM_REAL_GIT:-}" FM_FAKE_GIT_FAILURE="${FM_FAKE_GIT_FAILURE:-}" \
    FM_REAL_MV="${FM_REAL_MV:-}" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL="${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" \
    FM_FAKE_META_PUBLISH_MV_FAIL="${FM_FAKE_META_PUBLISH_MV_FAIL:-}" \
    FM_FAKE_TRACE_PREPARE="${FM_FAKE_TRACE_PREPARE:-}" \
    FM_FAKE_META_WRITER_READY="${FM_FAKE_META_WRITER_READY:-}" \
    FM_FAKE_TRACE_EXPORTED="${FM_FAKE_TRACE_EXPORTED:-}" \
    FM_FAKE_RECORD_PROBE_TARGET="${FM_FAKE_RECORD_PROBE_TARGET:-}" \
    FM_FAKE_RECORD_PROBE_LOG="${FM_FAKE_RECORD_PROBE_LOG:-}" \
    FM_FAKE_RECORD_PROBE="${FM_FAKE_RECORD_PROBE:-}" \
    "$CONTROL" "$@" 2>&1
}

# arm_pr_poll <case-dir> <id> <url>: record the task's PR and arm its merge poll
# through the owner firstmate uses when a PR becomes ready.
arm_pr_poll() {
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    "$PR_CHECK" "$@" 2>&1
}

# migrate_checks_safe <case-dir>: the non-executing migration every watcher
# start runs before it will execute any state check.
migrate_checks_safe() {
  local dir=$1
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    "$MIGRATE" --checks-safe 2>&1
}

quarantined_task_artifacts() {  # <case-dir> <id>
  find "$1/home/state/.pr-check-quarantine" -name "$2.*" -print 2>/dev/null
}

run_spawn() {  # <case-dir> <args...>
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SPAWN_NO_GUARD=1 GROK_HOME="$dir/grokhome" \
    "$SPAWN" "$@" 2>&1
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

journal_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.control-relaunch" | tail -1 | cut -d= -f2-
}

make_git_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/git" <<'SH'
#!/usr/bin/env bash
case "${FM_FAKE_GIT_FAILURE:-}:$*" in
  head:*' rev-parse --verify HEAD'|head:*' symbolic-ref -q HEAD') exit 128 ;;
  status:*' status --porcelain') exit 128 ;;
esac
exec "$FM_REAL_GIT" "$@"
SH
  chmod +x "$1/fakebin/git"
}

make_mv_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_FAKE_COMPLETE_JOURNAL_MV_FAIL:-}" ]; then
  for path in "$@"; do
    if [ -f "$path" ] && grep -Fqx 'phase=complete' "$path"; then
      exit 1
    fi
  done
fi
if [ -n "${FM_FAKE_META_PUBLISH_MV_FAIL:-}" ]; then
  for path in "$@"; do
    [ "$path" != "$FM_FAKE_META_PUBLISH_MV_FAIL" ] || exit 1
  done
fi
source_path=
target_path=
for path in "$@"; do
  source_path=$target_path
  target_path=$path
done
if [ -n "${FM_FAKE_META_WRITER_TARGET:-}" ] \
   && [ "$target_path" = "$FM_FAKE_META_WRITER_TARGET" ] \
   && grep -q '^x_request=' "$source_path" 2>/dev/null; then
  : > "$FM_FAKE_META_WRITER_READY"
  while [ ! -e "$FM_FAKE_META_WRITER_RELEASE" ]; do /bin/sleep 0.01; done
fi
# A watcher that starts the instant a record is replaced runs the migration
# against exactly the bytes that replacement published.
if [ -n "${FM_FAKE_RECORD_PROBE_TARGET:-}" ] && [ -z "${FM_FAKE_RECORD_PROBE_ACTIVE:-}" ] \
   && [ "$target_path" = "$FM_FAKE_RECORD_PROBE_TARGET" ]; then
  "$FM_REAL_MV" "$@" || exit $?
  printf 'probe\n' >> "$FM_FAKE_RECORD_PROBE_LOG"
  FM_FAKE_RECORD_PROBE_ACTIVE=1 "$FM_FAKE_RECORD_PROBE" --checks-safe \
    >> "$FM_FAKE_RECORD_PROBE_LOG" 2>&1 \
    || printf 'probe-failed\n' >> "$FM_FAKE_RECORD_PROBE_LOG"
  exit 0
fi
exec "$FM_REAL_MV" "$@"
SH
  chmod +x "$1/fakebin/mv"
}

make_rm_failure_stub() {  # <case-dir>
  cat > "$1/fakebin/rm" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do
  if [ -n "${FM_FAKE_RM_FAIL_PATH:-}" ] && [ "$arg" = "$FM_FAKE_RM_FAIL_PATH" ]; then
    exit 1
  fi
done
exec "$FM_REAL_RM" "$@"
SH
  chmod +x "$1/fakebin/rm"
}

# --- 1. same-harness relaunch -----------------------------------------------

# A relaunch replaces the agent of a task that was already briefed, so the spawn's
# intake notice for a direct-PR brief without the Lookout review step stays quiet:
# a promoted scout's file is its scout brief, which cannot be re-scaffolded.
test_relaunch_does_not_repeat_the_lookout_review_notice() {
  local dir out rc
  dir=$(new_case lookout-notice rl40)
  add_ship_task "$dir" rl40 claude
  if FM_HOME="$dir/home" "$ROOT/bin/fm-brief.sh" rl40 proj --mode direct-PR >/dev/null 2>&1; then
    fail "a fresh scaffold replaced a running task's instructions"
  fi
  sed -i.bak 's/^mode=no-mistakes$/mode=direct-PR/' "$dir/home/state/rl40.meta" && rm -f "$dir/home/state/rl40.meta.bak"
  printf '%s\n' '- proj [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)' > "$dir/home/data/projects.md"
  out=$(run_control "$dir" rl40 relaunch --note "promoted scout, still mid-fix"); rc=$?
  expect_code 0 "$rc" "a direct-PR relaunch on a +lookout-review project should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl40 mode)" = direct-PR ] || fail "the fixture did not record a direct-PR task"
  assert_not_contains "$out" "registered +lookout-review" \
    "a relaunch repeated the intake notice and its advice to re-scaffold the brief"
  pass "fm-control relaunch: a relaunch does not repeat the Lookout review intake notice"
}

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint() {
  local dir out rc gen_before gen_after
  dir=$(new_case same rl1)
  add_ship_task "$dir" rl1 claude
  gen_before=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" rl1)
  printf 'busy_gen=%s\n' "$gen_before" >> "$dir/home/state/rl1.meta"
  out=$(run_control "$dir" rl1 relaunch --note "stopped mid-refactor"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl1 harness=claude from=claude" "the outcome should name the transition"
  [ "$(meta_field "$dir" rl1 window)" = "fmses:fm-rl1" ] \
    || fail "the endpoint must be reused, not recreated"
  [ "$(meta_field "$dir" rl1 worktree)" = "$dir/pool/1/wt" ] \
    || fail "the worktree must be reused, not reallocated"
  [ "$(meta_field "$dir" rl1 kind)" = ship ] || fail "kind must survive the relaunch"
  [ "$(meta_field "$dir" rl1 project)" = "$dir/proj" ] || fail "project must survive the relaunch"
  gen_after=$(meta_field "$dir" rl1 busy_gen)
  [ -n "$gen_after" ] && [ "$gen_after" != "$gen_before" ] \
    || fail "a relaunch must arm a fresh busy generation, got '$gen_after'"
  [ "$(journal_field "$dir" rl1 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  assert_grep "/exit" "$dir/fake/literal" "the previous agent should have been exited"
  assert_grep "encode launch-brief" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-control relaunch: a same-harness relaunch replaces the agent in the same endpoint and worktree"
}

test_relaunch_preserves_durable_task_metadata() {
  local dir out rc
  dir=$(new_case durable-meta rl19)
  add_ship_task "$dir" rl19 claude
  {
    printf '%s\n' 'pr=https://github.com/example/repo/pull/19'
    printf '%s\n' 'pr_head=feature/relaunch'
    printf '%s\n' 'x_request=request-19'
    printf '%s\n' 'decisions_reviewed=1'
  } >> "$dir/home/state/rl19.meta"

  out=$(run_control "$dir" rl19 relaunch --note "continuing review work"); rc=$?
  expect_code 0 "$rc" "relaunch should preserve durable metadata"$'\n'"$out"
  [ "$(meta_field "$dir" rl19 pr)" = "https://github.com/example/repo/pull/19" ] \
    || fail "the task PR must survive relaunch"
  # Re-arming the merge poll re-reads the PR's head from the forge.
  [ "$(meta_field "$dir" rl19 pr_head)" = "$FORGE_HEAD" ] \
    || fail "the task PR head must be re-read from the forge on relaunch, got '$(meta_field "$dir" rl19 pr_head)'"
  [ "$(meta_field "$dir" rl19 x_request)" = "request-19" ] \
    || fail "the task X request must survive relaunch"
  [ "$(meta_field "$dir" rl19 decisions_reviewed)" = 1 ] \
    || fail "the task decision state must survive relaunch"
  pass "fm-control relaunch: durable task metadata survives replacement launch publication"
}

test_relaunch_serializes_concurrent_durable_metadata_publication() {
  local dir control_pid link_pid rc i=0 traceparent prepare ready exported release
  dir=$(new_case metadata-race rl28)
  add_ship_task "$dir" rl28 claude
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  prepare="$dir/trace-prepare"
  ready="$dir/meta-writer-ready"
  exported="$dir/trace-exported"
  release="$dir/meta-writer-release"
  FM_REAL_MV=$(command -v mv) \
    FM_FAKE_TRACE_PREPARE="$prepare" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_TRACE_EXPORTED="$exported" \
    run_control "$dir" rl28 relaunch --note "continue after publication" > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$prepare" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$prepare" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach trace delivery"
  }
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_META_WRITER_TARGET="$dir/home/state/rl28.meta" \
    FM_FAKE_META_WRITER_READY="$ready" \
    FM_FAKE_META_WRITER_RELEASE="$release" \
    "$X_LINK" rl28 request-28 --carry-count 1 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 > "$dir/link.out" 2>&1 &
  link_pid=$!
  i=0
  while { [ ! -e "$ready" ] || [ ! -e "$exported" ]; } && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$ready" ] && [ -e "$exported" ] || {
    : > "$release"
    kill "$link_pid" "$control_pid" 2>/dev/null || true
    wait "$link_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "trace publication did not overlap the concurrent metadata writer"
  }
  : > "$release"
  wait "$link_pid"; rc=$?
  expect_code 0 "$rc" "concurrent X metadata publication should serialize"$'\n'"$(cat "$dir/link.out")"
  wait "$control_pid"; rc=$?
  expect_code 0 "$rc" "relaunch should complete after serialized metadata publication"$'\n'"$(cat "$dir/control.out")"
  [ "$(meta_field "$dir" rl28 x_request)" = request-28 ] \
    || fail "relaunch erased metadata published concurrently through the X interface"
  [ "$(meta_field "$dir" rl28 x_followups)" = 1 ] \
    || fail "relaunch erased the concurrent follow-up count"
  traceparent=$(meta_field "$dir" rl28 traceparent)
  fm_trace_context_valid "$traceparent" \
    || fail "concurrent metadata publication erased the replacement's trace carrier"
  pass "fm-control relaunch: trace and concurrent task metadata publications serialize"
}

test_disabled_relaunch_clears_prior_trace_context() {
  local dir out rc
  dir=$(new_case trace-off rl33)
  add_ship_task "$dir" rl33 claude
  printf '%s\n' 'traceparent=00-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-bbbbbbbbbbbbbbbb-01' \
    >> "$dir/home/state/rl33.meta"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s off\n' "$$" > "$dir/home/state/.trace-context-effective"

  out=$(run_control "$dir" rl33 relaunch --note "crossing trace boundary"); rc=$?
  expect_code 0 "$rc" "disabled relaunch should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl33 traceparent)" ] \
    || fail "disabled relaunch must remove the prior trace carrier from metadata"
  grep -q '^unset TRACEPARENT; .*claude' "$dir/fake/literal" \
    || fail "disabled relaunch must clear the pane carrier before replacement launch"
  ! grep -q '^export TRACEPARENT=' "$dir/fake/literal" \
    || fail "disabled relaunch must not export a replacement trace carrier"
  pass "fm-control relaunch: disabling tracing clears metadata and pane context"
}

test_relaunch_appends_the_progress_note_to_the_instructions() {
  local dir out rc brief
  dir=$(new_case note rl2)
  add_ship_task "$dir" rl2 claude
  out=$(run_control "$dir" rl2 relaunch --note "reproduced the crash in parser.go"); rc=$?
  expect_code 0 "$rc" "relaunch should succeed"$'\n'"$out"
  brief="$dir/home/data/rl2/brief.md"
  assert_grep "Do the thing." "$brief" "the original instructions must survive"
  assert_grep "## Progress note" "$brief" "the note should be a dated section in the instructions"
  assert_grep "reproduced the crash in parser.go" "$brief" "the note text should reach the replacement"
  assert_grep "reproduced the crash in parser.go" "$dir/home/state/rl2.control-relaunch.note" \
    "the note should also be preserved beside the transaction record"
  pass "fm-control relaunch: the progress note lands in the instructions the replacement reads"
}

test_relaunch_requires_a_note_for_a_ship_task() {
  local dir out rc before
  dir=$(new_case nonote rl3)
  add_ship_task "$dir" rl3 claude
  before=$(cat "$dir/home/data/rl3/brief.md")
  out=$(run_control "$dir" rl3 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  assert_contains "$out" "requires --note" "the refusal should name the missing note"
  [ "$(cat "$dir/home/data/rl3/brief.md")" = "$before" ] \
    || fail "a refused relaunch must not touch the instructions"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a ship task refuses without the progress note its replacement needs"
}

# A relaunch re-engages the task, so the watcher must not read the replacement
# agent's first rest as an unchanged repeat: once the new agent is published the
# task's surfaced-facts record and its window's presented declared-pause recheck
# are gone, while a refused relaunch leaves both in place.
test_relaunch_drops_what_firstmate_was_last_shown() {
  local dir out rc facts presented
  dir=$(new_case reengage rl51)
  add_ship_task "$dir" rl51 claude
  facts="$dir/home/state/.surfaced-facts-rl51"
  presented="$dir/home/state/.paused-presented-fmses_fm-rl51"
  printf 'origin=stale\nstate=done\n' > "$facts"
  printf 'at=1\nstatus=fixture\n' > "$presented"
  out=$(run_control "$dir" rl51 relaunch); rc=$?
  expect_code 1 "$rc" "a ship relaunch without a note should refuse"
  [ -s "$facts" ] || fail "a refused relaunch dropped the task's surfaced facts"
  [ -s "$presented" ] || fail "a refused relaunch dropped the window's presented recheck"
  out=$(run_control "$dir" rl51 relaunch --note "continue after the pause"); rc=$?
  expect_code 0 "$rc" "the relaunch should succeed"$'\n'"$out"
  [ ! -e "$facts" ] || fail "a relaunch left the task's surfaced facts in place"
  [ ! -e "$presented" ] || fail "a relaunch left the window's presented recheck in place"
  pass "fm-control relaunch: a published relaunch drops what firstmate was last shown, and a refused one keeps it"
}

# The relaunched claude agent comes back under the same task name and with the
# agent view still switched off, because the relaunch goes through the same
# launch owner as the first spawn.
test_claude_relaunch_keeps_task_name_and_agent_view_off() {
  local dir out rc launch
  dir=$(new_case named rl40)
  add_ship_task "$dir" rl40 claude
  out=$(run_control "$dir" rl40 relaunch --note "continue"); rc=$?
  expect_code 0 "$rc" "a claude relaunch should succeed"$'\n'"$out"
  launch=$(grep 'encode launch-brief' "$dir/fake/literal")
  assert_contains "$launch" "CLAUDE_CODE_DISABLE_AGENT_VIEW=1 claude " \
    "the relaunched claude agent must keep the agent view switched off"
  assert_contains "$launch" " --name 'fm-rl40' " \
    "the relaunched claude agent must keep its task name"
  pass "fm-control relaunch: a relaunched claude agent keeps its task name and the agent view off"
}

# --- 2. harness switch -------------------------------------------------------

test_harness_switch_moves_the_record_and_clears_prior_wiring() {
  local dir out rc
  dir=$(new_case switch rl4)
  add_ship_task "$dir" rl4 claude
  # Wiring the previous claude incarnation left in the worktree.
  mkdir -p "$dir/pool/1/wt/.claude"
  printf '{"hooks":{}}\n' > "$dir/pool/1/wt/.claude/settings.local.json"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl4 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  assert_contains "$out" "harness=codex from=claude" "the outcome should name both harnesses"
  [ "$(meta_field "$dir" rl4 harness)" = codex ] || fail "the record should follow the switch"
  [ ! -e "$dir/pool/1/wt/.claude/settings.local.json" ] \
    || fail "the previous harness's per-task wiring must be cleared on a switch"
  assert_grep "codex" "$dir/fake/literal" "the replacement launch should be the new harness"
  [ "$(journal_field "$dir" rl4 from_harness)" = claude ] || fail "the journal should record the origin harness"
  [ "$(journal_field "$dir" rl4 to_harness)" = codex ] || fail "the journal should record the target harness"
  pass "fm-control relaunch: switching harness is one ordinary relaunch, and the old wiring goes with the old agent"
}

test_harness_switch_does_not_carry_the_old_profile_axes() {
  local dir out rc
  dir=$(new_case profile rl5)
  add_ship_task "$dir" rl5 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=xhigh/' \
    "$dir/home/state/rl5.meta" > "$dir/home/state/rl5.meta.tmp"
  mv "$dir/home/state/rl5.meta.tmp" "$dir/home/state/rl5.meta"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl5 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl5 model)" = default ] \
    || fail "a model chosen for the old harness must not carry to a different one"
  [ "$(meta_field "$dir" rl5 effort)" = default ] \
    || fail "an effort chosen for the old harness must not carry to a different one"
  pass "fm-control relaunch: a harness switch resets model and effort unless they are named too"
}

test_harness_switch_resolves_a_prefixed_recorded_harness() {
  local dir out rc auth
  dir=$(new_case prefixcontrol rl32)
  add_ship_task "$dir" rl32 grok-2
  printf 'grok-2' > "$dir/fake/command"
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl32.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl32.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/pool/1/wt/.fm-grok-turnend"

  out=$(run_control "$dir" rl32 relaunch --harness claude --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "relaunch should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(sed -n '1p' "$dir/fake/literal")" = /exit ] \
    || fail "relaunch should stop a grok-prefixed task with grok's exit command"
  [ "$(meta_field "$dir" rl32 harness)" = claude ] \
    || fail "relaunch should publish the explicitly selected replacement harness"
  [ "$(journal_field "$dir" rl32 from_harness)" = grok-2 ] \
    || fail "relaunch should retain the recorded harness basename in its provenance"
  assert_contains "$out" "harness=claude from=grok-2" \
    "relaunch should report the recorded-to-selected harness transition"
  [ ! -e "$auth" ] && [ ! -e "$dir/home/state/rl32.grok-turnend-token" ] \
    && [ ! -e "$dir/pool/1/wt/.fm-grok-turnend" ] \
    || fail "relaunch should retire wiring owned by the prefixed prior harness"
  pass "fm-control relaunch: a prefixed recorded harness can switch adapters transactionally"
}

test_prefixed_recorded_harness_requires_explicit_replacement() {
  local dir out rc meta brief
  dir=$(new_case prefixrefuse rl34)
  add_ship_task "$dir" rl34 grok-2
  printf 'grok-2' > "$dir/fake/command"
  meta="$dir/home/state/rl34.meta"
  brief="$dir/home/data/rl34/brief.md"
  cp "$meta" "$dir/meta.before"
  cp "$brief" "$dir/brief.before"

  out=$(run_control "$dir" rl34 relaunch --note "continue safely"); rc=$?
  expect_code 1 "$rc" "implicit relaunch from a prefixed command should refuse"
  assert_contains "$out" "original launch command cannot be reconstructed from its recorded basename" \
    "the refusal should name the missing launch identity"
  assert_contains "$out" "would substitute the canonical adapter 'grok'" \
    "the refusal should name the unsafe substitution"
  assert_contains "$out" "Pass an explicit --harness" \
    "the refusal should name the deliberate replacement path"
  cmp -s "$meta" "$dir/meta.before" \
    || fail "a refused prefixed relaunch must leave metadata byte-identical"
  cmp -s "$brief" "$dir/brief.before" \
    || fail "a refused prefixed relaunch must leave instructions byte-identical"
  [ "$(cat "$dir/fake/command")" = grok-2 ] \
    || fail "a refused prefixed relaunch must leave the original agent alive"
  [ -z "$(cat "$dir/fake/literal")" ] && [ -z "$(cat "$dir/fake/keys")" ] \
    || fail "a refused prefixed relaunch must deliver no lifecycle input"
  [ ! -e "$dir/home/state/rl34.control-relaunch" ] \
    || fail "a refused prefixed relaunch must not create a durable journal"
  pass "fm-control relaunch: a prefixed command requires an explicit replacement harness"
}

test_same_harness_relaunch_keeps_the_profile_axes() {
  local dir out rc
  dir=$(new_case keepprofile rl6)
  add_ship_task "$dir" rl6 claude
  sed 's/^model=default$/model=opus/; s/^effort=default$/effort=high/' \
    "$dir/home/state/rl6.meta" > "$dir/home/state/rl6.meta.tmp"
  mv "$dir/home/state/rl6.meta.tmp" "$dir/home/state/rl6.meta"
  out=$(run_control "$dir" rl6 relaunch --note "same runtime"); rc=$?
  expect_code 0 "$rc" "a same-harness relaunch should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl6 model)" = opus ] || fail "the model should carry across a same-harness relaunch"
  [ "$(meta_field "$dir" rl6 effort)" = high ] || fail "the effort should carry across a same-harness relaunch"
  pass "fm-control relaunch: a same-harness relaunch keeps the profile axes it was running with"
}

test_explicit_model_wins_over_the_recorded_one() {
  local dir out rc
  dir=$(new_case explicit rl7)
  add_ship_task "$dir" rl7 claude
  out=$(run_control "$dir" rl7 relaunch --model sonnet --effort low --note "dialling down"); rc=$?
  expect_code 0 "$rc" "relaunch with explicit axes should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl7 model)" = sonnet ] || fail "an explicit model should be recorded"
  [ "$(meta_field "$dir" rl7 effort)" = low ] || fail "an explicit effort should be recorded"
  pass "fm-control relaunch: explicit model and effort win over the recorded ones"
}

test_relaunch_onto_an_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case badharness rl8)
  add_ship_task "$dir" rl8 claude
  out=$(run_control "$dir" rl8 relaunch --harness someagent --note "x"); rc=$?
  expect_code 1 "$rc" "an unverified target harness should refuse"
  assert_contains "$out" "not a verified harness" "the refusal should name the unverified adapter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: refuses to relaunch onto an adapter with no verified mechanics"
}

test_prior_harness_turnend_registry_entry_is_cleared() {
  local dir auth
  dir=$(new_case grokauth rl9)
  add_ship_task "$dir" rl9 grok
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl9.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl9.turn-ended" > "$auth"
  printf 'grok' > "$dir/fake/command"
  printf 'grok' > "$dir/fake/becomes"
  run_control "$dir" rl9 relaunch --note "restart on the same runtime" >/dev/null
  [ ! -e "$auth" ] \
    || fail "the previous incarnation's turn-end registry entry must not outlive it"
  pass "fm-control relaunch: the retired incarnation's global turn-end token is revoked"
}

test_wiring_removal_failure_refuses_before_replacement_arm() {
  local dir hook out rc real_rm
  dir=$(new_case wiring-failure rl29)
  add_ship_task "$dir" rl29 claude
  hook="$dir/pool/1/wt/.claude/settings.local.json"
  mkdir -p "${hook%/*}"
  printf '{}\n' > "$hook"
  real_rm=$(command -v rm)
  make_rm_failure_stub "$dir"
  out=$(FM_REAL_RM="$real_rm" FM_FAKE_RM_FAIL_PATH="$hook" \
    run_control "$dir" rl29 relaunch --note "retry after wiring cleanup"); rc=$?
  expect_code 1 "$rc" "an undeletable prior hook must fail closed"$'\n'"$out"
  assert_contains "$out" "could not retire claude wiring" \
    "the failure should identify prior wiring cleanup"
  [ -e "$hook" ] || fail "the fixture should retain the undeletable prior hook"
  assert_no_grep "encode launch-brief" "$dir/fake/literal" \
    "replacement launch must not be armed after wiring cleanup fails"
  [ "$(journal_field "$dir" rl29 phase)" = failed:launching ] \
    || fail "the transaction should record the partial launch failure"
  [ "$(journal_field "$dir" rl29 rollback)" = prior-record-kept ] \
    || fail "unpublished rollback should retain the live durable record"
  pass "fm-control relaunch: wiring cleanup failure refuses replacement arming"
}

test_turnend_auth_paths_are_owned_by_the_control_adapter() {
  local dir state grok_path kimi_path token_path
  dir=$(fm_test_tmproot fm-control-auth)
  state="$dir/state"
  mkdir -p "$state"
  printf 'fm.111111111111\n' > "$state/x.grok-turnend-token"
  printf 'fm.222222222222\n' > "$state/x.kimi-turnend-token"
  token_path=$(fm_control_harness_turnend_token_path grok "$state" x)
  [ "$token_path" = "$state/x.grok-turnend-token" ] \
    || fail "the grok token path should be computed without reading it"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok fm.111111111111)
  [ "$grok_path" = "$dir/gh/hooks/fm-turn-end.d/fm.111111111111" ] \
    || fail "grok's registry path should resolve under GROK_HOME, got '$grok_path'"
  kimi_path=$(HOME="$dir/kh" fm_control_harness_turnend_auth_path kimi fm.222222222222)
  [ "$kimi_path" = "$dir/kh/.kimi-code/fm-turn-end.d/fm.222222222222" ] \
    || fail "kimi's registry path should resolve under the home store, got '$kimi_path'"
  grok_path=$(GROK_HOME="$dir/gh" fm_control_harness_turnend_auth_path grok 'not a token/../..')
  [ -z "$grok_path" ] || fail "a malformed token must resolve to no path, got '$grok_path'"
  pass "fm-control-lib: one owner resolves each harness's turn-end registry entry, and refuses a malformed token"
}

test_secondmate_relaunch_picks_up_the_configured_harness_pin() {
  local dir home out rc
  dir=$(new_case smpin sm3)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'codex some-model high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm3"
  printf '# secondmate brief\n' > "$home/data/sm3/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm3\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm3"
    echo "endpoint_task_id=sm3"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm3.meta"
  printf '%s\n' "fm-sm3" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm3 relaunch); rc=$?
  expect_code 0 "$rc" "a configured secondmate harness should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm3 to_harness)" = codex ] \
    || fail "a secondmate relaunch should pick up the configured harness pin, got '$(journal_field "$dir" sm3 to_harness)'"
  [ "$(journal_field "$dir" sm3 to_model)" = some-model ] \
    || fail "the configured model token should come with the pin"
  [ "$(journal_field "$dir" sm3 to_effort)" = high ] \
    || fail "the configured effort token should come with the pin"
  assert_not_contains "$out" "not a verified harness" "codex is a verified harness"
  pass "fm-control relaunch: a secondmate relaunch re-resolves its durable configured harness pin"
}

test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop() {
  local dir home out rc
  dir=$(new_case invalid-effort sm6)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm6"
  printf 'codex some-model impossible\n' > "$home/config/secondmate-harness"
  printf '# secondmate brief\n' > "$home/data/sm6/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm6\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm6"
    echo "endpoint_task_id=sm6"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm6.meta"
  printf '%s\n' "fm-sm6" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm6 relaunch); rc=$?
  expect_code 0 "$rc" "an invalid configured effort should be ignored before stop"$'\n'"$out"
  assert_contains "$out" "effort token 'impossible'" \
    "relaunch should surface the same warning as a normal secondmate spawn"
  [ "$(journal_field "$dir" sm6 to_effort)" = default ] \
    || fail "invalid configured effort should normalize to default"
  pass "fm-control relaunch: invalid configured effort is ignored before stop"
}

# muse is a verified adapter, but only for crewmates and scouts: it has no
# primary supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate.
# That refusal alone is not enough here, because the launch owner is reached
# only AFTER the running agent has been stopped - a secondmate would be left
# with no agent at all. The control plane asks the same capability question
# before it touches anything, so the refusal lands while the agent is still up.
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop() {
  local dir home out rc
  dir=$(new_case smkind sm7)
  home="$dir/home"
  mkdir -p "$home/config" "$home/data/sm7"
  printf '# secondmate brief\n' > "$home/data/sm7/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm7\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm7"
    echo "endpoint_task_id=sm7"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm7.meta"
  printf '%s\n' "fm-sm7" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm7 relaunch --harness muse); rc=$?
  expect_code 1 "$rc" "a crewmate-only adapter should refuse a secondmate relaunch"
  assert_contains "$out" "not verified to run a secondmate task" \
    "the refusal should name the kind the adapter cannot run"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "the refusal must land before the running agent is stopped"
  [ "$(meta_field "$dir" sm7 harness)" = claude ] \
    || fail "a refused relaunch must leave the durable record on the recorded harness"
  pass "fm-control relaunch: an adapter unverified for this task kind refuses before the agent is stopped"
}

test_explicit_secondmate_harness_ignores_configured_profile_axes() {
  local dir home out rc
  dir=$(new_case smexplicit sm4)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude opus high\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm4"
  printf '# secondmate brief\n' > "$home/data/sm4/brief.md"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm4\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm4"
    echo "endpoint_task_id=sm4"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=opus"
    echo "effort=high"
    echo "home=$dir/smhome"
  } > "$home/state/sm4.meta"
  printf '%s\n' "fm-sm4" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" sm4 relaunch --harness codex); rc=$?
  expect_code 0 "$rc" "an explicit secondmate harness should relaunch"$'\n'"$out"
  [ "$(meta_field "$dir" sm4 model)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured model"
  [ "$(meta_field "$dir" sm4 effort)" = default ] \
    || fail "an explicit secondmate harness must not inherit the configured effort"
  pass "fm-control relaunch: explicit secondmate harness resets unnamed profile axes"
}

test_ship_relaunch_ignores_the_crew_harness_config() {
  local dir out
  dir=$(new_case crewcfg rl20)
  add_ship_task "$dir" rl20 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  out=$(run_control "$dir" rl20 relaunch --note "same worker, same runtime")
  assert_contains "$out" "harness=claude from=claude" \
    "a ship relaunch must keep its recorded harness rather than re-reading crew config"
  [ "$(meta_field "$dir" rl20 harness)" = claude ] \
    || fail "a ship relaunch must not silently move onto the configured crew harness"
  pass "fm-control relaunch: a ship task keeps its recorded harness instead of re-reading crew config"
}

test_spawn_relaunch_without_a_harness_reuses_the_recorded_one() {
  local dir out
  dir=$(new_case spawnharness rl21)
  add_ship_task "$dir" rl21 claude
  mkdir -p "$dir/home/config"
  printf 'codex\n' > "$dir/home/config/crew-harness"
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl21 --relaunch)
  [ "$(meta_field "$dir" rl21 harness)" = claude ] \
    || fail "fm-spawn --relaunch without --harness must reuse the recorded harness, got '$(meta_field "$dir" rl21 harness)'"
  assert_contains "$out" "spawned rl21 harness=claude" "the launch should report the recorded harness"
  pass "fm-spawn --relaunch: with no explicit harness it reuses the task's recorded one, never the crew default"
}

# fm-spawn arms per-task wiring on harness PREFIXES, because a task launched
# from a raw command records that command's basename rather than the exact
# adapter name. Retirement must resolve the same way, or a task recorded as
# `grok-2` would have its turn-end token and hook pointer armed and never
# retired - leaving a registry entry that outlives the agent that owned it.
test_prefixed_prior_harness_wiring_is_still_retired() {
  local dir auth
  dir=$(new_case prefixwiring rl30)
  add_ship_task "$dir" rl30 grok-2
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl30.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl30.turn-ended" > "$auth"
  printf 'token=fm.abcdefabcdef\n' > "$dir/pool/1/wt/.fm-grok-turnend"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl30 --relaunch --harness claude >/dev/null
  [ ! -e "$auth" ] \
    || fail "a prefixed prior harness must still have its turn-end registry entry revoked"
  [ ! -e "$dir/home/state/rl30.grok-turnend-token" ] \
    || fail "a prefixed prior harness must still have its private token retired"
  [ ! -e "$dir/pool/1/wt/.fm-grok-turnend" ] \
    || fail "a prefixed prior harness must still have its worktree hook pointer removed"
  pass "fm-spawn --relaunch: wiring armed under a prefixed harness name is still retired"
}

# muse installs no hook; its busy source is its own session event log, bound to
# the pane by two firstmate-owned sidecars. Relaunching AWAY from muse must
# retire that binding, or a retired incarnation's session pin outlives the agent
# that produced it.
test_muse_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case musewiring rl31)
  add_ship_task "$dir" rl31 muse
  printf 'sessions_root=/nonexistent\nworkspace_root=%s\nbinding_id=1.2.3\n' "$dir/pool/1/wt" \
    > "$dir/home/state/rl31.muse-session"
  printf '/nonexistent/session.jsonl\n' > "$dir/home/state/rl31.muse-session-current"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl31 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl31.muse-session" ] \
    || fail "the retired muse incarnation's session binding must not outlive it"
  [ ! -e "$dir/home/state/rl31.muse-session-current" ] \
    || fail "the retired muse incarnation's resolved session pin must not outlive it"
  pass "fm-spawn --relaunch: switching away from muse retires its session binding"
}

test_cursor_session_binding_is_retired_on_a_harness_switch() {
  local dir
  dir=$(new_case cursorwiring rl35)
  add_ship_task "$dir" rl35 cursor
  printf 'workspace=%s\nprior_conversation=old-conversation\n' "$dir/pool/1/wt" \
    > "$dir/home/state/rl35.cursor-session"
  printf 'zsh' > "$dir/fake/command"
  run_spawn "$dir" rl35 --relaunch --harness claude >/dev/null
  [ ! -e "$dir/home/state/rl35.cursor-session" ] \
    || fail "the retired cursor incarnation's session binding must not outlive it"
  pass "fm-spawn --relaunch: switching away from cursor retires its session binding"
}

# --- 3 and 4. refusals before the agent is touched ---------------------------

test_missing_worktree_refuses_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nowt rl10)
  add_ship_task "$dir" rl10 claude
  rm -rf "$dir/pool/1/wt"
  out=$(run_control "$dir" rl10 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a missing worktree should refuse"
  assert_contains "$out" "recorded worktree" "the refusal should name the missing local copy"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"
  pass "fm-control relaunch: an unaccountable local copy refuses before the agent is touched"
}

test_missing_instructions_refuse_before_stopping_anything() {
  local dir out rc
  dir=$(new_case nobrief rl11)
  add_ship_task "$dir" rl11 claude
  rm -f "$dir/home/data/rl11/brief.md"
  out=$(run_control "$dir" rl11 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "missing instructions should refuse"
  assert_contains "$out" "no instructions" "the refusal should name the missing instructions"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a worker with nothing to work from is never launched"
}

# assert_relaunch_refused_untouched <case-dir> <id> <meta-before> <brief-before> <out>:
# a checkpoint refusal named the deliberate path, left the agent running, sent
# nothing to the endpoint, changed no byte of the record or instructions, and
# opened no transaction journal.
assert_relaunch_refused_untouched() {
  local dir=$1 id=$2 meta_before=$3 brief_before=$4 out=$5
  assert_contains "$out" "bin/fm-control.sh $id exit" "the $id refusal should name how to stop the agent deliberately"
  assert_contains "$out" "bin/fm-spawn.sh" "the $id refusal should name the fresh spawn"
  assert_contains "$out" "durable lease under the task's own claim" "the $id refusal should say the fresh spawn takes a claim"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the $id refusal must leave the agent running"
  if [ -s "$dir/fake/literal" ] || [ -s "$dir/fake/keys" ]; then
    fail "the $id refusal sent keys to the endpoint"
  fi
  [ "$(cat "$dir/home/state/$id.meta")" = "$meta_before" ] || fail "the $id refusal changed the durable record"
  [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] || fail "the $id refusal changed the instructions"
  [ ! -e "$dir/home/state/$id.control-relaunch" ] \
    || fail "the $id refusal opened a transaction journal (phase $(journal_field "$dir" "$id" phase))"
}

# The ownership verdict (bin/fm-slot-lib.sh) is applied at the checkpoint,
# before the progress note, the transaction journal, and the agent stop, so a
# record the pool's lease does not prove the holder of keeps its live agent and
# every byte of its record and instructions, and is told the deliberate path.
test_relaunch_refuses_an_unowned_slot_before_stopping_anything() {
  local dir out rc meta_before brief_before

  # No recorded claim: unproven, whatever the pool's lease says.
  dir=$(new_case ctl-noclaim rl47)
  add_ship_task "$dir" rl47 claude
  write_ship_record "$dir" rl47 claude
  meta_before=$(cat "$dir/home/state/rl47.meta")
  brief_before=$(cat "$dir/home/data/rl47/brief.md")
  out=$(run_control "$dir" rl47 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "relaunching a record with no recorded claim should refuse"$'\n'"$out"
  assert_contains "$out" "carries no lease claim" "the refusal should say nothing recorded ties the record to its slot"
  assert_relaunch_refused_untouched "$dir" rl47 "$meta_before" "$brief_before" "$out"

  # A claim on a slot the pool leases to another record's claim: released.
  dir=$(new_case ctl-released rl48)
  add_ship_task "$dir" rl49 claude
  write_ship_record "$dir" rl48 claude "lease_holder=$(ship_claim rl48)"
  meta_before=$(cat "$dir/home/state/rl48.meta")
  brief_before=$(cat "$dir/home/data/rl48/brief.md")
  out=$(run_control "$dir" rl48 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "relaunching a record whose slot another claim holds should refuse"$'\n'"$out"
  assert_contains "$out" "task rl49's own recorded claim on that same working copy" \
    "the refusal should name the verdict's evidence"
  assert_contains "$out" "bin/fm-teardown.sh rl48 --retire-record" "the refusal should name the record-only path"
  assert_relaunch_refused_untouched "$dir" rl48 "$meta_before" "$brief_before" "$out"

  # A record that owns its slot still relaunches.
  dir=$(new_case ctl-own rl50)
  add_ship_task "$dir" rl50 claude
  out=$(run_control "$dir" rl50 relaunch --note "x"); rc=$?
  expect_code 0 "$rc" "a record that owns its slot should relaunch"$'\n'"$out"
  assert_contains "$out" "relaunched rl50 harness=claude" "the owned record should relaunch"
  pass "fm-control relaunch: a slot the pool's lease does not prove the record owns refuses at the checkpoint, before the note, the journal, and the agent stop, naming the deliberate path"
}

# The launch owner refuses a standalone {TASK} slot and a broken split between
# the captain's request and firstmate's interpretation, so relaunch must refuse
# those instructions before it stops the running worker, not after.
test_relaunch_refuses_unlaunchable_instructions_before_stopping_anything() {
  local dir id fixture n=0 out rc meta_before brief_before
  for fixture in unfilled split; do
    n=$((n + 1))
    id=rlbrief$n
    dir=$(new_case "unlaunchable-$fixture" "$id")
    add_ship_task "$dir" "$id" claude
    rm "$dir/home/data/$id/brief.md"
    FM_HOME="$dir/home" "$ROOT/bin/fm-brief.sh" "$id" proj --mode no-mistakes >/dev/null || fail "scaffold $id"
    if [ "$fixture" = split ]; then
      awk '$0 == "{TASK}" {print "Fix the display."; next}
           {print}
           /^## Firstmate.s interpretation$/ {print "Read it as a layout bug."; print ""; print}' \
        "$dir/home/data/$id/brief.md" > "$dir/split.md"
      mv "$dir/split.md" "$dir/home/data/$id/brief.md"
    fi
    meta_before=$(cat "$dir/home/state/$id.meta")
    brief_before=$(cat "$dir/home/data/$id/brief.md")
    out=$(run_control "$dir" "$id" relaunch --note "x"); rc=$?
    expect_code 1 "$rc" "relaunching on $fixture instructions should refuse"$'\n'"$out"
    assert_contains "$out" "before anything is stopped" "the $fixture refusal should say nothing was stopped"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "the $fixture refusal must leave the agent running"
    if [ -s "$dir/fake/literal" ] || [ -s "$dir/fake/keys" ]; then
      fail "the $fixture refusal sent keys to the endpoint"
    fi
    [ "$(cat "$dir/home/state/$id.meta")" = "$meta_before" ] || fail "the $fixture refusal changed the durable record"
    [ "$(cat "$dir/home/data/$id/brief.md")" = "$brief_before" ] || fail "the $fixture refusal changed the instructions"
    [ ! -e "$dir/home/state/$id.control-relaunch" ] || fail "the $fixture refusal opened a transaction journal"
  done
  pass "fm-control relaunch: instructions the launch check refuses are refused before the note, the journal, and the agent stop"
}

test_checkpoint_refusal_leaves_the_record_byte_identical() {
  local dir before after
  dir=$(new_case bytes rl12)
  add_ship_task "$dir" rl12 claude
  before=$(cat "$dir/home/state/rl12.meta")
  rm -rf "$dir/pool/1/wt/.git"
  run_control "$dir" rl12 relaunch --note "x" >/dev/null 2>&1
  after=$(cat "$dir/home/state/rl12.meta")
  [ "$before" = "$after" ] || fail "a refused relaunch must leave the durable record byte-identical"
  pass "fm-control relaunch: a refusal before the agent is stopped leaves the durable record untouched"
}

test_checkpoint_refuses_uninspectable_head_and_status() {
  local dir out rc real_git
  real_git=$(command -v git)

  dir=$(new_case badhead rl22)
  add_ship_task "$dir" rl22 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=head \
    run_control "$dir" rl22 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable HEAD should refuse"
  assert_contains "$out" "HEAD cannot be inspected" "the refusal should name the failed HEAD proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "HEAD inspection failure must not stop the agent"

  dir=$(new_case badstatus rl23)
  add_ship_task "$dir" rl23 claude
  make_git_failure_stub "$dir"
  out=$(FM_REAL_GIT="$real_git" FM_FAKE_GIT_FAILURE=status \
    run_control "$dir" rl23 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "an uninspectable worktree status should refuse"
  assert_contains "$out" "status cannot be inspected" "the refusal should name the failed dirty-state proof"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "status inspection failure must not stop the agent"
  pass "fm-control relaunch: checkpoint inspection failures refuse before stopping"
}

# --- 5. failure after the agent is stopped -----------------------------------

test_launch_failure_keeps_the_prior_record_and_reports_it() {
  local dir out rc before
  dir=$(new_case rollback rl13)
  add_ship_task "$dir" rl13 claude
  before=$(cat "$dir/home/state/rl13.meta")
  # The endpoint's shell is not in the recorded worktree, so the launch owner
  # refuses AFTER the previous agent has already been stopped.
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_control "$dir" rl13 relaunch --harness codex --note "carry this forward"); rc=$?
  expect_code 1 "$rc" "a failed launch should fail closed"$'\n'"$out"
  assert_contains "$out" "no agent is running" "the failure should say no agent is running"
  assert_contains "$out" "$dir/pool/1/wt" "the failure should say where the work is preserved"
  [ "$(cat "$dir/home/state/rl13.meta")" = "$before" ] \
    || fail "a failed launch must keep the prior durable record"
  [ "$(journal_field "$dir" rl13 phase)" = "failed:launching" ] \
    || fail "the journal should record the failed phase, got '$(journal_field "$dir" rl13 phase)'"
  [ "$(journal_field "$dir" rl13 rollback)" = "prior-record-kept" ] \
    || fail "the journal should record what the rollback did"
  assert_grep "carry this forward" "$dir/home/data/rl13/brief.md" \
    "the progress note must survive so a later recovery still has it"
  pass "fm-control relaunch: a launch failure after the stop keeps the prior record and reports the real state"
}

test_prepublication_failure_keeps_concurrent_durable_metadata() {
  local dir control_pid link_out rc i=0
  dir=$(new_case rollback-race rl30)
  add_ship_task "$dir" rl30 claude
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  FM_FAKE_CWD_RACE_READY="$dir/cwd-race-ready" \
    run_control "$dir" rl30 relaunch --harness codex --note "preserve concurrent metadata" \
      > "$dir/control.out" &
  control_pid=$!
  while [ ! -e "$dir/cwd-race-ready" ] && [ "$i" -lt 200 ]; do
    /bin/sleep 0.01
    i=$((i + 1))
  done
  [ -e "$dir/cwd-race-ready" ] || {
    kill "$control_pid" 2>/dev/null || true
    wait "$control_pid" 2>/dev/null || true
    fail "relaunch did not reach its pre-publication endpoint check"
  }
  link_out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" \
    "$X_LINK" rl30 request-30 --carry-count 2 --carry-ts 1700000000 \
      --carry-platform x --carry-max 280 2>&1); rc=$?
  expect_code 0 "$rc" "concurrent durable metadata publication should succeed"$'\n'"$link_out"
  wait "$control_pid"; rc=$?
  expect_code 1 "$rc" "the staged pre-publication launch failure should fail closed"
  [ "$(meta_field "$dir" rl30 x_request)" = request-30 ] \
    || fail "rollback erased the concurrent X request"
  [ "$(meta_field "$dir" rl30 x_followups)" = 2 ] \
    || fail "rollback erased the concurrent follow-up count"
  [ "$(journal_field "$dir" rl30 rollback)" = prior-record-kept ] \
    || fail "pre-publication rollback should leave the live record untouched"
  pass "fm-control relaunch: unpublished rollback keeps concurrent durable metadata"
}

test_post_publication_launch_failure_keeps_the_new_record() {
  local dir out rc
  dir=$(new_case published rl24)
  add_ship_task "$dir" rl24 claude
  printf 'codex' > "$dir/fake/becomes"
  out=$(FM_FAKE_LAUNCH_TRANSPORT_FAIL_AFTER_START=1 \
    run_control "$dir" rl24 relaunch --harness codex --note "keep the published record"); rc=$?
  expect_code 1 "$rc" "a post-publication launch failure should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl24 harness)" = codex ] \
    || fail "a published replacement record must not be rewritten to the prior harness"
  [ -n "$(meta_field "$dir" rl24 control_relaunch_tx)" ] \
    || fail "the published replacement record should identify its relaunch transaction"
  [ "$(journal_field "$dir" rl24 rollback)" = none-new-record-kept ] \
    || fail "the journal should record that the published replacement record was kept"
  pass "fm-control relaunch: post-publication failure keeps the new durable record"
}

test_stop_transport_failure_reconciles_a_dead_agent() {
  local dir out rc
  dir=$(new_case stopfail rl25)
  add_ship_task "$dir" rl25 claude
  out=$(FM_FAKE_EXIT_TRANSPORT_FAIL_AFTER_STOP=1 \
    run_control "$dir" rl25 relaunch --note "preserve this after stop"); rc=$?
  expect_code 1 "$rc" "a stop transport failure should fail closed"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the fixture should stop the old agent before reporting transport failure"
  [ "$(journal_field "$dir" rl25 phase)" = failed:stopping ] \
    || fail "the journal should retain the pre-stop phase on a partial stop"
  [ "$(journal_field "$dir" rl25 rollback)" = prior-record-kept-agent-dead ] \
    || fail "rollback should reconcile the observed dead agent"
  assert_contains "$out" "no agent is running" "the failure should report the reconciled dead state"
  assert_grep "preserve this after stop" "$dir/home/data/rl25/brief.md" \
    "the progress note should survive once the old agent has stopped"
  pass "fm-control relaunch: partial stop reconciles actual agent state"
}

test_complete_journal_failure_rolls_back_from_durable_phase() {
  local dir out rc real_mv
  dir=$(new_case completejournal rl27)
  add_ship_task "$dir" rl27 claude
  printf 'codex' > "$dir/fake/becomes"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_COMPLETE_JOURNAL_MV_FAIL=1 \
    run_control "$dir" rl27 relaunch --harness codex --note "keep durable phase honest"); rc=$?
  expect_code 1 "$rc" "a failed complete journal replacement should fail closed"$'\n'"$out"
  [ "$(journal_field "$dir" rl27 phase)" = failed:launching ] \
    || fail "rollback should start from the last durable launching phase"
  [ "$(journal_field "$dir" rl27 rollback)" = none-new-agent-confirmed ] \
    || fail "rollback should retain the confirmed-running replacement"
  [ "$(meta_field "$dir" rl27 harness)" = codex ] \
    || fail "journal failure must not rewrite the published replacement record"
  assert_contains "$out" "replacement is running" \
    "journal failure should report the confirmed-running replacement"
  assert_not_contains "$out" "no running agent could be confirmed" \
    "journal failure should not contradict the confirmed agent state"
  pass "fm-control relaunch: failed journal replacement preserves durable phase"
}

test_prepublication_abort_retires_replacement_wiring_and_busy_state() {
  local dir out rc real_mv meta
  dir=$(new_case prepublishcleanup rl28)
  add_ship_task "$dir" rl28 claude
  meta="$dir/home/state/rl28.meta"
  real_mv=$(command -v mv)
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$real_mv" FM_FAKE_META_PUBLISH_MV_FAIL="$meta" \
    run_control "$dir" rl28 relaunch --note "clean partial replacement state"); rc=$?
  expect_code 1 "$rc" "a failed metadata publication should fail closed"$'\n'"$out"
  [ "$(meta_field "$dir" rl28 harness)" = claude ] \
    || fail "a failed publication should retain the prior durable record"
  [ ! -e "$dir/pool/1/wt/.claude/settings.local.json" ] \
    || fail "an aborted replacement should remove its harness wiring"
  [ ! -e "$dir/home/state/rl28.busy-gen" ] \
    || fail "an aborted replacement should retire its busy generation"
  [ ! -e "$dir/home/state/rl28.busy-state" ] \
    || fail "an aborted replacement should remove its seeded busy record"
  [ "$(journal_field "$dir" rl28 rollback)" = prior-record-kept ] \
    || fail "the journal should record the unpublished replacement rollback"
  pass "fm-spawn relaunch: prepublication abort removes replacement state"
}

test_journal_records_the_checkpoint_it_proved() {
  local dir head
  dir=$(new_case journal rl14)
  add_ship_task "$dir" rl14 claude
  printf 'scratch\n' > "$dir/pool/1/wt/uncommitted.txt"
  head=$(git -C "$dir/pool/1/wt" rev-parse HEAD)
  run_control "$dir" rl14 relaunch --note "keeping the scratch file" >/dev/null
  [ "$(journal_field "$dir" rl14 worktree_head)" = "$head" ] \
    || fail "the checkpoint should record the head it preserved"
  [ "$(journal_field "$dir" rl14 worktree_dirty)" = yes ] \
    || fail "the checkpoint should record that uncommitted work was present"
  [ -f "$dir/pool/1/wt/uncommitted.txt" ] || fail "uncommitted work must survive a relaunch"
  pass "fm-control relaunch: the checkpoint records the exact unlanded work it preserved"
}

# --- secondmate child-work safety -------------------------------------------

test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter() {
  local dir home out rc
  dir=$(new_case sm sm1)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm1\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# charter\n' > "$dir/smhome/data/charter.md"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  printf 'window=x:fm-c1\n' > "$dir/smhome/state/c1.meta"
  printf 'window=x:fm-c2\n' > "$dir/smhome/state/c2.meta"
  {
    echo "window=fmses:fm-sm1"
    echo "endpoint_task_id=sm1"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
    echo "projects="
  } > "$home/state/sm1.meta"
  printf '%s\n' "fm-sm1" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  # No --note: a secondmate reconciles its own home's records at startup, so
  # the note is optional there.
  out=$(run_control "$dir" sm1 relaunch); rc=$?
  expect_code 0 "$rc" "a checkpointed secondmate should relaunch"$'\n'"$out"
  [ "$(journal_field "$dir" sm1 children)" = 2 ] \
    || fail "the checkpoint must account for the secondmate's child work, got '$(journal_field "$dir" sm1 children)'"
  assert_not_contains "$out" "requires --note" "a secondmate relaunch must not demand a progress note"
  [ "$(cat "$dir/smhome/data/charter.md")" = "# charter" ] \
    || fail "a secondmate's standing charter must never be rewritten by a relaunch"
  assert_present "$dir/smhome/state/c1.meta" "child records must survive the relaunch"
  assert_present "$dir/smhome/state/c2.meta" "child records must survive the relaunch"
  pass "fm-control relaunch: a secondmate's child work is accounted for and its charter is left alone"
}

test_secondmate_relaunch_refuses_an_unmarked_home() {
  local dir home out rc
  dir=$(new_case smbad sm2)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state"
  printf 'someone-else\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm2"
    echo "endpoint_task_id=sm2"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
  } > "$home/state/sm2.meta"
  printf '%s\n' "fm-sm2" > "$dir/fake/windows"
  out=$(run_control "$dir" sm2 relaunch); rc=$?
  expect_code 1 "$rc" "a home marked for another secondmate should refuse"
  assert_contains "$out" "not marked as its own seeded secondmate home" \
    "the refusal should name the identity mismatch"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  pass "fm-control relaunch: a secondmate home that is not this secondmate's is refused"
}

test_secondmate_checkpoint_refuses_unreadable_child_state() {
  local dir home out rc
  dir=$(new_case smchildren sm5)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state/bad.meta"
  printf 'sm5\n' > "$dir/smhome/.fm-secondmate-home"
  {
    echo "window=fmses:fm-sm5"
    echo "endpoint_task_id=sm5"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "home=$dir/smhome"
  } > "$home/state/sm5.meta"
  printf '%s\n' "fm-sm5" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "a non-readable child record should refuse"
  assert_contains "$out" "not a readable regular file" "the refusal should name the unreadable child record"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child record failure must not stop the secondmate"
  rmdir "$dir/smhome/state/bad.meta"
  cat > "$dir/fakebin/find" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$dir/fakebin/find"
  out=$(run_control "$dir" sm5 relaunch); rc=$?
  expect_code 1 "$rc" "failed child-state traversal should refuse"
  assert_contains "$out" "child records cannot be traversed" \
    "the refusal should preserve a find traversal failure"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "child traversal failure must not stop the secondmate"
  pass "fm-control relaunch: unreadable and untraversable child state fails checkpoint"
}

test_concurrent_relaunch_is_refused() {
  local dir out rc lock holder i
  dir=$(new_case lock rl19)
  add_ship_task "$dir" rl19 claude
  lock="$dir/home/state/.control-rl19.lock"
  # A live holder of this task's control lock, taken through the same lock
  # library fm-control uses.
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  i=0
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || { kill "$holder" 2>/dev/null; fail "could not stage a held control lock"; }
  out=$(run_control "$dir" rl19 relaunch --note "concurrent"); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "a second concurrent control action should refuse"
  assert_contains "$out" "another lifecycle action is already running" \
    "the refusal should name the concurrent action"
  [ "$(cat "$dir/fake/command")" = claude ] \
    || fail "a refused concurrent relaunch must not stop the agent"
  pass "fm-control relaunch: two control actions on one task serialize instead of interleaving"
}

# shellcheck disable=SC2031
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock() {
  local dir out rc lock holder i=0
  dir=$(new_case spawnlock rl26)
  add_ship_task "$dir" rl26 claude
  printf 'zsh' > "$dir/fake/command"
  lock="$dir/home/state/.control-rl26.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the lifecycle lock"
  out=$(run_spawn "$dir" rl26 --relaunch --harness claude); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "direct relaunch spawn should refuse a held lifecycle lock"
  assert_contains "$out" "another lifecycle action is already running" \
    "direct relaunch spawn should name lifecycle contention"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "contended direct relaunch spawn must deliver no launch bytes"
  pass "fm-spawn relaunch: direct entry participates in lifecycle serialization"
}

# shellcheck disable=SC2031
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution() {
  local dir out rc lock holder i=0
  dir=$(new_case promotelock rl29)
  add_ship_task "$dir" rl29 claude
  lock="$dir/home/state/.control-rl29.lock"
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_acquire "$lock" || exit 1
    sleep 30
  ) &
  holder=$!
  while [ ! -e "$lock" ] && [ "$i" -lt 100 ]; do
    sleep 0.1
    i=$((i + 1))
  done
  [ -e "$lock" ] || fail "could not stage the promotion lifecycle lock"
  out=$(FM_HOME="$dir/home" "$PROMOTE" rl29 --mode direct-PR --yolo on 2>&1); rc=$?
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  expect_code 1 "$rc" "promotion should refuse a concurrent lifecycle action"
  assert_contains "$out" "another lifecycle action is already running" \
    "promotion should lock before interpreting the task metadata"
  [ "$(meta_field "$dir" rl29 kind)" = ship ] \
    || fail "a contended promotion must leave task metadata unchanged"
  pass "fm-promote: promotion participates in lifecycle serialization"
}

# --- 6. fm-spawn --relaunch's own refusals -----------------------------------

test_spawn_relaunch_refuses_a_live_agent() {
  local dir out rc
  dir=$(new_case live rl15)
  add_ship_task "$dir" rl15 claude
  out=$(run_spawn "$dir" rl15 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a live endpoint should refuse"
  assert_contains "$out" "positively agent-free endpoint" "the refusal should demand an agent-free endpoint"
  assert_contains "$out" "fm-control.sh rl15 exit" "the refusal should point at the way to stop it"
  pass "fm-spawn --relaunch: refuses to launch a second agent into a live endpoint"
}

test_spawn_relaunch_refuses_contradicting_flags() {
  local dir out rc
  dir=$(new_case flags rl16)
  add_ship_task "$dir" rl16 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl16 --relaunch --backend herdr); rc=$?
  expect_code 1 "$rc" "--backend should be refused alongside --relaunch"
  assert_contains "$out" "recorded backend" "the refusal should name the recorded backend rule"
  out=$(run_spawn "$dir" rl16 --relaunch --scout); rc=$?
  expect_code 1 "$rc" "--scout should be refused alongside --relaunch"
  assert_contains "$out" "recorded kind" "the refusal should name the recorded kind rule"
  out=$(run_spawn "$dir" rl16 "$dir/proj" --relaunch); rc=$?
  expect_code 1 "$rc" "a project positional should be refused alongside --relaunch"
  assert_contains "$out" "takes the task id only" "the refusal should name the positional rule"
  pass "fm-spawn --relaunch: every identity axis comes from the record, and a contradicting flag refuses"
}

test_spawn_relaunch_refuses_an_unrecorded_task() {
  local dir out rc
  dir=$(new_case norecord rl17)
  add_ship_task "$dir" rl17 claude
  out=$(run_spawn "$dir" nosuchtask --relaunch); rc=$?
  expect_code 1 "$rc" "an unrecorded task should refuse"
  assert_contains "$out" "needs an existing task record" "the refusal should name the missing record"
  pass "fm-spawn --relaunch: an unrecorded task is refused"
}

test_spawn_relaunch_refuses_a_pane_outside_the_worktree() {
  local dir out rc
  dir=$(new_case wrongcwd rl18)
  add_ship_task "$dir" rl18 claude
  printf 'zsh' > "$dir/fake/command"
  printf '%s' "$dir/proj" > "$dir/fake/cwd"
  out=$(run_spawn "$dir" rl18 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "a pane outside the worktree should refuse"
  assert_contains "$out" "not its recorded worktree" "the refusal should name the wrong location"
  pass "fm-spawn --relaunch: refuses to start a replacement outside the copy holding the work"
}

# A relaunch re-enters the recorded working copy, so it proceeds only when the
# pool's durable lease proves the record still owns it (bin/fm-slot-lib.sh owns
# the verdict). A slot the pool leases to another record's claim on the same
# path is released, and refuses before anything changes.
test_spawn_relaunch_refuses_a_re_leased_slot() {
  local dir out rc before auth
  dir=$(new_case released rl40)
  add_ship_task "$dir" rl41 claude
  write_ship_record "$dir" rl40 grok-2 "lease_holder=$(ship_claim rl40)"
  mkdir -p "$dir/grokhome/hooks/fm-turn-end.d"
  printf 'fm.abcdefabcdef\n' > "$dir/home/state/rl40.grok-turnend-token"
  auth="$dir/grokhome/hooks/fm-turn-end.d/fm.abcdefabcdef"
  printf '%s\n' "$dir/home/state/rl40.turn-ended" > "$auth"
  printf 'zsh' > "$dir/fake/command"
  before=$(state_fingerprint "$dir")
  out=$(run_spawn "$dir" rl40 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching into a slot leased to another record's claim should refuse"$'\n'"$out"
  assert_contains "$out" "task rl41's own recorded claim on that same working copy" \
    "the refusal should name the verdict's evidence"
  assert_contains "$out" "bin/fm-teardown.sh rl40 --retire-record" "the refusal should name the record-only path"
  [ "$(state_fingerprint "$dir")" = "$before" ] \
    || fail "a refused relaunch changed state/ (metadata, busy state, or wiring)"
  [ -f "$auth" ] || fail "a refused relaunch cleared the prior harness's wiring"
  if [ -s "$dir/fake/literal" ] || [ -s "$dir/fake/keys" ]; then
    fail "a refused relaunch sent keys to the endpoint"
  fi

  # The record's own lease is ownership, and the relaunch proceeds as before.
  dir=$(new_case ownlease rl43)
  add_ship_task "$dir" rl43 claude
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl43 --relaunch --harness claude); rc=$?
  expect_code 0 "$rc" "a record that still owns its slot should relaunch"$'\n'"$out"
  assert_contains "$out" "spawned rl43 harness=claude" "the launch should report the relaunched task"
  [ "$(meta_field "$dir" rl43 lease_holder)" = "$(ship_claim rl43)" ] \
    || fail "the relaunch dropped the recorded lease holder"
  assert_grep "encode launch-brief" "$dir/fake/literal" "the replacement should have been launched"
  pass "fm-spawn --relaunch: refuses a record whose slot the pool leases to another record's claim before touching anything, and relaunches a record that still owns its slot"
}

# Ownership is never inferred: a record with no recorded lease claim reads
# unproven whatever else is true of its slot, and so does a claim the pool's
# lease does not confirm, so the relaunch refuses and names what a person can
# do instead.
test_spawn_relaunch_refuses_an_unproven_record() {
  local dir out rc before
  # No recorded claim, a later fresh claimant on the same path, a foreign pool
  # lease, and spawn generations on both records.
  dir=$(new_case noclaim rl44)
  add_ship_task "$dir" rl45 claude
  write_ship_record "$dir" rl44 claude "spawn_gen=s1788765996.150863.30112"
  printf 'spawn_gen=s1789026483.244338.3761\n' >> "$dir/home/state/rl45.meta"
  write_pool_record "$dir" ',"leased":true,"lease_holder":"fm-task:other-x9:l1789026480.7.7"'
  printf 'zsh' > "$dir/fake/command"
  before=$(state_fingerprint "$dir")
  out=$(run_spawn "$dir" rl44 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching a record with no recorded claim should refuse"$'\n'"$out"
  assert_contains "$out" "carries no lease claim" "the refusal should say nothing recorded ties the record to its slot"
  assert_contains "$out" "Confirm by hand whose work the copy holds" "the refusal should name what a person can do"
  assert_contains "$out" "bin/fm-teardown.sh rl44 --retire-record --unproven-confirmed" "the refusal should name the supported record-only retirement"
  assert_contains "$out" "that flag is for a record whose ownership could not be proven" "the refusal should say what the acknowledgement is for"
  assert_contains "$out" "tear the task down normally once its work has landed (bin/fm-teardown.sh rl44)" "the refusal should name ordinary teardown"
  assert_contains "$out" "spawn a fresh task from its branch" "the refusal should name the fresh spawn"
  assert_not_contains "$out" "deliberately by hand" "the refusal should name no hand retirement"
  [ "$(state_fingerprint "$dir")" = "$before" ] || fail "a refused relaunch changed state/"
  if [ -s "$dir/fake/literal" ] || [ -s "$dir/fake/keys" ]; then
    fail "a refused relaunch sent keys to the endpoint"
  fi

  # A claim the pool leases to a label no record in this home carries.
  dir=$(new_case foreignlabel rl46)
  add_ship_task "$dir" rl46 claude
  write_pool_record "$dir" ',"leased":true,"lease_holder":"fm-task:other-x9:l1789026480.7.7"'
  printf 'zsh' > "$dir/fake/command"
  before=$(state_fingerprint "$dir")
  out=$(run_spawn "$dir" rl46 --relaunch --harness claude); rc=$?
  expect_code 1 "$rc" "relaunching a record whose slot is leased to an unclaimed label should refuse"$'\n'"$out"
  assert_contains "$out" "no record in this home carries that label" "the refusal should say the label is unclaimed"
  assert_contains "$out" "Confirm by hand whose work the copy holds" "the refusal should name what a person can do"
  [ "$(state_fingerprint "$dir")" = "$before" ] || fail "a refused relaunch changed state/"
  if [ -s "$dir/fake/literal" ] || [ -s "$dir/fake/keys" ]; then
    fail "a refused relaunch sent keys to the endpoint"
  fi
  pass "fm-spawn --relaunch: a record with no recorded claim, or a claim the pool's lease does not confirm, is unproven and refuses without touching anything, naming the person's alternatives"
}

# --- 7. the PR merge poll ----------------------------------------------------

test_relaunch_keeps_the_pr_merge_poll_armed() {
  local dir out rc url=https://github.com/example/repo/pull/35
  dir=$(new_case prpoll rl35)
  add_ship_task "$dir" rl35 claude
  out=$(arm_pr_poll "$dir" rl35 "$url"); rc=$?
  expect_code 0 "$rc" "arming the merge poll should succeed"$'\n'"$out"
  out=$(migrate_checks_safe "$dir"); rc=$?
  expect_code 0 "$rc" "the armed poll should pass migration before the relaunch"$'\n'"$out"
  [ -z "$out" ] || fail "the armed poll should pass migration silently before the relaunch"$'\n'"$out"

  out=$(run_control "$dir" rl35 relaunch --note "continuing after review"); rc=$?
  expect_code 0 "$rc" "relaunching a task with a PR should succeed"$'\n'"$out"
  out=$(migrate_checks_safe "$dir"); rc=$?
  expect_code 0 "$rc" "migration right after the relaunch should succeed"$'\n'"$out"
  [ -z "$out" ] \
    || fail "migration right after the relaunch must be silent, not quarantine the task's merge poll"$'\n'"$out"
  assert_present "$dir/home/state/rl35.check.sh" "the relaunched task's merge poll must stay armed"
  [ -z "$(quarantined_task_artifacts "$dir" rl35)" ] \
    || fail "the relaunch must leave nothing of the task's merge poll quarantined"
  [ "$(meta_field "$dir" rl35 pr)" = "$url" ] || fail "the task PR must survive the relaunch"
  [ -n "$(meta_field "$dir" rl35 control_relaunch_tx)" ] \
    || fail "the published record should be the relaunch's new generation"
  [ "$(journal_field "$dir" rl35 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  pass "fm-control relaunch: a task's PR merge poll stays armed and migration stays silent right after"
}

test_no_record_published_during_relaunch_unarms_the_pr_merge_poll() {
  local dir out rc probes url=https://github.com/example/repo/pull/36
  dir=$(new_case prpoll-window rl36)
  add_ship_task "$dir" rl36 claude
  out=$(arm_pr_poll "$dir" rl36 "$url"); rc=$?
  expect_code 0 "$rc" "arming the merge poll should succeed"$'\n'"$out"
  # Tracing adds the carrier write after the new generation is published.
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  printf '%s on\n' "$$" > "$dir/home/state/.trace-context-effective"
  make_mv_failure_stub "$dir"
  : > "$dir/probe.log"

  out=$(FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_RECORD_PROBE_TARGET="$dir/home/state/rl36.meta" \
    FM_FAKE_RECORD_PROBE_LOG="$dir/probe.log" \
    FM_FAKE_RECORD_PROBE="$MIGRATE" \
    run_control "$dir" rl36 relaunch --note "continuing after review"); rc=$?
  expect_code 0 "$rc" "relaunching a traced task with a PR should succeed"$'\n'"$out"
  probes=$(grep -c '^probe$' "$dir/probe.log")
  # The generation publication and the carrier write, at least.
  [ "$probes" -ge 2 ] \
    || fail "every record replacement during the relaunch should have been probed, saw $probes"
  ! grep -qv '^probe$' "$dir/probe.log" \
    || fail "a watcher starting at any record replacement during the relaunch must find the merge poll armed"$'\n'"$(cat "$dir/probe.log")"
  fm_trace_context_valid "$(meta_field "$dir" rl36 traceparent)" \
    || fail "the relaunch should have recorded the replacement's trace carrier"
  assert_present "$dir/home/state/rl36.check.sh" "the relaunched task's merge poll must stay armed"
  pass "fm-control relaunch: no record published during the relaunch leaves the PR merge poll to quarantine"
}

test_relaunch_of_a_task_without_a_pr_arms_no_merge_poll() {
  local dir out rc artifact
  dir=$(new_case nopr rl37)
  add_ship_task "$dir" rl37 claude
  out=$(run_control "$dir" rl37 relaunch --note "no PR yet"); rc=$?
  expect_code 0 "$rc" "relaunching a task without a PR should succeed"$'\n'"$out"
  [ -z "$(meta_field "$dir" rl37 pr)" ] || fail "a relaunch must not invent a PR"
  for artifact in check.sh pr-poll pr-poll-registration; do
    assert_absent "$dir/home/state/rl37.$artifact" "a task without a PR must get no $artifact"
  done
  [ ! -s "$dir/fake/gh.log" ] || fail "a task without a PR must not consult the forge"
  [ "$(journal_field "$dir" rl37 phase)" = complete ] \
    || fail "the transaction journal should end complete"
  pass "fm-control relaunch: a task without a PR is relaunched with no merge poll work"
}

test_failed_pr_poll_rearm_refuses_before_the_agent_is_stopped() {
  local dir out rc brief_before url=https://github.com/example/repo/pull/38
  dir=$(new_case prpoll-fail rl38)
  add_ship_task "$dir" rl38 claude
  out=$(arm_pr_poll "$dir" rl38 "$url"); rc=$?
  expect_code 0 "$rc" "arming the merge poll should succeed"$'\n'"$out"
  brief_before=$(cat "$dir/home/data/rl38/brief.md")
  make_mv_failure_stub "$dir"
  out=$(FM_REAL_MV="$(command -v mv)" \
    FM_FAKE_META_PUBLISH_MV_FAIL="$dir/home/state/rl38.check.sh" \
    run_control "$dir" rl38 relaunch --note "never delivered"); rc=$?
  expect_code 1 "$rc" "a merge poll that cannot be re-armed should refuse the relaunch"$'\n'"$out"
  assert_contains "$out" "could not be re-armed" "the refusal should name the merge poll"
  assert_contains "$out" "before its agent was touched" "the refusal should say the agent was not touched"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a failed re-arm must not stop the agent"
  assert_no_grep "/exit" "$dir/fake/literal" "a failed re-arm must send no exit command"
  assert_no_grep "encode launch-brief" "$dir/fake/literal" "a failed re-arm must launch no replacement"
  [ "$(cat "$dir/home/data/rl38/brief.md")" = "$brief_before" ] \
    || fail "a failed re-arm must restore the instructions byte-exact"
  [ -z "$(meta_field "$dir" rl38 control_relaunch_tx)" ] \
    || fail "a failed re-arm must publish no new generation"
  [ "$(journal_field "$dir" rl38 phase)" = failed:rearming ] \
    || fail "the journal should record the failed re-arm, got '$(journal_field "$dir" rl38 phase)'"
  [ "$(journal_field "$dir" rl38 rollback)" = instructions-restored-poll-not-rearmed ] \
    || fail "the journal should record what the rollback did"
  pass "fm-control relaunch: a merge poll that cannot be re-armed refuses before the agent is stopped"
}

# add_account_task <case-dir> <id> <name>: a live claude ship task recorded on a
# named Claude subscription whose fake login folder exists under the case.
add_account_task() {
  local dir=$1 id=$2 name=$3
  add_ship_task "$dir" "$id" claude
  mkdir -p "$dir/logins/$name"
  printf 'account=%s\naccount_dir=%s\n' "$name" "$dir/logins/$name" >> "$dir/home/state/$id.meta"
}

# name_account <case-dir> <name>: list a fake login folder in config/claude-accounts.
name_account() {
  mkdir -p "$1/home/config" "$1/logins/$2"
  printf '%s %s\n' "$2" "$1/logins/$2" >> "$1/home/config/claude-accounts"
}

test_relaunch_keeps_the_recorded_claude_subscription() {
  local dir out rc
  dir=$(new_case acctkeep rl40)
  add_account_task "$dir" rl40 work
  out=$(run_control "$dir" rl40 relaunch --note "same login"); rc=$?
  expect_code 0 "$rc" "a relaunch on a named subscription should succeed"$'\n'"$out"
  assert_contains "$out" "relaunched rl40 harness=claude from=claude model=default effort=default account=work " \
    "the outcome should name the kept subscription"
  [ "$(meta_field "$dir" rl40 account)" = work ] || fail "the subscription name should survive the relaunch"
  [ "$(meta_field "$dir" rl40 account_dir)" = "$dir/logins/work" ] || fail "the subscription folder should survive the relaunch"
  assert_grep "CLAUDE_CONFIG_DIR='$dir/logins/work' " "$dir/fake/literal" "the replacement should run under the recorded login folder"
  assert_grep " -u CLAUDE_CODE_OAUTH_TOKEN -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_SECURESTORAGE_CONFIG_DIR " "$dir/fake/literal" \
    "the replacement should clear the login variables that would outrank the folder's login"
  [ "$(journal_field "$dir" rl40 to_account)" = work ] || fail "the journal should record the kept subscription"
  pass "fm-control relaunch: a worker on a named Claude subscription keeps it, because its conversations live there"
}

test_relaunch_moves_the_claude_subscription_only_when_asked() {
  local dir out rc
  dir=$(new_case acctmove rl41)
  add_account_task "$dir" rl41 work
  name_account "$dir" spare
  out=$(run_control "$dir" rl41 relaunch --account spare --note "move login"); rc=$?
  expect_code 0 "$rc" "a relaunch onto another subscription should succeed"$'\n'"$out"
  [ "$(meta_field "$dir" rl41 account)" = spare ] || fail "--account should move the worker to the named subscription"
  [ "$(meta_field "$dir" rl41 account_dir)" = "$dir/logins/spare" ] || fail "the record should name the new login folder"
  [ "$(journal_field "$dir" rl41 from_account)" = work ] || fail "the journal should record the origin subscription"
  [ "$(journal_field "$dir" rl41 to_account)" = spare ] || fail "the journal should record the target subscription"

  printf 'claude' > "$dir/fake/command"
  : > "$dir/fake/literal"
  out=$(run_control "$dir" rl41 relaunch --account default --note "back to firstmate's login"); rc=$?
  expect_code 0 "$rc" "a relaunch back onto firstmate's own login should succeed"$'\n'"$out"
  if grep -q '^account' "$dir/home/state/rl41.meta"; then
    fail "--account default should leave no subscription in the record"$'\n'"$(cat "$dir/home/state/rl41.meta")"
  fi
  assert_not_contains "$(cat "$dir/fake/literal")" "logins/" "the replacement should no longer run under a subscription folder"
  assert_not_contains "$(cat "$dir/fake/literal")" "CLAUDE_CODE_OAUTH_TOKEN" "firstmate's own login must keep its inherited login variables"
  pass "fm-control relaunch: --account moves a worker to another subscription and --account default back to firstmate's own"
}

test_harness_switch_leaves_the_claude_subscription_behind() {
  local dir out rc
  dir=$(new_case acctswitch rl42)
  add_account_task "$dir" rl42 work
  printf 'codex' > "$dir/fake/becomes"
  out=$(run_control "$dir" rl42 relaunch --harness codex --note "switching runtime"); rc=$?
  expect_code 0 "$rc" "a harness switch off a subscription should succeed"$'\n'"$out"
  if grep -q '^account' "$dir/home/state/rl42.meta"; then
    fail "a move to another harness should leave the Claude subscription behind"
  fi
  assert_not_contains "$(cat "$dir/fake/literal")" "CLAUDE_CONFIG_DIR=" "a codex launch must not carry a Claude login folder"
  pass "fm-control relaunch: a move to another harness leaves the Claude subscription behind"
}

test_relaunch_subscription_refusals_happen_before_the_stop() {
  local dir out rc
  dir=$(new_case acctgone rl43)
  add_account_task "$dir" rl43 work
  rm -rf "$dir/logins/work"
  out=$(run_control "$dir" rl43 relaunch --note "x"); rc=$?
  expect_code 1 "$rc" "a recorded login folder that is gone should refuse"
  assert_contains "$out" "whose folder $dir/logins/work no longer exists" "the refusal should name the missing login folder"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"

  dir=$(new_case acctunknown rl44)
  add_ship_task "$dir" rl44 claude
  name_account "$dir" work
  out=$(run_control "$dir" rl44 relaunch --account nope --note "x"); rc=$?
  expect_code 1 "$rc" "an unknown subscription should refuse"
  assert_contains "$out" "unknown account 'nope'" "the refusal should name the unknown subscription"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused relaunch must send nothing"

  out=$(run_control "$dir" rl44 relaunch --harness codex --account work --note "x"); rc=$?
  expect_code 1 "$rc" "a subscription on another harness should refuse"
  assert_contains "$out" "cannot apply to harness 'codex'" "the refusal should explain the harness limit"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must not stop the agent"

  out=$(run_control "$dir" rl44 exit --account work); rc=$?
  expect_code 1 "$rc" "--account on another verb should refuse"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flag"
  pass "fm-control relaunch: a gone login folder, an unknown subscription, or a non-claude target refuses before the agent is touched"
}

test_spawn_relaunch_keeps_the_recorded_claude_subscription() {
  local dir out
  dir=$(new_case acctspawn rl45)
  add_account_task "$dir" rl45 work
  printf 'zsh' > "$dir/fake/command"
  out=$(run_spawn "$dir" rl45 --relaunch)
  assert_contains "$out" "spawned rl45 harness=claude" "the launch should report the recorded harness"
  assert_contains "$out" " account=work" "the launch should report the kept subscription"
  [ "$(meta_field "$dir" rl45 account_dir)" = "$dir/logins/work" ] \
    || fail "fm-spawn --relaunch without --account must keep the recorded login folder"
  assert_grep "CLAUDE_CONFIG_DIR='$dir/logins/work' " "$dir/fake/literal" "the replacement should run under the recorded login folder"
  pass "fm-spawn --relaunch: with no explicit --account it keeps the task's recorded subscription"
}

test_secondmate_never_runs_on_a_claude_subscription() {
  local dir home out rc before
  dir=$(new_case smacct sm9)
  home="$dir/home"
  mkdir -p "$home/config"
  printf 'claude\n' > "$home/config/secondmate-harness"
  mkdir -p "$home/data/sm9"
  printf '# secondmate brief\n' > "$home/data/sm9/brief.md"
  name_account "$dir" work
  fm_git_worktree "$dir/proj" "$dir/smhome" sm-branch
  mkdir -p "$dir/smhome/state" "$dir/smhome/data" "$dir/smhome/bin"
  printf 'sm9\n' > "$dir/smhome/.fm-secondmate-home"
  printf '# agents\n' > "$dir/smhome/AGENTS.md"
  {
    echo "window=fmses:fm-sm9"
    echo "endpoint_task_id=sm9"
    echo "worktree=$dir/smhome"
    echo "project=$dir/smhome"
    echo "harness=claude"
    echo "kind=secondmate"
    echo "mode=secondmate"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    echo "home=$dir/smhome"
  } > "$home/state/sm9.meta"
  printf '%s\n' "fm-sm9" > "$dir/fake/windows"
  printf '%s' "$dir/smhome" > "$dir/fake/cwd"

  # A direct relaunch learns the secondmate kind only from the record.
  printf 'zsh' > "$dir/fake/command"
  before=$(cksum < "$home/state/sm9.meta")
  out=$(run_spawn "$dir" sm9 --relaunch --account work); rc=$?
  expect_code 1 "$rc" "fm-spawn --relaunch --account on a secondmate record should refuse"$'\n'"$out"
  assert_contains "$out" "--account applies only to crewmates and scouts; secondmate sm9 runs on firstmate's own login" \
    "the refusal should name the secondmate limit"
  [ -z "$(cat "$dir/fake/literal")" ] || fail "a refused secondmate relaunch must launch nothing: $(cat "$dir/fake/literal")"
  [ "$(cksum < "$home/state/sm9.meta")" = "$before" ] || fail "a refused secondmate relaunch must leave its record unchanged"

  printf 'claude' > "$dir/fake/command"
  out=$(run_control "$dir" sm9 relaunch --account default); rc=$?
  expect_code 1 "$rc" "fm-control relaunch --account on a secondmate should refuse"$'\n'"$out"
  assert_contains "$out" "--account applies only to crewmates and scouts" "the refusal should name the secondmate limit"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused secondmate relaunch must not stop the agent"

  # A secondmate record naming a subscription keeps none: the replacement runs
  # on firstmate's own login and the record drops the subscription.
  printf 'account=work\naccount_dir=%s\n' "$dir/logins/work" >> "$home/state/sm9.meta"
  out=$(run_control "$dir" sm9 relaunch); rc=$?
  expect_code 0 "$rc" "a secondmate relaunch should succeed"$'\n'"$out"
  assert_not_contains "$out" "account=" "a secondmate relaunch must not report a subscription"
  if grep -q '^account' "$home/state/sm9.meta"; then
    fail "a secondmate relaunch must leave no subscription in the record"$'\n'"$(cat "$home/state/sm9.meta")"
  fi
  assert_not_contains "$(cat "$dir/fake/literal")" "logins/work" "a secondmate must never launch under a subscription folder"
  [ "$(journal_field "$dir" sm9 to_account)" = default ] || fail "the journal should record firstmate's own login as the target"
  pass "a secondmate refuses --account on a direct or controlled relaunch, and a relaunch keeps no subscription for it"
}

test_same_harness_relaunch_keeps_identity_and_reuses_the_endpoint
test_relaunch_does_not_repeat_the_lookout_review_notice
test_claude_relaunch_keeps_task_name_and_agent_view_off
test_relaunch_preserves_durable_task_metadata
test_relaunch_serializes_concurrent_durable_metadata_publication
test_disabled_relaunch_clears_prior_trace_context
test_relaunch_appends_the_progress_note_to_the_instructions
test_relaunch_requires_a_note_for_a_ship_task
test_relaunch_drops_what_firstmate_was_last_shown
test_harness_switch_moves_the_record_and_clears_prior_wiring
test_harness_switch_does_not_carry_the_old_profile_axes
test_harness_switch_resolves_a_prefixed_recorded_harness
test_prefixed_recorded_harness_requires_explicit_replacement
test_same_harness_relaunch_keeps_the_profile_axes
test_explicit_model_wins_over_the_recorded_one
test_relaunch_onto_an_unverified_harness_is_refused
test_prior_harness_turnend_registry_entry_is_cleared
test_wiring_removal_failure_refuses_before_replacement_arm
test_turnend_auth_paths_are_owned_by_the_control_adapter
test_secondmate_relaunch_picks_up_the_configured_harness_pin
test_secondmate_relaunch_ignores_invalid_configured_effort_before_stop
test_secondmate_relaunch_onto_a_crewmate_only_adapter_refuses_before_stop
test_explicit_secondmate_harness_ignores_configured_profile_axes
test_ship_relaunch_ignores_the_crew_harness_config
test_spawn_relaunch_without_a_harness_reuses_the_recorded_one
test_prefixed_prior_harness_wiring_is_still_retired
test_muse_session_binding_is_retired_on_a_harness_switch
test_cursor_session_binding_is_retired_on_a_harness_switch
test_missing_worktree_refuses_before_stopping_anything
test_missing_instructions_refuse_before_stopping_anything
test_relaunch_refuses_an_unowned_slot_before_stopping_anything
test_checkpoint_refusal_leaves_the_record_byte_identical
test_relaunch_refuses_unlaunchable_instructions_before_stopping_anything
test_checkpoint_refuses_uninspectable_head_and_status
test_launch_failure_keeps_the_prior_record_and_reports_it
test_prepublication_failure_keeps_concurrent_durable_metadata
test_post_publication_launch_failure_keeps_the_new_record
test_stop_transport_failure_reconciles_a_dead_agent
test_complete_journal_failure_rolls_back_from_durable_phase
test_prepublication_abort_retires_replacement_wiring_and_busy_state
test_journal_records_the_checkpoint_it_proved
test_secondmate_relaunch_checkpoints_child_work_and_spares_the_charter
test_secondmate_relaunch_refuses_an_unmarked_home
test_secondmate_checkpoint_refuses_unreadable_child_state
test_concurrent_relaunch_is_refused
test_direct_spawn_relaunch_participates_in_the_lifecycle_lock
test_promotion_participates_in_the_lifecycle_lock_before_metadata_resolution
test_spawn_relaunch_refuses_a_live_agent
test_spawn_relaunch_refuses_contradicting_flags
test_spawn_relaunch_refuses_an_unrecorded_task
test_spawn_relaunch_refuses_a_pane_outside_the_worktree
test_spawn_relaunch_refuses_a_re_leased_slot
test_spawn_relaunch_refuses_an_unproven_record
test_relaunch_keeps_the_pr_merge_poll_armed
test_no_record_published_during_relaunch_unarms_the_pr_merge_poll
test_relaunch_of_a_task_without_a_pr_arms_no_merge_poll
test_failed_pr_poll_rearm_refuses_before_the_agent_is_stopped
test_relaunch_keeps_the_recorded_claude_subscription
test_relaunch_moves_the_claude_subscription_only_when_asked
test_harness_switch_leaves_the_claude_subscription_behind
test_relaunch_subscription_refusals_happen_before_the_stop
test_spawn_relaunch_keeps_the_recorded_claude_subscription
test_secondmate_never_runs_on_a_claude_subscription
