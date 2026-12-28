//! The health check of a container made through the job's Docker API (stage 4 of
//! docs/docker-api.md): what a create asks for over its image's `HEALTHCHECK`, when a check runs,
//! and what its outcome means, each as Docker's daemon decides it (moby's `daemon/health.go`). The
//! checks themselves are execs in the container (`api_run.zig`), one after another for as long as
//! it runs; what they found is the container's `State.Health` (`docker_containers.zig`).
//!
//! It is not `health.zig`'s `Probe`, which answers once whether a service of the job is ready and
//! then stops: Docker goes on checking, and a healthy container can turn unhealthy and back.

const std = @import("std");
const Allocator = std.mem.Allocator;
const health = @import("health.zig");
const docker_containers = @import("docker_containers.zig");
const eql = docker_containers.eql;

/// A check as asked for, by a create or an image: a time or a count of 0 is Docker's default.
pub const Check = health.ImageCheck;

/// How many of the last checks' outcomes are kept, and how much of each one's output.
const max_log = 5;
pub const max_output = 4096;

/// The least time between two checks of a container, however short an interval it asks for: each
/// check is a process the runner starts.
const min_wait_ms = 100;

pub const Status = enum { starting, healthy, unhealthy };

/// One check: when it ran, its exit code (-1 when it had none: past its timeout, or not started),
/// and what it wrote.
pub const Result = struct {
    start_ms: i64,
    end_ms: i64,
    code: i32,
    output: []const u8,
};

/// A container's health, under its table's lock.
pub const Health = struct {
    status: Status = .starting,
    /// Failures in a row that count.
    streak: u32 = 0,
    /// The last checks, oldest first; their output is the table's allocator's.
    log: [max_log]Result = undefined,
    logged: usize = 0,

    pub fn deinit(h: *Health, gpa: Allocator) void {
        for (h.log[0..h.logged]) |r| gpa.free(r.output);
        h.logged = 0;
    }

    /// The container starts, for the first time or again: its log is kept, as Docker keeps it.
    pub fn begin(h: *Health) void {
        h.status = .starting;
        h.streak = 0;
    }

    /// The container has ended. Docker says so of its health, too.
    pub fn end(h: *Health) void {
        h.status = .unhealthy;
    }

    /// What the check `r`, started `since` ms after the container was, means for `check`'s
    /// container. A failure in the start period does not count until a check has passed.
    pub fn take(h: *Health, gpa: Allocator, check: Check, r: Result, since: u64) Allocator.Error!void {
        const output = try gpa.dupe(u8, r.output);
        if (h.logged == max_log) {
            gpa.free(h.log[0].output);
            std.mem.copyForwards(Result, h.log[0 .. max_log - 1], h.log[1..]);
            h.logged -= 1;
        }
        h.log[h.logged] = r;
        h.log[h.logged].output = output;
        h.logged += 1;
        if (r.code == 0) {
            h.status = .healthy;
            h.streak = 0;
            return;
        }
        if (h.status == .starting and since < ms(check.start_period_ns, 0)) return;
        h.streak +|= 1;
        if (h.streak >= if (check.retries > 0) check.retries else health.default_retries) h.status = .unhealthy;
    }

    pub fn dupe(h: Health, a: Allocator) Allocator.Error!Health {
        var out = h;
        for (out.log[0..out.logged]) |*r| r.output = try a.dupe(u8, r.output);
        return out;
    }
};

/// How long the next check waits, `since` ms after the container started: the start interval
/// while it is starting in its start period, else the interval.
pub fn wait(check: Check, status: Status, since: u64) u64 {
    const early = status == .starting and since < ms(check.start_period_ns, 0);
    return @max(min_wait_ms, if (early)
        ms(check.start_interval_ns, health.default_start_interval_ms)
    else
        ms(check.interval_ns, health.default_interval_ms));
}

pub fn timeout(check: Check) u64 {
    return ms(check.timeout_ns, health.default_interval_ms);
}

fn ms(ns: u64, default: u64) u64 {
    return if (ns == 0) default else @max(1, ns / std.time.ns_per_ms);
}

/// What the check runs in the container: null when there is none, as for `NONE`, an empty test, and
/// a kind Docker does not know.
pub fn argvOf(a: Allocator, check: Check) !?[]const []const u8 {
    if (check.test_cmd.len < 2) return null;
    if (eql(check.test_cmd[0], "CMD")) return check.test_cmd[1..];
    if (!eql(check.test_cmd[0], "CMD-SHELL")) return null;
    return try std.mem.concat(a, []const u8, &.{ &.{ "/bin/sh", "-c" }, check.test_cmd[1..] });
}

/// The create's check over the image's: each thing it does not give is the image's.
pub fn over(asked: ?Check, image: ?Check) ?Check {
    const i = image orelse return asked;
    var c = asked orelse return i;
    if (c.test_cmd.len == 0) c.test_cmd = i.test_cmd;
    inline for (.{ "interval_ns", "timeout_ns", "start_period_ns", "start_interval_ns", "retries" }) |f| {
        if (@field(c, f) == 0) @field(c, f) = @field(i, f);
    }
    return c;
}

const Parsed = union(enum) { ok: ?Check, refused: struct { status: u16, message: []const u8 } };

/// A create's `Healthcheck`, as the CLI and Compose send it.
pub fn parse(a: Allocator, v: std.json.Value) !Parsed {
    if (docker_containers.isZero(v)) return .{ .ok = null };
    if (v != .object) return refuse(400, "the container's Healthcheck is not an object");
    var c: Check = .{};
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const x = kv.value_ptr.*;
        if (eql(key, "Test")) {
            c.test_cmd = (try docker_containers.strslice(a, x)) orelse
                return refuse(400, "the Healthcheck's Test is not a list of strings");
        } else if (eql(key, "Retries")) {
            const n: i64 = if (x == .integer) x.integer else if (x == .null) 0 else return refuse(400, "the Healthcheck's Retries is not a number");
            if (n < 0) return refuse(400, "Retries in Healthcheck cannot be negative");
            c.retries = std.math.lossyCast(u32, n);
        } else {
            const field = inline for (.{
                .{ "Interval", "interval_ns" },        .{ "Timeout", "timeout_ns" },
                .{ "StartPeriod", "start_period_ns" }, .{ "StartInterval", "start_interval_ns" },
            }) |f| {
                if (eql(key, f[0])) break &@field(c, f[1]);
            } else {
                if (docker_containers.isZero(x)) continue;
                return refuse(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: the container option Healthcheck.{s}", .{try docker_containers.clean(a, key)}));
            };
            const ns: i64 = if (x == .integer) x.integer else if (x == .null) 0 else return refuse(400, try std.fmt.allocPrint(a, "the Healthcheck's {s} is not a number of nanoseconds", .{key}));
            if (ns != 0 and ns < std.time.ns_per_ms)
                return refuse(400, try std.fmt.allocPrint(a, "{s} in Healthcheck cannot be less than 1ms", .{key}));
            field.* = @abs(ns);
        }
    }
    return .{ .ok = c };
}

fn refuse(status: u16, message: []const u8) Parsed {
    return .{ .refused = .{ .status = status, .message = message } };
}

const testing = std.testing;

fn failed(at: i64) Result {
    return .{ .start_ms = at, .end_ms = at + 1, .code = 1, .output = "no" };
}

test "a container's health: failures count after the start period, retries of them in a row are unhealthy, and one pass is healthy again" {
    const gpa = testing.allocator;
    const check: Check = .{ .test_cmd = &.{ "CMD", "x" }, .retries = 2, .start_period_ns = 1000 * std.time.ns_per_ms };
    var h: Health = .{};
    defer h.deinit(gpa);
    // In the start period: not counted, however many.
    for ([_]i64{ 0, 1, 2, 3 }) |i| try h.take(gpa, check, failed(i), 500);
    try testing.expectEqual(Status.starting, h.status);
    try testing.expectEqual(@as(u32, 0), h.streak);
    try h.take(gpa, check, failed(4), 1000);
    try testing.expectEqual(Status.starting, h.status);
    try h.take(gpa, check, failed(5), 1100);
    try testing.expectEqual(Status.unhealthy, h.status);
    // The last five, oldest first.
    try testing.expectEqual(@as(usize, max_log), h.logged);
    try testing.expectEqual(@as(i64, 1), h.log[0].start_ms);
    try testing.expectEqual(@as(i64, 5), h.log[4].start_ms);
    try h.take(gpa, check, .{ .start_ms = 6, .end_ms = 6, .code = 0, .output = "ok" }, 1200);
    try testing.expectEqual(Status.healthy, h.status);
    try testing.expectEqual(@as(u32, 0), h.streak);
    // Healthy once, one failure leaves it so, two do not; and in the start period they count now.
    try h.take(gpa, check, failed(7), 100);
    try testing.expectEqual(Status.healthy, h.status);
    try h.take(gpa, check, failed(8), 100);
    try testing.expectEqual(Status.unhealthy, h.status);
    h.begin();
    try testing.expectEqual(Status.starting, h.status);
    try testing.expectEqual(@as(usize, max_log), h.logged);
}

test "a container's health: Docker's defaults, and the start interval only while it is starting in its start period" {
    try testing.expectEqual(@as(u64, 30_000), wait(.{}, .starting, 0));
    try testing.expectEqual(@as(u64, 30_000), timeout(.{}));
    const check: Check = .{ .interval_ns = 9_000_000_000, .start_period_ns = 60_000_000_000 };
    try testing.expectEqual(@as(u64, 5_000), wait(check, .starting, 0));
    try testing.expectEqual(@as(u64, 9_000), wait(check, .healthy, 0));
    try testing.expectEqual(@as(u64, 9_000), wait(check, .starting, 60_000));
    // However short an interval is asked for.
    try testing.expectEqual(@as(u64, min_wait_ms), wait(.{ .interval_ns = 1_000_000 }, .healthy, 0));
    // Three failures, by default.
    var h: Health = .{};
    defer h.deinit(testing.allocator);
    for ([_]i64{ 0, 1 }) |i| try h.take(testing.allocator, .{}, failed(i), 0);
    try testing.expectEqual(Status.starting, h.status);
    try h.take(testing.allocator, .{}, failed(2), 0);
    try testing.expectEqual(Status.unhealthy, h.status);
}

test "a container's health check: the create's over the image's, NONE for none, and what Docker refuses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image: Check = .{ .test_cmd = &.{ "CMD-SHELL", "ready" }, .interval_ns = 7, .retries = 9 };
    const read = struct {
        fn f(al: Allocator, text: []const u8) !Parsed {
            return parse(al, try std.json.parseFromSliceLeaky(std.json.Value, al, text, .{}));
        }
    }.f;
    // Compose's own, with nothing of the image's left but what it did not give.
    const own = over((try read(a, "{\"Test\":[\"CMD\",\"pg_isready\",\"-q\"],\"Interval\":1000000000,\"Timeout\":2000000000,\"StartPeriod\":3000000,\"StartInterval\":4000000}")).ok, image).?;
    try testing.expectEqualDeep(@as(?[]const []const u8, &.{ "pg_isready", "-q" }), try argvOf(a, own));
    try testing.expectEqual(@as(u64, 1000), wait(own, .healthy, 0));
    try testing.expectEqual(@as(u64, 2000), timeout(own));
    try testing.expectEqual(@as(u64, 3_000_000), own.start_period_ns);
    try testing.expectEqual(@as(u64, 4_000_000), own.start_interval_ns);
    try testing.expectEqual(@as(u32, 9), own.retries);
    // `--health-interval` alone: the image's command, at that pace.
    const paced = over((try read(a, "{\"Interval\":5000000000}")).ok, image).?;
    try testing.expectEqualDeep(@as(?[]const []const u8, &.{ "/bin/sh", "-c", "ready" }), try argvOf(a, paced));
    try testing.expectEqual(@as(u64, 5_000_000_000), paced.interval_ns);
    // Nothing asked for: the image's.
    try testing.expectEqualStrings("ready", over((try read(a, "null")).ok, image).?.test_cmd[1]);
    // `--no-healthcheck`, and a kind Docker does not know: no check runs.
    try testing.expect(try argvOf(a, over((try read(a, "{\"Test\":[\"NONE\"]}")).ok, image).?) == null);
    try testing.expect(try argvOf(a, (try read(a, "{\"Test\":[\"BOGUS\",\"x\"]}")).ok.?) == null);
    for ([_]struct { []const u8, u16, []const u8 }{
        .{ "{\"Interval\":10}", 400, "Interval in Healthcheck cannot be less than 1ms" },
        .{ "{\"StartPeriod\":-5}", 400, "StartPeriod in Healthcheck cannot be less than 1ms" },
        .{ "{\"Retries\":-1}", 400, "cannot be negative" },
        .{ "{\"Test\":[1]}", 400, "not a list of strings" },
        .{ "{\"Later\":1}", 501, "Healthcheck.Later" },
    }) |c| {
        const why = (try read(a, c[0])).refused;
        try testing.expectEqual(c[1], why.status);
        try testing.expect(std.mem.indexOf(u8, why.message, c[2]) != null);
    }
}
