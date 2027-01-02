---
status: accepted
date: 2026-12-20
issues: [850]
---

# 35. When the disk is nearly full, only what a running job holds is safe

## Why

The store keeps layers, images and cache volumes under size limits, and used to spare anything used
in the last hour. In a busy hour that is everything. One store grew 21 GB in 25 minutes and filled
its disk, while the runner evicted nothing and said nothing.

## Decision

There are two rules. Over a size limit, the least recently used goes first, and an image or volume
used in the last day stays even if the limit is passed. Below the free-space floor
(`RUNNER_NATIVE_MIN_FREE_PCT`, 10 % by default), things go however recently they were used, until
the floor is met. Only what a running job holds stays.

What pull requests' own volumes hold may take half the volumes' limit together, used today or not: each pull
request adds volumes of its own.

## What follows

- Whatever a job uses from the store, it must hold by a shared lock until it ends. A path without a
  lock can disappear under the job.
- Anything in the store must be possible to make again. A named volume can vanish between jobs,
  unlike Docker's.
- The runner checks the floor while it writes, not only when a job ends. New code that writes a lot
  into the store must count its bytes ([disk.zig](../../runner/src/native/disk.zig)).
