# Live read: a fresh Claude agent follows the split skill to one harness file

The agent was a fresh general-purpose subagent with no prior context. Its only tool was Read, and it was told to start at `.agents/skills/harness-adapters/SKILL.md` in the worktree at d63e47f and open only what that file directs.

Prompt tasks:
- A: spawn a crewmate on `codex` for an ambiguous design investigation.
- B: recover a stuck worker whose `state/<id>.meta` says `harness=cursor`.

## Files the agent opened, in order

1. `.agents/skills/harness-adapters/SKILL.md`
2. `.agents/skills/harness-adapters/codex.md` (task A)
3. `.agents/skills/harness-adapters/cursor.md` (task B; it did not re-read SKILL.md, which the core says a copy in context does not need)

It opened no other harness file, and it said nothing it needed required a file it had not been pointed to.

## Agent answers checked against the base commit's single SKILL.md (a7ff395)

The oracle is the pre-split file, so a fact lost in the move would show up as a mismatch.

| Question | Agent's answer (source file) | Base a7ff395 SKILL.md | Match |
|---|---|---|---|
| A1 effort and flag | `xhigh`, `-c 'model_reasoning_effort="xhigh"'` (SKILL.md fallback rule and table) | xhigh fallback rule; codex row `-c 'model_reasoning_effort="<low\|medium\|high\|xhigh>"'` | yes |
| A2 no-mistakes trigger | `$no-mistakes` (SKILL.md, codex.md) | `$<skill>`; `/` rejected as "Unrecognized command" | yes |
| A3 exit and interrupt | `/quit` with about 1 s popup settle handled by the shared submit path; single Escape (codex.md) | lines 275-276, same text | yes |
| A4 model discovery | `/model` picker (codex.md `Model discovery` row) | line 151, same text | yes |
| A5 launch-profile evidence | codex-cli 0.142.1, schema, config and catalog facts, no `max` (codex.md `Launch profile` row) | line 131, same evidence; no date there either | yes |
| B1 which file | cursor.md, chosen from `harness=` in meta through the SKILL.md table | n/a (new layout) | yes |
| B2 effort | no flag; pick the reasoning class by a model id from `cursor-agent --list-models` (cursor.md) | line 136 and line 164 | yes |
| B3 interrupt | single Escape, no clear key needed (cursor.md) | line 445, same text | yes |
| B4 `/no-mistakes` hazard | popup swallows the first Enter and the submit core's retried Enter covers it (cursor.md) | lines 177 and 447 | yes |

## Gaps the agent reported, triaged

- Codex's launch-profile row has a version (0.142.1) but no date. The base row had no date either, so the move lost nothing.
- The core's shared sentence says the codex/grok/cursor popup "can swallow a too-fast first Enter". For cursor the harness file is more exact: the popup always takes the first Enter. The exact fact is still in cursor.md, so nothing was lost, but the core's summary is slightly looser for cursor.
- The core says an effort a harness cannot take is recorded in meta with no flag, and cursor.md says to leave the effort axis unset. The agent judged this not a real conflict. Both sentences come from the base file.
