#!/usr/bin/env bash
# Builds a disposable scratch repository (with a local bare origin) for
# tests/fm-agent-view-pilot-live-e2e.test.sh to borrow its worktree from, so the
# guard never touches the checkout's own repository, and accepts Claude Code's
# workspace trust prompt for it once on a private tmux socket (a background
# session refuses an untrusted workspace without a dialog).
# Usage: agent-view-trusted-scratch-repo.sh <lab-dir>   -> prints the repo path
set -eu
LAB=$1
mkdir -p "$LAB"
LAB=$(cd "$LAB" && pwd -P)
REPO="$LAB/repo"
git init -q -b main "$REPO"
git -C "$REPO" -c user.name=fmtest -c user.email=fmtest@example.invalid commit -q --allow-empty -m init
git clone -q --bare "$REPO" "$LAB/origin.git"
git -C "$REPO" remote add origin "$LAB/origin.git"
git -C "$REPO" fetch -q origin
git -C "$REPO" branch -q --set-upstream-to=origin/main main
git -C "$REPO" remote set-head origin main >/dev/null

SOCK="fm-avtrust-$$"
T() { tmux -L "$SOCK" -f /dev/null "$@"; }
unset TMUX TMUX_PANE CLAUDECODE CLAUDE_CODE_ENTRYPOINT CLAUDE_CODE_SESSION_ID CLAUDE_CODE_EXECPATH
T new-session -d -s trust -x 200 -y 50 -c "$REPO" "bash --norc --noprofile"
T send-keys -t trust "cd $(printf %q "$REPO") && claude --model haiku" Enter
i=0
until T capture-pane -p -t trust | grep -qF "Yes, I trust this "; do
  i=$((i + 1)); [ "$i" -lt 60 ] || { T capture-pane -p -t trust >&2; T kill-server; echo "no trust prompt" >&2; exit 1; }
  sleep 0.5
done
T send-keys -t trust Down
i=0
until T capture-pane -p -t trust | grep -Eq '(❯|>) *(2\. *)?Yes, I trust this '; do
  i=$((i + 1)); [ "$i" -lt 20 ] || { T capture-pane -p -t trust >&2; T kill-server; exit 1; }
  sleep 0.5
done
T send-keys -t trust Enter
i=0
until T capture-pane -p -t trust | grep -Eq 'for shortcuts|❯ *$'; do
  i=$((i + 1)); [ "$i" -lt 60 ] || break
  sleep 0.5
done
sleep 2
T send-keys -t trust C-c; sleep 0.5; T send-keys -t trust C-c; sleep 1
T kill-server >/dev/null 2>&1 || true
echo "$REPO"
