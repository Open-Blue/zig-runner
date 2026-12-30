//! `zig-runner setup`: a new machine's first runner, in one command. It checks the machine,
//! registers a runner with a registration token, writes `/etc/zig-runner.env`, installs this program
//! and the systemd unit (`deploy/zig-runner.service`, in the binary), and starts the service.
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

pub const command = "setup";

const program_path = "/usr/local/bin/zig-runner";
const settings_path = "/etc/zig-runner.env";
const unit_path = "/etc/systemd/system/zig-runner.service";
const firewall_path = "/etc/systemd/system/zig-runner-firewall.service";
const unit = @embedFile("service_unit");

/// The rule docs/running.md gives for `forward-policy`, made again at each boot. After
/// nftables.service, whose start empties the ruleset.
const firewall_unit =
    \\[Unit]
    \\Description=Drop traffic this machine would pass between its neighbours (zig-runner setup)
    \\After=nftables.service
    \\Before=zig-runner.service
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
    \\Usage: sudo zig-runner setup --url=URL --token=TOKEN [--labels=LABELS] [--firewall]
    \\
    \\Sets this machine up as a self-hosted runner and starts it as a systemd service.
    \\
    \\  --url=URL        https://github.com/OWNER/REPO, or https://github.com/ORG
    \\  --token=TOKEN    the token from Settings, Actions, Runners, "New self-hosted runner";
    \\                   it lasts an hour, is used once and is not kept
    \\  --labels=LABELS  what jobs name in runs-on (default self-hosted,linux,zig)
    \\  --firewall       add the firewall rule a machine without one needs, without asking
    \\
    \\For Gitea and Forgejo, see docs/gitea.md.
    \\
;

pub const Options = struct {
    url: []const u8 = "",
    token: []const u8 = "",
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

fn settingsText(arena: Allocator, scope: []const u8, labels: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena,
        \\# Written by zig-runner setup. Every setting: https://github.com/Open-Blue/zig-runner/blob/main/deploy/runner.env.example
        \\GH_SCOPE={s}
        \\RUNNER_GITHUB_REGISTRATIONS=true
        \\RUNNER_LABELS={s}
        \\# Only jobs from these branches and tags run; any other job fails.
        \\RUNNER_TRUSTED_REFS=refs/heads/main,refs/tags/v*
        \\
    , .{ scope, labels });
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

    /// Registers a runner for `cfg` and keeps it where the service looks (`loop.claimOrRegister`):
    /// its name, or null when GitHub refused, with why in `refusal`.
    fn register(s: Setup, cfg: *const Config, state_dir: []const u8, token: []const u8, refusal: *jitconfig.Refusal) !?[]const u8 {
        var suffix: [4]u8 = undefined;
        s.io.random(&suffix);
        const name = try std.fmt.allocPrint(s.arena, "{s}-{x}", .{ cfg.name_prefix, suffix });
        const key = try registration.newKey(s.arena, s.io);
        const jit = registration.register(s.arena, s.io, cfg, token, name, key, refusal) catch |e| switch (e) {
            error.RegistrationRefused => return null,
            else => return e,
        };
        try Io.Dir.cwd().createDirPath(s.io, state_dir);
        var kept = try registration.save(s.arena, s.io, try registrationsDir(s.arena, cfg, state_dir), jit);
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

    /// This program at `program_path`, unless it is what runs already.
    fn install(s: Setup) !void {
        const self = try std.process.executablePathAlloc(s.io, s.arena);
        if (std.mem.eql(u8, self, program_path)) return;
        const cwd = Io.Dir.cwd();
        try cwd.createDirPath(s.io, std.fs.path.dirname(program_path).?);
        try cwd.copyFile(self, cwd, program_path, s.io, .{ .permissions = .fromMode(0o755) });
    }

    /// Whether the service is still up after 10 s: a runner GitHub or the machine refuses stops sooner.
    fn staysUp(s: Setup) !bool {
        for (0..10) |_| {
            try s.io.sleep(.fromSeconds(1), .awake);
            if (!s.runs(&.{ "systemctl", "is-active", "--quiet", "zig-runner.service" })) return false;
        }
        return true;
    }

    fn ask(s: Setup, comptime question: []const u8) !bool {
        if (!try Io.File.stdin().isTty(s.io)) return false;
        try s.out.writeAll(question ++ " [y/N] ");
        try s.out.flush();
        var buf: [64]u8 = undefined;
        var r = Io.File.stdin().readerStreaming(s.io, &buf);
        const answer = r.interface.takeDelimiterExclusive('\n') catch return false;
        return std.ascii.eqlIgnoreCase(std.mem.trim(u8, answer, " \r\t"), "y") or
            std.ascii.eqlIgnoreCase(std.mem.trim(u8, answer, " \r\t"), "yes");
    }
};

const Findings = struct { failures: usize = 0, firewall: bool = false };

fn registrationsDir(arena: Allocator, cfg: *const Config, state_dir: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/github-registrations-{s}", .{ state_dir, cfg.name_prefix });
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
    if (o.url.len == 0 or o.token.len == 0) return s.stop(.config, "--url and --token are both needed. On GitHub, open the " ++
        "repository's Settings, Actions, Runners, \"New self-hosted runner\": the page shows both", .{});
    const scope = try scopeOf(arena, o.url) orelse return s.stop(.config, "--url must be https://github.com/OWNER/REPO or " ++
        "https://github.com/ORG (Gitea and Forgejo: docs/gitea.md)", .{});
    if (std.mem.startsWith(u8, o.token, "gh") and std.mem.indexOfScalar(u8, o.token, '_') != null)
        return s.stop(.config, "--token is a personal access token. Give the registration token that Settings, Actions, " ++
            "Runners, \"New self-hosted runner\" shows after --token", .{});
    if (!validLabels(o.labels)) return s.stop(.config, "--labels takes letters, digits, dots, dashes and commas", .{});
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
    const cfg = Config.load(&environ, &.{"zig-runner"}) catch |e|
        return s.stop(.config, "{s}", .{Config.explain(e) orelse @errorName(e)});
    const state_dir = try cfg.stateDir(arena, &environ);

    for ([_][]const u8{ settings_path, unit_path, try registrationsDir(arena, &cfg, state_dir) }) |path| if (s.exists(path))
        return s.stop(.config, "this machine has a runner already ({s} is there). To change its settings, edit {s}, then: " ++
            "sudo systemctl restart zig-runner", .{ path, settings_path });

    var found = try s.checkMachine(init, &environ, &cfg);
    if (found.firewall and found.failures == 0) {
        try s.say("  The runner turns on IP forwarding, and this machine has no firewall rule for it: it would pass\n" ++
            "  traffic between its neighbours. Setup can add a rule that drops forwarded traffic, now and at\n" ++
            "  each boot. Jobs still reach the internet. If this machine hosts virtual machines, allow their\n" ++
            "  traffic yourself first.", .{});
        if (!o.firewall and !try s.ask("  Add the rule?"))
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

    try s.say("Registering with {s}...", .{o.url});
    var refusal: jitconfig.Refusal = .{};
    const name = s.register(&cfg, state_dir, o.token, &refusal) catch |e|
        return s.stop(.github, "the runner could not be registered ({t})", .{e});
    if (name == null) return s.stop(.github, "GitHub refused the token (HTTP {d}). It lasts an hour and is for one repository or " ++
        "organization: get a new one from the same page and run this again", .{@backingInt(refusal.status)});

    try s.install();
    try s.write(settings_path, try settingsText(arena, scope, o.labels), .fromMode(0o600));
    try s.write(unit_path, unit, .fromMode(0o644));
    if (!s.runs(&.{ "systemctl", "daemon-reload" }) or !s.runs(&.{ "systemctl", "enable", "--now", "zig-runner.service" }) or
        !try s.staysUp())
    {
        try s.say("\nThe runner is registered, but its service did not start. Its log says why:\n  journalctl -u zig-runner", .{});
        return @backingInt(Exit.internal);
    }
    try s.say(
        \\
        \\Done: runner {s} is registered and its service is running.
        \\  It runs jobs with:  runs-on: [{s}]
        \\  It takes jobs from: main and tags starting with v. Any other job, pull requests too, fails.
        \\  Settings:           {s}
        \\  Log:                journalctl -u zig-runner -f
    , .{ name.?, o.labels, settings_path });
    return @backingInt(Exit.done);
}

const testing = std.testing;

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
    try testing.expect(validLabels("self-hosted,gpu.a100"));
    try testing.expect(!validLabels("a\nRUNNER_TRUSTED_REFS=*"));
}

test "setup's settings load, and trust main and version tags alone" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const env_file = @import("env_file.zig");
    var environ: std.process.Environ.Map = .init(arena);
    try env_file.apply(&environ, try env_file.parse(arena, try settingsText(arena, "o/r", "self-hosted,zig")));
    const cfg = try Config.load(&environ, &.{"zig-runner"});
    try testing.expect(cfg.github_registrations);
    try testing.expectEqualStrings("r", cfg.scope.repo.name);
    try testing.expectEqualStrings("self-hosted,zig", cfg.labels);
    try testing.expectEqualStrings("refs/heads/main,refs/tags/v*", cfg.trusted_refs);
    try testing.expectEqualStrings("", cfg.github_registration_token);
}

test "setup keeps the runner it registers where the service claims it, and not the token" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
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
        .github_api = try arena.dupe(u8, server.url(&buf, "127.0.0.1", "")),
    };
    var out: Io.Writer.Allocating = .init(arena);
    const s: Setup = .{ .arena = arena, .io = io, .out = &out.writer };
    var refusal: jitconfig.Refusal = .{};
    const name = (try s.register(&cfg, state, "AREGTOKEN", &refusal)).?;
    const dir = try registrationsDir(arena, &cfg, state);
    var claimed = (try registration.claim(arena, io, dir)).?;
    defer claimed.release(io);
    try testing.expectEqualStrings(name, claimed.jit.runner_name);
    const file = try std.fmt.allocPrint(arena, "{s}/{s}.json", .{ dir, name });
    const text = try Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 16));
    try testing.expect(std.mem.indexOf(u8, text, "AREGTOKEN") == null);
}
