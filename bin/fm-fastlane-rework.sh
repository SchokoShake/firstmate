#!/usr/bin/env bash
# Write a worker's rework instructions from the published Lookout fastlane
# reviews of its PR, so every word of them reaches the worker.
# It reads the PR from GitHub: its reviews, every inline comment of each with
# its thread, and its base branch. The instructions render one fastlane review
# first, at the highest priority: the one a review URL names, as the PR poll's
# notification gives it, or else the newest. Every earlier fastlane review
# follows at lower priority. It writes data/<task-id>/fastlane-rework-<id>.md,
# named after the review rendered first, never over an existing file, and
# prints that path. Firstmate may add a task-specific step under the file's
# "Then" (another PR to land first, a benchmark to rerun), then sends the
# worker one line pointing at it through bin/fm-send.sh.
# bin/fm-fastlane-rework.mjs owns how the reviews are read and what the
# instructions say.
# The PR poll that bin/fm-pr-check.sh arms is what wakes firstmate when such a
# review is published (bin/fm-pr-poll.sh).
# Usage: fm-fastlane-rework.sh <task-id> [<github-pr-url>[#pullrequestreview-<id>]]
#   The PR defaults to the pr= recorded in state/<task-id>.meta. Pass the review
#   URL from the notification for a review on a stack's lower layer.
# Exit: 0 written, 1 error, 2 usage, 3 the PR has no published fastlane review,
#       or none with the given id, 4 the file for that review already exists.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME="${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}"
STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
DATA="${FM_DATA_OVERRIDE:-$FM_HOME/data}"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
  echo "usage: fm-fastlane-rework.sh <task-id> [<github-pr-url>[#pullrequestreview-<id>]]" >&2
  exit 2
fi

# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"

ID=$1
if ! fm_pr_task_id_valid "$ID"; then
  echo "error: invalid task id: $ID" >&2
  exit 2
fi
REVIEW=
if [ "$#" -eq 2 ]; then
  RAW_URL=$2
  case "$RAW_URL" in
    *'#pullrequestreview-'*)
      REVIEW=${RAW_URL##*#pullrequestreview-}
      RAW_URL=${RAW_URL%%#*}
      case "$REVIEW" in
        [1-9]*) ;;
        *) echo "error: not a review id: $REVIEW" >&2; exit 2 ;;
      esac
      case "$REVIEW" in
        *[!0-9]*) echo "error: not a review id: $REVIEW" >&2; exit 2 ;;
      esac
      [ "${#REVIEW}" -le 20 ] || { echo "error: not a review id: $REVIEW" >&2; exit 2; }
      ;;
  esac
else
  META="$STATE/$ID.meta"
  [ -f "$META" ] || { echo "error: no task record for $ID; pass the PR URL" >&2; exit 1; }
  RAW_URL=$(grep '^pr=' "$META" | tail -1 | cut -d= -f2- || true)
  [ -n "$RAW_URL" ] || { echo "error: $ID has no recorded PR; pass the PR URL" >&2; exit 1; }
fi
if ! fm_pr_url_parse "$RAW_URL" || [ "$FM_PR_PROVIDER" != github ]; then
  echo "error: not a GitHub pull request URL: $RAW_URL" >&2
  exit 2
fi
URL=$FM_PR_URL

for tool in gh node; do
  command -v "$tool" >/dev/null 2>&1 || { echo "error: $tool is required" >&2; exit 1; }
done

# reviews and reviewThreads take the newest 100 each: fastlane reviews are
# normally the PR's latest, and the threads they open are among its newest.
# shellcheck disable=SC2016 # GraphQL variables, not shell expansions.
QUERY='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      baseRefName
      reviews(last: 100) {
        nodes {
          databaseId url body submittedAt state author { login }
          comments(first: 100) { nodes { databaseId url body path line originalLine } }
        }
      }
      reviewThreads(last: 100) {
        nodes { id isResolved comments(first: 1) { nodes { databaseId } } }
      }
    }
  }
}'

TMP=$(mktemp "${TMPDIR:-/tmp}/fm-fastlane-rework.XXXXXX")
trap 'rm -f -- "$TMP"' EXIT
if ! gh api graphql --hostname "$FM_PR_HOST" -f query="$QUERY" \
  -f owner="$FM_PR_OWNER" -f name="$FM_PR_REPO" -F number="$FM_PR_NUMBER" > "$TMP"; then
  echo "error: $URL could not be read from GitHub" >&2
  exit 1
fi

OUT_DIR="$DATA/$ID"
mkdir -p "$OUT_DIR"
rc=0
node "$SCRIPT_DIR/fm-fastlane-rework.mjs" --pr "$URL" --out-dir "$OUT_DIR" \
  ${REVIEW:+--review "$REVIEW"} < "$TMP" || rc=$?
exit "$rc"
