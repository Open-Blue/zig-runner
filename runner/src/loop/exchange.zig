//! What `loop.zig` and `loop/job.zig` both do on a cycle: say a line, fail the cycle with a report,
//! mint an access token and read a string out of a broker message.
const std = @import("std");
const auth = @import("../github/auth.zig");
const broker = @import("../github/broker.zig");
const redact = @import("../redact.zig");
const logfmt = @import("../logfmt.zig");
const results = @import("../github/results.zig");
const loop = @import("../loop.zig");
const Runner = loop.Runner;
const Cycle = loop.Cycle;

const Allocator = std.mem.Allocator;

/// Logs one line to the job's log, formatted in the cycle's arena.
pub fn say(c: Runner, comptime fmt: []const u8, args: anytype) !void {
    const text = try std.fmt.allocPrint(c.arena, fmt, args);
    try c.log.say(text);
}

/// A warning or an error to the log, in `logfmt`'s format. On the stack, so it can be said when
/// the arena cannot grow; a line longer than the buffer is cut.
pub fn sayLine(c: Runner, comptime level: logfmt.Level, comptime kind: []const u8, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    c.log.say(logfmt.bufLine(&buf, level, kind, fmt, args)) catch |e| std.log.debug("log: {t}", .{e});
}

/// `text` with the job's secrets masked, in `buf` (cut if it does not fit), for a value of a line.
pub fn masked(c: Runner, buf: []u8, text: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    redact.write(&w, text, c.secrets) catch {};
    return w.buffered();
}

/// A fresh access token for the runner's credentials (a JWT exchanged at the OAuth endpoint).
pub fn mintToken(c: Runner, creds: auth.Credentials, status: *std.http.Status) !([]const u8) {
    var jti: [8]u8 = undefined;
    c.io.random(&jti);
    const now = std.Io.Clock.real.now(c.io).toSeconds();
    const jwt = try auth.buildJwt(
        c.arena,
        creds,
        now,
        try std.fmt.allocPrint(c.arena, "{x}", .{jti}),
    );
    return auth.fetchAccessToken(c.arena, c.io, creds, jwt, status);
}

/// The waits between tries of a token exchange that failed on the network (`mintTokenRetrying`).
pub const token_retry_ms = [_]u32{ 1000, 3000 };

/// `mintToken`, tried again after each of `token_retry_ms` when it fails on the network: a lookup
/// the resolver dropped once, a connection reset. Failing at once ended the session, deleted the
/// runner's registration and registered again after a back-off, over one lost DNS answer (#522:
/// razorbill's `oauth token refresh` failures, each a single 5 s lookup). A refusal is not retried.
pub fn mintTokenRetrying(c: Runner, creds: auth.Credentials, status: *std.http.Status) ![]const u8 {
    const Mint = struct {
        c: Runner,
        creds: auth.Credentials,
        status: *std.http.Status,
        pub fn fetch(m: @This()) ![]const u8 {
            return mintToken(m.c, m.creds, m.status);
        }
    };
    return retryOnNetwork(c.io, &token_retry_ms, Mint{ .c = c, .creds = creds, .status = status });
}

/// `fetcher.fetch()`, tried again after each of `delays_ms` while it fails with an error another
/// try may get past (`results.transientError`), unless a stop is requested meanwhile.
fn retryOnNetwork(io: std.Io, delays_ms: []const u32, fetcher: anytype) ![]const u8 {
    var attempt: usize = 0;
    while (true) {
        if (fetcher.fetch()) |t| return t else |e| {
            if (!results.transientError(e) or attempt == delays_ms.len or loop.stopRequested()) return e;
            logfmt.warn("token_retry", "err={t} try={d} retry_ms={d}", .{ e, attempt + 1, delays_ms[attempt] });
            loop.sleepOrStop(io, delays_ms[attempt]) catch return e;
            if (loop.stopRequested()) return e;
            attempt += 1;
        }
    }
}

test "a token exchange is tried again on a network failure, not on a refusal, and not past its tries" {
    const Stub = struct {
        calls: *u32,
        fail_first: u32,
        fail_with: anyerror,
        pub fn fetch(s: @This()) ![]const u8 {
            s.calls.* += 1;
            if (s.calls.* > s.fail_first) return "tok";
            return s.fail_with;
        }
    };
    const io = std.testing.io;
    const delays = [_]u32{ 0, 0 };
    var calls: u32 = 0;
    // A lookup dropped twice, then answered: the token, on the third try.
    try std.testing.expectEqualStrings("tok", try retryOnNetwork(io, &delays, Stub{ .calls = &calls, .fail_first = 2, .fail_with = error.DnsFailed }));
    try std.testing.expectEqual(@as(u32, 3), calls);
    // Still failing after every try: the error, after one try and one per delay.
    calls = 0;
    try std.testing.expectError(error.DnsFailed, retryOnNetwork(io, &delays, Stub{ .calls = &calls, .fail_first = 100, .fail_with = error.DnsFailed }));
    try std.testing.expectEqual(@as(u32, 3), calls);
    // A refusal is said at once.
    calls = 0;
    try std.testing.expectError(error.BadResponse, retryOnNetwork(io, &delays, Stub{ .calls = &calls, .fail_first = 100, .fail_with = error.BadResponse }));
    try std.testing.expectEqual(@as(u32, 1), calls);
}

/// The string at `key` in the JSON object `body`, or null when it is not one. Running out of memory
/// is an error, not a missing key: read as one, a job request was ignored as a message of type ''.
pub fn jsonString(arena: Allocator, body: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (v != .object) return null;
    const s = v.object.get(key) orelse return null;
    return if (s == .string) s.string else null;
}

const github_failure: Cycle = .{ .failed = .{ .exit = .github } };

/// Reports a failed exchange to stderr (the error's name, redacted) and returns the cycle's ending.
pub fn fail(c: Runner, what: []const u8, e: anyerror) !Cycle {
    // The cycle was cancelled (`serve`'s pool), as in `registrationFailed`: not a failure.
    if (e == error.Canceled) return error.Canceled;
    var buf: [128]u8 = undefined;
    try logfmt.line(c.err, .err, "exchange_failed", "what={f} err={f}", .{
        logfmt.q(what),
        logfmt.q(masked(c, &buf, @errorName(e))),
    });
    return github_failure;
}

/// `fail` for a failed token request, which also has the HTTP status.
pub fn failHttp(c: Runner, what: []const u8, e: anyerror, status: std.http.Status) !Cycle {
    if (e == error.Canceled) return error.Canceled;
    try logfmt.line(c.err, .err, "exchange_failed", "what={f} err={t} http={d}", .{
        logfmt.q(what), e, @backingInt(status),
    });
    return github_failure;
}

/// `fail` for a response GitHub answered with a non-success status.
pub fn failBody(c: Runner, what: []const u8, r: broker.Response) !Cycle {
    // Error bodies are short JSON documents without credentials.
    try logfmt.line(c.err, .err, "exchange_failed", "what={f} http={d} body={f}", .{
        logfmt.q(what), @backingInt(r.status), logfmt.q(r.body[0..@min(r.body.len, 400)]),
    });
    return github_failure;
}
