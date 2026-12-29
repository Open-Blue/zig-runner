---
status: accepted
date: 2026-12-13
governs: [Images, DockerApi]
issues: [755, 758]
---

# 22. A push makes gzip layers once and keeps them

## Why

The runner stores a layer as a directory. A registry wants a compressed archive named by its hash,
and a config that lists the hash of the archive before compression. Not every
registry and client takes zstd. All of them take gzip.

## Decision

`oci/push.zig` writes each layer as a gzip archive and computes both hashes in one pass. The archive
goes in the store, and its hashes are kept beside the layer. The base image goes up as the exact
archives it was pulled as.

## What follows

- A later push of the same layer, from any job, sends the same bytes under the same hash. A registry
  that has a layer is asked, not sent it again.
- `docker save` and buildx's `--load` use the same archives.
- A published layer must never change, or its kept hashes would lie.
- The image ID that a job sees is the runner's own. Only a push gives the registry's digest.
- The runner makes the push, from its own network. On a root runner, `localhost` in a job is a
  different place, so a push to a loopback or link-local address is refused.
