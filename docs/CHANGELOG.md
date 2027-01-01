# Changelog

All notable changes to zig-runner are recorded here, one file per change under `.changes/`,
assembled by [changie](https://changie.dev). The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

Versions up to v0.2.0 were released from
[Lementknight/zig-actions-runner](https://github.com/Lementknight/zig-actions-runner), where the
runner was developed; their entries below are written from those releases' notes.


## v2.0.0 - 2027-01-01
One command sets up a runner for GitHub, Gitea or Forgejo, and the settings of the old Dagger and Postgres modes are gone.

**Update by January 4, 2027.** From that day GitHub stops sending jobs to v1.5.0 and older, which give it the version of a runner it no longer supports.

**If you build Rust, or restore build output with a cache, check what v1.4.0 and v1.5.0 built.** They dated checked-out files to the year 2000, so cargo and make could take changed code for already built and give you the old program. Build again, without a cache, anything you published from a job on those versions.

**Before you upgrade**

* Look through the flags you start the runner with. It does not start with one that was removed: `--mem-per-job-mb`, `--db-check`, `--priority-freeze` and its two companions, and those of the Dagger and Postgres modes, such as `--backend` and `--engine`.
* The same settings in an environment file do nothing, and there is no message. `RUNNER_BACKEND=dagger` used to stop the runner; now it starts and runs jobs natively.
* For a job's memory, use `RUNNER_NATIVE_MEM_PER_JOB_MB`. `RUNNER_MEM_PER_JOB_MB` already had no effect.
* If you kept job logs in Postgres, they now go only to the system journal. The data in your database is not touched.
* The first jobs after the update are slower: the step cache and Zig's build cache start empty, and Dockerfile layers are built once more. Memory estimates that the Dagger mode saved are learned again.
* A runner that runs as root no longer pulls a job's images from a registry on the machine's own `localhost`. If your jobs use one, set `RUNNER_NATIVE_REGISTRY_LOOPBACK=true`.
* A new run now always runs its steps, even on the same commit. Stored results are reused only when you press "Re-run jobs" on the same day (UTC). Before, a nightly audit of an unchanged commit could show an old result. A Dockerfile's `RUN` is also built again each day.
* A Dockerfile's `COPY --from=$NAME` is refused, as Docker refuses it. Write the stage's name.
* An action's own `action.yml` reads only the contexts GitHub allows there. Pass it `secrets`, `vars` and `needs` with `with:`. On Gitea and Forgejo only `secrets` is withheld.

### Jobs and steps

**Added**

* Jobs can use the machine's `/dev/kvm` and NVIDIA GPUs where `RUNNER_NATIVE_DEVICES` allows them. Off by default, and never for a job the runner does not vouch for. ([#1017](https://github.com/Open-Blue/zig-runner/pull/1017))
* Steps after a JavaScript action such as `actions/setup-go` can replay on GitHub, when the action left the same files and the job's token can only read. ([#1042](https://github.com/Open-Blue/zig-runner/pull/1042))

**Fixed**

* Checkouts and actions work from SHA-256 git repositories as well as SHA-1 ones. A checkout of a SHA-256 repository failed with "couldn't find remote ref". ([#1032](https://github.com/Open-Blue/zig-runner/pull/1032))
* Problem matcher patterns may use groups and backreferences in the test of a conditional group, and repeats of an empty group count towards the pattern's size limit. ([#1059](https://github.com/Open-Blue/zig-runner/pull/1059))
* A lone carriage return ends a line of a step's output, as in GitHub's runner, so a workflow command after one is carried out. ([#1059](https://github.com/Open-Blue/zig-runner/pull/1059))
* An action's own file reads only the contexts GitHub allows there: `secrets`, `vars` and `needs` must be passed with `with:`. On Gitea and Forgejo only `secrets` is withheld. ([#1059](https://github.com/Open-Blue/zig-runner/pull/1059))
* A replayed step no longer mixes the results of two runs of the step before it, and a step that points into the tool cache no longer runs over what it left last time. ([#1053](https://github.com/Open-Blue/zig-runner/pull/1053))
* A damaged or malicious image layer, `ADD`ed archive or build context is refused with a message. It could crash the runner or use up its memory. ([#1061](https://github.com/Open-Blue/zig-runner/pull/1061))
* The result of a job that ends while the network or the platform is down is reported once it is back, for ten minutes. It was lost after 17 to 33 seconds. ([#1058](https://github.com/Open-Blue/zig-runner/pull/1058))
* A job no longer hangs, past its timeout or cancel, on a pipe or a held output an earlier step left, and an exec that could not start no longer drops an earlier step's files. ([#1066](https://github.com/Open-Blue/zig-runner/pull/1066))
* On a rootless runner, a step that leaves a directory its user cannot open (`chmod 000`) no longer stops the rest of the job from being cached. ([#1060](https://github.com/Open-Blue/zig-runner/pull/1060))
* Checked-out files have the time of the checkout, as on GitHub. They were dated 2000, so cargo or make with a kept or restored build could take changed code for built. ([#1071](https://github.com/Open-Blue/zig-runner/pull/1071))
* A stored step result is reused only in "Re-run jobs" of the same run on the same day (UTC). A nightly audit of an unchanged commit could show its old result, with no time limit. ([#1064](https://github.com/Open-Blue/zig-runner/pull/1064))
* The default Ubuntu job images have Ubuntu's latest security updates when they are made. Packages that came with Ubuntu's own image, such as openssl and libc, were left as they were. ([#1065](https://github.com/Open-Blue/zig-runner/pull/1065))
* Zig's kept build cache starts empty after the update, as the old one could hold what cargo or make wrongly took for built. ([#1073](https://github.com/Open-Blue/zig-runner/pull/1073))

### Docker and services

**Fixed**

* `docker login` and `docker/login-action` work in jobs with the Docker API. They failed before with "not supported by zig-runner yet". ([#1025](https://github.com/Open-Blue/zig-runner/pull/1025))
* A `docker build` session that ends a call early resets the right stream. ([#1059](https://github.com/Open-Blue/zig-runner/pull/1059))
* A job container's new named volume whose filling from the image was cut off, by a crash or a killed runner, is filled again instead of used half full. ([#1056](https://github.com/Open-Blue/zig-runner/pull/1056))
* Output of `docker logs`, `exec`, `attach`, `build`, `save` and `events` in a job is no longer cut short, without an error, when its reader pauses for more than 10 seconds. ([#1054](https://github.com/Open-Blue/zig-runner/pull/1054))
* Dockerfiles are read as Docker reads them: quotes, `${NAME%x}` and the other forms, spaces in values, and the spaces that start a continued line. What Docker refuses is refused. ([#1057](https://github.com/Open-Blue/zig-runner/pull/1057))
* `docker stop` sends an image's `STOPSIGNAL` or `--stop-signal`, not always SIGTERM. Images keep `EXPOSE` and `VOLUME`, and a base image's `ONBUILD` instructions run. ([#1057](https://github.com/Open-Blue/zig-runner/pull/1057))
* On a root runner, no image or registry a job names is reached on the machine's own loopback or link-local addresses. `RUNNER_NATIVE_REGISTRY_LOOPBACK=true` allows loopback. ([#1062](https://github.com/Open-Blue/zig-runner/pull/1062))
* A large build context no longer fills the runner's memory: its files are received and hashed in pieces. ([#1062](https://github.com/Open-Blue/zig-runner/pull/1062))
* A `docker stop` with a very long timeout waits, where it could end the runner. ([#1062](https://github.com/Open-Blue/zig-runner/pull/1062))
* `ADD` of a gzip or zstd archive with a wrong checksum fails the build. It could unpack damaged files, or copy the archive as it was. ([#1062](https://github.com/Open-Blue/zig-runner/pull/1062))
* Two jobs that build the same Dockerfile at once both succeed. A container started while `docker rm -f` or `docker stop` ends its last run is no longer left running unseen, or killed. ([#1060](https://github.com/Open-Blue/zig-runner/pull/1060))
* `ADD` of a URL in a Dockerfile is written to disk as it arrives. The runner held the whole download in memory, up to 256 MiB. ([#1067](https://github.com/Open-Blue/zig-runner/pull/1067))
* Of two containers started at once that publish the same port under another number (`-p 8080:80`), one starts. Both could be refused. ([#1067](https://github.com/Open-Blue/zig-runner/pull/1067))
* A Dockerfile's `RUN`, and what follows it, is built again on a new day (UTC). A stored layer kept the packages it installed for as long as it was in the store. ([#1064](https://github.com/Open-Blue/zig-runner/pull/1064))

### Memory and disk

**Removed**

* The setting `RUNNER_MEM_PER_JOB_MB`, which already had no effect. Its flag, `--mem-per-job-mb`, is now refused as unknown. Use `RUNNER_NATIVE_MEM_PER_JOB_MB`. ([#1036](https://github.com/Open-Blue/zig-runner/pull/1036))
* Pausing jobs of low priority under memory pressure (`RUNNER_PRIORITY_FREEZE` and its two settings), off by default. Priorities still order the jobs and share out processor, disk and memory. ([#1038](https://github.com/Open-Blue/zig-runner/pull/1038))

### GitHub

**Added**

* `RUNNER_SCALE_SET` is no longer experimental for one repository with a token. For an organization or with a GitHub App it still is. ([#1028](https://github.com/Open-Blue/zig-runner/pull/1028))

**Fixed**

* The runner gives GitHub the version of the current runner, 2.339.1. GitHub stops sending jobs to runners at 2.338.0, the version given before, on January 4, 2027. ([#1033](https://github.com/Open-Blue/zig-runner/pull/1033))
* A runner with a GitHub App that starts while GitHub or the network is down waits for it. It used to stop for good after half a minute. ([#1058](https://github.com/Open-Blue/zig-runner/pull/1058))
* A runner set up with a registration token no longer takes a rate limit or a wrong clock for its removal on GitHub, and keeps trying. A first registration that meets an outage is tried again too. ([#1058](https://github.com/Open-Blue/zig-runner/pull/1058))

### Gitea and Forgejo

**Added**

* `zig-runner setup --url https://git.example.com/OWNER/REPO` adds a runner for a Gitea or Forgejo repository, organization, user or whole instance, as it does for GitHub. ([#1034](https://github.com/Open-Blue/zig-runner/pull/1034))

**Fixed**

* A runner that starts before its Gitea or Forgejo, as after a power cut, waits for it. It used to stop for good. ([#1058](https://github.com/Open-Blue/zig-runner/pull/1058))

### Running the runner

**Added**

* `zig-runner scale` can coordinate a cluster: it starts one machine at a time, only when none awake has room, and packs jobs onto fewer. It also watches Gitea and Forgejo queues. ([#1013](https://github.com/Open-Blue/zig-runner/pull/1013))
* `RUNNER_METRICS_LISTEN` serves Prometheus metrics: jobs by result, how long they ran and waited, memory, step cache and store. Off by default. ([#1015](https://github.com/Open-Blue/zig-runner/pull/1015))
* Job hooks: `ACTIONS_RUNNER_HOOK_JOB_STARTED` and `_COMPLETED` run an operator's script around every job, in its sandbox and not on the host as GitHub does ([#1016](https://github.com/Open-Blue/zig-runner/pull/1016))
* `zig-runner setup --url URL` checks a new machine, registers a runner with GitHub and starts it as a service; each run adds another. ([#1031](https://github.com/Open-Blue/zig-runner/pull/1031))
* `zig-runner setup --vm` puts the runner in an Incus virtual machine of its own, made from Ubuntu's cloud image. ([#1035](https://github.com/Open-Blue/zig-runner/pull/1035))

**Removed**

* The optional Postgres mode: `DATABASE_URL`, `LOG_FLUSH_*` and `--db-check`. Job logs go to the system journal, as they do without it. ([#1020](https://github.com/Open-Blue/zig-runner/pull/1020))
* The settings of the old Dagger and Postgres modes, such as `RUNNER_BACKEND`, `RUNNER_ENGINE` and `DATABASE_URL`. In the environment they do nothing; a runner given their flags does not start. ([#1037](https://github.com/Open-Blue/zig-runner/pull/1037))

**Fixed**

* The idle power-off (`zig-runner-idle-poweroff.conf`) waits for the other runners on the machine. Before, it could cut off their jobs. ([#1044](https://github.com/Open-Blue/zig-runner/pull/1044))
* Docker Compose installs the newest release. It was held at an image from November 13. ([#1044](https://github.com/Open-Blue/zig-runner/pull/1044))
* `zig-runner setup` registers the runner last, once all its service needs is in place. A machine that could not take the service was left with a runner on the forge. ([#1058](https://github.com/Open-Blue/zig-runner/pull/1058))

[Updating a machine](https://github.com/Open-Blue/zig-runner/blob/v2.0.0/docs/running.md#update) · [Every commit since v1.5.0](https://github.com/Open-Blue/zig-runner/compare/v1.5.0...v2.0.0)

## v1.5.0 - 2026-12-28
Docker Compose works in jobs, jobs run on the Ubuntu release their label names, and the default image has the compilers and tools more projects need.

**Before you upgrade**

* `ubuntu-latest` jobs move to Ubuntu 26.04, as on GitHub. Set `RUNNER_IMAGE=ubuntu:24.04` to keep every job on 24.04. A runner that serves both releases keeps both images.
* On GitHub, a runner that serves both releases asks GitHub which one a job wants. In a private repository that needs `permissions: actions: read`; without it the job runs on 24.04.
* The first job after the update fetches the default image again. It is larger: 647 MB to download on 24.04 and 732 MB on 26.04 (x86-64), up from 472 MB, and about 2 GB unpacked.
* An `action.yml` with an unquoted value such as `key: some: text` is refused. Put the value in quotes.

### Jobs and steps

**Added**

* The default image has a JDK (17), Clang, CMake, Ninja, the libraries Cypress and other downloaded browsers need, and 25 small tools such as `shellcheck` and `sqlite3`. ([#1000](https://github.com/Open-Blue/zig-runner/pull/1000))
* An image layer unpacks while it still downloads, and the default image is unpacked without its compressed copy on disk, so the first job on an empty store starts sooner. ([#1002](https://github.com/Open-Blue/zig-runner/pull/1002))
* Jobs run on the Ubuntu release their label names: `ubuntu-latest` and `ubuntu-26.04` get 26.04, `ubuntu-24.04` stays. `RUNNER_IMAGE=ubuntu:24.04` keeps every job on 24.04. ([#1005](https://github.com/Open-Blue/zig-runner/pull/1005))

**Fixed**

* An `action.yml` with a value such as `key: some: text`, which YAML needs in quotes, is refused with its line, as on GitHub, instead of being read as text. ([#1010](https://github.com/Open-Blue/zig-runner/pull/1010))
* A slow download from ziglang.org no longer holds up a job or a start: Zig releases are checked in the background, and a job that comes first runs without the ready-made cache. ([#1011](https://github.com/Open-Blue/zig-runner/pull/1011))
* Preparing the default image downloads Maven from Maven Central: archive.apache.org is often slow or unreachable. A host that does not answer is given up on after 20 seconds a try. ([#1012](https://github.com/Open-Blue/zig-runner/pull/1012))

### Docker and services

**Added**

* Containers in a job find each other by name and can use networks and named volumes. ([#994](https://github.com/Open-Blue/zig-runner/pull/994))
* Containers' health checks run in the job's Docker API: `docker compose up --wait`, `depends_on: condition: service_healthy` and a Dockerfile's `HEALTHCHECK` work. ([#1003](https://github.com/Open-Blue/zig-runner/pull/1003))
* `docker compose up` shows its services' logs and recreates a service that changed, and containers have restart policies (`restart: always`); `docker events`, `docker rename` and `docker logs --since` work too. ([#1004](https://github.com/Open-Blue/zig-runner/pull/1004))
* The default image has Docker Compose, in the version GitHub's image of the same Ubuntu release has: 2.38.2 on 24.04 and 5.1.3 on 26.04. ([#1012](https://github.com/Open-Blue/zig-runner/pull/1012))

**Fixed**

* `docker buildx build` and `docker compose build` in a `run:` step work after `setup-buildx-action`; they failed reading the event file. Compose 2 can build images too. ([#1012](https://github.com/Open-Blue/zig-runner/pull/1012))

### Memory and disk

**Fixed**

* A job that compiles, then tests, keeps its memory for both: no other job is let in between the two and then runs them out of memory. ([#996](https://github.com/Open-Blue/zig-runner/pull/996))

### Gitea and Forgejo

**Added**

* A runner registers itself with an access token: set `RUNNER_GITEA_API_TOKEN` and `RUNNER_GITEA_SCOPE`. It keeps only its own credentials. ([#995](https://github.com/Open-Blue/zig-runner/pull/995))

[Updating a machine](https://github.com/Open-Blue/zig-runner/blob/v1.5.0/docs/OPERATIONS.md#updating) · [Every commit since v1.4.0](https://github.com/Open-Blue/zig-runner/compare/v1.4.0...v1.5.0)

## v1.4.0 - 2026-12-28
PowerShell steps work, a new machine starts from a ready-made job image, and Gitea and Forgejo jobs skip unchanged steps on later runs.

**Before you upgrade**

* The default job image is larger: 1241 MB unpacked, up from about 835 MB.
* The first job after the update fetches that image, and steps run once more before they are replayed.

### Added
* `shell: pwsh` runs a step in PowerShell, which the default image now has. `powershell` and `cmd` are still refused, as Windows-only. ([#987](https://github.com/Open-Blue/zig-runner/pull/987))
* The default image has Xvfb (`xvfb-run`, for browser tests) and `libncurses6`, which MariaDB's client needs. ([#987](https://github.com/Open-Blue/zig-runner/pull/987))
* A new machine pulls the default image ready made. On a fast disk its first job took 20 s instead of 37 s; on a slow one, about the same as before. ([#987](https://github.com/Open-Blue/zig-runner/pull/987))
* The arguments of a custom `shell:` may be quoted, as on GitHub. ([#987](https://github.com/Open-Blue/zig-runner/pull/987))
### Fixed
* On Gitea and Forgejo, later runs replay unchanged steps from the step cache. Before, every step ran again. ([#988](https://github.com/Open-Blue/zig-runner/pull/988))
### Security
* On Forgejo, secrets are masked in a step's summary (`GITHUB_STEP_SUMMARY`), as they are in its log. ([#988](https://github.com/Open-Blue/zig-runner/pull/988))

[Updating a machine](https://github.com/Open-Blue/zig-runner/blob/v1.4.0/docs/OPERATIONS.md#updating) · [Every commit since v1.3.0](https://github.com/Open-Blue/zig-runner/compare/v1.3.0...v1.4.0)

## v1.3.0 - 2026-12-28
More Docker commands work inside a job, rootless runners can run `services:`, memory is shared more safely between jobs, and a runner can register on GitHub without a long-lived token.

**Before you upgrade**

* **Services:** a port not listed under `ports:` is reached by the service's name only, no longer on `localhost`. Postgres now asks steps for its password. Both are as on GitHub.
* **First jobs:** the default image is set up again, about half a minute, and every step runs once more before it is replayed.
* **Step cache:** it stops for the rest of a job at a step that leaves a process running. Gradle and .NET build daemons count; `--no-daemon` keeps the cache.
* **Stalled steps:** a step that spends half of two minutes waiting for memory at its limit is stopped, with exit code 137. `RUNNER_NATIVE_MEMORY_STALL_SECS=0` turns this off.
* **Log alerts:** about a hundred warnings and errors have a new `kind=`, and steps' output is at the level `debug` in the systemd journal.
* **GitHub App keys:** a key under 2048 bits or over 4096 is refused at start. The keys GitHub makes are accepted.
* **`RUNNER_MEM_PER_JOB_MB`** is ignored, with a warning. Set `RUNNER_NATIVE_MEM_PER_JOB_MB`.

### Added

**Docker in a job** (with `RUNNER_NATIVE_DOCKER_API=true`)

* `docker exec` runs a command in a running container. ([#950](https://github.com/Open-Blue/zig-runner/pull/950))
* `docker save` exports an image, so scanners such as grype work. ([#955](https://github.com/Open-Blue/zig-runner/pull/955))
* `docker run -v` and `--mount type=bind` mount the step's own files. ([#942](https://github.com/Open-Blue/zig-runner/pull/942))
* `docker run -t` gives the container a terminal. ([#926](https://github.com/Open-Blue/zig-runner/pull/926))
* `docker run -p 8080:8888` publishes a port under another number. ([#925](https://github.com/Open-Blue/zig-runner/pull/925))
* `docker images` takes the filters `reference`, `dangling` and `label`. ([#919](https://github.com/Open-Blue/zig-runner/pull/919))
* `docker/setup-qemu-action` passes when the host has QEMU's handlers registered. ([#851](https://github.com/Open-Blue/zig-runner/pull/851))

**Registering**

* On GitHub, a registration token is enough: `RUNNER_GITHUB_REGISTRATIONS=true`. No `GH_TOKEN` or GitHub App is needed. ([#917](https://github.com/Open-Blue/zig-runner/pull/917))
* `zig-runner token` makes a registration token for GitHub, Gitea or Forgejo from the command line. ([#951](https://github.com/Open-Blue/zig-runner/pull/951))

**Jobs and steps**

* A rootless runner runs `services:`, with their ports. `zig-runner --check` says what the machine is missing. ([#878](https://github.com/Open-Blue/zig-runner/pull/878))
* A step that stalls at its memory limit is stopped, with the reason in its log. ([#869](https://github.com/Open-Blue/zig-runner/pull/869))
* The default image has the libraries native addons build with: `libpq-dev`, `libssl-dev`, `zlib1g-dev`, `libffi-dev`, `libyaml-dev` and `libsqlite3-dev`. ([#851](https://github.com/Open-Blue/zig-runner/pull/851))

**Forgejo**

* Jobs can request OIDC id tokens, and a pool fetches a job for each free runner at once. ([#874](https://github.com/Open-Blue/zig-runner/pull/874))
* Runners can choose waiting jobs by the memory they need, on one machine or several: `RUNNER_FORGEJO_JOB_PICK`. ([#939](https://github.com/Open-Blue/zig-runner/pull/939), [#944](https://github.com/Open-Blue/zig-runner/pull/944))
* A job whose fetch lost its answer is fetched again instead of timing out. ([#898](https://github.com/Open-Blue/zig-runner/pull/898))
* Steps get `FORGEJO_ACTION` and its path, repository and ref variables. ([#859](https://github.com/Open-Blue/zig-runner/pull/859))

**Running the runner**

* The log says whose job was taken, and how much of a job's traffic the network rules blocked. ([#957](https://github.com/Open-Blue/zig-runner/pull/957), [#962](https://github.com/Open-Blue/zig-runner/pull/962))
* A memory leak report says where the memory was allocated, and releases carry debug info. ([#876](https://github.com/Open-Blue/zig-runner/pull/876))
* GitHub's tokens are signed with the `ring` library instead of the runner's own code. ([#891](https://github.com/Open-Blue/zig-runner/pull/891))

### Fixed

**Steps and actions**

* A server or database one step starts keeps running until the job ends, and later steps reach it. Needs a root runner on Linux 5.14 or later. ([#979](https://github.com/Open-Blue/zig-runner/pull/979))
* Tools that write to `~/.config` or `~/.local` in the default image no longer fail or hang. ([#977](https://github.com/Open-Blue/zig-runner/pull/977))
* Actions can change their own files, and make directories beside themselves. ([#973](https://github.com/Open-Blue/zig-runner/pull/973), [#976](https://github.com/Open-Blue/zig-runner/pull/976))
* Steps see `ImageOS`, which actions such as `erlef/setup-beam` need. ([#973](https://github.com/Open-Blue/zig-runner/pull/973))
* Checkouts and actions work in an image with no `find`, such as `rockylinux:8`. ([#974](https://github.com/Open-Blue/zig-runner/pull/974))
* The default image has `bc`. ([#943](https://github.com/Open-Blue/zig-runner/pull/943))
* A server and a client on `localhost` find each other, whether over IPv4 or IPv6. ([#872](https://github.com/Open-Blue/zig-runner/pull/872))
* An error of several lines early in a step no longer crashes the runner. ([#879](https://github.com/Open-Blue/zig-runner/pull/879))
* A priority pause under way as a step starts no longer counts against the step's `timeout-minutes`. ([#893](https://github.com/Open-Blue/zig-runner/pull/893))

**Services and Docker**

* A service sees steps connect from the job's address, not from its own loopback. ([#907](https://github.com/Open-Blue/zig-runner/pull/907))
* Health checks run when Docker runs them, so a service is not called ready too early. ([#864](https://github.com/Open-Blue/zig-runner/pull/864))
* A service whose start-up script uses `sudo` starts. ([#868](https://github.com/Open-Blue/zig-runner/pull/868))
* `docker/build-push-action` and `docker/setup-buildx-action` work with GitHub's build details. ([#865](https://github.com/Open-Blue/zig-runner/pull/865), [#904](https://github.com/Open-Blue/zig-runner/pull/904))
* `docker buildx build` no longer fails now and then on a busy machine. ([#895](https://github.com/Open-Blue/zig-runner/pull/895))
* `docker run -u` works with user ids over 65536. ([#953](https://github.com/Open-Blue/zig-runner/pull/953))
* A bind mount is always taken from the process that asked for it. ([#958](https://github.com/Open-Blue/zig-runner/pull/958))
* A job's network has a name like GitHub's, instead of `dagger`. ([#866](https://github.com/Open-Blue/zig-runner/pull/866))

**Memory and disk**

* Jobs start only while they fit in the memory all jobs share, and keep their share until their peak has passed. ([#918](https://github.com/Open-Blue/zig-runner/pull/918), [#964](https://github.com/Open-Blue/zig-runner/pull/964))
* If jobs together still run out of memory, the newest one's step is stopped instead of all of them stalling. ([#905](https://github.com/Open-Blue/zig-runner/pull/905))
* A job that needs nearly all the memory no longer waits for a tiny one to end. ([#967](https://github.com/Open-Blue/zig-runner/pull/967), [#969](https://github.com/Open-Blue/zig-runner/pull/969))
* A step that only fills its file cache is far less likely to be killed on Linux 7.0. ([#875](https://github.com/Open-Blue/zig-runner/pull/875))
* Preparing the store at start gives way to jobs. ([#972](https://github.com/Open-Blue/zig-runner/pull/972))
* The store frees space below its disk floor even when everything in it was used recently. ([#850](https://github.com/Open-Blue/zig-runner/pull/850))

**Gitea and Forgejo**

* Output that is not UTF-8 no longer fails a job. ([#975](https://github.com/Open-Blue/zig-runner/pull/975))
* Jobs can check out from an instance on the runner's own machine. ([#897](https://github.com/Open-Blue/zig-runner/pull/897))
* A cache restore gets the newest entry even when two were saved in the same millisecond. ([#846](https://github.com/Open-Blue/zig-runner/pull/846))

**Running the runner**

* A scale set (experimental) runs the jobs GitHub assigns it, and reports how many more it has room for. ([#945](https://github.com/Open-Blue/zig-runner/pull/945))
* With `RUNNER_FORGEJO_JOB_PICK`, a job that nearly fills an idle machine no longer waits forever. ([#947](https://github.com/Open-Blue/zig-runner/pull/947))
* Runners on one machine keep each other's DNS rules. ([#924](https://github.com/Open-Blue/zig-runner/pull/924))
* A restart takes jobs at once instead of downloading Zig again. ([#937](https://github.com/Open-Blue/zig-runner/pull/937))
* A runner that stops no longer hangs now and then. ([#972](https://github.com/Open-Blue/zig-runner/pull/972))
* Zig caches: versions jobs installed are seeded again, builds no longer lose their files to another job, and a small leak is gone. ([#862](https://github.com/Open-Blue/zig-runner/pull/862), [#896](https://github.com/Open-Blue/zig-runner/pull/896), [#909](https://github.com/Open-Blue/zig-runner/pull/909))
* Untrusted events get package caches of their own, and the runner warns when others can read its key files. ([#957](https://github.com/Open-Blue/zig-runner/pull/957))
* Every log line of a step's output says which job and step it came from. ([#961](https://github.com/Open-Blue/zig-runner/pull/961))
* Warnings and errors share one format, each with its own `kind=`. ([#876](https://github.com/Open-Blue/zig-runner/pull/876))
* The memory gate no longer keeps records from the removed Dagger backend. ([#861](https://github.com/Open-Blue/zig-runner/pull/861))

[Updating a machine](https://github.com/Open-Blue/zig-runner/blob/v1.3.0/docs/OPERATIONS.md#updating) · [Every commit since v1.2.0](https://github.com/Open-Blue/zig-runner/compare/v1.2.0...v1.3.0)

## v1.2.0 - 2026-12-19

More real workflows run unchanged: common tools in the default image, build secrets and private images, and `actions/cache` on Gitea and Forgejo.

**Before you upgrade**

* One job may now use all the memory jobs share, instead of two thirds of it. `RUNNER_NATIVE_MEMORY_MAX_MB` sets a smaller limit.

### Added

* Builds with `provenance: mode=max` work. ([#797](https://github.com/Open-Blue/zig-runner/pull/797))
* Builds can start from private images, with the login from `docker/login-action`. ([#802](https://github.com/Open-Blue/zig-runner/pull/802))
* `RUN --mount=type=secret` works. ([#818](https://github.com/Open-Blue/zig-runner/pull/818))
* `zig-runner --check` says whether a machine can run jobs, before it has a token. ([#820](https://github.com/Open-Blue/zig-runner/pull/820))
* `cache-from` and `cache-to` with `type=gha` work, from the runner's own store. ([#827](https://github.com/Open-Blue/zig-runner/pull/827))
* The built-in checkout supports `sparse-checkout`. ([#830](https://github.com/Open-Blue/zig-runner/pull/830))
* A service's image can be an expression, such as `postgres:${{ matrix.pg }}`. ([#828](https://github.com/Open-Blue/zig-runner/pull/828))
* Other build cache types (`registry`, `inline`, `local`, `s3`) are skipped with a warning instead of failing the build. ([#832](https://github.com/Open-Blue/zig-runner/pull/832))
* `actions/cache` saves and restores on Gitea and Forgejo. ([#842](https://github.com/Open-Blue/zig-runner/pull/842))
* A job container's `options:`, `ports:` and `volumes:` can be expressions. ([#834](https://github.com/Open-Blue/zig-runner/pull/834))
* The default image has Node.js, Yarn, Maven, the Docker CLI with buildx, and `gh`. ([#838](https://github.com/Open-Blue/zig-runner/pull/838))
* Experimental: `RUNNER_SCALE_SET` makes a pool a GitHub scale set, which takes only the jobs it has memory for. ([#844](https://github.com/Open-Blue/zig-runner/pull/844))

### Fixed

* A runner whose token is refused stops before it downloads anything. ([#803](https://github.com/Open-Blue/zig-runner/pull/803))
* The runner's git settings no longer leave an empty file in the job. ([#806](https://github.com/Open-Blue/zig-runner/pull/806))
* The hint about Ubuntu's user-namespace restriction is reliable. ([#821](https://github.com/Open-Blue/zig-runner/pull/821))
* A fetch whose connection hangs is stopped after 60 s and retried. ([#823](https://github.com/Open-Blue/zig-runner/pull/823))
* A log upload is retried after GitHub's rate limit. ([#824](https://github.com/Open-Blue/zig-runner/pull/824))
* One lost DNS packet is no longer logged as a failed lookup. ([#831](https://github.com/Open-Blue/zig-runner/pull/831))
* `${{ github.workspace }}` is set on Gitea and Forgejo, and a checkout `path:` may be absolute. ([#836](https://github.com/Open-Blue/zig-runner/pull/836))
* On Gitea 28 and later, reusable workflows run, trusted as the event that started them is. ([#836](https://github.com/Open-Blue/zig-runner/pull/836))
* On Gitea and Forgejo, checkouts work in images with no git. ([#836](https://github.com/Open-Blue/zig-runner/pull/836))
* Two jobs installing the same tool at once no longer break each other. ([#837](https://github.com/Open-Blue/zig-runner/pull/837))
* A Zig job no longer waits minutes for its cache to be built. ([#843](https://github.com/Open-Blue/zig-runner/pull/843))
* A runner whose token request fails on the network retries it instead of registering again. ([#840](https://github.com/Open-Blue/zig-runner/pull/840))
* One job may use all the memory jobs share while the rest is free. ([#841](https://github.com/Open-Blue/zig-runner/pull/841))

### Security

* TLS uses rustls 0.23.49. ([#808](https://github.com/Open-Blue/zig-runner/pull/808))

Also changes to tests, CI, docs and code layout ([#795](https://github.com/Open-Blue/zig-runner/pull/795), [#796](https://github.com/Open-Blue/zig-runner/pull/796), [#804](https://github.com/Open-Blue/zig-runner/pull/804), [#807](https://github.com/Open-Blue/zig-runner/pull/807), [#813](https://github.com/Open-Blue/zig-runner/pull/813), [#814](https://github.com/Open-Blue/zig-runner/pull/814), [#815](https://github.com/Open-Blue/zig-runner/pull/815), [#816](https://github.com/Open-Blue/zig-runner/pull/816), [#819](https://github.com/Open-Blue/zig-runner/pull/819)).

[Every commit since v1.1.0](https://github.com/Open-Blue/zig-runner/compare/v1.1.0...v1.2.0)

## v1.1.0 - 2026-12-17

Docker works inside a job: `docker run`, `docker push` and `docker buildx build`. Machines can also start and stop with demand.

**Before you upgrade**

* A service's option is applied or the job fails naming it. Options such as `--memory` or `--privileged` used to be ignored.
* Zig's and cargo's build caches are kept between a repository's trusted jobs by default. `RUNNER_ZIG_LOCAL_CACHE=false` and `RUNNER_CARGO_TARGET_CACHE=false` turn them off.
* Jobs the runner does not vouch for no longer get the Docker API. `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true` gives it back.

### Added

* `docker run` works in a job, with `create`, `logs`, `ps`, `stop` and the rest. Containers left running end with the job. ([#756](https://github.com/Open-Blue/zig-runner/pull/756))
* `docker push` works, with the login from `docker login`. ([#758](https://github.com/Open-Blue/zig-runner/pull/758))
* Zig's and cargo's build caches are kept between a repository's trusted jobs by default. ([#772](https://github.com/Open-Blue/zig-runner/pull/772))
* `docker buildx build`, `docker/build-push-action` and `docker/setup-buildx-action` work. ([#774](https://github.com/Open-Blue/zig-runner/pull/774))
* `RUNNER_IDLE_EXIT=15m` stops a pool that has had no job for that long, so its machine can power off. ([#788](https://github.com/Open-Blue/zig-runner/pull/788))
* `zig-runner scale` starts machines when jobs are waiting for them, and can be paused for maintenance. ([#788](https://github.com/Open-Blue/zig-runner/pull/788), [#792](https://github.com/Open-Blue/zig-runner/pull/792))

### Fixed

* Changing the machine's clock no longer moves timeouts. ([#747](https://github.com/Open-Blue/zig-runner/pull/747))
* Steps and services get the stack limit the runner was started with. ([#750](https://github.com/Open-Blue/zig-runner/pull/750))
* A cancelled job is never reported as failed. ([#751](https://github.com/Open-Blue/zig-runner/pull/751), [#752](https://github.com/Open-Blue/zig-runner/pull/752))
* A refused image pull says the registry's own reason. ([#755](https://github.com/Open-Blue/zig-runner/pull/755))
* Images keep their `LABEL`s. ([#759](https://github.com/Open-Blue/zig-runner/pull/759))
* A service's options are applied or refused, never ignored. ([#761](https://github.com/Open-Blue/zig-runner/pull/761))
* GitHub's rate limit no longer stops the runner: it waits for the reset. ([#764](https://github.com/Open-Blue/zig-runner/pull/764))
* Zig jobs with no prepared cache can compile again. ([#772](https://github.com/Open-Blue/zig-runner/pull/772))
* JavaScript actions Bun cannot load run with Node, and an error of the runner's own fails one job instead of stopping the runner. ([#787](https://github.com/Open-Blue/zig-runner/pull/787))
* A rootless runner no longer refuses the store it has just made on Ubuntu. ([#793](https://github.com/Open-Blue/zig-runner/pull/793))
* A wrong `GH_SCOPE` or flag says what is expected. ([#793](https://github.com/Open-Blue/zig-runner/pull/793))
* Stopping `zig-runner scale` also ends the commands it started. ([#792](https://github.com/Open-Blue/zig-runner/pull/792))

### Security

* Jobs the runner does not vouch for no longer get the Docker API. ([#760](https://github.com/Open-Blue/zig-runner/pull/760))

Also changes to tests, CI, docs and code layout ([#748](https://github.com/Open-Blue/zig-runner/pull/748), [#749](https://github.com/Open-Blue/zig-runner/pull/749), [#751](https://github.com/Open-Blue/zig-runner/pull/751), [#753](https://github.com/Open-Blue/zig-runner/pull/753), [#754](https://github.com/Open-Blue/zig-runner/pull/754), [#757](https://github.com/Open-Blue/zig-runner/pull/757), [#762](https://github.com/Open-Blue/zig-runner/pull/762), [#763](https://github.com/Open-Blue/zig-runner/pull/763), [#765](https://github.com/Open-Blue/zig-runner/pull/765), [#766](https://github.com/Open-Blue/zig-runner/pull/766), [#767](https://github.com/Open-Blue/zig-runner/pull/767), [#768](https://github.com/Open-Blue/zig-runner/pull/768), [#769](https://github.com/Open-Blue/zig-runner/pull/769), [#770](https://github.com/Open-Blue/zig-runner/pull/770), [#771](https://github.com/Open-Blue/zig-runner/pull/771), [#773](https://github.com/Open-Blue/zig-runner/pull/773), [#790](https://github.com/Open-Blue/zig-runner/pull/790), [#791](https://github.com/Open-Blue/zig-runner/pull/791), [#793](https://github.com/Open-Blue/zig-runner/pull/793)).

[Every commit since v1.0.0](https://github.com/Open-Blue/zig-runner/compare/v1.0.0...v1.1.0)

## v1.0.0 - 2026-12-12

Every job runs natively: the Dagger engine is gone. Jobs can also build images with `docker build`.

**Before you upgrade**

* Remove the Dagger engine and its settings. `RUNNER_BACKEND`, `RUNNER_ENGINE` and `RUNNER_DAGGER_NESTING` stop the runner unless set to `native`, `none` and `false`; the others are ignored with a warning.
* A job native cannot run now fails in "Set up job", saying why, where it used to go to Dagger.
* On a root runner, jobs no longer reach private networks around the host. `RUNNER_NATIVE_EGRESS_ALLOW` names the ones they may.

### Added

* With `RUNNER_NATIVE_DOCKER_API=true`, a job can `docker build`, `tag`, `rmi` and list images of its own.
* Docker builds can `RUN` as a non-root user on a root runner. ([#736](https://github.com/Open-Blue/zig-runner/pull/736))
* `ADD` unpacks tar archives.
* `RUN --mount=type=cache` works. ([#736](https://github.com/Open-Blue/zig-runner/pull/736))

### Removed

* The Dagger backend. Every job's steps run natively. ([#727](https://github.com/Open-Blue/zig-runner/pull/727))
* The Dagger backend's settings. ([#729](https://github.com/Open-Blue/zig-runner/pull/729))

### Fixed

* Log lines over 512 bytes are cut instead of left out. ([#704](https://github.com/Open-Blue/zig-runner/pull/704))
* The undocumented `--inspect` mode is gone. ([#715](https://github.com/Open-Blue/zig-runner/pull/715))
* A step whose `if:` is always false no longer fails the job. ([#718](https://github.com/Open-Blue/zig-runner/pull/718))
* In a `container:` job, `GITHUB_PATH` entries come before the container's own `PATH`. ([#719](https://github.com/Open-Blue/zig-runner/pull/719))
* Requests to the kernel about the jobs' network no longer carry uninitialised bytes. ([#725](https://github.com/Open-Blue/zig-runner/pull/725))
* Log lines and error messages no longer mention Dagger. ([#730](https://github.com/Open-Blue/zig-runner/pull/730))
* A build context may hold a file named `.wh.<name>`. ([#736](https://github.com/Open-Blue/zig-runner/pull/736))
* A step's `trap ... INT` works even when the runner itself was started ignoring SIGINT. ([#738](https://github.com/Open-Blue/zig-runner/pull/738))

### Security

* Jobs on a root runner can no longer reach the private networks around the host. ([#716](https://github.com/Open-Blue/zig-runner/pull/716))
* A native step no longer inherits files the runner was started with. GHSA-wwh5-97pv-c5gh ([#744](https://github.com/Open-Blue/zig-runner/pull/744))

Also changes to tests, CI, docs and code layout ([#705](https://github.com/Open-Blue/zig-runner/pull/705), [#706](https://github.com/Open-Blue/zig-runner/pull/706), [#713](https://github.com/Open-Blue/zig-runner/pull/713), [#714](https://github.com/Open-Blue/zig-runner/pull/714), [#717](https://github.com/Open-Blue/zig-runner/pull/717), [#720](https://github.com/Open-Blue/zig-runner/pull/720), [#724](https://github.com/Open-Blue/zig-runner/pull/724), [#728](https://github.com/Open-Blue/zig-runner/pull/728), [#739](https://github.com/Open-Blue/zig-runner/pull/739), [#740](https://github.com/Open-Blue/zig-runner/pull/740), [#741](https://github.com/Open-Blue/zig-runner/pull/741), [#742](https://github.com/Open-Blue/zig-runner/pull/742), [#743](https://github.com/Open-Blue/zig-runner/pull/743), [#745](https://github.com/Open-Blue/zig-runner/pull/745)).

[Every commit since v0.39.0](https://github.com/Open-Blue/zig-runner/compare/v0.39.0...v1.0.0)

## v0.39.0 - 2026-12-06

### Fixed

* Failed requests are logged without the URL's query, which can hold a token. ([#677](https://github.com/Open-Blue/zig-runner/pull/677), [#689](https://github.com/Open-Blue/zig-runner/pull/689), [#696](https://github.com/Open-Blue/zig-runner/pull/696))
* A live log that stops being read no longer holds up a job's end. ([#679](https://github.com/Open-Blue/zig-runner/pull/679))
* A stalled checkout ends after 30 s and is retried. ([#680](https://github.com/Open-Blue/zig-runner/pull/680))
* Failed TLS handshakes and stalled downloads are retried, or fail at once when a retry cannot help. ([#682](https://github.com/Open-Blue/zig-runner/pull/682))
* The Docker API's socket says why it could not be opened. ([#693](https://github.com/Open-Blue/zig-runner/pull/693))
* A cancel that comes while a log line is written is no longer lost. ([#697](https://github.com/Open-Blue/zig-runner/pull/697))

### Security

* A Dockerfile's `ADD` of a URL no longer reaches the host, cloud metadata or private networks. `RUNNER_NATIVE_ADD_ALLOW_PRIVATE=1` allows private ones. ([#678](https://github.com/Open-Blue/zig-runner/pull/678))
* Image pulls use libzstd 1.6.0, which fixes CVE-2026-124851. ([#673](https://github.com/Open-Blue/zig-runner/pull/673))

Also changes to tests, CI, docs and code layout ([#675](https://github.com/Open-Blue/zig-runner/pull/675), [#690](https://github.com/Open-Blue/zig-runner/pull/690), [#691](https://github.com/Open-Blue/zig-runner/pull/691), [#692](https://github.com/Open-Blue/zig-runner/pull/692), [#694](https://github.com/Open-Blue/zig-runner/pull/694), [#695](https://github.com/Open-Blue/zig-runner/pull/695), [#698](https://github.com/Open-Blue/zig-runner/pull/698), [#699](https://github.com/Open-Blue/zig-runner/pull/699), [#700](https://github.com/Open-Blue/zig-runner/pull/700), [#701](https://github.com/Open-Blue/zig-runner/pull/701), [#702](https://github.com/Open-Blue/zig-runner/pull/702), [#703](https://github.com/Open-Blue/zig-runner/pull/703)).

[Every commit since v0.38.1](https://github.com/Open-Blue/zig-runner/compare/v0.38.1...v0.39.0)

## v0.38.1 - 2026-12-04

### Fixed

* When the registry fails, a tag known to have moved no longer runs its old image. ([#681](https://github.com/Open-Blue/zig-runner/pull/681))
* `RUNNER_NATIVE_SETTLE_WINDOW_MS` is at most 1000. ([#685](https://github.com/Open-Blue/zig-runner/pull/685))
* A native job can no longer redirect the host's traffic for its address to another job. ([#684](https://github.com/Open-Blue/zig-runner/pull/684))

Also changes to tests, CI, docs and code layout ([#683](https://github.com/Open-Blue/zig-runner/pull/683)).

[Every commit since v0.38.0](https://github.com/Open-Blue/zig-runner/compare/v0.38.0...v0.38.1)

## v0.38.0 - 2026-11-21

Gitea and Forgejo support is complete enough to document, and fetches survive network failures.

### Added

* Gitea and Forgejo steps get the variables their own runners set. ([#593](https://github.com/Open-Blue/zig-runner/pull/593))
* A Gitea service's `cmd:` works. ([#592](https://github.com/Open-Blue/zig-runner/pull/592), [#594](https://github.com/Open-Blue/zig-runner/pull/594))
* [docs/GITEA.md](https://github.com/Open-Blue/zig-runner/blob/v0.38.0/docs/GITEA.md) explains how to serve a Gitea or Forgejo instance. ([#595](https://github.com/Open-Blue/zig-runner/pull/595))
* Gitea and Forgejo jobs can upload and download artifacts. ([#600](https://github.com/Open-Blue/zig-runner/pull/600))
* Native jobs that end together can share one disk sync (`RUNNER_NATIVE_SETTLE_WINDOW_MS`, off by default). ([#544](https://github.com/Open-Blue/zig-runner/pull/544))
* Gitea and Forgejo jobs fetch actions from where the instance says, and read every form of `uses:` it allows. ([#592](https://github.com/Open-Blue/zig-runner/pull/592), [#594](https://github.com/Open-Blue/zig-runner/pull/594), [#654](https://github.com/Open-Blue/zig-runner/pull/654))

### Fixed

* An action's owner, name and ref are checked before anything is fetched. ([#592](https://github.com/Open-Blue/zig-runner/pull/592))
* Two actions, servers or refs with similar names no longer share a directory.
* Fetching actions and checkouts is retried after a network failure. ([#601](https://github.com/Open-Blue/zig-runner/pull/601))
* In an image with no git, actions are downloaded only from the instance and its default actions server. ([#592](https://github.com/Open-Blue/zig-runner/pull/592))
* git no longer starts maintenance in the background of the runner's own fetches. ([#615](https://github.com/Open-Blue/zig-runner/pull/615))
* Container images cost far fewer registry requests, and a stored image is used for at most a day when the registry is down (`RUNNER_IMAGE_TAG_MAX_STALE`). ([#644](https://github.com/Open-Blue/zig-runner/pull/644), [#649](https://github.com/Open-Blue/zig-runner/pull/649))
* The live log and all downloads use the Rust network library, and certificates added after the start are found. ([#650](https://github.com/Open-Blue/zig-runner/pull/650), [#655](https://github.com/Open-Blue/zig-runner/pull/655), [#656](https://github.com/Open-Blue/zig-runner/pull/656))

### Security

* A native job can no longer confuse the jobs' network with made-up hardware addresses. ([#642](https://github.com/Open-Blue/zig-runner/pull/642), [#648](https://github.com/Open-Blue/zig-runner/pull/648))

Also changes to tests, CI, docs and code layout ([#597](https://github.com/Open-Blue/zig-runner/pull/597), [#609](https://github.com/Open-Blue/zig-runner/pull/609), [#611](https://github.com/Open-Blue/zig-runner/pull/611), [#612](https://github.com/Open-Blue/zig-runner/pull/612), [#614](https://github.com/Open-Blue/zig-runner/pull/614), [#629](https://github.com/Open-Blue/zig-runner/pull/629), [#633](https://github.com/Open-Blue/zig-runner/pull/633), [#634](https://github.com/Open-Blue/zig-runner/pull/634), [#635](https://github.com/Open-Blue/zig-runner/pull/635), [#636](https://github.com/Open-Blue/zig-runner/pull/636), [#637](https://github.com/Open-Blue/zig-runner/pull/637), [#639](https://github.com/Open-Blue/zig-runner/pull/639), [#640](https://github.com/Open-Blue/zig-runner/pull/640), [#641](https://github.com/Open-Blue/zig-runner/pull/641), [#643](https://github.com/Open-Blue/zig-runner/pull/643), [#645](https://github.com/Open-Blue/zig-runner/pull/645), [#646](https://github.com/Open-Blue/zig-runner/pull/646), [#647](https://github.com/Open-Blue/zig-runner/pull/647), [#652](https://github.com/Open-Blue/zig-runner/pull/652), [#658](https://github.com/Open-Blue/zig-runner/pull/658)).

[Every commit since v0.37.0](https://github.com/Open-Blue/zig-runner/compare/v0.37.0...v0.38.0)

## v0.37.0 - 2026-11-20

### Added

* A job paused for a more important one keeps its step timeouts. ([#591](https://github.com/Open-Blue/zig-runner/pull/591))

### Fixed

* Jobs reach a Gitea or Forgejo that runs in Docker on the same machine. ([#602](https://github.com/Open-Blue/zig-runner/pull/602))
* The runner builds on machines that have libunwind's development package. ([#617](https://github.com/Open-Blue/zig-runner/pull/617))
* A runner with a GitHub App retries when its first request fails on the network, instead of exiting. ([#618](https://github.com/Open-Blue/zig-runner/pull/618))

### Security

* A native job on a root runner can no longer send packets as another job. ([#606](https://github.com/Open-Blue/zig-runner/pull/606))

Also changes to tests, CI, docs and code layout ([#599](https://github.com/Open-Blue/zig-runner/pull/599), [#607](https://github.com/Open-Blue/zig-runner/pull/607), [#608](https://github.com/Open-Blue/zig-runner/pull/608), [#613](https://github.com/Open-Blue/zig-runner/pull/613), [#619](https://github.com/Open-Blue/zig-runner/pull/619), [#621](https://github.com/Open-Blue/zig-runner/pull/621), [#623](https://github.com/Open-Blue/zig-runner/pull/623), [#625](https://github.com/Open-Blue/zig-runner/pull/625), [#626](https://github.com/Open-Blue/zig-runner/pull/626), [#631](https://github.com/Open-Blue/zig-runner/pull/631), [#632](https://github.com/Open-Blue/zig-runner/pull/632)).

[Every commit since v0.36.0](https://github.com/Open-Blue/zig-runner/compare/v0.36.0...v0.37.0)

## v0.36.0 - 2026-11-19

### Added

* `RUNNER_CARGO_TARGET_CACHE=true` keeps cargo's build output between a repository's jobs. ([#581](https://github.com/Open-Blue/zig-runner/pull/581))
* A first step towards Docker in native jobs: `RUNNER_NATIVE_DOCKER_API=true` gives each job a Docker API of its own. It answers only version and info requests yet. ([#586](https://github.com/Open-Blue/zig-runner/pull/586))

### Fixed

* Restarting the service no longer kills running jobs. Existing units need `KillMode=mixed` added by hand. ([#584](https://github.com/Open-Blue/zig-runner/pull/584))

Also changes to tests, CI, docs and code layout ([#583](https://github.com/Open-Blue/zig-runner/pull/583), [#585](https://github.com/Open-Blue/zig-runner/pull/585), [#587](https://github.com/Open-Blue/zig-runner/pull/587), [#588](https://github.com/Open-Blue/zig-runner/pull/588), [#589](https://github.com/Open-Blue/zig-runner/pull/589), [#590](https://github.com/Open-Blue/zig-runner/pull/590), [#598](https://github.com/Open-Blue/zig-runner/pull/598)).

[Every commit since v0.35.0](https://github.com/Open-Blue/zig-runner/compare/v0.35.0...v0.36.0)

## v0.35.0 - 2026-11-16

Gitea and Forgejo jobs run, the network code moves to Rust's hyper and rustls, and native jobs need the Dagger engine far less.

**Before you upgrade**

* No job swaps unless its container asks for it with `--memory-swap` and `RUNNER_NATIVE_SWAP=true`.
* The runner's warnings and errors have a new format, `kind=… key=value`: check any alerts on its log.

### Added

* Gitea and Forgejo jobs run, with logs, outputs, cancels and time limits. ([#529](https://github.com/Open-Blue/zig-runner/pull/529))
* The log has a line for each step's time and resources, and one for each request (`RUNNER_LOG_REQUESTS=0` turns those off). ([#541](https://github.com/Open-Blue/zig-runner/pull/541))
* Native jobs can reach the Gitea or Forgejo instance they came from, so `actions/checkout` works. ([#529](https://github.com/Open-Blue/zig-runner/pull/529))
* Requests, downloads, uploads and image pulls use Rust's hyper and rustls, with proxy settings and much less memory for large files. ([#536](https://github.com/Open-Blue/zig-runner/pull/536), [#541](https://github.com/Open-Blue/zig-runner/pull/541), [#547](https://github.com/Open-Blue/zig-runner/pull/547), [#552](https://github.com/Open-Blue/zig-runner/pull/552))
* TLS to the database uses rustls, with client certificates and private CAs. It checks certificates more strictly. ([#540](https://github.com/Open-Blue/zig-runner/pull/540))
* Jobs in images with no git, such as Alpine's, can check out and fetch actions. ([#545](https://github.com/Open-Blue/zig-runner/pull/545))
* With `RUNNER_ENGINE=none`, a local action may be made by an earlier step. ([#546](https://github.com/Open-Blue/zig-runner/pull/546))
* Native containers take `--cpus`, `--cpu-shares`, `--cpuset-cpus`, `--pids-limit` and `--memory-swap`. ([#557](https://github.com/Open-Blue/zig-runner/pull/557))
* The native Dockerfile builder handles multi-stage builds, wildcards, `.dockerignore`, heredocs and `ADD` of a URL. ([#562](https://github.com/Open-Blue/zig-runner/pull/562))
* Job priority (prototype): a policy file or `ZIG_RUNNER_PRIORITY` decides which waiting job starts first (`RUNNER_PRIORITY_POLICY`). ([#558](https://github.com/Open-Blue/zig-runner/pull/558))
* Machines can follow a `stable`, `rc` or `main` deploy channel. ([#553](https://github.com/Open-Blue/zig-runner/pull/553))
* Each native step's log ends with the most memory it used and its limit. ([#572](https://github.com/Open-Blue/zig-runner/pull/572))
* Slow and failed DNS lookups are logged. ([#574](https://github.com/Open-Blue/zig-runner/pull/574))

### Changed

* Image layers unpack 3 times faster or more, with libzstd and zlib-ng. ([#533](https://github.com/Open-Blue/zig-runner/pull/533))
* Masking secrets in logs is 5 to 6 times faster. ([#531](https://github.com/Open-Blue/zig-runner/pull/531))
* Storing a step's files is almost twice as fast. ([#535](https://github.com/Open-Blue/zig-runner/pull/535))
* New connections no longer wait about 40 ms. ([#541](https://github.com/Open-Blue/zig-runner/pull/541))
* The runner's warnings and errors share one format, and its health lines are more exact. ([#539](https://github.com/Open-Blue/zig-runner/pull/539), [#559](https://github.com/Open-Blue/zig-runner/pull/559))
* A request that could take effect twice is no longer sent again after a timeout. ([#552](https://github.com/Open-Blue/zig-runner/pull/552))
* Swap is off for every job unless its container asks for it and `RUNNER_NATIVE_SWAP=true` allows it. ([#557](https://github.com/Open-Blue/zig-runner/pull/557))
* Container images are not looked up in the registry on every job: `RUNNER_IMAGE_TAG_TTL` (300 s) says how long a tag is trusted. ([#575](https://github.com/Open-Blue/zig-runner/pull/575))

### Fixed

* Runners of one machine keep each other's rules for reaching Gitea or Forgejo. ([#538](https://github.com/Open-Blue/zig-runner/pull/538))
* Retries wait as long as GitHub asks. ([#556](https://github.com/Open-Blue/zig-runner/pull/556))
* Running out of memory no longer damages the store or is mistaken for another error. ([#560](https://github.com/Open-Blue/zig-runner/pull/560))
* A request on a connection the server had closed is sent again. ([#547](https://github.com/Open-Blue/zig-runner/pull/547))
* A paused job can be cancelled at once, and a job holding a lock others wait for is not paused. ([#558](https://github.com/Open-Blue/zig-runner/pull/558))
* A native job no longer fails at random while others store results or mount. ([#563](https://github.com/Open-Blue/zig-runner/pull/563))
* A cancel that comes as a step starts is no longer lost. ([#573](https://github.com/Open-Blue/zig-runner/pull/573))

Also changes to tests, CI, docs and code layout ([#533](https://github.com/Open-Blue/zig-runner/pull/533), [#534](https://github.com/Open-Blue/zig-runner/pull/534), [#537](https://github.com/Open-Blue/zig-runner/pull/537), [#540](https://github.com/Open-Blue/zig-runner/pull/540), [#541](https://github.com/Open-Blue/zig-runner/pull/541), [#543](https://github.com/Open-Blue/zig-runner/pull/543), [#554](https://github.com/Open-Blue/zig-runner/pull/554), [#555](https://github.com/Open-Blue/zig-runner/pull/555), [#559](https://github.com/Open-Blue/zig-runner/pull/559), [#561](https://github.com/Open-Blue/zig-runner/pull/561), [#563](https://github.com/Open-Blue/zig-runner/pull/563), [#565](https://github.com/Open-Blue/zig-runner/pull/565), [#566](https://github.com/Open-Blue/zig-runner/pull/566), [#567](https://github.com/Open-Blue/zig-runner/pull/567), [#569](https://github.com/Open-Blue/zig-runner/pull/569), [#570](https://github.com/Open-Blue/zig-runner/pull/570), [#571](https://github.com/Open-Blue/zig-runner/pull/571), [#576](https://github.com/Open-Blue/zig-runner/pull/576), [#577](https://github.com/Open-Blue/zig-runner/pull/577), [#578](https://github.com/Open-Blue/zig-runner/pull/578), [#582](https://github.com/Open-Blue/zig-runner/pull/582)).

[Every commit since v0.34.0](https://github.com/Open-Blue/zig-runner/compare/v0.34.0...v0.35.0)

## v0.34.0 - 2026-11-13

The first step towards serving Gitea and Forgejo.

### Added

* The log shows the runner's own memory, threads and open files, and how each job changed them. ([#519](https://github.com/Open-Blue/zig-runner/pull/519))
* A runner can register with Gitea or Forgejo (`RUNNER_PLATFORM`, `RUNNER_GITEA_URL`). It does not run their jobs yet. ([#526](https://github.com/Open-Blue/zig-runner/pull/526))
* Gitea and Forgejo jobs are read into the same form as GitHub's. ([#527](https://github.com/Open-Blue/zig-runner/pull/527))

### Fixed

* The runner frees HTTP clients it has replaced, about 160 KB each. ([#518](https://github.com/Open-Blue/zig-runner/pull/518))

[Every commit since v0.33.0](https://github.com/Open-Blue/zig-runner/compare/v0.33.0...v0.34.0)

## v0.33.0 - 2026-11-12

Native jobs start and finish faster, pools on one machine share one memory budget, and the store survives failing disks.

### Added

* Runner pools on one machine share one memory budget. `RUNNER_SHARED_MEMORY_BUDGET=false` turns it off. ([#469](https://github.com/Open-Blue/zig-runner/pull/469))
* A `health:` line each minute shows the machine's memory and load and each running job (`RUNNER_HEALTH_INTERVAL`). ([#479](https://github.com/Open-Blue/zig-runner/pull/479))
* A job's last layer is written to disk after its result is reported. `RUNNER_NATIVE_DEFER_SYNC=false` turns that off. ([#485](https://github.com/Open-Blue/zig-runner/pull/485))

### Changed

* Checking the tool cache is faster, and no longer delays the next job. ([#480](https://github.com/Open-Blue/zig-runner/pull/480), [#481](https://github.com/Open-Blue/zig-runner/pull/481), [#490](https://github.com/Open-Blue/zig-runner/pull/490))
* Native jobs that start together are set up faster. ([#482](https://github.com/Open-Blue/zig-runner/pull/482), [#491](https://github.com/Open-Blue/zig-runner/pull/491))
* Storing a large layer no longer has to change the owner of every file. ([#484](https://github.com/Open-Blue/zig-runner/pull/484), [#487](https://github.com/Open-Blue/zig-runner/pull/487))
* A job that loses a layer to another job keeps caching its later steps. ([#485](https://github.com/Open-Blue/zig-runner/pull/485))
* A native job's end no longer waits for the store's clean-up. `RUNNER_NATIVE_DEFER_COLLECT=false` restores that. ([#489](https://github.com/Open-Blue/zig-runner/pull/489))

### Fixed

* The memory gate reserves a margin (`RUNNER_MEM_MARGIN_PERCENT`), and learns more from a job killed for memory. ([#464](https://github.com/Open-Blue/zig-runner/pull/464))
* A Docker action gets its SIGINT even when the cancel comes as it starts. ([#478](https://github.com/Open-Blue/zig-runner/pull/478), [#510](https://github.com/Open-Blue/zig-runner/pull/510))
* When the disk reports a write error, the job stops storing layers instead of keeping damaged ones. ([#483](https://github.com/Open-Blue/zig-runner/pull/483))
* Two jobs logging at once no longer race for the console. ([#505](https://github.com/Open-Blue/zig-runner/pull/505))
* A stopping runner ends at once while the store is being cleaned up. ([#513](https://github.com/Open-Blue/zig-runner/pull/513))

Also changes to tests, CI, docs and code layout ([#488](https://github.com/Open-Blue/zig-runner/pull/488), [#492](https://github.com/Open-Blue/zig-runner/pull/492), [#493](https://github.com/Open-Blue/zig-runner/pull/493), [#495](https://github.com/Open-Blue/zig-runner/pull/495), [#496](https://github.com/Open-Blue/zig-runner/pull/496), [#497](https://github.com/Open-Blue/zig-runner/pull/497), [#499](https://github.com/Open-Blue/zig-runner/pull/499), [#500](https://github.com/Open-Blue/zig-runner/pull/500), [#503](https://github.com/Open-Blue/zig-runner/pull/503), [#504](https://github.com/Open-Blue/zig-runner/pull/504), [#506](https://github.com/Open-Blue/zig-runner/pull/506), [#508](https://github.com/Open-Blue/zig-runner/pull/508), [#509](https://github.com/Open-Blue/zig-runner/pull/509), [#511](https://github.com/Open-Blue/zig-runner/pull/511), [#512](https://github.com/Open-Blue/zig-runner/pull/512), [#514](https://github.com/Open-Blue/zig-runner/pull/514), [#515](https://github.com/Open-Blue/zig-runner/pull/515), [#516](https://github.com/Open-Blue/zig-runner/pull/516)).

[Every commit since v0.32.0](https://github.com/Open-Blue/zig-runner/compare/v0.32.0...v0.33.0)

## v0.32.0 - 2026-11-10

### Changed

* Hashing uses the CPU's SHA-2 instructions when it has them: 5 to 7 times faster on a Raspberry Pi 5.
* Removing old layers no longer slows a native job's end on a slow disk.

[Every commit since v0.31.0](https://github.com/Open-Blue/zig-runner/compare/v0.31.0...v0.32.0)

## v0.31.0 - 2026-11-10

### Added

* A step that is not replayed says which part of its key changed, and `zig-runner key-diff` compares two. ([#463](https://github.com/Open-Blue/zig-runner/pull/463))

### Changed

* A native job's result is reported before its clean-up, which is also faster. ([#460](https://github.com/Open-Blue/zig-runner/pull/460), [#471](https://github.com/Open-Blue/zig-runner/pull/471))
* The tool cache is checked for the next job in advance. ([#461](https://github.com/Open-Blue/zig-runner/pull/461), [#470](https://github.com/Open-Blue/zig-runner/pull/470))

### Fixed

* The store removes a step's layer before the layers it builds on. ([#462](https://github.com/Open-Blue/zig-runner/pull/462))
* The memory gate no longer learns a job's size from untrusted jobs of the same name. ([#466](https://github.com/Open-Blue/zig-runner/pull/466))
* The native store is checked after every boot again. ([#473](https://github.com/Open-Blue/zig-runner/pull/473))
* A native job retries a lost DNS query sooner. ([#475](https://github.com/Open-Blue/zig-runner/pull/475))

Also changes to tests, CI, docs and code layout ([#459](https://github.com/Open-Blue/zig-runner/pull/459), [#465](https://github.com/Open-Blue/zig-runner/pull/465), [#467](https://github.com/Open-Blue/zig-runner/pull/467), [#468](https://github.com/Open-Blue/zig-runner/pull/468), [#474](https://github.com/Open-Blue/zig-runner/pull/474)).

[Every commit since v0.30.0](https://github.com/Open-Blue/zig-runner/compare/v0.30.0...v0.31.0)

## v0.30.0 - 2026-11-10

### Changed

* Refusing `RUNNER_DAGGER_NESTING` on the native backend now says why, and what to do. ([#449](https://github.com/Open-Blue/zig-runner/pull/449))
* A published port closes a connection quiet for 5 minutes. `RUNNER_NATIVE_PORT_IDLE_TIMEOUT` changes that. ([#451](https://github.com/Open-Blue/zig-runner/pull/451))
* Native jobs that start together share one check of the tool cache. ([#455](https://github.com/Open-Blue/zig-runner/pull/455))

### Fixed

* `RUNNER_ENGINE=cli` names the program it cannot find. ([#450](https://github.com/Open-Blue/zig-runner/pull/450))

Also changes to tests, CI, docs and code layout ([#453](https://github.com/Open-Blue/zig-runner/pull/453), [#454](https://github.com/Open-Blue/zig-runner/pull/454), [#456](https://github.com/Open-Blue/zig-runner/pull/456)).

[Every commit since v0.29.0](https://github.com/Open-Blue/zig-runner/compare/v0.29.0...v0.30.0)

## v0.29.0 - 2026-11-09

Native `container:` jobs can use volumes, published ports and most container options, and images unpack much faster.

### Added

* A native job container's named volumes are kept between jobs, per repository. ([#419](https://github.com/Open-Blue/zig-runner/pull/419))
* Native job containers can mount host directories that `RUNNER_NATIVE_HOST_PATHS` allows. Off by default, and never for untrusted jobs. ([#420](https://github.com/Open-Blue/zig-runner/pull/420))
* The runner can pull the default job image ready made instead of installing its packages. No image is published yet. ([#422](https://github.com/Open-Blue/zig-runner/pull/422))
* Native job containers can publish `ports:`, on 127.0.0.1 unless `RUNNER_NATIVE_PORT_ADDRESSES` allows more. ([#423](https://github.com/Open-Blue/zig-runner/pull/423))
* Docker actions whose image runs as a non-root user work natively on a root runner. ([#444](https://github.com/Open-Blue/zig-runner/pull/444))
* Native job containers take `--hostname`, `--add-host`, `--shm-size`, `--tmpfs`, `--memory` and `--init`. ([#443](https://github.com/Open-Blue/zig-runner/pull/443))

### Changed

* Image layers compressed with zstd unpack many times faster: 1 s instead of 19 s for a 500 MB layer. ([#426](https://github.com/Open-Blue/zig-runner/pull/426))
* A release's provenance file is now named `zig-runner.provenance.intoto.jsonl`. ([#436](https://github.com/Open-Blue/zig-runner/pull/436))
* A container's `--tmpfs` cannot cover the runner's own files, and needs a size when jobs have no memory limit. ([#443](https://github.com/Open-Blue/zig-runner/pull/443))

### Fixed

* Host directories must be mounted `nosuid` and `nodev`, and the runner's own files and keys are refused. ([#420](https://github.com/Open-Blue/zig-runner/pull/420), [#440](https://github.com/Open-Blue/zig-runner/pull/440))
* Published ports must be inside `RUNNER_NATIVE_PORT_RANGE`, and refuse connections from other jobs and containers. ([#423](https://github.com/Open-Blue/zig-runner/pull/423), [#431](https://github.com/Open-Blue/zig-runner/pull/431))
* Named volumes are refused for untrusted jobs and forks, whose caches can no longer push out a repository's own. ([#419](https://github.com/Open-Blue/zig-runner/pull/419), [#430](https://github.com/Open-Blue/zig-runner/pull/430))
* A job no longer goes without its Zig cache when it was removed just after being built. ([#432](https://github.com/Open-Blue/zig-runner/pull/432))
* Cleaning up very large or deep volumes no longer delays a job's end. ([#439](https://github.com/Open-Blue/zig-runner/pull/439))
* A `docker://` step that never runs no longer sends the whole job to Dagger. ([#445](https://github.com/Open-Blue/zig-runner/pull/445))

Also changes to tests, CI, docs and code layout ([#426](https://github.com/Open-Blue/zig-runner/pull/426), [#429](https://github.com/Open-Blue/zig-runner/pull/429), [#433](https://github.com/Open-Blue/zig-runner/pull/433), [#434](https://github.com/Open-Blue/zig-runner/pull/434), [#438](https://github.com/Open-Blue/zig-runner/pull/438), [#442](https://github.com/Open-Blue/zig-runner/pull/442), [#446](https://github.com/Open-Blue/zig-runner/pull/446)).

[Every commit since v0.28.1](https://github.com/Open-Blue/zig-runner/compare/v0.28.1...v0.29.0)

## v0.28.1 - 2026-11-08

### Fixed

* The runner no longer aborts at the first job's end after a start (a v0.28.0 bug), and each pool keeps its own learned sizes. ([#427](https://github.com/Open-Blue/zig-runner/pull/427))

[Every commit since v0.28.0](https://github.com/Open-Blue/zig-runner/compare/v0.28.0...v0.28.1)

## v0.28.0 - 2026-11-08

### Added

* `RUNNER_PREWARM=before-listen` finishes preparing the store before the runner takes any job. ([#418](https://github.com/Open-Blue/zig-runner/pull/418))

### Fixed

* The memory gate keeps what it learned across restarts, and says at start when a job could never fit. ([#416](https://github.com/Open-Blue/zig-runner/pull/416))
* Jobs that usually take under a minute start beside a heavy one that is waiting for memory. ([#421](https://github.com/Open-Blue/zig-runner/pull/421))
* A stop during RUNNER_PREWARM=before-listen is no longer said as a finished warm with the runners about to register, when the stopped warm was done before the wait first looked ([#425](https://github.com/Open-Blue/zig-runner/pull/425))

Also changes to tests, CI, docs and code layout ([#408](https://github.com/Open-Blue/zig-runner/pull/408), [#410](https://github.com/Open-Blue/zig-runner/pull/410), [#411](https://github.com/Open-Blue/zig-runner/pull/411), [#412](https://github.com/Open-Blue/zig-runner/pull/412), [#413](https://github.com/Open-Blue/zig-runner/pull/413), [#417](https://github.com/Open-Blue/zig-runner/pull/417), [#424](https://github.com/Open-Blue/zig-runner/pull/424)).

[Every commit since v0.27.0](https://github.com/Open-Blue/zig-runner/compare/v0.27.0...v0.28.0)

## v0.27.0 - 2026-11-07

### Added

* A native pool prepares its store in the background when it starts. ([#388](https://github.com/Open-Blue/zig-runner/pull/388))
* A native `container:` job can have `volumes:` that live as long as the job. ([#387](https://github.com/Open-Blue/zig-runner/pull/387))
* The engine container can be set with `--engine-container`, as `RUNNER_ENGINE_CONTAINER` does. ([#396](https://github.com/Open-Blue/zig-runner/pull/396))

### Fixed

* A native step gets SIGINT, then SIGTERM, before it is killed on a cancel or timeout, as on GitHub. ([#383](https://github.com/Open-Blue/zig-runner/pull/383))
* A Docker build step cut short by a cancel is never stored as finished. ([#383](https://github.com/Open-Blue/zig-runner/pull/383))
* Small jobs no longer wait behind a heavy one that has not arrived. ([#386](https://github.com/Open-Blue/zig-runner/pull/386))
* The unsupported-step-reference message names the types the runner supports, and `inspect` no longer crashes on an unexpected job message. ([#393](https://github.com/Open-Blue/zig-runner/pull/393))

Also changes to tests, CI, docs and code layout ([#385](https://github.com/Open-Blue/zig-runner/pull/385), [#386](https://github.com/Open-Blue/zig-runner/pull/386), [#390](https://github.com/Open-Blue/zig-runner/pull/390), [#391](https://github.com/Open-Blue/zig-runner/pull/391), [#392](https://github.com/Open-Blue/zig-runner/pull/392), [#394](https://github.com/Open-Blue/zig-runner/pull/394), [#395](https://github.com/Open-Blue/zig-runner/pull/395), [#397](https://github.com/Open-Blue/zig-runner/pull/397), [#398](https://github.com/Open-Blue/zig-runner/pull/398), [#399](https://github.com/Open-Blue/zig-runner/pull/399), [#400](https://github.com/Open-Blue/zig-runner/pull/400), [#401](https://github.com/Open-Blue/zig-runner/pull/401), [#402](https://github.com/Open-Blue/zig-runner/pull/402), [#403](https://github.com/Open-Blue/zig-runner/pull/403), [#404](https://github.com/Open-Blue/zig-runner/pull/404), [#405](https://github.com/Open-Blue/zig-runner/pull/405)).

[Every commit since v0.26.0](https://github.com/Open-Blue/zig-runner/compare/v0.26.0...v0.27.0)

## v0.26.0 - 2026-11-07

The native backend covers most jobs and can run with no Dagger engine at all.

### Added

* Native jobs can use `hashFiles()`. ([#327](https://github.com/Open-Blue/zig-runner/pull/327))
* The systemd unit limits the runner to 90% of the machine's memory. Add `MemoryMax=90%` to an existing install by hand. ([#328](https://github.com/Open-Blue/zig-runner/pull/328))
* Old caches, images and other stored files are removed by age: `RUNNER_NATIVE_VOLUMES_MAX_MB`, `RUNNER_NATIVE_IMAGES_MAX_MB`, `RUNNER_NATIVE_MIN_FREE_PCT`. ([#338](https://github.com/Open-Blue/zig-runner/pull/338), [#339](https://github.com/Open-Blue/zig-runner/pull/339))
* `RUNNER_ENGINE=none` runs the runner with no Dagger engine. A job native cannot run then fails, saying why. ([#348](https://github.com/Open-Blue/zig-runner/pull/348))
* Native checkouts fetch `submodules:`. ([#362](https://github.com/Open-Blue/zig-runner/pull/362))
* A native `container:` job takes `--env`, `--user`, `--workdir` and `--health-*` in `options:`. ([#364](https://github.com/Open-Blue/zig-runner/pull/364))
* An AppArmor profile lets rootless runners work on Ubuntu 23.10 and later. ([#381](https://github.com/Open-Blue/zig-runner/pull/381))

### Fixed

* Bursts of short jobs start sooner when memory frees. ([#330](https://github.com/Open-Blue/zig-runner/pull/330))
* A native re-run replays steps that install tools. ([#332](https://github.com/Open-Blue/zig-runner/pull/332))
* Runners starting together no longer send a native job to Dagger over the firewall rules. ([#333](https://github.com/Open-Blue/zig-runner/pull/333))
* A checkout with `fetch-tags` is no longer replayed with old tags. ([#335](https://github.com/Open-Blue/zig-runner/pull/335))
* Logs are uploaded again after a network failure instead of being lost. ([#336](https://github.com/Open-Blue/zig-runner/pull/336))
* The native store stays under its size limit, and frees layers first when the disk is short. ([#338](https://github.com/Open-Blue/zig-runner/pull/338), [#363](https://github.com/Open-Blue/zig-runner/pull/363))
* A cancel during `hashFiles()` or the tool cache's check is no longer lost. ([#343](https://github.com/Open-Blue/zig-runner/pull/343))
* A job no longer fails when the engine cannot name an image's digest. ([#344](https://github.com/Open-Blue/zig-runner/pull/344))
* On overlayfs, the tool cache is read in full instead of trusting a list that may be out of date. ([#345](https://github.com/Open-Blue/zig-runner/pull/345))
* The memory for `hashFiles()` and the tool cache's checks is limited, each apart from the other. ([#346](https://github.com/Open-Blue/zig-runner/pull/346), [#376](https://github.com/Open-Blue/zig-runner/pull/376))
* "Set up job" warns about each container option the Dagger backend does not apply. ([#370](https://github.com/Open-Blue/zig-runner/pull/370))
* Native jobs together leave the machine a third of its memory, and do not swap. ([#372](https://github.com/Open-Blue/zig-runner/pull/372))
* With `RUNNER_ENGINE=cli`, a cancel or timeout ends the running step. ([#315](https://github.com/Open-Blue/zig-runner/pull/315))
* A container's own `env:` wins over `-e` in its `options:`, and an unknown `--user` fails the job. ([#373](https://github.com/Open-Blue/zig-runner/pull/373))
* `RUNNER_ENGINE=none` checks at start that native steps can run. ([#375](https://github.com/Open-Blue/zig-runner/pull/375))
* When a native job runs out of memory, all of its step's processes end together, and its services survive. ([#382](https://github.com/Open-Blue/zig-runner/pull/382))

### Security

* A job can no longer use a symlink to have a cache mounted somewhere else. ([#347](https://github.com/Open-Blue/zig-runner/pull/347), [#371](https://github.com/Open-Blue/zig-runner/pull/371))
* Native steps have their user's supplementary groups, as on Dagger, and hashFiles counts that same list, so editing /etc/group gains a step nothing ([#374](https://github.com/Open-Blue/zig-runner/pull/374))
* On a native backend, hashFiles() refuses a file the step's user could not read, as under Dagger, such as through a link to /etc/shadow ([#366](https://github.com/Open-Blue/zig-runner/pull/366))

Also changes to tests, CI, docs and code layout ([#329](https://github.com/Open-Blue/zig-runner/pull/329), [#331](https://github.com/Open-Blue/zig-runner/pull/331), [#334](https://github.com/Open-Blue/zig-runner/pull/334), [#337](https://github.com/Open-Blue/zig-runner/pull/337), [#340](https://github.com/Open-Blue/zig-runner/pull/340), [#342](https://github.com/Open-Blue/zig-runner/pull/342), [#349](https://github.com/Open-Blue/zig-runner/pull/349), [#365](https://github.com/Open-Blue/zig-runner/pull/365), [#384](https://github.com/Open-Blue/zig-runner/pull/384)).

[Every commit since v0.25.0](https://github.com/Open-Blue/zig-runner/compare/v0.25.0...v0.26.0)

## v0.25.0 - 2026-11-06

### Fixed

* A native job near its memory limit gets more while the machine has memory to spare. ([#306](https://github.com/Open-Blue/zig-runner/pull/306))
* Storing a native step's result takes about half as long, and no longer waits for other writes. ([#309](https://github.com/Open-Blue/zig-runner/pull/309), [#310](https://github.com/Open-Blue/zig-runner/pull/310))
* With `RUNNER_ZIG_LOCAL_CACHE`, an unchanged commit no longer compiles again. ([#319](https://github.com/Open-Blue/zig-runner/pull/319))
* Running out of memory during a log upload is reported as that. ([#314](https://github.com/Open-Blue/zig-runner/pull/314))
* A re-run of the same commit replays its steps again: 2 s instead of 41-48 s. ([#320](https://github.com/Open-Blue/zig-runner/pull/320))
* A Docker action is built again when its base image's tag has moved. ([#317](https://github.com/Open-Blue/zig-runner/pull/317))
* A native job no longer fails at random while another job stores its results. ([#324](https://github.com/Open-Blue/zig-runner/pull/324))
* A long-running runner no longer loses GitHub when a certificate is renewed. ([#326](https://github.com/Open-Blue/zig-runner/pull/326))

### Security

* The images JavaScript actions run in are pinned by digest. ([#316](https://github.com/Open-Blue/zig-runner/pull/316))

Also changes to tests, CI, docs and code layout ([#308](https://github.com/Open-Blue/zig-runner/pull/308), [#311](https://github.com/Open-Blue/zig-runner/pull/311), [#313](https://github.com/Open-Blue/zig-runner/pull/313), [#320](https://github.com/Open-Blue/zig-runner/pull/320), [#321](https://github.com/Open-Blue/zig-runner/pull/321)).

[Every commit since v0.24.4](https://github.com/Open-Blue/zig-runner/compare/v0.24.4...v0.25.0)

## v0.24.4 - 2026-11-04

### Fixed

* Runners sharing one native store no longer remove each other's job directories or miscount its size. ([#295](https://github.com/Open-Blue/zig-runner/pull/295))
* A native job can be cancelled while it waits for another job's step or for a service. ([#294](https://github.com/Open-Blue/zig-runner/pull/294))
* Native steps no longer wait for everything else being written to the disk, which cost seconds on slow disks.
* An image pull no longer fails when a kept connection was reset. ([#304](https://github.com/Open-Blue/zig-runner/pull/304))
* A power cut can no longer leave a damaged image or layer in use: stored layers are checked at the first job after a boot. ([#298](https://github.com/Open-Blue/zig-runner/pull/298))

Also changes to tests, CI, docs and code layout ([#296](https://github.com/Open-Blue/zig-runner/pull/296), [#297](https://github.com/Open-Blue/zig-runner/pull/297), [#305](https://github.com/Open-Blue/zig-runner/pull/305)).

[Every commit since v0.24.3](https://github.com/Open-Blue/zig-runner/compare/v0.24.3...v0.24.4)

## v0.24.3 - 2026-11-02

### Fixed

* Two races between runners sharing one native store are fixed. Either could leave a stored layer damaged. ([#299](https://github.com/Open-Blue/zig-runner/pull/299))
* A native runner keeps running jobs after a deployment replaces its binary. ([#290](https://github.com/Open-Blue/zig-runner/pull/290))
* A problem matcher no longer crashes the runner on a log line that is not valid UTF-8. ([#301](https://github.com/Open-Blue/zig-runner/pull/301))

### Security

* A step's output can no longer set variables for later steps, and secrets are masked in more forms: overlapping ones, base64 inside a longer value, and very long lines. ([#300](https://github.com/Open-Blue/zig-runner/pull/300))

Also changes to tests, CI, docs and code layout ([#291](https://github.com/Open-Blue/zig-runner/pull/291), [#292](https://github.com/Open-Blue/zig-runner/pull/292), [#293](https://github.com/Open-Blue/zig-runner/pull/293)).

[Every commit since v0.24.2](https://github.com/Open-Blue/zig-runner/compare/v0.24.2...v0.24.3)

## v0.24.2 - 2026-11-02

### Fixed

* Native jobs have DNS in images with no `/etc/resolv.conf`, such as Alpine's. ([#287](https://github.com/Open-Blue/zig-runner/pull/287))
* The memory gate no longer holds native jobs back for memory they never use: it learns each from its own use. ([#289](https://github.com/Open-Blue/zig-runner/pull/289))

[Every commit since v0.24.1](https://github.com/Open-Blue/zig-runner/compare/v0.24.1...v0.24.2)

## v0.24.1 - 2026-11-02

### Fixed

* A slow database no longer delays the runner's exit, and a runner waiting for memory stops when it is told to.
* Native jobs have DNS on machines whose resolver is not on the default route, such as with Tailscale. ([#285](https://github.com/Open-Blue/zig-runner/pull/285))

### Security

* The release's binaries load at a random address, with full RELRO. ([#283](https://github.com/Open-Blue/zig-runner/pull/283))

Also changes to tests, CI, docs and code layout ([#284](https://github.com/Open-Blue/zig-runner/pull/284), [#286](https://github.com/Open-Blue/zig-runner/pull/286)).

[Every commit since v0.24.0](https://github.com/Open-Blue/zig-runner/compare/v0.24.0...v0.24.1)

## v0.24.0 - 2026-11-02

The first native backend: `RUNNER_BACKEND=native` runs a job's steps in the runner itself, with no Dagger engine. It is off by default.

### Added

* `RUNNER_BACKEND=native` runs `run:` steps and the checkout in sandboxes of the runner's own. ([#251](https://github.com/Open-Blue/zig-runner/pull/251))
* Native steps have the step cache: unchanged steps are replayed, on whichever runner of the machine the job lands. ([#268](https://github.com/Open-Blue/zig-runner/pull/268), [#276](https://github.com/Open-Blue/zig-runner/pull/276))
* The runner pulls job images itself, including private ones. ([#264](https://github.com/Open-Blue/zig-runner/pull/264))
* Native jobs have package caches, the tool cache, and memory limits of their own. ([#265](https://github.com/Open-Blue/zig-runner/pull/265))
* Native `services:` on a root runner, reached by name and on `localhost`. ([#267](https://github.com/Open-Blue/zig-runner/pull/267))
* Native jobs run JavaScript, composite, local and Docker actions. ([#266](https://github.com/Open-Blue/zig-runner/pull/266), [#270](https://github.com/Open-Blue/zig-runner/pull/270), [#271](https://github.com/Open-Blue/zig-runner/pull/271))
* A builder for Docker actions' Dockerfiles, used by native jobs. ([#269](https://github.com/Open-Blue/zig-runner/pull/269))

### Fixed

* Stored native layers are checked on every use, and are not reused when the image or the format has changed. ([#272](https://github.com/Open-Blue/zig-runner/pull/272))
* Native steps can install into the tool cache. ([#274](https://github.com/Open-Blue/zig-runner/pull/274))
* Running out of memory is reported as that, not mistaken for an answer such as "invalid JSON". ([#281](https://github.com/Open-Blue/zig-runner/pull/281))

### Security

* Native steps run under Docker's default system-call filter, and the firewall rules are made without `iptables`. ([#262](https://github.com/Open-Blue/zig-runner/pull/262))

Also changes to tests, CI, docs and code layout ([#250](https://github.com/Open-Blue/zig-runner/pull/250), [#263](https://github.com/Open-Blue/zig-runner/pull/263), [#273](https://github.com/Open-Blue/zig-runner/pull/273), [#277](https://github.com/Open-Blue/zig-runner/pull/277), [#278](https://github.com/Open-Blue/zig-runner/pull/278), [#279](https://github.com/Open-Blue/zig-runner/pull/279), [#280](https://github.com/Open-Blue/zig-runner/pull/280), [#282](https://github.com/Open-Blue/zig-runner/pull/282)).

[Every commit since v0.23.0](https://github.com/Open-Blue/zig-runner/compare/v0.23.0...v0.24.0)

## v0.23.0 - 2026-11-01

### Fixed

* Runners sharing one engine prepare it one at a time instead of doing the same work twice. ([#260](https://github.com/Open-Blue/zig-runner/pull/260))
* Every job gets the tool cache again. v0.22.0 left it out of jobs that installed tools from a script. ([#261](https://github.com/Open-Blue/zig-runner/pull/261))
* A step's `env:` no longer changes the variables GitHub sets, and failures from commands are reported as on GitHub. ([#257](https://github.com/Open-Blue/zig-runner/pull/257))
* A replayed step runs again when a tool it put on the `PATH` is gone. ([#256](https://github.com/Open-Blue/zig-runner/pull/256))
* A step's script file is named as GitHub names it, such as `.py` for `python`. ([#258](https://github.com/Open-Blue/zig-runner/pull/258))

Also changes to tests, CI, docs and code layout ([#259](https://github.com/Open-Blue/zig-runner/pull/259)).

[Every commit since v0.22.0](https://github.com/Open-Blue/zig-runner/compare/v0.22.0...v0.23.0)

## v0.22.0 - 2026-11-01

The runner can register as a GitHub App, and caches are safer to share between jobs.

**Before you upgrade**

* Steps no longer get the Dagger engine by default. A trusted pool that runs `dagger call` in a step needs `RUNNER_DAGGER_NESTING=true`.
* Every step runs once more after the update, because the default image is now pinned.

### Added

* Zig's local cache stays under `RUNNER_ZIG_LOCAL_CACHE_MAX_MB` (4096). ([#244](https://github.com/Open-Blue/zig-runner/pull/244))
* The runner can register as a GitHub App instead of with `GH_TOKEN`: `GH_APP_ID` and `GH_APP_PRIVATE_KEY_FILE`. ([#254](https://github.com/Open-Blue/zig-runner/pull/254))

### Changed

* Steps no longer get the job's Dagger engine by default (`RUNNER_DAGGER_NESTING`). ([#248](https://github.com/Open-Blue/zig-runner/pull/248))

### Fixed

* Steps end sooner, and a replayed step takes one query instead of two. ([#240](https://github.com/Open-Blue/zig-runner/pull/240), [#245](https://github.com/Open-Blue/zig-runner/pull/245), [#246](https://github.com/Open-Blue/zig-runner/pull/246))
* The memory gate no longer learns too small a size from a start that found everything cached. ([#239](https://github.com/Open-Blue/zig-runner/pull/239))
* A job mounts only the package caches of the tools it names. ([#243](https://github.com/Open-Blue/zig-runner/pull/243))
* Installing Zig no longer reads the whole cached copy again when the runner has already checked it.

### Security

* The default job image is pinned by digest. ([#253](https://github.com/Open-Blue/zig-runner/pull/253))
* Zig's global cache is no longer shared between jobs, so one job cannot plant files another runs. Each job starts from a verified copy.

Also changes to tests, CI, docs and code layout ([#241](https://github.com/Open-Blue/zig-runner/pull/241), [#247](https://github.com/Open-Blue/zig-runner/pull/247), [#249](https://github.com/Open-Blue/zig-runner/pull/249)).

[Every commit since v0.21.0](https://github.com/Open-Blue/zig-runner/compare/v0.21.0...v0.22.0)

## v0.21.0 - 2026-10-31

The first job on a machine starts much sooner, and untrusted jobs are kept further apart from trusted ones.

### Added

* `RUNNER_ZIG_SEED` gives Zig jobs a ready-built cache: a cold `zig build test` took 49 s instead of 146 s. ([#237](https://github.com/Open-Blue/zig-runner/pull/237))
* The runner prepares the engine in the background when it starts, so the first job does not wait (`RUNNER_PREWARM`). ([#238](https://github.com/Open-Blue/zig-runner/pull/238))

### Fixed

* The last lines of a step that prints a lot are logged under that step, and its masks and matchers apply to later steps. ([#221](https://github.com/Open-Blue/zig-runner/pull/221))
* With step caching, failed steps and steps inside composite actions are no longer replayed wrongly. ([#224](https://github.com/Open-Blue/zig-runner/pull/224), [#225](https://github.com/Open-Blue/zig-runner/pull/225))
* A step can no longer start from a stored output that is being deleted. ([#227](https://github.com/Open-Blue/zig-runner/pull/227))
* The memory gate no longer counts memory the engine would give back at once. ([#234](https://github.com/Open-Blue/zig-runner/pull/234))

### Security

* A `working-directory:` holding a secret is kept out of the engine's cache metadata. ([#222](https://github.com/Open-Blue/zig-runner/pull/222))
* A job's log on disk is kept in a directory only the runner's user can open. ([#223](https://github.com/Open-Blue/zig-runner/pull/223))
* Only jobs the runner vouches for can use the Dagger engine inside a step. ([#230](https://github.com/Open-Blue/zig-runner/pull/230))
* The busybox image the runner uses is pinned by digest. ([#235](https://github.com/Open-Blue/zig-runner/pull/235))

Also changes to tests, CI, docs and code layout ([#226](https://github.com/Open-Blue/zig-runner/pull/226), [#233](https://github.com/Open-Blue/zig-runner/pull/233), [#236](https://github.com/Open-Blue/zig-runner/pull/236)).

[Every commit since v0.20.0](https://github.com/Open-Blue/zig-runner/compare/v0.20.0...v0.21.0)

## v0.20.0 - 2026-10-31

Many small differences from GitHub's runner are gone, and trust settings that are missing now refuse jobs instead of allowing them.

**Before you upgrade**

* `RUNNER_TRUSTED_REFS` must be set: when it is missing or empty, every job is refused. `*` trusts every ref.

### Fixed

* Step outputs, `$GITHUB_OUTPUT` and other file commands handle repeated names, letter case and malformed lines as on GitHub. ([#185](https://github.com/Open-Blue/zig-runner/pull/185), [#211](https://github.com/Open-Blue/zig-runner/pull/211))
* A step can set any variable but `NODE_OPTIONS` through `$GITHUB_ENV`, as on GitHub. ([#188](https://github.com/Open-Blue/zig-runner/pull/188))
* A step's `if:` and `name:` can read its own `env:`, and an `env:` that cannot be evaluated fails the step and the job. ([#187](https://github.com/Open-Blue/zig-runner/pull/187), [#200](https://github.com/Open-Blue/zig-runner/pull/200))
* The deprecated `::set-env` and `::add-path` commands fail the step, unless `ACTIONS_ALLOW_UNSECURE_COMMANDS` is set. ([#192](https://github.com/Open-Blue/zig-runner/pull/192))
* A job's `environment.url` is evaluated after its steps and shown on GitHub. ([#195](https://github.com/Open-Blue/zig-runner/pull/195))
* `$GITHUB_PATH` entries come first in `PATH`, the newest first, in `container:` jobs too. ([#191](https://github.com/Open-Blue/zig-runner/pull/191), [#212](https://github.com/Open-Blue/zig-runner/pull/212))
* `::stop-commands::` behaves as on GitHub. ([#197](https://github.com/Open-Blue/zig-runner/pull/197))
* Problem matchers log and annotate matched lines as on GitHub. ([#199](https://github.com/Open-Blue/zig-runner/pull/199))
* File commands before a malformed line still apply, and `timeout-minutes` counts whole minutes, as on GitHub. ([#205](https://github.com/Open-Blue/zig-runner/pull/205))
* A Docker action's `runs.env` no longer overrides variables that are already set. ([#194](https://github.com/Open-Blue/zig-runner/pull/194))
* A cancel no longer stops a running `if: always()` or `if: cancelled()` step. ([#204](https://github.com/Open-Blue/zig-runner/pull/204))
* The `pre` scripts of actions inside a composite action run, and a `pre-if` that cannot be evaluated fails the job. ([#208](https://github.com/Open-Blue/zig-runner/pull/208), [#216](https://github.com/Open-Blue/zig-runner/pull/216))
* `defaults.run` applies its `shell` and `working-directory`. ([#186](https://github.com/Open-Blue/zig-runner/pull/186))
* The `steps` context holds only steps with an `id:`. ([#190](https://github.com/Open-Blue/zig-runner/pull/190))
* The `job` and `runner` contexts have everything GitHub's do. ([#193](https://github.com/Open-Blue/zig-runner/pull/193))
* `shell:` accepts any program given `{0}`, such as `node {0}`. PowerShell and cmd are still refused. ([#196](https://github.com/Open-Blue/zig-runner/pull/196))
* A database, live log or Dagger engine that stops answering no longer holds up a job. ([#202](https://github.com/Open-Blue/zig-runner/pull/202), [#203](https://github.com/Open-Blue/zig-runner/pull/203), [#207](https://github.com/Open-Blue/zig-runner/pull/207))
* A step whose engine has been silent for `RUNNER_ENGINE_SILENCE_TIMEOUT` seconds (600) fails, saying why. ([#215](https://github.com/Open-Blue/zig-runner/pull/215))

### Security

* A runner with no trusted refs refuses every job, instead of trusting every job. ([#183](https://github.com/Open-Blue/zig-runner/pull/183))
* Jobs the runner does not vouch for get package caches of their own. ([#184](https://github.com/Open-Blue/zig-runner/pull/184))
* The deploy agent refuses to install an older version unless told to, and retries network failures. ([#213](https://github.com/Open-Blue/zig-runner/pull/213))

Also changes to tests, CI, docs and code layout ([#189](https://github.com/Open-Blue/zig-runner/pull/189), [#198](https://github.com/Open-Blue/zig-runner/pull/198), [#201](https://github.com/Open-Blue/zig-runner/pull/201), [#206](https://github.com/Open-Blue/zig-runner/pull/206), [#210](https://github.com/Open-Blue/zig-runner/pull/210), [#217](https://github.com/Open-Blue/zig-runner/pull/217), [#218](https://github.com/Open-Blue/zig-runner/pull/218), [#219](https://github.com/Open-Blue/zig-runner/pull/219), [#220](https://github.com/Open-Blue/zig-runner/pull/220)).

[Every commit since v0.19.0](https://github.com/Open-Blue/zig-runner/compare/v0.19.0...v0.20.0)

## v0.19.0 - 2026-10-30

Secrets no longer reach the Dagger engine's cache metadata in plain text. Most other changes split large source files into smaller ones.

### Fixed

* A step's log on GitHub no longer risks missing its last lines. ([#175](https://github.com/Open-Blue/zig-runner/pull/175))

### Security

* Secrets in a container's or service's `env:`, a `run:` script, `$GITHUB_ENV` or a Docker action's `args:` are kept out of the engine's cache metadata. ([#177](https://github.com/Open-Blue/zig-runner/pull/177), [#178](https://github.com/Open-Blue/zig-runner/pull/178), [#179](https://github.com/Open-Blue/zig-runner/pull/179), [#181](https://github.com/Open-Blue/zig-runner/pull/181), [#182](https://github.com/Open-Blue/zig-runner/pull/182))

Also changes to tests, CI, docs and code layout ([#147](https://github.com/Open-Blue/zig-runner/pull/147), [#149](https://github.com/Open-Blue/zig-runner/pull/149), [#150](https://github.com/Open-Blue/zig-runner/pull/150), [#151](https://github.com/Open-Blue/zig-runner/pull/151), [#152](https://github.com/Open-Blue/zig-runner/pull/152), [#153](https://github.com/Open-Blue/zig-runner/pull/153), [#154](https://github.com/Open-Blue/zig-runner/pull/154), [#155](https://github.com/Open-Blue/zig-runner/pull/155), [#156](https://github.com/Open-Blue/zig-runner/pull/156), [#157](https://github.com/Open-Blue/zig-runner/pull/157), [#158](https://github.com/Open-Blue/zig-runner/pull/158), [#159](https://github.com/Open-Blue/zig-runner/pull/159), [#160](https://github.com/Open-Blue/zig-runner/pull/160), [#161](https://github.com/Open-Blue/zig-runner/pull/161), [#162](https://github.com/Open-Blue/zig-runner/pull/162), [#163](https://github.com/Open-Blue/zig-runner/pull/163), [#164](https://github.com/Open-Blue/zig-runner/pull/164), [#165](https://github.com/Open-Blue/zig-runner/pull/165), [#168](https://github.com/Open-Blue/zig-runner/pull/168), [#169](https://github.com/Open-Blue/zig-runner/pull/169), [#170](https://github.com/Open-Blue/zig-runner/pull/170), [#171](https://github.com/Open-Blue/zig-runner/pull/171), [#172](https://github.com/Open-Blue/zig-runner/pull/172), [#173](https://github.com/Open-Blue/zig-runner/pull/173), [#174](https://github.com/Open-Blue/zig-runner/pull/174), [#176](https://github.com/Open-Blue/zig-runner/pull/176)).

[Every commit since v0.18.0](https://github.com/Open-Blue/zig-runner/compare/v0.18.0...v0.19.0)

## v0.18.0 - 2026-10-30

### Fixed

* The memory gate no longer overestimates a job from runs that shared the engine with another job. ([#146](https://github.com/Open-Blue/zig-runner/pull/146))

[Every commit since v0.17.0](https://github.com/Open-Blue/zig-runner/compare/v0.17.0...v0.18.0)

## v0.17.0 - 2026-10-29

### Added

* The memory gate learns what each job takes from its last 5 runs, so light jobs no longer hold back the next runner. ([#145](https://github.com/Open-Blue/zig-runner/pull/145))

[Every commit since v0.16.0](https://github.com/Open-Blue/zig-runner/compare/v0.16.0...v0.17.0)

## v0.16.0 - 2026-10-28

### Added

* The memory gate also watches the Dagger engine's own memory limit and swap (`RUNNER_MIN_ENGINE_HEADROOM_MB`, `RUNNER_ENGINE_CGROUP`). ([#143](https://github.com/Open-Blue/zig-runner/pull/143))

[Every commit since v0.15.3](https://github.com/Open-Blue/zig-runner/compare/v0.15.3...v0.16.0)

## v0.15.3 - 2026-10-28

### Fixed

* The memory gate no longer holds back bursts of short jobs. ([#141](https://github.com/Open-Blue/zig-runner/pull/141))

[Every commit since v0.15.2](https://github.com/Open-Blue/zig-runner/compare/v0.15.2...v0.15.3)

## v0.15.2 - 2026-10-28

### Fixed

* A job that logs a lot no longer grows the runner by hundreds of megabytes: its log is kept on disk. ([#138](https://github.com/Open-Blue/zig-runner/pull/138))

[Every commit since v0.15.1](https://github.com/Open-Blue/zig-runner/compare/v0.15.1...v0.15.2)

## v0.15.1 - 2026-10-28

### Fixed

* A runner the memory gate holds back logs its own name, the one it then registers under, instead of the name every runner of the pool shared. ([#136](https://github.com/Open-Blue/zig-runner/pull/136))
* A dead connection to GitHub no longer holds up a job's end: every request has a time limit and is tried once more. ([#137](https://github.com/Open-Blue/zig-runner/pull/137))

[Every commit since v0.15.0](https://github.com/Open-Blue/zig-runner/compare/v0.15.0...v0.15.1)

## v0.15.0 - 2026-10-28

### Added

* A memory gate: a runner asks for a job only while the machine has the memory for it. On by default; `RUNNER_ADMISSION` turns it off. ([#132](https://github.com/Open-Blue/zig-runner/pull/132))

### Fixed

* A stop waits at most `RUNNER_STOP_GRACE_SECS` (10 minutes) for running jobs, then cancels them as GitHub does. ([#133](https://github.com/Open-Blue/zig-runner/pull/133))
* The runner's own messages (starting, registering, listening for jobs) are logged bare instead of as `[job 0 step 0 stderr]`, which passed them off as step output. ([#131](https://github.com/Open-Blue/zig-runner/pull/131))

Also changes to tests, CI, docs and code layout ([#130](https://github.com/Open-Blue/zig-runner/pull/130)).

[Every commit since v0.14.1](https://github.com/Open-Blue/zig-runner/compare/v0.14.1...v0.15.0)

## v0.14.1 - 2026-10-28

Only changes to tests, CI, docs and code layout ([#123](https://github.com/Open-Blue/zig-runner/pull/123), [#124](https://github.com/Open-Blue/zig-runner/pull/124), [#125](https://github.com/Open-Blue/zig-runner/pull/125), [#129](https://github.com/Open-Blue/zig-runner/pull/129)).

[Every commit since v0.14.0](https://github.com/Open-Blue/zig-runner/compare/v0.14.0...v0.14.1)

## v0.14.0 - 2026-10-28

Faster turnaround between jobs, bounded memory use, and secrets masked in every form.

### Changed

* A runner listens for its next job sooner: 0.23 s after a job ends instead of 0.92 s. ([#90](https://github.com/Open-Blue/zig-runner/pull/90), [#116](https://github.com/Open-Blue/zig-runner/pull/116))
* Fewer round trips to the Dagger engine for each job. ([#120](https://github.com/Open-Blue/zig-runner/pull/120))

### Fixed

* Problem matchers, long logs, large expressions and `hashFiles()` patterns no longer take gigabytes of memory or minutes of time. ([#111](https://github.com/Open-Blue/zig-runner/pull/111), [#112](https://github.com/Open-Blue/zig-runner/pull/112), [#113](https://github.com/Open-Blue/zig-runner/pull/113), [#114](https://github.com/Open-Blue/zig-runner/pull/114))
* A step run again after a cached failure keeps what earlier steps wrote to `GITHUB_ENV` and `GITHUB_PATH`. ([#95](https://github.com/Open-Blue/zig-runner/pull/95))
* A session the Dagger engine refuses no longer takes down every job on the runner. ([#109](https://github.com/Open-Blue/zig-runner/pull/109))
* Very deeply nested input no longer crashes the runner. ([#110](https://github.com/Open-Blue/zig-runner/pull/110))

### Security

* Secrets are masked in every form they take: each line of a multi-line one, and JSON, base64 and URL-encoded. Annotations and step names are masked too. ([#108](https://github.com/Open-Blue/zig-runner/pull/108))

Also changes to tests, CI, docs and code layout ([#117](https://github.com/Open-Blue/zig-runner/pull/117), [#121](https://github.com/Open-Blue/zig-runner/pull/121), [#122](https://github.com/Open-Blue/zig-runner/pull/122)).

[Every commit since v0.13.2](https://github.com/Open-Blue/zig-runner/compare/v0.13.2...v0.14.0)

## v0.13.2 - 2026-10-27

Only changes to CI, docs and dependencies.

[Every commit since v0.13.1](https://github.com/Open-Blue/zig-runner/compare/v0.13.1...v0.13.2)

## v0.13.1 - 2026-10-27

### Fixed

* A replayed step logs its output exactly as the live run did, so masks, outputs and problem matchers apply. One step can no longer pass its lines off as another's. ([#85](https://github.com/Open-Blue/zig-runner/pull/85))

[Every commit since v0.13.0](https://github.com/Open-Blue/zig-runner/compare/v0.13.0...v0.13.1)

## v0.13.0 - 2026-10-27

### Added

* An `action.yml` may have strings, lists and maps over several lines. YAML that was misread before is now an error. ([#84](https://github.com/Open-Blue/zig-runner/pull/84))

### Fixed

* With step caching, a re-run of an older commit no longer gets the Python dependencies of a newer one from `uv`. ([#82](https://github.com/Open-Blue/zig-runner/pull/82))

[Every commit since v0.12.2](https://github.com/Open-Blue/zig-runner/compare/v0.12.2...v0.13.0)

## v0.12.2 - 2026-10-27

### Fixed

* A replayed step can no longer show an earlier run's event payload. A step that reads the payload must name `GITHUB_EVENT_PATH` or its file. ([#78](https://github.com/Open-Blue/zig-runner/pull/78))
* `case()`, `format()` and indexing evaluate only the values they need, as on GitHub. ([#79](https://github.com/Open-Blue/zig-runner/pull/79))
* A failed step is run again on a re-run instead of being replayed as failed. ([#80](https://github.com/Open-Blue/zig-runner/pull/80))

[Every commit since v0.12.1](https://github.com/Open-Blue/zig-runner/compare/v0.12.1...v0.12.2)

## v0.12.1 - 2026-10-27

Only changes to CI, docs and dependencies.

[Every commit since v0.12.0](https://github.com/Open-Blue/zig-runner/compare/v0.12.0...v0.12.1)

## v0.12.0 - 2026-10-27

### Added

* Problem matchers read Unicode categories and blocks, such as `\p{L}`, as GitHub's runner does. ([#67](https://github.com/Open-Blue/zig-runner/pull/67))

### Fixed

* The runner no longer reads freed memory when it decodes some of the Dagger engine's headers. ([#66](https://github.com/Open-Blue/zig-runner/pull/66))
* Invalid YAML such as `[1, , 2]` is refused instead of using up the runner's memory. ([#63](https://github.com/Open-Blue/zig-runner/pull/63))

[Every commit since v0.11.4](https://github.com/Open-Blue/zig-runner/compare/v0.11.4...v0.12.0)

## v0.11.4 - 2026-10-27

### Fixed

* Expressions have GitHub's own memory limit. All 1020 of GitHub's expression test cases now pass. ([#62](https://github.com/Open-Blue/zig-runner/pull/62))

[Every commit since v0.11.3](https://github.com/Open-Blue/zig-runner/compare/v0.11.3...v0.11.4)

## v0.11.3 - 2026-10-27

### Fixed

* The end of a job no longer risks reading another file in place of the engine's log. ([#61](https://github.com/Open-Blue/zig-runner/pull/61))

[Every commit since v0.11.2](https://github.com/Open-Blue/zig-runner/compare/v0.11.2...v0.11.3)

## v0.11.2 - 2026-10-27

### Security

* A step can no longer crash the runner, or make it use gigabytes of memory, by printing one of the runner's own markers. ([#59](https://github.com/Open-Blue/zig-runner/pull/59))

[Every commit since v0.11.1](https://github.com/Open-Blue/zig-runner/compare/v0.11.1...v0.11.2)

## v0.11.1 - 2026-10-27

### Fixed

* `hashFiles('--follow-symbolic-links', …)` works, as on GitHub. ([#57](https://github.com/Open-Blue/zig-runner/pull/57))

[Every commit since v0.11.0](https://github.com/Open-Blue/zig-runner/compare/v0.11.0...v0.11.1)

## v0.11.0 - 2026-10-27

Only changes to CI, docs and dependencies.

[Every commit since v0.10.0](https://github.com/Open-Blue/zig-runner/compare/v0.10.0...v0.11.0)

## v0.10.0 - 2026-10-27

### Added

* Problem matchers read their regular expressions as GitHub's runner does, including lookahead, backreferences and named groups. ([#53](https://github.com/Open-Blue/zig-runner/pull/53))

[Every commit since v0.9.3](https://github.com/Open-Blue/zig-runner/compare/v0.9.3...v0.10.0)

## v0.9.3 - 2026-10-27

### Fixed

* `hashFiles()` gives the same hash as GitHub's, and supports every pattern GitHub's does.

[Every commit since v0.9.2](https://github.com/Open-Blue/zig-runner/compare/v0.9.2...v0.9.3)

## v0.9.2 - 2026-10-27

### Fixed

* `hashFiles()` selects the files GitHub's does, including those in subdirectories of a matched directory. ([#41](https://github.com/Open-Blue/zig-runner/pull/41))

[Every commit since v0.9.1](https://github.com/Open-Blue/zig-runner/compare/v0.9.1...v0.9.2)

## v0.9.1 - 2026-10-27

### Fixed

* An `action.yml` with extremely deep nesting is refused instead of crashing the runner, and `Null` and `NULL` read as null.

[Every commit since v0.9.0](https://github.com/Open-Blue/zig-runner/compare/v0.9.0...v0.9.1)

## v0.9.0 - 2026-10-26

### Changed

* TLS to the database uses the tls.zig package, which works with servers that ask for a client certificate. ([#36](https://github.com/Open-Blue/zig-runner/pull/36))

### Fixed

* Extreme values and very deep nesting in a workflow or action file no longer crash the runner. ([#35](https://github.com/Open-Blue/zig-runner/pull/35))
* Expressions evaluate as on GitHub in many more cases: number formats, comparisons, indexing, `case()` and `join()`. ([#37](https://github.com/Open-Blue/zig-runner/pull/37), [#38](https://github.com/Open-Blue/zig-runner/pull/38))

Also changes to tests, CI, docs and code layout ([#33](https://github.com/Open-Blue/zig-runner/pull/33), [#35](https://github.com/Open-Blue/zig-runner/pull/35)).

[Every commit since v0.8.0](https://github.com/Open-Blue/zig-runner/compare/v0.8.0...v0.9.0)

## v0.8.0 - 2026-10-26

### Changed

* Runners start at once after a restart. Stale registrations are removed in the background: the first runner listens after 3 s instead of 81 s. ([#32](https://github.com/Open-Blue/zig-runner/pull/32))

### Fixed

* A request no longer fails after meeting several connections the server had already closed. ([#32](https://github.com/Open-Blue/zig-runner/pull/32))

[Every commit since v0.7.0](https://github.com/Open-Blue/zig-runner/compare/v0.7.0...v0.8.0)

## v0.7.0 - 2026-10-26

### Added

* `RUNNER_ZIG_LOCAL_CACHE=true` keeps Zig's local cache between jobs. Off by default, because the cache only grows. ([#31](https://github.com/Open-Blue/zig-runner/pull/31))

### Fixed

* `RUNNER_UV_ENV_IN_CACHE` (and `--uv-env-in-cache`) takes effect: it was read but never passed on, so uv's environment always went in its cache volume. ([#31](https://github.com/Open-Blue/zig-runner/pull/31))

Also changes to tests, CI, docs and code layout ([#29](https://github.com/Open-Blue/zig-runner/pull/29)).

[Every commit since v0.6.2](https://github.com/Open-Blue/zig-runner/compare/v0.6.2...v0.7.0)

## v0.6.2 - 2026-10-26

### Fixed

* A slow or stopped database no longer holds up jobs: logs and run state are written in the background. ([#30](https://github.com/Open-Blue/zig-runner/pull/30))

[Every commit since v0.6.1](https://github.com/Open-Blue/zig-runner/compare/v0.6.1...v0.6.2)

## v0.6.1 - 2026-10-26

### Fixed

* Long-running runners no longer hang on dead connections or fail on renewed certificates, and logs near 64 MiB upload whole. ([#28](https://github.com/Open-Blue/zig-runner/pull/28))

[Every commit since v0.6.0](https://github.com/Open-Blue/zig-runner/compare/v0.6.0...v0.6.1)

## v0.6.0 - 2026-10-26

### Changed

* A runner starts its next job about 6 s sooner: 3-4 s between jobs instead of 9 s.

### Fixed

* Runners recover from a dropped network or a laptop's sleep instead of staying offline until restarted.

Also changes to tests, CI, docs and code layout.

[Every commit since v0.5.0](https://github.com/Open-Blue/zig-runner/compare/v0.5.0...v0.6.0)

## v0.5.0 - 2026-10-25

### Fixed

* The Dagger engine gets 80 s to stop, so a restart no longer wipes its cache. ([#23](https://github.com/Open-Blue/zig-runner/pull/23))

Also changes to tests, CI, docs and code layout ([#24](https://github.com/Open-Blue/zig-runner/pull/24)).

[Every commit since v0.4.1](https://github.com/Open-Blue/zig-runner/compare/v0.4.1...v0.5.0)

## v0.4.1 - 2026-10-20

### Fixed

* `zig-runner-deploy` finds the plain `zig-runner.service`, and refuses a mistyped unit before it installs anything. ([#22](https://github.com/Open-Blue/zig-runner/pull/22))

[Every commit since v0.4.0](https://github.com/Open-Blue/zig-runner/compare/v0.4.0...v0.4.1)

## v0.4.0 - 2026-10-20

### Added

* Releases can deploy themselves: `zig-runner-deploy` installs a release once its checksum and provenance check out, and puts the old one back if it fails. ([#21](https://github.com/Open-Blue/zig-runner/pull/21))

### Fixed

* A runner follows a renamed or transferred repository, and removes registrations left by a stopped runner of its own. ([#17](https://github.com/Open-Blue/zig-runner/pull/17))

Also changes to tests, CI, docs and code layout ([#19](https://github.com/Open-Blue/zig-runner/pull/19)).

[Every commit since v0.3.1](https://github.com/Open-Blue/zig-runner/compare/v0.3.1...v0.4.0)

## v0.3.1 - 2026-10-20

Only changes to tests, CI, docs and code layout ([#9](https://github.com/Open-Blue/zig-runner/pull/9)).

[Every commit since v0.3.0](https://github.com/Open-Blue/zig-runner/compare/v0.3.0...v0.3.1)

## v0.3.0 - 2026-10-20

### Added

* `RUNNER_TRUSTED_REFS` and `RUNNER_TRUSTED_EVENTS` make a production runner refuse every job from another ref or event before any step runs. ([#6](https://github.com/Open-Blue/zig-runner/pull/6))

[Every commit since v0.2.3](https://github.com/Open-Blue/zig-runner/compare/v0.2.3...v0.3.0)

## v0.2.3 - 2026-10-20

### Added

* Release binaries and the image carry signed build provenance, which `gh attestation verify` checks. The image also has an SBOM and is scanned before it is published. ([#6](https://github.com/Open-Blue/zig-runner/pull/6))

[Every commit since v0.2.2](https://github.com/Open-Blue/zig-runner/compare/v0.2.2...v0.2.3)

## v0.2.2 - 2026-10-20

### Security

* The project's workflows grant no permissions by default, keep no credentials, and pin their actions and tools. ([#7](https://github.com/Open-Blue/zig-runner/pull/7))

[Every commit since v0.2.1](https://github.com/Open-Blue/zig-runner/compare/v0.2.1...v0.2.2)

## v0.2.1 - 2026-10-20

### Removed

* The repository holds only what the runner needs to build, run and deploy. The design documents stay in Lementknight/zig-actions-runner. ([#5](https://github.com/Open-Blue/zig-runner/pull/5))

Also changes to tests, CI, docs and code layout ([#5](https://github.com/Open-Blue/zig-runner/pull/5)).

[Every commit since v0.2.0](https://github.com/Open-Blue/zig-runner/compare/v0.2.0...v0.2.1)

## v0.2.0 - 2026-10-13

### Added

* The tool cache is kept between jobs, so setup-node and friends download once
* A fuller default image: sudo, compilers, Python, psql and common tools

### Changed

* Steps are numbered as GitHub numbers them, and the checkout has its post step
* Jobs that end together are finished together, and the live feed stays open through silent steps
* A step's file commands are read with one query instead of five

### Fixed

* The release workflow lowercases the image name and can rebuild a tag's image

[Every commit since v0.1.0](https://github.com/Open-Blue/zig-runner/compare/v0.1.0...v0.2.0)

## v0.1.0 - 2026-10-13

The first version: a GitHub Actions runner that runs each job's steps in a Dagger engine.

### Added

* The runner registers itself with GitHub, takes jobs, runs their steps in a Dagger engine and reports the logs.
* `run:` steps in bash, sh and python; `uses:` steps for composite, JavaScript (on Bun, with Node as the fallback) and Docker actions, local actions, and their pre and post scripts
* A built-in checkout in place of actions/checkout: submodules, tags, full history, and the refs actions/checkout leaves
* Workflow commands (`::add-mask::`, `::group::` and others), file commands such as `GITHUB_ENV` and `GITHUB_OUTPUT`, `hashFiles()`, and OIDC tokens.
* Step caching: unchanged steps are reused across runs through Dagger's cache; steps that use secrets always run
* Package managers' caches kept across jobs in Dagger cache volumes
* Steps may use the job's Dagger engine themselves
* Optional Postgres/TimescaleDB mode: run state and logs written through a pure-Zig PostgreSQL client with TLS; `runner --db-check`
* `runner --inspect` for looking at the broker protocol
* Static binaries for x86_64 and aarch64 Linux and a 2 MB container image, built by the release workflow
