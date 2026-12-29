# The docs

- New here? Take [the tour](tour.md): one job, from the queue to the green tick.
- Running it: [running.md](running.md), [gitea.md](gitea.md) for Gitea and Forgejo, and
  [docker.md](docker.md) for what works when a job uses Docker.
- Changing it: [CONTRIBUTING.md](../CONTRIBUTING.md).
- Also here: [the changelog](CHANGELOG.md), [security](SECURITY.md) and [third-party
  code](THIRD_PARTY.md).

Below is the map: the parts of the runner, the words we use, and the decisions behind them. It is
written from [ontology/](ontology/) and [decisions/](decisions/), so edit those. To list the
decisions behind a file, run `.github/scripts/lint/docs.sh why PATH`.

<!-- docs.py writes from here -->

## The parts of the runner

| Part | What it does | Code | Decisions |
|---|---|---|---|
| Admission | Takes a job only while the machine has the memory for it, and in order of priority. | [admission.zig](../runner/src/admission.zig), [priority.zig](../runner/src/priority.zig) | [4](decisions/0004-memory-gate.md), [30](decisions/0030-memory-is-bounded-without-swap.md), [31](decisions/0031-scale-sets-opt-in.md), [39](decisions/0039-coordinator-gives-hints.md) |
| Cache volumes | Directories and tools that jobs keep between runs. | [tool_trees.zig](../runner/src/native/tool_trees.zig), [volumes.zig](../runner/src/native/volumes.zig) | [5](decisions/0005-runner-decides-trust.md), [9](decisions/0009-untrusted-jobs-share-nothing.md), [29](decisions/0029-forge-cache-by-trust.md), [32](decisions/0032-shared-tools-written-by-the-runner.md), [35](decisions/0035-eviction-obeys-the-disk.md), [38](decisions/0038-container-requests-are-met-or-refused.md) |
| Configuration | Reads the settings, checks the machine and reports the version. | [check.zig](../runner/src/check.zig), [config.zig](../runner/src/config.zig), [env_file.zig](../runner/src/env_file.zig), [token_cmd.zig](../runner/src/token_cmd.zig) | [13](decisions/0013-one-network-library-in-rust.md), [26](decisions/0026-check-refuses-unsafe.md) |
| Docker API | Answers `docker build`, `run`, `push`, Compose and buildx inside a job, with no daemon. | [buildkit.zig](../runner/src/native/buildkit.zig), [docker_api.zig](../runner/src/native/docker_api.zig), [docker_containers.zig](../runner/src/native/docker_containers.zig), [dockerfile.zig](../runner/src/native/dockerfile.zig) | [7](decisions/0007-own-dockerfile-builder.md), [20](decisions/0020-docker-api-per-job.md), [22](decisions/0022-push-gzip-layers.md), [23](decisions/0023-buildkit-stand-in.md), [28](decisions/0028-build-cache-is-the-layer-store.md), [33](decisions/0033-binfmt-is-the-operators.md), [34](decisions/0034-docker-default-sandbox.md), [41](decisions/0041-one-network-per-job.md) |
| Expressions | Works out `${{ }}`, `if:` and `hashFiles()` as GitHub does. | [expr.zig](../runner/src/expr.zig), [glob.zig](../runner/src/glob.zig), [yaml.zig](../runner/src/yaml.zig) | [2](decisions/0002-ports-checked-against-originals.md) |
| GitHub client | Speaks GitHub's runner protocol: registration, messages, live logs and results. | [context.zig](../runner/src/context.zig), [github](../runner/src/github), [job.zig](../runner/src/job.zig), [live.zig](../runner/src/live.zig) | [31](decisions/0031-scale-sets-opt-in.md) |
| Gitea and Forgejo client | Speaks their runner protocol and turns a task into a job like GitHub's. | [gitea](../runner/src/gitea) | [29](decisions/0029-forge-cache-by-trust.md) |
| Images | Pulls, unpacks and pushes images. | [images.zig](../runner/src/native/images.zig), [oci](../runner/src/native/oci) | [12](decisions/0012-c-decoders-for-layers.md), [15](decisions/0015-image-tags-are-reused.md), [22](decisions/0022-push-gzip-layers.md), [25](decisions/0025-one-baseline-build.md), [35](decisions/0035-eviction-obeys-the-disk.md) |
| Job network | A network for each job, its ports and its firewall rules. | [forward.zig](../runner/src/native/forward.zig), [net.zig](../runner/src/native/net.zig), [nft.zig](../runner/src/native/nft.zig), [rootless_net.zig](../runner/src/native/rootless_net.zig) | [17](decisions/0017-job-ids-and-network.md), [36](decisions/0036-rootless-services-use-slirp4netns.md), [37](decisions/0037-services-have-their-own-network.md), [38](decisions/0038-container-requests-are-met-or-refused.md), [41](decisions/0041-one-network-per-job.md) |
| Layer store | Keeps the layers steps leave, replays them, and evicts what is old. | [Store.zig](../runner/src/native/Store.zig), [collector.zig](../runner/src/native/collector.zig), [evict.zig](../runner/src/native/evict.zig), [key_diff.zig](../runner/src/native/key_diff.zig), [layers.zig](../runner/src/native/layers.zig), [reaper.zig](../runner/src/native/reaper.zig) | [6](decisions/0006-layers-belong-to-no-slot.md), [7](decisions/0007-own-dockerfile-builder.md), [8](decisions/0008-step-key-is-its-inputs.md), [9](decisions/0009-untrusted-jobs-share-nothing.md), [11](decisions/0011-last-layer-synced-after-the-report.md), [19](decisions/0019-store-checked-with-spin.md), [25](decisions/0025-one-baseline-build.md), [28](decisions/0028-build-cache-is-the-layer-store.md), [35](decisions/0035-eviction-obeys-the-disk.md) |
| Logs | Collects a job's log, masks its secrets and finds its annotations. | [matcher.zig](../runner/src/matcher.zig), [redact.zig](../runner/src/redact.zig), [regex.zig](../runner/src/regex.zig), [sink.zig](../runner/src/sink.zig) | [2](decisions/0002-ports-checked-against-originals.md) |
| Metrics and log lines | The runner's own log format, health line and Prometheus metrics. | [logfmt.zig](../runner/src/logfmt.zig), [metrics.zig](../runner/src/metrics.zig), [proc_stats.zig](../runner/src/proc_stats.zig) |  |
| Native backend | Gives a job its sandboxes, layers, network and limits, with no container engine. | [Backend.zig](../runner/src/native/Backend.zig) | [8](decisions/0008-step-key-is-its-inputs.md), [21](decisions/0021-native-only.md), [38](decisions/0038-container-requests-are-met-or-refused.md) |
| Network library | HTTP, TLS and WebSockets, in Rust, behind a small C interface. | [zr-net](../runner/rust/zr-net), [net_client.zig](../runner/src/net_client.zig), [zr_net.zig](../runner/src/zr_net.zig) | [13](decisions/0013-one-network-library-in-rust.md), [14](decisions/0014-rust-never-calls-zig.md), [25](decisions/0025-one-baseline-build.md) |
| Pool | Registers the runners, waits for jobs and starts each one. | [loop](../runner/src/loop), [loop.zig](../runner/src/loop.zig) | [4](decisions/0004-memory-gate.md), [24](decisions/0024-machines-start-from-outside.md) |
| Sandbox | One step's namespaces, mounts, limits and system call filter. | [cgroup.zig](../runner/src/native/cgroup.zig), [devices.zig](../runner/src/native/devices.zig), [sandbox.zig](../runner/src/native/sandbox.zig), [seccomp.zig](../runner/src/native/seccomp.zig) | [6](decisions/0006-layers-belong-to-no-slot.md), [14](decisions/0014-rust-never-calls-zig.md), [17](decisions/0017-job-ids-and-network.md), [30](decisions/0030-memory-is-bounded-without-swap.md), [34](decisions/0034-docker-default-sandbox.md), [38](decisions/0038-container-requests-are-met-or-refused.md) |
| Scaler and cluster | Starts machines when jobs wait, and shares jobs between them. | [cluster.zig](../runner/src/cluster.zig), [scale.zig](../runner/src/scale.zig) | [24](decisions/0024-machines-start-from-outside.md), [39](decisions/0039-coordinator-gives-hints.md) |
| Services | Starts a job's services and waits until they are healthy. | [health.zig](../runner/src/native/health.zig), [services.zig](../runner/src/native/services.zig) | [34](decisions/0034-docker-default-sandbox.md), [36](decisions/0036-rootless-services-use-slirp4netns.md), [37](decisions/0037-services-have-their-own-network.md), [38](decisions/0038-container-requests-are-met-or-refused.md) |
| Steps | Runs a job's steps in order, whatever they are made of. | [action.zig](../runner/src/action.zig), [commands.zig](../runner/src/commands.zig), [steps](../runner/src/steps), [steps.zig](../runner/src/steps.zig) | [40](decisions/0040-job-hooks-in-the-sandbox.md) |
| Trust rules | Decides which jobs a runner takes and which caches they see. | [trust.zig](../runner/src/trust.zig) | [5](decisions/0005-runner-decides-trust.md), [9](decisions/0009-untrusted-jobs-share-nothing.md), [29](decisions/0029-forge-cache-by-trust.md) |

## The words we use

| Word | Meaning |
|---|---|
| Action | A packaged step that a workflow names with `uses:`. |
| Cache volume | A directory kept between jobs, such as a package manager's downloads. |
| Expression | The `${{ }}` text of a workflow, worked out while the job runs. |
| Forge | The site that hands out jobs: GitHub, Gitea or Forgejo. |
| Image | The root filesystem a job, service or Docker action starts from. |
| Job | The unit a forge hands to a runner: steps that run one after another on one machine. |
| Layer | The files one step changed, kept under a key made of everything the step could see. |
| Pool | The runners of one process. They share the machine's memory and the layer store. |
| Replay | Using a kept layer and log instead of running a step whose key has not changed. |
| Secret | A value that is masked wherever a job's log would show it. |
| Service | A container that runs beside a job's steps, such as a database. |
| Step | One command or action of a job. Each runs in a sandbox of its own. |
| Trust scope | Which jobs may share caches: a pull request's job never writes what a trusted job reads. |

## Decisions

| | Decision | Status | Date |
|---|---|---|---|
| 1 | [CI runs nothing it has not pinned to exact bytes](decisions/0001-pinned-tools.md) | accepted | 2026-10-19 |
| 2 | [GitHub's behaviour is ported to Zig and compared with another implementation](decisions/0002-ports-checked-against-originals.md) | accepted | 2026-10-26 |
| 3 | [Code is split where it repeats, not where it gets long](decisions/0003-extract-on-repetition.md) | accepted | 2026-10-27 |
| 4 | [A runner asks for a job only when the machine has memory for it](decisions/0004-memory-gate.md) | accepted | 2026-10-28 |
| 5 | [The runner decides which jobs it trusts, and trusts none by default](decisions/0005-runner-decides-trust.md) | accepted | 2026-10-30 |
| 6 | [A stored layer has the job's view of its owners, so any slot can replay it](decisions/0006-layers-belong-to-no-slot.md) | accepted | 2026-11-01 |
| 7 | [The runner builds Dockerfiles itself, into its own layer store](decisions/0007-own-dockerfile-builder.md) | accepted | 2026-11-01 |
| 8 | [A step's key is made from what goes into it, and a doubt means it runs again](decisions/0008-step-key-is-its-inputs.md) | accepted | 2026-11-01 |
| 9 | [An untrusted job shares no cache with a trusted one](decisions/0009-untrusted-jobs-share-nothing.md) | accepted | 2026-11-01 |
| 10 | [Our own program shares the tests out among the cores](decisions/0010-own-test-runner.md) | accepted | 2026-11-04 |
| 11 | [A job reports its result before its last layer is safe on disk](decisions/0011-last-layer-synced-after-the-report.md) | accepted | 2026-11-11 |
| 12 | [Image layers are unpacked by libzstd and zlib-ng, checked against Zig decoders](decisions/0012-c-decoders-for-layers.md) | accepted | 2026-11-13 |
| 13 | [All HTTP, TLS and WebSocket traffic goes through one Rust library](decisions/0013-one-network-library-in-rust.md) | accepted | 2026-11-13 |
| 14 | [Rust wakes Zig through a descriptor and never calls it](decisions/0014-rust-never-calls-zig.md) | accepted | 2026-11-13 |
| 15 | [An image tag is looked up at most every five minutes](decisions/0015-image-tags-are-reused.md) | accepted | 2026-11-20 |
| 16 | [Changelog entries decide the next version, not commit messages](decisions/0016-changelog-entries-set-the-version.md) | accepted | 2026-12-06 |
| 17 | [On a root runner, each job has its own user ids and its own network](decisions/0017-job-ids-and-network.md) | accepted | 2026-12-06 |
| 18 | [A person cuts each release, and nothing deploys itself](decisions/0018-releases-by-hand.md) | accepted | 2026-12-06 |
| 19 | [The layer store's locking is model checked with SPIN, not proved](decisions/0019-store-checked-with-spin.md) | accepted | 2026-12-06 |
| 20 | [The runner answers the Docker API itself, one server per job](decisions/0020-docker-api-per-job.md) | accepted | 2026-12-09 |
| 21 | [Steps run natively, with no container engine](decisions/0021-native-only.md) | accepted | 2026-12-12 |
| 22 | [A push makes gzip layers once and keeps them](decisions/0022-push-gzip-layers.md) | accepted | 2026-12-13 |
| 23 | [The runner speaks BuildKit's protocol but never runs BuildKit](decisions/0023-buildkit-stand-in.md) | accepted | 2026-12-14 |
| 24 | [A runner only stops itself, and a scaler on the host starts its machine](decisions/0024-machines-start-from-outside.md) | accepted | 2026-12-14 |
| 25 | [One release build per architecture, for the oldest processor it supports](decisions/0025-one-baseline-build.md) | accepted | 2026-12-14 |
| 26 | [The machine check fails on anything unsafe until the operator accepts it by name](decisions/0026-check-refuses-unsafe.md) | accepted | 2026-12-17 |
| 27 | [The merge queue's checks decide what reaches main, not a person's approval](decisions/0027-merge-queue-gates-main.md) | accepted | 2026-12-18 |
| 28 | [A build's `type=gha` cache is the runner's layer store](decisions/0028-build-cache-is-the-layer-store.md) | accepted | 2026-12-19 |
| 29 | [On Gitea and Forgejo, a fork's job cannot read the repository's `actions/cache` entries](decisions/0029-forge-cache-by-trust.md) | accepted | 2026-12-19 |
| 30 | [Jobs share one memory limit, one job may use all of it, and none may swap](decisions/0030-memory-is-bounded-without-swap.md) | accepted | 2026-12-19 |
| 31 | [Listening as a scale set is a choice, and one runner per slot stays the default](decisions/0031-scale-sets-opt-in.md) | accepted | 2026-12-19 |
| 32 | [Steps never write the shared tool cache or Cargo's cache directly](decisions/0032-shared-tools-written-by-the-runner.md) | accepted | 2026-12-19 |
| 33 | [A job never registers QEMU emulators; the operator does](decisions/0033-binfmt-is-the-operators.md) | accepted | 2026-12-20 |
| 34 | [A sandbox is held to Docker's default limits](decisions/0034-docker-default-sandbox.md) | accepted | 2026-12-20 |
| 35 | [When the disk is nearly full, only what a running job holds is safe](decisions/0035-eviction-obeys-the-disk.md) | accepted | 2026-12-20 |
| 36 | [A rootless runner gives a job its own network only for services, through slirp4netns](decisions/0036-rootless-services-use-slirp4netns.md) | accepted | 2026-12-21 |
| 37 | [Each service has its own network, joined to the job's](decisions/0037-services-have-their-own-network.md) | accepted | 2026-12-25 |
| 38 | [A container option is carried out or fails the job, never ignored](decisions/0038-container-requests-are-met-or-refused.md) | accepted | 2026-12-28 |
| 39 | [The cluster coordinator gives hints, and never hands out a job](decisions/0039-coordinator-gives-hints.md) | accepted | 2026-12-28 |
| 40 | [Job hooks run in the job's sandbox, not on the machine](decisions/0040-job-hooks-in-the-sandbox.md) | accepted | 2026-12-28 |
| 41 | [A job's containers share one network, and Docker networks are only names](decisions/0041-one-network-per-job.md) | accepted | 2026-12-28 |

<!-- to here -->
