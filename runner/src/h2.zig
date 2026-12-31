//! HTTP/2 (RFC 9113) without TLS, and gRPC over it: what BuildKit's API speaks
//! (docs/decisions/0023-buildkit-stand-in.md). The Docker API hands a connection here once it has
//! said `101 Switching Protocols` (`Upgrade: h2c`): on `/grpc` this end is the server, on
//! `/session` it is the client, as BuildKit then calls the docker CLI for its files.
//!
//! A `Conn` is one connection, either end. One thread reads it (`Conn.run`): it takes each frame
//! in, keeps the streams' state, answers SETTINGS and PING, and wakes whoever waits on a stream.
//! Any thread may write: a frame is written whole under a lock, and a header block with its
//! CONTINUATIONs together. A stream's user (a server's handler, a client's call) waits on its
//! stream for headers, data and its end.
//!
//! What it holds to:
//!
//! - **Bounded memory.** A frame is at most `max_frame` (this end never raises
//!   SETTINGS_MAX_FRAME_SIZE), a header block at most `max_header_block`, a stream's unread data at
//!   most its window (`stream_window`), which is given back only as its user reads; the
//!   connection's window is `conn_window`. A peer that sends past a window breaks the connection.
//!   Streams the peer opens are capped at `max_streams` at a time and `max_opened` in all.
//! - **Never a hang.** A waiter wakes when the connection ends (the peer goes, its framing breaks,
//!   or `close`), and every wait has a deadline (`Limits`). A write waits for the peer's window
//!   only while the connection lives.
//! - **HPACK** (`hpack.zig`): what arrives is decoded with its dynamic table; what this end sends
//!   is literals without indexing, which needs no state.
//!
//! gRPC (its PROTOCOL-HTTP2 document) is a stream whose request has `content-type:
//! application/grpc`, whose messages are each a byte (compressed or not) and a 32-bit length, and
//! whose end is trailers with `grpc-status` and `grpc-message`. `Call` is a client's, `Reply` a
//! server's; neither compresses, and a compressed message is refused.

const std = @import("std");
const linux = std.os.linux;
const hpack = @import("hpack.zig");

const Allocator = std.mem.Allocator;

const preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n";

pub const Kind = enum(u8) {
    data = 0,
    headers = 1,
    priority = 2,
    rst_stream = 3,
    settings = 4,
    push_promise = 5,
    ping = 6,
    goaway = 7,
    window_update = 8,
    continuation = 9,
    _,
};

pub const flag = struct {
    const end_stream: u8 = 0x1;
    pub const ack: u8 = 0x1;
    const end_headers: u8 = 0x4;
    pub const padded: u8 = 0x8;
    pub const priority: u8 = 0x20;
};

/// RFC 9113 §7.
const Code = enum(u32) {
    no_error = 0,
    protocol = 1,
    internal = 2,
    flow_control = 3,
    stream_closed = 5,
    frame_size = 6,
    refused_stream = 7,
    cancel = 8,
    compression = 9,
    enhance_your_calm = 11,
    _,
};

/// The largest frame either end sends or takes: SETTINGS_MAX_FRAME_SIZE's initial value, which
/// this end never raises.
pub const max_frame = 16 * 1024;
/// The largest header block (a HEADERS frame and its CONTINUATIONs) taken: a call's headers are a
/// few hundred bytes.
const max_header_block = 64 * 1024;
/// What a peer may send on one stream before this end has read it (SETTINGS_INITIAL_WINDOW_SIZE).
const stream_window = 1 << 20;
/// What a peer may send on the whole connection before this end has read it.
const conn_window = 16 << 20;
/// Streams a peer may have open at once (SETTINGS_MAX_CONCURRENT_STREAMS), and open in all.
pub const max_streams = 100;
const max_opened = 100_000;
/// A header list's most fields, and a field's most bytes, when it is kept.
const max_fields = 64;

pub const Head = struct {
    len: u24,
    kind: Kind,
    flags: u8,
    stream: u31,

    pub fn parse(b: *const [9]u8) Head {
        return .{
            .len = std.mem.readInt(u24, b[0..3], .big),
            .kind = @fromBackingInt(b[3]),
            .flags = b[4],
            // The top bit is reserved, and ignored (RFC 9113 §4.1).
            .stream = @truncate(std.mem.readInt(u32, b[5..9], .big)),
        };
    }

    pub fn write(h: Head, out: *[9]u8) void {
        std.mem.writeInt(u24, out[0..3], h.len, .big);
        out[3] = @backingInt(h.kind);
        out[4] = h.flags;
        std.mem.writeInt(u32, out[5..9], h.stream, .big);
    }
};

const FrameError = error{BadFrame};

/// A HEADERS frame's block fragment: its padding and priority taken off.
fn headerFragment(h: Head, payload: []const u8) FrameError![]const u8 {
    var p = try unpadded(h, payload);
    if (h.flags & flag.priority != 0) {
        if (p.len < 5) return error.BadFrame;
        p = p[5..];
    }
    return p;
}

/// A DATA or HEADERS frame's payload without its padding.
fn unpadded(h: Head, payload: []const u8) FrameError![]const u8 {
    if (h.flags & flag.padded == 0) return payload;
    if (payload.len < 1 or payload[0] >= payload.len) return error.BadFrame;
    return payload[1 .. payload.len - payload[0]];
}

pub const Setting = struct { id: u16, value: u32 };

/// The settings of a SETTINGS frame, each checked as RFC 9113 §6.5.2 says.
fn settingsOf(payload: []const u8, out: *[16]Setting) FrameError![]const Setting {
    if (payload.len % 6 != 0) return error.BadFrame;
    var n: usize = 0;
    var i: usize = 0;
    while (i < payload.len) : (i += 6) {
        const s: Setting = .{
            .id = std.mem.readInt(u16, payload[i..][0..2], .big),
            .value = std.mem.readInt(u32, payload[i + 2 ..][0..4], .big),
        };
        switch (s.id) {
            2 => if (s.value > 1) return error.BadFrame, // ENABLE_PUSH
            4 => if (s.value > 0x7fff_ffff) return error.BadFrame, // INITIAL_WINDOW_SIZE
            5 => if (s.value < 16384 or s.value > 0xff_ffff) return error.BadFrame, // MAX_FRAME_SIZE
            else => {},
        }
        // Only the last of each id counts: more than 16 settings keep the first 16 ids' last.
        if (n < out.len) {
            out[n] = s;
            n += 1;
        }
    }
    return out[0..n];
}

/// A WINDOW_UPDATE's increment: 1 to 2^31-1.
fn windowIncrement(payload: []const u8) FrameError!u31 {
    if (payload.len != 4) return error.BadFrame;
    // The top bit is reserved, and ignored (§6.9).
    const v: u31 = @truncate(std.mem.readInt(u32, payload[0..4], .big));
    if (v == 0) return error.BadFrame;
    return v;
}

/// Checks what a frame of `h` must be before its payload is read: its length, and the stream it
/// may be on (RFC 9113 §6).
pub fn checkHead(h: Head) FrameError!void {
    if (h.len > max_frame) return error.BadFrame;
    switch (h.kind) {
        .data, .headers, .continuation, .rst_stream, .priority => if (h.stream == 0) return error.BadFrame,
        .settings, .ping, .goaway => if (h.stream != 0) return error.BadFrame,
        .push_promise => return error.BadFrame, // ENABLE_PUSH is 0 at both ends here
        .window_update => {},
        _ => {},
    }
    switch (h.kind) {
        .rst_stream, .window_update => if (h.len != 4) return error.BadFrame,
        .priority => if (h.len != 5) return error.BadFrame,
        .ping => if (h.len != 8) return error.BadFrame,
        .settings => if (h.flags & flag.ack != 0 and h.len != 0) return error.BadFrame,
        .goaway => if (h.len < 8) return error.BadFrame,
        else => {},
    }
}

/// A header block, encoded: each field a literal without indexing and with a new name, as this end
/// writes every block. Names must be lowercase (RFC 9113 §8.2.1).
fn encodeBlock(a: Allocator, fields: []const Header) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (fields) |f| try hpack.encodeLiteral(a, &out, f.name, f.value);
    return out.toOwnedSlice(a);
}

pub const Header = struct { name: []const u8, value: []const u8 };

/// The value of the first field named `name` (lowercase), or null.
pub fn field(list: []const Header, name: []const u8) ?[]const u8 {
    for (list) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
    return null;
}

/// Where a connection's bytes go. `Fd` is a socket's; the tests and fuzz targets take them in
/// memory. An interface an implementation embeds as a field and recovers itself from with
/// `@fieldParentPtr`.
pub const Sink = struct {
    writeFn: *const fn (sink: *Sink, bytes: []const []const u8) error{Gone}!void,

    pub fn write(sink: *Sink, bytes: []const []const u8) error{Gone}!void {
        return sink.writeFn(sink, bytes);
    }
};

/// A socket, written with a deadline for each write and given up on when `wake_fd` (the server's
/// stop) is readable.
pub const Fd = struct {
    fd: linux.fd_t,
    wake_fd: linux.fd_t = -1,
    write_ms: u32 = 10_000,
    iface: Sink = .{ .writeFn = writeAll },

    /// `f`'s sink, which points into `f`: `f` is not to move while it is in use.
    pub fn sink(f: *Fd) *Sink {
        return &f.iface;
    }

    fn writeAll(sink_: *Sink, parts: []const []const u8) error{Gone}!void {
        const f: *Fd = @fieldParentPtr("iface", sink_);
        const deadline = nowMs() + f.write_ms;
        for (parts) |bytes| {
            var off: usize = 0;
            while (off < bytes.len) {
                const rc = linux.sendto(f.fd, bytes[off..].ptr, bytes.len - off, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT, null, 0);
                switch (linux.errno(rc)) {
                    .SUCCESS => off += rc,
                    .INTR => {},
                    .AGAIN => if (!f.wait(linux.POLL.OUT, deadline)) return error.Gone,
                    else => return error.Gone,
                }
            }
        }
    }

    /// Whether `fd` became ready for `events` before `deadline` and the stop.
    pub fn wait(f: *const Fd, events: i16, deadline: u64) bool {
        while (true) {
            const now = nowMs();
            if (now >= deadline) return false;
            var fds = [_]linux.pollfd{
                .{ .fd = f.fd, .events = events, .revents = 0 },
                .{ .fd = f.wake_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const rc = linux.poll(&fds, fds.len, std.math.lossyCast(i32, deadline - now));
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return false,
            }
            if (fds[1].revents != 0) return false;
            if (fds[0].revents & (events | linux.POLL.HUP | linux.POLL.ERR) != 0) return true;
        }
    }
};

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / 1_000_000;
}

pub const Limits = struct {
    /// The longest a stream's user waits for the peer: for headers, data, or window to write in.
    /// A build's call to the docker CLI (its files) gets an answer at once or never.
    wait_ms: u32 = 60_000,
    /// The longest a frame may take to arrive once its first byte has.
    frame_ms: u32 = 10_000,
};

const Role = enum { server, client };

pub const Error = error{
    /// The connection has ended: the peer went, broke its framing, or `close` was called.
    Closed,
    /// The peer reset the stream.
    Reset,
    /// The peer did not answer in `Limits.wait_ms`.
    Timeout,
    /// The task waiting was canceled (std.Io's cancel, which is delivered once: here).
    Canceled,
} || Allocator.Error;

pub const Conn = struct {
    gpa: Allocator,
    io: std.Io,
    role: Role,
    sink: *Sink,
    limits: Limits = .{},
    /// Server: called on the reading thread for each stream the peer opens, once its headers are
    /// in; it must hand the stream to a thread of its own (and `release` it there) or release it.
    on_stream: ?*OnStream = null,

    /// The state below; `cond` is broadcast on every change to it.
    mu: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Frames are written whole, a header block with its CONTINUATIONs, and a client's new
    /// streams in the order of their ids.
    wmu: std.Io.Mutex = .init,
    streams: std.AutoArrayHashMapUnmanaged(u31, *Stream) = .empty,
    /// A client's next stream id.
    next_id: u31 = 1,
    /// The highest stream id the peer has opened.
    last_peer: u31 = 0,
    /// Streams the peer opened in all.
    opened: u32 = 0,
    /// The peer's SETTINGS_INITIAL_WINDOW_SIZE and SETTINGS_MAX_FRAME_SIZE.
    peer_window: i64 = 65_535,
    peer_frame: u32 = 16_384,
    /// What this end may still send on the connection, and what the peer may.
    send_window: i64 = 65_535,
    recv_window: i64 = 65_535,
    /// Read but not given back to the peer's connection window yet.
    recv_pending: usize = 0,
    closed: bool = false,
    /// Users of the connection outside the reading thread (`acquire`): the connection is freed
    /// only once there are none.
    users: u32 = 0,

    /// Reading thread only.
    dec: hpack.Decoder,
    block: std.ArrayList(u8) = .empty,
    /// The stream whose header block CONTINUATIONs are finishing, and its HEADERS' flags.
    continuing: ?u31 = null,
    block_flags: u8 = 0,

    /// An interface an implementation embeds as a field and recovers itself from with
    /// `@fieldParentPtr`.
    pub const OnStream = struct {
        onFn: *const fn (on: *OnStream, s: *Stream) void,
    };

    pub fn init(gpa: Allocator, io: std.Io, role: Role, sink: *Sink) Conn {
        return .{ .gpa = gpa, .io = io, .role = role, .sink = sink, .dec = .{ .gpa = gpa } };
    }

    /// Frees the connection's state. Its reading thread has returned and no user is left
    /// (`waitUnused`).
    pub fn deinit(c: *Conn) void {
        for (c.streams.values()) |s| s.free();
        c.streams.deinit(c.gpa);
        c.dec.deinit();
        c.block.deinit(c.gpa);
    }

    /// This end's preface (a client's magic first), its SETTINGS and its connection window.
    pub fn start(c: *Conn) error{Gone}!void {
        var buf: [preface.len + 9 + 4 * 6 + 9 + 4]u8 = undefined;
        var n: usize = 0;
        if (c.role == .client) {
            @memcpy(buf[0..preface.len], preface);
            n = preface.len;
        }
        const settings = [_]Setting{
            .{ .id = 2, .value = 0 }, // ENABLE_PUSH
            .{ .id = 3, .value = max_streams }, // MAX_CONCURRENT_STREAMS
            .{ .id = 4, .value = stream_window }, // INITIAL_WINDOW_SIZE
            .{ .id = 6, .value = max_header_block }, // MAX_HEADER_LIST_SIZE
        };
        (Head{ .len = settings.len * 6, .kind = .settings, .flags = 0, .stream = 0 }).write(buf[n..][0..9]);
        n += 9;
        for (settings) |s| {
            std.mem.writeInt(u16, buf[n..][0..2], s.id, .big);
            std.mem.writeInt(u32, buf[n + 2 ..][0..4], s.value, .big);
            n += 6;
        }
        (Head{ .len = 4, .kind = .window_update, .flags = 0, .stream = 0 }).write(buf[n..][0..9]);
        std.mem.writeInt(u32, buf[n + 9 ..][0..4], conn_window - 65_535, .big);
        n += 13;
        c.mu.lockUncancelable(c.io);
        c.recv_window = conn_window;
        c.mu.unlock(c.io);
        c.wmu.lockUncancelable(c.io);
        defer c.wmu.unlock(c.io);
        try c.sink.write(&.{buf[0..n]});
    }

    /// Reads `fd` until the peer goes, breaks its framing, or `fd.wake_fd` is readable; `initial`
    /// is what was read past the HTTP/1.1 head. A server first takes the client's magic. Then the
    /// connection is closed: every waiter wakes with `error.Closed`.
    pub fn run(c: *Conn, fd: *const Fd, initial: []const u8) void {
        defer c.close();
        const buf = c.gpa.alloc(u8, 4 * max_frame) catch return;
        defer c.gpa.free(buf);
        if (initial.len > buf.len) return;
        @memcpy(buf[0..initial.len], initial);
        var have: usize = initial.len;
        var magic = c.role == .server;
        // Each frame (and the magic) must be whole within `frame_ms` of its first byte.
        var deadline: ?u64 = null;
        while (true) {
            var used: usize = 0;
            while (true) {
                const rest = buf[used..have];
                if (magic) {
                    if (rest.len < preface.len) {
                        if (!std.mem.eql(u8, rest, preface[0..rest.len])) return c.fail(.protocol);
                        break;
                    }
                    if (!std.mem.eql(u8, rest[0..preface.len], preface)) return c.fail(.protocol);
                    used += preface.len;
                    magic = false;
                    continue;
                }
                if (rest.len < 9) break;
                const h = Head.parse(rest[0..9]);
                checkHead(h) catch return c.fail(.frame_size);
                if (rest.len < 9 + h.len) break;
                c.onFrame(h, rest[9..][0..h.len]) catch |e| return c.fail(switch (e) {
                    error.FlowControl => .flow_control,
                    error.Compression => .compression,
                    error.OutOfMemory => .internal,
                    error.Gone => return,
                    else => .protocol,
                });
                used += 9 + h.len;
            }
            std.mem.copyForwards(u8, buf[0 .. have - used], buf[used..have]);
            have -= used;
            if (have == 0) deadline = null else if (deadline == null) deadline = nowMs() + c.limits.frame_ms;
            if (!fd.wait(linux.POLL.IN, deadline orelse std.math.maxInt(u64))) return;
            const rc = linux.recvfrom(fd.fd, buf[have..].ptr, buf.len - have, linux.MSG.DONTWAIT, null, null);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return,
            }
            if (rc == 0) return;
            have += rc;
        }
    }

    /// Ends the connection: a GOAWAY with `code` (best effort), then `close`.
    fn fail(c: *Conn, code: Code) void {
        var buf: [17]u8 = undefined;
        (Head{ .len = 8, .kind = .goaway, .flags = 0, .stream = 0 }).write(buf[0..9]);
        std.mem.writeInt(u32, buf[9..13], c.last_peer, .big);
        std.mem.writeInt(u32, buf[13..17], @backingInt(code), .big);
        // A peer that is gone is told nothing.
        c.writeRaw(&.{&buf}) catch |e| switch (e) {
            error.Gone => {},
        };
    }

    /// Marks the connection ended and wakes every waiter. What a stream's user does next fails
    /// with `error.Closed`.
    pub fn close(c: *Conn) void {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        c.closed = true;
        c.cond.broadcast(c.io);
    }

    pub fn isClosed(c: *Conn) bool {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        return c.closed;
    }

    /// A user of the connection beyond its reading thread, until `releaseUser`.
    pub fn acquireUser(c: *Conn) void {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        c.users += 1;
    }

    pub fn releaseUser(c: *Conn) void {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        c.users -= 1;
        c.cond.broadcast(c.io);
    }

    /// Waits for every user to be done: after `close`, each wakes and goes.
    pub fn waitUnused(c: *Conn) void {
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        while (c.users > 0) c.cond.waitUncancelable(c.io, &c.mu);
    }

    const FrameFailure = error{ BadFrame, FlowControl, Compression, Gone } || Allocator.Error;

    /// One frame of the peer's (its head checked by `checkHead`), on the reading thread.
    pub fn onFrame(c: *Conn, h: Head, payload: []const u8) FrameFailure!void {
        // Nothing but the rest of a header block may come between its HEADERS and END_HEADERS.
        if (c.continuing) |id| {
            if (h.kind != .continuation or h.stream != id) return error.BadFrame;
        } else if (h.kind == .continuation) return error.BadFrame;
        switch (h.kind) {
            .settings => if (h.flags & flag.ack == 0) {
                var all: [16]Setting = undefined;
                const got = try settingsOf(payload, &all);
                {
                    c.mu.lockUncancelable(c.io);
                    defer c.mu.unlock(c.io);
                    for (got) |s| switch (s.id) {
                        4 => {
                            // Every open stream's window moves by the difference (§6.9.2).
                            const delta = @as(i64, s.value) - c.peer_window;
                            for (c.streams.values()) |st| {
                                st.send_window += delta;
                                if (st.send_window > 0x7fff_ffff) return error.FlowControl;
                            }
                            c.peer_window = s.value;
                        },
                        5 => c.peer_frame = @min(s.value, max_frame),
                        else => {},
                    };
                    c.cond.broadcast(c.io);
                }
                try c.control(.settings, flag.ack, 0, "");
            },
            // `checkHead` saw that a PING is 8 bytes.
            .ping => if (h.flags & flag.ack == 0) try c.control(.ping, flag.ack, 0, payload[0..8]),
            .goaway => {
                // No new streams; those it will not process end now, the rest finish.
                const last = std.mem.readInt(u32, payload[0..4], .big) & 0x7fff_ffff;
                c.mu.lockUncancelable(c.io);
                defer c.mu.unlock(c.io);
                for (c.streams.values()) |st| if (st.id > last and c.ownsId(st.id)) {
                    st.reset = @backingInt(Code.refused_stream);
                };
                c.next_id = std.math.maxInt(u31);
                c.cond.broadcast(c.io);
            },
            .window_update => {
                const inc = try windowIncrement(payload);
                c.mu.lockUncancelable(c.io);
                defer c.mu.unlock(c.io);
                if (h.stream == 0) {
                    c.send_window += inc;
                    if (c.send_window > 0x7fff_ffff) return error.FlowControl;
                } else if (c.streams.get(h.stream)) |st| {
                    st.send_window += inc;
                    if (st.send_window > 0x7fff_ffff) {
                        st.reset = @backingInt(Code.flow_control);
                        st.remote_ended = true;
                    }
                }
                c.cond.broadcast(c.io);
            },
            .rst_stream => {
                c.mu.lockUncancelable(c.io);
                defer c.mu.unlock(c.io);
                if (c.streams.get(h.stream)) |st| {
                    st.reset = std.mem.readInt(u32, payload[0..4], .big);
                    st.remote_ended = true;
                    c.forget(st);
                }
                c.cond.broadcast(c.io);
            },
            .data => try c.onData(h, payload),
            .headers, .continuation => {
                var frag = payload;
                if (h.kind == .headers) {
                    frag = try headerFragment(h, payload);
                    c.block.clearRetainingCapacity();
                    c.block_flags = h.flags;
                }
                if (frag.len > max_header_block - c.block.items.len) return error.BadFrame;
                try c.block.appendSlice(c.gpa, frag);
                if (h.flags & flag.end_headers == 0) {
                    c.continuing = h.stream;
                    return;
                }
                c.continuing = null;
                try c.onBlock(h.stream, c.block_flags & flag.end_stream != 0);
            },
            .priority, .push_promise => {},
            _ => {}, // unknown frames are ignored (§4.1)
        }
    }

    fn ownsId(c: *const Conn, id: u31) bool {
        return (id % 2 == 1) == (c.role == .client);
    }

    fn onData(c: *Conn, h: Head, payload: []const u8) FrameFailure!void {
        const body = try unpadded(h, payload);
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        if (h.len > c.recv_window) return error.FlowControl;
        c.recv_window -= h.len;
        // Padding is given back at once.
        c.recv_pending += payload.len - body.len;
        const st = c.streams.get(h.stream) orelse {
            // A stream that has ended here (its user released it): dropped, and its bytes given
            // back. One the peer never opened breaks the connection.
            if (!c.known(h.stream)) return error.BadFrame;
            c.recv_pending += body.len;
            return c.giveBack(null);
        };
        if (st.remote_ended) return error.BadFrame;
        if (h.len > st.recv_window) return error.FlowControl;
        st.recv_window -= h.len;
        if (st.released) {
            c.recv_pending += body.len;
        } else {
            try st.inbox.appendSlice(c.gpa, body);
        }
        if (h.flags & flag.end_stream != 0) {
            st.remote_ended = true;
            c.forgetIfDone(st);
        }
        c.cond.broadcast(c.io);
        try c.giveBack(null);
    }

    /// Whether `id` names a stream that was opened on this connection, by either end.
    fn known(c: *const Conn, id: u31) bool {
        return if (c.ownsId(id)) id < c.next_id else id <= c.last_peer;
    }

    fn onBlock(c: *Conn, id: u31, end: bool) FrameFailure!void {
        const Fields = struct {
            a: Allocator,
            list: std.ArrayList(Header) = .empty,
            failed: bool = false,
            fn on(f: *@This(), name: []const u8, value: []const u8) void {
                if (f.failed or f.list.items.len == max_fields) return;
                const n = f.a.dupe(u8, name) catch return {
                    f.failed = true;
                };
                const v = f.a.dupe(u8, value) catch return {
                    f.failed = true;
                };
                f.list.append(f.a, .{ .name = n, .value = v }) catch {
                    f.failed = true;
                };
            }
        };
        // Decoded whatever the stream: the table must see every block (§4.3).
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        var fields: Fields = .{ .a = arena.allocator() };
        c.dec.decode(c.block.items, &fields, Fields.on) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.BadHpack => error.Compression,
        };
        if (fields.failed) return error.OutOfMemory;
        var new: ?*Stream = null;
        {
            c.mu.lockUncancelable(c.io);
            defer c.mu.unlock(c.io);
            if (c.streams.get(id)) |st| {
                if (st.remote_ended) return error.BadFrame;
                if (!st.released) {
                    const kept = try copyFields(c.gpa, fields.list.items);
                    if (st.headers == null) st.headers = kept else {
                        // Trailers end the stream.
                        if (!end) {
                            freeFields(c.gpa, kept);
                            return error.BadFrame;
                        }
                        st.trailers = kept;
                    }
                }
                if (end) {
                    st.remote_ended = true;
                    c.forgetIfDone(st);
                }
                c.cond.broadcast(c.io);
                return;
            }
            if (c.ownsId(id) or c.role == .client) {
                // A client takes no streams; a server's own ids are never the peer's to open.
                if (c.known(id)) return; // ended here, a late trailer
                return error.BadFrame;
            }
            if (id <= c.last_peer) return; // a stream that has ended here
            c.last_peer = id;
            c.opened += 1;
            if (c.streams.count() >= max_streams or c.opened > max_opened or c.on_stream == null) {
                c.mu.unlock(c.io);
                defer c.mu.lockUncancelable(c.io);
                return c.rst(id, .refused_stream);
            }
            const st = try c.newStream(id);
            st.headers = try copyFields(c.gpa, fields.list.items);
            st.remote_ended = end;
            // One for the reading thread's map, one for the handler.
            st.refs = 2;
            new = st;
        }
        if (new) |st| c.on_stream.?.onFn(c.on_stream.?, st);
    }

    fn newStream(c: *Conn, id: u31) Allocator.Error!*Stream {
        const st = try c.gpa.create(Stream);
        errdefer c.gpa.destroy(st);
        st.* = .{
            .conn = c,
            .id = id,
            .send_window = c.peer_window,
        };
        try c.streams.put(c.gpa, id, st);
        return st;
    }

    /// Off the map once both ends are done with it. Under `mu`.
    fn forgetIfDone(c: *Conn, st: *Stream) void {
        if (st.remote_ended and (st.local_ended or st.released)) c.forget(st);
    }

    fn forget(c: *Conn, st: *Stream) void {
        if (!st.mapped) return;
        st.mapped = false;
        _ = c.streams.swapRemove(st.id);
        st.unref();
    }

    /// The connection's window given back once enough has been read; and `st`'s. A
    /// WINDOW_UPDATE's increment is at most 2^31-1 (§6.9): what is past it waits for the next.
    fn giveBack(c: *Conn, st: ?*Stream) FrameFailure!void {
        var conn_inc: u31 = 0;
        if (c.recv_pending >= max_frame or (st == null and c.recv_pending > 0 and c.recv_window < conn_window / 2)) {
            conn_inc = @min(c.recv_pending, std.math.maxInt(u31));
            c.recv_window += conn_inc;
            c.recv_pending -= conn_inc;
        }
        var stream_inc: u31 = 0;
        var id: u31 = 0;
        if (st) |s| if (s.recv_pending >= max_frame or (s.inbox.items.len == s.taken and s.recv_pending > 0)) {
            stream_inc = @min(s.recv_pending, std.math.maxInt(u31));
            s.recv_window += stream_inc;
            s.recv_pending -= stream_inc;
            id = s.id;
        };
        if (conn_inc == 0 and stream_inc == 0) return;
        // Not under `mu`: a write may wait.
        c.mu.unlock(c.io);
        defer c.mu.lockUncancelable(c.io);
        var buf: [26]u8 = undefined;
        var n: usize = 0;
        if (conn_inc > 0) {
            (Head{ .len = 4, .kind = .window_update, .flags = 0, .stream = 0 }).write(buf[0..9]);
            std.mem.writeInt(u32, buf[9..13], conn_inc, .big);
            n = 13;
        }
        if (stream_inc > 0 and !c.closed) {
            (Head{ .len = 4, .kind = .window_update, .flags = 0, .stream = id }).write(buf[n..][0..9]);
            std.mem.writeInt(u32, buf[n + 9 ..][0..4], stream_inc, .big);
            n += 13;
        }
        try c.writeRaw(&.{buf[0..n]});
    }

    /// A frame of `payload`, a pointer to an array: a control frame's length is known when it is
    /// compiled.
    fn control(c: *Conn, kind: Kind, flags: u8, stream: u31, payload: anytype) error{Gone}!void {
        var head: [9]u8 = undefined;
        (Head{ .len = payload.len, .kind = kind, .flags = flags, .stream = stream }).write(&head);
        try c.writeRaw(&.{ &head, payload });
    }

    fn rst(c: *Conn, id: u31, code: Code) error{Gone}!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, @backingInt(code), .big);
        try c.control(.rst_stream, 0, id, &b);
    }

    fn writeRaw(c: *Conn, parts: []const []const u8) error{Gone}!void {
        c.wmu.lockUncancelable(c.io);
        defer c.wmu.unlock(c.io);
        try c.sink.write(parts);
    }

    /// A header block as HEADERS and CONTINUATIONs, together. Under `wmu`.
    fn writeBlock(c: *Conn, id: u31, block: []const u8, end: bool) error{Gone}!void {
        var off: usize = 0;
        var first = true;
        while (true) {
            // At most `max_frame`, which the type of `n` carries.
            const n = @min(block.len - off, max_frame);
            const last = off + n == block.len;
            var flags: u8 = if (last) flag.end_headers else 0;
            if (first and end) flags |= flag.end_stream;
            var head: [9]u8 = undefined;
            (Head{ .len = n, .kind = if (first) .headers else .continuation, .flags = flags, .stream = id }).write(&head);
            try c.sink.write(&.{ &head, block[off..][0..n] });
            off += n;
            first = false;
            if (last) return;
        }
    }

    /// A client's new stream, its request headers sent (and its end, with `end`).
    pub fn open(c: *Conn, fields: []const Header, end: bool) Error!*Stream {
        std.debug.assert(c.role == .client);
        const block = try encodeBlock(c.gpa, fields);
        defer c.gpa.free(block);
        c.wmu.lockUncancelable(c.io);
        defer c.wmu.unlock(c.io);
        const st = blk: {
            c.mu.lockUncancelable(c.io);
            defer c.mu.unlock(c.io);
            if (c.closed or c.next_id >= std.math.maxInt(u31) - 1) return error.Closed;
            const st = try c.newStream(c.next_id);
            c.next_id += 2;
            st.refs = 2;
            st.local_ended = end;
            break :blk st;
        };
        c.writeBlock(st.id, block, end) catch {
            c.close();
            st.release();
            return error.Closed;
        };
        return st;
    }
};

fn copyFields(gpa: Allocator, list: []const Header) Allocator.Error![]Header {
    const out = try gpa.alloc(Header, list.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |f| {
            gpa.free(f.name);
            gpa.free(f.value);
        }
        gpa.free(out);
    }
    for (list) |f| {
        const name = try gpa.dupe(u8, f.name);
        errdefer gpa.free(name);
        out[n] = .{ .name = name, .value = try gpa.dupe(u8, f.value) };
        n += 1;
    }
    return out;
}

fn freeFields(gpa: Allocator, list: []Header) void {
    for (list) |f| {
        gpa.free(f.name);
        gpa.free(f.value);
    }
    gpa.free(list);
}

pub const Stream = struct {
    conn: *Conn,
    id: u31,
    /// The peer's headers (a request's or a response's), and its trailers; owned.
    headers: ?[]Header = null,
    trailers: ?[]Header = null,
    /// What the peer sent and the user has not read past `taken`.
    inbox: std.ArrayList(u8) = .empty,
    taken: usize = 0,
    recv_window: i64 = stream_window,
    recv_pending: usize = 0,
    send_window: i64,
    remote_ended: bool = false,
    local_ended: bool = false,
    /// The peer's RST_STREAM code (or this end's, on a window it broke).
    reset: ?u32 = null,
    /// The user is done with it: what still arrives is dropped.
    released: bool = false,
    mapped: bool = true,
    refs: u8 = 1,

    fn unref(s: *Stream) void {
        s.refs -= 1;
        if (s.refs == 0) s.free();
    }

    fn free(s: *Stream) void {
        const gpa = s.conn.gpa;
        if (s.headers) |h| freeFields(gpa, h);
        if (s.trailers) |t| freeFields(gpa, t);
        s.inbox.deinit(gpa);
        gpa.destroy(s);
    }

    /// The user is done: a stream this end has not ended is reset (CANCEL), and what arrives for
    /// it is dropped. `s` is not to be used after.
    pub fn release(s: *Stream) void {
        const c = s.conn;
        const id = s.id;
        var cancel = false;
        {
            c.mu.lockUncancelable(c.io);
            defer c.mu.unlock(c.io);
            s.released = true;
            if (!s.local_ended and !c.closed and s.reset == null) cancel = true;
            s.local_ended = true;
            // Unread data is the connection's to give back.
            c.recv_pending += s.inbox.items.len - s.taken;
            if (cancel) s.remote_ended = true;
            c.forgetIfDone(s);
            s.unref();
        }
        // A connection that is gone has no stream to reset.
        if (cancel) c.rst(id, .cancel) catch |e| switch (e) {
            error.Gone => {},
        };
    }

    /// Waits for the peer's headers (a response's, or a request's own, which a server has).
    fn waitHeaders(s: *Stream) Error![]const Header {
        const c = s.conn;
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        const deadline = nowMs() + c.limits.wait_ms;
        while (true) {
            if (s.headers) |h| return h;
            try s.waitLocked(deadline);
        }
    }

    /// Under `mu`: waits for a change, or fails as the stream or connection has.
    fn waitLocked(s: *Stream, deadline: u64) Error!void {
        const c = s.conn;
        if (s.reset != null) return error.Reset;
        if (c.closed) return error.Closed;
        if (s.remote_ended and s.headers == null) return error.Reset;
        const now = nowMs();
        if (now >= deadline) return error.Timeout;
        c.cond.waitTimeout(c.io, &c.mu, .{ .duration = .{
            .raw = .fromMilliseconds(@min(deadline - now, std.math.maxInt(u32))),
            .clock = .awake,
        } }) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => return error.Canceled,
        };
    }

    /// At most `max` bytes of what the peer sent, waiting for some: "" at the stream's end.
    pub fn read(s: *Stream, out: []u8) Error!usize {
        const c = s.conn;
        c.mu.lockUncancelable(c.io);
        defer c.mu.unlock(c.io);
        const deadline = nowMs() + c.limits.wait_ms;
        while (true) {
            const have = s.inbox.items.len - s.taken;
            if (have > 0) {
                const n = @min(have, out.len);
                @memcpy(out[0..n], s.inbox.items[s.taken..][0..n]);
                s.taken += n;
                if (s.taken == s.inbox.items.len) {
                    s.inbox.clearRetainingCapacity();
                    s.taken = 0;
                }
                s.recv_pending += n;
                c.recv_pending += n;
                // The window is given back on the next read; a connection that is gone has none.
                c.giveBack(s) catch |e| switch (e) {
                    error.Gone, error.BadFrame, error.FlowControl, error.Compression, error.OutOfMemory => {},
                };
                return n;
            }
            if (s.remote_ended) return if (s.reset != null) error.Reset else 0;
            if (s.reset != null) return error.Reset;
            if (c.closed) return error.Closed;
            const now = nowMs();
            if (now >= deadline) return error.Timeout;
            c.cond.waitTimeout(c.io, &c.mu, .{ .duration = .{
                .raw = .fromMilliseconds(@min(deadline - now, std.math.maxInt(u32))),
                .clock = .awake,
            } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// Exactly `out.len` bytes, or `error.EndOfStream` when the stream ends first.
    pub fn readAll(s: *Stream, out: []u8) (Error || error{EndOfStream})!void {
        var off: usize = 0;
        while (off < out.len) {
            const n = try s.read(out[off..]);
            if (n == 0) return error.EndOfStream;
            off += n;
        }
    }

    /// Headers on this end's side of the stream: a server's response or trailers.
    fn sendHeaders(s: *Stream, fields: []const Header, end: bool) Error!void {
        const c = s.conn;
        const block = try encodeBlock(c.gpa, fields);
        defer c.gpa.free(block);
        {
            c.mu.lockUncancelable(c.io);
            defer c.mu.unlock(c.io);
            if (c.closed) return error.Closed;
            if (s.reset != null) return error.Reset;
            if (s.local_ended) return error.Closed;
            if (end) s.local_ended = true;
        }
        c.wmu.lockUncancelable(c.io);
        defer c.wmu.unlock(c.io);
        c.writeBlock(s.id, block, end) catch {
            c.close();
            return error.Closed;
        };
    }

    /// `bytes` as DATA frames within the peer's windows, and the stream's end with `end`.
    pub fn write(s: *Stream, bytes: []const u8, end: bool) Error!void {
        const c = s.conn;
        var off: usize = 0;
        while (true) {
            var n: u24 = 0;
            var last = false;
            {
                c.mu.lockUncancelable(c.io);
                defer c.mu.unlock(c.io);
                const deadline = nowMs() + c.limits.wait_ms;
                while (true) {
                    if (c.closed) return error.Closed;
                    if (s.reset != null) return error.Reset;
                    if (s.local_ended) return error.Closed;
                    const want = bytes.len - off;
                    const room = @min(s.send_window, c.send_window, @as(i64, c.peer_frame));
                    if (want == 0 or room > 0) {
                        // A room of 0 or less (with nothing to send) clamps to 0. A frame's most
                        // (the peer's, at most `max_frame`) bounds `n` again, in its type.
                        n = @min(want, std.math.lossyCast(usize, room), max_frame);
                        break;
                    }
                    const now = nowMs();
                    if (now >= deadline) return error.Timeout;
                    c.cond.waitTimeout(c.io, &c.mu, .{ .duration = .{
                        .raw = .fromMilliseconds(@min(deadline - now, std.math.maxInt(u32))),
                        .clock = .awake,
                    } }) catch |e| switch (e) {
                        error.Timeout => {},
                        error.Canceled => return error.Canceled,
                    };
                }
                s.send_window -= n;
                c.send_window -= n;
                last = off + n == bytes.len;
                if (last and end) {
                    s.local_ended = true;
                    c.forgetIfDone(s);
                }
            }
            var head: [9]u8 = undefined;
            (Head{ .len = n, .kind = .data, .flags = if (last and end) flag.end_stream else 0, .stream = s.id }).write(&head);
            c.writeRaw(&.{ &head, bytes[off..][0..n] }) catch {
                c.close();
                return error.Closed;
            };
            off += n;
            if (last) return;
        }
    }
};

// --- gRPC ---

/// gRPC's status codes (its `codes` package) used here.
pub const Status = enum(u8) {
    ok = 0,
    canceled = 1,
    unknown = 2,
    invalid_argument = 3,
    deadline_exceeded = 4,
    not_found = 5,
    already_exists = 6,
    permission_denied = 7,
    resource_exhausted = 8,
    failed_precondition = 9,
    aborted = 10,
    unimplemented = 12,
    internal = 13,
    unavailable = 14,
    _,
};

/// The largest message taken: BuildKit's own default (`defaultMaxRecvMsgSize`, 16 MiB).
pub const max_message = 16 << 20;

const MessageError = error{ BadMessage, Compressed, TooLarge };

/// The message at the start of `bytes`, if it is all there: its payload and the bytes it took.
/// The parser `readMessage` uses, and the fuzz target's.
pub fn parseMessage(bytes: []const u8, max: usize) MessageError!?struct { payload: []const u8, used: usize } {
    if (bytes.len < 5) return null;
    switch (bytes[0]) {
        0 => {},
        1 => return error.Compressed,
        else => return error.BadMessage,
    }
    const n = std.mem.readInt(u32, bytes[1..5], .big);
    if (n > max) return error.TooLarge;
    if (bytes.len - 5 < n) return null;
    return .{ .payload = bytes[5..][0..n], .used = 5 + n };
}

/// The next message on `s`, in `a`; null at the stream's end.
pub fn readMessage(s: *Stream, a: Allocator, max: usize) (Error || MessageError || error{EndOfStream})!?[]u8 {
    const out = try a.alloc(u8, try messageLength(s, max) orelse return null);
    try s.readAll(out);
    return out;
}

/// `readMessage` into `buf`, whose last message it replaces.
pub fn readMessageInto(
    s: *Stream,
    a: Allocator,
    buf: *std.ArrayList(u8),
    max: usize,
) (Error || MessageError || error{EndOfStream})!?[]u8 {
    const n = try messageLength(s, max) orelse return null;
    buf.clearRetainingCapacity();
    const out = try buf.addManyAsSlice(a, n);
    try s.readAll(out);
    return out;
}

/// The length of the next message, whose bytes follow; null at the stream's end.
fn messageLength(s: *Stream, max: usize) (Error || MessageError || error{EndOfStream})!?u32 {
    var prefix: [5]u8 = undefined;
    const first = try s.read(prefix[0..1]);
    if (first == 0) return null;
    try s.readAll(prefix[1..]);
    // The flag and length checked as `parseMessage` checks them.
    switch (prefix[0]) {
        0 => {},
        1 => return error.Compressed,
        else => return error.BadMessage,
    }
    const n = std.mem.readInt(u32, prefix[1..5], .big);
    return if (n > max) error.TooLarge else n;
}

/// `payload` as one message; one past a 32-bit length is `error.TooLarge`, and nothing is sent.
pub fn writeMessage(s: *Stream, payload: []const u8, end: bool) (Error || error{TooLarge})!void {
    var prefix: [5]u8 = .{ 0, 0, 0, 0, 0 };
    std.mem.writeInt(u32, prefix[1..5], std.math.cast(u32, payload.len) orelse return error.TooLarge, .big);
    // One write of both when small: a frame each would double the frames of small replies.
    if (payload.len <= 4096) {
        var buf: [5 + 4096]u8 = undefined;
        @memcpy(buf[0..5], &prefix);
        @memcpy(buf[5..][0..payload.len], payload);
        return s.write(buf[0 .. 5 + payload.len], end);
    }
    try s.write(&prefix, false);
    try s.write(payload, end);
}

/// A server's answer to a call: its headers once, its messages, its status.
pub const Reply = struct {
    s: *Stream,
    started: bool = false,

    const response = [_]Header{
        .{ .name = ":status", .value = "200" },
        .{ .name = "content-type", .value = "application/grpc" },
    };

    pub fn send(r: *Reply, payload: []const u8) (Error || error{TooLarge})!void {
        if (!r.started) try r.s.sendHeaders(&response, false);
        r.started = true;
        try writeMessage(r.s, payload, false);
    }

    /// The call's end: its status, and `message` when not OK (percent-encoded as gRPC says).
    pub fn finish(r: *Reply, a: Allocator, status: Status, message: []const u8) Error!void {
        var code: [3]u8 = undefined;
        const digits = code[0..std.fmt.printInt(&code, @backingInt(status), 10, .lower, .{})];
        var fields: [4]Header = undefined;
        var n: usize = 0;
        if (!r.started) {
            fields[0] = response[0];
            fields[1] = response[1];
            n = 2;
        }
        r.started = true;
        fields[n] = .{ .name = "grpc-status", .value = digits };
        n += 1;
        if (message.len > 0) {
            fields[n] = .{ .name = "grpc-message", .value = try percentEncode(a, message) };
            n += 1;
        }
        try r.s.sendHeaders(fields[0..n], true);
    }
};

/// gRPC's percent-encoding of `grpc-message`: printable ASCII but `%` as it is, the rest `%XX`.
pub fn percentEncode(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |ch| {
        if (ch >= 0x20 and ch < 0x7f and ch != '%') {
            try out.append(a, ch);
        } else {
            try out.print(a, "%{X:0>2}", .{ch});
        }
    }
    return out.items;
}

pub fn percentDecode(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i + 2 < text.len) {
            if (std.fmt.parseInt(u8, text[i + 1 .. i + 3], 16)) |b| {
                try out.append(a, b);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, text[i]);
    }
    return out.items;
}

/// A client's call: `path` opened with `extra` headers.
pub fn call(c: *Conn, path: []const u8, extra: []const Header) Error!*Stream {
    var fields: std.ArrayList(Header) = .empty;
    defer fields.deinit(c.gpa);
    try fields.appendSlice(c.gpa, &.{
        .{ .name = ":method", .value = "POST" },
        .{ .name = ":scheme", .value = "http" },
        .{ .name = ":path", .value = path },
        .{ .name = ":authority", .value = "localhost" },
        .{ .name = "content-type", .value = "application/grpc" },
        .{ .name = "te", .value = "trailers" },
    });
    try fields.appendSlice(c.gpa, extra);
    return c.open(fields.items, false);
}

pub const Ended = struct { status: Status, message: []const u8 };

/// How a call ended, once its stream has: the trailers' status (or a trailers-only answer's).
pub fn ended(s: *Stream, a: Allocator) Error!Ended {
    const c = s.conn;
    c.mu.lockUncancelable(c.io);
    const fields = s.trailers orelse s.headers orelse &.{};
    const status = field(fields, "grpc-status");
    const message = field(fields, "grpc-message") orelse "";
    const code: Status = if (status) |t| @fromBackingInt(std.fmt.parseInt(u8, t, 10) catch 2) else .unknown;
    const text = a.dupe(u8, message) catch |e| {
        c.mu.unlock(c.io);
        return e;
    };
    c.mu.unlock(c.io);
    return .{ .status = code, .message = try percentDecode(a, text) };
}

// --- tests ---

const testing = std.testing;

/// `testing.allocator` with `remap` refused. The tests' connections grow MiB-sized inboxes on
/// threads of their own, which the page allocator does with `mremap`; ThreadSanitizer does not
/// intercept it, and a grow landing where another thread's buffer was is reported as a race in
/// `SafeAllocator`'s footer (as `proc_stats.Heap` explains). Refused, a grow allocates, copies and
/// frees, through the mmap and munmap it does intercept.
const test_gpa: Allocator = .{ .ptr = undefined, .vtable = &.{
    .alloc = struct {
        fn f(_: *anyopaque, len: usize, al: std.mem.Alignment, ret: usize) ?[*]u8 {
            return testing.allocator.rawAlloc(len, al, ret);
        }
    }.f,
    .resize = struct {
        fn f(_: *anyopaque, m: []u8, al: std.mem.Alignment, len: usize, ret: usize) bool {
            return testing.allocator.rawResize(m, al, len, ret);
        }
    }.f,
    .remap = Allocator.noRemap,
    .free = struct {
        fn f(_: *anyopaque, m: []u8, al: std.mem.Alignment, ret: usize) void {
            testing.allocator.rawFree(m, al, ret);
        }
    }.f,
} };

/// Two connections over a socketpair, each read by a thread of its own.
const Pair = struct {
    fds: [2]linux.fd_t,
    ends: [2]Fd,
    conns: [2]Conn,
    threads: [2]std.Thread = undefined,

    fn init(p: *Pair, on_stream: ?*Conn.OnStream) !void {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &fds)) != .SUCCESS)
            return error.SkipZigTest;
        p.fds = fds;
        p.ends = .{ .{ .fd = fds[0] }, .{ .fd = fds[1] } };
        p.conns = .{
            .init(test_gpa, testing.io, .server, p.ends[0].sink()),
            .init(test_gpa, testing.io, .client, p.ends[1].sink()),
        };
        p.conns[0].on_stream = on_stream;
        p.conns[0].limits.wait_ms = 5000;
        p.conns[1].limits.wait_ms = 5000;
        // A failure partway ends what was started: no reading thread outlives the test's `p`.
        var n: usize = 0;
        errdefer {
            _ = linux.shutdown(fds[1], linux.SHUT.RDWR);
            _ = linux.shutdown(fds[0], linux.SHUT.RDWR);
            for (p.threads[0..n]) |t| t.join();
            for (&p.conns) |*c| c.deinit();
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
        }
        try p.conns[0].start();
        try p.conns[1].start();
        while (n < 2) : (n += 1) p.threads[n] = try std.Thread.spawn(.{}, Conn.run, .{ &p.conns[n], &p.ends[n], @as([]const u8, "") });
    }

    fn deinit(p: *Pair) void {
        _ = linux.shutdown(p.fds[1], linux.SHUT.RDWR);
        _ = linux.shutdown(p.fds[0], linux.SHUT.RDWR);
        for (p.threads) |t| t.join();
        for (&p.conns) |*c| {
            c.waitUnused();
            c.deinit();
        }
        _ = linux.close(p.fds[0]);
        _ = linux.close(p.fds[1]);
    }
};

/// A server that echoes each call's messages back, then OK; `/fail` answers UNIMPLEMENTED at once.
const Echo = struct {
    threads: std.ArrayList(std.Thread) = .empty,
    mu: std.Io.Mutex = .init,
    iface: Conn.OnStream = .{ .onFn = onStream },

    fn onStream(on: *Conn.OnStream, s: *Stream) void {
        const e: *Echo = @fieldParentPtr("iface", on);
        s.conn.acquireUser();
        const t = std.Thread.spawn(.{}, serveOne, .{s}) catch {
            s.release();
            s.conn.releaseUser();
            return;
        };
        e.mu.lockUncancelable(testing.io);
        defer e.mu.unlock(testing.io);
        e.threads.append(test_gpa, t) catch t.detach();
    }

    fn serveOne(s: *Stream) void {
        // Read before `release`, which may free the stream.
        const c = s.conn;
        defer c.releaseUser();
        defer s.release();
        var arena: std.heap.ArenaAllocator = .init(test_gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var r: Reply = .{ .s = s };
        const path = field(s.headers.?, ":path") orelse "";
        // The test's client fails on what it does not get.
        if (std.mem.eql(u8, path, "/fail")) return r.finish(a, .unimplemented, "not here: 100%") catch return;
        while (readMessage(s, a, 1 << 24) catch return) |m| r.send(m) catch return;
        r.finish(a, .ok, "") catch return;
    }

    /// After the pair's `deinit`: a connection's thread adds to `threads` in `onStream`, so a
    /// join while one still runs reads the list as it grows, and can miss a thread.
    fn join(e: *Echo) void {
        for (e.threads.items) |t| t.join();
        e.threads.deinit(test_gpa);
    }
};

test "h2: a call's messages go both ways, larger than every window, and end with its status" {
    var echo: Echo = .{};
    var p: Pair = undefined;
    try p.init(&echo.iface);
    // Joined after the connections end (defers run last first): until then a connection's thread
    // may still be adding a server thread to the list.
    defer echo.join();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const client = &p.conns[1];
    // Three messages of 3 MiB: past a stream's window (1 MiB) and the default 64 KiB the server
    // starts with; read back while the next is written, on another thread.
    const big = try a.alloc(u8, 3 << 20);
    for (big, 0..) |*b, i| b.* = @truncate(i *% 31);
    const s = try call(client, "/echo", &.{.{ .name = "x-mine", .value = "1" }});
    defer s.release();
    const Writer = struct {
        fn run(st: *Stream, bytes: []const u8) void {
            for (0..3) |_| writeMessage(st, bytes, false) catch return;
            st.write("", true) catch {};
        }
    };
    const w = try std.Thread.spawn(.{}, Writer.run, .{ s, big });
    defer w.join();
    const h = try s.waitHeaders();
    try testing.expectEqualStrings("200", field(h, ":status").?);
    for (0..3) |_| {
        const m = (try readMessage(s, a, 1 << 24)).?;
        try testing.expectEqualSlices(u8, big, m);
    }
    try testing.expectEqual(null, try readMessage(s, a, 1 << 24));
    const e = try ended(s, a);
    try testing.expectEqual(Status.ok, e.status);
}

test "h2: an unsupported call is answered at once with its status and message" {
    var echo: Echo = .{};
    var p: Pair = undefined;
    try p.init(&echo.iface);
    // Joined after the connections end (defers run last first): until then a connection's thread
    // may still be adding a server thread to the list.
    defer echo.join();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try call(&p.conns[1], "/fail", &.{});
    defer s.release();
    try s.write("", true);
    try testing.expectEqual(null, try readMessage(s, a, 100));
    const e = try ended(s, a);
    try testing.expectEqual(Status.unimplemented, e.status);
    try testing.expectEqualStrings("not here: 100%", e.message);
}

test "h2: many calls at once, each its own stream; a peer that goes wakes every waiter" {
    var echo: Echo = .{};
    var p: Pair = undefined;
    try p.init(&echo.iface);
    defer echo.join();
    // Ended below, after the client goes; a failure before that ends it here, before the join,
    // so that no reading thread outlives the test (`p` is on its stack) and no server waits on.
    var ended_pair = false;
    defer if (!ended_pair) p.deinit();
    var arena: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var streams: [20]*Stream = undefined;
    for (&streams, 0..) |*st, i| {
        st.* = try call(&p.conns[1], "/echo", &.{});
        try writeMessage(st.*, try std.fmt.allocPrint(a, "call {d}", .{i}), true);
    }
    for (streams, 0..) |st, i| {
        const m = (try readMessage(st, a, 100)).?;
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "call {d}", .{i}), m);
        st.release();
    }
    // A call left open, its server waiting for its next message: the client goes, and both ends'
    // waiters wake.
    const open = try call(&p.conns[1], "/echo", &.{});
    try writeMessage(open, "hello", false);
    try testing.expectEqualStrings("hello", (try readMessage(open, a, 100)).?);
    _ = linux.shutdown(p.fds[1], linux.SHUT.RDWR);
    try testing.expectError(error.Closed, readMessage(open, a, 100));
    open.release();
    ended_pair = true;
    p.deinit();
}

test "h2: frames that break the protocol end the connection with a GOAWAY" {
    const Capture = struct {
        out: std.ArrayList(u8) = .empty,
        iface: Sink = .{ .writeFn = write },
        fn write(sink: *Sink, parts: []const []const u8) error{Gone}!void {
            const c: *@This() = @fieldParentPtr("iface", sink);
            for (parts) |b| c.out.appendSlice(test_gpa, b) catch return error.Gone;
        }
    };
    const cases = [_][]const u8{
        // A CONTINUATION after no HEADERS.
        "\x00\x00\x00\x09\x04\x00\x00\x00\x01",
        // DATA on a stream no one opened.
        "\x00\x00\x01\x00\x00\x00\x00\x00\x07x",
        // A SETTINGS frame of 5 bytes.
        "\x00\x00\x05\x04\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        // A header block HPACK cannot read (index 0).
        "\x00\x00\x01\x01\x05\x00\x00\x00\x01\x80",
        // A window that grows past 2^31-1.
        "\x00\x00\x04\x08\x00\x00\x00\x00\x00\x7f\xff\xff\xff",
        // A frame of 2^24-1 bytes, past `max_frame`.
        "\xff\xff\xff\x00\x00\x00\x00\x00\x01",
    };
    for (cases) |frames| {
        var cap: Capture = .{};
        defer cap.out.deinit(test_gpa);
        var c: Conn = .init(test_gpa, testing.io, .server, &cap.iface);
        defer c.deinit();
        var fds: [2]i32 = undefined;
        try testing.expectEqual(.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0, &fds)));
        defer _ = linux.close(fds[0]);
        defer _ = linux.close(fds[1]);
        const all = try std.mem.concat(test_gpa, u8, &.{ preface, "\x00\x00\x00\x04\x00\x00\x00\x00\x00", frames });
        defer test_gpa.free(all);
        _ = linux.write(fds[1], all.ptr, all.len);
        _ = linux.shutdown(fds[1], linux.SHUT.WR);
        const end: Fd = .{ .fd = fds[0] };
        c.run(&end, "");
        try testing.expect(c.closed);
        // The last frame written is a GOAWAY.
        try testing.expect(cap.out.items.len >= 17);
        try testing.expectEqual(@as(u8, @backingInt(Kind.goaway)), cap.out.items[cap.out.items.len - 17 + 3]);
    }
}

test "h2: a stream released before it ends is reset by its own id" {
    const Capture = struct {
        out: std.ArrayList(u8) = .empty,
        iface: Sink = .{ .writeFn = write },
        fn write(sink: *Sink, parts: []const []const u8) error{Gone}!void {
            const c: *@This() = @fieldParentPtr("iface", sink);
            for (parts) |b| c.out.appendSlice(test_gpa, b) catch return error.Gone;
        }
    };
    var cap: Capture = .{};
    defer cap.out.deinit(test_gpa);
    var c: Conn = .init(test_gpa, testing.io, .client, &cap.iface);
    defer c.deinit();
    for ([_]u31{ 1, 3 }) |id| {
        const s = try call(&c, "/a.B/C", &.{});
        cap.out.clearRetainingCapacity();
        s.release();
        const head = Head.parse(cap.out.items[0..9]);
        try testing.expectEqual(Kind.rst_stream, head.kind);
        try testing.expectEqual(id, head.stream);
    }
}

test "h2: a frame's head as the wire has it: any length, the reserved bit dropped, checked" {
    const h = Head.parse("\xff\xff\xff\x0a\x00\xff\xff\xff\xff");
    try testing.expectEqual(@as(u24, 0xff_ffff), h.len);
    try testing.expectEqual(@as(u8, 10), @backingInt(h.kind));
    try testing.expectEqual(@as(u31, 0x7fff_ffff), h.stream);
    try testing.expectError(error.BadFrame, checkHead(h));
    var out: [9]u8 = undefined;
    h.write(&out);
    try testing.expectEqualSlices(u8, "\xff\xff\xff\x0a\x00\x7f\xff\xff\xff", &out);
    // A WINDOW_UPDATE's reserved bit is not part of its increment, which is never 0.
    try testing.expectEqual(@as(u31, 0x7fff_ffff), try windowIncrement("\xff\xff\xff\xff"));
    try testing.expectError(error.BadFrame, windowIncrement("\x80\x00\x00\x00"));
}

test "grpc: a message past a 32-bit length is refused before a byte is sent" {
    var echo: Echo = .{};
    var p: Pair = undefined;
    try p.init(&echo.iface);
    // Joined after the connections end (defers run last first): until then a connection's thread
    // may still be adding a server thread to the list.
    defer echo.join();
    defer p.deinit();
    var arena: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try call(&p.conns[1], "/echo", &.{});
    defer s.release();
    // Its length is all that is looked at: its bytes are never read.
    const many: [*]const u8 = "x";
    try testing.expectError(error.TooLarge, writeMessage(s, many[0 .. 1 << 32], false));
    // The stream is as it was: the next message is the first the server sees.
    try writeMessage(s, "after", true);
    try testing.expectEqualStrings("after", (try readMessage(s, a, 100)).?);
    try testing.expectEqual(null, try readMessage(s, a, 100));
}

test "grpc: a message's prefix is checked: compressed, too large, or cut short" {
    try testing.expectEqual(null, try parseMessage("\x00\x00\x00", 10));
    try testing.expectEqual(null, try parseMessage("\x00\x00\x00\x00\x05abc", 10));
    try testing.expectError(error.Compressed, parseMessage("\x01\x00\x00\x00\x00", 10));
    try testing.expectError(error.BadMessage, parseMessage("\x07\x00\x00\x00\x00", 10));
    try testing.expectError(error.TooLarge, parseMessage("\x00\x00\x00\x00\x0b", 10));
    try testing.expectError(error.TooLarge, parseMessage("\x00\xff\xff\xff\xff", max_message));
    const m = (try parseMessage("\x00\x00\x00\x00\x02hi!", 10)).?;
    try testing.expectEqualStrings("hi", m.payload);
    try testing.expectEqual(@as(usize, 7), m.used);
}

test "grpc: grpc-message is percent-encoded both ways" {
    var arena: std.heap.ArenaAllocator = .init(test_gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const enc = try percentEncode(a, "a 100% caf\xc3\xa9\n");
    try testing.expectEqualStrings("a 100%25 caf%C3%A9%0A", enc);
    try testing.expectEqualStrings("a 100% caf\xc3\xa9\n", try percentDecode(a, enc));
    try testing.expectEqualStrings("50%", try percentDecode(a, "50%"));
}
