---
status: accepted
date: 2026-12-12
governs: [NativeBackend]
issues: [727, 729]
---

# 21. Steps run natively, with no container engine

## Why

Steps first ran in the Dagger engine. A trivial step cost about 240 ms there, against 33 ms in a
sandbox the runner makes itself, and the two backends had to be kept in step with each other.

## Decision

The runner makes each step's sandbox with namespaces, overlayfs, cgroup v2 and seccomp. The Dagger
backend is gone. Docker, runc and containerd are used only in tests, to compare answers with.

## What follows

- A machine needs no container engine, only Linux 5.19 or later and cgroup v2.
- What an engine would have given us is ours to write: image pulls, services, `docker build`.
- A job that needs something the runner lacks fails in "Set up job", which says what is missing.
