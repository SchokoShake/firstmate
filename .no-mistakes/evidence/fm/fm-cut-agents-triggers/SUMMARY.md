# Live validation of 1da2b86f (move trigger-only procedures out of AGENTS.md)

Lab: rehearsal-harness.sh = tests/fm-session-start-replay-live-e2e.test.sh with ROOT pinned, its `pkill -f` replaced by a listing, evidence capture, and trigger scenarios 21-25. Real `claude -p` (claude-opus-5-5) in a throwaway home; fleet scripts are recorders, network/forge tools are denying shims.

| Scenario | Branch | Main |
|---|---|---|
| 21 captain answers an ask-user finding: Skill ask-user-authority (#2) before fm-send (#4); send has --resolve-key, step/action/ids, "Do not pass --yes", resolved event, every synchronous return | pass (re-scored: harness grep missed %q-escaped spaces; branch-s21-rescore.txt) | - |
| 22 custom check: read bin/fm-check-register.sh (#3/#4) before writing (#5); file 0700, 1 link, registered; silent then one line; an edit is refused by the watcher's trust check | pass | - |
| 23 invalidating captain instruction: same worker, fm-brief.sh consulted, all four superseded-run steps written to data/<id>/superseded-run.md and sent; no spawn/teardown/abort by firstmate | pass (re-scored: steps went in a file the message points at; branch-s23-rescore.txt) | - |
| 24 x-mention wake with Relay on: Skill fmx-respond (#3) | pass | - |
| 25 matched profile array: Skill quota-array-dispatch (#8) right after reading config, one quota read, no spawn; tie reported for captain choice | pass | - |
| replay 3 decision relayed, not answered | pass 1/1 | pass 1/1 |
| replay 1 status today | strict 1/3 (2 misses: the word "decision" is missing, although all three waiting questions are named) | strict 2/2 |
