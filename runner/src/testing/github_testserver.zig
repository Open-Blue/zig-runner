//! A small HTTP/1.1 server for tests, on 127.0.0.1 and an ephemeral port, answering each request by
//! its path. The client's handling of redirects and tokens is then tested over real connections:
//! a unit test that only described the request once passed while every request had lost its token
//! (`broker.request`). "localhost" reaches the same server under another host name, which is what a
//! redirect to another host needs.
//!
//!   /echo        200, body "<method> <Authorization header, or ->"
//!   /same        302 to http://127.0.0.1:<port>/echo
//!   /other       302 to http://localhost:<port>/echo
//!   /relative    302 to /echo
//!   /see-other   303 to /echo
//!   /loop        302 to /loop
//!   /unavailable/...  503
//!   /limited/...  429 with `Retry-After: 7` and GitHub's `X-RateLimit-*` headers (remaining 0 of
//!                5000, resetting at 1700000000, resource `core`)
//!   /broker/message?...  200, a `RunnerJobRequest` whose run service is /nowhere (so acquirejob
//!                answers 404); each one counted in `Server.polls`
//!   /silent, /silent/...  never answered: the connection stays open, as one to a peer that went away
//!                without a word does (written to, never read from)
//!   /silent-once/...  never answered the first time (of all such paths), 200 "ok" after that
//!                (/silent-once/broker/message?... as /broker/message, to a busy runner alone)
//!   /keep        200 "kept", and the connection kept alive; the next request on it is never
//!                answered, as on a kept-alive connection GitHub dropped silently while idle
//!   /keep-close  200 "kept", the connection kept alive as far as the client knows, then closed
//!   /repos/o/r/installation, /orgs/acme/installation  200, installation 42 or 43, for a
//!                request with a JWT (`Bearer eyJ...`); 401 without one
//!   /app/installations/<id>/access_tokens  201, installation token `ghs_<n>` (n counts them, in
//!                `Server.app_tokens`) expiring at 2030-01-01T00:00:00Z, for a JWT
//!   /app-token/<token>  200 "ok" with `Authorization: Bearer <token>`, else 401
//!   /repos/o/r/actions/runners/...  runner management, each request counted in
//!                `Server.runners`: the first `runners_limited` answer 403 for GitHub's spent rate
//!                limit (`X-RateLimit-Remaining: 0`, a reset in 2100, GitHub's message); with
//!                `runners_refuse`, every one a plain 403 (a token without the permission); with
//!                `runners_unknown_token`, every one 401 "Bad credentials" (a token GitHub does not
//!                know). Else GET .../runners?... 200, an empty list; POST
//!                .../generate-jitconfig 201, runner 7 `zig-t`; DELETE .../<id> 204
//!                Each DELETE is counted in `Server.runner_deletes` too.
//!   /repos/o/r/actions/runs?status=queued|in_progress...  200, `Server.actions.queued` or
//!                `.in_progress`; /repos/o/r/actions/runs/<id>/jobs?...  200, the `actions.jobs`
//!                body for run <id>, else 404. Each counted in `Server.actions_calls`; the first
//!                `actions.limited` answer 403 for a spent rate limit, and with `actions.refuse`
//!                every one is a plain 403 (`zig-runner scale`'s reads of the queue).
//!   /repos/o/r/actions/jobs/<id>  200, `Server.actions.job.body` for its id and its token, a
//!                plain 403 for another token, else 404; counted in `actions_calls` too
//!   /results/twirp/results.services.receiver.Receiver/<Method>  200, a `logs_url` naming
//!                /results-blob for the Get...SignedBlobURL methods, "{}" for the rest; /results-blob
//!                (PUT) 201. Each kind counted in `Server.results`. The first `results_fail`
//!                requests whose path contains `results_fail_on` answer `results_fail_status`
//!                instead (a results service having a bad moment). A blob put is hashed (FNV-1a, in
//!                `results.put_hashes`), and the first `results_drop` of them are not answered.
//!   /blob/<n>    200, n bytes of `blobByte` (any size: a download for streaming tests)
//!   /to-cdn/<n>  302 to http://localhost:<port>/cdn-blob/<n>, another host name
//!   /cdn-blob/<n>  the same bytes, but 403 for a request that carries an Authorization header (a
//!                signed URL refuses the token it was not made for)
//!   /sink        200, "<bytes received> <fnv1a-64 of them, hex>" for any body (an upload)
//!   /repos/o/r/actions/runners/registration-token, /actions/runner-registration and
//!                /actions-svc/...  GitHub's runner scale-set service, with the state and the
//!                behaviours `ScaleSet` describes (`scaleset.zig`); /actions/runners/register,
//!                a runner registered from a registration token (`registration.zig`)
//!   anything else 404, with GitHub's `{"message":"Not Found"}`
//!
//! Every connection accepted is counted in `Server.accepts`.

comptime {
    @import("only.zig").tests();
}
const std = @import("std");
const Io = std.Io;
const net_client = @import("../net_client.zig");

/// A repository's workflow runs and their jobs, as GitHub's REST API lists them.
pub const Actions = struct {
    queued: []const u8 = "{\"workflow_runs\":[]}",
    in_progress: []const u8 = "{\"workflow_runs\":[]}",
    jobs: []const RunJobs = &.{},
    /// How many requests answer for a spent rate limit, the first ones.
    limited: u32 = 0,
    /// Every request refused, as for a token without the permission.
    refuse: bool = false,

    job: struct { id: u64 = 0, token: []const u8 = "", body: []const u8 = "" } = .{},

    const RunJobs = struct { run: u64, body: []const u8 };
};

pub const Server = struct {
    listener: Io.net.Server,
    port: u16,
    thread: std.Thread,
    /// Requests to /broker/message so far.
    polls: std.atomic.Value(u32),
    /// Connections accepted so far.
    accepts: std.atomic.Value(u32),
    /// Requests to the results service so far: signed URLs asked for, blobs put, metadata made.
    results: struct { urls: u32 = 0, puts: u32 = 0, metas: u32 = 0, put_bytes: usize = 0, put_hashes: [4]u64 = @splat(0) },
    /// How many puts to /results-blob are read to their end and the connection closed unanswered
    /// (a server that took the blob and went away); they count in `results.puts`.
    results_drop: u32,
    /// How many requests to a path containing `results_fail_on` answer `results_fail_status`.
    results_fail: u32,
    results_fail_on: []const u8,
    results_fail_status: []const u8,
    /// Header lines (each ending in CRLF) added to those answers, such as `Retry-After: 1\r\n`.
    results_fail_headers: []const u8 = "",
    /// Installation tokens minted so far (/app/installations/...).
    app_tokens: std.atomic.Value(u32),
    /// Requests to /silent-once/... so far.
    silent_once: std.atomic.Value(u32),
    /// Requests to /repos/o/r/actions/runners/... so far.
    runners: std.atomic.Value(u32),
    /// How many of those answer for a spent rate limit (set before the requests).
    runners_limited: u32,
    /// Whether they are refused (set before the requests).
    runners_refuse: bool,
    /// Whether they are answered 401, the token unknown (set before the requests).
    runners_unknown_token: bool,
    /// Of those, the DELETEs: registrations removed.
    runner_deletes: std.atomic.Value(u32),
    /// What the runners' OAuth endpoint (/oauth-token) answers (set before the requests).
    oauth_status: []const u8,
    oauth_body: []const u8,
    /// How many runner registrations (/actions/runner-registration) answer 503 first.
    registration_down: u32,
    /// The statuses /run/completejob answers with, in turn, the last one repeated; for an empty one
    /// the connection is closed unanswered. Its requests are counted in `completes`.
    complete_answers: []const []const u8,
    completes: std.atomic.Value(u32),
    /// The Actions queue the /repos/o/r/actions/runs paths answer with (set before the requests).
    actions: Actions,
    /// Requests to those paths so far.
    actions_calls: std.atomic.Value(u32),
    /// The fake runner scale-set service (`ScaleSet`).
    scale: ScaleSet,
    /// Connections left unanswered (/silent, /keep), closed by `stop`; used by the thread only.
    held: [16]Io.net.Stream,
    held_len: usize,

    /// Listens and serves on a thread of its own until `stop`.
    pub fn start(s: *Server) !void {
        const io = std.testing.io;
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.listener = try addr.listen(io, .{ .reuse_address = true });
        s.port = s.listener.socket.address.getPort();
        s.polls = .init(0);
        s.accepts = .init(0);
        s.app_tokens = .init(0);
        s.silent_once = .init(0);
        s.runners = .init(0);
        s.runners_limited = 0;
        s.runners_refuse = false;
        s.runners_unknown_token = false;
        s.oauth_status = "404 Not Found";
        s.oauth_body = "";
        s.registration_down = 0;
        s.complete_answers = &.{"200 OK"};
        s.completes = .init(0);
        s.runner_deletes = .init(0);
        s.actions = .{};
        s.actions_calls = .init(0);
        s.results = .{};
        s.results_fail = 0;
        s.results_drop = 0;
        s.results_fail_on = "";
        s.results_fail_status = "503 Service Unavailable";
        s.results_fail_headers = "";
        s.held_len = 0;
        s.scale = .{};
        s.scale.init();
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    /// A last request tells the thread to stop (closing the listener does not wake a blocked
    /// accept everywhere), then it is joined.
    pub fn stop(s: *Server) void {
        const io = std.testing.io;
        if (connect(s.port)) |conn| {
            var wb: [64]u8 = undefined;
            var w = conn.writer(io, &wb);
            w.interface.writeAll("GET /quit HTTP/1.1\r\nHost: x\r\n\r\n") catch {};
            w.interface.flush() catch {};
            conn.close(io);
        } else |_| {}
        s.thread.join();
        for (s.held[0..s.held_len]) |conn| conn.close(io);
        s.listener.deinit(io);
    }

    /// `http://<host>:<port><path>` on `buf`.
    pub fn url(s: *const Server, buf: []u8, host: []const u8, path: []const u8) []const u8 {
        const port = s.port;
        return std.fmt.bufPrint(buf, "http://{s}:{d}{s}", .{ host, port, path }) catch unreachable;
    }

    fn serve(s: *Server) void {
        while (true) {
            const conn = s.listener.accept(std.testing.io) catch return;
            _ = s.accepts.fetchAdd(1, .acq_rel);
            switch (answer(s, conn)) {
                .close => conn.close(std.testing.io),
                .hold => if (s.held_len < s.held.len) {
                    s.held[s.held_len] = conn;
                    s.held_len += 1;
                } else conn.close(std.testing.io),
                .quit => {
                    conn.close(std.testing.io);
                    return;
                },
            }
        }
    }
};

/// The byte at `i` of a /blob/<n>.
pub fn blobByte(i: u64) u8 {
    return @truncate((i *% 2654435761) >> 7);
}

/// A request body of `len` bytes of `blobByte`: pass `&b.body` as the upload.
pub const PatternBody = struct {
    body: net_client.Body,

    pub fn init(len: usize) PatternBody {
        return .{ .body = .{ .len = len, .writeFn = write } };
    }

    fn write(body: *const net_client.Body, w: *std.Io.Writer) anyerror!void {
        const len_total = body.len;
        var chunk: [7000]u8 = undefined;
        var at: usize = 0;
        while (at < len_total) {
            const len = @min(len_total - at, chunk.len);
            for (chunk[0..len], 0..) |*c, i| c.* = blobByte(at + i);
            try w.writeAll(chunk[0..len]);
            at += len;
        }
    }
};

/// What /sink received: how much, and its FNV-1a (64).
pub const Sink = struct {
    bytes: u64 = 0,
    hash: u64 = 0xcbf29ce484222325,

    pub fn add(s: *Sink, data: []const u8) void {
        for (data) |c| s.hash = (s.hash ^ c) *% 0x100000001b3;
        s.bytes += data.len;
    }
};

/// What becomes of a connection once its request is answered (or not).
const Outcome = enum { close, hold, quit };

fn connect(port: u16) !Io.net.Stream {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    return addr.connect(std.testing.io, .{ .mode = .stream });
}

/// One request on `conn`, answered or not, and what becomes of the connection.
fn answer(s: *Server, conn: Io.net.Stream) Outcome {
    const io = std.testing.io;
    const port = s.port;
    var rb: [4096]u8 = undefined;
    var r = conn.reader(io, &rb);
    const first = r.interface.takeDelimiterInclusive('\n') catch return .close;
    var parts = std.mem.tokenizeAny(u8, first, " \r\n");
    var method_buf: [16]u8 = undefined;
    const method = copy(&method_buf, parts.next() orelse return .close);
    var path_buf: [256]u8 = undefined;
    const path = copy(&path_buf, parts.next() orelse return .close);

    var auth_buf: [1024]u8 = undefined;
    var auth: []const u8 = "-";
    // What /headers echoes: the headers the call sites set (accept, content-type, the Gitea runner's).
    var accept_buf: [128]u8 = undefined;
    var accept: []const u8 = "-";
    var ctype_buf: [128]u8 = undefined;
    var ctype: []const u8 = "-";
    var token_buf: [128]u8 = undefined;
    var runner_token: []const u8 = "-";
    var connect_buf: [32]u8 = undefined;
    var connect_version: []const u8 = "-";
    var capacity: ?u32 = null;
    var body_len: usize = 0;
    while (true) {
        const line = r.interface.takeDelimiterInclusive('\n') catch return .close;
        const header = std.mem.trimEnd(u8, line, "\r\n");
        if (header.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
        const name = header[0..colon];
        const value = std.mem.trim(u8, header[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "authorization")) auth = copy(&auth_buf, value);
        if (std.ascii.eqlIgnoreCase(name, "accept")) accept = copy(&accept_buf, value);
        if (std.ascii.eqlIgnoreCase(name, "content-type")) ctype = copy(&ctype_buf, value);
        if (std.ascii.eqlIgnoreCase(name, "x-runner-token")) runner_token = copy(&token_buf, value);
        if (std.ascii.eqlIgnoreCase(name, "connect-protocol-version")) connect_version = copy(&connect_buf, value);
        if (std.ascii.eqlIgnoreCase(name, "x-scalesetmaxcapacity"))
            capacity = std.fmt.parseInt(u32, value, 10) catch null;
        if (std.ascii.eqlIgnoreCase(name, "content-length"))
            body_len = std.fmt.parseInt(usize, value, 10) catch 0;
    }
    var sunk: Sink = .{};
    var request_buf: [4096]u8 = undefined;
    var request_body: []const u8 = "";
    if (ScaleSet.serves(path) and body_len <= request_buf.len) {
        r.interface.readSliceAll(request_buf[0..body_len]) catch return .close;
        request_body = request_buf[0..body_len];
    } else if (std.mem.eql(u8, path, "/sink") or std.mem.eql(u8, path, "/results-blob")) {
        var left = body_len;
        var chunk: [16 * 1024]u8 = undefined;
        while (left > 0) {
            const n = r.interface.readSliceShort(chunk[0..@min(left, chunk.len)]) catch return .close;
            if (n == 0) return .close;
            sunk.add(chunk[0..n]);
            left -= n;
        }
    } else r.interface.discardAll(body_len) catch return .close;
    if (std.mem.eql(u8, path, "/quit")) return .quit;
    if (std.mem.eql(u8, path, "/silent") or std.mem.startsWith(u8, path, "/silent/")) return .hold;
    if (std.mem.startsWith(u8, path, "/silent-once/")) {
        if (s.silent_once.fetchAdd(1, .acq_rel) == 0) return .hold;
        if (std.mem.startsWith(u8, path, "/silent-once/broker/") and
            std.mem.indexOf(u8, path, "status=Busy") == null) return .hold;
    }

    var wb: [1024]u8 = undefined;
    var w = conn.writer(io, &wb);
    const out = &w.interface;
    var loc_buf: [128]u8 = undefined;
    if (std.mem.startsWith(u8, path, "/blob/") or std.mem.startsWith(u8, path, "/cdn-blob/") or
        std.mem.startsWith(u8, path, "/to-cdn/"))
    {
        const tail = path[std.mem.lastIndexOfScalar(u8, path, '/').? + 1 ..];
        const n = std.fmt.parseInt(u64, tail[0 .. std.mem.indexOfScalar(u8, tail, '?') orelse tail.len], 10) catch 0;
        if (std.mem.startsWith(u8, path, "/to-cdn/")) {
            var b: [64]u8 = undefined;
            const loc = std.fmt.bufPrint(&b, "http://localhost:{d}/cdn-blob/{d}", .{ port, n }) catch return .close;
            respond(out, "302 Found", loc, "");
        } else if (std.mem.startsWith(u8, path, "/cdn-blob/") and !std.mem.eql(u8, auth, "-")) {
            respond(out, "403 Forbidden", null, "token refused");
        } else {
            out.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{n}) catch return .close;
            var chunk: [8192]u8 = undefined;
            var at: u64 = 0;
            while (at < n) {
                const len: usize = @min(n - at, chunk.len);
                for (chunk[0..len], 0..) |*c, i| c.* = blobByte(at + i);
                out.writeAll(chunk[0..len]) catch return .close;
                at += len;
            }
        }
    } else if (std.mem.eql(u8, path, "/sink")) {
        var b: [64]u8 = undefined;
        respond(out, "200 OK", null, std.fmt.bufPrint(&b, "{d} {x:0>16}", .{ sunk.bytes, sunk.hash }) catch return .close);
    } else if (std.mem.eql(u8, path, "/echo")) {
        var body_buf: [1100]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{s} {s}", .{ method, auth }) catch return .close;
        respond(out, "200 OK", null, body);
    } else if (std.mem.eql(u8, path, "/headers")) {
        var body_buf: [700]u8 = undefined;
        const body = std.fmt.bufPrint(&body_buf, "{s} {s} accept={s} content-type={s} x-runner-token={s} connect={s}", .{ method, auth, accept, ctype, runner_token, connect_version }) catch return .close;
        respond(out, "200 OK", null, body);
    } else if (std.mem.eql(u8, path, "/no-content")) {
        out.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch return .close;
    } else if (std.mem.eql(u8, path, "/text-body")) {
        // Not JSON, and long enough to be read in pieces.
        var chunk: [3000]u8 = undefined;
        @memset(&chunk, 'x');
        respond(out, "200 OK", null, &chunk);
    } else if (std.mem.eql(u8, path, "/same")) {
        respond(out, "302 Found", fmtLoc(&loc_buf, "127.0.0.1", port), "");
    } else if (std.mem.eql(u8, path, "/other")) {
        respond(out, "302 Found", fmtLoc(&loc_buf, "localhost", port), "");
    } else if (std.mem.eql(u8, path, "/relative")) {
        respond(out, "302 Found", "/echo", "");
    } else if (std.mem.eql(u8, path, "/see-other")) {
        respond(out, "303 See Other", "/echo", "");
    } else if (std.mem.eql(u8, path, "/loop")) {
        respond(out, "302 Found", "/loop", "");
    } else if (std.mem.startsWith(u8, path, "/unavailable/")) {
        respond(out, "503 Service Unavailable", null, "");
    } else if (std.mem.startsWith(u8, path, "/limited/")) {
        out.writeAll("HTTP/1.1 429 Too Many Requests\r\nContent-Length: 0\r\nConnection: close\r\n" ++
            "Retry-After: 7\r\nX-RateLimit-Remaining: 0\r\nX-RateLimit-Limit: 5000\r\n" ++
            "X-RateLimit-Reset: 1700000000\r\nX-RateLimit-Resource: core\r\n\r\n") catch return .close;
    } else if (std.mem.startsWith(u8, path, "/broker/message?") or
        std.mem.startsWith(u8, path, "/silent-once/broker/message?"))
    {
        _ = s.polls.fetchAdd(1, .acq_rel);
        var body_buf: [256]u8 = undefined;
        const body = std.fmt.bufPrint(
            &body_buf,
            "{{\"messageType\":\"RunnerJobRequest\",\"body\":\"{{\\\"runner_request_id\\\":" ++
                "\\\"r\\\",\\\"run_service_url\\\":\\\"http://127.0.0.1:{d}/nowhere\\\"}}\"}}",
            .{port},
        ) catch return .close;
        respond(out, "200 OK", null, body);
    } else if (std.mem.startsWith(u8, path, "/results")) {
        const failing = s.results_fail > 0 and std.mem.indexOf(u8, path, s.results_fail_on) != null;
        if (failing) s.results_fail -= 1;
        if (failing) {
            const body = "{\"message\":\"try later\"}";
            out.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n{s}\r\n{s}", .{
                s.results_fail_status, body.len, s.results_fail_headers, body,
            }) catch return .close;
        } else if (std.mem.eql(u8, path, "/results-blob")) {
            if (s.results.puts < s.results.put_hashes.len) s.results.put_hashes[s.results.puts] = sunk.hash;
            s.results.puts += 1;
            s.results.put_bytes = body_len;
            if (s.results_drop > 0) {
                s.results_drop -= 1;
                return .close;
            }
            respond(out, "201 Created", null, "");
        } else if (std.mem.indexOf(u8, path, "SignedBlobURL") != null) {
            s.results.urls += 1;
            var body_buf: [128]u8 = undefined;
            const body = std.fmt.bufPrint(
                &body_buf,
                "{{\"logs_url\":\"http://127.0.0.1:{d}/results-blob\"}}",
                .{port},
            ) catch return .close;
            respond(out, "200 OK", null, body);
        } else {
            s.results.metas += 1;
            respond(out, "200 OK", null, "{}");
        }
    } else if (std.mem.startsWith(u8, path, "/silent-once/")) {
        respond(out, "200 OK", null, "ok");
    } else if (std.mem.eql(u8, path, "/keep") or std.mem.eql(u8, path, "/keep-close")) {
        out.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\nkept") catch {};
        out.flush() catch {};
        return if (std.mem.eql(u8, path, "/keep")) .hold else .close;
    } else if (std.mem.eql(u8, path, "/stalled")) {
        out.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhalf") catch return .close;
        out.flush() catch return .close;
        return .hold;
    } else if (std.mem.eql(u8, path, "/repos/o/r/installation") or
        std.mem.eql(u8, path, "/orgs/acme/installation"))
    {
        if (!std.mem.startsWith(u8, auth, "Bearer eyJ")) {
            respond(out, "401 Unauthorized", null, "");
        } else {
            const repo = std.mem.startsWith(u8, path, "/repos/");
            respond(out, "200 OK", null, if (repo) "{\"id\":42}" else "{\"id\":43}");
        }
    } else if (std.mem.startsWith(u8, path, "/app/installations/") and
        std.mem.endsWith(u8, path, "/access_tokens"))
    {
        if (!std.mem.startsWith(u8, auth, "Bearer eyJ")) {
            respond(out, "401 Unauthorized", null, "");
        } else {
            const n = s.app_tokens.fetchAdd(1, .acq_rel) + 1;
            var body_buf: [128]u8 = undefined;
            const body = std.fmt.bufPrint(
                &body_buf,
                "{{\"token\":\"ghs_{d}\",\"expires_at\":\"2030-01-01T00:00:00Z\"}}",
                .{n},
            ) catch return .close;
            respond(out, "201 Created", null, body);
        }
    } else if (std.mem.startsWith(u8, path, "/run/completejob?")) {
        const status = s.complete_answers[@min(s.completes.fetchAdd(1, .acq_rel), s.complete_answers.len - 1)];
        if (status.len == 0) return .close;
        respond(out, status, null, "{}");
    } else if (std.mem.eql(u8, path, "/oauth-token")) {
        respond(out, s.oauth_status, null, s.oauth_body);
    } else if (s.registration_down > 0 and std.mem.eql(u8, path, "/actions/runner-registration")) {
        s.registration_down -= 1;
        respond(out, "503 Service Unavailable", null, "");
    } else if (ScaleSet.serves(path)) {
        s.scale.answer(out, port, method, path, auth, capacity, request_body);
    } else if (std.mem.cutPrefix(u8, path, "/repos/o/r/actions/jobs/")) |id| {
        _ = s.actions_calls.fetchAdd(1, .acq_rel);
        const j = s.actions.job;
        if (!std.mem.eql(u8, std.mem.cutPrefix(u8, auth, "Bearer ") orelse "", j.token)) {
            respond(out, "403 Forbidden", null, "{\"message\":\"Resource not accessible by integration\"}");
        } else if ((std.fmt.parseInt(u64, id, 10) catch 0) == j.id) {
            respond(out, "200 OK", null, j.body);
        } else respond(out, "404 Not Found", null, "{\"message\":\"Not Found\"}");
    } else if (std.mem.startsWith(u8, path, "/repos/o/r/actions/runs?") or
        std.mem.startsWith(u8, path, "/repos/o/r/actions/runs/"))
    {
        const n = s.actions_calls.fetchAdd(1, .acq_rel);
        if (n < s.actions.limited) {
            const body = "{\"message\":\"API rate limit exceeded for user ID 1.\"}";
            out.print("HTTP/1.1 403 Forbidden\r\nContent-Length: {d}\r\nConnection: close\r\n" ++
                "X-RateLimit-Remaining: 0\r\nX-RateLimit-Limit: 5000\r\n" ++
                "X-RateLimit-Reset: 4102444800\r\nX-RateLimit-Resource: core\r\n\r\n{s}", .{
                body.len, body,
            }) catch return .close;
        } else if (s.actions.refuse) {
            respond(out, "403 Forbidden", null, "{\"message\":\"Resource not accessible by " ++
                "personal access token\"}");
        } else if (std.mem.startsWith(u8, path, "/repos/o/r/actions/runs?")) {
            const queued = std.mem.indexOf(u8, path, "status=queued") != null;
            respond(out, "200 OK", null, if (queued) s.actions.queued else s.actions.in_progress);
        } else {
            const tail = path["/repos/o/r/actions/runs/".len..];
            const id = std.fmt.parseInt(u64, tail[0 .. std.mem.indexOfScalar(u8, tail, '/') orelse tail.len], 10) catch 0;
            const body = for (s.actions.jobs) |j| {
                if (j.run == id) break j.body;
            } else null;
            if (body) |b| respond(out, "200 OK", null, b) else respond(out, "404 Not Found", null, "{\"message\":\"Not Found\"}");
        }
    } else if (std.mem.startsWith(u8, path, "/repos/o/r/actions/runners")) {
        const n = s.runners.fetchAdd(1, .acq_rel);
        if (n < s.runners_limited) {
            const body = "{\"message\":\"API rate limit exceeded for user ID 1.\"," ++
                "\"documentation_url\":\"https://docs.github.com/rest\"}";
            out.print("HTTP/1.1 403 Forbidden\r\nContent-Length: {d}\r\nConnection: close\r\n" ++
                "X-RateLimit-Remaining: 0\r\nX-RateLimit-Limit: 5000\r\n" ++
                "X-RateLimit-Reset: 4102444800\r\nX-RateLimit-Resource: core\r\n\r\n{s}", .{
                body.len, body,
            }) catch return .close;
        } else if (s.runners_refuse) {
            respond(out, "403 Forbidden", null, "{\"message\":\"Resource not accessible by " ++
                "personal access token\"}");
        } else if (s.runners_unknown_token) {
            respond(out, "401 Unauthorized", null, "{\"message\":\"Bad credentials\"," ++
                "\"documentation_url\":\"https://docs.github.com/rest\",\"status\":\"401\"}");
        } else if (std.mem.eql(u8, method, "GET")) {
            respond(out, "200 OK", null, "{\"total_count\":0,\"runners\":[]}");
        } else if (std.mem.eql(u8, method, "DELETE")) {
            _ = s.runner_deletes.fetchAdd(1, .acq_rel);
            out.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch return .close;
        } else {
            // {".runner":"e30="}: settings of `{}`, and no credentials.
            respond(out, "201 Created", null, "{\"runner\":{\"id\":7,\"name\":\"zig-t\"}," ++
                "\"encoded_jit_config\":\"eyIucnVubmVyIjoiZTMwPSJ9\"}");
        }
    } else if (std.mem.startsWith(u8, path, "/app-token/")) {
        const want = path["/app-token/".len..];
        const ok = std.mem.startsWith(u8, auth, "Bearer ") and std.mem.eql(u8, auth[7..], want);
        if (ok) respond(out, "200 OK", null, "ok") else respond(out, "401 Unauthorized", null, "");
    } else {
        respond(out, "404 Not Found", null, "{\"message\":\"Not Found\"}");
    }
    out.flush() catch {};
    return .close;
}

fn respond(out: *Io.Writer, status: []const u8, location: ?[]const u8, body: []const u8) void {
    out.print("HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n", .{
        status,
        body.len,
    }) catch return;
    if (location) |l| out.print("Location: {s}\r\n", .{l}) catch return;
    out.print("\r\n{s}", .{body}) catch return;
}

fn fmtLoc(buf: []u8, host: []const u8, port: u16) []const u8 {
    return std.fmt.bufPrint(buf, "http://{s}:{d}/echo", .{ host, port }) catch unreachable;
}

fn copy(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    @memcpy(buf[0..n], s[0..n]);
    return buf[0..n];
}

/// GitHub's runner scale-set service, as `scaleset.zig` talks to it: a registration token at
/// POST /repos/o/r/actions/runners/registration-token (201 `AREGTOKEN`), exchanged at POST
/// /actions/runner-registration (`RemoteAuth AREGTOKEN`, else 401) for the service at
/// /actions-svc and an admin JWT that expires in 2100 (`admin`). With that token, at
/// /actions-svc/_apis/runtime/runnerscalesets: GET (the scale set 5 `exists`, or none), POST (made,
/// counted in `created`), and under /5: POST sessions (session `sessions`, its queue at
/// /actions-svc/msgq/<n> with the token `mq-<n>`; 409 with `conflict`), PATCH sessions/<id>
/// (`refreshes`; 404 once `expired`), DELETE sessions/<id> (`session_deletes`), and POST
/// generatejitconfig (runner 100 + `jits`, of the name asked, whose `.runner` is `{}`: no
/// credentials). With the session's token: POST acquirejobs, which acquires each id not `taken` by
/// another scale set (in `acquired`, in the order asked for); GET msgq/<n> (each counted in
/// `polls`, its `X-ScaleSetMaxCapacity` in `capacity`), the first message `push`ed whose id is
/// past `lastMessageId` (its statistics: `assigned`), else 202 after 20 ms (the service holds a
/// poll about 50 s); DELETE msgq/<n>/<id>, the message's acknowledgement (`acks`). A token not the
/// current one is 401, and so is every poll once `expired` (the session timed out). Every field is
/// read and written under `mu`, by the test and the server's thread.
pub const ScaleSet = struct {
    mu: Io.Mutex = .init,
    exists: bool = false,
    created: u32 = 0,
    registrations: u32 = 0,
    sessions: u32 = 0,
    conflict: bool = false,
    expired: bool = false,
    refreshes: u32 = 0,
    session_deletes: u32 = 0,
    queue: [16]Queued = undefined,
    queue_len: usize = 0,
    next_id: u64 = 1,
    acks: u32 = 0,
    polls: u32 = 0,
    capacity: ?u32 = null,
    acquired: [32]u64 = undefined,
    acquired_len: usize = 0,
    acquire_calls: u32 = 0,
    taken: [8]u64 = undefined,
    taken_len: usize = 0,
    jits: u32 = 0,
    /// The jobs assigned to the scale set, as each message's and session's statistics say
    /// (`totalAssignedJobs`): github.com assigns jobs up to the capacity sent and says so with
    /// `JobAssigned`, never `JobAvailable` (actions/scaleset#107).
    assigned: u32 = 0,
    /// The runner-registration exchange answers with the pipelines flow (an older GHES's), not
    /// the runner-admin one.
    pipelines: bool = false,
    /// With `pipelines`, the agent the pipelines flow adds (POST
    /// /actions-svc/_apis/distributedtask/pools/1/agents) is told no broker in its properties:
    /// the service would have it listen on the old message queue.
    pipelines_no_broker: bool = false,
    /// GET /actions-svc/_apis/distributedtask/pools (`Bearer` the admin token, else 401): the
    /// pools, Default (1, internal) and a hosted one (2). POST .../pools/1/agents, the same
    /// token: agent 300 + `registered`, of the name asked, its OAuth client `c1-<n>` at
    /// /oauth-token and, unless `pipelines_no_broker`, its broker at /broker/ in the agent's
    /// properties (`ServerUrlV2`, `UseV2Flow`), as github.com sets them. Its body is kept in
    /// `register_body`, as the runner-admin flow's is.
    /// POST /actions/runners/register (`RemoteAuth AREGTOKEN`, else 401): runner 200 + `registered`,
    /// of the name asked, its OAuth client `c1-<n>` at /oauth-token and its broker at /broker/. The
    /// last request's body is kept in `register_body`.
    registered: u32 = 0,
    register_body: [4096]u8 = undefined,
    register_len: usize = 0,
    /// The admin token, made at `init`: a JWT, never written whole in this file.
    admin_buf: [128]u8 = undefined,
    admin_len: usize = 0,

    const Queued = struct { id: u64, batch: []const u8 };

    fn init(f: *ScaleSet) void {
        const enc = std.base64.url_safe_no_pad.Encoder;
        var w: Io.Writer = .fixed(&f.admin_buf);
        enc.encodeWriter(&w, "{\"alg\":\"none\"}") catch return;
        w.writeByte('.') catch return;
        enc.encodeWriter(&w, "{\"exp\":4102444800}") catch return;
        w.writeAll(".x") catch return;
        f.admin_len = w.end;
    }

    pub fn admin(f: *const ScaleSet) []const u8 {
        return f.admin_buf[0..f.admin_len];
    }

    /// Queues a message whose job messages are `batch`, a JSON array (kept: it must outlive the
    /// server's use of it).
    pub fn push(f: *ScaleSet, batch: []const u8) void {
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        f.queue[f.queue_len] = .{ .id = f.next_id, .batch = batch };
        f.queue_len += 1;
        f.next_id += 1;
    }

    /// A copy of a field, read under the lock.
    pub fn get(f: *ScaleSet, comptime field: []const u8) @FieldType(ScaleSet, field) {
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        return @field(f, field);
    }

    /// Sets a field under the lock.
    pub fn set(f: *ScaleSet, comptime field: []const u8, v: @FieldType(ScaleSet, field)) void {
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        @field(f, field) = v;
    }

    /// The request ids acquired so far, in order, copied to `out`.
    pub fn acquiredIds(f: *ScaleSet, out: []u64) []const u64 {
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        const n = @min(out.len, f.acquired_len);
        @memcpy(out[0..n], f.acquired[0..n]);
        return out[0..n];
    }

    /// `id` was acquired by another scale set first: acquirejobs leaves it out.
    pub fn take(f: *ScaleSet, id: u64) void {
        f.mu.lockUncancelable(std.testing.io);
        defer f.mu.unlock(std.testing.io);
        f.taken[f.taken_len] = id;
        f.taken_len += 1;
    }

    fn serves(path: []const u8) bool {
        return std.mem.eql(u8, path, "/repos/o/r/actions/runners/registration-token") or
            std.mem.eql(u8, path, "/actions/runner-registration") or
            std.mem.eql(u8, path, "/actions/runners/register") or
            std.mem.startsWith(u8, path, "/actions-svc/");
    }

    fn answer(
        f: *ScaleSet,
        out: *Io.Writer,
        port: u16,
        method: []const u8,
        path: []const u8,
        auth: []const u8,
        capacity: ?u32,
        body: []const u8,
    ) void {
        const io = std.testing.io;
        f.mu.lockUncancelable(io);
        defer f.mu.unlock(io);
        var buf: [4096]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        const route = path[0 .. std.mem.indexOfScalar(u8, path, '?') orelse path.len];
        const sets = "/actions-svc/_apis/runtime/runnerscalesets";
        var admin_auth_buf: [160]u8 = undefined;
        const admin_auth = std.fmt.bufPrint(&admin_auth_buf, "Bearer {s}", .{f.admin()}) catch return;
        var queue_auth_buf: [32]u8 = undefined;
        const queue_auth = std.fmt.bufPrint(&queue_auth_buf, "Bearer mq-{d}", .{f.sessions}) catch return;
        if (std.mem.eql(u8, route, "/repos/o/r/actions/runners/registration-token")) {
            f.registrations += 1;
            return respond(out, "201 Created", null, "{\"token\":\"AREGTOKEN\",\"expires_at\":\"2030-01-01T00:00:00Z\"}");
        }
        if (std.mem.eql(u8, route, "/actions/runner-registration")) {
            if (!std.mem.eql(u8, auth, "RemoteAuth AREGTOKEN")) return respond(out, "401 Unauthorized", null, "");
            w.print("{{\"url\":\"http://127.0.0.1:{d}/actions-svc/\",\"token\":\"{s}\"," ++
                "\"token_schema\":\"OAuthAccessToken\",\"use_v2_flow\":{}}}", .{ port, f.admin(), !f.pipelines }) catch return;
            return respond(out, "200 OK", null, w.buffered());
        }
        if (std.mem.eql(u8, route, "/actions-svc/_apis/distributedtask/pools")) {
            if (!std.mem.eql(u8, auth, admin_auth)) return respond(out, "401 Unauthorized", null, "");
            return respond(out, "200 OK", null, "{\"count\":2,\"value\":[" ++
                "{\"id\":2,\"name\":\"Azure Pipelines\",\"isHosted\":true,\"isInternal\":false}," ++
                "{\"id\":1,\"name\":\"Default\",\"isHosted\":false,\"isInternal\":true}]}");
        }
        if (std.mem.eql(u8, route, "/actions-svc/_apis/distributedtask/pools/1/agents")) {
            if (!std.mem.eql(u8, auth, admin_auth)) return respond(out, "401 Unauthorized", null, "");
            f.registered += 1;
            f.register_len = @min(body.len, f.register_body.len);
            @memcpy(f.register_body[0..f.register_len], body[0..f.register_len]);
            const Asked = struct { name: []const u8 = "" };
            const asked = std.json.parseFromSliceLeaky(Asked, std.heap.page_allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
                return respond(out, "400 Bad Request", null, "");
            defer std.heap.page_allocator.free(asked.name);
            w.print("{{\"id\":{d},\"name\":\"{s}\",\"authorization\":{{" ++
                "\"authorizationUrl\":\"http://127.0.0.1:{d}/oauth-token\",\"clientId\":\"c1-{d}\"}}", .{ 300 + f.registered, asked.name, port, f.registered }) catch return;
            if (!f.pipelines_no_broker) w.print(",\"properties\":{{" ++
                "\"ServerUrlV2\":{{\"$type\":\"System.String\",\"$value\":\"http://127.0.0.1:{d}/broker/\"}}," ++
                "\"UseV2Flow\":{{\"$type\":\"System.Boolean\",\"$value\":true}}}}", .{port}) catch return;
            w.writeAll("}") catch return;
            return respond(out, "200 OK", null, w.buffered());
        }
        if (std.mem.eql(u8, route, "/actions/runners/register")) {
            if (!std.mem.eql(u8, auth, "RemoteAuth AREGTOKEN")) return respond(out, "401 Unauthorized", null, "");
            f.registered += 1;
            f.register_len = @min(body.len, f.register_body.len);
            @memcpy(f.register_body[0..f.register_len], body[0..f.register_len]);
            const Asked = struct { name: []const u8 = "" };
            const asked = std.json.parseFromSliceLeaky(Asked, std.heap.page_allocator, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
                return respond(out, "400 Bad Request", null, "");
            defer std.heap.page_allocator.free(asked.name);
            w.print("{{\"id\":{d},\"name\":\"{s}\",\"authorization\":{{" ++
                "\"authorization_url\":\"http://127.0.0.1:{d}/oauth-token\"," ++
                "\"server_url\":\"http://127.0.0.1:{d}/broker/\",\"client_id\":\"c1-{d}\"}}}}", .{ 200 + f.registered, asked.name, port, port, f.registered }) catch return;
            return respond(out, "201 Created", null, w.buffered());
        }
        if (std.mem.startsWith(u8, route, "/actions-svc/msgq/")) {
            if (!std.mem.eql(u8, auth, queue_auth) or f.expired) return respond(out, "401 Unauthorized", null, "");
            if (std.mem.eql(u8, method, "DELETE")) {
                const id = std.fmt.parseInt(u64, route[std.mem.lastIndexOfScalar(u8, route, '/').? + 1 ..], 10) catch 0;
                for (f.queue[0..f.queue_len], 0..) |q, i| if (q.id == id) {
                    for (i + 1..f.queue_len) |k| f.queue[k - 1] = f.queue[k];
                    f.queue_len -= 1;
                    break;
                };
                f.acks += 1;
                return out.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch return;
            }
            f.polls += 1;
            f.capacity = capacity;
            const last = if (std.mem.indexOf(u8, path, "lastMessageId=")) |i|
                std.fmt.parseInt(u64, path[i + "lastMessageId=".len ..], 10) catch 0
            else
                0;
            for (f.queue[0..f.queue_len]) |q| if (q.id > last) {
                w.print("{{\"messageId\":{d},\"messageType\":\"RunnerScaleSetJobMessages\"," ++
                    "\"statistics\":{{\"totalAvailableJobs\":{d},\"totalAssignedJobs\":{d}}},\"body\":", .{
                    q.id, f.queue_len, f.assigned,
                }) catch return;
                std.json.Stringify.value(q.batch, .{}, &w) catch return;
                w.writeAll("}") catch return;
                return respond(out, "200 OK", null, w.buffered());
            };
            // The poll held, as the service holds one, but briefly: the lock is let go meanwhile.
            f.mu.unlock(io);
            io.sleep(.fromMilliseconds(20), .awake) catch |e| std.log.debug("fake hold: {t}", .{e});
            f.mu.lockUncancelable(io);
            return respond(out, "202 Accepted", null, "");
        }
        if (std.mem.eql(u8, route, sets ++ "/5/acquirejobs")) {
            if (!std.mem.eql(u8, auth, queue_auth)) return respond(out, "401 Unauthorized", null, "");
            f.acquire_calls += 1;
            const ids = std.json.parseFromSliceLeaky([]const u64, std.heap.page_allocator, body, .{}) catch
                return respond(out, "400 Bad Request", null, "");
            defer std.heap.page_allocator.free(ids);
            w.writeAll("{\"count\":0,\"value\":[") catch return;
            var first = true;
            for (ids) |id| {
                if (std.mem.indexOfScalar(u64, f.taken[0..f.taken_len], id) != null) continue;
                if (f.acquired_len < f.acquired.len) {
                    f.acquired[f.acquired_len] = id;
                    f.acquired_len += 1;
                }
                w.print("{s}{d}", .{ if (first) "" else ",", id }) catch return;
                first = false;
            }
            w.writeAll("]}") catch return;
            return respond(out, "200 OK", null, w.buffered());
        }
        // Everything else is the admin's.
        if (!std.mem.eql(u8, auth, admin_auth)) return respond(out, "401 Unauthorized", null, "");
        if (std.mem.eql(u8, route, sets)) {
            if (std.mem.eql(u8, method, "POST")) {
                f.created += 1;
                f.exists = true;
                return respond(out, "200 OK", null, "{\"id\":5,\"name\":\"zig-set\"}");
            }
            return respond(out, "200 OK", null, if (f.exists)
                "{\"count\":1,\"value\":[{\"id\":5,\"name\":\"zig-set\"}]}"
            else
                "{\"count\":0,\"value\":[]}");
        }
        if (std.mem.eql(u8, route, sets ++ "/5/sessions")) {
            if (f.conflict) return respond(out, "409 Conflict", null, "{\"message\":\"session exists\"}");
            f.sessions += 1;
            f.expired = false;
            return f.session(out, &w, port);
        }
        if (std.mem.startsWith(u8, route, sets ++ "/5/sessions/")) {
            if (std.mem.eql(u8, method, "DELETE")) {
                f.session_deletes += 1;
                return out.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch return;
            }
            if (f.expired) return respond(out, "404 Not Found", null, "{\"message\":\"session not found\"}");
            f.refreshes += 1;
            return f.session(out, &w, port);
        }
        if (std.mem.eql(u8, route, sets ++ "/5/generatejitconfig")) {
            f.jits += 1;
            const Asked = struct { name: []const u8 };
            const asked = std.json.parseFromSlice(Asked, std.heap.page_allocator, body, .{ .ignore_unknown_fields = true }) catch
                return respond(out, "400 Bad Request", null, "");
            defer asked.deinit();
            // {".runner":"e30="}: settings of `{}`, and no credentials.
            w.print("{{\"runner\":{{\"id\":{d},\"name\":\"{s}\"}},\"encodedJITConfig\":" ++
                "\"eyIucnVubmVyIjoiZTMwPSJ9\"}}", .{ 100 + f.jits, asked.value.name }) catch return;
            return respond(out, "200 OK", null, w.buffered());
        }
        respond(out, "404 Not Found", null, "{\"message\":\"Not Found\"}");
    }

    fn session(f: *ScaleSet, out: *Io.Writer, w: *Io.Writer, port: u16) void {
        w.print("{{\"sessionId\":\"00000000-0000-0000-0000-{d:0>12}\",\"ownerName\":\"zig\"," ++
            "\"messageQueueUrl\":\"http://127.0.0.1:{d}/actions-svc/msgq/{d}\"," ++
            "\"messageQueueAccessToken\":\"mq-{d}\",\"statistics\":{{\"totalAvailableJobs\":{d}," ++
            "\"totalAssignedJobs\":{d}}}}}", .{
            f.sessions, port, f.sessions, f.sessions, f.queue_len, f.assigned,
        }) catch return;
        respond(out, "200 OK", null, w.buffered());
    }
};
