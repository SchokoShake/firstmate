# harness-adapters in a real Claude Code session, before and after the split

Real `claude` 2.1.353, one process per side: spawn turn, `/compact`, second spawn turn.
Only the model API was replaced, by a localhost server that plays scripted tool calls and logs each request.
Isolated HOME and config dir, dummy key, hooks off, disposable copies of 1010e3e (before) and 58521fa (after).
Sizes are bytes of text Claude Code put into the request.

| Moment | Before | After |
|---|---|---|
| Skill tool loads harness-adapters | 77,363 | 19,540 |
| Read tool opens the one harness file | - | 11,305 (claude-code.md) |
| Core text re-attached after /compact is complete | NO, cut short | yes |
| Second load before the next spawn | 77,683 | 170 |
| All messages on the turn after that second load | 172,184 | 93,345 |

## Before: what the re-attached skill looked like after /compact

```
...ing the target harness's skill invocation form.
Natural language is acceptable if uncertain.

- claude: `/<skill>`, for example `/no-mistakes`.
- codex: `$<skill>`, for example `$no-mistakes`; `/<skill>` is claude-only and codex

[... skill content truncated for compaction. Its Path is a label, not a file. Where the text above names the skill's base directory, the full text is normally in SKILL.md there]

The text of these skills was cut short or left out to save room: harness-adapters. The missing rules still apply, and you cannot see them until you reload. Before any tool call for work that one of them covers, a quick check included, call t
```

## After: second load of the skill, word for word

```
Skill /harness-adapters was loaded earlier (see the invoked-skills reminder above); this is a NEW invocation — follow those instructions now, including any setup steps.
```

## After: the harness files are not skills

Skills Claude Code registered for the user: `afk, ahoy, bearings, stow, updatefirstmate, deep-research, dataviz, update-config, verify, debug, code-review, simplify, batch, fewer-permission-prompts, doctor, loop, claude-api, workflow-authoring, run, run-skill-generator, plugin-authoring`

Calling the Skill tool with `claude-code` answers:

```
<tool_use_error>Unknown skill: claude-code</tool_use_error>
```

Skill listing sent to the model names harness-adapters: 1 time(s); entries for claude-code/codex/opencode/pi/grok/cursor/kimi/muse: 0

Note: the scripted second turn after the split did not read `claude-code.md` again.
After a compaction that file is no longer in context, so a real second spawn adds its 11 KB back, about 105 KB in total against 172 KB before.

Headroom: this Claude Code version kept 19,900 characters of the skill when it re-attached it after `/compact`.
The new core is 19,540 characters there, so it fits whole with about 360 to spare.
