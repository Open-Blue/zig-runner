//! Random UUIDs.
const std = @import("std");

/// A random (version 4) UUID: the id GitHub gives a step that has none of its own, and the key a
/// Forgejo fetch is sent with.
pub fn v4(io: std.Io, out: *[36]u8) void {
    var b: [16]u8 = undefined;
    io.random(&b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const hex = std.fmt.bytesToHex(b, .lower);
    // 8-4-4-4-12 hex digits; the sizes are fixed, so nothing can fail.
    out[0..8].* = hex[0..8].*;
    out[8] = '-';
    out[9..13].* = hex[8..12].*;
    out[13] = '-';
    out[14..18].* = hex[12..16].*;
    out[18] = '-';
    out[19..23].* = hex[16..20].*;
    out[23] = '-';
    out[24..36].* = hex[20..32].*;
}

test "version 4, variant 1, in the 8-4-4-4-12 form" {
    var out: [36]u8 = undefined;
    v4(std.testing.io, &out);
    for (out, 0..) |c, i| switch (i) {
        8, 13, 18, 23 => try std.testing.expectEqual(@as(u8, '-'), c),
        else => try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c)),
    };
    try std.testing.expectEqual(@as(u8, '4'), out[14]);
    try std.testing.expect(std.mem.indexOfScalar(u8, "89ab", out[19]) != null);
}
