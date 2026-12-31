//! A Dockerfile instruction's words, as BuildKit reads them (`frontend/dockerfile/shell` and
//! `parser`): split first, quotes and escapes kept, then each word expanded, so a variable's
//! value never makes two words of one, and a quote in it is text.

const std = @import("std");

const Allocator = std.mem.Allocator;

pub const Var = struct { name: []const u8, value: []const u8 };

/// The value of `name`, a later entry over an earlier one; null when it is not set.
pub fn lookup(vars: []const Var, name: []const u8) ?[]const u8 {
    var i = vars.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, vars[i].name, name)) return vars[i].value;
    }
    return null;
}

/// What Docker takes for whitespace between words.
pub const blank = " \t\r\x0b\x0c";

/// Splits at unquoted whitespace, each word with its quotes and escapes: ENV, LABEL and ARG.
pub fn split(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        i = std.mem.indexOfNonePos(u8, text, i, blank) orelse break;
        const start = i;
        var quote: u8 = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == '\\' and quote != '\'') {
                i += 1;
                if (i == text.len) break;
            } else if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '"' or c == '\'') {
                quote = c;
            } else if (std.mem.indexOfScalar(u8, blank, c) != null) break;
        }
        try out.append(arena, text[start..@min(i, text.len)]);
    }
    return out.items;
}

/// Splits at whitespace, quoted or not: FROM, and COPY, ADD and VOLUME outside their JSON form.
pub fn fields(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, blank);
    while (it.next()) |w| try out.append(arena, w);
    return out.items;
}

/// Takes the `--flag` at the start of `text` off it, its quotes and escapes removed; null when
/// there is none (a lone `--` ends them).
pub fn takeFlag(arena: Allocator, text: *[]const u8) Allocator.Error!?[]const u8 {
    const t = std.mem.trimStart(u8, text.*, blank);
    if (!std.mem.startsWith(u8, t, "--")) return null;
    var out: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        const c = t[i];
        if (c == '\\') {
            i += 1;
            if (i < t.len) try out.append(arena, t[i]);
        } else if (quote != 0) {
            if (c == quote) quote = 0 else try out.append(arena, c);
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (std.mem.indexOfScalar(u8, blank, c) != null) {
            break;
        } else try out.append(arena, c);
    }
    text.* = std.mem.trimStart(u8, t[@min(i, t.len)..], blank);
    return if (std.mem.eql(u8, out.items, "--")) null else out.items;
}

pub const Error = error{ OutOfMemory, BadWord };

const Quotes = enum {
    /// Removed, and what they hold is read as a shell's.
    removed,
    /// Text as any other: a heredoc's lines.
    kept,
};

/// What the expansions of one Dockerfile may still do, which its text alone does not bound:
/// `ENV A=$A$A` doubles, and `*` in a pattern is tried at every place.
pub const Work = struct {
    left: u64 = 1 << 26,
    /// Why a word was refused.
    why: []const u8 = "",

    pub fn spend(w: *Work, n: u64) error{BadWord}!void {
        w.left = std.math.sub(u64, w.left, n) catch {
            w.why = "the file's variables expand to too much";
            return error.BadWord;
        };
    }
};

/// `word` with its variables expanded (`$NAME`, `${NAME}`, and with `-`, `+`, `?`, `:-`, `:+`,
/// `:?`, `#`, `##`, `%`, `%%`, `/` and `//`), its escapes read, and its quotes removed. A form
/// Docker does not have is `error.BadWord`, with `work.why`.
pub fn expand(arena: Allocator, word: []const u8, vars: []const Var, quotes: Quotes, work: *Work) Error![]const u8 {
    var e: Expander = .{ .arena = arena, .text = word, .vars = vars, .quotes = quotes, .work = work };
    try work.spend(word.len);
    return e.until(null, .{});
}

const Expander = struct {
    arena: Allocator,
    text: []const u8,
    at: usize = 0,
    vars: []const Var,
    quotes: Quotes,
    work: *Work,
    depth: u32 = 0,

    const max_depth = 64;

    /// How a word that is a pattern, or a pattern's replacement, is read.
    const Escapes = struct {
        /// Escapes stay in the result, for the pattern to read.
        kept: bool = false,
        /// A backslash in quotes is doubled, as the pattern reads it once more.
        doubled: bool = false,
    };

    fn bad(e: *Expander, comptime fmt: []const u8, args: anytype) Error {
        e.work.why = try std.fmt.allocPrint(e.arena, fmt, args);
        return error.BadWord;
    }

    fn peek(e: *const Expander) ?u8 {
        return if (e.at < e.text.len) e.text[e.at] else null;
    }

    fn next(e: *Expander) ?u8 {
        const c = e.peek() orelse return null;
        e.at += 1;
        return c;
    }

    /// Reads up to `stop`, which is taken, or to the end when it is null.
    fn until(e: *Expander, stop: ?u8, esc: Escapes) Error![]const u8 {
        if (e.depth == max_depth) return e.bad("more than {d} substitutions in one another", .{max_depth});
        e.depth += 1;
        defer e.depth -= 1;
        var out: std.ArrayList(u8) = .empty;
        while (e.next()) |c| {
            if (c == stop) return out.items;
            if (c == '$') {
                try e.expansion(&out);
            } else if (c == '\'' and e.quotes == .removed) {
                try e.single(&out, esc);
            } else if (c == '"' and e.quotes == .removed) {
                try e.double(&out, esc);
            } else if (c == '\\') {
                if (esc.kept) try out.append(e.arena, c);
                try out.append(e.arena, e.next() orelse break);
            } else try out.append(e.arena, c);
        }
        if (stop) |s| return e.bad("syntax error: missing '{c}'", .{s});
        return out.items;
    }

    fn single(e: *Expander, out: *std.ArrayList(u8), esc: Escapes) Error!void {
        while (e.next()) |c| {
            if (c == '\'') return;
            if (c == '\\' and esc.doubled) try out.append(e.arena, c);
            try out.append(e.arena, c);
        }
        return e.bad("a single quote is never closed", .{});
    }

    fn double(e: *Expander, out: *std.ArrayList(u8), esc: Escapes) Error!void {
        while (e.next()) |c| {
            if (c == '"') return;
            if (c == '$') {
                try e.expansion(out);
                continue;
            }
            if (c != '\\') {
                try out.append(e.arena, c);
                continue;
            }
            const after = e.peek() orelse break;
            if (esc.kept) try out.append(e.arena, c);
            if (after == '"' or after == '$' or after == '\\') {
                try out.append(e.arena, after);
                e.at += 1;
            } else try out.append(e.arena, c);
        }
        return e.bad("a double quote is never closed", .{});
    }

    fn expansion(e: *Expander, out: *std.ArrayList(u8)) Error!void {
        const text = try e.dollar();
        try e.work.spend(text.len + e.vars.len);
        try out.appendSlice(e.arena, text);
    }

    /// What the `$` just read stands for.
    fn dollar(e: *Expander) Error![]const u8 {
        if (e.peek() != '{') {
            const n = try e.name();
            return if (n.len == 0) "$" else lookup(e.vars, n) orelse "";
        }
        e.at += 1;
        switch (e.peek() orelse return e.bad("syntax error: missing '}}'", .{})) {
            '{', '}', ':' => return e.bad("syntax error: bad substitution", .{}),
            else => {},
        }
        const n = try e.name();
        const value = lookup(e.vars, n);
        const op_at = e.at;
        var op = e.next() orelse return e.bad("syntax error: missing '}}'", .{});
        const colon = op == ':';
        if (colon) op = e.next() orelse return e.bad("syntax error: missing '}}'", .{});
        const given = value != null and !(colon and value.?.len == 0);
        switch (op) {
            '}' => if (!colon) return value orelse "",
            '-', '+', '?' => {
                const word = try e.until('}', .{});
                if (op == '+') return if (given) word else "";
                if (given) return value.?;
                if (op == '-') return word;
                const unset = if (value == null) "is not allowed to be unset" else "is not allowed to be empty";
                return e.bad("{s}: {s}", .{ n, if (word.len > 0) word else unset });
            },
            '#', '%' => if (!colon) {
                const pattern = try e.until('}', .{ .kept = true, .doubled = true });
                const longest = pattern.len > 0 and pattern[0] == op;
                return e.trimmed(value orelse "", pattern[@intFromBool(longest)..], op == '%', longest);
            },
            '/' => if (!colon) {
                const all = e.peek() == '/';
                if (all) e.at += 1;
                const pattern = try e.until('/', .{ .kept = true, .doubled = true });
                const with = try e.until('}', .{ .kept = true });
                return e.replaced(value orelse "", pattern, with, all);
            },
            else => {},
        }
        return e.bad("unsupported modifier ({s}) in substitution", .{e.text[op_at..e.at]});
    }

    /// The variable's name here: letters, digits and `_`; digits alone when it starts with one; or
    /// one of the shell's special parameters.
    fn name(e: *Expander) Error![]const u8 {
        const start = e.at;
        const first = e.peek() orelse return "";
        if (std.ascii.isDigit(first)) {
            while (e.peek()) |c| : (e.at += 1) if (!std.ascii.isDigit(c)) break;
            return e.text[start..e.at];
        }
        if (std.mem.indexOfScalar(u8, "@*#?-$!", first) != null) {
            e.at += 1;
            return e.text[start..e.at];
        }
        while (e.peek()) |c| : (e.at += 1) if (!std.ascii.isAlphanumeric(c) and c != '_') break;
        // A letter of another alphabet is part of the name to Docker, a symbol is not.
        if (e.peek()) |c| if (!std.ascii.isAscii(c))
            return e.bad("a variable's name next to `{s}`, which is not ASCII: write it as ${{NAME}}", .{e.text[e.at..]});
        return e.text[start..e.at];
    }

    /// `${v#pattern}` and `${v%pattern}`: `value` without what the pattern matches at its start,
    /// or at its end.
    fn trimmed(e: *Expander, value: []const u8, pattern: []const u8, at_end: bool, longest: bool) Error![]const u8 {
        const want = try e.glob(pattern);
        const have = try e.runes(value);
        if (at_end) {
            std.mem.reverse(Glob, want);
            std.mem.reverse(u21, have);
        }
        const n = try e.match(want, have, longest, try e.places(want)) orelse return value;
        const left = have[n..];
        if (at_end) std.mem.reverse(u21, left);
        return e.utf8(left);
    }

    /// `${v/pattern/with}`, the first match, and `${v//pattern/with}`, every one.
    fn replaced(e: *Expander, value: []const u8, pattern: []const u8, with: []const u8, all: bool) Error![]const u8 {
        // Docker reads a `$` left in it as a regular expression's group.
        if (all and std.mem.indexOfScalar(u8, with, '$') != null)
            return e.bad("a `$` in what ${{name//pattern/replacement}} puts in is not native yet", .{});
        const want = try e.glob(pattern);
        const have = try e.runes(value);
        const room = try e.places(want);
        var out: std.ArrayList(u8) = .empty;
        var done: usize = 0;
        var at: usize = 0;
        while (at <= have.len) {
            const n = try e.match(want, have[at..], true, room) orelse {
                at += 1;
                continue;
            };
            try out.appendSlice(e.arena, try e.utf8(have[done..at]));
            // Nothing matched right after a match is not another one.
            if (n > 0 or at == 0 or at > done) {
                try e.work.spend(with.len);
                try out.appendSlice(e.arena, with);
            }
            done = at + n;
            if (!all) break;
            at = if (n > 0) done else at + 1;
        }
        try out.appendSlice(e.arena, try e.utf8(have[@min(done, have.len)..]));
        return out.items;
    }

    const Glob = union(enum) { rune: u21, any, star };

    fn glob(e: *Expander, pattern: []const u8) Error![]Glob {
        const text = try e.runes(pattern);
        var out: std.ArrayList(Glob) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) switch (text[i]) {
            '*' => try out.append(e.arena, .star),
            '?' => try out.append(e.arena, .any),
            '\\' => {
                i += 1;
                if (i == text.len or std.mem.indexOfScalar(u21, &.{ '*', '?', '\\', '/', '}' }, text[i]) == null)
                    return e.bad("invalid pattern ({s}) in substitution: only * ? \\ / and }} are escaped in one", .{pattern});
                try out.append(e.arena, .{ .rune = text[i] });
            },
            else => |c| try out.append(e.arena, .{ .rune = c }),
        };
        return out.items;
    }

    fn places(e: *Expander, want: []const Glob) Error![]bool {
        return e.arena.alloc(bool, want.len + 1);
    }

    /// How much of the start of `have` the pattern matches, the most or the least; null for none.
    /// `*` and `?` stop at a line's end, as Docker's do. `at` is `places`' room: the places in the
    /// pattern the text so far can be at.
    fn match(e: *Expander, want: []const Glob, have: []const u21, longest: bool, at: []bool) Error!?usize {
        @memset(at, false);
        at[0] = true;
        for (want, 0..) |w, i| if (w == .star and at[i]) {
            at[i + 1] = true;
        };
        var found: ?usize = null;
        var n: usize = 0;
        while (true) : (n += 1) {
            try e.work.spend(at.len);
            if (at[want.len]) {
                found = n;
                if (!longest) return found;
            }
            if (n == have.len or std.mem.indexOfScalar(bool, at, true) == null) return found;
            const c = have[n];
            var i = want.len;
            at[want.len] = false;
            while (i > 0) {
                i -= 1;
                if (!at[i]) continue;
                at[i] = want[i] == .star and c != '\n';
                switch (want[i]) {
                    .star => {},
                    .any => at[i + 1] = at[i + 1] or c != '\n',
                    .rune => |r| at[i + 1] = at[i + 1] or c == r,
                }
            }
            for (want, 0..) |w, k| if (w == .star and at[k]) {
                at[k + 1] = true;
            };
        }
    }

    fn runes(e: *Expander, text: []const u8) Error![]u21 {
        const view = std.unicode.Utf8View.init(text) catch return e.bad("a pattern over text that is not UTF-8", .{});
        try e.work.spend(text.len * @sizeOf(u21));
        var out: std.ArrayList(u21) = .empty;
        var it = view.iterator();
        while (it.nextCodepoint()) |c| try out.append(e.arena, c);
        return out.items;
    }

    fn utf8(e: *Expander, text: []const u21) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (text) |c| {
            var buf: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buf) catch return e.bad("a pattern over text that is not UTF-8", .{});
            try out.appendSlice(e.arena, buf[0..n]);
        }
        return out.items;
    }
};
