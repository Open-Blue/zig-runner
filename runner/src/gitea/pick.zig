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
};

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

    /// Past this many runs remembered, they are all forgotten and looked up again.
    const max_runs = 1024;

    pub fn deinit(p: *Pick) void {
        var r = p.repos.valueIterator();
        while (r.next()) |v| p.gpa.free(v.*);
        p.repos.deinit(p.gpa);
        p.forgetRuns();
        p.runs.deinit(p.gpa);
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
        failure: *Failure,
    ) ![]Candidate {
        const waiting = try parseWaiting(arena, try c.rest(arena, io, p.jobs_path, p.token, failure));
        var out: std.ArrayList(Candidate) = .empty;
        for (waiting) |j| {
            const full = try p.repoName(c, arena, io, j.repo_id, failure);
            const run = try p.runOf(c, arena, io, full, j.run_id, failure);
            // A fork's pull request is untrusted; any other job is taken to be trusted, which
            // reserves the most it could: the gate looks again once the task names the job.
            const trusted = !run.fork;
            try out.append(arena, .{ .job = j, .key = try keyOf(arena, memory, trusted, run, j.name), .trusted = trusted });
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
/// keep it waiting for good.
pub const Choice = union(enum) {
    /// `passed`: the first job held that it went ahead of.
    take: struct { index: usize, forced: ?admission.Hold, passed: ?usize },
    /// None fits now; the first that waits, and why.
    held: struct { index: usize, hold: admission.Hold },
    none,
};

pub fn choose(memory: *admission.Admission, cands: []const Candidate, claimed: bool, keep_room_for: u64) Choice {
    var ahead_mb: u64 = 0;
    var first_held: ?usize = null;
    var first_hold: admission.Hold = undefined;
    for (cands, 0..) |cand, i| {
        switch (memory.offer(.{
            .request_id = cand.job.id,
            .key = cand.key,
            .trusted = cand.trusted,
            .ahead_mb = ahead_mb,
            .claimed = claimed,
        })) {
            .admitted => return .{ .take = .{ .index = i, .forced = null, .passed = first_held } },
            .forced => |h| return .{ .take = .{ .index = i, .forced = h, .passed = first_held } },
            .held => |h| {
                if (first_held != null) continue;
                first_held = i;
                first_hold = h;
                if (cand.job.id == keep_room_for)
                    ahead_mb = if (cand.trusted) memory.estimate(cand.key) else admission.Learned.min_mb;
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
