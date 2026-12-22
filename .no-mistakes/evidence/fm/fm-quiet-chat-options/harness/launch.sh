#!/usr/bin/env bash
# launch.sh <window-name> <dir> : start real Claude Code TUI in an isolated config against the local fake API
name=$1; dir=$2
Q=/tmp/qc
tmux -L qcsock -f /dev/null new-session -d -s "$name" -x 110 -y 50 -c "$dir" \
  env -i PATH=/usr/bin:/bin HOME=$Q/home CLAUDE_CONFIG_DIR=$Q/cfg TERM=xterm-256color LANG=C.UTF-8 \
  ANTHROPIC_API_KEY="$(cat $Q/scripts/key)" ANTHROPIC_BASE_URL=http://127.0.0.1:47811 \
  ANTHROPIC_MODEL=claude-sonnet-4-5 \
  DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 DISABLE_ERROR_REPORTING=1 \
  ~/.local/bin/claude --debug-file $Q/debug-$name.log
