---
status: dropped
date: 2026-12-06
issues: [424, 660]
---

# 19. The layer store's locking is model checked with SPIN, not proved

Dropped on 2026-12-30: the models were a holdover from the prototype, and were removed.
`store_stress.zig` and `store_crash.zig` test the store itself. The rest is the decision as it stood.

## Why

Several runners share one store, and any of them can die between two system calls. Tests meet only
a few of those orders. Proofs in Lean covered the step cache until a new Lean crashed while checking
them. The same models in TLA+ gave the same answers as in SPIN, but took longer: 111 s against 22 s
for the crash of a machine.

## Decision

Three models in `proofs/spin/` describe the store's locking, its deferred sync and its eviction.
SPIN visits every state of a small case. The Lean proofs and the TLA+ versions are gone.

## What follows

- Changing the locks, the sync or the eviction means changing the model in the same pull request.
  Each step of a model names the function it stands for.
- Every guard has a mutant, the model without it, which must fail. A new guard needs one too.
- It is not a proof: the cases are small, and the model is only as true as its match with the code.
  `store_stress.zig` and `store_crash.zig` test the real one.
