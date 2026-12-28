//! A native job's `services:` (docs/native-backend.md, P6): "Initialize containers" starts each
//! service as a long-running sandbox of its own (`sandbox.zig`, as a step's, from its image's
//! filesystem, `images.zig`), each in a network namespace of its own joined to the job's
//! (`net.serviceUp`); waits until each is ready (`health.zig`); and "Stop containers" stops them
//! and prints their logs. The log lines are `steps/services.zig`'s, shared.
//!
//! How a job sees its services, as on GitHub's runner: by name (`postgres:5432`, an `/etc/hosts`
//! line of the job's for each, naming the service's address, `Backend.serviceHosts`) and on
//! `localhost` at each published port (`ports: ['15432:5432']`, `5432`), relayed by
//! `forward.zig` to the service's address. Either way the service sees the job's address, not its
//! own loopback, as a container on Docker's bridge sees the gateway's (#901): a server that trusts
//! its loopback (postgres's `host all all 127.0.0.1/32 trust`) asks a step for its password as on
//! GitHub. Nothing outside the job reaches them: the job's network is its own (P1's isolation),
//! and so are its services'.
//!
//! A service runs as a step does, but until it is stopped: its own mount, PID, UTS and IPC
//! namespaces, the job's ids (its root is nobody on the host), Docker's capabilities and the
//! seccomp filter, a fresh overlay over the image (its writes go with the job), its first process
//! PID 1 of its namespace. Stopping it closes its helper's lifeline, and the helper kills that
//! PID 1 and with it everything the service started, as `docker rm --force` does.

const std = @import("std");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const Exec = @import("../steps/Exec.zig");
const Evaluator = @import("../steps/Evaluator.zig");
const JobLog = @import("../steps/JobLog.zig");
const redact = @import("../redact.zig");
const Backend = @import("Backend.zig");
const sandbox = @import("sandbox.zig");
const health = @import("health.zig");
const images = @import("images.zig");
const registry = @import("oci/registry.zig");
const docker = @import("../steps/docker.zig");
const container_options = @import("container_options.zig");
const forward = @import("forward.zig");
const rootless_net = @import("rootless_net.zig");
const net = @import("net.zig");

const Allocator = std.mem.Allocator;

/// A job's running services and their port relay, the Backend's to stop however the job ends.
pub const Set = struct {
    list: std.ArrayList(*Service) = .empty,
    relay: ?forward.Running = null,

    /// The relay stopped, then every service, each waited for (`Backend.deinit`, and "Stop
    /// containers"). Stopping one already stopped does nothing.
    pub fn stopAll(set: *Set, io: std.Io) void {
        if (set.relay) |*r| r.stop(io);
        set.relay = null;
        for (set.list.items) |s| s.running.stop(io);
        for (set.list.items) |s| s.wait(io);
    }
};

/// One service's sandbox, run by a task of its own for the job's life (`serve`).
const Service = struct {
    name: []const u8,
    index: u32,
    /// Where its helper writes whether it is ready (`health.Ready.status`).
    status: []const u8,
    running: sandbox.Running = .{},
    task: ?std.Io.Future(void) = null,
    /// How its helper ended, once `done`.
    ended: sandbox.Ended = .{ .code = 0, .failure = "" },
    done: std.atomic.Value(bool) = .init(false),
    lines: Lines,

    fn wait(s: *Service, io: std.Io) void {
        if (s.task) |*t| t.await(io);
        s.task = null;
    }
};

/// A service's output, split into lines for "Stop containers" (`JobLog.serviceLine`).
const Lines = struct {
    sh: *JobLog,
    n: u32,
    arena: Allocator,
    partial: std.ArrayList(u8) = .empty,

    /// A line longer than this is cut, as no log line should be unbounded.
    const max_line = 64 * 1024;

    fn output(l: *Lines) sandbox.Output {
        return .{ .ptr = l, .chunkFn = chunk };
    }

    fn chunk(ptr: *anyopaque, bytes: []const u8) void {
        const l: *Lines = @ptrCast(@alignCast(ptr));
        var rest = bytes;
        while (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
            l.partial.appendSlice(l.arena, rest[0..nl]) catch return;
            l.emit();
            rest = rest[nl + 1 ..];
        }
        l.partial.appendSlice(l.arena, rest) catch return;
        // Cut where no secret spans the cut (`JobLog.cutLine`), as a step's long line is.
        if (l.partial.items.len >= max_line) {
            const c = l.sh.cutLine(l.partial.items, l.partial.items.len >= 4 * max_line) orelse return;
            l.sh.serviceLine(l.n, if (c.masked) redact.mask else l.partial.items[0..c.at]);
            l.partial.replaceRangeAssumeCapacity(0, c.at, &.{});
        }
    }

    fn emit(l: *Lines) void {
        l.sh.serviceLine(l.n, std.mem.trimEnd(u8, l.partial.items, "\r"));
        l.partial.clearRetainingCapacity();
    }

    fn flush(l: *Lines) void {
        if (l.partial.items.len > 0) l.emit();
    }
};

/// How long the runner waits for a service whose helper never answers: a health check's own
/// retries and the ports' timeout end well before.
const ready_cap_ms = 30 * 60 * 1000;
const poll_ms = 10;

/// "Initialize containers" on the native backend (`steps/services.zig`'s `startServices` hands
/// it here): every service started, then each waited for, then the published ports relayed.
/// False when one could not start or never became ready: the job then fails without running
/// its steps, as on GitHub. The services started so far are stopped with the job
/// (`Backend.deinit`).
pub fn start(b: *Backend, x: *Exec) !bool {
    const arena = x.arena;
    const ev = x.ev;
    const ls = x.next_log_step;
    x.next_log_step += 1;
    const started = std.Io.Clock.real.now(x.io).toMilliseconds();
    var ok = true;
    x.startExtra(.initialize, ls, "Initialize containers", started);
    defer x.addExtra(.{
        .kind = .initialize,
        .name = "Initialize containers",
        .log_step = ls,
        .outcome = if (ok) .success else .failure,
        .started_ms = started,
        .completed_ms = std.Io.Clock.real.now(x.io).toMilliseconds(),
    }) catch {};
    ev.diag = "";
    const sc = try ev.scope(&.{});
    // A `container:` job's image, pulled for the job's base (P3): said here.
    if (x.job.container != null) {
        x.pullJobContainer(ls) catch |e| {
            ok = false;
            return e;
        };
        if (x.job.services.len == 0) return true;
    }
    // A rootless runner's job: its own network and ids first (`Backend.rootlessNetwork`), which
    // every service and step from here on joins.
    if (b.how.userns != .mapped and b.rootless_tools != null and b.rootless_network == null) {
        var why: []const u8 = "";
        b.rootlessNetwork(&why) catch |e| {
            if (e == error.Canceled) return e;
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to make the job's own network " ++
                "for its services on this rootless runner: {s}", .{if (why.len > 0) why else @errorName(e)}));
            ok = false;
            return false;
        };
        x.sh.append(ls, "The job's own network and ids, for its services: slirp4netns, and the runner " ++
            "user's subordinate ids (rootless)");
    }
    var names: std.ArrayList([]const u8) = .empty;
    for (x.job.services) |svc| try names.append(arena, svc.name);
    if (names.items.len > net.max_services) {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "A job may have at most {d} services " ++
            "natively, this one has {d}", .{ net.max_services, names.items.len }));
        ok = false;
        return false;
    }
    // Before any service starts: they reach each other by name too.
    try b.serviceHosts(names.items, try ownNetworks(b));
    for (x.job.services, 0..) |svc, i| {
        x.sh.append(ls, try std.fmt.allocPrint(arena, "##[group]Starting {s} service container", .{
            svc.name,
        }));
        defer x.sh.append(ls, "##[endgroup]");
        const r = (try startOne(b, x, ls, sc, svc, @intCast(i))) orelse {
            ok = false;
            return false;
        };
        try x.services.append(arena, r);
    }
    {
        x.sh.append(ls, "##[group]Waiting for all services to be ready");
        defer x.sh.append(ls, "##[endgroup]");
        for (b.service_set.list.items) |s| if (!try waitReady(x, ls, s)) {
            ok = false;
            return false;
        };
    }
    if (!try startRelay(b, x, ls)) {
        ok = false;
        return false;
    }
    try ev.setServices(x.io, x.services.items, null);
    return true;
}

/// One service: its spec evaluated (`serviceSpec`, shared, which logs its image and refuses the
/// options and volumes it does not carry out), its image found, its sandbox started. Null when
/// that failed (logged).
fn startOne(
    b: *Backend,
    x: *Exec,
    ls: u32,
    sc: expr.Scope,
    svc: job_mod.Service,
    index: u32,
) !?Exec.RunningService {
    const arena = x.arena;
    const io = b.io;
    const spec = (try x.serviceSpec(ls, sc, svc)) orelse return null;
    x.sh.append(ls, try std.fmt.allocPrint(arena, "Pulling {s}", .{spec.image}));
    var creds: ?registry.Credentials = null;
    if (try docker.registryCredentials(x.ev, svc)) |c| creds = .{ .username = c.user, .password = c.pass };
    var why: []const u8 = "";
    const image = b.pullImage(spec.image, creds, &why) catch |e| {
        if (e == error.Canceled) return e;
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to pull {s} for service {s}: {s}", .{
            spec.image,
            svc.name,
            if (why.len > 0) why else @errorName(e),
        }));
        return null;
    };
    if (image.digest) |d| x.sh.append(ls, try std.fmt.allocPrint(arena, "Digest: {s}", .{d}));
    const opts = spec.options;
    // Docker's `create IMAGE COMMAND`: a command of the service's own replaces the image's, and
    // an `--entrypoint` the image's entrypoint and its command with it.
    const argv = try std.mem.concat(arena, []const u8, &.{
        if (opts.entrypoint) |ep| &.{ep} else image.entrypoint,
        if (spec.cmd.len > 0) spec.cmd else if (opts.entrypoint != null) &.{} else image.cmd,
    });
    if (argv.len == 0) {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "The image {s} of service {s} has no " ++
            "entrypoint or command to run", .{ spec.image, svc.name }));
        return null;
    }
    const passwd = textIn(arena, image.rootfs, "/etc/passwd");
    const group = textIn(arena, image.rootfs, "/etc/group");
    const user = opts.user orelse image.user;
    const ids = images.userIds(user, passwd, group) orelse {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Unable to find user {s}{s} of image {s} " ++
            "for service {s}", .{ user, if (opts.user != null) " (its --user)" else "", spec.image, svc.name }));
        return null;
    };
    // A tmpfs and /dev/shm are charged to the job's cgroup; with none, the job container's rule.
    if (b.job_cgroup == null) if (container_options.withoutCgroup(opts)) |reason| {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Unsupported options for service " ++
            "'{s}': {s}", .{ svc.name, reason }));
        return null;
    };
    var bad: std.ArrayList([]const u8) = .empty;
    const check = try health.healthFor(arena, spec.options_text, image.healthcheck, &bad);
    for (bad.items) |w| x.sh.append(ls, try std.fmt.allocPrint(arena, "##[warning]Service " ++
        "option not understood, Docker's default kept: {s}", .{w}));

    // The image's environment, then what GitHub's runner sets for service containers, then its
    // `options:`' `--env`, then the service's `env:`, each over the one before (GitHub's runner
    // puts the options before the `-e` of the `env:`).
    var env: std.ArrayList(job_mod.EnvVar) = .empty;
    for (image.env) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try Evaluator.putEnv(arena, &env, kv[0..eq], kv[eq + 1 ..]);
    }
    try Evaluator.putEnv(arena, &env, "GITHUB_ACTIONS", "true");
    try Evaluator.putEnv(arena, &env, "CI", "true");
    for (opts.env) |e| try Evaluator.putEnv(arena, &env, e.name, e.value);
    for (spec.env) |e| try Evaluator.putEnv(arena, &env, e.name, e.value);
    const env_strings = try arena.alloc([]const u8, env.items.len);
    for (env.items, env_strings) |e, *o| o.* = try std.fmt.allocPrint(arena, "{s}={s}", .{
        e.name,
        e.value,
    });

    const tmpfs = try arena.alloc(sandbox.Spec.Tmpfs, opts.tmpfs.len);
    for (opts.tmpfs, tmpfs) |t, *out| out.* = .{
        .path = t.target,
        .size = t.size,
        .mode = t.mode,
        .exec = t.exec,
        .read_only = t.read_only,
    };
    var ports: std.ArrayList(u16) = .empty;
    if (check == null) for (spec.ports) |p| try ports.append(arena, p.container);
    const dirs = try b.serviceDirs(index, image.rootfs);
    const s = try arena.create(Service);
    s.* = .{
        .name = svc.name,
        .index = index,
        .status = dirs.status,
        .lines = .{ .sh = x.sh, .n = index, .arena = arena },
    };
    const box: sandbox.Spec = .{
        .root = b.dir,
        .lowers = try arena.dupe([]const u8, &.{dirs.image}),
        .upper = dirs.upper,
        .work = dirs.work,
        .merged = dirs.merged,
        .workdir = opts.workdir orelse if (image.workdir.len > 0) image.workdir else "/",
        .uid = ids.uid,
        .gid = ids.gid,
        .argv = argv,
        .exec = "",
        .env = env_strings,
        .binds = b.serviceBinds(),
        .userns = b.how.userns,
        // As Docker runs a container: its setuid programs (an init script's sudo) work, reaching
        // only the job's own root, unless the service asked for `no-new-privileges`.
        .no_new_privs = opts.no_new_privs orelse false,
        .id_base = b.idBase(),
        .id_count = Backend.ids_per_slot,
        .netns = try b.networkPath(),
        // Rootless: the job's own user namespace, with its range, not one of the service's own.
        .join = if (b.rootless_network) |*r| r.forService() else null,
        // A network of its own, joined to the job's (#901).
        .service_net = if (try ownNetworks(b)) index else null,
        .mount_points = Backend.mount_points,
        // P4: the service's helper and everything it starts are in the job's cgroup, held to
        // the job's limits and measured with it.
        .cgroup = if (b.job_cgroup) |j| j.servicesDir() else null,
        .service = .{ .status = dirs.status, .health = check, .ports = ports.items },
        // Its own `--hostname`, `/dev/shm` and tmpfs mounts, as a job container's steps get theirs.
        .container_opts = .{
            .hostname = opts.hostname orelse "",
            .shm_size = opts.shm_size orelse 0,
            .tmpfs = tmpfs,
        },
    };
    try b.service_set.list.append(arena, s);
    s.task = io.concurrent(serve, .{ s, arena, io, b.how.argv_prefix, box }) catch |e| {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to start service container " ++
            "{s}: {s}", .{ svc.name, @errorName(e) }));
        return null;
    };
    for (spec.ports) |p| x.sh.append(ls, try std.fmt.allocPrint(arena, "{d}/tcp -> " ++
        "localhost:{d}", .{ p.container, p.host }));
    return .{
        .name = svc.name,
        .id = try std.fmt.allocPrint(arena, "native-{s}", .{svc.name}),
        .ports = spec.ports,
    };
}

/// A service's sandbox, until it is stopped or ends; its output into its log.
fn serve(
    s: *Service,
    arena: Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    box: sandbox.Spec,
) void {
    defer s.done.store(true, .release);
    s.ended = sandbox.run(arena, io, argv_prefix, box, &s.running, s.lines.output()) catch |e|
        .{ .code = 125, .failure = @errorName(e) };
    s.lines.flush();
}

/// Waits until the service's helper says it is ready ("<name> service is healthy.", as GitHub's
/// runner says it), or that it is not, or the service ends first. False, with why, for the last
/// two, and the service's output so far.
fn waitReady(x: *Exec, ls: u32, s: *Service) !bool {
    const arena = x.arena;
    const io = x.io;
    const began = std.Io.Clock.awake.now(io).toMilliseconds();
    while (true) {
        var buf: [256]u8 = undefined;
        const text = std.Io.Dir.cwd().readFile(io, s.status, &buf) catch |e| switch (e) {
            // Not yet written, or mid-write, is read again; a cancel ends the wait.
            error.Canceled => return error.Canceled,
            else => "",
        };
        // Complete only once its line has ended: it is written once, and may be read mid-write.
        if (std.mem.endsWith(u8, text, "\n")) {
            const line = std.mem.trimEnd(u8, text, "\n");
            if (std.mem.eql(u8, line, "ready")) {
                const line_ok = try std.fmt.allocPrint(arena, "{s} service is healthy.", .{s.name});
                x.sh.append(ls, line_ok);
                return true;
            }
            const prefix = "unhealthy ";
            const why = if (std.mem.startsWith(u8, line, prefix)) line[prefix.len..] else line;
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to initialize, {s} service " ++
                "is unhealthy: {s}.", .{ s.name, why }));
            printLog(x, ls, s);
            return false;
        }
        if (s.done.load(.acquire)) {
            const failure = if (s.ended.failure.len > 0)
                try std.fmt.allocPrint(arena, " ({s})", .{s.ended.failure})
            else
                "";
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to initialize, {s} service " ++
                "ended before it was ready, with exit code {d}{s}.", .{
                s.name,
                s.ended.code,
                failure,
            }));
            printLog(x, ls, s);
            return false;
        }
        if (std.Io.Clock.awake.now(io).toMilliseconds() - began > ready_cap_ms) {
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to initialize, {s} service " ++
                "was not ready after {d} minutes.", .{ s.name, ready_cap_ms / 60_000 }));
            return false;
        }
        // A cancel ends the wait, up the stack: std.Io delivers it once.
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
    }
}

/// The service's output so far, under "Initialize containers", when it failed there.
fn printLog(x: *Exec, ls: u32, s: *Service) void {
    // Every line in: wait for its task, which ends once its output has.
    if (s.done.load(.acquire)) s.wait(x.io);
    for (x.sh.takeServiceLog(s.index)) |l| x.sh.append(ls, l);
}

/// Whether the job's services each get a network of their own (`net.serviceUp`): when the job has
/// one, on a root runner (its slot's) or a rootless one (`Backend.rootlessNetwork`). Without, they
/// share the job's, as before #901.
fn ownNetworks(b: *Backend) !bool {
    return b.rootless_network != null or (try b.networkPath()) != null;
}

/// The relay for every published port (`forward.zig`), on the job's loopback, to its service's
/// address; without networks of their own (`ownNetworks`), only for a port published under a
/// number other than its own, the rest being the service's on the loopback already. False when it
/// could not listen (logged).
fn startRelay(b: *Backend, x: *Exec, ls: u32) !bool {
    const arena = x.arena;
    const own = try ownNetworks(b);
    var maps: std.ArrayList(forward.Spec.Map) = .empty;
    for (x.services.items, 0..) |r, i| for (r.ports) |p| if (own or p.host != p.container) {
        // Two services of one job published on one port: the first's, as only one can listen.
        for (maps.items) |m| {
            if (m.host == p.host) break;
        } else try maps.append(arena, .{
            .host = p.host,
            .container = p.container,
            // Fewer than `net.max_services`, which `start` checked.
            .to = if (own) net.serviceAddress(std.math.lossyCast(u32, i)) else null,
        });
    };
    if (maps.items.len == 0) return true;
    var why: []const u8 = "";
    b.service_set.relay = forward.start(arena, b.io, b.self_exe, .{
        .netns = try b.networkPath(),
        .join = b.join,
        // The job's nobody: an id of its range, nothing on the host; rootless, in the job's own
        // user namespace.
        .id = if (b.how.userns == .mapped) b.idBase() + nobody else if (b.join != null) nobody else null,
        .cgroup = if (b.job_cgroup) |j| j.servicesDir() else null,
        .ports = maps.items,
    }, &why) catch {
        x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Failed to publish the services' " ++
            "ports: {s}", .{why}));
        return false;
    };
    return true;
}

/// `nobody` in the job's range of ids.
const nobody = 65534;

/// "Stop containers" on the native backend, after the post scripts: each service stopped, then
/// its output printed, as GitHub's runner prints `docker logs` before it removes a container.
pub fn stop(b: *Backend, x: *Exec) !void {
    if (x.services.items.len == 0 and x.job.container == null) return;
    const ls = x.next_log_step;
    x.next_log_step += 1;
    const started = std.Io.Clock.real.now(x.io).toMilliseconds();
    x.startExtra(.stop, ls, "Stop containers", started);
    // All at once, so the job does not wait for them one by one; every line of theirs is in
    // once they have ended.
    b.service_set.stopAll(b.io);
    for (b.service_set.list.items) |s| {
        x.sh.append(ls, try std.fmt.allocPrint(x.arena, "Print service container logs: {s}", .{
            s.name,
        }));
        for (x.sh.takeServiceLog(s.index)) |l| x.sh.append(ls, l);
        if (s.ended.failure.len > 0 and !s.ended.killed) x.sh.append(ls, try std.fmt.allocPrint(
            x.arena,
            "##[warning]The {s} service's sandbox failed: {s}",
            .{ s.name, s.ended.failure },
        ));
        x.sh.append(ls, try std.fmt.allocPrint(x.arena, "Stop and remove container: {s}", .{
            s.name,
        }));
    }
    // The job container (P3's pulled image) goes with the job, as on GitHub's runner.
    if (x.job.container != null) x.sh.append(
        ls,
        try std.fmt.allocPrint(x.arena, "Stop and remove container: job ({s})", .{x.job_image}),
    );
    try x.addExtra(.{
        .kind = .stop,
        .name = "Stop containers",
        .log_step = ls,
        .outcome = .success,
        .started_ms = started,
        .completed_ms = std.Io.Clock.real.now(x.io).toMilliseconds(),
    });
}

/// A file of the image's, read as the runner reads a layer (inside it, through no symlink); ""
/// when it is not there.
fn textIn(arena: Allocator, rootfs: []const u8, path: []const u8) []const u8 {
    return switch (sandbox.readIn(arena, rootfs, path, 4 << 20) catch return "") {
        .text => |t| t,
        .missing, .whiteout => "",
    };
}

/// The `/etc/hosts` lines that give the job's services their names: each service's own address
/// (`net.serviceAddress`, its number in the job's), with networks of their own (`own`); else one
/// line naming the loopback, which the services and the steps share. Names a hosts file cannot
/// hold are left out.
pub fn hostsLine(arena: Allocator, names: []const []const u8, own: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (own) {
        for (names, 0..) |n, i| {
            const k = std.math.cast(u32, i) orelse continue;
            if (!validHostname(n) or k >= net.max_services) continue;
            const a = net.serviceAddress(k);
            try out.print(arena, "{d}.{d}.{d}.{d}\t{s}\n", .{ a[0], a[1], a[2], a[3], n });
        }
        return out.items;
    }
    try out.appendSlice(arena, "127.0.0.1\t");
    var any = false;
    for (names) |n| {
        if (!validHostname(n)) continue;
        if (any) try out.append(arena, ' ');
        try out.appendSlice(arena, n);
        any = true;
    }
    if (!any) return "";
    try out.append(arena, '\n');
    return out.items;
}

fn validHostname(name: []const u8) bool {
    if (name.len == 0 or name.len > 253) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.'))
        return false;
    return true;
}

test "the services' names in the job's hosts file: each its own address, and only names it can hold" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // Each at its number's address, a name left out keeping the others' numbers.
    try std.testing.expectEqualStrings(
        "169.254.42.2\tpostgres\n169.254.42.10\tmy_db\n",
        try hostsLine(arena, &.{ "postgres", "bad name\n10.0.0.1 github.com", "my_db" }, true),
    );
    try std.testing.expectEqualStrings("", try hostsLine(arena, &.{"x y"}, true));
    // Sharing the job's network: the loopback.
    try std.testing.expectEqualStrings(
        "127.0.0.1\tpostgres redis my_db\n",
        try hostsLine(arena, &.{ "postgres", "redis", "my_db", "bad name\n10.0.0.1 github.com" }, false),
    );
    try std.testing.expectEqualStrings("", try hostsLine(arena, &.{"x y"}, false));
}

// --- tests ---

const testStep = @import("../testing/steps.zig").testStep;
const testJob = @import("../testing/steps.zig").testJob;

/// A fixture image in the test's images directory (`Config.images`): the test's rootfs, with the
/// host's /usr bound in for services as for steps (`Config.service_binds`), and a configuration
/// that runs `cmd`.
fn fixtureImage(
    arena: Allocator,
    tmp: *std.testing.TmpDir,
    cfg: *Backend.Config,
    entry_name: []const u8,
    cmd: []const []const u8,
) !void {
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    cfg.images = try std.fmt.allocPrint(arena, "{s}/images", .{root});
    cfg.service_binds = cfg.binds;
    const dir = try std.fmt.allocPrint(arena, "images/{s}", .{entry_name});
    try tmp.dir.createDirPath(io, dir);
    try tmp.dir.symLink(io, cfg.rootfs, try std.fmt.allocPrint(arena, "{s}/rootfs", .{dir}), .{
        .is_directory = true,
    });
    var json: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{ .config = .{
        .Env = &[_][]const u8{"PATH=/usr/bin:/bin"},
        .Cmd = cmd,
        .WorkingDir = "/srv",
    } }, .{}, &json.writer);
    try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/config.json", .{dir}),
        .data = json.written(),
    });
}

/// A port of the loopback no one listens on now.
fn freePort() !u16 {
    return (try freePorts(1))[0];
}

/// `n` different ports of the loopback no one listens on now. The listeners stay open until all
/// are picked: closing one before the next lets the kernel hand out the same port twice, which
/// failed the services test on a hosted arm64 runner (web and echo on one port).
fn freePorts(comptime n: usize) ![n]u16 {
    const linux = std.os.linux;
    var fds: [n]linux.fd_t = undefined;
    var opened: usize = 0;
    defer for (fds[0..opened]) |fd| {
        _ = linux.close(fd);
    };
    var ports: [n]u16 = undefined;
    for (&ports, &fds) |*port, *fd| {
        fd.* = try Backend.listen(0, 0x7f000001);
        opened += 1;
        var sa: linux.sockaddr.in = undefined;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        _ = linux.getsockname(fd.*, @ptrCast(&sa), &len);
        port.* = std.mem.bigToNative(u16, sa.port);
    }
    return ports;
}

test "native services: freePorts hands out different ports" {
    const ports = try freePorts(8);
    for (ports, 0..) |p, i| for (ports[i + 1 ..]) |q| try std.testing.expect(p != q);
}

/// A TCP server that greets each connection with `hi from <name>`, and says in its log what it
/// was given.
const greeter =
    \\import os, socket, sys
    \\addr, port, name = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    \\s.bind((addr, port)); s.listen()
    \\print(name, "listening, uid", os.getuid(), "greeting", os.environ.get("GREETING"),
    \\      "ci", os.environ.get("CI"), "cwd", os.getcwd(), flush=True)
    \\while True:
    \\    c, _ = s.accept(); c.sendall(("hi from " + name + "\n").encode()); c.close()
;

/// Whether something accepts a connection at `addr`:`port` within 250 ms.
fn reachable(addr: [4]u8, port: u16) bool {
    const linux = std.os.linux;
    const kind = linux.SOCK.STREAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK;
    const rc = linux.socket(linux.AF.INET, kind, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var sa: linux.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        // The bytes as they are, in network order. Not `@bitCast`: since Zig 0.17 it puts an
        // array's first element in the integer's lowest bits, which is the same memory only on a
        // little-endian machine.
        .addr = std.mem.bytesToValue(u32, &addr),
    };
    const c = linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in));
    if (linux.errno(c) == .SUCCESS) return true;
    if (linux.errno(c) != .INPROGRESS) return false;
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
    if (linux.poll(&fds, 1, 250) != 1) return false;
    var err: i32 = 0;
    var len: linux.socklen_t = 4;
    _ = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.ERROR, std.mem.asBytes(&err), &len);
    return err == 0;
}

/// `Backend.testConfig` for a job with services. Rootless, with what a job's own network and ids
/// need, as this machine has them (`Backend.rootlessServices`), or the test is skipped, saying
/// what is missing: subordinate ids for the user, `uidmap` and slirp4netns (docs/rootless-services.md).
fn servicesConfig(arena: Allocator, tmp: *std.testing.TmpDir) !Backend.Config {
    var cfg = try Backend.testConfig(arena, tmp);
    if (std.os.linux.geteuid() == 0) return cfg;
    var env = try std.testing.environ.createMap(arena);
    cfg.rootless_services = try Backend.rootlessServices(arena, std.testing.io, &env);
    switch (cfg.rootless_services) {
        .ready => {},
        .missing => |why| {
            std.debug.print("native services test skipped: {s}\n", .{why});
            return error.SkipZigTest;
        },
    }
    return cfg;
}

/// A service that does what postgres's entrypoint does as root (its data `chown`ed to its user,
/// then that user dropped to, as `gosu` does), then greets each connection with the ids it ended
/// as and whether it owns its data.
const dropper =
    \\import os, socket, sys
    \\port = int(sys.argv[1])
    \\os.makedirs("/tmp/data", exist_ok=True); os.chown("/tmp/data", 999, 999)
    \\os.setgroups([]); os.setgid(999); os.setuid(999)
    \\open("/tmp/data/owned", "w").write("mine")
    \\os.chmod("/tmp/data", 0o700)
    \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    \\s.bind(("0.0.0.0", port)); s.listen()
    \\print("dropped to", os.getuid(), os.getgid(), flush=True)
    \\while True:
    \\    c, _ = s.accept(); c.sendall(("uid %d gid %d\n" % (os.getuid(), os.getgid())).encode()); c.close()
;

test "native services in a network and ids of the job's own, rootless as on a root runner: the service's own user, the host unreachable" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    const svc_port, const host_port = try freePorts(2);
    try fixtureImage(arena, &tmp, &cfg, "fixture+db:1", &.{
        "python3", "-u", "-c", dropper, try std.fmt.allocPrint(arena, "{d}", .{svc_port}),
    });
    // A listener of the host's, on every address: before (#353) a rootless job's steps shared
    // the host's network and reached it on its loopback, and a service listened beside it.
    var listener = try std.process.spawn(io, .{
        .argv = &.{ "python3", "-u", "-c", "import socket, sys, time\n" ++
            "s = socket.socket(); s.bind(('0.0.0.0', int(sys.argv[1]))); s.listen(16)\n" ++
            "print('listening', flush=True); time.sleep(600)", try std.fmt.allocPrint(arena, "{d}", .{host_port}) },
        .stdin = .ignore,
        .stdout = .pipe,
    });
    defer listener.kill(io);
    var said: [16]u8 = undefined;
    _ = try listener.stdout.?.readStreaming(io, &.{&said});
    var own_buf: [32][4]u8 = undefined;
    const own = rootless_net.hostAddresses(&own_buf) orelse &.{};
    const host_addr = if (own.len > 0) try std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ own[0][0], own[0][1], own[0][2], own[0][3] }) else "";
    if (own.len > 0) try std.testing.expect(reachable(own[0], host_port));
    try std.testing.expect(reachable(.{ 127, 0, 0, 1 }, host_port));

    var step = testStep(
        \\python3 - <<'EOF'
        \\import os, socket
        \\def get(host, port):
        \\    try: return socket.create_connection((host, int(port)), 2).recv(100).decode().strip()
        \\    except OSError as e: return "unreachable"
        \\print("by-name", get("db", os.environ["SVC"]))
        \\print("host-loopback", get("127.0.0.1", os.environ["HOST"]))
        \\if os.environ["HOST_ADDR"]: print("host-address", get(os.environ["HOST_ADDR"], os.environ["HOST"]))
        \\if os.path.exists("/proc/net/if_inet6"):
        \\    print("lo fe80::1", any(l.split()[0] == "fe800000000000000000000000000001" and l.split()[-1] == "lo" for l in open("/proc/net/if_inet6")))
        \\EOF
    );
    step.env = &.{
        .{ .name = "SVC", .value = .{ .lit = try std.fmt.allocPrint(arena, "{d}", .{svc_port}) } },
        .{ .name = "HOST", .value = .{ .lit = try std.fmt.allocPrint(arena, "{d}", .{host_port}) } },
        .{ .name = "HOST_ADDR", .value = .{ .lit = host_addr } },
    };
    var job = testJob(&.{step});
    job.services = &.{.{ .name = "db", .image = .{ .lit = "fixture/db:1" }, .ports = &.{.{
        .lit = try std.fmt.allocPrint(arena, "{d}", .{svc_port}),
    }} }};
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "db service is healthy.",
        "by-name uid 999 gid 999",
        "host-loopback unreachable",
        "dropped to 999 999",
    });
    if (own.len > 0) try Backend.expectLines(r.text, &.{"host-address unreachable"});
    // The job's end says what was dropped on the way there.
    const dropped = r.res.blocked orelse return error.TestUnexpectedResult;
    if (own.len > 0) try std.testing.expect(dropped.net + dropped.host > 0);
    // The job's `lo` has fe80::1 as a root runner's has it (`net.configureJob`), where the
    // kernel has IPv6.
    const has_ipv6 = if (std.Io.Dir.cwd().access(io, "/proc/net/if_inet6", .{})) |_| true else |_| false;
    if (has_ipv6) try Backend.expectLines(r.text, &.{"lo fe80::1 True"});
    // Its files, owned by ids the runner's own user is not, are gone with the job.
    const jobs_path = try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store});
    var jobs = try std.Io.Dir.cwd().openDir(io, jobs_path, .{ .iterate = true });
    defer jobs.close(io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(io) == null);
}

test "native services: by name and on localhost, health checks and port probes, logs, teardown" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    const root_runner = std.os.linux.geteuid() == 0;
    // On every address of the service's own network: a step reaches it at its address.
    const addr = "0.0.0.0";
    const web_port, const web_published, const echo_port = try freePorts(3);
    const web = try std.fmt.allocPrint(arena, "{d}", .{web_port});
    const echo = try std.fmt.allocPrint(arena, "{d}", .{echo_port});
    const py: []const []const u8 = &.{ "python3", "-u", "-c", greeter, addr };
    try fixtureImage(arena, &tmp, &cfg, "fixture+web:1", try std.mem.concat(arena, []const u8, &.{
        py, &.{ web, "web" },
    }));
    try fixtureImage(arena, &tmp, &cfg, "fixture+echo:1", try std.mem.concat(arena, []const u8, &.{
        py, &.{ echo, "echo" },
    }));

    var step = testStep(
        \\grep -E 'web|echo' /etc/hosts
        \\python3 - <<'EOF'
        \\import os, socket
        \\def get(host, port):
        \\    try: return socket.create_connection((host, int(port)), 3).recv(100).decode().strip()
        \\    except OSError as e: return "unreachable %s" % e
        \\print("by-name", get("web", os.environ["WEB"]))
        \\print("relayed", get("localhost", os.environ["WEB_PUBLISHED"]))
        \\print("plain", get("echo", os.environ["ECHO"]))
        \\EOF
    );
    step.env = &.{
        .{ .name = "WEB", .value = .{ .lit = web } },
        .{ .name = "WEB_PUBLISHED", .value = .{
            .expr = try std.fmt.allocPrint(arena, "job.services.web.ports['{d}']", .{web_port}),
        } },
        .{ .name = "ECHO", .value = .{ .lit = echo } },
    };
    var job = testJob(&.{step});
    job.services = &.{
        .{
            .name = "web",
            .image = .{ .lit = "fixture/web:1" },
            .env = &.{.{ .name = "GREETING", .value = .{ .lit = "hello" } }},
            .ports = &.{.{ .lit = try std.fmt.allocPrint(arena, "{d}:{d}", .{
                web_published,
                web_port,
            }) }},
            .options = .{ .lit = try std.fmt.allocPrint(arena, "--health-cmd \"python3 -c " ++
                "'import socket; socket.create_connection((\\\"127.0.0.1\\\", {d}), 1)'\" " ++
                "--health-interval 2s --health-retries 15", .{web_port}) },
        },
        // No health check: ready once its port accepts connections.
        .{ .name = "echo", .image = .{ .lit = "fixture/echo:1" }, .ports = &.{.{ .lit = echo }} },
    };
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "Starting web service container",
        try std.fmt.allocPrint(arena, "{d}/tcp -> localhost:{d}", .{ web_port, web_published }),
        "web service is healthy.",
        "echo service is healthy.",
        // Each at its own address (`net.serviceAddress`).
        "169.254.42.2\tweb",
        "169.254.42.6\techo",
        "by-name hi from web",
        "relayed hi from web",
        "plain hi from echo",
        "Print service container logs: web",
        "web listening, uid 0 greeting hello ci true cwd /srv",
        "Stop and remove container: echo",
    });
    for (r.res.extra) |e| if (e.kind == .initialize) std.debug.print("native services: " ++
        "Initialize containers took {d} ms (fixture services)\n", .{e.completed_ms - e.started_ms});
    // Stopped with the job: nothing listens on their ports, and their layers are gone.
    try std.testing.expect(!reachable(.{ 127, 0, 0, 1 }, web_published));
    if (!root_runner) try std.testing.expect(!reachable(.{ 127, 0, 0, 1 }, web_port));
    const jobs_path = try std.fmt.allocPrint(arena, "{s}/jobs", .{cfg.store});
    var jobs = try std.Io.Dir.cwd().openDir(io, jobs_path, .{ .iterate = true });
    defer jobs.close(io);
    var it = jobs.iterate();
    try std.testing.expect(try it.next(io) == null);
}

/// A TCP server that answers each connection with the address it came from, `peer <address>`,
/// and says so in its log.
const peer_echo =
    \\import socket, sys
    \\port, name = int(sys.argv[1]), sys.argv[2]
    \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    \\s.bind(("0.0.0.0", port)); s.listen()
    \\print(name, "listening", flush=True)
    \\while True:
    \\    c, a = s.accept(); print(name, "saw", a[0], flush=True); c.sendall(("peer " + a[0] + "\n").encode()); c.close()
;

/// A health check that passes only while the service at `host`:`port` says the connection came
/// from `want`.
fn peerCheck(arena: Allocator, host: []const u8, port: u16, want: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "--health-cmd \"python3 -c 'import socket, sys; " ++
        "r = socket.create_connection((\\\"{s}\\\", {d}), 2).recv(100).decode(); " ++
        "sys.exit(0 if r.strip() == \\\"peer {s}\\\" else 1)'\" --health-interval 1s --health-retries 30", .{ host, port, want });
}

test "native services see a step's connections from the job's address, by name and on localhost, and their own from their loopback (#901)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    const db_port, const db_published, const cache_port = try freePorts(3);
    const text = struct {
        fn of(arena_: Allocator, n: u16) ![]const u8 {
            return std.fmt.allocPrint(arena_, "{d}", .{n});
        }
    }.of;
    try fixtureImage(arena, &tmp, &cfg, "fixture+peer:1", &.{ "python3", "-u", "-c", peer_echo });
    const job_end = net.serviceGateway(0);
    const step_addr = try std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ job_end[0], job_end[1], job_end[2], job_end[3] });
    const cache_addr_bytes = net.serviceAddress(1);
    const cache_addr = try std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ cache_addr_bytes[0], cache_addr_bytes[1], cache_addr_bytes[2], cache_addr_bytes[3] });

    var step = testStep(
        \\python3 - <<'EOF'
        \\import os, socket
        \\def get(host, port):
        \\    try: return socket.create_connection((host, int(port)), 3).recv(100).decode().strip()
        \\    except OSError as e: return "unreachable %s" % e
        \\print("by-name", get("db", os.environ["DB"]))
        \\print("localhost", get("localhost", os.environ["DB"]))
        \\print("loopback", get("127.0.0.1", os.environ["DB"]))
        \\print("relayed", get("localhost", os.environ["DB_PUBLISHED"]))
        \\if os.path.exists("/proc/net/if_inet6"): print("ipv6", get("::1", os.environ["DB"]))
        \\EOF
    );
    step.env = &.{
        .{ .name = "DB", .value = .{ .lit = try text(arena, db_port) } },
        .{ .name = "DB_PUBLISHED", .value = .{ .lit = try text(arena, db_published) } },
    };
    var job = testJob(&.{step});
    job.services = &.{
        .{
            .name = "db",
            .image = .{ .lit = "fixture/peer:1" },
            .cmd = &.{ .{ .lit = "python3" }, .{ .lit = "-u" }, .{ .lit = "-c" }, .{ .lit = peer_echo }, .{ .lit = try text(arena, db_port) }, .{ .lit = "db" } },
            // Published as itself and under another number, as `5432` and `15432:5432` are.
            .ports = &.{
                .{ .lit = try text(arena, db_port) },
                .{ .lit = try std.fmt.allocPrint(arena, "{d}:{d}", .{ db_published, db_port }) },
            },
            // Healthy only while its own connection to itself is its loopback's, as in a container.
            .options = .{ .lit = try peerCheck(arena, "127.0.0.1", db_port, "127.0.0.1") },
        },
        .{
            .name = "cache",
            .image = .{ .lit = "fixture/peer:1" },
            .cmd = &.{ .{ .lit = "python3" }, .{ .lit = "-u" }, .{ .lit = "-c" }, .{ .lit = peer_echo }, .{ .lit = try text(arena, cache_port) }, .{ .lit = "cache" } },
            // Healthy only once it reaches the other service by name, from its own address.
            .options = .{ .lit = try peerCheck(arena, "db", db_port, cache_addr) },
        },
    };
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    const want = try std.fmt.allocPrint(arena, "peer {s}", .{step_addr});
    try Backend.expectLines(r.text, &.{
        "db service is healthy.",
        "cache service is healthy.",
        try std.fmt.allocPrint(arena, "by-name {s}", .{want}),
        try std.fmt.allocPrint(arena, "localhost {s}", .{want}),
        try std.fmt.allocPrint(arena, "loopback {s}", .{want}),
        try std.fmt.allocPrint(arena, "relayed {s}", .{want}),
        "db saw 127.0.0.1",
        try std.fmt.allocPrint(arena, "db saw {s}", .{cache_addr}),
        try std.fmt.allocPrint(arena, "db saw {s}", .{step_addr}),
    });
    const has_ipv6 = if (std.Io.Dir.cwd().access(io, "/proc/net/if_inet6", .{})) |_| true else |_| false;
    if (has_ipv6) try Backend.expectLines(r.text, &.{try std.fmt.allocPrint(arena, "ipv6 {s}", .{want})});
}

test "native services start after the started hook, and not at all when it fails; the completed hook is last, a failed service or not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    const steps = @import("../steps.zig");
    const Kind = steps.ExtraKind;
    const Case = struct { hook: []const u8, options: []const u8 = "", want: []const Kind };
    for ([_]Case{
        .{ .hook = "true\n", .want = &.{ .started_hook, .initialize, .stop, .completed_hook } },
        .{ .hook = "false\n", .want = &.{ .started_hook, .completed_hook } },
        .{ .hook = "true\n", .options = "--health-cmd false --health-interval 1s --health-retries 1", .want = &.{ .started_hook, .initialize, .completed_hook } },
    }, 0..) |c, n| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg = try servicesConfig(arena, &tmp);
        try fixtureImage(arena, &tmp, &cfg, "fixture+idle:1", &.{ "sleep", "600" });
        try tmp.dir.writeFile(io, .{ .sub_path = "hook.sh", .data = c.hook });
        try tmp.dir.writeFile(io, .{ .sub_path = "end.sh", .data = "true\n" });
        var job = testJob(&.{testStep("true")});
        job.services = &.{.{ .name = "idle", .image = .{ .lit = "fixture/idle:1" }, .options = .{ .lit = c.options } }};
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: @import("../sink.zig").LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try steps.run(arena, io, .{
            .native = cfg,
            .gpa = std.testing.allocator,
            .hooks = .{
                .started = try tmp.dir.realPathFileAlloc(io, "hook.sh", arena),
                .completed = try tmp.dir.realPathFileAlloc(io, "end.sh", arena),
            },
        }, job, &log);
        errdefer std.debug.print("{s}\n", .{w.written()});
        try std.testing.expectEqual(n == 0, res.succeeded);
        try std.testing.expectEqual(c.want.len, res.extra.len);
        for (c.want, res.extra) |kind, e| try std.testing.expectEqual(kind, e.kind);
        try std.testing.expectEqual(steps.Outcome.success, res.extra[res.extra.len - 1].outcome);
    }
}

test "native services from a Gitea task: by name and on localhost, the task's own cmd, health check and teardown" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    const addr = "0.0.0.0";
    const web_port, const web_published = try freePorts(2);
    // The image's own command names the server "image-default"; the task's `cmd:` replaces it.
    try fixtureImage(arena, &tmp, &cfg, "fixture+web:1", &.{ "python3", "-u", "-c", greeter, addr, "1", "image-default" });
    const code = try std.mem.replaceOwned(u8, arena, greeter, "\n", "\n            ");
    const workflow = try std.fmt.allocPrint(arena,
        \\name: t
        \\jobs:
        \\  j:
        \\    runs-on: x
        \\    services:
        \\      web:
        \\        image: fixture/web:1
        \\        env:
        \\          GREETING: hello
        \\        ports:
        \\          - "{d}:{d}"
        \\        options: --health-cmd "python3 -c 'import socket; socket.create_connection((\"127.0.0.1\", {d}), 1)'" --health-interval 2s --health-retries 15
        \\        cmd:
        \\          - python3
        \\          - -u
        \\          - -c
        \\          - |
        \\            {s}
        \\          - "{s}"
        \\          - "{d}"
        \\          - gitea-cmd
        \\    steps:
        \\      - run: |
        \\          python3 - <<'EOF'
        \\          import os, socket
        \\          def get(host, port):
        \\              try: return socket.create_connection((host, int(port)), 3).recv(100).decode().strip()
        \\              except OSError as e: return "unreachable %s" % e
        \\          print("by-name", get("web", os.environ["WEB"]))
        \\          print("relayed", get("localhost", os.environ["WEB_PUBLISHED"]))
        \\          EOF
        \\        env:
        \\          WEB: "{d}"
        \\          WEB_PUBLISHED: ${{{{ job.services.web.ports['{d}'] }}}}
    , .{ web_published, web_port, web_port, code, addr, web_port, web_port, web_port });
    const task: @import("../gitea/task.zig").Task = .{
        .id = 9,
        .workflow = workflow,
        .context = try std.json.parseFromSliceLeaky(std.json.Value, arena,
            \\{"repository":"o/r","server_url":"http://127.0.0.1:1/","run_id":"9"}
        , .{}),
        .secrets = &.{},
        .vars = &.{},
        .needs = &.{},
    };
    var why: []const u8 = "";
    var job = (try @import("../gitea/job.zig").fromTask(arena, task, &why)).job;
    job.github.forge = .gitea;
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "Starting web service container",
        "web service is healthy.",
        "by-name hi from gitea-cmd",
        "relayed hi from gitea-cmd",
        "Stop and remove container: web",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "image-default") == null);
    try std.testing.expect(!reachable(.{ 127, 0, 0, 1 }, web_published));
}

test "native services: options carried out in the service's own sandbox: env, workdir, entrypoint, hostname, tmpfs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    // The image's own command never runs: `--entrypoint` drops it, as `docker create` does.
    try fixtureImage(arena, &tmp, &cfg, "fixture+opts:1", &.{ "python3", "-c", "print('the image cmd ran')" });
    var job = testJob(&.{testStep("echo the-step-ran")});
    job.services = &.{.{
        .name = "opts",
        .image = .{ .lit = "fixture/opts:1" },
        .env = &.{.{ .name = "GREETING", .value = .{ .lit = "from-env" } }},
        // Gitea's `cmd:`, the arguments of the entrypoint the option gives.
        .cmd = &.{
            .{ .lit = "-c" },
            .{ .lit = "echo \"opts env=$FROM_OPTION greeting=$GREETING cwd=$(pwd) " ++
                "host=$(cat /proc/sys/kernel/hostname) tmpfs=$(grep -c ' /scratch tmpfs ' /proc/mounts)\"; " ++
                "touch /scratch/started; exec sleep 600" },
        },
        // Ready once its script has written what it saw: its health check reads the tmpfs.
        .options = .{ .lit = "-e FROM_OPTION=1 -e GREETING=from-option --workdir /tmp --entrypoint sh " ++
            "--hostname svc-host --tmpfs /scratch:size=1m --name ignored -l team=ci " ++
            "--health-cmd 'test -e /scratch/started' --health-interval 1s --health-retries 60" },
    }};
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "opts service is healthy.",
        "the-step-ran",
        "Print service container logs: opts",
        // The service's `env:` over the option's `-e`, as GitHub's runner orders them.
        "opts env=1 greeting=from-env cwd=/tmp host=svc-host tmpfs=1",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "the image cmd ran") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "##[warning]") == null);
}

test "native services: a health check inherits no descriptor the runner was started with" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    try fixtureImage(arena, &tmp, &cfg, "fixture+fds:1", &.{ "sleep", "600" });
    // As a service manager or a wrapper script may leave one: a directory, open across exec.
    const linux = std.os.linux;
    try tmp.dir.createDirPath(io, "zr-leak-7315");
    const dir = try tmp.dir.realPathFileAlloc(io, "zr-leak-7315", arena);
    const rc = linux.open(try arena.dupeSentinel(u8, dir, 0), .{ .ACCMODE = .RDONLY, .DIRECTORY = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.TestUnexpectedResult;
    const fd = std.math.cast(linux.fd_t, rc) orelse return error.TestUnexpectedResult;
    defer _ = linux.close(fd);
    var job = testJob(&.{testStep("echo the-step-ran")});
    // Healthy only when its descriptors can be listed and none is the directory.
    job.services = &.{.{
        .name = "fds",
        .image = .{ .lit = "fixture/fds:1" },
        .options = .{ .lit = "--health-cmd 'ls -l /proc/self/fd > /tmp/fds && test -s /tmp/fds && " ++
            "! grep -q zr-leak-7315 /tmp/fds' --health-interval 1s --health-retries 3" },
    }};
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{ "fds service is healthy.", "the-step-ran" });
}

test "native services: setuid programs work as in Docker, reaching the job's root and no more; no-new-privileges, health checks and root steps keep the flag" {
    try Backend.requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try Backend.setuidProbe(arena, root);
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.binds, &.{try Backend.hostSecretBind(arena, root)} });
    // An entrypoint that starts as root and drops to the runner user, as postgres's does with
    // gosu, then runs sudo (railwayapp-templates/postgres-ssl's init-ssl.sh).
    try fixtureImage(arena, &tmp, &cfg, "fixture+suid:1", &.{ "sh", "/opt/setuid-probe.sh" });
    // Ready once the probe has run, and only while the health command itself has the flag: the
    // runner's process, not the image's.
    const ready = "--health-cmd 'test -e /tmp/probed && grep -qE \"^NoNewPrivs:[[:space:]]+1\" " ++
        "/proc/self/status' --health-interval 1s --health-retries 60";
    var job = testJob(&.{testStep("echo step-nnp=$(sed -n 's/^NoNewPrivs:[[:space:]]*//p' /proc/self/status)")});
    job.services = &.{
        .{
            .name = "suid",
            .image = .{ .lit = "fixture/suid:1" },
            .env = &.{ .{ .name = "NAME", .value = .{ .lit = "suid" } }, .{ .name = "HOLD", .value = .{ .lit = "1" } } },
            .options = .{ .lit = ready },
        },
        .{
            .name = "nnp",
            .image = .{ .lit = "fixture/suid:1" },
            .env = &.{ .{ .name = "NAME", .value = .{ .lit = "nnp" } }, .{ .name = "HOLD", .value = .{ .lit = "1" } } },
            .options = .{ .lit = "--security-opt no-new-privileges:true " ++ ready },
        },
    };
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "suid service is healthy.",
        "nnp service is healthy.",
        // A step as the job's root keeps the flag, as before.
        "step-nnp=1",
        "Print service container logs: suid",
        // Dropped to the runner user, without the flag: its sudo is the job's root, with
        // Docker's capabilities and the seccomp filter still on it...
        "suid as=1001 nnp=0",
        "suid sudo-uid=0",
        try std.fmt.allocPrint(arena, "suid sudo-status CapEff:{x:0>16} NoNewPrivs:0 Seccomp:2", .{sandbox.docker_caps}),
        // ...which is nobody on the host, mounts nothing, and is refused what the filter refuses.
        "suid host-file-refused",
        "suid mount-refused",
        "suid unshare-refused",
        "Print service container logs: nnp",
        // Asked for, the flag: sudo gains nothing.
        "nnp as=1001 nnp=1",
        "nnp sudo-uid=refused",
    });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "host-file-read") == null);
}

test "native services: an option or volume a service cannot have fails the job, by name, never ignored" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    try fixtureImage(arena, &tmp, &cfg, "fixture+db:1", &.{ "python3", "-c", "print(1)" });
    var job = testJob(&.{testStep("echo the-step-ran")});
    var svc: job_mod.Service = .{ .name = "db", .image = .{ .lit = "fixture/db:1" } };
    // Literal: decided before the job runs, so it fails in "Set up job".
    svc.options = .{ .lit = "--health-cmd true --memory 1g" };
    job.services = &.{svc};
    try std.testing.expectEqualStrings("the service `db`'s option `--memory` is not carried out for a " ++
        "service natively: a job's services share one cgroup, under the job's limits", Backend.unsupported(io, job, .{ .step_user = .root }, cfg).?);
    svc.options = null;
    svc.volumes = &.{.{ .lit = "pgdata:/var/lib/postgresql/data" }};
    job.services = &.{svc};
    try std.testing.expect(std.mem.indexOf(u8, Backend.unsupported(io, job, .{ .step_user = .root }, cfg).?, "the service `db`'s volume `pgdata:/var/lib/postgresql/data` is a named volume") != null);
    // From an expression: decided when the service starts, failing "Initialize containers".
    svc.volumes = &.{};
    svc.options = .{ .expr = "'--add-host other:10.0.0.1'" };
    job.services = &.{svc};
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(!r.res.succeeded);
    try Backend.expectLines(r.text, &.{"Unsupported options for service 'db': the service `db`'s option " ++
        "`--add-host` is not carried out for a service natively: a job's services share its hosts file"});
    try std.testing.expect(std.mem.indexOf(u8, r.text, "the-step-ran") == null);
}

test "native services: a cmd that does not evaluate fails the service, it does not start with an empty argument" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    try fixtureImage(arena, &tmp, &cfg, "fixture+web:1", &.{ "python3", "-c", "print(1)" });
    var job = testJob(&.{testStep("echo the-step-ran")});
    job.services = &.{.{
        .name = "web",
        .image = .{ .lit = "fixture/web:1" },
        .cmd = &.{ .{ .lit = "python3" }, .{ .expr = "nosuchfunction(1)" } },
    }};
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(!r.res.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Could not evaluate the cmd of service 'web'") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "the-step-ran") == null);
}

test "native services: an image given by an expression is the matrix leg's, evaluated when the service starts" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    // Two images; the matrix leg picks one, as `image: postgres:${{ matrix.pg }}` does.
    try fixtureImage(arena, &tmp, &cfg, "fixture+db16:1", &.{ "python3", "-c", "import time; time.sleep(600)" });
    try fixtureImage(arena, &tmp, &cfg, "fixture+db17:1", &.{ "python3", "-c", "import time; time.sleep(600)" });
    var job = testJob(&.{testStep("echo the-step-ran")});
    job.context_data = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"matrix":{"t":2,"d":[{"k":"pg","v":"17"}]}}
    , .{});
    var svc: job_mod.Service = .{ .name = "db", .image = .{ .expr = "format('fixture/db{0}:1', matrix.pg)" } };
    svc.options = .{ .lit = "--health-cmd true --health-interval 1s" };
    job.services = &.{svc};
    try std.testing.expect(Backend.unsupported(io, job, .{ .step_user = .root }, cfg) == null);
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try Backend.expectLines(r.text, &.{ "Image: fixture/db17:1", "the-step-ran" });
    try std.testing.expect(std.mem.indexOf(u8, r.text, "fixture/db16") == null);

    // One that evaluates to nothing fails "Initialize containers", naming the service.
    job.services = &.{.{ .name = "db", .image = .{ .expr = "matrix.missing" } }};
    const empty = try Backend.runNativeJob(arena, cfg, job, .root);
    errdefer std.debug.print("{s}\n", .{empty.text});
    try std.testing.expect(!empty.res.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, empty.text, "The service 'db' has no image") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty.text, "the-step-ran") == null);
}

test "native services: a service has no docker.sock, whether or not the job has a Docker API, and no layer holds one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    cfg.docker_api = true;
    const addr = "0.0.0.0";
    const web_port, const web_published, _ = try freePorts(3);
    const web = try std.fmt.allocPrint(arena, "{d}", .{web_port});
    const py: []const []const u8 = &.{ "python3", "-u", "-c", greeter, addr };
    try fixtureImage(arena, &tmp, &cfg, "fixture+web:1", try std.mem.concat(arena, []const u8, &.{
        py, &.{ web, "web" },
    }));
    var job = testJob(&.{testStep("curl -sS --max-time 10 --unix-socket /var/run/docker.sock http://localhost/_ping; echo; " ++
        "test -S /var/run/docker.sock && echo step-has-socket")});
    job.services = &.{.{
        .name = "web",
        .image = .{ .lit = "fixture/web:1" },
        .ports = &.{.{ .lit = try std.fmt.allocPrint(arena, "{d}:{d}", .{ web_published, web_port }) }},
        // Healthy only while neither path is there: the service's root is the image's, not the steps'.
        .options = .{ .lit = "--health-cmd \"sh -c '[ ! -e /var/run/docker.sock ] && [ ! -e /run/docker.sock ]'\" " ++
            "--health-interval 2s --health-retries 15" },
    }};
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{ "web service is healthy.", "OK", "step-has-socket" });
    // No layer of the store, which is every one a step or service published, holds the file.
    const layers_path = try std.fmt.allocPrint(arena, "{s}/layers", .{cfg.store});
    var layers = std.Io.Dir.cwd().openDir(io, layers_path, .{ .iterate = true }) catch return;
    defer layers.close(io);
    var walker = try layers.walk(arena);
    while (try walker.next(io)) |e| {
        if (std.mem.endsWith(u8, e.path, "docker.sock")) {
            std.debug.print("ERROR a layer holds {s}\n", .{e.path});
            return error.TestUnexpectedResult;
        }
    }
}

test "native services: one unhealthy, or one that ends first, fails the job before its steps" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    try fixtureImage(arena, &tmp, &cfg, "fixture+sleeper:1", &.{ "sleep", "600" });
    try fixtureImage(arena, &tmp, &cfg, "fixture+quitter:1", &.{
        "sh", "-c", "echo giving up on purpose; exit 3",
    });
    const Case = struct { svc: job_mod.Service, expect: []const []const u8 };
    const cases = [_]Case{
        .{
            .svc = .{
                .name = "sick",
                .image = .{ .lit = "fixture/sleeper:1" },
                .options = .{ .lit = "--health-cmd false --health-interval 100ms " ++
                    "--health-retries 2" },
            },
            .expect = &.{"Failed to initialize, sick service is unhealthy: its health check " ++
                "failed 2 times in a row."},
        },
        .{
            .svc = .{
                .name = "quitter",
                .image = .{ .lit = "fixture/quitter:1" },
                .ports = &.{.{ .lit = "47999" }},
            },
            .expect = &.{
                "Failed to initialize, quitter service ended before it was ready, with exit " ++
                    "code 3.",
                "giving up on purpose",
            },
        },
    };
    for (cases) |c| {
        var job = testJob(&.{testStep("echo the step ran")});
        job.services = &.{c.svc};
        const r = try Backend.runNativeJob(arena, cfg, job, .root);
        try std.testing.expect(!r.res.succeeded);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "the step ran") == null);
        try Backend.expectLines(r.text, c.expect);
    }
}

/// A service whose readiness passes during its first second and then goes away, as postgres's
/// entrypoint runs a temporary server on its Unix socket and stops it before the real one
/// listens: ready early, not ready, then ready and listening on its port for good.
const restarter =
    \\import os, socket, sys, time
    \\addr, port = sys.argv[1], int(sys.argv[2])
    \\open("/tmp/up", "w").close()
    \\print("init server up", flush=True)
    \\time.sleep(1)
    \\os.remove("/tmp/up")
    \\print("init server stopped", flush=True)
    \\time.sleep(0.3)
    \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    \\s.bind((addr, port)); s.listen()
    \\open("/tmp/up", "w").close()
    \\print("real server up", flush=True)
    \\while True:
    \\    c, _ = s.accept(); c.sendall(b"hi from the real server\n"); c.close()
;

/// A health check that fails its first `n` times and passes after: it counts its runs in the
/// service's own /tmp.
fn failsFirst(arena: Allocator, n: u32) ![]const u8 {
    return std.fmt.allocPrint(arena, "--health-cmd 'n=$(cat /tmp/n 2>/dev/null || echo 0); " ++
        "echo $((n+1)) > /tmp/n; [ $n -ge {d} ]'", .{n});
}

test "native services: health checks as Docker runs them: not before the interval, the start period's failures uncounted, retries honoured" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    const addr = "0.0.0.0";
    const port = try freePort();
    const port_text = try std.fmt.allocPrint(arena, "{d}", .{port});
    try fixtureImage(arena, &tmp, &cfg, "fixture+restarter:1", &.{
        "python3", "-u", "-c", restarter, addr, port_text,
    });
    try fixtureImage(arena, &tmp, &cfg, "fixture+sleeper:1", &.{ "sleep", "600" });

    // Its check passes at once, but the first one runs an interval after the start, when the
    // early server is long gone: the step finds the real one.
    {
        var step = testStep(
            \\python3 - <<'EOF'
            \\import os, socket
            \\try: print("got:", socket.create_connection(("db", int(os.environ["PORT"])), 3).recv(100).decode().strip())
            \\except OSError as e: print("got", "nothing:", e)
            \\EOF
        );
        step.env = &.{.{ .name = "PORT", .value = .{ .lit = port_text } }};
        var job = testJob(&.{step});
        job.services = &.{.{
            .name = "db",
            .image = .{ .lit = "fixture/restarter:1" },
            .options = .{ .lit = "--health-cmd 'test -e /tmp/up' --health-interval 3s " ++
                "--health-timeout 1s --health-retries 5" },
        }};
        const r = try Backend.runNativeJob(arena, cfg, job, .root);
        errdefer std.debug.print("{s}\n", .{r.text});
        try std.testing.expect(r.res.succeeded);
        try Backend.expectLines(r.text, &.{
            "db service is healthy.",
            "got: hi from the real server",
            "Print service container logs: db",
            "init server up",
            "init server stopped",
            "real server up",
        });
        try std.testing.expect(std.mem.indexOf(u8, r.text, "got nothing") == null);
    }

    const Case = struct { options: []const u8, ok: bool, expect: []const u8 };
    const cases = [_]Case{
        // Three failures in the start period, at its interval, and none counted: one retry
        // would have made it unhealthy, and the hour-long interval would never have come.
        .{
            .options = try std.mem.concat(arena, u8, &.{ try failsFirst(arena, 3), " --health-retries 1 " ++
                "--health-interval 1h --health-start-period 1h --health-start-interval 100ms" }),
            .ok = true,
            .expect = "db service is healthy.",
        },
        // Two failures, then a pass: within three retries, healthy; with two, unhealthy.
        .{
            .options = try std.mem.concat(arena, u8, &.{ try failsFirst(arena, 2), " --health-retries 3 " ++
                "--health-interval 100ms" }),
            .ok = true,
            .expect = "db service is healthy.",
        },
        .{
            .options = try std.mem.concat(arena, u8, &.{ try failsFirst(arena, 2), " --health-retries 2 " ++
                "--health-interval 100ms" }),
            .ok = false,
            .expect = "Failed to initialize, db service is unhealthy: its health check failed 2 " ++
                "times in a row.",
        },
        // No health check and no ports: running is ready, as Docker has it.
        .{ .options = "", .ok = true, .expect = "db service is healthy." },
    };
    for (cases) |c| {
        var job = testJob(&.{testStep("echo the step ran")});
        job.services = &.{.{
            .name = "db",
            .image = .{ .lit = "fixture/sleeper:1" },
            .options = if (c.options.len > 0) .{ .lit = c.options } else null,
        }};
        const r = try Backend.runNativeJob(arena, cfg, job, .root);
        errdefer std.debug.print("{s}\n", .{r.text});
        try std.testing.expectEqual(c.ok, r.res.succeeded);
        try std.testing.expectEqual(c.ok, std.mem.indexOf(u8, r.text, "the step ran") != null);
        try Backend.expectLines(r.text, &.{c.expect});
    }
}

test "native services: the host and other jobs cannot reach a job's services (root runner)" {
    try Backend.requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    const port: u16 = 47321;
    try fixtureImage(arena, &tmp, &cfg, "fixture+db:1", &.{
        "python3", "-u", "-c", greeter, "0.0.0.0", "47321", "db",
    });
    var job = testJob(&.{testStep("python3 -c 'import socket; " ++
        "print(socket.create_connection((\"db\", 47321), 3).recv(100).decode())'; sleep 6")});
    job.services = &.{.{
        .name = "db",
        .image = .{ .lit = "fixture/db:1" },
        .ports = &.{.{ .lit = "47321" }},
    }};
    // The job in a task of its own, while this one knocks from the host on every address a
    // job of the first slots may have, and on the bridge's.
    const Run = struct {
        fn one(
            arena_: Allocator,
            cfg_: Backend.Config,
            job_: job_mod.Job,
            out: *[]const u8,
            ok: *bool,
        ) void {
            const r = Backend.runNativeJob(arena_, cfg_, job_, .root) catch {
                ok.* = false;
                return;
            };
            out.* = r.text;
            ok.* = r.res.succeeded;
        }
    };
    var text: []const u8 = "";
    var ok = false;
    var job_arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer job_arena.deinit();
    var task = try io.concurrent(Run.one, .{ job_arena.allocator(), cfg, job, &text, &ok });
    // Once the service is up (it is ready within a second here), a few rounds; a dropped
    // connection takes its whole timeout.
    io.sleep(.fromMilliseconds(1500), .awake) catch {};
    var reached = false;
    for (0..3) |_| for (0..4) |slot| {
        reached = reached or reachable(cfg.subnet.jobAddress(@intCast(slot)), port);
    };
    task.await(io);
    if (!ok) std.debug.print("{s}\n", .{text});
    try std.testing.expect(ok);
    try Backend.expectLines(text, &.{"hi from db"});
    try std.testing.expect(!reached);
}

test "native services: postgres and redis from real images (ZIG_RUNNER_SERVICE_IMAGES), as root and rootless" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var env = try std.testing.environ.createMap(arena);
    const dir = env.get("ZIG_RUNNER_SERVICE_IMAGES") orelse return error.SkipZigTest;
    // Their entrypoints change to their own users (gosu, su-exec), which needs a job's range of
    // ids: a root runner's slot's, or a rootless job's own (`servicesConfig`). Rootless, the
    // images are unpacked as the user (native-service-images.sh's `rootless`), as a rootless
    // runner's pull unpacks them.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try servicesConfig(arena, &tmp);
    cfg.images = dir;
    // The tags are the ones native-service-images.sh filed, so a bump there (by hand) needs no
    // edit here.
    const postgres = try storedTag(arena, dir, "postgres");
    const redis = try storedTag(arena, dir, "redis");
    const check =
        \\python3 - <<'EOF'
        \\import socket, struct
        \\def pg(host, port):
        \\    s = socket.create_connection((host, port), 5)
        \\    s.sendall(struct.pack("!ii", 8, 80877103))
        \\    return "postgres answers" if s.recv(1) in (b"N", b"S") else "postgres?"
        \\def redis(host, port):
        \\    s = socket.create_connection((host, port), 5)
        \\    s.sendall(b"PING\r\n")
        \\    return s.recv(16).decode().strip()
        \\def exactly(s, n):
        \\    b = b""
        \\    while len(b) < n:
        \\        got = s.recv(n - len(b))
        \\        if not got: break
        \\        b += got
        \\    return b
        \\def pg_auth(host, port):
        \\    s = socket.create_connection((host, port), 5)
        \\    body = struct.pack("!i", 196608) + b"user\0postgres\0database\0postgres\0\0"
        \\    s.sendall(struct.pack("!i", len(body) + 4) + body)
        \\    kind = exactly(s, 1)
        \\    if kind != b"R": return "an answer of kind %r" % kind
        \\    code = struct.unpack("!ii", exactly(s, 8))[1]
        \\    return "no password (trust)" if code == 0 else "a password (method %d)" % code
        \\print("pg by name:", pg("postgres", 5432))
        \\print("pg on localhost:", pg("localhost", 5432))
        \\print("pg by name asks for", pg_auth("postgres", 5432))
        \\print("pg on localhost asks for", pg_auth("localhost", 5432))
        \\print("redis by name:", redis("redis", 6379))
        \\print("redis relayed:", redis("localhost", 16379))
        \\EOF
    ;
    var job = testJob(&.{testStep(check)});
    job.services = &.{
        .{
            .name = "postgres",
            .image = .{ .lit = postgres },
            .env = &.{.{ .name = "POSTGRES_PASSWORD", .value = .{ .lit = "postgres" } }},
            .ports = &.{.{ .lit = "5432:5432" }},
            // Over TCP: the entrypoint's first, set-up server listens on its socket alone. Its
            // own connection is its loopback's, which the image's pg_hba.conf trusts: no
            // password (#901).
            .options = .{ .lit = "--health-cmd \"pg_isready -h 127.0.0.1 && psql -h 127.0.0.1 -U postgres -tAc 'select 1'\" " ++
                "--health-interval 10s --health-timeout 5s --health-retries 5" },
        },
        .{
            .name = "redis",
            .image = .{ .lit = redis },
            .ports = &.{.{ .lit = "16379:6379" }},
            .options = .{ .lit = "--health-cmd \"redis-cli ping\" --health-interval 10s " ++
                "--health-timeout 5s --health-retries 5" },
        },
    };
    const r = try Backend.runNativeJob(arena, cfg, job, .root);
    if (!r.res.succeeded) {
        std.debug.print("{s}\n", .{r.text});
        return error.TestUnexpectedResult;
    }
    try Backend.expectLines(r.text, &.{
        "postgres service is healthy.",
        "redis service is healthy.",
        "pg by name: postgres answers",
        "pg on localhost: postgres answers",
        // Steps come from the job's address, which the image's `host all all all` rule covers,
        // as on Docker: a password is asked for (#901).
        "pg by name asks for a password",
        "pg on localhost asks for a password",
        "redis by name: +PONG",
        "redis relayed: +PONG",
        "database system is ready to accept connections",
        "Ready to accept connections",
    });
    for (r.res.extra) |e| if (e.kind == .initialize) std.debug.print("native services: " ++
        "Initialize containers took {d} ms ({s}, {s})\n", .{
        e.completed_ms - e.started_ms, postgres, redis,
    });
}

/// The one image `name:<tag>` in the test's image directory, as native-service-images.sh files it.
fn storedTag(arena: std.mem.Allocator, dir_path: []const u8, name: []const u8) ![]const u8 {
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    const prefix = try std.fmt.allocPrint(arena, "{s}:", .{name});
    var found: ?[]const u8 = null;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, prefix)) continue;
        if (found != null) {
            std.debug.print("native services: more than one {s} image in {s}\n", .{ name, dir_path });
            return error.TestUnexpectedResult;
        }
        found = try arena.dupe(u8, e.name);
    }
    return found orelse {
        std.debug.print("native services: no {s} image in {s}\n", .{ name, dir_path });
        return error.TestUnexpectedResult;
    };
}

test "native services: the image directory's one tag of a name is the test's" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "postgres:19-alpine/rootfs");
    try tmp.dir.createDirPath(io, "redis:8-alpine/rootfs");
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a.allocator());
    try std.testing.expectEqualStrings("postgres:19-alpine", try storedTag(a.allocator(), path, "postgres"));
    try std.testing.expectEqualStrings("redis:8-alpine", try storedTag(a.allocator(), path, "redis"));
    try std.testing.expectError(error.TestUnexpectedResult, storedTag(a.allocator(), path, "mysql"));
}
