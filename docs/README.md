# zig-runner docs

<!-- docs.py writes from here -->

## The parts of the runner

| Part | What it does | Code | Decisions |
|---|---|---|---|
| Admission | Takes a job only while the machine has the memory for it, and in order of priority. | [admission.zig](../runner/src/admission.zig), [priority.zig](../runner/src/priority.zig) |  |
| Cache volumes | Directories and tools that jobs keep between runs. | [tool_trees.zig](../runner/src/native/tool_trees.zig), [volumes.zig](../runner/src/native/volumes.zig) |  |
| Configuration | Reads the settings, checks the machine and reports the version. | [check.zig](../runner/src/check.zig), [config.zig](../runner/src/config.zig), [env_file.zig](../runner/src/env_file.zig), [token_cmd.zig](../runner/src/token_cmd.zig) |  |
| Docker API | Answers `docker build`, `run`, `push`, Compose and buildx inside a job, with no daemon. | [buildkit.zig](../runner/src/native/buildkit.zig), [docker_api.zig](../runner/src/native/docker_api.zig), [docker_containers.zig](../runner/src/native/docker_containers.zig), [dockerfile.zig](../runner/src/native/dockerfile.zig) |  |
| Expressions | Works out `${{ }}`, `if:` and `hashFiles()` as GitHub does. | [expr.zig](../runner/src/expr.zig), [glob.zig](../runner/src/glob.zig), [yaml.zig](../runner/src/yaml.zig) |  |
| GitHub client | Speaks GitHub's runner protocol: registration, messages, live logs and results. | [context.zig](../runner/src/context.zig), [github](../runner/src/github), [job.zig](../runner/src/job.zig), [live.zig](../runner/src/live.zig) |  |
| Gitea and Forgejo client | Speaks their runner protocol and turns a task into a job like GitHub's. | [gitea](../runner/src/gitea) |  |
| Images | Pulls, unpacks and pushes images. | [images.zig](../runner/src/native/images.zig), [oci](../runner/src/native/oci) |  |
| Job network | A network for each job, its ports and its firewall rules. | [forward.zig](../runner/src/native/forward.zig), [net.zig](../runner/src/native/net.zig), [nft.zig](../runner/src/native/nft.zig), [rootless_net.zig](../runner/src/native/rootless_net.zig) |  |
| Layer store | Keeps the layers steps leave, replays them, and evicts what is old. | [Store.zig](../runner/src/native/Store.zig), [collector.zig](../runner/src/native/collector.zig), [evict.zig](../runner/src/native/evict.zig), [key_diff.zig](../runner/src/native/key_diff.zig), [layers.zig](../runner/src/native/layers.zig), [reaper.zig](../runner/src/native/reaper.zig) |  |
| Logs | Collects a job's log, masks its secrets and finds its annotations. | [matcher.zig](../runner/src/matcher.zig), [redact.zig](../runner/src/redact.zig), [regex.zig](../runner/src/regex.zig), [sink.zig](../runner/src/sink.zig) |  |
| Metrics and log lines | The runner's own log format, health line and Prometheus metrics. | [logfmt.zig](../runner/src/logfmt.zig), [metrics.zig](../runner/src/metrics.zig), [proc_stats.zig](../runner/src/proc_stats.zig) |  |
| Native backend | Gives a job its sandboxes, layers, network and limits, with no container engine. | [Backend.zig](../runner/src/native/Backend.zig) | [1](decisions/0001-native-only.md) |
| Network library | HTTP, TLS and WebSockets, in Rust, behind a small C interface. | [zr-net](../runner/rust/zr-net), [net_client.zig](../runner/src/net_client.zig), [zr_net.zig](../runner/src/zr_net.zig) |  |
| Pool | Registers the runners, waits for jobs and starts each one. | [loop](../runner/src/loop), [loop.zig](../runner/src/loop.zig) |  |
| Sandbox | One step's namespaces, mounts, limits and system call filter. | [cgroup.zig](../runner/src/native/cgroup.zig), [devices.zig](../runner/src/native/devices.zig), [sandbox.zig](../runner/src/native/sandbox.zig), [seccomp.zig](../runner/src/native/seccomp.zig) |  |
| Scaler and cluster | Starts machines when jobs wait, and shares jobs between them. | [cluster.zig](../runner/src/cluster.zig), [scale.zig](../runner/src/scale.zig) |  |
| Services | Starts a job's services and waits until they are healthy. | [health.zig](../runner/src/native/health.zig), [services.zig](../runner/src/native/services.zig) |  |
| Steps | Runs a job's steps in order, whatever they are made of. | [action.zig](../runner/src/action.zig), [commands.zig](../runner/src/commands.zig), [steps](../runner/src/steps), [steps.zig](../runner/src/steps.zig) |  |
| Trust rules | Decides which jobs a runner takes and which caches they see. | [trust.zig](../runner/src/trust.zig) |  |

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
| 1 | [Steps run natively, with no container engine](decisions/0001-native-only.md) | accepted | 2026-12-12 |

<!-- to here -->
