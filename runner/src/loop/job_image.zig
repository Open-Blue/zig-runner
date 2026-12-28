//! The image a job without `container:` runs in: the operator's (`RUNNER_IMAGE`), or the Ubuntu
//! release its label names (`steps/ubuntu.zig`). A runner whose own labels name one release, or
//! none, gives it to every job. One that takes both `ubuntu-latest` and `ubuntu-24.04` has to know
//! which a job asked for: a Gitea or Forgejo job brings its `runs-on`; GitHub's message does not
//! have it, so GitHub is asked, with the job's own token.

const std = @import("std");
const Config = @import("../config.zig").Config;
const broker = @import("../github/broker.zig");
const job_mod = @import("../job.zig");
const ubuntu = @import("../steps/ubuntu.zig");

const Allocator = std.mem.Allocator;

const Chosen = struct {
    image: []const u8,
    /// Said in "Set up job" when the job may not be on the release it asked for.
    note: []const u8 = "",
};

pub fn forJob(arena: Allocator, io: std.Io, cfg: *const Config, job: job_mod.Job) !Chosen {
    if (cfg.image.len > 0) return .{ .image = cfg.image };
    if (ubuntu.Offered.of(cfg.labels).only()) |r| return .{ .image = r.image() };
    // Neither is asked for by a job that brings its own image.
    if (job.container != null) return .{ .image = ubuntu.default.image() };
    if (job.runs_on) |labels| return .{ .image = ubuntu.asked(labels).image() };
    var why: []const u8 = "";
    const labels = labelsAtGithub(arena, io, cfg.github_api, job, &why) catch |e| {
        if (e == error.Canceled or e == error.OutOfMemory) return e;
        return .{ .image = ubuntu.default.image(), .note = try std.fmt.allocPrint(arena, "Ubuntu {s}: this runner " ++
            "offers more than one release, and GitHub did not say which label this job asked for ({s}). " ++
            "`permissions: actions: read` lets the runner ask.", .{
            ubuntu.default.version(), if (why.len > 0) why else @errorName(e),
        }) };
    };
    return .{ .image = ubuntu.asked(labels).image() };
}

/// The images to have ready before a job comes, the first the likeliest: the operator's, or each
/// release the runner's labels name.
pub const Warm = struct {
    image: []const u8,
    too: []const ubuntu.Release = &.{},

    pub fn of(cfg: *const Config, buf: *ubuntu.Offered.Buf) Warm {
        if (cfg.image.len > 0) return .{ .image = cfg.image };
        const all = ubuntu.Offered.of(cfg.labels).each(buf);
        return .{ .image = all[0].image(), .too = all[1..] };
    }
};

/// The job's `runs-on`, from GitHub's record of the job.
fn labelsAtGithub(arena: Allocator, io: std.Io, api: []const u8, job: job_mod.Job, why: *[]const u8) ![]const []const u8 {
    if (job.check_run_id == 0 or job.github.repository.len == 0) return error.UnknownJob;
    const url = try std.fmt.allocPrint(arena, "{s}/repos/{s}/actions/jobs/{d}", .{ api, job.github.repository, job.check_run_id });
    const token = for (job.secret_vars) |v| {
        if (std.mem.eql(u8, v.name, "GITHUB_TOKEN")) break v.value;
    } else null;
    const r = try broker.request(arena, io, .GET, url, null, .{ .token = token, .resend = .once_more, .max_body = 1 << 20 });
    if (r.status.class() != .success) {
        why.* = try std.fmt.allocPrint(arena, "HTTP {d}", .{@backingInt(r.status)});
        return error.Refused;
    }
    const Record = struct { labels: []const []const u8 };
    const record = std.json.parseFromSliceLeaky(Record, arena, r.body, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadResponse;
    return record.labels;
}

const testserver = @import("../testing/github_testserver.zig");

fn testJob() job_mod.Job {
    return .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 777,
        .secrets = &.{},
        .secret_vars = &.{.{ .name = "GITHUB_TOKEN", .value = "ghs_job" }},
        .github = .{ .repository = "o/r" },
        .steps = &.{},
    };
}

test "a job's image: the operator's, the runner's one release, or the one the job's runs-on names" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    // Nothing here may ask GitHub: there is none at this address, and it would be said in a note.
    var cfg: Config = .{ .gh_token = "", .scope = undefined, .github_api = "http://127.0.0.1:1" };
    var job = testJob();
    for ([_]struct { image: []const u8 = "", labels: []const u8, runs_on: ?[]const []const u8 = null, want: []const u8 }{
        .{ .labels = "self-hosted,linux", .want = ubuntu.Release.noble.image() },
        .{ .labels = "ubuntu-latest", .want = ubuntu.Release.resolute.image() },
        .{ .labels = "ubuntu-24.04", .runs_on = &.{"ubuntu-latest"}, .want = ubuntu.Release.noble.image() },
        .{ .labels = "ubuntu-latest,ubuntu-24.04", .runs_on = &.{"ubuntu-latest"}, .want = ubuntu.Release.resolute.image() },
        .{ .labels = "ubuntu-latest,ubuntu-24.04", .runs_on = &.{"ubuntu-24.04"}, .want = ubuntu.Release.noble.image() },
        .{ .labels = "ubuntu-latest,ubuntu-24.04", .runs_on = &.{"self-hosted"}, .want = ubuntu.default.image() },
        .{ .image = "my/image:1", .labels = "ubuntu-latest", .want = "my/image:1" },
    }) |case| {
        cfg.image = case.image;
        cfg.labels = case.labels;
        job.runs_on = case.runs_on;
        const got = try forJob(arena, io, &cfg, job);
        try std.testing.expectEqualStrings(case.want, got.image);
        try std.testing.expectEqualStrings("", got.note);
    }
}

test "a runner of two releases asks GitHub which label a job asked for, and says so when it cannot know" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [64]u8 = undefined;
    const cfg: Config = .{ .gh_token = "", .scope = undefined, .github_api = server.url(&buf, "127.0.0.1", ""), .labels = "ubuntu-latest,ubuntu-24.04" };
    server.actions.job = .{ .id = 777, .token = "ghs_job", .body = "{\"id\":777,\"labels\":[\"ubuntu-latest\"]}" };
    const got = try forJob(arena, std.testing.io, &cfg, testJob());
    try std.testing.expectEqualStrings("", got.note);
    try std.testing.expectEqualStrings(ubuntu.Release.resolute.image(), got.image);

    // Without the permission, the job runs on the default, and its log says why.
    server.actions.job.token = "another";
    const refused = try forJob(arena, std.testing.io, &cfg, testJob());
    try std.testing.expectEqualStrings(ubuntu.default.image(), refused.image);
    try std.testing.expect(std.mem.indexOf(u8, refused.note, "(HTTP 403)") != null);
    // One with its own image is not asked about.
    const before = server.actions_calls.load(.acquire);
    var own = testJob();
    own.container = .{ .name = "job", .image = .{ .lit = "alpine" } };
    try std.testing.expectEqualStrings("", (try forJob(arena, std.testing.io, &cfg, own)).note);
    try std.testing.expectEqual(before, server.actions_calls.load(.acquire));
}
