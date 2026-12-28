//! GitHub's runner scale-set API (#231): the client a scale-set listener (`loop.Listener`) talks
//! to. One listener per process holds a message session for a scale set and is told of each job
//! before any runner has it (`JobAvailable`, with the job's repository, workflow, name, event and
//! labels). It acquires only the jobs it has room for (`acquireJobs`), and registers a JIT runner
//! for each (`generateJit`), whose files are the same as `generate-jitconfig`'s: the broker
//! session, `acquirejob`, `Renewer`, `CancelWatch` and `completejob` then run the job as they
//! always did.
//!
//! The protocol is GitHub's Actions service, as actions/scaleset (the official Go client, which
//! actions-runner-controller runs on) speaks it, at f7a32d4 (2026-12-16): `client.go`,
//! `session_client.go`, `types.go`, `listener/listener.go`. The routes are `6.0-preview` ones with
//! no REST documentation, as the broker's are.
//!
//! - A registration token from GitHub's REST API (`GH_TOKEN` or the GitHub App) is exchanged at
//!   `POST /actions/runner-registration` (`Authorization: RemoteAuth <token>`) for the Actions
//!   service's URL and an admin token, a JWT that is fetched again a minute before it expires.
//! - With the admin token: the scale set is found by name in the runner group, or made; a message
//!   session is made for it (`POST .../sessions`), refreshed (`PATCH`) when its queue token
//!   expires, and deleted when the listener stops; JIT runners are generated.
//! - With the session's own token: the message queue is long-polled (about 50 s, 202 when nothing
//!   came) with the last message's id and the capacity the listener has
//!   (`X-ScaleSetMaxCapacity`), each message is deleted once handled (its acknowledgement: one not
//!   deleted comes again), and jobs are acquired by their request ids.
//!
//! Every request goes through `broker.request`, so through the network library and its `request:`
//! line, which never shows a query or a token (`request_log.zig`). No answer's body is logged
//! whole: the session's and the admin's answers carry tokens.
const std = @import("std");
const Config = @import("../config.zig").Config;
const broker = @import("broker.zig");
const jitconfig = @import("jitconfig.zig");

const Allocator = std.mem.Allocator;

/// The Actions service's API version every call here asks for, as the Go client does.
pub const api_version = "6.0-preview";

pub const Error = error{
    /// The service refused a call, other than for the reasons below; why is in the `Refusal`.
    ScaleSetRejected,
    /// Another listener holds the scale set's session (409): two processes listening as one scale
    /// set is a configuration error, not something to retry for ever.
    SessionConflict,
    /// The session's queue token expired (401): `refreshSession`, then try again.
    SessionExpired,
    /// The session is gone (404, or a refresh refused): make a new one.
    SessionGone,
    /// A token or URL longer than the client keeps.
    TooLong,
    /// An answer longer than `broker.request` reads.
    ResponseTooLarge,
} || jitconfig.Error;

/// The service's figures for the scale set, as each message and a new session carry them.
pub const Statistics = struct {
    totalAvailableJobs: u32 = 0,
    totalAcquiredJobs: u32 = 0,
    totalAssignedJobs: u32 = 0,
    totalRunningJobs: u32 = 0,
    totalRegisteredRunners: u32 = 0,
    totalBusyRunners: u32 = 0,
    totalIdleRunners: u32 = 0,
};

/// One job message of a batch (`JobMessageBase` and its kinds in the Go client's `types.go`).
pub const Job = struct {
    kind: Kind,
    /// What `acquireJobs` takes, and what the broker's job request names (`runner_request_id`).
    request_id: u64,
    /// `owner/name`.
    repository: []const u8,
    /// The workflow file the job is defined in, `owner/name/.github/workflows/x.yml@<ref>`.
    workflow_ref: []const u8,
    display_name: []const u8,
    event: []const u8,
    labels: []const []const u8,
    /// RFC 3339, as GitHub wrote it.
    queue_time: []const u8,
    /// `JobStarted` and `JobCompleted`: the runner that has the job.
    runner_name: []const u8,
    /// `JobCompleted`: `succeeded`, `failed`, `canceled`, ...
    result: []const u8,

    pub const Kind = enum { available, assigned, started, completed, other };
};

/// One answer of the message queue: its id (deleted, and passed as `lastMessageId`, once handled),
/// the scale set's figures, and the job messages it carries, at most 50.
pub const Message = struct {
    id: u64,
    /// Null when the message carried none.
    statistics: ?Statistics,
    jobs: []const Job,
};

/// The client's long-lived state: the Actions service it talks to, its admin token, the scale set
/// and its session. In fixed buffers, so a listener that runs for weeks and fetches tokens every
/// hour does not grow.
pub const Client = struct {
    io: std.Io,
    cfg: *const Config,
    service: Text(1024) = .{},
    admin: Text(8192) = .{},
    /// When `admin` expires, in Unix seconds (its `exp`).
    admin_expires: i64 = 0,
    scale_set_id: u64 = 0,
    session_id: Text(128) = .{},
    queue_url: Text(2048) = .{},
    queue_token: Text(8192) = .{},
    /// The figures the session was made with.
    statistics: Statistics = .{},

    /// An admin token is fetched again this long before it expires, as the Go client does.
    const admin_margin_secs = 60;

    /// The Actions service's URL and an admin token for GH_SCOPE: a registration token from the
    /// REST API, exchanged at `/actions/runner-registration`. A registration token just made is not
    /// always usable at once, so a 401 or 403 there is tried again, twice, a second apart (the Go
    /// client retries those for this call alone). Why GitHub refused goes to `refusal`.
    pub fn connect(c: *Client, arena: Allocator, refusal: *jitconfig.Refusal) Error!void {
        const reg_url = try std.fmt.allocPrint(arena, "{s}/registration-token", .{
            try jitconfig.runnersUrl(arena, c.cfg),
        });
        const reg = try jitconfig.manage(arena, c.io, c.cfg, .POST, reg_url, refusal);
        if (reg.status.class() != .success) return rejected(arena, reg, refusal);
        const Token = struct { token: []const u8 };
        const t = parse(Token, arena, reg.body) catch return error.BadResponse;

        const url = try std.fmt.allocPrint(arena, "{s}/actions/runner-registration", .{c.cfg.github_api});
        var body: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{
            .url = try configUrl(arena, c.cfg),
            .runner_event = "register",
        }, .{}, &body.writer);
        const remote_auth = try std.fmt.allocPrint(arena, "RemoteAuth {s}", .{t.token});
        var attempt: u32 = 0;
        const r = while (true) : (attempt += 1) {
            const r = try broker.request(arena, c.io, .POST, url, body.written(), .{
                .extra_headers = &.{.{ .name = "Authorization", .value = remote_auth }},
                .resend = .once_more,
            });
            const code = @backingInt(r.status);
            if ((code != 401 and code != 403) or attempt == 2) break r;
            c.io.sleep(.fromSeconds(1), .awake) catch return error.Canceled;
        };
        if (r.status.class() != .success) return rejected(arena, r, refusal);
        const Conn = struct { url: []const u8, token: []const u8 };
        const conn = parse(Conn, arena, r.body) catch return error.BadResponse;
        if (conn.url.len == 0 or conn.token.len == 0) return error.BadResponse;
        c.admin_expires = jwtExpiry(arena, conn.token) orelse return error.BadResponse;
        try c.service.set(std.mem.trimEnd(u8, conn.url, "/"));
        try c.admin.set(conn.token);
    }

    /// `connect`, unless the admin token has more than `admin_margin_secs` left.
    fn fresh(c: *Client, arena: Allocator, refusal: *jitconfig.Refusal) Error!void {
        const now = std.Io.Clock.real.now(c.io).toSeconds();
        if (c.admin.len > 0 and now < c.admin_expires - admin_margin_secs) return;
        return c.connect(arena, refusal);
    }

    /// The scale set named `name` in `Config.runner_group_id`, made with `labels` (comma-separated)
    /// when there is none: its id, kept in `scale_set_id`. A name is unique within a group.
    pub fn scaleSet(
        c: *Client,
        arena: Allocator,
        name: []const u8,
        labels: []const u8,
        refusal: *jitconfig.Refusal,
    ) Error!u64 {
        // Looked up in the collection, whatever was found before.
        c.scale_set_id = 0;
        const query = try std.fmt.allocPrint(arena, "runnerGroupId={d}&name={s}", .{
            c.cfg.runner_group_id, name,
        });
        const found = try c.adminCall(arena, .GET, "", query, null, .once_more, refusal);
        if (found.status.class() != .success) return rejected(arena, found, refusal);
        const List = struct { count: u32 = 0, value: []const struct { id: u64 } = &.{} };
        const list = parse(List, arena, found.body) catch return error.BadResponse;
        if (list.count > 1 or list.value.len > 1) return error.BadResponse;
        if (list.value.len == 1) {
            c.scale_set_id = list.value[0].id;
            return c.scale_set_id;
        }

        const Label = struct { name: []const u8, type: []const u8 = "System" };
        var all: std.ArrayList(Label) = .empty;
        try all.append(arena, .{ .name = name });
        var it = std.mem.tokenizeScalar(u8, labels, ',');
        while (it.next()) |raw| {
            const l = std.mem.trim(u8, raw, " ");
            if (l.len == 0 or std.ascii.eqlIgnoreCase(l, name)) continue;
            try all.append(arena, .{ .name = l });
        }
        var body: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{
            .name = name,
            .runnerGroupId = c.cfg.runner_group_id,
            .labels = all.items,
            .RunnerSetting = .{ .disableUpdate = true },
        }, .{}, &body.writer);
        // Not sent again on an unknown outcome: a second would be refused as a duplicate name, and
        // the next start finds the first.
        const made = try c.adminCall(arena, .POST, "", null, body.written(), .never, refusal);
        if (made.status.class() != .success) return rejected(arena, made, refusal);
        const Made = struct { id: u64 };
        c.scale_set_id = (parse(Made, arena, made.body) catch return error.BadResponse).id;
        return c.scale_set_id;
    }

    /// A message session for the scale set, owned by `owner` (shown in GitHub's UI). 409: another
    /// listener holds one (`error.SessionConflict`).
    pub fn createSession(c: *Client, arena: Allocator, owner: []const u8, refusal: *jitconfig.Refusal) Error!void {
        var body: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{ .ownerName = owner }, .{}, &body.writer);
        const r = try c.adminCall(arena, .POST, "/sessions", null, body.written(), .never, refusal);
        if (@backingInt(r.status) == 409) {
            noteRefusal(arena, r, refusal);
            return error.SessionConflict;
        }
        if (r.status.class() != .success) return rejected(arena, r, refusal);
        try c.keepSession(arena, r.body);
    }

    /// A new queue token for the session (`PATCH`), after the queue answered 401. A session the
    /// service no longer has is `error.SessionGone`: make a new one.
    pub fn refreshSession(c: *Client, arena: Allocator, refusal: *jitconfig.Refusal) Error!void {
        const path = try std.fmt.allocPrint(arena, "/sessions/{s}", .{c.session_id.get()});
        const r = try c.adminCall(arena, .PATCH, path, null, null, .once_more, refusal);
        if (r.status.class() != .success) {
            noteRefusal(arena, r, refusal);
            return error.SessionGone;
        }
        try c.keepSession(arena, r.body);
    }

    /// Ends the session, best effort (the service ends an abandoned one itself): true when it is
    /// gone. A stop must not leave it held, or the next start meets a 409 until the service lets
    /// go.
    pub fn deleteSession(c: *Client, arena: Allocator) bool {
        if (c.session_id.len == 0) return true;
        var refusal: jitconfig.Refusal = .{};
        const path = std.fmt.allocPrint(arena, "/sessions/{s}", .{c.session_id.get()}) catch return false;
        const r = c.adminCall(arena, .DELETE, path, null, null, .once_more, &refusal) catch return false;
        const gone = r.status.class() == .success or @backingInt(r.status) == 404;
        if (gone) c.session_id.len = 0;
        return gone;
    }

    fn keepSession(c: *Client, arena: Allocator, body: []const u8) Error!void {
        const S = struct {
            sessionId: []const u8,
            messageQueueUrl: []const u8,
            messageQueueAccessToken: []const u8,
            statistics: ?Statistics = null,
        };
        const s = parse(S, arena, body) catch return error.BadResponse;
        if (s.sessionId.len == 0 or s.messageQueueUrl.len == 0 or s.messageQueueAccessToken.len == 0)
            return error.BadResponse;
        try c.session_id.set(s.sessionId);
        try c.queue_url.set(s.messageQueueUrl);
        try c.queue_token.set(s.messageQueueAccessToken);
        // A refresh may leave the figures out: the session's stay (actions/scaleset #158).
        if (s.statistics) |st| c.statistics = st;
    }

    /// Acquires the jobs `ids` (request ids from `JobAvailable`) for the scale set: the ids it got,
    /// in the service's order. One another runner took first is left out. Acquiring one already
    /// acquired does nothing, so the request may go twice.
    pub fn acquireJobs(c: *Client, arena: Allocator, ids: []const u64, refusal: *jitconfig.Refusal) Error![]const u64 {
        var body: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(ids, .{}, &body.writer);
        const url = try c.scaleSetUrl(arena, "/acquirejobs", null);
        const r = try send(arena, c.io, .POST, url, body.written(), c.queue_token.get(), .once_more, refusal);
        if (@backingInt(r.status) == 401) return error.SessionExpired;
        if (r.status.class() != .success) return rejected(arena, r, refusal);
        const Acquired = struct { value: []const u64 = &.{} };
        return (parse(Acquired, arena, r.body) catch return error.BadResponse).value;
    }

    /// A JIT runner of the scale set named `name`: its id, name and files, decoded as
    /// `jitconfig.generate`'s are. Not sent again on an unknown outcome: a second would be a second
    /// runner.
    pub fn generateJit(c: *Client, arena: Allocator, name: []const u8, refusal: *jitconfig.Refusal) Error!jitconfig.Jit {
        var body: std.Io.Writer.Allocating = .init(arena);
        try std.json.Stringify.value(.{ .name = name, .workFolder = "_work" }, .{}, &body.writer);
        const r = try c.adminCall(arena, .POST, "/generatejitconfig", null, body.written(), .never, refusal);
        if (r.status.class() != .success) return rejected(arena, r, refusal);
        const Generated = struct {
            runner: struct { id: u64, name: []const u8 },
            encodedJITConfig: []const u8,
        };
        const g = parse(Generated, arena, r.body) catch return error.BadResponse;
        return .{
            .runner_id = g.runner.id,
            .runner_name = g.runner.name,
            .files = jitconfig.decode(arena, g.encodedJITConfig) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadResponse,
            },
        };
    }

    /// A call to the scale set's routes (`path` after `.../runnerscalesets/<id>`, or after
    /// `.../runnerscalesets` before the scale set is known) with the admin token.
    fn adminCall(
        c: *Client,
        arena: Allocator,
        method: std.http.Method,
        path: []const u8,
        query: ?[]const u8,
        body: ?[]const u8,
        resend: broker.Resend,
        refusal: *jitconfig.Refusal,
    ) Error!broker.Response {
        try c.fresh(arena, refusal);
        const url = try c.scaleSetUrl(arena, path, query);
        return send(arena, c.io, method, url, body, c.admin.get(), resend, refusal);
    }

    fn scaleSetUrl(c: *const Client, arena: Allocator, path: []const u8, query: ?[]const u8) Allocator.Error![]const u8 {
        const base = c.service.get();
        const q = query orelse "";
        const sep = if (q.len > 0) "&" else "";
        if (c.scale_set_id == 0) return std.fmt.allocPrint(
            arena,
            "{s}/_apis/runtime/runnerscalesets{s}?{s}{s}api-version=" ++ api_version,
            .{ base, path, q, sep },
        );
        return std.fmt.allocPrint(
            arena,
            "{s}/_apis/runtime/runnerscalesets/{d}{s}?{s}{s}api-version=" ++ api_version,
            .{ base, c.scale_set_id, path, q, sep },
        );
    }
};

/// One long poll of the session's message queue (`queue_url`, `token`: copies, as it runs beside
/// the listener's other calls): the next message after `last_id`, or null when none came in the
/// service's hold (202). `capacity` is how many more jobs the listener could take
/// (`X-ScaleSetMaxCapacity`): with 0 the service offers it none. No deadline of its own: the
/// caller's timer and stop end it.
pub fn getMessage(
    arena: Allocator,
    io: std.Io,
    queue_url: []const u8,
    token: []const u8,
    last_id: u64,
    capacity: u32,
    refusal: *jitconfig.Refusal,
) Error!?Message {
    const url = if (last_id > 0) try std.fmt.allocPrint(arena, "{s}{s}lastMessageId={d}", .{
        queue_url,
        if (std.mem.indexOfScalar(u8, queue_url, '?') == null) "?" else "&",
        last_id,
    }) else queue_url;
    const r = try broker.request(arena, io, .GET, url, null, .{
        .token = token,
        .accept = "application/json; api-version=" ++ api_version,
        .extra_headers = &.{.{
            .name = "X-ScaleSetMaxCapacity",
            .value = try std.fmt.allocPrint(arena, "{d}", .{capacity}),
        }},
        .deadline = null,
        .resend = .once_more,
    });
    switch (@backingInt(r.status)) {
        202 => return null,
        401 => return error.SessionExpired,
        404 => return error.SessionGone,
        else => {},
    }
    if (r.status.class() != .success) return rejected(arena, r, refusal);
    if (r.body.len == 0) return null;
    return parseMessage(arena, r.body) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
}

/// Acknowledges the message `id`: deleted from the queue, so it is not delivered again. One already
/// gone (404) is acknowledged.
pub fn deleteMessage(
    arena: Allocator,
    io: std.Io,
    queue_url: []const u8,
    token: []const u8,
    id: u64,
    refusal: *jitconfig.Refusal,
) Error!void {
    // The id goes at the end of the path, before any query.
    const q = std.mem.indexOfScalar(u8, queue_url, '?') orelse queue_url.len;
    const url = try std.fmt.allocPrint(arena, "{s}/{d}{s}", .{ queue_url[0..q], id, queue_url[q..] });
    const r = try send(arena, io, .DELETE, url, null, token, .once_more, refusal);
    if (@backingInt(r.status) == 401) return error.SessionExpired;
    if (r.status.class() != .success and @backingInt(r.status) != 404) return rejected(arena, r, refusal);
}

/// A message of the queue: its id, figures and job messages. The batch is a JSON array written as
/// a string in `body`. A message of another type carries no jobs; a job message of a kind not known
/// here is `Kind.other`.
pub fn parseMessage(arena: Allocator, text: []const u8) !Message {
    const Outer = struct {
        messageId: u64,
        messageType: []const u8 = "",
        body: ?[]const u8 = null,
        statistics: ?Statistics = null,
    };
    const outer = try parse(Outer, arena, text);
    var msg: Message = .{ .id = outer.messageId, .statistics = outer.statistics, .jobs = &.{} };
    if (!std.mem.eql(u8, outer.messageType, "RunnerScaleSetJobMessages")) return msg;
    const batch = outer.body orelse return msg;
    if (batch.len == 0) return msg;
    const Raw = struct {
        messageType: []const u8 = "",
        runnerRequestId: u64 = 0,
        repositoryName: ?[]const u8 = null,
        ownerName: ?[]const u8 = null,
        jobWorkflowRef: ?[]const u8 = null,
        jobDisplayName: ?[]const u8 = null,
        eventName: ?[]const u8 = null,
        requestLabels: ?[]const []const u8 = null,
        queueTime: ?[]const u8 = null,
        runnerName: ?[]const u8 = null,
        result: ?[]const u8 = null,
    };
    const raws = try parse([]const Raw, arena, batch);
    const jobs = try arena.alloc(Job, raws.len);
    for (raws, jobs) |raw, *j| {
        const owner = raw.ownerName orelse "";
        const repo = raw.repositoryName orelse "";
        j.* = .{
            .kind = kindOf(raw.messageType),
            .request_id = raw.runnerRequestId,
            .repository = if (owner.len > 0 and repo.len > 0)
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ owner, repo })
            else
                repo,
            .workflow_ref = raw.jobWorkflowRef orelse "",
            .display_name = raw.jobDisplayName orelse "",
            .event = raw.eventName orelse "",
            .labels = raw.requestLabels orelse &.{},
            .queue_time = raw.queueTime orelse "",
            .runner_name = raw.runnerName orelse "",
            .result = raw.result orelse "",
        };
    }
    msg.jobs = jobs;
    return msg;
}

fn kindOf(t: []const u8) Job.Kind {
    const kinds = [_]struct { []const u8, Job.Kind }{
        .{ "JobAvailable", .available },
        .{ "JobAssigned", .assigned },
        .{ "JobStarted", .started },
        .{ "JobCompleted", .completed },
    };
    for (kinds) |k| if (std.mem.eql(u8, t, k[0])) return k[1];
    return .other;
}

/// The ref a job's workflow file was read from: what follows the `@` of its `jobWorkflowRef`. For a
/// job not from a reusable workflow, the run's ref; the closest a `JobAvailable` comes to it.
pub fn workflowFileRef(workflow_ref: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, workflow_ref, '@') orelse return "";
    return workflow_ref[at + 1 ..];
}

/// The URL the runner-registration exchange names: GH_SCOPE on github.com, or on the test server
/// that stands for GitHub's API.
pub fn configUrl(arena: Allocator, cfg: *const Config) Allocator.Error![]const u8 {
    const server = if (std.mem.eql(u8, cfg.github_api, "https://api.github.com"))
        "https://github.com"
    else
        cfg.github_api;
    return switch (cfg.scope) {
        .repo => |r| std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ server, r.owner, r.name }),
        .org => |o| std.fmt.allocPrint(arena, "{s}/{s}", .{ server, o }),
    };
}

/// A request with `token` as its bearer. A spent rate limit, or a 429 or 503 that asked to wait,
/// is `error.RateLimited`, with how long in `refusal.limit_ms`.
fn send(
    arena: Allocator,
    io: std.Io,
    method: std.http.Method,
    url: []const u8,
    body: ?[]const u8,
    token: []const u8,
    resend: broker.Resend,
    refusal: *jitconfig.Refusal,
) Error!broker.Response {
    const r = try broker.request(arena, io, method, url, body, .{ .token = token, .resend = resend });
    const wait = r.limit_ms orelse if (r.wait_ms > 0) r.wait_ms else null;
    if (wait) |ms| {
        refusal.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body), .limit_ms = ms };
        return error.RateLimited;
    }
    return r;
}

/// Why the service refused, in `refusal`: its status and GitHub's `message`, never the whole body.
fn rejected(arena: Allocator, r: broker.Response, refusal: *jitconfig.Refusal) Error {
    noteRefusal(arena, r, refusal);
    return if (r.limit_ms != null) error.RateLimited else error.ScaleSetRejected;
}

/// What the service said when it refused `r`, in `refusal`, for a caller that returns an error of
/// its own (a 409's `SessionConflict`, a gone session's `SessionGone`).
fn noteRefusal(arena: Allocator, r: broker.Response, refusal: *jitconfig.Refusal) void {
    refusal.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
    if (r.limit_ms) |ms| refusal.limit_ms = ms;
}

fn parse(comptime T: type, arena: Allocator, text: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
}

/// When the JWT `token` expires (its `exp`, Unix seconds); null when it has none or is not a JWT.
/// Not verified: the service that issued it checks it, and this only decides when to fetch another.
pub fn jwtExpiry(arena: Allocator, token: []const u8) ?i64 {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return null;
    const payload = std.mem.trimEnd(u8, parts.next() orelse return null, "=");
    const dec = std.base64.url_safe_no_pad.Decoder;
    const len = dec.calcSizeForSlice(payload) catch return null;
    const json = arena.alloc(u8, len) catch return null;
    dec.decode(json, payload) catch return null;
    const Claims = struct { exp: ?i64 = null };
    const claims = parse(Claims, arena, json) catch return null;
    return claims.exp;
}

/// Up to `cap` bytes, kept in place.
fn Text(comptime cap: usize) type {
    return struct {
        buf: [cap]u8 = undefined,
        len: usize = 0,

        fn set(t: *@This(), s: []const u8) error{TooLong}!void {
            if (s.len > cap) return error.TooLong;
            @memcpy(t.buf[0..s.len], s);
            t.len = s.len;
        }

        pub fn get(t: *const @This()) []const u8 {
            return t.buf[0..t.len];
        }
    };
}

/// A configuration whose GitHub is `server`, for the repository o/r.
fn testConfig(arena: Allocator, server: *const @import("../testing/github_testserver.zig").Server) !Config {
    var buf: [64]u8 = undefined;
    return .{
        .gh_token = "ghp_test",
        .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
        .github_api = try arena.dupe(u8, server.url(&buf, "127.0.0.1", "")),
    };
}

test "the client makes the scale set and its session, polls, acquires, makes a JIT runner and acknowledges" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("../testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const fake = &server.scale;
    const cfg = try testConfig(arena, &server);
    // Every request's line, to see that none shows a token.
    const request_log = @import("request_log.zig");
    var lines: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer lines.deinit();
    request_log.capture = &lines;
    request_log.enabled.store(true, .monotonic);
    defer {
        request_log.capture = null;
        request_log.enabled.store(false, .monotonic);
    }

    var c: Client = .{ .io = io, .cfg = &cfg };
    var refusal: jitconfig.Refusal = .{};
    try c.connect(arena, &refusal);
    try std.testing.expect(std.mem.endsWith(u8, c.service.get(), "/actions-svc"));
    try std.testing.expectEqual(@as(i64, 4102444800), c.admin_expires);

    // Made the first time, found the second.
    try std.testing.expectEqual(@as(u64, 5), try c.scaleSet(arena, "zig-set", "self-hosted, zig-set,linux", &refusal));
    try std.testing.expectEqual(@as(u64, 5), try c.scaleSet(arena, "zig-set", "", &refusal));
    try std.testing.expectEqual(@as(u32, 1), fake.get("created"));

    try c.createSession(arena, "zig-set", &refusal);
    try std.testing.expectEqualStrings("mq-1", c.queue_token.get());
    const q = try arena.dupe(u8, c.queue_url.get());
    const t = try arena.dupe(u8, c.queue_token.get());

    // Nothing came: no message, and the listener's capacity was sent.
    try std.testing.expect(try getMessage(arena, io, q, t, 0, 3, &refusal) == null);
    try std.testing.expectEqual(@as(?u32, 3), fake.get("capacity"));

    fake.push(
        \\[{"messageType":"JobAvailable","runnerRequestId":11,"ownerName":"o","repositoryName":"r",
        \\ "jobId":"j1","jobWorkflowRef":"o/r/.github/workflows/ci.yml@refs/heads/main",
        \\ "jobDisplayName":"test (zig)","workflowRunId":4,"eventName":"push",
        \\ "requestLabels":["zig-set"],"queueTime":"2026-12-19T10:00:00Z","acquireJobUrl":"x"},
        \\ {"messageType":"JobCompleted","runnerRequestId":9,"result":"canceled","runnerName":null},
        \\ {"messageType":"JobSomethingNew","runnerRequestId":8}]
    );
    const msg = (try getMessage(arena, io, q, t, 0, 3, &refusal)).?;
    try std.testing.expectEqual(@as(u64, 1), msg.id);
    try std.testing.expectEqual(@as(usize, 3), msg.jobs.len);
    const job = msg.jobs[0];
    try std.testing.expectEqual(Job.Kind.available, job.kind);
    try std.testing.expectEqual(@as(u64, 11), job.request_id);
    try std.testing.expectEqualStrings("o/r", job.repository);
    try std.testing.expectEqualStrings("test (zig)", job.display_name);
    try std.testing.expectEqualStrings("push", job.event);
    try std.testing.expectEqualStrings("refs/heads/main", workflowFileRef(job.workflow_ref));
    try std.testing.expectEqualStrings("zig-set", job.labels[0]);
    try std.testing.expectEqual(Job.Kind.completed, msg.jobs[1].kind);
    try std.testing.expectEqualStrings("canceled", msg.jobs[1].result);
    try std.testing.expectEqual(Job.Kind.other, msg.jobs[2].kind);

    // 12 went to another scale set first: only 11 is ours.
    fake.take(12);
    try std.testing.expectEqualSlices(u64, &.{11}, try c.acquireJobs(arena, &.{ 11, 12 }, &refusal));
    const jit = try c.generateJit(arena, "zig-0a0b0c0d", &refusal);
    try std.testing.expectEqual(@as(u64, 101), jit.runner_id);
    try std.testing.expectEqualStrings("zig-0a0b0c0d", jit.runner_name);
    try std.testing.expectEqualStrings(".runner", jit.files[0].name);

    // Acknowledged, the message does not come again.
    try deleteMessage(arena, io, q, t, msg.id, &refusal);
    try std.testing.expectEqual(@as(u32, 1), fake.get("acks"));
    try std.testing.expect(try getMessage(arena, io, q, t, msg.id, 3, &refusal) == null);

    // The session timed out: the queue refuses its token, a refresh finds no session, and a new
    // one is made.
    fake.set("expired", true);
    try std.testing.expectError(error.SessionExpired, getMessage(arena, io, q, t, 1, 3, &refusal));
    try std.testing.expectError(error.SessionGone, c.refreshSession(arena, &refusal));
    try c.createSession(arena, "zig-set", &refusal);
    try std.testing.expectEqualStrings("mq-2", c.queue_token.get());
    try std.testing.expect(try getMessage(arena, io, c.queue_url.get(), c.queue_token.get(), 1, 3, &refusal) == null);

    try std.testing.expect(c.deleteSession(arena));
    try std.testing.expectEqual(@as(u32, 1), fake.get("session_deletes"));

    // No request line shows the registration token, the admin token or the queue's.
    const text = lines.written();
    try std.testing.expect(std.mem.indexOf(u8, text, "path=/actions-svc/_apis/runtime/runnerscalesets/5/acquirejobs") != null);
    for ([_][]const u8{ "AREGTOKEN", fake.admin(), "mq-1", "mq-2", "ghp_test" }) |secret|
        try std.testing.expect(std.mem.indexOf(u8, text, secret) == null);
}

test "a second listener for a scale set is refused its session, not retried" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("../testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const cfg = try testConfig(arena, &server);
    var c: Client = .{ .io = std.testing.io, .cfg = &cfg };
    var refusal: jitconfig.Refusal = .{};
    try c.connect(arena, &refusal);
    _ = try c.scaleSet(arena, "zig-set", "", &refusal);
    server.scale.set("conflict", true);
    try std.testing.expectError(error.SessionConflict, c.createSession(arena, "zig-set", &refusal));
    try std.testing.expectEqual(@as(u16, 409), @backingInt(refusal.status));
    try std.testing.expectEqualStrings("session exists", refusal.message);
}

test "a message of another type, or with no batch, carries no jobs; a JWT's expiry is read" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const other = try parseMessage(arena, "{\"messageId\":3,\"messageType\":\"Other\",\"body\":\"[]\"}");
    try std.testing.expectEqual(@as(u64, 3), other.id);
    try std.testing.expectEqual(@as(usize, 0), other.jobs.len);
    const empty = try parseMessage(arena, "{\"messageId\":4,\"messageType\":\"RunnerScaleSetJobMessages\"," ++
        "\"statistics\":{\"totalAssignedJobs\":2}}");
    try std.testing.expectEqual(@as(u32, 2), empty.statistics.?.totalAssignedJobs);
    try std.testing.expectEqual(@as(usize, 0), empty.jobs.len);
    try std.testing.expect(if (parseMessage(arena, "{\"messageId\":")) |_| false else |_| true);

    // {"exp":1700000000}, with and without padding; none, or no JWT at all.
    try std.testing.expectEqual(@as(?i64, 1700000000), jwtExpiry(arena, "h.eyJleHAiOjE3MDAwMDAwMDB9.s"));
    try std.testing.expectEqual(@as(?i64, 1700000000), jwtExpiry(arena, "h.eyJleHAiOjE3MDAwMDAwMDB9=.s"));
    try std.testing.expectEqual(@as(?i64, null), jwtExpiry(arena, "h.e30.s"));
    try std.testing.expectEqual(@as(?i64, null), jwtExpiry(arena, "opaque"));
    try std.testing.expectEqualStrings("", workflowFileRef("o/r/.github/workflows/ci.yml"));
}
