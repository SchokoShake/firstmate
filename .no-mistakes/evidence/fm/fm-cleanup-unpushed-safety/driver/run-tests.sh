#!/usr/bin/env bash
# Usage: run-tests.sh <root-under-test> test_fn...
set -u
UNDER=$1; shift
unset FM_HOME
. "$(dirname "$0")/harness.sh"
ROOT=$UNDER
TEARDOWN="$UNDER/bin/fm-teardown.sh"
for t in "$@"; do
  if ( set -e; "$t" ) >"$TMP_ROOT/$t.out" 2>"$TMP_ROOT/$t.err"; then
    printf 'PASS %s: %s\n' "$t" "$(tail -1 "$TMP_ROOT/$t.out")"
  else
    printf 'FAIL %s: %s\n' "$t" "$(grep '^not ok' "$TMP_ROOT/$t.err" | head -1)"
  fi
done
