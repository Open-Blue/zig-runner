---
status: accepted
date: 2026-11-01
issues: [262, 272]
---

# 9. An untrusted job shares no cache with a trusted one

## Why

A cache is input that the next job believes. A pull request from a fork runs code nobody has
reviewed. In the first version of the store, a fork's pull request on a runner that accepts them
used the same keys as the repository's own jobs.

## Decision

Every job has a trust scope, `repo` or `untrusted`. The scope and the repository are part of every
layer's key and every cache volume's path. We could have refused to run such jobs.
Keeping them apart lets them run and still use a cache.

A job the runner does not vouch for at all runs only on a root runner that limits its memory and
processes. A rootless runner refuses it, because there a step's root is the runner's own user.

## What follows

- Most tools run what they find in a cache unchecked. Untrusted jobs share caches only within one
  pull request, as GitHub scopes its cache, or within one other event, such as the merge queue
  (`set_up.sharedPrefix`). `main` must not pass on what a pull request left there. The layer of
  a Dockerfile's `RUN` counts as one: it holds what came over that job's network.
- Zig's local cache and cargo's `target/` are kept for no untrusted job but a pull request's
  (`set_up.builtPrefix`).
- Any new place that jobs share, or that remembers something about them, must be split by scope.
- Untrusted jobs get no named volumes, where one could leave files for the next, and no host paths,
  published ports or devices.
- `expectUntrustedLeavesTrustedAlone` in [Backend.zig](../../runner/src/native/Backend.zig) plays a
  hostile job against every shared place. Add new ones there.
