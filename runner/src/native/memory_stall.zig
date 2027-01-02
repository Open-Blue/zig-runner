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
//! too, but its `full` stays near 0: one process making progress is enough to keep it there.
//!
//! The window is judged by sixteen samples across it (`slots`), so the share is the window's
//! average, not one moment's, and a short stall inside a long healthy step never adds up to it.
//!
//! One process inching on keeps `full` low while the rest thrash: one build ran 37 minutes
//! that way, reading the same files again at 1.3 GB/s, where 7 are enough. Slow is no proof that it
//! will not end, so such a step is told, once, and never stopped (`Stall.notice`).
//!
//! The jobs' shared total (`RUNNER_NATIVE_MEMORY_TOTAL_MB`, `memory.max` on the jobs' parent) is
//! watched the same way, beside the job's own (#902): two gson jobs at 1.4 GB each, far under
//! their own 3.5 GB, filled the jobs' 3.5 GB with the pre-warm's seed build beside them and made
//! no progress for 40 minutes, the parent's `high` climbing and its PSI `full` at 58 %. The
//! parent's `memory.events.local` is read, not its `memory.events`, which adds up its children's
//! events: a job with swap slowed at its own lower `memory.high` is not the total being reached.
//! Every job under the parent sees the same thrash, and one of them is to stop, chosen the same
//! way by each without a word between them (they may be other runners' jobs): the youngest, the
//! cgroup made last (`younger`). It has done the least work, so the least is lost; it is the one
//! whose start the total had no room for; and the order cannot change while the jobs run, as
//! "the most memory" can between two samples, which could stop two jobs or none. The next
//! youngest waits a window more (one for each job younger than itself), so a youngest that cannot
//! be stopped (between two steps, or an older runner's job) or whose end did not end the thrash
//! is followed by the next, and each is judged on a window after the stop before it: a job that
//! leaves frees what it held, so the window starts again for the others (`Neighbours`).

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
    /// Bytes of files read again after they were reclaimed (`workingset_refault_file`).
    reread: u64 = 0,
};

/// `memory.events`' count of the job's limit reached, from its `max` and `high` (`events`), with
/// `memory.high` of `high_bytes` and `memory.max` of `max_bytes` (null: `max`, none). `high`
/// counts only where `memory.high` is at the reclaim point under the limit (`cgroup.reclaimHigh`)
/// or above it: lower, it is where a job with swap is slowed, short of its limit.
fn limitEvents(events: []const u8, high_bytes: ?u64, max_bytes: ?u64) ?u64 {
    const max = admission.parseStat(events, "max") orelse return null;
    const high = admission.parseStat(events, "high") orelse 0;
    const limit = max_bytes orelse return max;
    const at = high_bytes orelse return max;
    return if (at >= cgroup.reclaimHigh(limit)) max +| high else max;
}

/// The `full` line's `total` of a PSI file.
fn parseFullTotal(text: []const u8) ?u64 {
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
    var r = readEvents(io, dir, "memory.events") orelse return null;
    var buf: [8192]u8 = undefined;
    const stat = readIn(io, dir, "memory.stat", &buf) orelse "";
    r.reread = (admission.parseStat(stat, "workingset_refault_file") orelse 0) *| std.heap.pageSize();
    return r;
}

/// The jobs' parent's (`parent`): its PSI, and its own limit reached, from `memory.events.local`
/// (`memory.events` there counts every job's own too).
fn readTotal(io: std.Io, parent: []const u8) ?Reading {
    return readEvents(io, parent, "memory.events.local");
}

fn readEvents(io: std.Io, dir: []const u8, events_name: []const u8) ?Reading {
    var buf: [512]u8 = undefined;
    const pressure = readIn(io, dir, "memory.pressure", &buf) orelse return null;
    const full_us = parseFullTotal(pressure) orelse return null;
    const events = readIn(io, dir, events_name, &buf) orelse return null;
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
    /// How long the stall has been found, sample after sample, before this one: 0 the first time.
    held_ms: u64 = 0,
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
    /// When the stall under way was first found; null while none is.
    found_ms: ?i64 = null,
    /// What was read again (`Reading.reread`) across the last window, if the limit was still being
    /// reached at its end; else 0. `Stall.notice` takes it.
    reread: u64 = 0,

    /// Sixteen intervals across the window.
    pub const slots = 17;

    const Sample = struct { at_ms: i64, r: Reading };

    fn interval(w: *const Window) i64 {
        return @max(1, std.math.cast(i64, w.window_ms / (slots - 1)) orelse std.math.maxInt(i64));
    }

    fn reset(w: *Window) void {
        w.len = 0;
        w.next = 0;
        w.found_ms = null;
        w.reread = 0;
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
        const found = w.judge(now_ms, reading) orelse {
            w.found_ms = null;
            return null;
        };
        const since = w.found_ms orelse now_ms;
        w.found_ms = since;
        return .{ .window_ms = found.window_ms, .pct = found.pct, .held_ms = std.math.cast(u64, now_ms - since) orelse 0 };
    }

    fn judge(w: *Window, now_ms: i64, reading: ?Reading) ?Found {
        w.reread = 0;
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
        w.reread = r.reread -| oldest.r.reread;
        // us * 100 / (ms * 1000).
        const pct = (r.full_us -| oldest.r.full_us) / 10 / span;
        if (pct < w.pct) return null;
        return .{ .window_ms = span, .pct = @min(pct, 100) };
    }
};

const more_memory = " Give the job more memory (the lowest of RUNNER_NATIVE_MEMORY_MAX_MB, " ++
    "RUNNER_NATIVE_MEMORY_TOTAL_MB and its container's --memory), or run fewer of its processes at once.";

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
    w.writeAll(more_memory) catch return w.buffered();
    return w.buffered();
}

/// Where a job stands among the jobs sharing its parent (`younger`).
const Rank = struct {
    /// The jobs' cgroups under the parent, this one's included.
    jobs: u32,
    /// How many of them were made after this one.
    younger: u32,
};

/// The job `dir`'s place among the cgroups beside it under `parent`, by when each was made: a
/// cgroup's inode number is its cgroup id, which the kernel hands out in increasing order (64-bit
/// since Linux 5.5), so a larger one was made later, and every runner on the parent reads the same
/// order. Null when `dir` cannot be looked at.
fn younger(io: std.Io, parent: []const u8, dir: []const u8) ?Rank {
    const own = (std.Io.Dir.cwd().statFile(io, dir, .{}) catch return null).inode;
    var d = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var rank: Rank = .{ .jobs = 0, .younger = 0 };
    var it = d.iterate();
    while (it.next(io) catch return null) |e| {
        if (e.kind != .directory) continue;
        const st = d.statFile(io, e.name, .{}) catch continue;
        rank.jobs += 1;
        if (st.inode > own) rank.younger += 1;
    }
    // Itself, if it was not listed (gone and made again between the two looks).
    rank.jobs = @max(rank.jobs, rank.younger + 1);
    return rank;
}

/// The jobs' cgroups under the parent as last looked at, by inode number, to tell when one has
/// left. A job that comes changes nothing: a stream of them must not keep a thrash from being found.
const Neighbours = struct {
    seen: [most]std.Io.File.INode = undefined,
    len: usize = 0,

    /// More jobs than one machine's pools run; one past it leaves without being noticed.
    const most = 64;

    /// Looks at `parent` again: whether a job seen the last time is gone. False when it cannot be
    /// read, and what was seen stays.
    fn left(n: *Neighbours, io: std.Io, parent: []const u8) bool {
        var d = std.Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return false;
        defer d.close(io);
        var now: [most]std.Io.File.INode = undefined;
        var len: usize = 0;
        var it = d.iterate();
        while (it.next(io) catch return false) |e| {
            if (e.kind != .directory or len == most) continue;
            now[len] = (d.statFile(io, e.name, .{}) catch continue).inode;
            len += 1;
        }
        defer {
            n.seen = now;
            n.len = len;
        }
        for (n.seen[0..n.len]) |ino| {
            if (std.mem.indexOfScalar(std.Io.File.INode, now[0..len], ino) == null) return true;
        }
        return false;
    }
};

/// The step's error line for a stall at the jobs' shared total `limit` (bytes, the parent's
/// `memory.max`), as `line` has it for the job's own: `rank` is the job's among them, `peak` its
/// own memory peak (bytes) when known.
fn totalLine(buf: []u8, limit: ?u64, peak: ?u64, rank: Rank, f: Found) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("The jobs stalled at their shared memory limit (") catch return w.buffered();
    if (limit) |l| {
        if (l < 1 << 30)
            w.print("{d} MB", .{l >> 20}) catch return w.buffered()
        else
            w.print("{f}", .{admission.gb(l >> 20)}) catch return w.buffered();
    } else w.writeAll("max") catch return w.buffered();
    w.print(", RUNNER_NATIVE_MEMORY_TOTAL_MB) for {d} s: their processes spent {d}% of that time " ++
        "waiting for memory, with nothing killed, so this job's step was stopped", .{
        (f.window_ms + f.held_ms) / 1000,
        f.pct,
    }) catch return w.buffered();
    if (rank.jobs == 1) {
        w.writeAll(": it is the only job there.") catch return w.buffered();
    } else if (rank.younger == 0) {
        w.print(": it is the youngest of the {d} jobs there, and the older ones go on.", .{rank.jobs}) catch
            return w.buffered();
    } else w.print(": {d} of the {d} jobs there {s} younger, and the youngest is stopped first, " ++
        "each next one a window later while the stall goes on.", .{
        rank.younger,
        rank.jobs,
        if (rank.younger == 1) "is" else "are",
    }) catch return w.buffered();
    if (peak) |p| w.print(" The job's memory peak was {d} MB.", .{p >> 20}) catch return w.buffered();
    w.writeAll(" Give the jobs more memory (RUNNER_NATIVE_MEMORY_TOTAL_MB), or run fewer jobs " ++
        "at once.") catch return w.buffered();
    return w.buffered();
}

/// The job's watch: its cgroup's directory, once it has one, and the windows over it and over the
/// jobs' shared total on its parent.
pub const Stall = struct {
    /// The job's cgroup (`cgroup.Job.dir`): its limit is what is reached. Null: no cgroup, or
    /// none yet, and nothing is looked at.
    dir: ?[]const u8 = null,
    window: Window = .{},
    /// Over the jobs' parent, the directory above `dir`: its `memory.max` is all jobs' total.
    total: Window = .{},
    /// The jobs sharing it.
    beside: Neighbours = .{},
    /// The step `notice` told last.
    told: u32 = 0,

    /// A window in which this many times the job's limit was read again is told.
    const reread_times = 4;

    /// Both windows of `window_ms` at `pct`, over the job's cgroup `dir` and its parent.
    pub fn init(dir: []const u8, window_ms: u64, pct: u8) Stall {
        return .{
            .dir = dir,
            .window = .{ .window_ms = window_ms, .pct = pct },
            .total = .{ .window_ms = window_ms, .pct = pct },
        };
    }

    /// One look while step `step` runs, at `now_ms`: the line that says why the step is to be
    /// stopped, written to `buf`, or null while it is not stalled.
    pub fn check(s: *Stall, io: std.Io, step: u32, now_ms: i64, buf: []u8) ?[]const u8 {
        const dir = s.dir orelse return null;
        if (s.window.due(step, now_ms)) if (s.window.add(now_ms, read(io, dir))) |found| {
            const limit = admission.readCgroupBytes(io, dir, "memory.max");
            const peak = peakOf(io, dir);
            logfmt.warn("step_memory_stall", "step={d} window_s={d} full_pct={d} peak_mb={d} limit_mb={d}", .{
                step,
                found.window_ms / 1000,
                found.pct,
                (peak orelse 0) >> 20,
                (limit orelse 0) >> 20,
            });
            return line(buf, limit, peak, found);
        };
        const parent = std.fs.path.dirname(dir) orelse return null;
        if (!s.total.due(step, now_ms)) return null;
        // One stopped or done left its memory to the others: judged on what comes after.
        if (s.beside.left(io, parent)) s.total.reset();
        const found = s.total.add(now_ms, readTotal(io, parent)) orelse return null;
        const rank = younger(io, parent, dir) orelse return null;
        // A window more for each job younger than this one: theirs come first.
        if (found.held_ms < @as(u64, rank.younger) * s.total.window_ms) return null;
        const limit = admission.readCgroupBytes(io, parent, "memory.max");
        const peak = peakOf(io, dir);
        logfmt.warn("step_memory_stall_total", "step={d} window_s={d} full_pct={d} peak_mb={d} " ++
            "total_mb={d} jobs={d} younger={d}", .{
            step,
            (found.window_ms + found.held_ms) / 1000,
            found.pct,
            (peak orelse 0) >> 20,
            (limit orelse 0) >> 20,
            rank.jobs,
            rank.younger,
        });
        return totalLine(buf, limit, peak, rank, found);
    }

    /// After a `check` that found no stall: the line that says the step is slowed at its job's limit,
    /// reading the same files again and again, written to `buf`. Once a step, which goes on.
    pub fn notice(s: *Stall, io: std.Io, buf: []u8) ?[]const u8 {
        const reread = s.window.reread;
        s.window.reread = 0;
        if (reread == 0 or s.told == s.window.step) return null;
        const limit = admission.readCgroupBytes(io, s.dir orelse return null, "memory.max") orelse return null;
        if (reread < limit *| reread_times) return null;
        s.told = s.window.step;
        const secs = s.window.window_ms / 1000;
        logfmt.warn("step_memory_reread", "step={d} window_s={d} reread_mb={d} limit_mb={d}", .{
            s.window.step, secs, reread >> 20, limit >> 20,
        });
        return std.fmt.bufPrint(buf, "##[warning]This step is slowed by its job's memory limit ({f}): with no " ++
            "room to keep the files it reads, it read {f} of them again in {d} s. It goes on." ++ more_memory, .{
            admission.gb(limit >> 20), admission.gb(reread >> 20), secs,
        }) catch null;
    }

    fn peakOf(io: std.Io, dir: []const u8) ?u64 {
        return admission.readCgroupBytes(io, dir, "memory.peak") orelse
            admission.readCgroupBytes(io, dir, "memory.current");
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
        "Give the job more memory (the lowest of RUNNER_NATIVE_MEMORY_MAX_MB, RUNNER_NATIVE_MEMORY_TOTAL_MB and its container's --memory), or run fewer of its processes at once.", line(&buf, 5870 << 20, 5724 << 20, found));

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

test "memory stall: a stall found sample after sample says how long it has held, and a break starts it again" {
    const window_ms = 16_000;
    var thrash: [Window.slots * 3]Reading = undefined;
    for (&thrash, 0..) |*r, i| r.* = .{ .full_us = i * 900_000, .limit_events = i * 50 };
    var w: Window = .{ .window_ms = window_ms, .pct = 50 };
    // The first found holds for nothing yet; one window of samples later, for a window.
    const first = feed(&w, 1, 0, thrash[0..Window.slots]) orelse return error.TestExpectedStall;
    try std.testing.expectEqual(@as(u64, 0), first.held_ms);
    const later = feed(&w, 1, 17_000, thrash[Window.slots .. Window.slots * 2 - 1]) orelse
        return error.TestExpectedStall;
    try std.testing.expectEqual(@as(u64, window_ms), later.held_ms);
    // A sample short of the limit: not found, and the next one found starts from 0.
    const at: i64 = 17_000 + window_ms;
    const last = thrash[Window.slots * 2 - 2];
    try std.testing.expectEqual(@as(?Found, null), w.add(at, .{ .full_us = last.full_us + 900_000, .limit_events = last.limit_events }));
    const again = w.add(at + 1000, .{ .full_us = thrash[Window.slots * 2].full_us, .limit_events = 1 << 20 }) orelse
        return error.TestExpectedStall;
    try std.testing.expectEqual(@as(u64, 0), again.held_ms);
}

/// A fake cgroup `name` under `dir`: `full_us` of PSI `full`, `high` events in its
/// `memory.events` (as `local` in `memory.events.local` too, for a parent), and `memory.max`
/// `max` with `memory.high` at the reclaim point under it.
fn fakeCgroup(dir: std.Io.Dir, name: []const u8, full_us: u64, high: u64, local: u64, max: u64) !void {
    const io = std.testing.io;
    var path_buf: [256]u8 = undefined;
    var buf: [256]u8 = undefined;
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/memory.pressure", .{name}),
        .data = try std.fmt.bufPrint(&buf, "some avg10=0.00 avg60=0.00 avg300=0.00 total={d}\n" ++
            "full avg10=0.00 avg60=0.00 avg300=0.00 total={d}\n", .{ full_us, full_us }),
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/memory.events", .{name}),
        .data = try std.fmt.bufPrint(&buf, "low 0\nhigh {d}\nmax 0\noom 0\noom_kill 0\n", .{high}),
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/memory.events.local", .{name}),
        .data = try std.fmt.bufPrint(&buf, "low 0\nhigh {d}\nmax 0\noom 0\noom_kill 0\n", .{local}),
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/memory.max", .{name}),
        .data = try std.fmt.bufPrint(&buf, "{d}\n", .{max}),
    });
    try dir.writeFile(io, .{
        .sub_path = try std.fmt.bufPrint(&path_buf, "{s}/memory.high", .{name}),
        .data = try std.fmt.bufPrint(&buf, "{d}\n", .{cgroup.reclaimHigh(max)}),
    });
}

test "memory stall: a thrash at the jobs' shared total stops the youngest job first, the next a window later" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // #902's: the jobs' 3.5 GB, each job's own 3.5 GB too, which neither comes near.
    const total: u64 = 3758096384;
    try tmp.dir.createDirPath(io, "jobs/a");
    try tmp.dir.createDirPath(io, "jobs/b");
    const parent = try tmp.dir.realPathFileAlloc(io, "jobs", arena);
    const dirs = [2][]const u8{ try std.fmt.allocPrint(arena, "{s}/a", .{parent}), try std.fmt.allocPrint(arena, "{s}/b", .{parent}) };
    // Which was made last is the kernel's order on a cgroup file system (its ids); here, the
    // file system's inode numbers, read the same way.
    const ino = [2]u64{
        (try std.Io.Dir.cwd().statFile(io, dirs[0], .{})).inode,
        (try std.Io.Dir.cwd().statFile(io, dirs[1], .{})).inode,
    };
    const young: usize = if (ino[1] > ino[0]) 1 else 0;
    const old = 1 - young;
    const ry = younger(io, parent, dirs[young]) orelse return error.TestUnexpectedResult;
    const ro = younger(io, parent, dirs[old]) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(Rank{ .jobs = 2, .younger = 0 }, ry);
    try std.testing.expectEqual(Rank{ .jobs = 2, .younger = 1 }, ro);
    try tmp.dir.writeFile(io, .{ .sub_path = "jobs/a/memory.peak", .data = "1463812096\n" });

    const window_ms = 1600;
    const every = window_ms / (Window.slots - 1);
    for ([_]struct { local: bool, stops: bool }{ .{ .local = true, .stops = true }, .{ .local = false, .stops = false } }) |case| {
        var stalls = [2]Stall{ .init(dirs[0], window_ms, 50), .init(dirs[1], window_ms, 50) };
        var stopped: [2]?i64 = .{ null, null };
        var lines: [2][512]u8 = undefined;
        var lens: [2]usize = .{ 0, 0 };
        var now: i64 = 0;
        while (now <= 4 * window_ms) : (now += every) {
            const ms: u64 = @abs(now);
            // Each job busy, its own limit never reached; the parent stalled 60 % of the time,
            // at its own limit all along (`local`), or only in what its children's events add
            // up to: a job with swap slowed at its lower memory.high.
            try fakeCgroup(tmp.dir, "jobs/a", ms * 10, 0, 0, total);
            try fakeCgroup(tmp.dir, "jobs/b", ms * 10, if (case.local) 0 else ms, 0, total);
            try fakeCgroup(tmp.dir, "jobs", ms * 600, ms, if (case.local) ms else 0, total);
            for (&stalls, 0..) |*st, i| {
                if (stopped[i] != null) continue;
                const l = st.check(io, 1, now, &lines[i]) orelse continue;
                stopped[i] = now;
                lens[i] = l.len;
            }
        }
        if (!case.stops) {
            try std.testing.expectEqual([2]?i64{ null, null }, stopped);
            continue;
        }
        // The youngest once the window was seen whole; the older a window after (the youngest's
        // stop is the test's to make here, and the thrash went on).
        try std.testing.expectEqual(@as(?i64, window_ms), stopped[young]);
        try std.testing.expectEqual(@as(?i64, 2 * window_ms), stopped[old]);
        const want_young = "The jobs stalled at their shared memory limit (3.5 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB) " ++
            "for 1 s: their processes spent 60% of that time waiting for memory, with nothing killed, so " ++
            "this job's step was stopped: it is the youngest of the 2 jobs there, and the older ones go on.";
        const want_old = "The jobs stalled at their shared memory limit (3.5 GB, RUNNER_NATIVE_MEMORY_TOTAL_MB) " ++
            "for 3 s: their processes spent 60% of that time waiting for memory, with nothing killed, so " ++
            "this job's step was stopped: 1 of the 2 jobs there is younger, and the youngest is stopped " ++
            "first, each next one a window later while the stall goes on.";
        const peak = " The job's memory peak was 1396 MB.";
        const advice = " Give the jobs more memory (RUNNER_NATIVE_MEMORY_TOTAL_MB), or run fewer jobs at once.";
        const got_young = lines[young][0..lens[young]];
        const got_old = lines[old][0..lens[old]];
        const peak_young = if (young == 0) peak else "";
        const peak_old = if (old == 0) peak else "";
        try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ want_young, peak_young, advice }), got_young);
        try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ want_old, peak_old, advice }), got_old);
    }
}

test "memory stall: a job that leaves gives those left at the shared total a whole window more" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const total: u64 = 3758096384;
    const window_ms = 1600;
    const every = window_ms / (Window.slots - 1);
    // One leaves just before the window of the job watched is full, or after it was found and waits
    // for a younger one's; another comes as it goes, so that as many are there as before; or one
    // only comes, which changes nothing.
    const Case = struct { at: i64, leaves: bool, comes: bool, stops: i64 };
    for ([_]Case{
        .{ .at = window_ms - every, .leaves = true, .comes = false, .stops = 2 * window_ms - every },
        .{ .at = window_ms - every, .leaves = true, .comes = true, .stops = 2 * window_ms - every },
        .{ .at = window_ms - every, .leaves = false, .comes = true, .stops = window_ms },
    }) |case| for (0..3) |older| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        // A file system hands out inode numbers in its own order: make the three first, then name
        // them by their numbers, so that the job watched has 0, 1 and 2 of the others older than it.
        const Dir = struct { name: []const u8, inode: std.Io.File.INode };
        var dirs: [3]Dir = undefined;
        for (&dirs, [_][]const u8{ "a", "b", "c" }) |*d, name| {
            try tmp.dir.createDirPath(io, name);
            d.* = .{ .name = name, .inode = (try tmp.dir.statFile(io, name, .{})).inode };
        }
        std.mem.sort(Dir, &dirs, {}, struct {
            fn before(_: void, x: Dir, y: Dir) bool {
                return x.inode < y.inode;
            }
        }.before);
        const other = dirs[if (older == 0) 1 else 0].name;
        const new = dirs[if (older == 2) 1 else 2].name;
        try tmp.dir.createDirPath(io, "jobs");
        try tmp.dir.rename(other, tmp.dir, "jobs/other", io);
        try tmp.dir.rename(dirs[older].name, tmp.dir, "jobs/mine", io);
        const parent = try tmp.dir.realPathFileAlloc(io, "jobs", arena);
        const mine = try std.fmt.allocPrint(arena, "{s}/mine", .{parent});
        var stall: Stall = .init(mine, window_ms, 50);
        var stopped: ?i64 = null;
        var now: i64 = 0;
        while (now <= 5 * window_ms and stopped == null) : (now += every) {
            const ms: u64 = @abs(now);
            if (now == case.at) {
                if (case.comes) try tmp.dir.rename(new, tmp.dir, "jobs/new", io);
                if (case.leaves) try tmp.dir.deleteTree(io, "jobs/other");
            }
            try fakeCgroup(tmp.dir, "jobs/mine", ms * 10, 0, 0, total);
            try fakeCgroup(tmp.dir, "jobs", ms * 600, ms, ms, total);
            var buf: [512]u8 = undefined;
            const said = stall.check(io, 1, now, &buf) orelse continue;
            if (case.leaves and !case.comes) try std.testing.expect(std.mem.indexOf(u8, said, "it is the only job there. ") != null);
            stopped = now;
        }
        const got = stopped orelse return error.TestExpectedStall;
        // A window more for each younger job that is there at the end.
        var want = case.stops;
        if (!case.leaves and older == 0) want += window_ms;
        if (case.comes and older < 2) want += window_ms;
        if (got != want) {
            std.debug.print("stopped at {d}, not {d}, with {d} older: {any}\n", .{ got, want, older, case });
            return error.TestUnexpectedResult;
        }
    };
}

test "memory stall: the longest line for a stall at the shared total fits the step's" {
    var buf: [512]u8 = undefined;
    const l = totalLine(&buf, std.math.maxInt(u64), std.math.maxInt(u64), .{ .jobs = std.math.maxInt(u32), .younger = std.math.maxInt(u32) - 1 }, .{
        .window_ms = std.math.maxInt(u64) / 2,
        .held_ms = std.math.maxInt(u64) / 2,
        .pct = 100,
    });
    try std.testing.expect(std.mem.endsWith(u8, l, "run fewer jobs at once."));
}

test "memory stall: settings that stop healthy jobs are unsafe, off is not" {
    try std.testing.expect(!unsafe(default_secs, default_pct));
    try std.testing.expect(!unsafe(0, 0));
    try std.testing.expect(unsafe(10, default_pct));
    try std.testing.expect(unsafe(default_secs, 5));
    try std.testing.expect(!unsafe(safe_min_secs, safe_min_pct));
}
