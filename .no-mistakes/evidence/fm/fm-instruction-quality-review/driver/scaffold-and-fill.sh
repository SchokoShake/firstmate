#!/usr/bin/env bash
# Live check: scaffold briefs with the real fm-brief.sh (head and base) in a
# throwaway firstmate home, fill them the way a coordinator does (a global
# replacement of {TASK}), and show what the worker would read.
set -u
HEAD_ROOT=$1 BASE_ROOT=$2 OUT=$3
LAB=$(mktemp -d /tmp/fmlive-scaffold.XXXXXX)
mkdir -p "$LAB/head/data" "$LAB/base/data"
TASK='Fix the display of the tour list.'
say() { printf '\n$ %s\n' "$*"; }
for side in base head; do
  root=$BASE_ROOT; [ "$side" = head ] && root=$HEAD_ROOT
  echo "===== $side: scaffold a no-mistakes ship brief and fill it with sed s/{TASK}/.../g ====="
  FM_HOME="$LAB/$side" "$root/bin/fm-brief.sh" t1 proj --mode no-mistakes >/dev/null; echo "scaffold exit=$?"
  b="$LAB/$side/data/t1/brief.md"
  echo "{TASK} occurrences before fill: $(grep -oF '{TASK}' "$b" | wc -l)"
  sed -i "s/{TASK}/$TASK/g" "$b"
  echo "task text occurrences after the global fill: $(grep -oF "$TASK" "$b" | wc -l)"
  echo "--- lines carrying the task text after fill:"
  grep -nF "$TASK" "$b"
  echo "--- task section as the worker reads it:"
  awk '/^# Task$/{p=1} /^# Herdr/{print; getline; print; p=0} p' "$b"
  cp "$b" "$OUT/brief-$side-no-mistakes-filled.md"
  echo
done
echo "===== head: scout scaffold has the same split ====="
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" s1 proj --scout >/dev/null; echo "scaffold exit=$?"
awk '/^# Task$/{p=1} /^# Herdr/{p=0} p' "$LAB/head/data/s1/brief.md"
cp "$LAB/head/data/s1/brief.md" "$OUT/brief-head-scout-unfilled.md"
echo "===== head: worker standards that reintroduce a second {TASK} slot are refused ====="
printf 'Replace {TASK} here too.\n' > "$LAB/head/data/brief-standards.md"
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" s2 proj --scout; echo "exit=$? brief written: $([ -e "$LAB/head/data/s2/brief.md" ] && echo yes || echo no)"
rm -f "$LAB/head/data/brief-standards.md"
rm -rf "$LAB"
