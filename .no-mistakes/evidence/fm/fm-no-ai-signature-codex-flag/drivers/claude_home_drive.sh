#!/usr/bin/env bash
# usage: claude_home_drive.sh <home-copy> <api-port> <out-dir>
# Runs real Claude Code at the root of a disposable copy of the firstmate repo
# (as a secondmate home or the primary session would), hooks switched off by a
# flag setting so none of firstmate's session hooks run.
set -u
H=$1 PORT=$2 OUT=$3
mkdir -p "$OUT"; ch=$(mktemp -d /tmp/nm-test-aauvhQ/chome.XXXX); mkdir -p "$ch/cfg"
cp "$H/.claude/settings.json" "$OUT/settings.json"
cd "$H" && env -i PATH="~/.local/bin:/usr/bin:/bin" HOME="$ch" CLAUDE_CONFIG_DIR="$ch/cfg" TERM=xterm-256color \
  FM_HOME="$H" ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT" ANTHROPIC_API_KEY=sk-ant-local-fake-not-a-key \
  DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 \
  claude -p "Say ok." --dangerously-skip-permissions --settings '{"disableAllHooks":true}' --output-format json > "$OUT/claude-output.json" 2> "$OUT/claude-stderr.txt" < /dev/null
echo "claude exit=$?"
