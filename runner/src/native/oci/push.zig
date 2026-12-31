//! An image the runner holds, made into what a registry takes, and pushed (`docker push`). A job's
//! `docker build` leaves an image as directories (its layers in the native layer store, top first,
//! and its base image's flattened rootfs last) and a config (`docker_images.Image`); a registry
//! takes blobs named by their digests and a manifest naming them. This file makes the one into the
//! other and hands it to the registry client (`registry.Client.pushImage`), which speaks the
//! distribution protocol.
//!
//! - **A layer** is its directory as an OCI layer: a tar of its entries in byte order of names,
//!   overlay's whiteouts (a character device 0:0) as `.wh.<name>` and its opaque directories as
//!   `.wh..wh..opq` (the image spec's), owners as the image sees them (`LayerStore.Ids`: the
//!   canonical ids of a root runner's layers, or the runner's own user as root on a rootless one),
//!   file capabilities as `SCHILY.xattr.security.capability`, as Docker writes them. It is
//!   **gzip-compressed**: every registry and client takes gzip, where zstd is not yet everywhere.
//! - **Its digest is computed once.** The tar is hashed as it is written (the diff id the config
//!   lists) and the gzip stream as it is compressed (the blob's digest), in one pass, into a blob
//!   of the store (`Store.blobPath`); the two digests and the size are then kept beside the layer
//!   (`oci-blob`, as `Store.layerDigest` keeps a layer's digest), so a later push of the same
//!   layer, by this job or another, sends the same blob without making it again. A layer is never changed
//!   once published, so what was made of it stays true; a record whose blob was evicted is made
//!   again.
//! - **The base image** goes as the layers it was pulled as, when the store kept its manifest
//!   (`manifest.json`, written by the pull): the same digests, so a registry that has them (it is
//!   where the base came from, or a push before sent them) is asked for nothing but a `HEAD`, and
//!   one that has them in the base's repository mounts them from there (`Request.base`). A base
//!   whose blobs are not all to be had (evicted from the store, not mountable, not at the registry)
//!   goes as its flattened rootfs, made one layer like a built one.
//! - **The config** is the image's own (entrypoint, command, env, working directory, user) with the
//!   layers' diff ids and history, and the manifest is made from its digest and theirs
//!   (`registry.manifestOf`): real OCI digests, where the runner's own image ID was until now.

const std = @import("std");
const linux = std.os.linux;
const registry = @import("registry.zig");
const image = @import("image.zig");
const Store = @import("Store.zig");
const LayerStore = @import("../Store.zig");
const docker_images = @import("../docker_images.zig");
const net_client = @import("../../net_client.zig");

const Allocator = std.mem.Allocator;
const Sha256 = @import("../../sha256.zig").Sha256;

/// An image the runner holds, as a push takes it.
pub const Image = struct {
    /// Its layers' directories, top first, its base image's rootfs last (`docker_images.Image`).
    lowers: []const []const u8,
    config: docker_images.Config,
    /// When it was built, in milliseconds since the epoch.
    created_ms: i64,
    /// Its SLSA provenance predicate (`docker_images.Image.provenance`): with one, the tag names an
    /// image index of the image's manifest and an attestation manifest holding the predicate in an
    /// in-toto statement, as BuildKit's image exporter pushes it; without, the image's manifest.
    provenance: ?[]const u8 = null,
};

pub const Request = struct {
    /// Where it goes: `registry/repository:tag`.
    target: []const u8,
    /// From the client's `X-Registry-Auth` (`registry.parseRegistryAuth`); null for none.
    creds: ?registry.Credentials = null,
    /// The base image's reference (the build's `FROM`), when known: its layers are mounted from its
    /// repository when it is on the same registry.
    base: ?[]const u8 = null,
    /// How the layers' owners are written: a root runner's canonical ids, or a rootless runner's
    /// own user as root (`Backend.ids`).
    ids: LayerStore.Ids,
    platform: ?image.Platform = null,
    /// Addresses the push does not connect to (`registry.Client.deny`).
    deny: net_client.Deny = .none,
    /// `registry.PushOptions`.
    chunk_bytes: u64 = 0,
    progress: ?registry.Progress = null,
};

/// Pushes `img` to `req.target`. Its manifest's digest and size; on failure `why` says what went
/// wrong (never with the credentials). A cancel is returned as it is, with nothing said.
pub fn push(arena: Allocator, gpa: Allocator, io: std.Io, store: Store, img: Image, req: Request, why: *[]const u8) !registry.Pushed {
    std.debug.assert(img.lowers.len > 0);
    const ref = registry.parseRef(arena, req.target) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidImageReference => {
            why.* = try std.fmt.allocPrint(arena, "{s} is not an image reference", .{req.target});
            return error.InvalidImageReference;
        },
    };
    const platform = req.platform orelse image.hostPlatform() orelse {
        why.* = "this machine's architecture has no images";
        return error.UnsupportedPlatform;
    };
    try store.prepare(arena, io);
    // The blobs have no job to hold them: an eviction stays out while they are made and sent.
    const blobs_lock = try std.Io.Dir.cwd().createFile(io, try store.blobsLock(arena), .{ .truncate = false });
    defer blobs_lock.close(io);
    if (linux.errno(linux.flock(blobs_lock.handle, 1)) != .SUCCESS) return error.Locked;

    const base_ref: ?registry.Ref = if (req.base) |b| registry.parseRef(arena, b) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // Only a source to mount from: without it the layers are sent.
        error.InvalidImageReference => null,
    } else null;
    const mount_from: ?[]const u8 = if (base_ref) |b|
        (if (std.mem.eql(u8, b.host, ref.host) and !std.mem.eql(u8, b.repository, ref.repository)) b.repository else null)
    else
        null;
    var c: registry.Client = .{
        .arena = arena,
        .io = io,
        .ref = ref,
        .creds = req.creds,
        .access = .push,
        .mount_from = if (mount_from) |m| try arena.dupe([]const u8, &.{m}) else &.{},
        .deny = req.deny,
    };

    const made = try assemble(arena, gpa, io, store, img, req.ids, platform, &c, mount_from, why);
    const o: registry.PushOptions = .{ .chunk_bytes = req.chunk_bytes, .progress = req.progress };
    const pushed = if (img.provenance) |predicate|
        pushAttested(arena, &c, made.layers, made.config, platform, predicate, o)
    else
        c.pushImage(made.layers, made.config, o);
    return pushed catch |e| {
        // A cancel is the job's stop, not a push that failed: nothing is said of it.
        if (e == error.Canceled) return e;
        // What the registry said, else what failed.
        why.* = if (c.why.len > 0) c.why else try std.fmt.allocPrint(arena, "{f}: {s}", .{ ref, @errorName(e) });
        return e;
    };
}

const Assembled = struct { layers: []const registry.Blob, config: registry.Blob };

/// The image's layers as blobs (bottom first) and its config: the base as it was pulled when its
/// blobs can be had (from the store, or from `c`'s registry), else flattened; the build's layers
/// made blobs in the store.
fn assemble(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    store: Store,
    img: Image,
    ids: LayerStore.Ids,
    platform: image.Platform,
    c: ?*registry.Client,
    mount_from: ?[]const u8,
    why: *[]const u8,
) !Assembled {
    var layers: std.ArrayList(registry.Blob) = .empty;
    var diff_ids: std.ArrayList([]const u8) = .empty;
    var history: std.ArrayList(std.json.Value) = .empty;
    const created = try rfc3339(arena, img.created_ms);

    // The base: as it was pulled, or flattened.
    const base_dir = img.lowers[img.lowers.len - 1];
    if (try pulledBase(arena, io, c, store, base_dir, mount_from)) |b| {
        try layers.appendSlice(arena, b.layers);
        try diff_ids.appendSlice(arena, b.diff_ids);
        try history.appendSlice(arena, b.history);
    } else {
        const l = try layerBlob(arena, gpa, io, store, base_dir, ids, why);
        try layers.append(arena, l.blob);
        try diff_ids.append(arena, l.diff_id);
        try history.append(arena, try historyEntry(arena, created, "the base image's rootfs, flattened by zig-runner"));
    }
    // The build's layers, bottom first.
    var i = img.lowers.len - 1;
    while (i > 0) {
        i -= 1;
        const l = try layerBlob(arena, gpa, io, store, img.lowers[i], ids, why);
        try layers.append(arena, l.blob);
        try diff_ids.append(arena, l.diff_id);
        try history.append(arena, try historyEntry(arena, created, "zig-runner build"));
    }

    const config = try configOf(arena, img.config, created, platform, diff_ids.items, history.items);
    return .{ .layers = layers.items, .config = .{
        .digest = try registry.digestOf(arena, config),
        .size = config.len,
        .media_type = registry.oci_config,
        .bytes = config,
    } };
}

// --- an OCI layout: BuildKit's `oci` and `docker` exporters ---

/// What `layout` makes of an image.
pub const LayoutRequest = struct {
    /// The image's names, `registry/repository:tag`, each an entry of the index (and in
    /// `manifest.json`'s `RepoTags`); none for an index of one entry with no name.
    names: []const []const u8 = &.{},
    ids: LayerStore.Ids,
    platform: ?image.Platform = null,
    /// Docker's `manifest.json` too, as BuildKit's `docker` exporter writes it beside the layout.
    docker: bool = false,
};

/// An image as an OCI image layout (`blobs/sha256/*`, `index.json`, `oci-layout`), ready to be
/// written as a tar (`write`): the tar BuildKit's `oci` exporter sends the client, which
/// `docker buildx build --load` hands to `docker load`. Its blobs are the ones a push sends, so its
/// manifest's digest is the one a push of the image without provenance makes.
pub const Layout = struct {
    io: std.Io,
    /// The store's blobs held against an eviction until `deinit`; null for blobs all in memory.
    lock: ?std.Io.File = null,
    /// The layers, the config, the manifest.
    blobs: []const registry.Blob,
    manifest: registry.Blob,
    config: registry.Blob,
    index: []const u8,
    docker_manifest: ?[]const u8 = null,

    pub fn deinit(l: *Layout) void {
        if (l.lock) |f| f.close(l.io);
        l.lock = null;
    }

    /// The layout as a tar: BuildKit's order (its directories, the blobs by digest, `index.json`,
    /// `oci-layout`), each file read-only, owned by root, of time 0.
    pub fn write(l: *const Layout, w: *std.Io.Writer) !void {
        try ustarHead(w, "blobs/", '5', 0o755, 0);
        try ustarHead(w, "blobs/sha256/", '5', 0o755, 0);
        for (l.blobs, 0..) |b, i| {
            const hex = std.mem.cutPrefix(u8, b.digest, "sha256:") orelse return error.BadDigest;
            // A blob twice (two layers alike) is one file.
            if (for (l.blobs[0..i]) |o| {
                if (std.mem.eql(u8, o.digest, b.digest)) break true;
            } else false) continue;
            var name: [13 + 64]u8 = undefined;
            const path = std.fmt.bufPrint(&name, "blobs/sha256/{s}", .{hex}) catch return error.BadDigest;
            try ustarHead(w, path, '0', 0o444, b.size);
            if (b.bytes) |bytes| {
                if (bytes.len != b.size) return error.BlobChanged;
                try w.writeAll(bytes);
            } else {
                const p = b.path orelse return error.BlobMissing;
                const f = try std.Io.Dir.cwd().openFile(l.io, p, .{});
                defer f.close(l.io);
                var rbuf: [64 * 1024]u8 = undefined;
                var r = f.reader(l.io, &rbuf);
                const n = r.interface.streamRemaining(w) catch |e| switch (e) {
                    error.ReadFailed => return r.err orelse error.ReadFailed,
                    error.WriteFailed => return error.WriteFailed,
                };
                if (n != b.size) return error.BlobChanged;
            }
            try ustarPad(w, b.size);
        }
        try ustarFile(w, "index.json", l.index);
        try ustarFile(w, "oci-layout", "{\"imageLayoutVersion\":\"1.0.0\"}");
        if (l.docker_manifest) |m| try ustarFile(w, "manifest.json", m);
        try w.splatByteAll(0, 1024);
    }
};

/// `img` as an OCI layout: its blobs made, or taken, in the store, and held there until the
/// layout's `deinit`. The base goes as it was pulled when the store has its blobs, else flattened.
pub fn layout(arena: Allocator, gpa: Allocator, io: std.Io, store: Store, img: Image, req: LayoutRequest, why: *[]const u8) !Layout {
    std.debug.assert(img.lowers.len > 0);
    const platform = req.platform orelse image.hostPlatform() orelse {
        why.* = "this machine's architecture has no images";
        return error.UnsupportedPlatform;
    };
    try store.prepare(arena, io);
    const lock = try std.Io.Dir.cwd().createFile(io, try store.blobsLock(arena), .{ .truncate = false });
    errdefer lock.close(io);
    if (linux.errno(linux.flock(lock.handle, 1)) != .SUCCESS) return error.Locked;
    const made = try assemble(arena, gpa, io, store, img, req.ids, platform, null, null, why);
    var l = try layoutOf(arena, made.layers, made.config, platform, req.names, img.created_ms, req.docker);
    l.io = io;
    l.lock = lock;
    return l;
}

/// The layout of these blobs: the manifest made of them, and the index naming it.
pub fn layoutOf(
    arena: Allocator,
    layers: []const registry.Blob,
    config: registry.Blob,
    platform: image.Platform,
    names: []const []const u8,
    created_ms: i64,
    docker: bool,
) !Layout {
    const manifest_bytes = try registry.manifestOf(arena, config, layers);
    const manifest: registry.Blob = .{
        .digest = try registry.digestOf(arena, manifest_bytes),
        .size = manifest_bytes.len,
        .media_type = registry.oci_manifest,
        .bytes = manifest_bytes,
    };
    const blobs = try arena.alloc(registry.Blob, layers.len + 2);
    @memcpy(blobs[0..layers.len], layers);
    blobs[layers.len] = config;
    blobs[layers.len + 1] = manifest;

    var out: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    const created = try rfc3339(arena, created_ms);
    js.beginObject() catch return error.OutOfMemory;
    js.objectField("schemaVersion") catch return error.OutOfMemory;
    js.write(2) catch return error.OutOfMemory;
    js.objectField("mediaType") catch return error.OutOfMemory;
    js.write(oci_index) catch return error.OutOfMemory;
    js.objectField("manifests") catch return error.OutOfMemory;
    js.beginArray() catch return error.OutOfMemory;
    for (if (names.len == 0) &[_][]const u8{""} else names) |name| {
        const tag: ?[]const u8 = if (name.len == 0) null else if (registry.parseRef(arena, name)) |ref| ref.tag else |e| switch (e) {
            error.OutOfMemory => return e,
            error.InvalidImageReference => null,
        };
        writeEntry(&js, manifest, platform, name, tag, created) catch return error.OutOfMemory;
    }
    js.endArray() catch return error.OutOfMemory;
    js.endObject() catch return error.OutOfMemory;
    var docker_manifest: ?[]const u8 = null;
    if (docker) {
        var m: std.Io.Writer.Allocating = .init(arena);
        var mj: std.json.Stringify = .{ .writer = &m.writer };
        writeDockerManifest(&mj, arena, layers, config, names) catch return error.OutOfMemory;
        docker_manifest = m.written();
    }
    return .{
        .io = undefined,
        .blobs = blobs,
        .manifest = manifest,
        .config = config,
        .index = out.written(),
        .docker_manifest = docker_manifest,
    };
}

/// The index's entry of the manifest under `name`, as BuildKit's annotations say it.
fn writeEntry(js: *std.json.Stringify, manifest: registry.Blob, platform: image.Platform, name: []const u8, tag: ?[]const u8, created: []const u8) !void {
    try js.beginObject();
    try js.objectField("mediaType");
    try js.write(manifest.media_type);
    try js.objectField("digest");
    try js.write(manifest.digest);
    try js.objectField("size");
    try js.write(manifest.size);
    try js.objectField("annotations");
    try js.beginObject();
    if (name.len > 0) {
        try js.objectField("io.containerd.image.name");
        try js.write(name);
    }
    try js.objectField("org.opencontainers.image.created");
    try js.write(created);
    if (tag) |t| {
        try js.objectField("org.opencontainers.image.ref.name");
        try js.write(t);
    }
    try js.endObject();
    try js.objectField("platform");
    try js.beginObject();
    try js.objectField("architecture");
    try js.write(platform.architecture);
    try js.objectField("os");
    try js.write("linux");
    if (platform.variant) |v| {
        try js.objectField("variant");
        try js.write(v);
    }
    try js.endObject();
    try js.endObject();
}

/// Docker's `manifest.json` of these blobs under `names` (`RepoTags`, as Docker writes them:
/// `mendhak/http-https-echo:testing`, Docker Hub's names short), for a layout whose index names
/// them in full (`docker save`, `docker_api.zig`).
pub fn dockerManifest(arena: Allocator, layers: []const registry.Blob, config: registry.Blob, names: []const []const u8) Allocator.Error![]const u8 {
    var m: std.Io.Writer.Allocating = .init(arena);
    var mj: std.json.Stringify = .{ .writer = &m.writer };
    writeDockerManifest(&mj, arena, layers, config, names) catch return error.OutOfMemory;
    return m.written();
}

/// Docker's `manifest.json`: the config and the layers by their paths in the tar.
fn writeDockerManifest(js: *std.json.Stringify, arena: Allocator, layers: []const registry.Blob, config: registry.Blob, names: []const []const u8) !void {
    const path = struct {
        fn f(a: Allocator, digest: []const u8) ![]const u8 {
            return std.fmt.allocPrint(a, "blobs/sha256/{s}", .{std.mem.cutPrefix(u8, digest, "sha256:") orelse digest});
        }
    }.f;
    try js.beginArray();
    try js.beginObject();
    try js.objectField("Config");
    try js.write(try path(arena, config.digest));
    try js.objectField("RepoTags");
    try js.beginArray();
    for (names) |n| try js.write(n);
    try js.endArray();
    try js.objectField("Layers");
    try js.beginArray();
    for (layers) |l| try js.write(try path(arena, l.digest));
    try js.endArray();
    try js.endObject();
    try js.endArray();
}

fn ustarFile(w: *std.Io.Writer, name: []const u8, bytes: []const u8) !void {
    try ustarHead(w, name, '0', 0o444, bytes.len);
    try w.writeAll(bytes);
    try ustarPad(w, bytes.len);
}

fn ustarHead(w: *std.Io.Writer, name: []const u8, typeflag: u8, mode: u32, size: u64) !void {
    std.debug.assert(name.len <= 100);
    var b: [512]u8 = @splat(0);
    @memcpy(b[0..name.len], name);
    octal(b[100..108], mode);
    octal(b[108..116], 0);
    octal(b[116..124], 0);
    octal(b[124..136], size);
    octal(b[136..148], 0);
    b[156] = typeflag;
    @memcpy(b[257..265], "ustar\x0000");
    @memset(b[148..156], ' ');
    var sum: u32 = 0;
    for (b) |c| sum += c;
    octal(b[148..155], sum);
    try w.writeAll(&b);
}

fn ustarPad(w: *std.Io.Writer, size: u64) !void {
    const rest = std.math.comptimeMod(size, 512);
    if (rest > 0) try w.splatByteAll(0, @as(usize, 512) - rest);
}

pub const in_toto = "application/vnd.in-toto+json";
pub const oci_index = "application/vnd.oci.image.index.v1+json";
pub const slsa_v02 = "https://slsa.dev/provenance/v0.2";

/// The image, then its provenance, as BuildKit's image exporter pushes them with
/// `attest:provenance`: the image's manifest and an attestation manifest by their digests, and an
/// image index of both at the tag. The attestation manifest (platform `unknown/unknown`, as
/// Docker's) has one layer, an in-toto statement whose subject is the image's manifest.
fn pushAttested(
    arena: Allocator,
    c: *registry.Client,
    layers: []const registry.Blob,
    config: registry.Blob,
    platform: image.Platform,
    predicate: []const u8,
    o: registry.PushOptions,
) !registry.Pushed {
    if (c.ref.digest != null) {
        c.why = try std.fmt.allocPrint(arena, "{f}: a push names a tag, not a digest", .{c.ref});
        return error.InvalidImageReference;
    }
    for (layers) |l| try c.pushBlob(l, o);
    try c.pushBlob(config, .{ .chunk_bytes = o.chunk_bytes });
    const manifest = try registry.manifestOf(arena, config, layers);
    const image_digest = try registry.digestOf(arena, manifest);
    try c.putManifest(image_digest, registry.oci_manifest, manifest, image_digest);

    const statement = try statementOf(arena, c.ref, platform, image_digest, predicate);
    const statement_blob: registry.Blob = .{
        .digest = try registry.digestOf(arena, statement),
        .size = statement.len,
        .media_type = in_toto,
        .bytes = statement,
    };
    const att_config_bytes = try std.fmt.allocPrint(arena, "{{\"architecture\":\"unknown\",\"os\":\"unknown\"," ++
        "\"config\":{{}},\"rootfs\":{{\"type\":\"layers\",\"diff_ids\":[\"{s}\"]}}}}", .{statement_blob.digest});
    const att_config: registry.Blob = .{
        .digest = try registry.digestOf(arena, att_config_bytes),
        .size = att_config_bytes.len,
        .media_type = registry.oci_config,
        .bytes = att_config_bytes,
    };
    try c.pushBlob(statement_blob, .{ .chunk_bytes = o.chunk_bytes });
    try c.pushBlob(att_config, .{ .chunk_bytes = o.chunk_bytes });
    const att = try std.fmt.allocPrint(arena, "{{\"schemaVersion\":2,\"mediaType\":\"{s}\"," ++
        "\"config\":{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}}}," ++
        "\"layers\":[{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}," ++
        "\"annotations\":{{\"in-toto.io/predicate-type\":\"{s}\"}}}}]}}", .{
        registry.oci_manifest, registry.oci_config,   att_config.digest,   att_config.size,
        in_toto,               statement_blob.digest, statement_blob.size, slsa_v02,
    });
    const att_digest = try registry.digestOf(arena, att);
    try c.putManifest(att_digest, registry.oci_manifest, att, att_digest);

    const variant = if (platform.variant) |v| try std.fmt.allocPrint(arena, ",\"variant\":\"{s}\"", .{v}) else "";
    const index = try std.fmt.allocPrint(arena, "{{\"schemaVersion\":2,\"mediaType\":\"{s}\",\"manifests\":[" ++
        "{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}," ++
        "\"platform\":{{\"architecture\":\"{s}\",\"os\":\"linux\"{s}}}}}," ++
        "{{\"mediaType\":\"{s}\",\"digest\":\"{s}\",\"size\":{d}," ++
        "\"annotations\":{{\"vnd.docker.reference.digest\":\"{s}\",\"vnd.docker.reference.type\":\"attestation-manifest\"}}," ++
        "\"platform\":{{\"architecture\":\"unknown\",\"os\":\"unknown\"}}}}]}}", .{
        oci_index,
        registry.oci_manifest,
        image_digest,
        manifest.len,
        platform.architecture,
        variant,
        registry.oci_manifest,
        att_digest,
        att.len,
        image_digest,
    });
    const index_digest = try registry.digestOf(arena, index);
    try c.putManifest(c.ref.tag, oci_index, index, index_digest);
    return .{ .digest = index_digest, .size = index.len };
}

/// The in-toto statement of `predicate` (SLSA v0.2 provenance) about the image manifest
/// `subject`: named as BuildKit names it, `pkg:docker/<repository>@<tag>?platform=...`.
fn statementOf(arena: Allocator, ref: registry.Ref, platform: image.Platform, subject: []const u8, predicate: []const u8) ![]const u8 {
    const name = try std.fmt.allocPrint(arena, "pkg:docker/{s}/{s}@{s}?platform=linux%2F{s}", .{
        ref.registry, ref.repository, ref.tag, platform.architecture,
    });
    const hex = std.mem.cutPrefix(u8, subject, "sha256:") orelse subject;
    return std.fmt.allocPrint(arena, "{{\"_type\":\"https://in-toto.io/Statement/v0.1\",\"predicateType\":\"{s}\"," ++
        "\"subject\":[{{\"name\":{f},\"digest\":{{\"sha256\":\"{s}\"}}}}],\"predicate\":{s}}}", .{
        slsa_v02, std.json.fmt(name, .{}), hex, predicate,
    });
}

/// A layer as a blob: its descriptor, and the digest of its tar (the config's diff id).
const LayerBlob = struct { blob: registry.Blob, diff_id: []const u8 };

/// The record kept beside a layer's directory once it was made a blob: `<digest> <diff id> <size>`.
const record_name = "oci-blob";

/// The layer directory `dir` as a gzip-compressed OCI layer in the store's blobs: made once, and
/// then taken from its record (`record_name`) for as long as its blob is in the store.
fn layerBlob(arena: Allocator, gpa: Allocator, io: std.Io, store: Store, dir: []const u8, ids: LayerStore.Ids, why: *[]const u8) !LayerBlob {
    const cwd = std.Io.Dir.cwd();
    const record = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.fs.path.dirname(dir) orelse ".", record_name });
    if (try readRecord(arena, io, store, record)) |kept| return kept;

    const tmp = try store.blobTemp(arena, io, "sha256:layer");
    const file = try cwd.createFile(io, tmp, .{ .exclusive = true });
    var keep = false;
    defer if (!keep) removeTemp(io, tmp);
    const made = made: {
        defer file.close(io);
        const m = try writeLayer(arena, gpa, io, file, dir, ids, why);
        // On disk before its name is: a blob is trusted by its path.
        if (linux.errno(linux.fsync(file.handle)) != .SUCCESS) return error.Sync;
        break :made m;
    };
    const digest = try hexDigest(arena, made.digest);
    const diff_id = try hexDigest(arena, made.diff_id);
    try cwd.rename(tmp, cwd, try store.blobPath(arena, digest), io);
    keep = true;
    const blob: registry.Blob = .{
        .digest = digest,
        .size = made.size,
        .media_type = registry.oci_layer_gzip,
        .path = try store.blobPath(arena, digest),
    };
    // Kept for the next push; a record not written costs only the making again.
    writeRecord(arena, io, record, digest, diff_id, made.size) catch |e| {
        if (e == error.Canceled) return e;
        std.log.debug("push: the record {s} not written: {t}", .{ record, e });
    };
    return .{ .blob = blob, .diff_id = diff_id };
}

/// A file of the push's own made aside, removed; one left (the store's sweep of `.tmp-*` takes a
/// blob's) is no failure of the push. A cancel the removal met is the job's still: it is put back.
fn removeTemp(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch |e| {
        if (e == error.Canceled) return io.recancel();
        std.log.debug("push: {s} not removed: {t}", .{ path, e });
    };
}

fn hexDigest(arena: Allocator, sum: [32]u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});
}

/// The record's layer, when its blob is in the store with its size; null otherwise.
fn readRecord(arena: Allocator, io: std.Io, store: Store, record: []const u8) !?LayerBlob {
    const text = std.Io.Dir.cwd().readFileAlloc(io, record, arena, .limited(256)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return null,
    };
    var it = std.mem.tokenizeAny(u8, text, " \n");
    const digest = it.next() orelse return null;
    const diff_id = it.next() orelse return null;
    const size = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
    if (!registry.validDigest(digest) or !registry.validDigest(diff_id)) return null;
    const path = try store.blobPath(arena, digest);
    if (try fileSize(arena, path) != size) return null;
    return .{
        .blob = .{ .digest = digest, .size = size, .media_type = registry.oci_layer_gzip, .path = path },
        .diff_id = diff_id,
    };
}

fn writeRecord(arena: Allocator, io: std.Io, record: []const u8, digest: []const u8, diff_id: []const u8, size: u64) !void {
    // Written aside and renamed, so a reader never sees half of it.
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const tmp = try std.fmt.allocPrint(arena, "{s}.{s}", .{ record, &std.fmt.bytesToHex(raw, .lower) });
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = tmp, .data = try std.fmt.allocPrint(arena, "{s} {s} {d}\n", .{ digest, diff_id, size }) });
    cwd.rename(tmp, cwd, record, io) catch |e| {
        removeTemp(io, tmp);
        return e;
    };
}

/// The size of the file at `path`, or null when there is none.
fn fileSize(arena: Allocator, path: []const u8) !?u64 {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, try arena.dupeSentinel(u8, path, 0), linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true, .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or st.mode & linux.S.IFMT != linux.S.IFREG) return null;
    return st.size;
}

// --- the base image ---

const Base = struct {
    layers: []const registry.Blob,
    diff_ids: []const []const u8,
    history: []const std.json.Value,
};

/// The base `dir` as the layers it was pulled as, when it is a pulled image's rootfs whose manifest
/// the store kept and each of whose blobs can be had: from the store, by a mount from `mount_from`,
/// or at the registry already (a `HEAD`). Null otherwise: the base then goes flattened.
fn pulledBase(arena: Allocator, io: std.Io, client: ?*registry.Client, store: Store, dir: []const u8, mount_from: ?[]const u8) !?Base {
    const images_dir = try std.fmt.allocPrint(arena, "{s}/oci/images/", .{store.root});
    const name = std.mem.cutPrefix(u8, dir, images_dir) orelse return null;
    const key = std.mem.cutSuffix(u8, name, "/rootfs") orelse return null;
    if (key.len == 0 or std.mem.indexOfScalar(u8, key, '/') != null) return null;
    const read = struct {
        fn f(a: Allocator, i: std.Io, p: []const u8) !?[]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(i, p, a, .limited(registry.max_manifest)) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled => |x| return x,
                else => null,
            };
        }
    }.f;
    const manifest_text = (try read(arena, io, try std.fmt.allocPrint(arena, "{s}{s}/manifest.json", .{ images_dir, key }))) orelse return null;
    const config_text = (try read(arena, io, try std.fmt.allocPrint(arena, "{s}{s}/config.json", .{ images_dir, key }))) orelse return null;
    const Desc = struct { mediaType: []const u8 = "", digest: []const u8, size: u64 };
    const M = struct { layers: []const Desc };
    const man = std.json.parseFromSliceLeaky(M, arena, manifest_text, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    const cfg = std.json.parseFromSliceLeaky(std.json.Value, arena, config_text, .{}) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (cfg != .object) return null;
    const rootfs = cfg.object.get("rootfs") orelse return null;
    if (rootfs != .object) return null;
    const ids_v = rootfs.object.get("diff_ids") orelse return null;
    if (ids_v != .array or ids_v.array.items.len != man.layers.len) return null;
    const diff_ids = try arena.alloc([]const u8, man.layers.len);
    for (diff_ids, ids_v.array.items) |*d, v| {
        if (v != .string or !registry.validDigest(v.string)) return null;
        d.* = v.string;
    }
    const layers = try arena.alloc(registry.Blob, man.layers.len);
    for (layers, man.layers) |*l, d| {
        if (!registry.validDigest(d.digest)) return null;
        const media = pushedLayerType(d.mediaType) orelse return null;
        const path = try store.blobPath(arena, d.digest);
        const local = try fileSize(arena, path) == d.size;
        l.* = .{
            .digest = d.digest,
            .size = d.size,
            .media_type = media,
            .path = if (local) path else null,
            .from = mount_from,
        };
        // Neither here nor mountable: only the registry's having it already lets the base go as
        // it was pulled. A mount that the registry turns down is found only in the push, which
        // then says the blob is missing.
        if (!local and mount_from == null) {
            // No registry to ask (a layout): only the store's blobs will do.
            const c = client orelse return null;
            const there = c.blobExists(d.digest) catch |e| {
                if (e == error.Canceled or e == error.OutOfMemory) return e;
                // Its failure is the push's to meet and say, with the first blob it asks about.
                c.why = "";
                return null;
            };
            if (!there) return null;
        }
    }
    const history: []const std.json.Value = if (cfg.object.get("history")) |h|
        (if (h == .array) h.array.items else &.{})
    else
        &.{};
    return .{ .layers = layers, .diff_ids = diff_ids, .history = history };
}

/// A pulled layer's media type as an OCI manifest names it; null for one that is not a tar layer
/// a push can send as it is (a foreign layer, whose blob is not the registry's to hold).
fn pushedLayerType(media: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, media, "application/vnd.docker.image.rootfs.diff.tar.gzip")) return registry.oci_layer_gzip;
    for ([_][]const u8{
        registry.oci_layer_gzip,
        "application/vnd.oci.image.layer.v1.tar+zstd",
        "application/vnd.oci.image.layer.v1.tar",
    }) |k| if (std.mem.eql(u8, media, k)) return k;
    return null;
}

// --- the config ---

/// The image's OCI config: its platform, what it runs as, and its layers' diff ids and history.
fn configOf(
    arena: Allocator,
    cfg: docker_images.Config,
    created: []const u8,
    platform: image.Platform,
    diff_ids: []const []const u8,
    history: []const std.json.Value,
) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var js: std.json.Stringify = .{ .writer = &out.writer };
    writeConfig(&js, cfg, created, platform, diff_ids, history) catch return error.OutOfMemory;
    return out.written();
}

fn writeConfig(
    js: *std.json.Stringify,
    cfg: docker_images.Config,
    created: []const u8,
    platform: image.Platform,
    diff_ids: []const []const u8,
    history: []const std.json.Value,
) !void {
    try js.beginObject();
    try js.objectField("created");
    try js.write(created);
    try js.objectField("architecture");
    try js.write(platform.architecture);
    if (platform.variant) |v| {
        try js.objectField("variant");
        try js.write(v);
    }
    try js.objectField("os");
    try js.write("linux");
    try js.objectField("config");
    try js.beginObject();
    if (cfg.user.len > 0) {
        try js.objectField("User");
        try js.write(cfg.user);
    }
    if (cfg.env.len > 0) {
        try js.objectField("Env");
        try js.write(cfg.env);
    }
    if (cfg.entrypoint.len > 0) {
        try js.objectField("Entrypoint");
        try js.write(cfg.entrypoint);
    }
    if (cfg.cmd.len > 0) {
        try js.objectField("Cmd");
        try js.write(cfg.cmd);
    }
    if (cfg.workdir.len > 0) {
        try js.objectField("WorkingDir");
        try js.write(cfg.workdir);
    }
    if (cfg.labels.len > 0) {
        try js.objectField("Labels");
        try js.beginObject();
        for (cfg.labels) |l| {
            try js.objectField(l.name);
            try js.write(l.value);
        }
        try js.endObject();
    }
    if (cfg.healthcheck) |h| {
        try js.objectField("Healthcheck");
        try js.write(h);
    }
    try cfg.declared.write(js);
    try js.endObject();
    try js.objectField("rootfs");
    try js.beginObject();
    try js.objectField("type");
    try js.write("layers");
    try js.objectField("diff_ids");
    try js.write(diff_ids);
    try js.endObject();
    try js.objectField("history");
    try js.write(history);
    try js.endObject();
}

fn historyEntry(arena: Allocator, created: []const u8, by: []const u8) !std.json.Value {
    var o: std.json.ObjectMap = .empty;
    try o.put(arena, "created", .{ .string = created });
    try o.put(arena, "created_by", .{ .string = by });
    return .{ .object = o };
}

/// `YYYY-MM-DDTHH:MM:SSZ`, as an image config's times are written.
fn rfc3339(arena: Allocator, ms: i64) ![]const u8 {
    const secs = std.math.lossyCast(u64, @divFloor(ms, 1000));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,              md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

// --- a layer's tar ---

const Made = struct { digest: [32]u8, diff_id: [32]u8, size: u64 };

/// `dir` as a gzip-compressed tar into `file`: the tar hashed as it goes into the compressor (the
/// diff id), the compressed stream hashed as it goes into the file (the digest).
fn writeLayer(arena: Allocator, gpa: Allocator, io: std.Io, file: std.Io.File, dir: []const u8, ids: LayerStore.Ids, why: *[]const u8) !Made {
    var file_buf: [64 * 1024]u8 = undefined;
    var fw = file.writer(io, &file_buf);
    var digest_buf: [64 * 1024]u8 = undefined;
    var digest_w = fw.interface.hashed(Sha256.init(.{}), &digest_buf);
    const window = try gpa.alloc(u8, std.compress.flate.max_window_len);
    defer gpa.free(window);
    // Its tables are some hundreds of KiB: not for the stack.
    const z = try gpa.create(std.compress.flate.Compress);
    defer gpa.destroy(z);
    z.* = std.compress.flate.Compress.init(&digest_w.writer, window, .gzip, .default) catch return writeError(&fw);
    var diff_buf: [64 * 1024]u8 = undefined;
    var diff_w = z.writer.hashed(Sha256.init(.{}), &diff_buf);
    var walk: std.heap.ArenaAllocator = .init(gpa);
    defer walk.deinit();
    var t: Tar = .{ .arena = walk.allocator(), .io = io, .w = &diff_w.writer, .ids = ids };
    t.tree(dir) catch |e| switch (e) {
        error.WriteFailed => return writeError(&fw),
        // A cancel is the job's stop, not a layer that cannot be read: nothing is said of it.
        error.OutOfMemory, error.Canceled => |x| return x,
        else => {
            why.* = try std.fmt.allocPrint(arena, "the layer {s} could not be read: {s}{s}{s}", .{
                dir, @errorName(e), if (t.at.len > 0) " at " else "", t.at,
            });
            return e;
        },
    };
    diff_w.writer.flush() catch return writeError(&fw);
    z.finish() catch return writeError(&fw);
    digest_w.writer.flush() catch return writeError(&fw);
    fw.interface.flush() catch return writeError(&fw);
    return .{ .digest = digest_w.hasher.finalResult(), .diff_id = diff_w.hasher.finalResult(), .size = fw.pos };
}

/// What a write into the layer's file failed for: the file's own error (a cancel among them, which
/// is returned as it is), or a write that failed.
fn writeError(fw: *const std.Io.File.Writer) anyerror {
    return fw.err orelse error.WriteFailed;
}

/// A layer directory's entries written as an OCI layer's tar (see the file's comment).
const Tar = struct {
    arena: Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    ids: LayerStore.Ids,
    /// A regular file's first path in the tar by its inode, for the hard links after it.
    links: std.AutoHashMapUnmanaged(Inode, []const u8) = .empty,
    /// The entry being written, for the message of a failure.
    at: []const u8 = "",

    const Inode = struct { major: u32, minor: u32, ino: u64 };
    const max_depth = 256;
    const block = 512;

    fn tree(t: *Tar, dir: []const u8) !void {
        const fd = try LayerStore.openRoot(t.arena, dir);
        defer _ = linux.close(fd);
        if (try isOpaque(t.arena, fd, ".")) try t.header(.{ .path = ".wh..wh..opq", .typeflag = '0', .mode = 0 });
        try t.walk(fd, "", 0);
        // The end of the archive: two empty blocks.
        try t.w.splatByteAll(0, 2 * block);
    }

    fn walk(t: *Tar, fd: linux.fd_t, rel: []const u8, depth: u32) anyerror!void {
        if (depth > max_depth) return error.TooDeep;
        for (try list(t.arena, t.io, fd)) |n| {
            const path = try std.fmt.allocPrint(t.arena, "{s}{s}", .{ rel, n.name });
            t.at = path;
            const st = n.st;
            const kind = st.mode & linux.S.IFMT;
            var h: Header = .{
                .path = path,
                .typeflag = '0',
                .mode = st.mode & 0o7777,
                .uid = t.ids.inside(st.uid),
                .gid = t.ids.inside(st.gid),
                .mtime = st.mtime.sec,
            };
            switch (kind) {
                linux.S.IFDIR => {
                    h.path = try std.fmt.allocPrint(t.arena, "{s}/", .{path});
                    h.typeflag = '5';
                    try t.header(h);
                    if (try isOpaque(t.arena, fd, n.name))
                        try t.header(.{ .path = try std.fmt.allocPrint(t.arena, "{s}/.wh..wh..opq", .{path}), .typeflag = '0', .mode = 0, .uid = h.uid, .gid = h.gid, .mtime = h.mtime });
                    const sub = try LayerStore.openDirAt(fd, n.name);
                    defer _ = linux.close(sub);
                    try t.walk(sub, h.path, depth + 1);
                },
                linux.S.IFREG => {
                    const inode: Inode = .{ .major = st.dev_major, .minor = st.dev_minor, .ino = st.ino };
                    if (st.nlink > 1) {
                        if (t.links.get(inode)) |first| {
                            h.typeflag = '1';
                            h.link = first;
                            try t.header(h);
                            continue;
                        }
                        try t.links.put(t.arena, inode, path);
                    }
                    h.size = st.size;
                    h.caps = try capability(t.arena, fd, n.name);
                    try t.header(h);
                    try t.content(fd, n.name, st.size);
                },
                linux.S.IFLNK => {
                    var buf: [linux.PATH_MAX]u8 = undefined;
                    const got = linux.readlinkat(fd, n.name, &buf, buf.len);
                    if (linux.errno(got) != .SUCCESS) return error.ReadLink;
                    h.typeflag = '2';
                    h.link = try t.arena.dupe(u8, buf[0..got]);
                    try t.header(h);
                },
                linux.S.IFCHR, linux.S.IFBLK => {
                    // Overlay's whiteout is the image spec's `.wh.` file.
                    if (kind == linux.S.IFCHR and st.rdev_major == 0 and st.rdev_minor == 0) {
                        h.path = try std.fmt.allocPrint(t.arena, "{s}.wh.{s}", .{ rel, n.name });
                        h.mode = 0;
                        try t.header(h);
                        continue;
                    }
                    h.typeflag = if (kind == linux.S.IFCHR) '3' else '4';
                    h.major = st.rdev_major;
                    h.minor = st.rdev_minor;
                    try t.header(h);
                },
                linux.S.IFIFO => {
                    h.typeflag = '6';
                    try t.header(h);
                },
                // A socket is no file a layer holds (Docker leaves them out too).
                else => {},
            }
        }
    }

    /// A regular file's `size` bytes and the padding to the next block. A file whose size is not
    /// what it was when listed is an error: a published layer never changes, so it is not one.
    fn content(t: *Tar, dir: linux.fd_t, name: [:0]const u8, size: u64) !void {
        const rc = linux.openat(dir, name, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.Open;
        const f = std.math.cast(linux.fd_t, rc) orelse return error.Open;
        defer _ = linux.close(f);
        var buf: [64 * 1024]u8 = undefined;
        var left = size;
        while (left > 0) {
            const got = linux.read(f, &buf, @min(buf.len, left));
            switch (linux.errno(got)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return error.Read,
            }
            if (got == 0) return error.FileChanged;
            try t.w.writeAll(buf[0..got]);
            left -= got;
        }
        try t.pad(size);
    }

    fn pad(t: *Tar, size: u64) !void {
        const rest = std.math.lossyCast(usize, size % block);
        if (rest > 0) try t.w.splatByteAll(0, block - rest);
    }

    const Header = struct {
        path: []const u8,
        link: []const u8 = "",
        typeflag: u8,
        mode: u32,
        uid: u32 = 0,
        gid: u32 = 0,
        size: u64 = 0,
        mtime: i64 = 0,
        major: u32 = 0,
        minor: u32 = 0,
        /// `security.capability`'s value.
        caps: ?[]const u8 = null,
    };

    /// ustar's fields' limits: what does not fit goes in a PAX header before it.
    const max_name = 100;
    const max_octal_7 = 0o7777777;
    const max_octal_11 = 0o77777777777;

    /// An entry's header: a PAX header first for what ustar cannot hold (a long path or link, a
    /// large size or id, a capability), then the ustar header with what it can.
    fn header(t: *Tar, h: Header) !void {
        var pax: std.Io.Writer.Allocating = .init(t.arena);
        if (h.path.len > max_name) try paxRecord(&pax.writer, "path", h.path);
        if (h.link.len > max_name) try paxRecord(&pax.writer, "linkpath", h.link);
        if (h.size > max_octal_11) try paxRecord(&pax.writer, "size", try std.fmt.allocPrint(t.arena, "{d}", .{h.size}));
        if (h.uid > max_octal_7) try paxRecord(&pax.writer, "uid", try std.fmt.allocPrint(t.arena, "{d}", .{h.uid}));
        if (h.gid > max_octal_7) try paxRecord(&pax.writer, "gid", try std.fmt.allocPrint(t.arena, "{d}", .{h.gid}));
        if (h.caps) |c| try paxRecord(&pax.writer, "SCHILY.xattr.security.capability", c);
        const records = pax.written();
        if (records.len > 0) {
            try t.ustar(.{ .path = "PaxHeader", .typeflag = 'x', .mode = 0o644, .size = records.len });
            try t.w.writeAll(records);
            try t.pad(records.len);
        }
        try t.ustar(h);
    }

    fn ustar(t: *Tar, h: Header) !void {
        var b: [block]u8 = @splat(0);
        const name = h.path[0..@min(h.path.len, max_name)];
        @memcpy(b[0..name.len], name);
        octal(b[100..108], h.mode);
        octal(b[108..116], @min(h.uid, max_octal_7));
        octal(b[116..124], @min(h.gid, max_octal_7));
        octal(b[124..136], @min(h.size, max_octal_11));
        octal(b[136..148], @min(std.math.lossyCast(u64, h.mtime), max_octal_11));
        b[156] = h.typeflag;
        const link = h.link[0..@min(h.link.len, max_name)];
        @memcpy(b[157..][0..link.len], link);
        @memcpy(b[257..265], "ustar\x0000");
        octal(b[329..337], h.major);
        octal(b[337..345], h.minor);
        // The checksum is of the header with its own field as spaces.
        @memset(b[148..156], ' ');
        var sum: u32 = 0;
        for (b) |c| sum += c;
        octal(b[148..155], sum);
        try t.w.writeAll(&b);
    }
};

/// `value` in octal, zero-padded to fill `field` but its last byte, a NUL. The callers keep it
/// within the field.
pub fn octal(field: []u8, value: u64) void {
    var buf: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{o}", .{value}) catch return;
    const width = field.len - 1;
    std.debug.assert(digits.len <= width);
    @memset(field[0 .. width - digits.len], '0');
    @memcpy(field[width - digits.len .. width], digits);
    field[width] = 0;
}

/// `<length> <key>=<value>\n`, the length counting itself.
pub fn paxRecord(w: *std.Io.Writer, key: []const u8, value: []const u8) !void {
    const rest = 1 + key.len + 1 + value.len + 1;
    var len = rest + 1;
    while (std.math.log10_int(len) + 1 + rest != len) len = std.math.log10_int(len) + 1 + rest;
    try w.print("{d} {s}={s}\n", .{ len, key, value });
}

/// One entry of a directory, stat'ed without following a symlink.
const Node = struct { name: [:0]const u8, st: linux.Statx };

/// The entries of the directory `fd`, sorted by name as bytes: the same tree gives the same tar.
fn list(arena: Allocator, io: std.Io, fd: linux.fd_t) ![]Node {
    const dir: std.Io.Dir = .{ .handle = fd };
    var out: std.ArrayList(Node) = .empty;
    var it = dir.iterateAssumeFirstIteration();
    while (try it.next(io)) |e| {
        const name = try arena.dupeSentinel(u8, e.name, 0);
        var st: linux.Statx = undefined;
        const mask: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .SIZE = true, .MTIME = true, .INO = true, .NLINK = true };
        if (linux.errno(linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, mask, &st)) != .SUCCESS) return error.Stat;
        try out.append(arena, .{ .name = name, .st = st });
    }
    std.mem.sort(Node, out.items, {}, struct {
        fn lt(_: void, a: Node, b: Node) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    return out.items;
}

/// Whether `name` in `dir` is a directory overlay marks opaque, by either of its attributes
/// (`trusted.overlay.opaque` on a root runner, `user.overlay.opaque` under `userxattr`).
fn isOpaque(arena: Allocator, dir: linux.fd_t, name: []const u8) !bool {
    const p = try std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}/{s}", .{ dir, name }, 0);
    for ([_][:0]const u8{ "trusted.overlay.opaque", "user.overlay.opaque" }) |attr| {
        var v: [8]u8 = undefined;
        const got = linux.lgetxattr(p, attr, &v, v.len);
        if (linux.errno(got) == .SUCCESS and got == 1 and v[0] == 'y') return true;
    }
    return false;
}

/// A file's `security.capability`, or null: the one xattr Docker's layers carry.
fn capability(arena: Allocator, dir: linux.fd_t, name: []const u8) !?[]const u8 {
    const p = try std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}/{s}", .{ dir, name }, 0);
    var v: [64]u8 = undefined;
    const got = linux.lgetxattr(p, "security.capability", &v, v.len);
    return switch (linux.errno(got)) {
        .SUCCESS => try arena.dupe(u8, v[0..got]),
        else => null,
    };
}

// --- tests ---

const testing = std.testing;
const layer = @import("layer.zig");
const testregistry = @import("../../testing/testregistry.zig");

/// The rootless runner's view: the test's own user is root in the image.
fn ownIds() LayerStore.Ids {
    return .{ .base = linux.getuid(), .count = 1 };
}

/// The entries of a gzip-compressed tar, `<kind> <path> [-> link] <uid>:<gid>` a line, and its
/// uncompressed bytes.
fn readBack(arena: Allocator, blob: []const u8) ![2][]const u8 {
    var in: std.Io.Reader = .fixed(blob);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
    var tar: std.Io.Writer.Allocating = .init(arena);
    _ = try d.reader.streamRemaining(&tar.writer);
    var tin: std.Io.Reader = .fixed(tar.written());
    var r: layer.TarReader = .{ .in = &tin, .scratch = arena };
    var out: std.ArrayList(u8) = .empty;
    while (try r.next()) |e| {
        try out.print(arena, "{t} {s}", .{ e.kind, e.path });
        if (e.link.len > 0) try out.print(arena, " -> {s}", .{e.link});
        try out.print(arena, " {d}:{d}", .{ e.uid, e.gid });
        for (e.xattrs) |x| try out.print(arena, " {s}", .{x.name});
        try out.append(arena, '\n');
    }
    return .{ out.items, tar.written() };
}

const TestDir = struct {
    root: []const u8,
    arena: Allocator,

    fn path(t: TestDir, rel: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(t.arena, "{s}/{s}", .{ t.root, rel }, 0);
    }

    fn file(t: TestDir, rel: []const u8, body: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try t.path(rel), .data = body });
    }

    fn dir(t: TestDir, rel: []const u8) !void {
        try std.Io.Dir.cwd().createDirPath(testing.io, try t.path(rel));
    }
};

/// A layer directory `<parent>/<name>/fs`, as the layer store keeps one.
fn layerDir(arena: Allocator, parent: []const u8, name: []const u8) !TestDir {
    const root = try std.fmt.allocPrint(arena, "{s}/{s}/fs", .{ parent, name });
    try std.Io.Dir.cwd().createDirPath(testing.io, root);
    return .{ .root = root, .arena = arena };
}

test "native oci push: a layer directory as an OCI layer: whiteouts, opaque directories, links, long names, owners, digests" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{base}) };
    try store.prepare(arena, io);

    const l = try layerDir(arena, base, "l1");
    try l.dir("etc/conf.d");
    try l.file("etc/a", "the file a\n");
    if (linux.errno(linux.link(try l.path("etc/a"), try l.path("etc/b"))) != .SUCCESS) return error.Link;
    if (linux.errno(linux.symlink("etc/a", try l.path("to-a"))) != .SUCCESS) return error.Symlink;
    const long = "deep/" ++ layer.repeat('d', 90) ++ "/" ++ layer.repeat('f', 40);
    try l.dir("deep/" ++ layer.repeat('d', 90));
    try l.file(long, "far down");
    _ = linux.chmod(try l.path("etc/a"), 0o4755);
    // A whiteout and an opaque directory, where this machine lets them be made (a whiteout needs
    // CAP_MKNOD, an xattr in `user.` a filesystem that takes them).
    const whiteout = linux.errno(linux.mknodat(linux.AT.FDCWD, try l.path("etc/gone"), linux.S.IFCHR, 0)) == .SUCCESS;
    const opaque_dir = linux.errno(linux.setxattr(try l.path("etc/conf.d"), "user.overlay.opaque", "y", 1, 0)) == .SUCCESS;

    var why: []const u8 = "";
    const got = layerBlob(arena, testing.allocator, io, store, l.root, ownIds(), &why) catch |e| {
        std.debug.print("layer: {s}\n", .{why});
        return e;
    };
    const blob = try std.Io.Dir.cwd().readFileAlloc(io, got.blob.path.?, arena, .limited(1 << 20));
    try testing.expectEqualStrings(try registry.digestOf(arena, blob), got.blob.digest);
    try testing.expectEqual(@as(u64, blob.len), got.blob.size);
    try testing.expectEqualStrings(registry.oci_layer_gzip, got.blob.media_type);
    const back = try readBack(arena, blob);
    try testing.expectEqualStrings(try registry.digestOf(arena, back[1]), got.diff_id);

    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(arena, "directory deep/ 0:0\n" ++
        "directory deep/" ++ layer.repeat('d', 90) ++ "/ 0:0\n" ++
        "file " ++ long ++ " 0:0\n" ++
        "directory etc/ 0:0\n" ++
        "file etc/a 0:0\n" ++
        "hard_link etc/b -> etc/a 0:0\n" ++
        "directory etc/conf.d/ 0:0\n");
    if (opaque_dir) try want.appendSlice(arena, "file etc/conf.d/.wh..wh..opq 0:0\n");
    if (whiteout) try want.appendSlice(arena, "file etc/.wh.gone 0:0\n");
    try want.appendSlice(arena, "symlink to-a -> etc/a 0:0\n");
    try testing.expectEqualStrings(want.items, back[0]);

    // As a pull applies it: the diff id checked, the files there, the set-uid bit kept.
    try tmp.dir.createDirPath(io, "applied");
    const root = try LayerStore.openRoot(arena, try std.fmt.allocPrint(arena, "{s}/applied", .{base}));
    defer _ = linux.close(root);
    var in: std.Io.Reader = .fixed(blob);
    var totals: layer.Totals = .{};
    try layer.apply(testing.allocator, io, root, &in, got.diff_id, .{ .owners = false, .pipeline = false }, &totals);
    try testing.expectEqualStrings("far down", try tmp.dir.readFileAlloc(io, "applied/" ++ long, arena, .limited(100)));
    try testing.expectEqualStrings("the file a\n", try tmp.dir.readFileAlloc(io, "applied/etc/b", arena, .limited(100)));
    const st = try tmp.dir.statFile(io, "applied/etc/a", .{});
    const mode = st.permissions.toMode() & 0o7777;
    try testing.expectEqual(@as(@TypeOf(mode), 0o4755), mode);

    // Made once: the next push takes the record, and the blob is not written again.
    const record = try std.fmt.allocPrint(arena, "{s}/l1/oci-blob", .{base});
    try testing.expect(std.mem.startsWith(u8, try std.Io.Dir.cwd().readFileAlloc(io, record, arena, .limited(256)), got.blob.digest));
    const again = try layerBlob(arena, testing.allocator, io, store, l.root, ownIds(), &why);
    try testing.expectEqualStrings(got.blob.digest, again.blob.digest);
    try testing.expectEqualStrings(got.diff_id, again.diff_id);
    // Its blob gone (evicted), it is made again, to the same bytes.
    try std.Io.Dir.cwd().deleteFile(io, got.blob.path.?);
    const remade = try layerBlob(arena, testing.allocator, io, store, l.root, ownIds(), &why);
    try testing.expectEqualStrings(got.blob.digest, remade.blob.digest);
    try std.Io.Dir.cwd().access(io, got.blob.path.?, .{});
}

/// A pull of `ref` into `store`, its rootfs's file `rel`.
fn pulledFile(arena: Allocator, store: Store, ref: []const u8, rel: []const u8) ![]const u8 {
    var why: []const u8 = "";
    const img = image.pull(arena, testing.allocator, testing.io, store, .{ .image = ref, .owners = false }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    defer img.lock.close(testing.io);
    const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ img.rootfs, rel });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, p, arena, .limited(1 << 20));
}

test "native oci push: a built image on a flattened base goes up and comes back by a pull as it was" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{base}) };

    // A base that is no pulled image (a provisioned rootfs): it goes as one layer.
    const b = try layerDir(arena, base, "base");
    try b.dir("etc");
    try b.file("etc/os-release", "ID=test\n");
    try b.file("etc/old", "replaced");
    const l1 = try layerDir(arena, base, "l1");
    try l1.dir("app");
    try l1.file("app/main", "built\n");
    const l2 = try layerDir(arena, base, "l2");
    try l2.dir("etc");
    try l2.file("etc/old", "new");

    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const target = try server.image(arena, "test/app:v1");
    var why: []const u8 = "";
    const config: docker_images.Config = .{
        .env = &.{"PATH=/usr/bin:/bin"},
        .cmd = &.{"/app/main"},
        .workdir = "/app",
        .labels = &.{.{ .name = "org.opencontainers.image.title", .value = "app" }},
        .healthcheck = .{ .test_cmd = &.{ "CMD-SHELL", "ready" }, .interval_ns = 5_000_000_000 },
        .declared = .{ .exposed = &.{"80/tcp"}, .volumes = &.{"/data"}, .stop_signal = "SIGINT", .on_build = &.{"RUN x"} },
    };
    const pushed = push(arena, testing.allocator, io, store, .{
        .lowers = &.{ l2.root, l1.root, b.root },
        .config = config,
        .created_ms = 1_700_000_000_000,
    }, .{ .target = target, .ids = ownIds() }, &why) catch |e| {
        std.debug.print("push: {s}\n", .{why});
        return e;
    };
    const m = (try server.manifest(arena, "test/app", "v1")).?;
    try testing.expectEqualStrings(try registry.digestOf(arena, m), pushed.digest);

    // The config says what it runs and lists a diff id per layer, bottom first.
    const Doc = struct { config: struct { digest: []const u8 }, layers: []const struct { digest: []const u8 } };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, m, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 3), doc.layers.len);
    const cfg_text = (try server.blob(arena, "test/app", doc.config.digest)).?;
    const Cfg = struct {
        created: []const u8,
        os: []const u8,
        config: struct {
            Cmd: []const []const u8,
            WorkingDir: []const u8,
            Env: []const []const u8,
            Labels: std.json.ArrayHashMap([]const u8),
            Healthcheck: struct { Test: []const []const u8, Interval: u64 },
        },
        rootfs: struct { diff_ids: []const []const u8 },
        history: []const struct { created_by: []const u8 },
    };
    const cfg = try std.json.parseFromSliceLeaky(Cfg, arena, cfg_text, .{ .ignore_unknown_fields = true });
    try testing.expect(std.mem.indexOf(u8, cfg_text,
        \\"ExposedPorts":{"80/tcp":{}},"Volumes":{"/data":{}},"StopSignal":"SIGINT","OnBuild":["RUN x"]}
    ) != null);
    try testing.expectEqualStrings("2023-11-14T22:13:20Z", cfg.created);
    try testing.expectEqualStrings("/app/main", cfg.config.Cmd[0]);
    try testing.expectEqualStrings("app", cfg.config.Labels.map.get("org.opencontainers.image.title").?);
    try testing.expectEqualStrings("ready", cfg.config.Healthcheck.Test[1]);
    try testing.expectEqual(@as(u64, 5_000_000_000), cfg.config.Healthcheck.Interval);
    try testing.expectEqual(@as(usize, 3), cfg.rootfs.diff_ids.len);
    try testing.expectEqual(@as(usize, 3), cfg.history.len);

    // Pulled back: each layer applied in its order.
    const other: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/other", .{base}) };
    try testing.expectEqualStrings("ID=test\n", try pulledFile(arena, other, target, "etc/os-release"));
    try testing.expectEqualStrings("built\n", try pulledFile(arena, other, target, "app/main"));
    try testing.expectEqualStrings("new", try pulledFile(arena, other, target, "etc/old"));

    // Again: the layers are taken from their records and none is sent.
    const sessions = server.sessions.load(.acquire);
    _ = try push(arena, testing.allocator, io, store, .{
        .lowers = &.{ l2.root, l1.root, b.root },
        .config = config,
        .created_ms = 1_700_000_000_000,
    }, .{ .target = target, .ids = ownIds() }, &why);
    try testing.expectEqual(sessions, server.sessions.load(.acquire));
}

test "native oci push: with a provenance, the tag names an index of the image and its attestation, as BuildKit pushes them" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{base}) };
    const b = try layerDir(arena, base, "base");
    try b.file("hello", "hi\n");

    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const target = try server.image(arena, "test/app:v1");
    const predicate = "{\"builder\":{\"id\":\"\"},\"buildType\":\"https://mobyproject.org/buildkit@v1\"}";
    var why: []const u8 = "";
    const pushed = try push(arena, testing.allocator, io, store, .{
        .lowers = &.{b.root},
        .config = .{ .cmd = &.{"/hello"} },
        .created_ms = 1_700_000_000_000,
        .provenance = predicate,
    }, .{ .target = target, .ids = ownIds() }, &why);
    const index = (try server.manifest(arena, "test/app", "v1")).?;
    try testing.expectEqualStrings(try registry.digestOf(arena, index), pushed.digest);
    const Desc = struct {
        mediaType: []const u8,
        digest: []const u8,
        annotations: ?std.json.ArrayHashMap([]const u8) = null,
        platform: struct { architecture: []const u8, os: []const u8 },
    };
    const doc = try std.json.parseFromSliceLeaky(struct { mediaType: []const u8, manifests: []const Desc }, arena, index, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(oci_index, doc.mediaType);
    try testing.expectEqual(@as(usize, 2), doc.manifests.len);
    const img = doc.manifests[0];
    const att = doc.manifests[1];
    try testing.expectEqualStrings("linux", img.platform.os);
    try testing.expectEqualStrings("unknown", att.platform.os);
    try testing.expectEqualStrings("attestation-manifest", att.annotations.?.map.get("vnd.docker.reference.type").?);
    try testing.expectEqualStrings(img.digest, att.annotations.?.map.get("vnd.docker.reference.digest").?);
    // The attestation's one layer: the statement, about the image's manifest, holding the predicate.
    const att_manifest = (try server.manifest(arena, "test/app", att.digest)).?;
    const M = struct { layers: []const struct { mediaType: []const u8, digest: []const u8, annotations: std.json.ArrayHashMap([]const u8) } };
    const m = try std.json.parseFromSliceLeaky(M, arena, att_manifest, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(in_toto, m.layers[0].mediaType);
    try testing.expectEqualStrings(slsa_v02, m.layers[0].annotations.map.get("in-toto.io/predicate-type").?);
    const statement = (try server.blob(arena, "test/app", m.layers[0].digest)).?;
    const S = struct {
        predicateType: []const u8,
        subject: []const struct { name: []const u8, digest: struct { sha256: []const u8 } },
        predicate: struct { buildType: []const u8 },
    };
    const st = try std.json.parseFromSliceLeaky(S, arena, statement, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(slsa_v02, st.predicateType);
    try testing.expectEqualStrings(img.digest["sha256:".len..], st.subject[0].digest.sha256);
    try testing.expect(std.mem.startsWith(u8, st.subject[0].name, "pkg:docker/"));
    try testing.expectEqualStrings("https://mobyproject.org/buildkit@v1", st.predicate.buildType);
    // The image's own manifest, by its digest, is the one a pull of linux takes.
    try testing.expect((try server.manifest(arena, "test/app", img.digest)) != null);
}

test "native oci push: a pulled base goes as the blobs it was pulled as, mounted from its repository when the store has lost them" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{base}) };

    // The base, pulled from a registry into the store.
    var t: layer.TestTar = .{ .a = arena };
    try t.add(.{ .path = "etc/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "etc/base", .body = "from the base\n" });
    const tar = try t.finish();
    const img = try testregistry.testImage(arena, "library/base", "1", &.{ tar, &layer.test_gzip }, "\"A=1\"", false);
    var source: testregistry.Server = .{ .routes = img.routes };
    try source.start();
    defer source.stop();
    var why: []const u8 = "";
    const pulled = image.pull(arena, testing.allocator, io, store, .{ .image = try source.image(arena, "library/base:1"), .owners = false }, &why) catch |e| {
        std.debug.print("pull: {s}\n", .{why});
        return e;
    };
    defer pulled.lock.close(io);
    const l1 = try layerDir(arena, base, "l1");
    try l1.file("added", "by the build\n");
    const lowers: []const []const u8 = &.{ l1.root, pulled.rootfs };
    const base_digests = [_][]const u8{ try registry.digestOf(arena, tar), try registry.digestOf(arena, &layer.test_gzip) };

    // To another registry: the base's blobs go up from the store, by the digests they were pulled
    // as.
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    const target = try server.image(arena, "test/app:v1");
    _ = push(arena, testing.allocator, io, store, .{ .lowers = lowers, .config = .{}, .created_ms = 0 }, .{
        .target = target,
        .ids = ownIds(),
        .base = try source.image(arena, "library/base:1"),
    }, &why) catch |e| {
        std.debug.print("push: {s}\n", .{why});
        return e;
    };
    const Doc = struct { layers: []const struct { digest: []const u8 } };
    const doc = try std.json.parseFromSliceLeaky(Doc, arena, (try server.manifest(arena, "test/app", "v1")).?, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 3), doc.layers.len);
    try testing.expectEqualStrings(base_digests[0], doc.layers[0].digest);
    try testing.expectEqualStrings(base_digests[1], doc.layers[1].digest);
    try testing.expectEqual(@as(u32, 0), server.mounts.load(.acquire));
    const other: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/other", .{base}) };
    try testing.expectEqualStrings("from the base\n", try pulledFile(arena, other, target, "etc/base"));
    try testing.expectEqualStrings("gzip\n", try pulledFile(arena, other, target, "gzip.txt"));
    try testing.expectEqualStrings("by the build\n", try pulledFile(arena, other, target, "added"));

    // The store's blobs evicted, and the base's repository on the registry pushed to: mounted.
    for (base_digests) |d| try std.Io.Dir.cwd().deleteFile(io, try store.blobPath(arena, d));
    var same: testregistry.PushRegistry = .{};
    try same.start();
    defer same.stop();
    try same.seed("library/base", tar);
    try same.seed("library/base", &layer.test_gzip);
    _ = push(arena, testing.allocator, io, store, .{ .lowers = lowers, .config = .{}, .created_ms = 0 }, .{
        .target = try same.image(arena, "test/app:v1"),
        .ids = ownIds(),
        .base = try same.image(arena, "library/base:1"),
    }, &why) catch |e| {
        std.debug.print("push: {s}\n", .{why});
        return e;
    };
    try testing.expectEqual(@as(u32, 2), same.mounts.load(.acquire));
    try testing.expectEqualStrings(tar, (try same.blob(arena, "test/app", base_digests[0])).?);

    // Lost and not mountable: the base goes flattened, one layer of its rootfs.
    var elsewhere: testregistry.PushRegistry = .{};
    try elsewhere.start();
    defer elsewhere.stop();
    _ = push(arena, testing.allocator, io, store, .{ .lowers = lowers, .config = .{}, .created_ms = 0 }, .{
        .target = try elsewhere.image(arena, "test/app:v1"),
        .ids = ownIds(),
    }, &why) catch |e| {
        std.debug.print("push: {s}\n", .{why});
        return e;
    };
    const flat = try std.json.parseFromSliceLeaky(Doc, arena, (try elsewhere.manifest(arena, "test/app", "v1")).?, .{ .ignore_unknown_fields = true });
    try testing.expectEqual(@as(usize, 2), flat.layers.len);
    const third: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/third", .{base}) };
    try testing.expectEqualStrings("from the base\n", try pulledFile(arena, third, try elsewhere.image(arena, "test/app:v1"), "etc/base"));
}

test "native oci push: an image as an OCI layout is the tar BuildKit's oci exporter sends, its manifest the one a push makes" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const store: Store = .{ .root = try std.fmt.allocPrint(arena, "{s}/store", .{base}) };
    const b = try layerDir(arena, base, "base");
    try b.dir("etc");
    try b.file("etc/os-release", "ID=test\n");
    const l1 = try layerDir(arena, base, "l1");
    try l1.file("hello", "loaded\n");
    const img: Image = .{
        .lowers = &.{ l1.root, b.root },
        .config = .{ .cmd = &.{"/hello"}, .labels = &.{.{ .name = "who", .value = "layout" }} },
        .created_ms = 1_700_000_000_000,
    };
    var why: []const u8 = "";
    var l = try layout(arena, testing.allocator, io, store, img, .{ .names = &.{"docker.io/library/app:v1"}, .ids = ownIds(), .docker = true }, &why);
    defer l.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    try l.write(&out.writer);

    // Read back: BuildKit's entries in its order, each blob what its name says.
    var names: std.ArrayList([]const u8) = .empty;
    var files: std.StringHashMapUnmanaged([]const u8) = .empty;
    var in: std.Io.Reader = .fixed(out.written());
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    var link_buf: [std.fs.max_path_bytes]u8 = undefined;
    var it: std.tar.Iterator = .init(&in, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    while (try it.next()) |f| {
        const n = try arena.dupe(u8, f.name);
        try names.append(arena, n);
        if (f.kind != .file) continue;
        var body: std.Io.Writer.Allocating = .init(arena);
        try it.streamRemaining(f, &body.writer);
        try files.put(arena, n, body.written());
        if (std.mem.cutPrefix(u8, n, "blobs/sha256/")) |hex|
            try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "sha256:{s}", .{hex}), try registry.digestOf(arena, body.written()));
    }
    try testing.expectEqualStrings("blobs/", names.items[0]);
    try testing.expectEqual(@as(usize, 2 + 4 + 3), names.items.len);
    try testing.expectEqualStrings("index.json", names.items[6]);
    try testing.expectEqualStrings("{\"imageLayoutVersion\":\"1.0.0\"}", files.get("oci-layout").?);
    const Index = struct { manifests: []const struct { digest: []const u8, annotations: std.json.ArrayHashMap([]const u8) } };
    const index = try std.json.parseFromSliceLeaky(Index, arena, files.get("index.json").?, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings(l.manifest.digest, index.manifests[0].digest);
    try testing.expectEqualStrings("docker.io/library/app:v1", index.manifests[0].annotations.map.get("io.containerd.image.name").?);
    try testing.expectEqualStrings("v1", index.manifests[0].annotations.map.get("org.opencontainers.image.ref.name").?);
    const Docker = []const struct { Config: []const u8, RepoTags: []const []const u8, Layers: []const []const u8 };
    const docker = try std.json.parseFromSliceLeaky(Docker, arena, files.get("manifest.json").?, .{});
    try testing.expectEqual(@as(usize, 2), docker[0].Layers.len);
    try testing.expect(files.get(docker[0].Config) != null);

    // The same image pushed: the same manifest, so the digest the build says is the registry's.
    var server: testregistry.PushRegistry = .{};
    try server.start();
    defer server.stop();
    l.deinit();
    const pushed = try push(arena, testing.allocator, io, store, img, .{ .target = try server.image(arena, "test/app:v1"), .ids = ownIds() }, &why);
    try testing.expectEqualStrings(l.manifest.digest, pushed.digest);
}
