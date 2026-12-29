---
status: accepted
date: 2026-12-28
governs: [Steps]
issues: [1016]
---

# 40. Job hooks run in the job's sandbox, not on the machine

## Why

GitHub's runner runs the operator's hooks on the machine itself, as the runner's user. Here that
user is normally root.

## Decision

A hook has GitHub's names and settings but runs as a step of the job: the same user, files and
limits. The runner reads the script for each job and shows it to the sandbox read-only.

## What follows

- A hook cannot clean up the machine or use its credentials. This is a difference from GitHub to
  keep.
- A hook starts without the workflow's `env:` and without what steps wrote to `GITHUB_ENV` or
  `GITHUB_PATH`, so a job cannot steer it.
- The completed hook runs where the job has been, so it can report but not enforce.
- A hook is never replayed, and neither are the steps after a started hook.
