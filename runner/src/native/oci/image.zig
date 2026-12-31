//! An image pulled natively into the store: the reference resolved at its registry
//! (`registry.zig`), a multi-platform index narrowed to this machine's platform
//! (linux/amd64, or linux/arm64 on the Pi), the platform's manifest, its config and its layers
//! fetched as content-addressed blobs and checked against their digests, and the layers applied
//! in order to one directory (`layer.zig`). The flattened rootfs is kept under the manifest's
//! digest (`Store.ensure`), so an image is unpacked once per store, and a digest-pinned reference
//! seen before (the default image) needs no network at all.

const std = @import("std");
const builtin = @import("builtin");
const registry = @import("registry.zig");
const net_client = @import("../../net_client.zig");
const logfmt = @import("../../logfmt.zig");
const layer = @import("layer.zig");
const Store = @import("Store.zig");
const admission = @import("../../admission.zig");
const zr_net = @import("../../zr_net.zig");
const disk = @import("../disk.zig");
const Landing = @import("landing.zig");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;

pub const Platform = struct {
    architecture: []const u8,
    variant: ?[]const u8 = null,

    /// `amd64` or `arm64/v8`: a name for the store's files.
    pub fn name(p: Platform) []const u8 {
        return if (p.variant) |v| (if (std.mem.eql(u8, v, "v8")) "arm64-v8" else p.architecture) else p.architecture;
    }
};

/// This machine's, as registries name it.
pub fn hostPlatform() ?Platform {
    return switch (builtin.cpu.arch) {
        .x86_64 => .{ .architecture = "amd64" },
        .aarch64 => .{ .architecture = "arm64", .variant = "v8" },
        else => null,
    };
}

pub const Request = struct {
    image: []const u8,
    creds: ?registry.Credentials = null,
    /// Where a `Bearer` challenge's token comes from first (`registry.TokenSource`): a BuildKit
    /// session's client. Only with `creds`, which say whose the pull is (the tag's record).
    tokens: ?*registry.TokenSource = null,
    /// Addresses the pull does not connect to (`registry.Client.deny`). With loopback among them, an
    /// image the store has from a pull that could go there is not taken before its registry was asked.
    deny: net_client.Deny = .none,
    /// Give files the image's owners (a root runner; `layer.Options.owners`).
    owners: bool,
    /// Keep the layers' blobs in the store, for the images that share them and for what is built
    /// on this one. Without it they are unpacked as they come and never written.
    keep_blobs: bool = true,
    platform: ?Platform = null,
    /// The runner's place at the memory gate, for sizing the layer downloads (`Prefetch.start`);
    /// without it, `Prefetch.default_fetchers`.
    gate: ?*admission.Gate = null,
    /// How long a tag's resolution (`tag_record`) is reused without asking the registry, in
    /// seconds; 0 asks every time (a failed ask still falls back to the last known digest).
    tag_ttl_s: u32 = 0,
    /// The longest a registry that cannot answer is covered for, in seconds since the tag's record
    /// was last confirmed by a manifest or a HEAD; null is `tag_max_stale_s`.
    tag_max_stale_s: ?u32 = null,
};

/// What `Config.image_tag_max_stale_secs` sets, at the runner's start (a job's pull has no config
/// of its own): the fallback's limit for a `Request` that does not carry one. Atomic: every native
/// job's `Backend.initWhy` stores it, and jobs start at once (a plain `u32` was a data race under
/// ThreadSanitizer, arm64 native run 44826754900, 2026-11-20), the same value each time.
pub var tag_max_stale_s: std.atomic.Value(u32) = .init(default_tag_max_stale_s);

/// A registry that cannot answer is covered by the last known digest for a day: long enough for an
/// outage or a weekend of a registry's rate limit to pass over a runner's cached images, short enough
/// that a tag deleted or replaced for a vulnerability is refused within a day of the registry's
/// coming back being the only thing that could have told us. 0 never falls back.
pub const default_tag_max_stale_s: u32 = 24 * 60 * 60;

/// What a tag resolved to by default (`Config.image_tag_ttl_secs`): minutes, so that a burst of
/// jobs asks the registry once and a moved tag is picked up before the next one.
pub const default_tag_ttl_s: u32 = 300;

/// A pulled image: its rootfs and what its config says steps start with.
pub const Image = struct {
    rootfs: []const u8,
    /// What the reference resolved to: the index's digest for a multi-platform image, as
    /// `docker inspect`'s RepoDigests report it.
    digest: []const u8,
    /// The platform's manifest's digest: the image's key in the store.
    manifest: []const u8,
    /// `NAME=value`, the image's own env.
    env: []const []const u8,
    /// The image's `USER` (`name`, `uid`, `uid:gid`, ...), "" for root.
    user: []const u8,
    /// Set when this pull fetched and unpacked it; null when the store had it.
    pulled: ?Pulled = null,
    /// Held shared on the image in the store (`Store.hold`) until the caller closes it, which a
    /// job does at its end: a pull's rootfs is a lower of its mounts, and of what it provisions.
    lock: std.Io.File,
    /// For the job's log: why this is the last known digest for the tag (`tag_record`) and not a
    /// fresh resolution (the registry did not answer), or that a HEAD just confirmed it.
    reused: ?[]const u8 = null,
};

const Pulled = struct { layers: usize, bytes: u64, ms: i64, devices: u64 };

/// Pulls `req.image` into `store`, or finds it there. On failure, `why` says what went wrong.
pub fn pull(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    store: Store,
    req: Request,
    why: *[]const u8,
) !Image {
    const ref = registry.parseRef(arena, req.image) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidImageReference => {
            why.* = try std.fmt.allocPrint(arena, "{s} is not an image reference", .{req.image});
            return error.InvalidImageReference;
        },
    };
    const platform = req.platform orelse hostPlatform() orelse {
        why.* = "this machine's architecture has no images";
        return error.UnsupportedPlatform;
    };
    try store.prepare(arena, io);
    const cwd = std.Io.Dir.cwd();

    // A pinned reference seen before, by a pull without credentials: its platform's manifest is
    // known, and its rootfs is here. One pulled with credentials is recorded as a tag is, under
    // them (`tagPath`): a digest is no secret (a provenance's materials name it), so what a login
    // was let pull is not served to a pull without it, or with another.
    if (ref.digest) |d| if (req.creds == null) {
        const known = cwd.readFileAlloc(io, try store.refPath(arena, d, platform.name()), arena, .limited(128)) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => null,
        };
        var words = std.mem.tokenizeScalar(u8, known orelse "", ' ');
        const m = words.next() orelse "";
        const remote = std.mem.eql(u8, words.next() orelse "", remote_mark);
        if (registry.validDigest(m) and (remote or !shutsLoopback(req.deny))) {
            if (try fromKnown(arena, io, store, d, m, req.owners)) |img| return img;
        }
    };

    // A tag resolved lately, or whose last resolution the registry may fail to repeat.
    const tag_path: ?[]const u8 = if (ref.digest == null or req.creds != null) try tagPath(arena, io, store, ref, req.creds, platform) else null;
    const known_tag: ?TagRecord = if (tag_path) |p| try readTag(arena, io, p) else null;
    if (known_tag) |k| {
        const age = std.Io.Clock.real.now(io).toSeconds() - k.at;
        if (age >= 0 and age < req.tag_ttl_s and (k.remote or !shutsLoopback(req.deny))) {
            if (try fromKnown(arena, io, store, k.top, k.manifest, req.owners)) |img| return img;
        }
    }

    // The last known digest's image, if the store still has it and the record was confirmed not
    // longer ago than `tag_max_stale_s`: what a registry that cannot answer is replaced by, and then
    // its "slow down" is not waited out.
    const max_stale = req.tag_max_stale_s orelse tag_max_stale_s.load(.monotonic);
    const age_s: i64 = if (known_tag) |k| std.Io.Clock.real.now(io).toSeconds() - k.at else 0;
    const covered = max_stale > 0 and age_s >= 0 and age_s <= max_stale;
    var fallback: ?Image = if (known_tag != null and covered) try fromKnown(arena, io, store, known_tag.?.top, known_tag.?.manifest, req.owners) else null;
    errdefer if (fallback) |f| f.lock.close(io);
    var c: registry.Client = .{
        .arena = arena,
        .io = io,
        .ref = ref,
        .creds = req.creds,
        .tokens = if (req.creds != null) req.tokens else null,
        .wait_on_limit = fallback == null,
        .deny = req.deny,
    };
    errdefer if (c.why.len > 0 and why.len == 0) {
        why.* = c.why;
    };
    // Past the TTL, with a digest known: a HEAD (not counted by Docker Hub) tells whether the tag
    // still names it, and the manifest is fetched only when it does not.
    //
    // The stored image stands in for a registry that cannot answer, never for one that has said the
    // tag moved (`moved_to`): the job then fetches the new manifest or fails. A HEAD that failed
    // (5xx, no answer) is no verdict on the GET, which is tried once; only a 429 on the HEAD (the
    // registry's limit, which a GET would count against) is answered with the stored image at once.
    var moved_to: ?[]const u8 = null;
    if (fallback) |*img| {
        const k = known_tag.?;
        if (c.head(ref.reference())) |named| {
            if (named) |d| if (std.mem.eql(u8, d, k.top)) {
                if (tag_path) |p| try writeTag(arena, io, p, k.top, k.manifest, req.deny);
                img.reused = try std.fmt.allocPrint(arena, "{s} is still {s}: the registry confirmed it by a HEAD " ++
                    "(last confirmed {d} s ago)", .{ req.image, k.top, age_s });
                return img.*;
            } else {
                moved_to = d;
            };
        } else |e| {
            if (e == error.Canceled or e == error.OutOfMemory) return e;
            if (c.status == 429 and c.unavailable(e)) return reuse(arena, img, &c, e, req.image, k.top, age_s);
            std.log.debug("image: the HEAD of {s} failed ({t}); asking for the manifest", .{ req.image, e });
        }
    }
    const top = c.manifest(ref.reference()) catch |e| {
        // A cancel is no failure of the registry's: nothing is said of it (`fail`).
        if (e == error.Canceled) return e;
        if (fallback) |*img| if (c.unavailable(e)) {
            if (moved_to) |n| {
                // The registry said the tag names `n` now, so the stored digest is not what the tag
                // asks for: no stand-in, however recent the record.
                why.* = try std.fmt.allocPrint(arena, "{s} has moved to {s} (a HEAD said so), but its manifest could not be fetched " ++
                    "({s}); the stored image {s} is not run for a tag that has moved", .{ req.image, n, if (c.why.len > 0) c.why else @errorName(e), known_tag.?.top });
                return e;
            }
            return reuse(arena, img, &c, e, req.image, known_tag.?.top, age_s);
        };
        // A registry that cannot answer and a record too old to stand in for it: the job fails, and
        // says how stale what it holds is.
        if (known_tag != null and !covered and c.unavailable(e)) {
            why.* = try std.fmt.allocPrint(arena, "{s}; the stored image of {s} ({s}) was last confirmed {d} s ago, " ++
                "past the {d} s a registry that cannot answer is covered for (RUNNER_IMAGE_TAG_MAX_STALE)", .{
                if (c.why.len > 0) c.why else @errorName(e), req.image, known_tag.?.top, age_s, max_stale,
            });
            return e;
        }
        return fail(arena, why, &c, e, "its manifest");
    };
    // Not needed: the pull goes on, and holds what it pulls itself.
    if (fallback) |f| f.lock.close(io);
    fallback = null;
    const top_doc = try parseManifest(arena, top, why);
    const man = if (top_doc.manifests) |list| m: {
        const pick = pickPlatform(list, platform) orelse {
            why.* = try std.fmt.allocPrint(arena, "{s} has no linux/{s} image", .{ req.image, platform.name() });
            return error.NoImageForPlatform;
        };
        break :m c.manifest(pick.digest) catch |e| return fail(arena, why, &c, e, "its platform's manifest");
    } else top;
    const doc = if (top_doc.manifests == null) top_doc else try parseManifest(arena, man, why);
    if (doc.manifests != null or doc.config == null or doc.layers == null) {
        why.* = try std.fmt.allocPrint(arena, "{s}: the manifest is not an image's", .{req.image});
        return error.BadManifest;
    }
    if (ref.digest) |d| if (req.creds == null) {
        const text = try std.mem.concat(arena, u8, &.{ man.digest, markOf(req.deny) });
        try writeRef(arena, io, try store.refPath(arena, d, platform.name()), text);
    };
    if (tag_path) |p| try writeTag(arena, io, p, top.digest, man.digest, req.deny);

    const started = std.Io.Clock.awake.now(io).toMilliseconds();
    var unpack: Unpack = .{
        .arena = arena,
        .gpa = gpa,
        .io = io,
        .client = &c,
        .store = store,
        .doc = doc,
        .manifest = man.bytes,
        .owners = req.owners,
        .keep_blobs = req.keep_blobs,
        .gate = req.gate,
        .image = req.image,
    };
    const made = store.ensure(arena, io, "oci/images", try imageKey(arena, man.digest, req.owners), .{
        .ptr = &unpack,
        .makeFn = Unpack.make,
    }) catch |e| {
        if (e == error.Canceled) return e;
        if (unpack.why.len > 0) why.* = unpack.why;
        // The disk, not the registry: said as such, with the filesystem and how full it is.
        if (why.len == 0 and disk.isNoRoom(e))
            why.* = try std.fmt.allocPrint(arena, "{s}: no room in the store for its layers: {s}", .{ req.image, disk.noRoom(arena, store.root, e) });
        return fail(arena, why, &c, e, "its layers");
    };
    errdefer made.lock.close(io);
    var img = (try fromStore(arena, io, store, top.digest, man.digest, req.owners, made.lock)) orelse {
        why.* = try std.fmt.allocPrint(arena, "{s}: the store lost the image just unpacked", .{req.image});
        return error.ImageMissing;
    };
    if (made.made) img.pulled = .{
        .layers = doc.layers.?.len,
        .bytes = unpack.bytes,
        .ms = std.Io.Clock.awake.now(io).toMilliseconds() - started,
        .devices = unpack.totals.devices,
    };
    return img;
}

/// The last known digest's image, for a registry that cannot answer: the job goes on, and says so.
fn reuse(arena: Allocator, img: *Image, c: *const registry.Client, e: anyerror, name: []const u8, digest: []const u8, age_s: i64) !Image {
    const reason = if (c.why.len > 0) c.why else @errorName(e);
    img.reused = try std.fmt.allocPrint(arena, "the registry did not answer ({s}); using the last known digest of {s}, {s}, " ++
        "confirmed {d} s ago", .{ reason, name, digest, age_s });
    logfmt.warn("image_tag_reused", "image={f} digest={s} status={d} reason={s} age_s={d} moved=false", .{ logfmt.q(name), digest, c.status, @errorName(e), age_s });
    return img.*;
}

fn fail(arena: Allocator, why: *[]const u8, c: *const registry.Client, e: anyerror, what: []const u8) anyerror {
    // A cancel is the job's stop, not a pull that failed: it is returned with nothing to say.
    if (e == error.Canceled) return e;
    // Returns the error rather than an error union: out of memory, that is the error returned.
    if (why.len == 0) why.* = if (c.why.len > 0)
        c.why
    else
        std.fmt.allocPrint(arena, "{f}: could not fetch {s}: {s}", .{ c.ref, what, @errorName(e) }) catch |oom|
            return oom;
    return e;
}

/// The store's copy of the image under `manifest` (`digest` is what its reference resolved to),
/// held, or null when it is not there.
fn fromKnown(arena: Allocator, io: std.Io, store: Store, digest: []const u8, manifest: []const u8, owners: bool) !?Image {
    const lock = (try store.hold(arena, io, "oci/images", try imageKey(arena, manifest, owners))) orelse return null;
    errdefer lock.close(io);
    if (try fromStore(arena, io, store, digest, manifest, owners, lock)) |img| return img;
    lock.close(io);
    return null;
}

/// What a tag resolved to, and when (epoch seconds): `<manifest> <top> <at>`, the platform's
/// manifest and what the tag named (the index, for a multi-platform image).
const TagRecord = struct { manifest: []const u8, top: []const u8, at: i64, remote: bool };

/// The last word of a record, a tag's or a pinned reference's, whose pull could not connect to
/// loopback (`Request.deny`): the registry it asked is not on this machine.
const remote_mark = "remote";

fn markOf(deny: net_client.Deny) []const u8 {
    return if (shutsLoopback(deny)) " " ++ remote_mark else "";
}

fn shutsLoopback(deny: net_client.Deny) bool {
    return switch (deny) {
        .none, .link_local => false,
        .local, .private => true,
    };
}

/// Where the tag's record is: named by an HMAC-SHA256 of the reference and of who asked
/// (`anonymous`, or the credentials' user and password), keyed by the store's own secret
/// (`storeSecret`), so that what one credential context was let pull is never served to another (a
/// private image, a revoked login), and a weak password cannot be guessed from the file names.
/// Null when the store has no secret and cannot be given one: its tags are then not remembered.
pub fn tagPath(arena: Allocator, io: std.Io, store: Store, ref: registry.Ref, creds: ?registry.Credentials, platform: Platform) !?[]const u8 {
    const secret = (try storeSecret(arena, io, store)) orelse return null;
    // An identity token is a credential of its own; without one the name is what it always was.
    const name = if (creds == null)
        try std.fmt.allocPrint(arena, "{f}\x00anonymous", .{ref})
    else if (creds.?.identity_token.len > 0)
        try std.fmt.allocPrint(arena, "{f}\x00{d}:{s}\x00\x00identity:{s}", .{ ref, creds.?.username.len, creds.?.username, creds.?.identity_token })
    else
        try std.fmt.allocPrint(arena, "{f}\x00{d}:{s}\x00{s}", .{ ref, creds.?.username.len, creds.?.username, creds.?.password });
    var mac: [32]u8 = undefined;
    std.crypto.auth.hmac.sha2.HmacSha256.create(&mac, name, &secret);
    return try std.fmt.allocPrint(arena, "{s}/oci/refs/tag-{s}.{s}", .{ store.root, &std.fmt.bytesToHex(mac, .lower), platform.name() });
}

/// The store's 32-byte secret (`oci/refs.key`, 0600 in the store's private directory, never
/// logged): made from random bytes the first time, written aside and renamed so a reader never sees
/// half of it, and read back, so that runners racing to make it use the one that won. A file that
/// is missing, short or unreadable is replaced; records made under the old one are then never
/// found, and the registry is asked. Null when it can be neither read nor written. A cancel is
/// returned, never taken for a missing file: a fresh secret written then would orphan every record.
fn storeSecret(arena: Allocator, io: std.Io, store: Store) error{ OutOfMemory, Canceled }!?[32]u8 {
    const path = try std.fmt.allocPrint(arena, "{s}/oci/refs.key", .{store.root});
    const cwd = std.Io.Dir.cwd();
    for (0..2) |_| {
        if (readSecret(arena, io, path)) |k| return k else |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            error.NoSecret => {},
        }
        var fresh: [32]u8 = undefined;
        io.random(&fresh);
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const tmp = try std.fmt.allocPrint(arena, "{s}.tmp-{s}", .{ path, &std.fmt.bytesToHex(raw, .lower) });
        {
            const f = cwd.createFile(io, tmp, .{ .permissions = .fromMode(0o600), .exclusive = true }) catch |e|
                return if (e == error.Canceled) error.Canceled else null;
            defer f.close(io);
            f.writeStreamingAll(io, &fresh) catch |e|
                return if (e == error.Canceled) error.Canceled else null;
            if (linux.errno(linux.fsync(f.handle)) != .SUCCESS) return null;
        }
        cwd.rename(tmp, cwd, path, io) catch |e| {
            cwd.deleteFile(io, tmp) catch |d| std.log.debug("image store: {s} not removed: {t}", .{ tmp, d });
            if (e == error.Canceled) return error.Canceled;
            std.log.debug("image store: the secret was not put in place: {t}", .{e});
            return null;
        };
    }
    return readSecret(arena, io, path) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.NoSecret => null,
    };
}

/// The secret at `path`. A read that was cancelled is `error.Canceled`, not `error.NoSecret`: the
/// file may be whole, and is not to be replaced.
fn readSecret(arena: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled, NoSecret }![32]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return error.NoSecret,
    };
    if (raw.len != 32) return error.NoSecret;
    return raw[0..32].*;
}

/// The record at `path`, or null when there is none or it is not one.
fn readTag(arena: Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?TagRecord {
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return null,
    };
    var it = std.mem.tokenizeAny(u8, raw, " \n");
    const manifest = it.next() orelse return null;
    const top = it.next() orelse return null;
    const at = std.fmt.parseInt(i64, it.next() orelse return null, 10) catch return null;
    if (!registry.validDigest(manifest) or !registry.validDigest(top)) return null;
    const remote = std.mem.eql(u8, it.next() orelse "", remote_mark);
    return .{ .manifest = manifest, .top = top, .at = at, .remote = remote };
}

fn writeTag(
    arena: Allocator,
    io: std.Io,
    path: []const u8,
    top: []const u8,
    manifest: []const u8,
    deny: net_client.Deny,
) error{ OutOfMemory, Canceled }!void {
    const at = std.Io.Clock.real.now(io).toSeconds();
    const text = try std.fmt.allocPrint(arena, "{s} {s} {d}{s}\n", .{ manifest, top, at, markOf(deny) });
    try writeRef(arena, io, path, text);
}

/// An image's directory in the store: its manifest's digest, apart for a rootless runner, whose
/// files are all its own instead of the image's owners'.
fn imageKey(arena: Allocator, manifest: []const u8, owners: bool) ![]const u8 {
    const hex = manifest["sha256:".len..];
    return if (owners) hex else std.fmt.allocPrint(arena, "{s}.rootless", .{hex});
}

/// The image under `manifest` in the store, with its config, or null when it is not there. `lock`
/// holds it (`Store.hold`) and goes with the image.
fn fromStore(arena: Allocator, io: std.Io, store: Store, digest: []const u8, manifest: []const u8, owners: bool, lock: std.Io.File) !?Image {
    const dir = try std.fmt.allocPrint(arena, "{s}/oci/images/{s}", .{ store.root, try imageKey(arena, manifest, owners) });
    const cwd = std.Io.Dir.cwd();
    // Out of memory, or a cancel, is not "not in the store": read as one, the pull reported that the
    // store lost the image it had just unpacked.
    const raw = cwd.readFileAlloc(io, try std.fmt.allocPrint(arena, "{s}/config.json", .{dir}), arena, .limited(max_config)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return null,
    };
    const cfg = parseConfig(arena, raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.BadConfig => return null,
    };
    const inner = cfg.config orelse Config.Inner{};
    return .{
        .rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{dir}),
        .digest = digest,
        .manifest = manifest,
        .env = inner.Env orelse &.{},
        .user = inner.User orelse "",
        .lock = lock,
    };
}

/// Records which manifest a pinned index gives this platform: written aside and renamed, so a
/// reader never sees half of it. A record not written costs a lookup later; a cancel is returned.
fn writeRef(arena: Allocator, io: std.Io, path: []const u8, manifest: []const u8) error{ OutOfMemory, Canceled }!void {
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp-{s}", .{ path, &std.fmt.bytesToHex(raw, .lower) });
    const cwd = std.Io.Dir.cwd();
    {
        const f = cwd.createFile(io, tmp, .{}) catch |e| return if (e == error.Canceled) error.Canceled else {};
        defer f.close(io);
        f.writeStreamingAll(io, manifest) catch |e| return if (e == error.Canceled) error.Canceled else {};
        // On disk before its name is: a crash must not leave an empty record under it.
        if (linux.errno(linux.fsync(f.handle)) != .SUCCESS) return;
    }
    cwd.rename(tmp, cwd, path, io) catch |e| {
        cwd.deleteFile(io, tmp) catch |d| std.log.debug("image store: {s} not removed: {t}", .{ tmp, d });
        if (e == error.Canceled) return error.Canceled;
    };
}

const max_config = 8 << 20;

/// A manifest or an index, the fields a pull reads.
pub const Manifest = struct {
    schemaVersion: u32 = 0,
    mediaType: []const u8 = "",
    manifests: ?[]const Descriptor = null,
    config: ?Descriptor = null,
    layers: ?[]const Descriptor = null,
};

pub const Descriptor = struct {
    mediaType: []const u8 = "",
    digest: []const u8,
    size: u64 = 0,
    platform: ?struct {
        architecture: []const u8 = "",
        os: []const u8 = "",
        variant: ?[]const u8 = null,
    } = null,
};

pub const Config = struct {
    architecture: []const u8 = "",
    os: []const u8 = "",
    config: ?Inner = null,
    rootfs: ?struct { diff_ids: []const []const u8 = &.{} } = null,

    pub const Inner = struct {
        Env: ?[]const []const u8 = null,
        User: ?[]const u8 = null,
        WorkingDir: ?[]const u8 = null,
    };
};

/// An image config, or `error.BadConfig`; out of memory is not a bad config.
fn parseConfig(arena: Allocator, raw: []const u8) error{ OutOfMemory, BadConfig }!Config {
    return std.json.parseFromSliceLeaky(Config, arena, raw, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.BadConfig,
    };
}

pub fn parseManifest(arena: Allocator, m: registry.Client.Manifest, why: *[]const u8) error{ OutOfMemory, BadManifest }!Manifest {
    const doc = std.json.parseFromSliceLeaky(Manifest, arena, m.bytes, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            why.* = "the registry's manifest is not one";
            return error.BadManifest;
        },
    };
    if (doc.schemaVersion != 2) {
        why.* = try std.fmt.allocPrint(arena, "manifest schema {d} is not supported (only 2: " ++
            "OCI and Docker's v2)", .{doc.schemaVersion});
        return error.BadManifest;
    }
    for ([_]?[]const Descriptor{ doc.manifests, doc.layers, if (doc.config) |cd| &.{cd} else null }) |list|
        if (list) |l| for (l) |d| if (!registry.validDigest(d.digest)) {
            why.* = try std.fmt.allocPrint(arena, "the manifest names a digest that is not sha256: {s}", .{d.digest});
            return error.BadManifest;
        };
    return doc;
}

/// The index's manifest for linux on `p`: an exact variant first, then one without a variant.
/// Attestations (platform `unknown/unknown`) never match.
pub fn pickPlatform(list: []const Descriptor, p: Platform) ?Descriptor {
    var loose: ?Descriptor = null;
    for (list) |d| {
        const dp = d.platform orelse continue;
        if (!std.mem.eql(u8, dp.os, "linux") or !std.mem.eql(u8, dp.architecture, p.architecture)) continue;
        const want = p.variant orelse return d;
        if (dp.variant) |v| {
            if (std.mem.eql(u8, v, want)) return d;
        } else if (loose == null) loose = d;
    }
    return loose;
}

/// The layer types a pull unpacks; the compression is found from each blob's first bytes.
fn layerType(media: []const u8) bool {
    const known = [_][]const u8{
        "application/vnd.oci.image.layer.v1.tar",
        "application/vnd.oci.image.layer.v1.tar+gzip",
        "application/vnd.oci.image.layer.v1.tar+zstd",
        "application/vnd.oci.image.layer.nondistributable.v1.tar+gzip",
        "application/vnd.docker.image.rootfs.diff.tar.gzip",
        "application/vnd.docker.image.rootfs.foreign.diff.tar.gzip",
    };
    for (known) |k| if (std.mem.eql(u8, media, k)) return true;
    return false;
}

/// Fetches an image's config and layers and unpacks them into the directory `Store.ensure` gives.
const Unpack = struct {
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    client: *registry.Client,
    store: Store,
    doc: Manifest,
    /// `doc` as the registry gave it: kept beside the rootfs (`manifest.json`), so that a push of
    /// an image built on this one can name these layers' blobs (`push.zig`).
    manifest: []const u8,
    owners: bool,
    keep_blobs: bool,
    gate: ?*admission.Gate = null,
    image: []const u8,
    bytes: u64 = 0,
    totals: layer.Totals = .{},
    why: []const u8 = "",

    fn make(ptr: *anyopaque, dir: []const u8) anyerror!void {
        const u: *Unpack = @ptrCast(@alignCast(ptr));
        const arena = u.arena;
        const io = u.io;
        const c = u.client;
        const cfg_desc = u.doc.config.?;
        const raw = try c.smallBlob(cfg_desc.digest, max_config);
        const cfg = parseConfig(arena, raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadConfig => {
                u.why = try std.fmt.allocPrint(arena, "{s}: its config is not an image config", .{u.image});
                return error.BadConfig;
            },
        };
        // The blobs have no job to hold them: an eviction stays out while any image unpacks.
        const blobs = try std.Io.Dir.cwd().createFile(io, try u.store.blobsLock(arena), .{ .truncate = false });
        defer blobs.close(io);
        if (linux.errno(linux.flock(blobs.handle, 1)) != .SUCCESS) return error.Locked;
        const layers = u.doc.layers.?;
        const diff_ids = if (cfg.rootfs) |r| r.diff_ids else &.{};
        if (diff_ids.len != layers.len) {
            u.why = try std.fmt.allocPrint(arena, "{s}: {d} layers but {d} diff ids in its config", .{
                u.image, layers.len, diff_ids.len,
            });
            return error.BadConfig;
        }
        const cwd = std.Io.Dir.cwd();
        const rootfs = try std.fmt.allocPrint(arena, "{s}/rootfs", .{dir});
        try cwd.createDirPath(io, rootfs);
        _ = linux.chmod(try arena.dupeSentinel(u8, rootfs, 0), 0o755);
        const rc = linux.open(try arena.dupeSentinel(u8, rootfs, 0), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
        const root: linux.fd_t = @intCast(rc);
        defer _ = linux.close(root);
        const ahead = try Prefetch.start(u, layers);
        defer ahead.stop(io);
        for (layers, diff_ids, 0..) |l, diff_id, i| {
            const n = i + 1;
            if (!layerType(l.mediaType)) {
                u.why = try std.fmt.allocPrint(arena, "{s}: layer {d} is a {s}, not a tar layer", .{ u.image, n, l.mediaType });
                return error.UnsupportedLayer;
            }
            var buf: [64 * 1024]u8 = undefined;
            var tail: Landing.Tail = .init(ahead.landing(i), io, &buf);
            layer.apply(u.gpa, io, root, &tail.interface, diff_id, .{ .owners = u.owners }, &u.totals) catch |e| {
                // A cancel is the job's stop, not a bad layer: nothing is said of it. One that came
                // while the blob was read reaches `layer` as a read that failed.
                if (e == error.Canceled or tail.canceled) return error.Canceled;
                // It unpacked what had not been checked yet: a download that failed, or came wrong,
                // is what is said, not what became of its bytes.
                if (e != error.FsFailed) {
                    tail.drain();
                    try ahead.wait(i);
                }
                if (e == error.FsFailed) if (layer.lastNoRoom()) |room| {
                    u.why = try std.fmt.allocPrint(arena, "{s}: no room in the store to unpack layer {d} ({s}): {s}", .{
                        u.image, n, l.digest, disk.noRoom(arena, u.store.root, room),
                    });
                    return room;
                };
                u.why = try std.fmt.allocPrint(arena, "{s}: layer {d} ({s}): {s}{s}", .{
                    u.image, n, l.digest, layer.describe(e),
                    if (e == error.FsFailed) try std.fmt.allocPrint(arena, " ({s}: {s})", .{
                        layer.last_fs_error.op, @tagName(layer.last_fs_error.errno),
                    }) else "",
                });
                return e;
            };
            tail.drain();
        }
        // Every blob whole, its digest right, and in the store: until then the rootfs has no name.
        for (0..layers.len) |i| try ahead.wait(i);
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/config.json", .{dir}), .data = raw });
        try cwd.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(arena, "{s}/manifest.json", .{dir}), .data = u.manifest });
    }
};

/// The layers' blobs fetched while they and the earlier ones unpack, `fetchers` at a time, in
/// order: each is read as it arrives (`landing`). A blob goes into the store (renamed into place
/// once it is whole and on disk), and `wait` says whether it did.
const Prefetch = struct {
    u: *Unpack,
    layers: []const Descriptor,
    slots: []Slot,
    next: std.atomic.Value(usize) = .init(0),
    group: std.Io.Group = .init,
    /// How many fetch tasks run. Without any, `wait` fetches in the caller.
    running: usize = 0,

    /// Downloads at once when there is no gate to ask (tests, `pullAt`): what it was before the pull
    /// chose them.
    const default_fetchers = 3;
    /// The most downloads at once. Measured on a 12-thread laptop against loopback servers
    /// (`WORKER_CAP` in `rust/zr-net/src/runtime.rs`): 8 streams as fast with 8 workers as with 12.
    /// Where a pull's layers unpack more slowly than they download, wider does nothing more.
    const max_fetchers = 8;

    const Slot = struct {
        done: std.Io.Event = .unset,
        landing: Landing = .{},
        path: []const u8,
        /// Bytes fetched (0 when the store had the blob).
        bytes: u64 = 0,
        err: ?anyerror = null,
        /// Why `err`, owned by `Unpack.gpa`.
        why: []const u8 = "",
    };

    fn start(u: *Unpack, layers: []const Descriptor) !*Prefetch {
        const p = try u.arena.create(Prefetch);
        const slots = try u.arena.alloc(Slot, layers.len);
        for (slots, layers) |*s, l| s.* = .{ .path = try u.store.blobPath(u.arena, l.digest) };
        p.* = .{ .u = u, .layers = layers, .slots = slots };
        var why: []const u8 = "no gate";
        const fetchers: u32 = if (u.gate) |g|
            g.fetchConcurrency(layers.len, zr_net.cores(), max_fetchers, &why)
        else
            default_fetchers;
        // Once per pull, for the jobs' logs: what was chosen and what limited it.
        std.log.info("native: {s}: {d} layers, fetching {d} at a time ({s}; {d} cores)", .{ u.image, layers.len, fetchers, why, zr_net.cores() });
        for (0..@min(fetchers, layers.len)) |_| {
            p.group.concurrent(u.io, run, .{p}) catch break;
            p.running += 1;
        }
        return p;
    }

    /// Lets the tasks go, whatever they are doing.
    fn stop(p: *Prefetch, io: std.Io) void {
        p.next.store(p.slots.len, .monotonic);
        p.group.cancel(io);
        for (p.slots) |*s| {
            s.landing.close(io, p.u.gpa);
            if (s.why.len > 0) p.u.gpa.free(s.why);
        }
    }

    /// Layer `i`'s blob, to be read as it arrives.
    fn landing(p: *Prefetch, i: usize) *Landing {
        const s = &p.slots[i];
        if (p.running == 0 and !s.done.isSet()) {
            var client = p.u.client.*;
            p.fetch(&client, p.u.arena, i, true);
        }
        return &s.landing;
    }

    /// Returns once layer `i`'s blob is in the store, or with why it is not.
    fn wait(p: *Prefetch, i: usize) !void {
        const s = &p.slots[i];
        try s.done.wait(p.u.io);
        p.u.bytes += s.bytes;
        if (s.err) |e| {
            if (s.why.len > 0) p.u.client.why = try p.u.arena.dupe(u8, s.why);
            return e;
        }
    }

    /// A fetch task: layers taken in turn until there are none, with a client and a memory of its
    /// own (the registry's conversation, `registry.Client`, is not for two threads).
    fn run(p: *Prefetch) void {
        var arena_state: std.heap.ArenaAllocator = .init(p.u.gpa);
        defer arena_state.deinit();
        var client = p.u.client.*;
        client.why = "";
        while (true) {
            const i = p.next.fetchAdd(1, .monotonic);
            if (i >= p.slots.len) return;
            _ = arena_state.reset(.retain_capacity);
            client.arena = arena_state.allocator();
            p.fetch(&client, arena_state.allocator(), i, p.u.keep_blobs);
        }
    }

    /// Layer `i`'s blob made sure of, the slot set and its event raised.
    fn fetch(p: *Prefetch, client: *registry.Client, arena: Allocator, i: usize, keep: bool) void {
        const s = &p.slots[i];
        defer s.done.set(p.u.io);
        // A reader waits for no more: `blob` has said so of one that came whole.
        defer s.landing.finish(p.u.io, false);
        if (!layerType(p.layers[i].mediaType)) return;
        s.bytes = p.blob(client, arena, p.layers[i], s, keep) catch |e| {
            s.err = e;
            if (client.why.len > 0) s.why = p.u.gpa.dupe(u8, client.why) catch "";
            return;
        };
    }

    /// The layer's blob in the store, fetched when it is not there yet: the bytes fetched.
    /// Unless it is to `keep`, one that is not there only passes to its unpacking.
    fn blob(p: *Prefetch, c: *registry.Client, arena: Allocator, l: Descriptor, s: *Slot, keep: bool) !u64 {
        const io = p.u.io;
        const cwd = std.Io.Dir.cwd();
        if (cwd.openFile(io, s.path, .{})) |f| {
            // Its last use, which an eviction goes by, on the file's own mtime.
            _ = linux.utimensat(f.handle, null, null, 0);
            const size = f.length(io) catch |e| {
                f.close(io);
                return e;
            };
            s.landing.begin(io, f, size);
            s.landing.finish(io, true);
            return 0;
        } else |e| if (e != error.FileNotFound) return e;
        if (!keep) {
            try s.landing.beginPassing(io, p.u.gpa);
            try c.blob(l.digest, l.size, null, &s.landing);
            s.landing.finish(io, true);
            return l.size;
        }
        const tmp = try p.u.store.blobTemp(arena, io, l.digest);
        const f = try cwd.createFile(io, tmp, .{ .exclusive = true, .read = true });
        s.landing.begin(io, f, 0);
        {
            errdefer cwd.deleteFile(io, tmp) catch {};
            try c.blob(l.digest, l.size, f, &s.landing);
            s.landing.finish(io, true);
            // On disk before its name is: a blob is trusted by its path, and an unpacked one is
            // not fetched again. A filesystem that delays allocation says it has no room here.
            const synced = linux.errno(linux.fsync(f.handle));
            if (synced != .SUCCESS) return disk.roomError(synced) orelse error.Sync;
        }
        try cwd.rename(tmp, cwd, s.path, io);
        return l.size;
    }
};

// --- tests ---

const testing = std.testing;

test "native oci tag record: it says whether the pull that made it refused local addresses" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const path = try std.fmt.allocPrint(arena, "{s}/tag", .{root});
    const digest = "sha256:" ++ @as([64]u8, @splat('a'));
    for ([_]net_client.Deny{ .local, .link_local, .none }) |deny| {
        try writeTag(arena, testing.io, path, digest, digest, deny);
        const got = (try readTag(arena, testing.io, path)).?;
        try testing.expectEqual(deny == .local, got.remote);
        try testing.expectEqualStrings(digest, got.manifest);
    }
}

test "native oci platform pick: linux on this architecture, its variant first, never an attestation" {
    const list = [_]Descriptor{
        .{ .digest = "sha256:a", .platform = .{ .architecture = "unknown", .os = "unknown" } },
        .{ .digest = "sha256:b", .platform = .{ .architecture = "arm", .os = "linux", .variant = "v7" } },
        .{ .digest = "sha256:c", .platform = .{ .architecture = "arm64", .os = "linux" } },
        .{ .digest = "sha256:d", .platform = .{ .architecture = "arm64", .os = "linux", .variant = "v8" } },
        .{ .digest = "sha256:e", .platform = .{ .architecture = "amd64", .os = "windows" } },
        .{ .digest = "sha256:f", .platform = .{ .architecture = "amd64", .os = "linux" } },
    };
    try testing.expectEqualStrings("sha256:f", pickPlatform(&list, .{ .architecture = "amd64" }).?.digest);
    try testing.expectEqualStrings("sha256:d", pickPlatform(&list, .{ .architecture = "arm64", .variant = "v8" }).?.digest);
    try testing.expectEqualStrings("sha256:c", pickPlatform(list[0..3], .{ .architecture = "arm64", .variant = "v8" }).?.digest);
    try testing.expect(pickPlatform(list[0..2], .{ .architecture = "amd64" }) == null);
    try testing.expect(hostPlatform() != null);
}

test "allocation failures: OCI manifests, indexes and image configs" {
    const af = @import("../../testing/alloc_failures.zig");
    const S = struct {
        fn manifest(a: Allocator, bytes: []const u8, ok: bool) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            var why: []const u8 = "";
            const m: registry.Client.Manifest = .{ .bytes = bytes, .media_type = "", .digest = "" };
            const doc = parseManifest(arena.allocator(), m, &why) catch |e| switch (e) {
                error.BadManifest => return if (ok) e else {},
                else => return e,
            };
            try testing.expect(ok and (doc.manifests != null or doc.layers != null));
        }
        fn config(a: Allocator, raw: []const u8) !void {
            var arena: af.Scratch = .init(a);
            defer arena.deinit();
            const cfg = try parseConfig(arena.allocator(), raw);
            try testing.expectEqual(@as(usize, 2), cfg.config.?.Env.?.len);
        }
    };
    const d = comptime "sha256:" ++ layer.repeat('a', 64);
    const index = std.fmt.comptimePrint(
        \\{{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[
        \\ {{"digest":"{s}","size":1,"platform":{{"architecture":"amd64","os":"linux"}}}},
        \\ {{"digest":"{s}","platform":{{"architecture":"arm64","os":"linux","variant":"v8"}},"annotations":{{"x":"y"}}}}]}}
    , .{ d, d });
    const image = std.fmt.comptimePrint(
        \\{{"schemaVersion":2,"config":{{"mediaType":"c","digest":"{s}"}},
        \\ "layers":[{{"mediaType":"application/vnd.oci.image.layer.v1.tar+gzip","digest":"{s}","size":3}}]}}
    , .{ d, d });
    try af.checkOne(S.manifest, .{ index, true });
    try af.checkOne(S.manifest, .{ image, true });
    // Refused, each with a message: schema 1, a digest that is not sha256, not JSON.
    try af.checkOne(S.manifest, .{ "{\"schemaVersion\":1}", false });
    try af.checkOne(S.manifest, .{ "{\"schemaVersion\":2,\"layers\":[{\"digest\":\"md5:x\"}]}", false });
    try af.checkOne(S.manifest, .{ "not json", false });
    try af.checkOne(S.config, .{
        \\{"architecture":"amd64","os":"linux","config":{"Env":["PATH=/bin","A=1"],"User":"u","WorkingDir":"/w"},
        \\ "rootfs":{"type":"layers","diff_ids":["sha256:1","sha256:2"]},"history":[{"created_by":"x"}]}
    });
}

test "native oci pull: a cancel while the store's secret is read never writes a fresh one over it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const store: Store = .{ .root = try tmp.dir.realPathFileAlloc(io, ".", arena) };
    try store.prepare(arena, io);
    const key = (try storeSecret(arena, io, store)).?;

    const Task = struct {
        store: Store,
        io: std.Io,
        got: (error{ OutOfMemory, Canceled }!?[32]u8) = null,

        fn run(t: *@This()) void {
            var ta: std.heap.ArenaAllocator = .init(testing.allocator);
            defer ta.deinit();
            // Waits until it is cancelled, then takes the cancel up again: it is pending when the
            // secret is read, as when a job is cancelled while its image is pulled.
            t.io.sleep(.fromSeconds(60), .awake) catch {};
            t.io.recancel();
            t.got = storeSecret(ta.allocator(), t.io, t.store);
        }
    };
    var t: Task = .{ .store = store, .io = io };
    var task = try io.concurrent(Task.run, .{&t});
    task.cancel(io);
    try testing.expectError(error.Canceled, t.got);
    // The key is the one every tag record was named under, not a fresh one.
    try testing.expectEqualSlices(u8, &key, &(try readSecret(arena, io, try std.fmt.allocPrint(arena, "{s}/oci/refs.key", .{store.root}))));
}
