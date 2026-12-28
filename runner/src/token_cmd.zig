//! `zig-runner token` (#949): a runner registration token, made from the command line with the
//! credential the runner's settings already hold, so a new machine needs no visit to the forge's
//! website. Printed alone on stdout, or with `--write=FILE` set in an env file and never printed.
//!
//! - GitHub: `POST /repos/{owner}/{repo}/actions/runners/registration-token` (or
//!   `/orgs/{org}/...`) with `GH_TOKEN` or the App's installation token, as the runner's own runner
//!   management sends them (`jitconfig.manage`); 201 `{"token", "expires_at"}`, an hour's worth.
//!   The scope is `GH_SCOPE`'s unless `--scope` names another.
//! - Gitea and Forgejo: `/api/v1/<scope>/actions/runners/registration-token` with
//!   `RUNNER_GITEA_API_TOKEN`, an access token of an owner or admin of the scope. Gitea 28 makes one
//!   on POST (a GET is 404: the path is taken for a runner's id), the same token each time until it
//!   is reset; Forgejo 16 on GET (a POST is 405), a new one each time. Each is asked its own way
//!   first and the other way after a 404 or 405, for a version that moved. Forgejo 16 marks the GET
//!   deprecated, for `POST .../actions/runners`, which registers a runner outright: what a runner
//!   that registers itself uses there (`createForgejo`, `gitea/poller.zig`), not the command.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const broker = @import("github/broker.zig");
const jitconfig = @import("github/jitconfig.zig");
const env_file = @import("env_file.zig");

pub const command = "token";

/// The env file setting `--write` sets: the forges' registration token, which the runner reads
/// until it has registered (`RUNNER_GITEA_REGISTRATION_TOKEN`).
pub const forge_setting = "RUNNER_GITEA_REGISTRATION_TOKEN";

pub const usage =
    \\Usage: zig-runner token [--env-file=PATH] [--scope=SCOPE] [--write=FILE]
    \\
    \\Makes a runner registration token with the credential the runner's settings hold
    \\(the environment, or --env-file) and prints it alone on stdout.
    \\
    \\  --env-file=PATH  read the settings from an env file, as the runner does
    \\  --scope=SCOPE    where the token registers runners:
    \\                     GitHub: repo:<owner>/<name> or org:<name> (default GH_SCOPE)
    \\                     Gitea, Forgejo: repo:<owner>/<name>, org:<name>, user or admin
    \\  --write=FILE     set RUNNER_GITEA_REGISTRATION_TOKEN in the env file FILE (written
    \\                   anew with mode 0600, its other lines kept) instead of printing it
    \\
    \\GitHub uses GH_TOKEN or the GitHub App (GH_APP_*). Gitea and Forgejo use
    \\RUNNER_GITEA_API_TOKEN, an access token of an owner or admin of the scope (Gitea:
    \\write:repository, write:organization, write:user or write:admin to match).
    \\See docs/OPERATIONS.md, "Making a registration token".
    \\
;

pub const Options = struct {
    scope: ?[]const u8 = null,
    write: ?[]const u8 = null,
    help: bool = false,
};

const ArgError = error{ UnknownFlag, MissingFlagValue };

/// The command's flags, `args` being what follows `token`. `--env-file` is read before (as the
/// runner reads it, `main.readEnvFile`) and passed over here.
pub fn parseArgs(args: []const [:0]const u8) ArgError!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            o.help = true;
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "--")) return error.UnknownFlag;
        var key = arg[2..];
        var val: []const u8 = undefined;
        if (std.mem.indexOfScalar(u8, key, '=')) |eq| {
            val = key[eq + 1 ..];
            key = key[0..eq];
        } else {
            i += 1;
            if (i >= args.len) return error.MissingFlagValue;
            val = args[i];
        }
        if (std.mem.eql(u8, key, "scope")) {
            o.scope = val;
        } else if (std.mem.eql(u8, key, "write")) {
            o.write = val;
        } else if (!std.mem.eql(u8, key, "env-file")) return error.UnknownFlag;
    }
    return o;
}

/// `--scope` for GitHub as `GH_SCOPE` writes it: `repo:<owner>/<name>` is `<owner>/<name>`, and
/// `org:<name>` stays (`config.Scope.parse`).
pub fn githubScope(scope: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, scope, "repo:")) scope["repo:".len..] else scope;
}

/// Why the instance or GitHub would not make one: its status and message (never the token).
pub const Failure = struct {
    status: std.http.Status = .ok,
    message: []const u8 = "",
};

/// A registration token for `cfg.scope` on GitHub, with `GH_TOKEN` or the App (`cfg.app_auth`).
pub fn mintGithub(arena: Allocator, io: std.Io, cfg: *const Config, failure: *Failure) !Token {
    const url = try std.fmt.allocPrint(arena, "{s}/registration-token", .{try jitconfig.runnersUrl(arena, cfg)});
    var refusal: jitconfig.Refusal = .{};
    const r = jitconfig.manage(arena, io, cfg, .POST, url, &refusal) catch |e| {
        failure.* = .{ .status = refusal.status, .message = refusal.message };
        return e;
    };
    if (r.status.class() != .success) {
        failure.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
        return error.Refused;
    }
    return parseToken(arena, r.body);
}

/// A registration token for `scope` (`Config.validForgejoJobPick`'s form) on the instance
/// `cfg.gitea_url`, with `cfg.gitea_api_token`.
pub fn mintForge(arena: Allocator, io: std.Io, cfg: *const Config, scope: []const u8, failure: *Failure) !Token {
    const url = try std.fmt.allocPrint(arena, "{s}/api/v1/{s}/actions/runners/registration-token", .{
        std.mem.trimEnd(u8, cfg.gitea_url, "/"), try scopePath(arena, scope),
    });
    // Each forge's own way first (Forgejo GET, Gitea POST), the other after a 404 or 405.
    const ways: [2]std.http.Method = if (cfg.platform == .forgejo) .{ .GET, .POST } else .{ .POST, .GET };
    var r: broker.Response = undefined;
    for (ways) |method| {
        r = try broker.request(arena, io, method, url, null, .{
            .token = cfg.gitea_api_token,
            // Gitea's POST answers the token it has until it is reset, Forgejo's GET a new one
            // (the one before still good): either asked twice is no harm.
            .resend = .once_more,
        });
        if (r.status != .not_found and r.status != .method_not_allowed) break;
    }
    if (r.status.class() != .success) {
        failure.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
        return error.Refused;
    }
    return parseToken(arena, r.body);
}

/// A runner's credentials, as Forgejo answers them for one it created.
pub const Created = struct { id: i64, uuid: []const u8, token: []const u8 };

/// Registers the runner `name` in `scope` on a Forgejo instance with `cfg.gitea_api_token` alone
/// (#952): `POST .../actions/runners`, seen on 16.0. Null when the instance has no such call (404,
/// 405), or no such scope: `mintForge` then says which. Its labels are for the runner to declare.
pub fn createForgejo(arena: Allocator, io: std.Io, cfg: *const Config, scope: []const u8, name: []const u8, failure: *Failure) !?Created {
    const url = try std.fmt.allocPrint(arena, "{s}/api/v1/{s}/actions/runners", .{
        std.mem.trimEnd(u8, cfg.gitea_url, "/"), try scopePath(arena, scope),
    });
    const body = try std.json.Stringify.valueAlloc(arena, .{ .name = name }, .{});
    // Never twice: each one answered makes a runner.
    const r = try broker.request(arena, io, .POST, url, body, .{ .token = cfg.gitea_api_token, .resend = .never });
    if (r.status == .not_found or r.status == .method_not_allowed) return null;
    if (r.status.class() != .success) {
        failure.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
        return error.Refused;
    }
    const c = std.json.parseFromSliceLeaky(Created, arena, r.body, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadResponse;
    if (c.uuid.len == 0 or c.token.len == 0) return error.BadResponse;
    return c;
}

pub const Token = struct {
    token: []const u8,
    /// GitHub's, as it sent it (RFC 3339); empty from Gitea and Forgejo, whose tokens do not expire.
    expires_at: []const u8 = "",
};

fn parseToken(arena: Allocator, body: []const u8) error{ BadResponse, OutOfMemory }!Token {
    const t = std.json.parseFromSliceLeaky(Token, arena, body, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.BadResponse;
    if (t.token.len == 0) return error.BadResponse;
    // It goes into an env file's line as it is: nothing that would need quoting.
    for (t.token) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return error.BadResponse;
    return t;
}

/// The path under `/api/v1/` of `scope`'s runners: `user`, `admin`, `orgs/<name>` or
/// `repos/<owner>/<name>`.
pub fn scopePath(arena: Allocator, scope: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, scope, "user") or std.mem.eql(u8, scope, "admin")) return scope;
    if (std.mem.startsWith(u8, scope, "org:")) return std.fmt.allocPrint(arena, "orgs/{s}", .{scope["org:".len..]});
    return std.fmt.allocPrint(arena, "repos/{s}", .{scope["repo:".len..]});
}

const WriteError = error{ NotSimple, Unchanged };

/// `text`, an env file's, with `name` set to `value` (a token: nothing to quote). Every line that
/// assigns `name` is that assignment now, and with none it is added at the end; every other line
/// stays as it was. A line of `name` whose value goes on past it (a backslash or a quote that
/// is not closed on the line) is `error.NotSimple`: left for the operator to edit. The text is
/// read back, as the runner reads it, to be sure: `name` must be `value` and every other setting
/// what it was, else `error.Unchanged`.
fn setInEnvFile(arena: Allocator, text: []const u8, name: []const u8, value: []const u8) (WriteError || Allocator.Error)![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var found = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    // Whether the line before went on to this one (a comment or value ending in a backslash).
    var continued = false;
    while (lines.next()) |line| {
        if (!first) try out.append(arena, '\n');
        first = false;
        const was_continued = continued;
        continued = std.mem.endsWith(u8, std.mem.trimEnd(u8, line, "\r"), "\\");
        if (!was_continued and assigns(line, name)) {
            if (continued or !closed(line)) return error.NotSimple;
            try out.print(arena, "{s}={s}", .{ name, value });
            found = true;
            continue;
        }
        try out.appendSlice(arena, line);
    }
    if (!found) {
        if (text.len > 0 and !std.mem.endsWith(u8, text, "\n")) try out.append(arena, '\n');
        try out.print(arena, "{s}={s}\n", .{ name, value });
    }
    const result = out.items;
    try readsBack(arena, text, result, name, value);
    return result;
}

/// Whether `line` assigns `name`: `name`, spaces, `=`, after any leading spaces.
fn assigns(line: []const u8, name: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    if (!std.mem.startsWith(u8, t, name)) return false;
    const rest = std.mem.trimStart(u8, t[name.len..], " \t");
    return rest.len > 0 and rest[0] == '=';
}

/// Whether every quote the line's value opens is closed on it.
fn closed(line: []const u8) bool {
    var quote: ?u8 = null;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (quote) |q| {
            if (q == '"' and c == '\\') {
                i += 1;
            } else if (c == q) quote = null;
        } else if (c == '\'' or c == '"') quote = c;
    }
    return quote == null;
}

fn readsBack(arena: Allocator, before: []const u8, after: []const u8, name: []const u8, value: []const u8) (WriteError || Allocator.Error)!void {
    const a = try env_file.parse(arena, before);
    const b = try env_file.parse(arena, after);
    if (!std.mem.eql(u8, lastOf(b.assignments, name) orelse "", value)) return error.Unchanged;
    var others_a: std.ArrayList(env_file.Assignment) = .empty;
    var others_b: std.ArrayList(env_file.Assignment) = .empty;
    for (a.assignments) |x| if (!std.mem.eql(u8, x.name, name)) try others_a.append(arena, x);
    for (b.assignments) |x| if (!std.mem.eql(u8, x.name, name)) try others_b.append(arena, x);
    if (others_a.items.len != others_b.items.len) return error.Unchanged;
    for (others_a.items, others_b.items) |x, y|
        if (!std.mem.eql(u8, x.name, y.name) or !std.mem.eql(u8, x.value, y.value)) return error.Unchanged;
}

fn lastOf(list: []const env_file.Assignment, name: []const u8) ?[]const u8 {
    var v: ?[]const u8 = null;
    for (list) |x| if (std.mem.eql(u8, x.name, name)) {
        v = x.value;
    };
    return v;
}

/// `setInEnvFile` on the file at `path` (missing: made), written to a new file beside it with
/// mode 0600 and renamed over it, so a reader never sees half of it and the token is never
/// readable by another user, whatever the file's mode was.
pub fn writeEnvFile(arena: Allocator, io: std.Io, path: []const u8, name: []const u8, value: []const u8) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    const updated = try setInEnvFile(arena, text, name, value);
    var dir = try std.Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{});
    defer dir.close(io);
    const base = std.fs.path.basename(path);
    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    const tmp = try std.fmt.allocPrint(arena, ".{s}.{x}.tmp", .{ base, suffix });
    // Created, never opened: nothing already at the name is written through.
    var f = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer dir.deleteFile(io, tmp) catch |e| std.log.debug("token: {s} not removed: {t}", .{ tmp, e });
    {
        defer f.close(io);
        try f.writeStreamingAll(io, updated);
    }
    try dir.rename(tmp, dir, base, io);
}

const testing = std.testing;

test "token's flags: scope and write, the env file passed over, anything else refused" {
    const o = try parseArgs(&.{ "--scope", "org:acme", "--env-file=/etc/zr.env", "--write=/etc/zr.env" });
    try testing.expectEqualStrings("org:acme", o.scope.?);
    try testing.expectEqualStrings("/etc/zr.env", o.write.?);
    try testing.expect((try parseArgs(&.{"--help"})).help);
    try testing.expectError(error.UnknownFlag, parseArgs(&.{"--token=x"}));
    try testing.expectError(error.UnknownFlag, parseArgs(&.{"org:acme"}));
    try testing.expectError(error.MissingFlagValue, parseArgs(&.{"--scope"}));
    try testing.expectEqualStrings("o/r", githubScope("repo:o/r"));
    try testing.expectEqualStrings("org:acme", githubScope("org:acme"));
}

test "a registration token is set in an env file, every other line as it was" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const name = forge_setting;
    // Replaced where it was, and the comment naming it left alone.
    try testing.expectEqualStrings(
        "# RUNNER_GITEA_REGISTRATION_TOKEN= from the instance\nRUNNER_GITEA_URL=https://g.example\n" ++
            "RUNNER_GITEA_REGISTRATION_TOKEN=new1\nRUNNER_LABELS='a b'\n",
        try setInEnvFile(arena, "# RUNNER_GITEA_REGISTRATION_TOKEN= from the instance\n" ++
            "RUNNER_GITEA_URL=https://g.example\n  RUNNER_GITEA_REGISTRATION_TOKEN = 'old'\n" ++
            "RUNNER_LABELS='a b'\n", name, "new1"),
    );
    // Added at the end, a newline put before it when the file had none.
    try testing.expectEqualStrings(
        "RUNNER_GITEA_URL=https://g.example\nRUNNER_GITEA_REGISTRATION_TOKEN=new1\n",
        try setInEnvFile(arena, "RUNNER_GITEA_URL=https://g.example", name, "new1"),
    );
    try testing.expectEqualStrings("RUNNER_GITEA_REGISTRATION_TOKEN=new1\n", try setInEnvFile(arena, "", name, "new1"));
    // Each assignment of it is the new one (a later line wins), none left with the old token.
    try testing.expectEqualStrings(
        "RUNNER_GITEA_REGISTRATION_TOKEN=new1\nX=1\nRUNNER_GITEA_REGISTRATION_TOKEN=new1\n",
        try setInEnvFile(arena, "RUNNER_GITEA_REGISTRATION_TOKEN=a\nX=1\nRUNNER_GITEA_REGISTRATION_TOKEN=b\n", name, "new1"),
    );
    // A name it only starts with is another setting.
    try testing.expectEqualStrings(
        "RUNNER_GITEA_REGISTRATION_TOKEN_OLD=a\nRUNNER_GITEA_REGISTRATION_TOKEN=new1\n",
        try setInEnvFile(arena, "RUNNER_GITEA_REGISTRATION_TOKEN_OLD=a\n", name, "new1"),
    );
    // A value that goes on past its line is the operator's to edit.
    try testing.expectError(error.NotSimple, setInEnvFile(arena, "RUNNER_GITEA_REGISTRATION_TOKEN=a\\\nb\n", name, "new1"));
    try testing.expectError(error.NotSimple, setInEnvFile(arena, "RUNNER_GITEA_REGISTRATION_TOKEN=\"a\nb\"\n", name, "new1"));
    // A line that only looks like it, inside another's value that goes on, is that value's.
    try testing.expectError(error.Unchanged, setInEnvFile(arena, "X=\"a\nRUNNER_GITEA_REGISTRATION_TOKEN=b\n\"\n", name, "new1"));
}

test "the env file is written anew with mode 0600, its other settings kept" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fs.path.join(arena, &.{ dir, "runner.env" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "RUNNER_GITEA_URL=https://g.example\n", .flags = .{ .permissions = .fromMode(0o644) } });
    try writeEnvFile(arena, io, path, forge_setting, "tok1");
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4096));
    try testing.expectEqualStrings("RUNNER_GITEA_URL=https://g.example\nRUNNER_GITEA_REGISTRATION_TOKEN=tok1\n", text);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    try testing.expectEqual(@as(u32, 0o600), @as(u32, st.permissions.toMode()) & 0o777);
    // A missing file is made.
    const fresh = try std.fs.path.join(arena, &.{ dir, "new.env" });
    try writeEnvFile(arena, io, fresh, forge_setting, "tok2");
    try testing.expectEqualStrings("RUNNER_GITEA_REGISTRATION_TOKEN=tok2\n", try std.Io.Dir.cwd().readFileAlloc(io, fresh, arena, .limited(4096)));
}

test "a token with anything an env file line would need quoted is not taken" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    try testing.expectEqualStrings("AbC_1-2", (try parseToken(a.allocator(), "{\"token\":\"AbC_1-2\",\"expires_at\":\"2030\"}")).token);
    try testing.expectError(error.BadResponse, parseToken(a.allocator(), "{\"token\":\"a b\"}"));
    try testing.expectError(error.BadResponse, parseToken(a.allocator(), "{\"token\":\"\"}"));
    try testing.expectError(error.BadResponse, parseToken(a.allocator(), "not json"));
}

test "the scope's path under the forge's API" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    try testing.expectEqualStrings("repos/o/r", try scopePath(a.allocator(), "repo:o/r"));
    try testing.expectEqualStrings("orgs/acme", try scopePath(a.allocator(), "org:acme"));
    try testing.expectEqualStrings("user", try scopePath(a.allocator(), "user"));
    try testing.expectEqualStrings("admin", try scopePath(a.allocator(), "admin"));
}

test "on GitHub, the registration token is made for the scope with the runner's token" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var buf: [64]u8 = undefined;
    const cfg: Config = .{
        .gh_token = "ghp_test",
        .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
        .github_api = try arena.dupe(u8, server.url(&buf, "127.0.0.1", "")),
    };
    var failure: Failure = .{};
    const t = try mintGithub(arena, testing.io, &cfg, &failure);
    try testing.expectEqualStrings("AREGTOKEN", t.token);
    try testing.expectEqualStrings("2030-01-01T00:00:00Z", t.expires_at);
    try testing.expectEqual(@as(u32, 1), server.scale.registrations);
}

fn forgeConfig(arena: Allocator, server: *const @import("testing/gitea_testserver.zig").Server, platform: config_mod.Platform) !Config {
    var buf: [64]u8 = undefined;
    return .{
        .gh_token = "",
        .scope = .{ .org = "gitea" },
        .platform = platform,
        .gitea_url = try arena.dupe(u8, server.url(&buf)),
        .gitea_api_token = "api-tok",
    };
}

test "Forgejo makes the registration token on GET, Gitea on POST, each with the API token (#949)" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/gitea_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const path = "orgs/acme/actions/runners/registration-token";
    try server.reply(path, "200 OK", "{\"token\":\"forgejo-reg\"}");
    try server.reply(path, "200 OK", "{\"token\":\"gitea-reg\"}");
    var failure: Failure = .{};
    const fj = try forgeConfig(arena, &server, .forgejo);
    try testing.expectEqualStrings("forgejo-reg", (try mintForge(arena, testing.io, &fj, "org:acme", &failure)).token);
    const gt = try forgeConfig(arena, &server, .gitea);
    try testing.expectEqualStrings("gitea-reg", (try mintForge(arena, testing.io, &gt, "org:acme", &failure)).token);
    try testing.expectEqual(@as(usize, 2), server.count(path));
    try testing.expectEqualStrings("GET", server.nth(path, 0).verb);
    try testing.expectEqualStrings("POST", server.nth(path, 1).verb);
    try testing.expectEqualStrings("Bearer api-tok", server.nth(path, 1).authorization);
}

test "a forge that moved the registration token to the other method is asked that way after a 404 or 405" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/gitea_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const path = "repos/o/r/actions/runners/registration-token";
    // Gitea 28's answer to a GET there (the path read as a runner's id), then Forgejo's to a POST.
    try server.reply(path, "404 Not Found", "{\"message\":\"runner with id 0: resource does not exist\"}");
    try server.reply(path, "200 OK", "{\"token\":\"by-post\"}");
    try server.reply(path, "405 Method Not Allowed", "");
    try server.reply(path, "200 OK", "{\"token\":\"by-get\"}");
    var failure: Failure = .{};
    const fj = try forgeConfig(arena, &server, .forgejo);
    try testing.expectEqualStrings("by-post", (try mintForge(arena, testing.io, &fj, "repo:o/r", &failure)).token);
    const gt = try forgeConfig(arena, &server, .gitea);
    try testing.expectEqualStrings("by-get", (try mintForge(arena, testing.io, &gt, "repo:o/r", &failure)).token);
    const verbs = [_][]const u8{ "GET", "POST", "POST", "GET" };
    for (verbs, 0..) |v, i| try testing.expectEqualStrings(v, server.nth(path, i).verb);
}

test "a token the forge refuses for the scope is said with the forge's status and message, and no token" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/gitea_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    try server.reply("admin/actions/runners/registration-token", "403 Forbidden", "{\"message\":\"token does not have at least one of required scope(s): [write:admin]\"}");
    var failure: Failure = .{};
    const gt = try forgeConfig(arena, &server, .gitea);
    try testing.expectError(error.Refused, mintForge(arena, testing.io, &gt, "admin", &failure));
    try testing.expectEqual(std.http.Status.forbidden, failure.status);
    try testing.expect(std.mem.indexOf(u8, failure.message, "write:admin") != null);
    // Refused, not asked the other way: a 403 is the token's, whatever the method.
    try testing.expectEqual(@as(usize, 1), server.count("admin/actions/runners/registration-token"));
}
