//! Docker actions on the native backend: a `docker://` step runs in its image's filesystem
//! (`images.zig`) as a sandbox of its own (`sandbox.Spec.Container`), with the job's workspace and
//! its file-command, home and workflow directories bound in at the paths GitHub binds them
//! (`shares`), its command started as `docker run` starts it.
//!
//! Everything about what the action gets is the shared step code's (`steps/docker.zig`): its
//! argv (`Exec.containerArgv`), its env (`Exec.containerEnv`), the step's log group, the file
//! commands applied (`Exec.collect`). The workspace is bound, as GitHub's `docker run -v` binds
//! it, so what the action writes lands in the job's next layer without a copy; and the runner
//! itself writes the step's markers around the output and makes the file-command files before
//! and combines them after, since the image may have no shell. No shell or busybox enters the
//! image.

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const job_mod = @import("../job.zig");
const job_steps = @import("../steps.zig");
const Backend = @import("Backend.zig");
const sandbox = @import("sandbox.zig");
const images = @import("images.zig");
const expr = @import("../expr.zig");
const Exec = @import("../steps/Exec.zig");
const SpanDemux = @import("../steps/JobLog.zig").SpanDemux;
const scripts = @import("../steps/scripts.zig");
const dockerfile = @import("dockerfile.zig");
const docker_images = @import("docker_images.zig");
const Store = @import("Store.zig");
const layers = @import("layers.zig");
const layer_view = @import("layer_view.zig");
const net_client = @import("../net_client.zig");
const http = @import("../github/http.zig");
const registry = @import("oci/registry.zig");
const Sha256 = @import("../sha256.zig").Sha256;
const volumes = @import("volumes.zig");
const container_options = @import("container_options.zig");

const Allocator = std.mem.Allocator;

/// Where GitHub binds a Docker action's directories (`ContainerActionHandler.cs`): the workspace,
/// and the home, workflow and file-command directories, which every Docker action of the job
/// shares. In the job's overlay the last three are at the same paths: the file commands and the
/// event are where the job's `run:` steps have them, and /github/home is kept for the next
/// Docker action as GitHub keeps `_github_home`.
fn shares(arena: Allocator, workspace: []const u8) ![]const sandbox.Spec.Container.Share {
    return arena.dupe(sandbox.Spec.Container.Share, &.{
        .{ .from = workspace, .at = job_steps.docker_workspace },
        .{ .from = job_steps.docker_home, .at = job_steps.docker_home },
        .{ .from = scripts.fc_dir, .at = scripts.fc_dir },
        .{ .from = job_steps.event_dir, .at = job_steps.event_dir },
    });
}

/// Who a Docker action's image runs as, resolved as Docker resolves its `USER`.
const ImageUser = struct { uid: u32, gid: u32, groups: []const u32 };

/// `path` in an image's layers, `lowers` top first: the first layer that has it, "" when none
/// does or one deletes it. The image's own links are followed, inside it.
fn textInLayers(arena: Allocator, lowers: []const []const u8, path: []const u8) []const u8 {
    for (lowers) |layer| switch (sandbox.readFollowingIn(arena, layer, path, 4 << 20) catch return "") {
        .text => |t| return t,
        .whiteout => return "",
        .missing => {},
    };
    return "";
}

/// The image's `USER` (`user`, not root: `images.runsAsRoot`) as ids the job reaches, from the
/// image's /etc/passwd and /etc/group (a name there, or a number; `images.userIds`), or why it
/// cannot be: a name the image does not have (`docker run` refuses it as well), or ids past the
/// job's range, which only root outside could give (`Backend.ids_per_slot`).
fn resolveUser(arena: Allocator, lowers: []const []const u8, user: []const u8) !union(enum) {
    ok: ImageUser,
    refused: []const u8,
} {
    const passwd = textInLayers(arena, lowers, "/etc/passwd");
    const group = textInLayers(arena, lowers, "/etc/group");
    const ids = images.userIds(user, passwd, group) orelse return .{ .refused = try std.fmt.allocPrint(
        arena,
        "the image's USER {s} is not in its /etc/passwd or /etc/group",
        .{user},
    ) };
    if (ids.uid >= Backend.ids_per_slot or ids.gid >= Backend.ids_per_slot) return .{
        .refused = try std.fmt.allocPrint(arena, "the image's USER {s} is uid {d} and gid {d}, " ++
            "and a job has the ids below {d} only", .{ user, ids.uid, ids.gid, Backend.ids_per_slot }),
    };
    return .{ .ok = .{
        .uid = ids.uid,
        .gid = ids.gid,
        .groups = try Backend.mappedGroups(arena, try images.supplementaryGroups(arena, passwd, group, user)),
    } };
}

/// Who an image run as `user` runs as, or why it cannot be run natively: root always can; another
/// user only on a root runner (the shares are idmapped, `sandbox.Spec.Container.owner`), and one
/// the image has. Resolved once, so what is checked is what is used.
fn userCheck(arena: Allocator, lowers: []const []const u8, ref: []const u8, user: []const u8) !union(enum) {
    root,
    ok: ImageUser,
    refused: []const u8,
} {
    if (images.runsAsRoot(user)) return .root;
    if (std.os.linux.geteuid() != 0) return .{ .refused = try std.fmt.allocPrint(arena, "the image " ++
        "{s} runs as USER {s}, and a rootless runner's Docker actions run as root only", .{ ref, user }) };
    return switch (try resolveUser(arena, lowers, user)) {
        .ok => |u| .{ .ok = u },
        .refused => |why| .{ .refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ ref, why }) },
    };
}

test "userCheck resolves the user once: root is root, and a name the image lacks is refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expect((try userCheck(arena, &.{}, "img", "")) == .root);
    try std.testing.expect((try userCheck(arena, &.{}, "img", "root")) == .root);
    // Rootless: refused for the runner; as root: for the image having no such user. Never `.ok`.
    try std.testing.expect((try userCheck(arena, &.{}, "img", "nobody-here")) == .refused);
    try std.testing.expect((try userReason(arena, &.{}, "img", "nobody-here")) != null);
}

/// Why an image run as `user` cannot be run natively, or null (`userCheck`).
pub fn userReason(arena: Allocator, lowers: []const []const u8, ref: []const u8, user: []const u8) !?[]const u8 {
    return switch (try userCheck(arena, lowers, ref, user)) {
        .root, .ok => null,
        .refused => |why| why,
    };
}

/// Why a job's Docker actions cannot run natively yet, or null: each `docker://` step's image
/// must be pulled natively (`find`) and its `USER` one the job's ids reach (`userReason`).
/// `Backend.unsupported` leaves these steps to this, since it needs the image's config.
pub fn unsupported(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    job: job_mod.Job,
    cfg: Backend.Config,
) !?[]const u8 {
    const deny = Backend.denied(std.os.linux.geteuid() == 0, cfg.registry_loopback);
    for (job.steps) |step| {
        const d = switch (step.action) {
            .docker => |d| d,
            else => continue,
        };
        // A step that never runs (`if: false`) pulls nothing: a failed pull would fail the whole
        // job for an image no step uses (#351). A step that may run is pulled: the job cannot
        // start without it.
        if (try expr.neverTrue(arena, step.condition)) continue;
        switch (try find(arena, gpa, io, cfg.images, cfg.store, d.image, deny, cfg.image_tag_ttl_s, null)) {
            .missing => |why| return why,
            // GitHub's documentation asks for root ("Docker actions must be run by the default
            // Docker user"); another USER would need the directories it writes, which here are
            // idmapped shares of the workspace.
            .image => |img| if (try userReason(arena, &.{img.rootfs}, d.image, img.user)) |why|
                return why,
        }
    }
    return null;
}

/// `ref`'s image: pulled natively into the store at `store` (`Backend.pullAt`), or from the
/// tests' directory when `dir` is set (`images.lookup`). A pull that fails is `missing`, with why.
/// `held` is the job's list of locks (`Backend.held`), which keeps the image from eviction until
/// the job ends; null when no job will use it.
pub fn find(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    dir: []const u8,
    store: []const u8,
    ref: []const u8,
    deny: net_client.Deny,
    tag_ttl_s: u32,
    held: ?*std.ArrayList(std.Io.File),
) !images.Found {
    return findWith(arena, gpa, io, dir, store, ref, tag_ttl_s, held, null, null, deny);
}

/// `find` with the credentials of whoever asked (`creds`, and `tokens` for a token challenge;
/// `oci.Request`), which go to the registry and its token service alone.
fn findWith(
    arena: Allocator,
    gpa: Allocator,
    io: std.Io,
    dir: []const u8,
    store: []const u8,
    ref: []const u8,
    tag_ttl_s: u32,
    held: ?*std.ArrayList(std.Io.File),
    creds: ?registry.Credentials,
    tokens: ?*registry.TokenSource,
    deny: net_client.Deny,
) !images.Found {
    if (dir.len > 0) return images.lookup(arena, io, dir, ref);
    var why: []const u8 = "";
    const owners = std.os.linux.geteuid() == 0;
    const img = Backend.pullAt(arena, gpa, io, store, owners, ref, creds, tokens, deny, tag_ttl_s, &why) catch |e| {
        if (e == error.Canceled) return e;
        return .{ .missing = try std.fmt.allocPrint(arena, "the image {s} could not be pulled " ++
            "natively: {s}", .{ ref, if (why.len > 0) why else @errorName(e) }) };
    };
    if (held) |h| h.append(arena, img.lock) catch |e| {
        img.lock.close(io);
        return e;
    } else img.lock.close(io);
    return .{ .image = images.fromPulled(arena, io, img.rootfs, img.digest, img.manifest) catch |e| {
        if (e == error.Canceled) return e;
        return .{ .missing = try std.fmt.allocPrint(arena, "the image {s} has a config the " ++
            "runner cannot read", .{ref}) };
    } };
}

/// `Exec.runContainer` on the native backend: the action's command run as step `num` in its
/// image, its output streamed into the step's log, its file commands applied. Null when it
/// cannot run (the step failed and logged); `error.RunnerFailed` with `x.err_msg` when the
/// sandbox failed or the step was stopped.
pub fn run(
    b: *Backend,
    x: *Exec,
    num: u32,
    dr: Exec.DockerRun,
    state: []const job_mod.EnvVar,
) !?Exec.Out {
    const arena = b.arena;
    var img_lowers: []const []const u8 = &.{};
    const ref, const img = switch (dr.image) {
        .pull => |r| .{ r, switch (try find(arena, b.gpa, b.io, b.images_dir, b.store_cfg.root, r, b.deniedToJob(), b.image_tag_ttl_s, &b.held)) {
            .image => |i| i,
            .missing => |why| {
                _ = try x.actionFailed(num, "could not pull {s} for {s}: {s}", .{ r, dr.label, why });
                return null;
            },
        } },
        .build => |bd| switch (try buildImage(b, bd)) {
            .image => |built| blk: {
                img_lowers = built.lowers;
                break :blk .{ bd.dockerfile, built.config };
            },
            .failed => |why| {
                _ = try x.actionFailed(num, "could not build {s} of {s}: {s}", .{
                    bd.dockerfile,
                    dr.label,
                    why,
                });
                return null;
            },
        },
    };
    if (img_lowers.len == 0) img_lowers = try arena.dupe([]const u8, &.{img.rootfs});
    // Another USER than root: the shares are theirs for the step (`sandbox.Spec.Container.owner`).
    var step_user: ImageUser = .{ .uid = 0, .gid = 0, .groups = &.{} };
    var owner: ?sandbox.Spec.Container.Owner = null;
    if (!images.runsAsRoot(img.user)) {
        switch (try userCheck(arena, img_lowers, ref, img.user)) {
            .refused => |w| {
                _ = try x.actionFailed(num, "{s}: {s}", .{ dr.label, w });
                return null;
            },
            .ok => |u| step_user = u,
            .root => {},
        }
        if (b.how.userns != .mapped) {
            _ = try x.actionFailed(num, "{s}: a rootless runner's Docker actions run as root " ++
                "only", .{dr.label});
            return null;
        }
        owner = .{
            .uid = step_user.uid,
            .gid = step_user.gid,
            .groups = step_user.groups,
            .job_uid = b.uid,
            .job_gid = b.gid,
        };
    }
    const info: Exec.ImageInfo = .{
        .id = ref,
        .entrypoint = img.entrypoint,
        .cmd = img.cmd,
        .user = img.user,
    };
    const argv = (try x.containerArgv(num, dr, info)) orelse return null;
    const fc = x.next_fc;
    x.next_fc += 1;
    const env = try processEnv(arena, x, dr, img, state, fc);

    // The file commands made empty, and the event payload, in the job's overlay under the
    // directories the container shares, as GitHub's runner makes them before `docker run`.
    var files: std.ArrayList(sandbox.Spec.File) = .empty;
    for (scripts.fc_kinds) |k| try files.append(arena, .{
        .path = try scripts.fcPath(arena, k, fc),
        .contents = "",
        .mode = 0o644,
        .keep = true,
        .own = true,
    });
    try files.append(arena, .{
        .path = job_steps.event_path,
        .contents = try x.ev.eventJson(),
        .mode = 0o644,
        .keep = true,
        .own = true,
    });

    // The container's own layer goes when the step ends; what it shares is the job's.
    const upper = try std.fmt.allocPrint(arena, "CU{d}", .{fc});
    const upper_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, upper });
    const cwd = std.Io.Dir.cwd();
    for ([_][]const u8{ upper, "CW", "C" }) |d|
        try cwd.createDirPath(b.io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, d }));
    defer Backend.removeTree(arena, b.io, upper_path);
    if (b.how.userns == .mapped) {
        const p = try arena.dupeSentinel(u8, upper_path, 0);
        // The container's root's: over a kept sandbox, its ids and the job's user's are exchanged
        // (`sandbox.swappedUserns`), and that user may be root.
        const root: u32 = if (b.kept != null and b.uid == 0) step_user.uid else 0;
        const root_gid: u32 = if (b.kept != null and b.gid == 0) step_user.gid else 0;
        _ = std.os.linux.chown(p, b.idBase() + root, b.idBase() + root_gid);
        _ = std.os.linux.chmod(p, 0o755);
    }

    // The step's env after the job's: the last value of a variable decides (`runContainer`).
    x.sh.beginCommands(num, try job_steps.envContext(arena, x.ev.job_env.items, dr.step_env));
    x.beginExec(num);
    var demux: SpanDemux = .{ .sh = x.sh, .gpa = b.gpa };
    defer demux.deinit();
    var live: Backend.Live = .{ .demux = &demux, .arena = arena, .record = null };
    const out = live.output();
    // The markers the script would echo (`scripts.writeMarkerEcho`), around the output.
    out.chunkFn(out.ptr, try markerLine(arena, "begin", num, x.sh.mark));
    // It starts in the workspace, as `docker run --workdir /github/workspace`.
    const workdir = b.workdir;
    b.workdir = job_steps.docker_workspace;
    defer b.workdir = workdir;
    const ended = try b.execOn(argv, env, files.items, step_user.uid, step_user.gid, out, .{
        .lowers = img_lowers,
        .upper = upper,
        .work = "CW",
        .merged = "C",
        .shares = try shares(arena, x.ev.workspace),
        .owner = owner,
    });
    demux.flushPartial();
    out.chunkFn(out.ptr, try markerLine(arena, "end", num, x.sh.mark));
    x.sh.ended[num - 1].store(true, .release);
    x.sh.flush();
    if (ended.failure.len > 0) {
        x.err_msg = ended.failure;
        return error.RunnerFailed;
    }
    if (ended.killed) {
        // Killed for the task's cancel (`sandbox.finish` re-armed it): the job ends with it.
        // Otherwise the step's watch stopped it, and says so.
        try b.io.checkCancel();
        x.err_msg = "the step was stopped";
        return error.RunnerFailed;
    }

    const layer = try b.layerPath(b.layers.items.len - 1);
    // Root's files in the directories it shares are made the step user's: a later step as the
    // runner user can change what the action wrote, and write its own file commands where the
    // action's were made (the directory too, when the action was the job's first step and made it).
    // The layer's ids are the slot's host ids, or the canonical ones when its upper was written
    // through an idmapped mount (`Backend.idmappedUpper`).
    const host_base: u32 = if (b.layers.items[b.layers.items.len - 1].canonical) 0 else b.idBase();
    // A kept sandbox's layer is mounted, and holds what other steps wrote too: there the action's
    // helper has done it (`sandbox.giveChanged`).
    if (b.kept == null and b.how.userns == .mapped and b.uid != 0) for (try shares(arena, x.ev.workspace)) |sh|
        ownShared(b.io, layer, sh.from, host_base + b.uid, host_base + b.gid);
    var answer: std.Io.Writer.Allocating = .init(arena);
    try std.json.Stringify.value(.{
        .exitCode = ended.code,
        .fc_all = .{ .contents = try combined(arena, layer, fc) },
    }, .{}, &answer.writer);
    const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, answer.written(), .{});
    return try x.collect(num, data);
}

/// Gives everything the step's layer holds under `shared` (a directory the container shares with
/// the job), `shared` itself included, to host ids `uid` and `gid`: what the action changed,
/// since the layer holds nothing else. No symlink is followed and no whiteout touched; the step's
/// processes are gone, so nothing changes under the walk.
fn ownShared(io: std.Io, layer: []const u8, shared: []const u8, uid: u32, gid: u32) void {
    const nofollow: std.Io.Dir.OpenOptions = .{ .follow_symlinks = false, .iterate = true };
    var dir = std.Io.Dir.cwd().openDir(io, layer, nofollow) catch return;
    var parts = std.mem.tokenizeScalar(u8, shared, '/');
    while (parts.next()) |part| {
        const sub = dir.openDir(io, part, nofollow) catch {
            dir.close(io);
            return;
        };
        dir.close(io);
        dir = sub;
    }
    defer dir.close(io);
    _ = std.os.linux.fchownat(dir.handle, "", uid, gid, std.os.linux.AT.EMPTY_PATH);
    ownTree(io, dir, uid, gid, 0);
}

fn ownTree(io: std.Io, dir: std.Io.Dir, uid: u32, gid: u32, depth: u32) void {
    if (depth > 256) return;
    var name: [std.fs.max_name_bytes + 1]u8 = undefined;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        // An overlay whiteout: the deletion of a file below, not a file.
        if (e.kind == .character_device) continue;
        if (e.name.len >= name.len) continue;
        @memcpy(name[0..e.name.len], e.name);
        name[e.name.len] = 0;
        const z: [*:0]const u8 = name[0..e.name.len :0];
        _ = std.os.linux.fchownat(dir.handle, z, uid, gid, std.os.linux.AT.SYMLINK_NOFOLLOW);
        if (e.kind != .directory) continue;
        var sub = dir.openDir(io, e.name, .{ .follow_symlinks = false, .iterate = true }) catch
            continue;
        defer sub.close(io);
        ownTree(io, sub, uid, gid, depth + 1);
    }
}

const Build = @FieldType(Exec.DockerRun.Image, "build");

/// The Dockerfile's build context: `bd.context` in the directory `bd.dir` (a fetched action's,
/// `Loaded.dir`, its directory in the layer its fetch made) or, for a local action (`bd.dir`
/// is no host path), in the job's own layers at the action's place (`bd.path`), where its files
/// are as the steps before left them. Looked into through no symlink, as a view the builder
/// reads its sources and the Dockerfile through. Null when it is no directory of the action.
fn openContext(b: *Backend, arena: Allocator, bd: Build) !?*layer_view.View {
    var parts = std.mem.tokenizeScalar(u8, bd.context, '/');
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    if (std.fs.path.isAbsolutePosix(bd.dir))
        return layer_view.View.open(arena, b.io, &.{bd.dir}, bd.context, b.opaqueXattr());
    var at = std.mem.tokenizeScalar(u8, bd.path, '/');
    while (at.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
    const base = try std.fmt.allocPrint(arena, "{s}/{s}", .{ bd.path, bd.context });
    return layer_view.View.open(arena, b.io, try b.jobLayers(arena), base, b.opaqueXattr());
}

/// What a build's base image is, for its keys (`dockerfile.fromKey`): its reference only names it,
/// and a tag moves. A pulled image has its platform's manifest's digest, which is what it holds; any
/// other (`images.lookup`'s directory, in no way content-addressed) is known by its tree, as
/// `Backend.below` knows the job's.
fn baseId(arena: Allocator, io: std.Io, base: images.Image) ![]const u8 {
    if (base.manifest) |m| return m;
    return arena.dupe(u8, &Store.hex(try Store.rootfsFingerprint(arena, io, base.rootfs, "")));
}

/// What the planner asks of the world: the images a Dockerfile starts or copies from (pulled
/// into the native store, `find`), the content of the context's sources, and an `ADD`'s
/// downloads. Without `digests` (judging whether a build can run, before the job) none of it is
/// read: the keys are not used, and nothing is downloaded.
const Planning = struct {
    b: *Backend,
    /// The job's own images (`docker_images.zig`), looked up first: an API build's `FROM` takes an
    /// image the job built. Null for a Docker action's.
    index: ?*docker_images.Index = null,
    /// An API build's `BuildOptions.Api.stop`: no image is pulled and no URL fetched once it is set.
    stop: ?*const std.atomic.Value(bool) = null,
    /// An API build's `BuildOptions.Api.auth`: the client's credentials for the images it pulls.
    auth: ?*registry.CredentialSource = null,

    /// The context to read the sources' content from; null when `digests` is not wanted.
    context: ?*layer_view.View,
    digests: bool,
    /// Where the images the build starts from are recorded (`BuildOptions.materials`).
    materials: ?*std.ArrayList(docker_images.Material) = null,
    materials_arena: Allocator = undefined,
    bases_iface: dockerfile.Bases = .{ .resolveFn = resolve },
    context_iface: dockerfile.Context = .{ .digestFn = digest, .fetchFn = fetch },

    fn stopped(p: *const Planning) bool {
        const s = p.stop orelse return false;
        return s.load(.acquire);
    }

    fn bases(p: *Planning) *dockerfile.Bases {
        return &p.bases_iface;
    }

    fn resolve(iface: *dockerfile.Bases, arena: Allocator, ref: []const u8, why: *[]const u8) anyerror!?dockerfile.BaseImage {
        const p: *Planning = @fieldParentPtr("bases_iface", iface);
        const b = p.b;
        if (p.stopped()) {
            why.* = stopped_why;
            return null;
        }
        if (p.index) |x| if (try jobImage(arena, x, ref)) |i| {
            try p.material(ref, i.id);
            return i;
        };
        // The client's credentials for the image's registry, when it has any: asked for before
        // the pull, since its record of the tag is theirs (`oci/image.zig`). In the build's arena,
        // which goes when it returns.
        var creds: ?registry.Credentials = null;
        if (p.auth) |au| if (registry.parseRef(arena, ref)) |r| {
            creds = au.credentialsFn(au, arena, r.host) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled => |x| return x,
                else => null,
            };
        } else |_| {};
        // In the job's arena: a pull's lock is the job's (`Backend.held`), and so is the store's state.
        const tokens = if (p.auth) |au| &au.tokens else null;
        switch (try findWith(
            b.arena,
            b.gpa,
            b.io,
            b.images_dir,
            b.store_cfg.root,
            ref,
            b.image_tag_ttl_s,
            &b.held,
            creds,
            tokens,
            b.deniedToJob(),
        )) {
            .image => |i| {
                try p.material(ref, i.digest orelse "");
                return .{ .config = i, .id = if (p.digests) try baseId(arena, b.io, i) else "" };
            },
            .missing => |w| {
                why.* = w;
                return null;
            },
        }
    }

    /// `ref` recorded as one of the build's materials, once, when they are asked for.
    fn material(p: *Planning, ref: []const u8, pulled_as: []const u8) !void {
        const list = p.materials orelse return;
        for (list.items) |m| if (std.mem.eql(u8, m.ref, ref)) return;
        try list.append(p.materials_arena, .{ .ref = try p.materials_arena.dupe(u8, ref), .digest = try p.materials_arena.dupe(u8, pulled_as) });
    }

    fn ctx(p: *Planning) *dockerfile.Context {
        return &p.context_iface;
    }

    fn digest(i: *dockerfile.Context, arena: Allocator, sources: []const []const u8) anyerror![64]u8 {
        const p: *Planning = @fieldParentPtr("context_iface", i);
        if (!p.digests) return @splat('0');
        return dockerfile.contextDigest(arena, p.context.?, sources);
    }

    /// An `ADD`'s URL downloaded into the job's directory by the runner's own client.
    fn fetch(i: *dockerfile.Context, arena: Allocator, url: []const u8) anyerror!dockerfile.Fetched {
        const p: *Planning = @fieldParentPtr("context_iface", i);
        if (!p.digests) return .{ .file = "", .digest = @splat('0') };
        if (p.stopped()) {
            i.fetch_why = stopped_why;
            return error.Stopped;
        }
        // The URL is the action repository's, which the job does not trust: the host's own services
        // (loopback), cloud metadata (link-local) and, unless allowed, its private network are not
        // fetched, whatever form the address is written in or a redirect leads to.
        const deny_ranges = addRanges(arena, p.b.io, p.b.subnet, p.b.add_allow_private) catch |e| {
            i.fetch_why = "the host's Docker bridges could not be listed (/proc/net/route), and RUNNER_NATIVE_ADD_ALLOW_PRIVATE is set, so no private address can be told from a bridge's";
            return e;
        };
        var why: net_client.Why = .{};
        return download(arena, p.b.io, p.b.dir, .{
            .url = url,
            .max_response = max_add_bytes,
            .total = http.request_deadline,
            .deny = addDeny(p.b.add_allow_private),
            .deny_via_proxy = p.b.add_via_proxy,
            .deny_ranges = deny_ranges,
            .why = &why,
        }) catch |e| {
            if (e == error.AddressRefused)
                i.fetch_why = try refusal(arena, why.text(), why.class, p.b.add_allow_private);
            return e;
        };
    }
};

/// `opts.url`'s answer written to `dir` as it arrives, then named by its content. No file is left
/// when it fails.
fn download(
    arena: Allocator,
    io: std.Io,
    dir: []const u8,
    opts: net_client.Options,
) !dockerfile.Fetched {
    var s = try net_client.open(arena, io, opts);
    defer s.close();
    if (s.status != .ok) return error.BadStatus;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const id = std.fmt.bytesToHex(raw, .lower);
    const part = try std.fmt.allocPrintSentinel(arena, "{s}/ADD-{s}.part", .{ dir, &id }, 0);
    const cwd = std.Io.Dir.cwd();
    const f = try cwd.createFile(io, part, .{ .exclusive = true });
    errdefer _ = std.os.linux.unlink(part);
    var h: Sha256 = .init(.{});
    {
        defer f.close(io);
        var buf: [64 << 10]u8 = undefined;
        while (true) {
            const n = try s.read(&buf);
            if (n == 0) break;
            h.update(buf[0..n]);
            try f.writeStreamingAll(io, buf[0..n]);
        }
    }
    const hex = std.fmt.bytesToHex(h.finalResult(), .lower);
    const file = try std.fmt.allocPrint(arena, "{s}/ADD-{s}", .{ dir, hex[0..32] });
    try cwd.rename(part, cwd, file, io);
    return .{ .file = file, .digest = hex };
}

const stopped_why = "the build was stopped: the step that asked for it has ended";

/// The image `ref` names in the job's own, as a base: its layers, its ID what it is. Null when the
/// job has none by that name (the native store is looked in then, as Docker looks in its own).
fn jobImage(arena: Allocator, x: *docker_images.Index, ref: []const u8) !?dockerfile.BaseImage {
    const named = x.inspect(arena, ref) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return null,
    };
    const img = named.image;
    const stack = try arena.alloc([]const u8, img.lowers.len);
    for (img.lowers, stack) |l, *to| to.* = try arena.dupe(u8, l);
    const dupeAll = struct {
        fn of(ar: Allocator, items: []const []const u8) ![]const []const u8 {
            const out = try ar.alloc([]const u8, items.len);
            for (items, out) |i, *o| o.* = try ar.dupe(u8, i);
            return out;
        }
    }.of;
    return .{
        .config = .{
            .rootfs = stack[stack.len - 1],
            .entrypoint = try dupeAll(arena, img.config.entrypoint),
            .cmd = try dupeAll(arena, img.config.cmd),
            .env = try dupeAll(arena, img.config.env),
            .workdir = try arena.dupe(u8, img.config.workdir),
            .user = try arena.dupe(u8, img.config.user),
            .labels = try docker_images.dupeLabels(arena, img.config.labels),
            .healthcheck = if (img.config.healthcheck) |h| try h.dupe(arena) else null,
            .declared = try img.config.declared.dupe(arena),
        },
        .id = try arena.dupe(u8, img.id),
        .layers = stack,
    };
}

/// What an `ADD <url>` does not connect to (`RUNNER_NATIVE_ADD_ALLOW_PRIVATE`).
fn addDeny(allow_private: bool) net_client.Deny {
    return if (allow_private) .local else .private;
}

/// The job-log reason of a refused ADD: the library's message (the address and its class, or the
/// proxy), and the setting that would allow it where one does. Never the URL's credentials: the
/// message names the host only.
fn refusal(arena: Allocator, message: []const u8, class: net_client.Why.Refusal, allow_private: bool) ![]const u8 {
    if (message.len == 0) return "refused by the runner's ADD policy";
    const hint: []const u8 = switch (class) {
        // The message already names the proxy and the setting.
        .via_proxy => "",
        .private => if (allow_private) " (always refused)" else " (a private range needs RUNNER_NATIVE_ADD_ALLOW_PRIVATE=1)",
        .always, .none => " (always refused)",
    };
    return std.fmt.allocPrint(arena, "{s}{s}", .{ message, hint });
}

/// What an `ADD <url>` never connects to, whatever `RUNNER_NATIVE_ADD_ALLOW_PRIVATE` says, besides
/// loopback, link-local and the cloud metadata addresses (zr-net): the runner's own job network,
/// and the host's Docker bridges (docker0 and `br-*`, from the routing table, and Docker's default
/// 172.17.0.0/16), where the engine and the jobs' services live. Comma-separated `a.b.c.d/p`.
fn addRanges(arena: Allocator, io: std.Io, subnet: @import("net.zig").Subnet, allow_private: bool) ![]const u8 {
    const route = std.Io.Dir.cwd().readFileAlloc(io, "/proc/net/route", arena, .limited(256 << 10)) catch |e| {
        if (e == error.Canceled) return e;
        logfmt.warn("docker_add_bridges_unknown", "err={t} action={s}", .{ e, if (allow_private) "add_refused" else "default_bridge_assumed" });
        if (allow_private) return error.BridgeRangesUnknown;
        return ranges(arena, subnet, "");
    };
    return ranges(arena, subnet, route);
}

fn ranges(arena: Allocator, subnet: @import("net.zig").Subnet, route: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("{d}.{d}.{d}.{d}/{d},172.17.0.0/16", .{ subnet.base[0], subnet.base[1], subnet.base[2], subnet.base[3], subnet.prefix });
    var lines = std.mem.tokenizeScalar(u8, route, '\n');
    _ = lines.next(); // the header
    while (lines.next()) |line| {
        var f = std.mem.tokenizeAny(u8, line, " \t");
        const iface = f.next() orelse continue;
        if (!std.mem.eql(u8, iface, "docker0") and !std.mem.startsWith(u8, iface, "br-")) continue;
        const dest = std.fmt.parseInt(u32, f.next() orelse continue, 16) catch continue;
        _ = f.next(); // gateway
        _ = f.next(); // flags
        _ = f.next(); // refcnt
        _ = f.next(); // use
        _ = f.next(); // metric
        const mask = std.fmt.parseInt(u32, f.next() orelse continue, 16) catch continue;
        if (mask == 0 or dest == 0) continue;
        const prefix: u8 = @popCount(mask);
        const d = std.mem.toBytes(dest); // /proc/net/route prints the little-endian word
        try w.print(",{d}.{d}.{d}.{d}/{d}", .{ d[0], d[1], d[2], d[3], prefix });
    }
    return out.written();
}

test "an ADD's refusal says why, with the setting that allows it, from the class and not the text" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    // A host that is named "private" or "RUNNER_NATIVE_ADD_VIA_PROXY" changes nothing.
    const m = "private.RUNNER_NATIVE_ADD_VIA_PROXY: 169.254.169.254 is link-local";
    try std.testing.expect(std.mem.endsWith(u8, try refusal(a.allocator(), m, .always, false), "(always refused)"));
    try std.testing.expect(std.mem.endsWith(u8, try refusal(a.allocator(), "h: 10.0.0.1 is private", .private, false), "needs RUNNER_NATIVE_ADD_ALLOW_PRIVATE=1)"));
    try std.testing.expectEqualStrings("p: via", try refusal(a.allocator(), "p: via", .via_proxy, false));
    try std.testing.expectEqualStrings("refused by the runner's ADD policy", try refusal(a.allocator(), "", .none, false));
}

test "an ADD never connects to the runner's subnet or the host's Docker bridges" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const route =
        "Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n" ++
        "wlan0\t00000000\t0100A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n" ++
        "wlan0\t0000A8C0\t00000000\t0001\t0\t0\t600\t00FFFFFF\t0\t0\t0\n" ++
        "docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" ++
        "br-1a2b3c4d5e6f\t000012AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n" ++
        "zr0\t0000D30A\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n";
    const got = try ranges(a.allocator(), .default, route);
    // The LAN (wlan0) is not here: private ranges are the operator's to allow.
    try std.testing.expectEqualStrings("10.211.0.0/16,172.17.0.0/16,172.17.0.0/16,172.18.0.0/16", got);
    try std.testing.expectEqualStrings("10.211.0.0/16,172.17.0.0/16", try ranges(a.allocator(), .default, ""));
}

/// The most an `ADD` of a URL downloads.
const max_add_bytes = 256 << 20;

/// The Dockerfile of `bd` read from `context` and planned, with the base images from the native
/// store, the sources' content and the images' identity keyed (a build).
fn planBuild(b: *Backend, bd: Build, context: *layer_view.View, o: BuildOptions, why: *[]const u8) !dockerfile.Plan {
    const arena = o.arenaOf(b);
    if (o.dockerfile_text) |text| return planText(b, text, context, o, why);
    const df = (try context.resolve(bd.dockerfile, true)) orelse return error.NoDockerfile;
    if (df.kind != .file) return error.NoDockerfile;
    const text = try df.read(b.io, arena, .limited(max_dockerfile));
    try ignoreFiles(b, arena, bd, context, o.api == null);
    return planText(b, text, context, o, why);
}

/// What the context leaves out of a build: its `.dockerignore` (a `<Dockerfile>.dockerignore`
/// beside the Dockerfile is the one then), and, for an action fetched by git, the repository's
/// own `.git`, which GitHub's copy of the action has not (`action_git`; a context a client sent
/// has the `.git` it sent). Set on the view once the Dockerfile, which is always the builder's to
/// read, has been read through it.
fn ignoreFiles(b: *Backend, arena: Allocator, bd: Build, context: *layer_view.View, action_git: bool) !void {
    var text: []const u8 = "";
    const specific = try std.fmt.allocPrint(arena, "{s}.dockerignore", .{bd.dockerfile});
    for ([_][]const u8{ specific, ".dockerignore" }) |name| {
        const e = (try context.resolve(name, true)) orelse continue;
        if (e.kind != .file) continue;
        text = try e.read(b.io, arena, .limited(max_dockerfile));
        break;
    }
    const always: []const []const u8 = if (action_git and std.fs.path.isAbsolutePosix(bd.dir)) &.{".git"} else &.{};
    const ignore = try arena.create(dockerfile.Ignore);
    ignore.* = try dockerfile.Ignore.parse(arena, text, always);
    context.filter = ignore.filter();
}

/// The most a Dockerfile may be.
const max_dockerfile = 1 << 20;

/// `text` planned: with a `context`, a build's (what the sources hold and what the images are
/// keyed); without, only whether it can be built, with fixed keys and nothing downloaded.
/// Refused, `why` says why.
fn planText(b: *Backend, text: []const u8, context: ?*layer_view.View, o: BuildOptions, why: *[]const u8) !dockerfile.Plan {
    const arena = o.arenaOf(b);
    const digests = context != null;
    const ins = switch (try dockerfile.parse(arena, text)) {
        .ok => |i| i,
        .refused => |r| {
            why.* = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ r.line, r.why });
            return error.Refused;
        },
    };
    var planning: Planning = .{
        .b = b,
        .context = context,
        .digests = digests,
        .index = if (o.api) |api| api.images else null,
        .stop = if (o.api) |api| api.stop else null,
        .auth = if (o.api) |api| api.auth else null,
        .materials = if (digests) o.materials else null,
        .materials_arena = arena,
    };
    planning.context_iface.today = b.today;
    planning.context_iface.share = try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.repository, b.share });
    const p = switch (try dockerfile.planTarget(arena, ins, planning.bases(), o.build_args, planning.ctx(), o.target)) {
        .ok => |p| p,
        .refused => |r| {
            why.* = try std.fmt.allocPrint(arena, "line {d}: {s}", .{ r.line, r.why });
            return error.Refused;
        },
    };
    // Whether the USER is one the image has is known once it is built (`run`). An API build's
    // image is not run here: its USER is the client's to run as.
    const user = p.stages[p.final].config.user;
    if (o.api == null and !images.runsAsRoot(user) and b.how.userns != .mapped) {
        why.* = try std.fmt.allocPrint(arena, "the image runs as USER {s}, and a " ++
            "rootless runner's Docker actions run as root only", .{user});
        return error.Refused;
    }
    // A secret comes from a BuildKit session's client; nothing else has one to give.
    if (o.secrets == null) for (p.stages) |stage| if (stage.needed) for (stage.steps) |st| {
        if (st.op != .run or st.op.run.secrets.len == 0) continue;
        why.* = try std.fmt.allocPrint(arena, "line {d}: a RUN's secret (`--mount=type=secret," ++
            "id={s}`) is given only to a BuildKit build, from its client (`docker buildx build " ++
            "--secret`); this build has none", .{ st.line, st.op.run.secrets[0].id });
        return error.Refused;
    };
    // A RUN as another USER runs as its ids, which a rootless runner has not: its job has one id.
    // Whether the image has the user is known when the RUN's layers are there (`BuildRunner`).
    if (b.how.userns != .mapped) for (p.stages) |stage| for (stage.steps) |st| if (st.op == .run and !images.runsAsRoot(st.op.run.user)) {
        why.* = try std.fmt.allocPrint(arena, "line {d}: a RUN as USER {s} needs a root runner " ++
            "(a rootless runner's job has one id)", .{ st.line, st.op.run.user });
        return error.Refused;
    };
    return p;
}

/// Why the Dockerfile action `label` cannot be built natively, or null (`actions.preload`).
pub fn buildReason(b: *Backend, bd: Build, label: []const u8) !?[]const u8 {
    const arena = b.arena;
    const ctx = (try openContext(b, arena, bd)) orelse return try std.fmt.allocPrint(
        arena,
        "the build context {s} of {s} is not a directory of the action",
        .{ bd.context, label },
    );
    defer ctx.close();
    const df = (try ctx.resolve(bd.dockerfile, true)) orelse
        return try std.fmt.allocPrint(arena, "{s} has no {s}", .{ label, bd.dockerfile });
    if (df.kind != .file) return try std.fmt.allocPrint(arena, "{s} has no {s}", .{ label, bd.dockerfile });
    return buildReasonText(b, try df.read(b.io, arena, .limited(max_dockerfile)), label);
}

/// `buildReason` for a Dockerfile whose text is all there is (a local action's, read from the
/// job's commit before the job: its context is not anywhere yet).
fn buildReasonText(b: *Backend, text: []const u8, label: []const u8) !?[]const u8 {
    var why: []const u8 = "";
    _ = planText(b, text, null, .{}, &why) catch |e| return switch (e) {
        error.Refused => try std.fmt.allocPrint(b.arena, "{s}'s Dockerfile cannot be built " ++
            "natively: {s}", .{ label, why }),
        else => e,
    };
    return null;
}

pub const Built = union(enum) {
    image: struct {
        lowers: []const []const u8,
        config: images.Image,
        /// The registry reference of the image the build starts from (`baseRef`).
        base: []const u8 = "",
    },
    failed: []const u8,
};

/// What a build is given beyond its Dockerfile and context (`docker build`'s options), and,
/// for the job's Docker API's, where it runs.
const BuildOptions = struct {
    build_args: []const dockerfile.Var = &.{},
    /// The stage the image is (`--target`); "" for the last.
    target: []const u8 = "",
    no_cache: bool = false,
    /// Labels set on the image over its Dockerfile's (`--label`).
    labels: []const images.Label = &.{},
    /// The Dockerfile itself, given apart from the context (BuildKit's session sends it from a
    /// directory of its own); the context then arrived without what its ignore files leave out
    /// (the client applied them), so none is read from it here.
    dockerfile_text: ?[]const u8 = null,
    /// Where the images the build starts from are recorded, as they are resolved (a provenance's
    /// materials), in the build's arena; null for none.
    materials: ?*std.ArrayList(docker_images.Material) = null,
    /// Set to the build's plan once it is made, in the build's arena (a provenance's `mode=max`
    /// says what was built from it, `api_build.zig`); null for none wanted.
    plan: ?*?dockerfile.Plan = null,
    /// A build the job's Docker API asked for during a step (`api_build.zig`); null for a Docker
    /// action's, which the job thread runs between steps.
    api: ?Api = null,
    /// Where its RUNs' secrets come from (a BuildKit session's client); null for none, and a RUN
    /// that mounts one is refused.
    secrets: ?*dockerfile.Secrets = null,

    pub const Api = struct {
        /// Its RUNs' own, apart from the step's (`Backend.running`).
        running: *sandbox.Running,
        /// The job's binds without the Docker API's socket: a build asked for from a build's RUN
        /// would wait for the build it is in.
        binds: []const sandbox.Spec.Bind,
        /// Where each RUN is announced and its output goes, besides the build's failure.
        out: sandbox.Output,
        /// The job's own images, which its `FROM` and `COPY --from` may name.
        images: *docker_images.Index,
        /// Set when the step that asked has ended: nothing more is pulled, downloaded or built.
        stop: *const std.atomic.Value(bool),
        /// The client's registry credentials for the images its `FROM` and `COPY --from` pull (a
        /// BuildKit session's); null, and they are pulled anonymously.
        auth: ?*registry.CredentialSource = null,
        /// The build's own arena, freed when it returns: what it reads, plans, downloads and
        /// copies is not the job's to keep (a job builds as often as it likes). The store's state,
        /// the locks it holds for the job and a pulled image's are the job's (`layers.Store.job_arena`).
        arena: Allocator,
    };

    /// Where the build allocates: its own arena, or the job's.
    fn arenaOf(o: BuildOptions, b: *Backend) Allocator {
        return if (o.api) |api| api.arena else b.arena;
    }
};

/// A Dockerfile action's image, built natively on its base from the image store: each
/// instruction's layer taken from the native layer store by its key, or made and stored there
/// (`dockerfile.build`), a RUN in a sandbox on the layers before it (`Backend.execBuild`).
pub fn buildImage(b: *Backend, bd: Build) !Built {
    return buildImageWith(b, bd, .{});
}

/// `buildImage` with `docker build`'s options (`BuildOptions`).
pub fn buildImageWith(b: *Backend, bd: Build, o: BuildOptions) !Built {
    const arena = o.arenaOf(b);
    const ctx = (try openContext(b, arena, bd)) orelse return .{ .failed = "the build context is " ++
        "not a directory of the action" };
    defer ctx.close();
    var why: []const u8 = "";
    const p = planBuild(b, bd, ctx, o, &why) catch |e| return switch (e) {
        error.Refused => .{ .failed = why },
        error.NoDockerfile => .{ .failed = "the action has no such Dockerfile" },
        else => e,
    };
    if (o.plan) |out| out.* = p;
    // The job's layer store: published there, held for the job, evicted under its cap.
    const store: layers.Store = .{
        .dir = b.dir,
        .store = b.store_cfg,
        .held = &b.held,
        .job_arena = b.arena,
        .scope = b.scope,
        .userns = @tagName(b.how.userns),
    };
    var runner: BuildRunner = .{ .b = b, .api = o.api, .secrets = o.secrets };
    return switch (try dockerfile.build(arena, b.io, p, store, runner.runner(), .{
        .context = ctx,
        .opaque_xattr = b.opaqueXattr(),
        .no_cache = o.no_cache,
        .stop = if (o.api) |api| api.stop else null,
    })) {
        .ok => |built| if (built.lowers.len == 0)
            .{ .failed = "the Dockerfile builds an image with no files" }
        else
            .{ .image = .{
                .lowers = built.lowers,
                .config = try withLabels(arena, built.config, o.labels),
                .base = try baseRef(arena, p, o),
            } },
        .failed => |f| switch (f.what) {
            .stopped => .{ .failed = stopped_why },
            .copy => .{ .failed = try std.fmt.allocPrint(arena, "the COPY on line {d}: {s}", .{ f.line, f.why }) },
            .workdir => .{ .failed = try std.fmt.allocPrint(arena, "the WORKDIR on line {d}: {s}", .{ f.line, f.why }) },
            .run => .{ .failed = if (runner.failure.len > 0)
                try std.fmt.allocPrint(arena, "the RUN on line {d}: {s}", .{ f.line, runner.failure })
            else
                try std.fmt.allocPrint(arena, "the RUN on line {d} exited with {d}: {s}", .{
                    f.line,
                    f.code,
                    runner.last.tail(),
                }) },
        },
    };
}

/// `cfg` with `labels` over its own: one of the same name replaced, others added; by name, as the
/// planner leaves a Dockerfile's (`dockerfile.zig`), so the same labels are the same config.
fn withLabels(arena: Allocator, cfg: images.Image, labels: []const images.Label) !images.Image {
    if (labels.len == 0) return cfg;
    var out: std.ArrayList(images.Label) = .empty;
    try out.appendSlice(arena, cfg.labels);
    next: for (labels) |l| {
        for (out.items) |*o| if (std.mem.eql(u8, o.name, l.name)) {
            o.value = l.value;
            continue :next;
        };
        try out.append(arena, l);
    }
    std.mem.sort(images.Label, out.items, {}, struct {
        fn lt(_: void, l: images.Label, r: images.Label) bool {
            return std.mem.lessThan(u8, l.name, r.name);
        }
    }.lt);
    var with = cfg;
    with.labels = out.items;
    return with;
}

test "withLabels: a --label replaces the Dockerfile's of its name, the others are added, all by name" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const cfg: images.Image = .{ .rootfs = "", .labels = &.{ .{ .name = "a", .value = "1" }, .{ .name = "c", .value = "2" } } };
    const got = try withLabels(a.allocator(), cfg, &.{ .{ .name = "b", .value = "3" }, .{ .name = "a", .value = "x" } });
    try std.testing.expectEqual(@as(usize, 3), got.labels.len);
    try std.testing.expectEqualStrings("x", got.labels[0].value);
    try std.testing.expectEqualStrings("b", got.labels[1].name);
    try std.testing.expectEqualStrings("2", got.labels[2].value);
    // The image's own are left as they were.
    try std.testing.expectEqualStrings("1", cfg.labels[0].value);
}

/// The registry reference of the image the plan's last stage starts from, through the stages it
/// continues (`FROM build`): what a push mounts the base's blobs from (`push.Request.base`). An
/// image of the job's own (an API build's `FROM mine:1`) gives its own base; "" for `FROM scratch`.
fn baseRef(arena: Allocator, p: dockerfile.Plan, o: BuildOptions) ![]const u8 {
    var stage = p.final;
    // Each stage continues an earlier one, so the walk ends.
    for (0..p.stages.len) |_| switch (p.stages[stage].base) {
        .stage => |s| stage = s,
        .scratch => return "",
        .image => |i| {
            const api = o.api orelse return i.ref;
            const named = api.images.inspect(arena, i.ref) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => return i.ref,
            };
            return named.image.base;
        },
    };
    return "";
}

/// `dockerfile.Runner` over the sandbox: a RUN on the image's layers so far (each idmapped on a
/// root runner, as the image's are when it runs), writing into the build's new layer. On a root
/// runner what the RUN writes has the job's host ids; they are shifted back to the image's own
/// (`Store.unshift`), so the layer is the same whichever job's range built it.
const BuildRunner = struct {
    b: *Backend,
    /// An API build's (`BuildOptions.api`): its RUNs apart from the step's.
    api: ?BuildOptions.Api = null,
    secrets: ?*dockerfile.Secrets = null,
    last: Backend.Captured = undefined,
    failure: []const u8 = "",
    /// The output both to `last` and to the API's client.
    tee: Tee = undefined,

    const Tee = struct {
        a: sandbox.Output,
        b: sandbox.Output,

        fn output(t: *Tee) sandbox.Output {
            return .{ .ptr = t, .chunkFn = chunk };
        }

        fn chunk(ptr: *anyopaque, bytes: []const u8) void {
            const t: *Tee = @ptrCast(@alignCast(ptr));
            t.a.chunkFn(t.a.ptr, bytes);
            t.b.chunkFn(t.b.ptr, bytes);
        }
    };

    /// The overlay's directories a RUN uses in the job's: the job's upper, work and merged, and
    /// its container's work and merged. An API build's are its own, as the step it runs during
    /// uses the job's `W` and `M`.
    const action_dirs = [5][]const u8{ "BU", "W", "M", "BW", "BC" };
    const api_dirs = [5][]const u8{ "AU", "AW", "AM", "AX", "AC" };

    fn runner(r: *BuildRunner) dockerfile.Runner {
        return .{ .ptr = r, .runFn = runStep };
    }

    fn runStep(
        ptr: *anyopaque,
        lowers: []const []const u8,
        upper: []const u8,
        op: @FieldType(dockerfile.Step.Op, "run"),
    ) anyerror!i32 {
        const r: *BuildRunner = @ptrCast(@alignCast(ptr));
        const b = r.b;
        const arena = b.arena;
        // As the stage's USER, from the image's /etc/passwd and /etc/group as the RUN sees them.
        var as: ImageUser = .{ .uid = 0, .gid = 0, .groups = &.{} };
        if (!images.runsAsRoot(op.user)) switch (try resolveUser(arena, lowers, op.user)) {
            .ok => |u| as = u,
            .refused => |why| {
                r.failure = why;
                return 125;
            },
        };
        const dirs = if (r.api != null) api_dirs else action_dirs;
        for (dirs) |d|
            try std.Io.Dir.cwd().createDirPath(b.io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ b.dir, d }));
        const mapped = b.how.userns == .mapped;
        if (mapped) {
            const p = try arena.dupeSentinel(u8, upper, 0);
            _ = std.os.linux.chown(p, b.idBase(), b.idBase());
        }
        // The RUN's cache mounts, held until it ends.
        var held: std.ArrayList(volumes.Volume) = .empty;
        defer for (held.items) |v| v.release(b.io);
        const base_binds = if (r.api) |api| api.binds else b.binds;
        const binds = switch (try cacheBinds(b, op.mounts, base_binds, &held)) {
            .ok => |binds| binds,
            .refused => |why| {
                r.failure = why;
                return 125;
            },
        };
        // The RUN's secrets, fetched now and wiped from memory once it ends.
        var given: GivenSecrets = .{ .arena = .init(b.gpa) };
        defer given.wipe();
        const env = switch (try given.fetch(r, op)) {
            .ok => |env| env,
            .refused => |why| {
                r.failure = why;
                return 125;
            },
        };
        r.last = .{ .arena = arena };
        var out = r.last.output();
        if (r.api) |api| {
            const line = try std.fmt.allocPrint(arena, "RUN {s}\n", .{try shownArgv(arena, op.argv)});
            api.out.chunkFn(api.out.ptr, line);
            r.tee = .{ .a = out, .b = api.out };
            out = r.tee.output();
        }
        const ended = try b.execBuild(op.argv, env, as.uid, as.gid, out, .{
            .lowers = lowers,
            .upper = upper,
            .work = dirs[3],
            .merged = dirs[4],
        }, .{
            .running = if (r.api) |api| api.running else &b.running,
            .upper = dirs[0],
            .work = dirs[1],
            .merged = dirs[2],
            .workdir = op.workdir,
            .groups = as.groups,
            .binds = binds,
            .files = given.files.items,
            .api = r.api != null,
        });
        // The sandbox's own failure is the build's, with why.
        if (ended.failure.len > 0) {
            r.failure = ended.failure;
            return 125;
        }
        // Stopped, it may be half done whatever it exited with: never a layer for the store.
        if (ended.killed) return ended.code;
        // The layer gets the canonical ids, as a step's does before it is stored
        // (`Store.unshift`, #276), so it serves every slot. Half shifted, it must not be stored.
        if (mapped) Store.unshift(b.arena, b.io, upper, b.slotIds()) catch |e| {
            if (e == error.Canceled) return e;
            r.failure = try std.fmt.allocPrint(b.arena, "the RUN's layer could not be given the " ++
                "image's ids: {s}", .{@errorName(e)});
            return 125;
        };
        return ended.code;
    }
};

/// A RUN's secrets (`dockerfile.SecretMount`), fetched from the build's client when it runs, as
/// BuildKit fetches them: each a read-only file the sandbox binds from a tmpfs of the step's own
/// (`sandbox.Spec.File.build_secret`), never on disk and gone from the RUN's layer, and the
/// variables asked for. One the client has not is skipped, its variable empty, unless it is
/// `required`, which fails the RUN naming it, in BuildKit's words. Every copy of a value made here
/// is wiped (`wipe`); the spec that carries it to the sandbox is too (`sandbox.run`).
const GivenSecrets = struct {
    arena: std.heap.ArenaAllocator,
    files: std.ArrayList(sandbox.Spec.File) = .empty,
    /// What holds a value, to be wiped.
    held: std.ArrayList([]u8) = .empty,

    fn fetch(
        g: *GivenSecrets,
        r: *BuildRunner,
        op: @FieldType(dockerfile.Step.Op, "run"),
    ) !union(enum) { ok: []const []const u8, refused: []const u8 } {
        if (op.secrets.len == 0) return .{ .ok = op.env };
        const b = r.b;
        const a = g.arena.allocator();
        // Refused when planned (`planText`): a build without secrets mounts none.
        const from = r.secrets orelse return .{ .refused = "this build has no secrets to give" };
        var env: std.ArrayList([]const u8) = .empty;
        try env.appendSlice(a, op.env);
        for (op.secrets) |m| {
            const ids = Backend.ids_per_slot;
            if (b.how.userns == .mapped and (m.uid >= ids or m.gid >= ids))
                return .{ .refused = try std.fmt.allocPrint(b.arena, "the RUN's secret {s} is owned " ++
                    "by {d}:{d}, past the {d} ids a job has", .{ m.id, m.uid, m.gid, ids }) };
            const got = from.getFn(from, a, m.id) catch |e| {
                if (e == error.Canceled) return e;
                return .{ .refused = try std.fmt.allocPrint(b.arena, "could not fetch the secret " ++
                    "{s} from the client: {s}", .{ m.id, @errorName(e) }) };
            };
            if (got) |v| try g.held.append(a, v);
            const value = got orelse if (m.required)
                return .{ .refused = try std.fmt.allocPrint(b.arena, "secret {s}: not found", .{m.id}) }
            else
                "";
            if (got != null and m.target.len > 0) {
                // The spec is JSON, and a secret any bytes.
                const enc = std.base64.standard.Encoder;
                const text = try a.alloc(u8, enc.calcSize(value.len));
                try g.held.append(a, text);
                try g.files.append(a, .{
                    .path = m.target,
                    .contents = enc.encode(text, value),
                    .mode = m.mode,
                    .uid = m.uid,
                    .gid = m.gid,
                    .build_secret = true,
                });
            }
            if (m.env.len > 0) {
                const line = try std.fmt.allocPrint(a, "{s}={s}", .{ m.env, value });
                try g.held.append(a, line);
                const at = for (env.items, 0..) |e, i| {
                    const name = std.mem.cutPrefix(u8, e, m.env) orelse continue;
                    if (std.mem.startsWith(u8, name, "=")) break i;
                } else null;
                if (at) |i| env.items[i] = line else try env.append(a, line);
            }
        }
        return .{ .ok = env.items };
    }

    fn wipe(g: *GivenSecrets) void {
        for (g.held.items) |h| std.crypto.secureZero(u8, h);
        g.arena.deinit();
    }
};

/// A RUN's cache mounts (`dockerfile.CacheMount`) as binds over `binds`: each a cache volume of
/// the job's repository, trust scope and pull request (`volumes.buildCacheKey`), held as its
/// `sharing` says in `held` until the RUN ends, nosuid and nodev, and evicted as every cache volume is (least recently used, past `RUNNER_NATIVE_VOLUMES_MAX_MB`).
/// Its root is given the mount's `uid`, `gid` and `mode` on each RUN, as BuildKit makes one; on
/// a rootless runner every id is the job's one, so only the mode is.
fn cacheBinds(
    b: *Backend,
    mounts: []const dockerfile.CacheMount,
    binds: []const sandbox.Spec.Bind,
    held: *std.ArrayList(volumes.Volume),
) !union(enum) { ok: []const sandbox.Spec.Bind, refused: []const u8 } {
    if (mounts.len == 0) return .{ .ok = binds };
    const arena = b.arena;
    const mapped = b.how.userns == .mapped;
    const owner: ?u32 = if (mapped) Backend.volumeIdBase(b.subid_base) else null;
    var out: std.ArrayList(sandbox.Spec.Bind) = .empty;
    try out.appendSlice(arena, binds);
    for (mounts) |m| {
        for (binds) |bind| if (container_options.under(m.target, bind.at) or container_options.under(bind.at, m.target))
            return .{ .refused = try std.fmt.allocPrint(arena, "the RUN's cache mount at {s} overlaps " ++
                "{s}, which the runner binds itself", .{ m.target, bind.at }) };
        if (mapped and (m.uid >= Backend.ids_per_slot or m.gid >= Backend.ids_per_slot))
            return .{ .refused = try std.fmt.allocPrint(arena, "the RUN's cache mount at {s} is owned " ++
                "by {d}:{d}, past the {d} ids a job has", .{ m.target, m.uid, m.gid, Backend.ids_per_slot }) };
        const key = volumes.buildCacheKey(arena, b.repository, b.scope, b.share, m.id) catch |e| switch (e) {
            error.NoRepository => return .{ .refused = "a RUN's cache mount is kept per repository, " ++
                "and the job names none" },
            else => return e,
        };
        const vol = volumes.open(arena, b.io, b.store_cfg.root, key, switch (m.sharing) {
            .shared => .shared,
            .private => .private,
            .locked => .locked,
        }, owner) catch |e| {
            if (e == error.Canceled) return e;
            return .{ .refused = try std.fmt.allocPrint(arena, "could not open the RUN's cache " ++
                "mount at {s}: {s}", .{ m.target, @errorName(e) }) };
        };
        try held.append(arena, vol);
        const dir = try arena.dupeSentinel(u8, vol.dir, 0);
        if (owner) |o| if (std.os.linux.errno(std.os.linux.lchown(dir, o + m.uid, o + m.gid)) != .SUCCESS)
            return .{ .refused = try std.fmt.allocPrint(arena, "could not give the RUN's cache mount " ++
                "at {s} its owner", .{m.target}) };
        _ = std.os.linux.chmod(dir, m.mode);
        try out.append(arena, .{
            .host = vol.dir,
            .volume_root = vol.root,
            .at = m.target,
            .read_only = m.read_only,
            .volume = true,
            .make = true,
            .in_container = true,
        });
    }
    return .{ .ok = out.items };
}

/// A RUN as its progress shows it: a shell form's script, an exec form as its JSON array.
fn shownArgv(arena: Allocator, argv: []const []const u8) ![]const u8 {
    if (argv.len == 3 and std.mem.eql(u8, argv[1], "-c")) return argv[2];
    return std.json.Stringify.valueAlloc(arena, argv, .{});
}

test "a RUN's progress shows its script, or its exec form whole" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings("make all", try shownArgv(a.allocator(), &.{ "/bin/sh", "-c", "make all" }));
    try std.testing.expectEqualStrings("[\"apk\",\"add\",\"git\"]", try shownArgv(a.allocator(), &.{ "apk", "add", "git" }));
}

/// The action's environment, as GitHub's `docker run` gives its command: the image's `ENV`,
/// GitHub's default variables with GITHUB_WORKSPACE at /github/workspace, the job's, step's and
/// action's env with the runtime's (`Exec.containerEnv`), its secrets by value, then the file
/// commands and GITHUB_ACTION, last so nothing points them elsewhere (`writeEnvCommand`). The
/// runner's markers and the event variable are not in it, as the script's `env -u` leaves them out.
/// Secret values reach the helper over its stdin, never a command line, as the steps' do.
fn processEnv(
    arena: Allocator,
    x: *Exec,
    dr: Exec.DockerRun,
    img: images.Image,
    state: []const job_mod.EnvVar,
    fc: u32,
) ![]const []const u8 {
    var all: std.ArrayList(job_mod.EnvVar) = .empty;
    for (img.env) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        try put(arena, &all, kv[0..eq], kv[eq + 1 ..]);
    }
    for (try x.ev.defaultEnv()) |e| try put(
        arena,
        &all,
        e.name,
        if (std.mem.eql(u8, e.name, "GITHUB_WORKSPACE")) job_steps.docker_workspace else e.value,
    );
    const ce = try x.containerEnv(dr, state);
    for (ce.plain) |e| try put(arena, &all, e.name, e.value);
    for (ce.secret) |s| try put(arena, &all, s.name, Backend.plaintext(x, s.id));
    const names = [_][]const u8{
        "GITHUB_OUTPUT", "GITHUB_ENV", "GITHUB_PATH", "GITHUB_STEP_SUMMARY", "GITHUB_STATE",
    };
    for (names, scripts.fc_kinds) |name, kind|
        try put(arena, &all, name, try scripts.fcPath(arena, kind, fc));
    const label = if (dr.repository.len > 0) dr.repository else dr.label;
    try put(arena, &all, "GITHUB_ACTION", label);
    // A Forgejo job's twins, of the values the action ends up with (`scripts.writeEnvCommand`).
    if (x.job.github.forge == .forgejo) {
        const n = all.items.len;
        for (0..n) |i| {
            const e = all.items[i];
            const suffix = if (std.mem.eql(u8, e.name, "GITHUB_ACTION")) "ACTION" else scripts.forgejoTwin(e.name) orelse continue;
            try put(arena, &all, try std.fmt.allocPrint(arena, "FORGEJO_{s}", .{suffix}), e.value);
        }
    }
    const out = try arena.alloc([]const u8, all.items.len);
    for (all.items, out) |e, *o| o.* = try std.fmt.allocPrint(arena, "{s}={s}", .{ e.name, e.value });
    return out;
}

fn put(arena: Allocator, env: *std.ArrayList(job_mod.EnvVar), name: []const u8, value: []const u8) !void {
    for (env.items) |*e| if (std.mem.eql(u8, e.name, name)) {
        e.value = value;
        return;
    };
    try env.append(arena, .{ .name = name, .value = value });
}

/// `<marker><kind> <n> <mark>`, a line as `echo '<marker><kind> <n>' "$ZIG_RUNNER_MARK"` prints it.
fn markerLine(arena: Allocator, kind: []const u8, n: u32, mark: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, job_steps.marker ++ "{s} {d} {s}\n", .{ kind, n, mark });
}

/// The step's file commands as one text, as `scripts.writeCombinedFileCommands` writes `all_<fc>`:
/// each after a `::zig-file-command::<kind> <bytes>` line and followed by a newline, read from the step's
/// layer (one the action removed is empty, as the script's `>>` makes it), then the `ran` marker,
/// empty with the step cache off. Each is read inside the layer, through no symlink.
fn combined(arena: Allocator, layer: []const u8, fc: u32) ![]const u8 {
    var parts: [scripts.fc_kinds.len][2][]const u8 = undefined;
    for (scripts.fc_kinds, &parts) |k, *p| p.* = .{ k, switch (try sandbox.readIn(arena, layer, try scripts.fcPath(arena, k, fc), Backend.max_read)) {
        .text => |t| t,
        .missing, .whiteout => "",
    } };
    return scripts.combine(arena, &parts, "");
}

// --- tests ---

const sink = @import("../sink.zig");
const runner_config = @import("../config.zig");
const testStep = @import("../testing/steps.zig").testStep;
const testJob = @import("../testing/steps.zig").testJob;

/// An image in the native store at `<tmp>/images`, as `images.zig` reads it: a rootfs of a few
/// directories (the tests bind the host's /usr over it, as over the job's) holding
/// `/image-marker`, and `config` as its config.json.
pub fn testImage(arena: Allocator, tmp: *std.testing.TmpDir, ref: []const u8, config: []const u8) ![]const u8 {
    const io = std.testing.io;
    const d = tmp.dir;
    const base = try std.fmt.allocPrint(arena, "images/{s}", .{try images.key(arena, ref)});
    for ([_][]const u8{ "etc/ssl", "usr", "tmp", "dev", "proc", "sys", "root" }) |p|
        try d.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/rootfs/{s}", .{ base, p }));
    for ([_][2][]const u8{ .{ "usr/bin", "bin" }, .{ "usr/lib", "lib" }, .{ "usr/lib64", "lib64" } }) |l|
        try d.symLink(io, l[0], try std.fmt.allocPrint(arena, "{s}/rootfs/{s}", .{ base, l[1] }), .{});
    const files = [_][2][]const u8{
        .{ "rootfs/etc/passwd", "root:x:0:0:root:/root:/bin/sh\n" },
        .{ "rootfs/etc/hosts", "" },
        .{ "rootfs/etc/resolv.conf", "" },
        .{ "rootfs/etc/ld.so.cache", "" },
        .{ "rootfs/image-marker", "in the image\n" },
        .{ "config.json", config },
    };
    for (files) |f| try d.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, f[0] }),
        .data = f[1],
    });
    return std.fmt.allocPrint(arena, "{s}/images", .{try d.realPathFileAlloc(io, ".", arena)});
}

fn dockerStep(image: []const u8, inputs: []const job_mod.Input) job_mod.Step {
    var s = testStep("");
    s.action = .{ .docker = .{ .image = image, .inputs = inputs } };
    return s;
}

test "a docker:// step runs natively in its image, with the workspace and file commands bound in" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin","IMG_VAR=from-image","GITHUB_ACTION=image"],
        \\"Entrypoint":["/bin/sh","-c"],
        \\"Cmd":["echo default command; test -f /github/home/kept && echo home kept; test -e /container-only || echo container layer gone; exit 4"]}}
    );

    var s1 = testStep("echo from-job > in.txt");
    s1.name = "job";
    var s2 = dockerStep("zr-test/tool:1", &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"pwd; cat in.txt; echo from-action > out.txt; " ++
            "rm in.txt; echo said=hi >> $GITHUB_OUTPUT; echo FROM_ACTION=yes >> $GITHUB_ENV; " ++
            "echo HOME=$HOME GW=$GITHUB_WORKSPACE IMG=$IMG_VAR ACTION=$GITHUB_ACTION " ++
            "WHO=$INPUT_WHO STEP=$STEP_VAR; cat /image-marker; " ++
            "test -s /github/workflow/event.json && echo event; touch /github/home/kept " ++
            "/container-only; echo MARK=${ZIG_RUNNER_MARK-unset}\"" } },
        .{ .name = "who", .value = .{ .lit = "world" } },
    });
    s2.context_name = "act";
    s2.env = &.{.{ .name = "STEP_VAR", .value = .{ .lit = "from the step" } }};
    var s3 = testStep("cat out.txt; test -e in.txt || echo in.txt gone; " ++
        "test -e /image-marker || echo image not in the job; echo FROM_ACTION=$FROM_ACTION OUT=$OUT");
    s3.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.act.outputs.said" } }};
    // The image's own entrypoint and command, which fails the step.
    var s4 = dockerStep("zr-test/tool:1", &.{});
    s4.continue_on_error = .{ .lit = "true" };
    // A command the image does not have.
    var s5 = dockerStep("zr-test/tool:1", &.{.{ .name = "entrypoint", .value = .{ .lit = "no-such-tool" } }});
    s5.condition = "always()";
    s5.continue_on_error = .{ .lit = "true" };
    const job = testJob(&.{ s1, s2, s3, s4, s5 });

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});

    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[1].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[2].outcome);
    try std.testing.expectEqual(job_steps.Outcome.failure, res.steps[3].outcome);
    try std.testing.expectEqual(@as(i32, 4), res.steps[3].exit_code);
    try std.testing.expectEqual(job_steps.Outcome.failure, res.steps[4].outcome);
    try std.testing.expectEqual(@as(i32, 127), res.steps[4].exit_code);
    const expect = [_][]const u8{
        "Engine: native",
        "image: zr-test/tool:1",
        "/github/workspace",
        "from-job",
        "HOME=/github/home GW=/github/workspace IMG=from-image ACTION=docker://zr-test/tool:1 " ++
            "WHO=world STEP=from the step",
        "in the image",
        "event",
        "MARK=unset",
        // What the action wrote in the workspace is the job's, deletions included.
        "from-action",
        "in.txt gone",
        "image not in the job",
        "FROM_ACTION=yes OUT=hi",
        "default command",
        // /github/home is the job's Docker actions'; the container's own layer went with it.
        "home kept",
        "container layer gone",
        "exec: \"no-such-tool\": executable file not found in $PATH",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s}\n", .{e});
        return error.TestUnexpectedResult;
    };
}

test "a Forgejo job's Docker action has FORGEJO_ACTION beside GITHUB_ACTION; a GitHub job's has not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"],"Entrypoint":["/bin/sh","-c"]}}
    );
    const step = dockerStep("zr-test/tool:1", &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"echo GH=$GITHUB_ACTION FJ=${FORGEJO_ACTION-unset}\"" } },
    });
    for ([_]job_mod.Forge{ .forgejo, .github }) |forge| {
        var job = testJob(&.{step});
        job.github.forge = forge;
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectEqual(job_steps.Outcome.success, res.steps[0].outcome);
        const want = if (forge == .forgejo)
            "GH=docker://zr-test/tool:1 FJ=docker://zr-test/tool:1"
        else
            "GH=docker://zr-test/tool:1 FJ=unset";
        try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
    }
}

test "a Docker action's own PID 1 hears a native cancel, as `docker stop` tells it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"],"Entrypoint":["/bin/sh","-c"],"Cmd":["true"]}}
    );
    var s1 = dockerStep("zr-test/tool:1", &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = Backend.ownSleeps(arena, "-c \"trap 'echo int > got-int; exit 0' INT; " ++
            "sleep 613.77 & wait\"") } },
    });
    s1.name = "action";
    var s2 = testStep("cat got-int");
    s2.condition = "always()";
    const r = try Backend.runCancelled(arena, cfg, testJob(&.{ s1, s2 }), .{ .when = "613.77" });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    // By SIGINT: SIGTERM, 7.5 s on, would have ended it with its trap never run and no `got-int`.
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[1].outcome);
}

test "a Docker action that ignores every signal is dead at the ladder's end, whatever it started" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    // It ends by itself if the kill fails, and the checks below then fail.
    var s1 = dockerStep("zr-test/tool:1", &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = Backend.ownSleeps(arena, "-c \"trap '' INT TERM HUP; setsid sleep 613.87 & " ++
            "sleep 0.2; for i in $(seq 1 300); do sleep 0.1; done; echo out''lived-the-ladder\"") } },
    });
    s1.name = "action";
    const r = try Backend.runCancelled(arena, cfg, testJob(&.{s1}), .{ .when = "613.87", .grace_ms = 3_000 });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    try Backend.expectLines(r.text, &.{"The step did not stop: killing it."});
    try std.testing.expect(std.mem.indexOf(u8, r.text, "outlived-the-ladder") == null);
    try std.testing.expect(!Backend.processRuns("613.87"));
}

test "unsupported: a docker:// step needs its image in the native store, run as root" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = try testImage(arena, &tmp, "zr-test/root:1", "{\"config\":{\"User\":\"0:0\"}}");
    _ = try testImage(arena, &tmp, "zr-test/user:1", "{\"config\":{\"User\":\"actionuser\"}}");
    const Case = struct { image: []const u8, store: []const u8, why: ?[]const u8 };
    for ([_]Case{
        .{ .image = "zr-test/root:1", .store = dir, .why = null },
        // Without the tests' directory the image is pulled; not done here (no network).
        .{ .image = "zr-test/other:1", .store = dir, .why = "zr-test/other:1 is not in the tests' images directory" },
        .{ .image = "zr-test/user:1", .store = dir, .why = "USER actionuser" },
    }) |c| {
        const job = testJob(&.{dockerStep(c.image, &.{})});
        const why = try unsupported(arena, std.testing.allocator, io, job, .{ .images = c.store });
        if (c.why) |want| {
            try std.testing.expect(std.mem.indexOf(u8, why.?, want) != null);
        } else try std.testing.expect(why == null);
    }
}

test "on a root runner, what a Docker action writes in the workspace is the runner user's" {
    if (std.os.linux.geteuid() != 0) {
        std.debug.print("native backend test skipped: it needs root\n", .{});
        return error.SkipZigTest;
    }
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    // /github is the runner user's in the provisioned image (`set_up.provisionScript`),
    try tmp.dir.createDirPath(io, "rootfs/github");
    const github = try std.fmt.allocPrintSentinel(arena, "{s}/github", .{cfg.rootfs}, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.chown(github, 1001, 1001));
    // and /tmp is everyone's, for the runner user's step scripts.
    const tmp_dir = try std.fmt.allocPrintSentinel(arena, "{s}/tmp", .{cfg.rootfs}, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.chmod(tmp_dir, 0o1777));

    // The second time with a process the first step leaves running, whose sandbox the action and
    // the steps after it then share (`Backend.KeptSandbox`).
    for ([_][]const u8{ "", Backend.leaves }) |left| {
        var s1 = testStep(try std.fmt.allocPrint(arena, "{s}echo kept > kept.txt", .{left}));
        s1.name = "job";
        const s2 = dockerStep("zr-test/tool:1", &.{
            .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
            .{ .name = "args", .value = .{ .lit = "-c \"id -u; echo made > made.txt; mkdir sub; " ++
                "echo x > sub/f; ln -s /etc/passwd link; echo changed >> kept.txt\"" } },
        });
        const s3 = testStep("id -u; echo more >> made.txt && echo more >> sub/f && " ++
            "echo more >> kept.txt && stat -c 'owner %u' made.txt sub sub/f kept.txt . && " ++
            "stat -c 'link %u' /etc/passwd\n" ++ Backend.left_runs);
        const job = testJob(&.{ s1, s2, s3 });

        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, io, .{
            .native = cfg,
            .step_user = .runner,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        // The action ran as root, the step after it as the runner user, and every file the action
        // made or changed is the runner user's; the symlink's target was not followed.
        try std.testing.expect(std.mem.indexOf(u8, text, "step 2 stdout] 0") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "step 3 stdout] 1001") != null);
        try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, text, "owner 1001"));
        try std.testing.expect(std.mem.indexOf(u8, text, "link 0") != null);
        if (left.len > 0) try Backend.expectLeft(cfg, text);
    }

    // The action as the job's first step makes the file commands' directory, as root: the
    // runner user's step after it still writes its own there (runner-bench's e2e `docker` job).
    const first = dockerStep("zr-test/tool:1", &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"echo FROM_DOCKER=yes >> $GITHUB_ENV\"" } },
    });
    const after = testStep("test \"$FROM_DOCKER\" = yes && echo v=1 >> \"$GITHUB_OUTPUT\" && " ++
        "echo wrote its output");
    var w2: std.Io.Writer.Allocating = .init(arena);
    var log2: sink.LogSink = .{ .stdout = .{ .writer = &w2.writer } };
    const res2 = try job_steps.run(arena, io, .{
        .native = cfg,
        .step_user = .runner,
        .gpa = std.testing.allocator,
    }, testJob(&.{ first, after }), &log2);
    errdefer std.debug.print("{s}\n", .{w2.written()});
    for (res2.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
    try std.testing.expect(std.mem.indexOf(u8, w2.written(), "wrote its output") != null);
}

test "unsupported: a docker:// step that never runs pulls nothing and decides nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try testImage(arena, &tmp, "zr-test/root:1", "{\"config\":{\"User\":\"0:0\"}}");
    _ = try testImage(arena, &tmp, "zr-test/user:1", "{\"config\":{\"User\":\"actionuser\"}}");
    const missing = "zr-test/missing:1 is not in";
    const Case = struct { condition: []const u8, image: []const u8, why: ?[]const u8 };
    for ([_]Case{
        // Never true: not looked at, whether the image is missing or a user's.
        .{ .condition = "false", .image = "zr-test/missing:1", .why = null },
        .{ .condition = "${{ 1 == 2 }}", .image = "zr-test/missing:1", .why = null },
        .{ .condition = "false", .image = "zr-test/user:1", .why = null },
        // It may run, whatever the job's state or contexts say: judged as before.
        .{ .condition = "success()", .image = "zr-test/missing:1", .why = missing },
        .{ .condition = "failure()", .image = "zr-test/missing:1", .why = missing },
        .{ .condition = "github.event_name == 'push'", .image = "zr-test/missing:1", .why = missing },
        .{ .condition = "hashFiles('x') == 'y'", .image = "zr-test/missing:1", .why = missing },
        .{ .condition = "true", .image = "zr-test/root:1", .why = null },
    }) |c| {
        var s = dockerStep(c.image, &.{});
        s.condition = c.condition;
        // A step after it, which runs: the one that decides.
        const job = testJob(&.{ s, dockerStep("zr-test/root:1", &.{}) });
        const why = try unsupported(arena, std.testing.allocator, std.testing.io, job, .{ .images = dir });
        errdefer std.debug.print("{s}: {?s}\n", .{ c.condition, why });
        if (c.why) |want| {
            try std.testing.expect(std.mem.indexOf(u8, why.?, want) != null);
        } else try std.testing.expect(why == null);
    }
}

test "a job whose docker:// step never runs stays native, though its image cannot be pulled" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/tool:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"],"Entrypoint":["/bin/sh","-c"],"Cmd":["echo ran in image"]}}
    );
    var dead = dockerStep("zr-test/missing:1", &.{});
    dead.condition = "false";
    // The step that runs follows, so a job the pre-check leaves to the native backend runs it.
    const job = testJob(&.{ dead, dockerStep("zr-test/tool:1", &.{}) });
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expectEqual(job_steps.Outcome.skipped, res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[1].outcome);
    try std.testing.expect(std.mem.indexOf(u8, text, "Engine: native") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "ran in image") != null);
}

test "an image's USER, as Docker resolves it, as ids the job reaches" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    // The user is in the upper layer; the group file is the lower one's.
    try tmp.dir.createDirPath(io, "lower/etc");
    try tmp.dir.createDirPath(io, "upper/etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/etc/passwd", .data = "app:x:7:7::/h:/bin/sh\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "lower/etc/group", .data = "staff:x:50:app,actionuser\nuser:x:1501:\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "upper/etc/passwd", .data = "actionuser:x:1500:1500::/home/a:/bin/sh\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const stack = [_][]const u8{
        try std.fmt.allocPrint(arena, "{s}/upper", .{root}),
        try std.fmt.allocPrint(arena, "{s}/lower", .{root}),
    };
    // A name the top layer has; its file hides the lower one's, so `app` is not there.
    const named = (try resolveUser(arena, &stack, "actionuser")).ok;
    try std.testing.expectEqual(@as(u32, 1500), named.uid);
    try std.testing.expectEqual(@as(u32, 1500), named.gid);
    try std.testing.expectEqualSlices(u32, &.{50}, named.groups);
    try std.testing.expect((try resolveUser(arena, &stack, "app")) == .refused);
    // A number the image does not list is Docker's too: gid 0 unless one is given.
    const bare = (try resolveUser(arena, &stack, "4000")).ok;
    try std.testing.expectEqual(@as(u32, 4000), bare.uid);
    try std.testing.expectEqual(@as(u32, 0), bare.gid);
    const both = (try resolveUser(arena, &stack, "4000:1501")).ok;
    try std.testing.expectEqual(@as(u32, 1501), both.gid);
    // Past the job's ids: not native, whoever the user is.
    try std.testing.expect((try resolveUser(arena, &stack, "70000")) == .refused);
    try std.testing.expect((try resolveUser(arena, &stack, "1:70000")) == .refused);
}

test "on a root runner, a Docker action as the image's USER writes the workspace and file commands" {
    if (std.os.linux.geteuid() != 0) {
        std.debug.print("native backend test skipped: it needs root\n", .{});
        return error.SkipZigTest;
    }
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.images = try testImage(arena, &tmp, "zr-test/user:1",
        \\{"config":{"User":"actionuser","Env":["PATH=/usr/bin:/bin"]}}
    );
    // The image's own files: the user's home is theirs, and /etc/group names a group of theirs.
    const base = try std.fmt.allocPrint(arena, "images/{s}/rootfs", .{try images.key(arena, "zr-test/user:1")});
    try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/etc/passwd", .{base}),
        .data = "root:x:0:0:root:/root:/bin/sh\nactionuser:x:1500:1500::/home/actionuser:/bin/sh\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/etc/group", .{base}),
        .data = "root:x:0:\nactionuser:x:1500:\nstaff:x:50:actionuser\n",
    });
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/home/actionuser", .{base}));
    const image_home = try std.fmt.allocPrintSentinel(arena, "{s}/{s}/rootfs/home/actionuser", .{
        cfg.images,
        try images.key(arena, "zr-test/user:1"),
    }, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.chown(image_home, 1500, 1500));
    // /github is the runner user's in the provisioned image, /tmp is everyone's.
    try tmp.dir.createDirPath(io, "rootfs/github");
    const github = try std.fmt.allocPrintSentinel(arena, "{s}/github", .{cfg.rootfs}, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.chown(github, 1001, 1001));
    const tmp_dir = try std.fmt.allocPrintSentinel(arena, "{s}/tmp", .{cfg.rootfs}, 0);
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.chmod(tmp_dir, 0o1777));

    for ([_]struct { user: runner_config.StepUser, job: u32, left: []const u8 = "" }{
        .{ .user = .runner, .job = 1001 },
        .{ .user = .root, .job = 0 },
        // Over the sandbox of a process the first step leaves running (`Backend.KeptSandbox`).
        .{ .user = .runner, .job = 1001, .left = Backend.leaves },
        .{ .user = .root, .job = 0, .left = Backend.leaves },
    }) |c| {
        var s1 = testStep(try std.fmt.allocPrint(arena, "{s}echo kept > kept.txt; mkdir keep-dir; echo in-dir > keep-dir/f", .{c.left}));
        s1.name = "job";
        // As the image's user: it reads and changes what the job made, makes its own files and
        // directories, writes its file commands and /github/home, has its group, and writes
        // nothing of the image but its own home.
        const s2 = dockerStep("zr-test/user:1", &.{
            .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
            .{ .name = "args", .value = .{ .lit = "-c \"echo ids=$(id -u):$(id -g):$(id -G); " ++
                "cat kept.txt keep-dir/f; echo changed >> kept.txt; echo made > made.txt; " ++
                "mkdir sub; echo x > sub/f; echo said=hi >> $GITHUB_OUTPUT; " ++
                "echo FROM_ACTION=yes >> $GITHUB_ENV; echo HOME=$HOME; touch /github/home/h; " ++
                "echo mine >> /home/actionuser/f; rm keep-dir/f; " ++
                "test -w /etc/passwd || echo etc not writable; test -s /github/workflow/event.json " ++
                "&& echo event\"" } },
        });
        // The job's user after it: every file is theirs, the action's included.
        const s3 = testStep("id -u; echo more >> made.txt && echo more >> sub/f && " ++
            "echo more >> kept.txt && stat -c 'owner %u' made.txt sub sub/f kept.txt . && " ++
            "stat -c 'home %u' /github/home/h && test \"$FROM_ACTION\" = yes && echo env ok; " ++
            "ls keep-dir | wc -l\n" ++ Backend.left_runs);
        const job = testJob(&.{ s1, s2, s3 });

        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, io, .{
            .native = cfg,
            .step_user = c.user,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        try std.testing.expect(std.mem.indexOf(u8, text, "Engine: native") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "ids=1500:1500:1500 50") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "HOME=/github/home") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "etc not writable") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "event") != null);
        try std.testing.expect(std.mem.indexOf(u8, text, "env ok") != null);
        const owner = try std.fmt.allocPrint(arena, "owner {d}", .{c.job});
        try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, text, owner));
        const home_owner = try std.fmt.allocPrint(arena, "home {d}", .{c.job});
        try std.testing.expect(std.mem.indexOf(u8, text, home_owner) != null);
        if (c.left.len > 0) try Backend.expectLeft(cfg, text);

        // The action as the job's first step, as the image's user: its file commands are
        // applied, and the job's user's step after it writes its own beside them.
        const first = dockerStep("zr-test/user:1", &.{
            .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
            .{ .name = "args", .value = .{ .lit = "-c \"echo FROM_DOCKER=yes >> $GITHUB_ENV\"" } },
        });
        const after = testStep("test \"$FROM_DOCKER\" = yes && echo v=1 >> \"$GITHUB_OUTPUT\" && " ++
            "echo wrote its output");
        var w2: std.Io.Writer.Allocating = .init(arena);
        var log2: sink.LogSink = .{ .stdout = .{ .writer = &w2.writer } };
        const res2 = try job_steps.run(arena, io, .{
            .native = cfg,
            .step_user = c.user,
            .gpa = std.testing.allocator,
        }, testJob(&.{ first, after }), &log2);
        errdefer std.debug.print("{s}\n", .{w2.written()});
        for (res2.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        try std.testing.expect(std.mem.indexOf(u8, w2.written(), "wrote its output") != null);
    }
}

test "an ADD's URL is not fetched from loopback, link-local or, unless allowed, private addresses" {
    try std.testing.expectEqual(net_client.Deny.private, addDeny(false));
    try std.testing.expectEqual(net_client.Deny.local, addDeny(true));
}

const testserver = @import("../testing/github_testserver.zig");

fn expectEmptyDir(dir: std.Io.Dir) !void {
    var it = dir.iterate();
    if (try it.next(std.testing.io)) |e| {
        std.debug.print("left behind: {s}\n", .{e.name});
        return error.TestUnexpectedResult;
    }
}

test "an ADD's download goes to a file named by its content, in less memory than its size" {
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const memory = try std.testing.allocator.alloc(u8, 256 << 10);
    defer std.testing.allocator.free(memory);
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const arena = fixed.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var buf: [96]u8 = undefined;
    const got = try download(arena, io, dir, .{
        .url = server.url(&buf, "127.0.0.1", "/blob/8388608"),
        .max_response = 8 << 20,
    });

    const data = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(data);
    for (data, 0..) |*c, i| c.* = testserver.blobByte(i);
    var sum: [32]u8 = undefined;
    Sha256.hash(data, &sum, .{});
    const hex = std.fmt.bytesToHex(sum, .lower);
    try std.testing.expectEqualStrings(&hex, &got.digest);
    const name = std.fs.path.basename(got.file);
    try std.testing.expectEqualStrings("ADD-", name[0..4]);
    try std.testing.expectEqualStrings(hex[0..32], name[4..]);
    const kept = try tmp.dir.readFileAlloc(io, name, std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(kept);
    try std.testing.expect(std.mem.eql(u8, data, kept));
    try tmp.dir.deleteFile(io, name);
    try expectEmptyDir(tmp.dir);
}

test "an ADD's download that is too large, refused, cut short or cancelled leaves no file" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: testserver.Server = undefined;
    try server.start();
    defer server.stop();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var buf: [96]u8 = undefined;
    const large = server.url(&buf, "127.0.0.1", "/blob/8388608");
    const over = download(arena, io, dir, .{ .url = large, .max_response = (8 << 20) - 1 });
    try std.testing.expectError(error.BodyTooLarge, over);
    try expectEmptyDir(tmp.dir);
    const denied = download(arena, io, dir, .{ .url = large, .deny = .local });
    try std.testing.expectError(error.AddressRefused, denied);
    const refused = server.url(&buf, "127.0.0.1", "/unavailable/1");
    try std.testing.expectError(error.BadStatus, download(arena, io, dir, .{ .url = refused }));
    try expectEmptyDir(tmp.dir);

    const stalled = server.url(&buf, "127.0.0.1", "/stalled");
    const late = download(arena, io, dir, .{ .url = stalled, .total = .fromMilliseconds(300) });
    try std.testing.expectError(error.Timeout, late);
    try expectEmptyDir(tmp.dir);
    var f = try io.concurrent(download, .{ arena, io, dir, net_client.Options{ .url = stalled } });
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expectError(error.Canceled, f.cancel(io));
    try expectEmptyDir(tmp.dir);
}
