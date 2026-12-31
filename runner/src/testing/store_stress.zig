//! The layer store under load (`Store.zig`): several processes share one store, as a pool's runners
//! do, each running jobs whose steps hit overlapping keys and Dockerfile builds whose layers
//! overlap (`layers.zig`), under a cap so small that eviction runs after nearly every job. The
//! workers are this test binary again, each running only the worker
//! test (`worker_test`) through the test runner's own protocol (`--listen=-`).
//!
//! What must hold, checked while they run and once they stopped:
//!
//!   - a replayed step's log is the live log of the run that stored it, line for line, and its
//!     file commands that run's (each live run prints a nonce of its own, sets it in $GITHUB_ENV
//!     and writes it into its layer; a final step that always runs reads both back);
//!   - no job sees a layer evicted or half published: the files a job's layers hold are there,
//!     whole, until it ends (the final step's reads, each build's tree read before and after it
//!     is held a while);
//!   - every published entry is whole whenever it is looked at: its meta, its record's lengths
//!     and sha256s, its tree's bytes (`Store.checkEntry`);
//!   - no key runs in two jobs at once (each step marks itself running in a shared directory);
//!     on a root runner the jobs are in different slots, with one key for all (canonical ids);
//!   - no fd or lock outlives a job in a worker, and a store that works logs no warning;
//!   - no job loses a cache volume it holds (`evict.zig`): each worker's volume jobs write a nonce
//!     into the tool cache and find it a step later, with other jobs' ends evicting every volume no
//!     job holds, and a volume evicted is an empty one to the next job. Each also leaves there what
//!     a hostile job would: a FIFO where a size or a lock of a volume inside it goes, a symlink to a
//!     file outside (`canary`, which must stay as it is), a deep chain of directories; a pass that
//!     hung or followed one fails here;
//!   - no job loses a tree it holds: each worker's tree jobs make or find a rootfs under the keys
//!     they share (`oci.Store.ensure`) and read it whole, held a while, as a job's mounts would;
//!   - once all stopped and a last collect ran: no `.tmp-` or `.dead-` entry, no key lock, no
//!     job's directory, the store within its cap and its volumes and trees within theirs.
//!
//! And that it did what it is for (`missing`): steps replayed, keys run again after eviction,
//! volumes and trees evicted between jobs. The workers run until each of those was seen and
//! ZIG_TEST_STORE_STRESS_SECONDS (30) passed, however long a slow machine takes to see them (a
//! fixed time once let a slow arm64 runner see too few jobs); only a store that never does one
//! reaches `ceiling_s`, which fails naming it. ZIG_TEST_STORE_STRESS_PROCS (6) and
//! ZIG_TEST_STORE_STRESS_SEED (random, printed) set the rest; the nightly analysis workflow runs it
//! for longer; 0 seconds skips it, for a machine already loaded (a laptop's pre-push hook).
//! A seed fixes each worker's jobs, builds and pauses; the processes' interleaving
//! and the steps' own nonces and sleeps are the machine's.

comptime {
    @import("only.zig").tests();
}

const std = @import("std");
const Sha256 = @import("../sha256.zig").Sha256;
const builtin = @import("builtin");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const Backend = @import("../native/Backend.zig");
const collector = @import("../native/collector.zig");
const reaper = @import("../native/reaper.zig");
const Store = @import("../native/Store.zig");
const evict = @import("../native/evict.zig");
const layers = @import("../native/layers.zig");
const OciStore = @import("../native/oci/Store.zig");
const job_steps = @import("../steps.zig");
const native_reused_note = @import("../steps/JobLog.zig").native_reused_note;
const sink = @import("../sink.zig");
const job_mod = @import("../job.zig");
const set_up = @import("../steps/set_up.zig");
const testStep = @import("steps.zig").testStep;
const testJob = @import("steps.zig").testJob;
const print = std.fmt.allocPrint;

/// Set in a worker's environment: `root|index|seed|cap`. A worker runs until `<root>/stop` is
/// there, and leaves what it did so far in `<root>/w<index>.stats` after each job.
const worker_env = "ZIG_TEST_STORE_STRESS_WORKER";
/// Set in a worker's environment by the deferred variant.
const defer_env = "ZIG_TEST_STORE_STRESS_DEFER";
const worker_test = "native store under load: one worker (run only by the test above, " ++
    "in a process of its own)";

/// Steps are keyed by their chain: "a", then "ab", then "abc", each a step of its own over the
/// one before it, from this alphabet, so jobs share prefixes and keys (39 chains).
const alphabet = "abc";
const max_depth = 3;
/// How long past ZIG_TEST_STORE_STRESS_SECONDS the workers may take to cover `missing`: far past
/// what a slow machine needs (each worker's first four jobs are one of each kind), so that only a
/// store that never replays or evicts reaches it.
const ceiling_s = 300;
/// Dockerfile build layers, by index.
const builds = 6;
/// A step's layer takes 8-12 KiB, a build's about 60 KiB: the keys' layers together are about
/// three times the cap, so most jobs leave the store over it.
const cap: u64 = 256 * 1024;
/// Volumes evicted as soon as no job holds them: this cap, and no day's grace.
const limits: evict.Limits = .{
    .volumes_max_bytes = 8 * 1024,
    .images_max_bytes = 8 * 1024,
    .min_free_pct = 0,
    .idle_s = 0,
    .remeasure_s = 0,
};

test "native store under load: processes share one store under a small cap" {
    return stress(false);
}

// The jobs' last layers renamed in before their data is on disk (`Store.defer_sync`): a job waiting
// for a key misses the pending layer of the job that ran it and runs the step again, and `collect`
// evicts the pending layers of nothing alive, while the entry checks look at the pending ones. So
// keys do run in two jobs at once, and a lost publish is logged; the rest holds. Half the time.
test "native store under load: with the deferred sync, jobs miss one another's pending layers" {
    return stress(true);
}

fn stress(deferred: bool) !void {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Also whether this machine can run native jobs at all (skipped, or failed under
    // ZIG_RUNNER_REQUIRE_NATIVE=1, when not).
    const cfg = try Backend.testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env = try std.testing.environ.createMap(arena);
    // The deferred sync's run gets half the time, but no less than 10 s (or all of it, when that
    // is less). The workers go on past it until `missing` has nothing to say (#515: 7 volume jobs
    // in 5 s, none of which saw an eviction).
    const budget = try envInt(&env, "ZIG_TEST_STORE_STRESS_SECONDS", 30);
    const seconds = if (deferred) @max((budget + 1) / 2, @min(budget, 10)) else budget;
    if (seconds == 0) {
        std.debug.print("native store under load: skipped (ZIG_TEST_STORE_STRESS_SECONDS=0)\n", .{});
        return error.SkipZigTest;
    }
    const procs = try envInt(&env, "ZIG_TEST_STORE_STRESS_PROCS", 6);
    const seed = try envInt(&env, "ZIG_TEST_STORE_STRESS_SEED", seed: {
        var raw: [4]u8 = undefined;
        io.random(&raw);
        break :seed std.mem.readInt(u32, &raw, .little);
    });
    std.debug.print("native store under load: ZIG_TEST_STORE_STRESS_SEED={d}, {d} processes, " ++
        "{d} s, cap {d} KiB, as {s}\n", .{
        seed,                                           procs, seconds, cap / 1024,
        if (linux.geteuid() == 0) "root" else "a user",
    });

    // Shared with every step at /shared, writable by any job's root (on a root runner, each
    // slot's is another host id).
    for ([_][]const u8{ "shared", "shared/running", "shared/live", "rootfs/shared" }) |d| {
        try tmp.dir.createDirPath(io, d);
        _ = linux.chmod(try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, d }, 0), 0o777);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/overlaps", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/canary", .data = "untouched" });
    const overlaps_z = try std.fmt.allocPrintSentinel(arena, "{s}/shared/overlaps", .{root}, 0);
    _ = linux.chmod(overlaps_z, 0o666);

    // The workers: this binary, asked through the test runner's protocol to run the worker test
    // and then exit (std.zig.Client: a header of tag and body length, then the body).
    const index = for (builtin.test_functions, 0..) |t, i| {
        if (std.mem.endsWith(u8, t.name, worker_test)) break i;
    } else return error.NoWorkerTest;
    const run_test = 5;
    const exit = 0;
    var msgs: [20]u8 = undefined;
    const index32 = std.math.cast(u32, index) orelse return error.TooManyTests;
    for ([_]u32{ run_test, 4, index32, exit, 0 }, 0..) |v, i|
        std.mem.writeInt(u32, msgs[4 * i ..][0..4], v, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "worker.in", .data = &msgs });
    const self = try std.Io.Dir.cwd().realPathFileAlloc(io, "/proc/self/exe", arena);
    const start = std.Io.Clock.real.now(io).toMilliseconds();
    const soak_end = start + @as(i64, seconds) * 1000;
    const ceiling = soak_end + ceiling_s * 1000;
    const children = try arena.alloc(std.process.Child, procs);
    for (children, 0..) |*child, i| {
        var wenv = try env.clone(arena);
        if (deferred) try wenv.put(defer_env, "1");
        const wseed = @as(u64, seed) +% @as(u64, i) *% 0x9e3779b97f4a7c15;
        try wenv.put(worker_env, try print(arena, "{s}|{d}|{d}|{d}", .{ root, i, wseed, cap }));
        const in = try tmp.dir.openFile(io, "worker.in", .{});
        defer in.close(io);
        const err = try tmp.dir.createFile(io, try print(arena, "w{d}.err", .{i}), .{});
        defer err.close(io);
        child.* = try std.process.spawn(io, .{
            .argv = &.{ self, "--listen=-" },
            .environ_map = &wenv,
            .stdin = .{ .file = in },
            .stdout = .ignore,
            .stderr = .{ .file = err },
        });
    }

    // Every published entry checked whole, again and again, while the workers run: until the
    // time asked for passed and they did all the test is for (their `.stats` and `shared/live`,
    // looked at every half second until then), or the ceiling, or a worker ended unasked.
    const s: Store = .{ .root = cfg.store, .max_bytes = cap, .limits = limits };
    var faults: Faults = .{ .arena = arena };
    var peak: u64 = 0;
    var covered = false;
    var looked: i64 = 0;
    while (true) {
        var pass: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer pass.deinit();
        const now = std.Io.Clock.real.now(io).toMilliseconds();
        if (now - looked >= 500) {
            looked = now;
            if (try workerEnded(pass.allocator(), io, children)) break;
            if (!covered) covered = try progress(pass.allocator(), io, root, procs) == null;
        }
        if ((covered and now >= soak_end) or now >= ceiling) break;
        peak = @max(peak, (try checkEntries(pass.allocator(), io, s, &faults)).bytes);
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "stop", .data = "" });
    for (children, 0..) |*child, i| {
        const term = try child.wait(io);
        if (term != .exited or term.exited != 0) try faults.add("worker {d} ended {any}", .{ i, term });
    }

    // What the workers saw and said. The first stderr that says more than its result (a job's
    // log, a crash) is shown.
    var obs: std.ArrayList(u8) = .empty;
    var totals: Stats = .{};
    var told: ?[]const u8 = null;
    for (0..procs) |i| {
        const before = faults.list.items.len;
        const err_text = try tmp.dir.readFileAlloc(io, try print(arena, "w{d}.err", .{i}), arena, .limited(16 << 20));
        // A store that works logs nothing: a layer not published or not removed, a record that
        // cannot be replayed, a lock that cannot be taken are all warnings.
        var lines = std.mem.splitScalar(u8, err_text, '\n');
        while (lines.next()) |l| {
            if (deferred and std.mem.indexOf(u8, l, "kind=layer_not_published err=PublishLost") != null) continue;
            if (std.mem.indexOf(u8, l, "(err)") != null or std.mem.indexOf(u8, l, "(warn)") != null)
                try faults.add("worker {d} logged: {s}", .{ i, l });
        }
        const limit: std.Io.Limit = .limited(64 << 20);
        if (tmp.dir.readFileAlloc(io, try print(arena, "w{d}.result", .{i}), arena, limit)) |result| {
            var rl = std.mem.splitScalar(u8, result, '\n');
            totals.add(try Stats.parse(rl.first()));
            while (rl.next()) |l| if (l.len > 0) try faults.add("worker {d}: {s}", .{ i, l });
            try obs.appendSlice(arena, try tmp.dir.readFileAlloc(io, try print(arena, "w{d}.obs", .{i}), arena, limit));
        } else |_| try faults.add("worker {d} left no result", .{i});
        if (told == null and faults.list.items.len > before) told = err_text[0..@min(err_text.len, 64 << 10)];
    }
    const again = try checkReplays(arena, io, root, obs.items, &faults);
    const canary = try tmp.dir.readFileAlloc(io, "shared/canary", arena, .limited(64));
    if (!std.mem.eql(u8, canary, "untouched")) try faults.add("a file outside the volumes was written: {s}", .{canary});
    const overlaps = try tmp.dir.readFileAlloc(io, "shared/overlaps", arena, .limited(1 << 20));
    if (overlaps.len > 0 and !deferred) try faults.add("keys ran in two jobs at once (chain, nonce):\n{s}", .{overlaps});

    // A last collect, as the last job's would: nothing half made or half removed is left, no key
    // lock and no job's directory, every entry whole and the store within its cap.
    s.collect(arena, io);
    const left = try checkEntries(arena, io, s, &faults);
    if (left.dot > 0) try faults.add("{d} .tmp-/.dead- entries left after a collect", .{left.dot});
    if (left.bytes > cap) try faults.add("{d} bytes stored after a collect, over the cap", .{left.bytes});
    // Measured a volume a pass, so several passes: the last leaves the volumes measured, and under.
    for (0..16) |_| s.collect(arena, io);
    try checkVolumes(arena, io, cfg.store, &faults);
    for ([_][]const u8{ "keys", "jobs" }) |d| {
        var dir = try std.Io.Dir.cwd().openDir(io, try print(arena, "{s}/{s}", .{ cfg.store, d }), .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| try faults.add("left in {s}/: {s}", .{ d, e.name });
    }

    const ran_s = @divTrunc(std.Io.Clock.real.now(io).toMilliseconds() - start, 1000);
    std.debug.print("native store under load: {d} s, {d} jobs ({d} steps run, {d} replayed, " ++
        "{d} keys run again after eviction), {d} builds ({d} found stored), {d} volume jobs " ++
        "({d} found the volume empty), {d} tree jobs ({d} made one), {d} entry checks, " ++
        "at most {d} KiB stored\n", .{
        ran_s,
        totals.jobs,
        totals.live,
        totals.replayed,
        again,
        totals.builds,
        totals.build_hits,
        totals.volume_jobs,
        totals.volume_new,
        totals.tree_jobs,
        totals.tree_made,
        faults.checked,
        peak / 1024,
    });
    if (faults.list.items.len > 0) {
        if (told) |text| std.debug.print("the first worker that found something, on stderr:\n{s}\n", .{text});
        const shown = @min(faults.list.items.len, 40);
        for (faults.list.items[0..shown]) |f| std.debug.print("  {s}\n", .{f});
        if (faults.list.items.len > shown) std.debug.print("  and {d} more\n", .{faults.list.items.len - shown});
        std.debug.print("native store under load: failed; ZIG_TEST_STORE_STRESS_SEED={d} runs " ++
            "the same workers again\n", .{seed});
        return error.TestUnexpectedResult;
    }
    if (missing(totals, again)) |what| {
        std.debug.print("native store under load: failed: in {d} s, {s}; " ++
            "ZIG_TEST_STORE_STRESS_SEED={d} runs the same workers again\n", .{ ran_s, what, seed });
        return error.TestUnexpectedResult;
    }
}

/// What the run is for that has not happened yet, or null once all of it has: jobs replayed one
/// another's steps, and evicted ones ran again; volumes were evicted between jobs (each of the
/// three repositories' first job finds one empty with nothing evicted); likewise a tree made again
/// after it was evicted; a build ran. Not how often: a short run under load may evict every time.
fn missing(t: Stats, again: usize) ?[]const u8 {
    if (t.jobs == 0) return "no job ran";
    if (t.builds == 0) return "no build ran";
    if (t.replayed == 0) return "no step was replayed";
    if (again == 0) return "no key ran again after its layer was evicted";
    if (t.volume_new <= 3) return "no volume was evicted between jobs (at most 3 found one empty)";
    if (t.tree_made <= 3) return "no tree was made again after an eviction (at most 3 made)";
    return null;
}

/// `missing` while the workers run: their `.stats` so far, and the chains that more than one
/// step ran live (`shared/live/<nonce>` holds its chain, as `checkReplays` counts them after).
fn progress(arena: Allocator, io: std.Io, root: []const u8, procs: usize) !?[]const u8 {
    const cwd = std.Io.Dir.cwd();
    var totals: Stats = .{};
    for (0..procs) |i| {
        const at = try print(arena, "{s}/w{d}.stats", .{ root, i });
        const text = cwd.readFileAlloc(io, at, arena, .limited(1024)) catch continue;
        totals.add(Stats.parse(text) catch continue);
    }
    const live_dir = try print(arena, "{s}/shared/live", .{root});
    var live = try cwd.openDir(io, live_dir, .{ .iterate = true });
    defer live.close(io);
    var runs: std.StringHashMapUnmanaged(usize) = .empty;
    var again: usize = 0;
    var it = live.iterate();
    while (try it.next(io)) |e| {
        // A step still writing its chain is counted on the next look.
        const text = live.readFileAlloc(io, e.name, arena, .limited(64)) catch continue;
        const chain = std.mem.trimEnd(u8, text, "\n");
        if (chain.len == 0) continue;
        const n = try runs.getOrPut(arena, chain);
        n.value_ptr.* = if (n.found_existing) n.value_ptr.* + 1 else 1;
        again += @intFromBool(n.value_ptr.* == 2);
    }
    return missing(totals, again);
}

/// Whether a worker ended before it was told to stop (a crash, a failed `try`): its process a
/// zombie, not yet waited for. Its fault is its exit, found once the others stop, not the ceiling.
fn workerEnded(arena: Allocator, io: std.Io, children: []const std.process.Child) !bool {
    const buf = try arena.alloc(u8, 4096);
    for (children) |c| {
        // `readFile` into a buffer: /proc's files have size 0 (`countLocks`).
        const at = try print(arena, "/proc/{d}/stat", .{c.id.?});
        const stat = std.Io.Dir.cwd().readFile(io, at, buf) catch return true;
        // `pid (comm) S ...`: the state follows the last ')'.
        const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue;
        if (stat.len > end + 2 and stat[end + 2] == 'Z') return true;
    }
    return false;
}

/// After the last collect: no volume half gone, none but what the cap allows, nothing dead.
fn checkVolumes(arena: Allocator, io: std.Io, store: []const u8, faults: *Faults) !void {
    const area = try print(arena, "{s}/volumes", .{store});
    var d = std.Io.Dir.cwd().openDir(io, area, .{ .iterate = true }) catch return;
    defer d.close(io);
    var walker = try d.walk(arena);
    defer walker.deinit();
    var bytes: u64 = 0;
    while (try walker.next(io)) |e| {
        if (std.mem.startsWith(u8, e.basename, ".dead-")) try faults.add("left in volumes/: {s}", .{e.path});
        if (std.mem.indexOf(u8, e.path, ".private-") != null) try faults.add("left in volumes/: {s}", .{e.path});
        if (e.kind == .file and std.mem.endsWith(u8, e.basename, ".size")) {
            const text = try std.Io.Dir.cwd().readFileAlloc(io, try print(arena, "{s}/{s}", .{ area, e.path }), arena, .limited(32));
            bytes += std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch 0;
        }
    }
    if (bytes > limits.volumes_max_bytes)
        try faults.add("{d} bytes of volumes after the last collect, over their cap", .{bytes});
}

fn envInt(env: *const std.process.Environ.Map, name: []const u8, default: u32) !u32 {
    const v = env.get(name) orelse return default;
    return std.fmt.parseInt(u32, v, 10);
}

/// What the test found wrong, a line each (a few carry a log), and how many entries it checked.
const Faults = struct {
    arena: Allocator,
    list: std.ArrayList([]const u8) = .empty,
    checked: usize = 0,

    fn add(f: *Faults, comptime fmt: []const u8, args: anytype) !void {
        try f.list.append(f.arena, try print(f.arena, fmt, args));
    }
};

/// What a worker did, its result's first line.
const Stats = struct {
    jobs: u64 = 0,
    live: u64 = 0,
    replayed: u64 = 0,
    builds: u64 = 0,
    build_hits: u64 = 0,
    volume_jobs: u64 = 0,
    volume_new: u64 = 0,
    tree_jobs: u64 = 0,
    tree_made: u64 = 0,

    const names = .{
        "jobs",        "live",       "replayed",  "builds",    "build_hits",
        "volume_jobs", "volume_new", "tree_jobs", "tree_made",
    };

    pub fn format(s: Stats, w: *std.Io.Writer) std.Io.Writer.Error!void {
        inline for (names) |name| try w.print("{d} ", .{@field(s, name)});
    }

    fn parse(line: []const u8) !Stats {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        var s: Stats = .{};
        inline for (names) |name|
            @field(s, name) = try std.fmt.parseInt(u64, f.next() orelse return error.BadResult, 10);
        return s;
    }

    fn add(s: *Stats, o: Stats) void {
        inline for (names) |name| @field(s, name) += @field(o, name);
    }
};

/// Every entry under `layers/` checked (`Store.checkEntry`), a fault for each that is not whole;
/// the bytes of those that are, and how many `.tmp-`/`.dead-` entries there were.
fn checkEntries(arena: Allocator, io: std.Io, s: Store, faults: *Faults) !struct { bytes: u64, dot: usize } {
    var dir = try std.Io.Dir.cwd().openDir(io, try print(arena, "{s}/layers", .{s.root}), .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| try names.append(arena, try arena.dupe(u8, e.name));
    var bytes: u64 = 0;
    var dot: usize = 0;
    for (names.items) |name| {
        if (name[0] == '.') {
            dot += 1;
            continue;
        }
        faults.checked += 1;
        bytes += (s.checkEntry(arena, io, name) catch |e| {
            try faults.add("entry {s}: {t}", .{ name, e });
            continue;
        }) orelse 0;
    }
    return .{ .bytes = bytes, .dot = dot };
}

/// The workers' observations (`w<n>.obs`: `live|replay <chain> <nonce> <lines>`, the step's log
/// lines joined by 0x1f) held against one another: each nonce was run live once, by a step of
/// its chain (`shared/live/<nonce>`), and every replay of it printed what that live run printed.
/// How many chains ran live more than once: run again after their layer was evicted.
fn checkReplays(arena: Allocator, io: std.Io, root: []const u8, obs: []const u8, faults: *Faults) !usize {
    const Seen = struct { chain: []const u8, lines: []const u8 };
    var live: std.StringHashMapUnmanaged(Seen) = .empty;
    var live_runs: std.StringHashMapUnmanaged(usize) = .empty;
    var lines = std.mem.splitScalar(u8, obs, '\n');
    // Live runs first, then the replays against them.
    for ([_][]const u8{ "live", "replay" }) |pass| {
        lines.reset();
        while (lines.next()) |l| {
            if (l.len == 0) continue;
            var f = std.mem.splitScalar(u8, l, ' ');
            if (!std.mem.eql(u8, f.first(), pass)) continue;
            const chain = f.next() orelse return error.BadObservation;
            const nonce = f.next() orelse return error.BadObservation;
            const text = f.rest();
            if (pass[0] == 'r') {
                const first = live.get(nonce) orelse {
                    try faults.add("{s} replayed nonce {s}, which no job ran live", .{ chain, nonce });
                    continue;
                };
                if (!std.mem.eql(u8, first.chain, chain) or !std.mem.eql(u8, first.lines, text))
                    try faults.add("a replay of {s} printed\n    {s}\n  but its live run, of {s}, " ++
                        "printed\n    {s}", .{ chain, text, first.chain, first.lines });
                continue;
            }
            const marked = try print(arena, "{s}/shared/live/{s}", .{ root, nonce });
            const ran = std.Io.Dir.cwd().readFileAlloc(io, marked, arena, .limited(64)) catch "";
            if (!std.mem.eql(u8, std.mem.trimEnd(u8, ran, "\n"), chain))
                try faults.add("{s} printed nonce {s}, which a step of {s} ran", .{ chain, nonce, ran });
            const got = try live.getOrPut(arena, nonce);
            if (got.found_existing) try faults.add("nonce {s} of {s} was run live twice", .{ nonce, chain });
            got.value_ptr.* = .{ .chain = chain, .lines = text };
            const n = try live_runs.getOrPut(arena, chain);
            n.value_ptr.* = if (n.found_existing) n.value_ptr.* + 1 else 1;
        }
    }
    var again: usize = 0;
    var it = live_runs.valueIterator();
    while (it.next()) |n| again += @intFromBool(n.* > 1);
    return again;
}

// --- a worker ---

const Worker = struct {
    index: usize,
    cfg: Backend.Config,
    store: Store,
    rand: std.Random,
    /// The worker's own, for what it keeps until it ends.
    arena: Allocator,
    stats: Stats = .{},
    /// What went wrong, a line each, for its result.
    faults: std.ArrayList(u8) = .empty,
    /// `w<n>.obs`'s lines (`checkReplays`).
    obs: std.ArrayList(u8) = .empty,
    /// How many more faults may carry their job's whole log.
    logs_left: u8 = 2,

    /// A fault: its first line in the result, all of it (a log, maybe) on stderr.
    fn fault(w: *Worker, comptime fmt: []const u8, args: anytype) void {
        const text = print(w.arena, fmt ++ "\n", args) catch @panic("out of memory recording a fault");
        std.debug.print("worker {d}: {s}", .{ w.index, text });
        const first = std.mem.indexOfScalar(u8, text, '\n').? + 1;
        w.faults.appendSlice(w.arena, text[0..first]) catch @panic("out of memory recording a fault");
    }

    /// A job's log for a fault, the first few times: the rest would bury the first.
    fn log(w: *Worker, text: []const u8) []const u8 {
        if (w.logs_left == 0) return "(log omitted: see the first faults)";
        w.logs_left -= 1;
        return text;
    }
};

test "native store under load: one worker (run only by the test above, in a process of its own)" {
    var env = try std.testing.environ.createMap(std.testing.allocator);
    defer env.deinit();
    const spec = env.get(worker_env) orelse return error.SkipZigTest;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var f = std.mem.splitScalar(u8, spec, '|');
    const root = f.first();
    const index = try std.fmt.parseInt(usize, f.next().?, 10);
    var prng: std.Random.DefaultPrng = .init(try std.fmt.parseInt(u64, f.next().?, 10));
    const stop = try print(arena, "{s}/stop", .{root});
    // The test's backend, keyed as its other workers' are, and its /shared.
    const exe = try std.Io.Dir.cwd().realPathFileAlloc(io, env.get("ZIG_RUNNER_TEST_EXE").?, arena);
    var cfg = try Backend.testConfigAt(arena, root, exe);
    cfg.store_max_bytes = try std.fmt.parseInt(u64, f.next().?, 10);
    cfg.store_limits = limits;
    // Synced before published unless the variant is the deferred one: the check that a chain's key
    // is run once at a time reads a pending layer's miss for the other jobs (they run its step
    // again) as a second run.
    cfg.defer_sync = env.get(defer_env) != null;
    const shared = try print(arena, "{s}/shared", .{root});
    cfg.binds = try std.mem.concat(arena, @TypeOf(cfg.binds[0]), &.{
        cfg.binds,
        &.{.{ .host = shared, .at = "/shared", .read_only = false }},
    });
    // Jobs' upkeep runs on its thread, as it does in a runner.
    collector.test_wait = false;
    var w: Worker = .{
        .index = index,
        .cfg = cfg,
        .store = .{ .root = cfg.store, .max_bytes = cfg.store_max_bytes, .limits = limits },
        .rand = prng.random(),
        .arena = arena,
    };
    const build_dir = try print(arena, "{s}/build-{d}", .{ root, index });
    try std.Io.Dir.cwd().createDirPath(io, build_dir);

    const cwd = std.Io.Dir.cwd();
    // A job, a build, a volume job and a tree job, then any at random, each with a pause after.
    // What stays open is counted from after the first of each, which open what the process keeps.
    var fds_kept: usize = 0;
    var n: usize = 0;
    while (true) : (n += 1) {
        if (std.Io.Dir.cwd().access(io, stop, .{})) |_| break else |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        }
        var job_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer job_arena.deinit();
        const kind = if (n < 4) n else 1 + w.rand.uintLessThan(u32, 5);
        const what = if (kind == 1) "build" else "job";
        switch (kind) {
            1 => try runBuild(&w, job_arena.allocator(), io, build_dir, n),
            2 => try runVolumeJob(&w, job_arena.allocator(), io, n),
            3 => try runTreeJob(&w, job_arena.allocator(), io, n),
            else => try runJob(&w, job_arena.allocator(), io, n),
        }
        // The collector's and the reaper's threads have descriptors and locks of their own while they
        // sync and collect and while they delete what a job's end evicted, so the counts are taken
        // after a wait, on every eighth job only: the others begin while the last one's upkeep may
        // still run, as in a runner.
        if (n % 8 == 0 and n >= 8) {
            _ = collector.drain(io, null);
            reaper.drain(io);
            const fds = try countFds(io);
            if (n == 8) fds_kept = fds;
            if (n > 8 and fds > fds_kept) w.fault("{d} fds open after {s} {d}, {d} before", .{ fds, what, n, fds_kept });
            const locks = try countLocks(job_arena.allocator(), io);
            if (locks > 0) w.fault("{d} flocks held after {s} {d}", .{ locks, what, n });
        }
        // What it did so far, for the test to tell when the workers did all it is for: written
        // whole and renamed in, so that it is never read half written.
        const ja = job_arena.allocator();
        const stats_tmp = try print(ja, "{s}/w{d}.stats.tmp", .{ root, index });
        try cwd.writeFile(io, .{ .sub_path = stats_tmp, .data = try print(ja, "{f}", .{w.stats}) });
        try cwd.rename(stats_tmp, cwd, try print(ja, "{s}/w{d}.stats", .{ root, index }), io);
        try io.sleep(.fromMilliseconds(w.rand.uintLessThan(u32, 30)), .awake);
    }
    // The last jobs' upkeep, before the process ends, as a stopping runner lets it finish: the
    // collector's pass and the reaper's deletions use this process's `Io`, which the test runner
    // tears down once this returns (ThreadSanitizer: a pass's `Io.random` against the teardown).
    _ = collector.drain(io, null);
    while (collector.pending(io)) try io.sleep(.fromMilliseconds(5), .awake);
    reaper.drain(io);

    var out: std.Io.Writer.Allocating = .init(arena);
    try out.writer.print("{f}\n{s}", .{ w.stats, w.faults.items });
    try cwd.writeFile(io, .{ .sub_path = try print(arena, "{s}/w{d}.obs", .{ root, index }), .data = w.obs.items });
    try cwd.writeFile(io, .{ .sub_path = try print(arena, "{s}/w{d}.result", .{ root, index }), .data = out.written() });
}

/// A step of chain `c`: marks itself running (a second run of the key at once finds the mark),
/// writes a nonce of its own into its layer with padding of a random size, prints it on stdout
/// and stderr, sets it in $GITHUB_ENV, records that it ran it, sleeps a little, and unmarks (with
/// the deferred sync, where overlaps are expected, the mark another run removed is no failure).
fn stepScript(arena: Allocator, c: []const u8, overlaps_ok: bool) ![]const u8 {
    return print(arena,
        \\c={s}; r=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ')
        \\n=$(od -An -N8 -tx8 /dev/urandom | tr -d ' ')
        \\mkdir /shared/running/$c 2>/dev/null || echo "$c $n" >> /shared/overlaps
        \\mkdir -p /w; {{ echo $n; head -c $((r % 3000)) /dev/zero; }} > /w/$c
        \\echo "@$c $n out"; echo "@$c $n err" >&2; echo "S_$c=$n" >> "$GITHUB_ENV"
        \\echo $c > /shared/live/$n; sleep 0.$((r % 4)); rmdir /shared/running/$c{s}
    , .{ c, if (overlaps_ok) " || true" else "" });
}

/// The last step, which always runs (it reads $GITHUB_SHA): what each step's layer and file
/// commands left, as this job sees them.
fn finalScript(arena: Allocator, chain: []const u8) ![]const u8 {
    var cs: std.ArrayList(u8) = .empty;
    for (1..chain.len + 1) |i| try cs.print(arena, " {s}", .{chain[0..i]});
    return print(arena,
        \\: $GITHUB_SHA; for c in{s}; do
        \\  eval "e=\$S_$c"; echo "@final $c file=$(head -n1 /w/$c) env=$e"
        \\done
    , .{cs.items});
}

/// A job of up to three steps on a random chain, and the final step: its steps' nonces and
/// whether each was replayed, observed for `checkReplays`, and what the final step read held
/// against them.
fn runJob(w: *Worker, arena: Allocator, io: std.Io, n: usize) !void {
    var chain: [max_depth]u8 = undefined;
    const depth = 1 + w.rand.uintLessThan(usize, max_depth);
    for (chain[0..depth]) |*ch| ch.* = alphabet[w.rand.uintLessThan(usize, alphabet.len)];
    const c = chain[0..depth];
    const steps = try arena.alloc(job_mod.Step, depth + 1);
    for (steps[0..depth], 1..) |*st, i| st.* = testStep(try stepScript(arena, c[0..i], w.cfg.defer_sync));
    steps[depth] = testStep(try finalScript(arena, c));

    var out: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    const res = try job_steps.run(arena, io, .{
        .native = w.cfg,
        .step_cache = true,
        .test_ran_marker = try print(arena, "w{d}-{d}", .{ w.index, n }),
        .gpa = std.testing.allocator,
    }, testJob(steps), &log);
    const text = out.written();
    w.stats.jobs += 1;
    if (!res.succeeded)
        return w.fault("job {d} ({s}) failed: {s}\n{s}", .{ n, c, res.runner_error orelse "-", w.log(text) });

    var nonces: [max_depth][]const u8 = undefined;
    for (0..depth) |i| {
        const step = c[0 .. i + 1];
        // The step's lines ("[job 0 step 2 stdout] ..."), without the note a replay ends with.
        const prefix = try print(arena, "step {d} ", .{i + 1});
        const tag = try print(arena, "@{s} ", .{step});
        var mine: std.ArrayList(u8) = .empty;
        var replayed = false;
        var nonce: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| {
            if (!std.mem.startsWith(u8, l, "[job ") or std.mem.indexOf(u8, l, prefix) == null) continue;
            if (std.mem.indexOf(u8, l, native_reused_note) != null) {
                replayed = true;
                continue;
            }
            // The runner's own note on why a step ran (`Backend.explainMiss`), not its output.
            if (std.mem.indexOf(u8, l, "] Not replayed: ") != null) continue;
            if (mine.items.len > 0) try mine.append(arena, 0x1f);
            try mine.appendSlice(arena, l);
            const at = std.mem.indexOf(u8, l, tag) orelse continue;
            var f = std.mem.splitScalar(u8, l[at + tag.len ..], ' ');
            const this = f.first();
            if (nonce) |seen| if (!std.mem.eql(u8, seen, this))
                w.fault("step {s} printed nonces {s} and {s}", .{ step, seen, this });
            nonce = this;
        }
        nonces[i] = nonce orelse return w.fault("step {s} printed no nonce:\n{s}", .{ step, w.log(text) });
        if (replayed) w.stats.replayed += 1 else w.stats.live += 1;
        const kind = if (replayed) "replay" else "live";
        try w.obs.print(w.arena, "{s} {s} {s} {s}\n", .{ kind, step, nonces[i], mine.items });
    }
    // What the job's layers and file commands held is what its steps printed.
    for (nonces[0..depth], 1..) |nonce, i| {
        const want = try print(arena, "@final {s} file={s} env={s}", .{ c[0..i], nonce, nonce });
        if (std.mem.indexOf(u8, text, want) == null)
            w.fault("job {d} ({s}): no \"{s}\" in\n{s}", .{ n, c, want, w.log(text) });
    }
}

/// A job with the tool cache, which every job has (`volumes.plan`), held from its start to its end:
/// its first step leaves a nonce in the volume, as its name says it, and each step after finds it
/// and what the job's other files need of it, with a pause for other jobs' ends to evict all they
/// can. So a volume evicted under a job fails here. A volume another job's nonce is in was not
/// evicted before this one; one with none was.
fn runVolumeJob(w: *Worker, arena: Allocator, io: std.Io, n: usize) !void {
    const nonce = try print(arena, "w{d}-{d}", .{ w.index, n });
    const cache = set_up.tool_cache_dir;
    const steps = try arena.alloc(job_mod.Step, 3);
    steps[0] = testStep(try print(arena,
        \\: $GITHUB_SHA; echo "@empty $(ls -A {s} | wc -l)"
        \\head -c 2000 /dev/urandom > {s}/{s}.data; sha256sum {s}/{s}.data > {s}/{s}.sum
        \\cd {s}; mkdir -p runner runner.d; mkfifo runner.lock runner.size 2>/dev/null || true
        \\ln -sf /shared/canary runner.d.size || true; ln -sf /shared/canary runner.size.link || true
        \\d=chain; for i in 1 2 3 4 5 6 7 8; do mkdir -p $d/$d/$d/$d/$d/$d/$d/$d; cd $d/$d/$d/$d/$d/$d/$d/$d; done
        \\cd {s}
    , .{ cache, cache, nonce, cache, nonce, cache, nonce, cache, cache }));
    steps[1] = testStep(try print(arena,
        \\: $GITHUB_SHA; sleep 0.$(od -An -N1 -tu1 /dev/urandom | tr -d ' '); sha256sum -c {s}/{s}.sum
    , .{ cache, nonce }));
    steps[2] = testStep(try print(arena,
        \\: $GITHUB_SHA; sha256sum -c {s}/{s}.sum && echo "@whole {s}"; rm -f {s}/{s}.data
    , .{ cache, nonce, nonce, cache, nonce }));
    var out: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var job = testJob(steps);
    // A few, so that some are free when others are not.
    job.github.repository = try print(arena, "o/r{d}", .{n % 3});
    const res = try job_steps.run(arena, io, .{
        .native = w.cfg,
        .step_cache = false,
        .package_caches = true,
        .trusted = true,
        .test_ran_marker = try print(arena, "w{d}-{d}", .{ w.index, n }),
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = out.written();
    w.stats.volume_jobs += 1;
    if (!res.succeeded)
        return w.fault("volume job {d} lost its volume: {s}\n{s}", .{ n, res.runner_error orelse "-", w.log(text) });
    if (std.mem.indexOf(u8, text, try print(arena, "@whole {s}", .{nonce})) == null)
        return w.fault("volume job {d}: its files were not whole at its end:\n{s}", .{ n, w.log(text) });
    if (std.mem.indexOf(u8, text, "@empty 0") != null) w.stats.volume_new += 1;
}

/// What a provisioned rootfs is to the store: a tree made once by whoever finds it missing, its
/// files read by the job that holds it until its end, with a pause for other jobs' ends to evict
/// what they can, and any key made again only after an eviction. Then a collect, as a job's end.
fn runTreeJob(w: *Worker, arena: Allocator, io: std.Io, n: usize) !void {
    const oci: OciStore = .{ .root = w.store.root };
    try oci.prepare(arena, io);
    const Make = struct {
        fn make(_: *anyopaque, dir: []const u8) anyerror!void {
            var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
            defer a.deinit();
            try fillBuild(a.allocator(), std.testing.io, dir, 5);
        }
    };
    var key: [8]u8 = undefined;
    const name = try std.fmt.bufPrint(&key, "tree{d}", .{w.rand.uintLessThan(u32, 3)});
    const got = oci.ensure(arena, io, "rootfs", name, .{ .ptr = w, .makeFn = Make.make }) catch |e| {
        return w.fault("tree job {d}: {s} not made: {t}", .{ n, name, e });
    };
    w.stats.tree_jobs += 1;
    if (got.made) w.stats.tree_made += 1;
    checkBuild(w, arena, io, got.dir, 5, n, "found");
    try io.sleep(.fromMilliseconds(w.rand.uintLessThan(u32, 60)), .awake);
    checkBuild(w, arena, io, got.dir, 5, n, "held");
    got.lock.close(io);
    w.store.collect(arena, io);
}

/// A Dockerfile build's layers (`layers.Store`, as `dockerfile.zig` uses it): some of the six,
/// each found stored or built and published, read whole, held a while, read again, let go, and
/// the store collected, as a job's end does.
fn runBuild(w: *Worker, arena: Allocator, io: std.Io, dir: []const u8, n: usize) !void {
    var held: std.ArrayList(std.Io.File) = .empty;
    defer for (held.items) |l| l.close(io);
    // As a job has its store (`Backend.init`).
    var store = w.store;
    if (w.cfg.defer_sync) {
        store.defer_sync = true;
        store.sync_log = Store.newSyncLog(arena) orelse return error.OutOfMemory;
        store.sync_fd = Store.syncCursor(arena, io, store.root, store.sync_log, 0);
    }
    defer if (store.sync_fd) |fd| {
        _ = linux.close(fd);
    };
    const ls: layers.Store = .{ .dir = dir, .store = store, .held = &held, .scope = "repo", .userns = "mapped" };
    var got: [builds]?[]const u8 = @splat(null);
    for (0..1 + w.rand.uintLessThan(usize, 3)) |_| {
        const b = w.rand.uintLessThan(usize, builds);
        if (got[b] != null) continue;
        var key: [32]u8 = undefined;
        Sha256.hash(try print(arena, "stress build {d}", .{b}), &key, .{});
        const hex = std.fmt.bytesToHex(key, .lower);
        w.stats.builds += 1;
        got[b] = if (try ls.get(arena, io, &hex)) |p| hit: {
            w.stats.build_hits += 1;
            break :hit p;
        } else built: {
            const at = try ls.begin(arena, io, &hex);
            try fillBuild(arena, io, at, b);
            break :built ls.publish(arena, io, at, &hex) catch |e| {
                w.fault("build {d}: layer {d} not published: {t}", .{ n, b, e });
                continue;
            };
        };
        checkBuild(w, arena, io, got[b].?, b, n, "found");
    }
    try io.sleep(.fromMilliseconds(w.rand.uintLessThan(u32, 60)), .awake);
    for (got, 0..) |p, b| if (p) |path| checkBuild(w, arena, io, path, b, n, "held");
    for (held.items) |l| l.close(io);
    held.clearRetainingCapacity();
    w.store.collect(arena, io);
}

const build_files = 12;

/// Build `b`'s file `m`: its name, padded to a size of its own.
fn buildFile(arena: Allocator, b: usize, m: usize) ![]const u8 {
    const text = try print(arena, "build {d} file {d}\n", .{ b, m });
    const pad = try arena.alloc(u8, b * 300 + m * 100);
    @memset(pad, 'p');
    return std.mem.concat(arena, u8, &.{ text, pad });
}

fn fillBuild(arena: Allocator, io: std.Io, at: []const u8, b: usize) !void {
    const cwd = std.Io.Dir.cwd();
    for (0..build_files) |m| {
        try cwd.createDirPath(io, try print(arena, "{s}/d{d}", .{ at, m % 3 }));
        try cwd.writeFile(io, .{
            .sub_path = try print(arena, "{s}/d{d}/f{d}", .{ at, m % 3, m }),
            .data = try buildFile(arena, b, m),
        });
    }
}

fn checkBuild(w: *Worker, arena: Allocator, io: std.Io, at: []const u8, b: usize, n: usize, when: []const u8) void {
    for (0..build_files) |m| {
        const p = print(arena, "{s}/d{d}/f{d}", .{ at, m % 3, m }) catch return;
        const want = buildFile(arena, b, m) catch return;
        const got = std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(1 << 16)) catch |e|
            return w.fault("build {d}: layer {d} {s}: {s}: {t}", .{ n, b, when, p, e });
        if (!std.mem.eql(u8, got, want)) return w.fault("build {d}: layer {d} {s}: {s} changed", .{ n, b, when, p });
    }
}

fn countFds(io: std.Io) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

/// The flocks this process holds (/proc/locks: `1: FLOCK ADVISORY WRITE <pid> ...`).
fn countLocks(arena: Allocator, io: std.Io) !usize {
    // `readFile` into a buffer: /proc/locks has size 0, so `readFileAlloc` read nothing and this
    // counted no lock, ever.
    const text = try std.Io.Dir.cwd().readFile(io, "/proc/locks", try arena.alloc(u8, 1 << 20));
    const pid = try print(arena, "{d}", .{linux.getpid()});
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        _ = f.next();
        if (!std.mem.eql(u8, f.next() orelse "", "FLOCK")) continue;
        _ = f.next();
        _ = f.next();
        n += @intFromBool(std.mem.eql(u8, f.next() orelse "", pid));
    }
    return n;
}
