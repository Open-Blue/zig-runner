//! A rootless job's own user and network namespaces, for its `services:` (#353;
//! docs/decisions/0036-rootless-services-use-slirp4netns.md). A root runner gives each job a range
//! of ids and a network on its bridge (`net.upMain`); a rootless runner cannot, so for a job with
//! services:
//!
//! - **Ids.** A helper of the runner's (`zig-runner native-rootless-net`) makes a user namespace,
//!   and the runner has it mapped by `newuidmap` and `newgidmap` (Ubuntu's `uidmap`): the job's
//!   root is the runner's own user, and ids 1 to 65535 are the first of the user's subordinate
//!   ids (`/etc/subuid`, `/etc/subgid`), as rootless Podman maps a container's. Services run in it
//!   with that whole range; steps in a namespace of their own inside it that maps only its root
//!   (`sandbox.Join.own_userns`), so their layers stay the runner user's, as the store expects.
//! - **A network.** The helper then makes a network namespace that the job's user namespace owns,
//!   brings `lo` up and makes the job's egress rules in it (`nft.jobEgress`). Steps, services and
//!   the port relay join it, so they share one loopback as on a root runner. The internet is
//!   reached through slirp4netns (Ubuntu's package), which the runner starts on the helper's
//!   namespaces and which makes the job's connections from the host's network.
//!
//! The helper holds the namespaces for the job's life: its stdin is its lifeline. When that
//! closes it removes the services' directories (`V<n>`), whose files belong to subordinate ids
//! that the runner's own user cannot remove, as the job's root, which can; then it ends.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sandbox = @import("sandbox.zig");
const net = @import("net.zig");
const nft = @import("nft.zig");
const logfmt = @import("../logfmt.zig");

const Allocator = std.mem.Allocator;

/// The helper's subcommand (`main.zig` dispatches it): `native-rootless-net net <job dir>
/// [dns=<IPv4>...] [allow=<prefix>...]`, or `native-rootless-net remove <job dir>`, which only
/// maps itself and removes the services' directories of a job a dead runner left (`Backend.sweep`).
pub const command = "native-rootless-net";

/// Ids mapped past the job's root: 1 to 65535, so the job has 65536, as a root runner's slot has.
pub const ids_mapped: u32 = 65535;

/// slirp4netns's network in the job's namespace (`--configure`): `tap0` is 10.0.2.100, the
/// gateway 10.0.2.2, its own resolver 10.0.2.3 (not used: the job's resolver is the host's,
/// `net.jobResolver`, and every 10/8 address is blocked, `nft.jobEgress`).
pub const slirp_subnet: net.Subnet = .{ .base = .{ 10, 0, 2, 0 }, .prefix = 24 };

/// What a rootless runner's jobs need for their services, found when the runner starts
/// (`prerequisites`): ready, or the first thing missing, which fails such a job in "Set up job".
pub const Prereqs = union(enum) {
    ready: Tools,
    missing: []const u8,
};

pub const Tools = struct {
    newuidmap: []const u8,
    newgidmap: []const u8,
    slirp4netns: []const u8,
    /// The runner's own ids: the job's root.
    uid: u32,
    gid: u32,
    /// The first of the runner user's subordinate ids: the job's 1.
    subuid: u32,
    subgid: u32,
};

/// The host's files `prerequisites` reads.
pub const Files = struct {
    passwd: []const u8 = "/etc/passwd",
    subuid: []const u8 = "/etc/subuid",
    subgid: []const u8 = "/etc/subgid",
};

/// What Ubuntu's AppArmor says of user namespaces for this process: restricted
/// (`kernel.apparmor_restrict_unprivileged_userns=1`), and the process's own label (`unconfined`
/// when no profile, as `deploy/apparmor`'s, grants it `userns`).
pub const AppArmor = struct {
    restricted: bool,
    label: []const u8,
};

const no_services = "native `services:` on a rootless runner need ";

/// Whether this machine has what a rootless runner's job with services needs, for the user
/// `uid`:`gid`, looking for the programs in `path` (the runner's `PATH`): the id helpers, set-uid
/// root or with file capabilities; a range of `ids_mapped` subordinate ids of the user's in each
/// file; slirp4netns; and user namespaces the runner may make itself.
pub fn prerequisites(
    arena: Allocator,
    path: []const u8,
    files: Files,
    uid: u32,
    gid: u32,
    apparmor: AppArmor,
    io: std.Io,
) !Prereqs {
    const name = userName(arena, io, files.passwd, uid);
    var tools: Tools = .{
        .newuidmap = "",
        .newgidmap = "",
        .slirp4netns = "",
        .uid = uid,
        .gid = gid,
        .subuid = 0,
        .subgid = 0,
    };
    inline for (.{ "newuidmap", "newgidmap" }) |helper| {
        const found = (try findProgram(arena, path, helper)) orelse return .{ .missing = no_services ++
            "newuidmap and newgidmap, which are not on the runner's PATH (`sudo apt install uidmap`)" };
        if (!privileged(arena, found)) return .{ .missing = try std.fmt.allocPrint(arena, no_services ++
            "{s} to be set-uid root or to have file capabilities, which {s} has neither " ++
            "(`sudo apt install --reinstall uidmap`)", .{ helper, found }) };
        @field(tools, helper) = found;
    }
    for ([_][]const u8{ files.subuid, files.subgid }, 0..) |file, i| {
        const text = std.Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(1 << 20)) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => "",
        };
        const first = rangeOf(text, name, uid) orelse return .{ .missing = try std.fmt.allocPrint(arena, no_services ++
            "a range of at least {d} subordinate ids for the runner's user ({s}) in {s}, which has " ++
            "none (`sudo usermod --add-subuids 100000-165535 --add-subgids 100000-165535 {s}`, with " ++
            "a range no other user has)", .{ ids_mapped, if (name.len > 0) name else "?", file, if (name.len > 0) name else "<user>" }) };
        if (i == 0) tools.subuid = first else tools.subgid = first;
    }
    tools.slirp4netns = (try findProgram(arena, path, "slirp4netns")) orelse return .{ .missing = no_services ++
        "slirp4netns, which is not on the runner's PATH (`sudo apt install slirp4netns`)" };
    if (apparmor.restricted and std.mem.startsWith(u8, apparmor.label, "unconfined")) return .{ .missing = no_services ++
        "user namespaces the runner makes itself, which Ubuntu restricts here " ++
        "(kernel.apparmor_restrict_unprivileged_userns=1) with no AppArmor profile granting them to the " ++
        "runner: install deploy/apparmor/usr.local.bin.zig-runner (docs/running.md, \"Without root\")" };
    return .{ .ready = tools };
}

/// The user's name in `/etc/passwd` (the subordinate ids files name users so), or "".
fn userName(arena: Allocator, io: std.Io, passwd: []const u8, uid: u32) []const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, passwd, arena, .limited(16 << 20)) catch return "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        _ = f.next() orelse continue;
        const id = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        if (id == uid) return name;
    }
    return "";
}

/// The first id of the first range in a subordinate ids file's `text` that is `name`'s (or
/// `uid`'s, as a number) and holds `ids_mapped`, within 32 bits; null when there is none.
fn rangeOf(text: []const u8, name: []const u8, uid: u32) ?u32 {
    var buf: [10]u8 = undefined;
    const uid_text = std.fmt.bufPrint(&buf, "{d}", .{uid}) catch return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, std.mem.trim(u8, line, " \t\r"), ':');
        const who = f.next() orelse continue;
        if (!std.mem.eql(u8, who, uid_text) and (name.len == 0 or !std.mem.eql(u8, who, name))) continue;
        const first = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        const count = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue;
        if (count < ids_mapped or @as(u64, first) + ids_mapped > std.math.maxInt(u32)) continue;
        return first;
    }
    return null;
}

test "slirp4netns is ready on its \"1\", after its warnings' lines, not on a warning" {
    try std.testing.expect(readyIn("1"));
    try std.testing.expect(readyIn("WARNING: Support for seccomp is experimental\n1"));
    try std.testing.expect(!readyIn("WARNING: Support for seccomp is experimental\n"));
    try std.testing.expect(!readyIn("WARNING: Supp"));
    try std.testing.expect(!readyIn(""));
}

test "the runner user's subordinate ids: by name or by uid, the first range big enough" {
    const text = "other:100000:65536\nzrtest:200000:1000\nzrtest:300000:65536\n1001:400000:65536\n";
    try std.testing.expectEqual(@as(?u32, 300000), rangeOf(text, "zrtest", 1000));
    try std.testing.expectEqual(@as(?u32, 400000), rangeOf(text, "runner", 1001));
    try std.testing.expectEqual(@as(?u32, null), rangeOf(text, "nobody", 65534));
    try std.testing.expectEqual(@as(?u32, null), rangeOf("zrtest:4294967000:65536\n", "zrtest", 1000));
    try std.testing.expectEqual(@as(?u32, null), rangeOf("", "", 1000));
}

/// `name` in the first directory of `path` that has it as an executable file, or null.
fn findProgram(arena: Allocator, path: []const u8, name: []const u8) !?[]const u8 {
    var dirs = std.mem.splitScalar(u8, if (path.len > 0) path else default_path, ':');
    while (dirs.next()) |d| {
        if (d.len == 0 or d[0] != '/') continue;
        const full = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ d, name }, 0);
        if (linux.errno(linux.access(full, linux.X_OK)) == .SUCCESS) return full;
    }
    return null;
}

const default_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

/// Whether `file` may map ids it does not own: set-uid root, or with file capabilities (as some
/// distributions ship `newuidmap`).
fn privileged(arena: Allocator, file: []const u8) bool {
    const p = arena.dupeSentinel(u8, file, 0) catch return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, p, 0, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS) return false;
    if (st.uid == 0 and st.mode & linux.S.ISUID != 0) return true;
    var cap: [64]u8 = undefined;
    return linux.errno(linux.getxattr(p, "security.capability", &cap, cap.len)) == .SUCCESS;
}

/// A rootless job's namespaces, held by their helper, with slirp4netns on them (`start`).
pub const Running = struct {
    helper: std.process.Child,
    lifeline: std.Io.File,
    slirp: std.process.Child,
    /// slirp4netns's `--exit-fd`: it ends when this closes.
    slirp_exit: std.Io.File,
    /// How a step joins them (`own_userns`); a service's is `forService`.
    join: sandbox.Join,

    /// A service's join: the job's own user namespace, with its range.
    pub fn forService(r: *const Running) sandbox.Join {
        var j = r.join;
        j.own_userns = false;
        return j;
    }

    /// slirp4netns ended, then the helper, which removes the services' directories first. After
    /// every service and step has ended (`Backend.deinit`). What the job's rules dropped, as the
    /// helper says it at its end; null when it did not.
    pub fn stop(r: *Running, io: std.Io) ?nft.Blocked {
        r.slirp_exit.close(io);
        _ = r.slirp.wait(io) catch |e| std.log.debug("native: slirp4netns: {t}", .{e});
        r.lifeline.close(io);
        var buf: [64]u8 = undefined;
        const said: ?nft.Blocked = if (lineOf(io, &r.helper, &buf) catch null) |line| blockedIn(line) else null;
        const term = r.helper.wait(io) catch |e| {
            std.log.debug("native: the job's namespaces' helper: {t}", .{e});
            return said;
        };
        if (term != .exited or term.exited != 0)
            logfmt.warn("rootless_net_helper_failed", "term={any}", .{term});
        return said;
    }
};

/// The helper's last line, `blocked <net> <host>`.
fn blockedIn(line: []const u8) ?nft.Blocked {
    var words = std.mem.splitScalar(u8, line, ' ');
    if (!std.mem.eql(u8, words.first(), "blocked")) return null;
    const to_net = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
    const to_host = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
    return .{ .net = to_net, .host = to_host };
}

test "the helper's last line gives what the job's rules dropped" {
    try std.testing.expectEqual(nft.Blocked{ .net = 12, .host = 3 }, blockedIn("blocked 12 3").?);
    for ([_][]const u8{ "", "ready", "blocked", "blocked 1", "blocked x 2" }) |l|
        try std.testing.expect(blockedIn(l) == null);
}

/// The job's namespaces made for its directory `dir` (`Backend.rootlessNetwork`): the helper
/// started and mapped, its rules made for the nameservers `dns` and the operator's `allow`, then
/// slirp4netns on them, moved into `cgroup` (the job's services' cgroup) where there is one. On
/// failure `why` says what failed, in the helper's or slirp4netns's own words, and nothing is left
/// running.
pub fn start(
    arena: Allocator,
    io: std.Io,
    self_exe: []const u8,
    tools: Tools,
    dir: []const u8,
    dns: []const [4]u8,
    allow: []const net.Prefix,
    cgroup: ?[]const u8,
    why: *[]const u8,
) !Running {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ self_exe, command, "net", dir });
    for (dns) |a| try argv.append(arena, try std.fmt.allocPrint(arena, "dns={d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }));
    for (allow) |p| try argv.append(arena, try std.fmt.allocPrint(arena, "allow={d}.{d}.{d}.{d}/{d}", .{
        p.base[0], p.base[1], p.base[2], p.base[3], p.len,
    }));
    var helper = try mapped(arena, io, argv.items, tools, why);
    const lifeline = helper.stdin.?;
    helper.stdin = null;
    // Until slirp4netns is up, a failure ends the helper: its lifeline closed, it is waited for.
    var helper_waited = false;
    errdefer {
        lifeline.close(io);
        if (!helper_waited) _ = helper.wait(io) catch |e| std.log.debug("native: the job's namespaces' helper: {t}", .{e});
    }
    if (!try lineIs(io, &helper, "ready")) {
        helper_waited = true;
        why.* = try helperWhy(arena, io, &helper, "the job's namespaces' helper ended before its network was made");
        return error.RootlessNetworkFailed;
    }
    const pid = helper.id orelse return error.RootlessNetworkFailed;
    var join: sandbox.Join = .{
        .userns = try std.fmt.allocPrint(arena, "/proc/{d}/ns/user", .{pid}),
        .netns = try std.fmt.allocPrint(arena, "/proc/{d}/ns/net", .{pid}),
        .userns_ino = 0,
        .netns_ino = 0,
    };
    join.userns_ino = try inode(arena, join.userns);
    join.netns_ino = try inode(arena, join.netns);

    // `--configure`: `tap0` addressed and the default route through it. Its sandbox and seccomp
    // filter hold it to what it needs; `--disable-host-loopback` refuses the job's connections
    // to 10.0.2.2, the host's loopback, which the job's rules drop too.
    const pid_text = try std.fmt.allocPrint(arena, "{d}", .{pid});
    var empty: std.process.Environ.Map = .init(arena);
    var slirp = std.process.spawn(io, .{
        .argv = &.{
            tools.slirp4netns,  "--configure",      "--mtu=65520", "--disable-host-loopback",
            "--enable-sandbox", "--enable-seccomp", "--exit-fd=0", "--ready-fd=1",
            pid_text,           "tap0",
        },
        .environ_map = &empty,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| {
        if (e == error.Canceled) return e;
        why.* = try std.fmt.allocPrint(arena, "starting {s}: {t}", .{ tools.slirp4netns, e });
        return error.RootlessNetworkFailed;
    };
    const slirp_exit = slirp.stdin.?;
    slirp.stdin = null;
    // `--ready-fd` is written "1" once `tap0` is configured; nothing, if it fails first. Its
    // warnings come before it on the same stdout ("WARNING: Support for seccomp is
    // experimental"), each a line; the "1" is not.
    if (!slirpReady(io, &slirp)) {
        slirp_exit.close(io);
        why.* = try helperWhy(arena, io, &slirp, "slirp4netns ended before the job's network was up");
        return error.RootlessNetworkFailed;
    }
    // Its traffic is the job's: held to the job's limits, as the port relay is.
    if (cgroup) |cg| moveTo(arena, io, cg, pid_text, slirp.id);
    return .{ .helper = helper, .lifeline = lifeline, .slirp = slirp, .slirp_exit = slirp_exit, .join = join };
}

/// The helper started with `argv`, its user namespace made and mapped: the job's root as the
/// runner's user, 1 onwards as its subordinate ids. Its stdin is still the runner's to write.
fn mapped(arena: Allocator, io: std.Io, argv: []const []const u8, tools: Tools, why: *[]const u8) !std.process.Child {
    var empty: std.process.Environ.Map = .init(arena);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &empty,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |e| {
        if (e == error.Canceled) return e;
        why.* = try std.fmt.allocPrint(arena, "starting the job's namespaces' helper {s}: {t}", .{ argv[0], e });
        return error.RootlessNetworkFailed;
    };
    // A failure closes its stdin, so it ends, and waits for it (`helperWhy` has, when it says why).
    var waited = false;
    errdefer {
        if (child.stdin) |f| f.close(io);
        child.stdin = null;
        if (!waited) _ = child.wait(io) catch |e| std.log.debug("native: the job's namespaces' helper: {t}", .{e});
    }
    if (!try lineIs(io, &child, "map")) {
        waited = true;
        why.* = try helperWhy(arena, io, &child, "the job's namespaces' helper ended before its user namespace was made");
        return error.RootlessNetworkFailed;
    }
    const pid = try std.fmt.allocPrint(arena, "{d}", .{child.id orelse return error.RootlessNetworkFailed});
    const maps = [_]struct { tool: []const u8, own: u32, first: u32 }{
        .{ .tool = tools.newuidmap, .own = tools.uid, .first = tools.subuid },
        .{ .tool = tools.newgidmap, .own = tools.gid, .first = tools.subgid },
    };
    for (maps) |m| {
        const own = try std.fmt.allocPrint(arena, "{d}", .{m.own});
        const first = try std.fmt.allocPrint(arena, "{d}", .{m.first});
        const count = std.fmt.comptimePrint("{d}", .{ids_mapped});
        const ran = std.process.run(arena, io, .{
            .argv = &.{ m.tool, pid, "0", own, "1", "1", first, count },
            .environ_map = &empty,
        }) catch |e| {
            if (e == error.Canceled) return e;
            why.* = try std.fmt.allocPrint(arena, "running {s}: {t}", .{ m.tool, e });
            return error.RootlessNetworkFailed;
        };
        if (ran.term != .exited or ran.term.exited != 0) {
            const said = std.mem.trim(u8, ran.stderr, " \n");
            why.* = try std.fmt.allocPrint(arena, "{s} {s} 0 {s} 1 1 {s} {s}: {s}", .{
                m.tool, pid, own, first, count, if (said.len > 0) said else "it failed",
            });
            return error.RootlessNetworkFailed;
        }
    }
    child.stdin.?.writeStreamingAll(io, "go\n") catch {
        child.stdin.?.close(io);
        child.stdin = null;
        waited = true;
        why.* = try helperWhy(arena, io, &child, "the job's namespaces' helper ended before it was mapped");
        return error.RootlessNetworkFailed;
    };
    return child;
}

/// Whether the child's next line on stdout is `want`; false at its end.
fn lineIs(io: std.Io, child: *std.process.Child, want: []const u8) !bool {
    var buf: [64]u8 = undefined;
    return std.mem.eql(u8, try lineOf(io, child, &buf) orelse return false, want);
}

/// The child's next line on stdout, in `buf`; null at its end, or when it does not fit.
fn lineOf(io: std.Io, child: *std.process.Child, buf: []u8) !?[]const u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const got = child.stdout.?.readStreaming(io, &.{buf[n .. n + 1]}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => 0,
        };
        if (got == 0) return null;
        if (buf[n] == '\n') return buf[0..n];
        n += got;
    }
    return null;
}

/// What the child said on stderr before it ended (it is waited for), or `fallback`.
/// Whether slirp4netns said it is ready on its stdout: a line that starts "1" after its warnings'
/// lines, before it ended.
fn slirpReady(io: std.Io, slirp: *std.process.Child) bool {
    var said: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < said.len) {
        const got = slirp.stdout.?.readStreaming(io, &.{said[n..]}) catch return false;
        if (got == 0) return false;
        n += got;
        if (readyIn(said[0..n])) return true;
    }
    return false;
}

fn readyIn(said: []const u8) bool {
    const line = if (std.mem.lastIndexOfScalar(u8, said, '\n')) |i| said[i + 1 ..] else said;
    return std.mem.startsWith(u8, line, "1");
}

fn helperWhy(arena: Allocator, io: std.Io, child: *std.process.Child, fallback: []const u8) ![]const u8 {
    var err: std.ArrayList(u8) = .empty;
    var buf: [1024]u8 = undefined;
    while (err.items.len < 8192) {
        const got = child.stderr.?.readStreaming(io, &.{&buf}) catch break;
        if (got == 0) break;
        try err.appendSlice(arena, buf[0..got]);
    }
    _ = child.wait(io) catch |e| std.log.debug("native: {s}: {t}", .{ fallback, e });
    const said = std.mem.trim(u8, err.items, " \n");
    if (said.len == 0) return fallback;
    // slirp4netns says a lot before it fails: its last lines are why.
    var keep = said;
    var lines: usize = 0;
    var i = said.len;
    while (i > 0) : (i -= 1) if (said[i - 1] == '\n') {
        lines += 1;
        if (lines == 4) {
            keep = said[i..];
            break;
        }
    };
    // One line in the job's log: its lines joined.
    const one = try arena.dupe(u8, keep);
    std.mem.replaceScalar(u8, one, '\n', ';');
    return one;
}

fn inode(arena: Allocator, path: []const u8) !u64 {
    const p = try arena.dupeSentinel(u8, path, 0);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, p, 0, .{ .INO = true }, &st)) != .SUCCESS)
        return error.RootlessNetworkFailed;
    return st.ino;
}

/// slirp4netns into the job's cgroup `dir`: best-effort, said when it fails.
fn moveTo(arena: Allocator, io: std.Io, dir: []const u8, owner: []const u8, pid: ?std.process.Child.Id) void {
    const p = pid orelse return;
    const procs = std.fmt.allocPrint(arena, "{s}/cgroup.procs", .{dir}) catch return;
    const text = std.fmt.allocPrint(arena, "{d}", .{p}) catch return;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = procs, .data = text }) catch |e|
        logfmt.warn("slirp4netns_not_moved", "job={f} cgroup={f} err={t}", .{ logfmt.q(owner), logfmt.q(dir), e });
}

/// The services' directories of a job a dead runner left in `dir`, removed through a helper that
/// is the job's root, as the job's own helper removes them when it ends (`Backend.sweep`): null,
/// else why not.
pub fn removeServices(arena: Allocator, io: std.Io, self_exe: []const u8, tools: Tools, dir: []const u8) !?[]const u8 {
    var why: []const u8 = "";
    var child = mapped(arena, io, &.{ self_exe, command, "remove", dir }, tools, &why) catch |e| {
        if (e == error.Canceled) return e;
        return if (why.len > 0) why else @errorName(e);
    };
    if (child.stdin) |f| f.close(io);
    child.stdin = null;
    const said = try helperWhy(arena, io, &child, "");
    return if (said.len > 0) said else null;
}

/// The most host addresses the rules drop by name (`hostAddresses`); past them, the private ranges
/// still hold every address but a public one.
const max_own = 32;

/// The helper's entry (`command`): exits 0 at its lifeline's end, or 1 with why on stderr. Its
/// first act is the user namespace, before anything could start a thread.
pub fn main(arena: Allocator, io: std.Io, args: []const []const u8) u8 {
    if (args.len < 2) return fail("a mode and a job directory", .INVAL);
    const remove = std.mem.eql(u8, args[0], "remove");
    if (!remove and !std.mem.eql(u8, args[0], "net")) return fail("a mode", .INVAL);
    const dir = args[1];
    var dns_buf: [net.max_nameservers][4]u8 = undefined;
    var dns: std.ArrayList([4]u8) = .initBuffer(&dns_buf);
    var allow_buf: [net.max_egress_allow]net.Prefix = undefined;
    var allow: std.ArrayList(net.Prefix) = .initBuffer(&allow_buf);
    for (args[2..]) |arg| {
        if (std.mem.cutPrefix(u8, arg, "dns=")) |text| {
            const a = net.parseIp4(text) orelse return fail("a nameserver", .INVAL);
            dns.appendBounded(a) catch return fail("the nameservers", .INVAL);
        } else if (std.mem.cutPrefix(u8, arg, "allow=")) |text| {
            const p = net.Prefix.parse(text) catch return fail("an allowed prefix", .INVAL);
            allow.appendBounded(p) catch return fail("the allowed prefixes", .INVAL);
        } else return fail("an argument", .INVAL);
    }
    // The host's own addresses, while this is still in the host's network.
    var own_buf: [max_own][4]u8 = undefined;
    const own: []const [4]u8 = if (remove) &.{} else (hostAddresses(&own_buf) orelse return fail("read the host's addresses", .IO));

    // 1. The user namespace, mapped by the runner (`mapped`): told "go" once it is, nothing if
    // it gave up.
    const unshared = linux.unshare(linux.CLONE.NEWUSER);
    if (linux.errno(unshared) != .SUCCESS) return fail("unshare(user)", linux.errno(unshared));
    say("map\n");
    if (!readLine("go")) return 1;
    // Mapped, the runner's user is the namespace's root, with every capability in it.
    if (linux.getuid() != 0) return fail("find itself mapped as the job's root", .PERM);
    if (remove) {
        removeServiceDirs(arena, io, dir);
        return 0;
    }

    // 2. The network the job's namespace owns: `lo`, ports below 1024 and ping for the steps,
    // whose own namespace does not own this one (as `net.upMain` sets them for a root runner's
    // job), and the rules.
    const net_unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(net_unshared) != .SUCCESS) return fail("unshare(net)", linux.errno(net_unshared));
    var sock = net.Socket.open() catch return fail("open rtnetlink in the job's namespace", .ACCES);
    sock.upLoopback() catch return fail("bring lo up", .INVAL);
    sock.close();
    // Ping's groups are the namespace's own, 0 and the subordinate ones: the kernel refuses a
    // range with a group the namespace does not map.
    const sysctls = [_][2][]const u8{
        .{ "/proc/sys/net/ipv4/ip_unprivileged_port_start", "0" },
        .{ "/proc/sys/net/ipv4/ping_group_range", std.fmt.comptimePrint("0 {d}", .{ids_mapped}) },
    };
    for (sysctls) |kv| if (!net.writeSysctl(arena, kv[0], kv[1])) {
        const what = std.fmt.allocPrint(arena, "set {s} to {s}", .{ kv[0], kv[1] }) catch "set a sysctl";
        return fail(what, .ACCES);
    };
    if (nft.jobEgress(dns.items, allow.items, own)) |why| {
        const what = std.fmt.allocPrint(arena, "make the job's egress rules: {s}", .{why}) catch "make the job's egress rules";
        return fail(what, .INVAL);
    }
    say("ready\n");

    // 3. Until the lifeline closes: the job is over, or its runner gone.
    var b: [64]u8 = undefined;
    while (true) {
        const n = linux.read(0, &b, b.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) break;
    }
    if (nft.blockedHere()) |dropped| {
        say(std.fmt.bufPrint(&b, "blocked {d} {d}\n", .{ dropped.net, dropped.host }) catch "");
    }
    removeServiceDirs(arena, io, dir);
    return 0;
}

/// Every service's directory in the job's (`V<n>`, `Backend.serviceDirs`), removed as the job's
/// root, whose capabilities cover every id its namespace maps. Nothing else of the job's: the
/// runner removes that as its own user (`Backend.removeJobDir`).
fn removeServiceDirs(arena: Allocator, io: std.Io, dir: []const u8) void {
    var d = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (!isServiceDir(e.name)) continue;
        names.append(arena, arena.dupe(u8, e.name) catch return) catch return;
    }
    for (names.items) |n| d.deleteTree(io, n) catch |e| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "native rootless net: cannot remove {s}/{s}: {t}\n", .{ dir, n, e }) catch
            "native rootless net: cannot remove a service's directory\n";
        _ = linux.write(2, msg.ptr, msg.len);
    };
}

/// `V` and a number: a service's directory (`Backend.serviceDirs`).
pub fn isServiceDir(name: []const u8) bool {
    if (name.len < 2 or name[0] != 'V') return false;
    for (name[1..]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

test "a service's directory is V and a number, nothing else of the job's" {
    try std.testing.expect(isServiceDir("V0"));
    try std.testing.expect(isServiceDir("V12"));
    for ([_][]const u8{ "V", "W", "Vx", "V1/", "M", "L3", "netns", "" }) |n| try std.testing.expect(!isServiceDir(n));
}

/// The runner's line on stdin, `want` and a newline; false at its end or for any other.
fn readLine(want: []const u8) bool {
    var buf: [16]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(0, buf[n..].ptr, 1);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS or got == 0) return false;
        if (buf[n] == '\n') return std.mem.eql(u8, buf[0..n], want);
        n += 1;
    }
    return false;
}

fn say(line: []const u8) void {
    _ = linux.write(1, line.ptr, line.len);
}

fn fail(what: []const u8, e: linux.E) u8 {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "native rootless net: {s} failed ({t})\n", .{ what, e }) catch
        "native rootless net: failed\n";
    _ = linux.write(2, msg.ptr, msg.len);
    return 1;
}

/// The host's own IPv4 addresses, of every interface but the loopback (an rtnetlink dump,
/// `RTM_GETADDR`): what slirp4netns would reach as the host's own services, which the job's rules
/// drop. Null when rtnetlink does not answer; past `out`'s room, the rest are left out.
pub fn hostAddresses(out: *[max_own][4]u8) ?[]const [4]u8 {
    const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, linux.NETLINK.ROUTE);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    defer _ = linux.close(fd);
    const endian = builtin.cpu.arch.endian();
    // A header (16 bytes) and an `ifaddrmsg` (8) asking for every IPv4 address.
    var req: [24]u8 = @splat(0);
    std.mem.writeInt(u32, req[0..4], req.len, endian);
    std.mem.writeInt(u16, req[4..6], rtm_getaddr, endian);
    std.mem.writeInt(u16, req[6..8], linux.NLM_F_REQUEST | linux.NLM_F_DUMP, endian);
    std.mem.writeInt(u32, req[8..12], 1, endian);
    req[16] = linux.AF.INET;
    if (linux.errno(linux.sendto(fd, &req, req.len, 0, null, 0)) != .SUCCESS) return null;
    var n_out: usize = 0;
    var buf: [16 * 1024]u8 align(4) = undefined;
    while (true) {
        const got = linux.recvfrom(fd, &buf, buf.len, 0, null, null);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS or got == 0) return null;
        var off: usize = 0;
        while (off + 16 <= got) {
            const len = std.mem.readInt(u32, buf[off..][0..4], endian);
            const kind = std.mem.readInt(u16, buf[off + 4 ..][0..2], endian);
            if (len < 16 or off + len > got) return null;
            switch (kind) {
                nlmsg_done => return out[0..n_out],
                nlmsg_error => return null,
                rtm_newaddr => if (addressOf(buf[off + 16 .. off + len])) |a| {
                    if (a[0] != 127 and n_out < out.len) {
                        out[n_out] = a;
                        n_out += 1;
                    }
                },
                else => {},
            }
            off += std.mem.alignForward(usize, len, 4);
        }
    }
}

const rtm_newaddr = 20;
const rtm_getaddr = 22;
const nlmsg_error = 2;
const nlmsg_done = 3;

/// The IPv4 address of an `RTM_NEWADDR` message's body: its `IFA_LOCAL`, else its `IFA_ADDRESS`.
fn addressOf(body: []const u8) ?[4]u8 {
    if (body.len < 8 or body[0] != linux.AF.INET) return null;
    const endian = builtin.cpu.arch.endian();
    var found: ?[4]u8 = null;
    var off: usize = 8;
    while (off + 4 <= body.len) {
        const len = std.mem.readInt(u16, body[off..][0..2], endian);
        const kind = std.mem.readInt(u16, body[off + 2 ..][0..2], endian);
        if (len < 4 or off + len > body.len) break;
        if (len == 8 and (kind == ifa_local or (kind == ifa_address and found == null)))
            found = body[off + 4 ..][0..4].*;
        if (kind == ifa_local and len == 8) return found;
        off += std.mem.alignForward(usize, len, 4);
    }
    return found;
}

const ifa_address = 1;
const ifa_local = 2;

test "an address message's IPv4 address: IFA_LOCAL over IFA_ADDRESS, none for IPv6" {
    const endian = builtin.cpu.arch.endian();
    var msg: [24]u8 = @splat(0);
    msg[0] = linux.AF.INET;
    std.mem.writeInt(u16, msg[8..10], 8, endian);
    std.mem.writeInt(u16, msg[10..12], ifa_address, endian);
    msg[12..16].* = .{ 10, 9, 8, 7 };
    std.mem.writeInt(u16, msg[16..18], 8, endian);
    std.mem.writeInt(u16, msg[18..20], ifa_local, endian);
    msg[20..24].* = .{ 192, 168, 1, 5 };
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 5 }, addressOf(&msg).?);
    try std.testing.expectEqual([4]u8{ 10, 9, 8, 7 }, addressOf(msg[0..16]).?);
    msg[0] = linux.AF.INET6;
    try std.testing.expect(addressOf(&msg) == null);
}

test "the host's own addresses: none of the loopback's" {
    var buf: [max_own][4]u8 = undefined;
    const own = hostAddresses(&buf) orelse return error.SkipZigTest;
    for (own) |a| try std.testing.expect(a[0] != 127);
}
