# Project memory
A project `AGENTS.md` (`CLAUDE.md` links to it) is a short operating file, not a feature description: it holds only what almost every session needs and the code cannot show - what the project is, commands, hard rules, pitfalls that already cost someone time, and a short map.
How a feature works, feature lists or history, design narrative, numbers or measurements, and long option lists belong in the code, tests, PR, README, or a `docs/` file, with at most a one-line pointer from `AGENTS.md` saying when to read it.
A normal feature change does not touch `AGENTS.md`: add a line only for a new command, hard rule, or pitfall the next worker would otherwise hit, and cut something when the file nears its budget.
If `AGENTS.md` or `CLAUDE.md` exists, or this task produced such a line, run `{run-worktree}/bin/fm-ensure-agents-md.sh .` in the worktree as your last step before your final commit; it adds the canonical `## Maintaining this file` section when missing and enforces the byte budget.
If it refuses, cut before adding: shorten `AGENTS.md` until the helper passes, and never work around the refusal.

