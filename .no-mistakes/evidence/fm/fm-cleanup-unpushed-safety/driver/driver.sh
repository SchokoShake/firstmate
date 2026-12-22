#!/usr/bin/env bash
# Drives the real bin/fm-teardown.sh (change and base) against disposable fixtures.
# Usage: driver.sh <head-root> <base-root> <evidence-dir>
set -u
HEAD_ROOT=$1 BASE_ROOT=$2 EVID=$3
unset FM_HOME
# shellcheck disable=SC1091
. "$(dirname "$0")/harness.sh"
mkdir -p "$EVID"
REPORT="$EVID/teardown-scenarios.txt"
: > "$REPORT"

say() { printf '%s\n' "$*" | tee -a "$REPORT"; }

# GitHub stand-in: answers `gh pr view <target> --json <f> -q <expr>` by evaluating the
# real jq expression over a GitHub-shaped PR JSON document ($case/pr.json).
add_faithful_gh() {
  local case_dir=$1
  cat > "$case_dir/fakebin/gh" <<SH
#!/usr/bin/env bash
printf 'gh %s\n' "\$*" >> "$case_dir/gh.log"
if [ -e "$case_dir/gh-offline" ]; then echo "error: offline" >&2; exit 1; fi
[ "\${1:-} \${2:-}" = "pr view" ] || { echo "error: unsupported" >&2; exit 1; }
[ -f "$case_dir/pr.json" ] || { echo "GraphQL: Could not resolve to a PullRequest" >&2; exit 1; }
q=''
while [ \$# -gt 0 ]; do
  case "\$1" in -q|--jq) q=\$2; shift ;; esac
  shift
done
if [ -n "\$q" ]; then jq -r "\$q" < "$case_dir/pr.json"; else cat "$case_dir/pr.json"; fi
SH
  chmod +x "$case_dir/fakebin/gh"
}

write_pr_json() {  # case base merge_commit head
  jq -n --arg b "$2" --arg m "$3" --arg h "$4" \
    '{number:7,state:"MERGED",baseRefName:$b,mergeCommit:{oid:$m},headRefOid:$h,url:"https://github.com/example/repo/pull/7"}' \
    > "$1/pr.json"
}

# treehouse stand-in: records that the destructive return step was reached and
# performs the hard reset + clean that a real return does to the worktree.
add_recording_treehouse() {
  local case_dir=$1
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = return ]; then
  echo "returned \$*" >> "$case_dir/returned"
  for a in "\$@"; do d=\$a; done
  git -C "\$d" reset -q --hard refs/remotes/origin/main 2>/dev/null || true
  git -C "\$d" clean -qfdx 2>/dev/null || true
fi
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
}

# Never let a tmux-backend case reach the real herdr binary on this machine.
add_herdr_guard() {
  local case_dir=$1
  printf '#!/usr/bin/env bash\necho "herdr $*" >> "%s/herdr-guard.log"\nexit 1\n' "$case_dir" > "$case_dir/fakebin/herdr"
  chmod +x "$case_dir/fakebin/herdr"
}

prep() {  # name -> case dir with recording fakes
  local c
  c=$(make_case "$1")
  add_faithful_gh "$c"
  add_recording_treehouse "$c"
  add_herdr_guard "$c"
  printf '%s\n' "$c"
}

run_td() {  # root case_dir [args]
  local root=$1 case_dir=$2; shift 2
  FM_ROOT_OVERRIDE="$root" \
  FM_STATE_OVERRIDE="$case_dir/state" \
  FM_CONFIG_OVERRIDE="$case_dir/config" \
  PATH="$case_dir/fakebin:$PATH" \
    "$root/bin/fm-teardown.sh" task-x1 "$@"
}

state_of() {  # case_dir
  local c=$1 ret meta br
  [ -e "$c/returned" ] && ret="worktree RETURNED (hard-reset)" || ret="worktree kept"
  [ -e "$c/state/task-x1.meta" ] && meta="task record kept" || meta="task record removed"
  git -C "$c/project" rev-parse -q --verify refs/heads/fm/task-x1 >/dev/null && br="branch kept" || br="branch deleted"
  printf '%s; %s; %s' "$ret" "$meta" "$br"
}

record() {  # label which case_dir rc
  local label=$1 which=$2 c=$3 rc=$4
  say "  [$which] exit=$rc; $(state_of "$c")"
  grep -E 'REFUSED|merged into|not on any remote|uncommitted|gained commits|Push them' "$c/stderr" | sed 's/^/      stderr: /' | tee -a "$REPORT" >/dev/null
  { echo "=== $label [$which] exit=$rc"; cat "$c/stderr"; echo; } >> "$EVID/stderr-transcripts.txt"
  [ ! -s "$c/herdr-guard.log" ] || say "      NOTE: herdr guard was called: $(cat "$c/herdr-guard.log")"
}

drive() {  # label setup_fn [teardown args...]; runs on change and base
  local label=$1 setup=$2 which root c rc; shift 2
  say "--- $label"
  for which in change base; do
    [ "$which" = change ] && root=$HEAD_ROOT || root=$BASE_ROOT
    c=$($setup "$label-$which")
    rc=0
    run_td "$root" "$c" "$@" > "$c/stdout" 2> "$c/stderr" || rc=$?
    record "$label" "$which" "$c" "$rc"
    eval "RC_${which}=$rc; CASE_${which}=\$c"
  done
}

# ---- fixtures ---------------------------------------------------------------

setup_mirror_only() {
  local c; c=$(prep "$1")
  write_meta "$c" no-mistakes ship
  wt_commit_file "$c" feature.txt hello "mirror-only work"
  git init -q --bare "$c/mirror.git"
  git -C "$c/project" remote add no-mistakes "$c/mirror.git"
  git -C "$c/wt" push -q no-mistakes fm/task-x1 2>/dev/null
  printf '%s\n' "$c"
}

setup_fork_remote() {
  local c; c=$(prep "$1")
  write_meta "$c" no-mistakes ship
  wt_commit_file "$c" feature.txt hello "fork work"
  git init -q --bare "$c/fork.git"
  git -C "$c/project" remote add fork "$c/fork.git"
  git -C "$c/wt" push -q fork fm/task-x1 2>/dev/null
  printf '%s\n' "$c"
}

# Worker pushes C and opens a PR, then amends C locally to an indentation-only variant
# C' and never pushes it; the PR (head C) is squash-merged into main and its branch
# deleted. GitHub reports MERGED, base main, merge commit on origin/main, head C.
setup_indent_amend() {  # name mode
  local c head merge; c=$(prep "$1")
  write_meta "$c" "$2" ship
  wt_commit_file "$c" config.yml $'a:\n  b: 1' "add config"
  git -C "$c/wt" push -q origin fm/task-x1 2>/dev/null
  append_pr_meta_url "$c"
  head=$(git -C "$c/wt" rev-parse HEAD)
  printf '%s\n' 'a:' '    b: 1' > "$c/wt/config.yml"
  git -C "$c/wt" -c user.email=t@t -c user.name=t commit -q --amend -am "add config"
  merge=$(git -C "$c/project" commit-tree "$head^{tree}" -p refs/remotes/origin/main -m "squash merge PR #7")
  git -C "$c/project" push -q origin "$merge:refs/heads/main" :refs/heads/fm/task-x1 2>/dev/null
  git -C "$c/project" fetch -q --prune origin
  write_pr_json "$c" main "$merge" "$head"
  printf '%s\n' "$c"
}
setup_indent_amend_nm() { setup_indent_amend "$1" no-mistakes; }
setup_indent_amend_direct() { setup_indent_amend "$1" direct-PR; }

setup_context_whitespace_rebase() {
  local c facts; c=$(prep "$1")
  write_meta "$c" no-mistakes ship
  land_on_origin_main "$c" notes.txt $'one\ntwo  \nthree\nfour' >/dev/null 2>&1
  git -C "$c/project" fetch -q origin
  git -C "$c/wt" reset -q --hard refs/remotes/origin/main
  wt_commit_file "$c" notes.txt $'one\ntwo  \nthree\ninserted\nfour' "insert a line"
  append_pr_meta_url "$c"
  land_on_origin_main "$c" notes.txt $'one\ntwo\nthree\nfour' >/dev/null 2>&1
  facts=$(simulate_pipeline_rebase_and_merge "$c" notes.txt $'one\ntwo\nthree\ninserted\nfour' \
    main $'one\ntwo\nthree\ninserted, reviewed\nfour')
  write_pr_json "$c" main "${facts#*$'\t'}" "${facts%%$'\t'*}"
  printf '%s\n' "$c"
}

setup_hidden_untracked() {
  local c; c=$(prep "$1")
  write_meta "$c" no-mistakes ship
  git -C "$c/wt" config status.showUntrackedFiles no
  printf '%s\n' "never added" > "$c/wt/new.txt"
  printf '%s\n' "$c"
}

setup_rebased_into() {  # name base-branch-in-origin reported-base
  local c facts; c=$(prep "$1")
  write_meta "$c" no-mistakes ship
  facts=$(seed_pipeline_rebased_task "$c" "$2")
  write_pr_json "$c" "$3" "${facts#*$'\t'}" "${facts%%$'\t'*}"
  printf '%s\n' "$c"
}
setup_into_integration() { setup_rebased_into "$1" integration integration; }
setup_into_main() { setup_rebased_into "$1" main main; }
setup_reported_base_missing() { setup_rebased_into "$1" main integration; }
# origin HAS integration, but the merge commit is only on main.
setup_merge_not_on_reported_base() {
  local c; c=$(setup_rebased_into "$1" main integration)
  git -C "$c/project" push -q origin "$(git -C "$c/project" rev-list --max-parents=0 refs/remotes/origin/main):refs/heads/integration" 2>/dev/null
  printf '%s\n' "$c"
}

# Normal flow, but GitHub goes offline once the process scan (after the first proof)
# starts: the second proof must accept the HEAD the first proof covered without
# asking GitHub again.
setup_gh_offline_after_first_proof() {
  local c; c=$(setup_into_main "$1")
  cat > "$c/fakebin/lsof" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" -d cwd "*) [ -e "$c/gh-offline" ] || { echo '--- process scan: gh goes offline ---' >> "$c/gh.log"; : > "$c/gh-offline"; }; exit 0 ;;
esac
exit 1
SH
  chmod +x "$c/fakebin/lsof"
  printf '%s\n' "$c"
}

# ---- late-write scenarios (process scan or Herdr pane close) -----------------
setup_late() {  # name late-kind
  local c late=$2 writer; c=$(setup_into_main "$1")
  add_lsof_no_holder "$c"
  writer="$c/fakebin/lsof"
  if [ "$late" = edit-at-pane-close ]; then
    configure_flat_herdr_teardown_case "$c"
    writer="$c/fakebin/herdr"
  fi
  mv "$writer" "$writer.real"
  cat > "$writer" <<SH
#!/usr/bin/env bash
case "$late:\$*" in
  edit-at-pane-close:*"pane close"*|edit:*"-d cwd"*|commit:*"-d cwd"*)
    if [ ! -e "$c/wt/late.txt" ]; then
      echo late > "$c/wt/late.txt"
      if [ "$late" = commit ]; then
        git -C "$c/wt" add late.txt
        git -C "$c/wt" -c user.email=t@t -c user.name=t commit -qm late
      fi
    fi ;;
esac
exec "$writer.real" "\$@"
SH
  chmod +x "$writer"
  printf '%s\n' "$c"
}
setup_late_edit() { setup_late "$1" edit; }
setup_late_commit() { setup_late "$1" commit; }
setup_late_pane() { setup_late "$1" edit-at-pane-close; }

export FM_FAKE_HERDR_IDLE_SHELL_PROOF_POLLS=1 FM_BACKEND_HERDR_IDLE_SHELL_PROOF_POLLS=1

drive "S1 commit pushed only to the local no-mistakes mirror" setup_mirror_only
drive "S2 commit pushed to a fork remote (still published)" setup_fork_remote
drive "S3a indentation-only amend of squash-merged PR, no-mistakes mode" setup_indent_amend_nm
drive "S3b indentation-only amend of squash-merged PR, direct-PR mode" setup_indent_amend_direct
drive "S4 pipeline rebase changed only context whitespace, PR merged" setup_context_whitespace_rebase
drive "S5 untracked file hidden by status.showUntrackedFiles=no" setup_hidden_untracked
drive "S6 PR squash-merged into integration branch origin holds" setup_into_integration
drive "S7a PR reported merged into integration, origin has no integration" setup_reported_base_missing
drive "S7b PR reported merged into integration, merge commit not on origin/integration" setup_merge_not_on_reported_base
drive "S8 normal post-merge flow, merged into main, gh offline after first proof" setup_gh_offline_after_first_proof
say "      gh call log (change run):"; sed 's/^/        /' "$CASE_change/gh.log" | tee -a "$REPORT" >/dev/null
drive "S10 mirror-only commit with --force (escape hatch unchanged)" setup_mirror_only --force

for late in edit commit pane; do
  say "--- S9-$late work written while cleanup runs ($late)"
  for which in change base; do
    [ "$which" = change ] && root=$HEAD_ROOT || root=$BASE_ROOT
    c=$(setup_late_$late "S9-$late-$which")
    rc=0
    FM_FAKE_HERDR_LOG="$c/herdr.log" FM_FAKE_HERDR_CLOSED="$c/closed" \
      run_td "$root" "$c" > "$c/stdout" 2> "$c/stderr" || rc=$?
    [ -e "$c/wt/late.txt" ] || [ -e "$c/returned" ] || say "      FIXTURE: late write never ran"
    record "S9-$late" "$which" "$c" "$rc"
    if [ "$which" = base ]; then
      if [ -e "$c/wt/late.txt" ]; then say "      late.txt still on disk"; else say "      late.txt LOST"; fi
    fi
    if [ "$which" = change ] && [ "$rc" -ne 0 ]; then
      say "      late.txt present after refusal: $([ -e "$c/wt/late.txt" ] && echo yes || echo no)"
      # Deal with the work, then rerun.
      if [ "$late" = commit ]; then
        git -C "$c/wt" push -q origin HEAD:refs/heads/keep-late 2>/dev/null
        git -C "$c/project" fetch -q origin
        say "      dealt with: pushed the late commit to origin/keep-late"
      else
        git -C "$c/wt" add late.txt
        git -C "$c/wt" -c user.email=t@t -c user.name=t commit -qm "keep late"
        git -C "$c/wt" push -q origin HEAD:refs/heads/keep-late 2>/dev/null
        git -C "$c/project" fetch -q origin
        say "      dealt with: committed late.txt and pushed it to origin/keep-late"
      fi
      rm -f "$c/fakebin/lsof" "$c/returned"; mv "$c/fakebin/lsof.real" "$c/fakebin/lsof" 2>/dev/null || add_lsof_no_holder "$c"
      [ ! -e "$c/fakebin/herdr.real" ] || mv -f "$c/fakebin/herdr.real" "$c/fakebin/herdr"
      rc=0
      FM_FAKE_HERDR_LOG="$c/herdr.log" FM_FAKE_HERDR_CLOSED="$c/closed" \
        run_td "$root" "$c" > "$c/stdout" 2> "$c/stderr" || rc=$?
      record "S9-$late rerun" "change rerun" "$c" "$rc"
    fi
  done
done
say "done"
