//! The built-in checkout (fetched natively, `Backend.fetchCheckout`): the
//! log and refs it leaves as actions/checkout does.

const std = @import("std");
const job_mod = @import("../job.zig");
const Fetched = @import("../steps.zig").Fetched;
const shellQuote = @import("../steps.zig").shellQuote;
const jobWorkspace = @import("../steps.zig").jobWorkspace;

const Allocator = std.mem.Allocator;

// --- checkout resolution ---

/// Whether `s` is a full hexadecimal commit id: 40 digits (SHA-1) or 64 (SHA-256).
pub fn isSha(s: []const u8) bool {
    if (s.len != 40 and s.len != 64) return false;
    for (s) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// Makes the fetch's `git init` a SHA-256 repository. In the environment, not the script, which is
/// the step's key.
pub const sha256_env = "GIT_DEFAULT_HASH=sha256";

/// Whether `ref` can only be a SHA-256 repository's commit.
pub fn isSha256(ref: []const u8) bool {
    return ref.len == 64 and isSha(ref);
}

/// Whether git's message says the remote is a SHA-256 repository and the local one is not: a branch
/// or a tag does not tell which before the fetch.
pub fn remoteIsSha256(said: []const u8) bool {
    return std.mem.indexOf(u8, said, "mismatched algorithms: client sha1; server sha256") != null;
}

test "a commit id is 40 or 64 hexadecimal digits" {
    const t = std.testing;
    const a: [65]u8 = @splat('a');
    try t.expect(isSha(a[0..40]) and !isSha256(a[0..40]));
    try t.expect(isSha(a[0..64]) and isSha256(a[0..64]));
    for ([_]usize{ 0, 39, 41, 63, 65 }) |len| try t.expect(!isSha(a[0..len]));
    const g: [64]u8 = @splat('g');
    try t.expect(!isSha(&g));
}

/// The time checked-out files get: 2000-01-01 00:00 UTC (see `query`).
pub const mtime: i64 = 946684800;

/// Shell that gives everything under the working directory `mtime`, links themselves included. The
/// job's image may have no `find` (findutils is not in rockylinux:8), which GitHub does not need
/// there: then one `touch` a directory, by the names it holds.
pub const stamp_script = std.fmt.comptimePrint(
    \\if command -v find >/dev/null; then
    \\find . -exec touch -h -d @{[t]d} {{}} +
    \\else
    \\zr_stamp() {{
    \\touch -c -h -d @{[t]d} . ./* ./.[!.]* ./..?*
    \\for d in ./* ./.[!.]* ./..?*; do
    \\if [ -d "$d" ] && [ ! -L "$d" ]; then (cd "$d" && zr_stamp); fi
    \\done
    \\}}
    \\zr_stamp
    \\fi
    \\
, .{ .t = mtime });

/// The checkout step's log up to the commit: actions/checkout's folds ("Fetching the repository",
/// "Checking out the ref"), filled with what the built-in checkout did instead of git commands it
/// did not run. The script closes the last fold after setting up the refs.
pub fn log(arena: Allocator, f: Fetched) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(arena, try std.fmt.allocPrint(arena, "Syncing repository: {s}", .{f.repo}));
    try out.append(arena, "##[group]Fetching the repository");
    try out.append(
        arena,
        try std.fmt.allocPrint(arena, "Fetched {s} with {s} (the runner's " ++
            "built-in checkout replaces actions/checkout)", .{ f.url, f.fetched_with }),
    );
    const kind: []const u8 = if (isSha(f.want)) "Commit" else "Ref";
    try out.append(arena, try std.fmt.allocPrint(arena, "{s}: {s}", .{ kind, f.want }));
    if (f.depth == 0) {
        try out.append(arena, "Depth: full history");
    } else {
        try out.append(arena, try std.fmt.allocPrint(arena, "Depth: {d}", .{f.depth}));
    }
    try out.append(
        arena,
        try std.fmt.allocPrint(arena, "Tags: {s}", .{if (f.tags) "fetched" else "not fetched"}),
    );
    const sparse = f.sparse.len > 0;
    if (sparse and !f.sparse_unapplied)
        try out.append(arena, "Filter: blob:none (a file's content is fetched only if the " ++
            "sparse checkout has it)");
    try out.append(arena, "##[endgroup]");
    if (sparse) {
        try out.append(arena, "##[group]Setting up sparse checkout");
        if (f.sparse_unapplied) {
            try out.append(arena, "Not applied: the repository's tarball has the whole tree, " ++
                "as actions/checkout's download without git has");
        } else {
            try out.append(arena, if (f.sparse_cone)
                "Cone mode: the patterns are directories"
            else
                "Non-cone mode: the patterns are gitignore-style");
        }
        for (f.sparse) |p|
            try out.append(arena, try std.fmt.allocPrint(arena, "Pattern: {s}", .{p}));
        try out.append(arena, "##[endgroup]");
    }
    try out.append(arena, "##[group]Checking out the ref");
    try out.append(arena, try std.fmt.allocPrint(arena, "Into {s}", .{f.mount}));
    const ref = f.git_ref orelse {
        try out.append(
            arena,
            try std.fmt.allocPrint(arena, "HEAD is detached at {s}", .{f.ref_label}),
        );
        return out.items;
    };
    if (std.mem.startsWith(u8, ref, "refs/heads/")) {
        const b = ref["refs/heads/".len..];
        try out.append(
            arena,
            try std.fmt.allocPrint(arena, "Switched to a new branch '{s}'", .{b}),
        );
        try out.append(
            arena,
            try std.fmt.allocPrint(arena, "branch '{s}' set up to track 'origin/{s}'.", .{ b, b }),
        );
    } else if (std.mem.startsWith(u8, ref, "refs/pull/")) {
        const pull = ref["refs/pull/".len..];
        try out.append(arena, try std.fmt.allocPrint(arena, "HEAD is detached at " ++
            "refs/remotes/pull/{s}", .{pull}));
    } else if (std.mem.startsWith(u8, ref, "refs/")) {
        try out.append(arena, try std.fmt.allocPrint(arena, "HEAD is detached at {s}", .{ref}));
    } else {
        try out.append(
            arena,
            try std.fmt.allocPrint(arena, "HEAD is detached at origin/{s}", .{ref}),
        );
    }
    return out.items;
}

/// Shell lines that give a fetched tree the refs actions/checkout leaves: a tree fetched by its
/// commit has a detached HEAD and no refs at all. Without a ref at HEAD, a later `git fetch` in
/// the job cannot tell the server what it already has and downloads the whole tree again.
/// refs/heads/B
/// -> refs/remotes/origin/B and a local branch B tracking it, checked out refs/pull/N/merge   ->
/// refs/remotes/pull/N/merge (detached), likewise refs/pull/N/head refs/tags/T         ->
/// refs/tags/T (detached) other refs/...      -> the same ref (detached) a bare name         ->
/// refs/remotes/origin/<name> (detached) Failures are ignored (an image without git, say): the
/// checkout itself is already done.
pub fn refCommands(arena: Allocator, mount: []const u8, ref: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("if command -v git >/dev/null 2>&1; then ( cd ");
    try shellQuote(w, mount);
    try w.writeAll(" && g() { git -c safe.directory='*' \"$@\"; }");
    if (std.mem.startsWith(u8, ref, "refs/heads/")) {
        const branch = ref["refs/heads/".len..];
        const items = [_][2][]const u8{
            .{ "update-ref", try std.fmt.allocPrint(arena, "refs/remotes/origin/{s}", .{branch}) },
            .{ "update-ref", ref },
        };
        for (items) |it| {
            try w.print(" && g {s} ", .{it[0]});
            try shellQuote(w, it[1]);
            try w.writeAll(" HEAD");
        }
        try w.writeAll(" && g symbolic-ref HEAD ");
        try shellQuote(w, ref);
        try w.writeAll(" && g config ");
        try shellQuote(w, try std.fmt.allocPrint(arena, "branch.{s}.remote", .{branch}));
        try w.writeAll(" origin && g config ");
        try shellQuote(w, try std.fmt.allocPrint(arena, "branch.{s}.merge", .{branch}));
        try w.writeByte(' ');
        try shellQuote(w, ref);
    } else {
        const target = if (std.mem.startsWith(u8, ref, "refs/pull/"))
            try std.fmt.allocPrint(arena, "refs/remotes/pull/{s}", .{ref["refs/pull/".len..]})
        else if (std.mem.startsWith(u8, ref, "refs/"))
            ref
        else
            try std.fmt.allocPrint(arena, "refs/remotes/origin/{s}", .{ref});
        try w.writeAll(" && g update-ref ");
        try shellQuote(w, target);
        try w.writeAll(" HEAD");
    }
    try w.writeAll(" ) >/dev/null 2>&1 || true; fi\n");
    return aw.written();
}

/// The fetch's lines for a sparse checkout, between the fetch and the checkout, as
/// actions/checkout orders them: the patterns set (`git sparse-checkout set`, cone or not), so
/// the checkout writes only what they cover. The patterns go in on stdin, so one that starts with
/// `-` is never read as an option. Nothing for the whole tree. The fetch's script is its step's
/// key (`Backend.fetchCheckout`), so a sparse checkout and a full one, or two with other patterns
/// or another mode, never replay one another.
pub fn sparseCommands(w: *std.Io.Writer, patterns: []const []const u8, cone: bool) !void {
    if (patterns.len == 0) return;
    try w.writeAll("printf '%s\\n'");
    for (patterns) |p| {
        try w.writeByte(' ');
        try shellQuote(w, p);
    }
    try w.print(" | git sparse-checkout set --{s} --stdin\n", .{if (cone) "cone" else "no-cone"});
}

/// Whether git's message reads like a refused or missing credential, which the checkout then
/// explains.
pub fn looksLikeAuthFailure(text: []const u8) bool {
    const needles = [_][]const u8{
        "not found",
        "authentication",
        "Authentication",
        "denied",
        "403",
        "401",
        "could not read Username",
    };
    for (needles) |n| if (std.mem.indexOf(u8, text, n) != null) return true;
    return false;
}

/// What a checkout fetches and where it goes, before anything is fetched: the `Fetched` with its
/// result still to be set. Shared with the native backend's checkout (`Backend.fetchCheckout`).
pub fn describe(arena: Allocator, job: job_mod.Job, co: job_mod.Checkout) !Fetched {
    const repo = co.repository orelse job.github.repository;
    const ws = try jobWorkspace(arena, job);
    const mount = if (co.path) |pth|
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ ws, std.mem.trim(u8, pth, "/") })
    else
        ws;
    const want = co.ref orelse (if (co.repository == null) job.github.sha else "HEAD");
    const label = if (isSha(want)) want[0..7] else want;
    const git_ref = gitRef(co, job);
    return .{
        .result = .{ .failed = "" },
        .repo = repo,
        .ref_label = label,
        .mount = mount,
        .git_ref = git_ref,
        .url = try std.fmt.allocPrint(
            arena,
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, job.github.server_url, "/"), repo },
        ),
        .want = want,
        .depth = co.fetch_depth,
        .tags = co.fetch_tags,
        .sparse = co.sparse,
        .sparse_cone = co.sparse_cone,
    };
}

/// The ref the checkout is named by (`git_ref`): the one asked for unless it is a commit, else for
/// the workflow's own repository the ref that triggered the run, as actions/checkout does.
fn gitRef(co: job_mod.Checkout, job: job_mod.Job) ?[]const u8 {
    if (co.ref) |r| return if (isSha(r)) null else r;
    if (co.repository == null and job.github.ref.len > 0) return job.github.ref;
    return null;
}

test "the checkout log names the ref as the checkout leaves it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const base: Fetched = .{ .result = .{ .dir = "D" }, .repo = "o/r", .ref_label = "abc1234", .mount = "/github/workspace", .url = "https://github.com/o/r", .want = "refs/pull/7/merge", .depth = 0 };
    const cases = [_]struct { ref: ?[]const u8, want: []const u8 }{
        .{ .ref = "refs/heads/main", .want = "branch 'main' set up to track 'origin/main'." },
        .{ .ref = "refs/pull/7/merge", .want = "HEAD is detached at refs/remotes/pull/7/merge" },
        .{ .ref = "v1", .want = "HEAD is detached at origin/v1" },
        .{ .ref = "refs/tags/v1", .want = "HEAD is detached at refs/tags/v1" },
        .{ .ref = null, .want = "HEAD is detached at abc1234" },
    };
    for (cases) |c| {
        var f = base;
        f.git_ref = c.ref;
        const lines = try log(arena, f);
        try std.testing.expectEqualStrings(c.want, lines[lines.len - 1]);
        try std.testing.expectEqualStrings("Depth: full history", lines[4]);
        try std.testing.expectEqualStrings("Ref: refs/pull/7/merge", lines[3]);
    }
}

test "a checkout gets the refs actions/checkout leaves" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const branch = try refCommands(ar, "/github/workspace", "refs/heads/main");
    try std.testing.expect(std.mem.indexOf(u8, branch, "g update-ref 'refs/remotes/origin/main' HEAD && g update-ref 'refs/heads/main' HEAD && g symbolic-ref HEAD 'refs/heads/main' && g config 'branch.main.remote' origin && g config 'branch.main.merge' 'refs/heads/main'") != null);
    try std.testing.expect(std.mem.indexOf(u8, try refCommands(ar, "/w", "refs/pull/36/merge"), "g update-ref 'refs/remotes/pull/36/merge' HEAD )") != null);
    try std.testing.expect(std.mem.indexOf(u8, try refCommands(ar, "/w", "refs/tags/v1"), "g update-ref 'refs/tags/v1' HEAD )") != null);
    try std.testing.expect(std.mem.indexOf(u8, try refCommands(ar, "/w", "release"), "g update-ref 'refs/remotes/origin/release' HEAD )") != null);
    // Never fails the step, and only runs where git exists.
    try std.testing.expect(std.mem.startsWith(u8, branch, "if command -v git >/dev/null 2>&1; then ( cd '/github/workspace' && "));
    try std.testing.expect(std.mem.endsWith(u8, branch, ") >/dev/null 2>&1 || true; fi\n"));
}

test "a sparse checkout's patterns are set before the checkout, and change the fetch's script" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const cases = [_]struct { patterns: []const []const u8, cone: bool, want: []const u8 }{
        .{ .patterns = &.{}, .cone = true, .want = "" },
        .{ .patterns = &.{ "src", "it's" }, .cone = true, .want = "printf '%s\\n' 'src' 'it'\\''s' | git sparse-checkout set --cone --stdin\n" },
        .{ .patterns = &.{"-x.md"}, .cone = false, .want = "printf '%s\\n' '-x.md' | git sparse-checkout set --no-cone --stdin\n" },
    };
    for (cases) |c| {
        var aw: std.Io.Writer.Allocating = .init(ar);
        try sparseCommands(&aw.writer, c.patterns, c.cone);
        try std.testing.expectEqualStrings(c.want, aw.written());
    }
}

test "the checkout log folds the sparse patterns between the fetch and the checkout" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var f: Fetched = .{ .result = .{ .dir = "D" }, .repo = "o/r", .ref_label = "main", .mount = "/w", .url = "u", .want = "main", .sparse = &.{ "src", "docs" } };
    const lines = try log(arena, f);
    const at = for (lines, 0..) |l, i| (if (std.mem.eql(u8, l, "##[group]Setting up sparse checkout")) break i) else return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Filter: blob:none (a file's content is fetched only if the sparse checkout has it)", lines[at - 2]);
    try std.testing.expectEqualStrings("Cone mode: the patterns are directories", lines[at + 1]);
    try std.testing.expectEqualStrings("Pattern: docs", lines[at + 3]);
    try std.testing.expectEqualStrings("##[group]Checking out the ref", lines[at + 5]);
    f.sparse_cone = false;
    try std.testing.expectEqualStrings("Non-cone mode: the patterns are gitignore-style", (try log(arena, f))[at + 1]);
    // The tarball's tree is whole, and the log says so; nothing was filtered.
    f.sparse_unapplied = true;
    const whole = try log(arena, f);
    try std.testing.expect(std.mem.startsWith(u8, whole[at], "Not applied: the repository's tarball"));
    for (whole) |l| try std.testing.expect(!std.mem.startsWith(u8, l, "Filter:"));
    // A checkout of the whole tree has neither.
    f.sparse = &.{};
    for (try log(arena, f)) |l| try std.testing.expect(std.mem.indexOf(u8, l, "sparse") == null and !std.mem.startsWith(u8, l, "Filter:"));
}
