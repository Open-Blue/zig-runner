//! A runner registered on GitHub from a registration token alone (#899), as actions/runner's
//! `config.sh --url <scope> --token <registration token>` registers one: no PAT and no GitHub App.
//! The token is good for an hour and for registering only. What it registers is kept, and from
//! then on the runner signs in with its own key, as a JIT runner does with the files GitHub hands
//! it (`auth.zig`, `broker.zig`). Neither the registration token nor any API credential is kept.
//!
//! The flow is actions/runner's (`ConfigurationManager.ConfigureAsync`, `RunnerDotcomServer`, at
//! 55f52e5, 2026-12):
//!
//! 1. `POST {api}/actions/runner-registration` with `Authorization: RemoteAuth <token>` and the
//!    scope's URL: the Actions service's URL, and whether GitHub registers runners through its
//!    REST API (`use_v2_flow`, the runner-admin flow), as github.com does. A GitHub that answers
//!    with the older pipelines flow (an older GHES) is refused here: `error.PipelinesFlow`.
//! 2. `POST {api}/actions/runners/register`, `RemoteAuth <token>` again, with the runner's name,
//!    labels, group, and the public half of a key made for it (`newKey`): the runner's id, and its
//!    OAuth client (`authorization.client_id`, `authorization_url`) and broker (`server_url`).
//! 3. The three files a JIT config holds are written from that (`files`): `.runner`,
//!    `.credentials` and `.credentials_rsaparams`, kept in the registrations directory
//!    (`RUNNER_GITHUB_REGISTRATIONS_DIR`) by `save`, one file per runner, readable by its user alone.
//!
//! Each slot of a pool claims one saved registration at its start (`claim`, a lock on it for as long
//! as the slot runs) and registers a new one only when every saved one is taken. A runner so
//! registered is not ephemeral: it stays registered between jobs and across restarts, as one
//! `config.sh` registered does, and its cycles keep it rather than remove it (`loop.Ending`).
const std = @import("std");
const Config = @import("../config.zig").Config;
const app = @import("app.zig");
const auth = @import("auth.zig");
const broker = @import("broker.zig");
const jitconfig = @import("jitconfig.zig");
const logfmt = @import("../logfmt.zig");
const scaleset = @import("scaleset.zig");
const zr_net = @import("../zr_net.zig");

const Allocator = std.mem.Allocator;
const b64 = std.base64.standard;

pub const Error = error{
    /// GitHub refused a call; its status and message are in the `Refusal`.
    RegistrationRefused,
    /// GitHub answered the exchange with the pipelines flow, which only an older GHES still has:
    /// its registration is not this one.
    PipelinesFlow,
    /// No key could be made for the runner (`openssl` missing or failing).
    KeyGenFailed,
    BadResponse,
    /// An answer longer than `broker.request` reads.
    ResponseTooLarge,
} || jitconfig.Error;

/// A registration claimed by one slot: its files, and the lock that keeps the other slots off it
/// until `release`.
pub const Claimed = struct {
    jit: jitconfig.Jit,
    lock: std.Io.File,

    pub fn release(c: *Claimed, io: std.Io) void {
        c.lock.close(io);
    }
};

/// Registers the runner `name` with `token`, a registration token for `cfg.scope`, signing in
/// with `key` from then on: the files it is then to run with, as a JIT config's. Why GitHub
/// refused, when it did, goes to `refusal`.
pub fn register(
    arena: Allocator,
    io: std.Io,
    cfg: *const Config,
    token: []const u8,
    name: []const u8,
    key: zr_net.RsaKey,
    refusal: *jitconfig.Refusal,
) Error!jitconfig.Jit {
    const remote_auth = try std.fmt.allocPrint(arena, "RemoteAuth {s}", .{token});
    const headers: []const std.http.Header = &.{.{ .name = "Authorization", .value = remote_auth }};
    const scope_url = try scaleset.configUrl(arena, cfg);

    // 1. Which flow, and the Actions service's URL.
    var body: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .url = scope_url, .runner_event = "register" }, .{}, &body.writer);
    const exchange_url = try std.fmt.allocPrint(arena, "{s}/actions/runner-registration", .{cfg.github_api});
    const ex = try broker.request(arena, io, .POST, exchange_url, body.written(), .{
        .extra_headers = headers,
        .resend = .once_more,
    });
    if (ex.status.class() != .success) return refused(arena, ex, refusal);
    const Exchange = struct { url: []const u8 = "", use_v2_flow: bool = false };
    const exchanged = parse(Exchange, arena, ex.body) catch return error.BadResponse;
    if (!exchanged.use_v2_flow) return error.PipelinesFlow;

    // 2. The runner, with the public half of its key (.NET's `RSA.ToXmlString(false)`).
    const public_key = try std.fmt.allocPrint(
        arena,
        "<RSAKeyValue><Modulus>{s}</Modulus><Exponent>{s}</Exponent></RSAKeyValue>",
        .{ try encode(arena, key.n), try encode(arena, key.e) },
    );
    const Label = struct { id: u32 = 0, name: []const u8, type: []const u8 };
    var labels: std.ArrayList(Label) = .empty;
    var it = std.mem.tokenizeScalar(u8, cfg.labels, ',');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, raw, " ");
        if (l.len == 0) continue;
        try labels.append(arena, .{ .name = l, .type = if (systemLabel(l)) "system" else "user" });
    }
    body = .init(arena);
    try std.json.Stringify.value(.{
        .url = scope_url,
        .group_id = cfg.runner_group_id,
        .name = name,
        .version = broker.version,
        .updates_disabled = true,
        .ephemeral = false,
        .labels = labels.items,
        .public_key = public_key,
    }, .{}, &body.writer);
    const register_url = try std.fmt.allocPrint(arena, "{s}/actions/runners/register", .{cfg.github_api});
    // Not sent again: a runner GitHub made would be made twice.
    const reg = try broker.request(arena, io, .POST, register_url, body.written(), .{
        .extra_headers = headers,
        .resend = .never,
    });
    if (reg.status.class() != .success) return refused(arena, reg, refusal);
    const Runner = struct {
        id: u64,
        name: []const u8,
        authorization: struct {
            authorization_url: []const u8,
            legacy_authorization_url: ?[]const u8 = null,
            server_url: []const u8,
            client_id: []const u8,
        },
    };
    const r = parse(Runner, arena, reg.body) catch return error.BadResponse;
    if (r.authorization.authorization_url.len == 0 or r.authorization.server_url.len == 0 or
        r.authorization.client_id.len == 0) return error.BadResponse;
    return .{
        .runner_id = r.id,
        .runner_name = r.name,
        .files = try files(arena, .{
            .id = r.id,
            .name = r.name,
            .group_id = cfg.runner_group_id,
            .service_url = exchanged.url,
            .broker_url = r.authorization.server_url,
            .scope_url = scope_url,
            .client_id = r.authorization.client_id,
            .authorization_url = signInUrl(r.authorization.authorization_url, r.authorization.legacy_authorization_url),
        }, key),
    };
}

/// Where the runner's tokens are minted: the legacy URL when GitHub sends one, else
/// `authorization_url`, as actions/runner's `ConfigurationManager` keeps it (the v2 URL is only
/// used there when the service allows a migration at runtime, `OAuthCredential.GetVssCredentials`).
fn signInUrl(v2: []const u8, legacy: ?[]const u8) []const u8 {
    if (legacy) |l| if (l.len > 0) return l;
    return v2;
}

test "a runner signs in at the legacy authorization URL when GitHub sends one, as actions/runner does" {
    try std.testing.expectEqualStrings("https://legacy/token", signInUrl("https://v2/token", "https://legacy/token"));
    try std.testing.expectEqualStrings("https://v2/token", signInUrl("https://v2/token", null));
    try std.testing.expectEqualStrings("https://v2/token", signInUrl("https://v2/token", ""));
}

/// What `files` writes into `.runner` and `.credentials`.
pub const Registered = struct {
    id: u64,
    name: []const u8,
    group_id: u64,
    service_url: []const u8,
    broker_url: []const u8,
    scope_url: []const u8,
    client_id: []const u8,
    authorization_url: []const u8,
};

/// The three files a JIT config holds, for a runner registered here: what `auth.parseCredentials`
/// and `broker.parseSettings` read, in the shape GitHub's JIT configs give them (strings
/// throughout), and the private key as .NET's RSAParameters (base64, `.credentials_rsaparams`).
pub fn files(arena: Allocator, r: Registered, key: zr_net.RsaKey) Allocator.Error![]const jitconfig.File {
    var runner: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(.{
        .AgentId = try std.fmt.allocPrint(arena, "{d}", .{r.id}),
        .AgentName = r.name,
        .PoolId = try std.fmt.allocPrint(arena, "{d}", .{r.group_id}),
        .ServerUrl = r.service_url,
        .ServerUrlV2 = r.broker_url,
        .GitHubUrl = r.scope_url,
        .WorkFolder = "_work",
        .UseV2Flow = "true",
        .UseRunnerAdminFlow = "true",
        .DisableUpdate = "true",
        .Ephemeral = "false",
    }, .{}, &runner.writer) catch return error.OutOfMemory;
    var credentials: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(.{
        .Scheme = "OAuth",
        .Data = .{ .ClientId = r.client_id, .AuthorizationUrl = r.authorization_url, .RequireFipsCryptography = "True" },
    }, .{}, &credentials.writer) catch return error.OutOfMemory;
    var rsa: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(.{
        .d = try encode(arena, key.d),
        .dp = try encode(arena, key.dp),
        .dq = try encode(arena, key.dq),
        .exponent = try encode(arena, key.e),
        .inverseQ = try encode(arena, key.qinv),
        .modulus = try encode(arena, key.n),
        .p = try encode(arena, key.p),
        .q = try encode(arena, key.q),
    }, .{}, &rsa.writer) catch return error.OutOfMemory;
    const out = try arena.alloc(jitconfig.File, 3);
    out[0] = .{ .name = ".runner", .content = runner.written() };
    out[1] = .{ .name = ".credentials", .content = credentials.written() };
    out[2] = .{ .name = ".credentials_rsaparams", .content = rsa.written() };
    return out;
}

/// A new 2048-bit RSA key for a runner, made by `openssl` (ring, which signs with it, makes no RSA
/// keys), and checked by signing with it once (`app.parsePem`).
pub fn newKey(arena: Allocator, io: std.Io) Error!zr_net.RsaKey {
    const r = std.process.run(arena, io, .{
        .argv = &.{ "openssl", "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-outform", "PEM" },
        .stdout_limit = .limited(64 * 1024),
    }) catch return error.KeyGenFailed;
    if (r.term != .exited or r.term.exited != 0) return error.KeyGenFailed;
    return app.parsePem(arena, r.stdout) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.BadKey => error.KeyGenFailed,
    };
}

/// Writes `jit` to `<dir>/<its name>.json` (mode 0600; the directory made 0700 when it is not
/// there), and claims it: a registration just made is the slot's that made it.
pub fn save(arena: Allocator, io: std.Io, dir_path: []const u8, jit: jitconfig.Jit) !Claimed {
    const cwd = std.Io.Dir.cwd();
    cwd.createDir(io, dir_path, .fromMode(0o700)) catch |e| if (e != error.PathAlreadyExists) return e;
    var dir = try cwd.openDir(io, dir_path, .{});
    defer dir.close(io);
    try checkName(jit.runner_name);
    const lock = try lockFor(arena, io, dir, jit.runner_name) orelse return error.Locked;
    errdefer lock.close(io);
    const file = try std.fmt.allocPrint(arena, "{s}.json", .{jit.runner_name});
    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    const tmp = try std.fmt.allocPrint(arena, ".{s}.{x}.tmp", .{ jit.runner_name, suffix });
    var body: std.Io.Writer.Allocating = .init(arena);
    std.json.Stringify.value(Saved{ .id = jit.runner_id, .name = jit.runner_name, .files = jit.files }, .{}, &body.writer) catch
        return error.OutOfMemory;
    // Created, never opened: nothing already at the name is written through.
    var f = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer dir.deleteFile(io, tmp) catch |e| logfmt.warn("registration_temp_not_removed", "path={f} err={t}", .{ logfmt.q(tmp), e });
    {
        defer f.close(io);
        try f.writeStreamingAll(io, body.written());
    }
    try dir.rename(tmp, dir, file, io);
    return .{ .jit = jit, .lock = lock };
}

/// A saved registration no other slot holds, claimed, or null when there is none. A file that is
/// not one (`Saved`) is said and passed over, never removed: it is the operator's to look at.
pub fn claim(arena: Allocator, io: std.Io, dir_path: []const u8) !?Claimed {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer dir.close(io);
    // In name order, so slots claim the same ones after every restart.
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or e.name[0] == '.' or !std.mem.endsWith(u8, e.name, ".json")) continue;
        try names.append(arena, try arena.dupe(u8, e.name[0 .. e.name.len - ".json".len]));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        checkName(name) catch continue;
        const lock = try lockFor(arena, io, dir, name) orelse continue;
        const file = try std.fmt.allocPrint(arena, "{s}.json", .{name});
        const loaded = load(arena, io, dir, file) catch |e| {
            lock.close(io);
            if (e == error.OutOfMemory or e == error.Canceled) return e;
            logfmt.warn("registration_unreadable", "dir={f} file={f} err={t}", .{ logfmt.q(dir_path), logfmt.q(file), e });
            continue;
        };
        return .{ .jit = loaded, .lock = lock };
    }
    return null;
}

/// How a registration is kept: its id and name, and the three files.
const Saved = struct {
    id: u64,
    name: []const u8,
    files: []const jitconfig.File,
};

fn load(arena: Allocator, io: std.Io, dir: std.Io.Dir, file: []const u8) !jitconfig.Jit {
    const text = try dir.readFileAlloc(io, file, arena, .limited(64 * 1024));
    const s = std.json.parseFromSliceLeaky(Saved, arena, text, .{ .allocate = .alloc_always }) catch
        return error.BadRegistration;
    // All three, or the runner could not sign in with them.
    for ([_][]const u8{ ".runner", ".credentials", ".credentials_rsaparams" }) |n|
        if (auth.findFile(s.files, n) == null) return error.BadRegistration;
    return .{ .runner_id = s.id, .runner_name = s.name, .files = s.files };
}

/// `<name>.lock`, made when it is not there and locked, or null when another slot holds it.
fn lockFor(arena: Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !?std.Io.File {
    const path = try std.fmt.allocPrint(arena, "{s}.lock", .{name});
    const f = try dir.createFile(io, path, .{ .truncate = false, .permissions = .fromMode(0o600) });
    errdefer f.close(io);
    if (!try f.tryLock(io, .exclusive)) {
        f.close(io);
        return null;
    }
    return f;
}

/// A runner's name as a file name: GitHub's names are letters, digits, `-`, `_` and `.`, and one
/// that is not (or that starts with a dot) is not written as a path.
fn checkName(name: []const u8) error{BadName}!void {
    if (name.len == 0 or name.len > 200 or name[0] == '.') return error.BadName;
    for (name) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.')
        return error.BadName;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The labels actions/runner gives itself as `system` ones (`self-hosted`, its OS and its
/// architecture); every other is the operator's, a `user` label.
fn systemLabel(l: []const u8) bool {
    for ([_][]const u8{ "self-hosted", "linux", "x64", "arm64" }) |s|
        if (std.ascii.eqlIgnoreCase(l, s)) return true;
    return false;
}

/// Big-endian bytes in base64, as .NET writes RSAParameters, without the DER sign byte.
fn encode(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var v = bytes;
    while (v.len > 1 and v[0] == 0) v = v[1..];
    const out = try arena.alloc(u8, b64.Encoder.calcSize(v.len));
    return b64.Encoder.encode(out, v);
}

fn refused(arena: Allocator, r: broker.Response, refusal: *jitconfig.Refusal) Error {
    refusal.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
    if (r.limit_ms) |ms| refusal.limit_ms = ms;
    return if (r.limit_ms != null) error.RateLimited else error.RegistrationRefused;
}

fn parse(comptime T: type, arena: Allocator, text: []const u8) !T {
    return std.json.parseFromSliceLeaky(T, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

fn testConfig(arena: Allocator, server: *const @import("testserver.zig").Server) !Config {
    var buf: [64]u8 = undefined;
    return .{
        .gh_token = "",
        .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
        .github_api = try arena.dupe(u8, server.url(&buf, "127.0.0.1", "")),
        .labels = "self-hosted, linux,zig, gpu",
        .runner_group_id = 3,
    };
}

test "a registration token registers a runner that signs in with its own key, and is not kept" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const cfg = try testConfig(arena, &server);
    const key = try auth.testKey(arena);
    var refusal: jitconfig.Refusal = .{};

    const jit = try register(arena, io, &cfg, "AREGTOKEN", "zig-kf-1", key, &refusal);
    try std.testing.expectEqual(@as(u64, 201), jit.runner_id);
    try std.testing.expectEqualStrings("zig-kf-1", jit.runner_name);
    try std.testing.expectEqual(@as(u32, 1), server.scale.get("registered"));

    // What GitHub was asked for: a runner that stays, its labels by kind, and the key's public half.
    const asked = server.scale.register_body[0..server.scale.get("register_len")];
    const Asked = struct {
        url: []const u8,
        group_id: u64,
        name: []const u8,
        ephemeral: bool,
        updates_disabled: bool,
        labels: []const struct { name: []const u8, type: []const u8 },
        public_key: []const u8,
    };
    const got = try std.json.parseFromSliceLeaky(Asked, arena, asked, .{ .ignore_unknown_fields = true });
    try std.testing.expect(std.mem.endsWith(u8, got.url, "/o/r"));
    try std.testing.expectEqual(@as(u64, 3), got.group_id);
    try std.testing.expect(!got.ephemeral);
    try std.testing.expect(got.updates_disabled);
    try std.testing.expectEqual(@as(usize, 4), got.labels.len);
    try std.testing.expectEqualStrings("system", got.labels[0].type);
    try std.testing.expectEqualStrings("linux", got.labels[1].name);
    try std.testing.expectEqualStrings("user", got.labels[2].type);
    try std.testing.expectEqualStrings("gpu", got.labels[3].name);
    try std.testing.expect(std.mem.startsWith(u8, got.public_key, "<RSAKeyValue><Modulus>"));
    try std.testing.expect(std.mem.indexOf(u8, got.public_key, "<D>") == null);

    // The files are a JIT config's: the session and the token exchange read them as they are.
    const creds = try auth.parseCredentials(arena, jit.files);
    try std.testing.expectEqualStrings("c1-1", creds.client_id);
    try std.testing.expect(std.mem.endsWith(u8, creds.authorization_url, "/oauth-token"));
    const settings = try broker.parseSettings(arena, jit.files);
    try std.testing.expectEqual(@as(u64, 201), settings.agent_id);
    try std.testing.expect(settings.use_v2);
    try std.testing.expect(std.mem.endsWith(u8, settings.broker_url, "/broker/"));
    // The key read back signs as the one registered.
    var s1: [zr_net.rs256_max_len]u8 = undefined;
    var s2: [zr_net.rs256_max_len]u8 = undefined;
    try std.testing.expectEqualSlices(u8, try zr_net.rs256Sign(&s1, key, "m"), try zr_net.rs256Sign(&s2, creds.key, "m"));
    // And the registration token is in none of them.
    for (jit.files) |f| try std.testing.expect(std.mem.indexOf(u8, f.content, "AREGTOKEN") == null);
}

test "a refused registration token says why; a GitHub on the pipelines flow is refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var server: @import("testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    const cfg = try testConfig(arena, &server);
    const key = try auth.testKey(arena);
    var refusal: jitconfig.Refusal = .{};
    try std.testing.expectError(error.RegistrationRefused, register(arena, io, &cfg, "EXPIRED", "zig-kf-1", key, &refusal));
    try std.testing.expectEqual(std.http.Status.unauthorized, refusal.status);
    server.scale.set("pipelines", true);
    try std.testing.expectError(error.PipelinesFlow, register(arena, io, &cfg, "AREGTOKEN", "zig-kf-1", key, &refusal));
    try std.testing.expectEqual(@as(u32, 0), server.scale.get("registered"));
}

test "a saved registration is claimed by one slot at a time, and one that is not one is passed over" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ root, "registrations" });

    try std.testing.expect(try claim(arena, io, dir) == null);
    const key = try auth.testKey(arena);
    const made = try files(arena, .{
        .id = 9,
        .name = "zig-a",
        .group_id = 1,
        .service_url = "https://pipelines/x",
        .broker_url = "https://broker/",
        .scope_url = "https://github.com/o/r",
        .client_id = "c9",
        .authorization_url = "https://auth/token",
    }, key);
    var saved = try save(arena, io, dir, .{ .runner_id = 9, .runner_name = "zig-a", .files = made });
    // Held by the slot that made it.
    try std.testing.expect(try claim(arena, io, dir) == null);
    // Not a registration: said, kept, passed over.
    try tmp.dir.writeFile(io, .{ .sub_path = "registrations/zig-0.json", .data = "{" });
    saved.release(io);
    var got = (try claim(arena, io, dir)).?;
    defer got.release(io);
    try std.testing.expectEqual(@as(u64, 9), got.jit.runner_id);
    try std.testing.expectEqualStrings("c9", (try auth.parseCredentials(arena, got.jit.files)).client_id);
    try tmp.dir.access(io, "registrations/zig-0.json", .{});
    // Its user's alone.
    const st = try tmp.dir.statFile(io, "registrations/zig-a.json", .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, st.permissions.toMode()) & 0o777);
    const d = try tmp.dir.statFile(io, "registrations", .{});
    try std.testing.expectEqual(@as(u32, 0o700), @as(u32, d.permissions.toMode()) & 0o777);
    // A name that is not a file name is never written as one.
    try std.testing.expectError(error.BadName, save(arena, io, dir, .{ .runner_id = 1, .runner_name = "../x", .files = made }));
}

test "a new key is one ring signs with" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const key = newKey(arena, std.testing.io) catch |e| switch (e) {
        // No openssl on this machine: nothing to make the key with.
        error.KeyGenFailed => return error.SkipZigTest,
        else => return e,
    };
    try std.testing.expectEqual(@as(usize, 256), key.n.len - @intFromBool(key.n[0] == 0));
    var sig: [zr_net.rs256_max_len]u8 = undefined;
    _ = try zr_net.rs256Sign(&sig, key, "m");
}
