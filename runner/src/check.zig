//! `zig-runner --check` (#798): whether this machine can run native jobs, found before it has a
//! token and changing nothing on the host. The runner's own start-up probe cannot be asked
//! (`Backend.usable`): it turns on IPv4 forwarding, makes the jobs' nftables rules, makes and owns
//! the store, makes the jobs' cgroup parent, takes a slot and may pull an image. So each of its
//! findings is read here without its action (`net.forwardFindings`, `nft.read`, `cgroup.inspect`,
//! `Store.inspect`), and one sandbox runs `true` in a throwaway store with no network of its own
//! (`Backend.Config.network`), over the host's /usr, so it needs no network either. `--check=pull`
//! also pulls the default image into that store and runs `true` in it.
//!
//! One line per check on stdout, `ok`, `warn`, `fail` or `skip`, its name, and what it found; every
//! check runs, whatever came before. A `fail` is something that would make a job fail or harm the
//! host (a store over its disk, a host that routes for its neighbours). A finding that is unsafe
//! (`Config.Unsafe`: the host or the jobs less protected or less bounded than the safe default)
//! fails too, unless the operator accepts it by name with `--accept-unsafe=NAME`: then it is a
//! `warn`, its text still said (`judge`). Then `check: ready` (exit 0), `check: ready, N unsafe
//! accepted` (exit 0), or `check: not ready, N failures` (exit `Exit.native`). The runner's own
//! start is unchanged: only the check is this strict.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Config = @import("config.zig").Config;
const Unsafe = Config.Unsafe;
const Exit = @import("loop.zig").Exit;
const env_file = @import("env_file.zig");
const Backend = @import("native/Backend.zig");
const Store = @import("native/Store.zig");
const cgroup = @import("native/cgroup.zig");
const devices = @import("native/devices.zig");
const evict = @import("native/evict.zig");
const net = @import("native/net.zig");
const nft = @import("native/nft.zig");
const rootless_net = @import("native/rootless_net.zig");
const job_steps = @import("steps.zig");
const memory_stall = @import("native/memory_stall.zig");

/// The default image by its name, without its digest.
const default_image_name = job_steps.ubuntu.default.name();

pub const Verdict = enum { ok, warn, fail, skip };

/// What one check found.
pub const Line = struct {
    verdict: Verdict,
    name: []const u8,
    detail: []const u8,
    /// The finding is unsafe: its verdict is `judge`'s, from whether it was accepted.
    unsafe: ?Unsafe = null,
};

/// An unsafe finding fails, saying the flag that accepts it; accepted, it is a warning, its text
/// still said. Any other line is as found.
pub fn judge(arena: Allocator, l: Line, accepted: std.EnumSet(Unsafe)) !Line {
    const u = l.unsafe orelse return l;
    var out = l;
    if (accepted.contains(u)) {
        out.verdict = .warn;
        out.detail = try std.fmt.allocPrint(arena, "{s}; accepted with --accept-unsafe={t}", .{ l.detail, u });
    } else {
        out.verdict = .fail;
        out.detail = try std.fmt.allocPrint(arena, "{s} (--accept-unsafe={t} accepts it)", .{ l.detail, u });
    }
    return out;
}

/// The machine checked, its lines written to `out` as they are found, then the summary. The exit
/// code (`summarize`). `env_file` is the file the settings were read from too, if any.
pub fn run(
    arena: Allocator,
    io: std.Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
    out: *std.Io.Writer,
) !u8 {
    const s = summarize(try inspect(arena, io, gpa, environ, cfg, out));
    try s.write(out);
    return s.code;
}

/// `run` without the summary: what each check found, for `setup_cmd.zig` too.
pub fn inspect(
    arena: Allocator,
    io: std.Io,
    gpa: Allocator,
    environ: *const std.process.Environ.Map,
    cfg: *const Config,
    out: *std.Io.Writer,
) ![]const Line {
    var lines: std.ArrayList(Line) = .empty;
    const w: Writer = .{ .out = out, .lines = &lines, .arena = arena, .accepted = cfg.accept_unsafe };
    const native = try Backend.settingsFor(arena, io, environ, cfg, true);
    const root = linux.geteuid() == 0;

    try w.add(.ok, "settings", try settingsLine(arena, cfg));
    try w.line(try credentialsLine(arena, io, cfg.env_file, environ.get("GH_APP_PRIVATE_KEY_FILE") orelse ""));
    try w.add(kernelVerdict(kernelRelease()), "kernel", try kernelLine(arena, kernelRelease()));
    try w.line(try userLine(arena, native, root));
    if (root) {
        try w.line(try idsLine(arena, io, native.subid_base));
        try w.line(try subnetLine(arena, io, native.subnet));
        try w.line(try routeLine(arena, io));
        try forwardLines(arena, io, w);
    } else for ([_][]const u8{ "job-ids", "subnet", "route", "forwarding", "forward-policy", "iptables-legacy", "nftables" }) |n|
        try w.add(.skip, n, "a root runner's only: a rootless runner's steps share the host's network and the runner's own ids");
    try w.line(try cgroupLine(arena, io, native.cgroup, root));
    try w.line(try memoryStallLine(arena, cfg.native_memory_stall_secs, cfg.native_memory_stall_pct));
    const store = try Store.inspect(arena, io, native.store, .{ .check_parents = native.check_store_parents });
    try w.line(try storeLine(arena, native.store, store));
    try w.line(try diskLine(arena, native, store));
    const sandbox = try sandboxLine(arena, io, gpa, native, tmpBase(environ), false);
    try w.line(sandbox);
    try w.line(try apparmorLine(arena, io, root, sandbox.verdict, native.self_exe));
    try w.line(try servicesLine(arena, native, root));
    if (cfg.hooks.any()) try w.line(try hooksLine(arena, io, cfg.hooks));
    if (cfg.native_devices.len > 0) try w.line(try devicesLine(arena, io, cfg.native_devices, linux.geteuid()));
    if (cfg.check_pull) try w.line(try sandboxLine(arena, io, gpa, native, tmpBase(environ), true));
    // Pulled now, the default image needs no line of its own.
    if (!cfg.check_pull or native.rootfs.len > 0) try w.line(try rootfsLine(arena, io, cfg, native.rootfs));
    return lines.items;
}

/// The operator's job hooks: the scripts can be read, as the runner's start wants them.
fn hooksLine(arena: Allocator, io: std.Io, paths: job_steps.hooks.Paths) !Line {
    var said: std.ArrayList(u8) = .empty;
    var verdict: Verdict = .ok;
    for (std.enums.values(job_steps.hooks.Which)) |which| {
        const path = paths.of(which);
        if (path.len == 0) continue;
        const why = try job_steps.hooks.refusal(arena, io, path);
        if (why != null) verdict = .fail;
        try said.print(arena, "{s}{s}={s}: {s}", .{
            if (said.items.len > 0) "; " else "", which.setting(), path, why orelse "readable, run in each job's sandbox",
        });
    }
    return .{ .verdict = verdict, .name = "job-hooks", .detail = said.items };
}

/// The lines as they are found: written at once (a sandbox or a pull takes a while), and kept
/// for the summary.
const Writer = struct {
    out: *std.Io.Writer,
    lines: *std.ArrayList(Line),
    arena: Allocator,
    accepted: std.EnumSet(Unsafe),

    fn add(w: Writer, verdict: Verdict, name: []const u8, detail: []const u8) !void {
        try w.line(.{ .verdict = verdict, .name = name, .detail = detail });
    }

    fn line(w: Writer, found: Line) !void {
        const l = try judge(w.arena, found, w.accepted);
        try w.lines.append(w.arena, l);
        try w.out.print("{s:<4} {s:<15} {s}\n", .{ @tagName(l.verdict), l.name, l.detail });
        try w.out.flush();
    }
};

/// The verdict and exit code of a check's lines.
pub const Summary = struct {
    failures: usize,
    /// Unsafe findings the operator accepted (`judge`). A `warn` that is no unsafe finding is not one.
    accepted: usize,
    code: u8,

    pub fn write(s: Summary, out: *std.Io.Writer) !void {
        if (s.failures > 0) {
            try out.print("check: not ready, {d} failure{s}\n", .{ s.failures, plural(s.failures) });
        } else if (s.accepted > 0) {
            try out.print("check: ready, {d} unsafe accepted\n", .{s.accepted});
        } else try out.writeAll("check: ready\n");
        try out.flush();
    }
};

fn summarize(lines: []const Line) Summary {
    var s: Summary = .{ .failures = 0, .accepted = 0, .code = @backingInt(Exit.done) };
    for (lines) |l| switch (l.verdict) {
        .fail => s.failures += 1,
        .warn => if (l.unsafe != null) {
            s.accepted += 1;
        },
        .ok, .skip => {},
    };
    if (s.failures > 0) s.code = @backingInt(Exit.native);
    return s;
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

// --- the checks, in the order they are written ---

fn settingsLine(arena: Allocator, cfg: *const Config) ![]const u8 {
    const from = if (cfg.env_file) |f| try std.fmt.allocPrint(arena, " and {s}", .{f}) else "";
    return std.fmt.allocPrint(arena, "the runner's settings from the environment{s} load " ++
        "({s}); no token is needed or used", .{ from, @tagName(cfg.platform) });
}

/// Whether the files that hold the runner's credentials are their owner's alone: a warning, since
/// the runner works either way.
fn credentialsLine(arena: Allocator, io: std.Io, settings_file: ?[]const u8, app_key: []const u8) !Line {
    const name = "credentials";
    var said: std.ArrayList(u8) = .empty;
    var files: usize = 0;
    for ([_][]const u8{ settings_file orelse "", app_key }) |path| if (path.len > 0) {
        files += 1;
        const mode = env_file.readableByOthers(io, path) orelse continue;
        try said.print(arena, "{s}{s} (mode {o:0>4})", .{ if (said.items.len > 0) ", " else "", path, mode });
    };
    if (said.items.len > 0) return .{ .verdict = .warn, .name = name, .detail = try std.fmt.allocPrint(
        arena,
        "other users can read {s}, which holds a credential: chmod 600 it",
        .{said.items},
    ) };
    return if (files == 0) .{ .verdict = .skip, .name = name, .detail = "no --env-file or GH_APP_PRIVATE_KEY_FILE given" } else //
    .{ .verdict = .ok, .name = name, .detail = "no other user can read the files that hold the runner's credentials" };
}

test "a job hook the runner cannot use fails the check, naming its setting" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const t = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hook.sh", .data = "" });
    const path = try tmp.dir.realPathFileAlloc(io, "hook.sh", arena);
    try t.expectEqual(Verdict.ok, (try hooksLine(arena, io, .{ .started = path })).verdict);
    const bad = try hooksLine(arena, io, .{ .started = path, .completed = "relative.sh" });
    try t.expectEqual(Verdict.fail, bad.verdict);
    try t.expect(std.mem.indexOf(u8, bad.detail, "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=relative.sh: not an absolute path") != null);
}

test "a credential file others can read is a warning that leaves the check ready" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const t = std.testing;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "" });
    try tmp.dir.setFilePermissions(io, "env", .fromMode(0o644), .{});
    const path = try tmp.dir.realPathFileAlloc(io, "env", arena);
    const open = try credentialsLine(arena, io, path, "");
    try t.expectEqual(Verdict.warn, open.verdict);
    try t.expect(std.mem.indexOf(u8, open.detail, "(mode 0644)") != null);
    const s = summarize(&.{open});
    try t.expectEqual(@as(u8, 0), s.code);
    try t.expectEqual(@as(usize, 0), s.accepted);
    try t.expectEqual(Verdict.warn, (try credentialsLine(arena, io, null, path)).verdict);
    try tmp.dir.setFilePermissions(io, "env", .fromMode(0o600), .{});
    try t.expectEqual(Verdict.ok, (try credentialsLine(arena, io, path, path)).verdict);
    try t.expectEqual(Verdict.skip, (try credentialsLine(arena, io, null, "")).verdict);
}

fn kernelRelease() []const u8 {
    const uts = struct {
        var buf: linux.utsname = undefined;
    };
    if (linux.errno(linux.uname(&uts.buf)) != .SUCCESS) return "";
    return std.mem.sliceTo(&uts.buf.release, 0);
}

/// Native steps need idmapped mounts of overlay's layers (Linux 5.19).
fn kernelVerdict(release: []const u8) Verdict {
    var parts = std.mem.splitScalar(u8, release, '.');
    const major = std.fmt.parseInt(u32, parts.next() orelse "", 10) catch return .fail;
    const minor_text = parts.next() orelse "0";
    const end = for (minor_text, 0..) |c, i| {
        if (!std.ascii.isDigit(c)) break i;
    } else minor_text.len;
    const minor = std.fmt.parseInt(u32, minor_text[0..end], 10) catch return .fail;
    return if (major > 5 or (major == 5 and minor >= 19)) .ok else .fail;
}

fn kernelLine(arena: Allocator, release: []const u8) ![]const u8 {
    if (kernelVerdict(release) == .ok) return std.fmt.allocPrint(arena, "Linux {s} (5.19 or later)", .{release});
    return std.fmt.allocPrint(arena, "Linux {s}: native steps need 5.19 or later (idmapped " ++
        "mounts of overlay's layers)", .{if (release.len > 0) release else "of a version not read"});
}

fn userLine(arena: Allocator, native: Backend.Config, root: bool) !Line {
    const name = "user";
    if (root) return .{ .verdict = .ok, .name = name, .detail = "root: each job gets ids, a network and a cgroup of its own" };
    // Refused, every job fails. Accepted by the setting, the steps are less isolated than a root
    // runner's: the setting says what the runner does, the flag that the operator knows it.
    if (Backend.rootlessRefusal(native, linux.geteuid())) |why| return .{ .verdict = .fail, .name = name, .detail = why };
    return .{ .verdict = .fail, .name = name, .unsafe = .rootless, .detail = try std.fmt.allocPrint(arena, "rootless " ++
        "(uid {d}, RUNNER_NATIVE_ROOTLESS=1): only root is mapped in a step, so apt's _apt, chown to " ++
        "other users and tar with owners fail, and steps share the host's network unless the job has " ++
        "services", .{linux.geteuid()}) };
}

fn idsLine(arena: Allocator, io: std.Io, base: u32) !Line {
    if (try Backend.idsClash(arena, io, base, Backend.host_id_files)) |why|
        return .{ .verdict = .fail, .name = "job-ids", .detail = why };
    const end = @as(u64, base) + Backend.ids_reserved - 1;
    return .{ .verdict = .ok, .name = "job-ids", .detail = try std.fmt.allocPrint(arena, "{d}-{d} " ++
        "(RUNNER_NATIVE_SUBID_BASE) are no user's, group's or subordinate range's", .{ base, end }) };
}

/// `RUNNER_NATIVE_DEVICES`, as the runner's start reads it.
fn devicesLine(arena: Allocator, io: std.Io, raw: []const u8, uid: u32) !Line {
    var found: devices.Allowed = .{};
    if (try devices.refusedAtStart(arena, io, raw, uid, &found)) |r| return .{
        .verdict = .fail,
        .name = "devices",
        .detail = try std.fmt.allocPrint(arena, "{s}: `{s}` {s}", .{ devices.setting, r.entry, r.why }),
    };
    return .{ .verdict = .ok, .name = "devices", .detail = try std.fmt.allocPrint(arena, "jobs the runner " ++
        "vouches for may have {s}{s} ({s})", .{
        try (try devices.everything(arena, found)).names(arena),
        if (found.nvidia) |n| try std.fmt.allocPrint(arena, ", driver {s}", .{n.version}) else "",
        devices.setting,
    }) };
}

test "check: the devices jobs may have, or why the runner would not start with them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const io = std.testing.io;
    const bad = try devicesLine(a.allocator(), io, "tpu", 0);
    try std.testing.expectEqual(Verdict.fail, bad.verdict);
    try std.testing.expect(std.mem.indexOf(u8, bad.detail, "RUNNER_NATIVE_DEVICES: `tpu`") != null);
    try std.testing.expectEqual(Verdict.fail, (try devicesLine(a.allocator(), io, "kvm", 1000)).verdict);
}

fn subnetLine(arena: Allocator, io: std.Io, subnet: net.Subnet) !Line {
    if (try net.subnetClash(arena, io, subnet)) |why| return .{ .verdict = .fail, .name = "subnet", .detail = why };
    return .{ .verdict = .ok, .name = "subnet", .detail = try std.fmt.allocPrint(arena, "{f} " ++
        "(RUNNER_NATIVE_SUBNET) is no network of the host's", .{subnet}) };
}

fn routeLine(arena: Allocator, io: std.Io) !Line {
    const ups = try net.uplinks(arena, io);
    if (ups.len == 0) return .{ .verdict = .fail, .name = "route", .detail = net.no_uplink_why };
    return .{ .verdict = .ok, .name = "route", .detail = try std.fmt.allocPrint(arena, "the jobs' " ++
        "traffic leaves by {s}", .{try std.mem.join(arena, ", ", ups)}) };
}

/// IPv4 forwarding, the FORWARD policy, iptables-legacy's tables and nftables, read: what
/// `net.natRules` finds before it acts.
fn forwardLines(arena: Allocator, io: std.Io, w: Writer) !void {
    const fwd = net.readProc(arena, io, net.ip_forward_path) orelse "";
    const legacy = net.readProc(arena, io, net.ip_tables_names_path) orelse "";
    const reading = nft.read();
    const found = net.forwardFindings(fwd, reading.policy, legacy);
    try w.add(.ok, "forwarding", if (found.forwarding_off)
        "IPv4 forwarding is off: the runner turns it on, host-wide, when it starts, and it stays on"
    else
        "IPv4 forwarding is on");
    // With forwarding on, as the runner leaves it, an accepting FORWARD routes the host's
    // neighbours' traffic: the host is harmed, so it fails here though the runner only warns.
    if (reading.why != null) {
        try w.add(.skip, "forward-policy", "not read: nftables did not answer (below)");
    } else if (found.policy_accepts) {
        try w.line(.{ .verdict = .fail, .name = "forward-policy", .unsafe = .@"forward-policy", .detail = net.policy_accepts_why ++
            ": `nft add table ip filter; nft add chain ip filter FORWARD '{ type filter hook forward " ++
            "priority 0; policy drop; }'`, or the firewall's own setting" });
    } else try w.add(.ok, "forward-policy", "the host's FORWARD policy is DROP");
    // A legacy filter table may or may not drop the jobs' traffic: its policy is not read here.
    try w.line(if (found.legacy_tables) .{ .verdict = .fail, .name = "iptables-legacy", .unsafe = .@"iptables-legacy", .detail = net.legacy_tables_why ++
        "; `iptables-legacy -S FORWARD` shows its policy" } else .{ .verdict = .ok, .name = "iptables-legacy", .detail = "no iptables-legacy filter table" });
    try w.add(if (reading.why != null) .fail else .ok, "nftables", reading.why orelse
        "nftables answers (the jobs' rules are made in it when the runner starts)");
}

fn cgroupLine(arena: Allocator, io: std.Io, cg: cgroup.Config, root: bool) !Line {
    const seen = try cgroup.inspect(arena, io, cg.parent);
    const name = "cgroups";
    switch (seen.found) {
        .none => |why| {
            // No cgroup v2 at all, or a root runner whose parent cannot be made, is the machine's
            // to fix. A choice of none, or a rootless runner with nothing delegated (the usual),
            // leaves the jobs unbounded: unsafe, accepted by name.
            const chosen = std.mem.eql(u8, cg.parent, "none") or !root;
            return .{
                .verdict = .fail,
                .unsafe = if (seen.no_v2 or !chosen) null else .cgroups,
                .name = name,
                .detail = try std.fmt.allocPrint(arena, "{s}: jobs run with no memory or process " ++
                    "limits, and jobs the runner does not vouch for are refused", .{why}),
            };
        },
        .dir => |dir| {
            const l = cgroup.Limits.of(io, cg, if (seen.made_later) null else dir);
            const where = try std.fmt.allocPrint(arena, "{s}{s}", .{ dir, if (seen.made_later) " (made at the first job)" else "" });
            if (l.memory_max == null or l.pids_max == null or l.memory_total == null or l.pids_total == null)
                return .{ .verdict = .fail, .unsafe = .cgroups, .name = name, .detail = try std.fmt.allocPrint(arena, "jobs' " ++
                    "cgroups under {s}, but a limit is set to 0 (RUNNER_NATIVE_MEMORY_MAX_MB, " ++
                    "_MEMORY_TOTAL_MB or _PIDS_MAX): jobs the runner does not vouch for are refused", .{where}) };
            return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "jobs' cgroups " ++
                "under {s}: each job {d} MiB and {d} processes, all jobs {d} MiB and {d} processes", .{
                where, l.memory_max.? >> 20, l.pids_max.?, l.memory_total.? >> 20, l.pids_total.?,
            }) };
        },
    }
}

/// When a native step stalled at its job's memory limit is stopped (`memory_stall.zig`): off, or
/// after a window and share that no healthy build reaches; shorter or lower is unsafe.
fn memoryStallLine(arena: Allocator, secs: u32, pct: u8) !Line {
    const name = "memory-stall";
    const settings = try std.fmt.allocPrint(arena, "RUNNER_NATIVE_MEMORY_STALL_SECS={d}, " ++
        "RUNNER_NATIVE_MEMORY_STALL_PCT={d}", .{ secs, pct });
    if (secs == 0) return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: " ++
        "a step stalled at its job's memory limit runs until its timeout", .{settings}) };
    if (memory_stall.unsafe(secs, pct)) return .{
        .verdict = .fail,
        .unsafe = .@"memory-stall",
        .name = name,
        .detail = try std.fmt.allocPrint(arena, "{s}: {s}", .{ settings, Config.memory_stall_unsafe_why }),
    };
    return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: a step is " ++
        "stopped once its job has spent {d}% of {d} s waiting for memory at its limit", .{ settings, pct, secs }) };
}

test "a memory stall setting that stops healthy builds is unsafe, off and the defaults are not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const t = std.testing;
    const default = try memoryStallLine(arena, memory_stall.default_secs, memory_stall.default_pct);
    try t.expectEqual(Verdict.ok, default.verdict);
    try t.expectEqual(@as(?Unsafe, null), default.unsafe);
    try t.expectEqual(Verdict.ok, (try memoryStallLine(arena, 0, 1)).verdict);
    for ([_]struct { secs: u32, pct: u8 }{ .{ .secs = 10, .pct = 50 }, .{ .secs = 120, .pct = 5 } }) |c| {
        const l = try memoryStallLine(arena, c.secs, c.pct);
        try t.expectEqual(@as(?Unsafe, .@"memory-stall"), l.unsafe);
        try t.expectEqual(Verdict.fail, (try judge(arena, l, .empty)).verdict);
        const accepted = try judge(arena, l, .initOne(.@"memory-stall"));
        try t.expectEqual(Verdict.warn, accepted.verdict);
        try t.expect(std.mem.indexOf(u8, accepted.detail, "builds that are only busy") != null);
    }
}

fn storeLine(arena: Allocator, path: []const u8, s: Store.Inspection) !Line {
    const name = "store";
    if (s.unsafe) |why| return .{ .verdict = .fail, .name = name, .detail = why };
    if (evict.space(arena, s.existing)) |sp| if (sp.fs_type == evict.overlayfs_magic)
        return .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "{s} is on " ++
            "overlayfs (a container's own filesystem?), which a job's overlay cannot use for its " ++
            "layers: set RUNNER_NATIVE_STORE to a directory on the host's disk, or a volume", .{path}) };
    if (s.missing) return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "{s} is " ++
        "made at the first job, the runner's own with mode 700 (under {s}, which is safe)", .{ path, s.existing }) };
    if (s.owner != null or s.mode != null) return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(
        arena,
        "{s} exists (uid {d}, mode {o}); the runner makes it its own with mode 700 when it starts",
        .{ path, s.owner orelse linux.geteuid(), s.mode orelse 0o700 },
    ) };
    return .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "{s} exists, " ++
        "the runner's own with mode 700", .{path}) };
}

fn diskLine(arena: Allocator, native: Backend.Config, store: Store.Inspection) !Line {
    const name = "disk";
    if (store.unsafe != null) return .{ .verdict = .skip, .name = name, .detail = "not read: the store's place is refused (above)" };
    const sp = evict.space(arena, store.existing) orelse return .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "the filesystem of {s} cannot be read", .{store.existing}) };
    const lim = native.store_limits;
    const caps = try std.fmt.allocPrint(arena, "RUNNER_NATIVE_STORE_MAX_MB={d}, _VOLUMES_MAX_MB={d}, " ++
        "_IMAGES_MAX_MB={d} and a floor of {d}% free (RUNNER_NATIVE_MIN_FREE_PCT)", .{
        native.store_max_bytes >> 20, lim.volumes_max_bytes >> 20, lim.images_max_bytes >> 20, lim.min_free_pct,
    });
    return switch (evict.capsFit(native.store_max_bytes, lim, sp, !store.missing)) {
        .fits => .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "{s} fit " ++
            "{s}'s filesystem ({d} MiB, {d} MiB free)", .{ caps, store.existing, sp.total >> 20, sp.available >> 20 }) },
        .over_total => |o| .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "{s} " ++
            "come to {d} MiB, more than {s}'s filesystem of {d} MiB: lower the caps by {d} MiB " ++
            "together, the largest first", .{ caps, o.need >> 20, store.existing, o.room >> 20, (o.need - o.room) >> 20 }) },
        .over_free => |o| .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: " ++
            "the caps come to {d} MiB, more than the {d} MiB free above the floor on {s}'s " ++
            "filesystem: lower them by {d} MiB together, or free the disk", .{ caps, o.need >> 20, o.room >> 20, store.existing, (o.need - o.room) >> 20 }) },
        .under_floor => |u| .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}'s " ++
            "filesystem has {d} MiB free, under the floor of {d} MiB (RUNNER_NATIVE_MIN_FREE_PCT={d}): " ++
            "every job's end would evict the store's entries to get back to it", .{ store.existing, u.free >> 20, u.floor >> 20, lim.min_free_pct }) },
        .unbounded => .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: a cap " ++
            "of 0 is none, and with no floor nothing keeps the store from filling the disk", .{caps}) },
        .floor_only => .{ .verdict = .fail, .unsafe = .@"disk-uncapped", .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: a cap " ++
            "of 0 is none, so only the floor bounds it; the other caps fit the filesystem", .{caps}) },
    };
}

/// Where the throwaway store goes: `$TMPDIR`, else /tmp.
fn tmpBase(environ: *const std.process.Environ.Map) []const u8 {
    const t = environ.get("TMPDIR") orelse "";
    return if (t.len > 0) t else "/tmp";
}

/// One sandbox running `true`, as a job's first step, in a store of its own made under `base`
/// and removed after, however it went: over the host's /usr, or (`pull`) in the default image
/// pulled into that store. On a root runner it takes no slot and has no network of its own
/// (`Backend.Config.network`), so it turns on no forwarding and makes no nftables rule.
fn sandboxLine(
    arena: Allocator,
    io: std.Io,
    gpa: Allocator,
    native: Backend.Config,
    base: []const u8,
    pull: bool,
) !Line {
    const name = if (pull) "image" else "sandbox";
    var raw: [6]u8 = undefined;
    io.random(&raw);
    const dir = try std.fmt.allocPrint(arena, "{s}/zig-runner-check-{x}", .{ base, raw });
    const cwd = std.Io.Dir.cwd();
    _ = cwd.createDirPathStatus(io, dir, .fromMode(0o700)) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "the check " ++
            "cannot make its throwaway store under {s} ({t}): set TMPDIR to a writable directory", .{ base, e }) };
    };
    defer Backend.removeTree(arena, io, dir);
    var d = try cwd.openDir(io, dir, .{});
    defer d.close(io);
    var c = try Backend.hostRootfs(arena, io, d, native.self_exe);
    c.self_exe_replaced = native.self_exe_replaced;
    c.subid_base = native.subid_base;
    c.subnet = native.subnet;
    c.idmapped_upper = native.idmapped_upper;
    c.network = false;
    // Everything the job's end hands to a thread is done before the store is removed.
    c.defer_sync = false;
    c.defer_collect = false;
    if (pull) {
        c.rootfs = "";
        c.binds = &.{};
        c.provisioned_image = false;
        c.image_tag_ttl_s = native.image_tag_ttl_s;
    }
    var init_why: []const u8 = "";
    const why = Backend.sandboxOnce(arena, io, gpa, c, &init_why) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "a job's " ++
            "directory could not be set up in the throwaway store {s} ({s}{s}{t})", .{
            dir, init_why, if (init_why.len > 0) ": " else "", e,
        }) };
    };
    if (why) |w| return .{ .verdict = .fail, .name = name, .detail = w };
    return .{ .verdict = .ok, .name = name, .detail = if (pull) try std.fmt.allocPrint(arena, "{s} " ++
        "pulled into a throwaway store, and a step ran in it", .{default_image_name}) else "a step's " ++
        "sandbox ran `true` over the host's /usr, in a throwaway store (no network: offline)" };
}

/// Ubuntu's restriction of unprivileged user namespaces, which a rootless runner's sandboxes
/// meet; the sandbox's line says whether they are made anyway (under `unshare`, or this runner's
/// AppArmor profile).
fn apparmorLine(arena: Allocator, io: std.Io, root: bool, sandbox: Verdict, exe: []const u8) !Line {
    const name = "apparmor";
    if (root) return .{ .verdict = .skip, .name = name, .detail = "a root runner makes its user namespaces unrestricted" };
    if (!Backend.restrictsUserns(io))
        return .{ .verdict = .ok, .name = name, .detail = "unprivileged user namespaces are not restricted" };
    if (sandbox == .ok) return .{ .verdict = .ok, .name = name, .detail = "Ubuntu restricts unprivileged " ++
        "user namespaces, and this runner's sandbox is made anyway" };
    return .{ .verdict = .fail, .name = name, .detail = try std.fmt.allocPrint(arena, "Ubuntu restricts " ++
        "unprivileged user namespaces (" ++ Backend.restrict_userns_path ++ " is 1), which may be what " ++
        "stopped the sandbox: install deploy/apparmor/usr.local.bin.zig-runner into " ++
        "/etc/apparmor.d/ (edited if the runner is not at its path, {s}) and load it with " ++
        "`apparmor_parser -r`, or run the runner as root", .{exe}) };
}

/// What a rootless runner's job with `services:` gets (`rootless_net.prerequisites`): a network
/// and ids of its own, or a refusal in "Set up job" naming what is missing. Not a failure: it
/// fails no other job, and a `warn` is an unsafe finding accepted (`judge`).
fn servicesLine(arena: Allocator, native: Backend.Config, root: bool) !Line {
    const name = "services";
    if (root) return .{ .verdict = .skip, .name = name, .detail = "a root runner's jobs have a network and ids of their own" };
    return switch (native.rootless_services) {
        .ready => |t| .{ .verdict = .ok, .name = name, .detail = try std.fmt.allocPrint(arena, "a job with " ++
            "services gets a network of its own ({s}) and the runner user's subordinate ids {d}-{d} " ++
            "(uid) and {d}-{d} (gid), mapped by {s}", .{
            t.slirp4netns,
            t.subuid,
            t.subuid + rootless_net.ids_mapped - 1,
            t.subgid,
            t.subgid + rootless_net.ids_mapped - 1,
            t.newuidmap,
        }) },
        .missing => |why| .{ .verdict = .skip, .name = name, .detail = try std.fmt.allocPrint(arena, "{s}: " ++
            "a job with services fails in \"Set up job\"; every other job runs", .{why}) },
    };
}

fn rootfsLine(arena: Allocator, io: std.Io, cfg: *const Config, rootfs: []const u8) !Line {
    const name = "rootfs";
    if (rootfs.len == 0) {
        var releases: job_steps.ubuntu.Offered.Buf = undefined;
        const images: @import("loop/job_image.zig").Warm = .of(cfg, &releases);
        return .{ .verdict = .skip, .name = name, .detail = try std.fmt.allocPrint(arena, "jobs start from {s}{s}, " ++
            "pulled at the first job: --check=pull tries it now", .{
            job_steps.imageName(images.image),
            if (images.too.len > 0) " or another release, as their label says" else "",
        }) };
    }
    std.Io.Dir.accessAbsolute(io, rootfs, .{}) catch
        return .{ .verdict = .fail, .name = name, .detail = "the native rootfs (RUNNER_NATIVE_ROOTFS) cannot be read" };
    return .{ .verdict = .ok, .name = name, .detail = "the native rootfs (RUNNER_NATIVE_ROOTFS) is there" };
}

test "an unsafe finding fails, naming its flag, unless accepted, when it is a warning still said" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const t = std.testing;
    const found: Line = .{ .verdict = .fail, .name = "forward-policy", .detail = "routes for its neighbours", .unsafe = .@"forward-policy" };
    const failed = try judge(arena, found, .empty);
    try t.expectEqual(Verdict.fail, failed.verdict);
    try t.expectEqualStrings("routes for its neighbours (--accept-unsafe=forward-policy accepts it)", failed.detail);
    // Another name accepted does not accept this one.
    try t.expectEqual(Verdict.fail, (try judge(arena, found, .initOne(.rootless))).verdict);
    const accepted = try judge(arena, found, .initOne(.@"forward-policy"));
    try t.expectEqual(Verdict.warn, accepted.verdict);
    try t.expectEqualStrings("routes for its neighbours; accepted with --accept-unsafe=forward-policy", accepted.detail);
    try t.expectEqual(@as(usize, 1), summarize(&.{accepted}).accepted);
    try t.expectEqual(@as(u8, 0), summarize(&.{accepted}).code);
    // A line that is not unsafe is as found, whatever is accepted: an accepted name with no
    // finding says nothing.
    const ok: Line = .{ .verdict = .ok, .name = "kernel", .detail = "Linux 7.0" };
    const kept = try judge(arena, ok, .full);
    try t.expectEqual(Verdict.ok, kept.verdict);
    try t.expectEqualStrings("Linux 7.0", kept.detail);
    const broken: Line = .{ .verdict = .fail, .name = "kernel", .detail = "Linux 4.19" };
    try t.expectEqual(Verdict.fail, (try judge(arena, broken, .full)).verdict);
}

test "a check's lines decide its summary and exit code" {
    const t = std.testing;
    const ok: Line = .{ .verdict = .ok, .name = "a", .detail = "" };
    const skip: Line = .{ .verdict = .skip, .name = "b", .detail = "" };
    const warn: Line = .{ .verdict = .warn, .name = "c", .detail = "", .unsafe = .rootless };
    const fail: Line = .{ .verdict = .fail, .name = "d", .detail = "" };
    var buf: [128]u8 = undefined;
    for ([_]struct { lines: []const Line, code: u8, says: []const u8 }{
        .{ .lines = &.{ ok, skip }, .code = 0, .says = "check: ready\n" },
        .{ .lines = &.{ ok, warn, warn }, .code = 0, .says = "check: ready, 2 unsafe accepted\n" },
        .{ .lines = &.{ ok, warn, fail }, .code = 4, .says = "check: not ready, 1 failure\n" },
        .{ .lines = &.{ fail, fail }, .code = 4, .says = "check: not ready, 2 failures\n" },
    }) |case| {
        const s = summarize(case.lines);
        try t.expectEqual(case.code, s.code);
        var w: std.Io.Writer = .fixed(&buf);
        try s.write(&w);
        try t.expectEqualStrings(case.says, w.buffered());
    }
    // A failure is the native backend's exit code, which systemd and the docs know.
    try t.expectEqual(@backingInt(Exit.native), summarize(&.{fail}).code);
}

test "the kernel's release is held to 5.19" {
    const t = std.testing;
    try t.expectEqual(Verdict.ok, kernelVerdict("5.19.0-1-generic"));
    try t.expectEqual(Verdict.ok, kernelVerdict("6.8.0-31-generic"));
    try t.expectEqual(Verdict.ok, kernelVerdict("7.0.0"));
    try t.expectEqual(Verdict.fail, kernelVerdict("5.15.0-105-generic"));
    try t.expectEqual(Verdict.fail, kernelVerdict("4.19"));
    try t.expectEqual(Verdict.fail, kernelVerdict(""));
}

test "native check: a sandbox runs a step, and its throwaway store is gone after" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var env = try std.testing.environ.createMap(arena);
    const required = std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    const exe_rel = env.get("ZIG_RUNNER_TEST_EXE") orelse
        return Backend.skip(required, "ZIG_RUNNER_TEST_EXE is not set (`zig build test` sets it)");
    const exe = std.Io.Dir.cwd().realPathFileAlloc(io, exe_rel, arena) catch
        return Backend.skip(required, "the runner binary for native steps is not built");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    // That it takes no slot and makes no network is the backend's test of `Config.network`: the
    // host's slots and nftables tables are other tests' too, which run beside this one.
    const native: Backend.Config = .{ .self_exe = exe };
    const l = try sandboxLine(arena, io, std.testing.allocator, native, base, false);
    if (l.verdict != .ok) return Backend.skip(required, l.detail);
    // Nothing is left under the base: the throwaway store went with its job.
    var d = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    try std.testing.expect(try it.next(io) == null);
}
