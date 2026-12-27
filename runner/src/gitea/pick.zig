//! Forgejo's job pick (`RUNNER_FORGEJO_JOB_PICK`, #231): before a runner takes a task, it looks
//! at the jobs waiting for its labels and takes one the memory gate has room for, by its handle,
//! leaving the others for a runner that has the room. Without it a runner takes whatever the
//! instance hands it, and a heavy job it has no room for waits on this runner, with the light ones
//! queued behind it.
//!
//! Forgejo 15 and later have what it needs, as forgejo-runner's `job --handle` uses them
//! (`internal/app/poll/single.go`) and Forgejo's maintainers pointed autoscalers to (forgejo#15349):
//! - `GET /api/v1/<scope>/actions/runners/jobs?labels=...` lists the jobs waiting or running whose
//!   `runs-on` the labels match, each with its `handle`, `repo_id`, `run_id` and `name`
//!   (`routers/api/v1/shared/runners.go`, v17.0.5);
//! - `GET /api/v1/repositories/{id}` and `GET /api/v1/repos/{owner}/{name}/actions/runs/{run_id}`
//!   give the repository's full name and the run's workflow file and whether it is a fork's pull
//!   request, which make the job's key at the gate (`admission.jobKeyIn`);
//! - `FetchSingleTask{handle}` takes that job and no other (`Client.fetchSingleTask`).
//!
//! The REST calls need an access token of their own (`RUNNER_FORGEJO_PEEK_TOKEN`): the runner's
//! token is the runner protocol's, which the REST API does not take. Any failure of the look is
//! said once and the runner fetches as it does without the pick, so a broken look never keeps a
//! job from running.
//!
//! With `RUNNER_CLUSTER_PEERS` the pick knows the other machines picking from the same instance
//! (the cluster design's phase 1; no coordinator): each machine ranks the jobs by a hash of the
//! job and its own name (rendezvous hashing), so two machines with room usually reach for
//! different jobs; a machine that has not run a job of the name waits `RUNNER_CLUSTER_COLD_DELAY`
//! before it takes it, so a machine that has, with its caches warm for it, gets it first; and of the
//! machines big enough for a heavy job that has waited, only one keeps room for it, chosen by the
//! same hash, so the others go on taking light jobs (`Cluster`).
const std = @import("std");
const admission = @import("../admission.zig");
const client_mod = @import("client.zig");

const Allocator = std.mem.Allocator;
const Client = client_mod.Client;
const Failure = client_mod.Failure;

/// A job the instance lists as waiting for the runner's labels.
pub const Waiting = struct {
    id: u64,
    handle: []const u8,
    repo_id: i64,
    run_id: i64,
    name: []const u8,
};

/// A waiting job as the gate sees it: its key (what jobs of its name were learned to take) and
/// whether it is one the runner would give a trusted job's reservation.
pub const Candidate = struct {
    job: Waiting,
    key: u64,
    trusted: bool,
    /// How long this machine has seen it waiting (awake clock, ms): the instance's list does not
    /// say since when a job waits.
    age_ms: i64 = 0,
};

/// A machine picking from the same instance, as `RUNNER_CLUSTER_PEERS` names it: its name and the
/// most memory one job could have there (MB: its memory less `RUNNER_MIN_MEM_AVAILABLE_MB`), 0 for
/// any job.
pub const Peer = struct {
    name: []const u8,
    max_mb: u64 = 0,

    fn fits(p: Peer, need_mb: u64) bool {
        return p.max_mb == 0 or p.max_mb >= need_mb;
    }
};

/// The machines picking from one instance, this one among them (`self`), and how long a job cold
/// here is left for a machine warm for it.
pub const Cluster = struct {
    self: []const u8,
    peers: []const Peer,
    cold_delay_ms: i64,

    /// `name:mb` or `name`, separated by commas (`RUNNER_CLUSTER_PEERS`). Names are 1 to 64 of
    /// `[A-Za-z0-9._-]`, each once; `self` must be one of them.
    pub fn valid(text: []const u8, self: []const u8) bool {
        var n: usize = 0;
        var has_self = false;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |raw| {
            const e = parseEntry(std.mem.trim(u8, raw, " ")) orelse return false;
            var again = std.mem.splitScalar(u8, text, ',');
            var seen: usize = 0;
            while (again.next()) |other| {
                const o = parseEntry(std.mem.trim(u8, other, " ")) orelse return false;
                if (std.mem.eql(u8, o.name, e.name)) seen += 1;
            }
            if (seen != 1) return false;
            if (std.mem.eql(u8, e.name, self)) has_self = true;
            n += 1;
        }
        return n > 0 and has_self;
    }

    /// The peers `text` names (`valid` first).
    pub fn parsePeers(arena: Allocator, text: []const u8) ![]Peer {
        var out: std.ArrayList(Peer) = .empty;
        var it = std.mem.splitScalar(u8, text, ',');
        while (it.next()) |raw| try out.append(arena, parseEntry(std.mem.trim(u8, raw, " ")) orelse return error.InvalidClusterPeers);
        return out.items;
    }

    fn parseEntry(e: []const u8) ?Peer {
        const colon = std.mem.indexOfScalar(u8, e, ':');
        const name = e[0 .. colon orelse e.len];
        if (name.len == 0 or name.len > 64) return null;
        for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-", ch) == null) return null;
        const mb = if (colon) |i| std.fmt.parseInt(u64, e[i + 1 ..], 10) catch return null else 0;
        return .{ .name = name, .max_mb = mb };
    }

    /// Whether this machine is the one to keep room for job `id`, which needs `need_mb`: of the
    /// peers it could ever fit on, the one with the highest score; of them all, when it fits on
    /// none. Every machine works this out alike, from the same list, so exactly one keeps room.
    pub fn keepsRoom(c: Cluster, id: u64, need_mb: u64) bool {
        var best: ?Peer = null;
        var best_score: u64 = 0;
        for ([_]bool{ true, false }) |only_fitting| {
            for (c.peers) |p| {
                if (only_fitting and !p.fits(need_mb)) continue;
                const s = score(id, p.name);
                if (best == null or s > best_score) {
                    best = p;
                    best_score = s;
                }
            }
            if (best != null) break;
        }
        return std.mem.eql(u8, best.?.name, c.self);
    }
};

/// Job `id`'s rendezvous score on machine `name`: the same on every machine, so each can work out
/// another's (`Cluster.keepsRoom`), and unrelated across machines, so their orders differ.
pub fn score(id: u64, name: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x7a72_636c_7573_7472);
    h.update(name);
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, id, .little);
    h.update(&b);
    return h.final();
}

/// The order this machine offers the jobs to the gate in: those that have waited `age_step_ms`
/// first, oldest first, as without a cluster; then the others by their score here, highest first.
pub fn rank(cands: []Candidate, self: []const u8, age_step_ms: i64) void {
    const Ctx = struct { self: []const u8, age: i64 };
    std.mem.sort(Candidate, cands, Ctx{ .self = self, .age = age_step_ms }, struct {
        fn lt(ctx: Ctx, a: Candidate, b: Candidate) bool {
            const a_old = a.age_ms >= ctx.age;
            const b_old = b.age_ms >= ctx.age;
            if (a_old != b_old) return a_old;
            if (a_old) return a.job.id < b.job.id;
            return score(a.job.id, ctx.self) > score(b.job.id, ctx.self);
        }
    }.lt);
}

/// The path, under `/api/v1/`, of the waiting jobs of `scope` (`Config.validForgejoJobPick`).
pub fn jobsPath(arena: Allocator, scope: []const u8, labels: []const []const u8) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    if (std.mem.eql(u8, scope, "user")) {
        try w.writer.writeAll("user");
    } else if (std.mem.eql(u8, scope, "admin")) {
        try w.writer.writeAll("admin");
    } else if (std.mem.startsWith(u8, scope, "org:")) {
        try w.writer.print("orgs/{s}", .{scope["org:".len..]});
    } else {
        try w.writer.print("repos/{s}", .{scope["repo:".len..]});
    }
    try w.writer.writeAll("/actions/runners/jobs?labels=");
    // A label's name, as Forgejo matches `runs-on` against it: what is before a `:` (a label may
    // name its image after one, `ubuntu-latest:docker://...`).
    for (labels, 0..) |l, i| {
        const name = l[0 .. std.mem.indexOfScalar(u8, l, ':') orelse l.len];
        if (i > 0) try w.writer.writeAll("%2C");
        for (name) |ch| {
            if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null) {
                try w.writer.writeByte(ch);
            } else try w.writer.print("%{X:0>2}", .{ch});
        }
    }
    return w.written();
}

/// The jobs of a `runners/jobs` answer that wait (not those running), oldest first: the order
/// the instance hands them out in.
pub fn parseWaiting(arena: Allocator, text: []const u8) error{ BadResponse, OutOfMemory }![]Waiting {
    const Wire = struct {
        id: i64 = 0,
        handle: []const u8 = "",
        repo_id: i64 = 0,
        run_id: i64 = 0,
        name: []const u8 = "",
        status: []const u8 = "",
    };
    // No job at all is `null` (Go's nil slice), not `[]`.
    const jobs = std.json.parseFromSliceLeaky(?[]const Wire, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    var out: std.ArrayList(Waiting) = .empty;
    for (jobs orelse &.{}) |j| {
        if (!std.mem.eql(u8, j.status, "waiting") or j.handle.len == 0) continue;
        // The gate's pending reservation is kept under it, and 0 means none there.
        const id = std.math.cast(u64, j.id) orelse continue;
        if (id == 0) continue;
        try out.append(arena, .{
            .id = id,
            .handle = j.handle,
            .repo_id = j.repo_id,
            .run_id = j.run_id,
            .name = j.name,
        });
    }
    std.mem.sort(Waiting, out.items, {}, struct {
        fn lt(_: void, a: Waiting, b: Waiting) bool {
            return a.id < b.id;
        }
    }.lt);
    return out.items;
}

/// What a run says of its jobs, for their key.
const Run = struct {
    full_name: []const u8,
    workflow_id: []const u8,
    fork: bool,
};

/// The directories a Forgejo run's workflow file may be in (`WorkflowDirectory`,
/// `models/actions/run.go`): the run's API answer names the file, not its directory.
const workflow_dirs = [_][]const u8{ ".forgejo/workflows", ".gitea/workflows", ".github/workflows" };

/// The look's state, shared by the pool's runners and used by the one fetching (under the
/// poller's `fetching`): the scope's path, the token, and what was learned of repositories and
/// runs, which do not change.
pub const Pick = struct {
    gpa: Allocator,
    token: []const u8,
    jobs_path: []const u8,
    repos: std.AutoHashMapUnmanaged(i64, []const u8) = .empty,
    runs: std.AutoHashMapUnmanaged(i64, Run) = .empty,
    /// The look failed and was said: said again only once it has worked since.
    warned: bool = false,
    /// The instance has no `FetchSingleTask` (Forgejo 14 and before): the pick is off for good.
    off: bool = false,
    /// The other machines picking from the instance (`RUNNER_CLUSTER_PEERS`), when it names them.
    cluster: ?Cluster = null,
    /// When this machine first saw each job waiting (awake clock, ms), for its age
    /// (`Candidate.age_ms`): a job no longer listed is forgotten.
    seen: std.AutoHashMapUnmanaged(u64, i64) = .empty,

    /// Past this many runs remembered, they are all forgotten and looked up again.
    const max_runs = 1024;

    pub fn deinit(p: *Pick) void {
        var r = p.repos.valueIterator();
        while (r.next()) |v| p.gpa.free(v.*);
        p.repos.deinit(p.gpa);
        p.forgetRuns();
        p.runs.deinit(p.gpa);
        p.seen.deinit(p.gpa);
    }

    /// Each job's age, from when it was first seen; the jobs not in `waiting` are forgotten.
    fn ages(p: *Pick, arena: Allocator, waiting: []const Waiting, now_ms: i64) ![]i64 {
        const out = try arena.alloc(i64, waiting.len);
        for (waiting, out) |j, *age| {
            const e = try p.seen.getOrPut(p.gpa, j.id);
            if (!e.found_existing) e.value_ptr.* = now_ms;
            age.* = now_ms - e.value_ptr.*;
        }
        var gone: std.ArrayList(u64) = .empty;
        var it = p.seen.keyIterator();
        while (it.next()) |id| {
            for (waiting) |j| {
                if (j.id == id.*) break;
            } else try gone.append(arena, id.*);
        }
        for (gone.items) |id| _ = p.seen.remove(id);
        return out;
    }

    fn forgetRuns(p: *Pick) void {
        var it = p.runs.valueIterator();
        while (it.next()) |v| {
            p.gpa.free(v.full_name);
            p.gpa.free(v.workflow_id);
        }
        p.runs.clearRetainingCapacity();
    }

    fn repoName(p: *Pick, c: Client, arena: Allocator, io: std.Io, id: i64, failure: *Failure) ![]const u8 {
        if (p.repos.get(id)) |n| return n;
        const path = try std.fmt.allocPrint(arena, "repositories/{d}", .{id});
        const text = try c.rest(arena, io, path, p.token, failure);
        const w = std.json.parseFromSliceLeaky(struct { full_name: []const u8 = "" }, arena, text, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadResponse;
        if (!validFullName(w.full_name)) return error.BadResponse;
        const kept = try p.gpa.dupe(u8, w.full_name);
        errdefer p.gpa.free(kept);
        try p.repos.put(p.gpa, id, kept);
        return kept;
    }

    fn runOf(p: *Pick, c: Client, arena: Allocator, io: std.Io, full_name: []const u8, id: i64, failure: *Failure) !Run {
        if (p.runs.get(id)) |r| return r;
        const path = try std.fmt.allocPrint(arena, "repos/{s}/actions/runs/{d}", .{ full_name, id });
        const text = try c.rest(arena, io, path, p.token, failure);
        const w = std.json.parseFromSliceLeaky(struct {
            workflow_id: []const u8 = "",
            is_fork_pull_request: bool = false,
        }, arena, text, .{ .ignore_unknown_fields = true }) catch return error.BadResponse;
        if (p.runs.count() >= max_runs) p.forgetRuns();
        const name = try p.gpa.dupe(u8, full_name);
        errdefer p.gpa.free(name);
        const wf = try p.gpa.dupe(u8, w.workflow_id);
        errdefer p.gpa.free(wf);
        const r: Run = .{ .full_name = name, .workflow_id = wf, .fork = w.is_fork_pull_request };
        try p.runs.put(p.gpa, id, r);
        return r;
    }

    /// The jobs waiting for `labels`, each with its key at the gate, oldest first.
    pub fn candidates(
        p: *Pick,
        c: Client,
        arena: Allocator,
        io: std.Io,
        memory: *admission.Admission,
        now_ms: i64,
        failure: *Failure,
    ) ![]Candidate {
        const waiting = try parseWaiting(arena, try c.rest(arena, io, p.jobs_path, p.token, failure));
        const age = try p.ages(arena, waiting, now_ms);
        var out: std.ArrayList(Candidate) = .empty;
        for (waiting, age) |j, a| {
            const full = try p.repoName(c, arena, io, j.repo_id, failure);
            const run = try p.runOf(c, arena, io, full, j.run_id, failure);
            // A fork's pull request is untrusted; any other job is taken to be trusted, which
            // reserves the most it could: the gate looks again once the task names the job.
            const trusted = !run.fork;
            try out.append(arena, .{
                .job = j,
                .key = try keyOf(arena, memory, trusted, run, j.name),
                .trusted = trusted,
                .age_ms = a,
            });
        }
        return out.items;
    }
};

/// The key of a job of `run` named `name`: the workflow file in the first of `workflow_dirs` that
/// jobs of its name were learned under, as a task's `workflow_ref` names it
/// (`<owner>/<repo>/<dir>/<file>@<ref>`, `services/actions/context.go`); the first directory, when
/// none was.
fn keyOf(arena: Allocator, memory: *admission.Admission, trusted: bool, run: Run, name: []const u8) !u64 {
    var first: ?u64 = null;
    for (workflow_dirs) |dir| {
        const ref = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ run.full_name, dir, run.workflow_id });
        const key = admission.jobKeyIn(trusted, run.full_name, ref, name);
        if (memory.knows(key)) return key;
        if (first == null) first = key;
    }
    return first.?;
}

/// `owner/name`, as it goes into a URL's path unescaped.
fn validFullName(v: []const u8) bool {
    const slash = std.mem.indexOfScalar(u8, v, '/') orelse return false;
    if (slash == 0 or slash + 1 == v.len) return false;
    for (v, 0..) |ch, i| {
        if (i == slash) continue;
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, "._-", ch) == null) return false;
    }
    return std.mem.indexOf(u8, v, "..") == null;
}

/// What the gate makes of the candidates: the first in order it has room for now, admitted (its
/// reservation pending under the job's id until a runner takes it, `Gate.take`), or none. A job
/// held is passed by a lighter one that fits beside what runs, unless it is `keep_room_for` (it
/// has waited long enough, `Shared.pickOne`): then what passes it must leave it room to start, as
/// the scale set's listener does from the first (#415's rule), or a stream of light jobs could
/// keep it waiting for good. With `cold_delay_ms`, a job the gate has learned nothing of (none of
/// its name ran here) is passed over until it has waited that long, left for a machine that ran
/// one (`Cluster`).
pub const Choice = union(enum) {
    /// `passed`: the first job held that it went ahead of.
    take: struct { index: usize, forced: ?admission.Hold, passed: ?usize },
    /// None fits now; the first that waits, and why.
    held: struct { index: usize, hold: admission.Hold },
    none,
};

pub const Options = struct {
    claimed: bool,
    keep_room_for: u64 = 0,
    cold_delay_ms: i64 = 0,
};

/// Whether this machine has run a job of `cand`'s name (the gate learned what it takes): its
/// caches are likely warm for it.
pub fn warm(memory: *admission.Admission, cand: Candidate) bool {
    return memory.knows(cand.key);
}

/// What `cand` reserves at the gate: what jobs of its name took, if trusted.
pub fn needMb(memory: *admission.Admission, cand: Candidate) u64 {
    return if (cand.trusted) memory.estimate(cand.key) else admission.Learned.min_mb;
}

pub fn choose(memory: *admission.Admission, cands: []const Candidate, o: Options) Choice {
    var ahead_mb: u64 = 0;
    var first_held: ?usize = null;
    var first_hold: admission.Hold = undefined;
    for (cands, 0..) |cand, i| {
        if (o.cold_delay_ms > 0 and cand.age_ms < o.cold_delay_ms and !warm(memory, cand)) continue;
        switch (memory.offer(.{
            .request_id = cand.job.id,
            .key = cand.key,
            .trusted = cand.trusted,
            .ahead_mb = ahead_mb,
            .claimed = o.claimed,
        })) {
            .admitted => return .{ .take = .{ .index = i, .forced = null, .passed = first_held } },
            .forced => |h| return .{ .take = .{ .index = i, .forced = h, .passed = first_held } },
            .held => |h| {
                if (first_held != null) continue;
                first_held = i;
                first_hold = h;
                if (cand.job.id == o.keep_room_for) ahead_mb = needMb(memory, cand);
            },
            .full => break,
        }
    }
    return if (first_held) |i| .{ .held = .{ .index = i, .hold = first_hold } } else .none;
}

test "the waiting jobs' path names the scope and the labels' names, escaped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const labels = [_][]const u8{ "ubuntu-latest:docker://node:20", "zig", "a b" };
    try std.testing.expectEqualStrings(
        "repos/zradmin/main/actions/runners/jobs?labels=ubuntu-latest%2Czig%2Ca%20b",
        try jobsPath(arena, "repo:zradmin/main", &labels),
    );
    try std.testing.expectEqualStrings("orgs/zr/actions/runners/jobs?labels=zig", try jobsPath(arena, "org:zr", labels[1..2]));
    try std.testing.expectEqualStrings("user/actions/runners/jobs?labels=zig", try jobsPath(arena, "user", labels[1..2]));
    try std.testing.expectEqualStrings("admin/actions/runners/jobs?labels=zig", try jobsPath(arena, "admin", labels[1..2]));
}

test "only waiting jobs with a handle are candidates, oldest first" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const text =
        \\[{"id":9,"handle":"h9","repo_id":1,"run_id":3,"name":"late","status":"waiting","runs_on":["zig"]},
        \\ {"id":4,"handle":"h4","repo_id":1,"run_id":2,"name":"early","status":"waiting"},
        \\ {"id":5,"handle":"h5","repo_id":1,"run_id":2,"name":"busy","status":"running"},
        \\ {"id":6,"handle":"","repo_id":1,"run_id":2,"name":"no handle","status":"waiting"}]
    ;
    const got = try parseWaiting(a.allocator(), text);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("h4", got[0].handle);
    try std.testing.expectEqual(@as(u64, 9), got[1].id);
    try std.testing.expectError(error.BadResponse, parseWaiting(a.allocator(), "{\"message\":\"no\"}"));
    // Forgejo answers no jobs at all with `null`, as forge-live saw.
    try std.testing.expectEqual(@as(usize, 0), (try parseWaiting(a.allocator(), "null")).len);
    try std.testing.expectEqual(@as(usize, 0), (try parseWaiting(a.allocator(), "[]")).len);
}

test "a repository's full name goes into a path only as owner/name" {
    try std.testing.expect(validFullName("zradmin/main"));
    try std.testing.expect(validFullName("a.b/c-d_e"));
    for ([_][]const u8{ "", "noslash", "/x", "x/", "a/b/c", "a/../b", "a/b?c", "a/b c" }) |bad|
        try std.testing.expect(!validFullName(bad));
}

test "machines rank the same jobs in different orders, and each the same way every time" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var jobs: [8]Candidate = undefined;
    for (&jobs, 0..) |*c, i| c.* = .{ .job = .{ .id = 100 + i, .handle = "", .repo_id = 1, .run_id = 1, .name = "" }, .key = 0, .trusted = true };
    const on_a = try arena.dupe(Candidate, &jobs);
    const on_b = try arena.dupe(Candidate, &jobs);
    rank(on_a, "machine-a", 60_000);
    rank(on_b, "machine-b", 60_000);
    // Two machines with room reach first for different jobs (true of these names; any two
    // names differ for most job sets).
    try std.testing.expect(on_a[0].job.id != on_b[0].job.id);
    const again = try arena.dupe(Candidate, &jobs);
    rank(again, "machine-a", 60_000);
    for (on_a, again) |x, y| try std.testing.expectEqual(x.job.id, y.job.id);
}

test "a job that has waited the age step comes first on every machine, oldest first" {
    var jobs: [4]Candidate = undefined;
    for (&jobs, 0..) |*c, i| c.* = .{ .job = .{ .id = 10 + i, .handle = "", .repo_id = 1, .run_id = 1, .name = "" }, .key = 0, .trusted = true };
    jobs[3].age_ms = 60_000;
    jobs[2].age_ms = 90_000;
    for ([_][]const u8{ "machine-a", "machine-b", "machine-c" }) |self| {
        var on = jobs;
        rank(&on, self, 60_000);
        try std.testing.expectEqual(@as(u64, 12), on[0].job.id);
        try std.testing.expectEqual(@as(u64, 13), on[1].job.id);
    }
}

test "exactly one machine keeps room for a held job, and only one big enough for it" {
    const peers = [_]Peer{ .{ .name = "big", .max_mb = 16_000 }, .{ .name = "small", .max_mb = 2_000 }, .{ .name = "any" }, .{ .name = "big2", .max_mb = 12_000 } };
    for (0..200) |id| {
        var keepers: usize = 0;
        for (peers) |p| {
            const c: Cluster = .{ .self = p.name, .peers = &peers, .cold_delay_ms = 0 };
            if (c.keepsRoom(id, 8_000)) {
                keepers += 1;
                try std.testing.expect(!std.mem.eql(u8, p.name, "small"));
            }
        }
        try std.testing.expectEqual(@as(usize, 1), keepers);
    }
    // A job no peer could hold still has one machine keeping room (the forced rule then starts it).
    var keepers: usize = 0;
    for (peers[0..2]) |p| {
        const c: Cluster = .{ .self = p.name, .peers = peers[0..2], .cold_delay_ms = 0 };
        if (c.keepsRoom(7, 50_000)) keepers += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), keepers);
}

test "RUNNER_CLUSTER_PEERS names each machine once, with or without its size, this one among them" {
    try std.testing.expect(Cluster.valid("a:8800,b,c:0", "b"));
    try std.testing.expect(Cluster.valid("a", "a"));
    try std.testing.expect(Cluster.valid("zr-test2:6000, zr.test_3:1", "zr.test_3"));
    for ([_][]const u8{ "", "a,b", "c,c", "c:", "c:x", "c:-1", ",c", "c,", "c/d", "c:1:2" }) |bad|
        try std.testing.expect(!Cluster.valid(bad, "c"));
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const peers = try Cluster.parsePeers(a.allocator(), "a:8800, b");
    try std.testing.expectEqualStrings("b", peers[1].name);
    try std.testing.expectEqual(@as(u64, 8800), peers[0].max_mb);
    try std.testing.expectEqual(@as(u64, 0), peers[1].max_mb);
}

test "a job's age counts from when this machine first saw it, and a job gone is forgotten" {
    var p: Pick = .{ .gpa = std.testing.allocator, .token = "", .jobs_path = "" };
    defer p.deinit();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const j = struct {
        fn w(id: u64) Waiting {
            return .{ .id = id, .handle = "h", .repo_id = 1, .run_id = 1, .name = "" };
        }
    }.w;
    _ = try p.ages(a.allocator(), &.{ j(1), j(2) }, 1_000);
    const later = try p.ages(a.allocator(), &.{ j(2), j(3) }, 4_000);
    try std.testing.expectEqual(@as(i64, 3_000), later[0]);
    try std.testing.expectEqual(@as(i64, 0), later[1]);
    try std.testing.expect(!p.seen.contains(1));
    // Seen again after it was gone: new again.
    const back = try p.ages(a.allocator(), &.{j(1)}, 9_000);
    try std.testing.expectEqual(@as(i64, 0), back[0]);
}
