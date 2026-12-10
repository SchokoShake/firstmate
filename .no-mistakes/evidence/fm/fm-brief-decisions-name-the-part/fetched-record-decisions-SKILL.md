---
name: record-decisions
description: >-
  Keep a short note of each decision you make while changing code, and write them into the
  pull request as a "## Decisions" section. Use whenever you open a pull request, edit its
  description, or push new commits to one (gh pr create, gh pr edit, writing a PR body), and
  while working on a change that will become one.
---

# Record your decisions for the pull request

A reviewer using Lookout reads a pull request decision by decision before they read it file
by file. They can only agree with a decision they can see. Write down the ones you make, in
the shape below, and Lookout shows each as a card the reviewer agrees with or asks about.

## While you work: one line each, nothing else

When you pick one way over another that a competent engineer could reasonably have taken,
note it in one line, in whatever notes you already keep for the task (your todo list, a
scratch file outside the repository). Do not stop to write it up.

```
retry a failed upload on the next launch, not in a background queue: no queue exists yet
```

A decision is a choice with a consequence for behaviour, data, a contract, the structure or the
process. Leaving something out on purpose is one too ("the server part comes in a follow-up").
**Not** decisions: a mechanical consequence of another one (call sites following a rename), a
style tweak, or a restatement of what the code does.

## When you open or update the pull request: the `## Decisions` section

Put this section in the PR body, exactly in this shape. Lookout reads it before anything else.

```markdown
## Decisions

- **A failed upload is tried again on the next launch**
  - Chose: keep the failed upload and send it again the next time the app starts.
  - Instead of: a background queue that retries every few minutes.
  - Because: the app has no background queue yet, and one launch later is soon enough.
- **The server cleanup comes in a follow-up**
  - Chose: only the app changes here; old uploads on the server stay as they are.
  - Because: the cleanup needs a migration that is reviewed on its own.
```

- One bullet per decision: the title in bold, a plain statement of what was decided.
- `Chose:` is what this pull request does, in one sentence.
- `Instead of:` names the real alternative you passed over. **Leave the line out when there was
  none**; never invent one to fill it.
- `Because:` is the reason. If there was no strong reason, say so ("the simplest of the two").
- **Plain words.** The reviewer may not read code: no function, class or file names, no
  backticks, no line numbers. Say what it does, not what it is called.
- Order them as the reviewer meets them in the code, a left-out part last.

When you update the pull request (new commits, a changed approach), make the section match the
branch: add the new decisions, change one you changed your mind on, and drop one the code no
longer makes. If a reviewer's comment made you change course, say so in `Because:`.

That is all: a few lines while you work, and one section at PR time.
