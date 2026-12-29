---
status: accepted
date: 2026-10-28
governs: [Admission, Pool]
issues: [126, 144, 361]
---

# 4. A runner asks for a job only when the machine has memory for it

## Why

Four heavy builds that started in the same second filled an 8 GB machine and its swap, and it was
unusable for about six hours. A lower `RUNNER_COUNT` prevents that but also holds back small jobs.
So does reserving room for the largest known job: with one build known to take 2.6 GB, six waiting
runners reserved 15.8 GB.

## Decision

A runner looks at the machine's free memory and pressure before it asks for a job. It counts jobs
that have started but do not show in that figure yet. Once a job has a name, it waits for the room
that jobs of its name took before.

## What follows

- Every way of taking a job goes through the gate (`admission.zig`): GitHub, scale sets, Gitea and
  Forgejo.
- The gate never touches a running job. A job's own limits do that.
- A runner that is held removes its registration, so the forge gives the job to another machine.
- With nothing running, one job is let through even if it does not seem to fit, unless memory
  pressure holds it.
