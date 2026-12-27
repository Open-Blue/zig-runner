//! An env file read as systemd's `EnvironmentFile=` reads it (`--env-file=PATH`), so that
//! `zig-runner --check --env-file=/etc/zig-runner.env` sees the settings the service sees.
//!
//! systemd's rules (`parse_env_file_internal` in its `env-file.c`, the state machine below):
//! blank lines, lines with no `=` and lines starting with `#` or `;` are ignored (a comment ending
//! in a backslash goes on to the next line); spaces around the name and before the value are
//! dropped; an unquoted value ends at the line's end with its trailing spaces dropped, and a
//! backslash in it takes the next character as it is (before a newline, it joins the lines); in
//! single quotes everything is as it is; in double quotes a backslash escapes `"`, `\`, `` ` ``,
//! `$` and a newline, and stays before anything else. Quoted and unquoted parts next to each other
//! join into one value. Nothing is expanded. A name that is not a variable's name is ignored, as
//! systemd ignores it.
//!
//! The file's values win over the process's environment: the service sees only the file (systemd
//! passes it no shell's environment), and a variable left in an operator's shell from another
//! try must not hide what the file says. Flags still win over both, as they win over the
//! environment.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The flag that names the file.
pub const flag = "--env-file";

/// The file named by `--env-file=PATH` or `--env-file PATH` among `args` (args[0] is the program),
/// or null when there is none. Read before the configuration, which the file's values are part of.
/// The value-less flags are passed over, and so is the value of every other `--name value` flag,
/// as `Config.load` reads them.
pub fn path(args: []const [:0]const u8, value_less: []const []const u8) error{MissingFlagValue}!?[]const u8 {
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.startsWith(u8, arg, flag ++ "=")) return arg[flag.len + 1 ..];
        if (std.mem.eql(u8, arg, flag)) {
            if (i + 1 >= args.len) return error.MissingFlagValue;
            return args[i + 1];
        }
        const bare = for (value_less) |v| {
            if (std.mem.eql(u8, arg, v)) break true;
        } else false;
        if (!bare and std.mem.startsWith(u8, arg, "--") and std.mem.indexOfScalar(u8, arg, '=') == null)
            i += 1;
    }
    return null;
}

/// One assignment of the file.
pub const Assignment = struct { name: []const u8, value: []const u8 };

/// What a file held: its assignments, in order (a later one of a name wins, as in systemd), and
/// how many names were ignored for not being a variable's.
pub const Parsed = struct {
    assignments: []const Assignment,
    ignored: usize,
};

/// The file's text, parsed. Values are copies in `arena`.
pub fn parse(arena: Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    const State = enum {
        pre_key,
        key,
        pre_value,
        value,
        value_escape,
        single_quote,
        double_quote,
        double_quote_escape,
        comment,
        comment_escape,
    };
    var out: std.ArrayList(Assignment) = .empty;
    var ignored: usize = 0;
    var key: std.ArrayList(u8) = .empty;
    var value: std.ArrayList(u8) = .empty;
    // Where the value's trailing spaces start, while there are some: dropped at its end.
    var value_space: ?usize = null;
    var state: State = .pre_key;
    for (text) |c| {
        const newline = c == '\n' or c == '\r';
        const space = c == ' ' or c == '\t' or newline;
        switch (state) {
            .pre_key => if (c == '#' or c == ';') {
                state = .comment;
            } else if (!space) {
                state = .key;
                try key.append(arena, c);
            },
            .key => if (newline) {
                // No `=` on the line: ignored.
                state = .pre_key;
                key.clearRetainingCapacity();
            } else if (c == '=') {
                state = .pre_value;
                value_space = null;
            } else try key.append(arena, c),
            .pre_value => if (newline) {
                state = .pre_key;
                try push(arena, &out, &ignored, &key, &value, null);
            } else if (c == '\'') {
                state = .single_quote;
            } else if (c == '"') {
                state = .double_quote;
            } else if (c == '\\') {
                state = .value_escape;
            } else if (!space) {
                state = .value;
                try value.append(arena, c);
            },
            .value => if (newline) {
                state = .pre_key;
                try push(arena, &out, &ignored, &key, &value, value_space);
                value_space = null;
            } else if (c == '\\') {
                state = .value_escape;
                value_space = null;
            } else {
                if (!space) value_space = null else if (value_space == null) value_space = value.items.len;
                try value.append(arena, c);
            },
            .value_escape => {
                state = .value;
                // A backslash before the line's end joins the next line to this one.
                if (!newline) try value.append(arena, c);
            },
            .single_quote => if (c == '\'') {
                state = .pre_value;
            } else try value.append(arena, c),
            .double_quote => if (c == '"') {
                state = .pre_value;
            } else if (c == '\\') {
                state = .double_quote_escape;
            } else try value.append(arena, c),
            .double_quote_escape => {
                state = .double_quote;
                if (std.mem.indexOfScalar(u8, "\"\\`$", c) != null) {
                    try value.append(arena, c);
                } else if (!newline) {
                    try value.appendSlice(arena, &.{ '\\', c });
                }
            },
            .comment => if (c == '\\') {
                state = .comment_escape;
            } else if (newline) {
                state = .pre_key;
            },
            .comment_escape => state = .comment,
        }
    }
    switch (state) {
        .pre_value, .value_escape, .single_quote, .double_quote, .double_quote_escape => try push(arena, &out, &ignored, &key, &value, null),
        .value => try push(arena, &out, &ignored, &key, &value, value_space),
        .pre_key, .key, .comment, .comment_escape => {},
    }
    return .{ .assignments = out.items, .ignored = ignored };
}

/// The assignment of the name and value gathered so far, if the name is a variable's; the
/// buffers emptied for the next.
fn push(
    arena: Allocator,
    out: *std.ArrayList(Assignment),
    ignored: *usize,
    key: *std.ArrayList(u8),
    value: *std.ArrayList(u8),
    value_space: ?usize,
) error{OutOfMemory}!void {
    defer key.clearRetainingCapacity();
    defer value.clearRetainingCapacity();
    const name = std.mem.trimEnd(u8, key.items, " \t");
    const v = value.items[0 .. value_space orelse value.items.len];
    if (!validName(name)) {
        ignored.* += 1;
        return;
    }
    try out.append(arena, .{ .name = try arena.dupe(u8, name), .value = try arena.dupe(u8, v) });
}

/// A name systemd takes for a variable's (`env_name_is_valid`): letters, digits and `_`, not
/// starting with a digit.
fn validName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// The file's assignments put into `environ`, over what it held.
pub fn apply(environ: *std.process.Environ.Map, parsed: Parsed) error{OutOfMemory}!void {
    for (parsed.assignments) |a| try environ.put(a.name, a.value);
}

/// The permission bits of the file at `file`, when its group or every user may read it: it holds a
/// credential, so only its owner should. Null when they may not, or when it is no regular file (a
/// pipe the shell made) or cannot be looked at (reading it says so).
pub fn readableByOthers(io: std.Io, file: []const u8) ?u32 {
    const st = std.Io.Dir.cwd().statFile(io, file, .{}) catch return null;
    if (st.kind != .file) return null;
    const mode = @as(u32, st.permissions.toMode()) & 0o777;
    return if (mode & 0o044 != 0) mode else null;
}

test "a credential's file is said to be readable by others when its group or everyone may read it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "GH_TOKEN=x\n" });
    const file = try tmp.dir.realPathFileAlloc(io, "env", std.testing.allocator);
    defer std.testing.allocator.free(file);
    for ([_]struct { mode: u16, found: ?u32 }{
        .{ .mode = 0o600, .found = null },
        .{ .mode = 0o400, .found = null },
        .{ .mode = 0o644, .found = 0o644 },
        .{ .mode = 0o640, .found = 0o640 },
        .{ .mode = 0o604, .found = 0o604 },
    }) |case| {
        try tmp.dir.setFilePermissions(io, "env", .fromMode(case.mode), .{});
        try std.testing.expectEqual(case.found, readableByOthers(io, file));
    }
    try std.testing.expectEqual(null, readableByOthers(io, "/dev/null"));
    try std.testing.expectEqual(null, readableByOthers(io, "/nonexistent/zr"));
}

test "an env file is read as systemd reads one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const text =
        \\# a comment
        \\; another
        \\
        \\GH_TOKEN=
        \\  RUNNER_LABELS = self-hosted,linux
        \\RUNNER_NATIVE_STORE="/var/lib/zig runner"
        \\SINGLE='a "b" \n $c'
        \\DOUBLE="say \"hi\" \$HOME \n"
        \\JOINED=one\
        \\two
        \\MIXED="a"'b'c
        \\ESCAPED=\#not-a-comment\ x
        \\no equals sign here
        \\9BAD=x
        \\BAD-NAME=y
        \\# a comment that goes on \
        \\HIDDEN=in-the-comment
        \\LAST=at the end, no newline
    ;
    const p = try parse(a.allocator(), text);
    const want = [_]Assignment{
        .{ .name = "GH_TOKEN", .value = "" },
        .{ .name = "RUNNER_LABELS", .value = "self-hosted,linux" },
        .{ .name = "RUNNER_NATIVE_STORE", .value = "/var/lib/zig runner" },
        .{ .name = "SINGLE", .value = "a \"b\" \\n $c" },
        .{ .name = "DOUBLE", .value = "say \"hi\" $HOME \\n" },
        .{ .name = "JOINED", .value = "onetwo" },
        .{ .name = "MIXED", .value = "abc" },
        .{ .name = "ESCAPED", .value = "#not-a-comment x" },
        .{ .name = "LAST", .value = "at the end, no newline" },
    };
    try std.testing.expectEqual(want.len, p.assignments.len);
    for (want, p.assignments) |w, got| {
        try std.testing.expectEqualStrings(w.name, got.name);
        try std.testing.expectEqualStrings(w.value, got.value);
    }
    // `9BAD` and `BAD-NAME` are not variables' names.
    try std.testing.expectEqual(@as(usize, 2), p.ignored);
}

test "the env file's values win over the environment's, and a later line over an earlier one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var environ: std.process.Environ.Map = .init(a.allocator());
    try environ.put("RUNNER_NATIVE_STORE", "/from/the/shell");
    try environ.put("HOME", "/root");
    const p = try parse(a.allocator(), "RUNNER_NATIVE_STORE=/from/the/file\nX=1\nX=2\n");
    try apply(&environ, p);
    try std.testing.expectEqualStrings("/from/the/file", environ.get("RUNNER_NATIVE_STORE").?);
    try std.testing.expectEqualStrings("2", environ.get("X").?);
    // What the file does not name stays the environment's.
    try std.testing.expectEqualStrings("/root", environ.get("HOME").?);
}

test "the env file is found among the flags, past other flags' values" {
    const bare = [_][]const u8{ "--check", "--dry-run" };
    const t = std.testing;
    try t.expectEqualStrings("/e", (try path(&.{ "zr", "--check", "--env-file=/e" }, &bare)).?);
    try t.expectEqualStrings("/e", (try path(&.{ "zr", "--env-file", "/e", "--check" }, &bare)).?);
    // `--labels --env-file` is the labels' value, not the flag.
    try t.expect(try path(&.{ "zr", "--labels", "--env-file", "--check" }, &bare) == null);
    try t.expect(try path(&.{ "zr", "--check" }, &bare) == null);
    try t.expectError(error.MissingFlagValue, path(&.{ "zr", "--check", "--env-file" }, &bare));
}
