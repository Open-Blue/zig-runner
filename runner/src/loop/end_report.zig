//! How long the report of a job's end is tried again while the platform cannot be reached. A result
//! not reported is lost: the platform fails the job, whatever its steps did, once it has heard
//! nothing of it for about ten minutes (GitHub's hold on a job, Gitea's and Forgejo's zombie timeout).
const std = @import("std");
const loop = @import("../loop.zig");

pub const Budget = struct {
    io: std.Io,
    end_ms: i64,
    /// What is left once the runner is asked to stop.
    stop_ms: i64 = 20 * std.time.ms_per_s,
    stopping: bool = false,

    pub fn init(io: std.Io) Budget {
        return .{ .io = io, .end_ms = now(io) + 10 * std.time.ms_per_min };
    }

    /// Waits `ms` before another try, or less when the time runs out first: that try is the last.
    /// False, at once, when it has run out.
    pub fn wait(b: *Budget, ms: i64) error{Canceled}!bool {
        const start = now(b.io);
        b.seeStop(start);
        if (start >= b.end_ms) return false;
        var at = start;
        while (true) {
            const left = @min(start + ms, b.end_ms) - at;
            if (left <= 0) return true;
            try b.io.sleep(.fromMilliseconds(@min(left, 200)), .awake);
            at = now(b.io);
            b.seeStop(at);
        }
    }

    /// Leaves what a stop would.
    pub fn hurry(b: *Budget) void {
        b.shorten(now(b.io));
    }

    fn seeStop(b: *Budget, at: i64) void {
        if (loop.stopRequested()) b.shorten(at);
    }

    fn shorten(b: *Budget, at: i64) void {
        if (b.stopping) return;
        b.stopping = true;
        b.end_ms = @min(b.end_ms, at + b.stop_ms);
    }
};

fn now(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

test "a report is tried again until its time runs out, and not for long once the runner stops" {
    const io = std.testing.io;
    var short: Budget = .init(io);
    short.end_ms = now(io) + 30;
    try std.testing.expect(try short.wait(1));
    // The wait is cut to what is left, for a last try.
    try std.testing.expect(try short.wait(std.time.ms_per_hour));
    try std.testing.expect(!try short.wait(1));

    var stopped: Budget = .init(io);
    stopped.stop_ms = 30;
    loop.stop_signals.store(1, .release);
    defer loop.stop_signals.store(0, .release);
    try std.testing.expect(try stopped.wait(std.time.ms_per_hour));
    try std.testing.expect(!try stopped.wait(1));
}
