#!/usr/bin/env bash
# Ensure a project worktree follows the agent-memory file convention.
# AGENTS.md is the real project-intrinsic knowledge file; CLAUDE.md is a
# relative symlink to it for compatibility. Creates a minimal AGENTS.md skeleton
# when neither file exists, promotes a real CLAUDE.md file when it is the only
# file present, and refuses to clobber distinct real files or wrong symlinks.
# Owns the canonical "## Maintaining this file" self-governance wording for
# project AGENTS.md files, injecting it idempotently into created skeletons,
# promoted CLAUDE.md files, and any existing AGENTS.md that still lacks it.
# Refuses a case-variant real memory file such as a lowercase agents.md, whose
# CLAUDE.md symlink would carry an uppercase literal target that dangles on a
# case-sensitive filesystem (issue #389).
# Enforces the AGENTS.md byte budget (AGENTS_MD_BUDGET) on every successful
# run: it exits non-zero, naming the size to cut to, when AGENTS.md is over the
# budget AND larger than the memory file where this branch left the default
# branch (git merge-base HEAD origin/HEAD: AGENTS.md there, else a real
# CLAUDE.md there, else none). A file already over the budget may stay or
# shrink but never grow on a branch; one under it may never cross it.
# When origin/HEAD or that merge-base cannot be resolved, the budget alone
# applies. The file changes the run made stay in place for the worker to cut.
# This is a worktree utility for crewmates, not a supervision script, so it does
# not call fm-guard.sh.
# Usage: fm-ensure-agents-md.sh [repo-or-worktree-dir]
set -eu

usage() {
  echo "usage: fm-ensure-agents-md.sh [repo-or-worktree-dir]" >&2
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac
[ "$#" -le 1 ] || { usage; exit 1; }

DIR=${1:-.}
[ -d "$DIR" ] || { echo "error: not a directory: $DIR" >&2; exit 1; }
DIR=$(cd "$DIR" && pwd -P)
cd "$DIR"

AGENTS=AGENTS.md
CLAUDE=CLAUDE.md
AGENTS_MD_BUDGET=12000

write_maintenance_section() {
  cat <<EOF
## Maintaining this file

This file holds only what almost every session needs and the code cannot show: what the project is in one short paragraph, plain commands to set up, test, lint, and run, hard rules, pitfalls that already cost someone time, and a short map with one line per folder or entry point.
It never holds how a feature works, feature lists or history, design narrative, balance numbers or measurement results, or long tool option lists; those live in the code, tests, PRs, the README, or a \`docs/\` file with a one-line pointer here saying when to read it.
A normal feature change does not touch this file: add a line only for a new command, hard rule, or pitfall the next session would otherwise hit, and cut something when the file nears its budget.
Budget: $AGENTS_MD_BUDGET bytes; a file over it may shrink but never grow, and one under it may not cross it, so cut before adding.
EOF
}

# Print the size in bytes of the memory file where this branch left the default
# branch: AGENTS.md at git merge-base HEAD origin/HEAD, else a real (non-symlink)
# CLAUDE.md there, else 0. Returns non-zero when origin/HEAD or that merge-base
# cannot be resolved, so the caller applies the budget alone.
fork_point_size() {
  local base path entry
  base=$(git merge-base HEAD origin/HEAD 2>/dev/null) || return 1
  for path in "$AGENTS" "$CLAUDE"; do
    entry=$(git ls-tree -l "$base" -- "$path" 2>/dev/null) || return 1
    case "$entry" in
      100644\ *|100755\ *)
        printf '%s\n' "$entry" | awk '{ print $4 }'
        return 0
        ;;
    esac
  done
  echo 0
}

# Refuse an AGENTS.md that is over the budget and larger than where this branch
# left the default branch.
enforce_budget() {
  local size base limit
  size=$(wc -c < "$AGENTS" | tr -d '[:space:]')
  [ "$size" -gt "$AGENTS_MD_BUDGET" ] || return 0
  if base=$(fork_point_size); then
    [ "$size" -gt "$base" ] || return 0
    limit=$base
    [ "$limit" -ge "$AGENTS_MD_BUDGET" ] || limit=$AGENTS_MD_BUDGET
    echo "over budget: AGENTS.md in $DIR is $size bytes, over the $AGENTS_MD_BUDGET-byte budget and larger than the $base bytes where this branch left the default branch; cut it to $limit bytes or less before adding anything" >&2
  else
    echo "over budget: AGENTS.md in $DIR is $size bytes, over the $AGENTS_MD_BUDGET-byte budget (no point where this branch left the default branch to compare against); cut it to $AGENTS_MD_BUDGET bytes or less before adding anything" >&2
  fi
  echo "cut how features work, feature lists or history, design narrative, numbers or measurements, and long option lists; move what is still needed into the code, tests, README, or a docs/ file with a one-line pointer from AGENTS.md" >&2
  exit 1
}

# Report a successful run, then hold the result to the budget.
finish() {
  echo "$1"
  enforce_budget
  exit 0
}

write_maintenance_section_with_eol() {
  local eol=$1 line
  while IFS= read -r line; do
    printf '%s%s' "$line" "$eol"
  done < <(write_maintenance_section)
}

# Idempotently append the canonical self-governance section to AGENTS.md when it
# is absent. Sets MAINT_INJECTED=1 when it appends and 0 when the section is
# already present, so callers can report whether the file changed.
MAINT_INJECTED=0
ensure_maintenance_section() {
  MAINT_INJECTED=0
  if grep -Fqx '## Maintaining this file' "$AGENTS" ||
    grep -Fqx $'## Maintaining this file\r' "$AGENTS"; then
    return 0
  fi
  local eol=$'\n' sep=''
  if LC_ALL=C grep -q $'\r$' "$AGENTS"; then
    eol=$'\r\n'
  fi
  if [ -s "$AGENTS" ]; then
    if [ -n "$(tail -c 1 "$AGENTS")" ]; then
      sep="${eol}${eol}"
    else
      sep=$eol
    fi
  fi
  {
    printf '%s' "$sep"
    write_maintenance_section_with_eol "$eol"
  } >> "$AGENTS"
  MAINT_INJECTED=1
}

write_skeleton() {
  cat > "$AGENTS" <<'EOF'
# Project agent memory

<!-- What this project is, in one short paragraph. -->

## Commands

<!-- Plain commands to set up, test, lint, and run. -->

## Hard rules

<!-- Rules every change must follow. -->

## Pitfalls

<!-- Mistakes that already cost someone time. -->

## Map

<!-- One line per folder or entry point, pointing where to look. -->
EOF
  ensure_maintenance_section
}

is_correct_claude_symlink() {
  [ -L "$CLAUDE" ] || return 1
  target=$(readlink "$CLAUDE")
  case "$target" in
    "$AGENTS"|"./$AGENTS") return 0 ;;
  esac
  [ -e "$AGENTS" ] || return 1
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$CLAUDE" "$AGENTS" <<'PY'
import os
import sys
sys.exit(0 if os.path.realpath(sys.argv[1]) == os.path.realpath(sys.argv[2]) else 1)
PY
    return $?
  fi
  return 1
}

# Refuse a case-variant real memory file (issue #389). On a case-insensitive
# filesystem an existing lowercase agents.md satisfies every [ -e AGENTS.md ]
# test below, so the script would emit a CLAUDE.md symlink whose uppercase
# literal target dangles once the tree is checked out on a case-sensitive
# filesystem. Reading the real directory entries catches the mismatch on both
# filesystem kinds; surface it for manual reconciliation instead of linking blindly.
for entry in *; do
  if [ ! -e "$entry" ] && [ ! -L "$entry" ]; then
    continue
  fi
  if [ "$entry" != "$AGENTS" ]; then
    case "$entry" in
      [Aa][Gg][Ee][Nn][Tt][Ss].[Mm][Dd])
        echo "conflict: memory file is named $entry in $DIR but the convention is AGENTS.md; rename it to AGENTS.md so CLAUDE.md links portably" >&2
        exit 1
        ;;
    esac
  fi
done

if [ -L "$AGENTS" ]; then
  echo "conflict: AGENTS.md is a symlink in $DIR; expected AGENTS.md to be the real file" >&2
  exit 1
fi
if [ -e "$AGENTS" ] && [ ! -f "$AGENTS" ]; then
  echo "conflict: AGENTS.md exists in $DIR but is not a regular file" >&2
  exit 1
fi

if [ -e "$AGENTS" ]; then
  if [ -L "$CLAUDE" ]; then
    if is_correct_claude_symlink; then
      ensure_maintenance_section
      if [ "$MAINT_INJECTED" -eq 1 ]; then
        finish "updated: added ## Maintaining this file to AGENTS.md in $DIR"
      fi
      finish "unchanged: AGENTS.md with CLAUDE.md -> AGENTS.md in $DIR"
    fi
    echo "conflict: CLAUDE.md is a symlink in $DIR but does not point to AGENTS.md" >&2
    exit 1
  fi
  if [ ! -e "$CLAUDE" ]; then
    ensure_maintenance_section
    ln -s "$AGENTS" "$CLAUDE"
    if [ "$MAINT_INJECTED" -eq 1 ]; then
      finish "updated: added ## Maintaining this file to AGENTS.md and symlinked CLAUDE.md -> AGENTS.md in $DIR"
    fi
    finish "symlinked: CLAUDE.md -> AGENTS.md in $DIR"
  fi
  if [ -f "$CLAUDE" ]; then
    echo "conflict: both AGENTS.md and CLAUDE.md are real files in $DIR; reconcile them manually" >&2
    exit 1
  fi
  echo "conflict: CLAUDE.md exists in $DIR but is not a regular file or symlink" >&2
  exit 1
fi

if [ -L "$CLAUDE" ]; then
  if is_correct_claude_symlink; then
    write_skeleton
    finish "created: AGENTS.md and kept CLAUDE.md -> AGENTS.md in $DIR"
  fi
  echo "conflict: CLAUDE.md is a symlink in $DIR but AGENTS.md is missing and the link does not point to AGENTS.md" >&2
  exit 1
fi

if [ -e "$CLAUDE" ]; then
  if [ -f "$CLAUDE" ]; then
    mv "$CLAUDE" "$AGENTS"
    ensure_maintenance_section
    ln -s "$AGENTS" "$CLAUDE"
    finish "promoted: moved CLAUDE.md to AGENTS.md and symlinked CLAUDE.md -> AGENTS.md in $DIR"
  fi
  echo "conflict: CLAUDE.md exists in $DIR but is not a regular file or symlink" >&2
  exit 1
fi

write_skeleton
ln -s "$AGENTS" "$CLAUDE"
finish "created: AGENTS.md and CLAUDE.md -> AGENTS.md in $DIR"
