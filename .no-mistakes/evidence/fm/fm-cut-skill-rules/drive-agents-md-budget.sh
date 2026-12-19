#!/usr/bin/env bash
# Drives bin/fm-ensure-agents-md.sh (the AGENTS.md never-grow helper from PR #64)
# against disposable clones of the firstmate repo, with origin/HEAD pinned to the
# base commit so the helper compares against where this branch left main.
# Usage: drive-agents-md-budget.sh <worktree> <base-sha> <target-sha>
set -u
WT=$1 BASE=$2 TARGET=$3
SCRATCH=$(mktemp -d /tmp/fm-agentsmd-drive.XXXXXX)
trap 'rm -rf "$SCRATCH"' EXIT

mkclone() {  # <name> -> path of a clone at TARGET with origin/HEAD = BASE
  local d="$SCRATCH/$1"
  git clone -q --no-checkout "$WT" "$d" >/dev/null 2>&1
  git -C "$d" update-ref refs/remotes/origin/main "$BASE"
  git -C "$d" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$d" -c advice.detachedHead=false checkout -q "$TARGET"
  git -C "$d" config user.email t@example.invalid; git -C "$d" config user.name t
  printf '%s\n' "$d"
}
run_helper() {  # <dir> ; prints exit status and output, helper from the target tree
  local d=$1 out rc
  out=$("$d/bin/fm-ensure-agents-md.sh" "$d" 2>&1); rc=$?
  printf 'exit=%s\n%s\n' "$rc" "$out"
}

echo "=== sizes (git object sizes of AGENTS.md) ==="
echo "base   $BASE AGENTS.md: $(git -C "$WT" cat-file -s "$BASE:AGENTS.md") bytes"
echo "target $TARGET AGENTS.md: $(git -C "$WT" cat-file -s "$TARGET:AGENTS.md") bytes"
echo

echo "=== S1: helper on this branch's AGENTS.md (origin/HEAD = base) ==="
d=$(mkclone s1)
echo "merge-base HEAD origin/HEAD: $(git -C "$d" merge-base HEAD origin/HEAD)"
before=$(sha256sum "$d/AGENTS.md" | cut -d' ' -f1)
run_helper "$d"
after=$(sha256sum "$d/AGENTS.md" | cut -d' ' -f1)
echo "AGENTS.md sha256 before=$before after=$after size_after=$(wc -c < "$d/AGENTS.md")"
[ "$before" = "$after" ] && echo "AGENTS.md byte-identical after helper run: yes" || echo "AGENTS.md byte-identical after helper run: NO"
echo "git status --porcelain: [$(git -C "$d" status --porcelain)]"
echo

echo "=== S2 (adversarial): the two new rules added WITHOUT the section 12 / Maintaining cuts ==="
d=$(mkclone s2)
git -C "$d" show "$BASE:AGENTS.md" > "$d/AGENTS.md"
# Insert exactly the two added rule lines from the target diff after section 13's intro line.
git -C "$d" diff "$BASE" "$TARGET" -- AGENTS.md | sed -n 's/^+\(A skill whose text\|Never invoke a large\)/\1/p' > "$SCRATCH/rules.txt"
sed -n 's/^\(A skill whose text\|Never invoke a large\)/\1/p' "$SCRATCH/rules.txt" >/dev/null
python3 -I - "$d/AGENTS.md" "$SCRATCH/rules.txt" <<'PY'
import sys
p, r = sys.argv[1], sys.argv[2]
text = open(p, encoding="utf-8").read()
anchor = "These skills are not captain-invocable; load them only at their precise triggers.\n"
assert text.count(anchor) == 1
rules = open(r, encoding="utf-8").read()
open(p, "w", encoding="utf-8").write(text.replace(anchor, anchor + rules))
PY
echo "inserted rule lines: $(wc -l < "$SCRATCH/rules.txt"); additions-only AGENTS.md size: $(wc -c < "$d/AGENTS.md") bytes"
run_helper "$d"
echo

echo "=== S3 (adversarial): this branch's AGENTS.md with the kept '## Maintaining this file' heading renamed ==="
d=$(mkclone s3)
sed -i 's/^## Maintaining this file$/## Maintaining this document/' "$d/AGENTS.md"
echo "mutant size before helper: $(wc -c < "$d/AGENTS.md")"
run_helper "$d"
echo "mutant size after helper: $(wc -c < "$d/AGENTS.md")"
echo "tail of mutant AGENTS.md after helper:"; tail -n 7 "$d/AGENTS.md"
echo
echo "=== S3 control: unmodified target tail (heading kept) ==="
git -C "$WT" show "$TARGET:AGENTS.md" | tail -n 4
