//! Allocation-failure tests for the parsers and decoders that allocate: each runs once per
//! allocation it makes, with that allocation failing (`std.testing.checkAllAllocationFailures`),
//! and must then return `error.OutOfMemory`, having freed everything it allocated. An answer
//! instead (the failure swallowed, a wrong result returned), another error, a leak or a crash
//! fails the test. The inputs are small on purpose: the suite reruns once per allocation.
//!
//! Most of these parsers allocate from an arena the caller frees. An `ArenaAllocator` over the
//! failing allocator would hide nearly every allocation (it asks its child for a few large
//! blocks, and asks again smaller when one fails), so each run gives them a `Scratch` instead:
//! every allocation goes to the failing allocator, and whatever is still held is freed at the
//! end. What is checked there is that a failure comes back as `error.OutOfMemory`, not as an
//! answer or as some other error. The HPACK decoder frees its own memory, so its leaks are
//! checked too. image.zig, job.zig and layer.zig test their private parsers the same way.

comptime {
    @import("only.zig").tests();
}
const std = @import("std");

const expr = @import("../expr.zig");
const glob = @import("../glob.zig");
const hpack = @import("../hpack.zig");
const exchange = @import("../loop/exchange.zig");
const regex = @import("../regex.zig");
const runservice = @import("../github/runservice.zig");
const yaml = @import("../yaml.zig");
const layer = @import("../native/oci/layer.zig");
const registry = @import("../native/oci/registry.zig");

const Allocator = std.mem.Allocator;
const check = std.testing.checkAllAllocationFailures;
const gpa = std.testing.allocator;

/// Under Valgrind a run is tens of times slower, and these tests rerun their input once per
/// allocation: the job message's took 4 to 9 minutes of the nightly's 35 (11-09, 11-10). What
/// they check, a failure that comes back as an answer or another error, or a leak, the
/// allocators here find without Valgrind, in ci at full speed. So under it only every
/// `valgrind_stride`th allocation is failed, for what Valgrind adds (memory errors on those
/// paths), and `checkAllAllocationFailures`, which cannot skip any, is not run (as `fuzz.zig`
/// takes every 37th input there).
const valgrind_stride = 13;

fn stride() usize {
    return if (std.valgrind.runningOnValgrind() != 0) valgrind_stride else 1;
}

/// ZIG_TEST_FULL=1: fail every allocation of every run, as these tests did before they sampled
/// (the nightly's full run, and what to run after changing code a sweep covers). Without it a run
/// fails a sample of them, `sample`.
pub fn full() bool {
    const v = std.testing.environ.getPosix("ZIG_TEST_FULL") orelse return false;
    return std.mem.eql(u8, v, "1");
}

/// For a sweep whose allocations have no stable order (threads', so no site to tell them by): the
/// first and last `run_edges * 2` of its `n`, and one in `n / 64`, spread over the rest. All of them
/// with `full()`.
pub fn sampledIndex(i: usize, n: usize) bool {
    if (full() or i < run_edges * 2 or i + run_edges * 2 >= n) return true;
    return i % @max(1, n / 64) == 0;
}

/// How many frames of the stack tell one allocation site from another.
const site_frames = 12;
/// The allocations at one site that are always failed, before the doubling begins: a site hit in
/// a loop (an entry, a line, a block) fails at its first few visits, at its 4th, 8th, 16th and so
/// on, and at its last.
const site_first = 3;
/// The first and last allocations of a run, which are failed whatever their site.
const run_edges = 8;

/// The most runs of a sweep (each a whole operation) a default run makes; past it, the first and
/// last `run_edges` and an even spread of the sites between.
const max_runs = 48;
/// A run with more allocations than this, all from one site, has no stack traces to go by.
const blind_min = 16;

fn isEdge(i: usize, n: usize) bool {
    return i < run_edges or i + run_edges >= n;
}

/// A hash of the stack that made an allocation: the same call chain, the same site.
fn siteOf(first_address: usize) u64 {
    var addrs: [site_frames]usize = undefined;
    const st = std.debug.captureCurrentStackTrace(.{ .first_address = first_address }, &addrs);
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(st.return_addresses));
}

/// Which of the allocations of a run, whose sites are `sites` in order, to fail, so that a sweep
/// costs the number of distinct places that allocate, not of allocations (a parser that allocates
/// per token fails at each place its tokens are made, not at every token). Every allocation if
/// `full()`, or under `stride()` (Valgrind's every 13th, which looks for memory errors, not for
/// sites). Else: the first and last `run_edges`, and per site its first `site_first` visits, every
/// power of two after, and the last, at most `max_runs` of them (spread evenly if more). A run's allocations that vary (threads) have no sites to
/// tell: `sites` is empty and every one is picked. Freed with `gpa`.
fn sample(sites: []const u64, n: usize) ![]bool {
    return sampleFor(.fromEnvironment(), sites, n);
}

/// How a run chooses its allocations: all of them (`ZIG_TEST_FULL=1`), every `stride`th (Valgrind),
/// or by site. A parameter and not only the environment, so that a test of the sampling and of the
/// checkers it serves means the same in the nightly's full run and under Valgrind.
const Mode = struct {
    all: bool,
    stride: usize,

    const sampled: Mode = .{ .all = false, .stride = 1 };

    fn fromEnvironment() Mode {
        return .{ .all = full(), .stride = stride() };
    }
};

fn sampleFor(mode: Mode, sites: []const u64, n: usize) ![]bool {
    const keep = try gpa.alloc(bool, n);
    errdefer gpa.free(keep);
    if (mode.stride != 1) {
        for (keep, 0..) |*k, i| k.* = i % mode.stride == 0;
        return keep;
    }
    @memset(keep, true);
    if (mode.all or sites.len != n) return keep;
    @memset(keep, false);
    var totals: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer totals.deinit(gpa);
    for (sites) |site| (try totals.getOrPutValue(gpa, site, 0)).value_ptr.* += 1;
    // One site for many allocations is no sampling to trust: the stacks came back empty (no frame
    // pointers, a build that cannot unwind), and every allocation looks the same. Then by stride:
    // every allocation is a candidate, spread evenly to `max_runs` below.
    const blind = n > blind_min and totals.count() == 1;
    if (blind) {
        std.debug.print("allocation failures: {d} allocations and one site (no stack traces?): sampled by stride\n", .{n});
        @memset(keep, true);
    }
    var seen: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer seen.deinit(gpa);
    for (sites, keep, 0..) |site, *k, i| {
        const visit = blk: {
            const e = try seen.getOrPutValue(gpa, site, 0);
            e.value_ptr.* += 1;
            break :blk e.value_ptr.*;
        };
        if (blind) continue;
        k.* = isEdge(i, n) or visit <= site_first or
            std.math.isPowerOfTwo(visit) or visit == totals.get(site).?;
    }
    // Past `max_runs`, the edges and an even spread of the rest: a run is a whole operation (a
    // pull, a publish), and 150 of them, twice, are what these tests took 10 to 20 seconds over.
    var picked: usize = 0;
    for (keep) |k| picked += @intFromBool(k);
    if (picked > max_runs) {
        var rest: usize = 0;
        for (keep, 0..) |k, i| rest += @intFromBool(k and !isEdge(i, n));
        const room = max_runs - 2 * run_edges;
        var rank: usize = 0;
        for (keep, 0..) |*k, i| {
            if (!k.* or isEdge(i, n)) continue;
            k.* = (rank + 1) * room / rest > rank * room / rest;
            rank += 1;
        }
    }
    return keep;
}

/// The sites of `f`'s allocations in a run that fails none, and how many it made.
fn discover(comptime f: anytype, args: anytype) ![]u64 {
    const sites = try gpa.alloc(u64, 1 << 16);
    defer gpa.free(sites);
    var once: FailOnce = .{ .child = std.heap.smp_allocator, .sites = sites };
    try @call(.auto, f, .{once.allocator()} ++ args);
    try once.checkFreed();
    const n = once.count.load(.monotonic);
    // More allocations than room for their sites: none is told from another.
    return if (n > sites.len) try gpa.alloc(u64, 0) else try gpa.dupe(u64, sites[0..n]);
}

/// An arena for these tests: like `std.heap.ArenaAllocator`, everything is freed at `deinit`, but
/// each allocation is its own call to `child`, so the failing allocator can fail any one of them.
/// Its bookkeeping lives in `std.testing.allocator`, outside what is counted.
pub const Scratch = struct {
    child: Allocator,
    live: std.AutoHashMapUnmanaged(usize, Held) = .empty,

    const Held = struct { len: usize, alignment: std.mem.Alignment };

    pub fn init(child: Allocator) Scratch {
        return .{ .child = child };
    }

    pub fn deinit(s: *Scratch) void {
        var it = s.live.iterator();
        while (it.next()) |e| {
            const ptr: [*]u8 = @ptrFromInt(e.key_ptr.*);
            s.child.rawFree(ptr[0..e.value_ptr.len], e.value_ptr.alignment, @returnAddress());
        }
        s.live.deinit(std.testing.allocator);
    }

    pub fn allocator(s: *Scratch) Allocator {
        return .{ .ptr = s, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const s: *Scratch = @ptrCast(@alignCast(ctx));
        s.live.ensureUnusedCapacity(std.testing.allocator, 1) catch return null;
        const p = s.child.rawAlloc(len, alignment, ra) orelse return null;
        s.live.putAssumeCapacity(@intFromPtr(p), .{ .len = len, .alignment = alignment });
        return p;
    }

    /// Never in place: whether the child could grow a block in place depends on where it put
    /// it, so a run's allocations, and which one fails, would vary from run to run
    /// (`error.NondeterministicMemoryUsage`). Refused, the caller allocates anew every time.
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const s: *Scratch = @ptrCast(@alignCast(ctx));
        _ = s.live.remove(@intFromPtr(memory.ptr));
        s.child.rawFree(memory, alignment, ra);
    }
};

/// Whether `e` is one of the errors `allowed` (the input's own, which a run without a failure
/// returns too) rather than a failure that came back as something else.
fn expected(e: anyerror, comptime allowed: []const anyerror) bool {
    inline for (allowed) |a| if (e == a) return true;
    return false;
}

/// `checkAllAllocationFailures`, then `checkEachAllocationFailure`, saying which input failed.
pub fn checkOne(comptime f: anytype, args: anytype) !void {
    const fmt = if (@TypeOf(args[0]) == []const u8) "\"{s}\"" else "{any}";
    if (stride() == 1) checkFrom(f, args) catch |e| {
        std.debug.print("allocation failures: failed for input " ++ fmt ++ "\n", .{args[0]});
        // A failure that was swallowed: failing them one at a time says which allocation it was.
        if (e == error.SwallowedOutOfMemoryError) checkEachAllocationFailure(f, args) catch |each| {
            std.debug.print("allocation failures: failing one at a time: {s}\n", .{@errorName(each)});
        };
        return e;
    };
    checkEachAllocationFailure(f, args) catch |e| {
        std.debug.print("allocation failures: one failure swallowed for input " ++ fmt ++ "\n", .{args[0]});
        return e;
    };
}

/// `std.testing.checkAllAllocationFailures` (every allocation from the chosen one on fails, and the
/// run must end in `error.OutOfMemory` with nothing leaked), over the `sample` of them.
fn checkFrom(comptime f: anytype, args: anytype) !void {
    const sites = try discover(f, args);
    defer gpa.free(sites);
    const n = if (sites.len == 0) try countAllocations(f, args) else sites.len;
    const keep = try sample(sites, n);
    defer gpa.free(keep);
    for (keep, 0..) |k, fail_index| {
        if (!k) continue;
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_index });
        if (@call(.auto, f, .{failing.allocator()} ++ args)) |_| {
            return if (failing.has_induced_failure) error.SwallowedOutOfMemoryError else error.NondeterministicMemoryUsage;
        } else |err| switch (err) {
            error.OutOfMemory => if (failing.allocated_bytes != failing.freed_bytes) {
                std.debug.print("allocation failures: failing allocation {d} of {d} leaked {d} bytes\n", .{
                    fail_index, n, failing.allocated_bytes - failing.freed_bytes,
                });
                return error.MemoryLeakDetected;
            },
            else => |e| return e,
        }
    }
}

fn countAllocations(comptime f: anytype, args: anytype) !usize {
    var failing: std.testing.FailingAllocator = .init(gpa, .{});
    try @call(.auto, f, .{failing.allocator()} ++ args);
    return failing.alloc_index;
}

/// Fails one allocation at a time, the ones after it succeeding. `checkAllAllocationFailures`
/// fails every allocation from the chosen one on, so a failure caught and turned into an answer
/// goes unnoticed whenever anything is allocated later: that later allocation fails too, and the
/// run still ends in `error.OutOfMemory`. Memory that runs out for a moment comes back, so here
/// such a run must still end in `error.OutOfMemory`, not in an answer. The runs grow with the
/// square of the input, and `gpa` records a stack trace for every allocation, so they go to a
/// faster allocator; `FailOnce` counts what is left, so a leak after a failure is still found.
fn checkEachAllocationFailure(comptime f: anytype, args: anytype) !void {
    return checkEachAllocationFailureIn(.fromEnvironment(), f, args);
}

fn checkEachAllocationFailureIn(mode: Mode, comptime f: anytype, args: anytype) !void {
    const sites = try discover(f, args);
    defer gpa.free(sites);
    const n = if (sites.len == 0) try countAllocations(f, args) else sites.len;
    const keep = try sampleFor(mode, sites, n);
    defer gpa.free(keep);
    for (keep, 0..) |k, i| {
        if (!k) continue;
        var once: FailOnce = .{ .child = std.heap.smp_allocator, .fail_at = i };
        if (@call(.auto, f, .{once.allocator()} ++ args)) |_| {
            if (once.failed.load(.monotonic)) {
                // Where that allocation was made, for whoever swallowed its failure.
                var again: FailOnce = .{ .child = std.heap.smp_allocator, .fail_at = i, .trace = true };
                std.debug.print("allocation failures: allocation {d} of {d} failed and the run went on, made at:\n", .{ i, n });
                _ = @call(.auto, f, .{again.allocator()} ++ args) catch |rerun| std.debug.print("  (the rerun ended in {s})\n", .{@errorName(rerun)});
                return error.SwallowedOutOfMemoryError;
            }
        } else |e| if (e != error.OutOfMemory) return e;
        try once.checkFreed();
    }
}

/// For code whose failure to allocate is no error to its caller, but a step it does not take
/// (`Store.collect`, which evicts what it can): `f` runs once per allocation with that one failing,
/// and must find for itself what it expects after. Only an error other than `error.OutOfMemory`,
/// or memory not freed, fails here.
pub fn checkEach(comptime f: anytype, args: anytype) !void {
    const sites = try discover(f, args);
    defer gpa.free(sites);
    const n = if (sites.len == 0) try countAllocations(f, args) else sites.len;
    const keep = try sample(sites, n);
    defer gpa.free(keep);
    for (keep, 0..) |k, i| {
        if (!k) continue;
        var once: FailOnce = .{ .child = std.heap.smp_allocator, .fail_at = i };
        @call(.auto, f, .{once.allocator()} ++ args) catch |e| if (e != error.OutOfMemory) {
            std.debug.print("allocation failures: allocation {d} of {d} failing, the run failed, made at:\n", .{ i, n });
            var again: FailOnce = .{ .child = std.heap.smp_allocator, .fail_at = i, .trace = true };
            _ = @call(.auto, f, .{again.allocator()} ++ args) catch |rerun| std.debug.print("  (the rerun ended in {s})\n", .{@errorName(rerun)});
            return e;
        };
        try once.checkFreed();
    }
}

/// `checkAllAllocationFailures` for code that falls back when an allocation fails, on purpose:
/// an arena reset with `.retain_capacity` tries one larger block and keeps what it has when that
/// fails. Every failure from one on must end in `error.OutOfMemory` or in an answer, never in
/// another error, and with everything allocated freed.
pub fn checkNoLeaks(comptime f: anytype, args: anytype) !void {
    const sites = try discover(f, args);
    defer gpa.free(sites);
    const n = if (sites.len == 0) try countAllocations(f, args) else sites.len;
    const keep = try sample(sites, n);
    defer gpa.free(keep);
    for (keep, 0..) |k, i| {
        if (!k) continue;
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = i });
        @call(.auto, f, .{failing.allocator()} ++ args) catch |e| if (e != error.OutOfMemory) return e;
        if (failing.allocated_bytes != failing.freed_bytes) {
            std.debug.print("allocation failures: {d} bytes leaked failing allocation {d} of {d}\n", .{
                failing.allocated_bytes - failing.freed_bytes, i, n,
            });
            return error.MemoryLeakDetected;
        }
    }
}

/// Fails allocation number `fail_at`, and only that one. The counters are atomic, so that
/// allocations from other threads (the layer fetching tasks') can be failed and counted too.
pub const FailOnce = struct {
    child: Allocator,
    fail_at: ?usize = null,
    /// Print where the failed allocation was made.
    trace: bool = false,
    count: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
    /// Bytes allocated and not yet freed.
    live: std.atomic.Value(usize) = .init(0),
    /// Where to note the site of each allocation, by its number (`discover`); those past its end
    /// are not noted.
    sites: []u64 = &.{},

    pub fn checkFreed(o: *const FailOnce) !void {
        if (o.live.load(.monotonic) != 0) return error.MemoryLeakDetected;
    }

    pub fn allocator(o: *FailOnce) Allocator {
        return .{ .ptr = o, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const o: *FailOnce = @ptrCast(@alignCast(ctx));
        const number = o.count.fetchAdd(1, .monotonic);
        if (number < o.sites.len) o.sites[number] = siteOf(ra);
        if (o.fail_at == number) {
            o.failed.store(true, .monotonic);
            if (o.trace) std.debug.dumpCurrentStackTrace(.{ .first_address = ra });
            return null;
        }
        const memory = o.child.rawAlloc(len, alignment, ra) orelse return null;
        _ = o.live.fetchAdd(len, .monotonic);
        return memory;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const o: *FailOnce = @ptrCast(@alignCast(ctx));
        if (!o.child.rawResize(memory, alignment, new_len, ra)) return false;
        o.resized(memory.len, new_len);
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const o: *FailOnce = @ptrCast(@alignCast(ctx));
        const moved = o.child.rawRemap(memory, alignment, new_len, ra) orelse return null;
        o.resized(memory.len, new_len);
        return moved;
    }

    fn resized(o: *FailOnce, old_len: usize, new_len: usize) void {
        if (new_len >= old_len)
            _ = o.live.fetchAdd(new_len - old_len, .monotonic)
        else
            _ = o.live.fetchSub(old_len - new_len, .monotonic);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const o: *FailOnce = @ptrCast(@alignCast(ctx));
        _ = o.live.fetchSub(memory.len, .monotonic);
        o.child.rawFree(memory, alignment, ra);
    }
};

test "allocation failures: with no stack traces the sample falls back to a stride, and with them it follows the sites" {
    const n = 300;
    // Empty traces: one site for every allocation. Not 16 and a few, but the cap, spread out.
    const blind: [n]u64 = @splat(7);
    const keep = try sampleFor(.sampled, &blind, n);
    defer gpa.free(keep);
    var picked: usize = 0;
    var middle: usize = 0;
    for (keep, 0..) |k, i| {
        picked += @intFromBool(k);
        middle += @intFromBool(k and !isEdge(i, n));
    }
    try std.testing.expectEqual(@as(usize, max_runs), picked);
    // Spread over the run, not bunched at its start: one in each sixth, at the least.
    for (0..6) |sixth| {
        var in_sixth: usize = 0;
        for (keep[sixth * n / 6 ..][0 .. n / 6]) |k| in_sixth += @intFromBool(k);
        try std.testing.expect(in_sixth >= 4);
    }
    // Two sites alternating, each visited 150 times: told apart, so by visits (3, powers of two,
    // the last) and not by stride.
    var told: [n]u64 = undefined;
    for (&told, 0..) |*t, i| t.* = i % 2;
    const by_site = try sampleFor(.sampled, &told, n);
    defer gpa.free(by_site);
    var kept: usize = 0;
    for (by_site) |k| kept += @intFromBool(k);
    try std.testing.expect(kept < max_runs);
    try std.testing.expect(by_site[0] and by_site[1] and by_site[n - 1]);
}

test "allocation failures: a leak after one failure is found" {
    const S = struct {
        fn run(a: Allocator) !void {
            const first = try a.alloc(u8, 8);
            // Gives up without `first`, on the one path a run that never fails does not take.
            const second = try a.alloc(u8, 8);
            a.free(second);
            a.free(first);
        }
        fn whole(a: Allocator) !void {
            const first = try a.alloc(u8, 8);
            defer a.free(first);
            var second = try a.alloc(u8, 8);
            defer a.free(second);
            second = try a.realloc(second, 4096);
        }
    };
    // Whatever the environment: Valgrind's stride would skip the second allocation, and this test
    // is of the check, not of what it samples.
    try std.testing.expectError(error.MemoryLeakDetected, checkEachAllocationFailureIn(.sampled, S.run, .{}));
    try checkEachAllocationFailureIn(.sampled, S.whole, .{});
}

test "allocation failures: YAML" {
    const S = struct {
        fn run(a: Allocator, source: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            var diag: yaml.Diag = .{};
            _ = yaml.parse(arena.allocator(), source, &diag) catch |e| {
                if (expected(e, &.{ error.InvalidYaml, error.UnsupportedYaml })) return;
                return e;
            };
        }
    };
    for ([_][]const u8{
        "on: push\njobs:\n  a:\n    runs-on: [self-hosted, x]\n    steps:\n      - run: |\n          echo hi\n",
        "a: &x {b: [1, {c: d}]}\ne: *x\nf: >-\n  folded\n  text\n",
        "- 'it''s'\n- \"\\u00e9\\n\"\n- ~\n? k\n: v\n",
        "a: \"one\n  two\"\nb: [x,\n  y]\n---\n",
        "a: [}]\n",
        "a:\n  b: 1\n a: 2\n",
    }) |source| try checkOne(S.run, .{source});
}

const contexts_json =
    \\{"github":{"ref":"refs/heads/main","event":{"commits":[{"id":"1"},{"id":"2"}]}},
    \\ "matrix":{"os":"a"},"steps":{"s":{"outputs":{"o":"1"}}},"env":{"A":"1"}}
;

fn testScope(arena: Allocator, diag: *[]const u8) !expr.Scope {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, contexts_json, .{});
    return .{ .contexts = (try expr.fromJsonValue(arena, parsed)).object, .diag = diag };
}

test "allocation failures: expressions" {
    const S = struct {
        fn evaluate(a: Allocator, text: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            var diag: []const u8 = "";
            const scope = try testScope(arena.allocator(), &diag);
            _ = expr.evalString(arena.allocator(), text, scope) catch |e| {
                if (expected(e, &.{ error.ParseError, error.EvalError })) return;
                return e;
            };
        }
        fn condition(a: Allocator, text: []const u8, job_failed: bool, want: bool) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            var diag: []const u8 = "";
            var scope = try testScope(arena.allocator(), &diag);
            scope.job_failed = job_failed;
            try std.testing.expectEqual(want, try expr.evalCondition(arena.allocator(), text, scope));
        }
        fn interpolate(a: Allocator, text: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            var diag: []const u8 = "";
            const scope = try testScope(arena.allocator(), &diag);
            _ = expr.interpolate(arena.allocator(), text, scope) catch |e| {
                if (expected(e, &.{ error.ParseError, error.EvalError })) return;
                return e;
            };
        }
    };
    for ([_][]const u8{
        "github.event.commits.*.id",
        "contains(fromJSON('[\"a\",\"b\"]'), matrix.os) && !cancelled()",
        "format('{0}-{1}', github.ref, toJSON(steps))",
        "join(github.event.commits.*.id, ', ') == '1, 2'",
        "fromJSON('{\"n\": [1, {\"m\": true}]}').n[1].m",
        "startsWith(github.ref, 'refs/') || case(true, 1, 2)",
        // Errors, whose messages are made in the same memory.
        "fromJSON('{')",
        "format('{1}', 1)",
        "nosuch.context",
        "1 +",
    }) |text| try checkOne(S.evaluate, .{text});
    // A condition without a status function is `success() && (...)`: a failure while looking for
    // one must not run a step after a failed one.
    try checkOne(S.condition, .{ "github.ref == 'refs/heads/main'", true, false });
    try checkOne(S.condition, .{ "always() && github.ref == 'refs/heads/main'", true, true });
    try checkOne(S.condition, .{ "${{ matrix.os == 'a' }}", false, true });
    // Only the failures from one on: interpolate evaluates each expression in an arena it resets
    // with `.retain_capacity`, which tries one larger block and keeps what it has when that fails,
    // a failure swallowed on purpose.
    for ([_][]const u8{
        "a ${{ github.ref }} b ${{ format('{0}', matrix.os) }} {c}",
        "${{ toJSON(github.event) }}",
        "x ${{ fromJSON('[') }} y",
        "${{ 'unclosed'",
    }) |text| check(gpa, S.interpolate, .{text}) catch |e| {
        std.debug.print("allocation failures: failed for input \"{s}\"\n", .{text});
        return e;
    };
}

test "allocation failures: regular expressions" {
    const S = struct {
        fn run(a: Allocator, pattern: []const u8, input: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            const re = regex.Regex.compile(arena.allocator(), pattern) catch |e| {
                // Only the last pattern below is refused.
                if (expected(e, &.{error.BadPattern}) and input.len == 0) return;
                return e;
            };
            var from: usize = 0;
            while (from <= input.len) {
                const caps = (try re.find(arena.allocator(), input, from)) orelse return;
                const whole = caps.group(0).?;
                from = if (whole.end > whole.start) whole.end else whole.end + 1;
            }
        }
    };
    for ([_][2][]const u8{
        .{ "^(?<file>[^:]+):(\\d+):(\\d+): (error|warning): (.*)$", "a.zig:3:7: error: boom" },
        .{ "(a|ab)(c|bcd)(d*)", "abcd" },
        .{ "(?:(a)|b)\\1", "aa ba" },
        .{ "(?<=\\$)\\d+(?!\\.)", "$12.5 $30" },
        .{ "[^\\]a-c-]+?x{2,3}\\b", "zzxxx yx" },
        .{ "(?(1)a|b)(x)?", "bx" },
        .{ "(?<n>x)?(?(n)a|b)", "xa b" },
        .{ "(?(?=a)ab|cd)", "ab cd" },
        .{ "(?(a+)ab|cd)", "ab cd" },
        .{ "(?>a+)b|\\p{L}+", "aab é" },
        .{ "(?i)HELLO\\s+\\w+", "hello world" },
        .{ "(unclosed", "" },
    }) |c| try checkOne(S.run, .{ c[0], c[1] });
}

test "allocation failures: HPACK" {
    const S = struct {
        fn on(n: *usize, name: []const u8, value: []const u8) void {
            n.* += name.len + value.len;
        }
        fn run(a: Allocator, blocks: []const []const u8) !void {
            var d: hpack.Decoder = .{ .gpa = a };
            defer d.deinit();
            var seen: usize = 0;
            for (blocks) |b| try d.decode(b, &seen, on);
            var arena: Scratch = .init(a);
            defer arena.deinit();
            _ = try hpack.huffmanDecode(arena.allocator(), "\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff");
        }
    };
    // RFC 7541 C.3 and C.4: literals added to the dynamic table, references to them, Huffman.
    try checkOne(S.run, .{@as([]const []const u8, &.{
        "\x82\x86\x84\x41\x0fwww.example.com",
        "\x82\x86\x84\xbe\x58\x08no-cache",
        "\x82\x87\x85\xbf\x40\x0acustom-key\x0ccustom-value",
        "\x82\x86\x84\x41\x8c\xf1\xe3\xc2\xe5\xf2\x3a\x6b\xa0\xab\x90\xf4\xff",
        // A table size update that evicts, then more entries.
        "\x3f\xe1\x1f\x40\x01k\x01v",
        "\x20\x40\x01k\x01v",
    })});
}

/// A small tree for the glob walk: /w holding a/x.txt, a/b/y and b.txt.
const tree = struct {
    const kinds = [_]struct { []const u8, glob.Kind }{
        .{ "/w", .directory },     .{ "/w/a", .directory }, .{ "/w/a/x.txt", .file },
        .{ "/w/a/b", .directory }, .{ "/w/a/b/y", .file },  .{ "/w/b.txt", .file },
    };
    const lists = [_]struct { []const u8, []const []const u8 }{
        .{ "/w", &.{ "a", "b.txt" } },
        .{ "/w/a", &.{ "x.txt", "b" } },
        .{ "/w/a/b", &.{"y"} },
    };
    fn fs() glob.Fs {
        return .{ .ptr = undefined, .vtable = &.{ .stat = stat, .list = list, .realpath = null } };
    }
    fn stat(_: *anyopaque, arena: Allocator, paths: []const []const u8, _: bool) glob.Fs.Error![]const glob.Kind {
        const out = try arena.alloc(glob.Kind, paths.len);
        for (paths, out) |p, *k| {
            k.* = .missing;
            for (kinds) |e| if (std.mem.eql(u8, e[0], p)) {
                k.* = e[1];
            };
        }
        return out;
    }
    fn list(_: *anyopaque, arena: Allocator, dirs: []const []const u8) glob.Fs.Error![]const []const []const u8 {
        const out = try arena.alloc([]const []const u8, dirs.len);
        for (dirs, out) |d, *l| {
            l.* = &.{};
            for (lists) |e| if (std.mem.eql(u8, e[0], d)) {
                l.* = e[1];
            };
        }
        return out;
    }
};

test "allocation failures: hashFiles patterns and the walk" {
    const S = struct {
        fn run(a: Allocator, args: []const []const u8, want: usize) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            const parsed = switch (try glob.parse(arena.allocator(), args, "/w", "/home/u")) {
                .ok => |ok| ok,
                .invalid => return,
            };
            var why: []const u8 = "";
            switch (try glob.walk(arena.allocator(), tree.fs(), parsed.patterns, false, "/w", &why)) {
                .files => |files| try std.testing.expectEqual(want, files.len),
                .failed => return error.TestUnexpectedResult,
            }
        }
    };
    try checkOne(S.run, .{ @as([]const []const u8, &.{"**/*.txt\n!a/x.txt"}), 1 });
    try checkOne(S.run, .{ @as([]const []const u8, &.{ "a/**", "[ab]?txt", "# c" }), 3 });
    try checkOne(S.run, .{ @as([]const []const u8, &.{ "--follow-symbolic-links", "/w/../w/./b.txt" }), 0 });
    try checkOne(S.run, .{ @as([]const []const u8, &.{"--bad"}), 0 });
}

test "allocation failures: the broker's messages" {
    const S = struct {
        fn run(a: Allocator, message: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            const ar = arena.allocator();
            const mtype = (try exchange.jsonString(ar, message, "messageType")) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqualStrings("RunnerJobRequest", mtype);
            const body = (try exchange.jsonString(ar, message, "body")) orelse return error.TestUnexpectedResult;
            const req = try runservice.parseJobRequest(ar, body);
            try std.testing.expectEqualStrings("https://run.test/", req.run_service_url);
        }
    };
    try checkOne(S.run, .{
        \\{"messageId":1,"messageType":"RunnerJobRequest","body":"{\"runner_request_id\":\"r1\",\"run_service_url\":\"https://run.test/\",\"should_acknowledge\":true,\"extra\":[1]}"}
    });
}

test "allocation failures: OCI image references and registry challenges" {
    const S = struct {
        fn ref(a: Allocator, image: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            _ = registry.parseRef(arena.allocator(), image) catch |e| {
                if (expected(e, &.{error.InvalidImageReference})) return;
                return e;
            };
        }
        fn challenge(a: Allocator, text: []const u8) !void {
            var arena: Scratch = .init(a);
            defer arena.deinit();
            _ = registry.parseChallenge(arena.allocator(), text) catch |e| {
                if (expected(e, &.{error.UnsupportedAuth})) return;
                return e;
            };
        }
    };
    for ([_][]const u8{ "ubuntu", "ghcr.io/o/r:1.2", "redis@sha256:" ++ layer.repeat('a', 64), "Bad/Ref" }) |image|
        try checkOne(S.ref, .{image});
    for ([_][]const u8{
        "Bearer realm=\"https://auth.test/token\",service=\"reg\\\"x\",scope=\"repository:o/r:pull\"",
        "Basic realm=x",
        "Negotiate",
    }) |text| try checkOne(S.challenge, .{text});
}

test "allocation failures: tar headers, GNU long names and PAX records" {
    var a: std.heap.ArenaAllocator = .init(gpa);
    defer a.deinit();
    const arena = a.allocator();
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "./", .kind = .directory });
    try t.add(.{ .path = "x", .body = "pax", .pax = try std.mem.concat(arena, u8, &.{
        try layer.TestTar.paxRecord(arena, "path", "deep/" ++ layer.repeat('d', 120) ++ "/file"),
        try layer.TestTar.paxRecord(arena, "mtime", "1700000000.25"),
        try layer.TestTar.paxRecord(arena, "SCHILY.xattr.user.a", "1"),
        try layer.TestTar.paxRecord(arena, "SCHILY.xattr.security.capability", "2"),
    }) });
    try t.add(.{ .path = "l", .kind = .symlink, .link = "x" });
    const bytes = try t.finish();

    const S = struct {
        fn run(al: Allocator, tar: []const u8) !void {
            var scratch: Scratch = .init(al);
            defer scratch.deinit();
            var in: std.Io.Reader = .fixed(tar);
            var r: layer.TarReader = .{ .in = &in, .scratch = scratch.allocator() };
            var n: usize = 0;
            while (try r.next()) |e| : (n += 1) {
                if (e.kind == .file) try std.testing.expectEqual(@as(usize, 2), e.xattrs.len);
                _ = try layer.clean(scratch.allocator(), e.path);
            }
            try std.testing.expectEqual(@as(usize, 3), n);
        }
    };
    try checkOne(S.run, .{bytes});
}
