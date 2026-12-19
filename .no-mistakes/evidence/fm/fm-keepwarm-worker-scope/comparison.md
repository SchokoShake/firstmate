# Before and after, measured in real Claude Code sessions

Base `a726e92`, change `864b8b9`. Real fm-spawn / fm-home-seed / fm-control / fm-teardown, treehouse, tmux and Claude Code in a throwaway fleet; only the model API is a localhost stand-in. The one-hour keep-warm interval is shortened to 3s through the hook's own test settings.

| Observation (drive.sh) | Before | After |
|---|---|---|
| secondmate home is the slot the worker used | yes | yes |
| re-seeding a live home in place | accepted | accepted |
| live secondmate: marker after spawn | kwbase-mate | kwfix-mate |
| live secondmate: keep-warm turns delivered | 3 | 3 |
| stale record: spawn --relaunch exit | 1 | 1 |
| stale record: revive exit | 1 | 1 |
| live secondmate: marker after the refused relaunch | kwbase-mate | kwfix-mate |
| live secondmate: marker after relaunch | kwbase-mate | kwfix-mate |
| live secondmate: new session holds the lock | yes | yes |
| live secondmate: keep-warm turns since relaunch | 3 | 3 |
| live secondmate: auto-arm watcher wakes delivered | 1 | 1 |
| retired home: marker left in the pool slot | kwbase-mate | kwfix-mate |
| primary: keep-warm turns delivered | 3 | 3 |
| worker landed in the retired home's slot | yes | yes |
| worker slot: marker after launch | kwbase-mate | absent |
| worker: real prompt turns | 1 | 1 |
| worker: keep-warm turns while idle | 8 | 0 |
| worker: turn-end signals sent to the primary | 9 | 1 |
| worker: holds the retired home's session lock | yes | no |
| primary: auto-arm outcome record | epoch=3 outcome=arming | epoch=3 outcome=arming |
| primary: watcher wakes delivered in all | 1 | 1 |
| primary: watcher wakes that name the idle worker | 0 | 0 |
| leftover data/config/projects/parent record changed | 0 | 0 |
| leftover state/ files changed or added | 15 | 0 |
| new secondmate seeded with home '-': exit | 1 | 1 |
| new secondmate seeded with home 'slot': exit | 1 | 1 |
| retired mate's backlog | work queued for the retired mate | work queued for the retired mate |
| retired mate's charter kept | 1 | 1 |
| worker: auto-arm record inside its copy | epoch=5 outcome=arming | none |
| worker: fleet watcher wakes delivered to it | 2 | 0 |
| leftover task record still there | yes | yes |
| relaunched worker: marker | kwbase-mate | absent |
| relaunched worker: keep-warm turns while idle | 6 | 0 |

| Finished scout left idle for 75s (drive-primary-wakes.sh) | Before | After |
|---|---|---|
| keep-warm turns the idle scout got in 75s | 23 | 0 |
| primary wakes naming the scout | 17 | 1 |
