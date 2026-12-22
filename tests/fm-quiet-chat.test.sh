#!/usr/bin/env bash
# Runs the quiet-chat mod's own tests in the installed Claude Code; needs no sign-in or network.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

command -v claude >/dev/null 2>&1 || { echo "skip: claude not found for the quiet-chat mod"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-quiet-chat)
HOME="$TMP_ROOT" CLAUDE_CONFIG_DIR="$TMP_ROOT" claude plugin test "$ROOT/.agents/skills/quiet-chat" \
  || fail "quiet-chat hides or keeps the wrong rows on $(claude --version)"
pass "quiet-chat quiets the main window only"
