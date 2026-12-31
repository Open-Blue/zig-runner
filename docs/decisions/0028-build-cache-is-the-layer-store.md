---
status: accepted
date: 2026-12-19
issues: [832]
---

# 28. A build's `type=gha` cache is the runner's layer store

## Why

Workflows pass `cache-from: type=gha` because a hosted machine is thrown away after each job. The
runner's machine is not: its layer store already keeps every build layer, by trust scope.

The other cache types (`registry`, `inline`, `local`, `s3`, `azblob`) hold records keyed by
BuildKit's build graph. The runner makes no such graph, so it can neither read nor write them. At
first it refused them by name, and builds that named one failed.

## Decision

A `type=gha` cache is served by the layer store, and nothing is sent to GitHub. Every other type is
skipped with a warning in the build's output, and the build goes on.

## What follows

- A `RUN`'s key holds the day (UTC), so its layer, and each one after it, is made again on another
  day. What it installed would otherwise stay as old as the store. Docker sets no such limit.
- This is the one exception to "carried out or refused". A cache only saves time, so skipping it
  cannot change the result.
- The runner tells buildx that it supports `gha` and `s3`. Otherwise buildx drops them without a
  word, and the user never learns why there is no cache.
- A fork's build never gives a layer to the repository's own builds, whatever cache it names.
- The cache belongs to one machine. Sharing it would need a format of our own.
