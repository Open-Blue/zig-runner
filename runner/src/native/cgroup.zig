//! A cgroup v2 per native job (docs/native-backend.md, P4): `memory.max` and `pids.max` hold a
//! runaway job inside its own limits, so a memory hog is OOM-killed in its own cgroup and a fork
//! bomb stops at its own process limit, without touching its neighbours; `memory.current` and
//! `memory.stat` give the memory gate (`admission.zig`) the job's own working set, where one
//! cgroup for every job would charge each for all of them; and `memory.high`, from
//! what the gate reserves for the job (`Job.setHigh`), slows a job that outgrows that before it
//! takes its neighbours' memory, below `memory.max`, which kills. That needs swap: with none,
//! there is nothing to reclaim its memory into, and it stops dead (`canSwap`).
//!
//! Each step's helper joins the job's cgroup before it does anything else (`sandbox.zig`), so
//! every process of the step is born in it; the runner never is. Between steps the cgroup is
//! empty and kept: its peak and events are the job's, across its steps. The steps run in a
//! `steps` child with `memory.oom.group`, so an OOM kill takes all of them and not one process
//! (#378); services and the ports' relay run in a `services` child without it (`Job.split`).
//! Limits, usage and events are the job's cgroup's, which counts its children.
//!
//! All jobs together are bounded on their parent (`Limits`, `Job.make`): a job's own limit cannot
//! stop two jobs at once from taking the machine. Page cache counts towards these limits and is
//! reclaimed at them, and swap is off below the parent, so a job past its memory is killed in its
//! own tree instead of taking the machine into swap (#367). The parent is always the runner's own
//! cgroup, never one an operator configured (`resolve`), and its limits are not changed under
//! running jobs (`limitAll`).
//!
//! Where the jobs' cgroups go (`parent`, `RUNNER_NATIVE_CGROUP`):
//! - On a root runner, by default, a tree of the runner's own at `/sys/fs/cgroup/zig-runner`, as
//!   Docker's cgroupfs driver makes `/sys/fs/cgroup/docker`. It is the host's, like the slots'
//!   locks: every runner on a host makes its jobs' cgroups there, each named by its job's
//!   directory (random, so never two alike), and only the runner that holds a job's lock removes
//!   its cgroup (`Backend.sweep`). A root runner at the root of a cgroup namespace (a container's)
//!   cannot make it, as that root holds processes, and takes `self` instead (`resolve`).
//! - `self`: the runner's own cgroup, delegated to it (systemd's `Delegate=yes`, or
//!   `systemd-run --user --scope -p Delegate=yes` for a rootless runner). The runner moves its
//!   own processes into a leaf (`runner`) and makes the jobs' cgroups under `jobs`, as systemd's
//!   delegation rules ask: a cgroup that gives its children controllers holds no process itself.
//!   In a container with a cgroup namespace of its own, the container's root is its cgroup, and
//!   `self` works there too.
//! - A path under /sys/fs/cgroup: that cgroup, made if missing, with the jobs under a `jobs` child
//!   of it. The path is the operator's, and any limit on it (a slice's `MemoryMax=`) is theirs: the
//!   runner writes none there, and theirs holds over everything under it.
//! - `none`: no cgroup, on the operator's word: the job runs unbounded, and "Set up job" says so
//!   plainly. Nothing else runs a job without limits: a rootless runner without `self`, or a
//!   parent that cannot be made, fails it in "Set up job", saying why (`Backend.jobCgroup`).

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const linux = std.os.linux;
const admission = @import("../admission.zig");
const priority = @import("../priority.zig");
const memory_stall = @import("memory_stall.zig");

const Allocator = std.mem.Allocator;

/// Where the cgroup v2 hierarchy is mounted.
pub const mount_point = "/sys/fs/cgroup";
/// The jobs' tree on a root runner when `RUNNER_NATIVE_CGROUP` names none.
pub const default_parent = mount_point ++ "/zig-runner";
/// `pids.max` by default: well above what a build's processes and threads reach (`zig build
/// test` on 16 cores runs about 100, a browser test suite a few hundred), and far below what lets
/// a fork bomb take a machine. Every thread counts.
pub const default_pids_max: u32 = 8192;
/// How many jobs' `pids.max` all jobs together may hold (`Limits.pids_total`): a pool's jobs reach
/// a few hundred each, and this keeps four fork bombs at once short of a machine's `threads-max`
/// (about 60 000 on 8 GB).
pub const pids_total_jobs = 4;
/// The most `pids.max` takes (`PID_MAX_LIMIT` on 64 bits): more would be refused, and the job with
/// it.
const pids_limit: u32 = 4 << 20;
/// What the machine keeps from native jobs, at the least and at the most (`totalOf`).
const reserve_min: u64 = 2 << 30;
const reserve_max: u64 = 12 << 30;
/// The machine's memory when /proc/meminfo cannot be read: a bound that is too small fails a large
/// job and says so; none takes the machine down.
const assumed_memory: u64 = 4 << 30;

/// What the runner configures.
pub const Config = struct {
    /// `RUNNER_NATIVE_CGROUP`: "" (the default above), "self", "none", or a cgroup's path.
    parent: []const u8 = "",
    /// `RUNNER_NATIVE_MEMORY_MAX_MB`: each job's `memory.max`; null for all jobs' together, 0 for
    /// no limit.
    memory_max_mb: ?u32 = null,
    /// `RUNNER_NATIVE_MEMORY_TOTAL_MB`: all jobs' under the parent together; null for what
    /// `totalOf` leaves, 0 for no limit.
    memory_total_mb: ?u32 = null,
    /// `RUNNER_NATIVE_SWAP`: whether jobs may ask for swap (`memory.swap.max` on the parent). A job's
    /// own is 0 unless its `--memory-swap` asks.
    swap: bool = false,
    /// `RUNNER_NATIVE_PIDS_MAX`: each job's `pids.max`, and `pids_total_jobs` times it for all
    /// jobs together; 0 for no limit.
    pids_max: u32 = default_pids_max,
    /// `RUNNER_NATIVE_MEMORY_STALL_SECS` (in ms, so a test can take less) and `_PCT`: how long
    /// and how much of the time a job may stall at its memory limit before its step is stopped
    /// (`memory_stall.zig`); 0 ms never stops one.
    memory_stall_ms: u64 = @as(u64, memory_stall.default_secs) * 1000,
    memory_stall_pct: u8 = memory_stall.default_pct,
};

/// The limits of a job and of all jobs under its parent, as written: null is `max`.
pub const Limits = struct {
    memory_max: ?u64,
    pids_max: ?u32,
    memory_total: ?u64 = null,
    pids_total: ?u32 = null,
    swap: bool = false,

    /// From the configuration and, for the defaults, the memory jobs under `parent_dir` can have
    /// (`memoryUnder`): null when there is no parent to look above.
    pub fn of(io: std.Io, cfg: Config, parent_dir: ?[]const u8) Limits {
        return compute(cfg, memoryUnder(io, mount_point, parent_dir));
    }

    /// An operator's number always wins, and 0 is theirs to give: an explicit per-job limit above
    /// the default total raises the total with it, and "no limit" on a job leaves all jobs without
    /// one too, unless `memory_total_mb` says otherwise. The default depends on the machine alone,
    /// so every runner sharing a parent and these settings writes the same numbers on it.
    pub fn compute(cfg: Config, memory: ?u64) Limits {
        const fair = totalOf(memory orelse assumed_memory);
        const set_total: ?u64 = if (cfg.memory_total_mb) |mb|
            (if (mb == 0) null else @as(u64, mb) << 20)
        else
            fair;
        const job: ?u64 = if (cfg.memory_max_mb) |mb|
            (if (mb == 0) null else @as(u64, mb) << 20)
        else
            set_total orelse fair;
        const total: ?u64 = if (cfg.memory_total_mb != null)
            set_total
        else if (job) |j| @max(fair, j) else null;
        return .{
            .memory_max = job,
            .pids_max = if (cfg.pids_max == 0) null else @min(cfg.pids_max, pids_limit),
            .memory_total = total,
            .pids_total = if (cfg.pids_max == 0)
                null
            else
                @min(cfg.pids_max *| pids_total_jobs, pids_limit),
            .swap = cfg.swap,
        };
    }
};

/// What all native jobs may hold of `memory` by default: a third is kept for the rest of the
/// machine (the runner, the engine, a desktop), at least 2 GiB and at most 12 GiB so that a small
/// machine stays usable and a large one is not wasted, and jobs get at least half whatever the
/// reserve says: 20 GiB of a 30 GiB laptop, 5.3 GiB of an 8 GiB Pi. One job may have all of it
/// (`Limits.compute`): a job is ended only when what the jobs may have is spent, not at a share
/// of it while the rest is free (a single runner's job was killed at two thirds: 2 GB of a 6 GiB
/// VM's 3.1, with nothing beside it). Whether a job fits is the gate's to say before it is taken
/// (`admission.zig`, from what the job took before). Whatever else the machine runs is not known here: an engine beside the
/// jobs is not subtracted, as razorbill's 4 GB cap would leave a job less than that build.
fn totalOf(memory: u64) u64 {
    const reserve = std.math.clamp(memory / 3, reserve_min, reserve_max);
    return @max(memory -| reserve, memory / 2);
}

/// The memory jobs under `parent_dir` can have: the machine's, or the tightest `memory.max` above
/// the parent, where something put the runner in a container or a slice with a limit of its own
/// (in a cgroup namespace, `mount` itself is that container's). The parent's own is left out: it
/// is the runner's, written from this. A path's `MemoryMax=` is above it, so it counts here.
fn memoryUnder(io: std.Io, mount: []const u8, parent_dir: ?[]const u8) ?u64 {
    var least = memTotal(io);
    var at = parent_dir orelse return least;
    while (std.fs.path.dirname(at)) |up| : (at = up) {
        if (up.len < mount.len) break;
        const cap = admission.readCgroupBytes(io, up, "memory.max") orelse continue;
        least = if (least) |l| @min(l, cap) else cap;
    }
    return least;
}

/// `MemTotal` in /proc/meminfo, in bytes.
fn memTotal(io: std.Io) ?u64 {
    return meminfo(io, "MemTotal:");
}

/// A field of /proc/meminfo, in bytes.
fn meminfo(io: std.Io, key: []const u8) ?u64 {
    var buf: [4096]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/meminfo", &buf) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key)) continue;
        var words = std.mem.tokenizeScalar(u8, line[key.len..], ' ');
        const kb = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        return kb * 1024;
    }
    return null;
}

/// Whether the jobs' anonymous memory can be reclaimed at all: they may swap and the machine has
/// somewhere to. Without it `memory.high` does not slow a job past it, it stops it: the kernel has
/// nothing to reclaim, so each allocation waits and fails to free anything, and nothing kills the
/// job. A hog at a 50 MiB `memory.high` under a 300 MiB `memory.max`, swap 0, reached 50 MiB in
/// 7 s and not 55 in the next 100, with no OOM event. `memory.max` is what ends such a job, so
/// it is left to (`Backend.jobCgroup`, `Gate.noHigh`). Without swap accounting nothing here says
/// how much a job may swap, so none is assumed.
///
/// Swap that exists but is full is no better: `allowance` is what the job may swap (null: all it
/// finds), and `memory.high` is for it only while `SwapFree` is `swapRoom` for it.
pub fn canSwap(all: All, io: std.Io, allowance: ?u64) bool {
    if (!all.accounted or !all.swap) return false;
    return swapRoom(meminfo(io, "SwapTotal:") orelse 0, meminfo(io, "SwapFree:") orelse 0, allowance);
}

/// Swap a job needs free to be slowed at `memory.high` instead of stopped there: its allowance,
/// at most this floor (an allowance of a terabyte does not mean the machine must have one free).
pub const swap_floor = 512 << 20;

/// Whether a machine with `total` bytes of swap and `free` of it left can take what a job with
/// `allowance` bytes (null: any) may swap.
pub fn swapRoom(total: u64, free: u64, allowance: ?u64) bool {
    if (total == 0) return false;
    return free >= @min(allowance orelse swap_floor, swap_floor);
}

/// Where this runner's jobs' cgroups go, or why they have none.
pub const Parent = union(enum) { dir: []const u8, none: []const u8 };

/// `resolve`d once per process for each setting when it is found (a `self` moves the runner's
/// processes once), and kept in buffers of its own, since the arena it came from is a job's. A
/// parent not found is looked for again at the next job: a cgroup made late, or a controller
/// given since, is then taken.
pub fn parent(arena: Allocator, io: std.Io, want: []const u8) error{Canceled}!Parent {
    mu.lockUncancelable(io);
    defer mu.unlock(io);
    if (cache.found and std.mem.eql(u8, cache.want(), want)) return cache.get();
    const found = try resolve(arena, io, want);
    if (found == .none) return found;
    cache.put(want, found);
    return cache.get();
}

var mu: std.Io.Mutex = .init;
var cache: Cache = .{};

const Cache = struct {
    found: bool = false,
    is_dir: bool = false,
    want_buf: [512]u8 = undefined,
    want_len: usize = 0,
    text_buf: [1024]u8 = undefined,
    len: usize = 0,

    fn want(c: *const Cache) []const u8 {
        return c.want_buf[0..c.want_len];
    }

    fn get(c: *const Cache) Parent {
        const text = c.text_buf[0..c.len];
        return if (c.is_dir) .{ .dir = text } else .{ .none = text };
    }

    fn put(c: *Cache, w: []const u8, p: Parent) void {
        c.found = true;
        c.want_len = @min(w.len, c.want_buf.len);
        @memcpy(c.want_buf[0..c.want_len], w[0..c.want_len]);
        const text = switch (p) {
            .dir, .none => |t| t,
        };
        // A directory cut short would be another one: none, then.
        c.is_dir = p == .dir and text.len <= c.text_buf.len;
        const keep: []const u8 = if (p == .dir and !c.is_dir) "its path is too long" else text;
        c.len = @min(keep.len, c.text_buf.len);
        @memcpy(c.text_buf[0..c.len], keep[0..c.len]);
    }
};

/// The text "Set up job" gives a rootless runner without a cgroup to delegate.
pub const not_delegated = "the runner is not root and RUNNER_NATIVE_CGROUP does not name a " ++
    "cgroup delegated to it (`self` under `systemd-run --user --scope -p Delegate=yes`, or a " ++
    "unit with `Delegate=yes`)";

/// A cancel while it reads the runner's own cgroup is returned, not said as one that cannot hold
/// the jobs': the next job looks again.
fn resolve(arena: Allocator, io: std.Io, want: []const u8) error{Canceled}!Parent {
    if (std.mem.eql(u8, want, "none")) return .{ .none = "RUNNER_NATIVE_CGROUP=none" };
    if (!isCgroup2(arena, mount_point)) return .{ .none = "there is no cgroup v2 hierarchy " ++
        "at " ++ mount_point };
    var self = std.mem.eql(u8, want, "self");
    if (want.len == 0) {
        if (linux.geteuid() != 0) return .{ .none = not_delegated };
        // A root that holds processes is a cgroup namespace's: the host's may hold them and still
        // give its children controllers. It takes the setting a container needs (`self`), which
        // moves nothing but what is in the namespace, so that it works without being told.
        ensure(arena, default_parent) catch |e| {
            if (e != error.HasProcesses or !atNamespaceRoot(io))
                return cannotHold(arena, default_parent, e);
            _ = linux.rmdir(default_parent);
            self = true;
        };
        if (!self) return .{ .dir = default_parent };
    }
    const dir: []const u8 = if (self)
        selfParent(arena, io) catch |e| return if (e == error.Canceled) error.Canceled else .{ .none = std.fmt.allocPrint(
            arena,
            "the runner's own cgroup cannot hold its jobs' ({s}): is it delegated to the runner?",
            .{@errorName(e)},
        ) catch "the runner's own cgroup cannot hold its jobs'" }
    else dir: {
        if (!within(want)) return .{ .none = "RUNNER_NATIVE_CGROUP is not a cgroup's path " ++
            "under " ++ mount_point };
        // The operator's: its limits stay theirs, and the runner's go on a child of its own.
        ensure(arena, want) catch |e| return cannotHold(arena, want, e);
        break :dir std.fmt.allocPrint(arena, "{s}/jobs", .{want}) catch
            return .{ .none = "the jobs' cgroup parent cannot be made" };
    };
    ensure(arena, dir) catch |e| return cannotHold(arena, dir, e);
    return .{ .dir = dir };
}

/// What `parent` would find for `want`, found by reading only: no cgroup is made, no controller
/// given and no process moved (`resolve` does all three). For `zig-runner --check` (`check.zig`).
pub const Inspection = struct {
    /// The jobs' parent, or why there would be none, in `resolve`'s words.
    found: Parent,
    /// The parent is not there yet: the runner makes it at its first job.
    made_later: bool = false,
    /// There is no cgroup v2 hierarchy at all.
    no_v2: bool = false,
};

pub fn inspect(arena: Allocator, io: std.Io, want: []const u8) error{ Canceled, OutOfMemory }!Inspection {
    if (std.mem.eql(u8, want, "none")) return .{ .found = .{ .none = "RUNNER_NATIVE_CGROUP=none" } };
    if (!isCgroup2(arena, mount_point))
        return .{ .found = .{ .none = "there is no cgroup v2 hierarchy at " ++ mount_point }, .no_v2 = true };
    var self = std.mem.eql(u8, want, "self");
    if (want.len == 0) {
        if (linux.geteuid() != 0) return .{ .found = .{ .none = not_delegated } };
        // As `resolve`: a root cgroup that holds processes is a cgroup namespace's, which takes
        // `self`.
        if (couldHold(arena, default_parent)) |e| {
            if (e != error.HasProcesses or !atNamespaceRoot(io))
                return .{ .found = cannotHold(arena, default_parent, e) };
            self = true;
        }
        if (!self) return .{ .found = .{ .dir = default_parent }, .made_later = !exists(arena, default_parent) };
    }
    const dir: []const u8 = if (self) dir: {
        var buf: [4096]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &buf) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            return .{ .found = .{ .none = "the runner's own cgroup cannot be read" } };
        };
        var lines = std.mem.splitScalar(u8, text, '\n');
        const rel = while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "0::")) break std.mem.trimEnd(u8, line[3..], "\n");
        } else return .{ .found = .{ .none = "the runner is in no cgroup v2 cgroup" } };
        const own = if (std.mem.eql(u8, rel, "/"))
            mount_point
        else
            try std.fmt.allocPrint(arena, "{s}{s}", .{ mount_point, rel });
        // `selfParent` moves the runner's processes into a leaf and gives `own`'s children the
        // controllers: both writes to `own`.
        if (!(hasControllers(arena, own, "cgroup.controllers") catch false) or !writable(arena, own))
            return .{ .found = .{ .none = "the runner's own cgroup cannot hold its jobs': is it " ++
                "delegated to the runner?" } };
        break :dir try std.fmt.allocPrint(arena, "{s}/jobs", .{own});
    } else dir: {
        if (!within(want)) return .{ .found = .{ .none = "RUNNER_NATIVE_CGROUP is not a cgroup's " ++
            "path under " ++ mount_point } };
        if (couldHold(arena, want)) |e| return .{ .found = cannotHold(arena, want, e) };
        break :dir try std.fmt.allocPrint(arena, "{s}/jobs", .{want});
    };
    return .{ .found = .{ .dir = dir }, .made_later = !exists(arena, dir) };
}

/// Why `ensure` would fail on `dir`, found without writing: null when it would not.
fn couldHold(arena: Allocator, dir: []const u8) ?anyerror {
    if (!exists(arena, dir)) {
        // Made under its parent, which must give it the controllers, or have them to give.
        const up = std.fs.path.dirname(dir) orelse return error.NotACgroup;
        if (!exists(arena, up)) return error.NotACgroup;
        if (!writable(arena, up)) return error.AccessDenied;
        return if (hasControllers(arena, up, "cgroup.controllers") catch false) null else error.ControllersUnavailable;
    }
    if (!(hasControllers(arena, dir, "cgroup.controllers") catch false)) {
        const up = std.fs.path.dirname(dir) orelse return error.ControllersUnavailable;
        if (!(hasControllers(arena, up, "cgroup.controllers") catch false)) return error.ControllersUnavailable;
    }
    if (hasControllers(arena, dir, "cgroup.subtree_control") catch false) return null;
    if (!writable(arena, dir)) return error.AccessDenied;
    // Controllers are given to a cgroup's children only while it holds no process.
    var buf: [64]u8 = undefined;
    const procs = readRaw(arena, dir, "cgroup.procs", &buf) orelse return null;
    return if (std.mem.trim(u8, procs, " \n").len > 0) error.HasProcesses else null;
}

fn exists(arena: Allocator, dir: []const u8) bool {
    const p = arena.dupeSentinel(u8, dir, 0) catch return false;
    return linux.errno(linux.access(p, linux.F_OK)) == .SUCCESS;
}

/// Whether this process may make cgroups in `dir` and write its files (a read-only mount, or
/// one another user owns, says no).
fn writable(arena: Allocator, dir: []const u8) bool {
    const p = std.fmt.allocPrintSentinel(arena, "{s}/cgroup.subtree_control", .{dir}, 0) catch return false;
    return linux.errno(linux.access(p, linux.W_OK)) == .SUCCESS;
}

test "native cgroup: inspecting where the jobs' cgroups would go makes nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var raw: [4]u8 = undefined;
    std.testing.io.random(&raw);
    const want = try std.fmt.allocPrint(arena, mount_point ++ "/zr-inspect-{x}", .{raw});
    const seen = try inspect(arena, std.testing.io, want);
    // Whatever the machine (no cgroup v2, a user who may not make one there, or root who may),
    // the cgroup it named is still not there.
    try std.testing.expect(!exists(arena, want));
    switch (seen.found) {
        .dir => |d| {
            try std.testing.expect(seen.made_later);
            try std.testing.expect(std.mem.startsWith(u8, d, want));
        },
        .none => {},
    }
    const none = try inspect(arena, std.testing.io, "none");
    try std.testing.expectEqualStrings("RUNNER_NATIVE_CGROUP=none", none.found.none);
}

fn cannotHold(arena: Allocator, dir: []const u8, e: anyerror) Parent {
    return .{ .none = std.fmt.allocPrint(
        arena,
        "{s} cannot hold the jobs' cgroups ({s}: {s})",
        .{ dir, @errorName(e), explain(e) },
    ) catch "the jobs' cgroup parent cannot be made" };
}

/// Whether this process is at the root of its cgroup namespace: `/proc/self/cgroup` says `/`.
fn atNamespaceRoot(io: std.Io) bool {
    var buf: [4096]u8 = undefined;
    const text = std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &buf) catch return false;
    return isRootCgroup(text);
}

fn isRootCgroup(proc_self_cgroup: []const u8) bool {
    var lines = std.mem.splitScalar(u8, proc_self_cgroup, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, line, "0::/")) return true;
    return false;
}

/// Whether `path` is a cgroup's below the mount point, through no `.` or `..`.
pub fn within(path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, mount_point ++ "/")) return false;
    var parts = std.mem.splitScalar(u8, path[mount_point.len + 1 ..], '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

fn explain(e: anyerror) []const u8 {
    return switch (e) {
        error.ControllersUnavailable => "its parent does not give it the memory and pids " ++
            "controllers",
        error.HasProcesses => "processes run in it, and a cgroup that gives its children " ++
            "controllers may hold none (RUNNER_NATIVE_CGROUP=self moves the runner's into a leaf)",
        error.AccessDenied => "the runner may not write it (Docker mounts cgroups read-only " ++
            "without `privileged: true` or `security_opt: [writable-cgroups=true]`)",
        else => "see the error",
    };
}

/// Whether a cgroup v2 hierarchy is mounted at `path` (`CGROUP2_SUPER_MAGIC`).
fn isCgroup2(arena: Allocator, path: []const u8) bool {
    var st: [120]u8 align(8) = undefined;
    const p = arena.dupeSentinel(u8, path, 0) catch return false;
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(p.ptr), @intFromPtr(&st))) != .SUCCESS)
        return false;
    // `struct statfs`'s `f_type`, first, a long on x86_64 and aarch64.
    return std.mem.readInt(u64, st[0..8], .little) == 0x63677270;
}

/// The runner's own cgroup made the jobs' parent: its processes moved into `<own>/runner`, the
/// memory and pids controllers given to its children, and `<own>/jobs` returned.
fn selfParent(arena: Allocator, io: std.Io) ![]const u8 {
    var buf: [4096]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, "/proc/self/cgroup", &buf);
    var lines = std.mem.splitScalar(u8, text, '\n');
    const rel = while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::")) break line[3..];
    } else return error.NoCgroupV2;
    const own = if (std.mem.eql(u8, rel, "/"))
        mount_point
    else
        try std.fmt.allocPrint(arena, "{s}{s}", .{ mount_point, rel });
    const leaf = try std.fmt.allocPrint(arena, "{s}/runner", .{own});
    try mkdir(arena, leaf);
    // Processes may be forked while they are moved: a few rounds, until none is left.
    for (0..10) |_| {
        var procs_buf: [64 * 1024]u8 = undefined;
        const procs = try readIn(io, own, "cgroup.procs", &procs_buf);
        var pids = std.mem.tokenizeScalar(u8, procs, '\n');
        var moved = false;
        while (pids.next()) |pid| {
            moved = true;
            switch (write(arena, leaf, "cgroup.procs", pid)) {
                // Gone since it was listed, or a kernel thread that stays where it is.
                .SUCCESS, .SRCH, .INVAL => {},
                .ACCES, .PERM => return error.AccessDenied,
                else => return error.MoveFailed,
            }
        }
        if (!moved) break;
    }
    try enable(arena, own);
    const jobs = try std.fmt.allocPrint(arena, "{s}/jobs", .{own});
    try mkdir(arena, jobs);
    return jobs;
}

/// `dir` made if missing, with the memory and pids controllers for its children; when its parent
/// does not give it them, asked of the parent once (the hierarchy's root has no processes to
/// forbid it).
fn ensure(arena: Allocator, dir: []const u8) !void {
    try mkdir(arena, dir);
    if (!try hasControllers(arena, dir, "cgroup.controllers")) {
        try enable(arena, std.fs.path.dirname(dir) orelse return error.ControllersUnavailable);
        if (!try hasControllers(arena, dir, "cgroup.controllers"))
            return error.ControllersUnavailable;
    }
    try enable(arena, dir);
}

/// The memory and pids controllers given to `dir`'s children.
fn enable(arena: Allocator, dir: []const u8) !void {
    // The io controller too, for the steps' `io.stat` (`steps/step_end.zig`), where the parent
    // has it to give: nothing depends on it, so a refusal is no failure.
    _ = write(arena, dir, "cgroup.subtree_control", "+io");
    if (try hasControllers(arena, dir, "cgroup.subtree_control")) return;
    switch (write(arena, dir, "cgroup.subtree_control", "+memory +pids")) {
        .SUCCESS => {},
        .BUSY => return error.HasProcesses,
        .NOENT => return error.ControllersUnavailable,
        .ACCES, .PERM => return error.AccessDenied,
        else => return error.EnableFailed,
    }
}

/// Whether `dir` gives its children the controller `name` (`cpu`, `cpuset`), made so where it does
/// not: `+name` in its `cgroup.subtree_control`, after the same in each ancestor that does not
/// have the controller to give (the runner's own cgroup sits between the jobs' parent and where
/// it was delegated). Best effort: a refusal anywhere up the chain is false, and nothing is undone.
fn giveController(arena: Allocator, dir: []const u8, name: []const u8) bool {
    var buf: [512]u8 = undefined;
    const given = readRaw(arena, dir, "cgroup.subtree_control", &buf) orelse return false;
    if (hasWord(given, name)) return true;
    const available = readRaw(arena, dir, "cgroup.controllers", &buf) orelse return false;
    if (!hasWord(available, name)) {
        if (std.mem.eql(u8, dir, mount_point)) return false;
        if (!giveController(arena, std.fs.path.dirname(dir) orelse return false, name)) return false;
    }
    const text = std.fmt.allocPrint(arena, "+{s}", .{name}) catch return false;
    return write(arena, dir, "cgroup.subtree_control", text) == .SUCCESS;
}

fn hasWord(text: []const u8, word: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, text, " \n");
    while (words.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

/// `cpu.weight` for Docker's `--cpu-shares`. systemd's conversion (`CGROUP_CPU_SHARES_TO_WEIGHT`):
/// `shares * 100 / 1024`, so that the default of 1024 shares is the kernel's default weight of
/// 100 and a job that asks for the default competes as an equal with the jobs that did not ask.
/// Shares are first held to what cgroup v1 takes (2 to 262144, the kernel's `MIN_SHARES` and
/// `MAX_SHARES`) and the weight to v2's 1 to 10000. runc's own conversion (`1 + (shares - 2) *
/// 9999 / 262142`) gives 1024 shares a weight of 39, so a job that asked for the default would
/// get a third of what its neighbours get; the runner does not copy that.
pub fn cpuWeight(shares: u64) u32 {
    const held = std.math.clamp(shares, 2, 262144);
    return std.math.cast(u32, std.math.clamp(held * 100 / 1024, 1, 10000)) orelse 10000;
}

/// The largest id a `cpuset` list may name. The kernel's own is its possible-CPU count
/// (`/sys/devices/system/cpu/possible`, at most 8192 on x86 and 4096 on arm64 today), which a
/// list is checked against when the job's cgroup is made (`cpusetAvailable`); this is only a
/// generous bound so that a list never costs more than its text, with no table to outgrow.
pub const max_list_id: usize = 1 << 20;

const IdRange = struct { lo: usize, hi: usize };

/// The ranges of a `cpuset.cpus`-style list (`0-3,5`: numbers and ranges, comma-separated, as
/// Docker's `parsers.ParseUintList` reads one), one at a time.
const ListIterator = struct {
    items: std.mem.SplitIterator(u8, .scalar),

    fn init(text: []const u8) ListIterator {
        return .{ .items = std.mem.splitScalar(u8, text, ',') };
    }

    /// Null at the end; `error.Malformed` for what is not a list, `error.TooLarge` past `max_list_id`.
    fn next(it: *ListIterator) error{ Malformed, TooLarge }!?IdRange {
        const item = it.items.next() orelse return null;
        var r: IdRange = undefined;
        if (std.mem.indexOfScalar(u8, item, '-')) |dash| {
            r.lo = std.fmt.parseInt(usize, item[0..dash], 10) catch return error.Malformed;
            r.hi = std.fmt.parseInt(usize, item[dash + 1 ..], 10) catch return error.Malformed;
        } else {
            r.lo = std.fmt.parseInt(usize, item, 10) catch return error.Malformed;
            r.hi = r.lo;
        }
        if (r.lo > r.hi) return error.Malformed;
        if (r.hi >= max_list_id) return error.TooLarge;
        return r;
    }
};

pub const ListError = error{ Malformed, TooLarge };

/// Whether `text` is a list of numbers and ranges, naming no id from `max_list_id` up.
pub fn checkList(text: []const u8) ListError!void {
    if (text.len == 0) return error.Malformed;
    var it = ListIterator.init(text);
    while (try it.next()) |_| {}
}

/// Whether `requested` names only what `available` (the kernel's `cpuset.cpus.effective`) does.
pub fn listWithin(requested: []const u8, available: []const u8) bool {
    checkList(requested) catch return false;
    checkList(available) catch return false;
    var want = ListIterator.init(requested);
    while (want.next() catch return false) |r| {
        // Walk up the range, hopping over each available range that covers its next id.
        var x = r.lo;
        while (x <= r.hi) {
            var have = ListIterator.init(available);
            var covered_to: ?usize = null;
            while (have.next() catch return false) |h| {
                if (h.lo <= x and x <= h.hi) covered_to = @max(covered_to orelse 0, h.hi);
            }
            x = (covered_to orelse return false) + 1;
        }
    }
    return true;
}

fn hasControllers(arena: Allocator, dir: []const u8, file: []const u8) !bool {
    var buf: [512]u8 = undefined;
    const text = readRaw(arena, dir, file, &buf) orelse return error.NotACgroup;
    var memory = false;
    var pids = false;
    var words = std.mem.tokenizeAny(u8, text, " \n");
    while (words.next()) |w| {
        memory = memory or std.mem.eql(u8, w, "memory");
        pids = pids or std.mem.eql(u8, w, "pids");
    }
    return memory and pids;
}

fn mkdir(arena: Allocator, dir: []const u8) !void {
    const p = try arena.dupeSentinel(u8, dir, 0);
    switch (linux.errno(linux.mkdir(p, 0o755))) {
        .SUCCESS, .EXIST => {},
        .ACCES, .PERM, .ROFS => return error.AccessDenied,
        .NOENT => return error.NotACgroup,
        else => return error.MakeFailed,
    }
}

/// All jobs' limits on their parent as they stand, which `Job.make` reports and "Set up job" says.
pub const All = struct {
    memory: ?u64 = null,
    pids: ?u32 = null,
    /// Jobs may swap: `memory.swap.max` is not 0.
    swap: bool = false,
    /// The kernel accounts for swap (`swapaccount=0`, or one without it, has no file): without it
    /// jobs swap whatever `swap` asks, and memory is still bounded.
    accounted: bool = true,
    /// They are not what this runner is set to: other limits were found with jobs under them, and
    /// left, where changing them could end those jobs or leave them unbounded.
    kept: bool = false,
};

/// All jobs' limits, on their parent: hierarchical, so they hold whatever a job's own say, and
/// over every runner on the parent. Checked for each job, so a restart with another setting takes
/// effect at its first job. With jobs on the parent (`hasJobs`) only what cannot hurt them is done:
/// a lower `memory.max` over what they hold kills them there and then (40 MiB over a job holding
/// 100 was killed, the write succeeding), and `max` from a runner set to no limit would take the
/// bound from another's jobs while its "Set up job" still gave one. So a limit may tighten down to
/// what is in use, or appear where there was none (a rolling upgrade, beside an older runner's
/// job), and nothing may loosen; what is left is reported (`All.kept`).
fn limitAll(arena: Allocator, io: std.Io, dir: []const u8, limits: Limits) !All {
    const jobs = hasJobs(io, dir);
    var all = readAll(io, dir);
    if (!sameMemory(all.memory, limits.memory_total)) {
        const wanted = limits.memory_total;
        const current = admission.readCgroupBytes(io, dir, "memory.current");
        if (!jobs or tightens(all.memory, wanted, current)) {
            const text = try numberOrMax(arena, wanted);
            if (write(arena, dir, "memory.max", text) != .SUCCESS)
                return error.TotalMemoryLimitFailed;
            all.memory = wanted;
        } else all.kept = true;
    }
    // The same point under all jobs' `memory.max` as under each job's (`reclaimHigh`), for what
    // stands there, written or kept: jobs that reach it together have their page cache reclaimed
    // instead of being OOM-killed at the limit with it (#867). It kills nothing, so it follows the
    // limit with jobs there too.
    const high_text = if (all.memory) |m| try std.fmt.allocPrint(arena, "{d}", .{reclaimHigh(m)}) else "max";
    if (!sameHigh(admission.readCgroupBytes(io, dir, "memory.high"), all.memory)) {
        if (write(arena, dir, "memory.high", high_text) != .SUCCESS) return error.TotalMemoryLimitFailed;
    }
    if (all.pids != limits.pids_total) {
        const wanted: ?u64 = if (limits.pids_total) |w| w else null;
        const current = admission.readCgroupBytes(io, dir, "pids.current");
        const pids_now: ?u64 = if (all.pids) |n| n else null;
        if (!jobs or tightens(pids_now, wanted, current)) {
            if (write(arena, dir, "pids.max", try numberOrMax(arena, wanted)) != .SUCCESS)
                return error.TotalPidsLimitFailed;
            all.pids = limits.pids_total;
        } else all.kept = true;
    }
    if (all.accounted and all.swap != limits.swap) {
        // Turning it off moves nothing: what is out stays out, and no more goes.
        if (!jobs or !limits.swap) {
            if (write(arena, dir, "memory.swap.max", if (limits.swap) "max" else "0") != .SUCCESS)
                return error.SwapLimitFailed;
            all.swap = limits.swap;
        } else all.kept = true;
    }
    return all;
}

fn numberOrMax(arena: Allocator, n: ?u64) ![]const u8 {
    return if (n) |v| try std.fmt.allocPrint(arena, "{d}", .{v}) else "max";
}

/// Whether `memory.high` already stands at the reclaim point (`reclaimHigh`) for all jobs'
/// `memory.max` of `max` (null: no limit, and no `memory.high`).
fn sameHigh(now: ?u64, max: ?u64) bool {
    const m = max orelse return now == null;
    return now == reclaimHigh(m);
}

/// `memory.max` as the kernel holds `wanted`: rounded down to a page, 64 KiB at the most.
fn sameMemory(now: ?u64, wanted: ?u64) bool {
    const n = now orelse return wanted == null;
    const w = wanted orelse return false;
    return n <= w and w - n < 1 << 16;
}

/// Whether `wanted` is a tighter limit than `now` that what is in use (`current`) already fits
/// under, so that writing it ends nothing.
fn tightens(now: ?u64, wanted: ?u64, current: ?u64) bool {
    const w = wanted orelse return false;
    if (now) |n| if (w >= n) return false;
    return (current orelse return false) < w;
}

fn readAll(io: std.Io, dir: []const u8) All {
    var buf: [32]u8 = undefined;
    const swap = readIn(io, dir, "memory.swap.max", &buf) catch null;
    return .{
        .memory = admission.readCgroupBytes(io, dir, "memory.max"),
        .pids = if (admission.readCgroupBytes(io, dir, "pids.max")) |p|
            std.math.cast(u32, p) orelse pids_limit
        else
            null,
        .swap = if (swap) |t| !std.mem.eql(u8, std.mem.trim(u8, t, " \n"), "0") else true,
        .accounted = swap != null,
    };
}

/// Whether any job has a cgroup under `dir` (`cgroup.stat`), a running step in it or not: between
/// steps a job's cgroup is empty while its runner works for it (a checkout, an action's fetch),
/// and `cgroup.events`' `populated` reads 0 with its next step to come.
fn hasJobs(io: std.Io, dir: []const u8) bool {
    var buf: [128]u8 = undefined;
    const text = readIn(io, dir, "cgroup.stat", &buf) catch return false;
    return (admission.parseStat(text, "nr_descendants") orelse 0) > 0;
}

/// A job's `memory.high` when the gate sets none (`Job.setHigh`): 16 MiB under its `memory.max`,
/// or 1/16 of it under a smaller one, on a page. Past it the kernel reclaims the job's page cache
/// as the job goes (on its way back to user space), with no OOM kill there, so the job reaches
/// `memory.max` only with memory that cannot be reclaimed. At `memory.max` alone, Linux 7.0 with
/// the multi-gen LRU (`/sys/kernel/mm/lru_gen/enabled`) often gave up reclaiming with the cgroup
/// full of page cache and OOM-killed the step (#867): on zr-test2, in a cgroup by hand at 256 MiB,
/// writing 600 MB and reading it back was killed in 9 runs of 41, once with 184 MB of clean
/// inactive file pages, none dirty, at the kill, and 4 writers of 200 MB each in 7 of 16; with
/// the multi-gen LRU off 0 of 16, and with this `memory.high` 0 of 16. In a job, 4 writers of
/// 200 MB at once, each read back, 8 times over, were killed in 7 runs of 7 without it,
/// and in 6 of 6 at 4 MiB under the limit.
///
/// It cannot help with pages under writeback, which nobody can reclaim: with a disk slow enough for
/// them to fill the limit the same writers were killed with it in 2 runs of 13 (221 and 239 MB
/// of 256 being written). So no test runs them, as its result would be the disk's; that each job has
/// this limit is what the tests check.
///
/// No further under: past `memory.high` the kernel delays a job by the square of how far past it
/// is, against `memory.high`, which is what holds back a job whose memory cannot be reclaimed
/// (`canSwap`). A hog allocating 800 MB in a 256 MiB job, killed in 0.14 s with no `memory.high`,
/// was killed in 7 s at 16 MiB under the limit, 63 s at 32 and 380 s at 64. Under a larger limit
/// the same 16 MiB is a smaller share of it, and delays less (0.2 s at 1/64).
pub fn reclaimHigh(max: u64) u64 {
    const page = 4096;
    return (max - @min(reclaim_margin, max / 16)) / page * page;
}

const reclaim_margin: u64 = 16 << 20;

/// The job's children where steps and services run, when the kernel can group-kill (`Job.split`).
const steps_name = "steps";
const services_name = "services";
/// The child of `steps` that holds what a step left running (`Job.leave`).
const left_name = "left";
/// The children of `steps` where the steps run that share a sandbox an earlier one left running,
/// one for each (`Job.entered`).
const entered_prefix = "entered-";
/// In one of those, where the step's own processes are, apart from its helper: what a stop kills.
pub const entered_step = "/step";

/// One job's cgroup.
pub const Job = struct {
    dir: []const u8,
    /// All jobs' limits as they stand (`limitAll`).
    all: All = .{},
    /// `<dir>/steps`, with `memory.oom.group` 1: an OOM kill in a step takes every process of the
    /// steps together, not the largest one with the rest left running in a damaged state (#378).
    /// Null where the kernel lacks it (Linux 4.19): the steps then run in `dir`.
    steps_dir: ?[]const u8 = null,
    /// `<dir>/services`, without it: a step's OOM must not take a service container or the ports'
    /// relay, which the job's later steps (an `always()` cleanup reading a database) still use.
    services_dir: ?[]const u8 = null,

    /// Where a step's helper joins.
    pub fn stepsDir(j: Job) []const u8 {
        return j.steps_dir orelse j.dir;
    }

    /// The job's `memory.max` set to `bytes`, for a job container's `--memory`: the caller only
    /// lowers it, never past what the operator allows a job.
    pub fn lowerMemory(j: Job, arena: Allocator, bytes: u64) !void {
        const text = try std.fmt.allocPrint(arena, "{d}", .{bytes});
        if (write(arena, j.dir, "memory.max", text) != .SUCCESS) return error.MemoryLimitFailed;
        try j.reclaimAt(arena, bytes);
    }

    /// `memory.high` at `reclaimHigh(max)`, the point where the kernel starts to reclaim the
    /// job's page cache, just under its `memory.max` of `max` bytes.
    fn reclaimAt(j: Job, arena: Allocator, max: u64) !void {
        const text = try std.fmt.allocPrint(arena, "{d}", .{reclaimHigh(max)});
        if (write(arena, j.dir, "memory.high", text) != .SUCCESS) return error.MemoryHighFailed;
    }

    /// `cpu.max` for the job, `quota` microseconds of CPU time in each `period`, as Docker sets it
    /// for `--cpus`. The file is there when the job's parent gives its children the cpu
    /// controller, which it is asked once to do when it does not (the runner's own cgroup, or a
    /// delegated one: not every delegation includes cpu, as a user's systemd manager gives
    /// memory and pids alone). `error.CpuControllerUnavailable` when it does not: the limit is
    /// not set, and the caller must not run the job as if it were.
    pub fn limitCpu(j: Job, arena: Allocator, quota: u64, period: u32) !void {
        const text = try std.fmt.allocPrint(arena, "{d} {d}", .{ quota, period });
        var e = write(arena, j.dir, "cpu.max", text);
        if (e == .NOENT) {
            const parent_dir = std.fs.path.dirname(j.dir) orelse return error.CpuControllerUnavailable;
            _ = giveController(arena, parent_dir, "cpu");
            e = write(arena, j.dir, "cpu.max", text);
        }
        switch (e) {
            .SUCCESS => {},
            .NOENT => return error.CpuControllerUnavailable,
            else => return error.CpuLimitFailed,
        }
    }

    /// `cpu.weight` for the job, from Docker's `--cpu-shares` (`cpuWeight`): the job's share of
    /// the CPU against the other jobs under its parent, whose weight is the kernel's 100. The
    /// controller is given as for `limitCpu`.
    pub fn limitWeight(j: Job, arena: Allocator, weight: u32) !void {
        const text = try std.fmt.allocPrint(arena, "{d}", .{weight});
        var e = write(arena, j.dir, "cpu.weight", text);
        if (e == .NOENT) {
            _ = giveController(arena, std.fs.path.dirname(j.dir) orelse return error.CpuControllerUnavailable, "cpu");
            e = write(arena, j.dir, "cpu.weight", text);
        }
        switch (e) {
            .SUCCESS => {},
            .NOENT => return error.CpuControllerUnavailable,
            else => return error.CpuLimitFailed,
        }
    }

    /// What a job's priority gives it (`priority.zig`, #549): `cpu.weight` and `io.weight` by level,
    /// and for a high one a `memory.low` of `protect_bytes`, which the kernel honours only as far as
    /// the parent's own is set (`Admission.syncProtection`). Each is best effort and reported
    /// in the result: a controller that is not delegated, or an I/O scheduler that ignores
    /// weights, must not fail the job, which runs as it would without a priority.
    pub fn limitPriority(j: Job, arena: Allocator, level: u8, protect_bytes: u64) Applied {
        var done: Applied = .{};
        const parent_dir = std.fs.path.dirname(j.dir);
        const weight = priority.cpuWeight(level);
        if (weight != 100) {
            j.limitWeight(arena, weight) catch return done;
        }
        done.cpu = true;
        if (parent_dir) |p| _ = giveController(arena, p, "io");
        const io_text = std.fmt.allocPrint(arena, "default {d}", .{priority.ioWeight(level)}) catch return done;
        done.io = write(arena, j.dir, "io.weight", io_text) == .SUCCESS;
        if (protect_bytes > 0) {
            const text = std.fmt.allocPrint(arena, "{d}", .{protect_bytes}) catch return done;
            done.memory = write(arena, j.dir, "memory.low", text) == .SUCCESS;
        }
        return done;
    }

    pub const Applied = struct { cpu: bool = false, io: bool = false, memory: bool = false };

    /// What the cpuset controller allows the job, `cpuset.cpus.effective` or
    /// `cpuset.mems.effective` (`file`), as the kernel writes it (`0-3,5`), asking for the
    /// controller as `limitCpu` does. Null when it cannot be had: the machine's kernel has no
    /// cpuset controller, or it is not delegated.
    pub fn cpusetAvailable(j: Job, arena: Allocator, file: []const u8) ?[]const u8 {
        const parent_dir = std.fs.path.dirname(j.dir) orelse return null;
        if (!giveController(arena, parent_dir, "cpuset")) return null;
        var buf: [4096]u8 = undefined;
        const text = readRaw(arena, j.dir, file, &buf) orelse return null;
        return arena.dupe(u8, std.mem.trim(u8, text, " \n\x00")) catch null;
    }

    /// `cpuset.cpus` or `cpuset.mems` (`file`) for the job: where its processes may run.
    pub fn limitCpuset(j: Job, arena: Allocator, file: []const u8, list: []const u8) !void {
        if (write(arena, j.dir, file, list) != .SUCCESS) return error.CpusetLimitFailed;
    }

    /// The job's own `memory.swap.max`, from `Options.swapMax` (text: `0`, a number of bytes or `max`).
    /// A kernel that does not account for swap has no file, and nothing to set: that is no error.
    pub fn setSwap(j: Job, arena: Allocator, text: []const u8) !void {
        switch (write(arena, j.dir, "memory.swap.max", text)) {
            .SUCCESS, .NOENT => {},
            else => return error.SwapLimitFailed,
        }
    }

    /// `pids.max` lowered to `n`: never raised, which `Backend.limitPids` sees to.
    pub fn lowerPids(j: Job, arena: Allocator, n: u64) !void {
        const text = try std.fmt.allocPrint(arena, "{d}", .{n});
        if (write(arena, j.dir, "pids.max", text) != .SUCCESS) return error.PidsLimitFailed;
    }

    /// Where a service's helper, and the relay, join.
    pub fn servicesDir(j: Job) []const u8 {
        return j.services_dir orelse j.dir;
    }

    /// `<parent>/<name>`, with the job's limits, and all jobs' on the parent. One left by a runner
    /// that died is taken over.
    pub fn make(
        arena: Allocator,
        io: std.Io,
        parent_dir: []const u8,
        name: []const u8,
        limits: Limits,
    ) !Job {
        const all = try limitAll(arena, io, parent_dir, limits);
        const dir = try std.fmt.allocPrint(arena, "{s}/{s}", .{ parent_dir, name });
        try mkdir(arena, dir);
        var j: Job = .{ .dir = dir, .all = all };
        errdefer j.remove(arena, null);
        const memory = if (limits.memory_max) |m|
            try std.fmt.allocPrint(arena, "{d}", .{m})
        else
            "max";
        if (write(arena, dir, "memory.max", memory) != .SUCCESS) return error.MemoryLimitFailed;
        // `max` too, for a directory left by a runner that died with another there.
        if (limits.memory_max) |m| try j.reclaimAt(arena, m) else if (write(arena, dir, "memory.high", "max") != .SUCCESS)
            return error.MemoryHighFailed;
        const pids = if (limits.pids_max) |p| try std.fmt.allocPrint(arena, "{d}", .{p}) else "max";
        if (write(arena, dir, "pids.max", pids) != .SUCCESS) return error.PidsLimitFailed;
        j = try j.split(arena);
        // A directory left by a runner that died may be frozen (`Admission.govern`): its steps
        // would never run. Reset in the job and in its steps; a kernel without the freezer has no
        // file, which is no error.
        for ([_][]const u8{ j.dir, j.stepsDir() }) |d| switch (write(arena, d, "cgroup.freeze", "0")) {
            .SUCCESS, .NOENT => {},
            else => return error.FreezeResetFailed,
        };
        return j;
    }

    /// What a step left running moved to a child of `steps`, so that the steps after it can have
    /// their own beside it, each killed for memory as a group and paused with `steps`. Of what was
    /// left, a kill takes only the process that ran out, as on GitHub: not a server beside it, nor
    /// the PID 1 under every later step. False when it forks faster than it can be moved: all then
    /// stay one cgroup, without the group kill.
    pub fn leave(j: Job, arena: Allocator, io: std.Io) bool {
        const steps = j.steps_dir orelse return false;
        _ = write(arena, steps, "memory.oom.group", "0");
        const left = std.fmt.allocPrint(arena, "{s}/" ++ left_name, .{steps}) catch return false;
        mkdir(arena, left) catch return false;
        var buf: [64 * 1024]u8 = undefined;
        // What a process forks is where its parent is, so each round leaves fewer.
        for (0..100) |_| {
            const procs = readIn(io, steps, "cgroup.procs", &buf) catch return false;
            if (procs.len == 0) return write(arena, steps, "cgroup.subtree_control", "+memory") == .SUCCESS;
            var pids = std.mem.tokenizeScalar(u8, procs, '\n');
            while (pids.next()) |pid| _ = write(arena, left, "cgroup.procs", pid);
        }
        return false;
    }

    /// `leave` undone, once nothing of what was left runs: the steps are in `steps` again.
    pub fn unleave(j: Job, arena: Allocator) void {
        const steps = j.steps_dir orelse return;
        _ = write(arena, steps, "cgroup.subtree_control", "-memory");
        _ = write(arena, steps, "memory.oom.group", "1");
    }

    /// The cgroup of the `n`th step in a sandbox an earlier one left running.
    pub fn entered(j: Job, arena: Allocator, n: u32) ![]const u8 {
        const dir = try std.fmt.allocPrint(arena, "{s}/" ++ entered_prefix ++ "{d}", .{ j.stepsDir(), n });
        try mkdir(arena, dir);
        _ = write(arena, dir, "memory.oom.group", "1");
        return dir;
    }

    /// Whether the kernel can kill a cgroup whole (Linux 5.14), as stopping such a step needs.
    pub fn canKill(j: Job, arena: Allocator) bool {
        const p = std.fmt.allocPrintSentinel(arena, "{s}/cgroup.kill", .{j.dir}, 0) catch return false;
        return linux.errno(linux.access(p, linux.W_OK)) == .SUCCESS;
    }

    /// The `steps` child with `memory.oom.group`, and a `services` one without. The kernel's flag
    /// kills the victim's whole group (the highest cgroup with it, below the one whose limit ran
    /// out), so it goes where only steps are: set on the job it would take a service and the
    /// relay with them, and any service's OOM would take the steps. Best effort: without the
    /// flag (older kernels) or the controller, the job stays one cgroup with its limits, which
    /// are what bound it. A cgroup that gives its children the controller holds no process, so
    /// it is given back when the flag cannot be set.
    fn split(j: Job, arena: Allocator) !Job {
        const steps = try std.fmt.allocPrint(arena, "{s}/{s}", .{ j.dir, steps_name });
        const services = try std.fmt.allocPrint(arena, "{s}/{s}", .{ j.dir, services_name });
        mkdir(arena, steps) catch return j;
        mkdir(arena, services) catch return j.unsplit(arena, false);
        if (write(arena, j.dir, "cgroup.subtree_control", "+memory") != .SUCCESS)
            return j.unsplit(arena, false);
        if (write(arena, steps, "memory.oom.group", "1") != .SUCCESS)
            return j.unsplit(arena, true);
        // The io controller for `io.stat` (`steps/step_end.zig`), last, so that nothing above has
        // to give it back: nothing depends on it.
        _ = write(arena, j.dir, "cgroup.subtree_control", "+io");
        var split_job = j;
        split_job.steps_dir = steps;
        split_job.services_dir = services;
        return split_job;
    }

    /// The children removed again (empty: no process was ever put in them), the controller given
    /// back if `enabled`, and the job as it was.
    fn unsplit(j: Job, arena: Allocator, enabled: bool) !Job {
        removeEmpty(arena, j.dir, steps_name);
        removeEmpty(arena, j.dir, services_name);
        if (enabled and write(arena, j.dir, "cgroup.subtree_control", "-memory") != .SUCCESS)
            return error.MemoryLimitFailed;
        return j;
    }

    /// `memory.high`, where it can slow a job (`canSwap`), from the memory gate's estimate for the
    /// job (`admission.nativeHighMb`):
    /// past it the kernel reclaims the job's memory, its page cache first, and then slows its
    /// allocations, so a job that outgrows what it reserved is held back in its own cgroup instead
    /// of taking memory its neighbours were let in against. Nothing is killed there; that is
    /// `memory.max`'s, the hard cap, above it. Never above `reclaimHigh` under the job's
    /// `memory.max`: an estimate above the limit would leave the job at `memory.max` alone, where
    /// the kernel may OOM-kill it with its page cache unreclaimed (#867). Returns what the kernel
    /// holds afterwards.
    pub fn setHigh(j: Job, arena: Allocator, io: std.Io, bytes: u64) !u64 {
        const capped = if (admission.readCgroupBytes(io, j.dir, "memory.max")) |m| @min(bytes, reclaimHigh(m)) else bytes;
        const text = try std.fmt.allocPrint(arena, "{d}", .{capped});
        if (write(arena, j.dir, "memory.high", text) != .SUCCESS) return error.MemoryHighFailed;
        return admission.readCgroupBytes(io, j.dir, "memory.high") orelse error.MemoryHighFailed;
    }

    /// Back to the `memory.high` the job had before `setHigh` (`reclaimHigh` under its
    /// `memory.max`, or `max` with none), for a limit the kernel holds that nothing else knows of.
    pub fn clearHigh(j: Job, arena: Allocator, io: std.Io) void {
        const max = admission.readCgroupBytes(io, j.dir, "memory.max");
        const text = if (max) |m| std.fmt.allocPrint(arena, "{d}", .{reclaimHigh(m)}) catch "max" else "max";
        _ = write(arena, j.dir, "memory.high", text);
    }

    /// What the job has used so far.
    pub fn usage(j: Job, io: std.Io) Usage {
        var events_buf: [512]u8 = undefined;
        const memory_events = readIn(io, j.dir, "memory.events", &events_buf) catch "";
        const oom_kills = admission.parseStat(memory_events, "oom_kill") orelse 0;
        const ooms = admission.parseStat(memory_events, "oom") orelse 0;
        const pids_events = readIn(io, j.dir, "pids.events", &events_buf) catch "";
        var parent_buf: [512]u8 = undefined;
        const parent_dir = std.fs.path.dirname(j.dir) orelse "";
        // `.local`: `memory.events` above counts a neighbour's own limit running out too.
        const parent_events = readIn(io, parent_dir, "memory.events.local", &parent_buf) catch "";
        return .{
            .working_set_mb = admission.workingSetMb(io, j.dir),
            .peak_mb = if (admission.readCgroupBytes(io, j.dir, "memory.peak")) |b|
                b >> 20
            else
                null,
            .oom_kills = oom_kills,
            .ooms = ooms,
            .parent_ooms = admission.parseStat(parent_events, "oom") orelse 0,
            .pids_max_hits = admission.parseStat(pids_events, "max") orelse 0,
        };
    }

    /// Every process left in it killed (`cgroup.kill`, Linux 5.14; one by one before it), and the
    /// cgroup removed once they are gone. `io` null: not waited for (a failed `make`, where none
    /// ran).
    pub fn remove(j: Job, arena: Allocator, io: ?std.Io) void {
        _ = j.removed(arena, io);
    }

    /// `remove`, and whether the cgroup is gone (or was): the kernel refuses to remove one that
    /// still holds a process, so a true answer shows that every process of the job, in its steps
    /// and services too, has exited.
    pub fn removed(j: Job, arena: Allocator, io: ?std.Io) bool {
        // The children by name, so a sweep's `Job{ .dir = ... }` removes a dead runner's too.
        if (write(arena, j.dir, "cgroup.kill", "1") != .SUCCESS) if (io) |i| {
            for ([_][]const u8{ "", "/" ++ steps_name, "/" ++ services_name }) |child| {
                const at = std.fmt.allocPrint(arena, "{s}{s}", .{ j.dir, child }) catch continue;
                var buf: [64 * 1024]u8 = undefined;
                const procs = readIn(i, at, "cgroup.procs", &buf) catch "";
                var pids = std.mem.tokenizeScalar(u8, procs, '\n');
                while (pids.next()) |p| {
                    const pid = std.fmt.parseInt(linux.pid_t, p, 10) catch continue;
                    _ = linux.kill(pid, .KILL);
                }
            }
        };
        const p = arena.dupeSentinel(u8, j.dir, 0) catch return false;
        // The killed processes leave the cgroup as they exit, which takes a moment.
        for (0..200) |_| {
            if (io) |i| removeEntered(arena, i, std.fmt.allocPrint(arena, "{s}/" ++ steps_name, .{j.dir}) catch "");
            removeEmpty(arena, j.dir, steps_name);
            removeEmpty(arena, j.dir, services_name);
            switch (linux.errno(linux.rmdir(p))) {
                .SUCCESS, .NOENT => return true,
                .BUSY => {},
                else => break,
            }
            const i = io orelse break;
            i.sleep(.fromMilliseconds(10), .awake) catch break;
        }
        logfmt.warn("cgroup_not_removed", "path={f}", .{logfmt.q(j.dir)});
        return false;
    }
};

/// The children of `steps` that are empty (`Job.leave`, `Job.entered`), removed.
fn removeEntered(arena: Allocator, io: std.Io, steps: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, steps, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .directory) continue;
        const step = std.fmt.allocPrint(arena, "{s}" ++ entered_step, .{e.name}) catch return;
        removeEmpty(arena, steps, step);
        removeEmpty(arena, steps, e.name);
    }
}

/// `dir/name` removed if it is there and empty; the kernel refuses any other.
fn removeEmpty(arena: Allocator, dir: []const u8, name: []const u8) void {
    const p = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0) catch return;
    _ = linux.rmdir(p);
}

/// A job's use of its cgroup.
pub const Usage = struct {
    /// What the memory gate counts (`admission.workingSetMb`), now.
    working_set_mb: ?u64,
    /// `memory.peak` (Linux 5.19): the most the cgroup held, page cache included.
    peak_mb: ?u64,
    /// Processes the kernel's OOM killer ended in it (`memory.events`).
    oom_kills: u64,
    /// Times the job's own `memory.max` ran out (`memory.events`), and the parent's own
    /// (`memory.events.local`): an OOM kill with neither came from above all jobs (`Killer`).
    ooms: u64,
    parent_ooms: u64,
    /// Forks refused at `pids.max` (`pids.events`).
    pids_max_hits: u64,
};

/// A step's memory peak: `memory.peak` of the cgroup the steps run in, read at the step's end
/// through the file held open since its start. Since Linux 6.12 a write to `memory.peak` resets
/// the peak for that open file only, so the peak read is the step's own (`reset`); where the file
/// cannot be written, it is the most the cgroup held since the job began (cumulative). Where the
/// file is absent (cgroup v1, Linux before 5.19) there is no peak, and nothing is reported.
pub const Peak = struct {
    fd: ?linux.fd_t = null,
    /// Whether the descriptor was reset: the peak is the step's.
    reset: bool = false,

    /// Held from the step's start. `dir` is `Job.stepsDir`.
    pub fn open(dir: []const u8) Peak {
        var path_buf: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/memory.peak", .{dir}, 0) catch return .{};
        return openFile(path);
    }

    /// `open` of the file at `path`: the fallbacks apply to any file, which lets a test reach them
    /// whatever the kernel.
    fn openFile(path: [:0]const u8) Peak {
        const rw = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rw) == .SUCCESS) {
            const fd: linux.fd_t = std.math.cast(linux.fd_t, rw) orelse return .{};
            if (linux.errno(linux.write(fd, "1", 1)) == .SUCCESS) return .{ .fd = fd, .reset = true };
            // Open for writing but not resettable: the job's peak, read at the end.
            return .{ .fd = fd };
        }
        const ro = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(ro) != .SUCCESS) return .{};
        return .{ .fd = std.math.cast(linux.fd_t, ro) };
    }

    /// The peak in bytes, null when there is none to read.
    pub fn read(p: Peak) ?u64 {
        const fd = p.fd orelse return null;
        var buf: [64]u8 = undefined;
        const n = linux.pread(fd, &buf, buf.len, 0);
        if (linux.errno(n) != .SUCCESS) return null;
        return std.fmt.parseInt(u64, std.mem.trim(u8, buf[0..n], " \n"), 10) catch null;
    }

    pub fn close(p: Peak) void {
        if (p.fd) |fd| _ = linux.close(fd);
    }
};

/// What the peak line begins with, per step or cumulative (`peakText`); the replay of a cached step
/// has no such line (the runner writes it for a step that ran, outside the step's recorded log).
const peak_per_step = "this step's memory peak was";
const peak_so_far = "the job's memory peak so far (this kernel cannot reset it per step) is";

/// Whether `line` is the runner's memory-peak line, as `peakText` writes it: a diagnostic about one
/// execution, not step output.
pub fn isPeakLine(line: []const u8) bool {
    const at = std.mem.indexOf(u8, line, "Native steps: ") orelse return false;
    const rest = line[at + "Native steps: ".len ..];
    return std.mem.startsWith(u8, rest, peak_per_step) or std.mem.startsWith(u8, rest, peak_so_far);
}

/// The log line for a step's memory peak, null when there is none (`Peak.bytes`). `limit`: the
/// job's `memory.max`, null for none.
pub fn peakText(arena: Allocator, peak: ?u64, limit: ?u64, reset: bool) !?[]const u8 {
    const b = peak orelse return null;
    const mb = b >> 20;
    const of: []const u8 = if (limit) |l|
        try std.fmt.allocPrint(arena, " of the job's {f} limit", .{admission.gb(l >> 20)})
    else
        " (the job has no memory limit)";
    return try std.fmt.allocPrint(arena, "Native steps: {s} {d} MB{s}", .{
        if (reset) peak_per_step else peak_so_far,
        mb,
        of,
    });
}

test "native cgroup: the step's memory peak line says per step or so far, and nothing without a peak" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expectEqual(@as(?[]const u8, null), try peakText(arena, null, 4 << 30, true));
    try std.testing.expectEqualStrings(
        "Native steps: this step's memory peak was 2410 MB of the job's 4.5 GB limit",
        (try peakText(arena, 2410 << 20, 4608 << 20, true)).?,
    );
    const so_far = (try peakText(arena, 300 << 20, null, false)).?;
    try std.testing.expect(std.mem.indexOf(u8, so_far, "peak so far") != null);
    try std.testing.expect(std.mem.indexOf(u8, so_far, "300 MB (the job has no memory limit)") != null);
}

test "native cgroup: Peak reads a file's value and reports none for a missing one" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try std.testing.expectEqual(@as(?u64, null), Peak.open(dir).read());
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.peak", .data = "209715200\n" });
    const p = Peak.open(dir);
    defer p.close();
    // A plain file takes the write, as a 6.12 kernel's does.
    try std.testing.expect(p.reset);
}

test "native cgroup: Peak without a resettable file keeps the descriptor and reads the job's peak" {
    // /proc/self/oom_score is a number nobody can write, as `memory.peak` is before Linux 6.12:
    // opened for writing (root) or only for reading, the write fails, so the peak is not the step's.
    const p = Peak.openFile("/proc/self/oom_score");
    defer p.close();
    try std.testing.expect(p.fd != null);
    try std.testing.expect(!p.reset);
    try std.testing.expect(p.read() != null);
    // A directory cannot be read as a number: no peak, not a wrong one.
    const d = Peak.openFile("/proc/self");
    defer d.close();
    try std.testing.expectEqual(@as(?u64, null), d.read());
    // Nothing at all: no descriptor, no line.
    const none = Peak.openFile("/proc/self/no-such-file");
    try std.testing.expect(none.fd == null);
    try std.testing.expect(!none.reset);
    try std.testing.expectEqual(@as(?u64, null), none.read());
    try std.testing.expect(isPeakLine("[job 0 step 1 stdout] Native steps: this step's memory peak was 3 MB of the job's 6.9 GB limit"));
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    for ([_]bool{ true, false }) |reset|
        try std.testing.expect(isPeakLine((try peakText(a.allocator(), 5 << 20, null, reset)).?));
    try std.testing.expect(!isPeakLine("Native steps: Not replayed: the script changed"));
}

/// Which limit an OOM kill in a job came from: `memory.events` counts `oom_kill` where the process
/// was, and `oom` where the limit ran out. A kill for the machine's memory, or a limit above the
/// jobs' parent, counts no `oom` here.
pub const Killer = enum {
    job,
    all,
    above,

    pub fn of(before: Usage, now: Usage) Killer {
        if (now.ooms > before.ooms) return .job;
        return if (now.parent_ooms > before.parent_ooms) .all else .above;
    }
};

/// Writes `text` into the cgroup file `dir/file`; the errno.
fn write(arena: Allocator, dir: []const u8, file: []const u8, text: []const u8) linux.E {
    const path = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, file }, 0) catch
        return .NOMEM;
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return linux.errno(fd);
    defer _ = linux.close(@intCast(fd));
    return linux.errno(linux.write(@intCast(fd), text.ptr, text.len));
}

fn readRaw(arena: Allocator, dir: []const u8, file: []const u8, buf: []u8) ?[]u8 {
    const path = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, file }, 0) catch
        return null;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const n = linux.read(@intCast(fd), buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return buf[0..n];
}

fn readIn(io: std.Io, dir: []const u8, name: []const u8, buf: []u8) ![]u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name });
    return std.Io.Dir.cwd().readFile(io, path, buf);
}

const gib: u64 = 1 << 30;

test "native cgroup: a job container's --cpus is written as the job's cpu.max, and no cpu controller is an error" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const job: Job = .{ .dir = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    // A parent that does not give its children the controller: no `cpu.max` there.
    try std.testing.expectError(error.CpuControllerUnavailable, job.limitCpu(arena, 50_000, 100_000));
    try tmp.dir.writeFile(io, .{ .sub_path = "cpu.max", .data = "max 100000\n" });
    try job.limitCpu(arena, 50_000, 100_000);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "50000 100000",
        std.mem.trim(u8, try tmp.dir.readFile(io, "cpu.max", &buf), "\n\x00"),
    );
}

test "native cgroup: --cpu-shares as cpu.weight, and cpuset lists" {
    // The default shares are the default weight; the ends are held to v1's and v2's ranges.
    try std.testing.expectEqual(@as(u32, 100), cpuWeight(1024));
    try std.testing.expectEqual(@as(u32, 50), cpuWeight(512));
    try std.testing.expectEqual(@as(u32, 200), cpuWeight(2048));
    try std.testing.expectEqual(@as(u32, 1), cpuWeight(1));
    try std.testing.expectEqual(@as(u32, 1), cpuWeight(2));
    try std.testing.expectEqual(@as(u32, 10000), cpuWeight(262144));
    try std.testing.expectEqual(@as(u32, 10000), cpuWeight(1 << 40));
    try std.testing.expect(listWithin("0", "0-3"));
    try std.testing.expect(listWithin("1,3", "0-3"));
    try std.testing.expect(listWithin("0-3", "0-3,8"));
    try std.testing.expect(listWithin("2-3,0", "0-3"));
    try std.testing.expect(!listWithin("4", "0-3"));
    try std.testing.expect(!listWithin("0-4", "0-3"));
    try std.testing.expect(!listWithin("0", ""));
    try std.testing.expect(listWithin("8000-9000", "0-10000"));
    try std.testing.expect(listWithin("0-9000", "0-3,4-10000"));
    try std.testing.expect(!listWithin("0-9000", "0-3,5-10000"));
    for ([_][]const u8{ "", ",", "0,", ",0", "3-1", "a", "0-", "-1", "1-2-3", "0 1", "9999999" }) |bad|
        try std.testing.expect(!listWithin(bad, "0-3"));
}

test "native cgroup: all jobs' limit and each job's leave the machine room, on 8 and 30 GiB" {
    // A Pi: a third kept, and a job may have all the rest: razorbill's build (2.4 GB of anonymous
    // memory) well inside it.
    const pi = Limits.compute(.{}, 8 * gib);
    try std.testing.expectEqual(@as(?u64, 8 * gib - 8 * gib / 3), pi.memory_total);
    try std.testing.expectEqual(pi.memory_total, pi.memory_max);
    try std.testing.expect(pi.memory_max.? >= 3 * gib);
    // What a kernel reports of an 8 GB board.
    try std.testing.expect(Limits.compute(.{}, 77 * gib / 10).memory_max.? >= 3 * gib);
    // And under deploy/zig-runner.service's `MemoryMax=90%`, with `self`.
    try std.testing.expect(Limits.compute(.{}, 693 * gib / 100).memory_max.? >= 3 * gib);
    // A 30 GiB laptop: 10 GiB kept whatever the jobs do, where one job could take 22.5 GiB, and
    // several all of it (#367). Swap is off, so that is all they get, one job or several.
    const laptop = Limits.compute(.{}, 30 * gib);
    try std.testing.expectEqual(@as(?u64, 20 * gib), laptop.memory_total);
    try std.testing.expectEqual(@as(?u64, 20 * gib), laptop.memory_max);
    // A VM sized for the runner (zr-rock, 6 GiB): its one job is not held to a share of the 4 GiB.
    const vm = Limits.compute(.{}, 6 * gib);
    try std.testing.expectEqual(vm.memory_total, vm.memory_max);
    try std.testing.expect(!laptop.swap);
    // Small and large: half at the least, 12 GiB kept at the most, and never more than the total.
    try std.testing.expectEqual(@as(?u64, 1 * gib), Limits.compute(.{}, 2 * gib).memory_total);
    try std.testing.expectEqual(@as(?u64, 2 * gib), Limits.compute(.{}, 4 * gib).memory_total);
    try std.testing.expectEqual(@as(?u64, 116 * gib), Limits.compute(.{}, 128 * gib).memory_total);
    for ([_]u64{ gib / 2, gib, 2 * gib, 8 * gib, 30 * gib, 128 * gib, 1024 * gib }) |m| {
        const l = Limits.compute(.{}, m);
        try std.testing.expect(l.memory_max.? <= l.memory_total.?);
        try std.testing.expect(l.memory_total.? < m);
    }
    // Memory that cannot be read is still a bound.
    try std.testing.expectEqual(@as(?u64, 2 * gib), Limits.compute(.{}, null).memory_total);
    // Processes too: four jobs' worth by default.
    try std.testing.expectEqual(@as(?u32, default_pids_max), pi.pids_max);
    try std.testing.expectEqual(@as(?u32, 4 * default_pids_max), pi.pids_total);
}

test "native cgroup: what the operator sets wins, and 0 is no limit" {
    // A job's limit under the default total leaves the total.
    const set = Limits.compute(.{ .memory_max_mb = 512, .pids_max = 64 }, 30 * gib);
    try std.testing.expectEqual(@as(?u64, 512 << 20), set.memory_max);
    try std.testing.expectEqual(@as(?u64, 20 * gib), set.memory_total);
    try std.testing.expectEqual(@as(?u32, 64), set.pids_max);
    try std.testing.expectEqual(@as(?u32, 256), set.pids_total);
    // One above it is honoured, the total raised with it.
    const big = Limits.compute(.{ .memory_max_mb = 28 * 1024 }, 30 * gib);
    try std.testing.expectEqual(@as(?u64, 28 * gib), big.memory_max);
    try std.testing.expectEqual(@as(?u64, 28 * gib), big.memory_total);
    // A total is the default job's too, and is kept to even under a job's limit above it.
    const total = Limits.compute(.{ .memory_total_mb = 3 * 1024 }, 30 * gib);
    try std.testing.expectEqual(@as(?u64, 3 * gib), total.memory_total);
    try std.testing.expectEqual(@as(?u64, 3 * gib), total.memory_max);
    const both = Limits.compute(.{ .memory_max_mb = 4096, .memory_total_mb = 2048 }, 30 * gib);
    try std.testing.expectEqual(@as(?u64, 4 * gib), both.memory_max);
    try std.testing.expectEqual(@as(?u64, 2 * gib), both.memory_total);
    // 0: no limit, and none on all jobs either, unless a total is set.
    const off = Limits.compute(.{ .memory_max_mb = 0, .pids_max = 0 }, 30 * gib);
    try std.testing.expect(off.memory_max == null and off.pids_max == null);
    try std.testing.expect(off.memory_total == null and off.pids_total == null);
    const no_total = Limits.compute(.{ .memory_total_mb = 0 }, 30 * gib);
    try std.testing.expect(no_total.memory_total == null);
    try std.testing.expectEqual(@as(?u64, 20 * gib), no_total.memory_max);
    const job_off = Limits.compute(.{ .memory_max_mb = 0, .memory_total_mb = 1024 }, 30 * gib);
    try std.testing.expect(job_off.memory_max == null);
    try std.testing.expectEqual(@as(?u64, 1 * gib), job_off.memory_total);
    try std.testing.expect(Limits.compute(.{ .swap = true }, 8 * gib).swap);
}

test "native cgroup: the tightest limit above the parent counts, the parent's own does not" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "unit/slice/jobs");
    const mount = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const jobs = try std.fmt.allocPrint(arena, "{s}/unit/slice/jobs", .{mount});
    const machine = memTotal(io);
    // No limit anywhere: the machine's memory.
    try std.testing.expectEqual(machine, memoryUnder(io, mount, jobs));
    try std.testing.expectEqual(machine, memoryUnder(io, mount, null));
    // The parent's own, written from this number, must not shrink it job after job.
    try tmp.dir.writeFile(io, .{ .sub_path = "unit/slice/jobs/memory.max", .data = "4096\n" });
    try std.testing.expectEqual(machine, memoryUnder(io, mount, jobs));
    // A `max` is no limit; the mount itself is one in a cgroup namespace.
    try tmp.dir.writeFile(io, .{ .sub_path = "unit/slice/memory.max", .data = "max\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "unit/memory.max", .data = "8388608\n" });
    try std.testing.expectEqual(@as(?u64, 8 << 20), memoryUnder(io, mount, jobs));
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = "4194304\n" });
    try std.testing.expectEqual(@as(?u64, 4 << 20), memoryUnder(io, mount, jobs));
}

/// A parent's files as the kernel keeps them, for `limitAll`, with room to be written over. Its
/// `cgroup.stat` says whether jobs have cgroups under it.
fn writeParent(t: *std.testing.TmpDir, swap: ?[]const u8, jobs: bool) !void {
    const io = std.testing.io;
    for ([_][]const u8{ "memory.max", "memory.high", "pids.max" }) |f|
        try t.dir.writeFile(io, .{ .sub_path = f, .data = "max\n\n\n\n\n\n\n\n\n\n\n\n" });
    if (swap) |text| try t.dir.writeFile(io, .{ .sub_path = "memory.swap.max", .data = text });
    try t.dir.writeFile(io, .{
        .sub_path = "cgroup.stat",
        .data = if (jobs) "nr_descendants 2\nnr_dying_descendants 0\n" else "nr_descendants 0\n",
    });
}

test "native cgroup: a job container's --memory is written as the job's memory.max, and memory.high just under it" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeParent(&tmp, null, false);
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.high", .data = "max\n\n\n\n\n\n\n\n\n\n\n\n" });
    const job: Job = .{ .dir = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    try job.lowerMemory(arena, 128 << 20);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "134217728",
        std.mem.trim(u8, try tmp.dir.readFile(io, "memory.max", &buf), "\n\x00"),
    );
    try std.testing.expectEqualStrings(
        "125829120",
        std.mem.trim(u8, try tmp.dir.readFile(io, "memory.high", &buf), "\n\x00"),
    );
}

test "native cgroup: the gate's memory.high for a job with swap is capped at the reclaim point under memory.max" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeParent(&tmp, null, false);
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = "536870912\n" });
    const job: Job = .{ .dir = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    // 1 GiB of estimate under a 512 MiB limit: 496 MiB.
    try std.testing.expectEqual(reclaimHigh(512 << 20), try job.setHigh(arena, io, 1 << 30));
    // Under it, the estimate stands.
    try std.testing.expectEqual(@as(u64, 256 << 20), try job.setHigh(arena, io, 256 << 20));
}

test "native cgroup: a job's memory.high for reclaim is 16 MiB under its memory.max, or 1/16 of a small one" {
    try std.testing.expectEqual(@as(u64, 240 << 20), reclaimHigh(256 << 20));
    try std.testing.expectEqual(@as(u64, (64 << 30) - (16 << 20)), reclaimHigh(64 << 30));
    try std.testing.expectEqual(@as(u64, 60 << 20), reclaimHigh(64 << 20));
    // 5.7 GB, not on a MiB: under it by 16 MiB, rounded down to a page.
    const odd: u64 = 5_724_000_256;
    try std.testing.expect(reclaimHigh(odd) % 4096 == 0);
    try std.testing.expect(odd - reclaimHigh(odd) >= 16 << 20 and odd - reclaimHigh(odd) < (16 << 20) + 4096);
}

test "native cgroup: every job's start holds all jobs to their limits on the parent" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // Without swap accounting there is no file: the memory is bounded all the same.
    try writeParent(&tmp, null, false);
    const limits = Limits.compute(.{ .memory_total_mb = 1024 }, 30 * gib);
    const no_account = try limitAll(arena, io, dir, limits);
    try std.testing.expect(!no_account.accounted and !no_account.kept);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings(
        "1073741824",
        std.mem.trim(u8, try tmp.dir.readFile(io, "memory.max", &buf), "\n"),
    );
    try std.testing.expectEqualStrings(
        "32768",
        std.mem.trim(u8, try tmp.dir.readFile(io, "pids.max", &buf), "\n"),
    );
    // And the reclaim point under it, as under each job's (#867).
    try std.testing.expectEqualStrings(
        "1056964608",
        std.mem.trim(u8, try tmp.dir.readFile(io, "memory.high", &buf), "\n"),
    );
    // With it, swap is off unless the operator allows it.
    try writeParent(&tmp, "max\n", false);
    const no_swap = try limitAll(arena, io, dir, limits);
    try std.testing.expect(no_swap.accounted and !no_swap.swap);
    const off_swap = try tmp.dir.readFile(io, "memory.swap.max", &buf);
    try std.testing.expectEqualStrings("0", off_swap[0..1]);
    var allowed = limits;
    allowed.swap = true;
    try writeParent(&tmp, "0\n\n\n\n", false);
    try std.testing.expect((try limitAll(arena, io, dir, allowed)).swap);
    const on_swap = try tmp.dir.readFile(io, "memory.swap.max", &buf);
    try std.testing.expectEqualStrings("max", on_swap[0..3]);
    // The operator's no limit takes an old limit away, with no job there.
    try writeParent(&tmp, "0\n", false);
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = "4096\n" });
    const off = try limitAll(arena, io, dir, Limits.compute(.{
        .memory_total_mb = 0,
        .pids_max = 0,
    }, 30 * gib));
    try std.testing.expect(off.memory == null and off.pids == null and !off.kept);
    try std.testing.expectEqualStrings("max", (try tmp.dir.readFile(io, "memory.max", &buf))[0..3]);
    try std.testing.expectEqualStrings("max", (try tmp.dir.readFile(io, "memory.high", &buf))[0..3]);
    // A parent that takes no limit is not one to run jobs under.
    try tmp.dir.deleteFile(io, "memory.max");
    try std.testing.expectError(error.TotalMemoryLimitFailed, limitAll(arena, io, dir, limits));
}

test "native cgroup: under jobs, all jobs' limits only tighten, and only as far as is in use" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var buf: [32]u8 = undefined;
    // Another pool's jobs run under 2 GiB, holding 1.5, and no swap. Empty cgroups count: jobs
    // between steps have no process there.
    const theirs = "2147483648\n";
    try writeParent(&tmp, "0\n", true);
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = theirs });
    try tmp.dir.writeFile(io, .{ .sub_path = "pids.max", .data = "32768\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.current", .data = "1610612736\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pids.current", .data = "100\n" });
    // Lower than they hold would kill them, and no limit or a higher one would take theirs away:
    // none is written, and the job is told what stands.
    for ([_]Config{
        .{ .memory_total_mb = 1024 },
        .{ .memory_max_mb = 0 },
        .{ .memory_total_mb = 4096 },
    }) |other| {
        const all = try limitAll(arena, io, dir, Limits.compute(other, 30 * gib));
        try std.testing.expect(all.kept);
        try std.testing.expectEqual(@as(?u64, 2 * gib), all.memory);
        try std.testing.expectEqualStrings(theirs, try tmp.dir.readFile(io, "memory.max", &buf));
        // The reclaim point follows the limit that stands: it kills nothing.
        try std.testing.expectEqual(@as(?u64, reclaimHigh(2 * gib)), admission.readCgroupBytes(io, dir, "memory.high"));
    }
    // The same limits, rounded down to a page by the kernel, are no difference.
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = "2147434496\n" });
    const rounded = Limits.compute(.{ .memory_total_mb = 2048 }, 30 * gib);
    const same = try limitAll(arena, io, dir, rounded);
    try std.testing.expect(!same.kept);
    // Above what they hold, it ends nothing: a job does not run under no total, or a looser one,
    // for an older runner's job beside it.
    try writeParent(&tmp, "max\n", true);
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.current", .data = "1610612736\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pids.current", .data = "100\n" });
    const tight = try limitAll(arena, io, dir, rounded);
    try std.testing.expect(!tight.kept and !tight.swap);
    try std.testing.expectEqual(@as(?u64, 2 * gib), tight.memory);
    try std.testing.expectEqualStrings("2147483648", std.mem.trim(u8, try tmp.dir.readFile(
        io,
        "memory.max",
        &buf,
    ), "\n"));
    const swap = try tmp.dir.readFile(io, "memory.swap.max", &buf);
    try std.testing.expectEqualStrings("0", swap[0..1]);
}

test "native cgroup: a job without children has its steps and services in its own cgroup" {
    const j: Job = .{ .dir = "/sys/fs/cgroup/x/jobs/j" };
    try std.testing.expectEqualStrings(j.dir, j.stepsDir());
    try std.testing.expectEqualStrings(j.dir, j.servicesDir());
    const split_job: Job = .{ .dir = j.dir, .steps_dir = "a/steps", .services_dir = "a/services" };
    try std.testing.expectEqualStrings("a/steps", split_job.stepsDir());
    try std.testing.expectEqualStrings("a/services", split_job.servicesDir());
}

test "native cgroup: the steps' cgroup kills as a group, the services' does not, and both go" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = top }).remove(arena, io);
    ensure(arena, top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = 1 << 30, .pids_max = 64, .memory_total = 1 << 30 };
    const job = try Job.make(arena, io, top, "oom-group", set);
    var buf: [64]u8 = undefined;
    // Best effort in `Job.make`, but every kernel the tests run on (4.19 and later) has the flag.
    const steps = job.steps_dir orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("1\n", try readIn(io, steps, "memory.oom.group", &buf));
    const services = job.services_dir orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0\n", try readIn(io, services, "memory.oom.group", &buf));
    // Only the job's own limits, which both children count towards.
    const held = admission.readCgroupBytes(io, job.dir, "memory.max");
    try std.testing.expectEqual(@as(?u64, 1 << 30), held);
    // And the point under it where the kernel starts to reclaim the job's page cache (#867).
    try std.testing.expectEqual(@as(?u64, reclaimHigh(1 << 30)), admission.readCgroupBytes(io, job.dir, "memory.high"));
    job.remove(arena, io);
    for ([_][]const u8{ steps, services, job.dir }) |gone|
        try std.testing.expectError(error.FileNotFound, readIn(io, gone, "cgroup.procs", &buf));
}

test "native cgroup: a removal that is not whole says so, and one that is shows every process gone" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // Where the kernel's refusal is a directory that is not empty: nothing is removed, and the
    // caller is told (a cgroup that still holds a process is refused as `BUSY`).
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const busy = try std.fmt.allocPrint(arena, "{s}/busy", .{top});
    try std.Io.Dir.cwd().createDirPath(io, busy);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/left", .{busy}), .data = "" });
    try std.testing.expect(!(Job{ .dir = busy }).removed(arena, io));
    const empty = try std.fmt.allocPrint(arena, "{s}/empty", .{top});
    try std.Io.Dir.cwd().createDirPath(io, empty);
    try std.testing.expect((Job{ .dir = empty }).removed(arena, io));
    try std.testing.expect((Job{ .dir = empty }).removed(arena, io));
    if (linux.geteuid() != 0) return error.SkipZigTest;
    // A real job with a process left in it: killed, and the cgroup gone only once it has exited.
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const cg_top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = cg_top }).remove(arena, io);
    ensure(arena, cg_top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = 1 << 30, .pids_max = 64, .memory_total = 1 << 30 };
    const job = try Job.make(arena, io, cg_top, "left-over", set);
    var child = try std.process.spawn(io, .{ .argv = &.{ "sleep", "60" } });
    defer child.kill(io);
    const pid = try std.fmt.allocPrint(arena, "{d}", .{child.id.?});
    try std.testing.expect(write(arena, job.stepsDir(), "cgroup.procs", pid) == .SUCCESS);
    try std.testing.expect(job.removed(arena, io));
    var buf: [64]u8 = undefined;
    try std.testing.expectError(error.FileNotFound, readIn(io, job.dir, "cgroup.procs", &buf));
}

test "native cgroup: a job between steps has nothing in its cgroup, and still counts" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = top }).remove(arena, io);
    ensure(arena, top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = null, .pids_max = null, .memory_total = 1 << 30 };
    const job = try Job.make(arena, io, top, "between-steps", set);
    defer job.remove(arena, io);
    try std.testing.expect(!job.all.kept);
    // No process anywhere under it, and a pool set to no limit must not take the limit away.
    var buf: [64]u8 = undefined;
    const events = try readIn(io, top, "cgroup.events", &buf);
    try std.testing.expectEqual(@as(?u64, 0), admission.parseStat(events, "populated"));
    const off: Limits = .{ .memory_max = null, .pids_max = null };
    const all = try limitAll(arena, io, top, off);
    try std.testing.expect(all.kept);
    try std.testing.expectEqual(@as(?u64, 1 << 30), all.memory);
}

test "native cgroup: all jobs' limit is blamed by the parent's own events, not a neighbour's" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "job");
    // A neighbour's own limit ran out: it counts in the parent's `memory.events`, not in `.local`.
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.events", .data = "oom 3\noom_kill 3\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "memory.events.local",
        .data = "oom 0\noom_kill 0\n",
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const j: Job = .{ .dir = try std.fmt.allocPrint(arena, "{s}/job", .{dir}) };
    try std.testing.expectEqual(@as(u64, 0), j.usage(io).parent_ooms);
    try tmp.dir.writeFile(io, .{
        .sub_path = "memory.events.local",
        .data = "oom 2\noom_kill 0\n",
    });
    try std.testing.expectEqual(@as(u64, 2), j.usage(io).parent_ooms);
}

test "native cgroup: a kill is put down to the limit that ran out, or to what is above them" {
    const before: Usage = .{
        .working_set_mb = null,
        .peak_mb = null,
        .oom_kills = 1,
        .ooms = 1,
        .parent_ooms = 3,
        .pids_max_hits = 0,
    };
    var now = before;
    now.oom_kills = 2;
    try std.testing.expectEqual(Killer.above, Killer.of(before, now));
    now.parent_ooms = 4;
    try std.testing.expectEqual(Killer.all, Killer.of(before, now));
    now.ooms = 2;
    try std.testing.expectEqual(Killer.job, Killer.of(before, now));
}

test "native cgroup: only a root runner at the root of a cgroup namespace looks for itself" {
    try std.testing.expect(isRootCgroup("0::/\n"));
    try std.testing.expect(!isRootCgroup("0::/system.slice/zr.service\n"));
    try std.testing.expect(!isRootCgroup(""));
}

test "native cgroup: root at a namespace's root takes `self` when the default parent cannot be made" {
    // As a container's runner does, in a child in a cgroup and a cgroup namespace of the test's,
    // so that nothing else is moved.
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-ns-{s}", .{ mount_point, &hex });
    const ns = try std.fmt.allocPrint(arena, "{s}/ns", .{top});
    defer {
        for ([_][]const u8{ "runner", "jobs" }) |leaf| (Job{
            .dir = std.fmt.allocPrint(arena, "{s}/{s}", .{ ns, leaf }) catch ns,
        }).remove(arena, io);
        (Job{ .dir = ns }).remove(arena, io);
        (Job{ .dir = top }).remove(arena, io);
    }
    // Where no cgroup can be made under the root, as in a container of its own, it cannot be done.
    ensure(arena, top) catch return error.SkipZigTest;
    try mkdir(arena, ns);
    const forked = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(forked));
    if (forked == 0) linux.exit(autoSelfChild(arena, io, ns));
    var status: i32 = 0;
    const pid = std.math.cast(linux.pid_t, forked) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(forked, linux.waitpid(pid, &status, 0));
    // The step of `autoSelfChild` that failed, or 0.
    try std.testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(@bitCast(status)));
}

fn autoSelfChild(arena: Allocator, io: std.Io, ns: []const u8) u8 {
    if (write(arena, ns, "cgroup.procs", "0") != .SUCCESS) return 1;
    if (linux.errno(linux.unshare(linux.CLONE.NEWNS | linux.CLONE.NEWCGROUP)) != .SUCCESS) return 2;
    if (linux.errno(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS)
        return 3;
    // Over the old mount it would be the same one, and refused: EBUSY.
    _ = linux.umount2(mount_point, linux.MNT.DETACH);
    if (linux.errno(linux.mount("none", mount_point, "cgroup2", 0, 0)) != .SUCCESS) return 4;
    if (!atNamespaceRoot(io)) return 5;
    const found = resolve(arena, io, "") catch return 8;
    if (found == .none) {
        std.debug.print("{s}\n", .{found.none});
        return 6;
    }
    if (!std.mem.eql(u8, found.dir, mount_point ++ "/jobs")) return 7;
    // It moved itself to the leaf, and left no default parent behind.
    var buf: [128]u8 = undefined;
    const procs = readIn(io, mount_point ++ "/runner", "cgroup.procs", &buf) catch return 8;
    if (procs.len == 0) return 9;
    if (linux.errno(linux.access(default_parent, 0)) == .SUCCESS) return 10;
    return 0;
}

test "native cgroup: no swap, or nowhere to swap to, is no use for memory.high" {
    const io = std.testing.io;
    try std.testing.expect(!canSwap(.{ .swap = false }, io, null));
    // Without swap accounting, for the first job of a parent and those after it alike.
    try std.testing.expect(!canSwap(.{ .swap = true, .accounted = false }, io, null));
    const total = meminfo(io, "SwapTotal:") orelse 0;
    const free = meminfo(io, "SwapFree:") orelse 0;
    try std.testing.expectEqual(swapRoom(total, free, null), canSwap(.{ .swap = true }, io, null));
}

test "native cgroup: memory.high needs swap that can be reclaimed into now" {
    const gb: u64 = 1 << 30;
    // No swap at all.
    try std.testing.expect(!swapRoom(0, 0, null));
    try std.testing.expect(!swapRoom(0, 0, gb));
    // Swap there, and full.
    try std.testing.expect(!swapRoom(8 * gb, 0, null));
    try std.testing.expect(!swapRoom(8 * gb, swap_floor - 1, gb));
    // Enough free: the floor, or a small allowance.
    try std.testing.expect(swapRoom(8 * gb, swap_floor, null));
    try std.testing.expect(swapRoom(8 * gb, swap_floor, 1024 * gb));
    try std.testing.expect(swapRoom(8 * gb, 100 << 20, 100 << 20));
    try std.testing.expect(!swapRoom(8 * gb, 99 << 20, 100 << 20));
}

test "native cgroup: the kernel's most processes is as much as is asked for" {
    const huge = Limits.compute(.{ .pids_max = 2 << 20 }, 8 * gib);
    try std.testing.expectEqual(@as(?u32, 2 << 20), huge.pids_max);
    try std.testing.expectEqual(@as(?u32, 4 << 20), huge.pids_total);
    const over = Limits.compute(.{ .pids_max = 8 << 20 }, 8 * gib);
    try std.testing.expectEqual(@as(?u32, 4 << 20), over.pids_max);
    try std.testing.expectEqual(@as(?u32, 4 << 20), over.pids_total);
}

test "native cgroup: a parent must be a cgroup's path, through no dot directory" {
    try std.testing.expect(within("/sys/fs/cgroup/zig-runner"));
    try std.testing.expect(within("/sys/fs/cgroup/system.slice/zr.service/jobs"));
    try std.testing.expect(!within("/sys/fs/cgroup"));
    try std.testing.expect(!within("/sys/fs/cgroup/"));
    try std.testing.expect(!within("/sys/fs/cgroup/../../etc"));
    try std.testing.expect(!within("/sys/fs/cgroup/a//b"));
    try std.testing.expect(!within("/tmp/x"));
}

test "native cgroup: none is none, and the answer is kept per setting" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const p = try parent(a.allocator(), std.testing.io, "none");
    try std.testing.expectEqualStrings("RUNNER_NATIVE_CGROUP=none", p.none);
    const bad = try parent(a.allocator(), std.testing.io, "/etc");
    try std.testing.expect(bad == .none);
}

test "native cgroup: a job's priority is its cpu.weight, io.weight and memory.low" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "cpu.weight", "io.weight", "memory.low" }) |f|
        try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "0\n\n\n\n\n\n\n" });
    const job: Job = .{ .dir = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    const done = job.limitPriority(arena, priority.high, 300 << 20);
    try std.testing.expect(done.cpu and done.io and done.memory);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("300", std.mem.trim(u8, try tmp.dir.readFile(io, "cpu.weight", &buf), "\n\x00"));
    try std.testing.expectEqualStrings("default 300", std.mem.trim(u8, try tmp.dir.readFile(io, "io.weight", &buf), "\n\x00"));
    try std.testing.expectEqualStrings("314572800", std.mem.trim(u8, try tmp.dir.readFile(io, "memory.low", &buf), "\n\x00"));
}

fn busyTicks(arena: Allocator, io: std.Io, pid: std.posix.pid_t) !u64 {
    const path = try std.fmt.allocPrint(arena, "/proc/{d}/stat", .{pid});
    var buf: [1024]u8 = undefined;
    const text = try std.Io.Dir.cwd().readFile(io, path, &buf);
    // utime is the 14th field, counted after the `)` that ends the command's name.
    var it = std.mem.tokenizeScalar(u8, text[std.mem.lastIndexOfScalar(u8, text, ')').? + 1 ..], ' ');
    var n: usize = 0;
    while (it.next()) |f| : (n += 1) if (n == 11) return try std.fmt.parseInt(u64, f, 10);
    return error.TestUnexpectedResult;
}

test "native cgroup: under pressure the lower job's steps are frozen and use no CPU, the higher job's go on, and the pause ends" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = top }).remove(arena, io);
    ensure(arena, top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = 1 << 30, .pids_max = 64, .memory_total = 1 << 30 };
    const hi = try Job.make(arena, io, top, "hi", set);
    const lo = try Job.make(arena, io, top, "lo", set);
    const lo_done = lo.limitPriority(arena, priority.low, 0);
    const hi_done = hi.limitPriority(arena, priority.high, 64 << 20);
    // The cpu controller is the one that must be there; io depends on the host's scheduler.
    try std.testing.expect(lo_done.cpu and hi_done.cpu);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("300\n", try readIn(io, hi.dir, "cpu.weight", &buf));
    try std.testing.expectEqualStrings("35\n", try readIn(io, lo.dir, "cpu.weight", &buf));
    var slots: [2]admission.Admission.Slot = undefined;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = "some avg10=50.00 avg60=0.00 avg300=0.00 total=0\n" });
    const pressure = try std.fmt.allocPrint(arena, "{s}/pressure", .{try tmp.dir.realPathFileAlloc(io, ".", arena)});
    var pool: admission.Admission = .init(io, .{ .priority = .{ .freeze = true } }, &slots);
    pool.paths.pressure = pressure;
    const now_ms = std.Io.Clock.awake.now(io).toMilliseconds();
    for (&slots, [_]Job{ hi, lo }, [_]u8{ priority.high, priority.low }) |*s, j, level| {
        s.* = .{ .started_ms = now_ms, .native = true, .level = level, .est_mb = 64 };
        @memcpy(s.cgroup_buf[0..j.dir.len], j.dir);
        s.cgroup_len = j.dir.len;
    }
    var spin: [2]std.process.Child = undefined;
    for (&spin, [_]Job{ hi, lo }) |*c, j| {
        c.* = try std.process.spawn(io, .{ .argv = &.{ "sh", "-c", "while :; do :; done" } });
        const pid = try std.fmt.allocPrint(arena, "{d}", .{c.id.?});
        try std.testing.expect(write(arena, j.stepsDir(), "cgroup.procs", pid) == .SUCCESS);
    }
    defer for (&spin) |*c| c.kill(io);
    // The tick freezes the lower job's steps.
    pool.tick();
    try std.testing.expect(slots[1].paused and !slots[0].paused);
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    try std.testing.expect(std.mem.indexOf(u8, try readIn(io, lo.stepsDir(), "cgroup.events", &buf), "frozen 1") != null);
    const lo_before = try busyTicks(arena, io, spin[1].id.?);
    const hi_before = try busyTicks(arena, io, spin[0].id.?);
    io.sleep(.fromMilliseconds(600), .awake) catch {};
    try std.testing.expectEqual(lo_before, try busyTicks(arena, io, spin[1].id.?));
    try std.testing.expect(try busyTicks(arena, io, spin[0].id.?) > hi_before);
    // Calm again: it goes on and runs.
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" });
    pool.tick();
    try std.testing.expect(!slots[1].paused);
    io.sleep(.fromMilliseconds(600), .awake) catch {};
    try std.testing.expect(try busyTicks(arena, io, spin[1].id.?) > lo_before);
    // The job's own cgroup was never frozen, nor was anything outside the steps.
    try std.testing.expect(std.mem.indexOf(u8, try readIn(io, lo.dir, "cgroup.events", &buf), "frozen 0") != null);
}

test "native cgroup: a job's directory left frozen is thawed when it is made again" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = top }).remove(arena, io);
    ensure(arena, top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = 1 << 30, .pids_max = 64, .memory_total = 1 << 30 };
    const first = try Job.make(arena, io, top, "left", set);
    // A runner that died while the job was paused leaves its steps frozen (and the job's own).
    try std.testing.expect(write(arena, first.stepsDir(), "cgroup.freeze", "1") == .SUCCESS);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("1\n", try readIn(io, first.stepsDir(), "cgroup.freeze", &buf));
    // The next job under that name reuses the directory, and finds it thawed.
    const second = try Job.make(arena, io, top, "left", set);
    try std.testing.expectEqualStrings("0\n", try readIn(io, second.stepsDir(), "cgroup.freeze", &buf));
    try std.testing.expectEqualStrings("0\n", try readIn(io, second.dir, "cgroup.freeze", &buf));
}

test "native cgroup: an explicit --cpu-shares weight is written after the priority's, and so wins" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const top = try std.fmt.allocPrint(arena, "{s}/zig-runner-test-{s}", .{ mount_point, &hex });
    defer (Job{ .dir = top }).remove(arena, io);
    ensure(arena, top) catch return error.SkipZigTest;
    const set: Limits = .{ .memory_max = 1 << 30, .pids_max = 64, .memory_total = 1 << 30 };
    const j = try Job.make(arena, io, top, "weighted", set);
    // The level's default weight first (set-up, `Backend.prioritize`), then the job's own flag
    // (`readContainerOptions`): 512 shares are weight 50, whatever the level.
    try std.testing.expect(j.limitPriority(arena, priority.high, 0).cpu);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("300\n", try readIn(io, j.dir, "cpu.weight", &buf));
    try j.limitWeight(arena, cpuWeight(512));
    try std.testing.expectEqualStrings("50\n", try readIn(io, j.dir, "cpu.weight", &buf));
}
