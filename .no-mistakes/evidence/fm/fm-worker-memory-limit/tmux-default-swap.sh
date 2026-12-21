#!/usr/bin/env bash
# tests/fm-memory-cap.test.sh - the per-worker memory cap (bin/fm-memory-cap.sh)
# through the real fm-spawn.sh and fm-control.sh, in a REAL tmux server on a
# private socket, with a stand-in `claude` that runs each line it is sent as a
# command, the way an agent runs its tools.
#
# Every memory hog here ends by itself at 600 MB and after 60 seconds, and runs
# under a cap far below that, so a cap that fails to attach fails the test
# instead of filling the machine.
#
# The setting and the uncapped fallback run everywhere tmux does; the cases that
# need a kernel-enforced cap are skipped, by name, where there is none to use.
set -u

# shellcheck source=tests/lib.sh
. "{run-worktree}/tests/lib.sh"
unset FM_WORKER_MEMORY_MAX

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

REAL_TMUX=$(command -v tmux)
LAB=$(fm_test_tmproot fm-memory-cap)
LAB=$(cd "$LAB" && pwd -P)
SOCKET="fm-memcap-$$"
CAPPED="mc$$"
UNCAPPED="mu$$"

cleanup_lab() {
  "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true
  rm -f -- "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$SOCKET"
  rm -rf -- "/tmp/fm-$CAPPED" "/tmp/fm-$UNCAPPED"
  fm_test_cleanup
}
trap cleanup_lab EXIT

mkdir -p "$LAB/home" "$LAB/bin"
export HOME="$LAB/home" SHELL=/bin/bash
unset TMUX TMUX_PANE CLAUDE_CONFIG_DIR CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_PID \
  FM_TRACE_CONTEXT GOTMPDIR TRACEPARENT
cat > "$LAB/bin/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" -f /dev/null "\$@"
SH
cat > "$LAB/bin/claude" <<SH
#!/bin/bash
echo \$\$ > "$LAB/agent-pid"
exec -a claude /bin/bash "$LAB/agent-loop"
SH
# An interrupt's Escape reaches this reader as the start of the next line.
cat > "$LAB/agent-loop" <<'SH'
while IFS= read -r line; do
  line=${line#$'\e'}
  [ "$line" != /exit ] || exit 0
  eval "$line"
done
SH
cat > "$LAB/bin/hog" <<'SH'
#!/bin/bash
ulimit -v 1000000
exec timeout 60 perl -e 'push @held, "x" x (10 << 20) for 1 .. 60; print "reached its own limit\n"'
SH
chmod +x "$LAB/bin/tmux" "$LAB/bin/claude" "$LAB/bin/hog"
fm_fake_treehouse "$LAB/bin"
fm_fake_exit0 "$LAB/bin" gh gh-axi no-mistakes agent-presence
export PATH="$LAB/bin:$PATH"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"
fm_backend_source tmux || fail "tmux adapter did not load"

HOME_DIR="$LAB/fmhome"
STATE_DIR="$HOME_DIR/state"
SETTING="$HOME_DIR/config/worker-memory-max"
mkdir -p "$HOME_DIR/config" "$HOME_DIR/projects" "$HOME_DIR/data" "$STATE_DIR"
printf '%s\n' "$$" > "$STATE_DIR/.lock"
printf '%s off\n' "$$" > "$STATE_DIR/.trace-context-effective"
tmux new-session -d -s firstmate -n w0 "bash --norc --noprofile"
tmux set-option -g default-command "bash --norc --noprofile"

use_task() {  # <id>
  ID=$1 WT="$LAB/pool/$1/wt"
  [ -d "$WT" ] && return 0
  mkdir -p "$HOME_DIR/data/$ID"
  printf '# brief for %s\n' "$ID" > "$HOME_DIR/data/$ID/brief.md"
  fm_git_worktree "$LAB/proj-$ID" "$WT" "task-$ID"
}

fm() {  # <script> <args...>: run one firstmate command, output in OUT, exit code in RC
  local script=$1
  shift
  OUT=$(env FM_ROOT_OVERRIDE='' FM_HOME="$HOME_DIR" FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$WT" \
    FM_CONTROL_POLL=0.2 FM_CONTROL_LAUNCH_WAIT=20 "$ROOT/bin/$script" "$@" 2>&1)
  RC=$?
}

spawn_task() {
  fm fm-spawn.sh "$ID" "$LAB/proj-$ID" --harness claude --scout
}

# The lease record relaunch and revive read to prove the task owns its worktree.
record_lease() {
  : > "$LAB/pool/treehouse-state.lock"
  jq -n --arg p "$WT" --arg h "$(sed -n 's/^lease_holder=//p' "$STATE_DIR/$ID.meta")" \
    '{worktrees: [{name: "1", path: $p, leased: true, lease_holder: $h}]}' \
    > "$LAB/pool/treehouse-state.json"
}

window() {
  sed -n 's/^window=//p' "$STATE_DIR/$ID.meta"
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

agent_reads() {  # <alive|dead>
  [ "$(fm_backend_tmux_agent_state "$(window)")" = "$1" ]
}

agent_cgroup() {
  sed -n 's/^0:://p' "/proc/$(cat "$LAB/agent-pid")/cgroup"
}

assert_capped_at() {  # <bytes|max> <swap> <why>
  local cgroup
  cgroup=$(agent_cgroup)
  case "${cgroup##*/}" in
    "fm-cap-$ID-"*.scope) ;;
    *) fail "$3: the agent runs in $cgroup, not a scope of its own task" ;;
  esac
  [ "$(cat "/sys/fs/cgroup$cgroup/memory.max")" = "$1" ] || fail "$3: wrong memory limit"
  [ "$(cat "/sys/fs/cgroup$cgroup/memory.swap.max")" = "$2" ] || fail "$3: wrong swap limit"
}

# The agent runs a hog as one of its commands. Reading 137 proves the hog died
# at the cap rather than at its own limit; the same agent reporting it proves
# the agent outlived it.
assert_only_the_hog_dies() {  # <why>
  local before
  before=$(cat "$LAB/agent-pid")
  rm -f "$LAB/hog-rc"
  tmux send-keys -t "$(window)" "hog; echo \$? \$\$ > $LAB/hog-rc" Enter
  wait_for 70 test -s "$LAB/hog-rc" || fail "$1: the agent did not survive its runaway command"
  [ "$(cat "$LAB/hog-rc")" = "137 $before" ] || fail "$1: expected '137 $before', got '$(cat "$LAB/hog-rc")'"
  agent_reads alive || fail "$1: the agent is gone"
}

relaunch_while_systemd_refuses() {
  printf '#!/bin/sh\necho "Connection timed out" >&2\nexit 1\n' > "$LAB/bin/busctl"
  chmod +x "$LAB/bin/busctl"
  fm fm-control.sh "$ID" relaunch --note "again"
  rm -f "$LAB/bin/busctl"
  expect_code 0 "$RC" "relaunch while systemd refuses"$'\n'"$OUT"
}

can_cap() {
  local path
  path=$(sed -n 's/^0:://p' /proc/self/cgroup 2>/dev/null)
  [ -n "$path" ] \
    && grep -qw memory "/sys/fs/cgroup/user.slice/user-$(id -u).slice/user@$(id -u).service/cgroup.controllers" 2>/dev/null \
    && XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" \
      busctl --user --timeout=5 status org.freedesktop.systemd1 >/dev/null 2>&1
}

# --- the setting ----------------------------------------------------------------------

limit_of() {  # <content>
  printf '%b' "$1" > "$SETTING"
  "$ROOT/bin/fm-memory-cap.sh" limit "$HOME_DIR/config" 2>&1
}

test_setting() {
  local value out
  [ "$("$ROOT/bin/fm-memory-cap.sh" limit "$HOME_DIR/config")" = 17179869184 ] || fail "an absent file must mean 16 GB"
  [ "$(limit_of '24G\n')" = 25769803776 ] || fail "24G was not read"
  [ "$(limit_of '800M')" = 838860800 ] || fail "800M was not read"
  [ "$(limit_of 'off\n')" = off ] || fail "off was not read"
  for value in '' '16' '0G' '-1G' '1.5G' '16g' '16GB' '16G\n8G\n' 'on' '9999999G'; do
    out=$(limit_of "$value") && fail "'$value' must be refused, got '$out'"
    assert_contains "$out" "config/worker-memory-max must be" "the refusal of '$value' must name the file"
  done
  [ "$(FM_WORKER_MEMORY_MAX=off limit_of '24G')" = off ] || fail "the test switch did not turn the cap off"
  out=$(FM_WORKER_MEMORY_MAX=8G limit_of '24G') && fail "the test switch must refuse a size, got '$out'"
  assert_contains "$out" "FM_WORKER_MEMORY_MAX" "the refusal must name the variable"
  assert_not_contains "$out" "config/worker-memory-max" "the refusal must not blame the file"
  pass "fm-memory-cap limit: 16G by default, <n>G, <n>M, and off are read, anything else is refused by its source's name"
}

test_malformed_setting_refuses_a_spawn() {
  use_task "$UNCAPPED"
  printf 'lots\n' > "$SETTING"
  spawn_task
  expect_code 1 "$RC" "spawn with a malformed setting"$'\n'"$OUT"
  assert_contains "$OUT" "config/worker-memory-max must be" "the spawn must name the malformed setting"
  [ ! -e "$STATE_DIR/$ID.meta" ] || fail "the refused spawn left a task record"
  [ "$(tmux list-windows -t firstmate | wc -l | tr -d ' ')" = 1 ] || fail "the refused spawn left a window"
  rm -f "$SETTING"
  pass "fm-spawn: a malformed setting refuses before anything is created"
}

# --- no cap to be had -----------------------------------------------------------------

test_worker_starts_uncapped_and_says_so() {
  use_task "$UNCAPPED"
  tmux set-environment -g DBUS_SESSION_BUS_ADDRESS "unix:path=$LAB/no-such-bus"
  spawn_task
  tmux set-environment -gu DBUS_SESSION_BUS_ADDRESS
  expect_code 0 "$RC" "spawn without a user manager"$'\n'"$OUT"
  [ "$(grep -c "^warning: worker $ID runs without a memory cap: ..*" <<< "$OUT")" = 1 ] \
    || fail "the spawn must say once that the worker runs uncapped, and why: $OUT"
  wait_for 20 agent_reads alive || fail "the uncapped worker did not start"
  pass "fm-spawn: where no cap can be applied the worker starts, and the spawn says once that it is uncapped"
}

# --- the cap, through every way a worker is launched ----------------------------------

test_spawned_worker_is_capped() {
  use_task "$CAPPED"
  printf '200M\n' > "$SETTING"
  spawn_task
  expect_code 0 "$RC" "spawn"$'\n'"$OUT"
  assert_not_contains "$OUT" "memory cap" "a capped spawn must not warn"
  record_lease
  wait_for 20 agent_reads alive || fail "the capped worker did not start"
  assert_capped_at 209715200 0 "spawn"
  assert_only_the_hog_dies "spawn"
  pass "fm-spawn: a runaway command dies with 137 at the cap, and the agent that ran it carries on"
}

test_relaunch_keeps_and_resizes_the_cap() {
  local scope
  scope=$(agent_cgroup)
  printf '250M\n' > "$SETTING"
  for _ in 1 2; do
    fm fm-control.sh "$ID" relaunch --note "again"
    expect_code 0 "$RC" "relaunch"$'\n'"$OUT"
    assert_not_contains "$OUT" "memory cap" "a capped relaunch must not warn"
    [ "$(agent_cgroup)" = "$scope" ] || fail "the relaunched agent left its terminal's scope"
    assert_capped_at 262144000 0 "relaunch"
  done
  assert_only_the_hog_dies "relaunch"
  printf '300M\n' > "$SETTING"
  relaunch_while_systemd_refuses
  assert_capped_at 262144000 0 "refused resize"
  assert_contains "$OUT" "warning: worker $ID keeps its earlier memory cap: " "a refused resize must say the earlier cap holds"
  pass "fm-control relaunch: the same terminal keeps one cap, at the current size, however often it runs"
}

test_malformed_setting_leaves_the_running_agent() {
  local before
  before=$(cat "$LAB/agent-pid")
  printf 'lots\n' > "$SETTING"
  fm fm-control.sh "$ID" relaunch --note "again"
  [ "$RC" -ne 0 ] || fail "a relaunch with a malformed setting must be refused"
  assert_contains "$OUT" "config/worker-memory-max must be" "the relaunch must name the malformed setting"
  kill -0 "$before" 2>/dev/null || fail "the refused relaunch stopped the running agent"
  pass "fm-control relaunch: a malformed setting refuses while the running agent is untouched"
}

# Firstmate itself may run without the session bus variables, under cron or `su -`,
# so from here on it does.
test_off_lifts_the_cap() {
  unset XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
  printf 'off\n' > "$SETTING"
  fm fm-control.sh "$ID" relaunch --note "again"
  expect_code 0 "$RC" "relaunch with the cap off"$'\n'"$OUT"
  assert_not_contains "$OUT" "memory cap" "a lifted cap must not warn"
  assert_capped_at max max "off"
  printf '200M\n' > "$SETTING"
  relaunch_while_systemd_refuses
  assert_capped_at max max "refused cap after off"
  assert_contains "$OUT" "warning: worker $ID runs without a memory cap: " "a lifted cap must not pass as an earlier one"
  printf 'off\n' > "$SETTING"
  pass "fm-control relaunch: turning the setting off lifts a cap the terminal already has"
}

test_unconfirmed_off_does_not_claim_uncapped() {
  local block="/tmp/fm-$ID/memory-cap.tmp"
  # The terminal cannot write its answer over a directory.
  mkdir "$block"
  fm fm-control.sh "$ID" relaunch --note "again"
  rmdir "$block"
  expect_code 0 "$RC" "relaunch whose terminal does not answer"$'\n'"$OUT"
  assert_contains "$OUT" "warning: worker $ID may run without a memory cap or still under an earlier one: " "the relaunch must say the cap may remain"
  assert_not_contains "$OUT" "runs without a memory cap" "the relaunch must not claim the cap is gone"
  pass "fm-control relaunch: an unconfirmed off says the earlier cap may remain"
}

test_revived_worker_is_capped() {
  printf '200M\n' > "$SETTING"
  # A worker whose agent died in a terminal that lives on.
  kill -9 "$(cat "$LAB/agent-pid")"
  wait_for 10 agent_reads dead || fail "the killed agent still reads as running"
  fm fm-control.sh revive "$ID" --fresh
  expect_code 0 "$RC" "revive in a living terminal"$'\n'"$OUT"
  assert_capped_at 209715200 0 "revive in a living terminal"
  # A worker whose terminal is gone too.
  tmux kill-window -t "$(window)"
  wait_for 10 agent_reads missing || fail "the killed window still exists"
  fm fm-control.sh revive "$ID" --fresh
  expect_code 0 "$RC" "revive in a reopened terminal"$'\n'"$OUT"
  assert_contains "$OUT" "reopened=yes" "the revive must have opened a new terminal"
  assert_capped_at 209715200 0 "revive in a reopened terminal"
  assert_only_the_hog_dies "revive"
  pass "fm-control revive: the worker comes back capped, in its old terminal or a new one"
}

show_scope() {  # <label>
  local cg
  cg=$(agent_cgroup)
  echo "## $1"
  echo "agent pid: $(cat "$LAB/agent-pid")   agent cgroup leaf: ${cg##*/}"
  for f in memory.max memory.swap.max memory.current memory.swap.current memory.peak; do
    printf '  %-20s %s\n' "$f" "$(cat "/sys/fs/cgroup$cg/$f" 2>/dev/null)"
  done
  printf '  memory.events:      %s\n' "$(tr '\n' ' ' < "/sys/fs/cgroup$cg/memory.events")"
  printf '  memory.swap.events: %s\n' "$(tr '\n' ' ' < "/sys/fs/cgroup$cg/memory.swap.events" 2>/dev/null)"
  echo "  systemd: $(systemctl --user show "${cg##*/}" -p MemoryMax -p MemorySwapMax -p OOMPolicy | tr '\n' ' ')"
}

test_default_cap_and_swap() {
  use_task "$CAPPED"
  rm -f "$SETTING"
  echo "# spawn with no config/worker-memory-max file"
  spawn_task
  expect_code 0 "$RC" "spawn"$'\n'"$OUT"
  printf '%s\n' "$OUT"
  assert_not_contains "$OUT" "memory cap" "a capped spawn must not warn"
  record_lease
  wait_for 20 agent_reads alive || fail "the worker did not start"
  show_scope "after spawn with the setting absent"
  assert_capped_at 17179869184 0 "default spawn"
  pass "fm-spawn: an absent setting caps the worker at 16 GiB (17179869184 bytes) with no swap"
  printf '200M\n' > "$SETTING"
  echo "# relaunch with config/worker-memory-max = 200M"
  fm fm-control.sh "$ID" relaunch --note "again"
  expect_code 0 "$RC" "relaunch"$'\n'"$OUT"
  printf '%s\n' "$OUT"
  assert_capped_at 209715200 0 "relaunch at 200M"
  show_scope "after relaunch at 200M, before the hog"
  assert_only_the_hog_dies "swap"
  echo "# the agent stand-in ran: hog; echo \$? \$\$  ->  $(cat "$LAB/hog-rc")"
  show_scope "after the hog (bounded: 600 MB / 60 s / ulimit -v 1 GB) ran under the 200M cap"
  cg=$(agent_cgroup)
  [ "$(sed -n 's/^oom_kill //p' "/sys/fs/cgroup$cg/memory.events")" -ge 1 ] || fail "the kernel recorded no OOM kill in the scope"
  [ "$(cat "/sys/fs/cgroup$cg/memory.swap.current")" = 0 ] || fail "the scope used swap"
  echo "# worker pane after the hog:"
  tmux capture-pane -p -t "$(window)" | grep -v '^$' | tail -n 8
  pass "fm-control relaunch: the hog died by the kernel's OOM kill at 200M with zero swap used, and the agent carried on"
}

test_default_cap_and_swap
