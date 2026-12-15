//! Protocol Buffers' wire format (its "Encoding" document), by hand: the few messages of
//! BuildKit's API the runner sends and reads (`native/buildkit.zig`) are written and read field by
//! field, with no generated code and no schema at run time.
//!
//! `Writer` appends fields; a nested message is written into a `Writer` of its own and appended
//! as bytes. `Reader` walks a message's fields in order, as they came; a field the reader does not
//! look for is skipped, as protobuf says an unknown field is. A malformed message (a varint past
//! ten bytes, a length past the end, a wire type that is not one, a field number 0) is
//! `error.BadProtobuf`, never a crash.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{BadProtobuf};

pub const Wire = enum(u3) { varint = 0, fixed64 = 1, bytes = 2, start_group = 3, end_group = 4, fixed32 = 5, _ };

pub const Writer = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,

    pub fn init(a: Allocator) Writer {
        return .{ .a = a };
    }

    pub fn bytesWritten(w: *const Writer) []const u8 {
        return w.out.items;
    }

    fn varint(w: *Writer, v: u64) Allocator.Error!void {
        var x = v;
        while (x >= 0x80) : (x >>= 7) try w.out.append(w.a, @as(u8, @truncate(x)) | 0x80);
        try w.out.append(w.a, @truncate(x));
    }

    fn tag(w: *Writer, num: u29, wire: Wire) Allocator.Error!void {
        try w.varint(@as(u64, num) << 3 | @backingInt(wire));
    }

    /// An integer field (`int64`, `uint32`, `bool`, an enum); 0 is not written, as proto3 omits it.
    pub fn uint(w: *Writer, num: u29, v: u64) Allocator.Error!void {
        if (v == 0) return;
        try w.tag(num, .varint);
        try w.varint(v);
    }

    pub fn int(w: *Writer, num: u29, v: i64) Allocator.Error!void {
        try w.uint(num, std.mem.bytesToValue(u64, std.mem.asBytes(&v)));
    }

    pub fn boolean(w: *Writer, num: u29, v: bool) Allocator.Error!void {
        try w.uint(num, @intFromBool(v));
    }

    /// A `string`, `bytes` or nested message field; an empty one is not written.
    pub fn bytes(w: *Writer, num: u29, b: []const u8) Allocator.Error!void {
        if (b.len == 0) return;
        try w.bytesAlways(num, b);
    }

    /// A length-delimited field written even when empty: an element of a repeated field, or a
    /// message that must be there though it has no fields.
    pub fn bytesAlways(w: *Writer, num: u29, b: []const u8) Allocator.Error!void {
        try w.tag(num, .bytes);
        try w.varint(b.len);
        try w.out.appendSlice(w.a, b);
    }

    /// An entry of a `map<string, string>` (or `map<string, bytes>`) field.
    pub fn mapEntry(w: *Writer, num: u29, key: []const u8, value: []const u8) Allocator.Error!void {
        var e: Writer = .init(w.a);
        try e.bytesAlways(1, key);
        try e.bytesAlways(2, value);
        try w.bytesAlways(num, e.bytesWritten());
    }
};

pub const Field = struct {
    num: u29,
    wire: Wire,
    /// For `varint`, `fixed64` and `fixed32`.
    int: u64 = 0,
    /// For `bytes`: a slice of the message.
    data: []const u8 = "",

    pub fn uint(f: Field) Error!u64 {
        if (f.wire != .varint) return error.BadProtobuf;
        return f.int;
    }

    /// An `int64`: its varint is its two's complement, the bits read as signed.
    pub fn int64(f: Field) Error!i64 {
        const v = try f.uint();
        return std.mem.bytesToValue(i64, std.mem.asBytes(&v));
    }

    pub fn boolean(f: Field) Error!bool {
        return (try f.uint()) != 0;
    }

    pub fn bytes(f: Field) Error![]const u8 {
        if (f.wire != .bytes) return error.BadProtobuf;
        return f.data;
    }
};

pub const Reader = struct {
    buf: []const u8,
    pos: usize = 0,

    pub fn init(buf: []const u8) Reader {
        return .{ .buf = buf };
    }

    fn varint(r: *Reader) Error!u64 {
        var v: u64 = 0;
        var shift: u6 = 0;
        while (true) {
            if (r.pos >= r.buf.len) return error.BadProtobuf;
            const b = r.buf[r.pos];
            r.pos += 1;
            v |= @as(u64, b & 0x7f) << shift;
            if (b & 0x80 == 0) return v;
            // Past the tenth byte (shift 63) is past 64 bits.
            shift = std.math.add(u6, shift, 7) catch return error.BadProtobuf;
        }
    }

    /// The next field, or null at the message's end.
    pub fn next(r: *Reader) Error!?Field {
        if (r.pos == r.buf.len) return null;
        const key = try r.varint();
        const num = std.math.cast(u29, key >> 3) orelse return error.BadProtobuf;
        if (num == 0) return error.BadProtobuf;
        const wire: Wire = @fromBackingInt(@as(u3, @truncate(key)));
        var f: Field = .{ .num = num, .wire = wire };
        switch (wire) {
            .varint => f.int = try r.varint(),
            .fixed64 => f.int = std.mem.readInt(u64, (try r.take(8))[0..8], .little),
            .fixed32 => f.int = std.mem.readInt(u32, (try r.take(4))[0..4], .little),
            .bytes => {
                // A length past the message (or past a usize) is `take`'s error.
                f.data = try r.take(std.math.cast(usize, try r.varint()) orelse return error.BadProtobuf);
            },
            // Groups are proto2's, and in none of the messages read here.
            else => return error.BadProtobuf,
        }
        return f;
    }

    fn take(r: *Reader, n: usize) Error![]const u8 {
        if (n > r.buf.len - r.pos) return error.BadProtobuf;
        defer r.pos += n;
        return r.buf[r.pos..][0..n];
    }
};

/// A `map<string, string>` entry's key and value.
pub fn mapEntry(data: []const u8) Error!struct { key: []const u8, value: []const u8 } {
    var r: Reader = .init(data);
    var key: []const u8 = "";
    var value: []const u8 = "";
    while (try r.next()) |f| switch (f.num) {
        1 => key = try f.bytes(),
        2 => value = try f.bytes(),
        else => {},
    };
    return .{ .key = key, .value = value };
}

/// Every field of a message, nested ones tried as messages, so that a fuzz target walks all of
/// what `Reader` would be asked to read.
pub fn walk(data: []const u8, depth: u8) Error!usize {
    var r: Reader = .init(data);
    var n: usize = 0;
    while (try r.next()) |f| {
        n += 1;
        if (f.wire == .bytes and depth > 0) n += walk(f.data, depth - 1) catch 0;
    }
    return n;
}

const testing = std.testing;

test "protobuf: what Writer writes, Reader reads back, unknown fields skipped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var inner: Writer = .init(a);
    try inner.bytes(1, "amd64");
    try inner.bytes(2, "linux");
    var w: Writer = .init(a);
    try w.bytes(1, "ref");
    try w.uint(11, 1);
    try w.uint(2, 0); // not written
    try w.int(5, -1);
    try w.int(6, std.math.minInt(i64));
    try w.bytes(3, inner.bytesWritten());
    try w.mapEntry(7, "build-arg:A", "b");
    try w.bytesAlways(9, "");
    var r: Reader = .init(w.bytesWritten());
    var seen: [8]u29 = undefined;
    var n: usize = 0;
    while (try r.next()) |f| {
        seen[n] = f.num;
        n += 1;
        switch (f.num) {
            1 => try testing.expectEqualStrings("ref", try f.bytes()),
            11 => try testing.expect(try f.boolean()),
            5 => try testing.expectEqual(@as(i64, -1), try f.int64()),
            6 => try testing.expectEqual(std.math.minInt(i64), try f.int64()),
            3 => {
                var ir: Reader = .init(try f.bytes());
                try testing.expectEqualStrings("amd64", try (try ir.next()).?.bytes());
            },
            7 => {
                const e = try mapEntry(try f.bytes());
                try testing.expectEqualStrings("build-arg:A", e.key);
                try testing.expectEqualStrings("b", e.value);
            },
            9 => try testing.expectEqualStrings("", try f.bytes()),
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqualSlices(u29, &.{ 1, 11, 5, 6, 3, 7, 9 }, seen[0..n]);
}

test "protobuf: malformed messages are errors" {
    const bad = [_][]const u8{
        "\x0a\x05abc", // a length past the end
        "\x08", // a varint cut short
        "\x08\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x01", // a varint past 64 bits
        "\x00\x01", // field 0
        "\x0b", // a group
        "\x0e", // wire type 6
        "\x0d\x01\x02", // a fixed32 cut short
        "\x0a\xff\xff\xff\xff\xff\xff\xff\xff\x7f", // a length of 2^63-1, far past the end
    };
    for (bad) |b| try testing.expectError(error.BadProtobuf, walk(b, 0));
}
