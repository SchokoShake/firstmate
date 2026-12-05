# Decisions in your PR
Your PR body carries a `## Decisions` section so a reviewer can agree with, ask about, or challenge each decision behind the change.
While you work, keep a short note of each real decision: what you chose, the alternative you passed over, and why.
At PR time, write them in exactly this shape:

```markdown
## Decisions

- **<the decision as a plain statement, e.g. "A quiz answered offline is not sent later">**
  - Chose: <what this PR does, one sentence>
  - Instead of: <the real alternative a competent engineer could have taken>
  - Because: <the reason>
```

- One bullet per decision; omit the `Instead of` line when there was no real alternative, and omit `Because` only when there genuinely is no reason, never as a shortcut.
- A deliberate omission ("left to a follow-up", "part of #N") is a decision too.
- These are NOT decisions: a mechanical consequence of another decision (call sites following a rename), a style tweak, or a restatement of what a hunk does.
- Plain words a product person understands; titles under about 70 characters.
- A PR with no real decision says so in one line under the heading rather than inventing some.

Every layer's PR body carries its own section, for that layer's decisions.

