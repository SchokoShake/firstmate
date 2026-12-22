#!/usr/bin/env bash
# Fake gh on PATH: logs each call, answers `pr view --json state` from
# $GHEMU_STATE, and hands `api` to the emulator, applying the caller's --jq with
# the real jq as gh does.
printf '%s\n' "$*" >> "$GHEMU_LOG"
if [ "${1:-}" = api ]; then
  program=
  prev=
  for a in "$@"; do [ "$prev" = --jq ] && program=$a; prev=$a; done
  json=$("$GHEMU_NODE" "$GHEMU_DIR/ghemu.mjs" "${@:2}") || exit 1
  if [ -n "$program" ]; then printf '%s\n' "$json" | "$GHEMU_JQ" -r "$program"; else printf '%s\n' "$json"; fi
  exit
fi
case " $* " in
  *" headRefOid "*) echo 0123456789abcdef0123456789abcdef01234567 ;;
  *" baseRefName "*) echo main ;;
  *" state "*) printf '%s\n' "${GHEMU_STATE:-OPEN}" ;;
  *) exit 1 ;;
esac
