---
status: accepted
date: 2026-11-13
governs: [Images]
issues: [533]
---

# 12. Image layers are unpacked by libzstd and zlib-ng, checked against Zig decoders

## Why

Every image pull decompresses its layers. On the same layers, libzstd was 3.7 times as fast as the
runner's own zstd decoder, and zlib-ng 3 times as fast as Zig's standard gzip decoder. The time to
unpack a large layer did not change, because writing the files takes longer. The processor time
fell by about a second for a 390 MB layer, which leaves more for the jobs.
libdeflate was faster still for gzip, but it needs the whole layer in memory, and a layer can be
gigabytes.

## Decision

The decompression halves of libzstd and zlib-ng are copied into `runner/vendor` and compiled by
Zig. SHA-256, JSON, YAML and expressions stay in Zig: C and Rust versions were within 10%, or the
work was too small a share of a job to matter.

## What follows

- The Zig decoders stay in the repository as a check. Tests and fuzzing require the same bytes from
  both, so do not delete them as unused.
- Change the vendored files only through `vendor-zstd.sh` and `vendor-zlib-ng.sh`.
- Zig's undefined-behaviour checks are off for this C code. They cost libzstd a fifth of its speed.
- zlib-ng uses SSE2 or NEON, fixed when it is built. Choosing at run time measured slower.
