---
status: accepted
date: 2026-12-28
governs: [NativeBackend, Services, Sandbox, JobNetwork, CacheVolumes]
issues: [364, 420, 423, 1017]
---

# 38. A container option is carried out or fails the job, never ignored

## Why

A workflow can give its container any `docker create` option. If the runner ignored one, the job
would run differently from what its author wrote, and nobody would know. Some options also reach
into the host: its directories, its ports and its devices.

## Decision

The runner carries out an option or fails the job and names it. It accepts an option without acting
on it only when that changes nothing for the steps. Limits such as `--memory` can only lower the
runner's own.

Host directories and devices are off until the operator lists them. Ports are published on
127.0.0.1 unless the operator allows more. All of them are for trusted jobs on a root runner only.

## What follows

- A published port is a relay process that ends with the job. A firewall rule would outlive a crash.
- A job that has a device, a named volume or a host path replays no steps, because no key covers
  them.
- A host directory must be on a `nosuid,nodev` mount, or a job could leave a setuid program there
  for a host user to run.
