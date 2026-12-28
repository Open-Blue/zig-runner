# Operations

Running zig-runner: how it splits jobs by trust, what it caches, how releases reach a machine, and
how it keeps a machine from running out of memory. Every setting named here is described in
[deploy/runner.env.example](../deploy/runner.env.example).

## Environments

A pull request can change any workflow and name any runner in `runs-on`, so jobs are split by
trust, and the runner itself enforces the split.

- **prod**, the runner on the maintainer's machine (`runs-on: [self-hosted, prod]`), runs only jobs
  from pushes to `main`, version tags and `workflow_dispatch` there, whose workflow file comes from
  one of those refs too (`RUNNER_TRUSTED_REFS`, `RUNNER_TRUSTED_EVENTS`; `src/trust.zig`). Any other
  job fails before a step runs, with the reason in its log. The protection fails closed: an unset or
  empty `RUNNER_TRUSTED_REFS` trusts no ref, so every job fails, and a runner whose `RUNNER_LABELS`
  include `prod` refuses to start without it. `RUNNER_TRUSTED_REFS=*` trusts every ref (prod starts
  with it, but logs a warning). `RUNNER_TRUSTED_EVENTS` defaults to `push,workflow_dispatch`, and
  `*` trusts every event. The runner logs what it trusts when it starts. The `prod` GitHub
  environment, which a by-hand rebuild of a release's image uses, runs only from `main` and waits
  for the maintainer's approval.
- **pre-prod** is where pull requests and the merge queue run. For a pull request from one of this
  repository's own branches, and for the merge queue, it is the project's own machines (the
  pre-prod pool, below; `runs-on: [self-hosted, pre-prod, x86_64]` or `arm64`), for the jobs a
  native step can run, once the repository variable `PREPROD_POOL` turns them on. Everything else,
  a fork's pull request above all, runs on GitHub's hosted `ubuntu-26.04`. Nothing in pre-prod is
  trusted or holds a secret.
- **qa** is the QA ring: each commit of `main` gets its own runner build, run on the project's own
  machines (`runs-on: [self-hosted, qa, x86_64]` or `arm64`, `.github/workflows/qa.yml`), and a
  verdict a release can ask for, once the repository variable `QA_POOL` turns it on (the QA ring,
  below). Its runners run only pushes to `main` and dispatches from it. It is the last ring
  (docs/CI.md, "Rings"): the release candidates and staged rollout planned after it (#550, rings 4
  and 5) were dropped, and a release reaches a machine by hand ("Updating").

Workflows name `prod`, `pre-prod`, `nightly` or `qa`, never just `zig`, which every one of this project's
runners carries.

### The pre-prod pool

Pull requests and merge groups used to wait 5 to 24 minutes (at most about 40) for one of the 20
hosted runners a free plan has at once, for jobs that take 5 to 10; one `ci` run is 13 jobs. The
pool takes the jobs it can run off that queue:

| Job | Where |
| --- | --- |
| `ci`'s Tests (x86_64), Database tests; `release`'s Binaries (check), Binaries (same as zig build), Release builds | the pool, x86_64 |
| `ci`'s Tests (arm64); `release`'s Release builds (arm64) | the pool, arm64 |
| `ci`'s Tests (x86_64, cold) and Tests (arm64, cold), the merge queue only | GitHub's runners, cold, so a build that works only warm, or only on the pool, still fails before `main`, and the rootless native tests run on every merge |
| Root tests, End to end, Live gitea and forgejo, Workflows, `release`'s Image | GitHub's runner (docs/CI.md, "Where jobs run", says why each) |

On the pool, a Tests job runs `zig build test` (`.github/scripts/self-hosted-test.sh`), as prod
does. The native backend's own tests skip there, since a native step cannot make sandboxes of its
own; Root tests and the cold lanes run them on GitHub's runners.

**On and off.** The repository variable `PREPROD_POOL` names the lanes that use the pool:
`x86_64`, `arm64`, or both. Unset (the default), every job runs where it did before the pool. With
machines down, delete it (or drop a lane), and cancel and re-run what was queued for them:

```sh
gh variable set PREPROD_POOL --body x86_64,arm64
gh variable delete PREPROD_POOL
```

**Machines.**

| Machine | Runner | `RUNNER_LABELS` | `RUNNER_COUNT` | `RUNNER_TRUSTED_REFS` |
| --- | --- | --- | --- | --- |
| kingfisher (x86_64, 32 threads, 60 GB) | root | `self-hosted,linux,zig,pre-prod,x86_64,root` | 6 | `*` |
| zr-test (x86_64, 6 vCPU) | root | the same | 2 | `*` |
| zr-test2 (x86_64, 4 vCPU) | root | the same | 1 | `*` |
| razorbill (arm64, a Pi, beside prod) | rootless, an unprivileged user without sudo | `self-hosted,linux,zig,pre-prod,arm64` | 1 | `refs/pull/*,refs/heads/gh-readonly-queue/*` |

Every one sets `RUNNER_TRUSTED_EVENTS=pull_request,merge_group` (kingfisher two more, for the
nightly's fuzzing, below) and `RUNNER_REFUSE_FORKS=true`
(`deploy/runner.preprod.env.example`). `root` is for jobs that need a root runner (`services:`,
`ports:`); none of the jobs above asks for it yet. Database tests has a `services:` database, which
a rootless runner refuses: it is x86_64 only, and every x86_64 machine above is root. To set one up:

1. Install the binary as in "Updating".
2. Write its env file from `deploy/runner.preprod.env.example`: the labels, count and trusted refs
   above, `RUNNER_NAME_PREFIX=zig-preprod-<machine>`, `GH_SCOPE=Open-Blue/zig-runner`, and
   `GH_TOKEN`, the pool's own fine-grained token: repository access to Open-Blue/zig-runner only,
   and the one repository permission "Administration: Read and write" (GitHub adds "Metadata:
   Read"), which registering and removing runners takes. Nothing broader, not prod's token, and an
   expiry. Nothing else secret goes on the machine.
3. The env file is readable by the runner's user alone, and systemd reads it. A root runner:
   `sudo install -o root -g root -m 0600 /dev/null /etc/zig-runner-preprod.env`, filled in, and a
   unit of its own, `zig-runner-preprod.service` from `deploy/zig-runner.service`, whose drop-in
   (`sudo systemctl edit zig-runner-preprod.service`) names it:

   ```ini
   [Service]
   EnvironmentFile=
   EnvironmentFile=/etc/zig-runner-preprod.env
   ```

   The empty `EnvironmentFile=` clears the unit's `/etc/zig-runner.env`, prod's. On
   kingfisher, check first whether its gitea-runner is a zig-runner: runners of one host share the
   nftables table and slots, and one serving another instance must be in the same pool
   (docs/native-backend.md, "What the runner needs"). If it is, the pre-prod runner goes in a VM
   there instead. Leave the gitea-runner itself alone.
4. razorbill runs rootless as its unprivileged user, as its prod runner does, with no sudo, its env
   file that user's own (mode 0600) and named by its user unit's `EnvironmentFile=`. It sets
   `RUNNER_NATIVE_ROOTLESS=1`, `RUNNER_NATIVE_CGROUP=self` under a user unit with `Delegate=yes`
   (or `systemd-run --user --scope -p Delegate=yes`), and a store of its own
   (`RUNNER_NATIVE_STORE`), not prod's. A rootless runner runs only the jobs it vouches for, so its
   trusted refs are named rather than `*`, and its jobs share the `repo` volumes of that store.
5. On x86_64, `vm.mmap_rnd_bits=28`, for Database tests' ThreadSanitizer. Ubuntu's 32 bits of
   address-space randomness leave its runtime no room for its shadow memory, so it turns ASLR off
   with `personality(ADDR_NO_RANDOMIZE)` and executes itself again; the step's seccomp filter
   refuses that `personality`, as Docker's does, and a run whose layout came out wrong dies at
   start with "FATAL: ThreadSanitizer: encountered an incompatible memory layout but was unable
   to disable ASLR" (7 of 10 runs of a TSan binary in a native step on zr-test2 at 32 bits; 10 of
   10 passed at 28).
   28 is the upstream kernel's default for x86_64 and what GitHub's analysis jobs set
   (`mmap-rnd-bits.sh`); the sysctl is the whole machine's, so it lowers every process's
   randomness there, which is why it is a setting made by hand on the pool's own machines and not
   by a job. Never loosen the seccomp filter instead.

   ```sh
   echo 'vm.mmap_rnd_bits = 28' | sudo tee /etc/sysctl.d/60-zig-runner-tsan.conf
   sudo sysctl --system && sudo cat /proc/sys/vm/mmap_rnd_bits   # 28
   ```

   On the pool's machines only, kingfisher, zr-test and zr-test2 today: not zr-qa, nor prod.
6. Check its first log lines: `trusting every ref (RUNNER_TRUSTED_REFS=*) and events
   pull_request,merge_group` (razorbill: its refs) and `refusing every fork's pull request and
   workflow_run (RUNNER_REFUSE_FORKS)`.

**The nightly's fuzzing.** The four Fuzz jobs of `analysis` take a processor for each target they
run, for half an hour, and can run on kingfisher: four of its six runners and at most 20 of its 32
threads, at a time of night when the merge queue is quiet. They have a label of their own,
`nightly`, which the pool's small VMs must not carry. In kingfisher's env file, add `nightly` to
`RUNNER_LABELS` and make the trusted events `pull_request,merge_group,schedule,workflow_dispatch`
(a schedule runs `main`'s code, and a dispatch takes write access to the repository; without them
the runner refuses the jobs), and restart the runner. Then, on and off:

```sh
gh variable set NIGHTLY_POOL --body x86_64
gh variable delete NIGHTLY_POOL
```

A run by hand from a branch, and a pull request's, stay on GitHub's runners.

**A fork's code never runs on the pool.** Three defences, each enough on its own for a fork's pull
request:

- **The workflows.** Each job's `runs-on` picks the pool only for `merge_group`, or a
  `pull_request` whose head repository is this one
  (`github.event.pull_request.head.repo.full_name == github.repository`). A fork's pull request
  keeps today's hosted labels. A fork can edit this condition in its own pull request, so it is
  not the defence that counts.
- **The runner.** `RUNNER_REFUSE_FORKS=true` fails, before any step, every job whose event names
  another repository as the code's head: a `pull_request*` event's
  `pull_request.head.repo.full_name`, or a `workflow_run`'s `head_repository`, as GitHub wrote
  them into the job, which no workflow can change. A head that is missing (a fork deleted since) is
  refused too. `RUNNER_TRUSTED_EVENTS=pull_request,merge_group` fails every other event, so
  `pull_request_target`, `workflow_run` and `issue_comment` (which run `main`'s workflow and can
  check out a fork's code) and a push run nothing there, nor, but on kingfisher, a schedule or a
  dispatch: neither can come from a fork.
- **Nothing to take.** No job routed to the pool reads a secret or an environment (End to end,
  which does, stays hosted), and the machine holds only the runner's own registration credentials,
  which no step can read. On a root runner `RUNNER_TRUSTED_REFS=*` makes every job untrusted: the
  `untrusted` cache volumes, the per-job memory and process limits, and a network that reaches the
  internet but neither the host nor the LAN (docs/native-backend.md, "Isolation"). razorbill's
  rootless jobs share the Pi's network, as prod's there do, so they reach its LAN: the reason it
  names its refs and takes only this repository's pull requests and merge groups.

A merge group can hold a fork's pull request, once its review was done and the maintainer queued
it (CONTRIBUTING.md, "Review and merging").
That code is what `main` runs on prod a few minutes later, so the merge queue is no less trusted
than `main`. Beside the runners, the repository's Actions setting "Require approval for all
external contributors" makes a maintainer approve every fork's run first, wherever it runs.

### The QA ring

Ring 3 of #550, the last: each commit of `main` gets its own runner build, run on the project's
own machines, and a pass or fail that `release` asks for by commit before it publishes a tag.
`.github/workflows/qa.yml` runs on every push to `main`; prod still runs `main`'s `ci` as before.
docs/CI.md, "The QA ring", has its jobs and what a pass means.

The QA runners are the pre-prod machines, each with a second unit beside its pre-prod one,
`zig-runner-qa.service`, with an env file, store and name of its own, and the label `qa`:

| Machine | Runner | `RUNNER_LABELS` | `RUNNER_COUNT` |
| --- | --- | --- | --- |
| zr-test (x86_64, 6 vCPU) | root | `self-hosted,linux,zig,qa,x86_64,root` | 1 |
| zr-test2 (x86_64, 4 vCPU) | root | the same | 1 |
| kingfisher (x86_64), later | root | the same | 1 or 2 |
| razorbill (arm64, a Pi), later | rootless, as its pre-prod runner | `self-hosted,linux,zig,qa,arm64` | 1 |

Every one sets `RUNNER_TRUSTED_EVENTS=push,workflow_dispatch`,
`RUNNER_TRUSTED_REFS=refs/heads/main`, `RUNNER_REFUSE_FORKS=true` and its own `RUNNER_NATIVE_STORE`
(`deploy/runner.qa.env.example`).

**Nothing from a pull request reaches it.** The runner fails, before any step, every job that is not
a push to `main` or a dispatch from `main` with the workflow read from `main` (src/trust.zig), so a
pull request (a fork's or a branch's) or a merge group that names `qa` in `runs-on` runs nothing
there, whatever its workflows say. Because the lists name what they trust, the runner vouches for
its jobs and they get the store's `repo` cache volumes ("Cache volumes and trust", below), which is
why the store must be the QA runner's own: pre-prod's jobs are untrusted and prod's store is prod's.
The QA jobs hold no secret; the verdict job's `GITHUB_TOKEN` reads Actions and nothing else.

**Set one up** (a root runner, beside pre-prod):

1. The binary, checked as in "Updating", at a path of its own, so the QA runner is updated when
   its operator chooses (the last release, as pre-prod's):
   `sudo install -m 0755 zig-runner-linux-x86_64 /usr/local/bin/zig-runner-qa`. "Updating"'s
   restart of `zig-runner*.service` restarts it too, on the binary at that path.
2. The env file from `deploy/runner.qa.env.example`, with `RUNNER_NAME_PREFIX=zig-qa-<machine>` and
   `GH_TOKEN`: the pre-prod pool's fine-grained token may be used again (Open-Blue/zig-runner only,
   "Administration: Read and write" only); not prod's.
   `sudo install -o root -g root -m 0600 /dev/null /etc/zig-runner-qa.env`, then fill it in.
3. The unit, from `deploy/zig-runner.service`, and a drop-in that makes everything it writes or
   reads its own:

   ```sh
   sudo cp deploy/zig-runner.service /etc/systemd/system/zig-runner-qa.service
   sudo systemctl edit zig-runner-qa.service
   ```

   ```ini
   [Service]
   EnvironmentFile=
   EnvironmentFile=/etc/zig-runner-qa.env
   Environment=RUNNER_NATIVE_STORE=/var/lib/zig-runner-qa/native
   StateDirectory=
   StateDirectory=zig-runner-qa
   ExecStart=
   ExecStart=/usr/local/bin/zig-runner-qa
   ```

   The empty lines clear the unit's own: prod's `/etc/zig-runner.env`, its store
   `/var/lib/zig-runner/native` and its `StateDirectory=zig-runner` (under `ProtectSystem=strict`
   the state directories are the only places the unit may write, so the QA store must be under
   `zig-runner-qa`). `RuntimeDirectory=zig-runner` stays shared on purpose: the slots' locks and
   the memory gate there are how the machine's runners (prod, pre-prod and QA) keep out of each
   other's way. `PrivateTmp=yes` keeps the log spool apart.
4. `sudo systemctl daemon-reload && sudo systemctl enable --now zig-runner-qa.service`, then check
   its first log lines (`journalctl -u zig-runner-qa.service`): `trusting refs refs/heads/main and
   events push,workflow_dispatch`, `refusing every fork's pull request and workflow_run
   (RUNNER_REFUSE_FORKS)`, and the store under `/var/lib/zig-runner-qa`.

razorbill's QA runner is rootless, as its pre-prod one: a user unit
(`~/.config/systemd/user/zig-runner-qa.service`) with `Delegate=yes`, `RUNNER_NATIVE_ROOTLESS=1`,
`RUNNER_NATIVE_CGROUP=self`, its env file that user's own (mode 0600), and a store under its home
apart from prod's and pre-prod's. Its trusted refs are already named, so its rootless jobs run.

**On and off.** The repository variable `QA_POOL` names the lanes (`x86_64`, `arm64`, or both), as
`PREPROD_POOL` does. Unset, `qa.yml` runs nothing and a commit has no verdict, which a release
asking for one counts as no pass. With the machines down, delete it (or drop a lane), and cancel
what was queued; after they are back, run `qa` by hand on `main` for its head:

```sh
gh variable set QA_POOL --body x86_64        # later x86_64,arm64
gh variable delete QA_POOL
gh workflow run qa.yml --ref main
```

To take one machine out, stop its unit (`sudo systemctl disable --now zig-runner-qa.service`; its
runners remove their registrations); the others keep the lane. To remove it, also:

```sh
sudo rm -rf /var/lib/zig-runner-qa /etc/zig-runner-qa.env /etc/systemd/system/zig-runner-qa.service*
sudo systemctl daemon-reload
```

**What it does not do.** The QA runner's own binary stays what its operator installed: the
commit's binary runs inside the QA jobs, which cannot make sandboxes, so it cannot serve real jobs
there (docs/CI.md, "The QA ring", says where it does). A QA runner that runs each commit's binary
itself would be a deploy channel, which went with #550's rings 4 and 5 (docs/CI.md, "Rings").

### Cache volumes and trust

Package caches (Go's modules, Zig's packages, cargo's sources, the tool cache and the rest) are
cache volumes, keyed by repository and by trust, and several are not checked again when used. A
job shares the repository's `repo` volumes only when the runner vouches for it: it passes the trust
gate on `RUNNER_TRUSTED_REFS` and `RUNNER_TRUSTED_EVENTS` lists that name what they trust
(`trust.vouches`), and it is not a fork's pull request. Every other job gets the `untrusted`
volumes, including a same-repository pull request, a `workflow_run` or `issue_comment` a fork set
off, and a fork's pull request whose repository was deleted. A runner that vouches for pull requests
or `workflow_run` still shares `repo` only with those whose event names the repository itself as the
code's. A `*` in either list lets every job
through without vouching for any, so all of a pre-prod runner's jobs share the `untrusted` volumes,
and none can write what prod reads.

With step caching, these volumes are the runner's own, and what they hold is outside every step's
key (their identity, repository and trust scope are in it). A replayed step doesn't write into them
again, so a step that installs a tool into the tool cache itself (not through a setup action, which
runs every time) and is replayed after the volume was pruned leaves a later step a PATH to a
directory that is gone (#102).

### The Zig cache seed

Zig jobs' global cache is seeded by default. Zig 0.17's `zig build` first compiles a build runner
that is the same for every project: 104 s on one core and about 1 GB. The runner builds it once, with
`zig build --help` on a `build.zig` it writes itself, for each release in
`RUNNER_ZIG_SEED_VERSIONS` (comma-separated; by default the Zig the runner is built with) and each
Zig version the tool-cache check finds in a `repo` job's tool cache (`zig/<version>/`), at most 3
in all. No job waits for that: one that starts before a version is verified and its seed built runs
unseeded.

A version only picks which official, signed release is seeded, never its content. The runner
downloads the release's tarball and `.minisig` from ziglang.org and checks the signature and its
trusted comment against Zig's public key, pinned in `runner/src/zig_release.zig` (Ed25519 over
BLAKE2b-512, natively). Only then does the seed build get the tarball's sha256, which it checks the
tarball it downloads against. A release that doesn't verify isn't seeded, and "Set up job" says so.
A release that verified is kept in the runner's state directory (`zig-seeds`: a version and its
sha256 a line, readable by the runner alone), so the next start downloads nothing for it. A start
does not wait for the others either, unless `RUNNER_PREWARM=before-listen` asks for it. A
release's tarball never changes, and the seed build still checks the tarball it downloads against
the kept digest. Delete the file to have every release verified again.
`RUNNER_ZIG_SEED=<version>=<sha256>` pins one release by digest instead. The seed never takes
anything from a job, so one seed safely serves `repo` and `untrusted` jobs in every repository.

On the laptop, a seed cut a cold `zig build test` of zig-runner from 146 s to 49 s, and its
working-set rise per job from 0.98 to 0.55 GB (runner-bench `zig-seed.yml`, measured on the Dagger
backend since removed). A seed that can't be
built leaves the job unseeded, and "Set up job" says which happened.

Zig's global cache is never shared between jobs: Zig runs what it finds in `o/` without checking
it, so each job gets its own copy of the seed (or an empty cache), and what it adds is gone when it
ends. Only the package tarballs (`p/`, which Zig hashes again when it unpacks them) stay in the
scope's volume. Zig's local cache volume (`RUNNER_ZIG_LOCAL_CACHE`, on by default) is kept only
for jobs the runner vouches for.

### Cargo's caches

Two caches keep a Rust build from starting over in every job, each in the scope of the job's other
caches (`repo` or `untrusted`, never across them):

* The crate registry and git checkouts (`~/.cargo/registry`, `~/.cargo/git`) are cache volumes of the
  scope, as before. In the `repo` scope they are now mounted for jobs that run Zig as well as those
  that name cargo, because Zig's build system runs cargo for a project with Rust in it
  (zig-runner's own `zr-net`). An untrusted Zig job does not get them: it keeps `CARGO_HOME` in its
  temp directory and downloads and checks every crate, because one untrusted job could plant
  unpacked source (below) that another untrusted job's offline build compiles.
  Cargo checks a `.crate` file's checksum against `Cargo.lock` only when it downloads it; the
  unpacked `src/` it finds later is used unchecked, so the registry stays inside one scope and is
  not shared more widely.
* Cargo's target directories (`RUNNER_CARGO_TARGET_CACHE`, on by default; `false` turns it off)
  are kept for the `repo` scope's jobs that may run cargo: those that name it and those that run
  Zig. The workspace's `target/` stays a plain directory of the job, where cargo puts it, so a
  workflow that reads `target/release/foo`, archives `target/`, removes it or runs `cargo clean`
  does what it does without the cache. `CARGO_TARGET_DIR` is never set, so a workflow's own wins.
  How: at the job's end the runner looks in the workspace for the directories cargo made (a
  `CACHEDIR.TAG` and a `.rustc_info.json` in them, at most 6 levels down and 8 of them, so
  `runner/rust/target` too) and puts each, as the job left it, into the repository's slot of the
  cache (hard links, no copy). The next job takes them when its first step runs, back at the same
  paths, in a layer of its own below the image (renames): cargo then has nothing to compile that
  did not change (a zig-runner CI job: 26 s of cargo to about 1 s,
  [BENCHMARKS.md](BENCHMARKS.md#cargo-and-zig-caches-between-jobs)).
  Each job holds a slot of its own (4 per repository, scope and step user), so no other job's
  build changes its `target/`; a job that finds all 4 held builds in its own workspace. A slot is a
  cache volume that no step sees, evicted with the others (`RUNNER_NATIVE_VOLUMES_MAX_MB`), and
  a target directory past `RUNNER_CARGO_TARGET_CACHE_MAX_MB` (4096 by default; 0 for no limit) at
  a job's end starts over, as cargo never removes what it compiled for older commits. An untrusted
  job keeps its `target/` in its own workspace, as cargo's compiled output and build scripts run in
  later jobs unchecked, as Zig's `o/` does.
  The step cache stays on. A job whose steps all replay (a re-run of the same commit) never takes
  the slot and leaves it as it was; the first step that runs rather than replays takes it, and its
  log says so. The first step stored after that holds the target directories whole (what the slot
  gave it as well as what it wrote, as hard links), so a later replay of it has the build's output
  without the cache. A target directory a replayed step already has stays in the slot.
  What differs from a job without the cache: `target/` holds what the slot's last job built
  before this job builds (as after `actions/cache` or a self-hosted runner's kept workspace), so a
  step that skips the build when `target/release/foo` exists finds an older build. Earlier
  releases had the option off by default and set `CARGO_TARGET_DIR` to a directory of Zig's local
  cache volume instead, which took cargo's output out of the workspace; that is gone, and the
  option no longer needs `RUNNER_ZIG_LOCAL_CACHE`.

`.github/scripts/build-zr-net.sh` (zig-runner's own Rust library) uses both: its target
directory, `runner/rust/target`, is kept as any is; it keeps cargo's home in
the job's temp directory unless `~/.cargo/registry` is a mount of its own, and builds with
`--frozen` first when the registry has crates, so a job whose crates.io lookup fails still builds
from the cache; if a crate is missing it builds again with `--locked` and the network.

### The Dagger backend's settings

The Dagger backend is gone (#727, #729): every job runs natively, with no engine. A pool configured
for it is told so rather than run differently unasked:

- `RUNNER_BACKEND`, `RUNNER_ENGINE` and `RUNNER_DAGGER_NESTING` (and `--backend`, `--engine`,
  `--dagger-nesting`) are taken with the values every runner now has (`native`, `none`, `false`),
  with a warning that they can be removed. Any other value stops the runner at start-up
  (`DaggerRemoved`), saying what to do.
- The engine's own settings (`RUNNER_ENGINE_HOST`, `RUNNER_ENGINE_CONTAINER`,
  `RUNNER_ENGINE_CGROUP`, `RUNNER_MIN_ENGINE_HEADROOM_MB`, `RUNNER_ENGINE_SILENCE_TIMEOUT`,
  `DAGGER_CMD` and `RUNNER_OUTPUT_KEYS*`) do nothing, and the runner warns once that they can be
  removed.
- A job native cannot run yet fails in "Set up job", saying why, where it used to go to Dagger
  ([docs/native-backend.md](native-backend.md), "What native does not run yet"). There is no
  engine for a step's own `dagger call`.

### A Docker API for native jobs (#448)

`RUNNER_NATIVE_DOCKER_API=true` (`--native-docker-api`; off by default) gives every native job a
Docker-compatible API of its own: a unix socket in the job's directory, bound into each step at
`/var/run/docker.sock`, with `DOCKER_HOST=unix:///var/run/docker.sock` in the
step's environment (a workflow's own `env:` wins). It is the runner's thread that answers, not
the host's Docker daemon, and only that job's steps have the socket; it is removed with the job.
Nothing changes for a job while the option is off.

A job whose cache scope is `untrusted` (one the runner does not vouch for, on a runner whose
RUNNER_TRUSTED_REFS or RUNNER_TRUSTED_EVENTS is `*`, or a pull request from a fork) gets no API:
no socket and no `DOCKER_HOST`, and "Set up job" says so. The API builds images and runs
containers from what the job sends; each is a sandbox like a step, but it is more reach than such
a job has otherwise, as host paths and named volumes are. `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true`
(`--native-docker-api-untrusted`) gives it to those jobs too; their builds' layers are still keyed
in their own scope, apart from the trusted jobs'.

What it answers (`docker build`, `docker buildx build`, `docker run` and the job's own images and
containers, so far) is listed in [docs/docker-api.md, "What is served"](docker-api.md#what-is-served);
a `docker` CLI in the step (an image that has one, or a setup action; the runner does not provide
it) finds a server and says what it is. Every other endpoint gets HTTP 501 with
`{"message":"not supported by zig-runner yet: <METHOD> <path>"}`. Stage 5 serves BuildKit's API
(`/grpc`, `/session`), so `docker buildx build`, `docker build` and `docker/build-push-action` work
with buildx's `docker` driver and with its `docker-container` driver (`setup-buildx-action`'s
default), whose builder container the runner's own BuildKit stands in for, running none. A job that uses the API logs one
`info: kind=native_docker_api job=.. connections=.. requests=.. unsupported=.. refused=..
timeouts=.. busy=..` line when it ends. Each job's API answers at most 100 requests a second (429 past that), and a step that makes any
request beyond `/_ping`, `/version` and `/info` is not stored for replay in the step cache. A step
whose script runs `docker` runs every time and has the run's real event file, which buildx reads. A
script in a file that builds with a `docker-container` builder needs `GITHUB_EVENT_PATH` named in the step. A job container whose
`volumes:` are at or around `/var/run/docker.sock` gets no API, and says so in "Set up job". What is not
served yet is in the same document.

### Which Ubuntu a job runs on

A job without `container:` runs on the release its `runs-on` names, as on GitHub:

| Label | Release |
|---|---|
| `ubuntu-latest`, `ubuntu-26.04`, `ubuntu-26.04-arm` | 26.04 |
| `ubuntu-24.04`, `ubuntu-24.04-arm`, any other | 24.04 |

- **A runner whose `RUNNER_LABELS` name one release, or none,** gives that one (24.04 for none) to
  every job.
- **A runner of both** looks at the job's `runs-on`. Gitea and Forgejo send it. GitHub does not, so
  the runner asks GitHub with the job's own token; in a private repository that needs
  `permissions: actions: read`. Without it the job runs on 24.04 and "Set up job" says why. Such a
  runner keeps both images ready, so its store holds two.
- **`RUNNER_IMAGE=ubuntu:24.04`** (or `ubuntu:26.04`, or an image of your own) gives every job that
  one. Set it to keep `ubuntu-latest` jobs on 24.04.

What each image has: [native-backend.md](native-backend.md#the-default-images-tools).

### Job hooks

Two settings in the runner's own environment run a script of yours around every job, on GitHub,
Gitea and Forgejo alike. They have the names GitHub's runner gives them, and each is the absolute
path of a `.sh` or `.ps1` file on the host:

```sh
ACTIONS_RUNNER_HOOK_JOB_STARTED=/etc/zig-runner/job-started.sh
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/etc/zig-runner/job-completed.sh
```

The first is the step "Set up runner", before the job's containers and its first step. The second
is "Complete runner", after its last post step and the containers' stop; it runs whether the job
succeeded, failed or was cancelled. As on GitHub, a hook that exits with anything but 0 fails the
job (after a failed start only steps with `if: always()` or `failure()` run), it has no timeout of
its own, and workflow commands and files such as `GITHUB_ENV` and `GITHUB_STEP_SUMMARY` work in it.
A job that fails in "Set up job" runs neither.

The differences from GitHub's runner:

- **A hook runs in the job's sandbox, never on the host.** It is a step like the job's own, with the
  same user, files and limits, in the `container:` image when the job has one. It cannot clean up
  the host, read the host's files or use its credentials. GitHub's hooks run on the host as the
  runner's user.
- **Only the one file is there,** read-only. The runner reads it again for each job (at most 1 MiB),
  so an edit needs no restart, and a script it `source`s from beside it is not found.
- **It starts with the runner's environment for a step,** without the workflow's `env:`, the job
  container's `env:` or what steps wrote to `GITHUB_ENV` and `GITHUB_PATH`. (GitHub's does see
  `GITHUB_PATH`.)
- **A bad path stops the runner at start-up,** and fails the `job-hooks` line of `--check`. If the
  file goes away later, each job fails at that step, as on GitHub.
- **It always runs,** so the steps after a started hook always run too: with one set, no step's
  result is replayed from the step cache.

A `.ps1` hook needs `pwsh` in the image. Do not put secrets in a script: the job can read it.

A job cannot set, change or skip a hook. But the completed hook runs where the job has been: a job
that is root in its sandbox can have replaced `bash`, and a `container:` job chose the image. So
use the started hook of jobs without `container:` to enforce something, and the completed hook to
report.

## Checking a machine

`zig-runner --check` says whether this machine can run native jobs with the runner's settings,
before it has a token (#798). It needs no credentials (a `GH_TOKEN` given is not used), contacts
neither GitHub, Gitea nor a database, and changes nothing on the host. Run it as the user the
service runs as, with the service's settings:

```sh
sudo zig-runner --check --env-file=/etc/zig-runner.env
```

`--env-file=PATH` reads an env file as systemd's `EnvironmentFile=` does (comments, quotes,
backslashes, no expansion). Its values win over the shell's environment, since the service sees
only the file and a variable left in a shell must not hide what the file says; flags still win
over both. Its values are never printed. The file is usually root's alone, mode 0600: the check, and
the runner's start when it is given the file, warn when others can read it
(`kind=credential_file_readable`).

It writes one line per check, `ok`, `warn`, `fail` or `skip`, its name and what it found, and runs
every check whatever came before:

| check | fails when |
|---|---|
| `settings` | (a bad setting stops the check before the rest, with exit 1, as it stops the runner) |
| `credentials` | never: a `warn` when a user other than its owner can read the `--env-file` or the `GH_APP_PRIVATE_KEY_FILE` |
| `kernel` | Linux is older than 5.19 |
| `user` | the runner is not root and `RUNNER_NATIVE_ROOTLESS=1` is not set; rootless is unsafe (`rootless`) |
| `job-ids` | the jobs' ids (`RUNNER_NATIVE_SUBID_BASE`) overlap a user, a group or a subordinate range |
| `subnet` | `RUNNER_NATIVE_SUBNET` overlaps one of the host's networks |
| `route` | the host has no default route for the jobs' traffic |
| `forwarding` | never: off, the runner turns IPv4 forwarding on when it starts, host-wide |
| `forward-policy` | unsafe (`forward-policy`): the host's FORWARD policy is ACCEPT, or it has none |
| `iptables-legacy` | unsafe (`iptables-legacy`): the host has an iptables-legacy filter table |
| `nftables` | nftables does not answer a read |
| `cgroups` | there is no cgroup v2, or a root runner's jobs' cgroup parent cannot be made; unsafe (`cgroups`): jobs with no limits |
| `memory-stall` | unsafe (`memory-stall`): `RUNNER_NATIVE_MEMORY_STALL_SECS` under 30 (but not 0) or `RUNNER_NATIVE_MEMORY_STALL_PCT` under 25 |
| `store` | the store's place is unsafe (a directory above it another user can replace), it cannot be made, it is on overlayfs, or a rootless runner cannot make it its own |
| `disk` | the store's caps and the floor (`RUNNER_NATIVE_STORE_MAX_MB`, `_VOLUMES_MAX_MB`, `_IMAGES_MAX_MB`, `RUNNER_NATIVE_MIN_FREE_PCT`) come to more than the filesystem, or, for a store not made yet, than is free on it; less than the floor is free already; or a cap of 0 with no floor leaves nothing bounding it. Unsafe (`disk-uncapped`): a cap of 0 bounded only by the floor |
| `sandbox` | one step's sandbox, running `true`, cannot be made |
| `apparmor` | a rootless runner's sandbox failed and Ubuntu restricts user namespaces (the line says how to install the runner's profile) |
| `services` | never: a rootless runner that lacks what a job's own network and ids need says what (a `skip`), and such a job fails in "Set up job" ("Rootless runners and services") |
| `job-hooks` | (only with a hook set) a job hook's path is not absolute, not a `.sh` or `.ps1` file, or cannot be read ("Job hooks") |
| `devices` | `RUNNER_NATIVE_DEVICES` names a device that is not there, or that jobs cannot be given |
| `rootfs` | `RUNNER_NATIVE_ROOTFS` is set and cannot be read |
| `image` | (`--check=pull` only) the default image cannot be pulled, or a step cannot run in it |

A `fail` is something that would fail every job or harm the host. A finding that leaves the host
or the jobs less protected or less bounded than the safe default is unsafe, and fails too, ending
with the flag that accepts it. The operator accepts it by name with `--accept-unsafe=NAME`
(comma-separated, or the flag given again; only with `--check`, and an unknown name is refused,
listing the names). Accepted, its line is a `warn`, its text still said, ending `accepted with
--accept-unsafe=NAME`, and it does not fail the check. Accepting a name the check does not find
changes nothing.

| name | the unsafe finding | why it is unsafe |
|---|---|---|
| `rootless` | a rootless runner (`RUNNER_NATIVE_ROOTLESS=1`) | steps have only one id mapped, and share the host's network unless the job has services |
| `forward-policy` | the host's FORWARD policy is ACCEPT, or it has no filter | with IPv4 forwarding on, as the runner leaves it, the host routes for its neighbours |
| `iptables-legacy` | an iptables-legacy filter table | its policy is not read: a legacy DROP would cut the jobs' traffic, an ACCEPT route for the neighbours |
| `cgroups` | `RUNNER_NATIVE_CGROUP=none`, a rootless runner with no cgroup delegated, or a job's limit set to 0 | jobs run with no memory or process limits (and jobs the runner does not vouch for are refused) |
| `disk-uncapped` | `RUNNER_NATIVE_VOLUMES_MAX_MB` or `RUNNER_NATIVE_IMAGES_MAX_MB` is 0 | only the disk's floor bounds what the store takes |
| `memory-stall` | `RUNNER_NATIVE_MEMORY_STALL_SECS` under 30 (not 0), or `RUNNER_NATIVE_MEMORY_STALL_PCT` under 25 | a native step only busy at its memory limit (a link, a large checkout) is stopped as stalled |

A rootless runner needs `--accept-unsafe=rootless` as well as `RUNNER_NATIVE_ROOTLESS=1`: the setting
says what the runner does, and the flag is the operator acknowledging the check's finding. It
usually needs `cgroups` too:

```sh
zig-runner --check --env-file="$HOME/.config/zig-runner.env" --accept-unsafe=rootless,cgroups
```

The last line is `check: ready` (exit 0), `check: ready, N unsafe accepted` (exit 0), or
`check: not ready, N failures` (exit 4, as the runner's own refusal to start). A bad setting, an
unknown name or `--accept-unsafe` without `--check` exits 1, and an error of the check's own 5. The
runner itself refuses none of the unsafe findings: only the check is this strict.

What it does instead of what the runner does when it starts:

- It reads IPv4 forwarding, the FORWARD policy and iptables-legacy's tables, and asks nftables for
  the FORWARD chain, where the runner turns forwarding on and makes the jobs' rules.
- It reads where the jobs' cgroups would go and whether they could be made, where the runner makes
  them (and with `RUNNER_NATIVE_CGROUP=self` moves its own processes).
- It looks at the store's place and its filesystem, where the runner makes the store, makes it its
  own with mode 700, and sweeps it.
- Its sandbox runs in a throwaway store under `$TMPDIR` (else `/tmp`), removed after, over the
  host's `/usr`, with no network of its own: no slot under `/run/zig-runner`, no NAT rules. So it
  needs no network either. `--check=pull` also pulls the default image into that store and runs
  `true` in it, which needs the registry.

What it does not test: a real job (the token, the registry's credentials, the actions' downloads,
the jobs' network and DNS, a job's cgroup and limits), and the operator's rootfs beyond that it is
there. A root runner's check shows the root runner's view; a rootless one's the rootless view, with
the root-only checks skipped.

### Rootless runners and services

A rootless runner (`RUNNER_NATIVE_ROOTLESS=1`) runs a job's `services:` (and their `ports:`) in a
network and a range of ids of the job's own, as a root runner does (#353,
[rootless-services.md](rootless-services.md)). The steps of such a job join that network; they
keep their one id (the runner's own user as root). A job without services shares the host's
network, as before. The machine needs, set up once as root:

```sh
sudo apt install uidmap slirp4netns
# A range of subordinate ids for the runner's user, if it has none (useradd makes one; check with
# `grep "^$USER:" /etc/subuid /etc/subgid`). Pick a range no other user has.
sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 <runner user>
# Ubuntu 23.10 and later: the runner's AppArmor profile, so it may make user namespaces itself
# (a runner elsewhere than /usr/local/bin/zig-runner: edit the profile's path first).
sudo install -m 0644 deploy/apparmor/usr.local.bin.zig-runner /etc/apparmor.d/
sudo apparmor_parser -r /etc/apparmor.d/usr.local.bin.zig-runner
```

`zig-runner --check`'s `services` line says whether the runner found them (`ok`, with the ids and
programs), or the first one missing (`skip`); a job with services on such a runner fails in "Set up
job", naming it. The runner looks for them each job, so a restart is not needed after installing
them. What a job's network reaches matches a root runner's job: the internet and its nameservers,
the prefixes in `RUNNER_NATIVE_EGRESS_ALLOW`, and not the private ranges around the host nor the
host's own addresses. A rootless runner still runs only the jobs it vouches for.

To try it by hand on a test machine, as the runner's user:

```sh
cd runner && ZIG_TEST_FILTER="native services" ../.github/scripts/zig-test.sh
```

The services tests skip rootless, saying what is missing, on a machine without these.

## Making a registration token

`zig-runner token` makes a runner registration token with the credential the runner's settings
already hold, and prints it alone on stdout (#949). It reads the settings as the runner does, from
the environment or `--env-file`, and `zig-runner token --help` lists its flags.

- **GitHub:** with `GH_TOKEN` or the GitHub App, for `GH_SCOPE` or the `--scope` given
  (`repo:<owner>/<name>`, `<owner>/<name>` or `org:<name>`): `POST
  /repos/{owner}/{repo}/actions/runners/registration-token` (or `/orgs/{org}/...`). The token lasts
  an hour; its expiry goes to stderr. The runner does not need one, since it registers its runners
  with the same credential (JIT configurations). It is for what does need one: actions/runner's
  `config.sh --token`, say. `--write` is refused for GitHub, as no setting reads such a token.
- **Gitea and Forgejo:** with `RUNNER_GITEA_API_TOKEN`, for `--scope` (`repo:`, `org:`, `user` or
  `admin`). `--write=FILE` sets `RUNNER_GITEA_REGISTRATION_TOKEN` in the env file instead of
  printing it. What each forge answers, and the same by hand, is in docs/GITEA.md, "Making a
  registration token".

```sh
sudo zig-runner token --env-file=/etc/zig-runner.env                       # GitHub, GH_SCOPE
sudo zig-runner token --env-file=/etc/zig-runner.env --scope=org:acme --write=/etc/zig-runner.env
```

No line on stderr names the token, and `RUNNER_GITEA_API_TOKEN` is redacted like the runner's other
secrets. A refusal says the forge's status and message (`error: kind=token err=Refused http=403
message=...`) and exits 2; a setting that is missing or wrong exits 1.

## Updating

Releases are published on GitHub ([docs/CI.md](CI.md), "Releasing"); a machine is updated by hand.
Check the binary before installing it, as `release` does, then replace the installed one and
restart the instances:

```sh
tag=v1.2.3 arch=$(uname -m)
gh release download "$tag" --repo Open-Blue/zig-runner --pattern "zig-runner-linux-$arch" --pattern SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify "zig-runner-linux-$arch" --repo Open-Blue/zig-runner \
  --signer-workflow Open-Blue/zig-runner/.github/workflows/release.yml \
  --source-ref "refs/tags/$tag" --deny-self-hosted-runners
sudo install -m 0755 "zig-runner-linux-$arch" /usr/local/bin/zig-runner.new
sudo mv -f /usr/local/bin/zig-runner.new /usr/local/bin/zig-runner
sudo systemctl restart 'zig-runner*.service'
```

Without a GitHub login (a fresh machine, say), the same check works offline from the release's
own files: `curl` instead of `gh release download`, and the provenance bundle the release carries
instead of GitHub's attestation API. It needs `gh` 2.49 or later, signed in or not; Ubuntu 26.04's
own `gh` package (2.46) has no `gh attestation`, so take one from
[GitHub CLI's releases](https://github.com/cli/cli/releases):

```sh
tag=v1.2.3 arch=$(uname -m)
base=https://github.com/Open-Blue/zig-runner/releases/download/$tag
curl -fsSLO "$base/zig-runner-linux-$arch" -O "$base/SHA256SUMS" -O "$base/zig-runner.provenance.intoto.jsonl"
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify "zig-runner-linux-$arch" --bundle zig-runner.provenance.intoto.jsonl \
  --repo Open-Blue/zig-runner \
  --signer-workflow Open-Blue/zig-runner/.github/workflows/release.yml \
  --source-ref "refs/tags/$tag" --deny-self-hosted-runners
```

then install it as above. A binary changed by one byte fails the check.

`install` then `mv` replaces the binary in one rename, so a runner starting at that moment runs
either the old binary or the new one, never a partial file. A running runner finishes its jobs on
the old binary until it restarts.

To rebuild one tag's image, run `release` by hand from `main` with the tag (v0.14.0 or later). It
waits for approval in `prod`, and moves `latest` only for the newest version tag.

## A fresh install

`.github/scripts/fresh-install.sh` tests what the README says on a machine with nothing of ours on
it (#377). As root, from a fresh `git clone`, it installs the packages the build and the sandbox
need, installs Zig with `install-zig.sh` (pinned, checked against ziglang.org's checksum), builds
with `zig build -Doptimize=ReleaseSafe`, checks the machine with `--check` and no token (it must
say `check: ready`, and leave IPv4 forwarding and the store as they were; the store's caps are sized
to the VM's disk, as an operator of a small VM sizes them), runs the native tests as root with
`ZIG_RUNNER_REQUIRE_NATIVE=1`, and runs a real job through the built binary: `--exec-job` on a saved
job. That job needs no credentials, no Docker and no GitHub, only
a registry to pull `ubuntu:24.04` from. Each stage's output is in `$FRESH_INSTALL_WORK/log`
(`/var/tmp/zig-runner-fresh` by default), and the script ends with the time each took.

On a cloud VM (#377's suggestion): a Spot `e2-standard-4` (4 vCPU, 16 GB) with a 60 GB balanced
disk, Debian 13, no snapshot schedule, SSH only, and a billing budget alert set first.

```sh
git clone https://github.com/Open-Blue/zig-runner && cd zig-runner
sudo .github/scripts/fresh-install.sh
```

**Delete the VM afterwards**: a stopped VM still charges for its disk. The root tests start
sandboxes with cgroups and nftables and can take down the machine they run on, which is why this is
a machine to lose. On Ubuntu, AppArmor stops unprivileged user namespaces; `FRESH_INSTALL_LIFT_APPARMOR=1`
lifts the sysctl for the run, as CI does, and restores it after (never do that in a container: the
sysctl is the host's). The script's tests and job run as root, which the restriction does not stop.

It passed on a Multipass VM with Ubuntu 26.04.1, 4 vCPU, 5.9 GB of memory, no swap and a 38 GB disk,
with the restriction on: packages 19 s, Zig 10 s, the build 705 s (it also fetches a Rust
toolchain), the native tests as root 919 s (two parts, 397 and 403 passed, none failed) and the job
57 s. The memory was enough: the only OOM kills were inside the tests' own job cgroups, as the
memory-limit tests mean them to be.

Under `sudo`, in a checkout of your own, the build runs as you (`SUDO_UID`), as the README's does,
with its caches in your home; the other stages run as root, with root's home (#800). The tests
still compile in `runner/` as root, so whatever in the checkout is not yours when the script ends,
passed or failed, it hands back to you, and `zig build test` works there as yourself afterwards.
Without that, Zig's build runner fails after minutes with only `error: configuration failed:
AccessDenied`, which names no path: it is the build runner's own message, not build.zig's. From a
root login, or a checkout that is not the user's, every stage runs as root and nothing is handed
back.

On cowbird the machine to lose is an Incus VM from the official Ubuntu image, made with
`--ephemeral` so that stopping it deletes it ("On cowbird (Incus)", below). The script passed so on
Ubuntu 26.04 (kernel 7.0) and 24.04 (kernel 6.8, 4 vCPU, 6 GiB), with the restriction on (#377).

To also try a runner registered with GitHub, set `FRESH_INSTALL_REGISTER=1`, `GH_SCOPE`, and either
`GH_TOKEN` or `GH_APP_ID` with `GH_APP_PRIVATE_KEY_FILE`. The script starts one runner with a label
of its own for `FRESH_INSTALL_REGISTER_SECONDS` (90), checks that it was accepted and listens, and
stops it, which removes the registration. Dispatch a workflow with `runs-on: [self-hosted,
<the label it prints>]` in that time. **Don't register it on a public repository**: a fork's pull
request could run code on the VM. Use a private repository or a test organization, and delete the
token or the App's installation after.

## Rebooting the machine

Stop the runner instances first, so each finishes its running jobs and reports them, then reboot:

```sh
sudo systemctl stop zig-runner.service 'zig-runner@*.service'
sudo reboot
```

The native store is on disk and survives the reboot; a layer not yet made durable when the machine
went down is evicted as a clean miss ([docs/native-backend.md](native-backend.md), P2).
`/run/zig-runner` (the slots' locks and the shared memory budget) starts empty, as it should.

## Machines that run only when there is work

A runner machine that waits for jobs costs its host the memory it holds, whether a job runs or not.
A Multipass VM is the sharpest case: its QEMU has no balloon device, so guest memory the VM touched
once stays with it until it stops, and a laptop that hosts two runner VMs gives them their memory
for good. Two pieces let such a machine run only while there is work for it:

- the runner's **idle exit**: with `RUNNER_IDLE_EXIT=15m`, a pool that has had no job for 15
  minutes stops, and a systemd drop-in powers the machine off;
- **`zig-runner scale`** on the host: it watches the repository's queue and starts the machine when
  a job is queued for it.

### The idle exit

`RUNNER_IDLE_EXIT` takes a duration (`15m`, `1h`, `900`; at most a day); unset or `0` turns it
off, the default. Once none of the process's runners has had a job for that long, the pool stops as
on a SIGTERM: each waiting runner ends its long poll, its broker session and its registration, so
nothing is left behind on GitHub. The runner logs
`idle: no job for 900 s (RUNNER_IDLE_EXIT): the runners stop and remove their registrations, and
the runner exits 6` and exits with **6**, a code of its own (`loop.Exit.idle`; 1 is configuration,
2 GitHub refusing the token, 4 a machine that cannot run native steps, 5 is kept for internal
errors).

The count starts when the runners start listening and starts again at the end of each job; a job
that runs for hours holds the exit off however long it runs. A job that comes just as the pool
decides to stop is never accepted: the runner does not acquire it, and GitHub hands it to another
runner, as it does a job that comes as systemd stops the runner (about a minute later; with no
other runner, the scaler starts this machine again for it). A Gitea or Forgejo pool stops the same
way: it does not decide while a `FetchTask` is in flight, so a task the instance hands out is
always run.

The power-off is a drop-in for the runner's unit, `deploy/zig-runner-idle-poweroff.conf`:

```ini
[Service]
SuccessExitStatus=6
RestartPreventExitStatus=6
ExecStopPost=-/bin/sh -c '[ "$$EXIT_CODE" = exited ] && [ "$$EXIT_STATUS" = 6 ] && exec systemctl poweroff'
```

systemd sets `EXIT_CODE` and `EXIT_STATUS` for `ExecStopPost=`, so the machine powers off after
exit 6 and after nothing else: not after a crash (another code or a signal), a `systemctl stop`, a
deploy's restart or a reboot. A stop signal that comes during the idle stop makes the runner exit 0,
so a `systemctl stop` that meets an idle exit leaves the machine up too. Exit 6 counts as success, so
`Restart=on-failure` does not start the runner again while the machine goes down. Without the
drop-in, systemd restarts the runner after an idle exit, which then registers again: harmless, but
pointless. The drop-in is for a root runner's system unit (a user unit cannot power the machine
off):

```sh
sudo install -D -m 0644 deploy/zig-runner-idle-poweroff.conf \
  /etc/systemd/system/zig-runner.service.d/idle-poweroff.conf
sudo systemctl daemon-reload
```

### The scaler

`zig-runner scale` runs on the host the runner machines live on. Its settings are in the
environment (`deploy/scale.env.example`): `GH_TOKEN`, `GH_SCOPE` (one repository, `owner/repo`:
GitHub has no list of an organization's queued jobs), `SCALE_RULES_FILE`, and optionally
`SCALE_INTERVAL` (30 s), `SCALE_COOLDOWN` (5 minutes), `SCALE_COMMAND_TIMEOUT` (10 minutes) and
`SCALE_PAUSE_DIR` (`/run/zig-runner-scale`). The rules file has one rule a line,
`[name:] labels = command`, and `#` for a comment (`deploy/scale.rules.example`):

```text
zr-test: pre-prod, x86_64 = sudo incus --project ci start zr-test 2>/dev/null || sudo incus --project ci list -f csv -c s zr-test | grep -qx RUNNING
zr-qa:   qa, x86_64       = sudo incus --project ci start zr-qa 2>/dev/null || sudo incus --project ci list -f csv -c s zr-qa | grep -qx RUNNING
```

(cowbird's VMs are Incus VMs: "On cowbird (Incus)", below. `incus start` fails on a VM that is
already running, hence the second half; `sudo multipass start <vm>` needs none.)

The queue can also be a Gitea's (1.25 or later) or a Forgejo's: `SCALE_PLATFORM=gitea` or `forgejo`,
with `SCALE_GITEA_URL`, `SCALE_GITEA_SCOPE` (`repo:<owner>/<name>`, `org:<name>`, `user` or `admin`)
and `SCALE_GITEA_API_TOKEN`, an access token that may read that scope's jobs, in place of `GH_TOKEN`
and `GH_SCOPE`. A poll is then one call, which on Gitea lists at most 50 waiting jobs.

A queued job whose `runs-on` includes every label of a rule, and perhaps more, is a job for that
rule's machine; labels match without regard to case, as GitHub matches them. The name before the
`:` is optional, and is what pauses the rule (below); a line without one, `labels = command`, is
a rule as before names. A rule that does not parse (no `=`, no labels or no command, an empty
label, a label twice, two rules with the same labels, a name other than letters, digits, `-`, `_`
and `.`, the name `all`, two rules with one command and different names) stops the scaler at
startup with exit 1, naming the line and what is wrong.

Each poll asks GitHub for the repository's `queued` and `in_progress` workflow runs (2 calls: a run
in progress can have jobs still queued behind it) and then for the jobs of each, up to 20 runs (a
call each). With an empty queue that is 240 calls an hour at the default interval, and one more a
poll for each run listed, of the 5000 an hour a token gets. A spent rate limit is waited out, a network failure or a 5xx is said and the next
poll asks again, and a token GitHub refuses (401, 403, 404) stops the scaler with exit 2 and the
permission it needs.

For each rule with a queued job, the rule's command runs, with `/bin/sh -c`, as the scaler's user,
in a process group of its own, with the scaler's environment less its token. The scaler does not ask
GitHub whether a runner with those labels is already online: listing a repository's self-hosted
runners takes "Administration: read", which reads every runner's name and labels, where the queue
needs only "Actions: read". The command must therefore do nothing when the machine is already up,
as `multipass start` does and the Incus rules above do, and three rules keep it from running more than it needs:

- a command is never run twice at once: while it runs (a `multipass start` returns once the VM has
  booted, 30 to 60 s; an `incus start` as soon as it is started, a second or two), the jobs it was started for wait for it, and so does any other rule with the
  same command;
- after it worked, it is not run again for `SCALE_COOLDOWN`, though jobs are still queued: the
  machine is up, its runner registering or busy with other jobs. Keep the cooldown under
  `RUNNER_IDLE_EXIT`, so a job queued after the machine powered off is not kept waiting for it;
- after it failed (a code other than 0, a signal, or `SCALE_COMMAND_TIMEOUT` passed, which kills it
  and what it started), it is said (`warn: kind=scale_command_failed`) and tried again at a later
  poll, 30 s after the first failure, then 60 s, doubling up to 10 minutes. Nothing a command does
  stops the scaler. Past `SCALE_COMMAND_TIMEOUT`, its process group gets SIGTERM, and SIGKILL 10 s
  later.

A stop (`systemctl stop`, SIGTERM, or Ctrl-C) ends the commands still running before the scaler
exits, the same way: SIGTERM to each one's process group, SIGKILL to a group still there 10 s
later, and the scaler exits once they are gone (`kind=scale_stopping_command` names each). SIGTERM
first matters for a `sudo` rule: the scaler's user may signal its own `sudo`, which relays a
SIGTERM to the command it runs as root, but a SIGKILL ends the `sudo` alone and leaves its command
running, out of the scaler's reach. The scaler does this itself rather than leave it to systemd:
it may run outside systemd, and a snap's command (`/snap/bin/multipass`) moves itself into a scope
of its own (`snap.multipass.multipass-*.scope`), out of the unit's cgroup, where systemd's
`KillMode=control-group` does not reach it. That is how a `sudo multipass start zr-test` outlived
`systemctl stop zig-runner-scale` before the scaler did this (it ended the group with SIGKILL
alone). A second Ctrl-C exits at once, without waiting.

Its log is in the runner's format: `info: kind=scale_start rule=2 labels=pre-prod,x86_64 jobs=1
job=123 job_name=Tests command="sudo multipass start zr-test"`, then `kind=scale_started ... took_ms=`
or `warn: kind=scale_command_failed ... exit=1 failures=1 retry_s=30`. `zig-runner scale --once
--dry-run` looks at the queue once and says what it would start, starting nothing.

### Pausing a machine for maintenance

A machine being stopped, resized or upgraded must not be started under the operator's hands: with
its runner offline, its jobs wait in the queue, and the scaler would run `multipass start` in the
middle of a `multipass stop`, which hangs Multipass with the two racing. A pause keeps the scaler
off one machine while it watches the rest:

- while a file named after a rule's name is in `SCALE_PAUSE_DIR` (`/run/zig-runner-scale`), the
  rule's command is not run, however many jobs wait for it; a file `all` pauses every rule, named
  or not;
- the first poll that would have started it says so once, `info: kind=scale_paused rule=1
  name=zr-test jobs=1 job=123 command="sudo multipass start zr-test"
  pause_file=/run/zig-runner-scale/zr-test`, not at every poll, and the poll after the file is gone
  says `kind=scale_resumed`;
- the file is looked for at each poll: nothing needs restarting, and its content does not matter;
- a command already running when the file comes is not stopped: wait for it to end (below).

The directory is the unit's `RuntimeDirectory=`, owned by the scaler's user, mode 0755: only root
and that user can pause or unpause. It is kept when the scaler stops or restarts
(`RuntimeDirectoryPreserve=yes`), and emptied at boot, which lifts every pause. Run outside
systemd, the scaler pauses nothing until the directory exists.

To stop zr-test on cowbird, to change its CPUs or disk or to upgrade it:

```sh
# 1. Pause: the scaler no longer starts zr-test, whatever waits for it.
sudo touch /run/zig-runner-scale/zr-test
#    and check no start it launched before is still running (no output: none is)
pgrep -af 'incus --project ci start zr-test'
# 2. Stop the VM and change it.
sudo incus --project ci stop zr-test
sudo incus --project ci config set zr-test limits.cpu=8         # or a disk: config device set
# 3. Start it, by hand.
sudo incus --project ci start zr-test
# 4. Unpause: the scaler starts zr-test again when jobs wait for it.
sudo rm /run/zig-runner-scale/zr-test
```

More memory needs none of this: an Incus VM takes it while it runs (below).

`sudo touch /run/zig-runner-scale/all` pauses every machine at once (`sudo rm` it after), and
`journalctl -u zig-runner-scale -g scale_paused` shows what waited meanwhile. A rule without a name
is paused by `all` alone: name the rule (`zr-test: pre-prod, x86_64 = ...`) to pause it by itself.

### Several machines as one cluster

Alone, the scaler starts every machine a queued job matches, whether the ones already up have room
or not. Told by the machines how they are doing, it can do better: it **wakes one machine at a
time, and only for a job that none awake has room for**, and it **packs** jobs onto the machines
already at work, so that the others reach their idle exit. The scaler is then the cluster's
coordinator. It works for GitHub (classic runners and scale sets), Gitea and Forgejo alike: every
job still goes from the forge to a runner, and the coordinator hands out none.

On the coordinator, `SCALE_LISTEN` is where the machines reach it, an address of its own and a port
(a tailnet's or a private network's; `0.0.0.0` is refused), and `SCALE_CLUSTER_KEYS_FILE` a file of
one key a machine, `name key`, that only the scaler's user may read. A name is a rule's name; a rule
whose name has no key is as described above. Machines of the cluster may have the same labels, which
other rules may not:

```text
# /etc/zig-runner-scale.rules: started from the first, spared from the last
big:   linux, x86_64 = ssh -o BatchMode=yes big-host sudo incus start big
small: linux, x86_64 = wakeonlan 00:00:5e:00:53:01
```

On each machine, the pool that reports (one a machine: a key is one pool's) gets
`RUNNER_CLUSTER_COORDINATOR=http://<address>:<port>` and `RUNNER_CLUSTER_KEY_FILE`, a file with that
machine's key alone. (A machine with an `http_proxy` names the coordinator in `no_proxy`.) It needs the memory gate, which is on by default and knows what there is room
for, and `RUNNER_IDLE_EXIT` with the power-off drop-in if it is to be spared. Making a key, on the
coordinator and then on the machine:

```sh
# once: the file, the scaler's user's alone
sudo install -m 0600 -o zr-scale /dev/null /etc/zig-runner-cluster.keys
# for each machine: its line, printed for the machine
echo "small $(openssl rand -hex 32)" | sudo tee -a /etc/zig-runner-cluster.keys
# on the machine, as the runner's user (root here): paste the key without the name, then Ctrl-D
sudo install -m 0600 /dev/stdin /etc/zig-runner-cluster.key
```

Every 3 s the pool says how many jobs it has and how many more it has room for, and is answered
whether to take new ones. What the coordinator does with it:

- **waking**: at each poll, a queued job is counted against the room of a machine that is awake (heard
  from in the last 10 s) and has the job's labels. For one that is left over, the first machine in
  the rules file that is asleep is started, and no other for that job until it is heard from, or 2
  minutes after its command worked. A machine that never says anything is tried after the others. A
  job that has waited 60 s for room a machine said it had counts as left over too, so a machine
  that is wrong about itself strands no job;
- **packing**: a machine that has nothing to do and has an idle exit is **drained** (told to take no
  new job) while another that takes all its jobs is awake and has had room for a minute without a
  break. Of two with nothing to do, the last in the rules file is drained. It is let take jobs again
  as soon as the other is full or gone, or a queued job needs it. A job it already has runs on.

Every answer runs out after 10 s. With the coordinator stopped or out of reach, each machine takes
jobs as if there were none, and none is drained; machines asleep stay asleep, as with any scaler
that is stopped. After a restart the coordinator listens for 10 s before it decides, so it starts
nothing for the cluster at its first poll. A machine that is up but cannot reach the coordinator
counts as asleep, and its command is run: like any rule's, it must do nothing then.

The messages are signed both ways with the machine's key (HMAC-SHA256) and hold a time: one that was
recorded and is played back is refused, as is one from a clock more than 30 s off, so the machines
need NTP. They are not encrypted, and hold only the counts. Open the port to the machines alone, for
example `sudo ufw allow in on tailscale0 to any port 8590 proto tcp`.

In the scaler's log, `kind=cluster_listening`, `kind=cluster_awake name=small jobs=0 room=2` when a
machine is heard after a silence, `kind=cluster_drain name=small drain=true` and `false`, and
`warn: kind=cluster_beat_refused` for messages with no machine's key. In the runner's, `cluster: the
coordinator hears this machine`, `cluster: drained: this machine takes no new job`, and once each
time it is lost, `warn: kind=cluster_coordinator_lost`. `--once` and `--dry-run` do not listen, and
take every machine of the cluster to be asleep.

### On cowbird (Incus)

cowbird (Ubuntu 26.10, 30 GB) hosts zr-test (`[self-hosted, pre-prod, x86_64]`) and zr-qa
(`[self-hosted, qa, x86_64]`) as Incus VMs in a project of their own, `ci`. Its two other VMs,
zr-svc and zr-test2 (the test VM), are still Multipass VMs; neither runs a runner the scaler
starts.

Incus replaced Multipass for the runner VMs because it does what Multipass could not:

- **memory while the VM runs**: `incus config set zr-test limits.memory=10GiB` adds it to the
  running guest (as memory hotplug; taking it back is slow, so raise it, don't lower it). Multipass
  stops a VM to resize it, which is how a resize hung the scaler's `multipass start`;
- **a plain systemd service**: no snap moving its command out of the scaler's cgroup;
- **instant copies and snapshots** on a Btrfs pool, and `--ephemeral` VMs deleted when they stop,
  for test machines ("A fresh install", above);
- **the official Ubuntu cloud images**, the closest thing to a machine a user installs on.

**Install and set up**, once. The pool is a Btrfs file on the ext4 disk (200 GiB, grown on use),
so copies and snapshots work without repartitioning; the bridge, `incusbr0`, is apart from
Multipass's; the API listens on loopback only:

```sh
sudo apt install -y incus qemu-system-x86 ovmf btrfs-progs genisoimage
cat <<'EOF' | sudo incus admin init --preseed
config:
  core.https_address: 127.0.0.1:8443
networks:
- name: incusbr0
  type: bridge
  config:
    ipv4.address: 10.98.0.1/24
    ipv4.nat: "true"
    ipv6.address: none
storage_pools:
- name: default
  driver: btrfs
  config:
    size: 200GiB
profiles:
- name: default
  devices:
    root: {path: /, pool: default, type: disk, size: 60GiB}
    eth0: {name: eth0, network: incusbr0, type: nic}
EOF
# ufw denies incoming by default, which drops the VMs' DHCP and DNS to Incus and their way out
sudo ufw allow in on incusbr0
sudo ufw route allow in on incusbr0
sudo ufw route allow out on incusbr0
# the runner VMs' project: images and profiles shared with the default project
sudo incus project create ci -c features.images=false -c features.profiles=false
```

Docker on the host does not get in the way once ufw lets the bridge through. A VM that gets no
address (`incus list` shows no IPv4) or cannot reach GitHub is ufw's rules missing.

**The image.** Canonical's image server has no Incus VM images, and linuxcontainers' `images:`
Ubuntu differs from what a user installs (no sshd, AppArmor's user-namespace restriction off).
Import the official cloud image instead, checked against Canonical's `SHA256SUMS`:

```sh
v=26.04    # or 24.04
base=https://cloud-images.ubuntu.com/releases/$v/release
curl -fL --remote-name-all $base/ubuntu-$v-server-cloudimg-amd64-lxd.tar.xz \
  $base/ubuntu-$v-server-cloudimg-amd64.img $base/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
sudo incus image import ubuntu-$v-server-cloudimg-amd64-lxd.tar.xz ubuntu-$v-server-cloudimg-amd64.img --alias ubuntu-$v-official
```

The official image has no Incus agent, so `incus exec` does not work in it and cloud-init is handed
over on a disk (a `cidata` device, made with `genisoimage`'s `mkisofs`). The VMs' cloud-init makes
the user you ssh in as, and, for zr-test and zr-qa, lifts Ubuntu's user-namespace restriction as
the Multipass VMs did:

```yaml
#cloud-config
users:
  - name: zrtest
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - ssh-ed25519 AAAA... zr-test
packages:
  - openssh-server
write_files:
  - path: /etc/sysctl.d/60-zr-userns.conf
    content: |
      kernel.apparmor_restrict_unprivileged_userns=0
runcmd:
  - sysctl --system
```

**A runner VM.** `boot.autostart=false` keeps it off after the host reboots: the scaler starts it
when a job needs it.

```sh
sudo incus init ubuntu-26.04-official zr-test --project ci --vm \
  -c limits.cpu=6 -c limits.memory=10GiB -c boot.autostart=false \
  -c cloud-init.user-data="$(cat zr-vm-cloud-init.yaml)"
sudo incus --project ci config device add zr-test cidata disk source=cloud-init:config
sudo incus --project ci start zr-test
sudo incus --project ci list -c n4s      # its address on 10.98.0.0/24
```

Then install the runner in it as on any machine, and, for the pool, the idle exit and its drop-in
(here the names of `deploy/runner.preprod.env.example`'s pre-prod instance; use the VM's own):

```sh
# in zr-test and in zr-qa
echo RUNNER_IDLE_EXIT=15m | sudo tee -a /etc/zig-runner-preprod.env   # the instance's env file
sudo install -D -m 0644 zig-runner-idle-poweroff.conf \
  /etc/systemd/system/zig-runner-preprod.service.d/idle-poweroff.conf
sudo systemctl daemon-reload && sudo systemctl restart zig-runner-preprod
```

A VM without Docker has nothing that sets the FORWARD policy to drop, and the runner warns that it
is ACCEPT (the README's "What the machine needs"). zr-test sets it before the runner starts, with a
unit of its own, the README's two `nft` lines as a file:

```sh
# in the VM
printf 'table ip filter {\n\tchain FORWARD {\n\t\ttype filter hook forward priority filter; policy drop;\n\t}\n}\n' |
  sudo tee /etc/zr-forward-drop.nft
printf '[Unit]\nBefore=zig-runner-preprod.service\n[Service]\nType=oneshot\nExecStart=/usr/sbin/nft -f /etc/zr-forward-drop.nft\n[Install]\nWantedBy=multi-user.target\n' |
  sudo tee /etc/systemd/system/zr-forward-drop.service
sudo systemctl daemon-reload && sudo systemctl enable --now zr-forward-drop
```

**The scaler**, on cowbird itself, as a user whose sudo may start and look at the two VMs and
nothing else (the rules are the two at the top of "The scaler"):

```sh
sudo install -m 0755 zig-runner /usr/local/bin/zig-runner
sudo install -m 0600 deploy/scale.env.example /etc/zig-runner-scale.env      # GH_TOKEN, GH_SCOPE
sudo install -m 0644 deploy/scale.rules.example /etc/zig-runner-scale.rules  # the two rules, named
sudo install -m 0644 deploy/zig-runner-scale.service /etc/systemd/system/    # set User=
echo '<user> ALL=(root) NOPASSWD: /usr/bin/incus --project ci start zr-test, /usr/bin/incus --project ci list -f csv -c s zr-test, /usr/bin/incus --project ci start zr-qa, /usr/bin/incus --project ci list -f csv -c s zr-qa' |
  sudo tee /etc/sudoers.d/zig-runner-scale.new && sudo chmod 0440 /etc/sudoers.d/zig-runner-scale.new &&
  sudo visudo -cf /etc/sudoers.d/zig-runner-scale.new && sudo mv -f /etc/sudoers.d/zig-runner-scale.new /etc/sudoers.d/zig-runner-scale
sudo systemctl daemon-reload && sudo systemctl enable --now zig-runner-scale
journalctl -u zig-runner-scale -f
```

`visudo -c` before the `mv` keeps a typo out of sudo's configuration; `mv -f`, because `mv` asks
before it replaces a file of mode 0440.

**Day to day:**

- `sudo incus --project ci list` shows the VMs, their state and addresses;
- `sudo incus --project ci config set zr-test limits.memory=12GiB` gives a running VM more memory,
  with no pause (`free -g` in the guest shows it); CPUs and disks need a stop, under a pause
  ("Pausing a machine for maintenance");
- a throwaway Ubuntu machine: `incus init ubuntu-26.04-official fresh-2604 --vm --ephemeral ...`
  with the `cidata` device as above, deleted by `incus stop fresh-2604`. Names take letters, digits
  and `-`, not `.`.

### What it costs

The first job after the machine powered off waits for it: the scaler's next poll (up to
`SCALE_INTERVAL`), the boot (30 to 60 s for a Multipass or an Incus VM), and the runner's start and registration
(a few seconds), about a minute or two in all, where a machine that was up starts the job at once.
The jobs after it, while the machine is up, start at once. What makes a job fast stays: the native
store (images, layers, cache volumes, the step cache) is on the VM's disk, which a power-off keeps,
so the first job after a boot is as warm as any other; the pre-warm finds it all there. A job queued
just as the machine powers off waits for the next start, a cooldown or a failed start's backoff at
the most (a start of a VM still shutting down fails, and is tried again 30 s later).

### Security

The scaler's token reads the repository's Actions and nothing else ("Actions: read"): it cannot
register a runner, read a secret or change anything. The rules' commands run as whoever runs the
scaler, so the rules file is root's (mode 0644) and the scaler's user may run, through sudo, only
the commands the rules name. The commands do not see the token. A job cannot choose the command: a
pull request can name any labels in `runs-on`, which at most starts a machine a rule names, and
what runs there is the runner's trust gate's to decide ("Environments", above).

## Memory

Four heavy jobs taken at once on razorbill (then on the Dagger engine, capped at 4 GB) filled it,
then the Pi's 2 GB of swap, and the machine thrashed for hours (#126). Two things keep that from
happening again.

**The runner's memory gate**, on by default (`RUNNER_ADMISSION=false` turns it off):

- A runner asks GitHub for a job only while the machine has the memory for it, reserving room for
  the jobs its pool's other runners may be handed at the same moment. It stops while memory
  pressure or swap growth says the machine is struggling. A held runner removes its registration,
  so GitHub gives the job to another runner. Running jobs are never touched.
- It learns what each job (by repository, workflow and name) takes, so a light job reserves less
  than a heavy one once it has run (#144).
- A job is measured in a cgroup of its own. It reserves 256 MB until it has run
  (`RUNNER_NATIVE_MEM_PER_JOB_MB`), as does a runner polling: the job it is handed waits, kept, for
  room for its own estimate once it is named (#361). The runners polling count only the job that has
  waited longest, so small jobs aren't held behind a queue of heavy ones, and a job whose name has
  run for 60 s at most each time starts beside the one waiting if it fits without it (#415).
- A job's estimate is reserved of the machine's memory for its first two minutes, until its use shows
  in `MemAvailable`. Of the jobs' shared total (`RUNNER_NATIVE_MEMORY_TOTAL_MB`), where going over
  means a kill, a job that has run before keeps it, less what it uses now, until it has been that
  big or its steps are over. So a job learned at about the whole total has the pool to itself until
  its peak has passed.
- Pools on one machine share one budget (`RUNNER_SHARED_MEMORY_BUDGET`, on for a root runner): each
  writes what its jobs still ramping up have reserved to `/run/zig-runner/memory-budget`, and every
  gate takes the other pools' live lines off `MemAvailable`, so two pools don't admit a job each
  into the same free memory. The directory must be writable: under `ProtectSystem=strict` the unit
  needs `RuntimeDirectory=zig-runner` and `RuntimeDirectoryPreserve=yes`.
- What jobs took, and how long they ran, is kept across restarts in the native store's directory
  (#407). A pool whose one job could never fit the machine doesn't start, and names the setting
  (#406).
- Where jobs may swap, a job gets a `memory.high` from its estimate, so one that outgrows it is
  slowed in its own cgroup rather than taking its neighbours' memory. All native jobs together stay
  under the machine's memory less a third, with no swap, and one job may have all of that: a job
  is ended only when the jobs' memory is spent. One that can't be held to it doesn't run natively ([docs/native-backend.md](native-backend.md),
  "Bounded jobs").
- The gate sees only its own process's runners: run one pool per machine. The limits, and why they
  are what they are, are in `deploy/runner.env.example` (`RUNNER_MIN_MEM_AVAILABLE_MB` and the
  rest).

### Job priority (#549)

A zig-runner extension that GitHub Actions does not have (shipped as a prototype in v0.35.0; the
extension is named `ZIG_RUNNER_PRIORITY`). A job has a level 0 to 9, named `low` 1, `normal` 4 and
`high` 7. The level comes, first match wins, from a policy file (`RUNNER_PRIORITY_POLICY`), from
the job's own `env: ZIG_RUNNER_PRIORITY` (a literal in a workflow- or job-level `env:`, capped at
`RUNNER_PRIORITY_ENV_MAX`, and at `RUNNER_PRIORITY_DEFAULT` for a job the runner does not vouch
for: on a pool with `RUNNER_TRUSTED_REFS=*` no job's own marker rises above the default, and only
the policy file raises a job), or from `RUNNER_PRIORITY_DEFAULT`. Jobs waiting at the memory gate
start in order of level, rising one level for each `RUNNER_PRIORITY_AGE_SECS` (60 s by default,
per pool: a `low` job reaches the top within 8 minutes); native jobs get `cpu.weight`,
`io.weight` and, for a high one, `memory.low` from the level.

**The policy file's format is experimental** until it has run on real pools (#983
decides, by v1.6.0, whether it stays): its fields, its globs and its first-match order may change
between releases. A level in `ZIG_RUNNER_PRIORITY` and the `RUNNER_PRIORITY_*` settings are not
part of that note.

**Freezing is opt-in and bounded** (`RUNNER_PRIORITY_FREEZE`, off by default): under memory
pressure a lower native job's steps are frozen (`cgroup.freeze`) for a higher job, for at most
`RUNNER_PRIORITY_FREEZE_MAX_SECS` (90 s) at a time. The runner itself is in no job's cgroup, so
the job's hold and log go on while its steps are paused; a cancel, a timeout or a shutdown thaws
the steps before it signals them.

**A pause does not eat a timeout.** The time a job was paused (on the monotonic clock, all its
pauses added, the one under way included) moves the deadline of the step that was running, and of
the job's `timeout-minutes` where the runner enforces it. A step with `timeout-minutes: 10` that
was paused for 80 s runs out 10 minutes and 80 s after it began, counting only what it ran. The
step's `step-end:` line carries `paused_ms=<ms>` when it was paused, "Set up job" says that a pool
may pause, and "Complete job" says how long the job was paused. What is not extended: the readiness waits of services and image pulls (set-up, before the steps run, so before a pause can happen), and a pre or post script, which has no timeout of its own and no `step-end:` line (its pause is only in the job's total, in "Complete job"). Two limits: a step that began in
the middle of a pause counts only what came after its start, and a job's own `timeout-minutes` on
GitHub is enforced by GitHub itself (it cancels the job through the session, and the job
definition does not carry the limit), so there a pause moves the step timeouts but not the job's;
on Gitea and Forgejo, where the runner enforces the job's limit, both move.

### Listening as a scale set (#231)

**Experimental** until a real pool has also held a job back for memory and renewed the queue's token
(#941 decides, by v1.6.0, whether it stays); the classic runner per slot stays the default.

A classic runner polls GitHub for a job and is handed one before it knows what it is, so the gate
can only hold a job it already owns. With `RUNNER_SCALE_SET=<name>` the pool listens as a runner
scale set instead, the way GitHub's Actions Runner Controller does: it holds one message session
for the scale set, and tells the service with each poll how many jobs it can hold: the jobs it has,
and how many more it has idle runners and memory for, each at the least a polling runner reserves
(`RUNNER_NATIVE_MEM_PER_JOB_MB`).

On github.com (and newer GitHub Enterprise Servers) that number is the only say the pool has. The
service assigns jobs to the scale set up to it and says so ("scale set '<name>' was assigned job
…"); it offers none first, and its count of the jobs assigned decides how many runners are
needed, as it does for ARC (actions/scaleset#107). The pool makes a JIT runner for each job it has
no runner for. Any runner of a scale set may be given any of its jobs, so the job waits at its
runner's memory gate for its own estimate, as a classic runner's does.

Older Enterprise Servers instead tell the listener of each queued job (repository, workflow, job
name, event) before any runner takes it, and the gate decides before the job is acquired:

- Each job waits in a line ranked by its priority (the policy file, else `RUNNER_PRIORITY_DEFAULT`;
  a job's own `ZIG_RUNNER_PRIORITY` is not known before it is acquired), rising with age as at the
  memory gate. In that order the gate offers each the room its learned estimate asks for, the
  most an unseen job may take until it has run. A job that fits is acquired, a JIT runner is made
  for it, and it runs as any other job: the broker session, renewal, cancellation and the result.
- A job that does not fit is not acquired: it stays in GitHub's queue, said once ("waits in
  GitHub's queue for room in memory"), and is offered again as jobs end or memory frees. The first
  one waiting keeps its room from smaller jobs behind it, so it is not starved by them. When nothing
  runs or is about to, a job is acquired even if it doesn't fit, as at the gate (#406).
- The trust gate decides at the job's start, as before: a job the runner would refuse is acquired
  at the least any job reserves, and then refused before any step runs.
- An expired session is refreshed or made anew. A stop deletes the session. A session held by
  another process stops the pool, exit 1 (configuration): only one may listen as a scale set.
- The scale set is made, in `RUNNER_GROUP_ID` with the labels in `RUNNER_LABELS`, the first time the
  pool listens; workflows say `runs-on: <name>`.

It uses the credential the runner registers with, `GH_TOKEN` or a GitHub App (`GH_APP_ID`,
`GH_APP_PRIVATE_KEY_FILE`); no App is needed. For a repository, a fine-grained token or App needs
Administration read and write (a classic token, `repo`); for an organization, Self-hosted runners
read and write and Administration read (a classic token, `admin:org`). It has run against
github.com with a token, for a repository; not yet for an organization or with an App. Its requests show in the
`request:` lines like the others, with no token in them. `--dry-run` says
the scale set it would listen as.

### Choosing jobs on Forgejo (#231)

A Forgejo pool can choose its jobs by memory too, without a scale set: with
`RUNNER_FORGEJO_JOB_PICK=<scope>` and `RUNNER_FORGEJO_PEEK_TOKEN` each runner looks at the jobs
waiting for its labels (Forgejo's API), offers them to the gate oldest first as the listener does,
and takes the first that fits by its handle. A job that does not fit stays on the instance for a
runner that has room ("waits on the instance for room in memory", said once); lighter jobs may pass
it until it has waited `RUNNER_PRIORITY_AGE_SECS`. Anything wrong with the look makes that round a
plain fetch, so no job waits on it. docs/GITEA.md, "Choosing jobs by memory", has the scopes and
the token.

### Registering with a registration token

`RUNNER_GITHUB_REGISTRATIONS=true` registers on GitHub as actions/runner's `config.sh --url <scope>
--token <token>` does (#899), with no `GH_TOKEN` and no GitHub App, so nothing on the machine can
manage the repository's runners:

1. Each slot of the pool takes a runner it registered before, kept in
   `RUNNER_STATE_DIR/github-registrations-<RUNNER_NAME_PREFIX>/`: one file per runner, mode 0600,
   each locked by the slot that runs as it. It says `runner '<name>' (id N): registered before`.
2. A slot that finds none free registers one with `RUNNER_GITHUB_REGISTRATION_TOKEN`:
   - `POST /actions/runner-registration` (`RemoteAuth <token>`), which says GitHub's flow and
     gives the Actions service's URL and a token for it (never logged);
   - a key made for the runner with `openssl genpkey`;
   - on the runner-admin flow, `POST /actions/runners/register` with its name, labels, group and
     public key;
   - on the pipelines flow, which github.com still answers some repositories with, the Actions
     service's `_apis/distributedtask/pools` for the pool of `RUNNER_GROUP_ID` (the default group's
     when it is 1), then `.../pools/{id}/agents` with the runner and its public key, as
     actions/runner's `config.sh` does.
   
   It saves what GitHub gave (the files a JIT config holds) and says `registered runner '<name>' (id N)
   from the registration token`.
3. From then on the runner signs in with its own key, as a JIT runner does. It stays registered
   between jobs and across restarts; no cycle removes it.

The token lasts an hour and is read only by a slot with no runner, so it can be emptied after the
first start.

What the mode cannot do, since nothing on the machine can manage the repository's runners:

- **Grow after the hour.** The pool's size is the runners registered while the token was good. A
  bigger `RUNNER_COUNT` later needs a new token for the new slots; until then they stop with
  `err=NoRegistrationToken`.
- **Make a runner per job.** The runners stay registered between jobs, as actions/runner's do, so a
  job runs on a runner that ran others. JIT and ephemeral runners need `GH_TOKEN` or an App.
- **Replace or remove a runner.** There is no `config.sh --replace` or `remove`: remove it in the
  repository's or organization's runner settings and delete its file.
- **Scale sets.** `RUNNER_SCALE_SET` needs the API, and is refused with this mode.

A runner removed on GitHub, by hand or by GitHub after 14 days offline, is refused there. Its slot
logs `github_registration_gone` with the runner's name and stops. Delete its file and give a new
token to register another. Either way the runner then listens on GitHub's broker, as a JIT runner
does. A runner the pipelines flow adds without a broker in its properties (only the old message
queue, which zig-runner does not speak) is refused with `err=PipelinesNoBroker` and its name and id,
for its removal in the settings; a `RUNNER_GROUP_ID` with no pool is `err=PoolNotFound`. Not with
`RUNNER_SCALE_SET`, whose runners are made through the API.

### The health line

While a job runs or waits, the runner logs one `health:` line a minute (`RUNNER_HEALTH_INTERVAL`
seconds, 0 for none): `MemAvailable` and `SwapFree`, memory PSI (`some`/`full` avg10), I/O PSI
(`some` avg10), the load averages, what the gate has reserved (what running jobs are
still expected to take of the jobs' total included), the jobs running and waiting, and for
each running job its name, elapsed time and working set. After a machine drops off, the last
`health:` lines in the journal show what it looked like (`journalctl -u <unit> | grep health:`).

Each `health:` line is followed by the runner process's own, `health: proc rss=… anon=… thr=… fds=…
mounts=… zombies=… heap=…/blocks`: its resident and anonymous memory, threads, open descriptors,
mounts in its namespace, children that exited and were never waited for, and what its allocator has
handed out and not taken back (bytes and blocks). Each job also ends with one `job-end:` line: the
same figures once its teardown ran, and how they changed while it ran (`dheap`, `dblocks`, `dfds`,
`dthr`, `dmounts`). Other jobs of the process change them too, so read them as a trend: a heap,
descriptor count or mount count that only climbs across jobs is a leak
(`journalctl -u <unit> | grep job-end:`). It ends with what the network's rules dropped of the job's
traffic, in packets: `blocked_net` to an address the job may not reach (the private ranges around
the host, cloud metadata; `RUNNER_NATIVE_EGRESS_ALLOW` allows one) and `blocked_host` to the host
itself. A few are common, such as a cloud tool that asks for instance metadata; `?` is a job with no
network of its own (a rootless one without services). `grep -E 'job-end:.* blocked_(net|host)=[1-9]'`
finds the jobs with any. A zombie child is logged as a warning at the job's end.

While no job runs or waits, only the process's own line is logged, `health: proc …`, every 15
minutes (`RUNNER_HEALTH_IDLE_INTERVAL` seconds, or `--health-idle-interval`; 0 for none, and
`RUNNER_HEALTH_INTERVAL=0` turns it off too). It counts from the last health line of either kind, so
growth between jobs shows, and the first one is said when the runner starts, as a baseline.

### Metrics

`RUNNER_METRICS_LISTEN=127.0.0.1:9464` (or `--metrics-listen`) serves the pool's figures to
Prometheus at `GET /metrics` on that IP address and port. Off by default. Each pool on a machine
needs a port of its own; an address already in use is a warning (`metrics_not_listening`), and the
pool runs without. There is no password and no TLS: listen on `127.0.0.1` for a Prometheus on the
same machine, or on the address of a private network whose firewall lets only Prometheus in.

```yaml
# prometheus.yml
scrape_configs:
  - job_name: zig-runner
    static_configs:
      - targets: ["127.0.0.1:9464"]
```

| Metric | What it is |
|---|---|
| `zig_runner_build_info{version}` | 1, with the runner's version |
| `zig_runner_runners{state="busy"\|"idle"}` | the pool's runners, with a job or without |
| `zig_runner_jobs_waiting` | jobs a runner has that wait for room in memory |
| `zig_runner_jobs_total{result}` | jobs ended: `success`, `failure`, `cancelled`, or `runner_error` (the runner gave up on it) |
| `zig_runner_job_duration_seconds` | histogram: from a job's start, once it has room, to its result |
| `zig_runner_job_wait_seconds` | histogram: from the runner having the job to its start |
| `zig_runner_step_cache_steps_total`, `_replayed_total` | steps of jobs with step caching on, and those replayed |
| `zig_runner_memory_available_bytes`, `_floor_bytes`, `_reserved_bytes`, `_pressure_percent` | the machine's available memory, what the gate keeps free, what it has reserved, and memory pressure (PSI `some`, 10 s) |
| `zig_runner_jobs_memory_bytes`, `_limit_bytes` | the running jobs' working sets together, and the most they may take (`RUNNER_NATIVE_MEMORY_TOTAL_MB`) |
| `zig_runner_store_layers_bytes`, `zig_runner_store_disk_free_bytes`, `_size_bytes` | the native store's layers, once a job's end has measured them, and its disk |
| `zig_runner_process_resident_bytes`, `_heap_bytes`, `_threads`, `_open_fds`, `_mounts` | the runner process's own: one that only climbs is a leak |

The counts start again at 0 with the runner. A figure that is not known is left out, and so is the
memory gate's with `RUNNER_ADMISSION=false`. How long a job waited in the platform's queue before a
runner had it is not here: the runner is not told. No label names a repository, a workflow or a job.

A scrape does not hold a job up: one connection is served at a time, for 5 s at most, and an answer
stands for a second. Jobs cannot read the metrics: the runner's firewall drops what a job sends to
the host, on any of its addresses. A rootless runner's jobs may be on the host's own network, so
the setting is refused there. A Dockerfile's `ADD <url>` is the exception, as the runner fetches it
from the host: never from loopback, but from a public address of the machine, and from a private one
with `RUNNER_NATIVE_ADD_ALLOW_PRIVATE`.

### The runner's warnings and errors

The runner's own warnings and errors, on its stderr (the journal), have one format, so that a grep
or an alert can key on it:

```
warn: kind=cgroup_not_removed path=/sys/fs/cgroup/zig-runner/job-7 err=Busy
error: kind=upload_failed job=123 what=job_log name="" detail=NameServerFailure
```

- The line starts `warn:` (something went wrong that the runner worked around, or may repeat) or
  `error:` (the runner or a job's step gave up on it).
- `kind=` follows, a short snake_case name for what happened: the same kind for the same event, so
  `grep 'kind=upload_failed'` finds every one.
- The rest are `key=value` pairs. A value with a space, a quote, an `=`, a backslash or a control
  character is double-quoted, with `\"`, `\\`, `\n` and `\xNN` escapes, so a line is one line
  and a value never reads as a key. `err=` is a Zig error's name or a system error's (`Busy`,
  `FileNotFound`), `job=` a check run id, `path=` a path.
- Every warning and error of the runner's own names its kind (`.github/scripts/log-format.sh`
  fails CI on one that does not). Some, by part of the runner:
  - the step store: `store_below_floor` and `store_still_below_floor` (the store's filesystem
    under `RUNNER_NATIVE_MIN_FREE_PCT`, with `free_mib`, `floor_pct`, what was evicted and
    `stuck=held|nothing`), `store_layers_sync_failed`, `store_batch_sync_failed`,
    `store_layer_not_durable`, `store_layers_evicted_after_failed_sync`, `store_unsafe` (an error);
  - eviction: `evict_not_removed`, `evict_sync_failed`;
  - a native job: `job_not_native`, `job_network_failed`, `job_nat_rules_failed`,
    `stale_job_dir_removed`, `host_path_closed`, `device_closed`, `userns_helper_failed`, `tool_cache_not_published`,
    `ip_forward_turned_on`, `forward_policy_accepts`, `iptables_legacy_tables`;
  - the runner's requests: `net_request_failed`, `websocket_failed`, `websocket_send_given_up`,
    `request_refused` (a 403 or 429, with `http=` and `retry_after=`);
  - Gitea and Forgejo: `gitea_log_not_written`, `gitea_bridge_failed`, `gitea_forwarder_not_started`;
  - settings: `config` (with `setting=` and `value=`), `zig_seed` (with `what=`).
- A line from code that is not the runner's (Zig's standard library) and names no kind is
  `kind=<its prefix> msg="…"`: `x: cannot remove /x: Busy` is `warn: kind=x msg="cannot remove
  /x: Busy"`; one with no prefix is `kind=log msg="…"`.

- Name lookups (#522): once a root native job's network exists, the runner asks each nameserver the job gets for
  `github.com`, from a thread inside the job's network namespace (so the query takes the job's veth, NAT and
  forward rules) and off the job's path, and logs `warn: kind=dns_lookup_slow name=github.com ms=3120 rcode=0
  server=100.100.100.100 source=probe resent=0` when the first reply took over 2 s, or `kind=dns_lookup_failed` when the
  reply's `rcode` was an error (`rcode=2` is SERVFAIL) or none came in 5 s (`err=Timeout`, `rcode=?`). As the job's
  resolver does (`timeout:2`), the query is sent again after 2 s with no answer: an answer to that second send is
  `dns_lookup_slow` with `resent=1` (one datagram was lost on the way, as a Wi-Fi link or a home router does now
  and then), and `dns_lookup_failed` means neither was answered. A reply counts only with the query's random id and
  question. The runner's own requests log the same two kinds with
  `source=request` when their `dns_ms` is over 2 s (`ms` is the whole lookup, in the host's namespace) or they end in
  a resolver error (`DnsFailed`, `UnknownHostName`, `TemporaryNameServerFailure`, `NameServerFailure`,
  `HostLacksNetworkAddresses`; with no lookup time the line has `total_ms`). Nothing about the job's resolver
  changes; the thresholds are fixed. A job's resolv.conf holds the host's IPv4 nameservers off the loopback
  (razorbill: Tailscale's 100.100.100.100 only, its IPv6 one is dropped). Rootless jobs have no namespace and no probe.
- The live feed's HTTPS client: `warn: kind=ca_bundle_preload_failed err=..` when the system's CA bundle could not be loaded at the start (or for a renewed client); the client then loads it on its first request, as before.
- Image pulls (#551): `warn: kind=image_tag_reused image=alpine:3.20 digest=sha256:.. status=429 reason=HttpStatus`
  when a native container job's registry could not answer (a 429, a 5xx, the network) and the tag's last known
  digest, still in the store, ran instead of failing the job. A tag is asked about at most once per
  `RUNNER_IMAGE_TAG_TTL` seconds (default 300), by a `HEAD` that Docker Hub does not count; a digest-pinned image
  never. The warning also has `age_s` (seconds since the registry last confirmed the tag) and `moved=false` (always
  false now). A `HEAD` that fails other than with a 429 (a 5xx, no answer) is no verdict: the manifest is asked once,
  and the stored image runs only when that fails too; a 429 on the `HEAD` runs it at once (a GET would count against the
  limit). When a `HEAD` showed that the tag names another digest and the manifest fetch then fails, the stored image
  does NOT run (the tag has moved, so it is not what the tag names): the job fails, saying the tag moved to which digest.
  A cancel, running out of memory and a registry certificate the runner does not accept (unknown issuer, expired, wrong
  name) are never treated as the registry being unavailable, so they never run a stored image.
  `RUNNER_IMAGE_TAG_MAX_STALE` (`--image-tag-max-stale`, seconds, default 86400, 0 never falls back) bounds that cover,
  counted from the last successful manifest or `HEAD`: past it a registry that cannot answer fails the job, naming the
  registry's error (`HTTP 429`, ...) and how long ago the stored image was confirmed, so a deleted or replaced tag is not run
  for ever. A day rides out an outage or a rate limit's window and a weekend's neglect, and bounds a CVE-fixed tag's life.
  A `HEAD` that confirms the tag also says so in the job's "Set up job" (`Image: from the native store; <tag> is still
  <digest>: the registry confirmed it by a HEAD`). See docs/native-backend.md.
- Bridge option (#616): `warn: kind=bridge_no_linklocal_learn_unsupported bridge=zr0 err=OPNOTSUPP` (or `INVAL`),
  once per job network made, when the kernel (before 5.12) cannot set `no_linklocal_learn` on the jobs'
  bridge. The job's network is made anyway: each job port already learns nothing, which is what stops a
  job's link-local frames from filling the bridge's table; the option is the second layer.
- Link-local frames (#642): `warn: kind=netdev_linklocal_drop_unsupported slot=3 err=AFNOSUPPORT` (or `OPNOTSUPP`,
  `NOENT`), once per job network made, when the kernel has no nftables netdev family
  (`CONFIG_NF_TABLES_NETDEV` off), so the job's port has no ingress rule dropping frames to link-local group
  addresses. The job's network is made anyway: the runner's `ip` table drops what `zrh*` sends the host's
  stack in IPv4, and the port has IPv6 off.
- GitHub's rate limit: `warn: kind=github_rate_limited what=registration http=403
  until=2026-12-14T11:00:01.000Z wait_s=1834 message="API rate limit exceeded for user ID 1."
  action=...` when a runner-management call (`what=registration`, `runner_removal`, or the GitHub
  App's `app_token` at the start) finds the token's REST budget spent. GH_TOKEN's 5000 requests an
  hour are its user's, shared with every other tool that uses the same user. GitHub says so with a
  403 or 429 and `x-ratelimit-remaining: 0` (the runner waits until `x-ratelimit-reset`), a
  `retry-after` (a secondary limit), or a message naming the rate limit (a minute). The runner
  waits, an hour at most, then asks again; a stop ends the wait at once. It is not a refusal: no
  `github_registration` error, no permissions hint, and the runner does not exit. A 403 without
  those signs is a refusal: `error: kind=github_registration err=GithubRejected http=403` and
  `kind=github_registration_hint` naming the permission the token needs, and the runner exits 2,
  which systemd does not restart (`RestartPreventExitStatus=1 2`).
- `info` lines (`info(scope): …`) and the lines with formats of their own are not warnings and
  keep them: `health:`, `job-end:`, `step-end:`, `request:`, and the plain `job N: …` progress
  lines. What a job's log shows to the user (GitHub's `##[warning]`, an action's `Warning:`) is
  the job's, and stays as GitHub shows it.

`journalctl -u <unit> -o cat | grep -E '^(warn|error):'` lists them all (`-o cat` leaves out the
journal's own date and unit before each line); `grep ' kind=zombie_children '` finds one kind.
Add `-p info` to search the runner's own lines only. The output of steps is in the same journal, as
`[job N step M stdout] …`, at the level `debug`, and the runner's lines are at `info`; journald
applies its rate limit (`RateLimitBurst=` in journald.conf) to each of the two by itself, so a step
that prints a great deal leaves the runner's lines alone. A journald set to store less than `debug`
(`MaxLevelStore=`) keeps no step output; the job's own log on the forge has it all the same. Away
from the journal (a terminal, a container's log) the lines are the same without a level. A long line
of a step is shown there in pieces of 8 KiB, each with the `[job …]` prefix.

Each job starts with a line that says whose it is: `job acquired: 4 steps repo=o/r event=push
ref=refs/heads/main sha=…`, quoted as above.

### Reading a leak report

A release binary keeps, for each allocation, the last 8 frames of the stack that made it, and
checks at exit that everything was freed (`SafeAllocator`). `RUNNER_ALLOC_TRACE_FRAMES` (0 to 32)
keeps another number of frames, 0 none; the 8 cost no CPU that could be measured
([BENCHMARKS.md](BENCHMARKS.md), "Allocation stacks"). Memory still held at exit is a leak, said in
one line per block:

```
error: kind=SafeAllocator exe_base=0x5603e2600000 msg="leaked [addr: 7f2c40001010, len: 24 (0x18) align: 1] allocated at: \n???:?:?: 0x5603e27b0767 in ??? (/proc/self/exe)\n???:?:?: 0x5603e27b7e53 in ??? (/proc/self/exe)"
```

The binary is stripped, so the frames are addresses. The executable is loaded at a random address
each run, `exe_base`; an address less `exe_base` is where the code is in the file. Each release
after v1.2.0 has the binaries' debug info beside them, `zig-runner-linux-<arch>.debug` (in `SHA256SUMS`, so
checked and attested as the binaries are), made from the same build as the binary:

```sh
tag=v1.2.3 arch=x86_64 # or aarch64
gh release download "$tag" --repo Open-Blue/zig-runner --pattern "zig-runner-linux-$arch.debug" --pattern SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
line=$(journalctl -u zig-runner -p info | grep -m 1 'kind=SafeAllocator')
base=$(grep -o 'exe_base=0x[0-9a-f]*' <<<"$line" | cut -d= -f2)
for a in $(grep -o '0x[0-9a-f]* in' <<<"$line" | cut -d' ' -f1); do printf '0x%x\n' $((a - base)); done |
  addr2line -f -i -p -e "zig-runner-linux-$arch.debug" 2>/dev/null
```

which prints each frame's function, file and line (`main.main at runner/src/main.zig:190`;
`(inlined by)` for a call the compiler inlined). The debug file must be the release's that is
running (`zig-runner --version`): another's addresses mean other code. binutils' `addr2line`
reads either architecture's file; its `DWARF error` lines are about musl's own objects and can be
ignored. A panic's stack has the same kind of addresses; take `exe_base` from a leak line of the
same process if there is one. The binary does not name its debug file, so that it is the same
bytes wherever it is built (docs/CI.md, "Binaries (same as zig build)"); give it to a debugger:
`gdb -e zig-runner-linux-$arch -s zig-runner-linux-$arch.debug`.

### The step-end and request lines

Two more kinds of line say where a job's time and resources go (`journalctl -u <unit> | grep
step-end:`). Both are `key=value`, space separated; sizes are in bytes, times in milliseconds to a
tenth, and `?` is a figure that could not be read.

Each step ends with one `step-end:` line, logged with the job's `native phases`:

```
step-end: job=<check_run_id> step=<n> name='<display name>' result=<success|failure|cancelled|skipped> wall_ms=.. cpu_ms=.. mem_peak=.. io_read=.. io_write=.. majflt=.. minflt=.. spawn_ms=.. namespaces_ms=.. overlay_ms=.. binds_ms=.. root_ms=.. exit_ms=..
```

A native step's figures are what its cgroup gained between the step's start and its end:
`cpu.stat`'s `usage_usec` (`cpu_ms`), `memory.peak` (`mem_peak`), `io.stat`'s `rbytes` and `wbytes`
(`io_read`, `io_write`), and `memory.stat`'s `pgmajfault` and `pgfault` (`majflt`, `minflt`).
`memory.peak` is reset when the step starts where the kernel allows it (Linux 6.12 and later);
elsewhere it is the peak since the job started and the line ends with `peak_scope=job`. `io_read`
and `io_write` are `?` where the cgroup has no io controller. The six `*_ms` fields are the step's
samples of the same phases `native phases` shows (its helper's start, namespaces, overlay, binds,
root and exit); a step replayed from the store has none, so they are 0.0. A step skipped has
`wall_ms=0.0` and `?` for the rest. A quote in the name is shown as `"` and a control character as a
space.

Each HTTP request to GitHub, Gitea or Forgejo makes one `request:` line,
written when it ends:

```
request: host=<host> method=<GET|POST|..> path=<path> status=<code|error name> dns_ms=.. connect_ms=.. tls_ms=.. ttfb_ms=.. total_ms=.. bytes_in=.. retry=<n> reused=<0|1> rl_remaining=.. rl_limit=.. rl_reset=<unix s> rl_resource=..
```

`host` has the port when it is not the scheme's. `status` is the HTTP status, or the error that ended
the request (`Timeout`, `ConnectionRefused`, ...). `dns_ms`, `connect_ms` (the TCP connect) and
`tls_ms` are of a new connection and 0.0 for a reused one (`reused=1`); `ttfb_ms` runs from the
request being written to its response's head, which for the broker's long poll is the wait for a
message; `total_ms` is the whole request to the last byte. `bytes_in` is the body, decompressed.
`retry` is 0 for the first attempt, then 1, 2, ... for each time the runner sent the request
again (a connection the server had closed, a timeout, a stale certificate clock). A redirect's
every hop is a request. `rl_*` are the `x-ratelimit-*` headers, `?` when absent. A 403 or 429 also
logs a warning with the response's `retry-after`. The calls that go through `fetch` (the GitHub
App's and the OAuth token's) have `?` for everything but the status and `total_ms`.

The line never holds a token, a query string or a body: the path is cut at its `?`, and each
segment that could be a secret is shown as `*`. A segment stays when it is at most 40 bytes of
letters, digits, `.`, `_`, `-` and `~` and does not look like a credential: it is replaced when it
holds anything else, starts as a token does (`ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `github_pat_`,
`eyJ`, `glpat-`), or is 20 bytes or more of letters and digits holding both, without a `.`, unless
it is a UUID. Numbers, names, UUIDs and endpoint names (`generate-jitconfig`) stay.
`RUNNER_LOG_REQUESTS=0` turns the lines off (on by default).
