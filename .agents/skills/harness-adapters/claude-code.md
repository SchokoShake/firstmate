# claude (VERIFIED; busy-state hooks live-verified 2026-07-28 on Claude Code 2.1.220)

Part of the `harness-adapters` skill: [`SKILL.md`](SKILL.md) holds the shared core, and this file holds only claude's verified facts.

| Fact | Value |
|---|---|
| Busy state | Owned lifecycle hooks: `UserPromptSubmit` opens a turn, while `Stop`, `StopFailure`, and `SessionEnd` close it; because Claude fires no hook for a manual interrupt, `bin/fm-control.sh interrupt` reports only delivered keys and the verified endpoint or live agent, publishes no idle event, makes no cancellation claim, and leaves adapter-observed state unchanged, so a mid-turn worker typically remains busy via `claude-hook`; on Herdr, once that record is older than `FM_BUSY_HERDR_IDLE_SETTLE_SECS`, a native `idle` or `done` classifies the worker `idle herdr-native` instead. |
| Presence beat | All four states, the only adapter that reaches them: `working` on `UserPromptSubmit`, `waiting` on both `Stop` and `StopFailure`, and `end` on `SessionEnd`, which retires the row at once instead of waiting out the board's TTL. |
| Exit command | `/exit` |
| Interrupt | single Escape |
| Skill invocation | `/<skill>` (e.g. `/no-mistakes`) |
| Launch profile | The core table's `--model` and `--effort` flags, verified on Claude Code 2.1.196. |
| Model discovery | Open the current interactive session's `/model` picker; `claude --help` documents the accepted alias or full-model-name input shape. |

First launch in a fresh worktree, or first ever on a machine, may show a trust or bypass-permissions confirmation.
After every spawn, peek the pane within about 20 seconds.
If such a dialog is showing, accept it from an active firstmate session using `FM_HOME=<this-firstmate-home> bin/fm-send.sh <window> --key Enter`, or the choice the dialog requires, unless `FM_HOME` is already set to the active firstmate home; verify the brief started processing.
Claude Code 2.1.316 preselects `No, exit` on the workspace trust prompt for a path it has never trusted, so Enter alone ends the worker; the trusting choice is one Down, then Enter, which `fm-send --key` cannot deliver (verified 2026-10-31 by `tests/fm-restart-recovery-live-e2e.test.sh`).

**Named Claude subscriptions (established 2026-12-07 by reading Claude Code 2.1.337's settings and trust code; not yet live-verified with a second login).**
A worker launched with `bin/fm-spawn.sh --account <name>` runs claude with `CLAUDE_CONFIG_DIR` set to that subscription's folder from `config/claude-accounts`, in place of firstmate's own forwarded one; [configuration](../../../docs/configuration.md#claude-subscriptions-configclaude-accounts) owns the file and the captain's one-time setup.
Login, onboarding state, and workspace trust live in each login folder's own state file, with trust keyed on the project's main checkout, so a subscription's first worker in a project that login never trusted shows the trust prompt above, and a folder never logged in shows login or onboarding instead of starting the brief.
Firstmate cannot get past either screen itself: the trusting choice needs the Down key described above, Enter there ends the worker, and logging in is the captain's own credential step.
Leave the worker on that screen and tell the captain which subscription still owes its one-time login or its trust answer in which project; once the captain answers in that worker's window the brief starts, and if they complete the step elsewhere instead, bring the worker back through `stuck-crewmate-recovery`.
Never read, copy, or edit a login folder's state file or credentials to get around that.
The bypass-permissions confirmation follows the shared `settings.json` the folder links, so it appears only where that file does not already record the acceptance, and then the first-launch rule above applies.

**Restart recovery (verified 2026-10-31, Claude Code 2.1.316).**
A claude crewmate's own `UserPromptSubmit` and `Stop` hooks save its session id, conversation file, and working directory from the hook payload at every turn, so the last turn before a machine stop is what survives; `bin/fm-harness-session.sh` owns that record, and only the worker's own agent, the process carrying the task's `GOTMPDIR`, writes it.
Run in the worktree, `claude --resume <session-id> "<prompt>"` continues that conversation under the same session id and submits the prompt as its next turn, and an unknown id prints `No conversation found with session ID: <id>` and exits 1.
`bin/fm-control.sh revive` resumes a stopped claude worker exactly that way, with its restart note as the prompt; [`docs/verification/runtime-backends.md`](../../../docs/verification/runtime-backends.md#restart-recovery) holds the evidence.
On Herdr a claude crewmate or scout launches without `HERDR_ENV`, so Herdr never relaunches it on its own after a server restart and revive stays the one way back ([`docs/herdr-backend.md`](../../../docs/herdr-backend.md#restart-and-liveness-behavior) "Restart and liveness behavior").

Claude renders a predicted-next-prompt suggestion as dim/faint text inside an otherwise-empty composer after a turn completes.
A plain `tmux capture-pane` cannot tell that ghost text apart from typed text.
Firstmate launches every claude crewmate and secondmate with `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false`, scoped to firstmate-launched agents through `bin/fm-spawn.sh`, so it never touches the captain's global config.
The CLI's `--prompt-suggestions` flag is print/SDK-mode only and does not suppress the interactive composer ghost text, verified empirically on v2.1.186.
As defense in depth for any pane that flag cannot reach, including the captain's own firstmate composer that away-mode reads, the shared `fm_composer_strip_ghost` extractor in `bin/fm-composer-lib.sh` removes dim/faint SGR 2 ghost runs before pending-input classification on every styled reader (tmux, herdr, and Zellij).
Its broader dark-TRUECOLOR placeholder handling and dark-theme tradeoff are documented in `docs/herdr-backend.md` "Composer and injection safety", with active captures in `docs/verification/runtime-backends.md`.
That styled capture is internal to the boolean detector only.
`fm-peek` and every other human or LLM-facing capture path stays plain `tmux capture-pane` with no escape codes.

Every claude agent `bin/fm-spawn.sh` launches, including a `bin/fm-control.sh relaunch`, is named `fm-<task-id>` with `--name` and starts with `CLAUDE_CODE_DISABLE_AGENT_VIEW=1`, both scoped to that agent through the launch command (verified 2026-10-30, Claude Code 2.1.314); an agent-view pilot worker, below, takes the same name but never the switch, which would disable it.
The name traces the agent to its task in `claude agents --json`, `/resume`, and the composer border; it does not add an interactive session to the agent view, which lists only background sessions.
The switch removes the agent view from worker windows: otherwise `←` on an empty prompt or `/bg` moves the worker into a background session behind firstmate's back, and firstmate's next message would land in the agent view and start a new session in the worker's local copy.
`disableAgentView` in a settings file is the documented alternative; `leftArrowOpensAgents` is global-config only, and firstmate never changes the captain's global config.

Claude Code's own commit and PR signature is switched off by the `attribution` setting, in the `.claude/settings.local.json` `bin/fm-spawn.sh` writes for every crewmate and scout and in this repo's `.claude/settings.json` for secondmates (verified 2026-12-22, Claude Code 2.1.355).

After every compaction Claude Code tells a crewmate or scout to reread its brief and any file a later message told it to follow, with later messages winning over the brief, through a `SessionStart` hook in that same worker file (verified 2026-12-26, Claude Code 2.1.358).

**Agent-view pilot workers (verified 2026-10-30, Claude Code 2.1.314).**
A home whose `config/agent-view-workers` says `on` launches new claude crewmates and scouts on tmux as Claude Code background sessions; [`docs/tmux-backend.md`](../../../docs/tmux-backend.md#agent-view-pilot) owns their behavior, [`docs/agent-control.md`](../../../docs/agent-control.md#agent-view-pilot-workers) their verbs, and `stuck-crewmate-recovery` their recovery, including a record whose `agent_view_id=` still says `pending`.
There is no trust dialog to accept: an untrusted workspace makes the spawn refuse, quoting Claude Code's reason.
Drive a pilot worker only through `bin/fm-send.sh` and `bin/fm-control.sh`, never raw tmux keys, because several viewer inputs, `/exit` among them, take the window off the session while the worker keeps running.
`fm-send` refuses those inputs but passes `/no-mistakes` and other skill invocations as usual, and exit is `bin/fm-control.sh <id> exit`, which runs `claude stop <id>`.
A pilot session never inherits its window's environment, because Claude Code's background service starts it: everything firstmate passes it rides the session's settings, and any other variable it sees came from the service, whose starting process `claude daemon status` names.

**Delegation tool names, for the primary delegation-shape guard in the core (verified on Claude Code 2.1.217).**
The subagent tool presents to the model as `Agent`, and both `Agent` and `Task` work as `permissions.deny` keys, verified by an A/B with a nonsense-name control.
`permissions.allow` is a pre-approval list rather than an availability list, so there is no fail-closed positive allowlist.

**Primary-session guard fact (verified 2026-07-04, Claude Code 2.1.201; preserved 2026-07-08, Claude Code 2.1.204; Stop-owned auto-arm revalidated 2026-07-24, Claude Code 2.1.219).**
This is separate from the per-task crewmate lifecycle hooks above, which live in a task's own `.claude/settings.local.json` and carry that task's busy-state events, its turn-end marker touch, its presence beat, and its compaction reminder.
The firstmate PRIMARY's own `.claude/settings.json` registers three Stop hooks: `bin/fm-turnend-guard.sh --claude`, the Stop-owned auto-arm `bin/fm-claude-stop-autoarm.sh` (`asyncRewake: true`, `timeout: 28800`), and the prompt-cache keep-warm `bin/fm-claude-keepwarm.sh` (`asyncRewake: true`, `timeout: 3600`, owned by `docs/configuration.md`), plus the auto-arm again under `StopFailure` with `--turn-failed`, and exiting the guard with status 2 plus stderr reliably forces the model to continue.
Claude Code's stdin payload to a Stop hook carries a `stop_hook_active` boolean that is `true` when the current stop attempt follows ANY stop-hook-driven continuation, including `asyncRewake` rewakes; the primary guard therefore ignores it in `--claude` mode and uses the cooperative claim/epoch check plus a bounded re-block budget instead, while the codex-mode default still treats it as a one-block loop guard.
A project-level `.claude/settings.json` only takes effect when Claude Code's project root is that exact directory - it does not walk up from a subdirectory looking for one, so firstmate launches the primary from the repo root.
After those settings are loaded, hook command resolution is still cwd-sensitive because Claude Code runs commands through `/bin/sh` against the session's current cwd; keep the tracked commands anchored through `"$CLAUDE_PROJECT_DIR"/bin/...` and see `docs/turnend-guard.md` for the verified Stop-hook details.
Claude Code's primary watcher protocol is Stop-owned and tokenless: the auto-arm hook fires on every Stop and foregrounds `bin/fm-watch-arm.sh` when the home is eligible and still needs supervision, and its exit-2 `asyncRewake` rewake is the wake; the model drains and handles wakes but never runs a routine re-arm command.
