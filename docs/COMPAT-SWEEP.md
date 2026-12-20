# Compatibility sweep

Eleven open-source repositories' own CI workflows, unchanged, run on zig-runner to find what
does not work natively. The first run (2026-12-19, runner 9ecfd399) is at the end. Each rerun,
against the fixes aimed at the gaps of the one before, comes above it, the latest first.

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

`.github/scripts/compat-sweep.sh` starts a throwaway Gitea 28.3.0 in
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
