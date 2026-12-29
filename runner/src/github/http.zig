//! What the runner's network calls share around the library (`net_client.zig`): the limit of one
//! request (`request_deadline`) and `within` (a function run next to a timer, cancelled when the time
//! passes or the caller is cancelled).
const std = @import("std");

/// How long one request to GitHub may take, from connecting to the last byte of its answer, before
/// it is given up (`within`). GitHub's API and results service answer in well under a second, the
/// slowest calls (generate-jitconfig, completejob) in a few, so 30 s is generous even for a
/// Raspberry Pi's TLS handshake; a request with no answer by then is on a connection that died. A
/// log upload once read a reused connection GitHub had dropped silently for 17 minutes, and its job
/// sat "in progress" all that time (razorbill, 2026-10-28; #100). Long polls and blob uploads take
/// longer and set their own (`broker.RequestOptions.deadline`).
pub const request_deadline: std.Io.Duration = .fromSeconds(30);

/// `function(args)`, given up once `limit` passes: it runs next to a timer and whichever ends first
/// cancels the other, which interrupts a blocked read or write (a request's connection is then not
/// reused: see `broker.exchange`). Null when the time ran out. Without a task to run it in, it runs
/// here, with no limit, as it did before there were limits.
pub fn within(
    io: std.Io,
    limit: std.Io.Duration,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) std.Io.Cancelable!?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    return withinClosing(io, limit, function, args, {}, discardLate);
}

fn discardLate(_: void, _: anytype) void {}

/// `within` that never runs the function without its limit: when there is no task to run it in or
/// to time it with (`std.Io.concurrent` failing), it is `error.Unbounded`, not an unbounded run.
pub fn withinStrict(
    io: std.Io,
    limit: std.Io.Duration,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) (std.Io.Cancelable || error{Unbounded})!?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Ret = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    const Ended = union(enum) { done: Ret, timeout: void };
    var buf: [2]Ended = undefined;
    var sel: std.Io.Select(Ended) = .init(io, &buf);
    sel.concurrent(.done, function, args) catch return error.Unbounded;
    if (sel.concurrent(.timeout, sleep, .{ io, limit })) |_| {} else |_| {
        drain(&sel, {}, discardLate);
        return error.Unbounded;
    }
    const first = sel.await() catch |e| {
        drain(&sel, {}, discardLate);
        return e;
    };
    drain(&sel, {}, discardLate);
    return switch (first) {
        .done => |r| r,
        .timeout => null,
    };
}

/// `within` for a function whose result owns something (a connection): `closeLate(ctx, result)`
/// releases a result that arrives after the time ran out, or after the caller was cancelled, which
/// nobody would otherwise take. A connect that finished just as the limit passed is such a result.
pub fn withinClosing(
    io: std.Io,
    limit: std.Io.Duration,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
    ctx: anytype,
    comptime closeLate: anytype,
) std.Io.Cancelable!?@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Ended = union(enum) {
        done: @typeInfo(@TypeOf(function)).@"fn".return_type.?,
        timeout: void,
    };
    var buf: [2]Ended = undefined;
    var sel: std.Io.Select(Ended) = .init(io, &buf);
    sel.concurrent(.done, function, args) catch return @call(.auto, function, args);
    // Without a timer it is only waited for.
    sel.concurrent(.timeout, sleep, .{ io, limit }) catch {};
    const first = sel.await() catch |e| {
        drain(&sel, ctx, closeLate);
        return e;
    };
    drain(&sel, ctx, closeLate);
    return switch (first) {
        .done => |r| r,
        .timeout => null,
    };
}

/// Ends what `withinClosing` still runs, handing a result that came in late to `closeLate`.
fn drain(sel: anytype, ctx: anytype, comptime closeLate: anytype) void {
    while (sel.cancel()) |ended| switch (ended) {
        .done => |r| closeLate(ctx, r),
        .timeout => {},
    };
}

fn sleep(io: std.Io, d: std.Io.Duration) void {
    io.sleep(d, .awake) catch {};
}

fn quickly(x: u32) u32 {
    return x + 1;
}

fn forever(io: std.Io) void {
    io.sleep(.fromSeconds(600), .awake) catch return;
}

test "withinStrict: the result, a timeout as null, and no task to bound it is Unbounded, never an unbounded run" {
    const io = std.testing.io;
    try std.testing.expectEqual(@as(?u32, 2), try withinStrict(io, .fromSeconds(5), quickly, .{1}));
    try std.testing.expectEqual(@as(?void, null), try withinStrict(io, .fromMilliseconds(50), forever, .{io}));
    // `within` itself runs the function here, with no limit; `withinStrict` does not.
    try std.testing.expectError(error.Unbounded, withinStrict(std.Io.failing, .fromSeconds(5), quickly, .{1}));
}
