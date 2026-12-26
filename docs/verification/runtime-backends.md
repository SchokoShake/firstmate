# Runtime backend verification

Audience: maintainer verification.

This record contains reusable version-scoped evidence for active runtime guarantees.
The backend guides own current setup, safety boundaries, and limitations.
Exact task chronology, branch names, temporary homes, local paths, process ids, thread ids, and delivery transcripts remain in private reports or PR evidence.

## tmux

Foreground-process behavior was verified on 2026-07-07 with tmux 3.6a on macOS.

```sh
tmux new-session -d -s fmtest -n testwin
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin 'sleep 30' Enter
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
tmux send-keys -t fmtest:testwin C-c
tmux display-message -p -t fmtest:testwin '#{pane_current_command}'
```

Observed output:

```text
zsh
sleep
zsh
```

A persistent parent shell waiting for a child remained reported as the parent process, while a shell that directly execed a simple command changed identity with the process itself.
Pi and pi-signed 0.82.0 were reverified on 2026-07-27 through real isolated `fm-spawn.sh` launches.

### Agent liveness name sources

The earlier record that every harness is observed under its own `#{pane_current_command}` no longer holds and has been replaced by the per-harness evidence below.
In this macOS run that reading reflected a rewritable process title rather than stable executable identity, so it is now one of two independent name sources rather than the sole basis of a verdict.

The seven primary-capable adapters were relaunched on 2026-08-03 with tmux 3.6a on macOS 26.5.2 arm64, each on a private socket in an isolated lab.

```sh
tmux -L "$socket" new-window -d -t "$session:" -n "$harness" -c "$wt" -- "$bin"
tmux -L "$socket" display-message -p -t "$session:$harness" '#{pane_current_command}'
ps -t "${tty#/dev/}" -o pgid=,tpgid=,comm=      # rows where pgid = tpgid
```

Observed identities, and the resulting verdict:

| Harness | Version | `#{pane_current_command}` | Foreground `comm` | Verdict |
| --- | --- | --- | --- | --- |
| claude | 2.1.220 | `2.1.220` | `claude` | alive |
| codex | codex-cli 0.146.0 | `codex` | `codex` | alive |
| opencode | 1.18.11 | `opencode` | `opencode` | alive |
| pi | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| pi-signed | 0.82.0 | `pi-launcher` | `pi-signed`, `pi` | alive |
| grok | 0.2.118 | `grok-0.2.118-ma` | `grok` | alive |
| kimi | 0.31.1 | `kimi` | `kimi` | alive |

Claude Code is the harness whose title no longer attributes it at all; every other adapter is currently attributed by both sources.
Codex reported `codex-aarch64-a` at 0.145.0 and `codex` at 0.146.0, and Kimi Code reported `kimi-code` as its foreground `comm` at 0.29.1 and `kimi` at 0.31.1, so these identities move between ordinary patch releases in both directions.
That is the evidence for treating any single process name as a surface under vendor control rather than a stable contract.

The crewmate-only Muse Code 0.1.0-R708.1 adapter was verified separately on 2026-08-05 against tmux on macOS arm64.
Its installed `muse-bin-0.1.0-R708.1` foreground identity classified `alive`, while `musescore`, `amuse`, `muse-binary`, and `muse-bind` remained ambiguous in the portable regression.
[`muse.md`](muse.md#process-identity) owns the artifact identity and launcher evidence for that verification.

Bounded observed output:

```text
foreground comms:
  zsh
  .../instbin/muse-bin-0.1.0-R708.1
classify each:
  zsh                            -> shell
  muse-bin-0.1.0-R708.1          -> agent
fm_backend_agent_state tmux museliv:zsh
alive
```

`#{pane_current_command}` and foreground `ps -o comm=` read different name fields, but which one preserves executable identity is platform-dependent.
On macOS the pane command reflected the rewritable title while the full install path could survive in `ps -o comm=`; in the Linux portable regression those roles reversed for the version-named native executable, with the identifying path retained in argv[0].
The classifier therefore accepts a harness basename first, then an exact harness path component in the full executable path, then the same component in argv[0], without depending on which field carries it on a given platform.

The portable regression is CI-enforced, while the real-harness drift guard is opt-in under the policy in `.agents/skills/firstmate-coding-guidelines/SKILL.md`.
Run the live guard after any harness upgrade and before trusting or refreshing the table above:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```

Bounded output from the run that produced the table:

```text
ok - harness liveness: claude 2.1.220 (Claude Code) classifies alive
# claude 2.1.220 (Claude Code): title='2.1.220' foreground=[claude ]
# checked 7 installed harness(es)
```

Installed-wrapper checks:

```sh
basename "$(command -v pi-signed)"
pi-signed --version
pi --version
```

Observed bounded output:

```text
pi-signed
0.82.0
0.82.0
```

The isolated process and endpoint checks used:

```sh
tmux display-message -p -t "$target" '#{pane_current_command}'
ps -o comm= -p "$wrapper_pid"
ps -o comm= -p "$engine_pid"
FM_HOME="$fixture_home" bin/fm-crew-state.sh "$task_id"
```

Observed bounded shapes:

```text
pi-launcher
.../pi-signed
.../Pi Launcher.app/Contents/Resources/pi/pi
state: done ...
```

Both launches executed a submitted tool instruction and touched the generated `turn_end` marker.
The pi-signed launch retained `harness=pi-signed`, while the plain comparison retained `harness=pi`.
The exact wrapper ancestry was `pi-signed` parent to Pi engine child, and the plain Pi Launcher path also traversed the signed wrapper on this installation.
That shared plain-Pi path is retained as disconfirming evidence against using ancestry as runtime-selection authority.
Firstmate therefore sets the exact `FM_PI_HARNESS` selection marker on both worker launch paths, while an unmarked Pi-family process remains `pi`.
Both recorded runtime identities now classify the exact `pi-launcher` foreground command as `alive`.

Backend applicability was reviewed across every spawn adapter.
Tmux needs the exact `pi-launcher`, `pi-signed`, `pi`, and `Pi` process identities for recovery-grade liveness.
Herdr uses native registered-agent state and needs no process-name branch.
Zellij has no verified recovery-grade agent process probe, while Orca and cmux do not support secondmate spawns, so those three retain their existing generic ordinary-launch semantics without a new liveness matcher.

The current classifier matrix and its refresh guard are recorded in [Composer classification matrix](#composer-classification-matrix), with portable shape coverage in `tests/fm-composer-lib.test.sh` and `tests/fm-composer-ghost.test.sh`.
Kimi pointer delivery and OpenCode 1.18.4 busy-queue behavior remain pinned by `tests/fm-kimi-harness.test.sh` and `tests/fm-tmux-submit-busy.test.sh`.

### Cleanup endpoint identity

The cleanup identity boundary was validated on 2026-07-28 with tmux 3.6a and metadata fixtures for every supported backend.

```sh
tests/fm-teardown-endpoint-safety.test.sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-orca.test.sh
tests/fm-backend-cmux.test.sh
```

Bounded output from the incident regression:

```text
ok - fm-teardown: missing, empty, malformed, ambiguous, and task-mismatched endpoints refuse before every mutation or runtime call
ok - cleanup identity: valid tmux, Herdr, Zellij, Orca, and cmux records validate while every empty backend target refuses
ok - tmux backend: direct empty target returns nonzero without invoking tmux
ok - process cleanup: creation-time PID identity removes only the exact child and preserves the control child
ok - fm-teardown: dedicated-socket invalid cleanup preserves target/control and valid cleanup removes only the exact target
```

The dedicated tmux cell removed ambient tmux variables, required a socket-bound wrapper, kept one target and one independent control window, and proved the wrapper was not called for invalid metadata or a direct empty target.
Valid cleanup removed only the exact task-bound target and left the control window live.
The metadata-only validation covers tmux, Herdr, Zellij, Orca, and cmux before backend dispatch.
Claude, Codex, OpenCode, Pi, pi-signed, Grok, Kimi, Cursor, and Muse share that backend cleanup boundary; their harness-specific hook files, tokens, transcript bindings, and session-log sidecars are cleaned only after it, so no harness needs a separate endpoint parser.

### Worker environment

A new pane's `HOME` and `PATH` sources were verified on 2026-11-16 with tmux 3.4 on Linux, on a private socket whose server started with a different `HOME` and `PATH` from the client creating windows.

```sh
env -i HOME=/server/home PATH=/usr/bin:/bin TERM=xterm SHELL=/bin/sh tmux -S "$SOCK" -f /dev/null new-session -d -s s1
env -u TMUX HOME=/launcher/home PATH=/launcher/bin:/usr/bin:/bin tmux -S "$SOCK" new-window -d -t s1: "sh -c 'echo HOME=\$HOME PATH=\$PATH > $D/plain'"
env -u TMUX HOME=/launcher/home PATH=/launcher/bin:/usr/bin:/bin tmux -S "$SOCK" new-window -d -t s1: -e HOME=/launcher/home "sh -c 'echo HOME=\$HOME PATH=\$PATH > $D/forwarded'"
cat "$D/plain" "$D/forwarded"
tmux -S "$SOCK" show-environment -g HOME
tmux -S "$SOCK" show-environment -t s1 HOME
```

Observed output:

```text
HOME=/server/home PATH=/launcher/bin:/usr/bin:/bin
HOME=/launcher/home PATH=/launcher/bin:/usr/bin:/bin
HOME=/server/home
unknown variable: HOME
```

tmux hands a new pane the creating client's `PATH` but the server's `HOME`, and `new-window -e` changes only that pane, not the session's or the global environment.
`tests/fm-backend-tmux-smoke.test.sh` pins the forwarded `HOME` through the real shell of a created window, a window reopened in a live session, and a window recreated with its session:

```text
ok - real tmux: created and recreated task windows start with the launcher's HOME, not the server's, and leave the session's environment alone
```

### Worker memory cap

The cap and the hog's death under it were verified on 2026-12-20 with systemd 255 and cgroup v2 on Linux x86_64, through the real `fm-spawn.sh` on each backend that runs on Linux: tmux 3.4, Herdr 0.9.5, and Zellij 0.44.0.
On each, a command growing toward 600 MB under a 200 MB cap ended with exit code 137 while the agent stand-in that ran it carried on, with swap free on the host.
On tmux and Herdr a relaunch and a revive kept the cap too; Zellij supports neither.
Every backend runs the same typed line in the worker's own shell, so the tmux suite is the standing regression:

```sh
tests/fm-memory-cap.test.sh
```

### Agent-view pilot

The [agent-view pilot](../tmux-backend.md#agent-view-pilot) was verified on 2026-10-30 with Claude Code 2.1.314 and tmux 3.6 on Linux (WSL2).
The live guard drives `bin/fm-spawn.sh`, `bin/fm-send.sh`, `bin/fm-control.sh`, and `bin/fm-teardown.sh` against the installed Claude Code on a private tmux socket, with a scratch firstmate home and a borrowed detached worktree of a trusted repository.
Run it after every Claude Code update and before refreshing this record:

```sh
FM_AGENT_VIEW_PILOT_LIVE=1 bin/fm-test-run.sh tests/fm-agent-view-pilot-live-e2e.test.sh
```

Bounded output from the run that produced this record:

```text
# harness claude 2.1.314 (Claude Code)
ok - launch: claude --bg named the session after its task, and its id was read back, recorded, and listed in the worktree
# cwd of the service (claude daemon): <home>
# cwd of a service child (claude bg-pty-host): /tmp/cc-daemon-<uid>/<hash>/spare
# cwd of a service child (claude bg-pty-host): <worktree>
ok - service: Claude Code's background service runs outside the worktree, so teardown's reaper cannot reach it
ok - guard: the viewer's process, its name border, and a clean footer read session, and the gated hooks fire
ok - steer: fm-send's verified submit reached the session and a turn ran on it
# session-list status while the question is pending: waiting
ok - question: a pending question keeps the viewer reading session, and a digit sent through fm-send answers it
ok - detach: the left arrow re-executes the viewer as the agent view, and the guard refuses to type there
ok - re-attach: the window shows the same session again
ok - detach paths: /exit and a double Ctrl+C also leave the session running in the agent view, and Escape leaves that for the shell
ok - interrupt: Escape through the viewer leaves the session running and shown
ok - liveness: the session reads alive with no viewer, and a relaunch re-attaches it
ok - exit and resume: claude stop, then claude attach resumes the same conversation with its environment intact
ok - cleanup: the session is stopped and removed
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=58663
```

A background session takes its environment from Claude Code's background service and from its own `--settings` env, never from the shell that launches it.
The running service had been started on demand from a shell carrying `FMPILOT_MARK=p1`.
A trusted working directory's `.claude/settings.local.json` registered this SessionStart hook command, logging one marker from each source:

```sh
printf 'service=%s shell=%s settings=%s\n' "${FMPILOT_MARK:-<unset>}" "${FMRECORD_MARK:-<unset>}" "${SETTINGS_MARK:-<unset>}" >> <dir>/env.log
```

One session was then launched from that directory:

```sh
FMRECORD_MARK=shell claude --bg --name fm-envprobe --model haiku --settings '{"env":{"SETTINGS_MARK":"settings"}}' "Reply with the single word ok." > launch.out 2>&1 < /dev/null
```

Observed launch output, exit status 0, and the hook's line:

```text
backgrounded · <id> · fm-envprobe
  claude agents             list sessions
  claude attach <id>    open in this terminal
  claude logs <id>      show recent output
  claude stop <id>      stop this session
service=p1 shell=<unset> settings=settings
```

`claude daemon status` reported that service's origin as transient, started on demand by the first `claude --bg`, and the service's own process environment held the variables of the shell that ran that launch.

The service and its idle pty hosts never take the working directory of the launch that starts them, while the pty host running a session takes that session's own working directory.
In a worker's worktree, teardown's working-directory reaper (`bin/fm-teardown.sh`, one `lsof -a -d cwd` scan) can therefore reach only the worker's own session and the pty host running it, which teardown stops and removes before its reap, and never the service or the processes that host other sessions.
These readings were taken on 2026-10-30 while one session ran in a trusted scratch directory, under a transient service its `claude --bg` had started:

```text
service argv: <home>/.local/bin/claude daemon run --origin transient --spawned-by {"label":"claude --bg","cwd":"<scratch dir>",...}
readlink /proc/<service pid>/cwd -> <home>
idle pty host argv: claude bg-pty-host --bg-pty-host /tmp/cc-daemon-<uid>/<hash>/spare/<sock> ...
readlink /proc/<idle pty host pid>/cwd -> /tmp/cc-daemon-<uid>/<hash>/spare
session's pty host argv: claude bg-pty-host --bg-pty-host /tmp/cc-daemon-<uid>/<hash>/pty/<sock> ...
readlink /proc/<session's pty host pid>/cwd -> <scratch dir>
```

The live guard re-confirms the service's working directory on every run and prints the working directories it read, as its output above shows.

A pending question keeps the session's name border on screen, so the typing guard still reads session and a single digit answers the question.
This was probed on 2026-10-30 from a minimal environment (`env -i` with the real HOME, PATH, USER, LOGNAME, SHELL, LANG, and `TERM=xterm-256color`), in a trusted scratch directory, on a scratch tmux socket, in a 200-column by 50-row window:

```sh
claude --bg --name fm-askprobe --model haiku --dangerously-skip-permissions "Use the AskUserQuestion tool exactly once to ask me which colour I prefer, offering exactly two options: red and blue. Do nothing else, and then wait for my answer." > launch.out 2>&1 < /dev/null
env -u TMUX -u TMUX_PANE claude attach <id>
```

While the question was pending, the window's foreground job read `claude attach <id>`, and `fm_agent_view_screen_shows_session askprobe` accepted the screen.
The dialog block and the screen's last non-blank line follow, with border lines shortened from 200 columns and the blank lines between the footer and the last line omitted:

```text
────────────────────
☐ Colour

Which colour do you prefer?

❯ 1. Red
Choose red.
2. Blue
Choose blue.
3. Type something.
────────────────────
4. Chat about this

Enter to select · ↑/↓ to navigate · Esc to cancel
──────────────────── fm-askprobe ─
```

The key `1`, sent as `tmux send-keys 1`, which is what `bin/fm-send.sh <task> --key 1` sends through the guard, answered the question.
The composer then came back below the same named border, and the screen check still passed.
The probe's only session was stopped and removed and its tmux server killed, after which Claude Code's transient service exited on its own.

A session-list read never starts a service; with an empty Claude Code configuration directory:

```sh
export CLAUDE_CONFIG_DIR="$(mktemp -d)"
claude daemon status | sed -n 1p
claude agents --json --all
claude daemon status | sed -n 1p
```

```text
not running
[]
not running
```

Each read is one short Claude Code process; three reads of the live session list, with the machine's load average near 8:

```sh
for i in 1 2 3; do /usr/bin/time -f '%e s elapsed' claude agents --json --all > /dev/null; done
```

```text
0.38 s elapsed
0.37 s elapsed
0.37 s elapsed
```

A launch in a workspace Claude Code does not trust refuses without showing a dialog; from a fresh `git init` repository:

```sh
claude --bg --name fm-trustprobe "Reply with ok." > out 2> err < /dev/null; echo "rc=$?"
```

```text
rc=1
```

Standard output was empty, and standard error read:

```text
Workspace not trusted. Run `claude` in <workspace> once and accept the trust prompt, then retry.
```

Stopping or removing an unknown session id:

```sh
claude stop 00000000; echo "rc=$?"
claude rm 00000000; echo "rc=$?"
```

```text
No job matching '00000000'. Run 'claude agents' to list running sessions.
rc=1
No job matching '00000000'
rc=1
```

Stopping one throwaway session twice and then removing it twice, from a trusted scratch directory:

```sh
claude --bg --name fm-stopprobe --model haiku "Reply with the single word ok." > launch.out 2>&1 < /dev/null
claude stop <id>; echo "rc=$?"
claude stop <id>; echo "rc=$?"
claude rm <id>; echo "rc=$?"
claude rm <id>; echo "rc=$?"
```

```text
stopped <id>
rc=0
stopped <id>
rc=0
removed <id>
rc=0
No job matching '<id>'
rc=1
```

The session list then held no row with that id.

### Restart recovery

[Restart recovery](../agent-control.md#revive-after-a-stop) was verified on 2026-10-31 with Claude Code 2.1.316 and tmux 3.6 on Linux (WSL2).
The live guard spawns a real claude worker through `bin/fm-spawn.sh` on a private tmux socket, with a scratch firstmate home and a scratch repository, and gives it a random token.
It kills the private tmux server as the simulated restart, runs the bring-back command the session-start digest printed, and asks the revived worker for the token in a form its conversation never contained.
`tests/fm-restart-recovery.test.sh` is the portable half that CI runs.
Run the live guard after every Claude Code update and before refreshing this record:

```sh
FM_RESTART_RECOVERY_LIVE=1 bin/fm-test-run.sh tests/fm-restart-recovery-live-e2e.test.sh
```

Bounded output from the run that produced this record:

```text
# harness claude 2.1.316 (Claude Code)
# accepted Claude Code's workspace trust prompt for the lab's fresh worktree
ok - claude 2.1.316 (Claude Code): the worker's own hooks record a resumable conversation <session-id> in its worktree
ok - claude 2.1.316 (Claude Code): after the simulated restart session start lists the worker and the bring-back command
ok - claude 2.1.316 (Claude Code): the revived worker answers from its original conversation <session-id>
# all fm-restart-recovery live tests passed
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=23891
```

The lab's scratch worktree was new to Claude Code, which showed its workspace trust prompt with the refusing option preselected:

```text
 Quick safety check: Is this a project you created or one you trust? (Like your
 own code, a well-known open source project, or work from your team). If not,
 take a moment to review what's in this folder first.

 Claude Code'll be able to read, edit, and execute files here.

 Security guide

 ❯ No, exit
   Yes, I trust this folder

 Enter to confirm · Esc to cancel
```

The guard presses Down, waits until `Yes, I trust this folder` is the selected option, and only then presses Enter, after which the worker took its brief.

A probe worker's own hooks logged their payloads, projected to the fields the record keeps, after `claude --resume <session-id> "<prompt>"` ran in the probe's working directory:

```sh
jq -c '{session_id,hook_event_name,source,transcript_path: (.transcript_path|split("/")|last)}' <hook-log>
```

```text
{"session_id":"<session-id>","hook_event_name":"SessionStart","source":"resume","transcript_path":"<session-id>.jsonl"}
{"session_id":"<session-id>","hook_event_name":"UserPromptSubmit","source":null,"transcript_path":"<session-id>.jsonl"}
{"session_id":"<session-id>","hook_event_name":"Stop","source":null,"transcript_path":"<session-id>.jsonl"}
```

The resumed session kept the id and the conversation file it had before the stop.
Killing the probe's tmux server fired `SessionEnd` with `"reason":"other"`, so a record cleared at session end would be lost exactly when a restart needs it, which is why nothing clears it then.
An id with no conversation refuses:

```sh
CLAUDE_CODE_DISABLE_AGENT_VIEW=1 claude --dangerously-skip-permissions --model haiku --resume 11111111-2222-4333-8444-555555555555 "hello"; echo EXIT=$?
```

```text
No conversation found with session ID: 11111111-2222-4333-8444-555555555555
EXIT=1
```

A shutdown step cannot be relied on to save state, so the record is rewritten at every turn instead.
On the same WSL2 host (systemd 259, kernel 6.18.26.1-microsoft-standard-WSL2), two of the last seven boots ended with no shutdown sequence at all:

```sh
for b in -7 -6 -5 -4 -3 -2 -1; do last=$(journalctl -b $b -n 1 --no-pager -o short-iso 2>/dev/null | tail -1 | cut -c1-25); clean=$(journalctl -b $b --no-pager -o cat 2>/dev/null | grep -c 'Reached target shutdown.target'); echo "boot $b last=$last shutdown.target=$clean"; done
```

```text
boot -7 last=2026-10-25T19:02:04+01:00 shutdown.target=2
boot -6 last=2026-10-27T09:00:11+01:00 shutdown.target=3
boot -5 last=2026-10-27T13:00:27+01:00 shutdown.target=0
boot -4 last=2026-10-27T21:02:14+01:00 shutdown.target=0
boot -3 last=2026-10-28T21:44:57+01:00 shutdown.target=3
boot -2 last=2026-10-29T22:07:44+01:00 shutdown.target=3
boot -1 last=2026-10-31T10:46:03+01:00 shutdown.target=3
```

The journal does not record what ended each boot, so this shows that a stop step cannot be counted on, not which shutdown path skips it.

### Compaction reminder

The reminder a claude worker gets after a compaction (`bin/fm-spawn.sh`) was verified on 2026-12-26 with Claude Code 2.1.358 and tmux 3.4 on Linux.
It rides Claude Code's `SessionStart` hook with the `compact` source, whose stdout Claude Code adds to the context.
`tests/fm-busy-adapter-wiring.test.sh` is the portable half.
The restart-recovery live guard above compacts its revived worker and requires the reminder in the conversation; this is the output of that step:

```text
# harness claude 2.1.358 (Claude Code)
# reminder: Your conversation was just compacted, and a summary can drop rules and limits. Before you continue, read your instructions again: <home>/data/<id>/brief.md, and any file a later message told you to follow. Where a later message changed them, the later message wins; if the summary is unclear about one, look it up in the transcript. Then carry on where you were.
ok - claude 2.1.358 (Claude Code): the compacted worker is told to reread its brief
```

The agent-view pilot guard checks the same for a background session, which printed `ok - compaction: the compacted session is told to reread its brief`.
That guard's later left-arrow step fails on Claude Code 2.1.358, with and without the reminder, so nothing after that step is verified on that version.

## Composer classification matrix

The shared composer classifier (`bin/fm-composer-lib.sh`, `fm_composer_classify_screen`) owns every composer shape fleet-wide; each backend contributes only a capture and a capability descriptor.
The live half of that guarantee was verified on 2026-08-10 from an already-trusted checkout at the branch's final validated head, against every installed harness then covered by the empty-composer matrix on tmux 3.6a, macOS arm64, on an isolated private socket, with no prompt submitted to any harness.
An earlier untrusted-worktree run left Claude, Grok, and Muse unverified because the guard treats first-launch trust dialogs as an unreadable-composer state and never confirms them; this trusted-checkout rerun supersedes those missing results.

```sh
FM_COMPOSER_MATRIX_LIVE=1 tests/fm-composer-matrix-live-e2e.test.sh
```

Observed output:

```text
ok - claude (2.1.227 (Claude Code)): real idle composer classifies empty
ok - codex (codex-cli 0.146.0): real idle composer classifies empty
ok - opencode (1.14.46): real idle composer classifies empty
ok - pi (0.84.0): real idle composer classifies empty
ok - grok (grok 1.0.0 (3cd0d0cbcebe)): real idle composer classifies empty
# harness absent, not verified here: kimi
ok - muse (Muse Code 0.1.0 (0.1.0-R708.1)): real idle composer classifies empty
ok - strict posture live: a blank shell row classifies unknown and injection defers
ok - zellij (zellij 0.44.0): unrelated pane change never confirms delivery (verdict: unknown)
ok - live composer-matrix guard verified 8 live surface(s)
```

All six installed harnesses' real idle composers reached a proven `empty` (Claude auto-updated to 2.1.227 between the audit and this rerun, so the shipped classifier is proven against the newer release as well), including Pi through the tmux foreground-process identity probe, Grok through the titled-bottom-border tolerance, and OpenCode through the left-bar shape; Codex and OpenCode first parked on vendor update-available modals that the strict classifier correctly refused until the guard's single non-submitting Escape dismissed them.
The strict blank-row posture held live (a blank shell row deferred injection), and a zellij pane changing for reasons unrelated to submission never confirmed a delivery, replacing the retired content-diff heuristic's false positive.
Kimi was not installed on the verification machine; its bordered shape is pinned by the portable byte-capture regressions in `tests/fm-composer-lib.test.sh`, which also carry the other five adapters' capability profiles for every harness under both a UTF-8 locale and `LC_ALL=C`.
This guard is the refresh command after an upgrade to any matrix-covered harness; rerun it and update the versions above rather than trusting this table across releases.
Cursor is deliberately outside this cursor-anchored empty-composer matrix because its terminal cursor is parked outside the composer; tmux's Cursor-specific, process-identity-gated cursorless fallback is covered by the [Cursor Agent CLI](#cursor-agent-cli) section's separate live evidence and drift guard.

`zellij action dump-screen --pane-id <id> --ansi` was verified at zellij 0.44.0 to preserve ANSI styling (real Claude Code rendered inside a zellij pane dumped `ESC[m` `❯` U+00A0 for its idle composer row), which is the capability the zellij composer classifier reads.

A `--name` Claude session draws its title on the composer's top rule only, and the classifier accepts that titled rule as the composer's upper separator.
The shape was captured on 2026-10-30 with Claude Code 2.1.314 and tmux 3.6 on Linux (WSL2), from a claude crewmate started by `bin/fm-spawn.sh avlive-z2 <project> --mode no-mistakes --yolo off` on a scratch tmux socket with a scratch `FM_HOME`, with the launch brief withheld so the composer stayed idle.
Its plain `tmux capture-pane` text has a 200-column top rule ending ` fm-avlive-z2 ─` in its last columns, a `❯` plus U+00A0 row, a solid bottom rule, and the mode footer:

```text
───────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────── fm-avlive-z2 ─
❯ 
────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  ⏵⏵ bypass permissions on (shift+tab to cycle)
```

Live `fm_tmux_composer_state` read that pane `empty`.
Herdr, Zellij, cmux, and Orca were not installed on that machine, so the same screen text was replayed through `fm_composer_classify_screen` with each one's capability profile: all read `empty`, where the classifier before the titled-rule acceptance read `unknown` on every cursorless profile.
The portable regression is `test_matrix_claude_named_top_rule` in `tests/fm-composer-lib.test.sh`.

## Herdr

The compatibility floor is protocol 14.
The whole real-Herdr lane's latest active verification uses Herdr 0.9.5 protocol 22 on Linux x86_64, after earlier whole-lane runs on both Herdr 0.7.4 protocol 16 and Herdr 0.8.0 protocol 19 on macOS aarch64, while focused Herdr 0.7.5 protocol 17, earlier protocol-16, protocol-14, and 0.7.3 evidence is retained where it defines current behavior or fallbacks.
Protocol 17 keeps every protocol-16 feature gate satisfied; the event and workspace-move floors remain 16.
Default-on presentation projection has its own floor at Herdr 0.8.0, protocol 19, verified below.

Core read-only probes:

```sh
herdr --version
herdr status --json | jq -c '{client:.client.protocol,server:.server.protocol}'
herdr api schema --json | jq -c '.schemas.subscription_event["$defs"].SubscriptionEventKind.enum'
```

Observed protocol-16 compatibility shapes:

```text
herdr 0.7.5
{"client":17,"server":17}
["pane.output_matched","pane.agent_status_changed","pane.scroll_changed"]
```

The CLI matrix was checked directly:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Explicit session routing | `herdr <verb> ... --session <name>` | Reached the named session even while another server was running. |
| Literal send | `herdr pane send-text <pane> <text> --session <name>` | Left text unsubmitted until Enter. |
| Keys | `herdr pane send-keys <pane> enter|escape|ctrl+c --session <name>` | Enter and Escape worked; Ctrl-C interrupted foreground work. |
| Capture | `herdr pane read <pane> --source recent --lines N` | Small N could return empty below viewport height; a 200-line request plus local trim was stable. |
| Native state | `herdr agent get <pane>` | Working, blocked, and done transitions were visible; native `busy` remains positive activity evidence, and native `idle` is trusted only to close a Claude turn its busy record left open ([Claude worker state](#claude-worker-state)) and for Codex ([Codex worker state](#codex-worker-state)). |
| Restart | guarded named-session stop then start | Workspace, tab, pane, and labels persisted; the agent process and registration did not. |
| Close | `herdr pane close <pane> --session <name>` | The exact one-pane task tab closed; closing a final tab could remove the workspace. |

All destructive verification used `bin/fm-herdr-lab.sh` with a non-default `fm-lab-` name and a byte-identical default-session tripwire.
No ambient `herdr server stop` command is a supported test operation.

### Prune and respawn

The real label-collision reproduction is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-prune-safety-e2e.test.sh
```

Observed guarantee: a pre-existing captain-owned workspace with a seed-shaped tab was adopted for routing but its tab was never eligible for prune because the current create call did not return that seed id.

Restart-husk replacement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-respawn-idem-e2e.test.sh
```

Observed guarantee: a restored no-agent tab was replaced create-before-close, while a registered live agent caused refusal.

### Launcher workspace placement

Herdr exports its pane identity into every process it manages, checked on 2026-07-30 against Herdr 0.7.5 protocol 17 inside a guarded lab pane:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh
"$HERDR_LAB_HELPER" run "$LAB" pane run "$PANE" "sh -c 'env | grep ^HERDR | sort > /tmp/env.txt'"
```

```text
HERDR_ENV=1
HERDR_PANE_ID=w1:p1
HERDR_SESSION=fm-lab-fm-herdr-env-pro-65961-25535
HERDR_SOCKET_PATH=/Users/kunchen/.config/herdr/sessions/fm-lab-fm-herdr-env-pro-65961-25535/herdr.sock
HERDR_TAB_ID=w1:t1
HERDR_WORKSPACE_ID=w1
```

This complete injection shape is verified only for Herdr 0.7.5.
Firstmate requires both `HERDR_PANE_ID` and `HERDR_SOCKET_PATH` before accepting claimed launcher ancestry.

`pane get` reports the pane's current owning tab and workspace, which is what placement resolves from; the injected `HERDR_TAB_ID` and `HERDR_WORKSPACE_ID` are creation-time snapshots and are not read as current identity:

```sh
"$HERDR_LAB_HELPER" run "$LAB" pane get w1:p1 | jq -c '.result.pane | {pane_id,tab_id,workspace_id}'
```

```text
{"pane_id":"w1:p1","tab_id":"w1:t1","workspace_id":"w1"}
```

Placement is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-launcher-workspace-e2e.test.sh
```

Observed guarantees on 2026-12-05 against Herdr 0.9.5 protocol 22 on Linux x86_64:

```text
ok - real herdr E2E: with one 'firstmate' workspace and no herdr parent, a crewmate still lands in this home's own workspace without stealing focus
ok - real herdr E2E: the normal unique-label path is unchanged when the launcher's own pane identifies the workspace
ok - real herdr E2E: presentation spaces still create the isolated child workspace and bind it under the launcher's exact parent, without stealing focus
ok - real herdr E2E: a launcher in a workspace the captain named 'helm' still publishes the exact restart binding under that exact workspace
ok - real herdr E2E: with two 'firstmate' workspaces, a worker spawned from inside the second one lands in that exact workspace
ok - real herdr E2E: the duplicate-labeled sibling workspace is left entirely untouched and focus is preserved
ok - real herdr E2E: with a duplicated home label, a projected worker still hangs off the launcher's exact workspace and the sibling stays untouched
ok - real herdr E2E: an ambiguous home label with no launcher identity refuses before any worker endpoint exists
ok - real herdr E2E: a launcher pane that no longer exists refuses before any worker endpoint exists
ok - real herdr E2E: a secondmate launching its own worker gets the same exact-workspace guarantee, and its same-labeled sibling is untouched
ok - real herdr E2E: a --secondmate launch still stands up that secondmate's own workspace instead of inheriting the launcher's
ok - real herdr E2E: teardown closes only the worker's own pane and leaves the launcher, its workspace, and the same-labeled sibling intact
```

That suite's headline case runs `bin/fm-spawn.sh` inside a real Herdr pane, so the parent identity comes from Herdr's own injection rather than a composed environment.
Cross-session and contradictory bindings are covered deterministically in `tests/fm-backend-herdr.test.sh`, which can script a second server's socket without provisioning one.

### Per-home and presentation topology

Per-home behavior is owned by:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-workspace-per-home-e2e.test.sh
```

Observed guarantee: the primary and secondmate used distinct home workspaces, a child launched by the secondmate stayed in that secondmate workspace, list-live remained home-scoped, and exact cleanup did not affect sibling homes.

The complete projection suite ran on 2026-07-21 against Herdr 0.7.4 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed guarantees included:

```text
ok - real Herdr lab: primary and two secondmate homes each own a top-level contiguous child block
ok - real Herdr lab: concurrent primary/A/B spawns stay session-locked with zero focus drift
ok - real Herdr lab: session lock contention from a secondmate home falls back flat with no journal
ok - real Herdr lab: legacy projection labels and flat secondmate tabs are left unmigrated
ok - real Herdr lab: multi-home exact-pane teardowns restore captain focus without workspace close authority
ok - real Herdr lab validation completed on Herdr 0.7.4 with the default-session tripwire intact
```

The suite also covers lost or failed move responses, active-tab refusal, restart husks, missing and duplicate tokens, manual renames, concurrent cleanup, and exact focus restoration.

The mandatory projection suite ran again on 2026-07-24 against Herdr 0.7.5 protocol 16:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed restart-reclaim guarantees:

```text
ok - real Herdr lab: Hi Bit and Wheelhouse-style same-identity restarts reclaim one nested space with exact focus and idempotence
ok - real Herdr lab: secondmate restart binding and reclaim stay isolated to the exact child home and parent
ok - real Herdr lab: concurrent cross-home recoveries replace exact husks under one session lock with no focus drift
ok - real Herdr lab: missing, renamed, and duplicate tokens trigger zero destructive or adoptive calls, and live duplicate risk refuses launch
ok - real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact
```

The projection suite ran again on 2026-08-04 against Herdr 0.8.0 protocol 19 for the default-on flip, where an absent `config/herdr-presentation-spaces` enables the projection and the value `off` opts out; since 2026-08-05 an absent file enables the projection only at or above the 0.8.0 floor recorded under "Presentation version floor" below, and `on` is the explicit opt-in that survives the floor:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-presentation-e2e.test.sh
```

Observed default and opt-out guarantees:

```text
ok - real Herdr lab: an opted-out spawn retains the Stage 1 Herdr command sequence with zero ordering calls
ok - real Herdr lab: a home that configured nothing is projected by default
ok - real Herdr lab: the primary presentation setting inherits into real secondmate homes
ok - real Herdr lab validation completed on Herdr 0.8.0 with the default-session tripwire intact
```

The projected spawn in that run used the historical empty opt-in file, so a home that had already enabled the projection keeps it without any migration step.
One concurrent cross-home recovery case refused under contention on a loaded machine and passed on an immediate rerun; recovery-path presentation lock contention is a deliberate hard refusal rather than a flat fallback, which default-on now makes reachable from any Herdr home.
That run measured the default-on projection on Herdr 0.8.0 only, while the focus-flash regression below was last run on 0.7.5 before the flip, so neither run covered a defective release under default-on projection; the version floor and the focus-flash suite's Part C close that gap.

The restored-shell session-start cleanup ran on 2026-07-24 against Herdr 0.7.5 protocol 17:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-herdr-session-cleanup-e2e.test.sh
```

Observed guarantee: one exact home-local, journal-correlated, one-tab and one-pane childless idle shell was closed after restoration while the exact non-target focus and default fleet session remained unchanged, and a repeat run was a no-op.

### Workspace-removal focus safety

The focus-flash regression ran on 2026-08-05 against both Herdr 0.7.5 protocol 17 and Herdr 0.8.0 protocol 19 on macOS aarch64, with the 0.7.5 run using the pinned upstream release binary first on `PATH`:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-focus-flash-e2e.test.sh
```

Observed output on Herdr 0.7.5:

```text
ok - old path: the explicit last-pane close of a non-focused workspace stole focus (w3	w3:t1 -> w2	w2:t1)
ok - mitigation: every in-operation sample preserved exact focus while the doomed workspace was removed
ok - mitigation: no explicit close and no corrective focus were needed on the defective release
ok - fallback: a doomed pane holding a persistent child exhausts the proof and takes the plain explicit close
ok - fallback on a defective release: a bounded wrong-focus window of 4 samples was fully restored to the anchor
ok - version floor: herdr 0.7.5 protocol 17 remains conservatively below the floor with steal_live=1
ok - version floor: an unconfigured home falls back flat on herdr 0.7.5 and the explicit opt-in still projects
evidence: herdr=0.7.5 protocol=17 steal_live=1 floor_verdict=1 default-session-tripwire=armed
```

Observed output on Herdr 0.8.0:

```text
ok - old path note: this Herdr release preserves focus across the explicit close; continuing with outcome-only assertions
ok - mitigation: every in-operation sample preserved exact focus while the doomed workspace was removed
ok - fallback: a doomed pane holding a persistent child exhausts the proof and takes the plain explicit close
ok - fallback on a focus-preserving release: the plain explicit close preserved exact focus throughout
ok - version floor: herdr 0.8.0 protocol 19 is at or above the floor and preserves focus
ok - version floor: an unconfigured home stays projected on herdr 0.8.0 and the explicit opt-in agrees
evidence: herdr=0.8.0 protocol=19 steal_live=0 floor_verdict=0 default-session-tripwire=armed
```

On 2026-11-19 the same command against Herdr 0.9.5 protocol 22 on Linux x86_64 printed the same first four lines, then:

```text
ok - version floor: herdr 0.9.5 protocol 22 is at or above the floor and preserves focus
ok - version floor: an unconfigured home stays projected on herdr 0.9.5 and the explicit opt-in agrees
evidence: herdr=0.9.5 protocol=22 steal_live=0 floor_verdict=0 default-session-tripwire=armed
```

Part C is the case the suite could not reach before: a doomed pane whose shell holds a persistent background child fails the lone-idle-shell proof on every sample, so the plan takes the plain explicit close, in the geometry where the closing workspace's right neighbour is a spacer rather than the focused anchor.
On 0.7.5 that fallback exposed a bounded four-sample wrong-focus window and restored the anchor exactly; on 0.8.0 the same fallback exposed none, which is why default-on projection is floored at 0.8.0 rather than mitigated further below it.
The suite also cross-checks its own Part A measurement against the floor classifier on whatever release it runs, so a drifted protocol-to-release mapping fails there rather than silently gating on the wrong thing.

### Presentation version floor

Default-on presentation projection is floored at Herdr 0.8.0.
The floor's structural signal is the selected running server's protocol number, falling back to the client protocol only when that selected session positively reports no running server, and the release mapping was measured on 2026-08-05 by running each pinned upstream macOS aarch64 release asset's own `status --json` through the guarded lab helper:

| Release | Reported version | Protocol | Carries both upstream focus fixes | Floor verdict |
|---|---|---|---|---|
| v0.7.3 | 0.7.3 | 16 | no | below |
| v0.7.4 | 0.7.4 | 16 | no | below |
| v0.7.5 | 0.7.5 | 17 | no | below |
| preview-2026-07-21-0f10e1453a7f | 0.7.5-preview.2026-07-21-0f10e1453a7f | 17 | no | below |
| preview-2026-07-29-44b3adb12552 | 0.7.5-preview.2026-07-29-44b3adb12552 | 18 | yes | below |
| preview-2026-08-04-d78e3d3b5126 | 0.8.0-preview.2026-08-04-d78e3d3b5126 | 19 | yes | above |
| v0.8.0 | 0.8.0 | 19 | yes | above |

No build lacking both fixes reaches protocol 19, and every pre-fix build tops out at 17, so protocol 19 is a safe structural expression of the 0.8.0 floor.
The one post-fix build below it is a preview that still reports a 0.7.5 version, so it is conservatively treated as below the floor, which costs a preview build its projection and never lets an unfixed build through.
The 2026-08-05 named-lab cross-version probe started a server from Herdr 0.7.5 and queried it with the installed 0.8.0 client; status reported client version 0.8.0 protocol 19, server version 0.7.5 protocol 17, server running true, and server compatible false.
That ordinary post-upgrade shape proves the running server owns the focus behavior, so the unconfigured default composes client and selected-server verdicts conservatively and rechecks after server ensure before publishing a journal or creating a workspace.

Refresh this table with the opt-in guard, which re-downloads the pinned assets, verifies their digests, and fails naming any release whose reported version, protocol, or verdict has moved:

```sh
FM_HERDR_VERSION_FLOOR_LIVE_E2E=1 tests/fm-herdr-version-floor-live-e2e.test.sh
```

On 2026-11-19 on Linux x86_64 the guard first classified the installed release, then classified the pinned v0.7.5, preview, and v0.8.0 Linux assets exactly as the table records:

```text
ok - installed herdr 0.9.5 protocol 22 classifies above the presentation floor
```

The classifier itself, the config preference it composes with, and the one-warning-per-release behavior are pinned portably with no Herdr installed:

```sh
tests/fm-backend-herdr.test.sh
```

Observed guarantees: every measured release classifies as the table records; either the protocol or the version signal alone carries an at-or-above verdict, and each divergent pair flips once the carrying signal is removed; client and running selected-session server verdicts compose conservatively, an unreadable server-running state and losing both release signals report indeterminate and fall back flat, the default is rechecked after server ensure before projection publication, an unconfigured home is projected only at or above the floor, an explicit `on`, including the historical empty opt-in file, is honored below it, and the below-floor warning is emitted once per home per detected release rather than once per spawn.

The whole real-Herdr lane was run on 2026-08-05 against both Herdr 0.7.4 protocol 16, which is below the floor, and Herdr 0.8.0 protocol 19, which is at it:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh bin/fm-test-run.sh --lane real-herdr-gated
```

Both runs reported `family=real-herdr-gated count=11 failed=0`.
The projection suite's unconfigured-home case is release-aware rather than pinned to one outcome, so it proves the projected default on 0.8.0 and the flat fallback with its naming warning on 0.7.4:

```text
ok - real Herdr lab: a home that configured nothing is projected by default on herdr 0.8.0
ok - real Herdr lab: a home that configured nothing falls back flat on below-floor herdr 0.7.4 with one naming warning
```

On 2026-11-19 the lane ran against Herdr 0.9.5 protocol 22 on Linux x86_64, the release `bin/fm-install-herdr.sh` now pins for CI, as `bin/fm-test-run.sh --family real-herdr-gated --fail-on-gate-skip 'herdr not found'`, which selects the same suites and also fails if any of them skips for a missing Herdr.
It reported `FM_TEST_SUMMARY total=12 failed=0 skipped_gate=0`, including:

```text
ok - real Herdr lab: a home that configured nothing is projected by default on herdr 0.9.5
ok - real Herdr lab validation completed on Herdr 0.9.5 with the default-session tripwire intact
```

Because CI now runs an at-or-above-floor release, the below-floor flat fallback is proven against real Herdr only by the 0.7.4 run above, with the portable classifier tests above still pinning it on every CI run.

Every other case in that suite uses an explicit opt-in or opt-out, so the floor leaves them unchanged on both releases.

Direct lab probes on 2026-07-28 established the removal rules the emptying-close plan relies on, each verified with `workspace list` focus reads around one mutation in a guarded `fm-lab-` session:

- An explicit `pane close` that emptied a non-focused workspace moved focus off the focused workspace in both before-focus and after-focus geometries.
- Ending a workspace's lone shell preserved the focused workspace exactly when the dying workspace sat behind it or the focused workspace was last, and moved focus to the focused workspace's right neighbor otherwise.
- The production focus-preserving close in the dangerous geometry repositioned the doomed workspace, ended its proved shell, and left every concurrent focus sample on the exact anchor with no corrective `tab focus` issued.

Two real-hardware conditions were required for the pane-death path to engage and are now encoded in the adapter and its unit fixtures: BSD `ps` reports a login shell's `comm` as `-zsh`, and an idle shell transiently hosts a prompt helper (starship) as a second foreground process immediately after a `workspace.move` relayout, which the bounded settle window absorbs.

The rules match the v0.7.5 tag source (`close_selected_workspace` reassigns focus from the closing workspace's index; `handle_pane_died` only clamps the stale focused index), and the upstream default branch resolves both paths by workspace id (PR #1877, commit `165dca45`, for the explicit close; PR #1912, commit `a979916`, for pane death), so the plan degrades to a harmless reorder-then-remove once a release carries them.

The full projection and restored-shell suites were re-run on 2026-07-28 on Herdr 0.7.5 with the updated close path; the presentation suite completed with `real Herdr lab validation completed on Herdr 0.7.5 with the default-session tripwire intact`, and the restored-shell cleanup guarantee above was unchanged.

The teardown-level record-retention gate was verified on 2026-07-28 with metadata fixtures and a live contending lock holder:

```sh
tests/fm-teardown.test.sh
tests/fm-backend-herdr.test.sh
```

Observed guarantees: a contended presentation lock refused the teardown before the isolated copy was returned, with the task branch, every durable record, and the endpoint intact and no pane close attempted; the retry after the contention cleared returned the copy, closed the pane under the lock, and removed the records; an unknown structured-presence result after an attempted projected close retained the journal and every record with a nonzero exit; and every presence-gate mode accepted only a structured not-found as gone.

The same fixtures verified three further boundaries on 2026-07-29: missing or malformed endpoint identity and an unparseable pane presence refused record removal with everything retained; the SIGKILL escalation re-read the exact pane's process information and refused to signal when a different shell pid owned the pane, falling back to the plain close with the original process untouched; and a reposition whose removal then failed on every path restored the exact original workspace order through a second verified move and reported the close as failed.

The teardown fixture was re-run on 2026-07-31 after extending the same fail-closed boundary through forced secondmate cleanup, including recursive cleanup of a nested secondmate whose Herdr grandchild close remains unconfirmed.

Observed output:

```text
ok - forced secondmate teardown preflights every Herdr child before cleanup mutation
ok - forced secondmate teardown retains Herdr child identity until exact pane disappearance
ok - forced teardown retains a nested secondmate home and its grandchild's Herdr identity when the grandchild close is unconfirmed
```

### Composer and operational input

Real captures verified these active distinctions:

- Claude and Codex use bare `❯` and `›` agent composers.
- Pi uses content between complete separator rows and requires exact native Pi identity.
- Dim or faint suggestion text is ghost content, while normally styled text is pending input.
- Grok dark truecolor placeholders are ghost content, while bright truecolor typed input remains pending.
- A bare shell prompt has no safe agent-composer container and is unknown.

`tests/fm-composer-ghost.test.sh`, `tests/fm-composer-lib.test.sh`, and the Herdr composer cases pin the exact captured ANSI bytes.
The U+2063 operational and routed-request separators were exercised through a real Pi-on-Herdr path; the byte-exact active regression is:

```sh
FM_SEND_MARKER_HERDR_E2E=1 \
  tests/fm-send-secondmate-marker-herdr-e2e.test.sh
```

The typed-draft guard was measured on 2026-11-19 on Herdr 0.9.5 protocol 22 with a real Claude Code 2.1.328 worker in a named lab.
A draft typed into the worker's composer with `herdr pane send-text` and no Enter, once while Claude was idle and once mid-turn while Herdr reported it working, made `bin/fm-send.sh` exit 1 within 0.1 seconds with this error, and the draft stayed intact and alone in the composer:

```text
error: nothing was typed into <lab-session>:w1:p2: its composer already holds unsent text (typed by hand, or an earlier message that never submitted); submit or clear that text first, then resend
```

After Ctrl+U cleared the draft, the next steer submitted normally, two back-to-back steers sent mid-turn both queued, and no submitted turn contained the draft text.
`bin/fm-control.sh <task> exit` refused a held draft the same way.
Without the guard, a steer is appended to the draft and both submit as one merged message.
The portable regressions are the typed-draft cases in `tests/fm-backend-herdr.test.sh`, `tests/fm-send-strict.test.sh`, and `tests/fm-control.test.sh`.

The account-question guard reads Claude's screen text, which comes from a real worker that showed Claude's account question on 2026-12-12, version not recorded.
`fm_claude_account_chooser_screen` in `tests/lib.sh` holds that screen with the addresses replaced.
On 2026-12-22 the installed Claude Code 2.1.356 still contained both texts that `fm_account_chooser_lines_match` reads, the title "This session belongs to another account" and the row "Exit Claude Code".
The portable regressions are in `tests/fm-backend-herdr.test.sh` and `tests/fm-send-exited-agent.test.sh`.
The guard was never run against the live question.
This check is an explicit waiver of the rule that a harness-dependent check also has a live guard: Claude shows the question only after the login of a running session is switched to another account, so a guard would need a second real login and would change the account for the whole machine.
After a Claude upgrade, refresh this record by checking that the installed binary still contains both texts, for example `grep -acF 'This session belongs to another account' "$(readlink -f "$(command -v claude)")"` and the same for 'Exit Claude Code'; each must print a number above 0.
When the question next appears for real, compare that screen with the fixture and record the version here.

### Native blocked event

The protocol-16 event path was measured on 2026-07-11 with Herdr 0.7.3 and Python 3.13:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-backend-herdr-eventwait-smoke.test.sh
```

Observed output:

```text
ok - real herdr: events.subscribe capability gate passes
ok - real herdr: a driven idle->blocked transition returns the blocked record in 0.129s
ok - real herdr: the watcher fast-path enqueues a stale wake naming the task window
```

On 2026-11-19 the same suite against Herdr 0.9.5 protocol 22 on Linux x86_64 printed:

```text
ok - real herdr (herdr 0.9.5): events.subscribe capability gate passes (protocol >= 16, events surface present in api schema)
ok - real herdr (herdr 0.9.5): a driven idle->blocked transition returns the blocked record in 0.047s (pane w1:p2)
ok - real herdr: the watcher fast-path enqueues a stale wake naming the task window from the live blocked transition
```

Polling remained active and is covered as the fallback for capability, connect, subscribe, and repeated reader failure.

### Claude worker state

Measured on 2026-11-26 with Herdr 0.9.5 protocol 22 on Linux x86_64, Herdr's Claude detection rules 2026.10.11.1, and Claude Code 2.1.332 on haiku, against one real worker in an isolated lab session:

| Case | Herdr native | Crew state before | Crew state after |
| --- | --- | --- | --- |
| Open question (AskUserQuestion) | `blocked` | `working`, from the busy record | `blocked` |
| Interrupted turn | `idle` | `working`, from the busy record the interrupt left behind | not `working` |
| Exited, or killed mid-turn | no agent | `unknown`, or `working` from a leftover record or status log | `exited` |
| 75-second foreground tool call | `working` | `working` | `working` |

The earlier caveat that Herdr reads idle during a long foreground tool call did not reproduce for Claude: 30 of 30 one-second samples during a 75-second tool call read `working`, and a turn of six separate tool calls, sampled about 250 times a second, read `working` without a single idle sample from the moment Herdr first saw it until it ended.
Herdr first saw that turn about 0.15 seconds after the UserPromptSubmit hook wrote busy; `FM_BUSY_HERDR_IDLE_SETTLE_SECS` in `bin/fm-busy-lib.sh` covers that lag with a wide margin.
A tmux worker driven through the same question, interrupt, and exit read exactly as Herdr did before the change, because tmux has no native state to correct the record.
On a settled watcher, the open question woke it 0.1 seconds after Herdr read `blocked`.

The guard that refreshes this record passed on 2026-11-26:

```sh
FM_CREW_STATE_HERDR_LIVE=1 HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-crew-state-herdr-live-e2e.test.sh
```

```text
# harness claude 2.1.332 (Claude Code) on herdr 0.9.5
ok - real worker idles after its first turn and does not read working
ok - a long foreground tool call reads working throughout, natively and in crew state
ok - an interrupted worker stops reading working although its busy record remains
ok - an open question reads blocked, not working
ok - an exited worker reads exited
```

On 2026-12-22 its open-question case failed with Claude Code 2.1.355 on Herdr 0.9.5: the same detection rules read that version's question as `idle`, so such a worker reads `unknown` rather than `blocked`.

### Codex worker state

Measured on 2026-12-22 with Herdr 0.9.5 on Linux x86_64, Herdr's Codex detection rules 2026.10.11.1, and codex-cli 0.179.0, against real workers spawned by `bin/fm-spawn.sh` in isolated lab sessions and sampled about three times a second:

| Case | Herdr native |
| --- | --- |
| 90-second silent foreground command | `working` on every sample until the turn ended, then `idle` |
| 900-word answer without a tool call | `working` on every sample until the turn ended, then `idle` |
| Waiting for a helper agent that runs a 25-second command | `working` on every sample until the turn ended, then `idle` |
| Turn ended with its command still running in the background | `idle` |
| Interrupted turn | `idle` within a second, with no turn-end mark |
| Folder trust prompt | `blocked` |

Those rules read the spinner Codex keeps in the terminal title for the whole turn, with its on-screen timer as the fallback.
The same guard as for [Claude](#claude-worker-state) refreshes the silent command and the interrupt; its Codex half passed on 2026-12-22:

```text
# harness codex codex-cli 0.179.0 on herdr 0.9.5
ok - a Codex worker reads busy throughout a silent 45-second command and idle once its turn ends
ok - an interrupted Codex worker reads idle
```

### Agent lifecycle control

Herdr is one of the two backends whose recovery-grade agent-state classifier the control plane may trust ([agent-control.md](../agent-control.md)), so its lifecycle gating is measured against the real binary; reverified 2026-11-19 on Herdr 0.9.5 protocol 22 on Linux x86_64 and 2026-08-08 on Herdr 0.8.0, and first measured 2026-08-02 on Herdr 0.7.5 with identical results:

```sh
tests/fm-control-herdr-smoke.test.sh
```

Observed output:

```text
ok - real herdr: exit on a pane with no registered agent is idempotent success
ok - real herdr: interrupt refuses when herdr's own agent registry reports no agent
ok - real herdr: interrupt delivers the harness's key and proves the agent survived it
ok - real herdr: no control verb removed the endpoint or the task's local copy
ok - real herdr: an agent that does not stop fails closed instead of being reported as stopped
```

The registry read through `herdr pane report-agent` is the same source `fm_backend_herdr_agent_state` classifies, so registering and not registering an agent on a plain shell pane exercises exactly the gate every lifecycle verb depends on, with no real agent launched.
That command is the guard that refreshes this record; run it after every Herdr upgrade rather than trusting the version above.

### Restart recovery on Herdr

[Restart recovery](../agent-control.md#revive-after-a-stop) on Herdr ([herdr-backend.md](../herdr-backend.md#restart-and-liveness-behavior)) was verified on 2026-11-26 with Claude Code 2.1.332 on haiku and Herdr 0.9.5 on Linux x86_64, with Herdr's default `[session] resume_agents_on_restore` and Claude integration version 11.
The live guard spawns a real Claude worker through `bin/fm-spawn.sh` onto an isolated lab session, in a scratch firstmate home and repository, gives it a random token, and stops the lab server through `bin/fm-herdr-lab.sh`.
In the `restart` case it starts the server again at once, and in the `stopped` case it leaves it stopped, as a reboot does.
Both cases then flip the simulated boot id and run session start and the bring-back command it printed.
Observed in both cases: the worker's Claude process carried no `HERDR_ENV`, Herdr still detected the agent natively, and Herdr relaunched nothing, restoring the pane as a plain `/bin/bash` that read agent-free.
Session start listed the worker and printed the bring-back command, and in the `stopped` case made no server start.
The printed command started the server itself in the `stopped` case, and in both resumed the original session id with the pane running `claude --dangerously-skip-permissions --model haiku --name fm-<id> --resume <session-id> "Restart note from firstmate ..."`.
The revived worker answered with the token in lowercase.
In two of five earlier runs Haiku garbled that last answer (`owsprey-<digits>`, `othering`) although its conversation held the token, so the guard accepts the lowercase word with the exact random digits and asks at most twice.
`tests/fm-restart-recovery.test.sh` and `tests/fm-control.test.sh` are the portable half that CI runs.
Run the guard after every Claude Code or Herdr update and before refreshing this record:

```sh
FM_RESTART_RECOVERY_HERDR_LIVE=1 bin/fm-test-run.sh tests/fm-restart-recovery-herdr-live-e2e.test.sh
```

Bounded output from the run that produced this record:

```text
# case restart: claude 2.1.332 (Claude Code) on herdr 0.9.5
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case restart: a real worker on the Herdr lab runs without HERDR_ENV, detected natively, under conversation <session-id>
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case restart: session start lists the stopped Herdr worker and prints the bring-back command
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case restart: the printed command resumes session <session-id> with firstmate's full launch line
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case restart: the revived worker answers from its original conversation <session-id>
# case stopped: claude 2.1.332 (Claude Code) on herdr 0.9.5
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case stopped: a real worker on the Herdr lab runs without HERDR_ENV, detected natively, under conversation <session-id>
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case stopped: session start lists the stopped Herdr worker and prints the bring-back command
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case stopped: the printed command resumes session <session-id> with firstmate's full launch line
ok - claude 2.1.332 (Claude Code) on herdr 0.9.5: case stopped: the revived worker answers from its original conversation <session-id>
# all fm-restart-recovery herdr live cases passed
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=47143
```

### Waiting space

The [waiting space](../herdr-backend.md#waiting-space) round trip was verified on 2026-12-05 on Herdr 0.9.5 protocol 22 on Linux x86_64 in a guarded named lab session.
The guard gives the lab a focused stand-in captain workspace and one projected worker workspace running a stand-in process named `claude`, which Herdr detects natively as an idle Claude agent, records that worker as a task whose PR merge watch is armed, and runs the production placement owner, a real steer through `bin/fm-send.sh`, and cleanup against it.
Observed: the park moved the same terminal, with an identical screen and the same detected agent, into a `⏸ waiting` tab labelled `t1 · PR 7 merge`, Herdr removed the emptied worker workspace, `window=` and the Herdr ids named the moved pane, crew state still read the worker, and the captain's focused workspace and tab never changed.
A second pass changed nothing.
The return brought the same terminal back into a recreated workspace with its original presentation label and `fm-t1` tab after the captain's workspace, Herdr removed the emptied waiting workspace, and both the endpoint and the presentation journal named the returned pane.
After a re-park, a key steered through `bin/fm-send.sh` brought the same terminal back under its own label and `fm-t1` tab before the send returned, Herdr removed the emptied waiting workspace, and the captain's focus stayed.
After another re-park, forced cleanup closed the parked tab in place, Herdr removed the emptied waiting workspace, and the task's metadata, presentation journal, and waiting records retired.
A second stand-in worker holding only a version 1 presentation journal, beside a focused workspace labelled `helm` that an unrelated `notes` workspace follows, read as ready to park and parked.
Its return, run with the `helm` pane's injected Herdr identity, brought the same terminal back under its token's title and `fm-t2` tab directly after `helm` and before `notes`, left its journal byte-identical, and kept the captain's focus; a re-park and forced cleanup then retired its records.
The stand-in agent must stay the pane's foreground process: a script that ends by `exec`ing into `sleep` takes the `sleep` name, and Herdr no longer detects it as an agent.
The worker whose agent exited was verified the same day on the same Herdr.
A third stand-in worker, whose local copy is a pool slot leased to its own record's claim, had its stand-in agent exit and leave the pane at its shell, where Herdr reported no agent for the pane.
It read as ready to park and parked as the same terminal, its waiting record said its agent had exited, status reported it parked with its agent exited, and crew state still read it as done.
Three more passes, a paused status line, and a firstmate note left its endpoint, waiting record, and screen unchanged.
A message steered through `bin/fm-send.sh` brought it back under its own label and `fm-hwgone` tab first, then refused to type into the shell and named `bin/fm-control.sh hwgone revive`, and the screen never showed the message.
After a re-park, `bin/fm-control.sh hwgone revive` brought it back first and then started the stand-in agent again in the returned pane of the same terminal, which Herdr read as a live `claude` agent, with the waiting workspace removed and the captain's focus kept.
Once that agent exited too, the worker parked again and stayed parked through `pr-outcome merged`, the watcher's retirement of its merge watch, and three more passes, and forced cleanup closed its tab while Herdr removed the emptied waiting workspace.
A revive types its launch line into the pane's shell, so the guard first puts the stand-in ahead on that shell's `PATH` and checks that `claude` resolves to it.
`tests/fm-herdr-waiting.test.sh` is the portable half that CI runs everywhere.
Run the guard after every Herdr upgrade and before refreshing this record:

```sh
HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
HERDR_LAB_SESSION=$(bin/fm-herdr-lab.sh name herdr-waiting-space) \
  bin/fm-test-run.sh tests/fm-herdr-waiting-e2e.test.sh
```

Bounded output from the run that produced this record:

```text
ok - real named lab holds one idle projected worker waiting on its PR merge
ok - park: the same terminal, agent, and screen moved into a labelled waiting tab, the endpoint followed, focus stayed
ok - a second placement pass changes nothing
ok - return: the same terminal, agent, and screen came back under its own label, the endpoint and journal followed, the waiting workspace closed
ok - a worker firstmate just acted on stays visible for the quiet window
ok - steer: a real steer brings a parked worker back to a workspace of its own before it returns
ok - teardown of a parked worker closes its waiting tab in place, removes the emptied waiting workspace, and retires its records
ok - old format: a worker with only a version 1 journal, alone under its token title beside helm, parks
ok - old format: it comes back as the same terminal under its token title, right after the launcher helm workspace, journal untouched
ok - old format: a parked worker parks again once quiet, and its teardown retires every record
ok - gone agent: a worker whose agent exited, its pane at the shell, reads as ready to park
ok - gone agent: it parks as the same shell in a waiting tab, its record and status say its agent exited, focus stayed
ok - gone agent: three passes, a pause, and a note leave the parked worker exactly where it is
ok - gone agent: a steer brings it back to its own workspace first and types nothing into the shell
ok - gone agent: a revive brings the parked worker back first, then starts its agent again in its own workspace
ok - gone agent: it parks again once its revived agent exits, stays parked through the merge, and teardown leaves no waiting workspace
FM_TEST_SUMMARY total=1 failed=0 skipped_gate=0 duration_ms=47812
```

### Away-mode transport

The Pi/Herdr return and injection path was reverified on Herdr 0.7.3 and Pi 0.80.7:

```sh
FM_AFK_PI_HERDR_E2E=1 HERDR_LAB_HELPER=bin/fm-herdr-lab.sh \
  tests/fm-afk-pi-herdr-return-e2e.test.sh
```

Observed guarantees: pending composer input refused injection and raised one alert; idle Pi accepted one marked escalation; the return gate refused ordinary work while a live blocker remained; resolving the blocker allowed the return flow.
The dedicated Herdr daemon workspace topology is covered by `tests/fm-afk-launch.test.sh` and preserves the captain tab's pane count.

## Zellij

The current compatibility floor and latest verification are Zellij 0.44.0 with `jq` on macOS aarch64.
All real tests use a uniquely named session and `tests/zellij-test-safety.sh`; they never touch a session named `firstmate` or call all-session deletion.

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Headless session | `zellij attach -b <name>` without a TTY | Created a persistent background session and returned. |
| Session list | `zellij list-sessions --short --no-formatting` | Returned one plain name per line without starting a session. |
| Create tab | `zellij action new-tab --cwd <dir> --name <title>` | Returned a numeric tab id and focused the new tab when a client was attached. |
| Pane discovery | `zellij action list-panes --json` | Included terminal pane id, tab id, plugin flag, and top-level `pane_cwd`. |
| Literal send | `zellij action paste --pane-id <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-keys --pane-id <id> Enter`, `Esc`, and one argument `Ctrl c` | All three shared operations worked. |
| Capture | `dump-screen --pane-id <id>` or `--full` | Worked with no attached client; no line-bound flag exists. |
| Styled capture | `dump-screen --pane-id <id> --ansi` | Preserved ANSI styling ("Composer classification matrix" above); feeds the zellij composer classifier. |
| Close | `close-tab-by-id <id>` | Removed the live task pane and tab together. |
| Failure exit | actions against missing targets | Returned exit 0, requiring structural preflight and output-shape validation. |

`pane_cwd` stayed frozen when a foreground subshell changed directory.
The marker-delimited `pwd` probe returned the live nested cwd and is covered by the real smoke.
The focus mitigation restored the previously active tab after `new-tab`, with the unavoidable narrow race documented in the operator guide.

```sh
tests/fm-backend-zellij.test.sh
tests/fm-backend-zellij-smoke.test.sh
```

The real lifecycle smoke proved spawn, metadata, nested-subshell worktree discovery, send, capture, unlanded-work refusal, approved local landing, exact tab cleanup, and session cleanup without retaining task-specific ids or branch names here.

## Orca

Real readiness was verified against `/usr/local/bin/orca` with `/Applications/Orca.app` bundle version 1.4.116.

```sh
orca status --json
```

Observed fields:

```text
result.runtime.reachable=true
result.runtime.state=ready
```

`orca terminal create --json` returned `result.terminal.handle`.
`orca worktree create` returned `result.worktree.id` and `result.worktree.path`.
Speculative bare ids and nested terminal fields were deliberately rejected.

```sh
tests/fm-backend-orca.test.sh
tests/fm-backend.test.sh
tests/fm-bootstrap.test.sh
```

The fake-Orca suite covers readiness, registration, create response parsing, metadata routing, popup-safe submit, and path-matched release refusal.

## cmux

The current compatibility floor is cmux 0.64, and the active live evidence uses 0.64.17 build 97 on macOS aarch64.
Real tests use only exact `fm-test-` workspaces guarded by `tests/cmux-test-safety.sh` and never quit or relaunch the captain's app.

```sh
cmux version
cmux ping
```

Observed version:

```text
cmux 0.64.17 (97) [9ed29d81a]
```

Source and live checks established the five control modes:

- `off` starts no listener.
- `cmuxOnly` rejects an external Firstmate process by ancestry.
- `automation` uses an owner-only 0600 socket with no handshake.
- `password` uses the same 0600 socket plus `auth <password>`.
- `allowAll` uses a 0666 socket with no authentication.

The live default rejection was `Access denied - only processes started inside cmux can connect`.
The live password challenge was `Authentication required - send auth <password> first`.
The app configuration writer did not retain a hand-added socket password, which is why the operator guide requires Settings and a local Firstmate password source.

Current active CLI findings:

| Guarantee | Command shape | Result |
| --- | --- | --- |
| Create | `new-workspace --name <title> --cwd <dir> --focus false --id-format uuids` | Created one workspace with one surface without focusing it. |
| Fresh readiness | `list-panes --workspace <id> --json --id-format uuids` | Found a brand-new surface before content existed. |
| Fresh read counterexample | `read-screen` before any write | Returned `internal_error: Failed to read terminal text`. |
| Literal send | `send --workspace <id> --surface <id> -- <text>` | Left text unsubmitted. |
| Keys | `send-key ... enter|escape|ctrl-c` | All shared key operations worked. |
| Nested cwd | `current_directory` plus foreground subshell | Structured cwd froze; the marker-delimited `pwd` probe found the live cwd. |
| Last surface | `close-surface` on the only surface | Refused with `invalid_state: Cannot close the last surface`. |
| Last workspace | `close-workspace` on the only workspace in a window | Printed success but left the workspace present. |

The last-workspace workaround was reverified on 2026-07-10 in Automation mode.
After creating one unfocused unnamed sibling in the same window, `close-workspace` removed the exact task workspace and left only cmux's default sibling.
A selected non-last workspace closed directly, proving that window cardinality rather than selection is the trigger.

Source inspection confirmed each workspace constructor creates a new UUID with no restored-id input.
Recovery therefore remains title-based.
The bundled Claude wrapper was observed stripping `CMUX_*` variables on its failed socket-probe path while retaining the app bundle id, supporting the macOS-only bundle-id and ancestry fallbacks.

```sh
tests/fm-backend-cmux.test.sh
tests/fm-backend-cmux-smoke.test.sh
```

The real smoke proves socket access, fresh readiness, current-path probing, send and keys, bounded capture, title identity, and guarded exact cleanup.

### Claude composer confirmation

The borderless Claude composer confirmation was verified on 2026-08-09 with cmux 0.64.22 build 102 and Claude Code 2.1.226 on macOS aarch64.
An isolated real Claude worker rendered a bare `❯` plus U+00A0 row between horizontal rules.
The cmux classifier returned `empty`, and one `fm-send.sh --resolve-key <key> ALBATROSS` command appended the matching `resolved` event before the worker reported completion.
The terminal capture contained exactly one submitted `❯ ALBATROSS` row.
Refresh this harness-dependent proof with an isolated cmux Claude worker before accepting a Claude or cmux upgrade:

```sh
FM_CMUX_CLAUDE_COMPOSER_LIVE=1 bin/fm-test-run.sh tests/fm-cmux-claude-composer-live-e2e.test.sh
```

The portable classifier regression is `tests/fm-backend-cmux.test.sh`.

## Codex App host tools

A reusable Desktop host-tool smoke ran on 2026-07-06 against Codex Desktop bundle version 26.623.101652, build 4674, bundle id `com.openai.codex`.
Local paths and task-specific ids are intentionally not retained here.

The host-tool sequence was:

1. list a saved project;
2. create a Desktop-owned worktree thread;
3. recover and read the thread while active and after completion;
4. verify the thread appended a Firstmate status line and wrote its report;
5. send a follow-up to the same thread;
6. read the completed follow-up;
7. archive the exact thread;
8. read the archived transcript with state `notLoaded`.

Observed guarantee: a Desktop-owned thread can write Firstmate lifecycle files when the prompt provides an authorized absolute path, and create, send, read, and archive work at the Desktop host-tool layer.
The missing guarantee remains a supported shell-callable bridge that lets Firstmate perform those operations against the same visible Desktop endpoint.
App-server partial methods and raw socket experiments do not satisfy that bridge contract.

## Cursor Agent CLI

Cursor runs crewmate, scout, secondmate, and primary work; [`supervision.md`](supervision.md#cursor-primary-park-2026-08-13) owns the primary evidence.
The evidence below was produced on 2026-08-11 against the installed signed CLI on macOS 26.5.2 arm64 with tmux 3.6a, running as `kunchenguid`, and extended on 2026-08-13 with the tmux composer verdict below.

- Binary: `~/.local/bin/cursor-agent`, canonicalizing into `~/.local/share/cursor-agent/versions/2026.08.11-e8db854/cursor-agent`.
- Version: `cursor-agent --version` reported `2026.08.11-e8db854`, and `cursor-agent status` reported a logged-in account.
- Both installed names, `cursor-agent` and the legacy alias `agent`, resolve into that same versioned install tree.

Resolution prints the STABLE launcher rather than the canonical target, because the canonical path carries a version the CLI replaces on its own auto-update.

### Process identity

`#{pane_current_command}` and `ps -o comm=` disagree for cursor, which is why identity reads both:

| Source | Observed value |
| --- | --- |
| `#{pane_current_command}` | `node` |
| `ps -o comm=` | `/Users/<user>/.local/bin/cursor-agent` |
| child argv | `.../bin/cursor-agent --use-system-ca .../versions/2026.08.11-e8db854/index.js --trust --yolo` |

`node` matches no harness name pattern, so a cursor pane is identified from Cursor's own name or install tree in the path or argv[0].
An unrelated `node` or `agent` matches neither and classifies `other`, which the liveness callers fold into `ambiguous` rather than `dead`.
A live cursor pane returned `alive`; a plain shell pane in the same run returned `dead`.

### Environment markers and detection ordering

Read from the live agent process and from a tool subprocess it spawned:

| Marker | Where observed |
| --- | --- |
| `CURSOR_INVOKED_AS=cursor-agent` | the agent process itself, and its children |
| `CURSOR_AGENT=1` | child/tool processes only |
| `CURSOR_CONVERSATION_ID=<uuid>` | child/tool processes |
| `AGENT_TRANSCRIPTS=<projects-root>/<slug>/agent-transcripts` | child/tool processes |

Cursor does not clear an inherited `CLAUDECODE`, so ordering decides the verdict.
With both markers set, `bin/fm-harness.sh` reports `cursor`; with `CLAUDECODE` alone it still reports `claude`.

### Composer

Cursor's composer is a BARE row whose prompt glyph is `→` (U+2192); there is no border.
Its idle placeholder is `Plan, search, build anything` in a fresh session and `Add a follow-up` after a completed turn.

The styled capture of an idle composer row was:

```
ESC[48;2;21;21;21m ESC[2m→ ESC[0;7mESC[48;2;21;21;21mPESC[0;2mESC[48;2;21;21;21mlan, search, build anythingESC[0m
```

The glyph and the placeholder tail are dim (SGR 2), but the cell under the terminal cursor is reverse video (SGR 0;7).
Reverse video is neither dim nor a dark foreground, so ghost stripping leaves a lone `P` and an idle composer read `pending` before the fix.
After teaching the shared classifier the glyph, both placeholders, and the plain-row remnant rule, the same captures read `empty` on the styled cursorless backends, while real typed text - including text typed to exactly match the placeholder - still read `pending`.
An unstyled capture has no ghost-strip proof and correctly stays `unknown`.

#### tmux composer verdict, corrected 2026-08-13

The 2026-08-11 record that a Cursor pane's tmux composer verdict is `unknown` in every state described the cursor-ANCHORED read, which remains true: `#{cursor_y}` was 25 with `#{cursor_flag}` 0 on an idle pane, pointing below the footer, so tmux's cursor row is not a composer locator for Cursor.
Read cursorlessly, the same live capture classifies correctly, so the composite verdict is no longer `unknown`:

```text
cursor_y=25  cursor_flag=0
with-cursor : unknown      cursorless : empty     (idle composer)
with-cursor : unknown      cursorless : pending   (real typed text, not submitted)
with-cursor : unknown      cursorless : unknown   (agent exited to a shell)
```

`bin/fm-tmux-lib.sh` therefore reclassifies cursorlessly only when the pane's foreground process group is provably Cursor, so every other harness keeps the strict blank-cursor-row posture.
That supplies the genuine composer-empty proof required for away-mode escalation delivery.
A live injection through `bin/fm-supervise-daemon.sh`'s own `inject_msg` into a real Cursor pane returned 0 and the pane processed the typed `FIRSTMATE_OP: v1 away-supervisor:` escalation.

`tests/fm-tmux-agent-liveness.test.sh` pins this with real processes and no Cursor installed: it asserts the cursor-anchored source is blind, that the composite still reads `empty` idle and `pending` with typed text, that an identical screen stays `unknown` when the pane is not Cursor, and that a stale Cursor screen over a dead shell never reads `empty`.

### Busy state

Cursor writes a per-conversation transcript at `<projects-root>/<workspace-slug>/agent-transcripts/<conversation-id>/<conversation-id>.jsonl`.
Each turn is bracketed by a `role:user` open and a typed `{"type":"turn_ended","status":...}` close.
Observed closes: `success` for a completed turn, and `aborted` with `"error":"User aborted/interrupted manually."` after a single Escape.

The trailing close landed 0 seconds after the pane's busy footer cleared on a normal turn.
The transcript does NOT accumulate one close per turn, so a count of closes is not a progress signal; only the trailing record is.
After an interrupt the aborted close was observed within seconds in some runs and not within twenty seconds in others, so `bin/fm-control-lib.sh` deliberately claims no cancellation acknowledgement for cursor.

Binding never reconstructs cursor's workspace-slug directory name, which collapses path separators.
Cursor records the exact absolute workspace path in each project directory's `.workspace-trusted`, and the binding matches on that value.

### Rendered busy token, delivery only

Mid-turn the pane showed a braille spinner plus a verb, and `ctrl+c to stop` on the composer row; both the verb line and that token were absent the instant the turn ended.
The same version rendered `Working` in one turn and `Running` in the next, so the TOKEN is matched and the verb is not.
This row is a delivery guard for submit acknowledgement only; recorded worker state comes from the transcript fold.

### Launch, lifecycle, and skills

| Fact | Observed |
| --- | --- |
| Workspace trust | `--trust` suppressed the prompt; `--yolo` alone did NOT, and the prompt blocks a fresh worktree |
| Autonomy | `--yolo` (alias of `--force`); the footer renders `Run Everything` |
| Worktree | `-w/--worktree` allocates a SECOND worktree under `~/.cursor/worktrees` and is never passed |
| Effort | no effort flag exists; requested effort stays in task metadata |
| Interrupt | single Escape; the pane showed `Cancelled` and the composer returned to its placeholder, so no clear key is needed |
| Exit | `/exit` |
| Skill invocation | `/<skill>`; cursor discovers firstmate's user-level skills, and `/no-mistakes` autocompleted with firstmate's own description and invoked the skill |
| Slash popup | real: the first Enter closes the popup and a SECOND Enter submits, the same hazard as grok, covered by the submit core's retried Enter |

### End-to-end

A throwaway scout was spawned through `bin/fm-spawn.sh --scout --backend tmux` on a real cursor worker and driven to completion:

1. the launch delivered its brief positionally and the agent executed it;
2. `state/<id>.cursor-session` was written with the task worktree;
3. the transcript fold read `busy` mid-turn and `idle` after it;
4. `bin/fm-send.sh` delivered a steer and exited 0;
5. `bin/fm-control.sh <id> interrupt` cancelled a running turn;
6. `bin/fm-control.sh <id> exit` stopped the agent;
7. `bin/fm-teardown.sh` refused until the scout's report and decision gate were satisfied, then removed the session record.

### Herdr backend

The tmux run above is the reference; this section is the separate Herdr proof, produced on 2026-08-12 against Herdr 0.8.0 (client and server, protocol 19) and the same signed `cursor-agent` 2026.08.11-e8db854 on macOS 26.5.2 arm64.
Every step ran inside an isolated `fm-lab-` session provisioned by `bin/fm-herdr-lab.sh`, launched from a neutral parent outside any Herdr pane, with the live default session's pane count checked before, during, and after; it stayed at 7 throughout.

**Herdr's native agent state is unusable for Cursor.**
A 60-sample probe of `agent get` across a full turn reported `agent_status=blocked` in every state - idle, mid-turn, and after.
The submit path's idle baseline is therefore structurally unreachable for Cursor, and every send falls into the composer branch.

| Pane state | Composer verdict | Rendered footer |
| --- | --- | --- |
| Idle | `empty` | no busy token |
| Text typed, not submitted | `pending` | no busy token |
| Mid-turn | `pending` (placeholder plus `ctrl+c to stop` on one row) | `ctrl+c to stop` |

Herdr draws the composer's rules with the half-block glyphs U+2584 and U+2580 rather than the box-drawing family.
Before those were taught to the shared edge detector, a bare composer's wrap region ran through its own closing rule and swallowed the model and path footer, so an idle pane read `pending`.
Measured as an A/B on the same live pane, the pre-fix classifier returned `pending` and the current one returned `empty`.

The idle fix alone did not confirm delivery, because the composer branch reads the mid-turn row instead.
With the rendered-footer transition in place, `bin/fm-send.sh` exited 0 and the steer executed in the pane; the same send previously exited 1 with `delivery unconfirmed; verdict=pending` on a message that had actually landed.

The rest of the lifecycle was driven end to end on that worker:

1. `bin/fm-spawn.sh --scout --backend herdr` placed the worker and it executed its brief;
2. the transcript fold read `busy` mid-turn and `idle` after, unchanged from tmux, so the recorded worker state is backend-agnostic;
3. `bin/fm-control.sh <id> interrupt` reported `cancel=unconfirmed` by design and the pane showed `Cancelled`, with the footer and the fold both returning to idle;
4. `bin/fm-control.sh <id> exit` stopped the agent through the slash popup and the pane returned to its shell;
5. `bin/fm-teardown.sh` refused until the scout's report and decision gate were satisfied, then removed the session record and returned the worktree.

Other harnesses on Herdr are unaffected by the edge-detector change.
All seven live panes of the running default session - one Pi, four Claude, two plain shells - classified identically under the pre-fix and current classifiers.

**Delivery confirmation is verified on tmux and Herdr only.**
Zellij, cmux, and Orca share a submit core that never consults the busy footer, so a Cursor steer there lands but `fm-send` reports delivery unconfirmed and exits non-zero.
Teaching that shared core the same transition is deliberately separate work, because it changes the submit path for every harness on those three backends and needs its own live validation on each.

The portable regression is `tests/fm-cursor-harness.test.sh`, the composer captures are pinned in `tests/fm-composer-lib.test.sh`, and the Herdr submit and footer behavior is pinned in `tests/fm-backend-herdr.test.sh`.
Refresh this harness-dependent proof before accepting a cursor upgrade:

```sh
FM_HARNESS_LIVENESS_DRIFT=1 bin/fm-test-run.sh tests/fm-harness-liveness-drift-live-e2e.test.sh
```
