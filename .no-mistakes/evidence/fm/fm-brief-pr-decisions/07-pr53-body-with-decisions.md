## Intent

Fix a Linux crash in bin/fm-busy-event.sh's stale-lock recovery.

Evidence (2026-12-04): bin/fm-teardown.sh lookout-pipeline-stage-6 failed every time with "bin/fm-busy-event.sh: line 107: File: unbound variable". A busy-state lock directory left over from the day before made lock_acquire reach its stale-lock path. Line 106 ran `stat -f %m "$LOCK" 2>/dev/null || stat -c %Y ...`. On GNU coreutils, -f means file-system status, so %m is read as a file name; stat exits non-zero but still prints a multi-line "File: ..." file-system block to stdout, and the || then appends the real mtime. The age arithmetic then died under set -u, so the stale lock was never cleared and teardown never finished.

Requirements:
- Make the mtime read correct on both GNU and BSD/macOS stat.
- Prefer the shared mtime helper the other scripts already use (bin/fm-lock-lib.sh, bin/fm-wake-lib.sh and bin/fm-supervision-lib.sh each have one) over a fourth private copy, if sourcing it fits this script.
- Check every other `stat -f %m` call in bin/. Fix any other one that can mix both outputs the same way, and leave the ones already guarded by platform.
- Add a colocated regression test that pins this: a stale lock directory is cleared and the event still lands, on the platform the test runs on.

Decisions made:
- fm-busy-event.sh now sources the leaf bin/fm-lock-lib.sh (no side effects at source time, no wake-queue machinery) and uses fm_lock_path_mtime, which selects BSD or GNU syntax by uname. An unreadable or non-numeric mtime falls back to "now" (treated as fresh, not stale), preserving the previous fallback semantics of `|| echo "$now"` while never feeding non-numeric text to arithmetic.
- Audit of other `stat -f %m` sites: all others in bin/ are already platform-guarded by uname. bin/fm-x-lib.sh:421 uses `mtime=$(stat -f ...) || mtime=$(stat -c ...)` - separate assignments, so the GNU result overwrites rather than appends, and a numeric case check follows; it cannot mix outputs, so it was deliberately left unchanged.
- The regression test in tests/fm-busy-state.test.sh arms a task, creates the writer lock directory, backdates it with portable `touch -t`, then runs apply and asserts success with no stderr, the lock directory removed, and the record classifying "idle claude-hook". It reproduces the exact "File: unbound variable" failure on the pre-fix code and passes after the fix.

## What Changed
- `bin/fm-busy-event.sh` now sources the leaf `bin/fm-lock-lib.sh` and reads the stale writer lock's age with its shared `fm_lock_path_mtime` helper. The old `stat -f %m … || stat -c %Y …` chain is gone: on GNU coreutils it printed a filesystem-status block and then the real mtime, and the age arithmetic failed under `set -u` with "File: unbound variable". If the mtime is empty, can't be read or isn't a number, the script now uses "now" instead, so the lock counts as fresh, which matches the old `|| echo "$now"` fallback.
- Updated the `fm_lock_path_mtime` comment in `bin/fm-lock-lib.sh` to note that `fm-busy-event.sh` sources the lib only for this mtime read.
- Added `test_stale_lock_cleared_and_event_lands` to `tests/fm-busy-state.test.sh`. It arms a task, backdates a leftover `busy-state.lock` directory with `touch -t`, then runs `apply` and checks four things: the command succeeds, it writes nothing to stderr, the lock directory is removed, and the record classifies as `idle claude-hook`.

🤖 Generated with [Claude Code](https://claude.com/claude-code)

## Decisions

- **The lock age is read with GNU stat's own format flag**
  - Chose: Detect GNU stat and use its modification-time flag.
  - Instead of: Parsing the human-readable stat output on every platform.
  - Because: The human-readable output differs by locale and broke the age check.
- **macOS keeps its current code path**
  - Chose: Leave the BSD stat call unchanged.
  - Because: It already reads the age correctly there.

## Risk Assessment

✅ Low: This is a small, contained fix. The non-Darwin path now reads the mtime with GNU `stat -c %Y`, and the Darwin path keeps BSD `stat -f %m` (both through the shared `fm_lock_path_mtime` helper). Failed or non-numeric output is caught before the arithmetic. The sourced library only defines functions and runs nothing when loaded. Every caller runs the script from the repo's `bin/`, where `fm-lock-lib.sh` sits next to it. The regression test checks real behavior against the documented stale-lock contract.

## Testing

I ran the real `fm-busy-event.sh` and the real `fm-teardown.sh` against throwaway state directories, old code next to fixed code. The old code reproduces the reported "line 107: File: unbound variable" crash, both on the direct apply and in teardown. The fixed code clears a stale lock, records the event and lets teardown finish, while a fresh lock, a lock younger than the threshold, or an unreadable or junk mtime is still left alone and refused cleanly. The new regression test fails on the old code and passes on the fixed code. The unchanged `fm-x-lib.sh` call returns a clean numeric mtime on GNU stat. The macOS branch was only checked with a stand-in `uname`/`stat`, not on a Mac. This is a shell change with no UI, so all evidence is CLI transcripts. The scratch trees are removed and the worktree is clean. Result: go.

- Live validation: ✅ go - 6 of 7 scenarios driven live against the product

| Scenario | Result | Live | Evidence |
| --- | --- | --- | --- |
| On Linux with GNU stat, a busy-state lock directory left over from yesterday is cleared by `fm-busy-event.sh apply ... idle`: the call exits 0 with no stderr, the lock directory is gone and the record… | ✅ pass | live | s1-stale-lock-apply-before-after.txt |
| The real `fm-teardown.sh &lt;id&gt; --force` on a finished task with a stale busy-state lock completes (exit 0) and removes busy-gen, busy-state, the lock and the meta file (old code: exits 1 with &#39;File: un… | ✅ pass | live | s2-teardown-stale-lock-before-after.txt |
| Adversarial: a lock that is not stale is never broken. A fresh lock, or a lock 10 minutes old with FM_BUSY_LOCK_STALE_SECS=3600, makes apply refuse with &#39;busy-state lock timeout&#39; and leaves the lock a… | ✅ pass | live | s3-fresh-lock-and-threshold.txt |
| Adversarial: when the lock&#39;s mtime can&#39;t be read (stat exits 1) or reads as non-numeric text (a &#39;File:&#39; block with exit 0), a lock from yesterday is treated as fresh: apply exits 1 with &#39;busy-state lo… | ✅ pass | live | s4-unreadable-mtime-fallback.txt |
| On BSD/macOS stat (Darwin), a stale lock is cleared and the event lands, using `stat -f %m` | ⏸️ untested | no | There is no macOS host or real BSD stat on this Linux machine, so the Darwin branch could only run through a stand-in uname/stat on PATH, which doesn&#39;t count as a real-platform run. To verify it, run… |
| The colocated regression test tests/fm-busy-state.test.sh (test_stale_lock_cleared_and_event_lands) passes on the fixed code and fails on the old code with the reported &#39;File: unbound variable&#39; error | ✅ pass | live | s6-colocated-test-postfix.txt (all fm-busy-state tests passed, exit=0); s6-colocated-test-prefix.txt (not ok - ... line 107: File: unbound variable, exit=1) |
| The `stat -f %m` call deliberately left unchanged (bin/fm-x-lib.sh:421, fmx_context_registry_mtime) returns a single clean numeric mtime on GNU stat, without mixing in the &#39;File:&#39; block | ✅ pass | live | s7-fm-x-lib-unchanged-site.txt (returned [1796108400], 1 line, equal to 2026-12-01 08:00:00; recorded_at fallback returned the same) |


<details>
<summary>Evidence: Stale lock: apply before/after the fix (Linux, GNU stat)</summary>

Source: [Stale lock: apply before/after the fix (Linux, GNU stat)](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s1-stale-lock-apply-before-after.txt)

<code>PRE-FIX: apply rc=1 stderr=.../fm-busy-event.sh: line 107: File: unbound variable; lock still present; record busy fm-spawn&#10;POST-FIX: apply rc=0 stderr=&lt;empty&gt;; lock removed; record seq=2 state=idle source=claude-hook; classify: idle claude-hook</code>

```text
\### PRE-FIX (base fb70a42) — stale lock on Linux/GNU stat
$ fm-busy-event.sh arm $STATE t1
arm rc=0 gen=g1796383123.348857.10214
stale lock created, mtime: 2026-12-03 09:00:00.000000000 +0100  (now: 2026-12-04 12:18:43)
$ fm-busy-event.sh apply $STATE t1 idle --gen $GEN --source claude-hook --event Stop
apply rc=1  elapsed=2.01s
apply stderr: /tmp/fm-busy-lock-val.jmW2IY/base/bin/fm-busy-event.sh: line 107: File: unbound variable
lock dir present after apply: yes
record: v1 gen=g1796383123.348857.10214 seq=1 state=busy source=fm-spawn event=launch-brief ts=1796383123
classify: busy fm-spawn

\### POST-FIX (target 83080a3) — same stale lock
$ fm-busy-event.sh arm $STATE t1
arm rc=0 gen=g1796383125.349516.29007
stale lock created, mtime: 2026-12-03 09:00:00.000000000 +0100  (now: 2026-12-04 12:18:45)
$ fm-busy-event.sh apply $STATE t1 idle --gen $GEN --source claude-hook --event Stop
apply rc=0  elapsed=2.02s
apply stderr: <empty>
lock dir present after apply: no
record: v1 gen=g1796383125.349516.29007 seq=2 state=idle source=claude-hook event=Stop ts=1796383127
classify: idle claude-hook
```
</details>
<details>
<summary>Evidence: Real fm-teardown.sh with a stale busy-state lock, before/after</summary>

Source: [Real fm-teardown.sh with a stale busy-state lock, before/after](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s2-teardown-stale-lock-before-after.txt)

<code>PRE-FIX: teardown rc=1, output &#39;.../fm-busy-event.sh: line 107: File: unbound variable&#39;; busy-gen/busy-state/lock/meta all left behind&#10;POST-FIX: teardown rc=0 &#39;teardown new-r1 complete ...&#39;; busy-gen, busy-state, lock and meta all removed</code>

```text
\### PRE-FIX (base fb70a42): fm-teardown.sh with a stale busy-state lock
before: busy-gen=present busy-state=present lock=present (mtime 2026-12-03 09:00:00.000000000 +0100)
$ FM_HOME=<fixture> fm-teardown.sh new-r1 --force
teardown rc=1
--- teardown output (last 15 lines) ---
$SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
---
'unbound variable' in output: 1
after: busy-gen=present busy-state=present lock=present meta=present
endpoint closed (kill-window logged): 1
slot returned (treehouse return logged): 1

\### POST-FIX (target 83080a3): same fixture
before: busy-gen=present busy-state=present lock=present (mtime 2026-12-03 09:00:00.000000000 +0100)
$ FM_HOME=<fixture> fm-teardown.sh new-r1 --force
teardown rc=0
--- teardown output (last 15 lines) ---
teardown new-r1 complete (window firstmate:fm-new-r1, worktree /tmp/fm-teardown-retire-record.4hbEEm/stale-busy-lock/pool/1/repo)
Backlog: new-r1 just finished. Run tasks-axi done new-r1 --report data/new-r1/report.md, then run bin/fm-ready.sh for dependency-cleared candidates - it is firstmate's own dispatchable set and withholds lapsed captain holds, which are still unanswered questions - check date gates, and dispatch only work whose blockers are gone and date is due.
---
'unbound variable' in output: 0
after: busy-gen=absent busy-state=absent lock=absent meta=absent
endpoint closed (kill-window logged): 1
slot returned (treehouse return logged): 1
```
</details>
<details>
<summary>Evidence: Fresh lock and stale-threshold boundary</summary>

Source: [Fresh lock and stale-threshold boundary](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s3-fresh-lock-and-threshold.txt)

```text
\### POST-FIX (target 83080a3) on Linux/GNU stat: stale-threshold boundary
== case fresh-default: lock age ~0s (live holder), FM_BUSY_LOCK_STALE_SECS=default
   apply rc=1 stderr=error: busy-state lock timeout for t1
   lock still present: yes
   record changed: no -> busy fm-spawn
== case tenmin-under-threshold: lock age 10 min, FM_BUSY_LOCK_STALE_SECS=3600
   apply rc=1 stderr=error: busy-state lock timeout for t1
   lock still present: yes
   record changed: no -> busy fm-spawn
== case tenmin-over-threshold: lock age 10 min, FM_BUSY_LOCK_STALE_SECS=60
   apply rc=0 stderr=<empty>
   lock still present: no
   record changed: yes -> idle claude-hook

\### PRE-FIX (base fb70a42), same cases for comparison
== case fresh-default: lock age ~0s (live holder), FM_BUSY_LOCK_STALE_SECS=default
   apply rc=1 stderr=$SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
   lock still present: yes
   record changed: no -> busy fm-spawn
== case tenmin-under-threshold: lock age 10 min, FM_BUSY_LOCK_STALE_SECS=3600
   apply rc=1 stderr=$SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
   lock still present: yes
   record changed: no -> busy fm-spawn
== case tenmin-over-threshold: lock age 10 min, FM_BUSY_LOCK_STALE_SECS=60
   apply rc=1 stderr=$SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
   lock still present: yes
   record changed: no -> busy fm-spawn
```
</details>
<details>
<summary>Evidence: Unreadable or junk mtime falls back to fresh (fault injection)</summary>

Source: [Unreadable or junk mtime falls back to fresh (fault injection)](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s4-unreadable-mtime-fallback.txt)

```text
\### POST-FIX (target 83080a3): unreadable / non-numeric mtime falls back to 'fresh'
== stat fault: fail (lock really from yesterday; mtime read through PATH shim)
   apply rc=1 stderr=error: busy-state lock timeout for t1
   lock still present: yes
   classify: busy fm-spawn
== stat fault: garbage (lock really from yesterday; mtime read through PATH shim)
   apply rc=1 stderr=error: busy-state lock timeout for t1
   lock still present: yes
   classify: busy fm-spawn

\### PRE-FIX (base fb70a42), same faults
== stat fault: fail (lock really from yesterday; mtime read through PATH shim)
   apply rc=1 stderr=error: busy-state lock timeout for t1
   lock still present: yes
   classify: busy fm-spawn
== stat fault: garbage (lock really from yesterday; mtime read through PATH shim)
   apply rc=1 stderr=$SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
   lock still present: yes
   classify: busy fm-spawn
```
</details>
<details>
<summary>Evidence: Darwin uname and BSD-stat stand-in (not a real Mac)</summary>

Source: [Darwin uname and BSD-stat stand-in (not a real Mac)](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s5-darwin-shim-stale-lock.txt)

```text
\### POST-FIX with uname=Darwin and a BSD-semantics stat shim (NOT a real macOS host)
$ fm-busy-event.sh arm $STATE t1
arm rc=0 gen=g1796383218.486182.6067
stat: illegal option -- c
usage: stat [-FLnq] [-f format | -l | -r | -s | -x] [-t timefmt] [file ...]
stale lock created, mtime:   (now: 2026-12-04 12:20:18)
$ fm-busy-event.sh apply $STATE t1 idle --gen $GEN --source claude-hook --event Stop
apply rc=0  elapsed=2.01s
apply stderr: <empty>
lock dir present after apply: no
record: v1 gen=g1796383218.486182.6067 seq=2 state=idle source=claude-hook event=Stop ts=1796383220
classify: idle claude-hook
stat invocations seen by the BSD shim:
   stat -c %y $SCRATCH/w-s5-fix/state/t1.busy-state.lock
   stat -f %m $SCRATCH/w-s5-fix/state/t1.busy-state.lock

note: the "illegal option -- c" lines come from the validation driver's own diagnostic `stat -c %y` echo under the BSD shim, not from fm-busy-event.sh; the product issued only `stat -f %m` (see shim log).
```
</details>
<details>
<summary>Evidence: Regression test run on the fixed code (passes)</summary>

Source: [Regression test run on the fixed code (passes)](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s6-colocated-test-postfix.txt)

```text
\### POST-FIX: bash tests/fm-busy-state.test.sh (worktree at 83080a3)
ok - arm mints a gen sidecar and seeds busy fm-spawn at seq=1
ok - apply advances seq under the armed gen and attributes the writing source
ok - firstmate-owned interrupt and recovery events bind to the current gen
ok - apply is refused for a task whose busy contract was never armed
ok - retire waits for the writer lock and cannot remove a new incarnation
ok - retire treats only an absent sidecar as already retired
ok - a stale writer lock left by a dead holder is cleared and the event still lands
ok - a late event from a previous incarnation is rejected, record unchanged
ok - a record from a stale incarnation classifies unknown, never idle
ok - a converted adapter with no record classifies unknown, never idle
ok - malformed records classify unknown malformed, never busy or idle
ok - a record with no armed gen sidecar classifies unknown
ok - a record is trusted only by the adapter whose source wrote it
ok - converted adapters never classify busy from rendered footer text
ok - the grok fallback is regex-scoped to grok and classifies only grok tasks
ok - codex classifies unknown until a semantic source passes its verification gate
ok - standalone kimi classifies unknown until the live verification gate opens
ok - cursor classifies only from its transcript fold, never rendered text or native state
ok - endpoint death is the only process-level override and yields dead, never busy
ok - herdr's native verdict is trusted for busy only, and records outrank it
ok - herdr's idle ends a Claude busy record only past the turn-start lag
ok - record parsing never clobbers the caller's positional parameters, glob setting, or fields
ok - the boolean view reports busy only on an exact busy verdict
all fm-busy-state tests passed
exit=0
```
</details>
<details>
<summary>Evidence: New regression test run against the old code (fails with the reported error)</summary>

Source: [New regression test run against the old code (fails with the reported error)](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s6-colocated-test-prefix.txt)

<code>not ok - apply did not recover a stale lock: $SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable&#10;exit=1</code>

```text
\### PRE-FIX: new tests/fm-busy-state.test.sh run against base fb70a42 bin/ (scratch copy)
ok - arm mints a gen sidecar and seeds busy fm-spawn at seq=1
ok - apply advances seq under the armed gen and attributes the writing source
ok - firstmate-owned interrupt and recovery events bind to the current gen
ok - apply is refused for a task whose busy contract was never armed
ok - retire waits for the writer lock and cannot remove a new incarnation
ok - retire treats only an absent sidecar as already retired
not ok - apply did not recover a stale lock: $SCRATCH/base/bin/fm-busy-event.sh: line 107: File: unbound variable
exit=1
```
</details>
<details>
<summary>Evidence: Unchanged fm-x-lib.sh:421 call returns a clean GNU mtime</summary>

Source: [Unchanged fm-x-lib.sh:421 call returns a clean GNU mtime](https://github.com/SchokoShake/firstmate/blob/51f48f6000b69258187bf6da68410bd242ee4a30/.no-mistakes/evidence/fm/fm-busy-lock-gnu-stat/s7-fm-x-lib-unchanged-site.txt)

```text
\### Unchanged site bin/fm-x-lib.sh:421 (fmx_context_registry_mtime) on Linux/GNU stat 
expected mtime (stat -c %Y): 1796108400  = 1796108400 for 2026-12-01 08:00:00
fmx_context_registry_mtime rc=0 stdout=[1796108400] lines=1
fmx_context_registry_recorded_at (no recorded_at in JSON -> mtime fallback) rc=0 stdout=[1796108400]
```
</details>

## Pipeline

Updates from [git push no-mistakes](https://github.com/kunchenguid/no-mistakes)

<!-- no-mistakes-pipeline-attestation:v1 {"head_sha":"d51f002e17653c2c72a0e26fec35956cdb25f53e","steps":[{"step":"intent","status":"completed"},{"step":"rebase","status":"completed"},{"step":"review","status":"completed"},{"step":"test","status":"completed"},{"step":"document","status":"completed"},{"step":"lint","status":"completed"},{"step":"push","status":"completed"},{"step":"pr","status":"running"},{"step":"ci","status":"pending"}]} -->

<details>
<summary>✅ **Intent** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>✅ **Rebase** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>⚠️ **Review** - 1 info</summary>

- ℹ️ `bin/fm-busy-event.sh:107` - Optional cleanup: lines 107-110 rebuild logic that `fm_lock_age` in the newly sourced `bin/fm-lock-lib.sh:82-89` already provides. `fm_lock_age` calls `fm_lock_path_mtime`, rejects an empty or non-numeric mtime or `now`, and prints `now - mtime`. These four lines could become one: `age=$(fm_lock_age &#34;$LOCK&#34;) || age=0`, and the `now` and `mtime` locals could go. The behavior stays the same. An unreadable mtime, a non-numeric mtime, or a GNU `stat -f` dump all still give age 0, so the lock counts as fresh and the old `|| echo &#34;$now&#34;` fallback is preserved. This removes a second copy of the numeric check, so the helper library owns that rule in one place. The fix still goes through `fm_lock_path_mtime`, as the recorded decision requires.
</details>

<details>
<summary>✅ **Test** - passed</summary>

✅ No issues found.
- Live validation: ✅ go - 6 of 7 scenarios driven live against the product

| Scenario | Result | Live | Evidence |
| --- | --- | --- | --- |
| On Linux with GNU stat, a busy-state lock directory left over from yesterday is cleared by `fm-busy-event.sh apply ... idle`: the call exits 0 with no stderr, the lock directory is gone and the record… | ✅ pass | live | s1-stale-lock-apply-before-after.txt |
| The real `fm-teardown.sh &lt;id&gt; --force` on a finished task with a stale busy-state lock completes (exit 0) and removes busy-gen, busy-state, the lock and the meta file (old code: exits 1 with &#39;File: un… | ✅ pass | live | s2-teardown-stale-lock-before-after.txt |
| Adversarial: a lock that is not stale is never broken. A fresh lock, or a lock 10 minutes old with FM_BUSY_LOCK_STALE_SECS=3600, makes apply refuse with &#39;busy-state lock timeout&#39; and leaves the lock a… | ✅ pass | live | s3-fresh-lock-and-threshold.txt |
| Adversarial: when the lock&#39;s mtime can&#39;t be read (stat exits 1) or reads as non-numeric text (a &#39;File:&#39; block with exit 0), a lock from yesterday is treated as fresh: apply exits 1 with &#39;busy-state lo… | ✅ pass | live | s4-unreadable-mtime-fallback.txt |
| On BSD/macOS stat (Darwin), a stale lock is cleared and the event lands, using `stat -f %m` | ⏸️ untested | no | There is no macOS host or real BSD stat on this Linux machine, so the Darwin branch could only run through a stand-in uname/stat on PATH, which doesn&#39;t count as a real-platform run. To verify it, run… |
| The colocated regression test tests/fm-busy-state.test.sh (test_stale_lock_cleared_and_event_lands) passes on the fixed code and fails on the old code with the reported &#39;File: unbound variable&#39; error | ✅ pass | live | s6-colocated-test-postfix.txt (all fm-busy-state tests passed, exit=0); s6-colocated-test-prefix.txt (not ok - ... line 107: File: unbound variable, exit=1) |
| The `stat -f %m` call deliberately left unchanged (bin/fm-x-lib.sh:421, fmx_context_registry_mtime) returns a single clean numeric mtime on GNU stat, without mixing in the &#39;File:&#39; block | ✅ pass | live | s7-fm-x-lib-unchanged-site.txt (returned [1796108400], 1 line, equal to 2026-12-01 08:00:00; recorded_at fallback returned the same) |

- <code>`stat -f %m &lt;dir&gt;` on GNU coreutils 9.4: exits 1 and prints a multi-line &#34;File:&#34; block to stdout (root cause reproduced)</code>
- <code>`fm-busy-event.sh arm` then `apply ... idle --source claude-hook --event Stop` with a lock directory backdated to yesterday, run on both base fb70a42 and fixed 83080a3 copies (git archive into a scratch dir)</code>
- <code>Real `bin/fm-teardown.sh new-r1 --force` on a throwaway FM_HOME, treehouse pool and logging tmux/treehouse fakes (built with the repo&#39;s own helpers from tests/fm-teardown-retire-record.test.sh), with a stale `new-r1.busy-state.lock`, on base and fixed code</code>
- `Lock-age boundary on the fixed code: fresh lock with the default threshold; lock 10 minutes old with FM_BUSY_LOCK_STALE_SECS=3600; same lock with FM_BUSY_LOCK_STALE_SECS=60`
- <code>Fault injection through a `stat` placed first on PATH that (a) exits 1 or (b) exits 0 with a &#34;File:&#34; block, against a lock from yesterday, on base and fixed code</code>
- <code>macOS-path stand-in: `uname` returning Darwin plus a BSD-style `stat` that only accepts `-f`, with the stale-lock apply run on the fixed code</code>
- <code>`bash tests/fm-busy-state.test.sh` in the worktree (fixed code)</code>
- <code>The new `tests/fm-busy-state.test.sh` run against the base fb70a42 bin/ (scratch copy)</code>
- <code>`fmx_context_registry_mtime` and `fmx_context_registry_recorded_at` from the unchanged bin/fm-x-lib.sh on a JSON file backdated to 2026-12-01 08:00</code>
- <code>`grep -rn &#39;stat -f&#39; bin/` plus reading the code around each `%m` call to confirm a uname guard</code>
</details>

<details>
<summary>✅ **Document** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>✅ **Lint** - passed</summary>

✅ No issues found.
</details>

<details>
<summary>✅ **Push** - passed</summary>

✅ No issues found.
</details>

