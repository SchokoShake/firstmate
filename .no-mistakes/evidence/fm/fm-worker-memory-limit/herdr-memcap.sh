#!/usr/bin/env bash
# Live check: the per-worker memory cap on the Herdr backend, through the real
# fm-spawn.sh / fm-control.sh, in an isolated fm-lab-* Herdr session driven only
# through bin/fm-herdr-lab.sh. Every hog is bounded (600 MB, 60 s, ulimit -v 1 GB)
# and runs under a 200M cap.
set -u
W={run-worktree}
# shellcheck source=/dev/null
. "$W/tests/lib.sh"
unset FM_WORKER_MEMORY_MAX
export SHELL=/bin/bash
# shellcheck source=/dev/null
. "$ROOT/tests/herdr-test-safety.sh"

LAB_HELPER=$ROOT/bin/fm-herdr-lab.sh
ORIGINAL_PATH=$PATH
lab() { PATH="$ORIGINAL_PATH" "$LAB_HELPER" "$@"; }
SESSION=$(lab name memcap)
LAB=$(fm_test_tmproot fm-memcap-herdr)
LAB=$(cd "$LAB" && pwd -P)
ID="hmc$$"
HOME_DIR="$LAB/fmhome"
STATE_DIR="$HOME_DIR/state"
SETTING="$HOME_DIR/config/worker-memory-max"
PROJ_DIR="$LAB/proj"
WT="$LAB/pool/1/wt"
META="$STATE_DIR/$ID.meta"
FAILS=0

cleanup_live() {
  local rc=$?
  trap - EXIT
  lab teardown "$SESSION" || rc=1
  rm -rf -- "/tmp/fm-$ID"
  fm_test_cleanup
  echo "teardown of $SESSION done (rc=$rc)"
  exit "$rc"
}
trap cleanup_live EXIT

herdr_forget_inherited_pane
unset TMUX TMUX_PANE GOTMPDIR TRACEPARENT FM_AGENT_VIEW_TASK FM_TRACE_CONTEXT \
  CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_EXECPATH CLAUDE_CODE_SESSION_ID CLAUDE_PID AI_AGENT
mkdir -p "$LAB/bin" "$HOME_DIR/data/$ID" "$HOME_DIR/projects" "$STATE_DIR" "$HOME_DIR/config"

cat > "$LAB/bin/herdr" <<EOF
#!/usr/bin/env bash
set -euo pipefail
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = '$SESSION' ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
fi
PATH='$ORIGINAL_PATH' exec '$LAB_HELPER' run '$SESSION' "\${args[@]}"
EOF
# Stand-in agent: registers itself with the lab session's agent registry, then
# runs each line typed at it, and each command file firstmate's test drops.
cat > "$LAB/bin/claude" <<EOF
#!/bin/bash
echo \$\$ > "$LAB/agent-pid"
PATH='$ORIGINAL_PATH' '$LAB_HELPER' run '$SESSION' pane report-agent "\$HERDR_PANE_ID" \
  --source fm-memcap-validate --agent claude --state idle >"$LAB/report-agent.log" 2>&1
exec -a claude /bin/bash "$LAB/agent-loop"
EOF
cat > "$LAB/agent-loop" <<EOF
while :; do
  if IFS= read -r -t 0.2 line; then
    line=\${line#\$'\e'}
    if [ "\$line" = /exit ]; then
      PATH='$ORIGINAL_PATH' '$LAB_HELPER' run '$SESSION' pane release-agent "\$HERDR_PANE_ID" \
        --source fm-memcap-validate --agent claude >>"$LAB/report-agent.log" 2>&1
      exit 0
    fi
    eval "\$line"
  fi
  if [ -f "$LAB/cmd" ]; then mv -f "$LAB/cmd" "$LAB/cmd.run"; . "$LAB/cmd.run"; fi
done
EOF
cat > "$LAB/bin/hog" <<'SH'
#!/bin/bash
ulimit -v 1000000
exec timeout 60 perl -e 'push @held, "x" x (10 << 20) for 1 .. 60; print "reached its own limit\n"'
SH
chmod +x "$LAB/bin/herdr" "$LAB/bin/claude" "$LAB/bin/hog"
# The lab server's panes get only the stand-ins and a shell that reads no rc
# file, so the operator's ~/.bashrc cannot put the real claude first on PATH.
mkdir -p "$LAB/panebin"
cp "$LAB/bin/claude" "$LAB/bin/hog" "$LAB/panebin/"
cat > "$LAB/panebin/pane-shell" <<EOF
#!/bin/bash
: > "$LAB/pane-shell-used"
export PATH="$LAB/panebin:$LAB/bin:$ORIGINAL_PATH"
exec /bin/bash --norc --noprofile "\$@"
EOF
chmod +x "$LAB/panebin/pane-shell"
fm_fake_treehouse "$LAB/bin"
fm_fake_exit0 "$LAB/bin" gh gh-axi no-mistakes agent-presence
export PATH="$LAB/bin:$PATH" HERDR_SESSION="$SESSION"

fm_git_worktree "$PROJ_DIR" "$WT" "task-$ID" || fail "could not create the scratch repository"
printf 'off\n' > "$HOME_DIR/config/herdr-presentation-spaces"
printf '# brief for %s\n' "$ID" > "$HOME_DIR/data/$ID/brief.md"

fm() {  # <script> <args...>
  local script=$1
  shift
  OUT=$(env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT" \
    FM_CONTROL_POLL=0.2 FM_CONTROL_LAUNCH_WAIT=20 "$ROOT/bin/$script" "$@" 2>&1)
  RC=$?
}
record_lease() {
  : > "$LAB/pool/treehouse-state.lock"
  jq -n --arg p "$WT" --arg h "$(sed -n 's/^lease_holder=//p' "$META")" \
    '{worktrees: [{name: "1", path: $p, leased: true, lease_holder: $h}]}' \
    > "$LAB/pool/treehouse-state.json"
}
wait_for() {  # <seconds> <command...>
  local tries=$(($1 * 10))
  shift
  until "$@"; do
    tries=$((tries - 1))
    [ "$tries" -gt 0 ] || return 1
    sleep 0.1
  done
}
check() {  # <condition-text> <command...>
  local what=$1
  shift
  if "$@"; then echo "  ok: $what"; else echo "  NOT OK: $what"; FAILS=$((FAILS + 1)); fi
}
agent_cgroup() { sed -n 's/^0:://p' "/proc/$(cat "$LAB/agent-pid")/cgroup"; }
show_scope() {
  local cg
  cg=$(agent_cgroup)
  echo "  agent pid $(cat "$LAB/agent-pid"), cgroup leaf ${cg##*/}"
  echo "  memory.max=$(cat "/sys/fs/cgroup$cg/memory.max") memory.swap.max=$(cat "/sys/fs/cgroup$cg/memory.swap.max") swap.current=$(cat "/sys/fs/cgroup$cg/memory.swap.current")"
  echo "  memory.events: $(tr '\n' ' ' < "/sys/fs/cgroup$cg/memory.events")"
}
capped_at() {  # <bytes>
  local cg
  cg=$(agent_cgroup)
  case "${cg##*/}" in "fm-cap-$ID-"*.scope) ;; *) return 1 ;; esac
  [ "$(cat "/sys/fs/cgroup$cg/memory.max")" = "$1" ] && [ "$(cat "/sys/fs/cgroup$cg/memory.swap.max")" = 0 ]
}
hog_dies() {
  local before
  before=$(cat "$LAB/agent-pid")
  rm -f "$LAB/hog-rc"
  printf 'hog; echo $? $$ > %s\n' "$LAB/hog-rc" > "$LAB/cmd"
  wait_for 70 test -s "$LAB/hog-rc" || return 1
  echo "  hog-rc: $(cat "$LAB/hog-rc") (agent pid before: $before)"
  [ "$(cat "$LAB/hog-rc")" = "137 $before" ] && kill -0 "$before" 2>/dev/null
}
new_agent() { [ -s "$LAB/agent-pid" ] && [ "$(cat "$LAB/agent-pid")" != "$1" ] && kill -0 "$(cat "$LAB/agent-pid")" 2>/dev/null; }

SHELL="$LAB/panebin/pane-shell" PATH="$LAB/panebin:$ORIGINAL_PATH" "$LAB_HELPER" provision "$SESSION" >/dev/null \
  || fail "could not provision the isolated Herdr lab session"
# Probe: a pane in the lab session must start the no-rc shell before any spawn.
lab run "$SESSION" workspace create --cwd "$LAB" --label probe --no-focus >/dev/null 2>&1 || fail "probe workspace failed"
wait_for 10 test -e "$LAB/pane-shell-used" || fail "lab panes do not use the stand-in shell; refusing to spawn"
echo "# probe: lab panes start the stand-in no-rc shell"
echo "# herdr 0.9.5 lab session provisioned (fm-lab-*)"

printf '200M\n' > "$SETTING"
echo "# 1. spawn a scout on herdr with config/worker-memory-max = 200M"
fm fm-spawn.sh "$ID" "$PROJ_DIR" --harness claude --scout --backend herdr
echo "  rc=$RC"; printf '  | %s\n' "$OUT" | sed "s#$LAB#\$LAB#g"
check "spawn exit 0" [ "$RC" = 0 ]
check "spawn prints no memory-cap warning" bash -c '! grep -q "memory cap" <<< "$1"' _ "$OUT"
record_lease
wait_for 20 test -s "$LAB/agent-pid" || fail "the stand-in agent never started"
show_scope
check "agent in fm-cap-$ID-*.scope at 209715200 with swap.max 0" capped_at 209715200
check "bounded hog exits 137 and the same agent carries on" hog_dies
show_scope

echo "# 2. relaunch with 250M (twice)"
printf '250M\n' > "$SETTING"
for n in 1 2; do
  before=$(cat "$LAB/agent-pid")
  fm fm-control.sh "$ID" relaunch --note "again"
  echo "  relaunch $n rc=$RC"; printf '  | %s\n' "$OUT" | sed "s#$LAB#\$LAB#g"
  check "relaunch $n exit 0" [ "$RC" = 0 ]
  check "relaunch $n prints no memory-cap warning" bash -c '! grep -q "memory cap" <<< "$1"' _ "$OUT"
  wait_for 20 new_agent "$before" || echo "  (no new agent pid after relaunch $n)"
  show_scope
  check "relaunch $n: agent capped at 262144000, swap 0" capped_at 262144000
done
check "hog after relaunch exits 137 and the agent carries on" hog_dies

echo "# 3. revive in the living terminal after the agent is killed"
printf '200M\n' > "$SETTING"
before=$(cat "$LAB/agent-pid")
kill -9 "$before"
lab run "$SESSION" pane release-agent "$(sed -n 's/^herdr_pane_id=//p' "$META")" \
  --source fm-memcap-validate --agent claude >/dev/null 2>&1 || true
sleep 1
fm fm-control.sh revive "$ID" --fresh
echo "  revive rc=$RC"; printf '  | %s\n' "$OUT" | sed "s#$LAB#\$LAB#g"
check "revive exit 0" [ "$RC" = 0 ]
wait_for 20 new_agent "$before" || echo "  (no new agent pid after revive)"
show_scope
check "revive: agent capped at 209715200, swap 0" capped_at 209715200
check "hog after revive exits 137 and the agent carries on" hog_dies

echo "# report-agent log:"; sed 's/^/  | /' "$LAB/report-agent.log" | head -20
echo "# FAILS=$FAILS"
[ "$FAILS" = 0 ]
