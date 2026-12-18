#!/usr/bin/env bash
# Live driver for the session-start re-emit, run the way Claude Code runs it:
# the SessionStart command registered in .claude/settings.json
# (bin/fm-sessionstart-run.sh) with a {"source": ...} payload on stdin, in a
# disposable primary checkout (a copy of the change's tree, git-initialized)
# whose data/ and state/ are the sanitized busy-home fixture from
# tests/session-start-fixture.sh. External tools (gh, tmux, treehouse, ...) are
# the test suite's fakes so nothing touches GitHub or a real tmux server; ps is
# the suite's fake so this driver process stands in for the Claude harness.
# Two identical homes: A runs the change (HEAD), B runs the base commit's
# bin/fm-session-start.sh, so before/after sizes compare like for like.
# Usage: drive-reemit.sh <worktree> <workdir> <base-commit> <evidence-dir>
set -u
SRC=$1; WORK=$2; BASE=$3; EV=$4
# shellcheck source=/dev/null
. "$SRC/tests/lib.sh"
# shellcheck source=/dev/null
. "$SRC/tests/session-start-fixture.sh"
for fn in make_fake_toolchain make_fake_ps_claude make_fake_ps_harness make_fake_tmux; do
  eval "$(awk -v f="$fn" '$0 ~ "^"f"\\(\\) \\{" {on=1} on {print} on && /^}/ {exit}' "$SRC/tests/fm-session-start.test.sh")"
done
PASS=0; FAILN=0
ok() { PASS=$((PASS+1)); echo "PASS: $*"; }
bad() { FAILN=$((FAILN+1)); echo "FAIL: $*"; }

FAKEBIN="$WORK/fakebin"; mkdir -p "$FAKEBIN"
make_fake_toolchain "$FAKEBIN"; make_fake_ps_claude "$FAKEBIN"; make_fake_tmux "$FAKEBIN" "no-such:window"
rm -f "$FAKEBIN/node"; ln -s "$(command -v node)" "$FAKEBIN/node"; ln -s "$(command -v tasks-axi)" "$FAKEBIN/tasks-axi"
PATHX="$FAKEBIN:${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}"
HOOK_CMD=$(jq -r '.hooks.SessionStart[].hooks[].command' "$SRC/.claude/settings.json")
echo "registered SessionStart command: $HOOK_CMD"

make_home() {  # <name>
  local h="$WORK/$1"
  mkdir -p "$h"
  (cd "$SRC" && git ls-files -z | xargs -0 -I{} cp --parents {} "$h/") 2>/dev/null
  git init -q "$h"; git -C "$h" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  fm_ssfix_build "$h" "$h" || { echo "fixture build failed"; exit 1; }
  printf '%s\n' "$h"
}
session_open() {  # <home> <source>
  printf '{"session_id":"sess-live","source":"%s","hook_event_name":"SessionStart"}\n' "$2" \
    | env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT -u GROK_HOOK_EVENT -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID -u TMUX \
        CLAUDE_PROJECT_DIR="$1" FM_FAKE_HARNESS_PID=$$ PATH="$PATHX" sh -c "$HOOK_CMD"
}

A=$(make_home hA); B=$(make_home hB)
git -C "$SRC" show "$BASE:bin/fm-session-start.sh" > "$B/bin/fm-session-start.sh"
echo "home A runs HEAD bin/fm-session-start.sh; home B runs $BASE's"

echo; echo "== R0 startup digest is unchanged by the refactor (full digest, HEAD vs base) =="
session_open "$A" startup > "$EV/startup-head.txt" 2>&1
session_open "$B" startup > "$EV/startup-base.txt" 2>&1
# Normalize what differs run to run: the home path, wall-clock stamps, epoch
# seconds, the wake drain's recovery-generation token, and elapsed seconds.
norm() { sed -E -e "s#$WORK/h[AB]#<HOME>#g" -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]*Z/<TS>/g' -e 's/pid [0-9]+/pid <N>/g' \
  -e 's/\b1[0-9]{9}\b/<EPOCH>/g' -e 's/--recovery-generation [^ ]+/--recovery-generation <GEN>/g' -e 's/ in [0-9]+s:/ in <N>s:/g' "$1"; }
if diff <(norm "$EV/startup-base.txt") <(norm "$EV/startup-head.txt") > "$WORK/startup.diff"; then
  ok "R0 startup digest identical between base and HEAD ($(wc -c < "$EV/startup-head.txt") bytes)"
else
  echo "--- startup diff (base vs head):"; head -40 "$WORK/startup.diff"; bad "R0 startup digest differs"
fi

# Things that happen between startup and the compaction: a new unread status
# line, a status log whose meta is gone, the captain's shared preferences.
for h in "$A" "$B"; do
  printf 'note: the captain chose the coastal route\n' >> "$h/state/harbor-flight-f1.status"
  printf 'done: a task whose meta is already gone\n' > "$h/state/stray-o00.status"
  printf '# Shared\n\n- shared preference: keep replies short\n' > "$h/data/captain-shared.md"
done

echo; echo "== R1 compaction re-emit through the SessionStart hook (source=compact) =="
session_open "$A" compact > "$EV/reemit-compact-head.txt" 2>&1
session_open "$B" compact > "$EV/reemit-compact-base.txt" 2>&1
head_b=$(wc -c < "$EV/reemit-compact-head.txt"); base_b=$(wc -c < "$EV/reemit-compact-base.txt")
echo "re-emit bytes: base=$base_b head=$head_b (est. tokens at 2.7 B/token: base=$((base_b*10/27)) head=$((head_b*10/27)))"
OUT="$EV/reemit-compact-head.txt"
has() { grep -qF -- "$1" "$OUT"; }
# per-section sizes, split on the ==== section headers
sections() { awk -v RULE="$(printf '=%.0s' $(seq 1 80))" '
  $0 == RULE { getline t; getline r; name = t; next }
  { sz[name] += length($0) + 1; if (!(name in seen)) { seen[name] = 1; order[++n] = name } }
  END { for (i = 1; i <= n; i++) printf "%s\t%d\n", order[i], sz[order[i]] }' "$1"; }
echo "--- per-section bytes (base | head):"
join -t $'\t' -a1 -a2 -e 0 -o 0,1.2,2.2 <(sections "$EV/reemit-compact-base.txt" | sed 's#'"$WORK"'/h[AB]#<HOME>#' | sort) \
  <(sections "$OUT" | sed 's#'"$WORK"'/h[AB]#<HOME>#' | sort) | column -t -s $'\t' | tee "$EV/reemit-section-sizes.txt"
head -c 2048 "$OUT" | grep -q 'READ ALL OF THIS RE-EMIT BEFORE ACTING' && head -c 2048 "$OUT" | grep -q 'read that whole file first' \
  && ok "R1 read-all instruction inside the first 2 KB (survives the preview)" || bad "R1 read-all instruction"
miss=''
for s in 'lock acquired' 'WAKE_ACK_REQUIRED:' 'harbor-flight-f1	needs-decision: [key=harbor-flight-f1-gate]' 'OPEN DECISIONS' 'UNREAD STATUS' \
  'harbor-flight-f1 note: the captain chose the coastal route' 'SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude' \
  'shared preference: keep replies short' 'NETWORK CHECKS' 'NEXT STEP' "$(tail -n 1 "$A/data/captain.md")"; do
  has "$s" || miss="$miss [$s]"
done
[ -z "$miss" ] && ok "R1 safety-critical content kept: lock, wake queue + ack, open decisions, unread status, supervision block, captain.md, captain-shared.md" || bad "R1 missing:$miss"
# Safety sections must be byte-identical to the base re-emit's.
for sec in 'SUPERVISION OPERATING INSTRUCTIONS - primary harness: claude'; do
  extract() { awk -v S="$sec" -v RULE="$(printf '=%.0s' $(seq 1 80))" '$0 == RULE { getline t; getline r; on = (t == S); next } on' "$1" | sed "s#$WORK/h[AB]#<HOME>#g"; }
  diff <(extract "$EV/reemit-compact-base.txt") <(extract "$OUT") > /dev/null && ok "R1 section '$sec' byte-identical to base re-emit" || bad "R1 section '$sec' differs from base"
done
cmp_between() {  # <from-regex> <to-regex>
  diff <(norm "$EV/reemit-compact-base.txt" | sed -n "/$1/,/$2/p") <(norm "$OUT" | sed -n "/$1/,/$2/p")
}
cmp_between '^WAKE_ACK_REQUIRED' '^UNREAD STATUS' && ok "R1 wake queue and OPEN DECISIONS block identical to base re-emit" || bad "R1 wake/decision block differs"
diff <(sed -n '/^data\/captain.md/,/^data\/captain-shared.md/p' "$EV/reemit-compact-base.txt") <(sed -n '/^data\/captain.md/,/^data\/captain-shared.md/p' "$OUT") >/dev/null \
  && ok "R1 data/captain.md block identical to base re-emit" || bad "R1 captain.md block differs"

echo; echo "== R2 what was cut is gone, and each pointer's exact command prints it =="
grep -q 'bounded backlog projection' "$OUT" && bad "R2 backlog reprinted" || ok "R2 backlog projection not reprinted"
grep -q '^endpoint: ' "$OUT" && bad "R2 endpoints probed" || ok "R2 no per-task endpoint inventory"
grep -qF -- "$(tail -n 1 "$A/data/learnings.md")" "$OUT" && bad "R2 learnings reprinted" || ok "R2 learnings not reprinted"
grep -n 'work under way:\|Not reprinted\|fleet and backlog\|one task.s current\|dispatchable now\|record and wake events\|^data/projects.md:\|^data/secondmates.md:\|^data/learnings.md:\|backlog' "$OUT" | sed "s#$WORK#<WORK>#g"
runcmd() { env -u CLAUDECODE -u TMUX FM_FAKE_HARNESS_PID=$$ PATH="$PATHX" bash -c "$1"; }
# data files: the printed `cat` command prints the exact file
for f in projects.md learnings.md; do
  line=$(grep "^data/$f: " "$OUT"); cmd=${line#* bytes - }
  bytes=$(echo "$line" | sed -n 's/.*: \([0-9]*\) bytes - .*/\1/p')
  got=$(runcmd "$cmd" | wc -c)
  [ "$got" = "$bytes" ] && runcmd "$cmd" | cmp -s - "$A/data/$f" && ok "R2 pointer for data/$f ($bytes bytes): its command prints the whole file" || bad "R2 data/$f pointer ($got vs $bytes)"
done
grep -q '^data/secondmates.md: ABSENT$\|^data/secondmates.md: (present, empty)$\|^data/secondmates.md: [0-9]* bytes - cat ' "$OUT" && ok "R2 data/secondmates.md has a pointer line" || bad "R2 secondmates pointer"
snap=$(grep 'fleet and backlog, bounded and local:' "$OUT" | sed 's/.*local:  *//')
runcmd "$snap" > "$EV/pointer-bearings-snapshot.txt" 2>&1; rc=$?
echo "bearings snapshot pointer -> exit=$rc, $(wc -c < "$EV/pointer-bearings-snapshot.txt") bytes; first lines:"; head -5 "$EV/pointer-bearings-snapshot.txt" | sed "s#$WORK#<WORK>#g"
{ [ $rc -eq 0 ] && grep -q 'harbor-flight-f1' "$EV/pointer-bearings-snapshot.txt"; } && ok "R2 fleet-and-backlog pointer runs and lists the fleet" || bad "R2 bearings pointer"
crew=$(grep "one task's current state:" "$OUT" | sed 's/.*state:  *//; s/<id>/harbor-flight-f1/')
runcmd "$crew" > "$EV/pointer-crew-state.txt" 2>&1; rc=$?
echo "crew-state pointer -> exit=$rc; head:"; head -5 "$EV/pointer-crew-state.txt" | sed "s#$WORK#<WORK>#g"
[ -s "$EV/pointer-crew-state.txt" ] && ok "R2 one-task state pointer runs (exit $rc)" || bad "R2 crew-state pointer"
ready=$(grep 'dispatchable now:' "$OUT" | sed 's/.*now:  *//')
runcmd "$ready" > "$EV/pointer-ready.txt" 2>&1; rc=$?
echo "ready pointer -> exit=$rc, $(wc -l < "$EV/pointer-ready.txt") lines"
[ $rc -eq 0 ] && [ -s "$EV/pointer-ready.txt" ] && ok "R2 dispatchable pointer runs" || bad "R2 ready pointer"
rec=$(grep 'record and wake events:' "$OUT" | sed 's/.*events:  *//; s/<id>/harbor-flight-f1/g')
runcmd "$rec" > "$WORK/rec.txt" 2>&1
{ grep -q 'the captain chose the coastal route' "$WORK/rec.txt" && head -n "$(wc -l < "$A/state/harbor-flight-f1.meta")" "$WORK/rec.txt" | cmp -s - "$A/state/harbor-flight-f1.meta"; } \
  && ok "R2 task record pointer prints the meta and the status tail" || bad "R2 task record pointer"

echo; echo "== R3 status logs without a meta: named by id, and past ten the printed command lists all =="
grep -q 'plus 1 status log(s) without a meta: stray-o00' "$OUT" && ok "R3 single orphan named by id" || bad "R3 single orphan"
for n in $(seq 1 13); do printf 'done: gone\n' > "$A/state/stray-o$(printf '%02d' "$n").status"; done
session_open "$A" compact > "$WORK/reemit-orphans.txt" 2>&1
line=$(grep '^work under way:' "$WORK/reemit-orphans.txt"); echo "${line//$WORK/<WORK>}"
cmd=$(echo "$line" | sed -n 's/.*(4 more; list all: \(.*\))$/\1/p')
listed=$(runcmd "$cmd" | sort | tr '\n' ' ')
want=$(for n in $(seq 0 13); do printf 'stray-o%02d ' "$n"; done)
[ "$listed" = "$want" ] && ok "R3 14 orphans: 10 named, 4 more disclosed, and the printed list command returns all 14" || bad "R3 list command: got [$listed]"
rm -f "$A"/state/stray-o0[1-9].status "$A"/state/stray-o1[0-3].status

echo; echo "== R4 /clear re-emit keeps the full fleet and context (source=clear) =="
session_open "$A" clear > "$EV/reemit-clear-head.txt" 2>&1
C="$EV/reemit-clear-head.txt"
echo "clear re-emit bytes: $(wc -c < "$C")"
{ grep -q 'SESSION START (CONTEXT RE-EMIT)' "$C" && grep -q 'bounded backlog projection' "$C" && [ "$(grep -c '^endpoint: ' "$C")" -eq 32 ] \
  && grep -qF -- "$(tail -n 1 "$A/data/learnings.md")" "$C" && grep -q 'No conversation summary survives a /clear' "$C" \
  && grep -q 'Orphan status logs' "$C" && ! grep -q '^work under way: ' "$C"; } && ok "R4 /clear reprints backlog, 32 task endpoints, learnings, orphans; no pointer form" || bad "R4"

echo; echo "== R5 bare --reemit (no source) is lean; unknown startup still full =="
env -u CLAUDECODE -u TMUX -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID FM_HOME="$A" FM_FAKE_HARNESS_PID=$$ PATH="$PATHX" "$A/bin/fm-session-start.sh" --reemit > "$WORK/bare.txt" 2>&1
grep -q '^work under way: ' "$WORK/bare.txt" && ! grep -q 'bounded backlog projection' "$WORK/bare.txt" && ok "R5 bare --reemit is lean" || bad "R5 bare reemit"

echo; echo "TOTAL pass=$PASS fail=$FAILN"
[ $FAILN -eq 0 ]
