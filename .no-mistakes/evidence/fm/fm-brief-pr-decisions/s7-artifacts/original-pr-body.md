<!-- no-mistakes:pr-body v1 -->
## What Changed

- Quizzes answered while offline are now dropped instead of being queued.
- `QuizSync` no longer retries on reconnect.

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