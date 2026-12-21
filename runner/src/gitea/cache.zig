//! The runner's own cache service for `actions/cache` on Gitea and Forgejo (#520, G6). An instance
//! has no cache service: act_runner and forgejo-runner each run one of their own and give its
//! address to the jobs as `ACTIONS_CACHE_URL`. This is that server, for native jobs, kept in the
//! native store.
//!
//! What it speaks is the cache API `@actions/cache` calls v1 (`_apis/artifactcache/`), the one the
//! toolkit uses on any server that is not github.com (`isGhes()`, which a Gitea's
//! `GITHUB_SERVER_URL` makes true): actions/cache@v4 and @v3, their `restore` and `save`
//! sub-actions, and the setup-* actions' built-in caching all use it there. Twirp's v2 is never
//! chosen on such a server, so it is not served.
//!
//!   GET   cache?keys=<k1,k2...>&version=<v>   the entry to restore: 200 and its `archiveLocation`,
//!                                             or 204
//!   POST  caches {key, version, cacheSize}    reserve an upload: `cacheId`, or 409 when the
//!                                             entry exists, 400 when it is too big
//!   PATCH caches/<id>                         a chunk (`Content-Range: bytes a-b/*`)
//!   POST  caches/<id> {size}                  commit: the entry is there for the next run
//!   GET   artifacts/<ticket>                  the archive a lookup pointed at
//!
//! A job is known by its `ACTIONS_RUNTIME_TOKEN` (the task's runtime token, which the toolkit sends
//! as a bearer token): `register` takes it with the job's scope when the job starts, and
//! `unregister` forgets it when the job ends. A request with any other token is refused. The
//! download takes none (the toolkit sends none there), so its URL is a ticket of the lookup's own,
//! random and good while the job runs.
//!
//! Scopes, as GitHub's are and as the runner's volumes are. Entries are cache volumes
//! (`volumes.zig`) at `volumes/<owner>/<repository>/<scope>/actions-cache/<entry>`, where the
//! scope is the job's trust scope (`repo`, or `untrusted` for a fork's pull request or a job the
//! runner does not vouch for, `set_up.packageCacheScope`): a job reads and writes its own scope's
//! entries only, so nothing a fork saves is ever restored by the repository's own jobs. Within a
//! scope, an entry is the ref's that saved it (`github.ref`), and a restore looks in the job's ref,
//! then the pull request's base branch, then the default branch, as GitHub does: for each ref the
//! key exactly, then each key in order as a prefix, the newest first. An entry is written once: a
//! second save of its key and version on its ref is told 409, as GitHub tells it. Entries are
//! evicted with the other volumes (`evict.zig`), least recently used first (a restore counts as a
//! use), under `RUNNER_NATIVE_VOLUMES_MAX_MB` and the disk's floor.
//!
//! What a job sends is kept as it was sent, and never read: the archive is the toolkit's to unpack.
//! The entry's key, version and ref are written by the runner, beside it.

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const linux = std.os.linux;
const volumes = @import("../native/volumes.zig");
const net = @import("../native/net.zig");
const disk = @import("../native/disk.zig");
const h2 = @import("../h2.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The path below `ACTIONS_CACHE_URL` the toolkit's v1 client calls.
pub const api = "_apis/artifactcache/";
/// The part of a volume's key under the scope that holds the entries.
pub const part = "actions-cache";
/// The archive and what the runner says of it, inside an entry's directory.
const archive_name = "archive";
const meta_name = "meta.json";
/// An upload in progress, beside the entries: a file, which an eviction's walk passes over.
const upload_prefix = ".upload-";

pub const Limits = struct {
    /// The most bytes of one entry: GitHub's 10 GB, or less for a store whose volumes are capped
    /// lower (`forJob`).
    max_entry_bytes: u64 = 10 * 1024 * 1024 * 1024,
    /// The most entries of a scope looked at by a lookup.
    max_entries: usize = 4096,
    /// The most uploads a job has open, and tickets it holds.
    max_uploads: usize = 64,
    max_tickets: usize = 256,
    /// The most connections served at a time.
    max_connections: u32 = 128,
};

/// What a job is known by and may reach (`register`).
pub const Registration = struct {
    /// Its `ACTIONS_RUNTIME_TOKEN`.
    token: []const u8,
    /// `owner/name`.
    repository: []const u8,
    /// `repo` or `untrusted`.
    scope: []const u8,
    /// The ref its saves are kept under (`github.ref`).
    ref: []const u8,
    /// Where its restores look after `ref`, in order: the base branch, the default branch.
    restore_refs: []const []const u8 = &.{},
};

const Upload = struct {
    id: u64,
    /// The entry's directory name (`entryName`).
    name: []const u8,
    path: []const u8,
    key: []const u8,
    version: []const u8,
};

const Ticket = struct {
    id: [32]u8,
    path: []const u8,
};

/// A registered job: what it was registered with, and its uploads and tickets.
pub const Job = struct {
    arena_state: std.heap.ArenaAllocator,
    digest: [Sha256.digest_length]u8,
    /// `<store>/volumes/<owner>/<repository>/<scope>/actions-cache`.
    dir: []const u8,
    /// The volume key of its entries, without the entry's name.
    key: [4][]const u8,
    /// Its own ref first, then where its restores fall back to.
    refs: []const []const u8,
    uploads: std.ArrayList(Upload) = .empty,
    tickets: std.ArrayList(Ticket) = .empty,
};

/// A job as a request sees it: copied out under the lock, so it may end meanwhile.
const View = struct {
    digest: [Sha256.digest_length]u8,
    dir: []const u8,
    key: [4][]const u8,
    refs: []const []const u8,
};

pub const Server = struct {
    gpa: Allocator,
    io: Io,
    /// The native store.
    store: []const u8,
    limits: Limits,
    listener: Io.net.Server,
    listen_addr: [4]u8,
    port: u16,
    /// `http://<address>:<port>/`, as the jobs reach it: their `ACTIONS_CACHE_URL`.
    url: []const u8,
    thread: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    connections: std.atomic.Value(u32) = .init(0),
    mu: Io.Mutex = .init,
    jobs: std.ArrayList(*Job) = .empty,
    next_id: u64 = 1,
    /// The last entry's `created_ms`: the next one is stamped after it even within the same
    /// millisecond, so "the newest first" never comes down to a tie.
    last_created_ms: i64 = 0,

    /// Listens on `listen` (a port the kernel picks) and serves until `stop`. `advertise` is the
    /// address the jobs reach it at.
    pub fn start(gpa: Allocator, io: Io, store: []const u8, listen: [4]u8, advertise: [4]u8, limits: Limits) !*Server {
        const s = try gpa.create(Server);
        errdefer gpa.destroy(s);
        const addr: Io.net.IpAddress = .{ .ip4 = .{ .bytes = listen, .port = 0 } };
        var listener = try addr.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const port = listener.socket.address.getPort();
        const store_copy = try gpa.dupe(u8, store);
        errdefer gpa.free(store_copy);
        const url = try std.fmt.allocPrint(gpa, "http://{d}.{d}.{d}.{d}:{d}/", .{ advertise[0], advertise[1], advertise[2], advertise[3], port });
        errdefer gpa.free(url);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .store = store_copy,
            .limits = limits,
            .listener = listener,
            .listen_addr = listen,
            .port = port,
            .url = url,
        };
        s.thread = try std.Thread.spawn(.{}, acceptLoop, .{s});
        return s;
    }

    /// Stops listening, ends the connections and forgets every job (tests: the process's own
    /// server lives as long as the process).
    pub fn stop(s: *Server) void {
        s.stopping.store(true, .release);
        const addr: Io.net.IpAddress = .{ .ip4 = .{ .bytes = s.listen_addr, .port = s.port } };
        if (addr.connect(s.io, .{ .mode = .stream })) |conn| conn.close(s.io) else |_| {}
        s.thread.join();
        s.listener.deinit(s.io);
        for (s.jobs.items) |j| s.freeJob(j);
        s.jobs.deinit(s.gpa);
        s.gpa.free(s.url);
        s.gpa.free(s.store);
        s.gpa.destroy(s);
    }

    /// Lets the job whose runtime token is `r.token` save and restore, in its scope, until
    /// `unregister`.
    pub fn register(s: *Server, r: Registration) !*Job {
        if (r.token.len == 0) return error.NoToken;
        const slash = std.mem.indexOfScalar(u8, r.repository, '/') orelse return error.NoRepository;
        const j = try s.gpa.create(Job);
        errdefer s.gpa.destroy(j);
        j.* = .{ .arena_state = .init(s.gpa), .digest = undefined, .dir = "", .key = undefined, .refs = &.{} };
        errdefer j.arena_state.deinit();
        const a = j.arena_state.allocator();
        Sha256.hash(r.token, &j.digest, .{});
        j.key = .{
            try volumes.component(a, r.repository[0..slash]),
            try volumes.component(a, r.repository[slash + 1 ..]),
            try volumes.component(a, r.scope),
            part,
        };
        j.dir = try std.fmt.allocPrint(a, "{s}/volumes/{s}/{s}/{s}/{s}", .{ s.store, j.key[0], j.key[1], j.key[2], j.key[3] });
        var refs: std.ArrayList([]const u8) = .empty;
        try refs.append(a, try a.dupe(u8, r.ref));
        for (r.restore_refs) |ref| {
            if (ref.len == 0) continue;
            for (refs.items) |have| {
                if (std.mem.eql(u8, have, ref)) break;
            } else try refs.append(a, try a.dupe(u8, ref));
        }
        j.refs = refs.items;
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        try s.jobs.append(s.gpa, j);
        return j;
    }

    /// The job has ended: its token opens nothing from now, its tickets are void, and what it was
    /// still uploading is removed.
    pub fn unregister(s: *Server, j: *Job) void {
        s.mu.lockUncancelable(s.io);
        for (s.jobs.items, 0..) |have, i| if (have == j) {
            _ = s.jobs.swapRemove(i);
            break;
        };
        s.mu.unlock(s.io);
        s.freeJob(j);
    }

    fn freeJob(s: *Server, j: *Job) void {
        for (j.uploads.items) |u| remove(s.io, Io.Dir.cwd(), u.path);
        j.arena_state.deinit();
        s.gpa.destroy(j);
    }

    fn find(s: *Server, digest: [Sha256.digest_length]u8) ?*Job {
        for (s.jobs.items) |j| if (std.crypto.timing_safe.eql([Sha256.digest_length]u8, j.digest, digest)) return j;
        return null;
    }

    /// The job a request's `Authorization: Bearer <token>` names, copied into `a`.
    fn view(s: *Server, a: Allocator, authorization: []const u8) !?View {
        const bearer = "bearer ";
        if (authorization.len <= bearer.len or !std.ascii.eqlIgnoreCase(authorization[0..bearer.len], bearer)) return null;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(std.mem.trim(u8, authorization[bearer.len..], " "), &digest, .{});
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        const j = s.find(digest) orelse return null;
        const refs = try a.alloc([]const u8, j.refs.len);
        for (j.refs, refs) |r, *o| o.* = try a.dupe(u8, r);
        var key: [4][]const u8 = undefined;
        for (j.key, &key) |k, *o| o.* = try a.dupe(u8, k);
        return .{ .digest = digest, .dir = try a.dupe(u8, j.dir), .key = key, .refs = refs };
    }

    fn acceptLoop(s: *Server) void {
        var conns: Io.Group = .init;
        defer conns.cancel(s.io);
        while (true) {
            const stream = s.listener.accept(s.io) catch |e| switch (e) {
                error.Canceled => return,
                else => {
                    if (s.stopping.load(.acquire)) return;
                    continue;
                },
            };
            if (s.stopping.load(.acquire)) {
                stream.close(s.io);
                return;
            }
            if (s.connections.fetchAdd(1, .acq_rel) >= s.limits.max_connections) {
                _ = s.connections.fetchSub(1, .acq_rel);
                stream.close(s.io);
                continue;
            }
            conns.concurrent(s.io, connection, .{ s, stream }) catch {
                _ = s.connections.fetchSub(1, .acq_rel);
                stream.close(s.io);
            };
        }
    }

    /// One connection's requests, kept alive as the client keeps it.
    fn connection(s: *Server, stream: Io.net.Stream) void {
        defer _ = s.connections.fetchSub(1, .acq_rel);
        defer stream.close(s.io);
        var rb: [16 * 1024]u8 = undefined;
        var wb: [16 * 1024]u8 = undefined;
        var r = stream.reader(s.io, &rb);
        var w = stream.writer(s.io, &wb);
        var server = std.http.Server.init(&r.interface, &w.interface);
        while (true) {
            var req = server.receiveHead() catch return;
            var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
            defer arena_state.deinit();
            s.handle(arena_state.allocator(), &req) catch return;
            // A chunk's answer closes the connection (`answerChunk`).
            if (!req.head.keep_alive or req.head.method == .PATCH) return;
        }
    }

    fn handle(s: *Server, a: Allocator, req: *std.http.Server.Request) !void {
        const method = req.head.method;
        const target = try a.dupe(u8, req.head.target);
        var authorization: []const u8 = "";
        var content_range: []const u8 = "";
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) authorization = try a.dupe(u8, h.value);
            if (std.ascii.eqlIgnoreCase(h.name, "content-range")) content_range = try a.dupe(u8, h.value);
        }
        const q = std.mem.indexOfScalar(u8, target, '?');
        const path = if (q) |i| target[0..i] else target;
        const query = if (q) |i| target[i + 1 ..] else "";
        const prefix = "/" ++ api;
        if (!std.mem.startsWith(u8, path, prefix)) return answer(req, .not_found, "{\"message\":\"not found\"}");
        const rest = path[prefix.len..];

        if (method == .GET and std.mem.startsWith(u8, rest, "artifacts/"))
            return s.download(req, rest["artifacts/".len..]);
        const v = (try s.view(a, authorization)) orelse
            return answer(req, .unauthorized, "{\"message\":\"no job of this runner has this token\"}");
        if (method == .GET and std.mem.eql(u8, rest, "cache")) return s.lookup(a, req, v, query);
        if (method == .POST and std.mem.eql(u8, rest, "caches")) return s.reserve(a, req, v);
        if (std.mem.startsWith(u8, rest, "caches/")) {
            const id = std.fmt.parseInt(u64, rest["caches/".len..], 10) catch
                return answer(req, .bad_request, "{\"message\":\"no such upload\"}");
            if (method == .PATCH) return s.chunk(req, v, id, content_range);
            if (method == .POST) return s.commit(a, req, v, id);
        }
        return answer(req, .not_found, "{\"message\":\"not found\"}");
    }

    fn lookup(s: *Server, a: Allocator, req: *std.http.Server.Request, v: View, query: []const u8) !void {
        const keys_text = try h2.percentDecode(a, param(query, "keys") orelse "");
        const version = try h2.percentDecode(a, param(query, "version") orelse "");
        if (keys_text.len == 0 or version.len == 0)
            return answer(req, .bad_request, "{\"message\":\"keys and version are required\"}");
        var keys: std.ArrayList([]const u8) = .empty;
        var split = std.mem.splitScalar(u8, keys_text, ',');
        while (split.next()) |k| if (k.len > 0) try keys.append(a, k);
        if (keys.items.len == 0) return answer(req, .bad_request, "{\"message\":\"keys and version are required\"}");
        const entries = try list(a, s.io, v.dir, s.limits.max_entries);
        const hit = pick(entries, v.refs, keys.items, version) orelse return answer(req, .no_content, "");
        // A restore is a use: the eviction goes by the lock's mtime.
        touch(a, s.io, hit.dir);
        var raw: [16]u8 = undefined;
        s.io.random(&raw);
        const ticket: Ticket = .{ .id = std.fmt.bytesToHex(raw, .lower), .path = undefined };
        {
            s.mu.lockUncancelable(s.io);
            defer s.mu.unlock(s.io);
            const j = s.find(v.digest) orelse return answer(req, .unauthorized, "{\"message\":\"the job has ended\"}");
            const ja = j.arena_state.allocator();
            if (j.tickets.items.len >= s.limits.max_tickets) _ = j.tickets.orderedRemove(0);
            var t = ticket;
            t.path = try std.fmt.allocPrint(ja, "{s}/{s}", .{ hit.dir, archive_name });
            try j.tickets.append(ja, t);
        }
        const body = try std.json.Stringify.valueAlloc(a, .{
            .cacheKey = hit.key,
            .scope = hit.ref,
            .cacheVersion = hit.version,
            .creationTime = hit.created_ms,
            .archiveLocation = try std.fmt.allocPrint(a, "{s}{s}artifacts/{s}", .{ s.url, api, &ticket.id }),
        }, .{});
        return answer(req, .ok, body);
    }

    fn reserve(s: *Server, a: Allocator, req: *std.http.Server.Request, v: View) !void {
        const Body = struct { key: []const u8 = "", version: []const u8 = "", cacheSize: ?u64 = null };
        const text = try readBody(a, req, 64 * 1024) orelse return answer(req, .bad_request, "{\"message\":\"bad body\"}");
        const b = std.json.parseFromSliceLeaky(Body, a, text, .{ .ignore_unknown_fields = true }) catch
            return answer(req, .bad_request, "{\"message\":\"bad body\"}");
        if (b.key.len == 0 or b.key.len > 512 or b.version.len == 0 or b.version.len > 512 or
            std.mem.indexOfScalar(u8, b.key, ',') != null)
            return answer(req, .bad_request, "{\"message\":\"a key of 1 to 512 characters, no comma, and a version are required\"}");
        if (b.cacheSize) |size| if (size > s.limits.max_entry_bytes)
            return answer(req, .bad_request, try std.fmt.allocPrint(a, "{{\"message\":\"the cache is over this runner's {d} bytes\"}}", .{s.limits.max_entry_bytes}));
        const name = entryName(v.refs[0], b.version, b.key);
        const entry = try std.fmt.allocPrint(a, "{s}/{s}", .{ v.dir, &name });
        if (exists(s.io, try std.fmt.allocPrint(a, "{s}/{s}", .{ entry, meta_name })))
            return answer(req, .conflict, "{\"message\":\"Cache already exists.\"}");
        try makeDirs(a, s.io, s.store, v.dir);
        var raw: [16]u8 = undefined;
        s.io.random(&raw);
        const upload = try std.fmt.allocPrint(a, "{s}/" ++ upload_prefix ++ "{s}", .{ v.dir, &std.fmt.bytesToHex(raw, .lower) });
        const id = id: {
            s.mu.lockUncancelable(s.io);
            defer s.mu.unlock(s.io);
            const j = s.find(v.digest) orelse return answer(req, .unauthorized, "{\"message\":\"the job has ended\"}");
            for (j.uploads.items) |u| if (std.mem.eql(u8, u.name, &name))
                return answer(req, .conflict, "{\"message\":\"Cache is being created.\"}");
            if (j.uploads.items.len >= s.limits.max_uploads)
                return answer(req, .too_many_requests, "{\"message\":\"too many uploads\"}");
            const f = Io.Dir.cwd().createFile(s.io, upload, .{ .exclusive = true }) catch
                return answer(req, .internal_server_error, "{\"message\":\"the upload could not be made\"}");
            f.close(s.io);
            const ja = j.arena_state.allocator();
            const id = s.next_id;
            s.next_id += 1;
            try j.uploads.append(ja, .{
                .id = id,
                .name = try ja.dupe(u8, &name),
                .path = try ja.dupe(u8, upload),
                .key = try ja.dupe(u8, b.key),
                .version = try ja.dupe(u8, b.version),
            });
            break :id id;
        };
        return answer(req, .ok, try std.fmt.allocPrint(a, "{{\"cacheId\":{d}}}", .{id}));
    }

    /// The upload `id` of the job `v`, copied out.
    fn uploadOf(s: *Server, a: Allocator, v: View, id: u64, take: bool) !?Upload {
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        const j = s.find(v.digest) orelse return null;
        for (j.uploads.items, 0..) |u, i| if (u.id == id) {
            const out: Upload = .{
                .id = u.id,
                .name = try a.dupe(u8, u.name),
                .path = try a.dupe(u8, u.path),
                .key = try a.dupe(u8, u.key),
                .version = try a.dupe(u8, u.version),
            };
            if (take) _ = j.uploads.swapRemove(i);
            return out;
        };
        return null;
    }

    fn chunk(s: *Server, req: *std.http.Server.Request, v: View, id: u64, content_range: []const u8) !void {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const up = (try s.uploadOf(arena_state.allocator(), v, id, false)) orelse
            return answerChunk(req, .not_found);
        const range = parseRange(content_range) orelse
            return answerChunk(req, .bad_request);
        if (range.end >= s.limits.max_entry_bytes)
            return answerChunk(req, .bad_request);
        const f = Io.Dir.cwd().openFile(s.io, up.path, .{ .mode = .write_only }) catch
            return answerChunk(req, .not_found);
        defer f.close(s.io);
        var body_buf: [64 * 1024]u8 = undefined;
        const br = req.readerExpectContinue(&body_buf) catch return error.BadRequest;
        var data: [64 * 1024]u8 = undefined;
        var at = range.start;
        const want = range.end - range.start + 1;
        while (true) {
            const n = br.readSliceShort(&data) catch return error.BadRequest;
            if (n == 0) break;
            if (at - range.start + n > want) return answerChunk(req, .bad_request);
            f.writePositionalAll(s.io, data[0..n], at) catch |e| {
                if (disk.isNoRoom(e)) logfmt.warn("cache_save_no_room", "err={t} detail={f}", .{
                    e, logfmt.q(disk.noRoom(arena_state.allocator(), up.path, e)),
                });
                return answerChunk(req, .internal_server_error);
            };
            // Into the store: its floor is looked at every so often (`disk.grew`).
            disk.grew(n);
            at += n;
        }
        if (at - range.start != want) return answerChunk(req, .bad_request);
        return answerChunk(req, .no_content);
    }

    fn commit(s: *Server, a: Allocator, req: *std.http.Server.Request, v: View, id: u64) !void {
        const Body = struct { size: ?u64 = null };
        const text = try readBody(a, req, 64 * 1024) orelse return answer(req, .bad_request, "{\"message\":\"bad body\"}");
        const b = std.json.parseFromSliceLeaky(Body, a, text, .{ .ignore_unknown_fields = true }) catch
            return answer(req, .bad_request, "{\"message\":\"bad body\"}");
        const up = (try s.uploadOf(a, v, id, true)) orelse return answer(req, .not_found, "{\"message\":\"no such upload\"}");
        // Whatever happens next, the upload is not left behind.
        defer remove(s.io, Io.Dir.cwd(), up.path);
        const st = Io.Dir.cwd().statFile(s.io, up.path, .{ .follow_symlinks = false }) catch
            return answer(req, .not_found, "{\"message\":\"no such upload\"}");
        if (b.size) |size| if (size != st.size)
            return answer(req, .bad_request, try std.fmt.allocPrint(a, "{{\"message\":\"{d} bytes were uploaded, not {d}\"}}", .{ st.size, size }));
        const meta = try std.json.Stringify.valueAlloc(a, Meta{
            .key = up.key,
            .version = up.version,
            .ref = v.refs[0],
            .created_ms = s.stamp(),
        }, .{});
        const key = [_][]const u8{ v.key[0], v.key[1], v.key[2], v.key[3], up.name };
        const vol = volumes.open(a, s.io, s.store, &key, .lease, null) catch |e| switch (e) {
            error.VolumeBusy => return answer(req, .conflict, "{\"message\":\"Cache is being created.\"}"),
            else => return answer(req, .internal_server_error, "{\"message\":\"the entry could not be made\"}"),
        };
        defer vol.release(s.io);
        const archive = try std.fmt.allocPrint(a, "{s}/{s}", .{ vol.dir, archive_name });
        Io.Dir.renameAbsolute(up.path, archive, s.io) catch
            return answer(req, .internal_server_error, "{\"message\":\"the entry could not be made\"}");
        const tmp = try std.fmt.allocPrint(a, "{s}/{s}.tmp", .{ vol.dir, meta_name });
        Io.Dir.cwd().writeFile(s.io, .{ .sub_path = tmp, .data = meta }) catch
            return answer(req, .internal_server_error, "{\"message\":\"the entry could not be made\"}");
        Io.Dir.renameAbsolute(tmp, try std.fmt.allocPrint(a, "{s}/{s}", .{ vol.dir, meta_name }), s.io) catch
            return answer(req, .internal_server_error, "{\"message\":\"the entry could not be made\"}");
        return answer(req, .ok, "{}");
    }

    /// A commit's `created_ms`: the clock's, or one after the last commit's if the clock has not moved
    /// past it.
    fn stamp(s: *Server) i64 {
        s.mu.lockUncancelable(s.io);
        defer s.mu.unlock(s.io);
        s.last_created_ms = @max(Io.Clock.real.now(s.io).toMilliseconds(), s.last_created_ms + 1);
        return s.last_created_ms;
    }

    fn download(s: *Server, req: *std.http.Server.Request, ticket: []const u8) !void {
        var path_buf: [Io.Dir.max_path_bytes]u8 = undefined;
        const path = path: {
            s.mu.lockUncancelable(s.io);
            defer s.mu.unlock(s.io);
            for (s.jobs.items) |j| for (j.tickets.items) |t| {
                if (ticket.len == t.id.len and std.crypto.timing_safe.eql([32]u8, t.id, ticket[0..32].*)) {
                    if (t.path.len > path_buf.len) break;
                    @memcpy(path_buf[0..t.path.len], t.path);
                    break :path path_buf[0..t.path.len];
                }
            };
            return answer(req, .not_found, "{\"message\":\"no such archive\"}");
        };
        const f = Io.Dir.cwd().openFile(s.io, path, .{}) catch return answer(req, .not_found, "{\"message\":\"the entry is gone\"}");
        defer f.close(s.io);
        const len = f.length(s.io) catch return answer(req, .not_found, "{\"message\":\"the entry is gone\"}");
        var out_buf: [64 * 1024]u8 = undefined;
        var bw = try req.respondStreaming(&out_buf, .{
            .content_length = len,
            .respond_options = .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/octet-stream" }} },
        });
        var data: [64 * 1024]u8 = undefined;
        var at: u64 = 0;
        while (at < len) {
            const n = f.readPositional(s.io, &.{&data}, at) catch return error.ReadFailed;
            if (n == 0) return error.ReadFailed;
            try bw.writer.writeAll(data[0..n]);
            at += n;
        }
        try bw.end();
    }
};

fn answer(req: *std.http.Server.Request, status: std.http.Status, body: []const u8) !void {
    try req.respond(body, .{
        .status = status,
        .extra_headers = if (body.len > 0) &.{.{ .name = "content-type", .value = "application/json" }} else &.{},
    });
}

/// The answer to a chunk: a status, no body, and the connection closed. The toolkit sends a chunk
/// with `sendStream` and never reads what comes back, and Node holds a connection whose answer
/// has not been read: with a body left unread on a kept-alive connection, the action's process
/// would never exit (GitHub's storage answers 201 with nothing, as here).
fn answerChunk(req: *std.http.Server.Request, status: std.http.Status) !void {
    try req.respond("", .{ .status = status, .keep_alive = false });
}

/// A request's JSON body, at most `max` bytes, or null.
fn readBody(a: Allocator, req: *std.http.Server.Request, max: usize) !?[]const u8 {
    var buf: [4096]u8 = undefined;
    const br = req.readerExpectContinue(&buf) catch return null;
    return br.allocRemaining(a, .limited(max)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// A query's `name`, as sent.
fn param(query: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        if (std.mem.eql(u8, kv[0..eq], name)) return kv[eq + 1 ..];
    }
    return null;
}

const Range = struct { start: u64, end: u64 };

/// `bytes <start>-<end>/*`, the toolkit's Content-Range of a chunk.
fn parseRange(text: []const u8) ?Range {
    const t = std.mem.trim(u8, text, " ");
    if (!std.mem.startsWith(u8, t, "bytes ")) return null;
    const rest = t["bytes ".len..];
    const dash = std.mem.indexOfScalar(u8, rest, '-') orelse return null;
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    if (slash < dash) return null;
    const start = std.fmt.parseInt(u64, rest[0..dash], 10) catch return null;
    const end = std.fmt.parseInt(u64, rest[dash + 1 .. slash], 10) catch return null;
    if (end < start) return null;
    return .{ .start = start, .end = end };
}

/// An entry's directory name: its ref, version and key, hashed.
pub fn entryName(ref: []const u8, version: []const u8, key: []const u8) [40]u8 {
    var h = Sha256.init(.{});
    h.update(ref);
    h.update(&.{0});
    h.update(version);
    h.update(&.{0});
    h.update(key);
    const d = h.finalResult();
    return std.fmt.bytesToHex(d[0..20].*, .lower);
}

/// What the runner keeps beside an entry's archive.
pub const Meta = struct {
    key: []const u8,
    version: []const u8,
    ref: []const u8,
    created_ms: i64,
};

/// An entry found in a scope.
pub const Entry = struct {
    dir: []const u8,
    key: []const u8,
    version: []const u8,
    ref: []const u8,
    created_ms: i64,
};

/// The entries of the scope at `dir`: committed ones, each with its meta, at most `max`. Uploads a
/// day old (a runner that died with them) are removed on the way.
pub fn list(a: Allocator, io: Io, dir: []const u8, max: usize) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = false }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (out.items.len >= max) break;
        if (std.mem.startsWith(u8, e.name, upload_prefix)) {
            const st = d.statFile(io, e.name, .{ .follow_symlinks = false }) catch continue;
            const now_ns = Io.Clock.real.now(io).nanoseconds;
            if (now_ns - st.mtime.nanoseconds > std.time.ns_per_day) remove(io, d, e.name);
            continue;
        }
        if (e.kind != .directory or e.name.len != 40) continue;
        const text = d.readFileAlloc(io, try std.fmt.allocPrint(a, "{s}/{s}", .{ e.name, meta_name }), a, .limited(8 * 1024)) catch continue;
        const m = std.json.parseFromSliceLeaky(Meta, a, text, .{ .ignore_unknown_fields = true }) catch continue;
        try out.append(a, .{
            .dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, e.name }),
            .key = m.key,
            .version = m.version,
            .ref = m.ref,
            .created_ms = m.created_ms,
        });
    }
    return out.items;
}

/// The entry a restore of `keys` at `version` gets, as GitHub picks it: for each of `refs` in
/// order, `keys[0]` exactly, else each key in order as a prefix, the newest entry first.
pub fn pick(entries: []const Entry, refs: []const []const u8, keys: []const []const u8, version: []const u8) ?Entry {
    if (keys.len == 0) return null;
    for (refs) |ref| {
        for (entries) |e| if (std.mem.eql(u8, e.ref, ref) and std.mem.eql(u8, e.version, version) and
            std.mem.eql(u8, e.key, keys[0])) return e;
        for (keys) |k| {
            var best: ?Entry = null;
            for (entries) |e| {
                if (!std.mem.eql(u8, e.ref, ref) or !std.mem.eql(u8, e.version, version)) continue;
                if (!std.mem.startsWith(u8, e.key, k)) continue;
                if (best == null or e.created_ms > best.?.created_ms) best = e;
            }
            if (best) |b| return b;
        }
    }
    return null;
}

/// `path` removed; one that is not there is no matter.
fn remove(io: Io, dir: Io.Dir, path: []const u8) void {
    dir.deleteFile(io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => logfmt.warn("cache_file_not_removed", "path={f} err={t}", .{ logfmt.q(path), e }),
    };
}

fn exists(io: Io, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// The scope's directory, made as `volumes.open` makes a volume's parents: under `volumes/`, which
/// only the runner's user may look in.
fn makeDirs(a: Allocator, io: Io, store: []const u8, dir: []const u8) !void {
    const root = try std.fmt.allocPrint(a, "{s}/volumes", .{store});
    try Io.Dir.cwd().createDirPath(io, root);
    _ = linux.chmod(try a.dupeSentinel(u8, root, 0), 0o700);
    try Io.Dir.cwd().createDirPath(io, dir);
}

/// The entry's lock stamped as used now, for the eviction's order.
fn touch(a: Allocator, io: Io, dir: []const u8) void {
    const lock = std.fmt.allocPrint(a, "{s}.lock", .{dir}) catch return;
    const f = Io.Dir.cwd().openFile(io, lock, .{ .mode = .read_write }) catch return;
    defer f.close(io);
    f.setTimestampsNow(io) catch |e| std.log.debug("actions cache: {s}: {s}", .{ lock, @errorName(e) });
}

var process_server: ?*Server = null;
var process_mu: std.atomic.Mutex = .unlocked;

/// The process's server, started by the first job that needs it and serving until the process
/// ends. On a root runner it listens on the bridge's address (`subnet`'s gateway, made now if no
/// job has made it yet), and the jobs' rules open its port there and nothing else of the host's
/// (`net.allow`, as for an instance on the host's loopback). Rootless, a job is on the host's
/// network, and it listens on the loopback. It lives as long as the process, so it allocates from
/// the process's own heap, not from the caller's (a test's leak check would take it for a leak).
pub fn shared(io: Io, store: []const u8, subnet: net.Subnet, limits: Limits) !*Server {
    const gpa = std.heap.smp_allocator;
    while (!process_mu.tryLock()) std.atomic.spinLoopHint();
    defer process_mu.unlock();
    if (process_server) |s| return s;
    const loopback: [4]u8 = .{ 127, 0, 0, 1 };
    const s = if (linux.geteuid() == 0) root: {
        var sock = try net.Socket.open();
        defer sock.close();
        try sock.ensureBridge(subnet);
        const g = subnet.gateway();
        const s = try Server.start(gpa, io, store, g, g, limits);
        // A loopback address opens the port at the bridge's address (`nft.reachRules`).
        if (!net.allow(.{ .addr = loopback, .port = s.port })) {
            s.stop();
            return error.TooManyInstances;
        }
        break :root s;
    } else try Server.start(gpa, io, store, loopback, loopback, limits);
    process_server = s;
    return s;
}

const testing = std.testing;

/// A test's server on the loopback, its store in a directory of the test's.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    tmp: testing.TmpDir,
    store: []const u8,
    s: *Server,

    fn init(f: *Fixture) !void {
        f.arena = .init(testing.allocator);
        f.tmp = testing.tmpDir(.{});
        f.store = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        const lo: [4]u8 = .{ 127, 0, 0, 1 };
        f.s = try Server.start(testing.allocator, testing.io, f.store, lo, lo, .{ .max_entry_bytes = 1024 });
    }

    fn deinit(f: *Fixture) void {
        f.s.stop();
        f.tmp.cleanup();
        f.arena.deinit();
    }

    const Response = struct { status: u16, body: []const u8 };

    /// One request on a connection of its own, as the toolkit's client may send it.
    fn call(f: *Fixture, method: []const u8, target: []const u8, token: ?[]const u8, extra: []const u8, body: []const u8) !Response {
        const a = f.arena.allocator();
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(f.s.port) };
        const conn = try addr.connect(testing.io, .{ .mode = .stream });
        defer conn.close(testing.io);
        var wb: [4096]u8 = undefined;
        var w = conn.writer(testing.io, &wb);
        try w.interface.print("{s} {s} HTTP/1.1\r\nHost: t\r\nConnection: close\r\n{s}", .{ method, target, extra });
        if (token) |t| try w.interface.print("Authorization: Bearer {s}\r\n", .{t});
        try w.interface.print("Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        try w.interface.flush();
        var rb: [4096]u8 = undefined;
        var r = conn.reader(testing.io, &rb);
        const all = try r.interface.allocRemaining(a, .limited(1024 * 1024));
        const head_end = std.mem.indexOf(u8, all, "\r\n\r\n") orelse return error.NoHead;
        const status = try std.fmt.parseInt(u16, all[9..12], 10);
        return .{ .status = status, .body = all[head_end + 4 ..] };
    }

    /// A save of `content` under `key` by the job with `token`: reserve, two chunks, commit.
    fn save(f: *Fixture, token: []const u8, key: []const u8, content: []const u8) !u16 {
        const a = f.arena.allocator();
        const reserved = try f.call("POST", "/_apis/artifactcache/caches", token, "", try std.fmt.allocPrint(a, "{{\"key\":\"{s}\",\"version\":\"v1\",\"cacheSize\":{d}}}", .{ key, content.len }));
        if (reserved.status != 200) return reserved.status;
        const R = struct { cacheId: u64 };
        const id = (try std.json.parseFromSliceLeaky(R, a, reserved.body, .{})).cacheId;
        const target = try std.fmt.allocPrint(a, "/_apis/artifactcache/caches/{d}", .{id});
        const half = content.len / 2;
        // The second half first: the toolkit sends its chunks at once, in any order.
        for ([_][2]usize{ .{ half, content.len }, .{ 0, half } }) |c| {
            if (c[1] == c[0]) continue;
            const range = try std.fmt.allocPrint(a, "Content-Range: bytes {d}-{d}/*\r\n", .{ c[0], c[1] - 1 });
            const sent = try f.call("PATCH", target, token, range, content[c[0]..c[1]]);
            if (sent.status != 204) return sent.status;
        }
        const done = try f.call("POST", target, token, "", try std.fmt.allocPrint(a, "{{\"size\":{d}}}", .{content.len}));
        return done.status;
    }

    const Hit = struct { key: []const u8, content: []const u8 };

    /// A restore of `keys` by the job with `token`: the entry's key and archive, or null on a miss.
    fn restore(f: *Fixture, token: []const u8, keys: []const u8, version: []const u8) !?Hit {
        const a = f.arena.allocator();
        const found = try f.call("GET", try std.fmt.allocPrint(a, "/_apis/artifactcache/cache?keys={s}&version={s}", .{ keys, version }), token, "", "");
        if (found.status == 204) return null;
        try testing.expectEqual(@as(u16, 200), found.status);
        const R = struct { cacheKey: []const u8, archiveLocation: []const u8 };
        const r = try std.json.parseFromSliceLeaky(R, a, found.body, .{ .ignore_unknown_fields = true });
        try testing.expect(std.mem.startsWith(u8, r.archiveLocation, f.s.url));
        const got = try f.call("GET", try std.fmt.allocPrint(a, "/{s}", .{r.archiveLocation[f.s.url.len..]}), null, "", "");
        try testing.expectEqual(@as(u16, 200), got.status);
        return .{ .key = r.cacheKey, .content = got.body };
    }
};

test "actions cache: a save is restored by the key, by a restore key's prefix, the newest first; a miss is 204; an entry is written once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const main = try f.s.register(.{ .token = "tok-main", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(main);

    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "deps-linux-1", "first archive"));
    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "deps-linux-2", "second archive"));

    const exact = (try f.restore("tok-main", "deps-linux-1", "v1")).?;
    try testing.expectEqualStrings("deps-linux-1", exact.key);
    try testing.expectEqualStrings("first archive", exact.content);
    // The key itself misses, a restore key matches as a prefix, and the newest entry of it wins.
    const prefix = (try f.restore("tok-main", "deps-mac-9,deps-linux-", "v1")).?;
    try testing.expectEqualStrings("deps-linux-2", prefix.key);
    try testing.expectEqualStrings("second archive", prefix.content);
    // Percent-encoded as the toolkit sends it.
    try testing.expectEqualStrings("deps-linux-1", (try f.restore("tok-main", "nope%2Cdeps-linux-1", "v1")).?.key);
    try testing.expect(try f.restore("tok-main", "deps-mac-9", "v1") == null);
    // Another version (other paths, another compression) is another cache.
    try testing.expect(try f.restore("tok-main", "deps-linux-1", "v2") == null);
    // Saved once: a second save of the key is refused, as GitHub refuses it.
    try testing.expectEqual(@as(u16, 409), try f.save("tok-main", "deps-linux-1", "other"));
    // Too big for this runner: refused at the reserve.
    try testing.expectEqual(@as(u16, 400), try f.save("tok-main", "big", &@as([1025]u8, @splat('x'))));
}

test "actions cache: entries are kept apart by trust scope and ref, and restores fall back to the base and default branches" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const main = try f.s.register(.{ .token = "tok-main", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(main);
    // A fork's pull request: the untrusted scope, falling back to the base branch as GitHub's does.
    const fork = try f.s.register(.{
        .token = "tok-fork",
        .repository = "o/r",
        .scope = "untrusted",
        .ref = "refs/pull/7/head",
        .restore_refs = &.{ "refs/heads/main", "refs/heads/main" },
    });
    defer f.s.unregister(fork);
    const feature = try f.s.register(.{
        .token = "tok-feature",
        .repository = "o/r",
        .scope = "repo",
        .ref = "refs/heads/feature",
        .restore_refs = &.{ "", "refs/heads/main" },
    });
    defer f.s.unregister(feature);
    const other_repo = try f.s.register(.{ .token = "tok-other", .repository = "o/other", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(other_repo);

    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "build-1", "trusted"));
    // What the fork saves under the key the repository's jobs use is its own.
    try testing.expectEqual(@as(u16, 200), try f.save("tok-fork", "build-1", "poison"));
    try testing.expectEqual(@as(u16, 200), try f.save("tok-fork", "fork-only", "poison"));
    try testing.expectEqualStrings("trusted", (try f.restore("tok-main", "build-1", "v1")).?.content);
    try testing.expect(try f.restore("tok-main", "fork-only", "v1") == null);
    try testing.expectEqualStrings("poison", (try f.restore("tok-fork", "build-1", "v1")).?.content);
    // Nor does the fork read what the repository's trusted jobs saved, its base branch's included.
    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "main-only", "trusted"));
    try testing.expect(try f.restore("tok-fork", "main-only", "v1") == null);

    // A branch restores the default branch's entry, and its own save is not the default branch's.
    try testing.expectEqualStrings("trusted", (try f.restore("tok-feature", "build-1", "v1")).?.content);
    try testing.expectEqual(@as(u16, 200), try f.save("tok-feature", "build-2", "feature"));
    try testing.expectEqualStrings("feature", (try f.restore("tok-feature", "build-", "v1")).?.content);
    try testing.expectEqualStrings("trusted", (try f.restore("tok-main", "build-", "v1")).?.content);
    // Another repository sees none of it.
    try testing.expect(try f.restore("tok-other", "build-", "v1") == null);

    // Each entry is a cache volume of its scope, with its lock beside it, for the eviction.
    const a = f.arena.allocator();
    const name = entryName("refs/pull/7/head", "v1", "fork-only");
    try testing.expect(exists(testing.io, try std.fmt.allocPrint(a, "{s}/volumes/o/r/untrusted/" ++ part ++ "/{s}.lock", .{ f.store, &name })));
}

test "actions cache: a request with no job's token is refused, and a job that ended opens nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const j = try f.s.register(.{ .token = "tok-a", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    try testing.expectEqual(@as(u16, 200), try f.save("tok-a", "k", "data"));
    try testing.expectEqual(@as(u16, 401), (try f.call("GET", "/_apis/artifactcache/cache?keys=k&version=v1", null, "", "")).status);
    try testing.expectEqual(@as(u16, 401), (try f.call("GET", "/_apis/artifactcache/cache?keys=k&version=v1", "tok-b", "", "")).status);
    try testing.expectEqual(@as(u16, 404), (try f.call("GET", "/_apis/artifactcache/artifacts/0123456789abcdef0123456789abcdef", null, "", "")).status);
    try testing.expectEqual(@as(u16, 404), (try f.call("GET", "/elsewhere", "tok-a", "", "")).status);
    // A ticket from a lookup, then the job ends: neither the token nor the ticket opens anything.
    const a = f.arena.allocator();
    const found = try f.call("GET", "/_apis/artifactcache/cache?keys=k&version=v1", "tok-a", "", "");
    try testing.expectEqual(@as(u16, 200), found.status);
    const R = struct { archiveLocation: []const u8 };
    const loc = (try std.json.parseFromSliceLeaky(R, a, found.body, .{ .ignore_unknown_fields = true })).archiveLocation;
    // An upload left unfinished is removed with the job.
    const reserved = try f.call("POST", "/_apis/artifactcache/caches", "tok-a", "", "{\"key\":\"half\",\"version\":\"v1\"}");
    try testing.expectEqual(@as(u16, 200), reserved.status);
    f.s.unregister(j);
    try testing.expectEqual(@as(u16, 401), (try f.call("GET", "/_apis/artifactcache/cache?keys=k&version=v1", "tok-a", "", "")).status);
    try testing.expectEqual(@as(u16, 404), (try f.call("GET", try std.fmt.allocPrint(a, "/{s}", .{loc[f.s.url.len..]}), null, "", "")).status);
    const listed = try list(a, testing.io, try std.fmt.allocPrint(a, "{s}/volumes/o/r/repo/" ++ part, .{f.store}), 100);
    try testing.expectEqual(@as(usize, 1), listed.len);
    var d = try Io.Dir.cwd().openDir(testing.io, try std.fmt.allocPrint(a, "{s}/volumes/o/r/repo/" ++ part, .{f.store}), .{ .iterate = true });
    defer d.close(testing.io);
    var it = d.iterate();
    while (try it.next(testing.io)) |e| try testing.expect(!std.mem.startsWith(u8, e.name, upload_prefix));
}

test "actions cache: a chunk must fill its range, and a commit must have the reserved size" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const j = try f.s.register(.{ .token = "t", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(j);
    const a = f.arena.allocator();
    const reserved = try f.call("POST", "/_apis/artifactcache/caches", "t", "", "{\"key\":\"k\",\"version\":\"v1\",\"cacheSize\":4}");
    const R = struct { cacheId: u64 };
    const id = (try std.json.parseFromSliceLeaky(R, a, reserved.body, .{})).cacheId;
    const target = try std.fmt.allocPrint(a, "/_apis/artifactcache/caches/{d}", .{id});
    try testing.expectEqual(@as(u16, 400), (try f.call("PATCH", target, "t", "", "abcd")).status);
    try testing.expectEqual(@as(u16, 400), (try f.call("PATCH", target, "t", "Content-Range: bytes 0-9/*\r\n", "abcd")).status);
    try testing.expectEqual(@as(u16, 400), (try f.call("PATCH", target, "t", "Content-Range: bytes 0-1/*\r\n", "abcd")).status);
    try testing.expectEqual(@as(u16, 400), (try f.call("PATCH", target, "t", "Content-Range: bytes 0-2047/*\r\n", "abcd")).status);
    try testing.expectEqual(@as(u16, 204), (try f.call("PATCH", target, "t", "Content-Range: bytes 0-3/*\r\n", "abcd")).status);
    try testing.expectEqual(@as(u16, 400), (try f.call("POST", target, "t", "", "{\"size\":5}")).status);
    // The upload is gone with its failed commit: nothing was saved.
    try testing.expectEqual(@as(u16, 404), (try f.call("POST", target, "t", "", "{\"size\":4}")).status);
    try testing.expect(try f.restore("t", "k", "v1") == null);
}

test "actions cache: a chunk is answered with no body and the connection closed, though the client keeps it alive" {
    // actions/cache@v3 never reads a chunk's answer: a body left in a kept-alive connection held
    // its process for minutes after the save.
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const j = try f.s.register(.{ .token = "t", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(j);
    const a = f.arena.allocator();
    const reserved = try f.call("POST", "/_apis/artifactcache/caches", "t", "", "{\"key\":\"k\",\"version\":\"v1\"}");
    const R = struct { cacheId: u64 };
    const id = (try std.json.parseFromSliceLeaky(R, a, reserved.body, .{})).cacheId;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(f.s.port) };
    const conn = try addr.connect(testing.io, .{ .mode = .stream });
    defer conn.close(testing.io);
    var wb: [1024]u8 = undefined;
    var w = conn.writer(testing.io, &wb);
    try w.interface.print("PATCH /_apis/artifactcache/caches/{d} HTTP/1.1\r\nHost: t\r\nConnection: keep-alive\r\n" ++
        "Authorization: Bearer t\r\nContent-Range: bytes 0-3/*\r\nTransfer-Encoding: chunked\r\n\r\n4\r\nabcd\r\n0\r\n\r\n", .{id});
    try w.interface.flush();
    var rb: [1024]u8 = undefined;
    var r = conn.reader(testing.io, &rb);
    // Read to the end: the server closes it.
    const all = try r.interface.allocRemaining(a, .limited(4096));
    try testing.expect(std.mem.startsWith(u8, all, "HTTP/1.1 204 "));
    try testing.expect(std.ascii.findIgnoreCase(all, "connection: close\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, all, "\r\n\r\n"));
}

test "actions cache: Content-Range as the toolkit sends it" {
    try testing.expectEqual(Range{ .start = 0, .end = 33554431 }, parseRange("bytes 0-33554431/*").?);
    try testing.expectEqual(Range{ .start = 5, .end = 5 }, parseRange(" bytes 5-5/* ").?);
    try testing.expect(parseRange("bytes 5-4/*") == null);
    try testing.expect(parseRange("bytes 5/*") == null);
    try testing.expect(parseRange("items 0-1/*") == null);
}

test "actions cache: of two saves the clock cannot tell apart, the later is the newest" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const main = try f.s.register(.{ .token = "tok-main", .repository = "o/r", .scope = "repo", .ref = "refs/heads/main" });
    defer f.s.unregister(main);
    // A last commit a day ahead of the clock: neither save's clock reading is past it, as when
    // both land in one millisecond, so only the order of the commits can rank them.
    f.s.last_created_ms = Io.Clock.real.now(f.s.io).toMilliseconds() + std.time.ms_per_day;

    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "deps-linux-b", "first archive"));
    try testing.expectEqual(@as(u16, 200), try f.save("tok-main", "deps-linux-a", "second archive"));
    const newest = (try f.restore("tok-main", "deps-linux-", "v1")).?;
    try testing.expectEqualStrings("deps-linux-a", newest.key);
    try testing.expectEqualStrings("second archive", newest.content);
}
