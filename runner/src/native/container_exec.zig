//! `docker exec` into a container of the job's (#946, through `docker_api.zig`): a process in the
//! running container, as Docker's runtime starts one (`runc exec`): in its namespaces (user,
//! mount, PID, UTS, IPC and network) and its cgroup, at its root, as its user or `-u`'s, in its
//! working directory or `-w`'s, with its environment and `-e`'s, its capabilities, its seccomp
//! filter and its no_new_privs. Nothing in it is more than the container's own processes have.
//!
//! The runner finds the container's PID 1 from its sandbox's helper (`sandbox.Running.helperOf`,
//! a pidfd held since the helper's spawn, so a pid another process took after it is never
//! followed), once PID 1 runs the container's program: until it has exec'd it, its namespaces
//! are still being made (`sandbox.stepInit`), and an exec waits for that (`ready_ms`). Its
//! namespaces are opened then, and checked to be PID 1's still once they are.
//!
//! The exec itself is a helper (`zig-runner native-exec`), as every sandbox is: a thread of the
//! runner must not change its namespaces. Its spec comes on stdin, after its length (so the exec's
//! own stdin, which follows on the same pipe, is never read into it); the namespaces' descriptors
//! are inherited. It joins the container's cgroup, then its namespaces in the order the container's
//! helper made them (the job's, then the container's user namespace, then the rest), becomes the
//! namespace's root and takes PID 1's root as its own. Its child, in the container's PID
//! namespace, is the exec: its stdin, stdout and stderr the helper's (pipes of the runner's), or a
//! pty of the container's own for `-t`, which the helper relays. The helper exits with the exec's
//! code; the exec dies with it, and with the container (its PID namespace's end).

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const images = @import("images.zig");

/// The helper's subcommand (`main.zig` dispatches it).
pub const command = "native-exec";

/// What a running container gives an exec (`docker_containers.Control.execFn`): copied out of its
/// run, so nothing of the run's is used once the table's lock is let go.
pub const Target = struct {
    /// The container's sandbox's helper, and a pidfd of it: the exec's to close.
    helper: linux.pid_t,
    pidfd: linux.fd_t,
    /// The runner's binary, for the helper.
    self_exe: []const u8,
    /// A root runner's: the container's user namespace maps the job's ids.
    mapped: bool,
    /// A rootless job's own namespaces, joined first (`sandbox.Join`).
    join: ?sandbox.Join = null,
    /// The container's cgroup.
    cgroup: ?[]const u8 = null,
    /// The container's own environment, user and working directory.
    env: []const []const u8,
    user: []const u8,
    workdir: []const u8,
    /// The container's own layer, then its image's, top first: where its users are read.
    layers: []const []const u8,
    /// Whether the container's processes have no_new_privs.
    no_new_privs: bool,
    /// The ids its namespace maps past the job's 65536 (`sandbox.Spec.high_id`): the container's
    /// own user's and group's when they are past them, else none (`ids_per_slot`).
    high_uid: u32 = ids_per_slot,
    high_gid: u32 = ids_per_slot,
    /// The job's ids: those below it are mapped in every container.
    pub const ids_per_slot: u32 = 65536;
};

/// `POST /containers/{id}/exec` (`docker_containers.parseExec`).
pub const Request = struct {
    argv: []const []const u8,
    env: []const []const u8 = &.{},
    user: []const u8 = "",
    workdir: []const u8 = "",
    tty: bool = false,
    stdin: bool = false,
    stdout: bool = false,
    stderr: bool = false,
    rows: u16 = 0,
    cols: u16 = 0,
};

pub const Refusal = struct { status: u16, message: []const u8 };

pub const Started = union(enum) {
    /// The helper: its stdin the exec's (closed unless it attaches one), its stdout and stderr the
    /// exec's (a TTY exec's output all on stdout, its stderr only the helper's own failure).
    child: std.process.Child,
    refused: Refusal,
};

/// How long an exec waits for a container just started to run its program.
const ready_ms = 10_000;

/// The namespaces an exec joins, as PID 1 has them, and its root.
const Fds = struct {
    user: linux.fd_t = -1,
    mnt: linux.fd_t = -1,
    uts: linux.fd_t = -1,
    ipc: linux.fd_t = -1,
    pid: linux.fd_t = -1,
    net: linux.fd_t = -1,
    root: linux.fd_t = -1,

    fn close(f: Fds) void {
        for ([_]linux.fd_t{ f.user, f.mnt, f.uts, f.ipc, f.pid, f.net, f.root }) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
    }
};

/// The helper's spec, on its stdin after its length.
const Spec = struct {
    cgroup: ?[]const u8,
    join: ?sandbox.Join,
    mapped: bool,
    fds: Fds,
    argv: []const []const u8,
    env: []const []const u8,
    workdir: []const u8,
    uid: u32,
    gid: u32,
    tty: bool,
    rows: u16,
    cols: u16,
    stdin: bool,
    stdout: bool,
    stderr: bool,
    no_new_privs: bool,
};

const not_running = "the container is not running";

/// Starts `req` in the container `t`: the helper, or why not. Closes `t.pidfd`.
pub fn start(a: Allocator, io: std.Io, t: Target, req: Request) !Started {
    defer _ = linux.close(t.pidfd);
    if (req.argv.len == 0) return refused(400, "No exec command specified");
    const user = if (req.user.len > 0) req.user else t.user;
    const passwd = textInLayers(a, t.layers, "/etc/passwd");
    const group = textInLayers(a, t.layers, "/etc/group");
    const ids = images.userIds(user, passwd, group) orelse
        return refused(500, try std.fmt.allocPrint(a, "unable to find user {s}: no matching entries in passwd file", .{user}));
    if (!t.mapped and (ids.uid != 0 or ids.gid != 0))
        return refused(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: an exec as the user {s} on a " ++
            "rootless runner, whose jobs have one id (root)", .{user}));
    // The namespace maps the job's 65536 ids and the container's own user and group past them
    // (`docker run -u 1001000`); another id past them has no mapping to switch to (EINVAL).
    const past_uid = ids.uid >= Target.ids_per_slot and ids.uid != t.high_uid;
    const past_gid = ids.gid >= Target.ids_per_slot and ids.gid != t.high_gid;
    if (t.mapped and (past_uid or past_gid))
        return refused(501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: an exec as the user {s} " ++
            "({d}:{d}), past the job's ids (0 to 65535) and not the container's own user", .{ user, ids.uid, ids.gid }));
    var env = try merged(a, t.env, req.env);
    if (valueOf(env, "HOME") == null)
        env = try std.mem.concat(a, []const u8, &.{ env, &.{try std.fmt.allocPrint(a, "HOME={s}", .{sandbox.homeOf(passwd, ids.uid) orelse "/"})} });
    const workdir = if (req.workdir.len > 0) req.workdir else if (t.workdir.len > 0) t.workdir else "/";

    const one = switch (pidOne(a, io, t.helper, t.pidfd)) {
        .pid => |p| p,
        .gone => return refused(409, not_running),
        .late => return refused(500, "the container's program did not start in time for the exec"),
    };
    defer _ = linux.close(one.pidfd);
    var fds: Fds = .{};
    defer fds.close();
    const names = [_][]const u8{ "user", "mnt", "uts", "ipc", "pid", "net" };
    inline for (names) |name| {
        @field(fds, name) = openProc(a, one.pid, "ns/" ++ name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse
            return refused(409, not_running);
    }
    fds.root = openProc(a, one.pid, "root", .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }) orelse
        return refused(409, not_running);
    // Opened while PID 1 (and so its pid) was still its: what the helper joins is the container's.
    if (exited(one.pidfd) or exited(t.pidfd)) return refused(409, not_running);

    const spec: Spec = .{
        .cgroup = t.cgroup,
        .join = t.join,
        .mapped = t.mapped,
        .fds = fds,
        .argv = req.argv,
        .env = env,
        .workdir = workdir,
        .uid = ids.uid,
        .gid = ids.gid,
        .tty = req.tty,
        .rows = req.rows,
        .cols = req.cols,
        .stdin = req.stdin,
        .stdout = req.stdout,
        .stderr = req.stderr,
        .no_new_privs = t.no_new_privs,
    };
    var inherit: [names.len + 1]std.Io.File = undefined;
    inline for (names ++ [_][]const u8{"root"}, 0..) |name, i|
        inherit[i] = .{ .handle = @field(fds, name), .flags = .{ .nonblocking = false } };
    var empty: std.process.Environ.Map = .init(a);
    var child = try std.process.spawn(io, .{
        .argv = &.{ t.self_exe, command },
        .environ_map = &empty,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .inherit_files = &inherit,
    });
    var json: std.Io.Writer.Allocating = .init(a);
    try std.json.Stringify.value(spec, .{}, &json.writer);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, std.math.cast(u32, json.written().len) orelse return error.SpecTooLarge, .big);
    const sent = blk: {
        child.stdin.?.writeStreamingAll(io, &len) catch break :blk false;
        child.stdin.?.writeStreamingAll(io, json.written()) catch break :blk false;
        break :blk true;
    };
    if (!sent or !req.stdin) {
        child.stdin.?.close(io);
        child.stdin = null;
    }
    return .{ .child = child };
}

/// What a helper's exec came to, for one the runner itself asked for.
pub const Captured = struct {
    code: i32,
    /// Its stdout and stderr as they came, the first `max` bytes.
    output: []const u8,
    cut: bool,
    /// It was still running after `timeout_ms`, and was killed.
    timed_out: bool,
};

/// Waits for the exec of `child` (`start`), at most `timeout_ms`, keeping `max` bytes of what it
/// writes. Null when `stop_fd` became readable first: it is killed and waited for.
pub fn capture(a: Allocator, io: std.Io, child: *std.process.Child, max: usize, timeout_ms: u64, stop_fd: linux.fd_t) !?Captured {
    var streams = [_]linux.fd_t{ child.stdout.?.handle, child.stderr.?.handle };
    for (streams) |f| setNonblocking(f);
    const pid = child.id.?;
    const rc = linux.pidfd_open(pid, 0);
    const pidfd = if (linux.errno(rc) == .SUCCESS) std.math.cast(linux.fd_t, rc) orelse -1 else -1;
    defer if (pidfd >= 0) {
        _ = linux.close(pidfd);
    };
    const deadline = nowMs() +| timeout_ms;
    var out: std.ArrayList(u8) = .empty;
    var cut = false;
    var end: enum { ended, timed_out, stopped } = .ended;
    var buf: [4096]u8 = undefined;
    // Until it ends, not until its streams do: it may close them and run on.
    while (pidfd >= 0 or streams[0] >= 0 or streams[1] >= 0) {
        var fds = [_]linux.pollfd{
            .{ .fd = streams[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = streams[1], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = stop_fd, .events = linux.POLL.IN, .revents = 0 },
        };
        const left = deadline -| nowMs();
        const n = linux.poll(&fds, fds.len, std.math.lossyCast(i32, left));
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) break;
        if (fds[3].revents != 0) end = .stopped else if (left == 0) end = .timed_out;
        if (end != .ended) {
            // The exec dies with its helper (`sandbox.armParentDeath`).
            _ = linux.kill(pid, .KILL);
            break;
        }
        for (&streams, fds[0..2]) |*fd, ready| while (fd.* >= 0 and (ready.revents != 0 or fds[2].revents != 0)) {
            const got = linux.read(fd.*, &buf, buf.len);
            switch (linux.errno(got)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => break,
                else => {
                    fd.* = -1;
                    break;
                },
            }
            if (got == 0) {
                fd.* = -1;
                break;
            }
            const kept = @min(got, max - out.items.len);
            const fits = if (out.appendSlice(a, buf[0..kept])) |_| true else |_| false;
            cut = cut or kept < got or !fits;
            // The other stream, the deadline and the stop have their turn, unless this is the end.
            if (fds[2].revents == 0) break;
        };
        // The helper has ended: what the exec left running may hold its output, which is not waited for.
        if (fds[2].revents != 0) break;
    }
    const term = child.wait(io) catch return .{ .code = failed_code, .output = out.items, .cut = cut, .timed_out = false };
    if (end == .stopped) return null;
    return .{
        .code = switch (term) {
            .exited => |c| c,
            else => 128,
        },
        .output = out.items,
        .cut = cut,
        .timed_out = end == .timed_out,
    };
}

pub fn setNonblocking(fd: linux.fd_t) void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return;
    // `SOCK_NONBLOCK` is `O_NONBLOCK`'s value, as Linux defines it.
    _ = linux.fcntl(fd, linux.F.SETFL, flags | linux.SOCK.NONBLOCK);
}

fn refused(status: u16, message: []const u8) Started {
    return .{ .refused = .{ .status = status, .message = message } };
}

/// The container's env with `extra`'s, each replacing one of its name.
fn merged(a: Allocator, base: []const []const u8, extra: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, base);
    for (extra) |e| {
        const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
        for (out.items, 0..) |o, i| if (std.mem.startsWith(u8, o, e[0 .. eq + 1])) {
            _ = out.orderedRemove(i);
            break;
        };
        try out.append(a, e);
    }
    return out.items;
}

fn valueOf(env: []const []const u8, name: []const u8) ?[]const u8 {
    for (env) |e| if (e.len > name.len and e[name.len] == '=' and std.mem.startsWith(u8, e, name)) return e[name.len + 1 ..];
    return null;
}

/// A file of the container's as its overlay shows it: the first layer that has it, or "" when
/// one hides it or none has it.
fn textInLayers(a: Allocator, layers: []const []const u8, path: []const u8) []const u8 {
    for (layers) |l| switch (sandbox.readIn(a, l, path, 4 << 20) catch return "") {
        .text => |t| return t,
        .whiteout => return "",
        .missing => {},
    };
    return "";
}

/// Whether the process of `pidfd` has ended (it is readable then).
fn exited(pidfd: linux.fd_t) bool {
    var fds = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&fds, 1, 0);
    return linux.errno(rc) != .SUCCESS or rc != 0;
}

const PidOne = union(enum) {
    /// PID 1, running the container's program, and a pidfd of it.
    pid: struct { pid: linux.pid_t, pidfd: linux.fd_t },
    /// The helper has ended.
    gone,
    /// PID 1 did not run the program within `ready_ms`.
    late,
};

/// The helper's child that is PID 1 of a namespace of its own, once it has exec'd the container's
/// program (its executable is no longer the helper's).
fn pidOne(a: Allocator, io: std.Io, helper: linux.pid_t, helper_fd: linux.fd_t) PidOne {
    const deadline = nowMs() + ready_ms;
    const helper_exe = exeOf(a, helper);
    while (true) {
        if (exited(helper_fd)) return .gone;
        if (findOne(a, io, helper)) |pid| {
            const rc = linux.pidfd_open(pid, 0);
            if (linux.errno(rc) == .SUCCESS) {
                const fd = std.math.cast(linux.fd_t, rc) orelse return .gone;
                // Still the helper's PID 1 now that it is held, and past its exec.
                if (isOne(a, pid, helper)) {
                    const exe = exeOf(a, pid);
                    if (exe != null and helper_exe != null and !std.meta.eql(exe.?, helper_exe.?))
                        return .{ .pid = .{ .pid = pid, .pidfd = fd } };
                }
                _ = linux.close(fd);
            }
        }
        if (nowMs() >= deadline) return .late;
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms }, null);
    }
}

/// The child of `helper` that is PID 1 in its own PID namespace: from its children's list
/// (`/proc/<pid>/task/<pid>/children`), or every process's parent where the kernel has none.
fn findOne(a: Allocator, io: std.Io, helper: linux.pid_t) ?linux.pid_t {
    const path = std.fmt.allocPrint(a, "task/{d}/children", .{helper}) catch return null;
    if (readProc(a, helper, path)) |text| {
        var it = std.mem.tokenizeAny(u8, text, " \n");
        while (it.next()) |word| {
            const pid = std.fmt.parseInt(linux.pid_t, word, 10) catch continue;
            if (isOne(a, pid, helper)) return pid;
        }
        return null;
    }
    var dir = std.Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return null) |e| {
        const pid = std.fmt.parseInt(linux.pid_t, e.name, 10) catch continue;
        if (isOne(a, pid, helper)) return pid;
    }
    return null;
}

/// Whether `pid`'s parent is `helper` and it is PID 1 of a PID namespace below the runner's
/// (`NSpid:` of its status ends in 1, after its pid here).
fn isOne(a: Allocator, pid: linux.pid_t, helper: linux.pid_t) bool {
    const text = readProc(a, pid, "status") orelse return false;
    var parent: ?linux.pid_t = null;
    var one = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "PPid:")) {
            parent = std.fmt.parseInt(linux.pid_t, std.mem.trim(u8, line["PPid:".len..], " \t"), 10) catch null;
        } else if (std.mem.startsWith(u8, line, "NSpid:")) {
            var it = std.mem.tokenizeAny(u8, line["NSpid:".len..], " \t");
            var count: usize = 0;
            var last: []const u8 = "";
            while (it.next()) |w| {
                count += 1;
                last = w;
            }
            one = count >= 2 and std.mem.eql(u8, last, "1");
        }
    }
    return one and parent == helper;
}

/// The device and inode of `pid`'s executable.
fn exeOf(a: Allocator, pid: linux.pid_t) ?[2]u64 {
    const path = std.fmt.allocPrintSentinel(a, "/proc/{d}/exe", .{pid}, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return .{ (@as(u64, st.dev_major) << 32) | st.dev_minor, st.ino };
}

fn openProc(a: Allocator, pid: linux.pid_t, what: []const u8, flags: linux.O) ?linux.fd_t {
    const path = std.fmt.allocPrintSentinel(a, "/proc/{d}/{s}", .{ pid, what }, 0) catch return null;
    const rc = linux.open(path, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return std.math.cast(linux.fd_t, rc);
}

fn readProc(a: Allocator, pid: linux.pid_t, what: []const u8) ?[]const u8 {
    const fd = openProc(a, pid, what, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null;
    defer _ = linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 1 << 20) {
        const rc = linux.read(fd, &buf, buf.len);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return null;
        if (rc == 0) break;
        out.appendSlice(a, buf[0..rc]) catch return null;
    }
    return out.items;
}

fn nowMs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return std.math.lossyCast(u64, ts.sec) * 1000 + std.math.lossyCast(u64, ts.nsec) / std.time.ns_per_ms;
}

// --- the helper (`zig-runner native-exec`) ---

/// What the helper's own failures exit with: Docker's for an exec that could not be started.
const failed_code = 126;

fn fail(what: []const u8, e: linux.E) noreturn {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "zig-runner: exec: {s}: {t}\n", .{ what, e }) catch "zig-runner: exec failed\n";
    _ = linux.write(2, msg.ptr, msg.len);
    linux.exit_group(failed_code);
}

fn need(what: []const u8, rc: usize) void {
    const e = linux.errno(rc);
    if (e != .SUCCESS) fail(what, e);
}

pub fn main(arena: Allocator) u8 {
    const spec = readSpec(arena) catch |e| switch (e) {
        error.OutOfMemory => fail("read its spec", .NOMEM),
        else => fail("read its spec", .IO),
    };
    // First, as the runner's helpers do: the exec is held to the container's limits.
    if (spec.cgroup) |dir| sandbox.joinCgroup(arena, dir);
    const f = spec.fds;
    // The namespaces as the container's helper entered and made them: the job's (a rootless
    // job's own, or a root runner's network as the host's root), then the container's user
    // namespace, whose root it becomes, then those that namespace owns.
    if (spec.join) |j| sandbox.enterJob(arena, j) else if (spec.mapped and !same(f.net, "net"))
        need("enter the container's network namespace", linux.setns(f.net, linux.CLONE.NEWNET));
    if (!same(f.user, "user")) {
        need("enter the container's user namespace", linux.setns(f.user, linux.CLONE.NEWUSER));
        // A rootless container's namespace denies setgroups: it has no other groups to drop.
        _ = linux.setgroups(0, sandbox.no_groups);
        need("become the container's root", linux.setresgid(0, 0, 0));
        need("become the container's root", linux.setresuid(0, 0, 0));
    }
    if (!same(f.net, "net")) need("enter the container's network namespace", linux.setns(f.net, linux.CLONE.NEWNET));
    need("enter the container's mount namespace", linux.setns(f.mnt, linux.CLONE.NEWNS));
    need("enter the container's UTS namespace", linux.setns(f.uts, linux.CLONE.NEWUTS));
    need("enter the container's IPC namespace", linux.setns(f.ipc, linux.CLONE.NEWIPC));
    need("enter the container's PID namespace", linux.setns(f.pid, linux.CLONE.NEWPID));
    // PID 1's root, whatever the namespace's own is.
    need("enter the container's root", linux.fchdir(f.root));
    need("enter the container's root", linux.chroot("."));
    need("enter the container's root", linux.chdir("/"));
    f.close();
    _ = linux.syscall1(.umask, 0o022);

    var master: linux.fd_t = -1;
    var slave: linux.fd_t = -1;
    if (spec.tty) {
        const m = openPty(spec, &slave);
        master = m;
    }
    const argv = sandbox.zList(arena, spec.argv);
    const envp = sandbox.zList(arena, spec.env);
    const workdir = sandbox.z(arena, spec.workdir);
    var alive: [2]linux.fd_t = undefined;
    need("make a pipe", linux.pipe2(&alive, .{ .CLOEXEC = true }));
    const pid = linux.fork();
    need("fork", pid);
    if (pid == 0) {
        _ = linux.close(alive[1]);
        if (master >= 0) _ = linux.close(master);
        execInit(spec, alive[0], slave, workdir, argv, envp);
    }
    _ = linux.close(alive[0]);
    if (slave >= 0) _ = linux.close(slave);
    const child = std.math.cast(linux.pid_t, pid) orelse fail("fork", .SRCH);
    if (master >= 0) relayPty(master, spec.stdin) else {
        // The exec has its own: what the runner reads ends with it, not with this helper.
        _ = linux.close(0);
        _ = linux.close(1);
    }
    var raw: i32 = 0;
    while (true) {
        const rc = linux.waitpid(child, &raw, 0);
        if (linux.errno(rc) == .INTR) continue;
        need("wait for the exec", rc);
        break;
    }
    const status = std.math.cast(u32, raw) orelse 0;
    if (linux.W.IFEXITED(status)) return linux.W.EXITSTATUS(status);
    if (linux.W.IFSIGNALED(status)) return @truncate(128 + @backingInt(linux.W.TERMSIG(status)));
    return 128;
}

/// Its spec: four bytes of its length, then its JSON, read exactly.
fn readSpec(arena: Allocator) !Spec {
    var len: [4]u8 = undefined;
    try readExact(&len);
    const n = std.mem.readInt(u32, &len, .big);
    if (n > 16 << 20) return error.TooLarge;
    const data = try arena.alloc(u8, n);
    try readExact(data);
    return std.json.parseFromSliceLeaky(Spec, arena, data, .{ .allocate = .alloc_always });
}

fn readExact(out: []u8) !void {
    var off: usize = 0;
    while (off < out.len) {
        const rc = linux.read(0, out[off..].ptr, out.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ReadFailed,
        }
        if (rc == 0) return error.EndOfStream;
        off += rc;
    }
}

/// Whether the namespace `fd` is this process's own of `kind` (`/proc/self/ns/<kind>`, read
/// while /proc is still the host's).
fn same(fd: linux.fd_t, comptime kind: []const u8) bool {
    const rc = linux.open("/proc/self/ns/" ++ kind, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const own = std.math.cast(linux.fd_t, rc) orelse return false;
    defer _ = linux.close(own);
    return inode(fd) != null and inode(fd) == inode(own);
}

fn inode(fd: linux.fd_t) ?u64 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return st.ino;
}

/// A pty of the container's own `/dev/pts`, as a `-t` container's is (`sandbox.openPty`): its
/// slave the exec's user's and at the size asked for. Returns the master.
fn openPty(spec: Spec, slave: *linux.fd_t) linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const m = linux.open("/dev/ptmx", flags, 0);
    need("open /dev/ptmx", m);
    const master = sandbox.fdOf("open /dev/ptmx", m);
    var unlock: c_int = 0;
    need("unlock the pty", linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock)));
    var n: c_uint = 0;
    need("find the pty's number", linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&n)));
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/dev/pts/{d}", .{n}, 0) catch fail("name the pty", .NAMETOOLONG);
    const s = linux.open(path.ptr, flags, 0);
    need("open the pty", s);
    slave.* = sandbox.fdOf("open the pty", s);
    need("give the pty to the exec's user", linux.fchown(slave.*, spec.uid, spec.gid));
    if (spec.rows > 0 and spec.cols > 0) {
        const size: std.posix.winsize = .{ .row = spec.rows, .col = spec.cols, .xpixel = 0, .ypixel = 0 };
        need("set the pty's size", linux.ioctl(slave.*, linux.T.IOCSWINSZ, @intFromPtr(&size)));
    }
    return master;
}

/// The exec, in the container's PID namespace: its working directory, stdio, capabilities,
/// seccomp filter, user and no_new_privs as the container's PID 1 has them (`sandbox.stepInit`),
/// then its program. Never returns.
fn execInit(
    spec: Spec,
    alive: linux.fd_t,
    slave: linux.fd_t,
    workdir: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) noreturn {
    sandbox.armParentDeath(alive);
    const cd = linux.chdir(workdir);
    if (linux.errno(cd) != .SUCCESS) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "chdir to cwd (\"{s}\") set in the exec failed: {t}\n", .{ std.mem.span(workdir), linux.errno(cd) }) catch "chdir failed\n";
        _ = linux.write(2, msg.ptr, msg.len);
        linux.exit_group(failed_code);
    }
    if (slave >= 0) {
        // `docker exec -t`: a session of its own, the pty its controlling terminal and its stdin,
        // stdout and stderr.
        need("start a session", linux.setsid());
        need("make the pty the controlling terminal", linux.ioctl(slave, linux.T.IOCSCTTY, 0));
        for ([_]linux.fd_t{ 0, 1, 2 }) |to| need("give the pty to the exec", linux.dup2(slave, to));
        _ = linux.close(slave);
    } else {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        need("open /dev/null", devnull);
        const null_fd = sandbox.fdOf("open /dev/null", devnull);
        if (!spec.stdin) _ = linux.dup2(null_fd, 0);
        if (!spec.stdout) _ = linux.dup2(null_fd, 1);
        if (!spec.stderr) _ = linux.dup2(null_fd, 2);
    }
    sandbox.dropCapabilities();
    sandbox.installSeccomp();
    if (spec.uid != 0 or spec.gid != 0) {
        need("setgroups", linux.setgroups(0, sandbox.no_groups));
        need("setgid", linux.setgid(spec.gid));
        need("setuid", linux.setuid(spec.uid));
        // The kernel clears the parent-death signal on a change of credentials.
        sandbox.armParentDeath(alive);
    }
    _ = linux.close(alive);
    if (spec.no_new_privs) need("no_new_privs", linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
    // Nothing but its stdio reaches the exec's program (`sandbox.stepInit`).
    need("close what the helper inherited", linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = true }));
    sandbox.defaultSignals();
    sandbox.restoreStackLimit();
    sandbox.execCommand(argv, envp);
}

/// A TTY exec's pty: its output to the helper's stdout, the runner's, and the helper's stdin to
/// it when the exec attaches one, until every end of its slave has closed (the exec and what it
/// left running are gone).
fn relayPty(master: linux.fd_t, stdin: bool) void {
    var in_open = stdin;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = master, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (in_open) 0 else -1, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = linux.poll(&fds, fds.len, -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return;
        if (fds[1].revents != 0) {
            const n = linux.read(0, &buf, buf.len);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS or n == 0) {
                in_open = false;
            } else if (!writeAll(master, buf[0..n])) {
                in_open = false;
            }
        }
        if (fds[0].revents == 0) continue;
        const n = linux.read(master, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) return,
            .INTR, .AGAIN => continue,
            // EIO: no slave is left.
            else => return,
        }
        // The runner has gone: nothing reads the output any more.
        if (!writeAll(1, buf[0..n])) return;
    }
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) bool {
    var done: usize = 0;
    while (done < bytes.len) {
        const w = linux.write(fd, bytes[done..].ptr, bytes.len - done);
        switch (linux.errno(w)) {
            .SUCCESS => done += w,
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

test "an exec's env: the container's, each of its own replacing one of that name" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try merged(a, &.{ "PATH=/bin", "A=1", "AB=2" }, &.{ "A=3", "C=4", "bare" });
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("PATH=/bin", got[0]);
    try std.testing.expectEqualStrings("AB=2", got[1]);
    try std.testing.expectEqualStrings("A=3", got[2]);
    try std.testing.expectEqualStrings("C=4", got[3]);
    try std.testing.expectEqualStrings("/bin", valueOf(got, "PATH").?);
    try std.testing.expect(valueOf(got, "HOME") == null);
}

test "an exec of the runner itself finds no container to join" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The test's own process has no child that is PID 1 of a namespace of its own.
    try std.testing.expect(findOne(a, std.testing.io, linux.getpid()) == null);
    try std.testing.expect(!isOne(a, linux.getpid(), linux.getppid()));
}
