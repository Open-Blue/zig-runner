//! buildx's `docker-container` driver, stood in for (stage 5b of docs/docker-api.md).
//!
//! `docker/setup-buildx-action` makes a builder of its own by default: buildx asks the daemon for a
//! privileged `moby/buildkit` container named `buildx_buildkit_<builder>0`, starts it, and talks to
//! the `buildkitd` in it through `docker exec`: `buildctl debug workers` until it answers, then
//! `buildctl dial-stdio`, whose stdin and stdout carry BuildKit's gRPC API as raw HTTP/2. No such
//! container runs here. The job's API keeps a record of the builder (`Stand`) and answers what
//! buildx asks of it as the daemon would: its inspect, start, stop and removal, its state volume's,
//! its config file's copy, and the two execs. `dial-stdio`'s stream is served by the runner's own
//! BuildKit server (`buildkit.zig`), the one the `docker` driver reaches through `/grpc`.
//!
//! Before it, buildx probes the daemon for GPUs with a container of the same image that only runs
//! `/bin/true` with a GPU device request: its start fails with Docker's own message for a daemon
//! without them, which is what this machine is to buildx.
//!
//! Carried out or refused, never ignored: a builder container whose options would make it do
//! something the runner's BuildKit does not (a config file with settings, flags of `buildkitd`'s
//! other than the entitlements and `--debug`, its own environment, binds, resource limits, another
//! image), an exec of anything but those two commands, and any other `moby/buildkit` container are
//! refused by name.

const std = @import("std");
const Allocator = std.mem.Allocator;

const docker_images = @import("docker_images.zig");

/// Builders a job may have at once, the execs of them remembered, and the GPU probes waiting for
/// their start. A job makes one builder (two with `docker buildx create` run twice).
pub const max_builders = 8;
pub const max_execs = 64;
const max_probes = 8;
const max_pulls = 8;
const max_name = 128;

pub const Id = [64]u8;

/// The `buildctl` commands buildx runs in its builder: the readiness check, and the API's stream.
pub const Command = enum { workers, dial_stdio };

const max_exports = 32;

pub const Export = struct {
    digest: [80]u8 = undefined,
    digest_len: usize = 0,
    image: [80]u8 = undefined,
    image_len: usize = 0,
};

pub const Builder = struct {
    id: Id,
    name_buf: [max_name]u8 = undefined,
    name_len: usize = 0,
    image_buf: [max_name]u8 = undefined,
    image_len: usize = 0,
    /// Its state volume (`buildx_buildkit_<builder>0_state`), "" for none.
    volume_buf: [max_name]u8 = undefined,
    volume_len: usize = 0,
    network_buf: [16]u8 = undefined,
    network_len: usize = 0,
    created_ms: i64,
    started_ms: i64 = 0,
    finished_ms: i64 = 0,
    running: bool = false,
    /// What its config's `provenance.d` adds to its builds' provenance (`Config`), one JSON
    /// object; empty for nothing. The server's allocator's (`setProvenanceEnv`).
    provenance_env: []u8 = &.{},

    /// Its stand locked: its provenance environment is now a copy of `env`
    /// (`Config.provenance_env`).
    pub fn setProvenanceEnv(b: *Builder, gpa: Allocator, env: []const u8) !void {
        const copy = try gpa.dupe(u8, env);
        gpa.free(b.provenance_env);
        b.provenance_env = copy;
    }

    pub fn name(b: *const Builder) []const u8 {
        return b.name_buf[0..b.name_len];
    }
    pub fn image(b: *const Builder) []const u8 {
        return b.image_buf[0..b.image_len];
    }
    pub fn volume(b: *const Builder) []const u8 {
        return b.volume_buf[0..b.volume_len];
    }
    pub fn network(b: *const Builder) []const u8 {
        return b.network_buf[0..b.network_len];
    }
};

pub const Exec = struct {
    id: Id,
    builder: Id,
    command: Command,
    state: enum { created, running, done } = .created,
    exit_code: i32 = 0,
};

/// What a job's API holds of its builders. Behind `mu`.
pub const Stand = struct {
    mu: std.Io.Mutex = .init,
    builders: [max_builders]Builder = undefined,
    n_builders: usize = 0,
    /// State volumes whose builder was removed, until their own removal (`docker buildx rm`
    /// removes the container, then the volume).
    volumes: [max_builders][max_name]u8 = undefined,
    volume_lens: [max_builders]usize = @splat(0),
    execs: [max_execs]Exec = undefined,
    n_execs: usize = 0,
    probes: [max_probes]Id = undefined,
    n_probes: usize = 0,
    /// The layouts this job's builds sent (BuildKit's `oci` and `docker` exporters), newest
    /// last: what `docker load` takes (`POST /images/load`).
    exports: [max_exports]Export = undefined,
    n_exports: usize = 0,
    /// The `moby/buildkit` references this job pulled (`pullKey`'s form), oldest first: what an
    /// image inspect finds after the pull, as Docker's would (`pulled`).
    pulls: [max_pulls][max_name]u8 = undefined,
    pull_lens: [max_pulls]usize = @splat(0),

    pub fn lock(st: *Stand, io: std.Io) void {
        st.mu.lockUncancelable(io);
    }
    pub fn unlock(st: *Stand, io: std.Io) void {
        st.mu.unlock(io);
    }

    /// The builder named `ref` (its name, with or without `/`, its ID or a prefix of it of at
    /// least 12). Locked.
    pub fn find(st: *Stand, ref: []const u8) ?*Builder {
        const bare = std.mem.trimStart(u8, ref, "/");
        for (st.builders[0..st.n_builders]) |*b| {
            if (std.mem.eql(u8, b.name(), bare)) return b;
            if (bare.len >= 12 and bare.len <= 64 and std.mem.startsWith(u8, &b.id, bare)) return b;
        }
        return null;
    }

    /// Locked. `error.NameInUse` or `error.Full`.
    pub fn add(st: *Stand, id: Id, spec: Spec, now_ms: i64) !*Builder {
        if (st.find(spec.name) != null) return error.NameInUse;
        if (st.n_builders == max_builders) return error.Full;
        const b = &st.builders[st.n_builders];
        b.* = .{ .id = id, .created_ms = now_ms };
        copyInto(&b.name_buf, &b.name_len, spec.name);
        copyInto(&b.image_buf, &b.image_len, spec.image);
        copyInto(&b.volume_buf, &b.volume_len, spec.volume);
        copyInto(&b.network_buf, &b.network_len, spec.network);
        st.n_builders += 1;
        // A volume left by an earlier builder of the name is its again.
        _ = st.forgetVolume(spec.volume);
        return b;
    }

    /// What the builders hold of `gpa`'s, freed as the job's API stops.
    pub fn deinit(st: *Stand, gpa: Allocator) void {
        for (st.builders[0..st.n_builders]) |*b| gpa.free(b.provenance_env);
        st.n_builders = 0;
    }

    /// Locked: the builder goes, its volume stays until it is removed too.
    pub fn remove(st: *Stand, gpa: Allocator, b: *Builder) void {
        gpa.free(b.provenance_env);
        b.provenance_env = &.{};
        if (b.volume_len > 0) for (&st.volumes, &st.volume_lens) |*v, *len| if (len.* == 0) {
            @memcpy(v[0..b.volume_len], b.volume());
            len.* = b.volume_len;
            break;
        };
        const i = (@intFromPtr(b) - @intFromPtr(&st.builders[0])) / @sizeOf(Builder);
        st.builders[i] = st.builders[st.n_builders - 1];
        st.n_builders -= 1;
        // Its execs are done with it.
        var j: usize = 0;
        while (j < st.n_execs) {
            if (std.mem.eql(u8, &st.execs[j].builder, &b.id)) {
                st.execs[j] = st.execs[st.n_execs - 1];
                st.n_execs -= 1;
            } else j += 1;
        }
    }

    /// Locked. What `DELETE /volumes/{name}` finds: a builder's (in use), one left by a removed
    /// builder (removed now), or none.
    pub fn removeVolume(st: *Stand, name: []const u8) enum { in_use, removed, none } {
        for (st.builders[0..st.n_builders]) |*b| if (b.volume_len > 0 and std.mem.eql(u8, b.volume(), name)) return .in_use;
        return if (st.forgetVolume(name)) .removed else .none;
    }

    fn forgetVolume(st: *Stand, name: []const u8) bool {
        if (name.len == 0) return false;
        for (&st.volumes, &st.volume_lens) |*v, *len| if (len.* == name.len and std.mem.eql(u8, v[0..len.*], name)) {
            len.* = 0;
            return true;
        };
        return false;
    }

    /// Locked. The oldest exec that is done makes room for a new one.
    pub fn addExec(st: *Stand, e: Exec) !void {
        if (st.n_execs == max_execs) {
            const i = for (st.execs[0..st.n_execs], 0..) |x, i| (if (x.state == .done) break i) else return error.Full;
            std.mem.copyForwards(Exec, st.execs[i .. st.n_execs - 1], st.execs[i + 1 .. st.n_execs]);
            st.n_execs -= 1;
        }
        st.execs[st.n_execs] = e;
        st.n_execs += 1;
    }

    /// Locked.
    pub fn findExec(st: *Stand, id: []const u8) ?*Exec {
        for (st.execs[0..st.n_execs]) |*e| if (std.mem.eql(u8, &e.id, id)) return e;
        return null;
    }

    pub fn addProbe(st: *Stand, id: Id) !void {
        if (st.n_probes == max_probes) return error.Full;
        st.probes[st.n_probes] = id;
        st.n_probes += 1;
    }

    /// Locked: the layout with the manifest `digest` was this image's, the job's own.
    pub fn exported(st: *Stand, digest: []const u8, image_id: []const u8) void {
        if (st.n_exports == max_exports) {
            std.mem.copyForwards(Export, st.exports[0 .. max_exports - 1], st.exports[1..]);
            st.n_exports -= 1;
        }
        const e = &st.exports[st.n_exports];
        e.* = .{};
        copyInto(&e.digest, &e.digest_len, digest);
        copyInto(&e.image, &e.image_len, image_id);
        st.n_exports += 1;
    }

    /// Locked: the image of this job's whose layout had the manifest `digest`, copied into `a`.
    pub fn exportedImage(st: *Stand, a: Allocator, digest: []const u8) !?[]const u8 {
        var i = st.n_exports;
        while (i > 0) {
            i -= 1;
            const e = &st.exports[i];
            if (std.mem.eql(u8, e.digest[0..e.digest_len], digest)) return try a.dupe(u8, e.image[0..e.image_len]);
        }
        return null;
    }

    /// Locked: the pull of `key` (`pullKey`) said done. The oldest makes room for a new one.
    pub fn pull(st: *Stand, key: []const u8) void {
        if (st.pulled(key)) return;
        const free = for (st.pull_lens, 0..) |len, i| (if (len == 0) break i) else blk: {
            std.mem.copyForwards([max_name]u8, st.pulls[0 .. max_pulls - 1], st.pulls[1..]);
            std.mem.copyForwards(usize, st.pull_lens[0 .. max_pulls - 1], st.pull_lens[1..]);
            break :blk max_pulls - 1;
        };
        copyInto(&st.pulls[free], &st.pull_lens[free], key);
    }

    /// Locked: whether this job pulled `key` (`pullKey`).
    pub fn pulled(st: *const Stand, key: []const u8) bool {
        for (&st.pulls, st.pull_lens) |*p, len| if (len > 0 and std.mem.eql(u8, p[0..len], key)) return true;
        return false;
    }

    /// Locked: whether `ref` names a probe (its ID, or a prefix of at least 12); taken if `take`.
    pub fn probe(st: *Stand, ref: []const u8, take: bool) bool {
        for (st.probes[0..st.n_probes], 0..) |p, i| if (ref.len >= 12 and ref.len <= 64 and std.mem.startsWith(u8, &p, ref)) {
            if (take) {
                st.probes[i] = st.probes[st.n_probes - 1];
                st.n_probes -= 1;
            }
            return true;
        };
        return false;
    }
};

fn copyInto(buf: []u8, len: *usize, text: []const u8) void {
    const n = @min(buf.len, text.len);
    @memcpy(buf[0..n], text[0..n]);
    len.* = n;
}

/// The prefix of a builder container's name, as buildx makes it.
pub const prefix = "buildx_buildkit_";

/// What a builder is made with: the parts of its create that are kept.
pub const Spec = struct {
    name: []const u8,
    image: []const u8,
    volume: []const u8 = "",
    network: []const u8 = "",
};

/// What a `POST /containers/create` is, to the stand-in.
pub const Create = union(enum) {
    /// Not a `moby/buildkit` container nor one named as a builder: a container like any.
    other,
    /// buildx's GPU probe.
    probe,
    builder: Spec,
    /// Not served: why, for a 501.
    refused: []const u8,
};

/// `ref` (BuildKit's image, `isBuildkitImage`) as `Stand.pull` keeps it, in `buf`:
/// `moby/buildkit:<tag>`, or `moby/buildkit@<digest>`. Null for any other reference.
pub fn pullKey(buf: []u8, ref: []const u8) ?[]const u8 {
    if (!isBuildkitImage(ref)) return null;
    const at = std.mem.indexOfScalar(u8, ref, '@') orelse {
        var nb: [400]u8 = undefined;
        const n = docker_images.normalize(&nb, ref) catch return null;
        return if (n.len <= buf.len and n.len <= max_name) blk: {
            @memcpy(buf[0..n.len], n);
            break :blk buf[0..n.len];
        } else null;
    };
    const key = std.fmt.bufPrint(buf, "moby/buildkit{s}", .{ref[at..]}) catch return null;
    return if (key.len <= max_name) key else null;
}

/// Whether `ref` is BuildKit's image, `moby/buildkit` on Docker Hub (any tag or digest).
pub fn isBuildkitImage(ref: []const u8) bool {
    // `normalize` takes no digest: the name before it is what is checked.
    const name = ref[0 .. std.mem.indexOfScalar(u8, ref, '@') orelse ref.len];
    var buf: [400]u8 = undefined;
    const n = docker_images.normalize(&buf, name) catch return false;
    return std.mem.startsWith(u8, n, "moby/buildkit:");
}

/// What the create of a container named `name` (null for none) with `body` (its JSON) is.
pub fn classify(a: Allocator, name: ?[]const u8, body: []const u8) !Create {
    const named = if (name) |n| std.mem.startsWith(u8, std.mem.trimStart(u8, n, "/"), prefix) else false;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        // The container's own parse answers it.
        return .other;
    };
    if (v != .object) return .other;
    const image = str(v.object.get("Image")) orelse "";
    const buildkit = isBuildkitImage(image);
    if (!named and !buildkit) return .other;
    if (!buildkit) return .{ .refused = try std.fmt.allocPrint(a, "a builder container of the image {s} " ++
        "(buildx's docker-container driver with driver-opt image=): its BuildKit is the runner's own, " ++
        "which stands in for moby/buildkit only", .{try clean(a, image)}) };
    const hc: std.json.ObjectMap = if (v.object.get("HostConfig")) |h| (if (h == .object) h.object else .empty) else .empty;
    if (!named) {
        if (isProbe(v.object, hc)) return .probe;
        return .{ .refused = "a moby/buildkit container other than buildx's builder (buildx_buildkit_*): " ++
            "the runner runs no BuildKit, and stands in for buildx's builder only" };
    }
    // The builder: what it would be run with is the runner's own BuildKit's, or refused.
    if (try flagsRefused(a, v.object.get("Cmd"))) |why| return .{ .refused = why };
    if (nonEmpty(v.object.get("Entrypoint"))) return .{ .refused = "a builder container's own entrypoint" };
    if (v.object.get("Env")) |env| if (env == .array and env.array.items.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (env.array.items, 0..) |e, i| {
            const text = str(e) orelse continue;
            if (i > 0) try names.appendSlice(a, ", ");
            // The names alone: a value may be a secret.
            try names.appendSlice(a, try clean(a, text[0 .. std.mem.indexOfScalar(u8, text, '=') orelse text.len]));
        }
        return .{ .refused = try std.fmt.allocPrint(a, "a builder container's environment (driver-opt env.*): {s}", .{names.items}) };
    };
    const network = str(hc.get("NetworkMode")) orelse "";
    const networks = [_][]const u8{ "", "default", "bridge", "host" };
    for (networks) |n| {
        if (std.mem.eql(u8, n, network)) break;
    } else return .{ .refused = try std.fmt.allocPrint(a, "a builder container on the network {s} " ++
        "(driver-opt network=): its builds run on the job's", .{try clean(a, network)}) };
    for ([_][]const u8{ "Binds", "Devices", "DeviceRequests", "ExtraHosts", "Ulimits", "SecurityOpt", "Tmpfs", "VolumesFrom", "Links", "Dns", "CapAdd", "CapDrop" }) |key|
        if (nonEmpty(hc.get(key))) return .{ .refused = try std.fmt.allocPrint(a, "a builder container's {s}", .{key}) };
    for ([_][]const u8{ "Memory", "MemorySwap", "MemoryReservation", "NanoCpus", "CpuShares", "CpuPeriod", "CpuQuota", "CpuCount", "CpuPercent", "BlkioWeight", "PidsLimit", "ShmSize" }) |key|
        if (nonZero(hc.get(key))) return .{ .refused = try std.fmt.allocPrint(a, "a builder container's resource " ++
            "limit {s} (driver-opt memory, cpu-*): its builds run within the job's", .{key}) };
    for ([_][]const u8{ "CpusetCpus", "CpusetMems", "UsernsMode", "PidMode", "IpcMode", "UTSMode", "Runtime" }) |key|
        if ((str(hc.get(key)) orelse @as([]const u8, "")).len > 0) return .{ .refused = try std.fmt.allocPrint(a, "a builder container's {s}", .{key}) };
    // buildx puts its builders' containers under `/docker/buildx` on a daemon with cgroupfs.
    const cg = str(hc.get("CgroupParent")) orelse "";
    if (cg.len > 0 and !std.mem.eql(u8, cg, "/docker/buildx"))
        return .{ .refused = "a builder container's cgroup parent (driver-opt cgroup-parent=)" };
    var volume: []const u8 = "";
    if (hc.get("Mounts")) |m| if (m == .array) for (m.array.items) |mount| {
        if (mount != .object) return .{ .refused = "a builder container's mount" };
        const kind = str(mount.object.get("Type")) orelse "";
        const source = str(mount.object.get("Source")) orelse "";
        const target = str(mount.object.get("Target")) orelse "";
        if (!std.mem.eql(u8, kind, "volume") or !std.mem.eql(u8, target, "/var/lib/buildkit") or
            !std.mem.startsWith(u8, source, prefix) or source.len > max_name or volume.len > 0)
            return .{ .refused = try std.fmt.allocPrint(a, "a builder container's mount of {s} at {s}: only " ++
                "its state volume at /var/lib/buildkit is stood in for", .{ try clean(a, source), try clean(a, target) }) };
        volume = source;
    };
    const bare = std.mem.trimStart(u8, name.?, "/");
    if (bare.len > max_name) return .{ .refused = "a builder container's name longer than 128 bytes" };
    return .{ .builder = .{ .name = bare, .image = image[0..@min(image.len, max_name)], .volume = volume, .network = network } };
}

/// buildx's GPU probe: `/bin/true` with no network, removed once it ends, asking for every GPU.
fn isProbe(c: std.json.ObjectMap, hc: std.json.ObjectMap) bool {
    const ep = c.get("Entrypoint") orelse return false;
    if (ep != .array or ep.array.items.len != 1) return false;
    if (!std.mem.eql(u8, str(ep.array.items[0]) orelse "", "/bin/true")) return false;
    const dr = hc.get("DeviceRequests") orelse return false;
    if (dr != .array or dr.array.items.len == 0) return false;
    for (dr.array.items) |r| {
        if (r != .object) return false;
        const caps = r.object.get("Capabilities") orelse return false;
        if (caps != .array) return false;
        for (caps.array.items) |set| {
            if (set != .array) return false;
            for (set.array.items) |cap| if (std.mem.eql(u8, str(cap) orelse "", "gpu")) return true;
        }
    }
    return false;
}

/// `buildkitd`'s flags (`--buildkitd-flags`, setup-buildx-action's `buildkitd-flags`): the
/// entitlements, which only allow what a build may then ask for (and the runner refuses
/// `--allow` in a build), `--debug`, and the config file buildx copies (checked by
/// `readConfig`) are served; any other is refused.
fn flagsRefused(a: Allocator, cmd: ?std.json.Value) !?[]const u8 {
    const v = cmd orelse return null;
    if (v != .array) return null;
    const items = v.array.items;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        const flag = str(items[i]) orelse return "a builder container's command";
        const eq = std.mem.indexOfScalar(u8, flag, '=');
        const key = flag[0 .. eq orelse flag.len];
        var value: []const u8 = if (eq) |e| flag[e + 1 ..] else "";
        const takes_value = std.mem.eql(u8, key, "--allow-insecure-entitlement") or std.mem.eql(u8, key, "--config");
        if (takes_value and eq == null) {
            i += 1;
            if (i == items.len) return "a builder container's flag with no value";
            value = str(items[i]) orelse return "a builder container's command";
        }
        if (std.mem.eql(u8, key, "--allow-insecure-entitlement")) {
            if (std.mem.eql(u8, value, "network.host") or std.mem.eql(u8, value, "security.insecure")) continue;
        } else if (std.mem.eql(u8, key, "--config")) {
            if (std.mem.eql(u8, value, "/etc/buildkit/buildkitd.toml")) continue;
        } else if (std.mem.eql(u8, flag, "--debug") or std.mem.eql(u8, flag, "--debug=true")) {
            continue;
        }
        return try std.fmt.allocPrint(a, "the builder's buildkitd flag {s} (buildkitd-flags): its BuildKit " ++
            "is the runner's own; --allow-insecure-entitlement and --debug are served", .{try clean(a, flag)});
    }
    return null;
}

/// The archive buildx copies to `/etc` of its builder before its start, as read
/// (`readConfig`): why it is not served, or what of it the builds take.
pub const Config = struct {
    refused: ?[]const u8 = null,
    /// Its `buildkit/provenance.d/*.json`, BuildKit's provenance environment
    /// (`provenanceEnvDir`): buildx's docker-container driver writes
    /// `github_actions_context.json` there in a GitHub Actions job (the event, the actor, the
    /// repository, the run), which BuildKit adds to each build's provenance. The files' objects
    /// merged in name order, as BuildKit merges them, one JSON object; "" for none.
    provenance_env: []const u8 = "",
};

/// The keys BuildKit's own provenance writes beside the environment, which it refuses in one.
const builtin_provenance_keys = [_][]const u8{ "buildConfig", "builderPlatform", "platform" };

/// The archive buildx copies to `/etc` of its builder before its start: its BuildKit config
/// (`buildkit/buildkitd.toml`, from `--buildkitd-config` or setup-buildx-action's
/// `buildkitd-config-inline`), the certificates it names, and the provenance environment
/// (`buildkit/provenance.d`, above). Served: a config with nothing the runner's BuildKit would
/// do otherwise (`tomlRefusal`), and the provenance environment, which its provenance carries.
/// Anything else is refused by name: the settings would be the builder's, which the runner's
/// BuildKit does not take.
pub fn readConfig(a: Allocator, tar: []const u8) !Config {
    var off: usize = 0;
    var long_name: ?[]const u8 = null;
    const Env = struct { name: []const u8, body: []const u8 };
    var envs: std.ArrayList(Env) = .empty;
    while (off + 512 <= tar.len) {
        const h = tar[off..][0..512];
        if (std.mem.allEqual(u8, h, 0)) break;
        const size = octal(h[124..136]) orelse return .{ .refused = "a builder's config archive that is not a tar" };
        const body_end = off + 512 + size;
        if (body_end > tar.len) return .{ .refused = "a builder's config archive cut short" };
        const body = tar[off + 512 .. body_end];
        const kind = h[156];
        const raw_name = long_name orelse std.mem.sliceTo(h[0..100], 0);
        const name = std.mem.trimStart(u8, std.mem.trimStart(u8, raw_name, "."), "/");
        long_name = null;
        switch (kind) {
            '5' => {},
            '0', 0 => if (std.mem.cutPrefix(u8, name, "buildkit/provenance.d/")) |file| {
                // BuildKit reads the directory's own `.json` files, and nothing else of it.
                if (std.mem.indexOfScalar(u8, file, '/') == null and std.mem.endsWith(u8, file, ".json"))
                    try envs.append(a, .{ .name = file, .body = body });
            } else if (std.mem.eql(u8, name, "buildkit/buildkitd.toml")) {
                if (try tomlRefusal(a, body)) |why| return .{ .refused = why };
            } else if (!blank(body)) return .{ .refused = try std.fmt.allocPrint(a, "a file for the builder " ++
                "(/etc/{s}): its BuildKit is the runner's own, which takes no files of its config", .{try clean(a, name)}) },
            'L' => long_name = std.mem.sliceTo(body, 0),
            'x', 'g' => {},
            else => return .{ .refused = try std.fmt.allocPrint(a, "a builder's config archive with /etc/{s}, which is " ++
                "neither a file nor a directory", .{try clean(a, name)}) },
        }
        off += 512 + std.mem.alignForward(usize, size, 512);
    }
    // Docker takes a tar that ends without its two zero blocks.
    if (envs.items.len == 0) return .{};
    std.mem.sortUnstable(Env, envs.items, {}, struct {
        fn less(_: void, x: Env, y: Env) bool {
            return std.mem.lessThan(u8, x.name, y.name);
        }
    }.less);
    var merged: std.json.ObjectMap = .empty;
    for (envs.items) |e| {
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, e.body, .{}) catch null;
        if (v == null or v.? != .object) return .{ .refused = try std.fmt.allocPrint(a, "the builder's provenance " ++
            "environment /etc/buildkit/provenance.d/{s}, which is not a JSON object", .{try clean(a, e.name)}) };
        var it = v.?.object.iterator();
        while (it.next()) |kv| {
            for (builtin_provenance_keys) |k| if (std.mem.eql(u8, kv.key_ptr.*, k))
                return .{ .refused = try std.fmt.allocPrint(a, "the key {s} in the builder's provenance environment " ++
                    "(/etc/buildkit/provenance.d/{s}): BuildKit's own provenance writes it", .{ k, try clean(a, e.name) }) };
            try merged.put(a, kv.key_ptr.*, kv.value_ptr.*);
        }
    }
    return .{ .provenance_env = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = merged }, .{}) };
}

/// A `buildkitd.toml`'s first setting that the runner's BuildKit would not honour as BuildKit
/// does, named (`registry."docker.io".mirrors`, `worker.oci.gc`); null when it has none. Served:
/// the log's (`debug`, `trace`, `[log]`'s `format` and `level`), which change what is said, not
/// what is built, and `provenanceEnvDir` where buildx puts it.
fn tomlRefusal(a: Allocator, text: []const u8) !?[]const u8 {
    var table: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (line[0] == '[') {
            const end = std.mem.lastIndexOfScalar(u8, line, ']') orelse return try settingRefused(a, line);
            table = std.mem.trim(u8, line[0 .. end + 1], "[] \t");
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return try settingRefused(a, line);
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = tomlValue(line[eq + 1 ..]);
        const setting = if (table.len > 0) try std.fmt.allocPrint(a, "{s}.{s}", .{ table, key }) else key;
        const served = if (std.mem.eql(u8, setting, "debug") or std.mem.eql(u8, setting, "trace"))
            std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "false")
        else if (std.mem.eql(u8, setting, "log.format") or std.mem.eql(u8, setting, "log.level"))
            value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"'
        else if (std.mem.eql(u8, setting, "provenanceEnvDir"))
            std.mem.eql(u8, value, "\"/etc/buildkit/provenance.d\"") or std.mem.eql(u8, value, "\"/etc/buildkit/provenance.d/\"")
        else
            false;
        if (!served) return try settingRefused(a, setting);
    }
    return null;
}

/// A TOML value as written, less a comment after it.
fn tomlValue(text: []const u8) []const u8 {
    const t = std.mem.trim(u8, text, " \t");
    if (t.len > 0 and t[0] == '"') return t;
    const hash = std.mem.indexOfScalar(u8, t, '#') orelse t.len;
    return std.mem.trim(u8, t[0..hash], " \t");
}

fn settingRefused(a: Allocator, setting: []const u8) ![]const u8 {
    return try std.fmt.allocPrint(a, "the BuildKit config setting {s} for the builder (/etc/buildkit/buildkitd.toml: " ++
        "buildkitd-config, buildkitd-config-inline): its BuildKit is the runner's own, which takes only debug, trace, " ++
        "log.format, log.level and provenanceEnvDir as buildx sets it", .{try clean(a, setting)});
}

fn octal(field: []const u8) ?usize {
    const t = std.mem.trim(u8, std.mem.sliceTo(field, 0), " ");
    if (t.len == 0) return 0;
    return std.fmt.parseInt(usize, t, 8) catch null;
}

/// Nothing but blank lines and `#` comments (TOML's).
fn blank(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len > 0 and t[0] != '#') return false;
    }
    return true;
}

// --- `docker load` of a build's layout ---

/// A tar as it streams by (`POST /images/load`'s body), keeping only its `index.json` and
/// `manifest.json`: the layout's names for what it holds. Its other files (the blobs) are passed
/// over: an image is loaded only when its manifest is one this job's build made, which the job's
/// index has already.
pub const TarScan = struct {
    interface: std.Io.Writer,
    a: Allocator,
    head: [512]u8 = undefined,
    head_len: usize = 0,
    /// Of the entry under way: its bytes left, its padding after, and where they go.
    left: u64 = 0,
    pad: u64 = 0,
    keep: ?*std.ArrayList(u8) = null,
    /// A GNU long name (`L`), for the entry after it.
    long: std.ArrayList(u8) = .empty,
    long_next: bool = false,
    index: std.ArrayList(u8) = .empty,
    manifest: std.ArrayList(u8) = .empty,
    done: bool = false,
    /// Why the tar is not one: said instead of a load.
    bad: ?[]const u8 = null,

    const max_kept = 1 << 20;

    pub fn init(a: Allocator, buf: []u8) TarScan {
        return .{ .a = a, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buf, .end = 0 } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const t: *TarScan = @fieldParentPtr("interface", w);
        t.feed(w.buffered()) catch return error.WriteFailed;
        w.end = 0;
        if (data.len == 0) return 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            t.feed(bytes) catch return error.WriteFailed;
            n += bytes.len;
        }
        for (0..splat) |_| {
            t.feed(data[data.len - 1]) catch return error.WriteFailed;
            n += data[data.len - 1].len;
        }
        return n;
    }

    fn feed(t: *TarScan, bytes: []const u8) !void {
        var rest = bytes;
        while (rest.len > 0) {
            if (t.done or t.bad != null) return;
            if (t.left > 0) {
                const n: usize = @min(t.left, rest.len);
                if (t.keep) |k| {
                    if (k.items.len + n > max_kept) {
                        t.bad = "a layout's index over 1 MiB";
                        return;
                    }
                    try k.appendSlice(t.a, rest[0..n]);
                }
                t.left -= n;
                rest = rest[n..];
                continue;
            }
            if (t.pad > 0) {
                const n: usize = @min(t.pad, rest.len);
                t.pad -= n;
                rest = rest[n..];
                continue;
            }
            const n = @min(512 - t.head_len, rest.len);
            @memcpy(t.head[t.head_len..][0..n], rest[0..n]);
            t.head_len += n;
            rest = rest[n..];
            if (t.head_len == 512) {
                t.head_len = 0;
                try t.entry();
            }
        }
    }

    fn entry(t: *TarScan) !void {
        const h = &t.head;
        if (std.mem.allEqual(u8, h, 0)) {
            t.done = true;
            return;
        }
        const size = octal(h[124..136]) orelse {
            t.bad = "a body that is not a tar";
            return;
        };
        t.left = size;
        t.pad = std.mem.alignForward(u64, size, 512) - size;
        const was_long = t.long_next;
        t.long_next = false;
        const name = std.mem.trimStart(u8, if (was_long) std.mem.sliceTo(t.long.items, 0) else std.mem.sliceTo(h[0..100], 0), "./");
        t.keep = switch (h[156]) {
            'L' => blk: {
                t.long.clearRetainingCapacity();
                t.long_next = true;
                break :blk &t.long;
            },
            '0', 0 => if (std.mem.eql(u8, name, "index.json"))
                &t.index
            else if (std.mem.eql(u8, name, "manifest.json")) &t.manifest else null,
            else => null,
        };
    }
};

/// What a load's layout names: each image's manifest digest, with its name if it has one.
pub const Named = struct { digest: []const u8, name: []const u8 };

/// The images an OCI layout's `index.json` lists, as BuildKit's exporters write it.
pub fn indexImages(a: Allocator, index: []const u8) !?[]const Named {
    const Desc = struct { mediaType: []const u8 = "", digest: []const u8, annotations: ?std.json.ArrayHashMap([]const u8) = null };
    const doc = std.json.parseFromSliceLeaky(struct { manifests: []const Desc }, a, index, .{ .ignore_unknown_fields = true }) catch |e| {
        if (e == error.OutOfMemory) return e;
        return null;
    };
    const out = try a.alloc(Named, doc.manifests.len);
    for (doc.manifests, out) |d, *o| o.* = .{
        .digest = d.digest,
        .name = if (d.annotations) |an| (an.map.get("io.containerd.image.name") orelse "") else "",
    };
    return out;
}

/// The command of an exec in a builder, if it is one buildx runs.
pub fn commandOf(body: []const u8, a: Allocator) !union(enum) { ok: Command, refused: []const u8 } {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        return .{ .refused = "an exec whose config is not JSON" };
    };
    if (v != .object) return .{ .refused = "an exec whose config is not an object" };
    if (v.object.get("Tty")) |t| if (t == .bool and t.bool) return .{ .refused = "an exec in the builder with a TTY" };
    if (v.object.get("Detach")) |t| if (t == .bool and t.bool) return .{ .refused = "a detached exec in the builder" };
    var words: std.ArrayList([]const u8) = .empty;
    if (v.object.get("Cmd")) |c| if (c == .array) for (c.array.items) |w| try words.append(a, str(w) orelse "");
    const cmd = try std.mem.join(a, " ", words.items);
    if (std.mem.eql(u8, cmd, "buildctl debug workers")) return .{ .ok = .workers };
    if (std.mem.eql(u8, cmd, "buildctl dial-stdio")) return .{ .ok = .dial_stdio };
    return .{ .refused = try std.fmt.allocPrint(a, "running {s} in buildx's builder container, which " ++
        "zig-runner stands in for: only buildctl debug workers and buildctl dial-stdio are served", .{try clean(a, cmd)}) };
}

/// `buildctl debug workers`' output: the one worker, the runner's.
pub fn workersText(a: Allocator, arch: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "ID\t\t\t\tPLATFORMS\nzig-runner\t\t\tlinux/{s}\n", .{arch});
}

/// Docker's answer to a start of a container that asks for GPUs on a daemon with none.
pub const no_gpu = "could not select device driver \"\" with capabilities: [[gpu]]";

/// The label a builder's inspect carries, saying what it is.
pub const stand_in_label = "org.zig-runner.stand-in";
pub const stand_in_text = "no container runs: zig-runner's own BuildKit serves this builder";

fn str(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn nonEmpty(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .null => false,
        .array => |l| l.items.len > 0,
        .object => |o| o.count() > 0,
        .string => |s| s.len > 0,
        else => true,
    };
}

fn nonZero(v: ?std.json.Value) bool {
    const x = v orelse return false;
    return switch (x) {
        .integer => |n| n != 0,
        .float => |f| f != 0,
        .null => false,
        else => true,
    };
}

/// A name of the client's, printable and short, for a message.
fn clean(a: Allocator, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text[0..@min(text.len, 120)]);
    for (out) |*ch| if (ch.* < 0x20 or ch.* >= 0x7f) {
        ch.* = '?';
    };
    return out;
}

// --- tests ---

const testing = std.testing;

/// The builder's create as buildx 0.30.1 sent it to Docker 29.1.3 (`docker buildx create
/// --driver docker-container --bootstrap`, captured: docs/docker-api.md).
pub const captured_builder =
    \\{"Hostname":"","Domainname":"","User":"","AttachStdin":false,"AttachStdout":false,"AttachStderr":false,"Tty":false,"OpenStdin":false,"StdinOnce":false,"Env":null,"Cmd":["--allow-insecure-entitlement=network.host"],"Image":"moby/buildkit:buildx-stable-1","Volumes":null,"WorkingDir":"","Entrypoint":null,"OnBuild":null,"Labels":null,"HostConfig":{"Binds":null,"ContainerIDFile":"","LogConfig":{"Type":"","Config":null},"NetworkMode":"","PortBindings":null,"RestartPolicy":{"Name":"unless-stopped","MaximumRetryCount":0},"AutoRemove":false,"VolumeDriver":"","VolumesFrom":null,"ConsoleSize":[0,0],"CapAdd":null,"CapDrop":null,"CgroupnsMode":"","Dns":null,"DnsOptions":null,"DnsSearch":null,"ExtraHosts":null,"GroupAdd":null,"IpcMode":"","Cgroup":"","Links":null,"OomScoreAdj":0,"PidMode":"","Privileged":true,"PublishAllPorts":false,"ReadonlyRootfs":false,"SecurityOpt":null,"UTSMode":"","UsernsMode":"","ShmSize":0,"Isolation":"","CpuShares":0,"Memory":0,"NanoCpus":0,"CgroupParent":"","BlkioWeight":0,"BlkioWeightDevice":null,"BlkioDeviceReadBps":null,"BlkioDeviceWriteBps":null,"BlkioDeviceReadIOps":null,"BlkioDeviceWriteIOps":null,"CpuPeriod":0,"CpuQuota":0,"CpuRealtimePeriod":0,"CpuRealtimeRuntime":0,"CpusetCpus":"","CpusetMems":"","Devices":null,"DeviceCgroupRules":null,"DeviceRequests":null,"MemoryReservation":0,"MemorySwap":0,"MemorySwappiness":null,"OomKillDisable":null,"PidsLimit":null,"Ulimits":null,"CpuCount":0,"CpuPercent":0,"IOMaximumIOps":0,"IOMaximumBandwidth":0,"Mounts":[{"Type":"volume","Source":"buildx_buildkit_zrcap0_state","Target":"/var/lib/buildkit"}],"MaskedPaths":null,"ReadonlyPaths":null,"Init":true},"NetworkingConfig":{"EndpointsConfig":null}}
;

/// buildx's GPU probe, as captured with the builder.
pub const captured_probe =
    \\{"Hostname":"","Domainname":"","User":"","AttachStdin":false,"AttachStdout":false,"AttachStderr":false,"Tty":false,"OpenStdin":false,"StdinOnce":false,"Env":null,"Cmd":null,"Image":"moby/buildkit:buildx-stable-1","Volumes":null,"WorkingDir":"","Entrypoint":["/bin/true"],"OnBuild":null,"Labels":null,"HostConfig":{"Binds":null,"ContainerIDFile":"","LogConfig":{"Type":"","Config":null},"NetworkMode":"none","PortBindings":null,"RestartPolicy":{"Name":"","MaximumRetryCount":0},"AutoRemove":true,"VolumeDriver":"","VolumesFrom":null,"ConsoleSize":[0,0],"CapAdd":null,"CapDrop":null,"CgroupnsMode":"","Dns":null,"DnsOptions":null,"DnsSearch":null,"ExtraHosts":null,"GroupAdd":null,"IpcMode":"","Cgroup":"","Links":null,"OomScoreAdj":0,"PidMode":"","Privileged":false,"PublishAllPorts":false,"ReadonlyRootfs":false,"SecurityOpt":null,"UTSMode":"","UsernsMode":"","ShmSize":0,"Isolation":"","CpuShares":0,"Memory":0,"NanoCpus":0,"CgroupParent":"","BlkioWeight":0,"BlkioWeightDevice":null,"BlkioDeviceReadBps":null,"BlkioDeviceWriteBps":null,"BlkioDeviceReadIOps":null,"BlkioDeviceWriteIOps":null,"CpuPeriod":0,"CpuQuota":0,"CpuRealtimePeriod":0,"CpuRealtimeRuntime":0,"CpusetCpus":"","CpusetMems":"","Devices":null,"DeviceCgroupRules":null,"DeviceRequests":[{"Driver":"","Count":-1,"DeviceIDs":null,"Capabilities":[["gpu"]],"Options":{}}],"MemoryReservation":0,"MemorySwap":0,"MemorySwappiness":null,"OomKillDisable":null,"PidsLimit":null,"Ulimits":null,"CpuCount":0,"CpuPercent":0,"IOMaximumIOps":0,"IOMaximumBandwidth":0,"MaskedPaths":null,"ReadonlyPaths":null},"NetworkingConfig":{"EndpointsConfig":null}}
;

test "api_buildx: buildx's builder and GPU probe, as captured, are recognised; what they would do otherwise is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try classify(a, "buildx_buildkit_zrcap0", captured_builder);
    try testing.expectEqualStrings("buildx_buildkit_zrcap0", b.builder.name);
    try testing.expectEqualStrings("buildx_buildkit_zrcap0_state", b.builder.volume);
    try testing.expectEqualStrings("moby/buildkit:buildx-stable-1", b.builder.image);
    try testing.expect((try classify(a, null, captured_probe)) == .probe);
    try testing.expect((try classify(a, null, "{\"Image\":\"alpine:3\"}")) == .other);
    try testing.expect((try classify(a, "web", "{\"Image\":\"nginx\"}")) == .other);
    for ([_][]const u8{ "moby/buildkit", "docker.io/moby/buildkit:v0.26.2", "index.docker.io/moby/buildkit@sha256:" ++ @as([64]u8, @splat('a')) }) |ref|
        try testing.expect(isBuildkitImage(ref));
    for ([_][]const u8{ "ghcr.io/moby/buildkit:1", "moby/buildkitd:1", "moby/buildkit-x" }) |ref| try testing.expect(!isBuildkitImage(ref));
    // A pull is kept by one key for each way of writing it; the newest eight are.
    var kb: [400]u8 = undefined;
    try testing.expectEqualStrings("moby/buildkit:latest", pullKey(&kb, "docker.io/moby/buildkit").?);
    try testing.expectEqualStrings("moby/buildkit:buildx-stable-1", pullKey(&kb, "index.docker.io/moby/buildkit:buildx-stable-1").?);
    const pinned = "moby/buildkit@sha256:" ++ @as([64]u8, @splat('a'));
    try testing.expectEqualStrings(pinned, pullKey(&kb, "docker.io/" ++ pinned).?);
    try testing.expect(pullKey(&kb, "alpine:3") == null);
    var st: Stand = .{};
    st.pull("moby/buildkit:buildx-stable-1");
    try testing.expect(st.pulled("moby/buildkit:buildx-stable-1"));
    try testing.expect(!st.pulled("moby/buildkit:latest"));
    for (0..max_pulls) |i| st.pull(try std.fmt.allocPrint(a, "moby/buildkit:v{d}", .{i}));
    try testing.expect(!st.pulled("moby/buildkit:buildx-stable-1"));
    try testing.expect(st.pulled("moby/buildkit:v0") and st.pulled("moby/buildkit:v7"));
    // setup-buildx-action's default flags, split as its shell does.
    const flags = "{\"Image\":\"moby/buildkit:buildx-stable-1\",\"Cmd\":[\"--allow-insecure-entitlement\",\"security.insecure\"," ++
        "\"--allow-insecure-entitlement\",\"network.host\",\"--debug\"],\"HostConfig\":{\"Privileged\":true,\"NetworkMode\":\"host\"}}";
    try testing.expect((try classify(a, "buildx_buildkit_ci0", flags)) == .builder);
    const Case = struct { name: ?[]const u8, body: []const u8, says: []const u8 };
    const cases = [_]Case{
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"example.com/my/buildkit:1\"}", .says = "of the image example.com/my/buildkit:1" },
        .{ .name = null, .body = "{\"Image\":\"moby/buildkit:v0.26.2\",\"Cmd\":[\"buildkitd\"]}", .says = "other than buildx's builder" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"Cmd\":[\"--oci-worker-gc=false\"]}", .says = "flag --oci-worker-gc=false" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"Env\":[\"TOKEN=hunter2\"]}", .says = "environment (driver-opt env.*): TOKEN" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"HostConfig\":{\"Memory\":1000000}}", .says = "resource limit Memory" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"HostConfig\":{\"Binds\":[\"/:/h\"]}}", .says = "container's Binds" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"HostConfig\":{\"NetworkMode\":\"none\"}}", .says = "network none" },
        .{ .name = "buildx_buildkit_ci0", .body = "{\"Image\":\"moby/buildkit:latest\",\"HostConfig\":{\"Mounts\":[{\"Type\":\"bind\",\"Source\":\"/srv\",\"Target\":\"/var/lib/buildkit\"}]}}", .says = "mount of /srv" },
    };
    for (cases) |c| {
        const got = try classify(a, c.name, c.body);
        errdefer std.debug.print("{s}: {any}\n", .{ c.body, got });
        try testing.expect(std.mem.indexOf(u8, got.refused, c.says) != null);
    }
    // A secret's value never in the refusal.
    const env = try classify(a, "buildx_buildkit_ci0", cases[3].body);
    try testing.expect(std.mem.indexOf(u8, env.refused, "hunter2") == null);
}

fn tarOf(a: Allocator, files: []const struct { name: []const u8, body: ?[]const u8 }) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (files) |f| {
        var h: [512]u8 = @splat(0);
        @memcpy(h[0..f.name.len], f.name);
        const size = if (f.body) |b| b.len else 0;
        _ = try std.fmt.bufPrint(h[124..135], "{o:0>11}", .{size});
        h[156] = if (f.body == null) '5' else '0';
        try out.appendSlice(a, &h);
        if (f.body) |b| {
            try out.appendSlice(a, b);
            try out.appendNTimes(a, 0, std.mem.alignForward(usize, b.len, 512) - b.len);
        }
    }
    try out.appendNTimes(a, 0, 1024);
    return out.items;
}

test "api_buildx: a builder's config is served when it sets nothing the build would do otherwise, and refused naming the setting when it does" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // buildx's own with no config given: an empty archive.
    const none = try readConfig(a, &@as([1024]u8, @splat(0)));
    try testing.expect(none.refused == null);
    try testing.expectEqualStrings("", none.provenance_env);
    // Comments, and the log's settings, change nothing about what is built.
    const quiet = try readConfig(a, try tarOf(a, &.{
        .{ .name = "buildkit", .body = null },
        .{ .name = "buildkit/buildkitd.toml", .body = "# nothing\n\ndebug = true\ntrace = false # loud\n" ++
            "provenanceEnvDir = \"/etc/buildkit/provenance.d\"\n[log]\n  format = \"json\"\n  level = \"debug\"\n" },
    }));
    try testing.expect(quiet.refused == null);
    // Settings the runner's BuildKit would not honour: refused, naming the setting and the file.
    for ([_][2][]const u8{
        .{ "[registry.\"docker.io\"]\n  mirrors = [\"mirror.gcr.io\"]\n", "setting registry.\"docker.io\".mirrors " },
        .{ "[registry.\"r.example.com:5000\"]\nhttp = true\ninsecure = true\n", "setting registry.\"r.example.com:5000\".http " },
        .{ "[worker.oci]\n  max-parallelism = 4\n", "setting worker.oci.max-parallelism " },
        .{ "[[worker.oci.gcpolicy]]\nkeepBytes = 1\n", "setting worker.oci.gcpolicy.keepBytes " },
        .{ "debug = true\nprovenanceEnvDir = \"/elsewhere\"\n", "setting provenanceEnvDir " },
        .{ "[log]\nlevel = debug\n", "setting log.level " },
        .{ "insecure-entitlements = [ \"network.host\" ]\n", "setting insecure-entitlements " },
        .{ "not toml\n", "setting not toml " },
    }) |c| {
        const why = (try readConfig(a, try tarOf(a, &.{.{ .name = "buildkit/buildkitd.toml", .body = c[0] }}))).refused orelse {
            std.debug.print("served: {s}\n", .{c[0]});
            return error.TestUnexpectedResult;
        };
        try testing.expect(std.mem.indexOf(u8, why, c[1]) != null);
        try testing.expect(std.mem.indexOf(u8, why, "/etc/buildkit/buildkitd.toml") != null);
    }
    // Any other file (a certificate a registry setting would name): refused, naming it.
    const cert = (try readConfig(a, try tarOf(a, &.{.{ .name = "buildkit/certs/r/ca.pem", .body = "-----BEGIN" }}))).refused.?;
    try testing.expect(std.mem.indexOf(u8, cert, "/etc/buildkit/certs/r/ca.pem") != null);
    // A file that is neither: refused, naming it.
    var link: [1024]u8 = @splat(0);
    @memcpy(link[0..4], "evil");
    _ = try std.fmt.bufPrint(link[124..135], "{o:0>11}", .{0});
    link[156] = '2';
    try testing.expect(std.mem.indexOf(u8, (try readConfig(a, &link)).refused.?, "/etc/evil") != null);
}

test "api_buildx: a builder's provenance environment (buildx's GitHub Actions context) is served, merged as BuildKit merges it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // What setup-buildx-action's buildx copies in a GitHub Actions job, cut short.
    const gha = "{\"github_event_name\":\"push\",\"github_event_payload\":{\"ref\":\"refs/heads/main\"}," ++
        "\"github_repository\":\"o/r\",\"github_run_id\":\"7\",\"github_server_url\":\"https://github.com\"}";
    const got = try readConfig(a, try tarOf(a, &.{
        .{ .name = "buildkit", .body = null },
        .{ .name = "buildkit/provenance.d", .body = null },
        .{ .name = "buildkit/provenance.d/github_actions_context.json", .body = gha },
        // Later by name wins, key by key; what is not a `.json` of the directory is not read.
        .{ .name = "buildkit/provenance.d/zz.json", .body = "{\"github_run_id\":\"8\",\"extra\":[1,2]}" },
        .{ .name = "buildkit/provenance.d/notes.txt", .body = "not read" },
        .{ .name = "buildkit/provenance.d/sub/x.json", .body = "not read" },
    }));
    try testing.expect(got.refused == null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, got.provenance_env, .{});
    try testing.expectEqualStrings("push", v.object.get("github_event_name").?.string);
    try testing.expectEqualStrings("refs/heads/main", v.object.get("github_event_payload").?.object.get("ref").?.string);
    try testing.expectEqualStrings("8", v.object.get("github_run_id").?.string);
    try testing.expectEqual(@as(usize, 2), v.object.get("extra").?.array.items.len);
    try testing.expectEqual(@as(usize, 6), v.object.count());
    // What BuildKit refuses there, it is refused: not an object, or a key of its own provenance.
    const bad = (try readConfig(a, try tarOf(a, &.{.{ .name = "buildkit/provenance.d/x.json", .body = "[1]" }}))).refused.?;
    try testing.expect(std.mem.indexOf(u8, bad, "/etc/buildkit/provenance.d/x.json, which is not a JSON object") != null);
    const builtin = (try readConfig(a, try tarOf(a, &.{.{ .name = "buildkit/provenance.d/x.json", .body = "{\"platform\":\"x\"}" }}))).refused.?;
    try testing.expect(std.mem.indexOf(u8, builtin, "the key platform") != null);
}

test "api_buildx: an exec in the builder is buildx's two buildctl commands, or refused naming what it runs" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const workers = "{\"User\":\"\",\"Privileged\":false,\"Tty\":false,\"AttachStdin\":true,\"AttachStderr\":true,\"AttachStdout\":true,\"DetachKeys\":\"\",\"Env\":null,\"WorkingDir\":\"\",\"Cmd\":[\"buildctl\",\"debug\",\"workers\"],\"Detach\":false}";
    try testing.expectEqual(Command.workers, (try commandOf(workers, a)).ok);
    try testing.expectEqual(Command.dial_stdio, (try commandOf("{\"Cmd\":[\"buildctl\",\"dial-stdio\"]}", a)).ok);
    const other = try commandOf("{\"Cmd\":[\"sh\",\"-c\",\"cat /etc/shadow\"]}", a);
    try testing.expect(std.mem.indexOf(u8, other.refused, "running sh -c cat /etc/shadow in buildx's builder") != null);
    try testing.expect((try commandOf("{\"Cmd\":[\"buildctl\",\"dial-stdio\"],\"Tty\":true}", a)) == .refused);
}

test "api_buildx: builders by name or ID, their volumes kept past them until removed, their execs going with them" {
    var st: Stand = .{};
    const id: Id = @splat('a');
    const b = try st.add(id, .{ .name = "buildx_buildkit_x0", .image = "moby/buildkit:buildx-stable-1", .volume = "buildx_buildkit_x0_state" }, 1);
    try testing.expect(st.find("/buildx_buildkit_x0") == b);
    try testing.expect(st.find("aaaaaaaaaaaa") == b);
    try testing.expect(st.find("aaaa") == null);
    try testing.expectError(error.NameInUse, st.add(@splat('b'), .{ .name = "buildx_buildkit_x0", .image = "moby/buildkit:1" }, 2));
    try st.addExec(.{ .id = @splat('e'), .builder = id, .command = .workers });
    try testing.expect(st.findExec(&@as(Id, @splat('e'))) != null);
    try testing.expectEqual(.in_use, st.removeVolume("buildx_buildkit_x0_state"));
    st.remove(testing.allocator, b);
    try testing.expect(st.findExec(&@as(Id, @splat('e'))) == null);
    try testing.expectEqual(.removed, st.removeVolume("buildx_buildkit_x0_state"));
    try testing.expectEqual(.none, st.removeVolume("buildx_buildkit_x0_state"));
    // The oldest exec done makes room; with none done, none is made.
    _ = try st.add(id, .{ .name = "buildx_buildkit_x0", .image = "moby/buildkit:1" }, 3);
    for (0..max_execs) |i| {
        var eid: Id = @splat('0');
        const letters = "abcdefghijklmnopqrstuvwxyz";
        eid[0] = letters[i % 26];
        eid[1] = letters[i / 26];
        try st.addExec(.{ .id = eid, .builder = id, .command = .dial_stdio, .state = .running });
    }
    try testing.expectError(error.Full, st.addExec(.{ .id = @splat('z'), .builder = id, .command = .workers }));
    st.execs[3].state = .done;
    try st.addExec(.{ .id = @splat('z'), .builder = id, .command = .workers });
    try testing.expectEqual(@as(usize, max_execs), st.n_execs);
}

test "api_buildx: a load's tar scanned as it streams: its index found, its blobs passed over, in any pieces" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tar: std.Io.Writer.Allocating = .init(a);
    const W = struct {
        fn file(w: *std.Io.Writer, name: []const u8, typeflag: u8, body: []const u8) !void {
            var h: [512]u8 = @splat(0);
            @memcpy(h[0..name.len], name);
            _ = try std.fmt.bufPrint(h[124..136], "{o:0>11}", .{body.len});
            h[156] = typeflag;
            try w.writeAll(&h);
            try w.writeAll(body);
            try w.splatByteAll(0, std.mem.alignForward(usize, body.len, 512) - body.len);
        }
    };
    const index = "{\"manifests\":[{\"digest\":\"sha256:aa\",\"annotations\":{\"io.containerd.image.name\":\"docker.io/library/app:1\"}}]}";
    try W.file(&tar.writer, "blobs/sha256/aa", '0', &@as([700]u8, @splat('x')));
    try W.file(&tar.writer, "././@LongLink", 'L', "index.json\x00");
    try W.file(&tar.writer, "ignored-name", '0', index);
    try W.file(&tar.writer, "oci-layout", '0', "{}");
    try tar.writer.splatByteAll(0, 1024);
    for ([_]usize{ 1, 7, 512, 4096 }) |piece| {
        var buf: [64]u8 = undefined;
        var scan: TarScan = .init(a, &buf);
        var rest = tar.written();
        while (rest.len > 0) {
            const n = @min(piece, rest.len);
            try scan.interface.writeAll(rest[0..n]);
            rest = rest[n..];
        }
        try scan.interface.flush();
        try testing.expect(scan.done);
        try testing.expect(scan.bad == null);
        const named = (try indexImages(a, scan.index.items)).?;
        try testing.expectEqualStrings("sha256:aa", named[0].digest);
        try testing.expectEqualStrings("docker.io/library/app:1", named[0].name);
    }
    var buf: [64]u8 = undefined;
    var scan: TarScan = .init(a, &buf);
    try scan.interface.writeAll("not a tar" ++ @as([503]u8, @splat(1)));
    try scan.interface.flush();
    try testing.expect(scan.bad != null);
}
