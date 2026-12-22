#!/usr/bin/env bash
# Opt-in live guard for the away-mode busy guard on a Claude primary
# (pane_is_busy in bin/fm-supervise-daemon.sh).
#
# The guard rests on two facts only the real Claude can answer: a running turn
# keeps its screen moving even while a silent command runs, and an idle screen
# stands still with a worker's printed timer on it. tests/fm-daemon.test.sh is
# the portable counterpart. Run this after every Claude Code upgrade and refresh
# docs/verification/supervision.md from it.
#
# Isolation: a private tmux server, a throwaway project, and a throwaway state
# directory. It spends two short model turns.
set -u

if [ "${FM_CLAUDE_BUSY_GUARD_LIVE_E2E:-0}" != 1 ]; then
  echo "skip: set FM_CLAUDE_BUSY_GUARD_LIVE_E2E=1 to run the live Claude busy-guard check"
  exit 0
fi

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v claude >/dev/null 2>&1 || fail "claude not found; this guard needs the installed Claude Code"
command -v tmux >/dev/null 2>&1 || fail "tmux not found"
VERSION="claude $(claude --version 2>/dev/null | head -n 1)"

LAB=$(mktemp -d "${TMPDIR:-/tmp}/fm-claude-busy-guard.XXXXXX")
SOCKET="fm-claude-busy-guard-$$"
tmux() { command tmux -L "$SOCKET" "$@"; }
cleanup() {
  tmux kill-server >/dev/null 2>&1 || true
  rm -rf "$LAB"
}
trap cleanup EXIT

unset FM_HOME
export FM_STATE_OVERRIDE="$LAB/state" FM_DAEMON_PRIMARY_HARNESS=claude
export FM_SUPERVISOR_BACKEND=tmux FM_SUPERVISOR_TARGET=primary
# shellcheck source=bin/fm-supervise-daemon.sh
. "$ROOT/bin/fm-supervise-daemon.sh"

screen() { tmux capture-pane -p -t primary 2>/dev/null; }
wait_until() {  # <seconds> <what> <command...>
  local limit=$1 what=$2 n=0
  shift 2
  until "$@"; do
    [ "$n" -lt "$limit" ] || { screen >&2; fail "$VERSION: $what within ${limit}s"; }
    sleep 1
    n=$((n + 1))
  done
}
composer_ready() {
  if screen | grep -q '❯ *Yes, I trust'; then
    tmux send-keys -t primary Enter
  elif screen | grep -q 'Yes, I trust'; then
    tmux send-keys -t primary Down
  fi
  [ "$(fm_backend_composer_state tmux primary)" = empty ]
}
turn_over() { [ -e "$LAB/project/finished" ] && ! screen | grep -q 'esc to interrupt'; }

mkdir -p "$LAB/project" "$LAB/state"
cat > "$LAB/project/peek.sh" <<'SH'
#!/usr/bin/env bash
printf '✶ Wandering… (1h 17m 54s · thinking)\n'
touch started
sleep 12
echo 'peek complete'
touch finished
SH
chmod +x "$LAB/project/peek.sh"

tmux new-session -d -s primary -c "$LAB/project" -x 120 -y 50 \
  "claude --model haiku --setting-sources project --strict-mcp-config --allowedTools Bash" \
  || fail "$VERSION: could not start"
wait_until 30 "no empty composer" composer_ready
tmux send-keys -t primary -l 'Run ./peek.sh once in the foreground with the Bash tool, then reply with one word: Done.'
sleep 1
tmux send-keys -t primary Enter

wait_until 30 "the command did not start" test -e "$LAB/project/started"
for _ in 1 2 3; do
  pane_is_busy primary tmux || { screen >&2; fail "$VERSION: a running turn read idle"; }
done
pass "$VERSION: a running turn reads busy while its command prints nothing"

wait_until 30 "the turn did not end" turn_over
screen | grep -v '^[[:space:]]*$' | tail -12 | fm_busy_lines_match claude \
  || { screen >&2; fail "$VERSION: the worker's timer left the idle screen, so this run proves nothing"; }
afk_enter "$LAB/state"
inject_msg "Reply with exactly: Aye." "$LAB/state" \
  || { screen >&2; fail "$VERSION: a worker's timer on the idle screen held the message back"; }
pass "$VERSION: a message is delivered past a worker's timer on the idle screen"
