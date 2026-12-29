---
status: accepted
date: 2026-11-01
governs: [DockerApi, LayerStore]
issues: [562, 736]
---

# 7. The runner builds Dockerfiles itself, into its own layer store

## Why

Docker actions and `docker build` both need a Dockerfile builder. The usual one, BuildKit, is a
daemon with a cache of its own. In a job it needs a privileged container or nested user namespaces,
which a step never has.

## Decision

`dockerfile.zig` reads the Dockerfile and gives each instruction a key: a hash of the key before it,
the instruction as evaluated, and what it reads. Layers are taken from the layer store by that key
or made in a sandbox. Docker actions, `docker build` and buildx all go through it.

## What follows

- A second build with the same inputs is a lookup, in any later job of the same trust scope.
- New Dockerfile syntax does not arrive by itself. What the builder lacks fails with its line.
- Keys differ from BuildKit's on purpose. A `COPY --from` a stage is keyed by that stage's key, so
  a layer already in the store is used without building the stage it copies from.
- `.github/scripts/compare/dockerfile-diff.sh` compares results with BuildKit's. A new instruction
  or flag needs a case in `runner/tools/dockerfile_oracle`.
