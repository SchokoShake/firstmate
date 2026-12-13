#!/usr/bin/env bash
# Behavior tests for bin/fm-fastlane-rework.sh and its renderer
# bin/fm-fastlane-rework.mjs: the rework instructions built from the published
# Lookout fastlane reviews of a PR carry everything they said - disagreed
# decisions with their notes, asked decisions as questions, remarks on any
# decision, drafted comments, Lookout's notes - the newest or named review
# first and the earlier ones at lower priority, plus the reply-then-resolve
# rule, and the script never overwrites a written file.
set -eu

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REWORK="$ROOT/bin/fm-fastlane-rework.sh"
TMP_ROOT=$(fm_test_tmproot fm-fastlane-rework)
command -v node >/dev/null 2>&1 || { echo "skip: node not found"; exit 0; }

make_case() {
  local dir="$TMP_ROOT/$1"
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fakebin"
  cat > "$dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_LOG"
[ "${FM_TEST_GH_FAIL:-0}" = 0 ] || exit 1
[ "${1:-} ${2:-}" = "api graphql" ] || exit 1
cat "$FM_TEST_GRAPHQL"
SH
  chmod +x "$dir/fakebin/gh"
  : > "$dir/gh.log"
  printf '%s\n' "$dir"
}

run_rework() {
  local dir=$1
  shift
  FM_HOME="$dir/home" FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GRAPHQL="$dir/pr.json" \
    PATH="$dir/fakebin:$PATH" "$REWORK" "$@"
}

# write_pr <case-dir> <with-fastlane: 1|0>
# The GraphQL answer bin/fm-fastlane-rework.sh asks GitHub for, in Lookout's
# published shape: an older fastlane review, the newest one, a dismissed one,
# and a reply after them.
write_pr() {
  local dir=$1 fastlane=$2
  cat > "$dir/pr.mjs" <<'JS'
const fastlane = process.argv[2] === "1";
const marker = (n) => `<!-- lookout-fastlane: decisions=${n} -->`;
const body = [
  "Thanks, nearly there.",
  "**Fastlane review: 1 decision disagreed** (of 7, 1 didn't matter).",
  marker(7),
  "",
  "**Decisions** (7: 6 stated in the pull request, 1 inferred by Lookout)",
  "",
  "| # | Decision | Verdict |",
  "|---|---|---|",
  "| 1 | The export button sits on the report screen | ✅ agreed |",
  "| 2 | A failed export is retried once | ❌ disagreed, see below |",
  "| 3 | The export keeps its old file name | ❓ asked, see below |",
  "| 4 | Exports run in the background job queue | ✅ agreed |",
  "| 5 | Old exports are kept for a week *(inferred)* | didn't matter |",
  "| 6 | The settings page lists \\| separated formats | ✅ agreed, see below |",
  "| 7 | Exports are logged | 🤔 pondered |",
  "",
  '🧭 **Decision 2, "A failed export is retried once":** retry three times with a pause, and tell the user',
  "",
  '🧭 **Decision 3, "The export keeps its old file name":** why keep the old name when nobody uses it?',
  "",
  '🧭 **Decision 6, "The settings page lists | separated formats":** also add CSV to that list',
  "",
  "and keep the order alphabetical",
  "",
  "**Notes** (each would need a decision of its own; no answer is needed before merging):",
  "- `src/import.js` — The import screen still reads the old format.",
  "",
  "**Additional notes** (not anchored to a diff line):",
  "- `docs/export.md:RIGHT:40` — 📝 docs: The guide still says exports are synchronous.",
  '- `src/queue.js:RIGHT:12` — 🧭 Decision 4, "Exports run in the background job queue": keep the queue name short',
].join("\n");
const comment = (databaseId, path, line, text) => ({
  databaseId, path, line, originalLine: line ?? 50, body: text,
  url: `https://github.com/o/r/pull/7#discussion_r${databaseId}`,
});
const reviews = [
  { databaseId: 50, url: "https://github.com/o/r/pull/7#pullrequestreview-50", body: "Looks fine", state: "COMMENTED",
    submittedAt: "2026-12-01T08:00:00Z", author: { login: "someone" }, comments: { nodes: [] } },
];
if (fastlane) {
  reviews.push(
    { databaseId: 90, url: "https://github.com/o/r/pull/7#pullrequestreview-90",
      body: [
        "**Fastlane review: 1 decision disagreed** (of 2).",
        marker(2),
        "",
        "**Decisions** (2, all stated in the pull request)",
        "",
        "| # | Decision | Verdict |",
        "|---|---|---|",
        "| 1 | Exports use the old queue | ❌ disagreed, see below |",
        "| 2 | Exports are zipped | ✅ agreed |",
        "",
        "🧭 OLD REVIEW WORDS",
      ].join("\n"),
      state: "COMMENTED", submittedAt: "2026-12-02T08:00:00Z", author: { login: "captain" },
      comments: { nodes: [comment(999, "src/queue.js", 3, '🧭 I disagree with decision 1, "Exports use the old queue": EARLIER DISAGREEMENT WORDS')] } },
    { databaseId: 95, url: "https://github.com/o/r/pull/7#pullrequestreview-95",
      body: `**Fastlane review: all decisions agreed** (1 of 1).\n${marker(1)}\n\n🧭 DISMISSED REVIEW WORDS`,
      state: "DISMISSED", submittedAt: "2026-12-05T08:00:00Z", author: { login: "captain" }, comments: { nodes: [] } },
    { databaseId: 101, url: "https://github.com/o/r/pull/7#pullrequestreview-101", body, state: "COMMENTED",
      submittedAt: "2026-12-09T16:34:49Z", author: { login: "captain" },
      comments: { nodes: [
        comment(1001, "src/export.js", 30, '🧭 I disagree with decision 2, "A failed export is retried once": retry three times with a pause, and tell the user'),
        comment(1002, "src/report.js", 8, '🧭 Decision 1, "The export button sits on the report screen": put it next to the print button too'),
        comment(1003, "src/export.js", 44, "🐛 bug: The retry loop never stops when the disk is full."),
        comment(1004, "src/export.js", null, "🧹 nit: This comment repeats the function name.\n```suggestion\n// retry\n```"),
      ] } },
  );
}
reviews.push({ databaseId: 120, url: "https://github.com/o/r/pull/7#pullrequestreview-120", body: "", state: "COMMENTED",
  submittedAt: "2026-12-10T10:00:00Z", author: { login: "worker" }, comments: { nodes: [] } });
const thread = (id, databaseId, isResolved = false) => ({ id, isResolved, comments: { nodes: [{ databaseId }] } });
const pr = {
  baseRefName: "develop",
  reviews: { nodes: reviews },
  reviewThreads: { nodes: [thread("PRRT_old", 999), thread("PRRT_a", 1001), thread("PRRT_b", 1002), thread("PRRT_c", 1003, true), thread("PRRT_d", 1004)] },
};
process.stdout.write(JSON.stringify({ data: { repository: { pullRequest: pr } } }));
JS
  node "$dir/pr.mjs" "$fastlane" > "$dir/pr.json"
}

count_of() {  # <fixed string> <file>
  grep -cF -- "$1" "$2" || true
}

# section <file> <heading> - the lines from that "## " heading to the next one.
section() {
  awk -v h="## $2" '$0 == h { on = 1; next } /^## / { on = 0 } on' "$1"
}

# shellcheck disable=SC2016 # Backticks are literal Markdown in the expected text.
test_rework_carries_every_word() {
  local dir out file rework asked remarks drafted earlier
  dir=$(make_case every-word)
  write_pr "$dir" 1
  out=$(run_rework "$dir" task-a https://github.com/o/r/pull/7) || fail "rework instructions were not written"
  file="$dir/home/data/task-a/fastlane-rework-101.md"
  [ "$out" = "$file" ] || fail "the script did not print the written path: $out"
  [ -f "$file" ] || fail "no instructions file for the newest fastlane review"
  [ "$(stat -c %a "$file" 2>/dev/null || stat -f %Lp "$file")" = 600 ] || fail "the instructions file was not private"
  assert_grep 'api graphql --hostname github.com' "$dir/gh.log" "the review was not read from the PR's host"
  assert_grep '-f owner=o -f name=r -F number=7' "$dir/gh.log" "the review was not read for the given PR"

  assert_grep "https://github.com/o/r/pull/7#pullrequestreview-101" "$file" "the instructions do not name the review"
  assert_grep "Its verdicts: 3 agreed, 1 disagreed, 1 asked, 1 didn't matter, 1 pondered (7 decisions)." "$file" \
    "the instructions do not count the verdicts"
  assert_no_grep "DISMISSED REVIEW WORDS" "$file" "a dismissed fastlane review reached the instructions"

  # The earlier fastlane review is carried under its own section, at lower
  # priority, never mixed into the newest review's sections.
  earlier=$(section "$file" "Earlier fastlane reviews")
  assert_contains "$earlier" "where an earlier item conflicts with it, follow the first review" \
    "the earlier reviews are not marked as lower priority"
  assert_contains "$earlier" "Every earlier item the first review does not address still has to be handled" \
    "the earlier reviews' unaddressed items are not required"
  assert_contains "$earlier" "https://github.com/o/r/pull/7#pullrequestreview-90" "the earlier review is not named"
  assert_contains "$earlier" '#### Decisions to rework' "the earlier review's disagreement has no section"
  assert_contains "$earlier" '##### Decision 1: "Exports use the old queue"' "the earlier review's disagreed decision is missing"
  assert_contains "$earlier" "> EARLIER DISAGREEMENT WORDS" "the earlier review's note is missing"
  assert_contains "$earlier" 'id `PRRT_old`' "the earlier note's thread id is missing"
  assert_contains "$earlier" "unless the first review settles it otherwise" "the earlier rework does not defer to the first review"
  assert_contains "$earlier" "> 🧭 OLD REVIEW WORDS" "the earlier review's other words are missing"
  assert_not_contains "$earlier" "retry three times with a pause" "the newest review leaked into the earlier section"
  [ "$(count_of "OLD REVIEW WORDS" "$file")" -eq 1 ] || fail "the earlier review's words were not given exactly once"
  [ "$(count_of "EARLIER DISAGREEMENT WORDS" "$file")" -eq 1 ] || fail "the earlier note was not given exactly once"

  rework=$(section "$file" "Decisions to rework")
  assert_contains "$rework" 'Decision 2: "A failed export is retried once"' "the disagreed decision is missing"
  assert_contains "$rework" "> retry three times with a pause, and tell the user" "the disagreement note is missing"
  assert_contains "$rework" 'id `PRRT_a`' "the disagreement's thread id is missing"
  [ "$(count_of "retry three times with a pause" "$file")" -eq 1 ] \
    || fail "the note Lookout states in the body and on the line was not given once"

  asked=$(section "$file" "Questions to answer, with no code change")
  assert_contains "$asked" 'Decision 3: "The export keeps its old file name"' "the asked decision is missing"
  assert_contains "$asked" "> why keep the old name when nobody uses it?" "the reviewer's question is missing"
  assert_contains "$asked" "change no code for it" "the asked decision is not marked as needing no code change"
  assert_contains "$asked" "No thread: answer it in your closing PR comment." "a body-only question has no place to be answered"

  remarks=$(section "$file" "Remarks on other decisions")
  assert_contains "$remarks" "can carry a new requirement" "remarks are not presented as possible requirements"
  assert_contains "$remarks" "> put it next to the print button too" "a remark on an agreed decision posted on a line is missing"
  assert_contains "$remarks" 'id `PRRT_b`' "the line remark's thread id is missing"
  assert_contains "$remarks" "> also add CSV to that list" "a remark on an agreed decision in the body is missing"
  assert_contains "$remarks" "and keep the order alphabetical" "a remark's second paragraph is missing"
  assert_contains "$remarks" "> keep the queue name short" "a remark folded into the body's additional notes is missing"
  assert_not_contains "$remarks" "Decision 5" "a decision with no words was listed as a remark"
  assert_contains "$remarks" 'Decision 7: "Exports are logged" - pondered' "a decision with an unknown verdict and no words was dropped"

  drafted=$(section "$file" "Drafted comments")
  assert_contains "$drafted" "The retry loop never stops when the disk is full." "a drafted line comment is missing"
  assert_contains "$drafted" 'Thread (already resolved)' "an already resolved thread is not marked"
  assert_contains "$drafted" '`src/export.js:50`' "a comment on an outdated line lost its place"
  assert_contains "$drafted" "> \`\`\`suggestion" "a drafted suggestion block was not kept"
  assert_contains "$drafted" "The guide still says exports are synchronous." "a drafted comment folded into the body is missing"
  assert_not_contains "$drafted" "keep the queue name short" "a reviewer remark was listed as a drafted comment"

  assert_contains "$(section "$file" "Lookout's notes")" "The import screen still reads the old format." "Lookout's notes are missing"
  assert_contains "$(section "$file" "Everything else the review said")" "Thanks, nearly there." "the reviewer's summary is missing"

  assert_contains "$(section "$file" "Replying and resolving")" "reply with what changed (the commit and one or two lines), then resolve the thread" \
    "the reply-then-resolve rule is missing"
  assert_grep "leave that thread open: it is the only kind that stays open" "$file" "the open-thread exception is missing"
  assert_grep "resolveReviewThread" "$file" "the resolve command is missing"
  assert_grep 'Merge `origin/develop` if it moved' "$file" "the PR's base branch is not named"
  assert_grep "done: PR https://github.com/o/r/pull/7 reworked after the fastlane review" "$file" "the done line is missing"
  pass "the rework instructions carry every disagreement, question, remark, drafted comment and note of every fastlane review, newest first"
}

# A review URL, as the PR poll's notification names it, renders that review
# first, with only the fastlane reviews before it as earlier ones.
test_rework_from_the_named_review() {
  local dir file rc
  dir=$(make_case named-review)
  write_pr "$dir" 1
  run_rework "$dir" task-a "https://github.com/o/r/pull/7#pullrequestreview-90" >/dev/null \
    || fail "the named review's instructions were not written"
  file="$dir/home/data/task-a/fastlane-rework-90.md"
  [ -f "$file" ] || fail "the instructions were not named after the named review"
  assert_grep "https://github.com/o/r/pull/7#pullrequestreview-90" "$file" "the instructions do not name the review"
  assert_contains "$(section "$file" "Decisions to rework")" "> EARLIER DISAGREEMENT WORDS" \
    "the named review was not rendered first"
  assert_no_grep "retry three times with a pause" "$file" "a newer fastlane review than the named one was carried"
  assert_no_grep "## Earlier fastlane reviews" "$file" "the PR's first fastlane review was given earlier reviews"
  assert_grep '-f owner=o -f name=r -F number=7' "$dir/gh.log" "the named review's PR was not the one read"

  rc=0
  run_rework "$dir" task-a "https://github.com/o/r/pull/7#pullrequestreview-95" >/dev/null 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "a dismissed review named by URL"
  assert_grep "no published fastlane review 95" "$dir/err" "a missing named review was not reported plainly"
  rc=0
  run_rework "$dir" task-a "https://github.com/o/r/pull/7#pullrequestreview-50" >/dev/null 2>&1 || rc=$?
  expect_code 3 "$rc" "a named review that is not a fastlane review"
  rc=0
  run_rework "$dir" task-a "https://github.com/o/r/pull/7#pullrequestreview-0x" >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "a malformed review id"
  pass "a named review is rendered first, with only the fastlane reviews before it"
}

test_rework_never_overwrites() {
  local dir rc before
  dir=$(make_case no-overwrite)
  write_pr "$dir" 1
  run_rework "$dir" task-a https://github.com/o/r/pull/7 >/dev/null || fail "first write failed"
  printf 'firstmate added a step\n' >> "$dir/home/data/task-a/fastlane-rework-101.md"
  before=$(cat "$dir/home/data/task-a/fastlane-rework-101.md")
  rc=0
  run_rework "$dir" task-a https://github.com/o/r/pull/7 >/dev/null 2>"$dir/err" || rc=$?
  expect_code 4 "$rc" "a second run for the same review"
  [ "$(cat "$dir/home/data/task-a/fastlane-rework-101.md")" = "$before" ] || fail "a second run changed the written instructions"
  assert_grep "never overwritten" "$dir/err" "the refusal does not say why"
  pass "a second run for the same review never overwrites the instructions"
}

test_rework_reads_the_recorded_pr() {
  local dir
  dir=$(make_case recorded-pr)
  write_pr "$dir" 1
  fm_write_meta "$dir/home/state/task-a.meta" "window=fm-task-a" "pr=https://github.com/o/r/pull/7"
  run_rework "$dir" task-a >/dev/null || fail "the recorded PR was not used"
  assert_grep '-f owner=o -f name=r -F number=7' "$dir/gh.log" "the recorded PR was not the one read"
  [ -f "$dir/home/data/task-a/fastlane-rework-101.md" ] || fail "no instructions from the recorded PR"
  pass "with no URL given, the task's recorded PR is read"
}

test_rework_refusals() {
  local dir rc
  dir=$(make_case no-fastlane)
  write_pr "$dir" 0
  rc=0
  run_rework "$dir" task-a https://github.com/o/r/pull/7 >/dev/null 2>"$dir/err" || rc=$?
  expect_code 3 "$rc" "a PR with no fastlane review"
  assert_grep "no published fastlane review" "$dir/err" "a PR with no fastlane review was not reported plainly"
  [ -z "$(ls -A "$dir/home/data/task-a" 2>/dev/null)" ] || fail "a PR with no fastlane review wrote instructions"

  dir=$(make_case gh-failure)
  write_pr "$dir" 1
  rc=0
  FM_TEST_GH_FAIL=1 run_rework "$dir" task-a https://github.com/o/r/pull/7 >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "an unreadable PR"

  rc=0
  run_rework "$dir" 'bad/id' https://github.com/o/r/pull/7 >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "an invalid task id"
  rc=0
  run_rework "$dir" task-a https://gitlab.com/g/p/-/merge_requests/1 >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "a GitLab merge request"
  rc=0
  run_rework "$dir" task-b >/dev/null 2>&1 || rc=$?
  expect_code 1 "$rc" "a task with no record and no URL"
  pass "no fastlane review, an unreadable PR, and invalid input write nothing"
}

test_rework_carries_every_word
test_rework_from_the_named_review
test_rework_never_overwrites
test_rework_reads_the_recorded_pr
test_rework_refusals
