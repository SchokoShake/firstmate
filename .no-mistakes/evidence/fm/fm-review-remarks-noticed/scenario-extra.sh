#!/usr/bin/env bash
. "$S/drive-lib.sh"
TREE="$S/head"
echo "# A. native stack o/r#21 (lower) -> o/r#22 (top): remarks on the lower layer"
new_home stack "$TREE"
lower=https://github.com/o/r/pull/21 top=https://github.com/o/r/pull/22
printf 'window=fm-task-s\npr=%s\npr_stack=%s %s\n' "$top" "$lower" "$top" > "$RUN/home/state/task-s.meta"
(
  . "$TREE/bin/fm-pr-lib.sh"
  fm_pr_poll_prepare "$RUN/home/state" task-s github "$top" github.com o/r 22 "$TREE/bin/fm-pr-poll.sh" && fm_pr_poll_publish_prepared
) || echo "  stack poll publication failed"
printf '%s\n' fm-pr-check-migration-scan-v1 > "$RUN/home/state/.pr-check-migration-scan-v1"
printf '%s\n' fm-pr-check-migration-v1 > "$RUN/home/state/.pr-check-migration-v1"
chmod 0600 "$RUN/home/state/.pr-check-migration-scan-v1" "$RUN/home/state/.pr-check-migration-v1"
stop_check
set_reviews 21 "$(rv 4001 COMMENTED 2026-12-12T09:00:00Z '' 9201:new)"
set_reviews 22 "$(rv 4002 COMMENTED 2026-12-12T10:00:00Z '' 9202:9201)"
beat "remark on lower layer #21, only a reply on top #22"
beat "same reviews"
show_record task-s
grep -c 'api graphql' "$RUN/gh.log" | sed 's/^/  GraphQL reads issued across both beats (2 layers x 2 beats expected): /'

echo; echo "# B. 130 reviews on o/r#1: 129 plain thread replies, then the captain's new remark as the newest"
new_home many "$TREE"
set_reviews 1
arm_pr task-a https://github.com/o/r/pull/1
stop_check
list=()
for i in $(seq 1 129); do list+=("$(rv $((5000+i)) COMMENTED "2026-12-13T$(printf '%02d:%02d' $((i/60)) $((i%60))):00Z" '' $((9300+i)):9300)"); done
list+=("$(rv 5130 COMMENTED 2026-12-14T09:00:00Z '' 9430:new)")
set_reviews 1 "${list[@]}"
beat "130 reviews, newest has a new remark"
grep -c 'api graphql' "$RUN/gh.log" | sed 's/^/  GraphQL reads for that beat: /'

echo; echo "# C. GitHub refuses the GraphQL read (PR record unresolvable) while the PR is OPEN"
new_home readfail "$TREE"
set_reviews 1
arm_pr task-a https://github.com/o/r/pull/1
stop_check
rm -f "$GHEMU_DATA/o/r/1.json"
beat "review read fails"
show_record task-a
set_reviews 1 "$(rv 6001 COMMENTED 2026-12-14T10:00:00Z 'Looks wrong here.')"
beat "read works again on the next beat"
