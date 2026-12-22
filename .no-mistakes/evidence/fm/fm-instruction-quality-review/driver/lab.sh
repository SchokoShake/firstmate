# Sourced. Builds a throwaway firstmate lab: a REAL tmux server on a private
# socket, a stand-in `claude` worker, a stand-in treehouse pool that hands out
# real git worktrees of a scratch project with a local bare origin, and an
# isolated FM_HOME. Nothing here touches the host's tmux, Claude, or homes.
set -u
ROOT=${ROOT:?}
REAL_TMUX=$(command -v tmux)
LAB=$(mktemp -d /tmp/fmlive-lab.XXXXXX); LAB=$(cd "$LAB" && pwd -P)
SOCKET="fmlive-$$"
mkdir -p "$LAB/home" "$LAB/shim" "$LAB/bin" "$LAB/claude" "$LAB/pool"
export HOME="$LAB/home" SHELL=/bin/bash
unset TMUX TMUX_PANE CLAUDE_CONFIG_DIR CLAUDECODE CLAUDE_CODE_SESSION_ID CLAUDE_PID \
  FM_TRACE_CONTEXT GOTMPDIR TRACEPARENT FM_AGENT_VIEW_TASK PI_CODING_AGENT FM_PI_HARNESS GROK_AGENT
printf '#!/usr/bin/env bash\nexec "%s" -L "%s" -f /dev/null "$@"\n' "$REAL_TMUX" "$SOCKET" > "$LAB/shim/tmux"
cat > "$LAB/bin/treehouse" <<'T'
#!/usr/bin/env bash
printf 'treehouse %s\n' "$*" >> "$FM_LAB/treehouse.log"
if [ "${1:-}" = get ] && [ "${2:-}" = --lease ]; then
  head -n 1 "$FM_LAB/queue"; tail -n +2 "$FM_LAB/queue" > "$FM_LAB/queue.rest"; mv -f "$FM_LAB/queue.rest" "$FM_LAB/queue"
fi
exit 0
T
for f in gh gh-axi node chrome-devtools-axi; do printf '#!/bin/sh\nexit 0\n' > "$LAB/bin/$f"; done
printf '#!/bin/sh\nexit 1\n' > "$LAB/bin/agent-presence"
cat > "$LAB/bin/no-mistakes" <<'N'
#!/usr/bin/env bash
case "${1:-}" in
  --version) echo "no-mistakes version v1.79.0 (stand-in)"; exit 0 ;;
  axi)
    case "${2:-}" in
      status) if [ -f "$FM_LAB/nm-status" ]; then cat "$FM_LAB/nm-status"; else printf 'runs_on_current_branch: 0\n'; fi ;;
      logs) [ -f "$FM_LAB/nm-logs" ] && cat "$FM_LAB/nm-logs" ;;
    esac
    exit 0 ;;
esac
exit 0
N
# The stand-in worker: logs which instructions file it was pointed at plus a
# copy of what that file said at launch, then stays in the foreground as
# `claude` until it reads /exit.
cat > "$LAB/bin/claude" <<'C'
#!/bin/bash
D=$FM_LAB/claude
n=$(( $(cat "$D/count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$D/count"
printf '%s\n' "$(printf '%s ' "$@" | tr '\n' ' ')" >> "$D/calls.log"
brief=$(printf '%s\n' "$*" | grep -o '/[^ ]*/brief\.md' | head -1)
[ -n "$brief" ] && cp "$brief" "$D/launch-$n-brief.md"
echo "stand-in claude launch $n in $PWD"
exec -a claude /bin/bash -c 'while IFS= read -r l; do case "$l" in *"/exit"*) exit 0 ;; esac; done; while :; do sleep 1; done'
C
chmod +x "$LAB"/shim/* "$LAB"/bin/*
export FM_LAB="$LAB" PATH="$LAB/shim:$LAB/bin:$PATH"
[ "$(command -v tmux)" = "$LAB/shim/tmux" ] || { echo "shim does not shadow tmux"; exit 1; }
[ "$(command -v claude)" = "$LAB/bin/claude" ] || { echo "stand-in claude does not shadow"; exit 1; }

HOME_DIR="$LAB/fmhome"; STATE_DIR="$HOME_DIR/state"; PROJ_DIR="$LAB/proj"
mkdir -p "$HOME_DIR/data" "$HOME_DIR/projects" "$STATE_DIR" "$HOME_DIR/config"
printf 'claude\n' > "$HOME_DIR/config/crew-harness"
printf '%s\n' "$$" > "$STATE_DIR/.lock"
printf '%s off\n' "$$" > "$STATE_DIR/.trace-context-effective"
touch "$STATE_DIR/.last-watcher-beat"
git init -q -b main "$PROJ_DIR"; printf '# proj\n' > "$PROJ_DIR/README.md"
git -C "$PROJ_DIR" add README.md; git -C "$PROJ_DIR" -c user.name=lab -c user.email=lab@example.invalid commit -qm initial
git clone -q --bare "$PROJ_DIR" "$LAB/origin.git"; git -C "$PROJ_DIR" remote add origin "file://$LAB/origin.git"
git -C "$PROJ_DIR" fetch -q origin; git -C "$PROJ_DIR" remote set-head origin main >/dev/null 2>&1
SLOT_N=0
new_slot() {  # prints a fresh pool worktree and queues it as the next lease
  SLOT_N=$((SLOT_N + 1))
  git -C "$PROJ_DIR" worktree add -q --detach "$LAB/pool/$SLOT_N/proj" main
  printf '%s\n' "$LAB/pool/$SLOT_N/proj" >> "$LAB/queue"
  printf '%s\n' "$LAB/pool/$SLOT_N/proj"
}
write_pool_lease() {  # <worktree> <holder>
  : > "$LAB/pool/treehouse-state.lock"
  printf '{"worktrees":[{"name":"x","path":"%s","leased":true,"lease_holder":"%s"}]}\n' "$1" "$2" > "$LAB/pool/treehouse-state.json"
}
fm_env() {
  env FM_GATE_REFUSE_BYPASS=1 FM_ROOT_OVERRIDE="" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE_DIR" FM_DATA_OVERRIDE="$HOME_DIR/data" \
    FM_PROJECTS_OVERRIDE="$HOME_DIR/projects" FM_CONFIG_OVERRIDE="$HOME_DIR/config" FM_BACKEND=tmux \
    FM_SPAWN_NO_GUARD=1 FM_CONTROL_POLL=0.2 FM_CONTROL_EXIT_WAIT=10 FM_CONTROL_LAUNCH_WAIT=20 FM_CONTROL_NM_TIMEOUT=5 "$@"
}
windows() { "$REAL_TMUX" -L "$SOCKET" list-windows -a -F '#{window_name} pane_cmd=#{pane_current_command}' 2>/dev/null; }
launches() { cat "$LAB/claude/count" 2>/dev/null || echo 0; }
lab_cleanup() { "$REAL_TMUX" -L "$SOCKET" kill-server >/dev/null 2>&1 || true; rm -f "/tmp/tmux-$(id -u)/$SOCKET"; rm -rf "$LAB"; }
tmux new-session -d -s firstmate -n w0 "bash --norc --noprofile"
tmux set-option -g default-command "bash --norc --noprofile"
sync_pool_leases() {  # every published record's worktree is leased to its recorded holder
  local m wt h sep='' body=''
  for m in "$STATE_DIR"/*.meta; do
    [ -f "$m" ] || continue
    wt=$(sed -n 's/^worktree=//p' "$m" | tail -1); h=$(sed -n 's/^lease_holder=//p' "$m" | tail -1)
    [ -n "$wt" ] && [ -n "$h" ] || continue
    body="$body$sep{\"name\":\"$(basename "$(dirname "$wt")")\",\"path\":\"$wt\",\"leased\":true,\"lease_holder\":\"$h\"}"; sep=,
  done
  : > "$LAB/pool/treehouse-state.lock"
  printf '{"worktrees":[%s]}\n' "$body" > "$LAB/pool/treehouse-state.json"
}
run() {  # transcript one product command: echo it, run it, show exit
  printf '\n$ %s\n' "$*" | sed "s#$LAB#\$LAB#g; s#$ROOT#\$ROOT#g"
  local out rc
  out=$(fm_env "$@" 2>&1); rc=$?
  printf '%s\n' "$out" | grep -v '^●' | sed "s#$LAB#\$LAB#g; s#$ROOT#\$ROOT#g" | tail -n "${TAILN:-6}"
  echo "[exit $rc]"
  LAST_RC=$rc; LAST_OUT=$out
}
observe() {  # <id>
  sleep "${1:-0}"
  echo "  observed: record=$([ -f "$STATE_DIR/$2.meta" ] && echo published || echo none)  worker launches so far=$(launches)  windows=[$(windows | tr '\n' ';')]"
}
check() {  # <label> <command...>
  if "${@:2}"; then echo "  CHECK PASS: $1"; else echo "  CHECK FAIL: $1"; FAILS=$((FAILS + 1)); fi
}
FAILS=0
