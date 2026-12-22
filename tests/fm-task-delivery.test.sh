#!/usr/bin/env bash
# Behavior tests for the explicit per-task delivery contract (AGENTS.md section 7)
# across bin/fm-spawn.sh, bin/fm-promote.sh, and bin/fm-project-mode.sh.
#
# A ship task's delivery mode and yolo posture are firstmate's decision at intake,
# so the tools refuse to guess: the spawn and a scout promotion require both flags,
# validate them against a closed set, and the spawn additionally refuses to launch
# when the brief it is about to hand the worker records a different mode. Scout
# spawns carry no delivery posture at all. The registry keeps only the captain's
# standing posture, for the mechanical consumers and for one advisory notice.
#
# Every spawn case here stops before any endpoint exists: the delivery checks run
# ahead of backend creation, and a fake `tmux` that exits non-zero backstops the
# cases that are meant to get past them, so no window or worktree is ever created.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SPAWN="$ROOT/bin/fm-spawn.sh"
PROMOTE="$ROOT/bin/fm-promote.sh"
PROJECT_MODE="$ROOT/bin/fm-project-mode.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-delivery)

# A home with one registered project, one project directory, and a fake tmux that
# refuses, so a spawn that clears the delivery checks still creates nothing.
# Echoes "<home>|<project-dir>|<fakebin>".
make_home() {  # <name> [<registry-line>...]
  local name=$1 home projects fakebin
  shift
  home="$TMP_ROOT/$name/home"
  projects="$TMP_ROOT/$name/projects"
  fakebin="$TMP_ROOT/$name/bin"
  mkdir -p "$home/data" "$home/state" "$home/config" "$projects/proj" "$fakebin"
  printf '#!/bin/sh\nexit 1\n' > "$fakebin/tmux"
  chmod +x "$fakebin/tmux"
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$@" > "$home/data/projects.md"
  fi
  printf '%s\n' "$home|$projects/proj|$fakebin"
}

write_brief() {  # <home> <id> [<recorded-mode>]
  local home=$1 id=$2 mode=${3:-}
  mkdir -p "$home/data/$id"
  {
    printf 'You are a crewmate.\n\n# Definition of done\n'
    [ -z "$mode" ] || printf 'Delivery contract: mode=%s\n' "$mode"
  } > "$home/data/$id/brief.md"
}

run_spawn() {  # <home> <fakebin> <spawn-args...>
  local home=$1 fakebin=$2
  shift 2
  FM_ROOT_OVERRIDE='' FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_PROJECTS_OVERRIDE="$TMP_ROOT/projects-unused" FM_CONFIG_OVERRIDE="$home/config" \
    FM_SPAWN_NO_GUARD=1 FM_BACKEND=tmux PATH="$fakebin:$PATH" \
    "$SPAWN" "$@" 2>&1
}

# A ship spawn must stop when its delivery contract was never decided or cannot be
# a task mode, and must leave no task metadata behind when it does.
test_ship_spawn_requires_a_valid_delivery_contract() {
  local rec home proj fakebin label flags expect out status n=0
  rec=$(make_home required)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  while IFS='|' read -r label flags expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    write_brief "$home" "delivery-required-$n" no-mistakes
    # shellcheck disable=SC2086  # flags is an intentional word-split arg list
    out=$(run_spawn "$home" "$fakebin" "delivery-required-$n" "$proj" claude $flags)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/state/delivery-required-$n.meta" "$label: refused spawn wrote task metadata"
  done <<'ROWS'
missing both flags||ship spawns require --mode
missing --yolo|--mode no-mistakes|ship spawns require --yolo
missing --mode|--yolo off|ship spawns require --mode
unknown mode|--mode nope --yolo off|must be one of no-mistakes, direct-PR, local-only
unknown yolo|--mode no-mistakes --yolo maybe|--yolo must be on or off
conditional policy as a task mode|--mode no-mistakes-prod-only --yolo off|classify this task's surface
ROWS
  pass "fm-spawn: a ship spawn requires a valid explicit mode and yolo before anything is created"
}

# A scout has no merge to govern and a secondmate's posture is fixed, so the flags
# are refused rather than accepted and quietly ignored.
test_scout_and_secondmate_refuse_delivery_flags() {
  local rec home proj fakebin out status
  rec=$(make_home refused)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  write_brief "$home" delivery-scout-a1

  out=$(run_spawn "$home" "$fakebin" delivery-scout-a1 "$proj" claude --scout --mode direct-PR)
  status=$?
  [ "$status" -ne 0 ] || fail "a scout spawn carrying --mode should exit non-zero"
  assert_contains "$out" "--mode applies only to ship spawns" "scout spawn did not refuse --mode"

  out=$(run_spawn "$home" "$fakebin" delivery-scout-a1 "$proj" claude --scout --yolo on)
  status=$?
  [ "$status" -ne 0 ] || fail "a scout spawn carrying --yolo should exit non-zero"
  assert_contains "$out" "--yolo applies only to ship spawns" "scout spawn did not refuse --yolo"

  out=$(run_spawn "$home" "$fakebin" delivery-sm-a2 "$home" --secondmate --mode no-mistakes --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a secondmate spawn carrying delivery flags should exit non-zero"
  assert_contains "$out" "applies only to ship spawns" "secondmate spawn did not refuse the delivery flags"
  pass "fm-spawn: scout and secondmate spawns refuse ship delivery flags"
}

test_crew_brief_launch_gate() {
  local home proj fakebin brief out
  IFS='|' read -r home proj fakebin < <(make_home launch)
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" fresh proj --scout >/dev/null || fail "scaffold scout"
  brief="$home/data/fresh/brief.md"
  out=$(run_spawn "$home" "$fakebin" fresh "$proj" claude --scout)
  assert_contains "$out" "unfilled" "a failed replacement reached dispatch"
  out=$(run_spawn "$home" "$fakebin" fresh "$proj" claude --scout --redispatch)
  assert_contains "$out" "unfilled" "a deliberate redispatch launched an unfilled request"
  awk '/^{TASK}$/ {print "  "; next} {print} /Firstmate.s interpretation/ {print "Investigate this theory."}' "$brief" > "$TMP_ROOT/empty"
  cp "$TMP_ROOT/empty" "$brief"
  out=$(run_spawn "$home" "$fakebin" fresh "$proj" claude --scout)
  assert_contains "$out" "empty request" "coordinator notes hid a blank request"
  assert_absent "$home/state/fresh.meta" "unfilled scout was published"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ship proj --mode no-mistakes >/dev/null || fail "scaffold ship"
  brief="$home/data/ship/brief.md"
  sed 's/{TASK}/Fix the display./g' "$brief" > "$TMP_ROOT/filled"
  cp "$TMP_ROOT/filled" "$brief"
  out=$(run_spawn "$home" "$fakebin" ship "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "delivery mismatch" "a filled brief did not reach delivery preflight"
  sed '/^## Firstmate.s interpretation/d' "$TMP_ROOT/filled" > "$brief"
  out=$(run_spawn "$home" "$fakebin" ship "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "missing" "a new brief can drop the separation"
  cp "$TMP_ROOT/filled" "$brief"
  if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" ship proj --mode no-mistakes >/dev/null 2>&1; then
    fail "scaffold overwrote an existing brief"
  fi
  cmp -s "$TMP_ROOT/filled" "$brief" || fail "collision changed saved instructions"
  out=$(run_spawn "$home" "$fakebin" ship "$proj" claude --mode no-mistakes --yolo off)
  assert_contains "$out" "stale brief" "dispatch continued after a scaffold collision"
  out=$(run_spawn "$home" "$fakebin" ship "$proj" claude --mode direct-PR --yolo off --redispatch)
  assert_contains "$out" "delivery mismatch" "a deliberate redispatch of saved instructions was refused"
  out=$(run_spawn "$home" "$fakebin" ship --relaunch --redispatch)
  assert_contains "$out" "--redispatch applies only to a fresh ship or scout spawn" "redispatch was accepted on a relaunch"
  out=$(run_spawn "$home" "$fakebin" "ship=$proj" --harness claude --mode direct-PR --yolo off --redispatch)
  assert_contains "$out" "--redispatch is single-task only" "a batch carried the deliberate redispatch"
  assert_not_contains "$out" "delivery mismatch" "a batch pair passed the fresh-launch check through redispatch"

  local args
  for args in "" "--mode no-mistakes --yolo on" "--mode --scout" "--mode no-mistakes --stack" "--mode direct-PR --ci-absent tests"; do
    rm -rf "$home/data/early"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" early proj --mode no-mistakes >/dev/null || fail "scaffold early"
    brief="$home/data/early/brief.md"
    sed 's/{TASK}/Fix the display./' "$brief" > "$TMP_ROOT/early"
    cp "$TMP_ROOT/early" "$brief"
    out=$(run_spawn "$home" "$fakebin" early "$proj" claude --mode direct-PR --yolo off)
    assert_contains "$out" "delivery mismatch" "a filled fresh brief did not reach delivery preflight"
    # shellcheck disable=SC2086 # Each case is a list of separate flags.
    if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" early proj $args >/dev/null 2>&1; then
      fail "an overwrite attempt with '$args' succeeded"
    fi
    cmp -s "$TMP_ROOT/early" "$brief" || fail "a failed overwrite with '$args' changed saved instructions"
    out=$(run_spawn "$home" "$fakebin" early "$proj" claude --mode direct-PR --yolo off)
    assert_contains "$out" "stale brief" "a failed overwrite with '$args' left the old brief launchable"
  done

  write_brief "$home" legacy
  brief="$home/data/legacy/brief.md"
  printf '# Task\nRestore the view.\n\n# Herdr lifecycle declaration - NOT ENABLED\nOld warning mentions {TASK}.\n' > "$brief"
  printf '%s\n' '- [x] legacy-other - unrelated' > "$home/data/done-archive.md"
  out=$(run_spawn "$home" "$fakebin" legacy "$proj" claude --mode local-only --yolo off)
  assert_contains "$out" "records no delivery contract" "the old warning invalidated a filled legacy task"
  printf '%s\n' '- [x] legacy - previously completed' >> "$home/data/done-archive.md"
  out=$(run_spawn "$home" "$fakebin" legacy "$proj" claude --scout)
  assert_contains "$out" "stale brief" "an archived task was silently dispatched again"
  rm "$home/data/done-archive.md"
  printf '# Task\n \n# Setup\nRun this.\n' > "$brief"
  out=$(run_spawn "$home" "$fakebin" legacy "$proj" claude --scout)
  assert_contains "$out" "empty request" "legacy setup counted as a request"
  : > "$brief"
  out=$(run_spawn "$home" "$fakebin" legacy "$proj" claude --scout)
  assert_contains "$out" "empty" "an empty file reached dispatch"
  pass "fm-spawn: require a fresh, filled request or a deliberate redispatch while accepting saved briefs"
}

# The brief is what the worker actually follows, so a spawn whose explicit mode
# disagrees with the brief's recorded contract must refuse instead of launching a
# worker whose instructions contradict the recorded task delivery.
test_spawn_refuses_a_brief_mode_mismatch() {
  local rec home proj fakebin out status
  rec=$(make_home agreement)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  write_brief "$home" delivery-mismatch-b1 no-mistakes
  out=$(run_spawn "$home" "$fakebin" delivery-mismatch-b1 "$proj" claude --mode direct-PR --yolo off)
  status=$?
  [ "$status" -ne 0 ] || fail "a brief/spawn mode mismatch should exit non-zero"
  assert_contains "$out" "delivery mismatch for delivery-mismatch-b1" "mismatch refusal did not name the task"
  assert_contains "$out" "the brief says mode=no-mistakes but this spawn passed --mode direct-PR" \
    "mismatch refusal did not show both sides of the disagreement"
  assert_absent "$home/state/delivery-mismatch-b1.meta" "mismatched spawn wrote task metadata"

  # The agreeing case clears the check and only fails later, at the refusing tmux.
  write_brief "$home" delivery-agree-b2 direct-PR
  out=$(run_spawn "$home" "$fakebin" delivery-agree-b2 "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "delivery mismatch" "an agreeing mode was reported as a mismatch"

  # A stacked-chain brief's contract line still names its mode first.
  write_brief "$home" delivery-stack-b4 "direct-PR stack=native"
  out=$(run_spawn "$home" "$fakebin" delivery-stack-b4 "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "delivery mismatch" "a stacked-chain brief was reported as a mismatch"
  out=$(run_spawn "$home" "$fakebin" delivery-stack-b4 "$proj" claude --mode no-mistakes --yolo off)
  assert_contains "$out" "the brief says mode=direct-PR but this spawn passed --mode no-mistakes" \
    "a stacked-chain brief's mode was not read from its contract line"

  # A brief scaffolded before the contract line existed warns once and continues.
  write_brief "$home" delivery-legacy-b3
  out=$(run_spawn "$home" "$fakebin" delivery-legacy-b3 "$proj" claude --mode local-only --yolo off)
  assert_contains "$out" "records no delivery contract line" "a legacy brief did not warn about its missing contract"
  assert_not_contains "$out" "delivery mismatch" "a legacy brief was treated as a mismatch"
  pass "fm-spawn: the brief's recorded mode and the spawn's explicit mode must agree"
}

# The registry is the captain's standing posture, so dropping below its rigor is
# allowed but never silent, while matching or exceeding it stays quiet. An
# unregistered project resolves to the same no-mistakes standing default
# (AGENTS.md section 7), so a downgrade there is announced too. A conditional
# policy is excluded because both of its legs are legitimate classifications.
test_spawn_notices_a_rigor_downgrade_against_the_registry() {
  local rec home proj fakebin out label mode registry expect registered n=0
  while IFS='|' read -r label registry mode expect registered; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    rec=$(make_home "deviation-$n" "$registry")
    IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
    write_brief "$home" "delivery-dev-$n" "$mode"
    out=$(run_spawn "$home" "$fakebin" "delivery-dev-$n" "$proj" claude --mode "$mode" --yolo off)
    case "$expect" in
      notice)
        assert_contains "$out" "less rigor than the captain's standing posture" \
          "$label: no deviation notice for a rigor downgrade"
        assert_contains "$out" "the standing posture for proj is $registered" \
          "$label: notice did not name the standing posture it compared against" ;;
      quiet)
        assert_not_contains "$out" "less rigor than the captain's standing posture" \
          "$label: printed a deviation notice that is not a downgrade" ;;
    esac
  done <<'ROWS'
no-mistakes project shipped direct-PR|- proj [no-mistakes] - fixture (added 2026-01-01)|direct-PR|notice|no-mistakes
no-mistakes project shipped local-only|- proj [no-mistakes] - fixture (added 2026-01-01)|local-only|notice|no-mistakes
no-mistakes project shipped no-mistakes|- proj [no-mistakes] - fixture (added 2026-01-01)|no-mistakes|quiet|no-mistakes
local-only project shipped no-mistakes|- proj [local-only] - fixture (added 2026-01-01)|no-mistakes|quiet|local-only
conditional policy shipped direct-PR|- proj [no-mistakes-prod-only] - fixture (added 2026-01-01)|direct-PR|quiet|no-mistakes-prod-only
unregistered project resolves to the no-mistakes standing default|- other [no-mistakes] - fixture (added 2026-01-01)|direct-PR|notice|no-mistakes
ROWS
  pass "fm-spawn: a rigor downgrade against the registered posture is announced, never blocked"
}

# The captain's +lookout-review opt-in reaches the worker only through its brief, so
# a single-PR direct-PR brief without the review step on such a project is announced,
# never blocked. A brief that carries the step, a stack (which cannot), another mode,
# and a project without the flag stay quiet.
test_spawn_notices_a_missing_lookout_review() {
  local rec home proj fakebin out label mode registry contract expect n=0
  while IFS='|' read -r label registry mode contract expect; do
    [ -n "$label" ] || continue
    n=$((n + 1))
    rec=$(make_home "lookout-$n" "$registry")
    IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
    write_brief "$home" "delivery-lookout-$n" "$contract"
    out=$(run_spawn "$home" "$fakebin" "delivery-lookout-$n" "$proj" claude --mode "$mode" --yolo on)
    case "$expect" in
      notice)
        assert_contains "$out" "delivery-lookout-$n ships direct-PR on proj, which the captain registered +lookout-review, but its brief has no Lookout review step" \
          "$label: no notice for a direct-PR brief without the review step" ;;
      quiet)
        assert_not_contains "$out" "registered +lookout-review" "$label: printed a Lookout review notice it should not" ;;
    esac
  done <<'ROWS'
flagged project, brief without the step|- proj [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)|direct-PR|direct-PR|notice
flagged project, brief with the step|- proj [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)|direct-PR|direct-PR review=lookout|quiet
flagged project, stacked chain|- proj [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)|direct-PR|direct-PR stack=native|quiet
flagged project shipped no-mistakes|- proj [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)|no-mistakes|no-mistakes|quiet
unflagged project|- proj [direct-PR +yolo] - fixture (added 2026-01-01)|direct-PR|direct-PR|quiet
ROWS
  pass "fm-spawn: a direct-PR brief without the Lookout review on a +lookout-review project is announced, never blocked"
}

# A scout's deliverable is a report, so it records no delivery posture at all;
# teardown already treats an absent mode as the most protective one.
test_scout_records_no_delivery_posture() {
  local rec home proj fakebin out
  rec=$(make_home scout-meta "- proj [direct-PR] - fixture (added 2026-01-01)")
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  write_brief "$home" delivery-scoutmeta-c1
  out=$(run_spawn "$home" "$fakebin" delivery-scoutmeta-c1 "$proj" claude --scout)
  assert_not_contains "$out" "less rigor" "a scout spawn consulted the registered delivery posture"
  assert_not_contains "$out" "delivery mismatch" "a scout spawn checked a delivery contract it does not carry"
  pass "fm-spawn: a scout spawn resolves no delivery posture from the registry"
}

# Promotion is where a scout's ship contract is finally decided, so it requires the
# same explicit values and writes them into the task's durable record.
test_promote_requires_and_records_the_delivery_contract() {
  local home meta out status
  home="$TMP_ROOT/promote/home"
  mkdir -p "$home/state"
  meta="$home/state/promote-d1.meta"

  write_scout_meta() {
    printf 'window=fm-promote-d1\nkind=scout\nworktree=/tmp/wt\n' > "$meta"
  }

  write_scout_meta
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d1 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "promotion without --mode should exit non-zero"
  assert_contains "$out" "promotion requires --mode" "promote refusal did not name the missing mode"
  assert_grep 'kind=scout' "$meta" "refused promotion still changed the task record"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d1 --mode direct-PR 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "promotion without --yolo should exit non-zero"
  assert_contains "$out" "promotion requires --yolo" "promote refusal did not name the missing approval posture"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d1 --mode no-mistakes-prod-only --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "promotion on a conditional policy should exit non-zero"
  assert_contains "$out" "classify this task's surface" "promote did not refuse the conditional policy as a task mode"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d1 --mode direct-PR --yolo on 2>&1)
  status=$?
  expect_code 0 "$status" "a promotion carrying both flags should succeed"
  assert_grep 'kind=ship' "$meta" "promotion did not restore ship teardown protection"
  assert_grep 'mode=direct-PR' "$meta" "promotion did not record the decided delivery mode"
  assert_grep 'yolo=on' "$meta" "promotion did not record the decided approval posture"
  assert_contains "$out" "ship instructions for mode=direct-PR" "promotion hint did not carry the decided mode"
  assert_contains "$out" "create branch fm/promote-d1; search open PRs and remote branches for work by others on the same problem (needs-decision on an overlap, never a competing PR); implement; repeat that search just before delivering;" \
    "promotion hint did not carry the colleague check a ship brief has"
  [ "$(grep -c '^mode=' "$meta")" = 1 ] || fail "promotion left more than one mode= line in the task record"
  pass "fm-promote: promotion requires the delivery contract and records it exactly once"
}

# A promoted scout has no ship brief, so a PR-based promotion must point the worker
# at the command that prints the PR Decisions section, and that command must work.
test_promote_hint_carries_the_pr_decisions_section() {
  local home meta out cmd printed
  home="$TMP_ROOT/promote-decisions/home"
  mkdir -p "$home/state"
  meta="$home/state/promote-d2.meta"

  printf 'window=fm-promote-d2\nkind=scout\nworktree=/tmp/wt\n' > "$meta"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d2 --mode no-mistakes --yolo off 2>&1) \
    || fail "a no-mistakes promotion should succeed: $out"
  cmd="$ROOT/bin/fm-brief.sh --pr-decisions --mode no-mistakes"
  assert_contains "$out" "repeat that search just before delivering; give the PR body the Decisions section that $cmd prints;" \
    "a PR-based promotion hint did not point the worker at the PR Decisions section"
  # shellcheck disable=SC2086 # The hint's command is run exactly as the worker would.
  printed=$($cmd 2>&1) || fail "the command the promotion hint names should print: $printed"
  assert_contains "$printed" "# Decisions in your PR" "the promotion hint's command did not print the Decisions section"
  assert_contains "$printed" "Before reporting the PR ready" "the promotion hint's command printed another mode's delivery step"
  assert_contains "$out" "fm-brief.sh --validation-step" "a promoted scout missed the validation handoff"
  printed=$("$ROOT/bin/fm-brief.sh" --validation-step --ci-absent 'run local tests') || fail "promotion handoff"
  assert_contains "$printed" "ready for validation" "a promoted scout missed the intermediate stop"
  assert_contains "$printed" "CI absent, skipped" "a promoted scout cannot report absent CI"

  printf 'window=fm-promote-d2\nkind=scout\nworktree=/tmp/wt\n' > "$meta"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d2 --mode local-only --yolo off 2>&1) \
    || fail "a local-only promotion should succeed: $out"
  assert_not_contains "$out" "Decisions" "a local-only promotion opens no PR, so its hint must not ask for a Decisions section"
  assert_contains "$out" "repeat that search just before delivering; report done>" "a local-only promotion hint lost its delivery steps"
  pass "fm-promote: a PR-based promotion points the worker at the PR Decisions section"
}

# A promoted scout has no ship brief either, so a --lookout-review promotion points
# the worker at the command that prints the review step, which must work, and the
# flag is refused outside direct-PR before the task record changes.
test_promote_hint_carries_the_lookout_review_step() {
  local home meta out status cmd printed
  home="$TMP_ROOT/promote-lookout/home"
  mkdir -p "$home/state"
  meta="$home/state/promote-d3.meta"

  printf 'window=fm-promote-d3\nkind=scout\nworktree=/tmp/wt\n' > "$meta"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d3 --mode no-mistakes --yolo on --lookout-review 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a no-mistakes promotion with --lookout-review should exit non-zero"
  assert_contains "$out" "--lookout-review requires --mode direct-PR" "promote did not explain the --lookout-review refusal"
  assert_grep 'kind=scout' "$meta" "a refused --lookout-review promotion still changed the task record"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d3 --mode direct-PR --yolo on --lookout-review 2>&1) \
    || fail "a direct-PR promotion with --lookout-review should succeed: $out"
  cmd="$ROOT/bin/fm-brief.sh --lookout-review-step"
  assert_contains "$out" "once the PR is open, run the Lookout review that $cmd prints, whose last step is your done line; report done>" \
    "a --lookout-review promotion hint did not point the worker at the review step"
  # shellcheck disable=SC2086 # The hint's command is run exactly as the worker would.
  printed=$($cmd 2>&1) || fail "the command the promotion hint names should print: $printed"
  assert_contains "$printed" "# Lookout review before handoff" "the promotion hint's command did not print the review step"

  printf 'window=fm-promote-d3\nkind=scout\nworktree=/tmp/wt\n' > "$meta"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$PROMOTE" promote-d3 --mode direct-PR --yolo on 2>&1) \
    || fail "a direct-PR promotion without --lookout-review should succeed: $out"
  assert_not_contains "$out" "Lookout review" "a promotion without --lookout-review asked for the review step"
  pass "fm-promote: a --lookout-review promotion points the worker at the review step, only in direct-PR"
}

# The registry parser survives for the mechanical consumers only. It accepts the
# conditional policy, maps it to its most rigorous leg for them, and exposes the
# raw annotation for the one caller that must tell a policy from a flat mode.
test_project_mode_maps_the_conditional_policy() {
  local home out err
  home="$TMP_ROOT/project-mode/home"
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- prodproj [no-mistakes-prod-only] - fixture (added 2026-01-01)
- yoloproj [no-mistakes-prod-only +yolo] - fixture (added 2026-01-01)
- flatproj [direct-PR] - fixture (added 2026-01-01)
- typoproj [no-mistakez] - fixture (added 2026-01-01)
EOF
  out=$(FM_HOME="$home" "$PROJECT_MODE" prodproj 2>/dev/null)
  [ "$out" = "no-mistakes off" ] || fail "conditional policy did not map to its most rigorous leg (got '$out')"
  err=$(FM_HOME="$home" "$PROJECT_MODE" prodproj 2>&1 >/dev/null)
  [ -z "$err" ] || fail "a registered conditional policy still warned as unknown: $err"

  out=$(FM_HOME="$home" "$PROJECT_MODE" yoloproj 2>/dev/null)
  [ "$out" = "no-mistakes on" ] || fail "conditional policy dropped its +yolo posture (got '$out')"

  out=$(FM_HOME="$home" "$PROJECT_MODE" --raw prodproj 2>/dev/null)
  [ "$out" = "no-mistakes-prod-only off" ] || fail "--raw did not expose the registered annotation (got '$out')"

  out=$(FM_HOME="$home" "$PROJECT_MODE" --raw flatproj 2>/dev/null)
  [ "$out" = "direct-PR off" ] || fail "--raw altered a flat registered mode (got '$out')"

  out=$(FM_HOME="$home" "$PROJECT_MODE" typoproj 2>/dev/null)
  [ "$out" = "no-mistakes off" ] || fail "a typo'd mode no longer falls back to the most rigorous default"
  err=$(FM_HOME="$home" "$PROJECT_MODE" typoproj 2>&1 >/dev/null)
  assert_contains "$err" "unknown mode" "a typo'd registry mode stopped warning"
  pass "fm-project-mode: the conditional policy is accepted, mapped for mechanical callers, and readable raw"
}

# +lookout-review is a posture flag of its own: off unless the line carries it,
# read through --lookout-review, recognized without a warning, and independent of
# the mode and the other flags.
test_project_mode_reads_the_lookout_review_flag() {
  local home out err name expect
  home="$TMP_ROOT/project-mode-lookout/home"
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- reviewed [direct-PR +yolo +lookout-review] - fixture (added 2026-01-01)
- guarded [direct-PR +captain-merge +lookout-review] - fixture (added 2026-01-01)
- plain [direct-PR +yolo] - fixture (added 2026-01-01)
- typo [direct-PR +lookoutreview] - fixture (added 2026-01-01)
EOF
  while IFS='|' read -r name expect; do
    [ -n "$name" ] || continue
    out=$(FM_HOME="$home" "$PROJECT_MODE" "$name" --lookout-review 2>/dev/null)
    [ "$out" = "$expect" ] || fail "$name: --lookout-review printed '$out', expected '$expect'"
  done <<'ROWS'
reviewed|on
guarded|on
plain|off
typo|off
unregistered|off
ROWS
  out=$(FM_HOME="$home" "$PROJECT_MODE" reviewed 2>/dev/null)
  [ "$out" = "direct-PR on" ] || fail "+lookout-review changed the mode answer (got '$out')"
  out=$(FM_HOME="$home" "$PROJECT_MODE" guarded --merge-policy 2>/dev/null)
  [ "$out" = captain ] || fail "+lookout-review hid the +captain-merge policy (got '$out')"
  err=$(FM_HOME="$home" "$PROJECT_MODE" reviewed --lookout-review 2>&1 >/dev/null)
  [ -z "$err" ] || fail "+lookout-review was reported as an unrecognized flag: $err"
  err=$(FM_HOME="$home" "$PROJECT_MODE" typo --lookout-review 2>&1 >/dev/null)
  assert_contains "$err" "unrecognized posture flag(s) \"+lookoutreview\"" "a typo'd +lookout-review went unreported"
  out=$(FM_HOME="$home" "$PROJECT_MODE" reviewed --nope 2>&1)
  assert_contains "$out" "usage: fm-project-mode.sh" "an unknown query was not refused"
  pass "fm-project-mode: +lookout-review is an independent posture flag read through --lookout-review"
}

test_ship_spawn_requires_a_valid_delivery_contract
test_scout_and_secondmate_refuse_delivery_flags
test_crew_brief_launch_gate
test_spawn_refuses_a_brief_mode_mismatch
test_spawn_notices_a_rigor_downgrade_against_the_registry
test_spawn_notices_a_missing_lookout_review
test_scout_records_no_delivery_posture
test_promote_requires_and_records_the_delivery_contract
test_promote_hint_carries_the_pr_decisions_section
test_promote_hint_carries_the_lookout_review_step
test_project_mode_maps_the_conditional_policy
test_project_mode_reads_the_lookout_review_flag
echo "# all fm-task-delivery tests passed"
