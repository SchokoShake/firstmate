# Live watcher transcript: review remarks on a worker's PR (change aa8b7fb)

Setup (disposable, outside the worktree):
- An isolated FM_HOME per scenario; the poll is armed by the real `bin/fm-pr-check.sh task-a https://github.com/o/r/pull/1`.
- Each "beat" is one bounded run of the real `bin/fm-watch.sh`; its queued wake is printed, then drained and
  acknowledged with the real `bin/fm-wake-drain.sh`. A `z-stop` custom check ("stop-cycle") ends a cycle in which
  the PR poll stayed silent, so "z-stop ... stop-cycle" means: no review notice.
- `gh` on PATH is a local GitHub emulator: the product's GraphQL request is executed by graphql-js 16 against
  GitHub's published public schema (docs.github.com/public/fpt/schema.docs.graphql, sha256 eaa05039...),
  BigInt ids encoded as strings as that schema specifies; base's REST reviews read is served from the same data.
- One shared login (SchokoBot) authors every review: captain and workers cannot be told apart by author.

# Part 1: the change (aa8b7fb)

## S1 captain review whose only content is one inline remark opening a new thread (empty body, 64-bit id)
beat 1:
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234567 by SchokoBot at 2026-12-20T09:15:00Z
beat 2 (same review, already surfaced):
check: $CASE/home/state/z-stop.check.sh: stop-cycle
record state/task-a.pr-review-surfaced:
review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234567 by SchokoBot at 2026-12-20T09:15:00Z

## S2 captain review with body text only, no inline comment
beat 1:
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234600 by SchokoBot at 2026-12-20T10:00:00Z

## S3 worker's plain thread replies (same login, empty body, reply-only comments) and a bare approval
beat 1:
check: $CASE/home/state/z-stop.check.sh: stop-cycle

## S4 a reply after a surfaced remark stays silent; a newer captain review wakes once more
beat 1 (captain remark):
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234800 by SchokoBot at 2026-12-20T12:00:00Z
beat 2 (worker replies in that thread):
check: $CASE/home/state/z-stop.check.sh: stop-cycle
beat 3 (newer captain review):
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234802 by SchokoBot at 2026-12-20T13:00:00Z
beat 4:
check: $CASE/home/state/z-stop.check.sh: stop-cycle
record:
review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234802 by SchokoBot at 2026-12-20T13:00:00Z

## S5 a later ordinary review does not hide an unreported Lookout fastlane review
beat 1:
check: $CASE/home/state/task-a.check.sh: fastlane-review https://github.com/o/r/pull/1#pullrequestreview-3561234900 by SchokoBot at 2026-12-20T14:00:00Z
beat 2:
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234901 by SchokoBot at 2026-12-20T15:00:00Z
beat 3:
check: $CASE/home/state/z-stop.check.sh: stop-cycle
record:
fastlane-review https://github.com/o/r/pull/1#pullrequestreview-3561234900 by SchokoBot at 2026-12-20T14:00:00Z
review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234901 by SchokoBot at 2026-12-20T15:00:00Z

## S6 pending (unsent draft) and dismissed reviews with remarks stay silent
beat 1:
check: $CASE/home/state/z-stop.check.sh: stop-cycle

# Part 2: base 9aa3b83 (fault) and upgrade of a base-armed home to the change

## B1 BASE 9aa3b83: captain review with one new inline remark (S1 inputs)
beat 1:
check: $CASE/home/state/z-stop.check.sh: stop-cycle
reviews read by base: 1 REST call(s)

## B2 BASE 9aa3b83: captain review with body text only (S2 inputs)
beat 1:
check: $CASE/home/state/z-stop.check.sh: stop-cycle

## U1 upgrade: home armed and fastlane review surfaced by BASE, then the CHANGE's watcher runs on the same home
base beat 1:
check: $CASE/home/state/task-a.check.sh: fastlane-review https://github.com/o/r/pull/1#pullrequestreview-3561234900 by SchokoBot at 2026-12-20T14:00:00Z
record written by base:
fastlane-review https://github.com/o/r/pull/1#pullrequestreview-3561234900 by SchokoBot at 2026-12-20T14:00:00Z
change beat 1 (same home; earlier fastlane review + a captain remark review):
PR_CHECK_MIGRATION: canonical polls rebuilt and armed; resume supervision for this home
check: $CASE/home/state/task-a.check.sh: review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234950 by SchokoBot at 2026-12-20T15:30:00Z
change beat 2:
check: $CASE/home/state/z-stop.check.sh: stop-cycle
record after upgrade:
fastlane-review https://github.com/o/r/pull/1#pullrequestreview-3561234900 by SchokoBot at 2026-12-20T14:00:00Z
review-remarks https://github.com/o/r/pull/1#pullrequestreview-3561234950 by SchokoBot at 2026-12-20T15:30:00Z

# Part 3: the GraphQL request the change sent, validated against GitHub's published schema
variables sent: {"owner":"o","name":"r","number":1}
query sent by the change: spec validation errors=0; deprecated fields used=0
same query with the old databaseId field: spec validation errors=0; deprecated fields used=1 | The field PullRequestReview.databaseId is deprecated. `databaseId` will be removed because it does not support 64-bit signed integer identifiers. Use `fullDatabaseId` instead. Removal on 2024-07-01 UTC.
