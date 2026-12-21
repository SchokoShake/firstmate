# Test evidence: fm/fm-cut-agents-triggers at 1da2b86 (origin/main 690ab18 merged in)

Each run used a throwaway firstmate home under /tmp, which was deleted afterwards. Delivery, relay, spawn, quota and vendor-CLI commands were replaced by recorders or fakes, so nothing reached a real worker, relay, quota source or credential.

| Scenario | Result | Evidence |
|---|---|---|
| Branch contains all of origin/main, the merge needed no hand-resolved conflicts, and the branch differs from main in exactly the 8 files | pass | `merge-integrity.txt` |
| The real `bin/fm-brief.sh` adds the 4 superseded-run steps to no-mistakes briefs only; direct-PR, local-only, stack and scout briefs match main | pass | `brief-diff-main-vs-branch.txt`, `brief-no-mistakes.md`, `brief-direct-PR.md` |
| Every rule in the `bin/fm-check-register.sh` header holds under the real register script and the real `bin/fm-watch.sh`, including the attempts to break them | pass | `custom-check-rules-transcript.txt` |
| A firstmate agent following AGENTS.md section 7 loads `ask-user-authority` and sends one answer that follows its steps | pass | `probe-a-ask-user-answer.txt`, `probe-a-fm-send-argv.log`, `probe-a-file-open-order.txt` |
| A firstmate agent following AGENTS.md reads the register header, writes and registers a check, and the real watcher wakes on it only when the flag exists | pass | `probe-b-check-under-real-watcher.txt`, `probe-b-file-open-order.txt` |
| A firstmate agent woken by `x-mention` loads `fmx-respond` before touching the relay | pass | `probe-c-relay-wake.txt`, `probe-c-file-open-order.txt` |
| A firstmate agent whose worker's brief predates the change sends that worker the superseded-run steps from `bin/fm-brief.sh` | pass | `probe-d-superseded-run.txt`, `probe-d-file-open-order.txt` |
| A firstmate agent given a profile array loads `quota-array-dispatch`, takes one quota snapshot, accounts for both candidates and spawns a concrete profile | pass | `probe-e-quota-array-dispatch.txt`, `probe-e-file-open-order.txt` |
