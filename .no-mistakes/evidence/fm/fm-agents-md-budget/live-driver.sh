#!/usr/bin/env bash
# Live driver for bin/fm-ensure-agents-md.sh and the ship brief's Project memory
# section. Builds throwaway upstream repos, clones them, adds a crewmate-style
# worktree, and runs the real helper the way a ship brief tells a crewmate to.
set -u
ROOT={run-worktree}
HELPER=$ROOT/bin/fm-ensure-agents-md.sh
WORK=$1
EVID=$2
BUDGET=12000  # oracle: the intent's approved budget ("Budget: 12,000 bytes")

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=$WORK/gitconfig
cat > "$WORK/gitconfig" <<'EOF'
[user]
	name = Live Test
	email = live@example.invalid
[init]
	defaultBranch = main
[advice]
	detachedHead = false
EOF

PASSES=0
FAILS=0
SCEN=""
scenario() { SCEN=$1; printf '\n==================== %s ====================\n' "$1"; }
check() {
  local desc=$1; shift
  if "$@"; then PASSES=$((PASSES + 1)); printf '  CHECK PASS: %s\n' "$desc"
  else FAILS=$((FAILS + 1)); printf '  CHECK FAIL: %s  [%s]\n' "$desc" "$SCEN"; fi
}
size_of() { wc -c < "$1" | tr -d '[:space:]'; }
has() { grep -Fq -- "$2" <<<"$1"; }
lacks() { ! grep -Fq -- "$2" <<<"$1"; }
file_has() { grep -Fq -- "$2" "$1"; }
file_lacks() { ! grep -Fq -- "$2" "$1"; }
eq() { [ "$1" = "$2" ]; }

# run_helper <dir> [arg]: cd into <dir> and run the helper with "." (crewmate
# style) or with [arg]; sets OUT and RC and prints a transcript.
run_helper() {
  local dir=$1 arg=${2:-.}
  printf '$ cd %s && fm-ensure-agents-md.sh %s\n' "${dir#"$WORK"/}" "$arg"
  OUT=$(cd "$dir" && "$HELPER" "$arg" 2>&1)
  RC=$?
  printf '%s\n' "$OUT" | sed "s#$WORK/#<work>/#g; s/^/  | /"
  printf '  [exit %s]  AGENTS.md now %s bytes\n' "$RC" "$( [ -f "$dir/AGENTS.md" ] && size_of "$dir/AGENTS.md" || echo '-')"
}

OLD_SECTION='## Maintaining this file

Keep this file for knowledge useful to almost every future agent session in this project.
Do not repeat what the codebase already shows; point to the authoritative file or command instead.'

# write_memory <file> <bytes> [section=yes]: a realistic project memory file of
# exactly <bytes> bytes: operating notes, an older self-governance section, then
# the kind of feature narrative that made real files grow.
write_memory() {
  local file=$1 want=$2 section=${3:-yes} have n=1
  {
    printf '# Demo game\n\nA small browser game built with Vite.\n\n## Commands\n\n- npm ci\n- npm test\n\n'
    [ "$section" = yes ] && printf '%s\n\n' "$OLD_SECTION"
    printf '## How features work\n\n'
  } > "$file"
  while :; do
    have=$(size_of "$file")
    [ $((want - have)) -gt 160 ] || break
    printf -- '- Feature %d: the spawn director balances wave %d using a weighted table of enemy kinds.\n' "$n" "$n" >> "$file"
    n=$((n + 1))
  done
  have=$(size_of "$file")
  head -c "$((want - have - 1))" /dev/zero | tr '\0' 'z' >> "$file"
  printf '\n' >> "$file"
  [ "$(size_of "$file")" -eq "$want" ] || { echo "fixture size mismatch for $file" >&2; exit 2; }
}

# make_project <name> <bytes|none> [memfile=AGENTS.md] [section=yes] [subdir=]
# Creates an upstream repo, clones it (origin/HEAD set), adds a crewmate worktree
# on branch fm/task from origin/main, and prints the worktree path.
make_project() {
  local name=$1 bytes=$2 memfile=${3:-AGENTS.md} section=${4:-yes} sub=${5:-} up clone wt pdir
  up=$WORK/upstream/$name; clone=$WORK/clones/$name; wt=$WORK/wt/$name
  mkdir -p "$up"
  git -C "$up" init -q
  pdir=$up${sub:+/$sub}
  mkdir -p "$pdir"
  printf '# %s\n' "$name" > "$up/README.md"
  if [ "$bytes" != none ]; then
    write_memory "$pdir/$memfile" "$bytes" "$section"
    [ "$memfile" = CLAUDE.md ] || ln -s AGENTS.md "$pdir/CLAUDE.md"
  fi
  git -C "$up" add -A
  git -C "$up" commit -qm seed
  git clone -q "$up" "$clone"
  git -C "$clone" worktree add -q -b fm/task "$wt" origin/main
  printf '%s\n' "$wt"
}

# land_on_main <name> <bytes>: another crewmate's PR resizes AGENTS.md on the
# default branch after this worktree was cut; the worktree then fetches origin.
land_on_main() {
  local name=$1 bytes=$2 up=$WORK/upstream/$1
  write_memory "$up/AGENTS.md" "$bytes"
  git -C "$up" commit -qam "other crewmate resizes AGENTS.md"
  git -C "$WORK/wt/$name" fetch -q origin
}

append_feature_story() {
  printf '\n## Inventory system\n\nThe inventory keeps a ring buffer of 12 slots; picking up an item calls addItem which\nchecks stack limits, then emits inventory:changed so the HUD redraws. Crafting reads\nrecipes.json at boot and caches it; balance numbers: sword 12 dmg, axe 15 dmg, bow 9 dmg.\n' >> "$1"
}

############################################################################
scenario "S1 fresh project: helper creates a lean skeleton plus the budgeted contract"
wt=$(make_project fresh none)
run_helper "$wt"
check "exit 0" eq "$RC" 0
check "reports created AGENTS.md and CLAUDE.md symlink" has "$OUT" "created: AGENTS.md and CLAUDE.md -> AGENTS.md in"
check "CLAUDE.md is a symlink to AGENTS.md" eq "$(readlink "$wt/CLAUDE.md")" AGENTS.md
for h in '## Commands' '## Hard rules' '## Pitfalls' '## Map' '## Maintaining this file'; do
  check "skeleton has heading '$h'" grep -Fqx -- "$h" "$wt/AGENTS.md"
done
check "skeleton no longer invites appending notes" file_lacks "$wt/AGENTS.md" "Add durable project-specific notes"
check "skeleton no longer names architecture as home content" file_lacks "$wt/AGENTS.md" "architecture"
check "section states the 12000-byte budget" file_has "$wt/AGENTS.md" "Budget: $BUDGET bytes"
check "section says a normal feature change does not touch the file" file_has "$wt/AGENTS.md" "A normal feature change does not touch this file"
check "section says the file never holds how a feature works" file_has "$wt/AGENTS.md" "It never holds how a feature works"
check "created file is far under budget" [ "$(size_of "$wt/AGENTS.md")" -lt "$BUDGET" ]
cp "$wt/AGENTS.md" "$EVID/S1-created-AGENTS.md"
echo "  --- created AGENTS.md ---"; sed 's/^/  > /' "$wt/AGENTS.md"

############################################################################
scenario "S2 under budget: a worker adds a pitfall line and stays under the budget"
wt=$(make_project under 4000)
printf '\n## Pitfalls\n\n- npm ci needs Node 22; Node 20 fails on the Vite plugin.\n' >> "$wt/AGENTS.md"
run_helper "$wt"
check "exit 0" eq "$RC" 0
check "reports unchanged" has "$OUT" "unchanged: AGENTS.md with CLAUDE.md -> AGENTS.md"

############################################################################
scenario "S3 over budget and grown: a feature narrative on a 15000-byte file is refused, then the cut passes"
wt=$(make_project over-grown 15000)
append_feature_story "$wt/AGENTS.md"
grown=$(size_of "$wt/AGENTS.md")
run_helper "$wt"
check "exit 1 (refused)" eq "$RC" 1
check "names current size, budget, and fork-point size" has "$OUT" "over budget: AGENTS.md in $wt is $grown bytes, over the $BUDGET-byte budget and larger than the 15000 bytes where this branch left the default branch"
check "says to cut to the fork-point size (15000)" has "$OUT" "cut it to 15000 bytes or less before adding anything"
check "says what to cut" has "$OUT" "cut how features work, feature lists or history, design narrative, numbers or measurements, and long option lists"
check "file left in place for the worker to cut" file_has "$wt/AGENTS.md" "## Inventory system"
echo "  -- worker cuts: drops the narrative and 1000 bytes of old feature notes --"
python3 -I - "$wt/AGENTS.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p, encoding="utf-8").read()
t = t[: t.index("\n## Inventory system")] + "\n"
lines = t.splitlines(keepends=True)
cut = 0
out = []
for ln in lines:
    if ln.startswith("- Feature ") and cut < 1000:
        cut += len(ln.encode())
        continue
    out.append(ln)
open(p, "w", encoding="utf-8").write("".join(out))
PY
run_helper "$wt"
check "exit 0 after the cut" eq "$RC" 0
check "cut file is smaller than the fork point" [ "$(size_of "$wt/AGENTS.md")" -lt 15000 ]

############################################################################
scenario "S4 crossing: an 11990-byte file pushed past 12000 is refused; exactly 12000 passes, 12001 refuses"
wt=$(make_project crossing 11990)
printf -- '- Pitfall: the dev server caches shaders; restart it after editing.\n' >> "$wt/AGENTS.md"
crossed=$(size_of "$wt/AGENTS.md")
run_helper "$wt"
check "exit 1 (refused)" eq "$RC" 1
check "names size and the 11990-byte fork point" has "$OUT" "is $crossed bytes, over the $BUDGET-byte budget and larger than the 11990 bytes where this branch left the default branch"
check "says to cut to the budget (12000), not the smaller fork point" has "$OUT" "cut it to $BUDGET bytes or less"
write_memory "$wt/AGENTS.md" 12000
run_helper "$wt"
check "exactly 12000 bytes passes" eq "$RC" 0
write_memory "$wt/AGENTS.md" 12001
run_helper "$wt"
check "12001 bytes refuses" eq "$RC" 1

############################################################################
scenario "S5 over budget unchanged or shrunk passes, and an older section is kept verbatim"
wt=$(make_project over-unchanged 15000)
before=$(sha256sum < "$wt/AGENTS.md")
run_helper "$wt"
check "unchanged over-budget file: exit 0" eq "$RC" 0
check "reports unchanged" has "$OUT" "unchanged:"
check "older ## Maintaining section not rewritten (file byte-identical)" eq "$(sha256sum < "$wt/AGENTS.md")" "$before"
echo "  -- same check driven from outside the worktree with a path argument --"
run_helper "$WORK" "$wt"
check "path-argument run: exit 0" eq "$RC" 0
write_memory "$wt/AGENTS.md" 14500
run_helper "$wt"
check "shrunk over-budget file (14500 < 15000): exit 0" eq "$RC" 0

############################################################################
scenario "S6 no resolvable default branch: the budget alone applies"
nogit=$WORK/nogit
mkdir -p "$nogit"
write_memory "$nogit/AGENTS.md" 12000
ln -s AGENTS.md "$nogit/CLAUDE.md"
run_helper "$nogit"
check "not a git repo, 12000 bytes: exit 0" eq "$RC" 0
write_memory "$nogit/AGENTS.md" 12001
run_helper "$nogit"
check "not a git repo, 12001 bytes: exit 1" eq "$RC" 1
check "says no fork point to compare against" has "$OUT" "(no point where this branch left the default branch to compare against)"
check "says cut to the budget" has "$OUT" "cut it to $BUDGET bytes or less"
wt=$(make_project no-origin-head 15000)
git -C "$WORK/clones/no-origin-head" remote set-head origin -d
run_helper "$wt"
check "clone with origin/HEAD removed, unchanged 15000: exit 1 (budget alone)" eq "$RC" 1
check "budget-alone message" has "$OUT" "no point where this branch left the default branch"
local_only=$WORK/local-only
mkdir -p "$local_only"; git -C "$local_only" init -q
write_memory "$local_only/AGENTS.md" 15000; ln -s AGENTS.md "$local_only/CLAUDE.md"
git -C "$local_only" add -A; git -C "$local_only" commit -qm seed
run_helper "$local_only"
check "repo without any remote, 15000: exit 1 (budget alone)" eq "$RC" 1

############################################################################
scenario "S7 baseline is the fork point, not the moving origin/HEAD tip"
wt=$(make_project main-shrank 15000)
land_on_main main-shrank 14000
echo "  origin/HEAD:AGENTS.md is now $(git -C "$wt" cat-file -s origin/HEAD:AGENTS.md) bytes; worktree file untouched at $(size_of "$wt/AGENTS.md")"
run_helper "$wt"
check "untouched branch is not refused after main shrank the file" eq "$RC" 0
wt=$(make_project main-grew 15000)
land_on_main main-grew 16000
write_memory "$wt/AGENTS.md" 15500
echo "  origin/HEAD:AGENTS.md is now $(git -C "$wt" cat-file -s origin/HEAD:AGENTS.md) bytes; worktree grew its file to 15500"
run_helper "$wt"
check "branch growth past its fork point is refused even though main grew more" eq "$RC" 1
check "cut target is the fork point (15000), not main's tip (16000)" has "$OUT" "cut it to 15000 bytes or less"

############################################################################
scenario "S8 over-budget file lacking the section: injection grows it, so the helper refuses and keeps the section"
wt=$(make_project no-section 15000 AGENTS.md no)
run_helper "$wt"
check "exit 1" eq "$RC" 1
check "reports the injection before refusing" has "$OUT" "updated: added ## Maintaining this file to AGENTS.md"
check "refusal compares against the 15000-byte fork point" has "$OUT" "larger than the 15000 bytes where this branch left the default branch"
check "injected section stays in place" grep -Fqx '## Maintaining this file' "$wt/AGENTS.md"
echo "  -- worker cuts 1500 bytes of feature notes, keeping the section --"
python3 -I - "$wt/AGENTS.md" <<'PY'
import sys
p = sys.argv[1]
out, cut = [], 0
for ln in open(p, encoding="utf-8").read().splitlines(keepends=True):
    if ln.startswith("- Feature ") and cut < 1500:
        cut += len(ln.encode()); continue
    out.append(ln)
open(p, "w", encoding="utf-8").write("".join(out))
PY
run_helper "$wt"
check "after cutting: exit 0, reports unchanged (section already there)" eq "$RC:$(has "$OUT" unchanged: && echo y)" "0:y"

############################################################################
scenario "S9 promoting a lone over-budget CLAUDE.md compares it against itself"
wt=$(make_project lone-claude 15000 CLAUDE.md)
run_helper "$wt"
check "exit 0" eq "$RC" 0
check "reports promoted" has "$OUT" "promoted: moved CLAUDE.md to AGENTS.md and symlinked CLAUDE.md -> AGENTS.md"
check "AGENTS.md is a real file, CLAUDE.md a symlink to it" eq "$( [ -f "$wt/AGENTS.md" ] && [ ! -L "$wt/AGENTS.md" ] && readlink "$wt/CLAUDE.md")" AGENTS.md

############################################################################
scenario "S10 adversarial: project in a monorepo subdirectory uses that subdirectory's fork-point file"
wt=$(make_project mono 15000 AGENTS.md yes packages/app)
run_helper "$wt/packages/app"
check "unchanged 15000-byte packages/app/AGENTS.md passes" eq "$RC" 0
append_feature_story "$wt/packages/app/AGENTS.md"
run_helper "$wt/packages/app"
check "grown packages/app/AGENTS.md refused against its 15000-byte fork point" eq "$RC:$(has "$OUT" "larger than the 15000 bytes" && echo y)" "1:y"

############################################################################
scenario "S11 ship brief: the Project memory section states the contract and the run-last, cut-before-adding step"
FMH=$WORK/fm-home
mkdir -p "$FMH/data"
printf '$ FM_HOME=<work>/fm-home fm-brief.sh live-memory-c1 demo-game --mode no-mistakes\n'
FM_HOME="$FMH" "$ROOT/bin/fm-brief.sh" live-memory-c1 demo-game --mode no-mistakes > "$WORK/brief.out" 2>&1
brc=$?
sed "s#$WORK/#<work>/#g; s/^/  | /" "$WORK/brief.out"
echo "  [exit $brc]"
brief=$FMH/data/live-memory-c1/brief.md
check "brief scaffolded" [ -f "$brief" ]
awk '/^# Project memory$/{on=1} on && /^# / && !/^# Project memory$/{exit} on' "$brief" > "$EVID/S11-brief-project-memory.md"
sec=$(cat "$EVID/S11-brief-project-memory.md")
echo "  --- brief.md # Project memory ---"; sed 's/^/  > /' <<<"$sec"
check "section says AGENTS.md is a short operating file, not a feature description" has "$sec" "is a short operating file, not a feature description"
check "section lists what it holds (project, commands, hard rules, pitfalls, map)" has "$sec" "what the project is, commands, hard rules, pitfalls that already cost someone time, and a short map"
check "section says a normal feature change does not touch AGENTS.md" has "$sec" "A normal feature change does not touch \`AGENTS.md\`"
check "section says run the helper as the last step before the final commit" has "$sec" "run \`$ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree as your last step before your final commit"
check "section says cut before adding and never work around the refusal" has "$sec" "If it refuses, cut before adding"
check "section says never work around" has "$sec" "never work around the refusal"
check "brief does not repeat the budget number (helper owns it)" lacks "$sec" "12000"
check "brief does not repeat the budget number with a separator" lacks "$sec" "12,000"
check "old add-the-section-in-the-same-pass step is gone" lacks "$sec" "in the same pass"

printf '\n==================== RESULT ====================\nchecks passed: %d  failed: %d\n' "$PASSES" "$FAILS"
[ "$FAILS" -eq 0 ]
