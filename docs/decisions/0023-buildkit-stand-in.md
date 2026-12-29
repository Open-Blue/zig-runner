---
status: accepted
date: 2026-12-14
governs: [DockerApi]
issues: [448, 774]
---

# 23. The runner speaks BuildKit's protocol but never runs BuildKit

## Why

`docker/build-push-action` always uses buildx, and buildx speaks only to BuildKit.
`docker/setup-buildx-action` also starts a privileged `moby/buildkit` container, which a step may
not have.

Recordings of real buildx runs showed a way out. For a Dockerfile, buildx asks the server for the
`dockerfile.v0` builder by name. It never sends a build graph (BuildKit calls it LLB) of its own.

## Decision

`buildkit.zig` answers BuildKit's API and hands the build to the runner's own Dockerfile builder.
The builder container is recorded and never started: `api_buildx.zig` answers for it.

## What follows

- A request that carries a build graph is refused. So is a builder option that would change what
  the runner does, such as a registry mirror in BuildKit's config.
- Provenance (the record of how an image was built) keeps BuildKit's build type, because tools read
  the fields by it. It leaves out the build graph, since we made none, and puts the runner's own
  plan under a key of its own.
- The tests hold recorded requests. When a new buildx sends something new, record it against real
  Docker first, then change the code.
