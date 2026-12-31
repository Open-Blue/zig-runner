//! BuildKit's API for the job's Docker API: what `docker buildx build` and
//! docker/build-push-action ask of Docker's own `docker` driver, answered by the runner's native
//! Dockerfile builder. No BuildKit runs, and no LLB is evaluated.
//!
//! Two connections come from the CLI, each an HTTP/1.1 upgrade to h2c (`docker_api` answers 101
//! and hands the socket here):
//!
//!   /grpc     the CLI is the gRPC client, the runner serves (`serveGrpc`): BuildKit's Control
//!             (ListWorkers, Info, Status, Solve, ListenBuildHistory), the gateway's LLBBridge
//!             (Ping, Solve, Return), containerd's Content (Info, Read: the provenance buildx
//!             reads back) and OpenTelemetry's trace export (taken and dropped). Anything else is
//!             answered UNIMPLEMENTED at once.
//!   /session  the runner is the gRPC client, the CLI serves (`serveSession`): FileSync's
//!             DiffCopy (the Dockerfile and the context, as fsutil sends them), Auth's
//!             Credentials (for a push) and Secrets' GetSecret (a RUN's `--mount=type=secret`).
//!
//! A build, as buildx's docker driver makes one: `Control/Solve` names the build's `ref`, its
//! session, its exporter (`moby`: tags, and `push=true`) and its frontend attributes (build args,
//! labels, target, `attest:provenance`), with no frontend of its own: the client runs the
//! "frontend" over LLBBridge, asking `LLBBridge/Solve` for `dockerfile.v0`, and returns what it got
//! with `LLBBridge/Return`. The runner's `LLBBridge/Solve` fetches the Dockerfile and the context
//! through the session, builds them with `docker_api.Config.builder` (`api_build.zig`), and answers
//! with a reference to the image; `Control/Solve` then exports it (tags it in the job's index,
//! pushes it through `docker_api.Config.runner`) and answers with the exporter's response.
//! `Control/Status` streams the build's steps and output as BuildKit's vertexes and logs.
//!
//! Every option is carried out or refused by name, never ignored: an LLB definition, entitlements,
//! an exporter but `moby`, a frontend attribute not known here, SBOMs and provenance other than
//! SLSA v0.2's get a gRPC error the CLI shows, naming what is not served. A build cache is the one
//! exception, as a cache only ever saves time: `type=gha` is carried out by the layer store
//! (`checkCache`), and any other well-formed cache import or export (registry, inline, local, s3,
//! azblob) is skipped, the build going on without it, with a warning in its status that names the
//! cache's type and why (`saySkipped`). A cache that is not well-formed is still refused.
//!
//! Provenance (`attest:provenance=mode=min`, which buildx asks for by default, or `mode=max`,
//! which build-push-action asks for on a public repository) is SLSA v0.2's, as BuildKit's writes
//! it (`provenanceOf`, `predicateOf`), less the LLB the runner never makes: kept with the image
//! (`docker_images.Image`), pushed as an attestation manifest in an image index (`oci/push.zig`),
//! and served to buildx's `--metadata-file` through the build history and the content store, as
//! Docker's daemon does.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const h2 = @import("../h2.zig");
const pb = @import("../protobuf.zig");
const timefmt = @import("../timefmt.zig");
const Sha256 = @import("../sha256.zig").Sha256;
const docker_api = @import("docker_api.zig");
const docker_images = @import("docker_images.zig");
const dockerfile = @import("dockerfile.zig");
const images = @import("images.zig");
const registry = @import("oci/registry.zig");
const oci_push = @import("oci/push.zig");

const Server = docker_api.Server;

/// What a job's API holds of BuildKit's: the sessions the CLI serves, the builds under way, and
/// the last builds' provenance (for `ListenBuildHistory` and `Content`). Behind `mu`; `cond` is
/// broadcast on every change, and when a connection ends.
pub const Hub = struct {
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    sessions: std.ArrayList(*Session) = .empty,
    builds: std.ArrayList(*Build) = .empty,
    /// The last builds that made provenance, oldest first, owned (`gpa`).
    history: std.ArrayList(Record) = .empty,
    /// The refs of the last builds whose Solve was refused: their gateway's calls, which wait for
    /// the Solve to say what the build is, are answered at once.
    refused: Refs = .{},
    /// The last builds whose Solve has answered, held: a `Control/Status` that comes after (the
    /// client's call slower than the build, which a build of nothing new is) reads what it said
    /// and ends, where it would make a build of its own and wait for its end forever (#889).
    kept: [4]?*Build = @splat(null),
    kept_next: usize = 0,
    /// The refs of the last builds whose Solve has answered: one no longer kept, whose status
    /// comes later still, ends at once with nothing said.
    ended: Refs = .{},

    /// Locked.
    fn wasRefused(h: *const Hub, ref: []const u8) bool {
        return h.refused.has(ref);
    }

    /// Every call has ended: the kept builds are the hub's own.
    pub fn deinit(h: *Hub, gpa: Allocator) void {
        for (h.kept) |kept| if (kept) |b| {
            b.arena.deinit();
            gpa.destroy(b);
        };
        for (h.history.items) |r| r.free(gpa);
        h.history.deinit(gpa);
        h.sessions.deinit(gpa);
        h.builds.deinit(gpa);
    }

    fn lock(h: *Hub, io: std.Io) void {
        h.mu.lockUncancelable(io);
    }

    fn unlock(h: *Hub, io: std.Io) void {
        h.mu.unlock(io);
    }

    fn broadcast(h: *Hub, io: std.Io) void {
        h.lock(io);
        defer h.unlock(io);
        h.cond.broadcast(io);
    }

    /// Waits on `cond` (with `mu` held) until `deadline` (`nowMs`), or a cancel of the waiting
    /// task's.
    fn waitUntil(h: *Hub, io: std.Io, deadline: u64) error{Canceled}!void {
        const now = nowMs();
        if (now >= deadline) return;
        h.cond.waitTimeout(io, &h.mu, .{ .duration = .{
            .raw = .fromMilliseconds(@min(deadline - now, 60_000)),
            .clock = .awake,
        } }) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }
};

/// The last 16 builds' refs, as `Hub` keeps them.
const Refs = struct {
    refs: [16][64]u8 = undefined,
    lens: [16]usize = @splat(0),
    next: usize = 0,

    fn has(r: *const Refs, ref: []const u8) bool {
        for (&r.refs, r.lens) |*x, n| if (n > 0 and std.mem.eql(u8, x[0..n], ref)) return true;
        return false;
    }

    fn add(r: *Refs, ref: []const u8) void {
        const n = @min(ref.len, 64);
        @memcpy(r.refs[r.next][0..n], ref[0..n]);
        r.lens[r.next] = n;
        r.next = (r.next + 1) % r.refs.len;
    }
};

/// The provenance of a build, kept for buildx to read back: its predicate and the descriptors a
/// history record gives.
const Record = struct {
    ref: []const u8,
    /// The image's descriptor (`ResultDeprecated`): what was exported.
    image_digest: []const u8,
    predicate: []const u8,
    predicate_digest: []const u8,
    created_ms: i64,

    fn free(r: Record, gpa: Allocator) void {
        gpa.free(r.ref);
        gpa.free(r.image_digest);
        gpa.free(r.predicate);
        gpa.free(r.predicate_digest);
    }
};

/// The most builds whose provenance is kept to be read back.
const max_history = 16;
/// How long a build's gateway call waits for its `Control/Solve`, or for its session to come.
const join_ms = 30_000;
/// The most of a build's status kept for its `Control/Status` (its output beyond is cut).
const max_status_bytes = 16 << 20;
/// The most bytes of the Dockerfile and its ignore files.
const max_small_file = 1 << 20;

// --- the session: the CLI's own gRPC server ---

const Session = struct {
    uuid: []const u8,
    /// The methods the CLI said it serves (`X-Docker-Expose-Session-Grpc-Method`).
    methods: []const []const u8,
    conn: *h2.Conn,

    fn serves(sess: *const Session, path: []const u8) bool {
        for (sess.methods) |m| if (std.mem.eql(u8, m, path)) return true;
        return false;
    }
};

/// The session headers of a `/session` request: its uuid and the methods the CLI serves.
pub const SessionHead = struct {
    uuid: []const u8 = "",
    methods: std.ArrayList([]const u8) = .empty,
};

/// `X-Docker-Expose-Session-Uuid` and every `X-Docker-Expose-Session-Grpc-Method` of `head` (an
/// HTTP/1.1 request head, as `docker_api` read it), in `a`.
pub fn sessionHead(a: Allocator, head: []const u8) !SessionHead {
    var out: SessionHead = .{};
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "x-docker-expose-session-uuid")) {
            out.uuid = value;
        } else if (std.ascii.eqlIgnoreCase(name, "x-docker-expose-session-grpc-method")) {
            try out.methods.append(a, value);
        }
    }
    return out;
}

/// `/session`, upgraded: the runner is the client of the CLI's gRPC server on `fd` until either
/// goes. The session is the build's to use (by its uuid) meanwhile.
pub fn serveSession(s: *Server, fd: linux.fd_t, head: SessionHead, initial: []const u8) void {
    const gpa = s.gpa;
    const io = s.io;
    var end: h2.Fd = .{ .fd = fd, .wake_fd = s.wake_fd, .write_ms = s.cfg.limits.write_ms };
    var conn: h2.Conn = .init(gpa, io, .client, end.sink());
    defer conn.deinit();
    conn.start() catch return;
    const sess = registerSession(s, &conn, head) catch {
        conn.close();
        return;
    };
    conn.run(&end, initial);
    // Gone: no new user finds it, and those it has are done before it is freed.
    const h = &s.buildkit;
    h.lock(io);
    for (h.sessions.items, 0..) |x, i| if (x == sess) {
        _ = h.sessions.swapRemove(i);
        break;
    };
    h.cond.broadcast(io);
    h.unlock(io);
    conn.waitUnused();
    for (sess.methods) |m| gpa.free(m);
    gpa.free(sess.methods);
    gpa.free(sess.uuid);
    gpa.destroy(sess);
}

fn registerSession(s: *Server, conn: *h2.Conn, head: SessionHead) !*Session {
    const gpa = s.gpa;
    if (head.uuid.len == 0 or head.uuid.len > 128) return error.NoSession;
    const sess = try gpa.create(Session);
    errdefer gpa.destroy(sess);
    const uuid = try gpa.dupe(u8, head.uuid);
    errdefer gpa.free(uuid);
    const methods = try gpa.alloc([]const u8, head.methods.items.len);
    var n: usize = 0;
    errdefer {
        for (methods[0..n]) |m| gpa.free(m);
        gpa.free(methods);
    }
    for (head.methods.items) |m| {
        methods[n] = try gpa.dupe(u8, m);
        n += 1;
    }
    sess.* = .{ .uuid = uuid, .methods = methods, .conn = conn };
    const h = &s.buildkit;
    h.lock(s.io);
    defer h.unlock(s.io);
    try h.sessions.append(gpa, sess);
    h.cond.broadcast(s.io);
    return sess;
}

/// The session `uuid`, its connection held (`acquireUser`) for the caller to release, once it has
/// come; null if it has not within `join_ms` or `caller` has gone.
fn sessionFor(s: *Server, caller: *h2.Conn, uuid: []const u8) error{Canceled}!?*Session {
    const h = &s.buildkit;
    const deadline = nowMs() + join_ms;
    h.lock(s.io);
    defer h.unlock(s.io);
    while (true) {
        for (h.sessions.items) |x| if (std.mem.eql(u8, x.uuid, uuid)) {
            if (x.conn.isClosed()) break;
            x.conn.acquireUser();
            return x;
        };
        if (caller.isClosed() or nowMs() >= deadline) return null;
        try h.waitUntil(s.io, deadline);
    }
}

// --- the session, tunnelled: the docker-container driver's ---

/// `Control/Session`: the session as a BuildKit of the client's own takes it (buildx's
/// docker-container driver, and so the builder `api_buildx.zig` stands in for): HTTP/2 inside a
/// bidirectional gRPC stream of `BytesMessage`s (BuildKit's grpchijack), where the docker driver
/// upgrades `/session` instead. The session's headers come as the call's metadata. The tunnel is a
/// socket pair: one end is served as `/session` is (`serveSession`), and what the other end reads
/// and writes goes out and comes in as the stream's messages, until either side ends.
fn tunnel(c: *Call) !void {
    const s = c.s;
    var head: SessionHead = .{};
    for (c.st.headers orelse &.{}) |f| {
        if (std.mem.eql(u8, f.name, "x-docker-expose-session-uuid")) {
            head.uuid = f.value;
        } else if (std.mem.eql(u8, f.name, "x-docker-expose-session-grpc-method")) {
            try head.methods.append(c.a, f.value);
        }
    }
    if (head.uuid.len == 0) return c.failWith(.invalid_argument, "a session needs its X-Docker-Expose-Session-Uuid");
    var pair: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS)
        return c.failWith(.resource_exhausted, "the runner could not make the session's tunnel");
    var closed: [2]bool = .{ false, false };
    defer for (pair, closed) |fd, x| if (!x) {
        _ = linux.close(fd);
    };
    const inner = try std.Thread.spawn(.{}, tunnelInner, .{ s, pair[0], &head });
    var inner_joined = false;
    defer if (!inner_joined) {
        _ = linux.shutdown(pair[1], linux.SHUT.RDWR);
        inner.join();
    };
    var out: TunnelOut = .{ .c = c, .end = .{ .fd = pair[1], .wake_fd = s.wake_fd, .write_ms = s.cfg.limits.write_ms } };
    const outward = try std.Thread.spawn(.{}, TunnelOut.run, .{&out});
    // In: the client's messages, their bytes to the session, to the end of its stream.
    const into = out.end.sink();
    var oom = false;
    while (true) {
        const m = (nextTunnelled(c) catch |e| switch (e) {
            error.OutOfMemory => {
                oom = true;
                break;
            },
            else => break,
        }) orelse break;
        defer s.gpa.free(m);
        var r: pb.Reader = .init(m);
        while (r.next() catch break) |f| if (f.num == 1) {
            const bytes = f.bytes() catch break;
            into.write(&.{bytes}) catch break;
        };
    }
    // The client is done: the session sees its end, and what it still says goes out.
    _ = linux.shutdown(pair[1], linux.SHUT.WR);
    inner.join();
    inner_joined = true;
    _ = linux.close(pair[0]);
    closed[0] = true;
    outward.join();
    if (oom) return error.OutOfMemory;
    if (out.failed) return error.Closed;
    return c.ok(null);
}

/// The session's end of the tunnel, served as `/session` is; shut once it ends, so the tunnel's
/// other end sees it.
fn tunnelInner(s: *Server, fd: linux.fd_t, head: *const SessionHead) void {
    serveSession(s, fd, head.*, "");
    _ = linux.shutdown(fd, linux.SHUT.RDWR);
}

/// The next message of the client's on the tunnel's stream, its first byte waited for for as long
/// as the call lasts (a build may say nothing for longer than `h2.Limits.wait_ms`), in `gpa`; null
/// at its end.
fn nextTunnelled(c: *Call) !?[]u8 {
    var first: [1]u8 = undefined;
    while (true) {
        const n = c.st.read(&first) catch |e| switch (e) {
            // Nothing was read: the wait goes on while the connection does.
            error.Timeout => if (c.st.conn.isClosed()) return error.Closed else continue,
            else => return e,
        };
        if (n == 0) return null;
        break;
    }
    var rest: [4]u8 = undefined;
    try c.st.readAll(&rest);
    if (first[0] != 0) return error.BadRequest;
    const len = std.mem.readInt(u32, &rest, .big);
    if (len > h2.max_message) return error.BadRequest;
    const out = try c.s.gpa.alloc(u8, len);
    errdefer c.s.gpa.free(out);
    try c.st.readAll(out);
    return out;
}

/// Out: what the session writes, read from the tunnel and sent as the call's messages
/// (`BytesMessage`), to the tunnel's end.
const TunnelOut = struct {
    c: *Call,
    end: h2.Fd,
    failed: bool = false,

    fn run(t: *TunnelOut) void {
        var buf: [16 + 32 * 1024]u8 = undefined;
        const data_at = 8;
        while (true) {
            if (!t.end.wait(linux.POLL.IN, std.math.maxInt(u64))) return;
            const rc = linux.recvfrom(t.end.fd, buf[data_at..].ptr, buf.len - data_at, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return,
            }
            if (rc == 0) return;
            // `BytesMessage{data = 1}`: its tag and length just before the bytes.
            var lenbuf: [6]u8 = undefined;
            var n: usize = 0;
            var v: usize = rc;
            while (true) {
                const byte: u7 = @truncate(v);
                v >>= 7;
                lenbuf[n] = if (v > 0) @as(u8, byte) | 0x80 else byte;
                n += 1;
                if (v == 0) break;
            }
            const start = data_at - n - 1;
            buf[start] = 0x0a;
            @memcpy(buf[start + 1 .. data_at], lenbuf[0..n]);
            t.c.reply.send(buf[start .. data_at + rc]) catch {
                t.failed = true;
                return;
            };
        }
    }
};

// --- fsutil's DiffCopy, received ---

/// fsutil's packet types (`types.Packet`).
const Packet = struct {
    const stat: u64 = 0;
    const req: u64 = 1;
    const data: u64 = 2;
    const fin: u64 = 3;
    const err: u64 = 4;
};

/// Go's `os.FileMode` bits, as fsutil's `Stat.mode` carries them.
const go_mode = struct {
    const dir: u32 = 1 << 31;
    const symlink: u32 = 1 << 27;
    const device: u32 = 1 << 26;
    const pipe: u32 = 1 << 25;
    const socket: u32 = 1 << 24;
    const setuid: u32 = 1 << 23;
    const setgid: u32 = 1 << 22;
    const char_device: u32 = 1 << 21;
    const sticky: u32 = 1 << 20;
    const irregular: u32 = 1 << 19;
};

const Stat = struct {
    path: []const u8 = "",
    mode: u32 = 0,
    size: u64 = 0,
    mod_ns: i64 = 0,
    linkname: []const u8 = "",

    fn parse(data: []const u8) !Stat {
        var st: Stat = .{};
        var r: pb.Reader = .init(data);
        while (try r.next()) |f| switch (f.num) {
            1 => st.path = try f.bytes(),
            2 => st.mode = @truncate(try f.uint()),
            5 => st.size = try f.uint(),
            6 => st.mod_ns = try f.int64(),
            7 => st.linkname = try f.bytes(),
            else => {},
        };
        return st;
    }

    fn kind(st: Stat) enum { dir, file, hardlink, symlink, skip, refused } {
        const m = st.mode;
        if (m & go_mode.dir != 0) return .dir;
        if (m & go_mode.symlink != 0) return .symlink;
        if (m & go_mode.socket != 0) return .skip;
        if (m & (go_mode.device | go_mode.pipe | go_mode.char_device | go_mode.irregular) != 0) return .refused;
        return if (st.linkname.len > 0) .hardlink else .file;
    }

    /// Its permissions as a tar's mode: rwx, and setuid, setgid and sticky.
    fn perm(st: Stat) u32 {
        var p = st.mode & 0o777;
        if (st.mode & go_mode.setuid != 0) p |= 0o4000;
        if (st.mode & go_mode.setgid != 0) p |= 0o2000;
        if (st.mode & go_mode.sticky != 0) p |= 0o1000;
        return p;
    }
};

/// A path as fsutil sends one: relative, `/`-separated, with no empty, `.` or `..` component.
fn validPath(p: []const u8) bool {
    if (p.len == 0 or p.len > 4096 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| if (c.len == 0 or std.mem.eql(u8, c, ".") or std.mem.eql(u8, c, "..")) return false;
    return std.mem.indexOfScalar(u8, p, 0) == null;
}

/// Where a DiffCopy's files go: a tar (the context, unpacked after by `docker_api`), or memory
/// (the Dockerfile and its ignore files, small and few).
const Into = union(enum) {
    tar: *TarWriter,
    /// The names wanted, each null until it came.
    memory: *std.StringArrayHashMapUnmanaged(?[]const u8),
};

const Copied = struct { entries: u64 = 0, bytes: u64 = 0 };

const FetchError = error{ Transfer, TooLarge } || h2.Error;

/// The directory `dir_name` of the session's, as the CLI sends it (fsutil's DiffCopy, the runner
/// receiving): every entry's stat first, then each regular file's content asked for by its index,
/// one at a time, then FIN both ways. `follow` and `excludes` are sent as fsutil's headers, the
/// client applying them. On `error.Transfer`, `why` says what went wrong.
fn diffCopy(
    a: Allocator,
    sess: *Session,
    dir_name: []const u8,
    follow: []const []const u8,
    excludes: []const []const u8,
    into: Into,
    lim: docker_api.Limits,
    why: *[]const u8,
) FetchError!Copied {
    var extra: std.ArrayList(h2.Header) = .empty;
    try extra.append(a, .{ .name = "dir-name", .value = dir_name });
    for (follow) |p| try extra.append(a, .{ .name = "followpaths", .value = p });
    for (excludes) |p| try extra.append(a, .{ .name = "exclude-patterns", .value = p });
    const st = try h2.call(sess.conn, "/moby.filesync.v1.FileSync/DiffCopy", extra.items);
    defer st.release();
    var stats: std.ArrayList(Stat) = .empty;
    var copied: Copied = .{};
    var packet: std.ArrayList(u8) = .empty;
    // The listing, to its empty STAT.
    while (true) {
        const m = try nextPacket(a, st, &packet, why);
        switch (m.kind) {
            Packet.stat => {},
            Packet.err => return fail(a, why, "the client failed to send {s}: {s}", .{ dir_name, m.data }),
            else => return fail(a, why, "the client sent {s} out of order (a packet of type {d} among the stats)", .{ dir_name, m.kind }),
        }
        if (m.stat.len == 0) break;
        const stat = try a.dupe(u8, m.stat);
        const s = Stat.parse(stat) catch return fail(a, why, "the client sent {s} malformed", .{dir_name});
        if (!validPath(s.path)) return fail(a, why, "the client sent a path that is not one in {s}", .{dir_name});
        copied.entries += 1;
        if (copied.entries > lim.context_entries)
            return failTooLarge(a, why, "{s} has more than {d} entries", .{ dir_name, lim.context_entries });
        try stats.append(a, s);
    }
    // Each entry in order; a regular file's content asked for as it comes.
    for (stats.items, 0..) |s, i| {
        switch (s.kind()) {
            .refused => return fail(a, why, "not supported by zig-runner yet: {s} in the build context, a device or a pipe", .{s.path}),
            .skip => continue,
            .dir, .symlink, .hardlink => switch (into) {
                .tar => |t| try t.entry(s),
                .memory => {},
            },
            .file => {},
        }
        if (s.kind() != .file) continue;
        const wanted = switch (into) {
            .tar => true,
            .memory => |m| m.contains(s.path),
        };
        if (!wanted) continue;
        if (s.size > lim.context_bytes -| copied.bytes)
            return failTooLarge(a, why, "{s} is over this job's limit of {d} MiB", .{ dir_name, lim.context_bytes >> 20 });
        if (into == .memory and s.size > max_small_file)
            return failTooLarge(a, why, "{s} in {s} is over {d} KiB", .{ s.path, dir_name, max_small_file >> 10 });
        var req: pb.Writer = .init(a);
        try req.uint(1, Packet.req);
        try req.uint(3, i);
        try h2.writeMessage(st, req.bytesWritten(), false);
        var body: std.ArrayList(u8) = .empty;
        if (into == .tar) try into.tar.entry(s);
        var got: u64 = 0;
        while (true) {
            const m = try nextPacket(a, st, &packet, why);
            if (m.kind == Packet.err) return fail(a, why, "the client failed to send {s}: {s}", .{ s.path, m.data });
            if (m.kind != Packet.data or m.id != i) return fail(a, why, "the client sent {s} out of order", .{dir_name});
            if (m.data.len == 0) break;
            got += m.data.len;
            if (got > s.size) return fail(a, why, "{s} changed while it was sent", .{s.path});
            switch (into) {
                .tar => |t| t.w.writeAll(m.data) catch return fail(a, why, "the build context could not be written", .{}),
                .memory => try body.appendSlice(a, m.data),
            }
        }
        if (got != s.size) return fail(a, why, "{s} changed while it was sent", .{s.path});
        copied.bytes += got;
        switch (into) {
            .tar => |t| t.pad(got) catch return fail(a, why, "the build context could not be written", .{}),
            .memory => |m| m.getPtr(s.path).?.* = body.items,
        }
    }
    // Done: FIN, the client's FIN, and the call's end.
    var fin: pb.Writer = .init(a);
    try fin.uint(1, Packet.fin);
    try h2.writeMessage(st, fin.bytesWritten(), true);
    while (true) {
        const raw = h2.readMessageInto(st, a, &packet, h2.max_message) catch |e| switch (e) {
            error.Closed, error.Reset, error.Timeout, error.Canceled, error.OutOfMemory => |x| return x,
            else => return fail(a, why, "the client's answer to {s} is malformed", .{dir_name}),
        };
        if (raw == null) break;
    }
    const ended = try h2.ended(st, a);
    if (ended.status != .ok) return fail(a, why, "the client failed to send {s}: {s}", .{ dir_name, ended.message });
    return copied;
}

const Received = struct {
    kind: u64 = 0,
    stat: []const u8 = "",
    id: u64 = 0,
    data: []const u8 = "",

    fn parse(raw: []const u8) pb.Error!Received {
        var p: Received = .{};
        var r: pb.Reader = .init(raw);
        while (try r.next()) |f| switch (f.num) {
            1 => p.kind = try f.uint(),
            2 => p.stat = try f.bytes(),
            3 => p.id = try f.uint(),
            4 => p.data = try f.bytes(),
            else => {},
        };
        return p;
    }
};

/// The client's next packet, in `buf` until the one after it.
fn nextPacket(a: Allocator, st: *h2.Stream, buf: *std.ArrayList(u8), why: *[]const u8) FetchError!Received {
    const maybe = h2.readMessageInto(st, a, buf, h2.max_message) catch |e| switch (e) {
        error.Closed, error.Reset, error.Timeout, error.Canceled, error.OutOfMemory => |x| return x,
        else => return fail(a, why, "the client's files came malformed", .{}),
    };
    const raw = maybe orelse {
        const ended = try h2.ended(st, a);
        return fail(a, why, "the client ended the transfer early{s}{s}", .{
            if (ended.message.len > 0) ": " else "", ended.message,
        });
    };
    return Received.parse(raw) catch fail(a, why, "the client's files came malformed", .{});
}

fn fail(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) FetchError {
    why.* = std.fmt.allocPrint(a, fmt, args) catch "the transfer failed";
    return error.Transfer;
}

fn failTooLarge(a: Allocator, why: *[]const u8, comptime fmt: []const u8, args: anytype) FetchError {
    why.* = std.fmt.allocPrint(a, fmt, args) catch "the transfer is too large";
    return error.TooLarge;
}

/// A tar of what a DiffCopy received: ustar headers, PAX records for what does not fit, every
/// entry the runner's (the context's owners are not kept, as `docker build` does not keep them).
const TarWriter = struct {
    a: Allocator,
    w: *std.Io.Writer,

    const block = 512;

    fn entry(t: *TarWriter, s: Stat) FetchError!void {
        const typeflag: u8, const link: []const u8, const size: u64 = switch (s.kind()) {
            .dir => .{ '5', "", 0 },
            .symlink => .{ '2', s.linkname, 0 },
            .hardlink => blk: {
                if (!validPath(s.linkname)) return error.Transfer;
                break :blk .{ '1', s.linkname, 0 };
            },
            .file => .{ '0', "", s.size },
            .skip, .refused => return,
        };
        const path = if (typeflag == '5') try std.fmt.allocPrint(t.a, "{s}/", .{s.path}) else s.path;
        // Before 1970 is 0.
        const mtime = std.math.cast(u64, @divTrunc(s.mod_ns, std.time.ns_per_s)) orelse 0;
        t.header(path, link, typeflag, s.perm(), size, mtime) catch return error.Transfer;
    }

    fn header(t: *TarWriter, path: []const u8, link: []const u8, typeflag: u8, mode: u32, size: u64, mtime: u64) !void {
        var pax: std.Io.Writer.Allocating = .init(t.a);
        if (path.len > 100) try oci_push.paxRecord(&pax.writer, "path", path);
        if (link.len > 100) try oci_push.paxRecord(&pax.writer, "linkpath", link);
        if (size > 0o77777777777) try oci_push.paxRecord(&pax.writer, "size", try std.fmt.allocPrint(t.a, "{d}", .{size}));
        const records = pax.written();
        if (records.len > 0) {
            try t.ustar("PaxHeader", "", 'x', 0o644, records.len, 0);
            try t.w.writeAll(records);
            try t.pad(records.len);
        }
        try t.ustar(path, link, typeflag, mode, size, mtime);
    }

    fn ustar(t: *TarWriter, path: []const u8, link: []const u8, typeflag: u8, mode: u32, size: u64, mtime: u64) !void {
        var b: [block]u8 = @splat(0);
        const name = path[0..@min(path.len, 100)];
        @memcpy(b[0..name.len], name);
        oci_push.octal(b[100..108], mode);
        oci_push.octal(b[108..116], 0);
        oci_push.octal(b[116..124], 0);
        oci_push.octal(b[124..136], @min(size, 0o77777777777));
        oci_push.octal(b[136..148], @min(mtime, 0o77777777777));
        b[156] = typeflag;
        const l = link[0..@min(link.len, 100)];
        @memcpy(b[157..][0..l.len], l);
        @memcpy(b[257..265], "ustar\x0000");
        @memset(b[148..156], ' ');
        var sum: u32 = 0;
        for (b) |c| sum += c;
        oci_push.octal(b[148..155], sum);
        try t.w.writeAll(&b);
    }

    fn pad(t: *TarWriter, size: u64) !void {
        const rest = std.math.lossyCast(usize, size % block);
        if (rest > 0) try t.w.splatByteAll(0, block - rest);
    }

    fn finish(t: *TarWriter) !void {
        try t.w.splatByteAll(0, 2 * block);
    }
};

/// `.dockerignore`'s patterns as BuildKit's `dockerignore.ReadAll` gives them to fsutil: comment
/// lines dropped, each pattern trimmed and cleaned, a leading `/` dropped, `!` kept.
fn ignorePatterns(a: Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len > 0 and line[0] == '#') continue;
        var p = std.mem.trim(u8, line, " \t\r\n\x0b\x0c");
        if (p.len == 0) continue;
        const invert = p[0] == '!';
        if (invert) p = std.mem.trim(u8, p[1..], " \t\r\n\x0b\x0c");
        if (p.len > 0) {
            p = try cleanPath(a, p);
            if (p.len > 1 and p[0] == '/') p = p[1..];
        }
        try out.append(a, if (invert) try std.fmt.allocPrint(a, "!{s}", .{p}) else p);
    }
    return out.items;
}

/// Go's `path.Clean`.
fn cleanPath(a: Allocator, p: []const u8) ![]const u8 {
    const rooted = p[0] == '/';
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| {
        if (c.len == 0 or std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) {
            if (parts.items.len > 0 and !std.mem.eql(u8, parts.items[parts.items.len - 1], "..")) {
                _ = parts.pop();
                continue;
            }
            if (rooted) continue;
        }
        try parts.append(a, c);
    }
    const joined = try std.mem.join(a, "/", parts.items);
    if (rooted) return std.fmt.allocPrint(a, "/{s}", .{joined});
    return if (joined.len == 0) "." else joined;
}

// --- builds ---

const Attr = struct { key: []const u8, value: []const u8 };

/// One build by its `ref`: what `Control/Solve` asked, what the gateway made, and its status.
/// Made by whichever of its calls comes first, freed when the last lets go (`refs`). Behind the
/// hub's `mu`, but `arena`'s use by the one thread that builds (`LLBBridge/Solve`) before it
/// publishes.
const Build = struct {
    arena: std.heap.ArenaAllocator,
    ref: []const u8,
    refs: u32 = 0,
    /// `Control/Solve` has said what the build is.
    solving: bool = false,
    session: []const u8 = "",
    attrs: []const Attr = &.{},
    export_names: []const []const u8 = &.{},
    push: bool = false,
    /// No exporter: buildx's probe, or a build only checked.
    exports: bool = false,
    /// Which: `moby` and `image` keep it in the job's index (and push it); `oci` and `docker`
    /// send it to the client as a layout's tar (`exportLayout`).
    exporter: Exporter = .moby,
    provenance: ?Provenance = null,
    /// What `--cache-from` and `--cache-to` asked (`type=gha`, the one served: by the store).
    cache: CacheUse = .{},
    started_ms: i64 = 0,
    /// What the gateway built, by the id its reference was given.
    image: ?docker_images.Image = null,
    /// What a `mode=max` provenance says of how: the Dockerfile and the builder's plan.
    dockerfile_text: []const u8 = "",
    plan: []const docker_api.BuildStage = &.{},
    /// The secrets its RUNs mount, by id (never a value), as its provenance lists them.
    secrets: []const dockerfile.SecretUse = &.{},
    result_id: []const u8 = "",
    /// `LLBBridge/Return` came: the reference it returned, or the error.
    returned: bool = false,
    return_ref: []const u8 = "",
    return_error: ?[]const u8 = null,
    /// Its status, each a `StatusResponse` message; `done` once no more come.
    events: std.ArrayList([]const u8) = .empty,
    /// The `Control/Status` calls of it still under way (`Said.finish` waits for them).
    status_calls: u32 = 0,
    status_bytes: usize = 0,
    cut: bool = false,
    done: bool = false,
    vertexes: u32 = 0,
};

/// The build `ref`, made if it is not there yet, held (`release`).
fn holdBuild(s: *Server, ref: []const u8) !*Build {
    const h = &s.buildkit;
    h.lock(s.io);
    defer h.unlock(s.io);
    for (h.builds.items) |b| if (std.mem.eql(u8, b.ref, ref)) {
        b.refs += 1;
        return b;
    };
    const b = try s.gpa.create(Build);
    errdefer s.gpa.destroy(b);
    b.* = .{ .arena = .init(s.gpa), .ref = "" };
    errdefer b.arena.deinit();
    b.ref = try b.arena.allocator().dupe(u8, ref);
    try h.builds.append(s.gpa, b);
    b.refs = 1;
    return b;
}

/// A build whose Solve is refused: counted, and its gateway's waiting calls told at once.
fn refusedBuild(s: *Server, ref: []const u8) void {
    s.bump("unsupported");
    const h = &s.buildkit;
    h.lock(s.io);
    defer h.unlock(s.io);
    h.refused.add(ref);
    h.cond.broadcast(s.io);
}

fn release(s: *Server, b: *Build) void {
    const h = &s.buildkit;
    h.lock(s.io);
    b.refs -= 1;
    const last = b.refs == 0;
    if (last) for (h.builds.items, 0..) |x, i| if (x == b) {
        _ = h.builds.swapRemove(i);
        break;
    };
    h.unlock(s.io);
    if (last) {
        b.arena.deinit();
        s.gpa.destroy(b);
    }
}

/// Waits until `Control/Solve` has said what `b` is; false if it has not in `join_ms`, or `caller`
/// went.
fn waitSolving(s: *Server, b: *Build, caller: *h2.Conn) error{Canceled}!bool {
    const h = &s.buildkit;
    const deadline = nowMs() + join_ms;
    h.lock(s.io);
    defer h.unlock(s.io);
    while (!b.solving) {
        if (caller.isClosed() or nowMs() >= deadline or h.wasRefused(b.ref)) return false;
        try h.waitUntil(s.io, deadline);
    }
    return true;
}

// --- status: BuildKit's vertexes and logs ---

/// What a build says, as `Control/Status` streams it: a vertex per phase (named as BuildKit names
/// its own) and per RUN, each started and completed, and the output as the current one's logs.
const Said = struct {
    s: *Server,
    b: *Build,
    current: ?[]const u8 = null,
    current_name: []const u8 = "",
    current_started: i128 = 0,

    fn progress(said: *Said) docker_api.Progress {
        return .{ .ptr = said, .sayFn = say };
    }

    /// A vertex `name`, started now: the one before it completed.
    fn begin(said: *Said, name: []const u8) void {
        said.end(null);
        const h = &said.s.buildkit;
        h.lock(said.s.io);
        defer h.unlock(said.s.io);
        const a = said.b.arena.allocator();
        said.b.vertexes += 1;
        var sum: [32]u8 = undefined;
        Sha256.hash(std.fmt.allocPrint(a, "zig-runner {s} {d}", .{ said.b.ref, said.b.vertexes }) catch return, &sum, .{});
        said.current = std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)}) catch return;
        said.current_name = a.dupe(u8, name) catch return;
        said.current_started = nowNs();
        said.emitLocked(vertexMessage(a, said.current.?, said.current_name, said.current_started, null, null) catch return);
    }

    /// The current vertex completed, with `err` when it failed.
    fn end(said: *Said, err: ?[]const u8) void {
        const v = said.current orelse return;
        const h = &said.s.buildkit;
        h.lock(said.s.io);
        defer h.unlock(said.s.io);
        const a = said.b.arena.allocator();
        said.emitLocked(vertexMessage(a, v, said.current_name, said.current_started, nowNs(), err) catch return);
        said.current = null;
    }

    fn log(said: *Said, text: []const u8) void {
        if (said.current == null) said.begin("[zig-runner] build");
        const h = &said.s.buildkit;
        h.lock(said.s.io);
        defer h.unlock(said.s.io);
        const a = said.b.arena.allocator();
        var vl: pb.Writer = .init(a);
        vl.bytes(1, said.current.?) catch return;
        vl.bytes(2, timestamp(a, nowNs()) catch return) catch return;
        vl.uint(3, 1) catch return;
        vl.bytes(4, text) catch return;
        var msg: pb.Writer = .init(a);
        msg.bytesAlways(3, vl.bytesWritten()) catch return;
        said.emitLocked(msg.bytesWritten());
    }

    fn emitLocked(said: *Said, msg: []const u8) void {
        const b = said.b;
        if (b.status_bytes + msg.len > max_status_bytes) {
            b.cut = true;
            return;
        }
        b.status_bytes += msg.len;
        b.events.append(b.arena.allocator(), msg) catch return;
        said.s.buildkit.cond.broadcast(said.s.io);
    }

    /// The builder's text: `RUN <script>` begins a step of its own, anything else is the step's
    /// output.
    fn say(ptr: *anyopaque, text: []const u8) void {
        const said: *Said = @ptrCast(@alignCast(ptr));
        if (std.mem.startsWith(u8, text, "RUN ")) {
            const line = std.mem.trimEnd(u8, text, "\n");
            var buf: [300]u8 = undefined;
            said.begin(std.fmt.bufPrint(&buf, "[zig-runner] {s}", .{line[0..@min(line.len, 280)]}) catch "[zig-runner] RUN");
            return;
        }
        said.log(text);
    }

    /// The build's status is all said: `Control/Status` ends, and has ended when this returns
    /// (every call of it has sent its last, or gone), unless `caller` went first. The Solve's
    /// answer comes after: buildx gives the status 3 s from the answer to end, and cancels it
    /// after that (BuildKit's `client.solve`), which failed builds on a loaded machine (#889).
    fn finish(said: *Said, caller: *h2.Conn) void {
        const h = &said.s.buildkit;
        h.lock(said.s.io);
        defer h.unlock(said.s.io);
        said.b.done = true;
        h.cond.broadcast(said.s.io);
        while (said.b.status_calls > 0 and !caller.isClosed())
            h.waitUntil(said.s.io, nowMs() + 60_000) catch return;
    }
};

fn vertexMessage(a: Allocator, digest: []const u8, name: []const u8, started: i128, completed: ?i128, err: ?[]const u8) ![]const u8 {
    var v: pb.Writer = .init(a);
    try v.bytes(1, digest);
    try v.bytes(3, name);
    try v.bytes(5, try timestamp(a, started));
    if (completed) |c| try v.bytes(6, try timestamp(a, c));
    if (err) |e| try v.bytes(7, e);
    var msg: pb.Writer = .init(a);
    try msg.bytesAlways(1, v.bytesWritten());
    return msg.bytesWritten();
}

/// `google.protobuf.Timestamp`.
fn timestamp(a: Allocator, ns: i128) ![]const u8 {
    var t: pb.Writer = .init(a);
    try t.int(1, std.math.cast(i64, @divFloor(ns, std.time.ns_per_s)) orelse return error.TimeOutOfRange);
    try t.uint(2, std.math.comptimeMod(ns, std.time.ns_per_s));
    return t.bytesWritten();
}

// --- /grpc: the runner's gRPC server ---

/// One `/grpc` connection: its calls, each on a thread of its own.
const Calls = struct {
    s: *Server,
    /// The provenance environment of the builder the connection is to (`serveExecStream`).
    env: []const u8 = "",
    mu: std.Io.Mutex = .init,
    threads: std.ArrayList(std.Thread) = .empty,
    iface: h2.Conn.OnStream = .{ .onFn = onStream },

    fn onStream(on: *h2.Conn.OnStream, st: *h2.Stream) void {
        const calls: *Calls = @fieldParentPtr("iface", on);
        st.conn.acquireUser();
        const t = std.Thread.spawn(.{}, serveCall, .{ calls.s, st, calls.env }) catch {
            st.release();
            st.conn.releaseUser();
            return;
        };
        calls.mu.lockUncancelable(calls.s.io);
        defer calls.mu.unlock(calls.s.io);
        calls.threads.append(calls.s.gpa, t) catch t.detach();
    }
};

/// `/grpc`, upgraded: BuildKit's services served on `fd` until the CLI goes or the job ends.
pub fn serveGrpc(s: *Server, fd: linux.fd_t, initial: []const u8) void {
    serveOn(s, fd, initial, false, "");
}

/// `buildctl dial-stdio` in the docker-container driver's builder (`api_buildx.zig`): the same
/// services, on an exec's hijacked connection. The client's bytes come raw, as an exec's stdin;
/// the runner's go as its stdout does, in Docker's multiplexed frames.
pub fn serveExecStream(s: *Server, fd: linux.fd_t, initial: []const u8, env: []const u8) void {
    serveOn(s, fd, initial, true, env);
}

/// What the connection writes, each write one frame of stream 1 (stdout): an 8-byte head (the
/// stream, three zeros, the length) and the bytes. A write is the connection's whole (`h2.Conn`
/// writes under its lock), so frames never interleave.
const Framed = struct {
    end: *h2.Fd,
    iface: h2.Sink = .{ .writeFn = write },

    fn write(sink: *h2.Sink, parts: []const []const u8) error{Gone}!void {
        const f: *Framed = @fieldParentPtr("iface", sink);
        var total: usize = 0;
        for (parts) |p| total += p.len;
        var head: [8]u8 = .{ 1, 0, 0, 0, 0, 0, 0, 0 };
        std.mem.writeInt(u32, head[4..8], std.math.cast(u32, total) orelse return error.Gone, .big);
        const inner = f.end.sink();
        try inner.write(&.{&head});
        try inner.write(parts);
    }
};

/// `env`: what the builds' provenance adds to its environment (`Provenance.env`), a JSON object
/// or "".
fn serveOn(s: *Server, fd: linux.fd_t, initial: []const u8, framed: bool, env: []const u8) void {
    var end: h2.Fd = .{ .fd = fd, .wake_fd = s.wake_fd, .write_ms = s.cfg.limits.write_ms };
    var frames: Framed = .{ .end = &end };
    var calls: Calls = .{ .s = s, .env = env };
    var conn: h2.Conn = .init(s.gpa, s.io, .server, if (framed) &frames.iface else end.sink());
    conn.on_stream = &calls.iface;
    conn.start() catch return;
    conn.run(&end, initial);
    // Every call waiting on the hub sees its connection gone.
    s.buildkit.broadcast(s.io);
    conn.waitUnused();
    for (calls.threads.items) |t| t.join();
    calls.threads.deinit(s.gpa);
    conn.deinit();
}

const Call = struct {
    s: *Server,
    st: *h2.Stream,
    a: Allocator,
    reply: h2.Reply,
    /// Its connection's builder's provenance environment (`Calls.env`).
    env: []const u8 = "",
    /// A `Control/Solve`'s build status, ended before the call is answered.
    said: ?*Said = null,

    fn header(c: *Call, name: []const u8) []const u8 {
        return h2.field(c.st.headers orelse &.{}, name) orelse "";
    }

    /// The call's one request message (an empty one when none came).
    fn request(c: *Call) ![]const u8 {
        const m = h2.readMessage(c.st, c.a, h2.max_message) catch |e| switch (e) {
            error.Closed, error.Reset, error.Timeout, error.Canceled, error.OutOfMemory => |x| return x,
            else => return error.BadRequest,
        };
        return m orelse "";
    }

    fn ok(c: *Call, payload: ?[]const u8) !void {
        if (c.said) |said| said.finish(c.st.conn);
        if (payload) |p| try c.reply.send(p);
        try c.reply.finish(c.a, .ok, "");
    }

    fn failWith(c: *Call, status: h2.Status, message: []const u8) !void {
        if (c.said) |said| said.finish(c.st.conn);
        try c.reply.finish(c.a, status, message);
    }

    /// The call's failure, said if the client is still there to hear it.
    fn tell(c: *Call, status: h2.Status, message: []const u8) void {
        c.failWith(status, message) catch |e| std.log.debug("buildkit: a call's failure ({s}) not said: {t}", .{ message, e });
    }
};

fn serveCall(s: *Server, st: *h2.Stream, env: []const u8) void {
    // Read before `release`, which may free the stream.
    const conn = st.conn;
    defer conn.releaseUser();
    defer st.release();
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    var c: Call = .{ .s = s, .st = st, .a = arena.allocator(), .reply = .{ .s = st }, .env = env };
    const path = c.header(":path");
    dispatch(&c, path) catch |e| switch (e) {
        // The client went, or the job's end canceled it: no one to tell.
        error.Closed, error.Reset, error.Timeout, error.Canceled => {},
        error.BadRequest => c.tell(.invalid_argument, "the request is not one this method takes"),
        error.OutOfMemory => c.tell(.resource_exhausted, "the runner ran out of memory for this call"),
        else => c.tell(.internal, @errorName(e)),
    };
}

const control = "/moby.buildkit.v1.Control/";
const bridge = "/moby.buildkit.v1.frontend.LLBBridge/";

fn dispatch(c: *Call, path: []const u8) !void {
    if (std.mem.eql(u8, path, control ++ "ListWorkers")) return listWorkers(c);
    if (std.mem.eql(u8, path, control ++ "Info")) return info(c);
    if (std.mem.eql(u8, path, control ++ "Status")) return streamStatus(c);
    if (std.mem.eql(u8, path, control ++ "Solve")) return solve(c);
    if (std.mem.eql(u8, path, control ++ "ListenBuildHistory")) return history(c);
    if (std.mem.eql(u8, path, control ++ "Session")) return tunnel(c);
    if (std.mem.eql(u8, path, bridge ++ "Ping")) return ping(c);
    if (std.mem.eql(u8, path, bridge ++ "Solve")) return gatewaySolve(c);
    if (std.mem.eql(u8, path, bridge ++ "Return")) return gatewayReturn(c);
    if (std.mem.eql(u8, path, "/containerd.services.content.v1.Content/Info")) return contentInfo(c);
    if (std.mem.eql(u8, path, "/containerd.services.content.v1.Content/Read")) return contentRead(c);
    if (std.mem.eql(u8, path, "/opentelemetry.proto.collector.trace.v1.TraceService/Export")) {
        // buildx's traces: taken, and dropped.
        _ = try c.request();
        return c.ok("");
    }
    // Answered at once, before anything of the request is read: never a hang.
    c.s.bump("unsupported");
    var buf: [300]u8 = undefined;
    const shown = path[0..@min(path.len, 200)];
    for (shown) |ch| if (ch < 0x20 or ch >= 0x7f) return c.failWith(.unimplemented, "not supported by zig-runner yet: this BuildKit method");
    return c.failWith(.unimplemented, std.fmt.bufPrint(&buf, "not supported by zig-runner yet: BuildKit's {s}", .{shown}) catch "not supported");
}

fn archName() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => @tagName(builtin.cpu.arch),
    };
}

/// The one worker: this machine's linux. The snapshotter label is what tells buildx the daemon
/// stores images the containerd way, which its attestations need.
fn workerRecord(c: *Call) ![]const u8 {
    const a = c.a;
    var w: pb.Writer = .init(a);
    try w.bytes(1, "zig-runner");
    const host = if (c.s.cfg.hostname.len > 0) c.s.cfg.hostname else "zig-runner";
    try w.mapEntry(2, "org.mobyproject.buildkit.worker.executor", "zig-runner-native");
    try w.mapEntry(2, "org.mobyproject.buildkit.worker.hostname", host);
    try w.mapEntry(2, "org.mobyproject.buildkit.worker.network", "host");
    try w.mapEntry(2, "org.mobyproject.buildkit.worker.snapshotter", "zig-runner");
    var p: pb.Writer = .init(a);
    try p.bytes(1, archName());
    try p.bytes(2, "linux");
    try w.bytesAlways(3, p.bytesWritten());
    return w.bytesWritten();
}

fn listWorkers(c: *Call) !void {
    _ = try c.request();
    var out: pb.Writer = .init(c.a);
    try out.bytesAlways(1, try workerRecord(c));
    return c.ok(out.bytesWritten());
}

/// The BuildKit version the CLI is told: the one whose API buildx's docker driver was captured
/// against, what the gates on it (build-push-action's) are about.
const buildkit_version = "v0.26.2";

fn info(c: *Call) !void {
    _ = try c.request();
    var v: pb.Writer = .init(c.a);
    try v.bytes(1, "github.com/moby/buildkit");
    try v.bytes(2, buildkit_version);
    try v.bytes(3, "zig-runner");
    var out: pb.Writer = .init(c.a);
    try out.bytesAlways(1, v.bytesWritten());
    return c.ok(out.bytesWritten());
}

/// The gateway's capabilities: what lets buildx's gateway client return a result (and the probe
/// tell it attestations are served). The LLB capabilities are those the client checks before it
/// sends what needs them. buildx leaves a `type=gha` or `type=s3` cache out of the Solve, saying
/// nothing, unless `cache.gha` or `cache.s3` is here: both are, so that gha is carried out (by
/// the store, `checkCache`) and s3 skipped with a warning, not dropped unseen.
const frontend_caps = [_][]const u8{
    "frontend.caps", "gateway.solve.metadata", "proto.refarray",     "return",
    "returnmap",     "solve.base",             "solve.inlinereturn",
};
const llb_caps = [_][]const u8{
    "exporter.image.attestations", "source.local", "source.image", "cache.gha", "cache.s3",
};

fn ping(c: *Call) !void {
    _ = try c.request();
    var out: pb.Writer = .init(c.a);
    for (frontend_caps) |id| try out.bytesAlways(1, try capOf(c.a, id));
    for (llb_caps) |id| try out.bytesAlways(2, try capOf(c.a, id));
    try out.bytesAlways(3, try workerRecord(c));
    return c.ok(out.bytesWritten());
}

fn capOf(a: Allocator, id: []const u8) ![]const u8 {
    var w: pb.Writer = .init(a);
    try w.bytes(1, id);
    try w.boolean(2, true);
    return w.bytesWritten();
}

/// `Control/Status`: the build's status as it comes, to its end. A build not there yet is made:
/// buildx asks for its status before it asks for it.
fn streamStatus(c: *Call) !void {
    const req = try c.request();
    var ref: []const u8 = "";
    var r: pb.Reader = .init(req);
    while (r.next() catch return error.BadRequest) |f| if (f.num == 1) {
        ref = f.bytes() catch return error.BadRequest;
    };
    if (ref.len == 0) return c.failWith(.invalid_argument, "a status needs a build's ref");
    const s = c.s;
    const b = try holdBuild(s, ref);
    defer release(s, b);
    const h = &s.buildkit;
    h.lock(s.io);
    // Made by this call for a ref whose Solve answered already, and is no longer kept.
    const late = !b.solving and !b.done and h.ended.has(ref);
    b.status_calls += 1;
    h.unlock(s.io);
    defer {
        h.lock(s.io);
        b.status_calls -= 1;
        h.cond.broadcast(s.io);
        h.unlock(s.io);
    }
    if (late) return c.ok(null);
    var sent: usize = 0;
    while (true) {
        h.lock(s.io);
        while (sent == b.events.items.len and !b.done and !c.st.conn.isClosed()) h.waitUntil(s.io, nowMs() + 60_000) catch |e| {
            h.unlock(s.io);
            return e;
        };
        const upto = b.events.items.len;
        // The list itself is copied: an append after the unlock may move it (the messages stay
        // in the build's arena while it is held).
        const events = c.a.dupe([]const u8, b.events.items[sent..upto]) catch |e| {
            h.unlock(s.io);
            return e;
        };
        const done = b.done and sent == upto;
        const gone = c.st.conn.isClosed();
        h.unlock(s.io);
        if (gone) return;
        if (done) break;
        for (events) |m| try c.reply.send(m);
        sent = upto;
    }
    return c.ok(null);
}

// --- Control/Solve ---

const Refusal = error{Refused};

const Exporter = enum {
    /// Docker's own (the `docker` driver's): the image in the job's index, pushed when asked.
    moby,
    /// BuildKit's registry exporter, as the docker-container driver's `--push` asks it.
    image,
    /// An OCI layout's tar, sent to the client: `--load` on the docker-container driver, or
    /// `--output type=oci`.
    oci,
    /// The same with Docker's `manifest.json` (`--output type=docker`).
    docker,
};

/// What a build's `Control/Solve` asks, or what of it is not served (`why`).
fn parseSolve(a: Allocator, req: []const u8, b: *Build, why: *[]const u8) !void {
    var r: pb.Reader = .init(req);
    var attrs: std.ArrayList(Attr) = .empty;
    var old_exporter: []const u8 = "";
    var old_attrs: std.ArrayList(Attr) = .empty;
    var exporters: std.ArrayList(struct { kind: []const u8, attrs: []const Attr }) = .empty;
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => b.ref = try a.dupe(u8, f.bytes() catch return error.BadRequest),
        2 => if ((f.bytes() catch return error.BadRequest).len > 0) return refuse(why, "an LLB definition (only a Dockerfile is built, by the runner)"),
        3 => old_exporter = f.bytes() catch return error.BadRequest,
        4 => try old_attrs.append(a, try attrOf(a, f)),
        5 => b.session = try a.dupe(u8, f.bytes() catch return error.BadRequest),
        6 => if ((f.bytes() catch return error.BadRequest).len > 0) return refuse(why, "a frontend of the daemon's (BuildKit's gateway is the client's here)"),
        7 => try attrs.append(a, try attrOf(a, f)),
        8 => try cacheOptionsOf(a, f.bytes() catch return error.BadRequest, &b.cache, why),
        9 => return refuse(why, "entitlements (--allow)"),
        10 => return refuse(why, "a frontend's inputs (--build-context)"),
        11 => {},
        12 => return refuse(why, "a source policy"),
        13 => {
            var er: pb.Reader = .init(f.bytes() catch return error.BadRequest);
            var kind: []const u8 = "";
            var eattrs: std.ArrayList(Attr) = .empty;
            while (er.next() catch return error.BadRequest) |g| switch (g.num) {
                1 => kind = g.bytes() catch return error.BadRequest,
                2 => try eattrs.append(a, try attrOf(a, g)),
                else => return refuse(why, "an exporter's option not known here"),
            };
            try exporters.append(a, .{ .kind = kind, .attrs = eattrs.items });
        },
        14 => if ((f.uint() catch return error.BadRequest) != 0) return refuse(why, "an exporter on the client's side (--output type=local or tar)"),
        15 => return refuse(why, "a source policy"),
        else => return refuse(why, try std.fmt.allocPrint(a, "BuildKit's Solve field {d}", .{f.num})),
    };
    b.attrs = attrs.items;
    // A `--no-cache` build's layers are kept under keys salted with its own (`dockerfile.Sources`):
    // a gha export of them is not one later builds read, and its status says so.
    for (attrs.items) |at| if (std.mem.eql(u8, at.key, "no-cache")) {
        b.cache.fresh = true;
    };
    if (exporters.items.len == 0 and old_exporter.len > 0)
        try exporters.append(a, .{ .kind = old_exporter, .attrs = old_attrs.items });
    if (exporters.items.len > 1) return refuse(why, "more than one output");
    if (exporters.items.len == 1) {
        const e = exporters.items[0];
        b.exporter = std.meta.stringToEnum(Exporter, e.kind) orelse return refuse(why, try std.fmt.allocPrint(a, "the {s} exporter " ++
            "(--output type={s}); the job's images are its Docker API's, --load and --push", .{ try clean(a, e.kind), try clean(a, e.kind) }));
        b.exports = true;
        const layout = b.exporter == .oci or b.exporter == .docker;
        var names: std.ArrayList([]const u8) = .empty;
        for (e.attrs) |at| {
            if (std.mem.eql(u8, at.key, "name")) {
                var it = std.mem.splitScalar(u8, at.value, ',');
                while (it.next()) |n| if (std.mem.trim(u8, n, " ").len > 0) try names.append(a, std.mem.trim(u8, n, " "));
            } else if (std.mem.eql(u8, at.key, "push") and (!layout or std.mem.eql(u8, at.value, "false"))) {
                b.push = std.mem.eql(u8, at.value, "true") or std.mem.eql(u8, at.value, "1");
                if (!b.push and !std.mem.eql(u8, at.value, "false") and !std.mem.eql(u8, at.value, "0"))
                    return refuse(why, "an output's push that is neither true nor false");
            } else if (std.mem.eql(u8, at.key, "unpack") and !layout and
                (std.mem.eql(u8, at.value, "true") or std.mem.eql(u8, at.value, "false")))
            {
                // The job's images are unpacked: what `unpack` asks. buildx 0.31 and later ask
                // `false` of a push (with --push or type=registry), to save the unpacking: the
                // docker driver's image is still the job's, as the daemon's image store keeps
                // it, and the image exporter's is kept nowhere but the registry here.
            } else if (std.mem.eql(u8, at.key, "load") and
                (std.mem.eql(u8, at.value, "true") or std.mem.eql(u8, at.value, "false")))
            {
                // Compose 2's, for every image it builds, which BuildKit's exporters never read:
                // the image is the job's (the docker driver's), or the client loads the layout.
            } else if (std.mem.eql(u8, at.key, "prefer-image-digest")) {
                // buildx's own, which BuildKit's exporters never read: buildx sets it when the
                // daemon stores images the containerd way (`docker load` of a layout, from 0.30;
                // the docker driver's image, from 0.36, by the worker's snapshotter label), and
                // then drops containerimage.config.digest from the answer, so --iidfile and the
                // metadata name the image by containerimage.digest. That is already the image's
                // ID here, or what a push sent: nothing for the runner to do.
            } else {
                return refuse(why, try std.fmt.allocPrint(a, "the output's option {s}", .{try clean(a, at.key)}));
            }
        }
        b.export_names = names.items;
        if (b.push and names.items.len == 0) return refuse(why, "a push with no tag (-t)");
        // BuildKit's image exporter keeps an image only in its own store: here, only a push of it.
        if (b.exporter == .image and !b.push) return refuse(why, "the image exporter without a push " ++
            "(--output type=image): the job's images are its Docker API's, --load and --push");
    }
}

fn attrOf(a: Allocator, f: pb.Field) !Attr {
    const e = pb.mapEntry(f.bytes() catch return error.BadRequest) catch return error.BadRequest;
    return .{ .key = try a.dupe(u8, e.key), .value = try a.dupe(u8, e.value) };
}

/// What a build's `--cache-from` and `--cache-to` asked, once checked (`checkCache`): `type=gha`,
/// which the runner's layer store carries out, and the caches skipped, said in the status.
const CacheUse = struct {
    imports: bool = false,
    exports: bool = false,
    /// `--no-cache`: the build's layers are its own (`dockerfile.Sources.no_cache`).
    fresh: bool = false,
    skipped: std.ArrayList(SkippedCache) = .empty,
};

/// A cache import or export of a type BuildKit's, not the store, would serve: by its type alone
/// (its attributes may hold a credential, and are never said).
const SkippedCache = struct {
    kind: []const u8,
    exporting: bool,
};

/// BuildKit's `CacheOptions` (the Solve's field 8): each import and export checked. The
/// deprecated fields (before BuildKit v0.4) name a registry cache: 1 and 3 its export, 2 its
/// imports.
fn cacheOptionsOf(a: Allocator, msg: []const u8, use: *CacheUse, why: *[]const u8) !void {
    var r: pb.Reader = .init(msg);
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1, 2 => if ((f.bytes() catch return error.BadRequest).len > 0)
            try skipCache(a, &use.skipped, "registry", f.num == 1),
        3 => try skipCache(a, &use.skipped, "registry", true),
        4 => {
            if (try cacheEntryOf(a, f.bytes() catch return error.BadRequest, true, &use.skipped, why))
                use.exports = true;
        },
        5 => {
            if (try cacheEntryOf(a, f.bytes() catch return error.BadRequest, false, &use.skipped, why))
                use.imports = true;
        },
        else => return refuse(why, try std.fmt.allocPrint(a, "BuildKit's cache options field {d}", .{
            f.num,
        })),
    };
}

/// A `CacheOptionsEntry` (its type, and its attributes as a map), checked: whether it is the
/// store's (`type=gha`), else skipped.
fn cacheEntryOf(
    a: Allocator,
    msg: []const u8,
    exporting: bool,
    skipped: *std.ArrayList(SkippedCache),
    why: *[]const u8,
) !bool {
    var r: pb.Reader = .init(msg);
    var kind: []const u8 = "";
    var attrs: std.ArrayList(Attr) = .empty;
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => kind = f.bytes() catch return error.BadRequest,
        2 => try attrs.append(a, try attrOf(a, f)),
        else => return refuse(why, try std.fmt.allocPrint(a, "BuildKit's cache entry field {d}", .{
            f.num,
        })),
    };
    return checkCache(a, kind, attrs.items, exporting, skipped, why);
}

/// The `cache-imports` frontend option: `--cache-from` again, as BuildKit's client hands it to the
/// frontend (a JSON list of `{"Type", "Attrs"}`), checked as the Solve's imports are.
fn cacheImportsOf(a: Allocator, json: []const u8, skipped: *std.ArrayList(SkippedCache), why: *[]const u8) !void {
    if (json.len == 0) return;
    const Entry = struct {
        Type: []const u8 = "",
        Attrs: ?std.json.ArrayHashMap([]const u8) = null,
    };
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const entries = std.json.parseFromSliceLeaky([]const Entry, a, json, opts) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(why, "a cache-imports option that is not BuildKit's JSON"),
    };
    for (entries) |e| {
        var attrs: std.ArrayList(Attr) = .empty;
        if (e.Attrs) |m| {
            var it = m.map.iterator();
            while (it.next()) |kv|
                try attrs.append(a, .{ .key = kv.key_ptr.*, .value = kv.value_ptr.* });
        }
        _ = try checkCache(a, e.Type, attrs.items, false, skipped, why);
    }
}

/// A cache import or export checked: whether it is the store's (`type=gha`), else skipped, or why
/// it is refused.
///
/// `type=gha` is carried out by the runner's layer store, not GitHub's cache service: the store
/// already keeps each step's layer under its key, a digest of the step and all it reads, in the
/// job's repository and trust scope, and every later build of that scope reuses it (on this
/// machine). That is what a gha cache is for, and the store's trust rules are the runner's
/// everywhere else: a fork's pull request (`untrusted`) never reads or writes what the
/// repository's own builds use. So nothing is fetched or sent, and the attributes that say where
/// in GitHub's service the cache lives, and with which token, are not used: `scope`, `url`,
/// `url_v2`, `token`, `ghtoken`, `repository`, `version` and `timeout`. Every stage's layers are
/// kept, whatever `mode` says. A value is never logged.
///
/// Every other type is a BuildKit cache, whose records are keyed by LLB: the runner's builder
/// makes none, so it could neither use one nor write one that BuildKit could. As a cache only ever
/// saves time, the build goes on without it, and its status says so (`saySkipped`); its
/// attributes are BuildKit's to check, not read here. One with no type at all is refused.
fn checkCache(
    a: Allocator,
    kind: []const u8,
    attrs: []const Attr,
    exporting: bool,
    skipped: *std.ArrayList(SkippedCache),
    why: *[]const u8,
) !bool {
    if (kind.len == 0) return refuse(why, "a build cache with no type");
    if (!std.mem.eql(u8, kind, "gha")) {
        try skipCache(a, skipped, kind, exporting);
        return false;
    }
    const unused = [_][]const u8{
        "scope", "url", "url_v2", "token", "ghtoken", "repository", "version", "timeout",
    };
    next: for (attrs) |at| {
        for (unused) |u| if (std.mem.eql(u8, at.key, u)) continue :next;
        if (std.mem.eql(u8, at.key, "mode")) {
            // An import's is not read, by BuildKit either.
            const known = std.mem.eql(u8, at.value, "min") or std.mem.eql(u8, at.value, "max");
            if (exporting and !known) return refuse(why, try std.fmt.allocPrint(a, "a gha cache's " ++
                "mode={s} (min or max)", .{try clean(a, at.value)}));
        } else if (std.mem.eql(u8, at.key, "ignore-error")) {
            // The store's keeping of a layer is the build's: it has no error of its own to ignore.
            if (exporting and goBool(at.value) == null) return refuse(why, try std.fmt.allocPrint(a, "a " ++
                "gha cache's ignore-error={s} (true or false)", .{try clean(a, at.value)}));
        } else {
            const what = try std.fmt.allocPrint(a, "the gha cache's option {s}", .{try clean(a, at.key)});
            return refuse(why, what);
        }
    }
    return true;
}

/// `kind`, imported or exported, among the caches skipped: once.
fn skipCache(a: Allocator, skipped: *std.ArrayList(SkippedCache), kind: []const u8, exporting: bool) !void {
    const k = try clean(a, kind);
    for (skipped.items) |x| if (x.exporting == exporting and std.mem.eql(u8, x.kind, k)) return;
    try skipped.append(a, .{ .kind = k, .exporting = exporting });
}

/// Each cache skipped, its own vertex in the build's status: a warning naming its type and why,
/// never an attribute's value.
fn saySkipped(a: Allocator, said: *Said, skipped: []const SkippedCache) !void {
    const reason = "BuildKit's caches are keyed by the LLB the runner's builder never makes, so it " ++
        "can neither use one nor write one BuildKit could; its layer store is the build cache, " ++
        "which type=gha uses. The build goes on without it\n";
    for (skipped) |x| {
        const way = if (x.exporting) "export" else "import";
        said.begin(try std.fmt.allocPrint(a, "[zig-runner] WARNING: cache {s} type={s} skipped", .{ way, x.kind }));
        const what = if (std.mem.eql(u8, x.kind, "inline"))
            "the inline cache (type=inline, or the build argument BUILDKIT_INLINE_CACHE)"
        else
            try std.fmt.allocPrint(a, "the {s} cache (type={s})", .{ x.kind, x.kind });
        said.log(try std.fmt.allocPrint(a, "{s} is not {s}: {s}", .{
            what, if (x.exporting) "written" else "read", reason,
        }));
        said.end(null);
    }
}

/// Go's `strconv.ParseBool`, which BuildKit reads a cache's `ignore-error` with.
fn goBool(v: []const u8) ?bool {
    const yes = [_][]const u8{ "1", "t", "T", "TRUE", "true", "True" };
    const no = [_][]const u8{ "0", "f", "F", "FALSE", "false", "False" };
    for (yes) |y| if (std.mem.eql(u8, v, y)) return true;
    for (no) |n| if (std.mem.eql(u8, v, n)) return false;
    return null;
}

fn refuse(why: *[]const u8, what: []const u8) Refusal {
    why.* = what;
    return error.Refused;
}

/// A name of the client's, printable and short, for a message.
fn clean(a: Allocator, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text[0..@min(text.len, 120)]);
    for (out) |*ch| if (ch.* < 0x20 or ch.* >= 0x7f) {
        ch.* = '?';
    };
    return out;
}

fn notServed(a: Allocator, what: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{what});
}

/// `Control/Solve`: the build said, waited for until the client's gateway returns its result,
/// then exported.
fn solve(c: *Call) !void {
    const s = c.s;
    const req = try c.request();
    // The ref first, to find the build its other calls hold.
    var ref: []const u8 = "";
    var pr: pb.Reader = .init(req);
    while (pr.next() catch return error.BadRequest) |f| if (f.num == 1) {
        ref = f.bytes() catch return error.BadRequest;
    };
    if (ref.len == 0) return c.failWith(.invalid_argument, "a solve needs a build's ref");
    const b = try holdBuild(s, ref);
    defer release(s, b);
    var said: Said = .{ .s = s, .b = b };
    // Its status ends with it, however it ends.
    defer said.finish(c.st.conn);
    const h = &s.buildkit;
    {
        h.lock(s.io);
        defer h.unlock(s.io);
        if (b.solving) return c.failWith(.already_exists, "a build of this ref is under way");
    }
    // Every answer from here on comes once its status has ended (`Said.finish`).
    c.said = &said;
    defer {
        c.said = null;
        h.lock(s.io);
        h.ended.add(b.ref);
        b.refs += 1;
        const old = h.kept[h.kept_next];
        h.kept[h.kept_next] = b;
        h.kept_next = (h.kept_next + 1) % h.kept.len;
        h.unlock(s.io);
        if (old) |o| release(s, o);
    }
    var why: []const u8 = "";
    // Into the build's own arena, which its gateway calls read.
    const ba = b.arena.allocator();
    var parsed: Build = .{ .arena = undefined, .ref = b.ref };
    parseSolve(ba, req, &parsed, &why) catch |e| switch (e) {
        error.Refused => {
            refusedBuild(s, b.ref);
            return c.failWith(.unimplemented, try notServed(c.a, why));
        },
        else => return e,
    };
    var prov = provenanceOf(ba, parsed.attrs, &why) catch |e| switch (e) {
        error.Refused => {
            refusedBuild(s, b.ref);
            return c.failWith(.unimplemented, try notServed(c.a, why));
        },
        else => return e,
    };
    if (prov) |*p| p.env = try ba.dupe(u8, c.env);
    if (prov != null and (parsed.exporter == .oci or parsed.exporter == .docker)) {
        if (!prov.?.inline_only) {
            refusedBuild(s, b.ref);
            return c.failWith(.unimplemented, try notServed(c.a, "a provenance attestation in an OCI layout " ++
                "(--output type=oci or docker with --provenance): set provenance: false, or push the image"));
        }
        // Asked only of an image kept or pushed: a layout goes without it, as BuildKit's does.
        prov = null;
    }
    {
        h.lock(s.io);
        defer h.unlock(s.io);
        b.session = parsed.session;
        b.attrs = parsed.attrs;
        b.export_names = parsed.export_names;
        b.push = parsed.push;
        b.exports = parsed.exports;
        b.exporter = parsed.exporter;
        b.provenance = prov;
        b.cache = parsed.cache;
        b.started_ms = realMs();
        b.solving = true;
        h.cond.broadcast(s.io);
    }
    // The client's gateway runs: wait for its Return, or for the client to go.
    {
        h.lock(s.io);
        defer h.unlock(s.io);
        while (!b.returned and !c.st.conn.isClosed()) try h.waitUntil(s.io, nowMs() + 60_000);
        if (!b.returned) return;
    }
    if (b.return_error) |e| return c.failWith(.unknown, e);
    // The probe returns no reference; so does a client that built nothing.
    const img = if (b.image != null and std.mem.eql(u8, b.return_ref, b.result_id)) b.image.? else {
        if (b.return_ref.len > 0) return c.failWith(.not_found, "the result returned is not one this build made");
        return c.ok("");
    };
    if (b.cache.exports and b.cache.fresh) {
        // Kept, but under keys salted with this build's own: no later build takes them.
        said.begin("[zig-runner] WARNING: cache export type=gha with --no-cache");
        said.log("this build's layers are not kept for later builds: a --no-cache build keeps " ++
            "its layers to itself, so later builds in this job's repository and trust scope go " ++
            "on using the layers kept before it; nothing is sent to GitHub's cache service\n");
        said.end(null);
    } else if (b.cache.exports) {
        // Kept already: the build published each step's layer to the store as it made it.
        said.begin("exporting cache to the runner's layer store (type=gha)");
        said.log("each step's layer is kept under its key, for later builds in this job's " ++
            "repository and trust scope (every stage's, whatever the mode); nothing is sent to " ++
            "GitHub's cache service\n");
        said.end(null);
    }
    {
        var exported: std.ArrayList(SkippedCache) = .empty;
        for (b.cache.skipped.items) |x| if (x.exporting) try exported.append(c.a, x);
        try saySkipped(c.a, &said, exported.items);
    }
    if (!b.exports) return c.ok("");
    if (b.exporter == .oci or b.exporter == .docker) return exportLayout(c, b, &said, img);
    return exportImage(c, b, &said, img);
}

/// The `moby` exporter: the image recorded under each name in the job's index (or under none), then
/// pushed when asked. Answers with BuildKit's exporter response.
fn exportImage(c: *Call, b: *Build, said: *Said, built: docker_images.Image) !void {
    const s = c.s;
    const a = c.a;
    var img = built;
    if (b.provenance) |p| {
        const predicate = try predicateOf(a, s, b, p, img);
        img.provenance = predicate;
        // The same layers and config with another provenance is another image, as Docker's
        // index digest says.
        var h: Sha256 = .init(.{});
        h.update(img.id);
        h.update("\x00");
        h.update(predicate);
        img.id = try std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(h.finalResult(), .lower)});
    }
    said.begin("exporting to image");
    var kept: *const docker_images.Image = undefined;
    if (b.export_names.len == 0) {
        kept = s.images.put(img, null) catch |e| return exportFailed(c, said, e);
    } else for (b.export_names) |name| {
        kept = s.images.put(img, name) catch |e| return exportFailed(c, said, e);
    }
    said.log(try std.fmt.allocPrint(a, "writing image {s} done\n", .{img.id}));
    for (b.export_names) |name| said.log(try std.fmt.allocPrint(a, "naming to {s} done\n", .{name}));
    said.end(null);
    var digest = img.id;
    var descriptor: ?[]const u8 = null;
    if (b.push) {
        const runner = s.cfg.runner orelse {
            said.end("not supported");
            return c.failWith(.unimplemented, "not supported by zig-runner yet: a push (this job's API has no runner)");
        };
        for (b.export_names, 0..) |name, i| {
            var buf: [400]u8 = undefined;
            const normal = docker_images.normalize(&buf, name) catch return c.failWith(.invalid_argument, "invalid reference format");
            said.begin(try std.fmt.allocPrint(a, "pushing {s} with docker", .{normal}));
            const creds = credentialsFor(c, b, normal) catch null;
            var pushed_said: PushSaid = .{ .said = said };
            _ = s.counters.pushes.fetchAdd(1, .acq_rel);
            const pushed = runner.pushFn(runner.ptr, a, .{
                .image = kept,
                .target = try a.dupe(u8, normal),
                .creds = creds,
                .progress = pushed_said.progress(),
            }) catch |e| docker_api.Pushed{ .failed = try std.fmt.allocPrint(a, "pushing {s}: {t}", .{ normal, e }) };
            switch (pushed) {
                .failed => |why| {
                    said.end(why);
                    return c.failWith(.unknown, why);
                },
                .pushed => |p| {
                    said.end(null);
                    if (i == 0) {
                        digest = p.digest;
                        const media = if (img.provenance != null) oci_push.oci_index else registry.oci_manifest;
                        const json = try std.fmt.allocPrint(a, "{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}}}", .{ media, p.digest, p.size });
                        const enc = std.base64.standard.Encoder;
                        const out = try a.alloc(u8, enc.calcSize(json.len));
                        descriptor = enc.encode(out, json);
                    }
                },
            }
        }
    }
    if (img.provenance) |p| try remember(s, b.ref, digest, p);
    var out: pb.Writer = .init(a);
    try out.mapEntry(1, "containerimage.digest", digest);
    try out.mapEntry(1, "containerimage.config.digest", img.id);
    if (descriptor) |d| try out.mapEntry(1, "containerimage.descriptor", d);
    if (b.export_names.len > 0) try out.mapEntry(1, "image.name", try std.mem.join(a, ",", b.export_names));
    return c.ok(out.bytesWritten());
}

/// The `oci` and `docker` exporters: the image kept in the job's index under no name, made a
/// layout (`Runner.layoutFn`), and sent as its tar through the client's session
/// (`FileSend/DiffCopy`, which buildx hands `docker load`, or writes to `dest`). The load finds
/// it by its manifest's digest (`api_buildx.Stand.exported`): only what this job built is loaded.
fn exportLayout(c: *Call, b: *Build, said: *Said, built: docker_images.Image) !void {
    const s = c.s;
    const a = c.a;
    const runner = s.cfg.runner orelse
        return c.failWith(.unimplemented, "not supported by zig-runner yet: an image's layout (this job's API has no runner)");
    said.begin(if (b.exporter == .docker) "exporting to docker image format" else "exporting to oci image format");
    const kept = s.images.put(built, null) catch |e| return exportFailed(c, said, e);
    var names: std.ArrayList([]const u8) = .empty;
    for (b.export_names) |name| {
        const ref = registry.parseRef(a, name) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.InvalidImageReference => return exportFailed(c, said, error.InvalidReference),
        };
        try names.append(a, try std.fmt.allocPrint(a, "{s}/{s}:{s}", .{ ref.registry, ref.repository, ref.tag }));
    }
    const laid = runner.layoutFn(runner.ptr, a, .{ .image = kept, .names = names.items, .docker = b.exporter == .docker }) catch |e| {
        if (e == error.Canceled or e == error.OutOfMemory) return e;
        return exportFailed(c, said, e);
    };
    var l = switch (laid) {
        .failed => |why| {
            said.end(why);
            return c.failWith(.unknown, why);
        },
        .laid => |l| l,
    };
    defer l.deinit();
    for (l.blobs) |blob| said.log(try std.fmt.allocPrint(a, "exporting {s} done\n", .{blob.digest}));
    {
        const st = &s.builders;
        st.lock(s.io);
        defer st.unlock(s.io);
        st.exported(l.manifest.digest, kept.id);
    }
    const enc = std.base64.standard.Encoder;
    const desc_json = try std.fmt.allocPrint(a, "{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}}}", .{ l.manifest.media_type, l.manifest.digest, l.manifest.size });
    const descriptor = enc.encode(try a.alloc(u8, enc.calcSize(desc_json.len)), desc_json);
    const joined = try std.mem.join(a, ",", names.items);
    said.log("sending tarball\n");
    sendLayout(c, b, &l, descriptor, joined) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => {
            const why = try std.fmt.allocPrint(a, "sending the image's tar to the client: {t}", .{e});
            said.end(why);
            return c.failWith(.unknown, why);
        },
    };
    said.end(null);
    var out: pb.Writer = .init(a);
    try out.mapEntry(1, "containerimage.digest", l.manifest.digest);
    try out.mapEntry(1, "containerimage.config.digest", l.config.digest);
    try out.mapEntry(1, "containerimage.descriptor", descriptor);
    if (joined.len > 0) try out.mapEntry(1, "image.name", joined);
    return c.ok(out.bytesWritten());
}

/// The layout's tar, to the client's session's `FileSend/DiffCopy` as BuildKit sends it: the
/// exporter's response in the headers, the tar in `BytesMessage`s of 32 KiB, then the end; the
/// client's end says it has it all.
fn sendLayout(c: *Call, b: *Build, l: *const oci_push.Layout, descriptor: []const u8, names: []const u8) !void {
    const a = c.a;
    const method = "/moby.filesync.v1.FileSend/DiffCopy";
    const sess = (try sessionFor(c.s, c.st.conn, b.session)) orelse return error.NoSession;
    defer sess.conn.releaseUser();
    if (!sess.serves(method)) return error.ClientTakesNoTar;
    var extra: std.ArrayList(h2.Header) = .empty;
    try extra.append(a, .{ .name = "exporter-md-containerimage.digest", .value = l.manifest.digest });
    try extra.append(a, .{ .name = "exporter-md-containerimage.config.digest", .value = l.config.digest });
    try extra.append(a, .{ .name = "exporter-md-containerimage.descriptor", .value = descriptor });
    if (names.len > 0) try extra.append(a, .{ .name = "exporter-md-image.name", .value = names });
    try extra.append(a, .{ .name = "buildkit-attachable-exporter-id", .value = "0" });
    const st = try h2.call(sess.conn, method, extra.items);
    defer st.release();
    var buf: [32 * 1024]u8 = undefined;
    var mw: MessageWriter = .{ .st = st, .interface = .{ .vtable = &.{ .drain = MessageWriter.drain }, .buffer = &buf, .end = 0 } };
    l.write(&mw.interface) catch |e| return mw.err orelse e;
    mw.interface.flush() catch return mw.err orelse error.WriteFailed;
    try st.write("", true);
    // The client's end: its trailers, once the tar is all where it goes (`docker load` has
    // read it). A slow load is waited for as long as the session lasts.
    while (true) {
        const m = h2.readMessage(st, a, 1 << 20) catch |e| switch (e) {
            error.Timeout => if (sess.conn.isClosed()) return error.Closed else continue,
            else => |x| return x,
        };
        if (m == null) break;
    }
    if ((try h2.ended(st, a)).status != .ok) return error.ClientRefusedTar;
}

/// Bytes written as `BytesMessage`s (field 1) on a stream, one per buffer's worth.
const MessageWriter = struct {
    st: *h2.Stream,
    interface: std.Io.Writer,
    scratch: [32 * 1024 + 8]u8 = undefined,
    err: ?anyerror = null,

    fn send(m: *MessageWriter, bytes: []const u8) std.Io.Writer.Error!void {
        var rest = bytes;
        while (rest.len > 0) {
            const n = @min(rest.len, 32 * 1024);
            m.scratch[0] = 0x0a;
            var len: usize = 1;
            var v: usize = n;
            while (v >= 0x80) : (v >>= 7) {
                m.scratch[len] = @as(u8, @truncate(v)) | 0x80;
                len += 1;
            }
            m.scratch[len] = @truncate(v);
            len += 1;
            @memcpy(m.scratch[len..][0..n], rest[0..n]);
            h2.writeMessage(m.st, m.scratch[0 .. len + n], false) catch |e| {
                m.err = e;
                return error.WriteFailed;
            };
            rest = rest[n..];
        }
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const m: *MessageWriter = @fieldParentPtr("interface", w);
        try m.send(w.buffered());
        w.end = 0;
        if (data.len == 0) return 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try m.send(bytes);
            n += bytes.len;
        }
        for (0..splat) |_| {
            try m.send(data[data.len - 1]);
            n += data[data.len - 1].len;
        }
        return n;
    }
};

fn exportFailed(c: *Call, said: *Said, e: anyerror) !void {
    const why = switch (e) {
        error.InvalidReference => "invalid reference format",
        error.Full => "the job has as many images as it may keep",
        error.OutOfMemory => return e,
        else => @errorName(e),
    };
    said.end(why);
    return c.failWith(.invalid_argument, why);
}

/// A push's blobs, said as the vertex's logs.
const PushSaid = struct {
    said: *Said,

    fn progress(p: *PushSaid) registry.Progress {
        return .{ .ptr = p, .eventFn = event };
    }

    fn event(ptr: *anyopaque, e: registry.Progress.Event) void {
        const p: *PushSaid = @ptrCast(@alignCast(ptr));
        var buf: [400]u8 = undefined;
        const text = switch (e.what) {
            .preparing, .pushing => return,
            .exists => std.fmt.bufPrint(&buf, "{s}: layer already exists\n", .{e.digest}),
            .mounted => std.fmt.bufPrint(&buf, "{s}: mounted from {s}\n", .{ e.digest, e.from }),
            .pushed => std.fmt.bufPrint(&buf, "{s}: pushed\n", .{e.digest}),
        } catch return;
        p.said.log(text);
    }
};

/// The registry credentials the CLI has for `target`'s host (its `docker login`'s), through the
/// session's Auth service; null when it has none or serves none. Never logged.
fn credentialsFor(c: *Call, b: *Build, target: []const u8) !?registry.Credentials {
    const a = c.a;
    const ref = try registry.parseRef(a, target);
    const sess = (try sessionFor(c.s, c.st.conn, b.session)) orelse return null;
    defer sess.conn.releaseUser();
    return askCredentials(a, sess, ref.host);
}

/// `Auth/Credentials` for `host`, asked of the session's client; null when it has none or serves
/// none.
fn askCredentials(a: Allocator, sess: *Session, host: []const u8) !?registry.Credentials {
    const method = "/moby.filesync.v1.Auth/Credentials";
    if (!sess.serves(method)) return null;
    const st = try h2.call(sess.conn, method, &.{});
    defer st.release();
    var req: pb.Writer = .init(a);
    try req.bytes(1, host);
    try h2.writeMessage(st, req.bytesWritten(), true);
    const m = (h2.readMessage(st, a, 1 << 20) catch return null) orelse return null;
    var user: []const u8 = "";
    var secret: []const u8 = "";
    var r: pb.Reader = .init(m);
    while (r.next() catch return null) |f| switch (f.num) {
        1 => user = f.bytes() catch return null,
        2 => secret = f.bytes() catch return null,
        else => {},
    };
    if (secret.len == 0) return null;
    // BuildKit's: a secret with no user is an identity token.
    if (user.len == 0) return .{ .username = "", .password = "", .identity_token = secret };
    return .{ .username = user, .password = secret };
}

/// The client's `docker login` for a build's pulls (`FROM`, `COPY --from`), through its session's
/// Auth service, as BuildKit's puller asks for it (`registry.CredentialSource`). BuildKit asks on a
/// registry's challenge: `Auth/Credentials` for a `Basic` one; for a `Bearer` one
/// `Auth/GetTokenAuthority`, then `Auth/FetchToken`, the client asking the token service itself
/// (or, when the client gives no authority, `Credentials`, and the token service is asked with
/// them). The runner asks `Credentials` before it pulls, since its store records a tag's resolution
/// under the credentials that made it (`oci/image.zig`), and with none the pull is anonymous, as
/// without a session; with some, a `Bearer` challenge is answered as BuildKit answers it. What the
/// client says is never logged; each host is asked once per build.
const SessionAuth = struct {
    iface: registry.CredentialSource = .{ .credentialsFn = credentials, .tokens = .{ .fetchFn = token } },
    sess: *Session,
    io: std.Io,
    /// The answers so far, by host: a challenge may come on a pull's fetching threads.
    mu: std.Io.Mutex = .init,
    hosts: [max_hosts]Host = undefined,
    n: usize = 0,
    /// Sent with `GetTokenAuthority`, as BuildKit's: what the client's key is made for.
    salt: [32]u8,

    const max_hosts = 8;
    const Host = struct {
        name: [256]u8,
        len: usize,
        creds: ?registry.Credentials,
        /// Whether the client fetches tokens for it (`GetTokenAuthority` gave a key); null until asked.
        authority: ?bool = null,
    };

    fn init(sess: *Session, io: std.Io) SessionAuth {
        var x: SessionAuth = .{ .sess = sess, .io = io, .salt = undefined };
        io.random(&x.salt);
        return x;
    }

    /// Locked.
    fn find(x: *SessionAuth, host: []const u8) ?*Host {
        for (x.hosts[0..x.n]) |*h| if (std.mem.eql(u8, h.name[0..h.len], host)) return h;
        return null;
    }

    /// The client's credentials for `host`, in `arena` (the build's own), once per build.
    fn credentials(iface: *registry.CredentialSource, arena: Allocator, host: []const u8) anyerror!?registry.Credentials {
        const x: *SessionAuth = @fieldParentPtr("iface", iface);
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        if (x.find(host)) |h| return h.creds;
        const creds = try askCredentials(arena, x.sess, host);
        if (x.n < max_hosts and host.len <= 256) {
            const h = &x.hosts[x.n];
            h.* = .{ .name = undefined, .len = host.len, .creds = creds };
            @memcpy(h.name[0..host.len], host);
            x.n += 1;
        }
        return creds;
    }

    /// A token the client fetched for `req`, or null when it fetches none (no authority).
    fn token(src: *registry.TokenSource, arena: Allocator, req: registry.TokenRequest, why: *[]const u8) anyerror!?[]const u8 {
        const iface: *registry.CredentialSource = @fieldParentPtr("tokens", src);
        const x: *SessionAuth = @fieldParentPtr("iface", iface);
        const known: ?bool = blk: {
            x.mu.lockUncancelable(x.io);
            defer x.mu.unlock(x.io);
            break :blk if (x.find(req.host)) |h| h.authority else null;
        };
        const has = known orelse has: {
            const got = try x.authority(arena, req.host);
            x.mu.lockUncancelable(x.io);
            defer x.mu.unlock(x.io);
            if (x.find(req.host)) |h| h.authority = got;
            break :has got;
        };
        if (!has) return null;
        return x.fetchToken(arena, req, why);
    }

    /// Whether the client fetches tokens for `host`: `GetTokenAuthority` answered with a key.
    /// `Unavailable` (buildx with `BUILDKIT_NO_CLIENT_TOKEN`), `Unimplemented` or no key is no.
    fn authority(x: *SessionAuth, a: Allocator, host: []const u8) !bool {
        const method = "/moby.filesync.v1.Auth/GetTokenAuthority";
        if (!x.sess.serves(method) or !x.sess.serves("/moby.filesync.v1.Auth/FetchToken")) return false;
        const st = try h2.call(x.sess.conn, method, &.{});
        defer st.release();
        var req: pb.Writer = .init(a);
        try req.bytes(1, host);
        try req.bytes(2, &x.salt);
        try h2.writeMessage(st, req.bytesWritten(), true);
        const m = (h2.readMessage(st, a, 1 << 20) catch return false) orelse return false;
        var r: pb.Reader = .init(m);
        var key: []const u8 = "";
        while (r.next() catch return false) |f| if (f.num == 1) {
            key = f.bytes() catch return false;
        };
        return key.len > 0;
    }

    /// `FetchToken`: the client asks the token service with its login and answers the token.
    fn fetchToken(x: *SessionAuth, a: Allocator, tr: registry.TokenRequest, why: *[]const u8) !?[]const u8 {
        const st = try h2.call(x.sess.conn, "/moby.filesync.v1.Auth/FetchToken", &.{});
        defer st.release();
        var req: pb.Writer = .init(a);
        try req.bytes(1, "buildkit-client");
        try req.bytes(2, tr.host);
        try req.bytes(3, tr.realm);
        try req.bytes(4, tr.service);
        for (tr.scopes) |scope| try req.bytes(5, scope);
        try h2.writeMessage(st, req.bytesWritten(), true);
        const m = h2.readMessage(st, a, 1 << 20) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return error.NoToken,
        };
        if (m == null) {
            const end = h2.ended(st, a) catch return error.NoToken;
            why.* = end.message;
            return error.NoToken;
        }
        var r: pb.Reader = .init(m.?);
        while (r.next() catch return error.NoToken) |f| if (f.num == 1) {
            const t = f.bytes() catch return error.NoToken;
            if (t.len > 0) return t;
        };
        return error.NoToken;
    }
};

/// A build's secrets, from the client's session (`Secrets/GetSecret`), as BuildKit fetches each
/// when a RUN that mounts it runs. A client that serves no secrets, or answers `NotFound` or
/// `Unimplemented`, has none of that id (BuildKit's `secrets.GetSecret`); any other failure is
/// the RUN's. The value is never logged.
const SessionSecrets = struct {
    sess: *Session,
    iface: dockerfile.Secrets = .{ .getFn = get },

    fn get(self: *dockerfile.Secrets, a: Allocator, id: []const u8) anyerror!?[]u8 {
        const ss: *SessionSecrets = @fieldParentPtr("iface", self);
        const method = "/moby.buildkit.secrets.v1.Secrets/GetSecret";
        if (!ss.sess.serves(method)) return null;
        const st = try h2.call(ss.sess.conn, method, &.{});
        defer st.release();
        var req: pb.Writer = .init(a);
        try req.bytes(1, id);
        try h2.writeMessage(st, req.bytesWritten(), true);
        const m = try h2.readMessage(st, a, max_secret_message);
        // To the stream's end, where its status is.
        while (try h2.readMessage(st, a, max_secret_message)) |more|
            std.crypto.secureZero(u8, more);
        const end = try h2.ended(st, a);
        switch (end.status) {
            .ok => {},
            .not_found, .unimplemented => return null,
            else => return error.SecretRefused,
        }
        const msg = m orelse return try a.alloc(u8, 0);
        defer std.crypto.secureZero(u8, msg);
        var r: pb.Reader = .init(msg);
        var value: []const u8 = "";
        while (try r.next()) |f| if (f.num == 1) {
            value = try f.bytes();
        };
        return try a.dupe(u8, value);
    }
};

/// The largest secret message taken: buildx's own limit on a secret (`MaxSecretSize`, 500 KiB),
/// and room for its framing.
const max_secret_message = 500 * 1024 + 64;

// --- the gateway: LLBBridge ---

/// The build `buildkit-controlapi-buildid` names, held once its `Control/Solve` has said what it
/// is; null (the call answered) if it never does.
fn gatewayBuild(c: *Call) !?*Build {
    const id = c.header("buildkit-controlapi-buildid");
    if (id.len == 0) {
        try c.failWith(.invalid_argument, "a gateway call needs its build's id (buildkit-controlapi-buildid)");
        return null;
    }
    const b = try holdBuild(c.s, id);
    if (!(waitSolving(c.s, b, c.st.conn) catch |e| {
        release(c.s, b);
        return e;
    })) {
        release(c.s, b);
        try c.failWith(.not_found, "no build of this id was asked for, or its Solve was refused");
        return null;
    }
    return b;
}

/// What a Dockerfile build is asked, from its frontend's options.
const Frontend = struct {
    filename: []const u8 = "Dockerfile",
    target: []const u8 = "",
    no_cache: bool = false,
    /// The caches `cache-imports` names that are skipped (`checkCache`).
    cache_skipped: std.ArrayList(SkippedCache) = .empty,
    args: std.ArrayList(docker_api.BuildRequest.Arg) = .empty,
    labels: std.ArrayList(docker_api.BuildRequest.Arg) = .empty,
};

/// The `dockerfile.v0` frontend's options, or what of them is not served (`why`).
fn frontendOf(a: Allocator, opts: []const Attr, why: *[]const u8) !Frontend {
    var f: Frontend = .{};
    for (opts) |o| {
        const k = o.key;
        const v = o.value;
        if (std.mem.eql(u8, k, "filename")) {
            if (v.len == 0 or !validPath(v)) return refuse(why, "a Dockerfile's name that is not a path inside its directory");
            f.filename = v;
        } else if (std.mem.eql(u8, k, "target")) {
            f.target = v;
        } else if (std.mem.startsWith(u8, k, "build-arg:")) {
            try f.args.append(a, .{ .name = k["build-arg:".len..], .value = v });
        } else if (std.mem.startsWith(u8, k, "label:")) {
            try f.labels.append(a, .{ .name = k["label:".len..], .value = v });
        } else if (std.mem.eql(u8, k, "no-cache")) {
            if (v.len > 0) return refuse(why, "--no-cache-filter (only every stage is built anew, --no-cache)");
            f.no_cache = true;
        } else if (std.mem.eql(u8, k, "image-resolve-mode")) {
            if (!std.mem.eql(u8, v, "default") and !std.mem.eql(u8, v, "local"))
                return refuse(why, "--pull (the runner's image store pulls an image it has not, and keeps it)");
        } else if (std.mem.eql(u8, k, "platform")) {
            const own = try std.fmt.allocPrint(a, "linux/{s}", .{archName()});
            if (v.len > 0 and !std.mem.eql(u8, v, own))
                return refuse(why, try std.fmt.allocPrint(a, "building for {s} on {s}", .{ try clean(a, v), own }));
        } else if (std.mem.startsWith(u8, k, "attest:")) {
            // Read by `Control/Solve` (`provenanceOf`), which refused what it does not make.
        } else if (std.mem.startsWith(u8, k, "vcs:")) {
            // buildx's git metadata (`vcs:source`, `vcs:revision`, `vcs:localdir:<local>`),
            // which BuildKit takes for any `vcs:` key: what was built from, never what is built.
            // Written into the provenance's metadata (`predicateOf`), as BuildKit writes it.
        } else if (std.mem.eql(u8, k, "force-network-mode")) {
            if (v.len > 0 and !std.mem.eql(u8, v, "default")) return refuse(why, try std.fmt.allocPrint(a, "--network={s}", .{try clean(a, v)}));
        } else if (std.mem.eql(u8, k, "add-hosts") or std.mem.eql(u8, k, "ulimit") or
            std.mem.eql(u8, k, "cgroup-parent") or std.mem.eql(u8, k, "hostname"))
        {
            if (v.len > 0) return refuse(why, try std.fmt.allocPrint(a, "the build option {s}", .{k}));
        } else if (std.mem.eql(u8, k, "shm-size")) {
            if (v.len > 0 and !std.mem.eql(u8, v, "0")) return refuse(why, "--shm-size");
        } else if (std.mem.eql(u8, k, "multi-platform")) {
            if (!std.mem.eql(u8, v, "false")) return refuse(why, "a build for more than one platform");
        } else if (std.mem.startsWith(u8, k, "context:")) {
            return refuse(why, "a named build context (--build-context)");
        } else if (std.mem.eql(u8, k, "cache-imports")) {
            try cacheImportsOf(a, v, &f.cache_skipped, why);
        } else {
            return refuse(why, try std.fmt.allocPrint(a, "the build option {s}", .{try clean(a, k)}));
        }
    }
    return f;
}

/// `LLBBridge/Solve` for `dockerfile.v0`: the Dockerfile and the context fetched through the
/// build's session, built by the runner's builder, and answered with a reference to the image.
fn gatewaySolve(c: *Call) !void {
    const s = c.s;
    const a = c.a;
    const req = try c.request();
    const b = (try gatewayBuild(c)) orelse return;
    defer release(s, b);
    var frontend: []const u8 = "";
    var opts: std.ArrayList(Attr) = .empty;
    var r: pb.Reader = .init(req);
    var why: []const u8 = "";
    // The imports the gateway is given (again, or alone), skipped: said with the Solve's own.
    var skipped: std.ArrayList(SkippedCache) = .empty;
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => if ((f.bytes() catch return error.BadRequest).len > 0) return refused(c, "an LLB definition (only a Dockerfile is built, by the runner)"),
        2 => frontend = f.bytes() catch return error.BadRequest,
        3 => try opts.append(a, try attrOf(a, f)),
        4 => if ((f.bytes() catch return error.BadRequest).len > 0)
            try skipCache(a, &skipped, "registry", false),
        12 => _ = cacheEntryOf(a, f.bytes() catch return error.BadRequest, false, &skipped, &why) catch |e|
            switch (e) {
                error.Refused => return refused(c, why),
                else => return e,
            },
        5, 6, 10, 14 => {},
        11 => {},
        13 => return refused(c, "a frontend's inputs (--build-context)"),
        else => return refused(c, try std.fmt.allocPrint(a, "BuildKit's gateway Solve field {d}", .{f.num})),
    };
    if (!std.mem.eql(u8, frontend, "dockerfile.v0"))
        return refused(c, try std.fmt.allocPrint(a, "the frontend {s} (only dockerfile.v0, by the runner)", .{try clean(a, frontend)}));
    const fe = frontendOf(a, opts.items, &why) catch |e| switch (e) {
        error.Refused => return refused(c, why),
        else => return e,
    };
    const builder = s.cfg.builder orelse return refused(c, "a build (this job's API has no builder)");
    if (s.cfg.scratch.len == 0) return c.failWith(.failed_precondition, "this job has no directory for a build's context");

    var said: Said = .{ .s = s, .b = b };
    const sess = (try sessionFor(s, c.st.conn, b.session)) orelse
        return c.failWith(.failed_precondition, "the build's session (the CLI's files) never came");
    defer sess.conn.releaseUser();
    const lim = s.cfg.limits;

    // The Dockerfile, and the ignore file beside it.
    said.begin(try std.fmt.allocPrint(a, "[internal] load build definition from {s}", .{fe.filename}));
    const specific = try std.fmt.allocPrint(a, "{s}.dockerignore", .{fe.filename});
    var small: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
    try small.put(a, fe.filename, null);
    try small.put(a, specific, null);
    _ = diffCopy(a, sess, "dockerfile", &.{ fe.filename, specific }, &.{}, .{ .memory = &small }, lim, &why) catch |e|
        return transferFailed(c, &said, e, why);
    const dockerfile_text = small.get(fe.filename).? orelse {
        said.end("no Dockerfile");
        return c.failWith(.not_found, try std.fmt.allocPrint(a, "failed to read dockerfile: open {s}: no such file or directory", .{fe.filename}));
    };
    said.end(null);
    said.begin("[internal] load .dockerignore");
    const ignore_text: []const u8 = small.get(specific).? orelse blk: {
        var ign: std.StringArrayHashMapUnmanaged(?[]const u8) = .empty;
        try ign.put(a, ".dockerignore", null);
        _ = diffCopy(a, sess, "context", &.{".dockerignore"}, &.{}, .{ .memory = &ign }, lim, &why) catch |e|
            return transferFailed(c, &said, e, why);
        break :blk ign.get(".dockerignore").? orelse "";
    };
    said.end(null);
    const excludes = try ignorePatterns(a, ignore_text);

    // The context, as a tar into the job's directory, unpacked there.
    said.begin("[internal] load build context");
    const n = s.counters.builds.fetchAdd(1, .acq_rel) + 1;
    const tar_path = try std.fmt.allocPrint(a, "{s}/buildkit-{d}.tar", .{ s.cfg.scratch, n });
    const dir_path = try std.fmt.allocPrint(a, "{s}/buildkit-{d}", .{ s.cfg.scratch, n });
    defer docker_api.removeScratch(s.io, tar_path, dir_path);
    {
        const file = std.Io.Dir.cwd().createFile(s.io, tar_path, .{ .exclusive = true }) catch
            return c.failWith(.internal, "the build context could not be written");
        defer file.close(s.io);
        var wbuf: [64 * 1024]u8 = undefined;
        var fw = file.writer(s.io, &wbuf);
        var tw: TarWriter = .{ .a = a, .w = &fw.interface };
        const copied = diffCopy(a, sess, "context", &.{}, excludes, .{ .tar = &tw }, lim, &why) catch |e| return transferFailed(c, &said, e, why);
        tw.finish() catch return c.failWith(.internal, "the build context could not be written");
        fw.interface.flush() catch return c.failWith(.internal, "the build context could not be written");
        said.log(try std.fmt.allocPrint(a, "transferring context: {d} files, {d} bytes done\n", .{ copied.entries, copied.bytes }));
    }
    if (docker_api.unpackContext(s, a, tar_path, dir_path)) |w| {
        said.end(w);
        return c.failWith(.invalid_argument, w);
    }
    said.end(null);

    // The build, said as it goes. Its plan only for a mode=max provenance, which says it.
    const max, const cache = blk: {
        const h = &s.buildkit;
        h.lock(s.io);
        defer h.unlock(s.io);
        break :blk .{ if (b.provenance) |p| p.max else false, b.cache };
    };
    for (fe.cache_skipped.items) |x| try skipCache(a, &skipped, x.kind, x.exporting);
    for (cache.skipped.items) |x| if (!x.exporting) try skipCache(a, &skipped, x.kind, x.exporting);
    try saySkipped(a, &said, skipped.items);
    if (cache.imports and !fe.no_cache) {
        // Nothing to fetch: the build takes each step's layer from the store by its key.
        said.begin("importing cache from the runner's layer store (type=gha)");
        said.log("the layers kept by earlier builds in this job's repository and trust scope " ++
            "are used; nothing is fetched from GitHub's cache service\n");
        said.end(null);
    }
    var plan: []const docker_api.BuildStage = &.{};
    var auth: SessionAuth = .init(sess, s.io);
    var secret_uses: []const dockerfile.SecretUse = &.{};
    var session_secrets: SessionSecrets = .{ .sess = sess };
    const built = builder.buildFn(builder.ptr, a, .{
        .context = dir_path,
        .dockerfile = fe.filename,
        .dockerfile_text = dockerfile_text,
        .args = fe.args.items,
        .target = fe.target,
        .no_cache = fe.no_cache,
        .labels = fe.labels.items,
        .plan = if (max) &plan else null,
        .auth = &auth.iface,
        .secrets = &session_secrets.iface,
        .secret_uses = &secret_uses,
    }, said.progress()) catch |e| docker_api.Built{ .failed = try std.fmt.allocPrint(a, "the build: {t}", .{e}) };
    switch (built) {
        .failed => |w| {
            said.end(w);
            return c.failWith(.unknown, w);
        },
        .image => |img| {
            said.end(null);
            _ = s.counters.built.fetchAdd(1, .acq_rel);
            const id = try std.fmt.allocPrint(a, "zig-runner-{d}", .{n});
            {
                const h = &s.buildkit;
                h.lock(s.io);
                defer h.unlock(s.io);
                const ba = b.arena.allocator();
                b.image = try copyImage(ba, img);
                b.result_id = try ba.dupe(u8, id);
                const uses = try ba.alloc(dockerfile.SecretUse, secret_uses.len);
                for (secret_uses, uses) |u, *o|
                    o.* = .{ .id = try ba.dupe(u8, u.id), .optional = u.optional };
                b.secrets = uses;
                if (max) {
                    b.dockerfile_text = try ba.dupe(u8, dockerfile_text);
                    b.plan = try copyPlan(ba, plan);
                }
            }
            var ref: pb.Writer = .init(a);
            try ref.bytes(1, id);
            var result: pb.Writer = .init(a);
            try result.bytesAlways(3, ref.bytesWritten());
            var out: pb.Writer = .init(a);
            try out.bytesAlways(3, result.bytesWritten());
            return c.ok(out.bytesWritten());
        },
    }
}

fn refused(c: *Call, what: []const u8) !void {
    c.s.bump("unsupported");
    return c.failWith(.unimplemented, try notServed(c.a, what));
}

fn transferFailed(c: *Call, said: *Said, e: FetchError, why: []const u8) !void {
    switch (e) {
        error.Transfer => {
            said.end(why);
            return c.failWith(.unknown, why);
        },
        error.TooLarge => {
            said.end(why);
            return c.failWith(.resource_exhausted, why);
        },
        error.Closed, error.Reset, error.Timeout => {
            said.end("the client's session ended");
            return c.failWith(.unavailable, "the build's session (the CLI's files) ended before its files came");
        },
        error.OutOfMemory, error.Canceled => |x| return x,
    }
}

/// `img`, copied into `a` (the build's arena): what the builder made is in the call's.
fn copyImage(a: Allocator, img: docker_images.Image) !docker_images.Image {
    var out = img;
    out.id = try a.dupe(u8, img.id);
    out.config.entrypoint = try dupeAll(a, img.config.entrypoint);
    out.config.cmd = try dupeAll(a, img.config.cmd);
    out.config.env = try dupeAll(a, img.config.env);
    out.config.workdir = try a.dupe(u8, img.config.workdir);
    out.config.user = try a.dupe(u8, img.config.user);
    out.config.labels = try docker_images.dupeLabels(a, img.config.labels);
    out.config.healthcheck = if (img.config.healthcheck) |h| try h.dupe(a) else null;
    out.config.declared = try img.config.declared.dupe(a);
    out.lowers = try dupeAll(a, img.lowers);
    out.base = try a.dupe(u8, img.base);
    const ms = try a.alloc(docker_images.Material, img.materials.len);
    for (img.materials, ms) |m, *o| o.* = .{ .ref = try a.dupe(u8, m.ref), .digest = try a.dupe(u8, m.digest) };
    out.materials = ms;
    out.provenance = if (img.provenance) |p| try a.dupe(u8, p) else null;
    return out;
}

/// `plan`, copied into `a` (the build's arena).
fn copyPlan(a: Allocator, plan: []const docker_api.BuildStage) ![]const docker_api.BuildStage {
    const out = try a.alloc(docker_api.BuildStage, plan.len);
    for (plan, out) |st, *o| {
        o.* = .{
            .index = st.index,
            .name = try a.dupe(u8, st.name),
            .base = switch (st.base) {
                .image => |ref| .{ .image = try a.dupe(u8, ref) },
                else => st.base,
            },
            .steps = undefined,
        };
        const steps = try a.alloc(docker_api.BuildStep, st.steps.len);
        for (st.steps, steps) |step, *so| {
            so.* = .{ .line = step.line, .key = try a.dupe(u8, step.key), .op = switch (step.op) {
                .run => |r| .{ .run = .{
                    .args = try dupeAll(a, r.args),
                    .env = try dupeAll(a, r.env),
                    .workdir = try a.dupe(u8, r.workdir),
                    .user = try a.dupe(u8, r.user),
                    .cache_targets = try dupeAll(a, r.cache_targets),
                } },
                .copy => |c| .{ .copy = .{
                    .from = c.from,
                    .sources = sources: {
                        const ss = try a.alloc(docker_api.BuildStep.Source, c.sources.len);
                        for (c.sources, ss) |src, *so2| so2.* = switch (src) {
                            .path => |v| .{ .path = try a.dupe(u8, v) },
                            .heredoc => |v| .{ .heredoc = try a.dupe(u8, v) },
                            .url => |v| .{ .url = try a.dupe(u8, v) },
                        };
                        break :sources ss;
                    },
                    .dest = try a.dupe(u8, c.dest),
                    .chown = try a.dupe(u8, c.chown),
                    .chmod = c.chmod,
                    .unpack = c.unpack,
                } },
                .workdir => |w| .{ .workdir = .{
                    .path = try a.dupe(u8, w.path),
                    .user = try a.dupe(u8, w.user),
                } },
            } };
        }
        o.steps = steps;
    }
    return out;
}

fn dupeAll(a: Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |i, *o| o.* = try a.dupe(u8, i);
    return out;
}

/// `LLBBridge/Return`: the client's gateway is done, with the result it was given, or an error.
fn gatewayReturn(c: *Call) !void {
    const s = c.s;
    const req = try c.request();
    const b = (try gatewayBuild(c)) orelse return;
    defer release(s, b);
    var ref_id: []const u8 = "";
    var err: ?[]const u8 = null;
    var r: pb.Reader = .init(req);
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => {
            var rr: pb.Reader = .init(f.bytes() catch return error.BadRequest);
            while (rr.next() catch return error.BadRequest) |g| switch (g.num) {
                3 => {
                    var refr: pb.Reader = .init(g.bytes() catch return error.BadRequest);
                    while (refr.next() catch return error.BadRequest) |x| if (x.num == 1) {
                        ref_id = x.bytes() catch return error.BadRequest;
                    };
                },
                1 => ref_id = g.bytes() catch return error.BadRequest,
                else => {},
            };
        },
        2 => {
            var er: pb.Reader = .init(f.bytes() catch return error.BadRequest);
            var message: []const u8 = "";
            var code: u64 = 0;
            while (er.next() catch return error.BadRequest) |g| switch (g.num) {
                1 => code = g.uint() catch 0,
                2 => message = g.bytes() catch "",
                else => {},
            };
            if (code != 0 or message.len > 0) err = if (message.len > 0) message else "the build failed";
        },
        else => {},
    };
    const h = &s.buildkit;
    {
        h.lock(s.io);
        defer h.unlock(s.io);
        const ba = b.arena.allocator();
        b.return_ref = try ba.dupe(u8, ref_id);
        b.return_error = if (err) |e| try ba.dupe(u8, e) else null;
        b.returned = true;
        h.cond.broadcast(s.io);
    }
    return c.ok("");
}

// --- provenance ---

/// `attest:provenance`, as the runner makes it: SLSA v0.2, mode=min or mode=max.
const Provenance = struct {
    builder_id: []const u8 = "",
    /// `mode=max`: also the Dockerfile and what the builder planned from it (`predicateOf`).
    max: bool = false,
    /// Only on an image pushed or kept (`inline-only=true`, buildx's with `--load`): a layout
    /// goes without it.
    inline_only: bool = false,
    /// The builder's provenance environment (`api_buildx.Config.provenance_env`: buildx's GitHub
    /// Actions context), a JSON object whose members BuildKit puts beside `platform` in a SLSA
    /// v0.2 `invocation.environment`; "" for none.
    env: []const u8 = "",
};

/// The build's `attest:provenance` (null when it asks for none), or what of it is not served.
fn provenanceOf(a: Allocator, attrs: []const Attr, why: *[]const u8) !?Provenance {
    var p: ?Provenance = null;
    for (attrs) |at| {
        if (std.mem.eql(u8, at.key, "attest:provenance")) {
            var prov: Provenance = .{};
            var disabled = false;
            var it = std.mem.splitScalar(u8, at.value, ',');
            while (it.next()) |kv| {
                if (kv.len == 0) continue;
                const eq = std.mem.indexOfScalar(u8, kv, '=') orelse kv.len;
                const k = kv[0..eq];
                const v = if (eq < kv.len) kv[eq + 1 ..] else "";
                if (std.mem.eql(u8, k, "mode")) {
                    if (std.mem.eql(u8, v, "max")) {
                        prov.max = true;
                    } else if (std.mem.eql(u8, v, "min")) {
                        prov.max = false;
                    } else {
                        return refuse(why, try std.fmt.allocPrint(a, "provenance mode={s}", .{try clean(a, v)}));
                    }
                } else if (std.mem.eql(u8, k, "builder-id")) {
                    prov.builder_id = v;
                } else if (std.mem.eql(u8, k, "inline-only")) {
                    prov.inline_only = std.mem.eql(u8, v, "true");
                } else if (std.mem.eql(u8, k, "type")) {
                    // `type=provenance` is this.
                } else if (std.mem.eql(u8, k, "version")) {
                    if (!std.mem.eql(u8, v, "v0.2")) return refuse(why, try std.fmt.allocPrint(a, "SLSA provenance version {s} " ++
                        "(the runner writes v0.2's)", .{try clean(a, v)}));
                } else if (std.mem.eql(u8, k, "disabled")) {
                    disabled = std.mem.eql(u8, v, "true");
                } else {
                    return refuse(why, try std.fmt.allocPrint(a, "the provenance option {s}", .{try clean(a, k)}));
                }
            }
            p = if (disabled) null else prov;
        } else if (std.mem.startsWith(u8, at.key, "attest:")) {
            const kind = at.key["attest:".len..];
            if (std.mem.eql(u8, kind, "sbom")) {
                if (std.mem.indexOf(u8, at.value, "disabled=true") != null) continue;
                return refuse(why, "an SBOM attestation (--sbom)");
            }
            return refuse(why, try std.fmt.allocPrint(a, "the attestation {s}", .{try clean(a, kind)}));
        }
    }
    return p;
}

/// The SLSA v0.2 provenance predicate of `img`, as BuildKit's mode=min writes it: who built it,
/// what from (the base images by the digests they were pulled as), how (the Dockerfile, the
/// frontend's arguments: build args and labels, as Docker's do; never a secret, which the frontend
/// options do not hold), and when.
///
/// `mode=max` adds what the runner did that BuildKit's max records, where the runner has it: the
/// Dockerfile itself, under BuildKit's own metadata key and fields (`source.infos`), and the
/// builder's plan, its stages and their steps that make a layer, under the runner's own key
/// (`runner_metadata`). BuildKit's `buildConfig` is its LLB, which the runner never makes: it is
/// left out, as are the parts of BuildKit's metadata that name LLB steps (`source.locations`,
/// `layers`). Every field BuildKit's max has is optional in its own types, so what is written
/// under BuildKit's names means what it means there.
fn predicateOf(a: Allocator, s: *Server, b: *Build, p: Provenance, img: docker_images.Image) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    var js: std.json.Stringify = .{ .writer = &out.writer, .options = .{ .whitespace = .indent_2 } };
    try js.beginObject();
    try js.objectField("builder");
    try js.beginObject();
    try js.objectField("id");
    try js.write(p.builder_id);
    try js.endObject();
    try js.objectField("buildType");
    try js.write("https://mobyproject.org/buildkit@v1");
    try js.objectField("materials");
    try js.beginArray();
    for (img.materials) |m| {
        try js.beginObject();
        try js.objectField("uri");
        try js.write(try purl(a, m.ref));
        try js.objectField("digest");
        try js.beginObject();
        if (std.mem.cutPrefix(u8, m.digest, "sha256:")) |hex| {
            try js.objectField("sha256");
            try js.write(hex);
        }
        try js.endObject();
        try js.endObject();
    }
    try js.endArray();
    try js.objectField("invocation");
    try js.beginObject();
    try js.objectField("configSource");
    try js.beginObject();
    try js.objectField("entryPoint");
    var filename: []const u8 = "Dockerfile";
    for (b.attrs) |at| if (std.mem.eql(u8, at.key, "filename")) {
        filename = at.value;
    };
    try js.write(filename);
    try js.endObject();
    try js.objectField("parameters");
    try js.beginObject();
    try js.objectField("frontend");
    try js.write("dockerfile.v0");
    try js.objectField("args");
    try js.beginObject();
    for (b.attrs) |at| {
        const shown = std.mem.startsWith(u8, at.key, "build-arg:") or std.mem.startsWith(u8, at.key, "label:") or
            std.mem.eql(u8, at.key, "target");
        if (!shown) continue;
        try js.objectField(at.key);
        try js.write(at.value);
    }
    try js.endObject();
    // Each secret's id, and whether it is optional, as BuildKit lists them in a mode=max
    // predicate (Docker 29.1.3's mode=min has none); never a value.
    if (p.max and b.secrets.len > 0) {
        try js.objectField("secrets");
        try js.beginArray();
        for (b.secrets) |sec| {
            try js.beginObject();
            try js.objectField("id");
            try js.write(sec.id);
            if (sec.optional) {
                try js.objectField("optional");
                try js.write(true);
            }
            try js.endObject();
        }
        try js.endArray();
    }
    try js.objectField("locals");
    try js.beginArray();
    for ([_][]const u8{ "context", "dockerfile" }) |n| {
        try js.beginObject();
        try js.objectField("name");
        try js.write(n);
        try js.endObject();
    }
    try js.endArray();
    try js.endObject();
    try js.objectField("environment");
    try js.beginObject();
    try js.objectField("platform");
    try js.write(try std.fmt.allocPrint(a, "linux/{s}", .{archName()}));
    // The builder's own, as BuildKit adds its `provenance.d` (which may not say `platform`:
    // `api_buildx.readConfig` refused that).
    if (p.env.len > 0) {
        const env = try std.json.parseFromSliceLeaky(std.json.Value, a, p.env, .{});
        if (env == .object) {
            var it = env.object.iterator();
            while (it.next()) |kv| if (!std.mem.eql(u8, kv.key_ptr.*, "platform")) {
                try js.objectField(kv.key_ptr.*);
                try js.write(kv.value_ptr.*);
            };
        }
    }
    try js.endObject();
    try js.endObject();
    try js.objectField("metadata");
    try js.beginObject();
    try js.objectField("buildInvocationID");
    try js.write(b.ref);
    try js.objectField("buildStartedOn");
    try js.write(try timefmt.isoTime(a, b.started_ms));
    try js.objectField("buildFinishedOn");
    try js.write(try timefmt.isoTime(a, realMs()));
    try js.objectField("completeness");
    try js.beginObject();
    try js.objectField("parameters");
    try js.write(true);
    try js.objectField("environment");
    try js.write(true);
    try js.objectField("materials");
    try js.write(false);
    try js.endObject();
    try js.objectField("reproducible");
    try js.write(false);
    const vcs = try vcsOf(a, b.attrs);
    if (p.max or vcs.len > 0) {
        try js.objectField("https://mobyproject.org/buildkit@v1#metadata");
        try js.beginObject();
        if (vcs.len > 0) {
            try js.objectField("vcs");
            try js.beginObject();
            for (vcs) |at| {
                try js.objectField(at.key);
                try js.write(at.value);
            }
            try js.endObject();
        }
    }
    if (p.max) {
        try js.objectField("source");
        try js.beginObject();
        try js.objectField("infos");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("filename");
        try js.write(filename);
        try js.objectField("language");
        try js.write("Dockerfile");
        try js.objectField("data");
        const enc = std.base64.standard.Encoder;
        const data = try a.alloc(u8, enc.calcSize(b.dockerfile_text.len));
        try js.write(enc.encode(data, b.dockerfile_text));
        try js.endObject();
        try js.endArray();
        try js.endObject();
    }
    if (p.max or vcs.len > 0) try js.endObject();
    if (p.max) {
        try js.objectField(runner_metadata);
        try js.beginObject();
        try js.objectField("stages");
        try writePlan(&js, b.plan);
        try js.endObject();
    }
    try js.endObject();
    try js.endObject();
    _ = s;
    return out.written();
}

/// The build's `vcs:*` frontend options (buildx's git metadata) as BuildKit writes them in its
/// metadata's `vcs`, in either mode: the key less `vcs:`, an empty value left out, the source's
/// credentials masked; by key.
fn vcsOf(a: Allocator, attrs: []const Attr) ![]const Attr {
    var out: std.ArrayList(Attr) = .empty;
    for (attrs) |at| {
        const key = std.mem.cutPrefix(u8, at.key, "vcs:") orelse continue;
        if (at.value.len == 0) continue;
        const value = if (std.mem.eql(u8, key, "source")) try redactCredentials(a, at.value) else at.value;
        try out.append(a, .{ .key = key, .value = value });
    }
    std.mem.sort(Attr, out.items, {}, struct {
        fn lt(_: void, x: Attr, y: Attr) bool {
            return std.mem.lessThan(u8, x.key, y.key);
        }
    }.lt);
    return out.items;
}

/// A URL's user and password masked, as BuildKit's `urlutil.RedactCredentials` masks them
/// (`https://user:token@host/r.git` is `https://xxxxx:xxxxx@host/r.git`); anything else as is.
fn redactCredentials(a: Allocator, url: []const u8) ![]const u8 {
    const sep = std.mem.indexOf(u8, url, "://") orelse return url;
    const start = sep + 3;
    const end = std.mem.indexOfAnyPos(u8, url, start, "/?#") orelse url.len;
    const at = std.mem.lastIndexOfScalar(u8, url[start..end], '@') orelse return url;
    const userinfo = url[start..][0..at];
    const colon = std.mem.indexOfScalar(u8, userinfo, ':');
    const user = if (colon) |c| userinfo[0..c] else userinfo;
    const mask: []const u8 = if (user.len > 0 and colon != null)
        "xxxxx:xxxxx"
    else if (user.len > 0)
        "xxxxx"
    else if (colon != null)
        ":xxxxx"
    else
        return url;
    return std.mem.concat(a, u8, &.{ url[0..start], mask, url[start + at ..] });
}

/// The key of the runner's own part of a `mode=max` predicate's metadata: named as BuildKit
/// names its own (`https://mobyproject.org/buildkit@v1#metadata`), and not to be taken for it.
const runner_metadata = "https://github.com/Open-Blue/zig-runner#metadata";

/// The builder's plan, as a `mode=max` predicate says it: each stage the image needs, what it
/// starts from, and its steps that make a layer, by their line, their layer's key and what they
/// do. A kind is an object's one key (`{"image": "alpine:3.22"}`, `{"stage": 0}`).
fn writePlan(js: *std.json.Stringify, plan: []const docker_api.BuildStage) !void {
    try js.beginArray();
    for (plan) |st| {
        try js.beginObject();
        try js.objectField("index");
        try js.write(st.index);
        try js.objectField("name");
        try js.write(st.name);
        try js.objectField("base");
        try js.beginObject();
        switch (st.base) {
            .image => |ref| {
                try js.objectField("image");
                try js.write(ref);
            },
            .stage => |n| {
                try js.objectField("stage");
                try js.write(n);
            },
            .scratch => {
                try js.objectField("scratch");
                try js.write(true);
            },
        }
        try js.endObject();
        try js.objectField("steps");
        try js.beginArray();
        for (st.steps) |step| {
            try js.beginObject();
            try js.objectField("line");
            try js.write(step.line);
            try js.objectField("key");
            try js.write(step.key);
            switch (step.op) {
                .run => |r| {
                    try js.objectField("run");
                    try js.beginObject();
                    try js.objectField("args");
                    try js.write(r.args);
                    try js.objectField("env");
                    try js.write(r.env);
                    try js.objectField("workdir");
                    try js.write(r.workdir);
                    try js.objectField("user");
                    try js.write(r.user);
                    try js.objectField("cacheTargets");
                    try js.write(r.cache_targets);
                    try js.endObject();
                },
                .copy => |c| {
                    try js.objectField("copy");
                    try js.beginObject();
                    try js.objectField("from");
                    try js.beginObject();
                    switch (c.from) {
                        .context => {
                            try js.objectField("context");
                            try js.write(true);
                        },
                        .stage => |n| {
                            try js.objectField("stage");
                            try js.write(n);
                        },
                        .image => {
                            try js.objectField("image");
                            try js.write(true);
                        },
                    }
                    try js.endObject();
                    try js.objectField("sources");
                    try js.beginArray();
                    for (c.sources) |src| {
                        try js.beginObject();
                        try js.objectField(@tagName(src));
                        try js.write(switch (src) {
                            inline else => |v| v,
                        });
                        try js.endObject();
                    }
                    try js.endArray();
                    try js.objectField("dest");
                    try js.write(c.dest);
                    try js.objectField("chown");
                    try js.write(c.chown);
                    if (c.chmod) |m| {
                        try js.objectField("chmod");
                        try js.print("\"{o}\"", .{m});
                    }
                    try js.objectField("unpack");
                    try js.write(c.unpack);
                    try js.endObject();
                },
                .workdir => |w| {
                    try js.objectField("workdir");
                    try js.beginObject();
                    try js.objectField("path");
                    try js.write(w.path);
                    try js.objectField("user");
                    try js.write(w.user);
                    try js.endObject();
                },
            }
            try js.endObject();
        }
        try js.endArray();
        try js.endObject();
    }
    try js.endArray();
}

/// A base image's package URL, as BuildKit writes a material's: `pkg:docker/<name>@<tag>` with
/// Docker Hub's names short, and the platform.
fn purl(a: Allocator, ref: []const u8) ![]const u8 {
    var buf: [400]u8 = undefined;
    const normal = docker_images.normalize(&buf, ref) catch ref;
    const at = std.mem.indexOfScalar(u8, normal, '@');
    const name_tag = if (at) |i| normal[0..i] else normal;
    const colon = std.mem.lastIndexOfScalar(u8, name_tag, ':');
    const slash = std.mem.lastIndexOfScalar(u8, name_tag, '/') orelse 0;
    const has_tag = colon != null and colon.? > slash;
    const name = if (has_tag) name_tag[0..colon.?] else name_tag;
    const version = if (at) |i| normal[i + 1 ..] else if (has_tag) name_tag[colon.? + 1 ..] else "latest";
    return std.fmt.allocPrint(a, "pkg:docker/{s}@{s}?platform=linux%2F{s}", .{ name, version, archName() });
}

/// `predicate` kept for buildx to read back (`ListenBuildHistory`, `Content`).
fn remember(s: *Server, ref: []const u8, image_digest: []const u8, predicate: []const u8) !void {
    const gpa = s.gpa;
    var rec: Record = .{
        .ref = try gpa.dupe(u8, ref),
        .image_digest = undefined,
        .predicate = undefined,
        .predicate_digest = undefined,
        .created_ms = realMs(),
    };
    errdefer gpa.free(rec.ref);
    rec.image_digest = try gpa.dupe(u8, image_digest);
    errdefer gpa.free(rec.image_digest);
    rec.predicate = try gpa.dupe(u8, predicate);
    errdefer gpa.free(rec.predicate);
    var sum: [32]u8 = undefined;
    Sha256.hash(predicate, &sum, .{});
    rec.predicate_digest = try std.fmt.allocPrint(gpa, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
    errdefer gpa.free(rec.predicate_digest);
    const h = &s.buildkit;
    h.lock(s.io);
    defer h.unlock(s.io);
    if (h.history.items.len >= max_history) h.history.orderedRemove(0).free(gpa);
    try h.history.append(gpa, rec);
}

/// `Control/ListenBuildHistory`, as buildx asks it after a build (`EarlyExit`): the finished
/// build's record, with its provenance's descriptor, or none; then the end.
fn history(c: *Call) !void {
    const s = c.s;
    const a = c.a;
    const req = try c.request();
    var ref: []const u8 = "";
    var early = false;
    var r: pb.Reader = .init(req);
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => {},
        2 => ref = f.bytes() catch return error.BadRequest,
        3 => early = f.boolean() catch return error.BadRequest,
        else => {},
    };
    if (!early) return refused(c, "following the build history (docker buildx history)");
    const h = &s.buildkit;
    var event: ?[]const u8 = null;
    {
        h.lock(s.io);
        defer h.unlock(s.io);
        for (h.history.items) |rec| if (ref.len > 0 and std.mem.eql(u8, rec.ref, ref)) {
            event = try historyEvent(a, rec);
        };
    }
    if (event) |e| try c.reply.send(e);
    return c.ok(null);
}

fn historyEvent(a: Allocator, rec: Record) ![]const u8 {
    var image: pb.Writer = .init(a);
    try image.bytes(1, oci_push.oci_index);
    try image.bytes(2, rec.image_digest);
    var att: pb.Writer = .init(a);
    try att.bytes(1, oci_push.in_toto);
    try att.bytes(2, rec.predicate_digest);
    try att.uint(3, rec.predicate.len);
    try att.mapEntry(5, "in-toto.io/predicate-type", oci_push.slsa_v02);
    var result: pb.Writer = .init(a);
    try result.bytesAlways(1, image.bytesWritten());
    try result.bytesAlways(2, att.bytesWritten());
    var record: pb.Writer = .init(a);
    try record.bytes(1, rec.ref);
    try record.bytes(6, try timestamp(a, @as(i128, rec.created_ms) * std.time.ns_per_ms));
    try record.bytes(7, try timestamp(a, @as(i128, rec.created_ms) * std.time.ns_per_ms));
    try record.bytesAlways(10, result.bytesWritten());
    var ev: pb.Writer = .init(a);
    try ev.uint(1, 1); // COMPLETE
    try ev.bytesAlways(2, record.bytesWritten());
    return ev.bytesWritten();
}

/// The predicate `digest` names, copied into `a`; null for none kept.
fn blobOf(s: *Server, a: Allocator, digest: []const u8) !?[]const u8 {
    const h = &s.buildkit;
    h.lock(s.io);
    defer h.unlock(s.io);
    for (h.history.items) |rec| if (std.mem.eql(u8, rec.predicate_digest, digest)) return try a.dupe(u8, rec.predicate);
    return null;
}

fn digestField(req: []const u8) ![]const u8 {
    var r: pb.Reader = .init(req);
    while (r.next() catch return error.BadRequest) |f| if (f.num == 1) return f.bytes() catch error.BadRequest;
    return "";
}

fn contentInfo(c: *Call) !void {
    const req = try c.request();
    const digest = try digestField(req);
    const blob = (try blobOf(c.s, c.a, digest)) orelse return c.failWith(.not_found, "content digest not found");
    var i: pb.Writer = .init(c.a);
    try i.bytes(1, digest);
    try i.uint(2, blob.len);
    var out: pb.Writer = .init(c.a);
    try out.bytesAlways(1, i.bytesWritten());
    return c.ok(out.bytesWritten());
}

fn contentRead(c: *Call) !void {
    const req = try c.request();
    var digest: []const u8 = "";
    var offset: u64 = 0;
    var size: u64 = 0;
    var r: pb.Reader = .init(req);
    while (r.next() catch return error.BadRequest) |f| switch (f.num) {
        1 => digest = f.bytes() catch return error.BadRequest,
        2 => offset = f.uint() catch return error.BadRequest,
        3 => size = f.uint() catch return error.BadRequest,
        else => {},
    };
    const blob = (try blobOf(c.s, c.a, digest)) orelse return c.failWith(.not_found, "content digest not found");
    if (offset > blob.len) return c.failWith(.invalid_argument, "the offset is past the content's end");
    // At most `blob.len`, so its type is a usize.
    const from = @min(offset, blob.len);
    // A size past the end (2^64-1 too) reads to the end.
    const end = if (size == 0) blob.len else @min(blob.len, offset +| size);
    var out: pb.Writer = .init(c.a);
    try out.uint(1, offset);
    try out.bytes(2, blob[from..end]);
    return c.ok(out.bytesWritten());
}

// --- clocks ---

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / 1_000_000;
}

fn nowNs() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn realMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return ts.sec *| std.time.ms_per_s +| @divFloor(ts.nsec, std.time.ns_per_ms);
}

// --- tests ---

const testing = std.testing;

test "ignorePatterns: .dockerignore's lines as BuildKit gives them to fsutil" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try ignorePatterns(arena.allocator(), "# a comment\n  skip.txt  \r\n\n/abs/x\n!keep/../keep.txt\n./a//b/\n *.log\n");
    const want = [_][]const u8{ "skip.txt", "abs/x", "!keep.txt", "a/b", "*.log" };
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "validPath: fsutil's relative paths, nothing that climbs or is absolute" {
    for ([_][]const u8{ "a", "a/b", ".dockerignore", "a/.b/c..d" }) |p| try testing.expect(validPath(p));
    for ([_][]const u8{ "", "/a", "a/../b", "..", "a//b", "./a", "a/", "a\x00b" }) |p| try testing.expect(!validPath(p));
}

/// The CLI's side of a test: its `/grpc` client and its `/session` server, over the job's API's
/// socket, upgraded as the docker CLI upgrades them.
const FakeCli = struct {
    grpc_fd: linux.fd_t = -1,
    session_fd: linux.fd_t = -1,
    grpc_end: h2.Fd = undefined,
    session_end: h2.Fd = undefined,
    grpc: h2.Conn = undefined,
    session: h2.Conn = undefined,
    /// Whether `grpc` and `session` are made (`init`), and so are `stop`'s to free.
    made: [2]bool = .{ false, false },
    /// Each connection's reading thread (`runConn`), once started.
    threads: [2]?std.Thread = .{ null, null },
    /// Counts the connections' reading threads while they run, if set (the test of a failed
    /// start): one that outlived its `FakeCli` would read and free through its dead frame.
    running: ?*std.atomic.Value(u32) = null,
    /// Fails `openTunnel` once both connections' threads run, as a failure partway through a
    /// start would (the test of a failed start).
    fail_in_start: bool = false,
    /// The docker-container driver's session (`startTunnelled`): its call, the socket its server's
    /// bytes go through, and the two threads that carry them.
    tunnel: ?*h2.Stream = null,
    tunnel_fd: linux.fd_t = -1,
    pumps: [2]?std.Thread = .{ null, null },
    files: *Files,
    /// The runner's end of a connection it serves as a builder's `dial-stdio` stream would be
    /// served, with its provenance environment (`startDirect`), and the thread serving it.
    direct_fd: linux.fd_t = -1,
    direct: ?std.Thread = null,
    served: std.ArrayList(std.Thread) = .empty,
    mu: std.Io.Mutex = .init,
    on_session: h2.Conn.OnStream = .{ .onFn = onSessionStream },

    /// Words, each followed by a space, as long as they fit.
    const Text = struct {
        buf: [512]u8 = undefined,
        len: usize = 0,

        fn add(t: *Text, word: []const u8) void {
            if (t.len + word.len + 1 > t.buf.len) return;
            @memcpy(t.buf[t.len..][0..word.len], word);
            t.buf[t.len + word.len] = ' ';
            t.len += word.len + 1;
        }

        fn text(t: *const Text) []const u8 {
            return t.buf[0..t.len];
        }
    };

    /// What the session serves: the directories by their `dir-name`, and the credentials.
    const Files = struct {
        dockerfile: []const u8,
        context: []const struct { path: []const u8, body: ?[]const u8 },
        /// The exclude patterns the runner sent for the context, as the client saw them.
        excludes: std.ArrayList([]const u8) = .empty,
        credentials_asked: std.atomic.Value(u32) = .init(0),
        /// The `Auth` methods called, by their names, each followed by a space; behind `mu`.
        auth_calls: Text = .{},
        /// Whether `GetTokenAuthority` gives a key (buildx's default), or says `Unavailable` (as
        /// with `BUILDKIT_NO_CLIENT_TOKEN`).
        authority: bool = true,
        /// The last `FetchToken`'s fields, space-separated; behind `mu`.
        fetched: Text = .{},
        /// The one secret the session has (its id and value), as `--secret` gives one, and how
        /// often one was asked for.
        secret: ?[2][]const u8 = null,
        secrets_asked: std.atomic.Value(u32) = .init(0),
        /// What `FileSend/DiffCopy` brought (an exporter's tar), and its `exporter-md-*` digest.
        received: std.ArrayList(u8) = .empty,
        received_digest: std.ArrayList(u8) = .empty,
        mu: std.Io.Mutex = .init,

        fn deinit(f: *Files) void {
            for (f.excludes.items) |x| testing.allocator.free(x);
            f.excludes.deinit(testing.allocator);
            f.received.deinit(testing.allocator);
            f.received_digest.deinit(testing.allocator);
        }
    };

    fn upgrade(path: []const u8, head: []const u8) !struct { fd: linux.fd_t, rest: []const u8 } {
        const fd = try docker_api.connect(path);
        errdefer _ = linux.close(fd);
        _ = linux.sendto(fd, head.ptr, head.len, linux.MSG.NOSIGNAL, null, 0);
        var got: [512]u8 = undefined;
        var n: usize = 0;
        // Byte by byte: what follows the head is the server's first h2 frames.
        while (std.mem.indexOf(u8, got[0..n], "\r\n\r\n") == null) {
            if (n == got.len) return error.TestUnexpectedResult;
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&fds, 1, 5000) != 1) return error.TestUnexpectedResult;
            const rc = linux.read(fd, got[n..].ptr, 1);
            if (linux.errno(rc) != .SUCCESS or rc == 0) return error.TestUnexpectedResult;
            n += 1;
        }
        if (!std.mem.startsWith(u8, &got, "HTTP/1.1 101 ")) return error.TestUnexpectedResult;
        return .{ .fd = fd, .rest = "" };
    }

    /// The session as the docker-container driver opens it: `Control/Session` on the gRPC
    /// connection, the CLI's HTTP/2 server inside the call's messages (`tunnel`), carried by two
    /// threads between the call and a socket pair.
    fn startTunnelled(cli: *FakeCli, path: []const u8, methods: []const []const u8) !void {
        errdefer cli.stop();
        try cli.startGrpc(path);
        try cli.openTunnel(methods);
    }

    /// `startTunnelled`, its gRPC connection served by `serveOn` with `env`, as a builder's
    /// `dial-stdio` is (less Docker's stdout frames, which `docker_api`'s tests read).
    fn startDirect(cli: *FakeCli, s: *Server, env: []const u8, methods: []const []const u8) !void {
        // A start that fails partway ends what it started: no thread outlives its owner.
        errdefer cli.stop();
        var pair: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.TestUnexpectedResult;
        cli.direct_fd = pair[1];
        cli.direct = try std.Thread.spawn(.{}, serveOn, .{ s, pair[1], @as([]const u8, ""), false, env });
        cli.grpc_fd = pair[0];
        cli.grpc_end = .{ .fd = pair[0] };
        cli.grpc = .init(testing.allocator, testing.io, .client, cli.grpc_end.sink());
        cli.made[0] = true;
        cli.grpc.limits.wait_ms = call_wait_ms;
        try cli.grpc.start();
        try cli.spawnConn(0);
        try cli.openTunnel(methods);
    }

    fn openTunnel(cli: *FakeCli, methods: []const []const u8) !void {
        errdefer cli.stop();
        var extra: std.ArrayList(h2.Header) = .empty;
        defer extra.deinit(testing.allocator);
        try extra.append(testing.allocator, .{ .name = "x-docker-expose-session-uuid", .value = "sess-1" });
        try extra.append(testing.allocator, .{ .name = "x-docker-expose-session-sharedkey", .value = "k" });
        for (methods) |m| try extra.append(testing.allocator, .{ .name = "x-docker-expose-session-grpc-method", .value = m });
        const st = try h2.call(&cli.grpc, control ++ "Session", extra.items);
        cli.tunnel = st;
        var pair: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS) return error.TestUnexpectedResult;
        cli.session_fd = pair[0];
        cli.tunnel_fd = pair[1];
        cli.session_end = .{ .fd = pair[0] };
        cli.session = .init(testing.allocator, testing.io, .server, cli.session_end.sink());
        cli.made[1] = true;
        cli.session.limits.wait_ms = 5000;
        cli.session.on_stream = &cli.on_session;
        try cli.session.start();
        try cli.spawnConn(1);
        if (cli.fail_in_start) return error.TestFailEarly;
        cli.pumps[0] = try std.Thread.spawn(.{}, toTunnel, .{cli});
        cli.pumps[1] = try std.Thread.spawn(.{}, fromTunnel, .{cli});
    }

    /// What the CLI's session server writes, sent as the call's `BytesMessage`s; the call's end
    /// once it writes no more.
    fn toTunnel(cli: *FakeCli) void {
        var buf: [16 + 16384]u8 = undefined;
        while (true) {
            const rc = linux.read(cli.tunnel_fd, buf[8..].ptr, buf.len - 8);
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            var w: pb.Writer = .init(testing.allocator);
            defer w.out.deinit(testing.allocator);
            w.bytes(1, buf[8..][0..rc]) catch break;
            h2.writeMessage(cli.tunnel.?, w.bytesWritten(), false) catch break;
        }
        // The test's runner fails on what it does not get.
        cli.tunnel.?.write("", true) catch return;
    }

    /// The runner's messages on the call, their bytes to the CLI's session server.
    fn fromTunnel(cli: *FakeCli) void {
        defer _ = linux.shutdown(cli.tunnel_fd, linux.SHUT.WR);
        while (true) {
            const m = (h2.readMessage(cli.tunnel.?, testing.allocator, h2.max_message) catch |e| switch (e) {
                // A build's quiet spell: the session lasts as long as the call.
                error.Timeout => continue,
                else => return,
            }) orelse return;
            defer testing.allocator.free(m);
            var r: pb.Reader = .init(m);
            while (r.next() catch return) |f| if (f.num == 1) {
                const bytes = f.bytes() catch return;
                _ = linux.sendto(cli.tunnel_fd, bytes.ptr, bytes.len, linux.MSG.NOSIGNAL, null, 0);
            };
        }
    }

    fn start(cli: *FakeCli, path: []const u8, methods: []const []const u8) !void {
        errdefer cli.stop();
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(testing.allocator);
        try head.appendSlice(testing.allocator, "POST /session HTTP/1.1\r\nHost: \r\nConnection: Upgrade\r\nUpgrade: h2c\r\n" ++
            "X-Docker-Expose-Session-Uuid: sess-1\r\nX-Docker-Expose-Session-Sharedkey: k\r\n");
        for (methods) |m| try head.print(testing.allocator, "X-Docker-Expose-Session-Grpc-Method: {s}\r\n", .{m});
        try head.appendSlice(testing.allocator, "\r\n");
        const sess = try upgrade(path, head.items);
        cli.session_fd = sess.fd;
        cli.session_end = .{ .fd = sess.fd };
        cli.session = .init(testing.allocator, testing.io, .server, cli.session_end.sink());
        cli.made[1] = true;
        cli.session.limits.wait_ms = 5000;
        cli.session.on_stream = &cli.on_session;
        try cli.session.start();
        try cli.spawnConn(1);
        try cli.startGrpc(path);
    }

    fn startGrpc(cli: *FakeCli, path: []const u8) !void {
        errdefer cli.stop();
        const grpc = try upgrade(path, "POST /grpc HTTP/1.1\r\nHost: \r\nContent-Length: 0\r\nConnection: Upgrade\r\nUpgrade: h2c\r\n\r\n");
        cli.grpc_fd = grpc.fd;
        cli.grpc_end = .{ .fd = grpc.fd };
        cli.grpc = .init(testing.allocator, testing.io, .client, cli.grpc_end.sink());
        cli.made[0] = true;
        cli.grpc.limits.wait_ms = call_wait_ms;
        try cli.grpc.start();
        try cli.spawnConn(0);
    }

    /// Connection `i`'s reading thread (0 `grpc`, 1 `session`).
    fn spawnConn(cli: *FakeCli, i: usize) !void {
        const conn, const end = if (i == 0) .{ &cli.grpc, &cli.grpc_end } else .{ &cli.session, &cli.session_end };
        if (cli.running) |r| _ = r.fetchAdd(1, .acq_rel);
        errdefer if (cli.running) |r| {
            _ = r.fetchSub(1, .acq_rel);
        };
        cli.threads[i] = try std.Thread.spawn(.{}, runConn, .{ conn, end, cli.running });
    }

    /// `running` is passed, not read from the `FakeCli`: it is counted down once `run` is done
    /// with the connection, its last free included.
    fn runConn(conn: *h2.Conn, end: *const h2.Fd, running: ?*std.atomic.Value(u32)) void {
        conn.run(end, "");
        if (running) |r| _ = r.fetchSub(1, .acq_rel);
    }

    /// Ends and joins whatever was started, however far a start got; once is enough, and again is
    /// nothing. A test defers it right after its `FakeCli`: its threads read the `FakeCli`, which
    /// is on the test's stack, and free through `testing.allocator`, so none may outlive a test
    /// that fails early.
    fn stop(cli: *FakeCli) void {
        if (cli.tunnel) |st| {
            // The session's end, as buildx ends it: the call's, and the tunnel's.
            if (cli.tunnel_fd >= 0) _ = linux.shutdown(cli.tunnel_fd, linux.SHUT.RDWR);
            for (&cli.pumps) |*p| if (p.*) |t| {
                t.join();
                p.* = null;
            };
            st.release();
            cli.tunnel = null;
        }
        if (cli.tunnel_fd >= 0) _ = linux.close(cli.tunnel_fd);
        cli.tunnel_fd = -1;
        if (cli.grpc_fd >= 0) _ = linux.shutdown(cli.grpc_fd, linux.SHUT.RDWR);
        if (cli.session_fd >= 0) _ = linux.shutdown(cli.session_fd, linux.SHUT.RDWR);
        for (&cli.threads) |*th| if (th.*) |t| {
            t.join();
            th.* = null;
        };
        if (cli.made[0]) cli.grpc.waitUnused();
        if (cli.made[1]) cli.session.waitUnused();
        for (cli.served.items) |t| t.join();
        cli.served.deinit(testing.allocator);
        cli.served = .empty;
        if (cli.made[0]) cli.grpc.deinit();
        if (cli.made[1]) cli.session.deinit();
        cli.made = .{ false, false };
        if (cli.grpc_fd >= 0) _ = linux.close(cli.grpc_fd);
        if (cli.session_fd >= 0) _ = linux.close(cli.session_fd);
        cli.grpc_fd = -1;
        cli.session_fd = -1;
        if (cli.direct) |t| {
            t.join();
            _ = linux.close(cli.direct_fd);
            cli.direct = null;
            cli.direct_fd = -1;
        }
    }

    /// How long a call of the CLI's may go unanswered before it fails the test: no answer may
    /// hang. Not a second, as it was: a tunnelled session's Solve took longer than that under a
    /// pre-push's nine shards (2026-12-26), and the tests are of the answers, not of how soon
    /// they come.
    const call_wait_ms = 30_000;

    const Answer = struct { messages: []const []const u8, status: h2.Status, message: []const u8 };

    /// A call of the CLI's: `payload` sent, every message and the status read.
    fn call(cli: *FakeCli, a: Allocator, path: []const u8, extra: []const h2.Header, payload: []const u8) !Answer {
        const st = try h2.call(&cli.grpc, path, extra);
        defer st.release();
        try h2.writeMessage(st, payload, true);
        var msgs: std.ArrayList([]const u8) = .empty;
        while (try h2.readMessage(st, a, h2.max_message)) |m| try msgs.append(a, m);
        const e = try h2.ended(st, a);
        return .{ .messages = msgs.items, .status = e.status, .message = e.message };
    }

    fn onSessionStream(on: *h2.Conn.OnStream, st: *h2.Stream) void {
        const cli: *FakeCli = @fieldParentPtr("on_session", on);
        st.conn.acquireUser();
        const t = std.Thread.spawn(.{}, serveSession_, .{ cli, st }) catch {
            st.release();
            st.conn.releaseUser();
            return;
        };
        cli.mu.lockUncancelable(testing.io);
        defer cli.mu.unlock(testing.io);
        cli.served.append(testing.allocator, t) catch t.detach();
    }

    fn serveSession_(cli: *FakeCli, st: *h2.Stream) void {
        const c = st.conn;
        defer c.releaseUser();
        defer st.release();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var r: h2.Reply = .{ .s = st };
        const headers = st.headers orelse return;
        const path = h2.field(headers, ":path") orelse "";
        if (std.mem.startsWith(u8, path, "/moby.filesync.v1.Auth/")) {
            const f = cli.files;
            f.mu.lockUncancelable(testing.io);
            f.auth_calls.add(path["/moby.filesync.v1.Auth/".len..]);
            f.mu.unlock(testing.io);
        }
        if (std.mem.eql(u8, path, "/moby.filesync.v1.Auth/GetTokenAuthority")) {
            const m = (h2.readMessage(st, a, 1 << 20) catch return) orelse return;
            var mr: pb.Reader = .init(m);
            var salt: usize = 0;
            while (mr.next() catch return) |fld| if (fld.num == 2) {
                salt = (fld.bytes() catch return).len;
            };
            // buildx's: a key made for the salt, or no client tokens at all.
            if (!cli.files.authority or salt == 0) return r.finish(a, .unavailable, "client side tokens disabled") catch return;
            var w: pb.Writer = .init(a);
            w.bytes(1, &@as([32]u8, @splat(7))) catch return;
            r.send(w.bytesWritten()) catch return;
            return r.finish(a, .ok, "") catch return;
        }
        if (std.mem.eql(u8, path, "/moby.filesync.v1.Auth/FetchToken")) {
            const m = (h2.readMessage(st, a, 1 << 20) catch return) orelse return;
            const f = cli.files;
            f.mu.lockUncancelable(testing.io);
            f.fetched = .{};
            var mr: pb.Reader = .init(m);
            while (mr.next() catch null) |fld| f.fetched.add(fld.bytes() catch "");
            f.mu.unlock(testing.io);
            var w: pb.Writer = .init(a);
            w.bytes(1, "client-token") catch return;
            w.uint(2, 300) catch return;
            r.send(w.bytesWritten()) catch return;
            return r.finish(a, .ok, "") catch return;
        }
        if (std.mem.eql(u8, path, "/moby.filesync.v1.Auth/Credentials")) {
            _ = cli.files.credentials_asked.fetchAdd(1, .acq_rel);
            _ = h2.readMessage(st, a, 1 << 20) catch return;
            var w: pb.Writer = .init(a);
            w.bytes(1, "ci-user") catch return;
            w.bytes(2, "ci-password") catch return;
            r.send(w.bytesWritten()) catch return;
            // The test's runner fails on what it does not get.
            return r.finish(a, .ok, "") catch return;
        }
        if (std.mem.eql(u8, path, "/moby.buildkit.secrets.v1.Secrets/GetSecret")) {
            // buildx's: the value by its id, or NotFound.
            _ = cli.files.secrets_asked.fetchAdd(1, .acq_rel);
            const m = (h2.readMessage(st, a, 1 << 20) catch return) orelse return;
            var mr: pb.Reader = .init(m);
            var id: []const u8 = "";
            while (mr.next() catch return) |fld| if (fld.num == 1) {
                id = fld.bytes() catch return;
            };
            const have = cli.files.secret orelse return r.finish(a, .not_found, "not found") catch return;
            if (!std.mem.eql(u8, have[0], id)) return r.finish(a, .not_found, "not found") catch return;
            var w: pb.Writer = .init(a);
            w.bytes(1, have[1]) catch return;
            r.send(w.bytesWritten()) catch return;
            return r.finish(a, .ok, "") catch return;
        }
        if (std.mem.eql(u8, path, "/moby.filesync.v1.FileSend/DiffCopy")) {
            // buildx's: the bytes, written where they go (here, kept), then the end.
            const f = cli.files;
            f.mu.lockUncancelable(testing.io);
            f.received_digest.appendSlice(testing.allocator, h2.field(headers, "exporter-md-containerimage.digest") orelse "") catch return;
            f.mu.unlock(testing.io);
            while (h2.readMessage(st, a, h2.max_message) catch return) |m| {
                var mr: pb.Reader = .init(m);
                while (mr.next() catch return) |fld| if (fld.num == 1) {
                    f.mu.lockUncancelable(testing.io);
                    defer f.mu.unlock(testing.io);
                    f.received.appendSlice(testing.allocator, fld.bytes() catch return) catch return;
                };
            }
            return r.finish(a, .ok, "") catch return;
        }
        if (!std.mem.eql(u8, path, "/moby.filesync.v1.FileSync/DiffCopy")) return r.finish(a, .unimplemented, "no") catch return;
        cli.sendDir(a, st, &r, headers) catch |e| std.debug.print("the fake CLI's DiffCopy: {t}\n", .{e});
    }

    /// fsutil's sender: the stats, the empty one, each file asked for, FIN for FIN.
    fn sendDir(cli: *FakeCli, a: Allocator, st: *h2.Stream, r: *h2.Reply, headers: []const h2.Header) !void {
        const dir = h2.field(headers, "dir-name") orelse "";
        var follow: std.ArrayList([]const u8) = .empty;
        var excludes: std.ArrayList([]const u8) = .empty;
        for (headers) |hd| {
            if (std.mem.eql(u8, hd.name, "followpaths")) try follow.append(a, hd.value);
            if (std.mem.eql(u8, hd.name, "exclude-patterns")) try excludes.append(a, hd.value);
        }
        const Entry = struct { path: []const u8, body: ?[]const u8 };
        var entries: std.ArrayList(Entry) = .empty;
        if (std.mem.eql(u8, dir, "dockerfile")) {
            try entries.append(a, .{ .path = "Dockerfile", .body = cli.files.dockerfile });
        } else for (cli.files.context) |e| try entries.append(a, .{ .path = e.path, .body = e.body });
        if (std.mem.eql(u8, dir, "context") and follow.items.len == 0) {
            cli.files.mu.lockUncancelable(testing.io);
            defer cli.files.mu.unlock(testing.io);
            for (excludes.items) |x| try cli.files.excludes.append(testing.allocator, try testing.allocator.dupe(u8, x));
        }
        var sent: std.ArrayList(Entry) = .empty;
        for (entries.items) |e| {
            if (follow.items.len > 0) {
                const top = e.path[0 .. std.mem.indexOfScalar(u8, e.path, '/') orelse e.path.len];
                const followed = for (follow.items) |f| (if (std.mem.eql(u8, f, top)) break true) else false;
                if (!followed) continue;
            }
            const excluded = for (excludes.items) |x| (if (std.mem.eql(u8, x, e.path)) break true) else false;
            if (excluded) continue;
            var stat: pb.Writer = .init(a);
            try stat.bytes(1, e.path);
            try stat.uint(2, if (e.body == null) go_mode.dir | 0o755 else 0o644);
            try stat.uint(5, if (e.body) |b| b.len else 0);
            var p: pb.Writer = .init(a);
            try p.bytesAlways(2, stat.bytesWritten());
            try r.send(p.bytesWritten());
            try sent.append(a, e);
        }
        try r.send("");
        while (try h2.readMessage(st, a, h2.max_message)) |m| {
            const got = try Received.parse(m);
            if (got.kind == Packet.fin) {
                var fin: pb.Writer = .init(a);
                try fin.uint(1, Packet.fin);
                try r.send(fin.bytesWritten());
                continue;
            }
            if (got.kind != Packet.req) return error.TestUnexpectedResult;
            const at = std.math.cast(usize, got.id) orelse return error.TestUnexpectedResult;
            if (at >= sent.items.len) return error.TestUnexpectedResult;
            const body = sent.items[at].body orelse return error.TestUnexpectedResult;
            var d: pb.Writer = .init(a);
            try d.uint(1, Packet.data);
            try d.uint(3, got.id);
            try d.bytes(4, body);
            try r.send(d.bytesWritten());
            var end: pb.Writer = .init(a);
            try end.uint(1, Packet.data);
            try end.uint(3, got.id);
            try r.send(end.bytesWritten());
        }
        try r.finish(a, .ok, "");
    }
};

test "buildkit: a context's files pass through one buffer, however many there are" {
    const body: [128 << 10]u8 = @splat('x');
    const count = 32;
    var context: [count]@typeInfo(@FieldType(FakeCli.Files, "context")).pointer.child = undefined;
    var names: [count][2]u8 = undefined;
    for (&context, &names, 0..) |*f, *n, i| {
        n.* = .{ 'f', 'A' + std.math.lossyCast(u8, i) };
        f.* = .{ .path = n, .body = &body };
    }
    var files: FakeCli.Files = .{ .dockerfile = "", .context = &context };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    var pair: [2]i32 = undefined;
    const made = linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair);
    try testing.expectEqual(.SUCCESS, linux.errno(made));
    cli.session_fd = pair[0];
    cli.grpc_fd = pair[1];
    // The runner's end is the client here: `grpc` is the connection it asks for files on.
    cli.session_end = .{ .fd = pair[0] };
    cli.session = .init(testing.allocator, testing.io, .server, cli.session_end.sink());
    cli.made[1] = true;
    cli.session.on_stream = &cli.on_session;
    cli.grpc_end = .{ .fd = pair[1] };
    cli.grpc = .init(testing.allocator, testing.io, .client, cli.grpc_end.sink());
    cli.made[0] = true;
    try cli.session.start();
    try cli.grpc.start();
    try cli.spawnConn(1);
    try cli.spawnConn(0);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var sum: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&.{});
    var tar: TarWriter = .{ .a = a, .w = &sum.writer };
    var sess: Session = .{ .uuid = "s", .methods = &.{}, .conn = &cli.grpc };
    var why: []const u8 = "";
    const copied = diffCopy(a, &sess, "context", &.{}, &.{}, .{ .tar = &tar }, .{}, &why) catch |e| {
        std.debug.print("diffCopy: {s}\n", .{why});
        return e;
    };
    try testing.expectEqual(@as(u64, count * body.len), copied.bytes);
    try testing.expect(arena.queryCapacity() < 8 * body.len);
    // Every entry whole, under its own name: the stats outlive the buffer they came in.
    var want: std.Io.Writer.Hashing(std.crypto.hash.sha2.Sha256) = .init(&.{});
    var wanted: TarWriter = .{ .a = a, .w = &want.writer };
    for (names) |n| {
        try wanted.entry(.{ .path = &n, .mode = 0o644, .size = body.len });
        try wanted.w.writeAll(&body);
        try wanted.pad(body.len);
    }
    try testing.expectEqual(want.hasher.finalResult(), sum.hasher.finalResult());
}

/// What the build was asked, and the image it makes: built on `alpine:3.22` (pulled as
/// `sha256:ccc...`), with its labels.
const FakeBuilder = struct {
    mu: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    calls: u32 = 0,
    dockerfile_text: []const u8 = "",
    hello: []const u8 = "",
    skipped: bool = false,
    args: []const docker_api.BuildRequest.Arg = &.{},
    /// The last build was asked for its plan (a mode=max provenance's).
    plan_asked: bool = false,
    /// The last build was asked with `--no-cache`.
    no_cache: bool = false,
    /// A registry the build pulls from, asking `req.auth` as a pull does: its credentials (twice,
    /// as two `FROM`s of one registry would), then a token for a `Bearer` challenge. What it got,
    /// in `pulled`: the user and the token, or `-` for none.
    pull_from: []const u8 = "",
    pulled: []const u8 = "",
    /// The secrets its RUNs mount, asked of the request's `secrets` as a RUN would ask, and
    /// what came: a value, or null for none.
    secret_ids: []const []const u8 = &.{},
    secrets_got: std.ArrayList(?[]const u8) = .empty,

    fn builder(fb: *FakeBuilder) docker_api.Builder {
        return .{ .ptr = fb, .buildFn = build };
    }

    fn build(ptr: *anyopaque, a: Allocator, req: docker_api.BuildRequest, progress: docker_api.Progress) anyerror!docker_api.Built {
        const fb: *FakeBuilder = @ptrCast(@alignCast(ptr));
        fb.mu.lockUncancelable(testing.io);
        defer fb.mu.unlock(testing.io);
        const fa = fb.arena.allocator();
        fb.calls += 1;
        fb.dockerfile_text = try fa.dupe(u8, req.dockerfile_text orelse "");
        const ctx = try std.Io.Dir.cwd().openDir(testing.io, req.context, .{});
        defer ctx.close(testing.io);
        fb.hello = try ctx.readFileAlloc(testing.io, "app/hello.txt", fa, .limited(100));
        fb.skipped = if (ctx.access(testing.io, "skip.txt", .{})) false else |_| true;
        const args = try fa.alloc(docker_api.BuildRequest.Arg, req.args.len);
        for (req.args, args) |x, *y| y.* = .{ .name = try fa.dupe(u8, x.name), .value = try fa.dupe(u8, x.value) };
        fb.args = args;
        progress.say("RUN echo hi\n");
        progress.say("hi\n");
        const labels = try a.alloc(images.Label, req.labels.len);
        for (req.labels, labels) |x, *y| y.* = .{ .name = x.name, .value = x.value };
        fb.plan_asked = req.plan != null;
        fb.no_cache = req.no_cache;
        if (fb.pull_from.len > 0) if (req.auth) |au| {
            _ = try au.credentialsFn(au, a, fb.pull_from);
            const creds = try au.credentialsFn(au, a, fb.pull_from);
            var why: []const u8 = "";
            const token = try au.tokens.fetchFn(&au.tokens, a, .{
                .host = fb.pull_from,
                .realm = "https://auth.example.com/token",
                .service = "registry.example.com",
                .scopes = &.{"repository:team/base:pull"},
            }, &why);
            fb.pulled = try std.fmt.allocPrint(fa, "{s} {s}", .{ if (creds) |c| c.username else "-", token orelse "-" });
        };
        for (fb.secret_ids) |id| {
            const from = req.secrets orelse return .{ .failed = "no secrets" };
            const got = try from.getFn(from, a, id);
            try fb.secrets_got.append(fa, if (got) |v| try fa.dupe(u8, v) else null);
        }
        if (req.secret_uses) |dest| {
            const uses = try a.alloc(dockerfile.SecretUse, fb.secret_ids.len);
            for (fb.secret_ids, uses, 0..) |id, *u, i| u.* = .{ .id = id, .optional = i > 0 };
            dest.* = uses;
        }
        // The plan of `FROM alpine:3.22`, `COPY app /app`, in the request's allocator.
        if (req.plan) |dest| dest.* = try a.dupe(docker_api.BuildStage, &.{.{
            .index = 0,
            .name = "",
            .base = .{ .image = "alpine:3.22" },
            .steps = &.{.{ .line = 2, .key = "k1", .op = .{ .copy = .{
                .from = .context,
                .sources = &.{.{ .path = "app" }},
                .dest = "/app",
                .chown = "",
                .chmod = null,
                .unpack = false,
            } } }},
        }});
        return .{ .image = .{
            .id = "sha256:" ++ @as([64]u8, @splat('b')),
            .created_ms = 1_765_000_000_000,
            .config = .{ .cmd = &.{"/app"}, .labels = labels },
            .lowers = &.{"/layers/k1"},
            .materials = &.{.{ .ref = "alpine:3.22", .digest = "sha256:" ++ @as([64]u8, @splat('c')) }},
        } };
    }
};

const FakeRunner = struct {
    mu: std.Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    target: []const u8 = "",
    user: []const u8 = "",
    had_provenance: bool = false,
    provenance: []const u8 = "",

    fn runner(fr: *FakeRunner) docker_api.Runner {
        return .{ .ptr = fr, .pullFn = pull, .startFn = start, .pushFn = push, .loginFn = login, .layoutFn = layout };
    }

    fn login(_: *anyopaque, _: Allocator, _: docker_api.LoginRequest) anyerror!docker_api.Login {
        return error.NotHere;
    }

    fn layout(_: *anyopaque, a: Allocator, req: docker_api.LayoutRequest) anyerror!docker_api.Laid {
        return .{ .laid = try docker_api.fakeLayout(a, req) };
    }

    fn pull(_: *anyopaque, _: Allocator, _: []const u8, _: ?docker_api.Auth, _: docker_api.Progress) anyerror!docker_api.Built {
        return .{ .failed = "no pulls here" };
    }

    fn start(_: *anyopaque, _: Allocator, _: *@import("docker_containers.zig").Table, _: *@import("docker_containers.zig").Container) anyerror!?[]const u8 {
        return "no starts here";
    }

    fn push(ptr: *anyopaque, _: Allocator, req: docker_api.PushRequest) anyerror!docker_api.Pushed {
        const fr: *FakeRunner = @ptrCast(@alignCast(ptr));
        fr.mu.lockUncancelable(testing.io);
        defer fr.mu.unlock(testing.io);
        const fa = fr.arena.allocator();
        fr.target = try fa.dupe(u8, req.target);
        fr.user = if (req.creds) |c| try fa.dupe(u8, c.username) else "";
        fr.had_provenance = req.image.provenance != null;
        fr.provenance = try fa.dupe(u8, req.image.provenance orelse "");
        return .{ .pushed = .{ .digest = "sha256:" ++ @as([64]u8, @splat('d')), .size = 600 } };
    }
};

fn testServer(fb: *FakeBuilder, fr: *FakeRunner, tmp: *std.testing.TmpDir) !*Server {
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/docker.sock", .{dir});
    defer testing.allocator.free(path);
    return Server.start(testing.allocator, testing.io, path, .{
        .job = "0123456789abcdef",
        .version = "v9.9.9-test",
        .scratch = dir,
        .builder = fb.builder(),
        .runner = fr.runner(),
    });
}

/// `Control/Solve`'s request: `ref`, the session, the frontend's attributes, a `moby` exporter.
fn solveRequest(a: Allocator, ref: []const u8, attrs: []const [2][]const u8, exporter: []const [2][]const u8, extra: []const u8) ![]const u8 {
    var w: pb.Writer = .init(a);
    try w.bytes(1, ref);
    try w.bytes(5, "sess-1");
    for (attrs) |kv| try w.mapEntry(7, kv[0], kv[1]);
    var e: pb.Writer = .init(a);
    // `@type` names another exporter than `moby`.
    const kind = if (exporter.len > 0 and std.mem.eql(u8, exporter[0][0], "@type")) exporter[0][1] else "moby";
    try e.bytes(1, kind);
    for (exporter) |kv| if (!std.mem.eql(u8, kv[0], "@type")) try e.mapEntry(2, kv[0], kv[1]);
    try w.bytesAlways(13, e.bytesWritten());
    try w.out.appendSlice(a, extra);
    return w.bytesWritten();
}

fn mapGet(a: Allocator, msg: []const u8, num: u29, key: []const u8) !?[]const u8 {
    _ = a;
    var r: pb.Reader = .init(msg);
    while (try r.next()) |f| if (f.num == num) {
        const e = try pb.mapEntry(try f.bytes());
        if (std.mem.eql(u8, e.key, key)) return e.value;
    };
    return null;
}

/// A build as buildx's docker driver runs one, through the gateway: Status, Solve, Ping, the
/// gateway's Solve and Return, then the history and the content of its provenance.
fn runBuild(s: *Server, cli: *FakeCli, a: Allocator, ref: []const u8, attrs: []const [2][]const u8, exporter: []const [2][]const u8) !Ran {
    return runBuildWith(s, cli, a, ref, attrs, exporter, "");
}

/// Waits until the server serves the `Control/Status` of `ref`: only such a call is one the Solve's
/// answer waits for (`Said.finish`). One whose thread has not run yet ends at once when it does.
fn statusCounted(s: *Server, ref: []const u8) !void {
    const h = &s.buildkit;
    const until = nowMs() + 60_000;
    while (nowMs() < until) : (try s.io.sleep(.fromMilliseconds(1), .awake)) {
        h.lock(s.io);
        defer h.unlock(s.io);
        for (h.builds.items) |b| if (std.mem.eql(u8, b.ref, ref) and b.status_calls > 0) return;
    }
    return error.StatusNeverServed;
}

const Ran = struct { solved: FakeCli.Answer, status: []const []const u8 };

/// `runBuild`, with `extra` (fields of its own) in the Solve.
fn runBuildWith(s: *Server, cli: *FakeCli, a: Allocator, ref: []const u8, attrs: []const [2][]const u8, exporter: []const [2][]const u8, extra: []const u8) !Ran {
    const id: []const h2.Header = &.{.{ .name = "buildkit-controlapi-buildid", .value = ref }};
    var status_req: pb.Writer = .init(a);
    try status_req.bytes(1, ref);
    const status_st = try h2.call(&cli.grpc, control ++ "Status", &.{});
    defer status_st.release();
    try h2.writeMessage(status_st, status_req.bytesWritten(), true);
    try statusCounted(s, ref);
    const solve_st = try h2.call(&cli.grpc, control ++ "Solve", &.{});
    defer solve_st.release();
    try h2.writeMessage(solve_st, try solveRequest(a, ref, attrs, exporter, extra), true);

    const pong = try cli.call(a, bridge ++ "Ping", id, "");
    try testing.expectEqual(h2.Status.ok, pong.status);
    var g: pb.Writer = .init(a);
    try g.bytes(2, "dockerfile.v0");
    for (attrs) |kv| try g.mapEntry(3, kv[0], kv[1]);
    try g.boolean(5, true);
    try g.boolean(6, true);
    const solved = try cli.call(a, bridge ++ "Solve", id, g.bytesWritten());
    var ret: pb.Writer = .init(a);
    if (solved.status == .ok) {
        // The result's reference, returned as it came.
        var rr: pb.Reader = .init(solved.messages[0]);
        const result = (try rr.next()).?;
        try ret.bytesAlways(1, try result.bytes());
    } else {
        var e: pb.Writer = .init(a);
        try e.int(1, 2);
        try e.bytes(2, solved.message);
        try ret.bytesAlways(2, e.bytesWritten());
    }
    const returned = try cli.call(a, bridge ++ "Return", id, ret.bytesWritten());
    try testing.expectEqual(h2.Status.ok, returned.status);

    var msgs: std.ArrayList([]const u8) = .empty;
    while (try h2.readMessage(solve_st, a, h2.max_message)) |m| try msgs.append(a, m);
    const e = try h2.ended(solve_st, a);
    // The status, counted before the Solve was sent, had ended when it answered: the connection's
    // frames come in order, and buildx cancels a status still going 3 s after the answer (#889).
    {
        const conn = status_st.conn;
        conn.mu.lockUncancelable(conn.io);
        defer conn.mu.unlock(conn.io);
        try testing.expect(status_st.remote_ended);
    }
    var status: std.ArrayList([]const u8) = .empty;
    while (try h2.readMessage(status_st, a, h2.max_message)) |m| try status.append(a, m);
    return .{ .solved = .{ .messages = msgs.items, .status = e.status, .message = e.message }, .status = status.items };
}

test "buildkit: buildx's build through the gateway: the session's files, the image with its labels, its status, its provenance read back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{
            .{ .path = ".dockerignore", .body = "# not this\nskip.txt\n" },
            .{ .path = "app", .body = null },
            .{ .path = "app/hello.txt", .body = "hello from the session" },
            .{ .path = "skip.txt", .body = "left out" },
        },
    };
    defer {
        for (files.excludes.items) |x| testing.allocator.free(x);
        files.excludes.deinit(testing.allocator);
    }
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{ "/moby.filesync.v1.FileSync/DiffCopy", "/moby.filesync.v1.Auth/Credentials", "/moby.filesync.v1.Secrets/GetSecret" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The worker buildx sizes its features by: containerd-like (a snapshotter), this platform.
    const workers = try cli.call(a, control ++ "ListWorkers", &.{}, "");
    try testing.expectEqual(h2.Status.ok, workers.status);
    try testing.expect(std.mem.indexOf(u8, workers.messages[0], "org.mobyproject.buildkit.worker.snapshotter") != null);

    const attrs = [_][2][]const u8{
        .{ "filename", "Dockerfile" },
        .{ "build-arg:WHO", "me" },
        .{ "label:org.example.from", "label-flag" },
        .{ "image-resolve-mode", "local" },
        .{ "attest:provenance", "mode=min,inline-only=true,builder-id=https://example.com/run/1" },
    };
    // buildx 0.36 and later ask for the image's digest over its config's, for that label, and
    // Compose 2.38 says `load=true,push=false` of every image it builds.
    const built = try runBuild(s, &cli, a, "ref-load", &attrs, &.{ .{ "name", "app:v1" }, .{ "prefer-image-digest", "true" }, .{ "load", "true" }, .{ "push", "false" } });
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    // A status asked for once the Solve has answered (the client's call slower than the build)
    // is what the build said, and ends (#889).
    var late_req: pb.Writer = .init(a);
    try late_req.bytes(1, "ref-load");
    const late = try cli.call(a, control ++ "Status", &.{}, late_req.bytesWritten());
    try testing.expectEqual(h2.Status.ok, late.status);
    try testing.expectEqual(built.status.len, late.messages.len);
    // The context came through the session, its .dockerignore applied by the client.
    try testing.expectEqualStrings("FROM alpine:3.22\nCOPY app /app\n", fb.dockerfile_text);
    try testing.expectEqualStrings("hello from the session", fb.hello);
    try testing.expect(fb.skipped);
    try testing.expectEqual(@as(usize, 1), files.excludes.items.len);
    try testing.expectEqualStrings("skip.txt", files.excludes.items[0]);
    try testing.expectEqualStrings("WHO", fb.args[0].name);
    // A mode=min provenance says nothing of the builder's plan: it is not asked for.
    try testing.expect(!fb.plan_asked);

    // The exporter's answer names the image the job's index has, with its label.
    const response = built.solved.messages[0];
    const digest = (try mapGet(a, response, 1, "containerimage.digest")).?;
    try testing.expectEqualStrings("app:v1", (try mapGet(a, response, 1, "image.name")).?);
    const named = try s.images.inspect(a, "app:v1");
    try testing.expectEqualStrings(digest, named.image.id);
    try testing.expectEqualStrings("label-flag", named.image.config.labels[0].value);
    try testing.expect(named.image.provenance != null);

    // Its status: each phase and the RUN as vertexes, the RUN's output as its log.
    var all: std.ArrayList(u8) = .empty;
    for (built.status) |m| try all.appendSlice(a, m);
    for ([_][]const u8{ "[internal] load build definition from Dockerfile", "[internal] load build context", "[zig-runner] RUN echo hi", "exporting to image", "hi\n" }) |want|
        try testing.expect(std.mem.indexOf(u8, all.items, want) != null);

    // The provenance, as buildx's --metadata-file reads it: the history's record, then the blob.
    var hist: pb.Writer = .init(a);
    try hist.bytes(2, "ref-load");
    try hist.boolean(3, true);
    const events = try cli.call(a, control ++ "ListenBuildHistory", &.{}, hist.bytesWritten());
    try testing.expectEqual(h2.Status.ok, events.status);
    try testing.expectEqual(@as(usize, 1), events.messages.len);
    const at = std.mem.indexOf(u8, events.messages[0], "sha256:").?;
    var pd: [71]u8 = undefined;
    // The predicate's digest is the second one in the record (after the image's).
    const second = std.mem.indexOfPos(u8, events.messages[0], at + 1, "sha256:").?;
    @memcpy(&pd, events.messages[0][second..][0..71]);
    var read: pb.Writer = .init(a);
    try read.bytes(1, &pd);
    const blob = try cli.call(a, "/containerd.services.content.v1.Content/Read", &.{}, read.bytesWritten());
    try testing.expectEqual(h2.Status.ok, blob.status);
    var br: pb.Reader = .init(blob.messages[0]);
    var predicate: []const u8 = "";
    while (try br.next()) |f| if (f.num == 2) {
        predicate = try f.bytes();
    };
    // From an offset, a size of 2^64-1 reads to the end; an offset of 2^64-1 is refused. The
    // client's numbers are not trusted to add up.
    var tail: pb.Writer = .init(a);
    try tail.bytes(1, &pd);
    try tail.uint(2, 1);
    try tail.uint(3, std.math.maxInt(u64));
    const rest = try cli.call(a, "/containerd.services.content.v1.Content/Read", &.{}, tail.bytesWritten());
    try testing.expectEqual(h2.Status.ok, rest.status);
    var rr: pb.Reader = .init(rest.messages[0]);
    var rest_bytes: []const u8 = "";
    while (try rr.next()) |f| if (f.num == 2) {
        rest_bytes = try f.bytes();
    };
    try testing.expectEqualStrings(predicate[1..], rest_bytes);
    var past: pb.Writer = .init(a);
    try past.bytes(1, &pd);
    try past.uint(2, std.math.maxInt(u64));
    const past_end = try cli.call(a, "/containerd.services.content.v1.Content/Read", &.{}, past.bytesWritten());
    try testing.expectEqual(h2.Status.invalid_argument, past_end.status);
    const P = struct {
        builder: struct { id: []const u8 },
        buildType: []const u8,
        materials: []const struct { uri: []const u8, digest: struct { sha256: []const u8 } },
        invocation: struct {
            configSource: struct { entryPoint: []const u8 },
            parameters: struct { frontend: []const u8, args: std.json.ArrayHashMap([]const u8) },
            environment: struct { platform: []const u8 },
        },
    };
    const p = try std.json.parseFromSliceLeaky(P, a, predicate, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("https://example.com/run/1", p.builder.id);
    try testing.expectEqualStrings("https://mobyproject.org/buildkit@v1", p.buildType);
    try testing.expectEqualStrings("pkg:docker/alpine@3.22?platform=linux%2F" ++ comptime archName(), p.materials[0].uri);
    try testing.expectEqualStrings(&@as([64]u8, @splat('c')), p.materials[0].digest.sha256);
    try testing.expectEqualStrings("Dockerfile", p.invocation.configSource.entryPoint);
    try testing.expectEqualStrings("me", p.invocation.parameters.args.map.get("build-arg:WHO").?);
    try testing.expectEqualStrings("label-flag", p.invocation.parameters.args.map.get("label:org.example.from").?);
    // What the session could serve but the build never asked: no secret is read, none is written.
    try testing.expect(std.mem.indexOf(u8, predicate, "secret") == null);

    // A push: the image pushed with its provenance, as the CLI's credentials allow; buildx 0.31
    // and later ask that it not be unpacked.
    const pushed = try runBuild(s, &cli, a, "ref-push", &attrs, &.{ .{ "name", "registry.example.com/team/app:v2" }, .{ "push", "true" }, .{ "unpack", "false" }, .{ "prefer-image-digest", "true" } });
    try testing.expectEqual(h2.Status.ok, pushed.solved.status);
    try testing.expectEqualStrings("sha256:" ++ @as([64]u8, @splat('d')), (try mapGet(a, pushed.solved.messages[0], 1, "containerimage.digest")).?);
    try testing.expectEqualStrings("registry.example.com/team/app:v2", fr.target);
    try testing.expectEqualStrings("ci-user", fr.user);
    try testing.expect(fr.had_provenance);
    try testing.expectEqual(@as(u32, 1), files.credentials_asked.load(.acquire));
    try testing.expect(std.mem.indexOf(u8, fr.provenance, runner_metadata) == null);

    // build-push-action's on a public repository, mode=max: the push's provenance has the
    // Dockerfile the session sent and the builder's plan, and no LLB.
    var max_attrs = attrs;
    max_attrs[4] = .{ "attest:provenance", "mode=max,builder-id=https://example.com/run/1" };
    const maxed = try runBuild(s, &cli, a, "ref-max", &max_attrs, &.{ .{ "name", "registry.example.com/team/app:v3" }, .{ "push", "true" } });
    try testing.expectEqual(h2.Status.ok, maxed.solved.status);
    try testing.expect(fb.plan_asked);
    try testing.expectEqualStrings("registry.example.com/team/app:v3", fr.target);
    const M = struct {
        builder: struct { id: []const u8 },
        buildConfig: ?std.json.Value = null,
        metadata: std.json.ArrayHashMap(std.json.Value),
    };
    const m = try std.json.parseFromSliceLeaky(M, a, fr.provenance, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("https://example.com/run/1", m.builder.id);
    try testing.expect(m.buildConfig == null);
    const moby = m.metadata.map.get("https://mobyproject.org/buildkit@v1#metadata").?;
    const dockerfile_info = moby.object.get("source").?.object.get("infos").?.array.items[0];
    const enc = std.base64.standard.Encoder;
    var data: [64]u8 = undefined;
    try testing.expectEqualStrings(enc.encode(&data, "FROM alpine:3.22\nCOPY app /app\n"), dockerfile_info.object.get("data").?.string);
    const stages = m.metadata.map.get(runner_metadata).?.object.get("stages").?.array.items;
    const step = stages[0].object.get("steps").?.array.items[0];
    try testing.expectEqual(@as(i64, 2), step.object.get("line").?.integer);
    try testing.expectEqualStrings("/app", step.object.get("copy").?.object.get("dest").?.string);

    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: a build's pulls have the client's docker login through its session, asked as BuildKit asks: Credentials for the registry, then a token the client fetched" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{ .pull_from = "registry.example.com" };
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM registry.example.com/team/base:1\nCOPY app /app\n",
        .context = &.{ .{ .path = "app", .body = null }, .{ .path = "app/hello.txt", .body = "hi" } },
    };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{
        "/moby.filesync.v1.FileSync/DiffCopy",         "/moby.filesync.v1.Auth/Credentials",
        "/moby.filesync.v1.Auth/GetTokenAuthority",    "/moby.filesync.v1.Auth/FetchToken",
        "/moby.filesync.v1.Auth/VerifyTokenAuthority",
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // buildx's default: the client has a key for the registry, and fetches the token itself with
    // its login; the runner has the token. The host is asked once a build, whatever asks again.
    const built = try runBuild(s, &cli, a, "ref-auth", &.{.{ "filename", "Dockerfile" }}, &.{.{ "name", "app:v1" }});
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    try testing.expectEqualStrings("ci-user client-token", fb.pulled);
    try testing.expectEqualStrings("Credentials GetTokenAuthority FetchToken ", files.auth_calls.text());
    try testing.expectEqualStrings("buildkit-client registry.example.com https://auth.example.com/token " ++
        "registry.example.com repository:team/base:pull ", files.fetched.text());
    // Neither the password nor the token is in what the build said.
    for (built.status) |m| for ([_][]const u8{ "ci-password", "client-token" }) |secret|
        try testing.expect(std.mem.indexOf(u8, m, secret) == null);

    // A client that fetches no tokens (BUILDKIT_NO_CLIENT_TOKEN): no token from it, and the pull
    // asks the token service with the credentials, as BuildKit then does.
    files.authority = false;
    files.auth_calls = .{};
    const again = try runBuild(s, &cli, a, "ref-auth-2", &.{.{ "filename", "Dockerfile" }}, &.{.{ "name", "app:v2" }});
    try testing.expectEqual(h2.Status.ok, again.solved.status);
    try testing.expectEqualStrings("ci-user -", fb.pulled);
    try testing.expectEqualStrings("Credentials GetTokenAuthority ", files.auth_calls.text());

    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: a RUN's secret comes from the session by its id when the build asks; a max provenance names it, never its value, a min one not at all" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{ .secret_ids = &.{ "tok", "gone" } };
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    const value = "zr-secret-value-9c1e";
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nRUN --mount=type=secret,id=tok,required --mount=type=secret,id=gone true\n",
        .context = &.{
            .{ .path = "app", .body = null },
            .{ .path = "app/hello.txt", .body = "hello" },
        },
        .secret = .{ "tok", value },
    };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{ "/moby.filesync.v1.FileSync/DiffCopy", "/moby.buildkit.secrets.v1.Secrets/GetSecret" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var attrs = [_][2][]const u8{
        .{ "filename", "Dockerfile" },
        .{ "attest:provenance", "mode=max,builder-id=https://example.com/run/1" },
    };
    const built = try runBuild(s, &cli, a, "ref-secret-max", &attrs, &.{.{ "name", "sec:max" }});
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    // Each asked of the session as a RUN asks: the one it has by its value, the other none.
    try testing.expectEqual(@as(u32, 2), files.secrets_asked.load(.acquire));
    try testing.expectEqualStrings(value, fb.secrets_got.items[0].?);
    try testing.expect(fb.secrets_got.items[1] == null);
    // The predicate lists them as Docker 29.1.3's does in mode=max (captured from a push:
    // `[{"id": "f"}, {"id": "gone", "optional": true}, {"id": "tok"}]`), by id, required ones with
    // no `optional`; never the value, nor does the build's status say it.
    const max = (try s.images.inspect(a, "sec:max")).image.provenance.?;
    const P = struct { invocation: struct { parameters: struct {
        secrets: []const struct { id: []const u8, optional: ?bool = null },
    } } };
    const p = try std.json.parseFromSliceLeaky(P, a, max, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 2), p.invocation.parameters.secrets.len);
    try testing.expectEqualStrings("tok", p.invocation.parameters.secrets[0].id);
    try testing.expect(p.invocation.parameters.secrets[0].optional == null);
    try testing.expectEqualStrings("gone", p.invocation.parameters.secrets[1].id);
    try testing.expectEqual(true, p.invocation.parameters.secrets[1].optional.?);
    try testing.expect(std.mem.indexOf(u8, max, value) == null);
    for (built.status) |m| try testing.expect(std.mem.indexOf(u8, m, value) == null);

    // mode=min: none, as Docker 29.1.3 pushes it.
    attrs[1] = .{ "attest:provenance", "mode=min" };
    const min_built = try runBuild(s, &cli, a, "ref-secret-min", &attrs, &.{.{ "name", "sec:min" }});
    try testing.expectEqual(h2.Status.ok, min_built.solved.status);
    const min = (try s.images.inspect(a, "sec:min")).image.provenance.?;
    try testing.expect(std.mem.indexOf(u8, min, "secrets") == null);
    try testing.expect(std.mem.indexOf(u8, min, value) == null);

    cli.stop();
    _ = s.stop();
    stopped = true;
}

/// A Solve's field 8 (`CacheOptions`) with these exports and imports, each a type then its
/// attributes' keys and values.
fn cacheOptions(a: Allocator, exports: []const []const []const u8, imports: []const []const []const u8) ![]const u8 {
    var opts: pb.Writer = .init(a);
    for ([_][]const []const []const u8{ exports, imports }, [_]u29{ 4, 5 }) |list, num| for (list) |e| {
        var w: pb.Writer = .init(a);
        try w.bytes(1, e[0]);
        var i: usize = 1;
        while (i + 1 < e.len) : (i += 2) try w.mapEntry(2, e[i], e[i + 1]);
        try opts.bytesAlways(num, w.bytesWritten());
    };
    var out: pb.Writer = .init(a);
    try out.bytesAlways(8, opts.bytesWritten());
    return out.bytesWritten();
}

test "buildkit: a gha cache (--cache-from, --cache-to type=gha) is the layer store's: said in the status, nothing fetched or sent, its token nowhere" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{
            .{ .path = "app", .body = null },
            .{ .path = "app/hello.txt", .body = "hello" },
        },
    };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{"/moby.filesync.v1.FileSync/DiffCopy"});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // buildx sends a gha or s3 cache only to a server that says it has them.
    const pong = try cli.call(a, bridge ++ "Ping", &.{}, "");
    try testing.expectEqual(h2.Status.ok, pong.status);
    for ([_][]const u8{ "cache.gha", "cache.s3" }) |cap| try testing.expect(std.mem.indexOf(u8, pong.messages[0], cap) != null);

    // As buildx 0.30.1 and 0.39.1 sent them (captured): the token and the service's address in each
    // entry, the imports again as the frontend's cache-imports.
    const token = "zr-gha-runtime-token-5d2b";
    const imports_json = "[{\"Type\":\"gha\",\"Attrs\":{\"scope\":\"s1\",\"token\":\"" ++ token ++
        "\",\"url\":\"https://results.example/\",\"url_v2\":\"https://results.example/\"}}]";
    const attrs = [_][2][]const u8{
        .{ "filename", "Dockerfile" },
        .{ "cache-imports", imports_json },
        .{ "attest:provenance", "mode=max,builder-id=https://example.com/run/1" },
    };
    const extra = try cacheOptions(a, &.{&.{
        "gha",          "mode", "max",   "scope", "s1", "url", "https://results.example/", "url_v2", "https://results.example/",
        "ignore-error", "true", "token", token,
    }}, &.{&.{ "gha", "scope", "s1", "token", token, "url", "https://results.example/", "url_v2", "https://results.example/" }});
    const built = try runBuildWith(s, &cli, a, "ref-gha", &attrs, &.{.{ "name", "app:gha" }}, extra);
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    try testing.expectEqual(@as(u32, 1), fb.calls);

    // Said: the import before the build's steps, the export with the image's.
    var all: std.ArrayList(u8) = .empty;
    for (built.status) |m| try all.appendSlice(a, m);
    const imported = std.mem.indexOf(u8, all.items, "importing cache from the runner's layer store (type=gha)").?;
    const ran = std.mem.indexOf(u8, all.items, "[zig-runner] RUN echo hi").?;
    try testing.expect(imported < ran);
    try testing.expect(std.mem.indexOf(u8, all.items, "exporting cache to the runner's layer store (type=gha)") != null);
    try testing.expect(std.mem.indexOf(u8, all.items, "nothing is sent to GitHub's cache service") != null);
    // The token reached nothing: not the status, the image's provenance (whose parameters are
    // the build's arguments, never cache-imports, as BuildKit's), the image's config.
    try testing.expect(std.mem.indexOf(u8, all.items, token) == null);
    const img = (try s.images.inspect(a, "app:gha")).image;
    try testing.expect(std.mem.indexOf(u8, img.provenance.?, token) == null);
    try testing.expect(std.mem.indexOf(u8, img.provenance.?, "cache-imports") == null);
    try testing.expect(std.mem.indexOf(u8, img.provenance.?, "results.example") == null);
    // A registry cache given to the gateway alone is skipped there, said, its ref nowhere.
    const odd = [_][2][]const u8{ .{ "filename", "Dockerfile" }, .{ "cache-imports", "[{\"Type\":\"registry\",\"Attrs\":{\"ref\":\"r.example/c:cache\"}}]" } };
    const reg = try runBuild(s, &cli, a, "ref-gha-reg", &odd, &.{.{ "name", "app:reg" }});
    try testing.expectEqual(h2.Status.ok, reg.solved.status);
    var reg_said: std.ArrayList(u8) = .empty;
    for (reg.status) |m| try reg_said.appendSlice(a, m);
    try testing.expect(std.mem.indexOf(u8, reg_said.items, "[zig-runner] WARNING: cache import type=registry skipped") != null);
    try testing.expect(std.mem.indexOf(u8, reg_said.items, "the registry cache (type=registry) is not read") != null);
    try testing.expect(std.mem.indexOf(u8, reg_said.items, "r.example") == null);
    try testing.expectEqual(@as(u32, 2), fb.calls);
    _ = try s.images.inspect(a, "app:reg");

    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: a cache the store does not serve (registry, inline, local, s3, azblob) is skipped: the image built, a warning by its type, no value said" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{
            .{ .path = "app", .body = null },
            .{ .path = "app/hello.txt", .body = "hello" },
        },
    };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{"/moby.filesync.v1.FileSync/DiffCopy"});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The deprecated registry fields (before BuildKit v0.4): an export's ref, an import's.
    var deprecated: pb.Writer = .init(a);
    try deprecated.bytes(1, "r.example/c:cache");
    try deprecated.bytes(2, "r.example/c:cache");
    var old_cache: pb.Writer = .init(a);
    try old_cache.bytesAlways(8, deprecated.bytesWritten());
    const Case = struct {
        attrs: []const [2][]const u8 = &.{},
        extra: []const u8,
        /// Each vertex the status has, and the log under it.
        want: []const [2][]const u8,
    };
    const reg_out = .{ "[zig-runner] WARNING: cache export type=registry skipped", "the registry cache (type=registry) is not written: BuildKit's caches are keyed by the LLB" };
    const reg_in = .{ "[zig-runner] WARNING: cache import type=registry skipped", "the registry cache (type=registry) is not read: BuildKit's caches are keyed by the LLB" };
    const cases = [_]Case{
        .{ .extra = try cacheOptions(a, &.{&.{ "registry", "ref", "r.example/c:cache", "mode", "max" }}, &.{&.{ "registry", "ref", "r.example/c:cache" }}), .want = &.{ reg_in, reg_out } },
        .{
            .attrs = &.{.{ "build-arg:BUILDKIT_INLINE_CACHE", "1" }},
            .extra = try cacheOptions(a, &.{&.{"inline"}}, &.{}),
            .want = &.{.{ "[zig-runner] WARNING: cache export type=inline skipped", "the inline cache (type=inline, or the build argument BUILDKIT_INLINE_CACHE) is not written" }},
        },
        .{
            .extra = try cacheOptions(a, &.{&.{ "local", "dest", "/tmp/zr-c" }}, &.{&.{ "local", "src", "/tmp/zr-c", "digest", "sha256:00" }}),
            .want = &.{ .{ "[zig-runner] WARNING: cache import type=local skipped", "the local cache (type=local) is not read" }, .{ "[zig-runner] WARNING: cache export type=local skipped", "the local cache (type=local) is not written" } },
        },
        .{
            .extra = try cacheOptions(a, &.{&.{ "s3", "bucket", "b", "secret_access_key", "SK" }}, &.{}),
            .want = &.{.{ "[zig-runner] WARNING: cache export type=s3 skipped", "the s3 cache (type=s3) is not written" }},
        },
        .{
            .extra = try cacheOptions(a, &.{}, &.{&.{ "azblob", "name", "n", "secret_access_key", "SK" }}),
            .want = &.{.{ "[zig-runner] WARNING: cache import type=azblob skipped", "the azblob cache (type=azblob) is not read" }},
        },
        .{ .extra = old_cache.bytesWritten(), .want = &.{ reg_in, reg_out } },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const ref = try std.fmt.allocPrint(a, "ref-skip-{d}", .{i});
        const name = try std.fmt.allocPrint(a, "app:skip{d}", .{i});
        var attrs: std.ArrayList([2][]const u8) = .empty;
        try attrs.append(a, .{ "filename", "Dockerfile" });
        try attrs.appendSlice(a, c.attrs);
        const built = try runBuildWith(s, &cli, a, ref, attrs.items, &.{.{ "name", name }}, c.extra);
        try testing.expectEqual(h2.Status.ok, built.solved.status);
        try testing.expectEqual(i + 1, @as(usize, fb.calls));
        _ = try s.images.inspect(a, name);
        var all: std.ArrayList(u8) = .empty;
        for (built.status) |m| try all.appendSlice(a, m);
        const ran = std.mem.indexOf(u8, all.items, "[zig-runner] RUN echo hi").?;
        for (c.want) |w| {
            const at = std.mem.indexOf(u8, all.items, w[0]).?;
            try testing.expect(std.mem.indexOf(u8, all.items[at..], w[1]) != null);
            // An import is said before the build's steps, an export after them.
            if (std.mem.indexOf(u8, w[0], "import") != null) try testing.expect(at < ran) else try testing.expect(at > ran);
            // Once each (a vertex is sent as it starts and as it completes; its log once).
            try testing.expectEqual(@as(usize, 1), std.mem.count(u8, all.items, w[1]));
        }
        // Not the store's: neither the gha cache's messages nor a value (a ref, a path, a key).
        try testing.expect(std.mem.indexOf(u8, all.items, "runner's layer store (type=gha)") == null);
        for ([_][]const u8{ "r.example", "/tmp/zr-c", "SK" }) |v| try testing.expect(std.mem.indexOf(u8, all.items, v) == null);
    }

    // --no-cache with a gha export: built, and said that later builds do not get its layers.
    const fresh_attrs = [_][2][]const u8{ .{ "filename", "Dockerfile" }, .{ "no-cache", "" } };
    const fresh = try runBuildWith(s, &cli, a, "ref-skip-fresh", &fresh_attrs, &.{.{ "name", "app:fresh" }}, try cacheOptions(a, &.{&.{ "gha", "mode", "max" }}, &.{&.{"gha"}}));
    try testing.expectEqual(h2.Status.ok, fresh.solved.status);
    try testing.expect(fb.no_cache);
    _ = try s.images.inspect(a, "app:fresh");
    var said_fresh: std.ArrayList(u8) = .empty;
    for (fresh.status) |m| try said_fresh.appendSlice(a, m);
    try testing.expect(std.mem.indexOf(u8, said_fresh.items, "[zig-runner] WARNING: cache export type=gha with --no-cache") != null);
    try testing.expect(std.mem.indexOf(u8, said_fresh.items, "this build's layers are not kept for later builds") != null);
    try testing.expect(std.mem.indexOf(u8, said_fresh.items, "exporting cache to the runner's layer store (type=gha)") == null);

    // A cache-imports option that is not BuildKit's JSON is still refused, the build not run.
    const calls = fb.calls;
    const bad = try runBuild(s, &cli, a, "ref-skip-bad", &.{ .{ "filename", "Dockerfile" }, .{ "cache-imports", "registry" } }, &.{.{ "name", "app:bad" }});
    try testing.expectEqual(h2.Status.unknown, bad.solved.status);
    try testing.expect(std.mem.indexOf(u8, bad.solved.message, "a cache-imports option that is not BuildKit's JSON") != null);
    try testing.expectEqual(calls, fb.calls);

    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: the docker-container driver's session, tunnelled in Control/Session, serves its build as /session does" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{ .secret_ids = &.{"tok"} };
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{
            .{ .path = ".dockerignore", .body = "skip.txt\n" },
            .{ .path = "app", .body = null },
            .{ .path = "app/hello.txt", .body = "hello through the tunnel" },
            .{ .path = "skip.txt", .body = "left out" },
        },
        .secret = .{ "tok", "tunnelled-secret" },
    };
    defer {
        for (files.excludes.items) |x| testing.allocator.free(x);
        files.excludes.deinit(testing.allocator);
    }
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.startTunnelled(s.path, &.{
        "/moby.filesync.v1.FileSync/DiffCopy",
        "/moby.filesync.v1.Auth/Credentials",
        "/moby.buildkit.secrets.v1.Secrets/GetSecret",
    });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const attrs = [_][2][]const u8{ .{ "filename", "Dockerfile" }, .{ "build-arg:WHO", "tunnel" } };
    const built = try runBuild(s, &cli, a, "ref-tunnel", &attrs, &.{.{ "name", "app:tunnel" }});
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    try testing.expectEqualStrings("FROM alpine:3.22\nCOPY app /app\n", fb.dockerfile_text);
    try testing.expectEqualStrings("hello through the tunnel", fb.hello);
    try testing.expect(fb.skipped);
    try testing.expectEqualStrings("tunnel", fb.args[0].value);
    // A RUN's secret, through the tunnel as through /session.
    try testing.expectEqualStrings("tunnelled-secret", fb.secrets_got.items[0].?);
    _ = try s.images.inspect(a, "app:tunnel");
    // A push asks the tunnelled session for the CLI's credentials.
    const pushed = try runBuild(s, &cli, a, "ref-tunnel-push", &attrs, &.{ .{ "name", "registry.example.com/t/app:1" }, .{ "push", "true" }, .{ "unpack", "false" } });
    try testing.expectEqual(h2.Status.ok, pushed.solved.status);
    try testing.expectEqualStrings("ci-user", fr.user);
    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: a builder's provenance environment (buildx's GitHub Actions context) is in its builds' provenance, and in no other" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{ .{ .path = "app", .body = null }, .{ .path = "app/hello.txt", .body = "hi" } },
    };
    defer {
        for (files.excludes.items) |x| testing.allocator.free(x);
        files.excludes.deinit(testing.allocator);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const methods: []const []const u8 = &.{ "/moby.filesync.v1.FileSync/DiffCopy", "/moby.filesync.v1.Auth/Credentials" };
    const attrs = [_][2][]const u8{
        .{ "filename", "Dockerfile" },
        .{ "attest:provenance", "mode=min,inline-only=true,builder-id=https://example.com/run/1" },
    };
    const Env = struct { platform: []const u8, github_repository: ?[]const u8 = null, github_event_name: ?[]const u8 = null };
    const P = struct { invocation: struct { environment: Env } };
    {
        var cli: FakeCli = .{ .files = &files };
        defer cli.stop();
        try cli.startDirect(s, "{\"github_event_name\":\"push\",\"github_repository\":\"o/r\"}", methods);
        const built = try runBuild(s, &cli, a, "ref-gha", &attrs, &.{.{ "name", "app:gha" }});
        try testing.expectEqual(h2.Status.ok, built.solved.status);
        const img = try s.images.inspect(a, "app:gha");
        const p = try std.json.parseFromSliceLeaky(P, a, img.image.provenance.?, .{ .ignore_unknown_fields = true });
        try testing.expectEqualStrings("o/r", p.invocation.environment.github_repository.?);
        try testing.expectEqualStrings("push", p.invocation.environment.github_event_name.?);
        try testing.expect(std.mem.startsWith(u8, p.invocation.environment.platform, "linux/"));
    }
    // A connection with none (the docker driver's /grpc): only the platform, as before.
    {
        var cli: FakeCli = .{ .files = &files };
        defer cli.stop();
        try cli.startTunnelled(s.path, methods);
        const built = try runBuild(s, &cli, a, "ref-plain", &attrs, &.{.{ "name", "app:plain" }});
        try testing.expectEqual(h2.Status.ok, built.solved.status);
        const img = try s.images.inspect(a, "app:plain");
        const p = try std.json.parseFromSliceLeaky(P, a, img.image.provenance.?, .{ .ignore_unknown_fields = true });
        try testing.expect(p.invocation.environment.github_repository == null);
    }
    _ = s.stop();
    stopped = true;
}

test "buildkit: buildx's vcs:* options (its git metadata) are taken: the image built, and they are in its provenance's metadata, as BuildKit writes them, not its args" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{ .{ .path = "app", .body = null }, .{ .path = "app/hello.txt", .body = "hi" } },
    };
    defer {
        for (files.excludes.items) |x| testing.allocator.free(x);
        files.excludes.deinit(testing.allocator);
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{ "/moby.filesync.v1.FileSync/DiffCopy", "/moby.filesync.v1.Auth/Credentials" });
    // What buildx's `getGitAttributes` sends (build/git.go): the commit, the remote, and each
    // local's directory in the work tree. A remote with a token in it is masked.
    const attrs = [_][2][]const u8{
        .{ "filename", "Dockerfile" },
        .{ "build-arg:WHO", "me" },
        .{ "vcs:source", "https://x-access-token:s3cr3t@github.com/o/r.git" },
        .{ "vcs:revision", "0123456789abcdef0123456789abcdef01234567" },
        .{ "vcs:localdir:context", "." },
        .{ "vcs:localdir:dockerfile", "docker" },
        .{ "vcs:untracked", "" },
        .{ "attest:provenance", "mode=min,inline-only=true,builder-id=https://example.com/run/1" },
    };
    const built = try runBuild(s, &cli, a, "ref-vcs", &attrs, &.{.{ "name", "app:vcs" }});
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    const img = try s.images.inspect(a, "app:vcs");
    const predicate = img.image.provenance.?;
    try testing.expect(std.mem.indexOf(u8, predicate, "s3cr3t") == null);
    const Vcs = std.json.ArrayHashMap([]const u8);
    const P = struct {
        invocation: struct { parameters: struct { args: std.json.ArrayHashMap([]const u8) } },
        metadata: struct { @"https://mobyproject.org/buildkit@v1#metadata": struct { vcs: Vcs } },
    };
    const p = try std.json.parseFromSliceLeaky(P, a, predicate, .{ .ignore_unknown_fields = true });
    const vcs = p.metadata.@"https://mobyproject.org/buildkit@v1#metadata".vcs.map;
    try testing.expectEqual(@as(usize, 4), vcs.count());
    try testing.expectEqualStrings("https://xxxxx:xxxxx@github.com/o/r.git", vcs.get("source").?);
    try testing.expectEqualStrings("0123456789abcdef0123456789abcdef01234567", vcs.get("revision").?);
    try testing.expectEqualStrings(".", vcs.get("localdir:context").?);
    try testing.expectEqualStrings("docker", vcs.get("localdir:dockerfile").?);
    // The args are the build's, as before: the git metadata is not one.
    const args = p.invocation.parameters.args.map;
    try testing.expectEqual(@as(usize, 1), args.count());
    try testing.expectEqualStrings("me", args.get("build-arg:WHO").?);
    _ = s.stop();
    stopped = true;
}

test "redactCredentials: a URL's user and password masked as BuildKit's urlutil masks them, anything else as is" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "https://user:pass@host.tld/path.git", "https://xxxxx:xxxxx@host.tld/path.git" },
        .{ "https://token@host.tld/path.git", "https://xxxxx@host.tld/path.git" },
        .{ "https://:pass@host.tld/p", "https://:xxxxx@host.tld/p" },
        .{ "https://host.tld/a@b", "https://host.tld/a@b" },
        .{ "https://github.com/o/r.git", "https://github.com/o/r.git" },
        .{ "git@github.com:o/r.git", "git@github.com:o/r.git" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try redactCredentials(a, c[0]));
}

/// A request to the API on a connection of its own, its whole answer once the server closes it.
fn rawCall(a: Allocator, path: []const u8, head: []const u8, body: []const u8) ![]const u8 {
    const fd = try docker_api.connect(path);
    defer _ = linux.close(fd);
    const req = try std.fmt.allocPrint(a, "{s}Content-Length: {d}\r\n\r\n", .{ head, body.len });
    for ([_][]const u8{ req, body }) |part| {
        var off: usize = 0;
        while (off < part.len) {
            const rc = linux.sendto(fd, part[off..].ptr, part.len - off, linux.MSG.NOSIGNAL, null, 0);
            if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
            off += rc;
        }
    }
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        try out.appendSlice(a, buf[0..rc]);
    }
    return out.items;
}

test "buildkit: --load on the docker-container driver: the oci exporter's tar sent through the session, and docker load of it names the job's image" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{
        .dockerfile = "FROM alpine:3.22\nCOPY app /app\n",
        .context = &.{ .{ .path = "app", .body = null }, .{ .path = "app/hello.txt", .body = "loaded" } },
    };
    defer files.deinit();
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.startTunnelled(s.path, &.{ "/moby.filesync.v1.FileSync/DiffCopy", "/moby.filesync.v1.FileSend/DiffCopy" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // As buildx 0.30 asks it (captured): the provenance only for an image kept or pushed. The last
    // two are what Compose 2.38 adds.
    const attrs = [_][2][]const u8{ .{ "filename", "Dockerfile" }, .{ "attest:provenance", "mode=min,inline-only=true" } };
    const built = try runBuild(s, &cli, a, "ref-load", &attrs, &.{ .{ "@type", "oci" }, .{ "prefer-image-digest", "true" }, .{ "name", "capd:1" }, .{ "load", "true" }, .{ "push", "false" } });
    try testing.expectEqual(h2.Status.ok, built.solved.status);
    const digest = (try mapGet(a, built.solved.messages[0], 1, "containerimage.digest")).?;
    try testing.expectEqualStrings("docker.io/library/capd:1", (try mapGet(a, built.solved.messages[0], 1, "image.name")).?);
    try testing.expectEqualStrings(digest, files.received_digest.items);
    // Not yet named: the load names it.
    try testing.expectError(error.NoSuchImage, s.images.inspect(a, "capd:1"));

    const loaded = try rawCall(a, s.path, "POST /v1.52/images/load?quiet=0 HTTP/1.1\r\nHost: x\r\nContent-Type: application/x-tar\r\n", files.received.items);
    try testing.expect(std.mem.startsWith(u8, loaded, "HTTP/1.1 200 "));
    try testing.expect(std.mem.indexOf(u8, loaded, "{\"stream\":\"Loaded image: capd:1\\n\"}") != null);
    const named = try s.images.inspect(a, "capd:1");
    try testing.expectEqualStrings("sha256:" ++ @as([64]u8, @splat('b')), named.image.id);
    try testing.expect(named.image.provenance == null);

    // A tar of an image this job did not build is not loaded.
    const index = "{\"manifests\":[{\"digest\":\"sha256:" ++ @as([64]u8, @splat('e')) ++ "\",\"annotations\":{\"io.containerd.image.name\":\"other:1\"}}]}";
    var tar: std.Io.Writer.Allocating = .init(a);
    var h: [512]u8 = @splat(0);
    @memcpy(h[0.."index.json".len], "index.json");
    _ = try std.fmt.bufPrint(h[124..136], "{o:0>11}", .{index.len});
    h[156] = '0';
    try tar.writer.writeAll(&h);
    try tar.writer.writeAll(index);
    try tar.writer.splatByteAll(0, 512 - index.len % 512 + 1024);
    const other = try rawCall(a, s.path, "POST /images/load HTTP/1.1\r\nHost: x\r\n", tar.written());
    try testing.expect(std.mem.startsWith(u8, other, "HTTP/1.1 501 "));
    try testing.expect(std.mem.indexOf(u8, other, "did not build") != null);
    try testing.expectError(error.NoSuchImage, s.images.inspect(a, "other:1"));

    cli.stop();
    _ = s.stop();
    stopped = true;
}

test "buildkit: a tunnelled session without its uuid is refused at once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    defer _ = s.stop();
    var files: FakeCli.Files = .{ .dockerfile = "", .context = &.{} };
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.startGrpc(s.path);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const got = try cli.call(arena.allocator(), control ++ "Session", &.{}, "");
    try testing.expectEqual(h2.Status.invalid_argument, got.status);
    try testing.expect(std.mem.indexOf(u8, got.message, "X-Docker-Expose-Session-Uuid") != null);
}

/// A test's owner of a `FakeCli` whose start fails once both its connections' threads run.
fn ownerFailingEarly(path: []const u8, files: *FakeCli.Files, running: *std.atomic.Value(u32)) !void {
    var cli: FakeCli = .{ .files = files, .running = running, .fail_in_start = true };
    try cli.startTunnelled(path, &.{"/moby.filesync.v1.FileSync/DiffCopy"});
    defer cli.stop();
    return error.TestUnexpectedResult;
}

test "buildkit: a test's session client that fails partway through its start has ended its connections' threads when its owner returns" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    defer _ = s.stop();
    var files: FakeCli.Files = .{ .dockerfile = "", .context = &.{} };
    defer files.deinit();
    var running: std.atomic.Value(u32) = .init(0);
    try testing.expectError(error.TestFailEarly, ownerFailingEarly(s.path, &files, &running));
    // Its frame is gone: a connection's thread still running would read it (#888).
    try testing.expectEqual(@as(u32, 0), running.load(.acquire));
}

test "buildkit: what is not served is refused by name at once, and an unknown method never hangs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fb: FakeBuilder = .{};
    defer fb.arena.deinit();
    var fr: FakeRunner = .{};
    defer fr.arena.deinit();
    const s = try testServer(&fb, &fr, &tmp);
    var stopped = false;
    defer if (!stopped) {
        _ = s.stop();
    };
    var files: FakeCli.Files = .{ .dockerfile = "FROM scratch\n", .context = &.{} };
    var cli: FakeCli = .{ .files = &files };
    defer cli.stop();
    try cli.start(s.path, &.{"/moby.filesync.v1.FileSync/DiffCopy"});
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A method the runner has not: UNIMPLEMENTED, within the client's one second.
    const unknown = try cli.call(a, control ++ "Prune", &.{}, "");
    try testing.expectEqual(h2.Status.unimplemented, unknown.status);
    try testing.expectEqualStrings("not supported by zig-runner yet: BuildKit's /moby.buildkit.v1.Control/Prune", unknown.message);

    const Case = struct { attrs: []const [2][]const u8, exporter: []const [2][]const u8 = &.{}, extra: []const u8 = "", want: []const u8 };
    // A cache that is not well-formed (a gha cache's option or mode not known, a cache with no
    // type); a well-formed one of another type is skipped (the test of skipped caches).
    const cases = [_]Case{
        .{ .attrs = &.{.{ "attest:provenance", "mode=most" }}, .want = "provenance mode=most" },
        .{ .attrs = &.{.{ "attest:provenance", "mode=max,version=v1" }}, .want = "SLSA provenance version v1" },
        .{ .attrs = &.{.{ "attest:sbom", "" }}, .want = "an SBOM attestation (--sbom)" },
        .{ .attrs = &.{}, .extra = try cacheOptions(a, &.{&.{ "gha", "mode", "most" }}, &.{}), .want = "a gha cache's mode=most (min or max)" },
        .{ .attrs = &.{}, .extra = try cacheOptions(a, &.{&.{ "gha", "ignore-error", "maybe" }}, &.{}), .want = "a gha cache's ignore-error=maybe" },
        .{ .attrs = &.{}, .extra = try cacheOptions(a, &.{&.{ "gha", "compression", "zstd" }}, &.{}), .want = "the gha cache's option compression" },
        .{ .attrs = &.{}, .extra = try cacheOptions(a, &.{}, &.{&.{ "", "ref", "r.example/c:cache" }}), .want = "a build cache with no type" },
        .{ .attrs = &.{}, .exporter = &.{.{ "compression", "zstd" }}, .want = "the output's option compression" },
        .{ .attrs = &.{}, .exporter = &.{ .{ "@type", "local" }, .{ "dest", "out" } }, .want = "the local exporter" },
        .{ .attrs = &.{}, .exporter = &.{ .{ "@type", "image" }, .{ "name", "app:1" } }, .want = "the image exporter without a push" },
        .{ .attrs = &.{}, .exporter = &.{ .{ "@type", "oci" }, .{ "push", "true" } }, .want = "the output's option push" },
        .{ .attrs = &.{}, .exporter = &.{ .{ "name", "app:1" }, .{ "unpack", "maybe" } }, .want = "the output's option unpack" },
        .{ .attrs = &.{}, .exporter = &.{ .{ "name", "app:1" }, .{ "load", "maybe" } }, .want = "the output's option load" },
        .{ .attrs = &.{.{ "attest:provenance", "mode=min" }}, .exporter = &.{.{ "@type", "oci" }}, .want = "a provenance attestation in an OCI layout" },
    };
    for (cases, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const ref = try std.fmt.allocPrint(a, "ref-{d}", .{i});
        const got = try cli.call(a, control ++ "Solve", &.{}, try solveRequest(a, ref, c.attrs, c.exporter, c.extra));
        try testing.expectEqual(h2.Status.unimplemented, got.status);
        try testing.expect(std.mem.startsWith(u8, got.message, "not supported by zig-runner yet: "));
        try testing.expect(std.mem.indexOf(u8, got.message, c.want) != null);
        // A value is never said: a secret key, a token.
        try testing.expect(std.mem.indexOf(u8, got.message, "SK") == null);
        // The client's gateway, which waits for its Solve, is told at once (its wait is longer
        // than the fake's for an answer).
        const pong = try cli.call(a, bridge ++ "Solve", &.{.{ .name = "buildkit-controlapi-buildid", .value = ref }}, "");
        try testing.expectEqual(h2.Status.not_found, pong.status);
    }
    // A gateway option the runner does not carry out is refused, the build not run.
    const no_net = try runBuild(s, &cli, a, "ref-net", &.{.{ "force-network-mode", "none" }}, &.{});
    try testing.expectEqual(h2.Status.unknown, no_net.solved.status);
    try testing.expect(std.mem.indexOf(u8, no_net.solved.message, "--network=none") != null);
    try testing.expectEqual(@as(u32, 0), fb.calls);

    cli.stop();
    _ = s.stop();
    stopped = true;
}

/// Whether `want` and `got` are the same JSON, objects' keys in any order; a string of `want`
/// with `amd64` in it stands for this machine's architecture, and the build's id and times
/// (`volatile`) only need to be strings.
fn sameJson(want: std.json.Value, got: std.json.Value, key: []const u8) bool {
    const volatile_keys = [_][]const u8{ "buildInvocationID", "buildStartedOn", "buildFinishedOn" };
    for (volatile_keys) |v| if (std.mem.eql(u8, key, v)) return got == .string;
    if (std.meta.activeTag(want) != std.meta.activeTag(got)) return false;
    switch (want) {
        .object => |wo| {
            if (wo.count() != got.object.count()) return false;
            var it = wo.iterator();
            while (it.next()) |e| {
                const g = got.object.get(e.key_ptr.*) orelse return false;
                if (!sameJson(e.value_ptr.*, g, e.key_ptr.*)) return false;
            }
            return true;
        },
        .array => |wa| {
            if (wa.items.len != got.array.items.len) return false;
            for (wa.items, got.array.items) |w, g| if (!sameJson(w, g, key)) return false;
            return true;
        },
        .string => |ws| {
            var buf: [256]u8 = undefined;
            const n = std.mem.replace(u8, ws[0..@min(ws.len, 128)], "amd64", archName(), &buf);
            const len = ws[0..@min(ws.len, 128)].len - n * "amd64".len + n * archName().len;
            return std.mem.eql(u8, buf[0..len], got.string);
        },
        .bool => return want.bool == got.bool,
        else => return std.meta.eql(want, got),
    }
}

test "buildkit: the provenance is the real daemon's, field for field, for the same build (Docker 29.1.3's min mode, captured)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The captured build's: `docker buildx build --build-arg WHO=me --build-arg SECRETISH=s3cr3t
    // --label l1=v1 .`, FROM busybox (pulled as its index's digest).
    var b: Build = .{ .arena = undefined, .ref = "rh921mrp8q8ugev1anqpal35z", .started_ms = 1_797_278_849_733 };
    b.attrs = &.{
        .{ .key = "label:l1", .value = "v1" },
        .{ .key = "filename", .value = "Dockerfile" },
        .{ .key = "image-resolve-mode", .value = "local" },
        .{ .key = "attest:provenance", .value = "mode=min,inline-only=true" },
        .{ .key = "build-arg:WHO", .value = "me" },
        .{ .key = "build-arg:SECRETISH", .value = "s3cr3t" },
    };
    var why: []const u8 = "";
    const p = (try provenanceOf(a, b.attrs, &why)).?;
    const img: docker_images.Image = .{
        .id = "sha256:" ++ @as([64]u8, @splat('b')),
        .created_ms = 0,
        .config = .{},
        .lowers = &.{},
        .materials = &.{.{ .ref = "busybox", .digest = "sha256:a46257e06c82ad85242d0d38077d0a52d9896389ca60a1a59d3463db586e5fa4" }},
    };
    const ours = try predicateOf(a, undefined, &b, p, img);
    const want = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("testdata/buildkit/provenance-docker-29.1.3.json"), .{});
    const got = try std.json.parseFromSliceLeaky(std.json.Value, a, ours, .{});
    if (!sameJson(want, got, "")) {
        std.debug.print("ours:\n{s}\n", .{ours});
        return error.TestUnexpectedResult;
    }
}

test "buildkit: a mode=max provenance is the real daemon's, field for field, where the runner did the same; no LLB, its own plan under its own key (Docker 29.1.3's max mode, captured)" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The captured build's, pushed and its attestation read from the registry (BuildKit v0.26.2):
    // `docker buildx build --provenance=mode=max --build-arg WHO=me --build-arg SECRETISH=s3cr3t
    // --label l1=v1 --push .`, FROM busybox (pulled as its index's digest).
    const dockerfile_text = "FROM busybox\nARG WHO\nARG SECRETISH\nCOPY hello.txt /hello.txt\nRUN echo hi $WHO > /who.txt\n";
    var b: Build = .{ .arena = undefined, .ref = "ikuod93q1lbc5fxr0aqg39jbx", .started_ms = 1_797_294_183_525 };
    b.attrs = &.{
        .{ .key = "label:l1", .value = "v1" },
        .{ .key = "filename", .value = "Dockerfile" },
        .{ .key = "image-resolve-mode", .value = "local" },
        .{ .key = "attest:provenance", .value = "mode=max" },
        .{ .key = "build-arg:WHO", .value = "me" },
        .{ .key = "build-arg:SECRETISH", .value = "s3cr3t" },
    };
    b.dockerfile_text = dockerfile_text;
    // What the builder plans of it (`api_build.stagesOf`): the COPY and the RUN make layers, the
    // ARGs do not.
    const key_copy: []const u8 = &@as([64]u8, @splat('1'));
    const key_run: []const u8 = &@as([64]u8, @splat('2'));
    b.plan = &.{.{ .index = 0, .name = "", .base = .{ .image = "busybox" }, .steps = &.{
        .{ .line = 4, .key = key_copy, .op = .{ .copy = .{
            .from = .context,
            .sources = &.{.{ .path = "hello.txt" }},
            .dest = "/hello.txt",
            .chown = "",
            .chmod = null,
            .unpack = false,
        } } },
        .{ .line = 5, .key = key_run, .op = .{ .run = .{
            .args = &.{ "/bin/sh", "-c", "echo hi $WHO > /who.txt" },
            .env = &.{ "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "WHO=me", "SECRETISH=s3cr3t" },
            .workdir = "/",
            .user = "",
            .cache_targets = &.{},
        } } },
    } }};
    var why: []const u8 = "";
    const p = (try provenanceOf(a, b.attrs, &why)).?;
    try testing.expect(p.max);
    const img: docker_images.Image = .{
        .id = "sha256:" ++ @as([64]u8, @splat('b')),
        .created_ms = 0,
        .config = .{},
        .lowers = &.{},
        .materials = &.{.{ .ref = "busybox", .digest = "sha256:850f8d5ddea5167d5818f023fbbf809d9dcffc9d3c844e597e26b27b401ab7d5" }},
    };
    const ours = try predicateOf(a, undefined, &b, p, img);
    var want = try std.json.parseFromSliceLeaky(std.json.Value, a, @embedFile("testdata/buildkit/provenance-max-docker-29.1.3.json"), .{});
    var got = try std.json.parseFromSliceLeaky(std.json.Value, a, ours, .{});

    // Where the runner differs, on purpose. BuildKit's LLB, which the runner never makes: its
    // `buildConfig`, and in its metadata what names LLB steps (each step's Dockerfile lines, the
    // layers each step's result is, how the Dockerfile itself was loaded). None of it is ours.
    try testing.expect(want.object.swapRemove("buildConfig"));
    try testing.expect(got.object.get("buildConfig") == null);
    try testing.expect(std.mem.indexOf(u8, ours, "llbDefinition") == null);
    try testing.expect(std.mem.indexOf(u8, ours, "digestMapping") == null);
    const want_moby = want.object.getPtr("metadata").?.object.getPtr("https://mobyproject.org/buildkit@v1#metadata").?;
    try testing.expect(want_moby.object.swapRemove("layers"));
    const want_source = want_moby.object.getPtr("source").?;
    try testing.expect(want_source.object.swapRemove("locations"));
    const want_info = &want_source.object.getPtr("infos").?.array.items[0];
    try testing.expect(want_info.object.swapRemove("llbDefinition"));
    try testing.expect(want_info.object.swapRemove("digestMapping"));
    // The runner's own plan, under a key of its own, which BuildKit's has not.
    const got_meta = got.object.getPtr("metadata").?;
    const plan = got_meta.object.get(runner_metadata).?;
    try testing.expect(got_meta.object.swapRemove(runner_metadata));

    // The rest is the real daemon's, field for field: the materials, the invocation, the
    // completeness, and the Dockerfile itself (`source.infos`: its name, language and bytes).
    if (!sameJson(want, got, "")) {
        std.debug.print("ours:\n{s}\n", .{ours});
        return error.TestUnexpectedResult;
    }

    // The plan says what was built, in the runner's terms: the stage's base and each step that
    // made a layer, by its line and its layer's key.
    const Plan = []const struct {
        index: u32,
        name: []const u8,
        base: struct { image: []const u8 },
        steps: []const struct {
            line: u32,
            key: []const u8,
            copy: ?struct { from: struct { context: bool }, sources: []const struct { path: []const u8 }, dest: []const u8 } = null,
            run: ?struct { args: []const []const u8, env: []const []const u8, workdir: []const u8 } = null,
        },
    };
    const stages = try std.json.parseFromValueLeaky(Plan, a, plan.object.get("stages").?, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 1), stages.len);
    try testing.expectEqualStrings("busybox", stages[0].base.image);
    try testing.expectEqual(@as(usize, 2), stages[0].steps.len);
    try testing.expectEqual(@as(u32, 4), stages[0].steps[0].line);
    try testing.expectEqualStrings(key_copy, stages[0].steps[0].key);
    try testing.expectEqualStrings("hello.txt", stages[0].steps[0].copy.?.sources[0].path);
    try testing.expectEqualStrings("/hello.txt", stages[0].steps[0].copy.?.dest);
    try testing.expectEqual(@as(u32, 5), stages[0].steps[1].line);
    try testing.expectEqualStrings("echo hi $WHO > /who.txt", stages[0].steps[1].run.?.args[2]);
    try testing.expectEqualStrings("WHO=me", stages[0].steps[1].run.?.env[1]);

    // mode=min, for the same build, has none of what max adds.
    b.attrs = &.{.{ .key = "attest:provenance", .value = "mode=min" }};
    const min = try predicateOf(a, undefined, &b, (try provenanceOf(a, b.attrs, &why)).?, img);
    try testing.expect(std.mem.indexOf(u8, min, "#metadata") == null);
}
