## Decisions

- **A quiz answered offline is not sent later**
  - Chose: drop answers given while the device is offline.
  - Instead of: queueing them and sending them on reconnect.
  - Because: a late answer would count against a quiz that has already closed.
- **Retry logic is left to a follow-up**
  - Chose: remove the reconnect retry here and track a better one in #12.
  - Because: the old retry only existed to flush the offline queue.
