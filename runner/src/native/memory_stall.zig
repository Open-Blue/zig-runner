//! A native job stalled at its memory limit (#854): with no swap, a step whose anonymous memory
//! fills the job's `memory.max` is not always OOM-killed. While the kernel can still reclaim page
//! cache it does, and the step's processes spend their time reclaiming and reading back what was
//! reclaimed (their executables, the files they read): no progress and no kill, until the job's
//! timeout. On #851 a step sat at 5724 MB of a 5.7 GB limit for about 15 minutes, and the log said
//! only that the job was cancelled.
//!
//! The job's step watch (`steps.Watch`, every 200 ms) looks at the job's cgroup while a step runs
//! (`Stall.check`): PSI's `full` total in `memory.pressure`, the time in which every runnable
//! process of the job was waiting for memory at once, and `memory.events`, how often the job's own
//! limit was reached: `max`, and `high` where the job's `memory.high` is the reclaim point just
//! under `memory.max` (`cgroup.reclaimHigh`, #867). There the kernel reclaims and throttles the
//! job, so a job held at its limit stays at `memory.high` and its `max` hardly moves; a lower
//! `memory.high`, the gate's for a job with swap, is a point it is slowed at, not its limit, and
//! its `high` does not count. A step is stopped when, over the whole window
//! (`RUNNER_NATIVE_MEMORY_STALL_SECS`, 120 s by default), the job's processes spent at least
//! `RUNNER_NATIVE_MEMORY_STALL_PCT` (50 % by default) of the time stalled on memory and its limit
//! was being reached all along, up to the last sample. A build that only uses its memory (a compile
//! that fills the page cache, which the kernel reclaims at the limit as it goes) reaches its limit
//! too, but its `full` stays near 0: one process making progress is enough to keep it there. A job
//! frozen by its priority (`cgroup.freeze`) is stalled on nothing.
//!
//! The window is judged by sixteen samples across it (`slots`), so the share is the window's
//! average, not one moment's, and a short stall inside a long healthy step never adds up to it.

const std = @import("std");
const admission = @import("../admission.zig");
const logfmt = @import("../logfmt.zig");
const cgroup = @import("cgroup.zig");

/// The defaults (`Config.native_memory_stall_secs`, `_pct`). Two minutes at half the time: a step
/// that pages heavily but still makes progress spends less (the root tests' thrash, a reader at a
/// 256 MB limit, 16 to 25 %; a build filling its page cache about 1 %), and one that has all but
/// stopped, as #851's 15 minutes at the limit, more. systemd-oomd, for comparison, kills a cgroup
/// at 60 % `full` (its avg10) held for 30 s.
pub const default_secs: u32 = 120;
pub const default_pct: u8 = 50;

/// Below these a setting stops builds that are only busy at their limit: a few seconds of
/// heavy reclaim (a link step, a large checkout) are normal. `zig-runner --check` fails on them
/// unless `--accept-unsafe=memory-stall` accepts them (`Config.Unsafe`).
pub const safe_min_secs: u32 = 30;
pub const safe_min_pct: u8 = 25;

/// Whether `secs` and `pct` stop healthy jobs (`safe_min_secs`, `safe_min_pct`); 0 seconds is
/// off, and safe.
pub fn unsafe(secs: u32, pct: u8) bool {
    return secs > 0 and (secs < safe_min_secs or pct < safe_min_pct);
}

/// What one sample reads of the job's cgroup.
pub const Reading = struct {
    /// PSI memory `full` `total`: microseconds every non-idle process was stalled on memory.
    full_us: u64,
    /// Times the job's limit was reached (`limitEvents`): `memory.events` `max`, and `high` where
    /// `memory.high` is the reclaim point under `memory.max`.
    limit_events: u64,
};

/// `memory.events`' count of the job's limit reached, from its `max` and `high` (`events`), with
/// `memory.high` of `high_bytes` and `memory.max` of `max_bytes` (null: `max`, none). `high`
/// counts only where `memory.high` is at the reclaim point under the limit (`cgroup.reclaimHigh`)
/// or above it: lower, it is where a job with swap is slowed, short of its limit.
pub fn limitEvents(events: []const u8, high_bytes: ?u64, max_bytes: ?u64) ?u64 {
    const max = admission.parseStat(events, "max") orelse return null;
    const high = admission.parseStat(events, "high") orelse 0;
    const limit = max_bytes orelse return max;
    const at = high_bytes orelse return max;
    return if (at >= cgroup.reclaimHigh(limit)) max +| high else max;
}

/// The `full` line's `total` of a PSI file.
pub fn parseFullTotal(text: []const u8) ?u64 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "full ")) continue;
        var fields = std.mem.tokenizeScalar(u8, l["full ".len..], ' ');
        while (fields.next()) |field| {
            if (!std.mem.startsWith(u8, field, "total=")) continue;
            return std.fmt.parseInt(u64, field["total=".len..], 10) catch null;
        }
    }
    return null;
}

/// The job's `memory.pressure` and `memory.events` under `dir`; null when either cannot be read
/// (a kernel without PSI, or `psi=0`: nothing is ever stopped there).
pub fn read(io: std.Io, dir: []const u8) ?Reading {
    var buf: [512]u8 = undefined;
    const pressure = readIn(io, dir, "memory.pressure", &buf) orelse return null;
    const full_us = parseFullTotal(pressure) orelse return null;
    const events = readIn(io, dir, "memory.events", &buf) orelse return null;
    return .{
        .full_us = full_us,
        .limit_events = limitEvents(
            events,
            admission.readCgroupBytes(io, dir, "memory.high"),
            admission.readCgroupBytes(io, dir, "memory.max"),
        ) orelse return null,
    };
}

fn readIn(io: std.Io, dir: []const u8, name: []const u8, buf: []u8) ?[]u8 {
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ dir, name }) catch return null;
    return std.Io.Dir.cwd().readFile(io, path, buf) catch null;
}

/// What a stall that stops a step was: the span its samples cover, and the share of it the job's
/// processes were stalled, in percent.
pub const Found = struct {
    window_ms: u64,
    pct: u64,
};

/// The samples of the running step's window, kept by the step watch's task alone.
pub const Window = struct {
    /// 0: off (`RUNNER_NATIVE_MEMORY_STALL_SECS=0`).
    window_ms: u64 = 0,
    pct: u8 = default_pct,
    ring: [slots]Sample = undefined,
    len: usize = 0,
    /// Where the next sample goes; once the ring is full, the oldest.
    next: usize = 0,
    /// The step the samples are of: another starts a new window.
    step: u32 = 0,

    /// Sixteen intervals across the window.
    pub const slots = 17;

    const Sample = struct { at_ms: i64, r: Reading };

    fn interval(w: *const Window) i64 {
        return @max(1, std.math.cast(i64, w.window_ms / (slots - 1)) orelse std.math.maxInt(i64));
    }

    fn reset(w: *Window) void {
        w.len = 0;
        w.next = 0;
    }

    /// Whether a sample of `step` is due at `now_ms` (any monotonic clock in ms). A new step
    /// starts a new window, with a sample now.
    pub fn due(w: *Window, step: u32, now_ms: i64) bool {
        if (w.window_ms == 0) return false;
        if (step != w.step) {
            w.step = step;
            w.reset();
            return true;
        }
        if (w.len == 0) return true;
        const last = w.ring[(w.next + slots - 1) % slots];
        return now_ms - last.at_ms >= w.interval();
    }

    /// The sample taken at `now_ms` (null: it could not be read, and the window starts again), and
    /// the stall it completes, if any: over at least the window, a share of `full` at `pct` or
    /// more, with the job's limit reached across it and since the sample before.
    pub fn add(w: *Window, now_ms: i64, reading: ?Reading) ?Found {
        const r = reading orelse {
            w.reset();
            return null;
        };
        const prev: ?Sample = if (w.len > 0) w.ring[(w.next + slots - 1) % slots] else null;
        w.ring[w.next] = .{ .at_ms = now_ms, .r = r };
        w.next = (w.next + 1) % slots;
        if (w.len < slots) w.len += 1;
        if (w.len < slots) return null;
        const oldest = w.ring[w.next];
        const span = std.math.cast(u64, now_ms - oldest.at_ms) orelse return null;
        if (span == 0 or span < w.window_ms) return null;
        // At the limit across the window, and still at it now.
        if (r.limit_events <= oldest.r.limit_events) return null;
        if (prev) |p| if (r.limit_events <= p.r.limit_events) return null;
        // us * 100 / (ms * 1000).
        const pct = (r.full_us -| oldest.r.full_us) / 10 / span;
        if (pct < w.pct) return null;
        return .{ .window_ms = span, .pct = @min(pct, 100) };
    }
};

/// The step's error line for `f`: the job's `limit` (bytes, from its `memory.max`; null for
/// none), and its memory `peak` (bytes) when known.
pub fn line(buf: []u8, limit: ?u64, peak: ?u64, f: Found) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("The job stalled at its memory limit (") catch return w.buffered();
    if (limit) |l| {
        if (l < 1 << 30)
            w.print("{d} MB", .{l >> 20}) catch return w.buffered()
        else
            w.print("{f}", .{admission.gb(l >> 20)}) catch return w.buffered();
    } else w.writeAll("max") catch return w.buffered();
    w.print(", RUNNER_NATIVE_MEMORY_MAX_MB) for {d} s: its processes spent {d}% of that time " ++
        "waiting for memory, with nothing killed, so the step was stopped.", .{
        f.window_ms / 1000,
        f.pct,
    }) catch return w.buffered();
    if (peak) |p| w.print(" The job's memory peak was {d} MB.", .{p >> 20}) catch return w.buffered();
    w.writeAll(" Give the job more memory (RUNNER_NATIVE_MEMORY_MAX_MB), or run fewer of its " ++
        "processes at once.") catch return w.buffered();
    return w.buffered();
}

/// The job's watch: its cgroup's directory, once it has one, and the window over it.
pub const Stall = struct {
    /// The job's cgroup (`cgroup.Job.dir`): its limit is what is reached. Null: no cgroup, or
    /// none yet, and nothing is looked at.
    dir: ?[]const u8 = null,
    window: Window = .{},

    /// One look while step `step` runs, at `now_ms`: the line that says why the step is to be
    /// stopped, written to `buf`, or null while it is not stalled.
    pub fn check(s: *Stall, io: std.Io, step: u32, now_ms: i64, buf: []u8) ?[]const u8 {
        const dir = s.dir orelse return null;
        if (!s.window.due(step, now_ms)) return null;
        const found = s.window.add(now_ms, read(io, dir)) orelse return null;
        const limit = admission.readCgroupBytes(io, dir, "memory.max");
        const peak = admission.readCgroupBytes(io, dir, "memory.peak") orelse
            admission.readCgroupBytes(io, dir, "memory.current");
        logfmt.warn("step_memory_stall", "step={d} window_s={d} full_pct={d} peak_mb={d} limit_mb={d}", .{
            step,
            found.window_ms / 1000,
            found.pct,
            (peak orelse 0) >> 20,
            (limit orelse 0) >> 20,
        });
        return line(buf, limit, peak, found);
    }
};

/// A window of `window_ms` fed one reading per interval from `start_ms`.
fn feed(w: *Window, step: u32, start_ms: i64, readings: []const Reading) ?Found {
    const every = w.interval();
    var found: ?Found = null;
    var at = start_ms;
    for (readings) |r| {
        defer at += every;
        if (!w.due(step, at)) continue;
        found = w.add(at, r);
    }
    return found;
}

test "memory stall: the full total is read from a PSI file" {
    try std.testing.expectEqual(@as(?u64, 98765432), parseFullTotal(
        "some avg10=12.34 avg60=3.10 avg300=0.80 total=123456789\n" ++
            "full avg10=9.00 avg60=2.00 avg300=0.50 total=98765432\n",
    ));
    try std.testing.expectEqual(@as(?u64, null), parseFullTotal("some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n"));
    try std.testing.expectEqual(@as(?u64, null), parseFullTotal("full avg10=0.00 total=x\n"));
}

test "memory stall: a window stalled at the limit is found, one that only fills its page cache is not" {
    const window_ms = 16_000;
    // Each interval (1 s) the job was stalled 900 ms of it, reaching its limit all along.
    var thrash: [Window.slots]Reading = undefined;
    for (&thrash, 0..) |*r, i| r.* = .{ .full_us = i * 900_000, .limit_events = i * 50 };
    var w: Window = .{ .window_ms = window_ms, .pct = 50 };
    const found = feed(&w, 1, 1000, &thrash) orelse return error.TestExpectedStall;
    try std.testing.expectEqual(@as(u64, window_ms), found.window_ms);
    try std.testing.expectEqual(@as(u64, 90), found.pct);
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("The job stalled at its memory limit (5.7 GB, " ++
        "RUNNER_NATIVE_MEMORY_MAX_MB) for 16 s: its processes spent 90% of that time waiting for " ++
        "memory, with nothing killed, so the step was stopped. The job's memory peak was 5724 MB. " ++
        "Give the job more memory (RUNNER_NATIVE_MEMORY_MAX_MB), or run fewer of its processes at once.", line(&buf, 5870 << 20, 5724 << 20, found));

    // A build at its limit whose page cache is reclaimed as it goes: its events grow, `full` hardly.
    var busy: [Window.slots * 2]Reading = undefined;
    for (&busy, 0..) |*r, i| r.* = .{ .full_us = i * 20_000, .limit_events = i * 50 };
    w = .{ .window_ms = window_ms, .pct = 50 };
    try std.testing.expectEqual(@as(?Found, null), feed(&w, 1, 1000, &busy));

    // Stalled, but no longer at its own limit at the end (another cause): not this.
    var left = thrash;
    left[Window.slots - 1].limit_events = left[Window.slots - 2].limit_events;
    w = .{ .window_ms = window_ms, .pct = 50 };
    try std.testing.expectEqual(@as(?Found, null), feed(&w, 1, 1000, &left));

    // Short of the window, nothing yet; a new step starts its own.
    w = .{ .window_ms = window_ms, .pct = 50 };
    try std.testing.expectEqual(@as(?Found, null), feed(&w, 1, 1000, thrash[0 .. Window.slots - 1]));
    try std.testing.expect(w.due(2, 1001));
    try std.testing.expectEqual(@as(usize, 0), w.len);

    // Off: never due.
    w = .{ .window_ms = 0 };
    try std.testing.expect(!w.due(1, 0));
    try std.testing.expectEqual(@as(?Found, null), feed(&w, 1, 1000, &thrash));

    // A reading that fails starts the window again.
    w = .{ .window_ms = window_ms, .pct = 50 };
    _ = feed(&w, 1, 1000, thrash[0..8]);
    try std.testing.expectEqual(@as(?Found, null), w.add(9000, null));
    try std.testing.expectEqual(@as(usize, 0), w.len);
}

test "memory stall: the limit is reached at memory.max, and at memory.high where that is the reclaim point under it" {
    const events = "low 0\nhigh 700\nmax 3\noom 0\noom_kill 0\n";
    const max: u64 = 256 << 20;
    // At the reclaim point under the limit, where `Job.make` puts it: both count.
    try std.testing.expectEqual(@as(?u64, 703), limitEvents(events, cgroup.reclaimHigh(max), max));
    // No memory.high (`max`): only `max`. One above the limit counts too: the kernel never
    // reaches it before `memory.max`, so its `high` is 0 there.
    try std.testing.expectEqual(@as(?u64, 3), limitEvents(events, null, max));
    try std.testing.expectEqual(@as(?u64, 703), limitEvents(events, 1 << 30, max));
    // The gate's for a job with swap, well under the limit: slowed there, not at its limit.
    try std.testing.expectEqual(@as(?u64, 3), limitEvents(events, 128 << 20, max));
    // No limit: only `max`, which then never moves.
    try std.testing.expectEqual(@as(?u64, 3), limitEvents(events, null, null));
    // No `max` line: not a memory.events the watch can read.
    try std.testing.expectEqual(@as(?u64, null), limitEvents("high 4\n", null, max));
}

test "memory stall: settings that stop healthy jobs are unsafe, off is not" {
    try std.testing.expect(!unsafe(default_secs, default_pct));
    try std.testing.expect(!unsafe(0, 0));
    try std.testing.expect(unsafe(10, default_pct));
    try std.testing.expect(unsafe(default_secs, 5));
    try std.testing.expect(!unsafe(safe_min_secs, safe_min_pct));
}
