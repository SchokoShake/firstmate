#!/usr/bin/env bash
# Static watcher program for a validated PR/MR poll sidecar.
# It emits exactly one merged line for a merged PR or MR and exactly one
# "closed-unmerged <url> by <login> at <time>" line for a GitHub PR closed
# without merging. Both lines are terminal: the watcher retires the poll after
# queueing either one.
# An open GitHub PR with a published review emits one non-terminal line per kind
# of review, naming that PR's newest one of the kind, on every run:
# "<kind> <pr-url>#pullrequestreview-<id> by <login> at <time>".
#   fastlane-review  a Lookout fastlane review: its body has a line starting
#                    "<!-- lookout-fastlane:"
#   review-remarks   any other review that has text or opens a new thread
# GitHub files every plain thread reply as a review with neither, so replies stay
# silent, whoever wrote them: the captain and the workers share one login, so the
# author cannot tell them apart. A pending review is the reader's own unsent
# draft and a dismissed one was withdrawn, so neither counts.
# Newest means the latest submission time, with GitHub's list order breaking a
# tie. A task recorded as a native stack also has the lower layers' numbers
# passed after the top PR's, and each layer gets its own lines, bottom to top.
# The watcher queues each distinct review once (bin/fm-pr-lib.sh
# fm_pr_review_pick) and keeps the poll armed.
# Only the review id is load-bearing; a login or time GitHub omits or supplies
# in an unexpected shape reads "unknown".
# Every other case stays silent: an open PR without such a review, an unmerged
# GitLab merge request, and every error, so a failed lookup can never be read as
# a terminal outcome.
# The provider-tagged identity is data in the sidecar and is never
# interpolated into this source: these bytes are identical for every task.
# Each provider is read through its own standard CLI, gh for GitHub and glab
# for GitLab, so an upstream checkout needs no extra tooling to follow either.
set -u
LC_ALL=C
export LC_ALL

layers=
if [ "$#" -ge 6 ] && [ "$#" -le 26 ] && [ "$1" = --validated ]; then
  provider=$2
  url=$3
  host=$4
  path=$5
  number=$6
  shift 6
  # The lower layers of a recorded stack, bottom to top, each a PR number in
  # the same repository as the top PR.
  for layer in "$@"; do
    case "$layer" in
      [1-9]*) ;;
      *) exit 0 ;;
    esac
    case "$layer" in
      *[!0-9]*) exit 0 ;;
    esac
    [ "${#layer}" -le 20 ] || exit 0
    layers="$layers $layer"
  done
elif [ "$#" -eq 0 ]; then
  case "$0" in
    *.check.sh) data=${0%.check.sh}.pr-poll ;;
    *) exit 0 ;;
  esac

  [ -f "$data" ] && [ ! -L "$data" ] || exit 0
  { exec 3< "$data"; } 2>/dev/null || exit 0
  IFS= read -r provider <&3 || exit 0
  IFS= read -r url <&3 || exit 0
  IFS= read -r host <&3 || exit 0
  IFS= read -r path <&3 || exit 0
  IFS= read -r number <&3 || exit 0
  if IFS= read -r _extra <&3; then
    exit 0
  fi
  exec 3<&-
else
  exit 0
fi

case "$number" in
  [1-9]*) ;;
  *) exit 0 ;;
esac
case "$number" in
  *[!0-9]*) exit 0 ;;
esac

# The newest 100 reviews are enough: older ones were reported on earlier beats.
# shellcheck disable=SC2016 # GraphQL variables, not shell expansions.
REVIEWS_QUERY='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviews(last: 100) {
        nodes {
          fullDatabaseId body submittedAt state author { login }
          comments(first: 100) { nodes { replyTo { id } } }
        }
      }
    }
  }
}'

# review_lines <pr-number>
# Print the PR's review lines, or nothing. Each review is read as one line of
# four fields, its kind and submission time first so a stable sort orders them,
# with whitespace inside a field masked. A failed read prints nothing and is
# retried on the next beat.
review_lines() {
  local reviewed=$1 found kind newest at review login
  # shellcheck disable=SC2016 # jq variables, not shell expansions.
  found=$(gh api graphql --hostname "$host" -f query="$REVIEWS_QUERY" \
    -f owner="$owner" -f name="$repo" -F number="$reviewed" \
    --jq '.data.repository.pullRequest.reviews.nodes[]
      | select(.state != "PENDING" and .state != "DISMISSED")
      | (.body // "") as $body
      | (if $body | test("(^|\n)<!-- lookout-fastlane:") then "fastlane-review"
         elif ($body | test("\\S")) or any(.comments.nodes[]; .replyTo == null) then "review-remarks"
         else empty end) as $kind
      | [$kind, (.submittedAt // "0"), .fullDatabaseId, (.author.login // "")]
      | map(tostring | gsub("\\s"; "?")) | join(" ")' \
    2>/dev/null) || return 0
  for kind in fastlane-review review-remarks; do
    newest=$(printf '%s\n' "$found" | grep "^$kind " | sort -s -k2,2 | tail -1)
    [ -n "$newest" ] || continue
    IFS=' ' read -r _ at review login <<< "$newest"
    case "$review" in
      [1-9]*) ;;
      *) continue ;;
    esac
    case "$review" in
      *[!0-9]*) continue ;;
    esac
    [ "${#review}" -le 20 ] || continue
    [ "${#login}" -ge 1 ] && [ "${#login}" -le 39 ] || login=unknown
    case "$login" in
      *[!A-Za-z0-9-]*) login=unknown ;;
    esac
    case "$at" in
      [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-6][0-9]Z) ;;
      *) at=unknown ;;
    esac
    printf '%s https://github.com/%s/%s/pull/%s#pullrequestreview-%s by %s at %s\n' \
      "$kind" "$owner" "$repo" "$reviewed" "$review" "$login" "$at"
  done
}

# Every component is revalidated here rather than trusted from the sidecar, and
# the stored URL must then be exactly reconstructible from those components, so
# a doctored sidecar cannot redirect this poll at another host or project.
case "$provider" in
  github)
    [ "$host" = github.com ] || exit 0
    owner=${path%%/*}
    repo=${path#*/}
    [ "${#owner}" -ge 1 ] && [ "${#owner}" -le 39 ] || exit 0
    case "$owner" in
      *[!A-Za-z0-9-]*|-*|*-|*--*) exit 0 ;;
    esac
    [ "${#repo}" -ge 1 ] && [ "${#repo}" -le 100 ] || exit 0
    case "$repo" in
      .|..|*[!A-Za-z0-9._-]*) exit 0 ;;
    esac
    [ "$url" = "https://github.com/$owner/$repo/pull/$number" ] || exit 0
    state=$(gh pr view "$url" --json state -q .state 2>/dev/null) || exit 0
    [ "$state" = MERGED ] && printf '%s\n' merged
    if [ "$state" = OPEN ]; then
      # $layers holds only the validated numbers above, split on purpose.
      # shellcheck disable=SC2086
      for reviewed in $layers "$number"; do
        review_lines "$reviewed"
      done
      exit 0
    fi
    [ "$state" = CLOSED ] || exit 0
    # gh pr view exposes no closer, so the issue record of the same number is
    # read once, only on this terminal path. A failed read stays silent and is
    # retried on the next beat; an unusable field reads "unknown", because the
    # validated CLOSED state alone is the terminal fact.
    closed=$(gh api --hostname "$host" "repos/$owner/$repo/issues/$number" \
      --jq '"\(.closed_by.login // "") \(.closed_at // "")"' 2>/dev/null) || exit 0
    login=${closed%% *}
    at=${closed#* }
    # A GitHub App closes as "<name>[bot]"; only that suffix may extend a login.
    base=${login%\[bot\]}
    [ "${#base}" -ge 1 ] && [ "${#base}" -le 39 ] || login=unknown
    case "$base" in
      *[!A-Za-z0-9-]*) login=unknown ;;
    esac
    case "$at" in
      [0-9][0-9][0-9][0-9]-[0-1][0-9]-[0-3][0-9]T[0-2][0-9]:[0-5][0-9]:[0-6][0-9]Z) ;;
      *) at=unknown ;;
    esac
    printf 'closed-unmerged %s by %s at %s\n' "$url" "$login" "$at"
    ;;
  gitlab)
    [ "${#host}" -ge 1 ] && [ "${#host}" -le 253 ] || exit 0
    [ "$host" != github.com ] || exit 0
    case "$host" in
      .*|*.|*..*|*[!a-z0-9.-]*) exit 0 ;;
    esac
    [ "${#path}" -ge 3 ] && [ "${#path}" -le 1024 ] || exit 0
    case "$path" in
      /*|*/|*//*) exit 0 ;;
    esac
    # A GitLab project sits under at least one group at no fixed depth, and
    # GitLab reserves the "-" segment as its route separator.
    rest=$path
    segments=0
    while [ -n "$rest" ]; do
      case "$rest" in
        */*) segment=${rest%%/*}; rest=${rest#*/} ;;
        *) segment=$rest; rest= ;;
      esac
      segments=$((segments + 1))
      [ "$segments" -le 20 ] || exit 0
      [ "${#segment}" -ge 1 ] && [ "${#segment}" -le 255 ] || exit 0
      case "$segment" in
        .|..|-*|*.git|*.atom|*[!A-Za-z0-9._-]*) exit 0 ;;
      esac
    done
    [ "$segments" -ge 2 ] || exit 0
    [ "$url" = "https://$host/$path/-/merge_requests/$number" ] || exit 0
    # glab resolves the instance from the project URL passed to -R, so the host
    # comes from the validated record rather than glab's configured default.
    # It cannot take a merge request URL the way gh does: that form shells out
    # to git for the current repository, and the watcher runs in no repository.
    # The state is read from glab's own field output rather than its JSON,
    # because plain glab has no field selector and firstmate does not require a
    # JSON processor; only an exact "merged" wakes, so a changed format or an
    # unreadable merge request stays silent instead of reporting a merge.
    raw=$(glab mr view "$number" -R "https://$host/$path" 2>/dev/null) || exit 0
    state=$(printf '%s\n' "$raw" | sed -n 's/^state:[[:space:]]*//p' | head -1) || exit 0
    [ "$state" = merged ] && printf '%s\n' merged
    ;;
  *) exit 0 ;;
esac
exit 0
