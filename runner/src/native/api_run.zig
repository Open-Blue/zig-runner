//! `docker run` through the job's Docker API (`docker_api.zig`, #448): the API's
//! `Runner`, which starts the job's containers, pulls their images, and pushes the job's images
//! (`docker push`: `Runs.push`).
//!
//! A container is a sandbox of the job's, as a service is (`services.zig`): a fresh overlay on its
//! image's layers (`C<n>/U` in the job's directory, kept until it is removed, so a container
//! started again finds what it left), the job's ids, Docker's capabilities and the seccomp filter,
//! the job's network namespace, its processes in the job's cgroup (with the services, held to the
//! job's limits), its first process PID 1 of its own namespace. It has no Docker socket, as a
//! build's RUN has none, and none of the job's cache volumes; its binds (`-v SRC:DST`) are the asking
//! step's own paths (`stepbind.zig`), its volumes directories of the job's (`api_volumes.zig`).
//! Nothing in it is more than a step could have.
//!
//! It runs on a thread of its own (`Run.main`), for as long as it runs: past the step that started
//! it (`docker run -d`), to the job's end at most, when the API's stop kills it
//! (`docker_containers.Table.stopAll`). Its stdout is the helper's (`sandbox.run`), its stderr a
//! FIFO the helper opens for it (`sandbox.Spec.Docker`), read by a second thread (`Run.readStderr`),
//! so `docker logs` and `docker run` give them apart, as Docker does.
//!
//! What a start or a pull needs of the Backend it takes through the builds' gate
//! (`api_build.Builds`): only while the job thread waits on a step's sandbox, which is when a client
//! can ask, and one at a time with builds. The container's run then uses nothing of the Backend's
//! but what it was given at its start.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Backend = @import("Backend.zig");
const sandbox = @import("sandbox.zig");
const images = @import("images.zig");
const registry = @import("oci/registry.zig");
const oci_push = @import("oci/push.zig");
const docker_api = @import("docker_api.zig");
const docker_containers = @import("docker_containers.zig");
const forward = @import("forward.zig");
const api_build = @import("api_build.zig");
const stepbind = @import("stepbind.zig");
const container_exec = @import("container_exec.zig");
const devices = @import("devices.zig");
const api_volumes = @import("api_volumes.zig");
const api_health = @import("api_health.zig");
const logfmt = @import("../logfmt.zig");

const ended_step = "the step that asked for this has ended";

pub const Runs = struct {
    gpa: Allocator,
    io: std.Io,
    /// The gate onto the Backend (`api_build.Builds`), shared with the builds.
    gate: *api_build.Builds,

    pub fn runner(x: *Runs) docker_api.Runner {
        return .{ .ptr = x, .stopping = &x.gate.stopping, .pullFn = pull, .startFn = start, .pushFn = push, .loginFn = login, .layoutFn = layout, .bindFn = bind };
    }

    /// `docker run -v SRC:DST`: SRC cloned from the step that asked (`caller`), once it is found to be
    /// one of this job's (`stepbind.inJob`: on a root runner its user namespace maps the job's
    /// root, on a rootless one it is below the job's, and it is in the job's cgroup when the job
    /// has one). Through the gate, as a start is: only while a step runs, which is when one asks.
    fn bind(ptr: *anyopaque, a: Allocator, caller: stepbind.Caller, b: docker_containers.Bind) anyerror!stepbind.Clone {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const be = x.gate.enter() orelse return .{ .refused = .{ .status = 500, .message = ended_step } };
        defer x.gate.leave();
        const job: stepbind.Job = .{
            .id_base = if (be.how.userns == .mapped) be.idBase() else null,
            .userns_ino = if (be.join) |j| j.userns_ino else null,
            .cgroup_dir = if (be.job_cgroup) |j| j.dir else null,
        };
        return stepbind.clone(a, caller, job, .{ .path = b.src, .read_only = b.read_only, .make = b.make });
    }

    /// `docker pull`: the image fetched into the store, or found there, as a service's is
    /// (`Backend.pullImage`), and indexed as one image of one layer, its filesystem.
    fn pull(ptr: *anyopaque, a: Allocator, ref: []const u8, auth: ?docker_api.Auth, progress: docker_api.Progress) anyerror!docker_api.Built {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const b = x.gate.enter() orelse return .{ .failed = ended_step };
        defer x.gate.leave();
        x.gate.one.lockUncancelable(x.io);
        defer x.gate.one.unlock(x.io);
        if (!x.gate.isOpen()) return .{ .failed = ended_step };
        const creds: ?registry.Credentials = if (auth) |au| .{ .username = au.username, .password = au.password } else null;
        var why: []const u8 = "";
        const img = b.pullImage(ref, creds, &why) catch |e| {
            if (e == error.Canceled) return e;
            return .{ .failed = try std.fmt.allocPrint(a, "pulling {s}: {s}", .{ ref, if (why.len > 0) why else @errorName(e) }) };
        };
        if (img.digest) |d| progress.say(try std.fmt.allocPrint(a, "Digest: {s}\n", .{d}));
        // Its own name is where its blobs came from: a push of it mounts them from there.
        return .{ .image = try api_build.imageOf(a, &.{img.rootfs}, img, ref, realMs()) };
    }

    /// `docker push`: the image's layers made OCI blobs in the image store, or taken from there,
    /// and sent with its config and manifest (`oci/push.zig`). Through the gate, so it runs only
    /// while a step does, and the job's locks on the image's layers are held throughout; but not
    /// one at a time with builds and starts: it reads only layers, which nothing changes once they
    /// are published, and the image store, whose blobs it holds against an eviction itself.
    fn push(ptr: *anyopaque, a: Allocator, req: docker_api.PushRequest) anyerror!docker_api.Pushed {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const b = x.gate.enter() orelse return .{ .failed = ended_step };
        defer x.gate.leave();
        // The push is made from the runner's network. A root runner's jobs have one of their own,
        // where loopback is the job's (a registry in its `services:` on `localhost`, which the
        // runner does not reach), and link-local is closed to them (cloud metadata, `net.zig`):
        // the push goes to neither, whatever name or redirect leads there.
        const own_network = b.how.userns == .mapped;
        var why: []const u8 = "";
        const pushed = oci_push.push(a, x.gpa, x.io, .{ .root = b.store_cfg.root }, .{
            .lowers = req.image.lowers,
            .config = req.image.config,
            .created_ms = req.image.created_ms,
            .provenance = req.image.provenance,
        }, .{
            .target = req.target,
            .creds = req.creds,
            .base = if (req.image.base.len > 0) req.image.base else null,
            .ids = b.ids(),
            .deny = if (own_network) .local else .none,
            .progress = req.progress,
        }, &why) catch |e| {
            if (e == error.Canceled) return e;
            if (e == error.AddressRefused) return .{ .failed = try std.fmt.allocPrint(a, "not " ++
                "supported by zig-runner yet: {s}; this job has a network of its own, and the " ++
                "runner pushes from the host's, where such an address is not the job's", .{why}) };
            if (why.len == 0) why = try std.fmt.allocPrint(a, "pushing {s}: {t}", .{ req.target, e });
            return .{ .failed = why };
        };
        return .{ .pushed = pushed };
    }

    /// `docker login`: from the runner's network, so to no address a push would not go to.
    fn login(ptr: *anyopaque, a: Allocator, req: docker_api.LoginRequest) anyerror!docker_api.Login {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const b = x.gate.enter() orelse return .{ .failed = ended_step };
        defer x.gate.leave();
        var c: registry.Client = .{
            .arena = a,
            .io = x.io,
            .ref = req.server,
            .creds = req.creds,
            .deny = if (b.how.userns == .mapped) .local else .none,
        };
        c.login() catch |e| return switch (e) {
            error.Canceled, error.OutOfMemory => e,
            error.Unauthorized => .{ .refused = c.why },
            error.AddressRefused => .{ .unsupported = try std.fmt.allocPrint(a, "not supported by " ++
                "zig-runner yet: {s}; this job has a network of its own, and the runner signs in " ++
                "from the host's", .{c.why}) },
            else => .{ .failed = if (c.why.len > 0) c.why else try std.fmt.allocPrint(a, "{f}: {t}", .{ c.ref, e }) },
        };
        return .ok;
    }

    /// BuildKit's `oci` and `docker` exporters (`docker buildx build --load` on buildx's
    /// docker-container driver): the image as an OCI layout, its blobs the ones a push sends, made
    /// in the image store or taken from there. Through the gate, as a push is.
    fn layout(ptr: *anyopaque, a: Allocator, req: docker_api.LayoutRequest) anyerror!docker_api.Laid {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const b = x.gate.enter() orelse return .{ .failed = ended_step };
        defer x.gate.leave();
        var why: []const u8 = "";
        const l = oci_push.layout(a, x.gpa, x.io, .{ .root = b.store_cfg.root }, .{
            .lowers = req.image.lowers,
            .config = req.image.config,
            .created_ms = req.image.created_ms,
        }, .{ .names = req.names, .ids = b.ids(), .docker = req.docker }, &why) catch |e| {
            if (e == error.Canceled) return e;
            return .{ .failed = if (why.len > 0) why else try std.fmt.allocPrint(a, "the image's layout: {t}", .{e}) };
        };
        return .{ .laid = l };
    }

    /// `docker start`: the container's sandbox set up from what the Backend has now, and run on a
    /// thread of its own. Returns once its helper has its lifeline, so a `docker kill` from then on
    /// reaches it.
    fn start(ptr: *anyopaque, a: Allocator, table: *docker_containers.Table, c: *docker_containers.Container) anyerror!?[]const u8 {
        const x: *Runs = @ptrCast(@alignCast(ptr));
        const b = x.gate.enter() orelse return ended_step;
        defer x.gate.leave();
        x.gate.one.lockUncancelable(x.io);
        defer x.gate.one.unlock(x.io);
        if (!x.gate.isOpen()) return ended_step;
        return x.startIn(b, a, table, c);
    }

    /// The relay of a container's ports published under another number (`forward.zig`, as a
    /// service's are when it shares the job's network): listening on the job's loopback, as the
    /// job's `nobody` in the job's cgroup, connecting each client to the container's port there.
    /// None when no port is published under another number.
    fn relayPorts(x: *Runs, b: *Backend, ra: Allocator, ports: []const docker_containers.Port) !union(enum) {
        none,
        relay: forward.Running,
        failed: []const u8,
    } {
        var maps: std.ArrayList(forward.Spec.Map) = .empty;
        for (ports) |p| if (p.relayed()) try maps.append(ra, .{ .host = p.host, .container = p.container });
        if (maps.items.len == 0) return .none;
        var why: []const u8 = "";
        const rel = forward.start(ra, x.io, b.self_exe, .{
            .netns = try b.networkPath(),
            .join = b.join,
            .id = if (b.how.userns == .mapped) b.idBase() + nobody else if (b.join != null) nobody else null,
            .cgroup = if (b.job_cgroup) |j| j.servicesDir() else null,
            .ports = maps.items,
        }, &why) catch |e| {
            if (e == error.OutOfMemory) return e;
            return .{ .failed = if (why.len > 0) why else "the port relay could not start" };
        };
        return .{ .relay = rel };
    }

    fn startIn(x: *Runs, b: *Backend, a: Allocator, table: *docker_containers.Table, c: *docker_containers.Container) !?[]const u8 {
        const cfg = c.config;
        if (cfg.argv.len == 0) return "no command specified";
        const passwd = textInLayers(a, cfg.lowers, "/etc/passwd");
        const group = textInLayers(a, cfg.lowers, "/etc/group");
        const ids = images.userIds(cfg.user, passwd, group) orelse
            return try std.fmt.allocPrint(a, "unable to find user {s}: no matching entries in passwd file", .{cfg.user});
        if (ids.uid == std.math.maxInt(u32) or ids.gid == std.math.maxInt(u32))
            return try std.fmt.allocPrint(a, "unable to find user {s}: 4294967295 is no valid id", .{cfg.user});
        if (b.how.userns != .mapped and (ids.uid != 0 or ids.gid != 0))
            return try std.fmt.allocPrint(a, "not supported by zig-runner yet: a container as the user {s} on a " ++
                "rootless runner, whose jobs have one id (root)", .{cfg.user});
        const netns = b.networkPath() catch return b.net_why orelse "the job's network could not be made";

        const run = try x.gpa.create(Run);
        run.* = .{ .runs = x, .table = table, .c = c, .arena = .init(x.gpa) };
        // Freed here unless the table was given it (`table.started`), however this returns.
        var given = false;
        defer if (!given) run.free();
        const ra = run.arena.allocator();
        const cwd = std.Io.Dir.cwd();
        const rel = try std.fmt.allocPrint(ra, "C{d}", .{c.n});
        for ([_][]const u8{ "U", "W", "M" }) |d|
            try cwd.createDirPath(x.io, try std.fmt.allocPrint(ra, "{s}/{s}/{s}", .{ b.dir, rel, d }));
        // Each layer through a link of the container's own, so its path (which may hold a `:`,
        // overlay's separator) never reaches overlay's options.
        const lowers = try ra.alloc([]const u8, cfg.lowers.len);
        for (cfg.lowers, lowers, 0..) |l, *o, k| {
            o.* = try std.fmt.allocPrint(ra, "{s}/I{d}", .{ rel, k });
            const link = try std.fmt.allocPrint(ra, "{s}/{s}", .{ b.dir, o.* });
            cwd.deleteFile(x.io, link) catch |e| if (e != error.FileNotFound) return e;
            try cwd.symLink(x.io, l, link, .{ .is_directory = true });
        }
        // The layer's root is the overlay's `/`: the job's root's, as for a step's.
        if (b.how.userns == .mapped) {
            const p = try ra.dupeSentinel(u8, try std.fmt.allocPrint(ra, "{s}/{s}/U", .{ b.dir, rel }), 0);
            _ = linux.chown(p, b.idBase(), b.idBase());
            _ = linux.chmod(p, 0o755);
        }
        // Its binds, each cloned again for this start (`stepbind.again`).
        run.mounts = try ra.alloc(linux.fd_t, cfg.trees.len);
        @memset(run.mounts, -1);
        var held = false;
        for (cfg.trees, cfg.binds, run.mounts) |tree, bd, *m| {
            const got = try stepbind.again(ra, tree, bd.src) orelse {
                // A kernel before 6.15: the create's own mount, moved into this start's sandbox.
                if (c.binds_moved) return "not supported by zig-runner yet: starting a container with " ++
                    "bind mounts again on this kernel (Linux 6.15 clones them for each start)";
                held = true;
                const rc = linux.dup(tree.mount);
                if (linux.errno(rc) != .SUCCESS) return "the container's bind mount could not be held";
                m.* = std.math.cast(linux.fd_t, rc) orelse return "the container's bind mount could not be held";
                continue;
            };
            switch (got) {
                .tree => |t| m.* = t.mount,
                .refused => |why| return try a.dupe(u8, why.message),
            }
        }
        if (held) c.binds_moved = true;
        const volumes = try ra.alloc(sandbox.Spec.Bind, cfg.volumes.len);
        for (cfg.volumes, volumes) |v, *o| {
            const vol = table.volumeDir(v.volume) orelse return try std.fmt.allocPrint(a, "get {s}: no such volume", .{v.volume});
            if (!vol.used) {
                api_volumes.prepare(x.gpa, x.io, vol.dir, .{
                    .layers = if (v.nocopy) &.{} else cfg.lowers,
                    .opaque_xattr = b.opaqueXattr(),
                    .at = v.dst,
                    .id_base = if (b.how.userns == .mapped) b.idBase() else null,
                }) catch |e| return try std.fmt.allocPrint(a, "filling the volume {s} from the image's {s}: {t}", .{ v.volume, v.dst, e });
                table.volumeUsed(v.volume);
            }
            // Its files are the job's ids already, as the container's own layer's are.
            o.* = .{ .host = vol.dir, .at = v.dst, .read_only = v.read_only, .make = true };
        }
        const own_binds = try ra.dupe(sandbox.Spec.Bind, b.serviceBinds());
        const etc_hosts = try table.hostsFile(ra, hostsOf(ra, x.io, own_binds), try containerAddress(ra, b));
        for (own_binds) |*bd| if (std.mem.eql(u8, bd.at, "/etc/hosts")) {
            bd.host = etc_hosts;
        };
        var no_device: []const u8 = "";
        const job_devices = try devices.give(ra, b.job_allowed, cfg.devices, &no_device) orelse return no_device;
        const fifo = try std.fmt.allocPrintSentinel(ra, "{s}/{s}/err", .{ b.dir, rel }, 0);
        _ = linux.unlink(fifo);
        if (linux.errno(linux.mknodat(linux.AT.FDCWD, fifo, linux.S.IFIFO | 0o600, 0)) != .SUCCESS)
            return "the container's stderr could not be made";
        run.fifo = fifo;
        run.stderr_fd = run.openStderr() orelse return "the container's stderr could not be opened";
        const stop_rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(stop_rc) != .SUCCESS) return "no eventfd for the container";
        run.stop_fd = std.math.cast(linux.fd_t, stop_rc) orelse return "no eventfd for the container";
        run.argv_prefix = b.how.argv_prefix;
        run.self_exe = try ra.dupe(u8, b.self_exe);
        run.upper = try std.fmt.allocPrint(ra, "{s}/{s}/U", .{ b.dir, rel });
        run.spec = .{
            .root = b.dir,
            .lowers = lowers,
            .upper = try std.fmt.allocPrint(ra, "{s}/U", .{rel}),
            .work = try std.fmt.allocPrint(ra, "{s}/W", .{rel}),
            .merged = try std.fmt.allocPrint(ra, "{s}/M", .{rel}),
            .workdir = cfg.workdir,
            .uid = ids.uid,
            .gid = ids.gid,
            .argv = cfg.argv,
            // Its command is found as `docker run` finds it, in its own PATH.
            .exec = "",
            .env = cfg.env,
            // The job's resolver, as a service has it, and the containers' hosts file; no socket;
            // its volumes, and its binds, the asking step's paths (`treeBinds`).
            .binds = try std.mem.concat(ra, sandbox.Spec.Bind, &.{ own_binds, volumes, try treeBinds(ra, cfg, run.mounts) }),
            .userns = b.how.userns,
            // As Docker runs it: setuid programs reach the job's own root, unless the request
            // asked for `no-new-privileges`.
            .no_new_privs = cfg.no_new_privs,
            .id_base = b.idBase(),
            .id_count = Backend.ids_per_slot,
            // `-u 1001000`: a user past the job's 65536 mapped to the slot's own high id.
            .high_id = if (b.how.userns == .mapped) b.slotHighId() else null,
            .netns = netns,
            .join = b.join,
            .mount_points = Backend.mount_points,
            .cgroup = if (b.job_cgroup) |j| j.servicesDir() else null,
            .image_layers = @intCast(lowers.len),
            .container_opts = .{ .hostname = cfg.hostname, .shm_size = cfg.shm_size },
            .devices = job_devices,
            // With `-t`, a pty is its stdin, stdout and stderr, read into the helper's stdout:
            // all of its output comes as stdout, as Docker's log of a TTY container has it.
            .docker = .{ .stderr = fifo, .tty = cfg.tty, .rows = cfg.rows, .cols = cfg.cols },
        };
        // `-p 8080:8888`: the job's 8080 relayed to the container's 8888, for as long as it runs.
        if (table.relayedElsewhere(c)) |port|
            return try std.fmt.allocPrint(a, "driver failed programming external connectivity on endpoint {s}: " ++
                "Bind for 0.0.0.0:{d} failed: port is already allocated", .{ try table.nameOf(a, c), port });
        switch (try x.relayPorts(b, ra, cfg.ports)) {
            .none => {},
            .relay => |relay| run.relay = relay,
            .failed => |why| return try std.fmt.allocPrint(a, "driver failed programming external connectivity on " ++
                "endpoint {s}: {s}", .{ try table.nameOf(a, c), why }),
        }
        // From here the run is the table's to know of: it runs, or it ends with why not.
        given = true;
        const thread = std.Thread.spawn(.{ .stack_size = run_stack }, Run.main, .{run}) catch |e| {
            table.started(c, run.control(), null, realMs());
            table.finish(c, 125, switch (e) {
                error.OutOfMemory => "the container's thread could not start: out of memory",
                else => "the container's thread could not start",
            }, realMs());
            run.drop();
            run.drop();
            table.runEnded();
            return null;
        };
        thread.detach();
        // Until its helper has its lifeline (or it has ended already): a TERM sent before would
        // reach nothing.
        while (!run.running.hasBegun(x.io) and !run.done.load(.acquire))
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
        run.drop();
        return null;
    }
};

/// A test's: each run of a container called `held…` waits before it has a helper (`hold`).
pub var test_hold: if (builtin.is_test) bool else void = if (builtin.is_test) false else {};

/// Says `held` in the container's log, then waits for a container called `go-<its name>-<how many
/// times it has run again>`, or for a stop.
fn hold(t: *docker_containers.Table, a: Allocator, c: *docker_containers.Container) !void {
    const snap = try t.snapshot(a, c);
    if (!std.mem.startsWith(u8, snap.name, "held")) return;
    const go = try std.fmt.allocPrint(a, "go-{s}-{d}", .{ snap.name, snap.restarts });
    t.output(c, .stdout, "held\n");
    while (!t.isStopping(c)) {
        if (t.find(go)) |g| return t.release(g) else |_| {}
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
    }
}

/// `nobody` in the job's range of ids, as the services' relay runs.
const nobody = 65534;

/// How much of a container's stderr is read at a time.
const stderr_buf = 32 * 1024;

/// A container's run thread's stack: `sandbox.run` and the JSON of its spec, as a step's task.
const run_stack = 4 << 20;

/// The stack of a container's health checks' thread: an exec's start, as a connection's.
const check_stack = 1 << 20;

/// A container from its start until it is over, run again as often as its restart policy has it:
/// its sandbox's spec, what stops it, and its stderr. Held by its thread and by `start` until the
/// helper has begun (`refs`); the last to let go frees it.
const Run = struct {
    runs: *Runs,
    table: *docker_containers.Table,
    c: *docker_containers.Container,
    arena: std.heap.ArenaAllocator,
    spec: sandbox.Spec = undefined,
    argv_prefix: []const []const u8 = &.{},
    /// The runner's binary and the container's own layer, for its execs (`execTarget`).
    self_exe: []const u8 = "",
    upper: []const u8 = "",
    running: sandbox.Running = .{},
    /// The FIFO its stderr comes through, and the runner's end of it.
    fifo: [:0]const u8 = "",
    stderr_fd: linux.fd_t = -1,
    /// Its binds' mounts for this start (`treeBinds`): the helper opens them, and moves them into
    /// place.
    mounts: []linux.fd_t = &.{},
    /// Readable once the helper is gone: the stderr reader takes what is left and ends.
    stop_fd: linux.fd_t = -1,
    /// The table knows of its first run (`up`).
    announced: bool = false,
    /// The health checks' thread of this run.
    checker: ?std.Thread = null,
    /// Its first process has ended once.
    done: std.atomic.Value(bool) = .init(false),
    refs: std.atomic.Value(u32) = .init(2),
    /// `-p` under another number (`Runs.relayPorts`): stopped when the container ends.
    relay: ?forward.Running = null,

    /// Its ports' relay gone: the container's end is the published ports' too.
    fn stopRelay(r: *Run) void {
        if (r.relay) |*rel| rel.stop(r.runs.io);
        r.relay = null;
    }

    fn drop(r: *Run) void {
        if (r.refs.fetchSub(1, .acq_rel) == 1) r.free();
    }

    fn free(r: *Run) void {
        r.stopRelay();
        if (r.stderr_fd >= 0) _ = linux.close(r.stderr_fd);
        for (r.mounts) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
        if (r.stop_fd >= 0) _ = linux.close(r.stop_fd);
        const gpa = r.runs.gpa;
        r.arena.deinit();
        gpa.destroy(r);
    }

    /// The run that `control` and `output` gave out as their `ptr`.
    fn of(ptr: *anyopaque) *Run {
        return @ptrCast(@alignCast(ptr));
    }

    /// The table's `Control`: KILL stops it for good (a helper still starting too), TERM and INT
    /// warn it (`sandbox.Running.warn`).
    fn signal(ptr: *anyopaque, sig: linux.SIG) bool {
        const r = of(ptr);
        const io = r.runs.io;
        if (sig == .KILL) {
            r.running.stop(io);
            return true;
        }
        return r.running.warn(io, sig);
    }

    /// The table's `Control.execFn`, under its lock (so the run is there): what `docker exec`
    /// needs of the container, copied into `a`. Null once its helper has ended.
    fn execTarget(ptr: *anyopaque, a: Allocator) anyerror!?container_exec.Target {
        const r = of(ptr);
        const h = r.running.helperOf(r.runs.io) orelse return null;
        errdefer _ = linux.close(h.pidfd);
        const spec = r.spec;
        const cfg = r.c.config;
        var join: ?sandbox.Join = null;
        if (spec.join) |j| join = .{
            .userns = try a.dupe(u8, j.userns),
            .netns = try a.dupe(u8, j.netns),
            .userns_ino = j.userns_ino,
            .netns_ino = j.netns_ino,
            .own_userns = j.own_userns,
        };
        const mapped = spec.userns == .mapped;
        return .{
            .helper = h.pid,
            .pidfd = h.pidfd,
            .self_exe = try a.dupe(u8, r.self_exe),
            .mapped = mapped,
            .join = join,
            .cgroup = if (spec.cgroup) |g| try a.dupe(u8, g) else null,
            .env = try dupeAll(a, cfg.env),
            .user = try a.dupe(u8, cfg.user),
            .workdir = try a.dupe(u8, cfg.workdir),
            .layers = try std.mem.concat(a, []const u8, &.{ &.{try a.dupe(u8, r.upper)}, try dupeAll(a, cfg.lowers) }),
            // As its PID 1 has it (`sandbox.runStep`): always rootless, and on a root runner when
            // the container asked for it.
            .no_new_privs = !mapped or cfg.no_new_privs,
            .high_uid = spec.uid,
            .high_gid = spec.gid,
        };
    }

    fn control(r: *Run) docker_containers.Control {
        return .{ .ptr = r, .signalFn = signal, .execFn = execTarget };
    }

    fn openStderr(r: *const Run) ?linux.fd_t {
        const rc = linux.open(r.fifo, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        return if (linux.errno(rc) == .SUCCESS) std.math.cast(linux.fd_t, rc) else null;
    }

    fn main(r: *Run) void {
        const t = r.table;
        const c = r.c;
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(r.runs.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const ended = r.once(a);
            var failure = ended.failure;
            // Only what the container itself came to: a sandbox that failed would fail again.
            if (failure.len == 0 and !ended.killed) if (t.again(c, ended.code, realMs())) |ms| {
                if (t.pause(c, ms)) if (r.renew(a) catch |e| @errorName(e)) |why| {
                    failure = why;
                    t.output(c, .stderr, std.fmt.allocPrint(a, "zig-runner: the container was not run again: {s}\n", .{why}) catch
                        "zig-runner: the container was not run again\n");
                } else continue;
            };
            // Before it is seen to have ended, so a container started next may publish the port.
            r.stopRelay();
            // A sandbox that failed is Docker's 125, as a daemon's own failure to run one is.
            t.finish(c, if (failure.len > 0) 125 else ended.code, failure, realMs());
            break;
        }
        r.drop();
        // Last: the run's own things are let go first; once it is not counted, the job's end may
        // free the table.
        t.runEnded();
    }

    /// Its first process run to its end, with its output and its health checks. A failure is the
    /// sandbox's, but not of one that was killed.
    fn once(r: *Run, a: Allocator) sandbox.Ended {
        const t = r.table;
        const c = r.c;
        const reader: ?std.Thread = std.Thread.spawn(.{ .stack_size = 128 * 1024 }, readStderr, .{r}) catch null;
        if (builtin.is_test) if (test_hold) hold(t, a, c) catch |e| std.debug.panic("the hold: {t}", .{e});
        var ended = sandbox.run(a, r.runs.io, r.argv_prefix, r.spec, &r.running, r.output()) catch |e|
            sandbox.Ended{ .code = 125, .failure = @errorName(e) };
        // The helper is gone, and with it every process of the container: no writer is left.
        const one: u64 = 1;
        _ = linux.write(r.stop_fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
        if (reader) |th| th.join() else {
            var buf: [stderr_buf]u8 = undefined;
            r.drainStderr(&buf);
        }
        if (r.checker) |th| th.join();
        r.checker = null;
        // A first run that got no helper: it has run, and failed.
        if (!r.announced) {
            r.announced = true;
            t.started(c, r.control(), null, realMs());
        }
        r.done.store(true, .release);
        if (ended.killed) ended.failure = "";
        if (ended.failure.len > 0) {
            const line = std.fmt.allocPrint(a, "zig-runner: the container's sandbox failed: {s}\n", .{ended.failure}) catch
                "zig-runner: the container's sandbox failed\n";
            t.output(c, .stderr, line);
        }
        if (ended.code != 0 and !ended.killed and ended.failure.len == 0) if (t.portNote(a, c) catch null) |note|
            t.output(c, .stderr, note);
        return ended;
    }

    /// `sandbox.Output.upFn`: the helper is there, so an exec and a stop find it, and has yet to
    /// be told its program. Only now is the container running to the API's clients, as Docker says
    /// it once its process is there. False when it was stopped in the pause before this run.
    fn up(ptr: *anyopaque) bool {
        const r = of(ptr);
        if (r.announced) {
            if (!r.table.resumed(r.c, r.control(), realMs())) return false;
        } else {
            r.announced = true;
            r.table.started(r.c, r.control(), null, realMs());
        }
        if (r.table.healthWait(r.c, 0) != null) r.checker = std.Thread.spawn(.{ .stack_size = check_stack }, checkHealth, .{r}) catch |e| blk: {
            logfmt.warn("container_not_checked", "container={f} err={t}", .{ logfmt.q(&r.c.id), e });
            break :blk null;
        };
        return true;
    }

    /// What one run used up made anew for the next: its stderr's reading end, its stop, and its
    /// binds' mounts, each in the descriptor it had, which its spec names. Why it cannot be, else null.
    fn renew(r: *Run, a: Allocator) !?[]const u8 {
        var drained: u64 = 0;
        _ = linux.read(r.stop_fd, std.mem.asBytes(&drained).ptr, @sizeOf(u64));
        // Opened again: this end tells of the last run's writers, who are gone.
        const err = r.openStderr() orelse return "its stderr could not be opened";
        if (!replace(r.stderr_fd, err)) return "its stderr could not be opened";
        const cfg = r.c.config;
        for (cfg.trees, cfg.binds, r.mounts) |tree, bd, m| {
            const got = try stepbind.again(a, tree, bd.src) orelse return "it has bind mounts, which this kernel gives a " ++
                "container once (Linux 6.15 clones them for each run)";
            switch (got) {
                .tree => |x| if (!replace(m, x.mount)) return "its bind mount could not be held",
                .refused => |why| return why.message,
            }
        }
        return null;
    }

    /// `new` in `old`'s place, under its number.
    fn replace(old: linux.fd_t, new: linux.fd_t) bool {
        defer _ = linux.close(new);
        // `EFD.CLOEXEC` is `O_CLOEXEC`'s value, as Linux defines it.
        return linux.errno(linux.dup3(new, old, linux.EFD.CLOEXEC)) == .SUCCESS;
    }

    /// The container's health checks, one after another until its helper is gone (`stop_fd`).
    fn checkHealth(r: *Run) void {
        const start_ms = monoMs();
        while (r.table.healthWait(r.c, monoMs() - start_ms)) |ms| {
            var fds = [_]linux.pollfd{.{ .fd = r.stop_fd, .events = linux.POLL.IN, .revents = 0 }};
            const until = monoMs() + ms;
            while (true) {
                const rc = linux.poll(&fds, 1, std.math.lossyCast(i32, until -| monoMs()));
                if (linux.errno(rc) == .INTR) continue;
                if (linux.errno(rc) != .SUCCESS or rc != 0) return;
                if (monoMs() >= until) break;
            }
            const began = monoMs();
            const began_wall = realMs();
            var arena: std.heap.ArenaAllocator = .init(r.runs.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const got = r.checkOnce(a) catch |e| Said{
                .code = -1,
                .output = std.fmt.allocPrint(a, "the check could not be run: {t}", .{e}) catch "the check could not be run",
            };
            const said = got orelse continue;
            r.table.checked(r.c, .{ .start_ms = began_wall, .end_ms = realMs(), .code = said.code, .output = said.output }, began - start_ms);
        }
    }

    const Said = struct { code: i32, output: []const u8 };

    /// One check, an exec in the container as its own user, as Docker runs it. Null when the
    /// container ended under it: that is no failure of the check's.
    fn checkOnce(r: *Run, a: Allocator) !?Said {
        const check = r.c.config.health.?;
        const target = r.table.execTarget(a, r.c) catch |e| switch (e) {
            error.NotRunning, error.NoSuchContainer => return null,
            else => return e,
        } orelse return null;
        var child = switch (try container_exec.start(a, r.runs.io, target, .{
            .argv = (try api_health.argvOf(a, check)).?,
            .stdout = true,
            .stderr = true,
        })) {
            .child => |c| c,
            .refused => |why| return if (why.status == 409) null else .{ .code = -1, .output = why.message },
        };
        const timeout = api_health.timeout(check);
        const got = try container_exec.capture(a, r.runs.io, &child, api_health.max_output, timeout, r.stop_fd) orelse return null;
        if (got.timed_out) return .{ .code = -1, .output = try std.fmt.allocPrint(a, "Health check exceeded timeout ({d}ms)", .{timeout}) };
        // Its bytes as text, for the JSON they are shown in.
        const text = try std.fmt.allocPrint(a, "{f}{s}", .{ std.unicode.fmtUtf8(got.output), if (got.cut) "..." else "" });
        return .{ .code = got.code, .output = text };
    }

    fn output(r: *Run) sandbox.Output {
        return .{ .ptr = r, .chunkFn = chunk, .upFn = up };
    }

    fn chunk(ptr: *anyopaque, bytes: []const u8) void {
        const r = of(ptr);
        r.table.output(r.c, .stdout, bytes);
    }

    /// The container's stderr, from its FIFO, into its log, until every writer has closed it, or
    /// the helper is gone (`stop_fd`), when what is left in it is taken.
    fn readStderr(r: *Run) void {
        // One buffer for the reads and the drain: two would not fit the reader's stack.
        var buf: [stderr_buf]u8 = undefined;
        while (true) {
            var fds = [_]linux.pollfd{
                .{ .fd = r.stderr_fd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = r.stop_fd, .events = linux.POLL.IN, .revents = 0 },
            };
            const rc = linux.poll(&fds, fds.len, -1);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return r.drainStderr(&buf),
            }
            if (fds[1].revents != 0) return r.drainStderr(&buf);
            if (fds[0].revents == 0) continue;
            const n = linux.read(r.stderr_fd, &buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR, .AGAIN => continue,
                else => return,
            }
            // Its end: a writer opened it, and every one has closed it.
            if (n == 0) return;
            r.table.output(r.c, .stderr, buf[0..n]);
        }
    }

    /// What is left in the FIFO, read without waiting.
    fn drainStderr(r: *Run, buf: *[stderr_buf]u8) void {
        while (true) {
            const n = linux.read(r.stderr_fd, buf, buf.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                else => return,
            }
            if (n == 0) return;
            r.table.output(r.c, .stderr, buf[0..n]);
        }
    }
};

/// The job's hosts file, as its services have it: what a container's has below the containers'
/// names (`container_names.zig`).
fn hostsOf(a: Allocator, io: std.Io, binds: []const sandbox.Spec.Bind) []const u8 {
    for (binds) |bd| if (std.mem.eql(u8, bd.at, "/etc/hosts"))
        return std.Io.Dir.cwd().readFileAlloc(io, bd.host, a, .limited(1 << 20)) catch break;
    return "127.0.0.1\tlocalhost\n::1\tlocalhost ip6-localhost ip6-loopback\n";
}

/// What a container's name stands for: the job's own address on a root runner, where every
/// container has it, so a server that trusts its loopback (postgres's `trust`) asks another
/// container for its password, as on Docker (#901). A rootless job has no such address of its own:
/// the loopback.
fn containerAddress(a: Allocator, b: *Backend) ![]const u8 {
    const slot = b.slot orelse return "127.0.0.1";
    if (b.how.userns != .mapped or try b.networkPath() == null) return "127.0.0.1";
    const ip = b.subnet.jobAddress(slot.n);
    return std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] });
}

/// A file of an image of several layers, top first, as the overlay would show it: the first layer
/// that has it, or "" when one hides it or none has it.
fn textInLayers(a: Allocator, lowers: []const []const u8, path: []const u8) []const u8 {
    for (lowers) |l| switch (sandbox.readIn(a, l, path, 4 << 20) catch return "") {
        .text => |t| return t,
        .whiteout => return "",
        .missing => {},
    };
    return "";
}

fn dupeAll(a: Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |i, *o| o.* = try a.dupe(u8, i);
    return out;
}

fn monoMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / std.time.ns_per_ms;
}

fn realMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// The container's binds (`Config.trees`): each mount, cloned at its create from the step that
/// asked and again for this start (`mounts`), reached by the helper through the runner's
/// descriptor for it (`sandbox.Spec.Bind.tree`).
fn treeBinds(a: Allocator, cfg: docker_containers.Config, mounts: []const linux.fd_t) ![]const sandbox.Spec.Bind {
    const out = try a.alloc(sandbox.Spec.Bind, mounts.len);
    for (cfg.binds, mounts, out) |bd, fd, *o| o.* = .{
        .host = try std.fmt.allocPrint(a, "/proc/{d}/fd/{d}", .{ linux.getpid(), fd }),
        .at = bd.dst,
        .read_only = bd.read_only,
        .tree = true,
    };
    return out;
}
