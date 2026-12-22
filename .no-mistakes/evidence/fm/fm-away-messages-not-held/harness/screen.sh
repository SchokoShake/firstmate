#!/usr/bin/env bash
# Synthetic supervisor screen for validation: draws a primary-agent-shaped
# screen plus a minimal composer, and logs every submitted line verbatim.
# MODE: claude-echo   idle Claude screen whose transcript holds a worker's
#                     status line (frozen timer) that firstmate printed
#       claude-turn   firstmate's own running turn: its timer ticks every second
#                     until STOPFILE appears, then the idle screen of claude-echo
#       codex-still   a codex screen frozen on its "esc to interrupt" footer
MODE=$1 LOG=$2 STOPFILE=${3:-/nonexistent}
MARK=$'\xE2\x81\xA3'
OLD_STTY=$(stty -g 2>/dev/null || true)
[ -z "$OLD_STTY" ] || stty -echo -icanon min 1 time 0 2>/dev/null || true
trap '[ -z "$OLD_STTY" ] || stty "$OLD_STTY" 2>/dev/null || true' EXIT INT TERM
_buf= start=$(date +%s) glyph='❯'
[ "$MODE" = codex-still ] && glyph='›'

idle_frame() {
  printf '> Status of the fleet?\n\n'
  printf '● Worker fm-c1 reports, verbatim from its pane:\n'
  printf '     ✶ Wandering… (1h 17m 54s · thinking)\n'
  printf '● Captain, shipshape.\n\n'
}
turn_frame() {
  local n=$(( $(date +%s) - start ))
  printf '> Status of the fleet?\n\n'
  printf '● Running the fleet check…\n\n'
  printf '✻ Pondering… (%ss · ↓ 40 tokens · esc to interrupt)\n\n' "$n"
}
codex_frame() {
  printf '• Working on it\n\n'
  printf '  esc to interrupt\n\n'
}
frame() {
  printf '\033[H\033[2J'
  case "$MODE" in
    claude-echo) idle_frame ;;
    claude-turn) if [ -e "$STOPFILE" ]; then idle_frame; else turn_frame; fi ;;
    codex-still) codex_frame ;;
  esac
  printf '%s %s' "$glyph" "$_buf"
}
submit_line() {
  local _c=user
  [ "${_buf:0:1}" = "$MARK" ] && _c=injection
  printf '%s\t%s\t%s\n' "$(date +%s)" "$_buf" "$_c" >> "$LOG"
  _buf=
  frame
}
frame
last=
while :; do
  if IFS= read -r -t 1 -n 1 _ch; then
    case "$_ch" in
      ''|$'\r'|$'\n') submit_line ;;
      $'\177'|$'\b') _buf=${_buf%?}; frame ;;
      *) _buf="${_buf}${_ch}"; printf '%s' "$_ch" ;;
    esac
  elif [ "$MODE" = claude-turn ]; then
    # Redraw only when the visible frame would change (the ticking timer, or
    # the turn ending), like a real TUI.
    cur=$([ -e "$STOPFILE" ] && echo idle || echo "t$(( $(date +%s) - start ))")
    [ "$cur" = "$last" ] || { frame; last=$cur; }
  fi
done
