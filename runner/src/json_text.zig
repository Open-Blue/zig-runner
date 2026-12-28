//! Text a job made, as a JSON string: a step's output, a job's outputs, a summary, a step's name.
//! Any program may print bytes that are not UTF-8 (Latin-1, a binary), and `std.json.Stringify`
//! writes a string that is not UTF-8 as an array of numbers, which the service refuses: Gitea
//! answered 400 to the log and failed the job. Bad bytes become U+FFFD, as in GitHub's runner,
//! which decodes what a step prints before it sends it.

const std = @import("std");

/// Writes `s` as a JSON string, one U+FFFD for each byte that is not part of valid UTF-8.
pub fn write(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(s)) return std.json.Stringify.encodeJsonString(s, .{}, w);
    try w.writeByte('"');
    var good: usize = 0; // where the valid text not yet written starts
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i..][0..n])) {
            i += n;
            continue;
        }
        try std.json.Stringify.encodeJsonStringChars(s[good..i], .{}, w);
        try w.writeAll("\u{fffd}");
        i += 1;
        good = i;
    }
    try std.json.Stringify.encodeJsonStringChars(s[good..], .{}, w);
    try w.writeByte('"');
}

/// A field of a struct given to `std.json.Stringify`, written by `write`.
pub const Text = struct {
    s: []const u8,

    pub fn jsonStringify(t: Text, js: *std.json.Stringify) !void {
        try js.beginWriteRaw();
        try write(js.writer, t.s);
        js.endWriteRaw();
    }
};

test "text is always a JSON string: what is UTF-8 as it is, a U+FFFD for each byte that is not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "a \"quote\"\n\x00\x1b[0m", "a \"quote\"\n\x00\x1b[0m" },
        .{ "\u{20ac} \u{1f600}", "\u{20ac} \u{1f600}" },
        .{ "caf\xe9", "caf\u{fffd}" },
        .{ "\xff\"\xfe", "\u{fffd}\"\u{fffd}" },
        .{ "cut \xe2\x82", "cut \u{fffd}\u{fffd}" },
        .{ "\xe2\x82x\xc3\xa9", "\u{fffd}\u{fffd}x\u{e9}" },
        .{ "\xed\xa0\x80", "\u{fffd}\u{fffd}\u{fffd}" }, // half a surrogate pair
    }) |c| {
        const both = try std.json.Stringify.valueAlloc(arena, .{ .field = Text{ .s = c[0] }, .absent = @as(?Text, null) }, .{ .emit_null_optional_fields = false });
        const got = try std.json.parseFromSliceLeaky(struct { field: std.json.Value }, arena, both, .{});
        try std.testing.expectEqualStrings(c[1], got.field.string);
    }
}
