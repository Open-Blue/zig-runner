//! Finds files written as strings in the Zig code a program runs: a text of `min_lines` lines or
//! more, or a script with a `#!` line. Each belongs in a file of its own, read with `@embedFile`.
//! Tests may hold theirs.
//!
//!     inline_files FILE...    exits 1 when it finds any
//!
//! It reads the syntax trees of all the files. What a program runs is what its `main` names, what
//! that names, and so on: a name by itself is looked up in its own file, and one after a `.` in
//! every file, where it must be `pub`. A declaration only tests reach is a test's.
//!
//! Assembly is code, a text with `\r` is a network message, and one with a placeholder in every
//! line is output: none is a file.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;

/// The fewest lines, blank ones not counted, that make a text a file.
const min_lines = 5;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const sources = try arena.alloc([:0]const u8, args.len - 1);
    for (args[1..], sources) |path, *s|
        s.* = try std.Io.Dir.cwd().readFileAllocOptions(init.io, path, arena, .limited(1 << 26), .of(u8), 0);
    const found = try inlineFiles(arena, sources);
    for (found) |f| std.debug.print("::error file={s},line={d}::a file of {d} lines written as a string: " ++
        "give it a file of its own and read it with @embedFile\n", .{ args[1 + f.source], f.line, f.lines });
    std.debug.print("inline-files: {d} Zig files, {d} strings that should be files\n", .{ sources.len, found.len });
    if (found.len > 0) std.process.exit(1);
}

const Found = struct { source: usize, line: usize, lines: usize };

const Span = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn of(tree: Ast, node: Ast.Node.Index) Span {
        return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
    }

    fn has(s: Span, other: Span) bool {
        return s.first <= other.first and other.last <= s.last;
    }
};

/// A declaration at the top of a file.
const Decl = struct { source: usize, name: []const u8, public: bool, span: Span, runs: bool = false };

fn inlineFiles(arena: Allocator, sources: []const [:0]const u8) ![]const Found {
    const trees = try arena.alloc(Ast, sources.len);
    var decls: std.ArrayList(Decl) = .empty;
    for (sources, trees, 0..) |source, *tree, i| {
        tree.* = try Ast.parse(arena, source, .{});
        if (tree.errors.len > 0) return error.NotZig;
        for (tree.rootDecls()) |node| if (tree.nodeTag(node) != .test_decl)
            try decls.append(arena, .{ .source = i, .name = nameOf(tree.*, node), .public = tree.tokenTag(tree.firstToken(node)) == .keyword_pub, .span = .of(tree.*, node) });
    }
    try markRun(arena, trees, decls.items);
    var out: std.ArrayList(Found) = .empty;
    for (decls.items) |d| if (d.runs) try textsIn(arena, trees[d.source], d, &out);
    return out.items;
}

/// "" for what has no name: a field, a `comptime` block.
fn nameOf(tree: Ast, node: Ast.Node.Index) []const u8 {
    var buf: [1]Ast.Node.Index = undefined;
    if (tree.fullVarDecl(node)) |v| return tree.tokenSlice(v.ast.mut_token + 1);
    if (tree.fullFnProto(&buf, node)) |f| return tree.tokenSlice(f.name_token orelse return "");
    return "";
}

/// Marks what `main` reaches. What has no name always runs.
fn markRun(arena: Allocator, trees: []const Ast, decls: []Decl) !void {
    var named: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty;
    var next: std.ArrayList(usize) = .empty;
    for (decls, 0..) |*d, i| {
        const same = try named.getOrPutValue(arena, d.name, .empty);
        try same.value_ptr.append(arena, i);
        if (d.name.len > 0 and !std.mem.eql(u8, d.name, "main")) continue;
        d.runs = true;
        try next.append(arena, i);
    }
    while (next.pop()) |i| {
        const from = decls[i];
        const tree = trees[from.source];
        for (from.span.first..from.span.last + 1) |t| {
            const token: Ast.TokenIndex = @intCast(t);
            if (tree.tokenTag(token) != .identifier) continue;
            const after_dot = token > 0 and tree.tokenTag(token - 1) == .period;
            // `.name = `: a field's.
            if (after_dot and tree.tokenTag(token + 1) == .equal and tree.tokenTag(token - 2) != .identifier) continue;
            const same = named.get(tree.tokenSlice(token)) orelse continue;
            for (same.items) |k| {
                if (decls[k].runs) continue;
                if (decls[k].source != from.source and !(after_dot and decls[k].public)) continue;
                decls[k].runs = true;
                try next.append(arena, k);
            }
        }
    }
}

/// The files written as strings in `d`.
fn textsIn(arena: Allocator, tree: Ast, d: Decl, out: *std.ArrayList(Found)) !void {
    var assembly: std.ArrayList(Span) = .empty;
    var texts: std.ArrayList(Ast.Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@as(u32, @intCast(i)));
        const span: Span = switch (tree.nodeTag(node)) {
            .string_literal, .multiline_string_literal, .array_cat, .asm_simple, .@"asm" => .of(tree, node),
            else => continue,
        };
        if (!d.span.has(span)) continue;
        switch (tree.nodeTag(node)) {
            .asm_simple, .@"asm" => try assembly.append(arena, span),
            else => try texts.append(arena, node),
        }
    }
    // The longest first of those that start together: a `++` chain stands for its parts.
    std.mem.sort(Ast.Node.Index, texts.items, tree, struct {
        fn before(t: Ast, a: Ast.Node.Index, b: Ast.Node.Index) bool {
            const x: Span = .of(t, a);
            const y: Span = .of(t, b);
            return if (x.first == y.first) x.last > y.last else x.first < y.first;
        }
    }.before);
    var done: Ast.TokenIndex = 0;
    each: for (texts.items) |node| {
        const span: Span = .of(tree, node);
        if (span.last <= done) continue;
        for (assembly.items) |a| if (a.has(span)) continue :each;
        done = span.last;
        var parts: std.ArrayList(Ast.Node.Index) = .empty;
        try joined(arena, tree, node, &parts);
        var from: usize = 0;
        while (from < parts.items.len) {
            var text: std.ArrayList(u8) = .empty;
            var to = from;
            while (to < parts.items.len and try append(arena, tree, parts.items[to], &text)) to += 1;
            if (isFile(text.items)) try out.append(arena, .{
                .source = d.source,
                .line = tree.tokenLocation(0, tree.firstToken(parts.items[from])).line + 1,
                .lines = lines(text.items),
            });
            from = to + 1;
        }
    }
}

/// The operands of a `++` chain in order, or the value itself.
fn joined(arena: Allocator, tree: Ast, node: Ast.Node.Index, out: *std.ArrayList(Ast.Node.Index)) !void {
    if (tree.nodeTag(node) != .array_cat) return out.append(arena, node);
    const sides = tree.nodeData(node).node_and_node;
    try joined(arena, tree, sides[0], out);
    try joined(arena, tree, sides[1], out);
}

/// `node`'s text added to `text`; false when it is not a string literal.
fn append(arena: Allocator, tree: Ast, node: Ast.Node.Index, text: *std.ArrayList(u8)) !bool {
    switch (tree.nodeTag(node)) {
        .string_literal => {
            const raw = tree.tokenSlice(tree.nodeMainToken(node));
            try text.appendSlice(arena, try std.zig.string_literal.parseAlloc(arena, raw));
        },
        .multiline_string_literal => {
            const span: Span = .of(tree, node);
            for (span.first..span.last + 1) |t| {
                if (t > span.first) try text.append(arena, '\n');
                try text.appendSlice(arena, std.mem.trimEnd(u8, tree.tokenSlice(@intCast(t))[2..], "\r\n"));
            }
        },
        else => return false,
    }
    return true;
}

fn isFile(text: []const u8) bool {
    const n = lines(text);
    const script = n > 1 and std.mem.startsWith(u8, text, "#!");
    return (n >= min_lines or script) and std.mem.findScalar(u8, text, '\r') == null and !isOutput(text);
}

fn lines(text: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| n += @intFromBool(std.mem.trim(u8, l, " \t\r").len > 0);
    return n;
}

fn isOutput(text: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |l| {
        const open = std.mem.findScalar(u8, l, '{') orelse return false;
        const close = std.mem.findScalarPos(u8, l, open, '}') orelse return false;
        if (close - open > 3) return false;
    }
    return true;
}

fn expectLines(sources: []const [:0]const u8, want: []const usize) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try inlineFiles(arena.allocator(), sources);
    var got: std.ArrayList(usize) = .empty;
    for (found) |f| try got.append(arena.allocator(), f.source * 100 + f.line);
    std.mem.sort(usize, got.items, {}, std.sort.asc(usize));
    try std.testing.expectEqualSlices(usize, want, got.items);
}

const five = "\"a\\nb\\nc\\nd\\ne\\n\"";

test "a file in a string is found however it is written, and wherever the program holds it" {
    try expectLines(&.{"pub fn main() void { use(unit); }\nconst unit =\n    \\\\[Unit]\n    \\\\a\n    \\\\b\n    \\\\c\n    \\\\d\n;\n"}, &.{3});
    try expectLines(&.{"pub fn main() void { use(\"a\\nb\\n\" ++ \"c\\nd\\ne\\n\"); }"}, &.{1});
    try expectLines(&.{"pub fn main() void { use(.{ .contents = " ++ five ++ " }); }"}, &.{1});
    try expectLines(&.{"pub fn main() void { use(name ++ " ++ five ++ " ++ name); }"}, &.{1});
    try expectLines(&.{"pub fn main() void { use(\"#!/bin/sh\\nexit\\n\"); }"}, &.{1});
}

test "short texts, network messages, output and assembly are not files" {
    try expectLines(&.{"pub fn main() void { use(\"a\\nb\\n\\n\\nc\\nd\\n\"); }"}, &.{});
    try expectLines(&.{"pub fn main() void { use(\"a\\r\\nb\\r\\nc\\r\\nd\\r\\ne\\r\\n\"); }"}, &.{});
    try expectLines(&.{"pub fn main() void { use(\"a {s}\\nb {d}\\nc {t}\\nd {s}\\ne {s}\\n\"); }"}, &.{});
    try expectLines(&.{"pub fn main() void { asm volatile (" ++ five ++ "); }"}, &.{});
}

test "a test's texts may stay, in a helper too, until the program uses the helper" {
    const helper = "const text = " ++ five ++ ";\nfn helper() void { use(text); }\n";
    try expectLines(&.{"pub fn main() void {}\n" ++ helper ++ "test { helper(); use(" ++ five ++ "); }"}, &.{});
    try expectLines(&.{"pub fn main() void { helper(); }\n" ++ helper}, &.{2});
    // In another file a name counts only after a `.`, when it is `pub`, and not as a field's.
    const other = "pub const text = " ++ five ++ ";\n";
    try expectLines(&.{ "pub fn main() void { use(text); }\nconst text = 1;\n", other }, &.{});
    try expectLines(&.{ "pub fn main() void { use(.{ .text = 1 }); }\n", other }, &.{});
    try expectLines(&.{ "pub fn main() void { use(other.text); }\n", other["pub ".len..] }, &.{});
    try expectLines(&.{ "pub fn main() void { use(other.text); }\n", other }, &.{101});
}
