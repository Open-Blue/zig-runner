---
status: accepted
date: 2026-11-01
issues: [268, 272]
---

# 8. A step's key is made from what goes into it, and a doubt means it runs again

## Why

A replay must never give a wrong result. A missed replay only costs time. The container engine used
to work out what a step depends on. Now the runner must.

## Decision

A step's key is a hash of its parent's key, its script and its stable environment, then its user,
its working directory and the files written for it. The first key also covers the store's format,
the image, the repository and its trust scope.

A step's layer also has a random id of the run that made it, and that id goes into the keys of the
steps after it. A step that prints the time leaves another tree each time it runs, so what was built
on one of its runs is never replayed on another.

Only a step that succeeded, used no secret and stands on a stored layer is kept. After a step with
no key, no later step has one. Hashing what such a step left behind could save those replays, but
we chose to lose them and never replay wrongly.

## What follows

- Anything new that a step can see goes into the key, or the job turns the step cache off, as jobs
  with devices, named volumes or host paths do. What is inside a cache volume is in no key.
- Raise `store_format` in [Store.zig](../../runner/src/native/Store.zig) when a layer or its record
  changes meaning. Fixed examples in [step_keys.tsv](../../runner/src/native/testdata/step_keys.tsv)
  hold the key's format still.
