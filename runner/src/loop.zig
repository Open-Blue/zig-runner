//! The runner's main flow (DESIGN §6): register a JIT runner, open a broker session, wait for one
//! job, acquire it, run its steps natively (`steps.zig`), report the result, and start over with a
//! new registration (`serve`), or exit after one job with `--once`.
const std = @import("std");
const Config = @import("config.zig").Config;
const jitconfig = @import("github/jitconfig.zig");
const timefmt = @import("timefmt.zig");
const auth = @import("github/auth.zig");
const broker = @import("github/broker.zig");
const results = @import("github/results.zig");
const registration = @import("github/registration.zig");
const job_steps = @import("steps.zig");
const sink = @import("sink.zig");
const admission = @import("admission.zig");
const metrics = @import("metrics.zig");
const handleJob = @import("loop/job.zig").handleJob;
const SpoolDir = @import("loop/job.zig").SpoolDir;
const say = @import("loop/exchange.zig").say;
const cluster = @import("cluster.zig");
const sayLine = @import("loop/exchange.zig").sayLine;
const masked = @import("loop/exchange.zig").masked;
const fail = @import("loop/exchange.zig").fail;
const failHttp = @import("loop/exchange.zig").failHttp;
const failBody = @import("loop/exchange.zig").failBody;
const mintToken = @import("loop/exchange.zig").mintToken;
const mintTokenRetrying = @import("loop/exchange.zig").mintTokenRetrying;
const jsonString = @import("loop/exchange.zig").jsonString;
const trust = @import("trust.zig");
const Idle = @import("loop/idle.zig").Idle;
const logfmt = @import("logfmt.zig");
const scaleset = @import("github/scaleset.zig");
const priority = @import("priority.zig");
const native_cgroup = @import("native/cgroup.zig");

const Allocator = std.mem.Allocator;

/// SPEC §2 exit codes.
/// `native` is a runner whose machine could not run native steps just now, which
/// may pass (nftables busy, no network yet): unlike `config` and `github`, systemd restarts it
/// (`RestartPreventExitStatus=1 2`). `internal` is a runner stopped by an error of its own that is
/// neither (`runner_stopped`): restarted too, as a fix of the configuration or the token would not
/// change it.
/// `idle` is a pool that had no job for `RUNNER_IDLE_EXIT` and stopped (`loop/idle.zig`): its own
/// code, so that a unit can power the machine off after it and after nothing else
/// (deploy/zig-runner-idle-poweroff.conf).
pub const Exit = enum(u8) { done = 0, config = 1, github = 2, native = 4, internal = 5, idle = 6 };

/// The pool decided to stop for want of jobs (`RUNNER_IDLE_EXIT`, `watchIdle`): a stop as a signal's,
/// but the process then exits with `Exit.idle`, unless a signal came too.
pub var idle_stop: std.atomic.Value(bool) = .init(false);

/// SIGTERM / SIGINT received so far (`main` installs the handlers). The first asks the runners to
/// stop: waiting ones stop at once, running jobs get `Config.stop_grace_secs` to finish and are
/// then cancelled (`StopDeadline`). The second exits immediately.
pub var stop_signals: std.atomic.Value(u32) = .init(0);

/// Whether a stop signal arrived (`stop_signals`), or the pool stops for want of jobs (`idle_stop`).
pub fn stopRequested() bool {
    return stop_signals.load(.acquire) > 0 or idle_stop.load(.acquire);
}

/// The pool stopped for want of jobs and for nothing else: a stop signal (systemctl stop, a
/// deploy's restart) during the idle stop makes it an ordinary stop, so the machine stays up.
fn idleExit() bool {
    return idle_stop.load(.acquire) and stop_signals.load(.acquire) == 0;
}

/// Sleeps `ms`, in steps, so that a stop signal ends the sleep within one. Cancellation is an
/// error, not a stop: the caller ends rather than go on.
pub fn sleepOrStop(io: std.Io, ms: u32) error{Canceled}!void {
    var left: u32 = ms;
    while (left > 0 and !stopRequested()) {
        const step = @min(left, 200);
        try io.sleep(.fromMilliseconds(step), .awake);
        left -= step;
    }
}

/// What one cycle of a runner works with: its allocators, io, config, log, error output and the
/// pool's shared state.
pub const Runner = struct {
    /// Lives for one cycle (`serve` frees it after each job).
    arena: Allocator,
    /// Backs each cycle's arena.
    gpa: Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
    log: *sink.LogSink,
    err: *std.Io.Writer,
    /// Config secrets; the job's own secrets are appended once it is acquired.
    secrets: []const []const u8,
    /// The runner's registration name; `serve` gives each cycle a new one.
    name: []const u8,
    /// Where `serve` keeps the previous cycle's ending, running in the background (`endCycle`);
    /// null ends a cycle in place, as tests and one-off commands do.
    ending: ?*?std.Io.Future(void) = null,
    /// Where `serve` keeps the next cycle's registration, started while this cycle's job finishes
    /// (`Registering`); null registers each cycle in its turn, as tests and `--once` do.
    next: ?*?*Registering = null,
    /// This runner's place at the memory gate (`admission.zig`); null takes jobs whatever the
    /// machine's memory, as tests and `RUNNER_ADMISSION=false` do.
    gate: ?*admission.Gate = null,
    /// The pool's pre-warm, told of a Zig seed a job found missing (`Backend.seeds`); null with
    /// none, and a job builds the seed itself.
    seed_builds: ?*job_steps.Backend.SeedBuilds = null,
    /// What the pool counts for Prometheus (`RUNNER_METRICS_LISTEN`, `metrics.zig`); null with none.
    metrics: ?*metrics.Metrics = null,
    /// Where each job's log is spooled (`SpoolDir`), shared by the pool; null keeps job logs in
    /// memory, as tests and an empty `Config.log_spool_dir` do.
    spool_dir: ?*const SpoolDir = null,
    /// The pool's idle exit (`RUNNER_IDLE_EXIT`, `loop/idle.zig`): every job is taken through it.
    /// Null when the idle exit is off. A test may set one before `poolWith`, which then uses it.
    idle: ?*Idle = null,
    /// The JIT runner the scale-set listener registered for this cycle's job (`Listener`), which
    /// the cycle runs instead of registering one; null on the classic path. Its job was admitted
    /// before it was acquired, so the cycle does not look at the gate before it polls.
    jit: ?jitconfig.Jit = null,
    /// The runner this slot registered once from a registration token, or claimed from the saved
    /// ones (`RUNNER_GITHUB_REGISTRATIONS`, `github/registration.zig`): every cycle runs as it, and
    /// none removes it. Null registers a JIT runner each cycle.
    registered: ?jitconfig.Jit = null,
    /// How long a drained runner listens once more (`listen`): what GitHub had for it came within
    /// 0.2 s.
    last_look: std.Io.Duration = .fromSeconds(2),
};

/// Poll responses are 202 when idle. A fresh token is minted before the old one can expire.
pub const token_refresh_secs = 10 * 60;

/// What one cycle did.
pub const Cycle = union(enum) {
    /// A job ran and GitHub was told; whether it succeeded.
    job: bool,
    /// No job ran (or it could not be completed): the exit code, and whether trying again could
    /// help.
    failed: struct { exit: Exit, retry: bool = true },
    /// A stop was requested while the runner waited for a job.
    stopped,
    /// The machine was short of memory before a poll (`admission.zig`): the cycle ended, and with
    /// it the registration, so GitHub does not hand a job to a runner that is not asking for one.
    held,
};

/// Runs `n` runners in this process as concurrent tasks (`std.Io.Group`), each serving jobs one
/// after another (`serve`) with its own registrations and memory per job.
/// They share the configuration, and the log sinks (all safe to share).
/// Returns once every runner has stopped: the most severe exit code among them.
pub fn pool(c: Runner, n: u32) !Exit {
    if (c.cfg.scale_set.len == 0) return poolWith(c, n, {});
    const l = try Listener.create(c, n);
    return poolWith(c, n, ScaleSetServing{ .l = l });
}

/// `pool`, with each runner's task running `serving.run(runner, index)` in place of `serve`, for a
/// platform that does not take its jobs from GitHub's broker (Gitea and Forgejo fetch their tasks,
/// `gitea/poller.zig`). Everything else of the pool is the same for every platform: the trust
/// notice, the memory gate and its sampling, the log spool, the pre-warm, and what the runners
/// share. `run` is given the runner as the pool made it (its gate, spool directory and error
/// writer) and its place in the pool, and answers the exit code. `{}` is GitHub's `serve`.
pub fn poolWith(c: Runner, n: u32, serving: anytype) !Exit {
    const Slot = SlotOf(@TypeOf(serving));
    // A serving with work of its own beside the runners' (the scale-set listener) starts it once
    // the runners are about to listen, and its exit counts with theirs.
    const with_task = comptime @typeInfo(@TypeOf(serving)) == .@"struct" and
        @hasDecl(@TypeOf(serving), "start");
    // What this runner trusts, once: a runner that trusts no ref fails every job, and one that
    // trusts every ref runs pull requests, so neither may go unnoticed (#105).
    const refs = c.cfg.trusted_refs;
    try c.log.say(try trust.mode(c.arena, refs, c.cfg.trusted_events));
    if (c.cfg.refuse_forks) try c.log.say("refusing every fork's pull request and workflow_run (RUNNER_REFUSE_FORKS)");
    if (trust.everything(refs) and trust.prodLabel(c.cfg.labels))
        sayLine(c, .warn, "prod_trusts_every_ref", "label=prod trusted_refs=*", .{});
    if (c.cfg.provisioned_image == .pinned)
        sayLine(c, .warn, "image_never_updated", "setting=RUNNER_PROVISIONED_IMAGE=pinned", .{});
    // Made once here and shared: each job's spool file is created in it (`SpoolDir`). One that is
    // not safe to use is said once and the jobs keep their logs in memory, as with no directory.
    const base = c.cfg.log_spool_dir;
    var spool_dir: ?SpoolDir = null;
    if (base.len > 0) spool_dir = SpoolDir.open(c.arena, c.io, base) catch |e| d: {
        try logfmt.line(c.err, .warn, "log_spool_unusable", "dir={f} err={t} log=memory", .{ logfmt.q(base), e });
        break :d null;
    };
    defer if (spool_dir) |sd| sd.close(c.io);
    const slots = try c.arena.alloc(Slot, n);
    // One per process too, so each runner counts the others' jobs before it takes one.
    const memory: ?*admission.Admission = if (c.cfg.admission) m: {
        const m = try c.arena.create(admission.Admission);
        // The last slot is the pre-warm's (`Warmer`).
        const entries = try c.arena.alloc(admission.Admission.Slot, n + 1);
        m.* = .init(c.io, c.cfg.admission_limits, entries);
        m.health_interval_ms = c.cfg.health_interval_secs *| std.time.ms_per_s;
        if (c.cfg.priority_policy.len > 0) {
            // Read once, here: a policy that does not parse stops the runner (a rule silently
            // dropped would put the wrong jobs first).
            const text = std.Io.Dir.cwd().readFileAlloc(c.io, c.cfg.priority_policy, c.arena, .limited(1 << 20)) catch |e| {
                try logfmt.line(c.err, .err, "config", "setting=RUNNER_PRIORITY_POLICY file={f} err={t}", .{ logfmt.q(c.cfg.priority_policy), e });
                return .config;
            };
            m.policy = @import("priority.zig").Policy.parse(c.arena, text) catch |e| {
                try logfmt.line(c.err, .err, "config", "setting=RUNNER_PRIORITY_POLICY file={f} err={t}", .{ logfmt.q(c.cfg.priority_policy), e });
                return .config;
            };
            try say(c, "priority: {d} rules from {s}", .{ m.policy.rules.len, c.cfg.priority_policy });
        }
        m.health_idle_interval_ms = c.cfg.health_idle_interval_secs *| std.time.ms_per_s;
        // Only a root runner shares the record: its directory is root's, so no other user can
        // write the reservations the gates take on trust (`admission.Budget`).
        if (c.cfg.shared_memory_budget and std.os.linux.geteuid() == 0) m.budget = .open(
            c.io,
            admission.Budget.default_path,
            try poolFileName(c.arena, c.cfg.name_prefix),
        );
        watchJobsTotal(c, m);
        break :m m;
    } else null;
    if (memory) |m| if (n > 0) {
        // A reservation that could never fit holds every runner for ever, saying only that it holds
        // (#406): refuse to start instead, naming the settings.
        if (m.misfit()) |bad| {
            var bad_buf: [512]u8 = undefined;
            try logfmt.line(c.err, .err, "memory_gate_misfit", "detail={f}", .{
                logfmt.q(std.fmt.bufPrint(&bad_buf, "{f}", .{bad}) catch &bad_buf),
            });
            return .config;
        }
        // What jobs took on earlier runs, so a restart does not reserve the worst case again (#407).
        // One file per pool: pools on one machine share the store's directory (razorbill's prod,
        // ci and bench), and each learns its own jobs, on its own backend.
        const path = try std.fmt.allocPrint(c.arena, "{s}/memory-gate-{s}", .{
            try c.cfg.nativeStore(c.arena, c.environ),
            try poolFileName(c.arena, c.cfg.name_prefix),
        });
        switch (m.restore(path)) {
            .absent => try say(c, "memory gate: no learned job sizes in {s} yet", .{path}),
            .loaded => |count| try say(
                c,
                "memory gate: {d} learned job sizes loaded from {s}",
                .{ count, path },
            ),
            .ignored => |why| sayLine(c, .warn, "memory_gate_file_ignored", "path={f} why={f}", .{
                logfmt.q(path), logfmt.q(why),
            }),
        }
    };
    // Writes what is not yet written once the sampling below has ended.
    defer if (memory) |m| m.flush();
    // And takes this pool's reservations out of the machine's record.
    defer if (memory) |m| m.release();
    // Measures the jobs running, for what jobs of their names reserve next; ends with the pool.
    var sampling: ?std.Io.Future(void) = if (memory) |m|
        c.io.concurrent(sampleAndReport, .{ c, m }) catch null
    else
        null;
    defer if (sampling) |*f| f.cancel(c.io);
    // Tells the cluster's coordinator how the machine is doing. Without its task, jobs are taken as if
    // there were no coordinator.
    var agent: cluster.Agent = undefined;
    var telling: ?std.Io.Future(void) = null;
    defer if (telling) |*f| f.cancel(c.io);
    if (memory) |m| if (c.cfg.cluster_coordinator.len > 0) {
        const file = c.cfg.cluster_key_file;
        const key = cluster.readKey(c.arena, c.io, file) catch |e| {
            try logfmt.line(c.err, .err, "config", "setting=RUNNER_CLUSTER_KEY_FILE file={f} why={f}", .{
                logfmt.q(file), logfmt.q(cluster.explainKey(e)),
            });
            return .config;
        };
        agent = .{ .c = c, .memory = m, .url = c.cfg.cluster_coordinator, .key = key };
        telling = c.io.concurrent(cluster.Agent.run, .{&agent}) catch |e| none: {
            sayLine(c, .warn, "cluster_agent_off", "err={t}", .{e});
            break :none null;
        };
    };
    var counts: metrics.Metrics = .{ .io = c.io, .runners = n, .gate = memory };
    var endpoint: ?*metrics.Server = null;
    if (c.cfg.metrics_listen) |addr| {
        counts.store = c.cfg.nativeStore(c.arena, c.environ) catch "";
        const e = try c.arena.create(metrics.Server);
        // Numbers are no reason to stop running jobs: said, and the pool runs without.
        if (metrics.Server.listen(&counts, addr)) |s| {
            e.* = s;
            endpoint = e;
            try say(c, "metrics: http://{f}/metrics", .{e.listener.socket.address});
        } else |err| try logfmt.line(c.err, .warn, "metrics_not_listening", "address={f} err={t}", .{ addr, err });
    }
    defer if (endpoint) |e| e.listener.deinit(c.io);
    var scraped: ?std.Io.Future(void) = if (endpoint) |e| c.io.concurrent(metrics.Server.run, .{e}) catch |err| no: {
        try logfmt.line(c.err, .warn, "metrics_not_served", "err={t}", .{err});
        break :no null;
    } else null;
    defer if (scraped) |*f| f.cancel(c.io);
    // In the background, so no runner waits for it to listen for jobs.
    const warmer = if (n > 0) try Warmer.init(c, memory, n) else null;
    defer if (warmer) |w| w.stop();
    // `RUNNER_PREWARM=before-listen`: the exception, nothing registers until the native warm is over.
    if (warmer) |w| if (c.cfg.prewarm_before_listen) {
        w.beforeListen();
        if (stopRequested()) return .done;
    };
    if (warmer) |w| w.start();
    // The idle time counts from here, once the runners are about to listen.
    var idle_state: Idle = undefined;
    const idle: ?*Idle = c.idle orelse if (c.cfg.idle_exit_secs > 0) i: {
        idle_state = .init(c.io, @as(i64, c.cfg.idle_exit_secs) * std.time.ms_per_s, 0);
        idle_state.since_ms = idle_state.now();
        try say(c, "idle exit: the runner stops, exit {d}, once it has had no job for {d} s " ++
            "(RUNNER_IDLE_EXIT)", .{ @backingInt(Exit.idle), c.cfg.idle_exit_secs });
        break :i &idle_state;
    } else null;
    var idling: ?std.Io.Future(void) = if (idle) |i| c.io.concurrent(watchIdle, .{ c, i }) catch |e| no: {
        // Without its watcher the pool would never stop for idleness: said, and it runs on.
        try logfmt.line(c.err, .warn, "idle_exit_off", "err={t}", .{e});
        break :no null;
    } else null;
    defer if (idling) |*f| f.cancel(c.io);
    if (with_task) serving.start(memory) catch |e| {
        try logfmt.line(c.err, .err, "listener_not_started", "err={t}", .{e});
        return .config;
    };
    var group: std.Io.Group = .init;
    for (slots, 0..) |*s, i| {
        s.* = .{ .c = c, .index = i, .serving = serving };
        s.c.idle = if (idling != null) idle else null;
        if (spool_dir) |*sd| s.c.spool_dir = sd;
        if (endpoint != null) s.c.metrics = &counts;
        if (memory) |m| {
            s.gate = .{ .pool = m, .slot = i };
            s.c.gate = &s.gate;
        }
        if (warmer) |w| s.c.seed_builds = &w.seed_builds;
        group.concurrent(c.io, Slot.main, .{s}) catch |e| {
            try logfmt.line(c.err, .err, "runners_not_started", "n={d} err={t}", .{ n, e });
            group.cancel(c.io);
            return .config;
        };
    }
    if (n > 1) try say(c, "started {d} runners", .{n});
    group.await(c.io) catch {};
    var worst: Exit = .done;
    for (slots) |s| if (@backingInt(s.exit) > @backingInt(worst)) {
        worst = s.exit;
    };
    if (with_task) {
        const e = serving.stop();
        if (@backingInt(e) > @backingInt(worst)) worst = e;
    }
    if (worst == .done and idle != null and idleExit()) return .idle;
    return worst;
}

/// Looks every `Idle.step_ms` whether the pool has gone `RUNNER_IDLE_EXIT` without a job
/// (`Idle.due`), and then stops it as a stop signal does: every runner sees `stopRequested`, a
/// waiting one ends its poll, its session and its registration. Ends with the pool, or at a stop.
fn watchIdle(c: Runner, idle: *Idle) void {
    while (!stopRequested()) {
        c.io.sleep(.fromMilliseconds(idle.step_ms), .awake) catch return;
        const now = idle.now();
        const idle_ms = idle.idleFor(now);
        if (!idle.due(now)) continue;
        // Said here rather than as a signal's stop (`waitForStop`): no job runs, by definition.
        _ = stop_announced.swap(true, .acq_rel);
        sayUnallocated(c, "idle: no job for {d} s (RUNNER_IDLE_EXIT): the runners stop and " ++
            "remove their registrations, and the runner exits {d}", .{
            @divTrunc(idle_ms, std.time.ms_per_s), @backingInt(Exit.idle),
        });
        idle_stop.store(true, .release);
        return;
    }
}

/// One runner of a pool. Its error messages go through its own buffer, flushed a cycle at a time,
/// so runners' messages do not interleave mid-line.
fn SlotOf(comptime Serving: type) type {
    return struct {
        c: Runner,
        index: usize = 0,
        serving: Serving,
        exit: Exit = .done,
        gate: admission.Gate = undefined,
        err_buf: [4096]u8 = undefined,

        fn main(s: *@This()) void {
            var err_w: std.Io.File.Writer = .initStreaming(.stderr(), s.c.io, &s.err_buf);
            var c = s.c;
            c.err = &err_w.interface;
            s.exit = if (Serving == void) serve(c) catch |e| blk: {
                // Cancelled with the pool (a later runner could not start): not a stop to report.
                // The task ends here, the cancel with it.
                if (e == error.Canceled) break :blk .done;
                logfmt.line(c.err, .err, "runner_stopped", "err={t}", .{e}) catch |we| std.log.debug("log: {t}", .{we});
                // Not GitHub's refusal, which `serve` returns as `.github`, not as an error.
                break :blk .internal;
            } else s.serving.run(c, s.index);
            err_w.interface.flush() catch {};
        }
    };
}

/// Runs jobs one after another: each cycle registers a fresh JIT runner (GitHub gives a JIT runner
/// a single job), waits for a job, runs it, and frees everything the cycle allocated before the
/// next. A cycle that fails before running a job is retried with a growing delay (`backoffSecs`),
/// unless GitHub rejected the registration itself (bad token or scope), which retrying cannot fix.
/// With `--once`, returns after the first cycle: 0 if its job succeeded.
pub fn serve(slot: Runner) !Exit {
    var c = slot;
    // A runner registered once (#899): claimed, or registered, for as long as the slot runs.
    var registered_arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer registered_arena.deinit();
    var claimed: ?registration.Claimed = null;
    defer if (claimed) |*h| h.release(c.io);
    if (c.cfg.github_registrations and c.jit == null) {
        var tries: u32 = 0;
        claimed = while (true) {
            var again_ms: ?i64 = null;
            break claimOrRegister(c, registered_arena.allocator(), &again_ms) catch |e| {
                // Said before the slot ends, which may be long before the pool does.
                defer c.err.flush() catch |fe| std.log.debug("registration: flush: {t}", .{fe});
                const asked_ms = again_ms orelse return registrationExit(e);
                tries += 1;
                const wait_ms = @max(asked_ms, @as(i64, backoffSecs(tries)) * std.time.ms_per_s);
                try logfmt.line(c.err, .warn, "runner_retry", "wait_s={d} failures={d}", .{ @divTrunc(wait_ms, std.time.ms_per_s), tries });
                c.err.flush() catch |fe| std.log.debug("registration: flush: {t}", .{fe});
                try sleepOrStop(c.io, std.math.lossyCast(u32, wait_ms));
                if (stopRequested()) return .done;
                _ = registered_arena.reset(.retain_capacity);
                continue;
            };
        };
        c.registered = claimed.?.jit;
    }
    var ending: ?std.Io.Future(void) = null;
    defer if (ending) |*f| f.await(c.io);
    var next: ?*Registering = null;
    // A registration made for a cycle that will not run is removed, as an idle one must be.
    defer if (next) |r| r.discard(c);
    var failures: u32 = 0;
    defer if (c.gate) |g| g.leave(false);
    // The name the next cycle registers under, chosen before the memory gate so that a held runner
    // logs its own name: `c.name` is the pool's, shared by every runner of it.
    var held_name_buf: [256]u8 = undefined;
    var held_name: ?[]const u8 = null;
    while (true) {
        // The memory gate (#126): register only once the machine has the memory for one more job.
        if (c.gate) |g| if (checkGate(c, g)) |hold| if (!looksOnce(c, &next, hold)) {
            held_name = try runnerNameBuf(&held_name_buf, c);
            var hc = c;
            hc.name = held_name.?;
            if (!try admit(hc, g, hold)) return .done;
        };
        var cycle_arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer cycle_arena.deinit();
        var cc = c;
        cc.arena = cycle_arena.allocator();
        cc.ending = &ending;
        if (!c.cfg.once) cc.next = &next;
        cc.name = if (c.registered) |r|
            try cc.arena.dupe(u8, r.runner_name)
        else if (next) |r|
            try cc.arena.dupe(u8, r.name)
        else if (held_name) |n|
            try cc.arena.dupe(u8, n)
        else
            try runnerName(cc.arena, c);
        held_name = null;

        const r = try cycle(cc);
        c.err.flush() catch {};
        // Polling is over, and so is the job if there was one: the next cycle is let through, or
        // not, afresh, and a job that ended reserves nothing any more.
        if (c.gate) |g| {
            g.leave(false);
            _ = g.ended();
        }
        if (r == .held and !stopRequested()) continue;
        if (c.cfg.once) return switch (r) {
            .job => |ok| if (ok) .done else .github,
            .failed => |f| f.exit,
            .stopped, .held => .done,
        };
        if (r == .stopped or r == .held or stopRequested()) return .done;
        switch (r) {
            .job => failures = 0,
            .stopped, .held => unreachable,
            .failed => |f| {
                if (!f.retry) return f.exit;
                failures += 1;
                const wait = backoffSecs(failures);
                try logfmt.line(c.err, .warn, "runner_retry", "wait_s={d} failures={d}", .{ wait, failures });
                try c.err.flush();
                // In steps, so a stop is not kept waiting.
                var waited: u32 = 0;
                // A cancel (`serve`'s pool, when another runner could not start) ends the slot:
                // swallowed, it was lost, and the slot retried until a stop while the pool waited.
                while (waited < wait * 5 and !stopRequested()) : (waited += 1) {
                    try c.io.sleep(.fromMilliseconds(200), .awake);
                }
                if (stopRequested()) return .done;
            },
        }
    }
}

/// How often a runner held at the memory gate looks for a stop, or a reservation that dropped
/// (`Admission.changes`).
const hold_step_ms = 50;

/// Waits, held at the memory gate for `hold`, until the machine has the memory for one more job:
/// true then, false if a stop is requested first. The hold and its end are each logged once, not
/// at every look.
/// The gate's second room (#906): the jobs' parent cgroup, found by reading only (nothing is made
/// or moved before the first job, `cgroup.inspect`), and the total the runner writes there. A
/// runner whose jobs have no parent has no total to watch.
fn watchJobsTotal(c: Runner, m: *admission.Admission) void {
    const cfg: native_cgroup.Config = .{
        .parent = c.cfg.native_cgroup,
        .memory_max_mb = c.cfg.native_memory_max_mb,
        .memory_total_mb = c.cfg.native_memory_total_mb,
    };
    const found = native_cgroup.inspect(c.arena, c.io, cfg.parent) catch return;
    const dir = switch (found.found) {
        .dir => |d| d,
        .none => return,
    };
    const limits = native_cgroup.Limits.of(c.io, cfg, dir);
    m.watchTotal(dir, if (limits.memory_total) |b| b >> 20 else null);
}

/// Whether the runner registered while the last job finished still gets its cycle on `hold`: on a
/// drain, for its last look (`listen`). Otherwise it is removed: it would sit idle, a runner GitHub
/// can hand a job to, that is not asking for one.
fn looksOnce(c: Runner, next: *?*Registering, hold: admission.Hold) bool {
    const r = next.* orelse return false;
    if (hold == .drained) return true;
    next.* = null;
    r.discard(c);
    return false;
}

pub fn admit(c: Runner, g: *admission.Gate, hold: admission.Hold) !bool {
    holdingBack(c, g, hold);
    // Read before each look, so that a change between the look and the wait is not missed.
    var seen = g.pool.changes();
    var last = hold;
    while (true) {
        // In steps, so a stop is not kept waiting, and a reservation that dropped is looked at
        // at once, not at the end of the `recheck`.
        var left = g.pool.recheck.toMilliseconds();
        while (left > 0 and g.pool.changes() == seen) : (left -= @min(left, hold_step_ms)) {
            if (stopRequested()) return false;
            try c.io.sleep(.fromMilliseconds(@min(left, hold_step_ms)), .awake); // a cancel ends the slot (`serve`)
        }
        if (stopRequested()) return false;
        seen = g.pool.changes();
        last = checkGate(c, g) orelse break;
    }
    const over = if (last == .drained) "the drain is over" else "memory is back";
    sayUnallocated(c, "'{s}': {s}; taking jobs again", .{ c.name, over });
    g.announced = false;
    return true;
}

/// `Gate.check`, saying once when the gate lets a runner take a job though the machine has not
/// the room for one.
pub fn checkGate(c: Runner, g: *admission.Gate) ?admission.Hold {
    const hold = g.check();
    if (g.forced) |h| {
        if (!g.forced_told) sayUnallocated(c, "'{s}' takes jobs although the machine has not the " ++
            "room for one, as nothing runs and waiting would not change that: {f}", .{ c.name, h });
        g.forced_told = true;
    } else if (hold == null) g.forced_told = false;
    return hold;
}

/// Logs a hold, unless this one already was (`listen` finds it, `admit` waits it out).
fn holdingBack(c: Runner, g: *admission.Gate, hold: admission.Hold) void {
    if (g.announced) return;
    sayUnallocated(c, "'{s}' holding back from new jobs: {f}", .{ c.name, hold });
    g.announced = true;
}

/// `Admission.sample`, and the health line (`Admission.heartbeat`) after each second's reading,
/// until cancelled with the pool. The sampler already wakes every second, so the line needs no
/// thread or timer of its own; its buffer is on this stack, so it is said however little memory
/// the machine has left.
fn sampleAndReport(c: Runner, m: *admission.Admission) void {
    while (true) {
        c.io.sleep(.fromSeconds(1), .awake) catch return;
        m.tick();
        var buf: [2048]u8 = undefined;
        // A write cut by the pool's cancel fails too (`WriteFailed`): the task ends, nothing failed.
        if (m.heartbeat(&buf)) |line| c.log.say(line) catch |e| {
            c.io.checkCancel() catch return;
            logfmt.warn("health_not_written", "err={t}", .{e});
        };
    }
}

/// As `say`, on the stack: `serve`'s runner has the process's arena, which a line for every hold
/// would grow for as long as the runner runs. A line longer than the buffer is said cut, with its
/// start and `cut_mark`, not dropped: a long error or image name once took a whole "pre-warm
/// failed" line out of the log, and the bench harness waited 15 minutes for it.
pub fn sayUnallocated(c: Runner, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    const text = if (w.print(fmt, args)) |_| w.buffered() else |_| cut: {
        // A formatter's own failure stops short of the end: only what it wrote is the line. An
        // overflow fills the buffer first, so all of it is the line's start.
        if (w.end < buf.len) break :cut w.buffered();
        const end = cutEnd(&buf, buf.len - cut_mark.len, c.log.currentSecrets());
        @memcpy(buf[end..][0..cut_mark.len], cut_mark);
        break :cut buf[0 .. end + cut_mark.len];
    };
    c.log.say(text) catch {};
}

/// Where `line`, cut at `at` (< its length), ends: before a tail that begins a secret, which
/// redaction, matching whole secrets only, would let through, and on a UTF-8 boundary (the byte
/// after the end is not a continuation byte).
fn cutEnd(line: []const u8, at: usize, secrets: []const []const u8) usize {
    std.debug.assert(at < line.len);
    const start = line[0..at];
    var end = at;
    // Each step only moves the end back, so this stops. Either can expose a tail the other must
    // move past (a secret's start before a character the cut split), hence both until neither moves.
    var moved = true;
    while (moved) {
        moved = false;
        while (end > 0 and line[end] & 0xC0 == 0x80) {
            end -= 1;
            moved = true;
        }
        for (secrets) |secret| {
            var k = @min(secret.len -| 1, end);
            while (k > 0) : (k -= 1) {
                if (std.mem.endsWith(u8, start[0..end], secret[0..k])) {
                    end -= k;
                    moved = true;
                    break;
                }
            }
        }
    }
    return end;
}

/// The end of a line `sayUnallocated` cut to its buffer.
const cut_mark = " [line cut at 512 bytes]";

test "sayUnallocated says a line longer than its buffer cut, never drops it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c = testRunner(a.allocator(), &log, &w, &cfg);

    const why: [600]u8 = @splat('x');
    sayUnallocated(c, "pre-warm failed ({s}): {s}; the first job makes what it needs", .{ "Store", &why });
    sayUnallocated(c, "short {d}", .{7});
    var lines = std.mem.splitScalar(u8, w.buffered(), '\n');
    const long = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, long, "pre-warm failed (Store): xxx"));
    try std.testing.expect(std.mem.endsWith(u8, long, cut_mark));
    try std.testing.expect(long.len <= 512);
    try std.testing.expectEqualStrings("short 7", lines.next().?);
}

test "a cut line ends before the start of a secret and on a UTF-8 boundary" {
    var line: [512]u8 = @splat('x');
    // A secret whose first 5 bytes end the kept part: redaction would miss them, so they go.
    @memcpy(line[483..488], "hunte");
    try std.testing.expectEqual(@as(usize, 483), cutEnd(&line, 488, &.{"hunter2-token"}));
    // Not a secret's start: kept whole.
    try std.testing.expectEqual(@as(usize, 488), cutEnd(&line, 488, &.{"zzz"}));
    // A two-byte character the cut would split after its first byte: the end moves to before it.
    @memcpy(line[487..489], "\xc3\xa9");
    try std.testing.expectEqual(@as(usize, 487), cutEnd(&line, 488, &.{}));
    // Cut just after it: whole, kept.
    try std.testing.expectEqual(@as(usize, 489), cutEnd(&line, 489, &.{}));
    // A secret's start, then a character the cut splits: moving off the character exposes the
    // secret's start, which goes too.
    @memcpy(line[482..487], "hunte");
    try std.testing.expectEqual(@as(usize, 482), cutEnd(&line, 488, &.{"hunter2-token"}));
}

/// A new registration name: the prefix and a random suffix.
fn runnerName(arena: Allocator, c: Runner) ![]const u8 {
    var buf: [256]u8 = undefined;
    return arena.dupe(u8, try runnerNameBuf(&buf, c));
}

fn runnerNameBuf(buf: []u8, c: Runner) ![]const u8 {
    var suffix: [4]u8 = undefined;
    c.io.random(&suffix);
    return std.fmt.bufPrint(buf, "{s}-{x}", .{ c.cfg.name_prefix, suffix });
}

/// Makes in the native store, with no job, what every job makes before its first step when the
/// store is empty (`job_steps.warmNative`): the image's pull and provisioning and the Zig seeds
/// (`Config.zig_seeds`), which otherwise take the first jobs' "Set up job" (32 s of pull and
/// provisioning, and 130 to 165 s for the seed, on the laptop). Once, when the pool starts, and then
/// the image alone each day, for its updates (`provisioned.Kept`): nothing wipes the store while the
/// runner is up, and an eviction is made good by the job that needs what it took. A failed warm is said and nothing else: the first job makes what it needs.
///
/// It runs in a job directory and cgroup of its own, through the memory gate as a job of its own,
/// in the pool's extra slot, and a job that comes while it runs waits on the store's locks for the
/// piece being made, as two jobs always did, instead of making it too.
///
/// It never keeps a job from memory: it saves the jobs time and no job needs it, so it stops at
/// once when one would have its room without it, or when the jobs' steps beside it are short of
/// memory (`admission.Gate.jobsNeed`), and starts again once the pool has been without a job for a
/// while (`again_ms`). What it had made whole by then (the image, the provisioning, a seed) stays.
const Warmer = struct {
    c: Runner,
    /// Backs the warm.
    arena: std.heap.ArenaAllocator,
    memory: ?*admission.Admission,
    gate: admission.Gate = undefined,
    /// Requested when the pool stops: a wait ends, and the warm is killed.
    cancel: job_steps.Cancel = .{},
    /// The warm went through the gate, and when.
    admitted: bool = false,
    admitted_ms: i64 = 0,
    future: ?std.Io.Future(void) = null,
    calls: Calls = .{},
    /// The native backend's settings: the store to warm.
    native: job_steps.Backend.Config,
    /// The native store's warm is over (`beforeListen` did it): `run` does not make it again.
    native_done: bool = false,
    /// How long `beforeListen` waits for the native warm before listening anyway.
    before_listen_max_ms: i64 = before_listen_max_ms_default,
    /// The Zig seeds jobs found missing and ran without (`Backend.seeds`), built here.
    seed_builds: job_steps.Backend.SeedBuilds,
    /// How often `run` looks at `seed_builds`.
    seed_poll_ms: i64 = 1000,
    /// How often a warm under way looks whether jobs need its memory (`giveWay`).
    give_way_ms: i64 = 1000,
    /// The warm that gave way to jobs, to be made again, and how long the pool is to have had no
    /// job first: not in the moment between two jobs, which it would only have to give way to again.
    again: ?Which = null,
    again_ms: i64 = 30 * std.time.ms_per_s,
    /// When the image is looked at again for updates (`provisioned.Kept`), once the pool is quiet.
    look_again_s: ?i64 = null,
    /// Since when the pool has had no job, as `quiet` sees it.
    quiet_since_ms: ?i64 = null,
    /// `stop` was called: `cancel` stays requested, also past a warm that gave way.
    stopped: std.atomic.Value(bool) = .init(false),

    /// The image, with every seed the runner knows, only those jobs found missing, or none.
    const Which = enum { all, wanted, image };

    /// How long after a warm that failed the image is looked at again.
    const failed_again_s = std.time.s_per_hour;

    const Calls = struct {
        warm_native: *const @TypeOf(job_steps.warmNative) = job_steps.warmNative,
    };

    /// The longest `RUNNER_PREWARM=before-listen` keeps the pool from listening: over four times
    /// the 209 s a Raspberry Pi 5 took on an empty store, so a slow disk or network still
    /// finishes, and a warm that hangs does not keep a machine out of the pool for good.
    const before_listen_max_ms_default = 15 * 60 * std.time.ms_per_s;

    /// What the warm is learned under at the gate.
    pub const job_name = "zig-runner pre-warm";
    /// A warm shorter than this found everything in the store and is not learned from, as a job
    /// that replayed steps is not (`Gate.replayed`): learned at 0 GB, the warm after the store
    /// was emptied would reserve nothing. A cold warm pulls an image and provisions it, far
    /// longer than this. Judged by time, not by a near-zero peak: a real run beside a job that
    /// frees memory can measure 0 too (`Learned.min_mb`), and a warm misjudged as cached only
    /// reserves the worst case again.
    const cached_ms = 3 * std.time.ms_per_s;

    /// A warmer for the pool, its gate on `memory`'s slot `slot`, or null, said why, when it would
    /// have nothing to do.
    pub fn init(c: Runner, memory: ?*admission.Admission, slot: usize) !?*Warmer {
        if (!c.cfg.prewarm) return null;
        if (trust.none(c.cfg.trusted_refs)) {
            try c.log.say("pre-warm skipped: this runner trusts no ref, so runs no job");
            return null;
        }
        const configured = job_steps.Backend.configFor(c.arena, c.io, c.environ, c.cfg, true) catch |e| {
            try c.log.say("pre-warm skipped: the native backend is not configured, so there is no store to warm");
            logfmt.warn("native_prewarm_not_configured", "err={t}", .{e});
            return null;
        };
        const native = configured orelse return null;
        const w = try c.arena.create(Warmer);
        w.* = .{
            .c = c,
            .arena = .init(c.gpa),
            .memory = memory,
            .native = native,
            .seed_builds = .{ .io = c.io, .gpa = c.gpa },
        };
        if (memory) |m| {
            w.gate = .{ .pool = m, .slot = slot, .warm = true };
            w.native.gate = &w.gate;
        }
        return w;
    }

    /// The native store's warm, to its end, before the pool registers a runner: said when it
    /// starts and when it ends, with how long it took. A failed warm, or one that runs past
    /// `before_listen_max_ms` (cancelled, said), lets the pool listen: the first job makes what it
    /// needs, as without a pre-warm. A stop ends the wait at once, with no "ready" said.
    fn beforeListen(w: *Warmer) void {
        w.native_done = true;
        const t0 = std.Io.Clock.awake.now(w.c.io).toMilliseconds();
        sayUnallocated(w.c, "pre-warm before listening: no runner registers until the native store " ++
            "is warm, or {d} min have passed (RUNNER_PREWARM=before-listen)", .{
            @divTrunc(w.before_listen_max_ms, std.time.ms_per_min),
        });
        var done: std.atomic.Value(bool) = .init(false);
        var future = w.c.io.concurrent(nativeThenDone, .{ w, &done }) catch {
            w.onceNative(.all);
            return w.listenSoon(t0, if (stopRequested()) "stopped" else "ended");
        };
        var outcome: []const u8 = "ended";
        while (!done.load(.acquire)) {
            const waited = std.Io.Clock.awake.now(w.c.io).toMilliseconds() - t0;
            if (stopRequested()) {
                outcome = "stopped";
                w.cancel.request(job_steps.deadlineNow(w.c.io));
                break;
            }
            if (waited >= w.before_listen_max_ms) {
                outcome = "gave up";
                w.cancel.request(job_steps.deadlineNow(w.c.io));
                break;
            }
            w.c.io.sleep(.fromMilliseconds(hold_step_ms), .awake) catch {
                outcome = "stopped";
                w.cancel.request(job_steps.deadlineNow(w.c.io));
                break;
            };
        }
        future.await(w.c.io);
        // A stop decides after the wait, not only inside it: a warm that a stop ended at once (its
        // gate gives up on a stop) can be done before the loop first looks, and that stop would
        // then be said as a warm that ended, and the runners as about to register.
        if (stopRequested()) outcome = "stopped";
        // Only a stop of the whole pool keeps the cancel; one made here was for the native warm.
        if (!std.mem.eql(u8, outcome, "stopped")) w.resetCancel();
        w.listenSoon(t0, outcome);
    }

    fn nativeThenDone(w: *Warmer, done: *std.atomic.Value(bool)) void {
        defer done.store(true, .release);
        w.onceNative(.all);
    }

    fn listenSoon(w: *Warmer, t0: i64, outcome: []const u8) void {
        if (std.mem.eql(u8, outcome, "stopped")) return;
        const ms = std.Io.Clock.awake.now(w.c.io).toMilliseconds() - t0;
        sayUnallocated(w.c, "pre-warm before listening {s} after {d}.{d} s; the runners register now", .{
            outcome, @divTrunc(ms, 1000), @divTrunc(@mod(ms, 1000), 100),
        });
    }

    pub fn start(w: *Warmer) void {
        w.future = w.c.io.concurrent(serveSeeds, .{w}) catch |e| {
            sayUnallocated(w.c, "pre-warm not started: {s}", .{@errorName(e)});
            return;
        };
    }

    /// Ends a warm under way, waiting for it, and frees what it used.
    pub fn stop(w: *Warmer) void {
        w.stopped.store(true, .release);
        w.cancel.request(job_steps.deadlineNow(w.c.io));
        if (w.future) |*f| f.cancel(w.c.io);
        w.seed_builds.deinit();
        w.arena.deinit();
    }

    /// `run`, then each seed a job found missing and ran without (`Backend.seeds`), as they come,
    /// so the next job finds it, until the pool stops.
    fn serveSeeds(w: *Warmer) void {
        w.run();
        while (!w.stopping()) {
            w.c.io.sleep(.fromMilliseconds(w.seed_poll_ms), .awake) catch return;
            w.look();
        }
    }

    /// One look for something to make: the warm that gave way or the image's update, once the pool is
    /// quiet, or else what jobs want.
    fn look(w: *Warmer) void {
        const due = if (w.look_again_s) |at| w.nowS() >= at else false;
        const which = w.again orelse if (due) .image else return w.wanted();
        if (w.quiet()) {
            if (!w.stopping()) w.onceNative(which);
        } else if (which == .image) w.wanted();
    }

    /// Counts the time a machine sleeps.
    fn nowS(w: *const Warmer) i64 {
        return std.Io.Clock.boot.now(w.c.io).toSeconds();
    }

    /// Whether the pool has had no job for `again_ms`.
    fn quiet(w: *Warmer) bool {
        // With no gate nothing says when a job runs.
        if (w.memory == null) return true;
        if (!w.gate.noJobs()) {
            w.quiet_since_ms = null;
            return false;
        }
        const now_ms = std.Io.Clock.awake.now(w.c.io).toMilliseconds();
        const since_ms = w.quiet_since_ms orelse now_ms;
        w.quiet_since_ms = since_ms;
        return now_ms - since_ms >= w.again_ms;
    }

    /// Beside a warm: stops it when jobs need its memory, and says why in `gave_way`.
    fn giveWay(w: *Warmer, gave_way: *?admission.Gate.Need) void {
        while (true) {
            w.c.io.sleep(.fromMilliseconds(w.give_way_ms), .awake) catch return;
            gave_way.* = w.gate.jobsNeed() orelse continue;
            return w.cancel.request(job_steps.deadlineNow(w.c.io));
        }
    }

    /// The cancel of one warm is over; one of `stop` or of the whole runner is not.
    fn resetCancel(w: *Warmer) void {
        w.cancel.requested.store(false, .release);
        w.cancel.hard_deadline_ms.store(0, .release);
        w.cancel.why.store(.none, .release);
        // After the reset: a stop that comes between the two is not lost.
        if (w.stopped.load(.acquire) or stopRequested()) w.cancel.request(job_steps.deadlineNow(w.c.io));
    }

    fn run(w: *Warmer) void {
        if (!w.native_done and !w.stopping()) w.onceNative(.all);
    }

    /// The seeds jobs want built, and those verified since the last look, if any.
    fn wanted(w: *Warmer) void {
        if (w.c.cfg.zig_seed_registry) |r| r.passOn(&w.seed_builds);
        if (w.seed_builds.pending() and !w.stopping()) w.onceNative(.wanted);
    }

    fn stopping(w: *Warmer) bool {
        return stopRequested() or w.cancel.requested.load(.acquire);
    }

    /// The native store's warm (`job_steps.warmNative`), said in one line: with every seed the
    /// runner knows (`all`), or only those jobs found missing (`wanted`).
    fn onceNative(w: *Warmer, which: Which) void {
        w.again = null;
        w.quiet_since_ms = null;
        w.look_again_s = w.nowS() + failed_again_s;
        _ = w.arena.reset(.retain_capacity);
        const arena = w.arena.allocator();
        const cfg = w.c.cfg;
        const zig_seeds = switch (which) {
            .all => cfg.zig_seeds,
            .wanted => w.seed_builds.take(arena),
            .image => &.{},
        };
        w.admitted = false;
        var msg: []const u8 = "";
        var gave_way: ?admission.Gate.Need = null;
        // Without a task to look from, it runs to its end.
        var giving_way: ?std.Io.Future(void) = if (w.memory != null)
            w.c.io.concurrent(giveWay, .{ w, &gave_way }) catch null
        else
            null;
        var releases: job_steps.ubuntu.Offered.Buf = undefined;
        const images: @import("loop/job_image.zig").Warm = .of(cfg, &releases);
        const result = w.calls.warm_native(arena, w.c.io, .{
            .image = images.image,
            .warm_too = images.too,
            .gpa = w.c.gpa,
            .package_caches = cfg.package_caches,
            .zig_seeds = zig_seeds,
            .step_user = cfg.step_user,
            .update_image = which == .image,
            .cancel = &w.cancel,
            .native = w.native,
        }, .{ .ptr = w, .readyFn = ready }, &msg);
        if (giving_way) |*f| f.cancel(w.c.io);
        const ms = std.Io.Clock.awake.now(w.c.io).toMilliseconds() - w.admitted_ms;
        // A warm that found it all made takes no memory worth learning (`cached_ms`), and one cut
        // short had not taken all it does, nor has an update all that a cold warm does.
        if (w.admitted and w.memory != null and (ms < cached_ms or gave_way != null or which == .image)) w.gate.replayed();
        if (w.admitted) if (w.memory != null) if (w.gate.ended()) |learned| sayUnallocated(
            w.c,
            "the native pre-warm took {f} of memory at most; reserving {f} for it",
            .{ admission.gb(learned.seen_mb), admission.gb(learned.estimate_mb) },
        );
        if (gave_way) |need| {
            w.again = which;
            if (which == .wanted) for (zig_seeds) |zs| w.seed_builds.want(zs);
            w.resetCancel();
            if (w.stopping()) return;
            return sayUnallocated(w.c, "pre-warm stopped after {d} s: {s}; it goes on once the pool has " ++
                "had no job for {d} s", .{
                @divTrunc(ms, std.time.ms_per_s),
                switch (need) {
                    .room => "a job waits for the memory it takes",
                    .pressure => "the jobs beside it are short of memory",
                },
                @divTrunc(w.again_ms, std.time.ms_per_s),
            });
        }
        const warmed = result catch |e| {
            if (e == error.Cancelled or w.cancel.requested.load(.acquire)) return;
            sayUnallocated(w.c, "pre-warm failed ({s}): {s}; the first job makes what it needs", .{
                @errorName(e),
                if (msg.len > 0) msg else "no message",
            });
            return;
        };
        // A stop killed the build under way: what it made is not what it says.
        if (w.cancel.requested.load(.acquire) or stopRequested()) return;
        w.look_again_s = w.nowS() + std.math.lossyCast(i64, warmed.image_due_in_s orelse std.time.s_per_day);
        sayUnallocated(w.c, "pre-warm: native store ready in {d}.{d} s (image {s} in {d} ms, " ++
            "provisioned in {d} ms, Zig seeds: {d} built, {d} found in {d} ms)", .{
            @divTrunc(ms, 1000),
            @divTrunc(@mod(ms, 1000), 100),
            if (warmed.pulled) "pulled" else "found",
            warmed.image_ms,
            warmed.provision_ms,
            warmed.seeds_built,
            warmed.seeds_found,
            warmed.seed_ms,
        });
        if (warmed.seed_failure) |why| sayUnallocated(
            w.c,
            "pre-warm: a Zig seed was not made ({s}); the first Zig job makes it",
            .{why},
        );
    }

    /// The warm is about to make something: through the gate, as a job of its own, unless a stop
    /// comes first.
    fn ready(ptr: *anyopaque) bool {
        const w: *Warmer = @ptrCast(@alignCast(ptr));
        if (w.memory != null) {
            var said = false;
            var seen = w.gate.pool.changes();
            while (w.gate.check()) |hold| {
                if (!said) sayUnallocated(w.c, "pre-warm holding back: {f}", .{hold});
                said = true;
                var left = w.gate.pool.recheck.toMilliseconds();
                while (left > 0 and w.gate.pool.changes() == seen) : (left -= @min(left, hold_step_ms)) {
                    if (stopRequested() or w.cancel.requested.load(.acquire)) return false;
                    w.c.io.sleep(.fromMilliseconds(@min(left, hold_step_ms)), .awake) catch return false;
                }
                seen = w.gate.pool.changes();
            }
            w.gate.leave(true);
            w.gate.assigned(admission.jobKey("", "", job_name));
            w.gate.named(job_name);
            w.admitted = true;
        }
        w.admitted_ms = std.Io.Clock.awake.now(w.c.io).toMilliseconds();
        return !stopRequested() and !w.cancel.requested.load(.acquire);
    }
};

/// The next cycle's JIT registration, made in the background while this cycle's job finishes
/// (completing it with GitHub, uploading its logs), so the next cycle can listen at once instead
/// of first waiting for GitHub to register it (about 0.7 s) and then for a token and a broker
/// session (about 0.2 s more). It is started only once a job's steps are done, so it is never left
/// waiting through a long job, and it outlives the cycle whose arena `serve` frees, so it has
/// memory of its own.
///
/// The session is the new runner's own, so it never meets the session of the runner finishing its
/// job (each JIT registration is a runner of its own, with its own agent id). A session that could
/// not be opened here is opened by the cycle, which reports why if it fails again. Whoever ends up
/// with the session deletes it exactly once: the cycle (through its `Ending`) once it took it over,
/// or `discard` when no cycle does (the runner stopping).
pub const Registering = struct {
    arena: std.heap.ArenaAllocator,
    c: Runner,
    name: []const u8,
    future: std.Io.Future(void) = undefined,
    /// GitHub's calls, replaced in tests.
    calls: Calls = .{},
    result: union(enum) {
        pending,
        ok: jitconfig.Jit,
        failed: struct { err: anyerror, refusal: jitconfig.Refusal },
    } = .pending,
    /// The registered runner's broker session, when it could be opened.
    session: ?Session = null,

    const Calls = struct {
        generate: *const @TypeOf(jitconfig.generate) = jitconfig.generate,
        remove: *const fn (Runner, u64, []const u8) void = removeRegistration,
        open: *const fn (Runner, jitconfig.Jit) ?Session = openSession,
        delete: *const fn (Runner, []const u8, []const u8, []const u8) void = deleteSession,
    };

    /// What the next cycle takes over: copied into its arena.
    const Taken = struct { result: @FieldType(Registering, "result"), session: ?Session };

    pub fn start(c: Runner) !*Registering {
        return startWith(c, .{});
    }

    fn startWith(c: Runner, calls: Calls) !*Registering {
        const r = try c.gpa.create(Registering);
        errdefer c.gpa.destroy(r);
        r.* = .{ .arena = .init(c.gpa), .c = c, .name = undefined, .calls = calls };
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        r.name = try runnerName(a, c);
        r.c.arena = a;
        r.c.name = r.name;
        r.c.ending = null;
        r.c.next = null;
        r.future = try c.io.concurrent(run, .{r});
        return r;
    }

    fn run(r: *Registering) void {
        var refusal: jitconfig.Refusal = .{};
        r.result = if (registerOrWait(r.c, r.calls.generate, &refusal)) |jit|
            .{ .ok = jit }
        else |e|
            .{ .failed = .{ .err = e, .refusal = refusal } };
        // A runner that is stopping takes nothing over: no session to open, only to delete.
        if (r.result == .ok and !stopRequested()) r.session = r.calls.open(r.c, r.result.ok);
    }

    /// The registration and its session, copied into `arena` (the cycle's); this is freed. When
    /// they cannot be copied, they are removed rather than left behind.
    fn take(r: *Registering, arena: Allocator) !Taken {
        r.future.await(r.c.io);
        defer r.free();
        errdefer r.end();
        return .{
            .result = switch (r.result) {
                .pending => unreachable,
                .ok => |jit| .{ .ok = try copyJit(arena, jit) },
                .failed => |f| .{ .failed = .{
                    .err = f.err,
                    .refusal = .{
                        .status = f.refusal.status,
                        .message = try arena.dupe(u8, f.refusal.message),
                        .limit_ms = f.refusal.limit_ms,
                    },
                } },
            },
            .session = if (r.session) |s| try s.copy(arena) else null,
        };
    }

    /// Never used: waited for, and its session and registration removed.
    fn discard(r: *Registering, c: Runner) void {
        r.future.await(c.io);
        r.end();
        r.free();
    }

    /// Deletes the session, then the registration, as a cycle's `Ending` does.
    fn end(r: *Registering) void {
        if (r.session) |s| r.calls.delete(r.c, s.base, s.sid, s.token);
        if (r.result == .ok) r.calls.remove(r.c, r.result.ok.runner_id, r.result.ok.runner_name);
    }

    fn free(r: *Registering) void {
        const gpa = r.c.gpa;
        r.arena.deinit();
        gpa.destroy(r);
    }
};

/// A runner's broker session, open, with the token it was opened with.
const Session = struct {
    /// The broker's URL, with a trailing slash.
    base: []const u8,
    sid: []const u8,
    token: []const u8,
    /// When `token` was minted, in seconds on the awake clock (see `token_refresh_secs`): its age
    /// decides the refresh, which a wall clock stepped back would put off by the step.
    token_at: i64,

    fn copy(s: Session, arena: Allocator) !Session {
        return .{
            .base = try arena.dupe(u8, s.base),
            .sid = try arena.dupe(u8, s.sid),
            .token = try arena.dupe(u8, s.token),
            .token_at = s.token_at,
        };
    }
};

/// Opens a session for a registered runner, as `cycle` does, for `Registering`; null when any step
/// fails (the cycle then tries again and reports what went wrong).
fn openSession(c: Runner, jit: jitconfig.Jit) ?Session {
    const creds = auth.parseCredentials(c.arena, jit.files) catch return null;
    const settings = broker.parseSettings(c.arena, jit.files) catch return null;
    var status: std.http.Status = .ok;
    const token = mintToken(c, creds, &status) catch return null;
    const token_at = std.Io.Clock.awake.now(c.io).toSeconds();
    const base = withSlash(c.arena, settings.broker_url) catch return null;
    const url = std.fmt.allocPrint(c.arena, "{s}session", .{base}) catch return null;
    const body = broker.sessionBody(c.arena, settings, "zig-runner") catch return null;
    const created = broker.call(c.arena, c.io, .POST, url, token, body, .never) catch return null;
    if (created.status.class() != .success) return null;
    const sid = (jsonString(c.arena, created.body, "sessionId") catch return null) orelse return null;
    return .{ .base = base, .sid = sid, .token = token, .token_at = token_at };
}

fn copyJit(arena: Allocator, jit: jitconfig.Jit) !jitconfig.Jit {
    const files = try arena.alloc(jitconfig.File, jit.files.len);
    for (jit.files, files) |f, *o| o.* = .{ .name = try arena.dupe(u8, f.name), .content = try arena.dupe(u8, f.content) };
    return .{ .runner_id = jit.runner_id, .runner_name = try arena.dupe(u8, jit.runner_name), .files = files };
}

/// The pool's work as GitHub's runner scale set (`RUNNER_SCALE_SET`, #231): `poolWith`'s serving,
/// whose runners take their JIT configs from the listener, and whose listener runs beside them.
const ScaleSetServing = struct {
    l: *Listener,

    /// Before the runners start: the listener's place at the gate, and its task.
    pub fn start(s: ScaleSetServing, memory: ?*admission.Admission) !void {
        return s.l.start(memory);
    }

    /// One runner of the pool (`Listener.serveSlot`).
    pub fn run(s: ScaleSetServing, c: Runner, index: usize) Exit {
        return s.l.serveSlot(c, index);
    }

    /// Once every runner has stopped: the listener's own exit, its session deleted.
    pub fn stop(s: ScaleSetServing) Exit {
        return s.l.stop();
    }
};

/// One listener per process for a runner scale set (#231). It holds the scale set's message
/// session and is told of each job before any runner has it (`JobAvailable`: its repository,
/// workflow, name, event and labels). Each job offered joins a line ordered by priority
/// (`RUNNER_PRIORITY_POLICY`, then `RUNNER_PRIORITY_DEFAULT`), raised by its wait
/// (`priority.effective`), then by arrival. The memory gate decides on each in that order, with
/// what jobs of its name were learned to take (`Admission.offer`), as long as a runner of the pool
/// is idle. What fits is acquired (`acquirejobs`) and a JIT runner registered for it
/// (`generatejitconfig`), handed to an idle runner, which runs the job as on the classic path:
/// broker session, `acquirejob`, `Renewer`, `CancelWatch`, `completejob`, and the trust gate at
/// the job's start, which stays the authority. A job that does not fit is not acquired: it stays
/// in GitHub's queue, and in the line, and is offered again when memory frees (`Admission.changes`,
/// a runner done) or at each `Admission.recheck`. A job that did not fit keeps its room: one behind
/// it passes only if both fit (`Admission.Offered.ahead_mb`), so a stream of small jobs cannot
/// starve a big one, and aging brings a low one to the head.
///
/// That is older Enterprise Servers' way. github.com assigns jobs to the scale set itself, as many
/// as the capacity sent with each poll lets it (`X-ScaleSetMaxCapacity`: the jobs the pool has,
/// and how many more the gate has room for, `capacity`), and says so (`JobAssigned`) without
/// offering them first. Its statistics count the jobs assigned, running ones too: for each the pool
/// has no runner for, a JIT runner is made and handed to an idle runner (`fill`), as ARC does. Any
/// runner of the scale set may be given any of its jobs, so such a job waits at its runner's gate
/// for its own estimate, as on the classic path (#361).
pub const Listener = struct {
    c: Runner,
    /// The pool's memory gate, null without one (`RUNNER_ADMISSION=false`): every job fits.
    memory: ?*admission.Admission = null,
    client: scaleset.Client,
    /// One per runner of the pool: where it is handed its JIT runner.
    boxes: []Mailbox,
    /// The jobs offered and not acquired (`order` ranks them).
    line: [max_line]Waiting = undefined,
    line_len: usize = 0,
    /// Counts the jobs that joined the line: their arrival order.
    seq: u64 = 0,
    /// The last message handled, passed to the next poll (`lastMessageId`).
    last_id: u64 = 0,
    /// The request ids acquired lately: a message delivered again (its acknowledgement lost) does
    /// not register a second runner for a job.
    recent: [64]u64 = @splat(0),
    recent_at: usize = 0,
    /// The awake clock in ms; the aging tests move their own (as `Idle.clock`).
    clock: *const fn (std.Io) i64 = awakeMs,
    /// The listener ended (a stop, or a configuration it cannot work with): the runners stop too.
    done: std.atomic.Value(bool) = .init(false),
    exit: Exit = .done,
    future: ?std.Io.Future(void) = null,
    /// The line was full once: said once.
    line_full_told: bool = false,
    /// Jobs the service assigned to the scale set that no runner of the pool is there for yet,
    /// made by `fill`. github.com and newer Enterprise Servers do not offer jobs (`JobAvailable`)
    /// to be acquired: they assign them up to the capacity sent with each poll and say so
    /// (`JobAssigned`), and the scaling is done from the statistics (actions/scaleset#107). Set
    /// from each message's and session's `totalAssignedJobs`, less the runners out (`held`).
    owed: u32 = 0,

    /// The most jobs kept waiting at a time; beyond them a job offered is left to GitHub's queue,
    /// whose statistics still count it.
    const max_line = 256;

    const Waiting = struct {
        request_id: u64,
        key: u64,
        /// Its event is one the runner trusts (`Admission.Offered.trusted`).
        trusted: bool,
        level: priority.Level,
        seq: u64,
        since_ms: i64,
        /// Its hold was said: once per job.
        told: bool = false,
        name_buf: [64]u8 = undefined,
        name_len: u8 = 0,

        fn name(w: *const Waiting) []const u8 {
            return w.name_buf[0..w.name_len];
        }
    };

    /// One runner's place: idle, handed a JIT runner, or running it.
    const Mailbox = struct {
        state: std.atomic.Value(State) = .init(.idle),
        /// Holds `jit` while the runner has it.
        arena: std.heap.ArenaAllocator,
        jit: jitconfig.Jit = undefined,
        /// The job it was registered for, whose reservation goes when its cycle ends if no runner
        /// took it (`Gate.take`); 0 for a runner made for a job the service assigned (`fill`).
        request_id: u64 = 0,
        /// The JIT runner's name, the listener's own copy (the runner resets `arena` as it goes
        /// idle): a `JobCompleted` that names it says its job is done (`finished`).
        name_buf: [256]u8 = undefined,
        name_len: u16 = 0,
        /// The service said its job completed, though the runner may still be finishing it: it
        /// counts no more against the jobs assigned (`held`). The listener's alone.
        finished: bool = false,

        const State = enum(u8) { idle, handed, busy };

        fn runnerName(b: *const Mailbox) []const u8 {
            return b.name_buf[0..b.name_len];
        }
    };

    fn awakeMs(io: std.Io) i64 {
        return std.Io.Clock.awake.now(io).toMilliseconds();
    }

    /// A listener for a pool of `n` runners, in `c`'s arena (the process's).
    pub fn create(c: Runner, n: u32) !*Listener {
        const l = try c.arena.create(Listener);
        l.* = .{
            .c = c,
            .client = .{ .io = c.io, .cfg = c.cfg },
            .boxes = try c.arena.alloc(Mailbox, n),
        };
        for (l.boxes) |*b| b.* = .{ .arena = .init(c.gpa) };
        return l;
    }

    fn start(l: *Listener, memory: ?*admission.Admission) !void {
        l.memory = memory;
        if (memory) |m| {
            const entries = try l.c.arena.alloc(admission.Admission.Pending, l.boxes.len);
            @memset(entries, .{});
            m.mu.lockUncancelable(m.io);
            m.pending = entries;
            m.mu.unlock(m.io);
        }
        l.future = try l.c.io.concurrent(run, .{l});
    }

    fn stop(l: *Listener) Exit {
        if (l.future) |*f| f.await(l.c.io);
        l.future = null;
        for (l.boxes) |*b| b.arena.deinit();
        return l.exit;
    }

    fn run(l: *Listener) void {
        defer l.done.store(true, .release);
        l.exit = l.listen() catch |e| blk: {
            if (e == error.Canceled) break :blk .done;
            // Said already, with its exit (`renew`).
            if (e == error.ScaleSetSessionLost) break :blk l.exit;
            sayLine(l.c, .err, "scale_set_listener_stopped", "err={t}", .{e});
            break :blk .internal;
        };
    }

    /// Runner `index` of the pool: waits to be handed a JIT runner, runs its cycle, and is idle
    /// again, until a stop or the listener's end.
    fn serveSlot(l: *Listener, c: Runner, index: usize) Exit {
        const box = &l.boxes[index];
        var ending: ?std.Io.Future(void) = null;
        defer if (ending) |*f| f.await(c.io);
        while (true) {
            while (box.state.load(.acquire) != .handed) {
                if (stopRequested() or l.done.load(.acquire)) return .done;
                c.io.sleep(.fromMilliseconds(hold_step_ms), .awake) catch return .done;
            }
            box.state.store(.busy, .release);
            var cycle_arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer cycle_arena.deinit();
            var cc = c;
            cc.arena = cycle_arena.allocator();
            cc.ending = &ending;
            cc.next = null;
            cc.jit = box.jit;
            cc.name = box.jit.runner_name;
            const r = cycle(cc) catch |e| r: {
                if (e == error.Canceled) return .done;
                logfmt.line(c.err, .err, "runner_stopped", "err={t}", .{e}) catch |we|
                    std.log.debug("log: {t}", .{we});
                break :r Cycle{ .failed = .{ .exit = .internal } };
            };
            c.err.flush() catch |e| std.log.debug("log: {t}", .{e});
            if (c.gate) |g| {
                g.leave(false);
                _ = g.ended();
            }
            // Its job admitted, and run by another runner or by none: what it reserved goes.
            if (l.memory) |m| m.dropPending(box.request_id);
            _ = box.arena.reset(.retain_capacity);
            box.state.store(.idle, .release);
            if (r == .stopped or stopRequested()) return .done;
        }
    }

    /// The listener's life: the scale set and its session, then polls, the line and its jobs
    /// until a stop, and the session deleted at the end. A configuration GitHub refuses ends it,
    /// and the pool with it; anything else is tried again, with a growing wait (`backoffSecs`).
    fn listen(l: *Listener) !Exit {
        var scratch: std.heap.ArenaAllocator = .init(l.c.gpa);
        defer scratch.deinit();
        var failures: u32 = 0;
        // The scale set, and a session for it.
        while (true) {
            if (stopRequested()) return .done;
            _ = scratch.reset(.retain_capacity);
            var refusal: jitconfig.Refusal = .{};
            if (l.open(scratch.allocator(), &refusal)) |_| break else |e| {
                if (try l.refused(e, refusal)) |exit| return exit;
                failures += 1;
                if (!try l.wait(failures)) return .done;
            }
        }
        defer {
            var a: std.heap.ArenaAllocator = .init(l.c.gpa);
            defer a.deinit();
            if (!l.client.deleteSession(a.allocator()))
                sayLine(l.c, .warn, "scale_set_session_not_deleted", "scale_set={f}", .{
                    logfmt.q(l.c.cfg.scale_set),
                });
        }
        sayUnallocated(l.c, "listening as scale set '{s}' (id {d}) for {d} runners", .{
            l.c.cfg.scale_set, l.client.scale_set_id, l.boxes.len,
        });

        var in_flight: ?*Poll = null;
        defer if (in_flight) |p| p.end(l.c);
        failures = 0;
        while (!stopRequested()) {
            _ = scratch.reset(.retain_capacity);
            const arena = scratch.allocator();
            if (in_flight == null) in_flight = try Poll.start(l);
            const p = in_flight.?;
            // Until the poll is answered, or something may have made room: a runner done, a
            // reservation dropped, or the gate's recheck.
            const seen = if (l.memory) |m| m.changes() else 0;
            const idle_before = l.idleCount();
            const recheck_ms: i64 = if (l.memory) |m| m.recheck.toMilliseconds() else 5000;
            var waited_ms: i64 = 0;
            while (!p.done.load(.acquire) and !stopRequested() and waited_ms < recheck_ms and
                (if (l.memory) |m| m.changes() == seen else true) and l.idleCount() == idle_before)
            {
                try l.c.io.sleep(.fromMilliseconds(hold_step_ms), .awake);
                waited_ms += hold_step_ms;
            }
            if (stopRequested()) break;
            if (p.done.load(.acquire)) {
                in_flight = null;
                defer p.end(l.c);
                if (try l.answered(arena, p)) failures = 0 else {
                    failures += 1;
                    if (!try l.wait(failures)) break;
                }
            } else if (p.timedOut(l.c.io)) {
                in_flight = null;
                p.end(l.c);
                sayUnallocated(l.c, "scale set '{s}': no answer to a poll in {d} s; polling " ++
                    "again", .{
                    l.c.cfg.scale_set, @divTrunc(poll_timeout.nanoseconds, std.time.ns_per_s),
                });
            }
            try l.consider(arena);
        }
        return .done;
    }

    /// Finds or makes the scale set, and makes its session.
    fn open(l: *Listener, arena: Allocator, refusal: *jitconfig.Refusal) !void {
        try l.client.connect(arena, refusal);
        _ = try l.client.scaleSet(arena, l.c.cfg.scale_set, l.c.cfg.labels, refusal);
        try l.client.createSession(arena, l.c.cfg.name_prefix, refusal);
        l.last_id = 0;
        l.owe(l.client.statistics);
    }

    /// The exit for a refusal that waiting cannot change, said; null for one to try again.
    fn refused(l: *Listener, e: anyerror, refusal: jitconfig.Refusal) !?Exit {
        if (e == error.Canceled) return error.Canceled;
        var buf: [256]u8 = undefined;
        if (e == error.SessionConflict) {
            sayLine(l.c, .err, "scale_set_session_held", "scale_set={f} message={f} action={f}", .{
                logfmt.q(l.c.cfg.scale_set),
                logfmt.q(masked(l.c, &buf, refusal.message)),
                logfmt.q("another process listens as this scale set: give each pool a scale set " ++
                    "of its own (RUNNER_SCALE_SET)"),
            });
            return .config;
        }
        if (e == error.RateLimited) {
            if (!try waitOutLimit(l.c, "scale_set", refusal)) return .done;
            return null;
        }
        if (e == error.GithubRejected or e == error.ScaleSetRejected) {
            if (jitconfig.refusesCredentials(refusal.status)) {
                try sayRefused(l.c, e, refusal);
                return .github;
            }
        }
        sayLine(l.c, .warn, "scale_set_unavailable", "err={t} http={d} message={f}", .{
            e, @backingInt(refusal.status), logfmt.q(masked(l.c, &buf, refusal.message)),
        });
        return null;
    }

    /// Waits `backoffSecs(failures)`: false when a stop came first.
    fn wait(l: *Listener, failures: u32) !bool {
        try sleepOrStop(l.c.io, backoffSecs(failures) * std.time.ms_per_s);
        return !stopRequested();
    }

    /// What the poll `p` brought: a message's jobs joined the line and it acknowledged, nothing,
    /// or the session made good. False after a failure, to be waited out.
    fn answered(l: *Listener, arena: Allocator, p: *Poll) !bool {
        var refusal: jitconfig.Refusal = .{};
        const got = p.result catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.SessionExpired, error.SessionGone => return l.renew(arena, e),
            else => {
                _ = try l.refused(e, p.refusal);
                return false;
            },
        };
        const msg = got orelse return true;
        try l.absorb(arena, msg);
        // Acknowledged only now, as the Go listener does: one lost before this comes again, and
        // `absorb` and `recent` keep a job from being taken twice.
        const queue = l.client.queue_url.get();
        const token = l.client.queue_token.get();
        scaleset.deleteMessage(arena, l.c.io, queue, token, msg.id, &refusal) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.SessionExpired => return l.renew(arena, e),
            else => {
                sayLine(l.c, .warn, "scale_set_ack_failed", "message={d} err={t}", .{ msg.id, e });
                return false;
            },
        };
        l.last_id = msg.id;
        return true;
    }

    /// The session's queue token expired: refreshed; or the session is gone: a new one, from the
    /// first message again (messages already handled are not lost: the line and `recent` hold
    /// what they said).
    fn renew(l: *Listener, arena: Allocator, why: anyerror) !bool {
        var refusal: jitconfig.Refusal = .{};
        if (why == error.SessionExpired) {
            if (l.client.refreshSession(arena, &refusal)) |_| return true else |e| {
                if (e == error.Canceled) return e;
            }
        }
        sayUnallocated(l.c, "scale set '{s}': the message session expired; making a new one", .{
            l.c.cfg.scale_set,
        });
        l.client.createSession(arena, l.c.cfg.name_prefix, &refusal) catch |e| {
            if (try l.refused(e, refusal)) |exit| {
                l.exit = exit;
                return error.ScaleSetSessionLost;
            }
            return false;
        };
        l.last_id = 0;
        l.owe(l.client.statistics);
        return true;
    }

    /// A message's job messages: each job offered joins the line (once, however often the message
    /// comes), and a job GitHub completed leaves it, and the gate if it was admitted.
    fn absorb(l: *Listener, arena: Allocator, msg: scaleset.Message) !void {
        const cfg = l.c.cfg;
        const policy: priority.Policy = if (l.memory) |m| m.policy else .{};
        for (msg.jobs) |j| switch (j.kind) {
            .available => {
                if (j.request_id == 0) continue;
                if (l.find(j.request_id) != null or l.known(j.request_id)) continue;
                if (l.line_len == max_line) {
                    if (!l.line_full_told) sayUnallocated(l.c, "scale set '{s}': {d} jobs wait " ++
                        "already; more are left to GitHub's queue", .{ cfg.scale_set, max_line });
                    l.line_full_told = true;
                    continue;
                }
                const ref = scaleset.workflowFileRef(j.workflow_ref);
                const g: @import("job.zig").Github = .{
                    .repository = j.repository,
                    .ref = ref,
                    .event_name = j.event,
                    .workflow_ref = j.workflow_ref,
                };
                const w = &l.line[l.line_len];
                w.* = .{
                    .request_id = j.request_id,
                    .key = admission.jobKeyIn(
                        trust.vouches(cfg.trusted_refs, cfg.trusted_events, g),
                        j.repository,
                        j.workflow_ref,
                        j.display_name,
                    ),
                    .trusted = null ==
                        try trust.refusal(arena, cfg.trusted_refs, cfg.trusted_events, g),
                    .level = policy.resolve(.{
                        .repository = j.repository,
                        .workflow_ref = j.workflow_ref,
                        .event = j.event,
                        .ref = ref,
                        .job = j.display_name,
                    }) orelse cfg.admission_limits.priority.default,
                    .seq = l.seq,
                    .since_ms = l.clock(l.c.io),
                };
                const n = @min(j.display_name.len, w.name_buf.len);
                @memcpy(w.name_buf[0..n], j.display_name[0..n]);
                w.name_len = std.math.lossyCast(u8, n);
                l.seq += 1;
                l.line_len += 1;
            },
            .assigned => if (j.request_id == 0 or !l.known(j.request_id)) {
                const name = if (j.display_name.len > 0) j.display_name else "(not named)";
                sayUnallocated(l.c, "scale set '{s}' was assigned job '{f}' of {s}", .{
                    cfg.scale_set, logfmt.name(name), j.repository,
                });
            },
            .completed => {
                if (l.find(j.request_id)) |i| l.remove(i);
                if (l.memory) |m| m.dropPending(j.request_id);
                if (j.runner_name.len > 0) for (l.boxes) |*b| {
                    if (b.state.load(.acquire) != .idle and std.mem.eql(u8, b.runnerName(), j.runner_name))
                        b.finished = true;
                };
            },
            .started, .other => {},
        };
        if (msg.statistics) |st| l.owe(st);
    }

    /// The jobs assigned to the scale set (`st.totalAssignedJobs`) that no runner of the pool is
    /// out for: what `fill` makes runners for. Each message's statistics replace the last's.
    fn owe(l: *Listener, st: scaleset.Statistics) void {
        l.owed = st.totalAssignedJobs -| l.held();
    }

    /// A JIT runner for each job assigned that has none, while a runner is idle. Any runner of the
    /// scale set may be given any job of it, so none is made for a job by name: its runner's gate
    /// holds it until it fits (`Gate.take` finds no reservation under request 0).
    fn fill(l: *Listener, arena: Allocator) !void {
        while (l.owed > 0 and l.idleCount() > 0) {
            l.owed -= 1;
            try l.hand(arena, 0);
        }
    }

    /// The runners out (handed a JIT runner, or running it) whose job the service has not said
    /// completed: the jobs assigned to the scale set that the pool is there for.
    fn held(l: *const Listener) u32 {
        var n: u32 = 0;
        for (l.boxes) |*b| n += @intFromBool(b.state.load(.acquire) != .idle and !b.finished);
        return n;
    }

    /// What the pool can hold (`X-ScaleSetMaxCapacity`), as ARC sends it: the jobs it has, and
    /// how many more it has idle runners for and the gate room for (`Admission.roomFor`).
    fn capacity(l: *const Listener) u32 {
        const idle = l.idleCount();
        const out = l.held();
        const room = if (l.memory) |m| m.roomFor(idle, std.math.lossyCast(u32, l.boxes.len) - idle) else idle;
        return out + room;
    }

    /// Offers the line's jobs to the gate, first in line first, while a runner is idle; acquires
    /// those it admits, and hands each a JIT runner (`offerLine`). Then a runner for each job the
    /// service assigned and the pool has none for (`fill`).
    fn consider(l: *Listener, arena: Allocator) !void {
        try l.offerLine(arena);
        try l.fill(arena);
    }

    fn offerLine(l: *Listener, arena: Allocator) !void {
        var free = l.idleCount();
        if (l.line_len == 0 or free == 0) return;
        const now_ms = l.clock(l.c.io);
        const age_step = l.c.cfg.admission_limits.priority.age_step_ms;
        var order_buf: [max_line]usize = undefined;
        const order = rank(l.line[0..l.line_len], now_ms, age_step, &order_buf);
        var ids: std.ArrayList(u64) = .empty;
        var ahead_mb: u64 = 0;
        for (order) |i| {
            if (free == 0) break;
            const w = &l.line[i];
            if (l.memory) |m| switch (m.offer(.{
                .request_id = w.request_id,
                .key = w.key,
                .trusted = w.trusted,
                .ahead_mb = ahead_mb,
            })) {
                .admitted => {},
                .forced => |h| sayUnallocated(l.c, "job '{f}' is acquired without the room it " ++
                    "asks for, as nothing else runs or is about to: {f}", .{ logfmt.name(w.name()), h }),
                .held => |h| {
                    // Not this machine's to run for as long as it is drained, whatever its room.
                    if (h == .drained) break;
                    if (!w.told) sayUnallocated(l.c, "job '{f}' waits in GitHub's queue for " ++
                        "room in memory: {f}", .{ logfmt.name(w.name()), h });
                    w.told = true;
                    // The first that waits keeps its room from the ones behind it.
                    if (ahead_mb == 0)
                        ahead_mb = if (w.trusted) m.estimate(w.key) else admission.Learned.min_mb;
                    continue;
                },
                .full => break,
            };
            try ids.append(arena, w.request_id);
            free -= 1;
        }
        if (ids.items.len == 0) return;
        var refusal: jitconfig.Refusal = .{};
        const acquired = l.client.acquireJobs(arena, ids.items, &refusal) catch |e| {
            for (ids.items) |id| if (l.memory) |m| m.dropPending(id);
            if (e == error.Canceled) return e;
            if (e == error.SessionExpired) {
                _ = try l.renew(arena, e);
                return;
            }
            sayLine(l.c, .warn, "scale_set_acquire_failed", "jobs={d} err={t} http={d}", .{
                ids.items.len, e, @backingInt(refusal.status),
            });
            return;
        };
        for (ids.items) |id| {
            const i = l.find(id).?;
            if (std.mem.indexOfScalar(u64, acquired, id) == null) {
                // Another runner took it first.
                if (l.memory) |m| m.dropPending(id);
            } else {
                l.recent[l.recent_at] = id;
                l.recent_at = (l.recent_at + 1) % l.recent.len;
                sayUnallocated(l.c, "acquired job '{f}' (request {d})", .{ logfmt.name(l.line[i].name()), id });
                try l.hand(arena, id);
            }
            l.remove(i);
        }
    }

    /// Registers a JIT runner of the scale set for the acquired job `request_id` (0 for one the
    /// service assigned, `fill`), and hands it to an idle runner. One that cannot be registered
    /// gives back the job's reservation: GitHub requeues a job no runner picks up.
    fn hand(l: *Listener, arena: Allocator, request_id: u64) !void {
        var refusal: jitconfig.Refusal = .{};
        var name_buf: [256]u8 = undefined;
        const name = try runnerNameBuf(&name_buf, l.c);
        const jit = l.client.generateJit(arena, name, &refusal) catch |e| {
            if (l.memory) |m| m.dropPending(request_id);
            if (e == error.Canceled) return e;
            var buf: [256]u8 = undefined;
            const said = logfmt.q(masked(l.c, &buf, refusal.message));
            sayLine(l.c, .warn, "scale_set_runner_not_made", "request={d} err={t} http={d} " ++
                "message={f}", .{ request_id, e, @backingInt(refusal.status), said });
            return;
        };
        for (l.boxes) |*b| if (b.state.load(.acquire) == .idle) {
            b.jit = try copyJit(b.arena.allocator(), jit);
            b.request_id = request_id;
            const n = @min(jit.runner_name.len, b.name_buf.len);
            @memcpy(b.name_buf[0..n], jit.runner_name[0..n]);
            b.name_len = std.math.lossyCast(u16, n);
            b.finished = false;
            b.state.store(.handed, .release);
            return;
        };
        // `offerLine` acquired no more jobs than there were idle runners, `fill` makes one only
        // while one is idle, and only the listener hands them out.
        unreachable;
    }

    fn idleCount(l: *const Listener) u32 {
        var n: u32 = 0;
        for (l.boxes) |*b| n += @intFromBool(b.state.load(.acquire) == .idle);
        return n;
    }

    fn find(l: *const Listener, request_id: u64) ?usize {
        for (l.line[0..l.line_len], 0..) |w, i| if (w.request_id == request_id) return i;
        return null;
    }

    /// Acquired lately, or handed to a runner now.
    fn known(l: *const Listener, request_id: u64) bool {
        if (std.mem.indexOfScalar(u64, &l.recent, request_id) != null) return true;
        for (l.boxes) |*b| {
            if (b.state.load(.acquire) != .idle and b.request_id == request_id) return true;
        }
        return false;
    }

    fn remove(l: *Listener, i: usize) void {
        l.line[i] = l.line[l.line_len - 1];
        l.line_len -= 1;
    }
};

/// The indices of `line` in the order its jobs are offered: by the level each has risen to by
/// waiting since `since_ms` (`priority.effective`, one level per `age_step_ms`), highest first,
/// then by arrival. A job of any level reaches `priority.max_level` within
/// `priority.starvationBoundMs`, after which only the jobs that came before it go first.
fn rank(line: []const Listener.Waiting, now_ms: i64, age_step_ms: u32, out: []usize) []usize {
    const order = out[0..line.len];
    for (order, 0..) |*o, i| o.* = i;
    const Ctx = struct {
        line: []const Listener.Waiting,
        now_ms: i64,
        step: u32,
        fn before(ctx: @This(), x: usize, y: usize) bool {
            const a = ctx.line[x];
            const b = ctx.line[y];
            const ra = priority.effective(a.level, ctx.now_ms - a.since_ms, ctx.step);
            const rb = priority.effective(b.level, ctx.now_ms - b.since_ms, ctx.step);
            if (ra != rb) return ra > rb;
            return a.seq < b.seq;
        }
    };
    const ctx: Ctx = .{ .line = line, .now_ms = now_ms, .step = age_step_ms };
    std.mem.sort(usize, order, ctx, Ctx.before);
    return order;
}

/// One long poll of the scale set's queue, in a task of its own, so that the listener can offer
/// its line while it waits: done when answered, and given up at `poll_timeout`.
const Poll = struct {
    arena: std.heap.ArenaAllocator,
    future: std.Io.Future(void) = undefined,
    done: std.atomic.Value(bool) = .init(false),
    started_ms: i64,
    result: scaleset.Error!?scaleset.Message = null,
    refusal: jitconfig.Refusal = .{},

    fn start(l: *Listener) !*Poll {
        const p = try l.c.gpa.create(Poll);
        errdefer l.c.gpa.destroy(p);
        const now_ms = std.Io.Clock.awake.now(l.c.io).toMilliseconds();
        p.* = .{ .arena = .init(l.c.gpa), .started_ms = now_ms };
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        // Copies: a refresh may change the client's while the poll runs.
        const url = try a.dupe(u8, l.client.queue_url.get());
        const token = try a.dupe(u8, l.client.queue_token.get());
        p.future = try l.c.io.concurrent(run, .{ p, l.c.io, url, token, l.last_id, l.capacity() });
        return p;
    }

    fn run(p: *Poll, io: std.Io, url: []const u8, token: []const u8, last: u64, cap: u32) void {
        defer p.done.store(true, .release);
        const a = p.arena.allocator();
        p.result = scaleset.getMessage(a, io, url, token, last, cap, &p.refusal);
    }

    fn timedOut(p: *const Poll, io: std.Io) bool {
        const ms = std.Io.Clock.awake.now(io).toMilliseconds() - p.started_ms;
        return ms > @divTrunc(poll_timeout.nanoseconds, std.time.ns_per_ms);
    }

    /// Cancelled if it is still running, and freed.
    fn end(p: *Poll, c: Runner) void {
        p.future.cancel(c.io);
        p.arena.deinit();
        c.gpa.destroy(p);
    }
};

/// Seconds to wait after `failures` failed cycles in a row: 5, 10, 20, ... up to 5 minutes.
fn backoffSecs(failures: u32) u32 {
    if (failures == 0) return 0;
    const shift: u5 = @intCast(@min(failures - 1, 6));
    return @min(@as(u32, 5) << shift, 300);
}

const Polled = union(enum) { poll: anyerror!broker.Response, stop: void, drained: void, timeout: void };

/// How long a poll may go unanswered. The broker answers within about 50 s, with a message or
/// without one; a connection that died under the poll is never answered at all. A laptop that slept
/// for 40 minutes woke with every runner waiting on such a connection, listening as far as it knew
/// and offline as far as GitHub knew, until the runner was restarted.
pub const poll_timeout: std.Io.Duration = .fromSeconds(90);

/// One long poll for a message (it can take about 50 s), given up as soon as a stop is requested or
/// `timeout` passes, or `memory` is drained (null: not looked at): the poll runs next to watchers
/// and a timer, and whichever ends first cancels the others (a blocked read is interrupted, and its
/// connection is not reused). The cycle's cleanup then deletes the session and the registration.
fn poll(
    c: Runner,
    url: []const u8,
    token: []const u8,
    timeout: std.Io.Duration,
    memory: ?*admission.Admission,
) !Polled {
    var buf: [4]Polled = undefined;
    var sel: std.Io.Select(Polled) = .init(c.io, &buf);
    // A task that could not start must not leave the ones that did running on `buf`.
    errdefer while (sel.cancel()) |_| {};
    try sel.concurrent(.poll, pollOnce, .{ c.arena, c.io, url, token });
    try sel.concurrent(.stop, waitForStop, .{c});
    try sel.concurrent(.timeout, waitFor, .{ c.io, timeout });
    if (memory) |m| try sel.concurrent(.drained, waitForDrain, .{ c.io, m });
    // A cancel of the poll itself is passed on, not taken for a stop: `errdefer` ends the tasks.
    var first = try sel.await();
    while (sel.cancel()) |late| first = orAnswer(first, late);
    return first;
}

/// What ended a poll; for a drain or a timeout, the answer that came in the same moment, which may
/// hold a job.
fn orAnswer(first: Polled, late: Polled) Polled {
    if ((first != .drained and first != .timeout) or late != .poll) return first;
    return if (late.poll) |_| late else |_| first;
}

fn waitForDrain(io: std.Io, memory: *admission.Admission) void {
    while (!memory.isDrained()) io.sleep(.fromMilliseconds(hold_step_ms), .awake) catch return;
}

fn waitFor(io: std.Io, timeout: std.Io.Duration) void {
    io.sleep(timeout, .awake) catch {};
}

fn pollOnce(
    arena: Allocator,
    io: std.Io,
    url: []const u8,
    token: []const u8,
) anyerror!broker.Response {
    // No deadline of its own: `poll`'s timer is it.
    return broker.request(arena, io, .GET, url, null, .{ .token = token, .deadline = null, .resend = .once_more });
}

var stop_announced: std.atomic.Value(bool) = .init(false);

fn waitForStop(c: Runner) void {
    while (!stopRequested()) c.io.sleep(.fromMilliseconds(200), .awake) catch return;
    if (stop_announced.swap(true, .acq_rel)) return;
    // On the stack. (The cycle's arena would do even with the poll using it at the same time: std's
    // ArenaAllocator is thread-safe over a thread-safe gpa.)
    sayUnallocated(
        c,
        "stopping: waiting runners stop now, running jobs get {d} s to finish before they are " ++
            "cancelled (a second signal exits at once)",
        .{c.cfg.stop_grace_secs},
    );
}

/// Deletes the cycle's runner registration, trying again (after 1 s, then 2 s) when GitHub refuses
/// for now (422 right after a job, 5xx) or the request fails; a registration still left is reported
/// instead of being dropped silently. 404: already gone. GitHub's rate limit, spent, is waited out
/// (`waitOutLimit`) and is not one of the tries; a stop during that wait leaves the registration
/// to the next start's sweep (`jitconfig.staleRegistrations`).
fn removeRegistration(c: Runner, id: u64, name: []const u8) void {
    var last: []const u8 = "";
    var attempt: u32 = 0;
    while (attempt < 3) : (attempt += 1) {
        // Cancelled (the pool is going away): no more tries and nothing to report, and the cancel
        // is asked for again so the caller's next cancelation point sees it.
        if (attempt > 0)
            c.io.sleep(.fromMilliseconds(@as(i64, attempt) * 1000), .awake) catch
                return c.io.recancel();
        var refusal: jitconfig.Refusal = .{};
        const deleted = while (true) {
            const d = jitconfig.deleteRunner(c.arena, c.io, c.cfg, id, &refusal);
            if (d) |_| break d else |e| if (e != error.RateLimited) break d;
            const again = waitOutLimit(c, "runner_removal", refusal) catch return c.io.recancel();
            if (!again) break d;
        };
        if (deleted) |status| {
            const code = @backingInt(status);
            if (status.class() == .success or code == 404) return;
            last = std.fmt.allocPrint(c.arena, "HTTP {d}", .{code}) catch "HTTP error";
            if (code != 422 and status.class() != .server_error) break;
        } else |e| {
            if (e == error.Canceled) return c.io.recancel();
            last = @errorName(e);
            if (e == error.RateLimited) break;
        }
    }
    // Through the log, not `c.err`: this can run in the background while the runner's next cycle
    // writes to its own buffer.
    sayLine(c, .warn, "registration_not_removed", "name={f} id={d} err={f}", .{
        logfmt.q(name), id, logfmt.q(last),
    });
}

/// What a cycle leaves behind: its registration and, once it had one, its broker session.
const Ending = struct {
    id: u64,
    name: []const u8,
    session: ?struct { base: []const u8, sid: []const u8 } = null,
    token: []const u8 = "",
    /// The runner stays registered: one registered once from a registration token, which no
    /// credential here could register again (`Runner.registered`).
    keep: bool = false,

    fn now(e: Ending, c: Runner) void {
        if (e.session) |s| deleteSession(c, s.base, s.sid, e.token);
        if (!e.keep) removeRegistration(c, e.id, e.name);
    }
};

/// Ends a cycle: deletes its session, then its registration (GitHub removes an ephemeral runner
/// once its job completes; an idle one must be removed). In a pool this runs in the background, so
/// the next cycle registers at once instead of after both answer (0.65 s between jobs). The previous
/// cycle's ending, long finished by then, is awaited first, and `serve` awaits the last.
fn endCycle(c: Runner, e: Ending) void {
    const slot = c.ending orelse return e.now(c);
    if (slot.*) |*f| f.await(c.io);
    slot.* = null;
    slot.* = EndingTask.start(c, e) catch return e.now(c);
}

/// An `Ending` run in a task of its own. It outlives the cycle, whose arena `serve` frees, so it
/// keeps copies of what it needs in memory of its own, freed when it is done.
const EndingTask = struct {
    arena: std.heap.ArenaAllocator,
    c: Runner,
    e: Ending,

    fn start(c: Runner, e: Ending) !std.Io.Future(void) {
        const t = try c.gpa.create(EndingTask);
        errdefer c.gpa.destroy(t);
        t.arena = .init(c.gpa);
        errdefer t.arena.deinit();
        const a = t.arena.allocator();
        t.e = .{
            .id = e.id,
            .name = try a.dupe(u8, e.name),
            .token = try a.dupe(u8, e.token),
            .keep = e.keep,
            .session = if (e.session) |s|
                .{ .base = try a.dupe(u8, s.base), .sid = try a.dupe(u8, s.sid) }
            else
                null,
        };
        t.c = c;
        t.c.arena = a;
        t.c.name = t.e.name;
        t.c.ending = null;
        return c.io.concurrent(run, .{t});
    }

    fn run(t: *EndingTask) void {
        const gpa = t.c.gpa;
        t.e.now(t.c);
        t.arena.deinit();
        gpa.destroy(t);
    }
};

/// The slot's runner (#899): a saved one no other slot holds, else one registered now from
/// `RUNNER_GITHUB_REGISTRATION_TOKEN` and saved. Both are said, with where they are kept. When GitHub
/// may take the registration later, `again_ms` is set to the least wait before asking it again.
fn claimOrRegister(c: Runner, arena: Allocator, again_ms: *?i64) !registration.Claimed {
    const dir = try std.fs.path.join(arena, &.{
        try c.cfg.stateDir(arena, c.environ),
        try std.fmt.allocPrint(arena, "github-registrations-{s}", .{c.cfg.name_prefix}),
    });
    if (try registration.claim(arena, c.io, dir)) |got| {
        try say(c, "runner '{s}' (id {d}): registered before, kept in {s}", .{ got.jit.runner_name, got.jit.runner_id, dir });
        return got;
    }
    const token = c.cfg.github_registration_token;
    if (token.len == 0) {
        try logfmt.line(c.err, .err, "github_registration", "err=NoRegistrationToken dir={f} hint={f}", .{
            logfmt.q(dir),
            logfmt.q("no runner kept there is free for this slot: set RUNNER_GITHUB_REGISTRATION_TOKEN " ++
                "to a registration token (Settings, Actions, Runners, New self-hosted runner; " ++
                "an hour's) to register one"),
        });
        return error.NoRegistrationToken;
    }
    const name = try runnerName(arena, c);
    const key = registration.newKey(arena, c.io) catch |e| {
        try logfmt.line(c.err, .err, "github_registration", "err={t} hint={f}", .{
            e, logfmt.q("the runner's key is made with `openssl genpkey`: is openssl installed?"),
        });
        return e;
    };
    var refusal: jitconfig.Refusal = .{};
    const jit = registration.register(arena, c.io, c.cfg, token, name, key, &refusal) catch |e| {
        if (e == error.Canceled) return e;
        try sayRefused(c, e, refusal);
        if (e == error.RateLimited) {
            again_ms.* = refusal.limit_ms;
        } else if (if (e == error.RegistrationRefused) results.transientStatus(refusal.status) else results.neverSent(e)) again_ms.* = 0;
        return e;
    };
    const saved = registration.save(arena, c.io, dir, jit) catch |e| {
        // Registered on GitHub but not kept: it would be lost at the next start, so said with its
        // name, for its removal there.
        try logfmt.line(c.err, .err, "github_registration_not_kept", "runner={f} id={d} dir={f} err={t}", .{
            logfmt.q(jit.runner_name), jit.runner_id, logfmt.q(dir), e,
        });
        return e;
    };
    try say(c, "registered runner '{s}' (id {d}) from the registration token, kept in {s}", .{ jit.runner_name, jit.runner_id, dir });
    return saved;
}

/// A runner registered once that GitHub no longer signs in (removed in the settings, or never
/// seen online for 14 days, as GitHub removes idle self-hosted runners): nothing here can register
/// it again, so the slot says so and stops, instead of retrying for ever.
fn registrationGone(c: Runner, jit: jitconfig.Jit, status: std.http.Status) !Cycle {
    try logfmt.line(c.err, .err, "github_registration_gone", "runner={f} id={d} http={d} hint={f}", .{
        logfmt.q(jit.runner_name), jit.runner_id, @backingInt(status),
        logfmt.q("GitHub refused the runner's key: it was removed there. Delete its file from the " ++
            "registrations directory and set RUNNER_GITHUB_REGISTRATION_TOKEN to register a new one"),
    });
    return .{ .failed = .{ .exit = .github, .retry = false } };
}

/// The exit for a slot that has no runner to run as (`claimOrRegister`).
fn registrationExit(e: anyerror) Exit {
    return switch (e) {
        error.RegistrationRefused, error.RateLimited, error.PipelinesNoBroker, error.BadResponse => .github,
        error.NoRegistrationToken, error.KeyGenFailed, error.PoolNotFound => .config,
        else => .internal,
    };
}

/// One registration and at most one job.
pub fn cycle(c: Runner) !Cycle {
    var status: std.http.Status = .ok;
    var refusal: jitconfig.Refusal = .{};
    // Made while the previous job finished, when there was one (`Registering`).
    const early: ?*Registering = if (c.next) |slot| slot.* else null;
    if (c.next) |slot| slot.* = null;
    // Its session too, when it could open one.
    var opened: ?Session = null;
    const jit = if (c.jit) |j| j else if (c.registered) |j| j else if (early) |r| taken: {
        const t = try r.take(c.arena);
        opened = t.session;
        break :taken switch (t.result) {
            .pending => unreachable,
            .ok => |j| j,
            .failed => |f| return registrationFailed(c, f.err, f.refusal),
        };
    } else registerOrWait(c, jitconfig.generate, &refusal) catch |e|
        return registrationFailed(c, e, refusal);
    // Read when the cycle ends: the session once there is one, and the latest token. A session
    // taken over is the cycle's from here on, whatever happens next.
    var token: []const u8 = if (opened) |o| o.token else "";
    var session: @FieldType(Ending, "session") =
        if (opened) |o| .{ .base = o.base, .sid = o.sid } else null;
    defer endCycle(c, .{
        .id = jit.runner_id,
        .name = jit.runner_name,
        .session = session,
        .token = token,
        .keep = c.registered != null,
    });
    try say(c, "registered runner '{s}' (id {d})", .{ jit.runner_name, jit.runner_id });

    const creds = auth.parseCredentials(c.arena, jit.files) catch |e|
        return fail(c, "credentials", e);
    var token_at: i64 = undefined;
    var base: []const u8 = undefined;
    var sid: []const u8 = undefined;
    if (opened) |o| {
        token_at = o.token_at;
        base = o.base;
        sid = o.sid;
    } else {
        const settings = broker.parseSettings(c.arena, jit.files) catch |e|
            return fail(c, "runner settings", e);
        token = mintTokenRetrying(c, creds, &status) catch |e| {
            if (c.registered != null and e == error.ClientUnknown) return registrationGone(c, jit, status);
            return failHttp(c, "oauth token", e, status);
        };
        token_at = std.Io.Clock.awake.now(c.io).toSeconds();

        base = try withSlash(c.arena, settings.broker_url);
        const session_url = try std.fmt.allocPrint(c.arena, "{s}session", .{base});
        const session_body = try broker.sessionBody(c.arena, settings, "zig-runner");
        const created = broker.call(c.arena, c.io, .POST, session_url, token, session_body, .never) catch |e|
            return fail(c, "create session", e);
        if (created.status.class() != .success) return failBody(c, "create session", created);
        sid = (try jsonString(c.arena, created.body, "sessionId")) orelse
            return fail(c, "create session", error.BadResponse);
        session = .{ .base = base, .sid = sid };
    }
    try say(c, "'{s}' listening for jobs (labels: {s})", .{ c.name, c.cfg.labels });
    return listen(c, creds, base, sid, &token, &token_at);
}

/// Polls the session until a job comes, and runs it. Before each poll the runner checks that the
/// machine still has the memory for a job (`admission.zig`); when it does not, the cycle ends
/// rather than sit registered and silent, and `serve` waits for memory before registering again.
/// When only the cluster's coordinator asks it to take no job, it polls once more first
/// (`last_look`): jobs come in bursts, so GitHub may just have picked this runner for one, and would
/// give that to another only after a minute or more.
/// `token` is kept fresh for the cycle's end, which deletes the session with it.
fn listen(
    c: Runner,
    creds: auth.Credentials,
    base: []const u8,
    sid: []const u8,
    token: *[]const u8,
    token_at: *i64,
) !Cycle {
    var status: std.http.Status = .ok;
    // A scale set's job was admitted before it was acquired (`Listener`).
    const gate = if (c.jit == null) c.gate else null;
    var last = false;
    while (true) {
        if (stopRequested()) return .stopped;
        const hold = if (gate) |g| checkGate(c, g) else null;
        if (hold) |h| if (last or h != .drained) {
            holdingBack(c, gate.?, h);
            return .held;
        };
        last = hold != null;
        const now = std.Io.Clock.awake.now(c.io).toSeconds();
        if (now - token_at.* > token_refresh_secs) {
            token.* = mintTokenRetrying(c, creds, &status) catch |e|
                return failHttp(c, "oauth token refresh", e, status);
            token_at.* = now;
        }
        // Busy, on the last look: GitHub gives it what it had picked it for, and no other job.
        const url = try broker.messageUrl(c.arena, base, sid, if (last) "Busy" else "Online");
        const memory = if (gate) |g| g.pool else null;
        const polled = try if (last)
            poll(c, url, token.*, c.last_look, null)
        else
            poll(c, url, token.*, poll_timeout, memory);
        const m = switch (polled) {
            .stop => return .stopped,
            .drained => continue,
            .timeout => {
                if (last) continue;
                // Not a failure: the next poll goes out on a new connection. If the session did
                // not survive what killed this one, that poll fails and the cycle starts afresh.
                try say(c, "'{s}': no answer to a poll in {d} s; polling again", .{
                    c.name,
                    @divTrunc(poll_timeout.nanoseconds, std.time.ns_per_s),
                });
                continue;
            },
            .poll => |r| r catch |e| return fail(c, "poll", e),
        };
        if (m.status == .accepted or (m.status.class() == .success and m.body.len == 0)) continue;
        if (m.status.class() != .success) return failBody(c, "poll", m);

        const mtype = (try jsonString(c.arena, m.body, "messageType")) orelse "";
        if (!std.mem.eql(u8, mtype, "RunnerJobRequest")) {
            try say(c, "ignoring message of type '{s}'", .{mtype});
            continue;
        }
        const inner = (try jsonString(c.arena, m.body, "body")) orelse
            return fail(c, "job request", error.BadResponse);
        // The pool stopping for want of jobs as this one came: not acquired, so GitHub hands it to
        // another runner, as it does a job that comes as systemd stops the runner (`loop/idle.zig`).
        if (c.idle) |i| if (!i.begin()) {
            try say(c, "'{s}': a job came as the runner stops for idleness; leaving it to " ++
                "another runner", .{c.name});
            return .stopped;
        };
        defer if (c.idle) |i| i.end(i.now());
        // Its memory is reserved in the other runners' checks while it ramps up.
        if (c.gate) |g| g.leave(true);
        return handleJob(c, .{
            .creds = creds,
            .token = token.*,
            .token_at = token_at.*,
            .url = try broker.messageUrl(c.arena, base, sid, "Busy"),
        }, inner);
    }
}

/// `generate`, for the runner `c.name`, asked again each time GitHub answers that the token's rate
/// limit is spent, once it has reset (`waitOutLimit`): a limit shared with other tools runs out
/// for an hour at most, and a runner that stopped for it stayed stopped (2026-12-14: a pool down
/// for 8 hours, as systemd does not restart exit 2). A stop during the wait is
/// `error.RateLimited`, which `registrationFailed` takes for a stop.
fn registerOrWait(
    c: Runner,
    generate: *const @TypeOf(jitconfig.generate),
    refusal: *jitconfig.Refusal,
) !jitconfig.Jit {
    while (true) {
        refusal.* = .{};
        if (generate(c.arena, c.io, c.cfg, c.name, refusal)) |jit| return jit else |e| {
            if (e != error.RateLimited) return e;
            if (!try waitOutLimit(c, "registration", refusal.*)) return e;
        }
    }
}

/// Says that GitHub's API rate limit for the runner's token is spent, why `what` waits, and until
/// when; then waits that long (`refusal.limit_ms`, at most `Config.rate_limit_wait_max_ms`). True
/// when the wait is over, false when a stop ended it first. Through the log, as `removeRegistration`
/// is: this can run in the background. Never the permissions hint (`registrationFailed`): the
/// token may do what it asked, only not yet again.
fn waitOutLimit(c: Runner, comptime what: []const u8, refusal: jitconfig.Refusal) error{Canceled}!bool {
    const ms = @min(refusal.limit_ms.?, c.cfg.rate_limit_wait_max_ms);
    const until_ms = std.Io.Clock.real.now(c.io).toMilliseconds() +| ms;
    var msg_buf: [256]u8 = undefined;
    sayLine(c, .warn, "github_rate_limited", "what=" ++ what ++
        " http={d} until={f} wait_s={d} message={f} action={f}", .{
        @backingInt(refusal.status),
        logfmt.q(timefmt.isoTime(c.arena, until_ms) catch "?"),
        @divTrunc(ms + std.time.ms_per_s - 1, std.time.ms_per_s),
        logfmt.q(masked(c, &msg_buf, refusal.message)),
        logfmt.q("GitHub's API rate limit for the token is spent (other tools using it count " ++
            "too): the runner waits for it to reset, then asks again"),
    });
    try sleepOrStop(c.io, std.math.lossyCast(u32, ms));
    return !stopRequested();
}

/// Why the runner could not be registered, with what the token must allow when GitHub refused it.
/// Rejected credentials or scope will be rejected again; anything else may be transient. GitHub's
/// rate limit is neither: `registerOrWait` waits it out, and only a stop ends that wait.
fn registrationFailed(
    c: Runner,
    e: anyerror,
    refusal: jitconfig.Refusal,
) !Cycle {
    // The slot was cancelled (`serve`'s pool): not a failure to retry.
    if (e == error.Canceled) return error.Canceled;
    // Stopped while waiting for the rate limit to reset: a stop, not a refusal.
    if (e == error.RateLimited) return .stopped;
    try sayRefused(c, e, refusal);
    const fatal = switch (@backingInt(refusal.status)) {
        401, 403, 404, 422 => true,
        else => false,
    };
    return .{ .failed = .{ .exit = .github, .retry = !fatal } };
}

/// GitHub's refusal to register a runner, said on `c.err`, with what the token must allow when
/// that is the reason. Also said when the start's list of registrations is refused for the
/// credentials (`main.checkThenWarm`): the runner then stops before registering, as it would on it.
pub fn sayRefused(c: Runner, e: anyerror, refusal: jitconfig.Refusal) !void {
    const status = refusal.status;
    var err_buf: [128]u8 = undefined;
    var msg_buf: [1024]u8 = undefined;
    try logfmt.line(c.err, .err, "github_registration", "err={f} http={d} message={f}", .{
        logfmt.q(masked(c, &err_buf, @errorName(e))),
        @backingInt(status),
        logfmt.q(masked(c, &msg_buf, refusal.message)),
    });
    if (@backingInt(status) == 403 or @backingInt(status) == 404)
        try logfmt.line(c.err, .err, "github_registration_hint", "hint={f}", .{logfmt.q(
            "GH_TOKEN, or the GitHub App, must be able to manage " ++
                "self-hosted runners of GH_SCOPE: \"Administration: read and write\" on the " ++
                "repository (\"Self-hosted runners: read and write\" for an organization), " ++
                "or a classic token with repo (admin:org)",
        )});
}

/// `url` with one trailing slash, so paths can be appended to it.
fn withSlash(arena: Allocator, url: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, url, "/")) return url;
    return std.fmt.allocPrint(arena, "{s}/", .{url});
}

/// Ends the broker session; best effort, on the way out.
fn deleteSession(c: Runner, base: []const u8, sid: []const u8, token: []const u8) void {
    const url = std.fmt.allocPrint(c.arena, "{s}session?sessionId={s}", .{ base, sid }) catch "";
    _ = broker.call(c.arena, c.io, .DELETE, url, token, null, .once_more) catch |e| {
        // Cancelled: not a failure to report, and asked for again for the caller to see.
        if (e == error.Canceled) return c.io.recancel();
        logfmt.warn("broker_session_not_deleted", "err={t}", .{e});
    };
}

/// `prefix` (`RUNNER_NAME_PREFIX`) as a file name: letters, digits, `_`, `-` and `.` as they are,
/// anything else as `_`, and "zig" for an empty one, so no prefix can name a path elsewhere.
fn poolFileName(arena: Allocator, prefix: []const u8) ![]const u8 {
    if (prefix.len == 0) return "zig";
    const out = try arena.dupe(u8, prefix);
    for (out) |*ch| {
        if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_' and ch.* != '-' and ch.* != '.') ch.* = '_';
    }
    if (out[0] == '.') out[0] = '_';
    return out;
}

test "the memory gate's file is the pool's own, and its name cannot leave the directory" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expectEqualStrings("zig-ci", try poolFileName(arena, "zig-ci"));
    try std.testing.expectEqualStrings("pibench", try poolFileName(arena, "pibench"));
    try std.testing.expectEqualStrings("_._x_y", try poolFileName(arena, "../x/y"));
    try std.testing.expectEqualStrings("_hidden", try poolFileName(arena, ".hidden"));
    try std.testing.expectEqualStrings("zig", try poolFileName(arena, ""));
}

test "backoffSecs doubles from 5s up to 5 minutes" {
    try std.testing.expectEqual(@as(u32, 5), backoffSecs(1));
    try std.testing.expectEqual(@as(u32, 10), backoffSecs(2));
    try std.testing.expectEqual(@as(u32, 160), backoffSecs(6));
    try std.testing.expectEqual(@as(u32, 300), backoffSecs(7));
    try std.testing.expectEqual(@as(u32, 300), backoffSecs(1000));
}

/// A runner for tests that make requests but run no job: its log lines go to `log`.
pub fn testRunner(arena: Allocator, log: *sink.LogSink, err: *std.Io.Writer, cfg: *Config) Runner {
    // Empty: what a test's runner reads of it (a rootless runner's tools for services, on PATH)
    // is then not found.
    const environ = arena.create(std.process.Environ.Map) catch @panic("out of memory");
    environ.* = .init(arena);
    return .{
        .arena = arena,
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .environ = environ,
        .cfg = cfg,
        .log = log,
        .err = err,
        .secrets = &.{},
        .name = "t",
    };
}

const FakeGitHub = struct {
    var removed: ?u64 = null;

    fn generate(arena: Allocator, _: std.Io, _: *const Config, name: []const u8, _: *jitconfig.Refusal) jitconfig.Error!jitconfig.Jit {
        const files = try arena.alloc(jitconfig.File, 1);
        files[0] = .{ .name = ".runner", .content = try arena.dupe(u8, "{\"agentId\": 7}") };
        return .{ .runner_id = 7, .runner_name = try arena.dupe(u8, name), .files = files };
    }

    fn refuse(_: Allocator, _: std.Io, _: *const Config, _: []const u8, refusal: *jitconfig.Refusal) jitconfig.Error!jitconfig.Jit {
        refusal.* = .{ .status = .forbidden, .message = "no" };
        return error.GithubRejected;
    }

    fn remove(_: Runner, id: u64, _: []const u8) void {
        removed = id;
        removes += 1;
    }

    // Sessions: opened in the background (`open`), or not (`noSession`); each deletion counted.
    var opens: u32 = 0;
    var removes: u32 = 0;
    var deletes: u32 = 0;
    var deleted_sid: [16]u8 = undefined;
    var deleted_len: usize = 0;

    fn reset() void {
        removed = null;
        opens = 0;
        removes = 0;
        deletes = 0;
        deleted_len = 0;
    }

    fn open(c: Runner, jit: jitconfig.Jit) ?Session {
        opens += 1;
        const sid = std.fmt.allocPrint(c.arena, "s-{d}", .{jit.runner_id}) catch return null;
        return .{ .base = "https://broker.test/", .sid = sid, .token = "tok", .token_at = 42 };
    }

    fn noSession(_: Runner, _: jitconfig.Jit) ?Session {
        opens += 1;
        return null;
    }

    fn delete(_: Runner, _: []const u8, sid: []const u8, _: []const u8) void {
        deletes += 1;
        deleted_len = @min(sid.len, deleted_sid.len);
        @memcpy(deleted_sid[0..deleted_len], sid[0..deleted_len]);
    }

    const calls: Registering.Calls = .{ .generate = generate, .remove = remove, .open = open, .delete = delete };
};

test "the next registration, made while a job finishes, is taken over, or removed when unused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .name_prefix = "r" };
    const c = testRunner(a.allocator(), &log, &w, &cfg);

    // Taken over: copied into the cycle's arena, and the background task's memory freed (the
    // testing allocator would report it otherwise). Its session too, which is the cycle's to
    // delete from then on: nothing is deleted or removed here.
    FakeGitHub.reset();
    const r = try Registering.startWith(c, FakeGitHub.calls);
    const name = try a.allocator().dupe(u8, r.name);
    const taken = try r.take(a.allocator());
    const got = taken.result.ok;
    try std.testing.expectEqual(@as(u64, 7), got.runner_id);
    try std.testing.expectEqualStrings(name, got.runner_name);
    try std.testing.expect(std.mem.startsWith(u8, got.runner_name, "r-"));
    try std.testing.expectEqualStrings("{\"agentId\": 7}", got.files[0].content);
    const s = taken.session.?;
    try std.testing.expectEqualStrings("s-7", s.sid);
    try std.testing.expectEqualStrings("https://broker.test/", s.base);
    try std.testing.expectEqualStrings("tok", s.token);
    try std.testing.expectEqual(@as(i64, 42), s.token_at);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.deletes);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.removes);

    // Never used (the runner stopped): its session deleted, then its registration removed, once
    // each, as an idle registration must be.
    FakeGitHub.reset();
    const unused = try Registering.startWith(c, FakeGitHub.calls);
    unused.discard(c);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.deletes);
    try std.testing.expectEqualStrings("s-7", FakeGitHub.deleted_sid[0..FakeGitHub.deleted_len]);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.removes);
    try std.testing.expectEqual(@as(?u64, 7), FakeGitHub.removed);

    // Refused: the cycle gets GitHub's answer, as if it had registered itself; no session is
    // opened for a runner that does not exist.
    FakeGitHub.reset();
    var refusing = FakeGitHub.calls;
    refusing.generate = FakeGitHub.refuse;
    const refused = try Registering.startWith(c, refusing);
    const f = (try refused.take(a.allocator())).result.failed;
    try std.testing.expectEqual(error.GithubRejected, f.err);
    try std.testing.expectEqual(std.http.Status.forbidden, f.refusal.status);
    try std.testing.expectEqualStrings("no", f.refusal.message);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.opens);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.deletes + FakeGitHub.removes);
}

test "a session the next registration could not open is left to the cycle, and never deleted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .name_prefix = "r" };
    const c = testRunner(a.allocator(), &log, &w, &cfg);
    var calls = FakeGitHub.calls;
    calls.open = FakeGitHub.noSession;

    // Taken over without one: the cycle opens it itself, as it did before.
    FakeGitHub.reset();
    const r = try Registering.startWith(c, calls);
    const taken = try r.take(a.allocator());
    try std.testing.expect(taken.result == .ok);
    try std.testing.expect(taken.session == null);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.opens);

    // Unused: only the registration is removed; there is no session to delete.
    FakeGitHub.reset();
    const unused = try Registering.startWith(c, calls);
    unused.discard(c);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.deletes);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.removes);
}

/// A runner whose runner-management calls go to `server` (GitHub's REST API for the repository
/// o/r), its log and errors to `w`.
const RateTest = struct {
    cfg: Config,
    log: sink.LogSink,

    fn init(t: *RateTest, arena: Allocator, server: *const @import("testing/github_testserver.zig").Server, w: *std.Io.Writer) !Runner {
        var url_buf: [64]u8 = undefined;
        t.cfg = .{
            .gh_token = "t",
            .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
            .name_prefix = "r",
            .github_api = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "")),
        };
        t.log = .{ .stdout = .{ .writer = w } };
        return testRunner(arena, &t.log, w, &t.cfg);
    }
};

test "GitHub's rate limit, spent, is waited out: the runner registers, warned, without the hint" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var t: RateTest = undefined;
    const c = try t.init(a.allocator(), &server, &w);
    // The first answer is the spent limit (2026-12-14: 403, "API rate limit exceeded for user
    // ID ..."), resetting in an hour or more; the wait is cut to nothing here.
    server.runners_limited = 1;
    t.cfg.rate_limit_wait_max_ms = 0;

    const r = try cycle(c);
    const text = w.buffered();
    // Registered on the second try. The fake's registration has no credentials, so the cycle
    // fails after it, as a failure to try again: the runner does not stop.
    try std.testing.expect(std.mem.indexOf(u8, text, "registered runner 'zig-t' (id 7)") != null);
    try std.testing.expect(r == .failed and r.failed.retry);
    try std.testing.expect(std.mem.indexOf(u8, text, "warn: kind=github_rate_limited " ++
        "what=registration http=403 until=") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "message=\"API rate limit exceeded") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "github_registration") == null);
    // Two registrations asked for, and the one made removed at the cycle's end.
    try std.testing.expectEqual(@as(u32, 3), server.runners.load(.acquire));
}

test "a registration refused without a rate limit's signs stops the runner, with the hint" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var t: RateTest = undefined;
    const c = try t.init(a.allocator(), &server, &w);
    server.runners_refuse = true;

    const r = try cycle(c);
    const text = w.buffered();
    try std.testing.expect(r == .failed and !r.failed.retry and r.failed.exit == .github);
    try std.testing.expect(std.mem.indexOf(u8, text, "error: kind=github_registration " ++
        "err=GithubRejected http=403") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "kind=github_registration_hint") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "github_rate_limited") == null);
    try std.testing.expectEqual(@as(u32, 1), server.runners.load(.acquire));
}

test "a stop ends the wait for GitHub's rate limit: the runner stops, nothing refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var t: RateTest = undefined;
    const c = try t.init(a.allocator(), &server, &w);
    // Limited for good, and the wait not shortened: an hour, unless the stop ends it.
    server.runners_limited = 100;

    const Stopper = struct {
        fn run(i: std.Io, s: *const @import("testing/github_testserver.zig").Server) void {
            while (s.runners.load(.acquire) == 0) i.sleep(.fromMilliseconds(1), .awake) catch return;
            stop_signals.store(1, .release);
        }
    };
    stop_signals.store(0, .release);
    defer stop_signals.store(0, .release);
    var stopper = try io.concurrent(Stopper.run, .{ io, &server });
    defer stopper.cancel(io);

    const r = try cycle(c);
    const text = w.buffered();
    try std.testing.expect(r == .stopped);
    try std.testing.expect(std.mem.indexOf(u8, text, "kind=github_rate_limited what=registration") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "github_registration") == null);
    try std.testing.expectEqual(@as(u32, 1), server.runners.load(.acquire));
}

test "a removal that meets GitHub's rate limit waits it out, and is not reported left behind" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var t: RateTest = undefined;
    const c = try t.init(a.allocator(), &server, &w);
    // More times than a removal tries: the waits are not tries.
    server.runners_limited = 4;
    t.cfg.rate_limit_wait_max_ms = 0;

    removeRegistration(c, 7, "zig-t");
    const text = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, text, "kind=github_rate_limited what=runner_removal") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "registration_not_removed") == null);
    try std.testing.expectEqual(@as(u32, 5), server.runners.load(.acquire));
}

test "a registration made as the runner stops opens no session, and is removed once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .name_prefix = "r" };
    const c = testRunner(a.allocator(), &log, &w, &cfg);

    FakeGitHub.reset();
    stop_signals.store(1, .release);
    defer stop_signals.store(0, .release);
    const r = try Registering.startWith(c, FakeGitHub.calls);
    // As `serve` ends on a stop: what no cycle took is discarded.
    r.discard(c);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.opens);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.deletes);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.removes);
}

test "a runner short of memory stops asking for jobs, and asks again once memory is back" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // The broker: every poll is handed a job, whose acquirejob then answers 404.
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;
    const base = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "/broker/"));

    // The machine: plenty of memory, but under pressure (PSI) until the test says otherwise.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const thrashing = "some avg10=50.00 avg60=20.00 avg300=5.00 total=900\n";
    const calm = "some avg10=0.00 avg60=0.00 avg300=0.00 total=900\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 8388608 kB\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = thrashing });
    var slots: [1]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(io, .{}, &slots);
    memory.paths = .{
        .meminfo = try std.fs.path.join(arena, &.{ dir, "meminfo" }),
        .pressure = try std.fs.path.join(arena, &.{ dir, "pressure" }),
    };
    memory.recheck = .fromMilliseconds(10);
    var gate: admission.Gate = .{ .pool = &memory };

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var c = testRunner(arena, &log, &err, &cfg);
    c.gate = &gate;
    // A token minted now is not refreshed, so the credentials are never read.
    const creds: auth.Credentials = undefined;
    var token: []const u8 = "tok";
    var token_at = std.Io.Clock.awake.now(io).toSeconds();

    // Under pressure the cycle ends before its first poll: nothing asked, nothing counted.
    try std.testing.expectEqual(Cycle.held, try listen(c, creds, base, "s", &token, &token_at));
    try std.testing.expectEqual(@as(u32, 0), server.polls.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), memory.polling);

    // `serve` then waits, looking again every 10 ms, and still asks for nothing.
    const Waiter = struct {
        done: std.atomic.Value(bool) = .init(false),
        fn run(w: *@This(), cc: Runner, g: *admission.Gate, h: admission.Hold) anyerror!bool {
            defer w.done.store(true, .release);
            return admit(cc, g, h);
        }
    };
    var waiter: Waiter = .{};
    var waiting = try io.concurrent(Waiter.run, .{ &waiter, c, &gate, gate.check().? });
    io.sleep(.fromMilliseconds(150), .awake) catch {};
    try std.testing.expect(!waiter.done.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), server.polls.load(.acquire));

    // The pressure goes: the runner is let through and takes the job it is handed.
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = calm });
    try std.testing.expect(try waiting.await(io));
    try std.testing.expectEqual(@as(u32, 1), memory.polling);
    const r = try listen(c, creds, base, "s", &token, &token_at);
    try std.testing.expect(r == .failed);
    try std.testing.expectEqual(@as(u32, 1), server.polls.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "acquirejob") != null);
    // No longer polling, and its job reserved while it ramps up.
    try std.testing.expectEqual(@as(u32, 0), memory.polling);
    try std.testing.expect(slots[0].started_ms > std.math.minInt(i64));

    // The hold and its end were each said once, though the gate was looked at many times.
    const said = out.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "holding back"));
    try std.testing.expect(std.mem.indexOf(u8, said, "memory pressure 50.00%") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "taking jobs again"));

    // A runner held when a stop comes stops at once.
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = thrashing });
    stop_signals.store(1, .release);
    defer stop_signals.store(0, .release);
    const hold = gate.check().?;
    try std.testing.expect(!try admit(c, &gate, hold));
}

test "a held runner looks again when a reservation drops, not at its next recheck" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    // Room for one runner polling (1536 + 1024), not two.
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 3072000 kB\n" });
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(io, .{ .native_per_job_mb = 1024 }, &slots);
    memory.paths = .{
        .meminfo = try std.fs.path.join(arena, &.{ dir, "meminfo" }),
        .pressure = "/nonexistent",
    };
    // Ten minutes: far beyond the test, so that only a change can let the held runner through.
    memory.recheck = .fromSeconds(600);
    var first: admission.Gate = .{ .pool = &memory, .slot = 0 };
    var held: admission.Gate = .{ .pool = &memory, .slot = 1 };

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var c = testRunner(arena, &log, &err, &cfg);
    c.gate = &held;

    try std.testing.expect(first.check() == null);
    const hold = held.check().?;
    const Waiter = struct {
        fn run(cc: Runner, g: *admission.Gate, h: admission.Hold) anyerror!bool {
            return admit(cc, g, h);
        }
    };
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    var waiting = try io.concurrent(Waiter.run, .{ c, &held, hold });
    io.sleep(.fromMilliseconds(150), .awake) catch {};
    // The first runner is handed a job and named: it reserves its worst case still, so the held
    // runner looks again and stays held. Then the job, a short one, is over.
    first.leave(true);
    first.assigned(admission.jobKey("o/r", "o/r/.github/workflows/w.yml", "j"));
    io.sleep(.fromMilliseconds(150), .awake) catch {};
    _ = first.ended();
    try std.testing.expect(try waiting.await(io));
    const waited_ms = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
    // Woken by the change, not the recheck: the bound sits halfway to the recheck, far past what
    // a slow machine adds to a wake-up, and far short of a held runner that waited it out.
    try std.testing.expect(waited_ms < 300 * std.time.ms_per_s);
    try std.testing.expectEqual(@as(u32, 1), memory.polling);
}

test "a poll that is never answered is given up after its timeout" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    // Connections complete in the listener's backlog and are never accepted, so a request is sent
    // and nothing ever comes back: a connection that died under the poll.
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const url = try std.fmt.allocPrint(
        a.allocator(),
        "http://127.0.0.1:{d}/message",
        .{listener.socket.address.getPort()},
    );

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c = testRunner(a.allocator(), &log, &err, &cfg);

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    const r = try poll(c, url, "token", .fromMilliseconds(300), null);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try std.testing.expect(r == .timeout);
    // Not before its time; how long after is the machine's, and a poll its timeout did not end
    // would never come back at all.
    try std.testing.expect(took >= 300);
}

test "a stop signal ends a long poll in flight on the library, promptly, and the connection is not left in use" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    // The broker's /silent: the request is read and never answered, as a long poll that finds no job.
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;
    const url = server.url(&url_buf, "127.0.0.1", "/silent");

    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    const c = testRunner(a.allocator(), &log, &err, &cfg);

    stop_signals.store(0, .release);
    defer stop_signals.store(0, .release);
    const Signal = struct {
        fn after(i: std.Io, ms: i64) void {
            i.sleep(.fromMilliseconds(ms), .awake) catch return;
            stop_signals.store(1, .release);
        }
    };
    var signalling = try io.concurrent(Signal.after, .{ io, 500 });
    defer signalling.cancel(io);
    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    // A timeout that would be waited for 60 s if the stop did not end the poll.
    const r = try poll(c, url, "token", .fromSeconds(60), null);
    const took = std.Io.Clock.awake.now(io).toMilliseconds() - started;
    try std.testing.expect(r == .stop);
    // The signal came at 500 ms; a poll the stop did not end would have taken its 60 s timeout.
    try std.testing.expect(took >= 500 and took < 30_000);
    // The poll's connection was dropped with it: the next request gets one of its own and is answered.
    stop_signals.store(0, .release);
    const echo = try broker.request(c.arena, io, .GET, server.url(&url_buf, "127.0.0.1", "/echo"), null, .{ .token = "t", .deadline = .fromSeconds(5), .resend = .never });
    try std.testing.expectEqual(std.http.Status.ok, echo.status);
}

test "a drained runner polls once more before it lets go, and runs the job that comes" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const Server = @import("testing/github_testserver.zig").Server;
    var server: Server = undefined;
    try server.start();
    defer server.stop();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var c = testRunner(arena, &log, &out.writer, &cfg);
    var slots: [1]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(io, .{}, &slots);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 8388608 kB\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = "some avg10=0.00 avg60=0.00 avg300=0.00 total=900\n" });
    memory.paths = .{
        .meminfo = try std.fs.path.join(arena, &.{ dir, "meminfo" }),
        .pressure = try std.fs.path.join(arena, &.{ dir, "pressure" }),
    };
    var gate: admission.Gate = .{ .pool = &memory };
    c.gate = &gate;
    // ThreadSanitizer can freeze the process for seconds: no answer here is late.
    c.last_look = .fromSeconds(60);
    stop_signals.store(0, .release);
    const creds: auth.Credentials = undefined;
    var token: []const u8 = "tok";
    var token_at = std.Io.Clock.awake.now(io).toSeconds();
    var bufs: [3][64]u8 = undefined;
    const silent = server.url(&bufs[0], "127.0.0.1", "/silent/");
    const silent_once = server.url(&bufs[1], "127.0.0.1", "/silent-once/broker/");
    const broker_url = server.url(&bufs[2], "127.0.0.1", "/broker/");

    // GitHub had picked the runner for a job as its poll was cut (its acquirejob answers 404).
    const Drain = struct {
        fn oncePolled(m: *admission.Admission, s: *Server) void {
            while (s.silent_once.load(.acquire) == 0)
                m.io.sleep(.fromMilliseconds(5), .awake) catch return;
            m.drainUntil(std.math.maxInt(i64));
        }
    };
    var draining = try io.concurrent(Drain.oncePolled, .{ &memory, &server });
    defer draining.cancel(io);
    try std.testing.expect(try listen(c, creds, silent_once, "s", &token, &token_at) == .failed);
    try std.testing.expectEqual(@as(u32, 1), server.polls.load(.acquire));
    // The drain cut the first poll, not its timeout.
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "no answer to a poll") == null);
    // A session opened while the last job finished is asked too, though it never polled.
    try std.testing.expect(try listen(c, creds, broker_url, "s", &token, &token_at) == .failed);
    try std.testing.expectEqual(@as(u32, 2), server.polls.load(.acquire));
    // Nothing comes: it lets go.
    c.last_look = .fromMilliseconds(100);
    try std.testing.expectEqual(Cycle.held, try listen(c, creds, silent, "s", &token, &token_at));
    // Nor is a job taken that the machine has no room for.
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = "some avg10=50.00 avg60=20.00 avg300=5.00 total=900\n" });
    try std.testing.expectEqual(Cycle.held, try listen(c, creds, broker_url, "s", &token, &token_at));
    try std.testing.expectEqual(@as(u32, 2), server.polls.load(.acquire));
    // A scale set's, whose job was admitted before, polls on until the stop.
    c.jit = @as(@TypeOf(c.jit.?), undefined);
    const Stop = struct {
        fn later(i: std.Io) void {
            i.sleep(.fromMilliseconds(600), .awake) catch return;
            stop_signals.store(1, .release);
        }
    };
    defer stop_signals.store(0, .release);
    var stopping = try io.concurrent(Stop.later, .{io});
    defer stopping.cancel(io);
    try std.testing.expectEqual(Cycle.stopped, try listen(c, creds, silent, "s", &token, &token_at));
}

test "the runner registered during the last job looks once on a drain, and is removed on any other hold" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .name_prefix = "r" };
    const c = testRunner(a.allocator(), &log, &w, &cfg);
    FakeGitHub.reset();
    var next: ?*Registering = null;
    try std.testing.expect(!looksOnce(c, &next, .drained));
    next = try Registering.startWith(c, FakeGitHub.calls);
    try std.testing.expect(looksOnce(c, &next, .drained));
    try std.testing.expect(next != null);
    try std.testing.expect(!looksOnce(c, &next, .{ .pressure = .{ .now = 5000, .limit = 1000 } }));
    try std.testing.expect(next == null);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.deletes);
}

test "a job that came in the moment of a drain or a timeout is not thrown away" {
    const answered: Polled = .{ .poll = .{ .status = .ok, .body = "{}" } };
    try std.testing.expect(orAnswer(.drained, answered) == .poll);
    try std.testing.expect(orAnswer(.drained, .{ .poll = error.Canceled }) == .drained);
    try std.testing.expect(orAnswer(.timeout, answered) == .poll);
    try std.testing.expect(orAnswer(.timeout, .{ .poll = error.Canceled }) == .timeout);
    try std.testing.expect(orAnswer(.stop, answered) == .stop);
}

test "the pool logs what it trusts once at startup, and warns when prod trusts every ref" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .admission = false,
        .trusted_refs = "refs/heads/main,refs/tags/v*",
    };
    const c = testRunner(a.allocator(), &log, &w, &cfg);
    try std.testing.expectEqual(Exit.done, try pool(c, 0));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(
        u8,
        w.buffered(),
        "trusting refs refs/heads/main,refs/tags/v* and events push,workflow_dispatch",
    ));
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "WARNING") == null);

    w.end = 0;
    cfg.trusted_refs = "";
    _ = try pool(c, 0);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "trusting no ref") != null);

    w.end = 0;
    cfg.trusted_refs = "*";
    cfg.labels = "self-hosted,linux,zig,prod";
    _ = try pool(c, 0);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "trusting every ref") != null);
    const warning = "warn: kind=prod_trusts_every_ref label=prod trusted_refs=*";
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), warning) != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "image_never_updated") == null);

    w.end = 0;
    cfg.provisioned_image = .pinned;
    _ = try pool(c, 0);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "warn: kind=image_never_updated") != null);
}

/// Stands for a platform's serving: one job counted, then a scrape of the address the pool said.
const ScrapeServing = struct {
    out: *std.Io.Writer.Allocating,
    text: []const u8 = "",
    off: bool = false,

    pub fn run(s: *ScrapeServing, c: Runner, _: usize) Exit {
        s.scrape(c) catch return .config;
        return .done;
    }

    fn scrape(s: *ScrapeServing, c: Runner) !void {
        s.off = c.metrics == null;
        if (s.off) return;
        var job: metrics.Metrics.Job = .begin(c.metrics);
        defer job.end();
        const said = s.out.written();
        const at = (std.mem.indexOf(u8, said, "metrics: http://") orelse return error.NotSaid) + "metrics: http://".len;
        const end = std.mem.indexOfScalarPos(u8, said, at, '/') orelse return error.NotSaid;
        s.text = try metrics.scrapeForTest(c.arena, metrics.parseListen(said[at..end]) orelse return error.NotSaid);
    }
};

test "a pool serves its counts where RUNNER_METRICS_LISTEN says, nowhere by default, and runs on when it cannot" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var lock: sink.StdoutSink.Lock = .{ .io = std.testing.io };
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out.writer, .lock = &lock } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .admission = false,
        .prewarm = false,
        .log_spool_dir = "",
        .native_store = "/nonexistent",
        .metrics_listen = .{ .ip4 = .loopback(0) },
    };
    var err_buf: [1024]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const c = testRunner(arena, &log, &err, &cfg);
    var s: ScrapeServing = .{ .out = &out };
    try std.testing.expectEqual(Exit.done, try poolWith(c, 1, &s));
    try metrics.expectLine(s.text, "zig_runner_runners{state=\"busy\"} 1");

    // The address taken: a warning, and the pool's runners run without counting.
    const taken: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var holder = try taken.listen(std.testing.io, .{});
    defer holder.deinit(std.testing.io);
    cfg.metrics_listen = holder.socket.address;
    var held: ScrapeServing = .{ .out = &out };
    try std.testing.expectEqual(Exit.done, try poolWith(c, 1, &held));
    try std.testing.expect(held.off);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "warn: kind=metrics_not_listening address=127.0.0.1:") != null);

    cfg.metrics_listen = null;
    out.clearRetainingCapacity();
    var off: ScrapeServing = .{ .out = &out };
    try std.testing.expectEqual(Exit.done, try poolWith(c, 1, &off));
    try std.testing.expect(off.off);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "metrics:") == null);
}

test "no pre-warm when it is off, or when the runner trusts no ref" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .trusted_refs = "refs/heads/main", .prewarm = false };
    const c = testRunner(arena, &log, &out, &cfg);
    // Off: nothing made, so nothing is said.
    try std.testing.expect(try Warmer.init(c, null, 1) == null);
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
    cfg.prewarm = true;
    cfg.trusted_refs = "";
    try std.testing.expect(try Warmer.init(c, null, 1) == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "trusts no ref") != null);
}

/// `job_steps.warmNative` for the Warmer's tests: what it was asked, and the gate as it found it.
const FakeNative = struct {
    var calls: std.atomic.Value(u32) = .init(0);
    var opts: job_steps.Options = .{};
    var memory: ?*admission.Admission = null;
    var during: ?admission.Admission.Slot = null;
    var failure: ?anyerror = null;
    /// A stop comes while it builds: the seed's build was killed, and the warm returns as made.
    var stopped_during = false;
    /// How long the warm takes, and what it raises its slot's working set by, if measured.
    var took_ms: i64 = 0;
    var rose_mb: ?u64 = null;
    var image_due_in_s: ?u64 = null;

    /// It runs until `released` or a cancel, as a warm that takes minutes does.
    var block = false;
    var released: std.atomic.Value(bool) = .init(false);
    /// It is past the gate, and runs so.
    var building: std.atomic.Value(bool) = .init(false);

    fn warm(_: Allocator, io: std.Io, o: job_steps.Options, ready: job_steps.Ready, msg: *[]const u8) anyerror!job_steps.Backend.Warmed {
        _ = calls.fetchAdd(1, .acq_rel);
        opts = o;
        if (!ready.readyFn(ready.ptr)) return error.Cancelled;
        const w: *Warmer = @ptrCast(@alignCast(ready.ptr));
        w.admitted_ms -= took_ms;
        building.store(true, .release);
        defer building.store(false, .release);
        while (block and !released.load(.acquire)) {
            if (o.cancel.?.requested.load(.acquire)) return error.Cancelled;
            io.sleep(.fromMilliseconds(5), .awake) catch return error.Cancelled;
        }
        if (memory) |m| {
            const s = &m.slots[m.slots.len - 1];
            during = s.*;
            if (rose_mb) |mb| {
                s.base_mb = 600;
                s.peak_mb = 600 + mb;
            }
        }
        if (stopped_during) {
            o.cancel.?.request(1);
            return .{ .seed_failure = "its build exited 137" };
        }
        if (failure) |e| {
            msg.* = "the store is not safe";
            return e;
        }
        return .{ .image_ms = 1200, .provision_ms = 300, .seed_ms = 4000, .pulled = true, .seeds_built = 1, .image_due_in_s = image_due_in_s };
    }
};

test "the native pre-warm runs through the gate, for what a job gets, and a failure is only said" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 8388608 kB\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pressure", .data = "some avg10=0.00 avg60=0.00 avg300=0.00 total=900\n" });
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(io, .{}, &slots);
    memory.paths = .{
        .meminfo = try std.fs.path.join(arena, &.{ dir, "meminfo" }),
        .pressure = try std.fs.path.join(arena, &.{ dir, "pressure" }),
    };
    memory.recheck = .fromMilliseconds(10);

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
        .zig_seeds = &.{.{ .version = "0.17.0", .sha256 = "00" }},
    };
    const c = testRunner(arena, &log, &out, &cfg);
    const w = (try Warmer.init(c, &memory, 1)).?;
    defer w.arena.deinit();
    w.calls.warm_native = FakeNative.warm;
    FakeNative.calls.store(0, .release);
    FakeNative.memory = &memory;
    FakeNative.during = null;
    FakeNative.failure = null;

    // What `run` does: the native warm, then nothing more to wait for.
    w.run();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    // What a job is given: the runner's image and seeds, the native settings, and the warm's gate,
    // whose slot is held under the warm's own name while it runs.
    try std.testing.expectEqualStrings(job_steps.default_image, FakeNative.opts.image);
    try std.testing.expectEqual(@as(usize, 0), FakeNative.opts.warm_too.len);
    try std.testing.expectEqual(@as(usize, 1), FakeNative.opts.zig_seeds.len);
    try std.testing.expectEqualStrings("/nonexistent/native", FakeNative.opts.native.?.store);
    try std.testing.expect(FakeNative.opts.native.?.gate == &w.gate);
    try std.testing.expectEqual(admission.jobKey("", "", Warmer.job_name), FakeNative.during.?.key.?);
    try std.testing.expectEqual(@as(u32, 0), memory.polling);
    const said = "pre-warm: native store ready in ";
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), said) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "image pulled in 1200 ms, provisioned in 300 ms, Zig seeds: 1 built, 0 found in 4000 ms") != null);

    // A warm that fails takes nothing down: it is said, and the first job makes what it needs.
    out.end = 0;
    FakeNative.failure = error.StoreUnsafe;
    w.run();
    try std.testing.expectEqual(@as(u32, 2), FakeNative.calls.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "pre-warm failed (StoreUnsafe): the store is not safe; the first job makes what it needs") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), said) == null);

    // A stop while it builds kills the build: that is not said as a warm that finished.
    out.end = 0;
    FakeNative.failure = null;
    FakeNative.stopped_during = true;
    w.run();
    try std.testing.expectEqual(@as(u32, 3), FakeNative.calls.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "pre-warm: native store ready") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "was not made") == null);

    // A stop before the gate lets it through: it gives up, and says nothing of a failure.
    out.end = 0;
    FakeNative.stopped_during = false;
    w.run();
    try std.testing.expectEqual(@as(u32, 3), FakeNative.calls.load(.acquire));
}

test "the pre-warm builds the Zig seeds jobs ran without, each once, and nothing when none is wanted" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
        .zig_seeds = &.{.{ .version = "0.17.0", .sha256 = "00" }},
    };
    const c = testRunner(arena, &log, &out, &cfg);
    const w = (try Warmer.init(c, null, 1)).?;
    defer w.arena.deinit();
    defer w.seed_builds.deinit();
    w.calls.warm_native = FakeNative.warm;
    FakeNative.calls.store(0, .release);
    FakeNative.memory = null;
    FakeNative.failure = null;
    FakeNative.stopped_during = false;

    // Nothing wanted: no warm.
    w.wanted();
    try std.testing.expectEqual(@as(u32, 0), FakeNative.calls.load(.acquire));
    // Two jobs found the same seed missing (`Backend.seeds`): one build, of that seed alone, not
    // every seed the runner knows.
    w.seed_builds.want(.{ .version = "0.18.0-dev.1", .sha256 = "11" });
    w.seed_builds.want(.{ .version = "0.18.0-dev.1", .sha256 = "11" });
    w.wanted();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), FakeNative.opts.zig_seeds.len);
    try std.testing.expectEqualStrings("0.18.0-dev.1", FakeNative.opts.zig_seeds[0].version);
    // Taken: the next look has nothing to do.
    w.wanted();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    try std.testing.expect(!w.seed_builds.pending());

    // A release verified while the pool runs is built before a job wants it, once.
    var registry: @import("zig_release.zig").Registry = .{ .io = std.testing.io, .gpa = std.testing.allocator, .online = false };
    defer registry.deinit();
    cfg.zig_seed_registry = &registry;
    try registry.add(.{ .seeds = &.{.{ .version = "0.19.0", .sha256 = "22" }}, .unverified = &.{} });
    w.wanted();
    w.wanted();
    try std.testing.expectEqual(@as(u32, 2), FakeNative.calls.load(.acquire));
    try std.testing.expectEqualStrings("0.19.0", FakeNative.opts.zig_seeds[0].version);
}

test "a pre-warm that found everything in the store is not learned from: the cold warm's estimate stays" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
    };
    const c = testRunner(arena, &log, &out, &cfg);
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(std.testing.io, .{ .margin_percent = 0 }, &slots);
    memory.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    const w = (try Warmer.init(c, &memory, 1)).?;
    defer w.arena.deinit();
    w.calls.warm_native = FakeNative.warm;
    FakeNative.memory = &memory;
    FakeNative.failure = null;
    FakeNative.stopped_during = false;
    defer {
        FakeNative.took_ms = 0;
        FakeNative.rose_mb = null;
    }

    // A cold warm: 40 s, 1.3 GB.
    FakeNative.took_ms = 40 * std.time.ms_per_s;
    FakeNative.rose_mb = 1340;
    w.onceNative(.all);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "reserving 1.3 GB for it") != null);
    // Then warms that found it all made, 0.4 s and nothing raised, more of them than a name
    // keeps runs of: each still reserves the cold estimate, and none is learned.
    FakeNative.took_ms = 400;
    FakeNative.rose_mb = 0;
    for (0..admission.Learned.kept + 1) |_| {
        out.end = 0;
        w.onceNative(.all);
        try std.testing.expectEqual(@as(?u32, 1340), FakeNative.during.?.est_mb);
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "reserving") == null);
    }
    // A restart whose first warm finds it all made: nothing learned, so the warm after the store
    // is emptied reserves the worst case (`native_per_job_mb`, with nothing heavier learned).
    memory.learned = .{};
    w.onceNative(.all);
    w.onceNative(.all);
    try std.testing.expectEqual(@as(?u32, 256), FakeNative.during.?.est_mb);
}

test "the pre-warm gives way to a job that needs its memory, and goes on once the pool has no job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
    };
    const c = testRunner(arena, &log, &out, &cfg);
    // 2 GB for jobs: the warm's 1000 MB and the job's 1500 do not fit beside each other.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "meminfo", .data = "MemAvailable: 2048000 kB\n" });
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(io, .{ .margin_percent = 0, .min_available_mb = 0 }, &slots);
    memory.paths = .{
        .meminfo = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/meminfo", .{tmp.sub_path}),
        .pressure = "/nonexistent",
    };
    const warm_key = admission.jobKey("", "", Warmer.job_name);
    memory.learnForTest(warm_key, 1000);
    memory.learnForTest(1, 1500);
    const w = (try Warmer.init(c, &memory, 1)).?;
    defer w.arena.deinit();
    defer w.seed_builds.deinit();
    w.give_way_ms = 2;
    w.again_ms = 0;
    w.calls.warm_native = FakeNative.warm;
    FakeNative.calls.store(0, .release);
    FakeNative.memory = &memory;
    FakeNative.failure = null;
    FakeNative.stopped_during = false;
    FakeNative.released.store(false, .release);
    FakeNative.block = true;
    defer FakeNative.block = false;
    var job: admission.Gate = .{ .pool = &memory, .slot = 0 };

    // The build of a seed a job wanted, which would go on for ever; a job comes.
    w.seed_builds.want(.{ .version = "0.18.0-dev.1", .sha256 = "11" });
    const t = try std.Thread.spawn(.{}, Warmer.look, .{w});
    while (!FakeNative.building.load(.acquire)) try io.sleep(.fromMilliseconds(2), .awake);
    job.leave(true);
    job.assigned(1);
    try std.testing.expect(job.start() == .wait);
    t.join();
    // The warm is gone, and the job has its room.
    try std.testing.expect(job.start() == .started);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "a job waits for the memory it takes; " ++
        "it goes on once the pool has had no job for 0 s") != null);
    // Cut short, it teaches nothing, and the stop is not a stop of the pool.
    try std.testing.expectEqual(@as(u32, 1000), memory.estimate(warm_key));
    try std.testing.expect(!w.stopping());

    // Not made again beside the job, but for it to be over; then the same seed is.
    FakeNative.block = false;
    w.look();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    _ = job.ended();
    w.look();
    try std.testing.expectEqual(@as(u32, 2), FakeNative.calls.load(.acquire));
    try std.testing.expectEqualStrings("0.18.0-dev.1", FakeNative.opts.zig_seeds[0].version);
    w.look();
    try std.testing.expectEqual(@as(u32, 2), FakeNative.calls.load(.acquire));

    // A stop of the pool is not lost when a warm that gave way resets its own.
    w.stopped.store(true, .release);
    w.resetCancel();
    try std.testing.expect(w.stopping());
}

test "the image is looked at again when its update is due, without seeds, beside no job, and an hour after a failure" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
        .zig_seeds = &.{.{ .version = "0.17.0", .sha256 = "00" }},
    };
    const c = testRunner(arena, &log, &out, &cfg);
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(std.testing.io, .{ .margin_percent = 0 }, &slots);
    memory.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    const w = (try Warmer.init(c, &memory, 1)).?;
    defer w.arena.deinit();
    defer w.seed_builds.deinit();
    w.again_ms = 0;
    w.calls.warm_native = FakeNative.warm;
    FakeNative.calls.store(0, .release);
    FakeNative.memory = &memory;
    FakeNative.failure = null;
    FakeNative.stopped_during = false;
    FakeNative.image_due_in_s = 500;
    defer FakeNative.image_due_in_s = null;
    const learned = memory.estimate(admission.jobKey("", "", Warmer.job_name));

    w.run();
    try std.testing.expectEqual(@as(usize, 1), FakeNative.opts.zig_seeds.len);
    try std.testing.expect(w.look_again_s.? - w.nowS() > 400);
    w.look();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));

    // Due, but a job runs: after it.
    w.look_again_s = w.nowS();
    var job: admission.Gate = .{ .pool = &memory, .slot = 0 };
    job.leave(true);
    job.assigned(1);
    try std.testing.expect(job.start() == .started);
    w.look();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    // A seed that job wants does not wait for the image, due or cut short; nor is the image updated then.
    for ([_]?Warmer.Which{ null, .image }, 2..) |again, calls| {
        w.again = again;
        w.seed_builds.want(.{ .version = "0.18.0-dev.1", .sha256 = "11" });
        w.look();
        try std.testing.expectEqual(calls, FakeNative.calls.load(.acquire));
        try std.testing.expectEqual(@as(usize, 1), FakeNative.opts.zig_seeds.len);
        try std.testing.expect(!FakeNative.opts.update_image);
        w.look_again_s = w.nowS();
    }
    _ = job.ended();
    // It takes less than a cold warm does, which is what the gate is to remember.
    FakeNative.took_ms = 20 * std.time.ms_per_s;
    FakeNative.rose_mb = 90;
    defer {
        FakeNative.took_ms = 0;
        FakeNative.rose_mb = null;
    }
    w.look();
    try std.testing.expectEqual(@as(u32, 4), FakeNative.calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), FakeNative.opts.zig_seeds.len);
    try std.testing.expect(FakeNative.opts.update_image);
    try std.testing.expectEqual(learned, memory.estimate(admission.jobKey("", "", Warmer.job_name)));
    w.look();
    try std.testing.expectEqual(@as(u32, 4), FakeNative.calls.load(.acquire));

    // One that fails does not run again at once, nor is it the last.
    FakeNative.failure = error.StoreUnsafe;
    defer FakeNative.failure = null;
    w.look_again_s = w.nowS();
    w.look();
    w.look();
    try std.testing.expectEqual(@as(u32, 5), FakeNative.calls.load(.acquire));
    try std.testing.expect(w.look_again_s.? > w.nowS());
    try std.testing.expect(w.look_again_s.? <= w.nowS() + Warmer.failed_again_s);
}

fn releaseAfter(io: std.Io, ms: i64) void {
    io.sleep(.fromMilliseconds(ms), .awake) catch return;
    FakeNative.released.store(true, .release);
}

test "before-listen: the pool waits for the native warm, and a failure, a stop or the limit let it go on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var cfg: Config = .{
        .gh_token = "",
        .scope = undefined,
        .trusted_refs = "refs/heads/main",
        .native_store = "/nonexistent/native",
        .prewarm_before_listen = true,
    };
    const c = testRunner(arena, &log, &out, &cfg);
    const w = (try Warmer.init(c, null, 1)).?;
    defer w.arena.deinit();
    w.calls.warm_native = FakeNative.warm;
    FakeNative.calls.store(0, .release);
    FakeNative.memory = null;
    FakeNative.failure = null;
    FakeNative.stopped_during = false;
    const ready = "pre-warm: native store ready in ";
    const register = "the runners register now";

    // It does not return while the warm runs, and listening is announced only after it.
    FakeNative.block = true;
    defer FakeNative.block = false;
    FakeNative.released.store(false, .release);
    const t = try std.Thread.spawn(.{}, releaseAfter, .{ std.testing.io, 300 });
    out.end = 0;
    w.beforeListen();
    t.join();
    try std.testing.expect(FakeNative.released.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));
    try std.testing.expect(w.native_done);
    const first = std.mem.indexOf(u8, out.buffered(), "no runner registers until the native store is warm").?;
    const warm_said = std.mem.indexOf(u8, out.buffered(), ready).?;
    const listen_said = std.mem.indexOf(u8, out.buffered(), register).?;
    try std.testing.expect(first < warm_said and warm_said < listen_said);

    // `run` does not warm the native store a second time.
    w.run();
    try std.testing.expectEqual(@as(u32, 1), FakeNative.calls.load(.acquire));

    // A failed warm is said, and the pool listens.
    FakeNative.block = false;
    FakeNative.failure = error.StoreUnsafe;
    out.end = 0;
    w.beforeListen();
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "pre-warm failed (StoreUnsafe)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), register) != null);
    FakeNative.failure = null;

    // The limit abandons the warm, says so, and leaves the warmer able to go on.
    FakeNative.block = true;
    FakeNative.released.store(false, .release);
    w.before_listen_max_ms = 100;
    out.end = 0;
    w.beforeListen();
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "gave up after 0.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), register) != null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), ready) == null);
    try std.testing.expect(!w.cancel.requested.load(.acquire));

    // A stop during the warm ends the wait at once, and says neither ready nor listening.
    w.before_listen_max_ms = Warmer.before_listen_max_ms_default;
    stop_signals.store(1, .release);
    defer stop_signals.store(0, .release);
    out.end = 0;
    const t0 = std.Io.Clock.awake.now(std.testing.io).toMilliseconds();
    w.beforeListen();
    // A wait the stop did not end would be the warm's whole limit, 15 minutes.
    try std.testing.expect(std.Io.Clock.awake.now(std.testing.io).toMilliseconds() - t0 < Warmer.before_listen_max_ms_default / 2);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), ready) == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), register) == null);

    // The same when the stopped warm is done before the wait first looks (razorbill, 2026-11-08:
    // the loop was skipped and the stop was said as "ended ...; the runners register now").
    // Which of the two looks first is the scheduler's, so the case runs many times.
    FakeNative.block = false;
    for (0..200) |_| {
        out.end = 0;
        w.beforeListen();
        try std.testing.expect(std.mem.indexOf(u8, out.buffered(), register) == null);
    }
}

/// The idle tests' clock (`Idle.clock`): moved by the test, never by waiting.
var idle_test_now: std.atomic.Value(i64) = .init(0);

fn idleTestClock(_: std.Io) i64 {
    return idle_test_now.load(.acquire);
}

test "a job request that comes as the pool stops for idleness is not acquired; one before it resets the idle time" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // The broker: every poll is handed a job, whose acquirejob then answers 404.
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;
    const base = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "/broker/"));

    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &out } };
    var err_buf: [2048]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var cfg: Config = .{ .gh_token = "", .scope = undefined };
    var c = testRunner(arena, &log, &err, &cfg);
    var idle: Idle = .init(io, 15 * std.time.ms_per_min, 0);
    idle.clock = idleTestClock;
    c.idle = &idle;
    const creds: auth.Credentials = undefined;
    var token: []const u8 = "tok";
    var token_at = std.Io.Clock.awake.now(io).toSeconds();

    // A job 10 minutes in: taken (its acquire fails here, which ends it), and the idle time counts
    // from its end, not from the start.
    idle_test_now.store(10 * std.time.ms_per_min, .release);
    const r = try listen(c, creds, base, "s", &token, &token_at);
    try std.testing.expect(r == .failed);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "acquirejob") != null);
    try std.testing.expectEqual(@as(u32, 0), idle.running);
    try std.testing.expect(!idle.due(24 * std.time.ms_per_min));
    try std.testing.expect(idle.due(25 * std.time.ms_per_min));

    // Decided: the next job request is left alone, never acquired, and the runner stops.
    err.end = 0;
    const polls = server.polls.load(.acquire);
    try std.testing.expectEqual(Cycle.stopped, try listen(c, creds, base, "s", &token, &token_at));
    try std.testing.expectEqual(polls + 1, server.polls.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "acquirejob") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "leaving it to another runner") != null);
}

test "an idle pool stops after RUNNER_IDLE_EXIT, removes its registration, and exits with the idle code" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var lock: sink.StdoutSink.Lock = .{ .io = io };
    var t: RateTest = undefined;
    var c = try t.init(arena, &server, &out.writer);
    t.log.stdout.lock = &lock;
    t.cfg.admission = false;
    t.cfg.prewarm = false;
    t.cfg.log_spool_dir = "";
    var idle: Idle = .init(io, 15 * std.time.ms_per_min, 0);
    idle.clock = idleTestClock;
    idle.step_ms = 10;
    idle_test_now.store(0, .release);
    c.idle = &idle;
    stop_signals.store(0, .release);
    idle_stop.store(false, .release);
    defer idle_stop.store(false, .release);

    const Pool = struct {
        fn run(cc: Runner, code: *Exit) void {
            code.* = pool(cc, 1) catch .config;
        }
    };
    var code: Exit = .done;
    var running = try io.concurrent(Pool.run, .{ c, &code });
    defer running.cancel(io);
    // The runner registers; the fake's registration has no credentials, so its cycle fails and the
    // registration is removed, and the runner waits to try again: 2 calls.
    while (server.runners.load(.acquire) < 2) try io.sleep(.fromMilliseconds(5), .awake);
    // Not yet idle long enough: the pool runs on.
    idle_test_now.store(15 * std.time.ms_per_min - 1, .release);
    try io.sleep(.fromMilliseconds(50), .awake);
    try std.testing.expect(!stopRequested());
    // Past it: the pool stops, with no signal, and exits with the idle code.
    idle_test_now.store(15 * std.time.ms_per_min, .release);
    running.await(io);
    try std.testing.expectEqual(Exit.idle, code);
    try std.testing.expectEqual(@as(u8, 6), @backingInt(code));
    // Nothing more was registered, and nothing left registered.
    try std.testing.expectEqual(@as(u32, 2), server.runners.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), server.runner_deletes.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "idle: no job for 900 s (RUNNER_IDLE_EXIT)") != null);
}

test "a pool tells its coordinator how it is doing, and a drained one asks for no job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    // It has another machine with room, so it answers that this one is spared.
    var coordinator: cluster.TestServer = undefined;
    try coordinator.start();
    defer coordinator.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var lock: sink.StdoutSink.Lock = .{ .io = io };
    var t: RateTest = undefined;
    var c = try t.init(arena, &server, &out.writer);
    t.log.stdout.lock = &lock;
    t.cfg.prewarm = false;
    t.cfg.log_spool_dir = "";
    t.cfg.native_store = try tmp.dir.realPathFileAlloc(io, ".", arena);
    t.cfg.idle_exit_secs = 900;
    t.cfg.cluster_coordinator = coordinator.url;
    t.cfg.cluster_key_file = try cluster.testKeyFile(arena, &tmp, cluster.testKey('b', 32), 0o600);
    var idle: Idle = .init(io, 15 * std.time.ms_per_min, 0);
    idle.clock = idleTestClock;
    idle.step_ms = 10;
    idle_test_now.store(0, .release);
    c.idle = &idle;
    stop_signals.store(0, .release);
    idle_stop.store(false, .release);
    defer idle_stop.store(false, .release);

    const Pool = struct {
        fn run(cc: Runner, code: *Exit) void {
            code.* = pool(cc, 1) catch .config;
        }
    };
    var code: Exit = .done;
    var running = try io.concurrent(Pool.run, .{ c, &code });
    defer running.cancel(io);
    // Its registration has no credentials and fails, again and again, until the drain holds it back.
    while (true) {
        lock.mu.lockUncancelable(io);
        const held = std.mem.indexOf(u8, out.written(), "holding back from new jobs: the cluster's coordinator") != null;
        lock.mu.unlock(io);
        if (held) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    // Drained, it is idle, and stops for it.
    idle_test_now.store(15 * std.time.ms_per_min, .release);
    running.await(io);
    try std.testing.expectEqual(Exit.idle, code);

    // A key others may read is no key: the pool does not start.
    idle_stop.store(false, .release);
    _ = try cluster.testKeyFile(arena, &tmp, cluster.testKey('b', 32), 0o644);
    try std.testing.expectEqual(Exit.config, try pool(c, 1));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "setting=RUNNER_CLUSTER_KEY_FILE") != null);
}

test "a stop signal during an idle stop makes it an ordinary stop, so the machine stays up" {
    idle_stop.store(true, .release);
    defer idle_stop.store(false, .release);
    try std.testing.expect(stopRequested() and idleExit());
    stop_signals.store(1, .release);
    defer stop_signals.store(0, .release);
    try std.testing.expect(stopRequested() and !idleExit());
}

test "a registration made as the pool stops for idleness opens no session, and is removed once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .name_prefix = "r" };
    const c = testRunner(a.allocator(), &log, &w, &cfg);

    FakeGitHub.reset();
    idle_stop.store(true, .release);
    defer idle_stop.store(false, .release);
    const r = try Registering.startWith(c, FakeGitHub.calls);
    r.discard(c);
    try std.testing.expectEqual(@as(u32, 0), FakeGitHub.opens);
    try std.testing.expectEqual(@as(u32, 1), FakeGitHub.removes);
}

/// A scale-set pool for the listener's tests (`ScaleSetServing`), run as `poolWith` runs one but
/// with a memory gate of the test's: `n` runners, GitHub at `server` (the repository o/r), what
/// is said in `out`, each runner's errors in a buffer of its own.
const ScaleSetTest = struct {
    const testserver = @import("testing/github_testserver.zig");

    cfg: Config,
    log: sink.LogSink,
    out: std.Io.Writer.Allocating,
    lock: sink.StdoutSink.Lock,
    err_bufs: [max][1024]u8 = undefined,
    errs: [max]std.Io.Writer = undefined,
    gates: [max]admission.Gate = undefined,
    slots: [max + 1]admission.Admission.Slot = undefined,
    memory: admission.Admission = undefined,
    l: *Listener = undefined,
    exit: Exit = .done,
    running: ?std.Io.Future(void) = null,

    const max = 4;
    /// The tests' bound on waiting for an outcome: far past what any takes, and never asserted.
    const patience = 4000;

    fn init(t: *ScaleSetTest, arena: Allocator, server: *const testserver.Server) !void {
        var url_buf: [64]u8 = undefined;
        t.* = .{
            .cfg = .{
                .gh_token = "t",
                .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
                .github_api = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "")),
                .scale_set = "zig-set",
                .trusted_refs = "refs/heads/main",
                .trusted_events = "push",
            },
            .log = undefined,
            .out = .init(std.testing.allocator),
            .lock = .{ .io = std.testing.io },
        };
        t.log = .{ .stdout = .{ .writer = &t.out.writer, .lock = &t.lock } };
        stop_signals.store(0, .release);
    }

    /// A gate of the test's, whose machine has `available_mb` (`setAvailable`) and no pressure.
    fn withMemory(t: *ScaleSetTest, n: usize, dir: []const u8) void {
        t.memory = .init(std.testing.io, .{ .margin_percent = 0 }, t.slots[0 .. n + 1]);
        t.memory.recheck = .fromMilliseconds(10);
        t.memory.paths = .{ .meminfo = dir, .pressure = "/nonexistent" };
    }

    fn start(t: *ScaleSetTest, arena: Allocator, n: u32, memory: bool) !void {
        const c = testRunner(arena, &t.log, &t.out.writer, &t.cfg);
        t.l = try Listener.create(c, n);
        try t.l.start(if (memory) &t.memory else null);
        t.running = try std.testing.io.concurrent(run, .{ t, c, n, memory });
    }

    fn run(t: *ScaleSetTest, c: Runner, n: u32, memory: bool) void {
        var group: std.Io.Group = .init;
        for (0..n) |i| {
            var sc = c;
            t.errs[i] = .fixed(&t.err_bufs[i]);
            sc.err = &t.errs[i];
            if (memory) {
                t.gates[i] = .{ .pool = &t.memory, .slot = i };
                sc.gate = &t.gates[i];
            }
            group.concurrent(c.io, slotMain, .{ t.l, sc, i }) catch return;
        }
        group.await(c.io) catch |e| std.log.debug("group: {t}", .{e});
        t.exit = t.l.stop();
    }

    fn slotMain(l: *Listener, c: Runner, i: usize) void {
        _ = l.serveSlot(c, i);
    }

    /// Stops the pool as a signal does, and waits for it: its exit.
    fn stop(t: *ScaleSetTest) Exit {
        stop_signals.store(1, .release);
        if (t.running) |*f| f.await(std.testing.io);
        t.running = null;
        stop_signals.store(0, .release);
        return t.exit;
    }

    fn deinit(t: *ScaleSetTest) void {
        if (t.running != null) _ = t.stop();
        t.out.deinit();
    }

    fn said(t: *ScaleSetTest, text: []const u8) bool {
        t.lock.mu.lockUncancelable(std.testing.io);
        defer t.lock.mu.unlock(std.testing.io);
        return std.mem.indexOf(u8, t.out.written(), text) != null;
    }

    /// Waits until `ok(ctx)`, looking every 5 ms, for at most `patience` looks.
    fn eventually(ctx: anytype, comptime ok: fn (@TypeOf(ctx)) bool) !void {
        var looks: u32 = 0;
        while (!ok(ctx)) : (looks += 1) {
            if (looks == patience) return error.TestOutcomeNeverCame;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};

/// The path of the `meminfo` that `writeAvailable` writes in `tmp`.
fn meminfoIn(arena: Allocator, tmp: *const std.testing.TmpDir) ![]const u8 {
    return std.fs.path.join(arena, &.{ ".zig-cache", "tmp", &tmp.sub_path, "meminfo" });
}

fn writeAvailable(dir: std.Io.Dir, mb: u64) !void {
    var buf: [64]u8 = undefined;
    try dir.writeFile(std.testing.io, .{
        .sub_path = "meminfo",
        .data = try std.fmt.bufPrint(&buf, "MemAvailable: {d} kB\n", .{mb * 1024}),
    });
}

const FakeScale = @import("testing/github_testserver.zig").ScaleSet;

fn acquiredCount(f: *FakeScale) usize {
    return f.get("acquired_len");
}

test "a scale set's job that fits is acquired and run; a stop ends the session (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAvailable(tmp.dir, 8192);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(1, try meminfoIn(arena, &tmp));

    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":11,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main","jobDisplayName":"build",
        \\ "eventName":"push","requestLabels":["zig-set"]}]
    );
    try t.start(arena, 1, true);
    // The runner's cycle ran with the JIT runner made for the job: it said so, and removed that
    // registration at its end (the fake's has no credentials, so the job itself goes no further).
    const Done = struct {
        fn ok(s: *@import("testing/github_testserver.zig").Server) bool {
            return s.runner_deletes.load(.acquire) == 1;
        }
    };
    try ScaleSetTest.eventually(&server, Done.ok);
    var ids: [4]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{11}, fake.acquiredIds(&ids));
    try std.testing.expectEqual(@as(u32, 1), fake.get("jits"));
    try std.testing.expect(t.said("acquired job 'build' (request 11)"));
    try std.testing.expect(t.said("registered runner 'zig-"));
    try std.testing.expect(t.said("(id 101)"));
    // No runner registered the classic way: the one REST call was the removal.
    try std.testing.expectEqual(@as(u32, 1), server.runners.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fake.get("acks"));

    try std.testing.expectEqual(Exit.done, t.stop());
    try std.testing.expectEqual(@as(u32, 1), fake.get("session_deletes"));
    // Nothing is left reserved for a job no runner has.
    for (t.memory.pending) |p| try std.testing.expectEqual(@as(u64, 0), p.request_id);
}

test "a job github.com assigns the scale set (JobAssigned) gets a runner, nothing acquired (#941)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAvailable(tmp.dir, 8192);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(1, try meminfoIn(arena, &tmp));

    try t.start(arena, 1, true);
    // As github.com does: no JobAvailable, no request id, and the statistics count the job.
    fake.set("assigned", 1);
    fake.push(
        \\[{"messageType":"JobAssigned","runnerRequestId":0,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main","jobDisplayName":"build",
        \\ "eventName":"push","requestLabels":["zig-set"]}]
    );
    // A JIT runner was made, and its cycle ran and removed it at its end (the fake's has no
    // credentials, so no job comes to it).
    try ScaleSetTest.eventually(&server, struct {
        fn ok(s: *@import("testing/github_testserver.zig").Server) bool {
            return s.runner_deletes.load(.acquire) == 1;
        }
    }.ok);
    try std.testing.expect(t.said("scale set 'zig-set' was assigned job 'build' of o/r"));
    try std.testing.expect(t.said("registered runner 'zig-"));
    // The pool could take its one job: it said so with each poll.
    try std.testing.expectEqual(@as(?u32, 1), fake.get("capacity"));
    try std.testing.expectEqual(Exit.done, t.stop());
    // Nothing was acquired, and one runner made: the polls after the message brought no more.
    try std.testing.expectEqual(@as(u32, 0), fake.get("acquire_calls"));
    try std.testing.expectEqual(@as(u32, 1), fake.get("jits"));
}

test "a scale set's capacity is the room the gate has, not its idle runners (#941)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Room for one job not learned yet (256 MB natively) above the 1.5 GB floor, not two.
    try writeAvailable(tmp.dir, 1536 + 300);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(2, try meminfoIn(arena, &tmp));

    try t.start(arena, 2, true);
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return f.get("polls") > 0;
        }
    }.ok);
    // Two runners idle, room for one job.
    try std.testing.expectEqual(@as(?u32, 1), fake.get("capacity"));
    try std.testing.expectEqual(Exit.done, t.stop());
}

test "a scale set's job with no room is not acquired, and is once memory frees (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Room for one job not learned yet (256 MB natively) above the 1.5 GB floor, not two.
    try writeAvailable(tmp.dir, 1536 + 300);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(1, try meminfoIn(arena, &tmp));
    // A job runs already, in the gate's spare slot.
    var busy: admission.Gate = .{ .pool = &t.memory, .slot = 1, .warm = true };
    busy.leave(true);
    busy.assigned(admission.jobKey("o/r", "o/r/.github/workflows/other.yml", "other"));

    try t.start(arena, 1, true);
    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":21,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main","jobDisplayName":"test",
        \\ "eventName":"push"}]
    );
    const Held = struct {
        fn ok(tt: *ScaleSetTest) bool {
            return tt.said("job 'test' waits in GitHub's queue for room in memory");
        }
    };
    try ScaleSetTest.eventually(&t, Held.ok);
    // Seen, and left in GitHub's queue: nothing asked for.
    try std.testing.expectEqual(@as(u32, 0), fake.get("acquire_calls"));

    // The running job ends: its room is the waiting job's.
    _ = busy.ended();
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return acquiredCount(f) == 1;
        }
    }.ok);
    var ids: [4]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{21}, fake.acquiredIds(&ids));
    try std.testing.expectEqual(Exit.done, t.stop());
}

test "of two jobs offered to one runner the higher priority is acquired first (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeAvailable(tmp.dir, 8192);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(1, try meminfoIn(arena, &tmp));
    t.memory.policy = try priority.Policy.parse(arena, "high job=deploy*\n");

    // The low one came first, in the same message.
    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":31,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main","jobDisplayName":"lint",
        \\ "eventName":"push"},
        \\ {"messageType":"JobAvailable","runnerRequestId":32,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/cd.yml@refs/heads/main",
        \\ "jobDisplayName":"deploy",
        \\ "eventName":"push"}]
    );
    try t.start(arena, 1, true);
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return acquiredCount(f) == 2;
        }
    }.ok);
    var ids: [4]u64 = undefined;
    // One runner: one at a time, the deploy first; the lint once the runner was free again.
    try std.testing.expectEqualSlices(u64, &.{ 32, 31 }, fake.acquiredIds(&ids));
    try std.testing.expectEqual(@as(u32, 2), fake.get("acquire_calls"));
    try std.testing.expectEqual(Exit.done, t.stop());
}

test "aging brings a low job to the head of the line, so later high ones cannot starve it (#231)" {
    const step = 60 * std.time.ms_per_s;
    const W = Listener.Waiting;
    // A low job waiting since 0, and high ones that keep coming, each fresh.
    const low: W = .{
        .request_id = 1,
        .key = 0,
        .trusted = true,
        .level = priority.low,
        .seq = 0,
        .since_ms = 0,
    };
    var high = low;
    high.request_id = 2;
    high.level = priority.high;
    high.seq = 1;
    var line = [_]W{ low, high };
    var out: [2]usize = undefined;
    // Five minutes in, the low one has risen five levels: still under a high one just come.
    line[1].since_ms = 5 * step;
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, rank(&line, 5 * step, step, &out));
    // Six minutes in it is level with the next high one, and came first.
    line[1] = high;
    line[1].seq = 2;
    line[1].since_ms = 6 * step;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, rank(&line, 6 * step, step, &out));
    // Past the bound it is ahead of any job that came after it, whatever its level.
    const bound = priority.starvationBoundMs(priority.low, step).?;
    line[1] = high;
    line[1].level = priority.max_level;
    line[1].seq = 3;
    line[1].since_ms = bound;
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, rank(&line, bound, step, &out));
    // Without aging, level alone: the low one waits.
    try std.testing.expectEqualSlices(usize, &.{ 1, 0 }, rank(&line, bound, 0, &out));
}

test "an expired scale-set session is made anew, and jobs are acquired on the new one (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    try t.start(arena, 1, false);
    const Listening = struct {
        fn ok(f: *FakeScale) bool {
            return f.get("polls") > 0;
        }
    };
    try ScaleSetTest.eventually(fake, Listening.ok);
    // The service ends the session: its token is refused, and so is a refresh.
    fake.set("expired", true);
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return f.get("sessions") == 2;
        }
    }.ok);
    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":41,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main","jobDisplayName":"build",
        \\ "eventName":"push"}]
    );
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return acquiredCount(f) == 1;
        }
    }.ok);
    try std.testing.expect(t.said("the message session expired; making a new one"));
    try std.testing.expectEqual(Exit.done, t.stop());
    try std.testing.expectEqual(@as(u32, 1), fake.get("session_deletes"));
}

test "a scale set another process listens as stops the pool as a configuration error (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    server.scale.set("conflict", true);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    try t.start(arena, 2, false);
    // It ends by itself, and the runners with it.
    t.running.?.await(std.testing.io);
    t.running = null;
    try std.testing.expectEqual(Exit.config, t.exit);
    try std.testing.expect(t.said("kind=scale_set_session_held scale_set=zig-set"));
}

test "an untrusted job is acquired at the least reservation; the trust gate refuses it (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Room for 100 MB above the floor: not for a job not learned yet (256 MB natively).
    try writeAvailable(tmp.dir, 1536 + 100);
    var t: ScaleSetTest = undefined;
    try t.init(arena, &server);
    defer t.deinit();
    t.withMemory(1, try meminfoIn(arena, &tmp));

    // A pull request names the pool: acquired, not left waiting for a runner that will not come.
    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":51,"ownerName":"o","repositoryName":"r",
        \\ "jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/pull/7/merge",
        \\ "jobDisplayName":"build",
        \\ "eventName":"pull_request"}]
    );
    try t.start(arena, 1, true);
    try ScaleSetTest.eventually(fake, struct {
        fn ok(f: *FakeScale) bool {
            return acquiredCount(f) == 1;
        }
    }.ok);
    // It fit: not let through as a job that never fits would be.
    try std.testing.expect(!t.said("without the room it asks for"));
    try std.testing.expectEqual(Exit.done, t.stop());

    // At its start the trust gate, which decides, refuses it before any step: the pre-acquire
    // check only sized its reservation.
    var log: sink.LogSink = .{
        .collect = .{ .arena = arena, .io = std.testing.io, .inner = &t.log },
    };
    const job: @import("job.zig").Job = .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 51,
        .secrets = &.{},
        .steps = &.{},
        .github = .{
            .repository = "o/r",
            .ref = "refs/pull/7/merge",
            .event_name = "pull_request",
            .workflow_ref = "o/r/.github/workflows/ci.yml@refs/pull/7/merge",
        },
    };
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    var c = testRunner(arena, &t.log, &err, &t.cfg);
    c.gate = &t.gates[0];
    t.gates[0].leave(true);
    const refused = (try @import("loop/job.zig").unrunnable(c, job, &log)).?;
    try std.testing.expect(refused.set_up_failed);
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "kind=job_refused job=51") != null);
    _ = t.gates[0].ended();
}

test "a slot registers its runner once from a registration token, keeps it, never removes it, and stops when GitHub refuses it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // The runner's key is made by openssl: none here, nothing to register with.
    _ = registration.newKey(arena, io) catch return error.SkipZigTest;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var lock: sink.StdoutSink.Lock = .{ .io = io };
    var t: RateTest = undefined;
    const c = try t.init(arena, &server, &out.writer);
    t.log.stdout.lock = &lock;
    t.cfg.gh_token = "";
    t.cfg.github_registrations = true;
    t.cfg.github_registration_token = "AREGTOKEN";
    t.cfg.state_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    t.cfg.admission = false;
    t.cfg.prewarm = false;
    t.cfg.log_spool_dir = "";
    stop_signals.store(0, .release);

    // Registered and kept, once GitHub is up. Its OAuth endpoint does not know the runner, as a
    // removed one: the slot says so and stops, and nothing is removed, here or on GitHub.
    server.registration_down = 1;
    server.oauth_status = "400 Bad Request";
    server.oauth_body = "{\"error\":\"invalid_client\"}";
    try std.testing.expectEqual(Exit.github, try serve(c));
    try std.testing.expectEqual(@as(u32, 1), server.scale.get("registered"));
    try std.testing.expectEqual(@as(u32, 0), server.runner_deletes.load(.acquire));
    const text = out.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "kind=runner_retry wait_s=5 failures=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "registered runner 'r-") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "from the registration token, kept in ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "kind=github_registration_gone runner=r-") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "AREGTOKEN") == null);
    var dir = try tmp.dir.openDir(io, "github-registrations-r", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var kept: u32 = 0;
    while (try it.next(io)) |e| kept += @intFromBool(std.mem.endsWith(u8, e.name, ".json"));
    try std.testing.expectEqual(@as(u32, 1), kept);

    // The next start runs as the same runner, with no token: none is registered again.
    out.clearRetainingCapacity();
    t.cfg.github_registration_token = "";
    try std.testing.expectEqual(Exit.github, try serve(c));
    try std.testing.expectEqual(@as(u32, 1), server.scale.get("registered"));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "registered before, kept in ") != null);
    try std.testing.expectEqual(@as(u32, 0), server.runner_deletes.load(.acquire));

    // Any other refusal says nothing of the runner: it is tried again, never called removed.
    var claimed = (try registration.claim(arena, io, try tmp.dir.realPathFileAlloc(io, "github-registrations-r", arena))).?;
    defer claimed.release(io);
    var rc = c;
    rc.registered = claimed.jit;
    for ([_][2][]const u8{
        .{ "429 Too Many Requests", "" },
        .{ "408 Request Timeout", "" },
        .{ "404 Not Found", "<html>a proxy's page</html>" },
        .{ "400 Bad Request", "{\"error\":\"invalid_request\",\"error_description\":\"Current server time is 12:00\"}" },
    }) |answer| {
        server.oauth_status = answer[0];
        server.oauth_body = answer[1];
        out.clearRetainingCapacity();
        const r = try cycle(rc);
        try std.testing.expect(r == .failed and r.failed.retry);
        try std.testing.expect(std.mem.indexOf(u8, out.written(), "github_registration_gone") == null);
    }
}

test "a slot with no runner kept and no registration token stops, saying what to set" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var lock: sink.StdoutSink.Lock = .{ .io = io };
    var t: RateTest = undefined;
    const c = try t.init(arena, &server, &out.writer);
    t.log.stdout.lock = &lock;
    t.cfg.gh_token = "";
    t.cfg.github_registrations = true;
    t.cfg.state_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    t.cfg.admission = false;
    t.cfg.prewarm = false;
    try std.testing.expectEqual(Exit.config, try serve(c));
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "err=NoRegistrationToken") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "RUNNER_GITHUB_REGISTRATION_TOKEN") != null);
    try std.testing.expectEqual(@as(u32, 0), server.scale.get("registered"));
}
