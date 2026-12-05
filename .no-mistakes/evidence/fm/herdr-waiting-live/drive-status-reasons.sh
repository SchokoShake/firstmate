#!/usr/bin/env bash
# drive-status-reasons.sh <target-root> <base-root>
# Validation driver (no-mistakes test phase): stands up one guarded named Herdr
# lab session through bin/fm-herdr-lab.sh, a disposable firstmate home, and a
# focused captain workspace named "helm", then places workers in adversarial
# layouts and runs the real bin/fm-herdr-waiting.sh status from the base commit
# (before) and the target commit (after), then one target reconcile pass, and
# checks that only the eligible worker moved, focus stayed, and helm, the flat
# worker inside helm, a foreign unrecorded workspace, and every journal stayed
# untouched. Every Herdr call goes through the lab helper; teardown verifies
# the default session is unchanged.
set -u
TARGET=$1
BASE=$2
# shellcheck source=/dev/null
. "$TARGET/tests/lib.sh"
HERDR_LAB_HELPER=$TARGET/bin/fm-herdr-lab.sh
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION
REAL_HERDR=$(command -v herdr)
HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot nm-status-drive)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
fm_git_identity fmtest fmtest@example.invalid
FAKEBIN="$TMP_ROOT/fakebin"
HOME_DIR="$TMP_ROOT/home"
STATE="$HOME_DIR/state"
AGENT_DIR="$TMP_ROOT/agent"
mkdir -p "$FAKEBIN" "$STATE" "$HOME_DIR/config" "$HOME_DIR/data" "$AGENT_DIR"
HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name nm-status)
export HERDR_LAB_HELPER HERDR_LAB_SESSION REAL_HERDR HERDR_ORIGINAL_PATH
cleanup() {
  local status=$?
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || status=1
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || fail 'could not provision the named lab session'
echo "# lab session: $HERDR_LAB_SESSION"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] \
  && [ "${args[$flag]}" = --session ] \
  && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do
  case "$arg" in --session|--session=*) exit 9 ;; esac
done
if [ "${1:-}" = --version ]; then
  exec env PATH="$HERDR_ORIGINAL_PATH" "$REAL_HERDR" "$@" --session "$HERDR_LAB_SESSION"
fi
exec env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"
SH
cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" headRefOid "*) printf '%s\n' 0123456789abcdef0123456789abcdef01234567 ;;
  *" baseRefName "*) printf 'main\n' ;;
  *) exit 1 ;;
esac
SH
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/no-mistakes"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/treehouse"
printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/tmux"
cat > "$AGENT_DIR/claude" <<'SH'
#!/bin/sh
printf 'fake claude ready\n'
sleep 100000
SH
chmod +x "$FAKEBIN"/* "$AGENT_DIR/claude"

lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }
production() {  # <root> <command-relative-to-root...>
  local root=$1; shift
  env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" FM_HOME="$HOME_DIR" \
    FM_HERDR_WAITING_SCAN_SECS=0 FM_HERDR_WAITING_QUIET_SECS=60 "$root/$@"
}
focus_of() {
  lab workspace list | jq -r '[.result.workspaces[] | select(.focused == true)] | select(length == 1) | .[0] | "\(.workspace_id) \(.active_tab_id)"'
}
layout() {
  lab workspace list | jq -r '.result.workspaces[] | "\(.workspace_id)\t\(.label)\(if .focused then "\t(focused)" else "" end)"'
}
new_token() {  # <id>: create a fresh version 1 journal and print its token
  (
    # shellcheck source=/dev/null
    . "$TARGET/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_create "$STATE" "$1" >/dev/null || exit 1
    fm_backend_herdr_projection_journal_token "$STATE/$1.herdr-presentation" "$1"
  ) || fail "could not create the presentation journal for $1"
}
title_for() {  # <id> <token>
  (
    # shellcheck source=/dev/null
    . "$TARGET/bin/backends/herdr.sh"
    fm_backend_herdr_projection_workspace_label "$1" "$2"
  )
}
make_ws() {  # <label> <cwd>: print "<ws> <tab> <pane>"
  lab workspace create --cwd "$2" --label "$1" --no-focus \
    | jq -r '"\(.result.workspace.workspace_id) \(.result.tab.tab_id) \(.result.root_pane.pane_id)"'
}
make_tab() {  # <ws> <label> <cwd>: print "<ws> <tab> <pane>"
  lab tab create --workspace "$1" --label "$2" --cwd "$3" \
    | jq -r '"\(.result.tab.workspace_id // "'"$1"'") \(.result.tab.tab_id) \(.result.root_pane.pane_id)"'
}
# record_worker <id> <pr> <ws> <tab> <pane> <arm-pr-watch:yes|no>: start the
# stand-in agent and write this home's records for one idle worker at its PR.
record_worker() {
  local id=$1 pr=$2 ws=$3 tab=$4 pane=$5 arm=$6 wt gen attempt
  wt="$TMP_ROOT/wt-$id"
  [ -d "$wt" ] || fm_git_worktree "$TMP_ROOT/project-$id" "$wt" "fm/$id"
  lab pane run "$pane" "$AGENT_DIR/claude" >/dev/null || fail "could not start the stand-in agent for $id"
  attempt=0
  while [ "$attempt" -lt 60 ]; do
    [ "$(lab agent get "$pane" 2>/dev/null | jq -r '.result.agent.agent_status // empty')" = idle ] && break
    sleep 0.5; attempt=$((attempt + 1))
  done
  [ "$attempt" -lt 60 ] || fail "Herdr never read the stand-in agent for $id as idle"
  printf '%s\n' "window=$HERDR_LAB_SESSION:$pane" "endpoint_task_id=$id" "worktree=$wt" \
    "project=$TMP_ROOT/project-$id" "backend=herdr" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "herdr_session=$HERDR_LAB_SESSION" "herdr_workspace_id=$ws" "herdr_tab_id=$tab" "herdr_pane_id=$pane" \
    > "$STATE/$id.meta"
  gen=$("$TARGET/bin/fm-busy-event.sh" arm "$STATE" "$id") || fail "could not arm the busy record for $id"
  printf 'busy_gen=%s\n' "$gen" >> "$STATE/$id.meta"
  "$TARGET/bin/fm-busy-event.sh" apply "$STATE" "$id" idle --gen "$gen" --source claude-hook --event stop \
    || fail "could not record $id as idle"
  printf 'done: PR https://github.com/o/r/pull/%s checks green\n' "$pr" > "$STATE/$id.status"
  if [ "$arm" = yes ]; then
    production "$TARGET" bin/fm-pr-check.sh "$id" "https://github.com/o/r/pull/$pr" > "$TMP_ROOT/pr-check-$id.out" 2>&1 \
      || fail "could not arm the PR merge watch for $id: $(cat "$TMP_ROOT/pr-check-$id.out")"
  fi
}

# The captain's own focused workspace, named by the captain.
read -r HELM_WS HELM_TAB HELM_PANE <<EOF
$(lab workspace create --cwd "$TMP_ROOT" --label helm --focus \
  | jq -r '"\(.result.workspace.workspace_id) \(.result.tab.tab_id) \(.result.root_pane.pane_id)"')
EOF
[ -n "$HELM_WS" ] || fail 'could not create the helm workspace'
FOCUS_BEFORE="$HELM_WS $HELM_TAB"

# v1a: version 1 journal, alone under its exact token title (eligible).
T=$(new_token v1a); read -r WS TAB PANE <<<"$(make_ws "$(title_for v1a "$T")" "$TMP_ROOT")"
record_worker v1a 11 "$WS" "$TAB" "$PANE" yes; V1A_WS=$WS

# v1flat: version 1 journal, but it runs as a tab inside helm (no workspace carries its title).
T=$(new_token v1flat); read -r WS TAB PANE <<<"$(make_tab "$HELM_WS" fm-v1flat "$TMP_ROOT")"
record_worker v1flat 12 "$HELM_WS" "$TAB" "$PANE" yes; FLAT_TAB=$TAB

# v1ret: version 1 journal, its workspace carries the token under another title.
T=$(new_token v1ret); read -r WS TAB PANE <<<"$(make_ws "renamed by hand · p:$T" "$TMP_ROOT")"
record_worker v1ret 13 "$WS" "$TAB" "$PANE" yes

# v1dup: version 1 journal, two workspaces carry its token title.
T=$(new_token v1dup); read -r WS TAB PANE <<<"$(make_ws "$(title_for v1dup "$T")" "$TMP_ROOT")"
make_ws "copy · p:$T" "$TMP_ROOT" >/dev/null
record_worker v1dup 14 "$WS" "$TAB" "$PANE" yes

# v1else: version 1 journal, the titled workspace exists but the worker runs in another.
T=$(new_token v1else); make_ws "$(title_for v1else "$T")" "$TMP_ROOT" >/dev/null
read -r WS TAB PANE <<<"$(make_ws scratch "$TMP_ROOT")"
record_worker v1else 15 "$WS" "$TAB" "$PANE" yes

# v1tabs: version 1 journal, exact title, but its workspace holds a second tab.
T=$(new_token v1tabs); read -r WS TAB PANE <<<"$(make_ws "$(title_for v1tabs "$T")" "$TMP_ROOT")"
make_tab "$WS" extra "$TMP_ROOT" >/dev/null
record_worker v1tabs 16 "$WS" "$TAB" "$PANE" yes

# v1dec: version 1 journal, exact title, alone, but waiting on the captain's decision.
T=$(new_token v1dec); read -r WS TAB PANE <<<"$(make_ws "$(title_for v1dec "$T")" "$TMP_ROOT")"
record_worker v1dec 17 "$WS" "$TAB" "$PANE" yes
printf 'needs-decision: should the public API keep v1?\n' >> "$STATE/v1dec.status"

# v1nowatch: version 1 journal, exact title, alone, but no armed PR merge watch.
T=$(new_token v1nowatch); read -r WS TAB PANE <<<"$(make_ws "$(title_for v1nowatch "$T")" "$TMP_ROOT")"
record_worker v1nowatch 18 "$WS" "$TAB" "$PANE" no

# v2other: version 2 journal bound to a different pane than the one it runs in.
T=$(new_token v2other); read -r WS TAB PANE <<<"$(make_ws "$(title_for v2other "$T")" "$TMP_ROOT")"
read -r OWS OTAB OPANE <<<"$(make_ws decoy "$TMP_ROOT")"
(
  # shellcheck source=/dev/null
  . "$TARGET/bin/backends/herdr.sh"
  fm_backend_herdr_projection_journal_bind "$STATE/v2other.herdr-presentation" v2other "$(cd "$HOME_DIR" && pwd -P)" \
    "$HERDR_LAB_SESSION" "$OWS" "$OTAB" "$OPANE" "$HELM_WS" firstmate "$(title_for v2other "$T")" fm-v2other
) || fail 'could not bind the v2other journal'
record_worker v2other 19 "$WS" "$TAB" "$PANE" yes

# nojournal: a worker with no presentation record at all, alone in a workspace.
read -r WS TAB PANE <<<"$(make_ws "fm-nojournal" "$TMP_ROOT")"
record_worker nojournal 20 "$WS" "$TAB" "$PANE" yes

# A foreign home's projected worker workspace this home does not record.
read -r FOREIGN_WS _ _ <<<"$(make_ws "└ z9 · p:ForeignTokenForeignTokenAB" "$TMP_ROOT")"

touch -t 202001010000 "$STATE"/*.meta "$STATE"/*.status
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'helm does not hold focus after setup'
for f in "$STATE"/*.herdr-presentation; do sha256sum "$f"; done > "$TMP_ROOT/journals.before"
for f in "$STATE"/*.meta; do grep -v '^busy' "$f" | sha256sum | sed "s|-|$(basename "$f")|"; done > "$TMP_ROOT/meta.before"

echo
echo "## Lab layout (workspace_id, title), before any pass"
layout
echo
echo "## BEFORE: base 53b0dad bin/fm-herdr-waiting.sh status"
production "$BASE" bin/fm-herdr-waiting.sh status 2>&1 | sort
echo
echo "## AFTER: target 9eeb005 bin/fm-herdr-waiting.sh status"
production "$TARGET" bin/fm-herdr-waiting.sh status 2>&1 | sort | tee "$TMP_ROOT/after.status"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'status moved the captain focus'

expect() {  # <id> <reason>
  grep -qxF "$1: visible - $2" "$TMP_ROOT/after.status" \
    && echo "ok - $1 reads: $2" || fail "$1 did not read '$2': $(grep "^$1:" "$TMP_ROOT/after.status")"
}
echo
echo "## Checks on the AFTER status"
expect v1a 'ready to park on the next pass'
expect v1flat 'no workspace carries its presentation title'
expect v1ret 'its workspace title does not match its presentation record'
expect v1dup 'more than one workspace carries its presentation title'
expect v1else 'it runs outside the workspace carrying its presentation title'
expect v1tabs 'its workspace holds more than its own tab'
expect v1dec 'it has an open decision (needs-decision)'
expect v1nowatch 'it has no armed PR merge watch'
expect v2other 'its presentation record does not name where it runs'
expect nojournal 'it has no presentation record'
if grep -q 'not alone in its own presentation workspace' "$TMP_ROOT/after.status"; then
  fail 'the false reason survived the fix'
else
  echo 'ok - no worker reads the false "not alone in its own presentation workspace"'
fi

echo
echo "## AFTER: target reconcile pass"
production "$TARGET" bin/fm-herdr-waiting.sh reconcile 2>&1 | tee "$TMP_ROOT/reconcile.out"
echo
echo "## Lab layout after the reconcile pass"
layout
echo
echo "## target status after the reconcile pass"
production "$TARGET" bin/fm-herdr-waiting.sh status 2>&1 | sort | tee "$TMP_ROOT/after2.status"

echo
echo "## Checks after the reconcile pass"
[ "$(grep -c '^parked ' "$TMP_ROOT/reconcile.out")" = 1 ] && grep -q '^parked v1a (PR 11 merge)' "$TMP_ROOT/reconcile.out" \
  && echo 'ok - exactly one worker parked, and it is the eligible version 1 worker v1a' \
  || fail "reconcile parked the wrong set: $(cat "$TMP_ROOT/reconcile.out")"
grep -q '^v1a: parked in ' "$TMP_ROOT/after2.status" && echo 'ok - status reports v1a parked' || fail 'v1a not reported parked'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] && echo 'ok - captain focus stayed on helm' || fail 'reconcile moved the captain focus'
[ "$(lab workspace list | jq -r --arg w "$HELM_WS" '.result.workspaces[] | select(.workspace_id == $w) | .label')" = helm ] \
  && echo 'ok - helm keeps its name' || fail 'helm was renamed'
lab tab list --workspace "$HELM_WS" | jq -e --arg t "$FLAT_TAB" 'any(.result.tabs[]; .tab_id == $t)' >/dev/null \
  && echo 'ok - the flat worker tab inside helm was not moved' || fail 'the flat worker tab left helm'
lab workspace list | jq -e --arg w "$FOREIGN_WS" 'any(.result.workspaces[]; .workspace_id == $w)' >/dev/null \
  && echo "ok - the foreign home's unrecorded workspace is untouched" || fail 'the foreign workspace was touched'
lab workspace list | jq -e --arg w "$V1A_WS" 'any(.result.workspaces[]; .workspace_id == $w)' >/dev/null \
  && fail "v1a's emptied workspace outlived the park" || echo "ok - v1a's emptied own workspace closed"
for f in "$STATE"/*.herdr-presentation; do sha256sum "$f"; done > "$TMP_ROOT/journals.after"
cmp -s "$TMP_ROOT/journals.before" "$TMP_ROOT/journals.after" \
  && echo 'ok - every presentation journal is byte-identical (no version 1 journal rewritten)' \
  || fail "a journal changed: $(diff "$TMP_ROOT/journals.before" "$TMP_ROOT/journals.after")"
for f in "$STATE"/*.meta; do grep -v '^busy' "$f" | sha256sum | sed "s|-|$(basename "$f")|"; done > "$TMP_ROOT/meta.after"
diff "$TMP_ROOT/meta.before" "$TMP_ROOT/meta.after" | grep '^[<>]' | grep -v 'v1a.meta' \
  && fail 'a worker that must stay visible had its endpoint rewritten' \
  || echo 'ok - only v1a had its endpoint rewritten; every visible worker kept its metadata'
echo '# all checks passed'
