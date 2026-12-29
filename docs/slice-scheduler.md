# slice-scheduler

The `slice-scheduler` service keeps slices moving with nobody watching
(opencode-config-v2 ADR 0021). Every `SLICE_TICK_MINUTES` (default 10) it
calls the oc-worktree plugin's slice tick for each project whose checkout has
used slices (`.git/opencode` exists):

```
POST /api/rpc/oc-slices/tick?location[directory]=<main checkout>
```

The tick cleans up merged slices, sends Claude review items, merge conflicts
and missed CI to their workers, announces READY, starts ready issues into free
slots and comments on stuck slices. It is idempotent, so a missed or repeated
run is harmless. It is a small stdlib-Python container
(`docker/slice-scheduler/scheduler.py`); it needs no setup beyond the stack.

## Is it running?

- In OpenCode, in a project's main checkout: `/autopilot` shows the last tick
  and per-slice state.
- On the host: `docker logs --since 30m slice-scheduler` shows one line per
  project per pass; `docker ps` shows it healthy while a pass finished within
  the last three intervals, or while it is paused with `SLICE_TICK_PAUSED`.

## Turning it on and off

The autopilot is **off by default** in every project. Once on, it stays on
across restarts and rebuilds until `/autopilot off` (opencode-config-v2 ADR
0043). If the server restarts three times within two hours it holds until two
hours after the last restart. The scheduler keeps calling the tick, but an off
project only reports. Turn a project on
from Build in its main checkout with `/autopilot on`; that Build session
becomes the coordinator the tick reports to, and nothing is started in a
project with no coordinator.

- One project: `/autopilot on` / `/autopilot off` in OpenCode.
- Every project: set `SLICE_TICK_PAUSED=1` and recreate the service. For a
  short pause, `docker compose stop slice-scheduler` also works, but the service
  starts again when Docker restarts or the host reboots (`restart: always`).

The in-session PR monitors keep running either way.

## Notes

- It authenticates with `OPENCODE_SERVER_PASSWORD`, injected by
  `./scripts/compose.sh` like the other services. A `401` in its log means
  the password did not reach it.
- A `404` from the RPC means the server is running a config without the slice
  tick (opencode-config-v2 older than ADR 0021): rebuild with a current
  `CONFIG_REF`.
- A project's first slice is still started by `/build`; after that the tick
  picks the project up.
