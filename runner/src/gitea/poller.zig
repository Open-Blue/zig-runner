//! The Gitea and Forgejo side of the pool: register once (or find the saved registration), then
//! the runners of the pool take turns asking the instance for tasks, as `act_runner`'s and
//! forgejo-runner's `capacity` does: one registration, `RUNNER_COUNT` runners. A Forgejo fetch asks
//! for as many tasks as there are runners waiting (`taskCapacity`), and the ones beyond the first
//! go to the others. A task a runner is handed is run and reported (`run.zig`) before it asks
//! again, so a runner has one task at a time.
//!
//! The pool is GitHub's (`loop.poolWith`): the trust notice, the memory gate, the log spool and the
//! pre-warm are the same, and only what each runner does is this file's.
const std = @import("std");
const Config = @import("../config.zig").Config;
const loop = @import("../loop.zig");
const sink = @import("../sink.zig");
const redact = @import("../redact.zig");
const logfmt = @import("../logfmt.zig");
const build_version = @import("../version.zig");
const client_mod = @import("client.zig");
const state_mod = @import("state.zig");
const run = @import("run.zig");
const reach = @import("reach.zig");
const net = @import("../native/net.zig");
const uuid = @import("../uuid.zig");
const admission = @import("../admission.zig");
const pick_mod = @import("pick.zig");
const token_cmd = @import("../token_cmd.zig");
const results = @import("../github/results.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Failure = client_mod.Failure;

/// How often a runner asks, and how far the wait grows while there is nothing: `act_runner`'s
/// `fetch_interval` (2 s) and `fetch_interval_max` (60 s).
const Pace = struct {
    interval_ms: u32 = 2_000,
    max_ms: u32 = 60_000,

    fn of(cfg: *const Config) Pace {
        return .{
            .interval_ms = cfg.gitea_fetch_interval_secs *| 1000,
            .max_ms = cfg.gitea_fetch_interval_max_secs *| 1000,
        };
    }

    /// The wait after `streak` fetches in a row that found nothing or failed: the interval for the
    /// first, then doubling up to `max_ms`. `jitter` (any value) adds up to a fifth on top, so
    /// runners that started together, or all met an outage together, do not ask together; the
    /// result never passes `max_ms`.
    fn waitMs(p: Pace, streak: u32, jitter: u32) u32 {
        const shift: u5 = std.math.cast(u5, @min(streak -| 1, 16)) orelse 16;
        const grown: u64 = @min(@as(u64, p.interval_ms) << shift, p.max_ms);
        const extra: u64 = grown / 5 * jitter / std.math.maxInt(u32);
        return std.math.cast(u32, @min(grown + extra, p.max_ms)) orelse p.max_ms;
    }
};

/// What the runners of the pool share: the credentials, the pace, the instance's latest tasks
/// version, and the fetch. One runner fetches at a time, as forgejo-runner does
/// (`internal/app/poll/poller.go`): it asks for a task for itself and one for each runner waiting
/// behind it (`ready`), and the tasks the answer has for those (Forgejo's `additionalTasks`) are
/// queued for them (`queued`). A fetch that brought nothing is followed by the pace's wait, which
/// the fetching runner sleeps holding the fetch, so the pool asks once an interval whatever its
/// size, as act_runner's runners share one rate limiter.
const Shared = struct {
    client: Client,
    pace: Pace,
    /// Holds what `queued` holds.
    gpa: Allocator,
    tasks_version: std.atomic.Value(i64) = .init(0),
    /// Held by the runner fetching, through the fetch and the wait after it.
    fetching: std.Io.Mutex = .init,
    /// Runners past the memory gate and wanting a task: the one fetching and those waiting for
    /// the fetch. What a fetch asks the instance for.
    ready: std.atomic.Value(u32) = .init(0),
    /// Tasks a fetch brought for runners waiting, as their JSON text (`Fetched.additional`), each
    /// taken by the next runner to hold the fetch before it asks for more. Under `fetching`.
    queued: std.ArrayList(Queued) = .empty,
    /// Fetches in a row that found nothing or failed. Under `fetching`.
    streak: u32 = 0,
    /// The request key the next fetch is sent with (Forgejo's `x-runner-request-key`,
    /// `Client.fetchTask`), kept as forgejo-runner keeps it (`pollForClient`,
    /// `internal/app/poll/poller.go`): the same until a fetch is answered, so the fetch after one
    /// whose answer was lost is answered the tasks the instance assigned to it; a new one once an
    /// answer arrives. Under `fetching`.
    key: [36]u8 = undefined,
    /// Whether `key` has had its answer, and the next fetch makes a new one.
    key_spent: bool = true,
    /// Forgejo's job pick (`RUNNER_FORGEJO_JOB_PICK`, `pick.zig`), when it is on. Under `fetching`.
    pick: ?pick_mod.Pick = null,
    /// The runners of the pool: as many reservations as the gate may hold for jobs picked and not
    /// yet taken (`Admission.pending`, made at the first pick).
    runners: u32 = 1,
    pending: []admission.Admission.Pending = &.{},
    /// The first job the pick found waiting for room, and since when (awake clock, ms): it is said
    /// once, and once it has waited `PriorityConfig.age_step_ms` the jobs behind it leave it room
    /// (`pick.choose`).
    held_id: u64 = 0,
    held_since_ms: i64 = 0,
    /// What the job held reserves (`pick.needMb`), for which machine keeps room for it
    /// (`pick.Cluster.keepsRoom`).
    held_mb: u64 = 0,

    const Queued = struct {
        text: []u8,
        /// Taken through the idle exit (`Idle.begin`), and so to end through it.
        counted: bool,
    };

    /// A task for a runner, whether it was taken through the idle exit, and the id of the job the
    /// pick took it for (0 for none), whose reservation the runner takes (`Gate.take`).
    const Taken = struct { task: client_mod.Task, counted: bool, picked: u64 = 0 };
    const Took = union(enum) { task: Taken, none, exit: loop.Exit };

    /// Whether a fetch's answer reached the runner, read or not, which spends its request key. One
    /// that came and could not be read (a task the runner cannot take, a body past its limit) is
    /// not asked for again, as the same key would bring the same answer each time. Anything else
    /// (no answer, a cut one, a refusal, Forgejo's "request key is currently locked" among them)
    /// keeps the key, as forgejo-runner does.
    fn answered(fetched: anytype) bool {
        _ = fetched catch |e| return switch (e) {
            error.BadResponse, error.ResponseTooLarge => true,
            else => false,
        };
        return true;
    }

    fn seen(sh: *Shared, version: i64) void {
        var cur = sh.tasks_version.load(.acquire);
        while (version > cur) cur = sh.tasks_version.cmpxchgWeak(cur, version, .acq_rel, .acquire) orelse return;
    }

    /// One runner of the pool (`loop.poolWith` calls this in its task): takes a task (`take`),
    /// runs it, and takes another, until a stop is requested. A stop is noticed between calls (a
    /// call in flight ends within `Client.deadline`, 10 s at the most); one in flight is not cut,
    /// because the instance may already have given it a task, which the answer would lose. A
    /// task running when the stop comes gets `RUNNER_STOP_GRACE_SECS` and is then cancelled
    /// (`jobs.StopDeadline`).
    pub fn run(sh: *Shared, c: loop.Runner, index: usize) loop.Exit {
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        var slot: Slot = .{ .shared = sh, .c = c, .index = index };
        defer if (c.gate) |g| g.leave(false);
        while (!loop.stopRequested()) {
            // The memory gate: ask for a task only once the machine has the memory for one more.
            if (c.gate) |g| if (loop.checkGate(c, g)) |hold| {
                if (!(loop.admit(c, g, hold) catch false)) return .done;
            };
            _ = arena_state.reset(.retain_capacity);
            const arena = arena_state.allocator();
            switch (sh.take(&slot, arena)) {
                .exit => |e| return e,
                .none => {},
                .task => |t| {
                    slot.runTask(arena, t.task, t.picked);
                    if (t.counted) if (c.idle) |i| i.end(i.now());
                },
            }
        }
        return .done;
    }

    /// A task for `slot`'s runner: one a fetch queued for it, else one it fetches, for itself
    /// and for the runners waiting behind it; or none, after the pace's wait. Waits its turn
    /// first; a stop ends the wait of whoever holds the fetch within a step, and each runner then
    /// takes what was queued for it before it sees the stop.
    fn take(sh: *Shared, slot: *Slot, arena: Allocator) Took {
        const c = slot.c;
        const index = slot.index;
        _ = sh.ready.fetchAdd(1, .acq_rel);
        sh.fetching.lock(c.io) catch {
            _ = sh.ready.fetchSub(1, .acq_rel);
            return .{ .exit = .done };
        };
        defer sh.fetching.unlock(c.io);
        // Before the fetch is let go, so the next fetch does not count this runner.
        defer _ = sh.ready.fetchSub(1, .acq_rel);
        if (sh.queued.items.len > 0) {
            const q = sh.queued.orderedRemove(0);
            defer sh.gpa.free(q.text);
            const t = client_mod.parseTask(arena, q.text) catch |e| {
                // Read once already (`fetchTask`): only memory can fail it here.
                slot.tell(arena, "error: kind=gitea_task_lost runner={d} err={s}", .{ index, @errorName(e) });
                if (q.counted) if (c.idle) |i| i.cancel();
                return .none;
            };
            return .{ .task = .{ .task = t, .counted = q.counted } };
        }
        if (loop.stopRequested()) return .none;
        // The idle exit (`loop/idle.zig`): a fetch may bring a task the instance then counts as
        // this runner's, so the pool does not decide to stop while one is in flight, and once it
        // has decided, no fetch goes out. A fetch that brought nothing does not reset the idle
        // time; a task's end does.
        if (c.idle) |i| if (!i.begin()) return .{ .exit = .done };
        if (sh.pick) |*p| if (!p.off) if (c.gate) |g| switch (sh.pickOne(slot, arena, p, g)) {
            .task => |t| return .{ .task = .{ .task = t.task, .counted = c.idle != null, .picked = t.id } },
            .wait => {
                if (c.idle) |i| i.cancel();
                var jitter: [4]u8 = undefined;
                c.io.random(&jitter);
                sleepOrStop(c.io, sh.pace.waitMs(1, std.mem.readInt(u32, &jitter, .little))) catch
                    return .{ .exit = .done };
                return .none;
            },
            .fetch => {},
        };
        var failure: Failure = .{};
        const sent = sh.tasks_version.load(.acquire);
        const capacity = sh.ready.load(.acquire);
        if (sh.key_spent) uuid.v4(c.io, &sh.key);
        const fetched = sh.client.fetchTask(arena, c.io, sent, capacity, &sh.key, &failure);
        sh.key_spent = answered(fetched);
        const brought = if (fetched) |f| f.task != null else |_| false;
        if (c.idle) |i| if (!brought) i.cancel();
        if (fetched) |f| {
            // A fetch that took a task does not say the instance has no other: it answers a
            // version equal to the sender's with no assignment at all, so a version learned
            // from a task would leave the next task of the same burst (a matrix's second
            // job) unassigned until something else bumped it. Only an empty answer advances
            // the version, as it did, and a task is followed by a fetch with the old one.
            if (f.task == null) sh.seen(f.tasks_version);
            if (f.task) |t| {
                sh.streak = 0;
                if (f.additional.len > 0) {
                    slot.tell(arena, "runner {d}: the instance sent {d} tasks for {d} runner(s) " ++
                        "asking: the others are for the runners waiting", .{ index, f.additional.len + 1, capacity });
                    for (f.additional) |text| sh.enqueue(slot, arena, text);
                }
                return .{ .task = .{ .task = t, .counted = c.idle != null } };
            }
            // A newer version means tasks may have been made: ask again soon.
            sh.streak = if (f.tasks_version > sent) 0 else sh.streak +| 1;
        } else |e| switch (e) {
            error.Unauthenticated => {
                slot.tell(arena, "error: kind=gitea_runner_unknown runner={d} http={d} code={f} message={f} " ++
                    "action=\"remove its saved registration and register again with " ++
                    "RUNNER_GITEA_REGISTRATION_TOKEN\"", .{
                    index,
                    @backingInt(failure.status),
                    logfmt.q(failure.code),
                    logfmt.q(failure.message),
                });
                return .{ .exit = .github };
            },
            // Cancelled with the pool (a later runner could not start): not a failed fetch,
            // and the runner ends here instead of polling until a stop.
            error.Canceled => return .{ .exit = .done },
            else => {
                sh.streak +|= 1;
                slot.tell(arena, "warn: kind=gitea_fetch_failed runner={d} err={s} message={f} retry_ms={d}", .{
                    index,
                    @errorName(e),
                    logfmt.q(failure.message),
                    sh.pace.waitMs(sh.streak, 0),
                });
            },
        }
        var rnd: [4]u8 = undefined;
        c.io.random(&rnd);
        sleepOrStop(c.io, sh.pace.waitMs(sh.streak, std.mem.readInt(u32, &rnd, .little))) catch
            return .{ .exit = .done };
        return .none;
    }

    const Picked = union(enum) {
        /// A job the gate has room for, taken by its handle.
        task: struct { task: client_mod.Task, id: u64 },
        /// Nothing to take now (none fits, or another runner took the one chosen): look again
        /// after the pace's interval.
        wait,
        /// Fetch as without the pick: nothing waits for the runner's labels, or the look failed.
        fetch,
    };

    /// The job the jobs behind it must leave room for (0 for none): the one held, once it has
    /// waited `age_ms`. In a cluster only one machine big enough keeps room for it
    /// (`pick.Cluster.keepsRoom`), so the others go on with lighter jobs; from twice that, every
    /// machine does, in case that one is asleep or gone.
    fn keepRoomFor(cluster: ?pick_mod.Cluster, held_id: u64, held_mb: u64, waited_ms: i64, age_ms: i64) u64 {
        if (held_id == 0 or waited_ms < age_ms) return 0;
        const cl = cluster orelse return held_id;
        if (waited_ms >= age_ms *| 2 or cl.keepsRoom(held_id, held_mb)) return held_id;
        return 0;
    }

    /// Forgejo's job pick (`pick.zig`): the jobs waiting, the first the gate has room for taken by
    /// its handle. Under `fetching`.
    fn pickOne(sh: *Shared, slot: *Slot, arena: Allocator, p: *pick_mod.Pick, g: *admission.Gate) Picked {
        const c = slot.c;
        const memory = g.pool;
        sh.ensurePending(memory) catch return .fetch;
        var failure: Failure = .{};
        const now_ms = std.Io.Clock.awake.now(c.io).toMilliseconds();
        const cands = p.candidates(sh.client, arena, c.io, memory, now_ms, &failure) catch |e| {
            if (e == error.Canceled) return .wait;
            if (!p.warned) slot.tell(arena, "warn: kind=forgejo_job_pick_failed err={s} http={d} message={f} " ++
                "action=\"fetching as without RUNNER_FORGEJO_JOB_PICK until looking works again\"", .{
                @errorName(e), @backingInt(failure.status), logfmt.q(failure.message),
            });
            p.warned = true;
            return .fetch;
        };
        if (p.warned) slot.tell(arena, "forgejo job pick: looking at the waiting jobs works again", .{});
        p.warned = false;
        // None waiting: in a cluster, look again after the short wait rather than fetch, since a
        // fetch takes whatever the instance gives (its oldest job, up to the runners ready),
        // passing by the ranking, the cold delay and the room kept. In the measurement on three
        // machines, 6 of 78 jobs went that way, made between the look and the fetch.
        if (cands.len == 0) return if (p.cluster != null) .wait else .fetch;
        const age_ms = c.cfg.admission_limits.priority.age_step_ms;
        const keep = keepRoomFor(p.cluster, sh.held_id, sh.held_mb, now_ms - sh.held_since_ms, age_ms);
        var cold_delay_ms: i64 = 0;
        if (p.cluster) |cl| {
            pick_mod.rank(cands, cl.self, age_ms);
            // Capped by the age step, so a job cold everywhere is not held past it for warmth.
            cold_delay_ms = @min(cl.cold_delay_ms, age_ms);
        }
        const choice = pick_mod.choose(memory, cands, .{
            .claimed = g.claimed,
            .keep_room_for = keep,
            .cold_delay_ms = cold_delay_ms,
        });
        const first_held: ?usize = switch (choice) {
            .none => null,
            .held => |h| h.index,
            .take => |t| t.passed,
        };
        if (first_held) |i| {
            const job = cands[i].job;
            if (job.id != sh.held_id) {
                sh.held_id = job.id;
                sh.held_since_ms = now_ms;
                sh.held_mb = pick_mod.needMb(memory, cands[i]);
                if (choice == .held) slot.tell(arena, "job '{s}' waits on the instance for room in " ++
                    "memory, and is left for a runner that has it: {f}", .{ job.name, choice.held.hold });
            }
        } else sh.held_id = 0;
        const chosen = switch (choice) {
            .none, .held => return .wait,
            .take => |t| t,
        };
        const cand = cands[chosen.index];
        if (chosen.forced) |h| slot.tell(arena, "job '{s}' is taken without the room it asks for, as " ++
            "nothing else runs or is about to: {f}", .{ cand.job.name, h });
        if (sh.key_spent) uuid.v4(c.io, &sh.key);
        const got = sh.client.fetchSingleTask(arena, c.io, cand.job.handle, &sh.key, &failure);
        sh.key_spent = answered(got);
        const task = got catch |e| {
            memory.dropPending(cand.job.id);
            if (e == error.Canceled) return .wait;
            if (e == error.Rejected and std.mem.eql(u8, failure.code, "unimplemented")) {
                p.off = true;
                slot.tell(arena, "warn: kind=forgejo_job_pick_off why=\"the instance has no FetchSingleTask " ++
                    "(Forgejo 15 and later have it)\" action=\"fetching as without RUNNER_FORGEJO_JOB_PICK\"", .{});
                return .fetch;
            }
            slot.tell(arena, "warn: kind=forgejo_job_pick_take_failed job={d} err={s} message={f}", .{
                cand.job.id, @errorName(e), logfmt.q(failure.message),
            });
            return .fetch;
        } orelse {
            memory.dropPending(cand.job.id);
            slot.tell(arena, "job '{s}' was taken by another runner before this one: looking again", .{cand.job.name});
            return .wait;
        };
        slot.tell(arena, "runner {d}: picked job '{s}' (job {d}) by its handle: the memory gate has room for it " ++
            "(warm={d} seen_ms={d})", .{
            slot.index, cand.job.name, cand.job.id, @intFromBool(pick_mod.warm(memory, cand)), cand.age_ms,
        });
        return .{ .task = .{ .task = task, .id = cand.job.id } };
    }

    /// The gate's reservations for jobs picked and not yet taken, one for each runner, made once.
    fn ensurePending(sh: *Shared, memory: *admission.Admission) !void {
        if (sh.pending.len > 0) return;
        const entries = try sh.gpa.alloc(admission.Admission.Pending, sh.runners);
        @memset(entries, .{});
        memory.mu.lockUncancelable(memory.io);
        memory.pending = entries;
        memory.mu.unlock(memory.io);
        sh.pending = entries;
    }

    /// Queues a task the instance gave the pool for a runner waiting. Under `fetching`. The
    /// idle exit counts it from here, so the pool does not stop with it queued: the fetch's own
    /// `begin` holds the exit off until now, so this one is let through.
    fn enqueue(sh: *Shared, slot: *Slot, arena: Allocator, text: []const u8) void {
        const c = slot.c;
        const counted = if (c.idle) |i| i.begin() else false;
        const kept = sh.gpa.dupe(u8, text) catch |e| return sh.lost(slot, arena, counted, e);
        sh.queued.append(sh.gpa, .{ .text = kept, .counted = counted }) catch |e| {
            sh.gpa.free(kept);
            return sh.lost(slot, arena, counted, e);
        };
    }

    /// A task given to the pool that no runner will run: said, as the instance will find it
    /// abandoned (its zombie timeout) rather than failed.
    fn lost(sh: *Shared, slot: *Slot, arena: Allocator, counted: bool, e: anyerror) void {
        _ = sh;
        slot.tell(arena, "error: kind=gitea_task_lost runner={d} err={s}", .{ slot.index, @errorName(e) });
        if (counted) if (slot.c.idle) |i| i.cancel();
    }

    /// What is still queued once the pool's runners have all stopped: a task the instance sent
    /// beyond what was asked for, which no runner came back for. Said, and let go.
    fn drop(sh: *Shared, c: loop.Runner) void {
        if (sh.pick) |*p| p.deinit();
        sh.gpa.free(sh.pending);
        for (sh.queued.items) |q| {
            loop.sayUnallocated(c, "warn: kind=gitea_task_not_run why=\"the pool stopped before a runner was free for it\"", .{});
            if (q.counted) if (c.idle) |i| i.cancel();
            sh.gpa.free(q.text);
        }
        sh.queued.deinit(sh.gpa);
    }
};

const Slot = struct {
    shared: *Shared,
    c: loop.Runner,
    index: usize,

    /// Runs the task the instance handed this runner, and reports it (`run.task`). Its end frees
    /// the memory gate's reservation, as a GitHub job's does.
    fn runTask(s: *Slot, arena: Allocator, t: client_mod.Task, picked: u64) void {
        const c = s.c;
        const what = t.describe(arena) catch |e| std.fmt.allocPrint(arena, "task {d} ({s})", .{ t.id, @errorName(e) }) catch "a task";
        s.tell(arena, "runner {d}: fetched {s}", .{ s.index, what });
        // The instance has handed it a job: it stops polling for the gate, which reserves the
        // job's memory from here (`Gate.leave`, `Admitted.begin`).
        if (c.gate) |g| {
            g.leave(true);
            // A job the pick chose reserves what the gate admitted it with, from here.
            if (picked != 0) _ = g.take(picked);
        }
        run.task(c, s.shared.client, t);
        // What the job's end said on the slot's own writer (native phases, `job-end:`) is not left
        // for the buffer to fill: `serve` flushes it after each cycle too.
        c.err.flush() catch |e| logfmt.warn("gitea_stderr_not_flushed", "err={t}", .{e});
        if (c.gate) |g| {
            g.leave(false);
            _ = g.ended();
        }
    }

    /// A line in the log; one that cannot be written is no reason to stop fetching.
    fn tell(s: *Slot, arena: Allocator, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(arena, fmt, args) catch return;
        // A write cut by a cancel fails too (`WriteFailed`): not a failure to warn of, and the
        // cancel is asked for again for the poller's next cancelation point.
        s.c.log.say(text) catch |e| {
            s.c.io.checkCancel() catch return s.c.io.recancel();
            logfmt.warn("gitea_log_not_written", "err={t}", .{e});
        };
    }
};

/// The pool: `n` runners fetching until a stop signal. The exit code is the most severe of theirs.
/// `warm.run()` (`main.WarmUp`: the native probe's image and the Zig seeds, downloads) is made once
/// the instance took the runner's registration, so a refused one stops the runner before any
/// download (#799); it answers an exit code to stop with, or null. `{}` makes none.
pub fn pool(c: loop.Runner, n: u32, warm: anytype) !loop.Exit {
    const cfg = c.cfg;
    try c.log.say(try std.fmt.allocPrint(
        c.arena,
        "{s}: {s}, {d} runner(s) asking for tasks every {d} s, up to {d} s when there are none",
        .{ @tagName(cfg.platform), cfg.gitea_url, n, cfg.gitea_fetch_interval_secs, cfg.gitea_fetch_interval_max_secs },
    ));
    const creds = switch (try connect(c)) {
        .ok => |st| st,
        .exit => |code| return code,
    };
    if (@TypeOf(warm) != void) if (try warm.run()) |code| return code;
    // A native job's network reaches nothing of the host's: the instance's address is opened to it.
    {
        const subnet = net.Subnet.parse(cfg.native_subnet) catch net.Subnet.default;
        if (reach.allow(c.arena, c.io, subnet, cfg.gitea_url)) |why| try c.log.say(why) else try c.log.say(
            "native jobs may reach the instance's address and port, and no other service of the host's",
        );
    }
    // Redacted in everything the runner writes from here on.
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(c.arena, c.secrets);
    try all.append(c.arena, creds.token);
    c.log.setSecrets(try redact.expand(c.arena, all.items));
    // The jobs' logs redact them too, with the job's own (`run.task`).
    var pooled = c;
    pooled.secrets = all.items;

    var shared: Shared = .{
        .gpa = c.gpa,
        .client = .{ .url = cfg.gitea_url, .flavor = flavorOf(cfg), .uuid = creds.uuid, .token = creds.token },
        .pace = .of(cfg),
    };
    shared.runners = @max(n, 1);
    if (cfg.forgejo_job_pick.len > 0) {
        if (cfg.admission) {
            shared.pick = .{
                .gpa = c.gpa,
                .token = cfg.forgejo_peek_token,
                .jobs_path = try pick_mod.jobsPath(c.arena, cfg.forgejo_job_pick, try splitLabels(c.arena, cfg.labels)),
            };
            try c.log.say(try std.fmt.allocPrint(c.arena, "forgejo job pick ({s}): each runner takes, by " ++
                "its handle, a waiting job the memory gate has room for (RUNNER_FORGEJO_JOB_PICK)", .{cfg.forgejo_job_pick}));
            if (cfg.cluster_peers.len > 0) {
                const cl: pick_mod.Cluster = .{
                    .self = cfg.clusterName(),
                    .peers = try pick_mod.Cluster.parsePeers(c.arena, cfg.cluster_peers),
                    .cold_delay_ms = @as(i64, cfg.cluster_cold_delay_secs) * std.time.ms_per_s,
                };
                shared.pick.?.cluster = cl;
                try c.log.say(try std.fmt.allocPrint(c.arena, "forgejo job pick: one of {d} machines, as '{s}' " ++
                    "(RUNNER_CLUSTER_PEERS): jobs ranked for this machine, one none of whose name ran here " ++
                    "left {d} s for one where it did", .{ cl.peers.len, cl.self, cfg.cluster_cold_delay_secs }));
            }
        } else try c.log.say("forgejo job pick: off, as the memory gate is (RUNNER_ADMISSION=0): " ++
            "it would have nothing to choose by");
    }
    defer shared.drop(pooled);
    return loop.poolWith(pooled, n, &shared);
}

/// The runner's credentials: the saved registration, declared again (labels and version may have
/// changed since), or a new registration with the instance's token, saved. When it cannot be done
/// the operator has been told why (`c.err`), and the exit code to stop with is the answer.
const Connected = union(enum) { ok: state_mod.State, exit: loop.Exit };

/// An instance that is down, starting or busy is asked again at the fetches' pace until it answers
/// or a stop comes: a machine that starts with its instance (after a power cut, say) must not stop
/// for good because it was first.
fn connect(c: loop.Runner) !Connected {
    const pace: Pace = .of(c.cfg);
    var unsaved: ?state_mod.State = null;
    var unsure: u32 = 0;
    var tries: u32 = 0;
    while (true) {
        var try_arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer try_arena.deinit();
        var t = c;
        t.arena = try_arena.allocator();
        var refusal: Refusal = .{};
        const e = if (connectOnce(t, c.arena, &unsaved, &refusal)) |done| return done else |e| e;
        switch (e) {
            error.Canceled, error.OutOfMemory => return e,
            else => {},
        }
        if (refusal.what.len == 0) return e;
        if (refusal.creates() and e != error.Rejected and !results.neverSent(e)) unsure += 1;
        if (!refusal.passing(e) or unsure == unsure_max) return explain(c, refusal.what, e, refusal.failure);
        if (loop.stopRequested()) return .{ .exit = .done };
        tries += 1;
        var jitter: [4]u8 = undefined;
        c.io.random(&jitter);
        const wait_ms = pace.waitMs(tries, std.mem.readInt(u32, &jitter, .little));
        try logfmt.line(c.err, .warn, "gitea_start_retry", "what={f} url={f} err={t} http={d} message={f} try={d} retry_ms={d}", .{
            logfmt.q(refusal.what),
            logfmt.q(c.cfg.gitea_url),
            e,
            @backingInt(refusal.failure.status),
            logfmt.q(refusal.failure.message),
            tries,
            wait_ms,
        });
        try c.err.flush();
        try sleepOrStop(c.io, wait_ms);
        if (loop.stopRequested()) return .{ .exit = .done };
    }
}

/// How many registrations may go unanswered: each may have made a runner on the instance.
const unsure_max = 5;

/// `connect`, once: what the answer holds is in `keep`. `unsaved` is the registration made by a
/// try before, for one that could not be saved.
fn connectOnce(c: loop.Runner, keep: Allocator, unsaved: *?state_mod.State, refusal: *Refusal) !Connected {
    const cfg = c.cfg;
    const dir = try cfg.stateDir(c.arena, c.environ);
    const file = try state_mod.fileName(c.arena, cfg.name_prefix);
    const labels = try splitLabels(c.arena, cfg.labels);
    var client: Client = .{ .url = cfg.gitea_url, .flavor = flavorOf(cfg) };
    const failure = &refusal.failure;

    const saved = unsaved.* orelse state_mod.load(c.arena, c.io, dir, file) catch |e| {
        // Stopped as it starts: not a registration that cannot be read.
        if (e == error.Canceled) return error.Canceled;
        try logfmt.line(c.err, .err, "config", "what=saved_registration_unreadable path={f}/{f} err={t}", .{
            logfmt.q(dir), logfmt.q(file), e,
        });
        return .{ .exit = .config };
    };
    if (saved) |st| if (std.mem.eql(u8, st.url, cfg.gitea_url)) {
        client.uuid = st.uuid;
        client.token = st.token;
        if (client.declare(c.arena, c.io, .{ .version = build_version.string, .labels = labels }, failure)) |_| {
            try c.log.say(try std.fmt.allocPrint(
                c.arena,
                "Gitea: runner '{s}' (id {d}) registered earlier ({s}), labels declared: {s}",
                .{ st.name, st.id, file, cfg.labels },
            ));
            return .{ .ok = try dupeState(keep, st) };
        } else |e| switch (e) {
            error.Unauthenticated => try c.log.say(try std.fmt.allocPrint(
                c.arena,
                "Gitea: the instance no longer knows runner '{s}' ({s}): registering again",
                .{ st.name, failure.message },
            )),
            else => {
                refusal.what = "declare";
                return e;
            },
        }
        client.uuid = "";
        client.token = "";
    };
    // With an access token and a scope the runner registers itself (#952), on Forgejo outright.
    const itself = cfg.gitea_registration_token.len == 0 and cfg.gitea_api_token.len > 0 and cfg.gitea_scope.len > 0;
    if (cfg.gitea_registration_token.len == 0 and !itself) {
        try logfmt.line(c.err, .err, "config", "what=no_registration path={f}/{f} missing=RUNNER_GITEA_REGISTRATION_TOKEN detail={f}", .{
            logfmt.q(dir),                                                                                                                  logfmt.q(file),
            logfmt.q("or RUNNER_GITEA_API_TOKEN and RUNNER_GITEA_SCOPE, for the runner to register itself (docs/gitea.md, \"Set it up\")"),
        });
        return .{ .exit = .config };
    }
    refusal.* = .{};
    const enrolled = try enroll(c.arena, c.io, cfg, c.name, refusal);
    const st = try dupeState(keep, enrolled.state);
    unsaved.* = st;
    refusal.* = .{};
    state_mod.save(c.arena, c.io, dir, file, st) catch |e| {
        // Not fatal: the runner works, and registers again at its next start.
        var buf: [512]u8 = undefined;
        try c.log.say(logfmt.bufLine(&buf, .warn, "gitea_registration_not_saved", "path={f}/{f} err={t}", .{
            logfmt.q(dir), logfmt.q(file), e,
        }));
    };
    // Saved first: a runner created is on the instance whatever comes next, and the next start uses it.
    if (enrolled.created) {
        client.uuid = st.uuid;
        client.token = st.token;
        _ = client.declare(c.arena, c.io, .{ .version = build_version.string, .labels = labels }, failure) catch |e| {
            refusal.what = "declare";
            return e;
        };
    }
    try c.log.say(try std.fmt.allocPrint(
        c.arena,
        "Gitea: registered runner '{s}' (id {d}) with labels: {s}",
        .{ st.name, st.id, cfg.labels },
    ));
    return .{ .ok = st };
}

fn dupeState(arena: Allocator, st: state_mod.State) Allocator.Error!state_mod.State {
    return .{
        .url = try arena.dupe(u8, st.url),
        .id = st.id,
        .uuid = try arena.dupe(u8, st.uuid),
        .token = try arena.dupe(u8, st.token),
        .name = try arena.dupe(u8, st.name),
    };
}

/// The call of the start that failed, and what the instance said.
pub const Refusal = struct {
    what: []const u8 = "",
    failure: Failure = .{},

    fn creates(r: Refusal) bool {
        return std.mem.eql(u8, r.what, "register") or std.mem.eql(u8, r.what, "create_runner");
    }

    /// Whether the call may pass later. Any 5xx to a `Declare` is one: it is asked with no token
    /// the instance could refuse so.
    fn passing(r: Refusal, e: anyerror) bool {
        return r.failure.outage(e) or
            (e == error.Rejected and std.mem.eql(u8, r.what, "declare") and r.failure.status.class() == .server_error);
    }

    fn api(r: *Refusal, e: anyerror, said: token_cmd.Failure) anyerror {
        r.failure = .{ .status = said.status, .message = said.message };
        return if (e == error.Refused) error.Rejected else e;
    }
};

/// A new runner on the instance, for the caller to save. One `created` outright has no labels until
/// it declares them.
const Enrolled = struct { state: state_mod.State, created: bool };

/// Registers the runner `name` with the registration token, or with the access token in its scope
/// (#952): on Forgejo outright.
pub fn enroll(arena: Allocator, io: std.Io, cfg: *const Config, name: []const u8, refusal: *Refusal) !Enrolled {
    var token = cfg.gitea_registration_token;
    if (token.len == 0) {
        var said: token_cmd.Failure = .{};
        if (cfg.platform == .forgejo) {
            refusal.what = "create_runner";
            const made = token_cmd.createForgejo(arena, io, cfg, cfg.gitea_scope, name, &said) catch |e| return refusal.api(e, said);
            if (made) |m| return .{
                .state = .{ .url = cfg.gitea_url, .id = m.id, .uuid = m.uuid, .token = m.token, .name = name },
                .created = true,
            };
        }
        refusal.what = "registration_token";
        token = (token_cmd.mintForge(arena, io, cfg, cfg.gitea_scope, &said) catch |e| return refusal.api(e, said)).token;
    }
    refusal.what = "register";
    const client: Client = .{ .url = cfg.gitea_url, .flavor = flavorOf(cfg) };
    const r = try client.register(arena, io, .{
        .name = name,
        .token = token,
        .version = build_version.string,
        .labels = try splitLabels(arena, cfg.labels),
    }, &refusal.failure);
    return .{ .state = .{ .url = cfg.gitea_url, .id = r.id, .uuid = r.uuid, .token = r.token, .name = r.name }, .created = false };
}

/// Tells the operator why a call at start-up failed, and stops the process: neither a refused
/// registration token nor an unreachable instance is helped by trying again here. The instance
/// refusing is the exit code GitHub's refusals have.
fn explain(c: loop.Runner, what: []const u8, e: anyerror, failure: Failure) !Connected {
    switch (e) {
        error.Unauthenticated, error.Rejected => try logfmt.line(c.err, .err, "gitea_call_failed", "what={f} http={d} code={f} message={f}", .{
            logfmt.q(what), @backingInt(failure.status), logfmt.q(failure.code), logfmt.q(failure.message),
        }),
        else => try logfmt.line(c.err, .err, "gitea_call_failed", "what={f} url={f} err={t}", .{
            logfmt.q(what), logfmt.q(c.cfg.gitea_url), e,
        }),
    }
    try c.err.flush();
    return .{ .exit = .github };
}

fn flavorOf(cfg: *const Config) client_mod.Flavor {
    return if (cfg.platform == .forgejo) .forgejo else .gitea;
}

fn splitLabels(arena: Allocator, labels: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, labels, ',');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " ");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

const sleepOrStop = loop.sleepOrStop;

test "the wait doubles while there is nothing, stays under the cap, and is spread by jitter" {
    const p: Pace = .{ .interval_ms = 2_000, .max_ms = 60_000 };
    try std.testing.expectEqual(@as(u32, 2_000), p.waitMs(0, 0));
    try std.testing.expectEqual(@as(u32, 2_000), p.waitMs(1, 0));
    try std.testing.expectEqual(@as(u32, 4_000), p.waitMs(2, 0));
    try std.testing.expectEqual(@as(u32, 16_000), p.waitMs(4, 0));
    try std.testing.expectEqual(@as(u32, 60_000), p.waitMs(6, 0));
    try std.testing.expectEqual(@as(u32, 60_000), p.waitMs(4_000_000_000, std.math.maxInt(u32)));
    // At most a fifth more, and the cap holds.
    try std.testing.expectEqual(@as(u32, 2_400), p.waitMs(1, std.math.maxInt(u32)));
    try std.testing.expectEqual(@as(u32, 1_200), (Pace{ .interval_ms = 1_000, .max_ms = 5_000 }).waitMs(1, std.math.maxInt(u32)));
}

/// A pool against the fake instance, in the test's thread until it stops.
const Rig = struct {
    server: testserver.Server = undefined,
    env: std.process.Environ.Map,
    cfg: Config = undefined,
    out: std.Io.Writer.Allocating,
    err_out: std.Io.Writer.Allocating,
    log: sink.LogSink = undefined,
    /// The console lock `main` gives the log: a pool of several runners says lines at once.
    lock: sink.StdoutSink.Lock = undefined,
    arena: std.heap.ArenaAllocator,
    dir: std.testing.TmpDir,
    url_buf: [64]u8 = undefined,
    metrics: ?*metrics.Metrics = null,

    fn init(r: *Rig, platform: []const u8) !void {
        r.metrics = null;
        r.env = .init(std.testing.allocator);
        r.out = .init(std.testing.allocator);
        r.err_out = .init(std.testing.allocator);
        r.arena = .init(std.testing.allocator);
        r.dir = std.testing.tmpDir(.{});
        try r.server.start();
        r.server.echo_acks = true;
        try r.server.replyAlways("UpdateTask", "200 OK", "{\"state\":{}}");
        const state = try r.dir.dir.realPathFileAlloc(std.testing.io, ".", r.arena.allocator());
        try r.env.put("RUNNER_PLATFORM", platform);
        try r.env.put("RUNNER_GITEA_URL", r.server.url(&r.url_buf));
        try r.env.put("RUNNER_GITEA_REGISTRATION_TOKEN", "registration-secret");
        try r.env.put("RUNNER_GITEA_FETCH_INTERVAL", "1");
        try r.env.put("RUNNER_STATE_DIR", state);
        // The pool's memory gate and pre-warm are GitHub's tests' business, not the machine's.
        try r.env.put("RUNNER_ADMISSION", "false");
        try r.env.put("RUNNER_PREWARM", "false");
        r.cfg = try Config.load(&r.env, &.{"runner"});
        r.lock = .{ .io = std.testing.io };
        r.log = .{ .stdout = .{ .writer = &r.out.writer, .lock = &r.lock } };
    }

    fn deinit(r: *Rig) void {
        r.server.stop();
        r.dir.cleanup();
        r.arena.deinit();
        r.out.deinit();
        r.err_out.deinit();
        r.env.deinit();
    }

    fn runner(r: *Rig) loop.Runner {
        var c = loop.testRunner(r.arena.allocator(), &r.log, &r.err_out.writer, &r.cfg);
        c.environ = &r.env;
        c.name = "zig-ab";
        c.secrets = &.{"registration-secret"};
        c.metrics = r.metrics;
        return c;
    }

    /// `pool` on a thread, stopped once the server has seen `fetches` FetchTask calls.
    fn runUntil(r: *Rig, fetches: usize) !loop.Exit {
        return r.runPool(1, fetches, &.{});
    }

    /// `pool` of `n` runners on a thread, stopped once the server has seen `fetches` FetchTask
    /// calls and each task of `ended` (ids) reported ended, or 10 s have gone by.
    fn runPool(r: *Rig, n: u32, fetches: usize, ended: []const u32) !loop.Exit {
        const T = struct {
            fn go(c: loop.Runner, count: u32, out: *loop.Exit) void {
                out.* = pool(c, count, {}) catch .config;
            }
        };
        var code: loop.Exit = .done;
        const t = try std.Thread.spawn(.{}, T.go, .{ r.runner(), n, &code });
        var waited: u32 = 0;
        while ((r.server.count("FetchTask") < fetches or !r.allEnded(ended)) and waited < 3000) : (waited += 1)
            try std.testing.io.sleep(.fromMilliseconds(20), .awake);
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);
        _ = loop.stop_signals.fetchAdd(1, .acq_rel);
        defer loop.stop_signals.store(0, .release);
        t.join();
        return code;
    }

    /// Whether each of the tasks `ids` has been reported ended (an `UpdateTask` with its id and a
    /// `stoppedAt`).
    fn allEnded(r: *Rig, ids: []const u32) bool {
        var buf: [32]u8 = undefined;
        next: for (ids) |id| {
            const key = std.fmt.bufPrint(&buf, "{{\"id\":\"{d}\"", .{id}) catch return false;
            for (0..r.server.count("UpdateTask")) |i| {
                const body = r.server.nth("UpdateTask", i).body;
                if (std.mem.indexOf(u8, body, key) != null and std.mem.indexOf(u8, body, "\"stoppedAt\"") != null) continue :next;
            }
            return false;
        }
        return true;
    }
};

const testserver = @import("../testing/gitea_testserver.zig");
const Idle = @import("../loop/idle.zig").Idle;
const metrics = @import("../metrics.zig");

/// A Forgejo answer with tasks `ids` (the first as `task`, the others as `additionalTasks`), each a
/// workflow of no jobs.
fn tasksAnswer(arena: Allocator, ids: []const u32) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("{{\"tasksVersion\":\"3\",\"task\":{{\"id\":\"{d}\",\"workflowPayload\":\"am9iczoge30K\"}}", .{ids[0]});
    try w.writeAll(",\"additionalTasks\":[");
    for (ids[1..], 0..) |id, i| try w.print("{s}{{\"id\":\"{d}\",\"workflowPayload\":\"am9iczoge30K\"}}", .{ if (i > 0) "," else "", id });
    try w.writeAll("]}");
    return out.written();
}

test "a Forgejo fetch asks for the runners waiting, and queues the tasks it brings for them" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    try s.reply("FetchTask", "200 OK", try tasksAnswer(arena, &.{ 11, 12, 13 }));
    const io = std.testing.io;
    var idle: Idle = .init(io, 15 * std.time.ms_per_min, 0);
    var c = r.runner();
    c.idle = &idle;
    var buf: [64]u8 = undefined;
    var sh: Shared = .{
        .gpa = std.testing.allocator,
        .client = .{ .url = s.url(&buf), .flavor = .forgejo, .uuid = "u", .token = "t" },
        .pace = .{},
    };
    defer sh.drop(c);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    // Two runners wait behind this one: the fetch asks for three tasks.
    sh.ready.store(2, .release);
    const first = sh.take(&slot, arena);
    try std.testing.expectEqual(@as(i64, 11), first.task.task.id);
    try std.testing.expect(first.task.counted);
    try std.testing.expectEqualStrings("{\"taskCapacity\":\"3\"}", s.nth("FetchTask", 0).body);
    try std.testing.expectEqual(@as(usize, 2), sh.queued.items.len);
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "the instance sent 3 tasks for 3 runner(s)") != null);
    // Each task is counted by the idle exit until it ends: the pool does not stop with one queued.
    try std.testing.expectEqual(@as(u32, 3), idle.running);
    try std.testing.expect(!idle.due(60 * std.time.ms_per_min));
    // The runners waiting take theirs without asking the instance again.
    sh.ready.store(0, .release);
    for ([_]i64{ 12, 13 }) |want| {
        const next = sh.take(&slot, arena);
        try std.testing.expectEqual(want, next.task.task.id);
        try std.testing.expect(next.task.counted);
        idle.end(0);
    }
    idle.end(0);
    try std.testing.expectEqual(@as(usize, 1), s.count("FetchTask"));
    try std.testing.expectEqual(@as(usize, 0), sh.queued.items.len);
    try std.testing.expectEqual(@as(u32, 0), sh.ready.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), idle.running);
}

test "a Forgejo fetch whose answer was lost is made again with its key, and its tasks come then" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    // The instance assigns two tasks and the answer is lost; the fetch after it is refused, as
    // Forgejo refuses a key another fetch is still using; the next with the key gets the two; the
    // fetches after that find nothing. Each answer is the instance's for the key it is sent.
    try s.replyLost("FetchTask", try tasksAnswer(arena, &.{ 31, 32 }));
    try s.reply("FetchTask", "500 Internal Server Error", "{\"code\":\"internal\",\"message\":\"request key is currently locked; retry soon\"}");
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"3\"}");
    const c = r.runner();
    var buf: [64]u8 = undefined;
    var sh: Shared = .{
        .gpa = std.testing.allocator,
        .client = .{ .url = s.url(&buf), .flavor = .forgejo, .uuid = "u", .token = "t" },
        .pace = .{ .interval_ms = 1, .max_ms = 1 },
    };
    defer sh.drop(c);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    // One runner waits behind this one.
    sh.ready.store(1, .release);
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(i64, 31), sh.take(&slot, arena).task.task.id);
    sh.ready.store(0, .release);
    // The other was queued for the runner waiting, and is not asked for again.
    try std.testing.expectEqual(@as(i64, 32), sh.take(&slot, arena).task.task.id);
    try std.testing.expectEqual(@as(usize, 3), s.count("FetchTask"));
    // An answer spends the key: the next fetch has a new one, and gets no task twice.
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 4), s.count("FetchTask"));
    const key = s.nth("FetchTask", 0).request_key;
    try std.testing.expectEqual(@as(usize, 36), key.len);
    try std.testing.expectEqualStrings(key, s.nth("FetchTask", 1).request_key);
    try std.testing.expectEqualStrings(key, s.nth("FetchTask", 2).request_key);
    try std.testing.expectEqual(@as(usize, 36), s.nth("FetchTask", 3).request_key.len);
    try std.testing.expect(!std.mem.eql(u8, key, s.nth("FetchTask", 3).request_key));
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "kind=gitea_fetch_failed") != null);
}

test "each Forgejo answer, tasks, none or one that cannot be read, is followed by a new key" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    try s.reply("FetchTask", "200 OK", try tasksAnswer(arena, &.{41}));
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"4\"}");
    // A task with no workflow: read as no task, and not asked for again with the same key, which
    // would bring it back each time.
    try s.reply("FetchTask", "200 OK", "{\"task\":{\"id\":\"42\"}}");
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"4\"}");
    const c = r.runner();
    var buf: [64]u8 = undefined;
    var sh: Shared = .{
        .gpa = std.testing.allocator,
        .client = .{ .url = s.url(&buf), .flavor = .forgejo, .uuid = "u", .token = "t" },
        .pace = .{ .interval_ms = 1, .max_ms = 1 },
    };
    defer sh.drop(c);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    try std.testing.expectEqual(@as(i64, 41), sh.take(&slot, arena).task.task.id);
    for (0..3) |_| try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 4), s.count("FetchTask"));
    for (0..4) |i| {
        const key = s.nth("FetchTask", i).request_key;
        try std.testing.expectEqual(@as(usize, 36), key.len);
        for (0..i) |j| try std.testing.expect(!std.mem.eql(u8, key, s.nth("FetchTask", j).request_key));
    }
}

test "a Forgejo pool runs every task one fetch brought, each on a runner of its own turn" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    try s.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-7\",\"token\":\"runner-token-7\",\"name\":\"zig-ab\"}}");
    try s.reply("FetchTask", "200 OK", try tasksAnswer(r.arena.allocator(), &.{ 21, 22, 23 }));
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"3\"}");
    var counts: metrics.Metrics = .{ .io = std.testing.io, .runners = 3 };
    r.metrics = &counts;
    try std.testing.expectEqual(loop.Exit.done, try r.runPool(3, 2, &.{ 21, 22, 23 }));
    // All three were run and reported ended, and counted so.
    try std.testing.expectEqual(@as(u64, 3), counts.ended[@backingInt(metrics.Result.failure)].load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), counts.busy.load(.acquire));
    try std.testing.expectEqual(@as(u32, 0), counts.waiting.load(.acquire));
    try std.testing.expect(r.allEnded(&.{ 21, 22, 23 }));
    const log = r.out.written();
    for ([_][]const u8{ "fetched task 21", "fetched task 22", "fetched task 23" }) |line|
        try std.testing.expect(std.mem.indexOf(u8, log, line) != null);
    // Every fetch said how many it could take, and none asked for more than the pool has.
    for (0..s.count("FetchTask")) |i| {
        const body = s.nth("FetchTask", i).body;
        try std.testing.expect(std.mem.indexOf(u8, body, "\"taskCapacity\":\"") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "\"taskCapacity\":\"4\"") == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, log, "gitea_task_not_run") == null);
}

test "a Forgejo job the runner refuses is counted once, as a failure that waited and ran" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    try s.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-7\",\"token\":\"runner-token-7\",\"name\":\"zig-ab\"}}");
    // One job of one step, base64: read, and failed in its set-up, as this runner trusts no ref.
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"3\",\"task\":{\"id\":\"24\",\"workflowPayload\":\"" ++
        "b246IHB1c2gKam9iczoKICBhOgogICAgcnVucy1vbjogemlnCiAgICBzdGVwczoKICAgICAgLSBydW46IGVjaG8gaGkK\"}}");
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"3\"}");
    var counts: metrics.Metrics = .{ .io = std.testing.io, .runners = 1 };
    r.metrics = &counts;
    try std.testing.expectEqual(loop.Exit.done, try r.runPool(1, 2, &.{24}));
    var buf: [16 * 1024]u8 = undefined;
    const text = try counts.textForTest(&buf);
    try metrics.expectLine(text, "zig_runner_jobs_total{result=\"failure\"} 1");
    try metrics.expectLine(text, "zig_runner_jobs_total{result=\"runner_error\"} 0");
    try metrics.expectLine(text, "zig_runner_job_wait_seconds_count 1");
    try metrics.expectLine(text, "zig_runner_job_duration_seconds_count 1");
    try metrics.expectLine(text, "zig_runner_runners{state=\"busy\"} 0");
    try metrics.expectLine(text, "zig_runner_jobs_waiting 0");
}

/// A memory gate for the pick's tests: `available_mb` free, a job of "test" learned at 2.6 GB and
/// one of "lint" at 0.2 GB in zr/app's `.forgejo/workflows/ci.yml`, and the runner polling.
const PickGate = struct {
    slots: [2]admission.Admission.Slot = undefined,
    pool: admission.Admission = undefined,
    gate: admission.Gate = undefined,

    const heavy = admission.jobKeyIn(true, "zr/app", "zr/app/.forgejo/workflows/ci.yml", "test");
    const light = admission.jobKeyIn(true, "zr/app", "zr/app/.forgejo/workflows/ci.yml", "lint");

    fn init(pg: *PickGate, r: *Rig, available_mb: u64) !void {
        const io = std.testing.io;
        var text: [64]u8 = undefined;
        try r.dir.dir.writeFile(io, .{
            .sub_path = "meminfo",
            .data = try std.fmt.bufPrint(&text, "MemAvailable: {d} kB\n", .{available_mb * 1024}),
        });
        const dir = try r.dir.dir.realPathFileAlloc(io, ".", r.arena.allocator());
        pg.pool = .init(io, .{ .margin_percent = 0 }, &pg.slots);
        pg.pool.paths = .{
            .meminfo = try std.fs.path.join(r.arena.allocator(), &.{ dir, "meminfo" }),
            .pressure = "/nonexistent",
        };
        pg.pool.learnForTest(heavy, 2600);
        pg.pool.learnForTest(light, 200);
        pg.gate = .{ .pool = &pg.pool, .slot = 0 };
        try std.testing.expect(pg.gate.check() == null);
    }

    /// Another runner's job admitted and about to start: it holds `key`'s room, and the machine
    /// is not idle.
    fn other(pg: *PickGate, sh: *Shared, key: u64) !void {
        try sh.ensurePending(&pg.pool);
        try std.testing.expect(pg.pool.offer(.{ .request_id = 999, .key = key }) == .admitted);
    }
};

/// The answers of a Forgejo instance for the pick's look: `jobs` waiting, all in zr/app's run 9 of
/// `ci.yml`, not a fork's.
fn pickAnswers(s: *testserver.Server, jobs: []const u8) !void {
    try s.replyAlways("admin/actions/runners/jobs?labels=ubuntu", "200 OK", jobs);
    try s.replyAlways("repositories/1", "200 OK", "{\"id\":1,\"full_name\":\"zr/app\"}");
    try s.replyAlways("repos/zr/app/actions/runs/9", "200 OK", "{\"id\":9,\"workflow_id\":\"ci.yml\",\"is_fork_pull_request\":false}");
}

const heavy_then_light =
    \\[{"id":5,"handle":"h-heavy","repo_id":1,"run_id":9,"name":"test","status":"waiting"},
    \\ {"id":4,"handle":"h-run","repo_id":1,"run_id":9,"name":"build","status":"running"},
    \\ {"id":6,"handle":"h-light","repo_id":1,"run_id":9,"name":"lint","status":"waiting"}]
;

fn pickShared(s: *testserver.Server, buf: []u8) Shared {
    return .{
        .gpa = std.testing.allocator,
        .client = .{ .url = s.url(buf), .flavor = .forgejo, .uuid = "u", .token = "t" },
        .pace = .{ .interval_ms = 1, .max_ms = 1 },
        .pick = .{ .gpa = std.testing.allocator, .token = "peek-secret", .jobs_path = "admin/actions/runners/jobs?labels=ubuntu" },
        .runners = 2,
    };
}

const single_task = "{\"task\":{\"id\":\"61\",\"workflowPayload\":\"am9iczoge30K\"},\"tasksVersion\":\"3\"}";

test "the Forgejo pick takes the waiting job the gate has room for, by its handle, over a heavier one ahead (#231)" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    // 0.5 GB free past the 1.5 GB kept free, 0.2 GB of it about to be taken: room for the light
    // job, not the heavy one.
    try pg.init(&r, 1536 + 500);
    try pickAnswers(s, heavy_then_light);
    try s.reply("FetchSingleTask", "200 OK", single_task);
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    defer sh.drop(c);
    try pg.other(&sh, PickGate.light);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    const got = sh.take(&slot, arena);
    try std.testing.expectEqual(@as(i64, 61), got.task.task.id);
    try std.testing.expectEqual(@as(u64, 6), got.task.picked);
    try std.testing.expectEqualStrings("{\"handle\":\"h-light\"}", s.nth("FetchSingleTask", 0).body);
    try std.testing.expectEqual(@as(usize, 36), s.nth("FetchSingleTask", 0).request_key.len);
    try std.testing.expectEqualStrings("Bearer peek-secret", s.nth("admin/actions/runners/jobs?labels=ubuntu", 0).authorization);
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchTask"));
    // The runner given it takes the reservation it was admitted with.
    pg.gate.leave(true);
    try std.testing.expect(pg.gate.take(got.task.picked));
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "picked job 'lint' (job 6) by its handle") != null);
}

test "the Forgejo pick takes nothing while no waiting job fits, and the job once memory frees (#231)" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    // 1.5 GB kept free (RUNNER_MIN_MEM_AVAILABLE_MB's default), room for one heavy job beside it, and
    // that room about to be taken by another runner's.
    try pg.init(&r, 1536 + 2600 + 400);
    try pickAnswers(s, "[{\"id\":5,\"handle\":\"h-heavy\",\"repo_id\":1,\"run_id\":9,\"name\":\"test\",\"status\":\"waiting\"}]");
    try s.reply("FetchSingleTask", "200 OK", single_task);
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    defer sh.drop(c);
    try pg.other(&sh, PickGate.heavy);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    for (0..2) |_| try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchSingleTask"));
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchTask"));
    // Said once, not each round.
    const said = "job 'test' waits on the instance for room in memory";
    const log = r.out.written();
    const at = std.mem.indexOf(u8, log, said).?;
    try std.testing.expect(std.mem.indexOf(u8, log[at + said.len ..], said) == null);
    // The other job was taken elsewhere after all: its room is free.
    pg.pool.dropPending(999);
    const got = sh.take(&slot, arena);
    try std.testing.expectEqual(@as(u64, 5), got.task.picked);
    try std.testing.expectEqualStrings("{\"handle\":\"h-heavy\"}", s.nth("FetchSingleTask", 0).body);
}

test "a job the Forgejo pick chose and another runner took first is let go, and the next look takes a job again (#231)" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    try pg.init(&r, 8000);
    try pickAnswers(s, heavy_then_light);
    // The heavy job went to another runner between the look and the take.
    try s.reply("FetchSingleTask", "200 OK", "{\"tasksVersion\":\"3\"}");
    try s.reply("FetchSingleTask", "200 OK", single_task);
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    // One entry: a reservation not let go would leave none for the next job.
    sh.runners = 1;
    defer sh.drop(c);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "job 'test' was taken by another runner") != null);
    const got = sh.take(&slot, arena);
    try std.testing.expectEqual(@as(i64, 61), got.task.task.id);
    try std.testing.expectEqual(@as(usize, 2), s.count("admin/actions/runners/jobs?labels=ubuntu"));
    try std.testing.expectEqual(@as(usize, 2), s.count("FetchSingleTask"));
    // The repository and the run were looked up once.
    try std.testing.expectEqual(@as(usize, 1), s.count("repositories/1"));
    try std.testing.expectEqual(@as(usize, 1), s.count("repos/zr/app/actions/runs/9"));
}

test "in a cluster, a job none of whose name ran here is left for the cold delay, and a warm one is taken first" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    try pg.init(&r, 1536 + 8000);
    // Job 7 ('docs') was never run here; job 6 ('lint') was. Whatever this machine's ranking,
    // 'lint' is taken while 'docs' is cold.
    const jobs = "admin/actions/runners/jobs?labels=ubuntu";
    const cold_only = "[{\"id\":7,\"handle\":\"h-cold\",\"repo_id\":1,\"run_id\":9,\"name\":\"docs\",\"status\":\"waiting\"}]";
    try s.reply(jobs, "200 OK",
        \\[{"id":7,"handle":"h-cold","repo_id":1,"run_id":9,"name":"docs","status":"waiting"},
        \\ {"id":6,"handle":"h-warm","repo_id":1,"run_id":9,"name":"lint","status":"waiting"}]
    );
    // Then the warm job is gone (taken), and the cold one is all that waits.
    try pickAnswers(s, cold_only);
    try s.reply("FetchSingleTask", "200 OK", single_task);
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    defer sh.drop(c);
    const peers = [_]pick_mod.Peer{ .{ .name = "here" }, .{ .name = "there" } };
    sh.pick.?.cluster = .{ .self = "here", .peers = &peers, .cold_delay_ms = 10_000 };
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    const got = sh.take(&slot, arena);
    try std.testing.expectEqual(@as(u64, 6), got.task.picked);
    try std.testing.expectEqualStrings("{\"handle\":\"h-warm\"}", s.nth("FetchSingleTask", 0).body);
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "picked job 'lint' (job 6) by its handle: " ++
        "the memory gate has room for it (warm=1") != null);
    pg.gate.leave(true);
    try std.testing.expect(pg.gate.take(got.task.picked));

    // Only the cold job left: not taken, and not fetched for, while it is younger than the delay.
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 1), s.count("FetchSingleTask"));
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchTask"));
    // Seen long enough ago (the pick's clock moved on): taken, though cold.
    sh.pick.?.seen.getPtr(7).?.* -= 10_000;
    try s.reply("FetchSingleTask", "200 OK", single_task);
    try std.testing.expectEqual(@as(u64, 7), sh.take(&slot, arena).task.picked);
    try std.testing.expectEqualStrings("{\"handle\":\"h-cold\"}", s.nth("FetchSingleTask", 1).body);
}

test "in a cluster, no job waiting means looking again, not fetching what the instance gives" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    try pg.init(&r, 1536 + 8000);
    // Forgejo answers `null` when nothing waits; FetchTask would bring a task, passing the pick by.
    try s.reply("admin/actions/runners/jobs?labels=ubuntu", "200 OK", "null");
    try s.reply("FetchTask", "200 OK", try tasksAnswer(arena, &.{51}));
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    defer sh.drop(c);
    const peers = [_]pick_mod.Peer{ .{ .name = "here" }, .{ .name = "there" } };
    sh.pick.?.cluster = .{ .self = "here", .peers = &peers, .cold_delay_ms = 0 };
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchTask"));
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchSingleTask"));
}

test "in a cluster one machine keeps room for a job held past the age step, and every machine from twice it" {
    const peers = [_]pick_mod.Peer{ .{ .name = "a" }, .{ .name = "b" }, .{ .name = "c" } };
    const step = 60_000;
    for (1..50) |id| {
        var keepers: usize = 0;
        for (peers) |p| {
            const cl: pick_mod.Cluster = .{ .self = p.name, .peers = &peers, .cold_delay_ms = 0 };
            try std.testing.expectEqual(@as(u64, 0), Shared.keepRoomFor(cl, id, 2_600, step - 1, step));
            if (Shared.keepRoomFor(cl, id, 2_600, step, step) == id) keepers += 1;
            try std.testing.expectEqual(@as(u64, id), Shared.keepRoomFor(cl, id, 2_600, 2 * step, step));
        }
        try std.testing.expectEqual(@as(usize, 1), keepers);
    }
    // Alone, a machine keeps room from the age step, as before.
    try std.testing.expectEqual(@as(u64, 5), Shared.keepRoomFor(null, 5, 2_600, step, step));
    try std.testing.expectEqual(@as(u64, 0), Shared.keepRoomFor(null, 0, 2_600, 2 * step, step));
}

test "a Forgejo pick whose look fails fetches as without it, and says so once (#231)" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    const arena = r.arena.allocator();
    var pg: PickGate = .{};
    try pg.init(&r, 8000);
    try s.replyAlways("admin/actions/runners/jobs?labels=ubuntu", "403 Forbidden", "{\"message\":\"token does not have at least one of required scope(s)\"}");
    try s.reply("FetchTask", "200 OK", try tasksAnswer(arena, &.{51}));
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"3\"}");
    var c = r.runner();
    c.gate = &pg.gate;
    var buf: [64]u8 = undefined;
    var sh = pickShared(s, &buf);
    defer sh.drop(c);
    var slot: Slot = .{ .shared = &sh, .c = c, .index = 0 };
    try std.testing.expectEqual(@as(i64, 51), sh.take(&slot, arena).task.task.id);
    try std.testing.expectEqual(@as(usize, 0), sh.queued.items.len);
    try std.testing.expect(sh.take(&slot, arena) == .none);
    try std.testing.expectEqual(@as(usize, 2), s.count("FetchTask"));
    try std.testing.expectEqual(@as(usize, 0), s.count("FetchSingleTask"));
    const log = r.out.written();
    const said = "kind=forgejo_job_pick_failed";
    const at = std.mem.indexOf(u8, log, said).?;
    try std.testing.expect(std.mem.indexOf(u8, log[at + said.len ..], said) == null);
}

test "a pool registers once, keeps the registration, fetches, runs the task and reports it" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    const s = &r.server;
    const reg =
        \\{"runner":{"id":"7","uuid":"uuid-7","token":"runner-token-7","name":"zig-ab","labels":["self-hosted"]}}
    ;
    try s.reply("Register", "200 OK", reg);
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    try s.reply("FetchTask", "500 Internal Server Error", "{\"code\":\"internal\",\"message\":\"db is busy\"}");
    try s.reply("FetchTask", "200 OK", @embedFile("testdata/fetch-task.json"));
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    try std.testing.expectEqual(loop.Exit.done, try r.runUntil(4));

    // The task is described by names, run (here it fails: no engine) and reported before the
    // runner asks again.
    try std.testing.expect(s.count("FetchTask") >= 4);
    const log = r.out.written();
    try std.testing.expect(std.mem.indexOf(u8, log, "registered runner 'zig-ab' (id 7)") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "kind=gitea_fetch_failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "fetched task 1: workflow \"probe\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "NOT RUN") == null);
    const last = s.nth("UpdateTask", s.count("UpdateTask") - 1).body;
    try std.testing.expect(std.mem.indexOf(u8, last, "\"result\":\"RESULT_FAILURE\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, last, "\"stoppedAt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.nth("UpdateLog", s.count("UpdateLog") - 1).body, "\"noMore\":true") != null);
    // No credential, the runner's or the instance's, and no secret value, reaches the log.
    for ([_][]const u8{ "registration-secret", "runner-token-7", "uuid-7" }) |secret| {
        try std.testing.expect(std.mem.indexOf(u8, log, secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), secret) == null);
    }
    // The version the instance gave goes back on the next ask; the runner's headers on each.
    try std.testing.expectEqualStrings("{}", s.nth("FetchTask", 0).body);
    try std.testing.expectEqualStrings("{\"tasksVersion\":\"1\"}", s.nth("FetchTask", 1).body);
    try std.testing.expectEqualStrings("runner-token-7", s.nth("FetchTask", 2).token);
    try std.testing.expectEqualStrings("uuid-7", s.nth("FetchTask", 2).uuid);
    // Gitea is sent no request key, a fetch after a failed one included.
    for (0..3) |i| try std.testing.expectEqualStrings("", s.nth("FetchTask", i).request_key);

    // A restart finds the registration: it declares, and does not register again.
    r.out.clearRetainingCapacity();
    try s.reply("Declare", "200 OK", reg);
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    try std.testing.expectEqual(loop.Exit.done, try r.runUntil(4));
    try std.testing.expectEqual(@as(usize, 1), s.count("Register"));
    try std.testing.expectEqual(@as(usize, 1), s.count("Declare"));
    try std.testing.expectEqualStrings("runner-token-7", s.nth("Declare", 0).token);
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "registered earlier") != null);
}

test "a runner the instance has forgotten stops the pool with the instance's reason" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    try s.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-x\",\"token\":\"runner-token-x\",\"name\":\"zig-ab\"}}");
    try s.reply("FetchTask", "401 Unauthorized", "{\"code\":\"unauthenticated\",\"message\":\"unregistered runner\"}");
    try std.testing.expectEqual(loop.Exit.github, try r.runUntil(1));
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "kind=gitea_runner_unknown") != null);
    // Forgejo is sent no capabilities.
    try std.testing.expect(std.mem.indexOf(u8, s.nth("Register", 0).body, "capabilities") == null);
}

/// The idle test's clock (`Idle.clock`): moved by the test.
var idle_now: std.atomic.Value(i64) = .init(0);

fn idleClock(_: std.Io) i64 {
    return idle_now.load(.acquire);
}

test "a Gitea pool with no task stops after RUNNER_IDLE_EXIT and exits with the idle code" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    const s = &r.server;
    try s.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-7\",\"token\":\"runner-token-7\",\"name\":\"zig-ab\"}}");
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    const io = std.testing.io;
    var idle: Idle = .init(io, 15 * std.time.ms_per_min, 0);
    idle.clock = idleClock;
    idle.step_ms = 10;
    idle_now.store(0, .release);
    var c = r.runner();
    c.idle = &idle;
    defer loop.idle_stop.store(false, .release);
    const T = struct {
        fn go(cc: loop.Runner, out: *loop.Exit) void {
            out.* = pool(cc, 1, {}) catch .config;
        }
    };
    var code: loop.Exit = .done;
    const t = try std.Thread.spawn(.{}, T.go, .{ c, &code });
    // Fetches that find nothing do not hold the pool up, and do not reset its idle time.
    while (s.count("FetchTask") < 2) try io.sleep(.fromMilliseconds(5), .awake);
    idle_now.store(15 * std.time.ms_per_min, .release);
    t.join();
    try std.testing.expectEqual(loop.Exit.idle, code);
    try std.testing.expect(std.mem.indexOf(u8, r.out.written(), "idle: no job for 900 s") != null);
}

test "a refused registration token stops the pool and says so, with no token" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    try r.server.reply("Register", "400 Bad Request", "{\"code\":\"invalid_argument\",\"message\":\"runner registration token not found\"}");
    var warm: FakeWarm = .{};
    try std.testing.expectEqual(loop.Exit.github, try pool(r.runner(), 1, &warm));
    try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "runner registration token not found") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "registration-secret") == null);
    try std.testing.expectEqual(@as(usize, 0), r.server.count("FetchTask"));
    // Nothing is downloaded for a runner the instance would not take (#799).
    try std.testing.expectEqual(@as(u32, 0), warm.runs);
}

/// The start's downloads (`main.WarmUp`), counted: whether the pool made them, and with what answer.
const FakeWarm = struct {
    runs: u32 = 0,
    exit: ?loop.Exit = null,

    fn run(w: *FakeWarm) !?loop.Exit {
        w.runs += 1;
        return w.exit;
    }
};

test "the start's downloads are made once the instance took the registration, and can stop the pool" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    const reg = "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-x\",\"token\":\"runner-token-x\",\"name\":\"zig-ab\"}}";
    try r.server.reply("Register", "200 OK", reg);
    // A machine that cannot run native steps: the pool stops with the warm's code, asking for no task.
    var refused: FakeWarm = .{ .exit = .native };
    try std.testing.expectEqual(loop.Exit.native, try pool(r.runner(), 1, &refused));
    try std.testing.expectEqual(@as(u32, 1), refused.runs);
    try std.testing.expectEqual(@as(usize, 0), r.server.count("FetchTask"));

    // A usable one: warmed once, then the runners ask (here a stop comes first: they ask nothing).
    try r.server.reply("Declare", "200 OK", reg);
    var warm: FakeWarm = .{};
    _ = loop.stop_signals.fetchAdd(1, .acq_rel);
    defer loop.stop_signals.store(0, .release);
    try std.testing.expectEqual(loop.Exit.done, try pool(r.runner(), 1, &warm));
    try std.testing.expectEqual(@as(u32, 1), warm.runs);
    try std.testing.expectEqual(@as(usize, 1), r.server.count("Declare"));
}

/// A pool that is told to stop before its first fetch: only its start is run.
fn startOnly(r: *Rig) !loop.Exit {
    _ = loop.stop_signals.fetchAdd(1, .acq_rel);
    defer loop.stop_signals.store(0, .release);
    return pool(r.runner(), 1, {});
}

const forge_reg = "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-x\",\"token\":\"runner-token-x\",\"name\":\"zig-ab\"}}";

test "on Forgejo a runner with an access token and a scope registers itself, declares its labels, and is kept (#952)" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    r.cfg.gitea_registration_token = "";
    r.cfg.gitea_api_token = "api-tok";
    r.cfg.gitea_scope = "org:acme";
    const path = "orgs/acme/actions/runners";
    try s.reply(path, "201 Created", "{\"id\":7,\"uuid\":\"uuid-c\",\"token\":\"runner-token-c\"}");
    try s.replyAlways("Declare", "200 OK", forge_reg);
    try std.testing.expectEqual(loop.Exit.done, try startOnly(&r));
    const made = s.nth(path, 0);
    try std.testing.expectEqualStrings("POST", made.verb);
    try std.testing.expectEqualStrings("Bearer api-tok", made.authorization);
    try std.testing.expect(std.mem.indexOf(u8, made.body, "\"name\":\"") != null);
    // Declared as the runner it was made, with no registration token anywhere.
    try std.testing.expectEqualStrings("uuid-c", s.nth("Declare", 0).uuid);
    try std.testing.expectEqualStrings("runner-token-c", s.nth("Declare", 0).token);
    try std.testing.expectEqual(@as(usize, 0), s.count("Register"));
    // Kept: started again without the access token, it is the same runner.
    r.cfg.gitea_api_token = "";
    try std.testing.expectEqual(loop.Exit.done, try startOnly(&r));
    try std.testing.expectEqual(@as(usize, 1), s.count(path));
    try std.testing.expectEqualStrings("uuid-c", s.nth("Declare", 1).uuid);
    for ([_][]const u8{ r.out.written(), r.err_out.written() }) |said| {
        try std.testing.expect(std.mem.indexOf(u8, said, "runner-token-c") == null);
        try std.testing.expect(std.mem.indexOf(u8, said, "api-tok") == null);
    }
}

test "on Gitea, and a Forgejo with no call to create a runner, it registers with a token it makes (#952)" {
    for ([_][]const u8{ "gitea", "forgejo" }) |platform| {
        var r: Rig = undefined;
        try r.init(platform);
        defer r.deinit();
        const s = &r.server;
        r.cfg.gitea_registration_token = "";
        r.cfg.gitea_api_token = "api-tok";
        r.cfg.gitea_scope = "repo:o/r";
        const forgejo = std.mem.eql(u8, platform, "forgejo");
        if (forgejo) try s.reply("repos/o/r/actions/runners", "405 Method Not Allowed", "");
        try s.reply("repos/o/r/actions/runners/registration-token", "200 OK", "{\"token\":\"made-reg\"}");
        try s.reply("Register", "200 OK", forge_reg);
        try std.testing.expectEqual(loop.Exit.done, try startOnly(&r));
        try std.testing.expectEqual(@as(usize, @intFromBool(forgejo)), s.count("repos/o/r/actions/runners"));
        try std.testing.expect(std.mem.indexOf(u8, s.nth("Register", 0).body, "\"made-reg\"") != null);
    }
}

test "an access token the forge refuses for the scope stops the pool with its words, and no token (#952)" {
    for ([_][]const u8{ "gitea", "forgejo" }) |platform| {
        var r: Rig = undefined;
        try r.init(platform);
        defer r.deinit();
        r.cfg.gitea_registration_token = "";
        r.cfg.gitea_api_token = "api-tok";
        r.cfg.gitea_scope = "admin";
        const path = if (std.mem.eql(u8, platform, "forgejo")) "admin/actions/runners" else "admin/actions/runners/registration-token";
        try r.server.reply(path, "403 Forbidden", "{\"message\":\"required scope(s): [write:admin]\"}");
        try std.testing.expectEqual(loop.Exit.github, try pool(r.runner(), 1, {}));
        try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "write:admin") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "http=403") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "api-tok") == null);
        try std.testing.expectEqual(@as(usize, 0), r.server.count("Register"));
    }
}

test "an instance that is down as the pool starts is asked again, and the runner registered once" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    const s = &r.server;
    try s.reply("Register", "502 Bad Gateway", "<html>the proxy is up, the instance is not</html>");
    try s.reply("Register", "429 Too Many Requests", "");
    try s.reply("Register", "200 OK", forge_reg);
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    try std.testing.expectEqual(loop.Exit.done, try r.runUntil(1));
    try std.testing.expectEqual(@as(usize, 3), s.count("Register"));
    try std.testing.expect(s.count("FetchTask") >= 1);
    try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "kind=gitea_start_retry what=register") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "registration-secret") == null);

    // Started again, as after a power cut: the saved runner is declared until the instance answers.
    const fetches = s.count("FetchTask");
    try s.reply("Declare", "503 Service Unavailable", "");
    try s.reply("Declare", "500 Internal Server Error", "{\"code\":\"unknown\",\"message\":\"update runner: db is down\"}");
    try s.reply("Declare", "200 OK", forge_reg);
    try std.testing.expectEqual(loop.Exit.done, try r.runUntil(fetches + 1));
    try std.testing.expectEqual(@as(usize, 3), s.count("Declare"));
    try std.testing.expectEqual(@as(usize, 3), s.count("Register"));
}

test "a runner Forgejo created is declared until the instance answers, and never created twice" {
    var r: Rig = undefined;
    try r.init("forgejo");
    defer r.deinit();
    const s = &r.server;
    r.cfg.gitea_registration_token = "";
    r.cfg.gitea_api_token = "api-tok";
    r.cfg.gitea_scope = "org:acme";
    // Not kept on disk either: the state directory is a link to nowhere.
    try r.dir.dir.symLink(std.testing.io, "gone/state", "link", .{});
    r.cfg.state_dir = try std.fs.path.join(r.arena.allocator(), &.{ r.cfg.state_dir, "link" });
    const path = "orgs/acme/actions/runners";
    try s.reply(path, "503 Service Unavailable", "");
    try s.reply(path, "201 Created", "{\"id\":7,\"uuid\":\"uuid-c\",\"token\":\"runner-token-c\"}");
    try s.reply("Declare", "503 Service Unavailable", "");
    try s.reply("Declare", "200 OK", forge_reg);
    try s.replyAlways("FetchTask", "200 OK", "{\"tasksVersion\":\"1\"}");
    try std.testing.expectEqual(loop.Exit.done, try r.runUntil(1));
    try std.testing.expectEqual(@as(usize, 2), s.count(path));
    try std.testing.expectEqual(@as(usize, 2), s.count("Declare"));
    try std.testing.expectEqualStrings("uuid-c", s.nth("FetchTask", 0).uuid);
}

test "registrations whose answers are lost end the start: each may have made a runner" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    r.cfg.gitea_fetch_interval_secs = 0;
    for (0..unsure_max) |_| try r.server.replyLost("Register", forge_reg);
    try std.testing.expectEqual(loop.Exit.github, try pool(r.runner(), 1, {}));
    try std.testing.expectEqual(@as(usize, unsure_max), r.server.count("Register"));
}

test "a stop ends the wait for an instance that is down, and a token Gitea does not know is no outage" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    r.cfg.gitea_fetch_interval_secs = 60;
    try r.server.replyAlways("Register", "503 Service Unavailable", "");
    const Stopper = struct {
        fn run(s: *testserver.Server) void {
            while (s.count("Register") == 0) std.testing.io.sleep(.fromMilliseconds(5), .awake) catch return;
            _ = loop.stop_signals.fetchAdd(1, .acq_rel);
        }
    };
    const t = try std.Thread.spawn(.{}, Stopper.run, .{&r.server});
    const code = pool(r.runner(), 1, {});
    t.join();
    loop.stop_signals.store(0, .release);
    try std.testing.expectEqual(loop.Exit.done, try code);
    try std.testing.expectEqual(@as(usize, 1), r.server.count("Register"));

    try r.server.reply("Register", "500 Internal Server Error", "{\"code\":\"unknown\",\"message\":\"runner registration token not found\"}");
    try std.testing.expectEqual(loop.Exit.github, try pool(r.runner(), 1, {}));
}

test "with no saved registration and no token the pool asks for one" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    r.cfg.gitea_registration_token = "";
    try std.testing.expectEqual(loop.Exit.config, try pool(r.runner(), 1, {}));
    try std.testing.expect(std.mem.indexOf(u8, r.err_out.written(), "RUNNER_GITEA_REGISTRATION_TOKEN") != null);
    try std.testing.expectEqual(@as(usize, 0), r.server.count("Register"));
}

test "a stop before the first ask fetches nothing" {
    var r: Rig = undefined;
    try r.init("gitea");
    defer r.deinit();
    try r.server.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-x\",\"token\":\"runner-token-x\",\"name\":\"zig-ab\"}}");
    _ = loop.stop_signals.fetchAdd(1, .acq_rel);
    defer loop.stop_signals.store(0, .release);
    try std.testing.expectEqual(loop.Exit.done, try pool(r.runner(), 2, {}));
    try std.testing.expectEqual(@as(usize, 0), r.server.count("FetchTask"));
}
