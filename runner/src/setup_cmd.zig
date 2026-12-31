//! `zig-runner setup`: one more runner on this machine, in one command. It checks the machine,
//! registers a runner with a registration token (given, made with the `gh` CLI's login, or pasted), writes its settings, installs this
//! program and a systemd unit, and starts the service.
//!
//! Each runner is a service of its own, `zig-runner@NAME`, with its settings in
//! `/etc/zig-runner/NAME.env`. NAME is its `RUNNER_NAME_PREFIX` too, which keeps its registration and
//! learned job sizes apart; the runners share the store, the slots and the memory budget, as any
//! pools on one machine do.
//!
//! Nothing is written before the machine is ready and GitHub has taken the token. The token is used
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

pub const command = "setup";

const program_path = "/usr/local/bin/zig-runner";
const settings_dir = "/etc/zig-runner";
const unit_path = "/etc/systemd/system/zig-runner@.service";
const firewall_path = "/etc/systemd/system/zig-runner-firewall.service";
const unit = @embedFile("service_unit");

/// The rule docs/running.md gives for `forward-policy`, made again at each boot. After
/// nftables.service, whose start empties the ruleset.
const firewall_unit =
    \\[Unit]
    \\Description=Drop traffic this machine would pass between its neighbours (zig-runner setup)
    \\After=nftables.service
    \\
    \\[Service]
    \\Type=oneshot
    \\RemainAfterExit=yes
    \\ExecStart=nft "add table ip filter; add chain ip filter FORWARD { type filter hook forward priority 0; policy drop; }"
    \\
    \\[Install]
    \\WantedBy=multi-user.target
    \\
;

pub const usage =
    \\Usage: sudo zig-runner setup --url=URL [--token=TOKEN] [--name=NAME] [--labels=LABELS] [--firewall]
    \\
    \\Adds a self-hosted runner to this machine and starts it as a systemd service of its own.
    \\Each run adds one more, for the same repository or another.
    \\
    \\  --url=URL        https://github.com/OWNER/REPO, or https://github.com/ORG
    \\  --token=TOKEN    a runner registration token. Without it, setup offers to make one with
    \\                   your GitHub login (the gh CLI), or shows the page to copy it from.
    \\                   A personal access token works too: setup makes one with it, which needs
    \\                   "Administration: Read and write" on the repository ("Self-hosted runners:
    \\                   Read and write" on an organization). Neither is kept
    \\  --name=NAME      the runner's name here (default the repository's, then REPO-2, REPO-3)
    \\  --labels=LABELS  what jobs name in runs-on (default self-hosted,linux,zig)
    \\  --firewall       add the firewall rule a machine without one needs, without asking
    \\
    \\For Gitea and Forgejo, see docs/gitea.md.
    \\
;

pub const Options = struct {
    url: []const u8 = "",
    token: []const u8 = "",
    name: []const u8 = "",
    labels: []const u8 = (Config{ .gh_token = "", .scope = .{ .org = "" } }).labels,
    firewall: bool = false,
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

fn settingsText(arena: Allocator, name: []const u8, scope: []const u8, labels: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\# Written by zig-runner setup. Every setting: https://github.com/Open-Blue/zig-runner/blob/main/deploy/runner.env.example
        \\GH_SCOPE={s}
        \\RUNNER_NAME_PREFIX={s}
        \\RUNNER_GITHUB_REGISTRATIONS=true
        \\RUNNER_LABELS={s}
        \\# Only jobs from these branches and tags run; any other job fails.
        \\RUNNER_TRUSTED_REFS=refs/heads/main,refs/tags/v*
        \\
    , .{ scope, name, labels });
}

/// The most a runner's name has here: GitHub's 64 also hold the machine's name and a suffix.
const name_max = 24;

/// An address of the documentation, pasted as it is.
fn isPlaceholder(url: []const u8) bool {
    const page = std.mem.trimEnd(u8, url, "/");
    return std.mem.endsWith(u8, page, "/OWNER/REPO") or std.mem.endsWith(u8, page, "/ORG");
}

/// It goes into a file's, a systemd unit's and GitHub's name as it is. `zig` is the name of the
/// runner in `/etc/zig-runner.env`, installed by hand.
fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > name_max or !std.ascii.isAlphanumeric(name[0]) or std.mem.eql(u8, name, "zig")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_.", c) == null) return false;
    return true;
}

/// The `n`th name to try for a runner of `scope`: `REPO`, `REPO-2`, `REPO-3`.
fn nameFor(arena: Allocator, scope: []const u8, n: usize) Allocator.Error![]const u8 {
    const from = if (std.mem.lastIndexOfAny(u8, scope, "/:")) |i| i + 1 else 0;
    var base = std.mem.trimStart(u8, scope[from..], "-_.");
    if (base.len == 0) base = "runner";
    if (n == 1 and base.len <= name_max) return base;
    const suffix = if (n == 1) "" else try std.fmt.allocPrint(arena, "-{d}", .{n});
    return std.fmt.allocPrint(arena, "{s}{s}", .{ base[0..@min(base.len, name_max - suffix.len)], suffix });
}

/// The runner's name on GitHub: this machine's, `name`, and a suffix no other has.
fn githubName(arena: Allocator, io: Io, host: []const u8, name: []const u8) Allocator.Error![]const u8 {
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

/// One set-up, with where it writes to: another directory in the tests.
const Setup = struct {
    arena: Allocator,
    io: Io,
    out: *Io.Writer,

    fn say(s: Setup, comptime fmt: []const u8, args: anytype) !void {
        try s.out.print(fmt ++ "\n", args);
        try s.out.flush();
    }

    fn stop(s: Setup, code: Exit, comptime fmt: []const u8, args: anytype) !u8 {
        try s.say("\nNot set up: " ++ fmt, args);
        return @backingInt(code);
    }

    fn exists(s: Setup, path: []const u8) bool {
        Io.Dir.cwd().access(s.io, path, .{}) catch |e| return e != error.FileNotFound;
        return true;
    }

    fn runs(s: Setup, argv: []const []const u8) bool {
        const r = std.process.run(s.arena, s.io, .{ .argv = argv, .stdout_limit = .limited(1 << 20) }) catch return false;
        return r.term == .exited and r.term.exited == 0;
    }

    /// Created, never opened: nothing already at the path is written over.
    fn write(s: Setup, path: []const u8, text: []const u8, permissions: Io.File.Permissions) !void {
        var f = try Io.Dir.cwd().createFile(s.io, path, .{ .exclusive = true, .permissions = permissions });
        defer f.close(s.io);
        try f.writeStreamingAll(s.io, text);
    }

    /// Whether a runner here has `name`, or left its registration.
    fn taken(s: Setup, state_dir: []const u8, name: []const u8) !bool {
        return s.exists(try settingsPath(s.arena, name)) or s.exists(try registrationsDir(s.arena, name, state_dir));
    }

    /// A registration token made with `credential`, which only this call sees.
    fn mint(s: Setup, cfg: *const Config, credential: []const u8, failure: *token_cmd.Failure) ![]const u8 {
        var with = cfg.*;
        with.gh_token = credential;
        return (try token_cmd.mintGithub(s.arena, s.io, &with, failure)).token;
    }

    /// Registers the runner `name` for `cfg` and keeps it where the service looks
    /// (`loop.claimOrRegister`): its name, or null when GitHub refused, with why in `refusal`.
    fn register(s: Setup, cfg: *const Config, name: []const u8, state_dir: []const u8, token: []const u8, refusal: *jitconfig.Refusal) !?[]const u8 {
        const key = try registration.newKey(s.arena, s.io);
        const jit = registration.register(s.arena, s.io, cfg, token, name, key, refusal) catch |e| switch (e) {
            error.RegistrationRefused => return null,
            else => return e,
        };
        try Io.Dir.cwd().createDirPath(s.io, state_dir);
        var kept = try registration.save(s.arena, s.io, try registrationsDir(s.arena, cfg.name_prefix, state_dir), jit);
        kept.release(s.io);
        return jit.runner_name;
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
    fn install(s: Setup) !void {
        if (s.exists(program_path)) return;
        const self = try std.process.executablePathAlloc(s.io, s.arena);
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(s.io, std.fs.path.dirname(program_path).?);
        try cwd.copyFile(self, cwd, program_path, s.io, .{ .permissions = .fromMode(0o755) });
    }

    /// Whether the service is still up after 10 s: a runner GitHub or the machine refuses stops sooner.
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

    /// A registration token for `scope`: made with the user's `gh` login when they agree, else pasted.
    /// Null when neither gave one.
    fn findToken(s: Setup, scope: []const u8, sudo_user: ?[]const u8) !?[]const u8 {
        var said: []const u8 = "";
        if (try s.gh(sudo_user, &.{ "user", "--jq", ".login" }, &said)) |login| {
            if (try s.ask(try std.fmt.allocPrint(s.arena, "Use your GitHub login (gh, as {s}) to register this runner?", .{login}), true)) {
                if (try s.gh(sudo_user, &.{ "-X", "POST", try tokenPath(s.arena, scope), "--jq", ".token" }, &said)) |t| return t;
                try s.say("  gh could not make a token: {s}", .{said});
            }
        }
        const page = try tokenPage(s.arena, scope);
        if (sudo_user) |u| if (try s.desktop()) |env| {
            try s.out.print("Press Enter to open {s} in your browser: ", .{page});
            const line = try s.readLine() orelse return null;
            // Pasted already, from a page opened by hand.
            if (line.len > 0) return tokenIn(line);
            try s.openPage(u, env, page);
            try s.out.writeAll(token_hint);
            return tokenIn(try s.readLine() orelse return null);
        };
        try s.say("Open this page in a browser:\n  {s}", .{page});
        try s.out.writeAll(token_hint);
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
fn validToken(token: []const u8) bool {
    for (token) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return token.len > 0;
}

/// A GitHub credential (`ghp_`, `github_pat_`, `gho_`...), which makes a registration token but is not one.
fn isCredential(token: []const u8) bool {
    return std.mem.startsWith(u8, token, "github_pat_") or
        (token.len > 4 and std.mem.startsWith(u8, token, "gh") and token[3] == '_');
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
    const o = parseArgs(args) catch |e| return s.stop(.config, "{s}. See zig-runner setup --help", .{switch (e) {
        error.UnknownFlag => "there is a flag it does not know",
        error.MissingFlagValue => "the last flag needs a value",
    }});
    if (o.help) {
        try out.writeAll(usage);
        return @backingInt(Exit.done);
    }
    if (o.url.len == 0) return s.stop(.config, "--url is needed: your repository's page, https://github.com/OWNER/REPO", .{});
    if (isPlaceholder(o.url)) return s.stop(.config, "{s} is the example's address: put your own repository or organization in it", .{o.url});
    const scope = try scopeOf(arena, o.url) orelse return s.stop(.config, "--url must be https://github.com/OWNER/REPO or " ++
        "https://github.com/ORG (Gitea and Forgejo: docs/gitea.md)", .{});
    if (o.token.len > 0 and !validToken(o.token)) return s.stop(.config, "--token is not a token. {s} shows one", .{try tokenPage(arena, scope)});
    if (o.token.len == 0 and !try Io.File.stdin().isTty(io))
        return s.stop(.config, "there is no terminal to ask at, so --token is needed. {s} shows one", .{try tokenPage(arena, scope)});
    if (!validLabels(o.labels)) return s.stop(.config, "--labels takes letters, digits, dots, dashes and commas", .{});
    if (o.name.len > 0 and !validName(o.name)) return s.stop(.config, "--name takes up to {d} letters, digits, dots, dashes and " ++
        "underscores, and not \"zig\"", .{name_max});
    if (std.os.linux.geteuid() != 0) return s.stop(.config, "it needs root: run it with sudo", .{});
    if (!s.exists("/run/systemd/system")) return s.stop(.config, "this machine does not run systemd. docs/running.md has " ++
        "other ways to run it", .{});
    if (!s.runs(&.{ "openssl", "version" })) return s.stop(.config, "openssl is missing: install it (sudo apt install openssl)", .{});

    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("PATH", init.environ_map.get("PATH") orelse "/usr/sbin:/usr/bin:/sbin:/bin");
    try environ.put("GH_SCOPE", scope);
    try environ.put("RUNNER_GITHUB_REGISTRATIONS", "true");
    try environ.put("RUNNER_LABELS", o.labels);
    try environ.put("RUNNER_TRUSTED_REFS", "refs/heads/main,refs/tags/v*");
    const state_dir = "/var/lib/zig-runner";
    var name = o.name;
    if (name.len > 0) {
        if (try s.taken(state_dir, name)) return s.stop(.config, "this machine has a runner named {s} already. Choose another " ++
            "--name, or leave it out", .{name});
    } else for (1..1000) |n| {
        name = try nameFor(arena, scope, n);
        if (validName(name) and !try s.taken(state_dir, name)) break;
    } else return s.stop(.config, "no free name for the runner: give one with --name", .{});
    try environ.put("RUNNER_NAME_PREFIX", name);
    const cfg = Config.load(&environ, &.{"zig-runner"}) catch |e|
        return s.stop(.config, "{s}", .{Config.explain(e) orelse @errorName(e)});

    var found = try s.checkMachine(init, &environ, &cfg);
    if (found.firewall and found.failures == 0) {
        try s.say("  The runner turns on IP forwarding, and this machine has no firewall rule for it: it would pass\n" ++
            "  traffic between its neighbours. Setup can add a rule that drops forwarded traffic, now and at\n" ++
            "  each boot. Jobs still reach the internet. If this machine hosts virtual machines, allow their\n" ++
            "  traffic yourself first.", .{});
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

    var token = if (o.token.len > 0) o.token else try s.findToken(scope, init.environ_map.get("SUDO_USER")) orelse
        return s.stop(.config, "no token was given", .{});
    if (!validToken(token)) return s.stop(.config, "that is not a token", .{});
    if (isCredential(token)) {
        var failure: token_cmd.Failure = .{};
        token = s.mint(&cfg, token, &failure) catch |e| return s.stop(.github, "GitHub made no registration token with that " ++
            "personal access token ({t}, HTTP {d}: {s}). It needs \"Administration: Read and write\" on the repository, or " ++
            "\"Self-hosted runners: Read and write\" on the organization", .{ e, @backingInt(failure.status), failure.message });
    }
    try s.say("Registering with {s}...", .{o.url});
    var refusal: jitconfig.Refusal = .{};
    const uts = std.posix.uname();
    const on_github = try githubName(arena, io, std.mem.sliceTo(&uts.nodename, 0), name);
    const registered = s.register(&cfg, on_github, state_dir, token, &refusal) catch |e|
        return s.stop(.github, "the runner could not be registered ({t})", .{e});
    if (registered == null) return s.stop(.github, "GitHub refused the token (HTTP {d}). It lasts an hour and is for one repository or " ++
        "organization: get a new one from the same page and run this again", .{@backingInt(refusal.status)});

    try s.install();
    const settings_path = try settingsPath(arena, name);
    _ = try Io.Dir.cwd().createDirPathStatus(io, settings_dir, .fromMode(0o700));
    try s.write(settings_path, try settingsText(arena, name, scope, o.labels), .fromMode(0o600));
    if (!s.exists(unit_path)) try s.write(unit_path, try templateUnit(arena), .fromMode(0o644));
    const service = try std.fmt.allocPrint(arena, "zig-runner@{s}.service", .{name});
    if (!s.runs(&.{ "systemctl", "daemon-reload" }) or !s.runs(&.{ "systemctl", "enable", "--now", service }) or
        !try s.staysUp(service))
    {
        try s.say("\nThe runner is registered, but its service did not start. Its log says why:\n  journalctl -u zig-runner@{s}", .{name});
        return @backingInt(Exit.internal);
    }
    try s.say(
        \\
        \\Done: runner {s} is registered and its service is running.
        \\  It runs jobs with:  runs-on: [{s}]
        \\  It takes jobs from: main and tags starting with v. Any other job, pull requests too, fails.
        \\  Settings:           {s}
        \\  Log:                journalctl -u zig-runner@{s} -f
        \\Run setup again to add another runner to this machine.
    , .{ registered.?, o.labels, settings_path, name });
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
    for ([_][]const u8{ "ghp_abc", "gho_abc", "github_pat_abc" }) |t| try testing.expect(isCredential(t));
    for ([_][]const u8{ "ATOKEN", "GHP_ABC", "gh", "ghost" }) |t| try testing.expect(!isCredential(t));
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
    const on_github = try githubName(arena, testing.io, "build_box.example.a-long-domain.net", "0123456789012345678901-9");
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
    try env_file.apply(&environ, try env_file.parse(arena, try settingsText(arena, "r-2", "o/r", "self-hosted,zig")));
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
    try testing.expectEqualStrings("AREGTOKEN", token);
    const name = (try s.register(&cfg, "host-r-2-0", state, token, &refusal)).?;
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
