---
status: accepted
date: 2026-12-06
issues: [550, 705]
---

# 18. A person cuts each release, and nothing deploys itself

## Why

Releases were once made by a daily workflow, with release candidates, a staged rollout and an agent
that updated machines. The pipeline had grown a formal model of its own. GitHub's own runner,
`actions/runner`, has none of this. Cutting back to what it has, plus our safety checks, removed
about 10,000 lines.

## Decision

The maintainer merges a release pull request and pushes a tag. `release.yml` builds, signs and
publishes from there. Each machine's operator chooses when to update. We rejected keeping the
automatic pipeline, because of its size.

## What follows

- The workflow publishes only a tag on `main` whose version matches `build.zig.zon`. While the QA
  runs are switched on, the commit must also have passed them.
- A fix reaches users when someone tags it. Merging is not releasing.
- Nobody can move or delete a release tag. A bad release is fixed by the next one.
