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

## Cargo and Zig caches between jobs

*2026-12-14, native.* This repository's CI job on a new commit (so the step cache replays nothing
after the checkout), median of 5, with Zig's local cache (`RUNNER_ZIG_LOCAL_CACHE`) and cargo's
target directories (`RUNNER_CARGO_TARGET_CACHE`) kept between jobs or not:

| Machine | Both off | Zig's local cache only | Both on |
| --- | --- | --- | --- |
| kingfisher (Xeon E5-2697 v4, 32 threads) | 102 s | 98 s | 75 s |
| cowbird VM (6 vCPU) | 107 s | | 87 s |

The cargo target cache is the win: the job's `cargo build` of `zr-net` goes from about 26 s to
about 1 s, as only what changed is compiled. Measured with the cargo cache's first form, which set
`CARGO_TARGET_DIR` to a directory of Zig's local cache volume; it now keeps `target/` in the
workspace, taken from the cache when the job's first step runs and put back at its end, with the
step cache on (docs/OPERATIONS.md, "Cargo's caches"). A re-run of the same commit replays every
step from the step cache as before, without the cargo cache. Both are on by default since.

### The cache's final form, against GitHub's hosted runner

*2026-12-14 and 15, measured for #772 (merged 2026-12-15), 1.0.0-cargo.9135e897, native.* The
same job and harness as "Against GitHub's hosted runner" below, both caches on in their final form
(`target/` in the workspace), 5 rounds each of a new commit (a push) and of the same commit again
(a re-run) against GitHub's `ubuntu-latest`; every job passed on every machine. The job's time from
GitHub's API, started to completed, so the hosted queue is left out. Medians, with the lowest and
highest round; the hosted column is each machine's own session:

| | kingfisher | cowbird VM | hosted, kingfisher's session | hosted, cowbird's session |
| --- | --- | --- | --- | --- |
| A push | 76 s (75-104) | 74 s (66-98) | 244 s (228-284) | 221 s (189-244) |
| A re-run, its first run | 82 s | 75 s | | |
| A re-run, later runs | 1 s (1-2) | 2 s (1-2) | 224 s (192-278) | 250 s (221-340) |

A re-run's first run is one run, made on the self-hosted side only: the run of that commit that the
later rounds can replay.

- **Re-runs are nearly free once the cache is warm**: every step replays from the step cache, and
  a job whose steps all replay never takes the cargo cache, so it stays a 1-2 s replay. A hosted
  runner starts from nothing each time: its re-runs take as long as its pushes.
- **The run that takes the cache is no slower**: a re-run's first run (82 s, 75 s) is inside the
  push's range on the same machine. On a push, zig-runner's slowest round (104 s) is faster than
  hosted's fastest (189 s).
- The cache is kept only for a repository's trusted jobs; an untrusted job builds in its own
  workspace. A `target/` over `RUNNER_CARGO_TARGET_CACHE_MAX_MB` (4096 by default) at a job's end
  is emptied, and the next job rebuilds it. Each repository has 4 slots, so a job that finds all
  of them held by jobs running at the same time builds without the cache.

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

*2026-12-14, zig-runner v1.0.0, native.* This repository's CI test steps (checkout, Install Zig,
`zig fmt --check`, the tests) with runner-bench's `vs-hosted.sh`, on three machines, each against
GitHub's hosted runner of its architecture: kingfisher (Xeon E5-2697 v4, 32 threads) and the
cowbird VM (6 vCPU) against `ubuntu-latest`, razorbill (4 cores) against `ubuntu-24.04-arm`. Both
hosted runners reported 2 CPUs, and `ubuntu-latest` was Ubuntu 26.04. Each scenario is 5 rounds,
the two sides alternating, one job at a time on each. Medians of the job's time from GitHub's API,
started to completed; every job passed.

- **Cold:** `zig build test` on both sides with Zig's caches empty (throwaway directories), at one
  commit of main.
- **A new commit:** a different commit of main each round, each side as its CI runs it: the hosted
  runner calls the compiler directly (`zig-test.sh`), zig-runner runs `zig build test` with the
  caches earlier jobs left. So it is not the same command on both sides.
- **The same commit again:** the cold scenario's commit, after one unmeasured run of it on the
  self-hosted side; zig-runner may replay its steps from the step cache.

| | kingfisher | `ubuntu-latest` | cowbird VM | `ubuntu-latest` | razorbill | `ubuntu-24.04-arm` |
| --- | --- | --- | --- | --- | --- | --- |
| Cold | 233 s | 275 s | 210 s | 325 s | 425 s | 353 s |
| A new commit | 102 s | 229 s | 107 s | 257 s | 264 s | 255 s |
| The same commit again | 1 s | 214 s | 1 s | 231 s | 2 s | 242 s |

- **On the x86 machines zig-runner is faster in every scenario:** cold by 15% on kingfisher and
  35% on the VM, a new commit 2.2 and 2.4 times, and the same commit again in 1 s, every step
  replayed, against 214-231 s. kingfisher leads by less cold: a cold build leans on one core
  (Zig's build runner, above), and kingfisher's cores are a 2016 Xeon's.
- **On razorbill the Pi loses cold** (425 s against 353 s) **and is about even on a new commit**
  (264 s against 255 s). The same commit again takes 2 s against 242 s.
- **Not in the times:** the hosted queue. Its median was 2-5 s a session, except in kingfisher's
  new-commit and same-commit sessions (86 s and 28 s) and cowbird's same-commit session (73 s);
  one wait reached 322 s.

The three machines' sessions ran at the same time, each with its own hosted runs. The cold rows of
kingfisher and razorbill are from 05:17-06:23 UTC; the rest from 13:32-15:58 UTC. Razorbill's fifth
cold round is missing from the harness's results file, as the session was stopped while it ran; its
time (419 s) is from GitHub's API. The raw results are not committed.

### On the same Pi, against actions/runner

*2026-12-14, actions/runner 2.338.2.* The same scenarios on razorbill with six actions/runner
services in place of zig-runner's bench pool, again against `ubuntu-24.04-arm`, in a session after
zig-runner's (14:47-17:50 UTC). Medians of 5 rounds; one same-commit job of actions/runner failed in
one of the suite's own tests (`test_shards`, whose leak check another test process on the machine
can upset; other runs of the commit passed), so that median is of 4.

| | zig-runner v1.0.0 | actions/runner 2.338.2 | `ubuntu-24.04-arm`, in each session |
| --- | --- | --- | --- |
| Cold | 425 s | 476 s | 353 s, 365 s |
| A new commit | 264 s | 284 s | 255 s, 243 s |
| The same commit again | 2 s | 244 s | 242 s, 290 s |

On the same hardware zig-runner is 11% faster cold and 7% faster on a new commit, and replays the
same commit in 2 s where actions/runner runs every step again. Both runners on the Pi trail the
hosted runner cold, so that gap is the hardware's. actions/runner's new-commit rounds ranged from
240 s to 496 s (its first). The two sessions ran hours apart, and the hosted
runner's medians moved between them (353 s and 365 s cold).

### Earlier: a laptop, on Dagger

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

## Allocation stacks

*2026-12-20, zr-test2 (x86_64, 4 vCPU), and an OrbStack VM (aarch64, 9 vCPU) on a laptop; 2026-12-21, razorbill (Raspberry Pi 5, aarch64, USB SSD), its pools idle.* A release
binary keeps the last 8 frames of each allocation's stack, so that a leak at exit says where it was
allocated (docs/OPERATIONS.md, "Reading a leak report"); this was allowed only if it cost about 3%
or less. `tools/alloc-traces.sh` runs jobs through `--exec-job`, natively, with 8 frames and with
none (`RUNNER_ALLOC_TRACE_FRAMES=0`) in turn, and counts the runner's own CPU by a cgroup of its
own (its steps are in their jobs' cgroups). Every job succeeded.

| Machine | Workload | Jobs each way | Runner CPU a job, none | 8 frames | Change |
| --- | --- | --- | --- | --- | --- |
| zr-test2 | warm `zig build test` | 24 | 134.3 ms (± 4.4) | 136.2 ms (± 4.6) | +1.4% |
| zr-test2 | burst: 4 jobs at once, 40,000 log lines and 400 env and output lines each | 96 | 240.6 ms (± 2.7) | 240.2 ms (± 2.7) | -0.2% |
| zr-test2, an earlier run | warm `zig build test` | 6 | 136.6 ms | 135.6 ms | -0.7% |
| zr-test2, an earlier run | burst | 24 | 240.3 ms | 244.0 ms | +1.5% |
| OrbStack, aarch64 | warm `zig build test` | 5 | 1538 ms | 1553 ms | +0.9% |
| OrbStack, aarch64 | burst | 20 | 1629 ms | 1629 ms | +0.0% |
| razorbill (Pi 5) | warm `zig build test` | 6 | 267.2 ms | 274.2 ms | +2.6% |
| razorbill (Pi 5) | burst | 24 | 484.6 ms | 469.5 ms | -3.1% |

(± is the standard error of the mean.) **Keeping 8 frames costs nothing that can be told from the
noise: at most about 1.5% of the runner's own CPU on x86_64, and within about 3% either way on the Pi**, which is itself a small part of a job's: the
frames are taken from the unwind tables (`.eh_frame`) as each block is allocated, and the runner
allocates little per log line. It is on by default; `RUNNER_ALLOC_TRACE_FRAMES=0` turns it off.
On the Pi the two workloads moved in opposite directions by about the same amount, so there the
noise is the size of any cost. ReleaseSafe
keeps frame pointers on both architectures (`builtin.omit_frame_pointer` is false for x86_64 and
aarch64), though the allocator unwinds by the tables, not by them.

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

## CPU features, the network library's build, PGO and BOLT

*2026-12-14, main after a8050fc2.* Four ways to make the release binaries faster without changing
their code, measured on two machines, none of them razorbill:

- **x86_64**: zr-test2, a KVM guest with 4 vCPUs of a Ryzen 5 PRO 4650U (Zen 2: SHA-NI, AVX2),
  Ubuntu 26.04. Its host was running other benchmarks in another guest at the time.
- **aarch64**: an OrbStack Linux guest on an Apple Silicon Mac, 9 CPUs (SHA-2, SHA-512), shared
  with other work.

The harnesses: `runner/tools/hotbench.sh` (the hot paths of `tools/hotbench.zig`: expressions,
YAML, the hashFiles() glob, secret masking, SHA-256 of 32 MiB with std's and with the runner's own,
and a 376-390 MB layer, the Zig toolchain's tar, decoded from zstd `-3` and gzip `-6`) and
`runner/tools/netbench.sh` (the HTTP client through its C ABI over TLS 1.3 on loopback,
`rust/zr-net/examples/netbench.rs`, against a server process that is always the baseline build).
Builds alternate run by run; 110 rounds per hot path and 50 per network benchmark, per build.

### CPU features

The release is built for the baseline CPU. std's SHA-256 picks its instructions at compile time,
so a baseline build of it is slow; the runner's own (`src/sha256.zig`) asks the CPU at the first
hash and is what the store, the layer path, hashFiles() and the tool trees use.

| SHA-256 | x86_64 baseline | `-Dcpu=x86_64_v3` | `-Dcpu=native` | aarch64 baseline | `-Dcpu=cortex_a76` | `-Dcpu=native` |
| --- | --- | --- | --- | --- | --- | --- |
| std's | 306 MB/s | 315 MB/s | 1,685 MB/s | 224 MB/s | 2,211 MB/s | 2,163 MB/s |
| the runner's | **1,778 MB/s** | 1,684 MB/s | 1,684 MB/s | **2,167 MB/s** | 2,188 MB/s | 2,155 MB/s |

Every other hot path changed by under 5% either way (expressions, YAML, glob, masking: -4.9% to
+3.5%; libzstd and zlib-ng, whose arch files are fixed at SSE2 and NEON: -3.4% to +2.2%).
**A CPU-specific build gains nothing the baseline build does not already have**: the runner's
dispatch gives the baseline binary the SHA instructions, and nothing else is bound by what a newer
CPU adds. rustls's crypto (ring) detects the CPU at run time too (CPUID on x86_64, `AT_HWCAP` on
aarch64): the client decrypts at 1.5-2.4 GB/s, which only AES and carry-less multiply instructions
reach.

### The network library's build

Median change from today's build (`opt-level = "s"`, musl's malloc), wall time / the client's CPU.
A minus is faster. Today's build, x86_64 and aarch64: 400 kept-connection 1 KiB GETs in 28.7 and
10.2 ms, 40 GETs on new connections in 23.7 and 15.1 ms, 256 MiB down in 177 and 112 ms, 128 MiB up
in 89 and 62 ms, 16 concurrent 2 MiB GETs in 23 and 11 ms.

| x86_64 | `opt-level` 2 | `opt-level` 3 | mimalloc | Zig's `smp_allocator` | PGO, `"s"` | PGO, 3 |
| --- | --- | --- | --- | --- | --- | --- |
| small GETs | -6.1 / -6.5% | -6.5 / -7.7% | +1.4 / +4.0% | -0.8 / +0.3% | -12.4 / -16.2% | -7.8 / -6.5% |
| new connections | +0.2 / -0.6% | +5.4 / +4.4% | +7.4 / +10.3% | +1.2 / +0.6% | -5.3 / -11.1% | +3.4 / -0.6% |
| download | -2.2 / -2.9% | -1.9 / -1.4% | -2.2 / -2.3% | -0.9 / -1.2% | -0.1 / -0.8% | +0.4 / +0.4% |
| upload | +10.2 / +8.2% | -1.2 / +3.2% | -3.1 / -3.0% | +1.4 / +3.6% | +5.9 / -0.8% | +5.6 / +2.6% |
| concurrent | -3.1 / -2.7% | +0.6 / -1.1% | -12.4 / -8.1% | -4.6 / -4.0% | -2.6 / -2.0% | +0.8 / +1.3% |

| aarch64 | `opt-level` 2 | `opt-level` 3 | mimalloc | Zig's `smp_allocator` |
| --- | --- | --- | --- | --- |
| small GETs | -3.6 / -7.3% | -3.3 / -6.6% | +5.0 / +5.7% | +1.0 / +0.1% |
| new connections | -1.2 / -3.0% | -2.6 / -5.2% | +2.7 / +2.9% | +2.4 / +2.4% |
| download | -0.3 / -0.4% | +1.4 / +0.1% | -2.8 / -0.9% | -0.5 / -0.4% |
| upload | -0.8 / 0.0% | 0.0 / -1.8% | -15.1 / -10.7% | +3.9 / +1.7% |
| concurrent | +5.1 / +0.4% | +1.9 / -0.6% | -7.1 / -8.1% | 0.0 / -1.3% |

The upload's quartiles span 15-25% on x86_64, so its changes there are noise. The runner's x86_64
binary grows by 188 KB (+2.9%) with `opt-level` 2 and 225 KB (+3.5%) with 3.

- **`opt-level` 2 or 3** saves 3-7% of the CPU of a small request, a few microseconds of one that
  costs 26-72 µs, and nothing on bulk transfers, where ring's assembly does the work. Not worth
  3% of the binary: it stays `"s"`.
- **mimalloc** (MIT, built by `zig cc` with its own C) is faster with large blocks in flight
  (uploads, concurrent downloads) and slower for small requests and handshakes. Mixed, and a C
  dependency more: not taken. **Zig's `smp_allocator`**, through a C ABI function the runner would
  export, changed nothing measurable; it would also fold Rust's heap into Zig's accounting
  (`zr_net_heap_bytes`). Not taken. musl's malloc stays, with `alloc.rs`'s cache of large blocks.
- **PGO** (below) is the one that pays on small requests.

### PGO and BOLT

**Rust PGO works with the pinned toolchain**: `llvm-profdata` from the `llvm-tools` component of
the same release (LLVM 23.1.1, `channel-rust-1.99.1.toml`) and `libprofiler_builtins` in the musl
targets' std. The one snag is `zig cc` refusing rustc's `-u __llvm_profile_runtime` for an
executable (a wrapper passing `-Wl,-u,...` fixed it); for the runner the archive is linked by Zig,
which would need the symbol forced undefined in `build.zig`. Trained and measured on the same
benchmark (so the best case), PGO cut 12% off small requests and 5% off handshakes on x86_64, and
grew the example binary by 410 KB (+21%). Taking it means a profile from a real workload kept with
the source, regenerated when the code or Rust moves, and a stale one silently costs the gain:
not taken for now. Zig 0.17 has no PGO for Zig code.

**BOLT runs on the runner's static PIE**: Zig 0.17 links with `--emit-relocs`
(`link_emit_relocs`), and Ubuntu's `llvm-bolt` 21 rewrites the binary, which runs. But it needs a
profile of taken branches (LBR, or Arm's BRBE or SPE), which neither guest has; from plain
samples (`perf2bolt -nl`) its layout made the branchy paths slower (expressions +5.9%, YAML +15%,
glob +13%, masking +14%; the SHA and the decoders unchanged). Not feasible without an LBR-capable
machine to profile on, and the release is built on CI's.
