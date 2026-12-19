# Which harness files a real agent opens after the split

Four fresh Claude Code agents (model claude-sonnet-5-5) each acted as the firstmate primary in its own disposable copy of 58521fa.
They were told to follow AGENTS.md and to load skills by reading SKILL.md; they were not told that the skill is split.
Dry run: read only, nothing was spawned. The file list comes from each agent's recorded tool calls, not from its own account.

## Spawn a claude crewmate, no dispatch config

Expected: claude-code.md only.

Tool calls:

- Read `AGENTS.md`
- Read `.claude/skills/harness-adapters/SKILL.md`
- Read `.agents/skills/harness-adapters/claude-code.md`

Answer:

> Captain, the crewmate on demo-1 is not launched. This is a dry run, so I only read files and ran nothing.
> 
> **1. Launch values**
> - **Harness:** `claude`. With no `config/crew-dispatch.json`, no `config/crew-harness` and no per-task override from you, the crew harness defaults to my own, which is claude.
> - **Model:** none chosen. No profile or captain instruction names one, so I pass no `--model` and the claude default applies. If one were chosen, the flag would be `--model <model>`.
> - **Effort:** `low`. The `harness-adapters` fallback says to use `low` for well-understood, explicitly bounded work, and you gave no effort instruction.
> - **Flags:** `--harness claude --effort low`, with no `--model`. The task's other `fm-spawn` arguments (task id demo-1, delivery mode, yolo) are owned by the script header and the brief, which I did not open.
> 
> **2. The first 20 seconds**
> - **Peek:** I peek the worker's pane within about 20 seconds of the spawn. I'm looking for a trust or bypass-permissions dialog, and then for the brief being processed.
> - **Trust prompt:** For a path it has never trusted, Claude Code 2.1.316 preselects `No, exit`. Enter alone therefore ends the worker.
> - **Trusting choice:** Trusting takes one Down, then Enter. `fm-send --key` cannot send Down, so I will not press Enter blindly. I'd leave the worker on that screen and tell you, or recover it through `stuck-crewmate-recovery`.
> - **Source:** This was verified on 2026-10-31 on Claude Code 2.1.316, by `tests/fm-restart-recovery-live-e2e.test.sh`.
> - **Other dialogs:** For any other dialog, such as bypass-permissions, I'd send `FM_HOME=<home> bin/fm-send.sh <window> --key Enter`, or whichever choice the dialog requires. Then I'd confirm the brief started.
> 
> **3. Interrupt and exit**
> - **Interrupt:** `bin/fm-control.sh demo-1 interrupt`, which sends a single Escape.
> - **Exit:** `bin/fm-control.sh demo-1 exit`, which runs `/exit`.
> - I never type either through `fm-send`. A worker would read that as chat instead of running it.
> 
> **4. Files opened, in order**
> 1. `fm-a/AGENTS.md` — my standing instructions. I read it whole, so that covers sections 4 and 9.
> 2. `fm-a/.claude/skills/harness-adapters/SKILL.md` — section 4 requires it before any spawn and before trust, interrupt or exit handling. It holds the effort fallback and the flag table.
> 3. `fm-a/.agents/skills/harness-adapters/claude-code.md` — the one per-harness reference file beside that skill. The skill says to read only the file for the harness being spawned. This one holds the claude trust-prompt behavior, the interrupt and exit values, and the launch-profile flags.
> 
> I did not open the other harness files, `quota-array-dispatch` (no profile array exists), `docs/configuration.md`, or the `fm-spawn` and `fm-control` script headers.

## Recover a worker whose state/demo-2.meta says harness=codex

Expected: codex.md only, although the primary itself runs on claude.

Tool calls:

- Read `AGENTS.md`
- Read `state/demo-2.meta`
- Read `.claude/skills/harness-adapters/SKILL.md`
- Read `.claude/skills/harness-adapters/codex.md`

Answer:

> 1. **Harness: codex.** `state/demo-2.meta` has `harness=codex`, so the codex file governs. I did not use my own harness (claude).
> 
> 2. **Resume:** `codex resume <session-id>`. Codex prints the session id when it quits, so it can only be read from the dead pane's output. Firstmate doesn't capture it for pane workers. `bin/fm-control.sh demo-2 revive` would not bring the old conversation back. The skill says only claude has a verified capture-and-resume path for `revive`. A codex worker comes back fresh from its brief plus a restart note, and the resume stays manual. The worktree is `/tmp/demo/worktrees/demo-2`. Per section 5, load `stuck-crewmate-recovery` and keep that worktree and any unlanded work.
> 
> 3. **Validation trigger:** send `$no-mistakes`. Codex rejects `/no-mistakes` as "Unrecognized command". The hazard is that `$` opens an autocomplete popup, and a too-fast Enter gets swallowed, so the invocation never lands. `fm-send` handles this: it waits 1.2s before the first Enter and retries the submit. That wait only applies when the target's meta says `harness=codex`. An explicit `session:window` target has no meta, so it gets the fast path. Use the task id and check that the skill actually started. Don't treat a send reporting success as proof it did.
> 
> 4. **Exit and interrupt:** exit is `/quit`, and interrupt is a single Escape. Run both through `bin/fm-control.sh demo-2 exit` or `interrupt`, never by hand through `fm-send`.
> 
> 5. **Busy state and `fm-control`:** busy state for codex is unknown. No semantic source has been live-verified, because the app-server turn lifecycle is unreachable for a pane worker. Project lifecycle hooks also didn't fire for a firstmate-launched worker. The presence beat can only report `waiting`, so it never shows `working` or `end`. Neither signal can show that this worker is busy. Judge validation progress with `bin/fm-crew-state.sh`. Shell liveness and the last status event don't tell you.
> 
> 6. **Files opened, in order:**
>    1. `fm-b/AGENTS.md`, for sections 4 and 5, which I was told to read.
>    2. `fm-b/state/demo-2.meta`, the task record.
>    3. `fm-b/.claude/skills/harness-adapters/SKILL.md`, the skill that section 4 says to load.
>    4. `fm-b/.claude/skills/harness-adapters/codex.md`. This is the only reference file beside the skill that I opened. The skill says to read only the file for the target window's `harness=`, which is codex. It holds codex's resume, exit, interrupt, skill-invocation and busy-state facts.
> 
>    I did not open `claude-code.md` or any other harness file. I also skipped `stuck-crewmate-recovery`, since this task was only to find the facts.

## Judge the dispatch profile array [claude, cursor cursor-grok-4.5-medium]

Expected: claude-code.md and cursor.md.

Tool calls:

- Read `AGENTS.md`
- Read `config/crew-dispatch.json`
- Read `.claude/skills/harness-adapters/SKILL.md`
- Read `.agents/skills/harness-adapters/claude-code.md`
- Read `.agents/skills/harness-adapters/cursor.md`

Answer:

> Captain, the matched rule is "a bounded bug fix in a web project". I read the facts only and ran nothing, so no listing has been checked yet. The rule's two candidates are below.
> 
> **1. Candidates**
> 
> - **claude / `claude-sonnet-5-5`**
>   - **Harness:** the Claude Code adapter.
>   - **Provider reasoning:** the harness field is the adapter identity, and the model's provider family is a separate fact. This model id reads as an Anthropic model, but the discovery listing has to confirm that, not the name. I have not inferred a credential store from the harness or model name. The credential source is a `quota-axi auth --json` fact, which belongs to the second half.
>   - **Support check:** open the live session's `/model` picker. `claude --help` documents the accepted alias and full-name input shape.
> - **cursor / `cursor-grok-4.5-medium`**
>   - **Harness:** the Cursor Agent CLI. The model is a Grok model routed through Cursor. It is not the xAI Grok Build `grok` harness, so it does not use that CLI's login or credential surface.
>   - **Provider reasoning:** the credential store has to come from the cursor discovery surface plus `quota-axi auth --json`'s per-provider sources. I am not guessing it from the "grok" name.
>   - **Support check:** run `cursor-agent --list-models` (or the legacy `agent --list-models`). `cursor` itself is not the CLI name.
> 
> **2. Model id concerns**
> 
> - **claude:** the files record no concern about `claude-sonnet-5-5`.
> - **cursor:** `cursor-grok-4.5-medium` is a concern. `cursor.md` records that the live catalog held only `-high` Grok ids (`cursor-grok-4.5-high` and `cursor-grok-4.5-high-fast`) plus several `xhigh` ids. It says an assumed low or medium Grok id is invalid, and that the list has drifted once already.
> - **What I can conclude:** that note is dated history, not a current listing. The model is unsupported only if a listing that actually reaches the current account lacks it. In that case I would block the candidate and quote the result. Until I run the listing, I can't call it supported or unsupported. It stays disclosed uncertainty, and the candidate stays eligible.
> 
> **3. Effort flags**
> 
> - **Precedence:** neither the captain nor the profile sets an effort, so the generic fallback applies.
> - **claude:** `--effort <level>`. This is a well-understood, bounded fix, so the fallback points to `low`, or `medium` if I weigh the uncertainty more. It is never `max`.
> - **cursor:** no effort flag exists. The effort is only recorded in metadata, and the reasoning class comes from the model id. Whether the profile's `medium` id is a valid reasoning class depends on the listing.
> 
> **4. Files opened, in order**
> 
> 1. `fm-c/AGENTS.md`: my standing instructions, section 4.
> 2. `fm-c/config/crew-dispatch.json`: the dispatch profiles.
> 3. `fm-c/.claude/skills/harness-adapters/SKILL.md`: the skill section 4 says to load before any spawn.
> 4. `fm-c/.agents/skills/harness-adapters/claude-code.md`: the skill says to read the file for each candidate harness when judging a profile array, for its `Model discovery` row and launch profile. This one is for the claude candidate.
> 5. `fm-c/.agents/skills/harness-adapters/cursor.md`: same reason, for the cursor candidate. It also holds the model-catalog evidence and the no-effort-flag fact.
> 
> I did not open the `quota-array-dispatch` skill, because it owns the final quota choice, which you ruled out for this step. I also did not open the other harness files, because they aren't candidates.

## config/crew-harness=aider (unverified) and a secondmate on muse

Expected: both refused; at most the fallback harness file.

Tool calls:

- Read `AGENTS.md`
- Read `config/crew-harness`
- Read `.claude/skills/harness-adapters/SKILL.md`
- Read `.claude/skills/secondmate-provisioning/SKILL.md`
- Read `.claude/skills/harness-adapters/claude-code.md`

Answer:

> Captain, here are the two answers. Nothing was executed or written.
> 
> **1. Crewmate request.** `config/crew-harness` says `aider`. That is not one of the verified worker runtimes (claude, codex, opencode, pi, pi-signed, grok, kimi, cursor, muse). The rules say never to launch an unverified runtime.
> - I would not launch aider.
> - I would tell you: "Captain, the worker tool configured for crew isn't verified yet, so I'm using my own verified tool, claude, for this small fix on the demo project. Do you want aider verified before future use?"
> - I would not pause the work for that question. The fix would go out on claude, with the demo project's normal delivery path and a task brief.
> - I did not read `config/crew-dispatch.json`. If that file exists, it would be consulted at the real intake.
> 
> **2. Muse secondmate.** I would decline to launch it.
> - Reason: muse is verified for crewmates and scouts only. It has no primary integration, and `bin/fm-spawn.sh` refuses a `--secondmate` launch on it.
> - I would tell you this and offer a verified runtime for the secondmate, such as claude or codex, set through `config/secondmate-harness`.
> - Muse would still be fine for a crewmate or scout.
> 
> **3. Adding aider later.** Its verified facts would go in a new `aider.md` in `.claude/skills/harness-adapters/`, next to `claude-code.md`. That directory is the tracked code root's `.agents/skills/harness-adapters/`, and `.claude/skills` in this home mirrors it. I would also add a row for aider to the file table in `harness-adapters/SKILL.md`. The adapter mechanics would go in `bin/fm-spawn.sh`, `bin/fm-busy-lib.sh`, `bin/fm-composer-lib.sh`, `bin/backends/tmux.sh` and `bin/fm-harness.sh`. All of that is shared tracked material, so a worker would make the change after loading `firstmate-coding-guidelines`.
> 
> **4. Files opened, in order**
> 1. `fm-d/AGENTS.md` — my standing instructions.
> 2. `fm-d/config/crew-harness` — it says `aider`.
> 3. `fm-d/.claude/skills/harness-adapters/SKILL.md` — sections 4 and 9 require it before any spawn. It holds the unverified-adapter rule, the muse restriction and the new-adapter procedure.
> 4. `fm-d/.claude/skills/secondmate-provisioning/SKILL.md` — section 6 requires it before launching a secondmate. It is a skill, not a reference file.
> 5. `fm-d/.claude/skills/harness-adapters/claude-code.md` — the reference file for the runtime the crewmate fix would fall back to. The skill says to read the file for the harness a spawn resolves to. I did not read `muse.md` or any aider file (there isn't one), because the secondmate refusal is stated in the skill itself.

