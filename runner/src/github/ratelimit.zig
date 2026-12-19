//! How long GitHub asks a client to wait before it asks again, from a 429, 503 or secondary-rate-
//! limit 403's headers: `Retry-After` (seconds, or an HTTP date), else `X-RateLimit-Reset` (epoch
//! seconds) when `X-RateLimit-Remaining` is 0. Retries wait at least this long (`wait`), unless a
//! deadline of the caller's comes first. A runner-management call that finds the token's rate
//! limit spent waits longer, until GitHub resets it (`limit`).
const std = @import("std");

/// The longest wait a retry honours without a deadline of its own: a job's cancel or its end must
/// win over a server that asks for an hour.
pub const max_wait_ms: i64 = 60 * std.time.ms_per_s;

/// What the headers of a response ask for, in milliseconds; 0 for no request. `now_ms` is the
/// wall clock. A 403 only asks when it names a rate limit (Retry-After, or remaining 0): any other
/// is the request's own fault.
pub fn parse(
    status: std.http.Status,
    retry_after: ?[]const u8,
    remaining: ?[]const u8,
    reset: ?[]const u8,
    now_ms: i64,
) i64 {
    const limited = status == .too_many_requests or status == .forbidden or
        status.class() == .server_error;
    if (!limited) return 0;
    if (retry_after) |v| if (retryAfter(v, now_ms)) |ms| return ms;
    const rem = remaining orelse return 0;
    if (!std.mem.eql(u8, std.mem.trim(u8, rem, " "), "0")) return 0;
    // A spent limit always asks, if only for a moment: a reset already past (the response was
    // slow, or the clocks differ) or missing is "now", not "no request", which a caller would
    // take a 403 for a refusal by (`results.zig`'s transient).
    const at = std.fmt.parseInt(i64, std.mem.trim(u8, reset orelse return 1, " "), 10) catch return 1;
    return @max(1, clamp(at *| std.time.ms_per_s -| now_ms));
}

/// How long until GitHub takes this token's requests again, in milliseconds, when `status` and
/// `body` say its API rate limit is spent; null when they say anything else. GitHub answers a
/// spent limit with 403 or 429: the primary limit (5000 requests an hour, shared by every tool
/// that uses the token) with `X-RateLimit-Remaining: 0` and `X-RateLimit-Reset`, a secondary one
/// with `Retry-After`, and either with a message that says "rate limit". A 403 with none of these
/// is a refusal (a permission the token lacks), which waiting does not fix. The wait is what
/// GitHub asks, else a minute (its advice for a secondary limit that names no time), at least
/// `min_limit_wait_ms` and at most `max_limit_wait_ms`, and `limit_margin_ms` more.
pub fn limit(
    status: std.http.Status,
    retry_after: ?[]const u8,
    remaining: ?[]const u8,
    reset: ?[]const u8,
    body: []const u8,
    now_ms: i64,
) ?i64 {
    if (status != .forbidden and status != .too_many_requests) return null;
    const spent = if (remaining) |r| std.mem.eql(u8, std.mem.trim(u8, r, " "), "0") else false;
    const says = std.ascii.findIgnoreCase(body, "rate limit") != null;
    if (status == .forbidden and !spent and retry_after == null and !says) return null;
    const asked: i64 = asked: {
        if (retry_after) |v| if (retryAfterUpTo(v, now_ms, max_limit_wait_ms)) |ms| break :asked ms;
        if (spent) if (reset) |r| if (std.fmt.parseInt(i64, std.mem.trim(u8, r, " "), 10)) |at|
            break :asked at *| std.time.ms_per_s -| now_ms
        else |_| {};
        break :asked std.time.ms_per_min;
    };
    return std.math.clamp(asked, min_limit_wait_ms, max_limit_wait_ms) + limit_margin_ms;
}

/// The longest one wait for a spent rate limit lasts: GitHub's primary limit resets within the
/// hour. A runner still limited then waits again.
pub const max_limit_wait_ms: i64 = std.time.ms_per_hour;
/// The least: a reset already past (this machine's clock ahead of GitHub's) is not asked again
/// at once, and again, until the clocks agree.
pub const min_limit_wait_ms: i64 = 5 * std.time.ms_per_s;
/// Added to every wait, so that the request goes after GitHub's reset, not on its second.
pub const limit_margin_ms: i64 = std.time.ms_per_s;

/// A `Retry-After` value: whole seconds, or an HTTP date (IMF-fixdate, the form GitHub uses).
/// Seconds too many for any integer are the longest wait, not garbage. A negative number, text,
/// and the obsolete date forms (RFC 850 "Sunday, 06-Nov-94 ...", asctime "Sun Nov  6 ...") are
/// null: the caller falls back to the rate limit's reset header, else its own backoff.
fn retryAfter(value: []const u8, now_ms: i64) ?i64 {
    return retryAfterUpTo(value, now_ms, max_wait_ms);
}

/// `retryAfter`, at most `max_ms`.
fn retryAfterUpTo(value: []const u8, now_ms: i64, max_ms: i64) ?i64 {
    const v = std.mem.trim(u8, value, " ");
    if (v.len > 0 and std.mem.indexOfNone(u8, v, "0123456789") == null) {
        // Digits only, so never negative; too many for an i64 is the longest wait.
        const s = std.fmt.parseInt(i64, v, 10) catch return max_ms;
        return @min(s, @divTrunc(max_ms, std.time.ms_per_s)) * std.time.ms_per_s;
    }
    const at = httpDate(v) orelse return null;
    return std.math.clamp(at *| std.time.ms_per_s -| now_ms, 0, max_ms);
}

fn clamp(ms: i64) i64 {
    return std.math.clamp(ms, 0, max_wait_ms);
}

/// "Sun, 06 Nov 1994 08:49:37 GMT" as epoch seconds.
fn httpDate(v: []const u8) ?i64 {
    var it = std.mem.tokenizeScalar(u8, v, ' ');
    const dow = it.next() orelse return null;
    if (dow.len != 4 or dow[3] != ',') return null;
    const day = std.fmt.parseInt(u5, it.next() orelse return null, 10) catch return null;
    const mon_name = it.next() orelse return null;
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const mon_idx = std.mem.indexOf(u8, months, mon_name) orelse return null;
    if (mon_name.len != 3 or mon_idx % 3 != 0) return null;
    const month = std.math.cast(u4, mon_idx / 3 + 1) orelse return null;
    const year = std.fmt.parseInt(u16, it.next() orelse return null, 10) catch return null;
    const clock = it.next() orelse return null;
    if (!std.mem.eql(u8, it.next() orelse return null, "GMT")) return null;
    var parts = std.mem.splitScalar(u8, clock, ':');
    const h = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    const m = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    const s = std.fmt.parseInt(u8, parts.next() orelse return null, 10) catch return null;
    if (day == 0 or h > 23 or m > 59 or s > 60 or year < 1970) return null;
    const epoch_day = daysFromCivil(year, month, day);
    return epoch_day * 86400 + @as(i64, h) * 3600 + @as(i64, m) * 60 + s;
}

/// Days since 1970-01-01 of a proleptic Gregorian date (Hinnant's algorithm).
fn daysFromCivil(year: u16, month: u4, day: u5) i64 {
    const y: i64 = @as(i64, year) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp: i64 = if (month > 2) @as(i64, month) - 3 else @as(i64, month) + 9;
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// How long a retry waits: its own backoff, or the server's request if longer, with up to 10%
/// more on the server's (so runners told the same instant do not return together), never past
/// `max_wait_ms`.
pub fn wait(io: std.Io, backoff_ms: i64, asked_ms: i64) i64 {
    if (asked_ms <= backoff_ms) return backoff_ms;
    var r: [2]u8 = undefined;
    io.random(&r);
    // Bounded first, so the jitter's product cannot overflow whatever the server asked.
    const asked = @min(asked_ms, max_wait_ms);
    const jitter = @divFloor(@divFloor(asked, 10) * std.mem.readInt(u16, &r, .little), 65536);
    return @max(backoff_ms, @min(asked + jitter, max_wait_ms));
}

test "Retry-After in seconds, an HTTP date, and x-ratelimit-reset with remaining 0" {
    const t = std.testing;
    try t.expectEqual(@as(i64, 7000), parse(.too_many_requests, "7", null, null, 0));
    try t.expectEqual(@as(i64, 20_000), parse(.service_unavailable, " 20 ", null, null, 5));
    // Longer than `max_wait_ms` is the most a retry waits.
    try t.expectEqual(max_wait_ms, parse(.service_unavailable, " 120 ", null, null, 5));
    // 1994-11-06 08:49:37 GMT is 784111777; ten seconds before it:
    try t.expectEqual(@as(i64, 10_000), parse(.too_many_requests, "Sun, 06 Nov 1994 08:49:37 GMT", null, null, 784_111_767_000));
    // A date in the past asks for nothing.
    try t.expectEqual(@as(i64, 0), parse(.too_many_requests, "Sun, 06 Nov 1994 08:49:37 GMT", null, null, 784_111_999_000));
    try t.expectEqual(@as(i64, 3500), parse(.forbidden, null, "0", "1000", 996_500));
    // A spent limit whose reset has passed, or that names none, asks for a moment: still a limit.
    try t.expectEqual(@as(i64, 1), parse(.forbidden, null, "0", "1000", 1_000_500));
    try t.expectEqual(@as(i64, 1), parse(.forbidden, null, "0", null, 0));
    try t.expectEqual(@as(i64, 1), parse(.forbidden, null, "0", "soon", 0));
    try t.expectEqual(@as(i64, 0), parse(.forbidden, null, "12", "1000", 0));
    // A plain 403, and a 200, ask for nothing.
    try t.expectEqual(@as(i64, 0), parse(.forbidden, null, null, null, 0));
    try t.expectEqual(@as(i64, 0), parse(.ok, "9", "0", "99999999999", 0));
    try t.expectEqual(@as(i64, 0), parse(.too_many_requests, "soon", null, null, 0));
}

test "a huge, negative, garbage or obsolete-form Retry-After" {
    const t = std.testing;
    // Past u32, past i64, and past a day: the longest wait, whatever the integer's width.
    try t.expectEqual(max_wait_ms, parse(.too_many_requests, "99999999999", null, null, 0));
    try t.expectEqual(max_wait_ms, parse(.too_many_requests, "99999999999999999999999", null, null, 0));
    try t.expectEqual(max_wait_ms, parse(.too_many_requests, "18446744073709551615", null, null, 0));
    // Not a delay: the reset header answers when it can, else nothing.
    try t.expectEqual(@as(i64, 0), parse(.too_many_requests, "-5", null, null, 0));
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "-5", "0", "4", 0));
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "1.5", "0", "4", 0));
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "", "0", "4", 0));
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "7 seconds", "0", "4", 0));
    // RFC 850 and asctime dates are not parsed (GitHub sends IMF-fixdate): as garbage, the reset
    // header answers.
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "Sunday, 06-Nov-94 08:49:37 GMT", "0", "4", 0));
    try t.expectEqual(@as(i64, 4000), parse(.too_many_requests, "Sun Nov  6 08:49:37 1994", "0", "4", 0));
    // A date far in the future is bounded too.
    try t.expectEqual(max_wait_ms, parse(.too_many_requests, "Fri, 31 Dec 9999 23:59:59 GMT", null, null, 0));
}

test "a spent rate limit: GitHub's reset, Retry-After, or its message; not a plain 403" {
    const t = std.testing;
    const margin = limit_margin_ms;
    const msg = "{\"message\":\"API rate limit exceeded for user ID 1.\"}";
    // The primary limit: until the reset, 30 minutes on.
    try t.expectEqual(@as(?i64, 1_800_000 + margin), limit(.forbidden, null, "0", "2800", msg, 1_000_000));
    // As 429 too, and without the message.
    try t.expectEqual(@as(?i64, 1_800_000 + margin), limit(.too_many_requests, null, "0", "2800", "", 1_000_000));
    // A secondary limit: as long as Retry-After asks, longer than a retry's minute.
    try t.expectEqual(@as(?i64, 120_000 + margin), limit(.forbidden, "120", null, null, "", 0));
    // Only the message: a minute.
    try t.expectEqual(@as(?i64, 60_000 + margin), limit(.forbidden, null, null, null, "You have exceeded a secondary rate limit", 0));
    // A reset already past: the least wait, not none. One a day away: an hour at most.
    try t.expectEqual(@as(?i64, min_limit_wait_ms + margin), limit(.forbidden, null, "0", "10", msg, 1_000_000));
    try t.expectEqual(@as(?i64, max_limit_wait_ms + margin), limit(.forbidden, null, "0", "87400", msg, 1_000_000));
    try t.expectEqual(@as(?i64, max_limit_wait_ms + margin), limit(.too_many_requests, "99999999999999999999", null, null, "", 0));
    // A refusal is not a limit: a 403 with requests left and its own message, or with nothing.
    const refused = "{\"message\":\"Resource not accessible by personal access token\"}";
    try t.expectEqual(@as(?i64, null), limit(.forbidden, null, "4999", "2800", refused, 0));
    try t.expectEqual(@as(?i64, null), limit(.forbidden, null, null, null, "", 0));
    // Nor any other status, whatever its headers say.
    try t.expectEqual(@as(?i64, null), limit(.not_found, "7", "0", "2800", msg, 0));
    try t.expectEqual(@as(?i64, null), limit(.created, null, "0", "2800", "", 0));
}

test "a wait is the server's request over the backoff, bounded" {
    const io = std.testing.io;
    try std.testing.expectEqual(@as(i64, 2000), wait(io, 2000, 500));
    const w = wait(io, 1000, 30_000);
    try std.testing.expect(w >= 30_000 and w <= 33_000);
    try std.testing.expectEqual(max_wait_ms, wait(io, 1000, 3_600_000));
}
