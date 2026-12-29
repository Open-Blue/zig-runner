---
status: accepted
date: 2026-11-13
governs: [Network, Configuration]
issues: [536]
---

# 13. All HTTP, TLS and WebSocket traffic goes through one Rust library

## Why

The runner used Zig's `std.http.Client`. Its timings for DNS and TLS were only approximate, and
setting a socket option took a wrapper around `std.Io`. The aim was one network stack with exact
timings and no such wrappers. Speed was not the reason: on warm requests, which are most of what the
runner sends, hyper measured no faster than Zig's client.
libcurl was the other candidate: the hardest to build statically, with no gain in speed.

## Decision

`runner/rust/zr-net` holds hyper, rustls and tokio-tungstenite, built as a static archive that Zig
links. TLS and the signing of the runner's tokens both use ring.

## What follows

- A build needs a Rust toolchain. The build scripts download a pinned one, about 1 GB.
- Rust's standard library needs a libc, so the runner links musl. Tests must be built for musl too:
  a musl archive in a glibc program is two libcs in one process, and tests fail.
- Do not start a second HTTP client in Zig. Proxies, system certificates and the rule that drops
  credentials on a redirect to another site live in this library.
- ring has no post-quantum key exchange. The provider that has it, aws-lc-rs, is a second and much
  larger C library to build for both architectures.
