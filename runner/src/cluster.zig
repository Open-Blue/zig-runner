//! The cluster: a runner's pool that tells a coordinator how it is doing, and the coordinator, which
//! is `zig-runner scale` with `SCALE_LISTEN`. The coordinator wakes one machine at a time, and only
//! for a job that no machine awake has room for. It tells a machine to take no new job (a drain) for
//! one of two reasons: it runs nothing and others have room, so that it reaches its idle exit
//! (`RUNNER_IDLE_EXIT`); or a heavy job would have to wait there, and would start at once on another.
//!
//! Every forge's jobs still reach a runner from the forge alone: nothing here hands out a job, or
//! can lose one. What the coordinator says is a hint that expires (`expiry_ms`): with no
//! coordinator, one that cannot be reached or one that is wrong, a pool takes jobs as if there
//! were none.
//!
//! The protocol: every `beat_ms` the pool POSTs a `Beat` to `path` and is answered a `Hint`, each a
//! line of JSON after the line of its signature, an HMAC-SHA256 with the key the two share. The key
//! says which machine it is: no two machines have the same. A beat has the time it was made, and one
//! that is not later than the machine's last, or is more than `skew_ms` off, is refused, so one
//! recorded on the network cannot be played back; an answer's signature is over its beat's, so it
//! answers that one alone. Fields a side does not know are left alone. Nothing secret is in either.
const std = @import("std");
const logfmt = @import("logfmt.zig");
const loop = @import("loop.zig");
const net_client = @import("net_client.zig");
const env_file = @import("env_file.zig");
const http = @import("github/http.zig");
const admission = @import("admission.zig");
const sayLine = @import("loop/exchange.zig").sayLine;

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

/// Where beats are posted.
const path = "/v1/heartbeat";
/// Between two beats of a machine.
const beat_ms = 3 * std.time.ms_per_s;
/// How long a hint holds, and how long after its last beat a machine counts as awake: three beats
/// may be lost.
const expiry_ms = 10 * std.time.ms_per_s;
/// The most a machine's clock may be off the coordinator's.
const skew_ms = 30 * std.time.ms_per_s;
/// How long a job may wait although a machine awake says it has room for it, before another is woken
/// for it: what the machine says may be wrong (its forge does not reach it, a label it lacks).
const patience_ms = 60 * std.time.ms_per_s;
/// How long a machine must have had room without a break before another is drained onto it.
const spare_ms = 60 * std.time.ms_per_s;
/// How long a machine that was held back for want of room takes jobs before it is again: each time
/// costs its runners a registration.
const steer_pause_ms = 20 * std.time.ms_per_s;
/// How long a machine is not held back after a job waited out `patience_ms`: one that says it has
/// room does not take jobs.
const distrust_ms = 10 * std.time.ms_per_min;
/// How often a pool looks whether its load changed, to say so before the next beat is due.
const look_ms = 50;
/// The longest message either side reads.
const max_message = 4096;
/// The shortest key: 32 characters, as `openssl rand -hex 32` makes 64.
const min_key = 32;

/// What a pool says of its machine.
const Beat = struct {
    /// When it was made (the wall clock, ms).
    ts_ms: i64,
    /// Jobs running, waiting at the memory gate or about to start; and how many more there is room
    /// for (`Admission.load`).
    jobs: u32,
    room: u32,
    /// `Admission.Load`; 0 from a runner that does not say.
    need_mb: u32 = 0,
    free_mb: u32 = 0,
    /// The pool stops when it has been idle for a while (`RUNNER_IDLE_EXIT`): draining a machine
    /// that never does would spare nothing.
    idle_exit: bool,
};

/// What the coordinator answers.
const Hint = struct {
    /// Take no new job.
    drain: bool,
    expires_in_ms: i64,
};

/// `json` after its signature: `<hex>\n<json>`. `context` is what it is an answer to, or which kind
/// of message it is, so that neither can stand for the other.
fn seal(arena: Allocator, key: []const u8, context: []const u8, json: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}\n{s}", .{ &sign(key, context, json), json });
}

/// The JSON of a message sealed with `key` for `context`, or null.
fn open(key: []const u8, context: []const u8, message: []const u8) ?[]const u8 {
    const mac_len = 2 * Hmac.mac_length;
    if (message.len <= mac_len or message[mac_len] != '\n') return null;
    const json = message[mac_len + 1 ..];
    if (!std.crypto.timing_safe.eql([mac_len]u8, message[0..mac_len].*, sign(key, context, json))) return null;
    return json;
}

fn sign(key: []const u8, context: []const u8, json: []const u8) [2 * Hmac.mac_length]u8 {
    var h: Hmac = .init(key);
    h.update("zig-runner cluster 1\n");
    h.update(context);
    h.update("\n");
    h.update(json);
    var mac: [Hmac.mac_length]u8 = undefined;
    h.final(&mac);
    return std.fmt.bytesToHex(mac, .lower);
}

const beat_context = "beat";

/// The signature a sealed message starts with: an answer's context.
fn signature(message: []const u8) []const u8 {
    return message[0..@min(message.len, 2 * Hmac.mac_length)];
}

const KeyError = error{ ReadableByOthers, KeyTooShort };

/// A file with keys in it, which only its owner may read.
fn readSecret(arena: Allocator, io: Io, file: []const u8) ![]const u8 {
    if (env_file.readableByOthers(io, file) != null) return error.ReadableByOthers;
    return Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(64 * 1024));
}

fn checkKey(key: []const u8) KeyError![]const u8 {
    return if (key.len < min_key) error.KeyTooShort else key;
}

/// The key in the file `RUNNER_CLUSTER_KEY_FILE` names.
pub fn readKey(arena: Allocator, io: Io, file: []const u8) ![]const u8 {
    return checkKey(std.mem.trim(u8, try readSecret(arena, io, file), " \t\r\n"));
}

/// What is wrong with a key or a file of them, for the log.
pub fn explainKey(e: anyerror) []const u8 {
    return switch (e) {
        error.ReadableByOthers => "it holds a key: only its owner may read it (chmod 600)",
        error.KeyTooShort => "a key is at least 32 characters: openssl rand -hex 32",
        else => @errorName(e),
    };
}

// The pool's side.

/// Tells the coordinator how the pool is doing, and does what it answers.
pub const Agent = struct {
    c: loop.Runner,
    memory: *admission.Admission,
    /// `RUNNER_CLUSTER_COORDINATOR`.
    url: []const u8,
    key: []const u8,
    /// The last beat's outcome, said when it changes.
    said: enum { nothing, joined, lost } = .nothing,
    draining: bool = false,
    /// What the last beat said, and the gate's count of changes before it was read.
    sent: admission.Admission.Load = .{ .jobs = 0, .room = 0 },
    seen: u32 = 0,
    /// Why the last beat got no answer.
    why: net_client.Why = .{},

    /// Beats until cancelled with the pool, or until the pool stops: what a stopping pool has room
    /// for is nobody's.
    pub fn run(a: *Agent) void {
        var arena_state: std.heap.ArenaAllocator = .init(a.c.gpa);
        defer arena_state.deinit();
        while (!loop.stopRequested()) {
            _ = arena_state.reset(.retain_capacity);
            if (a.beat(arena_state.allocator())) |hint| a.obey(hint) else |e| switch (e) {
                error.Canceled => return,
                // The last hint runs out by itself.
                else => a.lost(e),
            }
            a.untilNext() catch return;
        }
    }

    /// Until the next beat is due: in `beat_ms`, or as soon as a job came or went, or a heavy one
    /// began or ceased to fit. GitHub can hand out the next job seconds after this one.
    fn untilNext(a: *Agent) error{Canceled}!void {
        var left: i64 = beat_ms;
        while (left > 0) : (left -= look_ms) {
            try a.c.io.sleep(.fromMilliseconds(look_ms), .awake);
            const now = a.memory.changes();
            if (now == a.seen) continue;
            a.seen = now;
            const load = a.memory.load();
            if (load.jobs != a.sent.jobs or load.short() != a.sent.short()) return;
        }
    }

    fn beat(a: *Agent, arena: Allocator) !Hint {
        a.why = .{};
        a.seen = a.memory.changes();
        const load = a.memory.load();
        a.sent = load;
        const json = try std.json.Stringify.valueAlloc(arena, Beat{
            .ts_ms = wallMs(a.c.io),
            .jobs = load.jobs,
            .room = load.room,
            .need_mb = load.need_mb,
            .free_mb = load.free_mb,
            .idle_exit = a.c.cfg.idle_exit_secs > 0,
        }, .{});
        const message = try seal(arena, a.key, beat_context, json);
        const r = try net_client.fetch(arena, a.c.io, .{
            .method = .POST,
            .url = try std.fmt.allocPrint(arena, "{s}" ++ path, .{a.url}),
            .payload = message,
            .max_redirects = 0,
            .max_response = max_message,
            .deadline = .fromMilliseconds(expiry_ms / 2),
            .log = false,
            .why = &a.why,
        });
        switch (r.status) {
            .ok => {},
            .unauthorized => return error.KeyRefused,
            .conflict => return error.ClockOff,
            else => return error.Refused,
        }
        const answer = open(a.key, signature(message), r.body) orelse return error.AnswerNotSigned;
        return std.json.parseFromSliceLeaky(Hint, arena, answer, .{ .ignore_unknown_fields = true }) catch
            error.BadAnswer;
    }

    fn obey(a: *Agent, hint: Hint) void {
        if (a.said != .joined) a.c.log.say("cluster: the coordinator hears this machine " ++
            "(RUNNER_CLUSTER_COORDINATOR)") catch |e| std.log.debug("cluster: log: {t}", .{e});
        a.said = .joined;
        if (hint.drain != a.draining) loop.sayUnallocated(a.c, "cluster: {s}", .{
            if (hint.drain) "drained: this machine takes no new job" else "no longer drained",
        });
        a.draining = hint.drain;
        // No hint holds longer than one of ours would, whatever the coordinator says.
        const now_ms = awakeMs(a.c.io);
        a.memory.drainUntil(if (hint.drain) now_ms + std.math.clamp(hint.expires_in_ms, 0, expiry_ms) else now_ms);
    }

    fn lost(a: *Agent, e: anyerror) void {
        if (a.said != .lost) sayLine(a.c, .warn, "cluster_coordinator_lost", "url={f} err={t} why={f} detail={f}", .{
            logfmt.q(a.url),
            e,
            logfmt.q(a.why.text()),
            logfmt.q(switch (e) {
                error.KeyRefused => "it knows no machine by this key (RUNNER_CLUSTER_KEY_FILE)",
                error.ClockOff => "the two machines' clocks differ, or two pools share this key",
                error.AnswerNotSigned => "its answer is not signed with this machine's key",
                else => "jobs are taken as if there were no coordinator",
            }),
        });
        a.said = .lost;
        a.draining = false;
    }
};

fn wallMs(io: Io) i64 {
    return Io.Clock.real.now(io).toMilliseconds();
}

fn awakeMs(io: Io) i64 {
    return Io.Clock.awake.now(io).toMilliseconds();
}

// The coordinator's side.

/// A machine the coordinator can wake and hears from: a rule of the scaler's (`scale.Rule`) whose
/// name has a key.
pub const Member = struct {
    name: []const u8,
    key: []const u8,
    /// The labels of each of its rules: a job is for this machine when it matches one.
    rules: []const []const []const u8,
    /// Its command's index in the scaler's list, and its place in the rules file: machines are
    /// woken from the first, and spared from the last.
    command: usize,
    /// The last beat: when it came (the coordinator's awake clock), and the time in it.
    heard_ms: ?i64 = null,
    ts_ms: i64 = std.math.minInt(i64),
    beat: Beat = .{ .ts_ms = 0, .jobs = 0, .room = 0, .idle_exit = false },
    /// Since when it has had room at every beat.
    spare_since_ms: ?i64 = null,
    /// Told to take no new job: to be spared, or because a heavy one would wait here (`canSteer`).
    draining: bool = false,
    steered: bool = false,
    /// Not steered again before this.
    steer_from_ms: i64 = std.math.minInt(i64),
    /// A busy machine was short of room that this one had: not spared before this, so that its
    /// runners do not register again for each job of the other.
    spare_from_ms: i64 = std.math.minInt(i64),
    /// A job needs it: not drained before this.
    wanted_until_ms: i64 = std.math.minInt(i64),

    pub fn takes(m: *const Member, labels: []const []const u8) bool {
        for (m.rules) |r| if (matches(r, labels)) return true;
        return false;
    }

    /// Whether every job for `other` is one for this machine too.
    fn covers(m: *const Member, other: *const Member) bool {
        for (other.rules) |r| if (!m.takes(r)) return false;
        return true;
    }

    fn awake(m: *const Member, now_ms: i64) bool {
        return now_ms - (m.heard_ms orelse return false) < expiry_ms;
    }

    fn held(m: *const Member) bool {
        return m.draining or m.steered;
    }

    fn short(m: *const Member) bool {
        return m.beat.need_mb > m.beat.free_mb;
    }

    /// Whether a job too heavy for the busy `m` is better off here: it takes every job `m` does, and
    /// has the room now. With nothing running it starts any job, so the margin an estimate has
    /// (a tenth) need not fit.
    fn relieves(o: *const Member, m: *const Member, now_ms: i64) bool {
        if (o == m or !m.short() or o.short() or !o.awake(now_ms) or o.beat.room == 0) return false;
        const need = if (o.beat.need_mb == 0) m.beat.need_mb - m.beat.need_mb / 10 else m.beat.need_mb;
        return o.beat.free_mb >= need and o.covers(m);
    }

    fn spare(m: *const Member, now_ms: i64) bool {
        return now_ms - (m.spare_since_ms orelse return false) >= spare_ms;
    }
};

/// Whether a job asking for `job_labels` (its `runs-on`) is one for `rule_labels`'s machine: it
/// asks for every one of them, and perhaps more. Without regard to case, as GitHub matches labels.
pub fn matches(rule_labels: []const []const u8, job_labels: []const []const u8) bool {
    for (rule_labels) |want| {
        for (job_labels) |have| {
            if (std.ascii.eqlIgnoreCase(want, have)) break;
        } else return false;
    }
    return true;
}

/// What the machines said last and what is decided from it. Time is passed in, so tests say what
/// happens after a minute without waiting one.
pub const Coordinator = struct {
    gpa: Allocator,
    io: Io,
    mu: Io.Mutex = .init,
    members: []Member,
    /// When it began to listen: until `expiry_ms` later, a machine not heard may yet be awake.
    started_ms: i64,
    /// Since when each queued job has had a machine awake with room for it, by its id.
    covered: std.AutoHashMapUnmanaged(u64, i64) = .empty,
    /// Beats refused since the last one said.
    refused: u32 = 0,
    refused_said_ms: ?i64 = null,

    pub fn deinit(c: *Coordinator) void {
        c.covered.deinit(c.gpa);
    }

    /// Whether every machine that is awake has had the time to say so.
    pub fn settled(c: *const Coordinator, now_ms: i64) bool {
        return now_ms - c.started_ms >= expiry_ms;
    }

    /// Whether `m` is awake, and whether it was heard at or after `since_ms`.
    pub fn heard(c: *Coordinator, m: *const Member, now_ms: i64, since_ms: i64) struct { awake: bool, since: bool } {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        return .{ .awake = m.awake(now_ms), .since = (m.heard_ms orelse return .{ .awake = false, .since = false }) >= since_ms };
    }

    /// Those of `jobs` (each with an `id` and `labels`) that are for one of the machines and that no
    /// machine awake has room for, a unit of room counted for each. A machine that is drained is let
    /// take jobs again when the others' room does not do.
    pub fn uncovered(c: *Coordinator, comptime Job: type, arena: Allocator, now_ms: i64, jobs: []const Job) ![]const *const Job {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        const room = try arena.alloc(u32, c.members.len);
        for (c.members, room) |*m, *r| r.* = if (m.awake(now_ms)) m.beat.room else 0;
        var out: std.ArrayList(*const Job) = .empty;
        var still: std.AutoHashMapUnmanaged(u64, i64) = .empty;
        errdefer still.deinit(c.gpa);
        for (jobs) |*job| {
            const by = c.taker(job.labels, room) orelse {
                for (c.members) |*m| if (m.takes(job.labels)) {
                    try out.append(arena, job);
                    break;
                };
                continue;
            };
            room[by] -= 1;
            const since = c.covered.get(job.id) orelse now_ms;
            if (now_ms - since < patience_ms) {
                try still.put(c.gpa, job.id, since);
                if (c.members[by].held()) c.members[by].wanted_until_ms = now_ms + spare_ms;
                continue;
            }
            // Waited too long for what was said to be there. The count starts again: another
            // machine is woken for it once, not one at every poll.
            for (c.members) |*m| if (m.held() and m.takes(job.labels)) {
                m.wanted_until_ms = now_ms + distrust_ms;
            };
            try out.append(arena, job);
        }
        c.covered.deinit(c.gpa);
        c.covered = still;
        return out.items;
    }

    /// The machine whose room a job asking for `labels` is counted against: one that is not
    /// drained, if there is one.
    fn taker(c: *const Coordinator, labels: []const []const u8, room: []const u32) ?usize {
        var drained: ?usize = null;
        for (c.members, room, 0..) |*m, r, i| {
            if (r == 0 or !m.takes(labels)) continue;
            if (!m.held()) return i;
            drained = drained orelse i;
        }
        return drained;
    }

    /// What a beat did: whether its machine is to be drained from here on, and what changed, for
    /// the log.
    const Heard = struct { drain: bool, steered: bool, drain_changed: bool, woke: bool };

    /// `m` said `b` at `now_ms`; null when the beat's time is not one to believe (`wall_ms` is the
    /// coordinator's).
    fn heardFrom(c: *Coordinator, m: *Member, b: Beat, now_ms: i64, wall_ms: i64) ?Heard {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        if (b.ts_ms <= m.ts_ms or @abs(b.ts_ms -| wall_ms) > skew_ms) return null;
        const woke = !m.awake(now_ms);
        if (woke) {
            m.spare_since_ms = null;
            m.draining = false;
            m.steered = false;
        }
        m.ts_ms = b.ts_ms;
        m.heard_ms = now_ms;
        m.beat = b;
        m.spare_since_ms = if (b.room > 0) m.spare_since_ms orelse now_ms else null;
        const was = m.held();
        for (c.members) |*o| if (o.awake(now_ms) and m.relieves(o, now_ms)) {
            m.spare_from_ms = now_ms + spare_ms;
        };
        m.draining = c.canSpare(m, now_ms);
        const steered = c.canSteer(m, now_ms);
        if (m.steered and !steered) m.steer_from_ms = now_ms + steer_pause_ms;
        m.steered = steered;
        return .{ .drain = m.held(), .steered = steered, .drain_changed = m.held() != was, .woke = woke };
    }

    /// Whether `m`'s jobs are better taken by another: the heaviest it knows would have to wait
    /// there, and would start now elsewhere (`Member.relieves`). Only for a machine that takes jobs:
    /// not one drained, and not one that is itself short of room, so never two for each other. One
    /// that relieves another is not spared (`spare_from_ms`).
    fn canSteer(c: *const Coordinator, m: *const Member, now_ms: i64) bool {
        if (!m.short() or now_ms < m.wanted_until_ms) return false;
        if (!m.steered and now_ms < m.steer_from_ms) return false;
        for (c.members) |*o| {
            if (!o.draining and o.relieves(m, now_ms)) return true;
        }
        return false;
    }

    /// Whether `m`, which runs nothing and would stop for it, can be spared: another machine that
    /// is not drained takes every job it would, and has had room for a while. Of two that run
    /// nothing, the last in the rules file is spared. Each is decided with the others' last
    /// decision, so one that takes jobs is always left.
    fn canSpare(c: *const Coordinator, m: *const Member, now_ms: i64) bool {
        if (!m.beat.idle_exit or m.beat.jobs > 0) return false;
        if (now_ms < @max(m.wanted_until_ms, m.spare_from_ms)) return false;
        for (c.members) |*o| {
            if (o == m or o.draining or !o.awake(now_ms) or !o.spare(now_ms) or !o.covers(m)) continue;
            if (o.beat.jobs > 0 or !o.beat.idle_exit or o.command < m.command) return true;
        }
        return false;
    }

    /// The answer to a message posted to `path`: its status and body.
    fn answer(c: *Coordinator, arena: Allocator, message: []const u8, now_ms: i64, wall_ms: i64) Allocator.Error!Answer {
        const m, const json = for (c.members) |*m| {
            if (open(m.key, beat_context, message)) |json| break .{ m, json };
        } else {
            c.refuse(now_ms);
            return .{ .status = .unauthorized };
        };
        const b = std.json.parseFromSliceLeaky(Beat, arena, json, .{ .ignore_unknown_fields = true }) catch
            return .{ .status = .bad_request };
        const h = c.heardFrom(m, b, now_ms, wall_ms) orelse return .{ .status = .conflict };
        if (h.woke)
            logfmt.info("cluster_awake", "name={f} jobs={d} room={d}", .{ logfmt.q(m.name), b.jobs, b.room });
        if (h.drain_changed)
            logfmt.info("cluster_drain", "name={f} drain={} short_of_room={}", .{ logfmt.q(m.name), h.drain, h.steered });
        const text = try std.json.Stringify.valueAlloc(arena, Hint{ .drain = h.drain, .expires_in_ms = expiry_ms }, .{});
        return .{ .status = .ok, .body = try seal(arena, m.key, signature(message), text) };
    }

    const Answer = struct { status: std.http.Status, body: []const u8 = "" };

    /// Says that beats are refused: at once, then at most every 10 minutes, with how many.
    fn refuse(c: *Coordinator, now_ms: i64) void {
        const count = count: {
            c.mu.lockUncancelable(c.io);
            defer c.mu.unlock(c.io);
            c.refused +|= 1;
            if (c.refused_said_ms) |at| if (now_ms - at < 10 * std.time.ms_per_min) return;
            c.refused_said_ms = now_ms;
            defer c.refused = 0;
            break :count c.refused;
        };
        logfmt.warn("cluster_beat_refused", "count={d} detail={f}", .{
            count, logfmt.q("signed with none of SCALE_CLUSTER_KEYS_FILE's keys"),
        });
    }

    /// The most connections at a time: a beat has one of its own.
    const max_connections = 64;
    /// How long one may take.
    const connection_limit: Io.Duration = .fromSeconds(5);

    /// Listens on `address` and answers beats until cancelled. An address that cannot be listened
    /// on (a tailnet not up yet) is said once and tried again: meanwhile every machine counts as
    /// asleep.
    pub fn listen(c: *Coordinator, address: Io.net.IpAddress) void {
        var said = false;
        var listener = while (true) {
            break address.listen(c.io, .{ .reuse_address = true }) catch |e| {
                if (e == error.Canceled) return;
                if (!said) logfmt.warn("cluster_not_listening", "address={f} err={t}", .{ address, e });
                said = true;
                c.io.sleep(.fromMilliseconds(beat_ms), .awake) catch return;
                continue;
            };
        };
        defer listener.deinit(c.io);
        logfmt.info("cluster_listening", "address={f} machines={d}", .{ address, c.members.len });
        c.serve(&listener);
    }

    fn serve(c: *Coordinator, listener: *Io.net.Server) void {
        var open_now: std.atomic.Value(u32) = .init(0);
        var group: Io.Group = .init;
        defer group.cancel(c.io);
        while (true) {
            const stream = listener.accept(c.io) catch |e| {
                if (e == error.Canceled) return;
                // Out of descriptors, perhaps: not asked again at once.
                c.io.sleep(.fromMilliseconds(100), .awake) catch return;
                continue;
            };
            if (open_now.fetchAdd(1, .acq_rel) < max_connections) {
                if (group.concurrent(c.io, connection, .{ c, stream, &open_now })) |_| continue else |_| {}
            }
            _ = open_now.fetchSub(1, .acq_rel);
            stream.close(c.io);
        }
    }

    fn connection(c: *Coordinator, stream: Io.net.Stream, open_now: *std.atomic.Value(u32)) void {
        defer _ = open_now.fetchSub(1, .acq_rel);
        defer stream.close(c.io);
        const served = http.withinStrict(c.io, connection_limit, one, .{ c, stream }) catch return;
        if (served) |r| r catch |e| std.log.debug("cluster: connection: {t}", .{e});
    }

    /// One connection's one request.
    fn one(c: *Coordinator, stream: Io.net.Stream) anyerror!void {
        var rb: [max_message]u8 = undefined;
        var wb: [max_message]u8 = undefined;
        var r = stream.reader(c.io, &rb);
        var w = stream.writer(c.io, &wb);
        var server = std.http.Server.init(&r.interface, &w.interface);
        var req = try server.receiveHead();
        if (req.head.method != .POST or !std.mem.eql(u8, req.head.target, path))
            return req.respond("", .{ .status = .not_found, .keep_alive = false });
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var body_buf: [512]u8 = undefined;
        const body = try (try req.readerExpectContinue(&body_buf)).allocRemaining(arena, .limited(max_message));
        const a = try c.answer(arena, body, awakeMs(c.io), wallMs(c.io));
        try req.respond(a.body, .{ .status = a.status, .keep_alive = false });
    }
};

/// The keys in the file `SCALE_CLUSTER_KEYS_FILE` names: a machine's name and its key a line, `#`
/// for a comment. Each name and each key once.
pub fn readKeys(arena: Allocator, io: Io, file: []const u8, why: *[]const u8) ![]const Named {
    const text = readSecret(arena, io, file) catch |e| {
        why.* = explainKey(e);
        return error.InvalidKeys;
    };
    return parseKeys(arena, text, why);
}

pub const Named = struct { name: []const u8, key: []const u8 };

/// `why` never has a key in it.
fn parseKeys(arena: Allocator, text: []const u8, why: *[]const u8) error{ InvalidKeys, OutOfMemory }![]const Named {
    var out: std.ArrayList(Named) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        var words = std.mem.tokenizeAny(u8, raw, " \t\r");
        const name = words.next() orelse continue;
        if (name[0] == '#') continue;
        const fault = fault: {
            const key = words.next() orelse break :fault "no key after the name";
            if (words.next() != null) break :fault "more than a name and a key";
            _ = checkKey(key) catch |e| break :fault explainKey(e);
            for (out.items) |k| {
                if (std.mem.eql(u8, k.name, name)) break :fault "a name twice";
                if (std.mem.eql(u8, k.key, key)) break :fault "a key twice: it is how a machine is known";
            }
            try out.append(arena, .{ .name = name, .key = key });
            continue;
        };
        why.* = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ n, fault });
        return error.InvalidKeys;
    }
    if (out.items.len == 0) {
        why.* = "no machine: each line is `name key`";
        return error.InvalidKeys;
    }
    return out.items;
}

/// An address to listen on, `address:port`: null for one that does not parse, has no port, or is
/// every address of the machine (`0.0.0.0`), which would answer on networks it was not meant for.
pub fn listenAddress(text: []const u8) ?Io.net.IpAddress {
    const a = Io.net.IpAddress.parseLiteral(text) catch return null;
    if (a.getPort() == 0) return null;
    const any = switch (a) {
        .ip4 => |v| std.mem.allEqual(u8, &v.bytes, 0),
        .ip6 => |v| std.mem.allEqual(u8, &v.bytes, 0),
    };
    return if (any) null else a;
}

// Tests.

const testing = std.testing;
const minute = std.time.ms_per_min;

/// `n` times `char`: a key no one would have.
pub fn testKey(comptime char: u8, comptime n: usize) *const [n]u8 {
    return comptime &@as([n]u8, @splat(char));
}

test "a message is opened with its key, for what it was sealed for, and unchanged" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const key = testKey('k', 32);
    const sealed = try seal(a.allocator(), key, beat_context, "{\"room\":1}");
    try testing.expectEqualStrings("{\"room\":1}", open(key, beat_context, sealed).?);
    try testing.expectEqual(null, open(testKey('j', 32), beat_context, sealed));
    // A beat sent back is not an answer to it.
    try testing.expectEqual(null, open(key, signature(sealed), sealed));
    const changed = try a.allocator().dupe(u8, sealed);
    changed[changed.len - 2] = '9';
    try testing.expectEqual(null, open(key, beat_context, changed));
    for ([_][]const u8{ "", "{}", sealed[0..64], sealed[0..65] }) |short|
        try testing.expectEqual(null, open(key, beat_context, short));
}

test "the keys file: a name and a key a line, each once, long enough, never said" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var why: []const u8 = "";
    const keys = try parseKeys(a.allocator(), "# two\n\nbig " ++ testKey('b', 32) ++ "\nsmall\t" ++ testKey('s', 64) ++ "\r\n", &why);
    try testing.expectEqual(@as(usize, 2), keys.len);
    try testing.expectEqualStrings("small", keys[1].name);
    try testing.expectEqualStrings(testKey('s', 64), keys[1].key);
    const cases = [_]struct { text: []const u8, why: []const u8 }{
        .{ .text = "\n# none\n", .why = "no machine" },
        .{ .text = "big", .why = "line 1: no key" },
        .{ .text = "big " ++ testKey('b', 31), .why = "at least 32" },
        .{ .text = "big " ++ testKey('b', 32) ++ " more", .why = "more than" },
        .{ .text = "big " ++ testKey('b', 32) ++ "\nbig " ++ testKey('c', 32), .why = "line 2: a name twice" },
        .{ .text = "big " ++ testKey('b', 32) ++ "\nsmall " ++ testKey('b', 32), .why = "line 2: a key twice" },
    };
    for (cases) |c| {
        try testing.expectError(error.InvalidKeys, parseKeys(a.allocator(), c.text, &why));
        try testing.expect(std.mem.indexOf(u8, why, c.why) != null);
        try testing.expect(std.mem.indexOf(u8, why, "bbbb") == null);
    }
}

test "a key file that others may read is refused, and one with a short key" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try testKeyFile(a.allocator(), &tmp, testKey('k', 32) ++ "\n", 0o600);
    try testing.expectEqualStrings(testKey('k', 32), try readKey(a.allocator(), testing.io, file));
    _ = try testKeyFile(a.allocator(), &tmp, testKey('k', 32) ++ "\n", 0o640);
    try testing.expectError(error.ReadableByOthers, readKey(a.allocator(), testing.io, file));
    _ = try testKeyFile(a.allocator(), &tmp, "short\n", 0o600);
    try testing.expectError(error.KeyTooShort, readKey(a.allocator(), testing.io, file));
}

/// A file `key` in `tmp`, and its path.
pub fn testKeyFile(arena: Allocator, tmp: *testing.TmpDir, text: []const u8, mode: std.posix.mode_t) ![]const u8 {
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "key", .data = text });
    try tmp.dir.setFilePermissions(testing.io, "key", .fromMode(mode), .{});
    return tmp.dir.realPathFileAlloc(testing.io, "key", arena);
}

test "an address to listen on is one of the machine's, with a port" {
    try testing.expectEqual(@as(u16, 8590), listenAddress("192.0.2.7:8590").?.getPort());
    try testing.expectEqual(@as(u16, 8590), listenAddress("[2001:db8::7]:8590").?.getPort());
    for ([_][]const u8{ "", "192.0.2.7", "192.0.2.7:0", "0.0.0.0:8590", "[::]:8590", "host:8590", ":8590" }) |bad|
        try testing.expectEqual(null, listenAddress(bad));
}

const TestJob = struct { id: u64, labels: []const []const u8 };

/// Machines with a job's labels alike, on a clock the test moves.
const TestCluster = struct {
    arena: std.heap.ArenaAllocator,
    c: Coordinator,
    now_ms: i64 = 0,

    const labels: []const []const []const u8 = &.{&.{"linux"}};

    fn init(t: *TestCluster, comptime n: usize) !void {
        t.* = .{ .arena = .init(testing.allocator), .c = undefined };
        const members = try t.arena.allocator().alloc(Member, n);
        for (members, 0..) |*m, i| m.* = .{
            .name = ([_][]const u8{ "a", "b", "c" })[i],
            .key = ([_][]const u8{ testKey('a', 32), testKey('b', 32), testKey('c', 32) })[i],
            .rules = labels,
            .command = i,
        };
        t.c = .{ .gpa = testing.allocator, .io = testing.io, .members = members, .started_ms = 0 };
    }

    fn deinit(t: *TestCluster) void {
        t.c.deinit();
        t.arena.deinit();
    }

    /// Machine `i` says so now: whether it is drained.
    fn beat(t: *TestCluster, i: usize, jobs: u32, room: u32) !bool {
        return t.beatMb(i, jobs, room, 0, 0);
    }

    /// The same, with what its heaviest job needs and the largest that would start there.
    fn beatMb(t: *TestCluster, i: usize, jobs: u32, room: u32, need_mb: u32, free_mb: u32) !bool {
        const m = &t.c.members[i];
        const h = t.c.heardFrom(m, .{
            .ts_ms = @max(t.now_ms, m.ts_ms + 1),
            .jobs = jobs,
            .room = room,
            .need_mb = need_mb,
            .free_mb = free_mb,
            .idle_exit = true,
        }, t.now_ms, t.now_ms) orelse return error.Refused;
        return h.drain;
    }

    /// Every machine of `loads` says the same for `ms`; what the last beats answered.
    fn pass(t: *TestCluster, comptime n: usize, loads: [n]struct { u32, u32 }, ms: i64) ![n]bool {
        const end = t.now_ms + ms;
        var out: [n]bool = undefined;
        while (true) {
            for (loads, &out, 0..) |l, *o, i| o.* = try t.beat(i, l[0], l[1]);
            if (t.now_ms >= end) return out;
            t.now_ms += beat_ms;
        }
    }

    fn uncovered(t: *TestCluster, jobs: []const TestJob) !usize {
        return (try t.c.uncovered(TestJob, t.arena.allocator(), t.now_ms, jobs)).len;
    }
};

test "of two idle machines the last is drained, once the first has had room for a minute" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expectEqual([2]bool{ false, false }, try t.pass(2, .{ .{ 0, 2 }, .{ 0, 2 } }, 50_000));
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, .{ .{ 0, 2 }, .{ 0, 2 } }, 20_000));
    // For as long as nothing changes: the two never trade places, nor are both drained.
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, .{ .{ 0, 2 }, .{ 0, 2 } }, 10 * minute));
    // The first is full: the second takes jobs again at once.
    try testing.expectEqual([2]bool{ false, false }, try t.pass(2, .{ .{ 2, 0 }, .{ 0, 2 } }, 0));
}

test "the idle machine is drained onto the one that works, wherever each is in the file" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    try testing.expectEqual([2]bool{ true, false }, try t.pass(2, .{ .{ 0, 2 }, .{ 1, 1 } }, 70_000));
    // The second is done, and the first not heard since: not both of them drained.
    t.now_ms += beat_ms;
    try testing.expect(!try t.beat(1, 0, 2));
    // Both work: neither is.
    try testing.expectEqual([2]bool{ false, false }, try t.pass(2, .{ .{ 1, 1 }, .{ 1, 1 } }, 5 * minute));
}

test "a machine is not drained onto one that has gone, serves other jobs, or when it never stops" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    const idle: [2]struct { u32, u32 } = .{ .{ 0, 2 }, .{ 0, 2 } };
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, idle, 70_000));
    // The first is heard no more: the second has the cluster to itself.
    t.now_ms += expiry_ms;
    try testing.expect(!try t.beat(1, 0, 2));
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, idle, 70_000));

    // Jobs that ask for the second's labels are not all the first's.
    t.c.members[1].rules = &.{ &.{"linux"}, &.{"kvm"} };
    try testing.expectEqual([2]bool{ false, false }, try t.pass(2, idle, minute));
    // One rule of more labels asks for no job the other would not take.
    t.c.members[1].rules = &.{&.{ "linux", "kvm" }};
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, idle, minute));

    // No idle exit: draining it would spare nothing.
    t.now_ms += beat_ms;
    const h = t.c.heardFrom(&t.c.members[1], .{ .ts_ms = t.now_ms, .jobs = 0, .room = 2, .idle_exit = false }, t.now_ms, t.now_ms);
    try testing.expect(!h.?.drain);
}

test "of three idle machines one is left, and none drained waits on another drained one" {
    var t: TestCluster = undefined;
    try t.init(3);
    defer t.deinit();
    try testing.expectEqual([3]bool{ false, true, true }, try t.pass(3, .{ .{ 0, 1 }, .{ 0, 1 }, .{ 0, 1 } }, 3 * minute));
    // The first gone: the second is the one left.
    t.now_ms += expiry_ms;
    var last: [2]bool = undefined;
    for (0..30) |_| {
        last = .{ try t.beat(1, 0, 1), try t.beat(2, 0, 1) };
        t.now_ms += beat_ms;
    }
    try testing.expectEqual([2]bool{ false, true }, last);
}

test "a job is covered by a unit of room each; one more ends a drain, and one too many is uncovered" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    const jobs = [_]TestJob{
        .{ .id = 1, .labels = &.{"linux"} }, .{ .id = 2, .labels = &.{ "Linux", "x64" } },
        .{ .id = 3, .labels = &.{"linux"} }, .{ .id = 9, .labels = &.{"macos"} },
    };
    // Asleep, all of them: no room anywhere. The last is for no machine here.
    try testing.expectEqual(@as(usize, 3), try t.uncovered(&jobs));
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, .{ .{ 0, 1 }, .{ 0, 1 } }, 70_000));
    try testing.expectEqual(@as(usize, 0), try t.uncovered(jobs[0..1]));
    t.now_ms += beat_ms;
    try testing.expectEqual([2]bool{ false, true }, try t.pass(2, .{ .{ 0, 1 }, .{ 0, 1 } }, 0));
    // Two jobs: the drained machine is let take the second.
    try testing.expectEqual(@as(usize, 0), try t.uncovered(jobs[0..2]));
    t.now_ms += beat_ms;
    try testing.expectEqual([2]bool{ false, false }, try t.pass(2, .{ .{ 0, 1 }, .{ 0, 1 } }, 0));
    try testing.expectEqual(@as(usize, 1), try t.uncovered(&jobs));
}

test "a job that waits a minute though a machine says it has room is uncovered, once a minute" {
    var t: TestCluster = undefined;
    try t.init(1);
    defer t.deinit();
    const job = [_]TestJob{.{ .id = 1, .labels = &.{"linux"} }};
    _ = try t.pass(1, .{.{ 0, 2 }}, 0);
    try testing.expectEqual(@as(usize, 0), try t.uncovered(&job));
    _ = try t.pass(1, .{.{ 0, 2 }}, 57_000);
    try testing.expectEqual(@as(usize, 0), try t.uncovered(&job));
    t.now_ms += beat_ms;
    _ = try t.pass(1, .{.{ 0, 2 }}, 0);
    try testing.expectEqual(@as(usize, 1), try t.uncovered(&job));
    try testing.expectEqual(@as(usize, 0), try t.uncovered(&job));
    // Taken meanwhile: nothing is kept of it.
    try testing.expectEqual(@as(usize, 0), try t.uncovered(&.{}));
    try testing.expectEqual(@as(usize, 0), t.c.covered.count());
}

test "a machine where a heavy job would wait takes none while another has the room, and again once that is full" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    // The first runs a job and has room for a small one; the second runs nothing, and is not
    // spared onto the first, however long that lasts.
    const end = 5 * minute;
    while (t.now_ms < end) : (t.now_ms += beat_ms) {
        try testing.expect(!try t.beatMb(1, 0, 2, 0, 8000));
        try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    }
    // The second took the heavy job: both are short of room, so both take jobs.
    try testing.expect(!try t.beatMb(1, 1, 1, 6000, 2000));
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    try testing.expect(!try t.beatMb(1, 1, 1, 6000, 2000));
    // It is done: the first is held back again, but not at once.
    t.now_ms += beat_ms;
    _ = try t.beatMb(1, 0, 2, 0, 8000);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    t.now_ms += steer_pause_ms;
    _ = try t.beatMb(1, 0, 2, 0, 8000);
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    // Its own job done, it runs whatever comes.
    try testing.expect(!try t.beatMb(0, 0, 2, 0, 9000));
}

test "a machine short of room takes jobs when the other is gone, smaller, for other jobs or does not say" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    _ = try t.beatMb(1, 0, 2, 0, 8000);
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    t.now_ms += expiry_ms;
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    t.now_ms += steer_pause_ms;
    _ = try t.beatMb(1, 0, 2, 0, 5399);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    _ = try t.beat(1, 0, 2);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    _ = try t.beatMb(1, 2, 0, 0, 8000);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    // Short of room for a heavier one of its own: it may be held back too.
    _ = try t.beatMb(1, 1, 1, 9000, 7000);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    t.c.members[0].rules = &.{&.{"kvm"}};
    _ = try t.beatMb(1, 0, 2, 0, 8000);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    t.c.members[0].rules = TestCluster.labels;
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
}

test "a job that needs all of a machine goes to an idle one of the same size" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    _ = try t.beatMb(1, 0, 2, 0, 5900);
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    // One that works has to have room for the margin too.
    t.now_ms += beat_ms;
    _ = try t.beatMb(1, 1, 1, 2000, 5900);
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
}

test "a spared machine is let go for a busy one short of room, which then waits for that, and for a minute after" {
    var t: TestCluster = undefined;
    try t.init(3);
    defer t.deinit();
    // The last is spared onto the first, which works and has room for all it knows.
    var spared = false;
    while (t.now_ms < 2 * minute) : (t.now_ms += beat_ms) {
        _ = try t.beatMb(0, 1, 1, 256, 3000);
        _ = try t.beatMb(1, 1, 1, 256, 3000);
        spared = try t.beatMb(2, 0, 2, 0, 8000);
    }
    try testing.expect(spared);
    // The second comes short: not held back while the last takes no job either.
    try testing.expect(!try t.beatMb(1, 1, 1, 6000, 3000));
    try testing.expect(!try t.beatMb(2, 0, 2, 0, 8000));
    try testing.expect(try t.beatMb(1, 1, 1, 6000, 3000));
    // Jobs that come and go on the second do not make the last's runners register each time.
    const let_go = t.now_ms;
    while (t.now_ms < let_go + spare_ms) : (t.now_ms += beat_ms) {
        _ = try t.beatMb(0, 1, 1, 256, 3000);
        _ = try t.beatMb(1, 0, 2, 0, 8000);
        try testing.expect(!try t.beatMb(2, 0, 2, 0, 8000));
    }
    _ = try t.beatMb(1, 0, 2, 0, 8000);
    try testing.expect(try t.beatMb(2, 0, 2, 0, 8000));
}

test "a machine with room that takes no job does not keep a busy one held back" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    const job = [_]TestJob{.{ .id = 1, .labels = &.{"linux"} }};
    while (t.now_ms < patience_ms) : (t.now_ms += beat_ms) {
        _ = try t.beatMb(1, 0, 2, 0, 8000);
        try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
        try testing.expectEqual(@as(usize, 0), try t.uncovered(&job));
    }
    _ = try t.uncovered(&job);
    const end = t.now_ms + distrust_ms;
    while (t.now_ms < end) : (t.now_ms += beat_ms) {
        _ = try t.beatMb(1, 0, 2, 0, 8000);
        try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
    }
}

test "more jobs than the other has room for end the hold on a machine short of room" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    const jobs = [_]TestJob{ .{ .id = 1, .labels = &.{"linux"} }, .{ .id = 2, .labels = &.{"linux"} } };
    _ = try t.beatMb(1, 0, 1, 0, 8000);
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    try testing.expectEqual(@as(usize, 0), try t.uncovered(jobs[0..1]));
    try testing.expect(try t.beatMb(0, 1, 1, 6000, 3000));
    try testing.expectEqual(@as(usize, 0), try t.uncovered(&jobs));
    try testing.expect(!try t.beatMb(0, 1, 1, 6000, 3000));
}

test "a beat played back, from another time or signed by none of the machines is refused" {
    var t: TestCluster = undefined;
    try t.init(2);
    defer t.deinit();
    const arena = t.arena.allocator();
    const message = try seal(arena, testKey('a', 32), beat_context, "{\"ts_ms\":1000,\"jobs\":0,\"room\":3,\"idle_exit\":true,\"new\":1}");
    const good = try t.c.answer(arena, message, 0, 1000);
    try testing.expectEqual(std.http.Status.ok, good.status);
    try testing.expect(std.mem.indexOf(u8, open(testKey('a', 32), signature(message), good.body).?, "\"drain\":false") != null);
    try testing.expectEqual(@as(u32, 3), t.c.members[0].beat.room);
    try testing.expectEqual(std.http.Status.conflict, (try t.c.answer(arena, message, 1, 1001)).status);
    const later = try seal(arena, testKey('a', 32), beat_context, "{\"ts_ms\":60000,\"jobs\":0,\"room\":9,\"idle_exit\":true}");
    try testing.expectEqual(std.http.Status.conflict, (try t.c.answer(arena, later, 2, 60_000 + skew_ms + 1)).status);
    try testing.expectEqual(std.http.Status.conflict, (try t.c.answer(arena, later, 2, 60_000 - skew_ms - 1)).status);
    const forged = try seal(arena, testKey('x', 32), beat_context, "{\"ts_ms\":2000,\"jobs\":0,\"room\":9,\"idle_exit\":true}");
    try testing.expectEqual(std.http.Status.unauthorized, (try t.c.answer(arena, forged, 3, 2000)).status);
    try testing.expectEqual(std.http.Status.bad_request, (try t.c.answer(arena, try seal(arena, testKey('a', 32), beat_context, "{}"), 3, 2000)).status);
    try testing.expectEqual(@as(u32, 3), t.c.members[0].beat.room);
    // The other machine was never heard.
    try testing.expectEqual(null, t.c.members[1].heard_ms);
}

/// A coordinator on a port of 127.0.0.1's own, for the tests of the pool's side.
pub const TestServer = struct {
    cluster: TestCluster,
    listener: Io.net.Server,
    serving: Io.Future(void),
    url: []const u8,

    /// Of two machines: `a` has long had room and is heard from for the whole test, and `b` is
    /// whoever has the key `b...`.
    pub fn start(s: *TestServer) !void {
        try s.cluster.init(2);
        errdefer s.cluster.deinit();
        const now_ms = awakeMs(testing.io);
        const a = &s.cluster.c.members[0];
        a.heard_ms = now_ms + 60 * minute;
        a.spare_since_ms = now_ms - spare_ms;
        const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        s.listener = try address.listen(testing.io, .{ .reuse_address = true });
        errdefer s.listener.deinit(testing.io);
        s.url = try std.fmt.allocPrint(s.cluster.arena.allocator(), "http://127.0.0.1:{d}", .{s.listener.socket.address.getPort()});
        s.serving = try testing.io.concurrent(Coordinator.serve, .{ &s.cluster.c, &s.listener });
    }

    pub fn stop(s: *TestServer) void {
        s.serving.cancel(testing.io);
        s.listener.deinit(testing.io);
        s.cluster.deinit();
    }
};

test "a pool's machine is drained and let go by what the coordinator answers, and not by a stranger's" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var s: TestServer = undefined;
    try s.start();
    defer s.stop();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var log: @import("sink.zig").LogSink = .{ .stdout = .{ .writer = &out.writer } };
    var cfg: @import("config.zig").Config = .{ .gh_token = "", .scope = undefined, .idle_exit_secs = 900 };
    var slots: [2]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(testing.io, .{}, &slots);
    memory.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &memory };
    var agent: Agent = .{
        .c = loop.testRunner(arena, &log, &out.writer, &cfg),
        .memory = &memory,
        .url = s.url,
        .key = testKey('b', 32),
    };
    try testing.expectEqual(null, gate.check());
    const drain = try agent.beat(arena);
    agent.obey(drain);
    try testing.expect(gate.check().? == .drained);
    try testing.expectEqual(@as(u32, 1), s.cluster.c.members[1].beat.room);
    // The other machine is full: the next answer lets go.
    {
        s.cluster.c.mu.lockUncancelable(testing.io);
        defer s.cluster.c.mu.unlock(testing.io);
        s.cluster.c.members[0].spare_since_ms = null;
    }
    try testing.io.sleep(.fromMilliseconds(2), .awake); // a beat of a later millisecond
    agent.obey(try agent.beat(arena));
    try testing.expectEqual(null, gate.check());
    // An answer that asks for a week is held to what a hint may last.
    agent.obey(.{ .drain = true, .expires_in_ms = 7 * std.time.ms_per_day });
    try testing.expect(memory.drain_until_ms <= awakeMs(testing.io) + expiry_ms);
    agent.obey(.{ .drain = false, .expires_in_ms = expiry_ms });

    agent.key = testKey('x', 32);
    try testing.expectError(error.KeyRefused, agent.beat(arena));
    agent.lost(error.KeyRefused);
    agent.lost(error.KeyRefused);
    try testing.expectEqual(null, gate.check());
    const said = out.written();
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "kind=cluster_coordinator_lost"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "the coordinator hears this machine"));
    try testing.expect(std.mem.indexOf(u8, said, "xxxx") == null);
}

test "a job taken is told at once, not at the next beat; nothing new is not" {
    var slots: [3]admission.Admission.Slot = undefined;
    var memory: admission.Admission = .init(testing.io, .{}, &slots);
    memory.paths = .{ .meminfo = "/nonexistent", .pressure = "/nonexistent" };
    var gate: admission.Gate = .{ .pool = &memory };
    var agent: Agent = .{ .c = undefined, .memory = &memory, .url = "", .key = "" };
    agent.c.io = testing.io;
    agent.seen = memory.changes();
    agent.sent = memory.load();
    const begun = awakeMs(testing.io);
    try agent.untilNext();
    try testing.expect(awakeMs(testing.io) - begun >= beat_ms);
    try testing.expectEqual(null, gate.check());
    gate.leave(true);
    const taken = awakeMs(testing.io);
    try agent.untilNext();
    try testing.expect(awakeMs(testing.io) - taken < beat_ms);
}

test "machines that beat at once are each answered, beside a poll that asks who has room" {
    var s: TestServer = undefined;
    try s.start();
    defer s.stop();
    const Many = struct {
        fn beats(url: []const u8, key: []const u8, ok: *std.atomic.Value(u32)) void {
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            for (0..20) |_| {
                const json = std.fmt.allocPrint(arena, "{{\"ts_ms\":{d},\"jobs\":1,\"room\":1,\"idle_exit\":true}}", .{wallMs(testing.io)}) catch return;
                const r = net_client.fetch(arena, testing.io, .{
                    .method = .POST,
                    .url = std.fmt.allocPrint(arena, "{s}" ++ path, .{url}) catch return,
                    .payload = seal(arena, key, beat_context, json) catch return,
                    .log = false,
                }) catch return;
                if (r.status == .ok) _ = ok.fetchAdd(1, .acq_rel);
                testing.io.sleep(.fromMilliseconds(2), .awake) catch return;
            }
        }
    };
    var ok: std.atomic.Value(u32) = .init(0);
    var group: Io.Group = .init;
    for ([_][]const u8{ testKey('a', 32), testKey('b', 32) }) |key| try group.concurrent(testing.io, Many.beats, .{ s.url, key, &ok });
    const arena = s.cluster.arena.allocator();
    for (0..200) |i| {
        _ = try s.cluster.c.uncovered(TestJob, arena, awakeMs(testing.io), &.{.{ .id = i, .labels = &.{"linux"} }});
        _ = s.cluster.c.heard(&s.cluster.c.members[1], awakeMs(testing.io), 0);
    }
    try group.await(testing.io);
    try testing.expectEqual(@as(u32, 40), ok.load(.acquire));
}
