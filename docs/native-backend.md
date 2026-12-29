# The native step backend

How the runner runs a job's steps itself, with Linux namespaces, overlayfs, cgroup v2 and seccomp.
It began as an alternative to the Dagger engine (BuildKit), and since #727 and #729 it is the only
backend: there is no engine. This is the design as it stands. How it got here, the measurements of
each phase and what each one taught are in git history: `git show 9394a58e:docs/native-backend.md`
is the last version with the full phase log.

## Goal and decision

Each step on Dagger was a `withExec` in an engine session. That cost about 240 ms of wall time and
290 ms of CPU per cold trivial step, and about 95 ms per step replayed from the cache. Natively, a
cold trivial step costs about 33 ms and a replayed one 0.37 ms (laptop, P1 and P2's measurements).

**Decision (2026-10-31): build the full native backend.** "Full" means native covers everything
Dagger did for this runner: run steps, checkout, the step cache and replay, images, cache volumes,
trust scopes, the memory gate, services and Docker actions. For a while it ran beside Dagger, which
took the jobs native could not yet run. **Decision (2026-12): native only.** The Dagger backend was
removed (#727, #729) to cut what the runner takes to maintain; a job native cannot run yet fails,
saying why ("What native does not run yet", below), and closing those gaps is native work.

Native ports, not dependencies: the OCI pull, the layer store and the sandbox are Zig in this
repository. There is no runc, containerd, skopeo or fuse-overlayfs at runtime. External tools are
test oracles only.

## Architecture

### The Backend boundary

The runner has two halves:

- **Job orchestration**: expressions, conditions, `continue-on-error` and timeouts (`Evaluator`,
  `runStep`); the job log, markers, masking and workflow commands (`JobLog`, `redact`); file
  commands and outputs (`Exec.collect`); results.
- **Step execution**: the job's base filesystem and environment, and one exec: run the `sh -c`
  script that `scripts.stepScriptFc` builds on top of what the previous exec left, stream its lines
  into `JobLog`, and return the exit code and `/github/file_commands/all_<n>`.

The native backend implements the second half; the first is shared code, which the tests run
against the backend's fake. The native side lives in `runner/src/native/`: `Backend.zig` is the job
side, `sandbox.zig` one step's sandbox (the runner's own binary started as `zig-runner native-step`,
its spec as one JSON line on stdin, never on a command line, with stdin kept open as its lifeline),
`net.zig` the job's network.

### Starting, and judging each job

- **Start-up.** The native probe runs before the runner registers (`Backend.reprobe`), five tries
  with pauses doubling from 5 s. A machine that still cannot run native steps exits 4 with the
  reason, which systemd and compose restart on.
- **Pre-warm.** The native store is warmed (`loop.Warmer.onceNative`): the default image's
  provisioning and the Zig cache seeds, under the locks a job uses, in a job directory and cgroup
  of its own and through the memory gate. `RUNNER_PREWARM=before-listen` finishes it before any
  runner polls (at most 15 minutes), so a machine added for scaling takes jobs only once warm;
  `RUNNER_PREWARM=false` turns it off. It never keeps a job from memory: it stops when a job waits
  at the gate for room it takes, or when a job's steps run and the machine's or the jobs' memory
  pressure (PSI `full avg10`) reaches `RUNNER_MAX_MEM_PRESSURE`, and goes on once the pool has had
  no job for 30 s (`Gate.jobsNeed`).
- **Jobs.** Each job is checked before it starts (`Backend.unsupported`, `usable`). A job that uses
  something native cannot do fails in "Set up job": "this job cannot run natively: <the reason>
  zig-runner runs steps natively only (its Dagger backend is gone)."
- **Old settings.** `RUNNER_BACKEND=native`, `RUNNER_ENGINE=none` and `RUNNER_DAGGER_NESTING=false`
  are taken with a warning; any other value of them stops the runner at start-up (`DaggerRemoved`).
  The engine's own settings are ignored with a warning (docs/OPERATIONS.md, "The Dagger backend's
  settings").

### What native does not run yet

`Backend.unsupported`'s list, each named in "Set up job" when a job fails on it: a machine whose
probe fails; a job the runner does not vouch for, unless the runner is root and bounds its jobs
(P5); a job that cannot get a cgroup ("Bounded jobs"); on a rootless runner, a job container's
`ports:`, a non-root image `USER` for the steps and the provisioned default image, and `services:`
where the machine lacks what they need ("Rootless"); a container option, volume
or port the native job does not carry out ("Job container options"); a Dockerfile feature the
builder refuses, or a JavaScript action whose runtime cannot be pulled (P7); a service image given
by an expression (P6); and `dagger call` in a step, which needs a Dagger engine. Steps that run
`docker` themselves get the job's Docker API where a pool turns it on ("The job's Docker API"),
which is planned in stages in [docs/docker-api.md](docker-api.md).

## Phases

The design is described by the phases that built it. Each phase landed behind a setting, with the
default unchanged until it was proven. Code comments cite these sections by phase
("docs/native-backend.md, P4").

### P1: the sandbox

A step runs in a sandbox the runner builds itself. "Set up job" says what the job got ("Native
steps: ids 0-65535 are host ids N-N+65535, and the job's network is its own (10.211.1.x on
zr0)").

#### Isolation

On a root runner, each step runs:

- **In a user namespace of the job's own.** Ids 0-65535 map to a range no host user has
  (`RUNNER_NATIVE_SUBID_BASE`, default 1,900,000,000 plus 65,536 per slot: past systemd's container
  range, below its foreign range and below 2^31). The probe refuses a base below 100,000, a range
  past 2^32, and one that overlaps /etc/subuid, /etc/subgid, /etc/passwd or /etc/group. The step's
  root is nobody on the host. The rootfs and the stored layers are seen through idmapped mounts
  (Linux 5.19), not copied per range. Past the slots' ranges come the cache volumes' 65,536 ids,
  then one id per slot that a `docker run -u` user past 65535 maps to (`-u 1001000`, docker-api.md),
  all within the range the probe checks.
- **In a network namespace of the job's own**, shared by its steps and services: its own `lo` and
  ports, a veth on the runner's bridge `zr0` (`RUNNER_NATIVE_SUBNET`, default 10.211.0.0/16, refused
  when it overlaps a host route), NAT out to the internet but not to the networks around the host:
  `forward` drops what a job sends to the private ranges (10/8, 172.16/12, 192.168/16, the shared
  100.64/10 a tailnet uses, link-local 169.254/16 with cloud metadata, Azure's wire server
  168.63.129.16), so a job reaches no router, NAS or other machine on the LAN, unless
  `RUNNER_NATIVE_EGRESS_ALLOW` names it (prefixes; every runner on a host must agree). An allowed
  prefix is reached only out of the host's default-route interfaces, as the internet is: not a
  tailnet peer behind `tailscale0`, nor the host itself; `0.0.0.0/0` turns the block off. Its
  nameservers and the Gitea or Forgejo instance the runner serves stay reachable wherever they are.
  A rootless job without services shares the host's network (below), so none of this applies to it;
  one with services has its own, with the same reach ("Rootless"). The job reaches nothing on the host (`input` drops
  whatever comes from `zr0` and is not a reply) and nothing reaches the job unasked (`output` and
  `forward` drop what goes to `zr0` and is not a reply). Jobs cannot reach each other: each port is
  isolated (`IFLA_BRPORT_ISOLATED`), a per-slot bridge table pins the job's IPv4 address and MAC
  (#603, #616), the ports do not learn or flood unicast, and `zr0` has `no_linklocal_learn`. A
  per-slot netdev table drops link-local group frames, and IPv6 is off on the job's port, `eth0`
  and the bridge, so a job reaches the host's own sockets only through the rules above. The job's `lo` has
  fe80::1 besides ::1, which leads nowhere: with it glibc's `AI_ADDRCONFIG` counts IPv6 as
  configured, as eth0's link-local address makes it on GitHub's runner, so a client's `localhost` is
  ::1 and 127.0.0.1, as a server's is (Node's `listen` and `connect` on `localhost` meet). The
  network is made by a helper (`native-net`) that runs while the job's image and caches are set
  up.
- **DNS**: a resolv.conf made from the host's as Docker makes one: loopback and IPv6 nameservers
  left out (systemd-resolved's upstream list used behind its stub), `options timeout:2 attempts:5`
  unless the host sets them, Google's 8.8.8.8 and 8.8.4.4 when nothing is left. The rules let port
  53 of those nameservers through, out of whichever interface leads there (Tailscale's MagicDNS
  included).
- **Gitea and Forgejo**: the instance's address and port (and the one its tasks name) are opened
  to the job so a checkout works. An instance on the host's loopback is served at the bridge's
  address by a forwarder in the runner, and the host's own INPUT chain gets `-i zr0 -j ACCEPT`
  (ufw's policy drops). The runner's table is replaced whole, so runners of one host that serve
  different instances must be one pool: the last to make the rules decides.
- **Low ports and ping** work without capabilities: `ip_unprivileged_port_start=0` and
  `ping_group_range` are set in the job's namespace only.
- **In mount, PID, UTS and IPC namespaces**, with the overlay as `/` by `pivot_root`, a /dev of six
  nodes plus devpts, shm and mqueue, /proc with runc's masked and read-only paths (a mask that
  cannot be applied fails the step), and /sys read-only.
- **With Docker's default capabilities, `no_new_privs` and Docker's seccomp allow list** (P5).
  The runner user on a root runner keeps its sudo, which reaches only the job's own root, and so do
  services and the Docker API's containers, as in Docker (P6, "Services: setuid and
  no_new_privs").
- **With secrets on a tmpfs.** A script that holds a secret is written to a tmpfs of the step's
  own, so it never reaches the store's disk.
- **With every path resolved inside the overlay** (`openat2(RESOLVE_IN_ROOT)`), by the helper and by
  the runner, so a symlink a step plants never leads them to the host's files.
- **In a cgroup v2 of the job's own** (P4, "Bounded jobs").

Steps run on the host's kernel, as containers do: a kernel bug is a breakout.

#### What a step leaves running

On GitHub a server a step starts (`npm start &`, a database an action sets up) runs until the job
ends, and later steps use it. So a step's sandbox ends with the step only when nothing is left in it:

- **The sandbox stays** when processes do. Its PID 1 is the helper's own (`sandbox.reapAll`), which
  outlives the step's program, and what it left: a later step may stop the server and go on. The steps after it, JavaScript actions included, enter that sandbox
  (`Backend.KeptSandbox`, `sandbox.enterStep`): they see the same files, processes, sockets and
  `/dev/shm`. A Docker action keeps its own container, over the same live files.
- **The step ends when its program does.** Output a process still holds open is waited for until it
  has been quiet for 1 s, and for 5 s at most, GitHub's own limit. What it prints later is dropped,
  and its writes keep working.
- **Nothing is stored or replayed from that step on**: no layer holds a running process. A build
  tool that leaves a daemon (Gradle, `dotnet build-server`) so ends the job's step cache there; its
  own switch for that (`--no-daemon`) keeps it.
- **Memory.** What was left moves to `steps/left` in the job's cgroup, and each later step runs in a
  child of its own beside it. A step that runs out goes as a group, as ever; of what was left, only
  the process that ran out goes.
- **A step that is stopped** takes what it started with it, and leaves what earlier steps started.
- **The job's end** ends it all, before the containers and the network go.

Only on a root runner with a cgroup, on Linux 5.14 or later. Elsewhere a step's processes end with it.

#### Stopping a step

A cancel, a `timeout-minutes` and a runner's stop take one route, `steps.Watch`, which warns the
step before it kills it (#379), as GitHub's runner does (`ProcessInvoker.cs`: SIGINT, SIGTERM
7500 ms later, the kill 2500 ms after that, not configurable).

- **The ladder** runs on `Watch`'s 200 ms tick, on the awake clock, and fits inside the job's
  cancel limit: with less time left it shrinks in proportion, and a job past its limit gets the
  kill alone. A second cancel can shorten a ladder, not lengthen it.
- **Who hears it** differs from GitHub on purpose: every process of the step, not only the entry
  process. The helper forks one short-lived process into the step's PID namespace for
  `kill(-1, sig)`, so a `bash` step's foreground child dies of SIGINT and the shell's trap runs at
  once. The cost: a wrapper that forwards signals (`timeout`, `npm`, `make`) has its child hear
  SIGINT twice, as Ctrl-C in a terminal does.
- **The end** is the lifeline closing: the helper SIGKILLs PID 1 and the kernel kills the whole PID
  namespace, background processes and fork bombs included. `cgroup.kill` is the job's end, and that
  of a step in a sandbox an earlier one left, whose PID 1 has to stay.
- **Freeze** (job priority, below) is thawed before every signal; a frozen process takes none.

#### Rootless

Rootless is for tests and the laptop, off unless `RUNNER_NATIVE_ROOTLESS=1`: without it, a runner
that is not root refuses to start, saying why. A user namespace maps
the runner's user to root, with overlay's `userxattr` (Linux 5.11). Only one id is mapped and steps
share the host's network, so a job container's `ports:`, non-root image users for the steps and the
provisioned default image fail the job ("What native does not run yet"). What a step leaves running ends with the step.
Per-job cgroups need a
delegated cgroup: `systemd-run --user --scope -p Delegate=yes zig-runner ...` with
`RUNNER_NATIVE_CGROUP=self`.

A job with `services:` gets a user namespace and a network of its own when its services start
([rootless-services.md](rootless-services.md), `rootless_net.zig`). A helper
(`native-rootless-net`) makes the user namespace, mapped by `newuidmap` and `newgidmap`: the
job's root is the runner's user, ids 1 to 65535 the first of its range in `/etc/subuid` and
`/etc/subgid`. Services run in it with that range, so an entrypoint that drops to its own user
(postgres's `gosu`) works; steps run in a namespace of their own inside it that maps only root, as
without services. The helper's network namespace has `lo` (with fe80::1 besides ::1, as a root runner's job has it, so a server's and a client's `localhost` meet), slirp4netns's `tap0` for the internet
(`--configure --disable-host-loopback --enable-sandbox --enable-seccomp`, ended by a pipe the
runner holds) and an `output` table (`nft.jobEgress`) that keeps the job to what a root runner's
job reaches: its nameservers, `RUNNER_NATIVE_EGRESS_ALLOW`, not the private ranges nor the host's
own addresses. Services are reached by name and published ports as on a root runner. When the job
ends the helper, as the job's root, removes the services' directories, whose files belong to
subordinate ids; a dead runner's are removed by the next one's sweep through the same helper. A
machine without `uidmap`, slirp4netns, a range for the user, or (where Ubuntu restricts them) the
runner's AppArmor profile fails such a job in "Set up job", naming what is missing; `--check`'s
`services` line says the same ([OPERATIONS.md](OPERATIONS.md), "Rootless runners and services").

Where AppArmor restricts unprivileged user namespaces
(`kernel.apparmor_restrict_unprivileged_userns=1`), the sandbox starts under util-linux's
`unshare` where its profile allows it, or needs the restriction lifted. Ubuntu's narrow
alternative is `deploy/apparmor/usr.local.bin.zig-runner`, a profile that grants `userns` to the
runner binary and nothing else.

#### What the runner needs

As root (the supported mode): `CAP_SYS_ADMIN`, `CAP_NET_ADMIN`, `CAP_SETUID`/`CAP_SETGID`, Linux
5.19 or later, nftables in the kernel (`nf_tables`, `nft_ct`, `nft_masq`, `nft_chain_nat`, and
`nf_tables_bridge` for the per-job pin; `nf_tables_netdev` is best-effort), a default route, a free
`RUNNER_NATIVE_SUBNET` and a writable `/run/zig-runner`. No `nft` or `iptables` binary.
`zig-runner --check` checks these, and the rest below, without a token and changing nothing
([OPERATIONS.md](OPERATIONS.md), "Checking a machine").

What it changes on the host, shared by every runner on it:

- **Slots**: an flock on `/run/zig-runner/slots/<n>.lock` per slot (the veth `zrh<n>`, its address,
  its ids). Every runner on a host must use the same `RUNNER_NATIVE_SUBNET`.
- **Cgroups**: by default under `/sys/fs/cgroup/zig-runner`, with all jobs' limits on it.
- **IPv4 forwarding** is turned on if off, and left on. The runner warns when the FORWARD policy is
  ACCEPT.
- **nftables**: a table of the runner's own, `ip zig_runner`, replaced atomically, plus per-job
  `zig_runner_pin<n>` (bridge) and `zig_runner_ll<n>` (netdev) tables. The host's iptables-nft
  `filter FORWARD` and `DOCKER-USER` chains get `-i zr0 -j ACCEPT` and `-o zr0 -j ACCEPT` at their
  heads so Docker and ufw keep working; the runner's table does the deciding.

**Under `deploy/compose.yaml`**: the runner needs `privileged: true` (or `cap_add: [SYS_ADMIN,
NET_ADMIN]` with `security_opt: [seccomp=unconfined, apparmor=unconfined, systempaths=unconfined,
writable-cgroups=true]`), `network_mode: host`, the store on a volume (overlayfs cannot take an
upper on overlayfs), the host's `/run/zig-runner` bound in, and `cgroup: private`, where the
runner moves itself into a leaf of its own cgroup, as `RUNNER_NATIVE_CGROUP=self` does.

**Under `deploy/zig-runner.service`**: `ProtectSystem=strict` needs `StateDirectory=zig-runner` for
the store and `RuntimeDirectory=zig-runner` with `RuntimeDirectoryPreserve=yes` for the slots'
locks (without Preserve, one unit stopping removes the others' locks). `RestrictNamespaces=`,
`PrivateNetwork=` or a capability set without `CAP_SYS_ADMIN` and `CAP_NET_ADMIN` break it. The
jobs' cgroups need `/sys/fs/cgroup` writable, or `Delegate=yes` with `RUNNER_NATIVE_CGROUP=self`.

#### The rootfs

The runner pulls and provisions the default image itself (P3). Where the build pins one
(`runner/src/steps/provisioned_pin.zig`), a job in the default image pulls the pre-provisioned
image the "provisioned image" workflow built instead
(`ghcr.io/open-blue/zig-runner-base:<fingerprint>-<24.04|26.04>-<root|runner>@<digest>`). How much that saves
depends on the disk, since unpacking writes 1.2 GB: a small job on an empty store took 20 s instead
of 37 s on a fast disk, and 51 s instead of 56 s on a VM with a slow, shared one, where rounds
varied by more than that (medians of 3, 2026-12-28). It also needs no Ubuntu mirror. Its fingerprint is `sha256(base image, "\n", script, "\n", layout)[:12]`,
taken from the runner binary itself, so `set_up.zig` holds the only copy of the script. A failed pull is said in
"Set up job" and the base is provisioned with apt as before. `RUNNER_PROVISIONED_IMAGE=false`
never pulls it.

`RUNNER_NATIVE_ROOTFS` overrides both with a directory the operator made
(`zig-runner --provision-script` prints the script; `.github/scripts/e2e/e2e.sh rootfs` does it).
To change it, rename a new directory over the old one between jobs, or touch
`.zig-runner-provisioned` in it after an in-place change: the store's layers are keyed on the
rootfs's fingerprint (`Store.rootfsFingerprint`).

#### The default image's tools

There is one for Ubuntu 24.04 and one for 26.04, and a job gets the one its label names
(`steps/ubuntu.zig`, `loop/job_image.zig`; [OPERATIONS.md](OPERATIONS.md#which-ubuntu-a-job-runs-on)).
The provisioning installs what workflows written for `ubuntu-latest` most often call without a
setup action: the apt packages in `set_up.provision_packages` (git, build-essential, Python, psql,
jq, curl and the like, and the dev libraries below), and the tools below, which the Ubuntu archive has no current version of.
Each is the version GitHub's image of that release lists (actions/runner-images 20261129.29.1 and
20261214.36.1), downloaded from its vendor and checked against a SHA-256 written in `set_up.Tools`,
for amd64 and arm64:

| Tool | On 24.04 | On 26.04 | From | Where |
|---|---|---|---|---|
| Node.js (`node`, `npm`, `npx`, `corepack`) | 22.23.5 | 24.24.0 | nodejs.org tarball (SHASUMS256.txt, signed by a release key) | /usr/local |
| Yarn 1 (`yarn`, `yarnpkg`) | 1.22.22 | 1.22.22 | registry.npmjs.org tarball (the registry's sha512) | /usr/local/lib/node_modules/yarn |
| Maven (`mvn`) | 3.10.2 | 3.9.15 | Maven Central (signed, Maven's KEYS) | /usr/share/apache-maven-<version> |
| Docker CLI (`docker`) | 28.0.4 | 29.4.2 | download.docker.com `docker-ce-cli` for the release (signed InRelease) | /usr/bin |
| Docker Buildx | 0.39.1 | 0.39.1 | download.docker.com `docker-buildx-plugin` | /usr/libexec/docker/cli-plugins |
| Docker Compose | 2.38.2 | 5.1.3 | download.docker.com `docker-compose-plugin` | /usr/libexec/docker/cli-plugins |
| GitHub CLI (`gh`) | 2.106.0 | 2.107.0 | github.com/cli/cli release (its checksums file) | /usr/bin |
| PowerShell (`pwsh`, `shell: pwsh`) | 7.6.10 | 7.6.11 | github.com/PowerShell/PowerShell release (its hashes.sha256) | /opt/microsoft/powershell/7 |

The Docker CLI is the client only: the daemon side is the job's Docker API at
`/var/run/docker.sock` ("The job's Docker API"), where the CLI looks without `DOCKER_HOST`. Node's
C headers are left out (65 MB): node-gyp downloads them when an addon is built. pnpm is
`corepack enable pnpm` away, as on GitHub, whose image does not have it either. The
job's Docker API serves what most Compose files ask for, but not yet `docker compose run`
([docker-api.md](docker-api.md), "Compose").

**A display, and two libraries.** `xvfb` and `xauth` (`xvfb-run`, for browser tests), `libicu74`
or `libicu78` (PowerShell's), and `libncurses6` (MariaDB's client). The compatibility sweep's alpine,
FluentValidation and go-sql-driver/mysql each stopped for want of one. Measured on 2026-12-28 on
zr-test2, amd64: Xvfb adds 235 MB (Mesa and LLVM, mostly) and 73 MB to the download, PowerShell with
ICU 212 MB and 90 MB, `libncurses6` under 1 MB. The job's `/` went from 835 to 1241 MB, and the cold
native provisioning took 48 s, where it had taken 31-37 s; the image pinned in
`steps/provisioned_pin.zig` is pulled instead ("The rootfs", above, has the times).

**A browser's libraries.** `libgtk-3-0t64`, `libgbm1`, `libnss3` and `libasound2t64`, which a browser
that a job downloads links: the sweep's alpine stopped as Cypress started, on `libglib-2.0.so.0`.
With them Cypress 15.18.0 passes its own smoke test under `xvfb-run`. No browser is installed;
GitHub's image has Chrome, Chromium, Edge and Firefox.

**Small tools, and builds.** 25 packages of GitHub's list that workflows call without installing
them (`set_up.provision_packages` has the names: autoconf, automake, libtool, ping, ip, 7z,
shellcheck, sqlite3 and so on), CMake and Ninja, and the release's Clang (18 on 24.04) beside GCC,
which stays `cc`.

**A JDK.** OpenJDK from the Ubuntu archive, without its GUI libraries: 17 on Ubuntu 24.04 and 25 on
26.04, GitHub's defaults there (Temurin's builds). A job in the default image has `JAVA_HOME` and
`JAVA_HOME_17_X64` or `JAVA_HOME_25_X64`, as on GitHub, unless it sets its own. Maven runs on it. Other versions are `actions/setup-java`'s.

What these four add, on amd64 (apt's own figures, 2026-12-28; 710 MB measured with `du` in all, and
42 s to install in a container on zr-test3):

| | Installed | Download |
|---|---|---|
| A browser's libraries | 108 MB | 26 MB |
| Small tools | 52 MB | 14 MB |
| CMake and Ninja | 50 MB | 14 MB |
| Clang | 243 MB | 51 MB |
| OpenJDK 17 | 273 MB | 120 MB |

The image pulled ready made is 647 MB to download on amd64 for 24.04 (732 MB for 26.04), where
v1.4.0's was 472 MB. On zr-test3 (4 CPUs,
6 GB, a slow shared disk) a release build pulls it in about 90 s, and installing the packages there
took 78 s and 123 s.

**Dev libraries.** Native addons and builds link against libraries whose headers GitHub's image
has. The provisioning installs those the most common need, from the Ubuntu archive as the other
packages are (the versions and installed sizes of 2026-12-19, Ubuntu 24.04, `--no-install-recommends`):

| Package | Installed | Needed by |
|---|---|---|
| `libpq-dev` 16.16 | 0.6 MB, and `libssl-dev`, which it depends on | `pg_config`: node-postgres's `pg-native`, Ruby's `pg`, Python's `psycopg2` built from source |
| `libssl-dev` 3.0.13 | 12.7 MB | OpenSSL's headers: Ruby, Python and Node native modules, `openssl-sys` crates |
| `zlib1g-dev` 1.3 | 1.3 MB | `libz.a` and `zlib.h`: GraalVM's `native-image` (it links `-lz` statically), most C builds |
| `libsqlite3-dev` 3.45.1 | 3.2 MB | `sqlite3` gems and modules built from source |
| `libyaml-dev` 0.2.5 | 0.4 MB, with `libyaml-0-2` | Ruby's `psych` (any `ruby/setup-ruby` build of Ruby) |
| `libffi-dev` 3.4.6 | 0.3 MB | Ruby's `ffi`, Python's `cffi` built from source |

About 19 MB together (dpkg's `Installed-Size`); measured as #838's were, on zr-test2 (the pull test,
twice each), the job's `/` went from 817 to 835 MB and the cold native provisioning took 31-37 s, as
it did without them (36-37 s): the apt install's time is in its download and unpack of the rest. Left out: `libicu-dev` (on GitHub's list; 82 MB with
`libicu74` and `icu-devtools`, four times all of these) and the rest of GitHub's,
which an operator adds with a rootfs of their own (`RUNNER_NATIVE_ROOTFS`, below).

**What the first tools cost.** Measured on zr-test2 (4 CPU, 6 GB, Ubuntu 26.04 host), before the
packages above, provisioning the default image from cold: natively (the pull test,
`ZIG_RUNNER_TEST_PULL=1`; "Provisioned natively in", and `du -smx /` in the job), and in Docker (the
container's writable layer):

| | Native: time | Native: job's / | Docker: time | Docker: layer |
|---|---|---|---|---|
| apt packages only (before) | 27 s | 509 MB | 50-55 s | 464 MB |
| with these tools | 35-37 s | 815 MB | 60-68 s | 769 MB |

The tools add Node 137 MB (`node` itself 120), buildx 72, the Docker CLI 42, gh 40, Maven 11,
Yarn 6. The provisioned rootfs is made once per store and script (`rootfs/<key>`, the script's
hash in the key) and every job's layers stack on it, so a warm job pays none of this; a new script
makes a new rootfs, and the old one goes with the images' cap ("Eviction").

#### Running it

```
RUNNER_NATIVE_ROOTFS=              # optional; absolute
RUNNER_NATIVE_STORE=/var/lib/zig-runner/native    # default as root
RUNNER_NATIVE_SUBID_BASE=1900000000               # default; at least 100000
RUNNER_NATIVE_SUBNET=10.211.0.0/16                # default; a prefix of 8 to 23 bits
RUNNER_NATIVE_EGRESS_ALLOW=                       # default; private prefixes jobs may reach
RUNNER_NATIVE_STORE_MAX_MB=10240                  # the layer store's cap (P2)
RUNNER_NATIVE_VOLUMES_MAX_MB=16384                # the cache volumes' cap, 0 for none ("Eviction")
RUNNER_NATIVE_IMAGES_MAX_MB=8192                  # images', rootfs' and seeds' cap ("Eviction")
RUNNER_NATIVE_MIN_FREE_PCT=10                     # the disk's floor ("Eviction")
RUNNER_NATIVE_ROOTLESS=0                          # 1 for a rootless runner
RUNNER_NATIVE_DEFER_COLLECT=true                  # false runs store upkeep before a job's end returns
RUNNER_NATIVE_SETTLE_WINDOW_MS=0                  # 100 batches the ends' syncfs (#521); at most 1000
RUNNER_NATIVE_IDMAPPED_UPPER=true                 # false shifts layers by a walk ("The canonical ids")
RUNNER_NATIVE_CGROUP=                             # default /sys/fs/cgroup/zig-runner as root;
                                                  # `self`, a path, or `none` (no limits)
RUNNER_NATIVE_MEMORY_TOTAL_MB=                    # all jobs'; default leaves a third ("Bounded jobs")
RUNNER_NATIVE_MEMORY_MAX_MB=                      # each job's; default all of the total
RUNNER_NATIVE_SWAP=false                          # true lets jobs ask for swap (--memory-swap)
RUNNER_NATIVE_PIDS_MAX=8192                       # each job's; 4 times it for all jobs
RUNNER_NATIVE_MEMORY_STALL_SECS=120               # a step stalled at its limit this long stops; 0 never
RUNNER_NATIVE_MEMORY_STALL_PCT=50                 # stalled for this share of that time ("Bounded jobs")
RUNNER_NATIVE_HASHFILES_MEMORY_MB=                # default min(1 GiB, MemTotal/8)
RUNNER_NATIVE_HASHFILES_TIMEOUT_S=120             # GitHub's
RUNNER_NATIVE_MEM_PER_JOB_MB=256                  # the gate's reservation for an unlearned job
```

#### Reading a miss

A key is a digest, so each key's parts are kept beside it (`native/key_diff.zig`):
`layers/<key>/components`, and the latest of each step in `steps/<id>` (kept 30 days, apart per
trust scope). A step that misses says in its log which part differs from its last run that
worked ("Not replayed: the step's script changed (0f1e2d3c → 9a8b7c6d)", "...the tool tree
/opt/hostedtoolcache/zig changed", "...its key is the same as last time, but the stored layer is
gone"). Values are digests or plain non-secret values; secrets, volatile variables and the event
are not in the key. `zig-runner key-diff <key-a> <key-b> [--store=DIR]` prints two layers' parts
side by side.

### P2: the layer store, cache, replay and GC

`runner/src/native/Store.zig`, under `RUNNER_NATIVE_STORE` (mode 0700):
`layers/<key>/{fs,log,fc,meta,lock,digest}`, `keys/<key>.lock`, and the running jobs' `jobs/`.

- **Keys** are P8's format: `sha256` of a tag, the parent's key, the script, and the stable
  environment in the container's order, every field length-prefixed, then the uid, gid, working
  directory and kept files. A base's parent is the digest below it (`Backend.below`): the store's
  format, the trust scope and repository, the rootfs's fingerprint, the userns mode, the binds'
  places, the seeds and the container options. Not the slot (see "The canonical ids").
- **A key stands on keys.** Only a keyed top gets a key. A Docker action's step, a JavaScript
  action's mounts, a step that always runs or failed leave the stack unkeyed, and nothing above
  them is keyed or replayed. The price is cached steps, never a wrong replay.
- **Publish** only a step that exited 0, holds no secret, OIDC token or run-specific value, and
  whose parent is stored. Failures are never replayed (#69). Logs over
  `steps.max_recorded_bytes` are not kept. A commit's checkout is a layer keyed on its script,
  never the token; a branch's fetch always runs. The upper is staged under `layers/.tmp-<key>-<n>`
  and published by one `renameat2(RENAME_NOREPLACE)`.
- **A sync that fails fails closed**: nothing is renamed in, the step's result stands uncached, the
  job publishes nothing more, and its layers renamed since its last good sync are evicted at its
  end (Linux reports a write error once per descriptor, so a later success proves nothing).
- **Replay** feeds the stored raw output and file commands through `Exec.collect`, as a step that
  runs does, so the log is byte-identical by construction. Each hit is checked whole first
  (`meta`'s lengths and sha256s); one that is not is evicted and runs again.
- **Locks**: one flock per key while its exec runs, so two jobs sharing the store do not run one
  key at once; a shared flock on each layer a job uses until it ends. The protocol is
  model-checked (`proofs/spin/StoreLockingModel.pml`, with SPIN).
- **GC** (`Store.collect`, after each job, on a thread, `collector.zig`): past
  `RUNNER_NATIVE_STORE_MAX_MB`, the layers no job holds go, least recently used first, each renamed
  away under its exclusive lock, then deleted. Half-built entries of dead runners and entries that
  are not whole go too. A format bump (`Store.store_format`) empties `layers/` at the first job's
  end.
- **Flattening**: a stack of 100 layers is merged into one before the next step.
- **Digests** (`Store.treeDigest`): sha256 over a sorted walk of path, type, mode, owner as the job
  sees it, xattrs and content. No times, inodes or host ids.
- **The store is a security boundary.** A layer's set-uid file is the host root's on disk, so every
  start makes the store the runner's own, mode 0700, and refuses one under a directory another user
  owns or can write.

**A job's last layer is made durable after its result is reported.** A publish renames its layer
in at once, with `pending <boot id> <mount id>` in its `meta`. The job's next publish makes the
previous layer durable first (one `syncfs` on the descriptor the job opened at its start, then
`meta` rewritten without the line), and the last layer is made durable in the teardown, after the
result was reported and before the runner polls again. Only the publishing job may read a pending
layer; another gets a miss, runs the step and keeps its copy as a job-private layer under the key.
A pending layer of another boot or mount is evicted. If a settle fails the layer is poisoned. The
cost: a power cut between the report and the teardown's sync loses the last layer as a clean cache
miss. With `RUNNER_NATIVE_SETTLE_WINDOW_MS` above 0, jobs ending together share one `syncfs`
(#521, off until measured). Checked by `proofs/spin/StoreDeferredModel.pml` and `store-crash.sh`.

When a publish syncs before it renames, `sync_choice.zig` picks per-file fsyncs or one `syncfs` by
the layer's size and the disk's pressure (PSI and dirty pages).

**The canonical ids.** A stored layer is shared across slots: it holds ids 0-65535 as the job saw
them, and every lower is idmapped onto the job's range when mounted. Where the machine allows it
(`RUNNER_NATIVE_IDMAPPED_UPPER`, Linux 5.19, a root runner, a trial once per process) the upper is
idmapped too, so a step writes canonical ids directly. A job switches to it from the first keyed
step expected to make a layer of about 80 entries or more. Otherwise `Store.unshift` shifts the
layer when it is published (set-id bits, file capabilities and ACL ids put back, through no
symlink). Both kinds mix freely.

### P3: the OCI image pull

- `oci/registry.zig`: references normalised as Docker's, the distribution API, Bearer or Basic
  token auth with a `container:` job's `credentials:`. Plain HTTP only to a loopback registry; the
  token goes to the registry's origin only, never through a redirect.
- `oci/image.zig`: an index narrowed to linux/amd64 or linux/arm64; each blob checked against its
  digest and size, kept content-addressed; layers applied into one flattened directory under the
  manifest's digest. Layers download in parallel while earlier ones unpack: up to 8 at once,
  as many as the gate's `fetchConcurrency` allows for the layers and cores (3 with no gate).
- `oci/landing.zig`: a layer unpacks while it still downloads, so an image of one large layer (the
  default image) does not wait for its last byte first. What is unpacked then is not checked yet:
  the image gets its name, and so can run, only once every blob is whole with its digest right.
  A download that fails or comes wrong is the error the job sees, not what its bytes unpacked to.
  The default image's layers never become files: they pass through memory (8 MiB each at most) and
  the download waits for the unpacking. Other images keep their blobs, for images that share them
  and for builds and pushes. An image without its blobs is as one whose blobs were evicted.
- **Tags**: a tag's resolution is reused for `RUNNER_IMAGE_TAG_TTL` seconds (300), then checked with
  one `HEAD` of the manifest (Docker Hub does not count it). A digest-pinned image in the store
  needs no request when an anonymous pull resolved it; one pulled with credentials is recorded as
  a tag is, under them, so a digest (which a provenance names) never lets a pull without them, or
  with others, have a private image from the store. When the registry cannot answer (network, 429, 5xx) and the store holds the
  tag's last resolution, that image runs for up to `RUNNER_IMAGE_TAG_MAX_STALE` (a day), logged as
  `kind=image_tag_reused`. A 401, 403 or 404 is an error. A resolution belongs to the credentials
  that made it (an HMAC keyed by a per-store secret).
- `oci/layer.zig`: gzip (zlib-ng, vendored), zstd (libzstd, vendored) or plain; ustar, GNU and PAX;
  whiteouts; the diff id checked. No `..`, parents resolved inside the rootfs, the last component
  never followed, no device nodes, only `security.capability` and non-overlay `user.*` xattrs.
  The runner's own zstd decoder and std's inflater stay as fuzz oracles.
- **Provisioning** is a native step on the pulled image, keyed by P2's hasher and flattened onto a
  hard-linked clone of it under `rootfs/<key>/`, so it runs once per store.
- `container:` jobs are native: the image's env and `USER` (from its own /etc/passwd and
  /etc/group), the container's `env:` over it.

```
oci/blobs/sha256/<hex>                a blob, renamed into place once its digest checked
oci/refs/tag-<hex>.<platform>         what a tag resolved to
oci/images/<hex>[.rootless]/          rootfs/ and config.json, by the manifest's digest
rootfs/<key>/rootfs/                  a provisioned rootfs
```

Each image is flattened whole: images sharing layers share blobs, not unpacked files.

### P4: cache volumes, trust scopes and memory

#### Trust scopes

The job's cache scope (`set_up.packageCacheScope`) is `repo`, or `untrusted` for a pull request
from a fork. It is in the key below every base, in every volume's path, in the learned memory
table's key and in the Dockerfile builder's layer keys. So a fork's jobs never replay, read or
teach anything a repository's own jobs use. They share the store's disk and caps. A job the runner
does not vouch for (`trust.vouches`) runs natively only on a root runner with job limits (P5), and
never gets a named volume, a host path or a published port.

#### Cache volumes

`native/volumes.zig` gives a job its cache volumes by name, path and rule (`set_up.cachesUsed`),
as directories under `volumes/<owner>/<repository>/<scope>/<name>[/<image>][/runner]`, bound into
every step and in no layer. Each has an flock beside it, held for the job: shared (the default),
locked (exclusive) or private (a fresh copy when busy). On a root runner a volume's files belong to
an id range of their own (`Backend.volumeIdBase`) and each step sees them as its own ids through
an idmapped mount, nosuid and nodev, the same in every slot. Zig's local cache rolls its
generations with the same script as before, and each job's steps see the generation that was
current at its set-up, bound at `.../zig-local/current` and held (`.gen-<N>.lock`, shared) until
the job ends: a roll moves the volume's `current` link, never a running job's bind, and removes
only an older generation whose lock it takes exclusively (`volumes.ZigLocal`, #908). The Zig cache seed (minisign-verified, its tarball
checked against a pinned sha256) is built once per release, architecture and step user under
`seeds/` and stacked as an image layer. A job never waits for another's build of one
(`Backend.seeds`), which is `zig build --help` compiling the build runner, about 100 s on a 4 CPU
machine, for a release the job may not use: it runs without the seed. And a missing one is left to
the pre-warm, which starts its build within a second (memory gate allowing, and no job needing the
memory: "Pre-warm" above). Only a runner with no
pre-warm (`RUNNER_PREWARM=false`), or a job with a `container:` image, builds a missing seed in its
own "Set up job", as before.

Cargo's target directories (`RUNNER_CARGO_TARGET_CACHE`, docs/OPERATIONS.md, "Cargo's caches")
are not a volume a step sees: a volume bound at `target/` cannot be removed (`rm -rf target`,
`cargo clean` and `git clean -fdx` fail with EBUSY), and a symlink to one is archived, copied and
sent to a Docker build as a link. So the workspace keeps real directories, and the runner moves
them. A job of the `repo` scope that may run cargo holds a slot of the repository's cache
exclusively (`volumes.cargoSlot`, a volume no step mounts). When the job's first step runs rather
than replays, the slot's directories are renamed into a layer of the job's own at the workspace
paths they had (`Backend.takeCargoTargets`), below the rootfs so that a directory the image has
keeps the image's owner and mode; each step's overlay is mounted from the stack as it is then, so
the layer joins the stack mid-job without changing the replayed layers above it. A directory a
replayed layer already has stays in the slot, so the cache never shows through a replay. The step
cache stays on, and keys do not change: the layer is below every keyed one. The first layer stored
after the take is filled with the layer's directories under what the step wrote
(`Backend.fillCargoTargets`, `Store.fillUnder`: hard links), so a replay of it holds the build's
output without the slot. At the job's end, if a step ran, the runner finds the directories cargo
made in the workspace (`CACHEDIR.TAG` and `.rustc_info.json`), and links each that the job took or
changed, merged from the job's layers as the overlay shows it, back into the slot
(`Store.linkMerge`: hard links, whiteouts applied, the steps' files given the canonical ids first on
a root runner). A job whose steps all replay leaves the slot as it was. The layer's files keep the
canonical ids a stored layer has.

#### The tool cache's trees

The tool cache is the `toolcache` volume, in no layer. Jobs that run at once share it, but no
job writes to it while it runs: each step sees it through an overlay (`sandbox.overlayVolumeIn`),
the volume read-only below and the job's own upper above, in the job's directory
(`Backend.toolCacheUpper`), idmapped on a root runner as the volume is. What the job's steps
install is in that upper, so a later step of the job finds it, and no file another job has open
or is running is written over: bound writable, two jobs' setup-zig in one volume had one job
truncate the zig the other was running (exit 126, `Text file busy`). When the job ends, with no
process of it left and not stopped before its steps ended (a cancel, a fail-fast matrix's, a
timeout, the runner stopping: then nothing is published, as an install may have been cut short; a
job whose later step failed still publishes), the runner syncs the upper and moves what is new into the volume, one rename
each with `RENAME_NOREPLACE` (`Store.publishNew`): a name the volume has (another job's, or the
same version published first) stays, and the job's copy goes with its directory; directories go
before files, so a tool's `<arch>.complete` marker appears after its tree; a directory where
anything was dropped (a name the volume has, an opaque directory the job made again) publishes none
of its files, so a marker a job wrote beside a tree it reinstalled never lands beside a broken tree
the volume kept (a cancelled job's half copy stays unmarked, and jobs install that version in
their own uppers until the volume is evicted); deletions are not carried over. A volume on another
filesystem than the job's directory gets a copy instead of a rename, under a `.publish-<n>` name
first, synced, then renamed the same way (logged once). Two jobs that installed the same version at once both download it, and the volume
keeps one. So a stored step whose `$GITHUB_PATH` or
`$GITHUB_ENV` names a directory in it replays only when "Set up job" checked a tree that holds
the directory (`native/tool_trees.zig`; `Exec.toolDirNotHeld`,
#229), and otherwise runs again. The check gives two variables, both in every step's key:
`ZIG_RUNNER_TOOL_TREES` (`DIGEST TREE`, the digest `install-zig.sh` pins: regular files only) and
`ZIG_RUNNER_TOOL_TREES_FULL` (type, mode, path, content and link target of every entry). A tree
with a link that may leave it is left out of both.

- **Confined**: every look goes through `sandbox.openIn` with `RESOLVE_NO_SYMLINKS` and
  `RESOLVE_NO_XDEV`; only directories and regular files are opened, non-blocking.
- **Bounded** (`tool_trees.Limits`): per tree 65,536 files, 100,000 entries, 1 GiB read, 60 s; per
  check 400,000 entries, 4 GiB, 90 s; 128 MiB of memory across all checks; both variables at most
  64 KiB. A tree over a limit is left out and its steps run. Trees are checked oldest first, so
  what a job plants cannot starve the trees installed before it.
- **Cached**: one list line per file (path, size, inode, mtime, ctime, sha256) under
  `tool-trees/` in the store, beside `volumes/`; only files whose line changed are read again. A
  file is racy (read next time) when its ctime is within 2 s of the check or a read lease
  (`F_SETLEASE`, only trusted on ext4 and tmpfs) is refused.
- **Shared**: jobs arriving together share one walk (`checkOnce`), and the last job out walks the
  idle volume on a thread under its exclusive lock, leaving a verdict the next jobs of the same
  process use while no step has written there (`tool_trees.Epochs`, stamped lock mtimes). Any
  doubt costs a walk, never trust.

#### Bounded jobs

All native jobs under one parent cgroup stay under one limit, and each job under its own, with no
setting and no host tuning (#367):

| Machine | Kept for the rest | All jobs | One job |
|---|---|---|---|
| 8 GiB Pi | 2.7 GiB | 5.3 GiB | 5.3 GiB |
| 16 GiB | 5.3 GiB | 10.7 GiB | 10.7 GiB |
| 30 GiB laptop | 10 GiB | 20 GiB | 20 GiB |
| 128 GiB | 12 GiB | 116 GiB | 116 GiB |

- **The rule**: a third of the machine is kept (2 to 12 GiB), jobs get at least half; one job may
  have all of the total, so a job is ended only when the jobs' memory is spent, never at a share
  of it while the rest is free. Whether a job fits is decided before it is taken: the gate admits
  it only when what it took before fits (`admission.zig`). "The machine" is `MemTotal`, or the tightest `memory.max` above the
  parent. `RUNNER_NATIVE_MEMORY_TOTAL_MB` and `RUNNER_NATIVE_MEMORY_MAX_MB` override it.
- **No swap**: `memory.swap.max` is 0, so a job past its limit is killed, not swapped into a stall.
  `RUNNER_NATIVE_SWAP=true` lets a job ask for swap with `--memory-swap`. Where jobs cannot swap,
  the memory gate sets no `memory.high` of its own: without swap it stalls a job instead of
  slowing it.
- **Page cache is reclaimed before the limit**: a job's `memory.high` is 16 MiB under its
  `memory.max` (1/16 of a limit under 256 MiB), where the kernel starts to reclaim the job's page
  cache, and all jobs' the same under their `memory.max` on the parent. The gate's `memory.high`
  for a job with swap is never above it. At `memory.max` alone, Linux 7.0 with the multi-gen LRU (`/sys/kernel/mm/lru_gen/enabled`)
  often OOM-killed a step whose cgroup held mostly page cache, such as a build writing and reading
  back big files (#867). A job whose memory cannot be reclaimed is still OOM-killed at its limit,
  a little later: past `memory.high` the kernel delays it by how far past it is, against the
  limit. A hog in a 256 MiB job was killed in 7 s instead of 0.14 s; under a larger limit the
  delay is shorter. Turning the multi-gen LRU off (`echo n > /sys/kernel/mm/lru_gen/enabled`) also
  ended the kills on zr-test2.
- **Processes**: `pids.max` per job (8192) and four jobs' worth on the parent.
- **An OOM kill takes every process of the steps**: they run in a `steps` child with
  `memory.oom.group` 1, while services run in a `services` child without it, so an `always()`
  cleanup step still finds its database. The step's log says which limit killed it.
- **A job stalled at its limit is stopped** (#854, `native/memory_stall.zig`): with no swap, the
  kernel does not always kill a step that fills `memory.max`. While it can reclaim page cache it
  does, and the step's processes spend their time reclaiming and reading back what it took (#851's
  sat at 5724 MB of 5.7 GB for 15 minutes, until the job's timeout). While a step runs, its watch
  (`steps.Watch`) samples the job's cgroup sixteen times a window: PSI's `full` total in
  `memory.pressure` (the time every runnable process of the job waited for memory at once) and
  `memory.events` (its limit reached: `max`, and `high` where `memory.high` is the reclaim point
  under `memory.max`, where a job held at its limit now stays; the gate's lower one for a job with
  swap does not count). When, over `RUNNER_NATIVE_MEMORY_STALL_SECS` (120 s),
  the job's processes were stalled for `RUNNER_NATIVE_MEMORY_STALL_PCT` (50 %) of the time or more
  and it reached its limit all along, the step is killed at once, as the OOM killer would, and fails
  with exit code 137: "The job stalled at its memory limit (5.7 GB, RUNNER_NATIVE_MEMORY_MAX_MB) for
  120 s: its processes spent 93% of that time waiting for memory, with nothing killed, so the step
  was stopped. The job's memory peak was 5724 MB. Give the job more memory (...), or run fewer of
  its processes at once." The journal gets `kind=step_memory_stall`. A build that only uses its
  memory, a compile filling its page cache, reaches its limit too, but its `full` stays near 0: one
  process making progress keeps it there. 0 seconds turns it off; less than 30 s or 25 % stops
  builds that are only busy at their limit, which `--check` fails unless
  `--accept-unsafe=memory-stall` accepts it (the runner warns, and runs with it).
- **Jobs stalled at their shared total are stopped too** (#902): jobs far under their own limits
  can fill all jobs' `memory.max` on the parent together (`RUNNER_NATIVE_MEMORY_TOTAL_MB`), as two
  gson builds of 1.4 GB each did with the pre-warm's seed build beside them, 40 minutes at 3.5 GB
  with no output. Each job's watch samples the parent the same way, with the same settings: PSI's
  `full` in its `memory.pressure`, and its own limit reached in `memory.events.local` (not
  `memory.events`, which adds up the jobs' own events). One job is stopped, the youngest: the
  cgroup made last, by its cgroup id, which the kernel hands out in increasing order, so every
  runner on the parent picks the same one with nothing said between them. It has done the least
  work, it is the start the total had no room for, and the order cannot change between two
  samples as "the job using the most" can. Each older job waits a window more for each job younger
  than itself, so a youngest that cannot be stopped, or whose stop did not end the thrash, is
  followed by the next, judged on a window after the stop before it. A job that leaves starts the window again for those left. The step fails with 137:
  "The jobs stalled at their shared memory limit (3.5 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB) for 120
  s: their processes spent 57% of that time waiting for memory, with nothing killed, so this job's
  step was stopped: it is the youngest of the 2 jobs there, and the older ones go on. ..." The
  journal gets `kind=step_memory_stall_total`.
- **The gate admits against the shared total too** (#906): the reservations of the jobs that may
  start must fit in what the jobs' parent has left, its `memory.max` less its working set, and in
  what any cgroup above it with a limit of its own (a container's) has left; the machine's
  `MemAvailable` above its floor is the other room, and a job needs both. The gate finds the parent
  by reading only when the runner starts, and until the parent is made at the first job it counts
  the total the runner will write there. A job held for it says so: "2784 MB left of the jobs'
  shared memory total (3.5 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB); 2 job(s) needing 2.7 GB would pass
  it". With nothing else running, the first job in line still starts (its limit holds it); jobs
  that together are learned to need no more than a sixteenth of what it reserves count as nothing,
  so that a job learned at about the whole total does not wait for a tiny one that may be waiting
  for it. A job not run before counts as what it takes once its first two minutes are over. The
  same holds for a job a scale set or a Forgejo pick is offered. A total
  of 0 (none) leaves only the machine's room.
- **A running job keeps its learned size of the shared total**: in the machine's memory a job's
  reservation lasts its first two minutes, until its use shows in `MemAvailable`; in the total it
  lasts, less what the job uses now, until its steps are over. A job that builds for two minutes and
  peaks in the third would otherwise have a second job admitted beside it, and the kernel kills at
  the total. One that has been as big as it was learned to get can be so again (a compile, then the
  tests), so it keeps the most it has been, and gives back only its estimate's margin. The message then says "3990 MB
  left of the jobs' shared memory total (5.7 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB), of which the jobs
  running are expected to take 4327 MB more; ...". A job whose learned size is about the whole total
  so runs alone, but for tiny ones once its peak has passed. A name not learned yet keeps nothing past the two
  minutes. Each runner process counts its own jobs only.
- **Job processes die before the runner**: each step's helper sets `oom_score_adj` 500, as GitHub's
  runner does (`PIPELINE_JOB_OOMSCOREADJ` may raise it, never lower it).
- **Several runners** sharing a parent ask for the same numbers. One with other settings only
  tightens down to what is in use; what stands is kept and said. Runners with different parents
  (each `RUNNER_NATIVE_CGROUP=self`) cannot see each other: give them one parent or a slice.
- **A job that cannot be bounded is refused**: it fails in "Set up job", unless
  `RUNNER_NATIVE_CGROUP=none` accepts the risk ("Set up job" then
  says UNBOUNDED). A root runner at the root of a cgroup namespace (a container) acts as `self`;
  Docker needs `privileged: true` or `writable-cgroups=true` for that.
- **The total does not cover other services** beside the jobs. On a machine shared with them, set
  `RUNNER_NATIVE_MEMORY_TOTAL_MB` lower.

`native/cgroup.zig` puts each step's helper into the job's cgroup before anything else
(`sandbox.joinCgroup`), keeps the cgroup between steps, and kills (`cgroup.kill`) and removes it
when the job ends, or at the next start after a crash.

**A step's memory peak**: each native step's log ends with "Native steps: this step's memory peak
was 2410 MB of the job's 4.5 GB limit" (`memory.peak` of the `steps` cgroup, reset per step on
Linux 6.12+, cumulative before), and the journal gets `kind=step_memory_peak`.

#### The memory gate

`admission.zig` measures a job in its own cgroup (its working set: `memory.current` less inactive
file cache and reclaimable slab) and learns estimates per job name (`Admission.learned`). The
table the Dagger backend learned into is gone (#732); a gate file from v1.2.0 that still holds it
loads without it, and the format did not change.

- **A job waits for room once it is named**, not before it is handed out (#361): a polling runner
  reserves `RUNNER_NATIVE_MEM_PER_JOB_MB` (256), and the named job waits in `Gate.start` for
  `MemAvailable` above the floor less the reservations and its own estimate. Decisions are one
  step under the pool's lock, so jobs named together pass one at a time. The wait is in the job's
  log; GitHub keeps the job while the runner renews its lock every 60 s; a cancel ends the wait.
- **Short jobs go ahead** of a heavy job waiting when their name ran at most 60 s in each of its
  last five runs (#415), only while the first in line could not fit anyway.
- **No deadlock**: when nothing runs and none has room, the oldest job starts anyway.
- **A machine that cannot fit one job** exits at start, naming the settings (#406).
- **Estimates survive a restart** (#407): `memory-gate-<RUNNER_NAME_PREFIX>` in the store,
  versioned, tied to the machine id and `MemTotal`; one the Dagger backend wrote is not used.
- **Pools share one budget** (`RUNNER_SHARED_MEMORY_BUDGET`, on for root runners):
  `/run/zig-runner/memory-budget` holds each pool's ramping jobs, so two pools do not admit into the
  same free memory.
- **Learned by trust scope** (#465): a fork's job cannot teach a trusted job's name a size or run
  time.

**How the estimate is sized**: the most of the last five runs, plus a margin of
`RUNNER_MEM_MARGIN_PERCENT` (10) when reserved; raised at once, lowered by at most an eighth a run;
a job OOM-killed is learned at half as much again; after such a kill a big job waits 30 s while
others run. Where jobs can swap, `memory.high` is twice the estimate plus 512 MB and grows while the
host has room (`Admission.growHigh`).

### Eviction

`native/evict.zig` keeps what sits beside `layers/` within limits: the cache volumes, and together
the blobs, images, provisioned rootfs and seeds. It runs at the end of every job's
`Store.collect`, under `gc.lock`. Its locking is `proofs/spin/StoreEvictionModel.pml`.

- **Caps**: `RUNNER_NATIVE_VOLUMES_MAX_MB` for volumes, `RUNNER_NATIVE_IMAGES_MAX_MB` for images,
  rootfs and seeds (blobs first, then trees). Least recently used first, by the lock file's mtime;
  sizes from walks at jobs' ends, a second at a time. An entry used in the last day stays.
- **The disk's floor**: below `RUNNER_NATIVE_MIN_FREE_PCT` free, layers go first, then blobs, then
  images, rootfs, seeds and volumes, the least recently used first, until the floor is met, however
  recently they were used: in a busy hour everything was. Only what a running job holds stays (its
  layers, its images and its volumes, by their locks), and while an image unpacks, the blobs. This
  bounds the store on a disk smaller than its caps.
- **Looked at as the store grows**, not only at a job's end: every 64 MiB the runner writes into
  the store (an image's blobs fetched, its layers unpacked, a cache saved; `native/disk.zig`), one
  `statfs`, and under the floor an eviction pass, in the writing thread, unless another is running.
  A job's own writes (its steps' layers, its volumes) are looked at when it or another job ends.
- **Said once each way**: going under the floor, a warning with what is free, the floor, what the
  pass evicted and freed, and what stayed because a job held it, or that nothing could be freed;
  a later pass that can free nothing says so once more; back above it, one line.
- **A write refused for room says so**: a pull that meets ENOSPC or EDQUOT fails with "no room in
  the store", the filesystem's device, type and mount point, how full it is and what is free,
  rather than `WriteFailed`; a cache save that cannot be written logs the same.
- **A job in progress loses nothing**: an eviction takes the entry's lock exclusively and
  non-blocking, so anything a job holds is skipped, on any runner sharing the store.
- **What a job sees after** is a cache miss: an empty volume, an image pulled again, a rootfs
  provisioned again, a seed built again. A stored step that names a tool cache directory runs again
  rather than replay.
- **Crash-safe**: an entry is renamed to `.dead-<n>` and synced before anything of it is deleted.
- **Bounded**: deleting has 1.5 s a job (at least 64 entries), never follows a symlink or `..`, and
  cuts arbitrarily deep chains a piece at a time. A failed sync stops the pass.
- **Mixed versions**: while a job of an older runner (no `holds-trees` mark) holds its lock, trees
  and blobs are left alone.

### P5: isolation for untrusted jobs

- **Seccomp is Docker's allow list** (`native/seccomp.zig`): moby/profiles' `default.json`, as
  Docker applies it with its default capabilities. Unnamed calls get EPERM; calls numbered past the
  profile get ENOSYS, so a C library falls back. Its argument conditions stay (`clone` without
  namespace flags, `clone3` ENOSYS, `personality` and `socket` limited). A test fails when a call
  std knows is neither named nor known to be refused.
- **The rules over nftables netlink** (`native/nft.zig`); `zig-runner native-nft <subnet>
  [uplink...]` makes them in the caller's namespace.
- **The gate** (`Backend.untrustedRefusal`): a job the runner does not vouch for runs only on a
  root runner whose jobs have `memory.max` and `pids.max`; anywhere else it fails, saying why.

Not done: rootless untrusted jobs. A rootless job has a network and subordinate ids of its own
only for its services ("Rootless"); its steps' root is the runner's own user, and a job without
services shares the host's network. A rootless runner never runs an untrusted job: such a job fails
in "Set up job".

### P6: services

`native/services.zig` runs "Initialize containers" and "Stop containers" for a native job.

- **A service is a sandbox run until stopped**: a fresh overlay over its image, its own mount, PID,
  UTS and IPC namespaces, the job's ids, capabilities and seccomp, in the job's `services` cgroup.
  As in Docker, no `no_new_privs` on a root runner unless `--security-opt no-new-privileges` asks
  for it (below). Its first process is PID 1: the image's entrypoint and command, env, `USER`
  and working directory, then `env:`.
- **A network of its own, joined to the job's** (#901), as a container on Docker's bridge: each
  service has a network namespace of its own, made by its helper (`net.serviceUp`), with a veth
  pair to the job's (`zs<n>` there, service `n`'s `/30` of 169.254.42.0/24). A step reaches a
  service by name (a hosts file bound into every step and service names each service's address)
  and on `localhost` at each published port, `5432` and `15432:5432` alike, relayed by
  `native/forward.zig` to the service's address as the job's `nobody`. Either way the service sees
  the job's address, never its own loopback, which stays its own (its health check's, its init's):
  an image that trusts its loopback (postgres's `host all all 127.0.0.1/32 trust`) asks a step for
  its password, as on GitHub. Services reach each other by name, and the internet as the job, its
  rules and all (the job's namespace forwards their traffic and masquerades it,
  `nft.servicesRules`); nothing from beyond the job reaches one. A port a service listens on but
  does not publish is reached by its name, not on `localhost`, as on GitHub.
- **Ready** when its health check passes (`--health-*` options, or the image's `HEALTHCHECK`), run
  inside the service as Docker runs it: the first check one interval after the start (the start
  interval during a start period, whose failures do not count), each given its timeout,
  unhealthy after `retries` counted failures. Never sooner: postgres's entrypoint runs a
  temporary server on its Unix socket that `pg_isready` passes, then restarts it, and a check at
  once said ready before the server listened on its port. Without a check, ready when its ports
  accept connections (5 minutes at most), or at once with none. An unhealthy service, or one that
  ends first, fails the job.
- **Stopped** in "Stop containers", all at once, then each one's output printed. However the job
  ends, `Backend.deinit` stops them first.
- **Images** come from P3's pull with the service's `credentials:`. An image given by an expression
  (`postgres:${{ matrix.pg }}`) is evaluated when the service starts, with the job's contexts
  (`matrix`, `github`, `vars` and the rest), and pulled then; one that evaluates to nothing fails
  "Initialize containers", naming the service.
- **Options** are read by the job container's parser (`container_options.parseFor`) and carried
  out or refused by name, never ignored: `--health-*` and `--no-healthcheck` (above), `-e`/`--env`
  (under the service's `env:`), `-u`/`--user`, `-w`/`--workdir`, `--entrypoint` (the image's
  command goes with it, as in Docker), `-h`/`--hostname`, `--shm-size` and `--tmpfs` are carried
  out in the service's own sandbox, and so is `--security-opt no-new-privileges` (`:true`,
  `:false`; no other security option); `--init`, `--name` and `-l`/`--label` change nothing about
  how it runs and are accepted. Refused: `--add-host` (the job's services share its hosts file), the
  resource limits (`--memory`, `--cpus` and the rest: the services share one cgroup, under the
  job's limits), and every flag a job container's options refuse (`--privileged`, `--cap-add`,
  `--network`, `--network-alias`, `--restart`, `--ulimit`, `--mount`, ...). Literal options are
  checked before the job runs, so it fails in "Set up job"; options with an expression when the
  service starts, failing "Initialize containers".
- **Volumes**: an anonymous one (`- /var/lib/postgresql/data`) is a directory of the service's own
  overlay, gone with the job as the service is. A named volume or a path of the host is refused.
- **One port space per service**: each has its own, as on GitHub; two services published on one
  host port are not, as on GitHub, where the second fails to bind (here the first one's gets it).

#### Services: setuid and no_new_privs

On a root runner a service and a Docker API container go without `no_new_privs`, as Docker runs a
container unless asked (`--security-opt no-new-privileges`): a setuid program in it works. Until
this, they had the flag, so an image that relies on one worked on GitHub and failed here. The
design, as it was decided:

**What fails.** node-postgres's CI (`.github/workflows/ci.yml`, 11 Node x PostgreSQL jobs) runs
`ghcr.io/railwayapp-templates/postgres-ssl:<13-18>`, the official `postgres` image with `sudo`
added (`/etc/sudoers.d/postgres`: `postgres ALL=(root) NOPASSWD: /usr/bin/mkdir, /bin/chown,
/usr/bin/openssl`). Its entrypoint (`tini -- wrapper.sh`, then `docker-entrypoint.sh`) starts as
root and drops to `postgres` with `gosu` for `initdb`; the init scripts then run as `postgres`, and
the first, `/docker-entrypoint-initdb.d/init-ssl.sh`, runs `sudo mkdir -p
/var/lib/postgresql/data/certs` and `sudo chown postgres:postgres` on it. sudo refuses (`sudo: The
"no new privileges" flag is set, which prevents sudo from running as root.`), the script fails,
the entrypoint exits, and the service ends before it is ready (compat sweep, gap 2). `gosu` itself
works: it is a root process calling `setuid`, not a setuid program.

**Why only some got it.** `sandbox.run` set `no_new_privs` for a process that starts as the
namespace's root or on a rootless runner (`nnp = spec.userns != .mapped or spec.uid == 0`, still
the steps' rule). A step as the runner user (1001), a service or container whose image or `--user`
names another user, were already without it on a root runner: their sudo worked. A service that starts as root and drops
privileges, the usual entrypoint, keeps the flag its root was given, so it can never climb back.
The same image with `options: --user postgres` would have worked; with the image's default it
could not.

**What setuid would reach without it.** On a root runner (services run on no other):

- *Ids.* The service is in the job's user namespace, shared with its steps: 0-65535 are host ids
  `RUNNER_NATIVE_SUBID_BASE` + 65,536 per slot, a range no host user has. A setuid-root program
  becomes the job's root, nobody on the host. A setuid file owned by a host id outside the range is
  not honoured (its owner is not mapped).
- *Capabilities.* The kernel gives a setuid-root exec the bounding set, which `dropCapabilities`
  has cut to Docker's 14 before the entrypoint: what the service's PID 1 had at the start, no more
  (`CapEff` `00000000a80425fb`). They act only on what the job's user namespace owns.
  `CAP_SYS_ADMIN` is not among them, so there is no mount, no `setns` and no new namespace.
- *Mounts.* The service's mount namespace and overlay were made by the host's root before it joined
  the job's namespace, so its root cannot change them; the binds (the job's hosts file and the
  others in `serviceBinds`) stay as made. The idmapped lowers and every volume are `nosuid` and
  `nodev`.
- *Devices.* A /dev of six nodes. Making a device node takes `CAP_MKNOD` in the host's user
  namespace (`vfs_mknod`), not the job's: refused.
- *Network.* The job's network namespace is made by `native-net`, owned by the host's user
  namespace, so `CAP_NET_RAW` and `CAP_NET_ADMIN` there are not the job's: no raw socket, no
  route, no rule. Low ports and ping already work without capabilities.
- *Seccomp.* Installed in PID 1 before the drop, inherited by every child and exec, and never
  removable: it binds sudo's root as it binds the steps' (`unshare`, `clone` with namespace flags,
  `mount`, `bpf`, `keyctl`, io_uring and the rest stay refused).
- *Cgroup.* The job's `services` cgroup, joined by the helper as the host's root; its files are
  the host's root's and `/sys` is read-only, so its limits hold.

A probe on zr-test2 (Ubuntu 26.04, Linux 7.0) checked the ids and capabilities, without the
runner: a user namespace mapping 0-65535 to 1,900,000,000, the bounding set cut to Docker's, uid
70, a setuid copy of `cat` owned by the namespace's root. Without the flag, the copy ran as `Uid:
70 0 0 0` with `CapEff: 00000000a80425fb`, the bounding set exactly. With the flag it stayed 70
with no capabilities. Either way, a host root's 0600 file, a raw socket in a network namespace the
host owns, and `mount` were refused. (It had no seccomp filter, so `unshare(CLONE_NEWUSER)` worked
there; in the sandbox the filter refuses it. A setuid file on a `nosuid` mount, as zr-test2's
`/tmp` is, gains nothing even without the flag.)

**What no_new_privs adds here.** Little beyond the layers above:

- *Privilege dropping inside the service.* The one real effect: a process that left root (the
  `postgres` server after `gosu`) cannot regain the service's root through a setuid program. If
  the database is compromised, without the flag it can become the service's root: its whole
  overlay, Docker's capabilities over the job's namespace. That is what the service's own PID 1
  started as, and what a step's `sudo` already gives the same job.
- *File capabilities.* Bounded by the same set; a file capability made on the host names the
  host's root and is not honoured in the job's namespace.
- *LSM transitions.* Ubuntu only (SELinux is not in scope). A root runner runs unconfined, so
  there is no profile to escape; an AppArmor profile that attaches to a program path can only
  confine more. `kernel.apparmor_restrict_unprivileged_userns` concerns making a user namespace,
  which the runner does as the host's root and which seccomp refuses to the service either way.
- *Unprivileged seccomp filters.* With the flag, a process may add its own filter; without it,
  only with `CAP_SYS_ADMIN`, which the service lacks. Only filters a service would add itself are
  lost, not the runner's.

**Trust.** The flag does not separate trusted from untrusted jobs today: a job the runner does not
vouch for (not in `RUNNER_TRUSTED_REFS`, or a fork's pull request without `trust.vouches`) runs its
steps as the runner user, without the flag, with sudo to the job's root, and is held by the
sandbox, its ids and the job's cgroup limits (`untrustedRefusal`). The service image is named by
the same workflow. Whatever a setuid program in a service could do, a step of the same job can
already do on purpose. Gating on trust would protect nothing an untrusted job cannot reach.

**The options.**

| Option | Choice | For | Against |
|---|---|---|---|
| a | Keep the flag; document the gap | Nothing changes | Every image whose init uses sudo, su or another setuid program fails, unlike Docker; workaround only by changing the workflow (`--user`) |
| b | Drop it for services of vouched jobs, behind an operator setting | Smallest change in policy | Trust adds nothing (above); a setting the operator must find for a Docker default; untrusted jobs still fail differently from GitHub |
| c | Drop it for services on a root runner, as Docker does; honour `--security-opt no-new-privileges` | Docker's behaviour; the same rule as the steps' non-root users; no setting | A compromised service process can regain the service's root (contained as above) |
| d | The runner answers sudo for the service | Keeps the flag | A privileged broker into the sandbox, sudo's semantics reimplemented, one program covered and not `su`, `ping` or the rest |

**Chosen: (c).** The flag's one effect here is inside the service, and its ceiling is the
service's own starting root, which every layer that keeps a job from the host and from other jobs
already bounds. It is not an unsafe setting under the check's rule (nothing ends up less protected
than a step of the same job), so it needs no `--accept-unsafe` name. The safer direction stays
open: `--security-opt no-new-privileges` (also `:true`) in `options:` sets the flag, as in Docker;
every other `--security-opt` stays refused by name. A rootless runner keeps the flag (it runs no
services). The health command keeps it: it is the runner's process, not the image's entrypoint.
The Docker API's containers (`api_run.zig`, a job's `docker run`) have the same gap and should get
the same rule, with `SecurityOpt: ["no-new-privileges"]` read from the create request.

**How it is built.** `sandbox.Spec.no_new_privs`: null for a step (the rule above), false for a
service or API container unless `--security-opt no-new-privileges` (`container_options`) or the
create's `SecurityOpt` (`docker_containers.zig`, both read by `noNewPrivileges` as moby reads it)
makes it true. A rootless runner sets the flag whatever the field says.

**What the tests show** (root runner; `Backend.setuidProbe`: `sudoRootfs`'s `/opt/sudo` and an
entrypoint that starts as root and drops to 1001 with `setpriv`, as `gosu` does):

- "native services: setuid programs work as in Docker...": the service's sudo is uid 0 with
  `CapEff` `docker_caps`, `Seccomp: 2` and `NoNewPrivs: 0`; a host root's 0600 file bound in,
  `mount` and `unshare -U` (refused by the seccomp filter alone) are refused; the same image with
  `--security-opt no-new-privileges:true` has the flag and its sudo is refused; both services'
  health commands pass only with the flag set; a step as the job's root still has it;
- "native docker api: a container's setuid programs work as in Docker...": the same for `docker
  run`'s create, without and with `SecurityOpt: ["no-new-privileges"]`;
- the parsers: every `no-new-privileges` form moby takes, any other security option refused by
  name (a service's) or 501 (the API's), and a job container's `--security-opt` still refused.

### Job container options

`native/container_options.zig` reads a `container:` job's `options:`. A native job carries out or
accepts only the flags below. Any other flag or a stray word fails the job, naming the flag in "Set
up job".

**Expressions.** `options:`, `ports:` and `volumes:` may be given by expressions:
`options: ${{ matrix.opts }}`, an entry (`- ${{ matrix.port }}`), or a whole list
(`volumes: ${{ fromJSON(inputs.vols) }}`). Literal values are checked before the job runs. Ones
with an expression are evaluated as the job starts, in the contexts the job's image is, before its
image, base or anything else. The container they give then goes through the same check a literal
one does, with the same inputs, and only then is anything mounted, published or run. So a value
refused as written (a volume at `/var/run/docker.sock`, a range of ports, `--privileged`) is refused
when an expression gives it, with the same reason, but in "Set up job" as the job starts rather than
before it. A whole list must evaluate to a list of strings (null is no entries); an entry or
`options:` to a string (a number is read as text). Anything else, or an expression that cannot be
evaluated, fails the job naming the field. A service's `ports:` or `volumes:` given as one
expression is refused; one expression per entry works.

| Flag | Native job |
|---|---|
| `-e`/`--env NAME=value` | Set before the container's `env:`, which wins. A bare `-e NAME` is refused. |
| `-u`/`--user` | Resolved in the image's own /etc/passwd and /etc/group. Unknown fails the job. Refused on the default image. |
| `-w`/`--workdir`, `--health-*`, `--init` | Understood, no effect (steps run in the workspace; nothing waits for a job container's health; orphans are reaped at the step's end). |
| `-h`/`--hostname` | The steps' UTS hostname and a hosts line. |
| `--add-host name:ip` | A hosts line. IPv4 only; `host-gateway` refused. |
| `--shm-size` | The size of `/dev/shm`, charged to the job's cgroup. |
| `--tmpfs path[:opts]` | A tmpfs per step, always nosuid and nodev, noexec unless `exec`. Not over the runner's or the sandbox's paths. |
| `-m`/`--memory`, `--pids-limit` | Lower the job's `memory.max` / `pids.max`, never raise them. |
| `--memory-swap` | The job's `memory.swap.max`, as Docker reads it, up to what `RUNNER_NATIVE_SWAP` allows (0 by default). |
| `--cpus`, `--cpu-quota`, `--cpu-period` | The job's `cpu.max`, as Docker computes it. More CPUs than the machine has is accepted (never throttles). |
| `-c`/`--cpu-shares` | The job's `cpu.weight`, converted as systemd does (1024 is 100), not as runc does. |
| `--cpuset-cpus`, `--cpuset-mems` | The job's `cpuset`, checked against what the kernel gives it. |
| `--device /dev/kvm`, `--gpus` | The host's device, where the operator allows it ([Devices](#devices)). |
| `--privileged`, `--cap-add`, `--cap-drop`, `--security-opt`, `--userns`, `--network`, `--pid`, `--ipc`, `--uts`, `--cgroup-parent`, `--cgroupns`, `--sysctl`, `--runtime`, and any other `--device` | Never native: each asks for more than the sandbox grants. |
| Everything else | Refused: the job fails. |

The cpu and cpuset flags need the controllers delegated to the job's parent; where they are not,
the native set-up fails with the reason and the job never runs natively without its limit.

**`volumes:`** (read as GitHub's runner reads them):

- **Anonymous** (`- /data`): a directory of the job's filesystem, made by the base, there for every
  step, gone with the job. `:ro` is refused.
- **Named** (`- cache:/cache[:ro]`): a directory under
  `volumes/<owner>/<repository>/<scope>/named/<name>`, bound into every step, kept between jobs,
  filled from the image only when new, held shared by each job, idmapped as a cache volume. Trusted
  jobs only: an untrusted job or a fork's pull request fails. Evicted like a cache volume, so
  unlike Docker's it can disappear. Step caching is off for the job.
- **Host paths** (`/srv/data:/data[:ro]`): off by default. `RUNNER_NATIVE_HOST_PATHS` lists the
  allowed directories; each must exist, be on a `nosuid,nodev` mount, and stay clear of `/`,
  `/proc`, `/sys`, `/dev`, `/run` and the runner's own paths, or the runner refuses to start. Each
  job rechecks the list against what was checked at start. A job's source is checked lexically,
  then by `realpath`, then opened with `RESOLVE_NO_SYMLINKS`; every refusal says the same sentence,
  so a job learns nothing about the host. The bind is an `open_tree` clone, nosuid, nodev, made
  before the job's user namespace, and idmapped through the volumes' range, so every host id is
  `nobody` to the job. A filesystem that cannot be idmapped fails the step unless
  `RUNNER_NATIVE_HOST_PATHS_UNMAPPED=true`. Root runners and trusted jobs only. Step caching is off.

Also refused: one name at two targets or two volumes at one target; a target that is
relative, has `..`, is `/`, is under `/proc`, `/sys` or `/dev`, or is one the runner mounts itself
(`/__w`, `/__t`, `/__e`, `/github/home`, `/github/workflow`, `/var/run/docker.sock`); a source that
is not a Docker volume name (`[a-zA-Z0-9][a-zA-Z0-9_.-]+`); and a named
volume the job's `services:` also list. A volume over the workspace, `RUNNER_TEMP` or a cache
volume's mount fails the job, naming both.

**`ports:`** (on a root runner, `native/publish.zig`, `-p` grammar): a relay of the runner's binds
the host's address and port, then joins the job's namespace and becomes the job's `nobody` with
the steps' seccomp filter. The runner's firewall is untouched and a crash leaves no rule. Defaults
differ from Docker on purpose:

- **127.0.0.1 only** unless `RUNNER_NATIVE_PORT_ADDRESSES` says otherwise (`0.0.0.0` for all).
  Beyond loopback, the relay refuses peers in local containers (the job subnet, any host bridge's
  subnet, routed veths, tun/tap), and every peer beyond loopback when the routes cannot be
  read. A host whose LAN NIC is enslaved to a bridge (`br0` for VMs) has its LAN treated as local
  containers too: publish on a specific address and let the firewall decide. A peer at 127/8 is
  always let through, which assumes the kernel drops 127/8 sources arriving on other interfaces,
  as it does unless `route_localnet` is on for one (kube-proxy turns it on). With it on for a
  bridge, a container there can send a UDP datagram that appears to come from 127.0.0.1, so don't
  publish UDP ports beyond loopback on such a host.
- **Host ports in 49152-65535** (`RUNNER_NATIVE_PORT_RANGE`), never below 1024, never the
  runner's own endpoints' ports.
- **Bounded**: 64 ports, non-blocking connects, idle connections closed after 5 minutes
  (`RUNNER_NATIVE_PORT_IDLE_TIMEOUT`), UDP clients capped per second.
- Untrusted jobs publish nothing; ranges, IPv6, `sctp` and rootless runners fail the job.

### Devices

A job may use the machine's `/dev/kvm` and its NVIDIA GPUs where the operator says so
(`native/devices.zig`). Off by default: `RUNNER_NATIVE_DEVICES=kvm,nvidia` allows both, or either
alone. Only a root runner gives one, and only to a job it vouches for: never to a fork's pull
request. No other device of the host's is ever given.

| Job | What it has |
|---|---|
| No `container:` | Every device allowed, as a step on GitHub's Linux machines has `/dev/kvm`. |
| `container:` | What its `options:` ask for: `--device /dev/kvm`, `--gpus all`. |
| `docker run` in a step (the [Docker API](docker-api.md)) | What its own `--device /dev/kvm` and `--gpus` ask for, whatever the job itself has. |
| The operator's [job hooks](OPERATIONS.md#job-hooks) | What the job's own steps have: they run in the same sandbox. |
| Services, Docker actions, `docker build` | None. |

A job that asks for a device it may not have fails in "Set up job", naming the setting. A job that
did not ask, and may have none, runs as it always did.

`--gpus` takes `all`, a number, `count=` and `device=0,1` (quoted, as Docker's CLI wants it), with the
capabilities `gpu`, `compute` and `utility`. Cards are numbered as `nvidia-smi` numbers them. A card's
UUID, `graphics` and other capabilities, a card's node by `--device /dev/nvidia0`, a CDI name
(`nvidia.com/gpu=all`) and GPUs of other makers are refused.

**What the job gets.** Nodes in its own `/dev`: `kvm`; for GPUs `nvidiactl`, `nvidia-uvm` and
`nvidia<n>` for each of its cards. The helper makes them on a tmpfs of its own, with the numbers the
host's nodes have and mode 0666, since the owner and group of the host's `/dev/kvm` have no id in the
job. The host's nodes are not touched. The job gains no capability, the seccomp filter is the same, and
`/dev/nvidia-uvm-tools`, `/dev/nvidia-modeset` and `/dev/nvidia-caps` (MIG) are left out.

**The driver's files.** A GPU's user libraries must be the kernel module's exact version, so an image
cannot bring them. The host's are bound, each file read-only, nosuid and nodev, into the image's
library directory (`/usr/lib/<arch>-linux-gnu`, else `/usr/lib64` or `/usr/lib`), where its loader looks
with no `ldconfig`: `libcuda.so.1`, `libnvidia-ml.so.1`, `libnvidia-ptxjitcompiler.so.1`, the compiler
libraries those load, and `nvidia-smi`. These are what nvidia-container-toolkit calls `compute` and
`utility`. The toolkit is not needed. CUDA itself (`libcudart`, `nvcc`) comes from the job's image.

**When it is checked.** At the start, a device that is not there stops the runner, saying what is
missing (`zig-runner --check` says it too). Each job checks again: a card that is gone, or a driver
updated without a reboot, is closed for it with a `device_closed` warning.

**No step is replayed** in a job that has a device, since what a step does with one is in no key. With
the setting on, that is every vouched job with no `container:`, so allow devices on the runners that
need them and send such jobs there by label.

**What it exposes.** Allow a device only where you would trust the job with the machine:

- **More kernel to attack.** `/dev/kvm` opens KVM's ioctls to the job, and a GPU opens NVIDIA's kernel
  driver, which is large. A bug in either can be a way out of the sandbox. The seccomp filter does not
  look inside an ioctl.
- **A shared card.** With `RUNNER_COUNT` above 1, or several `docker run`s, jobs use the card at the same
  time. Nothing divides its memory or its time between them, and one job can fail another by using it up.
  `nvidia-smi` shows a job the whole card's use. For one GPU job at a time, use a runner with
  `RUNNER_COUNT=1`.
- **The card's memory.** The runner does not clear it between jobs, and it is in no job's `memory.max`. On
  the one driver tried (595), a job that read 5 GB of new memory after another had filled it found nothing
  of the other's. That is the driver's doing, not a promise of the runner's.
- **The card's state.** Persistence, power limits, clocks and compute mode need the host's
  `CAP_SYS_ADMIN`, so a job cannot change them. A job that hangs the card leaves it hung for the next.

**Limits.** An image needs glibc: the driver's libraries do not load in Alpine. The step that many
workflows have to open `/dev/kvm` with a udev rule (`99-kvm4all.rules`) is not needed, and its
`udevadm` calls fail where there is no udev, as in a job. MIG slices are not supported.

### Job priority (#549)

A job has a level 0 to 9 (`low` 1, `normal` 4, `high` 7; a policy file, or `ZIG_RUNNER_PRIORITY` in
the job's `env:` up to `RUNNER_PRIORITY_ENV_MAX`). Waiting jobs start in order of the level they
have risen to (one level per `RUNNER_PRIORITY_AGE_SECS`), and a native job's cgroup gets
`cpu.weight`, `io.weight` and, for a high one, `memory.low` from its level. A missing controller
skips that part, said in "Set up job" and `kind=priority_not_applied`. A job's own `--cpu-shares`
wins.

**Freezing** (`RUNNER_PRIORITY_FREEZE`): under memory pressure a lower job's steps are frozen for a
higher one, at most `RUNNER_PRIORITY_FREEZE_MAX_SECS` (90 s) at a time. Freeze time moves the
step's and job's deadlines (`paused_ms=` on `step-end:`). Never while the job holds a file lock
another process waits for (`/proc/locks`). Cancel, timeout and shutdown thaw first. A stale freeze
from a dead runner is cleared by the next job.

### P7: Docker actions

**`docker://` steps** (`native/docker_action.zig`): a sandbox in the image, a second overlay under a
layer of the container's own, with the workspace, `/github/home`, `/github/file_commands` and
`/github/workflow` bound in from the job's overlay, as GitHub binds them. The command starts as
`docker run` starts it, as root, in the job's network. The env, inputs and file commands are the
shared step code's. A non-root image `USER` gets the shares through idmapped layers
(`sandbox.jobView`) that swap the job's user with the image's, so nothing is copied or chowned.
An image that cannot be pulled, a `USER` the image's /etc/passwd or /etc/group lacks or that lies
past the job's 65536 ids, and a non-root `USER` on a rootless runner fail the job. A secret in
`with: args` is on the action's command line, readable in `/proc/<pid>/cmdline` as on GitHub:
secrets belong in `env:`.

**The Dockerfile builder** (`native/dockerfile.zig`). `parse` reads a Dockerfile as Docker does;
`plan` evaluates each instruction into the image's config and a key,
`sha256(parent key, instruction as evaluated, what it reads)`, where a `COPY` reads its sources'
content and a `RUN` its env and build arguments. `build` takes each layer from P2's store by key or
makes it (`COPY`/`ADD` by the runner, `RUN` in the sandbox, `Backend.execBuild`) and publishes it.
Layers are keyed with the store's format, the trust scope and the userns mode
(`layers.layerKey`). The chain starts from the base image's manifest digest, so a moved tag changes
every key.

Supported: multi-stage builds and `COPY --from`, wildcards, `.dockerignore`, `ADD` of an http(s)
URL, heredocs, `SHELL`, `--chown`, `--chmod`, `--link`, `FROM scratch`, `FROM --platform` the
runner's own, and a `RUN` as a non-root `USER` on a root runner. That RUN runs as the user's ids
and supplementary groups from the image's /etc/passwd and /etc/group as the layers below it have
them, with its home; a user the image lacks fails the RUN with why. A rootless runner's job has one
id, so it refuses such a RUN. `ADD` of a context file that is a tar (plain, gzip or zstd, told by
its content as Docker tells it, not its name) unpacks it into the destination with the image
layers' extractor: its modes, and on a root runner its owners, and a `.wh.` name is a file. A file
that is no tar is copied. `RUN --mount=type=cache` binds a cache volume at its target for that
RUN: `id` (the target when none is given), `sharing` (`shared`, `locked`, or `private`, which gets a
fresh copy of its own while another RUN holds the cache), `ro`, and `uid`, `gid` and `mode` for its
root. It is kept at `volumes/<owner>/<repository>/<scope>/buildkit/<id>`: one repository's, in the
trust scope its layers are kept in, so no other repository's build, nor a fork's pull request,
plants what a trusted build reads. What is in it is in neither the RUN's layer nor its key, and it
is evicted with the other cache volumes (least recently used, past `RUNNER_NATIVE_VOLUMES_MAX_MB`),
so a RUN must be able to fill it again. Not: `ADD` of an xz or bzip2 archive (Zig's xz decoder holds a whole
block in memory, and there is no bzip2 one), `ADD --chown`/`--chmod` of an archive,
`ADD` of a git repository, `ONBUILD`,
a `RUN --mount` other than a cache (or a cache `from=` a stage), `RUN --network`/`--security`, `COPY --parents`/`--exclude`, a heredoc script that starts `#!`, an
escape directive other than `\`, another platform. Those fail the job; closing them is stage 1c of
[docs/docker-api.md](docker-api.md).

`ADD <url>` is fetched on the host's network, so the address is checked on every connect and
redirect: loopback, link-local, cloud metadata addresses, the job subnet and Docker bridges are
always refused; RFC1918, CGNAT and ULA unless `RUNNER_NATIVE_ADD_ALLOW_PRIVATE=1`. Behind a proxy,
an `ADD` by name fails unless `RUNNER_NATIVE_ADD_VIA_PROXY=1`.

Differences from BuildKit on purpose, checked weekly by `.github/scripts/compare/dockerfile-diff.sh` against
the fixtures in `runner/tools/dockerfile_oracle`: a `COPY --from` a stage is keyed by the stage's
key, not a checksum of what it copies; identical instructions in two stages share layers; `WORKDIR`
makes no empty layer; a fetched action's context has no `.git`; no build timestamps; `--chmod`
makes the directories it creates 0755.

**What a fetch needs of the job's image:** a shell, coreutils, and git, or `tar` and `gzip` with no
git. `find` is used when it is there.

**The action loader** (`native/actions.zig`). `preload` fetches every remote action of the job
(composite actions' nested ones too) by git in the job's image, before "Set up job", into the job's
layers at `/github/_actions/<owner>/<repo>/<ref>`, keyed by repository, resolved commit and step
user, whose files they are, as on GitHub: an action may change its own. A fetch
that fails on the network is retried (`steps/fetch_retry.zig`: up to 5 attempts, 4-32 s apart with
jitter, within a 180 s budget per job; never a 404, refused credentials or a cut past 64 MiB), each
retry a `##[warning]` in the log. git ends a transfer under 1 KB/s for 30 s. The built-in checkout
is retried the same way.

**JavaScript actions** run through the shared step code (`js.zig`); the runtime
(`oven/bun` or `node`, a musl build in a musl image) comes from P3's pull and is bound read-only,
nosuid, nodev.

**Local actions** are judged by their own step, from the workspace as earlier steps left it, so a
local action an earlier step wrote or changed is read as it is then. A Dockerfile action is built
from a view of the job's layers.

**Images with no git** (`native/tarball.zig`): when git is missing in the job's image, the checkout
and action fetches use the repository's tarball, downloaded by the runner (the token to the first
host only) and extracted with the image's `tar`, modes normalised as git's. No `.git`, history,
tags, submodules or LFS content, as with actions/checkout without git. `sparse-checkout` is not
applied there either (the tarball is the whole tree, as actions/checkout's download is), and the
log says so. On GitHub the checkout's tarball is the REST API's (`/repos/{o}/{r}/tarball/{ref}`); on
a Gitea or Forgejo instance, which has no such endpoint, it is the instance's archive
(`/api/v1/repos/{o}/{r}/archive/{ref}.tar.gz`), with the task's token. A download that fails
fails the step with a `##[error]` line naming the URL (its host) and the HTTP status; the token
is never in it.

**Sparse checkouts** (`sparse-checkout`, `sparse-checkout-cone-mode`): as actions/checkout v4+
does, the patterns (one a line, trimmed, blank lines dropped) are set after the fetch and before
the checkout, `git sparse-checkout set --cone` by default and `--no-cone` (gitignore-style
patterns) when cone mode is `false`. The fetch takes `--filter=blob:none`, whatever
`fetch-depth` is, so only the content of the files the patterns cover is fetched. A later git
command that needs another file's content fetches it from origin; for a private repository that
needs credentials, which the built-in checkout does not leave behind (`persist-credentials` is
ignored). The flags and patterns are in the fetch's script, which is its step key, so a sparse
checkout and a full one (or two with other patterns or another mode) never replay one another's
layer. `hashFiles()` reads the job's layers, so it hashes only the files the checkout left.

### The job's Docker API (#448, stages 1a and 1b)

`RUNNER_NATIVE_DOCKER_API=true` (off by default) serves a Docker-compatible API per job
(`native/docker_api.zig`), so the `docker` CLI in a step talks to the runner, not to a daemon.

- **The socket** is `<job directory>/docker.sock`, bound into every step and Docker action at
  `/var/run/docker.sock`, never the host's. `DOCKER_HOST` is set unless the image, container or
  workflow sets it. A job whose volumes cover the path gets no API, nor does a job whose cache
  scope is `untrusted` (one the runner does not vouch for, or a fork's pull request) unless
  `RUNNER_NATIVE_DOCKER_API_UNTRUSTED=true`.
- **What it answers** is listed once, in [docker-api.md, "What is served"](docker-api.md#what-is-served)
  (`docker_api.endpoints`); everything else is 501 "not supported by zig-runner yet", BuildKit's
  classic `/build?version=2` with a hint. The stages still to come (compose, ...) are in the same
  document.
- **The job's own images** (`native/docker_images.zig`): tags are the job's alone and go with it;
  an image's ID is the runner's own, not Docker's.
- **`docker build`** (classic, `DOCKER_BUILDKIT=0`; plain `docker build` runs buildx, below) is built by the runner's own Dockerfile builder,
  the one Dockerfile actions use (`native/api_build.zig`). The context is received into the job's
  directory (at most 2 GiB and 500,000 entries), unpacked by the image layers' extractor, and
  removed after. `-t`, `-f`, `--build-arg`, `--target` and `--no-cache` work, and a Dockerfile's
  `LABEL`s are in the image's config (`docker image inspect`). `--label`, `--platform`
  for another architecture, `--network` other than the default, and the other options the classic
  builder has are refused before the context is read. Each RUN's output streams back as the build's
  progress; layers go to the native store, keyed as a Dockerfile action's are, so a second build
  reuses them. `FROM` and `COPY --from` take the job's own images first (an image an earlier
  build made, as its layers), then the native store's.
- **`docker push`** (stage 3) sends one of the job's images to a registry (`native/api_run.zig`
  over `native/oci/push.zig`), with `docker login`'s credentials (`X-Registry-Auth`: a password,
  an identity token or a registry token), which reach only the registry and its token service.
  Its layers become gzip OCI blobs once, kept in the image store, and its manifest gets real OCI
  digests; `docker push --all-tags` pushes each tag. The push is made from the runner's network:
  on a root runner it is never to a loopback, link-local or unspecified address, which are not
  the job's there.
- **`docker buildx build`** (stage 5; `docker build` too, and `docker/build-push-action` with
  buildx's `docker` driver) is served by BuildKit's API: `POST /grpc` and `POST /session`, upgraded
  to HTTP/2 (`native/h2.zig`, `native/protobuf.zig`, `native/buildkit.zig`). The runner answers
  `Control` and the gateway's `LLBBridge` calls, fetches the Dockerfile and the context through the
  CLI's session (`FileSync/DiffCopy`, the `.dockerignore` applied by the client), and builds with
  the same builder. A private base image is pulled with the client's `docker login`, through the
  session (`Auth/Credentials`, and tokens the client fetches by `Auth/FetchToken`). `--load`,
  `--push` (the session's credentials), `--iidfile` and
  `--metadata-file` work, with a `mode=min` or `mode=max` SLSA provenance (max with the Dockerfile
  and the builder's plan, never an LLB the runner did not make): pushed as an attestation manifest
  in an image index, as Docker does. A `type=gha` cache (`--cache-from`, `--cache-to`) is the
  layer store, in the job's trust scope; any other cache type (registry, inline, local, s3,
  azblob) is skipped, the build going on without it, with a warning in its status naming the type
  and why. What it cannot honour (SBOMs, `--pull`, other exporters and platforms, ...) fails the
  build naming it. A `docker-container` builder
  (`setup-buildx-action`'s default) is stood in for: no container runs, and its builds are the
  runner's, as on the `docker` driver. See [docs/docker-api.md](docker-api.md), stages 5 and 5b.
- **A build runs during the step that asked for it**, on the API's thread, while the job thread
  waits on the step. It uses none of what the step does: its own stop handle, its own overlay
  directories, and no Docker socket in its RUNs. Builds run one at a time. When the step ends, what
  a build is running is stopped, and the job waits for the build to return.
- **Bounded**: 8 connections, deadlines on every read and write, malformed requests 400, and a
  token bucket of 100 requests a second per job.
- **Step cache**: a step that makes any request beyond ping, version and info is not stored, whatever
  the answer: what it did or saw is the job's images, which no key holds.
- **The log**: one `kind=native_docker_api` line per job that used it.

### hashFiles()

`native/hash_files.zig` reads the job's layers merged by lookup, without mounting them, and runs
glob.zig over them. Links are resolved on the merged paths with `/` as the job's root, never on the
host's. A result needs no new key: it is a function of the layers below the step. Each call is
bounded: 1,000,000 entries, 200 million path components, GitHub's 120 s
(`RUNNER_NATIVE_HASHFILES_TIMEOUT_S`), and memory: each call has its own allowance, and a bigger
call queues for the whole limit (`RUNNER_NATIVE_HASHFILES_MEMORY_MB`, default min(1 GiB,
MemTotal/8)).

### P8: the key format

The step store's key format, as P2 hashes it: a u64 tag (0 a base, 1 a step or a fetch, 2
output-keyed), the parent's key (for a base, the digest below it), the script, the count and
bindings of the stable environment in the container's order (volatile names, `ZIG_RUNNER_EVENT`,
`ZIG_RUNNER_RAN`, `ZIG_RUNNER_MARK` and `ZIG_SECRET_*` dropped), then the uid, gid, working
directory and kept files, every field prefixed with its length as a u64 little-endian. Layer
digests are a sorted walk with each entry's xattrs counted.

The format is held by fixed vectors: `runner/src/native/testdata/step_keys.tsv`, checked by
`runner/src/testing/key_vectors.zig` (steps, bases, the digest below a base, Dockerfile build keys,
layer digests). A format that sorts the environment or drops a length, a count or a tag fails them
on purpose.

(The Lean proofs of this format were removed on 2026-12-06.)

### P9: Pi validation, then the decision

The plan was to run the full pool natively on the Pi (aarch64) and the laptop (real workloads,
hostile-job tests, cache growth, the memory gate), then retire Dagger or keep a hybrid by the
criterion below. The decision taken (2026-12, #727, #729) was to retire Dagger, to cut what the
runner takes to maintain; native's remaining gaps are now jobs that fail, saying why.

## The revert criterion, as it was

Before that decision, the plan was to stop at a hybrid (native for what it covered, Dagger for the
rest) if, on real workloads on the laptop and the Pi, the median job's wall time improved by less
than 10% against Dagger (the replayed job by less than 50%), runner CPU per job by less than 20% on
the Pi, or native showed a correctness or containment gap it could not close. It is kept as the
record of what native was held to.
