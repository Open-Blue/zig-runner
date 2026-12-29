---
status: accepted
date: 2026-12-14
governs: [Images, LayerStore, Network]
issues: [476, 770]
---

# 25. One release build per architecture, for the oldest processor it supports

## Why

A build for newer processors sounds like free speed. We measured it. Only SHA-256 gained much: Zig's
standard version runs at 306 MB/s in a baseline x86_64 build. The runner's own asks the processor
at run time and reaches 1,778 MB/s in that same build. Everything else moved by less than 5%.

## Decision

Releases are built for the baseline x86_64 and aarch64 processors. Code that needs newer
instructions checks for them when it runs: `sha256.zig` does, and so does ring.

Measured and left out:

- **`opt-level` 2 or 3 for the Rust library.** It saves a few microseconds a request and grows the
  program by about 3%. It stays at `"s"`.
- **mimalloc.** Faster for large transfers, slower for small requests.
- **Profile-guided builds.** At best 12% off small requests, lost silently when a profile is stale.

## What follows

- Hash large data with `sha256.zig`, not `std.crypto`.
- Releases load at a random address (position-independent code), which costs 0 to 3%.
- Measure a build change with `runner/tools/hotbench.sh` or `netbench.sh` before proposing it.
