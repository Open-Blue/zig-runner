//! One image layer applied to a rootfs directory: the blob decompressed (gzip, zstd or plain, by
//! its first bytes; xz and bzip2 told and refused), its tar read with owners, modes, times, hard links and xattrs, and every entry
//! written inside the rootfs and nowhere else. OCI's whiteouts are applied as they are met, so the
//! directory is the image flattened, as `docker export` gives it.
//!
//! The archive is the registry's, so every path in it is hostile until proven otherwise:
//!
//! - a `..` component anywhere in an entry's or a hard link's path refuses the layer, as Docker's
//!   extraction does (it calls the path a breakout);
//! - a parent directory is opened with `openat2(RESOLVE_IN_ROOT)`, so a symlink an earlier entry
//!   planted (`etc -> /etc`) is followed inside the rootfs, never out of it, as Docker follows one
//!   "in scope" (`/bin -> usr/bin` in a usrmerged image must keep working);
//! - the last component is never followed: what is there is removed and made anew, unless both
//!   are directories (Docker's rule), and a file is opened with `O_EXCL | O_NOFOLLOW`;
//! - a hard link's target is opened in the rootfs with `O_PATH | O_NOFOLLOW` and linked from its
//!   descriptor, so it cannot name a host file, and never a directory;
//! - device nodes are skipped: they would be real devices on the store's disk, and the sandbox
//!   builds its own /dev (`sandbox.zig`). FIFOs are made;
//! - xattrs: only `security.capability` (a root runner) and `user.*`, never `trusted.*` or
//!   `user.overlay.*`, which overlay reads as its own when the rootfs is a lower layer;
//! - the unpacked size, the entry count and what is held in memory are capped, against a
//!   decompression bomb.

const std = @import("std");
const linux = std.os.linux;
const sandbox = @import("../sandbox.zig");
const disk = @import("../disk.zig");
const zstd = @import("libzstd.zig");
const gzip = @import("zlibng.zig");

const Allocator = std.mem.Allocator;
const Sha256 = @import("../../sha256.zig").Sha256;

/// How a layer is written.
pub const Options = struct {
    /// Give entries the archive's owners: a root runner, whose rootfs is idmapped into each job's
    /// range (`sandbox.idmapRootfs`). Rootless, every file is the runner's, which is root inside.
    owners: bool,
    /// Caps over every layer of an image (`Totals`).
    max_bytes: u64 = 32 << 30,
    max_entries: u64 = 4_000_000,
    /// Cap on what is held of a layer's directories until its end (`Held`).
    max_held: u64 = 256 << 20,
    /// Inflate on a thread of its own (`applyDecompressed`); off for the tests that want one.
    pipeline: bool = true,
    /// Apply OCI's whiteouts (`.wh.` names) as an image layer's. Off for a tar that is no layer (a
    /// build's context, an `ADD`ed archive), where such a name is a file like any other.
    whiteouts: bool = true,
};

/// What the layers of one image added up to, so far.
pub const Totals = struct {
    entries: u64 = 0,
    bytes: u64 = 0,
    /// Character and block devices left out (see the file's comment).
    devices: u64 = 0,
};

pub const Error = error{
    PathEscapesRootfs,
    BadWhiteout,
    BadTarHeader,
    PathTooLong,
    HeadersTooLarge,
    DirectoriesTooLarge,
    UnsupportedTarEntry,
    LayerTooLarge,
    TooManyEntries,
    HardLinkTarget,
    DiffIdMismatch,
    UnexpectedEndOfStream,
    ReadFailed,
    /// bzip2, which Zig's standard library does not read, or xz, whose decoder there holds a
    /// whole block in memory: a few megabytes could be gigabytes, outside any job's cgroup.
    UnsupportedCompression,
} || Allocator.Error || FsError || std.Io.Cancelable;

const FsError = error{FsFailed};

/// The last failing call, for the message (`FsError` carries no detail).
pub threadlocal var last_fs_error: struct { op: []const u8 = "", errno: linux.E = .SUCCESS } = .{};

fn fsFail(op: []const u8, e: linux.E) FsError {
    last_fs_error = .{ .op = op, .errno = e };
    return error.FsFailed;
}

/// `e` for a message: its name, or the limit the archive is over.
pub fn describe(e: Error) []const u8 {
    return switch (e) {
        error.PathTooLong => std.fmt.comptimePrint("a path over {d} bytes", .{max_path}),
        error.HeadersTooLarge => std.fmt.comptimePrint(
            "over {d} MiB of long names and attributes for one entry",
            .{TarReader.max_meta >> 20},
        ),
        error.DirectoriesTooLarge => "too many directories with long paths or large attributes",
        else => @errorName(e),
    };
}

/// Applies one layer blob (`in`, compressed or not) to the rootfs open at `root`. `diff_id` is
/// the image config's digest of the uncompressed tar (`sha256:<hex>`), checked when not empty.
pub fn apply(
    gpa: Allocator,
    io: std.Io,
    root: linux.fd_t,
    in: *std.Io.Reader,
    diff_id: []const u8,
    opts: Options,
    totals: *Totals,
) Error!void {
    const magic = in.peek(6) catch |e| switch (e) {
        error.EndOfStream => in.buffered(),
        error.ReadFailed => return error.ReadFailed,
    };
    if (std.mem.startsWith(u8, magic, "\x1f\x8b")) {
        const d = try gzip.Decompress.create(gpa, in);
        defer d.destroy();
        try applyDecompressed(gpa, io, root, &d.reader, diff_id, opts, totals);
    } else if (std.mem.startsWith(u8, magic, "\x28\xb5\x2f\xfd")) {
        const d = try zstd.Decompress.create(gpa, in);
        defer d.destroy();
        // With a diff id, that is the check, and of a blob whose digest was checked before.
        if (diff_id.len == 0) d.verifyChecksum();
        try applyDecompressed(gpa, io, root, &d.reader, diff_id, opts, totals);
    } else if (std.mem.startsWith(u8, magic, xz_magic) or std.mem.startsWith(u8, magic, "BZh")) {
        // Never an OCI layer's; an ADDed archive's (`dockerfile.archiveKind`).
        return error.UnsupportedCompression;
    } else {
        var hash_buf: [64 * 1024]u8 = undefined;
        var h = in.hashed(Sha256.init(.{}), &hash_buf);
        try applyTar(gpa, io, root, &h.reader, opts, totals);
        try checkDiffId(&h, diff_id);
    }
}

pub const xz_magic = "\xfd7zXZ\x00";

/// The tar `src` yields (a decompressor's output) applied, and its digest checked. Inflating and
/// hashing are a thread's work and writing the files another's (`Pipe`), so a layer takes the
/// longer of the two rather than their sum; on a machine that cannot run the second, one thread
/// does both.
fn applyDecompressed(
    gpa: Allocator,
    io: std.Io,
    root: linux.fd_t,
    src: *std.Io.Reader,
    diff_id: []const u8,
    opts: Options,
    totals: *Totals,
) Error!void {
    if (opts.pipeline and try applyPiped(gpa, io, root, src, diff_id, opts, totals)) return;
    var hash_buf: [64 * 1024]u8 = undefined;
    var h = src.hashed(Sha256.init(.{}), &hash_buf);
    try applyTar(gpa, io, root, &h.reader, opts, totals);
    try checkDiffId(&h, diff_id);
}

/// `applyDecompressed` through a `Pipe`; false, with nothing done, when there is no thread to
/// inflate on.
fn applyPiped(
    gpa: Allocator,
    io: std.Io,
    root: linux.fd_t,
    src: *std.Io.Reader,
    diff_id: []const u8,
    opts: Options,
    totals: *Totals,
) Error!bool {
    const pipe = Pipe.create(gpa, io, src) catch return error.OutOfMemory;
    defer pipe.destroy(gpa);
    var group: std.Io.Group = .init;
    group.concurrent(io, Pipe.produce, .{ pipe, io }) catch return false;
    var result: Error!void = applyTar(gpa, io, root, &pipe.reader, opts, totals);
    if (result) |_| {
        _ = pipe.reader.discardRemaining() catch {
            result = error.ReadFailed;
        };
    } else |_| {}
    // Closed whatever came before: a producer blocked on a full queue (the tar ended early, or
    // failed) is let go.
    pipe.queue.close(io);
    // A cancel the queue gave the tar reader came to it as a read that failed (`Pipe.stream`):
    // it is the job's stop, not the layer's fault, and std.Io delivers it once. The producer is
    // cancelled, not waited for: blocked on the registry's connection, it would hold up the cancel.
    if (pipe.canceled) {
        group.cancel(io);
        return error.Canceled;
    }
    // Canceled means the pull is being abandoned; the group has ended all the same.
    try group.await(io);
    // The producer's failure first: the tar reader sees it only as an archive that ends.
    if (pipe.failed) return error.ReadFailed;
    try result;
    try checkSum(&pipe.hasher, diff_id);
    return true;
}

/// A decompressed tar handed from the thread that inflates it to the one that unpacks it, in
/// `chunk` pieces through a queue of `queue_bytes`. The unpacking side hashes what it takes (the
/// image config's diff id).
const Pipe = struct {
    src: *std.Io.Reader,
    queue: std.Io.Queue(u8),
    hasher: Sha256 = .init(.{}),
    /// Set by the producer before it closes the queue, read after the group is awaited.
    failed: bool = false,
    /// Set by the consumer when the queue's wait was cancelled: a reader's error cannot say so.
    canceled: bool = false,
    reader: std.Io.Reader,
    io: std.Io,
    /// The producer's chunk, then the queue's storage, then the consumer's buffer.
    memory: []u8,

    const chunk = 256 * 1024;
    const queue_bytes = 4 << 20;
    const reader_bytes = 64 * 1024;

    fn create(gpa: Allocator, io: std.Io, src: *std.Io.Reader) Allocator.Error!*Pipe {
        const p = try gpa.create(Pipe);
        errdefer gpa.destroy(p);
        const memory = try gpa.alloc(u8, chunk + queue_bytes + reader_bytes);
        p.* = .{
            .src = src,
            .io = io,
            .queue = .init(memory[chunk..][0..queue_bytes]),
            .reader = .{
                .vtable = &.{ .stream = stream },
                .buffer = memory[chunk + queue_bytes ..],
                .seek = 0,
                .end = 0,
            },
            .memory = memory,
        };
        return p;
    }

    fn destroy(p: *Pipe, gpa: Allocator) void {
        gpa.free(p.memory);
        gpa.destroy(p);
    }

    fn produce(p: *Pipe, io: std.Io) void {
        const buf = p.memory[0..chunk];
        while (true) {
            const n = p.src.readSliceShort(buf) catch {
                p.failed = true;
                break;
            };
            if (n > 0) p.queue.putAll(io, buf[0..n]) catch break;
            if (n < buf.len) break;
        }
        p.queue.close(io);
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const p: *Pipe = @alignCast(@fieldParentPtr("reader", r));
        // Through a buffer of its own, as `w` may have none (a discarding writer).
        var buf: [16 * 1024]u8 = undefined;
        const dest = limit.slice(&buf);
        const n = p.queue.get(p.io, dest, 1) catch |e| switch (e) {
            error.Closed => return error.EndOfStream,
            error.Canceled => {
                p.canceled = true;
                return error.ReadFailed;
            },
        };
        // Hashed here, not by the producer: inflating is the slower of the two, and this thread
        // waits for it.
        p.hasher.update(dest[0..n]);
        try w.writeAll(dest[0..n]);
        return n;
    }
};

/// `hasher`'s digest compared with the image config's.
fn checkSum(hasher: *Sha256, diff_id: []const u8) Error!void {
    if (diff_id.len == 0) return;
    var sum: [32]u8 = undefined;
    hasher.final(&sum);
    const want = std.mem.cutPrefix(u8, diff_id, "sha256:") orelse return error.DiffIdMismatch;
    if (!std.mem.eql(u8, &std.fmt.bytesToHex(sum, .lower), want)) return error.DiffIdMismatch;
}

/// The rest of the stream (the archive's end blocks) read, and its digest compared.
fn checkDiffId(h: anytype, diff_id: []const u8) Error!void {
    _ = h.reader.discardRemaining() catch return error.ReadFailed;
    return checkSum(&h.hasher, diff_id);
}

// --- the tar format ---

pub const Kind = enum { file, hard_link, symlink, char, block, directory, fifo };

pub const Entry = struct {
    path: []const u8,
    link: []const u8 = "",
    kind: Kind,
    mode: u32 = 0o644,
    uid: u32 = 0,
    gid: u32 = 0,
    mtime: i64 = 0,
    size: u64 = 0,
    xattrs: []const Xattr = &.{},
};

const Xattr = struct { name: []const u8, value: []const u8 };

/// ustar, GNU long names and links, and PAX (path, linkpath, size, uid, gid, mtime and
/// `SCHILY.xattr.*`), which is what image builders write. Strings live in `scratch` until the
/// next entry.
pub const TarReader = struct {
    in: *std.Io.Reader,
    scratch: Allocator,
    /// The current entry's body not yet read, and the padding after it.
    left: u64 = 0,
    pad: u64 = 0,

    const block = 512;
    /// The most of headers before one entry: Docker takes 1 MiB in each of the three kinds.
    const max_meta = 3 << 20;

    pub fn next(r: *TarReader) Error!?Entry {
        try r.skipBody();
        var long_name: ?[]const u8 = null;
        var long_link: ?[]const u8 = null;
        var pax: Pax = .{};
        var meta_left: u64 = max_meta;
        while (true) {
            var hdr: [block]u8 = undefined;
            r.in.readSliceAll(&hdr) catch |e| switch (e) {
                // An archive cut short of its end blocks still ends at an entry's boundary.
                error.EndOfStream => return null,
                error.ReadFailed => return error.ReadFailed,
            };
            if (std.mem.allEqual(u8, &hdr, 0)) return null;
            try checksum(&hdr);
            const size = try number(hdr[124..136]);
            const flag = hdr[156];
            switch (flag) {
                'L', 'K', 'x' => {
                    if (size > meta_left) return error.HeadersTooLarge;
                    meta_left -= size;
                    const data = try r.scratch.alloc(u8, @intCast(size));
                    try r.readAll(data);
                    try r.discard(padding(size));
                    switch (flag) {
                        'L' => long_name = std.mem.sliceTo(data, 0),
                        'K' => long_link = std.mem.sliceTo(data, 0),
                        else => try pax.parse(r.scratch, data),
                    }
                    continue;
                },
                'g' => {
                    try r.discard(size + padding(size));
                    continue;
                },
                else => {},
            }
            // Copied: `hdr` is gone once this returns.
            var e: Entry = .{
                .path = long_name orelse pax.path orelse try ustarName(r.scratch, &hdr),
                .link = long_link orelse pax.linkpath orelse try r.scratch.dupe(u8, field(hdr[157..257])),
                .kind = .file,
                .mode = @intCast((try number(hdr[100..108])) & 0o7777),
                .uid = pax.uid orelse @truncate(try number(hdr[108..116])),
                .gid = pax.gid orelse @truncate(try number(hdr[116..124])),
                .mtime = pax.mtime orelse @intCast(@min(try number(hdr[136..148]), std.math.maxInt(i64))),
                .size = pax.size orelse size,
                .xattrs = pax.xattrs.items,
            };
            e.kind = switch (flag) {
                0, '0', '7' => if (std.mem.endsWith(u8, e.path, "/")) .directory else .file,
                '1' => .hard_link,
                '2' => .symlink,
                '3' => .char,
                '4' => .block,
                '5' => .directory,
                '6' => .fifo,
                else => return error.UnsupportedTarEntry,
            };
            // Only a regular file's size is its body (a hard link's is usually 0, but not always).
            r.left = e.size;
            r.pad = padding(e.size);
            if (e.kind != .file) e.size = 0;
            return e;
        }
    }

    /// Up to `buf.len` bytes of the current entry's body; 0 at its end.
    pub fn read(r: *TarReader, buf: []u8) Error!usize {
        const want: usize = @intCast(@min(buf.len, r.left));
        if (want == 0) return 0;
        const n = r.in.readSliceShort(buf[0..want]) catch return error.ReadFailed;
        if (n == 0) return error.UnexpectedEndOfStream;
        r.left -= n;
        return n;
    }

    fn readAll(r: *TarReader, buf: []u8) Error!void {
        r.in.readSliceAll(buf) catch |e| return switch (e) {
            error.EndOfStream => error.UnexpectedEndOfStream,
            error.ReadFailed => error.ReadFailed,
        };
    }

    fn skipBody(r: *TarReader) Error!void {
        try r.discard(r.left + r.pad);
        r.left = 0;
        r.pad = 0;
    }

    fn discard(r: *TarReader, n: u64) Error!void {
        r.in.discardAll64(n) catch |e| return switch (e) {
            error.EndOfStream => error.UnexpectedEndOfStream,
            error.ReadFailed => error.ReadFailed,
        };
    }

    fn padding(size: u64) u64 {
        return (block - size % block) % block;
    }

    fn checksum(hdr: *const [block]u8) Error!void {
        const want = try number(hdr[148..156]);
        var sum: u64 = 0;
        var signed: i64 = 0;
        for (hdr, 0..) |c, i| {
            const b: u8 = if (i >= 148 and i < 156) ' ' else c;
            sum += b;
            // Some old tars summed the bytes as signed chars: each byte's two's complement value.
            signed += @as(i8, @bitCast(b));
        }
        if (want != sum and @as(i64, @intCast(want)) != signed) return error.BadTarHeader;
    }

    /// An octal field, or base-256 when its first byte has the high bit (GNU, for large values).
    /// Never over an i64's most, so a size and its padding can be added.
    fn number(f: []const u8) Error!u64 {
        if (f.len > 0 and f[0] & 0x80 != 0) {
            if (f[0] == 0xff) return error.BadTarHeader;
            var v: u64 = f[0] & 0x7f;
            for (f[1..]) |c| {
                if (v >> 55 != 0) return error.BadTarHeader;
                v = (v << 8) | c;
            }
            return v;
        }
        const t = std.mem.trim(u8, field(f), " ");
        if (t.len == 0) return 0;
        return std.fmt.parseInt(u64, t, 8) catch error.BadTarHeader;
    }

    fn field(f: []const u8) []const u8 {
        return std.mem.sliceTo(f, 0);
    }

    /// The name, with POSIX ustar's prefix (GNU's magic uses that space for other things).
    fn ustarName(scratch: Allocator, hdr: *const [block]u8) Error![]const u8 {
        const name = field(hdr[0..100]);
        const prefix = field(hdr[345..500]);
        if (!std.mem.eql(u8, hdr[257..263], "ustar\x00") or prefix.len == 0) return scratch.dupe(u8, name);
        return std.mem.concat(scratch, u8, &.{ prefix, "/", name });
    }
};

const Pax = struct {
    path: ?[]const u8 = null,
    linkpath: ?[]const u8 = null,
    size: ?u64 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    mtime: ?i64 = null,
    xattrs: std.ArrayList(Xattr) = .empty,

    /// Records of `<len> <key>=<value>\n`, where `len` counts the whole record.
    fn parse(p: *Pax, scratch: Allocator, data: []const u8) Error!void {
        var rest = data;
        while (rest.len > 0) {
            const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse return error.BadTarHeader;
            const len = std.fmt.parseInt(usize, rest[0..sp], 10) catch return error.BadTarHeader;
            if (len <= sp + 1 or len > rest.len or rest[len - 1] != '\n') return error.BadTarHeader;
            const rec = rest[sp + 1 .. len - 1];
            rest = rest[len..];
            const eq = std.mem.indexOfScalar(u8, rec, '=') orelse return error.BadTarHeader;
            const key = rec[0..eq];
            const value = rec[eq + 1 ..];
            if (std.mem.eql(u8, key, "path")) {
                p.path = value;
            } else if (std.mem.eql(u8, key, "linkpath")) {
                p.linkpath = value;
            } else if (std.mem.eql(u8, key, "size")) {
                p.size = std.fmt.parseInt(u63, value, 10) catch return error.BadTarHeader;
            } else if (std.mem.eql(u8, key, "uid")) {
                p.uid = std.fmt.parseInt(u32, value, 10) catch return error.BadTarHeader;
            } else if (std.mem.eql(u8, key, "gid")) {
                p.gid = std.fmt.parseInt(u32, value, 10) catch return error.BadTarHeader;
            } else if (std.mem.eql(u8, key, "mtime")) {
                // Seconds, maybe with a fraction, which is dropped.
                const whole = value[0 .. std.mem.indexOfScalar(u8, value, '.') orelse value.len];
                p.mtime = std.fmt.parseInt(i64, whole, 10) catch return error.BadTarHeader;
            } else if (std.mem.cutPrefix(u8, key, "SCHILY.xattr.")) |name| {
                try p.xattrs.append(scratch, .{ .name = name, .value = value });
            }
        }
    }
};

// --- writing a layer ---

/// The whiteout prefix, and the name that makes a directory opaque (what lower layers had in it
/// is gone), from the OCI image spec ("Whiteouts").
const wh_prefix = ".wh.";
const wh_opaque = ".wh..wh..opq";

fn applyTar(
    gpa: Allocator,
    io: std.Io,
    root: linux.fd_t,
    in: *std.Io.Reader,
    opts: Options,
    totals: *Totals,
) Error!void {
    var entry_arena: std.heap.ArenaAllocator = .init(gpa);
    defer entry_arena.deinit();
    var held: Held = .{ .gpa = gpa, .strings = .init(gpa) };
    defer held.deinit();

    var tr: TarReader = .{ .in = in, .scratch = entry_arena.allocator() };
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        _ = entry_arena.reset(.retain_capacity);
        const e = try tr.next() orelse break;
        totals.entries += 1;
        if (totals.entries > opts.max_entries) return error.TooManyEntries;
        const path = try clean(tr.scratch, e.path);
        const slash = std.mem.lastIndexOfScalar(u8, path, '/');
        const parent_path = if (slash) |s| path[0..s] else "";
        const name = if (slash) |s| path[s + 1 ..] else path;

        if (opts.whiteouts and std.mem.startsWith(u8, name, wh_prefix)) {
            try whiteout(gpa, io, root, parent_path, name, &held);
            continue;
        }
        if (opts.whiteouts) try held.mark(path, opts);
        if (path.len == 0) {
            // The archive's own root ("./"): only its metadata.
            if (e.kind == .directory) try held.addDir(e, path, opts);
            continue;
        }
        const parent = try ensureDir(tr.scratch, root, parent_path);
        defer _ = linux.close(parent);
        const z = try tr.scratch.dupeSentinel(u8, name, 0);
        try replace(io, parent, z, e.kind == .directory);
        switch (e.kind) {
            .directory => {
                const rc = linux.mkdirat(parent, z, 0o700);
                if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST)
                    return fsFail("mkdir", linux.errno(rc));
                try held.addDir(e, path, opts);
            },
            .file => {
                const rc = linux.openat(parent, z, .{
                    .ACCMODE = .WRONLY,
                    .CREAT = true,
                    .EXCL = true,
                    .NOFOLLOW = true,
                    .CLOEXEC = true,
                }, 0o600);
                if (linux.errno(rc) != .SUCCESS) return fsFail("create a file", linux.errno(rc));
                const fd: linux.fd_t = @intCast(rc);
                defer _ = linux.close(fd);
                totals.bytes += e.size;
                if (totals.bytes > opts.max_bytes) return error.LayerTooLarge;
                while (true) {
                    const n = try tr.read(&buf);
                    if (n == 0) break;
                    try writeAll(fd, buf[0..n]);
                }
                if (e.size >= start_writeback_at) startWriteback(fd);
                try setXattrs(fd, e.xattrs, opts);
                try own(fd, e, opts);
            },
            .symlink => {
                const target = try tr.scratch.dupeSentinel(u8, e.link, 0);
                const rc = linux.symlinkat(target, parent, z);
                if (linux.errno(rc) != .SUCCESS) return fsFail("symlink", linux.errno(rc));
                if (opts.owners) {
                    const c = linux.fchownat(parent, z, e.uid, e.gid, linux.AT.SYMLINK_NOFOLLOW);
                    if (linux.errno(c) != .SUCCESS) return fsFail("chown a symlink", linux.errno(c));
                }
            },
            .hard_link => try hardLink(tr.scratch, root, parent, z, e.link),
            .fifo => {
                const rc = linux.mknodat(parent, z, linux.S.IFIFO | (e.mode & 0o777), 0);
                if (linux.errno(rc) != .SUCCESS) return fsFail("mkfifo", linux.errno(rc));
                if (opts.owners) {
                    const c = linux.fchownat(parent, z, e.uid, e.gid, linux.AT.SYMLINK_NOFOLLOW);
                    if (linux.errno(c) != .SUCCESS) return fsFail("chown a fifo", linux.errno(c));
                }
                _ = linux.fchmodat(parent, z, e.mode & 0o7777);
            },
            .char, .block => {
                totals.devices += 1;
                continue;
            },
        }
        if (e.kind != .directory and e.kind != .hard_link) setTime(parent, z, e.mtime);
    }

    // Deepest first, so a parent's time is set after its children's directories are done.
    var i = held.dirs.items.len;
    while (i > 0) {
        i -= 1;
        const d = held.dirs.items[i];
        _ = entry_arena.reset(.retain_capacity);
        const p = try entry_arena.allocator().dupeSentinel(u8, if (d.path.len == 0) "." else d.path, 0);
        const fd = switch (sandbox.openIn(root, p, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
        }, 0, 0)) {
            .fd => |f| f,
            // Replaced by something else later in the layer.
            .err => continue,
        };
        defer _ = linux.close(fd);
        try setXattrs(fd, d.xattrs, opts);
        var dir_entry = d;
        // Rootless, the runner must still be able to write into it (the next layer, a removal):
        // inside, the step's root passes every permission check on the runner's files anyway.
        if (!opts.owners) dir_entry.mode |= 0o700;
        try own(fd, dir_entry, opts);
        setTime(fd, null, d.mtime);
    }
}

/// What is remembered of a layer until all of it is in.
const Held = struct {
    gpa: Allocator,
    strings: std.heap.ArenaAllocator,
    /// The hash of every path this layer made, and of its parents: an opaque directory keeps
    /// those, whichever order the archive has them in.
    made: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Directories' modes, owners and times, set once the layer is in: a directory made read-only
    /// before its children are written would refuse them (rootless), and writing them moves its
    /// time.
    dirs: std.ArrayList(Entry) = .empty,
    dirs_bytes: u64 = 0,

    fn deinit(h: *Held) void {
        h.made.deinit(h.gpa);
        h.dirs.deinit(h.gpa);
        h.strings.deinit();
    }

    fn hash(dir: []const u8, name: []const u8) u64 {
        var w: std.hash.Wyhash = .init(0);
        w.update(dir);
        if (dir.len > 0) w.update("/");
        w.update(name);
        return w.final();
    }

    fn mark(h: *Held, path: []const u8, opts: Options) Error!void {
        var rest = path;
        while (true) {
            const gop = try h.made.getOrPut(h.gpa, hash("", rest));
            if (gop.found_existing) return;
            if (h.made.count() > opts.max_entries) return error.TooManyEntries;
            rest = rest[0 .. std.mem.lastIndexOfScalar(u8, rest, '/') orelse return];
        }
    }

    fn has(h: *const Held, dir: []const u8, name: []const u8) bool {
        return h.made.contains(hash(dir, name));
    }

    fn addDir(h: *Held, e: Entry, path: []const u8, opts: Options) Error!void {
        const a = h.strings.allocator();
        var xattrs: usize = 0;
        h.dirs_bytes += @sizeOf(Entry) + path.len;
        for (e.xattrs) |x| if (xattrAllowed(x, opts)) {
            xattrs += 1;
            h.dirs_bytes += @sizeOf(Xattr) + x.name.len + x.value.len;
        };
        if (h.dirs_bytes > opts.max_held) return error.DirectoriesTooLarge;
        var out = e;
        out.path = try a.dupe(u8, path);
        out.link = "";
        const kept = try a.alloc(Xattr, xattrs);
        out.xattrs = kept;
        var i: usize = 0;
        for (e.xattrs) |x| if (xattrAllowed(x, opts)) {
            kept[i] = .{ .name = try a.dupe(u8, x.name), .value = try a.dupe(u8, x.value) };
            i += 1;
        };
        try h.dirs.append(h.gpa, out);
    }
};

/// The longest path Linux takes, without its ending zero.
const max_path = linux.PATH_MAX - 1;

/// An archive path as a relative path with no `.` or empty components ("" for the root), or
/// `error.PathEscapesRootfs` for any `..`. One over `max_path` is refused, as Linux would.
pub fn clean(a: Allocator, raw: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, raw, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        if (std.mem.eql(u8, c, "..")) return error.PathEscapesRootfs;
        if (std.mem.indexOfScalar(u8, c, 0) != null) return error.BadTarHeader;
        if (out.items.len > 0) try out.append(a, '/');
        try out.appendSlice(a, c);
        if (out.items.len > max_path) return error.PathTooLong;
    }
    return out.items;
}

/// `.wh.<name>` removes `name` from the layers below; `.wh..wh..opq` empties its directory of
/// what they had, keeping what this layer made. Neither is written.
fn whiteout(
    gpa: Allocator,
    io: std.Io,
    root: linux.fd_t,
    parent_path: []const u8,
    name: []const u8,
    held: *const Held,
) Error!void {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const p = try a.dupeSentinel(u8, if (parent_path.len == 0) "." else parent_path, 0);
    const parent = switch (sandbox.openIn(root, p, .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0, 0)) {
        .fd => |f| f,
        .err => return, // Nothing below to hide.
    };
    defer _ = linux.close(parent);
    if (std.mem.eql(u8, name, wh_opaque)) {
        var dir: std.Io.Dir = .{ .handle = parent };
        // Until nothing is left to remove: a directory changed while it is read may skip names.
        var removed = true;
        while (removed) {
            removed = false;
            var it = dir.iterate();
            while (it.next(io) catch |e| return readFail(e)) |child| {
                if (held.has(parent_path, child.name)) continue;
                var buf: [256]u8 = undefined;
                try removeAt(io, parent, try nameZ(&buf, child.name));
                removed = true;
            }
        }
        return;
    }
    const target = name[wh_prefix.len..];
    // Other `.wh..wh.` names are aufs's own bookkeeping (`.wh..wh.plnk`), not whiteouts.
    if (std.mem.startsWith(u8, target, wh_prefix)) return;
    if (target.len == 0 or std.mem.eql(u8, target, ".") or std.mem.eql(u8, target, ".."))
        return error.BadWhiteout;
    try removeAt(io, parent, try a.dupeSentinel(u8, target, 0));
}

/// Makes room for an entry named `name` in `parent`: what is there goes, unless it and the new
/// entry are both directories.
fn replace(io: std.Io, parent: linux.fd_t, name: [:0]const u8, dir: bool) Error!void {
    var st: linux.Statx = undefined;
    const rc = linux.statx(parent, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
    if (linux.errno(rc) == .NOENT) return;
    if (linux.errno(rc) != .SUCCESS) return fsFail("stat", linux.errno(rc));
    if (dir and st.mode & linux.S.IFMT == linux.S.IFDIR) return;
    try removeAt(io, parent, name);
}

fn readFail(e: anyerror) (FsError || std.Io.Cancelable) {
    return if (e == error.Canceled) error.Canceled else fsFail("read a directory", .IO);
}

fn nameZ(buf: *[256]u8, name: []const u8) FsError![:0]const u8 {
    if (name.len >= buf.len) return fsFail("read a directory", .NAMETOOLONG);
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    return buf[0..name.len :0];
}

/// Removes `name` in `parent` and, for a directory, everything under it, through no symlink. A
/// directory without write permission for its owner gets it first (a rootless runner's files).
/// A cancel while a directory is read is returned as it is: it is no failure of the filesystem.
pub fn removeAt(io: std.Io, parent: linux.fd_t, name: [:0]const u8) (FsError || std.Io.Cancelable)!void {
    var removal: Removal = .{ .io = io };
    return removal.remove(parent, name, 0);
}

/// One `removeAt`, in bounded stack and descriptors: a directory `max_depth` down is moved up into
/// the one being removed (`top`), and emptied from there.
const Removal = struct {
    io: std.Io,
    top: linux.fd_t = -1,
    lifted: u64 = 0,

    const max_depth = 64;

    fn remove(
        m: *Removal,
        parent: linux.fd_t,
        name: [:0]const u8,
        depth: u32,
    ) (FsError || std.Io.Cancelable)!void {
        const rc = linux.unlinkat(parent, name, 0);
        switch (linux.errno(rc)) {
            .SUCCESS, .NOENT => return,
            .ISDIR, .PERM => {},
            else => |e| return fsFail("unlink", e),
        }
        try unlock(parent, name);
        if (depth == max_depth) return m.lift(parent, name);
        const o = linux.openat(parent, name, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .NOFOLLOW = true,
            .CLOEXEC = true,
        }, 0);
        if (linux.errno(o) != .SUCCESS) return fsFail("open a directory to remove", linux.errno(o));
        const fd: linux.fd_t = @intCast(o);
        {
            defer _ = linux.close(fd);
            if (depth == 0) m.top = fd;
            var dir: std.Io.Dir = .{ .handle = fd };
            var it = dir.iterate();
            var buf: [256]u8 = undefined;
            while (it.next(m.io) catch |e| return readFail(e)) |child| {
                try m.remove(fd, try nameZ(&buf, child.name), depth + 1);
                // The directory changed under the iterator: start it again.
                it = dir.iterate();
            }
        }
        const r = linux.unlinkat(parent, name, linux.AT.REMOVEDIR);
        if (linux.errno(r) != .SUCCESS) return fsFail("rmdir", linux.errno(r));
    }

    /// Lets the owner read, empty and move (its `..` is written) the directory `name`, never what a
    /// symlink of that name leads to.
    fn unlock(parent: linux.fd_t, name: [:0]const u8) FsError!void {
        const flags: linux.O = .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true };
        const fd = switch (sandbox.openIn(parent, name, flags, 0, 0)) {
            .fd => |f| f,
            .err => |e| return fsFail("open a directory to remove", e),
        };
        defer _ = linux.close(fd);
        var buf: [32]u8 = undefined;
        const self = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch
            return fsFail("open a directory to remove", .NAMETOOLONG);
        _ = linux.fchmodat(linux.AT.FDCWD, self, 0o700);
    }

    fn lift(m: *Removal, parent: linux.fd_t, name: [:0]const u8) FsError!void {
        while (true) {
            var buf: [32]u8 = undefined;
            const to = std.fmt.bufPrintSentinel(&buf, lifted_prefix ++ "{d}", .{m.lifted}, 0) catch
                return fsFail("move a directory to remove", .NAMETOOLONG);
            m.lifted += 1;
            switch (linux.errno(linux.renameat(parent, name, m.top, to))) {
                .SUCCESS => return,
                .EXIST, .NOTEMPTY, .NOTDIR => {},
                else => |e| return fsFail("move a directory to remove", e),
            }
        }
    }
};

const lifted_prefix = ".removing-";

/// The directory at `path` in the rootfs, made (with its parents, mode 0755) when missing, for
/// the `*at` calls. Symlinks on the way are followed inside the rootfs.
fn ensureDir(a: Allocator, root: linux.fd_t, path: []const u8) Error!linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true };
    const p = try a.dupeSentinel(u8, path, 0);
    // The deepest part that exists, `p[0..end]`, then each name after it.
    var end = path.len;
    var at = while (true) {
        p[end] = 0;
        switch (sandbox.openIn(root, if (end == 0) "." else p.ptr, flags, 0, 0)) {
            .fd => |f| break f,
            .err => |e| if (e != .NOENT or end == 0) return fsFail("open a directory", e),
        }
        end = std.mem.lastIndexOfScalar(u8, path[0..end], '/') orelse 0;
    };
    errdefer _ = linux.close(at);
    var names = std.mem.tokenizeScalar(u8, path[end..], '/');
    while (names.next()) |n| {
        const name = try a.dupeSentinel(u8, n, 0);
        const e = linux.errno(linux.mkdirat(at, name, 0o755));
        if (e != .SUCCESS and e != .EXIST) return fsFail("mkdir", e);
        const next = switch (sandbox.openIn(at, name, flags, 0, 0)) {
            .fd => |f| f,
            .err => |err| return fsFail("open a directory", err),
        };
        _ = linux.close(at);
        at = next;
    }
    return at;
}

/// A hard link `name` in `parent` to `target`, a path in the rootfs: opened there without
/// following its last component, and linked from the descriptor, never a directory.
fn hardLink(a: Allocator, root: linux.fd_t, parent: linux.fd_t, name: [:0]const u8, target: []const u8) Error!void {
    const t = try clean(a, target);
    if (t.len == 0) return error.HardLinkTarget;
    const fd = switch (sandbox.openIn(root, try a.dupeSentinel(u8, t, 0), .{
        .ACCMODE = .RDONLY,
        .PATH = true,
        .NOFOLLOW = true,
    }, 0, 0)) {
        .fd => |f| f,
        .err => return error.HardLinkTarget,
    };
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS or
        st.mode & linux.S.IFMT == linux.S.IFDIR) return error.HardLinkTarget;
    // From the descriptor: AT_EMPTY_PATH needs CAP_DAC_READ_SEARCH, which a rootless runner has
    // not; its /proc link does the same without it.
    var rc = linux.linkat(fd, "", parent, name, linux.AT.EMPTY_PATH);
    if (linux.errno(rc) == .NOENT or linux.errno(rc) == .PERM) {
        var buf: [32]u8 = undefined;
        const proc = std.fmt.bufPrintSentinel(&buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
        rc = linux.linkat(linux.AT.FDCWD, proc, parent, name, linux.AT.SYMLINK_FOLLOW);
    }
    if (linux.errno(rc) != .SUCCESS) return fsFail("hard link", linux.errno(rc));
}

/// Owner first, then mode: changing the owner clears set-uid and set-gid bits.
fn own(fd: linux.fd_t, e: Entry, opts: Options) FsError!void {
    if (opts.owners) {
        const rc = linux.fchown(fd, e.uid, e.gid);
        if (linux.errno(rc) != .SUCCESS) return fsFail("chown", linux.errno(rc));
    }
    const rc = linux.fchmod(fd, e.mode & 0o7777);
    if (linux.errno(rc) != .SUCCESS) return fsFail("chmod", linux.errno(rc));
}

/// Those the rootfs may have (see the file's comment) that fit Linux's limits.
fn xattrAllowed(x: Xattr, opts: Options) bool {
    if (x.name.len > 255 or x.value.len > 64 << 10) return false;
    if (std.mem.eql(u8, x.name, "security.capability")) return opts.owners;
    return std.mem.startsWith(u8, x.name, "user.") and
        !std.mem.startsWith(u8, x.name, "user.overlay.");
}

fn setXattrs(fd: linux.fd_t, xattrs: []const Xattr, opts: Options) Error!void {
    for (xattrs) |x| {
        if (!xattrAllowed(x, opts)) continue;
        var buf: [256]u8 = undefined;
        @memcpy(buf[0..x.name.len], x.name);
        buf[x.name.len] = 0;
        // Best effort, as Docker's is for xattrs the filesystem refuses.
        _ = linux.fsetxattr(fd, buf[0..x.name.len :0], x.value.ptr, x.value.len, 0);
    }
}

fn setTime(dir: linux.fd_t, name: ?[*:0]const u8, mtime: i64) void {
    const t: linux.timespec = .{ .sec = @intCast(mtime), .nsec = 0 };
    const times = [2]linux.timespec{ t, t };
    _ = linux.utimensat(dir, name, &times, if (name != null) linux.AT.SYMLINK_NOFOLLOW else 0);
}

/// Files at least this big have their writeback started when they are written (`startWriteback`).
const start_writeback_at = 128 * 1024;

/// `SYNC_FILE_RANGE_WRITE` over the whole file: the kernel starts writing its pages out and this
/// returns at once, waiting for nothing and promising nothing. An image unpacks into the page
/// cache, and the store's `syncfs` before the rename (`Store.syncFilesystem`) then had a gigabyte
/// or more to write on its own (9.5 s of a 22 s pull of a 1.2 GB image on a laptop's NVMe); this
/// overlaps that with the unpacking. Durability is still `syncfs`'s alone, so a failure or a
/// filesystem without the call is ignored.
fn startWriteback(fd: linux.fd_t) void {
    const write = 2;
    _ = linux.syscall4(.sync_file_range, @abs(fd), 0, 0, write);
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) FsError!void {
    var rest = bytes;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        switch (linux.errno(rc)) {
            .SUCCESS => rest = rest[rc..],
            .INTR => {},
            else => |e| return fsFail("write", e),
        }
    }
    // An image's tree is in the store: its floor is looked at every so often (`disk.grew`).
    disk.grew(bytes.len);
}

/// Whether the last failing call (`last_fs_error`) was refused for room, as what `disk.noRoom`
/// takes.
pub fn lastNoRoom() ?anyerror {
    return disk.roomError(last_fs_error.errno);
}

// --- tests ---

/// A tar archive built in memory, for the tests: entries as an image builder writes them.
pub const TestTar = struct {
    out: std.ArrayList(u8) = .empty,
    a: Allocator,

    pub const Spec = struct {
        path: []const u8,
        kind: Kind = .file,
        body: []const u8 = "",
        link: []const u8 = "",
        mode: u32 = 0o644,
        uid: u32 = 0,
        gid: u32 = 0,
        mtime: u64 = 1_700_000_000,
        /// Written as a PAX header before the entry.
        pax: []const u8 = "",
        /// The header's size, in base-256, when it is not the body's.
        size: ?u64 = null,
        /// The header's type, when it is not `kind`'s.
        flag: ?u8 = null,
    };

    pub fn add(t: *TestTar, s: Spec) !void {
        if (s.pax.len > 0) try t.header(.{ .path = "pax", .body = s.pax }, 'x');
        try t.header(s, s.flag orelse switch (s.kind) {
            .file => '0',
            .hard_link => '1',
            .symlink => '2',
            .char => '3',
            .block => '4',
            .directory => '5',
            .fifo => '6',
        });
    }

    fn header(t: *TestTar, s: Spec, flag: u8) !void {
        var h: [512]u8 = @splat(0);
        @memcpy(h[0..s.path.len], s.path);
        _ = try std.fmt.bufPrint(h[100..107], "{o:0>7}", .{s.mode});
        _ = try std.fmt.bufPrint(h[108..115], "{o:0>7}", .{s.uid});
        _ = try std.fmt.bufPrint(h[116..123], "{o:0>7}", .{s.gid});
        _ = try std.fmt.bufPrint(h[124..135], "{o:0>11}", .{s.body.len});
        if (s.size) |n| {
            h[124..128].* = .{ 0x80, 0, 0, 0 };
            std.mem.writeInt(u64, h[128..136], n, .big);
        }
        _ = try std.fmt.bufPrint(h[136..147], "{o:0>11}", .{s.mtime});
        h[156] = flag;
        @memcpy(h[157..][0..s.link.len], s.link);
        @memcpy(h[257..263], "ustar\x00");
        @memcpy(h[263..265], "00");
        @memset(h[148..156], ' ');
        var sum: u32 = 0;
        for (h) |c| sum += c;
        _ = try std.fmt.bufPrint(h[148..155], "{o:0>6}\x00", .{sum});
        try t.out.appendSlice(t.a, &h);
        try t.out.appendSlice(t.a, s.body);
        try t.out.appendNTimes(t.a, 0, (512 - s.body.len % 512) % 512);
    }

    pub fn paxRecord(a: Allocator, key: []const u8, value: []const u8) ![]const u8 {
        const body = key.len + value.len + 3;
        var len = body + 1;
        while (std.fmt.count("{d}", .{len}) + body != len) len += 1;
        return std.fmt.allocPrint(a, "{d} {s}={s}\n", .{ len, key, value });
    }

    pub fn finish(t: *TestTar) ![]const u8 {
        try t.out.appendNTimes(t.a, 0, 1024);
        return t.out.items;
    }
};

const testing = std.testing;
const paxRecord = TestTar.paxRecord;

/// `n` times `c`, at compile time.
pub fn repeat(comptime c: u8, comptime n: usize) *const [n]u8 {
    const S = struct {
        const out: [n]u8 = @splat(c);
    };
    return &S.out;
}

fn openRoot(io: std.Io, tmp: *testing.TmpDir, arena: Allocator) !linux.fd_t {
    _ = io;
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const rc = linux.open(try arena.dupeSentinel(u8, path, 0), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    try testing.expect(linux.errno(rc) == .SUCCESS);
    return @intCast(rc);
}

fn applyBytes(root: linux.fd_t, bytes: []const u8, diff_id: []const u8) !void {
    var r: std.Io.Reader = .fixed(bytes);
    var totals: Totals = .{};
    try apply(testing.allocator, testing.io, root, &r, diff_id, .{ .owners = false }, &totals);
}

fn applyWith(root: linux.fd_t, bytes: []const u8, diff_id: []const u8, pipeline: bool) !void {
    var r: std.Io.Reader = .fixed(bytes);
    var totals: Totals = .{};
    try apply(testing.allocator, testing.io, root, &r, diff_id, .{ .owners = false, .pipeline = pipeline }, &totals);
}

fn readTmp(tmp: *testing.TmpDir, arena: Allocator, path: []const u8) ![]const u8 {
    return tmp.dir.readFileAlloc(testing.io, path, arena, .limited(1 << 20));
}

test "native oci layer: files, dirs, symlinks and hard links land in the rootfs, whiteouts remove what layers below had" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    var t1: TestTar = .{ .a = arena };
    try t1.add(.{ .path = "./", .kind = .directory, .mode = 0o755 });
    try t1.add(.{ .path = "usr/", .kind = .directory, .mode = 0o755 });
    try t1.add(.{ .path = "usr/bin/", .kind = .directory, .mode = 0o755 });
    try t1.add(.{ .path = "usr/bin/tool", .body = "#!/bin/sh\n", .mode = 0o4755 });
    try t1.add(.{ .path = "bin", .kind = .symlink, .link = "usr/bin" });
    try t1.add(.{ .path = "etc/gone", .body = "old" });
    try t1.add(.{ .path = "etc/keep", .body = "kept" });
    try t1.add(.{ .path = "opaque/old", .body = "old" });
    try t1.add(.{ .path = "usr/bin/tool2", .kind = .hard_link, .link = "usr/bin/tool" });
    try t1.add(.{ .path = "dev/null", .kind = .char });
    try t1.add(.{ .path = "fifo", .kind = .fifo });
    // A long name, through PAX.
    const long = "deep/" ++ repeat('d', 150) ++ "/file";
    try t1.add(.{ .path = "x", .body = "long", .pax = try paxRecord(arena, "path", long) });
    const tar1 = try t1.finish();
    var sum: [32]u8 = undefined;
    Sha256.hash(tar1, &sum, .{});
    try applyBytes(root, tar1, try std.fmt.allocPrint(arena, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)}));

    try testing.expectEqualStrings("#!/bin/sh\n", try readTmp(&tmp, arena, "usr/bin/tool"));
    // Through the symlink, inside the rootfs.
    try testing.expectEqualStrings("#!/bin/sh\n", try readTmp(&tmp, arena, "bin/tool2"));
    const st = try tmp.dir.statFile(testing.io, "usr/bin/tool", .{});
    try testing.expectEqual(@as(u32, 0o4755), @as(u32, @intCast(st.permissions.toMode() & 0o7777)));
    try testing.expectEqual(@as(u64, 2), st.nlink);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "dev/null", .{}));
    try testing.expectEqualStrings("long", try readTmp(&tmp, arena, long));

    // Layer 2: a whiteout, an opaque directory (its marker after the layer's own entry in it), a
    // file over a directory, and a file written through the usrmerge symlink.
    var t2: TestTar = .{ .a = arena };
    try t2.add(.{ .path = "etc/.wh.gone" });
    try t2.add(.{ .path = "opaque/new", .body = "new" });
    try t2.add(.{ .path = "opaque/.wh..wh..opq" });
    try t2.add(.{ .path = "deep", .body = "now a file" });
    try t2.add(.{ .path = "bin/added", .body = "via symlink" });
    try applyBytes(root, try t2.finish(), "");

    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "etc/gone", .{}));
    try testing.expectEqualStrings("kept", try readTmp(&tmp, arena, "etc/keep"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "opaque/old", .{}));
    try testing.expectEqualStrings("new", try readTmp(&tmp, arena, "opaque/new"));
    try testing.expectEqualStrings("now a file", try readTmp(&tmp, arena, "deep"));
    try testing.expectEqualStrings("via symlink", try readTmp(&tmp, arena, "usr/bin/added"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, ".wh.gone", .{}));
}

test "native oci layer: no entry, link or symlink reaches outside the rootfs" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "rootfs");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "outside", .data = "host" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const rc = linux.open(try std.fmt.allocPrintSentinel(arena, "{s}/rootfs", .{base}, 0), .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    const root: linux.fd_t = @intCast(rc);
    defer _ = linux.close(root);

    // `..` refuses the layer, in a path or a hard link's target.
    for ([_]TestTar.Spec{
        .{ .path = "../outside", .body = "x" },
        .{ .path = "a/../../outside", .body = "x" },
        .{ .path = "link", .kind = .hard_link, .link = "../outside" },
    }) |s| {
        var t: TestTar = .{ .a = arena };
        try t.add(s);
        try testing.expectError(error.PathEscapesRootfs, applyBytes(root, try t.finish(), ""));
    }
    // A symlink to the host's file, then a file written through it, and a hard link to it: both
    // stay inside (the symlink's target is taken inside the rootfs, where there is nothing).
    var t: TestTar = .{ .a = arena };
    try t.add(.{ .path = "esc", .kind = .symlink, .link = try std.fmt.allocPrint(arena, "{s}/outside", .{base}) });
    try t.add(.{ .path = "escdir", .kind = .symlink, .link = "/../../.." });
    try t.add(.{ .path = "escdir/outside", .body = "written inside" });
    try t.add(.{ .path = "esc", .body = "replaced the symlink" });
    try applyBytes(root, try t.finish(), "");
    try testing.expectEqualStrings("host", try readTmp(&tmp, arena, "outside"));
    try testing.expectEqualStrings("written inside", try readTmp(&tmp, arena, "rootfs/outside"));
    try testing.expectEqualStrings("replaced the symlink", try readTmp(&tmp, arena, "rootfs/esc"));

    var t3: TestTar = .{ .a = arena };
    try t3.add(.{ .path = "hostlink", .kind = .symlink, .link = try std.fmt.allocPrint(arena, "{s}/outside", .{base}) });
    try t3.add(.{ .path = "hard", .kind = .hard_link, .link = "hostlink" });
    try applyBytes(root, try t3.finish(), "");
    // The hard link is to the symlink itself, not to the host's file it names.
    var lst: linux.Statx = undefined;
    _ = linux.statx(root, "hard", linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &lst);
    try testing.expectEqual(@as(u32, linux.S.IFLNK), lst.mode & linux.S.IFMT);
    // A hard link to a directory is refused.
    var t4: TestTar = .{ .a = arena };
    try t4.add(.{ .path = "d/", .kind = .directory });
    try t4.add(.{ .path = "dl", .kind = .hard_link, .link = "d" });
    try testing.expectError(error.HardLinkTarget, applyBytes(root, try t4.finish(), ""));
}

test "native oci layer: the diff id is checked with the decompressor on its own thread and without, and a cut stream fails" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    // The tar inside the gzip fixture, and its digest as an image config names it.
    var in: std.Io.Reader = .fixed(&test_gzip);
    const window = try arena.alloc(u8, std.compress.flate.max_window_len);
    var d: std.compress.flate.Decompress = .init(&in, .gzip, window);
    const tar = try d.reader.allocRemaining(arena, .unlimited);
    var sum: [32]u8 = undefined;
    Sha256.hash(tar, &sum, .{});
    const diff_id = try std.fmt.allocPrint(arena, "sha256:{s}", .{&std.fmt.bytesToHex(sum, .lower)});

    for ([_]bool{ true, false }) |pipeline| {
        try applyWith(root, &test_gzip, diff_id, pipeline);
        try applyWith(root, &test_zstd, "", pipeline);
        try testing.expectError(error.DiffIdMismatch, applyWith(root, &test_gzip, "sha256:" ++ repeat('0', 64), pipeline));
        try testing.expectError(error.ReadFailed, applyWith(root, test_gzip[0 .. test_gzip.len / 2], "", pipeline));
        try testing.expectError(error.ReadFailed, applyWith(root, test_zstd[0 .. test_zstd.len / 2], "", pipeline));
    }
}

test "native oci layer: gzip and zstd layers, xz and bzip2 told, and a diff id that does not match" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    // `printf 'zstd\n' > zstd.txt && tar --format=ustar -cf - zstd.txt | zstd -19`, and the
    // same with gzip -9 -n, made with GNU tar 1.35 and zstd 1.5.7 (external tools as oracles
    // only).
    try applyBytes(root, &test_zstd, "");
    try testing.expectEqualStrings("zstd\n", try readTmp(&tmp, arena, "zstd.txt"));
    try applyBytes(root, &test_gzip, "");
    try testing.expectEqualStrings("gzip\n", try readTmp(&tmp, arena, "gzip.txt"));
    // xz and bzip2 are told, not misread as a tar.
    try testing.expectError(error.UnsupportedCompression, applyBytes(root, "\xfd7zXZ\x00\x00\x01", ""));
    try testing.expectError(error.UnsupportedCompression, applyBytes(root, "BZh91AY&SY", ""));

    var t: TestTar = .{ .a = arena };
    try t.add(.{ .path = "f", .body = "x" });
    try testing.expectError(error.DiffIdMismatch, applyBytes(root, try t.finish(), "sha256:" ++ repeat('0', 64)));
}

test "native oci layer: base-256 numbers and checksums in tar headers" {
    try testing.expectEqual(@as(u64, 0o755), try TarReader.number("0000755\x00"));
    try testing.expectEqual(@as(u64, 0), try TarReader.number("\x00\x00\x00"));
    try testing.expectEqual(@as(u64, 0x01020304), try TarReader.number("\x80\x00\x00\x00\x00\x00\x00\x00\x01\x02\x03\x04"));
    try testing.expectError(error.BadTarHeader, TarReader.number("0009"));
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var t: TestTar = .{ .a = a.allocator() };
    try t.add(.{ .path = "f", .body = "x" });
    const bytes = try t.finish();
    var bad = try a.allocator().dupe(u8, bytes);
    bad[0] = 'g';
    var r: std.Io.Reader = .fixed(bad);
    var tr: TarReader = .{ .in = &r, .scratch = a.allocator() };
    try testing.expectError(error.BadTarHeader, tr.next());
}

test "allocation failures: a layer applied, with PAX headers, whiteouts, gzip and zstd" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    var t: TestTar = .{ .a = arena };
    try t.add(.{ .path = "./", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "d/", .kind = .directory, .mode = 0o755 });
    try t.add(.{ .path = "x", .body = "pax", .pax = try std.mem.concat(arena, u8, &.{
        try paxRecord(arena, "path", "d/" ++ repeat('p', 110)),
        try paxRecord(arena, "SCHILY.xattr.user.a", "1"),
    }) });
    try t.add(.{ .path = "d/gone", .body = "x" });
    try t.add(.{ .path = "d/.wh.gone" });
    try t.add(.{ .path = "o/old", .body = "x" });
    try t.add(.{ .path = "o/.wh..wh..opq" });
    try t.add(.{ .path = "l", .kind = .symlink, .link = "d" });
    const plain = try t.finish();

    // Every failure from one on, the layer's memory freed each time. A run may still succeed:
    // each entry's memory is an arena reset with `.retain_capacity`, which keeps what it has when
    // the larger block it tries for fails, on purpose (`checkNoLeaks`). Each run applies the
    // layer over the last one's rootfs, as a layer over a lower one.
    const S = struct {
        fn run(gpa: Allocator, fd: linux.fd_t, bytes: []const u8) !void {
            var r: std.Io.Reader = .fixed(bytes);
            var totals: Totals = .{};
            try apply(gpa, testing.io, fd, &r, "", .{ .owners = false }, &totals);
        }
    };
    const af = @import("../../testing/alloc_failures.zig");
    try af.checkNoLeaks(S.run, .{ root, plain });
    try af.checkNoLeaks(S.run, .{ root, @as([]const u8, &test_gzip) });
    try af.checkNoLeaks(S.run, .{ root, @as([]const u8, &test_zstd) });
}

/// The fixtures of the gzip and zstd test (see there).
pub const test_zstd = [_]u8{ 0x28, 0xb5, 0x2f, 0xfd, 0x04, 0x68, 0x6d, 0x02, 0x00, 0x72, 0x43, 0x0b, 0x10, 0xb0, 0xeb, 0x67, 0x14, 0xca, 0x57, 0xc3, 0x12, 0x09, 0x43, 0x5a, 0xe0, 0x5b, 0x89, 0x72, 0x0a, 0x05, 0x4d, 0xa5, 0x96, 0xdd, 0x85, 0x92, 0xb5, 0xd6, 0xa1, 0x78, 0x82, 0xe8, 0xda, 0xf7, 0x39, 0x1f, 0xe5, 0xd8, 0xe2, 0xde, 0x18, 0x37, 0x5d, 0x8a, 0x94, 0xec, 0x05, 0x0b, 0x20, 0x80, 0x19, 0x99, 0x07, 0xf7, 0x05, 0x18, 0x07, 0x64, 0xc3, 0x79, 0x0a, 0x63, 0x00, 0x84, 0xbf, 0x9f, 0xc3, 0x83, 0x39, 0xc1, 0xa0, 0x00, 0xc3, 0xa9, 0xca, 0x01, 0xd8, 0x22, 0x42, 0x6f };
pub const test_gzip = [_]u8{ 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x03, 0xed, 0xd1, 0x31, 0x0a, 0xc2, 0x40, 0x10, 0x05, 0xd0, 0xad, 0x3d, 0x85, 0x27, 0x90, 0xdd, 0xb8, 0xd9, 0x9c, 0xc7, 0x2a, 0x58, 0x45, 0xe2, 0x06, 0x82, 0xa7, 0x77, 0xb5, 0xb4, 0xd0, 0xca, 0x40, 0xe0, 0xbd, 0xe6, 0xc3, 0xfc, 0x66, 0x98, 0x19, 0x1f, 0xd7, 0xdb, 0xa9, 0xae, 0x35, 0xfc, 0x51, 0x6c, 0x4a, 0xc9, 0xef, 0x6c, 0x3e, 0xb3, 0xe9, 0x43, 0xca, 0x7d, 0x97, 0x87, 0x21, 0xe6, 0xd7, 0x3c, 0xa5, 0x73, 0x57, 0xc2, 0x31, 0x86, 0x0d, 0x2c, 0xf7, 0x7a, 0x99, 0xdb, 0x2a, 0xf3, 0x34, 0x7d, 0x3d, 0xc2, 0xaf, 0x7e, 0xa7, 0xc6, 0xf6, 0xff, 0x43, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x60, 0x6f, 0x9e, 0xdf, 0x2f, 0x78, 0xa5, 0x00, 0x28, 0x00, 0x00 };

test "native oci layer: a cancel while a layer unpacks on two threads is a cancel, not a read that failed" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, a.allocator());
    defer _ = linux.close(root);

    const Task = struct {
        root: linux.fd_t,
        got: Error!bool = false,

        /// A registry that never sends the layer's bytes: the producer waits in it until cancelled,
        /// and the tar reader on an empty queue, where the pending cancel reaches it.
        fn silent(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            testing.io.sleep(.fromSeconds(600), .awake) catch return error.ReadFailed;
            return error.EndOfStream;
        }

        fn run(t: *@This()) void {
            var buf: [64]u8 = undefined;
            var src: std.Io.Reader = .{ .vtable = &.{ .stream = silent }, .buffer = &buf, .seek = 0, .end = 0 };
            // Waits until it is cancelled, then takes the cancel up again: it is pending while the
            // layer unpacks, as when a job is cancelled during its image's pull.
            testing.io.sleep(.fromSeconds(600), .awake) catch {};
            testing.io.recancel();
            var totals: Totals = .{};
            t.got = applyPiped(testing.allocator, testing.io, t.root, &src, "", .{ .owners = false, .pipeline = true }, &totals);
        }
    };
    var t: Task = .{ .root = root };
    var task = try testing.io.concurrent(Task.run, .{&t});
    // Returns once the task has: the producer, cancelled too, did not hold it up for its 600 s.
    task.cancel(testing.io);
    try testing.expectError(error.Canceled, t.got);
}

/// Applies `bytes` with at most `limit` bytes of memory at a time.
fn applyWithin(limit: usize, root: linux.fd_t, bytes: []const u8, opts: Options) !void {
    var limited: std.heap.DebugAllocator(.{ .enable_memory_limit = true }) = .init;
    defer _ = limited.deinit();
    limited.requested_memory_limit = limit;
    var r: std.Io.Reader = .fixed(bytes);
    var totals: Totals = .{};
    try apply(limited.allocator(), testing.io, root, &r, "", opts, &totals);
}

test "native oci layer: a size no file can have is refused" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    const most = std.math.maxInt(i64);
    const pax_max = try paxRecord(arena, "size", "18446744073709551615");
    for ([_]struct { TestTar.Spec, Error }{
        .{ .{ .path = "g", .flag = 'g', .size = std.math.maxInt(u64) }, error.BadTarHeader },
        .{ .{ .path = "g", .flag = 'g', .size = most + 1 }, error.BadTarHeader },
        .{ .{ .path = "g", .flag = 'g', .size = most }, error.UnexpectedEndOfStream },
        .{ .{ .path = "x", .flag = 'x', .size = most }, error.HeadersTooLarge },
        .{ .{ .path = "f", .size = most + 1 }, error.BadTarHeader },
        .{ .{ .path = "f", .size = most }, error.LayerTooLarge },
        .{ .{ .path = "f", .pax = pax_max }, error.BadTarHeader },
        .{ .{ .path = "d", .kind = .directory, .pax = pax_max }, error.BadTarHeader },
        .{ .{ .path = "d", .kind = .directory, .size = most }, error.UnexpectedEndOfStream },
    }) |c| {
        var t: TestTar = .{ .a = arena };
        try t.add(.{ .path = "one", .body = "x" });
        try t.add(c[0]);
        errdefer std.debug.print("{s}, size {?d}, pax {s}\n", .{ c[0].path, c[0].size, c[0].pax });
        try testing.expectError(c[1], applyBytes(root, try t.finish(), ""));
    }
}

test "native oci layer: a path as long as Linux takes is unpacked, a longer one refused" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);

    const long = try arena.dupe(u8, repeat('n', linux.PATH_MAX));
    for (1..21) |i| long[i * 200] = '/';
    const longest = long[0 .. long.len - 1];
    var t: TestTar = .{ .a = arena };
    try t.add(.{ .path = "x", .body = "in", .pax = try paxRecord(arena, "path", longest) });
    const to_longest = try paxRecord(arena, "linkpath", longest);
    try t.add(.{ .path = "hard", .kind = .hard_link, .pax = to_longest });
    try applyBytes(root, try t.finish(), "");
    try testing.expectEqualStrings("in", try readTmp(&tmp, arena, "hard"));

    const deep = try arena.alloc(u8, 900 << 10);
    for (deep, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '/';
    for ([_][]const u8{ long, deep }) |path| {
        var t2: TestTar = .{ .a = arena };
        try t2.add(.{ .path = "x", .pax = try paxRecord(arena, "path", path) });
        const got = applyWithin(8 << 20, root, try t2.finish(), .{ .owners = false });
        try testing.expectError(error.PathTooLong, got);
    }
}

test "native oci layer: memory stays in proportion to the layer" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);
    const opts: Options = .{ .owners = false };

    // Entries of a thousand directories each, none shared.
    var t: TestTar = .{ .a = arena };
    const deep = try arena.alloc(u8, 4001);
    for (deep, 0..) |*c, i| c.* = if (i % 2 == 0) 'd' else '/';
    const digits = "0123456789";
    for (digits) |c| {
        deep[0] = c;
        try t.add(.{ .path = "x", .pax = try paxRecord(arena, "path", deep) });
    }
    try applyWithin(4 << 20, root, try t.finish(), opts);

    // An opaque directory with a long path, filled through a short one by the layer below.
    var below: TestTar = .{ .a = arena };
    const long = try arena.dupe(u8, repeat('n', 3999));
    for (1..20) |i| long[i * 200] = '/';
    const at_long = try paxRecord(arena, "linkpath", long);
    try below.add(.{ .path = "x", .kind = .directory, .pax = try paxRecord(arena, "path", long) });
    try below.add(.{ .path = "short", .kind = .symlink, .pax = at_long });
    for (0..2000) |i| try below.add(.{ .path = try std.fmt.allocPrint(arena, "short/{d}", .{i}) });
    try applyBytes(root, try below.finish(), "");
    var above: TestTar = .{ .a = arena };
    const kept = try std.fmt.allocPrint(arena, "{s}/kept", .{long});
    const marker = try std.fmt.allocPrint(arena, "{s}/" ++ wh_opaque, .{long});
    try above.add(.{ .path = "x", .body = "kept", .pax = try paxRecord(arena, "path", kept) });
    try above.add(.{ .path = "x", .pax = try paxRecord(arena, "path", marker) });
    try applyWithin(4 << 20, root, try above.finish(), opts);
    try testing.expectEqualStrings("kept", try readTmp(&tmp, arena, "short/kept"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "short/1999", .{}));

    // The most each long header may hold is taken, once.
    const full = try arena.dupe(u8, repeat(0, 1 << 20));
    full[0] = 'f';
    const comment = try paxRecord(arena, "comment", repeat('c', (1 << 20) - 17));
    try testing.expectEqual(full.len, comment.len);
    var headers: TestTar = .{ .a = arena };
    for ("LKx", [_][]const u8{ full, full, comment }) |flag, body|
        try headers.add(.{ .path = "h", .flag = flag, .body = body });
    try headers.add(.{ .path = "x", .body = "long headers" });
    try applyWithin(16 << 20, root, try headers.finish(), opts);
    try testing.expectEqualStrings("long headers", try readTmp(&tmp, arena, "f"));
    var many: TestTar = .{ .a = arena };
    for (0..20) |_| try many.add(.{ .path = "h", .flag = 'L', .body = full });
    const refused = applyWithin(16 << 20, root, try many.finish(), opts);
    try testing.expectError(error.HeadersTooLarge, refused);

    // Directories' attributes, held until the layer's end: only those that will be set.
    for ([_][]const u8{ "SCHILY.xattr.user.a", "SCHILY.xattr.trusted.a" }, 0..) |key, i| {
        var dirs: TestTar = .{ .a = arena };
        const pax = try paxRecord(arena, key, repeat('v', 60_000));
        for (0..40) |_| try dirs.add(.{ .path = "attrs/", .kind = .directory, .pax = pax });
        const small: Options = .{ .owners = false, .max_held = 1 << 20 };
        const got = applyWithin(2 << 20, root, try dirs.finish(), small);
        if (i == 0) try testing.expectError(error.DirectoriesTooLarge, got) else try got;
    }
    for (digits) |c| try removeAt(testing.io, root, &[_:0]u8{c});
}

test "native oci layer: a tree of any depth is removed on a small stack" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, a.allocator());
    defer _ = linux.close(root);

    // `top/d/d/...`, with a file at each level, and a name in `top` that a directory lifted out
    // of the depths would take.
    try tmp.dir.createDirPath(testing.io, "top/" ++ lifted_prefix ++ "0/full");
    var at = try tmp.dir.openDir(testing.io, "top", .{});
    for (0..1000) |_| {
        try at.createDir(testing.io, "d", .default_dir);
        try at.writeFile(testing.io, .{ .sub_path = "f", .data = "" });
        const next = try at.openDir(testing.io, "d", .{});
        at.close(testing.io);
        at = next;
    }
    at.close(testing.io);
    const S = struct {
        fn run(fd: linux.fd_t, out: *anyerror!void) void {
            out.* = removeAt(testing.io, fd, "top");
        }
    };
    var got: anyerror!void = error.TestUnexpectedResult;
    const th = try std.Thread.spawn(.{ .stack_size = 2 << 20 }, S.run, .{ root, &got });
    th.join();
    try got;
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "top", .{}));
}

test "native oci layer: a directory without any permission is removed, at the top and deep down" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try openRoot(testing.io, &tmp, arena);
    defer _ = linux.close(root);
    for ([_]usize{ 0, Removal.max_depth - 1, Removal.max_depth }) |depth| {
        const path = try arena.allocSentinel(u8, 3 + 2 * depth, 0);
        @memset(path, 'd');
        for (0..depth) |i| path[3 + 2 * i] = '/';
        try tmp.dir.createDirPath(testing.io, path);
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = try std.fmt.allocPrint(arena, "{s}/f", .{path}),
            .data = "",
        });
        try testing.expectEqual(.SUCCESS, linux.errno(linux.fchmodat(tmp.dir.handle, path, 0)));
        try removeAt(testing.io, root, "ddd");
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, "ddd", .{}));
    }
}
