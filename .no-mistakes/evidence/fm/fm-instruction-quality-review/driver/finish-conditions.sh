#!/usr/bin/env bash
# Live check: the finish condition each generated brief gives its worker, with
# the real fm-brief.sh at head and base, plus the promoted-scout route.
set -u
HEAD_ROOT=$1 BASE_ROOT=$2 OUT=$3
LAB=$(mktemp -d /tmp/fmlive-finish.XXXXXX)
mkdir -p "$LAB/head/data" "$LAB/base/data" "$LAB/head/state"
dod() { awk '/^# Definition of done$/{p=1} p' "$1" | sed -n '1,/^You drive no-mistakes/p'; }
echo "===== base: no-mistakes brief Definition of done (start) ====="
FM_HOME="$LAB/base" "$BASE_ROOT/bin/fm-brief.sh" b1 proj --mode no-mistakes >/dev/null
dod "$LAB/base/data/b1/brief.md"
grep -n 'checks green' "$LAB/base/data/b1/brief.md"
echo
echo "===== head: no-mistakes brief, CI present ====="
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" c1 proj --mode no-mistakes >/dev/null; echo "scaffold exit=$?"
dod "$LAB/head/data/c1/brief.md"
echo "--- 'done: {summary}' lines: $(grep -c 'done: {summary}' "$LAB/head/data/c1/brief.md")"
cp "$LAB/head/data/c1/brief.md" "$OUT/brief-head-no-mistakes-ci.md"
echo
EVID='Run bin/fm-test-run.sh --changed and the full local suite on the final PR head'
echo "===== head: no-mistakes brief, --ci-absent \"$EVID\" ====="
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" a1 proj --mode no-mistakes --ci-absent "$EVID" >/dev/null; echo "scaffold exit=$?"
dod "$LAB/head/data/a1/brief.md"
echo "--- lines mentioning 'green' anywhere in the no-CI brief: $(grep -ci green "$LAB/head/data/a1/brief.md")"
cp "$LAB/head/data/a1/brief.md" "$OUT/brief-head-no-mistakes-ci-absent.md"
echo
echo "===== head: --ci-absent refusals ====="
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" a2 proj --mode no-mistakes --ci-absent '   '; echo "blank evidence exit=$? written=$([ -e "$LAB/head/data/a2/brief.md" ] && echo yes || echo no)"
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" a3 proj --mode direct-PR --ci-absent "$EVID"; echo "direct-PR exit=$? written=$([ -e "$LAB/head/data/a3/brief.md" ] && echo yes || echo no)"
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" a4 proj --mode local-only --ci-absent "$EVID"; echo "local-only exit=$? written=$([ -e "$LAB/head/data/a4/brief.md" ] && echo yes || echo no)"
FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" --validation-step --mode direct-PR; echo "--validation-step with --mode exit=$?"
echo
echo "===== head: promoted scout gets the same handoff ====="
printf 'window=fm-p1\nkind=scout\nworktree=/tmp/wt\n' > "$LAB/head/state/p1.meta"
FM_HOME="$LAB/head" FM_STATE_OVERRIDE="$LAB/head/state" "$HEAD_ROOT/bin/fm-promote.sh" p1 --mode no-mistakes --yolo off 2>&1; echo "promote exit=$?"
echo "\$ fm-brief.sh --validation-step"
"$HEAD_ROOT/bin/fm-brief.sh" --validation-step; echo "exit=$?"
echo "\$ fm-brief.sh --validation-step --ci-absent 'run local tests'"
"$HEAD_ROOT/bin/fm-brief.sh" --validation-step --ci-absent 'run local tests'; echo "exit=$?"
echo
echo "===== public PR text unchanged: --pr-decisions direct-PR (and stack) base vs head ====="
for m in "--mode direct-PR" "--mode direct-PR --stack"; do
  # shellcheck disable=SC2086
  if diff <("$BASE_ROOT/bin/fm-brief.sh" --pr-decisions $m) <("$HEAD_ROOT/bin/fm-brief.sh" --pr-decisions $m) >/dev/null; then echo "--pr-decisions $m: identical"; else echo "--pr-decisions $m: DIFFERS"; fi
done
echo "--pr-decisions --mode no-mistakes diff base->head (only when to insert):"
diff <("$BASE_ROOT/bin/fm-brief.sh" --pr-decisions --mode no-mistakes) <("$HEAD_ROOT/bin/fm-brief.sh" --pr-decisions --mode no-mistakes)
echo
echo "===== direct-PR and local-only briefs: whole-brief diff base->head ====="
for m in direct-PR local-only; do
  FM_HOME="$LAB/base" "$BASE_ROOT/bin/fm-brief.sh" d-$m proj --mode $m >/dev/null
  FM_HOME="$LAB/head" "$HEAD_ROOT/bin/fm-brief.sh" d-$m proj --mode $m >/dev/null
  echo "--- $m:"
  diff <(sed "s#$BASE_ROOT#ROOT#g" "$LAB/base/data/d-$m/brief.md") <(sed "s#$HEAD_ROOT#ROOT#g" "$LAB/head/data/d-$m/brief.md")
done
rm -rf "$LAB"
