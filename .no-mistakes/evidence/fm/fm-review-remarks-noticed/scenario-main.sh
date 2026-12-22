#!/usr/bin/env bash
# One worker PR (o/r#1), every review from the one shared login "shipmate".
. "$S/drive-lib.sh"
tree=$1
new_home "main-${tree##*/}" "$tree"
set_reviews 1
arm_pr task-a https://github.com/o/r/pull/1
stop_check
REPLY1=$(rv 2001 COMMENTED 2026-12-15T09:00:00Z '' 9001:8000)                 # worker: plain reply in an existing thread
APPROVE=$(rv 2002 APPROVED 2026-12-15T09:30:00Z '')                            # bare approval, no text, no remark
PENDING=$(rv 2003 PENDING 2026-12-15T09:40:00Z 'Draft: fix this' 9002:new)     # unsent draft with text and a remark
DISMISSED=$(rv 2004 DISMISSED 2026-12-15T10:00:00Z 'Change this' 9003:new)     # withdrawn review
BLANK=$(rv 2009 COMMENTED 2026-12-15T10:30:00Z '  \n\t ' 9008:8000)            # whitespace-only body + reply
REMARK=$(rv 2005 COMMENTED 2026-12-15T11:00:00Z '' 9004:8000 9005:new)         # captain: no body, one NEW inline remark (and a reply)
REPLY2=$(rv 2006 COMMENTED 2026-12-15T12:00:00Z '' 9006:9005)                  # worker replies to the captain's remark
FASTLANE_R=$(rv 2008 COMMENTED 2026-12-15T20:00:00Z "$FASTLANE" 9007:new)      # Lookout fastlane review
TEXT=$(rv 2007 COMMENTED 2026-12-16T08:00:00Z 'Please rename the helper before merging.')  # captain: body text only

echo; echo "## 1. no reviews"
beat "PR open, no reviews"
echo; echo "## 2. adversarial: only things that must stay silent (shared login on all of them)"
set_reviews 1 "$REPLY1" "$APPROVE" "$PENDING" "$DISMISSED" "$BLANK"
beat "worker thread reply + bare approval + pending + dismissed + whitespace-only body"
echo; echo "## 3. captain leaves one new inline remark (review body empty)"
set_reviews 1 "$REPLY1" "$APPROVE" "$PENDING" "$DISMISSED" "$BLANK" "$REMARK"
beat "captain review 2005 with a new remark"
show_record task-a
echo; echo "## 4. worker replies in the captain's thread; next beat"
set_reviews 1 "$REPLY1" "$APPROVE" "$PENDING" "$DISMISSED" "$BLANK" "$REMARK" "$REPLY2"
beat "worker reply 2006 after the handled review"
echo; echo "## 5. a fastlane review is published, then a newer text-only ordinary review, before the next beat"
set_reviews 1 "$REPLY1" "$APPROVE" "$PENDING" "$DISMISSED" "$BLANK" "$REMARK" "$REPLY2" "$FASTLANE_R" "$TEXT"
beat "fastlane 2008 + newer ordinary 2007 (beat a)"
beat "same reviews (beat b)"
show_record task-a
echo; echo "## 6. nothing new"
beat "same reviews again"
show_record task-a
