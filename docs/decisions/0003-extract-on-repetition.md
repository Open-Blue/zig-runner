---
status: accepted
date: 2026-10-27
issues: [121]
---

# 3. Code is split where it repeats, not where it gets long

## Why

TigerStyle, which we follow elsewhere, limits a function to 70 lines. Keeping to that turns one
sequence of steps into helpers that are each called once, and a reader must open several places to
follow one job. An abstraction made before its second use also tends to be cut in the wrong place.

## Decision

When our style sources disagree, this order decides: Zig's style guide for names; semantic
compression, which extracts code only once it repeats; locality, which keeps what a unit does where
it is read; then TigerStyle. So a long function whose steps happen once stays whole, and we prefer
a few deep files to many shallow ones.

## What follows

- Past 70 lines, look for repetition. If there is none, leave the function alone.
- A new file must hide something. If two files call each other, they are one file.
- Tests sit at the bottom of the file they test, and constants next to the code that reads them.
- Moving or renaming code is a pull request of its own, with no change in behaviour.
