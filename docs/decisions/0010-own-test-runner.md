---
status: accepted
date: 2026-11-04
issues: [33, 308]
---

# 10. Our own program shares the tests out among the cores

## Why

Zig's stock test runner runs one test at a time in one process. Most of our tests wait: for a peer
that never answers, or for a timeout. With 4 cores the suite took 41 s in one process and 15 s in
several. `zig build` also compiles Zig's build system first, about 100 s on a machine with no cache.

## Decision

`.github/tools/test_shards.zig` starts the test binary once per core and hands the next test to
whichever copy is free, longest first. CI's hosted machines call the compiler directly through
`zig-test.sh`, without `zig build`. We kept Zig's stock runner inside each copy rather than
replace it, so fuzzing, Valgrind and the build system still work with the same tests.

## What follows

- Tests run beside each other. One that needs a fixed port, or anything else the machine has one
  of, is named in `serial` in `test_shards.zig`. As root, all native tests run one at a time.
- `zig-test.sh` and `build.zig` describe the same build twice. CI runs both, so they cannot
  drift apart unseen.
- A test that leaves files behind fails the run.
- A test may not fail because the machine is busy: `test-clocks.sh` refuses a limit under 30 s
  unless the line says why.
