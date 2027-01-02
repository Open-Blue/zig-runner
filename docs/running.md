# Running zig-runner

How to install the runner, decide what it may run, and keep it healthy. For Gitea and Forgejo, read
[gitea.md](gitea.md) too. Settings are lines in `/etc/zig-runner.env`, explained in
[deploy/runner.env.example](../deploy/runner.env.example).

## Install

The [quick start](../README.md#quick-start) installs a release as a systemd service, with
`zig-runner setup`. In a script, give it `--token` and `--firewall`, and it asks nothing.
The token may be a personal access token ("Get a token", below): `setup` uses it once and keeps nothing.

Each run adds one runner, which runs one job at a time. It is a service of its own, named after the
repository or by `--name`:

```sh
systemctl list-units 'zig-runner@*'          # the runners on this machine
sudoedit /etc/zig-runner/NAME.env            # one's settings; then restart it
sudo systemctl restart zig-runner@NAME
```

To remove one, stop it, delete its files, and remove it on GitHub, Gitea or Forgejo under Settings,
Actions, Runners:

```sh
sudo systemctl disable --now zig-runner@NAME
sudo rm -r /etc/zig-runner/NAME.env /var/lib/zig-runner/github-registrations-NAME
# On Gitea and Forgejo: /etc/zig-runner/NAME.env /var/lib/zig-runner/gitea-runner-NAME.json
```

**In a virtual machine.** With `--vm`, the runner gets a virtual machine of its own, so a job that
breaks out of its container is still not on your machine:

```sh
sudo apt install incus qemu-system-x86 ovmf     # on arm64: incus qemu-system-arm qemu-efi-aarch64
sudo incus admin init --minimal
sudo zig-runner setup --url https://github.com/OWNER/REPO --vm
```

Each run makes one more, from Ubuntu's cloud image, named `zig-runner-NAME`. It starts with your
machine and stays on. It has 4 processors, 8 GiB of memory and a disk that grows to 60 GiB;
`--cpus` and `--memory` change the first two. `setup` refuses when the memory of the machines Incus
runs, plus 2 GiB for yours, is more than there is, unless you add `--overcommit`.

```sh
incus list                                      # the virtual machines
sudo incus exec zig-runner-NAME -- bash         # a shell in one, where the rest of this guide applies
sudo incus delete --force zig-runner-NAME       # then remove the runner on its page
```

If `setup` says the virtual machine cannot reach the forge, your machine's firewall blocks Incus's
network. With Docker, see
[Incus's own guide](https://linuxcontainers.org/incus/docs/main/howto/network_bridge_firewalld/#prevent-connectivity-issues-with-incus-and-docker).
With `ufw`:

```sh
sudo ufw allow in on incusbr0
sudo ufw route allow in on incusbr0
sudo ufw route allow out on incusbr0
```

The rest of this guide says `/etc/zig-runner.env` and `zig-runner`, as in an install by hand. For a
runner made by `setup`, read `/etc/zig-runner/NAME.env` and `zig-runner@NAME`.

Three other ways:

**Install it by hand,** to use a token or a GitHub App, or to choose every setting first. Put the
release's program at `/usr/local/bin/zig-runner`, then, from a clone of this repository:

```sh
sudo install -m 0600 deploy/runner.env.example /etc/zig-runner.env   # then fill it in
sudo install -m 0644 deploy/zig-runner.service /etc/systemd/system/
sudo systemctl enable --now zig-runner
```

**Build it.** On a bare Debian or Ubuntu machine, install `git curl xz-utils` first. The script
installs the pinned Zig and prints where, so you can put that folder on your `PATH`. The build
downloads a Rust toolchain of about 1 GB.

```sh
.github/scripts/setup/install-zig.sh
cd runner && zig build -Doptimize=ReleaseSafe
sudo install -m 0755 zig-out/bin/runner /usr/local/bin/zig-runner
```

**Run it under Docker Compose,** as a privileged container on the host's network.

```sh
install -m 0600 deploy/runner.env.example deploy/runner.env   # then fill it in
docker compose -f deploy/compose.yaml up -d
```

## Get a token

The runner needs a credential to register itself with GitHub. Choose one:

| Credential | Settings | Choose it when |
|---|---|---|
| A token | `GH_TOKEN` | You want the simplest set-up. |
| A GitHub App | `GH_APP_ID`, `GH_APP_PRIVATE_KEY_FILE` | An organization owns the machine. Its tokens last an hour. |
| A registration token | `RUNNER_GITHUB_REGISTRATIONS=true`, `RUNNER_GITHUB_REGISTRATION_TOKEN` | Nothing on the machine may manage your runners. |

A token or App needs "Administration: Read and write" on a repository, or "Self-hosted runners: Read
and write" on an organization. `GH_SCOPE` is `owner/repo` or `org:NAME`.

With a token or an App, each job gets a new runner registration. With a registration token, the
runners stay registered between jobs, and the token is needed only at the first start. It lasts an
hour, so raising `RUNNER_COUNT` later takes a new one. It also needs `openssl` on the machine.

`zig-runner token --env-file=/etc/zig-runner.env` makes a registration token from the first two.

## Choose what it trusts

A pull request can change a workflow and name any runner in `runs-on`. So the runner itself decides
what it runs, from facts that GitHub wrote into the job.

- `RUNNER_TRUSTED_REFS` names the branches and tags whose jobs it runs. Unset, it runs nothing.
- `RUNNER_TRUSTED_EVENTS` names the events. Unset, they are `push` and `workflow_dispatch`.
- `RUNNER_REFUSE_FORKS=true` also refuses every pull request that comes from a fork.

Any other job fails before its first step, and its log says why. Use one machine for each of these:

| The machine | `RUNNER_TRUSTED_REFS` | `RUNNER_TRUSTED_EVENTS` | `RUNNER_REFUSE_FORKS` |
|---|---|---|---|
| Builds `main` and releases | `refs/heads/main,refs/tags/v*` | unset | unset |
| Tests your own pull requests | `*` | `pull_request,merge_group` | `true` |

A `*` means "run it, but do not trust it": those jobs get separate caches, which trusted jobs never
read. They get no Docker API either, even where you turned it on. So a pull request cannot leave
something behind that a release build picks up. Each pull request has caches of its own, and the
merge queue's jobs share one set.

Do not run pull requests from strangers' forks on a machine that holds anything of value. For a
public repository, also set GitHub to ask for approval before it runs a fork's workflow.

## Check the machine

`zig-runner --check` says whether this machine can run jobs with your settings. It needs no token
and changes nothing. Run it as the user the service runs as:

```sh
sudo zig-runner --check --env-file=/etc/zig-runner.env
```

Each line is `ok`, `warn`, `fail` or `skip`. The last says `check: ready`, or `check: not ready`
with exit code 4. Add `=pull` to `--check` to download the default image and run a step in it too.

A setting that is less safe than the default fails the check until you accept it by name, such as
`--accept-unsafe=forward-policy`. The failing line prints the name to use.

**`forward-policy` fails on most new machines.** The runner turns on IPv4 forwarding, so that jobs
reach the internet. Without a firewall rule, the machine would then also pass traffic between its
neighbours. Drop that traffic with `nft`, from the package `nftables`. The jobs have rules of their
own. Docker and ufw already do this. If the machine hosts virtual machines, allow their traffic
first.

```sh
sudo nft add table ip filter
sudo nft add chain ip filter FORWARD '{ type filter hook forward priority 0; policy drop; }'
```

This lasts until a reboot. To keep it, add the same table to `/etc/nftables.conf` and enable
`nftables.service`.

**`disk` fails when the disk is small.** The store holds images, layers and caches in
`/var/lib/zig-runner/native`. It may grow to 34 GB, and it always leaves 10% of the disk free. Lower
`RUNNER_NATIVE_STORE_MAX_MB`, `RUNNER_NATIVE_VOLUMES_MAX_MB` or `RUNNER_NATIVE_IMAGES_MAX_MB` (10,
16 and 8 GB by default). Pull requests' volumes take at most half of the second.

## Memory

`RUNNER_COUNT` is the most jobs the machine runs at once. The runner takes fewer when memory is
short:

- It asks for a job only while the machine has room for one. It never touches a running job.
- It remembers what each job took, so a small job waits less than a large one. A new job reserves
  the most that any job took so far, or 256 MB on a new runner.
- All jobs together stay under about two thirds of the machine's memory. One job may use all of
  that. A job that needs more is stopped, and its log says so.

If jobs are stopped for memory, lower `RUNNER_COUNT`, or give the machine more. Prefer one runner
process with a higher `RUNNER_COUNT` to several processes on one machine, as several runs of `setup`
make: they share one store and wait for each other's new jobs, but each has the two thirds for itself.

## Update

Update by hand, from a release. `gh attestation verify` proves that the file was built by this
project's release workflow. It needs `gh` 2.49 or later, signed in.

```sh
tag=v1.2.3 file=zig-runner-linux-$(uname -m)
gh release download "$tag" --repo Open-Blue/zig-runner --pattern "$file" --pattern SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify "$file" --repo Open-Blue/zig-runner \
  --signer-workflow Open-Blue/zig-runner/.github/workflows/release.yml \
  --source-ref "refs/tags/$tag" --deny-self-hosted-runners
sudo install -m 0755 "$file" /usr/local/bin/zig-runner.new
sudo mv -f /usr/local/bin/zig-runner.new /usr/local/bin/zig-runner
sudo systemctl restart zig-runner            # made by setup: 'zig-runner@*'
```

Without a GitHub login, download the files with `curl`, and `zig-runner.provenance.intoto.jsonl`
from the same release too. Then add `--bundle zig-runner.provenance.intoto.jsonl` to the
`gh attestation verify` command.

A restart lets running jobs finish for up to 10 minutes (`RUNNER_STOP_GRACE_SECS`), then cancels
them. Before a reboot, run `sudo systemctl stop zig-runner` first.

## Which Ubuntu a job runs on

A job without `container:` gets the Ubuntu that its label names. `ubuntu-latest` and `ubuntu-26.04`
are 26.04. `ubuntu-24.04` and every other label are 24.04.

GitHub does not tell the runner which label a job used. A runner whose `RUNNER_LABELS` name both
releases has to ask, and in a private repository the workflow must allow it with
`permissions: actions: read`. `RUNNER_IMAGE=ubuntu:24.04` gives every job that one.

## Job hooks

A hook is a script of yours that runs before or after every job. Set
`ACTIONS_RUNNER_HOOK_JOB_STARTED` or `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` to the full path of a `.sh`
or `.ps1` file. A hook that fails also fails the job.

- Unlike with GitHub's runner, a hook runs inside the job's sandbox. It cannot clean up the machine.
- The job can read the script, so keep secrets out of it.
- To enforce a rule, use the started hook. By the completed one, the job may have changed things.

## Without root

`RUNNER_NATIVE_ROOTLESS=1` runs without root. It is meant for tests and laptops, and is less safe:
most jobs share the machine's network. It cannot prepare the default image, so give it one that you
unpacked, with `RUNNER_NATIVE_ROOTFS=/path` and `RUNNER_STEP_USER=root`.

Run it with `RUNNER_NATIVE_CGROUP=self` under a systemd user unit that has `Delegate=yes`. On
Ubuntu, install the AppArmor profile, which lets this one program make sandboxes:

```sh
sudo install -m 0644 deploy/apparmor/usr.local.bin.zig-runner /etc/apparmor.d/
sudo apparmor_parser -r /etc/apparmor.d/usr.local.bin.zig-runner
```

Jobs with `services:` also need the packages `uidmap` and `slirp4netns`, and a range of ids for the
user in `/etc/subuid` and `/etc/subgid`. The check's `services` line says what is missing.

## Machines that run only when there is work

A virtual machine can sleep while no job waits. **In the machine,** `RUNNER_IDLE_EXIT=15m` stops the
runner after 15 minutes without a job, with exit code 6. A systemd drop-in then powers the machine
off, after that code only. For the runners made by `setup`:

```sh
sudo install -D -m 0644 deploy/zig-runner-idle-poweroff.conf \
  /etc/systemd/system/zig-runner@.service.d/idle-poweroff.conf
sudo systemctl daemon-reload && sudo systemctl restart 'zig-runner@*'
```

For one installed by hand, the folder is `zig-runner.service.d` and the service `zig-runner`.

With several runners on the machine, set `RUNNER_IDLE_EXIT` for each: the last one to go idle powers
it off. One that went idle before stays stopped until the machine starts again, so its jobs wait
until then.

**On its host,** `zig-runner scale` watches the queue and runs a command when a job waits. Each rule
says which labels start which machine:

```text
builder: self-hosted, x86_64 = sudo multipass start builder
```

[zig-runner-scale.service](../deploy/zig-runner-scale.service) lists the commands that install it,
with [its settings](../deploy/scale.env.example) and [rules](../deploy/scale.rules.example).

- The command must do nothing when the machine is already up.
- Its token needs only "Actions: Read", for one repository.
- Keep `SCALE_COOLDOWN` shorter than `RUNNER_IDLE_EXIT`.
- The first job after a power-off waits for the machine to boot, usually a minute or two.

**Pause a machine** before you stop or change it, or the scaler will start it again:
`sudo touch /run/zig-runner-scale/builder`, the rule's name. Remove the file when you are done.

## Several machines

Machines with the same labels share the work with no further set-up: the forge gives each job to one
of them. Two options do better.

**Wake as few as possible.** The scaler can also listen to the machines. It then starts one machine
at a time, only when none awake has room, and lets one that is not needed reach its idle exit.

**Send jobs where there is room.** With the same set-up, a machine that is busy takes no new job
while the heaviest job it knows would have to wait there and could start at once on another machine
that is awake. Once that one is full too, both take jobs again. A job that a machine already has
never moves.

1. On the scaler, set `SCALE_LISTEN` to a private address and port, and `SCALE_CLUSTER_KEYS_FILE` to
   a file with one line for each machine: its rule's name, then a key from `openssl rand -hex 32`.
2. On each machine, set `RUNNER_CLUSTER_COORDINATOR=http://ADDRESS:PORT`, and
   `RUNNER_CLUSTER_KEY_FILE` to a file that holds that machine's key alone.
3. Make both files mode 0600, keep the clocks right with NTP, and open the port to the machines
   only.

The scaler starts from the top of the rules file and lets machines sleep from the bottom. If it
stops, every machine that is awake takes jobs as usual.

**Leave a job in the queue until it fits.** Normally a runner learns how large a job is only after
it has it. `RUNNER_SCALE_SET=NAME` (GitHub) tells GitHub how many jobs there is room for, and
workflows then say `runs-on: NAME`. It is still experimental for an organization or with a GitHub
App. On Forgejo, see [Choose jobs by memory](gitea.md#choose-jobs-by-memory).

## Watch it

`journalctl -u zig-runner -f` shows the runner's log. Add `-p info` to leave out the jobs' output.

| Line | What it tells you |
|---|---|
| `warn: kind=`, `error: kind=` | Something went wrong. The same event always has the same `kind`. |
| `health:` | Once a minute while jobs run: free memory, pressure, and what each job uses. |
| `job-end:` | How the runner's own memory changed over a job, and the traffic its firewall blocked. |
| `step-end:` | One step's time, processor time and peak memory. |
| `request:` | One request to the forge: how long it took and what came back. |

**Metrics.** `RUNNER_METRICS_LISTEN=127.0.0.1:9464` serves figures for Prometheus at `/metrics`,
where each has a line of explanation. There is no password, so listen on a private address only. A
useful pair to watch is `zig_runner_jobs_waiting` and `zig_runner_memory_available_bytes`.

## What you see, and what to do

| What you see | What to do |
|---|---|
| `No GitHub credentials`, and the service stays stopped | Set `GH_TOKEN` and `GH_SCOPE`, then restart. |
| `kind=github_registration` with `http=403` or `404` | The token cannot manage runners there. The next line names the permission. |
| `kind=github_rate_limited` | Nothing. The runner waits and goes on. If it happens often, other tools share the token's user. |
| `kind=github_registration_gone` | The runner was removed on GitHub. Delete its file, which `runner=` names, and set a new registration token. |
| `kind=native_unusable`, exit code 4 | Run `--check`: the machine lacks something. |
| `This runner trusts no ref` in a job's log | Set `RUNNER_TRUSTED_REFS`. |
| `This runner does not run jobs ...` in a job's log | [Trust](#choose-what-it-trusts) refused it. Trust the ref or event, or send the job elsewhere. |
| The job stays queued | Compare its `runs-on` with the labels in the `listening for jobs` line. |
| `holding back from new jobs` | Memory is short, and the line says how. It goes on by itself. |
| `kind=job_killed_for_memory` | The job needs more than there was. The next run reserves more. See [Memory](#memory). |
| `kind=store_below_floor` | The disk is nearly full. The runner deleted what it could: free space, or lower the caps. |
| `kind=dns_lookup_slow` or `dns_lookup_failed` | The machine's name server is slow. The line names it. |
| `blocked_net=` above 0 in `job-end:` | A job tried to reach your private network. `RUNNER_NATIVE_EGRESS_ALLOW` allows an address. |
| `kind=scale_command_failed` | A rule's command failed. Run it by hand, as the scaler's user. |
| `kind=cluster_coordinator_lost` | Check the address, key and clock. Jobs still run. |
| `kind=SafeAllocator` at exit | The runner has a leak. Please report it, as below. |

### Read a leak report

The numbers in a `kind=SafeAllocator` line are places in the program. The release's `.debug` file
turns them into names. Use the version that `zig-runner --version` prints:

```sh
tag=v1.2.3 arch=$(uname -m)
gh release download "$tag" --repo Open-Blue/zig-runner --pattern "zig-runner-linux-$arch.debug"
line=$(journalctl -u zig-runner -p info | grep -m 1 'kind=SafeAllocator')
base=$(grep -o 'exe_base=0x[0-9a-f]*' <<<"$line" | cut -d= -f2)
for a in $(grep -o '0x[0-9a-f]* in' <<<"$line" | cut -d' ' -f1); do printf '0x%x\n' $((a - base)); done |
  addr2line -f -i -p -e "zig-runner-linux-$arch.debug" 2>/dev/null
```
