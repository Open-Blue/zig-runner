---
status: accepted
date: 2026-12-19
issues: [367, 841, 854, 902]
---

# 30. Jobs share one memory limit, one job may use all of it, and none may swap

## Why

A runaway test once took 25.9 GB and brought down a whole desktop, because its job had no limit.
The first fix gave each job two thirds of the jobs' memory. That killed jobs at 2.0 GB of 3.1 GB
with nothing running beside them.

## Decision

All jobs together get the machine's memory less a third (at least 2 GiB and at most 12 GiB is kept
back). One job may use all of it. Whether a second job fits is decided before it starts, not by a
smaller limit on each. Jobs get no swap unless the operator allows it, so a job over its limit is
killed and does not slow the whole machine. A job that cannot be limited does not run.

## What follows

- Without swap the kernel sometimes stalls a job at its limit and never kills it. The runner stops
  a step that spends half of two minutes or more waiting for memory.
- A step can also crawl there while one of its processes goes on. Slow is no proof that it will not
  end, so it is told in its log which setting to raise, and not stopped.
- When all jobs stall together, the youngest is stopped. It has done the least work, and "youngest"
  cannot change between two looks as "largest" can. Runners need not talk to agree on it.
- Do not use `memory.high` to slow a job that cannot swap. It stalls the job.
