#!/usr/bin/env bash
# Scenario driver helpers. Every run gets its own FM_HOME under $S/runs/.
set -u
S=${S:?}
export GHEMU_NPM="$S/npm" GHEMU_DIR="$S/emu" GHEMU_NODE=$(command -v node) GHEMU_JQ=$(command -v jq)
BASE_PATH=/usr/bin:/bin:/usr/sbin:/sbin
LOGIN=shipmate   # the one GitHub login the captain and every worker share
FASTLANE='**Fastlane review: 1 decision disagreed** (of 2).\n<!-- lookout-fastlane: decisions=2 agreed=1 disagreed=1 -->\n\n**Decisions** (2)'

# rv <id> <state> <submitted_at> <body JSON-escaped> [<comment>...]  comment: <id>:<in_reply_to|new>
rv() {
  local id=$1 st=$2 at=$3 body=$4 c sep= cs=
  shift 4
  for c in "$@"; do
    if [ "${c#*:}" = new ]; then cs="$cs$sep{\"id\":${c%%:*},\"in_reply_to\":null}"
    else cs="$cs$sep{\"id\":${c%%:*},\"in_reply_to\":${c#*:}}"; fi
    sep=,
  done
  printf '{"id":%s,"login":"%s","body":"%s","state":"%s","submitted_at":"%s","comments":[%s]}' "$id" "$LOGIN" "$body" "$st" "$at" "$cs"
}
# set_reviews <pr-number> <review JSON>...  (oldest first, as GitHub lists them)
set_reviews() {
  local n=$1 sep= r
  shift
  mkdir -p "$GHEMU_DATA/o/r"
  { printf '['; for r in "$@"; do printf '%s%s' "$sep" "$r"; sep=,; done; printf ']\n'; } > "$GHEMU_DATA/o/r/$n.json"
}
# new_home <run-name> <tree> - fresh disposable FM_HOME; arms nothing yet.
new_home() {
  RUN="$S/runs/$1"; TREE=$2
  rm -rf "$RUN"; mkdir -p "$RUN/home/state" "$RUN/home/data" "$RUN/home/config" "$RUN/wt" "$RUN/fakeroot/bin" "$RUN/bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$RUN/fakeroot/bin/fm-guard.sh"; chmod +x "$RUN/fakeroot/bin/fm-guard.sh"
  ln -s "$S/emu/gh" "$RUN/bin/gh"
  export GHEMU_DATA="$RUN/gh" GHEMU_LOG="$RUN/gh.log"
  : > "$GHEMU_LOG"
  mkdir -p "$GHEMU_DATA"
}
# arm_pr <task-id> <url> - record the PR the way firstmate does, via fm-pr-check.sh.
arm_pr() {
  printf 'window=firstmate:fm-%s\nendpoint_task_id=%s\nworktree=%s\nproject=%s\nkind=ship\nmode=no-mistakes\n' \
    "$1" "$1" "$RUN/wt" "$RUN/project" > "$RUN/home/state/$1.meta"
  echo "\$ bin/fm-pr-check.sh $1 $2"
  FM_ROOT_OVERRIDE="$RUN/fakeroot" FM_HOME="$RUN/home" PATH="$RUN/bin:$BASE_PATH" "$TREE/bin/fm-pr-check.sh" "$1" "$2" 2>&1
  echo "  (exit $?)"
}
stop_check() {
  printf '#!/usr/bin/env bash\nprintf "stop-cycle\\n"\n' > "$RUN/home/state/z-stop.check.sh"
  chmod 0700 "$RUN/home/state/z-stop.check.sh"
  FM_HOME="$RUN/home" "$TREE/bin/fm-check-register.sh" z-stop >/dev/null || { echo "register failed"; return 1; }
}
# beat <label> - one bounded watcher cycle with the tree's own watcher, then firstmate's drain + ack.
beat() {
  local label=$1 rc err seq gen
  echo "--- beat: $label   [watcher: ${TREE##*/}]"
  perl -e 'my $pid=fork; die unless defined $pid; if (!$pid) { exec @ARGV } local $SIG{ALRM}=sub { kill "TERM", $pid; waitpid $pid, 0; exit 124 }; alarm 60; waitpid $pid, 0; alarm 0; exit($? >> 8)' \
    env FM_HOME="$RUN/home" FM_ROOT_OVERRIDE="$TREE" FM_CHECK_INTERVAL=0 \
      FM_POLL=0.02 FM_HEARTBEAT=999999 FM_SIGNAL_GRACE=0 PATH="$RUN/bin:$BASE_PATH" "$TREE/bin/fm-watch.sh" \
      > "$RUN/watch.out" 2> "$RUN/watch.err"
  rc=$?
  sed "s#$RUN/home#\$FM_HOME#g" "$RUN/watch.out" | sed 's/^/  watcher> /'
  [ "$rc" -eq 0 ] || { echo "  watcher exit $rc: $(cat "$RUN/watch.err")"; return 1; }
  err="$RUN/drain.err"
  FM_STATE_OVERRIDE="$RUN/home/state" "$TREE/bin/fm-wake-drain.sh" > "$RUN/drain.out" 2> "$err"
  grep -h 'check:' "$RUN/drain.out" "$err" | sed "s#$RUN/home#\$FM_HOME#g" | sed 's/^/  wake queue> /'
  seq=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$err")
  gen=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$err")
  [ -n "$seq" ] && [ -n "$gen" ] || { echo "  (no ack token) drain stderr: $(cat "$err")"; return 1; }
  FM_STATE_OVERRIDE="$RUN/home/state" "$TREE/bin/fm-wake-drain.sh" --ack-through "$seq" --recovery-generation "$gen" >/dev/null 2>&1 \
    || { echo "  ack failed"; return 1; }
}
show_record() {
  echo "  state/$1.pr-review-surfaced:"
  if [ -f "$RUN/home/state/$1.pr-review-surfaced" ]; then sed 's/^/    | /' "$RUN/home/state/$1.pr-review-surfaced"; else echo "    (absent)"; fi
}
