# zig-runner

[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/Open-Blue/zig-runner/badge)](https://scorecard.dev/viewer/?uri=github.com/Open-Blue/zig-runner)

A self-hosted GitHub Actions runner written in Zig. One small process runs many runners, and each
job's steps run natively: the runner runs them itself, with Linux namespaces, overlayfs, cgroup v2
and seccomp, and keeps each step's result in a layer store so a rerun with the same inputs is
replayed instead of run. The image pull, layer store and sandbox are Zig in this repository, with
no Docker daemon, runc, containerd or Dagger engine. See
[docs/native-backend.md](docs/native-backend.md). A job the native backend cannot run yet fails in
"Set up job", saying why.

It is built for trusted jobs on machines you own. It splits jobs by trust, keeps untrusted jobs
away from trusted caches, and takes a job only when the machine has the memory for it.

## Quick start

The runner runs as root, as a systemd service, on Linux 5.19 or later with cgroup v2. It needs no
Docker (only the Compose deployment below uses it). Get the binary one of two ways:

- **A release.** Binaries and images are on the
  [releases page](https://github.com/Open-Blue/zig-runner/releases), each with signed build
  provenance. [docs/OPERATIONS.md](docs/OPERATIONS.md), "Updating", downloads one, checks it and
  installs it as `/usr/local/bin/zig-runner`, with the GitHub CLI (`gh`, signed in, or with no
  login from the release's own provenance bundle); the same commands make a first install. You still need a checkout (or the `deploy/` files) for the
  settings and the service below.
- **A build.** You need Zig 0.17 and, on a bare machine, `git curl xz-utils sudo nftables iproute2
  util-linux procps` (the native backend needs the last four). `.github/scripts/install-zig.sh`
  installs the pinned Zig after checking ziglang.org's published checksum and prints where it put
  it (under `/tmp` unless `RUNNER_TOOL_CACHE` names a directory); or download it from
  [ziglang.org](https://ziglang.org/download/) and check the checksum yourself. The build also
  downloads a pinned Rust toolchain for the network library, about 1 GB in
  `~/.cache/zig-runner-rust` ([docs/rust-net.md](docs/rust-net.md)). A cold build takes about five
  minutes on a fast machine, and took 12 on a 4-vCPU VM.

  ```sh
  cd runner
  zig build -Doptimize=ReleaseSafe
  sudo install -m 0755 zig-out/bin/runner /usr/local/bin/zig-runner
  ```

Then, from the repository's root, install the settings, check the machine, and install the
service and start it:

```sh
sudo install -m 0600 deploy/runner.env.example /etc/zig-runner.env   # set GH_TOKEN (or a GitHub App) and GH_SCOPE in it
sudo zig-runner --check --env-file=/etc/zig-runner.env               # needs no token yet; changes nothing
sudo install -m 0644 deploy/zig-runner.service /etc/systemd/system/
sudo systemctl enable --now zig-runner
journalctl -u zig-runner -f
```

`zig-runner --check` says, a line per check, whether this machine can run native jobs with these
settings: the kernel, the user, the jobs' ids and network, the host's forwarding and FORWARD policy,
nftables, cgroups, the store's place and whether its caps fit the disk, and one sandbox run in a
throwaway store. It ends `check: ready` (exit 0) or `check: not ready, N failures` (exit 4).
Something less safe than the default (a FORWARD policy of ACCEPT, jobs without limits, a rootless
runner) fails it unless accepted by name, which still prints its warning:
`sudo zig-runner --check --env-file=/etc/zig-runner.env --accept-unsafe=forward-policy`. It needs
no token, contacts no one, and changes nothing on the host: it does not turn on forwarding,
make the store or the jobs' cgroups, or pull an image (`--check=pull` pulls the default image into
its throwaway store too). `--env-file` reads the service's env file as systemd does, so it sees
what the service will ([docs/OPERATIONS.md](docs/OPERATIONS.md), "Checking a machine").

`GH_SCOPE` is `owner/repo`, or `org:NAME` for an organization. Until the token is set, the journal
says `error: kind=config detail="No GitHub credentials: ..."` and the service stays stopped (exit 1
is not restarted); set it and `sudo systemctl restart zig-runner`. Before it registers, the runner
checks that the machine can run native steps, and exits 4 with the reason if it cannot (see
"What the machine needs", below). To run it under Docker instead,
`docker compose -f deploy/compose.yaml up`.

[.github/scripts/fresh-install.sh](.github/scripts/fresh-install.sh) builds it, runs the native
tests as root and runs a job, with no token, on a throwaway machine
([docs/OPERATIONS.md](docs/OPERATIONS.md), "A fresh install").

### What the machine needs

A root runner makes each job's sandbox itself ([docs/native-backend.md](docs/native-backend.md),
"What the runner needs"); `zig-runner --check` says what of it this machine lacks. On a stock
Debian or Ubuntu machine nothing needs installing beyond the packages above, but the runner changes
the host in two ways you should know of:

- It turns on IPv4 forwarding (`net.ipv4.ip_forward=1`) for the jobs' NAT, host-wide, and leaves it
  on.
- With forwarding on, a host whose FORWARD policy is ACCEPT (a bare machine has no filter at all)
  routes for its neighbours, and the runner warns at every start: `the host's FORWARD policy is
  ACCEPT (or it has no filter) ...` (`zig-runner --check` fails on it). The jobs' traffic has
  rules of its own, so drop the rest:

  ```sh
  sudo nft add table ip filter
  sudo nft add chain ip filter FORWARD '{ type filter hook forward priority 0; policy drop; }'
  ```

  That lasts until a reboot; to keep it, put it in your firewall's configuration
  (`/etc/nftables.conf` on Debian and Ubuntu, with `nftables.service` enabled). A machine with
  Docker or ufw has a DROP policy already.

The native store, `/var/lib/zig-runner/native`, holds images, layers and cache volumes. By default
it may grow to about 34 GB (10 GB of layers, 16 GB of volumes, 8 GB of images), and it keeps 10% of
the disk free by evicting ([docs/native-backend.md](docs/native-backend.md), "Running it" and
"Eviction", name the settings). `zig-runner --check` fails when those caps and that floor are more
than the disk can hold, saying by how much to lower them.

## Configuration

Every setting is in [deploy/runner.env.example](deploy/runner.env.example), with what it does and
why its default is what it is. The ones most setups touch:

- **Authentication.** Either `GH_TOKEN`, or a GitHub App, which reaches only the repositories it is
  installed on: `GH_APP_ID` (the App's ID or Client ID) and `GH_APP_PRIVATE_KEY_FILE` (or
  `GH_APP_PRIVATE_KEY`). The App needs "Administration: read and write" on a repository, or
  "Self-hosted runners: read and write" on an organization. The runner mints installation tokens
  and refreshes them before they expire. Or neither, as actions/runner's `config.sh --token`:
  `RUNNER_GITHUB_REGISTRATIONS=true` with a registration token (`RUNNER_GITHUB_REGISTRATION_TOKEN`)
  registers each slot's runner once and keeps it, with no API credential on the machine. See
  [docs/OPERATIONS.md](docs/OPERATIONS.md), "Registering with a registration token".
- **Trust.** `RUNNER_TRUSTED_REFS` and `RUNNER_TRUSTED_EVENTS` say which jobs a runner runs, and
  which of them share the repository's trusted caches. An unset `RUNNER_TRUSTED_REFS` trusts
  nothing. `RUNNER_REFUSE_FORKS=true` also refuses every fork's pull request. See [docs/OPERATIONS.md](docs/OPERATIONS.md), "Environments".
- **Gitea and Forgejo.** `RUNNER_PLATFORM=gitea` (or `forgejo`) with `RUNNER_GITEA_URL` and a
  registration token serves an instance instead of GitHub, with no GitHub credentials. See
  [docs/GITEA.md](docs/GITEA.md): install, registration, labels, trust, where actions come from.
- **Memory.** The memory gate is on by default: a runner asks GitHub for a job only while the
  machine has room for it. See [docs/OPERATIONS.md](docs/OPERATIONS.md), "Memory".
- **Machines that run only when there is work.** `RUNNER_IDLE_EXIT=15m` stops a runner that has
  had no job for 15 minutes, with exit 6, which a systemd drop-in turns into a power-off; on the
  host, `zig-runner scale` starts the machine again when a job is queued for it, and of
  several starts only as many as the jobs need. See
  [docs/OPERATIONS.md](docs/OPERATIONS.md), "Machines that run only when there is work".

### Rootless native runners on Ubuntu

On Ubuntu 23.10 and later, AppArmor lets only programs with a `userns` rule make user namespaces
(`kernel.apparmor_restrict_unprivileged_userns=1`), and a rootless native runner needs one. Rather
than lift the sysctl for the whole machine, install the profile in `deploy/apparmor/`, which grants
it to `/usr/local/bin/zig-runner` alone and confines nothing else:

```sh
sudo install -m 0644 deploy/apparmor/usr.local.bin.zig-runner /etc/apparmor.d/
sudo apparmor_parser -r /etc/apparmor.d/usr.local.bin.zig-runner
```

The profile attaches by path, so edit it if the runner is installed elsewhere. Root runners don't
need it. The runner never installs it, but when the restriction stops its
sandbox, the error names it.

The profile is not all a rootless runner needs. A rootless runner is for tests and the laptop
([docs/native-backend.md](docs/native-backend.md), "Rootless"): it maps only your own user, so it
cannot provision the default image, and it needs a cgroup delegated to it. A saved job ran rootless
on a fresh Ubuntu 26.04 with:

```sh
RUNNER_NATIVE_ROOTLESS=1 RUNNER_NATIVE_CGROUP=self \
  RUNNER_NATIVE_ROOTFS=$HOME/rootfs RUNNER_STEP_USER=root \
  systemd-run --user --scope -p Delegate=yes zig-runner ...
```

where `$HOME/rootfs` is an unpacked image such as Ubuntu Base's tarball. Each one left out fails
the job in "Set up job", saying which.

## Documentation

| Document | For |
| --- | --- |
| [docs/OPERATIONS.md](docs/OPERATIONS.md) | Running it: trust and environments, caches, updating to a release, rebooting, machines that run only when there is work, memory |
| [docs/GITEA.md](docs/GITEA.md) | Serving a Gitea or Forgejo instance: setup, labels, trust, actions, variables, services |
| [docs/native-backend.md](docs/native-backend.md) | The native backend's design as it stands |
| [docs/RUNNER-LOGIC.md](docs/RUNNER-LOGIC.md) | How it works: the runner's logic, section by section |
| [docs/TRACE-A-JOB.md](docs/TRACE-A-JOB.md) | One job followed through the code, a rerun from the cache, and a cancel |
| [docs/EXTENDING.md](docs/EXTENDING.md) | Adding to it: worked examples at each extension point |
| [docs/docker-api.md](docs/docker-api.md) | The plan for `docker build`, `run` and `push` in steps, with no daemon |
| [docs/BENCHMARKS.md](docs/BENCHMARKS.md) | Measurements on the reference machine, a Raspberry Pi 5 |
| [docs/SCALING-STUDY.md](docs/SCALING-STUDY.md) | The scaling study on kingfisher (#528): the results, what limits each runner, and how to run it again |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Changing it: set-up, hooks, branches and versions, tests, the changelog |
| [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) | The code of conduct (Contributor Covenant 2.1), and where to report a breach |
| [docs/CI.md](docs/CI.md) | The CI pipeline, workflow by workflow, and how it is hardened |
| [docs/STYLE.md](docs/STYLE.md) | Code style |
| [proofs/README.md](proofs/README.md) | The SPIN models of the native store |
| [docs/SECURITY.md](docs/SECURITY.md) | Reporting a vulnerability |
| [docs/CHANGELOG.md](docs/CHANGELOG.md) | What changed in each release |

## Repository layout

- `runner/`: the source, `build.zig`, and the `Dockerfile` for the runner image
- `deploy/`: the systemd units (the runner, its idle power-off drop-in, the scaler), the Compose
  file, example env files, the AppArmor profile
- `db/migrations/`: the schema for the optional Postgres mode (run state and logs)
- `proofs/`: SPIN models of the native store

## Origin

The runner was developed in
[Lementknight/zig-actions-runner](https://github.com/Lementknight/zig-actions-runner), together
with a read API and a frontend by [@philgutowski](https://github.com/philgutowski), the Tiger Data
schema by [@rafayet-git](https://github.com/rafayet-git), and the design documents, specification,
deployment guide, measurements and Agda proofs. Releases v0.1.0 and v0.2.0 were made there. This
repository carries the runner's history, and only what it needs to build, run and deploy.

Comments in `runner/src`, `db` and `proofs` cite three documents from that work ("SPEC §3",
"DESIGN §6", "STUDY.md §3.6"). They are at the commit the runner was split from, so the section
numbers match:
[SPEC.md](https://github.com/Lementknight/zig-actions-runner/blob/7641a69/docs/SPEC.md)
(configuration, the GitHub protocol, the database, what differs from GitHub's runner),
[DESIGN.md](https://github.com/Lementknight/zig-actions-runner/blob/7641a69/docs/DESIGN.md) (the
design) and
[STUDY.md](https://github.com/Lementknight/zig-actions-runner/blob/7641a69/docs/STUDY.md) (the
experiments).

## License

See [LICENSE](LICENSE). Vendored third-party code is listed in
[docs/THIRD_PARTY.md](docs/THIRD_PARTY.md).
