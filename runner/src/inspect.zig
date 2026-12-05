//! `--inspect`: probe the live JIT/OAuth flow without exposing secrets.
//! Prints the shape of every decoded config file (key names, types, lengths). Only `.runner`,
//! which holds URLs and ids, has its values printed. Always deletes the runner it registered.
const std = @import("std");
const Config = @import("config.zig").Config;
const jitconfig = @import("github/jitconfig.zig");
const auth = @import("github/auth.zig");
const broker = @import("github/broker.zig");
const runservice = @import("github/runservice.zig");
const request_log = @import("github/request_log.zig");
const timefmt = @import("timefmt.zig");
const jobmsg = @import("job.zig");

const Allocator = std.mem.Allocator;

pub fn run(
    arena: Allocator,
    io: std.Io,
    cfg: *const Config,
    name: []const u8,
    out: *std.Io.Writer,
) !u8 {
    const jit = (try registerAndShow(arena, io, cfg, name, out)) orelse return 2;
    defer cleanup(arena, io, cfg, jit.runner_id, out);
    const token = (try exchangeToken(arena, io, jit, out)) orelse return 2;

    const settings = try broker.parseSettings(arena, jit.files);
    const base = try std.fmt.allocPrint(
        arena,
        "{s}{s}",
        .{ settings.broker_url, if (std.mem.endsWith(u8, settings.broker_url, "/")) "" else "/" },
    );
    const sid = (try openSession(arena, io, settings, base, token, out)) orelse return 0;
    try pollForMessage(arena, io, out, base, sid, token);
    const q = try std.fmt.allocPrint(arena, "{s}session?sessionId={s}", .{ base, sid });
    const d = try broker.call(arena, io, .DELETE, q, token, null, .once_more);
    try out.print("DELETE session -> HTTP {d}\n", .{@backingInt(d.status)});
    return 0;
}

/// Registers a runner with a JIT config and shows the shape of each file it came with (values only
/// for `.runner`, which holds no credentials). Null, after saying why, when registration failed.
fn registerAndShow(
    arena: Allocator,
    io: std.Io,
    cfg: *const Config,
    name: []const u8,
    out: *std.Io.Writer,
) !?jitconfig.Jit {
    var status: std.http.Status = .ok;
    var message: []const u8 = "";
    const jit = jitconfig.generate(arena, io, cfg, name, &status, &message) catch |e| {
        try out.print(
            "generate-jitconfig failed: {s} (HTTP {d})\n",
            .{ @errorName(e), @backingInt(status) },
        );
        return null;
    };
    try out.print(
        "registered runner '{s}' id={d}, {d} files\n",
        .{ jit.runner_name, jit.runner_id, jit.files.len },
    );
    for (jit.files) |f| {
        try out.print("\n== {s} ({d} bytes)\n", .{ f.name, f.content.len });
        const show_values = std.mem.eql(u8, f.name, ".runner");
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, f.content, .{}) catch {
            try out.writeAll("  (not JSON)\n");
            continue;
        };
        try shape(out, parsed, 1, show_values);
    }
    return jit;
}

/// The credentials from the JIT files, a JWT from them, and the OAuth access token it buys. Null,
/// after saying why, when any of that failed.
fn exchangeToken(
    arena: Allocator,
    io: std.Io,
    jit: jitconfig.Jit,
    out: *std.Io.Writer,
) !?[]const u8 {
    const creds = auth.parseCredentials(arena, jit.files) catch |e| {
        try out.print("\nparseCredentials failed: {s}\n", .{@errorName(e)});
        return null;
    };
    var jti: [8]u8 = undefined;
    io.random(&jti);
    const jti_hex = try std.fmt.allocPrint(arena, "{x}", .{jti});
    const now = std.Io.Clock.real.now(io).toSeconds();
    const jwt = try auth.buildJwt(arena, creds, now, jti_hex);
    var status: std.http.Status = .ok;
    const token = auth.fetchAccessToken(arena, io, creds, jwt, &status) catch |e| {
        try out.print(
            "\nOAuth token exchange failed: {s} (HTTP {d})\n",
            .{ @errorName(e), @backingInt(status) },
        );
        return null;
    };
    try out.print(
        "\nOAuth token exchange: HTTP {d}, access_token {d} chars\n",
        .{ @backingInt(status), token.len },
    );
    return token;
}

/// POSTs a broker session and shows its shape (a session response can carry an encryption key, so
/// shape only). The session id when GitHub gave one; null when it did not, with the error body
/// shown (error bodies are small and carry no credentials).
fn openSession(
    arena: Allocator,
    io: std.Io,
    settings: broker.Settings,
    base: []const u8,
    token: []const u8,
    out: *std.Io.Writer,
) !?[]const u8 {
    const body = try broker.sessionBody(arena, settings, "zig-inspect");
    const url = try std.fmt.allocPrint(arena, "{s}session", .{base});
    try out.print("\nPOST session ... (body {d} bytes)\n", .{body.len});
    try out.flush();
    const resp = try broker.call(arena, io, .POST, url, token, body, .never);
    try out.print("\nPOST session -> HTTP {d}\n", .{@backingInt(resp.status)});
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, resp.body, .{}) catch null;
    if (resp.status.class() != .success) {
        try out.print("  body: {s}\n", .{resp.body[0..@min(resp.body.len, 600)]});
        return null;
    }
    if (parsed) |v| try shape(
        out,
        v,
        1,
        false,
    ) else try out.print("  (non-JSON, {d} bytes)\n", .{resp.body.len});
    const v = parsed orelse return null;
    if (v != .object) return null;
    const sid = v.object.get("sessionId") orelse return null;
    return if (sid == .string) sid.string else null;
}

/// Long-polls for a message, up to ~5 minutes, and shows the first one that arrives (message
/// bodies can hold tokens: shape only). Stops on an error, a non-JSON body, or the first message.
fn pollForMessage(
    arena: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    base: []const u8,
    sid: []const u8,
    token: []const u8,
) !void {
    var polls: usize = 0;
    while (polls < 6) : (polls += 1) {
        try out.print("GET message (poll {d}, long-poll ~50s) ...\n", .{polls + 1});
        try out.flush();
        // A long poll: given longer than a request's usual deadline, as the runner's are.
        const m = try broker.request(
            arena,
            io,
            .GET,
            try broker.messageUrl(arena, base, sid, "Online"),
            null,
            .{ .token = token, .deadline = .fromSeconds(90), .resend = .once_more },
        );
        try out.print(
            "GET message -> HTTP {d}, {d} body bytes\n",
            .{ @backingInt(m.status), m.body.len },
        );
        if (m.status.class() != .success) {
            try out.print("  error body: {s}\n", .{m.body[0..@min(m.body.len, 400)]});
            return;
        }
        if (m.body.len == 0) continue;
        const mv = std.json.parseFromSliceLeaky(std.json.Value, arena, m.body, .{}) catch {
            try out.writeAll("  (non-JSON body)\n");
            return;
        };
        try showMessage(arena, io, out, token, mv);
        return;
    }
}

/// A broker message's shape, and for a v2 job request — which nests another JSON document in
/// `body` — that document's shape, its run service host, and a probe of that service.
fn showMessage(
    arena: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    token: []const u8,
    mv: std.json.Value,
) !void {
    try shape(out, mv, 1, false);
    if (mv == .object) if (mv.object.get("body")) |bv| if (bv == .string) {
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, bv.string, .{}) catch
            null) |inner|
        {
            try out.writeAll("  body (parsed):\n");
            try shape(out, inner, 2, false);
            if (inner == .object) if (inner.object.get("run_service_url")) |u| if (u == .string)
                try out.print("  run_service_url host: {f}\n", .{hostOnly(u.string)});
            try probeRunService(arena, io, out, token, bv.string);
        } else try out.writeAll("  body is not JSON\n");
    };
    if (mv == .object) for ([_][]const u8{
        "messageType",
        "MessageType",
    }) |k| if (mv.object.get(k)) |t| if (t == .string)
        try out.print("  message type: {s}\n", .{t.string});
}

fn cleanup(
    arena: Allocator,
    io: std.Io,
    cfg: *const Config,
    runner_id: u64,
    out: *std.Io.Writer,
) void {
    const st = jitconfig.deleteRunner(arena, io, cfg, runner_id) catch |e| {
        out.print(
            "!! cleanup failed: {s}; delete runner id {d} manually\n",
            .{ @errorName(e), runner_id },
        ) catch {};
        return;
    };
    out.print("cleanup: DELETE runner {d} -> HTTP {d}\n", .{ runner_id, @backingInt(st) }) catch {};
}

fn shape(w: *std.Io.Writer, v: std.json.Value, depth: usize, show: bool) !void {
    switch (v) {
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |e| {
                try w.splatByteAll(0x20, depth * 2);
                try w.print("{s}: ", .{e.key_ptr.*});
                switch (e.value_ptr.*) {
                    .object, .array => {
                        try w.print("{s}\n", .{@tagName(e.value_ptr.*)});
                        try shape(w, e.value_ptr.*, depth + 1, show);
                    },
                    else => try scalar(w, e.value_ptr.*, show),
                }
            }
        },
        .array => |a| {
            try w.splatByteAll(0x20, depth * 2);
            try w.print("[{d} items]\n", .{a.items.len});
            if (a.items.len > 0 and (a.items[0] == .object or a.items[0] == .array))
                try shape(w, a.items[0], depth + 1, show);
        },
        else => {},
    }
}

fn scalar(w: *std.Io.Writer, v: std.json.Value, show: bool) !void {
    switch (v) {
        .string => |s| if (show) try w.print(
            "\"{f}\"\n",
            .{hostOnly(s)},
        ) else try w.print("string({d})\n", .{s.len}),
        .integer => |i| if (show) try w.print("{d}\n", .{i}) else try w.writeAll("integer\n"),
        .bool => |b| if (show) try w.print("{}\n", .{b}) else try w.writeAll("bool\n"),
        .null => try w.writeAll("null\n"),
        else => try w.print("{s}\n", .{@tagName(v)}),
    }
}

/// A URL's scheme and host only, with `{f}`: URLs carry per-runner tokens in the path, the query or
/// the user info. The scheme is only one at the very start (`request_log.schemeEnd`), so a `://` in a
/// query is not taken for one, and a `\` ends the host as a `/` does (WHATWG parsers read it so). A
/// value with no scheme that still looks like a URL (`@`, `:/` or `\` in it: `u:tok@h/p`, `//u:tok@h`,
/// a space before the scheme, a leading `//`) is not shown at all; any other value is shown up to a
/// query or fragment.
const HostOnly = struct {
    s: []const u8,

    pub fn format(h: HostOnly, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const s = h.s;
        const start = request_log.schemeEnd(s);
        if (start == 0) {
            const plain = s[0 .. std.mem.indexOfAny(u8, s, "?#") orelse s.len];
            const url_like = std.mem.indexOfAny(u8, plain, "@\\") != null or
                std.mem.indexOf(u8, plain, ":/") != null or std.mem.startsWith(u8, plain, "//");
            return w.writeAll(if (url_like) "(not shown)" else plain);
        }
        const end = std.mem.indexOfAnyPos(u8, s, start, "/?#\\") orelse s.len;
        const authority = s[start..end];
        const host = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
        try w.writeAll(s[0..start]);
        // An `@` after the host means user info whose `@` came after a `/`, `?`, `#` or `\`
        // (`https://tok/en@h`, `https://u:SE?CRET@h`): what looked like the host is part of it.
        // Only a host that is a name or `[...]`, with a numeric port or none, is shown.
        const shown = std.mem.indexOfScalarPos(u8, s, end, '@') == null and plainHost(host);
        try w.writeAll(if (shown) host else "(not shown)");
    }
};

/// A host name, IPv4 address or bracketed IPv6 literal, then `:port` of digits or nothing.
fn plainHost(host: []const u8) bool {
    var name = host;
    if (std.mem.startsWith(u8, host, "[")) {
        const close = std.mem.indexOfScalar(u8, host, ']') orelse return false;
        const rest = host[close + 1 ..];
        if (rest.len == 0) return true;
        return rest[0] == ':' and allDigits(rest[1..]);
    }
    if (std.mem.lastIndexOfScalar(u8, host, ':')) |c| {
        if (!allDigits(host[c + 1 ..])) return false;
        name = host[0..c];
    }
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '-' and ch != '_') return false;
    return true;
}

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn hostOnly(s: []const u8) HostOnly {
    return .{ .s = s };
}

test "hostOnly keeps the scheme and host: no path, query, fragment or user info" {
    var buf: [200]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "https://pipelines.actions.githubusercontent.com/AbCdTokenPath/_apis/x", "https://pipelines.actions.githubusercontent.com" },
        .{ "https://h.example?tok=SECRET", "https://h.example" },
        .{ "https://h.example#frag", "https://h.example" },
        .{ "https://user:SECRET@h.example:8443/p", "https://h.example:8443" },
        .{ "h.example/a?sig=SECRET&next=https://x/y", "h.example/a" },
        .{ "https://h?a=@b", "https://(not shown)" },
        .{ "https://tok/en@h", "https://(not shown)" },
        .{ "https://tok?en@h", "https://(not shown)" },
        .{ "https://u:4821/rest@h", "https://(not shown)" },
        .{ "https://u:SECRET]/x@h", "https://(not shown)" },
        .{ "https://u:SECRET:1/x@h", "https://(not shown)" },
        .{ "https://TOKEN:/x@h", "https://(not shown)" },
        .{ "https://[fe80::1%25eth0]:80/p", "https://[fe80::1%25eth0]:80" },
        .{ "https://h_1.example-x:443", "https://h_1.example-x:443" },
        .{ "https://u@SECRET@h/p", "https://h" },
        .{ "https://u@SECRET@h/p@x?q=@y", "https://(not shown)" },
        .{ "https://u:SECRET@[::1]:8443/p", "https://[::1]:8443" },
        .{ "HTTPS://u:SECRET@H/p", "HTTPS://H" },
        .{ "https://h\\SECRET/x", "https://h" },
        .{ "https://", "https://" },
        .{ "https://h.example:8443", "https://h.example:8443" },
        .{ "https://u:SE/CRET@h/p", "https://(not shown)" },
        .{ "https://u:p?ss@h", "https://(not shown)" },
        .{ "https://u:SECRET", "https://(not shown)" },
        .{ "https://[::1]", "https://[::1]" },
        .{ "//h.example/SECRET/_apis", "(not shown)" },
        // No scheme found, but a URL all the same: nothing of it is shown.
        .{ "://u:SECRET@h/p", "(not shown)" },
        .{ "//u:SECRET@h/p", "(not shown)" },
        .{ "u:SECRET@h/p", "(not shown)" },
        .{ " https://u:SECRET@h/p", "(not shown)" },
        .{ "https:/SECRET", "(not shown)" },
        .{ "/home/runner/_work", "/home/runner/_work" },
        .{ "plain value", "plain value" },
        .{ "", "" },
    };
    for (cases) |c| {
        const got = try std.fmt.bufPrint(&buf, "{f}", .{hostOnly(c[0])});
        try std.testing.expectEqualStrings(c[1], got);
    }
}

/// Acknowledge, acquire and complete the job, printing only statuses and the shape of the response.
/// Completes as `succeeded` without running anything: only for throwaway probe jobs.
fn probeRunService(
    arena: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    token: []const u8,
    body: []const u8,
) !void {
    const jr = runservice.parseJobRequest(arena, body) catch |e| {
        try out.print("  parseJobRequest failed: {s}\n", .{@errorName(e)});
        return;
    };
    // `acknowledge` is skipped: it needs an HMAC and acquirejob works without it (SPEC §3).
    try out.flush();
    const r = try runservice.acquire(arena, io, jr, token);
    try out.print(
        "POST acquirejob -> HTTP {d}, {d} body bytes\n",
        .{ @backingInt(r.status), r.body.len },
    );
    if (r.status.class() != .success) {
        try out.print("  error body: {s}\n", .{r.body[0..@min(r.body.len, 600)]});
        return;
    }
    const job = std.json.parseFromSliceLeaky(std.json.Value, arena, r.body, .{}) catch {
        try out.writeAll("  (non-JSON body)\n");
        return;
    };
    if (job != .object) {
        try out.writeAll("  (JSON body is not an object)\n");
        return;
    }
    // The job definition holds tokens and secrets: key names, types and lengths only.
    try shape(out, job, 1, false);
    try out.flush();

    try dumpWorkflowFacts(out, job);
    const plan_id = jobmsg.path(job, &.{ "plan", "planId" }) orelse "";
    const job_id = jobmsg.path(job, &.{"jobId"}) orelse "";
    try out.print("  planId {d} chars, jobId {d} chars\n", .{ plan_id.len, job_id.len });
    if (firstStepScript(job)) |sc|
        try out.print("  step[0] script: {s} = {s}\n", .{ sc.key, sc.value });
    // The run service authorizes later calls with the job-scoped token from the job's endpoints.
    const job_token = jobmsg.jobToken(job) orelse {
        try out.writeAll("  no job token in resources.endpoints\n");
        return;
    };
    try out.print("  job token: {d} chars\n", .{job_token.len});
    // The shape of `stepResults` is not documented: try candidates on this one acquired job until
    // completejob accepts one (a rejected attempt leaves the job held, so we can keep trying).
    const step_id = firstStepId(job) orelse "00000000-0000-0000-0000-000000000000";
    const candidates = try stepResultCandidates(arena, io, step_id);
    try tryStepResultShapes(arena, io, out, jr, job_token, plan_id, job_id, candidates);
}

/// The `stepResults` shapes to try, from the most to the least detailed.
fn stepResultCandidates(arena: Allocator, io: std.Io, step_id: []const u8) ![]const []const u8 {
    const now_ms = std.Io.Clock.real.now(io).toMilliseconds();
    const t1 = try timefmt.isoTime(arena, now_ms - 2000);
    const t2 = try timefmt.isoTime(arena, now_ms);
    const secs_only = try std.fmt.allocPrint(arena, "{s}Z", .{t1[0 .. t1.len - 5]});
    const secs_only2 = try std.fmt.allocPrint(arena, "{s}Z", .{t2[0 .. t2.len - 5]});
    const head = "[{{\"external_id\":\"{s}\",\"number\":1,\"name\":\"probe\",";
    const done = "\"status\":\"completed\",\"conclusion\":\"succeeded\",";
    const times = "\"started_at\":\"{s}\",\"completed_at\":\"{s}\"}}]";
    const candidates = [_][]const u8{
        try std.fmt.allocPrint(arena, head ++ done ++ times, .{ step_id, t1, t2 }),
        try std.fmt.allocPrint(arena, head ++ "\"status\":\"completed\"," ++
            "\"conclusion\":\"succeeded\"}}]", .{step_id}),
        try std.fmt.allocPrint(arena, head ++ done ++ times, .{ step_id, secs_only, secs_only2 }),
        try std.fmt.allocPrint(arena, head ++ "\"status\":\"completed\"," ++
            "\"conclusion\":\"success\"}}]", .{step_id}),
        try std.fmt.allocPrint(arena, head ++ "\"status\":\"Completed\"," ++
            "\"conclusion\":\"Succeeded\"}}]", .{step_id}),
        try std.fmt.allocPrint(arena, head ++ "\"status\":2,\"conclusion\":2}}]", .{step_id}),
        "[]",
    };
    return try arena.dupe([]const u8, &candidates);
}

/// Offers each shape to completejob until one is accepted (a rejected attempt leaves the job held).
fn tryStepResultShapes(
    arena: Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    jr: runservice.JobRequest,
    job_token: []const u8,
    plan_id: []const u8,
    job_id: []const u8,
    candidates: []const []const u8,
) !void {
    for (candidates, 0..) |cand, i| {
        const c = try runservice.complete(
            arena,
            io,
            jr,
            job_token,
            plan_id,
            job_id,
            .succeeded,
            cand,
            &.{},
            "[]",
            null,
        );
        try out.print(
            "POST completejob (stepResults variant {d}) -> HTTP {d}\n",
            .{ i, @backingInt(c.status) },
        );
        if (c.status.class() == .success) {
            try out.print("  accepted shape: {s}\n", .{cand});
            break;
        }
        try out.print("  error body: {s}\n", .{c.body[0..@min(c.body.len, 300)]});
        try out.flush();
    }
}

fn firstStepId(job: std.json.Value) ?[]const u8 {
    const steps = job.object.get("steps") orelse return null;
    if (steps != .array or steps.array.items.len == 0) return null;
    return jobmsg.path(steps.array.items[0], &.{"id"});
}

const Script = struct { key: []const u8, value: []const u8 };

/// `run:` steps arrive as an action step with reference.type "script" and a template-token map
/// input.
fn firstStepScript(job: std.json.Value) ?Script {
    const steps = job.object.get("steps") orelse return null;
    if (steps != .array or steps.array.items.len == 0) return null;
    const step = steps.array.items[0];
    if (step != .object) return null;
    const inputs = step.object.get("inputs") orelse return null;
    if (inputs != .object) return null;
    const map = inputs.object.get("map") orelse return null;
    if (map != .array or map.array.items.len == 0) return null;
    const kv = map.array.items[0];
    return .{
        .key = jobmsg.path(kv, &.{ "Key", "lit" }) orelse return null,
        .value = jobmsg.path(kv, &.{ "Value", "lit" }) orelse return null,
    };
}

/// Prints what the workflow file itself says (step references and inputs) and an allowlist of
/// non-secret `github` context values. Nothing here is a credential.
fn dumpWorkflowFacts(out: *std.Io.Writer, job: std.json.Value) !void {
    const steps = job.object.get("steps") orelse return;
    if (steps == .array) for (steps.array.items, 1..) |st, n| {
        try out.print("  step {d} json: ", .{n});
        try std.json.Stringify.value(st, .{}, out);
        try out.writeByte('\n');
    };
    for ([_][]const u8{ "environmentVariables", "defaults", "jobOutputs" }) |k| {
        if (job.object.get(k)) |v| {
            try out.print("  job.{s}: ", .{k});
            try std.json.Stringify.value(v, .{}, out);
            try out.writeByte('\n');
        }
    }
    // Variable names and whether they are secret, never values.
    if (job.object.get("variables")) |vars| if (vars == .object) {
        try out.writeAll("  variables flagged isSecret (names only):");
        var it = vars.object.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.* != .object) continue;
            if (e.value_ptr.object.get("isSecret")) |sec|
                if (sec == .bool and sec.bool) try out.print(" {s}", .{e.key_ptr.*});
        }
        try out.writeByte('\n');
    };
    // Contexts other than `github` (which holds the token): names and a truncated view.
    if (job.object.get("contextData")) |cd| if (cd == .object) {
        var it = cd.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "github")) continue;
            if (std.mem.eql(u8, e.key_ptr.*, "secrets")) {
                // Names only: these are credentials.
                try out.writeAll("  contextData.secrets (names only): ");
                try printKeyNames(out, e.value_ptr.*);
                continue;
            }
            var buf: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
            defer buf.deinit();
            try std.json.Stringify.value(e.value_ptr.*, .{}, &buf.writer);
            const t = buf.written();
            try out.print(
                "  contextData.{s}: {s}{s}\n",
                .{ e.key_ptr.*, t[0..@min(t.len, 400)], if (t.len > 400) "..." else "" },
            );
        }
    };
    try dumpGithubContext(out, job);
}

/// The `github` context's plain facts, by an allow list: nothing in it that could be a credential.
fn dumpGithubContext(out: *std.Io.Writer, job: std.json.Value) !void {
    const allow = [_][]const u8{
        "repository",
        "sha",
        "ref",
        "ref_name",
        "ref_type",
        "server_url",
        "event_name",
        "repository_owner",
        "base_ref",
        "head_ref",
        "workspace",
        "api_url",
        "actor",
        "run_id",
        "run_number",
        "run_attempt",
        "job",
        "workflow",
        "event",
        "triggering_actor",
        "retention_days",
        "repository_id",
        "graphql_url",
        "action_path",
    };
    const cd = job.object.get("contextData") orelse return;
    if (cd != .object) return;
    const gh = cd.object.get("github") orelse return;
    if (gh != .object) return;
    const d = gh.object.get("d") orelse return;
    if (d != .array) return;
    for (d.array.items) |e| {
        if (e != .object) continue;
        const k = e.object.get("k") orelse continue;
        if (k != .string) continue;
        for (allow) |a| if (std.mem.eql(u8, a, k.string)) {
            try out.print("  github.{s} = ", .{k.string});
            if (e.object.get("v")) |v| try std.json.Stringify.value(v, .{}, out);
            try out.writeByte('\n');
        };
    }
    try out.flush();
}

/// Prints the key names of a context-data dictionary (`{t:2, d:[{k, v}]}`) or object, without
/// values.
fn printKeyNames(out: *std.Io.Writer, v: std.json.Value) !void {
    if (v != .object) return out.writeAll("(not a dictionary)\n");
    if (v.object.get("d")) |d| if (d == .array) {
        for (d.array.items) |e| {
            if (e != .object) continue;
            const k = e.object.get("k") orelse continue;
            if (k == .string) try out.print("{s} ", .{k.string});
        }
        return out.writeByte('\n');
    };
    var it = v.object.iterator();
    while (it.next()) |e| try out.print("{s} ", .{e.key_ptr.*});
    try out.writeByte('\n');
}
