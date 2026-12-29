---
status: accepted
date: 2026-12-06
governs: [Sandbox, JobNetwork]
issues: [251, 716]
---

# 17. On a root runner, each job has its own user ids and its own network

## Why

Steps first ran as a user of the host, on the host's network. An escape from the sandbox was then a
privilege on the host. Later, jobs could still reach every machine on the local network.

## Decision

Each running job takes a slot: 65,536 user ids that no host user has, and a network namespace
joined to the runner's bridge. The job's root is nobody on the host. A job reaches the internet,
but not the host, other jobs or private address ranges. `RUNNER_NATIVE_EGRESS_ALLOW` names the
exceptions.

Files are shown to a job under its ids by idmapped mounts, a kernel feature that changes owners as
they are seen. We rejected a copy of the image for each slot: it would take about 600 MB each.

## What follows

- Root runners need Linux 5.19, the first release where overlayfs takes idmapped layers.
- Slots belong to the host, not to one store. Their locks are in `/run/zig-runner/slots`, and all
  runners on a host must share that directory and use the same `RUNNER_NATIVE_SUBNET`.
- A drop in the runner's firewall table is final. An accept there cannot undo another table's drop.
