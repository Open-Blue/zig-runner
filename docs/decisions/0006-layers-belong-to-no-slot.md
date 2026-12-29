---
status: accepted
date: 2026-11-01
governs: [LayerStore, Sandbox]
issues: [276]
---

# 6. A stored layer has the job's view of its owners, so any slot can replay it

## Why

On a root runner each job has a slot, with its own range of host user ids. Layers were first stored
with those ids, and the slot was part of the key. A job that ran again in another slot replayed
nothing. In a busy pool most reruns missed, and one test needed three tries to replay.

## Decision

A stored layer has the ids the job saw, 0 to 65535, and the slot is not in its key. Each step sees
the layer under its own range through an idmapped mount. Where the kernel allows it the runner also
writes new layers that way. Otherwise it changes the owners when it stores the layer.

## What follows

- A setuid file that a job left as its root belongs to the host's root on disk. The store is a
  security boundary: mode 0700, owned by the runner, under directories nobody else can change. The
  runner refuses to start native steps on a store it cannot make so.
- Stored layers are always mounted `nosuid` and `nodev`.
- Rootless and root runners never share layers, because their files have different owners.
- Changing owners with `chown` loses setuid bits and file capabilities. The code that does it puts
  them back.
