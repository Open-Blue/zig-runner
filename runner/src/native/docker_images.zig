//! The images a job's Docker API knows (`docker_api.zig`): what `docker build -t` made, under the
//! names `docker tag` gave them, for `docker image inspect`, `docker images` and `docker rmi`.
//!
//! What Docker keeps in its daemon for every user of the host, a job keeps here for itself:
//!
//! - **An image** is its ID, its config (what `docker run` would start: entrypoint, command, env,
//!   working directory, user; and its labels) and its layers, which are in the native layer store
//!   and shared with every job of the same trust scope. Only the index is the job's.
//! - **A tag** is a name pointing at one image. Many tags may point at one image; an image with no
//!   tag stays until it is removed by ID, as Docker's dangling images do.
//! - **The ID** is the runner's own (`sha256:` and 64 hex digits), not Docker's: what the builder
//!   says the image is. A push gives the image its real OCI digests (`oci/push.zig`).
//!
//! Nothing here is shared between jobs or trust scopes, and it all goes with the job's API.
//!
//! Names are read as Docker reads them (`distribution/reference`): `[domain/]path[:tag]`, a path
//! of lowercase components, and Docker Hub's own names in their short form (`docker.io/library/x`
//! is `x`). A name without a tag is `:latest`. Digest references (`name@sha256:...`) name no image
//! here: the index has no digests until push gives them.
//!
//! The index is bounded (`max_images`, `max_tags`) and its memory is one arena, freed with it. An
//! image or a tag removed is not freed before then, so the arena itself is capped too
//! (`Index.max_bytes`): a job that floods it, even by tagging and removing in a loop, is refused,
//! not grown without end.

const std = @import("std");
const images = @import("images.zig");
const health = @import("health.zig");

const Allocator = std.mem.Allocator;

pub const max_images = 1024;
pub const max_tags = 4096;
/// Docker's limit on a name with its domain, without the tag.
const max_name = 255;
const max_tag = 128;

pub const Error = error{
    /// No image by that name or ID.
    NoSuchImage,
    /// The name is not a reference Docker would accept.
    InvalidReference,
    /// The name is an ID with several tags, and removing it was not forced.
    Conflict,
    /// An ID prefix that more than one image starts with.
    Ambiguous,
    /// `max_images` or `max_tags` reached.
    Full,
} || Allocator.Error;

/// What `docker run` would start an image as.
pub const Config = struct {
    entrypoint: []const []const u8 = &.{},
    cmd: []const []const u8 = &.{},
    /// `NAME=value`.
    env: []const []const u8 = &.{},
    workdir: []const u8 = "",
    user: []const u8 = "",
    /// Its `LABEL`s, by name, each once.
    labels: []const images.Label = &.{},
    /// Its `HEALTHCHECK`: what a container of it is checked by, unless its create says otherwise.
    healthcheck: ?health.ImageCheck = null,
    declared: images.Declared = .{},
};

pub const Image = struct {
    /// `sha256:` and 64 lowercase hex digits.
    id: []const u8,
    /// When it was built, in milliseconds since the epoch.
    created_ms: i64,
    config: Config,
    /// Its layers in the native store, top first, the base's rootfs last: what a container of it is
    /// made of.
    lowers: []const []const u8,
    /// The registry reference its base image came from (a build's `FROM`, a pull's own name), or
    /// "" when unknown (`FROM scratch`): a push mounts the base's blobs from there
    /// (`push.Request.base`).
    base: []const u8 = "",
    /// The images its build started from, as they were resolved: the provenance's materials.
    materials: []const Material = &.{},
    /// Its SLSA provenance predicate (JSON), when its build was asked for one (BuildKit's
    /// `attest:provenance`, `buildkit.zig`): a push sends it as an attestation manifest in an
    /// image index, as Docker's containerd store does.
    provenance: ?[]const u8 = null,
};

/// An image a build started from: the reference it was asked by, and the digest it was pulled as
/// ("" for one that has none: an image of the job's own, or a rootfs).
pub const Material = struct { ref: []const u8, digest: []const u8 };

/// An image and the tags that point at it, copied out for one answer.
pub const Named = struct {
    image: *const Image,
    tags: []const []const u8,
};

/// What `remove` did, in the order Docker reports it.
pub const Removed = struct {
    untagged: []const []const u8,
    /// The image's ID, when it went too.
    deleted: ?[]const u8,
};

const Tag = struct {
    /// Normalized: `repo:tag`.
    name: []const u8,
    image: *const Image,
};

pub const Index = struct {
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    mu: std.Io.Mutex = .init,
    images: std.ArrayList(*const Image) = .empty,
    tags: std.ArrayList(Tag) = .empty,
    /// The most the arena holds: what was added, removed or not, since the job began.
    max_bytes: usize = 16 << 20,

    pub fn init(gpa: Allocator, io: std.Io) Index {
        return .{ .io = io, .arena = .init(gpa) };
    }

    pub fn deinit(x: *Index) void {
        x.arena.deinit();
    }

    fn lock(x: *Index) void {
        x.mu.lockUncancelable(x.io);
    }

    fn unlock(x: *Index) void {
        x.mu.unlock(x.io);
    }

    /// Records `img` (copied), and points `tag_name` at it when one is given. An image with the same ID
    /// is the same image: its record is kept. A tag that pointed elsewhere moves, as Docker's do.
    pub fn put(x: *Index, img: Image, tag_name: ?[]const u8) Error!*const Image {
        if (!validId(img.id)) return error.InvalidReference;
        var buf: [max_name + 1 + max_tag]u8 = undefined;
        const name = if (tag_name) |t| try normalize(&buf, t) else null;
        x.lock();
        defer x.unlock();
        const kept = for (x.images.items) |have| {
            if (std.mem.eql(u8, have.id, img.id)) break have;
        } else blk: {
            if (x.images.items.len >= max_images or x.arena.queryCapacity() > x.max_bytes) return error.Full;
            const a = x.arena.allocator();
            const copy = try a.create(Image);
            copy.* = .{
                .id = try a.dupe(u8, img.id),
                .created_ms = img.created_ms,
                .config = .{
                    .entrypoint = try dupeAll(a, img.config.entrypoint),
                    .cmd = try dupeAll(a, img.config.cmd),
                    .env = try dupeAll(a, img.config.env),
                    .workdir = try a.dupe(u8, img.config.workdir),
                    .user = try a.dupe(u8, img.config.user),
                    .labels = try dupeLabels(a, img.config.labels),
                    .healthcheck = if (img.config.healthcheck) |h| try h.dupe(a) else null,
                    .declared = try img.config.declared.dupe(a),
                },
                .lowers = try dupeAll(a, img.lowers),
                .base = try a.dupe(u8, img.base),
                .materials = materials: {
                    const out = try a.alloc(Material, img.materials.len);
                    for (img.materials, out) |m, *o| o.* = .{ .ref = try a.dupe(u8, m.ref), .digest = try a.dupe(u8, m.digest) };
                    break :materials out;
                },
                .provenance = if (img.provenance) |p| try a.dupe(u8, p) else null,
            };
            try x.images.append(a, copy);
            break :blk copy;
        };
        if (name) |n| try x.point(n, kept);
        return kept;
    }

    /// Points the normalized `name` at `img`, moving it if it pointed elsewhere.
    fn point(x: *Index, name: []const u8, img: *const Image) Error!void {
        for (x.tags.items) |*t| if (std.mem.eql(u8, t.name, name)) {
            t.image = img;
            return;
        };
        if (x.tags.items.len >= max_tags or x.arena.queryCapacity() > x.max_bytes) return error.Full;
        const a = x.arena.allocator();
        try x.tags.append(a, .{ .name = try a.dupe(u8, name), .image = img });
    }

    /// `docker tag <source> <repo>:<tag>`: `source` is a name or an ID.
    pub fn tag(x: *Index, source: []const u8, repo: []const u8, new_tag: []const u8) Error!void {
        if (repo.len == 0) return error.InvalidReference;
        var joined: [max_name + 1 + max_tag]u8 = undefined;
        // `repo` may carry the tag itself (`docker tag a b:v1` sends `repo=b&tag=v1`, an API
        // client may send `repo=b:v1`); a tag in both is Docker's 400.
        const full = if (new_tag.len == 0) repo else std.fmt.bufPrint(&joined, "{s}:{s}", .{ repo, new_tag }) catch
            return error.InvalidReference;
        if (new_tag.len > 0 and hasTag(repo)) return error.InvalidReference;
        var buf: [max_name + 1 + max_tag]u8 = undefined;
        const name = try normalize(&buf, full);
        x.lock();
        defer x.unlock();
        const img = try x.find(source);
        try x.point(name, img);
    }

    /// The image `name` (a name or an ID) is, with its tags, copied into `a`.
    pub fn inspect(x: *Index, a: Allocator, name: []const u8) Error!Named {
        x.lock();
        defer x.unlock();
        const img = try x.find(name);
        return .{ .image = img, .tags = try x.tagsOf(a, img) };
    }

    /// Every image, newest first, with its tags.
    pub fn list(x: *Index, a: Allocator) Error![]const Named {
        x.lock();
        defer x.unlock();
        const out = try a.alloc(Named, x.images.items.len);
        for (x.images.items, 0..) |img, i| out[out.len - 1 - i] = .{ .image = img, .tags = try x.tagsOf(a, img) };
        return out;
    }

    /// A tag and the image it points at, copied out (`inRepository`).
    pub const Tagged = struct { name: []const u8, image: *const Image };

    /// Every tag of the repository `repo` (a name without a tag), oldest tag first, as
    /// `docker push --all-tags` pushes them. An image stays valid for as long as the index: one
    /// removed is not freed before then.
    pub fn inRepository(x: *Index, a: Allocator, repo: []const u8) Error![]const Tagged {
        if (hasTag(repo)) return error.InvalidReference;
        var buf: [max_name + 1 + max_tag]u8 = undefined;
        const n = try normalize(&buf, repo);
        const want = n[0 .. std.mem.lastIndexOfScalar(u8, n, ':').? + 1];
        x.lock();
        defer x.unlock();
        var out: std.ArrayList(Tagged) = .empty;
        for (x.tags.items) |t| {
            const rest = std.mem.cutPrefix(u8, t.name, want) orelse continue;
            // `app:5000/x:v1` starts with `app:` too: its `app:5000` is a registry.
            if (std.mem.indexOfAny(u8, rest, ":/") != null) continue;
            try out.append(a, .{ .name = try a.dupe(u8, t.name), .image = t.image });
        }
        return out.items;
    }

    /// `docker rmi <name>`. A tag is untagged, and its image deleted when no tag is left. An ID
    /// deletes the image and every tag of it, which with more than one tag must be `force`d.
    pub fn remove(x: *Index, a: Allocator, name: []const u8, force: bool) Error!Removed {
        x.lock();
        defer x.unlock();
        const by_tag = x.tagIndex(name);
        var untagged: std.ArrayList([]const u8) = .empty;
        const img = if (by_tag) |i| blk: {
            const t = x.tags.orderedRemove(i);
            try untagged.append(a, try a.dupe(u8, t.name));
            for (x.tags.items) |other| if (other.image == t.image)
                return .{ .untagged = untagged.items, .deleted = null };
            break :blk t.image;
        } else blk: {
            const img = try x.findId(name);
            var n: usize = 0;
            for (x.tags.items) |t| n += @intFromBool(t.image == img);
            if (n > 1 and !force) return error.Conflict;
            var i: usize = 0;
            while (i < x.tags.items.len) {
                if (x.tags.items[i].image == img) {
                    try untagged.append(a, try a.dupe(u8, x.tags.items[i].name));
                    _ = x.tags.orderedRemove(i);
                } else i += 1;
            }
            break :blk img;
        };
        for (x.images.items, 0..) |have, i| if (have == img) {
            _ = x.images.orderedRemove(i);
            break;
        };
        return .{ .untagged = untagged.items, .deleted = try a.dupe(u8, img.id) };
    }

    /// Where the tag `name` is in `tags`, if `name` is a tag of the index.
    fn tagIndex(x: *const Index, name: []const u8) ?usize {
        var buf: [max_name + 1 + max_tag]u8 = undefined;
        const n = normalize(&buf, name) catch return null;
        for (x.tags.items, 0..) |t, i| if (std.mem.eql(u8, t.name, n)) return i;
        return null;
    }

    /// `name` as a tag, then as an ID or an ID's prefix, as Docker looks one up.
    fn find(x: *Index, name: []const u8) Error!*const Image {
        if (x.tagIndex(name)) |i| return x.tags.items[i].image;
        return x.findId(name);
    }

    /// The image whose ID is `name` (`sha256:` optional) or starts with it.
    fn findId(x: *Index, name: []const u8) Error!*const Image {
        const hex = if (std.mem.startsWith(u8, name, "sha256:")) name["sha256:".len..] else name;
        if (hex.len == 0 or hex.len > 64) return error.NoSuchImage;
        for (hex) |ch| if (!isHex(ch)) return error.NoSuchImage;
        var found: ?*const Image = null;
        for (x.images.items) |img| if (std.mem.startsWith(u8, img.id["sha256:".len..], hex)) {
            if (found != null) return error.Ambiguous;
            found = img;
        };
        return found orelse error.NoSuchImage;
    }

    fn tagsOf(x: *Index, a: Allocator, img: *const Image) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (x.tags.items) |t| if (t.image == img) try out.append(a, try a.dupe(u8, t.name));
        return out.items;
    }
};

fn dupeAll(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |s, *d| d.* = try a.dupe(u8, s);
    return out;
}

/// `labels` copied into `a`, names and values.
pub fn dupeLabels(a: Allocator, labels: []const images.Label) Allocator.Error![]const images.Label {
    const out = try a.alloc(images.Label, labels.len);
    for (labels, out) |l, *d| d.* = .{ .name = try a.dupe(u8, l.name), .value = try a.dupe(u8, l.value) };
    return out;
}

fn isHex(ch: u8) bool {
    return std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f');
}

pub fn validId(id: []const u8) bool {
    if (id.len != "sha256:".len + 64 or !std.mem.startsWith(u8, id, "sha256:")) return false;
    for (id["sha256:".len..]) |ch| if (!isHex(ch)) return false;
    return true;
}

/// Docker's twelve-digit short form of an ID.
pub fn short(id: []const u8) []const u8 {
    const hex = if (std.mem.startsWith(u8, id, "sha256:")) id["sha256:".len..] else id;
    return hex[0..@min(12, hex.len)];
}

/// Whether `ref`'s last component has a tag (a `:` before the last `/` is a registry's port).
pub fn hasTag(ref: []const u8) bool {
    const last = ref[(if (std.mem.lastIndexOfScalar(u8, ref, '/')) |s| s + 1 else 0)..];
    return std.mem.indexOfScalar(u8, last, ':') != null;
}

/// `ref` checked and written in its short form into `buf`: Docker Hub's domain and `library/`
/// dropped, `:latest` added when there is no tag. A digest reference is not one here.
pub fn normalize(buf: []u8, ref: []const u8) error{InvalidReference}![]const u8 {
    if (std.mem.indexOfScalar(u8, ref, '@') != null) return error.InvalidReference;
    const last = if (std.mem.lastIndexOfScalar(u8, ref, '/')) |s| s + 1 else 0;
    const colon = if (std.mem.indexOfScalarPos(u8, ref, last, ':')) |c| c else ref.len;
    var name = ref[0..colon];
    const tag = if (colon < ref.len) ref[colon + 1 ..] else "latest";
    if (name.len == 0 or name.len > max_name) return error.InvalidReference;
    if (!validTag(tag)) return error.InvalidReference;
    // The first component is a domain when it has a `.` or a `:`, or is `localhost`.
    var path = name;
    if (std.mem.indexOfScalar(u8, name, '/')) |slash| {
        const first = name[0..slash];
        if (std.mem.indexOfAny(u8, first, ".:") != null or std.mem.eql(u8, first, "localhost")) {
            if (!validDomain(first)) return error.InvalidReference;
            path = name[slash + 1 ..];
            if (std.mem.eql(u8, first, "docker.io") or std.mem.eql(u8, first, "index.docker.io")) name = path;
        }
    }
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |p| if (!validComponent(p)) return error.InvalidReference;
    if (std.mem.startsWith(u8, name, "library/") and std.mem.indexOfScalarPos(u8, name, "library/".len, '/') == null)
        name = name["library/".len..];
    return std.fmt.bufPrint(buf, "{s}:{s}", .{ name, tag }) catch error.InvalidReference;
}

/// A path component: lowercase letters and digits, joined by one `.`, one or two `_`, or `-`s.
fn validComponent(p: []const u8) bool {
    if (p.len == 0) return false;
    var i: usize = 0;
    while (i < p.len) {
        if (!isAlnumLower(p[i])) return false;
        while (i < p.len and isAlnumLower(p[i])) i += 1;
        if (i == p.len) return true;
        const sep_start = i;
        if (p[i] == '.') {
            i += 1;
        } else if (p[i] == '_') {
            i += 1;
            if (i < p.len and p[i] == '_') i += 1;
        } else if (p[i] == '-') {
            while (i < p.len and p[i] == '-') i += 1;
        } else return false;
        if (i == sep_start or i == p.len) return false;
    }
    return true;
}

fn isAlnumLower(ch: u8) bool {
    return std.ascii.isDigit(ch) or std.ascii.isLower(ch);
}

/// A domain: labels of letters, digits and inner `-`s joined by `.`, and an optional `:port`.
fn validDomain(d: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, d, ':');
    const host = d[0 .. colon orelse d.len];
    if (colon) |c| {
        const port = d[c + 1 ..];
        if (port.len == 0 or port.len > 5) return false;
        for (port) |ch| if (!std.ascii.isDigit(ch)) return false;
    }
    if (host.len == 0) return false;
    var labels = std.mem.splitScalar(u8, host, '.');
    while (labels.next()) |l| {
        if (l.len == 0 or l[0] == '-' or l[l.len - 1] == '-') return false;
        for (l) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    }
    return true;
}

/// `[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}`.
fn validTag(t: []const u8) bool {
    if (t.len == 0 or t.len > max_tag) return false;
    if (t[0] == '.' or t[0] == '-') return false;
    for (t) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '.' and ch != '-') return false;
    return true;
}

// --- tests ---

const testing = std.testing;

fn repeat(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    const out = comptime blk: {
        var o: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(o[i * s.len ..][0..s.len], s);
        break :blk o;
    };
    return &out;
}

fn testImage(comptime digit: u8) Image {
    return .{
        .id = "sha256:" ++ @as([64]u8, @splat(digit)),
        .created_ms = 1_700_000_000_000,
        .config = .{ .cmd = &.{ "echo", "hi" }, .env = &.{"PATH=/bin"}, .workdir = "/w" },
        .lowers = &.{"/store/layer-a"},
    };
}

test "docker images: names in Docker's short form, and what Docker refuses" {
    var buf: [400]u8 = undefined;
    const cases = [_][2][]const u8{
        .{ "app", "app:latest" },
        .{ "app:v1", "app:v1" },
        .{ "docker.io/library/alpine:3.22", "alpine:3.22" },
        .{ "index.docker.io/me/app", "me/app:latest" },
        .{ "library/alpine", "alpine:latest" },
        .{ "localhost:5000/team/app:1.0", "localhost:5000/team/app:1.0" },
        .{ "ghcr.io/o/r/x:sha-1", "ghcr.io/o/r/x:sha-1" },
        .{ "me/a__b.c--d/e_f:T_1.x-y", "me/a__b.c--d/e_f:T_1.x-y" },
    };
    for (cases) |c| try testing.expectEqualStrings(c[1], try normalize(&buf, c[0]));
    for ([_][]const u8{
        "",                               "App",             "app:",        "app:-x",                 "app:.x", "a..b", "a___b", "-a", "a-", "a/", "/a", "a//b",
        "app@sha256:" ++ repeat("0", 64), "bad_domain.io/x", "host:port/x", "x:" ++ repeat("t", 129),
    }) |bad| try testing.expectError(error.InvalidReference, normalize(&buf, bad));
}

test "docker images: a built image is found by its tag, its ID and the ID's prefix" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try x.put(testImage('a'), "app");
    for ([_][]const u8{ "app", "app:latest", "docker.io/library/app", "sha256:" ++ repeat("a", 64), repeat("a", 64), "aaaaaa" }) |n| {
        const got = try x.inspect(a, n);
        try testing.expectEqualStrings("sha256:" ++ repeat("a", 64), got.image.id);
        try testing.expectEqual(1, got.tags.len);
        try testing.expectEqualStrings("app:latest", got.tags[0]);
        try testing.expectEqualStrings("echo", got.image.config.cmd[0]);
    }
    for ([_][]const u8{ "other", "app:v2", "b", "sha256:", "" }) |n|
        try testing.expectError(error.NoSuchImage, x.inspect(a, n));
}

test "docker images: a tag moves to the newer build, and the older image stays untagged" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try x.put(testImage('a'), "app");
    _ = try x.put(testImage('b'), "app");
    try testing.expectEqualStrings("sha256:" ++ repeat("b", 64), (try x.inspect(a, "app")).image.id);
    try testing.expectEqual(0, (try x.inspect(a, "aaaa")).tags.len);
    const all = try x.list(a);
    try testing.expectEqual(2, all.len);
    try testing.expectEqualStrings("sha256:" ++ repeat("b", 64), all[0].image.id);
    // The same image built again is the same record, with both tags.
    _ = try x.put(testImage('b'), "app:v2");
    try testing.expectEqual(2, (try x.list(a)).len);
    try testing.expectEqual(2, (try x.inspect(a, "bbbb")).tags.len);
}

test "docker images: a repository's tags, for a push of them all, and the base an image came from" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var based = testImage('a');
    based.base = "alpine:3.22";
    _ = try x.put(based, "localhost:5000/app:v1");
    _ = try x.put(testImage('b'), "localhost:5000/app:v2");
    // Another repository, and one whose registry's name starts as this one's does.
    _ = try x.put(testImage('c'), "localhost:5000/app/sub:v1");
    _ = try x.put(testImage('c'), "localhost:5000/other:v1");
    _ = try x.put(testImage('c'), "app:v1");
    _ = try x.put(testImage('c'), "app:5000/x:v1");
    const got = try x.inRepository(a, "localhost:5000/app");
    try testing.expectEqual(2, got.len);
    try testing.expectEqualStrings("localhost:5000/app:v1", got[0].name);
    try testing.expectEqualStrings("alpine:3.22", got[0].image.base);
    try testing.expectEqualStrings("localhost:5000/app:v2", got[1].name);
    try testing.expectEqualStrings("", got[1].image.base);
    const short_name = try x.inRepository(a, "docker.io/library/app");
    try testing.expectEqual(1, short_name.len);
    try testing.expectEqualStrings("app:v1", short_name[0].name);
    try testing.expectEqual(0, (try x.inRepository(a, "none")).len);
    try testing.expectError(error.InvalidReference, x.inRepository(a, "app:v1"));
}

test "docker images: tag, then rmi by tag untags and deletes with the last one" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try x.put(testImage('c'), "app");
    try x.tag("app", "registry.local:5000/app", "v1");
    try x.tag("cccc", "other:v2", "");
    try testing.expectError(error.InvalidReference, x.tag("app", "other:v2", "v3"));
    try testing.expectError(error.InvalidReference, x.tag("app", "Bad", ""));
    try testing.expectError(error.NoSuchImage, x.tag("nothing", "x", ""));
    try testing.expectEqual(3, (try x.inspect(a, "app")).tags.len);

    var r = try x.remove(a, "app", false);
    try testing.expectEqualStrings("app:latest", r.untagged[0]);
    try testing.expectEqual(null, r.deleted);
    r = try x.remove(a, "other:v2", false);
    try testing.expectEqual(null, r.deleted);
    r = try x.remove(a, "registry.local:5000/app:v1", false);
    try testing.expectEqualStrings("sha256:" ++ repeat("c", 64), r.deleted.?);
    try testing.expectError(error.NoSuchImage, x.inspect(a, "cccc"));
    try testing.expectError(error.NoSuchImage, x.remove(a, "app", false));
}

test "docker images: rmi by ID with several tags must be forced, and takes every tag" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try x.put(testImage('d'), "one");
    try x.tag("one", "two", "");
    try testing.expectError(error.Conflict, x.remove(a, "dddd", false));
    const r = try x.remove(a, "dddd", true);
    try testing.expectEqual(2, r.untagged.len);
    try testing.expectEqualStrings("sha256:" ++ repeat("d", 64), r.deleted.?);
    try testing.expectEqual(0, (try x.list(a)).len);
    // An untagged image goes by its ID without force.
    _ = try x.put(testImage('e'), null);
    try testing.expectEqual(0, (try x.remove(a, "eee", false)).untagged.len);
}

test "docker images: an ID prefix two images share is ambiguous, and IDs must be sha256" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var one = testImage('f');
    one.id = "sha256:f0" ++ repeat("0", 62);
    var two = testImage('f');
    two.id = "sha256:f1" ++ repeat("0", 62);
    _ = try x.put(one, null);
    _ = try x.put(two, null);
    try testing.expectError(error.Ambiguous, x.inspect(arena.allocator(), "f"));
    _ = try x.inspect(arena.allocator(), "f0");
    var bad = testImage('a');
    bad.id = "sha256:ABC";
    try testing.expectError(error.InvalidReference, x.put(bad, null));
}

test "docker images: the index is bounded" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    var id: [71]u8 = undefined;
    for (0..max_images) |i| {
        _ = try std.fmt.bufPrint(&id, "sha256:{x:0>64}", .{i});
        var img = testImage('a');
        img.id = &id;
        _ = try x.put(img, null);
    }
    _ = try std.fmt.bufPrint(&id, "sha256:{x:0>64}", .{max_images});
    var img = testImage('a');
    img.id = &id;
    try testing.expectError(error.Full, x.put(img, null));
    // The same ID again is no new image.
    img.id = "sha256:" ++ repeat("0", 64);
    _ = try x.put(img, "t");
}

test "docker images: tagging and removing in a loop fills the arena's cap and is refused, never grown past it" {
    var x: Index = .init(testing.allocator, testing.io);
    defer x.deinit();
    x.max_bytes = 64 << 10;
    var answers: std.heap.ArenaAllocator = .init(testing.allocator);
    defer answers.deinit();
    _ = try x.put(testImage('a'), "base");
    var name: [64]u8 = undefined;
    var i: usize = 0;
    const refused = while (i < 100_000) : (i += 1) {
        const n = try std.fmt.bufPrint(&name, "loop{d}:" ++ repeat("v", 40), .{i});
        x.tag("base", n, "") catch |e| break e;
        _ = try x.remove(answers.allocator(), n, false);
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(error.Full, refused);
    try testing.expect(x.arena.queryCapacity() < 2 * x.max_bytes);
    // What is there is still answered.
    _ = try x.inspect(answers.allocator(), "base");
}
