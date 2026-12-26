# The scaling study on kingfisher (#528)

Where each runner stops scaling on one larger machine: zig-runner, actions/runner, act_runner and
forgejo-runner, the same work on each. This page is the run plan and the commands for the window.
The harness lives in the companion `runner-bench` repository (`tools/scale/pools.sh`,
`tools/scale/study.py`; `docs/kingfisher-study.md` there). It ran on 2026-12-25: the results are
under "Results", and what the run found in the harness and in zig-runner's tests under "What the
run found".

## The machine

kingfisher, as read on 2026-12-21 (`lscpu`, `free`, `df`, `lsblk`, `systemctl status`):

- **CPU:** Xeon E5-2697A v4, Broadwell-EP, 16 cores / 32 threads, 2.6 GHz base, 3.6 GHz turbo, one
  NUMA node.
- **Memory:** 64 GB (60 GiB to Linux), no swap.
- **Disks:** two SATA SSDs. `sda` (1 TB) holds `/var/lib/zig-runner` (196 GB, 169 GB free) and
  `/srv/projects`; `sdb` (447 GB) holds `/` (98 GB, 21 GB free) and so `/var/lib/docker`.
- **Network:** Wi-Fi (`wlp2s0`). The Ethernet port `eno1` has no carrier.
- **OS:** Ubuntu 26.04.1, kernel 7.0.0-44.
- **What else runs:** the production pools (`zig-runner`, `zig-runner-preprod`), `gitea-runner`
  (LeagueManager's staging deploys), ClickHouse (2.7 GB), Docker with the home services (Java,
  Postgres, two Gitea processes, Node, netdata and more). About 11 GB in use with the pools idle.

## What is measured

The questions are the issue's:

1. **Throughput** as concurrency rises: jobs a minute, and queue and run time, for heavy builds
   (`zig build test`: cold, warm, rerun), for the e2e suite's seven small jobs, and for a mix.
2. **The first limit for each runner**, and how it shows: CPU, memory (the memory gate holding jobs
   back, against the OOM killer), disk (iowait, syncfs and fsync times), the network and DNS, or the
   forge's API (rate limits on registration, acquiring jobs, log uploads).
3. **zig-runner at high concurrency:** the memory gate's reservations against what jobs use, the
   store (deferred sync, eviction, the collector), and the runner process's own growth.
4. **The same work on every runner**, on the same hardware, commits and harness.
5. **Whether the scale-set API (#231) is worth doing**, once registration and job requests at high
   concurrency are measured.

Five kinds, one live at a time:

| Kind | Runner | Against | Label |
| --- | --- | --- | --- |
| `zr-gh` | zig-runner v1.2.0, native | GitHub: a private test repository | `bench-zrn` |
| `gha` | actions/runner 2.339.1 | GitHub: the same repository | `bench-gha` |
| `zr-fj` | zig-runner v1.2.0, native | a throwaway Forgejo 15.0.14 on kingfisher | `bench-zrf` |
| `act` | gitea-runner 6.2.1 (act_runner, renamed) | the same Forgejo | `bench-act` |
| `fj` | forgejo-runner 13.3.0 | the same Forgejo | `bench-fj` |

The workloads are runner-bench's `vs-hosted.yml` (this repository's CI test steps: checkout,
Install Zig, `zig fmt --check`, `zig build test`, at one commit for every kind) and `e2e.yml` (the
seven jobs of the end-to-end suite: tool cache, a service, a `docker://` step, a JavaScript action,
the file commands, a masked secret, the step cache). The Forgejo copies are generated from the same
files: only the label, the action URLs and the zig-runner mirror differ.

How each runner runs the work:

- zig-runner and actions/runner run every step on the host. act_runner and forgejo-runner run e2e in
  a job container (the only mode in which they honour `services:` and `docker://`), on the host's
  network, and the build on the host.
- Every runner runs its jobs as root, as kingfisher's pools do: the test suite skips its root-only
  tests otherwise, and a non-root runner's `zig build test` would be less work.
- Each series starts cold: the kind's store, caches and work directories are deleted, and a runner
  that holds a registration registers again. Every run has a nonce of its own, so nothing is
  replayed across steps, kinds or repeats; `build:rerun` replays on purpose and is zig-runner's
  alone.

What each step records, into one directory per series:

- each job's created, started and completed times (so queue and run time) and its conclusion, from
  GitHub's or Forgejo's API;
- host CPU (busy and iowait), memory, PSI, the disk's busy time, latency and queue depth, the
  network interface, every second, and an fsync probe on the state disk;
- the cgroups of the pool, of the study's job slice, of `system.slice` and of the Forgejo
  container;
- the runner's journal: for zig-runner, `job-end:`, `health:`, `health: proc`, `native phases`,
  `step-end:` and `request:` lines, which hold the gate's reservations, the process's growth and
  every API call's latency and rate-limit headers;
- the preflight checks and the replay check.

### Steps

| Workload | Steps (runs in flight) | Jobs in flight at the top |
| --- | --- | --- |
| build (cold, warm) | 1, 2, 4, 8, 12, 16, 24 | 24 |
| e2e | 1, 2, 4, 8 | 56 (7 a run) |
| mix | 1, 4, 8, 12, 16 (e2e runs, and a build for every four) | 116 |

Each pool has 64 slots. A step holds until every slot has finished a run, then 300 s more; it stops
on more than 20% failed jobs or a queue time that keeps rising. An idle minute before the first step
is the baseline the limits are judged against.

## Capacity, estimated for 16 cores and 64 GB

The plan's estimate was for 18 cores and 64 GB with nothing else on the machine: about 18 to 20
heavy builds at once, memory first. Redone for kingfisher, from what has been measured:

- A cold `zig build test` takes 233 s alone on kingfisher, a new commit 102 s (BENCHMARKS.md).
- About 100-120 s of a cold build is Zig compiling its build runner on one core.
- A build's compile is the same few processes whatever the cores. Its tests run one shard a CPU,
  sized to the memory the job may use (128 MB a shard, 512 MB under ThreadSanitizer).
- On the Pi a `zig build test` peaked at 2.5-3 GB.
- On zr-test2 (4 vCPUs) the harness test measured one build's CPU time and peak (below).

| Limit | Builds at once where it shows | Why |
| --- | --- | --- |
| CPU, cold builds | about 6-10 | 32 threads are about 20 cores of throughput. A cold build keeps about 2-3 cores busy on average, as half of it is one core. |
| CPU, warm builds | about 3-5 | A new commit's build is mostly the parallel compile and tests: about 5-7 cores busy for 100 s. |
| Memory gate | about 12-16 | 54 GB is the pool's `MemoryMax` (90%). With the home services' 11 GB left running, about 48 GB is free, and a build holds 3-4 GB at its peak. |
| OOM | not before the gate | The gate admits a job only while its learned peak fits. |
| Disk | not first | The store's syncs and the tests' fsyncs on a SATA SSD show as fsync latency, most likely from 8 builds on. |

So on kingfisher **CPU, not memory, is the first limit for builds**, at about half the plan's
figure. Throughput should still rise past the CPU knee, with run times climbing, until the gate
holds jobs back at 12-16.

For small jobs the expected first limits differ by kind:

- **zr-gh, the GitHub API.** Every zig-runner job on GitHub costs two REST calls: a
  just-in-time registration and its deletion. A token's 5,000 calls an hour are about 2,500 jobs an
  hour, or 40 a minute. With e2e jobs of 10-20 s that is reached near 8-12 jobs at once. A personal
  token is also shared with the driver's own `gh` calls when it is the same user. The run used a
  personal token all the same (no App: #899) and did not meet the limit: e2e's four steps were
  about 1,500 jobs in 30 minutes, under an hour's 5,000 calls. A longer step would; that is what
  question 5 (#231) needs, as the scale-set API registers once per scale set, not once per job.
- **gha, no API limit.** Persistent runners make no REST call per job. They are expected to meet
  memory and CPU of 64 listener processes, and Docker for the service and `docker://` jobs.
- **The Forgejo kinds, Forgejo itself.** It is capped at 2 CPUs and runs on SQLite, so a
  forge-bound knee is expected before a runner-bound one. Its cgroup is sampled, so it is visible
  as such.
- **The network.** Wi-Fi is the link. Checkouts, Zig's download into an empty tool cache, and image
  pulls go over it. Ethernet on `eno1` for the window would take it out of the results.

These figures are estimates; the study replaces them.

## The harness, tested small

*2026-12-21 and 22, zr-test2 (KVM guest, 4 vCPUs of a Ryzen 5 PRO 4650U, 6 GB, Ubuntu 26.04).* The whole
chain at 4 slots per pool, against a throwaway Forgejo on the VM's loopback, for the three kinds that
need no GitHub registration: zig-runner (`zr-fj`), gitea-runner (`act`) and forgejo-runner (`fj`).
Each kind: e2e at steps 1 and 2 (7 and 14 jobs over 4 slots), and a warm build at step 1; a 30 s hold
and a 10 s baseline. The load preflight was overridden (other agents' builds had just finished), so
the series are marked INVALID, as they must be.

| Kind | e2e step 1 (14 jobs) | e2e step 2 | warm build, step 1 |
|---|---|---|---|
| `zr-fj` | 12 of 14 pass | 30 of 35 pass | 0 of 2 pass |
| `act` | 14 of 14 pass, queue p50 3 s | 49 of 49 pass, 32 jobs/min | 1 of 2 pass (897 s); the other failed in the test suite |
| `fj` | 14 of 14 pass, queue p50 2 s | 28 of 28 pass, 24 jobs/min | 0 of 4 pass: `Cannot find: node in PATH` (fixed below; the fix not yet rerun) |

Every series wrote what it should: per-job times from Forgejo's API, about one sampler line a
second (host, disk, network, PSI, the pool's and Forgejo's cgroups), the runner's journal, the
preflight checks and the replay check (zig-runner's journal shows no replays across nonces). For
zig-runner the journal held a `job-end:` line for every job and the `health:` lines. The e2e
service job ran several copies at once on every kind, now that its port is any free host port.

What the small run found, and what was done:

- **zig-runner v1.2.0 cannot check out from a Forgejo on the host's loopback.** Every `zr-fj`
  failure is `actions/checkout` of the zig-runner mirror: `Failed to connect to 127.0.0.1 port
  3300`. The runner rewrites `github.server_url` to the bridge's address (`gitea/reach.zig`), but
  `GITHUB_SERVER_URL`, which checkout reads, comes from the task's context unchanged, so the job
  dials its own loopback. The jobs that do not check out (service, docker, js, files, secret,
  cache) pass. The study therefore puts Forgejo's ROOT_URL on kingfisher's tailnet address (a
  port-scoped address the runner opens), not on loopback; the bug wants an issue of its own.
- forgejo-runner has no Node of its own for host-mode jobs, and Ubuntu has none: `pools.sh
  install` now puts Node 24.22.3 (SHA-256 pinned, the job image's) in `/opt/zrb/node` on the PATH
  of the act and fj units alone.
- `pools.sh preflight` died under `pipefail` when `pgrep` found nothing; it failed on zig-runner's
  own pre-warm job right after a pool started, and on an unattended upgrade. It now waits up to
  `ZRB_SETTLE_WAIT_S` (300 s) for both before failing.
- e2e's service mapped `6379:6379`, so two service jobs on one host fought over the port under
  actions/runner, act and fj. It now maps the container port alone and reads the host port from
  `job.services.redis.ports['6379']`.

The build is about 15 minutes on 4 vCPUs here; the warm-build numbers are not comparable across
kinds until `zr-fj` checks out.

Not tested here, by decision: anything that registers on GitHub (`zr-gh`, `gha`). Their commands
were printed by `study.py --dry-run`, and `pools.sh up gha` refuses to start without the trees the
maintainer registers.

## Results

kingfisher, 2026-12-25 (16 cores, 32 threads, 64 GB). Each step kept that many runs going at once;
an e2e run is seven small jobs, a build run one `zig build test` of zig-runner. The runners:
zig-runner v1.2.0 native on GitHub (`zr-gh`) and on Forgejo (`zr-fj`), actions/runner 2.339.1 with
64 slots, act_runner and forgejo-runner (job containers on the host's network, the only mode with
`services:`). The tables are `tools/scale/summary.py`'s, cut to these columns.

### e2e

| Runner | Step | Jobs | Failed | Jobs a minute | Queue p50 | CPU p95 | Pool memory |
|---|---|---|---|---|---|---|---|
| zig-runner, GitHub | 1 / 8 | 133 / 672 | 0 / 0 | 24 / 114 | 1 s | 12 / 24 % | 2.7 / 7.2 GB |
| actions/runner | 1 / 8 | 84 / 714 | 0 / 0 | 14 / 114 | 1 s | 23 / 68 % | 28 / 35 GB |
| zig-runner, Forgejo | 1 / 8 | 196 / 1176 | 0 / 0 | 37 / 211 | 1 s | 16 / 36 % | 2.6 / 2.9 GB |
| act_runner | 1 / 8 | 70 / 441 | 0 / 5 | 12 / 62 | 4 s | 12 / 39 % | 0.2 GB |
| forgejo-runner | 1 / 8 | 63 / 490 | 0 / 0 | 10 / 77 | 1 s | 11 / 55 % | 0.1 GB |

- On GitHub, zig-runner kept up with actions/runner (114 jobs a minute at step 8 for both) on a
  third of its CPU and a fifth of its memory: actions/runner's 64 slots are 64 .NET processes.
- On Forgejo, zig-runner ran 2.7 to 3.4 times the jobs of act_runner and forgejo-runner at step 8.
- act_runner failed 12 service jobs over its steps and forgejo-runner 7: on the host's network
  each job's Redis binds `*:6379`, and two at once collide ("Address in use"). zig-runner gives each
  service a network namespace of its own (#907).

### Warm builds

| Runner | Steps | Clean through | Run p50 | Where it stopped |
|---|---|---|---|---|
| zig-runner, GitHub | 1–12 | 8 (40 jobs) | 72 s | step 12: 8 of 42 failed, every one a test's own timeout at 100 % CPU |
| zig-runner, Forgejo | 1–16 | 4 (20 jobs) | 75 s | steps 8–16: the shared zig-local race (#908, fixed after v1.2.0) |
| actions/runner | 1–2 | 1 (2 jobs) | 1111 s | step 2: two suites collide on host-wide test names (#911) |
| act_runner | 1 | — | 1058 s | 1 of 2 failed: the watch-off thrash test OOM-killed (#912) |
| forgejo-runner | 1 | 1 (2 jobs) | 1012 s | one step only, as actions/runner |

The build times are not like for like, and are not a speed-up to quote: under zig-runner the outer
job is not root, so the suite's root tests skip, and its Zig cache stays between jobs; under the
others the root tests run on the host. What the builds show is where each stops: zig-runner at 12
builds on 32 threads, when the machine is full; the others at 2, when two runs of a suite that
assumes a host of its own meet on one.

## What the run found

In the harness (runner-bench, fixed on `docs/scaling-study`): run numbers that started again at
every step, so a later step's run had an earlier one's nonce and zig-runner rightly replayed it;
`gh api` refusing job logs with terminal escape sequences unless `--allow-escape-sequences`; a
nested job's "Reused from" line taken for the job's own; a wipe that deleted a stopped job's lock
and then failed on its still-mounted network namespace.

In zig-runner: #908 (the shared zig-local cache's `current` moved under a running build, fixed in
#909), the localhost test's `::1` expectation on a host whose hosts file maps `::1` to
`ip6-localhost` alone (#910), the root tests' fixed host-wide names (#911), and the watch-off thrash
test's OOM kill (#912).

## The window

Everything below is for the maintainer. Agents do not register runners on GitHub and do not change
kingfisher. `KF` is your ssh name for kingfisher, and your account there needs to be in the
`docker` group (for the Forgejo container). The steps before "Free kingfisher" do not touch the
production pools.

### Before the window

On the laptop, the test repository with the two workloads and e2e's throwaway secret, and the
harness copied to kingfisher (runner-bench is private, so it goes over ssh, not by `git clone`):

```sh
KF=kingfisher
gh repo create Open-Blue/zr-scaling-study --private --description "Throwaway: #528 scaling study"
git clone https://github.com/Open-Blue/zr-scaling-study /tmp/zss && mkdir -p /tmp/zss/.github/workflows
git -C ~/projects/runner-bench show docs/scaling-study:.github/workflows/e2e.yml >/tmp/zss/.github/workflows/e2e.yml
git -C ~/projects/runner-bench show docs/scaling-study:.github/workflows/vs-hosted.yml >/tmp/zss/.github/workflows/vs-hosted.yml
git -C /tmp/zss add . && git -C /tmp/zss commit -m "The scaling study's workloads" && git -C /tmp/zss push -u origin HEAD:main
openssl rand -hex 16 | gh secret set E2E_SECRET -R Open-Blue/zr-scaling-study
git -C ~/projects/runner-bench archive docs/scaling-study \
  | ssh -t $KF 'sudo install -d -m 0755 /opt/runner-bench && sudo tar -x --no-same-owner -C /opt/runner-bench'
```

zig-runner's GitHub credential for `zr-gh` is a token (`GH_TOKEN`) for the window only, no GitHub
App: the study ran on the maintainer's `gh` token, written to a root-only file and shredded at the
end (a registration-token mode, as actions/runner's `config.sh`, is #899). Then on kingfisher:

```sh
# the pools' tool, the runners (downloaded and checked), the job image of act_runner and forgejo-runner
sudo install -d -m 0755 /opt/zrb && sudo install -m 0755 /opt/runner-bench/tools/scale/pools.sh /opt/zrb/pools.sh
sudo /opt/zrb/pools.sh install
sudo docker build -t zrb-deb -f /opt/runner-bench/tools/forge/job.Dockerfile /opt/runner-bench/tools/forge

# zig-runner's GitHub credential, readable by root alone (from the laptop: the token never lands
# in a file there)
# laptop: { printf 'GH_TOKEN=%s\nGH_SCOPE=Open-Blue/zr-scaling-study\n' "$(gh auth token)"; } \
#   | ssh $KF 'sudo install -d -m 0700 /etc/zrb && sudo install -m 0600 -o root -g root /dev/stdin /etc/zrb/zr-gh.env'

# the throwaway Forgejo, on 127.0.0.1 and kingfisher's tailnet address (its ROOT_URL), on two threads of
# its own, as your user. Not loopback alone: zig-runner v1.2.0's native checkout cannot fetch from an
# instance on the host's loopback (above, "The harness, tested small").
export FORGE_BIND=tailscale FORGE_REGISTRY=0 FORGE_CPUSET=30-31 FORGE_DATA=$HOME/.local/share/zr-forge-kf
/opt/runner-bench/tools/forge-local/forge.sh up
/opt/runner-bench/tools/forge-local/forge.sh token        # the runners' registration token, into a 0600 file
/opt/runner-bench/tools/forge-local/forge.sh api-token    # the driver's API token, into a 0600 file

# the pools' settings: every store on sda (the production store's disk; / has 21 GB free)
printf 'ZRB_STATE=/var/lib/zig-runner/zrb-study\nZRB_FORGE_TOKEN_FILE=%s\nZRB_FORGE_URL=http://%s:3300\n' \
  "$FORGE_DATA/runner-token" "$(tailscale ip -4 | head -n1)" | sudo tee /etc/zrb/pools.env >/dev/null
sudo install -d -m 0755 -o "$USER" /var/lib/zig-runner/zrb-probe    # the sampler's fsync probe, as your user

# the driver runs pools.sh and journalctl through sudo -n, and nothing else
echo "$USER ALL=(root) NOPASSWD: /opt/zrb/pools.sh, /usr/bin/journalctl" | sudo tee /etc/sudoers.d/zrb-study.new >/dev/null \
  && sudo chmod 0440 /etc/sudoers.d/zrb-study.new && sudo visudo -cf /etc/sudoers.d/zrb-study.new \
  && sudo mv -f /etc/sudoers.d/zrb-study.new /etc/sudoers.d/zrb-study
```

Register the actions/runner runners, 64, one per slot, on kingfisher. The token comes from the
test repository's Settings, Actions, Runners, New self-hosted runner, or from the API; it is valid
for an hour. Never paste it in a chat.

```sh
sudo /opt/zrb/pools.sh gha-register --url https://github.com/Open-Blue/zr-scaling-study --count 64   # asks, input hidden
```

or, from the laptop, without the token on a screen:

```sh
gh api -X POST repos/Open-Blue/zr-scaling-study/actions/runners/registration-token -q .token \
  | ssh $KF sudo -n /opt/zrb/pools.sh gha-register --url https://github.com/Open-Blue/zr-scaling-study --count 64
```

### Free kingfisher

kingfisher has no scaler rule today: `/run/zig-runner-scale` exists only on the scaler hosts,
cowbird and rockhopper, whose rules start zr-test, zr-qa and zr-rock. If a rule for kingfisher is
added before the window, pause it on its scaler host:

```sh
sudo touch /run/zig-runner-scale/kingfisher     # on the scaler host, only if the rule exists
```

On kingfisher, stop the runners and ClickHouse; the series are loaded after the window:

```sh
sudo systemctl stop zig-runner zig-runner-preprod gitea-runner clickhouse-server
systemctl is-active zig-runner zig-runner-preprod gitea-runner clickhouse-server   # four lines: inactive
```

A stop waits for the running jobs (up to 15 minutes each). Pre-prod jobs queue meanwhile and are
taken by zr-test, which cowbird's scaler starts. The home services keep running unless you stop
them; the idle minute before each series records what they cost.

### Run it

From the laptop, with Forgejo's API on kingfisher's tailnet address:

```sh
KF_TS=$(ssh $KF tailscale ip -4 | head -n1)
export FORGE_TOKEN=$(ssh $KF cat .local/share/zr-forge-kf/secrets/api-token)
cd ~/projects/runner-bench && git checkout docs/scaling-study
STUDY="tools/scale/study.py --host $KF --machine kingfisher --gh-repo Open-Blue/zr-scaling-study \
  --forge-api http://$KF_TS:3300 --disk sda --disk sdb --net wlp2s0 --fsync-dir /var/lib/zig-runner/zrb-probe --no-load"
$STUDY --results ~/results/kf-scaling --dry-run                    # read the plan: every command it would run
$STUDY --results ~/results/kf-scaling                              # phase 1: e2e, cold and warm builds, the mix
tools/scale/summary.py ~/results/kf-scaling/kingfisher-*            # a first look, without ClickHouse
```

Phase 1 is one ramp per kind and workload: 5 kinds, 4 workloads, about 1-2 hours each with the cold
starts, so two nights; `--kinds` and `--workloads` split it. Choose the phase-2 grid around the
knees (`--repeats 6 --steps e2e=...`; runner-bench `docs/scaling-run.md`).

### Afterwards

```sh
# kingfisher: the study's pools, units, stores and job slice; the probe directory; the job image
sudo /opt/zrb/pools.sh teardown && sudo rm -rf /var/lib/zig-runner/zrb-probe && sudo docker image rm zrb-deb
# kingfisher: the throwaway Forgejo and its data
export FORGE_BIND=tailscale FORGE_REGISTRY=0 FORGE_DATA=$HOME/.local/share/zr-forge-kf
/opt/runner-bench/tools/forge-local/forge.sh down && /opt/runner-bench/tools/forge-local/forge.sh purge
# kingfisher: production back
sudo systemctl start clickhouse-server zig-runner zig-runner-preprod gitea-runner
sudo rm -f /run/zig-runner-scale/kingfisher     # on the scaler host, only if you paused a rule
# kingfisher: the credentials, the sudoers rule, the harness
sudo shred -u /etc/zrb/app.pem && sudo rm -rf /etc/zrb /opt/runner-bench /etc/sudoers.d/zrb-study
# laptop: the actions/runner registrations go with the test repository
gh repo delete Open-Blue/zr-scaling-study --yes
# or keep the repository and delete the runners alone:
gh api repos/Open-Blue/zr-scaling-study/actions/runners --paginate -q '.runners[].id' \
  | xargs -I{} gh api -X DELETE repos/Open-Blue/zr-scaling-study/actions/runners/{}
```

Then load the series
into ClickHouse (runner-bench `tools/ch/load.py load DIR`), run `tools/scale/report.py` and
`compare.py`, put the curves and each kind's first limit in BENCHMARKS.md, and open an issue for
each limit zig-runner should move.
