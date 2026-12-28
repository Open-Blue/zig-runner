//! `docker volume` and a container's volumes through the job's Docker API (`docker_api.zig`, stage
//! 4 of docs/docker-api.md): `docker run -v data:/path`, `-v /path`, Compose's `volumes:`.
//!
//! A volume is a directory in the job's (`vol<n>`): it outlives the containers that use it, and
//! goes with the job, as every file of the job does. It is not the store's (`volumes.zig`, whose
//! named volumes outlive jobs): what a job's containers wrote is no other job's to read.
//!
//! A new volume is filled from the image of the first container that mounts it, as Docker fills
//! one: what the image has at the path, with its owners and modes, and the path's own. The runner
//! writes there, as the machine's root on a root runner, only then, before any container of the
//! job's has the directory (`Volume.used`): afterwards a process of the job could put a link in its
//! way.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const docker_containers = @import("docker_containers.zig");
const layer_view = @import("layer_view.zig");

const Label = docker_containers.Label;
const eql = docker_containers.eql;
const isZero = docker_containers.isZero;
const stringOf = docker_containers.stringOf;
const clean = docker_containers.clean;

/// The most volumes a job has at once.
pub const max_volumes = 256;
/// A create's body.
pub const max_body = 64 << 10;

/// What inspect says a volume is.
pub const what_it_is = "a directory of this job's, gone with it";

/// A volume of a container's, at `dst`.
pub const Mount = struct {
    /// "" for an anonymous one, until the container is made.
    volume: []const u8,
    dst: []const u8,
    read_only: bool = false,
    /// `nocopy`: a new volume is left empty.
    nocopy: bool = false,
    /// Made for its container alone (`-v /path`): it goes with `docker rm -v` and `--rm`.
    anonymous: bool = false,
};

pub const Volume = struct {
    arena: std.heap.ArenaAllocator,
    name: []const u8,
    labels: []const Label,
    created_ms: i64,
    /// Its directory, made when a container first starts with it.
    dir: []const u8,
    /// A container has had it: the runner writes in it no more.
    used: bool = false,
};

pub const Set = struct {
    list: std.ArrayList(*Volume) = .empty,
    next_n: u32 = 0,

    pub fn deinit(s: *Set, gpa: Allocator) void {
        for (s.list.items) |v| free(gpa, v);
        s.list.deinit(gpa);
    }

    pub fn free(gpa: Allocator, v: *Volume) void {
        v.arena.deinit();
        gpa.destroy(v);
    }

    pub fn find(s: *const Set, name: []const u8) ?*Volume {
        return for (s.list.items) |v| {
            if (eql(v.name, name)) break v;
        } else null;
    }

    /// The volume `name`, made if there is none: true when it was.
    pub fn ensure(s: *Set, gpa: Allocator, scratch: []const u8, name: []const u8, labels: []const Label, now_ms: i64) !bool {
        if (s.find(name) != null) return false;
        if (s.list.items.len >= max_volumes) return error.VolumesFull;
        const v = try gpa.create(Volume);
        errdefer gpa.destroy(v);
        v.* = .{ .arena = .init(gpa), .name = "", .labels = &.{}, .created_ms = now_ms, .dir = "" };
        errdefer v.arena.deinit();
        const a = v.arena.allocator();
        v.name = try a.dupe(u8, name);
        v.labels = try docker_containers.copyLabels(a, labels);
        // Its own number, never used again: a volume made as one of its name is being removed has
        // another directory.
        s.next_n += 1;
        v.dir = try std.fmt.allocPrint(a, "{s}/vol{d}", .{ scratch, s.next_n });
        try s.list.append(gpa, v);
        return true;
    }

    /// `name` out of the list, the caller's to `free` once its directory is removed.
    pub fn take(s: *Set, name: []const u8) ?*Volume {
        for (s.list.items, 0..) |v, i| if (eql(v.name, name)) return s.list.orderedRemove(i);
        return null;
    }
};

/// `POST /volumes/create`'s body, checked. "" is no name: one is made.
pub const Create = struct { name: []const u8 = "", labels: []const Label = &.{} };

pub const Parsed = union(enum) { ok: Create, refused: docker_containers.Refusal };

fn refuse(status: u16, message: []const u8) Parsed {
    return .{ .refused = .{ .status = status, .message = message } };
}

pub fn parseCreate(a: Allocator, body: []const u8) !Parsed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
        return refuse(400, "the volume's config is not JSON");
    if (root != .object) return refuse(400, "the volume's config is not a JSON object");
    var req: Create = .{};
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (eql(key, "Name")) {
            req.name = stringOf(v) orelse return refuse(400, "the volume's Name is not a string");
            if (req.name.len > 0) if (try badName(a, req.name)) |why| return refuse(400, why);
        } else if (eql(key, "Labels")) {
            req.labels = (try docker_containers.labelsOf(a, v)) orelse
                return refuse(400, "the volume's Labels are not an object of strings");
        } else if (eql(key, "Driver")) {
            const d = stringOf(v) orelse return refuse(400, "the volume's Driver is not a string");
            if (d.len > 0 and !eql(d, "local")) return refuse(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: " ++
                "the volume driver {s} (docker volume create -d); local is", .{try clean(a, d)}));
        } else if (eql(key, "DriverOpts")) {
            if (v == .null) continue;
            if (v != .object) return refuse(400, "the volume's DriverOpts are not an object");
            var opts = v.object.iterator();
            while (opts.next()) |o| return refuse(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: the volume " ++
                "option {s} (docker volume create -o): a volume is a directory of the job's", .{try clean(a, o.key_ptr.*)}));
        } else if (!isZero(v)) {
            return refuse(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: the volume's {s}", .{try clean(a, key)}));
        }
    }
    return .{ .ok = req };
}

/// Docker's reason to refuse `name` as a volume's, or null.
pub fn badName(a: Allocator, name: []const u8) !?[]const u8 {
    if (docker_containers.validName(name) and name[0] != '/') return null;
    return try std.fmt.allocPrint(a, "create {s}: \"{s}\" includes invalid characters for a local volume name, only " ++
        "\"[a-zA-Z0-9][a-zA-Z0-9_.-]\" are allowed. If you intended to pass a host directory, use absolute path", .{ try clean(a, name), try clean(a, name) });
}

/// What `prepare` needs of the runner and the container.
pub const Fill = struct {
    /// The container's image, top layer first; none leaves the volume empty (`nocopy`).
    layers: []const []const u8,
    opaque_xattr: [:0]const u8,
    /// Where the container mounts it.
    at: []const u8,
    /// The host id the job's root is, on a root runner; null rootless, where every file is the
    /// runner's own user's.
    id_base: ?u32,
};

/// The new volume directory `dir` made, and filled as Docker fills one. Before any container has
/// it (the file's comment). A failure leaves nothing there.
pub fn prepare(gpa: Allocator, io: std.Io, dir: []const u8, f: Fill) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.Io.Dir.cwd().createDir(io, dir, .default_dir);
    errdefer @import("Store.zig").removeTree(a, io, dir);
    var root = try std.Io.Dir.cwd().openDir(io, dir, .{ .follow_symlinks = false, .iterate = true });
    defer root.close(io);
    var own: struct { uid: u32 = 0, gid: u32 = 0, mode: u32 = 0o755 } = .{};
    if (f.layers.len > 0) {
        const view = (try layer_view.View.open(a, io, f.layers, "", f.opaque_xattr)) orelse return error.NoImage;
        defer view.close();
        // Through the image's links, as the mount is made where they lead.
        if (try view.resolve(f.at, true)) |e| if (e.kind == .dir) {
            try copyTree(view, io, e, root, f.id_base, 0);
            own = .{ .uid = e.uid, .gid = e.gid, .mode = e.mode };
        };
    }
    try setOwner(root.handle, "", own.uid, own.gid, own.mode, f.id_base);
}

const max_depth = 256;

fn copyTree(view: *layer_view.View, io: std.Io, dir: layer_view.Entry, to: std.Io.Dir, id_base: ?u32, depth: u32) !void {
    if (depth > max_depth) return error.TooDeep;
    // The view's descriptors are let go as the copy goes on: an image's tree may have more
    // directories than the runner may have files open.
    const before = view.fds.items.len;
    defer view.closeSince(before);
    const names = try view.names(dir);
    view.closeSince(before);
    for (names) |name| {
        defer view.closeSince(before);
        const e = (try view.child(dir, name)) orelse continue;
        const z = try view.arena.dupeSentinel(u8, name, 0);
        switch (e.kind) {
            .dir => {
                try to.createDir(io, name, .default_dir);
                var sub = try to.openDir(io, name, .{ .follow_symlinks = false, .iterate = true });
                defer sub.close(io);
                try copyTree(view, io, e, sub, id_base, depth + 1);
                try setOwner(sub.handle, "", e.uid, e.gid, e.mode, id_base);
            },
            .file => {
                try e.parent().copyFile(e.name, to, name, io, .{});
                try setOwner(to.handle, z, e.uid, e.gid, e.mode, id_base);
            },
            .symlink => {
                try to.symLink(io, try view.readLink(e), name, .{});
                try setOwner(to.handle, z, e.uid, e.gid, null, id_base);
            },
            // A device, a pipe or a socket in an image is no data.
            .other => {},
        }
    }
}

/// `name` of `dir` ("" for `dir` itself) given the image's ids as the job's, then its mode: a
/// change of owner takes a set-id bit away.
fn setOwner(dir: linux.fd_t, name: [:0]const u8, uid: u32, gid: u32, mode: ?u32, id_base: ?u32) !void {
    if (id_base) |base| {
        const ids = @import("Backend.zig").ids_per_slot;
        // An owner past the job's range is nobody's there, as an image's file so owned is.
        const own_uid = base + if (uid < ids) uid else nobody;
        const own_gid = base + if (gid < ids) gid else nobody;
        const flags: u32 = linux.AT.SYMLINK_NOFOLLOW | @as(u32, if (name.len == 0) linux.AT.EMPTY_PATH else 0);
        if (linux.errno(linux.fchownat(dir, name, own_uid, own_gid, flags)) != .SUCCESS) return error.Chown;
    }
    const m = mode orelse return;
    const rc = if (name.len == 0) linux.fchmod(dir, m) else linux.fchmodat(dir, name, m);
    if (linux.errno(rc) != .SUCCESS) return error.Chmod;
}

const nobody = 65534;

// --- tests ---

const testing = std.testing;

test "a volume as Compose and the docker CLI make one is taken; a driver, its options and a bad name are refused by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = (try parseCreate(a, "{\"Labels\":{\"com.docker.compose.volume\":\"dbdata\"},\"Name\":\"app_dbdata\"}")).ok;
    try testing.expectEqualStrings("app_dbdata", c.name);
    try testing.expectEqual(@as(usize, 1), c.labels.len);
    try testing.expectEqualStrings("", (try parseCreate(a, "{\"Driver\":\"local\",\"DriverOpts\":{},\"Labels\":{},\"Name\":\"\"}")).ok.name);
    const Case = struct { body: []const u8, status: u16, says: []const u8 };
    for ([_]Case{
        .{ .body = "{\"Name\":\"v1\",\"Driver\":\"nfs\"}", .status = 501, .says = "volume driver nfs" },
        .{ .body = "{\"Name\":\"v1\",\"DriverOpts\":{\"device\":\"/etc\"}}", .status = 501, .says = "option device" },
        .{ .body = "{\"Name\":\"v1\",\"ClusterVolumeSpec\":{\"Group\":\"g\"}}", .status = 501, .says = "ClusterVolumeSpec" },
        .{ .body = "{\"Name\":\"../x\"}", .status = 400, .says = "invalid characters" },
        .{ .body = "3", .status = 400, .says = "not a JSON object" },
    }) |case| {
        const r = (try parseCreate(a, case.body)).refused;
        errdefer std.debug.print("ERROR for {s}: {d} {s}\n", .{ case.body, r.status, r.message });
        try testing.expectEqual(case.status, r.status);
        try testing.expect(std.mem.indexOf(u8, r.message, case.says) != null);
    }
}

test "a new volume has what the image has at its path, as its layers merge, with the modes and the path's own; one left empty has nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const top = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "low/srv/data/sub");
    try tmp.dir.createDirPath(io, "high/srv/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "low/srv/data/conf", .data = "low" });
    try tmp.dir.writeFile(io, .{ .sub_path = "low/srv/data/sub/deep", .data = "deep" });
    try tmp.dir.writeFile(io, .{ .sub_path = "high/srv/data/conf", .data = "high" });
    try tmp.dir.symLink(io, "/srv/data", "low/data", .{});
    // A link to outside the volume is a link there, never read.
    try tmp.dir.symLink(io, "/etc/passwd", "low/srv/data/out", .{});
    const high = try std.fmt.allocPrintSentinel(a, "{s}/high/srv/data", .{top}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(high, 0o1777)));
    const deep = try std.fmt.allocPrintSentinel(a, "{s}/low/srv/data/sub/deep", .{top}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.chmod(deep, 0o4750)));
    const layers = [_][]const u8{ try std.fmt.allocPrint(a, "{s}/high", .{top}), try std.fmt.allocPrint(a, "{s}/low", .{top}) };

    // Mounted through the image's link, so filled from where it leads.
    const f: Fill = .{ .layers = &layers, .opaque_xattr = "user.overlay.opaque", .at = "/data", .id_base = null };
    try prepare(testing.allocator, io, try std.fmt.allocPrint(a, "{s}/vol1", .{top}), f);
    try testing.expectEqualStrings("high", try tmp.dir.readFileAlloc(io, "vol1/conf", a, .limited(99)));
    try testing.expectEqualStrings("deep", try tmp.dir.readFileAlloc(io, "vol1/sub/deep", a, .limited(99)));
    var buf: [99]u8 = undefined;
    try testing.expectEqualStrings("/etc/passwd", buf[0..try tmp.dir.readLink(io, "vol1/out", &buf)]);
    try testing.expectEqual(@as(u32, 0o1777), try modeOf(a, top, "vol1"));
    try testing.expectEqual(@as(u32, 0o4750), try modeOf(a, top, "vol1/sub/deep"));

    var empty = f;
    empty.layers = &.{};
    try prepare(testing.allocator, io, try std.fmt.allocPrint(a, "{s}/vol2", .{top}), empty);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "vol2/conf", .{}));
    try testing.expectEqual(@as(u32, 0o755), try modeOf(a, top, "vol2"));
}

fn modeOf(a: Allocator, top: []const u8, rel: []const u8) !u32 {
    var st: linux.Statx = undefined;
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ top, rel }, 0);
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &st)) != .SUCCESS) return error.TestUnexpectedResult;
    return st.mode & 0o7777;
}
