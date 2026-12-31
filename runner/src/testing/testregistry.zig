//! A registry for the pull's tests, on 127.0.0.1 and an ephemeral port: the distribution API's
//! manifests and blobs for one repository, behind token auth as Docker Hub's (a 401 naming a
//! realm, a token for the right Basic credentials), and one blob redirected to another host
//! ("localhost"), which must not see the token. Requests are answered from `routes`.
//!
//!   /token?...                     {"token":"tok"}, given `Basic user:pass` when `private`
//!   /v2/<repo>/manifests/<ref>     the route's, given `Bearer tok` (401 with the challenge without)
//!   /v2/<repo>/blobs/<digest>      the same; a route with `redirect` answers 307 to /cdn/...
//!   /cdn/<digest>                  the blob, on any host; 400 when it comes with an Authorization
//!
//! Every request is counted in `Server.requests`, every connection in `Server.connections`.
//!
//! Each connection is closed once its request is answered. Normally the answer says so
//! (`Connection: close`); with `Server.stale` it does not, so the client keeps the connection for
//! its next request and finds it closed, as a connection Docker Hub closed after a minute idle
//! is found; with `Server.mute`, no request is ever answered.

comptime {
    @import("only.zig").tests();
}

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const layer = @import("../native/oci/layer.zig");
const Landing = @import("../native/oci/landing.zig");

const Allocator = std.mem.Allocator;
const Sha256 = @import("../sha256.zig").Sha256;

pub const Route = struct {
    path: []const u8,
    body: []const u8,
    content_type: []const u8 = "application/octet-stream",
    /// Served from /cdn/<this> on "localhost" instead.
    redirect: bool = false,
    /// Only this many bytes of the body are sent, whole length declared, and the connection closed.
    cut_at: ?usize = null,
    /// The body's first `after` bytes are sent, and the rest once `go` is set.
    hold: ?struct { after: usize, go: *std.Io.Event } = null,
};

pub const Server = struct {
    listener: Io.net.Server = undefined,
    port: u16 = 0,
    thread: std.Thread = undefined,
    routes: []const Route = &.{},
    /// Token auth on the API, with these Basic credentials for the token.
    private: bool = false,
    /// The `Authorization` the token service takes: `user:pass` unless set.
    basic: []const u8 = "Basic dXNlcjpwYXNz",
    /// Requests that came with `Basic` credentials anywhere but the token service.
    basic_elsewhere: std.atomic.Value(u32) = .init(0),
    /// Answers as if the connection were kept, then closes it.
    stale: bool = false,
    /// Closes every connection once its request is read, without answering it.
    mute: std.atomic.Value(bool) = .init(false),
    /// Routes swapped in while it runs (`setRoutes`); `routes` until then.
    moved: std.atomic.Value(?*const []const Route) = .init(null),
    /// How many token requests are answered with a reset, as a socket closed with the request
    /// unread answers one.
    resets: std.atomic.Value(u32) = .init(0),
    /// How many manifest requests are answered `429 Too Many Requests`, `Retry-After: 1`.
    limited: std.atomic.Value(u32) = .init(0),
    /// When not 0, every manifest request is answered with this status (401, 403, 503, ...).
    refuse: std.atomic.Value(u32) = .init(0),
    /// The same for manifest requests that are not a HEAD.
    refuse_get: std.atomic.Value(u32) = .init(0),
    /// The same for manifest HEADs alone.
    refuse_head: std.atomic.Value(u32) = .init(0),
    requests: std.atomic.Value(u32) = .init(0),
    /// Of `requests`, the HEADs (a tag's digest asked for, not its manifest).
    heads: std.atomic.Value(u32) = .init(0),
    connections: std.atomic.Value(u32) = .init(0),

    /// What a request is answered from: the routes, or those swapped in after the start.
    fn current(s: *const Server) []const Route {
        return if (s.moved.load(.acquire)) |m| m.* else s.routes;
    }

    /// Answers from `routes` from now on; the slice must outlive the server.
    fn setRoutes(s: *Server, routes: *const []const Route) void {
        s.moved.store(routes, .release);
    }

    pub fn start(s: *Server) !void {
        const io = std.testing.io;
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.listener = try addr.listen(io, .{ .reuse_address = true });
        s.port = s.listener.socket.address.getPort();
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    pub fn stop(s: *Server) void {
        const io = std.testing.io;
        if (Io.net.IpAddress.parse("127.0.0.1", s.port)) |addr| {
            if (addr.connect(io, .{ .mode = .stream })) |conn| {
                var wb: [64]u8 = undefined;
                var w = conn.writer(io, &wb);
                w.interface.writeAll("GET /quit HTTP/1.1\r\nHost: x\r\n\r\n") catch {};
                w.interface.flush() catch {};
                conn.close(io);
            } else |_| {}
        } else |_| {}
        s.thread.join();
        s.listener.deinit(io);
    }

    /// `127.0.0.1:<port>/<repo>:<tag>`.
    pub fn image(s: *const Server, a: Allocator, repo_tag: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "127.0.0.1:{d}/{s}", .{ s.port, repo_tag });
    }

    fn serve(s: *Server) void {
        while (true) {
            const conn = s.listener.accept(std.testing.io) catch return;
            _ = s.connections.fetchAdd(1, .acq_rel);
            const quit = answer(s, conn);
            conn.close(std.testing.io);
            if (quit) return;
        }
    }
};

/// Whether the request being answered on this thread is a HEAD: its answer has no body.
threadlocal var head_request: bool = false;

/// One request (the client may keep the connection: each is answered and then it is closed, with
/// `Connection: close`). True for /quit.
fn answer(s: *Server, conn: Io.net.Stream) bool {
    const io = std.testing.io;
    var rb: [8192]u8 = undefined;
    var r = conn.reader(io, &rb);
    const first = r.interface.takeDelimiterInclusive('\n') catch return false;
    var parts = std.mem.tokenizeAny(u8, first, " \r\n");
    head_request = std.mem.eql(u8, parts.next() orelse "", "HEAD");
    var path_buf: [1024]u8 = undefined;
    const raw_path = parts.next() orelse return false;
    if (raw_path.len > path_buf.len) return false;
    @memcpy(path_buf[0..raw_path.len], raw_path);
    const path = path_buf[0..raw_path.len];
    var auth_buf: [2048]u8 = undefined;
    var auth: []const u8 = "";
    var host_buf: [128]u8 = undefined;
    var host: []const u8 = "";
    while (true) {
        const line = r.interface.takeDelimiterInclusive('\n') catch return false;
        const header = std.mem.trimEnd(u8, line, "\r\n");
        if (header.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
        const value = std.mem.trim(u8, header[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(header[0..colon], "authorization") and value.len <= auth_buf.len) {
            @memcpy(auth_buf[0..value.len], value);
            auth = auth_buf[0..value.len];
        }
        if (std.ascii.eqlIgnoreCase(header[0..colon], "host") and value.len <= host_buf.len) {
            @memcpy(host_buf[0..value.len], value);
            host = host_buf[0..value.len];
        }
    }
    if (std.mem.eql(u8, path, "/quit")) return true;
    _ = s.requests.fetchAdd(1, .acq_rel);
    if (std.mem.startsWith(u8, auth, "Basic ") and !std.mem.startsWith(u8, path, "/token"))
        _ = s.basic_elsewhere.fetchAdd(1, .acq_rel);
    if (head_request) _ = s.heads.fetchAdd(1, .acq_rel);
    if (s.mute.load(.acquire)) return false;
    if (std.mem.startsWith(u8, path, "/token?") and s.resets.load(.acquire) > 0) {
        _ = s.resets.fetchSub(1, .acq_rel);
        // No lingering: the close sends a reset, not an end of stream.
        const linger: std.os.linux.linger = .{ .onoff = 1, .linger = 0 };
        std.posix.setsockopt(conn.socket.handle, std.os.linux.SOL.SOCKET, std.os.linux.SO.LINGER, std.mem.asBytes(&linger)) catch return false;
        return false;
    }
    var wb: [64 * 1024]u8 = undefined;
    var w = conn.writer(io, &wb);
    const out = &w.interface;
    var hb: [256]u8 = undefined;

    if (std.mem.startsWith(u8, path, "/token?")) {
        if (s.private and !std.mem.eql(u8, auth, s.basic))
            return respond(s, out, "401 Unauthorized", "", "text/plain", "bad credentials");
        return respond(s, out, "200 OK", "", "application/json", "{\"token\":\"tok\"}");
    }
    if (std.mem.startsWith(u8, path, "/cdn/")) {
        if (auth.len > 0) return respond(s, out, "400 Bad Request", "", "text/plain", "credentials sent to the CDN");
        for (s.current()) |rt| if (rt.redirect and std.mem.endsWith(u8, rt.path, path["/cdn/".len..]))
            return respond(s, out, "200 OK", "", rt.content_type, rt.body);
        return respond(s, out, "404 Not Found", "", "text/plain", "");
    }
    if (std.mem.startsWith(u8, path, "/v2/")) {
        if (s.private and !std.mem.eql(u8, auth, "Bearer tok")) {
            const ch = std.fmt.bufPrint(&hb, "WWW-Authenticate: Bearer realm=\"http://127.0.0.1:{d}/token\",service=\"test\"\r\n", .{s.port}) catch return false;
            return respond(s, out, "401 Unauthorized", ch, "application/json", "{\"errors\":[{\"code\":\"UNAUTHORIZED\"}]}");
        }
        if (std.mem.indexOf(u8, path, "/manifests/") != null and s.limited.load(.acquire) > 0) {
            _ = s.limited.fetchSub(1, .acq_rel);
            return respond(s, out, "429 Too Many Requests", "Retry-After: 1\r\n", "application/json", "{\"errors\":[{\"code\":\"TOOMANYREQUESTS\"}]}");
        }
        const refused = if (s.refuse.load(.acquire) != 0) s.refuse.load(.acquire) else if (!head_request) s.refuse_get.load(.acquire) else s.refuse_head.load(.acquire);
        if (std.mem.indexOf(u8, path, "/manifests/") != null and refused != 0) {
            var sb: [32]u8 = undefined;
            const line = std.fmt.bufPrint(&sb, "{d} Refused", .{refused}) catch return false;
            return respond(s, out, line, "", "application/json", "{\"errors\":[]}");
        }
        for (s.current()) |rt| if (std.mem.eql(u8, rt.path, path)) {
            if (rt.redirect) {
                const digest = path[std.mem.lastIndexOfScalar(u8, path, '/').? + 1 ..];
                const loc = std.fmt.bufPrint(&hb, "Location: http://localhost:{d}/cdn/{s}\r\n", .{ s.port, digest }) catch return false;
                return respond(s, out, "307 Temporary Redirect", loc, "text/plain", "");
            }
            if (rt.cut_at) |n| {
                out.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ rt.content_type, rt.body.len }) catch return false;
                out.writeAll(rt.body[0..n]) catch return false;
                out.flush() catch return false;
                return false;
            }
            if (rt.hold) |h| {
                out.print("HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ rt.content_type, rt.body.len }) catch return false;
                out.writeAll(rt.body[0..h.after]) catch return false;
                out.flush() catch return false;
                h.go.waitUncancelable(std.testing.io);
                out.writeAll(rt.body[h.after..]) catch return false;
                out.flush() catch return false;
                return false;
            }
            if (head_request) {
                const dg = digestOf(std.heap.page_allocator, rt.body) catch return false;
                defer std.heap.page_allocator.free(dg);
                const extra = std.fmt.bufPrint(&hb, "Docker-Content-Digest: {s}\r\n", .{dg}) catch return false;
                return respond(s, out, "200 OK", extra, rt.content_type, rt.body);
            }
            return respond(s, out, "200 OK", "", rt.content_type, rt.body);
        };
        return respond(s, out, "404 Not Found", "", "application/json", "{\"errors\":[{\"code\":\"MANIFEST_UNKNOWN\"}]}");
    }
    return respond(s, out, "404 Not Found", "", "text/plain", "");
}

fn respond(s: *const Server, out: *Io.Writer, status: []const u8, extra: []const u8, ct: []const u8, body: []const u8) bool {
    const close: []const u8 = if (s.stale) "" else "Connection: close\r\n";
    out.print("HTTP/1.1 {s}\r\n{s}Content-Type: {s}\r\nContent-Length: {d}\r\n{s}\r\n", .{
        status, extra, ct, body.len, close,
    }) catch return false;
    if (!head_request) out.writeAll(body) catch return false;
    out.flush() catch {};
    return false;
}

/// `sha256:<hex>` of `bytes`.
pub fn digestOf(a: Allocator, bytes: []const u8) ![]const u8 {
    var sum: [32]u8 = undefined;
    Sha256.hash(bytes, &sum, .{});
    return std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
}

/// The digest of a layer once decompressed (its diff id).
fn diffIdOf(a: Allocator, blob: []const u8) ![]const u8 {
    var in: Io.Reader = .fixed(blob);
    var out: Io.Writer.Allocating = .init(a);
    if (std.mem.startsWith(u8, blob, "\x1f\x8b")) {
        const window = try a.alloc(u8, std.compress.flate.max_window_len);
        var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
        _ = try d.reader.streamRemaining(&out.writer);
    } else if (std.mem.startsWith(u8, blob, "\x28\xb5\x2f\xfd")) {
        const window = try a.alloc(u8, std.compress.zstd.default_window_len + std.compress.zstd.block_size_max);
        var d: std.compress.zstd.Decompress = .init(&in, window, .{});
        _ = try d.reader.streamRemaining(&out.writer);
    } else return digestOf(a, blob);
    return digestOf(a, out.written());
}

/// An image of `layers` (blobs as stored) with `env`, as routes for repository `repo` under tag
/// `tag`: an index (with an attestation, for every platform the pull may ask for) pointing at
/// one manifest. `redirect_first` sends the first layer's blob through the CDN redirect.
const TestImage = struct {
    routes: []const Route,
    /// The index's digest (what the tag resolves to) and the manifest's (the image's key).
    index: []const u8,
    manifest: []const u8,
};

pub fn testImage(a: Allocator, repo: []const u8, tag: []const u8, layers: []const []const u8, env: []const u8, redirect_first: bool) !TestImage {
    var routes: std.ArrayList(Route) = .empty;
    var diff_ids: std.ArrayList(u8) = .empty;
    var descs: std.ArrayList(u8) = .empty;
    for (layers, 0..) |l, i| {
        const d = try digestOf(a, l);
        if (i > 0) {
            try diff_ids.append(a, ',');
            try descs.append(a, ',');
        }
        try diff_ids.print(a, "\"{s}\"", .{try diffIdOf(a, l)});
        try descs.print(a, "{{\"mediaType\":\"application/vnd.oci.image.layer.v1.tar+gzip\",\"digest\":\"{s}\",\"size\":{d}}}", .{ d, l.len });
        try routes.append(a, .{ .path = try std.fmt.allocPrint(a, "/v2/{s}/blobs/{s}", .{ repo, d }), .body = l, .redirect = redirect_first and i == 0 });
    }
    const config = try std.fmt.allocPrint(a, "{{\"architecture\":\"amd64\",\"os\":\"linux\",\"config\":{{\"Env\":[{s}],\"User\":\"\"}},\"rootfs\":{{\"type\":\"layers\",\"diff_ids\":[{s}]}}}}", .{ env, diff_ids.items });
    const config_digest = try digestOf(a, config);
    try routes.append(a, .{ .path = try std.fmt.allocPrint(a, "/v2/{s}/blobs/{s}", .{ repo, config_digest }), .body = config });
    const manifest = try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.manifest.v1+json\",\"config\":{{\"mediaType\":\"application/vnd.oci.image.config.v1+json\",\"digest\":\"{s}\",\"size\":{d}}},\"layers\":[{s}]}}", .{ config_digest, config.len, descs.items });
    const manifest_digest = try digestOf(a, manifest);
    const mt = "application/vnd.oci.image.manifest.v1+json";
    try routes.append(a, .{ .path = try std.fmt.allocPrint(a, "/v2/{s}/manifests/{s}", .{ repo, manifest_digest }), .body = manifest, .content_type = mt });
    var entries: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "\"amd64\"", "\"arm64\",\"variant\":\"v8\"" }) |arch| {
        try entries.print(a, "{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d},\"platform\":{{\"architecture\":{s},\"os\":\"linux\"}}}},", .{ mt, manifest_digest, manifest.len, arch });
    }
    try entries.print(a, "{{\"mediaType\":\"{s}\",\"digest\":\"sha256:{s}\",\"size\":1,\"platform\":{{\"architecture\":\"unknown\",\"os\":\"unknown\"}}}}", .{ mt, layer.repeat('0', 64) });
    const index = try std.fmt.allocPrint(a, "{{\"schemaVersion\":2,\"mediaType\":\"application/vnd.oci.image.index.v1+json\",\"manifests\":[{s}]}}", .{entries.items});
    const index_digest = try digestOf(a, index);
    const it = "application/vnd.oci.image.index.v1+json";
    try routes.append(a, .{ .path = try std.fmt.allocPrint(a, "/v2/{s}/manifests/{s}", .{ repo, tag }), .body = index, .content_type = it });
    try routes.append(a, .{ .path = try std.fmt.allocPrint(a, "/v2/{s}/manifests/{s}", .{ repo, index_digest }), .body = index, .content_type = it });
    return .{ .routes = routes.items, .index = index_digest, .manifest = manifest_digest };
}

// --- a registry for the push's tests ---

/// A registry the push's tests push to, on 127.0.0.1 and an ephemeral port: the distribution API's
/// blob uploads (`POST`, `PATCH`, `PUT ?digest=`, a mount's `?mount=&from=`), blob `HEAD`s and
/// `GET`s, and manifests by tag and by digest, kept in memory per repository; behind token auth as
/// `Server`'s when `private` (a 401 naming the realm, a token for `user:pass` as Basic or for the
/// identity token `idtok` by a refresh grant). What it is asked is counted; the scopes a token was
/// asked for are kept (`scopes`), and so is every request's head (`heads_seen`), for the tests that
/// look for credentials where they must not be.
///
/// An upload is checked as a registry checks it: the bytes must hash to `digest=`, a chunk's
/// `Content-Range` must start where the upload is, and a manifest must name only blobs the
/// repository has. `deny` refuses every upload session with `403` and the registry's error format;
/// `hold` keeps every upload's `PATCH` or `PUT` unanswered until the client goes away (a cancel),
/// with `holding` set once one is held.
pub const PushRegistry = struct {
    listener: Io.net.Server = undefined,
    port: u16 = 0,
    thread: std.Thread = undefined,
    private: bool = false,
    /// A mount from another repository is refused with an upload session (`202`), as a registry
    /// that will not mount answers.
    no_mount: bool = false,
    deny: std.atomic.Value(bool) = .init(false),
    hold: std.atomic.Value(bool) = .init(false),
    holding: std.atomic.Value(bool) = .init(false),
    tokens: std.atomic.Value(u32) = .init(0),
    blob_heads: std.atomic.Value(u32) = .init(0),
    mounts: std.atomic.Value(u32) = .init(0),
    sessions: std.atomic.Value(u32) = .init(0),
    patches: std.atomic.Value(u32) = .init(0),
    puts: std.atomic.Value(u32) = .init(0),
    manifests_put: std.atomic.Value(u32) = .init(0),
    unauthorized: std.atomic.Value(u32) = .init(0),

    /// What it holds, and what it saw; behind `mu` (the tests read it from their own thread).
    mu: std.atomic.Mutex = .unlocked,
    mem: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// `<repo> <digest>` to the blob's bytes; `<repo> <reference>` to a manifest's.
    blobs: std.StringHashMapUnmanaged([]const u8) = .empty,
    manifests: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// An upload session's id to its repository and its bytes so far.
    uploads: std.StringHashMapUnmanaged(Upload) = .empty,
    next_upload: u32 = 0,
    scopes: std.ArrayList(u8) = .empty,
    heads_seen: std.ArrayList(u8) = .empty,

    const Upload = struct { repo: []const u8, bytes: std.ArrayList(u8) = .empty };

    pub fn start(s: *PushRegistry) !void {
        const io = std.testing.io;
        const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
        s.listener = try addr.listen(io, .{ .reuse_address = true });
        s.port = s.listener.socket.address.getPort();
        s.thread = try std.Thread.spawn(.{}, serve, .{s});
    }

    pub fn stop(s: *PushRegistry) void {
        const io = std.testing.io;
        s.hold.store(false, .release);
        // Without it the thread is never joined, and the test hangs: said, for whoever looks.
        sendQuit(s.port) catch |e| std.debug.print("push registry: /quit not sent: {t}\n", .{e});
        s.thread.join();
        s.listener.deinit(io);
        s.mem.deinit();
    }

    fn sendQuit(port: u16) !void {
        const io = std.testing.io;
        const conn = try (try Io.net.IpAddress.parse("127.0.0.1", port)).connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var wb: [64]u8 = undefined;
        var w = conn.writer(io, &wb);
        try w.interface.writeAll("GET /quit HTTP/1.1\r\nHost: x\r\n\r\n");
        try w.interface.flush();
    }

    /// `127.0.0.1:<port>/<repo>:<tag>`.
    pub fn image(s: *const PushRegistry, a: Allocator, repo_tag: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "127.0.0.1:{d}/{s}", .{ s.port, repo_tag });
    }

    /// Puts a blob in `repo`, as an earlier push would have.
    pub fn seed(s: *PushRegistry, repo: []const u8, bytes: []const u8) !void {
        s.lock();
        defer s.mu.unlock();
        const a = s.mem.allocator();
        const digest = try digestOf(a, bytes);
        try s.blobs.put(a, try std.fmt.allocPrint(a, "{s} {s}", .{ repo, digest }), try a.dupe(u8, bytes));
    }

    /// The blob `digest` of `repo`, copied into `a`, or null.
    pub fn blob(s: *PushRegistry, a: Allocator, repo: []const u8, digest: []const u8) !?[]const u8 {
        s.lock();
        defer s.mu.unlock();
        var kb: [512]u8 = undefined;
        const got = s.blobs.get(try std.fmt.bufPrint(&kb, "{s} {s}", .{ repo, digest })) orelse return null;
        return try a.dupe(u8, got);
    }

    /// The manifest `reference` (a tag or a digest) of `repo`, copied into `a`, or null.
    pub fn manifest(s: *PushRegistry, a: Allocator, repo: []const u8, reference: []const u8) !?[]const u8 {
        s.lock();
        defer s.mu.unlock();
        var kb: [512]u8 = undefined;
        const got = s.manifests.get(try std.fmt.bufPrint(&kb, "{s} {s}", .{ repo, reference })) orelse return null;
        return try a.dupe(u8, got);
    }

    /// What it saw, copied into `a`: the scopes tokens were asked for, and every request's head.
    pub fn seen(s: *PushRegistry, a: Allocator) ![2][]const u8 {
        s.lock();
        defer s.mu.unlock();
        return .{ try a.dupe(u8, s.scopes.items), try a.dupe(u8, s.heads_seen.items) };
    }

    fn lock(s: *PushRegistry) void {
        while (!s.mu.tryLock()) std.atomic.spinLoopHint();
    }

    fn serve(s: *PushRegistry) void {
        while (true) {
            const conn = s.listener.accept(std.testing.io) catch return;
            const quit = s.answer(conn) catch false;
            conn.close(std.testing.io);
            if (quit) return;
        }
    }

    /// One request; true for /quit.
    fn answer(s: *PushRegistry, conn: Io.net.Stream) !bool {
        const io = std.testing.io;
        var rb: [16 * 1024]u8 = undefined;
        var r = conn.reader(io, &rb);
        var wb: [16 * 1024]u8 = undefined;
        var w = conn.writer(io, &wb);
        const out = &w.interface;
        var scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer scratch.deinit();
        const a = scratch.allocator();

        const first = try a.dupe(u8, try r.interface.takeDelimiterInclusive('\n'));
        var parts = std.mem.tokenizeAny(u8, first, " \r\n");
        const method = parts.next() orelse return false;
        const target = parts.next() orelse return false;
        var auth: []const u8 = "";
        var length: usize = 0;
        var range: []const u8 = "";
        var head_text: std.ArrayList(u8) = .empty;
        try head_text.appendSlice(a, first);
        while (true) {
            const line = try r.interface.takeDelimiterInclusive('\n');
            try head_text.appendSlice(a, line);
            const header = std.mem.trimEnd(u8, line, "\r\n");
            if (header.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, header, ':') orelse continue;
            const name = header[0..colon];
            const value = std.mem.trim(u8, header[colon + 1 ..], " ");
            if (std.ascii.eqlIgnoreCase(name, "authorization")) auth = try a.dupe(u8, value);
            if (std.ascii.eqlIgnoreCase(name, "content-length")) length = try std.fmt.parseInt(usize, value, 10);
            if (std.ascii.eqlIgnoreCase(name, "content-range")) range = try a.dupe(u8, value);
        }
        if (std.mem.eql(u8, target, "/quit")) return true;
        {
            s.lock();
            defer s.mu.unlock();
            try s.heads_seen.appendSlice(s.mem.allocator(), head_text.items);
        }
        const is_upload = std.mem.indexOf(u8, target, "/blobs/uploads/") != null;
        if (is_upload and s.hold.load(.acquire) and (std.mem.eql(u8, method, "PUT") or std.mem.eql(u8, method, "PATCH"))) {
            // Held: read whatever comes until the client goes away.
            s.holding.store(true, .release);
            var sink: [4096]u8 = undefined;
            while (s.hold.load(.acquire)) {
                const n = r.interface.readSliceShort(&sink) catch return false;
                if (n == 0) return false;
            }
            return false;
        }
        if (length > 64 << 20) return error.TooLarge;
        const body = try r.interface.readAlloc(a, length);
        const head = std.mem.eql(u8, method, "HEAD");

        if (std.mem.startsWith(u8, target, "/token")) {
            _ = s.tokens.fetchAdd(1, .acq_rel);
            {
                s.lock();
                defer s.mu.unlock();
                const m = s.mem.allocator();
                const q = if (std.mem.indexOfScalar(u8, target, '?')) |i| target[i + 1 ..] else body;
                try s.scopes.appendSlice(m, q);
                try s.scopes.append(m, '\n');
                if (std.mem.eql(u8, method, "POST")) {
                    try s.scopes.appendSlice(m, body);
                    try s.scopes.append(m, '\n');
                }
            }
            const by_password = std.mem.eql(u8, auth, "Basic dXNlcjpwYXNz");
            const by_refresh = std.mem.eql(u8, method, "POST") and std.mem.indexOf(u8, body, "refresh_token=idtok") != null;
            if (s.private and !by_password and !by_refresh)
                return respondPush(out, "401 Unauthorized", "", "text/plain", "bad credentials", false);
            const t = if (by_refresh) "{\"access_token\":\"tok\"}" else "{\"token\":\"tok\"}";
            return respondPush(out, "200 OK", "", "application/json", t, false);
        }
        if (!std.mem.startsWith(u8, target, "/v2/")) return respondPush(out, "404 Not Found", "", "text/plain", "", head);
        if (s.private and !std.mem.eql(u8, auth, "Bearer tok")) {
            _ = s.unauthorized.fetchAdd(1, .acq_rel);
            const ch = try std.fmt.allocPrint(a, "WWW-Authenticate: Bearer realm=\"http://127.0.0.1:{d}/token\",service=\"test\"\r\n", .{s.port});
            return respondPush(out, "401 Unauthorized", ch, "application/json", "{\"errors\":[{\"code\":\"UNAUTHORIZED\",\"message\":\"authentication required\"}]}", head);
        }
        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..path_end];
        const query = target[path_end..];
        if (std.mem.eql(u8, path, "/v2/")) return respondPush(out, "200 OK", "", "application/json", "{}", head);
        s.lock();
        defer s.mu.unlock();
        const m = s.mem.allocator();

        if (std.mem.indexOf(u8, path, "/blobs/uploads/")) |at| {
            const repo = path["/v2/".len..at];
            const id = path[at + "/blobs/uploads/".len ..];
            if (std.mem.eql(u8, method, "POST")) {
                if (s.deny.load(.acquire))
                    return respondPush(out, "403 Forbidden", "", "application/json", "{\"errors\":[{\"code\":\"DENIED\",\"message\":\"requested access to the resource is denied\"}]}", false);
                if (queryParam(query, "mount")) |digest| {
                    _ = s.mounts.fetchAdd(1, .acq_rel);
                    const from = decode(a, queryParam(query, "from") orelse "");
                    if (!s.no_mount) if (s.blobs.get(try std.fmt.allocPrint(a, "{s} {s}", .{ from, decode(a, digest) }))) |bytes| {
                        const d = decode(a, digest);
                        try s.blobs.put(m, try std.fmt.allocPrint(m, "{s} {s}", .{ repo, d }), bytes);
                        const extra = try std.fmt.allocPrint(a, "Location: /v2/{s}/blobs/{s}\r\nDocker-Content-Digest: {s}\r\n", .{ repo, d, d });
                        return respondPush(out, "201 Created", extra, "text/plain", "", false);
                    };
                }
                _ = s.sessions.fetchAdd(1, .acq_rel);
                s.next_upload += 1;
                const new_id = try std.fmt.allocPrint(m, "u{d}", .{s.next_upload});
                try s.uploads.put(m, new_id, .{ .repo = try m.dupe(u8, repo) });
                const extra = try std.fmt.allocPrint(a, "Location: /v2/{s}/blobs/uploads/{s}?_state=s{d}\r\nDocker-Upload-UUID: {s}\r\n", .{ repo, new_id, s.next_upload, new_id });
                return respondPush(out, "202 Accepted", extra, "text/plain", "", false);
            }
            const up = s.uploads.getPtr(id) orelse
                return respondPush(out, "404 Not Found", "", "application/json", "{\"errors\":[{\"code\":\"BLOB_UPLOAD_UNKNOWN\",\"message\":\"blob upload unknown to registry\"}]}", false);
            if (queryParam(query, "_state") == null)
                return respondPush(out, "400 Bad Request", "", "application/json", "{\"errors\":[{\"code\":\"BLOB_UPLOAD_INVALID\",\"message\":\"no state\"}]}", false);
            if (std.mem.eql(u8, method, "PATCH")) {
                _ = s.patches.fetchAdd(1, .acq_rel);
                const dash = std.mem.indexOfScalar(u8, range, '-') orelse 0;
                const from = std.fmt.parseInt(usize, range[0..dash], 10) catch std.math.maxInt(usize);
                if (from != up.bytes.items.len)
                    return respondPush(out, "416 Range Not Satisfiable", "", "application/json", "{\"errors\":[{\"code\":\"BLOB_UPLOAD_INVALID\",\"message\":\"bad range\"}]}", false);
                try up.bytes.appendSlice(m, body);
                const extra = try std.fmt.allocPrint(a, "Location: /v2/{s}/blobs/uploads/{s}?_state=p{d}\r\nRange: 0-{d}\r\n", .{ repo, id, up.bytes.items.len, up.bytes.items.len -| 1 });
                return respondPush(out, "202 Accepted", extra, "text/plain", "", false);
            }
            if (std.mem.eql(u8, method, "PUT")) {
                _ = s.puts.fetchAdd(1, .acq_rel);
                try up.bytes.appendSlice(m, body);
                const want = decode(a, queryParam(query, "digest") orelse "");
                const got = try digestOf(a, up.bytes.items);
                if (!std.mem.eql(u8, want, got))
                    return respondPush(out, "400 Bad Request", "", "application/json", "{\"errors\":[{\"code\":\"DIGEST_INVALID\",\"message\":\"provided digest did not match uploaded content\"}]}", false);
                try s.blobs.put(m, try std.fmt.allocPrint(m, "{s} {s}", .{ repo, got }), up.bytes.items);
                _ = s.uploads.remove(id);
                const extra = try std.fmt.allocPrint(a, "Location: /v2/{s}/blobs/{s}\r\nDocker-Content-Digest: {s}\r\n", .{ repo, got, got });
                return respondPush(out, "201 Created", extra, "text/plain", "", false);
            }
            return respondPush(out, "405 Method Not Allowed", "", "text/plain", "", head);
        }
        if (std.mem.indexOf(u8, path, "/blobs/")) |at| {
            const repo = path["/v2/".len..at];
            const digest = path[at + "/blobs/".len ..];
            if (head) _ = s.blob_heads.fetchAdd(1, .acq_rel);
            const bytes = s.blobs.get(try std.fmt.allocPrint(a, "{s} {s}", .{ repo, digest })) orelse
                return respondPush(out, "404 Not Found", "", "application/json", "{\"errors\":[{\"code\":\"BLOB_UNKNOWN\",\"message\":\"blob unknown to registry\"}]}", head);
            const extra = try std.fmt.allocPrint(a, "Docker-Content-Digest: {s}\r\n", .{digest});
            return respondPush(out, "200 OK", extra, "application/octet-stream", bytes, head);
        }
        if (std.mem.indexOf(u8, path, "/manifests/")) |at| {
            const repo = path["/v2/".len..at];
            const reference = path[at + "/manifests/".len ..];
            if (std.mem.eql(u8, method, "PUT")) {
                _ = s.manifests_put.fetchAdd(1, .acq_rel);
                // Every blob it names must be in the repository; every manifest an index names, too.
                const Desc = struct { digest: []const u8 };
                const invalid = "{\"errors\":[{\"code\":\"MANIFEST_INVALID\",\"message\":\"manifest invalid\"}]}";
                const Index = struct { manifests: []const Desc };
                if (std.json.parseFromSliceLeaky(Index, a, body, .{ .ignore_unknown_fields = true })) |index| {
                    for (index.manifests) |d| if (s.manifests.get(try std.fmt.allocPrint(a, "{s} {s}", .{ repo, d.digest })) == null)
                        return respondPush(out, "400 Bad Request", "", "application/json", "{\"errors\":[{\"code\":\"MANIFEST_UNKNOWN\",\"message\":\"manifest unknown\"}]}", false);
                } else |_| {
                    const Doc = struct { config: Desc, layers: []const Desc };
                    const doc = std.json.parseFromSliceLeaky(Doc, a, body, .{ .ignore_unknown_fields = true }) catch
                        return respondPush(out, "400 Bad Request", "", "application/json", invalid, false);
                    for ([_][]const Desc{ &.{doc.config}, doc.layers }) |list| for (list) |d| {
                        if (s.blobs.get(try std.fmt.allocPrint(a, "{s} {s}", .{ repo, d.digest })) == null)
                            return respondPush(out, "400 Bad Request", "", "application/json", "{\"errors\":[{\"code\":\"MANIFEST_BLOB_UNKNOWN\",\"message\":\"blob unknown to registry\"}]}", false);
                    };
                }
                const digest = try digestOf(m, body);
                const kept = try m.dupe(u8, body);
                try s.manifests.put(m, try std.fmt.allocPrint(m, "{s} {s}", .{ repo, reference }), kept);
                try s.manifests.put(m, try std.fmt.allocPrint(m, "{s} {s}", .{ repo, digest }), kept);
                const extra = try std.fmt.allocPrint(a, "Location: /v2/{s}/manifests/{s}\r\nDocker-Content-Digest: {s}\r\n", .{ repo, digest, digest });
                return respondPush(out, "201 Created", extra, "text/plain", "", false);
            }
            const bytes = s.manifests.get(try std.fmt.allocPrint(a, "{s} {s}", .{ repo, reference })) orelse
                return respondPush(out, "404 Not Found", "", "application/json", "{\"errors\":[{\"code\":\"MANIFEST_UNKNOWN\",\"message\":\"manifest unknown\"}]}", head);
            const extra = try std.fmt.allocPrint(a, "Docker-Content-Digest: {s}\r\n", .{try digestOf(a, bytes)});
            return respondPush(out, "200 OK", extra, "application/vnd.oci.image.manifest.v1+json", bytes, head);
        }
        return respondPush(out, "404 Not Found", "", "text/plain", "", head);
    }

    fn queryParam(query: []const u8, name: []const u8) ?[]const u8 {
        var it = std.mem.tokenizeAny(u8, query, "?&");
        while (it.next()) |kv| {
            const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
            if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
        }
        return null;
    }

    /// `%3A` and `%2F` back to `:` and `/`, the escapes a digest and a repository have.
    fn decode(a: Allocator, v: []const u8) []const u8 {
        const colon = std.mem.replaceOwned(u8, a, v, "%3A", ":") catch return v;
        return std.mem.replaceOwned(u8, a, colon, "%2F", "/") catch colon;
    }
};

fn respondPush(out: *Io.Writer, status: []const u8, extra: []const u8, ct: []const u8, body: []const u8, head: bool) !bool {
    try out.print("HTTP/1.1 {s}\r\n{s}Content-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{
        status, extra, ct, body.len,
    });
    if (!head) try out.writeAll(body);
    try out.flush();
    return false;
}

// --- the pull's tests ---

const image = @import("../native/oci/image.zig");
const net_client = @import("../net_client.zig");
const registry_api = @import("../native/oci/registry.zig");
const Store = @import("../native/oci/Store.zig");
const testing = std.testing;

test "native oci pull: token auth with credentials, an index, gzip and zstd layers, a CDN redirect without the token, and the store's copy after" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "etc/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "etc/marker", .body = "from the image\n" });
    try t.add(.{ .path = "etc/gone", .body = "x" });
    try t.add(.{ .path = "zstd.txt", .body = "replaced by the zstd layer" });
    const base = try t.finish();
    var t2: layer.TestTar = .{ .a = arena };
    try t2.add(.{ .path = "etc/.wh.gone" });
    const wh = try t2.finish();
    const img = try testImage(arena, "test/img", "1", &.{ base, &layer.test_gzip, &layer.test_zstd, wh }, "\"PATH=/usr/bin:/bin\",\"FROM_IMAGE=yes\"", true);

    var server: Server = .{ .routes = img.routes, .private = true };
    try server.start();
    defer server.stop();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };

    // Without credentials: refused, saying why.
    var why: []const u8 = "";
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, io, store, .{ .image = try server.image(arena, "test/img:1"), .owners = false }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "credentials") != null);

    why = "";
    const got = image.pull(arena, testing.allocator, io, store, .{
        .image = try server.image(arena, "test/img:1"),
        .creds = .{ .username = "user", .password = "pass" },
        .owners = false,
    }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    try testing.expectEqualStrings(img.index, got.digest);
    try testing.expectEqualStrings(img.manifest, got.manifest);
    try testing.expect(got.pulled != null);
    try testing.expectEqual(@as(usize, 4), got.pulled.?.layers);
    // Held for whoever pulled it: an eviction's exclusive lock cannot be had until it lets go.
    const held_path = try std.fmt.allocPrint(arena, "{s}.lock", .{std.fs.path.dirname(got.rootfs).?});
    const probe = try std.Io.Dir.cwd().openFile(io, held_path, .{});
    defer probe.close(io);
    try testing.expect(linux.errno(linux.flock(probe.handle, 2 | 4)) != .SUCCESS);
    got.lock.close(io);
    try testing.expect(linux.errno(linux.flock(probe.handle, 2 | 4)) == .SUCCESS);
    _ = linux.flock(probe.handle, 8);
    try testing.expectEqualStrings("FROM_IMAGE=yes", got.env[1]);
    var root = try std.Io.Dir.cwd().openDir(io, got.rootfs, .{});
    defer root.close(io);
    try testing.expectEqualStrings("from the image\n", try root.readFileAlloc(io, "etc/marker", arena, .limited(100)));
    try testing.expectEqualStrings("gzip\n", try root.readFileAlloc(io, "gzip.txt", arena, .limited(100)));
    try testing.expectEqualStrings("zstd\n", try root.readFileAlloc(io, "zstd.txt", arena, .limited(100)));
    try testing.expectError(error.FileNotFound, root.access(io, "etc/gone", .{}));

    // By tag again: the manifest is asked for (a tag moves), the blobs and rootfs are not.
    const before = server.requests.load(.acquire);
    const again = try image.pull(arena, testing.allocator, io, store, .{
        .image = try server.image(arena, "test/img:1"),
        .creds = .{ .username = "user", .password = "pass" },
        .owners = false,
    }, &why);
    try testing.expect(again.pulled == null);
    try testing.expectEqualStrings(got.rootfs, again.rootfs);
    try testing.expect(server.requests.load(.acquire) - before <= 4);
    // Pinned by the index's digest, once seen with the same login: no request at all.
    const pinned = try std.fmt.allocPrint(arena, "{s}@{s}", .{ try server.image(arena, "test/img:1"), img.index });
    const login: registry_api.Credentials = .{ .username = "user", .password = "pass" };
    _ = try image.pull(arena, testing.allocator, io, store, .{ .image = pinned, .creds = login, .owners = false, .tag_ttl_s = 300 }, &why);
    const seen = server.requests.load(.acquire);
    const cached = try image.pull(arena, testing.allocator, io, store, .{ .image = pinned, .creds = login, .owners = false, .tag_ttl_s = 300 }, &why);
    try testing.expectEqual(seen, server.requests.load(.acquire));
    try testing.expectEqualStrings(got.rootfs, cached.rootfs);
    // Without it, the digest is no key to the store's copy: the registry is asked, and refuses.
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, io, store, .{ .image = pinned, .owners = false, .tag_ttl_s = 300 }, &why));
    try testing.expect(server.requests.load(.acquire) > seen);
}

/// No file under `root` has any of `secrets` in its name or its bytes.
pub fn expectNoTrace(arena: Allocator, root: []const u8, secrets: []const []const u8) !void {
    var dir = try std.Io.Dir.cwd().openDir(testing.io, root, .{ .iterate = true });
    defer dir.close(testing.io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var files: usize = 0;
    while (try walker.next(testing.io)) |e| {
        for (secrets) |x| if (std.mem.indexOf(u8, e.path, x) != null) {
            std.debug.print("{s}/{s} is named with a secret\n", .{ root, e.path });
            return error.TestUnexpectedResult;
        };
        if (e.kind != .file) continue;
        const bytes = e.dir.readFileAlloc(testing.io, e.basename, arena, .limited(64 << 20)) catch continue;
        files += 1;
        for (secrets) |x| if (std.mem.indexOf(u8, bytes, x) != null) {
            std.debug.print("{s}/{s} holds a secret\n", .{ root, e.path });
            return error.TestUnexpectedResult;
        };
    }
    // Something was looked at: a store with nothing in it proves nothing.
    try testing.expect(files > 0);
}

/// A token source as a BuildKit session's client is one: it asks the token service with its own
/// login (here, the test's Basic credentials) and hands back the token; `give` false, it fetches
/// none. What it was asked is kept.
const ClientTokens = struct {
    iface: registry_api.TokenSource = .{ .fetchFn = fetch },
    give: bool = true,
    /// Fails as buildx's does when the token service refuses its login.
    fail: bool = false,
    asked: u32 = 0,
    scopes: []const u8 = "",

    fn fetch(src: *registry_api.TokenSource, arena: Allocator, req: registry_api.TokenRequest, why: *[]const u8) anyerror!?[]const u8 {
        const x: *ClientTokens = @fieldParentPtr("iface", src);
        x.asked += 1;
        x.scopes = try std.mem.join(arena, " ", req.scopes);
        if (x.fail) {
            why.* = "failed to fetch oauth token: unexpected status: 401 Unauthorized";
            return error.NoToken;
        }
        if (!x.give) return null;
        return "tok";
    }
};

test "native oci pull: a token from the client's session answers a token challenge, and the credentials go nowhere" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes, .private = true };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    // Credentials the token service would refuse: only the client's token can let the pull in.
    const login: registry_api.Credentials = .{ .username = "user", .password = "not-the-password" };
    var tokens: ClientTokens = .{};
    var why: []const u8 = "";
    const got = try image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .creds = login, .tokens = &tokens.iface, .owners = false }, &why);
    got.lock.close(testing.io);
    try testing.expectEqualStrings(one.index, got.digest);
    try testing.expect(tokens.asked >= 1);
    try testing.expectEqualStrings("repository:test/img:pull", tokens.scopes);
    // The runner sent the credentials nowhere: no Basic at all, at the token service or elsewhere.
    try testing.expectEqual(@as(u32, 0), server.basic_elsewhere.load(.acquire));

    // A source with no token: the token service is asked with the credentials, and refuses them.
    tokens.give = false;
    why = "";
    var fresh = testing.tmpDir(.{});
    defer fresh.cleanup();
    const other: Store = .{ .root = try fresh.dir.realPathFileAlloc(testing.io, ".", arena) };
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, testing.io, other, .{ .image = ref, .creds = login, .tokens = &tokens.iface, .owners = false }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "token service answered HTTP 401") != null);
    try testing.expect(std.mem.indexOf(u8, why, "not-the-password") == null);
    // Asked of the token service alone, never of the registry's API or its blobs' CDN.
    try testing.expectEqual(@as(u32, 0), server.basic_elsewhere.load(.acquire));
    // Nothing in either store holds them, in any file's name or bytes.
    for ([_]Store{ store, other }) |st| try expectNoTrace(arena, st.root, &.{ "not-the-password", "dXNlcjpub3QtdGhlLXBhc3N3b3Jk" });

    // Without credentials, no source is asked: the pull is anonymous, and refused.
    tokens.give = true;
    why = "";
    const asked = tokens.asked;
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, testing.io, other, .{ .image = ref, .tokens = &tokens.iface, .owners = false }, &why));
    try testing.expectEqual(asked, tokens.asked);

    // What a source says when it fails is the pull's reason.
    tokens.fail = true;
    why = "";
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, testing.io, other, .{ .image = ref, .creds = login, .tokens = &tokens.iface, .owners = false }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "the client's token: failed to fetch oauth token") != null);
}

/// An image with one layer at `repo:tag`, on a server whose routes are `routes` (a second image
/// served under the same tag later: a tag that moved).
fn tinyImage(arena: Allocator, repo: []const u8, tag: []const u8, marker: []const u8) !TestImage {
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "marker", .body = marker });
    return testImage(arena, repo, tag, &.{try t.finish()}, "\"A=1\"", false);
}

fn pullTag(arena: Allocator, store: Store, ref: []const u8, ttl: u32, why: *[]const u8) !image.Image {
    return pullStale(arena, store, ref, ttl, null, why);
}

fn pullStale(arena: Allocator, store: Store, ref: []const u8, ttl: u32, max_stale: ?u32, why: *[]const u8) !image.Image {
    const img = try image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .owners = false, .tag_ttl_s = ttl, .tag_max_stale_s = max_stale }, why);
    img.lock.close(testing.io);
    return img;
}

test "native oci pull: a pull that refuses local addresses takes nothing from one, nor the store's image of one, by tag or by digest" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const tag = try server.image(arena, "test/img:t");
    const S = struct {
        fn pull(ar: Allocator, s: Store, ref: []const u8, deny: net_client.Deny, ttl: u32) !image.Image {
            var why: []const u8 = "";
            const got = image.pull(ar, testing.allocator, testing.io, s, .{
                .image = ref,
                .owners = false,
                .deny = deny,
                .tag_ttl_s = ttl,
            }, &why) catch |e| {
                const said = std.mem.indexOf(u8, why, "is on a loopback, link-local") != null;
                return if (e == error.AddressRefused and !said) error.TestUnexpectedResult else e;
            };
            got.lock.close(testing.io);
            return got;
        }
    };
    try testing.expectError(error.AddressRefused, S.pull(arena, store, tag, .local, 300));
    try testing.expectEqual(@as(u32, 0), server.requests.load(.acquire));

    const first = try S.pull(arena, store, tag, .none, 300);
    const pinned = try std.fmt.allocPrint(arena, "{s}@{s}", .{ try server.image(arena, "test/img"), first.digest });
    _ = try S.pull(arena, store, pinned, .none, 300);
    const seen = server.requests.load(.acquire);
    // Fresh, and past its time, when the stored one stands in for a registry with no answer.
    for ([_]u32{ 300, 0 }) |ttl| for ([_][]const u8{ tag, pinned }) |ref|
        try testing.expectError(error.AddressRefused, S.pull(arena, store, ref, .local, ttl));
    try testing.expectEqual(seen, server.requests.load(.acquire));
    _ = try S.pull(arena, store, tag, .none, 300);
    _ = try S.pull(arena, store, pinned, .none, 300);
    try testing.expectEqual(seen, server.requests.load(.acquire));
}

test "native oci pull: a record of a pull that refused local addresses serves every later pull with no request" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const tag = try server.image(arena, "test/img:t");
    var why: []const u8 = "";
    const first = try pullTag(arena, store, tag, 300, &why);
    const pinned = try std.fmt.allocPrint(arena, "{s}@{s}", .{ try server.image(arena, "test/img"), first.digest });
    _ = try pullTag(arena, store, pinned, 300, &why);
    // No registry of a test is anywhere but on the loopback: the records are marked as such a pull
    // marks them.
    const refs = try tmp.dir.openDir(testing.io, "oci/refs", .{ .iterate = true });
    defer refs.close(testing.io);
    var it = refs.iterate();
    var marked: usize = 0;
    while (try it.next(testing.io)) |e| : (marked += 1) {
        const text = try refs.readFileAlloc(testing.io, e.name, arena, .limited(512));
        const line = try std.fmt.allocPrint(arena, "{s} remote", .{std.mem.trimEnd(u8, text, "\n")});
        try refs.writeFile(testing.io, .{ .sub_path = e.name, .data = line });
    }
    try testing.expectEqual(@as(usize, 2), marked);
    const seen = server.requests.load(.acquire);
    for ([_]net_client.Deny{ .local, .none }) |deny| for ([_][]const u8{ tag, pinned }) |ref| {
        const got = try image.pull(arena, testing.allocator, testing.io, store, .{
            .image = ref,
            .owners = false,
            .deny = deny,
            .tag_ttl_s = 300,
        }, &why);
        got.lock.close(testing.io);
    };
    try testing.expectEqual(seen, server.requests.load(.acquire));
}

test "native oci pull: a tag resolved within the TTL costs no request, one past it asks and sees a moved tag" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    const two = try tinyImage(arena, "test/img", "t", "two");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";

    const first = try pullTag(arena, store, ref, 300, &why);
    try testing.expect(first.pulled != null);
    // Five more jobs within the TTL: the registry is not asked.
    const seen = server.requests.load(.acquire);
    for (0..5) |_| {
        const again = try pullTag(arena, store, ref, 300, &why);
        try testing.expectEqualStrings(one.index, again.digest);
        try testing.expectEqualStrings(first.rootfs, again.rootfs);
    }
    try testing.expectEqual(seen, server.requests.load(.acquire));
    // The tag moves; within the TTL it is not seen, past it (here: TTL 0) it is.
    server.setRoutes(&two.routes);
    try testing.expectEqualStrings(one.index, (try pullTag(arena, store, ref, 300, &why)).digest);
    const moved = try pullTag(arena, store, ref, 0, &why);
    try testing.expectEqualStrings(two.index, moved.digest);
    try testing.expect(moved.pulled != null);
    // And the new resolution is what is reused after.
    const after = server.requests.load(.acquire);
    try testing.expectEqualStrings(two.index, (try pullTag(arena, store, ref, 300, &why)).digest);
    try testing.expectEqual(after, server.requests.load(.acquire));
}

/// A job's requests: the registry's count since `since`, as `.{ all, heads }`.
fn since(server: *const Server, before: [2]u32) [2]u32 {
    return .{ server.requests.load(.acquire) - before[0], server.heads.load(.acquire) - before[1] };
}

fn mark(server: *const Server) [2]u32 {
    return .{ server.requests.load(.acquire), server.heads.load(.acquire) };
}

test "native oci pull: requests per job for a cached image, by reference form (#551)" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    const two = try tinyImage(arena, "test/img", "t", "two");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const tag = try server.image(arena, "test/img:t");
    var why: []const u8 = "";

    // The cold pull: manifests and blobs, no HEAD (nothing is known to compare with).
    var m = mark(&server);
    _ = try pullTag(arena, store, tag, 300, &why);
    try testing.expect(since(&server, m)[0] > 1 and since(&server, m)[1] == 0);

    // Within the TTL: 0 requests, however many jobs.
    m = mark(&server);
    for (0..10) |_| _ = try pullTag(arena, store, tag, 300, &why);
    try testing.expectEqual([2]u32{ 0, 0 }, since(&server, m));

    // Past the TTL: one HEAD, and nothing else when the tag has not moved (a HEAD is not counted
    // by Docker Hub). Before this, it was two GETs: the index and the platform's manifest.
    m = mark(&server);
    const same = try pullTag(arena, store, tag, 0, &why);
    try testing.expectEqual([2]u32{ 1, 1 }, since(&server, m));
    try testing.expectEqualStrings(one.index, same.digest);
    try testing.expect(same.pulled == null and std.mem.indexOf(u8, same.reused.?, "confirmed it by a HEAD") != null);
    // The HEAD renewed the record: the next job, within the TTL, asks nothing.
    m = mark(&server);
    _ = try pullTag(arena, store, tag, 300, &why);
    try testing.expectEqual([2]u32{ 0, 0 }, since(&server, m));

    // A registry that limits the HEAD: the cached digest serves, with the warning's text.
    server.limited.store(100, .release);
    m = mark(&server);
    const limited = try pullTag(arena, store, tag, 0, &why);
    try testing.expectEqual([2]u32{ 1, 1 }, since(&server, m));
    try testing.expectEqualStrings(one.index, limited.digest);
    try testing.expect(limited.reused != null and std.mem.indexOf(u8, limited.reused.?, "429") != null);
    server.limited.store(0, .release);

    // The tag moves: within the TTL it is not seen; past it the HEAD differs and the manifests are fetched.
    server.setRoutes(&two.routes);
    m = mark(&server);
    try testing.expectEqualStrings(one.index, (try pullTag(arena, store, tag, 300, &why)).digest);
    try testing.expectEqual([2]u32{ 0, 0 }, since(&server, m));
    const moved = try pullTag(arena, store, tag, 0, &why);
    try testing.expectEqualStrings(two.index, moved.digest);
    try testing.expect(moved.pulled != null);
    try testing.expectEqual(@as(u32, 1), since(&server, m)[1]);

    // A pinned digest and a tag@digest: asked once, then never.
    server.setRoutes(&two.routes);
    for ([_][]const u8{ "test/img@", "test/img:t@" }) |form| {
        const pinned = try std.fmt.allocPrint(arena, "{s}{s}", .{ try server.image(arena, form), two.index });
        _ = try pullTag(arena, store, pinned, 300, &why);
        m = mark(&server);
        for ([_]u32{ 300, 0 }) |ttl| {
            const img = try pullTag(arena, store, pinned, ttl, &why);
            try testing.expectEqualStrings(two.index, img.digest);
        }
        try testing.expectEqual([2]u32{ 0, 0 }, since(&server, m));
    }

    // Nothing cached: a registry that keeps answering 429 fails the job, naming it, and a pinned
    // digest nobody has fails the same way.
    var empty = testing.tmpDir(.{});
    defer empty.cleanup();
    const fresh: Store = .{ .root = try empty.dir.realPathFileAlloc(testing.io, ".", arena) };
    server.limited.store(1000, .release);
    try testing.expectError(error.HttpStatus, pullTag(arena, fresh, tag, 300, &why));
    try testing.expect(std.mem.indexOf(u8, why, "429") != null);
}

test "native oci pull: a registry that cannot answer is covered for the maximum age only; a tag known to have moved says so" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    const two = try tinyImage(arena, "test/img", "t", "two");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";
    _ = try pullTag(arena, store, ref, 300, &why);

    // Last confirmed 1000 s ago.
    const old = std.Io.Clock.real.now(testing.io).toSeconds() - 1000;
    _ = try tagRecord(arena, store, try std.fmt.allocPrint(arena, "{s} {s} {d}\n", .{ one.manifest, one.index, old }));
    server.refuse.store(503, .release);
    // Within the maximum age: the stored image runs, saying how long ago it was confirmed.
    const covered = try pullStale(arena, store, ref, 0, 2000, &why);
    try testing.expectEqualStrings(one.index, covered.digest);
    try testing.expect(std.mem.indexOf(u8, covered.reused.?, "confirmed 1000 s ago") != null or std.mem.indexOf(u8, covered.reused.?, "confirmed 100") != null);
    // Past it, or with 0: the job fails, with the registry's reason and how stale the image is.
    for ([_]u32{ 500, 0 }) |max| {
        try testing.expectError(error.HttpStatus, pullStale(arena, store, ref, 0, max, &why));
        try testing.expect(std.mem.indexOf(u8, why, "503") != null);
        try testing.expect(std.mem.indexOf(u8, why, "last confirmed 100") != null);
        try testing.expect(std.mem.indexOf(u8, why, "RUNNER_IMAGE_TAG_MAX_STALE") != null);
        why = "";
    }
    server.refuse.store(0, .release);
    // The registry back, the old record is no obstacle: the manifests are fetched, and it is renewed.
    const back = try pullStale(arena, store, ref, 0, 500, &why);
    try testing.expectEqualStrings(one.index, back.digest);
    try testing.expect(back.reused == null);

    // The tag moves and the manifest fetch fails after the HEAD saw it: the old digest does NOT run
    // (the registry said the tag names another image now); the job fails and the reason says so.
    server.setRoutes(&two.routes);
    server.refuse_get.store(503, .release);
    try testing.expectError(error.HttpStatus, pullStale(arena, store, ref, 0, 2000, &why));
    try testing.expect(std.mem.indexOf(u8, why, "has moved to") != null);
    try testing.expect(std.mem.indexOf(u8, why, two.index) != null);
    try testing.expect(std.mem.indexOf(u8, why, "is not run for a tag that has moved") != null);
    server.refuse_get.store(0, .release);
    try testing.expectEqualStrings(two.index, (try pullStale(arena, store, ref, 0, 2000, &why)).digest);
}

test "native oci pull: a HEAD that fails is no verdict: the manifest is asked once, and only a 429 or a GET that fails too falls back" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    const two = try tinyImage(arena, "test/img", "t", "two");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";
    _ = try pullTag(arena, store, ref, 300, &why);

    // HEAD answers 503, the tag has moved, the GET works: the new image, not the stored one.
    server.setRoutes(&two.routes);
    server.refuse_head.store(503, .release);
    var before = mark(&server);
    const got = try pullTag(arena, store, ref, 0, &why);
    try testing.expectEqualStrings(two.index, got.digest);
    try testing.expect(got.reused == null);
    // One HEAD, then a manifest GET (the index, and its image's manifest and blobs after).
    try testing.expectEqual(@as(u32, 1), since(&server, before)[1]);
    try testing.expect(since(&server, before)[0] > 1);

    // The same with the HEAD answering nothing at all (a status of 0).
    server.refuse_head.store(0, .release);
    server.setRoutes(&one.routes);
    _ = try pullTag(arena, store, ref, 0, &why);
    server.setRoutes(&two.routes);

    // HEAD 503 and GET 503: the registry cannot answer, the stored image stands in.
    server.refuse.store(503, .release);
    const down = try pullTag(arena, store, ref, 0, &why);
    try testing.expect(down.reused != null);
    server.refuse.store(0, .release);

    // HEAD 429: the stored image at once, with no GET (a GET counts against the limit).
    server.limited.store(1, .release);
    before = mark(&server);
    const limited = try pullTag(arena, store, ref, 0, &why);
    try testing.expect(limited.reused != null);
    try testing.expectEqual(@as(u32, 1), since(&server, before)[0]);
    server.limited.store(0, .release);

    // A refusal for good (403) is an error, never the stored image; a HEAD alone refused with it is
    // no verdict, and the GET decides.
    server.refuse.store(403, .release);
    try testing.expectError(error.HttpStatus, pullTag(arena, store, ref, 0, &why));
    server.refuse.store(0, .release);
    server.refuse_head.store(403, .release);
    try testing.expectEqualStrings(two.index, (try pullTag(arena, store, ref, 0, &why)).digest);
}

test "native oci registry: what is not the registry's failure is not unavailability" {
    var c: registry_api.Client = undefined;
    c.status = 0;
    inline for (.{ error.Canceled, error.OutOfMemory, error.TlsUnknownIssuer, error.TlsCertificateExpired, error.TlsNameMismatch, error.TlsCertificate }) |e|
        try testing.expect(!c.unavailable(e));
    inline for (.{ error.ConnectionRefused, error.Timeout, error.DnsFailed, error.TlsFailed, error.NetworkIo }) |e|
        try testing.expect(c.unavailable(e));
    c.status = 503;
    try testing.expect(c.unavailable(error.HttpStatus));
    try testing.expect(!c.unavailable(error.Canceled));
    c.status = 404;
    try testing.expect(!c.unavailable(error.NotFound));
    c.status = 429;
    try testing.expect(c.unavailable(error.HttpStatus));
}

test "native oci pull: a registry that answers 429 gives the last known digest; a first pull waits out Retry-After" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";

    // Nothing known yet: the 429 is waited out (Retry-After: 1) and the pull goes through.
    server.limited.store(1, .release);
    const started = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    const first = try pullTag(arena, store, ref, 0, &why);
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - started >= 900);
    try testing.expect(first.reused == null);

    // Known now: a 429 is not waited for, the last known digest serves, saying so.
    server.limited.store(100, .release);
    // Which `reused` tells: a pull that waited the 429s out would have its digest from the
    // registry, and nothing reused.
    const stale = try pullTag(arena, store, ref, 0, &why);
    try testing.expectEqualStrings(one.index, stale.digest);
    try testing.expectEqualStrings(first.rootfs, stale.rootfs);
    try testing.expect(stale.reused != null);
    try testing.expect(std.mem.indexOf(u8, stale.reused.?, one.index) != null);

    // A tag the registry no longer has is an error, not the old digest.
    server.limited.store(0, .release);
    const none: []const Route = &.{};
    server.setRoutes(&none);
    try testing.expectError(error.NotFound, pullTag(arena, store, ref, 0, &why));
}

/// The one tag record in the store's refs, rewritten to `text` (null: its path only).
fn tagRecord(arena: Allocator, store: Store, text: ?[]const u8) ![]const u8 {
    var d = try std.Io.Dir.cwd().openDir(testing.io, try std.fmt.allocPrint(arena, "{s}/oci/refs", .{store.root}), .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    while (try it.next(testing.io)) |e| if (std.mem.startsWith(u8, e.name, "tag-")) {
        const path = try std.fmt.allocPrint(arena, "{s}/oci/refs/{s}", .{ store.root, e.name });
        if (text) |t| try d.writeFile(testing.io, .{ .sub_path = e.name, .data = t });
        return path;
    };
    return error.NoTagRecord;
}

test "native oci pull: a tag's record belongs to the credentials that resolved it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes, .private = true };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    const good: registry_api.Credentials = .{ .username = "user", .password = "pass" };
    var why: []const u8 = "";
    const mine = try image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .creds = good, .owners = false, .tag_ttl_s = 300 }, &why);
    mine.lock.close(testing.io);
    // Within the TTL, the same login is served without a request...
    const seen = server.requests.load(.acquire);
    (try image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .creds = good, .owners = false, .tag_ttl_s = 300 }, &why)).lock.close(testing.io);
    try testing.expectEqual(seen, server.requests.load(.acquire));
    // ... no login, or another, asks the registry and is refused, on a TTL's reuse and as a fallback.
    for ([_]?registry_api.Credentials{ null, .{ .username = "user", .password = "other" }, .{ .username = "other", .password = "pass" } }) |cr| {
        try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .creds = cr, .owners = false, .tag_ttl_s = 300 }, &why));
        try testing.expect(server.requests.load(.acquire) > seen);
    }
}

test "native oci pull: tag records are named by a keyed hash: each store's own, 0600, and made again when lost" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    var tmp1 = testing.tmpDir(.{});
    defer tmp1.cleanup();
    var tmp2 = testing.tmpDir(.{});
    defer tmp2.cleanup();
    const s1: Store = .{ .root = try tmp1.dir.realPathFileAlloc(io, ".", arena) };
    const s2: Store = .{ .root = try tmp2.dir.realPathFileAlloc(io, ".", arena) };
    try s1.prepare(arena, io);
    try s2.prepare(arena, io);
    const ref = try registry_api.parseRef(arena, "example.com/test/img:t");
    const cr: registry_api.Credentials = .{ .username = "user", .password = "pass" };
    const p1 = (try image.tagPath(arena, io, s1, ref, cr, .{ .architecture = "amd64" })).?;
    const p2 = (try image.tagPath(arena, io, s2, ref, cr, .{ .architecture = "amd64" })).?;
    try testing.expect(!std.mem.eql(u8, std.fs.path.basename(p1), std.fs.path.basename(p2)));
    // Stable in one store, and the password is not in the name, nor is the secret's file open.
    try testing.expectEqualStrings(p1, (try image.tagPath(arena, io, s1, ref, cr, .{ .architecture = "amd64" })).?);
    const other = (try image.tagPath(arena, io, s1, ref, .{ .username = "user", .password = "pass2" }, .{ .architecture = "amd64" })).?;
    try testing.expect(!std.mem.eql(u8, p1, other));
    var st: linux.Statx = undefined;
    const key = try arena.dupeSentinel(u8, try std.fmt.allocPrint(arena, "{s}/oci/refs.key", .{s1.root}), 0);
    try testing.expect(linux.errno(linux.statx(linux.AT.FDCWD, key, 0, .{ .MODE = true, .SIZE = true }, &st)) == .SUCCESS);
    try testing.expectEqual(@as(u32, 0o600), st.mode & 0o7777);
    try testing.expectEqual(@as(u64, 32), st.size);

    // A lost or damaged secret: a new one, so the old records are not found and the registry is asked.
    const one = try tinyImage(arena, "test/img", "t", "one");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const sref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";
    _ = try pullTag(arena, s1, sref, 300, &why);
    const seen = server.requests.load(.acquire);
    _ = try pullTag(arena, s1, sref, 300, &why);
    try testing.expectEqual(seen, server.requests.load(.acquire));
    for ([_]?[]const u8{ null, "short" }) |damage| {
        if (damage) |d| try tmp1.dir.writeFile(io, .{ .sub_path = "oci/refs.key", .data = d }) else try tmp1.dir.deleteFile(io, "oci/refs.key");
        const before = server.requests.load(.acquire);
        _ = try pullTag(arena, s1, sref, 300, &why);
        try testing.expect(server.requests.load(.acquire) > before);
        const again = server.requests.load(.acquire);
        _ = try pullTag(arena, s1, sref, 300, &why);
        try testing.expectEqual(again, server.requests.load(.acquire));
    }
}

test "native oci pull: with a record, a 401, a 403 and a 404 are errors; a 503, 429 and no answer fall back; an evicted image does not; a bad record is not trusted" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena) };
    const one = try tinyImage(arena, "test/img", "t", "one");
    const two = try tinyImage(arena, "test/img", "t", "two");
    var server: Server = .{ .routes = one.routes };
    try server.start();
    defer server.stop();
    const ref = try server.image(arena, "test/img:t");
    var why: []const u8 = "";
    const first = try pullTag(arena, store, ref, 300, &why);

    for ([_]u32{ 401, 403 }) |status| {
        server.refuse.store(status, .release);
        try testing.expectError(error.HttpStatus, pullTag(arena, store, ref, 0, &why));
    }
    server.refuse.store(503, .release);
    const down = try pullTag(arena, store, ref, 0, &why);
    try testing.expectEqualStrings(one.index, down.digest);
    try testing.expect(down.reused != null);
    server.refuse.store(0, .release);

    // No answer at all.
    server.mute.store(true, .release);
    const mute = try pullTag(arena, store, ref, 0, &why);
    try testing.expectEqualStrings(first.rootfs, mute.rootfs);
    try testing.expect(mute.reused != null);
    server.mute.store(false, .release);

    // Records that are not to be trusted: the registry is asked, and the moved tag seen.
    server.setRoutes(&two.routes);
    const path = try tagRecord(arena, store, null);
    const bad = [_][]const u8{
        "garbage",
        "",
        try std.fmt.allocPrint(arena, "{s} {s} 9999999999999\n", .{ one.manifest, one.index }),
        try std.fmt.allocPrint(arena, "{s} {s} -5\n", .{ one.manifest, one.index }),
        try std.fmt.allocPrint(arena, "{s} sha256:zz 1\n", .{one.manifest}),
    };
    for (bad) |text| {
        _ = try tagRecord(arena, store, text);
        const got = try pullTag(arena, store, ref, 300, &why);
        try testing.expectEqualStrings(two.index, got.digest);
        // Back to the first image's record for the next.
        server.setRoutes(&one.routes);
        _ = try pullTag(arena, store, ref, 0, &why);
        server.setRoutes(&two.routes);
    }
    _ = path;

    // The record's image evicted: a 429 is waited out, not given a digest the store lacks.
    server.setRoutes(&one.routes);
    _ = try pullTag(arena, store, ref, 0, &why);
    const key = one.manifest["sha256:".len..];
    const dir = try std.fmt.allocPrint(arena, "{s}/oci/images/{s}.rootless", .{ store.root, key });
    Store.removeTree(testing.io, dir);
    server.limited.store(1, .release);
    const t0 = std.Io.Clock.awake.now(testing.io).toMilliseconds();
    const again = try pullTag(arena, store, ref, 0, &why);
    try testing.expect(std.Io.Clock.awake.now(testing.io).toMilliseconds() - t0 >= 900);
    try testing.expect(again.reused == null and again.pulled != null);
}

test "native oci pull: a blob that does not match its digest is refused and not kept" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "f", .body = "good" });
    const img = try testImage(arena, "test/bad", "1", &.{try t.finish()}, "", false);
    // The layer's route serves other bytes of the same length.
    const routes = try arena.dupe(Route, img.routes);
    var t2: layer.TestTar = .{ .a = arena };
    try t2.add(.{ .path = "f", .body = "evil" });
    routes[0].body = try t2.finish();
    var server: Server = .{ .routes = routes };
    try server.start();
    defer server.stop();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    var why: []const u8 = "";
    try testing.expectError(error.DigestMismatch, image.pull(arena, testing.allocator, io, store, .{ .image = try server.image(arena, "test/bad:1"), .owners = false }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "hashing to") != null);
    var blobs = try tmp.dir.openDir(io, "oci/blobs/sha256", .{ .iterate = true });
    defer blobs.close(io);
    var it = blobs.iterate();
    try testing.expect(try it.next(io) == null);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, try std.fmt.allocPrint(arena, "oci/images/{s}.rootless", .{img.manifest["sha256:".len..]}), .{}));
}

// Needs a small filesystem that really fills, which no test can make without privilege: run in a
// mount namespace of its own, as `.github/scripts/test/full-disk-test.sh` does, which sets
// ZIG_RUNNER_FULL_DISK to a directory on it. Skipped everywhere else.
test "native oci pull: on a disk that is really full, the pull says so, with the filesystem and how full it is" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    var env = try testing.environ.createMap(arena);
    const dir = env.get("ZIG_RUNNER_FULL_DISK") orelse return error.SkipZigTest;
    const root = try std.fmt.allocPrint(arena, "{s}/pull-{d}", .{ dir, std.Io.Clock.real.now(io).toSeconds() });
    try std.Io.Dir.cwd().createDirPath(io, root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |e| std.debug.print("cannot remove {s}: {t}\n", .{ root, e });
    // A layer of 4 MiB as stored, far more than the disk will have.
    var t: layer.TestTar = .{ .a = arena };
    const body = try arena.alloc(u8, 4 << 20);
    @memset(body, 'x');
    try t.add(.{ .path = "big", .body = body });
    const img = try testImage(arena, "test/full", "1", &.{try t.finish()}, "", false);
    var server: Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    // Full but for 256 KiB: room for the manifest, the config and the tag's record, not the layer.
    const ballast = try std.fmt.allocPrintSentinel(arena, "{s}/ballast", .{root}, 0);
    const rc = linux.open(ballast, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o644);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd = std.math.cast(linux.fd_t, rc) orelse return error.Unexpected;
    defer _ = linux.close(fd);
    var chunk: [64 * 1024]u8 = @splat(0);
    var wrote: u64 = 0;
    while (true) {
        const w = linux.write(fd, &chunk, chunk.len);
        switch (linux.errno(w)) {
            .SUCCESS => wrote += w,
            .NOSPC => break,
            else => return error.Unexpected,
        }
    }
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.ftruncate(fd, std.math.cast(i64, wrote -| 256 * 1024) orelse return error.Unexpected)));
    const store: Store = .{ .root = root };
    var why: []const u8 = "";
    try testing.expectError(error.NoSpaceLeft, image.pull(arena, testing.allocator, io, store, .{
        .image = try server.image(arena, "test/full:1"),
        .owners = false,
    }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "test/full:1: no room in the store for its layers: no space left on ") != null);
    try testing.expect(std.mem.indexOf(u8, why, "(tmpfs, mounted at ") != null);
    try testing.expect(std.mem.indexOf(u8, why, "% full, ") != null and std.mem.indexOf(u8, why, " MiB free of ") != null);
    try testing.expect(std.mem.indexOf(u8, why, "WriteFailed") == null);
}

test "native oci blob: a declared size of 0 allows no body, and a download cut off halfway writes nothing more to the file" {
    const registry = @import("../native/oci/registry.zig");
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const big = try arena.alloc(u8, 200_000);
    @memset(big, 'b');
    const small = "not empty";
    const big_digest = try digestOf(arena, big);
    const small_digest = try digestOf(arena, small);
    const routes = [_]Route{
        .{ .path = try std.fmt.allocPrint(arena, "/v2/test/b/blobs/{s}", .{big_digest}), .body = big, .cut_at = 100_000 },
        .{ .path = try std.fmt.allocPrint(arena, "/v2/test/b/blobs/{s}", .{small_digest}), .body = small },
    };
    var server: Server = .{ .routes = &routes };
    try server.start();
    defer server.stop();
    var c: registry.Client = .{ .arena = arena, .io = io, .ref = try registry.parseRef(arena, try server.image(arena, "test/b:1")), .creds = null };

    // A blob that says it is 0 bytes and has a body: refused, and nothing written.
    const zero = try tmp.dir.createFile(io, "zero", .{});
    defer zero.close(io);
    if (c.blob(small_digest, 0, zero, null)) |_| return error.TestExpectedError else |e| {
        try testing.expect(e == error.BodyTooLarge or e == error.ResponseTooLarge);
    }
    try testing.expectEqual(@as(u64, 0), (try zero.stat(io)).size);

    // A download that ends halfway, in the 1 MiB the file body keeps waiting: none of it is written
    // after the error (the file holds only what was written before, here nothing).
    const cut = try tmp.dir.createFile(io, "cut", .{});
    defer cut.close(io);
    if (c.blob(big_digest, big.len, cut, null)) |_| return error.TestExpectedError else |_| {}
    try testing.expectEqual(@as(u64, 0), (try cut.stat(io)).size);
}

/// How far a passing blob's download runs ahead here, and a layer that is more than that and the
/// download's own buffer: small, for the runs under Valgrind.
const ahead = 256 << 10;
const big_layer = 3 << 20;

/// An image of one layer: a small file, then one of `big_layer`. The route of its blob, last of `routes`.
fn bigLayerImage(arena: Allocator) !struct { routes: []Route, blob: *Route } {
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "first", .body = "early\n" });
    const big = try arena.alloc(u8, big_layer);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31 +% (i >> 8));
    try t.add(.{ .path = "big", .body = big });
    const bytes = try t.finish();
    const img = try testImage(arena, "test/big", "1", &.{bytes}, "\"A=1\"", false);
    const routes = try arena.dupe(Route, img.routes);
    for (routes) |*rt| if (rt.body.len == bytes.len) return .{ .routes = routes, .blob = rt };
    return error.TestUnexpectedResult;
}

test "native oci pull: a layer unpacks while it is still arriving, and is an image only once it is whole; its blob is kept, or never written" {
    for ([_]bool{ true, false }) |keep| {
        errdefer std.debug.print("ERROR with keep_blobs={}\n", .{keep});
        try unpacksEarly(keep);
    }
}

fn unpacksEarly(keep: bool) !void {
    Landing.test_ahead_bytes = ahead;
    defer Landing.test_ahead_bytes = null;
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    const img = try bigLayerImage(arena);
    var go: std.Io.Event = .unset;
    img.blob.hold = .{ .after = 3 << 19, .go = &go };
    var server: Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    // Before `stop`, which waits for the answer being held.
    defer go.set(io);

    const Task = struct {
        store: Store,
        ref: []const u8,
        keep: bool,
        got: anyerror!void = error.TestUnexpectedResult,
        fn run(t: *@This()) void {
            var ta: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ta.deinit();
            var why: []const u8 = "";
            t.got = if (pullKeeping(ta.allocator(), t.store, t.ref, t.keep, &why)) |_| {} else |e| e;
        }
    };
    var t: Task = .{ .store = store, .ref = try server.image(arena, "test/big:1"), .keep = keep };
    var task = try io.concurrent(Task.run, .{&t});
    defer task.await(io);
    // The rest of the blob is not sent before the first file is there, so it came from a part.
    var waited_ms: u32 = 0;
    const early = while (waited_ms < 30_000) : (waited_ms += 5) {
        if (try unpacked(arena, tmp.dir, "first")) |at| break at;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.TestUnexpectedResult;
    // It has no name an image is found by yet.
    try testing.expect(std.mem.indexOf(u8, early, "/.tmp-") != null);
    go.set(io);
    task.await(io);
    try t.got;
    const whole = (try unpacked(arena, tmp.dir, "big")).?;
    try testing.expect(std.mem.indexOf(u8, whole, "/.tmp-") == null);
    try testing.expectEqual(@as(u64, big_layer), (try tmp.dir.statFile(io, whole, .{})).size);
    const blobs = try std.fmt.allocPrint(arena, "oci/blobs/sha256/{s}", .{(try digestOf(arena, img.blob.body))["sha256:".len..]});
    try testing.expectEqual(keep, if (tmp.dir.access(io, blobs, .{})) |_| true else |_| false);
}

/// The path of an unpacked image's `name` in the store, whether the image is whole yet or not.
fn unpacked(arena: Allocator, dir: std.Io.Dir, name: []const u8) !?[]const u8 {
    const io = testing.io;
    var images = dir.openDir(io, "oci/images", .{ .iterate = true }) catch return null;
    defer images.close(io);
    var it = images.iterate();
    while (try it.next(io)) |e| {
        const at = try std.fmt.allocPrint(arena, "oci/images/{s}/rootfs/{s}", .{ e.name, name });
        if (dir.access(io, at, .{})) |_| return at else |_| {}
    }
    return null;
}

test "native oci pull: a layer that came wrong or not to its end is no image, though it had begun to unpack" {
    Landing.test_ahead_bytes = ahead;
    defer Landing.test_ahead_bytes = null;
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    const How = enum { other_bytes, cut, no_archive };
    for (std.enums.values(How)) |how| for ([_]bool{ true, false }) |keep| {
        errdefer std.debug.print("ERROR with the layer {t}, keep_blobs={}\n", .{ how, keep });
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
        const routes = switch (how) {
            // The gzip header's time is another: the same tar, so its diff id is right, and only
            // the blob's own digest tells.
            .other_bytes => routes: {
                const img = try testImage(arena, "test/big", "1", &.{&layer.test_gzip}, "\"A=1\"", false);
                const routes = try arena.dupe(Route, img.routes);
                for (routes) |*rt| if (std.mem.eql(u8, rt.body, &layer.test_gzip)) {
                    const other = try arena.dupe(u8, rt.body);
                    other[4] ^= 1;
                    rt.body = other;
                };
                break :routes routes;
            },
            .cut => routes: {
                const img = try bigLayerImage(arena);
                img.blob.cut_at = 3 << 19;
                break :routes img.routes;
            },
            // Whole and what its digest says, but no tar: the unpacking stops at its first block.
            .no_archive => routes: {
                const junk = try arena.alloc(u8, big_layer);
                @memset(junk, 'x');
                break :routes (try testImage(arena, "test/big", "1", &.{junk}, "\"A=1\"", false)).routes;
            },
        };
        var server: Server = .{ .routes = routes };
        try server.start();
        defer server.stop();
        var why: []const u8 = "";
        if (pullKeeping(arena, store, try server.image(arena, "test/big:1"), keep, &why)) |_| return error.TestExpectedError else |e| switch (how) {
            .other_bytes => try testing.expectEqual(error.DigestMismatch, e),
            // What the download said, not what its missing end did to the archive.
            .cut => try testing.expect(e != error.ReadFailed and e != error.UnexpectedEndOfStream and e != error.DiffIdMismatch),
            .no_archive => try testing.expect(e != error.DigestMismatch and e != error.ReadFailed),
        }
        // A blob that came whole is one to keep, whatever is in it.
        for (if (how == .no_archive) &[_][]const u8{"oci/images"} else &[_][]const u8{ "oci/images", "oci/blobs/sha256" }) |d| {
            var left = tmp.dir.openDir(io, d, .{ .iterate = true }) catch continue;
            defer left.close(io);
            var it = left.iterate();
            while (try it.next(io)) |e| if (!std.mem.endsWith(u8, e.name, ".lock")) {
                std.debug.print("ERROR left behind: {s}/{s}\n", .{ d, e.name });
                return error.TestUnexpectedResult;
            };
        }
    };
}

fn pullKeeping(arena: Allocator, store: Store, reference: []const u8, keep: bool, why: *[]const u8) !image.Image {
    const got = try image.pull(arena, testing.allocator, testing.io, store, .{ .image = reference, .owners = false, .keep_blobs = keep }, why);
    got.lock.close(testing.io);
    return got;
}

test "native oci pull: a kept-alive connection the registry closed is replaced; a registry that never answers fails, after a bounded number of tries" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "f", .body = "kept" });
    const img = try testImage(arena, "test/stale", "1", &.{ try t.finish(), &layer.test_gzip }, "", true);
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    const creds: @import("../native/oci/registry.zig").Credentials = .{ .username = "user", .password = "pass" };

    // Every answer looks kept alive and its connection is then closed: each request after the
    // first (the token's, on the registry's host here, the manifests', the blobs', the CDN's)
    // finds its kept connection closed, as Docker Hub's are after a minute idle, and goes on
    // another.
    var server: Server = .{ .routes = img.routes, .private = true, .stale = true };
    try server.start();
    defer server.stop();
    var why: []const u8 = "";
    const got = image.pull(arena, testing.allocator, io, store, .{
        .image = try server.image(arena, "test/stale:1"),
        .creds = creds,
        .owners = false,
    }, &why) catch |e| {
        std.debug.print("pull: {s}; the server read {d} requests on {d} connections\n", .{
            why, server.requests.load(.acquire), server.connections.load(.acquire),
        });
        return e;
    };
    try testing.expectEqualStrings(img.manifest, got.manifest);
    try testing.expect(server.requests.load(.acquire) >= 6);

    // A registry that closes every connection unanswered is no stale connection: the pull fails
    // with the error, after the one repeat the library makes of a GET that met a closed connection.
    var mute: Server = .{ .routes = img.routes, .mute = .init(true) };
    try mute.start();
    defer mute.stop();
    why = "";
    try testing.expectError(error.NetworkIo, image.pull(arena, testing.allocator, io, store, .{
        .image = try mute.image(arena, "test/stale:2"),
        .owners = false,
    }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "could not fetch its manifest: NetworkIo") != null);
    try testing.expectEqual(@as(u32, 2), mute.requests.load(.acquire));
}

test "native oci pull: a token request reset is sent again, a bounded number of times" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "f", .body = "kept" });
    const img = try testImage(arena, "test/reset", "1", &.{try t.finish()}, "", false);
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    const creds: @import("../native/oci/registry.zig").Credentials = .{ .username = "user", .password = "pass" };

    var server: Server = .{ .routes = img.routes, .private = true, .resets = .init(1) };
    try server.start();
    defer server.stop();
    var why: []const u8 = "";
    const got = image.pull(arena, testing.allocator, io, store, .{
        .image = try server.image(arena, "test/reset:1"),
        .creds = creds,
        .owners = false,
    }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    try testing.expectEqualStrings(img.manifest, got.manifest);
    try testing.expectEqual(@as(u32, 0), server.resets.load(.acquire));

    // Reset every time: the error stands, after the one repeat the library makes.
    var always: Server = .{ .routes = img.routes, .private = true, .resets = .init(7) };
    try always.start();
    defer always.stop();
    why = "";
    try testing.expectError(error.Unauthorized, image.pull(arena, testing.allocator, io, store, .{
        .image = try always.image(arena, "test/reset:2"),
        .creds = creds,
        .owners = false,
    }, &why));
    try testing.expect(std.mem.indexOf(u8, why, "the token service: NetworkIo") != null);
    try testing.expectEqual(@as(u32, 5), always.resets.load(.acquire));
}

test "native oci pull of the default image from Docker Hub (ZIG_RUNNER_TEST_PULL=1; measures a cold pull)" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const env = try testing.environ.createMap(arena);
    if (!std.mem.eql(u8, env.get("ZIG_RUNNER_TEST_PULL") orelse "", "1")) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    const job_steps = @import("../steps.zig");
    var why: []const u8 = "";
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    const got = image.pull(arena, testing.allocator, io, store, .{
        .image = env.get("ZIG_RUNNER_TEST_PULL_IMAGE") orelse job_steps.default_image,
        .owners = std.os.linux.geteuid() == 0,
    }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    const ms = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
    std.debug.print("\ncold pull: {d} ms whole, {d} ms in the pull's own clock, {d} layers, {d} bytes, " ++
        "{d} devices skipped; {s} -> {s}\n", .{ ms, got.pulled.?.ms, got.pulled.?.layers, got.pulled.?.bytes, got.pulled.?.devices, got.digest, got.manifest });
    var root = try std.Io.Dir.cwd().openDir(io, got.rootfs, .{});
    defer root.close(io);
    const osr = try root.readFileAlloc(io, "usr/lib/os-release", arena, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, osr, "Ubuntu") != null);
    const t1 = std.Io.Clock.awake.now(io).toMilliseconds();
    const warm = try image.pull(arena, testing.allocator, io, store, .{ .image = job_steps.default_image, .owners = std.os.linux.geteuid() == 0 }, &why);
    std.debug.print("warm (pinned, in the store): {d} ms\n", .{std.Io.Clock.awake.now(io).toMilliseconds() - t1});
    try testing.expect(warm.pulled == null);
    // A pull by tag, so it asks the registry, after the client's kept connections have sat idle
    // past Docker Hub's minute: they are closed, and the pull goes on new ones (razorbill failed
    // here with HttpConnectionClosing). The same client, as the runner's is the process's.
    try io.sleep(.fromSeconds(70), .awake);
    const idle = image.pull(arena, testing.allocator, io, store, .{
        .image = "alpine:3.22",
        .owners = std.os.linux.geteuid() == 0,
    }, &why) catch |e| {
        std.debug.print("pull after a minute idle: {s}\n", .{why});
        return e;
    };
    std.debug.print("after 70 s idle: {s}\n", .{idle.digest});
}

test "bench: a cold image pull (ZIG_RUNNER_BENCH_PULL=<image>; ZIG_RUNNER_BENCH_POLICY=new|fixed; ZIG_RUNNER_BENCH_BUSY=<other jobs running>; ZIG_RUNNER_BENCH_PASS=1 to write no blob)" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const env = try testing.environ.createMap(arena);
    const image_name = env.get("ZIG_RUNNER_BENCH_PULL") orelse return error.SkipZigTest;
    const admission = @import("../admission.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    // The pool's gate, with `busy` of its other runners shown as running a job: the policy's input.
    var slots: [64]admission.Admission.Slot = undefined;
    for (&slots) |*s| s.* = .{};
    var pool: admission.Admission = .init(io, .{}, &slots);
    const busy = std.fmt.parseInt(usize, env.get("ZIG_RUNNER_BENCH_BUSY") orelse "0", 10) catch 0;
    for (slots[1..][0..busy]) |*s| s.started_ms = 1;
    var gate: admission.Gate = .{ .pool = &pool, .slot = 0 };
    const new_policy = std.mem.eql(u8, env.get("ZIG_RUNNER_BENCH_POLICY") orelse "new", "new");
    var why: []const u8 = "";
    {
        // What the policy chooses for these layers now, as `Prefetch.start` asks it.
        var w: []const u8 = "";
        std.debug.print("bench pull: the policy would fetch {d} of 11 layers at a time ({s})\n", .{ gate.fetchConcurrency(11, @import("../zr_net.zig").cores(), 8, &w), w });
    }
    var ru0: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(0, &ru0);
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    const got = image.pull(arena, testing.allocator, io, store, .{
        .image = image_name,
        .owners = false,
        .keep_blobs = env.get("ZIG_RUNNER_BENCH_PASS") == null,
        .gate = if (new_policy) &gate else null,
    }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    const ms = std.Io.Clock.awake.now(io).toMilliseconds() - t0;
    var ru: std.os.linux.rusage = undefined;
    _ = std.os.linux.getrusage(0, &ru);
    const cpu_ms = (ru.utime.sec - ru0.utime.sec) * 1000 + @divTrunc(ru.utime.usec - ru0.utime.usec, 1000) +
        (ru.stime.sec - ru0.stime.sec) * 1000 + @divTrunc(ru.stime.usec - ru0.stime.usec, 1000);
    std.debug.print("\nbench pull: {s} policy {s} busy {d}: {d} ms, cpu {d} ms, peak RSS {d} kB, {d} layers, {d} bytes\n", .{
        image_name, if (new_policy) "new" else "fixed", busy, ms, cpu_ms, ru.maxrss, got.pulled.?.layers, got.pulled.?.bytes,
    });
}

test "allocation failures: a pull through token auth, an index, gzip and zstd layers and a redirect" {
    const af = @import("alloc_failures.zig");
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "etc/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "etc/marker", .body = "from the image\n" });
    const base = try t.finish();
    const img = try testImage(arena, "test/img", "1", &.{base}, "\"A=b\"", true);
    var server: Server = .{ .routes = img.routes, .private = true };
    try server.start();
    defer server.stop();
    const reference = try server.image(arena, "test/img:1");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // The registry client's, the manifests' and the store's memory fail one allocation at a time,
    // in `arena` (`checkOne`: every run must end in `error.OutOfMemory`). The memory the layers'
    // fetching tasks use (`gpa`) is failed in a second pass, `FailOnce`: those tasks run beside the
    // pull's own thread, so which allocation is number N varies between runs, and a failure may
    // land where it is survived on purpose (a message that cannot be copied is left empty). That
    // pass can only require that a run ends in `error.OutOfMemory` or in a pull, with nothing
    // leaked, and no other error.
    const S = struct {
        var run_count: usize = 0;
        fn pull(a_: Allocator, root_: []const u8, reference_: []const u8, creds: ?@import("../native/oci/registry.zig").Credentials) !void {
            return pullWith(a_, testing.allocator, root_, reference_, creds);
        }
        fn pullWith(a_: Allocator, gpa_: Allocator, root_: []const u8, reference_: []const u8, creds: ?@import("../native/oci/registry.zig").Credentials) !void {
            var scratch: af.Scratch = .init(a_);
            defer scratch.deinit();
            const arena_ = scratch.allocator();
            run_count += 1;
            // Each run its own store: a layer already in it would not be fetched.
            const store: Store = .{ .root = try std.fmt.allocPrint(arena_, "{s}/store{d}", .{ root_, run_count }) };
            var why: []const u8 = "";
            const got = try image.pull(arena_, gpa_, testing.io, store, .{
                .image = reference_,
                .creds = creds,
                .owners = false,
            }, &why);
            got.lock.close(testing.io);
            try testing.expectEqual(@as(usize, 1), got.env.len);
        }
    };
    const creds: ?@import("../native/oci/registry.zig").Credentials = .{ .username = "user", .password = "pass" };
    try af.checkOne(S.pull, .{ root, reference, creds });

    // A pinned reference seen before: its ref file is read (`image.pull`'s first lookup), and the
    // image comes from the store without a request. Unseen is not a failure to read it: out of
    // memory there must come back as itself, not as "not seen" and a pull over the network.
    const known_root = try std.fmt.allocPrint(arena, "{s}/known", .{root});
    const pinned = try server.image(arena, try std.fmt.allocPrint(arena, "test/img@{s}", .{img.index}));
    {
        var why: []const u8 = "";
        const first = try image.pull(arena, testing.allocator, io, .{ .root = known_root }, .{
            .image = pinned,
            .creds = creds,
            .owners = false,
        }, &why);
        first.lock.close(io);
    }
    const K = struct {
        fn again(a_: Allocator, root_: []const u8, reference_: []const u8, creds_: ?@import("../native/oci/registry.zig").Credentials) !void {
            var scratch: af.Scratch = .init(a_);
            defer scratch.deinit();
            var why: []const u8 = "";
            const got = try image.pull(scratch.allocator(), testing.allocator, testing.io, .{ .root = root_ }, .{
                .image = reference_,
                .creds = creds_,
                .owners = false,
            }, &why);
            got.lock.close(testing.io);
            try testing.expectEqual(@as(usize, 1), got.env.len);
            // From the store: no layer was fetched again.
            try testing.expect(got.pulled == null);
        }
    };
    try af.checkOne(K.again, .{ known_root, pinned, creds });

    var clean: af.FailOnce = .{ .child = std.heap.smp_allocator };
    try S.pullWith(testing.allocator, clean.allocator(), root, reference, creds);
    try clean.checkFreed();
    const n = clean.count.load(.monotonic);
    try testing.expect(n > 0);
    const step: usize = if (std.valgrind.runningOnValgrind() != 0) 13 else 1;
    var i: usize = 0;
    while (i < n) : (i += step) {
        if (!af.sampledIndex(i, n)) continue;
        var once: af.FailOnce = .{ .child = std.heap.smp_allocator, .fail_at = i };
        S.pullWith(testing.allocator, once.allocator(), root, reference, creds) catch |e| if (e != error.OutOfMemory) {
            std.debug.print("allocation failures: layer tasks' allocation {d} of {d} failing, the pull ended in {s}\n", .{ i, n, @errorName(e) });
            return e;
        };
        once.checkFreed() catch |e| {
            std.debug.print("allocation failures: layer tasks' allocation {d} of {d} failing leaked\n", .{ i, n });
            return e;
        };
    }
}

test "allocation failures: a registry's refusal keeps its status, and running out of memory is not hidden by it" {
    const af = @import("alloc_failures.zig");
    var server: Server = .{};
    try server.start();
    defer server.stop();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a.allocator());
    const reference = try server.image(a.allocator(), "test/img:missing");

    const S = struct {
        /// A manifest the registry answers 404 with a body: out of memory while keeping the body
        /// for the message must be `error.OutOfMemory`, not the 404 with the body left out.
        fn missing(a_: Allocator, root_: []const u8, reference_: []const u8) !void {
            var scratch: af.Scratch = .init(a_);
            defer scratch.deinit();
            var why: []const u8 = "";
            const got = image.pull(scratch.allocator(), testing.allocator, testing.io, .{ .root = root_ }, .{
                .image = reference_,
                .owners = false,
            }, &why);
            if (got) |g| {
                g.lock.close(testing.io);
                return error.TestUnexpectedResult;
            } else |e| {
                if (e == error.OutOfMemory) return e;
                try testing.expectEqual(error.NotFound, e);
                try testing.expect(std.mem.indexOf(u8, why, "HTTP 404") != null);
                try testing.expect(std.mem.indexOf(u8, why, "MANIFEST_UNKNOWN") != null);
            }
        }
    };
    // A store in use has its secret (`image.tagPath` makes it once): the run that makes it
    // allocates otherwise than the ones that read it.
    const primed: Store = .{ .root = root };
    try primed.prepare(a.allocator(), testing.io);
    _ = try image.tagPath(a.allocator(), testing.io, primed, try registry_api.parseRef(a.allocator(), reference), null, .{ .architecture = "amd64" });
    try af.checkOne(S.missing, .{ root, reference });
}
