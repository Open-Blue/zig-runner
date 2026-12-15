//! The idle exit (`RUNNER_IDLE_EXIT`): a pool none of whose runners has had a job for the set time
//! stops as on a stop signal (waiting runners end their sessions and remove their registrations)
//! and the process exits with `loop.Exit.idle`, so that a systemd drop-in can power the machine
//! off (deploy/zig-runner-idle-poweroff.conf) until `zig-runner scale` starts it again for the
//! next job (docs/OPERATIONS.md, "Machines that run only when there is work").
//!
//! The decision and a job's start exclude each other: a runner takes a job only through `begin`,
//! which says no once the pool has decided to stop, and the pool decides only while no job is
//! running (`due`). A job is then either run to its end, holding the exit off, or never accepted:
//! a GitHub job request that comes as the pool stops is not acquired, and GitHub hands the job to
//! another runner, as it does for one that comes as systemd stops the runner.
//!
//! Time is passed in (`now_ms`, any clock that only moves forward), so tests say what happens
//! after an hour without waiting one; the pool's watcher reads the awake clock (`watch`).
const std = @import("std");

pub const Idle = struct {
    mu: std.Io.Mutex = .init,
    io: std.Io,
    /// How long the pool may go without a job, in milliseconds; above 0.
    limit_ms: i64,
    /// Jobs running now (or, in a Gitea pool, fetches in flight that may bring one).
    running: u32 = 0,
    /// When the pool last had nothing running: its start, or the end of its last job.
    since_ms: i64,
    /// The pool has decided to stop: `begin` says no from here on.
    stopping: bool = false,
    /// The clock `now` reads: the awake clock, or a test's.
    clock: *const fn (std.Io) i64 = awakeMs,
    /// How often the pool's watcher looks (`loop.watchIdle`).
    step_ms: u32 = 1000,

    pub fn init(io: std.Io, limit_ms: i64, now_ms: i64) Idle {
        std.debug.assert(limit_ms > 0);
        return .{ .io = io, .limit_ms = limit_ms, .since_ms = now_ms };
    }

    /// A runner is about to take a job: true when it may, and the pool does not stop while the job
    /// runs (`end` lets it). False once the pool is stopping: the runner leaves the job alone.
    pub fn begin(i: *Idle) bool {
        i.mu.lockUncancelable(i.io);
        defer i.mu.unlock(i.io);
        if (i.stopping) return false;
        i.running += 1;
        return true;
    }

    /// The job `begin` let through is over, at `now_ms`: the idle time counts from here.
    pub fn end(i: *Idle, now_ms: i64) void {
        i.mu.lockUncancelable(i.io);
        defer i.mu.unlock(i.io);
        std.debug.assert(i.running > 0);
        i.running -= 1;
        if (i.running == 0) i.since_ms = @max(i.since_ms, now_ms);
    }

    /// What `begin` let through brought no job after all (a Gitea fetch that found none): as if it
    /// had not been, the idle time running on from where it was.
    pub fn cancel(i: *Idle) void {
        i.mu.lockUncancelable(i.io);
        defer i.mu.unlock(i.io);
        std.debug.assert(i.running > 0);
        i.running -= 1;
    }

    /// Whether the pool should stop at `now_ms`: nothing running, and nothing for `limit_ms`. True
    /// once; from then on `begin` says no.
    pub fn due(i: *Idle, now_ms: i64) bool {
        i.mu.lockUncancelable(i.io);
        defer i.mu.unlock(i.io);
        if (i.stopping or i.running > 0) return false;
        if (now_ms -| i.since_ms < i.limit_ms) return false;
        i.stopping = true;
        return true;
    }

    /// Now, on `clock`.
    pub fn now(i: *const Idle) i64 {
        return i.clock(i.io);
    }

    /// Milliseconds idle at `now_ms`; 0 while a job runs.
    pub fn idleFor(i: *Idle, now_ms: i64) i64 {
        i.mu.lockUncancelable(i.io);
        defer i.mu.unlock(i.io);
        if (i.running > 0) return 0;
        return @max(0, now_ms -| i.since_ms);
    }
};

/// The awake clock in milliseconds: `Idle`'s time in the pool.
pub fn awakeMs(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

const t = std.testing;
const minute = std.time.ms_per_min;

test "a pool with no job stops once the limit has passed, not before, and once" {
    var i: Idle = .init(t.io, 15 * minute, 1000);
    try t.expect(!i.due(1000));
    try t.expect(!i.due(1000 + 15 * minute - 1));
    try t.expect(i.due(1000 + 15 * minute));
    // Decided: said once, and no job is let in after it.
    try t.expect(!i.due(1000 + 16 * minute));
    try t.expect(!i.begin());
    try t.expectEqual(@as(u32, 0), i.running);
}

test "a job resets the idle time, and a running job keeps the pool from stopping" {
    var i: Idle = .init(t.io, 15 * minute, 0);
    // A job at 10 minutes, for an hour: never idle while it runs.
    try t.expect(i.begin());
    try t.expect(!i.due(30 * minute));
    try t.expect(!i.due(70 * minute));
    try t.expectEqual(@as(i64, 0), i.idleFor(70 * minute));
    i.end(70 * minute);
    // The 15 minutes count from its end.
    try t.expect(!i.due(84 * minute));
    try t.expectEqual(@as(i64, 14 * minute), i.idleFor(84 * minute));
    try t.expect(i.due(85 * minute));
}

test "with two runners, the pool is idle only once both jobs are over" {
    var i: Idle = .init(t.io, minute, 0);
    try t.expect(i.begin());
    try t.expect(i.begin());
    i.end(5 * minute);
    try t.expect(!i.due(10 * minute));
    i.end(10 * minute);
    try t.expect(!i.due(10 * minute + minute - 1));
    try t.expect(i.due(11 * minute));
}

test "a fetch that brought no job does not reset the idle time" {
    var i: Idle = .init(t.io, minute, 0);
    try t.expect(i.begin());
    // In flight: the pool does not stop under it.
    try t.expect(!i.due(2 * minute));
    i.cancel();
    // Nothing came: idle since the start, so due at once.
    try t.expect(i.due(2 * minute));
}

test "an end reported late, with an earlier time, does not move the idle time back" {
    var i: Idle = .init(t.io, minute, 10 * minute);
    try t.expect(i.begin());
    i.end(5 * minute);
    try t.expect(!i.due(10 * minute + minute - 1));
    try t.expect(i.due(11 * minute));
}
