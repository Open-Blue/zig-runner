---
status: accepted
date: 2026-12-19
governs: [GitHub, Admission]
issues: [231, 941]
---

# 31. Listening as a scale set is a choice, and one runner per slot stays the default

## Why

A classic runner learns which job it has only after GitHub gives it one. A job that does not fit
then waits on this machine, though another may have room. GitHub's scale-set service lets a pool say
how many jobs it can hold, so that the rest stay in the queue. But this path is new and less tried,
its routes have no public documentation, and workflows must name the scale set in `runs-on`.

## Decision

`RUNNER_SCALE_SET` turns it on. Without it, each slot registers its own runner. After a job is
acquired, both take the same path.

## What follows

- It has passed its checks on github.com for one repository with a token (#941). For an
  organization, or with a GitHub App, it is still experimental: nobody has run it that way.
- The memory gate and the trust rules must work the same on both paths.
- Only one process may listen as a given scale set.
- Forgejo has a way of its own (`gitea/pick.zig`). Gitea has none: its API cannot take one chosen
  job.
