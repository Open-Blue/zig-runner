---
status: accepted
date: 2026-11-11
issues: [485, 521]
---

# 11. A job reports its result before its last layer is safe on disk

## Why

A layer must be on disk before other jobs may trust it. Waiting for that held up the job's result.
On an SD card the wait was about 0.7 s, and 5 to 8 s while another job was writing.

## Decision

A job puts its layer in the store at once, marked as pending. It makes that layer durable before it
stores the next one. It makes the last one durable after it has reported its result, and before the
runner takes another job.

We rejected waiting for every layer first. `RUNNER_NATIVE_DEFER_SYNC=false` still does that.
Starting the writes earlier was measured too, and gained nothing: the disk has the same work to do.

## What follows

- A power cut just after the report can lose that one layer. That is a cache miss, never a broken
  layer.
- Only the job that made a pending layer may read it. Another job runs the step itself. One from an
  earlier boot is thrown away.
- A Dockerfile build's layer is made durable before it is stored. Another job's build cannot go on
  without the stored one, as a step can.
- After a failed sync the job stores nothing more, and its layers in doubt are removed. A later
  sync that succeeds proves nothing, because Linux reports a write error only once.
