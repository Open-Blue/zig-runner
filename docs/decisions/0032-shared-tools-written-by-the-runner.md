---
status: accepted
date: 2026-12-19
governs: [CacheVolumes]
issues: [772, 837]
---

# 32. Steps never write the shared tool cache or Cargo's cache directly

## Why

Most cache volumes are mounted into steps, as BuildKit does. Two kinds of content break that way.
The tool cache holds programs: two jobs installed the same tool, and one overwrote a program the
other was running, which failed with `Text file busy`. Cargo's `target/` must act like a normal
directory. A mounted one cannot be removed, so `cargo clean` fails.

## Decision

The runner moves these files between the cache and the job. A job sees the tool cache through an
overlay. What it installs goes into a layer of its own, and the runner adds what is new to the
cache when the job ends. A job takes a `target/` directory from the cache when its first step
really runs, and the runner puts the result back at the end.

We rejected a private tool cache for each running job, which would download its tools again.

## What follows

- The runner never replaces a name already in the tool cache. The first job to finish wins.
- A cancelled job adds nothing to the tool cache, because an install may be half done.
- A replayed step that names a tool directory needs that tool to be there still, checked by its
  content. Otherwise the step runs again.
