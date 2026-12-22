#!/usr/bin/env bash
# usage: claude_crew_drive.sh <tree-root> <label> <api-port> <out-dir>
# Spawns a claude crewmate with that tree's real fm-spawn.sh (fake tmux pane,
# disposable home/worktree), then runs the real Claude Code in the worktree it
# prepared, against a local fake API, with an isolated HOME and config dir.
set -u
TREE=$1 LABEL=$2 PORT=$3 OUT=$4
mkdir -p "$OUT"
eval "$(sed -n '1,/^assert_meta_profile()/p' "$TREE/tests/fm-spawn-dispatch-profile.test.sh" | sed '$d' | sed "s#\$(dirname \"\${BASH_SOURCE\[0\]}\")#$TREE/tests#")"
echo "SPAWN=$SPAWN"
id=claude-sig-live-$LABEL
rec=$(make_spawn_case "claude-sig-live-$LABEL" claude "$id")
read_case_record "$rec"
out=$(run_ship_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$LAUNCH_LOG" "$id" "$PROJ_DIR"); echo "spawn exit=$?"
printf '%s\n' "$out" | tail -3
cp "$WT_DIR/.claude/settings.local.json" "$OUT/settings.local.json"
cp "$LAUNCH_LOG" "$OUT/launch.log"
# no-op shim so the worker hooks' presence beat never reaches a real board
shim="$CASE_DIR/shim"; mkdir -p "$shim"; printf '#!/bin/sh\nexit 0\n' > "$shim/agent-presence"; chmod +x "$shim/agent-presence"
ch="$CASE_DIR/claude-home"; mkdir -p "$ch/cfg"
cd "$WT_DIR"
env -i PATH="$shim:~/.local/bin:/usr/bin:/bin" HOME="$ch" CLAUDE_CONFIG_DIR="$ch/cfg" TERM=xterm-256color \
  ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT" ANTHROPIC_API_KEY=sk-ant-local-fake-not-a-key \
  DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 \
  claude -p "Say ok." --dangerously-skip-permissions --output-format json > "$OUT/claude-output.json" 2> "$OUT/claude-stderr.txt"
echo "claude exit=$?"
