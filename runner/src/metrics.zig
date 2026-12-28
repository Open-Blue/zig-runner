//! What the pool counts, for Prometheus (`RUNNER_METRICS_LISTEN`, docs/OPERATIONS.md, "Metrics"):
//! the health and job-end lines' figures as numbers to graph, at `GET /metrics` on an address the
//! operator names. Off by default.
//!
//! A scrape never holds a job up. A job only adds to atomics (`Metrics.Job`); one connection is
//! served at a time, for at most `Server.deadline`, from buffers of a fixed size; and the memory
//! gate is read for at most one scrape in `Server.fresh_ms`, however often it is asked. An address that cannot be listened on
//! is a warning, and the pool runs without (`loop.poolWith`).
//!
//! No label names a repository, a workflow, a job or a branch: whoever reads the numbers learns how
//! busy the machine is, not with what. A job cannot read them: the host's firewall drops what a
//! root runner's jobs send to the host itself (`native/nft.zig`), and a rootless runner, whose
//! jobs are on the host's own network, refuses the setting (`refusal`).
const std = @import("std");
const admission = @import("admission.zig");
const build_version = @import("version.zig");
const disk = @import("native/disk.zig");
const logfmt = @import("logfmt.zig");
const proc_stats = @import("proc_stats.zig");
const Store = @import("native/Store.zig");

const net = std.Io.net;
const Counter = std.atomic.Value(u64);

/// `RUNNER_METRICS_LISTEN`: an IP address and a port, `127.0.0.1:9464` or `[::1]:9464`; null for
/// anything else. The port is asked for by number, since a scraper has to know it.
pub fn parseListen(text: []const u8) ?net.IpAddress {
    const addr = net.IpAddress.parseLiteral(text) catch return null;
    return if (addr.getPort() == 0) null else addr;
}

/// Why a runner of user `euid` may not serve metrics, or null: a rootless job without services
/// runs on the host's own network, and would read them.
pub fn refusal(listen: ?net.IpAddress, euid: u32) ?[]const u8 {
    if (listen == null or euid == 0) return null;
    return "metrics need a root runner (a rootless runner's jobs are on the host's network, and " ++
        "could read them); unset it";
}

/// How a job ended, as the platform was told; `runner_error` when the runner ended it early
/// without a result.
pub const Result = enum {
    success,
    failure,
    cancelled,
    runner_error,

    pub fn of(cancelled: bool, succeeded: bool) Result {
        if (cancelled) return .cancelled;
        return if (succeeded) .success else .failure;
    }
};

/// Counts by upper bound in seconds, and their sum: Prometheus's histogram.
fn Histogram(comptime bounds: []const u32) type {
    return struct {
        /// One per bound, and one past the last; each holds only its own, and `write` adds them up.
        counts: [bounds.len + 1]Counter = @splat(.init(0)),
        sum_ms: Counter = .init(0),

        fn add(h: *@This(), ms: i64) void {
            const v = std.math.cast(u64, ms) orelse 0;
            const i = for (bounds, 0..) |b, i| {
                if (v <= @as(u64, b) * std.time.ms_per_s) break i;
            } else bounds.len;
            _ = h.counts[i].fetchAdd(1, .monotonic);
            _ = h.sum_ms.fetchAdd(v, .monotonic);
        }

        fn write(h: *const @This(), w: *std.Io.Writer, name: []const u8, help: []const u8) std.Io.Writer.Error!void {
            try head(w, name, "histogram", help);
            var n: u64 = 0;
            for (bounds, h.counts[0..bounds.len]) |b, *c| {
                n += c.load(.monotonic);
                try w.print("{s}_bucket{{le=\"{d}\"}} {d}\n", .{ name, b, n });
            }
            n += h.counts[bounds.len].load(.monotonic);
            const ms = h.sum_ms.load(.monotonic);
            try w.print("{s}_bucket{{le=\"+Inf\"}} {d}\n{s}_sum {d}.{d:0>3}\n{s}_count {d}\n", .{
                name, n, name, ms / 1000, ms % 1000, name, n,
            });
        }
    };
}

fn head(w: *std.Io.Writer, name: []const u8, kind: []const u8, help: []const u8) std.Io.Writer.Error!void {
    try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n", .{ name, help, name, kind });
}

fn gauge(w: *std.Io.Writer, name: []const u8, help: []const u8, value: ?u64) std.Io.Writer.Error!void {
    const v = value orelse return;
    try head(w, name, "gauge", help);
    try w.print("{s} {d}\n", .{ name, v });
}

/// The pool's counts, one per process, shared by its runners (`loop.Runner.metrics`).
pub const Metrics = struct {
    io: std.Io,
    /// The runners of the pool.
    runners: u32,
    gate: ?*admission.Admission = null,
    /// The native store's directory, for the room on its disk; empty for none.
    store: []const u8 = "",
    busy: std.atomic.Value(u32) = .init(0),
    waiting: std.atomic.Value(u32) = .init(0),
    ended: [std.enums.values(Result).len]Counter = @splat(.init(0)),
    duration: Histogram(&.{ 5, 15, 30, 60, 120, 300, 600, 1200, 1800, 3600, 7200 }) = .{},
    wait: Histogram(&.{ 1, 5, 15, 30, 60, 120, 300, 600, 1800, 3600 }) = .{},
    cache_steps: Counter = .init(0),
    cache_replayed: Counter = .init(0),

    /// A job of a pool that counts, from when the runner has it to its teardown's end; every call
    /// does nothing in a pool that does not.
    pub const Job = struct {
        m: ?*Metrics,
        since_ms: i64 = 0,
        waits: bool = true,
        done: bool = false,

        pub fn begin(metrics: ?*Metrics) Job {
            const m = metrics orelse return .{ .m = null };
            _ = m.busy.fetchAdd(1, .monotonic);
            _ = m.waiting.fetchAdd(1, .monotonic);
            return .{ .m = m, .since_ms = m.now() };
        }

        /// The memory gate let it through: its steps are next.
        pub fn started(j: *Job) void {
            const m = j.m orelse return;
            const t = m.now();
            m.wait.add(t - j.since_ms);
            _ = m.waiting.fetchSub(1, .monotonic);
            j.waits = false;
            j.since_ms = t;
        }

        pub fn finished(j: *Job, result: Result) void {
            const m = j.m orelse return;
            m.duration.add(m.now() - j.since_ms);
            m.count(result);
            j.done = true;
        }

        pub fn end(j: *Job) void {
            const m = j.m orelse return;
            if (j.waits) _ = m.waiting.fetchSub(1, .monotonic);
            if (!j.done) m.count(.runner_error);
            _ = m.busy.fetchSub(1, .monotonic);
        }
    };

    /// A job ended so; on its own for one the runner could not read, which never waited or ran.
    pub fn count(m: *Metrics, result: Result) void {
        _ = m.ended[@backingInt(result)].fetchAdd(1, .monotonic);
    }

    /// A job with step caching had `steps` steps, `replayed` of them from the cache.
    pub fn cached(m: *Metrics, steps: usize, replayed: usize) void {
        _ = m.cache_steps.fetchAdd(steps, .monotonic);
        _ = m.cache_replayed.fetchAdd(replayed, .monotonic);
    }

    /// For tests: the endpoint's text, now.
    pub fn textForTest(m: *Metrics, buf: []u8) ![]const u8 {
        var w: std.Io.Writer = .fixed(buf);
        try m.write(&w);
        return w.buffered();
    }

    fn now(m: *const Metrics) i64 {
        return std.Io.Clock.awake.now(m.io).toMilliseconds();
    }

    /// Everything, in Prometheus's text format. A figure that cannot be read is left out.
    fn write(m: *Metrics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try head(w, "zig_runner_build_info", "gauge", "The runner's version, as a label.");
        // Printable, or it would end the label: the version is `git describe`'s or a build flag's.
        try w.writeAll("zig_runner_build_info{version=\"");
        for (build_version.string) |c| try w.writeByte(if (c > ' ' and c < 0x7f and c != '"' and c != '\\') c else '_');
        try w.writeAll("\"} 1\n");

        const busy = m.busy.load(.monotonic);
        try head(w, "zig_runner_runners", "gauge", "Runners of the pool, by whether they have a job.");
        try w.print("zig_runner_runners{{state=\"busy\"}} {d}\nzig_runner_runners{{state=\"idle\"}} {d}\n", .{ busy, m.runners -| busy });
        try gauge(w, "zig_runner_jobs_waiting", "Jobs a runner has that wait for room in memory.", m.waiting.load(.monotonic));
        try head(w, "zig_runner_jobs_total", "counter", "Jobs ended, by result.");
        for (std.enums.values(Result), &m.ended) |r, *n|
            try w.print("zig_runner_jobs_total{{result=\"{t}\"}} {d}\n", .{ r, n.load(.monotonic) });
        try m.duration.write(w, "zig_runner_job_duration_seconds", "From a job's start, once it has room, to its result.");
        try m.wait.write(w, "zig_runner_job_wait_seconds", "From the runner having a job to its start: the wait for room in memory.");
        try head(w, "zig_runner_step_cache_steps_total", "counter", "Steps of the jobs that ran with step caching on.");
        try w.print("zig_runner_step_cache_steps_total {d}\n", .{m.cache_steps.load(.monotonic)});
        try head(w, "zig_runner_step_cache_replayed_total", "counter", "Of those, the steps replayed from the cache.");
        try w.print("zig_runner_step_cache_replayed_total {d}\n", .{m.cache_replayed.load(.monotonic)});

        if (m.gate) |a| {
            const g = a.gauges();
            try gauge(w, "zig_runner_memory_available_bytes", "The machine's MemAvailable.", bytes(g.available_mb));
            try gauge(w, "zig_runner_memory_floor_bytes", "What the memory gate keeps available (RUNNER_MIN_MEM_AVAILABLE_MB).", bytes(g.floor_mb));
            try gauge(w, "zig_runner_memory_reserved_bytes", "What the memory gate has reserved for jobs.", bytes(g.reserved_mb));
            try gauge(w, "zig_runner_jobs_memory_bytes", "The running jobs' working sets, together.", bytes(g.jobs_mb));
            try gauge(w, "zig_runner_jobs_memory_limit_bytes", "The most all jobs may take together (RUNNER_NATIVE_MEMORY_TOTAL_MB).", bytes(g.jobs_limit_mb));
            if (g.pressure) |p| {
                try head(w, "zig_runner_memory_pressure_percent", "gauge", "The share of the last 10 s some task waited for memory (PSI).");
                try w.print("zig_runner_memory_pressure_percent {d}.{d:0>2}\n", .{ p / 100, p % 100 });
            }
        }

        // The maximum until a job's end has gone through the store.
        const held = Store.knownBytes();
        try gauge(w, "zig_runner_store_layers_bytes", "The native store's layers.", if (held == std.math.maxInt(u64)) null else held);
        var path_buf: [std.Io.Dir.max_path_bytes + 1]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&path_buf);
        if (m.store.len > 0) if (disk.space(fixed.allocator(), m.store)) |s| {
            try gauge(w, "zig_runner_store_disk_free_bytes", "Free on the disk the store is on.", s.available);
            try gauge(w, "zig_runner_store_disk_size_bytes", "The size of that disk.", s.total);
        };

        const p = proc_stats.read();
        try gauge(w, "zig_runner_process_resident_bytes", "The runner process's resident memory, without its jobs'.", if (p.rss_kb) |k| k * 1024 else null);
        try gauge(w, "zig_runner_process_heap_bytes", "What the runner has allocated and not freed.", p.heap_bytes);
        try gauge(w, "zig_runner_process_threads", "The runner process's threads.", wide(p.threads));
        try gauge(w, "zig_runner_process_open_fds", "The runner process's open descriptors.", wide(p.fds));
        try gauge(w, "zig_runner_process_mounts", "Mounts in the runner's namespace.", wide(p.mounts));
    }
};

fn wide(n: ?u32) ?u64 {
    return n orelse null;
}

fn bytes(mb: ?u64) ?u64 {
    return if (mb) |v| v *| (1024 * 1024) else null;
}

/// `GET /metrics` and nothing else, one connection at a time.
pub const Server = struct {
    metrics: *Metrics,
    listener: net.Server,
    /// The longest one connection is served, from its first byte to its last.
    deadline: std.Io.Duration = .fromSeconds(5),
    /// How old an answer may be: a scrape sooner after another gets the same one.
    fresh_ms: i64 = 1000,
    made_ms: ?i64 = null,
    len: usize = 0,
    text: [text_max]u8 = undefined,

    const text_max = 16 * 1024;
    /// The longest request head read.
    const request_max = 4096;
    const Ended = union(enum) { answered: void, late: void };

    /// Not `reuse_address`: that sets SO_REUSEPORT too, and a second pool given the same address
    /// would share it, each scrape answered by either.
    pub fn listen(metrics: *Metrics, addr: net.IpAddress) net.IpAddress.ListenError!Server {
        return .{ .metrics = metrics, .listener = try addr.listen(metrics.io, .{ .kernel_backlog = 8 }) };
    }

    /// Serves until cancelled.
    pub fn run(s: *Server) void {
        const io = s.metrics.io;
        while (true) {
            const stream = s.listener.accept(io) catch |e| {
                if (e == error.Canceled) return;
                // Out of descriptors, say: tried again, not in a spin.
                logfmt.warn("metrics_accept", "err={t}", .{e});
                io.sleep(.fromSeconds(5), .awake) catch return;
                continue;
            };
            s.serve(stream) catch return;
        }
    }

    fn serve(s: *Server, stream: net.Stream) error{Canceled}!void {
        const io = s.metrics.io;
        defer stream.close(io);
        var buf: [2]Ended = undefined;
        var sel: std.Io.Select(Ended) = .init(io, &buf);
        // Whichever ends first ends the other, on every way out.
        defer while (sel.cancel()) |_| {};
        // Without its timer a connection could hold the endpoint for good: closed unanswered.
        sel.concurrent(.late, wait, .{ io, s.deadline }) catch return;
        sel.concurrent(.answered, answer, .{ s, stream }) catch return;
        _ = try sel.await();
    }

    fn wait(io: std.Io, d: std.Io.Duration) void {
        io.sleep(d, .awake) catch return;
    }

    /// One request's answer; a client that went away, or was cut at the deadline, is no concern.
    fn answer(s: *Server, stream: net.Stream) void {
        s.respond(stream) catch return;
    }

    fn respond(s: *Server, stream: net.Stream) !void {
        const io = s.metrics.io;
        var in: [request_max]u8 = undefined;
        var out: [1024]u8 = undefined;
        var r = stream.reader(io, &in);
        var w = stream.writer(io, &out);
        var http = std.http.Server.init(&r.interface, &w.interface);
        var req = try http.receiveHead();
        const target = req.head.target;
        const path = target[0 .. std.mem.indexOfScalar(u8, target, '?') orelse target.len];
        if (!std.mem.eql(u8, path, "/metrics"))
            return req.respond("not found\n", .{ .status = .not_found, .keep_alive = false });
        if (req.head.method != .GET) return req.respond("GET only\n", .{
            .status = .method_not_allowed,
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "allow", .value = "GET" }},
        });
        try req.respond(try s.current(), .{
            .keep_alive = false,
            .extra_headers = &.{.{ .name = "content-type", .value = "text/plain; version=0.0.4; charset=utf-8" }},
        });
    }

    fn current(s: *Server) ![]const u8 {
        const t = s.metrics.now();
        if (s.made_ms == null or t - s.made_ms.? >= s.fresh_ms) {
            s.made_ms = null;
            var w: std.Io.Writer = .fixed(&s.text);
            try s.metrics.write(&w);
            s.len = w.end;
            s.made_ms = t;
        }
        return s.text[0..s.len];
    }
};

const testing = std.testing;

/// Sends `request` to `addr` and reads to the connection's end, into `buf`: what came.
fn exchange(addr: net.IpAddress, request: []const u8, buf: []u8) ![]const u8 {
    const stream = try addr.connect(testing.io, .{ .mode = .stream });
    defer stream.close(testing.io);
    var out: [256]u8 = undefined;
    var w = stream.writer(testing.io, &out);
    try w.interface.writeAll(request);
    try w.interface.flush();
    var in: [1024]u8 = undefined;
    var r = stream.reader(testing.io, &in);
    var got: std.Io.Writer = .fixed(buf);
    _ = try r.interface.streamRemaining(&got);
    return got.buffered();
}

/// For tests outside this file: the body of `GET /metrics` at `addr`.
pub fn scrapeForTest(arena: std.mem.Allocator, addr: net.IpAddress) ![]const u8 {
    const buf = try arena.alloc(u8, 2 * Server.text_max);
    const text = try exchange(addr, "GET /metrics HTTP/1.1\r\nhost: t\r\n\r\n", buf);
    if (!std.mem.startsWith(u8, text, "HTTP/1.1 200 ")) return error.NotServed;
    return text[(std.mem.indexOf(u8, text, "\r\n\r\n") orelse return error.NotServed) + 4 ..];
}

pub fn expectLine(text: []const u8, line: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, l, line)) return;
    std.debug.print("no line '{s}' in:\n{s}\n", .{ line, text });
    return error.NoSuchLine;
}

test "a job is counted from when the runner has it to its end, by result, its wait and its run apart" {
    var m: Metrics = .{ .io = testing.io, .runners = 3 };
    var buf: [Server.text_max]u8 = undefined;
    var job: Metrics.Job = .begin(&m);
    var text = try m.textForTest(&buf);
    try expectLine(text, "zig_runner_runners{state=\"busy\"} 1");
    try expectLine(text, "zig_runner_runners{state=\"idle\"} 2");
    try expectLine(text, "zig_runner_jobs_waiting 1");
    // Let through after 20 s, and done 100 s later.
    job.since_ms -= 20_000;
    job.started();
    text = try m.textForTest(&buf);
    try expectLine(text, "zig_runner_jobs_waiting 0");
    try expectLine(text, "zig_runner_job_wait_seconds_bucket{le=\"15\"} 0");
    try expectLine(text, "zig_runner_job_wait_seconds_bucket{le=\"600\"} 1");
    try expectLine(text, "zig_runner_job_duration_seconds_count 0");
    job.since_ms -= 100_000;
    job.finished(.of(false, true));
    // Its teardown is not over: the runner takes no other job yet.
    try expectLine(try m.textForTest(&buf), "zig_runner_runners{state=\"busy\"} 1");
    job.end();
    // One the runner gave up on while it waited.
    var lost: Metrics.Job = .begin(&m);
    lost.end();
    m.cached(5, 3);
    text = try m.textForTest(&buf);
    try expectLine(text, "zig_runner_runners{state=\"busy\"} 0");
    try expectLine(text, "zig_runner_jobs_waiting 0");
    try expectLine(text, "zig_runner_jobs_total{result=\"success\"} 1");
    try expectLine(text, "zig_runner_jobs_total{result=\"failure\"} 0");
    try expectLine(text, "zig_runner_jobs_total{result=\"runner_error\"} 1");
    try expectLine(text, "zig_runner_job_duration_seconds_bucket{le=\"60\"} 0");
    try expectLine(text, "zig_runner_job_duration_seconds_bucket{le=\"+Inf\"} 1");
    try expectLine(text, "zig_runner_job_duration_seconds_count 1");
    try expectLine(text, "zig_runner_step_cache_steps_total 5");
    try expectLine(text, "zig_runner_step_cache_replayed_total 3");
    try testing.expectEqual(Result.cancelled, Result.of(true, false));
    try testing.expectEqual(Result.failure, Result.of(false, false));
    // A pool that serves no metrics counts nothing, and its jobs run the same.
    var none: Metrics.Job = .begin(null);
    none.started();
    none.finished(.success);
    none.end();
}

test "a histogram's buckets add up, a bound's own value in it, and its sum is in seconds" {
    var h: Histogram(&.{ 1, 5 }) = .{};
    for ([_]i64{ 0, 1000, 1001, 5000, 5001, -7 }) |ms| h.add(ms);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.write(&w, "x", "X.");
    try testing.expectEqualStrings(
        \\# HELP x X.
        \\# TYPE x histogram
        \\x_bucket{le="1"} 3
        \\x_bucket{le="5"} 5
        \\x_bucket{le="+Inf"} 6
        \\x_sum 12.002
        \\x_count 6
        \\
    , w.buffered());
}

test "the memory gate's figures are bytes, and every number fits the answer's buffer at its longest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "meminfo", .data = "MemAvailable: 2097152 kB\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "psi", .data = "some avg10=1.50 avg60=0 avg300=0 total=1\nfull avg10=0.00 avg60=0 avg300=0 total=1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "memory.max", .data = "3145728\n" });
    var path_buf: [3][128]u8 = undefined;
    var slots: [2]admission.Admission.Slot = undefined;
    var gate: admission.Admission = .init(testing.io, .{ .min_available_mb = 512 }, &slots);
    gate.paths.meminfo = try std.fmt.bufPrint(&path_buf[0], ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path});
    gate.paths.pressure = try std.fmt.bufPrint(&path_buf[1], ".zig-cache/tmp/{s}/psi", .{tmp.sub_path});
    const dir = try std.fmt.bufPrint(&path_buf[2], ".zig-cache/tmp/{s}", .{tmp.sub_path});
    gate.watchTotal(dir, 7);
    var m: Metrics = .{ .io = testing.io, .runners = 1, .gate = &gate, .store = dir };
    // A runner that polls reserves what a job of no known name does.
    var g: admission.Gate = .{ .pool = &gate, .slot = 0 };
    _ = g.check();
    defer g.leave(false);
    var buf: [Server.text_max]u8 = undefined;
    const text = try m.textForTest(&buf);
    try expectLine(text, "zig_runner_memory_available_bytes 2147483648");
    try expectLine(text, "zig_runner_memory_floor_bytes 536870912");
    try expectLine(text, "zig_runner_jobs_memory_bytes 0");
    try expectLine(text, "zig_runner_jobs_memory_limit_bytes 3145728");
    try expectLine(text, "zig_runner_memory_pressure_percent 1.50");
    try testing.expect(std.mem.indexOf(u8, text, "\nzig_runner_memory_reserved_bytes 0\n") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\nzig_runner_memory_reserved_bytes ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\nzig_runner_store_disk_free_bytes ") != null);
    // Each value at 20 digits, the longest a counter prints.
    const values = std.mem.count(u8, text, "\n");
    try testing.expect(text.len + 20 * values < Server.text_max);
}

/// A server of the test's on a port the kernel picks.
const Served = struct {
    m: Metrics,
    s: Server,
    running: std.Io.Future(void),

    fn start(t: *Served) !net.IpAddress {
        t.m = .{ .io = testing.io, .runners = 1 };
        t.s = try .listen(&t.m, .{ .ip4 = .loopback(0) });
        t.running = try testing.io.concurrent(Server.run, .{&t.s});
        return t.s.listener.socket.address;
    }

    fn stop(t: *Served) void {
        t.running.cancel(testing.io);
        t.s.listener.deinit(testing.io);
    }
};

test "the endpoint answers GET /metrics alone, and an answer stands for as long as it is fresh" {
    var t: Served = undefined;
    const addr = try t.start();
    defer t.stop();
    // A minute that the test never reaches.
    t.s.fresh_ms = std.time.ms_per_min;
    var buf: [2 * Server.text_max]u8 = undefined;
    const ok = try exchange(addr, "GET /metrics?x=1 HTTP/1.1\r\nhost: t\r\n\r\n", &buf);
    try testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200 "));
    try testing.expect(std.mem.indexOf(u8, ok, "content-type: text/plain; version=0.0.4") != null);
    try testing.expect(std.mem.indexOf(u8, ok, "connection: close") != null);
    try expectLine(ok, "zig_runner_runners{state=\"busy\"} 0");
    for ([_]struct { []const u8, []const u8 }{
        .{ "GET / HTTP/1.1\r\nhost: t\r\n\r\n", "HTTP/1.1 404 " },
        .{ "GET /metrics/x HTTP/1.1\r\nhost: t\r\n\r\n", "HTTP/1.1 404 " },
        .{ "POST /metrics HTTP/1.1\r\nhost: t\r\ncontent-length: 0\r\n\r\n", "HTTP/1.1 405 " },
        .{ "HEAD /metrics HTTP/1.1\r\nhost: t\r\n\r\n", "HTTP/1.1 405 " },
    }) |c| try testing.expect(std.mem.startsWith(u8, try exchange(addr, c[0], &buf), c[1]));
    // Asked again at once: the same answer, the gate not read again. Once it is old, a new one.
    _ = t.m.busy.fetchAdd(1, .monotonic);
    try expectLine(try exchange(addr, "GET /metrics HTTP/1.1\r\nhost: t\r\n\r\n", &buf), "zig_runner_runners{state=\"busy\"} 0");
    t.s.fresh_ms = 0;
    try expectLine(try exchange(addr, "GET /metrics HTTP/1.1\r\nhost: t\r\n\r\n", &buf), "zig_runner_runners{state=\"busy\"} 1");
}

test "a connection that says nothing is cut at the deadline, one that says too much is closed, and the next is served" {
    var t: Served = undefined;
    t.m = .{ .io = testing.io, .runners = 1 };
    t.s = try .listen(&t.m, .{ .ip4 = .loopback(0) });
    t.s.deadline = .fromMilliseconds(100); // clock-bound: the deadline itself is what is tested; nothing here must finish within it
    t.running = try testing.io.concurrent(Server.run, .{&t.s});
    defer t.stop();
    const addr = t.s.listener.socket.address;
    // Connected first and silent: the server is on it when the others come.
    const silent = try addr.connect(testing.io, .{ .mode = .stream });
    defer silent.close(testing.io);
    var in: [16]u8 = undefined;
    var r = silent.reader(testing.io, &in);
    // The end of the stream, with nothing answered: without the deadline this read never returns.
    try testing.expectError(error.EndOfStream, r.interface.takeByte());
    // A head longer than the server reads: no answer of the metrics, however it ends.
    var long: [Server.request_max + 512]u8 = @splat('a');
    const start = "GET /metrics HTTP/1.1\r\nx: ";
    @memcpy(long[0..start.len], start);
    @memcpy(long[long.len - 4 ..], "\r\n\r\n");
    var buf: [2 * Server.text_max]u8 = undefined;
    if (exchange(addr, &long, &buf)) |got| try testing.expectEqualStrings("", got) else |_| {}
}

test "metrics on an address in use are an error, not shared between two pools" {
    var t: Served = undefined;
    const addr = try t.start();
    defer t.stop();
    var other: Metrics = .{ .io = testing.io, .runners = 1 };
    try testing.expectError(error.AddressInUse, Server.listen(&other, addr));
}

test "a rootless runner refuses to serve metrics: its jobs could read them" {
    const addr = parseListen("127.0.0.1:9464");
    try testing.expect(refusal(addr, 1000) != null);
    try testing.expect(refusal(addr, 0) == null);
    try testing.expect(refusal(null, 1000) == null);
}
