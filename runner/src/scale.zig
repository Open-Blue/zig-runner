//! `zig-runner scale`: starts a machine when a job is queued for it (docs/OPERATIONS.md, "Machines
//! that run only when there is work"). It runs on the host the machines live on (a laptop with
//! Multipass VMs), and with the runner's idle exit (`RUNNER_IDLE_EXIT`, `loop/idle.zig`) a runner
//! machine is up only while there is work for it.
//!
//! Every `SCALE_INTERVAL` (30 s) it asks GitHub for the repository's jobs waiting for a runner:
//! the workflow runs `queued` and `in_progress` (a run in progress can have jobs still queued
//! behind it), then each such run's jobs. A queued job whose `runs-on` labels include all of a
//! rule's labels is a job for that rule's machine, and the rule's command is run, as the scaler's
//! user, with `/bin/sh -c`: `sudo multipass start zr-test`.
//!
//! It does not ask whether a runner with those labels is already online: that needs the token to
//! read the repository's self-hosted runners ("Administration: read", which lists and can name
//! every runner), where reading the queue needs only "Actions: read". The command is run instead,
//! and must do nothing when the machine is already up, as `multipass start` does. A command is
//! never run twice at once (a second job while the first start is booting the machine waits for
//! it), and after one that worked, not again for `SCALE_COOLDOWN` (5 minutes): a machine that is
//! up and busy with other jobs is not asked again every poll. A command that fails is said and
//! tried again at a later poll, waiting longer after each failure in a row (`backoffMs`), up to
//! 10 minutes. GitHub's rate limit, spent, is waited out; a network failure is said and the next
//! poll asks again. Nothing a command does stops the scaler.
//!
//! The rules (`SCALE_RULES_FILE`), one a line, `#` for a comment, each with a name if it is to be
//! paused by one:
//!
//!     # [name:] labels = command
//!     zr-test: pre-prod, x86_64 = sudo multipass start zr-test
//!     zr-qa:   qa, x86_64       = sudo multipass start zr-qa
//!
//! Labels are matched as GitHub matches them, without regard to case.
//!
//! A pause, for a machine's maintenance: while a file named after a rule's name is in
//! `SCALE_PAUSE_DIR` (`/run/zig-runner-scale`), the rule's command is not run, however many jobs
//! wait; a file `all` pauses every rule. It is said once (`kind=scale_paused`), and once more when
//! the file is gone (`kind=scale_resumed`). A command already running when the file comes is not
//! stopped.
//!
//! With `SCALE_LISTEN` the scaler also hears from the machines (`cluster.zig`): it then runs the
//! command of one machine at a time, and only for a job that none awake has room for (`wake`), and
//! several machines may have the same labels. A rule whose name has no key in
//! `SCALE_CLUSTER_KEYS_FILE` is as it is without.
//!
//! The queue may also be a Gitea's or a Forgejo's (`SCALE_PLATFORM`), one call a poll.
//!
//! A stop (SIGTERM, SIGINT) ends the commands still running before the scaler exits: their process
//! groups get SIGTERM, and SIGKILL `Shell.grace_ms` later. SIGTERM first because a `sudo` can relay
//! it to the command it runs as root, where a SIGKILL ends the `sudo` alone and leaves its command
//! running.
const std = @import("std");
const config = @import("config.zig");
const Config = config.Config;
const cluster = @import("cluster.zig");
const gitea = @import("gitea/client.zig");
const jitconfig = @import("github/jitconfig.zig");
const loop = @import("loop.zig");
const logfmt = @import("logfmt.zig");

const Allocator = std.mem.Allocator;
const matches = cluster.matches;

/// The scaler's settings, from the environment.
pub const Settings = struct {
    /// GitHub's REST API, as the runner's (`Config.github_api`).
    api: []const u8 = "https://api.github.com",
    /// A token that can read the repository's Actions: a fine-grained one with "Actions: read".
    token: []const u8,
    owner: []const u8 = "",
    repo: []const u8 = "",
    /// Whose queue it is; with `gitea` or `forgejo`, the instance's address and the scope whose jobs
    /// `token` lists there (`Config.validForgejoJobPick`), in place of `owner` and `repo`.
    platform: config.Platform = .github,
    forge_url: []const u8 = "",
    forge_scope: []const u8 = "",
    rules_file: []const u8,
    /// Between two polls.
    interval_ms: i64 = 30 * std.time.ms_per_s,
    /// After a command that worked, before it is run again.
    cooldown_ms: i64 = 5 * std.time.ms_per_min,
    /// The longest a command may run before it is killed and counted as failed.
    command_timeout_ms: i64 = 10 * std.time.ms_per_min,
    /// The most runs whose jobs one poll lists, the queued ones first: a poll is at most two calls
    /// and this many more.
    max_runs: u32 = 20,
    /// Where a file named after a rule's name pauses it, and a file `all` every rule. Only root and
    /// the scaler's user can write there (the unit's `RuntimeDirectory=`).
    pause_dir: []const u8 = "/run/zig-runner-scale",
    /// Where it hears from the machines (`cluster.zig`), and the file of their keys: both or
    /// neither.
    listen: ?std.Io.net.IpAddress = null,
    keys_file: []const u8 = "",

    pub const Error = error{
        MissingGhToken,
        MissingGhScope,
        InvalidScope,
        OrgScope,
        MissingRulesFile,
        InvalidNumber,
        IntervalTooShort,
        InvalidPlatform,
        InvalidForge,
        MissingForgeToken,
        ListenWithoutKeys,
        InvalidListen,
    };

    /// `GH_TOKEN`, `GH_SCOPE` (owner/repo), `SCALE_RULES_FILE`, and optionally `SCALE_INTERVAL`,
    /// `SCALE_COOLDOWN` and `SCALE_COMMAND_TIMEOUT` (durations: `30s`, `5m`, `1h`, or seconds),
    /// `SCALE_PAUSE_DIR`, and `SCALE_LISTEN` with `SCALE_CLUSTER_KEYS_FILE`. With `SCALE_PLATFORM`
    /// `gitea` or `forgejo`, `SCALE_GITEA_URL`, `SCALE_GITEA_API_TOKEN` and `SCALE_GITEA_SCOPE` in
    /// place of the first two. Values are borrowed from `environ`.
    pub fn load(environ: *const std.process.Environ.Map) Error!Settings {
        var s: Settings = .{ .token = "", .rules_file = "" };
        if (nonEmpty(environ.get("SCALE_PLATFORM"))) |v|
            s.platform = std.meta.stringToEnum(config.Platform, v) orelse return error.InvalidPlatform;
        if (s.platform == .github) {
            s.token = nonEmpty(environ.get("GH_TOKEN")) orelse return error.MissingGhToken;
            const scope_text = nonEmpty(environ.get("GH_SCOPE")) orelse return error.MissingGhScope;
            const scope = config.Scope.parse(scope_text) catch return error.InvalidScope;
            const repo = switch (scope) {
                .repo => |r| r,
                // GitHub has no list of an organization's queued runs: every repository's would be
                // asked, each poll.
                .org => return error.OrgScope,
            };
            s.owner = repo.owner;
            s.repo = repo.name;
        } else {
            s.forge_url = environ.get("SCALE_GITEA_URL") orelse "";
            s.forge_scope = environ.get("SCALE_GITEA_SCOPE") orelse "";
            if (!Config.validGiteaUrl(s.forge_url) or !Config.validForgejoJobPick(s.forge_scope)) return error.InvalidForge;
            s.token = nonEmpty(environ.get("SCALE_GITEA_API_TOKEN")) orelse return error.MissingForgeToken;
        }
        s.rules_file = nonEmpty(environ.get("SCALE_RULES_FILE")) orelse return error.MissingRulesFile;
        if (environ.get("SCALE_INTERVAL")) |v| s.interval_ms = try ms(v);
        if (environ.get("SCALE_COOLDOWN")) |v| s.cooldown_ms = try ms(v);
        if (environ.get("SCALE_COMMAND_TIMEOUT")) |v| s.command_timeout_ms = try ms(v);
        if (nonEmpty(environ.get("SCALE_PAUSE_DIR"))) |v| s.pause_dir = v;
        const listen_text = nonEmpty(environ.get("SCALE_LISTEN"));
        s.keys_file = nonEmpty(environ.get("SCALE_CLUSTER_KEYS_FILE")) orelse "";
        if ((listen_text == null) != (s.keys_file.len == 0)) return error.ListenWithoutKeys;
        if (listen_text) |v| s.listen = cluster.listenAddress(v) orelse return error.InvalidListen;
        // Twice a minute is GitHub's budget for a token's 5000 requests an hour with a few runs a
        // poll; faster spends it on nothing a machine's 30 s boot would notice.
        if (s.interval_ms < 5 * std.time.ms_per_s or s.command_timeout_ms == 0) return error.IntervalTooShort;
        return s;
    }

    fn ms(v: []const u8) error{InvalidNumber}!i64 {
        return @as(i64, try Config.duration(v)) * std.time.ms_per_s;
    }

    fn nonEmpty(v: ?[]const u8) ?[]const u8 {
        const s = v orelse return null;
        return if (s.len == 0) null else s;
    }

    pub fn explain(e: Error) []const u8 {
        return switch (e) {
            error.MissingGhToken => "GH_TOKEN is not set: a fine-grained token for GH_SCOPE's " ++
                "repository with \"Actions: read\" (GitHub adds \"Metadata: read\"), nothing more.",
            error.MissingGhScope => "GH_SCOPE is not set: the repository whose queue to watch, owner/repo.",
            error.InvalidScope => "GH_SCOPE is a repository, owner/repo.",
            error.OrgScope => "GH_SCOPE is a repository, owner/repo: GitHub cannot list an " ++
                "organization's queued jobs in one call. Run one scaler per repository.",
            error.MissingRulesFile => "SCALE_RULES_FILE is not set: the file of rules, one a line, " ++
                "`[name:] labels = command` (deploy/scale.rules.example).",
            error.InvalidNumber => "SCALE_INTERVAL, SCALE_COOLDOWN and SCALE_COMMAND_TIMEOUT are " ++
                "durations up to a day: 30s, 5m, 1h, or a number of seconds.",
            error.IntervalTooShort => "SCALE_INTERVAL is at least 5s, and SCALE_COMMAND_TIMEOUT above 0.",
            error.InvalidPlatform => "SCALE_PLATFORM is github (the default), gitea or forgejo.",
            error.InvalidForge => "SCALE_PLATFORM=gitea or forgejo needs SCALE_GITEA_URL, the " ++
                "instance's address (https://gitea.example.com), and SCALE_GITEA_SCOPE, whose jobs " ++
                "to watch: repo:<owner>/<name>, org:<name>, user or admin.",
            error.MissingForgeToken => "SCALE_GITEA_API_TOKEN is not set: an access token of the " ++
                "instance that may read SCALE_GITEA_SCOPE's jobs.",
            error.ListenWithoutKeys => "SCALE_LISTEN and SCALE_CLUSTER_KEYS_FILE go together: the " ++
                "address the machines reach this one at, and the file of their keys, `name key` a line.",
            error.InvalidListen => "SCALE_LISTEN is an address of this machine and a port " ++
                "(192.0.2.7:8590): not a name, and not 0.0.0.0, which is every network it is on.",
        };
    }
};

/// One rule: a job that asks for all of `labels` (lowercase) starts its machine with
/// `Rules.commands[command]`.
pub const Rule = struct {
    labels: []const []const u8,
    command: usize,
    /// Its line in the file, for the log.
    line: usize,
    /// What pauses it: a file of that name in `Settings.pause_dir`. Optional; `all` pauses every
    /// rule, named or not.
    name: ?[]const u8 = null,
};

const Rules = struct {
    rules: []const Rule,
    /// Each command once: rules with the same command share its state, so it is never run twice
    /// at once whichever rule asks.
    commands: []const []const u8,
    /// Each command's name (its rules all have the same one), as `commands`.
    names: []const ?[]const u8,
};

/// The name that pauses every rule.
const pause_all = "all";

/// Why `name` cannot be a rule's name (a file's name in the pause directory), or null.
fn badName(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "an empty name before ':'";
    if (std.mem.eql(u8, name, pause_all)) return "the name `all`, which pauses every rule";
    if (name[0] == '.') return "a name that starts with '.'";
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return "a name with other than letters, digits, '-', '_' and '.'",
    };
    return null;
}

/// Why the rules did not parse: the line, and what is wrong with it.
const RuleError = struct { line: usize = 0, why: []const u8 = "" };

/// The rules in `text` (see the file's comment), or `error.InvalidRules` with the first fault in
/// `why`: a scaler that would silently drop a rule would leave its machine off. Two rules may have
/// the same labels when both are machines of the cluster (`machines`): one of them is started at a
/// time.
fn parseRules(arena: Allocator, text: []const u8, machines: []const cluster.Named, why: *RuleError) error{ InvalidRules, OutOfMemory }!Rules {
    var rules: std.ArrayList(Rule) = .empty;
    var commands: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList(?[]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |raw| {
        n += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const fault: ?[]const u8 = fault: {
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse
                break :fault "no '=' between the labels and the command";
            const command = std.mem.trim(u8, line[eq + 1 ..], " \t");
            if (command.len == 0) break :fault "no command after '='";
            // `name: labels`, or `labels` alone, as before names.
            var head = line[0..eq];
            var name: ?[]const u8 = null;
            if (std.mem.indexOfScalar(u8, head, ':')) |colon| {
                const n_text = std.mem.trim(u8, head[0..colon], " \t");
                if (badName(n_text)) |why_name| break :fault why_name;
                name = n_text;
                head = head[colon + 1 ..];
            }
            const label_text = std.mem.trim(u8, head, " \t");
            if (label_text.len == 0) break :fault "no labels before '='";
            var labels: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, label_text, ',');
            while (it.next()) |l| {
                const label = std.mem.trim(u8, l, " \t");
                if (label.len == 0) break :fault "an empty label (two commas, or one at an end)";
                if (std.mem.indexOfAny(u8, label, " \t") != null)
                    break :fault "a label with a space in it: labels are separated by commas";
                const lower = try std.ascii.allocLowerString(arena, label);
                for (labels.items) |seen| if (std.mem.eql(u8, seen, lower)) break :fault "a label twice";
                try labels.append(arena, lower);
            }
            for (rules.items) |r| if (sameSet(r.labels, labels.items) and
                !(named(machines, r.name) and named(machines, name)))
            {
                break :fault try std.fmt.allocPrint(arena, "the same labels as line {d}", .{r.line});
            };
            const index = for (commands.items, 0..) |c, i| {
                if (std.mem.eql(u8, c, command)) break i;
            } else i: {
                try commands.append(arena, command);
                try names.append(arena, name);
                break :i commands.items.len - 1;
            };
            // A command's rules have one name, so the name's file pauses the command whichever of
            // them a job matches.
            if (!sameName(names.items[index], name)) for (rules.items) |r| if (r.command == index) {
                break :fault try std.fmt.allocPrint(arena, "the command of line {d} under another name: " ++
                    "the rules of a command have one name", .{r.line});
            };
            try rules.append(arena, .{ .labels = labels.items, .command = index, .line = n, .name = name });
            break :fault null;
        };
        if (fault) |f| {
            why.* = .{ .line = n, .why = f };
            return error.InvalidRules;
        }
    }
    if (rules.items.len == 0) {
        why.* = .{ .line = 0, .why = "no rules: each line is `[name:] labels = command`" };
        return error.InvalidRules;
    }
    return .{ .rules = rules.items, .commands = commands.items, .names = names.items };
}

fn named(machines: []const cluster.Named, name: ?[]const u8) bool {
    for (machines) |m| if (std.mem.eql(u8, m.name, name orelse return false)) return true;
    return false;
}

fn sameName(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn sameSet(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a) |x| {
        for (b) |y| {
            if (std.mem.eql(u8, x, y)) break;
        } else return false;
    }
    return true;
}

/// A job waiting for a runner.
pub const Job = struct {
    id: u64,
    run_id: u64,
    name: []const u8,
    labels: []const []const u8,
};

/// What one poll found, and how many calls it made.
pub const Queue = struct { jobs: []const Job, calls: u32 };

/// The repository's queued jobs: its `queued` runs and then its `in_progress` ones (2 calls), and
/// the jobs of up to `max_runs` of them (a call each). A spent rate limit is `error.RateLimited`, a
/// refusal `error.GithubRejected`, both with GitHub's answer in `refusal`.
fn queuedJobs(
    arena: Allocator,
    io: std.Io,
    cfg: *const Config,
    s: *const Settings,
    refusal: *jitconfig.Refusal,
) !Queue {
    var calls: u32 = 0;
    var run_ids: std.ArrayList(u64) = .empty;
    for ([_][]const u8{ "queued", "in_progress" }) |status| {
        const url = try std.fmt.allocPrint(arena, "{s}/repos/{s}/{s}/actions/runs?status={s}&per_page=50", .{
            s.api, s.owner, s.repo, status,
        });
        calls += 1;
        const body = try get(arena, io, cfg, url, refusal);
        const RunList = struct { workflow_runs: []const struct { id: u64 } = &.{} };
        const list = std.json.parseFromSliceLeaky(RunList, arena, body, .{ .ignore_unknown_fields = true }) catch
            return error.BadResponse;
        for (list.workflow_runs) |r| {
            if (std.mem.indexOfScalar(u64, run_ids.items, r.id) == null) try run_ids.append(arena, r.id);
        }
    }
    var jobs: std.ArrayList(Job) = .empty;
    for (run_ids.items[0..@min(run_ids.items.len, s.max_runs)]) |run_id| {
        const url = try std.fmt.allocPrint(arena, "{s}/repos/{s}/{s}/actions/runs/{d}/jobs?filter=latest&per_page=100", .{
            s.api, s.owner, s.repo, run_id,
        });
        calls += 1;
        const body = get(arena, io, cfg, url, refusal) catch |e| switch (e) {
            // The run was deleted between the two calls: nothing of it waits.
            error.GithubRejected => if (refusal.status == .not_found) continue else return e,
            else => return e,
        };
        const JobList = struct {
            jobs: []const struct {
                id: u64,
                name: []const u8 = "",
                status: []const u8 = "",
                labels: []const []const u8 = &.{},
            } = &.{},
        };
        const list = std.json.parseFromSliceLeaky(JobList, arena, body, .{ .ignore_unknown_fields = true }) catch
            return error.BadResponse;
        for (list.jobs) |j| if (std.mem.eql(u8, j.status, "queued")) try jobs.append(arena, .{
            .id = j.id,
            .run_id = run_id,
            .name = j.name,
            .labels = j.labels,
        });
    }
    return .{ .jobs = jobs.items, .calls = calls };
}

/// The jobs waiting on a Gitea or a Forgejo: one call. The most a Gitea lists at once is 50, enough
/// to know which machines to start.
fn forgeJobs(arena: Allocator, io: std.Io, s: *const Settings, failure: *gitea.Failure) !Queue {
    const client: gitea.Client = .{
        .flavor = if (s.platform == .gitea) .gitea else .forgejo,
        .url = s.forge_url,
    };
    const Wire = struct {
        id: u64,
        run_id: u64 = 0,
        name: ?[]const u8 = null,
        status: []const u8 = "",
        /// The labels it asks for: Forgejo's name of them, and Gitea's.
        runs_on: ?[]const []const u8 = null,
        labels: ?[]const []const u8 = null,
    };
    const scope = try @import("token_cmd.zig").scopePath(arena, s.forge_scope);
    const list: []const Wire = if (s.platform == .gitea) list: {
        const path = try std.fmt.allocPrint(arena, "{s}/actions/jobs?status=queued&limit=50", .{scope});
        const body = try client.rest(arena, io, path, s.token, failure);
        const List = struct { jobs: ?[]const Wire = null };
        const parsed = std.json.parseFromSliceLeaky(List, arena, body, .{ .ignore_unknown_fields = true }) catch
            return error.BadResponse;
        break :list parsed.jobs orelse &.{};
    } else list: {
        // Without `labels`, every job waiting or running. None at all is `null`, Go's nil slice.
        const path = try std.fmt.allocPrint(arena, "{s}/actions/runners/jobs", .{scope});
        const body = try client.rest(arena, io, path, s.token, failure);
        const parsed = std.json.parseFromSliceLeaky(?[]const Wire, arena, body, .{ .ignore_unknown_fields = true }) catch
            return error.BadResponse;
        break :list parsed orelse &.{};
    };
    const waiting = if (s.platform == .gitea) "queued" else "waiting";
    var jobs: std.ArrayList(Job) = .empty;
    for (list) |j| if (std.mem.eql(u8, j.status, waiting)) try jobs.append(arena, .{
        .id = j.id,
        .run_id = j.run_id,
        .name = j.name orelse "",
        .labels = j.runs_on orelse j.labels orelse &.{},
    });
    return .{ .jobs = jobs.items, .calls = 1 };
}

/// The body of a GET that GitHub answered 2xx.
fn get(arena: Allocator, io: std.Io, cfg: *const Config, url: []const u8, refusal: *jitconfig.Refusal) ![]const u8 {
    refusal.* = .{};
    const r = try jitconfig.manage(arena, io, cfg, .GET, url, refusal);
    if (r.status.class() == .success) return r.body;
    refusal.* = .{ .status = r.status, .message = jitconfig.errorMessage(arena, r.body) };
    return error.GithubRejected;
}

/// How a command ended.
pub const Outcome = union(enum) {
    exited: u8,
    signalled: u32,
    /// Ran past `Settings.command_timeout_ms` and was killed.
    timed_out,
    /// Could not be run at all.
    failed: anyerror,

    fn ok(o: Outcome) bool {
        return o == .exited and o.exited == 0;
    }

    pub fn format(o: Outcome, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (o) {
            .exited => |code| try w.print("exit={d}", .{code}),
            .signalled => |sig| try w.print("signal={d}", .{sig}),
            .timed_out => try w.writeAll("timed_out=true"),
            .failed => |e| try w.print("err={t}", .{e}),
        }
    }
};

/// A rule's command, and what became of it.
pub const Command = struct {
    text: []const u8,
    /// Its rules' name: a file of this name in the pause directory pauses it.
    name: ?[]const u8 = null,
    /// A pause was said (`scale_paused`) and its end not yet (`scale_resumed`).
    paused_said: bool = false,
    /// Its process group while it runs (`Shell`), for a stop to end. Read and written by the
    /// scaler's loop only.
    pgid: std.posix.pid_t = 0,
    /// Launched and not yet seen to end (`Scaler.collect`): never launched again meanwhile. Read
    /// and written by the scaler's loop only.
    running: bool = false,
    /// Set by whoever runs it, once `outcome` is written.
    done: std.atomic.Value(bool) = .init(false),
    outcome: Outcome = .{ .exited = 0 },
    started_ms: i64 = 0,
    /// Failures in a row.
    failures: u32 = 0,
    /// Not run again before this: the cooldown after a success, the backoff after a failure.
    not_before_ms: i64 = 0,
    /// When it was seen to have worked, its last run; null when that failed, or there was none.
    worked_ms: ?i64 = null,
    /// The task it runs in, when it runs in one (`Shell`).
    future: ?std.Io.Future(void) = null,
};

/// How long a machine of the cluster has, once its command worked, to boot and be heard from before
/// another is started for the jobs it was started for.
const boot_wait_ms = 2 * std.time.ms_per_min;

/// The waits after failures in a row: 30 s, then doubling, up to 10 minutes.
fn backoffMs(failures: u32) i64 {
    if (failures == 0) return 0;
    const shift: u6 = std.math.cast(u6, @min(failures - 1, 10)) orelse 10;
    return @min(@as(i64, 30 * std.time.ms_per_s) << shift, 10 * std.time.ms_per_min);
}

/// The decisions: given the queued jobs and the time, which commands to run, with `Launcher`
/// (`Shell`, `DryRun` or a test's): a type with `launch(*Launcher, *Command) void`, which returns at
/// once and says the command's end by `Command.outcome`, then `Command.done`, and perhaps
/// `stop(*Launcher, []Command) void`, which ends the commands still running when the scaler stops.
fn Scaler(comptime Launcher: type) type {
    return struct {
        const Self = @This();
        io: std.Io,
        rules: []const Rule,
        commands: []Command,
        settings: *const Settings,
        launcher: *Launcher,
        out: *std.Io.Writer,
        dry_run: bool = false,
        /// The machines the scaler hears from (`SCALE_LISTEN`).
        coordinator: ?*cluster.Coordinator = null,
        /// `pauseFile`'s path, valid until its next call.
        pause_path: [4096]u8 = undefined,

        /// The first job and rule that want a command, and how many jobs do: for the log.
        const Want = struct { rule: *const Rule, job: *const Job, count: usize };

        pub fn init(
            arena: Allocator,
            io: std.Io,
            rules: Rules,
            settings: *const Settings,
            launcher: *Launcher,
            out: *std.Io.Writer,
        ) !Self {
            const commands = try arena.alloc(Command, rules.commands.len);
            for (commands, rules.commands, rules.names) |*c, text, name| c.* = .{ .text = text, .name = name };
            return .{
                .io = io,
                .rules = rules.rules,
                .commands = commands,
                .settings = settings,
                .launcher = launcher,
                .out = out,
            };
        }

        /// One poll's decisions at `now_ms`: first what the commands launched earlier did, then for
        /// each queued job the rules it matches, and each of their commands run unless it is running,
        /// cooling down, backing off or paused. Returns how many were launched.
        pub fn act(s: *Self, now_ms: i64, jobs: []const Job) u32 {
            s.collect(now_ms);
            var launched: u32 = 0;
            for (s.commands, 0..) |*cmd, ci| {
                if (s.member(ci)) {
                    if (cmd.paused_said and s.pausedBy(cmd) == null) s.resumed(cmd);
                    continue;
                }
                var wanted: ?Want = null;
                for (jobs) |*j| for (s.rules) |*rule| {
                    if (rule.command != ci or !matches(rule.labels, j.labels)) continue;
                    if (wanted) |*w| w.count += 1 else wanted = .{ .rule = rule, .job = j, .count = 1 };
                    // Each job counted once, whichever of the command's rules it matches.
                    break;
                };
                const want = wanted orelse {
                    // A pause said and since lifted is said too, jobs or not.
                    if (cmd.paused_said and s.pausedBy(cmd) == null) s.resumed(cmd);
                    continue;
                };
                if (cmd.running or now_ms < cmd.not_before_ms or s.paused(cmd, want)) continue;
                s.start(cmd, want, now_ms);
                launched += 1;
            }
            if (s.coordinator) |c| launched += s.wake(c, now_ms, jobs) catch |e| none: {
                logfmt.line(s.out, .warn, "scale_wake_failed", "err={t}", .{e}) catch |le|
                    std.log.debug("scale: log: {t}", .{le});
                break :none 0;
            };
            s.flush();
            return launched;
        }

        /// Whether the command is a machine's of the cluster (`wake` decides on it).
        fn member(s: *const Self, command: usize) bool {
            const c = s.coordinator orelse return false;
            for (c.members) |m| if (m.command == command) return true;
            return false;
        }

        /// Starts machines of the cluster for the jobs that none awake has room for: one at a time,
        /// so while one that a job is for boots, that job starts no other. Returns how many were
        /// started (jobs for different machines start one each).
        fn wake(s: *Self, c: *cluster.Coordinator, now_ms: i64, jobs: []const Job) !u32 {
            if (!c.settled(now_ms)) return 0;
            var arena_state: std.heap.ArenaAllocator = .init(c.gpa);
            defer arena_state.deinit();
            const waiting = try c.uncovered(Job, arena_state.allocator(), now_ms, jobs);
            var launched: u32 = 0;
            for (waiting) |job| {
                const m = s.candidate(c, now_ms, job, waiting) orelse continue;
                s.start(&s.commands[m.command], s.wantOf(m, job, waiting), now_ms);
                launched += 1;
            }
            return launched;
        }

        /// The machine to start for `job`: the first in the rules file that is not awake. One that was
        /// started and never heard from comes after the others, the one started longest ago
        /// first. Null while one boots, or when there is none to start now.
        fn candidate(
            s: *Self,
            c: *cluster.Coordinator,
            now_ms: i64,
            job: *const Job,
            waiting: []const *const Job,
        ) ?*const cluster.Member {
            for (c.members) |*m| if (m.takes(job.labels)) {
                const cmd = &s.commands[m.command];
                if (cmd.running) return null;
                const worked = cmd.worked_ms orelse continue;
                if (now_ms - worked < boot_wait_ms and !c.heard(m, now_ms, cmd.started_ms).since) return null;
            };
            var best: ?*const cluster.Member = null;
            var best_silent: i64 = 0;
            for (c.members) |*m| if (m.takes(job.labels)) {
                const cmd = &s.commands[m.command];
                const heard = c.heard(m, now_ms, cmd.started_ms);
                if (heard.awake) continue;
                // Heard from since it was started, and gone again: it stopped, and its cooldown
                // says nothing.
                const stopped = cmd.worked_ms != null and heard.since;
                if (now_ms < cmd.not_before_ms and !stopped) continue;
                if (s.paused(cmd, s.wantOf(m, job, waiting))) continue;
                // 0 before any that was silent: the awake clock does not go back to it.
                const silent = if (cmd.worked_ms != null and !stopped) @max(cmd.started_ms, 1) else 0;
                if (best == null or silent < best_silent) {
                    best = m;
                    best_silent = silent;
                }
            };
            return best;
        }

        fn wantOf(s: *const Self, m: *const cluster.Member, job: *const Job, waiting: []const *const Job) Want {
            var count: usize = 0;
            for (waiting) |j| count += @intFromBool(m.takes(j.labels));
            const rule = for (s.rules) |*r| {
                if (r.command == m.command and matches(r.labels, job.labels)) break r;
            } else unreachable; // `m` takes the job: one of its rules does
            return .{ .rule = rule, .job = job, .count = count };
        }

        /// Whether an operator paused `cmd`, which `want` asks for. Said once, not at every poll: the
        /// operator paused it and knows.
        fn paused(s: *Self, cmd: *Command, want: Want) bool {
            if (s.pausedBy(cmd)) |file| {
                if (!cmd.paused_said) s.info("scale_paused", "rule={d} name={f} jobs={d} job={d} command={f} pause_file={f}", .{
                    want.rule.line, logfmt.q(cmd.name orelse ""), want.count, want.job.id, logfmt.q(cmd.text),
                    logfmt.q(file),
                });
                cmd.paused_said = true;
                return true;
            }
            if (cmd.paused_said) s.resumed(cmd);
            return false;
        }

        fn start(s: *Self, cmd: *Command, want: Want, now_ms: i64) void {
            cmd.running = true;
            cmd.started_ms = now_ms;
            cmd.done.store(false, .release);
            s.info("scale_start", "rule={d} labels={f} jobs={d} job={d} job_name={f} command={f}{s}", .{
                want.rule.line,
                Labels{ .items = want.rule.labels },
                want.count,
                want.job.id,
                logfmt.q(want.job.name),
                logfmt.q(cmd.text),
                if (s.dry_run) " dry_run=true" else "",
            });
            s.launcher.launch(cmd);
        }

        /// The ends of the commands that ended: a success starts the cooldown and clears the failures,
        /// a failure is said and backs off.
        pub fn collect(s: *Self, now_ms: i64) void {
            for (s.commands) |*cmd| {
                if (!cmd.running or !cmd.done.load(.acquire)) continue;
                if (cmd.future) |*f| f.await(s.io);
                cmd.future = null;
                cmd.running = false;
                cmd.pgid = 0;
                const took_ms = now_ms - cmd.started_ms;
                if (cmd.outcome.ok()) {
                    cmd.failures = 0;
                    cmd.worked_ms = now_ms;
                    cmd.not_before_ms = now_ms + s.settings.cooldown_ms;
                    s.info("scale_started", "command={f} took_ms={d} again_after_s={d}", .{
                        logfmt.q(cmd.text), took_ms, @divTrunc(s.settings.cooldown_ms, std.time.ms_per_s),
                    });
                } else {
                    cmd.failures +|= 1;
                    cmd.worked_ms = null;
                    const wait = backoffMs(cmd.failures);
                    cmd.not_before_ms = now_ms + wait;
                    logfmt.line(s.out, .warn, "scale_command_failed", "command={f} {f} took_ms={d} failures={d} retry_s={d}", .{
                        logfmt.q(cmd.text), cmd.outcome, took_ms, cmd.failures, @divTrunc(wait, std.time.ms_per_s),
                    }) catch |e| std.log.debug("scale: log: {t}", .{e});
                }
            }
        }

        /// Waits for the commands still running (`--once`), or ends them (a stop) with the
        /// launcher's `stop`, before the scaler exits: a command left running would go on after
        /// it, as a `sudo multipass start` did, racing an operator's `multipass stop`. A `multipass
        /// start` cut short leaves the VM booting; its daemon does that, not the command.
        pub fn finish(s: *Self, now_ms: i64, wait: bool) void {
            if (!wait) {
                var running: u32 = 0;
                for (s.commands) |*cmd| if (cmd.running and !cmd.done.load(.acquire)) {
                    running += 1;
                    s.info("scale_stopping_command", "command={f}", .{logfmt.q(cmd.text)});
                };
                s.flush();
                if (running > 0 and @hasDecl(Launcher, "stop")) s.launcher.stop(s.commands);
            }
            for (s.commands) |*cmd| if (cmd.future) |*f| {
                // One the stop could not end (nothing should be left) is cancelled: killed.
                if (wait or cmd.done.load(.acquire)) f.await(s.io) else f.cancel(s.io);
            };
            s.collect(now_ms);
            s.flush();
        }

        /// The file in the pause directory that pauses `cmd` (`all`, or its name), or null.
        fn pausedBy(s: *Self, cmd: *const Command) ?[]const u8 {
            if (s.pauseFile(pause_all)) |f| return f;
            if (cmd.name) |n| if (s.pauseFile(n)) |f| return f;
            return null;
        }

        /// `pause_dir/name` when it exists. Anything but a file there (none, or a directory that
        /// cannot be read) pauses nothing: a pause is a file an operator made.
        fn pauseFile(s: *Self, name: []const u8) ?[]const u8 {
            const path = std.fmt.bufPrint(&s.pause_path, "{s}/{s}", .{ s.settings.pause_dir, name }) catch return null;
            std.Io.Dir.cwd().access(s.io, path, .{}) catch return null;
            return path;
        }

        fn resumed(s: *Self, cmd: *Command) void {
            cmd.paused_said = false;
            s.info("scale_resumed", "name={f} command={f}", .{ logfmt.q(cmd.name orelse ""), logfmt.q(cmd.text) });
        }

        /// A line in the log: `info: kind=<kind> <pairs>`, as `logfmt.info` writes one. One that cannot
        /// be written is no reason to stop starting machines.
        fn info(s: *Self, comptime kind: []const u8, comptime fmt: []const u8, args: anytype) void {
            s.out.print("info: kind=" ++ kind ++ " " ++ fmt ++ "\n", args) catch |e|
                std.log.debug("scale: log: {t}", .{e});
        }

        fn flush(s: *Self) void {
            s.out.flush() catch |e| std.log.debug("scale: log: {t}", .{e});
        }
    };
}

/// Labels as one logfmt value: `pre-prod,x86_64`.
const Labels = struct {
    items: []const []const u8,

    pub fn format(l: Labels, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [256]u8 = undefined;
        var b: std.Io.Writer = .fixed(&buf);
        for (l.items, 0..) |label, i| {
            if (i > 0) b.writeByte(',') catch break;
            b.writeAll(label) catch break;
        }
        try w.print("{f}", .{logfmt.q(b.buffered())});
    }
};

/// Runs a command with `/bin/sh -c` in a task of its own, in a process group of its own (so a
/// timeout or a stop ends what it started too), with the scaler's environment less its token.
pub const Shell = struct {
    io: std.Io,
    environ: *const std.process.Environ.Map,
    timeout_ms: i64,
    /// Between the SIGTERM that asks a command's group to end (past its timeout, or at a stop) and
    /// the SIGKILL. Under the unit's `TimeoutStopSec=`.
    grace_ms: i64 = 10 * std.time.ms_per_s,

    /// Spawns the command now, so that its process group is known (`Command.pgid`) as soon as
    /// this returns, and waits for it in a task.
    pub fn launch(sh: *Shell, cmd: *Command) void {
        const child = std.process.spawn(sh.io, .{
            .argv = &.{ "/bin/sh", "-c", cmd.text },
            .environ_map = sh.environ,
            .stdin = .ignore,
            .pgid = 0,
        }) catch |e| {
            cmd.outcome = .{ .failed = e };
            cmd.done.store(true, .release);
            return;
        };
        cmd.pgid = child.id.?;
        cmd.future = sh.io.concurrent(run, .{ sh, cmd, child }) catch |e| {
            var c = child;
            signalGroup(cmd.pgid, .KILL);
            c.kill(sh.io);
            cmd.outcome = .{ .failed = e };
            cmd.done.store(true, .release);
            return;
        };
    }

    fn run(sh: *Shell, cmd: *Command, spawned: std.process.Child) void {
        var child = spawned;
        cmd.outcome = sh.wait(&child, cmd.text);
        cmd.done.store(true, .release);
    }

    fn wait(sh: *Shell, child: *std.process.Child, text: []const u8) Outcome {
        const io = sh.io;
        const pid = child.id.?;
        const Ended = union(enum) { exited: std.process.Child.WaitError!std.process.Child.Term, timeout: void };
        var buf: [2]Ended = undefined;
        var sel: std.Io.Select(Ended) = .init(io, &buf);
        sel.concurrent(.exited, std.process.Child.wait, .{ child, io }) catch |e| {
            signalGroup(pid, .KILL);
            child.kill(io);
            return .{ .failed = e };
        };
        sel.concurrent(.timeout, sleepMs, .{ io, sh.timeout_ms }) catch |e|
            logfmt.warn("scale_command_unbounded", "command={f} err={t}", .{ logfmt.q(text), e });
        var timed_out = false;
        const term = while (true) {
            const first = sel.await() catch {
                // Cancelled (a stop the launcher's `stop` did not end): killed.
                signalGroup(pid, .KILL);
                while (sel.cancel()) |_| {}
                if (child.id != null) child.kill(io);
                return .{ .failed = error.Canceled };
            };
            switch (first) {
                .exited => |r| break r,
                .timeout => if (!timed_out) {
                    // Past its time: asked to end, then killed after the grace.
                    timed_out = true;
                    signalGroup(pid, .TERM);
                    sel.concurrent(.timeout, sleepMs, .{ io, sh.grace_ms }) catch signalGroup(pid, .KILL);
                } else signalGroup(pid, .KILL),
            }
        };
        while (sel.cancel()) |_| {}
        if (timed_out) return .timed_out;
        const t = term catch |e| return .{ .failed = e };
        return switch (t) {
            .exited => |code| .{ .exited = code },
            .signal => |sig| .{ .signalled = @backingInt(sig) },
            .stopped => |sig| .{ .signalled = @backingInt(sig) },
            .unknown => |v| .{ .signalled = v },
        };
    }

    /// Ends the commands still running, the scaler stopping: SIGTERM to each one's process group,
    /// then, for a group not gone within `grace_ms`, SIGKILL, and returns once every group is gone
    /// (or a short while after the SIGKILL: a process of the group that runs as root, which the
    /// scaler's user cannot signal, stays).
    ///
    /// SIGTERM first, and to the group, because a rule's `sudo` runs its command as root, perhaps
    /// in a session of its own (sudo's `use_pty`): the scaler's user can signal the `sudo`, which
    /// relays a SIGTERM to the command, but a SIGKILL ends the `sudo` alone and leaves the command
    /// running.
    pub fn stop(sh: *Shell, commands: []Command) void {
        var any = false;
        for (commands) |*c| if (alive(c)) {
            signalGroup(c.pgid, .TERM);
            any = true;
        };
        if (!any or sh.waitGone(commands, sh.grace_ms)) return;
        for (commands) |*c| if (alive(c)) signalGroup(c.pgid, .KILL);
        _ = sh.waitGone(commands, 2 * std.time.ms_per_s);
    }

    /// Whether `c` runs, or has left something of its group running.
    fn alive(c: *const Command) bool {
        return c.running and c.pgid > 0 and (!c.done.load(.acquire) or groupAlive(c.pgid));
    }

    /// Waits up to `ms` for every command's group to be gone: whether they are.
    fn waitGone(sh: *Shell, commands: []Command, ms: i64) bool {
        const step = 20;
        var waited: i64 = 0;
        while (true) : (waited += step) {
            const gone = for (commands) |*c| {
                if (alive(c)) break false;
            } else true;
            if (gone or waited >= ms) return gone;
            sh.io.sleep(.fromMilliseconds(step), .awake) catch return false;
        }
    }

    fn sleepMs(io: std.Io, ms: i64) void {
        io.sleep(.fromMilliseconds(ms), .awake) catch return;
    }
};

fn signalGroup(pgid: std.posix.pid_t, sig: std.posix.SIG) void {
    std.posix.kill(-pgid, sig) catch |e| std.log.debug("scale: kill {t}: {t}", .{ sig, e });
}

/// Whether any process of the group is left: one the scaler's user cannot signal (root's)
/// counts.
fn groupAlive(pgid: std.posix.pid_t) bool {
    std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch |e| return e != error.ProcessNotFound;
    return true;
}

/// A launcher that runs nothing and says the command worked (`--dry-run`).
const DryRun = struct {
    fn launch(_: *DryRun, cmd: *Command) void {
        cmd.outcome = .{ .exited = 0 };
        cmd.done.store(true, .release);
    }
};

/// `zig-runner scale [--once] [--dry-run]`: the scaler, until a stop signal, which ends the
/// commands still running (`Shell.stop`) before it exits (`--once`: one poll, and its commands
/// waited for). `--dry-run` says what it would start and starts nothing.
pub fn main(init: std.process.Init, args: []const [:0]const u8, out: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var once = false;
    var dry_run = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--once")) once = true //
        else if (std.mem.eql(u8, arg, "--dry-run")) dry_run = true //
        else {
            try logfmt.line(out, .err, "config", "arg={f} detail={f}", .{
                logfmt.q(arg), logfmt.q("zig-runner scale takes --once and --dry-run; the rest is in the environment"),
            });
            return @backingInt(loop.Exit.config);
        }
    }
    const settings = Settings.load(init.environ_map) catch |e| {
        try logfmt.line(out, .err, "config", "err={t} detail={f}", .{ e, logfmt.q(Settings.explain(e)) });
        return @backingInt(loop.Exit.config);
    };
    const text = std.Io.Dir.cwd().readFileAlloc(io, settings.rules_file, arena, .limited(1 << 20)) catch |e| {
        try logfmt.line(out, .err, "config", "setting=SCALE_RULES_FILE file={f} err={t}", .{ logfmt.q(settings.rules_file), e });
        return @backingInt(loop.Exit.config);
    };
    var keys_why: []const u8 = "";
    const machines: []const cluster.Named = if (settings.listen == null) &.{} else cluster.readKeys(arena, io, settings.keys_file, &keys_why) catch |e| switch (e) {
        error.InvalidKeys => return badKeys(out, &settings, keys_why),
        else => return e,
    };
    var why: RuleError = .{};
    const rules = parseRules(arena, text, machines, &why) catch |e| switch (e) {
        error.InvalidRules => {
            try logfmt.line(out, .err, "config", "setting=SCALE_RULES_FILE file={f} line={d} why={f}", .{
                logfmt.q(settings.rules_file), why.line, logfmt.q(why.why),
            });
            return @backingInt(loop.Exit.config);
        },
        else => return e,
    };
    const members = membersOf(arena, rules, machines, &keys_why) catch |e| switch (e) {
        error.InvalidKeys => return badKeys(out, &settings, keys_why),
        else => return e,
    };
    // The commands get the scaler's environment, less its token: a start command has no use for it.
    var child_env = try init.environ_map.clone(arena);
    for ([_][]const u8{ "GH_TOKEN", "SCALE_GITEA_API_TOKEN" }) |secret| _ = child_env.swapRemove(secret);
    var shell: Shell = .{ .io = io, .environ = &child_env, .timeout_ms = settings.command_timeout_ms };
    var dry: DryRun = .{};
    var cfg: Config = .{
        .gh_token = settings.token,
        .scope = .{ .repo = .{ .owner = settings.owner, .name = settings.repo } },
        .github_api = settings.api,
    };
    for (rules.rules) |r| try out.print("info: kind=scale_rule line={d} name={f} labels={f} command={f}\n", .{
        r.line, logfmt.q(r.name orelse ""), Labels{ .items = r.labels }, logfmt.q(rules.commands[r.command]),
    });
    if (settings.platform == .github)
        try out.print("info: kind=scale_watching repo={s}/{s}", .{ settings.owner, settings.repo })
    else
        try out.print("info: kind=scale_watching platform={t} url={f} scope={f}", .{
            settings.platform, logfmt.q(settings.forge_url), logfmt.q(settings.forge_scope),
        });
    try out.print(" interval_s={d} cooldown_s={d} pause_dir={f}\n", .{
        @divTrunc(settings.interval_ms, std.time.ms_per_s), @divTrunc(settings.cooldown_ms, std.time.ms_per_s),
        logfmt.q(settings.pause_dir),
    });
    try out.flush();
    var coordinator: cluster.Coordinator = .{ .gpa = init.gpa, .io = io, .members = members, .started_ms = now(io) };
    defer coordinator.deinit();
    // One poll hears from no machine, and a dry run would drain them: every one counts as asleep.
    const listens = !once and !dry_run;
    if (!listens) coordinator.started_ms -= std.time.ms_per_min;
    var listening: ?std.Io.Future(void) = if (settings.listen) |address| (if (listens)
        try io.concurrent(cluster.Coordinator.listen, .{ &coordinator, address })
    else
        null) else null;
    defer if (listening) |*l| l.cancel(io);
    const c: ?*cluster.Coordinator = if (members.len > 0) &coordinator else null;
    const code = if (dry_run)
        try watchWith(DryRun, &dry, init.gpa, io, &cfg, rules, &settings, c, out, once)
    else
        try watchWith(Shell, &shell, init.gpa, io, &cfg, rules, &settings, c, out, once);
    try out.flush();
    return @backingInt(code);
}

fn badKeys(out: *std.Io.Writer, s: *const Settings, why: []const u8) !u8 {
    try logfmt.line(out, .err, "config", "setting=SCALE_CLUSTER_KEYS_FILE file={f} why={f}", .{ logfmt.q(s.keys_file), logfmt.q(why) });
    return @backingInt(loop.Exit.config);
}

/// The machines whose keys are `keys`, each with the rules of its name, in the rules file's order. A
/// key for a name with no rule, or whose rules have several commands, is `error.InvalidKeys`.
fn membersOf(
    arena: Allocator,
    rules: Rules,
    keys: []const cluster.Named,
    why: *[]const u8,
) error{ InvalidKeys, OutOfMemory }![]cluster.Member {
    var out: std.ArrayList(cluster.Member) = .empty;
    for (rules.names, 0..) |name, command| for (keys) |k| {
        if (!std.mem.eql(u8, k.name, name orelse continue)) continue;
        for (out.items) |m| if (std.mem.eql(u8, m.name, k.name)) {
            why.* = try std.fmt.allocPrint(arena, "{s}: its rules have several commands, and a machine has one", .{k.name});
            return error.InvalidKeys;
        };
        var labels: std.ArrayList([]const []const u8) = .empty;
        for (rules.rules) |r| if (r.command == command) try labels.append(arena, r.labels);
        try out.append(arena, .{ .name = k.name, .key = k.key, .rules = labels.items, .command = command });
    };
    for (keys) |k| {
        for (out.items) |m| {
            if (std.mem.eql(u8, m.name, k.name)) break;
        } else {
            why.* = try std.fmt.allocPrint(arena, "{s}: no rule has this name", .{k.name});
            return error.InvalidKeys;
        }
    }
    return out.items;
}

/// `watch` with a scaler that launches with `launcher`.
fn watchWith(
    comptime L: type,
    launcher: *L,
    gpa: Allocator,
    io: std.Io,
    cfg: *const Config,
    rules: Rules,
    settings: *const Settings,
    coordinator: ?*cluster.Coordinator,
    out: *std.Io.Writer,
    once: bool,
) !loop.Exit {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var scaler = try Scaler(L).init(arena.allocator(), io, rules, settings, launcher, out);
    scaler.dry_run = L == DryRun;
    scaler.coordinator = coordinator;
    return watch(gpa, io, cfg, &scaler, once);
}

/// The scaler's loop: a poll, its decisions, and a wait, until a stop (or after one poll with
/// `once`). Exits `github` when GitHub refuses the token or the repository, which waiting does not
/// fix; anything else is said, and the next poll tries again.
pub fn watch(gpa: Allocator, io: std.Io, cfg: *const Config, scaler: anytype, once: bool) !loop.Exit {
    const s = scaler.settings;
    const out = scaler.out;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    defer scaler.finish(now(io), once);
    while (!loop.stopRequested()) {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var refusal: jitconfig.Refusal = .{};
        var wait_ms = s.interval_ms;
        var failure: gitea.Failure = .{};
        const queue = if (s.platform == .github) queuedJobs(arena, io, cfg, s, &refusal) else forgeJobs(arena, io, s, &failure);
        if (queue) |q| {
            _ = scaler.act(now(io), q.jobs);
        } else |e| switch (e) {
            error.Canceled => return .done,
            error.RateLimited => {
                const limit = refusal.limit_ms orelse s.interval_ms;
                try logfmt.line(out, .warn, "github_rate_limited", "what=scale http={d} wait_s={d} message={f}", .{
                    @backingInt(refusal.status), @divTrunc(limit + std.time.ms_per_s - 1, std.time.ms_per_s), logfmt.q(refusal.message),
                });
                wait_ms = @max(wait_ms, limit);
            },
            error.GithubRejected => switch (@backingInt(refusal.status)) {
                401, 403, 404 => {
                    try logfmt.line(out, .err, "github_refused", "http={d} message={f} hint={f}", .{
                        @backingInt(refusal.status), logfmt.q(refusal.message),
                        logfmt.q(
                            "GH_TOKEN must read GH_SCOPE's Actions: a fine-grained token with " ++
                                "\"Actions: read\" on the repository, or a classic one with repo",
                        ),
                    });
                    try out.flush();
                    return .github;
                },
                else => try logfmt.line(out, .warn, "scale_poll_failed", "http={d} message={f} retry_s={d}", .{
                    @backingInt(refusal.status), logfmt.q(refusal.message), @divTrunc(wait_ms, std.time.ms_per_s),
                }),
            },
            error.Unauthenticated, error.Rejected => {
                // No such scope, or a version that does not list its jobs: waiting changes neither.
                if (e == error.Unauthenticated or failure.status == .not_found) {
                    try logfmt.line(out, .err, "gitea_refused", "http={d} message={f} hint={f}", .{
                        @backingInt(failure.status),                                               logfmt.q(failure.message),
                        logfmt.q("SCALE_GITEA_API_TOKEN must read the jobs of SCALE_GITEA_SCOPE"),
                    });
                    try out.flush();
                    return .github;
                }
                try logfmt.line(out, .warn, "scale_poll_failed", "http={d} message={f} retry_s={d}", .{
                    @backingInt(failure.status), logfmt.q(failure.message), @divTrunc(wait_ms, std.time.ms_per_s),
                });
            },
            else => try logfmt.line(out, .warn, "scale_poll_failed", "err={t} retry_s={d}", .{
                e, @divTrunc(wait_ms, std.time.ms_per_s),
            }),
        }
        try out.flush();
        if (once) return .done;
        loop.sleepOrStop(io, std.math.lossyCast(u32, wait_ms)) catch return .done;
        // What ended during the wait is said now, not at the next poll's end.
        scaler.collect(now(io));
        try out.flush();
    }
    return .done;
}

fn now(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

// Tests.

const testing = std.testing;

/// Runs nothing: records each command launched, and ends it as the test says.
const FakeLaunch = struct {
    launched: std.ArrayList([]const u8) = .empty,
    /// Ends each command at once with this; null leaves it running until `end`.
    outcome: ?Outcome = .{ .exited = 0 },
    pending: std.ArrayList(*Command) = .empty,
    /// How many times the scaler asked it to end its running commands.
    stops: u32 = 0,

    fn launch(f: *FakeLaunch, cmd: *Command) void {
        f.launched.append(testing.allocator, cmd.text) catch @panic("oom");
        if (f.outcome) |o| {
            cmd.outcome = o;
            cmd.done.store(true, .release);
        } else f.pending.append(testing.allocator, cmd) catch @panic("oom");
    }

    fn end(f: *FakeLaunch, o: Outcome) void {
        for (f.pending.items) |cmd| {
            cmd.outcome = o;
            cmd.done.store(true, .release);
        }
        f.pending.clearRetainingCapacity();
    }

    /// A stop ends what still runs, as a SIGTERM would.
    pub fn stop(f: *FakeLaunch, _: []Command) void {
        f.stops += 1;
        f.end(.{ .signalled = 15 });
    }

    fn deinit(f: *FakeLaunch) void {
        f.launched.deinit(testing.allocator);
        f.pending.deinit(testing.allocator);
    }
};

const cowbird_rules =
    \\# The Multipass VMs on cowbird.
    \\pre-prod, x86_64 = sudo multipass start zr-test
    \\
    \\QA,x86_64 = sudo multipass start zr-qa
;

fn queuedJob(id: u64, labels: []const []const u8) Job {
    return .{ .id = id, .run_id = 1, .name = "Tests", .labels = labels };
}

test "rules: labels and a command a line, comments and blank lines skipped, labels without case" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var why: RuleError = .{};
    const r = try parseRules(a.allocator(), cowbird_rules, &.{}, &why);
    try testing.expectEqual(@as(usize, 2), r.rules.len);
    try testing.expectEqual(@as(usize, 2), r.rules[0].line);
    try testing.expectEqualStrings("pre-prod", r.rules[0].labels[0]);
    try testing.expectEqualStrings("x86_64", r.rules[0].labels[1]);
    try testing.expectEqualStrings("sudo multipass start zr-test", r.commands[r.rules[0].command]);
    try testing.expectEqualStrings("qa", r.rules[1].labels[0]);
    try testing.expectEqual(@as(usize, 4), r.rules[1].line);
    // Two rules with one command share it.
    const shared = try parseRules(a.allocator(), "a = start x\nb = start x\nc = start y\n", &.{}, &why);
    try testing.expectEqual(@as(usize, 2), shared.commands.len);
    try testing.expectEqual(shared.rules[0].command, shared.rules[1].command);
    // A command may have an `=` of its own.
    const eq = try parseRules(a.allocator(), "qa = FOO=1 start\n", &.{}, &why);
    try testing.expectEqualStrings("FOO=1 start", eq.commands[0]);
}

test "rules: a name before the labels, optional; the old lines still parse" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var why: RuleError = .{};
    const r = try parseRules(a.allocator(),
        \\zr-test: pre-prod, x86_64 = sudo multipass start zr-test
        \\zr-test : root,x86_64 = sudo multipass start zr-test
        \\qa, x86_64 = sudo multipass start zr-qa
        \\vm.2_b: arm64 = FOO=a:b start
    , &.{}, &why);
    try testing.expectEqual(@as(usize, 4), r.rules.len);
    try testing.expectEqualStrings("zr-test", r.rules[0].name.?);
    try testing.expectEqualStrings("pre-prod", r.rules[0].labels[0]);
    try testing.expectEqualStrings("x86_64", r.rules[0].labels[1]);
    try testing.expectEqualStrings("sudo multipass start zr-test", r.commands[r.rules[0].command]);
    try testing.expectEqualStrings("zr-test", r.rules[1].name.?);
    try testing.expectEqual(r.rules[0].command, r.rules[1].command);
    // No name: as before names.
    try testing.expectEqual(@as(?[]const u8, null), r.rules[2].name);
    try testing.expectEqualStrings("qa", r.rules[2].labels[0]);
    try testing.expectEqualStrings("vm.2_b", r.rules[3].name.?);
    try testing.expectEqualStrings("FOO=a:b start", r.commands[r.rules[3].command]);
    try testing.expectEqual(@as(usize, 3), r.commands.len);
    try testing.expectEqualStrings("zr-test", r.names[0].?);
    try testing.expectEqual(@as(?[]const u8, null), r.names[1]);
}

test "rules that do not parse are refused at startup, saying the line and why" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const cases = [_]struct { text: []const u8, line: usize, why: []const u8 }{
        .{ .text = "pre-prod start zr-test", .line = 1, .why = "no '='" },
        .{ .text = "# only\n\npre-prod =", .line = 3, .why = "no command" },
        .{ .text = " = start", .line = 1, .why = "no labels" },
        .{ .text = "pre-prod,,x86_64 = start", .line = 1, .why = "an empty label" },
        .{ .text = "pre-prod, = start", .line = 1, .why = "an empty label" },
        .{ .text = "pre-prod x86_64 = start", .line = 1, .why = "a space" },
        .{ .text = "qa,QA = start", .line = 1, .why = "a label twice" },
        .{ .text = "a,b = start x\nB, A = start y", .line = 2, .why = "the same labels as line 1" },
        .{ .text = "# nothing\n\n", .line = 0, .why = "no rules" },
        .{ .text = ": qa = start", .line = 1, .why = "an empty name" },
        .{ .text = "all: qa = start", .line = 1, .why = "the name `all`" },
        .{ .text = ".hidden: qa = start", .line = 1, .why = "starts with '.'" },
        .{ .text = "zr/test: qa = start", .line = 1, .why = "a name with other than" },
        .{ .text = "zr-test: = start", .line = 1, .why = "no labels" },
        .{ .text = "a: qa = start x\nb: root = start x", .line = 2, .why = "the command of line 1 under another name" },
        .{ .text = "a: qa = start x\nroot = start x", .line = 2, .why = "the command of line 1 under another name" },
    };
    for (cases) |c| {
        var why: RuleError = .{};
        try testing.expectError(error.InvalidRules, parseRules(a.allocator(), c.text, &.{}, &why));
        try testing.expectEqual(c.line, why.line);
        try testing.expect(std.mem.indexOf(u8, why.why, c.why) != null);
    }
}

test "a job matches a rule when it asks for every label of it, and perhaps more, in any case" {
    const rule = [_][]const u8{ "pre-prod", "x86_64" };
    try testing.expect(matches(&rule, &.{ "self-hosted", "pre-prod", "x86_64" }));
    try testing.expect(matches(&rule, &.{ "self-hosted", "Pre-Prod", "X86_64", "root" }));
    try testing.expect(!matches(&rule, &.{ "self-hosted", "pre-prod", "arm64" }));
    try testing.expect(!matches(&rule, &.{"ubuntu-latest"}));
    try testing.expect(!matches(&rule, &.{}));
}

test "settings: a repository, a token and a rules file; durations; refusals said" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try testing.expectError(error.MissingGhToken, Settings.load(&env));
    try env.put("GH_TOKEN", "t");
    try testing.expectError(error.MissingGhScope, Settings.load(&env));
    try env.put("GH_SCOPE", "org:acme");
    try testing.expectError(error.OrgScope, Settings.load(&env));
    try env.put("GH_SCOPE", "Open-Blue/zig-runner");
    try testing.expectError(error.MissingRulesFile, Settings.load(&env));
    try env.put("SCALE_RULES_FILE", "/etc/zig-runner-scale.rules");
    const s = try Settings.load(&env);
    try testing.expectEqual(@as(i64, 30_000), s.interval_ms);
    try testing.expectEqual(@as(i64, 300_000), s.cooldown_ms);
    try testing.expectEqualStrings("zig-runner", s.repo);
    try env.put("SCALE_INTERVAL", "1m");
    try env.put("SCALE_COOLDOWN", "90");
    const t = try Settings.load(&env);
    try testing.expectEqual(@as(i64, 60_000), t.interval_ms);
    try testing.expectEqual(@as(i64, 90_000), t.cooldown_ms);
    try env.put("SCALE_INTERVAL", "1s");
    try testing.expectError(error.IntervalTooShort, Settings.load(&env));
    try env.put("SCALE_INTERVAL", "soon");
    try testing.expectError(error.InvalidNumber, Settings.load(&env));
}

/// A scaler over the cowbird rules, its log in `out`.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    out: std.Io.Writer.Allocating,
    fake: FakeLaunch = .{},
    /// No pause directory unless a test makes one (`pauseDir`).
    settings: Settings = .{ .token = "t", .owner = "o", .repo = "r", .rules_file = "", .pause_dir = "/nonexistent/zr-scale-pause" },
    scaler: Scaler(FakeLaunch) = undefined,
    tmp: ?std.testing.TmpDir = null,

    fn init(r: *Rig, text: []const u8) !void {
        r.* = .{ .arena = .init(testing.allocator), .out = .init(testing.allocator) };
        var why: RuleError = .{};
        const rules = try parseRules(r.arena.allocator(), text, &.{}, &why);
        r.scaler = try Scaler(FakeLaunch).init(r.arena.allocator(), testing.io, rules, &r.settings, &r.fake, &r.out.writer);
    }

    /// A pause directory of the test's own.
    fn pauseDir(r: *Rig) !void {
        r.tmp = std.testing.tmpDir(.{});
        r.settings.pause_dir = try r.tmp.?.dir.realPathFileAlloc(testing.io, ".", r.arena.allocator());
    }

    fn pause(r: *Rig, name: []const u8) !void {
        try r.tmp.?.dir.writeFile(testing.io, .{ .sub_path = name, .data = "" });
    }

    fn unpause(r: *Rig, name: []const u8) !void {
        try r.tmp.?.dir.deleteFile(testing.io, name);
    }

    fn count(r: *Rig, needle: []const u8) usize {
        return std.mem.count(u8, r.out.written(), needle);
    }

    fn deinit(r: *Rig) void {
        if (r.tmp) |*t| t.cleanup();
        r.fake.deinit();
        r.out.deinit();
        r.arena.deinit();
    }

    fn launched(r: *Rig) []const []const u8 {
        return r.fake.launched.items;
    }
};

test "a queued job starts its rule's machine; one that matches no rule starts nothing" {
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    const jobs = [_]Job{
        queuedJob(1, &.{ "self-hosted", "pre-prod", "x86_64" }),
        queuedJob(2, &.{ "self-hosted", "pre-prod", "arm64" }),
        queuedJob(3, &.{"ubuntu-latest"}),
    };
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &jobs));
    try testing.expectEqual(@as(usize, 1), r.launched().len);
    try testing.expectEqualStrings("sudo multipass start zr-test", r.launched()[0]);
    const log = r.out.written();
    try testing.expect(std.mem.indexOf(u8, log, "info: kind=scale_start rule=2 labels=pre-prod,x86_64 jobs=1 job=1 " ++
        "job_name=Tests command=\"sudo multipass start zr-test\"") != null);
    // A superset, in another case: the QA machine.
    try testing.expectEqual(@as(u32, 1), r.scaler.act(1, &.{queuedJob(4, &.{ "self-hosted", "QA", "X86_64", "root" })}));
    try testing.expectEqualStrings("sudo multipass start zr-qa", r.launched()[1]);
    // Nothing queued: nothing run.
    try testing.expectEqual(@as(u32, 0), r.scaler.act(2, &.{}));
}

test "a command is never run twice at once, and not again during its cooldown" {
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    r.fake.outcome = null;
    const queued = [_]Job{
        queuedJob(1, &.{ "self-hosted", "pre-prod", "x86_64" }),
        queuedJob(2, &.{ "self-hosted", "pre-prod", "x86_64", "root" }),
    };
    // Two jobs for one machine: one start.
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "jobs=2") != null);
    // Still booting at the next polls: not run again, however long it takes.
    try testing.expectEqual(@as(u32, 0), r.scaler.act(30_000, &queued));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(20 * std.time.ms_per_min, &queued));
    try testing.expectEqual(@as(usize, 1), r.launched().len);
    // It ends well: the jobs are still queued (the runner registering), but the machine is not
    // asked again until the cooldown has passed.
    r.fake.end(.{ .exited = 0 });
    const t = 21 * std.time.ms_per_min;
    try testing.expectEqual(@as(u32, 0), r.scaler.act(t, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "kind=scale_started command=\"sudo multipass start zr-test\"") != null);
    try testing.expectEqual(@as(u32, 0), r.scaler.act(t + r.settings.cooldown_ms - 1, &queued));
    try testing.expectEqual(@as(u32, 1), r.scaler.act(t + r.settings.cooldown_ms, &queued));
    try testing.expectEqual(@as(usize, 2), r.launched().len);
}

test "two rules with one command run it once" {
    var r: Rig = undefined;
    try r.init("pre-prod = start zr-test\nroot,x86_64 = start zr-test\n");
    defer r.deinit();
    r.fake.outcome = null;
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &.{
        queuedJob(1, &.{"pre-prod"}),
        queuedJob(2, &.{ "root", "x86_64" }),
    }));
    try testing.expectEqual(@as(usize, 1), r.launched().len);
}

test "a failing command is said and tried again later, waiting longer after each failure" {
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    r.fake.outcome = .{ .exited = 2 };
    const queued = [_]Job{queuedJob(1, &.{ "self-hosted", "pre-prod", "x86_64" })};
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &queued));
    // Seen to fail at the next poll: 30 s before the next try.
    try testing.expectEqual(@as(u32, 0), r.scaler.act(1000, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "warn: kind=scale_command_failed " ++
        "command=\"sudo multipass start zr-test\" exit=2 took_ms=1000 failures=1 retry_s=30") != null);
    try testing.expectEqual(@as(u32, 0), r.scaler.act(30_999, &queued));
    try testing.expectEqual(@as(u32, 1), r.scaler.act(31_000, &queued));
    // The second failure: 60 s.
    try testing.expectEqual(@as(u32, 0), r.scaler.act(32_000, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "failures=2 retry_s=60") != null);
    try testing.expectEqual(@as(u32, 0), r.scaler.act(91_999, &queued));
    try testing.expectEqual(@as(u32, 1), r.scaler.act(92_000, &queued));
    // A command that cannot even be run counts the same; one that then works clears the count.
    r.fake.outcome = .{ .failed = error.FileNotFound };
    try testing.expectEqual(@as(u32, 0), r.scaler.act(93_000, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "err=FileNotFound") == null);
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "failures=3 retry_s=120") != null);
    try testing.expectEqual(@as(u32, 1), r.scaler.act(213_000, &queued));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(214_000, &queued));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "err=FileNotFound") != null);
    r.fake.outcome = .{ .exited = 0 };
    try testing.expectEqual(@as(u32, 1), r.scaler.act(214_000 + backoffMs(4), &queued));
    r.scaler.collect(214_000 + backoffMs(4) + 1);
    try testing.expectEqual(@as(u32, 0), r.scaler.commands[0].failures);
}

const named_rules =
    \\zr-test: pre-prod, x86_64 = sudo multipass start zr-test
    \\zr-qa:   qa, x86_64       = sudo multipass start zr-qa
    \\root, x86_64              = start-root-vm
;

test "a paused rule runs nothing however many jobs wait, said once; unpaused, it runs again" {
    var r: Rig = undefined;
    try r.init(named_rules);
    defer r.deinit();
    try r.pauseDir();
    const preprod = [_]Job{queuedJob(1, &.{ "self-hosted", "pre-prod", "x86_64" })};
    const both = [_]Job{ preprod[0], queuedJob(2, &.{ "self-hosted", "qa", "x86_64" }) };

    try r.pause("zr-test");
    // Poll after poll: zr-test's start is not run, and the pause is said at the first only; zr-qa,
    // not paused, starts.
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &both));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(30_000, &preprod));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(60_000, &preprod));
    try testing.expectEqual(@as(usize, 1), r.launched().len);
    try testing.expectEqualStrings("sudo multipass start zr-qa", r.launched()[0]);
    try testing.expectEqual(@as(usize, 1), r.count("kind=scale_paused"));
    var file_buf: [4200]u8 = undefined;
    const said = try std.fmt.bufPrint(&file_buf, "info: kind=scale_paused rule=1 name=zr-test jobs=1 job=1 " ++
        "command=\"sudo multipass start zr-test\" pause_file={s}/zr-test", .{r.settings.pause_dir});
    try testing.expect(std.mem.indexOf(u8, r.out.written(), said) != null);
    // No jobs while paused: nothing said.
    try testing.expectEqual(@as(u32, 0), r.scaler.act(90_000, &.{}));
    try testing.expectEqual(@as(usize, 1), r.count("kind=scale_paused"));

    // Unpaused: the next poll with a job starts the machine, and says the pause ended.
    try r.unpause("zr-test");
    try testing.expectEqual(@as(u32, 1), r.scaler.act(120_000, &preprod));
    try testing.expectEqualStrings("sudo multipass start zr-test", r.launched()[1]);
    try testing.expectEqual(@as(usize, 1), r.count("kind=scale_resumed name=zr-test"));

    // Paused again: said again, once.
    try r.pause("zr-test");
    r.scaler.collect(121_000);
    r.scaler.commands[0].not_before_ms = 0;
    try testing.expectEqual(@as(u32, 0), r.scaler.act(150_000, &preprod));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(180_000, &preprod));
    try testing.expectEqual(@as(usize, 2), r.count("kind=scale_paused"));
    // A pause lifted while no job waits is said at the next poll, jobs or not.
    try r.unpause("zr-test");
    try testing.expectEqual(@as(u32, 0), r.scaler.act(210_000, &.{}));
    try testing.expectEqual(@as(usize, 2), r.count("kind=scale_resumed"));
}

test "a file `all` pauses every rule, named or not" {
    var r: Rig = undefined;
    try r.init(named_rules);
    defer r.deinit();
    try r.pauseDir();
    const jobs = [_]Job{
        queuedJob(1, &.{ "self-hosted", "pre-prod", "x86_64" }),
        queuedJob(2, &.{ "self-hosted", "qa", "x86_64" }),
        queuedJob(3, &.{ "self-hosted", "root", "x86_64" }),
    };
    try r.pause("all");
    try testing.expectEqual(@as(u32, 0), r.scaler.act(0, &jobs));
    try testing.expectEqual(@as(u32, 0), r.scaler.act(30_000, &jobs));
    try testing.expectEqual(@as(usize, 0), r.launched().len);
    // Said once for each, the file `all` named.
    try testing.expectEqual(@as(usize, 3), r.count("kind=scale_paused"));
    try testing.expectEqual(@as(usize, 3), r.count("/all\n"));
    try r.unpause("all");
    try testing.expectEqual(@as(u32, 3), r.scaler.act(60_000, &jobs));
    try testing.expectEqual(@as(usize, 3), r.count("kind=scale_resumed"));
}

/// The rig as the coordinator of its rules' machines, `awake` of which say they have a unit of room.
const ClusterRig = struct {
    r: Rig,
    c: cluster.Coordinator,

    const text =
        \\big:    linux, x64 = start big
        \\small:  linux, x64 = start small
        \\arm:    linux, arm64 = start arm
        \\extra:  macos = start extra
    ;
    const keys = [_]cluster.Named{
        .{ .name = "big", .key = cluster.testKey('b', 32) },
        .{ .name = "small", .key = cluster.testKey('s', 32) },
        .{ .name = "arm", .key = cluster.testKey('a', 32) },
    };
    const x64 = [_]Job{ queuedJob(1, &.{ "linux", "x64" }), queuedJob(2, &.{ "linux", "x64" }) };

    fn init(k: *ClusterRig) !void {
        try k.r.init("a = b");
        const arena = k.r.arena.allocator();
        var why: RuleError = .{};
        const rules = try parseRules(arena, text, &keys, &why);
        k.r.scaler = try Scaler(FakeLaunch).init(arena, testing.io, rules, &k.r.settings, &k.r.fake, &k.r.out.writer);
        var keys_why: []const u8 = "";
        const members = try membersOf(arena, rules, &keys, &keys_why);
        k.c = .{ .gpa = testing.allocator, .io = testing.io, .members = members, .started_ms = -std.time.ms_per_min };
        k.r.scaler.coordinator = &k.c;
    }

    fn deinit(k: *ClusterRig) void {
        k.c.deinit();
        k.r.deinit();
    }

    fn awake(k: *ClusterRig, i: usize, now_ms: i64, room: u32) void {
        k.c.members[i].heard_ms = now_ms;
        k.c.members[i].beat.room = room;
    }

    /// The commands run by a poll at `now_ms`.
    fn poll(k: *ClusterRig, now_ms: i64, jobs: []const Job) []const []const u8 {
        const before = k.r.launched().len;
        _ = k.r.scaler.act(now_ms, jobs);
        return k.r.launched()[before..];
    }

    fn expect(started: []const []const u8, want: []const []const u8) !void {
        try testing.expectEqual(want.len, started.len);
        for (started, want) |s, w| try testing.expectEqualStrings(w, s);
    }
};

test "machines of the cluster are started one at a time, the next once the last is up and full" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    k.r.fake.outcome = null;
    // Two jobs, two machines asleep: one starts. A job for others starts its own.
    try ClusterRig.expect(k.poll(0, &ClusterRig.x64), &.{"start big"});
    try testing.expect(std.mem.indexOf(u8, k.r.out.written(), "kind=scale_start rule=1 labels=linux,x64 jobs=2 job=1") != null);
    try ClusterRig.expect(k.poll(30_000, &.{ ClusterRig.x64[0], queuedJob(3, &.{ "linux", "arm64" }) }), &.{"start arm"});
    // Its command is over, and it boots.
    k.r.fake.end(.{ .exited = 0 });
    try ClusterRig.expect(k.poll(60_000, &ClusterRig.x64), &.{});
    try ClusterRig.expect(k.poll(90_000, &ClusterRig.x64), &.{});
    // Up, with room for one of the two.
    k.awake(0, 119_000, 1);
    try ClusterRig.expect(k.poll(120_000, ClusterRig.x64[0..1]), &.{});
    try ClusterRig.expect(k.poll(120_000, &ClusterRig.x64), &.{"start small"});
}

test "no machine is started while one awake has room, nor before those awake had time to say so" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    k.c.started_ms = 0;
    // The rule with no key is as it is without a cluster.
    const jobs = ClusterRig.x64 ++ [_]Job{queuedJob(4, &.{"macos"})};
    try ClusterRig.expect(k.poll(1000, &jobs), &.{"start extra"});
    k.awake(1, 29_000, 2);
    try ClusterRig.expect(k.poll(30_000, &ClusterRig.x64), &.{});
    // The room is not there after all: another is started.
    k.awake(1, 91_000, 2);
    try ClusterRig.expect(k.poll(92_000, &ClusterRig.x64), &.{"start big"});
}

test "a machine that was started and is not heard from comes after the others, and is started again" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    const job = ClusterRig.x64[0..1];
    try ClusterRig.expect(k.poll(0, job), &.{"start big"});
    try ClusterRig.expect(k.poll(1000, job), &.{});
    try ClusterRig.expect(k.poll(1000 + boot_wait_ms - 1, job), &.{});
    try ClusterRig.expect(k.poll(1000 + boot_wait_ms, job), &.{"start small"});
    // Neither has a word to say (no key on them, perhaps): each is started at its cooldown, as
    // without a cluster, the one started longest ago first.
    try ClusterRig.expect(k.poll(1000 + 2 * boot_wait_ms, job), &.{});
    try ClusterRig.expect(k.poll(1000 + 3 * boot_wait_ms, job), &.{"start big"});
    try ClusterRig.expect(k.poll(2000 + 3 * boot_wait_ms, job), &.{});
    try ClusterRig.expect(k.poll(10 * std.time.ms_per_min, job), &.{"start small"});
}

test "a machine that was started in vain is not the first choice for the next job" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    const job = ClusterRig.x64[0..1];
    try ClusterRig.expect(k.poll(0, job), &.{"start big"});
    try ClusterRig.expect(k.poll(1000, &.{}), &.{});
    // Its cooldown is long over, and it was not heard from: the other, though later in the file.
    try ClusterRig.expect(k.poll(20 * std.time.ms_per_min, job), &.{"start small"});
}

test "a machine that was up and went to sleep is started without waiting out its cooldown; a failure is" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    const job = ClusterRig.x64[0..1];
    try ClusterRig.expect(k.poll(0, job), &.{"start big"});
    k.awake(0, 20_000, 1);
    try ClusterRig.expect(k.poll(21_000, &.{}), &.{});
    try ClusterRig.expect(k.poll(60_000, job), &.{"start big"});
    // The command fails: the next machine at once, and this one after its backoff.
    k.r.fake.outcome = .{ .exited = 1 };
    k.awake(0, 70_000, 1);
    try ClusterRig.expect(k.poll(100_000, job), &.{"start big"});
    try ClusterRig.expect(k.poll(101_000, job), &.{"start small"});
    try ClusterRig.expect(k.poll(102_000, job), &.{});
    try ClusterRig.expect(k.poll(132_000, job), &.{"start big"});
}

test "a paused machine of the cluster is passed over for the next, said once" {
    var k: ClusterRig = undefined;
    try k.init();
    defer k.deinit();
    try k.r.pauseDir();
    try k.r.pause("big");
    const job = ClusterRig.x64[0..1];
    try ClusterRig.expect(k.poll(0, job), &.{"start small"});
    try ClusterRig.expect(k.poll(1000, job), &.{});
    try k.r.pause("small");
    try ClusterRig.expect(k.poll(10 * std.time.ms_per_min, job), &.{});
    try ClusterRig.expect(k.poll(11 * std.time.ms_per_min, job), &.{});
    try testing.expectEqual(@as(usize, 1), k.r.count("kind=scale_paused rule=1 name=big"));
    try testing.expectEqual(@as(usize, 1), k.r.count("kind=scale_paused rule=2 name=small"));
    try k.r.unpause("big");
    try ClusterRig.expect(k.poll(12 * std.time.ms_per_min, &.{}), &.{});
    try testing.expectEqual(@as(usize, 1), k.r.count("kind=scale_resumed name=big"));
}

test "two rules have the same labels only as two machines of the cluster" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var why: RuleError = .{};
    try testing.expectError(error.InvalidRules, parseRules(a.allocator(), ClusterRig.text, ClusterRig.keys[0..1], &why));
    try testing.expectEqual(@as(usize, 2), why.line);
    const r = try parseRules(a.allocator(), ClusterRig.text, &ClusterRig.keys, &why);
    try testing.expectEqual(@as(usize, 4), r.rules.len);

    // The machines are in the rules' order, whatever the keys'.
    var keys_why: []const u8 = "";
    const members = try membersOf(a.allocator(), r, &.{ ClusterRig.keys[2], ClusterRig.keys[1], ClusterRig.keys[0] }, &keys_why);
    try testing.expectEqualStrings("big", members[0].name);
    try testing.expectEqualStrings("arm", members[2].name);
    try testing.expectError(error.InvalidKeys, membersOf(a.allocator(), r, &.{.{ .name = "none", .key = "" }}, &keys_why));
    try testing.expectEqualStrings("none: no rule has this name", keys_why);
    const two = try parseRules(a.allocator(), "m: a = start\nm: b = begin", &.{}, &why);
    try testing.expectError(error.InvalidKeys, membersOf(a.allocator(), two, &.{.{ .name = "m", .key = "" }}, &keys_why));
}

test "settings: where to listen goes with the keys, and a Gitea or Forgejo has its own token and scope" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t");
    try env.put("GH_SCOPE", "o/r");
    try env.put("SCALE_RULES_FILE", "/r");
    try testing.expectEqual(null, (try Settings.load(&env)).listen);
    try env.put("SCALE_LISTEN", "192.0.2.7:8590");
    try testing.expectError(error.ListenWithoutKeys, Settings.load(&env));
    try env.put("SCALE_CLUSTER_KEYS_FILE", "/k");
    try testing.expectEqual(@as(u16, 8590), (try Settings.load(&env)).listen.?.getPort());
    try env.put("SCALE_LISTEN", "0.0.0.0:8590");
    try testing.expectError(error.InvalidListen, Settings.load(&env));
    _ = env.swapRemove("SCALE_LISTEN");
    try testing.expectError(error.ListenWithoutKeys, Settings.load(&env));
    _ = env.swapRemove("SCALE_CLUSTER_KEYS_FILE");

    try env.put("SCALE_PLATFORM", "gitlab");
    try testing.expectError(error.InvalidPlatform, Settings.load(&env));
    try env.put("SCALE_PLATFORM", "forgejo");
    try env.put("SCALE_GITEA_URL", "https://forge.example");
    try testing.expectError(error.InvalidForge, Settings.load(&env));
    try env.put("SCALE_GITEA_SCOPE", "org:acme");
    try testing.expectError(error.MissingForgeToken, Settings.load(&env));
    try env.put("SCALE_GITEA_API_TOKEN", "ft");
    const s = try Settings.load(&env);
    try testing.expectEqualStrings("ft", s.token);
    try testing.expectEqualStrings("org:acme", s.forge_scope);
}

test "a stop ends the commands still running before the scaler exits" {
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    r.fake.outcome = null;
    try testing.expectEqual(@as(u32, 1), r.scaler.act(0, &.{queuedJob(1, &.{ "pre-prod", "x86_64" })}));
    // `--once` waits for them (its test ends them first); a stop asks the launcher to end them.
    r.scaler.finish(1000, false);
    try testing.expectEqual(@as(u32, 1), r.fake.stops);
    try testing.expect(!r.scaler.commands[0].running);
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "kind=scale_stopping_command command=\"sudo multipass start zr-test\"") != null);
    // Nothing running: the launcher is not asked.
    r.scaler.finish(2000, false);
    try testing.expectEqual(@as(u32, 1), r.fake.stops);
}

test "backoffMs: 30 s doubling up to 10 minutes" {
    try testing.expectEqual(@as(i64, 0), backoffMs(0));
    try testing.expectEqual(@as(i64, 30_000), backoffMs(1));
    try testing.expectEqual(@as(i64, 60_000), backoffMs(2));
    try testing.expectEqual(@as(i64, 480_000), backoffMs(5));
    try testing.expectEqual(@as(i64, 600_000), backoffMs(6));
    try testing.expectEqual(@as(i64, 600_000), backoffMs(std.math.maxInt(u32)));
}

const testserver = @import("testing/github_testserver.zig");

/// A GitHub with run 11 queued and run 12 in progress: 11's one job for pre-prod x86_64 (queued),
/// 12's for QA (one done, one queued) and for an arm64 pre-prod machine no rule names.
fn fakeActions(server: *testserver.Server) void {
    server.actions = .{
        .queued = "{\"total_count\":1,\"workflow_runs\":[{\"id\":11,\"status\":\"queued\"}]}",
        .in_progress = "{\"total_count\":2,\"workflow_runs\":[{\"id\":12,\"status\":\"in_progress\"},{\"id\":11}]}",
        .jobs = &.{
            .{ .run = 11, .body =
            \\{"total_count":1,"jobs":[{"id":101,"name":"Tests (x86_64)","status":"queued",
            \\  "labels":["self-hosted","pre-prod","x86_64"]}]}
            },
            .{ .run = 12, .body =
            \\{"total_count":3,"jobs":[
            \\  {"id":121,"name":"QA","status":"completed","labels":["self-hosted","qa","x86_64"]},
            \\  {"id":122,"name":"QA again","status":"queued","labels":["self-hosted","QA","x86_64","root"]},
            \\  {"id":123,"name":"Tests (arm64)","status":"queued","labels":["self-hosted","pre-prod","arm64"]}]}
            },
        },
    };
}

fn testConfig(arena: Allocator, server: *const testserver.Server, s: *Settings) !Config {
    var url_buf: [64]u8 = undefined;
    s.api = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", ""));
    return .{ .gh_token = "t", .scope = .{ .repo = .{ .owner = "o", .name = "r" } }, .github_api = s.api };
}

test "the queue from GitHub: queued and in-progress runs, each run once, their queued jobs" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    fakeActions(&server);
    var s: Settings = .{ .token = "t", .owner = "o", .repo = "r", .rules_file = "" };
    const cfg = try testConfig(a.allocator(), &server, &s);
    var refusal: jitconfig.Refusal = .{};
    const q = try queuedJobs(a.allocator(), testing.io, &cfg, &s, &refusal);
    // Two lists of runs and the jobs of runs 11 and 12: 4 calls, run 11 not asked twice.
    try testing.expectEqual(@as(u32, 4), q.calls);
    try testing.expectEqual(@as(u32, 4), server.actions_calls.load(.acquire));
    try testing.expectEqual(@as(usize, 3), q.jobs.len);
    try testing.expectEqual(@as(u64, 101), q.jobs[0].id);
    try testing.expectEqual(@as(u64, 122), q.jobs[1].id);
    try testing.expectEqualStrings("QA again", q.jobs[1].name);
    try testing.expectEqual(@as(u64, 12), q.jobs[1].run_id);
    // Runs past `max_runs` are left for later.
    s.max_runs = 1;
    const one = try queuedJobs(a.allocator(), testing.io, &cfg, &s, &refusal);
    try testing.expectEqual(@as(u32, 3), one.calls);
    try testing.expectEqual(@as(usize, 1), one.jobs.len);
}

test "a poll against GitHub starts the machines its queued jobs ask for, once each" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    fakeActions(&server);
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    const cfg = try testConfig(a.allocator(), &server, &r.settings);
    try testing.expectEqual(loop.Exit.done, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
    try testing.expectEqual(@as(usize, 2), r.launched().len);
    try testing.expectEqualStrings("sudo multipass start zr-test", r.launched()[0]);
    try testing.expectEqualStrings("sudo multipass start zr-qa", r.launched()[1]);
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "job=122 job_name=\"QA again\"") != null);
}

test "GitHub's rate limit is waited out, and a refused token stops the scaler with the hint" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    fakeActions(&server);
    var r: Rig = undefined;
    try r.init(cowbird_rules);
    defer r.deinit();
    const cfg = try testConfig(a.allocator(), &server, &r.settings);

    // Spent: said, with the wait, and nothing started on a poll that saw nothing.
    server.actions.limited = 1;
    try testing.expectEqual(loop.Exit.done, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "warn: kind=github_rate_limited what=scale http=403") != null);
    try testing.expectEqual(@as(usize, 0), r.launched().len);

    // Refused: the scaler stops with exit 2, which systemd does not restart, saying what the
    // token needs.
    server.actions.refuse = true;
    try testing.expectEqual(loop.Exit.github, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "error: kind=github_refused http=403") != null);
    try testing.expect(std.mem.indexOf(u8, r.out.written(), "Actions: read") != null);
    try testing.expectEqual(@as(usize, 0), r.launched().len);
}

test "the shell launcher runs the command, says how it ended, and kills one past its timeout" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var sh: Shell = .{ .io = testing.io, .environ = &env, .timeout_ms = 60_000 };
    var ok: Command = .{ .text = "true" };
    var bad: Command = .{ .text = "exit 3" };
    var missing: Command = .{ .text = "/nonexistent/zr-scale-command" };
    for ([_]*Command{ &ok, &bad, &missing }) |c| {
        sh.launch(c);
        c.future.?.await(testing.io);
        try testing.expect(c.done.load(.acquire));
    }
    try testing.expect(ok.outcome.ok());
    try testing.expectEqual(Outcome{ .exited = 3 }, bad.outcome);
    try testing.expectEqual(Outcome{ .exited = 127 }, missing.outcome);
    // A command that would run for a minute, and what it started, killed at the timeout.
    sh.timeout_ms = 100;
    var slow: Command = .{ .text = "sleep 60 & sleep 60" };
    sh.launch(&slow);
    slow.future.?.await(testing.io);
    try testing.expectEqual(Outcome.timed_out, slow.outcome);
}

/// A scaler that runs `command` with the real shell launcher for a queued pre-prod job, and stops
/// as `watch` does when a stop signal comes, once the command has said it is ready (`touch $1`,
/// the path in `{s}`): whether the command's process group is gone after, and which signal ended
/// it.
fn stopRealCommand(comptime command: []const u8, grace_ms: i64, ended_by: []const u8) !void {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a.allocator());
    const ready = try std.fmt.allocPrint(a.allocator(), "{s}/ready", .{dir});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var sh: Shell = .{ .io = testing.io, .environ = &env, .timeout_ms = 10 * std.time.ms_per_min, .grace_ms = grace_ms };
    const settings: Settings = .{ .token = "t", .owner = "o", .repo = "r", .rules_file = "", .pause_dir = "/nonexistent/zr-scale-pause" };
    var why: RuleError = .{};
    const rules = try parseRules(a.allocator(), try std.fmt.allocPrint(a.allocator(), "vm: pre-prod = " ++ command, .{ready}), &.{}, &why);
    var scaler = try Scaler(Shell).init(a.allocator(), testing.io, rules, &settings, &sh, &out.writer);
    try testing.expectEqual(@as(u32, 1), scaler.act(0, &.{queuedJob(1, &.{"pre-prod"})}));
    const pgid = scaler.commands[0].pgid;
    try testing.expect(pgid > 0);
    // Waits for the command to be ready, at most a minute.
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (tmp.dir.access(testing.io, "ready", .{})) |_| break else |_| {}
        try testing.expect(waited < 6000);
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(groupAlive(pgid));
    scaler.finish(1000, false);
    // The group is gone, every process of it, and the command counted as ended by a signal.
    try testing.expect(!groupAlive(pgid));
    try testing.expect(!scaler.commands[0].running);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.written(), "kind=scale_command_failed"));
    testing.expect(std.mem.indexOf(u8, out.written(), ended_by) != null) catch |e| {
        std.debug.print("{s}\n", .{out.written()});
        return e;
    };
}

test "a stop ends a running command's process group: SIGTERM, which a sudo relays" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // Two processes in the group, for a minute: the shell and its sleep. A grace of a minute:
    // SIGTERM ends them, not the SIGKILL after it.
    try stopRealCommand("sleep 60 & touch {s}; wait", std.time.ms_per_min, " signal=15 ");
}

test "a stop ends a running command's process group: SIGKILL after the grace, for one deaf to SIGTERM" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    // SIGTERM ignored by the shell and the sleeps it starts (an ignored signal stays ignored
    // across exec).
    try stopRealCommand("trap '' TERM; sleep 60 & touch {s}; wait", 200, " signal=9 ");
}

const forge_testserver = @import("testing/gitea_testserver.zig");

test "a poll against Gitea and Forgejo starts the machines their waiting jobs ask for; a refused token stops it" {
    const cases = [_]struct { platform: config.Platform, path: []const u8, body: []const u8 }{
        .{ .platform = .gitea, .path = "orgs/acme/actions/jobs?status=queued&limit=50", .body =
        \\{"total_count":2,"jobs":[{"id":7,"run_id":3,"name":"Tests","status":"queued","labels":["pre-prod","x86_64"]},
        \\  {"id":8,"run_id":3,"name":"Lint","status":"in_progress","labels":["qa","x86_64"]}]}
        },
        .{ .platform = .forgejo, .path = "orgs/acme/actions/runners/jobs", .body =
        \\[{"id":7,"run_id":3,"name":"Tests","status":"waiting","runs_on":["pre-prod","x86_64"],"handle":"h"},
        \\ {"id":8,"run_id":3,"name":"Lint","status":"running","runs_on":["qa","x86_64"]}]
        },
    };
    for (cases) |case| {
        var server: forge_testserver.Server = undefined;
        try server.start();
        defer server.stop();
        var url_buf: [64]u8 = undefined;
        var r: Rig = undefined;
        try r.init(cowbird_rules);
        defer r.deinit();
        r.settings.platform = case.platform;
        r.settings.forge_url = server.url(&url_buf);
        r.settings.forge_scope = "org:acme";
        const cfg: Config = .{ .gh_token = "", .scope = undefined };
        try server.reply(case.path, "200 OK", case.body);
        try testing.expectEqual(loop.Exit.done, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
        try testing.expectEqual(@as(usize, 1), r.launched().len);
        try testing.expectEqualStrings("sudo multipass start zr-test", r.launched()[0]);
        try testing.expectEqual(@as(usize, 1), r.count("job=7 job_name=Tests"));
        // None waiting, as each says it.
        try server.reply(case.path, "200 OK", if (case.platform == .gitea) "{\"jobs\":null}" else "null");
        try testing.expectEqual(loop.Exit.done, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
        try testing.expectEqual(@as(usize, 0), r.count("scale_poll_failed"));
        try server.reply(case.path, "500 Internal Server Error", "{\"message\":\"busy\"}");
        try testing.expectEqual(loop.Exit.done, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
        try testing.expectEqual(@as(usize, 1), r.count("warn: kind=scale_poll_failed http=500"));
        try server.reply(case.path, "403 Forbidden", "{\"message\":\"no scope\"}");
        try testing.expectEqual(loop.Exit.github, try watch(testing.allocator, testing.io, &cfg, &r.scaler, true));
        try testing.expectEqual(@as(usize, 1), r.count("error: kind=gitea_refused http=403"));
        try testing.expectEqualStrings("Bearer t", server.nth(case.path, 0).authorization);
    }
}
