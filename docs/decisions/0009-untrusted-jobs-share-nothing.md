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

- Zig's local cache and cargo's `target/` are run by later jobs unchecked. Untrusted jobs share them
  only within one pull request (`set_up.builtPrefix`), as GitHub scopes its cache. The merge queue's
  jobs get neither: `main` must not pass on what a pull request left there.
- Any new place that jobs share, or that remembers something about them, must be split by scope.
- Untrusted jobs of one repository share a scope with each other. So they get no named volumes,
  where one fork could leave files for the next, and no host paths, published ports or devices.
- `expectUntrustedLeavesTrustedAlone` in [Backend.zig](../../runner/src/native/Backend.zig) plays a
  hostile job against every shared place. Add new ones there.
