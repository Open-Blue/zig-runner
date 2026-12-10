# Benchmarks

Measured on the reference machine, **razorbill**, except where a section says otherwise:

- a Raspberry Pi 5 with 8 GB of memory and a 117 GB SD card, which also runs other home services
- for the sections marked *Dagger*: the Dagger engine v0.21.10 in Docker, capped at 3 CPUs and
  4 GB, with its cache capped at 20 GB

The Dagger backend has since been removed (#727, #729): every job now runs natively. The sections
marked *Dagger* are kept as measured, for what they taught (the memory gate came from them); their
numbers say nothing about today's native jobs.

If a fast machine were the yardstick, a slow design could pass. Measuring on a Pi keeps the fixed
costs visible. The harnesses live in the companion `runner-bench` repository. Older measurements,
and the studies behind decisions already taken, are in this file's git history
(`git show 9394a58e:docs/BENCHMARKS.md`).

## Where a job's time goes

*2026-10-25, v0.4.1, Dagger.* This repository's `test` job (checkout, Install Zig, `zig fmt
--check`, `zig build test`), first run after a reboot. CPU and disk I/O from the cgroups of the
runner's unit and the engine's container, sampled every second.

| Phase | Wall | Runner CPU | Engine CPU | Engine writes |
| --- | --- | --- | --- | --- |
| Set up job | 40 s | 0.03 s | 23.0 s | 622 MB |
| Install Zig | 20 s | 0.01 s | 6.3 s | 421 MB |
| Format check | 1 s | 0.00 s | 0.4 s | 5 MB |
| Test | 185 s | 0.03 s | 175.8 s | 295 MB |
| **Whole job** | **249 s** | **0.11 s** | **205.8 s** | **1,344 MB** |

The runner process is 0.05% of the job's CPU, and idle pools use under 0.05% of a core in 5-10 MB
each. **So rewriting the runner cannot speed a job up**: jobs get faster by the backend doing less,
by caches surviving, and by the disk.

## Restarting the engine keeps its cache, if it is allowed to stop

*2026-10-25, Dagger.* After a reboot the engine logged `dagql persistence store marked unclean;
wiping and cold-starting`, and its cache went from 21.4 GB to 0: Docker kills a container 10 s
after asking it to stop, and the engine needed longer.

| The same `test` job | Result |
| --- | --- |
| Before the reboot, new commit, cache warm | 56 s |
| After the reboot (engine killed at 10 s) | cache wiped; 249 s |
| `docker stop -t 300` | clean stop in 21.6 s, no wipe; re-run 3 s from cache |
| Engine recreated with `--stop-timeout 80` | no wipe; re-run 3 s from cache |

The engine was given 80 s to stop, under the 90 s at which systemd kills Docker itself during a
shutdown, until the Dagger backend was removed.

## Installing Zig

*2026-10-25.* `install-zig.sh` keeps the unpacked Zig in the tool cache and checks it against a
pinned digest of its 19,505 files every run, instead of unpacking it into each job.

| | Time | Engine CPU | Written |
| --- | --- | --- | --- |
| Before: unpack every job | 9-16 s | 5.6 s | 214 MB (588 MB once flushed) |
| After: page cache cold | 9-10 s | 1.7 s | 0 |
| After: jobs back to back | 2-5 s | 0.6-1.0 s | 0 |

Hashing the tree takes 0.3-0.9 s from memory; cold, it is bound by reading 309 MB from the SD card.

## Zig compiles its build runner first, on one core

*2026-10-26, Zig 0.17.0, a laptop (Ryzen 5 PRO 4650U).* `zig build` first compiles Zig's own build
runner, on one core: about 100-120 s with an empty global cache (`zig build --help` here: 121 s; a
three-line `build.zig`: 108 s; Zig 0.14.1: 12 s), then 0.02 s warm. The cost is Zig's, paid once
per Zig version per global cache. CI's tests and the release builds therefore call the compiler
directly with `build.zig`'s module graph (`zig-test.sh`, `build-binaries.sh`): 14.5 s cold against
118.7 s through `zig build`.

## How many jobs a Pi can run at once

*2026-10-27 to 2026-10-30, v0.14.0 to v0.18.0, Dagger.* A third pool of 6 runners on razorbill, a
mix of `zig build test` and `uv sync`, stopped when the Pi fell under 1.5 GB available or added
1 GB of swap.

- **Without a limit, four jobs thrash the Pi**: on v0.14.0 four `zig build test` jobs pushed the
  engine to its cap and into swap on the SD card for six hours. Runners now take a job only while
  the machine has room for it: the memory gate (#126).
- **With the gate learning each job's size from its own runs** (v0.18.0, engine cap 5.5 GB): 124
  jobs in 60 minutes, all passed, 2.02 jobs/min, at least 1.8 GB available, swap +858 MB.
- **So this Pi runs one `zig build test` at a time, safely, at about 2 jobs a minute in this mix.**
  On Dagger a runner could not know its job before it asked for one, so every runner asking had
  to have room for the heaviest. A native pool waits for room after the job is named instead
  (#361; docs/native-backend.md, P4).

## Against GitHub's hosted runner

*2026-10-31, main after v0.19.0, Dagger.* This repository's CI test steps, alternately on GitHub's
`ubuntu-latest` (4 vCPUs) and on zig-runner on a laptop (Ryzen 5 PRO 4650U, 12 threads, 30 GB,
balanced power), five times each, one job at a time. Medians, from GitHub's API:

| Scenario | Hosted job | Hosted tests | zig-runner job | zig-runner tests |
| --- | --- | --- | --- | --- |
| Cold, the compiler called directly, Zig's cache empty | 49 s | 36 s | 35 s | 31 s |
| Cold, `zig build test` on both, Zig's cache empty | 148 s | 134 s | 131 s | 128 s |
| A new commit, each as its CI runs it | 46 s | 36 s | 31 s | 27 s |
| The same commit again | 54 s | 41 s | 1 s | 0 s |

zig-runner is faster in every scenario: 29% cold, 33% on a new commit, about 50 times on the same
commit, where every step replays from the step cache. Install Zig takes 1-2 s against 7-10 s.
This is one job at a time on a quiet machine; the lead shrinks as a machine fills. On razorbill the
new-commit job takes about 76 s against GitHub's 41 s: the Pi, not the runner, is the difference.

A step whose script names a run-specific variable (`GITHUB_RUN_ID`, `GITHUB_SHA` and the rest of
`volatile_env` in `runner/src/steps.zig`) is never replayed, and the check reads the script's text,
comments included.

## Position-independent executable

*2026-11-01, main after v0.23.0, laptop, balanced power.* The release binaries are static PIE
(docs/CI.md, "Hardening"), allowed only if it cost about 3% or less. The runner's hot paths, 210
rounds per benchmark and build, the order swapped every run:

| Benchmark | Change with PIE |
| --- | --- |
| Expressions: 10 workflow expressions and an interpolation, 4,000 times | +2.9% |
| YAML: ci.yml and release.yml, 200 times | -4.2% |
| HPACK: RFC 7541's examples, 16,000 times | +0.6% |
| hashFiles() glob over a 5,500-entry workspace, 6 times | +2.1% (up to +6.1% in other runs) |
| SHA-256 of 32 MiB | +0.3% |

**PIE costs about 0-3% on the hot paths and nothing on the test suite** (40.9 s against 42.2 s).
The glob is the one near the limit: about 0.3 ms more per 5,500-entry walk. The binaries grew by
0.6% (x86_64) and 1.6% (aarch64).

## zstd layers: libzstd against the runner's own decoder

*2026-11-12, laptop, balanced power.* Output bytes a second, median of 5-9 rounds, ReleaseSafe
x86_64-linux-musl, on ubuntu 24.04's layer and the Zig 0.17 toolchain as a layer:

| Decoder | ubuntu, `-3` | zig toolchain, `-3` |
| --- | --- | --- |
| the runner's own (`zstd.zig`) | 266 MB/s | 301 MB/s |
| libzstd 1.5.7 vendored, built by Zig without a libc, no assembly | **986 MB/s** | **1,077 MB/s** |

libzstd is 3.7 times faster. Its x86_64 assembly gained nothing (929 MB/s) and is left out, and
Zig's undefined-behaviour checks cost the C a fifth, so they are off for it. Unpacking a whole
390 MB layer onto ext4 takes about the same wall time (writing files is the longer half), with
**about a second less of CPU**. The binary grew by 132 KB (x86_64) and 78 KB (aarch64).

## gzip layers: zlib-ng against std's inflater

*2026-11-13, laptop, balanced power.* The same layers, gzip as Docker Hub serves them:

| Inflater | ubuntu | zig toolchain |
| --- | --- | --- |
| `std.compress.flate` | 188-192 MB/s | 250-281 MB/s |
| zlib-ng 2.3.3 vendored, built by Zig without a libc, baseline SIMD, streaming | **566 MB/s** | **765 MB/s** |

zlib-ng is 3.0 times std's and streams through a window, as the layer pipeline needs. libdeflate is
faster (820 MB/s) but needs the whole input and output in memory, and a layer can be gigabytes.
Runtime CPU detection was slower than the baseline build on this CPU, so it is left out. A whole
layer's unpacking takes the same wall time with **1.1-1.3 s of user CPU against 1.9-2.1 s**. The
binary grew by 62 KB (x86_64) and 52 KB (aarch64).

SHA-256 (the runner's own, with a SHA-NI dispatch: 1,790 MB/s against OpenSSL's 1,964), JSON, YAML
and expressions were measured against C and Rust alternatives and stay in Zig: each was within 10%,
or a negligible share of a job. SHA-256 on an x86_64 CPU without SHA-NI is not yet measured against
OpenSSL's AVX2 path.

## Secret masking

*2026-11-12, laptop.* Every logged line goes through `redact.Set.write`. A position is first tested
against a 64 Kibit table of the first two bytes any mask can start with (`Set.nextStart`), before
the trie. Over 2.4 MB of text with no secret in it: 958 MB/s with 5 secrets (50 masks), 937 with
20, 641 with 100, against 104-200 MB/s before, and faster than Rust's `aho-corasick` (359 MB/s with
20). A step that logs 10 MB spends about 11 ms masking it.
