---
status: accepted
date: 2026-12-20
governs: [DockerApi]
issues: [851]
---

# 33. A job never registers QEMU emulators; the operator does

## Why

`docker/setup-qemu-action` registers emulators in the kernel's `binfmt_misc` table, so that an arm64
program runs on an x86_64 machine. The runner's sandboxes all use the host's one table. An entry
that a job adds would stay after the job, and every later job's foreign programs would run through
the program that job chose.

Registering them for trusted jobs only, from a pinned QEMU, does not help. The table stays shared,
so the entries would still reach every untrusted job after it.

## Decision

The runner answers the action's commands from the table as it is, and never writes to it. An
operator registers the emulators once, for the whole machine.

## What follows

- The action passes when the emulators are there. If not, it fails and says how to register them.
- Only an entry with the `F` flag counts. The kernel opened its emulator at registration, so it
  works inside a sandbox, where the host's QEMU files are not visible.
- Builds for another platform are still refused, even with the emulators registered.
