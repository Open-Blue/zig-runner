# eBPF and kernel hardening for zig-runner: design spike

*Research only (2026-12-05); nothing here is implemented yet. Claims marked **[mem]** come from the
researcher's own knowledge and were not checked against a source. Everything else has a citation (URL
or file:line on main at the time). Host facts: cowbird (Ubuntu 26.10, kernel 7.3.0-11) and razorbill
(Raspberry Pi OS / Debian 13, kernel 6.18.50+rpt-rpi-2712: no Landlock in its LSM list, no BTF), read
directly.*

## Answer first

1. **Adopt: cgroup v2 per-job diagnostics in the job log, with no BPF.** The data is already in each
   job's cgroup: `cpu.pressure`, `io.pressure`, `memory.pressure` (PSI), `io.stat`, `memory.stat`
   (`pgfault`, `pgmajfault`), `cpu.stat`, `memory.events`. It works on every target kernel, the Pi 5
   included (`CONFIG_PSI=y` in the
   [bcm2712 defconfig](https://raw.githubusercontent.com/raspberrypi/linux/rpi-6.12.y/arch/arm64/configs/bcm2712_defconfig)),
   needs no new privilege and no BTF. BPF tracing would only add per-syscall detail (fsync/syncfs
   latency, off-CPU stacks).
2. **Prototype: a cgroup-BPF egress backstop** (`cgroup/connect4/6`, `cgroup/sendmsg4/6`,
   `cgroup_skb/egress`) attached to the jobs' parent cgroup and the runner's own cgroup, root runners
   only. A second, address-independent wall under nftables: the policy follows the job's cgroup, not
   its IP on the shared bridge. It does **not** replace the bridge pinning: AF_PACKET (jobs keep
   CAP_NET_RAW) never passes these hooks [mem]. For #686 the better first fix is nftables inside the
   Dagger engine's own network namespace; cgroup BPF is the second option there.
3. **Adopt as best effort: Landlock** for the runner's own helpers (filesystem) and the ABI 6
   abstract-unix-socket and signal scopes for rootless steps. Rootless steps share the host network
   namespace (docs/native-backend.md, "rootless"), so they can reach the host's abstract unix sockets
   today [mem: abstract sockets are per network namespace]. Landlock is off in the Raspberry Pi OS
   kernel (confirmed on razorbill), so it can only ever be an extra wall.

**Skip for now: BPF LSM.** It needs BTF, which the Pi kernel lacks, and it is not in the active LSM
list on Ubuntu up to 26.04.

## Already in place (so no one re-proposes it)

- **Seccomp:** Docker's allow list in hand-built classic BPF (`runner/src/native/seccomp.zig`);
  `io_uring_*`, `bpf`, `perf_event_open`, `userfaultfd`, `unshare` and `setns` refused, with tests.
  `landlock_*` is allowed, so a step can sandbox itself.
- **Process controls:** no_new_privs, `PR_SET_DUMPABLE` 0, pidfd waits (pre-5.3 fallback),
  `mount_setattr`/idmapped mounts (fallback before 5.19), `openat2(RESOLVE_IN_ROOT)`.
- **Cgroup limits:** `memory.max`, `memory.high`, `memory.swap.max`, `pids.max`, `memory.oom.group`,
  `cgroup.kill` (pre-5.14 fallback), `cpu.max`, `io.weight`, `cgroup.freeze`.
- **Network:** per-slot bridge source and MAC pins (#606, #642, #684), link-local drops (#648), an
  isolated-port bridge, IPv6 off.
- **Not used yet:** Landlock in the runner itself, `CLONE_INTO_CGROUP` (the helper joins its cgroup
  after it starts), `PR_SET_MDWE`, any eBPF, fs-verity, `close_range` before running a step (the runner
  relies on close-on-exec at each open).

## Summary table

| Mechanism | Threat addressed in zig-runner | Min kernel | Default on targets | Root / rootless | Effort | Rec. |
|---|---|---|---|---|---|---|
| cgroup v2 stats + PSI in the job log | Opaque slow jobs: I/O waits, memory thrash, CPU throttling | PSI 4.20 [mem]; `io.stat` 4.5 [mem] | Everywhere with PSI=y (Pi yes) | Both (rootless with a delegated cgroup) | S | **Adopt** |
| cgroup BPF `connect4/6`, `sendmsg4/6` | A job or helper connects to metadata, loopback, link-local, LAN; per-job allow-lists | 4.17 connect, 4.18 sendmsg ([bcc table](https://github.com/iovisor/bcc/blob/master/docs/kernel-versions.md)); cgroup `bpf_link` 5.7 [mem] | `CONFIG_CGROUP_BPF=y` on Pi and Ubuntu | Root only (CAP_BPF + CAP_NET_ADMIN, init namespace) [mem]; BPF token 6.9 ([LWN](https://lwn.net/Articles/947173)) | M | **Prototype** |
| `cgroup_skb` egress/ingress | Raw-socket / ICMP egress that bypasses connect hooks | 4.10 | same | Root | M | With the above |
| `cgroup/sock_create` | Refuse socket families per job (e.g. no AF_PACKET for untrusted jobs) | 4.10 | same | Root | S | Prototype |
| BPF tracing (tracepoints) for fsync, off-CPU | Per-job syscall-level waits | 4.18 (`get_current_cgroup_id`); ringbuf 5.8 | Pi: no BTF; tracefs format files avoid CO-RE | Root (CAP_BPF + CAP_PERFMON) | L | Later, opt-in |
| BPF LSM | Mandatory per-job policy | 5.7 | Ubuntu: built, not active up to 26.04 ([kernel-team](https://lists.ubuntu.com/archives/kernel-team/2026-September/171489.html)); active on 26.10; Pi: not built | Root, BTF required [mem] | L | **Skip** |
| seccomp user notification | Emulating calls, not policy | 5.0 [mem]; ADDFD 5.9 ([man](https://man7.org/linux/man-pages/man2/seccomp_unotify.2.html)) | All | Both | M | Skip for security: the man page says it "can not be used to implement a security policy" |
| Landlock filesystem (helpers) | A helper handling an untrusted tarball, Dockerfile or image writes outside its directory | 5.13 (ABI 1); ABI 3 6.2 ([landlock(7)](https://man7.org/linux/man-pages/man7/landlock.7.html)) | Ubuntu yes; Fedora yes; RHEL 9.6+ ([RHEL-8810](https://issues.redhat.com/browse/RHEL-8810)); Debian unverified; Pi OS no (razorbill confirmed) | Both, unprivileged | M | **Adopt (best effort)** |
| Landlock ABI 4 TCP | Port-only connect/bind | 6.7 | as above | Both | S | Weak: port only, no address ([kernel doc](https://docs.kernel.org/userspace-api/landlock.html)) |
| Landlock ABI 6 scopes | A rootless step reaches the host's abstract unix sockets or signals host processes | 6.12 | Debian 13, Ubuntu 26.04+, Fedora [mem] | Both | S | **Adopt for rootless** |
| `CLONE_INTO_CGROUP` | Window where a helper runs in the runner's cgroup | 5.7 [mem] | All targets | Both | S–M | Prototype (accounting) |
| `close_range` / fd audit | Runner fds leaking into steps | 5.9 [mem] | All | Both | S | **Audit** |
| `PR_SET_MDWE` | Memory-corruption exploitation of the runner (it parses untrusted input) | 6.3; NO_INHERIT 6.6 [mem] | Ubuntu 24.04+, Debian 13 | Both | S | Prototype on the runner and helpers only; never on steps (breaks JITs) |
| fs-verity / dm-verity / IMA | Store tampering, SD bit rot | 5.4 [mem] | Pi: not built; ext4 needs the `verity` feature (host tuning) | Root | L | **Skip** |
| Lockdown | Kernel integrity | 5.4 | Ubuntu: integrity mode under Secure Boot | — | 0 | Operator matter; check BPF still loads under it |
| Enforcing AppArmor/SELinux profile for the runner | Runner compromise | — | — | Root | L per distro | Optional, operator-installed profile |
| Tetragon / Falco / Tracee | Runtime detection | Mostly need BTF [mem] | — | Root, heavy stacks | — | **Recommend to operators only** |
| gVisor / Kata / Firecracker | Kernel-bug breakout | KVM for Kata/Firecracker | — | — | XL | Skip; an operator option for truly untrusted jobs |

## Part 1 details

**(a) Egress via cgroup BPF.** Hooks per the
[kernel's program-types table](https://docs.kernel.org/bpf/libbpf/program_types.html). It can
enforce the destination address and port on every `connect()` and UDP `sendmsg()` after DNS
(catching `127.1`, decimal IPs, DNS rebinding), refuse with EPERM (a clean error, not a timeout),
rewrite the destination, and look up per-job LPM-trie allow/deny lists. The hook fires by the
socket's cgroup whatever the network namespace [mem], so one program at the jobs' parent cgroup
covers native jobs and a Dagger engine's nested containers. It cannot enforce L2 source addresses
(AF_PACKET skips IP hooks [mem]; the bridge pins stay) and cannot help rootless mode (attaching needs
init-namespace capabilities, unless root delegates a bpffs, BPF token 6.9). No BTF is needed:
`struct bpf_sock_addr` is UAPI [mem]. `unprivileged_bpf_disabled` defaults to 2 with
`BPF_UNPRIV_DEFAULT_OFF=y` ([sysctl doc](https://docs.kernel.org/admin-guide/sysctl/kernel.html)).

**#686.** The engine is `privileged: true` with its own netns (`deploy/compose.yaml`). An nftables
output and forward chain in the engine's netns, installed by an entrypoint wrapper reusing `nft.zig`,
can deny 169.254/16, loopback-not-own, RFC 1918 and the Docker gateway, with allow entries for the
operator's LAN registry and Gitea. cgroup BPF on the engine's cgroup does the same but needs a
host-side root component the compose deploy lacks.

**Building and loading BPF from Zig without libbpf.** Zig's std has `std.os.linux.BPF` with `Insn`
builders, `prog_load` and `map_create`; `Cmd` has `prog_attach` and `link_create` with their attr
structs but no wrappers ([bpf.zig](https://raw.githubusercontent.com/ziglang/zig/master/lib/std/os/linux/bpf.zig)).
Recommendation: hand-assemble the small programs at comptime as `seccomp.zig` does for classic BPF,
then `BPF_PROG_LOAD` and `BPF_LINK_CREATE` on an `O_RDONLY` cgroup dir fd — no ELF/BTF relocation
loader needed.

**(b) Diagnostics.** Per-cgroup PSI ([psi doc](https://docs.kernel.org/accounting/psi.html)) plus
`io.stat` and `memory.stat`, as a per-step delta in one logfmt line with a new stable `kind=`. Per-job
fsync/syncfs waits via `syscalls:sys_enter/exit_*` tracepoints with `bpf_get_current_cgroup_id`,
offsets from tracefs format files (no BTF on the Pi; whether the Pi kernel has `BPF_EVENTS` is
unverified). Block I/O per cgroup is hard (writeback in kworkers); use `io.stat`/`io.pressure`.

**(c) BPF LSM.** Ubuntu builds it but leaves `bpf` out of `CONFIG_LSM` up to 26.04; active on 26.10.
Fedora moved to include it. Ubuntu's linux-raspi lacked `CONFIG_BPF_LSM`; Raspberry Pi OS lacks it
and BTF. Not portable.

**(d) Seccomp user notification.** Time-of-check/time-of-use races and the man page's warning rule it
out as a policy tool.

## Top 3 sketches

**1. Per-step cgroup report (adopt).** `cgroup.zig` gains `Stats.read(dir)` (`cpu.stat`, `io.stat`,
`memory.stat`, `*.pressure` totals); `Backend.zig` reads it around each step next to the existing
memory peak and writes one line into the job log. A missing file prints `n/a`; it never fails a step.
Numbers on shared disks are noisy: the line says so.

**2. cgroup-BPF egress backstop (prototype, root runners).** A new `native/egress_bpf.zig` with
comptime-assembled `connect4`, `sendmsg4` and `cgroup_skb/egress` programs and an LPM-trie deny map
(the same CIDRs as #678's list and `nft.zig`), attached with `BPF_LINK_CREATE` at the jobs' parent
cgroup, and a second instance on the runner's own cgroup for children such as git and curl. nftables
stays. On load/attach failure: `kind=egress_bpf_unavailable` with the errno, continue on nftables
alone. Risks: verifier differences across 5.14–7.x; use links so a crashed runner's program goes away.

**3. Landlock (best effort).** (i) Helpers that unpack untrusted tarballs or image layers apply a
ruleset: read-only `/`, read-write only on their target directory. (ii) Rootless steps get
`scoped = ABSTRACT_UNIX_SOCKET | SIGNAL` (ABI 6), applied after no_new_privs and before seccomp,
probing the ABI first. On ENOSYS/EOPNOTSUPP (the Pi, RHEL before 9.6): `kind=landlock_unavailable`
once, continue.

**Suggested order:** 1, then 3(ii), then 3(i), then 2.

## Unknowns

- Whether the runner's children (git, curl, native helpers) fetch URLs from job content and so bypass
  zr-net's #678 check.
- Whether any runner fd leaks into a step (no `close_range` before exec; close-on-exec at each open).
- Debian 12/13 and RHEL 9 `CONFIG_LSM`; Raspberry Pi OS `BPF_EVENTS`; RHEL 9 PSI default.
- `BPF_PROG_TEST_RUN` support for `CGROUP_SOCK_ADDR`.
- Whether TCP Fast Open triggers the connect4 hook.
- Distro kernel versions other than Ubuntu 26.04's 7.0 are from memory.
