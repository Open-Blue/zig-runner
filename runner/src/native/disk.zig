//! The native store's filesystem as the runner's own writes see it
//! (docs/decisions/0035-eviction-obeys-the-disk.md). What an image pull fetches, what an image's
//! layers unpack and what a cache save writes are counted (`grew`), and every `check_every` bytes
//! of them the disk's floor is looked at (`evict.watch` says how): a job's end is not the only time
//! the store can make room, so one job cannot fill the disk between two ends. A write that fails
//! for want of room says so (`noRoom`), naming the filesystem and how full it is, rather than a
//! bare `WriteFailed`.
//!
//! A leaf: the registry's client, the layer unpacker and the cache server import it, and know
//! nothing of eviction.

const std = @import("std");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;

/// How many bytes written between two looks at the floor: a `statfs`, and an eviction pass only
/// when the disk is short.
pub const check_every: u64 = 64 * 1024 * 1024;

/// Bytes counted since the process began.
var written: std.atomic.Value(u64) = .init(0);
/// What a look at the floor runs (`evict.watch`); null when no store is watched.
var hook: std.atomic.Value(?*const fn () void) = .init(null);

/// `n` more bytes written into the store: every `check_every` of them, the floor looked at, in the
/// caller's thread.
pub fn grew(n: u64) void {
    if (n == 0) return;
    const before = written.fetchAdd(n, .monotonic);
    if (before / check_every == (before +% n) / check_every) return;
    const f = hook.load(.acquire) orelse return;
    f();
}

/// What `grew` runs every `check_every` bytes; null for nothing.
pub fn onGrowth(f: ?*const fn () void) void {
    hook.store(f, .release);
}

/// The filesystem at a path, in bytes.
pub const Space = struct {
    total: u64,
    /// Free to a process that is not root: what the floor is held against.
    available: u64,
    /// `f_type`: overlayfs is `overlayfs_magic`.
    fs_type: u64,

    /// How full it is, as `df` has it for a process that is not root: in percent, rounded up.
    fn fullPct(s: Space) u64 {
        if (s.total == 0) return 100;
        const used = s.total -| s.available;
        return (used *| 100 + s.total - 1) / s.total;
    }
};

pub const overlayfs_magic: u64 = 0x794c7630;

/// `struct statfs`, on the 64-bit machines the runner has.
const Statfs = extern struct {
    type: i64,
    bsize: i64,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    namelen: i64,
    frsize: i64,
    flags: i64,
    spare: [4]i64,
};

/// `path`'s filesystem, or null when it cannot be read.
pub fn space(arena: Allocator, path: []const u8) ?Space {
    const z = arena.dupeSentinel(u8, path, 0) catch return null;
    var st: Statfs = undefined;
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(z.ptr), @intFromPtr(&st))) != .SUCCESS)
        return null;
    const block = std.math.cast(u64, st.frsize) orelse return null;
    return .{
        .total = st.blocks *| block,
        .available = st.bavail *| block,
        .fs_type = std.math.cast(u64, st.type) orelse 0,
    };
}

/// Whether `e` is a write refused for room: the filesystem full, or the writer's quota.
pub fn isNoRoom(e: anyerror) bool {
    return e == error.NoSpaceLeft or e == error.DiskQuota;
}

/// The error a refused write's `errno` is, when it is one for room.
pub fn roomError(e: linux.E) ?anyerror {
    return switch (e) {
        .NOSPC => error.NoSpaceLeft,
        .DQUOT => error.DiskQuota,
        else => null,
    };
}

/// What to say of a write under `path` that `e` (`isNoRoom`) refused: the filesystem by its
/// device, type and mount point, how full it is and what is free.
pub fn noRoom(arena: Allocator, path: []const u8, e: anyerror) []const u8 {
    return noRoomOf(arena, path, e, space(arena, path)) catch "no space left on the store's filesystem";
}

/// `noRoom` with the filesystem's numbers given: a test's, or what `space` read.
fn noRoomOf(arena: Allocator, path: []const u8, e: anyerror, sp: ?Space) ![]const u8 {
    const what = if (e == error.DiskQuota) "the disk quota is used up" else "no space left";
    const fs: []const u8 = if (mountOf(arena, path)) |m|
        try std.fmt.allocPrint(arena, "{s} ({s}, mounted at {s})", .{ m.source, m.fstype, m.point })
    else
        "the filesystem";
    const s = sp orelse return std.fmt.allocPrint(arena, "{s} on {s} of {s} ({t})", .{ what, fs, path, e });
    return std.fmt.allocPrint(arena, "{s} on {s} of {s}: it is {d}% full, {d} MiB free of {d} MiB ({t})", .{
        what, fs, path, s.fullPct(), s.available >> 20, s.total >> 20, e,
    });
}

pub const Mount = struct { point: []const u8, fstype: []const u8, source: []const u8 };

/// The mount `path` is on, from `/proc/self/mountinfo`: the longest mount point that is `path` or
/// a directory above it. Null when it cannot be read. Read with plain calls, to its end (procfs
/// gives no size): it is a message's, after a write already failed.
pub fn mountOf(arena: Allocator, path: []const u8) ?Mount {
    const rc = linux.open("/proc/self/mountinfo", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    defer _ = linux.close(fd);
    var text: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (text.items.len < mountinfo_max) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        text.appendSlice(arena, buf[0..n]) catch return null;
    }
    return mountIn(arena, text.items, path);
}

const mountinfo_max = 4 << 20;

fn mountIn(arena: Allocator, mountinfo: []const u8, path: []const u8) ?Mount {
    var best: ?Mount = null;
    var lines = std.mem.tokenizeScalar(u8, mountinfo, '\n');
    while (lines.next()) |line| {
        // `<id> <parent> <major:minor> <root> <point> <options> [<optional>...] - <type> <source> <super>`
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        var i: usize = 0;
        var point: []const u8 = "";
        while (fields.next()) |f| : (i += 1) {
            if (i == 4) point = f;
            if (std.mem.eql(u8, f, "-")) break;
        }
        const fstype = fields.next() orelse continue;
        const source = fields.next() orelse continue;
        const p = unescape(arena, point) orelse continue;
        if (!under(path, p)) continue;
        if (best) |b| if (b.point.len > p.len) continue;
        best = .{ .point = p, .fstype = fstype, .source = unescape(arena, source) orelse source };
    }
    return best;
}

/// Whether `path` is `dir` or below it.
fn under(path: []const u8, dir: []const u8) bool {
    if (std.mem.eql(u8, dir, "/")) return std.mem.startsWith(u8, path, "/");
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

/// A mountinfo field with its octal escapes (`\040` for a space) undone.
fn unescape(arena: Allocator, s: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, s, '\\') == null) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const code: ?u8 = if (s[i] == '\\' and i + 4 <= s.len) std.fmt.parseInt(u8, s[i + 1 .. i + 4], 8) catch null else null;
        if (code) |c| {
            out.append(arena, c) catch return null;
            i += 3;
        } else out.append(arena, s[i]) catch return null;
    }
    return out.items;
}

test "native disk: the mount a path is on, by the longest mount point above it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const info =
        \\22 1 8:1 / / rw,relatime shared:1 - ext4 /dev/sda1 rw
        \\30 22 0:26 / /store rw shared:2 - xfs /dev/sdb1 rw
        \\31 22 0:27 / /store2 rw - tmpfs tmpfs rw,size=65536k
        \\32 30 0:28 / /store/my\040disk rw master:3 - tmpfs tmp\040fs rw
    ;
    const m = mountIn(a.allocator(), info, "/store/native/oci").?;
    try std.testing.expectEqualStrings("/store", m.point);
    try std.testing.expectEqualStrings("xfs", m.fstype);
    try std.testing.expectEqualStrings("/dev/sdb1", m.source);
    // `/store2` is not below `/store`, and `/store` not below `/store2`.
    try std.testing.expectEqualStrings("tmpfs", mountIn(a.allocator(), info, "/store2/x").?.fstype);
    try std.testing.expectEqualStrings("/", mountIn(a.allocator(), info, "/home/x").?.point);
    const spaced = mountIn(a.allocator(), info, "/store/my disk/n").?;
    try std.testing.expectEqualStrings("/store/my disk", spaced.point);
    try std.testing.expectEqualStrings("tmp fs", spaced.source);
}

test "native disk: a write refused for room says the filesystem, how full and what is free" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const mib = 1 << 20;
    const sp: Space = .{ .total = 64 * mib, .available = mib, .fs_type = 0 };
    const why = try noRoomOf(a.allocator(), "/", error.NoSpaceLeft, sp);
    try std.testing.expect(std.mem.startsWith(u8, why, "no space left on "));
    try std.testing.expect(std.mem.indexOf(u8, why, "mounted at /") != null or std.mem.indexOf(u8, why, "the filesystem of /") != null);
    try std.testing.expect(std.mem.indexOf(u8, why, "it is 99% full, 1 MiB free of 64 MiB (NoSpaceLeft)") != null);
    const quota = try noRoomOf(a.allocator(), "/", error.DiskQuota, sp);
    try std.testing.expect(std.mem.startsWith(u8, quota, "the disk quota is used up on "));
    try std.testing.expectEqual(@as(u64, 100), (Space{ .total = 10, .available = 0, .fs_type = 0 }).fullPct());
}

test "native disk: growth runs the hook once every check_every bytes, however it comes" {
    const S = struct {
        var calls: u32 = 0;
        fn count() void {
            calls += 1;
        }
    };
    onGrowth(S.count);
    defer onGrowth(null);
    // From wherever the counter stands, two whole intervals in pieces cross exactly two boundaries.
    const start = written.load(.monotonic);
    grew(check_every - start % check_every);
    S.calls = 0;
    for (0..2 * check_every / (1 << 20)) |_| grew(1 << 20);
    try std.testing.expectEqual(@as(u32, 2), S.calls);
    grew(0);
    try std.testing.expectEqual(@as(u32, 2), S.calls);
}

/// Tests: the bytes counted so far.
pub fn testWritten() u64 {
    return written.load(.monotonic);
}
