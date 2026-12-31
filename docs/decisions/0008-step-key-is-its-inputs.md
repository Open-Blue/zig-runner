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

A script's key also holds the workflow run's id and the day (UTC). What a script gets from the
network is in no key, so a nightly audit of an unchanged commit used to replay its old answer, with
no limit. Now a script replays only when a run's jobs are run again on the same day. A checkout is
not a script: what it fetches is named by its commit, and it replays in any run.

A step's layer also has a random id of the run that made it, and that id goes into the keys of the
steps after it. A step that prints the time leaves another tree each time it runs, so what was built
on one of its runs is never replayed on another.

Only a step that succeeded, used no secret and stands on a keyed layer is kept. After a step with
no key, no later step has one, with one exception.

A JavaScript action always runs, as it is given the job's token. The steps after it are keyed on a
digest of the files it left and of the runtime it brought. This holds only when nothing else it did
can matter to them:

- The job's token can only read, no OIDC token was on offer, and the action got no other secret. An
  action that can write may have deployed something, and a replayed smoke test after it would pass
  without looking.
- It left no secret in a file, no running process and nothing new in the tool cache.
- It left at most 64 MiB, and the job uses no kept cargo `target/`.

Any other step with no key still ends replay. Hashing what it left would save more replays, but we
chose to lose them and never replay wrongly.

## What follows

- Anything new that a step can see goes into the key, or the job turns the step cache off, as jobs
  with devices, named volumes or host paths do. What is inside a cache volume is in no key.
- A replayed checkout is copied for the job, with the time it is now. Cargo and make build a file
  again only if it is newer than what they built, and a cache may hold what another commit built
  since. A job does not take the kept cargo `target/` over a replayed step, for the same reason. One
  case is left: a replayed step that writes sources, and a cache action after it that restores what
  a later commit built from others.
- File times are not in the digest, as an action writes its files anew in every run.
- Gitea and Forgejo do not tell a job what its token may do, so there the exception never holds.
- Raise `store_format` in [Store.zig](../../runner/src/native/Store.zig) when a layer or its record
  changes meaning. Fixed examples in [step_keys.tsv](../../runner/src/native/testdata/step_keys.tsv)
  hold the key's format still.
