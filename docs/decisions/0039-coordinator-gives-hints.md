---
status: accepted
date: 2026-12-28
issues: [1013]
---

# 39. The cluster coordinator gives hints, and never hands out a job

## Why

Alone, the scaler starts every machine that a waiting job matches, even when one that is awake has
room. A central dispatcher would fix that, but every job would then depend on it: if it stopped or
was wrong, jobs would be lost or stuck.

## Decision

Jobs still go from the forge straight to a runner. Each machine tells the coordinator every 3
seconds how much room it has. The coordinator wakes one machine at a time, and may ask an idle one
to take no new job. That answer runs out after 10 seconds.

Since January 2027 it may ask that of a busy machine too, when the heaviest job the machine knows
would have to wait there and would start now on another. A job cannot move once a runner has it, so
the choice has to come before. The machine says at once when it takes a job, and gives up the
requests for work it has open.

## What follows

- Without the coordinator, each machine takes jobs as if there were none. Keep it that way: nothing
  in `cluster.zig` may be needed for a job to run.
- A machine is held back only for one that takes jobs itself and is not short of room, so never two
  for each other. An idle machine that a busy one needs is let go first.
- GitHub may still hand out a job in the moment a machine stops asking, and gives it to another
  runner only after a minute or more. So the machine asks once more, for 2 seconds and as a busy
  runner, which GitHub gives no new job. If one comes, it was meant for this machine, and runs there.
- A machine that says it has room but takes no job holds others back for 60 seconds at most, and
  then not again for 10 minutes.
- A machine may be wrong about its own room. A job that has waited 60 seconds wakes another machine
  anyway.
- The request to take no new job acts in the memory gate, so it works for every forge.
- Messages are signed but not encrypted. Put nothing secret in them.
