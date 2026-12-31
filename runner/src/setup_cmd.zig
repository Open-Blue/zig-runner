//! `zig-runner setup`: one more runner on this machine, in one command. It checks the machine,
//! registers a runner with a registration token (given, made with the `gh` CLI's login, or pasted),
//! writes its settings, installs this program and a systemd unit, and starts the service. The runner is
//! for GitHub, or the Gitea or Forgejo instance `--url` is on.
//!
//! Each runner is a service of its own, `zig-runner@NAME`, with its settings in
//! `/etc/zig-runner/NAME.env`. NAME is its `RUNNER_NAME_PREFIX` too, which keeps its registration and
//! learned job sizes apart; the runners share the store, the slots and the memory budget, as any
//! pools on one machine do.
//!
//! Nothing is written before the machine is ready and the forge has taken the token. The token is used
//! here and never stored: the service starts with the runner's own key (`registration.save`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Config = @import("config.zig").Config;
const Exit = @import("loop.zig").Exit;
const check = @import("check.zig");
const jitconfig = @import("github/jitconfig.zig");
const request_log = @import("github/request_log.zig");
const registration = @import("github/registration.zig");
const token_cmd = @import("token_cmd.zig");
const net = @import("native/net.zig");
const broker = @import("github/broker.zig");
const logfmt = @import("logfmt.zig");
const forge_poller = @import("gitea/poller.zig");
const forge_state = @import("gitea/state.zig");
const Platform = @import("config.zig").Platform;
const setup_vm = @import("setup_vm.zig");

pub const command = "setup";

const program_path = "/usr/local/bin/zig-runner";
const settings_dir = "/etc/zig-runner";
const unit_path = "/etc/systemd/system/zig-runner@.service";
pub const firewall_path = "/etc/systemd/system/zig-runner-firewall.service";
const unit = @embedFile("service_unit");

/// The rule docs/running.md gives for `forward-policy`, made again at each boot. After
/// nftables.service, whose start empties the ruleset.
pub const firewall_unit = @embedFile("embedded/zig-runner-firewall.service");

pub const usage = @embedFile("embedded/setup-usage.txt");

pub const Options = struct {
    url: []const u8 = "",
    token: []const u8 = "",
    name: []const u8 = "",
    labels: []const u8 = (Config{ .gh_token = "", .scope = .{ .org = "" } }).labels,
    firewall: bool = false,
    vm: bool = false,
    cpus: []const u8 = "",
    memory: []const u8 = "",
    overcommit: bool = false,
    help: bool = false,
};

const ArgError = error{ UnknownFlag, MissingFlagValue };

pub fn parseArgs(args: []const [:0]const u8) ArgError!Options {
    var o: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            o.help = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--firewall")) {
            o.firewall = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--vm")) {
            o.vm = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--overcommit")) {
            o.overcommit = true;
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
        if (std.mem.eql(u8, key, "url")) {
            o.url = val;
        } else if (std.mem.eql(u8, key, "token")) {
            o.token = val;
        } else if (std.mem.eql(u8, key, "name")) {
            o.name = val;
        } else if (std.mem.eql(u8, key, "labels")) {
            o.labels = val;
        } else if (std.mem.eql(u8, key, "cpus")) {
            o.cpus = val;
        } else if (std.mem.eql(u8, key, "memory")) {
            o.memory = val;
        } else return error.UnknownFlag;
    }
    return o;
}

/// `GH_SCOPE` for a repository's or an organization's page on github.com, or null when `url` is
/// neither.
pub fn scopeOf(arena: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
    const host = "https://github.com/";
    if (!std.mem.startsWith(u8, url, host)) return null;
    var path = std.mem.trimEnd(u8, url[host.len..], "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - ".git".len];
    if (path.len == 0) return null;
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./", c) == null) return null;
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return try std.fmt.allocPrint(arena, "org:{s}", .{path});
    if (slash == 0 or std.mem.indexOfScalar(u8, path[slash + 1 ..], '/') != null) return null;
    return path;
}

fn validLabels(labels: []const u8) bool {
    if (labels.len == 0) return false;
    for (labels) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.,", c) == null) return false;
    return true;
}

/// Where the runner is registered.
pub const Target = struct {
    platform: Platform,
    /// `GH_SCOPE`, or `RUNNER_GITEA_SCOPE`'s form.
    scope: []const u8,
    /// The instance's address: none for GitHub.
    instance: []const u8 = "",
    /// What a runner of it is named after here.
    named: []const u8,
    /// Where a registration token is shown.
    page: []const u8,

    fn forge(t: Target) []const u8 {
        return switch (t.platform) {
            .github => "GitHub",
            .gitea => "Gitea",
            .forgejo => "Forgejo",
        };
    }

    /// What to do on `page`, before it is pasted here.
    fn hint(t: Target) []const u8 {
        return switch (t.platform) {
            .github => token_hint,
            .gitea => "Click \"Create new Runner\" there, copy the registration token, and paste it here: ",
            .forgejo => "Click \"Show registration token\" there, copy it, and paste it here: ",
        };
    }

    /// The settings that say so, in the check's environment and the runner's file.
    fn settings(t: Target, arena: Allocator) Allocator.Error![]const [2][]const u8 {
        return arena.dupe([2][]const u8, if (t.platform == .github) &.{
            .{ "GH_SCOPE", t.scope },
            .{ "RUNNER_GITHUB_REGISTRATIONS", "true" },
        } else &.{
            .{ "RUNNER_PLATFORM", @tagName(t.platform) },
            .{ "RUNNER_GITEA_URL", t.instance },
        });
    }
};

/// A page on another host than github.com: the instance, and the owner and repository, or the owner
/// alone, or neither.
const ForgePage = struct { instance: []const u8, owner: []const u8 = "", repo: []const u8 = "" };

/// `url` as a page of a Gitea or Forgejo instance at the root of its host, or null when it is none.
fn forgePage(url: []const u8) ?ForgePage {
    const scheme = std.mem.indexOf(u8, url, "://") orelse return null;
    const host_at = scheme + "://".len;
    const host_end = std.mem.indexOfScalarPos(u8, url, host_at, '/') orelse url.len;
    const host = url[host_at..host_end];
    for (host) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-.:[]", c) == null) return null;
    if (!Config.validGiteaUrl(url[0..host_end])) return null;
    for ([_][]const u8{ "github.com", "www.github.com" }) |h| if (std.ascii.eqlIgnoreCase(host, h)) return null;
    var path = std.mem.trim(u8, url[host_end..], "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - ".git".len];
    for (path) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_./", c) == null) return null;
    const slash = std.mem.indexOfScalar(u8, path, '/') orelse return .{ .instance = url[0..host_end], .owner = path };
    const repo = path[slash + 1 ..];
    if (repo.len == 0 or std.mem.indexOfScalar(u8, repo, '/') != null) return null;
    return .{ .instance = url[0..host_end], .owner = path[0..slash], .repo = repo };
}

/// The instance's page of its runners for `scope`, where a registration token is shown.
fn forgeTokenPage(arena: Allocator, platform: Platform, instance: []const u8, scope: []const u8) Allocator.Error![]const u8 {
    const path = if (std.mem.eql(u8, scope, "admin"))
        if (platform == .gitea) "-/admin" else "admin"
    else if (std.mem.eql(u8, scope, "user"))
        "user/settings"
    else if (std.mem.startsWith(u8, scope, "org:"))
        try std.fmt.allocPrint(arena, "org/{s}/settings", .{scope["org:".len..]})
    else
        try std.fmt.allocPrint(arena, "{s}/settings", .{scope["repo:".len..]});
    return std.fmt.allocPrint(arena, "{s}/{s}/actions/runners", .{ instance, path });
}

/// Whether `body` is what a version call answers, not a page of some other site.
fn hasVersion(arena: Allocator, body: []const u8) bool {
    const v = std.json.parseFromSliceLeaky(struct { version: []const u8 }, arena, body, .{ .ignore_unknown_fields = true }) catch return false;
    return v.version.len > 0;
}

fn settingsText(arena: Allocator, name: []const u8, target: Target, labels: []const u8) Allocator.Error![]const u8 {
    var where: std.ArrayList(u8) = .empty;
    for (try target.settings(arena)) |line| try where.print(arena, "{s}={s}\n", .{ line[0], line[1] });
    return std.fmt.allocPrint(arena, @embedFile("embedded/setup-settings.env.fmt"), .{ where.items, name, labels });
}

/// The most a runner's name has here: GitHub's 64 also hold the machine's name and a suffix.
const name_max = 24;

/// An address of the documentation, pasted as it is.
fn isPlaceholder(url: []const u8) bool {
    const page = std.mem.trimEnd(u8, url, "/");
    return std.mem.endsWith(u8, page, "/OWNER/REPO") or std.mem.endsWith(u8, page, "/ORG");
}

/// It goes into a file's, a systemd unit's and the forge's name as it is. `zig` is the name of the
/// runner in `/etc/zig-runner.env`, installed by hand.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > name_max or !std.ascii.isAlphanumeric(name[0]) or std.mem.eql(u8, name, "zig")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.", c) == null) return false;
    return true;
}

/// The `n`th name to try for a runner of `scope`: `REPO`, `REPO-2`, `REPO-3`.
pub fn nameFor(arena: Allocator, scope: []const u8, n: usize) Allocator.Error![]const u8 {
    const from = if (std.mem.lastIndexOfAny(u8, scope, "/:")) |i| i + 1 else 0;
    var base = std.mem.trimStart(u8, scope[from..], "-_.");
    if (base.len == 0) base = "runner";
    if (n == 1 and base.len <= name_max) return base;
    const suffix = if (n == 1) "" else try std.fmt.allocPrint(arena, "-{d}", .{n});
    return std.fmt.allocPrint(arena, "{s}{s}", .{ base[0..@min(base.len, name_max - suffix.len)], suffix });
}

/// The runner's name on the forge: this machine's, `name`, and a suffix no other has.
fn remoteName(arena: Allocator, io: Io, host: []const u8, name: []const u8) Allocator.Error![]const u8 {
    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    const machine = try arena.dupe(u8, host[0..@min(host.len, 24)]);
    for (machine) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '-';
    };
    return std.fmt.allocPrint(arena, "{s}-{s}-{x}", .{ if (machine.len > 0) machine else "runner", name, suffix });
}

/// `zig-runner@.service`: `deploy/zig-runner.service`, with each instance's own settings file.
fn templateUnit(arena: Allocator) Allocator.Error![]const u8 {
    var text: []const u8 = unit[std.mem.indexOf(u8, unit, "[Unit]").?..];
    for ([_][2][]const u8{
        .{ "runner pool\n", "runner %i\n" },
        .{ "After=network-online.target\n", "After=network-online.target zig-runner-firewall.service\n" },
        .{ "EnvironmentFile=/etc/zig-runner.env\n", "EnvironmentFile=" ++ settings_dir ++ "/%i.env\n" },
    }) |change| text = try std.mem.replaceOwned(u8, arena, text, change[0], change[1]);
    return std.fmt.allocPrint(arena, "# Written by zig-runner setup: one service for each " ++ settings_dir ++ "/NAME.env.\n{s}", .{text});
}

/// Where `Setup.place` writes: another directory in the tests.
const Place = struct {
    state_dir: []const u8,
    program: []const u8 = program_path,
    unit: []const u8 = unit_path,
    settings_dir: []const u8 = settings_dir,
};

/// One set-up, with where it writes to: another directory in the tests.
pub const Setup = struct {
    arena: Allocator,
    io: Io,
    out: *Io.Writer,

    pub fn say(s: Setup, comptime fmt: []const u8, args: anytype) !void {
        try s.out.print(fmt ++ "\n", args);
        try s.out.flush();
    }

    pub fn stop(s: Setup, code: Exit, comptime fmt: []const u8, args: anytype) !u8 {
        try s.say("\nNot set up: " ++ fmt, args);
        return @backingInt(code);
    }

    pub fn exists(s: Setup, path: []const u8) bool {
        Io.Dir.cwd().access(s.io, path, .{}) catch |e| return e != error.FileNotFound;
        return true;
    }

    pub fn runs(s: Setup, argv: []const []const u8) bool {
        const r = std.process.run(s.arena, s.io, .{ .argv = argv, .stdout_limit = .limited(1 << 20) }) catch return false;
        return r.term == .exited and r.term.exited == 0;
    }

    /// Created, never opened: nothing already at the path is written over.
    pub fn write(s: Setup, path: []const u8, text: []const u8, permissions: Io.File.Permissions) !void {
        var f = try Io.Dir.cwd().createFile(s.io, path, .{ .exclusive = true, .permissions = permissions });
        defer f.close(s.io);
        errdefer s.remove(path);
        try f.writeStreamingAll(s.io, text);
    }

    fn remove(s: Setup, path: []const u8) void {
        Io.Dir.cwd().deleteFile(s.io, path) catch |e| logfmt.warn("setup_file_not_removed", "path={f} err={t}", .{ logfmt.q(path), e });
    }

    /// Whether a runner here has `name`, or left its registration.
    fn taken(s: Setup, state_dir: []const u8, name: []const u8) !bool {
        return s.exists(try settingsPath(s.arena, name)) or s.exists(try registrationsDir(s.arena, name, state_dir)) or
            s.exists(try std.fs.path.join(s.arena, &.{ state_dir, try forge_state.fileName(s.arena, name) }));
    }

    fn get(s: Setup, instance: []const u8, path: []const u8, token: ?[]const u8) !broker.Response {
        return broker.request(s.arena, s.io, .GET, try std.fmt.allocPrint(s.arena, "{s}{s}", .{ instance, path }), null, .{ .token = token, .resend = .once_more });
    }

    /// Which forge is at `instance`, or null when neither is. One that shows nothing without a login
    /// answers 401 or 403.
    fn platformOf(s: Setup, instance: []const u8) !?Platform {
        const calls = [_]struct { path: []const u8, platform: Platform }{
            .{ .path = "/api/forgejo/v1/version", .platform = .forgejo },
            .{ .path = "/api/v1/version", .platform = .gitea },
        };
        for (calls) |call| {
            const r = try s.get(instance, call.path, null);
            switch (r.status) {
                .ok => if (hasVersion(s.arena, r.body)) return call.platform,
                .unauthorized, .forbidden => return call.platform,
                else => {},
            }
        }
        return null;
    }

    /// The scope of `owner`'s own runners: an organization's, or a user's. With `credential`, the user
    /// must be its own, as its runners are all it can add: null for another. Without, an owner the
    /// instance does not show is taken for a private organization.
    fn ownerScope(s: Setup, instance: []const u8, owner: []const u8, credential: ?[]const u8) !?[]const u8 {
        const org = try std.fmt.allocPrint(s.arena, "org:{s}", .{owner});
        if ((try s.get(instance, try std.fmt.allocPrint(s.arena, "/api/v1/orgs/{s}", .{owner}), credential)).status == .ok) return org;
        if (credential == null) {
            const r = try s.get(instance, try std.fmt.allocPrint(s.arena, "/api/v1/users/{s}", .{owner}), null);
            return if (r.status == .ok) "user" else org;
        }
        const r = try s.get(instance, "/api/v1/user", credential);
        if (r.status != .ok) return null;
        const me = std.json.parseFromSliceLeaky(struct { login: []const u8 }, s.arena, r.body, .{ .ignore_unknown_fields = true }) catch return null;
        return if (std.ascii.eqlIgnoreCase(me.login, owner)) "user" else null;
    }

    fn forgeTarget(s: Setup, platform: Platform, page: ForgePage) !Target {
        const scope = if (page.repo.len > 0)
            try std.fmt.allocPrint(s.arena, "repo:{s}/{s}", .{ page.owner, page.repo })
        else if (page.owner.len > 0)
            (try s.ownerScope(page.instance, page.owner, null)).?
        else
            "admin";
        const host = page.instance[std.mem.indexOf(u8, page.instance, "://").? + 3 ..];
        return .{
            .platform = platform,
            .scope = scope,
            .instance = page.instance,
            .named = if (page.repo.len > 0) page.repo else if (page.owner.len > 0) page.owner else host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len],
            .page = try forgeTokenPage(s.arena, platform, page.instance, scope),
        };
    }

    /// Registers the runner `name` on `cfg`'s instance with `token`, a registration token or (with
    /// `credential_scope`) an access token, and keeps it where the service looks (`forge_poller`).
    /// `made` is its name once the instance has it, for a failure to keep it.
    fn enroll(s: Setup, cfg: *const Config, name: []const u8, state_dir: []const u8, token: []const u8, credential_scope: ?[]const u8, refusal: *forge_poller.Refusal, made: *?[]const u8) ![]const u8 {
        var with = cfg.*;
        if (credential_scope) |scope| {
            with.gitea_api_token = token;
            with.gitea_scope = scope;
        } else with.gitea_registration_token = token;
        const state = (try forge_poller.enroll(s.arena, s.io, &with, name, refusal)).state;
        made.* = state.name;
        try forge_state.save(s.arena, s.io, state_dir, try forge_state.fileName(s.arena, cfg.name_prefix), state);
        return state.name;
    }

    /// A registration token made with `credential`, which only this call sees.
    fn mint(s: Setup, cfg: *const Config, credential: []const u8, failure: *token_cmd.Failure) ![]const u8 {
        var with = cfg.*;
        with.gh_token = credential;
        return (try token_cmd.mintGithub(s.arena, s.io, &with, failure)).token;
    }

    /// Registers the runner `name` for `cfg` and keeps it where the service looks
    /// (`loop.claimOrRegister`): its name, or null when GitHub refused, with why in `refusal`.
    /// `made` is as `enroll`'s.
    fn register(s: Setup, cfg: *const Config, name: []const u8, state_dir: []const u8, token: []const u8, refusal: *jitconfig.Refusal, made: *?[]const u8) !?[]const u8 {
        const key = try registration.newKey(s.arena, s.io);
        const jit = registration.register(s.arena, s.io, cfg, token, name, key, refusal) catch |e| switch (e) {
            error.RegistrationRefused => return null,
            else => return e,
        };
        made.* = jit.runner_name;
        try Io.Dir.cwd().createDirPath(s.io, state_dir);
        var kept = try registration.save(s.arena, s.io, try registrationsDir(s.arena, cfg.name_prefix, state_dir), jit);
        kept.release(s.io);
        return jit.runner_name;
    }

    /// Why there is no runner to start; one the forge has already (`made`) is named, to be removed.
    fn unregistered(s: Setup, target: Target, made: ?[]const u8, state_dir: []const u8, e: anyerror) !u8 {
        const name = made orelse return s.stop(.github, "the runner could not be registered ({t})", .{e});
        return s.stop(.config, "{s} has the runner {s}, but its key could not be kept in {s} ({t}). Remove that runner from the " ++
            "list at {s}, then run this again", .{ target.forge(), name, state_dir, e, std.mem.cutSuffix(u8, target.page, "/new") orelse target.page });
    }

    /// The machine check, its failures and warnings alone said. The failures left, and whether the
    /// missing firewall rule is one.
    fn checkMachine(s: Setup, init: std.process.Init, environ: *const std.process.Environ.Map, cfg: *const Config) !Findings {
        try s.say("Checking this machine...", .{});
        var quiet: Io.Writer.Allocating = .init(s.arena);
        const lines = try check.inspect(s.arena, s.io, init.gpa, environ, cfg, &quiet.writer);
        var found: Findings = .{};
        for (lines) |l| switch (l.verdict) {
            .fail => if (l.unsafe == .@"forward-policy") {
                found.firewall = true;
            } else {
                found.failures += 1;
                try s.say("  fail {s}: {s}", .{ l.name, l.detail });
            },
            .warn => try s.say("  warn {s}: {s}", .{ l.name, l.detail }),
            .ok, .skip => {},
        };
        if (found.failures == 0 and !found.firewall) try s.say("  ready", .{});
        return found;
    }

    /// This program at `program_path`, unless one is there: the other runners' too, updated on its own
    /// (docs/running.md, "Update").
    fn install(s: Setup, to: []const u8) !void {
        if (s.exists(to)) return;
        const self = try std.process.executablePathAlloc(s.io, s.arena);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(s.io, std.fs.path.dirname(to).?);
        try cwd.copyFile(self, cwd, to, s.io, .{ .permissions = .fromMode(0o755) });
    }

    /// Everything the service of the runner `name` needs but its registration, so that a machine
    /// that cannot take it leaves no runner on the forge. The settings come last: they take the name.
    /// `path` is what was being written, for the failure.
    fn place(s: Setup, at: Place, name: []const u8, settings: []const u8, path: *[]const u8) !void {
        const cwd = Io.Dir.cwd();
        path.* = at.state_dir;
        try cwd.createDirPath(s.io, at.state_dir);
        path.* = at.program;
        try s.install(at.program);
        path.* = at.unit;
        if (!s.exists(at.unit)) try s.write(at.unit, try templateUnit(s.arena), .fromMode(0o644));
        path.* = at.settings_dir;
        _ = try cwd.createDirPathStatus(s.io, at.settings_dir, .fromMode(0o700));
        path.* = try std.fmt.allocPrint(s.arena, "{s}/{s}.env", .{ at.settings_dir, name });
        try s.write(path.*, settings, .fromMode(0o600));
    }

    /// Whether the service is still up after 10 s: a runner the forge or the machine refuses stops sooner.
    fn staysUp(s: Setup, service: []const u8) !bool {
        for (0..10) |_| {
            try s.io.sleep(.fromSeconds(1), .awake);
            if (!s.runs(&.{ "systemctl", "is-active", "--quiet", service })) return false;
        }
        return true;
    }

    /// The line typed at the terminal, or null when there is none to type at, or its input ended.
    fn readLine(s: Setup) !?[]const u8 {
        if (!try Io.File.stdin().isTty(s.io)) return null;
        try s.out.flush();
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(s.io, &buf);
        const line = r.interface.takeDelimiterExclusive('\n') catch return null;
        return try s.arena.dupe(u8, std.mem.trim(u8, line, " \r\t"));
    }

    fn ask(s: Setup, question: []const u8, default: bool) !bool {
        try s.out.print("{s} [{s}] ", .{ question, if (default) "Y/n" else "y/N" });
        return answered(try s.readLine() orelse return false, default);
    }

    /// `gh` with `args`, as the user who ran sudo, whose login it is: its output, or null when it is
    /// not there or failed, with what it said in `said`.
    fn gh(s: Setup, sudo_user: ?[]const u8, args: []const []const u8, said: *[]const u8) !?[]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        if (sudo_user) |u| try argv.appendSlice(s.arena, &.{ "sudo", "-n", "-H", "-u", u, "--" });
        try argv.appendSlice(s.arena, &.{ "gh", "api", "--hostname", "github.com" });
        try argv.appendSlice(s.arena, args);
        const r = std.process.run(s.arena, s.io, .{ .argv = argv.items, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return null;
        said.* = std.mem.trim(u8, r.stderr, " \r\n");
        if (r.term != .exited or r.term.exited != 0) return null;
        const text = std.mem.trim(u8, r.stdout, " \r\n");
        return if (text.len > 0) text else null;
    }

    /// A registration token for `target`: on GitHub made with the user's `gh` login when they agree,
    /// else pasted.
    /// Null when neither gave one.
    pub fn findToken(s: Setup, target: Target, sudo_user: ?[]const u8) !?[]const u8 {
        var said: []const u8 = "";
        if (target.platform == .github) if (try s.gh(sudo_user, &.{ "user", "--jq", ".login" }, &said)) |login| {
            if (try s.ask(try std.fmt.allocPrint(s.arena, "Use your GitHub login (gh, as {s}) to register this runner?", .{login}), true)) {
                if (try s.gh(sudo_user, &.{ "-X", "POST", try tokenPath(s.arena, target.scope), "--jq", ".token" }, &said)) |t| return t;
                try s.say("  gh could not make a token: {s}", .{said});
            }
        };
        const page = target.page;
        if (sudo_user) |u| if (try s.desktop()) |env| {
            try s.out.print("Press Enter to open {s} in your browser: ", .{page});
            const line = try s.readLine() orelse return null;
            // Pasted already, from a page opened by hand.
            if (line.len > 0) return tokenIn(line);
            try s.openPage(u, env, page);
            try s.out.writeAll(target.hint());
            return tokenIn(try s.readLine() orelse return null);
        };
        try s.say("Open this page in a browser:\n  {s}", .{page});
        try s.out.writeAll(target.hint());
        return tokenIn(try s.readLine() orelse return null);
    }

    /// What a program needs to show a window to the user who ran sudo (`NAME=value`s), or null when
    /// they have no desktop here: over ssh, or on a server. sudo hides these from this process, but
    /// has them itself.
    fn desktop(s: Setup) !?[]const []const u8 {
        var pid = std.os.linux.getppid();
        for (0..4) |_| {
            const status = s.proc(pid, "status") orelse return null;
            if (std.mem.eql(u8, statusField(status, "Name:"), "sudo")) return desktopIn(s.arena, s.proc(pid, "environ") orelse return null);
            pid = std.fmt.parseInt(std.os.linux.pid_t, statusField(status, "PPid:"), 10) catch return null;
        }
        return null;
    }

    fn proc(s: Setup, pid: std.os.linux.pid_t, file: []const u8) ?[]const u8 {
        const path = std.fmt.allocPrint(s.arena, "/proc/{d}/{s}", .{ pid, file }) catch return null;
        return net.readProc(s.arena, s.io, path);
    }

    /// `setsid --fork`: a browser this starts neither holds setup up nor ends with it.
    fn openPage(s: Setup, user: []const u8, env: []const []const u8, page: []const u8) !void {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(s.arena, &.{ "sudo", "-n", "-H", "-u", user, "--", "env" });
        try argv.appendSlice(s.arena, env);
        try argv.appendSlice(s.arena, &.{ "setsid", "--fork", "xdg-open", page });
        var child = std.process.spawn(s.io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return;
        _ = child.wait(s.io) catch return;
    }
};

fn statusField(status: []const u8, name: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, status, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, name)) return std.mem.trim(u8, l[name.len..], " \t");
    return "";
}

/// `Setup.desktop`'s variables in `environ`, a process's NUL-separated environment.
fn desktopIn(arena: Allocator, environ: []const u8) Allocator.Error!?[]const []const u8 {
    // The first two are a screen; the last two rows are how xdg-open finds the user's browser: a snap's or
    // a flatpak's is listed in XDG_DATA_DIRS alone. The rest may be secret, and is not passed on.
    const wanted = [_][]const u8{
        "DISPLAY",          "WAYLAND_DISPLAY",     "XAUTHORITY",      "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS",
        "XDG_DATA_DIRS",    "XDG_DATA_HOME",       "XDG_CONFIG_DIRS", "XDG_CONFIG_HOME", "XDG_CURRENT_DESKTOP",
        "KDE_FULL_SESSION", "KDE_SESSION_VERSION", "DESKTOP_SESSION", "BROWSER",         "PATH",
    };
    var out: std.ArrayList([]const u8) = .empty;
    var screen = false;
    var all = std.mem.tokenizeScalar(u8, environ, 0);
    while (all.next()) |v| {
        const eq = std.mem.indexOfScalar(u8, v, '=') orelse continue;
        if (eq + 1 == v.len) continue;
        if (std.mem.eql(u8, v[0..eq], "SSH_CONNECTION")) return null;
        for (wanted, 0..) |w, i| if (std.mem.eql(u8, v[0..eq], w)) {
            try out.append(arena, v);
            if (i < 2) screen = true;
        };
    }
    return if (screen) out.items else null;
}

fn answered(line: []const u8, default: bool) bool {
    if (line.len == 0) return default;
    return std.ascii.eqlIgnoreCase(line, "y") or std.ascii.eqlIgnoreCase(line, "yes");
}

/// GitHub answers 404, not its sign-in page, to who may not see the settings.
const token_hint = "If it is a 404 page, sign in to GitHub there as an administrator, then open it again.\n" ++
    "Paste the token it shows after --token: ";

/// GitHub's page that shows a new registration token for `scope` (`GH_SCOPE`'s form).
fn tokenPage(arena: Allocator, scope: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, scope, "org:"))
        return std.fmt.allocPrint(arena, "https://github.com/organizations/{s}/settings/actions/runners/new", .{scope["org:".len..]});
    return std.fmt.allocPrint(arena, "https://github.com/{s}/settings/actions/runners/new", .{scope});
}

fn tokenPath(arena: Allocator, scope: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, scope, "org:"))
        return std.fmt.allocPrint(arena, "orgs/{s}/actions/runners/registration-token", .{scope["org:".len..]});
    return std.fmt.allocPrint(arena, "repos/{s}/actions/runners/registration-token", .{scope});
}

/// The token in what was pasted: it alone, or the page's whole `./config.sh --url ... --token ...`.
fn tokenIn(line: []const u8) ?[]const u8 {
    var words = std.mem.tokenizeAny(u8, line, " \t");
    var last: ?[]const u8 = null;
    while (words.next()) |w| {
        if (std.mem.eql(u8, w, "--token")) return words.next();
        last = w;
    }
    return last;
}

/// Whether every character is a token's: it goes into a header as it is.
pub fn validToken(token: []const u8) bool {
    for (token) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return token.len > 0;
}

/// A credential, which makes a registration token but is not one: GitHub's (`ghp_`, `github_pat_`,
/// `gho_`...), or an access token of Gitea or Forgejo, 40 hexadecimal digits. Their registration tokens
/// have other letters.
fn isCredential(platform: Platform, token: []const u8) bool {
    if (platform != .github) {
        for (token) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) return false;
        return token.len == 40;
    }
    return std.mem.startsWith(u8, token, "github_pat_") or
        (token.len > 4 and std.mem.startsWith(u8, token, "gh") and token[3] == '_');
}

/// `MemTotal` of /proc/meminfo's text, in MiB.
pub fn memTotalMib(meminfo: []const u8) ?u64 {
    var words = std.mem.tokenizeAny(u8, statusField(meminfo, "MemTotal:"), " kB");
    return (std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null) / 1024;
}

const Findings = struct { failures: usize = 0, firewall: bool = false };

fn registrationsDir(arena: Allocator, name: []const u8, state_dir: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/github-registrations-{s}", .{ state_dir, name });
}

fn settingsPath(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, settings_dir ++ "/{s}.env", .{name});
}

pub fn main(init: std.process.Init, args: []const [:0]const u8, out: *Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const s: Setup = .{ .arena = arena, .io = io, .out = out };
    request_log.enabled.store(false, .monotonic);
    var o = parseArgs(args) catch |e| return s.stop(.config, "{s}. See zig-runner setup --help", .{switch (e) {
        error.UnknownFlag => "there is a flag it does not know",
        error.MissingFlagValue => "the last flag needs a value",
    }});
    if (o.help) {
        try out.writeAll(usage);
        return @backingInt(Exit.done);
    }
    if (o.url.len == 0) return s.stop(.config, "--url is needed: your repository's page, https://github.com/OWNER/REPO", .{});
    if (isPlaceholder(o.url)) return s.stop(.config, "{s} is the example's address: put your own repository or organization in it", .{o.url});
    const github = try scopeOf(arena, o.url);
    const page: ?ForgePage = if (github == null) forgePage(o.url) orelse return s.stop(.config, "--url must be the page of a repository " ++
        "or an organization, such as https://github.com/OWNER/REPO, or of one on a Gitea or Forgejo instance at the root of " ++
        "its host: https://git.example.com/OWNER/REPO", .{}) else null;
    if (std.mem.eql(u8, o.token, "-")) {
        var buf: [4096]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(io, &buf);
        const line = r.interface.takeDelimiterExclusive('\n') catch "";
        o.token = try arena.dupe(u8, std.mem.trim(u8, line, " \r\t"));
        if (o.token.len == 0) return s.stop(.config, "--token=- found no token on standard input", .{});
    }
    if (!validLabels(o.labels)) return s.stop(.config, "--labels takes letters, digits, dots, dashes and commas", .{});
    if (o.name.len > 0 and !validName(o.name)) return s.stop(.config, "--name takes up to {d} letters, digits, dots, dashes and " ++
        "underscores, and not \"zig\"", .{name_max});
    if (std.os.linux.geteuid() != 0) return s.stop(.config, "it needs root: run it with sudo", .{});
    if (!o.vm and (o.cpus.len > 0 or o.memory.len > 0 or o.overcommit)) return s.stop(.config, "--cpus, --memory and --overcommit go with --vm", .{});
    if (!s.exists("/run/systemd/system")) return s.stop(.config, "this machine does not run systemd. docs/running.md has " ++
        "other ways to run it", .{});
    const target: Target = if (page) |p| target: {
        const platform = s.platformOf(p.instance) catch |e| return s.stop(.github, "{s} does not answer ({t})", .{ p.instance, e });
        break :target s.forgeTarget(platform orelse return s.stop(.config, "{s} is not a Gitea or Forgejo instance: neither one's " ++
            "API answers there", .{p.instance}), p) catch |e| return s.stop(.github, "{s} does not answer ({t})", .{ p.instance, e });
    } else .{
        .platform = .github,
        .scope = github.?,
        .named = github.?,
        .page = try tokenPage(arena, github.?),
    };
    if (o.token.len > 0 and !validToken(o.token)) return s.stop(.config, "--token is not a token. {s} shows one", .{target.page});
    if (o.token.len == 0 and !try Io.File.stdin().isTty(io))
        return s.stop(.config, "there is no terminal to ask at, so --token is needed. {s} shows one", .{target.page});
    if (o.vm) return setup_vm.main(s, o, target, init.environ_map.get("SUDO_USER"));
    if (target.platform == .github and !s.runs(&.{ "openssl", "version" })) return s.stop(.config, "openssl is missing: install it (sudo apt install openssl)", .{});

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", init.environ_map.get("PATH") orelse "/usr/sbin:/usr/bin:/sbin:/bin");
    for (try target.settings(arena)) |line| try environ.put(line[0], line[1]);
    try environ.put("RUNNER_LABELS", o.labels);
    try environ.put("RUNNER_TRUSTED_REFS", "refs/heads/main,refs/tags/v*");
    const state_dir = "/var/lib/zig-runner";
    var name = o.name;
    if (name.len > 0) {
        if (try s.taken(state_dir, name)) return s.stop(.config, "this machine has a runner named {s} already. Choose another " ++
            "--name, or leave it out", .{name});
    } else for (1..1000) |n| {
        name = try nameFor(arena, target.named, n);
        if (validName(name) and !try s.taken(state_dir, name)) break;
    } else return s.stop(.config, "no free name for the runner: give one with --name", .{});
    try environ.put("RUNNER_NAME_PREFIX", name);
    const cfg = Config.load(&environ, &.{"zig-runner"}) catch |e|
        return s.stop(.config, "{s}", .{Config.explain(e) orelse @errorName(e)});

    var found = try s.checkMachine(init, &environ, &cfg);
    if (found.firewall and found.failures == 0) {
        try s.say("  The runner turns on IP forwarding, and this machine has no firewall rule for it: it would pass\n" ++
            "  traffic between its neighbours. Setup can add a rule that drops forwarded traffic, now and at\n" ++
            "  each boot. Jobs still reach the internet. Incus's virtual machines do too. If this machine\n" ++
            "  hosts others, allow their traffic yourself first.", .{});
        if (!o.firewall and !try s.ask("  Add the rule?", false))
            return s.stop(.native, "the rule was not added. Run it again with --firewall to add it", .{});
        if (!s.runs(&.{ "nft", "--version" })) return s.stop(.native, "nft is missing: install it (sudo apt install nftables)", .{});
        if (!s.exists(firewall_path)) try s.write(firewall_path, firewall_unit, .fromMode(0o644));
        if (!s.runs(&.{ "systemctl", "daemon-reload" }) or
            !s.runs(&.{ "systemctl", "enable", "--now", "zig-runner-firewall.service" }))
            return s.stop(.native, "the rule could not be added: systemctl status zig-runner-firewall says why", .{});
        found = try s.checkMachine(init, &environ, &cfg);
    }
    if (found.failures > 0 or found.firewall)
        return s.stop(.native, "fix what the check found above, then run it again. docs/running.md, \"Check the machine\", " ++
            "explains each one", .{});

    var token = if (o.token.len > 0) o.token else try s.findToken(target, init.environ_map.get("SUDO_USER")) orelse
        return s.stop(.config, "no token was given", .{});
    if (!validToken(token)) return s.stop(.config, "that is not a token", .{});
    const credential = isCredential(target.platform, token);
    if (credential and target.platform == .github) {
        var failure: token_cmd.Failure = .{};
        token = s.mint(&cfg, token, &failure) catch |e| return s.stop(.github, "GitHub made no registration token with that " ++
            "personal access token ({t}, HTTP {d}: {s}). It needs \"Administration: Read and write\" on the repository, or " ++
            "\"Self-hosted runners: Read and write\" on the organization", .{ e, @backingInt(failure.status), failure.message });
    }
    const settings_path = try settingsPath(arena, name);
    var writing: []const u8 = "";
    s.place(.{ .state_dir = state_dir }, name, try settingsText(arena, name, target, o.labels), &writing) catch |e|
        return s.stop(.config, "{s} could not be written ({t}). No runner was registered", .{ writing, e });
    // A runner not registered leaves its name free.
    var kept = false;
    defer if (!kept) s.remove(settings_path);
    if (!s.runs(&.{ "systemctl", "daemon-reload" }))
        return s.stop(.config, "systemctl daemon-reload failed. No runner was registered", .{});

    try s.say("Registering with {s} ({s})...", .{ o.url, target.forge() });
    const uts = std.posix.uname();
    const remote = try remoteName(arena, io, std.mem.sliceTo(&uts.nodename, 0), name);
    var made: ?[]const u8 = null;
    const registered = if (target.platform == .github) registered: {
        var refusal: jitconfig.Refusal = .{};
        const answered_name = s.register(&cfg, remote, state_dir, token, &refusal, &made) catch |e|
            return s.unregistered(target, made, state_dir, e);
        break :registered answered_name orelse return s.stop(.github, "GitHub refused the token (HTTP {d}). It lasts an hour and is for one " ++
            "repository or organization: get a new one from the same page and run this again", .{@backingInt(refusal.status)});
    } else registered: {
        var scope: ?[]const u8 = null;
        if (credential) scope = if (page.?.repo.len > 0 or page.?.owner.len == 0)
            target.scope
        else
            (s.ownerScope(target.instance, page.?.owner, token) catch |e| return s.stop(.github, "{s} does not answer ({t})", .{ target.instance, e })) orelse
                return s.stop(.config, "that access token is not valid, or not for {s}: it must be that user's, or of a member of that organization", .{page.?.owner});
        var refusal: forge_poller.Refusal = .{};
        break :registered s.enroll(&cfg, remote, state_dir, token, scope, &refusal, &made) catch |e| switch (e) {
            error.Rejected, error.Unauthenticated => return s.stop(.github, "{s} refused the {s} (HTTP {d}: {s}). {s} shows a registration token", .{
                target.forge(),
                if (credential) @as([]const u8, "access token: it needs the write permission for that page's runners") else "registration token",
                @backingInt(refusal.failure.status),
                refusal.failure.message,
                target.page,
            }),
            else => return s.unregistered(target, made, state_dir, e),
        };
    };
    kept = true;

    const service = try std.fmt.allocPrint(arena, "zig-runner@{s}.service", .{name});
    if (!s.runs(&.{ "systemctl", "enable", "--now", service }) or !try s.staysUp(service)) {
        try s.say("\nThe runner is registered, but its service did not start. Its log says why:\n  journalctl -u zig-runner@{s}", .{name});
        return @backingInt(Exit.internal);
    }
    try s.out.print(@embedFile("embedded/setup-done.txt.fmt"), .{ registered, o.labels, settings_path, name });
    try s.out.flush();
    return @backingInt(Exit.done);
}

const testing = std.testing;

test "an address pasted from the documentation is not a repository" {
    try testing.expect(isPlaceholder("https://github.com/OWNER/REPO"));
    try testing.expect(isPlaceholder("https://github.com/OWNER/REPO/"));
    try testing.expect(isPlaceholder("https://github.com/ORG"));
    try testing.expect(!isPlaceholder("https://github.com/owner/repo"));
    try testing.expect(!isPlaceholder("https://github.com/acme/REPO"));
}

test "setup's flags, and the scope of a page on GitHub" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const o = try parseArgs(&.{ "--url", "https://github.com/o/r", "--token=T", "--firewall" });
    try testing.expectEqualStrings("https://github.com/o/r", o.url);
    try testing.expectEqualStrings("T", o.token);
    try testing.expect(o.firewall);
    try testing.expectEqualStrings("self-hosted,linux,zig", o.labels);
    const vm = try parseArgs(&.{ "--vm", "--cpus=2", "--memory", "4GiB", "--overcommit" });
    try testing.expect(vm.vm and vm.overcommit and !o.vm);
    try testing.expectEqualStrings("2", vm.cpus);
    try testing.expectEqualStrings("4GiB", vm.memory);
    try testing.expectEqual(8052, memTotalMib("MemTotal:        8245632 kB\nMemFree: 1 kB\n").?);
    try testing.expectError(error.UnknownFlag, parseArgs(&.{"--tokn=T"}));
    try testing.expectError(error.MissingFlagValue, parseArgs(&.{"--url"}));

    try testing.expectEqualStrings("o/r", (try scopeOf(arena, "https://github.com/o/r")).?);
    try testing.expectEqualStrings("o/r.js", (try scopeOf(arena, "https://github.com/o/r.js.git/")).?);
    try testing.expectEqualStrings("org:acme", (try scopeOf(arena, "https://github.com/acme")).?);
    for ([_][]const u8{ "https://github.com/", "https://github.com/o/r/settings", "https://git.example/o/r", "o/r", "https://github.com/o/r\nX=1" }) |bad|
        try testing.expectEqual(@as(?[]const u8, null), try scopeOf(arena, bad));
    try testing.expectEqualStrings("https://github.com/o/r/settings/actions/runners/new", try tokenPage(arena, "o/r"));
    try testing.expectEqualStrings("https://github.com/organizations/acme/settings/actions/runners/new", try tokenPage(arena, "org:acme"));
    try testing.expectEqualStrings("repos/o/r/actions/runners/registration-token", try tokenPath(arena, "o/r"));
    try testing.expectEqualStrings("orgs/acme/actions/runners/registration-token", try tokenPath(arena, "org:acme"));
    try testing.expect(validLabels("self-hosted,gpu.a100"));
    try testing.expect(!validLabels("a\nRUNNER_TRUSTED_REFS=*"));
}

test "setup takes the token alone or the page's whole command, and tells a credential from it" {
    try testing.expectEqualStrings("ATOKEN", tokenIn("ATOKEN").?);
    try testing.expectEqualStrings("ATOKEN", tokenIn("./config.sh --url https://github.com/o/r --token ATOKEN").?);
    try testing.expectEqualStrings("ATOKEN", tokenIn("--token ATOKEN --labels x").?);
    try testing.expectEqual(@as(?[]const u8, null), tokenIn(""));
    try testing.expect(validToken("A_TOKEN-1") and !validToken("") and !validToken("A\r\nX: y"));
    for ([_][]const u8{ "ghp_abc", "gho_abc", "github_pat_abc" }) |t| try testing.expect(isCredential(.github, t));
    for ([_][]const u8{ "ATOKEN", "GHP_ABC", "gh", "ghost" }) |t| try testing.expect(!isCredential(.github, t));
    // As Gitea 28 and Forgejo 16 make them.
    for ([_]Platform{ .gitea, .forgejo }) |p| {
        try testing.expect(isCredential(p, "9f0a1b2c3d4e5f60718293a4b5c6d7e8f9012345"));
        for ([_][]const u8{ "9ZbbZZz1ZZZz2ZZzzZzzZZZ34ZZ5zzzZZ6z7z8ZZ", "Zz9Z99z9zZ_zzZzzzZZzZZzZ9ZZZZ9zZ9zZz9-_z9Zz", "9f0a" }) |t|
            try testing.expect(!isCredential(p, t));
    }
    try testing.expect(answered("", true) and !answered("", false) and answered("Yes", false) and !answered("n", true));
}

test "each runner on a machine has a name, a settings file and a service of its own" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try testing.expectEqualStrings("test-repo", try nameFor(arena, "o/test-repo", 1));
    try testing.expectEqualStrings("test-repo-2", try nameFor(arena, "o/test-repo", 2));
    try testing.expectEqualStrings("acme-3", try nameFor(arena, "org:acme", 3));
    try testing.expectEqualStrings("github", try nameFor(arena, "o/.github", 1));
    for (1..12) |n| try testing.expect(validName(try nameFor(arena, "o/a-repository-with-quite-a-long-name", n)));
    for ([_][]const u8{ "", "zig", "-x", "a/b", "a b", "a%i", "0123456789012345678901234" }) |bad| try testing.expect(!validName(bad));
    const on_github = try remoteName(arena, testing.io, "build_box.example.a-long-domain.net", "0123456789012345678901-9");
    try testing.expect(on_github.len <= 64 and std.mem.startsWith(u8, on_github, "build-box-example-a-long"));

    const text = try templateUnit(arena);
    for ([_][]const u8{ "EnvironmentFile=/etc/zig-runner/%i.env\n", "runner %i\n", " zig-runner-firewall.service\n", "KillMode=mixed\n" }) |has|
        try testing.expect(std.mem.indexOf(u8, text, has) != null);
    try testing.expect(std.mem.indexOf(u8, text, "zig-runner.env") == null);
}

test "setup opens a browser only on the desktop of the user who ran it" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const env = (try desktopIn(a.allocator(), "HOME=/home/u\x00WAYLAND_DISPLAY=wayland-0\x00XDG_RUNTIME_DIR=/run/user/1000\x00")).?;
    try testing.expectEqual(@as(usize, 2), env.len);
    try testing.expectEqualStrings("WAYLAND_DISPLAY=wayland-0", env[0]);
    // Where a snap's browser is listed, as Ubuntu's Firefox is.
    const snap = (try desktopIn(a.allocator(), "DISPLAY=:0\x00AWS_SECRET_ACCESS_KEY=x\x00XDG_DATA_DIRS=/usr/share/:/var/lib/snapd/desktop\x00")).?;
    try testing.expectEqual(@as(usize, 2), snap.len);
    try testing.expectEqualStrings("XDG_DATA_DIRS=/usr/share/:/var/lib/snapd/desktop", snap[1]);
    // A server; a forwarded or left-over display over ssh.
    try testing.expectEqual(null, try desktopIn(a.allocator(), "HOME=/home/u\x00DISPLAY=\x00XDG_RUNTIME_DIR=/run/user/1000\x00"));
    try testing.expectEqual(null, try desktopIn(a.allocator(), "DISPLAY=:0\x00SSH_CONNECTION=10.0.0.1 1 10.0.0.2 22\x00"));
    var out: Io.Writer.Allocating = .init(a.allocator());
    const s: Setup = .{ .arena = a.allocator(), .io = testing.io, .out = &out.writer };
    const pid = std.os.linux.getpid();
    try testing.expectEqualStrings(try std.fmt.allocPrint(a.allocator(), "{d}", .{pid}), statusField(s.proc(pid, "status").?, "Pid:"));
    try testing.expectEqualStrings("7", statusField("Name:\tsudo\nPPid:\t7\n", "PPid:"));
}

test "setup's settings load, and trust main and version tags alone" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const env_file = @import("env_file.zig");
    var environ: std.process.Environ.Map = .init(arena);
    try env_file.apply(&environ, try env_file.parse(arena, try settingsText(arena, "r-2", .{ .platform = .github, .scope = "o/r", .named = "o/r", .page = "" }, "self-hosted,zig")));
    const cfg = try Config.load(&environ, &.{"zig-runner"});
    try testing.expect(cfg.github_registrations);
    try testing.expectEqualStrings("r", cfg.scope.repo.name);
    try testing.expectEqualStrings("self-hosted,zig", cfg.labels);
    try testing.expectEqualStrings("r-2", cfg.name_prefix);
    try testing.expectEqualStrings("refs/heads/main,refs/tags/v*", cfg.trusted_refs);
    try testing.expectEqualStrings("", cfg.github_registration_token);
}

test "setup keeps the runner it registers where the service claims it, and not the token" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    // The runner's key is made by openssl: none here, nothing to register with.
    _ = registration.newKey(arena, io) catch return error.SkipZigTest;
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const state = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "state" });
    var buf: [64]u8 = undefined;
    const cfg: Config = .{
        .gh_token = "",
        .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
        .github_registrations = true,
        .name_prefix = "r-2",
        .github_api = try arena.dupe(u8, server.url(&buf, "127.0.0.1", "")),
    };
    var out: Io.Writer.Allocating = .init(arena);
    const s: Setup = .{ .arena = arena, .io = io, .out = &out.writer };
    var refusal: jitconfig.Refusal = .{};
    try testing.expect(!try s.taken(state, "r-2"));
    var failure: token_cmd.Failure = .{};
    const token = try s.mint(&cfg, "ghp_test", &failure);
    var made: ?[]const u8 = null;
    try testing.expectEqualStrings("AREGTOKEN", token);
    const name = (try s.register(&cfg, "host-r-2-0", state, token, &refusal, &made)).?;
    try testing.expect(try s.taken(state, "r-2"));
    try testing.expect(!try s.taken(state, "r-3"));
    const dir = try registrationsDir(arena, "r-2", state);
    var claimed = (try registration.claim(arena, io, dir)).?;
    defer claimed.release(io);
    try testing.expectEqualStrings(name, claimed.jit.runner_name);
    const file = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ dir, name });
    const text = try Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 16));
    try testing.expect(std.mem.indexOf(u8, text, "AREGTOKEN") == null and std.mem.indexOf(u8, text, "ghp_test") == null);
}

test "what the service needs is written before the runner is registered, and a failure leaves its name free" {
    var r: ForgeRig = undefined;
    try r.init();
    defer r.deinit();
    const arena = r.arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var at: Place = .{
        .state_dir = try std.fs.path.join(arena, &.{ root, "state" }),
        .program = try std.fs.path.join(arena, &.{ root, "bin/zig-runner" }),
        .unit = try std.fs.path.join(arena, &.{ root, "units/zig-runner@.service" }),
        .settings_dir = try std.fs.path.join(arena, &.{ root, "etc" }),
    };
    const settings = try std.fs.path.join(arena, &.{ at.settings_dir, "app.env" });
    var path: []const u8 = "";
    // No directory of systemd's to write the unit in.
    try testing.expectError(error.FileNotFound, r.s.place(at, "app", "A=1\n", &path));
    try testing.expectEqualStrings(at.unit, path);
    try testing.expect(!r.s.exists(settings));
    try tmp.dir.createDir(io, "units", .default_dir);
    try r.s.place(at, "app", "A=1\n", &path);
    for ([_][]const u8{ at.program, at.unit, settings }) |p| try testing.expect(r.s.exists(p));

    // Registered, and its key not kept: named, for its removal.
    at.state_dir = settings;
    try r.server.reply("Register", "200 OK", "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-r\",\"token\":\"key-r\",\"name\":\"host-app-0\"}}");
    const target = try r.s.forgeTarget(.gitea, .{ .instance = r.url, .owner = "acme", .repo = "app" });
    var environ: std.process.Environ.Map = .init(arena);
    try @import("env_file.zig").apply(&environ, try @import("env_file.zig").parse(arena, try settingsText(arena, "app", target, "zig")));
    const cfg = try Config.load(&environ, &.{"zig-runner"});
    var refusal: forge_poller.Refusal = .{};
    var made: ?[]const u8 = null;
    if (r.s.enroll(&cfg, "host-app-0", at.state_dir, "given", null, &refusal, &made)) |_| return error.TestUnexpectedResult else |e| {
        _ = try r.s.unregistered(target, made, at.state_dir, e);
    }
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "Gitea has the runner host-app-0, but its key could not be kept") != null);
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "key-r") == null);
}

test "a page on another host is a Gitea or Forgejo instance's: its scope's page of runners" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const repo = forgePage("https://git.example.com:3000/acme/app.git/").?;
    try testing.expectEqualStrings("https://git.example.com:3000", repo.instance);
    try testing.expectEqualStrings("acme", repo.owner);
    try testing.expectEqualStrings("app", repo.repo);
    const owner = forgePage("http://10.0.0.2:3000/acme").?;
    try testing.expectEqualStrings("acme", owner.owner);
    try testing.expectEqualStrings("", owner.repo);
    for ([_][]const u8{ "https://git.example.com", "https://git.example.com/" }) |all|
        try testing.expectEqualStrings("", forgePage(all).?.owner);
    for ([_][]const u8{
        "git.example.com/o/r",              "ftp://git.example.com/o/r",      "https:///o/r",              "https://git.example.com/sub/o/r",
        "https://git.example.com/o/r\nX=1", "https://git.example.com\nX=1/o", "https://u@git.example/o",   "https://github.com/o/r/settings",
        "http://github.com/o/r",            "https://GitHub.com/o/r",         "https://git.example/o/r?x",
    }) |bad| try testing.expectEqual(null, forgePage(bad));

    const pages = [_]struct { Platform, []const u8, []const u8 }{
        .{ .gitea, "repo:acme/app", "https://g/acme/app/settings/actions/runners" },
        .{ .forgejo, "org:acme", "https://g/org/acme/settings/actions/runners" },
        .{ .forgejo, "user", "https://g/user/settings/actions/runners" },
        .{ .gitea, "admin", "https://g/-/admin/actions/runners" },
        .{ .forgejo, "admin", "https://g/admin/actions/runners" },
    };
    for (pages) |p| try testing.expectEqualStrings(p[2], try forgeTokenPage(arena, p[0], "https://g", p[1]));
}

const forge_server = @import("testing/gitea_testserver.zig");

/// A `Setup` against a fake instance.
const ForgeRig = struct {
    server: forge_server.Server = undefined,
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating = undefined,
    url: []const u8 = undefined,
    s: Setup = undefined,

    fn init(r: *ForgeRig) !void {
        r.* = .{ .arena = .init(testing.allocator) };
        const arena = r.arena.allocator();
        try r.server.start();
        var buf: [64]u8 = undefined;
        r.url = try arena.dupe(u8, r.server.url(&buf));
        r.out = .init(arena);
        r.s = .{ .arena = arena, .io = testing.io, .out = &r.out.writer };
    }

    fn deinit(r: *ForgeRig) void {
        r.server.stop();
        r.arena.deinit();
    }
};

test "setup tells Forgejo from Gitea, and neither from another site" {
    // What `/api/forgejo/v1/version` and `/api/v1/version` answer.
    const version = "{\"version\":\"16.0.7+gitea-1.22.0\"}";
    const cases = [_]struct { [2][]const u8, [2][]const u8, ?Platform }{
        .{ .{ "200 OK", version }, .{ "200 OK", version }, .forgejo },
        .{ .{ "404 Not Found", "Not Found" }, .{ "200 OK", version }, .gitea },
        .{ .{ "403 Forbidden", "{}" }, .{ "403 Forbidden", "{}" }, .forgejo },
        .{ .{ "404 Not Found", "" }, .{ "401 Unauthorized", "{}" }, .gitea },
        .{ .{ "200 OK", "<html>" }, .{ "200 OK", "<html>" }, null },
        .{ .{ "404 Not Found", "" }, .{ "404 Not Found", "" }, null },
    };
    for (cases) |c| {
        var r: ForgeRig = undefined;
        try r.init();
        defer r.deinit();
        try r.server.reply("", c[0][0], c[0][1]);
        try r.server.reply("version", c[1][0], c[1][1]);
        try testing.expectEqual(c[2], try r.s.platformOf(r.url));
    }
}

test "the scope of an owner's page: an organization, or the user, whom an access token must be" {
    var r: ForgeRig = undefined;
    try r.init();
    defer r.deinit();
    try r.server.replyAlways("orgs/acme", "200 OK", "{}");
    try r.server.replyAlways("orgs/Ann", "404 Not Found", "{}");
    try r.server.replyAlways("users/Ann", "200 OK", "{}");
    try r.server.replyAlways("orgs/hidden", "404 Not Found", "{}");
    try r.server.replyAlways("users/hidden", "404 Not Found", "{}");
    try r.server.replyAlways("user", "200 OK", "{\"login\":\"ann\"}");
    for ([_]?[]const u8{ null, "tok" }) |token| {
        try testing.expectEqualStrings("org:acme", (try r.s.ownerScope(r.url, "acme", token)).?);
        try testing.expectEqualStrings("user", (try r.s.ownerScope(r.url, "Ann", token)).?);
    }
    try testing.expectEqualStrings("org:hidden", (try r.s.ownerScope(r.url, "hidden", null)).?);
    // Another user's: `user` would add the runner to the token's own account.
    try testing.expectEqual(null, try r.s.ownerScope(r.url, "hidden", "tok"));
}

test "setup keeps the Gitea or Forgejo runner it registers where the service looks, and neither token" {
    const reg = "{\"runner\":{\"id\":\"7\",\"uuid\":\"uuid-r\",\"token\":\"key-r\",\"name\":\"host-app-0\"}}";
    const env_file = @import("env_file.zig");
    for ([_]Platform{ .gitea, .forgejo }) |platform| for ([_]bool{ false, true }) |credential| {
        var r: ForgeRig = undefined;
        try r.init();
        defer r.deinit();
        const arena = r.arena.allocator();
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const state = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), "state" });
        const target = try r.s.forgeTarget(platform, .{ .instance = r.url, .owner = "acme", .repo = "app" });
        var environ: std.process.Environ.Map = .init(arena);
        const text = try settingsText(arena, "app", target, "self-hosted,zig");
        try env_file.apply(&environ, try env_file.parse(arena, text));
        const cfg = try Config.load(&environ, &.{"zig-runner"});
        try testing.expectEqual(platform, cfg.platform);
        try testing.expectEqualStrings(r.url, cfg.gitea_url);
        try testing.expectEqualStrings("refs/heads/main,refs/tags/v*", cfg.trusted_refs);

        const runners = "repos/acme/app/actions/runners";
        try r.server.replyAlways("Register", "200 OK", reg);
        try r.server.replyAlways(runners ++ "/registration-token", "200 OK", "{\"token\":\"made-reg\"}");
        try r.server.replyAlways(runners, "201 Created", "{\"id\":8,\"uuid\":\"uuid-c\",\"token\":\"key-c\"}");
        try testing.expect(!try r.s.taken(state, "app"));
        var refusal: forge_poller.Refusal = .{};
        var made: ?[]const u8 = null;
        const name = try r.s.enroll(&cfg, "host-app-0", state, "given", if (credential) target.scope else null, &refusal, &made);
        try testing.expectEqualStrings("host-app-0", name);
        try testing.expect(try r.s.taken(state, "app") and !try r.s.taken(state, "app-2"));
        const kept = (try forge_state.load(arena, testing.io, state, try forge_state.fileName(arena, cfg.name_prefix))).?;
        const outright = credential and platform == .forgejo;
        try testing.expectEqualStrings(if (outright) "key-c" else "key-r", kept.token);
        try testing.expectEqualStrings(cfg.gitea_url, kept.url);
        if (!outright) try testing.expect(std.mem.indexOf(u8, r.server.nth("Register", 0).body, if (credential) "\"made-reg\"" else "\"given\"") != null);
        if (credential) try testing.expectEqualStrings("Bearer given", r.server.nth(if (outright) runners else runners ++ "/registration-token", 0).authorization);
        const file = try std.fs.path.join(arena, &.{ state, try forge_state.fileName(arena, "app") });
        const saved = try Io.Dir.cwd().readFileAlloc(testing.io, file, arena, .limited(1 << 16));
        for ([_][]const u8{ "given", "made-reg" }) |t|
            try testing.expect(std.mem.indexOf(u8, saved, t) == null and std.mem.indexOf(u8, text, t) == null);
    };
}
