//! A blob on its way into the store, read while it is still arriving: the task that downloads it
//! says how much of the file there is (`add`) and how it ended (`finish`), and the unpacking side
//! reads up to there and waits for more (`Tail`). So a layer unpacks while it downloads, which for
//! an image of one large layer is most of a pull (docs/native-backend.md, "P3: the OCI image pull").
//!
//! What is read here has not been checked yet: the digest of a blob is known at its last byte. The
//! reader ends well only when the download did, digest included, and what was unpacked is given
//! its name only after that (`Unpack.make`).

const std = @import("std");
const linux = std.os.linux;

const Landing = @This();

mutex: std.Io.Mutex = .init,
moved: std.Io.Condition = .init,
/// The file, from when it is there to read: open until `close`.
file: ?std.Io.File = null,
bytes: u64 = 0,
end: enum { coming, whole, failed } = .coming,

/// The file is open, with `bytes` of it written already.
pub fn begin(l: *Landing, io: std.Io, file: std.Io.File, bytes: u64) void {
    l.mutex.lockUncancelable(io);
    defer l.mutex.unlock(io);
    l.file = file;
    l.bytes = bytes;
    l.moved.broadcast(io);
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
    l.moved.broadcast(io);
}

/// Neither side uses the file any more.
pub fn close(l: *Landing, io: std.Io) void {
    if (l.file) |f| f.close(io);
    l.file = null;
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

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const t: *Tail = @fieldParentPtr("interface", r);
        const ready = t.wait() catch {
            t.canceled = true;
            return error.ReadFailed;
        } orelse return error.ReadFailed;
        if (ready.bytes == t.at) return error.EndOfStream;
        const at = std.math.cast(i64, t.at) orelse return error.ReadFailed;
        const dest = limit.min(.limited64(ready.bytes - t.at)).slice(try w.writableSliceGreedy(1));
        while (true) {
            const rc = linux.pread(ready.file.handle, dest.ptr, dest.len, at);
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

    /// Once there is something past `at`, or the blob is whole; null when its download failed.
    fn wait(t: *Tail) std.Io.Cancelable!?struct { file: std.Io.File, bytes: u64 } {
        const l = t.landing;
        try l.mutex.lock(t.io);
        defer l.mutex.unlock(t.io);
        while (true) {
            if (l.end == .failed) return null;
            if (l.file) |f| if (l.bytes > t.at or l.end == .whole) return .{ .file = f, .bytes = l.bytes };
            if (l.end == .whole) return null;
            try l.moved.wait(t.io, &l.mutex);
        }
    }
};
