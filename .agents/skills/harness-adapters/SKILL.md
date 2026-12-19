---
name: harness-adapters
description: >-
  Agent-only reference for firstmate harness operations.
  Use before spawning or recovering a crewmate or secondmate, handling a trust dialog, sending a harness-specific skill invocation, interrupting or exiting an agent, resuming an exited agent, or verifying a new harness adapter.
  Holds the shared core; verified facts for claude, codex, opencode, pi, pi-signed, grok, kimi, cursor, and muse are in one file per harness beside it.
user-invocable: false
metadata:
  internal: true
---

# harness-adapters

## Per-harness files

This file is the shared core; each verified harness's own facts - busy state, presence beat, exit, interrupt, launch-profile evidence, dialogs, resume, skill invocation, primary-session guard facts, and quirks, each with its evidence - live in one file beside it.
Read only the file for each harness the operation targets, with your file tool: the spawn's resolved harness; when judging a dispatch profile array, every candidate harness being compared, for its `Model discovery` row; or for a recovery the target window's `harness=` in `state/<id>.meta`, which governs its interrupt, exit, resume, and skill-invocation facts.
The files sit in `.agents/skills/harness-adapters/` under the firstmate code root, and a copy still in your context needs no second read.

| Harness | File |
|---|---|
| claude | [`claude-code.md`](claude-code.md) |
| codex | [`codex.md`](codex.md) |
| opencode | [`opencode.md`](opencode.md) |
| pi, pi-signed | [`pi.md`](pi.md) |
| grok | [`grok.md`](grok.md) |
| cursor | [`cursor.md`](cursor.md) |
| kimi | [`kimi.md`](kimi.md) |
| muse | [`muse.md`](muse.md) |

## Crew and secondmate harness

Crewmates default to the same harness firstmate is running on unless `config/crew-harness` records an adapter name.
Optional dispatch profiles in `config/crew-dispatch.json` can override that static default for one crewmate or scout dispatch by selecting concrete harness, model, and effort axes at intake.
When a matched rule or default is a profile array, load `quota-array-dispatch` for the completion-aware candidate choice after this skill establishes harness and model/provider facts.
The captain may override that file at session start or later; a per-task instruction such as "run this one on codex" overrides it for that dispatch only.
`default` means mirror firstmate's own harness.

Secondmates have their own harness knob, so a secondmate can run on a different adapter than crewmates: `config/secondmate-harness` is the harness the primary uses to launch SECONDMATE agents, resolved as Detection below describes, so an absent or `default` value launches secondmates on the crew harness and setting it splits the two.
The [`secondmate-provisioning` skill](../secondmate-provisioning/SKILL.md) owns the complete inherited-local-material allowlist and propagation contract.
This skill owns only the harness-relevant consequence: a secondmate's own crewmates use the primary's inherited dispatch profiles and static harness value, while `config/secondmate-harness` is the primary's own setting and is never inherited - secondmates do not spawn secondmates.
Inheritance copies the literal `config/crew-harness` file, so for a secondmate's own crewmates to run on the primary's crewmate harness the captain must set it to a concrete adapter name, such as `codex`.
If it is unset or `default`, there is no concrete value to inherit, so the secondmate's own crewmates fall back to the secondmate's own/detected harness rather than the primary's effective crewmate harness.
Inheritance also copies the literal `config/crew-dispatch.json` file, so secondmates apply the same best-fit profile rules for their own crewmates.

## Mechanics and ownership

Each adapter splits into mechanics and knowledge.
The per-task mechanics, including launch command, autonomy flag, and any enabled crewmate turn-end hook, live in `bin/fm-spawn.sh`.
Agent lifecycle mechanics - which key interrupts a turn, how many times it must be sent, whether the composer needs clearing afterwards, which command exits the agent, which task kinds the adapter can run, and whether a stopped agent's conversation can be resumed - are owned by the executable control plane in `bin/fm-control-lib.sh` and delivered by `bin/fm-control.sh <task-id> interrupt|exit|relaunch|revive`.
Only claude has a verified capture-and-resume path for `revive` today, recorded in its file.
Every other adapter comes back fresh from its brief plus a restart note: codex and grok resume by a session id firstmate does not capture for a pane worker, opencode's `--continue` takes the most recent session for the directory rather than a recorded one, and pi, pi-signed, kimi, cursor, and muse have no verified pane-resume contract, so the per-harness resume facts stay manual knowledge.
Never hand-type an interrupt key or exit command through `fm-send`: a routing-marked lifecycle command becomes chat the agent reasons about instead of executing, which is the defect the control plane exists to remove ([`docs/agent-control.md`](../../../docs/agent-control.md)).
Each harness file's `Exit command` and `Interrupt` rows remain the verification record for those values; the executable owner is what firstmate actually runs, so a newly verified adapter is not reachable by the control plane until its rows land in that owner.
Each harness file's `Busy state` row names only which semantic source that harness uses; `bin/fm-busy-lib.sh` owns the contract itself, including verdicts, source attribution, and the verification gates that keep an unverified harness at unknown.

## Unverified and new adapters

Never dispatch a crewmate or secondmate on an unverified adapter.
If `config/crew-harness` or `config/secondmate-harness` names an unverified adapter, tell the captain under `AGENTS.md` section 9 that the requested worker runtime is not verified yet, use firstmate's own verified runtime for current work, and ask only whether to verify the requested runtime before future use.
Do not pause current work for that future-verification choice, and never launch an unverified adapter.
If the captain asks for a new harness, propose verifying it first: spawn a trivial supervised task using `fm-spawn`'s raw-launch-command escape hatch, confirm every fact empirically, then record the mechanics in `fm-spawn`, its semantic busy source and trust gate in `bin/fm-busy-lib.sh`, any new composer shape, prompt glyph, or idle placeholder in `bin/fm-composer-lib.sh`'s shared screen classifier (the ONE fleet-wide owner of every composer shape and the `empty`/`pending`/`pending-unproven`/`unknown` decision, so no adapter may carry its own copy), the tmux agent-process liveness classification in `bin/backends/tmux.sh` when the harness can launch a secondmate, and the verified knowledge in a new `<harness>.md` beside this file, listed in the table above.

## Detection

`bin/fm-harness.sh` prints firstmate's own harness, using verified env markers first and then process ancestry.
Within the Pi family, only the exact launch-boundary marker `FM_PI_HARNESS=pi-signed` alongside `PI_CODING_AGENT=true` selects the signed identity; unmarked shared launcher ancestry remains `pi`.
`bin/fm-harness.sh crew` resolves the effective crewmate harness from `config/crew-harness` (absent or `default` -> own).
`bin/fm-harness.sh secondmate` resolves the secondmate-launch harness through the chain `config/secondmate-harness` -> `config/crew-harness` -> own, so an unset `config/secondmate-harness` matches the crew harness.
`bin/fm-spawn.sh` uses `crew` mode for a crewmate/scout launch and `secondmate` mode for a `--secondmate` launch, re-resolving on every spawn so the split is durable across respawns; an explicit per-spawn harness arg overrides either.
On `unknown`, ask the captain instead of guessing.
A captain override always beats detection.
When verifying a new adapter, record its env marker and command name in `bin/fm-harness.sh`.

## Primary turn-end guard

The primary integrations for `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `grok`, and `cursor` have empirically validated hook paths for the "no turn ends blind" guard.
`claude` and `codex` block directly through Stop hooks that preserve exit status 2 and stderr from `bin/fm-turnend-guard.sh`.
`opencode`, `pi`, and `pi-signed` expose passive lifecycle callbacks and force one bounded follow-up when the shared predicate blocks.
Grok selects native blocking or its pre-native bounded resume fallback from the exact running Stop payload.
Cursor's `stop` step cannot block, so `bin/fm-turnend-guard-cursor.sh` parks the turn boundary on the watcher and returns one bounded follow-up instead.
Kimi is outside the primary turn-end guard scope, while `docs/turnend-guard.md` owns its separate guarded global hook for crew wake signals.
muse is CREWMATE/SCOUT ONLY and has no primary integration at all, so `bin/fm-spawn.sh` refuses a `--secondmate` launch on it.
The guard contract, Grok's adaptive contract, exact hook files and installation paths, commands, scoping rules, and fail-open tradeoffs are owned by [`docs/turnend-guard.md`](../../../docs/turnend-guard.md).
`docs/verification/supervision.md` "Turn-end guard" owns active validation evidence.
When changing any primary turn-end hook, validate the real harness behavior in a scratch project or throwaway home before trusting it, then update that doc and the relevant harness file.

## Primary pre-arm (PreToolUse) seatbelt

The primary integrations for `claude`, `codex`, `opencode`, `pi`, `pi-signed`, `grok`, and `cursor` also have wired PreToolUse-equivalent hooks that deny a watcher-arm anti-pattern (shell `&`, truncating pipe, bundling, broad `pkill -f fm-watch`) before it runs.
`claude`, `codex`, and `grok` block directly through PreToolUse hooks, with a Grok hook-command quirk recorded in its file.
`opencode`, `pi`, and `pi-signed` block by throwing from `tool.execute.before` / returning `{block: true}` from `tool_call`.
The exact hook files, commands, output-shaping quirks (Claude Code only honors the deny when stdout is empty), and validation transcripts are owned by `docs/arm-pretool-check.md`.
When changing any watcher-arm PreToolUse hook, validate the real harness behavior in a scratch project before trusting it, then update that doc.

## Primary delegation-shape guard

Claude exposes built-in delegation, scheduling, and worktree tools that a primary session can use to create work with no `state/<id>.meta`, which makes the whole guard stack inert because every guard counts that metadata.
The shipped mechanism is `bin/fm-subagent-pretool-check.sh`, a primary-home PreToolUse guard that denies a delegation-SHAPED tool name.
Claude primaries should also use an untracked per-home local `permissions.deny` list as hardening for known Claude delegation tools, because it removes them from the model's schema so they are never offered; `claude-code.md` records the verified deny keys.
That deny list must not ship in tracked `.claude/settings.json` because it is Claude-only rather than harness-agnostic, and because tracked project settings propagate into linked worktrees where they disarm legitimate crewmates.
`docs/subagent-guard.md` owns the full contract, the local deny-list recommendation, the `FM_ALLOW_SUBAGENT=1` escape hatch, and the per-harness applicability review.

## Primary session start

AGENTS.md section 3 remains the behavioral owner for session start, while tracked native adapters enforce it idempotently at session open through one of two tiers.
Before inspecting or changing session-open behavior, read `docs/sessionstart-nudge.md`, the single owner of tier assignment, per-surface transports, source routing, the runtime bound, and fail-open behavior.
`docs/verification/supervision.md` "Native session-start delivery" owns active dated commands, payloads, and evidence.

## Primary watcher supervision

At session start, `bin/fm-session-start.sh` prints exactly one watcher supervision block for the detected primary harness, rendered from `docs/supervision-protocols/` by `bin/fm-supervision-instructions.sh`.
Do not substitute another harness's wait shape when resuming supervision.
Each harness file's primary-session guard fact names that harness's watcher mechanism.
When changing any primary watcher adapter, update `docs/supervision-protocols/`, `docs/turnend-guard.md` if a shared idle or turn-end hook changed, and the relevant harness file.

## Launch profile axes

`bin/fm-spawn.sh` accepts concrete `--harness`, `--model`, and `--effort` values chosen by firstmate at intake.
Do not make the shell scripts parse or match natural-language dispatch rules.

Effort precedence is an explicit per-task captain instruction first, then any applicable standing dispatch profile or secondmate pin, then the generic fallback below.
Never replace an effort value supplied by either higher-precedence source.
Use the fallback only when neither the captain nor applicable standing configuration specifies effort.
Use `low` for well-understood work with an explicit bounded path and `xhigh` for ambiguous investigation or design.
Choose intermediate levels proportionally as complexity, uncertainty, blast radius, or open-ended reasoning increases.
When a verified adapter lacks `xhigh`, cap the choice at its highest supported non-`max` level rather than omitting the intended effort silently.
Never select `max` from this fallback; use it only when the captain has explicitly expressed that per-task or standing preference.

The flags below are verified locally; each harness file's `Launch profile` row (muse's `Effort` row) records the evidence.

| Harness | Model flag | Effort flag |
|---|---|---|
| claude | `--model <model>` | `--effort <low\|medium\|high\|xhigh\|max>` |
| codex | `--model <model>` | `-c 'model_reasoning_effort="<low\|medium\|high\|xhigh>"'`; no `max` |
| grok | `--model <model>` | `--reasoning-effort <low\|medium\|high>`; no `xhigh` or `max` |
| pi / pi-signed | `--model <model>` | `--thinking <low\|medium\|high\|xhigh\|max>` |
| opencode | `--model <provider/model>` | none for firstmate's interactive launch |
| kimi | `--model <model>` | none |
| cursor | `--model <model>` | none; choose the reasoning class by model id |
| muse | `--model <model>` | `--reasoning-effort <low\|medium\|high\|xhigh>`, and `ultra` only for an explicit `max` |

The concrete `harness` field owns adapter identity independently of the model provider: `harness=pi` with `model=xai/grok-*` is Pi using xAI, not `harness=grok`, and does not require Grok CLI login; `harness=grok` remains the standalone Grok Build CLI adapter.
Likewise, `harness=cursor` with `model=cursor-grok-4.5-*` is Cursor Agent CLI routing a Grok model, not the xAI Grok Build `grok` harness.
No script resolves that split for you: establish which credential store a tuple reads from each harness file's discovery surface plus `quota-axi auth --json`'s per-provider sources, and show that reasoning rather than inferring it from a harness, model, or source name.

### Model support discovery

Treat model and provider knowledge as current source-of-truth discovery, not as a permanent namespace or provider mapping.
Use the discovery surface in the current authenticated environment because supported and available models can change by version, account, and configuration.
Each harness file's `Model discovery` row names that harness's authoritative discovery surface; muse has none, so use the next rule.

For an unfamiliar harness or model namespace, establish support and provider identity from that harness's authoritative CLI help, model listing, or current documentation rather than guessing from a name or prefix.
A listing that reaches the account and does not contain the model is concrete evidence the model is unsupported: block that candidate and quote the result.
A discovery surface you could not reach establishes nothing; report that as uncertainty rather than turning it into a supported or unsupported verdict.

When a requested effort value is outside the harness-specific accepted set, `fm-spawn` records the requested `effort=` in meta but emits no effort flag for that harness, so the launch succeeds instead of passing a known-bad value.

## no-mistakes skill invocation

Send the validation skill using the target harness's skill invocation form.
Natural language is acceptable if uncertain.

| Harness | Form |
|---|---|
| claude, grok, kimi, cursor, muse | `/<skill>`, for example `/no-mistakes` |
| codex | `$<skill>`, for example `$no-mistakes`; `/<skill>` is claude-only and codex rejects it as "Unrecognized command" |
| opencode, pi, pi-signed | no separate verified skill invocation beyond normal command behavior; use natural language if the exact skill command is uncertain |

The codex `$` popup can take a too-fast first Enter, and the grok and cursor `/` popups can take the first Enter (cursor's always does); `fm-send`'s shared submit path handles it, and each harness file has the details.

## Submission acknowledgement hazards

A send or key action reporting success is not proof that the intended action happened.
OpenCode can accept and queue an Enter while leaving text visible, Grok can consume Enter in its slash popup without submitting, and Kimi can silently drop a message sent before readiness even though the send returns success.
The shared symptom is a healthy-looking pane with no work in progress, so each adapter must verify its own TUI's observable postcondition.

## Crew presence beat

Every adapter that already has per-worker turn-boundary wiring also carries one added command that announces a CREWMATE or SCOUT to the captain's board through bridge-axi's hook-callable `agent-presence` CLI.
`bin/fm-spawn.sh`'s header owns the contract, including the three properties that make the beat safe in a lifecycle hook: it is a no-op without `agent-presence` on PATH, it cannot fail a turn, and firstmate passes nothing about the work.
Each harness file's `Presence beat` row records only which states that adapter can reach, because they differ and the gaps are the useful part.
A row never retired by an `end` beat expires on the board's own TTL instead, which is the ordinary outcome for every turn-end-only adapter.

Presence is a weaker, best-effort signal than the semantic busy record beside it: it says a turn boundary happened recently, never which run step a worker is on, so it does not replace `bin/fm-crew-state.sh` or the busy-state contract owned by `bin/fm-busy-lib.sh`.
Secondmates and the firstmate primary never beat: presence covers spawned workers only.

Firstmate workers appear on the board by BRANCH, never by pull request; that is the CLI's own contract, not a wiring gap.
`agent-presence beat` resolves the subject without the network and caches any answer other than `path` for the rest of the session; only `agent-presence subject` may run `gh`, and firstmate calls it nowhere.
A task's branch does not exist at spawn: the worker creates it as its first action, after the launch brief's first turn has fired the first beat.
The row converges anyway: a task worktree starts on a detached HEAD, which resolves to `path`, and a cached `path` is re-resolved on every beat, so the first beat after the worker creates its branch upgrades the row and caches it; a later pull request does not upgrade it, because the cached branch is kept.
That was measured to cost nothing on a board that joins branches: a branch-keyed row lights the per-card chip, because the board reaches the card through the workstream row that shares the card's id and carries the crew's branch.
Do not "fix" this by resolving the subject at spawn, which would cache a pre-branch answer for the whole session, or by refreshing it on a turn boundary, which would put a `gh` call on every turn.
A board whose card carries no such branch row correctly shows the worker on the fleet listing of agents that joined no card.
