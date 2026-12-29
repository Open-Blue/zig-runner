---
status: accepted
date: 2026-10-30
governs: [TrustRules, CacheVolumes]
issues: [105]
---

# 5. The runner decides which jobs it trusts, and trusts none by default

## Why

A pull request can change a workflow and name any label in `runs-on`, so a condition in the workflow
protects nothing. A personal account's repository has no runner groups to stop it either. At first
an unset list trusted every job. A lost line in the settings would then have turned a release
machine into one that runs pull requests, without a word.

## Decision

The runner checks the ref, the event and the ref its workflow was read from, all as the forge wrote
them into the job. It does so before any step runs. An unset `RUNNER_TRUSTED_REFS` trusts nothing;
trusting everything takes an explicit `*`.

## What follows

- Every new way to start a job must pass `trust.refusal` first. When a fact is missing, refuse.
- `*` runs a job without vouching for it. Such a job uses the `untrusted` caches, so it cannot write
  what a trusted job reads (`trust.vouches`).
- A fork's pull request has the same kind of ref as a branch's. Only its head repository tells them
  apart, which is why `RUNNER_REFUSE_FORKS` is a rule of its own.
- A runner with the label `prod` and no trusted refs does not start.
