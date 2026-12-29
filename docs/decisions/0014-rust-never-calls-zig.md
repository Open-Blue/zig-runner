---
status: accepted
date: 2026-11-13
governs: [Network, Sandbox]
issues: [536, 541]
---

# 14. Rust wakes Zig through a descriptor and never calls it

## Why

A request runs on the Rust library's threads while a Zig task waits for it. The library could call
back into Zig when it finishes. But a job's cancel and its deadlines work through `std.Io`, and they
must end the wait at the place where the Zig code blocks.

## Decision

Each call has a file descriptor. Rust writes one byte to it when something changes, and Zig waits on
it through `std.Io`. Only plain C types cross the border: numbers, pointers with lengths, and opaque
handles. Each side frees only its own memory.

## What follows

- To cancel, Zig frees the handle. Rust then drops the request and closes its connection.
- A panic in Rust ends the whole runner, with every job on it, because it must not unwind into Zig.
  Clippy therefore denies `unwrap`, `expect` and plain indexing outside tests.
- The library's threads start with the first request, not at start-up. The sandbox helpers make
  processes with raw `clone` calls, which musl does not know about, so a helper command must never
  make a network call.
- ThreadSanitizer needs a specially built archive (`build-zr-net.sh ... tsan`). With a normal one it
  reports false races and misses real ones.
