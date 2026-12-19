#!/usr/bin/env bash
# Behavior tests for bin/fm-ensure-agents-md.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-ensure-agents-md)
BUDGET=12000

# The canonical self-governance section, one line per output line.
maintenance_lines() {
  printf '%s\n' \
    '## Maintaining this file' \
    '' \
    'This file holds only what almost every session needs and the code cannot show: what the project is in one short paragraph, plain commands to set up, test, lint, and run, hard rules, pitfalls that already cost someone time, and a short map with one line per folder or entry point.' \
    "It never holds how a feature works, feature lists or history, design narrative, balance numbers or measurement results, or long tool option lists; those live in the code, tests, PRs, the README, or a \`docs/\` file with a one-line pointer here saying when to read it." \
    'A normal feature change does not touch this file: add a line only for a new command, hard rule, or pitfall the next session would otherwise hit, and cut something when the file nears its budget.' \
    "Budget: $BUDGET bytes; a file over it may shrink but never grow, and one under it may not cross it, so cut before adding."
}

# pad_to <file> <bytes>: append one filler line so <file> is exactly <bytes> long.
pad_to() {
  local file=$1 want=$2 have
  have=$(wc -c < "$file" | tr -d '[:space:]')
  [ "$want" -gt "$have" ] || fail "pad_to: $file is already $have bytes"
  head -c "$((want - have - 1))" /dev/zero | tr '\0' 'x' >> "$file"
  printf '\n' >> "$file"
}

# size_of <file>: print <file>'s size in bytes.
size_of() {
  wc -c < "$1" | tr -d '[:space:]'
}

# write_memory <file> <bytes>: write a memory file of exactly <bytes> bytes that
# already carries the canonical section.
write_memory() {
  { printf '# Project\n\n'; maintenance_lines; } > "$1"
  pad_to "$1" "$2"
}

# clone_with_memory <name> <bytes> [file]: commit a memory file of <bytes> bytes
# that already carries the canonical section (AGENTS.md with a CLAUDE.md symlink,
# or a lone real CLAUDE.md when [file] is CLAUDE.md) to a seed repo and clone it,
# so the clone's origin/HEAD holds that file. Prints the clone path.
clone_with_memory() {
  local name=$1 bytes=$2 file=${3:-AGENTS.md} seed clone
  seed="$TMP_ROOT/$name.seed"
  clone="$TMP_ROOT/$name"
  mkdir -p "$seed"
  git -C "$seed" init -q
  write_memory "$seed/$file" "$bytes"
  [ "$file" = CLAUDE.md ] || ln -s AGENTS.md "$seed/CLAUDE.md"
  git -C "$seed" add -A
  git -C "$seed" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm seed
  git clone -q "$seed" "$clone"
  printf '%s\n' "$clone"
}

# advance_default_branch <name> <bytes>: land a commit that resizes AGENTS.md to
# <bytes> bytes on the seed's default branch, then fetch it into the clone, so
# the clone's origin/HEAD moves past the point where its branch left it.
advance_default_branch() {
  local name=$1 bytes=$2 seed
  seed="$TMP_ROOT/$name.seed"
  write_memory "$seed/AGENTS.md" "$bytes"
  git -C "$seed" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qam resize
  git -C "$TMP_ROOT/$name" fetch -q origin
}

test_created_agents_md_includes_self_governance() {
  local repo agents
  repo="$TMP_ROOT/new-project"
  mkdir -p "$repo"
  "$ROOT/bin/fm-ensure-agents-md.sh" "$repo" >/dev/null 2>&1 || fail "fm-ensure-agents-md.sh failed for empty project"
  agents="$repo/AGENTS.md"
  assert_present "$agents" "AGENTS.md was not created"
  assert_present "$repo/CLAUDE.md" "CLAUDE.md symlink was not created"
  [ -L "$repo/CLAUDE.md" ] || fail "CLAUDE.md is not a symlink"
  maintenance_lines > "$repo/.expected-section"
  tail -n "$(wc -l < "$repo/.expected-section")" "$agents" | cmp -s - "$repo/.expected-section" \
    || fail "created AGENTS.md does not end with the canonical self-governance section"
  pass "fm-ensure-agents-md.sh: created AGENTS.md includes self-governance section"
}

test_promoted_claude_md_includes_self_governance() {
  local repo agents count
  repo="$TMP_ROOT/claude-project"
  mkdir -p "$repo"
  cat > "$repo/CLAUDE.md" <<'EOF'
# Existing agent memory

Run tests with `make test`.
EOF
  "$ROOT/bin/fm-ensure-agents-md.sh" "$repo" >/dev/null 2>&1 || fail "fm-ensure-agents-md.sh failed for CLAUDE.md promotion"
  agents="$repo/AGENTS.md"
  assert_present "$agents" "AGENTS.md was not created during promotion"
  [ -L "$repo/CLAUDE.md" ] || fail "CLAUDE.md is not a symlink after promotion"
  assert_grep "Run tests with \`make test\`." "$agents" \
    "promotion lost existing CLAUDE.md content"
  count=$(grep -Fc "## Maintaining this file" "$agents")
  [ "$count" -eq 1 ] || fail "promotion wrote $count self-governance sections"
  assert_grep "Budget: $BUDGET bytes" "$agents" \
    "promoted AGENTS.md missing self-governance wording"
  pass "fm-ensure-agents-md.sh: promoted CLAUDE.md includes self-governance section"
}

test_promoted_claude_md_without_trailing_newline_keeps_blank_separator() {
  local repo agents before
  repo="$TMP_ROOT/no-trailing-newline-project"
  mkdir -p "$repo"
  printf '# Existing agent memory\n\nRun tests with make test.' > "$repo/CLAUDE.md"
  "$ROOT/bin/fm-ensure-agents-md.sh" "$repo" >/dev/null 2>&1 || fail "fm-ensure-agents-md.sh failed for newline-less CLAUDE.md promotion"
  agents="$repo/AGENTS.md"
  assert_grep "Run tests with make test." "$agents" \
    "newline-less promotion lost or mangled the last content line"
  assert_grep "## Maintaining this file" "$agents" \
    "newline-less promotion did not append the self-governance section"
  before=$(grep -B1 -Fx '## Maintaining this file' "$agents" | head -n 1)
  [ -z "$before" ] || fail "self-governance heading not preceded by a blank line (got: $before)"
  pass "fm-ensure-agents-md.sh: newline-less promotion keeps a blank separator line"
}

test_existing_agents_md_with_symlink_gains_self_governance() {
  local repo agents out count
  repo="$TMP_ROOT/existing-symlinked-project"
  mkdir -p "$repo"
  printf '# Existing agent memory\n\nBuild with make.\n' > "$repo/AGENTS.md"
  ln -s AGENTS.md "$repo/CLAUDE.md"
  agents="$repo/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed for existing AGENTS.md with symlink"
  assert_contains "$out" "updated:" "injection into existing AGENTS.md did not report an update"
  assert_grep "Build with make." "$agents" "injection dropped existing AGENTS.md content"
  assert_grep "## Maintaining this file" "$agents" "existing AGENTS.md did not gain the self-governance section"
  count=$(grep -Fc "## Maintaining this file" "$agents")
  [ "$count" -eq 1 ] || fail "injection wrote $count self-governance sections"
  [ -L "$repo/CLAUDE.md" ] || fail "CLAUDE.md is no longer a symlink after injection"
  # Re-run must be a byte-exact no-op reporting unchanged.
  cp "$agents" "$repo/.after-first"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed on idempotent re-run"
  assert_contains "$out" "unchanged:" "idempotent re-run did not report unchanged"
  diff "$repo/.after-first" "$agents" >/dev/null \
    || fail "idempotent re-run modified AGENTS.md"
  pass "fm-ensure-agents-md.sh: existing symlinked AGENTS.md gains the section idempotently"
}

test_existing_agents_md_without_claude_gains_section_and_symlink() {
  local repo agents out count
  repo="$TMP_ROOT/existing-bare-project"
  mkdir -p "$repo"
  printf '# Existing agent memory\n\nDeploy with kubectl.\n' > "$repo/AGENTS.md"
  agents="$repo/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed for existing AGENTS.md without CLAUDE.md"
  assert_contains "$out" "updated:" "injection without CLAUDE.md did not report an update"
  [ -L "$repo/CLAUDE.md" ] || fail "CLAUDE.md symlink was not created"
  assert_grep "Deploy with kubectl." "$agents" "injection dropped existing AGENTS.md content"
  count=$(grep -Fc "## Maintaining this file" "$agents")
  [ "$count" -eq 1 ] || fail "injection wrote $count self-governance sections"
  pass "fm-ensure-agents-md.sh: existing AGENTS.md without CLAUDE.md gains section and symlink"
}

test_existing_agents_md_with_section_reports_unchanged() {
  local repo agents out
  repo="$TMP_ROOT/fully-formed-project"
  mkdir -p "$repo"
  # Build a fully-formed project (AGENTS.md with the section + correct symlink).
  "$ROOT/bin/fm-ensure-agents-md.sh" "$repo" >/dev/null 2>&1 \
    || fail "fm-ensure-agents-md.sh failed building the fully-formed fixture"
  agents="$repo/AGENTS.md"
  cp "$agents" "$repo/.before"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed on already-formed project"
  assert_contains "$out" "unchanged:" "already-formed project was not reported unchanged"
  diff "$repo/.before" "$agents" >/dev/null \
    || fail "already-formed AGENTS.md was modified"
  pass "fm-ensure-agents-md.sh: AGENTS.md that already has the section stays unchanged"
}

test_existing_crlf_agents_md_with_section_stays_unchanged() {
  local repo agents out count
  repo="$TMP_ROOT/crlf-formed-project"
  mkdir -p "$repo"
  { printf '# Existing agent memory\n\n'; maintenance_lines; } | sed 's/$/\r/' > "$repo/AGENTS.md"
  ln -s AGENTS.md "$repo/CLAUDE.md"
  agents="$repo/AGENTS.md"
  cp "$agents" "$repo/.before"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed on CRLF AGENTS.md with the section"
  assert_contains "$out" "unchanged:" "complete CRLF AGENTS.md was not reported unchanged"
  cmp -s "$repo/.before" "$agents" \
    || fail "complete CRLF AGENTS.md was modified"
  count=$(LC_ALL=C grep -a -c '## Maintaining this file' "$agents")
  [ "$count" -eq 1 ] || fail "complete CRLF AGENTS.md has $count self-governance sections"
  pass "fm-ensure-agents-md.sh: CRLF AGENTS.md with the section stays unchanged"
}

test_existing_crlf_agents_md_without_section_preserves_crlf() {
  local repo agents out
  repo="$TMP_ROOT/crlf-injected-project"
  mkdir -p "$repo"
  printf '%s\r\n' \
    '# Existing agent memory' \
    '' \
    'Run tests with make test.' > "$repo/AGENTS.md"
  ln -s AGENTS.md "$repo/CLAUDE.md"
  agents="$repo/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "fm-ensure-agents-md.sh failed injecting into CRLF AGENTS.md"
  assert_contains "$out" "updated:" "CRLF AGENTS.md injection did not report an update"
  { printf '# Existing agent memory\n\nRun tests with make test.\n\n'; maintenance_lines; } | sed 's/$/\r/' > "$repo/.expected"
  cmp -s "$repo/.expected" "$agents" \
    || fail "CRLF AGENTS.md injection did not preserve CRLF line endings"
  cp "$agents" "$repo/.after-first"
  "$ROOT/bin/fm-ensure-agents-md.sh" "$repo" >/dev/null 2>&1 \
    || fail "fm-ensure-agents-md.sh failed on idempotent CRLF re-run"
  cmp -s "$repo/.after-first" "$agents" \
    || fail "idempotent CRLF re-run modified AGENTS.md"
  pass "fm-ensure-agents-md.sh: CRLF injection preserves line endings idempotently"
}

test_lowercase_agents_md_refuses_case_fragile_symlink() {
  local repo out rc
  repo="$TMP_ROOT/lowercase-project"
  mkdir -p "$repo"
  printf '# project memory\n' > "$repo/agents.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "expected a non-zero exit for a lowercase agents.md"
  assert_contains "$out" "conflict:" "lowercase agents.md did not report a conflict"
  assert_contains "$out" "agents.md" "conflict message did not name the offending file"
  assert_absent "$repo/CLAUDE.md" "a case-fragile CLAUDE.md symlink was created for lowercase agents.md"
  [ ! -L "$repo/CLAUDE.md" ] || fail "a case-fragile CLAUDE.md symlink was created for lowercase agents.md"
  assert_present "$repo/agents.md" "the real lowercase agents.md was disturbed"
  pass "fm-ensure-agents-md.sh: refuses a case-variant lowercase agents.md (issue #389)"
}

test_budget_under_budget_passes() {
  local clone out
  clone=$(clone_with_memory budget-under 4000)
  printf 'Pitfall: run make setup before make test.\n' >> "$clone/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1) \
    || fail "an under-budget AGENTS.md that grew was refused: $out"
  assert_contains "$out" "unchanged:" "under-budget AGENTS.md was not reported unchanged"
  pass "fm-ensure-agents-md.sh: an AGENTS.md under the budget passes"
}

test_budget_over_and_grown_refuses() {
  local clone out rc
  clone=$(clone_with_memory budget-over-grown 15000)
  printf 'How the new feature works.\n' >> "$clone/AGENTS.md"
  cp "$clone/AGENTS.md" "$clone/.before"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an over-budget AGENTS.md that grew was accepted"
  assert_contains "$out" "over budget: AGENTS.md in $(cd "$clone" && pwd -P) is 15027 bytes" \
    "refusal did not name the file and its size"
  assert_contains "$out" "larger than the 15000 bytes where this branch left the default branch; cut it to 15000 bytes or less" \
    "refusal did not say how far to cut"
  cmp -s "$clone/.before" "$clone/AGENTS.md" || fail "the refusal modified AGENTS.md"

  clone=$(clone_with_memory budget-crossing 11990)
  pad_to "$clone/AGENTS.md" 12001
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an AGENTS.md that crossed the budget was accepted"
  assert_contains "$out" "cut it to $BUDGET bytes or less" \
    "crossing refusal did not say how far to cut"
  pass "fm-ensure-agents-md.sh: an AGENTS.md over the budget that grew is refused"
}

test_budget_over_and_shrunk_or_unchanged_passes() {
  local clone out
  clone=$(clone_with_memory budget-over-unchanged 15000)
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1) \
    || fail "an unchanged over-budget AGENTS.md was refused: $out"

  clone=$(clone_with_memory budget-over-shrunk 15000)
  head -c 13999 "$clone/AGENTS.md" > "$clone/.shrunk"
  printf '\n' >> "$clone/.shrunk"
  mv "$clone/.shrunk" "$clone/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1) \
    || fail "a shrunk over-budget AGENTS.md was refused: $out"

  # A lone real CLAUDE.md where the branch left the default branch is the baseline its promotion is held to.
  clone=$(clone_with_memory budget-over-promoted 15000 CLAUDE.md)
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1) \
    || fail "promoting an unchanged over-budget CLAUDE.md was refused: $out"
  assert_contains "$out" "promoted:" "over-budget CLAUDE.md was not promoted"
  [ "$(size_of "$clone/AGENTS.md")" -eq 15000 ] || fail "promotion changed the memory file size"
  pass "fm-ensure-agents-md.sh: an AGENTS.md over the budget that shrank or stayed passes"
}

test_budget_without_default_branch_applies_budget_alone() {
  local repo clone out rc
  repo="$TMP_ROOT/budget-no-git"
  mkdir -p "$repo"
  write_memory "$repo/AGENTS.md" "$BUDGET"
  ln -s AGENTS.md "$repo/CLAUDE.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1) \
    || fail "an AGENTS.md exactly at the budget was refused: $out"
  printf 'x\n' >> "$repo/AGENTS.md"
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$repo" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an over-budget AGENTS.md outside git was accepted"
  assert_contains "$out" "no point where this branch left the default branch to compare against" \
    "budget-alone refusal did not say why it skipped the comparison"

  # A clone whose origin/HEAD is unset cannot claim its unchanged size is allowed.
  clone=$(clone_with_memory budget-no-origin-head 15000)
  git -C "$clone" remote set-head origin -d >/dev/null
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "an over-budget AGENTS.md without origin/HEAD was accepted"
  assert_contains "$out" "cut it to $BUDGET bytes or less" \
    "budget-alone refusal did not say how far to cut"
  pass "fm-ensure-agents-md.sh: without a default branch the budget alone applies"
}

test_budget_baseline_is_where_the_branch_left_the_default_branch() {
  local clone out rc
  # The default branch shrank the file after this branch left it; an untouched file still passes.
  clone=$(clone_with_memory budget-default-shrank 15000)
  advance_default_branch budget-default-shrank 14000
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1) \
    || fail "an untouched over-budget AGENTS.md was refused after the default branch shrank it: $out"
  [ "$(size_of "$clone/AGENTS.md")" -eq 15000 ] || fail "the helper resized an untouched AGENTS.md"

  # The default branch grew the file after this branch left it; growth on this branch is still refused.
  clone=$(clone_with_memory budget-default-grew 15000)
  advance_default_branch budget-default-grew 16000
  pad_to "$clone/AGENTS.md" 15500
  out=$("$ROOT/bin/fm-ensure-agents-md.sh" "$clone" 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail "growth past where the branch left the default branch was accepted"
  assert_contains "$out" "larger than the 15000 bytes where this branch left the default branch; cut it to 15000 bytes or less" \
    "refusal did not measure against where the branch left the default branch"
  pass "fm-ensure-agents-md.sh: the budget baseline is where the branch left the default branch"
}

test_created_agents_md_includes_self_governance
test_promoted_claude_md_includes_self_governance
test_promoted_claude_md_without_trailing_newline_keeps_blank_separator
test_existing_agents_md_with_symlink_gains_self_governance
test_existing_agents_md_without_claude_gains_section_and_symlink
test_existing_agents_md_with_section_reports_unchanged
test_existing_crlf_agents_md_with_section_stays_unchanged
test_existing_crlf_agents_md_without_section_preserves_crlf
test_lowercase_agents_md_refuses_case_fragile_symlink
test_budget_under_budget_passes
test_budget_over_and_grown_refuses
test_budget_over_and_shrunk_or_unchanged_passes
test_budget_without_default_branch_applies_budget_alone
test_budget_baseline_is_where_the_branch_left_the_default_branch
