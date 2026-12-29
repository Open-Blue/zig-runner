---
status: accepted
date: 2026-12-28
governs: [Cluster, Admission]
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

## What follows

- Without the coordinator, each machine takes jobs as if there were none. Keep it that way: nothing
  in `cluster.zig` may be needed for a job to run.
- A machine may be wrong about its own room. A job that has waited 60 seconds wakes another machine
  anyway.
- The request to take no new job acts in the memory gate, so it works for every forge.
- Messages are signed but not encrypted. Put nothing secret in them.
