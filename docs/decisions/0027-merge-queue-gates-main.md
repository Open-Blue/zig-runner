---
status: accepted
date: 2026-12-18
issues: [104, 813, 871]
---

# 27. The merge queue's checks decide what reaches main, not a person's approval

## Why

The project has one maintainer, and agents write most changes, so there is no second person to
approve them. The checks that need root on a fresh machine are
slow to start: each waited 3 to 12 minutes for one of GitHub's few free runners, and each ran
twice, on the pull request and again in the queue.

## Decision

`main` takes changes only through the merge queue, which tests each on top of `main`. The heavy
jobs (Root tests, End to end, Live gitea and forgejo) run only there, but a pull request that
changes `runner/src/native/` runs the x86_64 root tests too. No human approval is required;
an agent that did not write the change reviews it before it is queued. We rejected running every
job on the pull request too: it asked for every scarce machine twice.

## What follows

- A green pull request is not yet a tested one. A heavy job can fail in the queue, which then
  takes the pull request out. Run those tests by hand before queueing a risky change.
- Every check the ruleset requires must run on pull requests and in the queue, or be skipped there.
  `check-names.sh` fails otherwise.
- History is linear: the queue rebases, and merge commits are refused.
- The root tests and the live Gitea and Forgejo checks run as several jobs. A job that waits for
  them is the required check, as a skipped matrix job reports a name without its values.
- Workflow changes that skip a job skip a gate. A skipped required check counts as passed.
