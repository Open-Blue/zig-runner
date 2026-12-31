//! A Gitea or Forgejo instance's runner protocol (`runner.v1.RunnerService`), over Connect's JSON
//! encoding: each RPC is a POST of the request as protobuf's JSON mapping to
//! `<instance>/api/actions/runner.v1.RunnerService/<Method>`, and a failure is a non-200 answer
//! with `{"code": ..., "message": ...}`. No protobuf codec is needed (#520 §1).
//!
//! Requests go through `github/broker.request`, which has the process's shared HTTP client, the
//! per-request deadline and the retry of a kept-alive connection the instance had closed. Every
//! call after `register` carries the runner's uuid and token as headers.
const std = @import("std");
const broker = @import("../github/broker.zig");
const results = @import("../github/results.zig");
const timefmt = @import("../timefmt.zig");
const json_text = @import("../json_text.zig");
const task_mod = @import("task.zig");

const Allocator = std.mem.Allocator;

pub const Task = task_mod.Task;

pub const Error = error{
    /// The instance does not know this runner (or its registration token): HTTP 401, or Connect's
    /// `unauthenticated` or `permission_denied`. Trying again cannot help; registering might.
    Unauthenticated,
    /// Any other refusal; `Failure` says which.
    Rejected,
    /// An answer that is not what the method answers.
    BadResponse,
} || Allocator.Error;

/// What a refused call said, for the log: the HTTP status, Connect's code and its message (cut
/// short). Never the request, which holds tokens.
pub const Failure = struct {
    status: std.http.Status = .ok,
    code: []const u8 = "",
    message: []const u8 = "",

    /// Whether the call that failed with `e` met an instance that is down, starting or busy: the
    /// same call may pass later. A 5xx with a code of Connect's (`unknown`, `internal`) is not one:
    /// Gitea refuses a registration token it does not know so.
    pub fn outage(f: Failure, e: anyerror) bool {
        if (e != error.Rejected) return results.transientError(e);
        return switch (f.status) {
            .request_timeout, .too_many_requests, .bad_gateway, .service_unavailable, .gateway_timeout => true,
            else => f.status.class() == .server_error and f.code.len == 0,
        };
    }
};

/// Which instance software answers. They share the transport, the headers and the three calls here;
/// Forgejo's `RegisterRequest` and `DeclareRequest` have no `capabilities`, and its `FetchTask`
/// takes a `taskCapacity` (Forgejo 14 and later) and answers up to that many tasks, the first in
/// `task` and the others in `additionalTasks`, as forgejo-runner asks for them
/// (`internal/app/poll/poller.go`).
pub const Flavor = enum { gitea, forgejo };

/// The header a Forgejo fetch's request key goes in (`Client.fetchTask`).
const request_key_header = "x-runner-request-key";

pub const Client = struct {
    flavor: Flavor = .gitea,
    /// The instance's address, without a trailing slash.
    url: []const u8,
    /// The runner's credentials, empty until `register` (or the saved state) gives them.
    uuid: []const u8 = "",
    token: []const u8 = "",
    /// How long one call may take (`http.within`). `FetchTask` is a short poll, so this is the
    /// longest a stop waits for a call in flight.
    deadline: std.Io.Duration = .fromSeconds(10),

    /// POSTs `body` to `method` and returns the answer's body. A refusal fills `failure`. `resend`
    /// is what a call that may have arrived and got no answer does: `Register` creates a runner and
    /// `FetchTask` hands out a task, so neither is sent again (the poller asks again next time);
    /// `Declare` overwrites the runner's labels with the same ones and `UpdateLog` has Gitea trim
    /// the rows it already acknowledged (`routers/api/actions/runner/runner.go`, read 2026-11-14),
    /// so both may be; `UpdateTask` and `UpdateStepSummary` also run the instance's side effects
    /// (statuses, notifications) and nothing there shows them deduplicated: not sent again, the
    /// reporter sends the state again on its next beat.
    pub fn call(
        c: Client,
        arena: Allocator,
        io: std.Io,
        method: []const u8,
        body: []const u8,
        resend: broker.Resend,
        failure: *Failure,
    ) !([]const u8) {
        return c.callWith(arena, io, method, body, resend, &.{}, failure);
    }

    /// `call`, with `extra` headers after the runner's own.
    fn callWith(
        c: Client,
        arena: Allocator,
        io: std.Io,
        method: []const u8,
        body: []const u8,
        resend: broker.Resend,
        extra: []const std.http.Header,
        failure: *Failure,
    ) !([]const u8) {
        const url = try std.fmt.allocPrint(arena, "{s}/api/actions/runner.v1.RunnerService/{s}", .{ c.url, method });
        var headers: std.ArrayList(std.http.Header) = .empty;
        try headers.append(arena, .{ .name = "Connect-Protocol-Version", .value = "1" });
        if (c.uuid.len > 0) try headers.append(arena, .{ .name = "x-runner-uuid", .value = c.uuid });
        if (c.token.len > 0) try headers.append(arena, .{ .name = "x-runner-token", .value = c.token });
        try headers.appendSlice(arena, extra);
        const r = try broker.request(arena, io, .POST, url, body, .{
            .extra_headers = headers.items,
            .deadline = c.deadline,
            .max_body = 16 * 1024 * 1024,
            .resend = resend,
        });
        if (r.status == .ok) return r.body;
        failure.* = refusal(arena, r);
        if (r.status == .unauthorized or std.mem.eql(u8, failure.code, "unauthenticated") or
            std.mem.eql(u8, failure.code, "permission_denied")) return error.Unauthenticated;
        return error.Rejected;
    }

    /// `{"runner": {...}}`, what `Register` and `Declare` answer.
    fn runnerOf(arena: Allocator, text: []const u8) Error!Runner {
        const parsed = std.json.parseFromSliceLeaky(
            struct { runner: ?WireRunner = null },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch return error.BadResponse;
        const w = parsed.runner orelse return error.BadResponse;
        return .{
            .id = w.id.value,
            .uuid = w.uuid,
            .token = w.token,
            .name = w.name,
            .labels = w.labels,
        };
    }

    /// Registers a runner with the instance's registration token. The answer's uuid and token are
    /// the runner's credentials from here on (this `Client` is not changed: the caller keeps
    /// them, in the state file, and sets them).
    pub fn register(
        c: Client,
        arena: Allocator,
        io: std.Io,
        req: RegisterRequest,
        failure: *Failure,
    ) !Runner {
        var q = req;
        if (c.flavor == .forgejo) q.capabilities = &.{};
        const body = try json(arena, q);
        const r = try runnerOf(arena, try c.call(arena, io, "Register", body, .never, failure));
        if (r.uuid.len == 0 or r.token.len == 0) return error.BadResponse;
        return r;
    }

    /// Tells the instance the runner's version, labels and capabilities, as `act_runner` does at
    /// each start: the registration keeps what it was given then, and labels may have changed.
    pub fn declare(
        c: Client,
        arena: Allocator,
        io: std.Io,
        req: DeclareRequest,
        failure: *Failure,
    ) !Runner {
        var q = req;
        if (c.flavor == .forgejo) q.capabilities = &.{};
        const body = try json(arena, q);
        return runnerOf(arena, try c.call(arena, io, "Declare", body, .once_more, failure));
    }

    /// Asks for a task. `tasks_version` is the last the runner saw (0 at first): the instance
    /// answers with the latest, and a task when there is one for this runner. `capacity` is how
    /// many tasks the runner can start now; Forgejo is sent it (`taskCapacity`) and may answer as
    /// many, Gitea is not (its `FetchTaskRequest` has no such field) and answers one at most.
    ///
    /// `request_key` (empty for none) goes to Forgejo alone, as forgejo-runner's
    /// `x-runner-request-key` header (`internal/pkg/client/header.go`): Forgejo 15 and later keep
    /// the tasks a fetch assigned under its key, and a fetch with the same key is answered those
    /// tasks again (`recoverTasks`, `routers/api/actions/runner/runner.go`), so a fetch whose answer
    /// was lost can be made again without losing them. A fetch with a key another fetch is still
    /// using is refused (`internal`, "request key is currently locked"). Forgejo 14 and Gitea know
    /// no such header; Gitea is not sent it.
    pub fn fetchTask(
        c: Client,
        arena: Allocator,
        io: std.Io,
        tasks_version: i64,
        capacity: u32,
        request_key: []const u8,
        failure: *Failure,
    ) !Fetched {
        // An int64 is a string in protobuf's JSON, and a zero is left out.
        var body: std.Io.Writer.Allocating = .init(arena);
        const w = &body.writer;
        try w.writeByte('{');
        if (tasks_version != 0) try w.print("\"tasksVersion\":\"{d}\"", .{tasks_version});
        if (c.flavor == .forgejo and capacity > 0)
            try w.print("{s}\"taskCapacity\":\"{d}\"", .{ if (tasks_version != 0) "," else "", capacity });
        try w.writeByte('}');
        const key = [_]std.http.Header{.{ .name = request_key_header, .value = request_key }};
        const extra: []const std.http.Header = if (c.flavor == .forgejo and request_key.len > 0) &key else &.{};
        const text = try c.callWith(arena, io, "FetchTask", body.written(), .never, extra, failure);
        const parsed = std.json.parseFromSliceLeaky(
            struct {
                task: ?task_mod.Wire = null,
                tasksVersion: task_mod.Int64 = .{},
                additionalTasks: []const std.json.Value = &.{},
            },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch return error.BadResponse;
        var t = if (parsed.task) |tw| (task_mod.fromWire(arena, tw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadTask => return error.BadResponse,
        }) else null;
        // Each further task as its own JSON text, which the poller hands to another of its
        // runners (`parseTask`); each is read here first, so a bad one fails the answer as a bad
        // `task` does. One in `additionalTasks` with no `task` is taken as the first: Forgejo
        // 14.0.0 and 14.0.1 could answer so (forgejo-runner's `fetchTasks` runs them too).
        var more: std.ArrayList([]const u8) = .empty;
        for (parsed.additionalTasks) |v| {
            const one = try std.json.Stringify.valueAlloc(arena, v, .{});
            const read = parseTask(arena, one) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.BadResponse,
            };
            if (t == null) t = read else try more.append(arena, one);
        }
        return .{
            .task = t,
            .tasks_version = parsed.tasksVersion.value,
            .additional = more.items,
        };
    }

    /// Asks Forgejo (15 and later) for the one job `handle` names (`FetchSingleTask`), as
    /// forgejo-runner's `job --handle` does (`internal/app/poll/single.go`): null when it is gone,
    /// taken by another runner, or not one this runner may run. No `tasksVersion` is sent: Forgejo
    /// picks only for a version other than its latest (`routers/api/actions/runner/runner.go`), and
    /// the job was just seen waiting. `request_key` is the fetch's (`fetchTask`), so an answer lost
    /// on its way is answered again.
    pub fn fetchSingleTask(
        c: Client,
        arena: Allocator,
        io: std.Io,
        handle: []const u8,
        request_key: []const u8,
        failure: *Failure,
    ) !?Task {
        var body: std.Io.Writer.Allocating = .init(arena);
        try body.writer.writeAll("{\"handle\":");
        try std.json.Stringify.value(handle, .{}, &body.writer);
        try body.writer.writeByte('}');
        const key = [_]std.http.Header{.{ .name = request_key_header, .value = request_key }};
        const extra: []const std.http.Header = if (request_key.len > 0) &key else &.{};
        const text = try c.callWith(arena, io, "FetchSingleTask", body.written(), .never, extra, failure);
        const parsed = std.json.parseFromSliceLeaky(
            struct { task: ?task_mod.Wire = null },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch return error.BadResponse;
        const tw = parsed.task orelse return null;
        return task_mod.fromWire(arena, tw) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadTask => error.BadResponse,
        };
    }

    /// GET `<instance>/api/v1/<path>` with `token`, Forgejo's REST API (the runner's own token is
    /// not one it takes): the answer's body, or a refusal in `failure`.
    pub fn rest(
        c: Client,
        arena: Allocator,
        io: std.Io,
        path: []const u8,
        token: []const u8,
        failure: *Failure,
    ) ![]const u8 {
        const url = try std.fmt.allocPrint(arena, "{s}/api/v1/{s}", .{ c.url, path });
        const r = try broker.request(arena, io, .GET, url, null, .{
            .token = token,
            .deadline = c.deadline,
            .max_body = 4 * 1024 * 1024,
            .resend = .once_more,
        });
        if (r.status == .ok) return r.body;
        failure.* = refusal(arena, r);
        if (r.status == .unauthorized or r.status == .forbidden) return error.Unauthenticated;
        return error.Rejected;
    }

    /// Reports the task's state (`UpdateTask`): its steps, and once it has one its result, and the
    /// outputs the instance has not accepted yet. The answer's result is the instance's own: a
    /// result the runner did not send means the instance has ended the task (a cancel).
    pub fn updateTask(
        c: Client,
        arena: Allocator,
        io: std.Io,
        report: TaskReport,
        failure: *Failure,
    ) !Updated {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.writeAll("{\"state\":");
        try c.writeState(w, report.state);
        if (report.outputs.len > 0) {
            try w.writeAll(",\"outputs\":{");
            for (report.outputs, 0..) |o, i| {
                if (i > 0) try w.writeByte(',');
                try json_text.write(w, o.name);
                try w.writeByte(':');
                try json_text.write(w, o.value);
            }
            try w.writeByte('}');
        }
        try w.writeByte('}');
        const text = try c.call(arena, io, "UpdateTask", out.written(), .never, failure);
        const parsed = std.json.parseFromSliceLeaky(
            struct {
                state: ?struct { result: ?Result = null } = null,
                sentOutputs: []const []const u8 = &.{},
            },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch return error.BadResponse;
        return .{
            .result = if (parsed.state) |st| st.result orelse .unspecified else .unspecified,
            .sent_outputs = parsed.sentOutputs,
        };
    }

    /// Sends log rows that start at `index` (`UpdateLog`) and returns the index the instance
    /// acknowledges: all of them when it is `index + rows.len`, and what to send again otherwise.
    pub fn updateLog(
        c: Client,
        arena: Allocator,
        io: std.Io,
        task_id: i64,
        index: i64,
        rows: []const Row,
        no_more: bool,
        failure: *Failure,
    ) !i64 {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.print("{{\"taskId\":\"{d}\"", .{task_id});
        if (index != 0) try w.print(",\"index\":\"{d}\"", .{index});
        if (rows.len > 0) {
            try w.writeAll(",\"rows\":[");
            for (rows, 0..) |r, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("{{\"time\":\"{s}\",\"content\":", .{try timefmt.isoTime(arena, @max(r.time_ms, 0))});
                try json_text.write(w, r.content);
                try w.writeByte('}');
            }
            try w.writeByte(']');
        }
        if (no_more) try w.writeAll(",\"noMore\":true");
        try w.writeByte('}');
        const text = try c.call(arena, io, "UpdateLog", out.written(), .once_more, failure);
        const parsed = std.json.parseFromSliceLeaky(
            struct { ackIndex: task_mod.Int64 = .{} },
            arena,
            text,
            .{ .ignore_unknown_fields = true },
        ) catch return error.BadResponse;
        return parsed.ackIndex.value;
    }

    /// Forgejo only: the markdown of each step's `GITHUB_STEP_SUMMARY` (`UpdateStepSummary`), the
    /// whole current content of each step that changed. Gitea has no such call.
    pub fn updateStepSummary(
        c: Client,
        arena: Allocator,
        io: std.Io,
        task_id: i64,
        summaries: []const Summary,
        failure: *Failure,
    ) !void {
        var out: std.Io.Writer.Allocating = .init(arena);
        const w = &out.writer;
        try w.print("{{\"taskId\":\"{d}\",\"summaries\":[", .{task_id});
        for (summaries, 0..) |sm, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{{\"stepNumber\":\"{d}\",\"content\":", .{sm.step});
            try json_text.write(w, sm.content);
            try w.writeByte('}');
        }
        try w.writeAll("]}");
        _ = try c.call(arena, io, "UpdateStepSummary", out.written(), .never, failure);
    }

    /// `TaskState` as protobuf's JSON. Forgejo has no `reportedSteps`, and a field its message does
    /// not know would be refused, so none is sent to it.
    fn writeState(c: Client, w: *std.Io.Writer, st: TaskState) !void {
        try w.print("{{\"id\":\"{d}\"", .{st.id});
        if (st.result != .unspecified) try w.print(",\"result\":\"{s}\"", .{st.result.wire()});
        try writeTime(w, "startedAt", st.started_ms);
        try writeTime(w, "stoppedAt", st.stopped_ms);
        try w.writeAll(",\"steps\":[");
        for (st.steps, 0..) |step, i| {
            if (i > 0) try w.writeByte(',');
            try writeStep(w, step, false);
        }
        try w.writeByte(']');
        if (c.flavor == .gitea and st.reported_steps.len > 0) {
            try w.writeAll(",\"reportedSteps\":[");
            for (st.reported_steps, 0..) |step, i| {
                if (i > 0) try w.writeByte(',');
                try writeStep(w, step, true);
            }
            try w.writeByte(']');
        }
        try w.writeByte('}');
    }
};

/// A result as the instance names it (`Result` in `messages.proto`).
pub const Result = enum {
    unspecified,
    success,
    failure,
    cancelled,
    skipped,

    fn wire(r: Result) []const u8 {
        return switch (r) {
            .unspecified => "RESULT_UNSPECIFIED",
            .success => "RESULT_SUCCESS",
            .failure => "RESULT_FAILURE",
            .cancelled => "RESULT_CANCELLED",
            .skipped => "RESULT_SKIPPED",
        };
    }

    /// The name, or protobuf's number for it, which Connect's JSON may use instead.
    pub fn jsonParse(a: Allocator, source: anytype, options: std.json.ParseOptions) !Result {
        const v = try std.json.innerParse(std.json.Value, a, source, options);
        const n: i64 = switch (v) {
            .integer => |i| i,
            .string => |t| {
                for (std.enums.values(Result)) |r| if (std.mem.eql(u8, t, r.wire())) return r;
                return error.InvalidEnumTag;
            },
            else => return error.UnexpectedToken,
        };
        return std.enums.fromInt(Result, n) orelse error.InvalidEnumTag;
    }
};

/// What a reported step is, in Gitea's `reportedSteps` (`StepStage`).
pub const Stage = enum(u8) {
    unspecified,
    setup,
    init_containers,
    pre,
    main,
    post,
    stop_containers,
    cleanup,

    fn wire(s: Stage) []const u8 {
        return switch (s) {
            .unspecified => "STEP_STAGE_UNSPECIFIED",
            .setup => "STEP_STAGE_SETUP",
            .init_containers => "STEP_STAGE_INIT_CONTAINERS",
            .pre => "STEP_STAGE_PRE",
            .main => "STEP_STAGE_MAIN",
            .post => "STEP_STAGE_POST",
            .stop_containers => "STEP_STAGE_STOP_CONTAINERS",
            .cleanup => "STEP_STAGE_CLEANUP",
        };
    }
};

/// `StepState`. Times are milliseconds since the epoch, 0 for not yet. `name`, `stage` and `number`
/// are for `reported_steps` only.
pub const StepState = struct {
    id: i64,
    result: Result = .unspecified,
    started_ms: i64 = 0,
    stopped_ms: i64 = 0,
    log_index: i64 = 0,
    log_length: i64 = 0,
    name: []const u8 = "",
    stage: Stage = .unspecified,
    number: i64 = 0,
};

/// `TaskState`: `steps` are the workflow file's, by index (both instances), `reported_steps` the
/// steps as the runner ran them, in display order (Gitea only).
const TaskState = struct {
    id: i64,
    result: Result = .unspecified,
    started_ms: i64 = 0,
    stopped_ms: i64 = 0,
    steps: []const StepState = &.{},
    reported_steps: []const StepState = &.{},
};

pub const TaskReport = struct {
    state: TaskState,
    /// Outputs not yet accepted (the instance's `sentOutputs` says which were).
    outputs: []const task_mod.Pair = &.{},
};

/// What `updateTask` is answered.
const Updated = struct {
    /// Not `unspecified` when the instance has ended the task itself, a cancel.
    result: Result,
    sent_outputs: []const []const u8,
};

/// A log line on its way to the instance (`LogRow`).
pub const Row = struct { time_ms: i64, content: []const u8 };

pub const Summary = struct { step: i64, content: []const u8 };

fn writeTime(w: *std.Io.Writer, comptime name: []const u8, ms: i64) !void {
    if (ms <= 0) return;
    var buf: [40]u8 = undefined;
    // Milliseconds, as `isoTime` writes them: the log blobs' seven digits are GitHub's.
    const iso = timefmt.isoTime7Buf(&buf, ms);
    if (iso.len < 5) return;
    try w.print(",\"" ++ name ++ "\":\"{s}Z\"", .{iso[0 .. iso.len - 5]});
}

fn writeStep(w: *std.Io.Writer, st: StepState, reported: bool) !void {
    try w.print("{{\"id\":\"{d}\"", .{st.id});
    if (st.result != .unspecified) try w.print(",\"result\":\"{s}\"", .{st.result.wire()});
    try writeTime(w, "startedAt", st.started_ms);
    try writeTime(w, "stoppedAt", st.stopped_ms);
    if (st.log_index != 0) try w.print(",\"logIndex\":\"{d}\"", .{st.log_index});
    if (st.log_length != 0) try w.print(",\"logLength\":\"{d}\"", .{st.log_length});
    if (reported) {
        if (st.name.len > 0) {
            try w.writeAll(",\"name\":");
            try json_text.write(w, st.name);
        }
        if (st.stage != .unspecified) try w.print(",\"stage\":\"{s}\"", .{st.stage.wire()});
        if (st.number != 0) try w.print(",\"number\":\"{d}\"", .{st.number});
    }
    try w.writeByte('}');
}

const RegisterRequest = struct {
    name: []const u8,
    token: []const u8,
    version: []const u8,
    labels: []const []const u8,
    ephemeral: bool = false,
    capabilities: []const []const u8 = &.{},
};

const DeclareRequest = struct {
    version: []const u8,
    labels: []const []const u8,
    capabilities: []const []const u8 = &.{},
};

/// `Runner` in `messages.proto`, the fields the runner uses.
pub const Runner = struct {
    id: i64,
    uuid: []const u8,
    token: []const u8,
    name: []const u8,
    labels: []const []const u8,
};

const WireRunner = struct {
    id: task_mod.Int64 = .{},
    uuid: []const u8 = "",
    token: []const u8 = "",
    name: []const u8 = "",
    labels: []const []const u8 = &.{},
};

/// What `fetchTask` got: a task or none, and the instance's latest tasks version.
pub const Fetched = struct {
    task: ?Task,
    tasks_version: i64,
    /// Forgejo's `additionalTasks`, the tasks besides `task`, each as its JSON text
    /// (`parseTask` reads one): empty unless more than one was asked for.
    additional: []const []const u8 = &.{},
};

/// A task as `Fetched.additional` holds it, read into `arena`.
pub fn parseTask(arena: Allocator, text: []const u8) (task_mod.Error || error{BadResponse})!Task {
    const w = std.json.parseFromSliceLeaky(task_mod.Wire, arena, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadResponse,
    };
    return task_mod.fromWire(arena, w);
}

/// `value` as JSON with protobuf's habit of leaving out what is empty or false.
fn json(arena: Allocator, value: anytype) error{ WriteFailed, OutOfMemory }![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const T = @TypeOf(value);
    try out.writer.writeByte('{');
    var first = true;
    inline for (@typeInfo(T).@"struct".field_names, @typeInfo(T).@"struct".field_types) |name, FT| {
        const v = @field(value, name);
        const empty = switch (@typeInfo(FT)) {
            .bool => !v,
            .pointer => v.len == 0,
            else => false,
        };
        if (!empty) {
            if (!first) try out.writer.writeByte(',');
            first = false;
            try std.json.Stringify.value(@as([]const u8, name), .{}, &out.writer);
            try out.writer.writeByte(':');
            try std.json.Stringify.value(v, .{}, &out.writer);
        }
    }
    try out.writer.writeByte('}');
    return out.written();
}

/// Connect's error body, or what there is of the answer when it is none.
fn refusal(arena: Allocator, r: broker.Response) Failure {
    const Wire = struct { code: []const u8 = "", message: []const u8 = "" };
    const w = std.json.parseFromSliceLeaky(Wire, arena, r.body, .{ .ignore_unknown_fields = true }) catch
        return .{ .status = r.status, .message = r.body[0..@min(r.body.len, 200)] };
    return .{ .status = r.status, .code = w.code, .message = w.message[0..@min(w.message.len, 200)] };
}

const testserver = @import("../testing/gitea_testserver.zig");

fn testClient(s: *const testserver.Server, buf: []u8) Client {
    return .{ .url = s.url(buf), .deadline = .fromSeconds(5) };
}

const registered =
    \\{"runner":{"id":"7","uuid":"uuid-7","token":"runner-token-7","name":"zig-ab","status":"RUNNER_STATUS_OFFLINE","labels":["linux","zig"]}}
;

test "Register sends the instance's token as JSON and returns the runner's credentials" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("Register", "200 OK", registered);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var failure: Failure = .{};
    const r = try testClient(&s, &buf).register(arena, std.testing.io, .{
        .name = "zig-ab",
        .token = "registration-secret",
        .version = "0.1.0",
        .labels = &.{ "linux", "zig" },
    }, &failure);
    try std.testing.expectEqual(@as(i64, 7), r.id);
    try std.testing.expectEqualStrings("uuid-7", r.uuid);
    try std.testing.expectEqualStrings("runner-token-7", r.token);
    try std.testing.expectEqual(@as(usize, 2), r.labels.len);

    const seen = s.nth("Register", 0);
    try std.testing.expectEqualStrings("application/json", seen.content_type);
    try std.testing.expectEqualStrings("1", seen.connect_version);
    // Nothing identifies the runner before it has registered.
    try std.testing.expectEqualStrings("", seen.uuid);
    try std.testing.expectEqualStrings("", seen.token);
    try std.testing.expectEqualStrings(
        "{\"name\":\"zig-ab\",\"token\":\"registration-secret\",\"version\":\"0.1.0\",\"labels\":[\"linux\",\"zig\"]}",
        seen.body,
    );
}

test "Declare and FetchTask carry the runner's uuid and token" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("Declare", "200 OK", registered);
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"4\"}");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var c = testClient(&s, &buf);
    c.uuid = "uuid-7";
    c.token = "runner-token-7";
    var failure: Failure = .{};
    const io = std.testing.io;
    _ = try c.declare(arena, io, .{ .version = "0.1.0", .labels = &.{"zig"}, .capabilities = &.{"cancelling"} }, &failure);
    const f = try c.fetchTask(arena, io, 3, 1, "", &failure);
    try std.testing.expectEqual(@as(?Task, null), f.task);
    try std.testing.expectEqual(@as(i64, 4), f.tasks_version);

    for ([_][]const u8{ "Declare", "FetchTask" }) |m| {
        const seen = s.nth(m, 0);
        try std.testing.expectEqualStrings("uuid-7", seen.uuid);
        try std.testing.expectEqualStrings("runner-token-7", seen.token);
    }
    try std.testing.expectEqualStrings(
        "{\"version\":\"0.1.0\",\"labels\":[\"zig\"],\"capabilities\":[\"cancelling\"]}",
        s.nth("Declare", 0).body,
    );
    // The version is an int64, so a string; zero is left out.
    try std.testing.expectEqualStrings("{\"tasksVersion\":\"3\"}", s.nth("FetchTask", 0).body);
}

test "FetchTask with a task answers it typed, and sends no version the first time" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("FetchTask", "200 OK", @embedFile("testdata/fetch-task.json"));
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var failure: Failure = .{};
    const f = try testClient(&s, &buf).fetchTask(arena, std.testing.io, 0, 1, "", &failure);
    try std.testing.expectEqual(@as(i64, 1), f.task.?.id);
    try std.testing.expectEqual(@as(i64, 1), f.tasks_version);
    try std.testing.expectEqualStrings("{}", s.nth("FetchTask", 0).body);
}

test "a 401 and Connect's unauthenticated are the instance not knowing the runner" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("FetchTask", "401 Unauthorized", "{\"code\":\"unauthenticated\",\"message\":\"unregistered runner\"}");
    try s.reply("FetchTask", "401 Unauthorized", "not json");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    const c = testClient(&s, &buf);
    var failure: Failure = .{};
    try std.testing.expectError(error.Unauthenticated, c.fetchTask(arena, std.testing.io, 0, 1, "", &failure));
    try std.testing.expectEqual(std.http.Status.unauthorized, failure.status);
    try std.testing.expectEqualStrings("unauthenticated", failure.code);
    try std.testing.expectEqualStrings("unregistered runner", failure.message);
    // A refusal that is not Connect's still says what it was.
    try std.testing.expectError(error.Unauthenticated, c.fetchTask(arena, std.testing.io, 0, 1, "", &failure));
    try std.testing.expectEqualStrings("not json", failure.message);
}

test "other refusals are Rejected, with Connect's code and message" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("Register", "400 Bad Request", "{\"code\":\"invalid_argument\",\"message\":\"runner registration token is invalid\"}");
    // No FetchTask queued: an instance without Actions answers 404 for it.
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    const c = testClient(&s, &buf);
    var failure: Failure = .{};
    try std.testing.expectError(error.Rejected, c.register(arena, std.testing.io, .{
        .name = "n",
        .token = "t",
        .version = "v",
        .labels = &.{},
    }, &failure));
    try std.testing.expectEqualStrings("invalid_argument", failure.code);
    try std.testing.expectEqualStrings("runner registration token is invalid", failure.message);
    try std.testing.expectError(error.Rejected, c.fetchTask(arena, std.testing.io, 0, 1, "", &failure));
    try std.testing.expectEqual(std.http.Status.not_found, failure.status);
    try std.testing.expectEqualStrings("unimplemented", failure.code);
}

test "an answer that is not the method's is a BadResponse, not a crash" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\"}}"); // no credentials
    try s.reply("Declare", "200 OK", "<html>proxy</html>");
    try s.reply("FetchTask", "200 OK", "{\"task\":{\"id\":\"5\",\"workflowPayload\":\"***\"}}");
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":[1]}");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    const c = testClient(&s, &buf);
    const io = std.testing.io;
    var failure: Failure = .{};
    try std.testing.expectError(error.BadResponse, c.register(arena, io, .{ .name = "n", .token = "t", .version = "v", .labels = &.{} }, &failure));
    try std.testing.expectError(error.BadResponse, c.declare(arena, io, .{ .version = "v", .labels = &.{} }, &failure));
    try std.testing.expectError(error.BadResponse, c.fetchTask(arena, io, 0, 1, "", &failure));
    try std.testing.expectError(error.BadResponse, c.fetchTask(arena, io, 0, 1, "", &failure));
}

test "a call that is never answered times out instead of hanging" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.replySilence("FetchTask");
    try s.replySilence("FetchTask");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var c = testClient(&s, &buf);
    c.deadline = .fromMilliseconds(200);
    var failure: Failure = .{};
    try std.testing.expectError(error.Timeout, c.fetchTask(arena, std.testing.io, 0, 1, "", &failure));
}

test "Forgejo is sent no capabilities and its task capacity, and answers several tasks" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("Register", "200 OK", registered);
    try s.reply("Declare", "200 OK", registered);
    try s.reply("FetchTask", "200 OK", @embedFile("testdata/fetch-task-forgejo.json"));
    try s.reply("FetchTask", "200 OK", "{\"task\":{\"id\":\"2\",\"workflowPayload\":\"am9iczoge30K\"},\"additionalTasks\":[{\"id\":\"3\",\"workflowPayload\":\"am9iczoge30K\",\"secrets\":{\"S\":\"v\"}},{\"id\":\"4\",\"workflowPayload\":\"am9iczoge30K\"}],\"tasksVersion\":\"9\"}");
    // Forgejo 14.0.0 and 14.0.1 could answer the tasks in `additionalTasks` alone.
    try s.reply("FetchTask", "200 OK", "{\"additionalTasks\":[{\"id\":\"5\",\"workflowPayload\":\"am9iczoge30K\"},{\"id\":\"6\",\"workflowPayload\":\"am9iczoge30K\"}]}");
    // A further task that is no task fails the answer, as a bad first one does.
    try s.reply("FetchTask", "200 OK", "{\"task\":{\"id\":\"7\",\"workflowPayload\":\"am9iczoge30K\"},\"additionalTasks\":[{\"id\":\"8\"}]}");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    var c = testClient(&s, &buf);
    c.flavor = .forgejo;
    const io = std.testing.io;
    var failure: Failure = .{};
    _ = try c.register(arena, io, .{ .name = "n", .token = "t", .version = "v", .labels = &.{"zig"}, .capabilities = &.{"cancelling"} }, &failure);
    _ = try c.declare(arena, io, .{ .version = "v", .labels = &.{"zig"}, .capabilities = &.{"cancelling"} }, &failure);
    try std.testing.expect(std.mem.indexOf(u8, s.nth("Register", 0).body, "capabilities") == null);
    try std.testing.expect(std.mem.indexOf(u8, s.nth("Declare", 0).body, "capabilities") == null);

    const f = try c.fetchTask(arena, io, 0, 1, "", &failure);
    try std.testing.expect(f.task != null);
    try std.testing.expectEqual(@as(usize, 0), f.additional.len);
    // The payload is Forgejo's: 4-space indents and "on".
    try std.testing.expect(std.mem.indexOf(u8, f.task.?.workflow, "jobs:") != null);
    try std.testing.expect(f.task.?.context.object.get("job_name") != null);
    try std.testing.expect(f.task.?.context.object.get("workflow_sha") == null);
    // The capacity is an int64, so a string, as forgejo-runner sends it.
    try std.testing.expectEqualStrings("{\"taskCapacity\":\"1\"}", s.nth("FetchTask", 0).body);

    try std.testing.expectEqualStrings("", s.nth("FetchTask", 0).request_key);
    // A request key goes in its header (forgejo-runner's), not the body.
    const g = try c.fetchTask(arena, io, 4, 3, "5f0c2a54-6d0e-4b8e-9f6e-0a7c9d1b2e3f", &failure);
    try std.testing.expectEqualStrings("5f0c2a54-6d0e-4b8e-9f6e-0a7c9d1b2e3f", s.nth("FetchTask", 1).request_key);
    try std.testing.expectEqualStrings("{\"tasksVersion\":\"4\",\"taskCapacity\":\"3\"}", s.nth("FetchTask", 1).body);
    try std.testing.expectEqual(@as(i64, 2), g.task.?.id);
    try std.testing.expectEqual(@as(i64, 9), g.tasks_version);
    try std.testing.expectEqual(@as(usize, 2), g.additional.len);
    var other: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer other.deinit();
    const third = try parseTask(other.allocator(), g.additional[0]);
    try std.testing.expectEqual(@as(i64, 3), third.id);
    try std.testing.expectEqualStrings("v", third.secrets[0].value);
    try std.testing.expectEqual(@as(i64, 4), (try parseTask(other.allocator(), g.additional[1])).id);

    const h = try c.fetchTask(arena, io, 0, 2, "", &failure);
    try std.testing.expectEqual(@as(i64, 5), h.task.?.id);
    try std.testing.expectEqual(@as(usize, 1), h.additional.len);
    try std.testing.expectError(error.BadResponse, c.fetchTask(arena, io, 0, 2, "", &failure));
}

test "Gitea is not sent a task capacity or a request key" {
    var s: testserver.Server = undefined;
    try s.start();
    defer s.stop();
    try s.reply("FetchTask", "200 OK", "{\"tasksVersion\":\"4\"}");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var buf: [64]u8 = undefined;
    var failure: Failure = .{};
    _ = try testClient(&s, &buf).fetchTask(arena_state.allocator(), std.testing.io, 0, 3, "5f0c2a54-6d0e-4b8e-9f6e-0a7c9d1b2e3f", &failure);
    try std.testing.expectEqualStrings("{}", s.nth("FetchTask", 0).body);
    try std.testing.expectEqualStrings("", s.nth("FetchTask", 0).request_key);
}
