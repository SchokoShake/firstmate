#!/usr/bin/env bash
# The same FM_HOME, first watched by the base (pre-change) firstmate, then by HEAD.
. "$S/drive-lib.sh"
new_home upgrade "$S/base"
set_reviews 1
arm_pr task-a https://github.com/o/r/pull/1
stop_check
FL=$(rv 3001 COMMENTED 2026-12-10T10:00:00Z "$FASTLANE" 9101:new)
RM=$(rv 3002 COMMENTED 2026-12-11T10:00:00Z '' 9102:new)
RP=$(rv 3003 COMMENTED 2026-12-11T12:00:00Z '' 9103:9102)
set_reviews 1 "$FL" "$RM" "$RP"
echo; echo "## before the upgrade: base firstmate surfaces the fastlane review"
beat "base watcher"
show_record task-a
echo; echo "## upgrade: HEAD firstmate, same FM_HOME and state"
TREE="$S/head"
cmp -s "$RUN/home/state/task-a.check.sh" "$TREE/bin/fm-pr-poll.sh" && echo "  (armed check.sh already matches HEAD's poll)" || echo "  (armed check.sh holds base's poll bytes)"
beat "HEAD watcher, beat 1"
beat "HEAD watcher, beat 2"
show_record task-a
