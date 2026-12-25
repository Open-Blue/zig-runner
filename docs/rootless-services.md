# Rootless services

How a rootless runner (`RUNNER_NATIVE_ROOTLESS=1`) runs a job's `services:` (and `ports:` on
them) natively, as a root runner does: each service in a sandbox of its own, healthy before the
steps start, reachable from the steps by its name and on `localhost` at its published port, and
from nothing outside the job (#353). This is the design; [native-backend.md](native-backend.md),
"Rootless", says what a runner does today, and [OPERATIONS.md](OPERATIONS.md) how to set one up.

## What was missing

A root runner gives each job two things a rootless one did not:

- **A range of ids.** A root runner maps 65,536 host ids into the job's user namespace
  (`Backend.Config.subid_base`), so a service's entrypoint can `chown` its data to `postgres`
  (999) and drop to it with `gosu`. A rootless runner maps one id, its own user, as the job's
  root: the `setuid(999)` fails with `EINVAL`, and so does any image whose `USER` is not root.
- **A network of the job's own.** A root runner's job has a network namespace on the runner's
  bridge (`net.upMain`), joined by every step and service (`Spec.netns`), so the services listen on
  the job's own loopback, `/etc/hosts` names them there (`Backend.serviceHosts`) and a port
  published under another number is relayed inside it (`forward.zig`). Rootless steps share the
  host's network: a service there would listen on the host's loopback, where every local user
  reaches it, two jobs' services clash on a port, and the job reaches the host's own loopback
  services.

The rest is the root path's already: the service sandbox (`services.zig`, `sandbox.zig`), health
checks (`health.zig`), the hosts line, the port relay, the job's cgroup.

## The design

### The job's user namespace, with subordinate ids

A rootless runner's job with services gets one user namespace for the whole job, made by a helper
of the runner's own (`zig-runner native-rootless-net`, `rootless_net.zig`) and mapped by the
setuid helpers of Ubuntu's `uidmap` package:

```
newuidmap <helper> 0 <runner uid> 1  1 <first subuid> 65535
newgidmap <helper> 0 <runner gid> 1  1 <first subgid> 65535
```

so the job's root is the runner's own user, as now, and ids 1 to 65535 are the first 65,535 of
the runner user's range in `/etc/subuid` and `/etc/subgid`: 65,536 ids, as a root runner's job
has. This is the mapping rootless Podman and Docker make (`podman unshare cat /proc/self/uid_map`).
`newuidmap` is the one program on the host that may write a map with ids the user does not own; it
checks them against `/etc/subuid`, so the runner needs no privilege of its own.

Who gets which ids inside it:

- **Services** run in that namespace (`Spec.join`, `own_userns = false`), with the whole range, as
  their images expect: `postgres` drops to 999, `redis` to its own user, an image's `USER` is
  honoured. What they write in their layer is owned on the host by the runner user's subordinate
  ids, as a rootless Podman container's files are.
- **Steps** run in a user namespace of their own made inside the job's (`own_userns = true`),
  mapping only its root, as a rootless step's is now. A step's layer is then owned by the runner's
  own user, as the store expects of a rootless runner (`Store.unshift` is a root runner's), and
  nothing a step makes on the host belongs to a subordinate id. Steps with the whole range
  (apt's `_apt`, `chown` to other users, the provisioned default image, `RUNNER_STEP_USER=runner`)
  are a later change: the store would then hold layers with other owners, which a rootless runner
  cannot read back, shift or remove as itself (see "Left for later").
- **The port relay** (`forward.zig`) joins the job's namespace and becomes its `nobody` (65534 of
  the range) before it reads a byte, as on a root runner, where it becomes the slot's.

A service's files owned by subordinate ids cannot be removed by the runner's own user (a 0700
directory of `postgres` is not searchable to it). The helper is the job's root, with
`CAP_DAC_OVERRIDE` over every id its namespace maps, so it removes the services' directories
(`V<n>` in the job's directory) when its lifeline closes, before the runner removes the rest. A
runner that died leaves them: the next one's sweep starts the same helper in a mode that only
maps and removes (`native-rootless-net --remove`).

### The job's network namespace, and egress through slirp4netns

The helper, once mapped, makes a network namespace owned by the job's user namespace, so the
job's root has `CAP_NET_ADMIN` over it and nothing on the host's. In it the helper brings `lo` up,
lets the job bind any port and ping (`ip_unprivileged_port_start=0`, `ping_group_range`, as
`net.upMain` does on a root runner, since the steps' namespace does not own this one) and makes the
egress rules below. Steps, services and the relay join it (`setns`, into the user namespace and
then the network); each service then makes a namespace of its own joined to it, as on a root
runner (#901, `net.serviceUp`): services by name through the job's hosts file, published ports
through the relay, and two jobs' services on the same port do not clash.

Steps also need the internet (checkout, apt, npm, an action's download). Without root there is no
veth and no NAT: something in the host's namespace must make the job's connections for it. The
choices:

| | What it is | For | Against |
|---|---|---|---|
| **slirp4netns** (chosen) | A tap device in the job's namespace, with libslirp's user-space TCP/IP stack on the host's side | Ubuntu's own package (universe) on every LTS since 20.04; what rootless Docker uses by default; attaches to an existing process's namespaces by PID; `--disable-host-loopback`, `--enable-sandbox`, `--enable-seccomp`; ends on a file descriptor (`--exit-fd`) and says when it is ready (`--ready-fd`); Ubuntu's `apparmor` package ships its profile | Throughput: every packet goes through libslirp (about 1-3 Gb/s with MTU 65520, plenty for CI's downloads); IPv4 only here |
| pasta (passt) | A tap device, with connections spliced to host sockets | Faster than slirp4netns; IPv6; Podman 5's default | Not on Ubuntu 22.04; newer; Ubuntu's profile for it limits which namespace paths it may open |
| A relay of the runner's own (#353's design note, option a1) | An nft `REDIRECT` of the job's TCP to a listener that forwards each connection, with its original destination, to a helper on the host's side, plus a DNS forwarder | No new package | 700 to 1,000 lines of Zig to write and keep, TCP and DNS only, and Ubuntu packages a tested one |
| A veth through a setuid helper (`lxc-user-nic`) | Root makes a veth onto a bridge for the user | Kernel speed | Needs root's setup of a bridge, its NAT and a per-user quota; the runner's root path already is this, and an operator who can set it up can run the runner as root |
| Share the host's network (before) | Nothing | Free | Services on the host's loopback for every local user to reach; ports clash between jobs; the job reaches the host's loopback |

The runner starts slirp4netns once the helper has made the namespace:

```
slirp4netns --configure --mtu=65520 --disable-host-loopback --enable-sandbox --enable-seccomp \
  --exit-fd=0 --ready-fd=1 <helper pid> tap0
```

`--configure` gives `tap0` 10.0.2.100/24 and the default route through 10.0.2.2. Its stdin is a
pipe the runner holds: it ends with the job, or with the runner. The job's resolver is the root
path's (`net.jobResolver`): the host's nameservers off the loopback (systemd-resolved's upstreams
when `/etc/resolv.conf` names only its stub), reached through slirp4netns like any other
address, so slirp4netns's own DNS forwarder (10.0.2.3) is not used.

What slirp4netns makes for the job comes from the host's namespace, as the runner's user. So the
helper's rules in the job's namespace (an `ip zig_runner` table, `output` and `forward` hooks, the
latter for its services' traffic, made over
nftables netlink as `nft.zig` makes the root runner's) hold the job to what a root runner's job
reaches:

- the job's own loopback and its services' links (`zs<n>`), and DNS to its nameservers;
- the prefixes the operator allows (`RUNNER_NATIVE_EGRESS_ALLOW`), as on a root runner;
- nothing in the private ranges around the host (`net.lan_blocked`: 10/8, which holds slirp's
  10.0.2.2 and 10.0.2.3, 172.16/12, 192.168/16, 100.64/10, link-local and Azure's wire server), and
  none of the host's own addresses, read before the namespace is made;
- the rest of the internet.

`--disable-host-loopback` refuses the job's connections to 10.0.2.2, slirp's name for the host's
loopback, as a second layer. A step cannot change the rules: its user namespace is a child of the
one that owns the network, so it has no capability there, and Docker's capability set and seccomp
filter would refuse it anyway. A service is in the owning namespace, but with Docker's
capabilities, which have no `CAP_NET_ADMIN`. The relay is `nobody` with none.

Only a job with services gets this network. A rootless job without them shares the host's network
as before: it needs neither the subordinate ids nor slirp4netns, so a rootless runner that has
neither still runs the jobs it ran. A job container's `ports:` stays refused rootless: publishing
on the host from the job's namespace is the root path's `forward.Spec.publish`, not done here.

### What the runner needs

On the host, set up once by its operator:

- `uidmap` (`newuidmap` and `newgidmap`, setuid root; Ubuntu main).
- `slirp4netns` (Ubuntu universe), on the runner's `PATH`.
- A range of at least 65,535 subordinate ids for the runner's user in `/etc/subuid` and
  `/etc/subgid`. `useradd` makes one of 65,536 on Ubuntu; for a user made before, `sudo usermod
  --add-subuids 100000-165535 --add-subgids 100000-165535 <user>`, with a range no other user has.
- User namespaces the runner may make itself: Ubuntu 23.10 and later restrict them
  (`kernel.apparmor_restrict_unprivileged_userns=1`), and the steps' `unshare` way round that
  (`Backend.launch`, `.inherited`) cannot be used, since a process started in a namespace of
  `unshare`'s can join no other. `deploy/apparmor/usr.local.bin.zig-runner` grants the runner
  binary `userns`; slirp4netns's own profile is Ubuntu's.
- nftables in the kernel (`nf_tables`), as a root runner needs.

No setting turns this on: a rootless runner whose machine has these runs services; one that does
not refuses them.

### A missing prerequisite is refused, saying why

The runner looks for them for each job (`rootless_net.prerequisites`, from `Backend.settingsFor`):
the two id helpers and slirp4netns on its `PATH`, the helpers setuid root or with file
capabilities, the user's ranges and their sizes, and, where Ubuntu restricts user namespaces,
whether the runner runs under an AppArmor profile. A job with services on a runner that lacks one
fails in "Set up job" before anything runs (`Backend.unsupported`), naming the first missing
thing and what installs it, for example:

> native `services:` on a rootless runner need slirp4netns, which is not on the runner's PATH
> (`sudo apt install slirp4netns`)

`zig-runner --check` prints the same as its `services` line (a `skip`, not a failure: the runner
still runs every other job). What can only fail when the job's network is made (the namespace, the map, slirp4netns
starting, the rules) fails the job's "Initialize containers" with the helper's or slirp4netns's
own words, and every service and step after it is not run.

### Security

A rootless runner runs only jobs it vouches for (`untrustedRefusal`), and this does not change it.
The job's own network is one half of what a rootless untrusted job would need; the other half is
isolation of its steps' ids from the host's, and from the runner's own user, which this design
does not give: a step's root is the runner's user on the host, as before, so a step that escaped
its sandbox would be the runner. A job without services also still shares the host's network. So
`untrustedRefusal` keeps its rule (vouched jobs only on a rootless runner), now saying that a job's
network exists only for a job with services, and its steps' ids are the runner's own.

What this design adds to the attack surface, and why it is acceptable for vouched jobs:

- **The subordinate ids.** The runner user's range is shared by its concurrent jobs: job A's 999 is
  job B's. Neither reaches the other's processes (separate PID namespaces) or files (separate
  mount namespaces, each over its own overlay). This is rootless Podman's model.
- **slirp4netns** parses the job's packets as the runner's user in the host's network. It is
  confined by its own sandbox and seccomp filter (`--enable-sandbox --enable-seccomp`) and its
  AppArmor profile, and reaches only what the rules above let a packet leave the namespace for.
- **The helper** is the job's root and runs only the map, the namespace's set-up and the removal;
  it reads none of the job's data.

## Left for later

- Steps with the whole range, which retires the "one id" refusals (the provisioned image,
  `RUNNER_STEP_USER=runner`, a non-root `USER` for a job container): needs a rootless store that
  reads, shifts and removes layers owned by subordinate ids through the job's namespace.
- A network of the job's own for every rootless job, and with it untrusted jobs rootless (with the
  steps' ids above).
- A job container's `ports:` rootless, IPv6 (`slirp4netns --enable-ipv6`), and pasta where it is
  packaged, for throughput.
- A range per concurrent job, where the user's range holds more than one.
