//! A blob on its way into the store, read while it is still arriving: the task that downloads it
//! says how much of the file there is (`add`) and how it ended (`finish`), and the unpacking side
//! reads up to there and waits for more (`Tail`). So a layer unpacks while it downloads, which for
//! an image of one large layer is most of a pull (docs/native-backend.md, "P3: the OCI image pull").
//!
//! A blob nobody reads again (`image.Request.keep_blobs`) is never a file: it passes through a
//! queue, and its download waits while the unpacking is behind. On a slow disk the blob's write
//! competes with the files'.
//!
//! What is read here has not been checked yet: the digest of a blob is known at its last byte. The
//! reader ends well only when the download did, digest included, and what was unpacked is given
//! its name only after that (`Unpack.make`).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const Landing = @This();

mutex: std.Io.Mutex = .init,
moved: std.Io.Condition = .init,
/// The file, from when it is there to read: open until `close`.
file: ?std.Io.File = null,
bytes: u64 = 0,
/// In place of a file, for a blob that only passes: its storage is `memory`.
passing: ?std.Io.Queue(u8) = null,
memory: []u8 = &.{},
end: enum { coming, whole, failed } = .coming,

/// The file is open, with `bytes` of it written already.
pub fn begin(l: *Landing, io: std.Io, file: std.Io.File, bytes: u64) void {
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    l.file = file;
    l.bytes = bytes;
    l.moved.broadcast(io);
}

/// How far a passing blob's download runs ahead of its unpacking.
const ahead_bytes = 8 << 20;
/// A test's, so that a small layer is more than fits.
pub var test_ahead_bytes: ?usize = null;

/// The blob passes through memory, freed by `close`.
pub fn beginPassing(l: *Landing, io: std.Io, gpa: std.mem.Allocator) !void {
    const memory = try gpa.alloc(u8, if (builtin.is_test) test_ahead_bytes orelse ahead_bytes else ahead_bytes);
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    l.memory = memory;
    l.passing = .init(memory);
    l.moved.broadcast(io);
}

/// A passing blob's next bytes, once there is room for them.
pub fn pass(l: *Landing, io: std.Io, bytes: []const u8) !void {
    try l.passing.?.putAll(io, bytes);
}

/// `n` more bytes are written.
pub fn add(l: *Landing, io: std.Io, n: u64) void {
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    l.bytes += n;
    l.moved.broadcast(io);
}

/// Nothing more comes: `whole` when the blob is all there and hashes to its digest. The first end
/// stands.
pub fn finish(l: *Landing, io: std.Io, whole: bool) void {
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    if (l.end == .coming) l.end = if (whole) .whole else .failed;
    if (l.passing) |*q| q.close(io);
    l.moved.broadcast(io);
}

/// Neither side uses the file, or the memory, any more.
pub fn close(l: *Landing, io: std.Io, gpa: std.mem.Allocator) void {
    gpa.free(l.memory);
    l.memory = &.{};
    l.passing = null;
    if (l.file) |f| f.close(io);
    l.file = null;
}

fn cameWhole(l: *Landing, io: std.Io) bool {
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    return l.end == .whole;
}

/// Reads the blob from its start to its end, waiting where the download has not come yet.
pub const Tail = struct {
    landing: *Landing,
    io: std.Io,
    at: u64 = 0,
    /// The wait was cancelled: a reader's error cannot say so.
    canceled: bool = false,
    interface: std.Io.Reader,

    pub fn init(l: *Landing, io: std.Io, buffer: []u8) Tail {
        return .{ .landing = l, .io = io, .interface = .{
            .vtable = &.{ .stream = stream },
            .buffer = buffer,
            .seek = 0,
            .end = 0,
        } };
    }

    /// The rest of the blob taken and left: a passing one's download waits for its reader, and so
    /// would whoever waits for the download.
    pub fn drain(t: *Tail) void {
        while (true) {
            t.interface.tossBuffered();
            t.interface.fillMore() catch return;
        }
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const t: *Tail = @fieldParentPtr("interface", r);
        const ready = t.wait() catch {
            t.canceled = true;
            return error.ReadFailed;
        } orelse return error.ReadFailed;
        if (ready == .passing) return t.take(ready.passing, w, limit);
        const got = ready.landed;
        if (got.bytes == t.at) return error.EndOfStream;
        const at = std.math.cast(i64, t.at) orelse return error.ReadFailed;
        const dest = limit.min(.limited64(got.bytes - t.at)).slice(try w.writableSliceGreedy(1));
        while (true) {
            const rc = linux.pread(got.file.handle, dest.ptr, dest.len, at);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    // The bytes were written before they were told of: none there is a file cut short.
                    if (rc == 0) return error.ReadFailed;
                    t.at += rc;
                    w.advance(rc);
                    return rc;
                },
                .INTR => continue,
                else => return error.ReadFailed,
            }
        }
    }

    /// What has come of a passing blob, which ends well only when its download did.
    fn take(t: *Tail, q: *std.Io.Queue(u8), w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const n = q.get(t.io, limit.slice(try w.writableSliceGreedy(1)), 1) catch |e| switch (e) {
            error.Closed => return if (t.landing.cameWhole(t.io)) error.EndOfStream else error.ReadFailed,
            error.Canceled => {
                t.canceled = true;
                return error.ReadFailed;
            },
        };
        w.advance(n);
        return n;
    }

    const Ready = union(enum) { landed: struct { file: std.Io.File, bytes: u64 }, passing: *std.Io.Queue(u8) };

    /// Once there is something past `at`, or the blob is whole; null when its download failed.
    fn wait(t: *Tail) std.Io.Cancelable!?Ready {
        const l = t.landing;
        try l.mutex.lock(t.io);
        defer l.mutex.unlock(t.io);
        while (true) {
            if (l.passing) |*q| return .{ .passing = q };
            if (l.end == .failed) return null;
            if (l.file) |f| if (l.bytes > t.at or l.end == .whole) return .{ .landed = .{ .file = f, .bytes = l.bytes } };
            if (l.end == .whole) return null;
            try l.moved.wait(t.io, &l.mutex);
        }
    }
};
