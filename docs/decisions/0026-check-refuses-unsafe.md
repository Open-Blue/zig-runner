---
status: accepted
date: 2026-12-17
governs: [Configuration]
issues: [798]
---

# 26. The machine check fails on anything unsafe until the operator accepts it by name

## Why

`--check` first only warned about unsafe settings. A machine whose jobs had no limits, or that
passed its neighbours' traffic, was still called ready, with exit code 0: a warning passed the
check.

## Decision

A finding that leaves the machine or its jobs less protected than the default fails the check.
`--accept-unsafe=NAME` accepts one finding, and its text is still printed. There is no flag that
accepts them all.

## What follows

- A new finding of this kind gets a name in `Config.Unsafe`.
- The check changes nothing on the machine and needs no token. It reads what the runner would
  change.
- Only the check is this strict. The runner itself still starts and warns.
