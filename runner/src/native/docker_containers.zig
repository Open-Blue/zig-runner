//! The containers a job's Docker API knows (`docker_api.zig`): what `docker create` and `docker
//! run` made, for `docker start`, `wait`, `kill`, `logs`, `ps`, `inspect` and `rm`.
//!
//! What Docker's daemon keeps for every container of the host, a job keeps here for itself:
//!
//! - **A container** is its ID (64 hex digits, random, as Docker's), its name, what it runs
//!   (`Config`: its image's layers and command, its env, working directory and user, decided once
//!   at its create), its state (created, running, exited) and its output.
//! - **Its output** is a file in its directory in the job's (`C<n>/log`), written as Docker's
//!   multiplexed stream: each piece of stdout or stderr behind an 8-byte header that says which
//!   and how long (`frame`). `docker logs` and `docker attach` read it back from where they start;
//!   the file is the stream, so a client gets the bytes as written. It is bounded
//!   (`max_log_bytes`): what a container writes past it is dropped, and said once.
//! - **Running it** is not this file's: a `Runner` (`api_run.zig`, the job's sandboxes) starts it
//!   and hands back a `Control` to signal it, writes its output here (`Table.output`) and says how
//!   it ended (`Table.finish`).
//!
//! Every container is counted (`refs`): the table holds one while it is listed, a run holds one
//! while it runs, and each request that uses it holds one, so a `docker rm` during a `docker logs
//! -f` frees nothing the stream reads. A change of any container (output, state, removal) wakes
//! every request that waits on one (`Table.watch`), and each looks again at what it waits for.
//!
//! The job's networks and volumes (`api_networks.zig`, `api_volumes.zig`) are the table's too, under
//! its lock: a container joins and uses them, and only the containers say whether one may go.
//!
//! Nothing here is shared between jobs, and it all goes with the job's API (`Table.stopAll`):
//! every container still running is killed, and waited for, before the job's teardown goes on.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;
const docker_images = @import("docker_images.zig");
const api_binfmt = @import("api_binfmt.zig");
const container_options = @import("container_options.zig");
const Store = @import("Store.zig");
const stepbind = @import("stepbind.zig");
const container_exec = @import("container_exec.zig");
const devices = @import("devices.zig");
const container_names = @import("container_names.zig");
const api_networks = @import("api_networks.zig");
const api_volumes = @import("api_volumes.zig");
const api_health = @import("api_health.zig");
const api_events = @import("api_events.zig");
const logfmt = @import("../logfmt.zig");

/// The most containers a job keeps at once, running or not: one more is refused until some are
/// removed.
pub const max_containers = 256;
/// The most of a container's output kept: past it, what it writes is dropped, and said once.
const max_log_bytes: u64 = 256 << 20;
/// The most binds and volumes one container has.
const max_mounts = 128;
/// A request's body, a create's JSON: Docker's own are a few KB.
pub const max_create_bytes = 1 << 20;

pub const Stream = enum(u8) { stdout = 1, stderr = 2 };

pub const State = enum {
    created,
    running,
    exited,

    pub fn text(s: State) []const u8 {
        return @tagName(s);
    }
};

/// A container's label: the same as an image's, whose labels a container's would start from.
pub const Label = @import("images.zig").Label;

/// What a container runs: decided at its create, from the request and its image, and never
/// changed after.
pub const Config = struct {
    /// The image as the request named it (`Config.Image`, what `docker ps` shows), and the one it
    /// is.
    image: []const u8,
    image_id: []const u8,
    /// Its image's layers, top first.
    lowers: []const []const u8,
    /// Its entrypoint and command, as Docker decides them (`docker run --entrypoint`, and the
    /// command after the image), and the two together: its PID 1's argv.
    entrypoint: []const []const u8,
    cmd: []const []const u8,
    argv: []const []const u8,
    /// `NAME=value`: the image's, then the request's, each name once.
    env: []const []const u8,
    workdir: []const u8,
    /// As the request or the image's `USER` gives it; "" for root.
    user: []const u8,
    hostname: []const u8,
    labels: []const Label,
    /// `docker run --rm`: removed once it has ended.
    auto_remove: bool,
    /// `/dev/shm`'s size in bytes (`--shm-size`); 0 for the sandbox's default.
    shm_size: u64,
    /// `--stop-timeout`, in seconds: how long `docker stop` waits before it kills.
    stop_timeout: ?u32,
    /// The `--stop-signal`, else the image's `STOPSIGNAL`, as written; "" for SIGTERM.
    stop_signal: []const u8 = "",
    /// `--security-opt no-new-privileges`: setuid programs gain nothing. Without it they reach
    /// the job's own root, as in Docker (`sandbox.Spec.no_new_privs`).
    no_new_privs: bool = false,
    /// `--device /dev/kvm` and `--gpus` (`devices.zig`).
    devices: devices.Ask = .{},
    /// `docker run -t`: a pty as its stdin, stdout and stderr, its output one stream
    /// (`sandbox.Spec.Docker.tty`), and `docker logs` and attach give it raw, as Docker does.
    tty: bool = false,
    /// The window's size from the create (`HostConfig.ConsoleSize`, rows then columns); 0 for
    /// the kernel's.
    rows: u16 = 0,
    cols: u16 = 0,
    /// A `tonistiigi/binfmt` container of setup-qemu's: answered from the host's handlers at its
    /// start, never run (`api_binfmt.zig`).
    binfmt: ?api_binfmt.Command = null,
    /// `-p`, each binding as given. One under another number is relayed while the container runs
    /// (`Port.relayed`, `api_run.zig`); one as itself is the container's own port already.
    ports: []const Port = &.{},
    /// `-v SRC:DST` and `--mount type=bind`, as asked.
    binds: []const Bind = &.{},
    /// Each bind's source, as the step that made the container saw it: a detached mount and the
    /// step's namespaces (`stepbind.clone`), one per bind, the container's own, closed when it
    /// goes (`Table.free`).
    trees: []const stepbind.Tree = &.{},
    /// Its volumes (`-v NAME:DST`, `-v DST`, `--mount type=volume`).
    volumes: []const api_volumes.Mount = &.{},
    /// Its health check: the request's over its image's `HEALTHCHECK`.
    health: ?api_health.Check = null,
    /// `--restart`: whether it runs again once it has ended (`Table.again`).
    restart: Restart = .{},
    /// Its network as the request named it (`HostConfig.NetworkMode`).
    network_mode: []const u8 = api_networks.default_name,
    /// The networks it is made in. Read at its create alone: from then on they are
    /// `Container.endpoints`, which connect and disconnect change.
    joins: []const api_networks.Join = &.{.{ .network = api_networks.default_name }},
};

/// A container in a network: which, what else it is called there, and the ID Docker gives the
/// pair. Its strings are the table's allocator's.
pub const Endpoint = struct {
    network: [64]u8,
    name: []const u8,
    aliases: []const []const u8,
    id: [64]u8,

    fn free(e: Endpoint, gpa: Allocator) void {
        gpa.free(e.name);
        freeAll(gpa, e.aliases);
    }
};

fn freeAll(gpa: Allocator, items: []const []const u8) void {
    for (items) |i| gpa.free(i);
    gpa.free(items);
}

/// A restart policy (`HostConfig.RestartPolicy`).
const Restart = struct {
    kind: Kind = .no,
    /// `on-failure:N`: the most times it runs again; 0 for no limit.
    max: u32 = 0,

    pub const Kind = enum {
        no,
        always,
        /// As `always` here: they differ only once Docker's daemon itself starts again.
        @"unless-stopped",
        @"on-failure",
    };

    fn wants(p: Restart, code: i32, restarts: u32) bool {
        return switch (p.kind) {
            .no => false,
            .always, .@"unless-stopped" => true,
            .@"on-failure" => code != 0 and (p.max == 0 or restarts < p.max),
        };
    }
};

/// Docker's pauses before a container runs again: the first, doubled each time up to the last,
/// and the first again after a run of `settled_ms`.
const first_pause_ms = 100;
const last_pause_ms = 60_000;
const settled_ms = 10_000;

/// A bind mount of the calling step's `src` at the container's `dst`: what the container writes
/// there the step sees, and the other way round.
pub const Bind = struct {
    /// Absolute and clean: as the step sees it.
    src: []const u8,
    dst: []const u8,
    read_only: bool = false,
    /// `-v`'s: a missing source is made, a directory. `--mount` refuses one, as Docker's does.
    make: bool = false,
};

/// One `-p` binding: `host` on the job's network reaches the container's `container`.
pub const Port = struct {
    host: u16,
    container: u16,
    proto: Proto = .tcp,

    const Proto = enum { tcp, udp, sctp };

    /// A container has the job's network, so a port published as itself needs nothing; one under
    /// another number needs the relay.
    pub fn relayed(p: Port) bool {
        return p.host != p.container;
    }
};

/// A stop signal as Docker reads one: its number, or its name in any case, `SIG` before it or not.
pub fn stopSignal(text: []const u8) ?linux.SIG {
    if (std.fmt.parseInt(u32, text, 10)) |n| return if (n >= 1 and n <= 64) @fromBackingInt(n) else null else |_| {}
    const bare = if (std.ascii.startsWithIgnoreCase(text, "SIG")) text[3..] else text;
    inline for (@typeInfo(linux.SIG).@"enum".field_names) |name|
        if (std.ascii.eqlIgnoreCase(bare, name)) return @field(linux.SIG, name);
    // glibc keeps the first two of the real-time signals.
    const rt_min = 34;
    const rt_max = 64;
    if (std.ascii.startsWithIgnoreCase(bare, "RTMIN")) {
        const more = offset(bare[5..], '+') orelse return null;
        return if (more <= 15) @fromBackingInt(rt_min + more) else null;
    }
    if (std.ascii.startsWithIgnoreCase(bare, "RTMAX")) {
        const less = offset(bare[5..], '-') orelse return null;
        return if (less <= 14) @fromBackingInt(rt_max - less) else null;
    }
    return null;
}

fn offset(text: []const u8, sign: u8) ?u32 {
    if (text.len == 0) return 0;
    return if (text[0] == sign) std.fmt.parseInt(u32, text[1..], 10) catch null else null;
}

/// What signals a running container, the `Runner`'s: `.KILL` ends it and every process of it at
/// once, `.TERM` and `.INT` warn them, and any other is its first process's. False when nothing ran to be signalled.
pub const Control = struct {
    ptr: *anyopaque,
    signalFn: *const fn (ptr: *anyopaque, sig: linux.SIG) bool,
    /// What a `docker exec` needs of the running container (`container_exec.Target`), copied into
    /// `a`; null when nothing runs. A Runner without it serves no exec.
    execFn: ?*const fn (ptr: *anyopaque, a: Allocator) anyerror!?container_exec.Target = null,

    pub fn signal(c: Control, sig: linux.SIG) bool {
        return c.signalFn(c.ptr, sig);
    }
};

pub const Container = struct {
    table: *Table,
    arena: std.heap.ArenaAllocator,
    id: [64]u8,
    /// Its directory in the job's: `<scratch>/C<n>` (`dir`).
    n: u32,
    dir: []const u8,
    created_ms: i64,
    config: Config,
    log_fd: linux.fd_t,

    // Under the table's lock from here.
    /// Without Docker's leading `/`; the table's allocator's. A rename changes it, so an answer
    /// has it from a `Snapshot`, or `Table.nameOf`.
    name: []const u8,
    state: State = .created,
    /// A start is under way (`Table.beginStart`): another is refused, and its state is not yet
    /// `running`.
    starting: bool = false,
    /// Its relayed ports are its own (`Table.takePorts`).
    has_ports: bool = false,
    /// How many starts it has had (`beginStart`), which tells one from the next.
    start: u32 = 0,
    /// It has ended and will run again after a pause (`Table.again`). It is `running` to everyone
    /// but who would signal it or exec in it, as in Docker.
    restarting: bool = false,
    /// How many times it has run again since its start, and the last pause before that.
    restarts: u32 = 0,
    pause_ms: u32 = 0,
    /// It was stopped or killed since its start: it does not run again.
    stopping: bool = false,
    started_ms: i64 = 0,
    finished_ms: i64 = 0,
    exit_code: i32 = 0,
    /// Why its sandbox failed, when it did (Docker's `State.Error`).
    failure: []const u8 = "",
    /// How many times it has ended: a `wait?condition=next-exit` waits for one more.
    exits: u32 = 0,
    log_size: u64 = 0,
    /// When the last of its output came.
    log_ms: i64 = 0,
    log_full: bool = false,
    control: ?Control = null,
    /// Out of the table: a `docker rm`, or `--rm` once it ended. Found by nothing.
    removed: bool = false,
    /// Its binds' own mounts went to a start (`api_run.zig`, a kernel that clones no detached
    /// mount): another start has none. Only a start, one at a time, uses it.
    binds_moved: bool = false,
    /// The networks it is in now.
    endpoints: std.ArrayList(Endpoint) = .empty,
    /// The names it has in the containers' hosts file (`Table.names`): some only while it runs.
    held: []const []const u8 = &.{},
    /// Its anonymous volumes, out of the table with it (`unlistLocked`), to be removed: room for
    /// all of them from its create.
    leaving: std.ArrayList(*api_volumes.Volume) = .empty,
    /// What its health check found; null for a container that has none.
    health: ?api_health.Health = null,
    refs: u32 = 1,

    fn shortId(c: *const Container) []const u8 {
        return c.id[0..12];
    }
};

/// What `Table.snapshot` copies of a container for one answer: its state as it was.
pub const Snapshot = struct {
    c: *Container,
    name: []const u8,
    state: State,
    started_ms: i64,
    finished_ms: i64,
    exit_code: i32,
    failure: []const u8,
    restarting: bool = false,
    restarts: u32 = 0,
    endpoints: []const Endpoint = &.{},
    health: ?api_health.Health = null,

    /// Docker's word for its state.
    pub fn word(s: Snapshot) []const u8 {
        return if (s.restarting) "restarting" else s.state.text();
    }
};

pub const Error = error{
    NoSuchContainer,
    /// A name already taken (`docker create --name`), or a request that the state refuses.
    NameInUse,
    Running,
    NotRunning,
    AlreadyStarting,
    Full,
    InvalidName,
    /// A network it asks for, or was in, that is not there (`Table.missingNetwork`).
    NoSuchNetwork,
} || Allocator.Error;

pub const Table = struct {
    gpa: Allocator,
    io: std.Io,
    /// The job's directory: each container's is made in it.
    scratch: []const u8,
    mu: std.Io.Mutex = .init,
    list: std.ArrayList(*Container) = .empty,
    /// Every waiting request's eventfd (`watch`).
    watchers: std.ArrayList(linux.fd_t) = .empty,
    next_n: u32 = 0,
    /// Runs under way: a start begun and not yet finished (`stopAll` waits for none).
    runs: u32 = 0,
    /// Every container ever created, for `Stats`.
    created: u32 = 0,
    networks: api_networks.Set,
    volumes: api_volumes.Set = .{},
    /// The hosts file every container has, once one has started (`hostsFile`).
    names: ?container_names.Names = null,
    events: api_events.Log = .{},
    /// A test's: called once a forced remove saw the container ended, before it looks again.
    test_killed: if (builtin.is_test) ?*const fn (*Table, *Container) void else void =
        if (builtin.is_test) null else {},

    pub fn init(gpa: Allocator, io: std.Io, scratch: []const u8) Table {
        var t: Table = .{ .gpa = gpa, .io = io, .scratch = scratch, .networks = undefined };
        t.networks = .{ .default_id = t.newId() };
        return t;
    }

    /// Frees every container. `stopAll` first: nothing runs, and no request holds one.
    pub fn deinit(t: *Table) void {
        for (t.list.items) |c| t.free(c);
        t.list.deinit(t.gpa);
        t.watchers.deinit(t.gpa);
        t.networks.deinit(t.gpa);
        t.volumes.deinit(t.gpa);
        t.events.deinit(t.gpa);
        if (t.names) |*n| n.close();
    }

    fn lock(t: *Table) void {
        t.mu.lockUncancelable(t.io);
    }

    fn unlock(t: *Table) void {
        t.mu.unlock(t.io);
    }

    /// Wakes every request that waits on a container: something changed. Under the lock.
    fn notify(t: *Table) void {
        const one: u64 = 1;
        for (t.watchers.items) |fd| _ = linux.write(fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
    }

    /// An eventfd that is readable after any container changed, from now on; `unwatch` it.
    pub fn watch(t: *Table) !linux.fd_t {
        const rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        const fd = std.math.cast(linux.fd_t, rc) orelse return error.SystemResources;
        if (linux.errno(rc) != .SUCCESS) return error.SystemResources;
        t.lock();
        defer t.unlock();
        t.watchers.append(t.gpa, fd) catch |e| {
            _ = linux.close(fd);
            return e;
        };
        return fd;
    }

    pub fn unwatch(t: *Table, fd: linux.fd_t) void {
        t.lock();
        for (t.watchers.items, 0..) |w, i| if (w == fd) {
            _ = t.watchers.swapRemove(i);
            break;
        };
        t.unlock();
        _ = linux.close(fd);
    }

    /// A container's ID: 32 random bytes in hex, as Docker's.
    pub fn newId(t: *Table) [64]u8 {
        var raw: [32]u8 = undefined;
        t.io.random(&raw);
        return std.fmt.bytesToHex(raw, .lower);
    }

    /// A new container `id` (`newId`) of `cfg` (copied) named `name` (one is made when null): its
    /// directory and its empty log made. Returned with a reference of the caller's (`release`).
    pub fn create(t: *Table, cfg: Config, name: ?[]const u8, id: [64]u8, now_ms: i64) !*Container {
        if (name) |n| if (!validName(n)) return error.InvalidName;
        t.lock();
        const n = blk: {
            defer t.unlock();
            if (t.list.items.len >= max_containers) return error.Full;
            if (name) |want| for (t.list.items) |c| if (std.mem.eql(u8, c.name, trimSlash(want))) return error.NameInUse;
            t.next_n += 1;
            break :blk t.next_n;
        };
        const c = try t.gpa.create(Container);
        errdefer t.gpa.destroy(c);
        c.* = .{
            .table = t,
            .arena = .init(t.gpa),
            .id = id,
            .name = "",
            .n = n,
            .dir = "",
            .created_ms = now_ms,
            .config = undefined,
            .log_fd = -1,
        };
        errdefer c.arena.deinit();
        errdefer t.freeEndpoints(c);
        const a = c.arena.allocator();
        c.name = if (name) |want| try t.gpa.dupe(u8, trimSlash(want)) else try std.fmt.allocPrint(t.gpa, "zr_{s}", .{id[0..12]});
        errdefer t.gpa.free(c.name);
        c.dir = try std.fmt.allocPrint(a, "{s}/C{d}", .{ t.scratch, n });
        c.config = try copyConfig(a, cfg);
        const volumes = try a.dupe(api_volumes.Mount, c.config.volumes);
        // An anonymous volume's name is an ID of its own, as Docker's.
        for (volumes) |*v| if (v.volume.len == 0) {
            v.volume = try a.dupe(u8, &t.newId());
        };
        c.config.volumes = volumes;
        c.leaving = try .initCapacity(a, volumes.len);
        if (c.config.health) |check| if (try api_health.argvOf(a, check) != null) {
            c.health = .{};
        };
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(t.io, c.dir);
        errdefer Store.removeTree(a, t.io, c.dir);
        const log_path = try std.fmt.allocPrintSentinel(a, "{s}/log", .{c.dir}, 0);
        const rc = linux.open(log_path, .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return error.LogFailed;
        c.log_fd = std.math.cast(linux.fd_t, rc) orelse return error.LogFailed;
        errdefer _ = linux.close(c.log_fd);
        t.lock();
        defer t.unlock();
        // Checked again: another create may have taken the name meanwhile.
        if (t.list.items.len >= max_containers) return error.Full;
        for (t.list.items) |o| if (std.mem.eql(u8, o.name, c.name)) return error.NameInUse;
        for (cfg.joins) |j| try t.joinLocked(c, t.networks.find(j.network) orelse return error.NoSuchNetwork, j.aliases);
        try t.list.ensureUnusedCapacity(t.gpa, 1);
        // Last of what can fail: the volumes made for a container that is not are taken back.
        var made: std.ArrayList([]const u8) = try .initCapacity(a, c.config.volumes.len);
        errdefer for (made.items) |v| api_volumes.Set.free(t.gpa, t.volumes.take(v).?);
        for (c.config.volumes) |v| {
            if (try t.volumes.ensure(t.gpa, t.scratch, v.volume, &.{}, now_ms)) made.appendAssumeCapacity(v.volume);
        }
        t.list.appendAssumeCapacity(c);
        t.created += 1;
        // The table's, and the caller's.
        c.refs = 2;
        t.tell(c, "create", &.{});
        t.notify();
        return c;
    }

    /// The container `name` names: its ID, its name (with or without `/`), or a prefix of one ID,
    /// as Docker looks one up. With a reference of the caller's (`release`).
    pub fn find(t: *Table, name: []const u8) Error!*Container {
        t.lock();
        defer t.unlock();
        const c = try t.findLocked(name);
        c.refs += 1;
        return c;
    }

    fn findLocked(t: *Table, name: []const u8) Error!*Container {
        if (name.len == 0) return error.NoSuchContainer;
        for (t.list.items) |c| if (std.mem.eql(u8, &c.id, name)) return c;
        const bare = trimSlash(name);
        for (t.list.items) |c| if (std.mem.eql(u8, c.name, bare)) return c;
        for (name) |ch| if (!std.ascii.isHex(ch)) return error.NoSuchContainer;
        var found: ?*Container = null;
        for (t.list.items) |c| if (std.mem.startsWith(u8, &c.id, name)) {
            // Docker's own word for a prefix of two: no such container, by that prefix alone.
            if (found != null) return error.NoSuchContainer;
            found = c;
        };
        return found orelse error.NoSuchContainer;
    }

    /// Lets go of a reference: the last of a removed container frees it.
    pub fn release(t: *Table, c: *Container) void {
        t.lock();
        c.refs -= 1;
        const gone = c.refs == 0;
        t.unlock();
        if (gone) t.free(c);
    }

    fn free(t: *Table, c: *Container) void {
        if (c.log_fd >= 0) _ = linux.close(c.log_fd);
        for (c.config.trees) |tree| tree.close();
        t.freeEndpoints(c);
        freeAll(t.gpa, c.held);
        t.gpa.free(c.name);
        if (c.health) |*h| h.deinit(t.gpa);
        c.arena.deinit();
        t.gpa.destroy(c);
    }

    fn freeEndpoints(t: *Table, c: *Container) void {
        for (c.endpoints.items) |e| e.free(t.gpa);
        c.endpoints.deinit(t.gpa);
        c.endpoints = .empty;
    }

    /// Its state now, copied into `a`.
    pub fn snapshot(t: *Table, a: Allocator, c: *Container) !Snapshot {
        t.lock();
        defer t.unlock();
        return t.snapshotLocked(a, c);
    }

    fn snapshotLocked(t: *Table, a: Allocator, c: *Container) !Snapshot {
        _ = t;
        const ends = try a.dupe(Endpoint, c.endpoints.items);
        for (ends) |*e| e.* = .{ .network = e.network, .name = try a.dupe(u8, e.name), .aliases = try dupeAll(a, e.aliases), .id = e.id };
        return .{
            .endpoints = ends,
            .c = c,
            .name = try a.dupe(u8, c.name),
            .state = c.state,
            .restarting = c.restarting,
            .restarts = c.restarts,
            .started_ms = c.started_ms,
            .finished_ms = c.finished_ms,
            .exit_code = c.exit_code,
            .failure = try a.dupe(u8, c.failure),
            .health = if (c.health) |h| try h.dupe(a) else null,
        };
    }

    /// Every container listed (`all`) or the running ones, newest first, each with a reference of
    /// the caller's (`releaseAll`).
    pub fn snapshots(t: *Table, a: Allocator, all: bool) ![]Snapshot {
        t.lock();
        defer t.unlock();
        var out: std.ArrayList(Snapshot) = .empty;
        var i = t.list.items.len;
        while (i > 0) {
            i -= 1;
            const c = t.list.items[i];
            if (!all and c.state != .running) continue;
            try out.append(a, try t.snapshotLocked(a, c));
            c.refs += 1;
        }
        return out.items;
    }

    pub fn releaseAll(t: *Table, list: []const Snapshot) void {
        for (list) |s| t.release(s.c);
    }

    /// A start may go ahead: the container is not running nor starting. A run is counted from
    /// here (`started`, `finish`), with a reference of its own.
    pub fn beginStart(t: *Table, c: *Container) Error!void {
        t.lock();
        defer t.unlock();
        if (c.removed) return error.NoSuchContainer;
        if (c.starting) return error.AlreadyStarting;
        if (c.state == .running) return error.Running;
        for (c.endpoints.items) |e| if (t.networks.find(&e.network) == null) return error.NoSuchNetwork;
        c.starting = true;
        c.start += 1;
        c.stopping = false;
        c.restarts = 0;
        c.pause_ms = 0;
        c.refs += 1;
        t.runs += 1;
    }

    /// Takes, for `c`'s start, the ports it has relayed on the job's network: `c`'s until that
    /// start fails (`started`) or its run ends (`finish`). One that another container has is
    /// returned and none is taken: Docker's `port is already allocated`.
    pub fn takePorts(t: *Table, c: *Container) ?u16 {
        t.lock();
        defer t.unlock();
        for (c.config.ports) |p| if (p.relayed()) for (t.list.items) |o| {
            if (o == c or !o.has_ports) continue;
            for (o.config.ports) |q|
                if (q.relayed() and q.host == p.host and q.proto == p.proto) return p.host;
        };
        c.has_ports = true;
        return null;
    }

    /// The start begun by `beginStart` has the container running (`control` signals it), or did
    /// not get it to run (`why`).
    pub fn started(t: *Table, c: *Container, control: ?Control, why: ?[]const u8, now_ms: i64) void {
        t.lock();
        c.starting = false;
        if (control) |ctl| {
            c.state = .running;
            c.failure = "";
            t.runsLocked(c, ctl, now_ms);
            // Before its first process runs: it finds itself by name, too.
            t.nameLocked(c);
            t.notify();
            t.unlock();
            return;
        }
        c.has_ports = false;
        c.failure = c.arena.allocator().dupe(u8, why orelse "it did not start") catch "it did not start";
        t.notify();
        t.unlock();
        t.release(c);
        // Last: once no run is counted `stopAll` returns, and the table may be freed.
        t.runEnded();
    }

    /// Its first process is about to run, for the first time since its start or again. Under the
    /// lock.
    fn runsLocked(t: *Table, c: *Container, control: Control, now_ms: i64) void {
        c.control = control;
        c.started_ms = now_ms;
        if (c.health) |*h| h.begin();
        t.tell(c, "start", &.{});
    }

    /// The container's first process has ended with `code`, and its restart policy has it run
    /// again: the pause before that, in milliseconds. Null when it does not (it has no policy for
    /// this, or was stopped): the run is then `finish`ed.
    pub fn again(t: *Table, c: *Container, code: i32, now_ms: i64) ?u32 {
        t.lock();
        defer t.unlock();
        if (c.stopping or !c.config.restart.wants(code, c.restarts)) return null;
        c.pause_ms = if (c.pause_ms == 0 or now_ms - c.started_ms >= settled_ms) first_pause_ms else @min(c.pause_ms * 2, last_pause_ms);
        c.restarts += 1;
        c.restarting = true;
        t.endedLocked(c, code, now_ms);
        t.notify();
        return c.pause_ms;
    }

    /// Whether it was stopped or killed since its start.
    pub fn isStopping(t: *Table, c: *const Container) bool {
        t.lock();
        defer t.unlock();
        return c.stopping;
    }

    /// Waits out the pause `again` gave. False when the container was stopped meanwhile.
    pub fn pause(t: *Table, c: *Container, ms: u32) bool {
        const w: linux.fd_t = t.watch() catch -1;
        defer if (w >= 0) t.unwatch(w);
        const until = monoMs() + ms;
        while (true) {
            if (t.isStopping(c)) return false;
            const left = until -| monoMs();
            if (left == 0) return true;
            // No eventfd: looked at again every few milliseconds instead.
            _ = waitEvent(w, -1, std.math.lossyCast(i32, if (w >= 0) left else @min(left, 5)));
        }
    }

    /// The pause is over and the container runs again, as `control` signals it: called once there
    /// is something to signal and to exec in, as `started` is. False when it was stopped before
    /// this: it does not, and the run is `finish`ed.
    pub fn resumed(t: *Table, c: *Container, control: Control, now_ms: i64) bool {
        t.lock();
        defer t.unlock();
        if (c.stopping) return false;
        c.restarting = false;
        t.runsLocked(c, control, now_ms);
        t.notify();
        return true;
    }

    /// The container's first process is gone, whatever comes next. Under the lock.
    fn endedLocked(t: *Table, c: *Container, code: i32, now_ms: i64) void {
        c.control = null;
        c.exit_code = code;
        // After all it wrote: `docker logs --since` this has only what a next run writes.
        c.finished_ms = @max(now_ms, c.log_ms + 1);
        c.exits += 1;
        if (c.health) |*h| h.end();
        var code_buf: [16]u8 = undefined;
        var secs_buf: [24]u8 = undefined;
        const own = [_]Label{
            .{ .name = "execDuration", .value = std.fmt.bufPrint(&secs_buf, "{d}", .{@divTrunc(@max(now_ms - c.started_ms, 0), 1000)}) catch "0" },
            .{ .name = "exitCode", .value = std.fmt.bufPrint(&code_buf, "{d}", .{code}) catch "" },
            .{ .name = "restarting", .value = "true" },
        };
        t.tell(c, "die", own[0..if (c.restarting) 3 else 2]);
    }

    /// An event of `c`'s (`docker events`), with `own` attributes besides those every one has.
    /// Under the lock. One there is no memory for is not told.
    fn tell(t: *Table, c: *const Container, action: []const u8, own: []const Label) void {
        const every = [_]Label{ .{ .name = "image", .value = c.config.image }, .{ .name = "name", .value = c.name } };
        const attributes = std.mem.concat(t.gpa, Label, &.{ c.config.labels, &every, own }) catch return;
        defer t.gpa.free(attributes);
        t.events.add(t.gpa, .{ .seq = 0, .ns = std.Io.Clock.real.now(t.io).nanoseconds, .action = action, .id = c.id, .attributes = attributes }) catch return;
    }

    /// `docker stop` has done what it was asked for.
    pub fn stopped(t: *Table, c: *const Container) void {
        t.lock();
        defer t.unlock();
        t.tell(c, "stop", &.{});
        t.notify();
    }

    /// The events after the `seq`th, copied into `a`.
    pub fn eventsAfter(t: *Table, a: Allocator, seq: u64) ![]const api_events.Event {
        t.lock();
        defer t.unlock();
        return t.events.after(a, seq);
    }

    /// The newest event's `seq`.
    pub fn lastEvent(t: *Table) u64 {
        t.lock();
        defer t.unlock();
        return t.events.last;
    }

    /// A run is over, and touches the table no more after this: the runner's last call, made
    /// after `finish` and after it let go of its own things. `stopAll` waits for every run's.
    /// Counted down in `finish` instead, `stopAll` could return while `finish` still released the
    /// container, and the table be freed under it.
    pub fn runEnded(t: *Table) void {
        t.lock();
        defer t.unlock();
        t.runs -= 1;
        t.notify();
    }

    /// A piece of the container's output, appended to its log as one frame of Docker's stream.
    /// Past `max_log_bytes` it is dropped, and the log says so once.
    pub fn output(t: *Table, c: *Container, stream: Stream, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const now_ms = std.Io.Clock.real.now(t.io).toMilliseconds();
        t.lock();
        defer t.unlock();
        if (c.log_full) return;
        c.log_ms = @max(c.log_ms, now_ms);
        const max_frame = std.math.maxInt(u32);
        var rest = bytes;
        while (rest.len > 0) {
            const piece = rest[0..@min(rest.len, max_frame)];
            rest = rest[piece.len..];
            if (c.log_size + frame_head + piece.len > max_log_bytes) {
                c.log_full = true;
                const note = std.fmt.comptimePrint("zig-runner: this container's output past {d} MiB is not kept\n", .{max_log_bytes >> 20});
                _ = writeFrame(c, .stderr, note);
                break;
            }
            if (!writeFrame(c, stream, piece)) {
                c.log_full = true;
                break;
            }
        }
        t.notify();
    }

    /// The container's run has ended: with `code`, and `failure` when its sandbox failed. Its
    /// control is dropped, and with `--rm` it is removed. Its run's reference goes: the run
    /// touches it no more. The run itself is counted until `runEnded`. One that was to run again
    /// (`again`) and does not has ended already: its code and its end stay what they were.
    pub fn finish(t: *Table, c: *Container, code: i32, failure: []const u8, now_ms: i64) void {
        t.lock();
        c.state = .exited;
        c.has_ports = false;
        if (c.restarting) c.restarting = false else t.endedLocked(c, code, now_ms);
        c.failure = c.arena.allocator().dupe(u8, failure) catch "";
        t.nameLocked(c);
        const drop = c.config.auto_remove and !c.removed;
        if (drop) t.unlistLocked(c, true);
        t.notify();
        t.unlock();
        if (drop) {
            t.removeDir(c);
            t.dropLeaving(c);
            t.release(c);
        }
        t.release(c);
    }

    /// Sends `sig` to a running container (`Control`), which then does not run again once it has
    /// ended. `error.NotRunning` when it is not running. One about to run again just does not; one
    /// being started is signalled once it runs, as Docker's kill waits for the start. Returns which
    /// start it signalled; given one (`only`), a later one is left alone.
    pub fn signal(t: *Table, c: *Container, sig: linux.SIG, only: ?u32) error{NotRunning}!u32 {
        while (true) {
            wait: {
                t.lock();
                defer t.unlock();
                const start = c.start;
                if (only) |o| if (o != start) return error.NotRunning;
                if (c.starting) break :wait;
                if (c.state != .running) return error.NotRunning;
                const first = !c.stopping;
                t.stopLocked(c);
                var buf: [8]u8 = undefined;
                const own = [_]Label{.{ .name = "signal", .value = std.fmt.bufPrint(&buf, "{d}", .{@backingInt(sig)}) catch "" }};
                if (c.restarting) {
                    if (first) t.tell(c, "kill", &own);
                    return start;
                }
                const ctl = c.control orelse return error.NotRunning;
                if (ctl.signal(sig)) {
                    t.tell(c, "kill", &own);
                    return start;
                }
            }
            // Its helper is not told its program yet, or is just gone: known in a moment.
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
        }
    }

    /// `c` is not to run again once it has ended. Under the lock.
    fn stopLocked(t: *Table, c: *Container) void {
        if (c.stopping) return;
        c.stopping = true;
        // Its pause is over (`pause`).
        if (c.restarting) t.notify();
    }

    /// How long until the running container's next health check, `since` ms after its start
    /// (`api_health.wait`); null when it has none.
    pub fn healthWait(t: *Table, c: *Container, since: u64) ?u64 {
        t.lock();
        defer t.unlock();
        return api_health.wait(c.config.health orelse return null, (c.health orelse return null).status, since);
    }

    /// A health check of the running container is over (`api_health.Health.take`): its run says so,
    /// and only until its `finish`.
    pub fn checked(t: *Table, c: *Container, r: api_health.Result, since: u64) void {
        t.lock();
        defer t.unlock();
        const h = if (c.health) |*h| h else return;
        const before = h.status;
        h.take(t.gpa, c.config.health.?, r, since) catch return;
        if (h.status != before) switch (h.status) {
            .starting => {},
            .healthy => t.tell(c, "health_status: healthy", &.{}),
            .unhealthy => t.tell(c, "health_status: unhealthy", &.{}),
        };
        t.notify();
    }

    /// What an exec in the running container needs (`Control.execFn`), under the lock, so its run
    /// is there while it is copied. `error.NotRunning` when it is not running, null when its
    /// runner serves no exec.
    pub fn execTarget(t: *Table, a: Allocator, c: *Container) !?container_exec.Target {
        t.lock();
        defer t.unlock();
        if (c.removed) return error.NoSuchContainer;
        if (c.restarting) return error.Restarting;
        const ctl = c.control orelse return error.NotRunning;
        if (c.state != .running) return error.NotRunning;
        const f = ctl.execFn orelse return null;
        return (try f(ctl.ptr, a)) orelse error.NotRunning;
    }

    /// Its name now, in `a`.
    pub fn nameOf(t: *Table, a: Allocator, c: *const Container) ![]const u8 {
        t.lock();
        defer t.unlock();
        return a.dupe(u8, c.name);
    }

    /// `docker rename`: the container called `name` from here on, by the job's other containers
    /// too.
    pub fn rename(t: *Table, c: *Container, name: []const u8) !void {
        if (!validName(name)) return error.InvalidName;
        const new = try t.gpa.dupe(u8, trimSlash(name));
        errdefer t.gpa.free(new);
        t.lock();
        defer t.unlock();
        if (c.removed) return error.NoSuchContainer;
        if (eql(c.name, new)) return error.SameName;
        for (t.list.items) |o| if (eql(o.name, new)) return error.NameInUse;
        const old = c.name;
        defer t.gpa.free(old);
        c.name = new;
        t.nameLocked(c);
        var buf: [256]u8 = undefined;
        t.tell(c, "rename", &.{.{ .name = "oldName", .value = std.fmt.bufPrint(&buf, "/{s}", .{old}) catch old }});
        t.notify();
    }

    /// Whether it is running, or about to be.
    pub fn isRunning(t: *Table, c: *Container) bool {
        t.lock();
        defer t.unlock();
        return isUp(c);
    }

    /// Whether the start `signal` signalled is not over yet.
    pub fn startRuns(t: *Table, c: *Container, start: u32) bool {
        t.lock();
        defer t.unlock();
        return isUp(c) and c.start == start;
    }

    /// `docker rm`: out of the table and its directory removed. A running one is refused, or
    /// killed and waited for when `force`d; `wake_fd` (the server's stop) ends that wait. With
    /// `volumes` (`docker rm -v`) its anonymous ones go too.
    pub fn remove(t: *Table, c: *Container, force: bool, volumes: bool, wake_fd: linux.fd_t) !void {
        {
            t.lock();
            defer t.unlock();
            // Looked at again after each wait: it may have been started, or removed, meanwhile.
            while (true) {
                if (c.removed) return error.NoSuchContainer;
                if (!isUp(c)) break;
                if (!force) return if (c.restarting) error.Restarting else error.Running;
                t.unlock();
                defer t.lock();
                try t.killAndWait(c, wake_fd);
            }
            t.unlistLocked(c, volumes);
            t.notify();
        }
        t.removeDir(c);
        t.dropLeaving(c);
        t.release(c);
    }

    /// Kills the container if it runs (or is starting), and returns once it has ended.
    fn killAndWait(t: *Table, c: *Container, wake_fd: linux.fd_t) !void {
        const w = try t.watch();
        defer t.unwatch(w);
        while (true) {
            t.lock();
            const busy = isUp(c);
            t.stopLocked(c);
            if (c.control) |ctl| if (c.state == .running) {
                _ = ctl.signal(.KILL);
            };
            t.unlock();
            if (!busy) {
                if (builtin.is_test) if (t.test_killed) |f| f(t, c);
                return;
            }
            if (!waitEvent(w, wake_fd, -1)) return error.Stopped;
        }
    }

    /// Takes `c` out of the list, and drops the table's reference to it in the caller's
    /// `release` that follows. With `volumes`, the ones made for it alone (`-v /path`) go at the same
    /// moment, so no one sees the container gone and them there; one another container took by its
    /// name stays. Under the lock.
    fn unlistLocked(t: *Table, c: *Container, volumes: bool) void {
        c.removed = true;
        for (t.list.items, 0..) |o, i| if (o == c) {
            _ = t.list.orderedRemove(i);
            break;
        };
        if (volumes) for (c.config.volumes) |m| {
            if (!m.anonymous or t.volumeUserLocked(m.volume) != null) continue;
            if (t.volumes.take(m.volume)) |v| c.leaving.appendAssumeCapacity(v);
        };
        t.tell(c, "destroy", &.{});
    }

    /// The directories of the volumes that went with `c`, once nothing of it runs.
    fn dropLeaving(t: *Table, c: *Container) void {
        for (c.leaving.items) |v| t.dropVolume(v);
        c.leaving.clearRetainingCapacity();
    }

    fn removeDir(t: *Table, c: *Container) void {
        var arena: std.heap.ArenaAllocator = .init(t.gpa);
        defer arena.deinit();
        Store.removeTree(arena.allocator(), t.io, c.dir);
    }

    /// Kills every container still running and waits for every run to end: the job's end. No
    /// request is served any more (the server's threads are joined first).
    pub fn stopAll(t: *Table) void {
        const w = t.watch() catch {
            // No eventfd: the runs are looked at again every few milliseconds instead.
            t.stopAllPolling();
            return;
        };
        defer t.unwatch(w);
        while (true) {
            t.lock();
            for (t.list.items) |c| {
                t.stopLocked(c);
                if (c.control) |ctl| if (c.state == .running) {
                    _ = ctl.signal(.KILL);
                };
            }
            const left = t.runs;
            t.unlock();
            if (left == 0) return;
            _ = waitEvent(w, -1, 50);
        }
    }

    fn stopAllPolling(t: *Table) void {
        while (true) {
            t.lock();
            for (t.list.items) |c| {
                t.stopLocked(c);
                if (c.control) |ctl| if (c.state == .running) {
                    _ = ctl.signal(.KILL);
                };
            }
            const left = t.runs;
            t.unlock();
            if (left == 0) return;
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
        }
    }

    /// The log's size and whether it can grow: what a reader may read now, and whether to wait
    /// for more.
    pub fn logState(t: *Table, c: *Container) struct { size: u64, live: bool, removed: bool, exits: u32 } {
        t.lock();
        defer t.unlock();
        return .{ .size = c.log_size, .live = c.state == .running or c.starting, .removed = c.removed, .exits = c.exits };
    }

    // --- networks, names and volumes ---

    /// `c` put in the network `net`, called `aliases` there too. Under the lock.
    fn joinLocked(t: *Table, c: *Container, net: api_networks.Ref, aliases: []const []const u8) !void {
        for (c.endpoints.items) |e| if (eql(&e.network, &net.id)) return error.AlreadyConnected;
        try c.endpoints.ensureUnusedCapacity(t.gpa, 1);
        const name = try t.gpa.dupe(u8, net.name);
        errdefer t.gpa.free(name);
        const kept = try t.gpa.alloc([]const u8, aliases.len);
        var n: usize = 0;
        errdefer {
            for (kept[0..n]) |k| t.gpa.free(k);
            t.gpa.free(kept);
        }
        for (aliases, kept) |alias, *k| {
            k.* = try t.gpa.dupe(u8, alias);
            n += 1;
        }
        c.endpoints.appendAssumeCapacity(.{ .network = net.id, .name = name, .aliases = kept, .id = t.newId() });
    }

    /// Whether `c` is up, as a network counts its containers: running, or being started.
    fn isUp(c: *const Container) bool {
        return c.state == .running or c.starting;
    }

    /// The hosts file every container gets (`container_names.zig`), its path in `a`: made at the
    /// first start from `base`, the job's own, with `address` for each container's name.
    pub fn hostsFile(t: *Table, a: Allocator, base: []const u8, address: []const u8) ![]const u8 {
        t.lock();
        defer t.unlock();
        const path = try std.fmt.allocPrint(a, "{s}/container-hosts", .{t.scratch});
        if (t.names == null) t.names = try .open(t.gpa, path, base, address);
        return path;
    }

    /// What `c` is called now in the containers' hosts file: while it runs, its name, its short ID,
    /// its hostname and its aliases, as Docker's DNS has them; else nothing. Under the lock.
    fn nameLocked(t: *Table, c: *Container) void {
        const names = if (t.names) |*n| n else return;
        const before = c.held;
        c.held = &.{};
        if (c.state == .running) c.held = t.holdNames(names, c) catch |e| blk: {
            logfmt.warn("container_not_named", "container={f} err={t}", .{ logfmt.q(c.name), e });
            break :blk &.{};
        };
        // After the new ones: a name it keeps resolves throughout.
        for (before) |n| names.drop(n);
        freeAll(t.gpa, before);
    }

    fn holdNames(t: *Table, names: *container_names.Names, c: *const Container) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |n| {
                names.drop(n);
                t.gpa.free(n);
            }
            out.deinit(t.gpa);
        }
        try t.holdName(names, &out, c.name);
        try t.holdName(names, &out, c.shortId());
        try t.holdName(names, &out, c.config.hostname);
        for (c.endpoints.items) |e| for (e.aliases) |alias| try t.holdName(names, &out, alias);
        return out.toOwnedSlice(t.gpa);
    }

    fn holdName(t: *Table, names: *container_names.Names, out: *std.ArrayList([]const u8), name: []const u8) !void {
        // Every container's `localhost` is its own, whatever is called that.
        if (!container_names.valid(name) or std.ascii.eqlIgnoreCase(name, "localhost")) return;
        for (out.items) |o| if (std.ascii.eqlIgnoreCase(o, name)) return;
        try out.ensureUnusedCapacity(t.gpa, 1);
        const kept = try t.gpa.dupe(u8, name);
        errdefer t.gpa.free(kept);
        try names.hold(kept);
        out.appendAssumeCapacity(kept);
    }

    /// One network as an answer has it, copied.
    pub const NetworkView = struct {
        id: [64]u8,
        name: []const u8,
        labels: []const Label,
        attachable: bool,
        created_ms: i64,
        /// The containers in it that are up.
        members: []const Member,

        pub const Member = struct { container: [64]u8, name: []const u8, endpoint: [64]u8 };
    };

    fn networkViewLocked(t: *Table, a: Allocator, ref: api_networks.Ref) !NetworkView {
        var members: std.ArrayList(NetworkView.Member) = .empty;
        for (t.list.items) |c| if (isUp(c)) for (c.endpoints.items) |e| if (eql(&e.network, &ref.id))
            try members.append(a, .{ .container = c.id, .name = try a.dupe(u8, c.name), .endpoint = e.id });
        return .{
            .id = ref.id,
            .name = try a.dupe(u8, ref.name),
            .labels = if (ref.made) |n| try copyLabels(a, n.labels) else &.{},
            .attachable = if (ref.made) |n| n.attachable else false,
            .created_ms = if (ref.made) |n| n.created_ms else t.networks.default_created_ms,
            .members = members.items,
        };
    }

    /// Every network: the default one, then those made, in that order.
    pub fn networkViews(t: *Table, a: Allocator) ![]const NetworkView {
        t.lock();
        defer t.unlock();
        const out = try a.alloc(NetworkView, t.networks.list.items.len + 1);
        out[0] = try t.networkViewLocked(a, t.networks.default());
        for (t.networks.list.items, out[1..]) |n, *o| o.* = try t.networkViewLocked(a, t.networks.find(&n.id).?);
        return out;
    }

    pub fn networkView(t: *Table, a: Allocator, name: []const u8) !?NetworkView {
        t.lock();
        defer t.unlock();
        return try t.networkViewLocked(a, t.networks.find(name) orelse return null);
    }

    pub fn createNetwork(t: *Table, req: api_networks.Create, now_ms: i64) ![64]u8 {
        const id = t.newId();
        t.lock();
        defer t.unlock();
        try t.networks.add(t.gpa, id, req, now_ms);
        return id;
    }

    /// `docker network rm`: refused while a container that is up is in it, `active` (its name, in
    /// `a`). One that is not, and starts later, is told the network is gone (`beginStart`).
    pub fn removeNetwork(t: *Table, a: Allocator, name: []const u8) !union(enum) { removed, none, default, active: NetworkView } {
        t.lock();
        defer t.unlock();
        const ref = t.networks.find(name) orelse return .none;
        if (ref.made == null) return .default;
        const view = try t.networkViewLocked(a, ref);
        if (view.members.len > 0) return .{ .active = view };
        t.networks.remove(t.gpa, ref.id);
        return .removed;
    }

    /// The first network of `c`'s that is gone, in `a`.
    pub fn missingNetwork(t: *Table, a: Allocator, c: *const Container) !?[]const u8 {
        t.lock();
        defer t.unlock();
        for (c.endpoints.items) |e| if (t.networks.find(&e.network) == null) return try a.dupe(u8, e.name);
        return null;
    }

    pub fn connect(t: *Table, c: *Container, network: []const u8, aliases: []const []const u8) !void {
        t.lock();
        defer t.unlock();
        if (c.removed) return error.NoSuchContainer;
        const net = t.networks.find(network) orelse return error.NoSuchNetwork;
        if (net.made == null and aliases.len > 0) return error.AliasOnDefault;
        try t.joinLocked(c, net, aliases);
        t.nameLocked(c);
    }

    pub fn disconnect(t: *Table, c: *Container, network: []const u8) !void {
        t.lock();
        defer t.unlock();
        if (c.removed) return error.NoSuchContainer;
        const net = t.networks.find(network) orelse return error.NoSuchNetwork;
        for (c.endpoints.items, 0..) |e, i| if (eql(&e.network, &net.id)) {
            _ = c.endpoints.orderedRemove(i);
            e.free(t.gpa);
            return t.nameLocked(c);
        };
        return error.NotConnected;
    }

    /// One volume as an answer has it, copied.
    pub const VolumeView = struct { name: []const u8, labels: []const Label, created_ms: i64 };

    fn volumeViewOf(a: Allocator, v: *const api_volumes.Volume) !VolumeView {
        return .{ .name = try a.dupe(u8, v.name), .labels = try copyLabels(a, v.labels), .created_ms = v.created_ms };
    }

    pub fn volumeViews(t: *Table, a: Allocator) ![]const VolumeView {
        t.lock();
        defer t.unlock();
        const out = try a.alloc(VolumeView, t.volumes.list.items.len);
        for (t.volumes.list.items, out) |v, *o| o.* = try volumeViewOf(a, v);
        return out;
    }

    pub fn volumeView(t: *Table, a: Allocator, name: []const u8) !?VolumeView {
        t.lock();
        defer t.unlock();
        return try volumeViewOf(a, t.volumes.find(name) orelse return null);
    }

    /// `docker volume create`: the volume `name` as it is now, made if there was none.
    pub fn createVolume(t: *Table, a: Allocator, name: []const u8, labels: []const Label, now_ms: i64) !VolumeView {
        t.lock();
        defer t.unlock();
        _ = try t.volumes.ensure(t.gpa, t.scratch, name, labels, now_ms);
        return volumeViewOf(a, t.volumes.find(name).?);
    }

    /// The container that has the volume `name`, up or not. Under the lock.
    fn volumeUserLocked(t: *Table, name: []const u8) ?*const Container {
        for (t.list.items) |c| for (c.config.volumes) |v| if (eql(v.volume, name)) return c;
        return null;
    }

    /// `docker volume rm`: refused while a container has it, running or not, `in_use` (its ID).
    pub fn removeVolume(t: *Table, name: []const u8) union(enum) { removed, none, in_use: [64]u8 } {
        const v = blk: {
            t.lock();
            defer t.unlock();
            if (t.volumes.find(name) == null) return .none;
            if (t.volumeUserLocked(name)) |c| return .{ .in_use = c.id };
            break :blk t.volumes.take(name).?;
        };
        t.dropVolume(v);
        return .removed;
    }

    /// A volume no container has and no name leads to: its directory removed, and it freed.
    fn dropVolume(t: *Table, v: *api_volumes.Volume) void {
        if (v.used) {
            var arena: std.heap.ArenaAllocator = .init(t.gpa);
            defer arena.deinit();
            Store.removeTree(arena.allocator(), t.io, v.dir);
        }
        api_volumes.Set.free(t.gpa, v);
    }

    /// The directory of the volume `name`, which a container being started has (so it stays), and
    /// whether a container has had it yet.
    pub fn volumeDir(t: *Table, name: []const u8) ?struct { dir: []const u8, used: bool } {
        t.lock();
        defer t.unlock();
        const v = t.volumes.find(name) orelse return null;
        return .{ .dir = v.dir, .used = v.used };
    }

    /// A container is about to have the volume `name`: the runner writes in it no more.
    pub fn volumeUsed(t: *Table, name: []const u8) void {
        t.lock();
        defer t.unlock();
        if (t.volumes.find(name)) |v| v.used = true;
    }

    /// Why a container that failed (`c`, ended or about to) could not listen, when its last output
    /// says an address was in use; null when it says nothing of it. Every container has the job's
    /// one network, where a port has one listener: two databases, each alone in its container on
    /// Docker, meet here, and the program's own words do not say with whom.
    pub fn portNote(t: *Table, a: Allocator, c: *Container) !?[]const u8 {
        const end = t.logState(c).size;
        var buf: [16 * 1024]u8 = undefined;
        const tail = readLog(c, &buf, end -| buf.len, end);
        const said = for ([_][]const u8{ "address already in use", "address in use", "eaddrinuse" }) |w| {
            if (std.ascii.findIgnoreCase(tail, w) != null) break true;
        } else false;
        if (!said) return null;
        var others: std.ArrayList(u8) = .empty;
        t.lock();
        defer t.unlock();
        for (t.list.items) |o| {
            if (o == c or o.state != .running) continue;
            if (others.items.len > 200) {
                try others.appendSlice(a, ", ...");
                break;
            }
            try others.print(a, "{s}{s}", .{ if (others.items.len > 0) ", " else "", o.name });
        }
        return try std.fmt.allocPrint(a, "zig-runner: {s} could not listen: an address it wanted is in use. This job's " ++
            "containers and steps share one network, so a port has one listener among them; give one of them another " ++
            "port. Running now: {s}\n", .{ c.name, if (others.items.len > 0) others.items else "no other container" });
    }

    /// Counts for the job's log line.
    pub fn counts(t: *Table) struct { created: u32, live: u32 } {
        t.lock();
        defer t.unlock();
        var live: u32 = 0;
        for (t.list.items) |c| live += @intFromBool(c.state == .running);
        return .{ .created = t.created, .live = live };
    }
};

/// Waits for `fd` (an eventfd, drained) or `wake_fd` (left as it is), at most `ms` (-1 for no
/// limit). False when it was `wake_fd`.
pub fn waitEvent(fd: linux.fd_t, wake_fd: linux.fd_t, ms: i32) bool {
    var fds = [_]linux.pollfd{
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = wake_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    const rc = linux.poll(&fds, fds.len, ms);
    if (linux.errno(rc) != .SUCCESS) return true;
    if (fds[1].revents != 0) return false;
    if (fds[0].revents != 0) {
        var drained: u64 = 0;
        _ = linux.read(fd, std.mem.asBytes(&drained).ptr, @sizeOf(u64));
    }
    return true;
}

/// The head of each of the log's frames: Docker's own of its multiplexed stream (the stream, three
/// zero bytes, the length, big-endian), then when the bytes came, in milliseconds since the epoch.
pub const frame_head = 16;

/// One frame at the log's end: its head, then its bytes. Under the table's lock.
fn writeFrame(c: *Container, stream: Stream, bytes: []const u8) bool {
    var head: [frame_head]u8 = @splat(0);
    head[0] = @backingInt(stream);
    std.mem.writeInt(u32, head[4..8], @intCast(bytes.len), .big);
    std.mem.writeInt(i64, head[8..16], c.log_ms, .big);
    if (!pwriteAll(c.log_fd, &head, c.log_size)) return false;
    if (!pwriteAll(c.log_fd, bytes, c.log_size + frame_head)) return false;
    c.log_size += frame_head + bytes.len;
    return true;
}

fn pwriteAll(fd: linux.fd_t, bytes: []const u8, at: u64) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const rc = linux.pwrite(fd, bytes[done..].ptr, bytes.len - done, @intCast(at + done));
        switch (linux.errno(rc)) {
            .SUCCESS => done += rc,
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// Up to `buf.len` bytes of the log at `at`, below `end`.
pub fn readLog(c: *const Container, buf: []u8, at: u64, end: u64) []const u8 {
    if (at >= end) return buf[0..0];
    const want: usize = @intCast(@min(buf.len, end - at));
    var done: usize = 0;
    while (done < want) {
        const rc = linux.pread(c.log_fd, buf[done..].ptr, want - done, @intCast(at + done));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                done += rc;
            },
            .INTR => {},
            else => break,
        }
    }
    return buf[0..done];
}

/// A frame's head, from its `frame_head` bytes.
pub fn frameHead(bytes: *const [frame_head]u8) struct { stream: u8, len: u32, ms: i64 } {
    return .{ .stream = bytes[0], .len = std.mem.readInt(u32, bytes[4..8], .big), .ms = std.mem.readInt(i64, bytes[8..16], .big) };
}

fn monoMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / std.time.ns_per_ms;
}

/// `HostConfig.RestartPolicy`, or Docker's words for what it refuses.
fn restartOf(a: Allocator, v: std.json.Value) !union(enum) { ok: Restart, refused: []const u8 } {
    if (v == .null) return .{ .ok = .{} };
    if (v != .object) return .{ .refused = "invalid restart policy: it is not an object" };
    const name = if (v.object.get("Name")) |n| stringOf(n) orelse "?" else "";
    const max: i64 = if (v.object.get("MaximumRetryCount")) |m| switch (m) {
        .null => 0,
        .integer => |i| i,
        else => -1,
    } else 0;
    const kind: Restart.Kind = if (name.len == 0) .no else std.meta.stringToEnum(Restart.Kind, name) orelse
        return .{ .refused = try std.fmt.allocPrint(a, "invalid restart policy: unknown policy '{s}'; use one of 'no', 'always', " ++
            "'on-failure', or 'unless-stopped'", .{try clean(a, name)}) };
    if (kind != .@"on-failure" and max != 0)
        return .{ .refused = "invalid restart policy: maximum retry count can only be used with 'on-failure'" };
    const n = std.math.cast(u32, max) orelse return .{ .refused = "invalid restart policy: maximum retry count cannot be negative" };
    return .{ .ok = .{ .kind = kind, .max = n } };
}

/// Docker's rule for a container's name: `[a-zA-Z0-9][a-zA-Z0-9_.-]+`, an optional `/` first.
pub fn validName(name: []const u8) bool {
    const n = trimSlash(name);
    if (n.len < 2 or n.len > 255) return false;
    if (!std.ascii.isAlphanumeric(n[0])) return false;
    for (n[1..]) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '.' or ch == '-')) return false;
    return true;
}

fn trimSlash(name: []const u8) []const u8 {
    return if (name.len > 0 and name[0] == '/') name[1..] else name;
}

fn copyConfig(a: Allocator, cfg: Config) !Config {
    return .{
        .image = try a.dupe(u8, cfg.image),
        .image_id = try a.dupe(u8, cfg.image_id),
        .lowers = try dupeAll(a, cfg.lowers),
        .entrypoint = try dupeAll(a, cfg.entrypoint),
        .cmd = try dupeAll(a, cfg.cmd),
        .argv = try dupeAll(a, cfg.argv),
        .env = try dupeAll(a, cfg.env),
        .workdir = try a.dupe(u8, cfg.workdir),
        .user = try a.dupe(u8, cfg.user),
        .hostname = try a.dupe(u8, cfg.hostname),
        .labels = try copyLabels(a, cfg.labels),
        .auto_remove = cfg.auto_remove,
        .shm_size = cfg.shm_size,
        .stop_timeout = cfg.stop_timeout,
        .stop_signal = try a.dupe(u8, cfg.stop_signal),
        .no_new_privs = cfg.no_new_privs,
        .devices = cfg.devices,
        .tty = cfg.tty,
        .rows = cfg.rows,
        .cols = cfg.cols,
        .binfmt = if (cfg.binfmt) |b| switch (b) {
            .install => |list| .{ .install = try a.dupe(u8, list) },
            else => b,
        } else null,
        .ports = try a.dupe(Port, cfg.ports),
        .binds = binds: {
            const out = try a.alloc(Bind, cfg.binds.len);
            for (cfg.binds, out) |b, *o| o.* = .{ .src = try a.dupe(u8, b.src), .dst = try a.dupe(u8, b.dst), .read_only = b.read_only, .make = b.make };
            break :binds out;
        },
        .trees = try a.dupe(stepbind.Tree, cfg.trees),
        .volumes = volumes: {
            const out = try a.dupe(api_volumes.Mount, cfg.volumes);
            for (out) |*v| {
                v.volume = try a.dupe(u8, v.volume);
                v.dst = try a.dupe(u8, v.dst);
            }
            break :volumes out;
        },
        .network_mode = try a.dupe(u8, cfg.network_mode),
        // The endpoints' (`Table.create`).
        .joins = &.{},
        .health = if (cfg.health) |h| try h.dupe(a) else null,
        .restart = cfg.restart,
    };
}

pub fn copyLabels(a: Allocator, labels: []const Label) ![]const Label {
    const out = try a.alloc(Label, labels.len);
    for (labels, out) |l, *o| o.* = .{ .name = try a.dupe(u8, l.name), .value = try a.dupe(u8, l.value) };
    return out;
}

fn dupeAll(a: Allocator, items: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |i, *o| o.* = try a.dupe(u8, i);
    return out;
}

// --- a create's request ---

/// What `POST /containers/create` asks for, checked: what the container is made of once its image
/// is found (`configFor`).
pub const Request = struct {
    image: []const u8,
    /// Null: the image's. An empty list: none (`--entrypoint ""`).
    entrypoint: ?[]const []const u8,
    cmd: ?[]const []const u8,
    env: []const []const u8,
    workdir: []const u8,
    user: []const u8,
    hostname: []const u8,
    labels: []const Label,
    auto_remove: bool,
    shm_size: u64,
    stop_timeout: ?u32,
    /// The `--stop-signal`, else the image's `STOPSIGNAL`, as written; "" for SIGTERM.
    stop_signal: []const u8 = "",
    /// `HostConfig.SecurityOpt`'s `no-new-privileges` (`container_options.noNewPrivileges`).
    no_new_privs: bool = false,
    /// `HostConfig.Devices` (`--device`) and `DeviceRequests` (`--gpus`).
    devices: devices.Ask = .{},
    /// `HostConfig.PortBindings` (`-p`).
    ports: []const Port = &.{},
    /// `Tty` (`docker run -t`), and `HostConfig.ConsoleSize` as rows and columns.
    tty: bool = false,
    rows: u16 = 0,
    cols: u16 = 0,
    /// `HostConfig.Binds` (`-v`) and `HostConfig.Mounts`' binds (`--mount type=bind`).
    binds: []const Bind = &.{},
    /// Named volumes in both, and `Volumes`' anonymous ones (`-v /path`).
    volumes: []const api_volumes.Mount = &.{},
    /// `HostConfig.NetworkMode`, and with `NetworkingConfig` the networks it is in.
    network_mode: []const u8 = "",
    joins: []const api_networks.Join = &.{},
    /// `Healthcheck` (`--health-cmd` and the rest): what it does not give is the image's.
    health: ?api_health.Check = null,
    restart: Restart = .{},
    /// Docker's `Warnings`: what was asked for and is taken as Docker on this host would.
    warnings: []const []const u8 = &.{},
};

pub const Parsed = union(enum) {
    ok: Request,
    /// Docker's status and message: 400 for what a container may never have here, 501 for what is
    /// not built yet.
    refused: Refusal,
};

pub const Refusal = container_exec.Refusal;

/// The create's JSON body (Docker's `Config`, with `HostConfig` and `NetworkingConfig` in it), as
/// the docker CLI sends it. Every option is either carried out or refused by name: an option at its
/// zero value (`false`, `0`, `""`, `null`, an empty list or object, as the CLI sends every one it
/// was not given) asks for nothing, and any other is refused unless it is one this stage serves.
pub fn parseCreate(a: Allocator, body: []const u8) !Parsed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
        return refuse(400, "the container's config is not JSON");
    if (root != .object) return refuse(400, "the container's config is not a JSON object");
    var req: Request = .{
        .image = "",
        .entrypoint = null,
        .cmd = null,
        .env = &.{},
        .workdir = "",
        .user = "",
        .hostname = "",
        .labels = &.{},
        .auto_remove = false,
        .shm_size = 0,
        .stop_timeout = null,
    };
    var anonymous: std.json.Value = .null;
    var endpoints: std.json.Value = .null;
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (eql(key, "Image")) {
            req.image = stringOf(v) orelse return refuse(400, "the container's Image is not a string");
        } else if (eql(key, "Cmd")) {
            req.cmd = (try strslice(a, v)) orelse return refuse(400, "the container's Cmd is not a list of strings");
            if (v == .null) req.cmd = null;
        } else if (eql(key, "Entrypoint")) {
            req.entrypoint = (try strslice(a, v)) orelse return refuse(400, "the container's Entrypoint is not a list of strings");
            if (v == .null) req.entrypoint = null;
        } else if (eql(key, "Env")) {
            const list = (try strslice(a, v)) orelse return refuse(400, "the container's Env is not a list of strings");
            var kept: std.ArrayList([]const u8) = .empty;
            // A bare `NAME` is one the CLI found unset: Docker leaves it out.
            for (list) |e| if (std.mem.indexOfScalar(u8, e, '=') != null) try kept.append(a, e);
            req.env = kept.items;
        } else if (eql(key, "WorkingDir")) {
            req.workdir = stringOf(v) orelse return refuse(400, "the container's WorkingDir is not a string");
            if (req.workdir.len > 0 and req.workdir[0] != '/')
                return refuse(400, try std.fmt.allocPrint(a, "the working directory '{s}' is invalid, it needs to be an absolute path", .{req.workdir}));
        } else if (eql(key, "User")) {
            req.user = stringOf(v) orelse return refuse(400, "the container's User is not a string");
        } else if (eql(key, "Hostname")) {
            req.hostname = stringOf(v) orelse return refuse(400, "the container's Hostname is not a string");
            if (req.hostname.len > 63) return refuse(400, "the container's Hostname is longer than 63 characters");
        } else if (eql(key, "Labels")) {
            req.labels = (try labelsOf(a, v)) orelse return refuse(400, "the container's Labels are not an object of strings");
        } else if (eql(key, "StopTimeout")) {
            if (v == .integer and v.integer >= 0) req.stop_timeout = std.math.lossyCast(u32, v.integer) else if (v != .null)
                return refuse(400, "the container's StopTimeout is not a number of seconds");
        } else if (eql(key, "StopSignal")) {
            req.stop_signal = stringOf(v) orelse "";
            if (req.stop_signal.len > 0 and stopSignal(req.stop_signal) == null)
                return refuse(400, try std.fmt.allocPrint(a, "invalid signal: {s}", .{try clean(a, req.stop_signal)}));
        } else if (eql(key, "Tty")) {
            if (v == .bool) req.tty = v.bool else if (v != .null)
                return refuse(400, "the container's Tty is not a boolean");
        } else if (eql(key, "OpenStdin") or eql(key, "AttachStdin") or eql(key, "StdinOnce")) {
            if (!isZero(v)) return try notYet(a, "a container's stdin (docker run -i)");
        } else if (eql(key, "Volumes")) {
            // Anonymous ones (`-v /path`), taken last: a mount given for the path is the path's.
            anonymous = v;
        } else if (eql(key, "Healthcheck")) {
            req.health = switch (try api_health.parse(a, v)) {
                .ok => |c| c,
                .refused => |why| return refuse(why.status, why.message),
            };
        } else if (eql(key, "HostConfig")) {
            if (v == .null) continue;
            if (v != .object) return refuse(400, "the container's HostConfig is not an object");
            if (try hostConfig(a, v.object, &req)) |why| return why;
        } else if (eql(key, "NetworkingConfig")) {
            if (v == .null) continue;
            if (v != .object) return refuse(400, "the container's NetworkingConfig is not an object");
            endpoints = v.object.get("EndpointsConfig") orelse .null;
        } else if (eql(key, "AttachStdout") or eql(key, "AttachStderr") or eql(key, "ExposedPorts") or
            eql(key, "ArgsEscaped") or eql(key, "OnBuild") or eql(key, "Shell"))
        {
            // What only says how the client attaches, or describes the image: nothing to carry out.
        } else if (!isZero(v)) {
            return try notYet(a, try std.fmt.allocPrint(a, "the container option {s}", .{try clean(a, key)}));
        }
    }
    if (req.image.len == 0) return refuse(400, "the container's config names no Image");
    if (req.auto_remove and req.restart.kind != .no)
        return refuse(400, "can't create 'AutoRemove' container with restart policy");
    if (try anonymousOf(a, anonymous, &req)) |why| return why;
    if (try checkMounts(a, req)) |why| return why;
    req.joins = switch (try api_networks.parseJoins(a, req.network_mode, endpoints)) {
        .ok => |list| list,
        .refused => |why| return .{ .refused = why },
    };
    return .{ .ok = req };
}

/// `HostConfig`: what the container may have of the host. Null when it is all served.
fn hostConfig(a: Allocator, obj: std.json.ObjectMap, req: *Request) !?Parsed {
    var it = obj.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (eql(key, "AutoRemove")) {
            req.auto_remove = v == .bool and v.bool;
        } else if (eql(key, "NetworkMode")) {
            const mode = stringOf(v) orelse "";
            if (mode.len == 0 or eql(mode, "default") or eql(mode, "bridge")) continue;
            if (eql(mode, "host")) return refuse(400, "the host's network is not given to a container: " ++
                "it has the job's network, as the job's steps do");
            if (eql(mode, "none") or std.mem.startsWith(u8, mode, "container:")) return try notYet(a, try std.fmt.allocPrint(a, "the " ++
                "network {s} (docker run --network); a container has the job's network", .{try clean(a, mode)}));
            req.network_mode = mode;
        } else if (eql(key, "RestartPolicy")) {
            switch (try restartOf(a, v)) {
                .ok => |p| req.restart = p,
                .refused => |why| return refuse(400, why),
            }
        } else if (eql(key, "PortBindings")) {
            if (try portBindings(a, v, &req.ports)) |why| return why;
        } else if (eql(key, "LogConfig")) {
            const kind = if (v == .object) (if (v.object.get("Type")) |n| stringOf(n) orelse "" else "") else "";
            if (kind.len > 0 and !eql(kind, "json-file") and !eql(kind, "local"))
                return try notYet(a, try std.fmt.allocPrint(a, "the log driver {s}", .{try clean(a, kind)}));
        } else if (eql(key, "ShmSize")) {
            if (v == .integer and v.integer >= 0) req.shm_size = @intCast(v.integer) else if (v != .null)
                return refuse(400, "the container's ShmSize is not a number of bytes");
        } else if (eql(key, "ConsoleSize")) {
            // `[rows, columns]`, the size of the client's terminal for a TTY container's pty.
            if (v == .null) continue;
            if (v != .array or v.array.items.len != 2) return refuse(400, "the container's ConsoleSize is not two numbers");
            const rows = v.array.items[0];
            const cols = v.array.items[1];
            if (rows != .integer or cols != .integer) return refuse(400, "the container's ConsoleSize is not two numbers");
            req.rows = std.math.cast(u16, rows.integer) orelse return refuse(400, "the container's ConsoleSize is out of range");
            req.cols = std.math.cast(u16, cols.integer) orelse return refuse(400, "the container's ConsoleSize is out of range");
        } else if (eql(key, "ContainerIDFile")) {
            // The client's own concern.
        } else if (eql(key, "MemorySwappiness") or eql(key, "PidsLimit")) {
            // -1 is the CLI's "not given" for both, as 0 is.
            if (!isZero(v) and !(v == .integer and v.integer == -1))
                return try notYet(a, try std.fmt.allocPrint(a, "the container option HostConfig.{s}", .{key}));
        } else if (eql(key, "CgroupnsMode") or eql(key, "IpcMode") or eql(key, "PidMode") or
            eql(key, "UTSMode") or eql(key, "UsernsMode") or eql(key, "Isolation") or eql(key, "Runtime"))
        {
            const mode = stringOf(v) orelse "";
            if (mode.len == 0 or eql(mode, "private") or eql(mode, "default") or eql(mode, "runc") or
                (eql(key, "IpcMode") and eql(mode, "shareable"))) continue;
            if (eql(mode, "host")) return refuse(400, try std.fmt.allocPrint(a, "{s} host is not given to a " ++
                "container: a container is a sandbox like any step's", .{key}));
            return try notYet(a, try std.fmt.allocPrint(a, "{s} {s}", .{ key, try clean(a, mode) }));
        } else if (eql(key, "Privileged")) {
            if (!isZero(v)) return refuse(400, "privileged containers are not allowed: a container is a " ++
                "sandbox like any step's, with the same capabilities and seccomp filter");
        } else if (eql(key, "CapAdd")) {
            if (!isZero(v)) return refuse(400, "added capabilities (--cap-add) are not allowed: a container " ++
                "has the capabilities a step has");
        } else if (eql(key, "Devices") or eql(key, "DeviceRequests")) {
            if (isZero(v)) continue;
            if (v != .array) return refuse(400, try std.fmt.allocPrint(a, "the container's {s} is not a list", .{key}));
            for (v.array.items) |item| {
                if (item != .object) return refuse(400, try std.fmt.allocPrint(a, "the container's {s} is not a list of objects", .{key}));
                const why = if (eql(key, "Devices")) device(item.object, req) else gpus(item.object, req);
                if (why) |w| return refuse(400, try std.fmt.allocPrint(a, "the host's devices are not given to a container but " ++
                    "for /dev/kvm and GPUs: this one {s}", .{w}));
            }
        } else if (eql(key, "DeviceCgroupRules")) {
            if (!isZero(v)) return refuse(400, "device rules (--device-cgroup-rule) are not given to a container: " ++
                "it has no device but those it names");
        } else if (eql(key, "CgroupParent") or eql(key, "Cgroup")) {
            if (!isZero(v)) return refuse(400, "a container's cgroup is the job's");
        } else if (eql(key, "Binds")) {
            if (try bindsOf(a, v, req)) |why| return why;
        } else if (eql(key, "Mounts")) {
            if (try mountsOf(a, v, req)) |why| return why;
        } else if (eql(key, "VolumesFrom") or eql(key, "VolumeDriver")) {
            if (!isZero(v)) return try notYet(a, "another container's volumes or another driver's " ++
                "(--volumes-from, --volume-driver); named volumes (docker run -v name:/path) are served");
        } else if (eql(key, "SecurityOpt")) {
            if (v == .null) continue;
            if (v != .array) return refuse(400, "the container's SecurityOpt is not a list of strings");
            // `no-new-privileges` is carried out; any other option is not.
            for (v.array.items) |opt| {
                const text = stringOf(opt) orelse
                    return refuse(400, "the container's SecurityOpt is not a list of strings");
                req.no_new_privs = container_options.noNewPrivileges(text) orelse
                    return try notYet(a, "security options (--security-opt) other than no-new-privileges: " ++
                        "a container has a step's seccomp filter and capabilities");
            }
        } else if (!isZero(v)) {
            return try notYet(a, try std.fmt.allocPrint(a, "the container option HostConfig.{s}", .{try clean(a, key)}));
        }
    }
    return null;
}

/// One of `Devices`: what `--device` says, in three fields. Why not, or null.
fn device(o: std.json.ObjectMap, req: *Request) ?[]const u8 {
    const host = stringOf(o.get("PathOnHost") orelse .null) orelse "";
    const at = stringOf(o.get("PathInContainer") orelse .null) orelse "";
    const permissions = stringOf(o.get("CgroupPermissions") orelse .null) orelse "";
    return devices.askDevice(&req.devices, host, if (at.len > 0) at else host, if (permissions.len > 0) permissions else "rwm");
}

/// One of `DeviceRequests`, as the CLI makes them of `--gpus`: `Count` (-1 for all) or `DeviceIDs`.
fn gpus(o: std.json.ObjectMap, req: *Request) ?[]const u8 {
    if (req.devices.gpus != .none) return "names GPUs twice";
    const driver = stringOf(o.get("Driver") orelse .null) orelse "";
    if (driver.len > 0 and !eql(driver, "nvidia")) return "names a driver other than nvidia";
    if (!isZero(o.get("Options") orelse .null)) return "has options, which are not carried out";
    var asked = false;
    const sets = o.get("Capabilities") orelse .null;
    if (sets == .array) for (sets.array.items) |set| {
        if (set != .array) return "has capabilities that are not lists";
        for (set.array.items) |c| {
            if (!devices.capability(stringOf(c) orelse "")) return devices.only_compute;
            asked = true;
        }
    };
    if (!asked) return "is a request for something other than a GPU";
    const ids = o.get("DeviceIDs") orelse .null;
    if (!isZero(ids)) {
        if (ids != .array) return devices.by_number;
        var cards: u64 = 0;
        for (ids.array.items) |id| cards |= devices.cardBit(stringOf(id) orelse "") orelse return devices.by_number;
        req.devices.gpus = .{ .cards = cards };
        return null;
    }
    const count = o.get("Count") orelse return "names no GPUs";
    if (count != .integer) return "has a count that is not a number";
    req.devices.gpus = if (count.integer == -1) .all else .{ .count = std.math.cast(u32, count.integer) orelse return "has a count of GPUs below 1" };
    return if (count.integer == 0) "has a count of GPUs below 1" else null;
}

/// `-p`: a container has the job's network, so its ports are on the job's addresses already. A
/// port published as itself asks for nothing more; one under another number (`-p 8080:8888`) is
/// relayed from the job's loopback while the container runs (`api_run.zig`). A bare `-p 8888`
/// is the port as itself: the job's network has no other host to pick a port on.
fn portBindings(a: Allocator, v: std.json.Value, out: *[]const Port) !?Parsed {
    if (v == .null) return null;
    if (v != .object) return refuse(400, "the container's PortBindings is not an object");
    var ports: std.ArrayList(Port) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const spec = kv.key_ptr.*;
        const slash = std.mem.indexOfScalar(u8, spec, '/') orelse spec.len;
        const port = spec[0..slash];
        const proto: Port.Proto = if (slash == spec.len) .tcp else std.meta.stringToEnum(Port.Proto, spec[slash + 1 ..]) orelse
            return refuse(400, try std.fmt.allocPrint(a, "invalid proto '{s}'", .{try clean(a, spec[slash + 1 ..])}));
        const container = parsePort(port) orelse
            return refuse(400, try std.fmt.allocPrint(a, "invalid containerPort: {s}", .{try clean(a, port)}));
        const binds = kv.value_ptr.*;
        if (binds == .null) continue;
        if (binds != .array) return refuse(400, "a port's bindings are not a list");
        for (binds.array.items) |b| {
            if (b != .object) return refuse(400, "a port binding is not an object");
            const host_port = if (b.object.get("HostPort")) |h| stringOf(h) orelse "" else "";
            const host_ip = if (b.object.get("HostIp")) |h| stringOf(h) orelse "" else "";
            if (host_ip.len > 0 and !eql(host_ip, "0.0.0.0") and !eql(host_ip, "127.0.0.1") and !eql(host_ip, "::"))
                return try notYet(a, try std.fmt.allocPrint(a, "publishing on the address {s}", .{try clean(a, host_ip)}));
            const host = if (host_port.len == 0) container else parsePort(host_port) orelse
                return try notYet(a, try std.fmt.allocPrint(a, "publishing port {s} as {s} (docker run -p)", .{ try clean(a, port), try clean(a, host_port) }));
            const p: Port = .{ .host = host, .container = container, .proto = proto };
            if (p.relayed() and proto != .tcp)
                return try notYet(a, try std.fmt.allocPrint(a, "publishing the {t} port {d} as {d} (docker run -p); a container " ++
                    "has the job's network, where it is reachable on {d} itself", .{ proto, container, host, container }));
            // One port on two addresses (`0.0.0.0` and `::`) is one binding here, where both are
            // the job's; two ports on one host port could not both listen, as Docker's start says.
            const dup = for (ports.items) |o| {
                if (o.host != host or o.proto != proto) continue;
                if (o.container == container) break true;
                return refuse(400, try std.fmt.allocPrint(a, "Bind for 0.0.0.0:{d} failed: port is already allocated", .{host}));
            } else false;
            if (!dup) try ports.append(a, p);
        }
    }
    out.* = ports.items;
    return null;
}

/// `HostConfig.Binds`, Docker's `SRC:DST[:OPTIONS]`, each as Docker's Linux parser takes it
/// (`volume/mounts/linux_parser.go`): SRC absolute (a name is a named volume), DST absolute and not
/// `/`, OPTIONS a comma list of `ro`, `rw`, `z`, `Z`, a propagation, `nocopy` and the consistency
/// modes Docker takes and does nothing with on Linux.
fn bindsOf(a: Allocator, v: std.json.Value, req: *Request) !?Parsed {
    if (v == .null) return null;
    if (v != .array) return refuse(400, "the container's Binds is not a list of strings");
    var binds: std.ArrayList(Bind) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        const spec = stringOf(item) orelse return refuse(400, "the container's Binds is not a list of strings");
        var parts: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, spec, ':');
        while (it.next()) |p| try parts.append(a, p);
        if (parts.items.len < 2 or parts.items.len > 3 or parts.items[0].len == 0 or parts.items[1].len == 0)
            return refuse(400, try std.fmt.allocPrint(a, "invalid volume specification: '{s}'", .{try clean(a, spec)}));
        const src = parts.items[0];
        if (src[0] != '/') {
            if (try namedVolume(a, spec, parts.items, req)) |why| return why;
            continue;
        }
        var b: Bind = .{ .src = try cleanPath(a, src), .dst = "", .make = true };
        b.dst = switch (try targetOf(a, parts.items[1])) {
            .ok => |t| t,
            .refused => |why| return refuse(400, try std.fmt.allocPrint(a, "invalid volume specification: '{s}': {s}", .{ try clean(a, spec), why })),
        };
        if (parts.items.len == 3) {
            var opts = std.mem.splitScalar(u8, parts.items[2], ',');
            var rw_seen = false;
            while (opts.next()) |opt| {
                if (eql(opt, "ro") or eql(opt, "rw")) {
                    if (rw_seen) return refuse(400, try std.fmt.allocPrint(a, "invalid mode: {s}", .{try clean(a, parts.items[2])}));
                    rw_seen = true;
                    b.read_only = eql(opt, "ro");
                } else if (eql(opt, "z") or eql(opt, "Z")) {
                    try warnings.append(a, try std.fmt.allocPrint(a, "the SELinux relabel '{s}' of the bind mount at {s} " ++
                        "is ignored: zig-runner's sandboxes have no SELinux labels, as Docker on a host without SELinux", .{ opt, b.dst }));
                } else if (eql(opt, "private") or eql(opt, "rprivate")) {
                    // What a bind is here, as Docker's is by default.
                } else if (eql(opt, "shared") or eql(opt, "rshared") or eql(opt, "slave") or eql(opt, "rslave")) {
                    return try notYet(a, try std.fmt.allocPrint(a, "the mount propagation {s} (docker run -v ...:{s}); a bind " ++
                        "mount is private, as Docker's is by default", .{ opt, opt }));
                } else if (eql(opt, "consistent") or eql(opt, "cached") or eql(opt, "delegated")) {
                    // Docker for Mac's; Docker on Linux takes them and does nothing.
                } else {
                    // `nocopy` among them: a volume's, never a bind's.
                    return refuse(400, try std.fmt.allocPrint(a, "invalid mode: {s}", .{try clean(a, parts.items[2])}));
                }
            }
        }
        try binds.append(a, b);
    }
    req.binds = try std.mem.concat(a, Bind, &.{ req.binds, binds.items });
    req.warnings = try std.mem.concat(a, []const u8, &.{ req.warnings, warnings.items });
    return null;
}

/// `NAME:DST[:OPTIONS]` of `HostConfig.Binds`: a volume of the job's, made if there is none.
fn namedVolume(a: Allocator, spec: []const u8, parts: []const []const u8, req: *Request) !?Parsed {
    if (try api_volumes.badName(a, parts[0])) |why| return refuse(400, why);
    var m: api_volumes.Mount = .{ .volume = parts[0], .dst = "" };
    m.dst = switch (try targetOf(a, parts[1])) {
        .ok => |t| t,
        .refused => |why| return refuse(400, try std.fmt.allocPrint(a, "invalid volume specification: '{s}': {s}", .{ try clean(a, spec), why })),
    };
    if (parts.len == 3) {
        var opts = std.mem.splitScalar(u8, parts[2], ',');
        while (opts.next()) |opt| {
            if (eql(opt, "ro")) {
                m.read_only = true;
            } else if (eql(opt, "nocopy")) {
                m.nocopy = true;
            } else if (!eql(opt, "rw") and !eql(opt, "z") and !eql(opt, "Z")) {
                // Its SELinux label is a volume's own on Docker, and nothing here. A propagation is
                // a bind's.
                return refuse(400, try std.fmt.allocPrint(a, "invalid mode: {s}", .{try clean(a, parts[2])}));
            }
        }
    }
    req.volumes = try std.mem.concat(a, api_volumes.Mount, &.{ req.volumes, &.{m} });
    return null;
}

/// `Volumes`: an anonymous volume at each path that no other mount has, as Docker makes them.
fn anonymousOf(a: Allocator, v: std.json.Value, req: *Request) !?Parsed {
    if (v == .null) return null;
    if (v != .object) return refuse(400, "the container's Volumes are not an object");
    var out: std.ArrayList(api_volumes.Mount) = .empty;
    var it = v.object.iterator();
    next: while (it.next()) |kv| {
        if (kv.key_ptr.len == 0) return refuse(400, "invalid volume specification: ''");
        const at = switch (try targetOf(a, kv.key_ptr.*)) {
            .ok => |t| t,
            .refused => |why| return refuse(400, try std.fmt.allocPrint(a, "invalid volume specification: '{s}': {s}", .{ try clean(a, kv.key_ptr.*), why })),
        };
        for (req.binds) |b| if (eql(b.dst, at)) continue :next;
        for (req.volumes) |o| if (eql(o.dst, at)) continue :next;
        try out.append(a, .{ .volume = "", .dst = at, .anonymous = true });
    }
    req.volumes = try std.mem.concat(a, api_volumes.Mount, &.{ req.volumes, out.items });
    return null;
}

/// `HostConfig.Mounts`: `type=bind` and `type=volume` ones are served; a missing source of a bind
/// is refused, as Docker's `--mount` refuses one.
fn mountsOf(a: Allocator, v: std.json.Value, req: *Request) !?Parsed {
    if (v == .null) return null;
    if (v != .array) return refuse(400, "the container's Mounts is not a list");
    var binds: std.ArrayList(Bind) = .empty;
    var volumes: std.ArrayList(api_volumes.Mount) = .empty;
    for (v.array.items) |m| {
        if (m != .object) return refuse(400, "a mount is not an object");
        var kind: []const u8 = "";
        var src: []const u8 = "";
        var dst: []const u8 = "";
        var read_only = false;
        var nocopy = false;
        var it = m.object.iterator();
        while (it.next()) |kv| {
            const key = kv.key_ptr.*;
            const val = kv.value_ptr.*;
            if (eql(key, "Type")) {
                kind = stringOf(val) orelse return refuse(400, "a mount's Type is not a string");
            } else if (eql(key, "Source")) {
                src = stringOf(val) orelse return refuse(400, "a mount's Source is not a string");
            } else if (eql(key, "Target")) {
                dst = stringOf(val) orelse return refuse(400, "a mount's Target is not a string");
            } else if (eql(key, "ReadOnly")) {
                if (val == .bool) read_only = val.bool else if (val != .null) return refuse(400, "a mount's ReadOnly is not a boolean");
            } else if (eql(key, "Consistency")) {
                // Docker for Mac's; nothing on Linux.
            } else if (eql(key, "BindOptions")) {
                if (try bindOptions(a, val)) |why| return why;
            } else if (eql(key, "VolumeOptions")) {
                if (val == .null) continue;
                if (val != .object) return refuse(400, "a mount's VolumeOptions is not an object");
                var opts = val.object.iterator();
                while (opts.next()) |o| {
                    if (eql(o.key_ptr.*, "NoCopy")) nocopy = o.value_ptr.* == .bool and o.value_ptr.bool //
                    else if (!isZero(o.value_ptr.*)) return try notYet(a, try std.fmt.allocPrint(a, "the volume option {s} " ++
                        "(--mount type=volume,volume-...)", .{try clean(a, o.key_ptr.*)}));
                }
            } else if (!isZero(val)) {
                return try notYet(a, try std.fmt.allocPrint(a, "the mount option {s}", .{try clean(a, key)}));
            }
        }
        if (eql(kind, "volume")) {
            if (dst.len == 0) return refuse(400, "invalid mount config for type \"volume\": field Target must not be empty");
            if (src.len > 0) if (try api_volumes.badName(a, src)) |why| return refuse(400, why);
            const at = switch (try targetOf(a, dst)) {
                .ok => |t| t,
                .refused => |why| return refuse(400, why),
            };
            try volumes.append(a, .{ .volume = src, .dst = at, .read_only = read_only, .nocopy = nocopy, .anonymous = src.len == 0 });
            continue;
        }
        if (!eql(kind, "bind")) return try notYet(a, try std.fmt.allocPrint(a, "mounts of type {s} (--mount type={s}); " ++
            "a bind mount (--mount type=bind) and a volume (type=volume) are served", .{ try clean(a, kind), try clean(a, kind) }));
        if (src.len == 0) return refuse(400, "invalid mount config for type \"bind\": field Source must not be empty");
        if (dst.len == 0) return refuse(400, "invalid mount config for type \"bind\": field Target must not be empty");
        if (src[0] != '/') return refuse(400, try std.fmt.allocPrint(a, "invalid mount config for type \"bind\": invalid " ++
            "mount path: '{s}' mount path must be absolute", .{try clean(a, src)}));
        const at = switch (try targetOf(a, dst)) {
            .ok => |t| t,
            .refused => |why| return refuse(400, why),
        };
        try binds.append(a, .{ .src = try cleanPath(a, src), .dst = at, .read_only = read_only });
    }
    req.binds = try std.mem.concat(a, Bind, &.{ req.binds, binds.items });
    req.volumes = try std.mem.concat(a, api_volumes.Mount, &.{ req.volumes, volumes.items });
    return null;
}

/// A `--mount`'s `BindOptions`: a private, recursive bind is what one is here.
fn bindOptions(a: Allocator, v: std.json.Value) !?Parsed {
    if (v == .null) return null;
    if (v != .object) return refuse(400, "a mount's BindOptions is not an object");
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const val = kv.value_ptr.*;
        if (eql(key, "Propagation")) {
            const p = stringOf(val) orelse "";
            if (p.len > 0 and !eql(p, "private") and !eql(p, "rprivate"))
                return try notYet(a, try std.fmt.allocPrint(a, "the mount propagation {s} (--mount bind-propagation); a " ++
                    "bind mount is private, as Docker's is by default", .{try clean(a, p)}));
        } else if (eql(key, "ReadOnlyForceRecursive")) {
            // What `readonly` is here: every mount below the source read-only too.
        } else if (!isZero(val)) {
            return try notYet(a, try std.fmt.allocPrint(a, "the bind option {s} (--mount bind-...); a bind mount " ++
                "is recursive, read-only throughout when asked to be", .{try clean(a, key)}));
        }
    }
    return null;
}

/// A mount's target, clean, or Docker's reason to refuse it.
fn targetOf(a: Allocator, dst: []const u8) !union(enum) { ok: []const u8, refused: []const u8 } {
    if (dst[0] != '/') return .{ .refused = try std.fmt.allocPrint(a, "invalid mount path: '{s}' mount path must be absolute", .{try clean(a, dst)}) };
    const at = try cleanPath(a, dst);
    if (at.len == 1) return .{ .refused = "invalid specification: destination can't be '/'" };
    return .{ .ok = at };
}

/// `path` (absolute) as Go's `filepath.Clean` makes it, as Docker's parser does: no empty or `.`
/// part, and each `..` taken back lexically, never above `/`.
fn cleanPath(a: Allocator, path: []const u8) ![]const u8 {
    std.debug.assert(path.len > 0 and path[0] == '/');
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| {
        if (eql(p, ".")) continue;
        if (eql(p, "..")) {
            _ = parts.pop();
            continue;
        }
        try parts.append(a, p);
    }
    if (parts.items.len == 0) return "/";
    var out: std.ArrayList(u8) = .empty;
    for (parts.items) |p| {
        try out.append(a, '/');
        try out.appendSlice(a, p);
    }
    return out.items;
}

/// The mounts together, as Docker's create checks them, and what the sandbox may not have: two at
/// one target, a target the sandbox mounts itself (`/proc`, `/sys`, `/dev`, and the files it
/// puts in `/etc`) or one inside another mount's, a bind's source in the step's `/proc`, `/sys` or
/// `/dev`.
fn checkMounts(a: Allocator, req: Request) !?Parsed {
    if (req.binds.len + req.volumes.len > max_mounts) return refuse(400, std.fmt.comptimePrint("more than {d} mounts", .{max_mounts}));
    const targets = try a.alloc([]const u8, req.binds.len + req.volumes.len);
    for (req.binds, targets[0..req.binds.len]) |b, *t| t.* = b.dst;
    for (req.volumes, targets[req.binds.len..]) |v, *t| t.* = v.dst;
    for (targets, 0..) |dst, i| {
        for (targets[0..i]) |o| {
            if (eql(o, dst)) return refuse(400, try std.fmt.allocPrint(a, "Duplicate mount point: {s}", .{dst}));
            if (container_options.under(dst, o) or container_options.under(o, dst))
                return try notYet(a, try std.fmt.allocPrint(a, "a mount inside another ({s} and {s})", .{ o, dst }));
        }
        for ([_][]const u8{ "/proc", "/sys", "/dev" }) |t| if (container_options.under(dst, t))
            return refuse(400, try std.fmt.allocPrint(a, "the mount at {s} is inside {s}, which the sandbox mounts itself", .{ dst, t }));
        for ([_][]const u8{ "/etc/hosts", "/etc/resolv.conf", "/etc/hostname" }) |f| {
            if (eql(dst, f) or container_options.under(f, dst)) return refuse(400, try std.fmt.allocPrint(a, "the " ++
                "mount at {s} would cover {s}, which the sandbox puts in place itself", .{ dst, f }));
        }
    }
    for (req.binds) |b| for ([_][]const u8{ "/proc", "/sys", "/dev" }) |t| if (container_options.under(b.src, t))
        return refuse(400, try std.fmt.allocPrint(a, "the bind mount's source {s} is in the step's {s}, which a container is not given", .{ b.src, t }));
    return null;
}

/// A port number, 1 to 65535.
fn parsePort(text: []const u8) ?u16 {
    const n = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (n == 0) null else n;
}

/// Whether a JSON value asks for nothing: `null`, `false`, `0`, `""`, or a list or object of only
/// such values (as `RestartPolicy {"Name":"","MaximumRetryCount":0}` or `ConsoleSize [0,0]`).
pub fn isZero(v: std.json.Value) bool {
    return switch (v) {
        .null => true,
        .bool => |b| !b,
        .integer => |i| i == 0,
        .float => |f| f == 0,
        .number_string => |s| eql(s, "0"),
        .string => |s| s.len == 0,
        .array => |arr| for (arr.items) |item| {
            if (!isZero(item)) break false;
        } else true,
        .object => |obj| blk: {
            var it = obj.iterator();
            while (it.next()) |kv| if (!isZero(kv.value_ptr.*)) break :blk false;
            break :blk true;
        },
    };
}

/// Docker's `strslice`: a list of strings, or one string, or null (an empty list). Null when it is
/// none of those.
pub fn strslice(a: Allocator, v: std.json.Value) !?[]const []const u8 {
    switch (v) {
        .null => return &.{},
        .string => |s| {
            const one = try a.alloc([]const u8, 1);
            one[0] = s;
            return one;
        },
        .array => |arr| {
            const out = try a.alloc([]const u8, arr.items.len);
            for (arr.items, out) |item, *o| o.* = stringOf(item) orelse return null;
            return out;
        },
        else => return null,
    }
}

pub fn labelsOf(a: Allocator, v: std.json.Value) !?[]const Label {
    if (v == .null) return &.{};
    if (v != .object) return null;
    var out: std.ArrayList(Label) = .empty;
    var it = v.object.iterator();
    while (it.next()) |kv| try out.append(a, .{ .name = kv.key_ptr.*, .value = stringOf(kv.value_ptr.*) orelse return null });
    return out.items;
}

pub fn stringOf(v: std.json.Value) ?[]const u8 {
    return switch (v) {
        .string => |s| s,
        .null => "",
        else => null,
    };
}

pub fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn refuse(status: u16, message: []const u8) Parsed {
    return .{ .refused = .{ .status = status, .message = message } };
}

fn notYet(a: Allocator, what: []const u8) !Parsed {
    return refuse(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: {s}", .{what}));
}

const ExecParsed = union(enum) {
    ok: container_exec.Request,
    refused: container_exec.Refusal,
};

/// `POST /containers/{id}/exec`'s body (Docker's `ExecConfig`), as the docker CLI sends it: each
/// option carried out or refused by name, as a create's (`parseCreate`).
pub fn parseExec(a: Allocator, body: []const u8) !ExecParsed {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
        return execRefused(400, "the exec's config is not JSON");
    if (root != .object) return execRefused(400, "the exec's config is not a JSON object");
    var req: container_exec.Request = .{ .argv = &.{} };
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (eql(key, "Cmd")) {
            req.argv = (try strslice(a, v)) orelse return execRefused(400, "the exec's Cmd is not a list of strings");
        } else if (eql(key, "Env")) {
            const list = (try strslice(a, v)) orelse return execRefused(400, "the exec's Env is not a list of strings");
            var kept: std.ArrayList([]const u8) = .empty;
            // A bare `NAME` is one the CLI found unset: Docker leaves it out.
            for (list) |e| if (std.mem.indexOfScalar(u8, e, '=') != null) try kept.append(a, e);
            req.env = kept.items;
        } else if (eql(key, "User")) {
            req.user = stringOf(v) orelse return execRefused(400, "the exec's User is not a string");
        } else if (eql(key, "WorkingDir")) {
            req.workdir = stringOf(v) orelse return execRefused(400, "the exec's WorkingDir is not a string");
            if (req.workdir.len > 0 and req.workdir[0] != '/')
                return execRefused(400, try std.fmt.allocPrint(a, "the working directory '{s}' is invalid, it needs to be an absolute path", .{try clean(a, req.workdir)}));
        } else if (eql(key, "Tty") or eql(key, "AttachStdin") or eql(key, "AttachStdout") or eql(key, "AttachStderr")) {
            if (v != .bool and v != .null) return execRefused(400, try std.fmt.allocPrint(a, "the exec's {s} is not a boolean", .{key}));
            const on = v == .bool and v.bool;
            if (eql(key, "Tty")) req.tty = on else if (eql(key, "AttachStdin")) req.stdin = on else if (eql(key, "AttachStdout")) req.stdout = on else req.stderr = on;
        } else if (eql(key, "ConsoleSize")) {
            // `[rows, columns]`, the client's terminal, for a TTY exec's pty.
            if (v == .null) continue;
            if (v != .array or v.array.items.len != 2) return execRefused(400, "the exec's ConsoleSize is not two numbers");
            const rows = v.array.items[0];
            const cols = v.array.items[1];
            if (rows != .integer or cols != .integer) return execRefused(400, "the exec's ConsoleSize is not two numbers");
            req.rows = std.math.cast(u16, rows.integer) orelse return execRefused(400, "the exec's ConsoleSize is out of range");
            req.cols = std.math.cast(u16, cols.integer) orelse return execRefused(400, "the exec's ConsoleSize is out of range");
        } else if (eql(key, "Privileged")) {
            if (!isZero(v)) return execRefused(400, "a privileged exec is not allowed: an exec has the " ++
                "capabilities and seccomp filter of the container's own processes");
        } else if (eql(key, "Detach") or eql(key, "DetachKeys")) {
            // How the client attaches (a start's `Detach` is the one that counts); the keys only
            // matter to an interactive client, whose own they are.
        } else if (!isZero(v)) {
            return execRefused(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: the exec option {s}", .{try clean(a, key)}));
        }
    }
    if (req.argv.len == 0) return execRefused(400, "No exec command specified");
    return .{ .ok = req };
}

fn execRefused(status: u16, message: []const u8) ExecParsed {
    return .{ .refused = .{ .status = status, .message = message } };
}

/// A client's text, cut and printable, for a message.
pub fn clean(a: Allocator, text: []const u8) ![]const u8 {
    const cut = text[0..@min(text.len, 100)];
    const out = try a.dupe(u8, cut);
    for (out) |*ch| if (ch.* < ' ' or ch.* >= 127) {
        ch.* = '?';
    };
    return out;
}

/// What a container of `img` asked for by `req` runs, as Docker decides it: an entrypoint of the
/// request's replaces the image's and drops its command; a command of the request's replaces
/// the image's; the env and the labels are the image's with the request's over them; the hostname
/// is the given one or the container's short ID (`short_id`).
pub fn configFor(a: Allocator, req: Request, img: *const docker_images.Image, short_id: []const u8) !Config {
    const entrypoint = req.entrypoint orelse img.config.entrypoint;
    // `--entrypoint ""` is no entrypoint.
    const ep = if (entrypoint.len == 1 and entrypoint[0].len == 0) &[_][]const u8{} else entrypoint;
    const cmd: []const []const u8 = if (req.cmd) |c| (if (c.len > 0) c else if (req.entrypoint != null) &.{} else img.config.cmd) else if (req.entrypoint != null) &.{} else img.config.cmd;
    var env: std.ArrayList([]const u8) = .empty;
    for (img.config.env) |e| try putEnv(a, &env, e);
    for (req.env) |e| try putEnv(a, &env, e);
    if (!hasEnv(env.items, "PATH")) try env.append(a, "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
    const hostname = if (req.hostname.len > 0) req.hostname else short_id;
    if (!hasEnv(env.items, "HOSTNAME")) try env.append(a, try std.fmt.allocPrint(a, "HOSTNAME={s}", .{hostname}));
    // As Docker sets it for a TTY container, unless the image or the request does.
    if (req.tty and !hasEnv(env.items, "TERM")) try env.append(a, "TERM=xterm");
    var labels: std.ArrayList(Label) = .empty;
    for (img.config.labels) |l| if (!hasLabel(req.labels, l.name)) try labels.append(a, l);
    try labels.appendSlice(a, req.labels);
    return .{
        .image = req.image,
        .image_id = img.id,
        .lowers = img.lowers,
        .entrypoint = ep,
        .cmd = cmd,
        .argv = try std.mem.concat(a, []const u8, &.{ ep, cmd }),
        .env = env.items,
        .workdir = if (req.workdir.len > 0) req.workdir else if (img.config.workdir.len > 0) img.config.workdir else "/",
        .user = if (req.user.len > 0) req.user else img.config.user,
        .hostname = hostname,
        .labels = labels.items,
        .auto_remove = req.auto_remove,
        .shm_size = req.shm_size,
        .stop_timeout = req.stop_timeout,
        .stop_signal = if (req.stop_signal.len > 0) req.stop_signal else img.config.declared.stop_signal,
        .no_new_privs = req.no_new_privs,
        .devices = req.devices,
        .ports = req.ports,
        .tty = req.tty,
        .rows = req.rows,
        .cols = req.cols,
        .binds = req.binds,
        .volumes = req.volumes,
        .network_mode = if (req.network_mode.len > 0 and !eql(req.network_mode, "default")) req.network_mode else api_networks.default_name,
        .joins = req.joins,
        .health = api_health.over(req.health, img.config.healthcheck),
        .restart = req.restart,
    };
}

fn putEnv(a: Allocator, env: *std.ArrayList([]const u8), kv: []const u8) !void {
    const eq = std.mem.indexOfScalar(u8, kv, '=') orelse return;
    for (env.items) |*have| if (std.mem.startsWith(u8, have.*, kv[0 .. eq + 1])) {
        have.* = kv;
        return;
    };
    try env.append(a, kv);
}

fn hasLabel(labels: []const Label, name: []const u8) bool {
    for (labels) |l| if (eql(l.name, name)) return true;
    return false;
}

fn hasEnv(env: []const []const u8, name: []const u8) bool {
    for (env) |e| if (e.len > name.len and std.mem.startsWith(u8, e, name) and e[name.len] == '=') return true;
    return false;
}

// --- tests ---

const testing = std.testing;

const test_image_id = "sha256:1111111111111111111111111111111111111111111111111111111111111111";

/// The create body the docker CLI 29.1.3 sends for `docker run --rm alpine echo hi`, recorded from
/// it against a stand-in socket.
const cli_create =
    \\{"Hostname":"","Domainname":"","User":"","AttachStdin":false,"AttachStdout":true,"AttachStderr":true,"Tty":false,"OpenStdin":false,"StdinOnce":false,"Env":null,"Cmd":["echo","hi"],"Image":"alpine","Volumes":{},"WorkingDir":"","Entrypoint":null,"Labels":{},"HostConfig":{"Binds":null,"ContainerIDFile":"","LogConfig":{"Type":"","Config":{}},"NetworkMode":"default","PortBindings":{},"RestartPolicy":{"Name":"no","MaximumRetryCount":0},"AutoRemove":true,"VolumeDriver":"","VolumesFrom":null,"ConsoleSize":[0,0],"CapAdd":null,"CapDrop":null,"CgroupnsMode":"","Dns":null,"DnsOptions":[],"DnsSearch":[],"ExtraHosts":null,"GroupAdd":null,"IpcMode":"","Cgroup":"","Links":null,"OomScoreAdj":0,"PidMode":"","Privileged":false,"PublishAllPorts":false,"ReadonlyRootfs":false,"SecurityOpt":null,"UTSMode":"","UsernsMode":"","ShmSize":0,"Isolation":"","CpuShares":0,"Memory":0,"NanoCpus":0,"CgroupParent":"","BlkioWeight":0,"BlkioWeightDevice":[],"BlkioDeviceReadBps":[],"BlkioDeviceWriteBps":[],"BlkioDeviceReadIOps":[],"BlkioDeviceWriteIOps":[],"CpuPeriod":0,"CpuQuota":0,"CpuRealtimePeriod":0,"CpuRealtimeRuntime":0,"CpusetCpus":"","CpusetMems":"","Devices":[],"DeviceCgroupRules":null,"DeviceRequests":null,"MemoryReservation":0,"MemorySwap":0,"MemorySwappiness":-1,"OomKillDisable":false,"PidsLimit":0,"Ulimits":[],"CpuCount":0,"CpuPercent":0,"IOMaximumIOps":0,"IOMaximumBandwidth":0,"MaskedPaths":null,"ReadonlyPaths":null},"NetworkingConfig":{"EndpointsConfig":{"default":{"IPAMConfig":null,"Links":null,"Aliases":null,"DriverOpts":null,"GwPriority":0,"NetworkID":"","EndpointID":"","Gateway":"","IPAddress":"","MacAddress":"","IPPrefixLen":0,"IPv6Gateway":"","GlobalIPv6Address":"","GlobalIPv6PrefixLen":0,"DNSNames":null}}}}
;

fn parsedOk(a: Allocator, body: []const u8) !Request {
    return switch (try parseCreate(a, body)) {
        .ok => |r| r,
        .refused => |r| {
            std.debug.print("ERROR refused {d}: {s}\n", .{ r.status, r.message });
            return error.TestUnexpectedResult;
        },
    };
}

fn expectRefused(a: Allocator, body: []const u8, status: u16, needle: []const u8) !void {
    switch (try parseCreate(a, body)) {
        .ok => {
            std.debug.print("ERROR accepted: {s}\n", .{body});
            return error.TestUnexpectedResult;
        },
        .refused => |r| {
            errdefer std.debug.print("ERROR for {s}: {d} {s}\n", .{ body, r.status, r.message });
            try testing.expectEqual(status, r.status);
            try testing.expect(std.mem.indexOf(u8, r.message, needle) != null);
        },
    }
}

test "docker api containers: the docker CLI's create of docker run --rm is served, every option it did not give at its zero" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try parsedOk(a, cli_create);
    try testing.expectEqualStrings("alpine", req.image);
    try testing.expectEqualDeep(@as(?[]const []const u8, &.{ "echo", "hi" }), req.cmd);
    try testing.expectEqual(@as(?[]const []const u8, null), req.entrypoint);
    try testing.expect(req.auto_remove);
}

test "docker api containers: -p under another number is kept to be relayed; as itself, or bare, it is the container's own port" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `docker run -p 8080:8888 -p 8443:9999 -p 5432 -p 53:53/udp`, as the CLI sends it, with one
    // port on both of Docker's addresses.
    const req = try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{" ++
        "\"8888/tcp\":[{\"HostIp\":\"\",\"HostPort\":\"8080\"}]," ++
        "\"9999/tcp\":[{\"HostIp\":\"0.0.0.0\",\"HostPort\":\"8443\"},{\"HostIp\":\"::\",\"HostPort\":\"8443\"}]," ++
        "\"5432/tcp\":[{\"HostIp\":\"\",\"HostPort\":\"\"}]," ++
        "\"53/udp\":[{\"HostIp\":\"\",\"HostPort\":\"53\"}]}}}");
    try testing.expectEqual(@as(usize, 4), req.ports.len);
    var relayed: usize = 0;
    for (req.ports) |p| {
        if (p.relayed()) relayed += 1;
        switch (p.container) {
            8888 => try testing.expectEqual(@as(u16, 8080), p.host),
            9999 => try testing.expectEqual(@as(u16, 8443), p.host),
            5432 => try testing.expectEqual(@as(u16, 5432), p.host),
            53 => try testing.expectEqual(Port.Proto.udp, p.proto),
            else => return error.TestUnexpectedResult,
        }
    }
    try testing.expectEqual(@as(usize, 2), relayed);
}

test "docker api containers: what a container may never have is 400, what is not built yet 501, each by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { body: []const u8, status: u16, says: []const u8 };
    const cases = [_]Case{
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Privileged\":true}}", .status = 400, .says = "privileged" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"NetworkMode\":\"host\"}}", .status = 400, .says = "host's network" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"CapAdd\":[\"SYS_ADMIN\"]}}", .status = 400, .says = "--cap-add" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Devices\":[{\"PathOnHost\":\"/dev/fuse\"}]}}", .status = 400, .says = "but for /dev/kvm and GPUs" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Devices\":[{\"PathOnHost\":\"/dev/kvm\",\"PathInContainer\":\"/dev/sda\"}]}}", .status = 400, .says = "but for /dev/kvm and GPUs" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"DeviceRequests\":[{\"Count\":-1,\"Capabilities\":[[\"tpu\"]]}]}}", .status = 400, .says = "compute and utility" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"DeviceRequests\":[{\"Driver\":\"cdi\",\"DeviceIDs\":[\"nvidia.com/gpu=all\"]}]}}", .status = 400, .says = "a driver other than nvidia" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"DeviceRequests\":[{\"Count\":0,\"Capabilities\":[[\"gpu\"]]}]}}", .status = 400, .says = "below 1" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"DeviceCgroupRules\":[\"c 1:3 rwm\"]}}", .status = 400, .says = "--device-cgroup-rule" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PidMode\":\"host\"}}", .status = 400, .says = "PidMode host" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"../d:/x\"]}}", .status = 400, .says = "includes invalid characters for a local volume name" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"data:/x:shared\"]}}", .status = 400, .says = "invalid mode: shared" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"data:/dev\"]}}", .status = 400, .says = "sandbox mounts itself" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/w:/app\"]},\"Volumes\":{\"/app/node_modules\":{}}}", .status = 501, .says = "a mount inside another (/app and /app/node_modules)" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"NetworkMode\":\"none\"}}", .status = 501, .says = "the network none" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"NetworkMode\":\"container:db\"}}", .status = 501, .says = "the network container:db" },
        .{ .body = "{\"Image\":\"a\",\"Healthcheck\":{\"Test\":[\"CMD\",\"true\"],\"Interval\":1}}", .status = 400, .says = "cannot be less than 1ms" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"VolumesFrom\":[\"other\"]}}", .status = 501, .says = "--volumes-from" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Memory\":1048576}}", .status = 501, .says = "HostConfig.Memory" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"53/udp\":[{\"HostIp\":\"\",\"HostPort\":\"5353\"}]}}}", .status = 501, .says = "publishing the udp port 53 as 5353" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"80/tcp\":[{\"HostIp\":\"10.0.0.1\",\"HostPort\":\"8080\"}]}}}", .status = 501, .says = "the address 10.0.0.1" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"80/tcp\":[{\"HostPort\":\"8080\"}],\"81/tcp\":[{\"HostPort\":\"8080\"}]}}}", .status = 400, .says = "0.0.0.0:8080 failed: port is already allocated" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"80/tcp\":[{\"HostPort\":\"8080-8081\"}]}}}", .status = 501, .says = "publishing port 80 as 8080-8081" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"x/tcp\":[{\"HostPort\":\"8080\"}]}}}", .status = 400, .says = "invalid containerPort" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"nope\"}}}", .status = 400, .says = "unknown policy 'nope'" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"always\",\"MaximumRetryCount\":2}}}", .status = 400, .says = "only be used with 'on-failure'" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"RestartPolicy\":{\"Name\":\"on-failure\",\"MaximumRetryCount\":-1}}}", .status = 400, .says = "cannot be negative" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"AutoRemove\":true,\"RestartPolicy\":{\"Name\":\"always\"}}}", .status = 400, .says = "with restart policy" },
        .{ .body = "{\"Image\":\"a\",\"Tty\":\"yes\"}", .status = 400, .says = "Tty" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"ConsoleSize\":[24]}}", .status = 400, .says = "ConsoleSize" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"ConsoleSize\":[-1,80]}}", .status = 400, .says = "ConsoleSize" },
        .{ .body = "{\"Image\":\"a\",\"OpenStdin\":true}", .status = 501, .says = "stdin" },
        .{ .body = "{\"Image\":\"a\",\"SomethingNew\":{\"x\":1}}", .status = 501, .says = "SomethingNew" },
        .{ .body = "{\"Image\":\"a\",\"NetworkingConfig\":{\"EndpointsConfig\":{\"mynet\":{\"IPAMConfig\":{\"IPv4Address\":\"10.9.0.2\"}}}}}", .status = 501, .says = "IPAMConfig on the network mynet" },
        .{ .body = "{\"Image\":\"a\",\"WorkingDir\":\"rel\"}", .status = 400, .says = "absolute path" },
        .{ .body = "{\"Cmd\":[\"x\"]}", .status = 400, .says = "no Image" },
        .{ .body = "[1]", .status = 400, .says = "not a JSON object" },
    };
    for (cases) |c| try expectRefused(a, c.body, c.status, c.says);
    // A port published as itself asks for nothing more, and a newer CLI's option at its zero value
    // is no option.
    _ = try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":{\"5432/tcp\":[{\"HostIp\":\"\",\"HostPort\":\"5432\"}]},\"Annotations\":null}}");
    _ = try parsedOk(a, "{\"Image\":\"a\",\"SomethingNew\":{\"x\":0,\"y\":[]}}");
}

test "docker api containers: -v and --mount type=bind are binds of the step's paths, cleaned, read-only when asked; -v makes a missing source, --mount does not" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `docker run -v /w/./f:/app/f -v /w/out/:/out:rw -v /w/ro:/ro:ro,z --mount type=bind,src=/w/m,dst=/m,readonly`,
    // as the CLI sends it.
    const req = try parsedOk(a, "{\"Image\":\"a\",\"Volumes\":{},\"HostConfig\":{" ++
        "\"Binds\":[\"/w/./f:/app/f\",\"/w/out/:/out:rw\",\"/w/ro:/ro:ro,z\"]," ++
        "\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"/w/m\",\"Target\":\"/m/\",\"ReadOnly\":true," ++
        "\"BindOptions\":{\"Propagation\":\"rprivate\"}}]}}");
    try testing.expectEqual(@as(usize, 4), req.binds.len);
    const want = [_]Bind{
        .{ .src = "/w/f", .dst = "/app/f", .make = true },
        .{ .src = "/w/out", .dst = "/out", .make = true },
        .{ .src = "/w/ro", .dst = "/ro", .read_only = true, .make = true },
        .{ .src = "/w/m", .dst = "/m", .read_only = true },
    };
    for (want, req.binds) |w, got| {
        try testing.expectEqualStrings(w.src, got.src);
        try testing.expectEqualStrings(w.dst, got.dst);
        try testing.expectEqual(w.read_only, got.read_only);
        try testing.expectEqual(w.make, got.make);
    }
    // SELinux's relabel is nothing here, as on a Docker host without SELinux, and said so.
    try testing.expectEqual(@as(usize, 1), req.warnings.len);
    try testing.expectEqualStrings("/", try cleanPath(a, "/a/../../."));
    const Case = struct { body: []const u8, status: u16, says: []const u8 };
    const cases = [_]Case{
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x\",\"/b:/x/\"]}}", .status = 400, .says = "Duplicate mount point: /x" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x\"],\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"/b\",\"Target\":\"/x\"}]}}", .status = 400, .says = "Duplicate mount point" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x\",\"/b:/x/y\"]}}", .status = 501, .says = "inside another" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:rel\"]}}", .status = 400, .says = "mount path must be absolute" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/\"]}}", .status = 400, .says = "destination can't be '/'" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a\"]}}", .status = 400, .says = "invalid volume specification" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x:ro:rw\"]}}", .status = 400, .says = "invalid volume specification" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x:bogus\"]}}", .status = 400, .says = "invalid mode: bogus" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x:ro,rw\"]}}", .status = 400, .says = "invalid mode" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/x:rshared\"]}}", .status = 501, .says = "propagation rshared" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/proc/1:/x\"]}}", .status = 400, .says = "step's /proc" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/sys:/x\"]}}", .status = 400, .says = "step's /sys" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/dev/x\"]}}", .status = 400, .says = "sandbox mounts itself" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/etc/hosts\"]}}", .status = 400, .says = "puts in place itself" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"/a:/etc\"]}}", .status = 400, .says = "puts in place itself" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"volume\",\"Source\":\"vv\",\"Target\":\"/x\",\"VolumeOptions\":{\"Subpath\":\"s\"}}]}}", .status = 501, .says = "volume option Subpath" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"tmpfs\",\"Target\":\"/x\"}]}}", .status = 501, .says = "type tmpfs" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"bind\",\"Target\":\"/x\"}]}}", .status = 400, .says = "Source must not be empty" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"rel\",\"Target\":\"/x\"}]}}", .status = 400, .says = "must be absolute" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"/a\",\"Target\":\"/x\",\"BindOptions\":{\"Propagation\":\"rslave\"}}]}}", .status = 501, .says = "propagation rslave" },
        .{ .body = "{\"Image\":\"a\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"/a\",\"Target\":\"/x\",\"BindOptions\":{\"NonRecursive\":true}}]}}", .status = 501, .says = "NonRecursive" },
    };
    for (cases) |c| try expectRefused(a, c.body, c.status, c.says);
}

test "docker api containers: volumes by name, by --mount and without one, each where it is asked for; a path another mount has gets no anonymous one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try parsedOk(a, "{\"Image\":\"a\",\"Volumes\":{\"/w/\":{},\"/anon\":{},\"/data\":{}},\"HostConfig\":{" ++
        "\"Binds\":[\"dbdata:/data/:ro,nocopy\",\"/src:/w\"]," ++
        "\"Mounts\":[{\"Type\":\"volume\",\"Source\":\"cache\",\"Target\":\"/cache\",\"VolumeOptions\":{\"NoCopy\":true}},{\"Type\":\"volume\",\"Target\":\"/tmpdata\"}]}}");
    try testing.expectEqual(@as(usize, 1), req.binds.len);
    try testing.expectEqualDeep(@as([]const api_volumes.Mount, &.{
        .{ .volume = "dbdata", .dst = "/data", .read_only = true, .nocopy = true },
        .{ .volume = "cache", .dst = "/cache", .nocopy = true },
        .{ .volume = "", .dst = "/tmpdata", .anonymous = true },
        .{ .volume = "", .dst = "/anon", .anonymous = true },
    }), req.volumes);
}

test "docker api containers: SecurityOpt's no-new-privileges is carried out, any other option is 501" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `docker run` without it: setuid programs work, as in Docker.
    try testing.expect(!(try parsedOk(a, cli_create)).no_new_privs);
    try testing.expect((try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[\"no-new-privileges\"]}}")).no_new_privs);
    try testing.expect((try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[\"no-new-privileges:true\"]}}")).no_new_privs);
    try testing.expect(!(try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[\"no-new-privileges=false\"]}}")).no_new_privs);
    try testing.expect(!(try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[]}}")).no_new_privs);
    try expectRefused(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[\"seccomp=unconfined\"]}}", 501, "other than no-new-privileges");
    try expectRefused(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[\"no-new-privileges\",\"apparmor=unconfined\"]}}", 501, "--security-opt");
    try expectRefused(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":\"no-new-privileges\"}}", 400, "list of strings");
    try expectRefused(a, "{\"Image\":\"a\",\"HostConfig\":{\"SecurityOpt\":[1]}}", 400, "list of strings");
}

test "docker api containers: entrypoint, command, env, workdir, hostname and labels as Docker decides them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const img: docker_images.Image = .{
        .id = test_image_id,
        .created_ms = 0,
        .config = .{
            .entrypoint = &.{"/entry"},
            .cmd = &.{"serve"},
            .env = &.{ "PATH=/bin", "A=1" },
            .workdir = "/srv",
            .labels = &.{ .{ .name = "team", .value = "img" }, .{ .name = "tier", .value = "db" } },
        },
        .lowers = &.{"/l/fs"},
    };
    const plain = try configFor(a, try parsedOk(a, "{\"Image\":\"x\"}"), &img, "abcdefabcdef");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/entry", "serve" }), plain.argv);
    try testing.expectEqualStrings("/srv", plain.workdir);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "PATH=/bin", "A=1", "HOSTNAME=abcdefabcdef" }), plain.env);
    try testing.expectEqualDeep(img.config.labels, plain.labels);
    // The image's labels, with the request's over them, as Docker merges them.
    const labelled = try configFor(a, try parsedOk(a, "{\"Image\":\"x\",\"Labels\":{\"team\":\"ci\"}}"), &img, "abcdefabcdef");
    try testing.expectEqualDeep(@as([]const Label, &.{
        .{ .name = "tier", .value = "db" },
        .{ .name = "team", .value = "ci" },
    }), labelled.labels);
    const cmd = try configFor(a, try parsedOk(a, "{\"Image\":\"x\",\"Cmd\":[\"run\",\"it\"],\"Env\":[\"A=2\",\"UNSET\"]}"), &img, "abcdefabcdef");
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "/entry", "run", "it" }), cmd.argv);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "PATH=/bin", "A=2", "HOSTNAME=abcdefabcdef" }), cmd.env);
    // An entrypoint of the request's drops the image's command; "" is none at all.
    const ep = try configFor(a, try parsedOk(a, "{\"Image\":\"x\",\"Entrypoint\":[\"sh\"],\"Hostname\":\"h\"}"), &img, "abcdefabcdef");
    try testing.expectEqualDeep(@as([]const []const u8, &.{"sh"}), ep.argv);
    try testing.expectEqualStrings("h", ep.hostname);
    const none = try configFor(a, try parsedOk(a, "{\"Image\":\"x\",\"Entrypoint\":[\"\"],\"Cmd\":[\"ls\"]}"), &img, "abcdefabcdef");
    try testing.expectEqualDeep(@as([]const []const u8, &.{"ls"}), none.argv);
}

test "docker api containers: docker run -t is a TTY container at the client's size, with Docker's TERM unless the image sets one" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // As the CLI sends `docker run -d -t` from a terminal of 24 rows and 80 columns.
    const req = try parsedOk(a, "{\"Image\":\"x\",\"Tty\":true,\"HostConfig\":{\"ConsoleSize\":[24,80]}}");
    try testing.expect(req.tty);
    try testing.expectEqual(@as(u16, 24), req.rows);
    try testing.expectEqual(@as(u16, 80), req.cols);
    var img: docker_images.Image = .{ .id = test_image_id, .created_ms = 0, .config = .{ .env = &.{"PATH=/bin"} }, .lowers = &.{"/l/fs"} };
    const cfg = try configFor(a, req, &img, "abcdefabcdef");
    try testing.expect(cfg.tty);
    try testing.expectEqual(@as(u16, 80), cfg.cols);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "PATH=/bin", "HOSTNAME=abcdefabcdef", "TERM=xterm" }), cfg.env);
    img.config.env = &.{ "PATH=/bin", "TERM=dumb" };
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "PATH=/bin", "TERM=dumb", "HOSTNAME=abcdefabcdef" }), (try configFor(a, req, &img, "abcdefabcdef")).env);
    // Without -t: no TERM, and no TTY.
    const plain = try configFor(a, try parsedOk(a, cli_create), &img, "abcdefabcdef");
    try testing.expect(!plain.tty);
    try testing.expectEqual(@as(u16, 0), plain.rows);
}

test "docker api containers: names are Docker's, looked up by ID, name or a prefix, and freed only by the last reference" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(dir);
    var t: Table = .init(testing.allocator, testing.io, dir);
    defer t.deinit();
    const cfg: Config = .{
        .image = "x",
        .image_id = test_image_id,
        .lowers = &.{},
        .entrypoint = &.{},
        .cmd = &.{"true"},
        .argv = &.{"true"},
        .env = &.{},
        .workdir = "/",
        .user = "",
        .hostname = "h",
        .labels = &.{},
        .auto_remove = false,
        .shm_size = 0,
        .stop_timeout = null,
    };
    try testing.expectError(error.InvalidName, t.create(cfg, "-bad", t.newId(), 0));
    const c = try t.create(cfg, "/web", t.newId(), 0);
    defer t.release(c);
    try testing.expectError(error.NameInUse, t.create(cfg, "web", t.newId(), 0));
    const by_name = try t.find("web");
    t.release(by_name);
    const by_prefix = try t.find(c.id[0..5]);
    t.release(by_prefix);
    try testing.expectEqual(c, by_prefix);
    // Its output, as Docker's frames, each with when it came.
    t.output(c, .stdout, "out\n");
    t.output(c, .stderr, "err\n");
    var buf: [64]u8 = undefined;
    const log = readLog(c, &buf, 0, t.logState(c).size);
    try testing.expectEqual(@as(usize, 2 * (frame_head + 4)), log.len);
    try testing.expectEqualSlices(u8, "\x01\x00\x00\x00\x00\x00\x00\x04", log[0..8]);
    try testing.expect(std.mem.readInt(i64, log[8..16], .big) > 0);
    try testing.expectEqualStrings("out\n", log[16..20]);
    try testing.expectEqualSlices(u8, "\x02\x00\x00\x00\x00\x00\x00\x04", log[20..28]);
    try testing.expectEqualStrings("err\n", log[36..40]);
    // Removed while a request holds it: gone from the table, its memory kept for the request.
    const held = try t.find("web");
    try t.remove(c, false, false, -1);
    try testing.expectError(error.NoSuchContainer, t.find("web"));
    try testing.expectEqualStrings("web", held.name);
    t.release(held);
}

/// What signals a container of a test that has no process.
const no_control: Control = .{ .ptr = &no_process, .signalFn = signalNone };
var no_process: u8 = 0;

fn signalNone(_: *anyopaque, _: linux.SIG) bool {
    return true;
}

/// How many signals more `signalLate` does not hear.
var deaf: u32 = 0;

fn signalLate(_: *anyopaque, _: linux.SIG) bool {
    if (deaf == 0) return true;
    deaf -= 1;
    return false;
}

/// The runs of a container being removed, each ended by its first signal: the one it is found in,
/// and the one another client starts once that has ended (`Table.test_killed`).
const Runs = struct {
    var killed: [2]std.Io.Event = @splat(.unset);
    var threads: [2]std.Thread = undefined;
    var n: usize = 0;

    fn signal(_: *anyopaque, _: linux.SIG) bool {
        killed[n - 1].set(testing.io);
        return true;
    }

    fn start(t: *Table, c: *Container) void {
        if (n == killed.len) return;
        t.beginStart(c) catch |e| std.debug.panic("the start: {t}", .{e});
        n += 1;
        t.started(c, .{ .ptr = &no_process, .signalFn = signal }, null, 0);
        threads[n - 1] = std.Thread.spawn(.{}, run, .{ t, c, &killed[n - 1] }) catch |e|
            std.debug.panic("the run: {t}", .{e});
    }

    fn run(t: *Table, c: *Container, end: *std.Io.Event) void {
        end.waitUncancelable(testing.io);
        t.finish(c, 137, "", 0);
        t.runEnded();
    }
};

test "docker api containers: one of two starts at once has the port both publish" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var t: Table = .init(testing.allocator, testing.io, root);
    defer t.deinit();
    const req = try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"PortBindings\":" ++
        "{\"8888/tcp\":[{\"HostPort\":\"8080\"}]}}}");
    const img: docker_images.Image =
        .{ .id = "sha256:0", .created_ms = 1, .config = .{}, .lowers = &.{} };
    const cfg = try configFor(a, req, &img, "abc");
    const one = try t.create(cfg, "one", t.newId(), 0);
    defer t.release(one);
    const two = try t.create(cfg, "two", t.newId(), 0);
    defer t.release(two);

    try t.beginStart(one);
    try t.beginStart(two);
    try testing.expectEqual(null, t.takePorts(one));
    try testing.expectEqual(8080, t.takePorts(two));
    t.started(two, null, "its port is taken", 0);

    t.started(one, null, "its relay did not start", 0);
    try t.beginStart(one);
    try t.beginStart(two);
    try testing.expectEqual(null, t.takePorts(two));
    t.started(two, .{ .ptr = &no_process, .signalFn = Runs.signal }, null, 0);
    try testing.expectEqual(8080, t.takePorts(one));
    t.finish(two, 0, "", 0);
    t.runEnded();
    try testing.expectEqual(null, t.takePorts(one));
    t.started(one, null, "ended here", 0);
}

test "docker api containers: one started again during a forced remove is killed too" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var t: Table = .init(testing.allocator, testing.io, root);
    defer t.deinit();
    const req = try parsedOk(a, "{\"Image\":\"a\"}");
    const img: docker_images.Image =
        .{ .id = "sha256:0", .created_ms = 1, .config = .{}, .lowers = &.{} };
    const c = try t.create(try configFor(a, req, &img, "abc"), "web", t.newId(), 0);
    defer t.release(c);
    Runs.start(&t, c);
    t.test_killed = Runs.start;
    const removed = t.remove(c, true, false, -1);
    const left = t.isRunning(c);
    // Ended by hand where the remove left it running, as `stopAll` would wait for it for ever.
    if (left) Runs.killed[1].set(testing.io);
    for (Runs.threads[0..Runs.n]) |th| th.join();
    try testing.expectEqual(@as(usize, 2), Runs.n);
    try removed;
    try testing.expect(!left);
    try testing.expectError(error.NoSuchContainer, t.beginStart(c));
    t.stopAll();
}

test "stopSignal: a signal's number or name, as Docker reads STOPSIGNAL" {
    const T = struct { []const u8, ?u32 };
    for ([_]T{
        .{ "SIGQUIT", 3 },    .{ "quit", 3 },        .{ "3", 3 },         .{ "SIGWINCH", 28 },
        .{ "SIGRTMIN", 34 },  .{ "SIGRTMIN+3", 37 }, .{ "RTMAX-14", 50 }, .{ "rtmax", 64 },
        .{ "64", 64 },        .{ "", null },         .{ "0", null },      .{ "65", null },
        .{ "SIGNOPE", null }, .{ "SIG", null },      .{ "-1", null },     .{ "RTMIN+16", null },
        .{ "RTMAX+1", null }, .{ "RTMAX-15", null }, .{ "+3", 3 },
    }) |t| {
        const got = stopSignal(t[0]);
        try std.testing.expectEqual(t[1], if (got) |s| @as(u32, @backingInt(s)) else null);
    }
}

test "docker api containers: a restart policy: which ends run again, Docker's pauses between them, and none once it is stopped" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: Table = .init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer t.deinit();
    var cfg: Config = .{
        .image = "x",
        .image_id = "sha256:0",
        .lowers = &.{},
        .entrypoint = &.{},
        .cmd = &.{},
        .argv = &.{"sh"},
        .env = &.{},
        .workdir = "/",
        .user = "",
        .hostname = "h",
        .labels = &.{},
        .auto_remove = false,
        .shm_size = 0,
        .stop_timeout = null,
        .restart = .{ .kind = .always },
    };
    // Signalled where its helper cannot hear it yet: again until it does, in its first run too.
    deaf = 2;
    const late = try t.create(cfg, "late", t.newId(), 0);
    defer t.release(late);
    try t.beginStart(late);
    t.started(late, .{ .ptr = &no_process, .signalFn = signalLate }, null, 0);
    _ = try t.signal(late, .TERM, null);
    try testing.expectEqual(@as(u32, 0), deaf);
    t.finish(late, 0, "", 0);
    t.runEnded();
    // The pause doubles to its most; a run of ten seconds has it begin again.
    const c = try t.create(cfg, "again", t.newId(), 0);
    defer t.release(c);
    try t.beginStart(c);
    t.started(c, no_control, null, 1000);
    var now: i64 = 1000;
    for ([_]u32{ 100, 200, 400, 800, 1600, 3200, 6400, 12_800, 25_600, 51_200, 60_000, 60_000 }, 1..) |want, n| {
        now += 9_999;
        try testing.expectEqual(@as(?u32, want), t.again(c, 0, now));
        const s = try t.snapshot(a, c);
        try testing.expect(s.restarting and s.state == .running);
        try testing.expectEqual(@as(usize, s.restarts), n);
        try testing.expectError(error.Running, t.beginStart(c));
        try testing.expectError(error.Restarting, t.remove(c, false, false, -1));
        try testing.expectError(error.Restarting, t.execTarget(a, c));
        try testing.expect(t.resumed(c, no_control, now));
    }
    now += settled_ms;
    try testing.expectEqual(@as(?u32, 100), t.again(c, 0, now));
    // Stopped in its pause: the pause is over at once, and it does not run again.
    _ = try t.signal(c, .TERM, null);
    try testing.expect(!t.pause(c, std.math.maxInt(u32)));
    try testing.expect(!t.resumed(c, no_control, now));
    const exits = t.logState(c).exits;
    t.finish(c, 7, "", now + 5);
    t.runEnded();
    const s = try t.snapshot(a, c);
    try testing.expect(s.state == .exited and !s.restarting);
    // It ended when its process did, with that code, once.
    try testing.expectEqual(@as(i32, 0), s.exit_code);
    try testing.expectEqual(now, s.finished_ms);
    try testing.expectEqual(exits, t.logState(c).exits);
    // Started again it is as new: its count, its pause, and that it was stopped.
    try t.beginStart(c);
    t.started(c, no_control, null, now);
    try testing.expectEqual(@as(u32, 0), (try t.snapshot(a, c)).restarts);
    try testing.expectEqual(@as(?u32, 100), t.again(c, 0, now));
    try testing.expect(t.resumed(c, no_control, now));
    // Killed while it runs: its end is its last.
    _ = try t.signal(c, .KILL, null);
    try testing.expectEqual(@as(?u32, null), t.again(c, 137, now));
    t.finish(c, 137, "", now);
    t.runEnded();

    // `on-failure:2`: a failure, twice; and never a success.
    cfg.restart = .{ .kind = .@"on-failure", .max = 2 };
    const f = try t.create(cfg, "failing", t.newId(), 0);
    defer t.release(f);
    try t.beginStart(f);
    t.started(f, no_control, null, now);
    for (0..2) |_| {
        try testing.expect(t.again(f, 1, now) != null);
        try testing.expect(t.resumed(f, no_control, now));
    }
    try testing.expectEqual(@as(?u32, null), t.again(f, 1, now));
    t.finish(f, 1, "", now);
    t.runEnded();
    try t.beginStart(f);
    t.started(f, no_control, null, now);
    try testing.expectEqual(@as(?u32, null), t.again(f, 0, now));
    t.finish(f, 0, "", now);
    t.runEnded();
}

test "docker api containers: a container that could not have all its volumes leaves none made for it, and takes none that was there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = Table.init(testing.allocator, testing.io, try tmp.dir.realPathFileAlloc(testing.io, ".", a));
    defer t.deinit();
    for (0..api_volumes.max_volumes - 1) |i| _ = try t.createVolume(a, try std.fmt.allocPrint(a, "had{d}", .{i}), &.{}, 1);
    const req = try parsedOk(a, "{\"Image\":\"a\",\"HostConfig\":{\"Binds\":[\"had0:/a\",\"new1:/b\",\"new2:/c\"]}}");
    const cfg = try configFor(a, req, &.{ .id = "sha256:0", .created_ms = 1, .config = .{}, .lowers = &.{} }, "abc");
    try testing.expectError(error.VolumesFull, t.create(cfg, "one", t.newId(), 1));
    try testing.expect(try t.volumeView(a, "had0") != null);
    try testing.expectEqual(null, try t.volumeView(a, "new1"));
    try testing.expectEqual(null, try t.volumeView(a, "new2"));
}

test "an exec's config as the docker CLI sends it: carried out, its zero values asking for nothing; any other option refused by name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cli =
        \\{"User":"app","Privileged":false,"Tty":true,"ConsoleSize":[24,80],"AttachStdin":true,"AttachStderr":true,
        \\"AttachStdout":true,"Detach":false,"DetachKeys":"","Env":["A=1","UNSET"],"WorkingDir":"/w","Cmd":["sh","-c","id"]}
    ;
    const r = (try parseExec(a, cli)).ok;
    try std.testing.expectEqual(@as(usize, 3), r.argv.len);
    try std.testing.expectEqualStrings("id", r.argv[2]);
    try std.testing.expectEqualStrings("app", r.user);
    try std.testing.expectEqualStrings("/w", r.workdir);
    try std.testing.expectEqual(@as(usize, 1), r.env.len);
    try std.testing.expect(r.tty and r.stdin and r.stdout and r.stderr);
    try std.testing.expectEqual(@as(u16, 24), r.rows);
    try std.testing.expectEqual(@as(u16, 80), r.cols);
    const plain = (try parseExec(a, "{\"Cmd\":[\"true\"],\"Env\":null,\"ConsoleSize\":[0,0]}")).ok;
    try std.testing.expect(!plain.tty and !plain.stdin and !plain.stdout and !plain.stderr);
    const cases = [_]struct { body: []const u8, status: u16, says: []const u8 }{
        .{ .body = "{\"Cmd\":[]}", .status = 400, .says = "No exec command specified" },
        .{ .body = "{\"Cmd\":[\"true\"],\"Privileged\":true}", .status = 400, .says = "a privileged exec is not allowed" },
        .{ .body = "{\"Cmd\":[\"true\"],\"WorkingDir\":\"w\"}", .status = 400, .says = "it needs to be an absolute path" },
        .{ .body = "{\"Cmd\":[\"true\"],\"Tty\":\"yes\"}", .status = 400, .says = "Tty is not a boolean" },
        .{ .body = "{\"Cmd\":[\"true\"],\"Something\":1}", .status = 501, .says = "the exec option Something" },
        .{ .body = "[1]", .status = 400, .says = "not a JSON object" },
    };
    for (cases) |c| {
        const got = (try parseExec(a, c.body)).refused;
        try std.testing.expectEqual(c.status, got.status);
        try std.testing.expect(std.mem.indexOf(u8, got.message, c.says) != null);
    }
}
