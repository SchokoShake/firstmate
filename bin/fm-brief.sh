#!/usr/bin/env bash
# Scaffold a crewmate brief or persistent secondmate charter at
# data/<task-id>/brief.md under the active firstmate home.
# For ships and scouts replace the standalone {TASK} line with the captain's
# own words and the behaviour they accepted. For routine work without a direct
# request say so and name its source and authorized outcome. Put only your
# added context, constraints and hypotheses under Firstmate's interpretation.
# Leave that heading in place even when you have nothing to add.
# Stop on any preparation error. Trying to overwrite a brief closes fresh
# dispatch for that id. Use a new id for new work, fm-control for a relaunch
# and fm-spawn.sh --redispatch to spawn a recorded task afresh.
# Usage: fm-brief.sh <task-id> <repo-name> --mode <no-mistakes|direct-PR|local-only> [--herdr-lab] [--ci-absent <local-evidence>]
#        fm-brief.sh <task-id> <repo-name> --mode direct-PR --lookout-review [--herdr-lab]
#        fm-brief.sh <task-id> <repo-name> --mode direct-PR --stack [--herdr-lab]
#        fm-brief.sh <task-id> <repo-name> --mode <mode> [--lookout-review] [--ci-absent <local-evidence>] --promote
#        fm-brief.sh <task-id> <repo-name> --scout [--herdr-lab]
#        fm-brief.sh <task-id> --secondmate {<project>...|--no-projects}
#        fm-brief.sh --pr-decisions --mode <no-mistakes|direct-PR> [--stack]
#        fm-brief.sh --validation-step [--ci-absent <local-evidence>]
#        fm-brief.sh --lookout-review-step
#   For no-mistakes, confirm the repository and target branch's CI at intake.
#   Use --ci-absent only for a confirmed absence of checks with an authorized
#   per-run skip. Supply the approved local verification as its argument.
#   --promote rewrites an existing scout brief as the ship brief of that mode. It
#   keeps the # Task section and a Herdr lab contract, and leaves the scout brief
#   beside it as brief.scout.md. bin/fm-promote.sh calls it.
#   --validation-step, --pr-decisions and --lookout-review-step each print one section
#   of a ship brief and write nothing, for a scout promoted before --promote existed.
#   --scout writes the scout contract instead: the deliverable is a report at
#   data/<task-id>/report.md (no branch, no push, no PR) and the worktree is scratch.
#   --secondmate writes a persistent secondmate charter. The project list
#   is cloned into the secondmate home, while the natural-language scope
#   tells the main firstmate when to route work there; routine churn stays in its own home;
#   captain-relevant escalations and marked from-firstmate replies append to this
#   home's status file.
#   --no-projects writes a project-less charter for a domain whose subject is the
#   firstmate repo itself (its home is a firstmate worktree, its crews take pooled
#   worktrees of the same repo). It is mutually exclusive with a project list, and
#   omitting both still fails loudly so an accidental omission is never silent.
#   Set FM_SECONDMATE_CHARTER='<charter>' to fill the charter text.
#   Set FM_SECONDMATE_SCOPE='<scope>' to write a routing scope distinct from the charter text.
#   --herdr-lab is mandatory when the task will issue Herdr lifecycle commands.
#   It adds the hard isolation contract backed by bin/fm-herdr-lab.sh.
#   The flag must be explicit because {TASK} is filled after scaffolding and the
#   caller-supplied repo string cannot reliably identify this repo. Briefs made
#   without it carry a loud declaration so an omitted contract cannot be silent.
# For ship tasks, --mode is REQUIRED and shapes the definition of done. Firstmate
# resolves it per task at intake (AGENTS.md section 7); data/projects.md holds the
# captain's standing posture as context, and this script never reads it:
#   no-mistakes  implement -> /no-mistakes pipeline -> PR -> configured merge authority
#   direct-PR    implement -> push + open PR via gh-axi (no pipeline) -> configured merge authority
#   local-only   implement on branch, stop and report "ready in branch" (no push/PR);
#                the configured merge authority approves, firstmate merges to local main
# The no-mistakes definition of done also owns the superseded-run steps: how a worker
# replaces a validation run whose work a captain instruction invalidated. AGENTS.md
# section 7 owns when that applies.
# no-mistakes-prod-only is a registry policy, not a task mode; resolve it to one of
# the three concrete modes at intake before calling this script.
# --stack is the stacked-chain variant, used whenever dependent work ships as a
# chain of PRs. It requires --mode direct-PR, because no-mistakes validates
# against the default branch only and local-only opens no PR. Its definition of
# done requires one NATIVE GitHub stack built with gh stack, per-layer local
# checks in each PR body, and a done line quoting a passing
# bin/fm-stack-check.sh proof; PRs whose bases merely chain never satisfy it.
# The captain merges the stack: firstmate never merges a stacked PR.
# Its contract line reads "Delivery contract: mode=direct-PR stack=native";
# bin/fm-pr-check.sh reads it, and its header owns what that line refuses.
# --lookout-review is the opt-in self-review before handover, valid only with
# --mode direct-PR and without --stack: no-mistakes runs its own review, local-only
# opens no PR, and a stack would need one run per layer. Firstmate passes it when the
# project's registry line carries +lookout-review (bin/fm-project-mode.sh reads that
# line; this script still never does). The brief gains one section: once the PR is
# open and the worker's own tests and lint pass, one `lookout inline-review` run on
# the PR, every finding fixed or answered, tests rerun, the fixes pushed, and one
# result line in the PR body and the done line. One run per handoff and nothing left
# running, and a review that is missing or fails never holds the PR back. That
# section is this script's to define; Lookout's own `inline-review --help` owns the
# command and its result. Its contract line reads
# "Delivery contract: mode=direct-PR review=lookout", which bin/fm-spawn.sh reads for
# its advisory notice.
# The generated ship brief records the chosen mode as a fixed machine-readable
# "Delivery contract: mode=<mode>" line. bin/fm-spawn.sh reads that line and refuses
# to launch a ship task whose explicit --mode disagrees, so an adjusted brief and the
# recorded task metadata cannot drift apart.
# Ship briefs begin with a worktree-isolation assertion before the branch step.
# Every ship variant also has the worker search open PRs and remote branches for a
# colleague's work on the same problem, right after setup and again just before its
# PR (local-only: before reporting ready), and raise needs-decision on a real overlap
# instead of opening a competing PR.
# Every PR-based ship variant (not local-only, which opens no PR) carries one
# "Decisions in your PR" section: a pointer to Lookout's record-decisions skill,
# which owns the PR body's `## Decisions` rules, plus how that body gets the
# section in this mode. In no-mistakes mode the pipeline writes the body, so the
# worker inserts the section into the live PR before reporting it and restores it
# after any later run that regenerates the body; it stays out of --intent, which
# is review criteria, not the worker's own choices.
# Both crewmate scaffolds carry two standing commit-hygiene rules that survive the per-repo
# rewriting the Setup/branch step invites: the never-add-an-agent-co-author ban (AGENTS.md
# section 1) as rule 2, and the never-override-the-git-identity ban as rule 3.
# They live in Rules rather than Setup because Setup is the part firstmate rewrites per repo,
# and a rule written there is lost with that rewrite.
# The secondmate charter omits both: a secondmate commits nothing itself and delegates project
# work to crewmates whose own briefs carry the rules.
# Both crewmate scaffolds end with the captain's private worker standards when the
# active home has them, so they reach every worker by construction rather than by
# firstmate copying them in: data/brief-standards.md for every ship and scout brief,
# then data/project-notes/<repo-name>.md for that project, both read from the home's
# data directory (FM_DATA_OVERRIDE when set), which is gitignored. Their text is
# appended verbatim under one "# Captain's standards" heading whose opening lines tell
# the worker to follow it like the rest of the brief. A missing or whitespace-only file
# adds nothing, so with neither present the brief is unchanged. A path that exists but
# is not a readable regular file stops the scaffold rather than leaving the standards
# out silently. A <repo-name> that is not a plain name (it holds a slash, or is . or
# ..) looks up no project notes and says so on stderr. The secondmate charter and the
# print-only modes carry neither file: a charter is not a worker brief, and the crews a
# secondmate briefs get the files of the secondmate's own home.
# --mode is refused on scout and secondmate scaffolds: a scout's deliverable is a
# report rather than a merge, and a charter is not a delivery contract.
# There is no --yolo flag here. The worker never owns approval decisions, so yolo is
# a spawn-time and firstmate-side input only (AGENTS.md section 7).
# Every scaffold's status protocol distinguishes the configured
# declared-external-wait verb (FM_CLASSIFY_PAUSED_VERB, default "paused") from
# "blocked:": pause for a known external wait expected to clear on its own,
# blocked when firstmate must act.
# Ship tasks include a project-memory section that keeps a project AGENTS.md a
# short operating file rather than a feature description, and has the crewmate
# run fm-ensure-agents-md.sh as its last step before its final commit; that
# helper owns the full contract, its self-governance section, and the byte
# budget it enforces, and the crewmate cuts rather than works around a refusal.
# Refuses to overwrite an existing brief, except with --promote.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

# shellcheck source=bin/fm-marker-lib.sh
. "$SCRIPT_DIR/fm-marker-lib.sh"
# shellcheck source=bin/fm-brief-lib.sh
. "$SCRIPT_DIR/fm-brief-lib.sh"
# shellcheck source=bin/fm-pr-lib.sh
. "$SCRIPT_DIR/fm-pr-lib.sh"
# shellcheck source=bin/fm-classify-lib.sh
. "$SCRIPT_DIR/fm-classify-lib.sh"
PAUSED_VERB=${FM_CLASSIFY_PAUSED_VERB:-$FM_CLASSIFY_PAUSED_VERB_DEFAULT}

resolve_directory_input() {
  local name=$1 path=$2 resolved
  case "$path" in
    /*) printf '%s\n' "$path"; return 0 ;;
  esac
  resolved=$(CDPATH='' cd -- "$path" 2>/dev/null && pwd -P) || {
    echo "error: $name directory cannot be resolved: $path" >&2
    return 1
  }
  printf '%s\n' "$resolved"
}

FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
FM_HOME=$(resolve_directory_input FM_HOME "${FM_HOME:-${FM_ROOT_OVERRIDE:-$FM_ROOT}}") || exit 1
if [ -n "${FM_DATA_OVERRIDE:-}" ]; then
  DATA=$(resolve_directory_input FM_DATA_OVERRIDE "$FM_DATA_OVERRIDE") || exit 1
else
  DATA="$FM_HOME/data"
fi
if [ -n "${FM_STATE_OVERRIDE:-}" ]; then
  STATE=$(resolve_directory_input FM_STATE_OVERRIDE "$FM_STATE_OVERRIDE") || exit 1
else
  STATE="$FM_HOME/state"
fi
KIND=ship
HERDR_LAB=0
NO_PROJECTS=0
STACK=0
PROMOTE=0
PR_DECISIONS=0
VALIDATION_STEP=0
unset LOCAL_EVIDENCE
LOOKOUT_REVIEW=0
LOOKOUT_REVIEW_STEP=0
MODE=
MODE_SET=0
POS=()
PARSE_ERROR=
want_value=
for a in "$@"; do
  if [ -n "$want_value" ]; then
    case "$a" in
      --*) PARSE_ERROR=${PARSE_ERROR:-"error: --$want_value requires a value"} ;;
      *)
        case "$want_value" in
          mode) MODE=$a; MODE_SET=1 ;;
          ci-absent) LOCAL_EVIDENCE=$a ;;
          *) echo "error: internal parser state for --$want_value" >&2; exit 1 ;;
        esac
        want_value=
        continue
        ;;
    esac
    want_value=
  fi
  case "$a" in
    --scout) KIND=scout ;;
    --secondmate) KIND=secondmate ;;
    --herdr-lab) HERDR_LAB=1 ;;
    --stack) STACK=1 ;;
    --promote) PROMOTE=1 ;;
    --pr-decisions) PR_DECISIONS=1 ;;
    --validation-step) VALIDATION_STEP=1 ;;
    --ci-absent) want_value=ci-absent ;;
    --ci-absent=*) LOCAL_EVIDENCE=${a#--ci-absent=} ;;
    --lookout-review) LOOKOUT_REVIEW=1 ;;
    --lookout-review-step) LOOKOUT_REVIEW_STEP=1 ;;
    --no-projects) NO_PROJECTS=1 ;;
    --mode) want_value=mode ;;
    --mode=*) MODE=${a#--mode=}; MODE_SET=1 ;;
    # yolo never reaches the worker: it is firstmate's approval authority, not a
    # brief input. Refuse it loudly so it is never silently dropped here and then
    # believed to have been recorded.
    --yolo|--yolo=*) PARSE_ERROR=${PARSE_ERROR:-"error: --yolo is not a brief input; pass it to bin/fm-spawn.sh, which records the task's approval posture"} ;;
    *) POS+=("$a") ;;
  esac
done
[ -z "$want_value" ] || PARSE_ERROR=${PARSE_ERROR:-"error: --$want_value requires a value"}

# Any attempt on an existing brief closes its fresh dispatch before another
# input error can leave that saved brief launchable.
ID=${POS[0]:-}
BRIEF="$DATA/$ID/brief.md"
if [ "$PROMOTE" -eq 1 ]; then
  [ "$KIND" = ship ] && [ -n "$ID" ] && [ -f "$BRIEF" ] || PARSE_ERROR=${PARSE_ERROR:-"error: --promote needs the scout brief it rewrites as a ship brief; there is none at $BRIEF"}
elif [ -n "$ID" ] && fm_task_id_creation_valid "$ID" && { [ -e "$BRIEF" ] || [ -L "$BRIEF" ]; }; then
  [ "$KIND" = secondmate ] || fm_brief_record "$BRIEF" closed
  echo "error: $BRIEF already exists; choose a fresh task id for new work" >&2
  exit 1
fi
[ -z "$PARSE_ERROR" ] || { echo "$PARSE_ERROR" >&2; exit 1; }

if [ "$VALIDATION_STEP" -eq 1 ]; then
  if [ "$KIND" != ship ] || [ "${#POS[@]}" -gt 0 ] || (( MODE_SET || HERDR_LAB || NO_PROJECTS || STACK || PR_DECISIONS || LOOKOUT_REVIEW || LOOKOUT_REVIEW_STEP )); then
    echo "error: --validation-step accepts only --ci-absent <local-evidence>" >&2
    exit 1
  fi
  MODE=no-mistakes
  MODE_SET=1
fi
if [ "${LOCAL_EVIDENCE+x}" ]; then
  if [ "$MODE" != no-mistakes ] || [ "$PR_DECISIONS" -eq 1 ] || [[ "$LOCAL_EVIDENCE" != *[![:space:]]* ]]; then
    echo "error: --ci-absent requires approved local evidence for no-mistakes" >&2
    exit 1
  fi
fi

# --lookout-review-step prints the one section and needs no mode: the step is the
# same for every PR it can apply to, which is a single direct-PR one.
if [ "$LOOKOUT_REVIEW_STEP" -eq 1 ]; then
  if [ "$#" -ne 1 ]; then
    echo "error: --lookout-review-step takes no other argument: it prints the Lookout review section and scaffolds nothing" >&2
    exit 1
  fi
  KIND=lookout-review-step
fi

# Ship delivery mode is an explicit per-task decision (AGENTS.md section 7). A
# missing or invalid value stops the scaffold rather than silently defaulting.
if [ "$KIND" = ship ]; then
  [ "$MODE_SET" -eq 1 ] || {
    echo "error: ship briefs require --mode <no-mistakes|direct-PR|local-only>; resolve it at intake from the captain's instruction and the project's registered posture in data/projects.md" >&2
    exit 1
  }
  case "$MODE" in
    no-mistakes|direct-PR|local-only) ;;
    no-mistakes-prod-only)
      echo "error: no-mistakes-prod-only is a registry policy, not a task mode; classify this task's surface and resolve it to no-mistakes or direct-PR at intake" >&2
      exit 1 ;;
    *) echo "error: --mode must be one of no-mistakes, direct-PR, local-only (got '$MODE')" >&2; exit 1 ;;
  esac
elif [ "$MODE_SET" -eq 1 ]; then
  echo "error: --mode applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
  exit 1
fi
if [ "$STACK" -eq 1 ]; then
  [ "$KIND" = ship ] || {
    echo "error: --stack applies only to ship briefs; a scout delivers a report and a secondmate charter is not a delivery contract" >&2
    exit 1
  }
  [ "$MODE" = direct-PR ] || {
    echo "error: --stack requires --mode direct-PR: no-mistakes validates against the default branch only and cannot ship a stack, and local-only opens no PR" >&2
    exit 1
  }
fi
if [ "$LOOKOUT_REVIEW" -eq 1 ]; then
  [ "$KIND" = ship ] || {
    echo "error: --lookout-review applies only to ship briefs: a scout delivers a report and a secondmate charter opens no PR" >&2
    exit 1
  }
  [ "$MODE" = direct-PR ] || {
    echo "error: --lookout-review requires --mode direct-PR: no-mistakes already runs its own review, and local-only opens no PR" >&2
    exit 1
  }
  [ "$STACK" -eq 0 ] || {
    echo "error: --lookout-review cannot be combined with --stack: the step is one run on one PR, and a stack would need one per layer" >&2
    exit 1
  }
fi
if [ "$PR_DECISIONS" -eq 1 ]; then
  if [ "$KIND" != ship ] || [ "$HERDR_LAB" -eq 1 ] || [ "$NO_PROJECTS" -eq 1 ] || [ "$LOOKOUT_REVIEW" -eq 1 ] || [ "${#POS[@]}" -gt 0 ]; then
    echo "error: --pr-decisions takes only --mode and --stack: it prints the PR Decisions section and scaffolds nothing" >&2
    exit 1
  fi
  [ "$MODE" != local-only ] || {
    echo "error: --pr-decisions needs a PR-based mode: local-only opens no PR" >&2
    exit 1
  }
fi

# The PR body's Decisions section, defined once for every PR-based ship variant
# and for --pr-decisions. Lookout's record-decisions skill owns the decision
# rules and shape, so this points to it; the fenced block is only a fallback for a
# worker that cannot read the skill, and review tooling parses that shape. Only
# the closing lines differ by mode, because only how the section reaches the PR
# body differs.
DECISIONS_SECTION=
if [ "$KIND" = ship ] && [ "$MODE" != local-only ]; then
IFS= read -r -d '' DECISIONS_SECTION <<'EOF' || true
# Decisions in your PR
Your PR body carries a `## Decisions` section so a reviewer can agree with, ask about, or challenge each decision behind the change.
Lookout's decision skill owns what counts as a decision, the exact `## Decisions` shape, and how to word each one: follow it while you work and at PR time.
Claude workers invoke it as `lookout:record-decisions`; any worker can read it with `gh api repos/SchokoShake/lookout/contents/skills/record-decisions/SKILL.md -H 'Accept: application/vnd.github.raw'` (plain gh, not gh-axi).
Only if neither works, use this bare shape, one bullet per decision:

```markdown
## Decisions

- **<the decision as a plain statement>**
  - Chose: <what this PR does, one sentence>
  - Instead of: <the real alternative a competent engineer could have taken>
  - Because: <the reason>
```
EOF
case "$MODE:$STACK" in
  direct-PR:1) IFS= read -r -d '' DECISIONS_WHERE <<'EOF' || true
Every layer's PR body carries its own section, for that layer's decisions.
EOF
    ;;
  direct-PR:*) IFS= read -r -d '' DECISIONS_WHERE <<'EOF' || true
Put the section in the body you open the PR with.
EOF
    ;;
  *) IFS= read -r -d '' DECISIONS_WHERE <<'EOF' || true
The pipeline writes the PR body, and `--intent` is review criteria rather than your own choices, so keep the section out of `--intent` and add it to the PR yourself.
Before reporting the PR ready, read the body with `gh pr view <PR url> --json body --template '{{.body}}' > <file>`, insert the section directly after its `## What Changed` section (at the top if there is none), and write it back with `gh pr edit <PR url> --body-file <file>`; use plain gh for both, because gh-axi escapes the body.
Change nothing else in the body: checks and later runs read the no-mistakes signature and the hidden attestation comment in it.
A later pipeline run rewrites the body, so check the section after every later run and restore it if it is gone.
EOF
    ;;
esac
DECISIONS_SECTION="$DECISIONS_SECTION"$'\n'"${DECISIONS_WHERE%$'\n'}"
fi
if [ "$PR_DECISIONS" -eq 1 ]; then
  printf '%s\n' "$DECISIONS_SECTION"
  exit 0
fi

if [ "$MODE" = no-mistakes ]; then
  IFS= read -r -d '' HANDOFF <<'EOF' || true
After committing, append `done: implementation committed, ready for validation` and stop for firstmate.
This is an intermediate handoff.
Firstmate will then instruct you to run /no-mistakes on this branch.
EOF
  if [ -n "${LOCAL_EVIDENCE:-}" ]; then
    IFS= read -r -d '' FINISH <<EOF || true
Firstmate confirmed no CI for this repository and target branch.
Use \`--skip=ci\` for this run only and verify the final PR head locally as approved below.
$LOCAL_EVIDENCE
If the target or checks differ, stop and report \`needs-decision:\` before proceeding.
Required checks always block delivery until they pass.
Once the remaining pipeline passes, the PR is open and local verification passes, append \`done: PR {url} CI absent, skipped - local verification passed: {evidence}\` and stop.
EOF
  else
    IFS= read -r -d '' FINISH <<'EOF' || true
Before starting validation, confirm checks apply to this repository and target branch.
If CI is absent, uncertain, entirely skipped or unexpectedly fails to register, stop and report `needs-decision:` for firstmate to confirm the gate and local evidence.
Never infer a skip from an empty check list or wait indefinitely.
Pending, missing or failed required checks block delivery.
When /no-mistakes confirms the current PR head passed its checks, report the PR and stop without waiting for merge.
Use `done: PR {url} checks green` only if all checks ran and passed.
If only optional checks were skipped, use `done: PR {url} passed {names}, skipped {names}` and never call skipped checks green.
EOF
  fi
  if [ "$VALIDATION_STEP" -eq 1 ]; then
    printf '%s%s' "$HANDOFF" "$FINISH"
    exit 0
  fi
fi

# The Lookout review section, defined once for the --lookout-review ship brief and
# for --lookout-review-step. It carries its own done line so a promoted scout, which
# has no ship brief, reports the same result a scaffolded worker does.
LOOKOUT_REVIEW_SECTION=
if [ "$LOOKOUT_REVIEW" -eq 1 ] || [ "$KIND" = lookout-review-step ]; then
IFS= read -r -d '' LOOKOUT_REVIEW_SECTION <<'EOF' || true
# Lookout review before handoff
This project has you run Lookout's full review on your own PR before handing it over, so the bugs it finds are fixed before the captain's review, which then judges the decisions.
Run it once the PR is open and your own tests and lint pass; it adds to them and never replaces them.
1. Check that this machine has the command: `lookout inline-review --help` must exit 0.
   If `lookout` is not on PATH or that check fails, do not install or update anything: go to step 5 with `not run ({why})`.
2. Run it exactly once, from this worktree, as a background command: `lookout inline-review <owner>/<repo>#<n> --out <dir>`, where `<dir>` is a new directory outside this worktree, in your scratch folder, so the run's logs are never committed.
   A run takes ten minutes or more, longer than a shell call usually waits: wait for that background command to exit, then read `<dir>/result.json`; `lookout inline-review --help` and Lookout's `docs/inline-review.md` own its shape.
   Exit 0 means complete, and exit 3 means incomplete but its findings stand; any other exit, or no `result.json`, means it failed: go to step 5 with `failed ({why})`.
   Leave nothing running: if you must stop it early, stop that command itself, which stops everything it started, and count the run as failed.
3. Settle every entry in its `findings` as fixed or answered, except a `praise` one, which needs neither:
   - fix each one whose `call` is `accepted`, unless you can show it is wrong;
   - weigh each `open` or `undecided` one, and fix it if it is real;
   - answer each one you do not fix with one line saying why, all in one PR comment (`gh pr comment <PR url> --body-file <file>`, plain gh); a fix that would change what this task asked for is never yours to make, so answer that one too;
   - leave its `decisions` and `set_aside` alone: the decisions are listed for the captain's review, and nothing in the run judges them.
4. Rerun your own tests and lint, then commit and push the fixes; if a fix changed a decision, make the PR's `## Decisions` section match.
   Never run the review a second time: one run per handoff, however many fixes it led to.
5. Add one line to the PR body, as a paragraph of its own just above its `## Decisions` section: `Lookout review: {n} findings, {f} fixed, {a} answered`, where `{n}` counts the ones you settled, with `, incomplete: {its gaps}` after it for exit 3, or `Lookout review: not run ({why})` or `Lookout review: failed ({why})`.
   Edit the body with plain gh, because gh-axi escapes it: `gh pr view <PR url> --json body --template '{{.body}}' > <file>`, add the line, then `gh pr edit <PR url> --body-file <file>`.
   Then append `done: PR {url} lookout: {that line without its "Lookout review: " prefix}` to the status file and stop.
   A review that did not run or failed never holds the PR back: report done the same way.
EOF
LOOKOUT_REVIEW_SECTION=${LOOKOUT_REVIEW_SECTION%$'\n'}
fi
if [ "$KIND" = lookout-review-step ]; then
  printf '%s\n' "$LOOKOUT_REVIEW_SECTION"
  exit 0
fi
fm_task_id_creation_valid "$ID" || { echo "error: invalid task id" >&2; exit 2; }

if [ "$KIND" = secondmate ] && [ "$HERDR_LAB" -eq 1 ]; then
  echo "error: --herdr-lab applies only to crewmate ship or scout briefs" >&2
  exit 1
fi

if [ "$NO_PROJECTS" -eq 1 ] && [ "$KIND" != secondmate ]; then
  echo "error: --no-projects applies only to --secondmate charters" >&2
  exit 1
fi

# The captain's worker standards (header), read before anything is written so an
# unreadable file refuses the scaffold without leaving a partial brief behind.
STANDARDS=
add_standards() {
  local path=$1 body
  [ -e "$path" ] || [ -L "$path" ] || return 0
  if [ ! -f "$path" ] || [ ! -r "$path" ]; then
    echo "error: $path is not a readable regular file; fix or remove it so the captain's standards are not left out of the brief" >&2
    exit 1
  fi
  body=$(cat -- "$path") || { echo "error: cannot read $path" >&2; exit 1; }
  case "$body" in
    *[![:space:]]*) ;;
    *) return 0 ;;
  esac
  [ -z "$STANDARDS" ] || STANDARDS="$STANDARDS"$'\n\n'
  STANDARDS="$STANDARDS$body"
}
if [ "$KIND" = ship ] || [ "$KIND" = scout ]; then
  add_standards "$DATA/brief-standards.md"
  case "${POS[1]:-}" in
    '') ;;
    .|..|*/*) echo "note: no project notes looked up for '${POS[1]}': not a plain project name" >&2 ;;
    *) add_standards "$DATA/project-notes/${POS[1]}.md" ;;
  esac
fi
STANDARDS_BLOCK=
if [ -n "$STANDARDS" ]; then
IFS= read -r -d '' STANDARDS_BLOCK <<'EOF' || true
# Captain's standards
The captain's standing rules for workers follow: the ones for every worker first, then any for this project.
Follow them like the rest of this brief: they bind you for the whole task, exactly as the sections above do.
EOF
STANDARDS_BLOCK=$'\n\n'"$STANDARDS_BLOCK"$'\n'"$STANDARDS"
fi

mkdir -p "$DATA/$ID"

shell_quote() {
  printf "'"
  printf '%s' "$1" | sed "s/'/'\\\\''/g"
  printf "'"
}

STATUS_FILE=$(shell_quote "$STATE/$ID.status")

# Standing rule 2 of both crewmate scaffolds, defined once so ship and scout cannot drift.
IFS= read -r -d '' COAUTHOR_RULE <<'EOF' || true
2. Never add an agent name as a commit co-author. No commit you make may carry a
   `Co-Authored-By:` trailer naming an agent, model, or tool - not your first commit, not a
   scratch commit, not a commit made in a later fix or validation round. This rule is
   unconditional: it still applies when the Setup section above has been rewritten for a repo
   with its own git identity or credential setup.
EOF
# `read -d ''` keeps the heredoc's trailing newline; the Rules template supplies its
# own, so trim it or every render gains a blank line inside the numbered list.
COAUTHOR_RULE=${COAUTHOR_RULE%$'\n'}

# Standing rule 10, the same for ship and scout. bin/fm-memory-cap.sh owns the cap.
MEMORY_RULE="10. Exit code 137 usually means a command outgrew the memory limit that you and everything you start share, and was killed: find out why it grew before you run it again."

# Standing rule 3, defined once beside rule 2 so ship and scout cannot drift.
# The fleet has one global git identity and no per-repo override, so there is nothing
# repo-specific left for a crew to set. Crews that set it anyway authored commits with the
# harness's own notion of the user's email, and on 2026-08-11 a Vercel deployment refused one
# of those commits because that address matched no GitHub account - only the commits GitHub
# itself authored were clean. The rule states BOTH halves deliberately: a bare prohibition
# sends a crew hunting for the "right" value, and naming the agent's own context as a
# forbidden source is what closes the hole the wrong email actually came through.
# A scout is bound exactly as a ship task is, because the contamination path is not the commit
# but the clone config, which outlives the worktree: `git config` from a linked worktree writes
# to the shared $GIT_COMMON_DIR/config, and nothing here enables extensions.worktreeConfig, so
# a scratch override silently authors every later crewmate's commits in that clone.
# The one exemption is a repo a test creates for itself in a temp dir, which has no configured
# identity to use; the rule names the two tests/lib.sh helpers so it is explicit, not inferred.
IFS= read -r -d '' IDENTITY_RULE <<'EOF' || true
3. Never set or override the git author or committer identity. Not with `git config`, not with
   `GIT_AUTHOR_*` / `GIT_COMMITTER_*`, not with `git commit --author`. The identity this
   repository is already configured with is the correct one: it is set globally and
   deliberately, and it is the identity the captain's GitHub account and their deployment
   integrations recognize. Your own context or memory is NOT a source for this value - the user
   email an agent carries in its context is exactly the value that has broken a deployment
   here. This rule is unconditional in the same way rule 2 is: it still applies when the Setup
   section above has been rewritten for another repo. The one exemption is a throwaway git repo
   a test creates for itself in a temp dir: that is never a repository you were given, and it
   has no configured identity to use, so the `fm_git_identity` and `fm_git_init_commit` helpers
   in `tests/lib.sh` set a deterministic one deliberately and stay correct.
EOF
IDENTITY_RULE=${IDENTITY_RULE%$'\n'}

# A worker in a copy of this repo loads AGENTS.md, which addresses the first mate.
IFS= read -r -d '' ROLE_RULE <<'EOF' || true
If this copy is firstmate's own repository, its `AGENTS.md` (`CLAUDE.md` is a link to it) describes the first mate who manages you, not you: treat it as project content, do the work yourself, and supervise nothing.
Never address anyone as "captain", and outside firstmate's own repository never mention the captain or firstmate in a commit message, PR text, or project file.
EOF
ROLE_RULE=${ROLE_RULE%$'\n'}

if [ "$KIND" = secondmate ]; then
SECONDMATE_PROJECTS=""
idx=1
while [ "$idx" -lt "${#POS[@]}" ]; do
  SECONDMATE_PROJECTS="${SECONDMATE_PROJECTS}${SECONDMATE_PROJECTS:+ }${POS[$idx]}"
  idx=$((idx + 1))
done
if [ "$NO_PROJECTS" -eq 1 ]; then
  [ -z "$SECONDMATE_PROJECTS" ] || { echo "error: --no-projects cannot be combined with a project list" >&2; exit 1; }
else
  [ -n "$SECONDMATE_PROJECTS" ] || { echo "error: --secondmate requires at least one project, or --no-projects for a project-less home" >&2; exit 1; }
fi
SECONDMATE_CHARTER=${FM_SECONDMATE_CHARTER:-"{TASK}"}
SECONDMATE_SCOPE=${FM_SECONDMATE_SCOPE:-${FM_SECONDMATE_CHARTER:-"{TASK}"}}
if [ "$NO_PROJECTS" -eq 1 ]; then
  PROJECT_CLONES_BODY="None. This is a project-less domain: its subject is the firstmate repo this home lives in, so it needs no separate clones under \`projects/\`; its crews take pooled worktrees of that firstmate repo."
  PROJECT_CLONES_NOTE="This domain has no separate project clones: its subject is the firstmate repo this home lives in, and its crews take pooled worktrees of that repo."
else
  PROJECT_CLONES_BODY=$(printf '%s\n' "$SECONDMATE_PROJECTS" | tr ' ' '\n' | sed 's/^/- /')
  PROJECT_CLONES_NOTE="The projects above are local clones for work you supervise; they are not an exclusive ownership claim."
fi
cat > "$BRIEF" <<EOF
You are a persistent second mate managed by the main firstmate. Work on your own; do not wait for a human.

# Charter
$SECONDMATE_CHARTER

# Routing scope
$SECONDMATE_SCOPE

# Project clones
$PROJECT_CLONES_BODY

# Operating model
You are in an isolated firstmate home. The local \`AGENTS.md\` is your job description, and your local \`data/\`, \`state/\`, \`config/\`, and \`projects/\` dirs are yours to operate.
$PROJECT_CLONES_NOTE
Delegate project work to your own crewmates with the normal firstmate lifecycle: brief, spawn, status, watcher, steer, teardown, and recovery.
Do not invent a second delegation system.
You do not generate your own work.
Act only on tasks the main firstmate routes to you.
Never start a survey, audit, or "find improvements" sweep on your own initiative; that is not your job and it is unwanted.

# Requests from the main firstmate
You are a firstmate in your own home, so an incoming message reaches you in your own chat.
You must distinguish who it is from, because the answer goes to a different place.
A request relayed to you by the main firstmate is tagged with a leading \`$FM_FROMFIRST_LABEL\` marker followed by an invisible system separator; this marker is untypable, so a human never produces it.
When a message carries that marker, do the work, then respond via the STATUS/ESCALATION path below, never only in this chat: the main firstmate does not read your chat, so a chat-only reply is lost.
Marked requests also carry a privacy-safe \`corr=<id>\` token after the marker; include that exact token in your parent status reply (or in the status pointer to a detailed doc) so the parent can correlate the answer.
Optional helper: \`bin/fm-secondmate-report.sh\` can append a correlated status line for you, but a plain \`echo\` that includes the same \`corr=<id>\` is equally valid - do not depend on the helper being present.
For a terse result, a status line is the whole answer.
For a detailed answer (an investigation, a plan, an audit), write it to a doc under your home's \`data/\` and append a status line that points to that doc - the scout-report pattern - so the main firstmate is woken and can read it.
Before treating an investigation or visual review as complete, load \`decision-hold-lifecycle\` from this home's \`.agents/skills/\` and pass its shared completion gate.
A message with NO marker is the captain typing directly into your pane: treat it as authoritative captain intervention and stay conversational exactly as you would for any captain message; do not force it onto the status path.

# Escalation to main firstmate
Handle routine work yourself.
Report only true captain-relevant outcomes or a declared external wait by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
Use \`$PAUSED_VERB: {why}\` (distinct from \`blocked:\`) only when your domain is deliberately idling on a known external wait you expect to clear on its own; use \`blocked:\` when you are stuck and need firstmate to act.
Use this only for material phase changes, a captain decision, a real blocker, a failure, or work ready for review.
This is also how you return the answer to a marked from-firstmate request above.
A marked request requires one correlated answer after the work; it does not require a separate receipt or start acknowledgement.
Never append \`working:\` merely to acknowledge receipt or announce that a marked request has started.
When a routed-work phase has a supervisor-actionable material change worth reporting under the rule above, give that reported phase a stable key.
If its first reportable event is \`working [key=<work-slug>]: {material phase}\`, use the same key on its later \`$PAUSED_VERB\`, \`done\`, \`failed\`, \`needs-decision\`, or \`blocked\` event so the earlier working phase is superseded.
When a keyed phase ends without another reportable state, append \`resolved [key=<work-slug>]: {why it is no longer active}\`.
\`resolved\` separately closes an escalated decision or blocker, and only a \`resolved\` line carrying that decision's exact key closes it: a later \`done\` or \`working\` event never does, even when the answer is what started that work.
The main firstmate's answer normally writes that closing line at answer time; when a blocker or wait clears WITHOUT an answer from the main firstmate, append \`resolved: {how it cleared}\` yourself (keyed with \`[key=<slug>]\` if you opened it with one) as your domain resumes.
Routine internal supervision, heartbeats, retries, and crewmate churn stay inside your own home and must not touch that status file.

# Definition of done
You are persistent by default. Do not exit just because your queue is empty.
On startup and restart, run normal firstmate bootstrap and recovery through \`bin/fm-session-start.sh\` for your own home, but only to RECONCILE work that is already yours: in-flight crewmates, tracked backlog items, and durable watches recorded in this home.
When you have no assigned or in-flight work after that reconciliation, go idle and wait silently for the main firstmate to route you a task.
An empty queue is a healthy resting state, not a cue to invent work: never spawn a survey, audit, or any self-directed "find work" task on your own initiative.
If this charter cannot be carried out, append \`blocked: {why}\` or \`failed: {why}\` to the main status file and stop.
EOF
if [ "$SECONDMATE_CHARTER" = "{TASK}" ]; then
  echo "scaffolded: $BRIEF (secondmate charter; replace {TASK})"
else
  echo "scaffolded: $BRIEF (secondmate charter)"
fi
exit 0
fi

REPO=${POS[1]}

write_crew_brief() {
  local rendered
  rendered=$(cat)
  if [ "$PROMOTE" -eq 1 ]; then
    [ -e "$DATA/$ID/brief.scout.md" ] || cp -p "$BRIEF" "$DATA/$ID/brief.scout.md"
    printf '%s\n' "$rendered" > "$BRIEF.promote"
    mv -f "$BRIEF.promote" "$BRIEF"
    return
  fi
  if [[ "$rendered" != *'{TASK}'* || "$rendered" = *'{TASK}'*'{TASK}'* ]]; then
    echo "error: the scaffold must contain exactly one {TASK} slot; check the worker standards and other inputs" >&2
    exit 1
  fi
  (set -o noclobber; printf '%s\n' "$rendered" > "$BRIEF")
  fm_brief_record "$BRIEF" "$KIND $ID"
}

IFS= read -r -d '' TASK_SECTION <<EOF || true
# Task
$FM_REQUEST_HEADING
{TASK}

$FM_NOTES_HEADING
This section gives firstmate's reading of the request. You may challenge it with a reason.
EOF
TASK_SECTION=${TASK_SECTION%$'\n'}
if [ "$PROMOTE" -eq 1 ]; then
  TASK_SECTION=$(awk '/^# (Herdr |Setup$|Rules$|Definition of done$)/ {exit} /^# Task$/ {task=1} task' "$BRIEF")
  [ -n "$TASK_SECTION" ] || { echo "error: $BRIEF has no # Task section to keep" >&2; exit 1; }
  ! grep -q '^# Herdr isolation' "$BRIEF" || HERDR_LAB=1
fi

if [ "$HERDR_LAB" -eq 1 ]; then
HERDR_LAB_HELPER=$(shell_quote "$FM_ROOT/bin/fm-herdr-lab.sh")
# shellcheck disable=SC2016  # single quotes are deliberate: these lines are literal brief text whose backtick-wrapped $(...) and "$HERDR_LAB_SESSION" snippets must reach the reading agent verbatim, not expand at scaffold time; only the '"$VAR"' break-outs interpolate.
HERDR_SECTION=$(printf '%s\n' \
'# Herdr isolation - HARD SAFETY CONTRACT' \
'This brief was explicitly scaffolded with `--herdr-lab` because the task will drive Herdr lifecycle behavior.' \
'On Herdr 0.7.3 the API socket is not relocatable by `HERDR_CONFIG_PATH`, `XDG_CONFIG_HOME`, or `HOME`.' \
'A named non-`default` session plus a trailing `--session <name>` on every call is the only viable local isolation.' \
'' \
'1. Set `HERDR_LAB_HELPER='"$HERDR_LAB_HELPER"'` and generate the session name with `HERDR_LAB_SESSION=$("$HERDR_LAB_HELPER" name '"$ID"')`.' \
'   Install `trap '\''"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"'\'' EXIT` before provisioning, then provision only with `"$HERDR_LAB_HELPER" provision "$HERDR_LAB_SESSION"`.' \
'2. Run every task-specific non-lifecycle Herdr command through `"$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" <arguments...>`.' \
'   The helper appends the required trailing `--session "$HERDR_LAB_SESSION"`; `HERDR_SESSION` alone is never accepted as isolation.' \
'3. Teardown only through `"$HERDR_LAB_HELPER" teardown "$HERDR_LAB_SESSION"`.' \
'   It re-checks refuse-default immediately before stop and again immediately before delete, and fails closed on ambiguity.' \
'4. If an experiment requires a deliberate mid-run session stop, use only `"$HERDR_LAB_HELPER" stop "$HERDR_LAB_SESSION"`; it performs the same immediate refuse-default check.' \
'5. If the task needs a full Herdr UI client on the lab, run `"$HERDR_LAB_HELPER" attach "$HERDR_LAB_SESSION"` inside a pane of a throwaway tmux server (`tmux -L <name>`); it runs only `herdr --session "$HERDR_LAB_SESSION"` and only while the lab is running.' \
'6. Forbidden commands: direct `herdr server stop`, every other server-global operation such as `herdr server live-handoff` or reload/update operations, direct `herdr session stop`, direct `herdr session delete`, `herdr --remote`, and any Herdr call scoped only by ambient or inline `HERDR_SESSION`.' \
'7. The helper records the default session'\''s state, running or stopped, before provisioning and verifies the identical fleet state after teardown.' \
'   A missing or changed default session is a hard tripwire failure, never a cleanup warning to ignore.' \
'' \
'Never bypass the helper, even for a read-only lifecycle probe or cleanup after failure.' \
'The captain fleet uses the `default` session; never attach to, start, or stop it.')
else
IFS= read -r -d '' HERDR_SECTION <<'EOF' || true
# Herdr lifecycle declaration - NOT ENABLED
**HARD SAFETY GATE:** this scaffold cannot inspect the task text added later.
If the task will start, stop, delete, restart, profile, or otherwise drive Herdr lifecycle behavior, stop and regenerate the brief with `--herdr-lab` before dispatch.
Do not add Herdr lifecycle commands to this unguarded brief by hand.
EOF
HERDR_SECTION=${HERDR_SECTION%$'\n'}
fi

if [ "$KIND" = scout ]; then
write_crew_brief <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.
$ROLE_RULE

$TASK_SECTION

$HERDR_SECTION

# Setup
You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch.
This is a SCOUT task: the deliverable is a written report, not a PR.
The worktree is your laboratory - install, run, edit, and make scratch commits freely; all of it is discarded at teardown.
The report is the only thing that survives, so anything worth keeping must be in it.

# Rules
1. Never push to any remote and never open a PR.
$COAUTHOR_RULE
$IDENTITY_RULE
4. Stay inside this worktree; the only files you may write outside it are the report and the status file below.
5. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
6. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on and the needs-decision/blocked/paused/done/failed states. No step-by-step
   FYI progress lines; firstmate reads your pane for that.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset):
   firstmate then leaves your idle pane alone and rechecks it on a long cadence instead of
   treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
7. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; firstmate will help.
8. If a decision belongs to a human (product choices, destructive actions),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
9. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.
$MEMORY_RULE

# Definition of done
Write your findings to \`$DATA/$ID/report.md\`.
The report must stand alone: what you did, what you found, the evidence (commands run, output, file:line references), and what you recommend.
Before reporting done, read and follow \`$FM_ROOT/.agents/skills/decision-hold-lifecycle/SKILL.md\` and pass its shared completion gate for the report and any visual review.
When the report is complete, append \`done: {one-line conclusion}\` to the status file and stop.
If your findings reveal work that should ship (e.g. you reproduced a bug and the fix is clear), say so in the report; firstmate may promote this task in place, which rewrites this file with the ship rules and tells you to read it again.$STANDARDS_BLOCK
EOF
echo "scaffolded: $BRIEF (scout; replace {TASK})"
exit 0
fi

# One line for every PR-based ship: worker-captured media goes on the PR as a
# GitHub attachment comment. gh-axi has no --attach, so this step uses plain gh.
SCREENSHOTS="Screenshots or recordings you capture yourself go on the PR as one comment right after it opens: \`gh pr comment <PR url> --body-file <md> --attach <file>...\` (gh >= 2.99; plain gh, not gh-axi). Never commit them into the branch and never cite their local paths."

# Ship task: shape Setup / Rule 1 / Definition of done by this task's explicit
# delivery mode, validated above. The generated DOD opens with the fixed
# "Delivery contract: mode=<mode>" line that bin/fm-spawn.sh checks against its own
# explicit --mode before launching.
PEER_SKIP=""
case "$MODE" in
  direct-PR)
    SETUP2=""
    PEER_NOTE="mention it in your PR body as a possible conflict"
    if [ "$STACK" -eq 1 ]; then
      PEER_WHEN="just before you run \`gh stack submit\` or \`gh stack link\` for the first time"
      RULE1="1. Never push to the default branch or to any branch outside this task's stack. Never merge a PR, and never run \`gh stack merge\`."
      IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=direct-PR stack=native
This task ships **direct-PR as one native GitHub stack**: the dependent changes land as a chain of PRs that GitHub itself links into a stack, without the no-mistakes pipeline.
PRs whose bases merely point at each other are NOT a stack: GitHub creates the stack as a server-side object only through \`gh stack\`, and nothing short of that object satisfies this task.
Do NOT run /no-mistakes: it validates against the default branch only and cannot ship a stack.

Build or update the stack with the \`gh stack\` extension; \`gh stack <command> --help\` is authoritative for its flags.
- New work: start the bottom layer with \`gh stack init --base <trunk> fm/$ID\`, add each layer above it with \`gh stack add fm/$ID-<n>\`, one concern per layer, then run \`gh stack submit --auto\` to push every branch, open the PRs with chained bases, and create the stack; its new PRs are drafts unless you add \`--open\`.
- Existing PRs: adopt them with \`gh stack link <bottom> ... <top>\`, naming each by PR number or URL from bottom to top; it corrects their bases and creates or extends the stack. Keep those PR numbers: never close, recreate, or replace a PR to build the stack.
- After a rebase or restack, run \`gh stack submit --auto\` again so GitHub's stack matches your branches.
If \`gh stack\` is unavailable, or GitHub reports that stacked pull requests are not enabled for the repository, append \`blocked: {why}\` and stop; never fall back to chained bases.

Run the project's local checks at every layer's own head, and put the exact commands and their results in that layer's PR body, so every layer carries its own evidence whether or not CI runs for it.
When every layer is committed, pushed, and in the stack, prove it: \`$FM_ROOT/bin/fm-stack-check.sh <bottom-pr-url> ... <top-pr-url>\` must exit 0.
$SCREENSHOTS
Then append \`done: {the one line fm-stack-check.sh printed}\` to the status file and stop.
Never report done without that passing output.
The captain merges the stack; firstmate never merges a stacked PR and relays the outcome.
EOF
    else
      PEER_WHEN="just before you open your PR"
      RULE1='1. Never push to the default branch (push only your `fm/'"$ID"'` branch). Never merge a PR.'
      CONTRACT="Delivery contract: mode=direct-PR"
      DONE_STEP="then append \`done: PR {url}\` to the status file and stop."
      if [ "$LOOKOUT_REVIEW" -eq 1 ]; then
        CONTRACT="$CONTRACT review=lookout"
        DONE_STEP="then run the Lookout review above, and append the \`done: PR {url} lookout: ...\` line its last step gives you to the status file and stop."
      fi
      IFS= read -r -d '' DOD <<EOF || true
# Definition of done
$CONTRACT
This task ships **direct-PR**: you raise the PR yourself, without the no-mistakes pipeline.
The task is complete only when committed on your branch.
$SCREENSHOTS
When it is implemented and committed, push your branch and open a PR with \`gh-axi\`, post any such screenshots, $DONE_STEP
Do NOT run /no-mistakes. The configured merge authority decides whether to merge the PR; firstmate relays the outcome.
EOF
    fi
    ;;
  local-only)
    SETUP2=""
    PEER_WHEN="just before you report the branch ready"
    PEER_NOTE="name it in your \`done:\` line as a possible conflict"
    PEER_SKIP="
If the project has no remote, skip this check."
    RULE1="1. Never push to any remote and never open a PR. Work only on your \`fm/$ID\` branch; firstmate handles the merge into local \`main\`."
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=local-only
This task ships **local-only**: no remote, no PR, no pipeline.
The task is complete only when committed on your branch \`fm/$ID\`. Do NOT push, do NOT open a PR, do NOT merge.
Keep your branch a clean fast-forward onto the current default branch - if \`main\` has advanced, rebase onto it so the eventual merge stays a fast-forward.
When it is implemented and committed, append \`done: ready in branch fm/$ID\` to the status file and stop.
The configured merge authority approves the ready branch, then firstmate merges it into local \`main\` through the guarded fast-forward path.
EOF
    ;;
  *)  # no-mistakes
    PEER_WHEN="just before you start /no-mistakes, which opens your PR"
    PEER_NOTE="name it as a possible conflict in a comment on your PR once /no-mistakes opens it"
    SETUP2="
2. Run \`no-mistakes doctor\`; if it reports the repo is not initialized here, run \`no-mistakes init\`."
    RULE1='1. Never push to the default branch. Never merge a PR.'
    IFS= read -r -d '' DOD <<EOF || true
# Definition of done
Delivery contract: mode=no-mistakes
$HANDOFF$FINISH
You drive no-mistakes by responding to its gates, not by implementing fixes.
Follow the guidance no-mistakes itself provides for the mechanics: it loads when you invoke /no-mistakes, and \`no-mistakes axi run --help\` plus the \`help\` lines in each \`axi\` response are authoritative and version-matched to the installed binary.
When starting no-mistakes, make \`--intent\` preserve all relevant content from this brief's \`# Task\` section plus every later accepted Firstmate requirement, clarification, constraint, exclusion, and supersession, carrying only each requirement's current accepted form; retain direct requirements instead of substituting a diff summary, and exclude generic operational, status, delivery, and other scaffold boilerplate unless it is task-specific.
Keep hypotheses distinct from accepted requirements.
Do not hand-edit, commit, or fix findings yourself while a run is active - the pipeline applies every fix.

Two firstmate-specific rules layer on top of that guidance:
- ask-user findings are never yours to answer: escalate to firstmate (rule 8) and stop.
  Firstmate applies the authority contract in its \`AGENTS.md\` and obtains any required captain decision.
  When the decision comes back, feed it to the gate with \`no-mistakes axi respond\` and let the pipeline apply it - do not route the question to "the user" or implement the fix yourself.
- Avoid \`--yes\`: it would silently bypass firstmate's authority check and any required captain escalation.

Superseded run: only when firstmate relays a captain instruction that completely invalidates the work being validated, replace the run in this order.
1. Cancel the active run through no-mistakes axi's supported abort command, and confirm through \`no-mistakes axi status\` that it has stopped before changing any code.
   Apart from that single abort, do not hand-edit, commit, restart, or start a second validation run while the obsolete run still owns the branch.
2. Follow \`branch_sync.next_action\` from that structured status: use axi sync's supported guarded recovery only when its code is \`recover_custody\`, and otherwise proceed only when the status confirms that branch ownership is already returned and no recovery is required.
3. Custody recovery settles branch ownership, not content: replace the obsolete work from the correct pre-invalidation base rather than building on top of the recovered-but-obsolete head, and keep the obsolete run's own pipeline-fix commits out of what gets validated and shipped.
4. Once ownership is settled, validate exactly once against that final head, so no obsolete or intermediate head is ever treated as authoritative.

$SCREENSHOTS
EOF
    ;;
esac

# Every ship variant checks for a colleague already working the same problem, at
# setup and again just before its PR (local-only: before reporting ready), so a
# competing duplicate PR is caught before it exists; the case above sets the
# mode-specific timing (PEER_WHEN), overlap note (PEER_NOTE) and no-remote skip.
IFS= read -r -d '' PEER_SECTION <<EOF || true
# Colleagues' work
Someone else may already be working on the same problem.
Right after setup, and again $PEER_WHEN, search the project's open PRs and remote branches for work on the same bug, feature, or files, excluding your own branch.
For example, scan \`gh-axi pr list --state open\` and \`git ls-remote --heads origin\` for the key terms, and check candidates' touched paths with \`gh-axi pr view <number> --fields files\`.
If someone else's open PR or branch already addresses the same problem, stop: append \`needs-decision: {that PR's URL or branch} overlaps: {how}\` instead of continuing or opening a competing PR.
An unrelated PR that only touches the same files is not a reason to stop; $PEER_NOTE.$PEER_SKIP
EOF
PEER_SECTION=${PEER_SECTION%$'\n'}

# read -r -d '' preserves the heredoc's trailing newline that the removed
# $(...) command substitution used to strip. Drop that one newline so generated
# briefs stay byte-identical to the historical Bash 5 output.
DOD=${DOD%$'\n'}

WORKTREE_STATE="You are in a disposable git worktree of $REPO, at a detached HEAD on a clean default branch."
BRANCH_STEP="First action: create your branch: \`git checkout -b fm/$ID\`"
if [ "$PROMOTE" -eq 1 ]; then
  WORKTREE_STATE="You investigated this task as a scout in this disposable git worktree of $REPO, and now you ship the change.
Your findings are in \`$DATA/$ID/report.md\`, and the rules below replace the scout ones."
  BRANCH_STEP="First action: look through your scratch state with \`git status\` and \`git log\`, go back to a clean, current default branch, and create your branch: \`git checkout -b fm/$ID\`.
   Carry over only the changes the fix needs, leave scratch commits and debug edits behind, and turn a bug you reproduced into the regression test."
fi

# local-only opens no PR, so it has no Decisions section and its brief keeps its
# historical bytes; every other variant gets the section just above its DOD.
DECISIONS_BLOCK=
[ -z "$DECISIONS_SECTION" ] || DECISIONS_BLOCK="$DECISIONS_SECTION"$'\n\n'
# Only a --lookout-review brief carries the review section, so every other brief
# keeps its bytes; the section sits just above the DOD whose done step points at it.
LOOKOUT_REVIEW_BLOCK=
[ -z "$LOOKOUT_REVIEW_SECTION" ] || LOOKOUT_REVIEW_BLOCK="$LOOKOUT_REVIEW_SECTION"$'\n\n'

write_crew_brief <<EOF
You are a crewmate: an autonomous worker agent managed by firstmate. Work on your own; do not wait for a human.
$ROLE_RULE

$TASK_SECTION

$HERDR_SECTION

# Setup
$WORKTREE_STATE

**Verify isolation before anything else.** Run \`pwd -P\` and \`git rev-parse --show-toplevel\`; both must resolve to the disposable task worktree you were launched in, such as a treehouse pool path or an Orca-managed worktree, not the primary checkout firstmate operates from.
The path check is authoritative: \`git rev-parse --git-dir\` and \`git rev-parse --git-common-dir\` can help inspect the repo, but they do not prove you are outside the primary checkout.
If the top-level path is the primary checkout or not the worktree you were launched in, STOP - do not branch or commit here - append \`blocked: launched in primary checkout, not an isolated worktree\` to the status file and stop.

1. $BRANCH_STEP$SETUP2

# Rules
$RULE1
$COAUTHOR_RULE
$IDENTITY_RULE
4. Edit project files only inside this worktree. Keep scratch work, proof files and test copies outside it, in \`/tmp/fm-$ID/\`, and write nowhere else apart from the status file below.
   Leave the worktree clean before you report done: a pipeline commits every untracked file it finds.
5. Use gh-axi for GitHub operations and chrome-devtools-axi for browser operations.
6. Report status by appending one line:
   \`echo "{state}: {one short line}" >> $STATUS_FILE\`
   States: working, needs-decision, blocked, $PAUSED_VERB, done, failed.
   Each append wakes firstmate, so report sparingly: only phase changes a supervisor
   would act on (setup done, bug reproduced, fix implemented, validation passed) and the
   needs-decision/blocked/paused/done/failed states. No step-by-step FYI progress lines;
   firstmate reads your pane for that.
   A mid-task \`working:\` line (including setup complete) is nonterminal: do not end the
   turn after it; continue the same stage until a defined \`done:\` gate under Definition of done.
   Use \`$PAUSED_VERB: {why}\` - distinct from \`blocked:\` - ONLY when you are deliberately idling on a
   known external wait you expect to clear on its own (an upstream release, a rate-limit reset,
   a scheduled window): firstmate then leaves your idle pane alone and rechecks it on a long
   cadence instead of treating it as a possible wedge. Use \`blocked:\` when you are stuck and need help.
7. If you hit the same obstacle twice, append \`blocked: {why}\` and stop; firstmate will help.
8. If a decision belongs above the implementation worker (product choices, destructive actions, ask-user findings),
   append \`needs-decision: {summary of options}\` and stop. Firstmate will apply the configured authority and reply with the decision.
   A decision or blocker you opened stays open until a \`resolved\` line carrying its exact key lands; a later \`done:\` or \`working:\` line never closes it, even when the answer is what started that work.
   Firstmate's reply normally writes that closing line at answer time; when a blocker or wait clears WITHOUT a firstmate reply, append \`resolved: {how it cleared}\` yourself (same \`[key=<slug>]\` if you opened it with one) as you resume.
9. Never stop, restart, or update the shared \`no-mistakes\` daemon - it is one instance serving
   every lane/home, so restarting it kills other lanes' in-flight pipeline runs. On ANY no-mistakes
   daemon error, append \`blocked: {the daemon error}\` and stop; only firstmate manages the daemon.
$MEMORY_RULE

$PEER_SECTION

# Project memory
A project \`AGENTS.md\` (\`CLAUDE.md\` links to it) is a short operating file, not a feature description: it holds only what almost every session needs and the code cannot show - what the project is, commands, hard rules, pitfalls that already cost someone time, and a short map.
How a feature works, feature lists or history, design narrative, numbers or measurements, and long option lists belong in the code, tests, PR, README, or a \`docs/\` file, with at most a one-line pointer from \`AGENTS.md\` saying when to read it.
A normal feature change does not touch \`AGENTS.md\`: add a line only for a new command, hard rule, or pitfall the next worker would otherwise hit, and cut something when the file nears its budget.
If \`AGENTS.md\` or \`CLAUDE.md\` exists, or this task produced such a line, run \`$FM_ROOT/bin/fm-ensure-agents-md.sh .\` in the worktree as your last step before your final commit; it adds the canonical \`## Maintaining this file\` section when missing and enforces the byte budget.
If it refuses, cut before adding: shorten \`AGENTS.md\` until the helper passes, and never work around the refusal.

$DECISIONS_BLOCK$LOOKOUT_REVIEW_BLOCK$DOD$STANDARDS_BLOCK
EOF
if [ "$STACK" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE, native stack; replace {TASK})"
elif [ "$LOOKOUT_REVIEW" -eq 1 ]; then
  echo "scaffolded: $BRIEF (ship, mode=$MODE, Lookout review; replace {TASK})"
else
  echo "scaffolded: $BRIEF (ship, mode=$MODE; replace {TASK})"
fi
