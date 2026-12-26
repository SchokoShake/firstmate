# tmux runtime backend

tmux is Firstmate's verified reference runtime backend and the fully supported baseline for secondmate homes.
[`configuration.md`](configuration.md#runtime-backend-configbackend--fm_backend) owns shared backend selection and metadata semantics.

## Setup

Install tmux 3.2 or newer with `brew install tmux` or your platform package manager.
The universal harness and toolchain requirements are in [`configuration.md`](configuration.md#toolchain).

tmux is the hard default when no explicit setting or runtime auto-detection selects another backend.
Select it explicitly with local `config/backend` containing `tmux`, with `FM_BACKEND=tmux` for one launch, or by asking Firstmate to use tmux.
An explicit selection is also the opt-out from Herdr or cmux runtime auto-detection.

No provisioning is required before the first task.

## Watching the crew

For the best visible experience, launch the primary harness inside a tmux session:

```sh
tmux new -s firstmate
```

Crew tasks become windows in that session.
`tmux display-message -p '#S'` prints its name.
If the primary harness runs outside tmux, Firstmate creates or reuses a detached session named `firstmate`:

```sh
tmux attach -t firstmate
```

Each task window is named `fm-<id>`.

```sh
tmux list-windows -t <session-name>
tmux select-window -t <session-name>:fm-<id>
```

Typing into an attached task window is authoritative direct intervention.
Routine supervision does not require attachment: `bin/fm-peek.sh <id>` captures a bounded tail and `FM_HOME=<home> bin/fm-send.sh <id> '<text>'` steers the recorded endpoint.

Verify setup by spawning a small task and confirming its `fm-<id>` window appears in the selected session.

## Current behavior and safety

### Agent liveness probe

A target-existence check proves only that the pane exists.
The deeper tmux agent-liveness probe first verifies exact window membership, then reads process names to distinguish a running harness from a bare idle shell.
It classifies recognized Claude, Codex, OpenCode, Pi, pi-signed, Grok, Kimi, Cursor, and Muse process identities as `alive`, common shells as `dead`, an authoritatively absent window as `missing`, unreadable state as `unreadable`, and every other process as `ambiguous`.
Only `dead` and `missing` authorize recovery because a false dead result could launch a duplicate agent.

For positive attribution, the probe combines two independent name sources rather than making either one load-bearing.
`#{pane_current_command}` and the pane tty foreground process group's kernel `comm` values expose different name fields, and which one retains executable identity is platform-dependent.
The foreground probe also reads argv[0] so an exact harness install-path component can carry the verdict when the other fields expose a rewritten process name.
Either source naming a verified harness is enough for `alive`, because a false `dead` is the one verdict that can start a duplicate agent on a live worktree, while a readable foreground process group settles the negative verdicts.

Scoping the second source to the foreground process group rather than to the pane's descendants is deliberate: a harness-named process left running in the background of an otherwise idle pane must not read as an agent.
The same scoping covers multi-process launchers without a special case, so the Pi Launcher path is attributed through its `pi-signed` wrapper and `pi` engine even though its title is the exact foreground command `pi-launcher`.
Direct executable identities `pi`, `pi-signed`, and `Pi` remain accepted exactly, and similar or prefixed process names are not accepted through those exact Pi-family entries.
Muse is likewise anchored to the exact `muse` launcher identity or the installed `muse-bin-<version>` prefix, so unrelated names such as `musescore` and `amuse` remain ambiguous.
Cursor is identified from its exact `cursor-agent` identity or versioned install tree in the foreground process path or structured argv[0]; a bare `node` or unrelated `agent` remains ambiguous.

The CI-enforced portable regression and opt-in real-harness drift guard follow the split owned by `.agents/skills/firstmate-coding-guidelines/SKILL.md`.
Run the real-harness guard after any harness upgrade and before trusting refreshed evidence.

### Restart recovery

A machine restart, or a killed tmux server, ends every task window and every agent in it, while each worker's local copy stays exactly as it was.
The next locked session start notices the new boot and lists the workers that stopped, with the one command that brings them back, and nothing brings them back on its own.
That command, `bin/fm-control.sh revive`, reopens each gone window under its recorded session and window name with its shell in the recorded worktree, and resumes the worker's own conversation where its harness allows it; tmux is the only backend that can reopen a gone endpoint.
[`agent-control.md`](agent-control.md#revive-after-a-stop) owns the verb.

### Worker environment

Every task window Firstmate creates or reopens, for a crewmate, scout, or secondmate, starts its shell with the `HOME` of the Firstmate process that launched it, whatever the tmux server's or the reused session's environment says.
Without that, a Firstmate running with a different `HOME` from its tmux server, for example inside the captain's own session, would start workers that miss the tools signed in under its own `HOME`.
tmux itself already gives a new window the `PATH` of the command that creates it, so only `HOME` is forwarded, and `fm_backend_tmux_endpoint_env` in `bin/backends/tmux.sh` names it.
Firstmate never changes tmux's global environment or that of a session it did not create.

### Composer, busy state, and delivery

Agent liveness and composer safety are separate checks.
The tmux reader is a thin adapter over the fleet-wide classifier in `bin/fm-composer-lib.sh`: it contributes one styled full-pane capture, the `#{cursor_y}` cursor row, and foreground-process identity probes, and the shape containing the cursor - a complete bordered box (titled bottom borders tolerated), a bare agent-glyph row with its wrapped input, opencode's left bar, or Pi's identity-corroborated separator pair - normally decides the verdict.
Real text in an identified shape is pending, while only positively proven emptiness reads empty.
A blank or otherwise unidentified cursor row is `unknown` and every consumer defers, except that a foreground process proven to be Cursor is re-read cursorlessly because Cursor parks its terminal cursor below its footer.
That identity-gated exception preserves the strict container-proof rule for every other pane, so a modal dialog, a dead shell between stale rules, or a mid-redraw pane is never an injection target.
The shared classifier accepts a shell glyph as an empty agent composer only inside a bordered container.
A bare shell prompt is `unknown`, so away-mode escalation is never injected into a dead shell.

Busy state is not read from rendered text on this backend.
A task's busy, idle, unknown, or dead verdict comes from the semantic busy-state contract owned by `bin/fm-busy-lib.sh`; [architecture](architecture.md#busy-state-is-semantic-per-adapter) owns its boundaries.
The one remaining rendered-tail reader is Grok's isolated fallback inside that contract, which can only classify a Grok task.
The submit acknowledgement and away-mode supervisor-pane busy guard below still consult rendered output, but only to decide whether input can be delivered, never to decide recorded task state.
The supervisor guard selects only the detected primary harness's signature rather than a global union of vendor patterns.

`bin/fm-tmux-lib.sh` owns exact type-and-submit mechanics.
It types a message once and retries Enter only until the composer clears.
Only a proven empty composer is a positive delivery acknowledgement.
Text left in established structure remains `pending`, text in ambiguous structure remains unproven, and unreadable or unsafe state remains unknown.
`fm-send.sh` reports every unconfirmed verdict as a failure instead of retyping or assuming delivery.

OpenCode 1.18.4 has one busy-queue exception.
While OpenCode is mid-turn, Enter queues the message but leaves its text visible until the turn completes.
After the normal retry budget, only structurally proven pending text in a provably busy pane is accepted as queued, while an idle pane remains `pending` as a genuine swallowed Enter.
Ambiguous pending text never receives the busy-queue conversion.
A second, baseline-gated conversion covers harnesses whose mid-turn screen the classifier cannot identify (Pi replaces its separated composer while working): when and only when the pane was idle before the text was typed, an idle-to-busy transition across the submit's own Enter confirms delivery, the same turn-started signal Herdr reads natively.
Without that baseline, an `unknown` verdict is preserved untouched, so a busy-looking pane can never convert an unread composer into a confirmation.
`tests/fm-tmux-submit-busy.test.sh` covers busy and idle panes with proven, ambiguous, and cleared composers.

## Agent-view pilot

A home that opts in through `config/agent-view-workers` ([configuration.md](configuration.md#agent-view-pilot-configagent-view-workers) owns the switch) runs each new Claude Code crewmate or scout as a Claude Code background session named `fm-<id>`.
Claude Code's own background service hosts that session, so it appears as a row in Claude Code's agent view (`claude agents`) next to the captain's other sessions.
The worker's window runs `claude attach <id>`, a viewer of the session, and Firstmate supervises and steers the worker through that viewer as it does any other window.
The task record keeps the session id as `agent_view_id=`.

A pilot worker differs from an ordinary Claude Code worker in five ways:

- Its environment - the Go build temp directory, the trace carrier, prompt suggestions off, and a pilot marker naming the task - rides the session's own settings, because the background service rather than the window's shell starts the session, and the settings survive a stop and resume.
  Its Claude Code hooks act only when that environment names the task, because the agent view and every viewer fire session hooks of their own.
- Exit stops the session with `claude stop <id>`, which keeps the conversation resumable and returns the window to its shell.
- Liveness, and the proof that no agent still owns the task's local copy, come from `claude agents --json --all` by session id, so a running session reads alive with no viewer attached and a stopped one reads dead whatever its window shows.
- Every path that types into the window first proves the viewer is showing this worker's own session, and refuses otherwise, because Enter in the agent view starts a new session in the worker's local copy.
  The proof needs two independent signals: the window's foreground job is `claude attach <id>`, and its screen shows the composer border titled `fm-<id>` without the agent view's footer.
  Keys other than Escape, Enter, Up, Down, Tab, and a single digit are refused, and so are the `/exit`, `/quit`, `/bg`, and `/background` commands, because each can take the viewer off the session.
- Cleanup stops and removes the session with `claude stop` and `claude rm` after its landed-work checks pass, so the agent view lists only live work, and it refuses, even with `--force`, while it cannot prove the session gone.
  [agent-control.md](agent-control.md) owns how interrupt, exit, relaunch, and revive behave for a pilot worker, including relaunch and revive resuming the real conversation.

In a viewer, the left arrow on an empty prompt, `/exit`, and a double Ctrl+C each turn the viewer into the agent view in place while the session keeps running.
From the agent view, Escape returns to the shell, and Ctrl+Z suspends a viewer.
`claude stop` from anywhere ends an attached viewer, which then prints how to resume the session.
Firstmate never sends those inputs, its typing guard refuses whenever the window does not show the session, and `bin/fm-control.sh <id> relaunch` re-attaches a detached window without touching the session.
A question the worker raises in the agent view is answered through the viewer like any other worker message.
A reply the captain types into the agent view reaches the session directly and is reconciled like any other direct intervention.

Requirements and limits:

- Pilot launches need `claude` and `jq` on Firstmate's PATH and a Claude Code release with background sessions.
- `CLAUDE_CODE_DISABLE_AGENT_VIEW=1` in the tmux server's environment disables background sessions and viewers, so pilot launches fail while it is set.
- A background session refuses a workspace Claude Code does not trust, and shows no trust dialog; a linked worktree of a trusted repository is trusted.
- Every session-list read starts a short Claude Code process, about 0.4 seconds each.
- Each pilot worker turn adds one small summary request to the captain's usage, made by the agent view.
- The agent view is a research preview, so rerun the live guard below after every Claude Code update.
- Secondmates and workers on a named Claude subscription are never piloted.
- A pilot worker runs without the worker memory cap; [configuration.md](configuration.md#worker-memory-cap-configworker-memory-max) owns why.

## Limits and regression entry points

- tmux is the reference path and supports secondmate homes.
- The OpenCode busy-queue exception is tmux-specific; Herdr retains its separately documented gap.

```sh
tests/fm-backend-tmux-smoke.test.sh
tests/fm-tmux-agent-liveness.test.sh
tests/fm-harness-liveness-drift-live-e2e.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-kimi-harness.test.sh
tests/fm-cursor-harness.test.sh
tests/fm-muse-harness.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-bootstrap.test.sh
tests/fm-agent-view-pilot.test.sh
FM_AGENT_VIEW_PILOT_LIVE=1 tests/fm-agent-view-pilot-live-e2e.test.sh
tests/fm-restart-recovery.test.sh
FM_RESTART_RECOVERY_LIVE=1 tests/fm-restart-recovery-live-e2e.test.sh
```

[`verification/runtime-backends.md`](verification/runtime-backends.md#tmux) records the active foreground-process and submit evidence.
Its [agent-view pilot record](verification/runtime-backends.md#agent-view-pilot) holds the dated Claude Code evidence for the pilot, and its [restart recovery record](verification/runtime-backends.md#restart-recovery) the evidence for bringing workers back after a restart.
