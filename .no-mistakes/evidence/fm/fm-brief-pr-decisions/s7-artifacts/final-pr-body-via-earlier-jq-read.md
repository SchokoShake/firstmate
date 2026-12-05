<!-- no-mistakes:pr-body v1 -->
## What Changed

- Quizzes answered while offline are now dropped instead of being queued.
- `QuizSync` no longer retries on reconnect.

## Decisions

- **A quiz answered offline is not sent later**
  - Chose: drop answers given while the device is offline.
  - Instead of: queueing them and sending them on reconnect.
  - Because: a late answer would count against a quiz that has already closed.
- **Retry logic is left to a follow-up**
  - Chose: remove the reconnect retry here and track a better one in #12.
  - Because: the old retry only existed to flush the offline queue.

## Intent

Stop sending stale quiz answers after the device comes back online.

## Risk

Low: one code path removed; trailing spaces kept here  
Ümlaut & <angle> {{template-like}} text stays verbatim.

## Testing

- `npm test -- quiz-sync` passed.

## Pipeline

| Step | Result |
|---|---|
| Review | ok |
| Test | ok |

<!-- no-mistakes-attestation {"run":"01FIXTURE","head_sha":"0123456789abcdef0123456789abcdef01234567"} -->

---
Validated by [no-mistakes](https://github.com/kunchenguid/no-mistakes) ✔
