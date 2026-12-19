# Agent-consumer run of the split harness-adapters skill (target 8a2eedd)

A fresh, read-only Claude agent was told to act as a firstmate primary.
It started at `.agents/skills/harness-adapters/SKILL.md` and was told to read only what the skill sent it to for four operations.
It was given no hint of the answers or of which per-harness file holds them.
The expected answers come from the pre-split base skill (a7ff395), which is independent of the new layout.

## Ordered file-open log (as reported by the agent)

1. `.agents/skills/harness-adapters/SKILL.md`: the entry point for every operation.
2. `.agents/skills/harness-adapters/codex.md`: operation A (codex spawn).
3. `.agents/skills/harness-adapters/grok.md`: operation B (grok spawn).
4. `.agents/skills/harness-adapters/claude-code.md`: operation C (claude resume).
5. `.agents/skills/harness-adapters/muse.md`: operation D (muse models).

It opened no other per-harness file, no `bin/` or `docs/` file, and no state file.

## Answers against the base-skill oracle

| Op | Agent answer (with citation) | Base a7ff395 oracle | Result |
|---|---|---|---|
| A (codex, captain xhigh, then no-mistakes) | effort `-c 'model_reasoning_effort="xhigh"'` (SKILL.md:135, codex.md:11); send `$no-mistakes`, and `/no-mistakes` is rejected as "Unrecognized command" (SKILL.md:168, codex.md:13); the `$` popup swallows a too-fast Enter, and `fm-send` waits 1.2s only for a codex target resolved from meta (codex.md:15-18) | same flag, form, rejection and popup settle in the base codex section | match |
| B (grok, captain xhigh) | grok accepts only `low\|medium\|high`, and `xhigh`/`max` are rejected as of 0.2.99 (SKILL.md:136, grok.md:15) | same ceiling and same evidence version in base | match; see the note below |
| C (claude resume) | only claude has a verified capture-and-resume path; the worker's own `UserPromptSubmit`/`Stop` hooks save the session record and `fm-control.sh revive` runs `claude --resume <id>` (SKILL.md:51, claude-code.md:29-31); the workspace-trust prompt may be waiting, preselecting `No, exit` on 2.1.316 (claude-code.md:18) | same facts and evidence (`tests/fm-restart-recovery-live-e2e.test.sh`, 2026-10-31) in base | match |
| D (muse models) | muse has no `Model discovery` row, so use the unfamiliar-harness rule (SKILL.md:151-155); muse.md:13 gives `--model <model>`, provider `meta` | base had no muse discovery surface either | match |

## Ambiguities the agent raised, all pre-existing

The agent found these unclear, but every sentence involved appears word for word in the base skill (checked with `grep -F` against `git show a7ff395:.agents/skills/harness-adapters/SKILL.md`).
The split carried them over unchanged, so they are not regressions of this change:

- "Never replace an effort value supplied by either higher-precedence source" versus "cap the choice at its highest supported non-`max` level" versus "`fm-spawn` records the requested `effort=` in meta but emits no effort flag".
- A claude revive is not called a spawn, so the trust-dialog check is linked to resumes only through the restart test (`preselects No, exit`, `including a bin/fm-control.sh relaunch`).
- The "For an unfamiliar harness or model namespace" wording, applied to muse.
