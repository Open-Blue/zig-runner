//! One step in a sandbox of its own: a fresh overlay on the job's layers, user, mount, PID, UTS and
//! IPC namespaces (and the job's network namespace on a root runner), a minimal /dev, /proc with
//! its sensitive files masked, pivot_root, Docker's default capabilities, no_new_privs, a seccomp
//! filter, and `sh -c <script>`.
//!
//! The runner is multi-threaded, and a thread may not unshare a user namespace, so each step runs
//! in a helper process: the runner's own binary started as `zig-runner native-step` (`command`).
//! `run` is the runner's side, `main` the helper's. The helper's stdin carries the step's `Spec`
//! as one line of JSON and then stays open as its lifeline: when it closes, because the runner
//! stops the step (`Running.kill`) or the runner itself is gone, the helper kills the step's PID 1,
//! and with it every process in the step's PID namespace. Before that the runner can warn the step
//! through it (`Running.warn`), a byte each, and the helper signals the step's processes
//! (`Warning`). The helper's stdout is the step's stdout and stderr, streamed into the job's log
//! as it is read; its stderr carries only its own failures, so anything there means the sandbox,
//! not the step, failed.
//!
//! It does what BuildKit's runc executor would. runc does implicitly several things a step
//! relies on, each explicit here: HOME from the image's /etc/passwd when the env has
//! none, the host's /etc/resolv.conf and /etc/hosts, a /dev of a few nodes, /proc for the step's
//! PID namespace with runc's masked and read-only paths, the working directory made when it is
//! missing, umask 022, Docker's default capability set and seccomp profile (its allow list,
//! `seccomp.zig`), and killing every process of the step when its first one ends (unless the steps after it are to
//! find them: `Spec.keep`, "a step's processes that outlive it").
//!
//! Every path inside the overlay is resolved inside it (`openIn`): the layers are the steps' to
//! write, and a symlink a step left must not send the helper to the host's files.

const std = @import("std");
const linux = std.os.linux;
const seccomp = @import("seccomp.zig");
const health = @import("health.zig");
const net = @import("net.zig");
const phases = @import("phases.zig");
const host_paths = @import("host_paths.zig");
const devices = @import("devices.zig");
const container_options = @import("container_options.zig");

const Allocator = std.mem.Allocator;

/// The helper's subcommand (`main.zig` dispatches it before anything else runs).
pub const command = "native-step";

/// The mount point, in the job's directory, of the tmpfs that holds a step's secret files
/// (`Spec.File.keep`): mounted in the step's own mount namespace, so it is nowhere on the host's
/// disk or in its mounts, and gone with the step.
pub const secrets_dir = "S";

/// What the helper is told to run. Paths of layers are relative to `root` (the job's directory),
/// which keeps overlay's mount options short however many layers there are.
pub const Spec = struct {
    /// The job's directory: holds the layers, the work directory and the mount points.
    root: []const u8,
    /// Lower layers, top first; the last is the image's rootfs (absolute).
    lowers: []const []const u8,
    /// This step's layer, the overlay work directory and where the overlay is mounted.
    upper: []const u8,
    work: []const u8,
    merged: []const u8,
    /// The step's working directory inside.
    workdir: []const u8,
    /// Who the step runs as inside.
    uid: u32 = 0,
    gid: u32 = 0,
    /// A non-root step's supplementary groups, as the job sees them.
    groups: []const u32 = &.{},
    argv: []const []const u8,
    /// What is executed: a path inside the root, or "" for `argv[0]` looked up in the env's PATH
    /// there, as Docker starts an image's entrypoint (a service's, `services.zig`).
    exec: []const u8 = "/bin/sh",
    /// `NAME=value`, the whole environment.
    env: []const []const u8,
    /// Files written into the overlay before the step and removed after it (a script holding a
    /// secret, `Resolved.run.script_mounted`), or left in it (`File.keep`).
    files: []const File = &.{},
    /// Host paths mounted into the step (`Backend.Config.binds`, and the job's resolv.conf).
    binds: []const Bind = &.{},
    /// How the helper gets its user namespace (`Userns`).
    userns: Userns,
    /// `mapped`: the first host id of the job's range; ids 0 to `id_count` - 1 inside are
    /// `id_base` onwards outside.
    id_base: u32 = 0,
    id_count: u32 = 0,
    /// `mapped`: the host id a `docker run -u` user or group past `id_count` is mapped to (one
    /// id of the slot's own, `Backend.highId`), as Docker, which has no user namespace, runs
    /// any uid. Null: none past `id_count` is mapped, and such a user fails to start.
    high_id: ?u32 = null,
    /// The job's network namespace (a bind-mounted namespace file), when it has one.
    netns: ?[]const u8 = null,
    /// A service's number in the job (`services.zig`): it gets a network namespace of its own,
    /// joined to the job's (`net.serviceUp`, #901), once the helper is in the job's. Null for a
    /// step, and for a service of a job with no network of its own, which shares the job's.
    service_net: ?u32 = null,
    /// A rootless job's own user and network namespaces (`rootless_net.zig`), joined before
    /// anything else: a job with services on a rootless runner (`userns` is then `self`).
    join: ?Join = null,
    /// A layer below every other, the image's included (and below a container's image), with
    /// empty files where the job's resolver and hosts file are bound (`/etc/resolv.conf`,
    /// `/etc/hosts`): an image without them (Alpine's, most of Docker Hub's but Debian's and
    /// Ubuntu's) still gets them, as Docker and BuildKit make them, and no step's layer ever
    /// holds the mount point. An image's own file is above it, and its directories' owners and
    /// modes win. Relative to `root`, as the job's layers are; seen as the image's own ids.
    mount_points: ?[]const u8 = null,
    /// The job's cgroup (`cgroup.zig`), which the helper joins before anything else, so every
    /// process of the step is born in it and held to its limits.
    cgroup: ?[]const u8 = null,
    /// How many of `lowers`, counted from the last (the rootfs), are the image's: owned on disk
    /// by ids 0 to 65535 and, on a root runner, seen through the job's ids (`idmapLowers`). The
    /// Zig cache seeds' layers sit just above the rootfs (`volumes.zig`).
    image_layers: u32 = 1,
    /// `mapped`: for each of the job's own layers (the first `lowers.len - image_layers`), whether
    /// its files have the canonical ids, 0 to 65535 on disk (a stored layer: `Store.unshift`), and
    /// are seen through the job's ids as the image's are; the others have the slot's host ids.
    /// Missing entries are false.
    canonical: []const bool = &.{},
    /// `mapped`: the step's upper is written through a mount idmapped as the lowers are
    /// (`canonicalUpper`), so what the step writes has the canonical ids on disk, 0 to 65535,
    /// and needs no shift (`Store.unshift`) afterwards. Not with a container that has an owner
    /// (`jobView` maps that job's directory its own way).
    upper_canonical: bool = false,
    /// `upper_canonical`: the file, relative to `root`, that keeps the job's user namespace for the
    /// upper's map (`Backend.keepUserns`), made once for the job; "" or a file that cannot be opened
    /// makes the same namespace for this step.
    upper_userns: []const u8 = "",
    /// `mapped`: the first on-disk id of the cache volumes' range (`Bind.volume`), which the job
    /// sees as its 0 onwards.
    volume_id_base: u32 = 0,
    /// A service (`services.zig`): it runs until it is stopped, and the helper says when it is
    /// ready (`health.supervise`).
    service: ?health.Ready = null,
    /// A Docker action's container: the step runs in its image instead of the job's overlay,
    /// with directories of the job's overlay bound in (`Container`). `argv` is then the action's
    /// command, its first word found through the env's PATH as `docker run` finds it; otherwise
    /// `argv` runs under `/bin/sh`.
    container: ?Container = null,
    /// A job container's `options:` the sandbox carries out (`container_options.zig`), for the
    /// job's own steps: a Docker action's container has none of them, as on GitHub.
    container_opts: ContainerOpts = .{},
    /// The host's devices this sandbox has (`devices.zig`), only on a root runner (`mapped`): a node
    /// for each in its `/dev`, and the GPU driver's files.
    devices: devices.Given = .{},
    /// A container the job's Docker API runs (`api_run.zig`): `argv` is its PID 1, found as
    /// `docker run` finds it and signalled as `docker kill` signals it, and its stderr is apart
    /// from its stdout (`Docker.stderr`).
    docker: ?Docker = null,
    /// Whether a setuid program may raise the process's ids on a root runner (`mapped`), where it
    /// reaches only the job's own root: false lets it, as Docker does for a container; true is
    /// `--security-opt no-new-privileges`. Null is a step's rule: the flag for a process that
    /// starts as the job's root, none for one that starts as another user (the runner user's
    /// sudo). A rootless runner always sets it.
    no_new_privs: ?bool = null,
    /// A step of the job's: what it leaves running in the background lives until the job ends, as
    /// on GitHub (`Kept`). Otherwise its first process's end is every process's. Only on a root
    /// runner (`mapped`), with a cgroup.
    keep: bool = false,
    /// The sandbox an earlier step left running (`Kept`): this one runs in it (`enterStep`)
    /// rather than on an overlay of its own, or, a Docker action's `container`, shares its files.
    enter: ?Enter = null,

    /// PID 1's namespaces and root, as descriptors the helper inherits.
    pub const Enter = struct {
        user: linux.fd_t,
        mnt: linux.fd_t,
        uts: linux.fd_t,
        ipc: linux.fd_t,
        pid: linux.fd_t,
        net: linux.fd_t,
        root: linux.fd_t,
        /// A cgroup for this step's processes, below the steps', which the helper makes: a stop
        /// of the step reaches them and nothing an earlier step left.
        step_cgroup: []const u8 = "",
        /// The binds (`Spec.binds`) made since the kept step began, for this step alone.
        binds: []const Bind = &.{},
        /// A Docker action's: the job's user, by the container's ids, who is given what its root
        /// makes or changes in the shares (`giveChanged`). Null when that user is root.
        give: ?struct { uid: u32, gid: u32 } = null,
    };

    pub const Docker = struct {
        /// A FIFO (absolute), which the runner made and holds open for reading: the container's
        /// stderr, as Docker keeps it apart from its stdout. Opened by the helper while it is
        /// still the host's user that may.
        stderr: []const u8,
        /// `docker run -t`: the container's program gets a pty of its own `/dev/pts` as its
        /// stdin, stdout and stderr, and as its controlling terminal in a session of its own, as
        /// runc starts one. The pty's master is read into the helper's stdout (`copyPty`), so its
        /// output is one stream, as Docker gives a TTY container's; the FIFO above is unused.
        tty: bool = false,
        /// The window's size from the create (`HostConfig.ConsoleSize`); 0 leaves the kernel's.
        rows: u16 = 0,
        cols: u16 = 0,
    };

    /// `--hostname`, `--shm-size` and `--tmpfs`, as `docker create` sets them on the job container.
    pub const ContainerOpts = struct {
        /// The step's UTS hostname; empty keeps the host's.
        hostname: []const u8 = "",
        /// `/dev/shm`'s size in bytes; 0 for the default (`default_shm_size`).
        shm_size: u64 = 0,
        tmpfs: []const Tmpfs = &.{},
    };

    /// One `--tmpfs`: a new tmpfs at `path`, made if missing, mounted nosuid and nodev, and
    /// noexec unless asked otherwise, as Docker mounts one.
    pub const Tmpfs = struct {
        path: []const u8,
        /// Bytes; 0 for the kernel's default (half the memory, charged to the job's cgroup).
        size: u64 = 0,
        mode: u32 = 0o1777,
        exec: bool = false,
        read_only: bool = false,
    };

    pub const Bind = struct {
        host: []const u8,
        at: []const u8,
        read_only: bool = true,
        /// Only over a file or directory the image has: making one would put it in the layer.
        optional: bool = false,
        /// A cache volume or a job container's named one (`volumes.zig`): nosuid and nodev,
        /// read-only only when `read_only` is (a named `:ro` one), and on a root runner its
        /// files' on-disk ids are the volumes' range (`Spec.volume_id_base`), seen as the job's
        /// own through an idmapped mount, so a volume filled in one slot is the next slot's too.
        volume: bool = false,
        /// A cache volume's root, `<store>/volumes`: `host` is below it. Reached as the operator
        /// set it up, links and all; from there on no link is followed (`openVolume`).
        volume_root: []const u8 = "",
        /// A cache volume the step sees through an overlay (`overlayVolumeIn`): the volume
        /// read-only below, and this directory's `upper` (its `work` beside it) above, the job's
        /// own, relative to `Spec.root` or absolute. What the step writes there lands in the job's
        /// layer, never in the volume another job runs from, which the runner adds to only when
        /// the job ends, by rename (`Backend.publishToolCache`). Empty: the volume itself, writable.
        overlay: []const u8 = "",
        /// Its mount point is made when the overlay has none, owned by the job's root, as BuildKit
        /// makes a cache mount's missing parents.
        make: bool = false,
        /// A build's `RUN --mount=type=cache` (`docker_action.cacheBinds`): bound into the
        /// container, its mount point made there, though the job's own volumes never are.
        in_container: bool = false,
        /// nosuid and nodev (a JavaScript runtime's files from the store, `Backend.applyMounts`):
        /// a setuid file or a device node there is never one for the step.
        nosuid: bool = false,
        /// A job container's host-path volume (`host_paths.zig`): `host` is canonical and was
        /// checked against the operator's list, and is opened with no symlink followed, so one
        /// swapped in since fails the step. Not recursive, nosuid and nodev, read-only when
        /// `read_only`, and on a root runner idmapped as a cache volume is where its filesystem
        /// can be (`bindHostIn`).
        host_path: bool = false,
        /// A host path whose filesystem the kernel cannot idmap is bound with the host's ids
        /// (`RUNNER_NATIVE_HOST_PATHS_UNMAPPED`); otherwise the step fails.
        unmapped_ok: bool = false,
        /// An API container's `-v SRC:DST` (`stepbind.zig`): `host` is the runner's descriptor of
        /// a detached mount, cloned from the step that asked (`/proc/<runner>/fd/<n>`), opened as
        /// the host's user before anything else, and cloned again here (`bindTreeIn`). Its mount
        /// point is made as the source's kind, a directory or an empty file.
        tree: bool = false,
    };

    /// The job's overlay (`lowers`, `upper`) is still mounted, and this step's layer is where
    /// what the action writes into the shared directories lands, as GitHub's `docker run` writes
    /// into the host's workspace through its bind. `files` go into the job's overlay too.
    pub const Container = struct {
        /// The image's layers, absolute, top first: its filesystem, or a built image's layers
        /// over its base's (`dockerfile.build`). Each is the image's own ids, idmapped on a root
        /// runner as the job's rootfs is.
        lowers: []const []const u8,
        /// The container's own layer (thrown away when the step ends, as `docker run --rm`
        /// does, or a build's new layer), its work directory and its mount point, relative to
        /// `root` or absolute.
        upper: []const u8,
        work: []const u8,
        merged: []const u8,
        /// Directories of the job's overlay bound into the container: made in the job's overlay
        /// when missing, resolved inside each overlay.
        shares: []const Share = &.{},
        /// An image whose `USER` is not the job's: the shares are seen by the step as that user's
        /// (`Owner`). Only on a root runner (`Userns.mapped`).
        owner: ?Owner = null,

        pub const Share = struct { from: []const u8, at: []const u8 };

        /// Who the image's `USER` is, and who the job's runner user is, both as the job's ids
        /// (below `Spec.id_count`). The shares are the job's overlay seen through an idmap that
        /// swaps the two: what the job's user owns on disk, the step's user owns, and what the
        /// step's user makes lands on disk as the job's user's, in the job's range and no other.
        /// An overlay cannot be idmapped itself, so its layers are (`jobView`).
        pub const Owner = struct {
            uid: u32,
            gid: u32,
            /// The user's supplementary groups from the image's /etc/group, as the job sees them.
            groups: []const u32 = &.{},
            job_uid: u32,
            job_gid: u32,
        };
    };

    pub const File = struct {
        path: []const u8,
        contents: []const u8,
        mode: u32 = 0o444,
        /// Left in the layer, as a file of the job's (the event payload). Otherwise the
        /// file holds a secret (a script with one in it) and never reaches the store's disk: it
        /// is written to a tmpfs of the step's own (`secrets_dir`) and bound at `path` over an
        /// empty file, which goes once the step ends.
        keep: bool = false,
        /// A container's file (`Container.owner`) owned by the step's user rather than root.
        own: bool = false,
        /// With `keep` false: bound read-only, for a script the step's processes must not change
        /// (a job hook's, `steps/hooks.zig`).
        read_only: bool = false,
        /// A build's `RUN --mount=type=secret` (`docker_action.GivenSecrets`): `contents` is the
        /// value in base64 (a secret is any bytes, the spec JSON), written to the step's tmpfs
        /// owned by `uid`:`gid` with `mode`, and bound read-only, nosuid, nodev and noexec in the
        /// container's root, not the job's overlay. Its mount point, and the directories made
        /// for it, are removed once the step ends (`bindBuildSecretIn`); a file the image has
        /// there is left as it was.
        build_secret: bool = false,
        uid: u32 = 0,
        gid: u32 = 0,
    };
};

/// How the helper gets a user namespace. `mapped`: the runner is root, and the job's range of
/// host ids (`Spec.id_base`) is mapped whole, so its root and every other user are nobody on the
/// host. `self`: rootless, it makes one itself, mapping the runner's user to root, and only root.
/// `inherited`: rootless, started inside one already (under `unshare -r -m`, where an LSM lets
/// only allow-listed programs make user namespaces, as Ubuntu's AppArmor does).
pub const Userns = enum { mapped, self, inherited };

/// A rootless job's own user namespace, with the runner user's subordinate ids, and the network
/// namespace it owns (`rootless_net.zig`): `/proc/<pid>/ns/...` of the helper that holds them,
/// with the inode numbers they had when it said they were made, so a helper that is gone, its pid
/// taken by another process of the runner's user, is never joined for it.
pub const Join = struct {
    userns: []const u8,
    netns: []const u8,
    userns_ino: u64,
    netns_ino: u64,
    /// A user namespace of the process's own inside the job's, mapping only its root, as a
    /// rootless step's is without a network (a step's: what it writes stays the runner's own
    /// user's on the host, as the store expects); false stays in the job's, with its range (a
    /// service's, whose entrypoint drops to its image's users).
    own_userns: bool = true,
};

/// Into the job's user namespace, then its network (`Join`), each checked to be the one the
/// runner was told of; the process then has every capability in the job's namespace, and none
/// on the host. Both opened first, while the process is still the host's user that may.
pub fn enterJob(arena: Allocator, j: Join) void {
    const user = openJobNs(arena, j.userns, j.userns_ino, "open the job's user namespace");
    const network = openJobNs(arena, j.netns, j.netns_ino, "open the job's network namespace");
    check("enter the job's user namespace", linux.setns(user, linux.CLONE.NEWUSER));
    check("enter the job's network namespace", linux.setns(network, linux.CLONE.NEWNET));
    _ = linux.close(user);
    _ = linux.close(network);
}

fn openJobNs(arena: Allocator, path: []const u8, ino: u64, what: []const u8) linux.fd_t {
    const rc = linux.open(z(arena, path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    check(what, rc);
    const ebadf: u32 = 9;
    const fd = std.math.cast(linux.fd_t, rc) orelse fatal(what, ebadf);
    var st: linux.Statx = undefined;
    check(what, linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st));
    // Not the namespace the helper made: it ended, and its pid is another process's now.
    const esrch: u32 = 3;
    if (st.ino != ino) fatal(what, esrch);
    return fd;
}

/// What a step ended with: its exit code (128 + n for signal n, as a shell reports it), and the
/// helper's own failure, when the sandbox could not be made. `killed`: it was stopped
/// (`Running.warn`, `Running.kill`), so its end is not the step's own. Never code 0 then: a script
/// can go on past a program a warning killed and exit 0 with its work half done, and a caller that
/// keeps what an exec made on its code (a Dockerfile's `RUN`, a seed) must not keep that.
pub const Ended = struct {
    code: i32,
    failure: []const u8,
    killed: bool = false,
    /// The helper's phases (`phases.Helper`, a line on its stderr, not part of `failure`), and
    /// when it was started and waited for, on the same clock.
    helper: phases.Helper = .{},
    spawned: u64 = 0,
    ended: u64 = 0,
    /// The step left processes running, and its helper keeps them (`Spec.keep`): the caller's to
    /// stop.
    kept: ?Kept = null,
};

/// A step that ended with processes of its own still running (`Spec.keep`): its helper, which
/// goes on discarding what they print, and holds their sandbox until `stop`.
pub const Kept = struct {
    child: std.process.Child,
    lifeline: std.Io.File,
    /// The sandbox's PID 1 (`reapAll`), by the runner's own PID namespace; 0 for a step that ran in
    /// an earlier one's sandbox, whose helper only holds its output.
    pid: linux.pid_t,

    /// Every process of the sandbox killed, and the helper waited for.
    pub fn stop(k: *Kept, io: std.Io) void {
        k.lifeline.close(io);
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        _ = k.child.wait(io) catch |e| std.log.debug("native: a kept step's helper: {t}", .{e});
    }
};

/// The helper's line for `Ended.kept` on its stderr, after its phases': PID 1 and the step's code.
const kept_prefix = "zr-kept ";

fn takeKept(text: []const u8) ?struct { pid: linux.pid_t, code: i32 } {
    if (!std.mem.startsWith(u8, text, kept_prefix)) return null;
    var it = std.mem.tokenizeAny(u8, text[kept_prefix.len..], " \n");
    const pid = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
    const code = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
    return .{ .pid = pid, .code = code };
}

/// Starts the helper and streams the step's output to `out` (`Output.chunk`) as it arrives;
/// returns once the step and every process it started have ended, or, with `Spec.keep`, once the
/// step has and what it left running is the caller's (`Ended.kept`). `Running` lets another task
/// stop it (`Running.kill`).
pub fn run(
    arena: Allocator,
    io: std.Io,
    argv_prefix: []const []const u8,
    spec: Spec,
    running: *Running,
    out: Output,
) !Ended {
    const argv = try std.mem.concat(arena, []const u8, &.{ argv_prefix, &.{command} });
    // Nothing of the runner's environment (its tokens among it): the step's is in the spec.
    var empty: std.process.Environ.Map = .init(arena);
    var inherit: std.ArrayList(std.Io.File) = .empty;
    if (spec.enter) |e| for ([_]linux.fd_t{ e.user, e.mnt, e.uts, e.ipc, e.pid, e.net, e.root }) |fd|
        try inherit.append(arena, .{ .handle = fd, .flags = .{ .nonblocking = false } });
    // The spec holds the step's secrets: through a pipe, never on disk or on a command line. One
    // line (JSON's strings escape their newlines); the pipe then stays open as the lifeline.
    var json: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(spec, .{}, &json.writer);
    try json.writer.writeByte('\n');
    const spawned = phases.now();
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .environ_map = &empty,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .inherit_files = inherit.items,
    });
    // An API container's helper, held by a pidfd before anything can reap it: an exec finds its
    // PID 1 through it (`helperOf`), never a process that took its pid after.
    const pidfd: linux.fd_t = if (spec.docker != null) blk: {
        const rc = linux.pidfd_open(child.id.?, 0);
        break :blk if (linux.errno(rc) == .SUCCESS) std.math.cast(linux.fd_t, rc) orelse -1 else -1;
    } else -1;
    running.spawned(io, child.id.?, pidfd);
    defer running.end(io);
    if (out.upFn) |up| if (!up(out.ptr)) {
        // It has no spec, so it has run nothing.
        std.crypto.secureZero(u8, json.written());
        child.kill(io);
        return .{ .code = 0, .failure = "", .killed = true, .ended = phases.now(), .spawned = spawned };
    };
    {
        // A task's cancel waits for `finish`'s read: taken here, it would end nothing.
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        child.stdin.?.writeStreamingAll(io, json.written()) catch {};
    }
    // Sent: no copy of a secret is left in the runner's memory for longer than it must be.
    std.crypto.secureZero(u8, json.written());
    running.begin(io, child.stdin.?);
    child.stdin = null;
    var ended = try finish(arena, io, &child, running, out);
    ended.spawned = spawned;
    if (ended.killed and ended.code == 0 and spec.docker == null) ended.code = stopped_code;
    return ended;
}

/// The helper's output to its end, then how it ended.
fn finish(
    arena: Allocator,
    io: std.Io,
    child: *std.process.Child,
    running: *Running,
    out: Output,
) !Ended {
    var buf: [64 * 1024]u8 = undefined;
    var canceled = false;
    while (true) {
        const n = child.stdout.?.readStreaming(io, &.{&buf}) catch |e| {
            if (e != error.Canceled) break;
            // The task's own cancel, not the job's (`job_steps.Cancel`): it stops the step, whose
            // output and end are still to come. It is delivered once, so `run`'s caller sees it
            // only if it is delivered again, which waits until the helper is gone.
            canceled = true;
            _ = running.kill(io);
            continue;
        };
        if (n == 0) break;
        // The sink's writes may wait, and do not report a cancel: the next read gets it.
        const sink_protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(sink_protection);
        out.chunk(buf[0..n]);
    }
    const protection = io.swapCancelProtection(.blocked);
    defer {
        _ = io.swapCancelProtection(protection);
        if (canceled) io.recancel();
    }
    var failure: std.ArrayList(u8) = .empty;
    while (failure.items.len < max_failure_bytes) {
        const n = child.stderr.?.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        try failure.appendSlice(arena, buf[0..n]);
    }
    const said = phases.Helper.take(failure.items);
    // What a stop reached first is ended by it: waited for, as any stopped step.
    if (takeKept(said.rest)) |k| if (running.release(io)) |lifeline| {
        child.stdout.?.close(io);
        child.stdout = null;
        child.stderr.?.close(io);
        child.stderr = null;
        return .{
            .code = k.code,
            .failure = "",
            .helper = said.helper,
            .ended = phases.now(),
            .kept = .{ .child = child.*, .lifeline = lifeline, .pid = k.pid },
        };
    };
    const term = try child.wait(io);
    const waited = phases.now();
    const code: i32 = switch (term) {
        .exited => |c| c,
        .signal => |s| 128 + @as(i32, @intCast(@backingInt(s))),
        else => 128,
    };
    const killed = running.wasKilled(io);
    return .{
        .code = code,
        .failure = if (takeKept(said.rest) != null) "" else std.mem.trimEnd(u8, said.rest, "\n"),
        .killed = killed,
        .helper = said.helper,
        .ended = waited,
    };
}

const max_failure_bytes = 16 * 1024;

/// The code of a step stopped that exited 0 (`Ended`): what the kill gives, 128 + SIGKILL. A
/// container of the job's API that ends well when it is asked to has ended with 0, as on Docker.
const stopped_code = 137;

/// Where `run` hands the step's output, in pieces as read (not lines).
pub const Output = struct {
    ptr: *anyopaque,
    chunkFn: *const fn (ptr: *anyopaque, bytes: []const u8) void,
    /// Called once the helper is there (`Running.helperOf` finds it) and before it is told what
    /// to run. False to run nothing: the helper is killed, and `run` says so (`Ended.killed`).
    upFn: ?*const fn (ptr: *anyopaque) bool = null,
    /// Set once any output has come, for a watch on another task (`Backend.execLimited`'s quiet
    /// limit): kept here, not in a wrapping `Output`, which would cast its `ptr` back.
    heard: ?*std.atomic.Value(bool) = null,

    fn chunk(o: Output, bytes: []const u8) void {
        if (o.heard) |h| if (bytes.len > 0) h.store(true, .release);
        o.chunkFn(o.ptr, bytes);
    }
};

/// The helper running now, if any, for `warn` and `kill` from another task (a timeout or a cancel,
/// through `job_steps.Watch`): its lifeline, the write end of its stdin.
pub const Running = struct {
    mu: std.Io.Mutex = .init,
    lifeline: ?std.Io.File = null,
    killed: bool = false,
    /// `stop` was called: a helper not started yet is stopped as soon as it is (a service).
    stopped: bool = false,
    /// A helper was started with this, and was given its lifeline (`begin`): from then on `warn`
    /// reaches it.
    begun: bool = false,
    /// The helper's pid, and an API container's pidfd of it (`run`), until it has ended (`end`).
    pid: linux.pid_t = 0,
    pidfd: linux.fd_t = -1,
    /// It is there, and has no lifeline yet (`spawned` to `begin`).
    starting: bool = false,

    fn spawned(r: *Running, io: std.Io, pid: linux.pid_t, pidfd: linux.fd_t) void {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        r.pid = pid;
        r.pidfd = pidfd;
        r.starting = true;
    }

    fn begin(r: *Running, io: std.Io, lifeline: std.Io.File) void {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        r.begun = true;
        r.starting = false;
        if (r.stopped) {
            lifeline.close(io);
            r.killed = true;
            return;
        }
        r.lifeline = lifeline;
        r.killed = false;
    }

    /// The running helper's pid and a pidfd of it, the caller's to close (`docker exec`,
    /// `container_exec.zig`); null when none runs, or it has no pidfd.
    pub fn helperOf(r: *Running, io: std.Io) ?struct { pid: linux.pid_t, pidfd: linux.fd_t } {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        if ((r.lifeline == null and !r.starting) or r.pidfd < 0) return null;
        const rc = linux.fcntl(r.pidfd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .pid = r.pid, .pidfd = std.math.cast(linux.fd_t, rc) orelse return null };
    }

    /// Whether `stop` was called.
    pub fn wasStopped(r: *Running, io: std.Io) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        return r.stopped;
    }

    /// Whether a helper has been started with this (`begun`).
    pub fn hasBegun(r: *Running, io: std.Io) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        return r.begun;
    }

    /// Whether a helper is running now (it has its lifeline, and has not ended).
    pub fn isRunning(r: *Running, io: std.Io) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        return r.lifeline != null;
    }

    fn wasKilled(r: *Running, io: std.Io) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        return r.killed;
    }

    /// The lifeline of a step that ended and is kept (`Kept`), the caller's now; null when it was
    /// stopped or warned before.
    fn release(r: *Running, io: std.Io) ?std.Io.File {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        if (r.killed) return null;
        defer r.lifeline = null;
        return r.lifeline;
    }

    fn end(r: *Running, io: std.Io) void {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        if (r.lifeline) |f| f.close(io);
        r.lifeline = null;
        r.starting = false;
        if (r.pidfd >= 0) _ = linux.close(r.pidfd);
        r.pidfd = -1;
    }

    /// Sends `sig` to the step's processes, through its lifeline (`Warning`). The step goes on,
    /// but its end is taken for a stop, as after `kill`: what it does now is not its own. False
    /// when none was running.
    pub fn warn(r: *Running, io: std.Io, sig: linux.SIG) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        const f = r.lifeline orelse return false;
        r.killed = true;
        // Fails when the helper has gone, and the step with it.
        const stage = [1]u8{@intCast(@backingInt(sig))};
        f.writeStreamingAll(io, &stage) catch return false;
        return true;
    }

    /// Stops the running step: its lifeline closes, and the helper kills the step's PID 1, and
    /// with it every process in its PID namespace. False when none was running.
    pub fn kill(r: *Running, io: std.Io) bool {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        const f = r.lifeline orelse return false;
        f.close(io);
        r.lifeline = null;
        r.killed = true;
        return true;
    }

    /// Stops a service for good: as `kill`, and a helper still starting is stopped once it has
    /// its lifeline (`begin`). Steps use `kill`, which leaves the next step alone.
    pub fn stop(r: *Running, io: std.Io) void {
        r.mu.lockUncancelable(io);
        defer r.mu.unlock(io);
        r.stopped = true;
        const f = r.lifeline orelse return;
        f.close(io);
        r.lifeline = null;
        r.killed = true;
    }
};

// --- paths inside the overlay ---

/// `struct mount_attr`, for `mount_setattr(2)`.
const MountAttr = extern struct {
    set: u64,
    clr: u64 = 0,
    propagation: u64 = 0,
    userns_fd: u64 = 0,
};

/// `openat2(2)`'s `resolve`: every symlink and `..` is taken inside `dirfd`, as if it were `/`
/// (`IN_ROOT`), and `/proc`'s magic links are refused.
const resolve_in_root = 0x10;
const resolve_no_magiclinks = 0x02;
/// And no symlink at all: the runner reading a file a step left (`readIn`).
pub const resolve_no_symlinks = 0x04;
/// And no mount crossed: a path below another mount (a bind made before it) is refused, EXDEV.
const resolve_no_xdev = 0x01;

const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };

/// Tries of an `openat2` the kernel gave up on. A `..` on the way fails with EAGAIN when any rename
/// or mount on the machine races it, as it cannot tell the race from an escape, and it says to
/// try again: another job publishing a layer is enough. The first `open_spins` retries only give
/// up the CPU (the racer is usually done by then); after that each waits `open_wait_ns`, so a
/// loaded host, where the racer may not get a CPU for a few slices, still ends the race before the
/// tries run out. A storm that outlasts all of it ends in an error after about
/// `(open_tries - open_spins) * open_wait_ns` (about 0.25 s) plus the yields.
const open_tries = 256;
const open_spins = 16;
const open_wait_ns = 1 * std.time.ns_per_ms;

/// Opens `path` under `root`, resolved inside it (see the file's comment), never waiting for the
/// other end of a pipe that a step put there. A file descriptor, or the errno.
pub fn openIn(
    root: linux.fd_t,
    path: [*:0]const u8,
    flags: linux.O,
    mode: u32,
    resolve: u64,
) union(enum) { fd: linux.fd_t, err: linux.E } {
    var o = flags;
    o.CLOEXEC = true;
    if (!o.PATH) o.NONBLOCK = true;
    var how: OpenHow = .{
        .flags = @as(u32, @bitCast(o)),
        .mode = mode,
        .resolve = resolve | resolve_in_root | resolve_no_magiclinks,
    };
    for (0..open_tries) |try_no| {
        const rc = linux.syscall4(
            .openat2,
            fdArg(root),
            @intFromPtr(path),
            @intFromPtr(&how),
            @sizeOf(OpenHow),
        );
        const e = linux.errno(rc);
        if (e == .AGAIN) {
            if (try_no < open_spins) {
                if (std.Thread.yield()) {} else |_| std.atomic.spinLoopHint();
            } else {
                _ = linux.nanosleep(&.{ .sec = 0, .nsec = open_wait_ns }, null);
            }
            continue;
        }
        return if (e == .SUCCESS) .{ .fd = @intCast(rc) } else .{ .err = e };
    }
    return .{ .err = .AGAIN };
}

/// What `readIn` finds.
const LayerFile = union(enum) { text: []const u8, missing, whiteout };

/// The contents of `path` in a layer, read by the runner: resolved inside the layer and through no
/// symlink. `missing` when it is not a regular file there; `whiteout` when the layer deletes it (an
/// overlay whiteout, a character device), so lower layers must not be looked in.
pub fn readIn(
    arena: Allocator,
    layer: []const u8,
    path: []const u8,
    limit: usize,
) !LayerFile {
    return readResolved(arena, layer, path, limit, resolve_no_symlinks);
}

/// `readIn` for a tree no job wrote, an image's own, whose links are the image's: they are
/// followed, staying inside it.
pub fn readFollowingIn(
    arena: Allocator,
    layer: []const u8,
    path: []const u8,
    limit: usize,
) !LayerFile {
    return readResolved(arena, layer, path, limit, 0);
}

fn readResolved(
    arena: Allocator,
    layer: []const u8,
    path: []const u8,
    limit: usize,
    resolve: u64,
) !LayerFile {
    const dir = linux.open(try arena.dupeSentinel(u8, layer, 0), .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(dir) != .SUCCESS) return .missing;
    defer _ = linux.close(@intCast(dir));
    const rel = try arena.dupeSentinel(u8, std.mem.trimStart(u8, path, "/"), 0);
    const fd = switch (openIn(@intCast(dir), rel, .{
        .ACCMODE = .RDONLY,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0, resolve)) {
        .fd => |f| f,
        .err => return .missing,
    };
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS)
        return .missing;
    const kind = st.mode & linux.S.IFMT;
    if (kind == linux.S.IFCHR) return .whiteout;
    if (kind != linux.S.IFREG) return .missing;
    var out: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    while (out.items.len <= limit) {
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return .missing;
        if (n == 0) break;
        try out.appendSlice(arena, buf[0..n]);
    }
    if (out.items.len > limit) return .missing;
    return .{ .text = out.items };
}

/// Removes `path` from a layer, resolved inside it: the runner taking out a file the helper
/// should have (a script holding a secret, when the helper was stopped before it could).
pub fn unlinkIn(arena: Allocator, layer: []const u8, path: []const u8) void {
    const dir = linux.open(arena.dupeSentinel(u8, layer, 0) catch return, .{
        .ACCMODE = .RDONLY,
        .DIRECTORY = true,
        .CLOEXEC = true,
    }, 0);
    if (linux.errno(dir) != .SUCCESS) return;
    defer _ = linux.close(@intCast(dir));
    unlinkAt(arena, @intCast(dir), path);
}

fn unlinkAt(arena: Allocator, root: linux.fd_t, path: []const u8) void {
    const rel = std.mem.trimStart(u8, path, "/");
    const slash = std.mem.lastIndexOfScalar(u8, rel, '/');
    const parent = dirIn(arena, root, if (slash) |s| rel[0..s] else "") orelse return;
    defer _ = linux.close(parent);
    const base = if (slash) |s| rel[s + 1 ..] else rel;
    _ = linux.unlinkat(parent, arena.dupeSentinel(u8, base, 0) catch return, 0);
}

/// A directory under `root`, resolved inside it, for the `*at` calls; null when it is not there.
fn dirIn(arena: Allocator, root: linux.fd_t, path: []const u8) ?linux.fd_t {
    return dirResolved(arena, root, path, 0);
}

fn dirResolved(arena: Allocator, root: linux.fd_t, path: []const u8, resolve: u64) ?linux.fd_t {
    const rel = std.mem.trim(u8, path, "/");
    const p = arena.dupeSentinel(u8, if (rel.len == 0) "." else rel, 0) catch return null;
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true };
    return switch (openIn(root, p, flags, 0, resolve)) {
        .fd => |f| f,
        .err => null,
    };
}

// --- the helper ---

/// The helper's entry: reads the spec from stdin, runs the step, and exits with its code. Uses
/// only raw system calls once it has the spec, so nothing starts a thread before `unshare`.
pub fn main(arena: Allocator) u8 {
    var early: std.ArrayList(u8) = .empty;
    const spec = readJsonLine(Spec, arena, &early) catch |e|
        fatal("cannot read the step's spec", @intFromError(e));
    var marks: phases.Helper = .{ .start = phases.now() };
    const code = runStep(arena, spec, &marks, early.items);
    // Its phases, for the runner (`phases.Helper.take`): once the step has ended, so never
    // mixed with a failure, which ends the helper before this (`fatal`).
    marks.end = phases.now();
    var buf: [256]u8 = undefined;
    const line = marks.line(&buf);
    _ = linux.write(2, line.ptr, line.len);
    return code;
}

/// A helper's spec: one line of JSON on stdin (`main`; `forward.zig`'s too). Read as it comes,
/// not a byte at a time (a step's spec, its env and files, is tens of KB: as many reads, the
/// larger part of a helper's start). What came after the line on the same read goes to `rest`:
/// the runner may warn a step that is still starting (`Running.warn`).
pub fn readJsonLine(comptime T: type, arena: Allocator, rest: *std.ArrayList(u8)) !T {
    var data: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    const line = while (true) {
        const rc = linux.read(0, &buf, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.ReadFailed,
        }
        if (rc == 0) break data.items;
        const got = buf[0..rc];
        if (std.mem.indexOfScalar(u8, got, '\n')) |end| {
            try data.appendSlice(arena, got[0..end]);
            try rest.appendSlice(arena, got[end + 1 ..]);
            break data.items;
        }
        try data.appendSlice(arena, got);
    };
    return std.json.parseFromSliceLeaky(T, arena, line, .{ .allocate = .alloc_always });
}

fn runStep(arena: Allocator, spec: Spec, marks: *phases.Helper, early: []const u8) u8 {
    // First, so every process the step makes, and this helper, is held to the job's limits.
    if (spec.cgroup) |dir| joinCgroup(arena, dir);
    // Before anything is forked, so the step's processes and its children inherit it.
    // One whose sandbox may be kept, or is, gives it to the step's processes alone (`OomScore`).
    const score: ?OomScore = if (spec.container == null and (spec.keep or spec.enter != null)) .open() else null;
    if (score == null) setOomScoreAdj(spec.env);
    // Files a step creates get the modes they get under runc.
    _ = linux.syscall1(.umask, 0o022);
    check("chdir to the job directory", linux.chdir(z(arena, spec.root)));
    // A service's state goes to a file of the job's (`health.Ready.status`), opened while the
    // helper is still the host's user that may.
    const status: linux.fd_t = if (spec.service) |s| health.openStatus(arena, s.status) else -1;
    const stderr: linux.fd_t = if (spec.docker) |d| openStderr(arena, d.stderr) else -1;
    if (spec.enter) |e| if (spec.container == null) return enterStep(arena, spec, e, score.?, marks, early);
    const trees = openTrees(arena, spec);

    // 1. The user namespace, and the overlay mounted in a mount namespace the helper owns. The
    // mount points' layer, when there is one, lowest of all, as the image's own.
    const mp: []const []const u8 = if (spec.mount_points) |m| &.{m} else &.{};
    var lowers: []const []const u8 =
        std.mem.concat(arena, []const u8, &.{ spec.lowers, mp }) catch oom();
    const image_layers = spec.image_layers + @intFromBool(spec.mount_points != null);
    const c_lowers: []const []const u8 = if (spec.container) |c|
        std.mem.concat(arena, []const u8, &.{ c.lowers, mp }) catch oom()
    else
        &.{};
    switch (spec.userns) {
        .mapped => {
            // As the host's root: into the job's network, then a namespace of the job's ids, the
            // rootfs seen through it (an idmapped mount, so its root's files are the job's
            // root's), the overlay mounted, and only then into the namespace.
            if (spec.netns) |p| joinNetns(arena, p);
            serviceNetwork(arena, spec);
            const userns = if (spec.enter != null and spec.container.?.owner != null)
                swappedUserns(spec, spec.container.?.owner.?)
            else
                jobUserns(spec);
            // The cache volumes' on-disk ids, seen as the job's.
            var volumes = false;
            for (spec.binds) |bd| volumes = volumes or bd.volume or bd.host_path;
            const volume_ns: ?linux.fd_t = if (volumes)
                mappedUserns(spec.volume_id_base, spec.id_base, spec.id_count)
            else
                null;
            check("unshare(mount)", linux.unshare(linux.CLONE.NEWNS));
            makePrivate();
            marks.namespaces = phases.now();
            if (spec.devices.nodes.len > 0) stageNodes(arena, spec.devices.nodes);
            // A container for another user than the job's: the job's overlay, and so the shares,
            // are seen through the ids that swap the two (`jobView`), in this mount namespace.
            const view: ?JobView = if (spec.enter != null) null else if (spec.container) |c|
                (if (c.owner) |o| jobView(arena, spec, o) else null)
            else
                null;
            const slot_dir: ?[]const u8 = if (view != null) job_view_dir else null;
            if (spec.enter == null) lowers = idmapLowers(arena, lowers, image_layers, spec.canonical, if (view) |v| v.canonical else userns, slot_dir);
            marks.idmap = phases.now();
            var job_spec = spec;
            if (view != null) {
                job_spec.upper = std.fmt.allocPrint(arena, job_view_dir ++ "/{s}", .{spec.upper}) catch oom();
                job_spec.work = job_view_dir ++ "/" ++ job_view_work;
            } else if (spec.upper_canonical) {
                canonicalUpper(arena, spec, &job_spec);
            }
            if (spec.enter) |e| bindKept(arena, spec, e) else mountOverlay(arena, job_spec, lowers, false);
            if (view) |v| {
                _ = linux.close(v.canonical);
                _ = linux.close(v.slot);
            }
            if (spec.container) |c| {
                const mapped = arena.alloc([]const u8, c_lowers.len) catch oom();
                for (c_lowers, mapped, 0..) |l, *m, i| {
                    const at = std.fmt.allocPrintSentinel(arena, "I{d}", .{i}, 0) catch oom();
                    m.* = idmapped(arena, l, userns, at);
                }
                mountContainer(arena, c, mapped, false);
            }
            marks.overlay = phases.now();
            // The binds, as the host's root: in the job's namespace the helper is nobody on the
            // host and may not search the directories on the way to a host path. They go on
            // with the overlay into the step's namespace (its bind onto itself is recursive).
            bindAll(arena, spec, volume_ns, trees);
            if (volume_ns) |fd| _ = linux.close(fd);
            check("enter the job's user namespace", linux.setns(userns, linux.CLONE.NEWUSER));
            _ = linux.close(userns);
            // Joining a user namespace changes no ids: the helper is still the host's root,
            // which the job's namespace does not map, so what it made would belong to no one
            // there (EOVERFLOW). It becomes the namespace's root, as runc does after joining.
            check("setgroups", linux.setgroups(0, no_groups));
            check("setgid", linux.setgid(0));
            check("setuid", linux.setuid(0));
            marks.binds = phases.now();
        },
        .self, .inherited => {
            if (spec.join) |j| {
                enterJob(arena, j);
                serviceNetwork(arena, spec);
                if (j.own_userns) enterUserns() else check("unshare(mount)", linux.unshare(linux.CLONE.NEWNS));
            } else if (spec.userns == .self) enterUserns();
            makePrivate();
            marks.namespaces = phases.now();
            marks.idmap = marks.namespaces;
            mountOverlay(arena, spec, lowers, true);
            if (spec.container) |c| mountContainer(arena, c, c_lowers, true);
            marks.overlay = phases.now();
        },
    }

    // A TTY container's pty reader, forked before the step's PID namespace is made: outside it,
    // it outlives the container's processes and takes the last of their output (`copyPty`). Not a
    // thread: the kernel makes none in a process past `unshare(CLONE_NEWPID)`, and a thread
    // before the user namespace's join would keep the helper from joining it.
    var pty: PtyInit = .{};
    var pty_reader: ?linux.pid_t = null;
    if (spec.docker) |d| if (d.tty) {
        var pair: [2]linux.fd_t = undefined;
        check("make the pty's socket pair", linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &pair));
        const rc = linux.fork();
        check("fork the pty's reader", rc);
        if (rc == 0) {
            // Only the socket and the helper's stdout: not PID 1's end, nor the FIFO or the
            // service's state file the helper holds.
            _ = linux.close(pair[1]);
            if (stderr >= 0) _ = linux.close(stderr);
            if (status >= 0) _ = linux.close(status);
            copyPty(pair[0]);
        }
        _ = linux.close(pair[0]);
        pty_reader = std.math.cast(linux.pid_t, rc) orelse fatal("fork the pty's reader", @as(u32, 10));
        pty = .{ .sock = pair[1], .rows = d.rows, .cols = d.cols };
    };

    // 2. The step's own namespaces, owned by the user namespace; its first process is PID 1.
    check("unshare(mount, pid, uts, ipc)", linux.unshare(linux.CLONE.NEWNS | linux.CLONE.NEWPID |
        linux.CLONE.NEWUTS | linux.CLONE.NEWIPC));
    if (spec.container == null and spec.container_opts.hostname.len > 0) {
        const name = spec.container_opts.hostname;
        check("set the hostname", linux.syscall2(.sethostname, @intFromPtr(name.ptr), name.len));
    }
    makePrivate();
    const merged = z(arena, topOf(spec));
    // The overlay bound onto itself, a mount of this namespace's own: on a root runner it was
    // mounted in the host's root's namespace, so here it is locked, and `pivot_root` refuses a
    // locked mount as the new root (runc binds its rootfs so for the same reason).
    check("bind the overlay onto itself", linux.mount(
        merged,
        merged,
        null,
        linux.MS.BIND | linux.MS.REC,
        0,
    ));
    const dir_flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const root_rc = linux.open(merged, dir_flags, 0);
    check("open the overlay", root_rc);
    const root: linux.fd_t = @intCast(root_rc);
    // As the namespace's root, so what is made here is the job's root's.
    if (spec.userns != .mapped) {
        bindAll(arena, spec, null, trees);
        marks.binds = phases.now();
    }
    if (spec.container == null) for (spec.container_opts.tmpfs) |t| mountTmpfs(arena, root, t);
    var secrets = false;
    for (spec.files) |f| secrets = secrets or !f.keep;
    // This process's own fds in /proc while /proc is still the host's: the step's `pivot_root`
    // moves the helper's root with its PID 1's, and after it the helper's `/proc` is the step's,
    // a procfs of the step's PID namespace, where the helper is no process and `/proc/self` is
    // not there. A secret file's bind is unmounted through them (`unbindIn`).
    const own_fds: linux.fd_t = if (secrets) blk: {
        const dir: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
        const rc = linux.open("/proc/self/fd", dir, 0);
        check("open the helper's /proc/self/fd", rc);
        const ebadf: u32 = 9;
        break :blk std.math.cast(linux.fd_t, rc) orelse fatal("open the helper's /proc/self/fd", ebadf);
    } else -1;
    if (secrets) check("mount the tmpfs for secret files", linux.mount(
        "tmpfs",
        secrets_dir,
        "tmpfs",
        linux.MS.NOSUID | linux.MS.NODEV,
        @intFromPtr("mode=0700,size=16m"),
    ));
    // A container's files go into the job's overlay, under the directories it shares.
    const files_root = if (spec.container) |c| shareJobDirs(arena, spec, c, root) else root;
    const owner: ?Spec.Container.Owner = if (spec.container) |c| c.owner else null;
    // What a build's secrets made in the container's root, removed after the step. (A build's
    // secret is a file the step does not keep, so `own_fds` above is open for its bind.)
    var stubs: std.ArrayList([]const u8) = .empty;
    for (spec.files, 0..) |f, i| {
        if (f.build_secret)
            bindBuildSecretIn(arena, root, f, i, spec.userns == .mapped, &stubs)
        else if (f.keep)
            writeFileIn(arena, files_root, f, if (f.own) owner else null)
        else
            bindSecretIn(arena, files_root, f, i);
    }
    const give = if (spec.enter) |e| e.give != null else false;
    if (files_root != root and !give) _ = linux.close(files_root);
    // The clock files are stamped by, which may be a tick behind the exact one.
    var began: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME_COARSE, &began);

    // 3. PID 1, told by `alive` whether the helper is still there once it has re-armed its
    // parent-death signal; then until the step ends or the lifeline closes.
    const argv = zList(arena, spec.argv);
    const env = withHome(arena, root, spec);
    const envp = zList(arena, env);
    const workdir = z(arena, spec.workdir);
    var alive: [2]linux.fd_t = undefined;
    check("make a pipe", linux.pipe2(&alive, .{ .CLOEXEC = true }));
    // A step whose processes may be kept: PID 1 is the helper's own (`reapAll`), which says here how
    // the step's program ended and hears whether it is to stay, and the output comes through the helper, which can then end it
    // for the runner while a process still holds it.
    var output: [2]linux.fd_t = .{ -1, -1 };
    var report: [2]linux.fd_t = .{ -1, -1 };
    if (spec.keep) {
        check("make the output's pipe", linux.pipe2(&output, .{ .CLOEXEC = true }));
        check("make a socket", linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &report));
    }
    marks.root = phases.now();
    if (score) |o| o.raise(spec.env);
    const pid = checked("fork", linux.fork());
    if (pid != 0) if (score) |o| o.restore();
    if (pid == 0) {
        _ = linux.close(alive[1]);
        if (spec.keep) {
            check("take the output's pipe", linux.dup2(output[1], 1));
            for ([_]linux.fd_t{ output[0], output[1], report[0] }) |fd| _ = linux.close(fd);
        }
        // no_new_privs on a rootless runner always. On a root runner a setuid program can reach
        // only the job's own root, bounded still by the capabilities and seccomp below: a
        // service or API container goes without the flag unless it asked for it, as in Docker,
        // and a step has it when it starts as that root (`Spec.no_new_privs`).
        const nnp = spec.userns != .mapped or (spec.no_new_privs orelse (spec.uid == 0));
        const program: Program = if (spec.exec.len > 0)
            .{ .path = spec.exec }
        else
            .{ .search = .{ .name = spec.argv[0], .env = env } };
        const in_image = spec.container != null or spec.docker != null;
        stepInit(arena, root, shmSize(spec), spec.devices.nodes, workdir, spec.uid, spec.gid, spec.groups, nnp, alive[0], in_image, stderr, pty, program, argv, envp, report[1]);
    }
    _ = linux.close(alive[0]);
    // The child has its own: the FIFO's end is the container's processes' alone, and so is the
    // pty's socket, so the reader hears its end if PID 1 fails before it hands the pty over.
    if (stderr >= 0) _ = linux.close(stderr);
    if (pty.sock >= 0) _ = linux.close(pty.sock);
    var kept = false;
    const st = if (spec.service) |s|
        health.supervise(arena, spec, s, pid, root, status, env)
    else if (spec.keep) blk: {
        _ = linux.close(output[1]);
        _ = linux.close(report[1]);
        var step: KeptStep = .{
            .pid = pid,
            .output = output[0],
            .report = report[0],
            .warning = .init(null),
        };
        const st = step.supervise(early);
        kept = step.kept;
        break :blk st;
    } else superviseStep(pid, spec.container != null or spec.docker != null, early);
    // The container's processes are gone with its PID 1, and with them every end of the pty's
    // slave: the reader takes what is left in the pty and ends.
    if (pty_reader) |r| waitReader(r);
    for (spec.files) |f| if (!f.keep) {
        // Its bind first: a mount point cannot be removed in the namespace it is mounted in. A
        // build's secret's target is removed with its stubs below, and only if made for it.
        unbindIn(arena, root, own_fds, f.path);
        if (f.build_secret) continue;
        unlinkAt(arena, root, f.path);
    };
    if (give) for (spec.container.?.shares) |sh|
        giveChanged(arena, files_root, sh.from, began, spec.enter.?.give.?.uid, spec.enter.?.give.?.gid);
    // Deepest first: a build secret's file, then the directories made for it, each if still empty.
    var k = stubs.items.len;
    while (k > 0) {
        k -= 1;
        removeIn(arena, root, stubs.items[k]);
    }
    if (kept) holdKept(marks, pid, codeOf(st), output[0]);
    return codeOf(st);
}

/// A wait status as a shell reports it: the exit code, or 128 and the signal.
fn codeOf(st: u32) u8 {
    if (linux.W.IFEXITED(st)) return linux.W.EXITSTATUS(st);
    if (linux.W.IFSIGNALED(st)) return @truncate(128 + @backingInt(linux.W.TERMSIG(st)));
    return 128;
}

// --- a step's processes that outlive it ---
//
// On GitHub what a step leaves running (`npm start &`, a database an action started) runs until the
// job ends, and later steps use it. Here a step is a sandbox, so what it leaves keeps its sandbox:
// its PID 1 is `reapAll`, not the step's shell; its helper tells the runner the step's end, and
// stays (`holdKept`); and every later step of the job runs inside that sandbox (`enterStep`), with
// the same processes, files, /tmp, sockets and shared memory, in a cgroup of its own, so a stop
// of the step is not a stop of what was there before it. The runner stops the helper when the job
// ends (`Kept.stop`).

/// How long a step that left something running is waited for once its program has ended: until
/// what is left ends too, or prints nothing for `quiet_ms`; never past `drain_ms`, which is what
/// GitHub's runner gives the output of such a step (`ProcessInvoker.cs`).
const quiet_ms = 1000;
const drain_ms = 5000;

/// A step under `Spec.keep`, watched by its helper: in the sandbox it made (`report`) or one it
/// entered (`cgroup`).
const KeptStep = struct {
    /// PID 1, or the step's own process in a sandbox it entered.
    pid: linux.pid_t,
    /// What the step prints, passed on to the runner. -1 once every process has let go of it.
    output: linux.fd_t,
    /// Where PID 1 says how the step's program ended (`reapAll`); -1 once it has.
    report: linux.fd_t = -1,
    /// `report` then, where PID 1 is told to stay (`stay`).
    pid1: linux.fd_t = -1,
    cgroup: ?StepCgroup = null,
    warning: Warning,
    warned: bool = false,
    /// Whether what is left is kept: else it is killed once the step's program has ended.
    keep: bool = true,
    /// Set by `supervise`: processes are left, and are kept.
    kept: bool = false,

    /// Until the step has ended: its program's wait status. As `superviseStep`, but for what may
    /// still run after.
    fn supervise(s: *KeptStep, early: []const u8) u32 {
        const pidfd = checked("watch the step", linux.pidfd_open(s.pid, 0));
        defer _ = linux.close(pidfd);
        var status: ?u32 = null;
        var ended_at: u64 = 0;
        var heard_at: u64 = 0;
        var stopped = false;
        for (early) |byte| stopped = stopped or !s.warn(byte);
        while (!stopped) {
            s.warning.tend();
            var wait_ms: i32 = if (s.warning.busy()) 20 else -1;
            if (status != null) {
                // A step that was warned and has ended takes what it left with it.
                if (s.warned or !s.keep) break;
                const now = nowMs();
                const until = @min(ended_at + drain_ms, @max(ended_at, heard_at) + quiet_ms);
                if (now >= until) {
                    s.kept = s.stay();
                    if (!s.kept) {
                        _ = waitFor(s.pid);
                        s.finishOutput();
                    }
                    return status.?;
                }
                wait_ms = std.math.lossyCast(i32, until - now);
            }
            // In a sandbox it entered, the step is over once its program has ended and nothing
            // holds its output: what else it left is the sandbox's.
            if (s.cgroup != null and status != null and s.output < 0) return status.?;
            var fds = [_]linux.pollfd{
                .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = if (s.cgroup != null and status != null) -1 else pidfd, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = s.report, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = s.output, .events = linux.POLL.IN, .revents = 0 },
            };
            const n = linux.poll(&fds, fds.len, wait_ms);
            if (linux.errno(n) == .INTR) continue;
            check("wait for the step or its stop", n);
            if (fds[0].revents != 0) {
                var byte: [1]u8 = undefined;
                const got = linux.read(0, &byte, 1);
                if (linux.errno(got) == .INTR) continue;
                stopped = got != 1 or !s.warn(byte[0]);
                continue;
            }
            if (fds[3].revents != 0) {
                heard_at = nowMs();
                if (!passOn(s.output, 1)) s.closeOutput();
            }
            if (fds[2].revents != 0) {
                var st: u32 = 0;
                const got = linux.read(s.report, std.mem.asBytes(&st), @sizeOf(u32));
                if (linux.errno(got) == .INTR) continue;
                s.pid1 = s.report;
                s.report = -1;
                if (got == @sizeOf(u32)) {
                    status = st;
                    ended_at = nowMs();
                }
                continue;
            }
            if (fds[1].revents != 0) {
                // PID 1 ends last, with the program's own code; it says that first, so only one
                // that was killed has said nothing.
                const st = waitFor(s.pid);
                if (s.cgroup == null) {
                    s.finishOutput();
                    return status orelse st;
                }
                status = st;
                ended_at = nowMs();
            }
        }
        s.warning.drop();
        // Reaped above already when its program ended in a sandbox it entered.
        const reaped = s.cgroup != null and status != null;
        // By its pid too, and first: a stop can come before it has joined its cgroup.
        if (!reaped) _ = linux.kill(s.pid, .KILL);
        if (s.cgroup) |c| c.kill();
        const st = if (reaped) status.? else waitFor(s.pid);
        s.finishOutput();
        return status orelse st;
    }

    /// PID 1 told to outlive what is left: the job's next steps run in its sandbox, and the kernel
    /// ends them with it. False if it is ending already, with nothing left. One a step entered has
    /// been told.
    fn stay(s: *KeptStep) bool {
        if (s.cgroup != null) return true;
        while (true) {
            const n = linux.sendto(s.pid1, "s", 1, linux.MSG.NOSIGNAL, null, 0);
            if (linux.errno(n) != .INTR) return linux.errno(n) == .SUCCESS;
        }
    }

    /// `Warning.take`, for a step in a sandbox it entered told to its cgroup's processes: `kill(-1)`
    /// would tell what earlier steps left too.
    fn warn(s: *KeptStep, byte: u8) bool {
        s.warned = true;
        const c = s.cgroup orelse return s.warning.take(byte);
        const sig = Warning.signalOf(byte) orelse return false;
        c.signal(sig);
        return true;
    }

    /// The rest of the output, once the step's processes are gone. A process an earlier step left
    /// can hold the pipe open, or write to it, so not past `drain_ms`.
    fn finishOutput(s: *KeptStep) void {
        const until = nowMs() + drain_ms;
        while (s.output >= 0) {
            var fds = [_]linux.pollfd{.{ .fd = s.output, .events = linux.POLL.IN, .revents = 0 }};
            const n = linux.poll(&fds, fds.len, std.math.lossyCast(i32, until -| nowMs()));
            if (linux.errno(n) == .INTR) continue;
            if (n == 0 or !passOn(s.output, 1) or nowMs() >= until) s.closeOutput();
        }
    }

    fn closeOutput(s: *KeptStep) void {
        _ = linux.close(s.output);
        s.output = -1;
    }
};

fn nowMs() u64 {
    return phases.now() / std.time.ns_per_ms;
}

fn waitFor(pid: linux.pid_t) u32 {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        check("wait for the step", rc);
        return waitStatus(status);
    }
}

/// What the pipe `from` holds moved to `to` (`splice`: not copied through the helper). False at its
/// end, or once nobody reads `to`. No wait for more, which another reader of `from` (a process of
/// the job's can open it) may have taken, but one for room in `to`.
fn passOn(from: linux.fd_t, to: linux.fd_t) bool {
    const splice_f_move = 1;
    const splice_f_nonblock = 2;
    while (true) {
        const flags = splice_f_move | splice_f_nonblock;
        const n = linux.syscall6(.splice, fdArg(from), 0, fdArg(to), 0, 1 << 20, flags);
        switch (linux.errno(n)) {
            .SUCCESS => return n > 0,
            .INTR => {},
            .AGAIN => {
                var room = [_]linux.pollfd{.{ .fd = to, .events = linux.POLL.OUT, .revents = 0 }};
                _ = linux.poll(&room, room.len, 100);
                return true;
            },
            else => return false,
        }
    }
}

/// The helper of a step that ended and left something running (`KeptStep`): the runner told, its
/// ends of the step's output and its own errors closed, then here until the lifeline closes, with
/// what is printed thrown away, so a process that prints is neither held up nor ended by it. `pid`
/// is the sandbox's PID 1, or 0 for a step in a sandbox it entered.
fn holdKept(marks: *phases.Helper, pid: linux.pid_t, code: u8, output_in: linux.fd_t) noreturn {
    marks.end = phases.now();
    var buf: [256]u8 = undefined;
    const line = marks.line(&buf);
    _ = linux.write(2, line.ptr, line.len);
    const said = std.fmt.bufPrint(&buf, kept_prefix ++ "{d} {d}\n", .{ pid, code }) catch oom();
    _ = linux.write(2, said.ptr, said.len);
    // The helper's /dev is the step's now (`pivot_root`), and a process of the job's could have put
    // anything there: a pipe nobody reads stands for /dev/null.
    var sink: [2]linux.fd_t = undefined;
    check("make a pipe", linux.pipe2(&sink, .{ .CLOEXEC = true }));
    for ([_]linux.fd_t{ 1, 2 }) |fd| _ = linux.dup2(sink[1], fd);
    var output = output_in;
    // A process of the job's can open the pipe too, and take what `poll` saw.
    _ = linux.fcntl(output, linux.F.SETFL, linux.SOCK.NONBLOCK);
    var scrap: [64 * 1024]u8 = undefined;
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = output, .events = linux.POLL.IN, .revents = 0 },
        };
        if (linux.errno(linux.poll(&fds, fds.len, -1)) != .SUCCESS) continue;
        if (fds[0].revents != 0) break;
        if (fds[1].revents != 0) {
            const n = linux.read(output, &scrap, scrap.len);
            if (linux.errno(n) == .INTR or linux.errno(n) == .AGAIN) continue;
            if (linux.errno(n) != .SUCCESS or n == 0) {
                _ = linux.close(output);
                output = -1;
            }
        }
    }
    if (pid > 0) {
        _ = linux.kill(pid, .KILL);
        _ = waitFor(pid);
    }
    linux.exit_group(0);
}

/// PID 1 of a step whose processes may be kept: the step's program is its child (forked here, the
/// caller goes on as it), and it reaps whatever is orphaned to it. It says on `report` how the
/// program ended, and ends itself, with the program's code, once no process is left, unless it was
/// told there to stay (`KeptStep.stay`): then only its helper ends it. It runs no
/// code of the job's and reads nothing of it; not dumpable, so the job's root can neither trace
/// it nor reach the runner's binary or a descriptor through its /proc.
fn reapAll(report: linux.fd_t) void {
    check("not be dumpable", linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0));
    const program = checked("fork the step's program", linux.fork());
    if (program == 0) {
        _ = linux.close(report);
        return;
    }
    const devnull = checked("open /dev/null", linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0));
    for ([_]linux.fd_t{ 0, 1, 2 }) |fd| _ = linux.dup2(devnull, fd);
    const only: linux.fd_t = 3;
    if (report != only) _ = linux.dup2(report, only);
    _ = linux.close_range(only + 1, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
    _ = linux.chdir("/");
    // Blocked, it stays pending until it is waited for below. The program was forked without it.
    var child_ended = linux.sigemptyset();
    linux.sigaddset(&child_ended, .CHLD);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &child_ended, null);
    var code: u8 = 128;
    var stays = false;
    while (true) {
        var status: i32 = 0;
        const pid = linux.waitpid(-1, &status, 0);
        switch (linux.errno(pid)) {
            .SUCCESS => {},
            .INTR => continue,
            // No child is left, and every process here is its child, one's descendant, or of a step
            // that entered, whose orphans are its children yet.
            else => {
                if (!stays) stays = toldToStay(only);
                if (!stays) linux.exit_group(code);
                _ = linux.syscall4(.rt_sigtimedwait, @intFromPtr(&child_ended), 0, 0, linux.NSIG / 8);
                continue;
            },
        }
        if (pid != fdArg(program)) continue;
        const st = waitStatus(status);
        code = codeOf(st);
        _ = linux.write(only, std.mem.asBytes(&st), @sizeOf(u32));
    }
}

/// Whether PID 1's helper told it to stay. Nothing can be said after: a helper that tries hears
/// that PID 1 is ending (EPIPE), so the two never differ on it.
fn toldToStay(report: linux.fd_t) bool {
    _ = linux.shutdown(report, linux.SHUT.RD);
    var byte: [1]u8 = undefined;
    const n = linux.recvfrom(report, &byte, 1, linux.MSG.DONTWAIT, null, null);
    return linux.errno(n) == .SUCCESS and n == 1;
}

/// The cgroup of a step in a sandbox it entered (`Spec.Enter.step_cgroup`), opened while the helper
/// is still the host's root: the kernel goes by who opened it.
const StepCgroup = struct {
    procs: linux.fd_t,
    end: linux.fd_t,

    fn make(arena: Allocator, dir: []const u8) StepCgroup {
        const e = linux.errno(linux.mkdir(z(arena, dir), 0o755));
        if (e != .SUCCESS and e != .EXIST) fatal(about(arena, "make the step's cgroup", dir), @backingInt(e));
        return .{ .procs = open(arena, dir, "cgroup.procs", .RDWR), .end = open(arena, dir, "cgroup.kill", .WRONLY) };
    }

    fn open(arena: Allocator, dir: []const u8, name: []const u8, mode: std.posix.ACCMODE) linux.fd_t {
        const path = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch oom();
        const rc = linux.open(z(arena, path), .{ .ACCMODE = mode, .CLOEXEC = true }, 0);
        return checked(about(arena, "open the step's", name), rc);
    }

    fn join(c: StepCgroup) void {
        check("join the step's cgroup", linux.write(c.procs, "0", 1));
    }

    fn kill(c: StepCgroup) void {
        check("stop the step", linux.write(c.end, "1", 1));
    }

    fn signal(c: StepCgroup, sig: linux.SIG) void {
        var buf: [64 * 1024]u8 = undefined;
        const n = linux.pread(c.procs, &buf, buf.len, 0);
        if (linux.errno(n) != .SUCCESS) return;
        var it = std.mem.tokenizeScalar(u8, buf[0..n], '\n');
        while (it.next()) |word| {
            const pid = std.fmt.parseInt(linux.pid_t, word, 10) catch continue;
            if (pid > 0) _ = linux.kill(pid, sig);
        }
    }
};

/// What the helper says when a sandbox takes no new process, before anything of the step has run.
pub const enter_refused = "start a process in the sandbox an earlier step left";

/// A step in the sandbox an earlier one left running. Its namespaces are joined, then its mount
/// namespace copied: the files are the same ones, and what is mounted for this step (a secret's
/// file, a runtime's directory) is this step's alone, gone with it.
fn enterStep(arena: Allocator, spec: Spec, e: Spec.Enter, score: OomScore, marks: *phases.Helper, early: []const u8) u8 {
    const group: StepCgroup = .make(arena, e.step_cgroup);
    const trees = arena.alloc(linux.fd_t, e.binds.len) catch oom();
    for (e.binds, trees) |bd, *t| t.* = cloneBind(arena, bd);
    check("enter the job's network", linux.setns(e.net, linux.CLONE.NEWNET));
    check("enter the job's user namespace", linux.setns(e.user, linux.CLONE.NEWUSER));
    check("setgroups", linux.setgroups(0, no_groups));
    check("setgid", linux.setgid(0));
    check("setuid", linux.setuid(0));
    marks.namespaces = phases.now();
    marks.idmap = marks.namespaces;
    check("enter the job's files", linux.setns(e.mnt, linux.CLONE.NEWNS));
    check("enter the job's files", linux.fchdir(e.root));
    check("enter the job's files", linux.chroot("."));
    check("unshare(mount)", linux.unshare(linux.CLONE.NEWNS));
    makePrivate();
    const root = checked("open the job's files", linux.open("/", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0));
    marks.overlay = phases.now();
    for (e.binds, trees) |bd, tree| {
        if (bd.make) makeDirsIn(arena, root, bd.at, null);
        const target = targetIn(arena, root, bd.at, false) orelse fatal(about(arena, "find", bd.at), @as(u32, 2));
        defer _ = linux.close(target);
        moveTree(arena, tree, target, bd.at);
        _ = linux.close(tree);
    }
    marks.binds = phases.now();
    enterFiles(arena, root, spec.files);
    const env = withHome(arena, root, spec);
    check("enter the job's hostname", linux.setns(e.uts, linux.CLONE.NEWUTS));
    check("enter the job's IPC", linux.setns(e.ipc, linux.CLONE.NEWIPC));
    // Until the program's exec the child runs the runner's binary among the job's processes, which may
    // not trace it nor open that binary through its /proc.
    check("not be dumpable", linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0));
    check("enter the job's processes", linux.setns(e.pid, linux.CLONE.NEWPID));
    const argv = zList(arena, spec.argv);
    const envp = zList(arena, env);
    const workdir = z(arena, spec.workdir);
    var alive: [2]linux.fd_t = undefined;
    var output: [2]linux.fd_t = undefined;
    check("make a pipe", linux.pipe2(&alive, .{ .CLOEXEC = true }));
    check("make the output's pipe", linux.pipe2(&output, .{ .CLOEXEC = true }));
    marks.root = phases.now();
    score.raise(spec.env);
    const pid = linux.fork();
    if (pid != 0) score.restore();
    if (linux.errno(pid) != .SUCCESS) {
        // Its PID 1 is ending, or the job is out of processes. The runner may run the step in a new
        // sandbox (`Backend.execIn`), over these files.
        check("return to the job's files", linux.setns(e.mnt, linux.CLONE.NEWNS));
        for (spec.files) |f| if (!f.keep) unlinkAt(arena, e.root, f.path);
        check(enter_refused, pid);
    }
    if (pid == 0) {
        _ = linux.close(alive[1]);
        group.join();
        armParentDeath(alive[0]);
        check("take the output's pipe", linux.dup2(output[1], 1));
        for ([_]linux.fd_t{ e.user, e.mnt, e.uts, e.ipc, e.pid, e.net, e.root }) |fd| _ = linux.close(fd);
        _ = linux.mkdir(workdir, 0o755);
        check("chdir to the working directory", linux.chdir(workdir));
        const nnp = spec.no_new_privs orelse (spec.uid == 0);
        startProgram(arena, spec.uid, spec.gid, spec.groups, nnp, alive[0], false, -1, -1, .{ .path = spec.exec }, argv, envp);
    }
    _ = linux.close(alive[0]);
    _ = linux.close(output[1]);
    var step: KeptStep = .{
        .pid = checked(enter_refused, pid),
        .output = output[0],
        .cgroup = group,
        .warning = .init(null),
        .keep = spec.keep,
    };
    const st = step.supervise(early);
    // A secret file's empty target goes from the sandbox's own namespace, where nothing is mounted
    // on it, which takes this one's mount with it.
    check("return to the job's files", linux.setns(e.mnt, linux.CLONE.NEWNS));
    for (spec.files) |f| if (!f.keep) unlinkAt(arena, e.root, f.path);
    if (step.kept) holdKept(marks, 0, codeOf(st), step.output);
    return codeOf(st);
}

/// `files` for a step in a sandbox it entered: one that stays is written there, a secret's to a
/// tmpfs of this step's mount namespace, unmounted from its place once the file is bound.
fn enterFiles(arena: Allocator, root: linux.fd_t, files: []const Spec.File) void {
    var held: linux.fd_t = -1;
    const staging = "/sys";
    for (files, 0..) |f, i| {
        if (f.keep) {
            writeFileIn(arena, root, f, null);
            continue;
        }
        if (held < 0) {
            check("mount the tmpfs for secret files", linux.mount(
                "tmpfs",
                staging,
                "tmpfs",
                linux.MS.NOSUID | linux.MS.NODEV,
                @intFromPtr("mode=0700,size=16m"),
            ));
            const rc = linux.open(staging, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
            held = checked("open the tmpfs for secret files", rc);
        }
        const name = z(arena, std.fmt.allocPrint(arena, "{d}", .{i}) catch oom());
        const new: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
        const fd = checked("write a secret file for the step", linux.openat(held, name, new, f.mode));
        writeAll(fd, f.contents);
        _ = linux.close(fd);
        const at = createIn(arena, root, f.path, f.mode, false);
        defer _ = linux.close(at);
        const tree = checked("bind a secret file for the step", openTree(held, name, 0));
        // Before it is in place: `/proc` is the job's here, so no remount by descriptor (`remountWith`).
        if (f.read_only) treeReadOnly(arena, tree, f.path, true);
        moveTree(arena, tree, at, f.path);
        _ = linux.close(tree);
    }
    if (held < 0) return;
    _ = linux.close(held);
    check("unmount the tmpfs for secret files", linux.umount2(staging, linux.MNT.DETACH));
}

/// `open_tree(OPEN_TREE_CLONE)`: a detached copy of the mount at `path` from `dirfd`.
fn openTree(dirfd: linux.fd_t, path: [*:0]const u8, flags: u32) usize {
    const open_tree_clone = 1;
    return linux.syscall3(
        .open_tree,
        fdArg(dirfd),
        @intFromPtr(path),
        open_tree_clone | linux.SOCK.CLOEXEC | flags,
    );
}

/// A bind made since the kept step began, as a detached mount, cloned while the helper is the
/// host's root: a JavaScript action's runtime or a downloaded archive (`Backend.applyMounts`,
/// `tarball.fetchInto`), read-only host paths of the runner's own. No other kind is added to a job
/// once its steps run.
fn cloneBind(arena: Allocator, bd: Spec.Bind) linux.fd_t {
    if (bd.volume or bd.host_path or bd.tree or bd.optional or !bd.read_only)
        fatal(about(arena, "bind in a sandbox that runs already", bd.at), @as(u32, 95));
    const tree = checked(about(arena, "clone the mount of", bd.host), openTree(linux.AT.FDCWD, z(arena, bd.host), 0));
    treeReadOnly(arena, tree, bd.host, bd.nosuid);
    return tree;
}

/// A detached mount (`openTree`) made read-only, and with `nosuid` nosuid and nodev too.
fn treeReadOnly(arena: Allocator, tree: linux.fd_t, what: []const u8, nosuid: bool) void {
    var attr: MountAttr = .{ .set = 0x1 | (if (nosuid) @as(u64, 0x2 | 0x4) else 0) };
    check(about(arena, "make read-only", what), linux.syscall5(
        .mount_setattr,
        fdArg(tree),
        @intFromPtr(""),
        linux.AT.EMPTY_PATH,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    ));
}

/// For a Docker action's container while a step's sandbox is kept: that sandbox's files, live, in
/// place of the job's overlay (an overlay is mounted once: a second one over the same layer would
/// not see the first's changes).
fn bindKept(arena: Allocator, spec: Spec, e: Spec.Enter) void {
    const own = checked("open the helper's mount namespace", linux.open("/proc/self/ns/mnt", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0));
    defer _ = linux.close(own);
    check("enter the job's files", linux.setns(e.mnt, linux.CLONE.NEWNS));
    const at_recursive = 0x8000;
    const tree = checked("clone the job's files", openTree(e.root, "", linux.AT.EMPTY_PATH | at_recursive));
    check("return from the job's files", linux.setns(own, linux.CLONE.NEWNS));
    check("chdir to the job directory", linux.chdir(z(arena, spec.root)));
    const at = checked("open the job's mount point", linux.open(z(arena, spec.merged), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0));
    moveTree(arena, tree, at, spec.merged);
    _ = linux.close(tree);
    _ = linux.close(at);
}

/// The write end of an API container's stderr FIFO (`Spec.Docker`). Its reader is the runner's,
/// open before the helper starts, so the open does not wait; the end is then made blocking, as a
/// program expects its stderr to be.
fn openStderr(arena: Allocator, path: []const u8) linux.fd_t {
    const rc = linux.open(z(arena, path), .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
    check("open the container's stderr", rc);
    const fd: linux.fd_t = @intCast(rc);
    // F_SETFL leaves the access mode alone: no status flag, so no O_NONBLOCK.
    check("make the container's stderr blocking", linux.fcntl(fd, linux.F.SETFL, 0));
    return fd;
}

/// A TTY container's pty, for its PID 1 (`Spec.Docker.tty`): the socket its master is handed to
/// the helper's reader on, and the window's size; `sock` -1 for none.
const PtyInit = struct {
    sock: linux.fd_t = -1,
    rows: u16 = 0,
    cols: u16 = 0,
};

/// PID 1's pty: a new one of the container's own `/dev/pts`, unlocked, its slave its user's (as
/// runc gives a `-t` container's console to the process's user) and at the size asked for. Its
/// master goes to the helper's reader (`copyPty`) and is closed here: no process of the
/// container's holds it. Returns the slave.
fn openPty(arena: Allocator, pty: PtyInit, uid: u32, gid: u32) linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
    const m = linux.open("/dev/ptmx", flags, 0);
    check("open /dev/ptmx", m);
    const master = fdOf("open /dev/ptmx", m);
    var unlock: c_int = 0;
    check("unlock the pty", linux.ioctl(master, linux.T.IOCSPTLCK, @intFromPtr(&unlock)));
    var n: c_uint = 0;
    check("find the pty's number", linux.ioctl(master, linux.T.IOCGPTN, @intFromPtr(&n)));
    const path = std.fmt.allocPrintSentinel(arena, "/dev/pts/{d}", .{n}, 0) catch oom();
    const s = linux.open(path, flags, 0);
    check("open the pty", s);
    const slave = fdOf("open the pty", s);
    check("give the pty to the container's user", linux.fchown(slave, uid, gid));
    if (pty.rows > 0 and pty.cols > 0) {
        const size: std.posix.winsize = .{ .row = pty.rows, .col = pty.cols, .xpixel = 0, .ypixel = 0 };
        check("set the pty's size", linux.ioctl(slave, linux.T.IOCSWINSZ, @intFromPtr(&size)));
    }
    check("hand the pty to the helper", sendFd(pty.sock, master));
    _ = linux.close(master);
    _ = linux.close(pty.sock);
    return slave;
}

/// The helper's pty reader: the master PID 1 hands over (none if PID 1 failed first), copied to
/// the helper's stdout, the container's output, until every end of the slave has closed (EIO,
/// once the container's processes are gone). Never returns.
fn copyPty(sock: linux.fd_t) noreturn {
    const master = recvFd(sock) orelse linux.exit_group(0);
    _ = linux.close(sock);
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const n = linux.read(master, &buf, buf.len);
        switch (linux.errno(n)) {
            .SUCCESS => if (n == 0) break,
            .INTR, .AGAIN => continue,
            // EIO: no slave is left.
            else => break,
        }
        var done: usize = 0;
        while (done < n) {
            const w = linux.write(1, buf[done..n].ptr, n - done);
            switch (linux.errno(w)) {
                .SUCCESS => done += w,
                .INTR => {},
                // The runner has gone: nothing reads the output any more.
                else => linux.exit_group(0),
            }
        }
    }
    linux.exit_group(0);
}

/// Until the pty's reader has ended, with the container's last output written.
fn waitReader(pid: linux.pid_t) void {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) != .INTR) return;
    }
}

/// A descriptor from a system call's result, which `check` has passed.
pub fn fdOf(what: []const u8, rc: usize) linux.fd_t {
    const ebadf: u32 = 9;
    return std.math.cast(linux.fd_t, rc) orelse fatal(what, ebadf);
}

/// Where a control message's data starts (`CMSG_DATA`), and the room one descriptor's message
/// takes (`CMSG_SPACE(sizeof(int))`).
const cmsg_data_at = std.mem.alignForward(usize, @sizeOf(linux.cmsghdr), linux.cmsg_align);
const cmsg_space = cmsg_data_at + std.mem.alignForward(usize, @sizeOf(linux.fd_t), linux.cmsg_align);
const native_endian = @import("builtin").cpu.arch.endian();

/// Sends `fd` on the socket `sock` (`SCM_RIGHTS`), with one byte to carry it.
fn sendFd(sock: linux.fd_t, fd: linux.fd_t) usize {
    const one = [1]u8{0};
    const iov = [_]std.posix.iovec_const{.{ .base = &one, .len = one.len }};
    var control: [cmsg_space]u8 align(@alignOf(linux.cmsghdr)) = @splat(0);
    std.mem.writeInt(usize, control[0..@sizeOf(usize)], cmsg_data_at + @sizeOf(linux.fd_t), native_endian);
    std.mem.writeInt(i32, control[@offsetOf(linux.cmsghdr, "level")..][0..4], linux.SOL.SOCKET, native_endian);
    std.mem.writeInt(i32, control[@offsetOf(linux.cmsghdr, "type")..][0..4], linux.SCM.RIGHTS, native_endian);
    std.mem.writeInt(linux.fd_t, control[cmsg_data_at..][0..@sizeOf(linux.fd_t)], fd, native_endian);
    const msg: linux.msghdr_const = .{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    while (true) {
        const rc = linux.sendmsg(sock, &msg, 0);
        if (linux.errno(rc) != .INTR) return rc;
    }
}

/// The descriptor `sendFd` sent on `sock`, close-on-exec here; null when the other end closed
/// without one.
fn recvFd(sock: linux.fd_t) ?linux.fd_t {
    var one: [1]u8 = undefined;
    var iov = [_]std.posix.iovec{.{ .base = &one, .len = one.len }};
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
    if (linux.errno(rc) != .SUCCESS or rc == 0) return null;
    return fdIn(control[0..@min(msg.controllen, control.len)]);
}

/// The descriptor in one `SCM_RIGHTS` control message, as `recvmsg` filled it in; null for any
/// other.
fn fdIn(control: []const u8) ?linux.fd_t {
    if (control.len < cmsg_data_at + @sizeOf(linux.fd_t)) return null;
    const level = std.mem.readInt(i32, control[@offsetOf(linux.cmsghdr, "level")..][0..4], native_endian);
    const kind = std.mem.readInt(i32, control[@offsetOf(linux.cmsghdr, "type")..][0..4], native_endian);
    if (level != linux.SOL.SOCKET or kind != linux.SCM.RIGHTS) return null;
    return std.mem.readInt(linux.fd_t, control[cmsg_data_at..][0..@sizeOf(linux.fd_t)], native_endian);
}

/// Where the step's `/` is mounted: the container's overlay for a Docker action, else the job's.
fn topOf(spec: Spec) []const u8 {
    return if (spec.container) |c| c.merged else spec.merged;
}

/// `spec.binds`, at their places in the step's root, read-only where asked. On a root runner a
/// cache volume is seen through `volume_ns` (`Bind.volume`), and a mount point made here is the
/// job's root's. Every mount point is made before the first bind, and through no mount: on a root
/// runner the helper is still the host's root here, and a mount point made through a bind (a
/// target below another volume, or reached through an image's symlink into one) would be a
/// directory it made, and gave the job, on the host. A cache volume's or a host path's target is
/// then found through no mount either: one that lies inside another bind (`/x/y` with `/x` a
/// host path, or `/y/z` with the image's `/y` a link to `/x`) fails the step.
fn bindAll(arena: Allocator, spec: Spec, volume_ns: ?linux.fd_t, trees: []const linux.fd_t) void {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const rc = linux.open(z(arena, topOf(spec)), flags, 0);
    check("open the overlay", rc);
    const root: linux.fd_t = @intCast(rc);
    defer _ = linux.close(root);
    const owner: ?u32 = if (spec.userns == .mapped) spec.id_base else null;
    // A Docker action's image gets a bind only where it has the path: the job's binds are made
    // for the job's image, and nothing is made in the image for them.
    // A build's cache mounts are the one exception: they are the container's own.
    for (spec.binds, trees) |bd, tree| {
        if (bd.make and (spec.container == null or bd.in_container)) makeDirsIn(arena, root, bd.at, owner);
        if (bd.tree) makeTreeTarget(arena, root, bd.at, isDir(tree), owner);
    }
    const driver = driverTargets(arena, root, spec.devices.files, owner);
    for (spec.binds, trees, 0..) |bd, tree, i| {
        if (bd.tree) {
            bindTreeIn(arena, root, bd.at, tree);
            continue;
        }
        // Nor the job's cache volumes: a Docker action's container gets none.
        if (spec.container != null and (bd.volume or bd.host_path) and !bd.in_container) continue;
        if (bd.volume and bd.overlay.len > 0) {
            overlayVolumeIn(arena, root, spec, bd, volume_ns, i);
            continue;
        }
        if (bd.volume) {
            bindVolumeIn(arena, root, bd.volume_root, bd.host, bd.at, bd.read_only, volume_ns);
            continue;
        }
        if (bd.host_path) {
            bindHostIn(arena, root, bd, volume_ns);
            continue;
        }
        const required = !bd.optional and spec.container == null;
        if (!bindIn(arena, root, bd.host, bd.at, required)) continue;
        var add: u32 = 0;
        if (bd.read_only) add |= linux.MS.RDONLY;
        if (bd.nosuid) add |= linux.MS.NOSUID | linux.MS.NODEV;
        if (add != 0) remountWith(arena, root, bd.at, add);
    }
    for (spec.devices.files, driver) |f, at| bindDriverFile(arena, root, f.host, at);
}

/// Where in the step's root each of the GPU driver's files goes, its mount point made (an empty
/// file, as nvidia-container-toolkit leaves one in a container): a program at its own path, a
/// library in the image's own directory for them, where its loader looks without a cache
/// (`ld.so.cache`) that names it.
fn driverTargets(arena: Allocator, root: linux.fd_t, files: []const devices.File, owner: ?u32) []const []const u8 {
    const out = arena.alloc([]const u8, files.len) catch oom();
    for (files, out) |f, *at| {
        at.* = if (f.at[0] == '/') f.at else std.fs.path.join(arena, &.{ libraryDir(arena, root), f.at }) catch oom();
        makeTreeTarget(arena, root, at.*, false, owner);
    }
    return out;
}

/// The first of `devices.library_dirs` the image has.
fn libraryDir(arena: Allocator, root: linux.fd_t) []const u8 {
    for (devices.library_dirs) |dir| {
        _ = linux.close(dirResolved(arena, root, dir, resolve_no_xdev) orelse continue);
        return dir;
    }
    return devices.library_dirs[devices.library_dirs.len - 1];
}

/// The host's `host` (canonical, `devices.zig`) at `at`, opened with no symlink followed:
/// read-only, nosuid and nodev.
fn bindDriverFile(arena: Allocator, root: linux.fd_t, host: []const u8, at: []const u8) void {
    const slash = checked("open the host's root", linux.open("/", .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0));
    defer _ = linux.close(slash);
    const file = switch (openIn(slash, z(arena, host[1..]), .{ .ACCMODE = .RDONLY, .PATH = true }, 0, resolve_no_symlinks)) {
        .fd => |fd| fd,
        .err => |e| fatal(about(arena, "open the GPU driver's", host), @backingInt(e)),
    };
    defer _ = linux.close(file);
    const tree = checked(about(arena, "clone the mount of", host), openTree(file, "", linux.AT.EMPTY_PATH));
    var attr: MountAttr = .{ .set = 0x1 | 0x2 | 0x4 };
    check(about(arena, "make read-only", host), linux.syscall5(
        .mount_setattr,
        fdArg(tree),
        @intFromPtr(""),
        linux.AT.EMPTY_PATH,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    ));
    bindTreeIn(arena, root, at, tree);
    _ = linux.close(tree);
}

/// Where the sandbox's device nodes are made, in the job's directory.
const nodes_dir = "devices";

/// The devices' nodes, made on a tmpfs of the helper's own while it is the host's root, for
/// `makeDev` to bind: nothing made in the job's user namespace may open a device. Open to every id,
/// as the job's are none the host's node would know (`/dev/kvm` is root's and the `kvm` group's on
/// Ubuntu), and the host's own nodes are left as they are. The tmpfs goes with the step's root.
fn stageNodes(arena: Allocator, nodes: []const devices.Node) void {
    _ = linux.mkdir(nodes_dir, 0o755);
    check("mount the tmpfs for device nodes", linux.mount(
        "tmpfs",
        nodes_dir,
        "tmpfs",
        linux.MS.NOSUID | linux.MS.NOEXEC,
        @intFromPtr("mode=0755,size=64k"),
    ));
    for (nodes) |n| {
        const at = std.fmt.allocPrintSentinel(arena, nodes_dir ++ "/{s}", .{n.name}, 0) catch oom();
        check(about(arena, "make the device node", at), linux.mknodat(linux.AT.FDCWD, at, linux.S.IFCHR | 0o666, devices.number(n.major, n.minor)));
        // Past the umask.
        check(about(arena, "open to the job", at), linux.chmod(at, 0o666));
    }
}

/// Each `Bind.tree`'s mount, by the runner's descriptor of it; -1 for every other bind.
fn openTrees(arena: Allocator, spec: Spec) []const linux.fd_t {
    const out = arena.alloc(linux.fd_t, spec.binds.len) catch oom();
    for (spec.binds, out) |bd, *o| {
        o.* = -1;
        if (!bd.tree) continue;
        const rc = linux.open(z(arena, bd.host), .{ .ACCMODE = .RDONLY, .PATH = true, .CLOEXEC = true }, 0);
        check(about(arena, "open the bind mount for", bd.at), rc);
        o.* = std.math.cast(linux.fd_t, rc) orelse fatal(about(arena, "open the bind mount for", bd.at), @as(u32, 9));
    }
    return out;
}

fn isDir(fd: linux.fd_t) bool {
    return kindOf(fd) == linux.S.IFDIR;
}

/// What `fd` is (`S.IFMT`), or 0 when the kernel does not say.
fn kindOf(fd: linux.fd_t) u32 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS)
        return 0;
    return st.mode & linux.S.IFMT;
}

/// A tree bind's mount point: a directory, or an empty file for a file's bind, made with its
/// parents (owned by host id `owner` when given), through no mount.
fn makeTreeTarget(arena: Allocator, root: linux.fd_t, at: []const u8, dir: bool, owner: ?u32) void {
    if (dir) return makeDirsIn(arena, root, at, owner);
    const parent = std.fs.path.dirnamePosix(at) orelse "/";
    makeDirsIn(arena, root, parent, owner);
    const dir_fd = dirResolved(arena, root, parent, resolve_no_xdev) orelse return;
    defer _ = linux.close(dir_fd);
    const name = z(arena, std.fs.path.basenamePosix(at));
    switch (openIn(dir_fd, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644, resolve_no_xdev)) {
        .fd => |f| {
            if (owner) |o| _ = linux.fchown(f, o, o);
            _ = linux.close(f);
        },
        .err => {},
    }
}

/// An API container's bind (`Bind.tree`) at `at`: the runner's detached mount for this start,
/// moved into place.
fn bindTreeIn(arena: Allocator, root: linux.fd_t, at: []const u8, tree: linux.fd_t) void {
    const rel = z(arena, std.mem.trimStart(u8, at, "/"));
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = isDir(tree) };
    const target = switch (openIn(root, rel, flags, 0, resolve_no_xdev)) {
        .fd => |f| f,
        .err => |e| if (e == .XDEV) refused(arena, "the bind mount at {s} lies inside another mount of " ++
            "the container (perhaps through a symlink of the image's)", .{at}) else fatal(about(arena, "find the bind mount's target", at), @backingInt(e)),
    };
    defer _ = linux.close(target);
    const move_mount_f_empty_path = 0x4;
    const move_mount_t_empty_path = 0x40;
    const rc = linux.syscall5(
        .move_mount,
        std.math.cast(usize, tree) orelse unreachable,
        @intFromPtr(""),
        std.math.cast(usize, target) orelse unreachable,
        @intFromPtr(""),
        move_mount_f_empty_path | move_mount_t_empty_path,
    );
    check(about(arena, "mount the bind at", at), rc);
}

/// The directory `host` itself, held. A volume inside another (`<key>/runner`) is a name a job in
/// the outer one can replace; that is the one place a job reaches today (`volumes.open`), and a
/// link there must fail the step. No link is followed below `volume_root` at all, so that holds
/// if a key ever nests deeper. `volume_root` and above are the operator's.
fn openVolume(arena: Allocator, volume_root: []const u8, host: []const u8) union(enum) {
    fd: linux.fd_t,
    err: linux.E,
} {
    std.debug.assert(volume_root.len > 0 and host.len > volume_root.len + 1);
    std.debug.assert(std.mem.startsWith(u8, host, volume_root) and host[volume_root.len] == '/');
    const rc = linux.open(z(arena, volume_root), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .{ .err = linux.errno(rc) };
    const root = std.math.cast(linux.fd_t, rc) orelse return .{ .err = .BADF };
    defer _ = linux.close(root);
    return switch (openIn(root, z(arena, host[volume_root.len + 1 ..]), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true }, 0, resolve_no_symlinks)) {
        .fd => |fd| .{ .fd = fd },
        .err => |e| .{ .err = e },
    };
}

/// A volume at `at`, writable unless `read_only` (a job container's `name:/path:ro`), nosuid and
/// nodev, and idmapped through `userns` when given: a detached clone of the host's directory, its
/// attributes set in one `mount_setattr`, then moved into place. Fails the step when it cannot.
fn bindVolumeIn(
    arena: Allocator,
    root: linux.fd_t,
    volume_root: []const u8,
    host: []const u8,
    at: []const u8,
    read_only: bool,
    userns: ?linux.fd_t,
) void {
    const volume = switch (openVolume(arena, volume_root, host)) {
        .fd => |fd| fd,
        .err => |e| fatal(about(arena, "open the cache volume for", at), @backingInt(e)),
    };
    defer _ = linux.close(volume);
    const open_tree_clone = 1;
    const tree = linux.syscall3(
        .open_tree,
        std.math.cast(usize, volume) orelse unreachable,
        @intFromPtr(""),
        open_tree_clone | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
    );
    check(about(arena, "clone the cache volume for", at), tree);
    defer _ = linux.close(@intCast(tree));
    const rdonly = 0x1;
    const nosuid = 0x2;
    const nodev = 0x4;
    const idmap = 0x00100000;
    var attr: MountAttr = .{ .set = nosuid | nodev };
    if (read_only) attr.set |= rdonly;
    if (userns) |ns| {
        attr.set |= idmap;
        attr.userns_fd = @intCast(ns);
    }
    check(about(arena, "set up the cache volume for", at), linux.syscall5(
        .mount_setattr,
        tree,
        @intFromPtr(""),
        linux.AT.EMPTY_PATH,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    ));
    const target = ownTarget(arena, root, at);
    defer _ = linux.close(target);
    const move_mount_f_empty_path = 0x4;
    const move_mount_t_empty_path = 0x40;
    check(about(arena, "mount the cache volume at", at), linux.syscall5(
        .move_mount,
        @as(usize, @intCast(tree)),
        @intFromPtr(""),
        @as(usize, @intCast(target)),
        @intFromPtr(""),
        move_mount_f_empty_path | move_mount_t_empty_path,
    ));
}

/// A cache volume at `bd.at` through an overlay (`Bind.overlay`): the volume cloned read-only as
/// `bindVolumeIn` clones it, the job's own `upper` and `work` above it, and the overlay, nosuid and
/// nodev, moved into place as the volume itself would be. A step that installs a tool writes it
/// into the job's layer, so no file another job has open, or is running, is written to or
/// truncated under it (`ETXTBSY`, two jobs' setup-zig in one tool cache). On a root runner the
/// volume is idmapped as `bindVolumeIn` does, and so is the upper, with the host's root as the id
/// nothing owns as well (overlay makes its work files as the mounter): what the step writes has the
/// volumes' ids on disk, as it would in the volume. Staged in the job's directory at `T<i>`
/// (`L`ower, `U`pper, `M`erged), in the helper's own mount namespace. `volatile`: the runner syncs
/// what it publishes from the upper before it renames it into the volume.
fn overlayVolumeIn(arena: Allocator, root: linux.fd_t, spec: Spec, bd: Spec.Bind, volume_ns: ?linux.fd_t, i: usize) void {
    const at = bd.at;
    const lower = std.fmt.allocPrint(arena, "T{d}L", .{i}) catch oom();
    const upper = std.fmt.allocPrint(arena, "T{d}U", .{i}) catch oom();
    const merged = std.fmt.allocPrint(arena, "T{d}M", .{i}) catch oom();
    const volume = switch (openVolume(arena, bd.volume_root, bd.host)) {
        .fd => |fd| fd,
        .err => |e| fatal(about(arena, "open the cache volume for", at), @backingInt(e)),
    };
    defer _ = linux.close(volume);
    const rdonly = 0x1;
    const nosuid = 0x2;
    const nodev = 0x4;
    const idmap = 0x00100000;
    const open_tree_clone = 1;
    const move_mount_f_empty_path = 0x4;
    const move_mount_t_empty_path = 0x40;
    // The volume, read-only (and idmapped through `volume_ns`), at `lower`.
    const lower_tree = linux.syscall3(
        .open_tree,
        std.math.cast(usize, volume) orelse unreachable,
        @intFromPtr(""),
        open_tree_clone | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
    );
    check(about(arena, "clone the cache volume for", at), lower_tree);
    var lower_attr: MountAttr = .{ .set = rdonly | nosuid | nodev };
    if (volume_ns) |ns| {
        lower_attr.set |= idmap;
        lower_attr.userns_fd = std.math.cast(u64, ns) orelse 0;
    }
    check(about(arena, "set up the cache volume for", at), linux.syscall5(.mount_setattr, lower_tree, @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&lower_attr), @sizeOf(MountAttr)));
    const lower_at = stagingDir(arena, lower, at);
    check(about(arena, "stage the cache volume for", at), linux.syscall5(.move_mount, lower_tree, @intFromPtr(""), std.math.cast(usize, lower_at) orelse unreachable, @intFromPtr(""), move_mount_f_empty_path | move_mount_t_empty_path));
    _ = linux.close(lower_at);
    _ = linux.close(std.math.cast(linux.fd_t, lower_tree) orelse -1);
    // The job's upper: idmapped on a root runner, else used where it is.
    const upper_dir = if (volume_ns != null) up: {
        const ns = mappedRanges(&.{
            .{ .inside = spec.volume_id_base, .outside = spec.id_base, .count = spec.id_count },
            .{ .inside = no_owner, .outside = 0, .count = 1 },
        }, &.{
            .{ .inside = spec.volume_id_base, .outside = spec.id_base, .count = spec.id_count },
            .{ .inside = no_owner, .outside = 0, .count = 1 },
        });
        defer _ = linux.close(ns);
        idmapMount(arena, bd.overlay, upper, ns, false, false);
        break :up upper;
    } else bd.overlay;
    const work = std.fmt.allocPrint(arena, "{s}/work", .{upper_dir}) catch oom();
    const opts = std.fmt.allocPrint(arena, "lowerdir={s},upperdir={s}/upper,workdir={s}{s}", .{
        lower,
        upper_dir,
        work,
        overlayFeatures(spec.userns != .mapped),
    }) catch oom();
    _ = linux.mkdir(z(arena, merged), 0o755);
    mountVolatile(arena, about(arena, "mount the cache volume's overlay for", at), merged, work, opts);
    // Cloned from where it was staged, nosuid and nodev, and moved into place.
    const merged_at = stagingDir(arena, merged, at);
    defer _ = linux.close(merged_at);
    const tree = linux.syscall3(
        .open_tree,
        std.math.cast(usize, merged_at) orelse unreachable,
        @intFromPtr(""),
        open_tree_clone | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
    );
    check(about(arena, "clone the cache volume's overlay for", at), tree);
    defer _ = linux.close(std.math.cast(linux.fd_t, tree) orelse -1);
    var attr: MountAttr = .{ .set = nosuid | nodev };
    if (bd.read_only) attr.set |= rdonly;
    check(about(arena, "set up the cache volume's overlay for", at), linux.syscall5(.mount_setattr, tree, @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attr), @sizeOf(MountAttr)));
    const target = ownTarget(arena, root, at);
    defer _ = linux.close(target);
    check(about(arena, "mount the cache volume at", at), linux.syscall5(
        .move_mount,
        tree,
        @intFromPtr(""),
        std.math.cast(usize, target) orelse unreachable,
        @intFromPtr(""),
        move_mount_f_empty_path | move_mount_t_empty_path,
    ));
}

/// The directory `name` in the job's directory (the helper's working directory), made if missing
/// and opened as a path, for `overlayVolumeIn` to stage a mount there.
fn stagingDir(arena: Allocator, name: []const u8, at: []const u8) linux.fd_t {
    _ = linux.mkdir(z(arena, name), 0o755);
    const rc = linux.open(z(arena, name), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    check(about(arena, "stage the cache volume for", at), rc);
    return std.math.cast(linux.fd_t, rc) orelse fatal(about(arena, "stage the cache volume for", at), @as(u32, 9));
}

/// A host directory at `bd.at` (`Bind.host_path`): `bd.host`, canonical and allowed by the
/// operator (`host_paths.zig`), opened from `/` with no symlink followed at all (`openHostPath`),
/// so a link put in its path since the runner checked it fails the step instead of reaching
/// outside the allowed directory, and on a mount that is `nosuid` and `nodev` on the host (else a
/// setuid file the job left there would be one for the host's users). Cloned alone (no mount below
/// it comes along), nosuid and nodev, read-only when `read_only`, set in one `mount_setattr` and
/// moved into place in the step's mount namespace only, at a target found through no other mount
/// (`ownTarget`). On a root runner it is idmapped through `userns` as a cache volume is: files
/// owned on disk by the volumes' range are the job's own ids, any other id (the host's users, root
/// included) is nobody to the job, so a job can never make a file a host user owns. A filesystem
/// that cannot be idmapped (the kernel refuses with EINVAL, as for NFS) fails the step, unless the
/// operator allowed it (`unmapped_ok`): then it is mounted with the host's ids as they are, what
/// the job writes is owned by its slot's ids, and host ids are nobody all the same.
fn bindHostIn(arena: Allocator, root: linux.fd_t, bd: Spec.Bind, userns: ?linux.fd_t) void {
    const at = bd.at;
    const dir = switch (openHostPath(arena, bd.host)) {
        .fd => |fd| fd,
        .err => |e| fatal(about(arena, "open the host path (no symlink followed) for", at), @backingInt(e)),
    };
    defer _ = linux.close(dir);
    if (!host_paths.safeMountFd(dir)) refused(arena, "the host path for {s} is on a mount without " ++
        "nosuid and nodev on the host; the operator must mount it so ({s})", .{ at, host_paths.setting });
    const open_tree_clone = 1;
    const tree = linux.syscall3(
        .open_tree,
        std.math.cast(usize, dir) orelse unreachable,
        @intFromPtr(""),
        open_tree_clone | linux.AT.EMPTY_PATH | linux.SOCK.CLOEXEC,
    );
    check(about(arena, "clone the host path for", at), tree);
    const tree_fd = std.math.cast(linux.fd_t, tree) orelse fatal(about(arena, "clone the host path for", at), @as(u32, 9));
    defer _ = linux.close(tree_fd);
    const rdonly = 0x1;
    const nosuid = 0x2;
    const nodev = 0x4;
    const idmap = 0x00100000;
    var attr: MountAttr = .{ .set = nosuid | nodev };
    if (bd.read_only) attr.set |= rdonly;
    var set_rc: usize = 0;
    if (userns) |ns| {
        var mapped = attr;
        mapped.set |= idmap;
        mapped.userns_fd = std.math.cast(u64, ns) orelse 0;
        set_rc = linux.syscall5(.mount_setattr, tree, @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&mapped), @sizeOf(MountAttr));
        if (linux.errno(set_rc) == .INVAL and !bd.unmapped_ok) refused(arena, "the host path for " ++
            "{s} is on a filesystem the kernel cannot idmap, so the job's ids would be its " ++
            "slot's on the host; {s}=true allows that", .{ at, host_paths.unmapped_setting });
    }
    if (userns == null or linux.errno(set_rc) == .INVAL)
        set_rc = linux.syscall5(.mount_setattr, tree, @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attr), @sizeOf(MountAttr));
    check(about(arena, "set up the host path for", at), set_rc);
    const target = ownTarget(arena, root, at);
    defer _ = linux.close(target);
    const move_mount_f_empty_path = 0x4;
    const move_mount_t_empty_path = 0x40;
    check(about(arena, "mount the host path at", at), linux.syscall5(
        .move_mount,
        tree,
        @intFromPtr(""),
        std.math.cast(usize, target) orelse unreachable,
        @intFromPtr(""),
        move_mount_f_empty_path | move_mount_t_empty_path,
    ));
}

/// The host directory `host` (canonical), opened from `/` with no symlink followed: a link put
/// anywhere in its path since it was checked fails the open (ELOOP).
fn openHostPath(arena: Allocator, host: []const u8) union(enum) { fd: linux.fd_t, err: linux.E } {
    std.debug.assert(host.len > 1 and host[0] == '/');
    const slash_rc = linux.open("/", .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(slash_rc) != .SUCCESS) return .{ .err = linux.errno(slash_rc) };
    const slash = std.math.cast(linux.fd_t, slash_rc) orelse return .{ .err = .BADF };
    defer _ = linux.close(slash);
    return switch (openIn(slash, z(arena, host[1..]), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true }, 0, resolve_no_symlinks)) {
        .fd => |fd| .{ .fd = fd },
        .err => |e| .{ .err = e },
    };
}

/// The mount point `at` of a cache volume or a host path, found through no other mount: one that
/// lies inside another bind, as written or through a symlink of the image's, fails the step
/// (a volume inside another is refused when the job starts, `container_options.volumes`; this
/// catches what a link makes of a path).
fn ownTarget(arena: Allocator, root: linux.fd_t, at: []const u8) linux.fd_t {
    const rel = z(arena, std.mem.trimStart(u8, at, "/"));
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true };
    return switch (openIn(root, rel, flags, 0, resolve_no_xdev)) {
        .fd => |f| f,
        .err => |e| if (e == .XDEV) refused(arena, "the volume at {s} lies inside another " ++
            "mount of the job (a volume, a host path or the runner's, perhaps through a symlink " ++
            "of the image's); a volume may not be inside another", .{at}) else fatal(about(arena, "find", at), @backingInt(e)),
    };
}

/// Ends the helper with `fmt`, a refusal the step's log shows as it is (not an errno).
fn refused(arena: Allocator, comptime fmt: []const u8, args: anytype) noreturn {
    const msg = std.fmt.allocPrint(arena, "native step: " ++ fmt ++ "\n", args) catch "native step: refused\n";
    _ = linux.write(2, msg.ptr, msg.len);
    linux.exit_group(125);
}

/// The directory `path` in the overlay, its missing parts made (mode 0755) inside it, each one
/// made owned by host id `owner` when given (the job's root on a root runner, which the helper,
/// still the host's root here, is not).
/// No mount is crossed on the way (`bindAll` makes them all before the first bind, so none is
/// there to cross), and none could take the helper to a host directory.
fn makeDirsIn(arena: Allocator, root: linux.fd_t, path: []const u8, owner: ?u32) void {
    const rel = std.mem.trim(u8, path, "/");
    var i: usize = 0;
    while (i <= rel.len) {
        const end = std.mem.indexOfScalarPos(u8, rel, i, '/') orelse rel.len;
        const parent = dirResolved(arena, root, rel[0..i], resolve_no_xdev) orelse return;
        defer _ = linux.close(parent);
        const name = z(arena, rel[i..end]);
        if (linux.errno(linux.mkdirat(parent, name, 0o755)) == .SUCCESS) if (owner) |o| {
            _ = linux.fchownat(parent, name, o, o, linux.AT.SYMLINK_NOFOLLOW);
        };
        i = end + 1;
    }
}

/// What GitHub's runner gives a job's processes (`ProcessInvoker.cs`, `WriteProcessOomScoreAdj`),
/// and the env name that sets another (-1000 to 1000, else this): a machine-wide OOM then
/// prefers the job's processes to the runner's.
const default_oom_score_adj: i32 = 500;
pub const oom_score_adj_env = "PIPELINE_JOB_OOMSCOREADJ";

/// The `oom_score_adj` for a step with `env`, never below `current`: lowering one needs
/// CAP_SYS_RESOURCE, which a root runner's helper has and a workflow must not borrow to make its
/// processes the last the kernel kills.
fn pickOomScoreAdj(env: []const []const u8, current: i32) i32 {
    var want = default_oom_score_adj;
    for (env) |e| if (std.mem.startsWith(u8, e, oom_score_adj_env ++ "=")) {
        const text = std.mem.trim(u8, e[oom_score_adj_env.len + 1 ..], " ");
        const v = std.fmt.parseInt(i32, text, 10) catch default_oom_score_adj;
        want = if (v >= -1000 and v <= 1000) v else default_oom_score_adj;
    };
    return @max(want, current);
}

/// This helper's `oom_score_adj`, raised for what it forks and then back to the runner's. A sandbox
/// that is kept ends with its helper or its PID 1, and either may be the largest process left just
/// after the kernel killed one that ran out: until that one's memory is freed the kernel may kill
/// another, which must be a step's. (PID 1's is set by the runner: `Backend.keepSandbox`.)
const OomScore = struct {
    fd: linux.fd_t,
    was: i32,

    /// Best effort, as `setOomScoreAdj`.
    fn open() OomScore {
        const none: OomScore = .{ .fd = -1, .was = 0 };
        const rc = linux.open("/proc/self/oom_score_adj", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return none;
        const fd = std.math.cast(linux.fd_t, rc) orelse return none;
        var buf: [16]u8 = undefined;
        const n = linux.pread(fd, &buf, buf.len, 0);
        if (linux.errno(n) != .SUCCESS) return none;
        return .{ .fd = fd, .was = std.fmt.parseInt(i32, std.mem.trim(u8, buf[0..n], " \n"), 10) catch return none };
    }

    /// In the job's user namespace, where neither this nor `restore` needs a privilege: the kernel
    /// lets a process go back down to what it was given.
    fn raise(o: OomScore, env: []const []const u8) void {
        o.set(pickOomScoreAdj(env, o.was));
    }

    fn restore(o: OomScore) void {
        o.set(o.was);
    }

    fn set(o: OomScore, value: i32) void {
        if (o.fd < 0) return;
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{value}) catch return;
        _ = linux.pwrite(o.fd, text.ptr, text.len, 0);
    }
};

/// Sets this process's `oom_score_adj`, which its children inherit across fork and exec, in or
/// out of a namespace. Raising a value needs no privilege, and neither seccomp (installed later,
/// in the step's init) nor no_new_privs touches a write to /proc. Best effort: it never fails a
/// step.
fn setOomScoreAdj(env: []const []const u8) void {
    const path = "/proc/self/oom_score_adj";
    var buf: [16]u8 = undefined;
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const n = linux.pread(fd, &buf, buf.len, 0);
    if (linux.errno(n) != .SUCCESS) return;
    const current = std.fmt.parseInt(i32, std.mem.trim(u8, buf[0..n], " \n"), 10) catch return;
    const text = std.fmt.bufPrint(&buf, "{d}", .{pickOomScoreAdj(env, current)}) catch return;
    _ = linux.pwrite(fd, text.ptr, text.len, 0);
}

/// Moves the helper into the job's cgroup: `0` written to its `cgroup.procs`.
pub fn joinCgroup(arena: Allocator, dir: []const u8) void {
    const path = z(arena, std.fmt.allocPrint(arena, "{s}/cgroup.procs", .{dir}) catch oom());
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    check("open the job's cgroup", fd);
    defer _ = linux.close(@intCast(fd));
    check("join the job's cgroup", linux.write(@intCast(fd), "0", 1));
}

fn makePrivate() void {
    check("make / private", linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0));
}

/// Overlay's options: `lowerdir=` every lower layer, top first, then this step's upper and the
/// work directory; `userxattr` in a user namespace, where unprivileged overlay keeps its own
/// metadata in `user.` xattrs (Linux 5.11). Zero-terminated, for `mount`.
fn overlayOptions(
    arena: Allocator,
    spec: Spec,
    lowers: []const []const u8,
    userxattr: bool,
) [:0]const u8 {
    var opts: std.ArrayList(u8) = .empty;
    opts.appendSlice(arena, "lowerdir=") catch oom();
    for (lowers, 0..) |l, i| {
        if (i > 0) opts.append(arena, ':') catch oom();
        opts.appendSlice(arena, l) catch oom();
    }
    opts.print(arena, ",upperdir={s},workdir={s}", .{ spec.upper, spec.work }) catch oom();
    opts.appendSlice(arena, overlayFeatures(userxattr)) catch oom();
    return opts.toOwnedSliceSentinel(arena, 0) catch oom();
}

/// No redirects and no metacopy, whatever the host's kernel defaults to: `Merged` follows neither,
/// and a layer with either fails a `hashFiles()`. `userxattr` already turns both off (a redirect
/// is `nofollow`) and refuses `redirect_dir=off` beside it, so asking there fails the mount.
fn overlayFeatures(userxattr: bool) []const u8 {
    return if (userxattr) ",userxattr" else ",redirect_dir=off,metacopy=off";
}

fn mountOverlay(arena: Allocator, spec: Spec, lowers: []const []const u8, userxattr: bool) void {
    mountVolatile(arena, "mount the overlay", spec.merged, spec.work, overlayOptions(arena, spec, lowers, userxattr));
}

/// An overlay at `merged` with `opts`, `volatile` (Linux 5.10): never synced to its upper's
/// filesystem, which otherwise its unmount does, whole (`sync_filesystem` of the upper's
/// superblock), at every step's end: a step then waited for every other write to that disk, a
/// tool cache being filled by another job, 5.7 s a step on a laptop's NVMe under one writer. What
/// must outlive a crash is synced on its own, before the rename that names it: a layer
/// (`Store.publish`), a rootfs or image (`oci.Store.ensure`), a seed (`volumes.adoptSeed`). An upper is never mounted again after a crash (a dead runner's job directory is swept), and
/// `volatile`'s mark in the work directory, which would refuse the next step's mount on it, is
/// removed first. A kernel without it gets the overlay as before.
fn mountVolatile(arena: Allocator, what: []const u8, merged: []const u8, work: []const u8, opts: []const u8) void {
    const mark = std.fmt.allocPrintSentinel(arena, "{s}/work/incompat/volatile", .{work}, 0) catch oom();
    // The mark: a directory holding one file, `dirty`.
    _ = linux.unlink(z(arena, std.fmt.allocPrint(arena, "{s}/dirty", .{mark}) catch oom()));
    _ = linux.rmdir(mark);
    _ = linux.rmdir(z(arena, std.fs.path.dirname(mark).?));
    const with = std.fmt.allocPrintSentinel(arena, "{s},volatile", .{opts}, 0) catch oom();
    const rc = linux.mount("overlay", z(arena, merged), "overlay", 0, @intFromPtr(with.ptr));
    if (linux.errno(rc) == .INVAL) {
        check(what, linux.mount("overlay", z(arena, merged), "overlay", 0, @intFromPtr(z(arena, opts))));
        return;
    }
    check(what, rc);
}

/// A service's own network namespace (`Spec.service_net`), made from the job's, which the helper
/// is in.
fn serviceNetwork(arena: Allocator, spec: Spec) void {
    const n = spec.service_net orelse return;
    if (net.serviceUp(arena, n)) |what| refused(arena, "making the service's own network: {s} failed", .{what});
}

/// Joins the job's network namespace (its file, bind-mounted by `netUp`).
fn joinNetns(arena: Allocator, path: []const u8) void {
    const fd = linux.open(z(arena, path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    check("open the job's network namespace", fd);
    defer _ = linux.close(@intCast(fd));
    check("enter the job's network namespace", linux.setns(@intCast(fd), linux.CLONE.NEWNET));
}

/// A user namespace with host ids `base` to `base + count - 1` as `inside` onwards (0 for the
/// job's own): made by a child, since only a process outside it may map more than its own id,
/// and kept by its file descriptor once the child is gone.
fn mappedUserns(inside: u32, base: u32, count: u32) linux.fd_t {
    const one = [_]Range{.{ .inside = inside, .outside = base, .count = count }};
    return mappedRanges(&one, &one);
}

const Range = struct { inside: u32, outside: u32, count: u32 };

/// The job's ids, 0 to `id_count` - 1 as `id_base` onwards, and a user or group past them
/// (`docker run -u 1001000`) as `high_id`: a second line in the map, so the kernel lets the
/// step's setuid to it (EINVAL for an id the map does not hold).
fn jobUserns(spec: Spec) linux.fd_t {
    const job: Range = .{ .inside = 0, .outside = spec.id_base, .count = spec.id_count };
    const h = spec.high_id orelse return mappedUserns(0, spec.id_base, spec.id_count);
    const uids = [_]Range{ job, .{ .inside = spec.uid, .outside = h, .count = 1 } };
    const gids = [_]Range{ job, .{ .inside = spec.gid, .outside = h, .count = 1 } };
    const past_uid: usize = if (spec.uid >= spec.id_count) 2 else 1;
    const past_gid: usize = if (spec.gid >= spec.id_count) 2 else 1;
    return mappedRanges(uids[0..past_uid], gids[0..past_gid]);
}

/// `mappedUserns` with several ranges, for the uids and for the gids.
fn mappedRanges(uids: []const Range, gids: []const Range) linux.fd_t {
    var ready: [2]linux.fd_t = undefined;
    var hold: [2]linux.fd_t = undefined;
    check("make a pipe", linux.pipe2(&ready, .{ .CLOEXEC = true }));
    check("make a pipe", linux.pipe2(&hold, .{ .CLOEXEC = true }));
    const pid = linux.fork();
    check("fork", pid);
    if (pid == 0) {
        _ = linux.close(hold[1]);
        if (linux.errno(linux.unshare(linux.CLONE.NEWUSER)) != .SUCCESS) linux.exit_group(1);
        _ = linux.write(ready[1], "u", 1);
        var c: [1]u8 = undefined;
        _ = linux.read(hold[0], &c, 1);
        linux.exit_group(0);
    }
    _ = linux.close(ready[1]);
    _ = linux.close(hold[0]);
    var c: [1]u8 = undefined;
    if (linux.read(ready[0], &c, 1) != 1) fatal("make the job's user namespace", @as(u32, 0));
    var buf: [128]u8 = undefined;
    const maps = [_]struct { []const u8, []const Range }{ .{ "uid_map", uids }, .{ "gid_map", gids } };
    for (maps) |m| {
        const path = std.fmt.bufPrintSentinel(&buf, "/proc/{d}/{s}", .{ pid, m[0] }, 0) catch
            unreachable;
        // All the lines in one write, as the kernel takes a map.
        var lines: [swap_ranges * 40]u8 = undefined;
        var w: std.Io.Writer = .fixed(&lines);
        for (m[1]) |r| w.print("{d} {d} {d}\n", .{ r.inside, r.outside, r.count }) catch unreachable;
        writeProc(path, w.buffered());
    }
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{d}/ns/user", .{pid}, 0) catch unreachable;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    check("open the job's user namespace", fd);
    _ = linux.close(hold[1]);
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    return @intCast(fd);
}

/// The most ranges `swapRanges` makes.
const swap_ranges = 6;

/// An id on disk that nothing owns (the last valid one): where `swapRanges` has the host's root.
///
/// Files owned by it show as the host's root through the slot's view (`X`), the mount `swapRanges`
/// builds with `host_root`. That stays harmless only while `X` is mounted `nosuid` and `nodev`
/// (`idmapMount` does): a setuid file there would be root's, and only `nosuid` has the kernel
/// ignore the bit. Never mount `X` without them.
const no_owner: u32 = std.math.maxInt(u32) - 1;

/// The ranges that map ids `inside + n` to `outside + n` for `n` below `count`, but `a` to `b`
/// and `b` to `a`: the ids of the job's user and of the step's user exchanged. With `host_root`,
/// the id nothing owns (`no_owner`) is the host's root (outside id 0), as overlay needs to make
/// its own work directory in an idmapped upper: the mounter's id must map.
fn swapRanges(inside: u32, outside: u32, count: u32, a: u32, b: u32, host_root: bool, out: *[swap_ranges]Range) []const Range {
    std.debug.assert(a < count and b < count);
    var n: usize = 0;
    if (a == b) {
        out[0] = .{ .inside = inside, .outside = outside, .count = count };
        n = 1;
        if (host_root) {
            out[1] = .{ .inside = no_owner, .outside = 0, .count = 1 };
            n = 2;
        }
        return out[0..n];
    }
    const lo = @min(a, b);
    const hi = @max(a, b);
    // {first id, where it goes, how many}: below lo, lo, between, hi, above.
    const parts = [_][3]u32{
        .{ 0, 0, lo },
        .{ lo, hi, 1 },
        .{ lo + 1, lo + 1, hi - lo - 1 },
        .{ hi, lo, 1 },
        .{ hi + 1, hi + 1, count - hi - 1 },
    };
    for (parts) |p| {
        if (p[2] == 0) continue;
        out[n] = .{ .inside = inside + p[0], .outside = outside + p[1], .count = p[2] };
        n += 1;
    }
    if (host_root) {
        out[n] = .{ .inside = no_owner, .outside = 0, .count = 1 };
        n += 1;
    }
    return out[0..n];
}

test "native.sandbox: a kept sandbox's PID 1 and its helper never differ on whether it stays" {
    for ([_]bool{ true, false }) |helper_first| {
        var report: [2]linux.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &report)));
        defer for (report) |fd| {
            _ = linux.close(fd);
        };
        var step: KeptStep = .{ .pid = 0, .output = -1, .pid1 = report[0], .warning = .init(null) };
        const said = if (helper_first) step.stay() else null;
        const told = toldToStay(report[1]);
        try std.testing.expectEqual(helper_first, told);
        try std.testing.expectEqual(told, said orelse step.stay());
    }
}

test "a step stopped before it joined its cgroup is killed, and its output, held open, ends" {
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CLOEXEC = true };
    const devnull = checked("open /dev/null", linux.open("/dev/null", flags, 0));
    defer _ = linux.close(devnull);
    var output: [2]linux.fd_t = undefined;
    check("make a pipe", linux.pipe2(&output, .{ .CLOEXEC = true }));
    defer _ = linux.close(output[1]);
    const pid = checked("fork", linux.fork());
    if (pid == 0) {
        _ = linux.nanosleep(&.{ .sec = 20, .nsec = 0 }, null);
        linux.exit_group(0);
    }
    var step: KeptStep = .{
        .pid = pid,
        .output = output[0],
        .cgroup = .{ .procs = -1, .end = devnull },
        .warning = .init(null),
    };
    try std.testing.expectEqual(@as(u8, 128 + 9), codeOf(step.supervise(&.{0})));
    try std.testing.expectEqual(@as(linux.fd_t, -1), step.output);
}

test "a signal waits for a step's own PID 1 to handle it, and goes on once it does" {
    // Memcheck installs its own handler for every signal, so /proc/<pid>/status shows USR2 as
    // caught before the test has: what `handles` reads cannot be told apart from the test's own.
    if (std.valgrind.runningOnValgrind() != 0) return error.SkipZigTest;
    // The test process stands for PID 1, and USR2 for the signal: unhandled, then handled.
    const me = linux.getpid();
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    const catch_it: linux.Sigaction = .{
        .handler = .{ .handler = struct {
            fn f(_: linux.SIG) callconv(.c) void {}
        }.f },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    defer _ = linux.sigaction(.USR2, &dfl, null);
    try std.testing.expect(!Warning.handles(me, .USR2));
    var w: Warning = .{ .pid1 = me, .held = .USR2, .started = true };
    w.tendHeld();
    try std.testing.expect(w.held != null);
    try std.testing.expect(w.busy());
    _ = linux.sigaction(.USR2, &catch_it, null);
    try std.testing.expect(Warning.handles(me, .USR2));
    w.tendHeld();
    try std.testing.expect(w.held == null);
}

test "a container's own stop signal is for its PID 1 alone, and a step has none" {
    var w: Warning = .{ .pid1 = std.math.maxInt(linux.pid_t) };
    try std.testing.expect(w.take(@backingInt(linux.SIG.QUIT)));
    try std.testing.expect(w.sender == null and w.pending == null);
    for ([_]u8{ 0, 65, 's' }) |byte| try std.testing.expect(!w.take(byte));
    var step: Warning = .{ .pid1 = null };
    try std.testing.expect(!step.take(@backingInt(linux.SIG.QUIT)));
}

test "a signal is held for PID 1 until it has exec'd the step's program" {
    // The test process is the helper's own forked child before its exec: same executable, same comm.
    var w: Warning = .init(linux.getpid());
    try std.testing.expectEqual(@as(?bool, false), w.exeDiffers(linux.getpid()));
    try std.testing.expectEqual(@as(?bool, false), w.commDiffers(linux.getpid()));
    w.held = .USR2;
    w.tendHeld();
    try std.testing.expect(w.held != null and !w.started);
    // A child that exec'd `sleep`: its handlers are its own, and it has none for the signal, so as
    // before the signal stays held; once exec'd, the decision is the handler's alone.
    const pid = linux.fork();
    try std.testing.expect(linux.errno(pid) == .SUCCESS);
    if (pid == 0) {
        const argv = [_:null]?[*:0]const u8{ "sleep", "5" };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve("/bin/sleep", &argv, &envp);
        linux.exit_group(127);
    }
    const child = std.math.cast(linux.pid_t, pid).?;
    defer {
        _ = linux.kill(child, .KILL);
        var status: i32 = 0;
        _ = linux.waitpid(child, &status, 0);
    }
    // The fork's child shows the test binary until its exec lands.
    var tries: usize = 0;
    while (!(w.exeDiffers(child) orelse false) or !(w.commDiffers(child) orelse false)) : (tries += 1) {
        try std.testing.expect(tries < 6000);
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    var v: Warning = .init(child);
    v.own_exe_len = w.own_exe_len;
    v.own_exe = w.own_exe;
    v.own_comm_len = w.own_comm_len;
    v.own_comm = w.own_comm;
    v.held = .USR2;
    v.tendHeld();
    try std.testing.expect(v.started and v.held != null and !v.unverified_said);
}

test "PID 1's exec is told by its executable, else by its comm, else taken as done and said" {
    try std.testing.expectEqual(@as(?bool, true), Warning.decide(true, false));
    try std.testing.expectEqual(@as(?bool, false), Warning.decide(false, true));
    // The link of a PID 1 that is not dumpable cannot be read: its comm decides.
    try std.testing.expectEqual(@as(?bool, true), Warning.decide(null, true));
    try std.testing.expectEqual(@as(?bool, false), Warning.decide(null, false));
    try std.testing.expectEqual(@as(?bool, null), Warning.decide(null, null));
    // A PID that is gone: neither can be read, so it counts as exec'd, and the line is said once.
    var w: Warning = .init(linux.getpid());
    try std.testing.expectEqual(@as(?bool, null), w.exeDiffers(0x7ffffff0));
    try std.testing.expectEqual(@as(?bool, null), w.commDiffers(0x7ffffff0));
    try std.testing.expect(w.execed(0x7ffffff0));
    try std.testing.expect(w.unverified_said);
    var buf: [96]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, Warning.unverifiedLine(&buf), "warn: kind=sigint_hold_unverified "));
}

test "swapRanges exchanges two ids and keeps the rest" {
    var out: [swap_ranges]Range = undefined;
    const r = swapRanges(100, 1000, 65536, 1001, 1500, false, &out);
    try std.testing.expectEqual(@as(usize, 5), r.len);
    var covered: u64 = 0;
    for (r) |x| covered += x.count;
    try std.testing.expectEqual(@as(u64, 65536), covered);
    // 1001 (inside 1101) goes to 1000 + 1500; 1500 (inside 1600) to 1000 + 1001.
    try std.testing.expectEqual(Range{ .inside = 1101, .outside = 2500, .count = 1 }, r[1]);
    try std.testing.expectEqual(Range{ .inside = 1600, .outside = 2001, .count = 1 }, r[3]);
    // Ids at the ends.
    const s = swapRanges(0, 0, 65536, 65535, 0, false, &out);
    try std.testing.expectEqual(@as(usize, 3), s.len);
    try std.testing.expectEqual(Range{ .inside = 0, .outside = 65535, .count = 1 }, s[0]);
    try std.testing.expectEqual(Range{ .inside = 1, .outside = 1, .count = 65534 }, s[1]);
    try std.testing.expectEqual(Range{ .inside = 65535, .outside = 0, .count = 1 }, s[2]);
    // The host's root is one more range, past the job's.
    const rooted = swapRanges(0, 0, 65536, 1, 2, true, &out);
    try std.testing.expectEqual(Range{ .inside = no_owner, .outside = 0, .count = 1 }, rooted[rooted.len - 1]);
    // One id twice is the identity.
    const same = swapRanges(0, 0, 65536, 7, 7, false, &out);
    var total: u64 = 0;
    for (same) |x| {
        try std.testing.expectEqual(x.inside, x.outside);
        total += x.count;
    }
    try std.testing.expectEqual(@as(u64, 65536), total);
}

/// Where the job's directory is mounted idmapped, in the job's directory (`jobView`).
const job_view_dir = "X";

/// The overlay's work directory for it, in the job's directory: the job's own (`Spec.work`) is the
/// host root's, which the job's ids do not include, and an overlay cannot clean up or make its
/// work directory through ids it has no map for. Its root is the slot's root.
const job_view_work = "VW";

const JobView = struct { canonical: linux.fd_t, slot: linux.fd_t };

/// The directory `name` in `dir`, made if missing and given to `id` (user and group): never by
/// path, which a link in its place would send to its target as host root would chown it. Made
/// with `mkdirat` (it may exist: `EEXIST`), opened `O_NOFOLLOW | O_DIRECTORY` (a link or a file
/// there fails) and given by its descriptor. Errno zero (`SUCCESS`) when it is done.
fn ownedDirAt(dir: linux.fd_t, name: [*:0]const u8, id: u32) linux.E {
    const made = linux.errno(linux.mkdirat(dir, name, 0o755));
    if (made != .SUCCESS and made != .EXIST) return made;
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const rc = linux.openat(dir, name, flags, 0);
    if (linux.errno(rc) != .SUCCESS) return linux.errno(rc);
    const fd = std.math.cast(linux.fd_t, rc) orelse return .BADF;
    defer _ = linux.close(fd);
    return linux.errno(linux.fchown(fd, id, id));
}

test "ownedDirAt makes a directory and refuses a link or a file in its place" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir: linux.fd_t = tmp.dir.handle;
    const me = linux.getuid();
    try std.testing.expectEqual(linux.E.SUCCESS, ownedDirAt(dir, "VW", me));
    // Again: it exists.
    try std.testing.expectEqual(linux.E.SUCCESS, ownedDirAt(dir, "VW", me));
    // A link, to a directory that is there or to none: not followed.
    try tmp.dir.createDir(std.testing.io, "target", .default_dir);
    try tmp.dir.symLink(std.testing.io, "target", "LINK", .{});
    try std.testing.expect(ownedDirAt(dir, "LINK", me) != .SUCCESS);
    try tmp.dir.symLink(std.testing.io, "/nonexistent/elsewhere", "DANGLING", .{});
    try std.testing.expect(ownedDirAt(dir, "DANGLING", me) != .SUCCESS);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "FILE", .data = "x" });
    try std.testing.expect(ownedDirAt(dir, "FILE", me) != .SUCCESS);
}

/// The job's user namespace with the job's user and the image's `USER` exchanged
/// (`Container.Owner`), for a container over a kept sandbox's files (`bindKept`): its overlay is
/// mounted already, so the exchange is in the container's own ids, and in how its image is seen,
/// rather than in the job's layers (`jobView`). What the job's user owns is the image's user's.
fn swappedUserns(spec: Spec, o: Spec.Container.Owner) linux.fd_t {
    const count = spec.id_count;
    if (o.uid >= count or o.gid >= count or o.job_uid >= count or o.job_gid >= count)
        fatal("find the image's user among the job's ids", @as(u32, 22));
    var u: [swap_ranges]Range = undefined;
    var g: [swap_ranges]Range = undefined;
    return mappedRanges(
        swapRanges(0, spec.id_base, count, o.job_uid, o.uid, false, &u),
        swapRanges(0, spec.id_base, count, o.job_gid, o.gid, false, &g),
    );
}

/// What root owns under `path` in `job` and was made or changed since `began`, given to `uid`:`gid`:
/// a Docker action's files, for the steps after it, as `docker_action.ownShared` gives them where
/// the action has a layer of its own. Through no symlink and into no other mount. Depth first, so
/// only one directory a level is open, however many a directory has.
fn giveChanged(arena: Allocator, job: linux.fd_t, path: []const u8, began: linux.timespec, uid: u32, gid: u32) void {
    const Level = struct { dir: linux.fd_t, buf: *align(8) [8 * 1024]u8, off: usize = 0, len: usize = 0 };
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    const at = dirIn(arena, job, path) orelse return;
    defer _ = linux.close(at);
    giveOne(at, "", began, uid, gid);
    var levels: std.ArrayList(Level) = .empty;
    // The buffers of the levels left, for the next ones as deep.
    var spare: std.ArrayList(*align(8) [8 * 1024]u8) = .empty;
    var next: ?linux.fd_t = switch (openIn(at, ".", flags, 0, resolve_no_xdev)) {
        .fd => |fd| fd,
        .err => return,
    };
    while (true) {
        if (next) |dir| {
            const buf = spare.pop() orelse &(arena.alignedAlloc([8 * 1024]u8, .@"8", 1) catch oom())[0];
            levels.append(arena, .{ .dir = dir, .buf = buf }) catch oom();
            next = null;
        }
        if (levels.items.len == 0) return;
        const level = &levels.items[levels.items.len - 1];
        if (level.off >= level.len) {
            const n = linux.getdents64(level.dir, level.buf, level.buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) {
                _ = linux.close(level.dir);
                spare.append(arena, level.buf) catch oom();
                _ = levels.pop();
                continue;
            }
            level.off = 0;
            level.len = n;
        }
        const entry = level.buf[level.off..level.len];
        const kind = entry[@offsetOf(linux.dirent64, "type")];
        const text = std.mem.sliceTo(entry[@offsetOf(linux.dirent64, "name")..], 0);
        const name = z(arena, text);
        level.off += std.mem.readInt(u16, entry[@offsetOf(linux.dirent64, "reclen")..][0..2], .native);
        if (std.mem.eql(u8, text, ".") or std.mem.eql(u8, text, "..")) continue;
        giveOne(level.dir, name, began, uid, gid);
        if (kind == linux.DT.DIR) switch (openIn(level.dir, name, flags, 0, resolve_no_xdev)) {
            .fd => |fd| next = fd,
            .err => {},
        };
    }
}

fn giveOne(dir: linux.fd_t, name: [*:0]const u8, began: linux.timespec, uid: u32, gid: u32) void {
    var st: linux.Statx = undefined;
    const at = linux.AT.SYMLINK_NOFOLLOW | linux.AT.EMPTY_PATH;
    if (linux.errno(linux.statx(dir, name, at, .{ .UID = true, .CTIME = true, .MODE = true }, &st)) != .SUCCESS) return;
    if (st.uid != 0) return;
    if (st.ctime.sec < began.sec or (st.ctime.sec == began.sec and st.ctime.nsec < began.nsec)) return;
    _ = linux.fchownat(dir, name, uid, gid, at);
}

/// The job's directory seen with the job's user's ids and the step's user's exchanged
/// (`Container.Owner`), at `job_view_dir`, writable: the job's overlay is mounted from it (its
/// upper and work directory, and the layers with the slot's host ids), and a Docker action's
/// shares come out of that overlay. The layers with the canonical ids get the same exchange
/// through the user namespace returned as `canonical`, and `slot` is the directory's; the caller
/// closes both. Overlay takes idmapped layers, the upper and the work directory among them, from
/// Linux 5.19; an overlay cannot itself be idmapped, so its layers are.
fn jobView(arena: Allocator, spec: Spec, o: Spec.Container.Owner) JobView {
    var u: [swap_ranges]Range = undefined;
    var g: [swap_ranges]Range = undefined;
    const count = spec.id_count;
    if (o.uid >= count or o.gid >= count or o.job_uid >= count or o.job_gid >= count)
        fatal("find the image's user among the job's ids", @as(u32, 22));
    const canonical = mappedRanges(
        swapRanges(0, spec.id_base, count, o.job_uid, o.uid, false, &u),
        swapRanges(0, spec.id_base, count, o.job_gid, o.gid, false, &g),
    );
    const slot = mappedRanges(
        swapRanges(spec.id_base, spec.id_base, count, o.job_uid, o.uid, true, &u),
        swapRanges(spec.id_base, spec.id_base, count, o.job_gid, o.gid, true, &g),
    );
    const owned = ownedDirAt(linux.AT.FDCWD, z(arena, job_view_work), spec.id_base);
    if (owned != .SUCCESS) fatal("give the job's root the work directory", @backingInt(owned));
    idmapMount(arena, ".", job_view_dir, slot, false, false);
    return .{ .canonical = canonical, .slot = slot };
}

/// The job's directory seen through the job's ids at `job_view_dir`, writable, with the upper and
/// a work directory of its own in it, for `job_spec` to mount the overlay from: what the step
/// writes, copy-ups included, lands on disk with the canonical ids (`Spec.upper_canonical`), as
/// the lowers' ids are seen (`idmapLayer`, the same map), so the layer needs no `Store.unshift`.
/// The host's root, the overlay's mounter that makes its work directory and its whiteouts, is
/// mapped too (`swapRanges`'s `host_root`), to the id nothing owns (`no_owner`): such a whiteout,
/// a character device 0/0 that a digest reads as the overflow id like any id outside the range, is
/// the only thing the layer has that is not the job's. `job_view_dir` is nosuid and nodev
/// (`idmapMount`), which keeps that harmless. Overlay takes the upper and the work directory
/// idmapped from Linux 5.19, both under one mount, which is why it is the job's directory.
fn canonicalUpper(arena: Allocator, spec: Spec, job_spec: *Spec) void {
    const kept: linux.fd_t = if (spec.upper_userns.len == 0) -1 else keptUserns(arena, spec.upper_userns);
    const upper_ns = if (kept >= 0) kept else upperUserns(spec.id_base, spec.id_count);
    defer _ = linux.close(upper_ns);
    // On disk the job's root (0), as the upper's root is: root's DAC override reaches it either way.
    const owned = ownedDirAt(linux.AT.FDCWD, z(arena, job_view_work), 0);
    if (owned != .SUCCESS) fatal("make the overlay's work directory", @backingInt(owned));
    idmapMount(arena, ".", job_view_dir, upper_ns, false, false);
    job_spec.upper = std.fmt.allocPrint(arena, job_view_dir ++ "/{s}", .{spec.upper}) catch oom();
    job_spec.work = job_view_dir ++ "/" ++ job_view_work;
}

/// The user namespace the upper's mount is idmapped through: the job's ids, and the host's root
/// as the id nothing owns (`canonicalUpper`).
fn upperUserns(id_base: u32, id_count: u32) linux.fd_t {
    var u: [swap_ranges]Range = undefined;
    var g: [swap_ranges]Range = undefined;
    return mappedRanges(
        swapRanges(0, id_base, id_count, 0, 0, true, &u),
        swapRanges(0, id_base, id_count, 0, 0, true, &g),
    );
}

/// The helper's subcommand that keeps a job's `upperUserns` in a file, so its steps do not each
/// make the namespace (a process, its two maps and a wait: about 0.6 ms a step):
/// `zig-runner native-userns <file> <first host id> <ids>`. The namespace is kept as the network
/// namespace is, by bind-mounting it over the file, which the job's directory holds and
/// `Backend.teardown` unmounts. A helper of its own, as the runner has threads and the namespace's
/// maps are written by a process outside it. Exits 0, or 1 with why on stderr.
pub const userns_command = "native-userns";

pub fn usernsMain(arena: Allocator, path: []const u8, base_text: []const u8, count_text: []const u8) u8 {
    const base = std.fmt.parseInt(u32, base_text, 10) catch return 1;
    const count = std.fmt.parseInt(u32, count_text, 10) catch return 1;
    const ns = upperUserns(base, count);
    defer _ = linux.close(ns);
    // A file made here and no other (a link or a file already at the path fails), mounted over
    // through its descriptor, so what the root bind mount lands on is what was made.
    const file = linux.open(z(arena, path), .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o444);
    check("make the user namespace's file", file);
    const made = std.math.cast(linux.fd_t, file) orelse return 1;
    defer _ = linux.close(made);
    const from = std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}", .{ns}, 0) catch oom();
    const onto = std.fmt.allocPrintSentinel(arena, "/proc/self/fd/{d}", .{made}, 0) catch oom();
    check("keep the user namespace", linux.mount(from, onto, null, linux.MS.BIND, 0));
    return 0;
}

/// A kept user namespace (`usernsMain`) opened, or -1 when the file cannot be: the step then makes
/// its own, the same one.
fn keptUserns(arena: Allocator, path: []const u8) linux.fd_t {
    const fd = linux.open(z(arena, path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return -1;
    const kept = std.math.cast(linux.fd_t, fd) orelse return -1;
    // Only a user namespace will do: with the mount gone (unmounted from outside) the file is a
    // plain one, which the idmap would refuse and fail the step.
    const ns_get_nstype = 0xb703;
    const is_user = linux.ioctl(kept, ns_get_nstype, 0);
    if (linux.errno(is_user) == .SUCCESS and is_user == linux.CLONE.NEWUSER) return kept;
    _ = linux.close(kept);
    return -1;
}

/// The lower layers with the canonical ids replaced by mounts of them idmapped through `userns`:
/// the image's (the last `image_layers`: the rootfs, and the Zig cache seeds above it) at `R`,
/// `R1`, ..., and the job's own that are stored (`canonical`) at `S0`, `S1`, ... by position. The
/// host's root's files are the job's root's, its uid 1001's the job's 1001's, whichever slot's
/// range the job has, without a copy of a layer per range. Linux 5.19 lets overlay take an
/// idmapped layer. The step's upper is not idmapped: what it writes has the slot's host ids,
/// and the layers that have them are taken from `slot_dir` when it is given.
fn idmapLowers(
    arena: Allocator,
    lowers: []const []const u8,
    image_layers: u32,
    canonical: []const bool,
    userns: linux.fd_t,
    slot_dir: ?[]const u8,
) []const []const u8 {
    const out = arena.dupe([]const u8, lowers) catch oom();
    const n = @min(@max(image_layers, 1), lowers.len);
    for (0..n) |k| {
        const at = if (k == 0) "R" else std.fmt.allocPrint(arena, "R{d}", .{k}) catch oom();
        idmapLayer(arena, lowers[lowers.len - 1 - k], at, userns);
        out[out.len - 1 - k] = at;
    }
    for (0..lowers.len - n) |k| {
        if (k >= canonical.len or !canonical[k]) {
            // The job's layers with the slot's host ids are in the job's directory, which
            // `slot_dir` is the idmapped view of (`jobView`).
            if (slot_dir) |d| {
                if (lowers[k].len == 0 or lowers[k][0] == '/')
                    fatal("find a job layer in the job's directory", @as(u32, 22));
                out[k] = std.fmt.allocPrint(arena, "{s}/{s}", .{ d, lowers[k] }) catch oom();
            }
            continue;
        }
        const at = std.fmt.allocPrint(arena, "S{d}", .{k}) catch oom();
        idmapLayer(arena, lowers[k], at, userns);
        out[k] = at;
    }
    return out;
}

/// One layer `layer` with the canonical ids mounted at `at` (in the job's directory) idmapped
/// through `userns`, read-only, nosuid and nodev. Overlay only reads a lower, and a step never
/// sees this mount (its root is the overlay, the host's detached), so the flags take nothing from
/// it: a set-id file in a layer works in the overlay as in the image, as the job's own ids
/// (exec checks the overlay's mount, not the lower's). They keep the mount itself, should it ever
/// be reached, from being written or lending its set-id files or devices.
fn idmapLayer(arena: Allocator, layer: []const u8, at: []const u8, userns: linux.fd_t) void {
    idmapMount(arena, layer, at, userns, true, true);
}

/// `layer` cloned at `at` (in the job's directory) idmapped through `userns`: with the mounts
/// below it when `recursive`, read-only when `read_only`; nosuid and nodev either way.
fn idmapMount(arena: Allocator, layer: []const u8, at: []const u8, userns: linux.fd_t, recursive: bool, read_only: bool) void {
    const recurse: usize = if (recursive) 0x8000 else 0;
    const open_tree_clone = 1;
    const tree = linux.syscall3(
        .open_tree,
        @as(usize, @bitCast(@as(isize, linux.AT.FDCWD))),
        @intFromPtr(z(arena, layer)),
        open_tree_clone | recurse | linux.SOCK.CLOEXEC,
    );
    check("open a lower layer's mount", tree);
    const rdonly = 0x1;
    const nosuid = 0x2;
    const nodev = 0x4;
    const idmap = 0x00100000;
    var attr: MountAttr = .{ .set = idmap | (if (read_only) @as(u64, rdonly) else 0) | nosuid | nodev, .userns_fd = @intCast(userns) };
    check("idmap a lower layer", linux.syscall5(
        .mount_setattr,
        tree,
        @intFromPtr(""),
        linux.AT.EMPTY_PATH | recurse,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    ));
    const at_z = z(arena, at);
    _ = linux.mkdir(at_z, 0o755);
    const move_mount_f_empty_path = 4;
    check("mount an idmapped lower layer", linux.syscall5(
        .move_mount,
        tree,
        @intFromPtr(""),
        @as(usize, @bitCast(@as(isize, linux.AT.FDCWD))),
        @intFromPtr(at_z),
        move_mount_f_empty_path,
    ));
    _ = linux.close(@intCast(tree));
}

/// `rootfs` mounted idmapped through `userns` at `at` in the job's directory, for an overlay's
/// lower layer (a Docker action's image); `at`, as overlay takes it.
fn idmapped(arena: Allocator, rootfs: []const u8, userns: linux.fd_t, at: []const u8) []const u8 {
    idmapLayer(arena, rootfs, at, userns);
    return at;
}

/// A Docker action's overlay: the image's layers (`lowers`, idmapped on a root runner) under the
/// container's own layer.
fn mountContainer(arena: Allocator, c: Spec.Container, lowers: []const []const u8, userxattr: bool) void {
    const opts = std.fmt.allocPrint(arena, "lowerdir={s},upperdir={s},workdir={s}{s}", .{
        std.mem.join(arena, ":", lowers) catch oom(),
        c.upper,
        c.work,
        overlayFeatures(userxattr),
    }) catch oom();
    mountVolatile(arena, "mount the container's overlay", c.merged, c.work, opts);
}

/// Binds each of the container's shares from the job's overlay into the container (`root`), as
/// the step's root: each made where missing (in the job's overlay, so in this step's layer, as
/// GitHub's runner makes them on the host; in the container's own layer for the mount point),
/// and bound with whatever is mounted under it. The job's overlay, opened, for `files`.
fn shareJobDirs(arena: Allocator, spec: Spec, c: Spec.Container, root: linux.fd_t) linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true };
    const rc = linux.open(z(arena, spec.merged), flags, 0);
    check("open the job's overlay", rc);
    const job: linux.fd_t = @intCast(rc);
    for (c.shares) |sh| {
        const from = makeDirsOpen(arena, job, sh.from);
        defer _ = linux.close(from);
        // The step's user's, however the directory was made (root's, by the helper, or the
        // job's user's, seen as the step's already).
        if (c.owner) |o| check(about(arena, "give the step's user", sh.from), linux.fchownat(from, "", o.uid, o.gid, linux.AT.EMPTY_PATH));
        const at = makeDirsOpen(arena, root, sh.at);
        defer _ = linux.close(at);
        check(about(arena, "share", sh.at), linux.mount(
            procFd(arena, from),
            procFd(arena, at),
            null,
            linux.MS.BIND | linux.MS.REC,
            0,
        ));
    }
    return job;
}

/// `path` under `root` made as `mkdir -p` makes it (root's, 0755), resolved inside it, and opened
/// for a mount; a failure fails the step.
fn makeDirsOpen(arena: Allocator, root: linux.fd_t, path: []const u8) linux.fd_t {
    const rel = std.mem.trim(u8, path, "/");
    var i: usize = 0;
    while (i <= rel.len) {
        const end = std.mem.indexOfScalarPos(u8, rel, i, '/') orelse rel.len;
        const parent = dirIn(arena, root, rel[0..i]) orelse
            fatal(about(arena, "make", path), @as(u32, 2));
        _ = linux.mkdirat(parent, z(arena, rel[i..end]), 0o755);
        _ = linux.close(parent);
        i = end + 1;
    }
    return dirIn(arena, root, rel) orelse fatal(about(arena, "make", path), @as(u32, 2));
}

/// Waits for the step's PID 1, killing it when the lifeline (stdin) closes or says anything but a
/// warning (`Warning.take`): the runner stopped the step, or is gone. Killing PID 1 kills every
/// process of the step's PID namespace: the kernel stops the namespace's forks first, so nothing
/// outruns it, and a process that left its group or its parent goes too. `own_program`: PID 1 is
/// the step's own, not the `sh -c` around it (`Warning.pid1`). The wait status.
fn superviseStep(pid: linux.pid_t, own_program: bool, early: []const u8) u32 {
    const pidfd_rc = linux.pidfd_open(pid, 0);
    const pidfd: ?linux.fd_t = if (linux.errno(pidfd_rc) == .SUCCESS) @intCast(pidfd_rc) else null;
    var warning: Warning = .init(if (own_program) pid else null);
    var stopped = false;
    for (early) |byte| stopped = stopped or !warning.take(byte);
    while (!stopped) {
        warning.tend();
        var fds = [_]linux.pollfd{
            .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = pidfd orelse -1, .events = linux.POLL.IN, .revents = 0 },
        };
        // Without a pidfd (Linux before 5.3), the step's end is polled for.
        const wait_ms: i32 = if (warning.busy()) 20 else if (pidfd == null) 100 else -1;
        const rc = linux.poll(&fds, fds.len, wait_ms);
        if (linux.errno(rc) == .INTR) continue;
        check("wait for the step or its stop", rc);
        if (fds[0].revents != 0) {
            var byte: [1]u8 = undefined;
            const n = linux.read(0, &byte, 1);
            if (linux.errno(n) == .INTR) continue;
            stopped = n != 1 or !warning.take(byte[0]);
            continue;
        }
        if (fds[1].revents != 0) break;
        if (pidfd == null) {
            var status: i32 = 0;
            const done = linux.waitpid(pid, &status, linux.W.NOHANG);
            if (linux.errno(done) == .SUCCESS and done == @as(usize, @intCast(pid)))
                return waitStatus(status);
        }
    }
    if (stopped) _ = linux.kill(pid, .KILL);
    warning.drop();
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        check("wait for the step", rc);
        break;
    }
    return waitStatus(status);
}

/// One stage of a stop in the helper (`Running.warn`): a signal to every process of the step, so a
/// step's foreground child, a background job and a process in a session of its own all hear it,
/// where GitHub's runner signals only the step's entry process (`ProcessInvoker.cs`, `SendSignal`).
///
/// From outside its PID namespace no call reaches all of a namespace, and a signal to PID 1 is
/// dropped unless PID 1 has a handler for it. `kill(-1)` from inside does reach all but PID 1, as
/// one act the kernel holds forks off from, so a process in a fork cannot slip past it. So a
/// process is forked for that one call (the helper's forks land in the step's namespace, as
/// `unshare` left them): it can be nothing the step's own could become, since it lasts one system
/// call, is not dumpable, and has capabilities the step's bounding set has not, which is what
/// keeps a step's root from tracing it. A step that stops it only loses its warning.
///
/// Its fork can fail, with a fork bomb at `pids.max`: it is tried again while the stage lasts, and
/// the ladder's last stage needs no fork.
const Warning = struct {
    /// PID 1, for a Docker action's container, whose first process is the action's own: it is
    /// signalled as `docker stop` would. A `run:` step's own `sh -c`, around the step's shell
    /// (`scripts.stepScriptFc`), hears the signal and goes on, as its `trap` asks: it reports the
    /// step's end, once the step's shell has cleaned up.
    pid1: ?linux.pid_t,
    /// A signal no process could be forked for yet.
    pending: ?linux.SIG = null,
    /// A signal for `pid1` that waits for it to have a handler for it (`tend`).
    held: ?linux.SIG = null,
    /// `pid1` has exec'd the step's program (`execed`): from then on its handlers are the program's.
    started: bool = false,
    /// The helper's own executable and `comm`, read once (`init`): what PID 1 is until its exec.
    own_exe: [std.fs.max_path_bytes]u8 = undefined,
    own_exe_len: usize = 0,
    own_comm: [16]u8 = undefined,
    own_comm_len: usize = 0,
    /// The line for a PID 1 whose exec could not be told (`execed`) was written.
    unverified_said: bool = false,
    /// The process sending it. Its zombie must be reaped: PID 1 cannot finish exiting while one
    /// of its namespace is left (`zap_pid_ns_processes`), and the step would never end.
    sender: ?linux.pid_t = null,

    const comm_max = 16;

    fn init(pid1: ?linux.pid_t) Warning {
        var w: Warning = .{ .pid1 = pid1 };
        w.own_exe_len = readExe("/proc/self/exe", &w.own_exe) orelse 0;
        w.own_comm_len = readComm("/proc/self/comm", &w.own_comm) orelse 0;
        return w;
    }

    /// The signal a byte from the lifeline asks for; null when it is no warning.
    fn signalOf(byte: u8) ?linux.SIG {
        return switch (byte) {
            @backingInt(linux.SIG.INT) => .INT,
            @backingInt(linux.SIG.TERM) => .TERM,
            else => null,
        };
    }

    /// A byte from the lifeline: false when it is no warning, which stops the step.
    fn take(w: *Warning, byte: u8) bool {
        const known = signalOf(byte);
        // A container's own stop signal is its first process's alone, as Docker's is.
        const sig = known orelse if (w.pid1 != null and byte >= 1 and byte <= 64)
            @as(linux.SIG, @fromBackingInt(byte))
        else
            return false;
        w.drop();
        w.held = if (w.pid1 != null) sig else null;
        w.pending = known;
        w.tend();
        return true;
    }

    fn busy(w: *const Warning) bool {
        return w.pending != null or w.sender != null or w.held != null;
    }

    /// The signal for `pid1`, sent once it can be heard. The kernel drops a signal sent to a
    /// namespace's PID 1 that has no handler for it, where any other process would have been ended
    /// by it, and a Docker action's command (`sh -c 'trap ... INT; ...'`) installs its handler
    /// some time after its exec, and the runner's own set-up before that: a step stopped within
    /// a moment of its start, as a post step is when the job's limit is already near, would
    /// never hear it. So it waits for the handler, or for a script that ignores the signal, for as
    /// long as the stage lasts: the next one, or the step's end, drops it (`drop`). Sent sooner, to
    /// a PID 1 still without one, it would only be dropped by the kernel: a cap of 2 s lost the
    /// SIGINT of a post step whose `sh` set its trap later, under ThreadSanitizer as root.
    fn tendHeld(w: *Warning) void {
        const sig = w.held orelse return;
        const p = w.pid1.?;
        if (!w.started) w.started = w.execed(p);
        if (!w.started or !handles(p, sig)) return;
        w.held = null;
        _ = linux.kill(p, sig);
    }

    /// Whether `pid` has exec'd the step's program: until its `execve` the child forked for PID 1
    /// runs the helper's own code, whose handlers (the sanitizers' and the runtime's) show as
    /// caught, and a SIGINT it takes goes nowhere: a post step signalled within a tick of its
    /// start, while its sandbox was still being made (slow under ThreadSanitizer), lost it before
    /// its shell existed. Told by the executable no longer being the helper's, or, where that link
    /// cannot be read (a PID 1 that changed to a non-zero uid is not dumpable, and reading its
    /// link needs ptrace access), by its `comm` no longer being the helper's, which is world
    /// readable. A step whose program is the helper's own binary has the same executable and
    /// `comm` before and after, which neither tells apart: its signal stays held until the next
    /// stage drops it. When neither can be read it is taken as exec'd, the old behaviour, and said
    /// once (`unverified_said`).
    fn execed(w: *Warning, pid: linux.pid_t) bool {
        if (decide(exeDiffers(w, pid), commDiffers(w, pid))) |d| return d;
        if (!w.unverified_said) {
            w.unverified_said = true;
            var buf: [96]u8 = undefined;
            const line = unverifiedLine(&buf);
            _ = linux.write(2, line.ptr, line.len);
        }
        return true;
    }

    /// The executable's verdict where it could be read, else the `comm`'s; null when neither was.
    fn decide(exe: ?bool, comm: ?bool) ?bool {
        return exe orelse comm;
    }

    fn unverifiedLine(buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "warn: kind=sigint_hold_unverified msg=\"PID 1's exec cannot be told\"\n", .{}) catch "";
    }

    /// Whether `pid`'s executable is not the helper's; null when a link cannot be read (it cannot
    /// for a moment during an `execve`, nor for a PID that is not dumpable).
    fn exeDiffers(w: *const Warning, pid: linux.pid_t) ?bool {
        if (w.own_exe_len == 0) return null;
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/exe", .{pid}, 0) catch return null;
        var theirs: [std.fs.max_path_bytes]u8 = undefined;
        const n = readExe(path, &theirs) orelse return null;
        return !std.mem.eql(u8, w.own_exe[0..w.own_exe_len], theirs[0..n]);
    }

    /// Whether `pid`'s `comm` (the program's file name, set by `execve`) is not the helper's.
    fn commDiffers(w: *const Warning, pid: linux.pid_t) ?bool {
        if (w.own_comm_len == 0) return null;
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/comm", .{pid}, 0) catch return null;
        var theirs: [comm_max]u8 = undefined;
        const n = readComm(path, &theirs) orelse return null;
        return !std.mem.eql(u8, w.own_comm[0..w.own_comm_len], theirs[0..n]);
    }

    fn readExe(path: [*:0]const u8, buf: []u8) ?usize {
        const n = linux.readlink(path, buf.ptr, buf.len);
        return if (linux.errno(n) == .SUCCESS and n > 0) n else null;
    }

    fn readComm(path: [*:0]const u8, buf: *[comm_max]u8) ?usize {
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const fd = std.math.cast(linux.fd_t, rc) orelse return null;
        defer _ = linux.close(fd);
        const n = linux.read(fd, buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return null;
        return std.mem.trimEnd(u8, buf[0..n], "\n").len;
    }

    /// Whether `pid` catches or ignores `sig` (`SigCgt` and `SigIgn` of /proc/<pid>/status).
    fn handles(pid: linux.pid_t, sig: linux.SIG) bool {
        var path_buf: [32]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/status", .{pid}, 0) catch return true;
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        const fd = std.math.cast(linux.fd_t, rc) orelse return true;
        defer _ = linux.close(fd);
        var buf: [2048]u8 = undefined;
        const n = linux.read(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS) return true;
        const shift = std.math.cast(u6, @backingInt(sig) - 1) orelse return true;
        const bit = @as(u64, 1) << shift;
        for ([_][]const u8{ "SigIgn:", "SigCgt:" }) |key| {
            const at = std.mem.indexOf(u8, buf[0..n], key) orelse continue;
            const rest = std.mem.trimStart(u8, buf[at + key.len .. n], " \t");
            const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            const mask = std.fmt.parseUnsigned(u64, rest[0..end], 16) catch continue;
            if (mask & bit != 0) return true;
        }
        return false;
    }

    /// Forks for the signal waiting for it, and reaps a sender that is done.
    fn tend(w: *Warning) void {
        w.tendHeld();
        if (w.sender) |p| {
            var status: i32 = 0;
            const rc = linux.waitpid(p, &status, linux.W.NOHANG);
            if (rc == 0 and linux.errno(rc) == .SUCCESS) return;
            w.sender = null;
        }
        const sig = w.pending orelse return;
        const pid = linux.fork();
        if (linux.errno(pid) != .SUCCESS) return;
        if (pid == 0) {
            _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
            _ = linux.kill(-1, sig);
            linux.exit_group(0);
        }
        w.pending = null;
        w.sender = @intCast(pid);
    }

    /// Whatever is still being sent, given up on: the next stage, or the end of the step.
    fn drop(w: *Warning) void {
        w.pending = null;
        w.held = null;
        const p = w.sender orelse return;
        w.sender = null;
        _ = linux.kill(p, .KILL);
        var status: i32 = 0;
        while (linux.errno(linux.waitpid(p, &status, 0)) == .INTR) {}
    }
};

/// PID 1 of the step: its /dev, /proc and /sys, the overlay as its root (`pivot_root`, the host's
/// root detached), its working directory, capabilities, user, no_new_privs and seccomp filter,
/// then the shell. Never returns.
fn stepInit(
    arena: Allocator,
    root: linux.fd_t,
    shm_size: u64,
    nodes: []const devices.Node,
    workdir: [*:0]const u8,
    uid: u32,
    gid: u32,
    groups: []const u32,
    no_new_privs: bool,
    alive: linux.fd_t,
    in_image: bool,
    stderr: linux.fd_t,
    pty: PtyInit,
    program: Program,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    report: linux.fd_t,
) noreturn {
    armParentDeath(alive);
    makeDev(arena, root, shm_size, nodes);
    mountIn(arena, root, "/proc", "proc", "proc", linux.MS.NOSUID | linux.MS.NODEV |
        linux.MS.NOEXEC, null);
    // The host's /sys, read-only with every mount under it, as BuildKit mounts sysfs read-only.
    // A new sysfs needs a network namespace the job's user namespace owns, which steps do not
    // have.
    bindTreeReadOnly(arena, root, "/sys");
    maskPaths(arena, root);

    // The overlay becomes `/`, and the host's root is unmounted from under it: unlike a chroot,
    // nothing left in the namespace leads back to it.
    check("enter the overlay", linux.fchdir(root));
    check("pivot_root", linux.syscall2(.pivot_root, @intFromPtr("."), @intFromPtr(".")));
    check("detach the host's root", linux.umount2(".", linux.MNT.DETACH));
    check("chdir /", linux.chdir("/"));
    // BuildKit makes a missing working directory; one that cannot be made fails the step.
    _ = linux.mkdir(workdir, 0o755);
    check("chdir to the working directory", linux.chdir(workdir));
    // A TTY container's pty, of its own /dev/pts (`makeDev`), while PID 1 is still the
    // namespace's root: its master to the helper's reader, its slave the program's below.
    const slave: linux.fd_t = if (pty.sock >= 0) openPty(arena, pty, uid, gid) else -1;
    if (report >= 0) reapAll(report);
    startProgram(arena, uid, gid, groups, no_new_privs, alive, in_image, stderr, slave, program, argv, envp);
}

/// The step's program, from a process already at its root and in its namespaces: its capabilities,
/// seccomp filter, user, standard streams and signals, then the exec.
fn startProgram(
    arena: Allocator,
    uid: u32,
    gid: u32,
    groups: []const u32,
    no_new_privs: bool,
    alive: linux.fd_t,
    in_image: bool,
    stderr: linux.fd_t,
    slave: linux.fd_t,
    program: Program,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
) noreturn {
    dropCapabilities();
    // The filter goes in while the process is still the namespace's root: without no_new_privs (the
    // runner user on a root runner), installing one takes CAP_SYS_ADMIN, which the bounding set
    // no longer holds but the effective set does until `setuid` or exec. It binds every process
    // the step makes, sudo's root included.
    installSeccomp();
    if (uid != 0 or gid != 0) {
        check("setgroups", if (groups.len == 0) linux.setgroups(0, no_groups) else linux.setgroups(groups.len, groups.ptr));
        check("setgid", linux.setgid(gid));
        check("setuid", linux.setuid(uid));
        // The kernel clears the parent-death signal on a change of credentials.
        armParentDeath(alive);
    }
    _ = linux.close(alive);
    // No setuid program gains anything. On a root runner, not for the runner user's steps nor
    // for services and API containers that did not ask for it: their setuid programs reach only
    // the job's own root (`runStep`).
    if (no_new_privs)
        check("no_new_privs", linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
    if (slave >= 0) {
        // `docker run -t`: a session of its own, the pty its controlling terminal and its stdin,
        // stdout and stderr, as runc starts a `-t` container's process. Its output is the pty's,
        // one stream, as in Docker; its stdin reads nothing, as no `-i` writes to it.
        check("start a session", linux.setsid());
        check("make the pty the controlling terminal", linux.ioctl(slave, linux.T.IOCSCTTY, 0));
        for ([_]linux.fd_t{ 0, 1, 2 }) |to| check("give the pty to the program", linux.dup2(slave, to));
        _ = linux.close(slave);
    } else {
        // The step gets no stdin, as on GitHub.
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        check("open /dev/null", devnull);
        _ = linux.dup2(@intCast(devnull), 0);
        // From here the helper's failures would be the step's output; the step's stderr is its
        // stdout, as the script's `exec 2>&1` would make it anyway. An API container's is its own.
        _ = linux.dup2(if (stderr >= 0) stderr else 1, 2);
    }
    // Nothing but those three reaches the step's program. Every descriptor the runner opens is
    // close-on-exec, but one it inherited without (a service manager's, a wrapper script's) would
    // otherwise pass through to the step: inside the sandbox, past `pivot_root`, where a
    // descriptor of a host directory is a way out of it (runc's CVE-2024-21626). Marked, not
    // closed, so a failed exec can still say why on stdout. Linux 5.11, as overlay's `userxattr`.
    check("close what the runner inherited", linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = true }));
    defaultSignals();
    restoreStackLimit();
    if (in_image) execCommand(argv, envp);
    const path = switch (program) {
        .path => |p| z(arena, p),
        .search => |s| lookPath(arena, s.name, s.env),
    };
    const rc = linux.execve(path, argv, envp);
    fatal(about(arena, "exec", std.mem.span(path)), @backingInt(linux.errno(rc)));
}

/// Every signal at its default action, and none blocked, for the step's program: what the runner
/// was started with is not the step's. An exec keeps an ignored signal ignored and the mask as it
/// was, so a runner started with SIGINT ignored (a background job of a script, `nohup`, some
/// service managers) gave every step an ignored SIGINT: a cancel's first stage reached nothing, a
/// step's `trap ... INT` could not be set (a shell cannot trap what it was started ignoring), and
/// SIGTERM ended the step 7.5 s later with its clean-up never run. Container runtimes start a
/// container's process so too.
pub fn defaultSignals() void {
    const dfl: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    var n: u32 = 1;
    while (n < linux.NSIG) : (n += 1) {
        const sig: linux.SIG = @fromBackingInt(@intCast(n));
        if (sig == .KILL or sig == .STOP) continue;
        _ = linux.sigaction(sig, &dfl, null);
    }
    const none = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &none, null);
}

/// The stack limit Linux starts a process with (`_STK_LIM`), and the one runc and GitHub's runners
/// give a step.
const linux_stack_bytes: u64 = 8 * 1024 * 1024;

/// The step's soft stack limit as the runner was started with it, as near as can be told. Zig's
/// start (`expandStackSize`) raises it to the binary's PT_GNU_STACK size, 16 MiB, in the runner
/// and again in this helper, and an exec keeps it: every step had `ulimit -s` 16384 where GitHub's
/// have 8192, and glibc gives each thread it starts a stack of the soft limit, so a step's threads
/// took twice the address space. What was there before the raise is kept nowhere, so a limit that
/// is exactly what the raise makes goes back to Linux's 8 MiB; any other (unlimited, or one an
/// operator set that the raise left alone) stays. Lowering a soft limit needs no privilege.
pub fn restoreStackLimit() void {
    var lim: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.STACK, &lim)) != .SUCCESS) return;
    const cur = stackLimitFor(lim, gnuStackBytes()) orelse return;
    _ = linux.setrlimit(.STACK, &.{ .cur = cur, .max = lim.max });
}

/// The soft stack limit to put back, or null to leave `lim` as it is: see `restoreStackLimit`.
fn stackLimitFor(lim: linux.rlimit, raised_to: ?u64) ?u64 {
    const raised = raised_to orelse return null;
    if (lim.cur <= linux_stack_bytes or lim.cur != @min(raised, lim.max)) return null;
    return linux_stack_bytes;
}

/// This binary's PT_GNU_STACK size, which Zig's start raises the soft stack limit to. Read from
/// the program headers `dl_iterate_phdr` gives, the executable's first.
pub fn gnuStackBytes() ?u64 {
    var found: ?u64 = null;
    std.posix.dl_iterate_phdr(&found, error{Seen}, struct {
        fn executable(info: *std.posix.dl_phdr_info, _: usize, out: *?u64) error{Seen}!void {
            for (info.phdr[0..info.phnum]) |p| {
                if (p.type == std.elf.PT.GNU_STACK and p.memsz > 0) out.* = p.memsz;
            }
            // The executable is the first one given: the rest are libraries.
            return error.Seen;
        }
    }.executable) catch |e| switch (e) {
        error.Seen => {},
    };
    return found;
}

/// What a sandbox's first process executes: a path, or a name looked up in PATH once inside.
const Program = union(enum) {
    path: []const u8,
    search: struct { name: []const u8, env: []const []const u8 },
};

/// `name` as `execvp` finds it, inside the current root: itself when it holds a slash, else the
/// first executable of that name in `env`'s PATH (the image's, Docker's default when none). Itself
/// when none is found, so the exec fails with ENOENT and says so.
pub fn lookPath(arena: Allocator, name: []const u8, env: []const []const u8) [*:0]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null or name.len == 0) return z(arena, name);
    var path: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    for (env) |e| if (std.mem.startsWith(u8, e, "PATH=")) {
        path = e["PATH=".len..];
    };
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |d| {
        const dir = if (d.len == 0) "." else d;
        const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch oom();
        const p = z(arena, full);
        if (linux.errno(linux.access(p, linux.X_OK)) == .SUCCESS) return p;
    }
    return z(arena, name);
}

/// Runs a Docker action's command as `docker run` does: its first word as a path when it has a
/// slash, else found in the env's PATH (runc's default PATH when it has none). What cannot be run
/// is the step's failure, on its output, with the shell's codes: 126 when a file was found but
/// could not be run, 127 when none was.
pub fn execCommand(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
    const name = std.mem.span(argv[0].?);
    var denied = false;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const e = linux.errno(linux.execve(argv[0].?, argv, envp));
        denied = e != .NOENT and e != .NOTDIR;
    } else if (name.len > 0) {
        var path: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
        var i: usize = 0;
        while (envp[i]) |e| : (i += 1) {
            const kv = std.mem.span(e);
            if (std.mem.startsWith(u8, kv, "PATH=")) path = kv["PATH=".len..];
        }
        var dirs = std.mem.splitScalar(u8, path, ':');
        var buf: [4096]u8 = undefined;
        while (dirs.next()) |dir| {
            const full = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{
                if (dir.len == 0) "." else dir,
                name,
            }, 0) catch continue;
            const e = linux.errno(linux.execve(full.ptr, argv, envp));
            if (e != .NOENT and e != .NOTDIR) denied = true;
        }
    }
    var msg: [512]u8 = undefined;
    const text = std.fmt.bufPrint(&msg, "exec: \"{s}\": {s}\n", .{
        name,
        if (denied) "permission denied" else "executable file not found in $PATH",
    }) catch "exec failed\n";
    // Its stderr: the same as its stdout but for an API container's, which keeps them apart.
    _ = linux.write(2, text.ptr, text.len);
    linux.exit_group(if (denied) 126 else 127);
}

/// No supplementary groups at all: `setgroups(0, NULL)`.
pub const no_groups: [*]const linux.gid_t = @ptrFromInt(@alignOf(linux.gid_t));

/// Dies with the helper, and exits at once if the helper is already gone (its end of `alive` then
/// reads as hung up): the helper is how the runner stops a step.
pub fn armParentDeath(alive: linux.fd_t) void {
    _ = linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0);
    var fds = [_]linux.pollfd{.{ .fd = alive, .events = linux.POLL.IN, .revents = 0 }};
    if (linux.poll(&fds, 1, 0) == 1 and fds[0].revents & linux.POLL.HUP != 0) linux.exit_group(137);
}

/// runc's masked paths, hidden (files under /dev/null, directories under an empty read-only
/// tmpfs), and its read-only ones, made read-only from the step's own /proc (never the helper's,
/// which is the host's, with its submounts) with every mount under them. A path the kernel does
/// not have is skipped; one it has that cannot be hidden or made read-only fails the step, since
/// the step would otherwise run with it open.
fn maskPaths(arena: Allocator, root: linux.fd_t) void {
    const files = [_][]const u8{
        "/proc/interrupts", "/proc/kcore",       "/proc/keys",        "/proc/latency_stats",
        "/proc/timer_list", "/proc/timer_stats", "/proc/sched_debug",
    };
    for (files) |f| {
        const fd = existingIn(arena, root, f, false) orelse continue;
        defer _ = linux.close(fd);
        const rc = linux.mount("/dev/null", procFd(arena, fd), null, linux.MS.BIND, 0);
        check(about(arena, "mask", f), rc);
    }
    const dirs = [_][]const u8{
        "/proc/acpi",    "/proc/asound",                  "/proc/scsi",
        "/sys/firmware", "/sys/devices/virtual/powercap",
    };
    for (dirs) |d| {
        const fd = existingIn(arena, root, d, true) orelse continue;
        defer _ = linux.close(fd);
        const rc = linux.mount("tmpfs", procFd(arena, fd), "tmpfs", linux.MS.RDONLY, 0);
        check(about(arena, "mask", d), rc);
    }
    const read_only = [_][]const u8{
        "/proc/bus", "/proc/fs", "/proc/irq", "/proc/sys", "/proc/sysrq-trigger",
    };
    for (read_only) |p| {
        const fd = existingIn(arena, root, p, false) orelse continue;
        defer _ = linux.close(fd);
        const tree = cloneTreeReadOnly(arena, fd, "", p);
        defer _ = linux.close(tree);
        moveTree(arena, tree, fd, p);
    }
}

/// `at` inside the overlay, resolved inside it, for a mount on it; null when it does not exist,
/// and any other failure fails the step.
fn existingIn(arena: Allocator, root: linux.fd_t, at: []const u8, dir: bool) ?linux.fd_t {
    const rel = z(arena, std.mem.trimStart(u8, at, "/"));
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = dir };
    return switch (openIn(root, rel, flags, 0, 0)) {
        .fd => |f| f,
        .err => |e| if (e == .NOENT) null else fatal(about(arena, "find", at), @backingInt(e)),
    };
}

/// Docker's default capabilities: the bounding set cut to them, so a root step has these and no
/// more (no CAP_SYS_ADMIN, no CAP_NET_ADMIN), and the ambient set cleared.
pub fn dropCapabilities() void {
    const keep = [_]u6{ 0, 1, 3, 4, 5, 6, 7, 8, 10, 13, 18, 27, 29, 31 };
    var cap: u6 = 0;
    while (true) : (cap += 1) {
        if (std.mem.indexOfScalar(u6, &keep, cap) == null) {
            const rc = linux.prctl(@backingInt(linux.PR.CAPBSET_DROP), cap, 0, 0, 0);
            // Past the kernel's last capability.
            if (linux.errno(rc) == .INVAL) break;
            check("drop a capability", rc);
        }
        if (cap == 63) break;
    }
    check("clear ambient capabilities", linux.prctl(
        @backingInt(linux.PR.CAP_AMBIENT),
        linux.PR.CAP_AMBIENT_CLEAR_ALL,
        0,
        0,
        0,
    ));
}

/// Docker's default capability set, as a step's root sees it in /proc/self/status (`CapEff`).
pub const docker_caps: u64 = 0xa80425fb;

/// Docker's default seccomp profile, its allow list (`seccomp.zig`).
pub fn installSeccomp() void {
    check("install the seccomp filter", seccomp.install());
}

/// Docker's default `/dev/shm`, which `--shm-size` replaces.
const default_shm_size: u64 = 64 << 20;

/// `/dev/shm`'s size for the step: `--shm-size` of the job container's options, for its own steps.
fn shmSize(spec: Spec) u64 {
    const asked = spec.container_opts.shm_size;
    return if (spec.container == null and asked > 0) asked else default_shm_size;
}

/// One `--tmpfs` of the job container: its mount point made when the overlay has none, then a
/// tmpfs there, nosuid and nodev as Docker's always is (`Tmpfs.exec`, `Tmpfs.read_only`).
fn mountTmpfs(arena: Allocator, root: linux.fd_t, t: Spec.Tmpfs) void {
    makeDirsIn(arena, root, t.path, null);
    var flags: u32 = linux.MS.NOSUID | linux.MS.NODEV;
    if (!t.exec) flags |= linux.MS.NOEXEC;
    if (t.read_only) flags |= linux.MS.RDONLY;
    const data = if (t.size > 0)
        std.fmt.allocPrintSentinel(arena, "mode={o},size={d}", .{ t.mode, t.size }, 0) catch oom()
    else
        std.fmt.allocPrintSentinel(arena, "mode={o}", .{t.mode}, 0) catch oom();
    // The path as the image's symlinks resolve it: `/scratch -> /etc` must not put the tmpfs where
    // `container_options` refuses one by name (the files the runner binds there, its mounts).
    const fd = targetIn(arena, root, t.path, true) orelse fatal(about(arena, "find", t.path), @as(u32, 2));
    defer _ = linux.close(fd);
    if (container_options.tmpfsHides(resolvedIn(arena, root, fd))) |_| fatal(about(arena, "mount a " ++
        "--tmpfs over what the runner mounts or puts in place, through a link in the image, at", t.path), @as(u32, 1));
    const d: usize = @intFromPtr(data.ptr);
    check("mount", linux.mount("tmpfs", procFd(arena, fd), "tmpfs", flags, d));
}

/// Where `fd` (opened by `openIn` under `root`) is, as a path inside `root`; "/" if it cannot be read
/// (which `container_options.tmpfsHides` refuses).
fn resolvedIn(arena: Allocator, root: linux.fd_t, fd: linux.fd_t) []const u8 {
    var base: [std.fs.max_path_bytes]u8 = undefined;
    var full: [std.fs.max_path_bytes]u8 = undefined;
    const b = linux.readlink(procFd(arena, root), &base, base.len);
    const f = linux.readlink(procFd(arena, fd), &full, full.len);
    if (linux.errno(b) != .SUCCESS or linux.errno(f) != .SUCCESS) return "/";
    if (!std.mem.startsWith(u8, full[0..f], base[0..b])) return "/";
    const rest = full[b..f];
    return arena.dupe(u8, if (rest.len == 0) "/" else rest) catch oom();
}

/// A /dev of the nodes a step needs, bound from the host's, as runc builds one: not the host's
/// whole /dev, which would hand a step its disks.
fn makeDev(arena: Allocator, root: linux.fd_t, shm_size: u64, nodes: []const devices.Node) void {
    const ms = linux.MS;
    mountIn(arena, root, "/dev", "tmpfs", "tmpfs", ms.NOSUID | ms.NOEXEC, "mode=755,size=65536k");
    for ([_][]const u8{ "null", "zero", "full", "random", "urandom", "tty" }) |name| {
        const at = std.fmt.allocPrint(arena, "/dev/{s}", .{name}) catch oom();
        bindNode(arena, root, at, at);
    }
    // The job's devices, where they were made (`stageNodes`), from the job's directory.
    for (nodes) |n| bindNode(
        arena,
        root,
        std.fmt.allocPrint(arena, nodes_dir ++ "/{s}", .{n.name}) catch oom(),
        std.fmt.allocPrint(arena, "/dev/{s}", .{n.name}) catch oom(),
    );
    const dev = dirIn(arena, root, "/dev") orelse fatal("open /dev", @as(u32, 0));
    defer _ = linux.close(dev);
    for ([_][*:0]const u8{ "pts", "shm", "mqueue" }) |d| _ = linux.mkdirat(dev, d, 0o755);
    mountIn(arena, root, "/dev/pts", "devpts", "devpts", ms.NOSUID | ms.NOEXEC, "newinstance," ++
        "ptmxmode=0666,mode=0620");
    const shm_flags = ms.NOSUID | ms.NODEV | ms.NOEXEC;
    const shm_data = std.fmt.allocPrintSentinel(arena, "mode=1777,size={d}", .{shm_size}, 0) catch oom();
    mountIn(arena, root, "/dev/shm", "shm", "tmpfs", shm_flags, shm_data);
    const links = [_][2][*:0]const u8{
        .{ "pts/ptmx", "ptmx" },
        .{ "/proc/self/fd", "fd" },
        .{ "/proc/self/fd/0", "stdin" },
        .{ "/proc/self/fd/1", "stdout" },
        .{ "/proc/self/fd/2", "stderr" },
    };
    for (links) |l| _ = linux.symlinkat(l[0], dev, l[1]);
}

/// The node `from` bound at `at`, over an empty file made there.
fn bindNode(arena: Allocator, root: linux.fd_t, from: []const u8, at: []const u8) void {
    const file: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true };
    switch (openIn(root, z(arena, at[1..]), file, 0o666, 0)) {
        .fd => |f| _ = linux.close(f),
        .err => |e| fatal(about(arena, "make", at), @backingInt(e)),
    }
    _ = bindIn(arena, root, from, at, true);
}

/// Mounts `source` at `at` inside the overlay, `at` resolved inside it, and fails the step when
/// it cannot.
fn mountIn(
    arena: Allocator,
    root: linux.fd_t,
    at: []const u8,
    source: [*:0]const u8,
    fstype: [*:0]const u8,
    flags: u32,
    data: ?[*:0]const u8,
) void {
    const fd = targetIn(arena, root, at, true) orelse fatal(about(arena, "find", at), @as(u32, 2));
    defer _ = linux.close(fd);
    const d: usize = if (data) |p| @intFromPtr(p) else 0;
    check("mount", linux.mount(source, procFd(arena, fd), fstype, flags, d));
}

/// Binds the host's `host` at `at` inside the overlay, `at` resolved inside it. Whether it was
/// made; one that is `required` fails the step when it cannot be.
fn bindIn(
    arena: Allocator,
    root: linux.fd_t,
    host: []const u8,
    at: []const u8,
    required: bool,
) bool {
    const rel = z(arena, std.mem.trimStart(u8, at, "/"));
    const fd = switch (openIn(root, rel, .{ .ACCMODE = .RDONLY, .PATH = true }, 0, 0)) {
        .fd => |f| f,
        .err => |e| if (required) fatal(about(arena, "find", at), @backingInt(e)) else return false,
    };
    defer _ = linux.close(fd);
    const rc = linux.mount(z(arena, host), procFd(arena, fd), null, linux.MS.BIND, 0);
    if (required) check("bind a host path", rc);
    return linux.errno(rc) == .SUCCESS;
}

/// Binds the host's `path`, with every mount under it, at the same place inside, all of them
/// read-only, nosuid, nodev and noexec, in one `mount_setattr` over the cloned tree. A bind of
/// `path` alone is refused in a user namespace, since it would uncover what the mounts under it
/// hide, and a remount covers one mount at a time.
fn bindTreeReadOnly(arena: Allocator, root: linux.fd_t, path: []const u8) void {
    const tree = cloneTreeReadOnly(arena, linux.AT.FDCWD, path, path);
    defer _ = linux.close(tree);
    const target = targetIn(arena, root, path, true) orelse
        fatal(about(arena, "find", path), @as(u32, 2));
    defer _ = linux.close(target);
    moveTree(arena, tree, target, path);
}

/// A detached clone of the mount at `path` from `dirfd` ("" for `dirfd` itself), with every mount
/// under it, made read-only, nosuid, nodev and noexec; `what` names it when that fails the step.
fn cloneTreeReadOnly(
    arena: Allocator,
    dirfd: linux.fd_t,
    path: []const u8,
    what: []const u8,
) linux.fd_t {
    const open_tree_clone = 1;
    const at_recursive = 0x8000;
    const empty: u32 = if (path.len == 0) linux.AT.EMPTY_PATH else 0;
    const tree = linux.syscall3(
        .open_tree,
        fdArg(dirfd),
        @intFromPtr(z(arena, path)),
        open_tree_clone | at_recursive | linux.SOCK.CLOEXEC | empty,
    );
    check(about(arena, "clone the mount of", what), tree);
    var attr: MountAttr = .{ .set = 0x1 | 0x2 | 0x4 | 0x8 };
    check(about(arena, "make read-only", what), linux.syscall5(
        .mount_setattr,
        tree,
        @intFromPtr(""),
        linux.AT.EMPTY_PATH | at_recursive,
        @intFromPtr(&attr),
        @sizeOf(MountAttr),
    ));
    return @intCast(tree);
}

/// Mounts the detached `tree` on `target` (a file descriptor), and fails the step when it cannot.
fn moveTree(arena: Allocator, tree: linux.fd_t, target: linux.fd_t, what: []const u8) void {
    const move_mount_f_empty_path = 0x4;
    const move_mount_t_empty_path = 0x40;
    check(about(arena, "mount read-only", what), linux.syscall5(
        .move_mount,
        @as(usize, @intCast(tree)),
        @intFromPtr(""),
        @as(usize, @intCast(target)),
        @intFromPtr(""),
        move_mount_f_empty_path | move_mount_t_empty_path,
    ));
}

/// Remounts the bind at `at` with `add` (`MS.RDONLY`, `MS.NOSUID`, `MS.NODEV`), and fails the
/// step when it cannot. The mount's own flags go with it: in a user namespace, those a more
/// privileged one set (nosuid, nodev, noexec, the atime ones) are locked, and a remount that drops
/// any of them is refused, as runc found.
fn remountWith(arena: Allocator, root: linux.fd_t, at: []const u8, add: u32) void {
    const fd = targetIn(arena, root, at, false) orelse
        fatal(about(arena, "find", at), @as(u32, 2));
    defer _ = linux.close(fd);
    var st: [120]u8 align(8) = undefined;
    check("statfs a mount", linux.syscall2(.fstatfs, @as(usize, @intCast(fd)), @intFromPtr(&st)));
    // `struct statfs`'s `f_flags`, at the same place on x86_64 and aarch64.
    const st_flags = std.mem.readInt(u64, st[80..88], .little);
    var keep: u32 = 0;
    const same = [_]u32{
        linux.MS.NOSUID, linux.MS.NODEV, linux.MS.NOEXEC, linux.MS.NOATIME, linux.MS.NODIRATIME,
    };
    for (same) |f| {
        if (st_flags & f != 0) keep |= f;
    }
    const st_relatime = 4096;
    if (st_flags & st_relatime != 0) keep |= linux.MS.RELATIME;
    check("remount a bind", linux.mount(
        null,
        procFd(arena, fd),
        null,
        linux.MS.REMOUNT | linux.MS.BIND | add | keep,
        0,
    ));
}

fn targetIn(arena: Allocator, root: linux.fd_t, at: []const u8, dir: bool) ?linux.fd_t {
    const rel = z(arena, std.mem.trimStart(u8, at, "/"));
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = dir };
    return switch (openIn(root, rel, flags, 0, 0)) {
        .fd => |f| f,
        .err => null,
    };
}

/// `/proc/self/fd/<fd>`: what mount(2) takes for a target opened by `openIn`. It follows the link
/// to the directory or file itself, wherever a symlink a step left would have pointed.
fn procFd(arena: Allocator, fd: linux.fd_t) [*:0]const u8 {
    return z(arena, std.fmt.allocPrint(arena, "/proc/self/fd/{d}", .{fd}) catch oom());
}

/// Writes `f` into the overlay, `f.path` resolved inside it, its missing parents made root's,
/// 0755.
fn writeFileIn(arena: Allocator, root: linux.fd_t, f: Spec.File, owner: ?Spec.Container.Owner) void {
    const fd = createIn(arena, root, f.path, f.mode, true);
    defer _ = linux.close(fd);
    writeAll(fd, f.contents);
    if (owner) |o| check(about(arena, "give the step's user", f.path), linux.fchown(fd, o.uid, o.gid));
}

/// A secret file (`Spec.File.keep` false): written to the step's tmpfs (`secrets_dir`), and bound
/// at `f.path` over an empty file made in the overlay, so the overlay's upper layer, on the
/// store's disk, never holds its contents.
fn bindSecretIn(arena: Allocator, root: linux.fd_t, f: Spec.File, i: usize) void {
    const held = z(arena, std.fmt.allocPrint(arena, secrets_dir ++ "/{d}", .{i}) catch oom());
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const fd = linux.open(held, flags, f.mode);
    check("write a secret file for the step", fd);
    writeAll(@intCast(fd), f.contents);
    _ = linux.close(@intCast(fd));
    const at = createIn(arena, root, f.path, f.mode, false);
    defer _ = linux.close(at);
    const rc = linux.mount(held, procFd(arena, at), null, linux.MS.BIND, 0);
    check("bind a secret file for the step", rc);
    if (f.read_only) remountWith(arena, root, f.path, linux.MS.RDONLY | linux.MS.NOSUID | linux.MS.NODEV);
}

/// A build's secret (`Spec.File.build_secret`): its value written to the step's tmpfs
/// (`secrets_dir`) as the RUN asked (its owner only on a root runner, `owned`: a rootless job has
/// one id), and bound read-only, nosuid, nodev and noexec at `f.path` in the container's root,
/// resolved inside it: over the image's file there, or over an empty one made for it with the
/// directories missing on the way. What was made goes in `stubs`, deepest last, removed when
/// the step ends, as BuildKit removes its mount stubs, so the RUN's layer has none of it.
fn bindBuildSecretIn(
    arena: Allocator,
    root: linux.fd_t,
    f: Spec.File,
    i: usize,
    owned: bool,
    stubs: *std.ArrayList([]const u8),
) void {
    const dec = std.base64.standard.Decoder;
    const einval: u32 = 22;
    const size = dec.calcSizeForSlice(f.contents) catch fatal("read a secret for the step", einval);
    const value = arena.alloc(u8, size) catch oom();
    defer std.crypto.secureZero(u8, value);
    dec.decode(value, f.contents) catch fatal("read a secret for the step", einval);
    const held = z(arena, std.fmt.allocPrint(arena, secrets_dir ++ "/{d}", .{i}) catch oom());
    const new: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const rc = linux.open(held, new, 0o400);
    check("write a secret file for the step", rc);
    const ebadf: u32 = 9;
    const fd = std.math.cast(linux.fd_t, rc) orelse fatal("write a secret file for the step", ebadf);
    writeAll(fd, value);
    const chown_rc = linux.fchown(fd, f.uid, f.gid);
    if (owned) check(about(arena, "give its owner to the secret at", f.path), chown_rc);
    check(about(arena, "give its mode to the secret at", f.path), linux.fchmod(fd, f.mode));
    _ = linux.close(fd);

    const rel = std.mem.trim(u8, f.path, "/");
    var start: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, start, '/')) |slash| : (start = slash + 1) {
        const parent = dirIn(arena, root, rel[0..start]) orelse continue;
        defer _ = linux.close(parent);
        if (linux.errno(linux.mkdirat(parent, z(arena, rel[start..slash]), 0o755)) == .SUCCESS)
            stubs.append(arena, rel[0..slash]) catch oom();
    }
    const stub: linux.O = .{ .ACCMODE = .RDONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true };
    const at = switch (openIn(root, z(arena, rel), stub, 0o400, 0)) {
        .fd => |made| blk: {
            stubs.append(arena, rel) catch oom();
            break :blk made;
        },
        .err => |e| if (e == .EXIST)
            targetIn(arena, root, rel, false) orelse
                fatal(about(arena, "find the secret's target", f.path), @as(u32, 2))
        else
            fatal(about(arena, "make the secret's target", f.path), @backingInt(e)),
    };
    defer _ = linux.close(at);
    const bound = linux.mount(held, procFd(arena, at), null, linux.MS.BIND, 0);
    check(about(arena, "bind the secret at", f.path), bound);
    const ms = linux.MS;
    remountWith(arena, root, f.path, ms.RDONLY | ms.NOSUID | ms.NODEV | ms.NOEXEC);
}

/// The bind at `path` under `root` (a secret file's) unmounted, reached through `own_fds` (this
/// process's /proc/self/fd, opened before the step's `pivot_root` made `/proc` the step's):
/// umount2 has no `*at` form, so the fd's magic link is named relative to that directory, and
/// the working directory put back after.
fn unbindIn(arena: Allocator, root: linux.fd_t, own_fds: linux.fd_t, path: []const u8) void {
    const fd = targetIn(arena, root, path, false) orelse return;
    defer _ = linux.close(fd);
    const dir: linux.O = .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true };
    // An error is past any fd's number: no fd, and nothing unmounted.
    const here = std.math.cast(linux.fd_t, linux.open(".", dir, 0)) orelse return;
    defer _ = linux.close(here);
    if (linux.errno(linux.fchdir(own_fds)) != .SUCCESS) return;
    const name = std.fmt.allocPrint(arena, "{d}", .{fd}) catch oom();
    _ = linux.umount2(z(arena, name), linux.MNT.DETACH);
    check("return to the helper's working directory", linux.fchdir(here));
}

/// `path` under `root` removed, a file or an empty directory; left as it is otherwise.
fn removeIn(arena: Allocator, root: linux.fd_t, path: []const u8) void {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const parent = dirIn(arena, root, if (slash) |s| path[0..s] else "") orelse return;
    defer _ = linux.close(parent);
    const name = z(arena, if (slash) |s| path[s + 1 ..] else path);
    if (linux.errno(linux.unlinkat(parent, name, linux.AT.REMOVEDIR)) == .NOTDIR)
        _ = linux.unlinkat(parent, name, 0);
}

/// Opens `path` in the overlay for writing, made if missing (emptied when `truncate`), its
/// missing parents made root's with mode 0755; never through a symlink at its end, and never
/// anything but a regular file.
fn createIn(
    arena: Allocator,
    root: linux.fd_t,
    path: []const u8,
    mode: u32,
    truncate: bool,
) linux.fd_t {
    const rel = std.mem.trimStart(u8, path, "/");
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, i, '/')) |slash| : (i = slash + 1) {
        const parent = dirIn(arena, root, rel[0..i]) orelse continue;
        defer _ = linux.close(parent);
        _ = linux.mkdirat(parent, z(arena, rel[i..slash]), 0o755);
    }
    const fd = switch (openIn(root, z(arena, rel), .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .TRUNC = truncate,
        .NOFOLLOW = true,
    }, mode, 0)) {
        .fd => |fd| fd,
        // A pipe nobody reads, or a socket.
        .err => |e| if (e == .NXIO)
            notRegular(arena, path)
        else
            fatal("write a file for the step", @backingInt(e)),
    };
    if (kindOf(fd) != linux.S.IFREG) notRegular(arena, path);
    return fd;
}

fn notRegular(arena: Allocator, path: []const u8) noreturn {
    refused(arena, "{s} is not a regular file, as an earlier step left it, so the runner cannot " ++
        "write it", .{path});
}

fn writeAll(fd: linux.fd_t, contents: []const u8) void {
    var done: usize = 0;
    while (done < contents.len) {
        const rc = linux.write(fd, contents[done..].ptr, contents.len - done);
        check("write a file for the step", rc);
        done += rc;
    }
}

fn enterUserns() void {
    const uid = linux.getuid();
    const gid = linux.getgid();
    check("unshare(user, mount)", linux.unshare(linux.CLONE.NEWUSER | linux.CLONE.NEWNS));
    var buf: [64]u8 = undefined;
    writeProc("/proc/self/setgroups", "deny");
    writeProc("/proc/self/uid_map", std.fmt.bufPrint(&buf, "0 {d} 1", .{uid}) catch unreachable);
    writeProc("/proc/self/gid_map", std.fmt.bufPrint(&buf, "0 {d} 1", .{gid}) catch unreachable);
}

fn writeProc(path: [*:0]const u8, text: []const u8) void {
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    check("open a user namespace map", fd);
    defer _ = linux.close(@intCast(fd));
    check("write a user namespace map", linux.write(@intCast(fd), text.ptr, text.len));
}

/// The env, with HOME from the image's /etc/passwd when it has none, as runc sets it.
fn withHome(arena: Allocator, root: linux.fd_t, spec: Spec) []const []const u8 {
    for (spec.env) |e| if (std.mem.startsWith(u8, e, "HOME=")) return spec.env;
    const home = passwdHome(arena, root, spec.uid) orelse "/";
    const extra = std.fmt.allocPrint(arena, "HOME={s}", .{home}) catch oom();
    return std.mem.concat(arena, []const u8, &.{ spec.env, &.{extra} }) catch oom();
}

/// The home directory of `uid` in /etc/passwd as the step sees it.
fn passwdHome(arena: Allocator, root: linux.fd_t, uid: u32) ?[]const u8 {
    const fd = switch (openIn(root, "etc/passwd", .{ .ACCMODE = .RDONLY }, 0, 0)) {
        .fd => |f| f,
        .err => return null,
    };
    defer _ = linux.close(fd);
    const buf = arena.alloc(u8, 256 * 1024) catch return null;
    const n = linux.read(fd, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return homeOf(buf[0..n], uid);
}

/// `uid`'s home directory in the text of an /etc/passwd.
pub fn homeOf(passwd: []const u8, uid: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        var f: [7][]const u8 = undefined;
        var i: usize = 0;
        while (fields.next()) |v| : (i += 1) {
            if (i == f.len) break;
            f[i] = v;
        }
        if (i < 6) continue;
        const id = std.fmt.parseInt(u32, f[2], 10) catch continue;
        if (id == uid) return f[5];
    }
    return null;
}

pub fn z(arena: Allocator, s: []const u8) [*:0]const u8 {
    return (arena.dupeSentinel(u8, s, 0) catch oom()).ptr;
}

pub fn zList(arena: Allocator, items: []const []const u8) [*:null]const ?[*:0]const u8 {
    const out = arena.allocSentinel(?[*:0]const u8, items.len, null) catch oom();
    for (items, out) |s, *o| o.* = z(arena, s);
    return out.ptr;
}

/// A failed system call ends the helper with the reason on its stderr, which the runner reports
/// as the sandbox's failure, not the step's.
pub fn check(what: []const u8, rc: usize) void {
    const e = linux.errno(rc);
    if (e != .SUCCESS) fatal(what, @backingInt(e));
}

/// `check`, and what the call gave: a descriptor or a pid.
fn checked(what: []const u8, rc: usize) i32 {
    check(what, rc);
    return std.math.cast(i32, rc) orelse fatal(what, @as(u32, 75));
}

/// A wait status as the `W` macros take it.
fn waitStatus(status: i32) u32 {
    return @as(u32, @bitCast(status));
}

/// A descriptor as a system call's argument, `AT.FDCWD` included.
fn fdArg(fd: linux.fd_t) usize {
    return @bitCast(@as(isize, fd));
}

/// "<what> <path>", for `fatal`.
pub fn about(arena: Allocator, what: []const u8, path: []const u8) []const u8 {
    return std.fmt.allocPrint(arena, "{s} {s}", .{ what, path }) catch what;
}

pub fn fatal(what: []const u8, code: anytype) noreturn {
    var buf: [512]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "native step: {s} failed (errno {d})\n", .{
        what,
        code,
    }) catch "native step: failed\n";
    _ = linux.write(2, msg.ptr, msg.len);
    linux.exit_group(125);
}

pub fn oom() noreturn {
    fatal("allocate", @as(u32, 12));
}

test "an overlay asks for no redirects or metacopy, where the kernel lets it" {
    try std.testing.expectEqualStrings(",redirect_dir=off,metacopy=off", overlayFeatures(false));
    // The kernel fails a mount with `userxattr` and `redirect_dir=off` (Linux 7.0).
    try std.testing.expectEqualStrings(",userxattr", overlayFeatures(true));
}

test "a link anywhere below a cache volume's root is refused, and above it is the operator's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "store/volumes/key/runner/deeper");
    try tmp.dir.createDirPath(io, "store/volumes/other-repo/runner");
    try tmp.dir.createDirPath(io, "elsewhere/runner");
    // The operator's store behind a link, as `/var/lib` on another disk is.
    try tmp.dir.symLink(io, "store", "linked-store", .{});
    // What a job in the outer volume can plant at the last name, and one on the way to it, which
    // no job reaches today.
    // Out of the root, and more to the point inside it, at another repository's volume, which
    // staying in the root alone would allow.
    try tmp.dir.symLink(io, "../../../elsewhere", "store/volumes/key/last", .{});
    try tmp.dir.symLink(io, "other-repo", "store/volumes/middle", .{});
    try tmp.dir.symLink(io, "../other-repo/runner", "store/volumes/key/neighbour", .{});
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPathFile(io, ".", &buf);
    const base = buf[0..n];
    const root = try std.fmt.allocPrint(arena, "{s}/store/volumes", .{base});
    const linked = try std.fmt.allocPrint(arena, "{s}/linked-store/volumes", .{base});
    for ([_][]const u8{ root, linked }) |r| {
        const ok = openVolume(arena, r, try std.fmt.allocPrint(arena, "{s}/key/runner", .{r}));
        try std.testing.expect(ok == .fd);
        _ = linux.close(ok.fd);
        const deep = openVolume(arena, r, try std.fmt.allocPrint(arena, "{s}/key/runner/deeper", .{r}));
        try std.testing.expect(deep == .fd);
        _ = linux.close(deep.fd);
    }
    const last = openVolume(arena, root, try std.fmt.allocPrint(arena, "{s}/key/last", .{root}));
    try std.testing.expect(last == .err);
    const middle = openVolume(arena, root, try std.fmt.allocPrint(arena, "{s}/middle/runner", .{root}));
    try std.testing.expect(middle == .err);
    const neighbour = openVolume(arena, root, try std.fmt.allocPrint(arena, "{s}/key/neighbour", .{root}));
    try std.testing.expect(neighbour == .err);
}

test "homeOf reads the home directory of a uid from /etc/passwd" {
    const passwd = "root:x:0:0:root:/root:/bin/bash\n" ++
        "daemon:x:1:1:daemon:/usr/sbin:/usr/sbin/nologin\n" ++
        "runner:x:1001:1001::/home/runner:/bin/bash\n";
    try std.testing.expectEqualStrings("/root", homeOf(passwd, 0).?);
    try std.testing.expectEqualStrings("/home/runner", homeOf(passwd, 1001).?);
    try std.testing.expect(homeOf(passwd, 7) == null);
    try std.testing.expect(homeOf("garbage", 0) == null);
}

/// Renames a file back and forth in `dir` until `stop`, to race what follows a `..`.
fn renameUntil(dir: linux.fd_t, stop: *std.atomic.Value(bool)) void {
    while (!stop.load(.monotonic)) {
        _ = linux.renameat(dir, "a", dir, "b");
        _ = linux.renameat(dir, "b", dir, "a");
    }
}

test "openIn: a rename elsewhere on the machine does not fail a `..` on the way" {
    // Valgrind runs one thread at a time, and threads this busy never hand it over: the job's 45
    // minutes pass with the test on its first open. It is a race, which memcheck would not see.
    if (std.valgrind.runningOnValgrind() != 0) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "busy");
    try tmp.dir.writeFile(io, .{ .sub_path = "busy/a", .data = "" });
    try tmp.dir.symLink(io, "/../../..", "root/up", .{});
    const root = try tmp.dir.openDir(io, "root", .{});
    defer root.close(io);
    const busy = try tmp.dir.openDir(io, "busy", .{});
    defer busy.close(io);

    var stop: std.atomic.Value(bool) = .init(false);
    var threads: [2]std.Thread = undefined;
    for (&threads) |*t| t.* = try .spawn(.{}, renameUntil, .{ busy.handle, &stop });
    defer for (threads) |t| t.join();
    defer stop.store(true, .monotonic);

    const flags: linux.O = .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .PATH = true };
    for (0..20_000) |_| switch (openIn(root.handle, "up", flags, 0, 0)) {
        .fd => |fd| _ = linux.close(fd),
        .err => |e| return std.debug.panic("openIn through a `..`: {t}", .{e}),
    };
}

test "readIn reads inside a layer: no symlink is followed, and a whiteout is told apart" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "layer/github");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "host secret" });
    try tmp.dir.writeFile(io, .{ .sub_path = "layer/github/ok", .data = "fine" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const outside = try std.fmt.allocPrint(arena, "{s}/outside", .{root});
    // A step's symlinks to the host's files, by absolute path and by `..`.
    try tmp.dir.symLink(io, outside, "layer/github/abs", .{});
    try tmp.dir.symLink(io, "../../outside", "layer/github/rel", .{});
    try tmp.dir.symLink(io, "/", "layer/github/dir", .{});
    const layer = try std.fmt.allocPrint(arena, "{s}/layer", .{root});
    try std.testing.expectEqualStrings("fine", (try readIn(arena, layer, "/github/ok", 1024)).text);
    for ([_][]const u8{ "/github/abs", "/github/rel", "/github/dir/outside", "/../outside" }) |p|
        try std.testing.expect(try readIn(arena, layer, p, 1024) == .missing);
    try std.testing.expect(try readIn(arena, layer, "/github/ok", 2) == .missing);
}

test "a stack limit Zig's start raised goes back to 8 MiB, and any other stays" {
    const mib: u64 = 1024 * 1024;
    const inf = linux.RLIM.INFINITY;
    const raised: ?u64 = 16 * mib;
    // Raised from 8 MiB (or less) under an unlimited or a higher hard limit: back to 8 MiB.
    try std.testing.expectEqual(@as(?u64, 8 * mib), stackLimitFor(.{ .cur = 16 * mib, .max = inf }, raised));
    try std.testing.expectEqual(@as(?u64, 8 * mib), stackLimitFor(.{ .cur = 16 * mib, .max = 64 * mib }, raised));
    // Raised only as far as a hard limit of 12 MiB allowed.
    try std.testing.expectEqual(@as(?u64, 8 * mib), stackLimitFor(.{ .cur = 12 * mib, .max = 12 * mib }, raised));
    // Not what the raise makes: unlimited, an operator's 32 MiB, 8 MiB or less already.
    try std.testing.expectEqual(@as(?u64, null), stackLimitFor(.{ .cur = inf, .max = inf }, raised));
    try std.testing.expectEqual(@as(?u64, null), stackLimitFor(.{ .cur = 32 * mib, .max = inf }, raised));
    try std.testing.expectEqual(@as(?u64, null), stackLimitFor(.{ .cur = 8 * mib, .max = inf }, raised));
    try std.testing.expectEqual(@as(?u64, null), stackLimitFor(.{ .cur = 4 * mib, .max = 4 * mib }, raised));
    // A binary with no stack size asks for no raise.
    try std.testing.expectEqual(@as(?u64, null), stackLimitFor(.{ .cur = 16 * mib, .max = inf }, null));
    // This binary's is Zig's default, which the runner's shares.
    try std.testing.expectEqual(@as(?u64, 16 * mib), gnuStackBytes());
}

test "a step's oom_score_adj is GitHub's 500, or the env's within -1000 to 1000, never lowered" {
    const name = "PIPELINE_JOB_OOMSCOREADJ=";
    try std.testing.expectEqual(@as(i32, 500), pickOomScoreAdj(&.{"A=b"}, 0));
    try std.testing.expectEqual(@as(i32, 300), pickOomScoreAdj(&.{name ++ "300"}, 0));
    try std.testing.expectEqual(@as(i32, 1000), pickOomScoreAdj(&.{name ++ "1000"}, 0));
    // Out of range or not a number: 500, as upstream.
    for ([_][]const u8{ name ++ "1001", name ++ "-1001", name ++ "lots", name }) |bad|
        try std.testing.expectEqual(@as(i32, 500), pickOomScoreAdj(&.{bad}, 0));
    // Not below the runner's own: a negative or low value from a workflow is only a request.
    try std.testing.expectEqual(@as(i32, 0), pickOomScoreAdj(&.{name ++ "-1000"}, 0));
    try std.testing.expectEqual(@as(i32, 200), pickOomScoreAdj(&.{name ++ "100"}, 200));
    try std.testing.expectEqual(@as(i32, 500), pickOomScoreAdj(&.{}, -500));
}

test "a host path swapped for a symlink after its check fails to open, wherever on its way" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    for ([_][]const u8{ "allowed/mid/sub", "outside/sub" }) |d| try tmp.dir.createDirPath(io, d);
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const sub = try std.fmt.allocPrint(arena, "{s}/allowed/mid/sub", .{base});
    // Checked: the canonical path `host_paths.resolve` gave the runner opens.
    const ok = openHostPath(arena, sub);
    try std.testing.expect(ok == .fd);
    _ = linux.close(ok.fd);
    // Then the last name swapped for a link out of the allowed directory: the open fails.
    try tmp.dir.rename("allowed/mid/sub", tmp.dir, "allowed/mid/was-sub", io);
    try tmp.dir.symLink(io, "../../outside/sub", "allowed/mid/sub", .{});
    const last = openHostPath(arena, sub);
    try std.testing.expect(last == .err and last.err == .LOOP);
    // And a name on the way.
    try tmp.dir.deleteFile(io, "allowed/mid/sub");
    try tmp.dir.rename("allowed/mid/was-sub", tmp.dir, "allowed/mid/sub", io);
    try tmp.dir.rename("allowed/mid", tmp.dir, "allowed/was-mid", io);
    try tmp.dir.symLink(io, "../outside", "allowed/mid", .{});
    const middle = openHostPath(arena, sub);
    try std.testing.expect(middle == .err and middle.err == .LOOP);
}

test "sandbox: a TTY's master goes over the socket as SCM_RIGHTS, and a message of any other kind gives no descriptor" {
    var pair: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0, &pair)));
    defer for (pair) |p| {
        _ = linux.close(p);
    };
    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer _ = linux.close(pipe[0]);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(sendFd(pair[1], pipe[1])));
    _ = linux.close(pipe[1]);
    const got = recvFd(pair[0]) orelse return error.TestUnexpectedResult;
    // The descriptor that came is the pipe's write end: what is written to it is read at the other.
    try std.testing.expectEqual(@as(usize, 2), linux.write(got, "hi", 2));
    _ = linux.close(got);
    var buf: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), linux.read(pipe[0], &buf, buf.len));
    try std.testing.expectEqualStrings("hi", buf[0..2]);
    // The other end closed with nothing sent: no descriptor.
    _ = linux.close(pair[1]);
    pair[1] = -1;
    try std.testing.expectEqual(@as(?linux.fd_t, null), recvFd(pair[0]));
    // Too short, or not SCM_RIGHTS.
    try std.testing.expectEqual(@as(?linux.fd_t, null), fdIn(&.{ 1, 2, 3 }));
    var other: [cmsg_space]u8 = @splat(0);
    std.mem.writeInt(i32, other[@offsetOf(linux.cmsghdr, "level")..][0..4], linux.SOL.SOCKET, native_endian);
    std.mem.writeInt(i32, other[@offsetOf(linux.cmsghdr, "type")..][0..4], linux.SCM.CREDENTIALS, native_endian);
    try std.testing.expectEqual(@as(?linux.fd_t, null), fdIn(&other));
}

test "a helper that has yet to be told its program is found, and hears a signal only once it was" {
    const io = std.testing.io;
    var fds: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    defer _ = linux.close(fds[0]);
    var r: Running = .{};
    try std.testing.expect(r.helperOf(io) == null);
    // This process stands in for the helper.
    const rc = linux.pidfd_open(linux.getpid(), 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    r.spawned(io, linux.getpid(), std.math.cast(linux.fd_t, rc).?);
    const h = r.helperOf(io) orelse return error.TestUnexpectedResult;
    _ = linux.close(h.pidfd);
    try std.testing.expectEqual(linux.getpid(), h.pid);
    try std.testing.expect(!r.warn(io, .TERM) and !r.hasBegun(io));
    r.begin(io, .{ .handle = fds[1], .flags = .{ .nonblocking = false } });
    try std.testing.expect(r.warn(io, .TERM) and r.hasBegun(io));
    r.end(io);
    try std.testing.expect(r.helperOf(io) == null);
}
