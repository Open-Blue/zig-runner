//! A fake Gitea for tests: an HTTP/1.1 server on 127.0.0.1 and an ephemeral port that answers
//! `POST /api/actions/runner.v1.RunnerService/<Method>` with what the test queued for that method
//! (`reply`), and remembers each call (`calls`), headers and body included. A method with nothing
//! queued answers as an instance without it does: 404 with a Connect error. As `testing/github_testserver`,
//! it is real connections, so the client's headers and deadlines are tested as they go out.
//! A Forgejo API call (`GET /api/v1/<path>`, the job pick's look, `pick.zig`) is a method too,
//! named by its path after `/api/v1/`, query included, its `Authorization` header remembered.
//! An answer can be lost on its way (`replyLost`), and a call with the lost one's request key is
//! answered it again, as Forgejo answers a fetch's tasks again for its key.

comptime {
    @import("only.zig").tests();
}
const std = @import("std");
const logfmt = @import("../logfmt.zig");
const Io = std.Io;

const gpa = std.testing.allocator;

/// What the server was asked: the method named in the path, the runner headers and the JSON body.
pub const Call = struct {
    method: []const u8,
    /// The request line's method: `POST` for the runner protocol, `GET` or another for an API call.
    verb: []const u8,
    uuid: []const u8,
    token: []const u8,
    content_type: []const u8,
    connect_version: []const u8,
    /// `x-runner-request-key`, empty when there is none.
    request_key: []const u8,
    /// `Authorization`, empty when there is none (only an API call sends one).
    authorization: []const u8,
    body: []const u8,
};

const Reply = struct {
    method: []const u8,
    status: []const u8,
    body: []const u8,
    /// Never answered: the connection is held open, as one to a peer that went away is.
    silent: bool,
    /// Taken (kept under the call's request key, `Server.kept`) and not answered: the connection
    /// is closed as the request is read, as one cut after the instance assigned the tasks.
    lost: bool = false,
    used: bool = false,
};

/// An answer kept under a request key (`Server.replyLost`).
const Kept = struct { key: []const u8, body: []const u8 };

pub const Server = struct {
    listener: Io.net.Server,
    port: u16,
    thread: std.Thread,
    mu: Io.Mutex = .init,
    replies: std.ArrayList(Reply) = .empty,
    calls: std.ArrayList(Call) = .empty,
    /// Answers `UpdateLog` with what it was sent, all of it acknowledged, when nothing is queued
    /// for it (`reply` queues a different answer: a partial `ackIndex`, say).
    echo_acks: bool = false,
    /// Answers for a method once its queue is used up, instead of a 404 (`replyAlways`).
    always: std.ArrayList(Reply) = .empty,
    held: [4]Io.net.Stream = undefined,
    held_len: usize = 0,
    /// Answers lost on their way, by the request key they were for: a later call with the key gets
    /// the same answer once nothing queued is left for it, before what `replyAlways` set.
    kept: std.ArrayList(Kept) = .empty,

    pub fn start(s: *Server) !void {
        const io = std.testing.io;
        s.* = .{ .listener = undefined, .port = 0, .thread = undefined };
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.listener = try addr.listen(io, .{ .reuse_address = true });
        s.port = s.listener.socket.address.getPort();
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    pub fn stop(s: *Server) void {
        const io = std.testing.io;
        if (connect(s.port)) |conn| {
            var wb: [64]u8 = undefined;
            var w = conn.writer(io, &wb);
            w.interface.writeAll("GET /quit HTTP/1.1\r\nHost: x\r\n\r\n") catch |e| logfmt.warn("testserver", "err={t}", .{e});
            w.interface.flush() catch |e| logfmt.warn("testserver", "err={t}", .{e});
            conn.close(io);
        } else |_| {}
        s.thread.join();
        for (s.held[0..s.held_len]) |conn| conn.close(io);
        s.listener.deinit(io);
        for (s.replies.items) |r| {
            gpa.free(r.method);
            gpa.free(r.status);
            gpa.free(r.body);
        }
        s.replies.deinit(gpa);
        for (s.always.items) |r| {
            gpa.free(r.method);
            gpa.free(r.status);
            gpa.free(r.body);
        }
        s.always.deinit(gpa);
        for (s.kept.items) |k| {
            gpa.free(k.key);
            gpa.free(k.body);
        }
        s.kept.deinit(gpa);
        for (s.calls.items) |c| {
            gpa.free(c.method);
            gpa.free(c.verb);
            gpa.free(c.uuid);
            gpa.free(c.token);
            gpa.free(c.content_type);
            gpa.free(c.connect_version);
            gpa.free(c.request_key);
            gpa.free(c.authorization);
            gpa.free(c.body);
        }
        s.calls.deinit(gpa);
    }

    /// The instance's address, for `RUNNER_GITEA_URL`.
    pub fn url(s: *const Server, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{s.port}) catch @panic("buffer too small");
    }

    /// Queues one answer for `method`; the first unused one is sent for each call to it.
    pub fn reply(s: *Server, method: []const u8, status: []const u8, body: []const u8) !void {
        try s.queue(.{
            .method = try gpa.dupe(u8, method),
            .status = try gpa.dupe(u8, status),
            .body = try gpa.dupe(u8, body),
            .silent = false,
        });
    }

    /// What `method` is answered when nothing queued is left, for any number of calls.
    pub fn replyAlways(s: *Server, method: []const u8, status: []const u8, body: []const u8) !void {
        const io = std.testing.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        try s.always.append(gpa, .{
            .method = try gpa.dupe(u8, method),
            .status = try gpa.dupe(u8, status),
            .body = try gpa.dupe(u8, body),
            .silent = false,
        });
    }

    /// The calls so far of `method`, copied; the test owns the slice's memory (`gpa`).
    pub fn bodies(s: *Server, method: []const u8) ![]const []const u8 {
        const io = std.testing.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        var out: std.ArrayList([]const u8) = .empty;
        for (s.calls.items) |c| if (std.mem.eql(u8, c.method, method)) try out.append(gpa, try gpa.dupe(u8, c.body));
        return out.toOwnedSlice(gpa);
    }

    /// Queues a call to `method` that is never answered.
    pub fn replySilence(s: *Server, method: []const u8) !void {
        try s.queue(.{
            .method = try gpa.dupe(u8, method),
            .status = try gpa.dupe(u8, ""),
            .body = try gpa.dupe(u8, ""),
            .silent = true,
        });
    }

    /// Queues an answer (`200 OK`, `body`) for `method` that is lost on its way: the connection is
    /// closed unanswered. Kept under the call's request key, when it has one, and answered to each
    /// later call with that key once the queue for `method` is used up.
    pub fn replyLost(s: *Server, method: []const u8, body: []const u8) !void {
        try s.queue(.{
            .method = try gpa.dupe(u8, method),
            .status = try gpa.dupe(u8, "200 OK"),
            .body = try gpa.dupe(u8, body),
            .silent = false,
            .lost = true,
        });
    }

    fn queue(s: *Server, r: Reply) !void {
        const io = std.testing.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        try s.replies.append(gpa, r);
    }

    /// The calls so far of `method`.
    pub fn count(s: *Server, method: []const u8) usize {
        const io = std.testing.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        var n: usize = 0;
        for (s.calls.items) |c| {
            if (std.mem.eql(u8, c.method, method)) n += 1;
        }
        return n;
    }

    /// The `n`th call (from 0) of `method`; the test reads it after the call returned.
    pub fn nth(s: *Server, method: []const u8, n: usize) Call {
        const io = std.testing.io;
        s.mu.lockUncancelable(io);
        defer s.mu.unlock(io);
        var seen: usize = 0;
        for (s.calls.items) |c| if (std.mem.eql(u8, c.method, method)) {
            if (seen == n) return c;
            seen += 1;
        };
        @panic("no such call");
    }

    fn serve(s: *Server) void {
        while (true) {
            const conn = s.listener.accept(std.testing.io) catch return;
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

const Outcome = enum { close, hold, quit };

const default_status: []const u8 = "404 Not Found";

/// `{"ackIndex":"<index + rows>"}` for an `UpdateLog` body, or null when it is none.
fn ackFor(body: []const u8) ?[]u8 {
    const Req = struct { index: ?[]const u8 = null, rows: []const std.json.Value = &.{} };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const q = std.json.parseFromSliceLeaky(Req, arena.allocator(), body, .{ .ignore_unknown_fields = true }) catch return null;
    const index = if (q.index) |i| std.fmt.parseInt(i64, i, 10) catch return null else 0;
    return std.fmt.allocPrint(gpa, "{{\"ackIndex\":\"{d}\"}}", .{index + (std.math.cast(i64, q.rows.len) orelse return null)}) catch null;
}

fn connect(port: u16) !Io.net.Stream {
    const addr = try Io.net.IpAddress.parse("127.0.0.1", port);
    return addr.connect(std.testing.io, .{ .mode = .stream });
}

const prefix = "/api/actions/runner.v1.RunnerService/";
const api_prefix = "/api/v1/";

fn answer(s: *Server, conn: Io.net.Stream) Outcome {
    const io = std.testing.io;
    var rb: [4096]u8 = undefined;
    var r = conn.reader(io, &rb);
    const first = r.interface.takeDelimiterInclusive('\n') catch return .close;
    var parts = std.mem.tokenizeAny(u8, first, " \r\n");
    const verb = parts.next() orelse return .close;
    const path = parts.next() orelse return .close;
    if (std.mem.eql(u8, path, "/quit")) return .quit;

    var uuid: []const u8 = "";
    var token: []const u8 = "";
    var content_type: []const u8 = "";
    var version: []const u8 = "";
    var request_key: []const u8 = "";
    var authorization: []const u8 = "";
    var body_len: usize = 0;
    var strings: std.ArrayList([]const u8) = .empty;
    defer {
        for (strings.items) |h| gpa.free(h);
        strings.deinit(gpa);
    }
    while (true) {
        const line = r.interface.takeDelimiterInclusive('\n') catch return .close;
        const header = std.mem.trimEnd(u8, line, "\r\n");
        if (header.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
        const name = header[0..colon];
        const value = gpa.dupe(u8, std.mem.trim(u8, header[colon + 1 ..], " ")) catch return .close;
        strings.append(gpa, value) catch return .close;
        if (std.ascii.eqlIgnoreCase(name, "x-runner-uuid")) uuid = value;
        if (std.ascii.eqlIgnoreCase(name, "x-runner-token")) token = value;
        if (std.ascii.eqlIgnoreCase(name, "content-type")) content_type = value;
        if (std.ascii.eqlIgnoreCase(name, "connect-protocol-version")) version = value;
        if (std.ascii.eqlIgnoreCase(name, "x-runner-request-key")) request_key = value;
        if (std.ascii.eqlIgnoreCase(name, "authorization")) authorization = value;
        if (std.ascii.eqlIgnoreCase(name, "content-length"))
            body_len = std.fmt.parseInt(usize, value, 10) catch 0;
    }
    const body = gpa.alloc(u8, body_len) catch return .close;
    defer gpa.free(body);
    r.interface.readSliceAll(body) catch return .close;

    var method: []const u8 = "";
    if (std.mem.startsWith(u8, path, prefix)) method = path[prefix.len..];
    if (std.mem.startsWith(u8, path, api_prefix)) method = path[api_prefix.len..];

    s.mu.lockUncancelable(io);
    s.calls.append(gpa, .{
        .method = gpa.dupe(u8, method) catch @panic("oom"),
        .verb = gpa.dupe(u8, verb) catch @panic("oom"),
        .uuid = gpa.dupe(u8, uuid) catch @panic("oom"),
        .token = gpa.dupe(u8, token) catch @panic("oom"),
        .content_type = gpa.dupe(u8, content_type) catch @panic("oom"),
        .connect_version = gpa.dupe(u8, version) catch @panic("oom"),
        .request_key = gpa.dupe(u8, request_key) catch @panic("oom"),
        .authorization = gpa.dupe(u8, authorization) catch @panic("oom"),
        .body = gpa.dupe(u8, body) catch @panic("oom"),
    }) catch @panic("oom");
    var status: []const u8 = default_status;
    var out_body: []const u8 = "{\"code\":\"unimplemented\",\"message\":\"no such method\"}";
    var silent = false;
    var lost = false;
    for (s.replies.items) |*rep| {
        if (rep.used or !std.mem.eql(u8, rep.method, method)) continue;
        rep.used = true;
        status = rep.status;
        out_body = rep.body;
        silent = rep.silent;
        lost = rep.lost;
        if (lost and request_key.len > 0) s.kept.append(gpa, .{
            .key = gpa.dupe(u8, request_key) catch @panic("oom"),
            .body = gpa.dupe(u8, rep.body) catch @panic("oom"),
        }) catch @panic("oom");
        break;
    } else if (request_key.len > 0) for (s.kept.items) |k| if (std.mem.eql(u8, k.key, request_key)) {
        status = "200 OK";
        out_body = k.body;
        break;
    };
    var echoed: ?[]u8 = null;
    defer if (echoed) |e| gpa.free(e);
    if (status.ptr == default_status.ptr) {
        for (s.always.items) |rep| if (std.mem.eql(u8, rep.method, method)) {
            status = rep.status;
            out_body = rep.body;
            break;
        };
        if (s.echo_acks and std.mem.eql(u8, method, "UpdateLog")) {
            echoed = ackFor(body);
            if (echoed) |e| {
                status = "200 OK";
                out_body = e;
            }
        }
    }
    // Copied out: the queue may grow (and move) once the lock is let go.
    const status_copy = gpa.dupe(u8, status) catch @panic("oom");
    const body_copy = gpa.dupe(u8, out_body) catch @panic("oom");
    s.mu.unlock(io);
    defer gpa.free(status_copy);
    defer gpa.free(body_copy);
    if (silent) return .hold;
    if (lost) return .close;

    var wb: [1024]u8 = undefined;
    var w = conn.writer(io, &wb);
    const out = &w.interface;
    out.print("HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{
        status_copy,
        body_copy.len,
        body_copy,
    }) catch return .close;
    out.flush() catch return .close;
    return .close;
}
