//! The job, live in GitHub's UI while it runs: its steps as they start and finish
//! (`WorkflowStepsUpdate`), and their log lines as they are logged (the WebSocket feed), as
//! actions/runner sends them. Without it GitHub shows a running job with no steps and no output
//! until `completejob`. Lines arrive from the job (any task) through the log sink's listener and
//! steps through their observer (`job_steps.Observer`); a task of its own sends both every 500 ms,
//! so neither the steps nor the log reader wait on the network. Failures are reported once and
//! never fail a job.
const std = @import("std");
const job_steps = @import("steps.zig");
const job_mod = @import("job.zig");
const sink = @import("sink.zig");
const feed = @import("github/feed.zig");
const results = @import("github/results.zig");
const timefmt = @import("timefmt.zig");
const net_client = @import("net_client.zig");
const ws_server = @import("github/ws_server.zig");

const Allocator = std.mem.Allocator;

/// A line waiting for the feed, with the number the sink gave it (`sink.CollectedLine.seq`).
pub const Pending = struct { seq: u64, text: []u8 };

pub const Live = struct {
    gpa: Allocator,
    io: std.Io,
    job: *const job_mod.Job,
    /// The runner's own log, for reporting failures (the shared, locked sink).
    log: *sink.LogSink,
    /// GitHub's id for each log step: 0 "Set up job", 1..n the job's steps (their own ids), then
    /// the runner's own steps. `completejob` uses the same ids.
    ids: []const []const u8,
    /// Forwarded the job's step events (the database's run state).
    next: ?job_steps.Observer = null,

    mu: std.Io.Mutex = .init,
    /// Lines logged but not sent, per log step (guarded by `mu`).
    /// The number a line is sent under is its own, not a count of what went before it: a line the
    /// collector dropped at its cap still used one, so counting arrivals here would renumber
    /// everything after it.
    pending: []std.ArrayList(Pending),
    /// The text in `pending` (guarded by `mu`), at most `max_pending_bytes`.
    pending_bytes: usize = 0,
    /// The steps GitHub has been told of, in the order they started (guarded by `mu`).
    steps: std.ArrayList(Step) = .empty,
    steps_changed: bool = false,
    change_order: u64 = 0,
    /// The number the next step gets, and the pre steps so far (guarded by `mu`; see `posts`).
    next_number: u32 = 1,
    pres: u32 = 0,

    socket: feed.Socket = undefined,
    feed_open: bool = false,
    /// When the feed last sent something (see `keepalive_ms`), on the awake clock (a wall clock
    /// stepped back would hold the keepalive off by the step); used by the sending task only.
    feed_last_ms: i64 = 0,
    feed_reopened: u32 = 0,
    /// Queued messages the feed lost with connections that were lost, over the job (the live view only).
    feed_unsent: u64 = 0,
    steps_failed: bool = false,
    stop: std.atomic.Value(bool) = .init(false),
    /// Set by `finish`: later lines and steps are ignored (guarded by `mu`).
    finished: bool = false,
    task: ?std.Io.Future(void) = null,

    const Step = struct {
        log_step: u32,
        number: u32,
        name: []const u8,
        completed: bool = false,
        conclusion: Conclusion = .unknown,
        started_ms: i64,
        completed_ms: i64 = 0,
    };

    /// As the results service numbers them (its protobuf enums).
    pub const Conclusion = enum(u8) {
        unknown = 0,
        success = 2,
        failure = 3,
        cancelled = 4,
        skipped = 7,
    };

    pub fn init(
        gpa: Allocator,
        arena: Allocator,
        io: std.Io,
        job: *const job_mod.Job,
        log: *sink.LogSink,
    ) !Live {
        const n = job_steps.logSteps(job.steps.len) + 1;
        const ids = try arena.alloc([]const u8, n);
        for (ids, 0..) |*id, i| {
            if (i >= 1 and i <= job.steps.len and job.steps[i - 1].id.len > 0) {
                id.* = job.steps[i - 1].id;
            } else {
                var buf: [36]u8 = undefined;
                uuid(io, &buf);
                id.* = try arena.dupe(u8, &buf);
            }
        }
        const pending = try arena.alloc(std.ArrayList(Pending), n);
        @memset(pending, .empty);
        return .{ .gpa = gpa, .io = io, .job = job, .log = log, .ids = ids, .pending = pending };
    }

    /// Connects the feed, reports "Set up job" running and starts sending. The Live must not move.
    pub fn start(l: *Live, started_ms: i64) void {
        if (l.job.runtime.feed_url.len > 0) {
            if (l.socket.open(l.gpa, l.io, l.job.runtime.feed_url, l.job.job_token)) |_| {
                l.feed_open = true;
                l.feed_last_ms = std.Io.Clock.awake.now(l.io).toMilliseconds();
            } else |e| l.say(
                "live log feed unavailable ({s}); the log appears when the job ends",
                .{@errorName(e)},
            );
        }
        l.begin(0, "Set up job", started_ms);
        l.task = l.io.concurrent(run, .{l}) catch null;
    }

    pub fn listener(l: *Live) sink.CollectSink.Listener {
        return .{ .ptr = l, .onLine = onLine };
    }

    pub fn observer(l: *Live) job_steps.Observer {
        return .{
            .ptr = l,
            .startedFn = stepStarted,
            .finishedFn = stepFinished,
            .extraStartedFn = extraStarted,
            .extraFinishedFn = extraFinished,
            .postsFn = posts,
        };
    }

    /// GitHub's numbering after the main steps (see `upload.shownSteps`): one number per step that
    /// could have a post and one more are set aside, the post steps take the last of them.
    fn posts(ptr: *anyopaque, count: u32, _: bool) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        const reserved: u32 = @as(u32, @intCast(l.job.steps.len)) + l.pres + 1;
        l.next_number = l.next_number + reserved - count;
    }

    fn onLine(ptr: *anyopaque, step: u32, seq: u64, text: []const u8) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        if (step >= l.pending.len) return;
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        if (l.finished) return;
        // Past the cap the line is left out of the live view; the log uploaded at the step's end
        // has it. The lines of a batch stay consecutive: after the first one left out, every line
        // is until the next send, whose batch starts at its own line's number.
        if (text.len > max_pending_bytes - l.pending_bytes) {
            l.pending_bytes = max_pending_bytes;
            return;
        }
        const copy = l.gpa.dupe(u8, text) catch return;
        l.pending[step].append(l.gpa, .{ .seq = seq, .text = copy }) catch return l.gpa.free(copy);
        l.pending_bytes += text.len;
    }

    /// The most text waiting for the feed. A step that logs faster than the feed sends (a million
    /// lines in a few seconds) kept every line in memory, twice once its message was built, and
    /// the runner grew by hundreds of MB; the feed is sent every `send_interval_ms`, so this still
    /// shows 2 MB a second live.
    const max_pending_bytes = 1 << 20;

    /// Steps that will not run (the job failed in "Set up job") still have their numbers in the
    /// final step list, so the steps after them start later.
    pub fn skipNumbers(l: *Live, count: u32) void {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        l.next_number += count;
    }

    /// A step started: it gets the next number (steps start in the order GitHub lists them), and
    /// "Set up job" is over once any other step starts.
    pub fn begin(l: *Live, log_step: u32, name: []const u8, started_ms: i64) void {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        _ = l.stepLocked(log_step, name, started_ms);
    }

    fn stepLocked(l: *Live, log_step: u32, name: []const u8, started_ms: i64) ?*Step {
        if (l.finished) return null;
        for (l.steps.items) |*s| if (s.log_step == log_step) return s;
        if (log_step != 0) for (l.steps.items) |*s| if (s.log_step == 0 and !s.completed) {
            s.completed = true;
            s.conclusion = .success;
            s.completed_ms = started_ms;
        };
        const name_copy = l.gpa.dupe(u8, name) catch return null;
        l.steps.append(
            l.gpa,
            .{
                .log_step = log_step,
                .number = l.next_number,
                .name = name_copy,
                .started_ms = started_ms,
            },
        ) catch {
            l.gpa.free(name_copy);
            return null;
        };
        l.next_number += 1;
        l.steps_changed = true;
        return &l.steps.items[l.steps.items.len - 1];
    }

    pub fn end(
        l: *Live,
        log_step: u32,
        name: []const u8,
        conclusion: Conclusion,
        started_ms: i64,
        completed_ms: i64,
    ) void {
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        const s = l.stepLocked(
            log_step,
            name,
            if (started_ms > 0) started_ms else completed_ms,
        ) orelse return;
        s.completed = true;
        s.conclusion = conclusion;
        s.completed_ms = completed_ms;
        l.steps_changed = true;
    }

    fn stepStarted(ptr: *anyopaque, number: u32, name: []const u8, started_ms: i64) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        l.begin(number, name, started_ms);
        if (l.next) |o| o.startedFn(o.ptr, number, name, started_ms);
    }

    fn stepFinished(ptr: *anyopaque, number: u32, res: job_steps.StepResult) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        const in_job = number >= 1 and number <= l.job.steps.len;
        const step_name = if (in_job) l.job.steps[number - 1].name else "";
        const name = if (res.name.len > 0) res.name else step_name;
        const now = std.Io.Clock.real.now(l.io).toMilliseconds();
        l.end(
            number,
            name,
            conclusionOf(res.outcome, res.continued),
            res.started_ms,
            if (res.completed_ms > 0) res.completed_ms else now,
        );
        if (l.next) |o| o.finishedFn(o.ptr, number, res);
    }

    fn extraStarted(
        ptr: *anyopaque,
        kind: job_steps.ExtraKind,
        log_step: u32,
        name: []const u8,
        started_ms: i64,
    ) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        if (kind == .pre) {
            l.mu.lockUncancelable(l.io);
            l.pres += 1;
            l.mu.unlock(l.io);
        }
        l.begin(log_step, name, started_ms);
    }

    fn extraFinished(ptr: *anyopaque, e: job_steps.ExtraStep) void {
        const l: *Live = @ptrCast(@alignCast(ptr));
        l.end(e.log_step, e.name, conclusionOf(e.outcome, false), e.started_ms, e.completed_ms);
    }

    pub fn conclusionOf(outcome: job_steps.Outcome, continued: bool) Conclusion {
        return switch (outcome) {
            .success => .success,
            .failure => if (continued) .success else .failure,
            .cancelled => .cancelled,
            .skipped, .not_run => .skipped,
        };
    }

    const send_interval_ms = 500;
    const sleep_step_ms = 50;

    /// Sends every 500 ms, sleeping in short steps: `finish` waits for this to see `stop`, and
    /// waited out the rest of a 500 ms sleep (250 ms a job on average) before the job could end.
    fn run(l: *Live) void {
        while (!l.stop.load(.acquire)) {
            var waited: u32 = 0;
            while (waited < send_interval_ms and !l.stop.load(.acquire)) : (waited += sleep_step_ms)
                l.io.sleep(.fromMilliseconds(sleep_step_ms), .awake) catch return;
            if (l.stop.load(.acquire)) return;
            l.sendPending();
        }
    }

    /// Sends what was logged and changed since the last time: the steps first, so a line's step is
    /// known when it arrives.
    fn sendPending(l: *Live) void {
        var arena_state: std.heap.ArenaAllocator = .init(l.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var steps_json: ?[]const u8 = null;
        var order: u64 = 0;
        const Batch = struct { log_step: u32, start_line: u64, lines: []Pending };
        var batches: std.ArrayList(Batch) = .empty;
        {
            l.mu.lockUncancelable(l.io);
            defer l.mu.unlock(l.io);
            if (l.steps_changed and !l.steps_failed) {
                steps_json = l.stepsJsonLocked(arena) catch null;
                l.steps_changed = false;
                l.change_order += 1;
                order = l.change_order;
            }
            for (l.pending, 0..) |*p, i| {
                if (p.items.len == 0) continue;
                const lines = p.toOwnedSlice(l.gpa) catch continue;
                batches.append(
                    arena,
                    .{ .log_step = @intCast(i), .start_line = lines[0].seq, .lines = lines },
                ) catch {
                    freeLines(l.gpa, lines);
                    continue;
                };
            }
            l.pending_bytes = 0;
        }
        if (steps_json) |js| {
            const r = results.updateSteps(arena, l.io, l.job.*, js, order);
            // A send cut short by `finish` is not a failure of the steps' update: `finish` sends them.
            if (!r.ok and !l.stop.load(.acquire)) {
                l.steps_failed = true;
                l.say("live steps unavailable ({s}); they appear when the job ends", .{r.detail});
            }
        }
        for (batches.items) |b| {
            defer freeLines(l.gpa, b.lines);
            if (!l.feed_open) continue;
            const texts = arena.alloc([]const u8, b.lines.len) catch continue;
            for (b.lines, texts) |p, *t| t.* = p.text;
            const msg = feedMessage(arena, l.ids[b.log_step], texts, b.start_line) catch continue;
            l.feedSend(msg);
        }
        // A step that prints nothing for a while (`npm install`, a compiler) would leave the feed
        // idle, and idle feeds were closed on the way within about a minute.
        const idle_ms = std.Io.Clock.awake.now(l.io).toMilliseconds() - l.feed_last_ms;
        if (l.feed_open and idle_ms >= keepalive_ms) l.feedSend(null);
    }

    const keepalive_ms = 15_000;
    /// Times the feed is opened again after it was lost, before it is given up for the job.
    const max_reopen = 3;

    /// Sends a message (a ping when null). A feed found closed is opened again and the message sent
    /// once more; when that fails too, the rest of the log appears when the job ends.
    fn feedSend(l: *Live, msg: ?[]const u8) void {
        var attempt: u32 = 0;
        while (true) : (attempt += 1) {
            const sent = if (msg) |m| l.socket.sendText(m) else l.socket.ping();
            if (sent) |_| {
                l.feed_last_ms = std.Io.Clock.awake.now(l.io).toMilliseconds();
                return;
            } else |e| {
                // `finish` cancelled the sender: it closes the feed itself. The cancel is taken up again, so
                // that every later wait of this `sendPending` (a steps update, the next batch) is
                // cancellable too.
                if (e == error.Canceled) {
                    l.io.recancel();
                    return;
                }
                // What was queued in the library and never written is lost with the connection (the
                // live view only: the log is uploaded whole at the end).
                l.feed_unsent += l.socket.unsent();
                l.socket.close(l.gpa);
                // A peer that reads nothing is not given a second connection to stall.
                if (attempt == 0 and e != error.Timeout and l.feed_reopened < max_reopen) {
                    l.feed_reopened += 1;
                    if (l.socket.open(l.gpa, l.io, l.job.runtime.feed_url, l.job.job_token)) |_| {
                        if (l.feed_unsent > 0) l.say(
                            "live log feed lost ({s}) and opened again; {d} queued messages were never sent",
                            .{ @errorName(e), l.feed_unsent },
                        );
                        continue;
                    } else |oe| if (oe == error.Canceled) {
                        // As above: `finish` closes the feed; the cancel stays this task's. The socket is
                        // closed (its handle freed): the feed is marked so, or the next batch of this
                        // `sendPending` would send on it.
                        l.feed_open = false;
                        l.io.recancel();
                        return;
                    }
                }
                l.feed_open = false;
                l.say(
                    "live log feed lost ({s}, {d} queued messages never sent); the log appears when the job ends",
                    .{ @errorName(e), l.feed_unsent },
                );
                return;
            }
        }
    }

    fn stepsJsonLocked(l: *Live, arena: Allocator) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        try w.writeByte('[');
        for (l.steps.items, 0..) |s, i| {
            if (i > 0) try w.writeByte(',');
            try writeStep(
                arena,
                w,
                l.ids[s.log_step],
                s.number,
                s.name,
                s.completed,
                s.conclusion,
                s.started_ms,
                s.completed_ms,
            );
        }
        try w.writeByte(']');
        return aw.written();
    }

    /// Ends the live view: what is left is sent, then the final step list (numbers and conclusions
    /// as completejob reports them), and the feed is closed.
    pub fn finish(l: *Live, final_steps: []const Final) void {
        if (l.finished) return;
        l.stop.store(true, .release);
        // Cancelled, not awaited: the sender may be blocked in a send to a peer that reads nothing or in
        // a request, and a job's end waits for neither (both end on a cancel, and a send also by its
        // own limit). What it had taken and not sent is not on the live feed; the log is uploaded whole.
        if (l.task) |*t| {
            t.cancel(l.io);
            l.task = null;
        }
        l.sendPending();
        if (!l.steps_failed and final_steps.len > 0) {
            var arena_state: std.heap.ArenaAllocator = .init(l.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            var aw: std.Io.Writer.Allocating = .init(arena);
            aw.writer.writeByte('[') catch return;
            for (final_steps, 0..) |s, i| {
                if (i > 0) aw.writer.writeByte(',') catch return;
                writeStep(
                    arena,
                    &aw.writer,
                    s.id,
                    s.number,
                    s.name,
                    true,
                    s.conclusion,
                    s.started_ms,
                    s.completed_ms,
                ) catch return;
            }
            aw.writer.writeByte(']') catch return;
            l.change_order += 1;
            _ = results.updateSteps(arena, l.io, l.job.*, aw.written(), l.change_order);
        }
        if (l.feed_open) {
            l.feed_open = false;
            l.socket.close(l.gpa);
        }
        l.mu.lockUncancelable(l.io);
        defer l.mu.unlock(l.io);
        l.finished = true;
        for (l.steps.items) |s| l.gpa.free(s.name);
        l.steps.deinit(l.gpa);
        for (l.pending) |*p| freePending(l.gpa, p);
    }

    pub const Final = struct {
        id: []const u8,
        number: u32,
        name: []const u8,
        conclusion: Conclusion,
        started_ms: i64,
        completed_ms: i64,
    };

    fn say(l: *Live, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "job {d}: " ++ fmt, .{l.job.check_run_id} ++ args) catch
            return;
        l.log.say(text) catch {};
    }
};

/// A random (version 4) UUID, as GitHub gives a step that has no id of its own.
fn uuid(io: std.Io, out: *[36]u8) void {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    // 8-4-4-4-12 hex digits; the sizes are fixed, so nothing can fail.
    out[0..8].* = hex[0..8].*;
    out[8] = '-';
    out[9..13].* = hex[8..12].*;
    out[13] = '-';
    out[14..18].* = hex[12..16].*;
    out[18] = '-';
    out[19..23].* = hex[16..20].*;
    out[23] = '-';
    out[24..36].* = hex[20..32].*;
}

test "uuid: version 4, variant 1, in the 8-4-4-4-12 form" {
    var out: [36]u8 = undefined;
    uuid(std.testing.io, &out);
    for (out, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => try std.testing.expectEqual(@as(u8, '-'), c),
        else => try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c)),
    };
    try std.testing.expectEqual(@as(u8, '4'), out[14]);
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", out[19]) != null);
}

fn freeLines(gpa: Allocator, lines: []const Pending) void {
    for (lines) |line| gpa.free(line.text);
    gpa.free(lines);
}

/// A step's lines not sent, and its list. (`freeLines` is for a list's owned slice: its items
/// alone are not its allocation.)
fn freePending(gpa: Allocator, p: *std.ArrayList(Pending)) void {
    for (p.items) |line| gpa.free(line.text);
    p.deinit(gpa);
}

/// A step's `status`, as the results service numbers them (its protobuf enum).
const status_in_progress = 3;
const status_completed = 6;

/// One step for `WorkflowStepsUpdate` (actions/runner's results `Step`: snake_case names, the
/// status and conclusion as their protobuf numbers).
fn writeStep(
    arena: Allocator,
    w: *std.Io.Writer,
    id: []const u8,
    number: u32,
    name: []const u8,
    completed: bool,
    conclusion: Live.Conclusion,
    started_ms: i64,
    completed_ms: i64,
) !void {
    try w.writeAll("{\"external_id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.print(",\"number\":{d},\"name\":", .{number});
    try std.json.Stringify.value(name, .{}, w);
    const status: u8 = if (completed) status_completed else status_in_progress;
    try w.print(",\"status\":{d}", .{status});
    if (started_ms > 0)
        try w.print(",\"started_at\":\"{s}\"", .{try timefmt.isoTime(arena, started_ms)});
    if (completed) {
        try w.print(",\"conclusion\":{d}", .{@backingInt(conclusion)});
        if (completed_ms > 0)
            try w.print(",\"completed_at\":\"{s}\"", .{try timefmt.isoTime(arena, completed_ms)});
    }
    try w.writeByte('}');
}

/// A feed message: actions/runner's `TimelineRecordFeedLinesWrapper`, camelCase.
pub fn feedMessage(
    arena: Allocator,
    step_id: []const u8,
    lines: []const []const u8,
    start_line: u64,
) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.print("{{\"count\":{d},\"value\":", .{lines.len});
    try std.json.Stringify.value(lines, .{}, w);
    try w.writeAll(",\"stepId\":");
    try std.json.Stringify.value(step_id, .{}, w);
    try w.print(",\"startLine\":{d}}}", .{start_line});
    return aw.written();
}

test "feed message: the lines, their step and where they start in its log" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings(
        \\{"count":2,"value":["one","two \"2\""],"stepId":"abc","startLine":5}
    , try feedMessage(a.allocator(), "abc", &.{ "one", "two \"2\"" }, 5));
}

test "steps update: in progress, then completed with a conclusion" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var aw: std.Io.Writer.Allocating = .init(a.allocator());
    try writeStep(a.allocator(), &aw.writer, "id", 2, "Build", false, .unknown, 1000, 0);
    try std.testing.expectEqualStrings("{\"external_id\":\"id\",\"number\":2,\"name\":\"Build\",\"status\":3,\"started_at\":\"1970-01-01T00:00:01.000Z\"}", aw.written());
    aw.clearRetainingCapacity();
    try writeStep(a.allocator(), &aw.writer, "id", 2, "Build", true, .failure, 1000, 2000);
    try std.testing.expectEqualStrings("{\"external_id\":\"id\",\"number\":2,\"name\":\"Build\",\"status\":6,\"started_at\":\"1970-01-01T00:00:01.000Z\",\"conclusion\":3,\"completed_at\":\"1970-01-01T00:00:02.000Z\"}", aw.written());
}

test "lines waiting for the feed are capped, and a batch stays consecutive past the cap" {
    const gpa = std.testing.allocator;
    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 9,
        .secrets = &.{},
        .steps = &.{},
    };
    var pending = [_]std.ArrayList(Pending){ .empty, .empty };
    var l: Live = .{
        .gpa = gpa,
        .io = std.testing.io,
        .job = &job,
        .log = undefined,
        .ids = &.{ "a", "b" },
        .pending = &pending,
    };
    defer for (&pending) |*p| freePending(gpa, p);
    // A step logging 8 MB faster than the feed sends: 1 MB of it waits.
    const line: [1000]u8 = @splat('x');
    var seq: u64 = 1;
    while (seq <= 8 * 1024) : (seq += 1) Live.onLine(&l, 1, seq, &line);
    try std.testing.expect(l.pending_bytes <= Live.max_pending_bytes);
    const kept = pending[1].items;
    try std.testing.expectEqual(Live.max_pending_bytes / line.len, kept.len);
    for (kept, 1..) |p, want| try std.testing.expectEqual(@as(u64, want), p.seq);
    // A short line after the cap is left out too, so the batch has no gap in it.
    Live.onLine(&l, 1, seq, "short");
    try std.testing.expectEqual(Live.max_pending_bytes / line.len, pending[1].items.len);
}

/// A Live whose feed is connected to a peer that never reads, with the feed's queue and the kernel's
/// buffers full: the next send waits.
const Jam = struct {
    server: ws_server.Server = undefined,
    pending: [2]std.ArrayList(Pending) = .{ .empty, .empty },
    out: [4096]u8 = undefined,
    w: std.Io.Writer = undefined,
    console: sink.LogSink = undefined,
    l: Live = undefined,
    url: [64]u8 = undefined,

    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 9,
        .secrets = &.{},
        .steps = &.{},
    };

    fn up(j: *Jam) !void {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        try j.server.start(gpa, io, .stall);
        errdefer j.server.stop();
        j.w = .fixed(&j.out);
        j.console = .{ .stdout = .{ .writer = &j.w } };
        j.l = .{ .gpa = gpa, .io = io, .job = &job, .log = &j.console, .ids = &.{ "a", "b" }, .pending = &j.pending };
        try j.l.socket.open(gpa, io, j.server.url(&j.url), "tok");
        // As in `down`: a failure from here on must not leave `stop` waiting on a connected client.
        errdefer j.l.socket.ws.abort();
        j.l.feed_open = true;
        // Until the library's queue and the kernel's buffers are full: a filler task sends until one
        // send waits its whole limit (the feed's 5 s) and the queue is still exactly full at its end.
        // Only the filler adds to the queue, so that means the library's writer took nothing for 5 s
        // (blocked on the kernel, or starved that long). A queue that only looked steady was not enough (CI's Database
        // tests job, under ThreadSanitizer): the writer takes a message or more after the queue
        // fills, before the kernel stops it, and wakes no one; the test's send then fit at once.
        const Filler = struct {
            ws: *net_client.Ws,
            jammed: bool = false,
            /// zr-net's `QUEUE_LIMIT` (ws.rs), which the feed keeps; the messages fill it exactly.
            const queue_limit = 64 * 1024;
            fn run(self: *@This()) void {
                const msg: [2048]u8 = @splat('s');
                comptime std.debug.assert(queue_limit % msg.len == 0);
                // Bounded, so a peer that does read never keeps the filler going: 64 MiB at most.
                for (0..32 * 1024) |_| self.ws.sendText(&msg) catch |e| {
                    if (e == error.Timeout and self.ws.counts().queued < queue_limit) continue;
                    self.jammed = e == error.Timeout;
                    return;
                };
            }
        };
        var filler: Filler = .{ .ws = &j.l.socket.ws };
        var task = try io.concurrent(Filler.run, .{&filler});
        task.await(io);
        try std.testing.expect(filler.jammed);
    }

    fn down(j: *Jam) void {
        // A test that failed before the feed was closed leaves the client connected, and the
        // server's session, once released, reads until the client goes away: `stop`, which joins
        // it, waited for good (CI's Database tests job, cut off at its time limit). The connection
        // is dropped first; on a feed already closed this does nothing.
        j.l.socket.ws.abort();
        j.server.release();
        j.server.stop();
    }
};

test "finish cancels a sender blocked on a peer that reads nothing, within a bound, and does not reopen the feed" {
    var j: Jam = .{};
    try j.up();
    defer j.down();
    const io = std.testing.io;
    const l = &j.l;
    Live.onLine(l, 1, 1, "a line the feed has no room for");
    l.task = try io.concurrent(Live.run, .{l});
    // The sender takes the batch at its 500 ms, then sends it into the full queue (its limit is
    // 5 s). Waited for by what it did, not for a time: on a loaded machine a fixed sleep could end
    // before it took the batch, and `finish` would send it itself, waiting out that limit.
    while (true) {
        l.mu.lockUncancelable(io);
        const taken = l.pending[1].items.len == 0;
        l.mu.unlock(io);
        if (taken) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    l.finish(&.{});
    // Cancelled, not waited for: a send that ran to its limit says the feed was lost to a Timeout.
    // Told by what was said, not how long it took, so a slow machine cannot fail it.
    try std.testing.expect(std.mem.indexOf(u8, j.w.buffered(), "live log feed lost") == null);
    try std.testing.expect(l.task == null);
    try std.testing.expect(!l.feed_open);
    try std.testing.expectEqual(@as(u32, 0), l.feed_reopened);
    try std.testing.expect(!l.steps_failed);
    try std.testing.expectEqual(@as(u32, 1), j.server.accepts.load(.acquire));
}

test "a send that times out drops the feed and does not open it again" {
    var j: Jam = .{};
    try j.up();
    defer j.down();
    const l = &j.l;
    defer for (&j.pending) |*p| freePending(std.testing.allocator, p);
    // `up` saw the library's writer take nothing for a whole limit: the peer reads nothing, and so
    // the queue stays full however long this send waits. Its own limit only says when it gives up.
    l.socket.ws.send_wait = .fromMilliseconds(200);
    l.feedSend("a message the full queue cannot take");
    try std.testing.expect(!l.feed_open);
    try std.testing.expectEqual(@as(u32, 0), l.feed_reopened);
    // One connection only: the stalled peer was not given a second.
    try std.testing.expectEqual(@as(u32, 1), j.server.accepts.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, j.w.buffered(), "live log feed lost (Timeout") != null);
}

test "a steps update that fails is the feed's loss of them, but one cut short by finish is not" {
    const gpa = std.testing.allocator;
    var pending = [_]std.ArrayList(Pending){ .empty, .empty };
    var out: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&out);
    var console: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var l: Live = .{ .gpa = gpa, .io = std.testing.io, .job = &Jam.job, .log = &console, .ids = &.{ "a", "b" }, .pending = &pending };
    // The job has no results endpoint, so the update fails.
    l.steps_changed = true;
    l.sendPending();
    try std.testing.expect(l.steps_failed);
    // With `stop` set (what `finish` does before it cancels), the same failure is not held against them.
    l.steps_failed = false;
    l.steps_changed = true;
    l.stop.store(true, .release);
    l.sendPending();
    try std.testing.expect(!l.steps_failed);
}
