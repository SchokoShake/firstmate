#!/usr/bin/env bash
# Behavior tests for bin/fm-brief.sh.
#
# Regression coverage for the heredoc-in-command-substitution parse bug (issues
# #166, #958, #1069). Building a variable with `VAR=$(cat <<EOF ... EOF)` is
# unsafe on Bash 3.2 (macOS /bin/bash): the lexer scans for the matching `)` of
# the command substitution textually and tracks quote state through the heredoc
# body, so a single apostrophe, unbalanced quote, or unbalanced paren anywhere
# in that body breaks parsing of the *entire rest of the script* - `bash -n`
# fails, not just the generated brief. The DOD and Herdr-section builders now
# use `IFS= read -r -d '' VAR <<EOF || true` instead, which removes the `$(...)`
# wrapper and eliminates the whole defect class regardless of future prose.
# test_no_heredoc_in_command_substitution guards that structure directly.
# Ambient `bash -n` here is Bash 5 and cannot see the bug, so the real
# cross-version enforcement lives in the macos-stock-bash CI job.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief)
BRIEF_HOME="$TMP_ROOT/home"
mkdir -p "$BRIEF_HOME/data"

# The script itself must always parse under the ambient bash. That is Bash 5 in
# CI and locally, where the issue #958/#1069 parser bug does not fire, so this
# is a weak guard on its own; test_no_heredoc_in_command_substitution and the
# macos-stock-bash CI job carry the real cross-version enforcement.
test_script_parses() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-brief.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-brief.sh must parse cleanly (got: $out)"
  [ -z "$out" ] || fail "bash -n bin/fm-brief.sh emitted unexpected output: $out"
  pass "fm-brief.sh: bash -n succeeds"
}

# Structural class guard (issues #166, #958, #1069): never build a variable by
# wrapping a heredoc in a command substitution (`VAR=$(cat <<EOF ... EOF)`).
# That construct is what breaks Bash 3.2 parsing, and pinning one historical
# apostrophe phrase (as the old test did) missed the #945 reintroduction. This
# guards the *shape* directly against the whole file, so any future DOD or
# section builder that reintroduces the class fails here regardless of prose.
test_no_heredoc_in_command_substitution() {
  local unsafe safe
  unsafe="$TMP_ROOT/heredoc-in-substitution.sh"
  safe="$TMP_ROOT/plain-heredoc.sh"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'value=$(' '  cat <<EOF' 'body' 'EOF' ')' > "$unsafe"
  # shellcheck disable=SC2016 # Literal shell fixtures must remain unexpanded.
  printf '%s\n' 'cat <<EOF' '$(' '  cat <<INNER' 'INNER' ')' 'EOF' > "$safe"
  if no_heredoc_in_command_substitution "$unsafe"; then
    fail "structural guard accepted a multiline heredoc nested in a command substitution"
  fi
  no_heredoc_in_command_substitution "$safe" \
    || fail "structural guard treated heredoc body prose as shell structure"
  no_heredoc_in_command_substitution "$ROOT/bin/fm-brief.sh" \
    || fail "fm-brief.sh wraps a heredoc in a command substitution (breaks Bash 3.2 parsing)"
  pass "fm-brief.sh: no heredoc is nested inside a command substitution (Bash 3.2 parse-safe)"
}

no_heredoc_in_command_substitution() {
  perl - "$1" <<'PERL'
use strict;
use warnings;

my $path = shift;
open my $source, '<', $path or die "$path: $!\n";
my @frames;
my @heredocs;
my $quote = '';
my $line_number = 0;

while (my $line = <$source>) {
  $line_number++;
  if (@heredocs) {
    my $candidate = $line;
    $candidate =~ s/\r?\n\z//;
    $candidate =~ s/^\t+// if $heredocs[0]{strip_tabs};
    shift @heredocs if $candidate eq $heredocs[0]{delimiter};
    next;
  }

  my $length = length $line;
  for (my $i = 0; $i < $length; $i++) {
    my $char = substr($line, $i, 1);
    if ($quote eq "'") {
      $quote = '' if $char eq "'";
      next;
    }
    if ($char eq '\\') {
      $i++;
      next;
    }
    if ($quote eq '"' && $char eq '"') {
      $quote = '';
      next;
    }
    if ($char eq "'" && $quote eq '') {
      $quote = "'";
      next;
    }
    if ($char eq '"' && $quote eq '') {
      $quote = '"';
      next;
    }
    if ($char eq '#' && $quote eq '' && ($i == 0 || substr($line, $i - 1, 1) =~ /[\s;|&()]/)) {
      last;
    }
    if ($char eq '$' && substr($line, $i + 1, 1) eq '(') {
      push @frames, { depth => 1, quote => $quote };
      $quote = '';
      $i++;
      next;
    }
    if (@frames && $quote eq '' && $char eq '(') {
      $frames[-1]{depth}++;
      next;
    }
    if (@frames && $quote eq '' && $char eq ')') {
      $frames[-1]{depth}--;
      if ($frames[-1]{depth} == 0) {
        my $frame = pop @frames;
        $quote = $frame->{quote};
      }
      next;
    }
    next unless $quote eq '' && $char eq '<' && substr($line, $i + 1, 1) eq '<';
    if (@frames) {
      print STDERR "$path:$line_number\n";
      exit 1;
    }

    my $j = $i + 2;
    my $strip_tabs = substr($line, $j, 1) eq '-';
    $j++ if $strip_tabs;
    $j++ while substr($line, $j, 1) =~ /[ \t]/;
    my $delimiter = '';
    my $delimiter_quote = '';
    for (; $j < $length; $j++) {
      my $token = substr($line, $j, 1);
      if ($delimiter_quote) {
        if ($token eq $delimiter_quote) {
          $delimiter_quote = '';
        } elsif ($token eq '\\' && $delimiter_quote eq '"') {
          $j++;
          $delimiter .= substr($line, $j, 1);
        } else {
          $delimiter .= $token;
        }
        next;
      }
      if ($token eq "'" || $token eq '"') {
        $delimiter_quote = $token;
        next;
      }
      if ($token eq '\\') {
        $j++;
        $delimiter .= substr($line, $j, 1);
        next;
      }
      last if $token =~ /[\s;|&()<>]/;
      $delimiter .= $token;
    }
    push @heredocs, { delimiter => $delimiter, strip_tabs => $strip_tabs };
    $i = $j - 1;
  }
}

exit 0;
PERL
}

test_help_includes_entire_header() {
  local help
  help=$("$ROOT/bin/fm-brief.sh" --help)
  assert_contains "$help" "Refuses to overwrite an existing brief" "fm-brief.sh --help omitted its header terminator"
  pass "fm-brief.sh: --help renders the complete header"
}

# Registry with one project per delivery mode. fm-brief.sh no longer reads it -
# the ship mode arrives as an explicit flag - so this fixture exists to prove the
# scaffold ignores the registered posture (test_ship_mode_is_explicit_not_registry).
write_registry() {
  local home=$1
  mkdir -p "$home/data"
  cat > "$home/data/projects.md" <<'EOF'
- direct-proj [direct-PR] - fixture for direct-PR mode (added 2026-07-01)
- local-proj [local-only] - fixture for local-only mode (added 2026-07-01)
EOF
}

# fm-brief.sh must exit 0 and produce a brief with no unreplaced shell
# metacharacter corruption for every ship delivery mode. This also guards
# against any *new* unescaped apostrophe or unbalanced quote later added to
# one of these DOD blocks, since a broken heredoc corrupts or empties the
# generated brief content, not just the script's own syntax.
test_ship_modes_generate_clean_briefs() {
  local home id mode brief status
  home="$TMP_ROOT/ship-home"
  write_registry "$home"

  for id_mode in "brief-nomistakes-a1:no-mistakes" "brief-directpr-a2:direct-PR" "brief-localonly-a3:local-only"; do
    id=${id_mode%%:*}
    mode=${id_mode##*:}
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode "$mode" >/dev/null 2>&1; status=$?
    expect_code 0 "$status" "fm-brief.sh $id --mode $mode should exit 0"
    brief="$home/data/$id/brief.md"
    assert_present "$brief" "$id: brief was not scaffolded"
    assert_grep "# Definition of done" "$brief" "$id: brief missing Definition of done section"
    grep -qx "Delivery contract: mode=$mode" "$brief" \
      || fail "$id: brief did not record its machine-readable delivery contract line"
    check_task_sections "$brief"
    assert_grep "mid-task \`working:\` line (including setup complete) is nonterminal" "$brief" \
      "$id: brief missing nonterminal working:/setup-complete gate protection"
    assert_no_grep "EOF" "$brief" "$id: brief leaked a heredoc EOF marker (unterminated heredoc)"
  done
  pass "fm-brief.sh: no-mistakes/direct-PR/local-only briefs generate cleanly"
}

check_task_sections() {
  local brief=$1
  [ "$(grep -oF '{TASK}' "$brief" | wc -l)" -eq 1 ] || fail "a global fill must insert the request exactly once"
  awk '/^## Captain.s request and accepted behaviour$/ {c=NR}
       $0 == "{TASK}" {t=NR}
       /^## Firstmate.s interpretation$/ {f=NR}
       END {exit !(c && c<t && t<f)}' "$brief" || fail "the request slot must be separate from firstmate's interpretation"
  assert_grep "challenge it with a reason" "$brief" "the worker cannot tell which reading is open to challenge"
}

# A ship task's delivery mode is firstmate's per-task decision, so a missing or
# unusable value must stop the scaffold instead of silently defaulting. The
# no-mistakes-prod-only row is the conditional registry policy: it is never a task
# mode, and its refusal must say to classify the task's surface first.
test_ship_mode_is_required_and_closed_set() {
  local home id out status label flag expect
  home="$TMP_ROOT/mode-required-home"
  mkdir -p "$home/data"
  id=0
  while IFS='|' read -r label flag expect; do
    [ -n "$label" ] || continue
    id=$((id + 1))
    # shellcheck disable=SC2086  # flag is an intentional word-split arg list (may be empty)
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "brief-required-$id" some-proj $flag 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain the contract"
    assert_absent "$home/data/brief-required-$id/brief.md" "$label: refused scaffold still wrote a brief"
  done <<'ROWS'
missing --mode||ship briefs require --mode
empty --mode value|--mode|requires a value
unknown mode value|--mode nope|must be one of no-mistakes, direct-PR, local-only
conditional policy is not a task mode|--mode no-mistakes-prod-only|classify this task's surface
ROWS
  pass "fm-brief.sh: ship --mode is required and closed-set validated"
}

# The registry is the captain's standing posture, not this task's answer: the
# scaffold must follow the explicit flag even when the project is registered
# with a different mode, and must not consult the registry at all.
test_ship_mode_is_explicit_not_registry() {
  local home brief
  home="$TMP_ROOT/explicit-over-registry-home"
  write_registry "$home"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a5 direct-proj --mode no-mistakes >/dev/null 2>&1 \
    || fail "explicit no-mistakes brief on a direct-PR project should scaffold"
  brief="$home/data/brief-explicit-a5/brief.md"
  grep -qx "Delivery contract: mode=no-mistakes" "$brief" \
    || fail "registered direct-PR posture overrode the explicit --mode"
  assert_grep "Firstmate will then instruct you to run /no-mistakes" "$brief" \
    "explicit no-mistakes brief did not render the pipeline definition of done"

  # An unregistered project is not a blocker either, because nothing is looked up.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-explicit-a6 never-registered --mode local-only >/dev/null 2>&1 \
    || fail "unregistered project should still scaffold from the explicit mode"
  grep -qx "Delivery contract: mode=local-only" "$home/data/brief-explicit-a6/brief.md" \
    || fail "unregistered project did not honour the explicit --mode"
  pass "fm-brief.sh: the explicit ship mode wins over the registered posture"
}

# yolo is firstmate's approval authority and never reaches the worker, and a scout
# or charter carries no delivery contract. Each must refuse rather than accept and
# discard the flag, which would look recorded but change nothing.
test_delivery_flags_are_refused_where_they_do_not_apply() {
  local home out status label args expect
  home="$TMP_ROOT/refused-flags-home"
  mkdir -p "$home/data"
  while IFS='|' read -r label args expect; do
    [ -n "$label" ] || continue
    # shellcheck disable=SC2086  # args is an intentional word-split arg list
    out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "$label: expected a non-zero exit"
    assert_contains "$out" "$expect" "$label: refusal did not explain why"
  done <<'ROWS'
yolo on a ship brief|brief-refused-b1 some-proj --mode direct-PR --yolo on|--yolo is not a brief input
yolo=value form on a ship brief|brief-refused-b2 some-proj --mode direct-PR --yolo=off|--yolo is not a brief input
mode on a scout brief|brief-refused-b3 some-proj --scout --mode direct-PR|--mode applies only to ship briefs
mode on a secondmate charter|brief-refused-b4 --secondmate --no-projects --mode no-mistakes|--mode applies only to ship briefs
stack on a no-mistakes ship brief|brief-refused-b5 some-proj --mode no-mistakes --stack|--stack requires --mode direct-PR
stack on a local-only ship brief|brief-refused-b6 some-proj --mode local-only --stack|--stack requires --mode direct-PR
stack on a scout brief|brief-refused-b7 some-proj --scout --stack|--stack applies only to ship briefs
stack on a secondmate charter|brief-refused-b8 --secondmate --no-projects --stack|--stack applies only to ship briefs
lookout review on a no-mistakes ship brief|brief-refused-b9 some-proj --mode no-mistakes --lookout-review|--lookout-review requires --mode direct-PR
lookout review on a local-only ship brief|brief-refused-b10 some-proj --mode local-only --lookout-review|--lookout-review requires --mode direct-PR
lookout review on a stack|brief-refused-b11 some-proj --mode direct-PR --stack --lookout-review|--lookout-review cannot be combined with --stack
lookout review on a scout brief|brief-refused-b12 some-proj --scout --lookout-review|--lookout-review applies only to ship briefs
lookout review on a secondmate charter|brief-refused-b13 --secondmate --no-projects --lookout-review|--lookout-review applies only to ship briefs
lookout review step with a task|--lookout-review-step brief-refused-b14 some-proj|--lookout-review-step takes no other argument
lookout review step with a mode|--lookout-review-step --mode direct-PR|--lookout-review-step takes no other argument
pr decisions with lookout review|--pr-decisions --mode direct-PR --lookout-review|--pr-decisions takes only --mode and --stack
ROWS
  for id in brief-refused-b5 brief-refused-b6 brief-refused-b7 brief-refused-b8 brief-refused-b9 brief-refused-b10 \
    brief-refused-b11 brief-refused-b12 brief-refused-b13 brief-refused-b14; do
    assert_absent "$home/data/$id/brief.md" "$id: a refused scaffold still wrote a brief"
  done
  pass "fm-brief.sh: --yolo, scout/secondmate --mode, and --stack or --lookout-review outside direct-PR ship briefs are refused"
}

# Every ship variant must have the worker look for a colleague's PR or branch on the
# same problem twice - right after setup and again just before its PR (local-only:
# before reporting ready) - and stop with needs-decision on a real overlap rather
# than open a competing PR. The scout scaffold ships nothing, so it carries no check.
test_ship_briefs_check_colleagues_work() {
  local home variant id brief when note
  home="$TMP_ROOT/peer-home"
  write_registry "$home"
  for variant in no-mistakes direct-PR stack local-only; do
    id="brief-peer-${variant,,}"
    case "$variant" in
      stack) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR --stack >/dev/null 2>&1 ;;
      *) FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode "$variant" >/dev/null 2>&1 ;;
    esac || fail "$variant brief should scaffold"
    brief="$home/data/$id/brief.md"
    case "$variant" in
      no-mistakes) when="again just before you start /no-mistakes, which opens your PR" ;;
      direct-PR) when="again just before you open your PR" ;;
      stack) when="again just before you run \`gh stack submit\` or \`gh stack link\` for the first time" ;;
      local-only) when="again just before you report the branch ready" ;;
    esac
    [ "$(grep -cx "# Colleagues' work" "$brief")" = 1 ] || fail "$variant brief must carry the colleagues'-work section exactly once"
    assert_grep "Right after setup, and $when, search the project's open PRs and remote branches" "$brief" \
      "$variant brief does not time the colleague check at setup and just before its PR"
    assert_grep "excluding your own branch" "$brief" "$variant brief would match the worker's own branch"
    assert_grep "\`gh-axi pr list --state open\`" "$brief" "$variant brief lost the open-PR search example"
    assert_grep "\`git ls-remote --heads origin\`" "$brief" "$variant brief lost the remote-branch search example"
    assert_grep "append \`needs-decision: {that PR's URL or branch} overlaps: {how}\` instead of continuing or opening a competing PR" "$brief" \
      "$variant brief does not stop on a colleague's overlapping work"
    case "$variant" in
      local-only) note="name it in your \`done:\` line as a possible conflict" ;;
      no-mistakes) note="name it as a possible conflict in a comment on your PR once /no-mistakes opens it" ;;
      *) note="mention it in your PR body as a possible conflict" ;;
    esac
    if [ "$variant" = local-only ]; then
      assert_grep "If the project has no remote, skip this check." "$brief" "local-only brief has no no-remote escape"
    else
      assert_no_grep "If the project has no remote" "$brief" "$variant brief opens a PR, so a remote always exists"
    fi
    assert_grep "An unrelated PR that only touches the same files is not a reason to stop; $note" "$brief" \
      "$variant brief treats a same-files PR as a stop or drops the conflict note"
    # The section sits between Rules and Project memory, not inside the rewritable Setup.
    awk '/^# Rules$/ {r=NR} /^# Colleagues/ {c=NR} /^# Project memory$/ {m=NR} END {exit !(r && r < c && c < m)}' "$brief" \
      || fail "$variant brief misplaced the colleagues'-work section"
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-peer-scout direct-proj --scout >/dev/null 2>&1 || fail "scout brief should scaffold"
  assert_no_grep "# Colleagues' work" "$home/data/brief-peer-scout/brief.md" "scout brief ships nothing, so it needs no colleague check"
  pass "fm-brief.sh: every ship variant checks colleagues' open PRs and branches before and during"
}

# Dependent work that ships as a chain gets the stacked-chain variant: its done
# gate is a native GitHub stack proven by bin/fm-stack-check.sh, never chained
# bases, and its contract line is what bin/fm-pr-check.sh reads to refuse a
# single-PR record.
test_stack_brief_requires_a_proven_native_stack() {
  local home id brief plain out
  home="$TMP_ROOT/stack-home"
  mkdir -p "$home/data"
  id="brief-stack-c1"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR --stack 2>&1) \
    || fail "a direct-PR --stack brief should scaffold: $out"
  assert_contains "$out" "(ship, mode=direct-PR, native stack; replace {TASK})" \
    "the scaffold did not report the stacked-chain variant"
  brief="$home/data/$id/brief.md"
  grep -qx "Delivery contract: mode=direct-PR stack=native" "$brief" \
    || fail "a stack brief did not record its machine-readable stacked-chain contract line"
  assert_grep "PRs whose bases merely point at each other are NOT a stack" "$brief" \
    "a stack brief did not rule out chained bases"
  assert_grep "Do NOT run /no-mistakes" "$brief" "a stack brief did not keep the worker off the trunk-only pipeline"
  assert_grep "\`gh stack link <bottom> ... <top>\`" "$brief" "a stack brief did not say how to adopt existing PRs"
  assert_grep "Keep those PR numbers" "$brief" "a stack brief did not require keeping adopted PR numbers"
  assert_grep "\`gh stack init --base <trunk> fm/$id\`" "$brief" "a stack brief did not say how to start new work"
  assert_grep "\`gh stack submit --auto\`" "$brief" "a stack brief did not say how to create the stack"
  assert_grep "put the exact commands and their results in that layer's PR body" "$brief" \
    "a stack brief did not require local checks in every PR body"
  assert_grep "\`$ROOT/bin/fm-stack-check.sh <bottom-pr-url> ... <top-pr-url>\` must exit 0" "$brief" \
    "a stack brief did not gate done on the stack checker"
  assert_grep "\`done: {the one line fm-stack-check.sh printed}\`" "$brief" \
    "a stack brief's done line does not carry the checker's proof"
  assert_grep "never fall back to chained bases" "$brief" "a stack brief allowed a chained-base fallback"
  assert_grep "Never merge a PR, and never run \`gh stack merge\`" "$brief" \
    "a stack brief did not forbid merging the stack"
  assert_grep "The captain merges the stack; firstmate never merges a stacked PR" "$brief" \
    "a stack brief did not leave merging the stack to the captain"
  assert_grep "Verify isolation before anything else" "$brief" "a stack brief lost the worktree-isolation assertion"
  assert_grep "{TASK}" "$brief" "a stack brief lost the {TASK} placeholder"
  assert_no_grep "done: PR {url}" "$brief" "a stack brief kept the single-PR done line"
  assert_no_grep "EOF" "$brief" "a stack brief leaked a heredoc EOF marker"

  plain="$home/data/brief-stack-plain-c2/brief.md"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-stack-plain-c2 some-proj --mode direct-PR >/dev/null 2>&1 \
    || fail "a plain direct-PR brief should still scaffold"
  grep -qx "Delivery contract: mode=direct-PR" "$plain" || fail "a plain direct-PR brief changed its contract line"
  assert_no_grep "fm-stack-check.sh" "$plain" "a plain direct-PR brief picked up the stack gate"
  pass "fm-brief.sh: the --stack variant gates done on a proven native GitHub stack"
}

test_pr_based_ships_attach_worker_screenshots() {
  local home mode id brief line
  home="$TMP_ROOT/screenshots-home"
  write_registry "$home"
  line="gh pr comment <PR url> --body-file <md> --attach <file>..."
  for mode in no-mistakes direct-PR direct-PR-stack local-only; do
    id="brief-shots-${mode,,}"
    if [ "$mode" = direct-PR-stack ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR --stack >/dev/null 2>&1 \
        || fail "$mode brief should scaffold"
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode "$mode" >/dev/null 2>&1 \
        || fail "$mode brief should scaffold"
    fi
    brief="$home/data/$id/brief.md"
    if [ "$mode" = local-only ]; then
      assert_no_grep "$line" "$brief" "local-only brief opens no PR, so it must not ask for a screenshot comment"
      continue
    fi
    [ "$(grep -cF -- "$line" "$brief")" = 1 ] || fail "$mode brief must carry the screenshot comment line exactly once"
    assert_grep "gh >= 2.99; plain gh, not gh-axi" "$brief" "$mode brief lost the gh floor and gh-axi exception"
    assert_grep "Never commit them into the branch and never cite their local paths." "$brief" \
      "$mode brief lost the no-commit, no-local-path rule"
  done
  pass "fm-brief.sh: PR-based ships post worker screenshots as one attachment comment"
}

# PR review tooling parses a `## Decisions` section in the PR body, so every
# PR-based ship variant must hand its worker that exact Markdown shape once, with
# the mode-specific way it reaches the body; local-only and scouts open no PR.
# `--pr-decisions` must print the very section a brief of that mode carries,
# since it is how a promoted scout gets the same instruction.
test_pr_based_ships_carry_the_decisions_section() {
  local home variant id brief section printed where expected before_count args
  local -a mode_args
  home="$TMP_ROOT/decisions-home"
  write_registry "$home"
  expected="$TMP_ROOT/decisions-expected.md"
  # The exact block PR review tooling parses; any drift here breaks that parser.
  cat > "$expected" <<'EOF'
```markdown
## Decisions

- **<the decision as a plain statement>**
  - Chose: <what this PR does, one sentence>
  - Instead of: <the real alternative a competent engineer could have taken>
  - Because: <the reason>
```
EOF
  for variant in no-mistakes direct-PR stack; do
    id="brief-decisions-${variant,,}"
    case "$variant" in
      stack) mode_args=(--mode direct-PR --stack) ;;
      *) mode_args=(--mode "$variant") ;;
    esac
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj "${mode_args[@]}" >/dev/null 2>&1 \
      || fail "$variant brief should scaffold"
    brief="$home/data/$id/brief.md"
    [ "$(grep -cx '# Decisions in your PR' "$brief")" = 1 ] || fail "$variant brief must carry the Decisions section exactly once"
    awk '/^# Project memory$/ {m=NR} /^# Decisions in your PR$/ {d=NR} /^# Definition of done$/ {o=NR} END {exit !(m && m < d && d < o)}' "$brief" \
      || fail "$variant brief misplaced the Decisions section"
    section="$TMP_ROOT/decisions-$variant-section.md"
    awk '/^# Decisions in your PR$/ {f=1} /^# Definition of done$/ {f=0} f' "$brief" > "$section"
    awk '/^```markdown$/ {f=1} f {print} f && /^```$/ {exit}' "$section" | diff -u "$expected" - >/dev/null \
      || fail "$variant brief's fallback Decisions block drifted from the shape PR review tooling parses"
    assert_grep "Lookout's decision skill owns what counts as a decision, the exact \`## Decisions\` shape, and how to word each one" "$section" \
      "$variant brief does not defer the decision rules to Lookout's skill"
    assert_grep "Claude workers invoke it as \`lookout:record-decisions\`" "$section" "$variant brief does not name the skill for Claude workers"
    assert_grep "any worker can read it with \`gh api repos/SchokoShake/lookout/contents/skills/record-decisions/SKILL.md -H 'Accept: application/vnd.github.raw'\` (plain gh, not gh-axi)" "$section" \
      "$variant brief gives other runtimes no way to read the skill"
    assert_grep "Only if neither works, use this bare shape" "$section" "$variant brief lost the fallback shape"
    case "$variant" in
      no-mistakes) where="Before reporting the PR ready, read the body with \`gh pr view <PR url> --json body --template '{{.body}}' > <file>\`" ;;
      direct-PR) where="Put the section in the body you open the PR with." ;;
      stack) where="Every layer's PR body carries its own section, for that layer's decisions." ;;
    esac
    assert_grep "$where" "$section" "$variant brief does not say how the section reaches its PR body"

    printed=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --pr-decisions "${mode_args[@]}" 2>&1) \
      || fail "--pr-decisions ${mode_args[*]} should print: $printed"
    [ "$printed" = "$(cat "$section")" ] \
      || fail "--pr-decisions ${mode_args[*]} does not print the section its brief carries"
  done

  # In no-mistakes mode the pipeline owns the body and --intent is review criteria.
  section="$TMP_ROOT/decisions-no-mistakes-section.md"
  assert_grep "keep the section out of \`--intent\` and add it to the PR yourself" "$section" \
    "no-mistakes brief would let the worker's decisions become review criteria"
  assert_grep "write it back with \`gh pr edit <PR url> --body-file <file>\`; use plain gh for both, because gh-axi escapes the body." "$section" \
    "no-mistakes brief does not say how to write the section into the live PR body"
  assert_grep "Change nothing else in the body" "$section" "no-mistakes brief would let the body edit drop the attestation"
  assert_grep "A later pipeline run rewrites the body, so check the section after every later run and restore it if it is gone." "$section" \
    "no-mistakes brief does not survive a later body rewrite"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-decisions-local direct-proj --mode local-only >/dev/null 2>&1 || fail "local-only brief should scaffold"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-decisions-scout direct-proj --scout >/dev/null 2>&1 || fail "scout brief should scaffold"
  for brief in "$home/data/brief-decisions-local/brief.md" "$home/data/brief-decisions-scout/brief.md"; do
    assert_no_grep "Decisions" "$brief" "$(basename "$(dirname "$brief")") opens no PR, so it must not carry the Decisions section"
  done

  before_count=$(find "$home/data" | wc -l)
  for args in "--pr-decisions --mode local-only" "--pr-decisions --mode no-mistakes extra-id" \
    "--pr-decisions --scout" "--pr-decisions --mode direct-PR --herdr-lab"; do
    # shellcheck disable=SC2086 # Deliberate word splitting of the fixture arguments.
    if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" $args >/dev/null 2>&1; then
      fail "fm-brief.sh $args should refuse"
    fi
  done
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --pr-decisions --mode direct-PR >/dev/null 2>&1 || fail "--pr-decisions should print"
  [ "$(find "$home/data" | wc -l)" = "$before_count" ] || fail "--pr-decisions wrote to the data dir"
  pass "fm-brief.sh: every PR-based ship variant carries the PR Decisions section once, and --pr-decisions prints it"
}

# A project the captain registered +lookout-review has its direct-PR worker run one
# bounded Lookout review on its own PR before handover. The step must stay one run,
# leave nothing running, add to the worker's own checks rather than replace them, and
# never hold the PR back when Lookout is missing or fails. Every other brief keeps
# its bytes, and --lookout-review-step prints the same section for a promoted scout.
test_lookout_review_brief_adds_one_bounded_self_review() {
  local home id brief plain section out printed before_count args
  home="$TMP_ROOT/lookout-review-home"
  mkdir -p "$home/data"
  id="brief-lookout-l1"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode direct-PR --lookout-review 2>&1) \
    || fail "a direct-PR --lookout-review brief should scaffold: $out"
  assert_contains "$out" "(ship, mode=direct-PR, Lookout review; replace {TASK})" \
    "the scaffold did not report the Lookout review variant"
  brief="$home/data/$id/brief.md"
  grep -qx "Delivery contract: mode=direct-PR review=lookout" "$brief" \
    || fail "a Lookout review brief did not record its machine-readable contract line"
  [ "$(grep -cx '# Lookout review before handoff' "$brief")" = 1 ] \
    || fail "a Lookout review brief must carry the review section exactly once"
  awk '/^# Decisions in your PR$/ {d=NR} /^# Lookout review before handoff$/ {l=NR} /^# Definition of done$/ {o=NR} END {exit !(d && d < l && l < o)}' "$brief" \
    || fail "the review section must sit between the Decisions section and the definition of done"
  section="$TMP_ROOT/lookout-review-section.md"
  awk '/^# Lookout review before handoff$/ {f=1} /^# Definition of done$/ {f=0} f' "$brief" | sed '$d' > "$section"

  assert_grep "Run it once the PR is open and your own tests and lint pass; it adds to them and never replaces them." "$section" \
    "the review step could replace the worker's own tests and lint"
  assert_grep "\`lookout inline-review --help\` must exit 0" "$section" "the step does not check the command exists first"
  assert_grep "do not install or update anything: go to step 5 with \`not run ({why})\`" "$section" \
    "a missing Lookout must be reported, not installed"
  assert_grep "Run it exactly once, from this worktree, as a background command: \`lookout inline-review <owner>/<repo>#<n> --out <dir>\`" "$section" \
    "the step does not run the inline review once from the worktree"
  assert_grep "where \`<dir>\` is \`/tmp/fm-$id/lookout\`, a new directory outside this worktree" "$section" \
    "the run's output could land inside the worktree and be committed"
  assert_grep "any other exit, or no \`result.json\`, means it failed: go to step 5 with \`failed ({why})\`" "$section" \
    "a failed run is not reported"
  assert_grep "Leave nothing running" "$section" "the step could leave a run behind"
  assert_grep "fix each one whose \`call\` is \`accepted\`, unless you can show it is wrong" "$section" \
    "the step does not have the worker fix the accepted findings"
  assert_grep "answer each one you do not fix with one line saying why, all in one PR comment" "$section" \
    "a finding the worker does not fix is not answered in the PR"
  assert_grep "a fix that would change what this task asked for is never yours to make" "$section" \
    "a review finding could expand the task"
  assert_grep "leave its \`decisions\` and \`set_aside\` alone" "$section" \
    "the worker could act on decisions that are the captain's to judge"
  assert_grep "Rerun your own tests and lint, then commit and push the fixes" "$section" \
    "fixes are not retested and pushed"
  assert_grep "if a fix changed a decision, make the PR's \`## Decisions\` section match" "$section" \
    "a fix could leave the PR's Decisions section describing code it no longer follows"
  assert_grep "Never run the review a second time: one run per handoff" "$section" "the step is not bounded to one run"
  assert_grep "\`Lookout review: {n} findings, {f} fixed, {a} answered\`" "$section" \
    "the PR body does not get the run's result line"
  assert_grep "as a paragraph of its own just above its \`## Decisions\` section" "$section" \
    "the result line could be folded into the Decisions list review tooling parses"
  assert_grep "\`Lookout review: not run ({why})\` or \`Lookout review: failed ({why})\`" "$section" \
    "the PR body does not say when the review did not run"
  assert_grep "Then append \`done: PR {url} lookout: {that line without its \"Lookout review: \" prefix}\`" "$section" \
    "the done line does not carry the review result"
  assert_grep "A review that did not run or failed never holds the PR back" "$section" \
    "a missing or failed review could block the handoff"
  assert_grep "then run the Lookout review above, and append the \`done: PR {url} lookout: ...\` line its last step gives you" "$brief" \
    "the definition of done does not route through the review step"
  assert_no_grep "then append \`done: PR {url}\` to the status file and stop." "$brief" \
    "a Lookout review brief kept the plain done line that skips the review"
  assert_grep "Verify isolation before anything else" "$brief" "a Lookout review brief lost the worktree-isolation assertion"
  assert_no_grep "EOF" "$brief" "a Lookout review brief leaked a heredoc EOF marker"

  printed=$("$ROOT/bin/fm-brief.sh" --lookout-review-step 2>&1) || fail "--lookout-review-step should print: $printed"
  [ "$printed" = "$(sed "s|/tmp/fm-$id/|/tmp/fm-<task-id>/|" "$section")" ] \
    || fail "--lookout-review-step does not print the section the brief carries, but for its task id"

  for args in "--mode direct-PR" "--mode direct-PR --stack" "--mode no-mistakes" "--mode local-only" "--scout"; do
    plain="$home/data/brief-lookout-plain/brief.md"
    # shellcheck disable=SC2086 # Deliberate word splitting of the fixture arguments.
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" brief-lookout-plain some-proj $args >/dev/null 2>&1 \
      || fail "a brief without --lookout-review should scaffold ($args)"
    assert_no_grep "lookout inline-review" "$plain" "a brief without --lookout-review carries the review step ($args)"
    assert_no_grep "review=lookout" "$plain" "a brief without --lookout-review records the review contract ($args)"
    rm -rf "$home/data/brief-lookout-plain"
  done

  before_count=$(find "$home/data" | wc -l)
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --lookout-review-step >/dev/null 2>&1 || fail "--lookout-review-step should print"
  [ "$(find "$home/data" | wc -l)" = "$before_count" ] || fail "--lookout-review-step wrote to the data dir"
  pass "fm-brief.sh: --lookout-review adds one bounded, non-blocking Lookout self-review to a direct-PR brief"
}

test_faster_paths_use_configured_authority_without_stacked_review() {
  local home id brief
  home="$TMP_ROOT/configured-authority-home"
  write_registry "$home"
  id="brief-direct-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority decides whether to merge the PR; firstmate relays the outcome." "$brief" \
    "direct-PR brief lost configured merge authority"
  assert_no_grep "The captain reviews and merges the PR" "$brief" \
    "direct-PR brief hard-coded captain-only authority"
  id="brief-local-authority-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" local-proj --mode local-only >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path." "$brief" \
    "local-only brief lost configured merge authority and guarded landing"
  assert_no_grep "The captain approves the ready branch" "$brief" \
    "local-only brief hard-coded captain-only authority"
  assert_no_grep "Firstmate then reviews your branch diff" "$brief" \
    "local-only brief retained a personal review stacked on the selected delivery path"
  assert_no_grep "make \`--intent\` preserve all relevant content from this brief" "$home/data/$id/brief.md" \
    "local-only brief must not include the no-mistakes --intent contract"
  id="brief-direct-intent-a4"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" direct-proj --mode direct-PR >/dev/null 2>&1
  assert_no_grep "make \`--intent\` preserve all relevant content from this brief" "$home/data/$id/brief.md" \
    "direct-PR brief must not include the no-mistakes --intent contract"
  pass "fm-brief.sh: faster paths use configured authority without stacked review"
}

test_validation_handoff() {
  local home="$TMP_ROOT/handoff" brief evidence='Run the full local test suite on main'
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" checked proj --mode no-mistakes >/dev/null || fail "CI brief"
  brief="$home/data/checked/brief.md"
  assert_grep "done: implementation committed, ready for validation" "$brief" "missing intermediate handoff"
  assert_no_grep 'done: {summary}' "$brief" "commit still reads as final delivery"
  assert_grep "done: PR {url} checks green" "$brief" "missing positive CI outcome"
  assert_grep "passed {names}, skipped {names}" "$brief" "partial skips could be reported as green"
  assert_grep "Pending, missing or failed required checks block delivery" "$brief" "no guard against missing required checks"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" absent proj --mode no-mistakes --ci-absent "$evidence" >/dev/null || fail "no-CI brief"
  brief="$home/data/absent/brief.md"
  assert_grep "$evidence" "$brief" "missing approved local evidence"
  assert_grep 'done: PR {url} CI absent, skipped' "$brief" "missing no-CI outcome"
  assert_grep 'done: implementation committed, ready for validation' "$brief" "no-CI brief bypasses the handoff"
  assert_no_grep 'green' "$brief" "no-CI brief still calls checks green or waits for green"
  if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" blank proj --mode no-mistakes --ci-absent ' ' >/dev/null 2>&1; then
    fail "CI exception without local evidence"
  fi
  if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" direct proj --mode direct-PR --ci-absent "$evidence" >/dev/null 2>&1; then
    fail "CI exception outside no-mistakes"
  fi
  pass "fm-brief.sh: validation handoff and mutually exclusive PR outcomes"
}

# Pin the specific line the bug lived on: the no-mistakes DOD's no-mistakes
# reference must render as plain prose with no dangling apostrophe artifact.
test_no_mistakes_dod_wording() {
  local home id brief
  home="$TMP_ROOT/wording-home"
  mkdir -p "$home/data"
  id="brief-wording-b1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "no-mistakes itself provides for the mechanics" "$brief" \
    "no-mistakes DOD lost its guidance-reference sentence"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`no-mistakes axi run --help`' "$brief" \
    "no-mistakes DOD must render literal backticks around the help command"
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep '`help`' "$brief" \
    "no-mistakes DOD must render literal backticks around help"
  assert_grep "make \`--intent\` preserve all relevant content from this brief" "$brief" \
    "no-mistakes DOD must require --intent to retain the accepted task contract"
  assert_grep "carrying only each requirement's current accepted form" "$brief" \
    "no-mistakes DOD must replace superseded requirements with their current accepted form"
  assert_grep "retain direct requirements instead of substituting a diff summary" "$brief" \
    "no-mistakes DOD must keep direct requirements and exclude generic scaffold boilerplate from --intent"
  assert_grep "exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific" "$brief" \
    "no-mistakes DOD must exclude non-task-specific scaffold boilerplate from --intent"
  # AGENTS.md section 7 points workers here for these steps and no longer carries them.
  # shellcheck disable=SC2016  # single quotes are deliberate: the backticks must stay literal
  assert_grep 'guarded recovery only when its code is `recover_custody`' "$brief" \
    "no-mistakes DOD lost the superseded-run ownership recovery step"
  assert_grep "validate exactly once against that final head" "$brief" \
    "no-mistakes DOD lost the superseded-run single-validation step"
  # The apostrophe in "firstmate's authority check" is now structurally safe
  # (no `$(...)` wrapper around the heredoc), so it renders verbatim instead of
  # being reworded or escaped away. test_no_heredoc_in_command_substitution
  # guards the structure that makes it safe.
  assert_grep "firstmate's authority check" "$brief" \
    "no-mistakes DOD lost the apostrophe prose that the structural fix makes parse-safe"
  pass "fm-brief.sh: no-mistakes DOD keeps its apostrophe prose, now parse-safe"
}

test_ship_project_memory_wording() {
  local home id brief
  home="$TMP_ROOT/project-memory-home"
  mkdir -p "$home/data"
  id="brief-memory-c1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" some-proj --mode no-mistakes >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "brief was not scaffolded"
  assert_grep "is a short operating file, not a feature description" "$brief" \
    "project-memory contract lost the short-operating-file bar"
  assert_grep "A normal feature change does not touch \`AGENTS.md\`" "$brief" \
    "project-memory contract lost the feature-changes-stay-out rule"
  assert_grep "run \`$ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree as your last step before your final commit" "$brief" \
    "project-memory contract lost the run-the-helper-last step"
  assert_grep "If it refuses, cut before adding" "$brief" \
    "project-memory contract lost the cut-before-adding refusal rule"
  pass "fm-brief.sh: ship project-memory wording carries the AGENTS.md contract"
}

test_herdr_lab_contract_is_explicit_and_complete() {
  local home id brief
  home="$TMP_ROOT/herdr-lab-home"
  mkdir -p "$home/data"
  id="brief-herdr-lab-d1"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_present "$brief" "Herdr lab brief was not scaffolded"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "Herdr lab brief missing its hard safety contract"
  assert_grep "HERDR_LAB_HELPER='$ROOT/bin/fm-herdr-lab.sh'" "$brief" \
    "Herdr lab brief must bind the absolute Firstmate helper path"
  assert_grep "HERDR_LAB_SESSION=\$(\"\$HERDR_LAB_HELPER\" name $id)" "$brief" \
    "Herdr lab brief missing helper-owned session naming"
  assert_grep "\"\$HERDR_LAB_HELPER\" provision \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned provisioning"
  assert_grep "\"\$HERDR_LAB_HELPER\" teardown \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing helper-owned teardown"
  assert_grep "required trailing \`--session \"\$HERDR_LAB_SESSION\"\`" "$brief" \
    "Herdr lab brief missing the per-call trailing session contract"
  assert_grep "direct \`herdr server stop\`" "$brief" \
    "Herdr lab brief missing the forbidden server-global command list"
  assert_grep "\"\$HERDR_LAB_HELPER\" attach \"\$HERDR_LAB_SESSION\"" "$brief" \
    "Herdr lab brief missing the helper-owned full-client attach"
  assert_grep "records the default session's state, running or stopped, before provisioning" "$brief" \
    "Herdr lab brief missing the before tripwire"
  assert_grep "verifies the identical fleet state after teardown" "$brief" \
    "Herdr lab brief missing the after tripwire"
  assert_no_grep "Herdr lifecycle declaration - NOT ENABLED" "$brief" \
    "Herdr lab brief retained the unguarded declaration"
  pass "fm-brief.sh: --herdr-lab emits the complete hard safety contract"
}

test_herdr_lab_contract_quotes_foreign_firstmate_path() {
  local home id brief foreign_root helper
  home="$TMP_ROOT/herdr-lab-foreign-home"
  foreign_root="$TMP_ROOT/firstmate helper's root"
  mkdir -p "$home/data"
  id="brief-herdr-lab-foreign-d2"
  helper=$(printf '%s' "$foreign_root/bin/fm-herdr-lab.sh" | sed "s/'/'\\\\''/g")
  helper="'$helper'"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$foreign_root" "$ROOT/bin/fm-brief.sh" "$id" foreign --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/$id/brief.md"
  assert_grep "HERDR_LAB_HELPER=$helper" "$brief" \
    "Herdr lab brief must shell-quote an absolute Firstmate helper path"
  assert_no_grep "bin/fm-herdr-lab.sh name $id" "$brief" \
    "Herdr lab brief must not invoke a worktree-relative helper"
  pass "fm-brief.sh: --herdr-lab uses its quoted Firstmate-owned helper path"
}

test_herdr_lab_omission_is_loud_for_ship_and_scout() {
  local home id brief
  home="$TMP_ROOT/herdr-gate-home"
  mkdir -p "$home/data"
  for kind in ship scout; do
    id="brief-herdr-gate-$kind"
    if [ "$kind" = scout ]; then
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
    else
      FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
    fi
    brief="$home/data/$id/brief.md"
    check_task_sections "$brief"
    assert_grep "# Herdr lifecycle declaration - NOT ENABLED" "$brief" \
      "$kind brief silently omitted the Herdr declaration"
    assert_grep "regenerate the brief with \`--herdr-lab\` before dispatch" "$brief" \
      "$kind brief missing the fail-visible regeneration instruction"
  done
  printf 'Replace {TASK} here too.\n' > "$home/data/brief-standards.md"
  if FM_HOME="$home" "$ROOT/bin/fm-brief.sh" extra-marker proj --scout >/dev/null 2>&1; then
    fail "standards reintroduced a second fill slot"
  fi
  assert_absent "$home/data/extra-marker/brief.md" "an ambiguous scaffold was written"
  pass "fm-brief.sh: ship and scout scaffolds make omitted Herdr intent fail-visible"
}

test_secondmate_no_projects_charter() {
  local home brief status
  home="$TMP_ROOT/no-projects-home"
  mkdir -p "$home/data"

  # The deliberate --no-projects signal scaffolds a valid project-less charter for
  # a domain whose subject is the firstmate repo itself (no clones needed).
  FM_HOME="$home" FM_SECONDMATE_CHARTER='firstmate self-development' \
    FM_SECONDMATE_SCOPE='firstmate repo work' \
    "$ROOT/bin/fm-brief.sh" fdev --secondmate --no-projects >/dev/null 2>&1; status=$?
  expect_code 0 "$status" "--no-projects secondmate brief should exit 0"
  brief="$home/data/fdev/brief.md"
  assert_present "$brief" "project-less charter was not scaffolded"
  assert_grep "# Project clones" "$brief" "project-less charter dropped the Project clones heading"
  assert_grep "None. This is a project-less domain" "$brief" \
    "project-less charter did not render a sensible no-clones note"
  assert_grep "its crews take pooled worktrees of that repo" "$brief" \
    "project-less charter operating model lost the pooled-worktree note"
  assert_no_grep "The projects above are local clones" "$brief" \
    "project-less charter kept the with-projects operating-model line"
  assert_grep 'working [key=<work-slug>]' "$brief" \
    "secondmate charter did not key material routed-work phases"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter did not close a quietly ended routed-work phase"
  assert_grep 'use the same key on its later' "$brief" \
    "secondmate charter did not supersede working phases with later states"
  if grep -nE '^-[[:space:]]*$' "$brief" >/dev/null; then
    fail "project-less charter left a stray empty project bullet"
  fi

  # Accidental omission (no projects, no signal) still fails loudly, writing nothing.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops --secondmate >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "secondmate brief with no projects and no --no-projects must fail"
  assert_absent "$home/data/oops/brief.md" "loud-failure secondmate brief still wrote a file"

  # --no-projects is mutually exclusive with a project list.
  FM_HOME="$home" FM_SECONDMATE_CHARTER='x' "$ROOT/bin/fm-brief.sh" oops2 --secondmate --no-projects alpha >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects combined with a project list must fail"

  # --no-projects applies only to secondmate charters, never a ship/scout brief.
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" oops3 somerepo --no-projects >/dev/null 2>&1; status=$?
  expect_code 1 "$status" "--no-projects on a ship brief must fail"

  pass "fm-brief.sh: --no-projects scaffolds a project-less charter and guards misuse"
}

test_secondmate_marked_request_reporting_contract() {
  local home brief
  home="$TMP_ROOT/marked-request-reporting-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=paused \
    FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" marked-request-reporting --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/marked-request-reporting/brief.md"

  assert_grep 'A marked request requires one correlated answer after the work' "$brief" \
    "secondmate charter did not require the correlated answer after the work"
  assert_grep 'does not require a separate receipt or start acknowledgement' "$brief" \
    "secondmate charter did not reject a separate receipt/start acknowledgement"
  assert_grep "Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started." "$brief" \
    "secondmate charter did not forbid a generic working acknowledgement"
  assert_no_grep "Give every routed-work phase a stable key: open it with \`working" "$brief" \
    "secondmate charter retained the unconditional working opener"
  assert_grep 'When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above' "$brief" \
    "secondmate charter did not limit keyed phases to reportable material changes"
  assert_grep "If its first reportable event is \`working [key=<work-slug>]: {material phase}\`" "$brief" \
    "secondmate charter lost keyed working syntax for a reportable material phase"
  assert_grep "use the same key on its later \`paused\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event" "$brief" \
    "secondmate charter lost same-key closure for a reportable material phase"
  assert_grep 'resolved [key=<work-slug>]' "$brief" \
    "secondmate charter lost resolved closure for a keyed material phase"

  assert_grep 'include that exact token in your parent status reply' "$brief" \
    "secondmate charter lost correlated parent results"
  assert_grep 'For a terse result, a status line is the whole answer.' "$brief" \
    "secondmate charter lost terse result reporting"
  assert_grep 'append a status line that points to that doc' "$brief" \
    "secondmate charter lost detailed document pointers"
  assert_grep 'Report only true captain-relevant outcomes or a declared external wait' "$brief" \
    "secondmate charter lost declared external waits"
  assert_grep 'a captain decision, a real blocker, a failure, or work ready for review' "$brief" \
    "secondmate charter lost decisions, blockers, failures, or ready outcomes"
  assert_grep 'States: working, needs-decision, blocked, paused, done, failed.' "$brief" \
    "secondmate charter changed the preserved status vocabulary"
  pass "fm-brief.sh: marked requests avoid generic acknowledgements and preserve material reporting"
}

test_secondmate_directory_paths_are_absolute_and_output_is_stable() {
  local root home data_override state_override brief baseline err status
  root="$TMP_ROOT/relative-directory-inputs"
  mkdir -p "$root"
  root=$(cd "$root" && pwd -P)
  home="$root/home"
  data_override="$root/data-override"
  state_override="$root/state-override"
  mkdir -p "$home/data" "$home/state" "$data_override" "$state_override" \
    "$root/cdpath/home/data" "$root/cdpath/home/state" \
    "$root/cdpath/data-override" "$root/cdpath/state-override"

  brief="$home/data/relative-home/brief.md"
  FM_HOME="$home" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-home-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME=home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-home --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_HOME changed charter bytes compared with the same absolute home"
  assert_grep ">> '$home/state/relative-home.status'" "$brief" \
    "relative FM_HOME did not render an absolute secondmate status path"

  brief="$home/data/relative-state/brief.md"
  FM_HOME="$home" FM_STATE_OVERRIDE="$state_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-state-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_STATE_OVERRIDE=state-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-state --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_STATE_OVERRIDE changed charter bytes compared with the same absolute state directory"
  assert_grep ">> '$state_override/relative-state.status'" "$brief" \
    "relative FM_STATE_OVERRIDE did not render an absolute secondmate status path"

  brief="$data_override/relative-data/brief.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$data_override" FM_SECONDMATE_CHARTER=x \
    "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  baseline="$root/absolute-data-charter"
  cp "$brief" "$baseline"
  rm -f "$brief"
  (
    cd "$root" || exit 1
    CDPATH="$root/cdpath" FM_HOME="$home" FM_DATA_OVERRIDE=data-override FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" relative-data --secondmate --no-projects >/dev/null 2>&1
  )
  cmp -s "$baseline" "$brief" \
    || fail "relative FM_DATA_OVERRIDE changed charter bytes compared with the same absolute data directory"
  assert_grep ">> '$home/state/relative-data.status'" "$brief" \
    "relative FM_DATA_OVERRIDE changed the absolute default status path"

  err="$root/unresolved.err"
  (
    cd "$root" || exit 1
    FM_HOME=missing-home FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-home --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_HOME must fail"
  assert_grep "FM_HOME directory cannot be resolved: missing-home" "$err" \
    "unresolved relative FM_HOME did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_STATE_OVERRIDE=missing-state FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-state --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_STATE_OVERRIDE must fail"
  assert_grep "FM_STATE_OVERRIDE directory cannot be resolved: missing-state" "$err" \
    "unresolved relative FM_STATE_OVERRIDE did not fail loudly"

  (
    cd "$root" || exit 1
    FM_HOME="$home" FM_DATA_OVERRIDE=missing-data FM_SECONDMATE_CHARTER=x \
      "$ROOT/bin/fm-brief.sh" unresolved-data --secondmate --no-projects >/dev/null 2>"$err"
  ); status=$?
  expect_code 1 "$status" "an unresolved relative FM_DATA_OVERRIDE must fail"
  assert_grep "FM_DATA_OVERRIDE directory cannot be resolved: missing-data" "$err" \
    "unresolved relative FM_DATA_OVERRIDE did not fail loudly"

  pass "fm-brief.sh: relative directory inputs ignore CDPATH, render stable absolute charter paths, or fail loudly"
}

test_herdr_lab_contract_applies_to_scouts_but_not_secondmates() {
  local home brief status=0
  home="$TMP_ROOT/herdr-kind-home"
  mkdir -p "$home/data"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" herdr-scout firstmate --scout --herdr-lab >/dev/null 2>&1
  brief="$home/data/herdr-scout/brief.md"
  assert_grep "# Herdr isolation - HARD SAFETY CONTRACT" "$brief" \
    "scout --herdr-lab brief missing the contract"

  FM_HOME="$home" FM_SECONDMATE_CHARTER=ops "$ROOT/bin/fm-brief.sh" herdr-secondmate --secondmate firstmate --herdr-lab >/dev/null 2>&1 || status=$?
  expect_code 1 "$status" "secondmate --herdr-lab must be rejected"
  assert_absent "$home/data/herdr-secondmate/brief.md" \
    "rejected secondmate --herdr-lab still wrote a brief"
  pass "fm-brief.sh: Herdr lab contract covers scouts and rejects secondmate misuse"
}

test_pause_verb_override_renders_all_brief_scaffolds() {
  local home kind id brief
  home="$TMP_ROOT/pause-verb-home"
  mkdir -p "$home/data"

  for kind in ship scout secondmate; do
    id="brief-pause-verb-$kind"
    case "$kind" in
      ship)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --mode no-mistakes >/dev/null 2>&1
        ;;
      scout)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" firstmate --scout >/dev/null 2>&1
        ;;
      secondmate)
        FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB=awaiting \
          "$ROOT/bin/fm-brief.sh" "$id" --secondmate --no-projects >/dev/null 2>&1
        ;;
    esac
    brief="$home/data/$id/brief.md"
    assert_grep "States: working, needs-decision, blocked, awaiting, done, failed." "$brief" \
      "$kind brief did not render the configured pause verb in its states list"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_grep 'Use `awaiting: {why}`' "$brief" \
      "$kind brief did not instruct the configured pause status"
    # shellcheck disable=SC2016 # Literal backticks and braces must remain unexpanded.
    assert_no_grep '`paused: {why}`' "$brief" \
      "$kind brief still instructs the default paused status"
    assert_grep 'a blocker or wait clears' "$brief" \
      "$kind brief did not require durable resolution when a blocker clears"
    assert_grep 'even when the answer is what started that work' "$brief" \
      "$kind brief did not warn that an answer-started done/working never closes a decision"
  done
  pass "fm-brief.sh: custom pause verb renders in every scaffold"
}

test_scout_and_secondmate_load_decision_hold_policy() {
  local home scout charter
  home="$TMP_ROOT/decision-policy-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" sample-investigation sample --scout >/dev/null 2>&1
  scout="$home/data/sample-investigation/brief.md"
  assert_grep "$ROOT/.agents/skills/decision-hold-lifecycle/SKILL.md" "$scout" \
    "scout brief did not load the unresolved-decision policy before done"
  assert_grep "pass its shared completion gate for the report and any visual review" "$scout" \
    "scout brief did not cross-reference visual-review completion"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample reviews' \
    "$ROOT/bin/fm-brief.sh" sample-mate --secondmate --no-projects >/dev/null 2>&1
  charter="$home/data/sample-mate/brief.md"
  assert_grep "load \`decision-hold-lifecycle\`" "$charter" \
    "secondmate charter did not load the shared decision policy for detailed investigations"
  pass "fm-brief.sh: investigation and visual-review completions load the shared decision policy"
}

# Scout and secondmate paths still scaffold well-formed briefs.
test_scout_and_secondmate_scaffold() {
  local brief
  FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-scout-q6 alpha --scout >/dev/null 2>&1 \
    || fail "fm-brief.sh scout scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-scout-q6/brief.md"
  assert_present "$brief" "scout brief was not scaffolded"
  assert_grep "SCOUT task" "$brief" "scout brief must declare itself a scout task"
  assert_grep "report.md" "$brief" "scout brief must point at the report deliverable"

  FM_SECONDMATE_CHARTER='Supervise the alpha domain.' \
    FM_HOME="$BRIEF_HOME" "$ROOT/bin/fm-brief.sh" brief-sm-q6 --secondmate alpha >/dev/null 2>&1 \
    || fail "fm-brief.sh secondmate scaffold exited non-zero"
  brief="$BRIEF_HOME/data/brief-sm-q6/brief.md"
  assert_present "$brief" "secondmate charter was not scaffolded"
  assert_grep "persistent second mate" "$brief" \
    "secondmate charter must declare its role"
  pass "fm-brief: scout and secondmate code paths still scaffold well-formed briefs"
}

test_script_parses
test_no_heredoc_in_command_substitution
test_help_includes_entire_header
test_ship_modes_generate_clean_briefs
test_ship_mode_is_required_and_closed_set
test_ship_mode_is_explicit_not_registry
test_delivery_flags_are_refused_where_they_do_not_apply
test_faster_paths_use_configured_authority_without_stacked_review
test_pr_based_ships_attach_worker_screenshots
test_stack_brief_requires_a_proven_native_stack
test_ship_briefs_check_colleagues_work
test_pr_based_ships_carry_the_decisions_section
test_lookout_review_brief_adds_one_bounded_self_review
# The two standing commit-hygiene rules must survive in BOTH crewmate scaffolds and
# stay OUT of the secondmate charter, and the Rules block must stay correctly
# numbered around them - a stale cross-reference points a crew at the wrong rule.
test_commit_hygiene_rules_in_both_crewmate_scaffolds() {
  local home ship scout charter kind f
  home="$TMP_ROOT/hygiene-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" hygiene-ship sample --mode no-mistakes >/dev/null 2>&1
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    "$ROOT/bin/fm-brief.sh" hygiene-scout sample --scout >/dev/null 2>&1
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" FM_SECONDMATE_CHARTER='sample scope' \
    "$ROOT/bin/fm-brief.sh" hygiene-mate --secondmate --no-projects >/dev/null 2>&1
  ship="$home/data/hygiene-ship/brief.md"
  scout="$home/data/hygiene-scout/brief.md"
  charter="$home/data/hygiene-mate/brief.md"

  for f in "$ship" "$scout"; do
    kind=$(basename "$(dirname "$f")")
    assert_grep "describes the first mate who manages you, not you" "$f" \
      "$kind brief lets a worker in firstmate's own repository take itself for the first mate"
    assert_grep "2. Never add an agent name as a commit co-author." "$f" \
      "$kind brief lost the co-author ban from rule 2"
    assert_grep "3. Never set or override the git author or committer identity." "$f" \
      "$kind brief lost the git-identity ban from rule 3"
    # Both halves matter: a bare prohibition sends a crew hunting for the right value,
    # and naming the agent's own context as a forbidden source is what closes the hole.
    assert_grep "Your own context or memory is NOT a source for this value" "$f" \
      "$kind brief dropped the forbidden-source half of the identity rule"
    assert_grep "fm_git_identity" "$f" \
      "$kind brief dropped the throwaway-test-repo exemption, leaving it to be inferred"
    assert_grep "9. Never stop, restart, or update the shared" "$f" "$kind brief Rules block tail is misnumbered"
    assert_grep "10. Exit code 137" "$f" "$kind brief does not say what exit code 137 means"
  done

  assert_grep "4. Edit project files only inside this worktree. Keep scratch work, proof files and test copies outside it, in \`/tmp/fm-hygiene-ship/\`" "$ship" \
    "ship brief sends scratch files into the project copy, where a pipeline commits them"
  assert_grep "4. Stay inside this worktree" "$scout" "scout brief Rules block is misnumbered after rule 3"
  assert_grep "escalate to firstmate (rule 8) and stop" "$ship" \
    "ship brief's ask-user cross-reference points at the pre-renumber rule"
  assert_no_grep "Never add an agent name as a commit co-author" "$charter" \
    "secondmate charter carries a commit rule it never commits under"
  pass "fm-brief.sh: both crewmate scaffolds carry the standing commit-hygiene rules, the charter does not"
}

# The captain's private worker standards reach every ship and scout brief by
# construction: data/brief-standards.md for every worker, then
# data/project-notes/<repo>.md for that project, verbatim, under one heading at
# the end. A missing or blank file adds nothing, the charter and print-only modes
# never carry them, and a file the scaffold cannot read stops it rather than
# leaving the standards out silently.
test_captain_standards_reach_ship_and_scout_briefs() {
  local home override brief id_args id args out err status baseline
  home="$TMP_ROOT/standards-home"
  mkdir -p "$home/data/project-notes"
  # shellcheck disable=SC2016 # The note must keep its shell syntax literal.
  printf '%s\n' '## Comments' '- STANDARD-EVERY-WORKER keep comments short.' '' > "$home/data/brief-standards.md"
  # shellcheck disable=SC2016 # The note must keep its shell syntax literal.
  printf '%s\n' '- NOTE-ALPHA-ONLY run $(echo expanded) and `pnpm test` literally.' > "$home/data/project-notes/alpha.md"
  printf '%s\n' '- NOTE-BETA-ONLY' > "$home/data/project-notes/beta.md"

  for id_args in "std-nm|--mode no-mistakes" "std-dp|--mode direct-PR" "std-lo|--mode local-only" \
    "std-stack|--mode direct-PR --stack" "std-lr|--mode direct-PR --lookout-review" "std-scout|--scout"; do
    id=${id_args%%|*}
    args=${id_args#*|}
    # shellcheck disable=SC2086 # args is an intentional word-split flag list.
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" alpha $args >/dev/null 2>&1 \
      || fail "$id: scaffold with captain standards present exited non-zero"
    brief="$home/data/$id/brief.md"
    [ "$(grep -c "^# Captain's standards\$" "$brief")" = 1 ] \
      || fail "$id: brief must carry exactly one captain's standards heading"
    assert_grep "Follow them like the rest of this brief" "$brief" \
      "$id: brief does not tell the worker to follow the standards like the rest of it"
    assert_grep "STANDARD-EVERY-WORKER" "$brief" "$id: brief left out data/brief-standards.md"
    # shellcheck disable=SC2016 # The note must match with its shell syntax literal.
    assert_grep 'NOTE-ALPHA-ONLY run $(echo expanded) and `pnpm test` literally.' "$brief" \
      "$id: project notes were not appended verbatim"
    assert_no_grep "NOTE-BETA-ONLY" "$brief" "$id: brief carries another project's notes"
    # The heading follows every generated section, general standards before the
    # project's own, and the project's notes end the brief.
    out=$(awk '
      /^# Definition of done$/ { dod = NR }
      /^# Captain.s standards$/ { head = NR }
      /STANDARD-EVERY-WORKER/ { every = NR }
      /NOTE-ALPHA-ONLY/ { alpha = NR }
      END { print (dod && dod < head && head < every && every < alpha && alpha == NR) ? "ok" : "bad" }
    ' "$brief")
    [ "$out" = ok ] || fail "$id: standards are not appended in order at the end of the brief"
  done

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-beta beta --mode no-mistakes >/dev/null 2>&1 \
    || fail "scaffold for a second project exited non-zero"
  assert_grep "NOTE-BETA-ONLY" "$home/data/std-beta/brief.md" "beta brief left out its own project notes"
  assert_no_grep "NOTE-ALPHA-ONLY" "$home/data/std-beta/brief.md" "beta brief carries alpha's notes"

  err="$TMP_ROOT/standards-slash.err"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-slash owner/alpha --mode no-mistakes >/dev/null 2>"$err" \
    || fail "a repo name with a slash must still scaffold"
  assert_grep "STANDARD-EVERY-WORKER" "$home/data/std-slash/brief.md" \
    "a repo name with a slash dropped the every-worker standards"
  assert_no_grep "NOTE-ALPHA-ONLY" "$home/data/std-slash/brief.md" \
    "a repo name with a slash looked up project notes"
  assert_grep "no project notes looked up for 'owner/alpha'" "$err" \
    "skipping project notes for a non-plain repo name was silent"

  FM_HOME="$home" FM_SECONDMATE_CHARTER='sample scope' \
    "$ROOT/bin/fm-brief.sh" std-mate --secondmate alpha >/dev/null 2>&1 \
    || fail "secondmate charter scaffold exited non-zero"
  assert_no_grep "STANDARD-EVERY-WORKER" "$home/data/std-mate/brief.md" \
    "the secondmate charter carries worker standards"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --pr-decisions --mode no-mistakes 2>&1)
  assert_not_contains "$out" "STANDARD-EVERY-WORKER" "--pr-decisions printed worker standards"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" --lookout-review-step 2>&1)
  assert_not_contains "$out" "STANDARD-EVERY-WORKER" "--lookout-review-step printed worker standards"

  override="$TMP_ROOT/standards-data-override"
  mkdir -p "$override/project-notes"
  printf '%s\n' '- OVERRIDE-STANDARD' > "$override/brief-standards.md"
  FM_HOME="$home" FM_DATA_OVERRIDE="$override" "$ROOT/bin/fm-brief.sh" std-override alpha --scout >/dev/null 2>&1 \
    || fail "scaffold under FM_DATA_OVERRIDE exited non-zero"
  assert_grep "OVERRIDE-STANDARD" "$override/std-override/brief.md" \
    "standards were not read from the FM_DATA_OVERRIDE data directory"
  assert_no_grep "STANDARD-EVERY-WORKER" "$override/std-override/brief.md" \
    "standards were read from the home data directory despite FM_DATA_OVERRIDE"

  # Absent and whitespace-only files add nothing: the brief is byte-identical.
  home="$TMP_ROOT/standards-absent-home"
  mkdir -p "$home/data"
  for args in "--mode no-mistakes" "--scout"; do
    rm -rf "$home/data/project-notes" "$home/data/brief-standards.md" "$home/data/std-same"
    # shellcheck disable=SC2086 # args is an intentional word-split flag list.
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-same alpha $args >/dev/null 2>&1 \
      || fail "$args: scaffold without standards exited non-zero"
    baseline="$TMP_ROOT/standards-baseline"
    cp "$home/data/std-same/brief.md" "$baseline"
    assert_no_grep "Captain's standards" "$baseline" "$args: brief without standards files grew a standards heading"
    rm -rf "$home/data/std-same"
    mkdir -p "$home/data/project-notes"
    printf '  \n\n\t\n' > "$home/data/brief-standards.md"
    : > "$home/data/project-notes/alpha.md"
    # shellcheck disable=SC2086 # args is an intentional word-split flag list.
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-same alpha $args >/dev/null 2>&1 \
      || fail "$args: scaffold with blank standards files exited non-zero"
    cmp -s "$baseline" "$home/data/std-same/brief.md" \
      || fail "$args: blank standards files changed the brief"
  done

  # A path that exists but cannot be read as a file stops the scaffold.
  home="$TMP_ROOT/standards-unreadable-home"
  mkdir -p "$home/data/brief-standards.md" "$home/data/project-notes"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-dir alpha --mode no-mistakes 2>&1); status=$?
  expect_code 1 "$status" "a directory at data/brief-standards.md must stop the scaffold"
  assert_contains "$out" "$home/data/brief-standards.md is not a readable regular file" \
    "the refusal did not name the unreadable standards path"
  assert_absent "$home/data/std-dir/brief.md" "a refused scaffold still wrote a brief"
  rmdir "$home/data/brief-standards.md"
  ln -s "$home/data/missing-target.md" "$home/data/project-notes/alpha.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" std-dangling alpha --scout 2>&1); status=$?
  expect_code 1 "$status" "a dangling project-notes symlink must stop the scaffold"
  assert_contains "$out" "$home/data/project-notes/alpha.md is not a readable regular file" \
    "the refusal did not name the dangling project-notes path"
  assert_absent "$home/data/std-dangling/brief.md" "a refused scout scaffold still wrote a brief"

  pass "fm-brief.sh: ship and scout briefs end with the captain's standards and project notes, verbatim and only when present"
}

test_commit_hygiene_rules_in_both_crewmate_scaffolds

test_validation_handoff
test_no_mistakes_dod_wording
test_ship_project_memory_wording
test_herdr_lab_contract_is_explicit_and_complete
test_herdr_lab_contract_quotes_foreign_firstmate_path
test_herdr_lab_omission_is_loud_for_ship_and_scout
test_herdr_lab_contract_applies_to_scouts_but_not_secondmates
test_secondmate_no_projects_charter
test_secondmate_marked_request_reporting_contract
test_secondmate_directory_paths_are_absolute_and_output_is_stable
test_pause_verb_override_renders_all_brief_scaffolds
test_scout_and_secondmate_load_decision_hold_policy
test_scout_and_secondmate_scaffold
test_captain_standards_reach_ship_and_scout_briefs
