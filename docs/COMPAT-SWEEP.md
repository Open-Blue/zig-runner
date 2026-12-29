# Compatibility sweep

Eleven open-source repositories' own CI workflows, unchanged, run on zig-runner to find what
does not work natively. The first run (2026-12-19, runner 9ecfd399) is at the end. Each rerun,
against the fixes aimed at the gaps of the one before, comes above it, the latest first.

## Fifth rerun, 2026-12-27 (before v1.3.0)

The same eleven repositories, commits and settings as the fourth rerun, on zr-test2. The runner was
444db2a7: main at beafefd3 with #962 and #967, which merged after it. The gaps the fourth rerun
ranked were closed by then: `docker images` filters (#919), `docker run -t`, ports under another
number and bind mounts (#920).

### Per repository

Linux jobs only, as passed / failed / cancelled / skipped. "Before" is the fourth rerun.

| Repo | Before | After | What changed |
|---|---|---|---|
| chalk | 2 / 0 / 0 / 0 | 2 / 0 / 0 / 0 | |
| itsdangerous | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| chi | 4 / 0 / 0 / 0 | 4 / 0 / 0 / 0 | |
| pgmgr | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | in a run of its own: gson held both runners until the time was up |
| zig-clap | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| anyhow | 9 / 2 / 0 / 0 | 9 / 2 / 0 / 0 | |
| gson | 7 / 1 / 1 / 0 | 1 / 1 / 4 / 0, 3 not finished | the first jobs ran beside the pre-warm, and all were short of memory (below) |
| gson, 3.5 GB | 9 / 0 / 0 / 0 | 9 / 0 / 0 / 0 | |
| node-postgres | 10 / 1 / 0 / 0, 1 not finished | 7 / 5 / 0 / 0 | all ended within the cap; the suite's own time limits, beside another job |
| node-postgres, one job at a time | 10 / 2 / 0 / 0 | 11 / 1 / 0 / 0 | |
| whoami | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| podinfo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| http-https-echo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | no handler, by design |
| http-https-echo, qemu-aarch64 registered | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | the repository's `tests.sh` passes for the first time; the job fails later, at a step for GitHub's code scanning |
| **All, default settings** | **50 / 7 / 1 / 0, 1 not finished** | **41 / 11 / 4 / 0, 3 not finished** | 59 jobs |

The default settings did worse than before, for gson and node-postgres alone, and both by load on
this 6 GB, 4-CPU VM. With each at the settings that suit it (gson at 3.5 GB, node-postgres one job
at a time) 53 of the 59 pass.

### What still fails

| Repo, job | Cause | Whose |
|---|---|---|
| gson at 2.0 GB, on a new store | the pre-warm built Zig's seed while two Maven builds started, in one shared total. The stall check stopped JDK 17, and fail-fast cancelled four | zig-runner gap, fixed in #972: the pre-warm gives way to jobs that are short of memory. Two builds of unknown size can still be too much for 2.0 GB |
| node-postgres: five jobs, two at a time | four ran past the suite's own limits of 2 s and 5 s, a different test each time. Node.js 26 x PostgreSQL 17 aborted in libuv (`uv__finish_close`) in pg-native's test | the repository's timing-sensitive tests. The abort did not come back |
| node-postgres: Node.js 26 x PostgreSQL 17, one at a time | `Timeout of 2000ms exceeded` in pg-native's test. The other eleven passed, with the other four of the row above | the same |
| anyhow: Documentation, Outdated; podinfo: test | `gh attestation verify` asks api.github.com with the instance's token: HTTP 401 | Gitea difference (harness) |
| http-https-echo, with the handler | the upload of the scan's result (SARIF) gets a 404 from Gitea, which has no code scanning | Gitea difference |
| http-https-echo, without it | no arm64 handler on the host | the operator's to register |
| whoami: Main Process | golangci-lint built with Go 1.26, on Go `stable` (1.27) | repository's own (toolchain drift) |

The sweep now waits until the store is ready before it pushes the first repository, when it was
asked to pre-warm (`ZR_SWEEP_PREWARM=true`): the first ones had been measuring the cold start.

### A second group: fourteen new repositories

Chosen for what the first eleven do not use: other languages, services, setup actions, containers.
Linux jobs only, at the commits of the day.

| Repo | What it adds | Result | What failed, and whose |
|---|---|---|---|
| plug | Elixir | 2 of 2 pass | |
| Slim | PHP | 9 of 9 pass | |
| flask | Python, uv | 10 of 10 pass | |
| channels_redis | a Redis service | 6 of 6 pass | |
| mojo | Perl | 7 of 7 pass | |
| sidekiq | Ruby, Redis and other services | 16 of 16 pass | |
| hono | Bun, Deno, workerd | 6 pass, 4 fail | `workerd` hung on a home folder it could not write: zig-runner gap, fixed in #977. The four are Gitea differences |
| go-sql-driver/mysql | a database started by an action | 2 pass; in all 5 MySQL jobs the test suite passes, then the coverage upload fails | `mysqld` was gone in the step after the one that started it: zig-runner gap, fixed (#978). coveralls.io does not know the test copy of the repository. MariaDB: its client wanted `libncurses.so.6`, which the image has since v1.4.0; the three that finished in the rerun pass the suite and stop at the upload too. The lockfile job asks api.github.com with the instance's token |
| hiredis | job containers, a VM action | RockyLinux 8 passes | Ubuntu: packages.redis.io answers our network with 403. The CMake jobs: the instance's token |
| FluentValidation | .NET | passes since v1.4.0 | wanted PowerShell, which the default image now has. Its Windows job has no runner here |
| alpine | a browser under Xvfb | passes since the image has a browser's libraries | wanted Xvfb (in the image since v1.4.0), then the libraries Cypress links |
| go-redis, end to end | Docker Compose | fails | wants Docker Compose, which the default image does not have |
| fmt | C++ compilers of an older Ubuntu | fails | wants clang-11 of Ubuntu 22.04 on a 24.04 image |
| hlint | Haskell | not finished in an hour | a long build on a small VM |

### Ranked, what is left

1. **Tools GitHub's image has and the default image does not:** Docker Compose. PowerShell,
   Xvfb and `libncurses6` came with v1.4.0, and a browser's libraries, a JDK, Clang, CMake and 25
   small tools after it.
2. **Ubuntu 22.04**, which fmt's job asks for: `container: ubuntu:22.04`. (26.04, which GitHub's
   `ubuntu-latest` now is, came after v1.4.0.)
3. The memory of a cold start on a small machine.

## Fourth rerun, 2026-12-25 (the MLP check, a third time)

The same eleven repositories, commits, script and settings as the third rerun, on zr-test2: Gitea
28.3.0, root, native backend, the per-job Docker API, 2 jobs at once, a 4 GB runner container,
`ZR_SWEEP_PREWARM=true` (`native store ready in 221.1 s`). The runner was built from main at
22532f8a (`zig-runner e2e-22532f8`), x86_64 musl ReleaseSafe, as `e2e.sh build` builds it. The
fixes since the third rerun are the four gaps it ranked:

- the seeds' use-after-free (#896);
- a service's clients seen from the bridge, not the loopback (#907);
- buildx's git info for provenance (#904);
- a thrash at the jobs' shared total stopped (#905).

As before, gson ran again with a 3.5 GB limit (`ZR_SWEEP_MEMORY=5g ZR_SWEEP_JOB_MB=3584`), and
http-https-echo with QEMU's arm64 handler registered on the host (`tonistiigi/binfmt --install
arm64`, removed afterwards with `echo -1 > /proc/sys/fs/binfmt_misc/qemu-aarch64`). Two later
builds ran one repository each:

- gson at 3.5 GB on main at 5de30b5, with #918: the memory gate counts the jobs' shared total.
- http-https-echo with the handler, on #919: `docker images` takes filters.

### Per repository

Linux jobs only, as passed / failed / cancelled / skipped, and "not run" for jobs no runner took.
"Before" is the third rerun. anyhow's `pre_ci` caller entry is not counted, as before.

| Repo | Before | After | What changed |
|---|---|---|---|
| chalk | 2 / 0 / 0 / 0 | 2 / 0 / 0 / 0 | |
| itsdangerous | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| chi | 4 / 0 / 0 / 0 | 4 / 0 / 0 / 0 | |
| anyhow | 9 / 2 / 0 / 0 | 9 / 2 / 0 / 0 | |
| gson | 7 / 1 / 1 / 0 | 7 / 1 / 1 / 0 | GraalVM JDK 21 stalled at 2.0 GB again, and was stopped by the stall check |
| gson, 3.5 GB | 0 / 0 / 0 / 0, 9 not finished | 4 / 1 / 4 / 0 | the thrash at the shared total is stopped now (#905): JDK 17 after 122 s, and fail-fast cancelled four |
| gson, 3.5 GB, with #918 | | 9 / 0 / 0 / 0 | the gate held jobs back while the total was short; nothing stalled |
| node-postgres | 1 / 11 / 0 / 0 | 10 / 1 / 0 / 0, 1 not finished | the SCRAM tests pass (#907). PostgreSQL 13 failed two load tests' 2 s timeouts; Node 26 x PostgreSQL 18 passed at 02:13, after the sweep's 2400 s |
| pgmgr | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| whoami | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| http-https-echo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | no handler: setup-qemu's line, by design |
| http-https-echo, qemu-aarch64 registered | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | build-push-action passes now (#904); the repository's `tests.sh` asks `docker images -q`, which the API refused |
| http-https-echo, qemu-aarch64 registered, with #919 | | 0 / 1 / 0 / 0 | the image check passes now; tests.sh's first `docker run -d -t` is refused (#920) |
| zig-clap, 2 jobs at once | 3 / 0 / 0 / 0, 3 not run | 6 / 0 / 0 / 0 | no crash (#896), with the same `kind=zig_seed what=not_seeded version=0.18.0-dev.1708` line |
| podinfo | 0 / 0 / 0 / 0, 1 not run | 0 / 1 / 0 / 0 | reached; fails at `gh attestation verify`, as anyhow does |
| **All, default settings** | **38 / 16 / 1 / 0, 4 not run** | **50 / 7 / 1 / 0, 1 not finished** | 59 jobs |

The disk reached the store's floor (10%, 7828 MiB) twice, late in the run. The store evicted 277
and 672 MiB of layers, and no job failed for it.

### What still fails

| Repo, job | Cause | Whose | Evidence (log line) |
|---|---|---|---|
| http-https-echo: build, qemu-aarch64 registered, with #919 | `tests.sh` starts each test's server with `docker run -d ... -t`, and the API refuses a TTY | zig-runner gap (new: Docker API, #920) | `docker: Error response from daemon: not supported by zig-runner yet: a container with a TTY (docker run -t); run it without -t` |
| http-https-echo: build, qemu-aarch64 registered | the repository's `tests.sh` checks that its image was built with `docker images -q mendhak/http-https-echo:testing 2> /dev/null`, which sends a `reference` filter. The API answered any filter 501, so the empty answer read as no image | zig-runner gap (new: Docker API, image filters); fixed in #919 | `Docker image mendhak/http-https-echo:testing not found. Exiting.`, after `docker images` listed `mendhak/http-https-echo   testing   c43ae3005c07` |
| node-postgres: Node.js 26 x PostgreSQL 13 | pg-native's two load tests did not finish within mocha's 2 s, beside another job on the 4-CPU VM. The other eleven jobs passed them | the repository's timing-sensitive tests (below) | `1) Load tests single client and many queries: Error: Timeout of 2000ms exceeded.` |
| gson: GraalVM Native Image test (JDK 21), at 2.0 GB; JDK 25 cancelled | native-image needs more than the jobs' 2.0 GB; at 3.5 GB both pass | harness (a 4 GB runner on a 6 GB VM) | `The job stalled at its memory limit (2.0 GB, RUNNER_NATIVE_MEMORY_MAX_MB) for 121 s: its processes spent 50% of that time waiting for memory, with nothing killed, so the step was stopped.` |
| gson at 3.5 GB, without #918: Build on JDK 17, and four cancelled | the two first Maven builds and the pre-warm's seed build filled the shared 3.5 GB (`jobs=3`). The stall check now stops the youngest, and says why. The gate admitted both, since it did not count the shared total; #918 makes it | zig-runner gap, fixed in #918 | `warn: kind=step_memory_stall_total step=3 window_s=122 full_pct=50 peak_mb=1526 total_mb=3584 jobs=3 younger=0`, and `The jobs stalled at their shared memory limit (3.5 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB) for 122 s` |
| anyhow: Documentation, Outdated; podinfo: test | `gh attestation verify` asks api.github.com with the instance's token | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/fluxcd/attestations/...)` (podinfo's Flux Schema CLI step), and the same for dtolnay |
| whoami: Main Process | golangci-lint built with Go 1.26, on Go `stable` (1.27) | repository's own (toolchain drift) | `panic: file requires newer Go version go1.27 (application built with go1.26)` |

All four fixes held:

- zig-clap ran its six jobs with the seed that cannot be downloaded in its tool cache.
- node-postgres's suites passed their SCRAM tests (`can connect using sasl/scram with channel
  binding disabled ✔`).
- With the handler, build-push-action's `docker buildx build` built the image.
- gson's thrash at 3.5 GB ended in two minutes with the reason in the log, where the third rerun's
  hung for the 40 minutes the sweep allows.

node-postgres ran once more alone, one job at a time (`ZR_SWEEP_RUNNERS=1 ZR_SWEEP_MAX=5400`, on
main at 5de30b5). PostgreSQL 13 passed its load tests, and all twelve jobs ended within the cap. Two
other jobs then failed, each in a pg-pool test that times itself:

- Node.js 20: `events: emits acquire every time a client is acquired` (`expected 19 to equal 20`,
  counted in a `setTimeout`).
- Node.js 22: `idle timeout: keeps old behavior when allowExitOnIdle option is not set` (one
  `removed` line too many).

Both jobs had passed in the sweep. Across the two runs every job passed at least once, and a
different timing test failed each time. These are the suite's own races on a 4-CPU VM, not a gap of
the runner's.

Seen but failing nothing: setup-qemu's image cache still warns `not supported by zig-runner yet:
GET /images/get`. anyhow's `pre_ci` is refused by name (`This runner does not run jobs from
'schedule' events`), as before.

The sweep's 2400 s per repository is short for node-postgres at two jobs at once. Its twelve jobs
also wait their turn at the memory gate (`job 44 waited 154075 ms for room in memory`). The last job
passed three minutes after the cap, and is counted above as not finished.

### Ranked, what is left

1. **`docker images` with a filter** (http-https-echo): fixed in #919. With it, the repository's tests reach their first container.
2. **`docker run -t`** (http-https-echo, #920): a container with a TTY, on 22 of `tests.sh`'s 25
   `docker run`s. Behind it are a port published under another number (`-p 8080:8888`) and a bind
   mount (`-v`), both already on the stage plan.
3. **Memory** on this 6 GB VM: gson's native-image needs more than the jobs' 2.0 GB (the harness's
   size, not a runner gap). At 3.5 GB, with #918, gson passes 9 of 9.

The Gitea differences (`gh attestation verify` needs a github.com token; upload-artifact v4+ is
refused) and the method's limits below remain, and so does whoami's own failure.

The MLP's bar, a real repository's CI working natively unchanged, is met by 50 of the 59 eligible
Linux jobs (38 in the third rerun), and by 51 counting node-postgres's job that passed after the
cap. By repository it is met by 5 of the 11 (chalk, itsdangerous, chi, pgmgr, zig-clap), up from 4.
gson meets it at 3.5 GB with #918. node-postgres is one load test's timing from the bar, anyhow and
podinfo a github.com token, and http-https-echo the operator's QEMU handlers and #920. whoami's
failure is its own.

## Third rerun, 2026-12-22 (the MLP check, again)

The same eleven repositories, commits, script and settings as the second rerun, on zr-test2 with a
fresh store (47 GB free at the start): Gitea 28.3.0, root, native backend, the per-job Docker API, 2
jobs at once, a 4 GB runner container, `ZR_SWEEP_PREWARM=true` (`native store ready in 202.8 s`).
The runner was built from main at c5378d3b (`zig-runner e2e-c5378d3b`), x86_64 musl ReleaseSafe, as
`e2e.sh build` builds it. The fixes since the second rerun are the three gaps it ranked: health
checks on Docker's schedule (ce70d245), services and API containers without `no_new_privs` on a
root runner (55f3e179, #868), and buildx's provenance context taken by the builder (eaedbfe3).
As before, gson ran again with a 3.5 GB limit (`ZR_SWEEP_MEMORY=5g ZR_SWEEP_JOB_MB=3584`), and
http-https-echo with QEMU's arm64 handler registered on the host (`tonistiigi/binfmt --install
arm64`, removed afterwards with `echo -1 > /proc/sys/fs/binfmt_misc/qemu-aarch64`). gson at 3.5 GB
hung, and was run once more (2026-12-25) with its memory sampled every 30 s.

### Per repository

Linux jobs only, as passed / failed / cancelled / skipped, and "not run" for jobs no runner took.
"Before" is the second rerun. anyhow's `pre_ci` caller entry is not counted, as before.

| Repo | Before | After | What changed |
|---|---|---|---|
| chalk | 2 / 0 / 0 / 0 | 2 / 0 / 0 / 0 | |
| itsdangerous | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| chi | 4 / 0 / 0 / 0 | 4 / 0 / 0 / 0 | |
| anyhow | 9 / 2 / 0 / 0 | 9 / 2 / 0 / 0 | |
| gson | 7 / 1 / 1 / 0 | 7 / 1 / 1 / 0 | GraalVM JDK 21 stalled at the 2.0 GB, and was stopped by the stall check (#854) |
| gson, 3.5 GB | 9 / 0 / 0 / 0 | 0 / 0 / 0 / 0, 9 not finished | twice: the first two jobs thrashed at the jobs' shared 3.5 GB, with the pre-warm's Zig seed build beside them, and never ended (below) |
| node-postgres | 1 / 11 / 0 / 0 | 1 / 11 / 0 / 0 | the services start and are ready on Docker's schedule now; all 11 fail later, at one SCRAM test |
| pgmgr | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| whoami | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| http-https-echo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | no handler: setup-qemu's line, by design |
| http-https-echo, qemu-aarch64 registered | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | setup-buildx passes now; build-push-action refuses buildx's git info |
| zig-clap, 2 jobs at once | 6 / 0 / 0 / 0 | 3 / 0 / 0 / 0, 3 not run | the runner crashed (segfault) as the fourth job started |
| podinfo | 0 / 1 / 0 / 0 | 0 / 0 / 0 / 0, 1 not run | not reached: no runner after the crash |
| **All, default settings** | **41 / 17 / 1 / 0** | **38 / 16 / 1 / 0, 4 not run** | 59 jobs |

The disk did not reach the store's floor (10%) in any invocation; 48 GB were free at the end.

### What still fails

| Repo, job | Cause | Whose | Evidence (log line) |
|---|---|---|---|
| zig-clap: test (ReleaseSmall), examples, lint; podinfo: test | the runner process crashed: a use-after-free of the Zig seeds' "unverified" list (below), so no runner was left to take these jobs | zig-runner gap (new, a crash) | `Segmentation fault at address 0x7fe5311a32e0` ... `src/native/volumes.zig:904:31: ... in plan`, after `warn: kind=zig_seed what=not_seeded version=0.18.0-dev.1708 url=https://ziglang.org/builds/zig-x86_64-linux-0.18.0-dev.1708.tar.xz err=HttpStatus` |
| node-postgres: all 11 Node x PostgreSQL jobs | a service shares the job's network namespace, so a step's `localhost:5432` reaches postgres from 127.0.0.1, which the image's initdb rules trust: no password is asked, no SASL exchange happens, and the test that checks for SCRAM-SHA-256 fails. On Docker the connection comes from the bridge, and the image's `host all all all md5` rule applies | zig-runner gap (new: services' network) | `can connect using sasl/scram with channel binding disabled FAILED!` and `AssertionError [ERR_ASSERTION]: Should be using SCRAM-SHA-256 (no channel binding) for authentication`. The image's pg_hba.conf after init has `host all all 127.0.0.1/32 trust`, `host all all ::1/128 trust`, then `host all all all md5` |
| gson at 3.5 GB: Build on JDK 11 and 17, and the 7 queued behind them | the two Maven builds (about 1.35 GB each) and the pre-warm's Zig seed build (`zig build --help`, about 0.8 GB) filled the jobs' shared 3.5 GB. Nothing was killed, and nothing progressed for 40 minutes. The stall check watches a job's own limit, and neither job was near its own | zig-runner gap (new: the stall check misses the shared total); harness timing (gson first, alongside the pre-warm) | the jobs' cgroup: `cur=3568M max=3758096384 events=... high 5936417 max 627 ... oom_kill 0`, PSI `full avg300=57.73`; each job `cur=1396M` and `cur=1354M` of `max=3758096384`. The last line of the log was `T E S T S`, then `compat-sweep: gson: still going after 2400 s` |
| gson: GraalVM Native Image test (JDK 21), at 2.0 GB; JDK 25 cancelled | native-image needs more than the jobs' 2.0 GB | harness (a 4 GB runner on a 6 GB VM) | `The job stalled at its memory limit (2.0 GB, RUNNER_NATIVE_MEMORY_MAX_MB) for 121 s: its processes spent 51% of that time waiting for memory, with nothing killed, so the step was stopped. The job's memory peak was 2042 MB.` |
| http-https-echo: build, qemu-aarch64 registered | build-push-action's `docker buildx build` sends buildx's git info for provenance as frontend options (`vcs:localdir:dockerfile`, with `vcs:localdir:context`, `vcs:source`, `vcs:revision`), and the Dockerfile frontend refuses any option it does not know | zig-runner gap (new: Docker API, buildx's git info) | `ERROR: failed to build: failed to solve: not supported by zig-runner yet: the build option vcs:localdir:dockerfile` |
| http-https-echo: build, no handler on the host | setup-qemu: no QEMU handler registered | the operator's (by design) | `zig-runner: QEMU's binfmt handlers are not on this host for any platform but this machine's own (none registered) ...` |
| anyhow: Documentation, Outdated | `gh attestation verify` asks api.github.com with the instance's token | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/dtolnay/attestations/...)` |
| whoami: Main Process | golangci-lint built with Go 1.26, on Go `stable` (1.27) | repository's own (toolchain drift) | `panic: file requires newer Go version go1.27 (application built with go1.26)` |

The three fixes held. node-postgres's services were ready one interval after their start
(`Waiting for all services to be ready` at 04:23:07.89, `postgres service is healthy.` at
04:23:17.94). The init script's `sudo` ran, with no `no new privileges` line in any log. The first
step's `psql` created its roles. Then each job ran its suites (80, 77 and 88 tests passing) up to the
SCRAM test. With the handler, setup-buildx's `docker-container` builder started
(`"driver": "docker-container"`, `"status": "running"`).

Seen but failing nothing: setup-qemu's image cache still warns `not supported by zig-runner yet:
GET /images/get`. anyhow's Rust nightly passed with a failed `actions/upload-artifact@v7` step (Bun
could not load the action, `Cannot use import statement with CommonJS-only features`, and the
runner ran it with Node), which Gitea refuses: `upload-artifact@v4+ ... are not currently supported
on GHES` (a Gitea difference). gson's cancelled JDK 25 job still says only `Unable to resolve action
graalvm/setup-graalvm@d6eca259...:`, with nothing after the colon.

The sweep's wait counts the runner's request lines as progress. A job's heartbeat
(`UpdateTask`, a few a second) is one, so a hung job runs to `ZR_SWEEP_MAX` (2400 s) instead of
the 180 s quiet limit. That is the harness's own flaw. Fixed since by #923: none of the runner's requests to the instance count
as progress now, and a target may have a longer maximum of its own (node-postgres, 3600 s).

#### The crash (zig-clap)

`zig_release.Registry.forJob` verifies the Zig versions that `discover` queued from a `repo` job's
tool cache. It joins them into `todo` in the job's own arena, and `resolve` splits that string with
`versions`, whose items are slices of it. A version that fails to download goes into `unverified`
as one of those slices, and `Registry.add` keeps it in the registry, which outlives the job. In the
crash, job 54 found `0.18.0-dev.1708` in its tool cache (`Zig seed: 0.18.0-dev.1708 found in a tool
cache, to be verified`), and job 55 verified it. The dev build is no longer on ziglang.org, so the
download got `HttpStatus`. Job 55's note printed while its arena lived (`not seeded from Zig
0.18.0-dev.1708: its tarball's signature was not verified`), and then job 55 ended. Job 56 copied
the registry's list, which now pointed into freed memory, and `volumes.zig:904`
(`std.mem.join(arena, ", ", opts.zig_seeds_unverified)`) faulted, taking both runners down. A verified
seed is safe because `checkDigests` dupes its version (`zig_release.zig:119`). The unverified ones
need the same copy into `r.gpa`. Also, `forJob` takes the queued copies out of `inflight` without
freeing them. The path has been reachable since e531a53d (2026-12-20, after the second rerun's
build), which made native's tool-tree check feed `discover` again. Any trusted job whose tool cache
holds a Zig version that cannot be downloaded (a dev build that is gone) crashes the next job's
runner.

Fixed since by #896, which was found from ThreadSanitizer's leak report on the same path. The registry now keeps its
own copies of the seeds and unverified versions (`Registry.add`), `resolve` works in a scratch arena, and
`inflight`'s copies are freed.

#### The services' network (node-postgres)

`native/services.zig` runs a service in the job's own network namespace, and a step reaches it on
`localhost` at each published port (docs/native-backend.md, P6). The server therefore sees a step's
connection coming from its own loopback. Docker publishes a port through its bridge, so there the
server sees the gateway's address. Any image whose access rules trust the loopback behaves
differently on the runner. The official postgres image's initdb keeps `trust` for
127.0.0.1/32 and ::1/128, so on the runner every TCP client is let in without a password. A suite
that checks authentication (SCRAM, md5, a wrong password refused) fails. A suite that only connects
passes, which is why pgmgr passed.

#### The thrash at the shared total (gson, 3.5 GB)

`native/memory_stall.zig` stops a step when the job's own cgroup spent at least half of 120 s with
`full` memory pressure and its own limit was being reached (`memory.events` `max`, or `high` at the
reclaim point). Here the limit being reached was the parent's: `zr.slice/jobs`, all jobs' total
(`RUNNER_NATIVE_MEMORY_TOTAL_MB`). A job's `memory.events` counts its own and its descendants'
events, not its parent's, so neither job's count moved, and the check never fired. The pre-warm's
Zig seed build runs in a cgroup under the same total. In a gson-only invocation it was still
building when gson's first two jobs started, and it took 0.8 GB of the 3.5 GB. The memory gate had
no learned sizes yet (a fresh store) and admitted both jobs. In the second rerun's gson pass the same
settings passed 9 of 9.

### Ranked, what is left

1. **The runner crashes after a Zig seed fails to verify** (zig-clap, and podinfo unreached). A
   use-after-free in `zig_release.Registry.forJob`'s unverified versions takes the whole process
   down. It is a regression since the second rerun, and any repository using a Zig dev build
   (`mlugg/setup-zig` with a nightly) can hit it.
2. **A service sees its clients on the loopback** (node-postgres, all 11). Images that trust the
   loopback skip authentication, which Docker would apply. postgres is the most common `services:`
   image, and its initdb defaults do exactly this.
3. **A thrash at the jobs' shared total is not stopped** (gson at 3.5 GB). The stall check judges
   only a job's own limit. When the total is what is reached, the jobs hang until their timeout
   (gson sets none, so six hours), and nothing in the log says why. The pre-warm's seed build in
   the same total, beside the first jobs, made it likelier here.
4. **buildx's git info for provenance** (`vcs:*` frontend options) is refused by the Dockerfile
   frontend (http-https-echo, once the host has QEMU's handlers). It is metadata for provenance,
   as the provenance context in eaedbfe3 was.
5. **Memory** on this 6 GB VM: gson's native-image needs more than the jobs' 2.0 GB (the harness's
   size, not a runner gap).

The Gitea differences (`gh attestation verify` needs a github.com token; upload-artifact v4+ is
refused) and the method's limits below remain, and so does whoami's own failure.

The MLP's bar, a real repository's CI working natively unchanged, is met by 38 of the 59 eligible
Linux jobs (41 in the second rerun, 43 there with gson at 3.5 GB). By repository it is met by 4 of
the 11 (chalk, itsdangerous, chi, pgmgr), down from 6: zig-clap lost its last three jobs to gap 1,
and gson at 3.5 GB lost all nine to gap 3. anyhow would meet it but for a github.com token, and
podinfo was not reached. node-postgres is one runner gap from the bar (2), http-https-echo an
operator step and gap 4 (with build-push-action's later steps not yet reached), and whoami's
failure is its own.

## Second rerun, 2026-12-20 (the MLP check)

The same eleven repositories, commits, script and settings as the first rerun, in one invocation
on zr-test2 with a fresh store (18 GB free at the start): Gitea 28.3.0, root, native backend, the
per-job Docker API, 2 jobs at once, a 4 GB runner container, `ZR_SWEEP_PREWARM=true` (`native store
ready in 183.6 s`). The runner was built from main at e4135837 (`zig-runner e2e-e4135837`), x86_64
musl ReleaseSafe, as `e2e.sh build` builds it. The fixes since the first rerun: #850 (the store's
disk floor evicts what jobs used, and a full disk is said to be one), #851 (libpq-dev, zlib1g-dev,
libssl-dev, libffi-dev, libyaml-dev and libsqlite3-dev in the default image; setup-qemu's
`tonistiigi/binfmt` answered from the host's binfmt handlers). gson ran again with a 3.5 GB limit
(`ZR_SWEEP_MEMORY=5g ZR_SWEEP_JOB_MB=3584`), and http-https-echo with and without QEMU's arm64
handler registered on the host (below).

### Per repository

Linux jobs only, as passed / failed / cancelled / skipped. "Before" is the first rerun. anyhow's
`pre_ci` caller entry (Gitea lists the reusable workflow's call as a job of its own, with no labels)
is not counted, as before.

| Repo | Before | After | What changed |
|---|---|---|---|
| chalk | 2 / 0 / 0 / 0 | 2 / 0 / 0 / 0 | |
| itsdangerous | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| chi | 4 / 0 / 0 / 0 | 4 / 0 / 0 / 0 | |
| anyhow | 9 / 2 / 0 / 0 | 9 / 2 / 0 / 0 | |
| gson | 2 / 2 / 5 / 0 | 7 / 1 / 1 / 0 | GraalVM JDK 21 ran out of the 2.0 GB; the five JDK builds passed in it this time |
| gson, 3.5 GB | 7 / 1 / 1 / 0 | 9 / 0 / 0 / 0 | native-image links `-lz` (zlib1g-dev, #851) |
| node-postgres | 0 / 1 / 0 / 11 | 1 / 11 / 0 / 0 | lint builds libpq's module (libpq-dev, #851); the 11 `services:` jobs ran, and failed |
| pgmgr | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | in the same invocation: `postgres:15` pulled, the disk held (#850) |
| whoami | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| http-https-echo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | setup-qemu fails with the runner's one line (no handlers) |
| zig-clap, 2 jobs at once | 6 / 0 / 0 / 0 | 6 / 0 / 0 / 0 | |
| podinfo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| **All, default settings** | **35 / 8 / 5 / 11** | **41 / 17 / 1 / 0** | 59 jobs, none skipped: no gap hides another now |

With gson at 3.5 GB, 43 of the 59 pass.

### The disk (#850)

The disk did not fill. The store went under its floor (`RUNNER_NATIVE_MIN_FREE_PCT`, 10%: 7828
MiB) 23 times, said so each time, evicted (14.8 GB in all: layers, blobs and cache entries no
running job held) and said when it was back above. Once, during gson, the jobs' own writes took the disk to
2358 MiB free (`still under its floor ... nothing could be freed: what is left of the store is
held by running jobs`); it came back when they ended. No pull or write failed, and the host had
18 GB free at the end, as at the start.

### QEMU's binfmt handlers (#851)

Without handlers, setup-qemu fails at `--install all` with the runner's line:
`zig-runner: QEMU's binfmt handlers are not on this host for any platform but this machine's own
(none registered), and a job does not register them (docker run --privileged): an operator
registers them on the host once, with the F flag: ...`.

The first run with the handler registered (`tonistiigi/binfmt --install arm64` on the host, flags
`POCF`) failed the same way: the runner's container had no `binfmt_misc` mounted in its `/proc`, so
it saw no handlers. The script now mounts it there, as an installed runner sees the host's (a
privileged container is in the host's user namespace, so it is the host's table). Then, without a
handler, the same line again; with one, setup-qemu passed:

```
installing: arm64 already registered on this host (qemu-aarch64, flag F): OK
{"supported":["linux/amd64","linux/arm64"],"emulators":["qemu-aarch64"]}
```

and the job failed at the next step, docker/setup-buildx-action (`driver: docker-container`):
buildx copies a GitHub Actions provenance context into the builder's `/etc/buildkit`, and the
stand-in builder takes only a config that sets nothing (docs/docker-api.md, 5b):
`not supported by zig-runner yet: a BuildKit config for the builder
(/etc/buildkit/provenance.d/github_actions_context.json: buildkitd-config, buildkitd-config-inline):
its BuildKit is the runner's own, which takes no settings`. build-push-action was not reached. The
handler was removed afterwards (`echo -1 > /proc/sys/fs/binfmt_misc/qemu-aarch64`).

### What still fails

| Repo, job | Cause | Whose | Evidence (log line) |
|---|---|---|---|
| node-postgres: 9 of the 11 Node x PostgreSQL jobs | the service was called healthy 0.9 s after its start, while the image's entrypoint still ran its init server, which listens on its Unix socket only; the first step's `psql` over TCP was refused | zig-runner gap (health checks) | `postgres service is healthy.` then `psql: error: connection to server at "localhost" (127.0.0.1), port 5432 failed: Connection refused` |
| node-postgres: the other 2 (PostgreSQL 15, 16), and the 9 after their step failed | the image (`railwayapp-templates/postgres-ssl`) runs `sudo` in its init script (`init-ssl.sh`), and a service container has `no_new_privs`, which Docker does not set: the entrypoint exits | zig-runner gap (service containers) | `sudo: The "no new privileges" flag is set, which prevents sudo from running as root.` and `Failed to initialize, postgres service ended before it was ready, with exit code 1.` |
| gson: GraalVM Native Image test (JDK 21), at 2.0 GB; JDK 25 cancelled | native-image needs more than the jobs' 2.0 GB | harness (a 4 GB runner on a 6 GB VM) | `All native jobs together reached their memory limit (2.0 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB): the kernel killed 5 process(es)`. All 9 pass at 3.5 GB |
| http-https-echo: build, no handler on the host | setup-qemu: no QEMU handler registered | the operator's (by design) | the runner's line above |
| http-https-echo: build, qemu-aarch64 registered | setup-buildx's `docker-container` builder gets buildx's GitHub provenance context, a file the stand-in builder refuses | zig-runner gap (Docker API, 5b) | `not supported by zig-runner yet: a BuildKit config for the builder (/etc/buildkit/provenance.d/github_actions_context.json: ...)` |
| anyhow: Documentation, Outdated | `gh attestation verify` asks api.github.com with the instance's token | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/dtolnay/attestations/...)` |
| podinfo: test | the same, in fluxcd's flux-schema setup | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/fluxcd/attestations/...)` |
| whoami: Main Process | golangci-lint built with Go 1.26, on Go `stable` (1.27) | repository's own (toolchain drift) | `panic: file requires newer Go version go1.27 (application built with go1.26)` |

Seen but failing nothing: setup-qemu's image cache still warns `not supported by zig-runner yet:
GET /images/get` (`docker save`). When fail-fast cancelled gson's GraalVM JDK 25 job while "Set up
job" downloaded its action, the job's one error line was `Unable to resolve action
graalvm/setup-graalvm@d6eca259...:` with nothing after the colon, not that the job was cancelled.

How the node-postgres jobs failed, in order: the runner tries a health command sooner than
Docker's first interval (`native/health.zig`: from 10 ms, doubling up to the interval, so a
database up after two seconds is ready after two seconds). The official postgres entrypoint first
runs a temporary server for its init scripts, listening on its Unix socket only, and `pg_isready`
(Unix socket, the default) answered it: `healthy` 0.9 s after the start. The job's first step then
reached `localhost:5432` before any server listened there. Docker, with the workflow's
`--health-interval 10s`, would have checked first after ten seconds. Then the init script's `sudo`
failed and the container exited, so even a later step would have found no server. Either gap alone
fails these jobs. `services:` with a `ghcr.io` image, `ports: 5432:5432` and `options: --health-*`
were otherwise served.

### Ranked, what is left

1. **A health check passes from an entrypoint's temporary server** (node-postgres, 9 jobs). Every
   `postgres` service with `--health-cmd pg_isready`, the most common services pattern, can be
   called ready during its init, and a first step that connects at once is refused (pgmgr's
   first connection comes after its Go setup, and it passed). Docker's schedule (the first check
   after the interval, or `--health-start-interval` in the start period), or no success counted
   before the container's ports listen, would close it.
2. **A service container's `no_new_privs`** (node-postgres, all 11): an image whose entrypoint uses
   `sudo` or another setuid program cannot work. A step's runner user is exempt on a root runner
   (its `sudo` reaches only the job's own root); the services and the Docker API's containers are
   not.
3. **buildx's provenance context in the `docker-container` builder** (http-https-echo, once the
   host has QEMU's handlers): `/etc/buildkit/provenance.d/github_actions_context.json` is what
   buildx (v0.39.1, the default image's) brings into a GitHub Actions job's builder, so with it
   the stand-in refuses setup-buildx's default `driver: docker-container`. It is context for provenance, not a buildkitd setting.
4. **Memory** on this 6 GB VM: gson's native-image needs more than the jobs' 2.0 GB (the harness's
   size, not a runner gap).

The Gitea differences (`gh attestation verify` needs a github.com token) and the method's limits
below remain. The MLP's bar, a real repository's CI working natively unchanged, is met by 6 of the
11 here (chalk, itsdangerous, chi, gson at 3.5 GB, pgmgr, zig-clap), and by anyhow and podinfo but
for a github.com token. node-postgres is two runner gaps from it (1 and 2), http-https-echo an
operator step and gap 3, and whoami's failure is its own.

## Rerun, 2026-12-20

The same eleven repositories at the same pinned commits, with the same script and settings as the
first run's pass 1, on zr-test2 (4 CPU, 6 GB): Gitea 28.3.0, root, native backend, the per-job Docker
API, 2 jobs at once, a 4 GB runner container. One setting is new: `ZR_SWEEP_PREWARM=true`, so the
runner warms its store at start as an installed one does (`native store ready in 165-200 s`, most of
it building the Zig cache seed). The runner was built from main at 5deb2723 (`zig-runner
e2e-5deb2723`), x86_64 musl ReleaseSafe, as `e2e.sh build` builds it. The fixes since the first
run: #836 (Gitea's empty `github.workspace`, the trust of `workflow_call`, checkout through Gitea's
archive endpoint), #837 (the tool cache's race), #838 (node, npm, npx, yarn, mvn, docker with buildx,
and gh in the default image), #839 (the sweep's lock), #841 (one job may have all of the jobs'
memory), #842 (actions/cache on Gitea) and #843 (the Zig seed no longer blocks "Set up job").

Each job got the runner's default memory: with #841 one job may have all of the jobs' 2.0 GB (a
4 GiB container less the 2 GiB minimum reserve), where the first run gave each job 1.3 GB. gson
also ran with a 3.5 GB limit (`ZR_SWEEP_MEMORY=5g ZR_SWEEP_JOB_MB=3584`), as the first run's pass 2 did.

The disk filled during pgmgr: the store of one runner had grown by 21 GB in 25 minutes (cache
volumes, one per repository, 0.5-2.9 GB each: 9.8 GB; layers: 8.3 GB) on a host with 21 GB free. The
pull of `postgres:15` failed with `could not fetch its layers: WriteFailed`. So pgmgr, whoami and
http-https-echo were run again in a second invocation, and zig-clap and podinfo in a third, each with
a fresh store. The six repositories before pgmgr had finished before the disk ran out.

### Per repository

Linux jobs only, as passed / failed / cancelled / skipped. Jobs for Windows and macOS (no runner) are
left out. "Before" is the first run's pass 1 unless it says otherwise.

| Repo | Before | After | What changed |
|---|---|---|---|
| chalk | 2 / 0 / 0 / 0 | 2 / 0 / 0 / 0 | |
| itsdangerous | 5 / 1 / 0 / 0 | 6 / 0 / 0 / 0 | typing has node (#838) |
| chi | 0 / 1 / 3 / 0 | 4 / 0 / 0 / 0 | `github.workspace` is filled in (#836) |
| anyhow | 0 / 1 / 0 / 7 (pass 2) | 9 / 2 / 0 / 0 | `workflow_call` judged by the caller's event (#836), with the default `RUNNER_TRUSTED_EVENTS` |
| gson | 0 / 5 / 4 / 0 | 2 / 2 / 5 / 0 | has mvn (#838); two builds ran out of the 2.0 GB |
| gson, 3.5 GB | | 7 / 1 / 1 / 0 | |
| node-postgres | 0 / 1 / 0 / 11 | 0 / 1 / 0 / 11 | has yarn (#838); lint fails one step later |
| pgmgr | 1 / 1 / 4 / 0 | 6 / 0 / 0 / 0 | checkout without git uses Gitea's archive (#836) |
| whoami | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | |
| http-https-echo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | has docker (#838); setup-qemu fails one step later |
| zig-clap, 2 jobs at once | 2 / 1 / 3 / 0 | 6 / 0 / 0 / 0 | no `Text file busy` (#837); `caches` phase 0.04-2.4 s, was 100-130 s (#843) |
| podinfo | 0 / 1 / 0 / 0 | 0 / 1 / 0 / 0 | has gh (#838); the attestation needs a github.com token |
| **All, default settings** | **10 / 14 / 14 / 18** | **35 / 8 / 5 / 11** | |

### What still fails

| Repo, job | Cause | Whose | Evidence (log line) |
|---|---|---|---|
| anyhow: Documentation, Outdated | dtolnay/install runs `gh attestation verify`, which asks api.github.com with the instance's token | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/dtolnay/attestations/sha256:71f2...)` |
| podinfo: test | the same, in fluxcd's flux-schema setup | Gitea difference (harness) | `Error: HTTP 401: Bad credentials (https://api.github.com/orgs/fluxcd/attestations/sha256:35cc...)` |
| gson: JDK 11, GraalVM 21 (2.0 GB); the 5 others cancelled by fail-fast | `mvn verify` and native-image need more than the jobs' 2.0 GB, with a second job beside them | harness (a 4 GB runner on a 6 GB VM; hosted runners have 16 GB) | `All native jobs together reached their memory limit (2.0 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB): the kernel killed 3 process(es)` |
| gson: GraalVM Native Image test (JDK 21), at 3.5 GB; JDK 25 cancelled | native-image links with `-lz`, and the default image has no `libz.a` (zlib1g-dev) | zig-runner gap (default image) | `It appears as though libz:.a is missing. Please install it.` then `collect2: error: ld returned 1 exit status` |
| node-postgres: lint; the 11 Node x PostgreSQL jobs skipped (`needs: lint`) | `yarn install` builds libpq's native module, and the default image has no `pg_config` (libpq-dev) | zig-runner gap (default image) | `gyp: Call to 'which pg_config \|\| find ...' returned exit status 1 while in binding.gyp` |
| http-https-echo: build | docker/setup-qemu-action runs `docker run --privileged tonistiigi/binfmt` to register QEMU's binfmt handlers, and the runner refuses privileged containers | zig-runner gap (by design: a container is a step's sandbox) | `docker: Error response from daemon: privileged containers are not allowed: a container is a sandbox like any step's, with the same capabilities and seccomp filter` |
| whoami: Main Process | golangci-lint v2.12.2 built with Go 1.26, on Go `stable` (1.27) | repository's own (toolchain drift) | `panic: file requires newer Go version go1.27 (application built with go1.26)` |

Seen but failing nothing: setup-qemu's image cache warns `not supported by zig-runner yet: GET
/images/get` (`docker save`), and anyhow's `actions/upload-artifact@v7` gives the known
`GHESNotSupportedError` on Gitea (docs/GITEA.md; the step is allowed to fail).

### Ranked, what is left

1. **The default image still lacks build libraries the hosted image has**: libpq-dev's `pg_config`
   (node-postgres: 12 jobs, the 11 `services:` jobs among them, which no run has reached yet) and
   zlib1g-dev's `libz.a` (gson's 2 GraalVM jobs). Both are packages, like #838's.
2. **The disk's floor does not hold during a burst of new repositories**. Under
   `RUNNER_NATIVE_MIN_FREE_PCT` (10%) the store evicts only what was not used in the last hour
   (`evict.zig`), and in a sweep everything was. Nothing was evicted (`collect_evict` never above
   0.1 ms), no line said the store was under its floor, and the disk filled. Then the image pull's
   error said `WriteFailed`, not that there was no space. On a host whose free space is near the
   store's caps (16 GiB volumes, 8 GiB images), a day of many new repositories can do the same.
3. **`docker run --privileged` is refused**, so docker/setup-qemu-action (multi-arch buildx) cannot
   register binfmt. The host can register the handlers itself (`binfmt_misc` is global), and then a
   workflow that skips setup-qemu would work. Whether to accept that step as a no-op when the
   handlers are already there is a design choice. buildx and build-push-action were not reached.
4. **Memory**: on this 6 GB VM a gson JDK build needs more than 2.0 GB. That is the harness's size
   and not a runner gap, but the runner's default reserve (a third, at least 2 GiB) halves a 4 GB
   machine's jobs.

The Gitea differences (`gh attestation verify` needs a github.com token; artifacts v4+ refuse a
server that is not GitHub's) remain, as do the method's limits below. Fail-fast still hides what
comes after the first failure: node-postgres's `services:` jobs and http-https-echo's buildx.

## First run, 2026-12-19

`.github/scripts/e2e/compat-sweep.sh` starts a throwaway Gitea 28.3.0 in
Docker and the runner (root, native backend, `RUNNER_NATIVE_DOCKER_API=true`, labels
`ubuntu-latest,ubuntu-26.04,ubuntu-24.04,ubuntu-22.04`, 2 jobs at once) in a privileged container,
as `forge-live.sh` does. For each repository it pushes the default branch's full history and tags,
removes the workflows that were not chosen in one commit on top, and lets that push start the
run. The runner was built from main at 9ecfd399, and the sweep ran on zr-test2 (4 CPU, 6 GB).

### Results

Pass 1 ran everything with the defaults (runner container 4 GB, so each job got a 1.3 GB limit).
Pass 2 reran chi (pass 1 pushed an empty commit, which matched `paths-ignore`; the script now
pushes the real commit instead), anyhow (with `dtolnay/.github` mirrored into the instance),
whoami and zig-clap, with a 3.5 GB job limit. Pass 3 reran anyhow with `workflow_call` trusted,
and zig-clap with one job at a time.

| Repo | Commit | Workflow / jobs | Result | Cause class | Reason (key log line) |
|---|---|---|---|---|---|
| chalk/chalk | 96a79b9fd859 | main.yml: Node.js 22, 26 | 2/2 pass | | |
| pallets/itsdangerous | 672971d66a2e | tests.yaml: 3.10-3.13, PyPy | 5/5 pass | | |
| | | tests.yaml: typing | fail | zig-runner gap (default image) | no `node` on PATH, so pyright falls back to nodeenv, which fails: `nodeenv failed ... ValueError: invalid literal for int() with base 10: '0-alpha'` |
| | | tests.yaml: Windows, Mac | not run | needs macOS/Windows | |
| go-chi/chi | 7a71d40988a6 | ci.yml: test 1.25.x (ubuntu) | fail; 3 others cancelled by fail-fast | zig-runner gap (Gitea) | `GOPATH: ${{ github.workspace }}` is empty: `actions/checkout path '/src/github.com/zradmin/chi' must be relative and stay inside the workspace` |
| | | ci.yml: 4 windows-latest jobs | not run | needs Windows | |
| dtolnay/anyhow | d31ea48146d7 | ci.yml (pass 2): pre_ci | fail, so 7 jobs skipped | zig-runner gap (trust gate) | `This runner does not run jobs from 'workflow_call' events (RUNNER_TRUSTED_EVENTS: push,workflow_dispatch)` |
| | | ci.yml (pass 3): pre_ci, Rust nightly/beta/stable/1.88.0/1.68.0, Minimal versions, Clippy, Miri | 9/9 pass | | |
| | | ci.yml: Documentation, Outdated | fail | zig-runner gap (default image) | `gh attestation verify ...`: `gh: command not found` (from dtolnay/install) |
| | | ci.yml: Windows | not run | needs Windows | |
| google/gson | e44a74aa3147 | build.yml: JDK 11, JDK 17, Gson subset, GraalVM 21, Verify reproducible build | fail; 4 cancelled by fail-fast | zig-runner gap (default image) | `mvn: command not found` (setup-java and setup-graalvm passed) |
| brianc/node-postgres | 2a5850fb0db1 | ci.yml: lint | fail | zig-runner gap (default image) | `yarn: command not found` (after setup-node) |
| | | ci.yml: 11 Node x PostgreSQL jobs (`services:`) | skipped (`needs: lint`) | | the services path was not reached |
| rnubel/pgmgr | 0475d5c8e4a8 | ci.yml: lint | pass | | |
| | | ci.yml: test (10) (`container: golang:1.24-alpine` + postgres service) | fail; 4 cancelled | zig-runner gap (Gitea, `container:`) | the service started and was healthy, then the checkout failed: `could not download http://<instance>/api/v3/repos/zradmin/pgmgr/tarball/<sha>: HTTP 404` |
| traefik/whoami | 1ce75d01b697 | ci.yml: Main Process | fail | repo's own (toolchain drift) | golangci-lint v2.12.2 on Go `stable` (now 1.27): `panic: file requires newer Go version go1.27 (application built with go1.26)`. Fails the same way with 3.5 GB. `make image` (docker build) was never reached |
| mendhak/docker-http-https-echo | 184fd2ab87a9 | build.yml: build | fail | zig-runner gap (default image) | docker/setup-qemu-action: `Unable to locate executable file: docker`. The Docker API is served, but the image has no docker CLI. buildx and build-push-action were never reached |
| Hejsil/zig-clap | dd42665b9476 | main.yml: examples, lint | pass | | |
| | | main.yml: test x4 (2 jobs at once) | 1 fail, 3 cancelled, in both passes | zig-runner gap (shared tool cache) | `/opt/hostedtoolcache/zig/0.18.0-dev.1708/x64/zig: Text file busy` (exit 126) |
| | | main.yml: all 6, one job at a time (pass 3) | 6/6 pass | | |
| stefanprodan/podinfo | 8c1149619c18 | test.yml: test | fail | zig-runner gap (default image), then needs a GitHub token | fluxcd/flux-schema setup: `gh: command not found`. With gh present, `gh attestation verify` would still need a github.com token, which a Gitea job does not have |

Not run: the Windows and macOS jobs (itsdangerous 2, chi 4, anyhow 1), and other workflows
(release, CodeQL, publish, kind e2e).

### Ranked zig-runner gaps

1. **The default image lacks tools that the hosted ubuntu-latest image has** (6 of 11 repos,
   about 20 jobs failed or were skipped). These are `mvn` (gson), `yarn` (node-postgres), `node`
   (itsdangerous typing), the `docker` CLI (http-https-echo, and with it whoami's `make image`),
   and `gh` (podinfo, anyhow x2). The image is what `zig-runner --provision-script` installs:
   build-essential, python3, git, curl, jq, postgresql-client and the like. Most of these failures
   came after the `setup-*` actions had passed.
2. **Gitea sends `github.workspace` as `""`, and the runner keeps the empty value** (chi). In
   `steps/Evaluator.zig` the default is filled in only when the key is absent (`!hasKey`), and
   Gitea's task context has `"workspace": ""` (see `gitea/testdata/fetch-task.json`). Any
   `${{ github.workspace }}` in env or `with:` comes out empty.
3. **A reusable workflow's jobs come from Gitea as `workflow_call`, and the trust gate refuses
   them** (anyhow: one refused job skipped 7 more). The default `RUNNER_TRUSTED_EVENTS` should
   probably judge the caller's event. Trusting `workflow_call` made all 9 Linux jobs that
   needed no `gh` pass.
4. **Jobs running at the same time share the tool cache, so exec hits ETXTBSY** (zig-clap: it
   failed in both runs with 2 jobs at once, and passed 6/6 with one job). One job's setup-zig
   copies zig into `/opt/hostedtoolcache` while another job runs it. Related: those zig jobs spent
   about 100-130 s in the `caches` phase (`native phases ... caches=109686.5`).
5. **When the `container:` image has no git, the built-in checkout falls back to GitHub's
   `/api/v3/.../tarball` URL**, which is a 404 on Gitea (pgmgr). Gitea's archive endpoint is
   `/api/v1/repos/{o}/{r}/archive/{sha}.tar.gz`. The failed step's log also has no `##[error]` line.
6. **There is no Actions cache service on Gitea** (already documented in docs/GITEA.md). It warns in
   every repo that uses one (`getCacheEntry failed: Invalid URL`, `Cache action is only
   supported on GHES`), but it failed nothing. The runner now serves `actions/cache` for Gitea
   and Forgejo jobs itself (docs/GITEA.md, "Artifacts and the cache").

Gitea differences, not gaps: Gitea reads reusable workflows only from its own repositories (the
script mirrors `dtolnay/.github` in). Tag pushes start runs, which the trust gate refuses at once
and the script ignores. `GITHUB_TOKEN` is the instance's token, so a step that needs a github.com
token (`gh attestation verify`) cannot run here.

## Limits of the method (all runs)

- Gitea only, not GitHub: Gitea-specific gaps (2, 3, 5) may not show on GitHub, and GitHub-only
  paths (the cache service, OIDC, github.com tokens) went untested.
- Fail-fast cancelled most matrices after their first failure, so one gap hides what comes after
  it. In the first runs node-postgres's 11 `services:` jobs and http-https-echo's buildx were not
  reached; in the second rerun they were, and whoami's docker build and http-https-echo's
  build-push-action still were not.
- One run per repository, on a shared 4 CPU / 6 GB VM with job limits of 1.3 GB (pass 1) and
  3.5 GB, far below a hosted runner's 16 GB. Flakes and memory effects were not separated by
  repeats, except for zig-clap.
- Each event commit is the upstream commit plus one commit that removes the other workflows. chi
  and zig-clap ran on the upstream commit itself (chi from pass 2 on).
