//! One job, from acquire to completejob: the job's log and spool, its native run, the
//! run state in the database, and what watches it meanwhile (the hold renewer, the cancel watch
//! and the stop deadline).
//!
//! Two parts of it are not GitHub's. What a job needs once it is parsed (a place at the memory
//! gate, its log and spool, the trust decision, the backend and its steps, what the memory gate
//! learns) is `Admitted`, `openSpool`, `awaitRoom`, `unrunnable`, `execute` and `reportCache`,
//! and the Gitea and Forgejo runner (`gitea/run.zig`) calls them for its own jobs. What is GitHub's
//! alone is `handleJob`'s acquire, its renewer, its cancel watch, the live feed and the uploads of
//! its results service, completejob and the run-state database; a platform supplies its own around
//! the shared part, through the step observer and the log's listener.

const std = @import("std");
const Config = @import("../config.zig").Config;
const auth = @import("../github/auth.zig");
const broker = @import("../github/broker.zig");
const runservice = @import("../github/runservice.zig");
pub const proc_stats = @import("../proc_stats.zig");
pub const metrics = @import("../metrics.zig");
const job_mod = @import("../job.zig");
const trust = @import("../trust.zig");
const Evaluator = @import("../steps/Evaluator.zig");
const expr = @import("../expr.zig");
const packageCacheScope = @import("../steps/set_up.zig").packageCacheScope;
const job_steps = @import("../steps.zig");
const native_reused_note = @import("../steps/JobLog.zig").native_reused_note;
const zig_release = @import("../zig_release.zig");
const db = @import("../db.zig");
const sink = @import("../sink.zig");
const redact = @import("../redact.zig");
const logfmt = @import("../logfmt.zig");
const nft = @import("../native/nft.zig");
const timefmt = @import("../timefmt.zig");
const Live = @import("../live.zig").Live;
const admission = @import("../admission.zig");
const priority = @import("../priority.zig");
const upload = @import("upload.zig");
const Runner = @import("../loop.zig").Runner;
const Cycle = @import("../loop.zig").Cycle;
const Registering = @import("../loop.zig").Registering;
const stopRequested = @import("../loop.zig").stopRequested;
const ratelimit = @import("../github/ratelimit.zig");
const stop_signals = &@import("../loop.zig").stop_signals;
const say = @import("exchange.zig").say;
const sayUnallocated = @import("../loop.zig").sayUnallocated;
const token_refresh_secs = @import("../loop.zig").token_refresh_secs;
const poll_timeout = @import("../loop.zig").poll_timeout;
const mintToken = @import("exchange.zig").mintToken;
const jsonString = @import("exchange.zig").jsonString;
const fail = @import("exchange.zig").fail;
const failBody = @import("exchange.zig").failBody;
const testRunner = @import("../loop.zig").testRunner;

const Allocator = std.mem.Allocator;

/// Writes run state at the transitions SPEC §5.2 names: job start, step start, step end, job end.
/// Database errors are counted and reported at the end; they never fail the job.
const Reporter = struct {
    store: *db.Store,
    arena: Allocator,
    io: std.Io,
    job_id: u64,
    run_id: u64,
    /// A write that fails is not reported where it is made (`catch {}` below): the store counts
    /// it, since with its writer a row fails after the call that queued it has returned, and
    /// `finishReporter` reports how many failed since this count, taken when the job started.
    failed_before: u64 = 0,

    fn observer(r: *Reporter) job_steps.Observer {
        return .{ .ptr = r, .startedFn = stepStartedFn, .finishedFn = stepFinishedFn };
    }

    fn iso(r: *Reporter, ms: i64) ?[]const u8 {
        if (ms <= 0) return null;
        return timefmt.isoTime(r.arena, ms) catch null;
    }

    /// Writes that failed since the job started (any runner's: they share the database).
    fn failures(r: *Reporter) u64 {
        return r.store.failed.load(.monotonic) -| r.failed_before;
    }

    fn stepStartedFn(ptr: *anyopaque, number: u32, name: []const u8, started_ms: i64) void {
        const r: *Reporter = @ptrCast(@alignCast(ptr));
        r.store.upsertStep(.{
            .job_id = r.job_id,
            .number = number,
            .name = name,
            .status = "in_progress",
            .started_at = r.iso(started_ms),
        }) catch {};
    }

    fn stepFinishedFn(ptr: *anyopaque, number: u32, res: job_steps.StepResult) void {
        const r: *Reporter = @ptrCast(@alignCast(ptr));
        r.store.upsertStep(.{
            .job_id = r.job_id,
            .number = number,
            .name = res.name,
            .status = "completed",
            .conclusion = stepConclusion(res),
            .started_at = r.iso(res.started_ms),
            .completed_at = r.iso(res.completed_ms),
        }) catch {};
    }

    fn jobStarted(r: *Reporter, job: job_mod.Job, runner_name: []const u8, now_ms: i64) void {
        const g = job.github;
        r.store.upsertRun(.{
            .id = r.run_id,
            .repo = g.repository,
            .workflow = if (g.workflow.len > 0) g.workflow else "(unknown)",
            .event = nonEmpty(g.event_name),
            .branch = nonEmpty(g.ref_name),
            .sha = nonEmpty(g.sha),
            .status = "in_progress",
        }) catch {};
        r.store.upsertJob(.{
            .id = r.job_id,
            .run_id = r.run_id,
            .name = jobName(job),
            .runner_name = runner_name,
            .status = "in_progress",
            .started_at = r.iso(now_ms),
        }) catch {};
        // Step 0 is "Set up job" (db/migrations/001_init.sql): registration, acquiring and parsing.
        r.store.upsertStep(.{
            .job_id = r.job_id,
            .number = 0,
            .name = "Set up job",
            .status = "completed",
            .conclusion = "success",
            .started_at = r.iso(now_ms),
            .completed_at = r.iso(now_ms),
        }) catch {};
    }

    /// "Set up job" failed after all: the job failed before its steps (refused, unsupported, or an
    /// action that could not be resolved). `jobStarted` recorded it as a success, as it is for
    /// every job that reaches its steps; GitHub shows it failed, and so must the database.
    fn setUpFailed(r: *Reporter, started_ms: i64, now_ms: i64) void {
        r.store.upsertStep(.{
            .job_id = r.job_id,
            .number = 0,
            .name = "Set up job",
            .status = "completed",
            .conclusion = "failure",
            .started_at = r.iso(started_ms),
            .completed_at = r.iso(now_ms),
        }) catch {};
    }

    fn jobFinished(
        r: *Reporter,
        job: job_mod.Job,
        runner_name: []const u8,
        conclusion: []const u8,
        started_ms: i64,
        now_ms: i64,
    ) void {
        r.store.upsertJob(.{
            .id = r.job_id,
            .run_id = r.run_id,
            .name = jobName(job),
            .runner_name = runner_name,
            .status = "completed",
            .conclusion = conclusion,
            .started_at = r.iso(started_ms),
            .completed_at = r.iso(now_ms),
        }) catch {};
        // One runner handles one job, so the run's state follows this job (SPEC §5.2).
        const g = job.github;
        r.store.upsertRun(.{
            .id = r.run_id,
            .repo = g.repository,
            .workflow = if (g.workflow.len > 0) g.workflow else "(unknown)",
            .event = nonEmpty(g.event_name),
            .branch = nonEmpty(g.ref_name),
            .sha = nonEmpty(g.sha),
            .status = "completed",
            .conclusion = conclusion,
            .completed_at = r.iso(now_ms),
        }) catch {};
    }
};

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

pub fn jobName(job: job_mod.Job) []const u8 {
    if (job.display_name.len > 0) return job.display_name;
    if (job.github.job.len > 0) return job.github.job;
    return "job";
}

/// Same vocabulary as the DB's `steps.conclusion`: success | failure | cancelled | skipped.
fn stepConclusion(res: job_steps.StepResult) []const u8 {
    return switch (res.outcome) {
        .success => "success",
        .failure => if (res.continued) "success" else "failure",
        .cancelled => "cancelled",
        .skipped, .not_run => "skipped",
    };
}

/// The runner's session, kept listening while a job runs (see `CancelWatch`).
const Listening = struct {
    creds: auth.Credentials,
    token: []const u8,
    token_at: i64,
    /// The broker's message URL, with the runner `Busy`.
    url: []const u8,
};

/// Whether an answer may pass with time: 5xx, 429, or a 403 that names a rate limit.
fn retryable(r: broker.Response) bool {
    return r.status.class() == .server_error or r.status == .too_many_requests or
        (r.status == .forbidden and r.wait_ms > 0);
}

/// Waits before each further acquire, in milliseconds: 15.5 s in all.
const acquire_retry_ms = [_]i64{ 500, 1000, 2000, 4000, 8000 };

/// Acquires the job, trying again while the request fails or GitHub answers 5xx. A job whose
/// acquire failed stays assigned to this runner until GitHub gives it to another, about 70 s later:
/// three jobs whose acquires failed at once with HostUnreachable started 72 s after the rest.
fn acquire(
    c: Runner,
    jr: runservice.JobRequest,
    token: []const u8,
    retry_ms: []const i64,
) !broker.Response {
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const last = attempt == retry_ms.len or stopRequested();
        if (runservice.acquire(c.arena, c.io, jr, token)) |r| {
            if (last or !retryable(r)) return r;
            try say(c, "'{s}': acquirejob answered HTTP {d}; trying again", .{
                c.name,
                @backingInt(r.status),
            });
            // At least what GitHub asked (`Retry-After`, a rate limit's reset); a stop ends the wait.
            if (try sleepUnlessStopped(c.io, ratelimit.wait(c.io, retry_ms[attempt], r.wait_ms))) return r;
            continue;
        } else |e| {
            // Cancelled: given up, not a failure to say or to try again.
            if (last or e == error.OutOfMemory or e == error.Canceled) return e;
            try say(c, "'{s}': acquirejob failed ({s}); trying again", .{ c.name, @errorName(e) });
            if (try sleepUnlessStopped(c.io, retry_ms[attempt])) return e;
        }
    }
}

/// Sleeps `ms`, or until a stop is requested if that comes first; true when it did. A wait on
/// GitHub's `Retry-After` can be a minute, and a SIGTERM must not wait for it: the sleep and a
/// watcher run next to each other and whichever ends first cancels the other (as `loop.poll`).
/// Cancellation of the caller is an error, not a stop.
fn sleepUnlessStopped(io: std.Io, ms: i64) error{ Canceled, ConcurrencyUnavailable }!bool {
    const Woke = union(enum) { elapsed: error{Canceled}!void, stopped: void };
    var buf: [2]Woke = undefined;
    var sel: std.Io.Select(Woke) = .init(io, &buf);
    errdefer while (sel.cancel()) |_| {};
    try sel.concurrent(.elapsed, sleepFor, .{ io, ms });
    try sel.concurrent(.stopped, sleepUntilStop, .{io});
    const first = try sel.await();
    while (sel.cancel()) |_| {}
    return switch (first) {
        .stopped => true,
        .elapsed => |slept| {
            try slept;
            return false;
        },
    };
}

fn sleepFor(io: std.Io, ms: i64) error{Canceled}!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

/// Returns once a stop is requested, or when cancelled. In short steps, as `waitForStop` does.
fn sleepUntilStop(io: std.Io) void {
    while (!stopRequested()) io.sleep(.fromMilliseconds(100), .awake) catch return;
}

/// The job's identity for the memory gate, in the trust scope the backends keep volumes apart by
/// (`packageCacheScope`): an untrusted job must not teach a trusted job's name its own size and run
/// time (`admission.jobKeyIn`). A job whose scope cannot be told is untrusted.
fn gateKey(c: Runner, job: job_mod.Job, name: []const u8) u64 {
    const g = job.github;
    const trusted = std.mem.eql(u8, trustScope(c, job), "repo");
    return admission.jobKeyIn(trusted, g.repository, g.workflow_ref, name);
}

/// The job's trust scope, as the backends keep volumes apart by it (`packageCacheScope`): `repo`
/// for a job the runner vouches for whose code is the repository's own, else `untrusted`, as is a
/// job whose scope cannot be told.
pub fn trustScope(c: Runner, job: job_mod.Job) []const u8 {
    const g = job.github;
    if (!trust.vouches(c.cfg.trusted_refs, c.cfg.trusted_events, g)) return "untrusted";
    var ev = Evaluator.init(c.arena, &job) catch return "untrusted";
    const scope = packageCacheScope(c.arena, &ev, g.repository, true) catch return "untrusted";
    return if (std.mem.eql(u8, scope, "repo")) "repo" else "untrusted";
}

/// The job's priority (`priority.zig`): the operator's policy file first, which is the word of whoever
/// runs the pool; then the job's own `ZIG_RUNNER_PRIORITY` (a workflow- or job-level `env:` with a
/// literal value), capped for what the operator allows a workflow and, for a job the runner does not
/// vouch for (a pull request), at the default level, so it cannot jump the line by asking; then
/// the pool's default.
fn jobPriority(c: Runner, policy: priority.Policy, job: job_mod.Job, name: []const u8) priority.Level {
    const cfg = c.cfg.admission_limits.priority;
    const g = job.github;
    if (policy.resolve(.{
        .repository = g.repository,
        .workflow_ref = g.workflow_ref,
        .event = g.event_name,
        .ref = g.ref,
        .job = name,
    })) |level| return level;
    const trusted = trust.vouches(c.cfg.trusted_refs, c.cfg.trusted_events, g);
    var asked: ?priority.Level = null;
    for (job.env) |e| {
        if (!std.mem.eql(u8, e.name, "ZIG_RUNNER_PRIORITY")) continue;
        switch (e.value) {
            // The later entry overrides, as for any variable (job-level over workflow-level).
            .lit => |v| asked = priority.fromEnv(v, cfg, trusted) orelse asked,
            .expr => {},
        }
    }
    return asked orelse cfg.default;
}

/// A job's place at the memory gate from the moment it is named to its end: it reserves what jobs
/// of its name took (`admission.Learned`), and what it took is learned and said when it ends.
pub const Admitted = struct {
    c: Runner,
    name: []const u8,

    pub fn begin(c: Runner, job: job_mod.Job) Admitted {
        const name = if (job.display_name.len > 0) job.display_name else job.github.job;
        if (c.gate) |gate| {
            gate.assigned(gateKey(c, job, name));
            gate.named(name);
            gate.prioritize(jobPriority(c, gate.pool.policy, job, name));
        }
        return .{ .c = c, .name = name };
    }

    pub fn end(a: Admitted) void {
        const gate = a.c.gate orelse return;
        const learned = gate.ended() orelse return;
        sayUnallocated(
            a.c,
            "job '{s}' took {f} at most (natively, in its own cgroup); reserving {f} for it while it starts",
            .{ a.name, admission.gb(learned.seen_mb), admission.gb(learned.estimate_mb) },
        );
    }
};

/// One job from its broker message `body` to completejob: acquire it, run it, upload what GitHub
/// shows, and say how the cycle ended.
pub fn handleJob(c: Runner, session: Listening, body: []const u8) !Cycle {
    // The process's resources as the job starts, for its `job-end:` line.
    const stats_before = proc_stats.read();
    const runner_token = session.token;
    const jr = runservice.parseJobRequest(c.arena, body) catch |e| return fail(c, "job request", e);
    // A scale set's job was admitted before it was acquired: its reservation is this runner's now,
    // if GitHub gave it the job it was registered for (`admission.Gate.take`).
    if (c.jit != null) if (c.gate) |g| {
        _ = g.take(std.fmt.parseInt(u64, jr.runner_request_id, 10) catch 0);
    };
    const acq = acquire(c, jr, runner_token, &acquire_retry_ms) catch |e|
        return fail(c, "acquirejob", e);
    if (acq.status.class() != .success) return failBody(c, "acquirejob", acq);

    // The definition holds secrets; it is parsed but never printed.
    const job = job_mod.parse(c.arena, acq.body) catch |e| return fail(c, "parse job", e);
    // Known by name now: it reserves what jobs of its name took (`admission.Learned`), and what it
    // takes is learned when it ends.
    const admitted = Admitted.begin(c, job);
    defer admitted.end();
    var counted: metrics.Metrics.Job = .begin(c.metrics);
    defer counted.end();

    // GitHub cancels a job (in its UI, or at the job's timeout-minutes) through the runner's
    // session.
    var cancel: job_steps.Cancel = .{};
    // Keep the hold on the job while it runs, as GitHub's runner does (see `Renewer`).
    var renewer = Renewer.init(c, job, jr, &cancel);
    var renewing: ?std.Io.Future(void) = c.io.concurrent(Renewer.run, .{&renewer}) catch null;
    // Cancelled rather than waited for: it sleeps in 50 ms steps, and the job's end (and the
    // runner's next session) waited out the rest of one, 25 ms a job on average.
    defer if (renewing) |*f| {
        renewer.stop.store(true, .release);
        f.cancel(c.io);
    };
    var watcher = CancelWatch.init(c, session, job, &cancel);
    var watching: ?std.Io.Future(void) = c.io.concurrent(CancelWatch.run, .{&watcher}) catch null;
    defer if (watching) |*f| {
        watcher.stop.store(true, .release);
        f.cancel(c.io);
    };
    // The runner stopping cancels the job too, once it has had its time to finish.
    var deadline: StopDeadline = .{ .c = c, .cancel = &cancel, .log_job = job.check_run_id };
    var stopping: ?std.Io.Future(void) = c.io.concurrent(StopDeadline.run, .{&deadline}) catch
        null;
    defer if (stopping) |*f| {
        deadline.stop.store(true, .release);
        f.cancel(c.io);
    };
    // Everything the job logs is also kept (redacted, timestamped) so it can be uploaded to GitHub.
    var collect: sink.LogSink = .{ .collect = .{ .arena = c.arena, .io = c.io, .inner = c.log } };
    // Each secret in every form it can take in output (redact.forms): a multi-line one line by line.
    collect.setSecrets(try redact.expand(c.arena, try std.mem.concat(c.arena, []const u8, &.{ c.secrets, job.secrets })));
    const log = &collect;
    const spool = try openSpool(c, job, &collect);
    defer if (spool) |sp| sp.close(c.io);
    // The job, live in GitHub's UI: its steps as they run and their lines as they are logged.
    var live = try Live.init(c.gpa, c.arena, c.io, &job, c.log);
    collect.collect.listener = live.listener();
    live.start(std.Io.Clock.real.now(c.io).toMilliseconds());
    var live_done = false;
    defer if (!live_done) {
        collect.collect.listener = null;
        live.finish(&.{});
    };
    // Each step's log goes up as the step finishes; lines and step events go on to the live view.
    var step_logs = try upload.StepLogs.init(c.gpa, c.io, &job, live.ids, live.listener(), live.observer());
    collect.collect.listener = step_logs.listener();
    defer {
        collect.collect.listener = null;
        step_logs.deinit();
    }
    // For the runner's own console and database only: the job's log starts as GitHub's does.
    try sayAcquired(c.log, c.arena, job);
    // Named, the job asks the gate for its own room: a native pool's runners reserved little to
    // be handed it.
    if (c.gate) |gate| try awaitRoom(c, gate, log, job, &cancel);
    counted.started();

    const job_started_ms = std.Io.Clock.real.now(c.io).toMilliseconds();
    var reporter = try startReporter(c, job, job_started_ms);
    // Each step's `step-end:` line, made as it ends, logged with the job's `native phases`.
    var step_ends: std.Io.Writer.Allocating = .init(c.arena);
    var step_ends_said = false;
    defer if (!step_ends_said) sayStepEnds(c, &step_ends);
    const result = runJobSteps(c, job, log, &cancel, &live, &step_logs, if (reporter) |*r| r else null, &step_ends) catch |e|
        try runnerFailedJob(c, job, log, e);
    // A native job's teardown (its eviction of the store, its network, its cgroup) comes after its
    // result is reported to GitHub, not before: the result does not depend on it. It runs on every
    // path out of here, and before the gate lets go of the job (`gate.ended`, deferred above), so
    // the job's memory stays counted while its cgroup is up, and before the runner polls again,
    // so the next job never meets the slot, the network or the cgroup this one still holds.
    var phases: ?[]const u8 = result.native_phases;
    defer if (result.teardown) |t| {
        _ = t.run();
    };
    // The steps are done: register the next runner, and open its session, while this job is
    // wrapped up.
    if (c.next) |slot| if (slot.* == null and c.registered == null and !stopRequested()) {
        slot.* = Registering.start(c) catch null;
    };

    const completion = try logCompleteJob(c, job, log, &live, result, job_started_ms);
    if (reporter) |*r| {
        try finishReporter(c, r, job, result, job_started_ms);
    }
    try reportCache(c, job, log);
    const shown = try upload.shownSteps(c.arena, live.ids, job, result, job_started_ms, completion);
    const kept = log.collect.kept();
    {
        // The live view ends with the steps as completejob reports them, while the logs go up:
        // its last requests (the lines left, the final step list) and the uploads are
        // independent, as GitHub's runner sends its timeline and its logs from queues of their
        // own, and both are done before completejob. One after the other, the job's end waited
        // for both.
        const finals = try liveFinals(c.arena, shown);
        live_done = true;
        collect.collect.listener = null;
        var finishing: ?std.Io.Future(void) = c.io.concurrent(Live.finish, .{ &live, finals }) catch
            null;
        defer if (finishing) |*f| f.await(c.io);
        if (finishing == null) live.finish(finals);
        try upload.logs(c, job, shown, &kept, result.summaries, log.currentSecrets(), &step_logs, .{});
    }

    const conclusion = jobConclusion(result);
    const failed = try completeJobWithRetry(c, jr, job, conclusion, shown, result, log.currentSecrets());
    counted.finished(.of(result.cancelled, result.succeeded));
    if (failed == null) try sayJob(log, c.arena, job, "job {s}", .{@tagName(conclusion)});
    // The result is with GitHub: the job's hold needs no more renewing, and the teardown can go.
    renewer.stop.store(true, .release);
    if (result.teardown) |t| phases = t.run();
    step_ends_said = true;
    sayStepEnds(c, &step_ends);
    if (phases) |p| try c.err.print("job {d} '{f}': native phases (ms): {s}\n", .{
        job.check_run_id,
        logfmt.name(jobName(job)),
        p,
    });
    sayJobEnd(c, job, stats_before, if (result.teardown) |t| t.blocked() else null);
    if (failed) |f| return f;
    return .{ .job = result.succeeded };
}

/// The `step-end:` lines the job's steps made (`steps/step_end.zig`).
fn sayStepEnds(c: Runner, lines: *std.Io.Writer.Allocating) void {
    c.err.writeAll(lines.written()) catch return;
}

/// `blocked_net=12 blocked_host=0`, in packets; `?` for a job whose traffic was not counted.
const BlockedText = struct {
    v: ?nft.Blocked,

    pub fn format(b: BlockedText, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const v = b.v orelse return w.writeAll("blocked_net=? blocked_host=?");
        try w.print("blocked_net={d} blocked_host={d}", .{ v.net, v.host });
    }
};

/// One line per job, once its teardown ran: the runner process's resources and what changed while
/// the job ran (`proc_stats`), so a leak shows as a trend across jobs (other jobs of the process
/// change them too: a trend, not a charge). A child left unwaited for is a warning: each is a
/// process the runner lost track of. `blocked` is what the network's rules dropped of the job's.
pub fn sayJobEnd(c: Runner, job: job_mod.Job, before: proc_stats.Stats, blocked: ?nft.Blocked) void {
    const after = proc_stats.read();
    c.err.print("job-end: job={d} name='{f}' {f} {f} {f}\n", .{
        job.check_run_id,
        logfmt.name(jobName(job)),
        after,
        proc_stats.Delta{ .before = before, .after = after },
        BlockedText{ .v = blocked },
    }) catch return;
    if (after.zombies) |z| if (z > 0)
        logfmt.warn("zombie_children", "job={d} count={d}", .{ job.check_run_id, z });
}

/// How often a job waiting for room looks for a cancel, or a reservation that dropped.
const room_step_ms = 50;

/// Holds the job, GitHub's and renewed (`Renewer`), until the memory gate has room for it
/// (`admission.Gate.start`): on a native pool the gate is checked once the job is named, not when
/// the runner polls. Looks again when a reservation drops (`Admission.changes`), and every
/// `Admission.recheck` otherwise. GitHub cancelling the job ends the wait: what runs then is the
/// steps that survive a cancel. A runner told to stop keeps waiting, for `StopDeadline` to cancel
/// the job once its grace has passed. Said in the job's own log when it waits and when it stops.
pub fn awaitRoom(
    c: Runner,
    gate: *admission.Gate,
    log: *sink.LogSink,
    job: job_mod.Job,
    cancel: *job_steps.Cancel,
) !void {
    var since_ms: ?i64 = null;
    while (true) {
        // Read before the look, so that a change between the look and the wait is not missed.
        const seen = gate.pool.changes();
        switch (gate.start()) {
            .started => break,
            .forced => |hold| {
                try sayJob(log, c.arena, job, "Nothing else runs, so the job starts without " ++
                    "the room it asked for: {f}", .{hold});
                break;
            },
            .wait => |hold| {
                if (since_ms == null) {
                    since_ms = std.Io.Clock.awake.now(c.io).toMilliseconds();
                    try sayJob(log, c.arena, job, "Waiting for room in memory before " ++
                        "starting (the job is kept): {f}", .{hold});
                    sayUnallocated(c, "job {d} waits for room in memory: {f}", .{
                        job.check_run_id,
                        hold,
                    });
                }
                var left = gate.pool.recheck.toMilliseconds();
                while (left > 0 and gate.pool.changes() == seen and
                    !cancel.requested.load(.acquire)) : (left -= @min(left, room_step_ms))
                {
                    try c.io.sleep(.fromMilliseconds(@min(left, room_step_ms)), .awake);
                }
                if (cancel.requested.load(.acquire)) {
                    gate.startNow();
                    try sayJob(log, c.arena, job, "Cancelled while waiting for room in memory", .{});
                    break;
                }
            },
        }
    }
    if (since_ms) |t| {
        const waited_ms = std.Io.Clock.awake.now(c.io).toMilliseconds() - t;
        try sayJob(log, c.arena, job, "Waited {d}.{d} s for room in memory", .{
            @divTrunc(waited_ms, 1000),
            @divTrunc(@mod(waited_ms, 1000), 100),
        });
        sayUnallocated(c, "job {d} waited {d} ms for room in memory", .{ job.check_run_id, waited_ms });
    }
}

/// A line in the job's log, under its "Set up job" step, as `std.fmt` writes it.
pub fn sayJob(
    log: *sink.LogSink,
    arena: Allocator,
    job: job_mod.Job,
    comptime fmt: []const u8,
    args: anytype,
) !void {
    try log.append(job.check_run_id, 0, .stdout, try std.fmt.allocPrint(arena, fmt, args));
}

/// Whose job it is, for the operator: the repository, and the event, ref and commit it runs for.
/// The ref is named by whoever pushed it, so each value is quoted when it is not plain.
fn sayAcquired(log: *sink.LogSink, arena: Allocator, job: job_mod.Job) !void {
    const g = job.github;
    try sayJob(log, arena, job, "job acquired: {d} steps repo={f} event={f} ref={f} sha={f}", .{
        job.steps.len, logfmt.q(g.repository), logfmt.q(g.event_name), logfmt.q(g.ref), logfmt.q(g.sha),
    });
}

test "the job acquired line says whose job it is, on one line whatever the ref is called" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
        .github = .{ .repository = "o/r", .event_name = "push", .ref = "refs/heads/main", .sha = "abc123" },
    };
    try sayAcquired(&log, a.allocator(), job);
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), "job acquired: 0 steps repo=o/r event=push " ++
        "ref=refs/heads/main sha=abc123\n"));
    out.end = 0;
    job.github.ref = "refs/heads/a sha=b\nwarn: kind=x";
    try sayAcquired(&log, a.allocator(), job);
    try std.testing.expect(std.mem.endsWith(u8, out.buffered(), " ref=\"refs/heads/a sha=b\\nwarn: kind=x\" sha=abc123\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.buffered(), "\n"));
}

/// The run-state rows at the job's end, and a note when any of its writes failed.
fn finishReporter(
    c: Runner,
    r: *Reporter,
    job: job_mod.Job,
    result: job_steps.Result,
    job_started_ms: i64,
) !void {
    const ended_ms = std.Io.Clock.real.now(c.io).toMilliseconds();
    recordFinished(r, job, c.name, result, job_started_ms, ended_ms);
    const failed = r.failures();
    if (failed > 0) try logfmt.line(c.err, .warn, "run_state_writes_failed", "job={d} failed={d} last={f}", .{
        job.check_run_id, failed, logfmt.q(r.store.lastError(c.arena)),
    });
}

/// The job's end in the run-state database: its conclusion, and "Set up job" failed when the job
/// failed before its steps.
fn recordFinished(
    r: *Reporter,
    job: job_mod.Job,
    runner_name: []const u8,
    result: job_steps.Result,
    started_ms: i64,
    ended_ms: i64,
) void {
    if (result.set_up_failed) r.setUpFailed(started_ms, ended_ms);
    r.jobFinished(job, runner_name, reporterConclusion(result), started_ms, ended_ms);
}

test "integration: a job failed before its steps is recorded with Set up job failed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sc = try @import("../testing/dbtest.zig").Scratch.create(arena);
    defer sc.destroy();
    var store = try db.Store.open(std.testing.allocator, std.testing.io, sc.cfg, sc.schema);
    defer store.close();

    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
        .github = .{ .repository = "o/r", .run_id = "42", .workflow = "ci", .event_name = "pull_request" },
    };
    var r: Reporter = .{ .store = &store, .arena = arena, .io = std.testing.io, .job_id = 7, .run_id = 42 };
    const started: i64 = 1_760_000_000_000;
    r.jobStarted(job, "zig-1", started);
    // Recorded as a success when the job starts, as for every job that reaches its steps.
    try std.testing.expectEqualStrings("success", try sc.scalar("select conclusion from steps where job_id = 7 and number = 0"));

    recordFinished(&r, job, "zig-1", try failedInSetUp(arena, 0), started, started + 500);
    try std.testing.expectEqual(@as(u64, 0), r.failures());
    try std.testing.expectEqualStrings("failure", try sc.scalar("select conclusion from steps where job_id = 7 and number = 0"));
    try std.testing.expectEqualStrings("completed/failure", try sc.scalar("select status || '/' || conclusion from jobs where id = 7"));
}

/// What completejob is told: cancelled first, then whether every step that had to succeed did.
fn jobConclusion(result: job_steps.Result) runservice.Conclusion {
    if (result.cancelled) return .canceled;
    if (result.succeeded) return .succeeded;
    return .failed;
}

/// The job's log on disk while it runs, rather than in memory until it ends: it is then bounded by
/// the spool and survives the process (see `sink.Spool`). Best effort — a file the runner cannot
/// make is said once and the lines stay in memory, because logging must not fail a job. Null when
/// the runner has no spool directory (`SpoolDir`) or the file could not be made. It lives on the
/// cycle's arena so the collector can be pointed at it here, where it cannot be forgotten: the
/// first extraction of handleJob dropped that one line, and only an unused-parameter error caught
/// it.
const JobSpool = struct {
    spool: sink.Spool,
    dir: std.Io.Dir,
    /// The file's name in `dir`.
    name: []const u8,

    pub fn close(sp: *JobSpool, io: std.Io) void {
        sp.spool.file.close(io);
        sp.dir.deleteFile(io, sp.name) catch {};
    }
};

pub fn openSpool(c: Runner, job: job_mod.Job, collect: *sink.LogSink) !?*JobSpool {
    const sd = c.spool_dir orelse return null;
    const name = std.fmt.allocPrint(c.arena, "zig-runner-job-{d}.log", .{job.check_run_id}) catch
        return null;
    // Created, never opened: whatever is already at the name, a symlink planted there included, is
    // refused rather than followed or written through (#106). Readable by the runner's user alone,
    // like the directory it is in.
    const file = sd.dir.createFile(c.io, name, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    }) catch |e| {
        try logfmt.line(c.err, .warn, "log_spool_unusable", "job={d} dir={f} err={t} log=memory", .{
            job.check_run_id, logfmt.q(sd.path), e,
        });
        return null;
    };
    const js = try c.arena.create(JobSpool);
    js.* = .{ .spool = .{ .file = file, .io = c.io }, .dir = sd.dir, .name = name };
    collect.collect.spool = &js.spool;
    return js;
}

/// The runner's own directory for its jobs' logs, `<log_spool_dir>/zig-runner-<uid>`, made once
/// when the pool starts. A shared /tmp is anyone's to write in: a log file made there by name could
/// be a link someone else planted, or be read by them (#106). The systemd unit's `PrivateTmp`
/// gives the runner a /tmp of its own; this makes running it by hand as safe. A directory already
/// there is used only if it is a directory (not a link to one), owned by the runner's user and
/// closed to everyone else. It is held open, so the files go in the directory that was checked
/// whatever later happens to its path.
pub const SpoolDir = struct {
    dir: std.Io.Dir,
    path: []const u8,

    pub fn open(arena: Allocator, io: std.Io, base: []const u8) !SpoolDir {
        const uid = std.os.linux.geteuid();
        const path = try std.fmt.allocPrint(arena, "{s}/zig-runner-{d}", .{ base, uid });
        std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => {},
            else => return e,
        };
        // A link is not followed: opening one fails here rather than opening its target.
        const dir = try std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        try checkPrivate(dir, uid);
        return .{ .dir = dir, .path = path };
    }

    pub fn close(sd: SpoolDir, io: std.Io) void {
        sd.dir.close(io);
    }

    /// Asked of the open directory, not its path, so what is checked is what the files go in.
    fn checkPrivate(
        dir: std.Io.Dir,
        uid: std.os.linux.uid_t,
    ) error{ SpoolDirUnchecked, SpoolDirNotOurs, SpoolDirNotPrivate }!void {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const rc = linux.statx(
            dir.handle,
            "",
            linux.AT.EMPTY_PATH,
            .{ .TYPE = true, .MODE = true, .UID = true },
            &st,
        );
        if (linux.errno(rc) != .SUCCESS) return error.SpoolDirUnchecked;
        if (!st.mask.TYPE or !st.mask.MODE or !st.mask.UID) return error.SpoolDirUnchecked;
        if (st.uid != uid) return error.SpoolDirNotOurs;
        if (st.mode & linux.S.IFMT != linux.S.IFDIR) return error.SpoolDirNotOurs;
        if (st.mode & 0o777 != 0o700) return error.SpoolDirNotPrivate;
    }
};

/// The job's conclusion as the run-state database records it.
fn reporterConclusion(result: job_steps.Result) []const u8 {
    if (result.cancelled) return "cancelled";
    return if (result.succeeded) "success" else "failure";
}

/// Run state in the database, when there is one and the job can be identified. The reporter is
/// returned by value and the caller keeps it, because the spool pointer into `collect` is set here.
fn startReporter(c: Runner, job: job_mod.Job, job_started_ms: i64) !?Reporter {
    const st = c.store orelse return null;
    const run_id = std.fmt.parseInt(u64, job.github.run_id, 10) catch 0;
    if (run_id == 0 or job.check_run_id == 0) {
        try logfmt.line(c.err, .warn, "run_state_not_recorded", "job={d} reason=no_run_id", .{job.check_run_id});
        return null;
    }
    var reporter: Reporter = .{
        .store = st,
        .arena = c.arena,
        .io = c.io,
        .job_id = job.check_run_id,
        .run_id = run_id,
        .failed_before = st.failed.load(.monotonic),
    };
    reporter.jobStarted(job, c.name, job_started_ms);
    return reporter;
}

/// The steps, run natively — or failed up front (`unrunnable`).
fn runJobSteps(
    c: Runner,
    job: job_mod.Job,
    log: *sink.LogSink,
    cancel: *job_steps.Cancel,
    live: *Live,
    /// Told of the steps first; passes them on to `live`.
    step_logs: *upload.StepLogs,
    reporter: ?*Reporter,
    step_ends: ?*std.Io.Writer.Allocating,
) !job_steps.Result {
    if (try unrunnable(c, job, log)) |failed| return failed;
    return execute(c, job, log, cancel, observer: {
        live.next = if (reporter) |r| r.observer() else null;
        break :observer step_logs.observer();
    }, step_ends);
}

/// A job whose steps ended in an error of the runner's own rather than a result: failed in "Set up
/// job" with the error's name, and reported to GitHub as any failed job is. A step's run already
/// fails the step with it (`steps.runnerFailed`); this is for the rest (the job's native set-up,
/// what comes between steps). Only the task's cancel goes on up: any error let through here once
/// stopped the whole runner (`runner_stopped`), its job never completed.
fn runnerFailedJob(c: Runner, job: job_mod.Job, log: *sink.LogSink, e: anyerror) !job_steps.Result {
    if (e == error.Canceled) return error.Canceled;
    try logfmt.line(c.err, .err, "job_runner_error", "job={d} err={t}", .{ job.check_run_id, e });
    try log.append(job.check_run_id, 0, .stderr, try std.fmt.allocPrint(
        c.arena,
        "Runner error: the runner failed while running the job: {t}",
        .{e},
    ));
    return try failedInSetUp(c.arena, job.steps.len);
}

/// The result of a job this runner does not run: one it does not trust (`trust.zig`), or whose
/// `container:` or `services:` it does not support, failed in "Set up job" rather than run in ways
/// that would fail confusingly without them. Null when the job may run.
pub fn unrunnable(c: Runner, job: job_mod.Job, log: *sink.LogSink) !?job_steps.Result {
    const cfg = c.cfg;
    const refused = try trust.refusal(c.arena, cfg.trusted_refs, cfg.trusted_events, job.github) orelse
        if (cfg.refuse_forks) try forkRefusal(c.arena, job) else null;
    if (refused) |why| try logfmt.line(c.err, .warn, "job_refused", "job={d} why={f}", .{ job.check_run_id, logfmt.q(why) });
    const unsupported: ?[]const u8 = refused orelse job.container_error orelse job.services_error;
    const why = unsupported orelse return null;
    // Nothing of it ran: not learned from, whatever name it has (the reservation is released
    // when the job ends, as for any job).
    if (c.gate) |gate| gate.replayed();
    try log.append(job.check_run_id, 0, .stderr, why);
    return try failedInSetUp(c.arena, job.steps.len);
}

/// Why the job is refused as a fork's code (`RUNNER_REFUSE_FORKS`, `trust.forkRefusal`), or null:
/// its head repository read from the event GitHub wrote into the job, which the workflow cannot
/// change. A job whose event cannot be read has no head, and is refused if its event needs one.
fn forkRefusal(arena: Allocator, job: job_mod.Job) Allocator.Error!?[]const u8 {
    const path = trust.headRepositoryPath(job.github.event_name) orelse return null;
    const head: []const u8 = head: {
        const ev = Evaluator.init(arena, &job) catch break :head "";
        const ctxs = [_]expr.Value.Entry{.{ .key = "github", .value = ev.github }};
        break :head expr.evalString(arena, path, .{ .contexts = &ctxs }) catch "";
    };
    return trust.forkRefusal(arena, job.github, head);
}

/// The steps of a job that may run, on the backend the runner is set up for, told to `observer` as
/// each starts and ends. The result carries the native teardown not run yet (`defer_teardown`): the
/// caller runs it once it has reported, as `handleJob` does. `step_ends` collects each step's
/// `step-end:` line (`steps/step_end.zig`), or null for none.
pub fn execute(
    c: Runner,
    job: job_mod.Job,
    log: *sink.LogSink,
    cancel: *job_steps.Cancel,
    observer: ?job_steps.Observer,
    step_ends: ?*std.Io.Writer.Allocating,
) !job_steps.Result {
    const cfg = c.cfg;
    const zig_seeds: zig_release.Resolved = if (cfg.zig_seed_registry) |r|
        try r.forJob(c.arena)
    else
        .{ .seeds = cfg.zig_seeds, .unverified = cfg.zig_seeds_unverified };
    var native = try job_steps.Backend.configFor(
        c.arena,
        c.io,
        c.environ,
        cfg,
        trust.vouches(cfg.trusted_refs, cfg.trusted_events, job.github),
    );
    // A native job is measured in its own cgroup (`admission.Gate.native`).
    if (native) |*n| {
        n.gate = c.gate;
        n.seed_builds = c.seed_builds;
    }
    const chosen = try @import("job_image.zig").forJob(c.arena, c.io, cfg, job);
    var result = try job_steps.run(c.arena, c.io, .{
        .image = chosen.image,
        .image_note = chosen.note,
        .js_runtime = c.cfg.js_runtime,
        .gpa = c.gpa,
        .package_caches = c.cfg.package_caches,
        .tool_trees = c.cfg.tool_trees,
        // The same rule as the gate above, without its `*`: a runner that lets every job through
        // vouches for none, so none of its jobs share the trusted jobs' caches (#105).
        .trusted = trust.vouches(cfg.trusted_refs, cfg.trusted_events, job.github),
        .uv_env_in_cache = c.cfg.uv_env_in_cache,
        .zig_local_cache = c.cfg.zig_local_cache,
        .zig_local_cache_max_mb = c.cfg.zig_local_cache_max_mb,
        .cargo_target_cache = c.cfg.cargo_target_cache,
        .cargo_target_cache_max_mb = c.cfg.cargo_target_cache_max_mb,
        .zig_seeds = zig_seeds.seeds,
        .zig_seeds_unverified = zig_seeds.unverified,
        .zig_seed_registry = cfg.zig_seed_registry,
        .step_cache = c.cfg.step_cache,
        .hooks = c.cfg.hooks,
        .step_user = c.cfg.step_user,
        .provisioned_image = c.cfg.provisioned_image,
        .cancel = cancel,
        .observer = observer,
        .sink_job_id = job.check_run_id,
        .runner_name = c.name,
        .native = native,
        .step_ends = step_ends,
        // Reported first, torn down after (`handleJob`).
        .defer_teardown = true,
    }, job, log);
    // Whatever ends this call before its caller has the result: the teardown must still run.
    errdefer if (result.teardown) |t| {
        _ = t.run();
    };
    // A cancel can also end the job through a query it cut short (past the grace period).
    if (cancel.requested.load(.acquire)) {
        result.cancelled = true;
        result.succeeded = false;
    }
    if (result.runner_error) |msg| if (!result.cancelled) {
        try log.append(job.check_run_id, 0, .stderr, "the job could not run before its steps:");
        try log.append(job.check_run_id, 0, .stderr, msg);
    };
    return result;
}

/// A job failed before any of its steps: "Set up job" failed, as GitHub's runner shows it, and the
/// steps keep their numbers without running (so "Complete job" does not take the first one's).
fn failedInSetUp(arena: std.mem.Allocator, steps: usize) !job_steps.Result {
    const step_results = try arena.alloc(job_steps.StepResult, steps);
    @memset(step_results, .{});
    return .{
        .steps = step_results,
        .runner_error = null,
        .succeeded = false,
        .set_up_failed = true,
    };
}

test "the gate learns a job in its trust scope, and not at all from one the runner refused (#465)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var stdout_log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .trusted_events = "push",
    };
    const c = testRunner(arena, &stdout_log, &err, &cfg);
    const wf = "o/r/.github/workflows/ci.yml@refs/heads/main";
    const main: job_mod.Github = .{
        .repository = "o/r",
        .ref = "refs/heads/main",
        .event_name = "push",
        .workflow_ref = wf,
    };
    var job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
        .github = main,
    };
    const trusted = admission.jobKeyIn(true, "o/r", wf, "zig");
    const untrusted = admission.jobKeyIn(false, "o/r", wf, "zig");
    try std.testing.expectEqual(trusted, gateKey(c, job, "zig"));
    // An event the runner does not vouch for, a ref it does not, and a fork's pull request on a
    // runner that does vouch for pull requests.
    job.github.event_name = "pull_request";
    try std.testing.expectEqual(untrusted, gateKey(c, job, "zig"));
    job.github = main;
    job.github.ref = "refs/heads/topic";
    try std.testing.expectEqual(untrusted, gateKey(c, job, "zig"));
    job.github = main;
    cfg.trusted_events = "push,pull_request";
    job.github.event_name = "pull_request";
    const fork =
        \\{"github":{"t":2,"d":[{"k":"event","v":{"t":2,"d":[{"k":"pull_request","v":{"t":2,"d":[
        \\{"k":"head","v":{"t":2,"d":[{"k":"repo","v":{"t":2,"d":[{"k":"full_name","v":"someone/r"}]}}]}}]}}]}}]}}
    ;
    // One that does not say whose code it is counts as a fork's.
    try std.testing.expectEqual(untrusted, gateKey(c, job, "zig"));
    const own = try std.mem.replaceOwned(u8, arena, fork, "someone/r", "o/r");
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, own, .{});
    try std.testing.expectEqual(trusted, gateKey(c, job, "zig"));
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, fork, .{});
    try std.testing.expectEqual(untrusted, gateKey(c, job, "zig"));

    // A refused job: the steps are failed in set-up and the gate is told not to learn from it.
    var slots: [1]admission.Admission.Slot = undefined;
    var pool: admission.Admission = .init(std.testing.io, .{}, &slots);
    var gate: admission.Gate = .{ .pool = &pool, .slot = 0 };
    cfg.trusted_events = "push";
    var runner = c;
    runner.gate = &gate;
    job.github = main;
    job.github.ref = "refs/heads/topic";
    gate.leave(true);
    gate.assigned(gateKey(c, job, "zig"));
    pool.slots[0].base_mb = 0;
    pool.slots[0].peak_mb = 5000;
    var cancel: job_steps.Cancel = .{};
    var log: sink.LogSink = .{ .collect = .{ .arena = arena, .io = std.testing.io, .inner = &stdout_log } };
    const result = try runJobSteps(runner, job, &log, &cancel, undefined, undefined, null, null);
    try std.testing.expect(result.set_up_failed);
    try std.testing.expect(gate.ended() == null);
    try std.testing.expectEqual(@as(usize, 0), pool.learned.len);
    try std.testing.expectEqual(@as(i64, std.math.minInt(i64)), pool.slots[0].started_ms);
}

test "RUNNER_REFUSE_FORKS: a fork's pull request fails in Set up job, the repository's own runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var stdout_log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    // A pre-prod's gate: every ref, pull requests and the merge queue.
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "*",
        .trusted_events = "pull_request,merge_group",
        .refuse_forks = true,
    };
    const c = testRunner(arena, &stdout_log, &err, &cfg);
    var job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
        .github = .{
            .repository = "o/r",
            .ref = "refs/pull/7/merge",
            .event_name = "pull_request",
            .workflow_ref = "o/r/.github/workflows/ci.yml@refs/pull/7/merge",
        },
    };
    const head =
        \\{{"github":{{"t":2,"d":[{{"k":"event","v":{{"t":2,"d":[{{"k":"pull_request","v":{{"t":2,"d":[
        \\{{"k":"head","v":{{"t":2,"d":[{{"k":"repo","v":{{"t":2,"d":[{{"k":"full_name","v":"{s}"}}]}}}}]}}}}]}}}}]}}}}]}}}}
    ;
    const own = try std.fmt.allocPrint(arena, head, .{"o/r"});
    const fork = try std.fmt.allocPrint(arena, head, .{"someone/r"});
    var log: sink.LogSink = .{ .collect = .{ .arena = arena, .io = std.testing.io, .inner = &stdout_log } };

    // The repository's own branch: nothing refuses it.
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, own, .{});
    try std.testing.expectEqual(null, try unrunnable(c, job, &log));
    // A merge group names no head: its code is the repository's.
    var queue = job;
    queue.github.event_name = "merge_group";
    queue.github.ref = "refs/heads/gh-readonly-queue/main/pr-7-0123";
    queue.context_data = .null;
    try std.testing.expectEqual(null, try unrunnable(c, queue, &log));

    // A fork's, and a pull request whose head is missing (a deleted fork): failed in set-up, the
    // reason in the job's log.
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena, fork, .{});
    try std.testing.expect((try unrunnable(c, job, &log)).?.set_up_failed);
    var orphan = job;
    orphan.context_data = .null;
    try std.testing.expect((try unrunnable(c, orphan, &log)).?.set_up_failed);
    const lines = log.collect.collected(arena);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "comes from 'someone/r', not 'o/r'") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[1].text, "does not say which repository") != null);

    // Off (the default), the fork's job passes this gate: the trust lists alone decide.
    cfg.refuse_forks = false;
    try std.testing.expectEqual(null, try unrunnable(c, job, &log));
}

test "a job failed before its steps fails in Set up job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const r = try failedInSetUp(a.allocator(), 2);
    try std.testing.expect(r.set_up_failed and !r.succeeded);
    try std.testing.expectEqual(@as(usize, 2), r.steps.len);
}

/// "Complete job", as GitHub's runner ends a job (the job's containers went with its session).
/// Returns where that step sits, for `upload.shownSteps`.
fn logCompleteJob(
    c: Runner,
    job: job_mod.Job,
    log: *sink.LogSink,
    live: *Live,
    result: job_steps.Result,
    job_started_ms: i64,
) !upload.CompleteStep {
    const complete_started = std.Io.Clock.real.now(c.io).toMilliseconds();
    const after_last: u32 = @intCast(job.steps.len + 1);
    const complete_step: u32 = if (result.next_log_step > 0) result.next_log_step else after_last;
    if (result.set_up_failed) {
        // GitHub keeps a step's first conclusion and number: say "Set up job" failed before
        // "Complete job" starts (which would end it as a success), and number the steps that did
        // not run.
        live.end(0, "Set up job", .failure, job_started_ms, complete_started);
        live.skipNumbers(@intCast(job.steps.len));
    }
    live.begin(complete_step, "Complete job", complete_started);
    for (result.output_lines) |l| try log.append(job.check_run_id, complete_step, .stdout, l);
    try log.append(job.check_run_id, complete_step, .stdout, "Cleaning up orphan processes");
    try log.flush();
    return .{
        .log_step = complete_step,
        .started_ms = complete_started,
        .completed_ms = std.Io.Clock.real.now(c.io).toMilliseconds(),
    };
}

/// On the runner's own console: how many steps were served from cache, as the step logs say
/// (`native_reused_note`) — what step caching saved this job. A job with a step replayed is not
/// learned from by the memory gate (`admission.Gate.replayed`).
pub fn reportCache(c: Runner, job: job_mod.Job, log: *sink.LogSink) !void {
    if (c.cfg.step_cache and job.steps.len > 0) {
        var replayed: usize = 0;
        // Read a line at a time, not held: the log can be the 64 MiB it keeps.
        const kept = log.collect.kept();
        var it = kept.iterate(c.io, try upload.keptBuffer(c));
        // A log that cannot be read counts what was read; a cancel is passed on, not taken for
        // the log's end.
        while (it.next() catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => null,
        }) |l| {
            if (l.step < 1 or l.step > job.steps.len) continue;
            if (it.textIs(native_reused_note) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => false,
            }) replayed += 1;
        }
        if (replayed > 0) if (c.gate) |gate| gate.replayed();
        if (c.metrics) |m| m.cached(job.steps.len, replayed);
        try c.err.print(
            "job {d}: {d} of {d} steps replayed from the cache\n",
            .{ job.check_run_id, replayed, job.steps.len },
        );
    }
}

test "a job's steps replayed from the cache are counted, and none of a runner that caches none" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var console: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var log: sink.LogSink = .{ .collect = .{ .arena = arena, .io = std.testing.io, .inner = &console } };
    try log.append(7, 1, .stdout, "hi");
    try log.append(7, 2, .stdout, native_reused_note);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var c = testRunner(arena, &log, &out.writer, &cfg);
    var counts: metrics.Metrics = .{ .io = std.testing.io, .runners = 1 };
    c.metrics = &counts;
    const step: job_mod.Step = .{ .id = "i", .name = "s", .condition = "success()", .action = .{ .script = .{ .script = .{ .lit = "true" }, .shell = null, .working_directory = null } } };
    const job: job_mod.Job = .{ .plan_id = "p", .job_id = "j", .job_token = "t", .check_run_id = 7, .secrets = &.{}, .steps = &.{ step, step, step } };
    try reportCache(c, job, &log);
    cfg.step_cache = false;
    try reportCache(c, job, &log);
    var buf: [16 * 1024]u8 = undefined;
    const text = try counts.textForTest(&buf);
    try metrics.expectLine(text, "zig_runner_step_cache_steps_total 3");
    try metrics.expectLine(text, "zig_runner_step_cache_replayed_total 1");
}

/// The steps as completejob reports them, for the live view's last update.
fn liveFinals(arena: std.mem.Allocator, shown: []const upload.Shown) ![]const Live.Final {
    const finals = try arena.alloc(Live.Final, shown.len);
    for (shown, finals) |sh, *f| f.* = .{
        .id = sh.id,
        .number = sh.number,
        .name = sh.name,
        .conclusion = upload.liveConclusion(sh.conclusion),
        .started_ms = sh.started_ms,
        .completed_ms = sh.completed_ms,
    };
    return finals;
}

/// completejob with the step results and annotations, and once more without them if GitHub refuses:
/// a held job blocks the run for minutes, so it is always finished. Returns the failed Cycle when
/// even that did not succeed.
fn completeJobWithRetry(
    c: Runner,
    jr: runservice.JobRequest,
    job: job_mod.Job,
    conclusion: runservice.Conclusion,
    shown: []const upload.Shown,
    result: job_steps.Result,
    /// The job's secrets and masks, which annotations are redacted with.
    secrets: []const []const u8,
) !?Cycle {
    const step_json = try upload.stepResultsJson(c.arena, shown);
    const annotations_json = try upload.annotationsJson(c.arena, shown, result.annotations, secrets);
    var done = completeJob(
        c,
        jr,
        job,
        conclusion,
        step_json,
        result.outputs,
        annotations_json,
        result.environment_url,
    ) catch |e|
        return try fail(c, "completejob", e);
    if (done.status.class() != .success) {
        try logfmt.line(c.err, .warn, "completejob_failed", "http={d} body={f} retry=without_annotations", .{
            @backingInt(done.status), logfmt.q(done.body[0..@min(done.body.len, 200)]),
        });
        done = completeJob(
            c,
            jr,
            job,
            conclusion,
            "[]",
            result.outputs,
            "[]",
            result.environment_url,
        ) catch |e|
            return try fail(c, "completejob", e);
        if (done.status.class() != .success) return try failBody(c, "completejob", done);
    }
    return null;
}

/// completejob, tried again (after 2, 5 and 10 s) when the request fails or GitHub answers 5xx:
/// a job not completed stays held, and once its hold runs out GitHub fails it ("lost
/// communication") whatever its steps did. The hold is still being renewed meanwhile.
fn completeJob(
    c: Runner,
    jr: runservice.JobRequest,
    job: job_mod.Job,
    conclusion: runservice.Conclusion,
    step_json: []const u8,
    outputs: []const job_mod.EnvVar,
    annotations_json: []const u8,
    environment_url: ?[]const u8,
) !broker.Response {
    const delays = [_]i64{ 2, 5, 10 };
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        const r = runservice.complete(
            c.arena,
            c.io,
            jr,
            job.job_token,
            job.plan_id,
            job.job_id,
            conclusion,
            step_json,
            outputs,
            annotations_json,
            environment_url,
        );
        // Cancelled: not tried again, nor reported as a retry.
        const retry = if (r) |resp| retryable(resp) else |e| e != error.Canceled;
        if (!retry or attempt == delays.len) return r;
        const asked: i64 = if (r) |resp| resp.wait_ms else |_| 0;
        const wait_ms = ratelimit.wait(c.io, delays[attempt] * std.time.ms_per_s, asked);
        // The wait itself (it can be longer than the table's: `Retry-After`), rounded up. Not cut
        // short by a stop: a job not completed stays held, and a job's cancel ends this sleep.
        const wait_s = @divFloor(wait_ms + std.time.ms_per_s - 1, std.time.ms_per_s);
        if (r) |resp| {
            try logfmt.line(c.err, .warn, "completejob_retry", "http={d} wait_s={d}", .{
                @backingInt(resp.status), wait_s,
            });
        } else |e| try logfmt.line(c.err, .warn, "completejob_retry", "err={t} wait_s={d}", .{ e, wait_s });
        try c.io.sleep(.fromMilliseconds(wait_ms), .awake);
    }
}

/// Renews the runner's hold on its job every 60 s while the job runs, as GitHub's runner does
/// (`renewjob`). Without it GitHub fails the job 10 minutes after it was acquired ("The self-hosted
/// runner lost communication with the server"), even while its steps still run (SPEC §3). Like
/// completejob it takes the job's own token; the runner's gets 401. Runs next to the job, so it
/// has memory of its own and reports through the runner's shared (locked) sink, not the job's log.
const Renewer = struct {
    fn init(
        c: Runner,
        job: job_mod.Job,
        jr: runservice.JobRequest,
        cancel: *job_steps.Cancel,
    ) Renewer {
        return .{
            .c = c,
            .token = job.job_token,
            .jr = jr,
            .plan_id = job.plan_id,
            .job_id = job.job_id,
            .log_job = job.check_run_id,
            .cancel = cancel,
        };
    }

    c: Runner,
    token: []const u8,
    jr: runservice.JobRequest,
    plan_id: []const u8,
    job_id: []const u8,
    log_job: u64,
    /// Set when GitHub no longer has the job (404): it ended it, so nothing of it runs on.
    cancel: *job_steps.Cancel,
    stop: std.atomic.Value(bool) = .init(false),

    const interval_secs = 60;

    fn run(r: *Renewer) void {
        var reported = false;
        while (true) {
            // In short steps: the job's end waits for this to see `stop`.
            var waited: u32 = 0;
            while (waited < interval_secs * 20 and !r.stop.load(.acquire)) : (waited += 1) {
                r.c.io.sleep(.fromMilliseconds(50), .awake) catch return;
            }
            if (r.stop.load(.acquire)) return;
            var call: std.heap.ArenaAllocator = .init(r.c.gpa);
            defer call.deinit();
            const arena = call.allocator();
            const resp = runservice.renew(
                arena,
                r.c.io,
                r.jr,
                r.token,
                r.plan_id,
                r.job_id,
            ) catch |e| {
                // Cut short at the job's end (see handleJob): nothing failed.
                if (e == error.Canceled or r.stop.load(.acquire)) return;
                r.say(arena, "renewjob failed: {s}", .{@errorName(e)});
                continue;
            };
            if (resp.status == .not_found) {
                // Seen when a cancelled job's grace period ran out: GitHub closed the job itself.
                r.say(arena, "GitHub no longer has the job (renewjob: HTTP 404); stopping it", .{});
                r.cancel.requestBecause(job_steps.deadlineNow(r.c.io), .job_lost);
                return;
            }
            if (resp.status.class() != .success) {
                r.say(
                    arena,
                    "renewjob failed: HTTP {d}: {s}",
                    .{ @backingInt(resp.status), resp.body[0..@min(resp.body.len, 200)] },
                );
            } else if (!reported) {
                reported = true;
                r.say(
                    arena,
                    "job hold renewed (locked until {s})",
                    .{(jsonString(arena, resp.body, "lockedUntil") catch null) orelse "?"},
                );
            }
        }
    }

    fn say(r: *Renewer, arena: Allocator, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(arena, "job {d}: " ++ fmt, .{r.log_job} ++ args) catch
            return;
        r.c.log.say(text) catch {};
    }
};

/// Listens on the runner's session while its job runs, as GitHub's runner does, for a
/// `JobCancellation` message: `{"jobId": ..., "timeout": "0.00:05:00.0000"}`, sent when the run is
/// cancelled and when the job reaches its `timeout-minutes` (GitHub enforces that limit itself; the
/// job definition does not carry it). The timeout is the grace period for what still runs after the
/// cancel (`if: always()` steps, post scripts); past it, the job's queries are ended too.
pub const CancelWatch = struct {
    fn init(c: Runner, session: Listening, job: job_mod.Job, cancel: *job_steps.Cancel) CancelWatch {
        return .{
            .c = c,
            .session = session,
            .job_id = job.job_id,
            .log_job = job.check_run_id,
            .cancel = cancel,
        };
    }

    c: Runner,
    session: Listening,
    job_id: []const u8,
    log_job: u64,
    cancel: *job_steps.Cancel,
    stop: std.atomic.Value(bool) = .init(false),

    fn run(w: *CancelWatch) void {
        var state: std.heap.ArenaAllocator = .init(w.c.gpa);
        defer state.deinit();
        var token = w.session.token;
        var token_at = w.session.token_at;
        while (!w.stop.load(.acquire)) {
            var call: std.heap.ArenaAllocator = .init(w.c.gpa);
            defer call.deinit();
            var cc = w.c;
            cc.arena = call.allocator();
            const now = std.Io.Clock.awake.now(cc.io).toSeconds();
            if (now - token_at > token_refresh_secs) {
                var status: std.http.Status = .ok;
                // Cancelled at the job's end mid-refresh: the poll below would not be, and the
                // job's end waited for it (`poll_timeout`). As the poll's, the cancel can come back
                // as another error, so the stop is checked as well.
                if (mintToken(cc, w.session.creds, &status)) |t| {
                    token = state.allocator().dupe(u8, t) catch token;
                    token_at = now;
                } else |e| if (e == error.Canceled or w.stop.load(.acquire)) return;
            }
            // Stopped at the job's end by cancelling this poll, which the HTTP client can report as
            // an error other than Canceled. Without the `stop` check the watch then slept 5 s that
            // nothing interrupted, and the job's end waited it out: 5.1 s between every two jobs.
            // A long poll, so a request's usual deadline would end every one (`poll_timeout`).
            const m = broker.request(cc.arena, cc.io, .GET, w.session.url, null, .{
                .token = token,
                .deadline = poll_timeout,
                .resend = .once_more,
            }) catch |e| {
                if (e == error.Canceled or w.stop.load(.acquire)) return;
                cc.io.sleep(.fromSeconds(5), .awake) catch return;
                continue;
            };
            if (w.stop.load(.acquire)) return;
            if (m.status.class() != .success or m.body.len == 0) {
                if (m.status != .accepted and m.status.class() != .success)
                    cc.io.sleep(.fromSeconds(5), .awake) catch return;
                continue;
            }
            // A message this cannot read for want of memory is lost either way: the poll took it.
            const mtype = (jsonString(cc.arena, m.body, "messageType") catch continue) orelse "";
            if (!std.mem.eql(u8, mtype, "JobCancellation")) continue;
            const inner = (jsonString(cc.arena, m.body, "body") catch continue) orelse continue;
            const id = (jsonString(cc.arena, inner, "jobId") catch continue) orelse continue;
            if (!std.mem.eql(u8, id, w.job_id)) continue;
            const grace_ms = timeSpanMs((jsonString(cc.arena, inner, "timeout") catch null) orelse "") orelse
                default_grace_ms;
            const limit_ms = cancelLimitMs(grace_ms);
            w.cancel.request(job_steps.deadlineNow(cc.io) + limit_ms);
            const text = std.fmt.allocPrint(
                cc.arena,
                "job {d}: cancelled by GitHub; stopping the running step ({d} s for what still " ++
                    "runs)",
                .{ w.log_job, @divTrunc(limit_ms, 1000) },
            ) catch return;
            w.c.log.say(text) catch {};
            // On, as GitHub's runner hears each one (`JobDispatcher.Cancel`). A second cancel can
            // bring the limit forward, which `Cancel.request` keeps. It cannot put it back, which
            // GitHub's `CancelAfter` would: the ladder's promise is that it never grows.
        }
    }

    /// What of GitHub's `timeout` this runner uses, as its `WorkerDispatcher.Cancel` does
    /// (`JobDispatcher.cs`, 1280-1285): at least 60 s, so a small one still gets a full ladder,
    /// less 15 s, in which the job's end reports before GitHub closes the job.
    pub fn cancelLimitMs(grace_ms: i64) i64 {
        return @max(grace_ms, 60 * std.time.ms_per_s) - 15 * std.time.ms_per_s;
    }

    /// GitHub's default `cancel-timeout-minutes`.
    pub const default_grace_ms = 5 * 60 * 1000;
};

/// Cancels the job once the runner has been asked to stop (SIGTERM from systemd, Docker or a
/// deploy) and the job has had `Config.stop_grace_secs` to finish on its own. Before, a stop
/// waited for a running job however long it took: a stuck one held `systemctl stop` until the
/// unit's `TimeoutStopSec`, and the engine ran its step all that time (#127). The cancel is
/// GitHub's: the running step is stopped, `if: always()` steps and post scripts get
/// `stop_cancel_ms`, and the job is reported cancelled.
pub const StopDeadline = struct {
    c: Runner,
    cancel: *job_steps.Cancel,
    log_job: u64,
    stop: std.atomic.Value(bool) = .init(false),

    pub fn run(s: *StopDeadline) void {
        // In short steps, as `waitForStop` does: the job's end waits for this to see `stop`.
        while (!stopRequested()) {
            if (s.stop.load(.acquire)) return;
            s.c.io.sleep(.fromMilliseconds(200), .awake) catch return;
        }
        const grace_ms = @as(i64, s.c.cfg.stop_grace_secs) * std.time.ms_per_s;
        const stopping_at = std.Io.Clock.awake.now(s.c.io).toMilliseconds();
        while (std.Io.Clock.awake.now(s.c.io).toMilliseconds() - stopping_at < grace_ms) {
            if (s.stop.load(.acquire)) return;
            s.c.io.sleep(.fromMilliseconds(200), .awake) catch return;
        }
        if (s.stop.load(.acquire)) return;
        s.cancel.requestBecause(
            job_steps.deadlineNow(s.c.io) + stop_cancel_ms,
            .runner_stopping,
        );
        sayUnallocated(
            s.c,
            "job {d}: the runner is stopping and the job did not finish within {d} s; " ++
                "cancelling it ({d} s for what still runs)",
            .{ s.log_job, s.c.cfg.stop_grace_secs, @divTrunc(stop_cancel_ms, 1000) },
        );
    }
};

/// What a job cancelled by the runner's stop still gets for `if: always()` steps and post scripts,
/// before whatever runs is stopped too: GitHub gives a cancelled job 5 minutes
/// (`CancelWatch.default_grace_ms`), but a stop is bounded by the unit's `TimeoutStopSec`.
const stop_cancel_ms = 60 * std.time.ms_per_s;

/// A .NET TimeSpan as GitHub writes one (`[d.]hh:mm:ss[.fffffff]`) in milliseconds; null when it
/// is not one.
pub fn timeSpanMs(text: []const u8) ?i64 {
    var rest = text;
    var days: i64 = 0;
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    if (std.mem.lastIndexOfScalar(u8, rest[0..colon], '.')) |dot| {
        days = std.fmt.parseInt(i64, rest[0..dot], 10) catch return null;
        rest = rest[dot + 1 ..];
    }
    var parts = std.mem.splitScalar(u8, rest, ':');
    const h = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const m = std.fmt.parseInt(i64, parts.next() orelse return null, 10) catch return null;
    const sec = std.fmt.parseFloat(f64, parts.next() orelse return null) catch return null;
    if (parts.next() != null) return null;
    // Out of range is not a time span, and would overflow (or, for `inf`, panic in the conversion).
    if (days < 0 or days > 1_000_000 or h < 0 or h >= 24 or m < 0 or m >= 60) return null;
    if (!(sec >= 0 and sec < 60)) return null;
    return ((days * 24 + h) * 60 + m) * 60_000 + @as(i64, @intFromFloat(sec * 1000));
}

/// A runner whose jobs spool into `sd`, for the spool tests.
fn spoolTestRunner(
    arena: Allocator,
    cfg: *Config,
    log: *sink.LogSink,
    err: *std.Io.Writer,
    sd: ?*const SpoolDir,
) Runner {
    var c = testRunner(arena, log, err, cfg);
    c.spool_dir = sd;
    return c;
}

const spool_test_job: job_mod.Job = .{
    .plan_id = "p",
    .job_id = "j",
    .job_token = "t",
    .check_run_id = 7,
    .secrets = &.{},
    .steps = &.{},
};

/// The permission bits of `sub_path` in `dir`, the link itself if it is one.
fn modeOf(dir: std.Io.Dir, sub_path: []const u8) !std.posix.mode_t {
    const st = try dir.statFile(std.testing.io, sub_path, .{ .follow_symlinks = false });
    return st.permissions.toMode() & 0o777;
}

test "the job's log is spooled, and the spool file goes when the job ends" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var inner: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };

    // The runner's directory is its own: made under the configured one, closed to everyone else.
    const sd = try SpoolDir.open(arena, io, base);
    defer sd.close(io);
    const own = try std.fmt.allocPrint(arena, "zig-runner-{d}", .{std.os.linux.geteuid()});
    try std.testing.expect(std.mem.endsWith(u8, sd.path, own));
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), try modeOf(tmp.dir, own));
    const c = spoolTestRunner(arena, &cfg, &inner, &err, &sd);

    // Opening the spool points the collector at it; handleJob has nothing to remember.
    var collect: sink.LogSink = .{ .collect = .{ .arena = arena, .io = io, .inner = &inner } };
    const spool = try openSpool(c, spool_test_job, &collect);
    try std.testing.expect(spool != null);
    try std.testing.expect(collect.collect.spool == &spool.?.spool);
    try std.testing.expectEqualStrings("zig-runner-job-7.log", spool.?.name);
    // Readable by the runner's user alone.
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), try modeOf(sd.dir, spool.?.name));

    // A logged line is on disk, not in memory, and comes back from the file.
    try collect.append(7, 1, .stdout, "spooled");
    try std.testing.expectEqual(@as(usize, 0), collect.collect.lines.items.len);
    const back = collect.collect.collected(arena);
    try std.testing.expectEqual(@as(usize, 1), back.len);
    try std.testing.expectEqualStrings("spooled", back[0].text);

    // Closing deletes the file: a finished job leaves nothing in the spool directory.
    spool.?.close(io);
    try std.testing.expectError(
        error.FileNotFound,
        sd.dir.statFile(io, "zig-runner-job-7.log", .{ .follow_symlinks = false }),
    );

    // No spool directory: no spool, nothing said.
    const none = spoolTestRunner(arena, &cfg, &inner, &err, null);
    try std.testing.expect((try openSpool(none, spool_test_job, &collect)) == null);
    try std.testing.expectEqual(@as(usize, 0), err.buffered().len);

    // The same directory again, as the next start finds it: still the runner's, so used.
    const again = try SpoolDir.open(arena, io, base);
    again.close(io);
}

test "a link planted at the spool's name is not written through (#106)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var inner: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const sd = try SpoolDir.open(arena, io, base);
    defer sd.close(io);
    const c = spoolTestRunner(arena, &cfg, &inner, &err, &sd);

    // A file the link points at, and a link where the job's spool will be made.
    try tmp.dir.writeFile(io, .{ .sub_path = "victim", .data = "keep" });
    try sd.dir.symLink(io, "../victim", "zig-runner-job-7.log", .{});

    // Refused, said once, and the job carries on with its log in memory.
    var collect: sink.LogSink = .{ .collect = .{ .arena = arena, .io = io, .inner = &inner } };
    try std.testing.expect((try openSpool(c, spool_test_job, &collect)) == null);
    try std.testing.expect(collect.collect.spool == null);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "kind=log_spool_unusable job=") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "PathAlreadyExists") != null);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "log=memory") != null);
    try collect.append(7, 1, .stdout, "in memory");
    try std.testing.expectEqual(@as(usize, 1), collect.collect.lines.items.len);

    // What the link points at is as it was: not truncated, not written to.
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("keep", try tmp.dir.readFile(io, "victim", &buf));
}

test "a spool directory that is a link, or open to others, is refused (#106)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const own = try std.fmt.allocPrint(arena, "zig-runner-{d}", .{std.os.linux.geteuid()});

    // A link to a directory that would pass every other check: not followed.
    try tmp.dir.createDir(io, "elsewhere", .fromMode(0o700));
    try tmp.dir.symLink(io, "elsewhere", own, .{});
    try std.testing.expectError(error.NotDir, SpoolDir.open(arena, io, base));
    try tmp.dir.deleteFile(io, own);

    // A directory others can read or write in: not private, so not used.
    try tmp.dir.createDir(io, own, .fromMode(0o700));
    try tmp.dir.setFilePermissions(io, own, .fromMode(0o755), .{});
    try std.testing.expectError(error.SpoolDirNotPrivate, SpoolDir.open(arena, io, base));
}

test "timeSpanMs reads GitHub's cancel timeout" {
    try std.testing.expectEqual(@as(?i64, 300_000), timeSpanMs("0.00:05:00.0000"));
    try std.testing.expectEqual(@as(?i64, 90_500), timeSpanMs("00:01:30.5"));
    try std.testing.expectEqual(@as(?i64, 86_400_000 + 60_000), timeSpanMs("1.00:01:00"));
    try std.testing.expectEqual(@as(?i64, null), timeSpanMs("soon"));
    try std.testing.expectEqual(@as(?i64, null), timeSpanMs("00:00:inf"));
    try std.testing.expectEqual(@as(?i64, null), timeSpanMs("9223372036854775807.00:00:00"));
}

test "a job's cancel watch stops at once when the job ends, mid-poll" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // Connections complete in the listener's backlog and are never answered, so the watch is in
    // the middle of its poll when the job ends, as it always is.
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(
        arena,
        "http://127.0.0.1:{d}/message",
        .{listener.socket.address.getPort()},
    );

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c: Runner = .{
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = io,
        .environ = undefined,
        .cfg = &cfg,
        .log = &log,
        .err = &err,
        .secrets = &.{},
        .name = "t",
    };
    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
    };
    var cancel: job_steps.Cancel = .{};
    // No token refresh is due, so the credentials are never read.
    var watcher = CancelWatch.init(c, .{
        .creds = undefined,
        .token = "token",
        .token_at = std.Io.Clock.awake.now(io).toSeconds(),
        .url = url,
    }, job, &cancel);
    var watching = try io.concurrent(CancelWatch.run, .{&watcher});
    try io.sleep(.fromMilliseconds(200), .awake);

    // As handleJob ends it: stop, then cancel the poll.
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    watcher.stop.store(true, .release);
    watching.cancel(io);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    // Ended by the cancel, not the long poll's own end (`poll_timeout`, 50 s and more): the bound
    // sits halfway, far past what a slow machine adds to a cancel.
    try std.testing.expect(took < @divTrunc(poll_timeout.toMilliseconds(), 2));
    try std.testing.expect(!cancel.requested.load(.acquire));
}

test "a job's cancel watch stops at once when the job ends mid token refresh" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // The token endpoint and the poll are both never answered, so the watch is in the middle of
    // its token refresh when the job ends.
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/message", .{port});
    const token_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}/token", .{port});

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c: Runner = .{
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = io,
        .environ = undefined,
        .cfg = &cfg,
        .log = &log,
        .err = &err,
        .secrets = &.{},
        .name = "t",
    };
    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
    };
    var cancel: job_steps.Cancel = .{};
    // A token made long ago: the refresh is due at once.
    var watcher = CancelWatch.init(c, .{
        .creds = .{
            .client_id = "cid",
            .authorization_url = token_url,
            .key = try auth.testKey(arena),
        },
        .token = "token",
        .token_at = std.Io.Clock.awake.now(io).toSeconds() - token_refresh_secs - 1,
        .url = url,
    }, job, &cancel);
    var watching = try io.concurrent(CancelWatch.run, .{&watcher});
    // The refresh's request has connected, and is never answered: the watch waits in it.
    const refreshing = try listener.accept(io);
    defer refreshing.close(io);

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    watcher.stop.store(true, .release);
    watching.cancel(io);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    // Ended by the cancel, not by the poll that followed the refresh (`poll_timeout`).
    try std.testing.expect(took < @divTrunc(poll_timeout.toMilliseconds(), 2));
    try std.testing.expect(!cancel.requested.load(.acquire));
}

test "a second cancel from GitHub shortens the job's limit, and a later longer one does not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(
        arena,
        "http://127.0.0.1:{d}/message",
        .{listener.socket.address.getPort()},
    );

    const Session = struct {
        /// Answers one poll for each of `limits`, then leaves the next unanswered.
        fn serve(l: *std.Io.net.Server, limits: []const []const u8) void {
            for (limits) |limit| answer(l, limit) catch return;
        }

        fn answer(l: *std.Io.net.Server, limit: []const u8) !void {
            const server_io = std.testing.io;
            const conn = try l.accept(server_io);
            defer conn.close(server_io);
            var in_buf: [4096]u8 = undefined;
            var reader = conn.reader(server_io, &in_buf);
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (line.len <= 2) break;
            }
            var body_buf: [256]u8 = undefined;
            const body = try std.fmt.bufPrint(
                &body_buf,
                "{{\"messageType\":\"JobCancellation\",\"body\":" ++
                    "\"{{\\\"jobId\\\":\\\"j\\\",\\\"timeout\\\":\\\"{s}\\\"}}\"}}",
                .{limit},
            );
            var out_buf: [512]u8 = undefined;
            var writer = conn.writer(server_io, &out_buf);
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n" ++
                "Connection: close\r\n\r\n{s}", .{ body.len, body });
            try writer.interface.flush();
        }
    };
    var server = try io.concurrent(Session.serve, .{
        &listener,
        &[_][]const u8{ "0.00:05:00", "0.00:00:30", "0.00:05:00" },
    });
    defer server.cancel(io);

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c: Runner = .{
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = io,
        .environ = undefined,
        .cfg = &cfg,
        .log = &log,
        .err = &err,
        .secrets = &.{},
        .name = "t",
    };
    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
    };
    var cancel: job_steps.Cancel = .{};
    var watcher = CancelWatch.init(c, .{
        .creds = undefined,
        .token = "token",
        .token_at = std.Io.Clock.awake.now(io).toSeconds(),
        .url = url,
    }, job, &cancel);
    const before = job_steps.deadlineNow(io);
    var watching = try io.concurrent(CancelWatch.run, .{&watcher});
    defer {
        watcher.stop.store(true, .release);
        watching.cancel(io);
    }
    // Five seconds at the most: the check below then fails, and the test ends.
    for (0..500) |_| {
        if (cancel.hard_deadline_ms.load(.acquire) != 0 and
            cancel.hard_deadline_ms.load(.acquire) < before + 100_000) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    // Time for the third, longer one to do its harm, had it any.
    try io.sleep(.fromMilliseconds(200), .awake);
    const hard = cancel.hard_deadline_ms.load(.acquire);
    // The smallest limit GitHub's runner keeps: 60 s, less its 15.
    try std.testing.expect(hard >= before + 45_000);
    try std.testing.expect(hard <= before + 55_000);
}

test "a job with no room waits kept, starts when a reservation drops, and a cancel ends the wait (#361)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    // 4.3 GB available: room for one 2.6 GB job above the 1.5 GB floor, not two.
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 4403200 kB\n" });
    var slots: [3]admission.Admission.Slot = undefined;
    // A job not seen yet asks for 2.6 GB, razorbill's `zig build test`.
    var memory: admission.Admission = .init(io, .{ .native_per_job_mb = 2600 }, &slots);
    memory.paths = .{
        .meminfo = try std.fs.path.join(arena, &.{ dir, "meminfo" }),
        .pressure = "/nonexistent",
    };
    // A minute: far beyond the test, so that only a change or a cancel can end the wait.
    memory.recheck = .fromSeconds(60);
    const heavy = admission.jobKey("o/r", "o/r/.github/workflows/w.yml", "zig");
    var gates: [3]admission.Gate = undefined;
    for (&gates, 0..) |*g, i| g.* = .{ .pool = &memory, .slot = i };

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    // As in the runner: one console, locked (as main.zig locks it), shared by the jobs, and a
    // collector of its own for each job. One collector for both waiters raced (#361's test under
    // ThreadSanitizer: 19 reports on its sequence numbers and redaction buffer).
    var console_lock: sink.StdoutSink.Lock = .{ .io = io };
    var stdout_log: sink.LogSink = .{ .stdout = .{ .writer = &out, .lock = &console_lock } };
    var log_a: sink.LogSink = .{ .collect = .{ .arena = arena, .io = io, .inner = &stdout_log } };
    var log_b: sink.LogSink = .{ .collect = .{ .arena = arena, .io = io, .inner = &stdout_log } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c = testRunner(arena, &stdout_log, &err, &cfg);
    const job: job_mod.Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 7,
        .secrets = &.{},
        .steps = &.{},
    };

    // One heavy job runs; two more are handed out and named.
    for (&gates) |*g| {
        g.leave(true);
        g.assigned(heavy);
    }
    try std.testing.expect(gates[0].start() == .started);

    const Wait = struct {
        done: std.atomic.Value(bool) = .init(false),

        fn run(w: *@This(), cc: Runner, g: *admission.Gate, l: *sink.LogSink, j: job_mod.Job, cn: *job_steps.Cancel) anyerror!void {
            defer w.done.store(true, .release);
            try awaitRoom(cc, g, l, j, cn);
        }
    };
    var cancel_a: job_steps.Cancel = .{};
    var cancel_b: job_steps.Cancel = .{};
    var wait_a: Wait = .{};
    var wait_b: Wait = .{};
    var waiting_a = try io.concurrent(Wait.run, .{ &wait_a, c, &gates[1], &log_a, job, &cancel_a });
    var waiting_b = try io.concurrent(Wait.run, .{ &wait_b, c, &gates[2], &log_b, job, &cancel_b });
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    // No room: both wait, and neither has started.
    try std.testing.expect(!wait_a.done.load(.acquire) and !wait_b.done.load(.acquire));
    try std.testing.expect(slots[1].waiting and slots[2].waiting);

    // The second is cancelled (GitHub's cancel, or the job's timeout): it stops waiting at once.
    cancel_b.request(0);
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    try std.testing.expect(wait_b.done.load(.acquire));
    try std.testing.expect(!wait_a.done.load(.acquire));
    try waiting_b.await(io);
    try std.testing.expect(!slots[2].waiting);

    // The first job running ends, and the cancelled one, which runs what survives a cancel,
    // with it. The job still waiting looks again at once, not a minute later.
    _ = gates[2].ended();
    io.sleep(.fromMilliseconds(100), .awake) catch {};
    try std.testing.expect(!wait_a.done.load(.acquire));
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    _ = gates[0].ended();
    io.sleep(.fromMilliseconds(300), .awake) catch {};
    const started_in = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
    try std.testing.expect(wait_a.done.load(.acquire));
    try std.testing.expect(started_in < 10 * std.time.ms_per_s);
    try waiting_a.await(io);
    try std.testing.expect(!slots[1].waiting);
}

test "a stop cancels a running job once its grace has passed, and not a job that ended first" {
    const io = std.testing.io;
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .stop_grace_secs = 0 };
    const c: Runner = .{
        .arena = undefined,
        .gpa = std.testing.allocator,
        .io = io,
        .environ = undefined,
        .cfg = &cfg,
        .log = &log,
        .err = undefined,
        .secrets = &.{},
        .name = "t",
    };
    stop_signals.store(1, .release);
    defer stop_signals.store(0, .release);

    // Past its grace: cancelled, with a minute for what still runs.
    var cancel: job_steps.Cancel = .{};
    var deadline: StopDeadline = .{ .c = c, .cancel = &cancel, .log_job = 7 };
    const before = job_steps.deadlineNow(io);
    var running = try io.concurrent(StopDeadline.run, .{&deadline});
    running.await(io);
    try std.testing.expect(cancel.requested.load(.acquire));
    const hard = cancel.hard_deadline_ms.load(.acquire);
    try std.testing.expect(hard >= before + stop_cancel_ms);
    try std.testing.expect(hard <= job_steps.deadlineNow(io) + stop_cancel_ms);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "job 7: the runner is stopping") !=
        null);

    // A job that ends within its grace is left alone, and its end is not kept waiting.
    cfg.stop_grace_secs = 60;
    var left: job_steps.Cancel = .{};
    var ending: StopDeadline = .{ .c = c, .cancel = &left, .log_job = 8 };
    var waiting = try io.concurrent(StopDeadline.run, .{&ending});
    try io.sleep(.fromMilliseconds(300), .awake);
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    // As handleJob ends it.
    ending.stop.store(true, .release);
    waiting.cancel(io);
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - started < 30_000);
    try std.testing.expect(!left.requested.load(.acquire));
}

/// GitHub's run service with one job to hand out, for `handleJob` as a whole: `job` for acquirejob
/// and `{}` for all else, each path counted, until cancelled.
const FakeRunService = struct {
    listener: std.Io.net.Server,
    job: []const u8,
    completed: std.atomic.Value(u32) = .init(0),

    fn serve(f: *FakeRunService) void {
        while (true) {
            const conn = f.listener.accept(std.testing.io) catch return;
            defer conn.close(std.testing.io);
            f.answer(conn) catch continue;
        }
    }

    fn answer(f: *FakeRunService, conn: std.Io.net.Stream) !void {
        var in: [4096]u8 = undefined;
        var out: [4096]u8 = undefined;
        var r = conn.reader(std.testing.io, &in);
        var w = conn.writer(std.testing.io, &out);
        var http = std.http.Server.init(&r.interface, &w.interface);
        var req = try http.receiveHead();
        const acquiring = std.mem.indexOf(u8, req.head.target, "acquirejob") != null;
        if (std.mem.indexOf(u8, req.head.target, "completejob") != null) _ = f.completed.fetchAdd(1, .acq_rel);
        try req.respond(if (acquiring) f.job else "{}", .{ .keep_alive = false });
    }
};

test "a job of GitHub's is counted once, by its result, and the runner is free after it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var fake: FakeRunService = .{
        .listener = try addr.listen(io, .{}),
        .job =
        \\{"plan":{"planId":"p"},"jobId":"j","jobDisplayName":"build","steps":[],
        \\ "resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]}}
        ,
    };
    defer fake.listener.deinit(io);
    var serving = try io.concurrent(FakeRunService.serve, .{&fake});
    defer serving.cancel(io);
    const url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{fake.listener.socket.address.getPort()});

    var out: std.Io.Writer.Allocating = .init(arena);
    var lock: sink.StdoutSink.Lock = .{ .io = io };
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer, .lock = &lock } };
    var err: std.Io.Writer.Allocating = .init(arena);
    // It trusts no ref: the job fails in Set up job, with no sandbox needed.
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .log_spool_dir = "" };
    var c = testRunner(arena, &log, &err.writer, &cfg);
    var counts: metrics.Metrics = .{ .io = io, .runners = 1 };
    c.metrics = &counts;
    const cycle = try handleJob(c, .{
        .creds = undefined,
        .token = "token",
        .token_at = std.Io.Clock.awake.now(io).toSeconds(),
        .url = try std.fmt.allocPrint(arena, "{s}/message", .{url}),
    }, try std.fmt.allocPrint(arena, "{{\"runner_request_id\":\"5\",\"run_service_url\":\"{s}\",\"billing_owner_id\":\"b\"}}", .{url}));
    try std.testing.expect(cycle == .job and !cycle.job);
    try std.testing.expectEqual(@as(u32, 1), fake.completed.load(.acquire));
    var buf: [16 * 1024]u8 = undefined;
    const text = try counts.textForTest(&buf);
    try metrics.expectLine(text, "zig_runner_jobs_total{result=\"failure\"} 1");
    try metrics.expectLine(text, "zig_runner_jobs_total{result=\"runner_error\"} 0");
    try metrics.expectLine(text, "zig_runner_job_wait_seconds_count 1");
    try metrics.expectLine(text, "zig_runner_job_duration_seconds_count 1");
    try metrics.expectLine(text, "zig_runner_runners{state=\"busy\"} 0");
    try metrics.expectLine(text, "zig_runner_jobs_waiting 0");
}

test "acquirejob is tried again after a 5xx or a failed connection, not after a 4xx" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("../testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;

    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const retry_ms = [_]i64{ 1, 1 };

    // 503 on every attempt: tried three times, and the last answer is returned.
    {
        var out_buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buf);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
        const c = testRunner(arena, &log, &err, &cfg);
        const jr: runservice.JobRequest = .{
            .runner_request_id = "r",
            .run_service_url = try arena.dupe(
                u8,
                server.url(&url_buf, "127.0.0.1", "/unavailable"),
            ),
        };
        const r = try acquire(c, jr, "token", &retry_ms);
        try std.testing.expectEqual(std.http.Status.service_unavailable, r.status);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out.buffered(), "HTTP 503"));
    }
    // 404 is an answer, not a failure: returned at once.
    {
        var out_buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buf);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
        const c = testRunner(arena, &log, &err, &cfg);
        const jr: runservice.JobRequest = .{
            .runner_request_id = "r",
            .run_service_url = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "/nowhere")),
        };
        const r = try acquire(c, jr, "token", &retry_ms);
        try std.testing.expectEqual(std.http.Status.not_found, r.status);
        const retries = std.mem.count(u8, out.buffered(), "trying again");
        try std.testing.expectEqual(@as(usize, 0), retries);
    }
    // Nothing listening: tried three times, then the error.
    {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        var closed = try addr.listen(io, .{ .reuse_address = true });
        const port = closed.socket.address.getPort();
        closed.deinit(io);

        var out_buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buf);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
        const c = testRunner(arena, &log, &err, &cfg);
        const jr: runservice.JobRequest = .{
            .runner_request_id = "r",
            .run_service_url = try std.fmt.allocPrint(arena, "http://127.0.0.1:{d}", .{port}),
        };
        if (acquire(c, jr, "token", &retry_ms)) |_| return error.TestUnexpectedResult else |_| {}
        const retries = std.mem.count(u8, out.buffered(), "trying again");
        try std.testing.expectEqual(@as(usize, 2), retries);
    }
}

/// Raises the stop signal once `accepted` connections have reached `server` (or at once, with 0).
fn raiseStopAfter(io: std.Io, server: *const @import("../testing/github_testserver.zig").Server, accepted: u32) void {
    while (server.accepts.load(.acquire) < accepted) io.sleep(.fromMilliseconds(5), .awake) catch return;
    io.sleep(.fromMilliseconds(50), .awake) catch return;
    stop_signals.store(1, .release);
}

test "a stop ends a long wait: the stop path is taken, not the timer" {
    const io = std.testing.io;
    var server: @import("../testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    stop_signals.store(0, .release);
    defer stop_signals.store(0, .release);
    var raiser = try io.concurrent(raiseStopAfter, .{ io, &server, 0 });
    defer raiser.cancel(io);
    // Ten minutes: a timer that won would hang here, not fail; a stop ends it at the next check.
    try std.testing.expect(try sleepUnlessStopped(io, 10 * 60 * std.time.ms_per_s));
    // And a short wait with no stop elapses.
    stop_signals.store(0, .release);
    try std.testing.expect(!try sleepUnlessStopped(io, 1));
}

test "acquirejob's wait on Retry-After ends at a stop, without another request" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("../testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    const c = testRunner(arena, &log, &err, &cfg);
    const jr: runservice.JobRequest = .{
        .runner_request_id = "r",
        .run_service_url = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "/limited")),
    };
    stop_signals.store(0, .release);
    defer stop_signals.store(0, .release);
    var raiser = try io.concurrent(raiseStopAfter, .{ io, &server, 1 });
    defer raiser.cancel(io);
    // The server asks for 7 s (and the backoff is 1 ms): the stop comes during that wait.
    const r = try acquire(c, jr, "token", &[_]i64{ 1, 1 });
    try std.testing.expectEqual(std.http.Status.too_many_requests, r.status);
    // Without the stop path the wait ran out and a second request was made.
    try std.testing.expectEqual(@as(u32, 1), server.accepts.load(.acquire));
}
