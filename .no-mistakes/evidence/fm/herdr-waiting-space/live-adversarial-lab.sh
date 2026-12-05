#!/usr/bin/env bash
# Test-phase live drive of the Herdr waiting space on a real Herdr, through the
# guarded lab helper on one named non-default session (never the default one).
# Covers the adversarial cases the shipped e2e does not: busy and owner-waiting
# workers stay visible, two workers share one waiting workspace, a parked
# worker whose wait turns into an owner decision comes back, fm-control.sh
# returns a parked worker, the last leaver closes the space, a secondmate home
# gets its own labelled space and neither home touches the other's or helm,
# the watcher reports a misspelt switch once per pass and brings workers back,
# and a refused move (fault injected on `pane move` only) leaves the worker
# where it was and the watcher's triage log says why.
set -u
EVIDENCE=~/.no-mistakes/evidence/01M93SDQC4MX18N0EHZAKJDSV6
WT_ROOT={run-worktree}
# shellcheck source=/dev/null
. "$WT_ROOT/tests/lib.sh"
HERDR_LAB_HELPER=$ROOT/bin/fm-herdr-lab.sh
unset HERDR_ENV HERDR_PANE_ID HERDR_TAB_ID HERDR_WORKSPACE_ID HERDR_SOCKET_PATH HERDR_SESSION HERDR_BIN_PATH
REAL_HERDR=$(command -v herdr)
HERDR_ORIGINAL_PATH=$PATH
TMP_ROOT=$(fm_test_tmproot fm-hw-live)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
fm_git_identity fmtest fmtest@example.invalid
FAKEBIN="$TMP_ROOT/fakebin"
AGENT_DIR="$TMP_ROOT/agent"
H1="$TMP_ROOT/home1"
H2="$TMP_ROOT/home2"
FAULT="$TMP_ROOT/refuse-pane-move"
mkdir -p "$FAKEBIN" "$AGENT_DIR"
for h in "$H1" "$H2"; do mkdir -p "$h/state" "$h/config" "$h/data"; done
printf 'sm1\n' > "$H2/.fm-secondmate-home"

HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name fm-hw-live)
export HERDR_LAB_HELPER HERDR_LAB_SESSION REAL_HERDR HERDR_ORIGINAL_PATH FAULT
WATCH_PID=
cleanup() {
  local status=$?
  if [ -n "$WATCH_PID" ]; then kill -- "-$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; fi
  env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION" || status=1
  fm_test_cleanup
  exit "$status"
}
trap cleanup EXIT
"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION" || fail 'could not provision the named lab session'
echo "lab session: $HERDR_LAB_SESSION"

# Same transport shim as tests/fm-herdr-waiting-e2e.test.sh, plus one fault:
# while $FAULT exists, `pane move` answers with a Herdr error object.
cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
args=("$@")
last=$((${#args[@]} - 1))
flag=$((last - 1))
if [ "${#args[@]}" -ge 2 ] && [ "${args[$flag]}" = --session ] && [ "${args[$last]}" = "$HERDR_LAB_SESSION" ]; then
  unset "args[$last]" "args[$flag]"
fi
set -- "${args[@]}"
for arg in "$@"; do case "$arg" in --session|--session=*) exit 9 ;; esac; done
if [ "${1:-}" = --version ]; then
  exec env PATH="$HERDR_ORIGINAL_PATH" "$REAL_HERDR" "$@" --session "$HERDR_LAB_SESSION"
fi
if [ -e "$FAULT" ] && [ "${1:-} ${2:-}" = "pane move" ]; then
  printf '{"error":{"code":"pane_move_refused","message":"lab fault injection"}}\n'
  exit 1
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
for t in no-mistakes treehouse tmux; do printf '#!/usr/bin/env bash\nexit 0\n' > "$FAKEBIN/$t"; done
cat > "$FAKEBIN/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 0 (showing first 0)" "pull_requests[]: []" ;;
  *) exit 1 ;;
esac
SH
cat > "$AGENT_DIR/claude" <<'SH'
#!/bin/sh
i=1
while [ "$i" -le 10 ]; do printf 'worker scrollback line %s\n' "$i"; i=$((i + 1)); done
printf 'fake claude ready\n'
sleep 100000
SH
chmod +x "$FAKEBIN"/* "$AGENT_DIR/claude"

lab() { env PATH="$HERDR_ORIGINAL_PATH" "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" "$@"; }
prod() {  # <home> <command...>
  local home=$1; shift
  env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" FM_HOME="$home" \
    FM_HERDR_WAITING_SCAN_SECS="${SCAN:-0}" FM_HERDR_WAITING_QUIET_SECS="${QUIET:-60}" "$@"
}
mv_() { grep "^$3=" "$1/state/$2.meta" | cut -d= -f2-; }
focus_of() { lab workspace list | jq -r '[.result.workspaces[] | select(.focused == true)] | .[0] | "\(.workspace_id) \(.active_tab_id)"'; }
ws_label() { lab workspace list | jq -r --arg w "$1" '.result.workspaces[] | select(.workspace_id == $w) | .label'; }
ws_by_label() { lab workspace list | jq -r --arg l "$1" '[.result.workspaces[] | select(.label == $l) | .workspace_id] | join(" ")'; }
tab_labels() { lab tab list --workspace "$1" | jq -r '[.result.tabs[].label] | sort | join(" | ")'; }
pane_where() { lab pane get "$1" | jq -r '.result.pane | "\(.workspace_id) \(.tab_id) \(.terminal_id)"'; }
snapshot() { echo "--- Herdr workspaces in the lab session ($1):"; lab workspace list | jq -r '.result.workspaces[] | "  \(.workspace_id)  \(.label)"' ; }

ANCHOR=$(lab workspace create --cwd "$TMP_ROOT" --label firstmate --focus) || fail 'no captain workspace'
ANCHOR_WS=$(printf '%s' "$ANCHOR" | jq -r '.result.workspace.workspace_id')
FOCUS_BEFORE="$ANCHOR_WS $(printf '%s' "$ANCHOR" | jq -r '.result.tab.tab_id')"

declare -A LABEL TERMID
add_worker() {  # <home> <id> <pr> <parent-ws> <parent-label>
  local home=$1 id=$2 pr=$3 token label out ws tab pane gen real i
  real=$(cd "$home" && pwd -P)
  fm_git_worktree "$TMP_ROOT/project-$id" "$TMP_ROOT/wt-$id" "fm/$id" || fail "worktree $id"
  token=$( . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_create "$home/state" "$id" >/dev/null || exit 1
    fm_backend_herdr_projection_journal_token "$home/state/$id.herdr-presentation" "$id") || fail "journal $id"
  label="└ $id · p:$token"
  out=$(lab workspace create --cwd "$TMP_ROOT/wt-$id" --label "$label" --no-focus) || fail "workspace $id"
  ws=$(printf '%s' "$out" | jq -r '.result.workspace.workspace_id')
  tab=$(printf '%s' "$out" | jq -r '.result.tab.tab_id')
  pane=$(printf '%s' "$out" | jq -r '.result.root_pane.pane_id')
  ( . "$ROOT/bin/backends/herdr.sh"
    fm_backend_herdr_projection_journal_bind "$home/state/$id.herdr-presentation" "$id" "$real" \
      "$HERDR_LAB_SESSION" "$ws" "$tab" "$pane" "$4" "$5" "$label" "fm-$id" ) || fail "bind $id"
  lab pane run "$pane" "$AGENT_DIR/claude" >/dev/null || fail "agent $id"
  i=0
  while [ "$i" -lt 60 ]; do
    [ "$(lab agent get "$pane" 2>/dev/null | jq -r '.result.agent.agent_status // empty')" = idle ] && break
    sleep 0.5; i=$((i + 1))
  done
  [ "$i" -lt 60 ] || fail "Herdr never read $id idle"
  printf '%s\n' "window=$HERDR_LAB_SESSION:$pane" "endpoint_task_id=$id" "worktree=$TMP_ROOT/wt-$id" \
    "project=$TMP_ROOT/project-$id" backend=herdr harness=claude kind=ship mode=no-mistakes \
    "herdr_session=$HERDR_LAB_SESSION" "herdr_workspace_id=$ws" "herdr_tab_id=$tab" "herdr_pane_id=$pane" \
    > "$home/state/$id.meta"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$home/state" "$id") || fail "arm $id"
  printf 'busy_gen=%s\n' "$gen" >> "$home/state/$id.meta"
  "$ROOT/bin/fm-busy-event.sh" apply "$home/state" "$id" idle --gen "$gen" --source claude-hook --event stop || fail "idle $id"
  printf 'done: PR https://github.com/o/r/pull/%s checks green\n' "$pr" > "$home/state/$id.status"
  prod "$home" "$ROOT/bin/fm-pr-check.sh" "$id" "https://github.com/o/r/pull/$pr" >/dev/null 2>&1 || fail "pr watch $id"
  touch -t 202001010000 "$home/state/$id.meta" "$home/state/$id.status"
  LABEL[$id]=$label
  TERMID[$id]=$(lab pane get "$pane" | jq -r '.result.pane.terminal_id')
}
# The layout spawn produces: each parent followed by its own children, then helm.
add_worker "$H1" t1 7 "$ANCHOR_WS" firstmate
add_worker "$H1" t2 8 "$ANCHOR_WS" firstmate
add_worker "$H1" t3 9 "$ANCHOR_WS" firstmate
ANCHOR2_WS=$(lab workspace create --cwd "$TMP_ROOT" --label 2ndmate-sm1 --no-focus | jq -r '.result.workspace.workspace_id')
add_worker "$H2" u1 11 "$ANCHOR2_WS" 2ndmate-sm1
HELM=$(lab workspace create --cwd "$TMP_ROOT" --label helm --no-focus) || fail 'no helm workspace'
HELM_WS=$(printf '%s' "$HELM" | jq -r '.result.workspace.workspace_id')
HELM_PANE=$(printf '%s' "$HELM" | jq -r '.result.root_pane.pane_id')
HELM_BEFORE=$(pane_where "$HELM_PANE")
# t2 owes the owner a decision; t3 is busy per the busy contract.
printf 'needs-decision: squash or rebase before the merge?\n' >> "$H1/state/t2.status"
touch -t 202001010000 "$H1/state/t2.status"
"$ROOT/bin/fm-busy-event.sh" apply "$H1/state" t3 busy --current-gen --source claude-hook --event prompt-submit || fail 'busy t3'
touch -t 202001010000 "$H1/state/t3.meta"
snapshot 'setup'

echo '=== S6 guards: only the idle PR-waiting worker parks'
OUT=$(prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "reconcile home1: $OUT"
[ "$OUT" = 'parked t1 (PR 7 merge)' ] || fail "expected only t1 to park: $OUT"
W1=$(mv_ "$H1" t1 herdr_workspace_id)
[ "$(ws_label "$W1")" = '⏸ waiting' ] || fail 't1 not in ⏸ waiting'
for id in t2 t3; do
  [ "$(ws_label "$(mv_ "$H1" "$id" herdr_workspace_id)")" = "${LABEL[$id]}" ] || fail "$id left its own workspace"
  [ ! -e "$H1/state/$id.herdr-waiting" ] || fail "$id has a waiting record"
done
STATUS=$(prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1); echo "$STATUS"
case "$STATUS" in *'t2: visible - its last status is needs-decision'*|*'t2: visible - it has an open decision'*) ;; *) fail "t2 blocker not named" ;; esac
case "$STATUS" in *'t3: visible - the busy contract reads busy'*|*'t3: visible - its'*) ;; *) fail "t3 blocker not named" ;; esac
pass 'S6: a decision-owed worker and a busy worker stay visible; only the idle PR-waiting worker parks'

echo '=== S12 secondmate home: its own labelled space; neither home touches the other'
OUT=$(prod "$H2" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "reconcile home2: $OUT"
[ "$OUT" = 'parked u1 (PR 11 merge)' ] || fail "u1 did not park: $OUT"
WU=$(mv_ "$H2" u1 herdr_workspace_id)
[ "$(ws_label "$WU")" = '⏸ waiting · 2ndmate-sm1' ] || fail "u1 waiting label: $(ws_label "$WU")"
[ "$WU" != "$W1" ] || fail 'both homes share one waiting workspace'
[ "$(tab_labels "$W1")" = 't1 · PR 7 merge' ] || fail "home1 space changed: $(tab_labels "$W1")"
[ "$(tab_labels "$WU")" = 'u1 · PR 11 merge' ] || fail "home2 tab: $(tab_labels "$WU")"
pass "S12: a secondmate home parks into '⏸ waiting · 2ndmate-sm1', separate from the primary's '⏸ waiting'"

echo '=== S7 shared space: a second worker joins the same waiting workspace'
"$ROOT/bin/fm-busy-event.sh" apply "$H1/state" t3 idle --current-gen --source claude-hook --event stop || fail 'idle t3'
touch -t 202001010000 "$H1/state/t3.meta" "$H1/state/t3.status"
OUT=$(prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "reconcile home1: $OUT"
[ "$OUT" = 'parked t3 (PR 9 merge)' ] || fail "t3 did not park: $OUT"
[ "$(mv_ "$H1" t3 herdr_workspace_id)" = "$W1" ] || fail 't3 parked into a different workspace'
[ "$(tab_labels "$W1")" = 't1 · PR 7 merge | t3 · PR 9 merge' ] || fail "shared tabs: $(tab_labels "$W1")"
[ "$(ws_by_label '⏸ waiting')" = "$W1" ] || fail 'more than one ⏸ waiting workspace'
[ "$(pane_where "$(mv_ "$H1" t3 herdr_pane_id)")" = "$W1 $(mv_ "$H1" t3 herdr_tab_id) ${TERMID[t3]}" ] || fail 't3 terminal changed'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'focus moved'
snapshot 'two parked in home1, one in home2'
pass 'S7: two workers of one home share one ⏸ waiting workspace, one labelled tab each, same terminals, focus kept'

echo '=== S6b a parked worker whose wait turns into an owner decision comes back'
printf 'needs-decision: the reviewer asks for a rename; ok?\n' >> "$H1/state/t3.status"
OUT=$(prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "reconcile home1: $OUT"
case "$OUT" in 'returned t3 (it wrote a new status (needs-decision))') ;; *) fail "t3 did not return: $OUT" ;; esac
R3=$(mv_ "$H1" t3 herdr_workspace_id)
[ "$(ws_label "$R3")" = "${LABEL[t3]}" ] || fail 't3 not back under its label'
[ "$(tab_labels "$R3")" = 'fm-t3' ] || fail 't3 tab label'
lab workspace list | jq -e --arg p "$ANCHOR_WS" --arg w "$R3" --arg n "$ANCHOR2_WS" '[.result.workspaces[].workspace_id] | (index($p)) as $pi | (index($w)) as $wi | (index($n)) as $ni | $pi < $wi and $wi < $ni' >/dev/null \
  || fail 't3 did not come back inside its parent block'
[ "$(pane_where "$(mv_ "$H1" t3 herdr_pane_id)")" = "$R3 $(mv_ "$H1" t3 herdr_tab_id) ${TERMID[t3]}" ] || fail 't3 terminal changed on return'
[ "$(tab_labels "$W1")" = 't1 · PR 7 merge' ] || fail "waiting space should still hold t1: $(tab_labels "$W1")"
pass 'S6b: a parked worker that writes needs-decision returns to its own labelled workspace; the space stays for the other worker'

echo '=== S9 control: a lifecycle verb brings a parked worker back first; the last leaver closes the space'
P1_BEFORE=$(mv_ "$H1" t1 herdr_pane_id)
prod "$H1" "$ROOT/bin/fm-control.sh" t1 interrupt > "$TMP_ROOT/control.out" 2>&1; RC=$?
echo "fm-control.sh t1 interrupt exit=$RC"; sed 's/^/  /' "$TMP_ROOT/control.out"
R1=$(mv_ "$H1" t1 herdr_workspace_id)
[ "$(mv_ "$H1" t1 herdr_pane_id)" != "$P1_BEFORE" ] || fail 'control did not return t1'
[ "$(ws_label "$R1")" = "${LABEL[t1]}" ] || fail 't1 not back under its label after control'
[ "$(mv_ "$H1" t1 window)" = "$HERDR_LAB_SESSION:$(mv_ "$H1" t1 herdr_pane_id)" ] || fail 'window= did not follow'
[ "$(pane_where "$(mv_ "$H1" t1 herdr_pane_id)")" = "$R1 $(mv_ "$H1" t1 herdr_tab_id) ${TERMID[t1]}" ] || fail 't1 terminal changed'
[ -z "$(ws_by_label '⏸ waiting')" ] || fail 'the emptied waiting workspace outlived its last tab'
[ "$(ws_label "$WU")" = '⏸ waiting · 2ndmate-sm1' ] || fail "home1 activity touched home2's waiting space"
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'focus moved'
pass "S9: fm-control.sh interrupt returned the parked worker before acting (exit $RC); the last leaver closed '⏸ waiting'"

run_watcher() {  # <home> <grep-pattern> <log-label> [env...]
  local home=$1 pat=$2 name=$3 i=0; shift 3
  rm -f "$home/state/.watch.lock" 2>/dev/null
  setsid env PATH="$FAKEBIN:$HERDR_ORIGINAL_PATH" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 \
    FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$@" "$ROOT/bin/fm-watch.sh" > "$TMP_ROOT/$name.out" 2>&1 &
  WATCH_PID=$!
  while [ "$i" -lt 200 ] && ! grep -q "$pat" "$home/state/.watch-triage.log" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  sleep 3   # let any further cycles run, so a repeated warning would show
  kill -- "-$WATCH_PID" 2>/dev/null; wait "$WATCH_PID" 2>/dev/null; WATCH_PID=
  cp "$TMP_ROOT/$name.out" "$EVIDENCE/$name.watcher-stdout.txt" 2>/dev/null
  cp "$home/state/.watch-triage.log" "$EVIDENCE/$name.watch-triage.log" 2>/dev/null
}

echo '=== S8 switch: a misspelt value warns once per pass and brings parked workers back'
touch -t 202001010000 "$H1/state/t1.meta" "$H1/state/t1.herdr-waiting-hold" "$H1/state/t1.status"
OUT=$(prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "re-park: $OUT"
[ "$OUT" = 'parked t1 (PR 7 merge)' ] || fail "t1 did not re-park: $OUT"
printf 'of\n' > "$H1/config/herdr-waiting-space"
rm -f "$H1/state/.herdr-waiting-scan" "$H1/state/.watch-triage.log"
touch "$H1/state/t1.status" "$H1/state/t2.status" "$H1/state/t3.status"
run_watcher "$H1" 'returned t1' watch-typo
echo '--- watcher triage log (misspelt switch):'; grep 'herdr waiting' "$H1/state/.watch-triage.log" | sed 's/^/  /'
grep -q 'herdr waiting space: returned t1 (the waiting space was switched off)' "$H1/state/.watch-triage.log" || fail 'watcher did not return t1'
N=$(grep -c 'unrecognized value "of"' "$H1/state/.watch-triage.log")
P=$(grep -c 'herdr waiting space: returned' "$H1/state/.watch-triage.log")
[ "$N" = 1 ] || fail "misspelt switch warned $N times in one watch window (3 tasks visited)"
[ -z "$(ws_by_label '⏸ waiting')" ] || fail 'waiting space survived the switch-off return'
pass "S8: with config 'of' the watcher's pass logged the unrecognized value once (3 tasks) and brought t1 back"

echo '=== S8b switch off: nothing parks'
printf 'off\n' > "$H1/config/herdr-waiting-space"
OUT=$(QUIET=1 prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1)
[ -z "$OUT" ] || fail "switch off still acted: $OUT"
prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1 | sed 's/^/  /'
prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" status 2>&1 | grep -q '^switch: off' || fail 'status does not report off'
pass 'S8b: with config off an eligible worker stays visible'

echo '=== S10 refused park: the worker stays exactly where it was and the watcher logs why'
rm -f "$H1/config/herdr-waiting-space" "$H1/state/.herdr-waiting-scan" "$H1/state/.watch-triage.log"
touch "$FAULT"
META_BEFORE=$(cat "$H1/state/t1.meta"); WS_BEFORE=$(mv_ "$H1" t1 herdr_workspace_id)
touch "$H1/state/t1.status"; sleep 2
# The earlier watch queued wakes for t2/t3's needs-decision lines; firstmate
# would have drained them, and an undrained queue ends the next watch at once.
# A watcher restarted after a kill first re-surfaces its downtime once
# ("check: rearm-resurface") and ends that cycle; restart it as firstmate does.
for attempt in 1 2 3; do
  if [ -s "$H1/state/.wake-queue" ]; then
    echo "--- attempt $attempt: wake queue drained as firstmate would:"; cut -f3- "$H1/state/.wake-queue" | cut -c1-60 | sed 's/^/  /'
    cat "$H1/state/.wake-queue" >> "$H1/state/.wake-queue.drained"; rm -f "$H1/state/.wake-queue"
  fi
  # Killing the earlier watch left its downtime marker, which makes every
  # restart re-surface and end its cycle; clear it as a recovered home would.
  rm -f "$H1/state/.watcher-down"
  run_watcher "$H1" 'refused' "watch-refused-$attempt" FM_HERDR_WAITING_QUIET_SECS=1
  echo "--- attempt $attempt watcher stdout: $(head -c 200 "$TMP_ROOT/watch-refused-$attempt.out" | tr '\n' ' ')"
  grep -q refused "$H1/state/.watch-triage.log" 2>/dev/null && break
done
echo '--- watcher triage log (refused park):'; grep 'herdr waiting' "$H1/state/.watch-triage.log" | sed 's/^/  /'
grep -q 'herdr waiting space: warning: t1: the move into the waiting space was refused (pane_move_refused); it stays in its own workspace' \
  "$H1/state/.watch-triage.log" || fail 'watcher did not log why the park was refused'
[ "$(cat "$H1/state/t1.meta")" = "$META_BEFORE" ] || fail 'a refused park changed the endpoint'
[ "$(pane_where "$(mv_ "$H1" t1 herdr_pane_id)")" = "$WS_BEFORE $(mv_ "$H1" t1 herdr_tab_id) ${TERMID[t1]}" ] || fail 'refused park moved the pane'
[ "$(ws_label "$WS_BEFORE")" = "${LABEL[t1]}" ] || fail 'own workspace changed'
[ ! -e "$H1/state/t1.herdr-waiting" ] || fail 'a refused park left a waiting record'
[ -z "$(ws_by_label '⏸ waiting')" ] || fail 'a refused park left a waiting workspace'
pass 'S10: a refused park leaves t1 in its own workspace with an unchanged endpoint and no record; the triage log names pane_move_refused'

echo '=== S10b refused return: a parked worker stays parked and the owner says why'
rm -f "$FAULT"
OUT=$(QUIET=1 prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" reconcile 2>&1); echo "park: $OUT"
[ "$OUT" = 'parked t1 (PR 7 merge)' ] || fail "t1 did not park: $OUT"
touch "$FAULT"
META_BEFORE=$(cat "$H1/state/t1.meta"); PW=$(mv_ "$H1" t1 herdr_workspace_id)
prod "$H1" "$ROOT/bin/fm-herdr-waiting.sh" return t1 > "$TMP_ROOT/ret.out" 2> "$TMP_ROOT/ret.err"; RC=$?
echo "return exit=$RC stderr: $(cat "$TMP_ROOT/ret.err")"
[ "$RC" = 1 ] || fail "refused return exit $RC"
grep -q 'the move back out of the waiting space was refused (pane_move_refused); it stays parked' "$TMP_ROOT/ret.err" || fail 'no reason'
[ "$(cat "$H1/state/t1.meta")" = "$META_BEFORE" ] || fail 'refused return changed the endpoint'
[ "$(pane_where "$(mv_ "$H1" t1 herdr_pane_id)")" = "$PW $(mv_ "$H1" t1 herdr_tab_id) ${TERMID[t1]}" ] || fail 'refused return moved the pane'
grep -q '^phase=parked$' "$H1/state/t1.herdr-waiting" || fail 'record not back to parked'
rm -f "$FAULT"
pass 'S10b: a refused return exits 1 naming pane_move_refused; the worker stays parked at its recorded endpoint'

echo '=== S11 scope: helm and the other home were never touched'
[ "$(pane_where "$HELM_PANE")" = "$HELM_BEFORE" ] || fail 'helm pane changed'
[ "$(ws_label "$HELM_WS")" = helm ] || fail 'helm label changed'
[ "$(ws_label "$WU")" = '⏸ waiting · 2ndmate-sm1' ] && [ "$(tab_labels "$WU")" = 'u1 · PR 11 merge' ] || fail 'home2 space changed'
[ "$(pane_where "$(mv_ "$H2" u1 herdr_pane_id)")" = "$WU $(mv_ "$H2" u1 herdr_tab_id) ${TERMID[u1]}" ] || fail 'u1 moved'
[ "$(focus_of)" = "$FOCUS_BEFORE" ] || fail 'focus moved'
snapshot 'final'
pass 'S11: helm and the secondmate home waiting space were untouched across every home1 pass; captain focus never moved'
