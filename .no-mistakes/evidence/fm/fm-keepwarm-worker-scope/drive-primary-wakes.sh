#!/usr/bin/env bash
# drive-primary-wakes.sh <source repo> <commit> <tag>: how often a live primary is
# woken for an idle SCOUT that sits in a retired secondmate home's slot. Same lab
# as drive.sh; the primary's watcher polls every 2s instead of 15s.
set -u
LABDIR=$(cd "$(dirname "$0")" && pwd); . "$LABDIR/lab-lib.sh"
T=$3; M=kw$T-mate W=kw$T-scout
trap 'lab_down; sleep 3; rm -rf "$LAB" /tmp/fm-kw"$T"-*' EXIT
wait_for() { local n=$1; shift; while [ "$n" -gt 0 ]; do "$@" && return 0; sleep 1; n=$((n-1)); done; return 1; }
ge() { [ "$(turns "$1" "$2")" -ge "$3" ]; }
CAP=90 lab_up "$1" "$2" "$(mktemp -d /tmp/fmkw.XXXX)"
ENVV+=(FM_POLL=2 FM_SIGNAL_GRACE=2)
echo "firstmate commit: $(git -C "$FM" rev-parse HEAD)"
{ lab env FM_SECONDMATE_CHARTER="c" FM_SECONDMATE_SCOPE="s" bin/fm-home-seed.sh "$M" - alpha
  lab bin/fm-spawn.sh "$M" --secondmate; } >/dev/null 2>&1
SLOT=$(sed -n 's/^home=//p' "$FM/state/$M.meta"); wait_for 40 ge "$SLOT" "keep-warm notice" 1
lab bin/fm-teardown.sh "$M" 2>&1 | tail -1 | sed "s#$LAB#<lab>#g"
echo "marker left in the slot: $(cat "$SLOT/.fm-secondmate-home")"
mate=$(turns "$SLOT" "keep-warm notice"); echo "keep-warm turns the slot's own secondmate had before it was retired: $mate"
mkdir -p "$FM/data/$W"; printf 'Reply READY and wait.\n' > "$FM/data/$W/brief.md"
lab bin/fm-spawn.sh "$W" "$FM" --scout 2>&1 | tail -1 | sed "s#$LAB#<lab>#g"
[ "$(sed -n 's/^worktree=//p' "$FM/state/$W.meta")" = "$SLOT" ] && echo "scout is in the retired home's slot"
lab tmux new-session -d -s primary -c "$FM" "env FM_CLAUDE_KEEPWARM=off claude --dangerously-skip-permissions 'take the helm'"
wait_for 30 test -e "$FM/state/$W.turn-ended"; printf 'done: report ready\n' >> "$FM/state/$W.status"
sleep 75
echo "keep-warm turns the idle scout got in 75s: $(( $(turns "$SLOT" "keep-warm notice") - mate ))"
echo "scout transcript entries carrying the keep-warm notice: $(grep -rl "fm-$W" "$LAB"/h/.claude/projects/*/ 2>/dev/null | xargs -r -d '\n' grep -h 'firstmate keep-warm - not a wake' | wc -l)"
jq -r --arg c "$FM" --arg w "$W" 'select(.cwd==$c and .kind=="watcher wake")|"primary woken "+.t+"  "+(.reason|join(" | "))' "$LAB/api.jsonl" | sed "s#$LAB#<lab>#g"
echo "primary wakes naming the scout: $(jq -r --arg c "$FM" --arg w "$W" 'select(.cwd==$c and .kind=="watcher wake" and (.reason|join(" ")|contains($w)))|.t' "$LAB/api.jsonl" | wc -l)"
echo "primary watcher triage log:"; grep "$W" "$FM/state/.watch-triage.log" 2>/dev/null | tail -12 | sed "s#$LAB#<lab>#g"
