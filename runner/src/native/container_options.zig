//! A job container's `options:` on the native backend (docs/native-backend.md, "Job container
//! options"): the `docker create` flags a native job can honour, and a refusal for every other.
//!
//! GitHub's runner appends the string to `docker create` for the job container, after the flags
//! it builds itself but before the `-e` of the container's `env:` (so that wins over an `-e` here,
//! and its `HOME=/github/home` over `-e HOME`), and runs every step with `docker exec -w
//! <directory>`. So a flag is honoured
//! when the native sandbox already has what it asks for (the step user, the container's env), is
//! meaningless when `docker exec` or the runner overrides it (`--workdir`, `--health-*`: the
//! runner waits for the health of service containers only), and is refused otherwise. Honoured
//! too, because the job's own sandbox can carry them out without more power than it has:
//! `--hostname`, `--add-host` (the job's own hosts file), `--shm-size`, `--tmpfs` (a tmpfs is
//! nosuid and nodev, as Docker's), `--memory` (within the job's cgroup limit, never above it) and
//! `--cpus`, `--cpu-quota`, `--cpu-period` (the job's `cpu.max`), `--cpu-shares` (`cpu.weight`),
//! `--cpuset-cpus`, `--cpuset-mems` (`cpuset.cpus`, `cpuset.mems`), `--pids-limit` (`pids.max`,
//! lowered only) and `--memory-swap` (the job's own `memory.swap.max`, as Docker reads it, up to what the
//! runner allows: `swapMax`).
//! `--device /dev/kvm` and `--gpus` are read here and given where the operator allows them
//! (`devices.zig`); any other device is refused.
//! Refused, never ignored: `--privileged`, `--cap-add`, `--security-opt`,
//! `--network`, `--pid`, `--ipc`, `--userns` and the rest change the container beyond what the
//! sandbox grants, so a job that silently lost one would run differently from its workflow. The
//! job fails in "Set up job" instead, with the flag named.
//!
//! Only literal text is read here. A job container's `options:`, `ports:` or `volumes:` with an
//! expression in them is decided when the job starts instead: the expressions are evaluated
//! (`steps/set_up.zig`, `evaluateContainer`) and the literal container they give is decided by
//! `unsupportedWith` again, with the same inputs, before anything is mounted, published or run.
//!
//! A service's `options:` and `volumes:` are read by the same rules (`parseFor`, `Subject`,
//! `serviceVolume`), each carried out in the service's own sandbox or refused, never ignored;
//! one with an expression in it is read when the service starts. A service's only:
//! `--entrypoint`, `--name`, `--label` and `--security-opt no-new-privileges`.

const std = @import("std");
const job_mod = @import("../job.zig");
const health = @import("health.zig");
const devices = @import("devices.zig");

const Allocator = std.mem.Allocator;
const checkList = @import("cgroup.zig").checkList;

/// What a job container's `options:` ask for that the native job carries out.
pub const Options = struct {
    /// `--env`/`-e` as `docker create` sets them, in order, under the container's `env:` (the
    /// runner puts the options first, so the `env:` wins). Not `HOME`: see `parse`.
    env: []const job_mod.EnvVar = &.{},
    /// `--user`/`-u`, as an image's `USER` is written: `name`, `uid`, `name:group`, `uid:gid`.
    user: ?[]const u8 = null,
    /// `--hostname`/`-h`: the steps' UTS hostname.
    hostname: ?[]const u8 = null,
    /// `--add-host name:ip`, in order: lines added to the job's hosts file.
    add_hosts: []const AddHost = &.{},
    /// `--shm-size`, in bytes: the size of `/dev/shm`.
    shm_size: ?u64 = null,
    /// `--tmpfs`, in order.
    tmpfs: []const Tmpfs = &.{},
    /// `--memory`/`-m`, in bytes: a limit for the job's cgroup, when it is lower than the
    /// runner's own (`Backend.limitMemory`).
    memory: ?u64 = null,
    /// `--cpus`, in billionths of a CPU (Docker's `NanoCPUs`); null when unset or 0 (no limit).
    nano_cpus: ?u64 = null,
    /// `--cpu-quota`, in microseconds per period; null when unset or 0.
    cpu_quota: ?u64 = null,
    /// `--cpu-period`, in microseconds; null when unset or 0 (the kernel's 100000).
    cpu_period: ?u32 = null,
    /// `--cpu-shares`/`-c`: v1's relative weight, null when unset or 0 (`cgroup.cpuWeight`).
    cpu_shares: ?u64 = null,
    /// `--cpuset-cpus` and `--cpuset-mems`: lists such as `0-3,5`, checked against the machine's
    /// when the job's cgroup is made.
    cpuset_cpus: ?[]const u8 = null,
    cpuset_mems: ?[]const u8 = null,
    /// `--pids-limit`: a limit for the job's cgroup, when it is lower than the runner's own; null
    /// for unset, 0 and -1 (no limit asked for: the runner's holds).
    pids_limit: ?u64 = null,
    /// `--memory-swap`, in bytes (memory plus swap); -1 for unlimited.
    memory_swap: ?i64 = null,
    /// `--workdir`/`-w`: a service's working directory (absolute). A job container's has no
    /// effect: GitHub's runner runs each step with `docker exec -w`.
    workdir: ?[]const u8 = null,
    /// `--entrypoint`: a service's entrypoint, one word, in place of its image's (and its image's
    /// `CMD` with it, as `docker create` drops it). Refused for a job container.
    entrypoint: ?[]const u8 = null,
    /// `--security-opt no-new-privileges` (`:true`, `:false`): a service's only. Null when not
    /// given: the service goes without the flag on a root runner, as in Docker (`sandbox.Spec`).
    no_new_privs: ?bool = null,
    /// How many flags were understood and have no effect natively (`--workdir`, `--health-*`,
    /// `--init`; for a service `--name` and `--label`), for "Set up job" to say so.
    no_effect: u32 = 0,
    /// `--device /dev/kvm` and `--gpus`: a job container's, given where the operator allows them
    /// (`devices.whyNot`).
    devices: devices.Ask = .{},

    /// The job's own `memory.swap.max` for `--memory-swap`, as Docker reads it: the flag is memory
    /// plus swap, so swap is the difference. No flag, 0, or a value equal to `--memory` is no swap
    /// at all; -1 is unlimited. `allowed` is whether the runner lets jobs swap
    /// (`RUNNER_NATIVE_SWAP` and a kernel that accounts for it): when not, 0 whatever the flag says.
    pub fn swapMax(o: Options, allowed: bool) SwapMax {
        if (!allowed) return .none;
        const sw = o.memory_swap orelse return .none;
        if (sw < 0) return .unlimited;
        const m = o.memory orelse return .none;
        const asked = std.math.cast(u64, sw) orelse return .none;
        return if (asked > m) .{ .bytes = asked - m } else .none;
    }

    /// The job's `cpu.max`, as Docker's runtime makes it (`--cpus` is a quota of that many
    /// periods of 100000 µs, `getCPUResources`; `--cpu-quota` alone keeps the kernel's period, and a
    /// `--cpu-period` alone limits nothing); null for no limit.
    pub fn cpuMax(o: Options) ?CpuMax {
        if (o.nano_cpus) |n| return .{
            .quota = std.math.cast(u64, @as(u128, n) * default_cpu_period / 1_000_000_000) orelse
                std.math.maxInt(u64),
            .period = default_cpu_period,
        };
        const q = o.cpu_quota orelse return null;
        return .{ .quota = q, .period = o.cpu_period orelse default_cpu_period };
    }
};

/// What a job's `memory.swap.max` is (`Options.swapMax`).
const SwapMax = union(enum) {
    none,
    bytes: u64,
    unlimited,

    /// The file's text.
    pub fn text(s: SwapMax, buf: *[24]u8) []const u8 {
        return switch (s) {
            .none => "0",
            .unlimited => "max",
            .bytes => |n| std.fmt.bufPrint(buf, "{d}", .{n}) catch "0",
        };
    }
};

const AddHost = struct { name: []const u8, ip: []const u8 };

/// One `--tmpfs path[:options]`, the options Docker takes that stay within the sandbox.
pub const Tmpfs = struct {
    /// Clean and absolute (`cleanTarget`).
    target: []const u8,
    /// Bytes; 0 for the kernel's default.
    size: u64 = 0,
    mode: u32 = 0o1777,
    /// `exec`: Docker's default is `noexec`.
    exec: bool = false,
    read_only: bool = false,
};

pub const Error = error{ Refused, OutOfMemory };

/// Whose `options:` or `volumes:` are read, for what a flag does and for the refusal's words.
/// A service is a sandbox of its own, started with the job's: what its own sandbox can carry out
/// for it alone is (`--env`, `--user`, `--workdir`, `--entrypoint`, `--hostname`, `--shm-size`,
/// `--tmpfs` and the health checks, `services.zig`); what would be the job's (`--add-host`, the
/// job's hosts file; the resource limits, of the cgroup its services share) is refused.
const Subject = union(enum) {
    job_container,
    /// The service's name in `services:`.
    service: []const u8,

    fn prefix(who: Subject, arena: Allocator, why: []const u8) Allocator.Error![]const u8 {
        return switch (who) {
            .job_container => std.fmt.allocPrint(arena, "the job container's {s}", .{why}),
            .service => |name| std.fmt.allocPrint(arena, "the service `{s}`'s {s}", .{ name, why }),
        };
    }
};

/// The flags that take a value: `--name value`, `--name=value`, and for the short ones `-n value`,
/// `-nvalue` and `-n=value`.
const Flag = struct { long: []const u8, short: u8 = 0 };
const valued = [_]Flag{
    .{ .long = "--env", .short = 'e' },
    .{ .long = "--user", .short = 'u' },
    .{ .long = "--workdir", .short = 'w' },
    .{ .long = "--hostname", .short = 'h' },
    .{ .long = "--add-host" },
    .{ .long = "--shm-size" },
    .{ .long = "--tmpfs" },
    .{ .long = "--memory", .short = 'm' },
    .{ .long = "--cpus" },
    .{ .long = "--cpu-quota" },
    .{ .long = "--cpu-period" },
    .{ .long = "--cpu-shares", .short = 'c' },
    .{ .long = "--cpuset-cpus" },
    .{ .long = "--cpuset-mems" },
    .{ .long = "--pids-limit" },
    .{ .long = "--memory-swap" },
    .{ .long = "--device" },
    .{ .long = "--gpus" },
    .{ .long = "--health-cmd" },
    .{ .long = "--health-interval" },
    .{ .long = "--health-timeout" },
    .{ .long = "--health-start-period" },
    .{ .long = "--health-start-interval" },
    .{ .long = "--health-retries" },
    // A service's only: a job container's are refused (`parseIn`).
    .{ .long = "--entrypoint" },
    .{ .long = "--name" },
    .{ .long = "--label", .short = 'l' },
    .{ .long = "--security-opt" },
};

/// `text` read as a job container's `docker create` options. On `error.Refused`, `why` says which
/// flag, and why.
pub fn parse(arena: Allocator, text: []const u8, why: *[]const u8) Error!Options {
    return parseFor(arena, text, why, .job_container);
}

/// `text` read as `who`'s `docker create` options: a job container's (`parse`) or a service's.
pub fn parseFor(arena: Allocator, text: []const u8, why: *[]const u8, who: Subject) Error!Options {
    return parseIn(arena, text, why, who) catch |e| {
        if (e == error.Refused) why.* = try who.prefix(arena, why.*);
        return e;
    };
}

/// `parseFor`, its refusals without whose options they are.
fn parseIn(arena: Allocator, text: []const u8, why: *[]const u8, who: Subject) Error!Options {
    const service = who == .service;
    const words = try health.splitOptions(arena, text);
    var env: std.ArrayList(job_mod.EnvVar) = .empty;
    var add_hosts: std.ArrayList(AddHost) = .empty;
    var tmpfs_list: std.ArrayList(Tmpfs) = .empty;
    var out: Options = .{};
    var i: usize = 0;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (std.mem.eql(u8, w, "--no-healthcheck") or std.mem.eql(u8, w, "--init")) {
            out.no_effect += 1;
            continue;
        }
        const found = flagOf(w) orelse return refuse(arena, why, w, "is not carried out natively");
        var value: []const u8 = undefined;
        if (found.attached) |v| {
            value = v;
        } else if (i + 1 < words.len) {
            i += 1;
            value = words[i];
        } else return refuse(arena, why, w, "has no value");
        const name = found.def.long;
        if (value.len == 0) return refuse(arena, why, w, "has an empty value");
        if (!service) for ([_][]const u8{ "--entrypoint", "--name", "--label", "--security-opt" }) |only|
            if (std.mem.eql(u8, name, only)) return refuse(arena, why, w, "is not carried out natively");
        if (service) for ([_][]const u8{ "--device", "--gpus" }) |only|
            if (std.mem.eql(u8, name, only)) return refuse(arena, why, w, "is not carried out natively for a service");
        if (service) for (job_limits) |limit| if (std.mem.eql(u8, name, limit))
            return refuse(arena, why, w, "is not carried out for a service natively: a job's " ++
                "services share one cgroup, under the job's limits");
        if (std.mem.eql(u8, name, "--env")) {
            // A bare `-e NAME` copies the runner's own variable, which a job must never get.
            const eq = std.mem.indexOfScalar(u8, value, '=') orelse
                return refuse(arena, why, w, "copies a variable from the runner's environment");
            if (eq == 0) return refuse(arena, why, w, "has no variable name");
            // GitHub sets `HOME=/github/home` after a job container's options, so the flag never
            // wins there; a service's HOME is its own.
            if (!service and std.mem.eql(u8, value[0..eq], "HOME")) {
                out.no_effect += 1;
                continue;
            }
            try env.append(arena, .{ .name = value[0..eq], .value = value[eq + 1 ..] });
        } else if (std.mem.eql(u8, name, "--user")) {
            if (!userIsPlain(value)) return refuse(arena, why, w, "is not a user, a uid, or " ++
                "user:group");
            out.user = value;
        } else if (std.mem.eql(u8, name, "--device")) {
            if (devices.parseDevice(&out.devices, value)) |reason| return refuse(arena, why, w, reason);
        } else if (std.mem.eql(u8, name, "--gpus")) {
            if (devices.parseGpus(&out.devices, value)) |reason| return refuse(arena, why, w, reason);
        } else if (std.mem.eql(u8, name, "--hostname")) {
            if (!hostnameIsPlain(value)) return refuse(arena, why, w, "is not a hostname " ++
                "(letters, digits, `-` and `.`, at most 64 characters)");
            out.hostname = value;
        } else if (std.mem.eql(u8, name, "--add-host")) {
            if (service) return refuse(arena, why, w, "is not carried out for a service " ++
                "natively: a job's services share its hosts file");
            try add_hosts.append(arena, try parseAddHost(arena, w, value, why));
        } else if (std.mem.eql(u8, name, "--shm-size")) {
            const n = parseSize(value) orelse return refuse(arena, why, w, "is not a size " ++
                "Docker reads (a number of bytes, or with b, k, m, g or t)");
            if (n == 0) return refuse(arena, why, w, "is zero");
            out.shm_size = n;
        } else if (std.mem.eql(u8, name, "--memory")) {
            const n = parseSize(value) orelse return refuse(arena, why, w, "is not a size " ++
                "Docker reads (a number of bytes, or with b, k, m, g or t)");
            if (n < min_memory) return refuse(arena, why, w, "is below the 6 MiB Docker takes");
            out.memory = n;
        } else if (std.mem.eql(u8, name, "--cpus")) {
            const n = parseCpus(value) orelse return refuse(arena, why, w, "is not a number of " ++
                "CPUs Docker reads (a decimal such as 0.5 or 1.5, with at most nine decimals; " ++
                "not negative)");
            out.nano_cpus = if (n == 0) null else n;
        } else if (std.mem.eql(u8, name, "--cpu-quota")) {
            const n = std.fmt.parseInt(i64, value, 10) catch
                return refuse(arena, why, w, "is not a whole number of microseconds");
            // Docker's runtime takes a negative quota as "no quota" (runc writes `max`).
            out.cpu_quota = if (n <= 0) null else std.math.cast(u64, n);
        } else if (std.mem.eql(u8, name, "--cpu-period")) {
            const n = std.fmt.parseInt(i64, value, 10) catch
                return refuse(arena, why, w, "is not a whole number of microseconds");
            if (n != 0 and (n < min_cpu_period or n > max_cpu_period)) return refuse(arena, why, w, "is not 0 or " ++
                "between 1000 and 1000000 microseconds (1 ms to 1 s), as Docker takes");
            out.cpu_period = if (n == 0) null else std.math.cast(u32, n);
        } else if (std.mem.eql(u8, name, "--cpu-shares")) {
            const n = std.fmt.parseInt(i64, value, 10) catch
                return refuse(arena, why, w, "is not a whole number");
            // `getCPUResources`: "invalid CPU shares (%d): value must be a positive integer".
            if (n < 0) return refuse(arena, why, w, "is negative");
            out.cpu_shares = if (n == 0) null else std.math.cast(u64, n);
        } else if (std.mem.eql(u8, name, "--cpuset-cpus") or std.mem.eql(u8, name, "--cpuset-mems")) {
            checkList(value) catch |e| return switch (e) {
                error.Malformed => refuse(arena, why, w, "is not a list of numbers and ranges such as `0-3,5`"),
                error.TooLarge => refuse(arena, why, w, "names an id of a million or more, past any " ++
                    "machine's CPUs or memory nodes"),
            };
            if (std.mem.eql(u8, name, "--cpuset-cpus")) out.cpuset_cpus = value else out.cpuset_mems = value;
        } else if (std.mem.eql(u8, name, "--pids-limit")) {
            const n = std.fmt.parseInt(i64, value, 10) catch
                return refuse(arena, why, w, "is not a whole number");
            // Docker: 0 and negative values unset the limit (`getPidsLimit`).
            if (n > 0 and n < min_pids_limit) return refuse(arena, why, w, "is below the " ++
                "16 processes a native step needs for itself and its sandbox");
            out.pids_limit = if (n <= 0) null else std.math.cast(u64, n);
        } else if (std.mem.eql(u8, name, "--memory-swap")) {
            if (std.mem.eql(u8, value, "-1")) {
                out.memory_swap = -1;
            } else {
                const n = parseSize(value) orelse return refuse(arena, why, w, "is not a size " ++
                    "Docker reads (a number of bytes, or with b, k, m, g or t), or -1");
                out.memory_swap = std.math.cast(i64, n) orelse
                    return refuse(arena, why, w, "is too large");
            }
        } else if (std.mem.eql(u8, name, "--tmpfs")) {
            try tmpfs_list.append(arena, try parseTmpfs(arena, w, value, why));
        } else if (std.mem.eql(u8, name, "--workdir")) {
            if (service) {
                if (value[0] != '/') return refuse(arena, why, w, "is not an absolute path");
                out.workdir = value;
            } else out.no_effect += 1;
        } else if (std.mem.eql(u8, name, "--entrypoint")) {
            out.entrypoint = value;
        } else if (std.mem.eql(u8, name, "--security-opt")) {
            out.no_new_privs = noNewPrivileges(value) orelse return refuse(arena, why, w, "is " ++
                "not carried out natively: of the security options only `no-new-privileges` is " ++
                "(`:true` or `:false`)");
        } else if (std.mem.eql(u8, name, "--name") or std.mem.eql(u8, name, "--label")) {
            // How a service is known (`services:` names it) and what `docker ps` would show:
            // nothing about how it runs.
            out.no_effect += 1;
        } else if (std.mem.eql(u8, name, "--health-cmd")) {
            out.no_effect += 1;
        } else {
            // A `--health-*` flag: read as Docker reads it, so what Docker refuses is refused.
            const ok = if (std.mem.eql(u8, name, "--health-retries"))
                std.fmt.parseInt(u32, value, 10) catch null != null
            else
                health.parseDurationMs(value) != null;
            if (!ok) return refuse(arena, why, w, "is not a value Docker reads");
            out.no_effect += 1;
        }
    }
    if (out.nano_cpus != null and out.cpu_period != null)
        return refuse(arena, why, "--cpus", "cannot be combined with `--cpu-period`");
    if (out.nano_cpus != null and out.cpu_quota != null)
        return refuse(arena, why, "--cpus", "cannot be combined with `--cpu-quota`");
    if (out.cpuMax()) |m| if (m.quota > max_cpu_quota) return refuse(arena, why, if (out.nano_cpus != null) "--cpus" else "--cpu-quota", "gives a quota above " ++
        "what the kernel takes (2^44 - 1 microseconds per period, `MAX_BW`: about 176 million CPUs " ++
        "at the default period)");
    if (out.cpuMax()) |m| if (m.quota < min_cpu_quota) return refuse(arena, why, if (out.nano_cpus != null) "--cpus" else "--cpu-quota", "gives a quota below " ++
        "1 ms per period (Docker: `CPU cfs quota can not be less than 1ms`; 0.01 CPUs at the " ++
        "default period)");
    if (out.memory_swap) |sw| if (sw > 0) {
        // `verifyPlatformContainerResources`: "You should always set the Memory limit when using
        // Memoryswap limit, see usage", and "Minimum memoryswap limit should be larger than
        // memory limit, see usage".
        const m = out.memory orelse return refuse(arena, why, "--memory-swap", "needs `--memory`: " ++
            "Docker refuses a swap limit without a memory limit");
        if (sw < m) return refuse(arena, why, "--memory-swap", "is below `--memory` (it is memory " ++
            "plus swap)");
    };
    out.env = env.items;
    out.add_hosts = add_hosts.items;
    out.tmpfs = tmpfs_list.items;
    for (out.tmpfs, 0..) |t, n| for (out.tmpfs[0..n]) |earlier| if (std.mem.eql(u8, earlier.target, t.target))
        return refuse(arena, why, "--tmpfs", "mounts a path an earlier `--tmpfs` mounts");
    return out;
}

/// The flags that are limits of the job's cgroup: a job container's, never a service's.
const job_limits = [_][]const u8{
    "--memory",      "--cpus",        "--cpu-quota",  "--cpu-period",  "--cpu-shares",
    "--cpuset-cpus", "--cpuset-mems", "--pids-limit", "--memory-swap",
};

/// The kernel's and Docker's bounds (moby `daemon/daemon_unix.go`, `verifyPlatformContainerResources`:
/// "CPU cfs period can not be less than 1ms (i.e. 1000) or larger than 1s (i.e. 1000000)", "CPU cfs
/// quota can not be less than 1ms (i.e. 1000)").
const min_cpu_period: i64 = 1000;
const max_cpu_period: i64 = 1_000_000;
const min_cpu_quota: u64 = 1000;
/// The kernel's largest `cpu.max` quota, in microseconds (`MAX_BW = (1 << 44) - 1`, kernel/sched/core.c,
/// `tg_set_cfs_bandwidth`: larger is EINVAL).
const max_cpu_quota: u64 = (1 << 44) - 1;
/// A step's own processes (its shell, the sandbox's helper) count against `pids.max`.
const min_pids_limit: i64 = 16;
/// The period Docker gives `--cpus` (moby `daemon/daemon_unix.go`, `getCPUResources`: `period :=
/// uint64(100 * time.Millisecond / time.Microsecond)`; `quota := NanoCPUs * period / 1e9`) and the kernel's default for a quota alone.
const default_cpu_period: u32 = 100_000;

/// What the job's `cpu.max` is: `quota` microseconds of CPU time per `period`.
pub const CpuMax = struct { quota: u64, period: u32 };

/// `--cpus` as Docker's CLI reads it (`opts.ParseCPUs`: `big.Rat.SetString`, times 1e9, and "value
/// is too precise" unless that is whole): a decimal with an optional sign and exponent, or `a/b`.
/// Billionths of a CPU; null for what Docker refuses, and for a negative (the daemon's "range of
/// CPUs is from 0.01"). Exact, in integers.
fn parseCpus(text: []const u8) ?u64 {
    var s = text;
    if (s.len > 0 and (s[0] == '+' or s[0] == '-')) {
        if (s[0] == '-') return null;
        s = s[1..];
    }
    if (std.mem.indexOfScalar(u8, s, '/')) |slash| {
        const num = std.fmt.parseInt(u64, s[0..slash], 10) catch return null;
        const den = std.fmt.parseInt(u64, s[slash + 1 ..], 10) catch return null;
        if (den == 0) return null;
        const scaled = @as(u128, num) * 1_000_000_000;
        if (scaled % den != 0) return null;
        return std.math.cast(u64, scaled / den);
    }
    var exp: i32 = 0;
    var mantissa = s;
    if (std.mem.indexOfAny(u8, s, "eE")) |e| {
        mantissa = s[0..e];
        exp = std.fmt.parseInt(i32, s[e + 1 ..], 10) catch return null;
        if (exp < -40 or exp > 40) return null;
    }
    var digits: u128 = 0;
    var seen = false;
    var decimals: i32 = 0;
    var after_point = false;
    for (mantissa) |c| {
        if (c == '.') {
            if (after_point) return null;
            after_point = true;
        } else if (c >= '0' and c <= '9') {
            seen = true;
            digits = std.math.add(u128, std.math.mul(u128, digits, 10) catch return null, c - '0') catch return null;
            if (after_point) decimals += 1;
        } else return null;
    }
    if (!seen) return null;
    // value = digits * 10^(exp - decimals); nano = value * 10^9.
    var shift = exp - decimals + 9;
    var n = digits;
    while (shift > 0) : (shift -= 1) n = std.math.mul(u128, n, 10) catch return null;
    while (shift < 0) : (shift += 1) {
        if (n % 10 != 0) return null;
        n /= 10;
    }
    return std.math.cast(u64, n);
}

/// Docker takes no `--memory` below this (`MinMemoryLimit`).
const min_memory: u64 = 6 << 20;

/// A size as `units.RAMInBytes` reads one, whole numbers only: bytes, or a number with `b`, `k`,
/// `m`, `g` or `t` (and `kb`... `tb`), in any case, as powers of 1024.
fn parseSize(text: []const u8) ?u64 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0 or end > 15) return null;
    const n = std.fmt.parseInt(u64, text[0..end], 10) catch return null;
    const unit = text[end..];
    const shift: u6 = if (unit.len == 0 or std.ascii.eqlIgnoreCase(unit, "b"))
        0
    else if (std.ascii.eqlIgnoreCase(unit, "k") or std.ascii.eqlIgnoreCase(unit, "kb"))
        10
    else if (std.ascii.eqlIgnoreCase(unit, "m") or std.ascii.eqlIgnoreCase(unit, "mb"))
        20
    else if (std.ascii.eqlIgnoreCase(unit, "g") or std.ascii.eqlIgnoreCase(unit, "gb"))
        30
    else if (std.ascii.eqlIgnoreCase(unit, "t") or std.ascii.eqlIgnoreCase(unit, "tb"))
        40
    else
        return null;
    return std.math.shlExact(u64, n, shift) catch null;
}

/// A hostname Docker takes (RFC 1123, at most 64 characters, as `sethostname` does).
fn hostnameIsPlain(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (name[0] == '-' or name[0] == '.' or name[name.len - 1] == '-' or name[name.len - 1] == '.')
        return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '.') return false;
    return true;
}

/// `--add-host name:ip` (or `name=ip`, which newer Docker reads too). The address is IPv4, as the
/// jobs' network is; `host-gateway` stands for the host's address, which a job has no business
/// with, and is refused.
fn parseAddHost(arena: Allocator, flag: []const u8, value: []const u8, why: *[]const u8) Error!AddHost {
    const sep = std.mem.indexOfAny(u8, value, ":=") orelse
        return refuse(arena, why, flag, "is not name:ip");
    const name = value[0..sep];
    const ip = value[sep + 1 ..];
    if (!hostnameIsPlain(name)) return refuse(arena, why, flag, "has a name that is not a hostname");
    if (std.mem.eql(u8, ip, "host-gateway")) return refuse(arena, why, flag, "names " ++
        "`host-gateway`, the host's address, which a job does not get");
    if (parseIp4(ip) == null) return refuse(arena, why, flag, "has an address that is not an " ++
        "IPv4 address");
    return .{ .name = name, .ip = ip };
}

/// `--tmpfs path[:options]`: `rw`, `ro`, `exec`, `noexec`, `nosuid`, `nodev` (a tmpfs is always
/// nosuid and nodev here), `size=` and `mode=`. `suid` and `dev` are refused, as are the options
/// that name ids (`uid=`, `gid=`: they would be ids of the host's namespace) and any other.
fn parseTmpfs(arena: Allocator, flag: []const u8, value: []const u8, why: *[]const u8) Error!Tmpfs {
    const colon = std.mem.indexOfScalar(u8, value, ':');
    const path = if (colon) |c| value[0..c] else value;
    var out: Tmpfs = .{ .target = undefined };
    out.target = cleanTarget(arena, path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotPlain => return refuse(arena, why, flag, "has a path that is not an absolute " ++
            "path without `.` or `..`"),
    };
    if (out.target.len <= 1) return refuse(arena, why, flag, "mounts the root directory");
    if (tmpfsHides(out.target)) |reason| return refuse(arena, why, flag, reason);
    const options = if (colon) |c| value[c + 1 ..] else "";
    var it = std.mem.splitScalar(u8, options, ',');
    while (it.next()) |o| {
        if (o.len == 0 or std.mem.eql(u8, o, "rw") or std.mem.eql(u8, o, "nosuid") or
            std.mem.eql(u8, o, "nodev") or std.mem.eql(u8, o, "noexec"))
        {
            if (std.mem.eql(u8, o, "noexec")) out.exec = false;
            continue;
        }
        if (std.mem.eql(u8, o, "ro")) {
            out.read_only = true;
        } else if (std.mem.eql(u8, o, "exec")) {
            out.exec = true;
        } else if (std.mem.startsWith(u8, o, "size=")) {
            out.size = parseSize(o[5..]) orelse return refuse(arena, why, flag, "has a size " ++
                "that Docker does not read");
            if (out.size == 0) return refuse(arena, why, flag, "has a size of zero");
        } else if (std.mem.startsWith(u8, o, "mode=")) {
            out.mode = std.fmt.parseInt(u32, o[5..], 8) catch 0o10000;
            if (out.mode > 0o7777) return refuse(arena, why, flag, "has a mode that is not octal " ++
                "permissions");
        } else if (std.mem.eql(u8, o, "suid") or std.mem.eql(u8, o, "dev")) {
            return refuse(arena, why, flag, "asks for `suid` or `dev`, which the sandbox never " ++
                "gives a mount");
        } else return refuse(arena, why, flag, "has a mount option the sandbox does not carry " ++
            "out (only rw, ro, exec, noexec, nosuid, nodev, size and mode)");
    }
    return out;
}

/// A `--security-opt` (or the Docker API's `SecurityOpt` entry) as moby reads `no-new-privileges`
/// (`daemon/daemon_unix.go`, `parseSecurityOpt`): the bare word is true; otherwise its value after
/// `=` or `:`, as Go's `strconv.ParseBool` reads one. Null for any other option or value.
pub fn noNewPrivileges(opt: []const u8) ?bool {
    const key = "no-new-privileges";
    if (std.mem.eql(u8, opt, key)) return true;
    if (!std.mem.startsWith(u8, opt, key) or opt.len == key.len) return null;
    if (opt[key.len] != '=' and opt[key.len] != ':') return null;
    const v = opt[key.len + 1 ..];
    for ([_][]const u8{ "1", "t", "T", "TRUE", "true", "True" }) |yes|
        if (std.mem.eql(u8, v, yes)) return true;
    for ([_][]const u8{ "0", "f", "F", "FALSE", "false", "False" }) |no|
        if (std.mem.eql(u8, v, no)) return false;
    return null;
}

const Found = struct { def: Flag, attached: ?[]const u8 };

fn flagOf(w: []const u8) ?Found {
    for (valued) |f| {
        if (std.mem.eql(u8, w, f.long)) return .{ .def = f, .attached = null };
        if (std.mem.startsWith(u8, w, f.long) and w.len > f.long.len and w[f.long.len] == '=')
            return .{ .def = f, .attached = w[f.long.len + 1 ..] };
        if (f.short != 0 and w.len >= 2 and w[0] == '-' and w[1] == f.short) {
            if (w.len == 2) return .{ .def = f, .attached = null };
            const rest = w[2..];
            return .{ .def = f, .attached = if (rest[0] == '=') rest[1..] else rest };
        }
    }
    return null;
}

/// Whether `user` is written as `images.userIds` reads it: no whitespace or control characters,
/// at most one colon, and both sides of it non-empty.
fn userIsPlain(user: []const u8) bool {
    var colons: usize = 0;
    for (user) |c| {
        if (c == ':') colons += 1;
        if (c <= ' ' or c == 0x7f) return false;
    }
    if (colons > 1) return false;
    if (colons == 1) return user[0] != ':' and user[user.len - 1] != ':';
    return true;
}

fn refuse(arena: Allocator, why: *[]const u8, word: []const u8, reason: []const u8) Error {
    const fmt = "option `{s}` {s}";
    why.* = std.fmt.allocPrint(arena, fmt, .{ word, reason }) catch return error.OutOfMemory;
    return error.Refused;
}

/// Where `unsupported` reads: its answer points in here, so it holds until the next call on the
/// same thread, which is long enough for the caller to print it.
threadlocal var scratch: [8192]u8 = undefined;

/// One `ports:` entry the native job carries out: published from the host into the job's
/// network (`publish.zig`).
pub const Port = struct {
    /// The host address, when the entry names one; null for the operator's default
    /// (`RUNNER_NATIVE_PORT_ADDRESSES`' first, 127.0.0.1 unless set).
    address: ?[4]u8 = null,
    /// The host port; 0 for one the kernel picks, as Docker picks one for `80` or `ip::80`.
    host: u16 = 0,
    container: u16,
    udp: bool = false,
};

fn refusePort(arena: Allocator, why: *[]const u8, raw: []const u8, reason: []const u8) Error {
    why.* = std.fmt.allocPrint(arena, "a job container's port `{s}` {s}", .{
        raw,
        reason,
    }) catch return error.OutOfMemory;
    return error.Refused;
}

/// `raw` as `docker create -p` reads it (GitHub's runner passes each `ports:` entry on as one,
/// `DockerCommandManager.DockerCreate`; Docker's grammar is `nat.ParsePortSpec`):
/// `[ip:][hostPort:]containerPort[/proto]`. Carried out: an IPv4 address or none, a host port or
/// none (`80`, `ip::80`: one the kernel picks), `tcp` (the default) and `udp`. Refused, with why
/// (the job fails in "Set up job"): ranges (`8000-8010:8000-8010`), IPv6 addresses,
/// `sctp`, port 0 and what is not a port.
pub fn parsePort(arena: Allocator, raw: []const u8, why: *[]const u8) Error!Port {
    var t = std.mem.trim(u8, raw, " ");
    var udp = false;
    if (std.mem.indexOfScalar(u8, t, '/')) |slash| {
        const proto = t[slash + 1 ..];
        if (std.ascii.eqlIgnoreCase(proto, "udp")) {
            udp = true;
        } else if (!std.ascii.eqlIgnoreCase(proto, "tcp"))
            return refusePort(arena, why, raw, "is not TCP or UDP");
        t = t[0..slash];
    }
    if (std.mem.indexOfScalar(u8, t, '[') != null) return refusePort(arena, why, raw, "names an " ++
        "IPv6 address, which is not native (the jobs' network is IPv4)");
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, t, ':');
    while (it.next()) |p| {
        if (n == parts.len) return refusePort(arena, why, raw, "is not [ip:][hostPort:]containerPort");
        parts[n] = p;
        n += 1;
    }
    for (parts[0..n]) |p| if (std.mem.indexOfScalar(u8, p, '-') != null)
        return refusePort(arena, why, raw, "is a range of ports, which is not native");
    const container = portNumber(parts[n - 1]) orelse
        return refusePort(arena, why, raw, "has a container port that is not 1 to 65535");
    var out: Port = .{ .container = container, .udp = udp };
    if (n >= 2 and parts[n - 2].len > 0) out.host = portNumber(parts[n - 2]) orelse
        return refusePort(arena, why, raw, "has a host port that is not 1 to 65535");
    if (n == 3) out.address = parseIp4(parts[0]) orelse
        return refusePort(arena, why, raw, "has a host address that is not an IPv4 address");
    return out;
}

fn portNumber(s: []const u8) ?u16 {
    if (s.len == 0 or s.len > 5) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const p = std.fmt.parseInt(u16, s, 10) catch return null;
    return if (p == 0) null else p;
}

/// `a.b.c.d`, each part 0 to 255 in decimal.
pub fn parseIp4(s: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| {
        if (n == 4 or p.len == 0 or p.len > 3) return null;
        for (p) |c| if (!std.ascii.isDigit(c)) return null;
        out[n] = std.fmt.parseInt(u8, p, 10) catch return null;
        n += 1;
    }
    return if (n == 4) out else null;
}

/// A job container's `ports:`, each read by `parsePort`; a literal list only (one with an
/// expression in it is evaluated first, `evaluateContainer`, and one not evaluated is refused).
/// Two entries with
/// one host address, port and protocol are refused, as Docker refuses the second bind.
pub fn ports(arena: Allocator, list: []const job_mod.Template, why: *[]const u8) Error![]const Port {
    var out: std.ArrayList(Port) = .empty;
    for (list) |t| {
        const raw = switch (t) {
            .lit => |l| l,
            .expr => {
                why.* = "a job container's `ports:` given by an expression were not evaluated";
                return error.Refused;
            },
        };
        const p = try parsePort(arena, raw, why);
        if (p.host != 0) for (out.items) |q| {
            const same_address = if (p.address == null or q.address == null)
                p.address == null and q.address == null
            else
                std.mem.eql(u8, &p.address.?, &q.address.?);
            if (q.host == p.host and q.udp == p.udp and same_address)
                return refusePort(arena, why, raw, "publishes a host port an earlier entry publishes");
        };
        try out.append(arena, p);
    }
    return out.items;
}

/// One `volumes:` entry the native job carries out.
pub const Volume = struct {
    /// A named volume's name; null for an anonymous one.
    name: ?[]const u8,
    /// Absolute, with no `.`, `..` or empty part.
    target: []const u8,
    /// A host path's source, as written (absolute; `host_paths.resolve` decides at the job's
    /// start whether the operator allows it). `name` is null then.
    host: ?[]const u8 = null,
    /// `:ro`: a named volume's or a host path's mount is read-only (an anonymous one's is
    /// refused).
    read_only: bool = false,
};

/// The job container's `volumes:`, all carried out.
pub const Volumes = struct {
    /// Every volume, in order.
    list: []const Volume = &.{},
    /// Every volume's mount point, in order.
    targets: []const []const u8 = &.{},
    /// How many of them are named.
    named: usize = 0,
};

fn refuseVolume(arena: Allocator, why: *[]const u8, raw: []const u8, reason: []const u8) Error {
    why.* = std.fmt.allocPrint(arena, "volume `{s}` {s}", .{
        raw,
        reason,
    }) catch return error.OutOfMemory;
    return error.Refused;
}

/// What GitHub's runner mounts itself in a job container (`ContainerInfo`, `ContainerOperationProvider`),
/// which Docker would refuse a second mount of.
const docker_socket = "/var/run/docker.sock";
const runner_mounts = [_][]const u8{
    "/__w", "/__t", "/__e", "/github/home", "/github/workflow", docker_socket,
};
/// Directories the sandbox mounts itself, and everything below them.
const sandbox_trees = [_][]const u8{ "/proc", "/sys", "/dev" };
/// What a tmpfs must not cover besides `runner_mounts`: the runner's other mounts of a container
/// job, and the files it puts in place (`/etc/hosts` and `/etc/resolv.conf` bound from the job's,
/// `/etc/hostname`). A tmpfs only hides what is below its path, so it is refused at, below and
/// above each of them.
const runner_paths = [_][]const u8{
    "/github/file_commands", "/github/workspace", "/etc/hosts", "/etc/resolv.conf", "/etc/hostname",
};

/// Why a `--tmpfs` at `path` (clean and absolute) is refused for what it would cover, or null. Also
/// the sandbox's check of the mount point after the image's symlinks are followed
/// (`sandbox.mountTmpfs`), since an allowed name can be a link onto a refused path.
pub fn tmpfsHides(path: []const u8) ?[]const u8 {
    if (path.len <= 1) return "mounts the root directory";
    for (runner_mounts ++ runner_paths) |m| {
        if (under(path, m)) return "mounts where the runner mounts its own directory or puts its " ++
            "own file";
        if (under(m, path)) return "mounts above a directory or file the runner mounts or puts " ++
            "in place, which it would hide";
    }
    for (sandbox_trees) |t| if (under(path, t)) return "mounts inside a directory the sandbox " ++
        "mounts itself";
    return null;
}

/// The one rule for a job with no cgroup of its own (`RUNNER_NATIVE_CGROUP=none`), where a tmpfs
/// is charged to nobody: every `--tmpfs` has a `size=`, and the sizes and `--shm-size` add up to
/// at most `unaccounted_limit`. Why the options are refused, or null.
const unaccounted_limit: u64 = 1 << 30;
pub fn withoutCgroup(o: Options) ?[]const u8 {
    var total: u64 = o.shm_size orelse 0;
    for (o.tmpfs) |t| {
        if (t.size == 0) return "a `--tmpfs` without a `size=` needs the job's own cgroup, which this " ++
            "job has none of (RUNNER_NATIVE_CGROUP): it would hold up to half the host's memory";
        total +|= t.size;
    }
    if (total > unaccounted_limit) return "the `--tmpfs` sizes and `--shm-size` add up to more " ++
        "than 1 GiB, which only a job with its own cgroup (RUNNER_NATIVE_CGROUP) may ask for";
    return null;
}

/// `raw` as GitHub's runner reads a job container's `volumes:` entry (`MountVolume.ParseVolumeString`):
/// `target`, `source:target` or `source:target:ro` (and `target:ro`), which it passes on as
/// `docker create -v`. Carried out: an anonymous volume, a directory of the job's filesystem (new
/// and empty, or holding what the image has there, as the job's own overlay does) that lives as
/// long as the job, and a named one, read-only or not, which outlives the job as Docker's does
/// (`volumes.openNamed`, bound from the store). A path of the host as the source, read-only or
/// not, is read here and decided when the job starts (`host_paths.zig`: off unless the operator
/// allows the directory, and failed then). Refused, with why: an anonymous
/// read-only volume (that would need a mount of its own), and a target that is not a plain
/// directory of the container.
fn parseVolume(arena: Allocator, raw: []const u8, why: *[]const u8) Error!Volume {
    return parseVolumeWith(arena, raw, why, false);
}

/// `parseVolume`; with `socket_ok` a target at the runner's `/var/run/docker.sock` is read, not
/// refused: the job has the option for a Docker API of its own on, and gives up the API where
/// its own volume is (`Backend.dropDockerApi`) instead of going to another backend.
fn parseVolumeWith(arena: Allocator, raw: []const u8, why: *[]const u8, socket_ok: bool) Error!Volume {
    return volumeIn(arena, raw, why, socket_ok) catch |e| {
        if (e == error.Refused) why.* = try std.fmt.allocPrint(arena, "a job container's {s}", .{why.*});
        return e;
    };
}

/// A service's `volumes:` entry, read as a job container's is (`parseVolume`). Carried out: an
/// anonymous volume, which for a service is a directory of its own filesystem (its overlay over
/// its image, holding what the image has there), gone with the job as the service is. Refused:
/// a named volume and a path of the host, which a native service does not mount.
pub fn serviceVolume(arena: Allocator, name: []const u8, raw: []const u8, why: *[]const u8) Error!void {
    const v = volumeIn(arena, raw, why, false) catch |e| {
        if (e == error.Refused) why.* = try std.fmt.allocPrint(arena, "the service `{s}`'s {s}", .{ name, why.* });
        return e;
    };
    const reason: []const u8 = if (v.name != null)
        "is a named volume, which a native service does not mount yet (a job container's can)"
    else if (v.host != null)
        "is a path of the host, which a native service does not mount (a job container's can, " ++
            "where the operator allows it: RUNNER_NATIVE_HOST_PATHS)"
    else
        return;
    why.* = try std.fmt.allocPrint(arena, "the service `{s}`'s volume `{s}` {s}", .{ name, raw, reason });
    return error.Refused;
}

/// What a service's literal `options:` and `volumes:` ask for that it cannot have natively, for
/// `Backend.unsupported`, or null. Ones with an expression are read when the service starts
/// (`steps/services.zig`, `serviceSpec`), with the same rules. A whole list given by one
/// expression is not read there, so it is refused here.
pub fn serviceUnsupported(svc: job_mod.Service) ?[]const u8 {
    if (svc.ports_expr != null) return "a service's `ports:` given by one expression are not " ++
        "native yet (an expression for each entry is)";
    if (svc.volumes_expr != null) return "a service's `volumes:` given by one expression are not " ++
        "native yet (an expression for each entry is)";
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var why: []const u8 = "";
    if (svc.options) |t| switch (t) {
        .lit => |text| _ = parseFor(fba.allocator(), text, &why, .{ .service = svc.name }) catch |e| return switch (e) {
            error.Refused => why,
            error.OutOfMemory => "a service's `options:` are too long to read natively",
        },
        .expr => {},
    };
    for (svc.volumes) |t| switch (t) {
        .lit => |raw| serviceVolume(fba.allocator(), svc.name, raw, &why) catch |e| return switch (e) {
            error.Refused => why,
            error.OutOfMemory => "a service's `volumes:` are too long to read natively",
        },
        .expr => {},
    };
    return null;
}

/// `parseVolumeWith`, its refusals without whose volume they are.
fn volumeIn(arena: Allocator, raw: []const u8, why: *[]const u8, socket_ok: bool) Error!Volume {
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, raw, ':');
    while (it.next()) |p| {
        if (n == parts.len) return refuseVolume(arena, why, raw, "has more than three parts");
        if (p.len == 0) return refuseVolume(arena, why, raw, "has an empty part");
        parts[n] = p;
        n += 1;
    }
    var name: ?[]const u8 = null;
    var target = parts[0];
    var read_only = false;
    if (n == 2 and std.ascii.eqlIgnoreCase(parts[1], "ro")) {
        read_only = true;
    } else if (n >= 2) {
        name = parts[0];
        target = parts[1];
        read_only = n == 3 and std.ascii.eqlIgnoreCase(parts[2], "ro");
    }
    var host: ?[]const u8 = null;
    if (name) |s| {
        if (s[0] == '/') {
            // Decided at the job's start against the operator's list (`host_paths.zig`), and
            // failed there when it is not on it.
            host = s;
            name = null;
        } else if (!volumeName(s)) return refuseVolume(arena, why, raw, "has a source that is " ++
            "not a volume name Docker takes");
    }
    if (read_only and name == null and host == null) return refuseVolume(arena, why, raw, "is an " ++
        "anonymous read-only volume, which needs a mount of its own (a named one or a host " ++
        "path's can be read-only)");
    const clean = cleanTarget(arena, target) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotPlain => return refuseVolume(arena, why, raw, "has a target that is not an " ++
            "absolute path without `.` or `..`"),
    };
    if (clean.len <= 1) return refuseVolume(arena, why, raw, "mounts the root directory");
    for (runner_mounts) |m| if (std.mem.eql(u8, clean, m) and !(socket_ok and std.mem.eql(u8, m, docker_socket))) return refuseVolume(arena, why, raw, "mounts " ++
        "where the runner mounts its own directory");
    for (sandbox_trees) |t| if (under(clean, t)) return refuseVolume(arena, why, raw, "mounts " ++
        "inside a directory the sandbox mounts itself");
    return .{ .name = name, .target = clean, .host = host, .read_only = read_only };
}

/// Whether `path` is `tree` or below it.
pub fn under(path: []const u8, tree: []const u8) bool {
    return std.mem.startsWith(u8, path, tree) and
        (path.len == tree.len or path[tree.len] == '/');
}

/// Docker's rule for a volume name: `[a-zA-Z0-9][a-zA-Z0-9_.-]+`.
fn volumeName(s: []const u8) bool {
    if (s.len < 2 or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s[1..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.' and c != '-') return false;
    return true;
}

/// `path` with its empty and `.` parts dropped; `error.NotPlain` for a relative path or a `..`.
fn cleanTarget(arena: Allocator, path: []const u8) error{ OutOfMemory, NotPlain }![]const u8 {
    if (path.len == 0 or path[0] != '/') return error.NotPlain;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.NotPlain;
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) try out.append(arena, '/');
    return out.items;
}

/// A job container's `volumes:`, each read by `parseVolume`; a literal list only (one with an
/// expression in it is evaluated first, `evaluateContainer`, and one not evaluated is refused).
/// Refused too: two volumes at
/// one path or one named volume at two (Docker refuses the first, and the second would need a
/// bind to be one directory in two places).
pub fn volumes(arena: Allocator, list: []const job_mod.Template, why: *[]const u8) Error!Volumes {
    return volumesWith(arena, list, why, false);
}

pub fn volumesWith(arena: Allocator, list: []const job_mod.Template, why: *[]const u8, socket_ok: bool) Error!Volumes {
    var all: std.ArrayList(Volume) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    for (list) |t| {
        const raw = switch (t) {
            .lit => |l| l,
            .expr => {
                why.* = "a job container's `volumes:` given by an expression were not evaluated";
                return error.Refused;
            },
        };
        const v = try parseVolumeWith(arena, raw, why, socket_ok);
        for (targets.items) |earlier| if (std.mem.eql(u8, earlier, v.target))
            return refuseVolume(arena, why, raw, "mounts a path an earlier volume mounts");
        if (v.name) |name| {
            for (names.items) |earlier| if (std.mem.eql(u8, earlier, name))
                return refuseVolume(arena, why, raw, "is a named volume mounted at two paths");
            try names.append(arena, name);
        }
        try targets.append(arena, v.target);
        try all.append(arena, v);
    }
    return .{ .list = all.items, .targets = targets.items, .named = names.items.len };
}

/// Why a job container cannot be native, or null: its `ports:`, any of its `volumes:` that
/// `volumes` does not carry out, and any of its `options:` that `parse` does not carry out
/// (docs/native-backend.md, "Job container options"). `provisioned` is whether its image is the
/// one the runner provisions, whose step user is `RUNNER_STEP_USER`'s choice, not the
/// container's. A field with an expression in it is left to when the job starts, where this is
/// asked again of the container its expressions give (`evaluated` is then true of it).
pub fn unsupported(jc: job_mod.Service, provisioned: bool) ?[]const u8 {
    return unsupportedWith(jc, provisioned, false);
}

/// What devices a job container's literal `options:` ask for; none of one that is not read.
pub fn devicesAsked(jc: job_mod.Service) devices.Ask {
    const text = switch (jc.options orelse return .{}) {
        .lit => |l| l,
        .expr => return .{},
    };
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var why: []const u8 = "";
    return (parse(fba.allocator(), text, &why) catch return .{}).devices;
}

/// `unsupported`, where `socket_ok` is whether a volume at `/var/run/docker.sock` is carried out
/// (the job has a Docker API of its own, which it then gives up).
pub fn unsupportedWith(jc: job_mod.Service, provisioned: bool, socket_ok: bool) ?[]const u8 {
    const literal_volumes = jc.volumes_expr == null and !anyExpression(jc.volumes);
    if (jc.ports_expr == null and !anyExpression(jc.ports) and jc.ports.len > 0) {
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        var why: []const u8 = "";
        _ = ports(fba.allocator(), jc.ports, &why) catch |e| return switch (e) {
            error.Refused => why,
            error.OutOfMemory => "a job container's `ports:` are too long to read natively",
        };
    }
    if (literal_volumes and jc.volumes.len > 0) {
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        var why: []const u8 = "";
        // A named one is the job's alone: a service's named volume, which would share it, is
        // refused (`serviceVolume`).
        _ = volumesWith(fba.allocator(), jc.volumes, &why, socket_ok) catch |e| return switch (e) {
            error.Refused => why,
            error.OutOfMemory => "a job container's `volumes:` are too long to read natively",
        };
    }
    const t = jc.options orelse return null;
    const text = switch (t) {
        .lit => |l| l,
        .expr => return null,
    };
    var fba: std.heap.FixedBufferAllocator = .init(&scratch);
    var why: []const u8 = "";
    const o = parse(fba.allocator(), text, &why) catch |e| return switch (e) {
        error.Refused => why,
        error.OutOfMemory => "a job container's `options:` are too long to read natively",
    };
    if (o.user != null and provisioned) return "a job container's `--user` on the default " ++
        "image, whose steps run as RUNNER_STEP_USER's user, is not native";
    if (o.tmpfs.len > 0 and (jc.volumes.len > 0 or jc.volumes_expr != null)) {
        // Volumes with an expression are checked against the `--tmpfs` with the rest, once
        // evaluated.
        if (!literal_volumes) return null;
        // Fail closed: a job whose volumes cannot be read here is not one to run natively.
        const found = volumesWith(fba.allocator(), jc.volumes, &why, socket_ok) catch return "a job container's " ++
            "`--tmpfs` could not be checked against its `volumes:`";
        for (o.tmpfs) |fs| for (found.targets) |v| if (under(fs.target, v) or under(v, fs.target))
            return "a job container's `--tmpfs` is at or beside a path a volume mounts";
    }
    return null;
}

fn anyExpression(list: []const job_mod.Template) bool {
    for (list) |t| if (t == .expr) return true;
    return false;
}

/// Whether a job container's `ports:`, `volumes:` and `options:` are all literal: what
/// `unsupportedWith` decides whole.
pub fn evaluated(jc: job_mod.Service) bool {
    return jc.ports_expr == null and jc.volumes_expr == null and !anyExpression(jc.ports) and
        !anyExpression(jc.volumes) and (if (jc.options) |o| o == .lit else true);
}

fn expectRefused(arena: Allocator, text: []const u8, flag: []const u8) !void {
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, parse(arena, text, &why));
    if (std.mem.indexOf(u8, why, flag) == null) {
        std.debug.print("{s} is not named in: {s}\n", .{ flag, why });
        return error.TestUnexpectedResult;
    }
}

test "options honoured: --env and --user in every form docker reads, the others noted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";

    const empty = try parse(arena, "", &why);
    try std.testing.expectEqual(@as(usize, 0), empty.env.len);
    try std.testing.expect(empty.user == null);

    const o = try parse(arena, "--env A=1 -e B=2 --env=C=3 -eD=4 -e E=\"two words\" " ++
        "--user 1001:50", &why);
    try std.testing.expectEqual(@as(usize, 5), o.env.len);
    try std.testing.expectEqualStrings("A", o.env[0].name);
    try std.testing.expectEqualStrings("2", o.env[1].value);
    try std.testing.expectEqualStrings("C", o.env[2].name);
    try std.testing.expectEqualStrings("4", o.env[3].value);
    try std.testing.expectEqualStrings("two words", o.env[4].value);
    try std.testing.expectEqualStrings("1001:50", o.user.?);

    // The last `--user` wins, as docker's does; a value may hold `=`; `-u=x` is pflag's `-u x`.
    const u = try parse(arena, "-u root --user=app -u=nobody -e URL=http://h/?a=b", &why);
    try std.testing.expectEqualStrings("nobody", u.user.?);
    try std.testing.expectEqualStrings("URL", u.env[0].name);
    try std.testing.expectEqualStrings("http://h/?a=b", u.env[0].value);

    // GitHub's `HOME=/github/home` comes after the options, so `-e HOME` never takes effect.
    const h = try parse(arena, "-e HOME=/x --env=HOME=/y -e B=1", &why);
    try std.testing.expectEqual(@as(usize, 1), h.env.len);
    try std.testing.expectEqualStrings("B", h.env[0].name);
    try std.testing.expectEqual(@as(u32, 2), h.no_effect);

    // Understood, and with no effect natively: counted so "Set up job" can say so.
    const n = try parse(arena, "--workdir /w -w/x --health-cmd \"pg_isready\" " ++
        "--health-interval 5s --health-timeout=1m30s --health-retries 3 " ++
        "--health-start-period 0 --health-start-interval 1s --no-healthcheck", &why);
    try std.testing.expectEqual(@as(u32, 9), n.no_effect);
    try std.testing.expectEqual(@as(usize, 0), n.env.len);
}

test "options honoured: hostname, add-host, shm-size, tmpfs, memory and init in every spelling" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";

    const o = try parse(arena, "--hostname build-1.local --add-host db:10.0.0.5 " ++
        "--add-host=cache=10.0.0.6 --shm-size 1g --memory 512m --init " ++
        "--tmpfs /run:rw,noexec,size=64m --tmpfs /scratch --tmpfs=/fast:exec,mode=0755,ro", &why);
    try std.testing.expectEqualStrings("build-1.local", o.hostname.?);
    try std.testing.expectEqual(@as(usize, 2), o.add_hosts.len);
    try std.testing.expectEqualStrings("db", o.add_hosts[0].name);
    try std.testing.expectEqualStrings("10.0.0.5", o.add_hosts[0].ip);
    try std.testing.expectEqualStrings("cache", o.add_hosts[1].name);
    try std.testing.expectEqual(@as(?u64, 1 << 30), o.shm_size);
    try std.testing.expectEqual(@as(?u64, 512 << 20), o.memory);
    try std.testing.expectEqual(@as(u32, 1), o.no_effect);
    try std.testing.expectEqual(@as(usize, 3), o.tmpfs.len);
    try std.testing.expectEqualStrings("/run", o.tmpfs[0].target);
    try std.testing.expectEqual(@as(u64, 64 << 20), o.tmpfs[0].size);
    try std.testing.expect(!o.tmpfs[0].exec and !o.tmpfs[0].read_only);
    try std.testing.expectEqual(@as(u32, 0o1777), o.tmpfs[1].mode);
    try std.testing.expect(o.tmpfs[2].exec and o.tmpfs[2].read_only);
    try std.testing.expectEqual(@as(u32, 0o755), o.tmpfs[2].mode);

    // The short forms, and sizes as Docker writes them.
    const s = try parse(arena, "-h box -m2G --shm-size=128MB --tmpfs //var//tmp/./x:size=1k", &why);
    try std.testing.expectEqualStrings("box", s.hostname.?);
    try std.testing.expectEqual(@as(?u64, 2 << 30), s.memory);
    try std.testing.expectEqual(@as(?u64, 128 << 20), s.shm_size);
    try std.testing.expectEqualStrings("/var/tmp/x", s.tmpfs[0].target);
    try std.testing.expectEqual(@as(u64, 1024), s.tmpfs[0].size);
    try std.testing.expectEqual(@as(?u64, 1 << 20), (try parse(arena, "--shm-size 1048576", &why)).shm_size);
}

test "options refused: unsafe or unreadable values of the honoured flags" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // `host-gateway` is the host's address; IPv6 and non-addresses are not the jobs' network.
    try expectRefused(arena, "--add-host db:host-gateway", "--add-host");
    try expectRefused(arena, "--add-host db:::1", "--add-host");
    try expectRefused(arena, "--add-host db", "--add-host");
    try expectRefused(arena, "--add-host bad_name:10.0.0.1", "--add-host");
    try expectRefused(arena, "--add-host db:300.0.0.1", "--add-host");
    try expectRefused(arena, "--hostname -x", "--hostname");
    try expectRefused(arena, "--hostname \"a b\"", "--hostname");
    try expectRefused(arena, "--hostname aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "--hostname");
    try expectRefused(arena, "--shm-size 0", "--shm-size");
    try expectRefused(arena, "--shm-size 1.5g", "--shm-size");
    try expectRefused(arena, "--shm-size 10x", "--shm-size");
    try expectRefused(arena, "--shm-size 99999999999t", "--shm-size");
    try expectRefused(arena, "--memory 1m", "--memory");
    try expectRefused(arena, "--memory lots", "--memory");
    // A tmpfs stays inside the job's filesystem and the sandbox's own mounts.
    try expectRefused(arena, "--tmpfs relative", "--tmpfs");
    try expectRefused(arena, "--tmpfs /a/../etc", "--tmpfs");
    try expectRefused(arena, "--tmpfs /", "--tmpfs");
    try expectRefused(arena, "--tmpfs /proc/sys", "--tmpfs");
    try expectRefused(arena, "--tmpfs /dev", "--tmpfs");
    try expectRefused(arena, "--tmpfs /__w/r", "--tmpfs");
    try expectRefused(arena, "--tmpfs /github/home", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:suid", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:dev", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:uid=0", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:size=big", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:mode=9999", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t:mode=17777", "--tmpfs");
    try expectRefused(arena, "--tmpfs /t --tmpfs /t/", "--tmpfs");
}

test "--cpus, --cpu-quota and --cpu-period as Docker reads them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    // `opts.ParseCPUs` (docker/cli, opts/opts.go): `big.Rat.SetString`, times 1e9, whole or "value
    // is too precise". The runtime then makes quota = NanoCPUs * 100000 / 1e9 (moby,
    // daemon/daemon_unix.go, `getCPUResources`).
    const cases = [_]struct { text: []const u8, nano: ?u64 }{
        .{ .text = "--cpus 0.5", .nano = 500_000_000 },
        .{ .text = "--cpus=1.5", .nano = 1_500_000_000 },
        .{ .text = "--cpus 2", .nano = 2_000_000_000 },
        .{ .text = "--cpus .25", .nano = 250_000_000 },
        .{ .text = "--cpus 1.", .nano = 1_000_000_000 },
        .{ .text = "--cpus +1", .nano = 1_000_000_000 },
        .{ .text = "--cpus 1e-1", .nano = 100_000_000 },
        .{ .text = "--cpus 3/2", .nano = 1_500_000_000 },
        .{ .text = "--cpus 0.010", .nano = 10_000_000 },
        .{ .text = "--cpus 0.000000001", .nano = null }, // refused below (a quota under 1 ms)
        .{ .text = "--cpus 0", .nano = null }, // no limit, as Docker's 0
        .{ .text = "--cpus 0.0", .nano = null },
    };
    for (cases) |c| {
        const o = parse(arena, c.text, &why) catch {
            try std.testing.expect(std.mem.indexOf(u8, c.text, "0.000000001") != null);
            continue;
        };
        try std.testing.expectEqual(c.nano, o.nano_cpus);
    }
    const half = (try parse(arena, "--cpus 0.5", &why)).cpuMax().?;
    try std.testing.expectEqual(@as(u64, 50_000), half.quota);
    try std.testing.expectEqual(@as(u32, 100_000), half.period);
    try std.testing.expectEqual(@as(u64, 150_000), (try parse(arena, "--cpus 1.5", &why)).cpuMax().?.quota);
    try std.testing.expect((try parse(arena, "--cpus 0", &why)).cpuMax() == null);
    // The quota and period flags: a quota alone keeps the kernel's period, a period alone limits
    // nothing, and 0 is unset.
    const q = (try parse(arena, "--cpu-quota 20000", &why)).cpuMax().?;
    try std.testing.expectEqual(@as(u64, 20_000), q.quota);
    try std.testing.expectEqual(@as(u32, 100_000), q.period);
    const qp = (try parse(arena, "--cpu-quota=5000 --cpu-period 10000", &why)).cpuMax().?;
    try std.testing.expectEqual(@as(u64, 5000), qp.quota);
    try std.testing.expectEqual(@as(u32, 10_000), qp.period);
    try std.testing.expect((try parse(arena, "--cpu-period 50000", &why)).cpuMax() == null);
    try std.testing.expect((try parse(arena, "--cpu-quota 0", &why)).cpuMax() == null);
    // What Docker refuses is refused, naming the flag: not a rational number ("failed to parse
    // ... as a rational number"), too precise, out of the daemon's range, quota and period bounds
    // ("CPU cfs quota can not be less than 1ms", "CPU cfs period can not be less than 1ms (i.e.
    // 1000) or larger than 1s (i.e. 1000000)"), and `--cpus` with a quota or period ("Conflicting
    // options: Nano CPUs and CPU Period/Quota cannot both be set").
    for ([_][]const u8{
        "--cpus lots",  "--cpus 1.5x", "--cpus 0.0000000001", "--cpus -1",    "--cpus 1/0", "--cpus 1/3",
        "--cpus 1.2.3", "--cpus .",    "--cpus 1e",           "--cpus 0.001", "--cpus 1,5", "--cpus 0x1",
    }) |text| try expectRefused(arena, text, "--cpus");
    try expectRefused(arena, "--cpu-quota 999", "--cpu-quota");
    try expectRefused(arena, "--cpu-quota 1.5", "--cpu-quota");
    try expectRefused(arena, "--cpu-quota", "--cpu-quota");
    try expectRefused(arena, "--cpu-period 999", "--cpu-period");
    try expectRefused(arena, "--cpu-period 1000001", "--cpu-period");
    try expectRefused(arena, "--cpu-period fast", "--cpu-period");
    try expectRefused(arena, "--cpus 1 --cpu-period 100000", "--cpus");
    try expectRefused(arena, "--cpus 1 --cpu-quota 50000", "--cpus");
    try expectRefused(arena, "--cpus", "--cpus");
    try expectRefused(arena, "--cpus=", "--cpus");
    // Not read: the others of the family stay refused.
    try expectRefused(arena, "--blkio-weight 500", "--blkio-weight");
    try expectRefused(arena, "--cpu-rt-runtime 1", "--cpu-rt-runtime");
}

test "--cpu-shares, --cpuset-*, --pids-limit and --memory-swap as Docker reads them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    const o = try parse(arena, "-c 512 --cpuset-cpus=0-1,3 --cpuset-mems 0 --pids-limit 64 -m 1g --memory-swap 2g", &why);
    try std.testing.expectEqual(@as(?u64, 512), o.cpu_shares);
    try std.testing.expectEqualStrings("0-1,3", o.cpuset_cpus.?);
    try std.testing.expectEqualStrings("0", o.cpuset_mems.?);
    try std.testing.expectEqual(@as(?u64, 64), o.pids_limit);
    try std.testing.expectEqual(@as(?i64, 2 << 30), o.memory_swap);
    // 0 is unset (getCPUResources only reads a non-zero value), and 0 and below unsets the pids
    // limit (`getPidsLimit`): the runner's own limit holds. A negative quota is runc's `max`.
    try std.testing.expectEqual(@as(?u64, null), (try parse(arena, "--cpu-shares 0", &why)).cpu_shares);
    try std.testing.expectEqual(@as(?u64, null), (try parse(arena, "--pids-limit -1", &why)).pids_limit);
    try std.testing.expectEqual(@as(?u64, null), (try parse(arena, "--pids-limit 0", &why)).pids_limit);
    try std.testing.expect((try parse(arena, "--cpu-quota -1", &why)).cpuMax() == null);
    try std.testing.expectEqual(@as(?i64, -1), (try parse(arena, "--memory-swap -1", &why)).memory_swap);
    try std.testing.expectEqual(@as(?i64, -1), (try parse(arena, "-m 1g --memory-swap=-1", &why)).memory_swap);
    // Refused: "invalid CPU shares (%d): value must be a positive integer", a list that
    // `ParseUintList` does not read, a swap limit with no memory limit, or below it.
    try expectRefused(arena, "--cpu-shares -2", "--cpu-shares");
    try expectRefused(arena, "--cpu-shares many", "--cpu-shares");
    try expectRefused(arena, "--cpuset-cpus 3-1", "--cpuset-cpus");
    try expectRefused(arena, "--cpuset-cpus 0,", "--cpuset-cpus");
    try expectRefused(arena, "--cpuset-cpus a", "--cpuset-cpus");
    try expectRefused(arena, "--cpuset-mems 0-", "--cpuset-mems");
    try expectRefused(arena, "--pids-limit 8", "--pids-limit");
    try expectRefused(arena, "--pids-limit x", "--pids-limit");
    try expectRefused(arena, "--memory-swap 1g", "--memory-swap");
    try expectRefused(arena, "-m 1g --memory-swap 512m", "--memory-swap");
    try expectRefused(arena, "-m 1g --memory-swap lots", "--memory-swap");
}

test "--memory-swap as the job's memory.swap.max: Docker's semantics, up to what the runner allows" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    var buf: [24]u8 = undefined;
    const Case = struct { flags: []const u8, allowed: bool, text: []const u8 };
    for ([_]Case{
        .{ .flags = "", .allowed = true, .text = "0" },
        .{ .flags = "--hostname h", .allowed = true, .text = "0" },
        .{ .flags = "-m 1g", .allowed = true, .text = "0" },
        .{ .flags = "-m 1g --memory-swap 1g", .allowed = true, .text = "0" },
        .{ .flags = "-m 1g --memory-swap 0", .allowed = true, .text = "0" },
        .{ .flags = "-m 1g --memory-swap 3g", .allowed = true, .text = "2147483648" },
        .{ .flags = "-m 1g --memory-swap -1", .allowed = true, .text = "max" },
        .{ .flags = "--memory-swap -1", .allowed = true, .text = "max" },
        // The runner does not let jobs swap: 0 whatever the flag says.
        .{ .flags = "-m 1g --memory-swap 3g", .allowed = false, .text = "0" },
        .{ .flags = "-m 1g --memory-swap -1", .allowed = false, .text = "0" },
    }) |c| {
        const o = try parse(arena, c.flags, &why);
        try std.testing.expectEqualStrings(c.text, o.swapMax(c.allowed).text(&buf));
    }
}

test "no swap unless asked: a job with no options at all, or none about swap, gets 0" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0", (Options{}).swapMax(true).text(&buf));
    try std.testing.expect((Options{}).swapMax(true) == .none);
    try std.testing.expect((Options{ .memory = 1 << 30 }).swapMax(true) == .none);
}

test "a --cpus or --cpu-quota above the kernel's maximum, and cpuset lists on big machines" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    try expectRefused(arena, "--cpus 1e9", "--cpus");
    try expectRefused(arena, "--cpu-quota 17592186044416", "--cpu-quota");
    try std.testing.expectEqual(@as(u64, 17592186044415), (try parse(arena, "--cpu-quota 17592186044415", &why)).cpuMax().?.quota);
    // A machine with more than 8192 CPUs: such a list is valid, one past the bound is refused.
    try std.testing.expectEqualStrings("0-9000,16000", (try parse(arena, "--cpuset-cpus 0-9000,16000", &why)).cpuset_cpus.?);
    try expectRefused(arena, "--cpuset-cpus 0-2000000", "--cpuset-cpus");
}

test "options refused, never ignored: what the sandbox does not carry out" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_][]const u8{
        "--blkio-weight", "--memory-reservation",  "--privileged",    "--cap-add",   "--device",
        "--security-opt", "--cap-drop",            "--ulimit",        "--network",   "--net",
        "--uts",          "--oom-score-adj",       "--tty",           "-t",          "-i",
        "--volume",       "-v",                    "--publish",       "-p",          "--entrypoint",
        "--name",         "--env-file",            "--label",         "--group-add", "--pid",
        "--ipc",          "--blkio-weight-device", "--platform",      "--read-only", "--dns",
        "--sysctl",       "--oom-kill-disable",    "--mount",         "--pull",      "--userns",
        "--cgroupns",     "--cgroup-parent",       "--cpu-rt-period", "--restart",   "--runtime",
    }) |flag| {
        // With a value and without, and among honoured flags: the flag is what is named.
        try expectRefused(arena, try std.fmt.allocPrint(arena, "{s} 1", .{flag}), flag);
        try expectRefused(arena, try std.fmt.allocPrint(arena, "--env A=1 {s}", .{flag}), flag);
        try expectRefused(arena, try std.fmt.allocPrint(arena, "{s}=1", .{flag}), flag);
    }
    // Of the host's devices, only /dev/kvm and NVIDIA GPUs for compute can be asked for
    // (`devices.zig`).
    for ([_][]const u8{ "--gpus", "--gpus 0", "--gpus=GPU-1", "--gpus all,capabilities=display" }) |text|
        try expectRefused(arena, text, "--gpus");
    try expectRefused(arena, "--device /dev/kvm --device /dev/sda", "--device");
    // One refused flag among honoured ones refuses the lot.
    try expectRefused(arena, "--user 1001 --blkio-weight 1 --env A=1", "--blkio-weight");
    // Not an option at all.
    try expectRefused(arena, "--user 1001 stray", "stray");
    // A bare `-e NAME` would copy the runner's variable.
    try expectRefused(arena, "-e SECRET", "-e");
    try expectRefused(arena, "--env =x", "--env");
    // Missing or empty values, and values Docker itself would refuse.
    try expectRefused(arena, "--user", "--user");
    try expectRefused(arena, "--user \"\"", "--user");
    try expectRefused(arena, "--user a:b:c", "--user");
    try expectRefused(arena, "--user :1", "--user");
    try expectRefused(arena, "--env", "--env");
    try expectRefused(arena, "--health-interval soon", "--health-interval");
    try expectRefused(arena, "--health-interval 5", "--health-interval");
    try expectRefused(arena, "--health-retries many", "--health-retries");
}

test "a service's options: what its own sandbox carries out, read by the job container's parser" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    const svc: Subject = .{ .service = "db" };
    // The health checks of nearly every Postgres and Redis service, and the rest carried out.
    const o = try parseFor(arena, "--health-cmd \"pg_isready -U postgres\" --health-interval 10s " ++
        "--health-timeout 5s --health-retries 5 --health-start-period=2s -e A=1 --env HOME=/srv " ++
        "-u 999:999 -w /var/lib/postgresql --entrypoint docker-entrypoint.sh -h db-host " ++
        "--shm-size 256m --tmpfs /var/lib/postgresql/data:size=64m --init --name pg -l team=ci", &why, svc);
    try std.testing.expectEqual(@as(usize, 2), o.env.len);
    // A service's HOME is its own: GitHub's runner sets none over it.
    try std.testing.expectEqualStrings("HOME", o.env[1].name);
    try std.testing.expectEqualStrings("999:999", o.user.?);
    try std.testing.expectEqualStrings("/var/lib/postgresql", o.workdir.?);
    try std.testing.expectEqualStrings("docker-entrypoint.sh", o.entrypoint.?);
    try std.testing.expectEqualStrings("db-host", o.hostname.?);
    try std.testing.expectEqual(@as(?u64, 256 << 20), o.shm_size);
    try std.testing.expectEqualStrings("/var/lib/postgresql/data", o.tmpfs[0].target);
    // `--health-*` (5), `--init`, `--name` and `--label`: understood, nothing more to carry out here.
    try std.testing.expectEqual(@as(u32, 8), o.no_effect);

    // What would be the job's, refused by name, in a service's words.
    for ([_][]const u8{
        "--add-host db:10.0.0.1",
        "--memory 1g",
        "-m 1g",
        "--cpus 1",
        "--cpu-quota 50000",
        "--cpu-shares 2",
        "--cpuset-cpus 0",
        "--pids-limit 100",
        "--memory-swap -1",
        "--privileged",
        "--device /dev/kvm",
        "--gpus all",
        "--network host",
        "--network-alias db",
        "--restart always",
        "--ulimit nofile=1024",
        "--mount type=tmpfs,dst=/x",
        "-p 5432:5432",
        "-w relative",
        "--health-interval soon",
    }) |text| {
        try std.testing.expectError(error.Refused, parseFor(arena, text, &why, svc));
        if (!std.mem.startsWith(u8, why, "the service `db`'s option `")) {
            std.debug.print("{s}: {s}\n", .{ text, why });
            return error.TestUnexpectedResult;
        }
    }
    _ = parseFor(arena, "--cpus 1", &why, svc) catch {};
    try std.testing.expectEqualStrings("the service `db`'s option `--cpus` is not carried out for a " ++
        "service natively: a job's services share one cgroup, under the job's limits", why);
    // A job container's words, and what only a service has, as before.
    for ([_][]const u8{ "--entrypoint sh", "--name x", "--label a=b", "-l a=b", "--security-opt no-new-privileges" }) |text| {
        try std.testing.expectError(error.Refused, parse(arena, text, &why));
        try std.testing.expect(std.mem.startsWith(u8, why, "the job container's option `"));
        try std.testing.expect(std.mem.endsWith(u8, why, "is not carried out natively"));
    }
    const job_o = try parse(arena, "-w relative -e HOME=/x", &why);
    try std.testing.expectEqual(null, job_o.workdir);
    try std.testing.expectEqual(@as(usize, 0), job_o.env.len);
}

test "a service's --security-opt: no-new-privileges as moby reads it, any other refused by name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    const svc: Subject = .{ .service = "db" };
    // Not given: null, so the service goes without the flag (Docker's default).
    try std.testing.expectEqual(null, (try parseFor(arena, "-e A=1", &why, svc)).no_new_privs);
    for ([_]struct { []const u8, bool }{
        .{ "--security-opt no-new-privileges", true },
        .{ "--security-opt=no-new-privileges", true },
        .{ "--security-opt no-new-privileges:true", true },
        .{ "--security-opt no-new-privileges=1", true },
        .{ "--security-opt no-new-privileges:false", false },
        .{ "--security-opt no-new-privileges=False", false },
        // The last one wins, as in moby's loop.
        .{ "--security-opt no-new-privileges --security-opt no-new-privileges:false", false },
    }) |case| {
        const o = try parseFor(arena, case[0], &why, svc);
        try std.testing.expectEqual(@as(?bool, case[1]), o.no_new_privs);
    }
    for ([_][]const u8{
        "--security-opt seccomp=unconfined",
        "--security-opt apparmor=unconfined",
        "--security-opt label=disable",
        "--security-opt no-new-privileges:maybe",
        "--security-opt no-new-privileges:",
        "--security-opt no-new-privilegesx",
        "--security-opt systempaths=unconfined",
    }) |text| {
        try std.testing.expectError(error.Refused, parseFor(arena, text, &why, svc));
        try std.testing.expect(std.mem.startsWith(u8, why, "the service `db`'s option `--security-opt"));
        try std.testing.expect(std.mem.indexOf(u8, why, "only `no-new-privileges`") != null);
    }
}

test "a service's volumes: an anonymous one is its own directory, a named one or the host's refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    try serviceVolume(arena, "db", "/var/lib/postgresql/data", &why);
    const cases = [_]struct { raw: []const u8, says: []const u8 }{
        .{ .raw = "pgdata:/var/lib/postgresql/data", .says = "is a named volume" },
        .{ .raw = "/srv/data:/data:ro", .says = "is a path of the host" },
        .{ .raw = "/data:ro", .says = "read-only" },
        .{ .raw = "vol:/proc", .says = "mounts" },
        .{ .raw = "data", .says = "absolute" },
    };
    for (cases) |c| {
        try std.testing.expectError(error.Refused, serviceVolume(arena, "db", c.raw, &why));
        const head = try std.fmt.allocPrint(arena, "the service `db`'s volume `{s}` ", .{c.raw});
        if (!std.mem.startsWith(u8, why, head) or std.mem.indexOf(u8, why, c.says) == null) {
            std.debug.print("{s}: {s}\n", .{ c.raw, why });
            return error.TestUnexpectedResult;
        }
    }
    // A job container's are worded as before.
    try std.testing.expectError(error.Refused, parseVolume(arena, "/data:ro", &why));
    try std.testing.expect(std.mem.startsWith(u8, why, "a job container's volume `/data:ro` "));
}

test "serviceUnsupported: literal options and volumes decided before the job, expressions when it starts" {
    var svc: job_mod.Service = .{ .name = "redis", .image = .{ .lit = "redis:7" } };
    svc.options = .{ .lit = "--health-cmd \"redis-cli ping\" --health-interval 10s" };
    svc.volumes = &.{.{ .lit = "/data" }};
    try std.testing.expect(serviceUnsupported(svc) == null);
    svc.options = .{ .lit = "--health-cmd \"redis-cli ping\" --memory 1g" };
    try std.testing.expect(std.mem.indexOf(u8, serviceUnsupported(svc).?, "the service `redis`'s option `--memory`") != null);
    svc.options = .{ .expr = "format('--memory {0}', matrix.mem)" };
    try std.testing.expect(serviceUnsupported(svc) == null);
    svc.volumes = &.{.{ .lit = "cache:/data" }};
    try std.testing.expect(std.mem.indexOf(u8, serviceUnsupported(svc).?, "the service `redis`'s volume `cache:/data` is a named volume") != null);
    svc.volumes = &.{.{ .expr = "matrix.volume" }};
    try std.testing.expect(serviceUnsupported(svc) == null);
    // A whole list by one expression is not read when a service starts: refused by name.
    svc.volumes_expr = "fromJSON(inputs.vols)";
    try std.testing.expect(std.mem.indexOf(u8, serviceUnsupported(svc).?, "`volumes:` given by one expression") != null);
    svc.volumes_expr = null;
    svc.ports_expr = "fromJSON(inputs.ports)";
    try std.testing.expect(std.mem.indexOf(u8, serviceUnsupported(svc).?, "`ports:` given by one expression") != null);
}

test "unsupported: ports and volumes fall back, options by what they hold" {
    const base: job_mod.Service = .{ .name = "", .image = .{ .lit = "node:22" } };
    try std.testing.expect(unsupported(base, false) == null);

    var jc = base;
    jc.options = .{ .lit = "--user 1001 -e A=1 --workdir /x --health-cmd true" };
    try std.testing.expect(unsupported(jc, false) == null);
    // The default image's user is the runner's choice, not the container's.
    try std.testing.expect(unsupported(jc, true) != null);
    jc.options = .{ .lit = "-e A=1" };
    try std.testing.expect(unsupported(jc, true) == null);

    jc.options = .{ .lit = "--hostname h --add-host a:10.0.0.1 --shm-size 1g --tmpfs /x --init" };
    try std.testing.expect(unsupported(jc, false) == null);
    // A tmpfs over, or under, a volume would hide it: not native.
    jc.volumes = &.{.{ .lit = "/x/data" }};
    try std.testing.expect(std.mem.indexOf(u8, unsupported(jc, false).?, "--tmpfs") != null);
    jc.volumes = &.{.{ .lit = "/y" }};
    try std.testing.expect(unsupported(jc, false) == null);
    jc.volumes = &.{};

    // The sandbox's own powers are not for a workflow to ask for: each is refused by name.
    for ([_][]const u8{
        "--privileged",   "--cap-add SYS_ADMIN", "--security-opt seccomp=unconfined", "--device /dev/fuse",
        "--network host", "--net=host",          "--pid=host",                        "--ipc host",
        "--userns host",  "--blkio-weight 2",
    }) |flag| {
        jc.options = .{ .lit = flag };
        const why = unsupported(jc, false).?;
        const name = flag[0 .. std.mem.indexOfAny(u8, flag, " =") orelse flag.len];
        try std.testing.expect(std.mem.indexOf(u8, why, name) != null);
    }
    jc.options = .{ .lit = "--privileged" };
    try std.testing.expect(std.mem.indexOf(u8, unsupported(jc, false).?, "--privileged") != null);
    // An expression is decided when the job starts, by this again on what it gave.
    jc.options = .{ .expr = "matrix.options" };
    try std.testing.expect(unsupported(jc, false) == null);
    try std.testing.expect(!evaluated(jc));

    // Ports Docker publishes are native (`publish.zig` decides at the job's start what the
    // operator allows); the forms that are not are refused, and the reason names the entry.
    jc = base;
    for ([_][]const u8{ "8080:80", "80", "127.0.0.1:8080:80/tcp", "0.0.0.0::53/udp" }) |p| {
        jc.ports = &.{.{ .lit = p }};
        try std.testing.expect(unsupported(jc, false) == null);
    }
    for ([_][]const u8{ "8000-8010:8000-8010", "[::1]:8080:80", "80/sctp" }) |p| {
        jc.ports = &.{.{ .lit = p }};
        const why = unsupported(jc, false).?;
        try std.testing.expect(std.mem.indexOf(u8, why, p) != null);
    }
    jc.ports = &.{ .{ .lit = "8000-8010:8000-8010" }, .{ .expr = "matrix.ports" } };
    try std.testing.expect(unsupported(jc, false) == null);
    try std.testing.expect(!evaluated(jc));
    jc.ports = &.{};
    jc.ports_expr = "fromJSON(inputs.ports)";
    try std.testing.expect(unsupported(jc, false) == null);
    try std.testing.expect(!evaluated(jc));
    // Never published unevaluated.
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, ports(std.testing.allocator, &.{.{ .expr = "matrix.ports" }}, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "not evaluated") != null);
}

test "ports read as docker create -p reads them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    const Case = struct { raw: []const u8, want: Port };
    for ([_]Case{
        .{ .raw = "80", .want = .{ .container = 80 } },
        .{ .raw = "8080:80", .want = .{ .host = 8080, .container = 80 } },
        .{ .raw = "127.0.0.1:8080:80/tcp", .want = .{ .address = .{ 127, 0, 0, 1 }, .host = 8080, .container = 80 } },
        .{ .raw = "0.0.0.0::53/UDP", .want = .{ .address = .{ 0, 0, 0, 0 }, .container = 53, .udp = true } },
        .{ .raw = "5353:53/udp", .want = .{ .host = 5353, .container = 53, .udp = true } },
        .{ .raw = " 9000 ", .want = .{ .container = 9000 } },
    }) |c| {
        const p = try parsePort(arena, c.raw, &why);
        try std.testing.expectEqual(c.want.host, p.host);
        try std.testing.expectEqual(c.want.container, p.container);
        try std.testing.expectEqual(c.want.udp, p.udp);
        try std.testing.expectEqual(c.want.address == null, p.address == null);
        if (p.address) |ad| try std.testing.expectEqualSlices(u8, &c.want.address.?, &ad);
    }
    for ([_][2][]const u8{
        .{ "8000-8010:8000-8010", "range" },
        .{ "[::1]:8080:80", "IPv6" },
        .{ "80/sctp", "TCP or UDP" },
        .{ "0", "container port" },
        .{ "8080:70000", "container port" },
        .{ "x:80", "host port" },
        .{ "localhost:8080:80", "IPv4" },
        .{ "1.2.3:8080:80", "IPv4" },
        .{ "1:2:3:4", "[ip:][hostPort:]containerPort" },
        .{ "", "container port" },
    }) |c| {
        why = "";
        try std.testing.expectError(error.Refused, parsePort(arena, c[0], &why));
        if (std.mem.indexOf(u8, why, c[1]) == null) {
            std.debug.print("{s} refused as: {s}\n", .{ c[0], why });
            return error.TestUnexpectedResult;
        }
    }
    // One host port twice: Docker's second bind would fail. Another address or protocol is
    // another socket, and kernel-picked ports never clash.
    const twice = [_]job_mod.Template{ .{ .lit = "8080:80" }, .{ .lit = "8080:81" } };
    try std.testing.expectError(error.Refused, ports(arena, &twice, &why));
    try std.testing.expect(std.mem.indexOf(u8, why, "earlier entry") != null);
    const apart = [_]job_mod.Template{ .{ .lit = "8080:80" }, .{ .lit = "8080:80/udp" }, .{ .lit = "127.0.0.2:8080:80" }, .{ .lit = "80" }, .{ .lit = "80" } };
    try std.testing.expectEqual(@as(usize, 5), (try ports(arena, &apart, &why)).len);
}

fn expectVolume(arena: Allocator, raw: []const u8, name: ?[]const u8, target: []const u8) !void {
    var why: []const u8 = "";
    const v = parseVolume(arena, raw, &why) catch |e| {
        std.debug.print("{s} is refused ({s}): {s}\n", .{ raw, @errorName(e), why });
        return e;
    };
    try std.testing.expectEqualStrings(target, v.target);
    if (name) |n| try std.testing.expectEqualStrings(n, v.name.?) else try std.testing.expect(v.name == null);
}

fn expectVolumeRefused(arena: Allocator, raw: []const u8, mentions: []const u8) !void {
    var why: []const u8 = "";
    if (parseVolume(arena, raw, &why)) |v| {
        std.debug.print("{s} is carried out as {?s}:{s}\n", .{ raw, v.name, v.target });
        return error.TestUnexpectedResult;
    } else |e| try std.testing.expectEqual(error.Refused, e);
    if (std.mem.indexOf(u8, why, mentions) == null or std.mem.indexOf(u8, why, raw) == null) {
        std.debug.print("{s} is refused as: {s}\n", .{ raw, why });
        return error.TestUnexpectedResult;
    }
}

test "volumes carried out: an anonymous, a named or a host path's volume, read as GitHub's runner reads it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // `ParseVolumeString`: `target`, `source:target`, `source:target:mode`; only `ro` is a mode.
    try expectVolume(arena, "/data", null, "/data");
    try expectVolume(arena, "cache:/cache", "cache", "/cache");
    try expectVolume(arena, "my_vol-1.x:/var/lib/data:rw", "my_vol-1.x", "/var/lib/data");
    // `z` and the like are not read by the runner: not passed on.
    try expectVolume(arena, "cache:/cache:z", "cache", "/cache");
    // A named volume can be read-only, in either spelling: a read-only bind of it.
    var why: []const u8 = "";
    for ([_][]const u8{ "cache:/cache:ro", "cache:/cache:RO" }) |raw|
        try std.testing.expect((try parseVolume(arena, raw, &why)).read_only);
    try std.testing.expect(!(try parseVolume(arena, "cache:/cache:rw", &why)).read_only);
    try std.testing.expect(!(try parseVolume(arena, "cache:/cache", &why)).read_only);
    // Docker cleans the target.
    try expectVolume(arena, "/a//b/./c/", null, "/a/b/c");
    try expectVolume(arena, "v2:/opt//x", "v2", "/opt/x");
    // A host path, read-only or not: read here, decided against the operator's list when the
    // job starts (`host_paths.zig`).
    const h = try parseVolume(arena, "/srv/data:/data", &why);
    try std.testing.expectEqualStrings("/srv/data", h.host.?);
    try std.testing.expect(h.name == null and !h.read_only);
    try std.testing.expectEqualStrings("/data", h.target);
    for ([_][]const u8{ "/srv:/srv:ro", "/srv:/srv:RO" }) |raw|
        try std.testing.expect((try parseVolume(arena, raw, &why)).read_only);
    try std.testing.expectEqualStrings("/", (try parseVolume(arena, "/:/host:rw", &why)).host.?);
}

test "volumes refused, never ignored: the runner's mounts, anonymous read-only, and targets that are not plain" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // The Docker socket's target is the runner's own (its source is decided with the host paths).
    try expectVolumeRefused(arena, "/var/run/docker.sock:/var/run/docker.sock", "runner mounts");
    // An anonymous read-only volume would need a mount of its own, in either spelling.
    try expectVolumeRefused(arena, "/data:ro", "read-only");
    try expectVolumeRefused(arena, "/data:RO", "read-only");
    // What Docker itself refuses: a relative or `..` target, a bad name, extra parts, empty parts.
    try expectVolumeRefused(arena, "cache:data", "absolute");
    try expectVolumeRefused(arena, "cache:/a/../b", "absolute");
    try expectVolumeRefused(arena, "data", "absolute");
    try expectVolumeRefused(arena, "./rel:/x", "volume name");
    try expectVolumeRefused(arena, "a:/x", "volume name");
    try expectVolumeRefused(arena, "my vol:/x", "volume name");
    try expectVolumeRefused(arena, "-v:/x", "volume name");
    try expectVolumeRefused(arena, "a:/b:c:d", "more than three");
    try expectVolumeRefused(arena, "cache:", "empty part");
    try expectVolumeRefused(arena, ":/x", "empty part");
    try expectVolumeRefused(arena, "", "empty part");
    // The root, the sandbox's own mounts and the runner's own.
    try expectVolumeRefused(arena, "v1:/", "root");
    try expectVolumeRefused(arena, "/", "root");
    for ([_][]const u8{ "/proc", "/proc/1", "/sys/fs", "/dev", "/dev/shm", "/__w", "/__t", "/__e", "/github/home", "/github/workflow", "/var/run/docker.sock" }) |t| {
        const raw = try std.fmt.allocPrint(arena, "vol:{s}", .{t});
        try expectVolumeRefused(arena, raw, "mounts");
    }
    // Below the runner's directories is a directory like any other.
    try expectVolume(arena, "/__w/data", null, "/__w/data");
    try expectVolume(arena, "/devices", null, "/devices");
}

test "unsupported: a list of volumes is carried out whole, or the job falls back" {
    const base: job_mod.Service = .{ .name = "", .image = .{ .lit = "node:22" } };
    var jc = base;
    jc.volumes = &.{ .{ .lit = "/data" }, .{ .lit = "cache:/cache" }, .{ .lit = "other:/other:ro" } };
    try std.testing.expect(unsupported(jc, false) == null);
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var why: []const u8 = "";
    const v = try volumes(a.allocator(), jc.volumes, &why);
    try std.testing.expectEqual(@as(usize, 2), v.named);
    try std.testing.expectEqual(@as(usize, 3), v.targets.len);
    try std.testing.expectEqualStrings("/other", v.targets[2]);
    try std.testing.expectEqual(@as(usize, 3), v.list.len);
    try std.testing.expectEqualStrings("other", v.list[2].name.?);
    try std.testing.expect(v.list[2].read_only and !v.list[1].read_only);
    try std.testing.expect(v.list[0].name == null);

    // A host path stays native: the job decides it, and fails if the operator does not allow it.
    jc.volumes = &.{ .{ .lit = "/data" }, .{ .lit = "/srv:/srv:ro" } };
    try std.testing.expect(unsupported(jc, false) == null);
    const hv = try volumes(a.allocator(), jc.volumes, &why);
    try std.testing.expectEqualStrings("/srv", hv.list[1].host.?);
    // One that is not carried out refuses the whole list, and the reason names it.
    jc.volumes = &.{ .{ .lit = "/data" }, .{ .lit = "/other:ro" } };
    const ro = unsupported(jc, false).?;
    try std.testing.expect(std.mem.indexOf(u8, ro, "`/other:ro`") != null);
    // An expression is decided when the job starts, the whole list with what it gave; until
    // then none of it is mounted.
    jc.volumes = &.{ .{ .lit = "/var/run/docker.sock:/var/run/docker.sock" }, .{ .expr = "matrix.volume" } };
    try std.testing.expect(unsupported(jc, false) == null);
    try std.testing.expect(!evaluated(jc));
    try std.testing.expectError(error.Refused, volumes(a.allocator(), jc.volumes, &why));
    jc.volumes = &.{};
    jc.volumes_expr = "fromJSON(inputs.vols)";
    jc.options = .{ .lit = "--tmpfs /x" };
    try std.testing.expect(unsupported(jc, false) == null);
    jc.volumes_expr = null;
    jc.options = null;
    try std.testing.expect(evaluated(jc));
    // Two volumes at one path, and one name at two paths.
    jc.volumes = &.{ .{ .lit = "a1:/x" }, .{ .lit = "b1:/x" } };
    try std.testing.expect(std.mem.indexOf(u8, unsupported(jc, false).?, "earlier volume") != null);
    jc.volumes = &.{ .{ .lit = "/x/" }, .{ .lit = "/x" } };
    try std.testing.expect(std.mem.indexOf(u8, unsupported(jc, false).?, "earlier volume") != null);
    jc.volumes = &.{ .{ .lit = "a1:/x" }, .{ .lit = "a1:/y" } };
    try std.testing.expect(std.mem.indexOf(u8, unsupported(jc, false).?, "two paths") != null);

    // A named volume a service lists too is the service's refusal (`serviceVolume`), not the
    // job container's.
    jc.volumes = &.{.{ .lit = "cache:/cache" }};
    try std.testing.expect(unsupported(jc, false) == null);
}

test "tmpfs refused where it would hide what the runner mounts or puts in place, above or below" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_][]const u8{
        "/github",              "/github/home",          "/github/home/x",
        "/github/workflow",     "/github/file_commands", "/github/file_commands/x",
        "/github/workspace",    "/github/workspace/src", "/__w",
        "/__w/_temp",           "/__t",                  "/__e",
        "/etc",                 "/etc/hosts",            "/etc/resolv.conf",
        "/etc/hostname",        "/var",                  "/var/run",
        "/var/run/docker.sock", "/proc/x",               "/dev/shm",
    }) |p| try expectRefused(arena, try std.fmt.allocPrint(arena, "--tmpfs {s}", .{p}), "--tmpfs");
    // Beside them is fine, and so is a path that only shares a prefix.
    for ([_][]const u8{ "/etc/ssl", "/github2", "/__work", "/run", "/var/tmp", "/etcetera" }) |p| {
        var why: []const u8 = "";
        const o = try parse(arena, try std.fmt.allocPrint(arena, "--tmpfs {s}", .{p}), &why);
        try std.testing.expectEqualStrings(p, o.tmpfs[0].target);
    }
    // What the sandbox asks about the mount point it found after the image's links.
    try std.testing.expect(tmpfsHides("/etc") != null);
    try std.testing.expect(tmpfsHides("/github/workspace") != null);
    try std.testing.expect(tmpfsHides("/scratch") == null);
}

test "unsupported: a tmpfs that cannot be checked against the volumes is not native" {
    // Eight KiB of scratch: `parse` takes its part of it, and `volumes` must fit in the rest.
    // A long enough list of tmpfs leaves it too little, and the answer is a refusal, not "native".
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(std.testing.allocator);
    var i: usize = 0;
    var found = false;
    // Find a count of tmpfs that `parse` reads and `volumes` then cannot be given room for.
    while (i < 400 and !found) : (i += 1) {
        text.clearRetainingCapacity();
        for (0..i) |n| try text.print(std.testing.allocator, "--tmpfs /t{d:0>40} ", .{n});
        var jc: job_mod.Service = .{ .name = "", .image = .{ .lit = "node:22" } };
        jc.options = .{ .lit = text.items };
        jc.volumes = &.{.{ .lit = "/data" }};
        const why = unsupported(jc, false) orelse continue;
        if (std.mem.indexOf(u8, why, "could not be checked") != null) found = true;
    }
    try std.testing.expect(found);
}

test "without a job cgroup: an unsized tmpfs is refused, and sizes are capped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var why: []const u8 = "";
    const sized = try parse(arena, "--tmpfs /a:size=64m --shm-size 128m", &why);
    try std.testing.expect(withoutCgroup(sized) == null);
    try std.testing.expect(withoutCgroup(try parse(arena, "--hostname h", &why)) == null);
    const unsized = try parse(arena, "--tmpfs /a", &why);
    try std.testing.expect(std.mem.indexOf(u8, withoutCgroup(unsized).?, "size=") != null);
    const big_shm = try parse(arena, "--shm-size 2g", &why);
    try std.testing.expect(std.mem.indexOf(u8, withoutCgroup(big_shm).?, "1 GiB") != null);
    const big_sum = try parse(arena, "--tmpfs /a:size=600m --tmpfs /b:size=600m", &why);
    try std.testing.expect(withoutCgroup(big_sum) != null);
    const edge = try parse(arena, "--tmpfs /a:size=512m --shm-size 512m", &why);
    try std.testing.expect(withoutCgroup(edge) == null);
}

test "allocation failures: a container's options, ports and volumes" {
    const af = @import("../testing/alloc_failures.zig");
    // A refusal says why in the arena, and when that allocation fails the answer is out of memory,
    // not `Refused` (which would refuse the job over a lack of memory). So a refused input
    // is `Refused` in every run that is not failed, and `checkOne` fails any run where an allocation
    // failed and the answer was still `Refused` or a result.
    const S = struct {
        /// The options as read, `Refused` as it is without a failure, or out of memory (never `Refused` in its place).
        fn options(a: Allocator, text: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            var why: []const u8 = "";
            _ = parse(arena.allocator(), text, &why) catch |e| if (e == error.Refused) return else return e;
        }
        fn port(a: Allocator, text: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            var why: []const u8 = "";
            _ = parsePort(arena.allocator(), text, &why) catch |e| if (e == error.Refused) return else return e;
        }
        fn volume(a: Allocator, text: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            var why: []const u8 = "";
            _ = parseVolume(arena.allocator(), text, &why) catch |e| if (e == error.Refused) return else return e;
        }
    };
    for ([_][]const u8{
        "--env A=1 -e B=2 --env=C=3 -eD=4 -e E=\"two words\" --user 1001:50 --hostname h --add-host a:10.0.0.1 --shm-size 64m",
        "--tmpfs /run:size=10m,mode=1777 --memory 512m --init --health-cmd 'true'",
        "-e HOME=/x --workdir /w --privileged",
        "--env",
        "-e A='unterminated",
    }) |text| try af.checkOne(S.options, .{text});
    for ([_][]const u8{ "80", "127.0.0.1:8080:80/tcp", "0.0.0.0::53/UDP", "99999:1", "a:b:c:d" }) |text|
        try af.checkOne(S.port, .{text});
    for ([_][]const u8{ "/data", "cache:/cache:ro", "/srv/data:/data", "v:/a//b/./c/", "x:/y:bogus:z", "" }) |text|
        try af.checkOne(S.volume, .{text});
}

test "a volume at the runner's docker.sock is refused, unless the job gives its own API up for it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.Refused, parseVolume(a.allocator(), "/var/run/docker.sock:/var/run/docker.sock", &why));
    const v = try parseVolumeWith(a.allocator(), "/var/run/docker.sock:/var/run/docker.sock", &why, true);
    try std.testing.expectEqualStrings("/var/run/docker.sock", v.target);
    // Nothing else the runner mounts is let through by it.
    try std.testing.expectError(error.Refused, parseVolumeWith(a.allocator(), "x:/__w", &why, true));
}
