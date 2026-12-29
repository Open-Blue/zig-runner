---
status: accepted
date: 2026-12-14
governs: [Cluster, Pool]
issues: [788]
---

# 24. A runner only stops itself, and a scaler on the host starts its machine

## Why

A virtual machine that waits for jobs keeps its memory from its host. Something outside it has to
start it again. The scaler could ask GitHub whether a runner is already online, but that takes the
permission "Administration: Read", which shows every runner of the repository. Reading the queue
takes only "Actions: Read".

## Decision

After `RUNNER_IDLE_EXIT` without a job, the runner exits with code 6, and a systemd drop-in powers
the machine off. `zig-runner scale` reads the queue and runs the command that the operator wrote for
the job's labels. It does not ask whether the machine is up.

## What follows

- The operator's command must do nothing when the machine is already up.
- The scaler knows no virtual machine product. It runs a shell command, so any product works.
- Exit code 6 means idle and nothing else. A crash, a stop or an update must never use it, or the
  machine would power off.
- The decision to stop and the start of a job exclude each other (`loop/idle.zig`), so no accepted
  job is lost.
