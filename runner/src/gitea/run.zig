//! A Gitea or Forgejo task, run and reported (#520, G4): the task becomes a job (`job.zig`), the job
//! runs through the same steps as a GitHub job (`loop/job.zig`: the memory gate, the trust
//! decision, the backend, the step cache), and what happens is reported as it does (`report.zig`).
//!
//! What GitHub's `handleJob` does for itself and this does not: acquire (the instance handed the
//! task over already), the hold's renewal and the cancel watch on the session (`UpdateTask` is the
//! heartbeat and the cancel), the live feed and the results service (the instance takes rows),
//! completejob (the final `UpdateTask`) and the run-state database (a platform's job ids are not
//! GitHub's check-run ids, so these jobs write none: `Runner.store` stays null for them).
//!
//! What GitHub does for the job and the runner does here: the job's `timeout-minutes` (GitHub
//! enforces it by cancelling through the session; here `JobTimeout` cancels through the same
//! ladder), and nothing for `continue-on-error` of the job, which is the instance's to apply to the
//! run: the task's result is what the job did.
const std = @import("std");
const logfmt = @import("../logfmt.zig");
const job_steps = @import("../steps.zig");
const job_mod = @import("../job.zig");
const sink = @import("../sink.zig");
const redact = @import("../redact.zig");
const Evaluator = @import("../steps/Evaluator.zig");
const loop = @import("../loop.zig");
const admission = @import("../admission.zig");
const jobs = @import("../loop/job.zig");
const client_mod = @import("client.zig");
const convert = @import("job.zig");
const report = @import("report.zig");
const reach = @import("reach.zig");
const cache = @import("cache.zig");
const expr = @import("../expr.zig");
const net = @import("../native/net.zig");

const Allocator = std.mem.Allocator;
const Reporter = report.Reporter;

/// GitHub's default `timeout-minutes` of a job, which the instances do not apply to a runner.
const default_timeout_minutes = 360;

/// How many minutes the job may run, from its `timeout-minutes` as written (the whole number of
/// them, as GitHub's cast leaves them); `default_timeout_minutes` when it sets none or sets
/// something that is not a positive number. A year at the most, so the sum with the clock cannot
/// overflow.
fn timeoutMinutes(written: ?[]const u8) i64 {
    const t = written orelse return default_timeout_minutes;
    const n = std.fmt.parseFloat(f64, std.mem.trim(u8, t, " ")) catch return default_timeout_minutes;
    if (!(n >= 1)) return default_timeout_minutes;
    return @intFromFloat(@trunc(@min(n, 366 * 24 * 60)));
}

/// Cancels the job when it has run for its `timeout-minutes`, as GitHub does through the session:
/// the running step is stopped, `if: always()` steps and post steps get the usual grace, and the
/// job is reported cancelled (GitHub shows a job that timed out cancelled).
const JobTimeout = struct {
    io: std.Io,
    log: *sink.LogSink,
    cancel: *job_steps.Cancel,
    task_id: i64,
    minutes: i64,
    /// The grace for what still runs after the cancel.
    grace_ms: i64 = jobs.CancelWatch.cancelLimitMs(jobs.CancelWatch.default_grace_ms),
    /// A test counts in less than minutes.
    unit_ms: i64 = std.time.ms_per_min,
    /// How long the job's priority has paused it: the limit is that much later, so a pause
    /// never eats the job's `timeout-minutes`.
    paused: ?admission.PauseClock = null,
    stop: std.atomic.Value(bool) = .init(false),

    /// The job's limit, moved by the pauses of its place at the memory gate (null: never paused).
    pub fn of(
        io: std.Io,
        log: *sink.LogSink,
        cancel: *job_steps.Cancel,
        task_id: i64,
        minutes: i64,
        gate: ?*admission.Gate,
    ) JobTimeout {
        return .{
            .io = io,
            .log = log,
            .cancel = cancel,
            .task_id = task_id,
            .minutes = minutes,
            .paused = if (gate) |g| g.pauseClock() else null,
        };
    }

    pub fn run(w: *JobTimeout) void {
        const started = std.Io.Clock.awake.now(w.io).toMilliseconds();
        const limit_ms = w.minutes *| w.unit_ms;
        while (!w.stop.load(.acquire)) {
            const paused = if (w.paused) |p| p.total() else 0;
            if (std.Io.Clock.awake.now(w.io).toMilliseconds() - started - paused >= limit_ms) break;
            w.io.sleep(.fromMilliseconds(@min(100, @max(1, limit_ms))), .awake) catch return;
        } else return;
        w.cancel.requestBecause(job_steps.deadlineNow(w.io) + w.grace_ms, .job_timeout);
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buf,
            "gitea: task {d}: the job ran past its timeout of {d} minute(s); cancelling it " ++
                "({d} s for what still runs)",
            .{ w.task_id, w.minutes, @divTrunc(w.grace_ms, 1000) },
        ) catch return;
        // A write cut by the task's cancel fails too (`WriteFailed`): the task ends, nothing failed.
        w.log.say(text) catch |e| {
            w.io.checkCancel() catch return;
            logfmt.warn("gitea_log_not_written", "err={t}", .{e});
        };
    }
};

/// The job's `timeout-minutes` evaluated: an expression (a matrix value, say) is read in the job's
/// own contexts.
fn jobTimeout(arena: Allocator, job: *const job_mod.Job, written: ?job_mod.Template) i64 {
    const t = written orelse return default_timeout_minutes;
    const text: ?[]const u8 = switch (t) {
        .lit => |l| l,
        .expr => text: {
            var ev = Evaluator.init(arena, job) catch break :text null;
            const sc = ev.scope(&.{}) catch break :text null;
            break :text ev.render(t, sc) catch null;
        },
    };
    return timeoutMinutes(text);
}

/// Runs the task the instance handed over and reports it, to its end. Everything it allocates is
/// freed here. A task that cannot be run is reported failed, with why in its log; one that cannot
/// be reported at all is left to the instance's zombie timeout, and said on the runner's console.
pub fn task(c: loop.Runner, client: client_mod.Client, t: client_mod.Task) void {
    var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena_state.deinit();
    var cc = c;
    cc.arena = arena_state.allocator();
    runTask(cc, client, t) catch |e| {
        // Cancelled (the pool is going away): not a failure to say, and asked for again so the
        // poller's next cancelation point ends it.
        if (e == error.Canceled) return c.io.recancel();
        loop.sayUnallocated(
            c,
            "gitea: task {d}: not reported to the end ({s}); the instance fails it after its zombie timeout",
            .{ t.id, @errorName(e) },
        );
    };
}

const noSteps: job_steps.Result = .{
    .steps = &.{},
    .runner_error = null,
    .succeeded = false,
    .set_up_failed = true,
};

fn runTask(c: loop.Runner, client: client_mod.Client, t: client_mod.Task) !void {
    // The conversion fails the task, not the runner: a workflow it cannot read is reported to
    // the instance as the job's failure, with the reason in its log.
    var why: []const u8 = "";
    var converted = convert.fromTask(c.arena, t, &why) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.BadWorkflow => return failUnread(c, client, t, why),
    };
    // Which software sent it. `runJob` runs `converted`'s job, so it is set there.
    converted.job.github.forge = if (client.flavor == .forgejo) .forgejo else .gitea;
    const job = converted.job;

    // Each secret in every form it can take in output.
    var collect: sink.LogSink = .{ .collect = .{ .arena = c.arena, .io = c.io, .inner = c.log } };
    const secrets = try redact.expand(c.arena, try std.mem.concat(c.arena, []const u8, &.{ c.secrets, job.secrets }));
    collect.setSecrets(secrets);

    const names = try c.arena.alloc([]const u8, job.steps.len);
    for (job.steps, names) |s, *n| n.* = s.name;
    var cancel: job_steps.Cancel = .{};
    var reporter = try Reporter.init(c.gpa, c.io, client, t.id, c.log, secrets, &cancel, names);
    defer reporter.deinit();
    var pumping: ?std.Io.Future(void) = c.io.concurrent(Reporter.pump, .{&reporter}) catch null;
    defer if (pumping) |*f| {
        reporter.stop.store(true, .release);
        f.cancel(c.io);
    };

    reporter.say(converted.runtime_token_source.describe());

    // An error in what follows still ends the task: reported failed, with the error in its log.
    runJob(c, converted, &collect, &reporter, &cancel, &pumping) catch |e| {
        // Cancelled (the pool is going away): not the runner failing to run it. The task is
        // reported cancelled while that is still possible, and the cancel is passed on whether or
        // not the report went through: one that did not is left to the zombie timeout.
        const canceled = e == error.Canceled;
        if (!canceled) {
            var buf: [160]u8 = undefined;
            reporter.say(std.fmt.bufPrint(&buf, "The runner could not run the task: {s}", .{@errorName(e)}) catch
                "The runner could not run the task");
        }
        if (pumping) |*f| {
            reporter.stop.store(true, .release);
            f.cancel(c.io);
            pumping = null;
        }
        if (!reporter.finished) {
            if (canceled)
                reporter.finish(c.arena, .cancelled, noSteps, &.{}) catch |f|
                    std.log.debug("gitea: task {d}: cancelled, and not reported so: {s}", .{ t.id, @errorName(f) })
            else
                try reporter.finish(c.arena, .failure, noSteps, &.{});
        }
        return e;
    };
}

const Cached = struct { server: *cache.Server, job: *cache.Job };

/// The job registered with the runner's cache service (`cache.zig`), in its trust scope, its saves
/// under its ref and its restores falling back to the pull request's base branch and then the
/// default branch, as on GitHub. Null, said in the runner's log, when it cannot be: the job then
/// has no `ACTIONS_CACHE_URL`, and actions/cache warns and goes on, as before.
fn serveCache(c: loop.Runner, subnet: net.Subnet, job: job_mod.Job, t_id: i64) ?Cached {
    const store = c.cfg.nativeStore(c.arena, c.environ) catch return null;
    var limits: cache.Limits = .{};
    if (c.cfg.native_volumes_max_mb > 0) if (std.math.mul(u64, c.cfg.native_volumes_max_mb, 1024 * 1024)) |cap| {
        limits.max_entry_bytes = @min(limits.max_entry_bytes, cap);
    } else |_| {};
    const server = cache.shared(c.io, store, subnet, limits) catch |e| {
        loop.sayUnallocated(c, "gitea: task {d}: no cache service for actions/cache: {s}", .{ t_id, @errorName(e) });
        return null;
    };
    const ev = Evaluator.init(c.arena, &job) catch return null;
    const ctxs = [_]expr.Value.Entry{.{ .key = "github", .value = ev.github }};
    var restore: [2][]const u8 = .{ "", "" };
    for ([_][]const u8{ "github.base_ref", "github.event.repository.default_branch" }, &restore) |path, *out| {
        const name = expr.evalString(c.arena, path, .{ .contexts = &ctxs }) catch "";
        if (name.len > 0) out.* = std.fmt.allocPrint(c.arena, "refs/heads/{s}", .{name}) catch "";
    }
    const j = server.register(.{
        .token = job.job_token,
        .repository = job.github.repository,
        .scope = jobs.trustScope(c, job),
        .ref = job.github.ref,
        .restore_refs = &restore,
    }) catch |e| {
        loop.sayUnallocated(c, "gitea: task {d}: no cache service for actions/cache: {s}", .{ t_id, @errorName(e) });
        return null;
    };
    return .{ .server = server, .job = j };
}

/// The job, from its place at the memory gate to its end, reported: the part of `runTask` that
/// has a reporter to tell. `pumping` is ended here before the end's reports are made.
fn runJob(
    c: loop.Runner,
    converted: convert.Converted,
    collect: *sink.LogSink,
    reporter: *Reporter,
    cancel: *job_steps.Cancel,
    pumping: *?std.Io.Future(void),
) !void {
    var job = converted.job;
    const t_id = reporter.task_id;
    // The runner's cache service for the job's actions/cache (`cache.zig`), told the job ended
    // when it has.
    var cached: ?Cached = null;
    defer if (cached) |cj| cj.server.unregister(cj.job);
    // A native job reaches the instance its task names (its ROOT_URL, which may not be the address
    // the runner was given), and fetches through the bridge when that is the host's loopback.
    {
        const subnet = try net.Subnet.parse(c.cfg.native_subnet);
        if (reach.allow(c.arena, c.io, subnet, job.github.server_url)) |why| loop.sayUnallocated(c, "gitea: task {d}: {s}", .{ t_id, why });
        const given = job.github.server_url;
        const oidc = job.runtime;
        job = try reach.viewed(c.arena, c.io, subnet, job);
        // The artifact services' addresses are the instance's, as the job reaches it; the cache's
        // is the runner's own.
        if (job.job_token.len > 0) {
            job.runtime = try convert.runtimeFor(c.arena, job.github.server_url);
            cached = serveCache(c, subnet, job, t_id);
            if (cached) |cj| job.runtime.cache_url = cj.server.url;
        }
        // Forgejo's OIDC address is on the instance too (its ROOT_URL), so it moves with it.
        job.runtime.id_token_url = try reach.rebased(c.arena, oidc.id_token_url, given, job.github.server_url);
        job.runtime.id_token = oidc.id_token;
    }
    // Known by name now: it reserves what jobs of its name took at the memory gate, and what it
    // takes is learned when it ends.
    // The process's resources as the job starts, for its `job-end:` line.
    const stats_before = jobs.proc_stats.read();
    const admitted = jobs.Admitted.begin(c, job);
    defer admitted.end();
    var counted: jobs.metrics.Metrics.Job = .begin(c.metrics);
    defer counted.end();

    collect.collect.listener = reporter.listener();
    defer collect.collect.listener = null;
    const log = collect;
    const spool = try jobs.openSpool(c, job, collect);
    defer if (spool) |sp| sp.close(c.io);

    // The instance's cancel arrives through the pump (`Reporter.reportStateLocked`); the job's
    // own limit and the runner's stop are watched here, and go down the same ladder.
    var timeout = JobTimeout.of(c.io, c.log, cancel, t_id, jobTimeout(c.arena, &job, converted.timeout_minutes), c.gate);
    var timing: ?std.Io.Future(void) = c.io.concurrent(JobTimeout.run, .{&timeout}) catch null;
    defer if (timing) |*f| {
        timeout.stop.store(true, .release);
        f.cancel(c.io);
    };
    var deadline: jobs.StopDeadline = .{ .c = c, .cancel = cancel, .log_job = job.check_run_id };
    var stopping: ?std.Io.Future(void) = c.io.concurrent(jobs.StopDeadline.run, .{&deadline}) catch null;
    defer if (stopping) |*f| {
        deadline.stop.store(true, .release);
        f.cancel(c.io);
    };

    try jobs.sayJob(log, c.arena, job, "task {d}: {s}, runner {s}", .{ t_id, jobs.jobName(job), c.name });
    if (c.gate) |gate| try jobs.awaitRoom(c, gate, log, job, cancel);
    counted.started();

    // The steps, as a GitHub job's are run: refused or unsupported ones failed in "Set up job".
    const result = if (try jobs.unrunnable(c, job, log)) |failed|
        failed
    else
        try jobs.execute(c, job, log, cancel, reporter.observer(), null);
    // A native job's teardown comes after its result is reported, as for GitHub, and on every
    // path out of here, before the gate lets go of the job.
    defer if (result.teardown) |td| {
        _ = td.run();
    };
    if (result.runner_error) |msg| if (!result.cancelled) {
        try log.append(job.check_run_id, 0, .stderr, "the job could not run before its steps:");
        try log.append(job.check_run_id, 0, .stderr, msg);
    };

    // "Complete job": the job's outputs as the runner logs them, then reported with the result.
    const complete_started = std.Io.Clock.real.now(c.io).toMilliseconds();
    const after_last = std.math.cast(u32, job.steps.len + 1) orelse return error.TooManySteps;
    const complete_step: u32 = if (result.next_log_step > 0) result.next_log_step else after_last;
    reporter.beginComplete(complete_step, complete_started);
    for (result.output_lines) |l| try log.append(job.check_run_id, complete_step, .stdout, l);
    try log.append(job.check_run_id, complete_step, .stdout, "Cleaning up orphan processes");
    try log.flush();
    try reporter.setOutputs(result.outputs);
    try jobs.reportCache(c, job, log);

    // The pump ends first: the end's reports are the only ones from here.
    if (pumping.*) |*f| {
        reporter.stop.store(true, .release);
        f.cancel(c.io);
        pumping.* = null;
    }
    const outcome = report.jobResult(result);
    try reporter.finish(c.arena, outcome, result, result.summaries);
    counted.finished(.of(result.cancelled, result.succeeded));
    loop.sayUnallocated(c, "gitea: task {d} '{s}' {s}", .{ t_id, jobs.jobName(job), @tagName(outcome) });
    // The result is with the instance: the teardown can go, and the job's end is told.
    if (result.teardown) |td| if (td.run()) |p| try c.err.print("job {d} '{f}': native phases (ms): {s}\n", .{
        job.check_run_id,
        logfmt.name(jobs.jobName(job)),
        p,
    });
    jobs.sayJobEnd(c, job, stats_before, if (result.teardown) |td| td.blocked() else null);
}

/// A workflow the runner cannot read: the task fails with the reason, which is all the log holds.
fn failUnread(c: loop.Runner, client: client_mod.Client, t: client_mod.Task, why: []const u8) !void {
    var cancel: job_steps.Cancel = .{};
    const secrets = try redact.expand(c.arena, c.secrets);
    var r = try Reporter.init(c.gpa, c.io, client, t.id, c.log, secrets, &cancel, &.{});
    defer r.deinit();
    r.say(why);
    try r.finish(c.arena, .failure, noSteps, &.{});
    if (c.metrics) |m| m.count(.failure);
    loop.sayUnallocated(c, "gitea: task {d} is not a job this runner can run ({s}); reported failed", .{ t.id, why });
}

test "a job's timeout is its whole minutes, and 360 when it says none or nonsense" {
    try std.testing.expectEqual(@as(i64, 360), timeoutMinutes(null));
    try std.testing.expectEqual(@as(i64, 5), timeoutMinutes("5"));
    try std.testing.expectEqual(@as(i64, 1), timeoutMinutes(" 1.9 "));
    try std.testing.expectEqual(@as(i64, 360), timeoutMinutes("0"));
    try std.testing.expectEqual(@as(i64, 360), timeoutMinutes("-3"));
    try std.testing.expectEqual(@as(i64, 360), timeoutMinutes("soon"));
    try std.testing.expectEqual(@as(i64, 360), timeoutMinutes("nan"));
    try std.testing.expectEqual(@as(i64, 366 * 24 * 60), timeoutMinutes("1e12"));
}

test "a job paused for longer than its timeout is not cancelled while paused, and is when the extended limit ends" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cancel: job_steps.Cancel = .{};
    const start = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    // 200 ms of timeout, paused for 400 ms: the job is cancelled at 600 ms, not at 200.
    const pause: std.atomic.Value(i64) = .init(400);
    var w: JobTimeout = .{ .io = std.testing.io, .log = &log, .cancel = &cancel, .task_id = 5, .minutes = 200, .unit_ms = 1, .paused = .{ .counter = &pause } };
    w.run();
    const took = std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - start;
    try std.testing.expect(took >= 600);
    try std.testing.expect(cancel.requested.load(.acquire));
    try std.testing.expectEqual(job_steps.Cancel.Why.job_timeout, cancel.why.load(.acquire));

    // The same job never paused ends at its limit: the control.
    var plain_cancel: job_steps.Cancel = .{};
    const t0 = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    var plain: JobTimeout = .{ .io = std.testing.io, .log = &log, .cancel = &plain_cancel, .task_id = 6, .minutes = 200, .unit_ms = 1 };
    plain.run();
    try std.testing.expect(std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - t0 >= 200);
}

test "a job's gate pauses move its limit: a job paused for longer than its limit is cancelled only after it" {
    const io = std.testing.io;
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cancel: job_steps.Cancel = .{};
    var slots = [_]admission.Admission.Slot{.{}};
    var pool: admission.Admission = .init(io, .{}, &slots);
    var gate: admission.Gate = .{ .pool = &pool, .slot = 0 };
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    // Paused for 600 ms from the start, banked as `Admission.thaw` does; a 200 ms limit (in ms).
    slots[0].paused = true;
    slots[0].paused_since_ms = t0;
    var ending = try io.concurrent(struct {
        fn end(p: *admission.Admission) void {
            std.testing.io.sleep(.fromMilliseconds(600), .awake) catch return;
            p.mu.lockUncancelable(std.testing.io);
            defer p.mu.unlock(std.testing.io);
            const s = &p.slots[0];
            s.paused_total_ms += std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - s.paused_since_ms;
            s.paused = false;
        }
    }.end, .{&pool});
    defer ending.cancel(io);
    var w: JobTimeout = .of(io, &log, &cancel, 8, 200, &gate);
    w.unit_ms = 1;
    w.run();
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - t0 >= 790);
    try std.testing.expectEqual(job_steps.Cancel.Why.job_timeout, cancel.why.load(.acquire));
    // No gate: nothing moves it.
    const plain: JobTimeout = .of(io, &log, &cancel, 9, 1, null);
    try std.testing.expect(plain.paused == null);
}

test "a job past its timeout is cancelled as a timeout, with a grace; one that ended first is not" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cancel: job_steps.Cancel = .{};
    var w: JobTimeout = .{ .io = std.testing.io, .log = &log, .cancel = &cancel, .task_id = 3, .minutes = 30, .unit_ms = 1 };
    w.run();
    try std.testing.expect(cancel.requested.load(.acquire));
    try std.testing.expectEqual(job_steps.Cancel.Why.job_timeout, cancel.why.load(.acquire));
    try std.testing.expect(cancel.hard_deadline_ms.load(.acquire) > job_steps.deadlineNow(std.testing.io));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "ran past its timeout of 30 minute(s)") != null);

    var other: job_steps.Cancel = .{};
    var done: JobTimeout = .{ .io = std.testing.io, .log = &log, .cancel = &other, .task_id = 4, .minutes = 60, .unit_ms = 60_000 };
    done.stop.store(true, .release);
    done.run();
    try std.testing.expect(!other.requested.load(.acquire));
}

test "a cancel from the instance reaches a running job through the pump's heartbeat" {
    const testserver = @import("../testing/gitea_testserver.zig");
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    server.echo_acks = true;
    try server.reply("UpdateTask", "200 OK", "{\"state\":{}}");
    try server.reply("UpdateTask", "200 OK", "{\"state\":{\"result\":\"RESULT_CANCELLED\"}}");
    try server.replyAlways("UpdateTask", "200 OK", "{\"state\":{\"result\":\"RESULT_CANCELLED\"}}");
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cancel: job_steps.Cancel = .{};
    var buf: [64]u8 = undefined;
    const client: client_mod.Client = .{ .url = server.url(&buf), .deadline = .fromSeconds(5) };
    var r = try Reporter.init(std.testing.allocator, std.testing.io, client, 9, &log, &.{}, &cancel, &.{});
    defer r.deinit();
    r.interval_ms = 50;
    var pumping = try std.testing.io.concurrent(Reporter.pump, .{&r});
    var waited: u32 = 0;
    while (!cancel.requested.load(.acquire) and waited < 2400) : (waited += 1)
        try std.testing.io.sleep(.fromMilliseconds(25), .awake);
    r.stop.store(true, .release);
    pumping.cancel(std.testing.io);
    try std.testing.expect(cancel.requested.load(.acquire));
    // No result was sent while the job ran: the heartbeat carries none.
    try std.testing.expect(std.mem.indexOf(u8, server.nth("UpdateTask", 0).body, "\"result\"") == null);
}
