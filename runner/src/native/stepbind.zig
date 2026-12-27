//! A bind mount's source as the step that asked for it sees it (`docker run -v SRC:DST`,
//! `--mount type=bind`, through the job's Docker API): cloned at the container's create from the
//! calling step's own mount namespace, and attached at its start (`sandbox.Spec.Bind.tree`).
//!
//! The step is the API socket's peer (`Caller`): a process of the job, checked to be one
//! (`inJob`), never taken on its word. Its source is found from its root, as its own `open` would
//! find it: a symlink there resolves inside the step's root, never onto the runner's or the host's
//! files (`RESOLVE_IN_ROOT`), and with the step's own permissions, as its root user.
//!
//! The clone is made by a short-lived child of the runner's (`clone`): it enters the step's user
//! and mount namespaces (`setns`), opens the source there, and sends back a detached copy of its
//! mount (`open_tree(OPEN_TREE_CLONE | AT_RECURSIVE)`, as Docker's `rbind`), nosuid and nodev, and
//! read-only for `:ro`. The runner is threaded, and a threaded process may not join a user
//! namespace; the child is not, and makes only system calls.
//!
//! What the container writes there the step sees, and the other way round: it is the step's
//! directory, mounted, as Docker's bind is the host's.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const sandbox = @import("sandbox.zig");
const cgroup = @import("cgroup.zig");
const container_options = @import("container_options.zig");

/// What tells the job's own processes from any other.
pub const Job = struct {
    /// A root runner's: each step's user namespace maps its root at this host id (`Backend.idBase`).
    id_base: ?u32 = null,
    /// A rootless job's own user namespace, its inode (`sandbox.Join.userns_ino`): a step's is it
    /// or one below it.
    userns_ino: ?u64 = null,
    /// The job's cgroup (`cgroup.Job.dir`): every process of the job's is in it.
    cgroup_dir: ?[]const u8 = null,
};

/// The process on the other end of the API's connection, held by a pidfd: a pid alone may be
/// another process's once its own has ended.
pub const Caller = struct {
    pid: linux.pid_t,
    pidfd: linux.fd_t,

    /// `sock`'s peer, the process that connected, as the kernel says; null when it cannot. Linux
    /// 6.5 gives its pidfd (`SO_PEERPIDFD`); before that it is opened from its pid here, and is
    /// that process's from here on.
    pub fn of(sock: linux.fd_t) ?Caller {
        const Ucred = extern struct { pid: linux.pid_t, uid: linux.uid_t, gid: linux.gid_t };
        var cred: Ucred = undefined;
        var len: linux.socklen_t = @sizeOf(Ucred);
        if (linux.errno(linux.getsockopt(sock, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&cred), &len)) != .SUCCESS) return null;
        if (cred.pid <= 0) return null;
        const so_peerpidfd = 77;
        var pidfd: linux.fd_t = -1;
        len = @sizeOf(linux.fd_t);
        return switch (linux.errno(linux.getsockopt(sock, linux.SOL.SOCKET, so_peerpidfd, std.mem.asBytes(&pidfd), &len))) {
            .SUCCESS => .{ .pid = cred.pid, .pidfd = pidfd },
            .NOPROTOOPT => .open(cred.pid),
            else => null,
        };
    }

    fn open(pid: linux.pid_t) ?Caller {
        if (pid <= 0) return null;
        const rc = linux.pidfd_open(pid, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .pid = pid, .pidfd = std.math.cast(linux.fd_t, rc) orelse return null };
    }

    pub fn close(c: Caller) void {
        _ = linux.close(c.pidfd);
    }

    /// Whether it still runs: `pid` has been its own all along, and what was read by it is its.
    fn runs(c: Caller) bool {
        var pfd = [_]linux.pollfd{.{ .fd = c.pidfd, .events = linux.POLL.IN, .revents = 0 }};
        while (true) {
            const rc = linux.poll(&pfd, 1, 0);
            if (linux.errno(rc) == .INTR) continue;
            return linux.errno(rc) == .SUCCESS and rc == 0;
        }
    }
};

/// Whether `caller` is one of the job's sandboxes'. Its mount namespace is not the runner's, and
/// each of what `job` knows holds for it.
pub fn inJob(a: Allocator, caller: Caller, job: Job) !bool {
    const ns = try Namespaces.ofJob(a, caller, job) orelse return false;
    ns.close();
    return true;
}

/// The step's user and mount namespaces and its root, held: they are what the clone enters, step
/// gone or not. Its cgroup and its id map are read by its pid, so the step is checked to still run
/// once everything has been (`ofJob`).
const Namespaces = struct {
    user: linux.fd_t,
    mnt: linux.fd_t,
    root: linux.fd_t,

    fn open(a: Allocator, pid: linux.pid_t) ?Namespaces {
        const user = openProc(a, pid, "ns/user", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null;
        const mnt = openProc(a, pid, "ns/mnt", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse {
            _ = linux.close(user);
            return null;
        };
        const root = openProc(a, pid, "root", .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }) orelse {
            _ = linux.close(user);
            _ = linux.close(mnt);
            return null;
        };
        return .{ .user = user, .mnt = mnt, .root = root };
    }

    fn close(ns: Namespaces) void {
        _ = linux.close(ns.user);
        _ = linux.close(ns.mnt);
        _ = linux.close(ns.root);
    }

    /// The caller's, the caller's to close, when it is one of the job's processes; null when not.
    fn ofJob(a: Allocator, caller: Caller, job: Job) !?Namespaces {
        if (caller.pid <= 0 or caller.pid == linux.getpid()) return null;
        const ns = open(a, caller.pid) orelse return null;
        var ours = false;
        defer if (!ours) ns.close();
        ours = try ns.areOfJob(a, caller.pid, job) and caller.runs();
        return if (ours) ns else null;
    }

    fn areOfJob(ns: Namespaces, a: Allocator, pid: linux.pid_t, job: Job) !bool {
        // A sandbox always has a mount namespace of its own.
        if (inode(ns.mnt) == ownInode("/proc/self/ns/mnt")) return false;
        if (job.cgroup_dir) |dir| if (!try inCgroup(a, pid, dir)) return false;
        if (job.id_base) |base| if (!try mapsRootAt(a, pid, base)) return false;
        if (job.userns_ino) |ino| if (!below(ns.user, ino)) return false;
        return true;
    }
};

fn openProc(a: Allocator, pid: linux.pid_t, what: []const u8, flags: linux.O) ?linux.fd_t {
    const path = std.fmt.allocPrintSentinel(a, "/proc/{d}/{s}", .{ pid, what }, 0) catch return null;
    const rc = linux.open(path, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    return std.math.cast(linux.fd_t, rc);
}

fn inode(fd: linux.fd_t) ?u64 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return st.ino;
}

fn ownInode(path: [*:0]const u8) ?u64 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    defer _ = linux.close(fd);
    return inode(fd);
}

/// Whether the user namespace `fd` is the one of inode `ino`, or below it.
fn below(fd: linux.fd_t, ino: u64) bool {
    const ns_get_parent = 0xb702;
    var at = fd;
    defer if (at != fd) {
        _ = linux.close(at);
    };
    for (0..33) |_| {
        if (inode(at) == ino) return true;
        const rc = linux.ioctl(at, ns_get_parent, 0);
        if (linux.errno(rc) != .SUCCESS) return false;
        if (at != fd) _ = linux.close(at);
        at = std.math.cast(linux.fd_t, rc) orelse return false;
    }
    return false;
}

/// Whether `pid`'s cgroup (cgroup v2's line of `/proc/<pid>/cgroup`) is `dir` or below it.
fn inCgroup(a: Allocator, pid: linux.pid_t, dir: []const u8) !bool {
    const text = try readProc(a, pid, "cgroup") orelse return false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "0::")) {
        const full = try std.fmt.allocPrint(a, "{s}{s}", .{ cgroup.mount_point, line[3..] });
        return container_options.under(full, dir);
    };
    return false;
}

/// Whether `pid`'s user namespace maps its root, and only from there on, at host id `base`: a
/// root runner's step's (`sandbox.mappedUserns`), of this job's slot.
fn mapsRootAt(a: Allocator, pid: linux.pid_t, base: u32) !bool {
    const text = try readProc(a, pid, "uid_map") orelse return false;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    const first = lines.next() orelse return false;
    var fields = std.mem.tokenizeAny(u8, first, " \t");
    const inside = std.fmt.parseInt(u32, fields.next() orelse return false, 10) catch return false;
    const outside = std.fmt.parseInt(u32, fields.next() orelse return false, 10) catch return false;
    return inside == 0 and outside == base and lines.next() == null;
}

fn readProc(a: Allocator, pid: linux.pid_t, what: []const u8) !?[]const u8 {
    const fd = openProc(a, pid, what, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null;
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return null;
        if (rc == 0) break;
        n += rc;
    }
    return try a.dupe(u8, buf[0..n]);
}

pub const Source = struct {
    /// Absolute and clean, as the step sees it.
    path: []const u8,
    read_only: bool = false,
    /// `-v`: a missing source is made, a directory (and its parents), as the step's root.
    make: bool = false,
};

/// A bind's source, cloned: the container's for as long as it is there.
pub const Tree = struct {
    /// The detached mount.
    mount: linux.fd_t,
    /// The step's user and mount namespaces, held: a detached mount is cloned only in the mount
    /// namespace it came from, so each start of the container has its own clone made there
    /// (`again`), the step gone or not.
    user: linux.fd_t,
    mnt: linux.fd_t,

    pub fn close(t: Tree) void {
        for ([_]linux.fd_t{ t.mount, t.user, t.mnt }) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
    }
};

pub const Clone = union(enum) {
    /// The caller's to close.
    tree: Tree,
    /// Docker's status and message.
    refused: struct { status: u16, message: []const u8 },
};

/// The most the child is waited for: an open on a stalled network filesystem of the step's is
/// given up on, and the child killed.
const wait_ms = 30_000;

const not_the_jobs = "the bind mount was asked for by a process that is not the job's";

/// `src` as `caller`, a process of the job, sees it, a detached mount for the container: or why
/// not. It is checked to be the job's (as `inJob`) on the same namespaces the clone then enters.
pub fn clone(a: Allocator, caller: Caller, job: Job, src: Source) !Clone {
    std.debug.assert(src.path.len > 0 and src.path[0] == '/');
    const ns = try Namespaces.ofJob(a, caller, job) orelse return refused(403, not_the_jobs);
    var kept = false;
    defer if (kept) {
        _ = linux.close(ns.root);
    } else ns.close();
    // Everything the child uses, made before the fork: it must not allocate.
    const rel = std.mem.trim(u8, src.path, "/");
    var open: Open = .{
        .root = ns.root,
        .target = try a.dupeSentinel(u8, if (rel.len == 0) "." else rel, 0),
        .read_only = src.read_only,
    };
    if (src.make) {
        var parents: std.ArrayList([:0]const u8) = .empty;
        var names: std.ArrayList([:0]const u8) = .empty;
        var i: usize = 0;
        while (i < rel.len) {
            const end = std.mem.indexOfScalarPos(u8, rel, i, '/') orelse rel.len;
            try parents.append(a, try a.dupeSentinel(u8, if (i == 0) "." else rel[0 .. i - 1], 0));
            try names.append(a, try a.dupeSentinel(u8, rel[i..end], 0));
            i = end + 1;
        }
        open.parents = parents.items;
        open.names = names.items;
    }
    const r = try forked(ns.user, ns.mnt, .{ .open = open }) orelse
        return refused(500, try std.fmt.allocPrint(a, "the step's {s} could not be cloned in time", .{src.path}));
    if (r.stage != .done) return refusal(a, src.path, r.stage, r.errno);
    kept = true;
    return .{ .tree = .{ .mount = r.fd, .user = ns.user, .mnt = ns.mnt } };
}

/// `t`'s mount cloned again, in the step's namespaces it holds, for one start of the container:
/// its `mount` alone, the caller's to close; or why not. Null where the kernel clones no detached
/// mount (before Linux 6.15): `t.mount` itself is all there is, for one start.
pub fn again(a: Allocator, t: Tree, path: []const u8) !?Clone {
    const r = try forked(t.user, t.mnt, .{ .again = t.mount }) orelse
        return refused(500, try std.fmt.allocPrint(a, "the step's {s} could not be cloned in time", .{path}));
    if (r.stage == .clone and r.errno == @backingInt(linux.E.INVAL)) return null;
    if (r.stage != .done) return try refusal(a, path, r.stage, r.errno);
    return .{ .tree = .{ .mount = r.fd, .user = -1, .mnt = -1 } };
}

fn refused(status: u16, message: []const u8) Clone {
    return .{ .refused = .{ .status = status, .message = message } };
}

/// What the child does in the step's namespaces.
const Work = union(enum) {
    /// The source opened from the step's root, made first when missing and `parents` are given.
    open: Open,
    /// A held mount cloned again.
    again: linux.fd_t,
};

const Open = struct {
    root: linux.fd_t,
    target: [*:0]const u8,
    parents: []const [:0]const u8 = &.{},
    names: []const [:0]const u8 = &.{},
    read_only: bool,
};

/// `work` done by a child in the namespaces `user` and `mnt`, its report; null when none came in
/// time.
fn forked(user: linux.fd_t, mnt: linux.fd_t, work: Work) !?Received {
    const same_user = inode(user) == ownInode("/proc/self/ns/user");
    var pair: [2]linux.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &pair)) != .SUCCESS)
        return error.SocketFailed;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        _ = linux.close(pair[0]);
        _ = linux.close(pair[1]);
        return error.ForkFailed;
    }
    if (rc == 0) {
        _ = linux.close(pair[0]);
        child(pair[1], user, mnt, same_user, work);
    }
    _ = linux.close(pair[1]);
    defer _ = linux.close(pair[0]);
    const child_pid = std.math.cast(linux.pid_t, rc) orelse return error.ForkFailed;
    const got = receive(pair[0]);
    if (got == null) _ = linux.kill(child_pid, .KILL);
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(child_pid, &status, 0)) == .INTR) {}
    return got;
}

/// Where the child stopped.
const Stage = enum(u8) { done, userns, ids, mntns, open, make, special, clone, attr };

fn refusal(a: Allocator, path: []const u8, stage: Stage, errno: u16) !Clone {
    const e: linux.E = @fromBackingInt(errno);
    if (e == .NOSYS) return refused(501, "not supported by zig-runner yet: bind mounts on this kernel: " ++
        "they need Linux 5.12 or later (open_tree, move_mount, mount_setattr)");
    return switch (stage) {
        .done => unreachable,
        .userns, .ids, .mntns => refused(500, try std.fmt.allocPrint(a, "the step's namespaces could not be " ++
            "entered for the bind mount of {s}: {t}", .{ path, e })),
        .open => switch (e) {
            .NOENT => refused(400, try std.fmt.allocPrint(a, "invalid mount config for type \"bind\": bind " ++
                "source path does not exist: {s}", .{path})),
            .ACCES, .PERM => refused(400, try std.fmt.allocPrint(a, "the step may not reach {s}: permission denied", .{path})),
            .LOOP => refused(400, try std.fmt.allocPrint(a, "{s}: too many levels of symbolic links", .{path})),
            .NOTDIR => refused(400, try std.fmt.allocPrint(a, "{s}: a part of the path is not a directory", .{path})),
            else => refused(500, try std.fmt.allocPrint(a, "the step's {s} could not be opened: {t}", .{ path, e })),
        },
        .make => refused(400, try std.fmt.allocPrint(a, "the bind mount's source {s} could not be made: {t}", .{ path, e })),
        .special => refused(400, try std.fmt.allocPrint(a, "{s} is the step's /proc or /sys, which a container " ++
            "is not given", .{path})),
        .clone, .attr => refused(500, try std.fmt.allocPrint(a, "the step's {s} could not be mounted for the " ++
            "container: {t}", .{ path, e })),
    };
}

/// What the child says, two bytes and an errno, with the mount's descriptor when it is done.
const Report = extern struct { stage: u8, pad: u8 = 0, errno: u16 = 0 };

const open_tree_clone = 1;
const at_recursive = 0x8000;

/// The child's work, in the step's namespaces: only system calls, then its exit.
fn child(sock: linux.fd_t, user: linux.fd_t, mnt: linux.fd_t, same_user: bool, work: Work) noreturn {
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    if (!same_user) {
        // Its root: what it makes is the step's root's, and it may read what that root may.
        stop(sock, .userns, linux.setns(user, linux.CLONE.NEWUSER));
        _ = linux.setgroups(0, sandbox.no_groups);
        stop(sock, .ids, linux.setresgid(0, 0, 0));
        stop(sock, .ids, linux.setresuid(0, 0, 0));
    }
    stop(sock, .mntns, linux.setns(mnt, linux.CLONE.NEWNS));
    const o = switch (work) {
        .open => |o| o,
        .again => |held| {
            const rc = linux.syscall3(
                .open_tree,
                word(held),
                @intFromPtr(""),
                open_tree_clone | at_recursive | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
            );
            stop(sock, .clone, rc);
            send(sock, .{ .stage = @backingInt(Stage.done) }, std.math.cast(linux.fd_t, rc) orelse report(sock, .clone, .BADF));
            linux.exit_group(0);
        },
    };
    const path_flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true };
    var opened = sandbox.openIn(o.root, o.target, path_flags, 0, 0);
    if (opened == .err and opened.err == .NOENT and o.parents.len > 0) {
        for (o.parents, o.names) |p, n| {
            const dir = switch (sandbox.openIn(o.root, p, .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true }, 0, 0)) {
                .fd => |f| f,
                .err => |e| report(sock, .make, e),
            };
            const rc = linux.mkdirat(dir, n, 0o755);
            _ = linux.close(dir);
            if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) report(sock, .make, linux.errno(rc));
        }
        opened = sandbox.openIn(o.root, o.target, path_flags, 0, 0);
    }
    const fd = switch (opened) {
        .fd => |f| f,
        .err => |e| report(sock, .open, e),
    };
    // `struct statfs`, its type first (a word on the 64-bit machines the runner is built for).
    var fs: [32]usize = @splat(0);
    if (linux.errno(linux.syscall2(.fstatfs, word(fd), @intFromPtr(&fs))) == .SUCCESS) {
        const proc_magic = 0x9fa0;
        const sysfs_magic = 0x62656572;
        if (fs[0] == proc_magic or fs[0] == sysfs_magic) report(sock, .special, .SUCCESS);
    }
    const tree_rc = linux.syscall3(
        .open_tree,
        word(fd),
        @intFromPtr(""),
        open_tree_clone | at_recursive | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
    );
    stop(sock, .clone, tree_rc);
    const tree = std.math.cast(linux.fd_t, tree_rc) orelse report(sock, .clone, .BADF);
    const rdonly = 0x1;
    const nosuid = 0x2;
    const nodev = 0x4;
    var attr: MountAttr = .{ .set = nosuid | nodev };
    if (o.read_only) attr.set |= rdonly;
    stop(sock, .attr, linux.syscall5(.mount_setattr, tree_rc, @intFromPtr(""), linux.AT.EMPTY_PATH | at_recursive, @intFromPtr(&attr), @sizeOf(MountAttr)));
    send(sock, .{ .stage = @backingInt(Stage.done) }, tree);
    linux.exit_group(0);
}

/// A descriptor as a system call's argument; a negative one as one no call takes (EBADF).
fn word(fd: linux.fd_t) usize {
    return std.math.cast(usize, fd) orelse std.math.maxInt(usize);
}

const MountAttr = extern struct { set: u64, clr: u64 = 0, propagation: u64 = 0, userns_fd: u64 = 0 };

fn stop(sock: linux.fd_t, stage: Stage, rc: usize) void {
    const e = linux.errno(rc);
    if (e != .SUCCESS) report(sock, stage, e);
}

fn report(sock: linux.fd_t, stage: Stage, e: linux.E) noreturn {
    send(sock, .{ .stage = @backingInt(stage), .errno = @backingInt(e) }, null);
    linux.exit_group(1);
}

const cmsg_data_at = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
const cmsg_space = cmsg_data_at + std.mem.alignForward(usize, @sizeOf(linux.fd_t), linux.cmsg_align);
const native_endian = @import("builtin").cpu.arch.endian();

fn send(sock: linux.fd_t, r: Report, fd: ?linux.fd_t) void {
    const bytes = std.mem.asBytes(&r);
    const iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    var control: [cmsg_space]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    if (fd) |f| {
        std.mem.writeInt(usize, control[0..@sizeOf(usize)], cmsg_data_at + @sizeOf(linux.fd_t), native_endian);
        std.mem.writeInt(i32, control[@offsetOf(linux.cmsghdr, "level")..][0..4], linux.SOL.SOCKET, native_endian);
        std.mem.writeInt(i32, control[@offsetOf(linux.cmsghdr, "type")..][0..4], linux.SCM.RIGHTS, native_endian);
        std.mem.writeInt(linux.fd_t, control[cmsg_data_at..][0..@sizeOf(linux.fd_t)], f, native_endian);
    }
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = if (fd != null) &control else null,
        .controllen = if (fd != null) control.len else 0,
        .flags = 0,
    };
    while (linux.errno(linux.sendmsg(sock, &msg, 0)) == .INTR) {}
}

const Received = struct { stage: Stage, errno: u16, fd: linux.fd_t };

/// The child's report, waited for `wait_ms` at most; null when none came (it hung, or died).
fn receive(sock: linux.fd_t) ?Received {
    var pfd = [_]linux.pollfd{.{ .fd = sock, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&pfd, 1, wait_ms);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
        break;
    }
    var r: Report = .{ .stage = 0 };
    const bytes = std.mem.asBytes(&r);
    var iov = [_]std.posix.iovec{.{ .base = bytes.ptr, .len = bytes.len }};
    var control: [cmsg_space]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    var msg: linux.msghdr = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    const rc = while (true) {
        const rc = linux.recvmsg(sock, &msg, linux.MSG.CMSG_CLOEXEC);
        if (linux.errno(rc) != .INTR) break rc;
    };
    if (linux.errno(rc) != .SUCCESS or rc != bytes.len) return null;
    const stage = std.enums.fromInt(Stage, r.stage) orelse return null;
    const fd = fdIn(control[0..@min(msg.controllen, control.len)]);
    if (stage == .done) {
        const f = fd orelse return null;
        return .{ .stage = stage, .errno = 0, .fd = f };
    }
    if (fd) |f| _ = linux.close(f);
    return .{ .stage = stage, .errno = r.errno, .fd = -1 };
}

fn fdIn(control: []const u8) ?linux.fd_t {
    if (control.len < cmsg_data_at + @sizeOf(linux.fd_t)) return null;
    const level = std.mem.readInt(i32, control[@offsetOf(linux.cmsghdr, "level")..][0..4], native_endian);
    const kind = std.mem.readInt(i32, control[@offsetOf(linux.cmsghdr, "type")..][0..4], native_endian);
    if (level != linux.SOL.SOCKET or kind != linux.SCM.RIGHTS) return null;
    return std.mem.readInt(linux.fd_t, control[cmsg_data_at..][0..@sizeOf(linux.fd_t)], native_endian);
}

test "stepbind: the runner itself, and a process outside the job's cgroup, are not the job's" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const own = Caller.open(linux.getpid()) orelse return error.SkipZigTest;
    defer own.close();
    try std.testing.expect(!try inJob(a, own, .{}));
    try std.testing.expect(Caller.open(0) == null);
    try std.testing.expect(Caller.open(-1) == null);
    // PID 1 is the host's (or a container's) init: outside any job's cgroup, and not a step's
    // user namespace.
    const init = Caller.open(1) orelse return error.SkipZigTest;
    defer init.close();
    try std.testing.expect(!try inJob(a, init, .{ .cgroup_dir = "/sys/fs/cgroup/zr-no-such-job" }));
    try std.testing.expect(!try inJob(a, init, .{ .id_base = 1 << 30 }));
    const got = try clone(a, own, .{}, .{ .path = "/tmp" });
    if (got == .tree) got.tree.close();
    try std.testing.expectEqual(@as(u16, 403), got.refused.status);
}

const TestAddress = extern union { base: linux.sockaddr, un: linux.sockaddr.un };

/// A child of the test's in a mount namespace of its own, connected to `to` when it is given; it
/// says on `ready` whether it could be made, and waits to be killed.
fn testPeer(to: ?*const TestAddress, ready: linux.fd_t) !linux.pid_t {
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc > 0) return std.math.cast(linux.pid_t, rc) orelse error.ForkFailed;
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    const flags: usize = if (linux.geteuid() == 0) linux.CLONE.NEWNS else linux.CLONE.NEWNS | linux.CLONE.NEWUSER;
    var ok = linux.errno(linux.unshare(flags)) == .SUCCESS;
    if (to) |addr| {
        const s = std.math.cast(linux.fd_t, linux.socket(linux.AF.UNIX, linux.SOCK.STREAM, 0)) orelse -1;
        ok = ok and linux.errno(linux.connect(s, &addr.base, @sizeOf(linux.sockaddr.un))) == .SUCCESS;
    }
    _ = linux.write(ready, if (ok) "y" else "n", 1);
    while (true) _ = linux.pause();
}

fn endPeer(pid: linux.pid_t) void {
    _ = linux.kill(pid, .KILL);
    var status: i32 = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
}

test "stepbind: the caller is the process that connected, and is taken for no other once it has ended" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // An abstract address of the test's own.
    var addr: TestAddress = .{ .un = .{ .path = @splat(0) } };
    _ = try std.fmt.bufPrint(addr.un.path[1..], "zr-stepbind-{d}", .{linux.getpid()});
    const listener = std.math.cast(linux.fd_t, linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)) orelse return error.SkipZigTest;
    defer _ = linux.close(listener);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(listener, &addr.base, @sizeOf(linux.sockaddr.un))));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(listener, 1)));
    var ready: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })));
    defer for (ready) |fd| {
        _ = linux.close(fd);
    };
    var said: [1]u8 = undefined;

    const other = try testPeer(null, ready[1]);
    defer endPeer(other);
    _ = linux.read(ready[0], &said, 1);
    // No user namespace for a rootless test here (Ubuntu's AppArmor).
    if (said[0] != 'y') return error.SkipZigTest;
    const peer = try testPeer(&addr, ready[1]);
    var ended = false;
    defer if (!ended) endPeer(peer);
    _ = linux.read(ready[0], &said, 1);
    try std.testing.expectEqual(@as(u8, 'y'), said[0]);
    const conn = std.math.cast(linux.fd_t, linux.accept4(listener, null, null, linux.SOCK.CLOEXEC)) orelse return error.TestUnexpectedResult;
    defer _ = linux.close(conn);

    const caller = Caller.of(conn) orelse return error.TestUnexpectedResult;
    defer caller.close();
    try std.testing.expectEqual(peer, caller.pid);
    try std.testing.expect(try inJob(a, caller, .{}));
    // The same from a pid, as before Linux 6.5.
    const opened = Caller.open(peer) orelse return error.TestUnexpectedResult;
    defer opened.close();
    try std.testing.expect(try inJob(a, opened, .{}));

    endPeer(peer);
    ended = true;
    // Its pid now another process's, one that would pass by itself.
    const passes = Caller.open(other) orelse return error.TestUnexpectedResult;
    defer passes.close();
    try std.testing.expect(try inJob(a, passes, .{}));
    for ([_]Caller{ caller, opened }) |gone| {
        try std.testing.expect(!try inJob(a, .{ .pid = other, .pidfd = gone.pidfd }, .{}));
        const got = try clone(a, .{ .pid = other, .pidfd = gone.pidfd }, .{}, .{ .path = "/tmp" });
        if (got == .tree) got.tree.close();
        try std.testing.expectEqual(@as(u16, 403), got.refused.status);
    }
}
