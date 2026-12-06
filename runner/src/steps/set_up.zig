//! "Set up job": the base container the job's steps start from (the image, provisioning of the
//! default image, the workspace, package cache volumes and the job's env), built in one query
//! with the job's actions loaded, and the `Exec` the steps run with.

const std = @import("std");
const builtin = @import("builtin");
const job_mod = @import("../job.zig");
const sink = @import("../sink.zig");
const expr = @import("../expr.zig");
const config = @import("../config.zig");
const zig_release = @import("../zig_release.zig");
const Query = @import("../dagger/query.zig").Query;
const JobLog = @import("JobLog.zig");
const Evaluator = @import("Evaluator.zig");
const Exec = @import("Exec.zig");
const Transport = @import("../steps.zig").Transport;
const SecretRef = @import("../steps.zig").SecretRef;
const Secrets = @import("../steps.zig").Secrets;
const Options = @import("../steps.zig").Options;
const provisioned = @import("provisioned.zig");
const Outcome = @import("../steps.zig").Outcome;
const StepResult = @import("../steps.zig").StepResult;
const Result = @import("../steps.zig").Result;
const run = @import("../steps.zig").run;
const gql = @import("../steps.zig").gql;
const jsonFind = @import("../steps.zig").jsonFind;
const jsonFindString = @import("../steps.zig").jsonFindString;
const splitEnv = @import("../steps.zig").splitEnv;
const containsSecret = @import("../steps.zig").containsSecret;
const envVarNode = @import("../steps.zig").envVarNode;
const isVolatile = @import("../steps.zig").isVolatile;
const logSteps = @import("../steps.zig").logSteps;
const finish = @import("../steps.zig").finish;
const default_image = @import("../steps.zig").default_image;
const resolveImage = @import("../steps.zig").resolveImage;
const imageName = @import("../steps.zig").imageName;
const jobWorkspace = @import("../steps.zig").jobWorkspace;
const work_root = @import("../steps.zig").work_root;
const runner_user = @import("../steps.zig").runner_user;
const runner_home = @import("../steps.zig").runner_home;
const docker_home = @import("../steps.zig").docker_home;
const event_path = @import("../steps.zig").event_path;
const event_env = @import("../steps.zig").event_env;
const ran_env = @import("../steps.zig").ran_env;
const mark_env = @import("../steps.zig").mark_env;
const registryCredentials = @import("docker.zig").registryCredentials;
const registryAuth = @import("docker.zig").registryAuth;
const outputKeysKey = @import("output_keys.zig").outputKeysKey;
const FakeSession = @import("testing.zig").FakeSession;
const fake_child = @import("testing.zig").fake_child;
const base_answer = @import("testing.zig").base_answer;
const exec = @import("testing.zig").exec;
const testStep = @import("testing.zig").testStep;
const testJob = @import("testing.zig").testJob;
const usesStep = @import("testing.zig").usesStep;
const braceBalanced = @import("testing.zig").braceBalanced;

const logfmt = @import("../logfmt.zig");

const Allocator = std.mem.Allocator;

/// What the default image (`ubuntu:24.04`, pinned by digest) gets before a job: what workflows written for GitHub's
/// `ubuntu-latest` most often assume without a setup action. `sudo` (steps run as `runner_user`, as
/// on GitHub, and many call `sudo apt-get`), compilers and `make`, Python with pip and venv (and
/// `python`), `psql` for a Postgres service, archive and transfer tools, and what composite actions
/// often use (`jq`, `curl`). Installed once per engine: Dagger caches this exec, and the pre-warm
/// (`warm`) builds it before the first job.
///
/// The packages are not pinned: they come from the archive on the day the engine builds this exec,
/// so the seed is "image-pinned, packages from the archive on build date". Pinning `pkg=version`
/// breaks provisioning within weeks, as noble-updates and noble-security list only their latest
/// versions; snapshot.ubuntu.com serves amd64 only (not ubuntu-ports, which arm64 installs from).
/// The pre-warm logs a fingerprint of what got installed (`package_fingerprint_script`), so a
/// seed is identifiable.
pub const provision_packages = [_][]const u8{
    "git",            "git-lfs",     "ca-certificates", "curl",              "wget",
    "xz-utils",       "bzip2",       "zstd",            "zip",               "unzip",
    "jq",             "sudo",        "gnupg",           "openssh-client",    "rsync",
    "file",           "lsb-release", "tzdata",          "build-essential",   "pkg-config",
    "python3",        "python3-pip", "python3-venv",    "python-is-python3", "postgresql-client",
    "netcat-openbsd", "procps",
};

pub const provision_script = "apt-get update -qq && DEBIAN_FRONTEND=noninteractive " ++
    "apt-get install -y -qq --no-install-recommends " ++ packageList() ++
    " >/dev/null && rm -rf /var/lib/apt/lists/*";

/// Every installed package and version, hashed: the pre-warm's line names the provisioned seed by it.
const package_fingerprint_script =
    "dpkg-query -W -f '${Package}=${Version}\\n' | sha256sum | cut -c1-12";

const chown_runner = " && chown -R " ++ runner_user ++ ":" ++ runner_user ++ " " ++ work_root;

pub const provision_runner_script = provision_script ++
    " && (id -u " ++ runner_user ++ " >/dev/null 2>&1 || " ++
    "useradd -m -u 1001 -s /bin/bash " ++ runner_user ++ ")" ++
    " && printf '%s\\n' '" ++ runner_user ++ " ALL=(ALL) NOPASSWD:ALL' > " ++
    "/etc/sudoers.d/" ++ runner_user ++ " && chmod 0440 /etc/sudoers.d/" ++ runner_user ++
    " && mkdir -p " ++ work_root ++ " " ++ docker_home ++ runnerCacheDirs() ++
    " && chown -R " ++ runner_user ++ ":" ++ runner_user ++ " /github " ++ runner_home;

/// The package caches' directories under the user's home, made in advance: Dagger creates a cache
/// mount's missing parents as root (`/home/runner/go` for `/home/runner/go/pkg/mod`), and then the
/// user could not create anything next to the mount (setup-go's `~/go/bin`).
fn runnerCacheDirs() []const u8 {
    comptime {
        var out: []const u8 = "";
        for (package_cache_dirs) |d| {
            if (std.mem.startsWith(u8, d.path, "/root/"))
                out = out ++ " " ++ runner_home ++ d.path["/root".len..];
        }
        return out ++ " " ++ runner_home ++ "/.cache/yarn";
    }
}

/// Where package cache `i` is mounted for steps that run as `runner_user`: its directory under the
/// user's home instead of root's.
pub fn runnerCachePath(arena: Allocator, i: usize) ![]const u8 {
    const p = package_cache_dirs[i].path;
    if (std.mem.startsWith(u8, p, "/root/"))
        return std.mem.concat(arena, u8, &.{ runner_home, p["/root".len..] });
    // Yarn's cache is under /usr/local/share for root, in the home directory for anyone else.
    if (std.mem.eql(u8, package_cache_dirs[i].name, "yarn")) return runner_home ++ "/.cache/yarn";
    return p;
}

/// Where Zig's local cache (`.zig-cache`) is mounted with `zig_local_cache`, instead of the workspace,
/// which goes with the job. The volume is per repository (and apart for forks' pull requests), and
/// Zig locks its cache entries, so jobs running at once share it safely.
pub fn zigLocalCacheDir(as_runner: bool) []const u8 {
    return if (as_runner) runner_home ++ "/.cache/zig-local" else "/root/.cache/zig-local";
}

/// ZIG_LOCAL_CACHE_DIR with `zig_local_cache`: the volume's root, or with a limit
/// (`zig_local_cache_max_mb`) the `current` link into its live generation (`rollZigLocal`). One
/// value for every job either way, so it never changes a step's cache key.
pub fn zigLocalCacheEnv(as_runner: bool, max_mb: u32) []const u8 {
    if (max_mb == 0) return zigLocalCacheDir(as_runner);
    return if (as_runner)
        runner_home ++ "/.cache/zig-local/current"
    else
        "/root/.cache/zig-local/current";
}

/// CARGO_TARGET_DIR with `cargo_target_cache`: a directory of Zig's local cache's volume, so cargo's
/// compiled output is kept in exactly the jobs that keep Zig's, is counted in its size and rolls
/// with its generations (Zig ignores a directory it does not know).
pub fn cargoTargetDir(arena: Allocator, as_runner: bool, max_mb: u32) ![]const u8 {
    return std.mem.concat(arena, u8, &.{ zigLocalCacheEnv(as_runner, max_mb), "/cargo-target" });
}

/// Keeps Zig's local cache under a limit without ever removing part of one (an `h/` manifest
/// whose `o/` outputs are gone breaks a Zig cache for good): the cache lives in `gen-<N>` and
/// `current` links to it. Past the limit the next job starts `gen-<N+1>` and moves the link
/// (`mv -T`, a rename: atomic). A Zig process resolves the link once, when it opens the cache, so
/// one that is running keeps its generation; a `mkdir` of the new one decides between two jobs
/// rolling at once. A generation goes once its successor has been current for 6 hours, GitHub's
/// default job timeout: nothing started since then can still be using it. The volume's root from
/// before generations is removed (the runner's restart into this version ended the jobs that used
/// it); a `current` that Zig made as a directory after a failed roll becomes the newest generation
/// in place, and a running job keeps its open directory through the rename.
/// Arguments: $1 the volume, $2 the limit in KB, $3 the owner (or empty), $4 a nonce for the
/// temporary link (concurrent jobs' containers have the same PIDs).
pub const zig_local_roll_script =
    \\owner=$3 nonce=$4
    \\cd "$1" || exit 0
    \\own() { [ -z "$owner" ] || chown -h "$owner" "$@"; }
    \\gens() { ls -d gen-* 2>/dev/null | sed -n 's/^gen-\([0-9][0-9]*\)$/\1/p' | sort -n; }
    \\point() {
    \\  touch "gen-$1/.zig-runner-since" && ln -s "gen-$1" ".current-$nonce" &&
    \\    own "gen-$1" "gen-$1/.zig-runner-since" ".current-$nonce" &&
    \\    mv -T ".current-$nonce" current
    \\}
    \\if [ -L current ]; then
    \\  n=$(readlink current); n=${n#gen-}
    \\else
    \\  m=$(gens | tail -n 1); n=$((${m:--1} + 1))
    \\  if [ -d current ]; then mv -T current "gen-$n"; else mkdir "gen-$n"; fi
    \\  point "$n" || exit 0
    \\  rm -rf c h o tmp z
    \\fi
    \\case $n in '' | *[!0-9]*) exit 0 ;; esac
    \\if [ "$(du -sk "gen-$n" | cut -f1)" -gt "$2" ] && mkdir "gen-$((n + 1))"; then
    \\  point "$((n + 1))" && n=$((n + 1))
    \\fi
    \\p=
    \\for k in $(gens); do
    \\  [ "$k" -le "$n" ] || break
    \\  [ -n "$p" ] && [ -n "$(find "gen-$k/.zig-runner-since" -mmin +360)" ] && rm -rf "gen-$p"
    \\  p=$k
    \\done
    \\readlink current
;

/// Runs `zig_local_roll_script` on the job's Zig local-cache volume, in a container of its own
/// before the job's base container: the base container's nodes, and so every step's key, stay
/// what they were. A per-job variable keeps the engine from caching the exec. Nothing of it can
/// fail the job: a cache that did not roll is only bigger. The volume is mounted exactly as the
/// steps mount it (`writeZigLocalMount`): the engine gives a cache volume mounted with another
/// owner a store of its own. The step user's owner needs the provisioned image, which has the user
/// (and which the engine has cached for the base container anyway).
fn rollZigLocal(
    arena: Allocator,
    transport: Transport,
    volume: []const u8,
    max_mb: u32,
    as_runner: bool,
    pulled: ?[]const u8,
    nonce: []const u8,
) !?[]const u8 {
    var q: Query = .init(arena);
    try q.open("container");
    try q.call("from", .{ .address = pulled orelse default_image });
    if (as_runner and pulled == null) try writeProvision(&q, true);
    try writeZigLocalMount(&q, volume, as_runner);
    try q.call("withEnvVariable", .{ .name = "ZIG_RUNNER_ROLL", .value = nonce });
    const limit_kb = try std.fmt.allocPrint(arena, "{d}", .{@as(u64, max_mb) * 1024});
    try q.call("withExec", .{ .args = &[_][]const u8{
        "sh",
        "-c",
        zig_local_roll_script,
        "zig-local-roll",
        zigLocalCacheDir(as_runner),
        limit_kb,
        if (as_runner) "1001:1001" else "",
        nonce,
    } });
    try q.leaf("stdout");
    var err_msg: []const u8 = "";
    const answer = gql(arena, transport, try q.finish(), &err_msg) catch {
        std.log.warn("Zig local cache not rolled: {s}", .{err_msg});
        return null;
    };
    return generationOf(jsonFindString(answer, "stdout") orelse return null);
}

/// The generation the roll script printed (`gen-<N>`, `current`'s target), or null.
pub fn generationOf(printed: []const u8) ?[]const u8 {
    const name = std.mem.trim(u8, printed, " \t\r\n");
    if (!std.mem.startsWith(u8, name, "gen-") or name.len == 4) return null;
    for (name[4..]) |c| if (!std.ascii.isDigit(c)) return null;
    return name;
}

/// CARGO_TARGET_DIR in the generation `gen` of Zig's local cache that the job resolved at its
/// start (`generationOf`), or through `current` when it did not resolve one. Cargo resolves its
/// target directory on every file operation, where Zig opens its cache once, so a path through
/// `current` would follow a roll that another job starts while this one's cargo runs.
pub fn cargoTargetIn(arena: Allocator, as_runner: bool, max_mb: u32, gen: ?[]const u8) ![]const u8 {
    const g = gen orelse return cargoTargetDir(arena, as_runner, max_mb);
    return std.mem.concat(arena, u8, &.{ zigLocalCacheDir(as_runner), "/", g, "/cargo-target" });
}

/// Fills the `builtin.zig` volume (`zigBuiltinDir`) with what the seed has in its own `b/`, which
/// the volume's mount hides: the seed's manifests name those files, and without them every job
/// would build Zig's build runner again. Files that are there stay. Arguments: $1 the volume, $2 the
/// seed's `b/`, $3 the owner (or empty).
pub const zig_builtin_seed_script =
    \\cp -an "$2/." "$1/" 2>/dev/null
    \\[ -z "$3" ] || chown -hR "$3" "$1"
    \\exit 0
;

/// Runs `zig_builtin_seed_script`, as `rollZigLocal` runs its script: in a container of its own,
/// the volume mounted as the steps mount it, a per-job variable keeping the engine from caching
/// the exec. Nothing of it can fail the job: a volume that was not filled costs one build of Zig's
/// build runner, after which it has what the seed had.
fn seedBuiltin(
    arena: Allocator,
    transport: Transport,
    volume: []const u8,
    seed: []const u8,
    as_runner: bool,
    pulled: ?[]const u8,
    nonce: []const u8,
) !void {
    const dir = try zigBuiltinDir(arena, as_runner);
    var q: Query = .init(arena);
    try q.open("container");
    try q.call("from", .{ .address = pulled orelse default_image });
    if (as_runner and pulled == null) try writeProvision(&q, true);
    try q.call("withMountedDirectory", .{ .path = zig_seed_dir, .source = seed });
    try q.call("withMountedCache", .{
        .path = dir,
        .cache = volume,
        .owner = if (as_runner) runner_user else null,
    });
    try q.call("withEnvVariable", .{ .name = "ZIG_RUNNER_ROLL", .value = nonce });
    try q.call("withExec", .{ .args = &[_][]const u8{
        "sh",
        "-c",
        zig_builtin_seed_script,
        "zig-builtin-seed",
        dir,
        zig_seed_dir ++ "/b",
        if (as_runner) "1001:1001" else "",
    } });
    try q.leaf("sync");
    var err_msg: []const u8 = "";
    _ = gql(arena, transport, try q.finish(), &err_msg) catch
        std.log.warn("Zig builtin volume not filled: {s}", .{err_msg});
}

/// The Zig local-cache volume's mount, one writer for the base container and the roll, so both
/// reach the same store.
fn writeZigLocalMount(q: *Query, volume: []const u8, as_runner: bool) !void {
    try q.call("withMountedCache", .{
        .path = zigLocalCacheDir(as_runner),
        .cache = volume,
        .owner = if (as_runner) runner_user else null,
    });
}

/// Where Zig's global cache keeps the `builtin.zig` it generates for each compilation (`b/`).
/// Zig names these files in the *local* cache's manifests, so with the local cache in a volume and
/// this directory in the job's own container, every job found them gone and recompiled everything
/// the local cache held. It has a volume of its own, in the jobs that keep the local cache
/// (`zigLocalShared`): what Zig reads from it is as trusted as the local cache's `o/`.
pub fn zigBuiltinDir(arena: Allocator, as_runner: bool) ![]const u8 {
    for (package_cache_dirs, 0..) |d, i| if (std.mem.eql(u8, d.name, zig_packages)) {
        const path = if (as_runner) try runnerCachePath(arena, i) else d.path;
        return std.mem.concat(arena, u8, &.{ path, "/b" });
    };
    unreachable;
}

/// Where uv's project environment goes with `uv_env_in_cache`: inside its own cache volume, the
/// only place a hardlink from that cache can reach (every mount is its own device, even two of one
/// volume). Keyed by the ref, so jobs on different branches do not reconcile one environment to
/// their own lockfiles in turn, and concurrent jobs on one branch want the same state anyway. Never
/// with step caching (see `uvEnvFor`).
pub fn uvEnvPath(arena: Allocator, cache_path: []const u8, ref: []const u8) ![]const u8 {
    var key: std.ArrayList(u8) = .empty;
    for (if (ref.len > 0) ref else "default") |c| {
        try key.append(
            arena,
            if (std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_') c else '-',
        );
    }
    const trimmed = std.mem.trim(u8, key.items, "-");
    return std.fmt.allocPrint(
        arena,
        "{s}/zig-runner-envs/{s}",
        .{ cache_path, if (trimmed.len > 0) trimmed else "default" },
    );
}

fn packageList() []const u8 {
    comptime {
        var out: []const u8 = "";
        for (provision_packages, 0..) |p, n| out = out ++ (if (n == 0) "" else " ") ++ p;
        return out;
    }
}

fn writeEnvNodes(q: *Query, plain: []const job_mod.EnvVar, secret: []const SecretRef) !void {
    for (plain) |e| try q.call("withEnvVariable", .{ .name = e.name, .value = e.value });
    for (secret) |sr| try q.call("withSecretVariable", .{ .name = sr.name, .secret = sr.id });
}

/// Runs the job's steps once a session is up (through `dagger run` or directly).
/// What the base container is built from, decided before any query is sent.
const BasePlan = struct {
    job_image: []const u8,
    provision: bool,
    /// The pre-provisioned image the base starts from instead of `job_image` and the provisioning
    /// exec (`pulledBase`); null provisions with apt.
    pulled: ?[]const u8 = null,
    /// What "Set up job" says of it: pulled, or why provisioning ran.
    pulled_note: ?[]const u8 = null,
    as_runner: bool,
    step_cache: bool,
    uv_env: ?[]const u8,
    cache_ids: []const []const u8,
    /// Which of `cache_ids` are mounted (`cachesUsed`): all of them unless the job decides less.
    cache_used: [package_cache_dirs.len]bool = @splat(true),
    /// The volume for Zig's local cache, with `zig_local_cache`.
    zig_local: ?[]const u8 = null,
    /// ZIG_LOCAL_CACHE_DIR when `zig_local` is set (`zigLocalCacheEnv`).
    zig_local_env: ?[]const u8 = null,
    /// CARGO_TARGET_DIR with `cargo_target_cache` (`cargoTargetDir`), in the same volume.
    cargo_target_env: ?[]const u8 = null,
    /// The volume for the `builtin.zig` files the local cache's manifests name (`zigBuiltinDir`).
    zig_builtin: ?[]const u8 = null,
    /// The Zig cache seed's directory, for a Zig job on a runner with one (`zigSeedFor`).
    zig_seed: ?[]const u8 = null,
    /// What "Set up job" says of the seed: applied, or why not.
    zig_seed_note: ?[]const u8 = null,
    /// What "Set up job" says when `zig_local_cache` is on but the job's scope does not keep it.
    zig_local_note: ?[]const u8 = null,
    /// The output-key store (`Exec.outputs_volume`), when the job setup's query asked for it.
    outputs_volume: ?[]const u8 = null,
    /// The volume of the tool cache's lists, when the tool cache's trees are checked
    /// (`verifyToolTrees`).
    tool_trees: ?[]const u8 = null,
    /// Where a `repo` job's checked trees report the Zig versions its tool cache holds, to be
    /// verified and seeded in later jobs (`zig_release.Registry`).
    zig_discover: ?*zig_release.Registry = null,
    ran_marker: []const u8,
    /// The job's `mark_env` value (`JobLog.mark`).
    mark: []const u8,
    /// A `container:` job's own `env:` (`containerEnv`); empty for any other job.
    container_env: []const job_mod.EnvVar = &.{},
};

/// The container every step starts from, as one query: the job image behind its registry auth and
/// its own env, the provisioning exec, the workspace and user, the cache mounts, the event payload
/// and the job's environment. Each writer adds its calls to the query; `finish` closes them. On
/// failure the message is in `err_msg` and the caller fails the job with it.
pub fn baseContainerId(
    arena: Allocator,
    transport: Transport,
    ev: *Evaluator,
    job: job_mod.Job,
    plan: BasePlan,
    secrets: *Secrets,
    err_msg: *[]const u8,
) !Base {
    var q: Query = .init(arena);
    try q.open("container");
    try writeImage(&q, arena, transport, ev, job, plan, secrets, err_msg);
    try writeProvisionAndWorkspace(&q, arena, ev, plan);
    try writeCacheMounts(&q, arena, plan);
    try writeRunEnv(&q, ev, plan);
    try writeJobEnv(&q, arena, transport, ev, job, secrets, err_msg);
    try q.leaf("id");
    const data = gql(arena, transport, try q.finish(), err_msg) catch
        return error.BaseContainerFailed;
    const id = jsonFindString(data, "id") orelse {
        err_msg.* = "Dagger returned no container";
        return error.BaseContainerFailed;
    };
    const runtime_path = jsonFindString(data, "zig_runtime_path");
    const lists = plan.tool_trees orelse return .{ .id = id, .runtime_path = runtime_path };
    const checked = try verifyToolTrees(arena, transport, id, lists, plan.ran_marker, err_msg);
    if (plan.zig_discover) |r| r.discover(tool_cache_dir, checked.env);
    return .{
        .id = checked.id,
        .runtime_path = runtime_path,
        .tool_trees_note = checked.note,
        .tool_trees = checked.env,
    };
}

/// The base container, a `container:` job's own PATH (`Exec.container_path`), and what "Set up
/// job" says of the tool cache's trees (`verifyToolTrees`).
pub const Base = struct {
    id: []const u8,
    runtime_path: ?[]const u8,
    tool_trees_note: ?[]const u8 = null,
    /// `tool_trees_env`'s value, when the trees were checked (`Exec.tool_trees`).
    tool_trees: ?[]const u8 = null,
};

// The tool cache's trees, checked in "Set up job". A script that pins a tree's digest, as
// install-zig.sh pins Zig's, would otherwise read the whole tree in every job (19,500 files and
// 309 MB for Zig: 0.7-1 s on the laptop, 10-19 s on razorbill under load), because the tool cache
// is shared by every job of its scope and any of them could have changed it. tool_trees.sh reads
// only the files whose stat changed since a list it keeps; that list is only worth trusting if
// no job can write it, so it lives in a volume of its own that only this exec mounts, on a branch
// of the base container that no step starts from. A job that could write the list could record a
// replaced file's new stat line with its old hash.
//
// Never in a job with Dagger nesting: its steps can open any cache volume by its key, and run
// privileged containers that can set the clock, which the stat lines rely on (#228).

/// The lists' volume, mounted only on the check's own branch.
const tool_trees_dir = "/zig-runner-tool-trees";
/// What steps are given: one `DIGEST TREE` line per tree checked, TREE an absolute path.
pub const tool_trees_env = "ZIG_RUNNER_TOOL_TREES";
const tool_cache_index = for (package_cache_dirs, 0..) |d, i| {
    if (std.mem.eql(u8, d.name, "toolcache")) break i;
} else unreachable;
/// Where the tool cache volume (`toolcache` in `package_cache_dirs`) is mounted in the job's
/// container.
pub const tool_cache_dir = package_cache_dirs[tool_cache_index].path;
/// The check runs with the image's bash and none of the job's environment (a workflow's
/// `BASH_ENV` or `PATH` must not run in it).
const tool_trees_argv = [_][]const u8{
    "/usr/bin/env",  "-i",           "PATH=/usr/sbin:/usr/bin:/sbin:/bin",
    "bash",          "-c",           @embedFile("tool_trees.sh"),
    "tool_trees.sh", tool_cache_dir, tool_trees_dir,
};

/// Runs tool_trees.sh on a branch of the base container with the lists' volume mounted, as root,
/// and returns the base container with `tool_trees_env` set from what it printed. `nonce` (the
/// job's run marker) makes the exec run in every job: the engine would reuse it by its recipe,
/// in which a volume's content has no part. The variable is set even when the check failed or
/// found nothing, empty then, so a workflow's own value never stands in for the runner's.
///
/// The variable is part of every step's key, which is what keeps replay sound: its value is the
/// trees' paths and digests, a function of the tool cache's content, so it is the same in every
/// job until a tree is added, removed or changed, and then every step's key changes once.
fn verifyToolTrees(
    arena: Allocator,
    transport: Transport,
    base: []const u8,
    lists: []const u8,
    nonce: []const u8,
    err_msg: *[]const u8,
) !struct { id: []const u8, note: []const u8, env: []const u8 } {
    var check: Query = .init(arena);
    try check.call("loadContainerFromID", .{ .id = base });
    try check.call("withMountedCache", .{ .path = tool_trees_dir, .cache = lists });
    try check.call("withUser", .{ .name = "root" });
    try check.call("withEnvVariable", .{ .name = "ZIG_RUNNER_TOOL_TREES_RUN", .value = nonce });
    try check.call("withExec", .{ .args = &tool_trees_argv });
    try check.leaf("stdout");
    var msg: []const u8 = "";
    const out: ?[]const u8 = if (gql(arena, transport, try check.finish(), &msg)) |data|
        jsonFindString(data, "stdout")
    else |_|
        null;
    const verdict = try toolTreesVerdict(arena, out orelse "");
    var set: Query = .init(arena);
    try set.call("loadContainerFromID", .{ .id = base });
    try set.call("withEnvVariable", .{ .name = tool_trees_env, .value = verdict.env });
    try set.leaf("id");
    const data = gql(arena, transport, try set.finish(), err_msg) catch
        return error.BaseContainerFailed;
    const id = jsonFindString(data, "id") orelse {
        err_msg.* = "Dagger returned no container";
        return error.BaseContainerFailed;
    };
    const note = if (out == null) try std.fmt.allocPrint(
        arena,
        "Tool cache: not checked ({s}); steps check what they use themselves",
        .{msg},
    ) else verdict.note;
    return .{ .id = id, .note = note, .env = verdict.env };
}

/// `tool_trees_env`'s value and "Set up job"'s line, from tool_trees.sh's `DIGEST TREE FILES
/// REHASHED` lines. A line that does not have that form, or names a tree outside the tool cache
/// or through a dot-named directory, is left out: a step then checks that tree itself.
fn toolTreesVerdict(
    arena: Allocator,
    out: []const u8,
) !struct { env: []const u8, note: []const u8 } {
    var env: std.ArrayList(u8) = .empty;
    var note: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const digest = fields.next() orelse continue;
        const tree = fields.next() orelse continue;
        const files = fields.next() orelse continue;
        const rehashed = fields.next() orelse continue;
        if (fields.next() != null) continue;
        if (digest.len != 64 or std.mem.indexOfNone(u8, digest, "0123456789abcdef") != null)
            continue;
        if (!std.mem.startsWith(u8, tree, tool_cache_dir ++ "/") or
            std.mem.indexOf(u8, tree, "/.") != null or
            std.mem.indexOfNone(u8, tree, path_chars) != null) continue;
        if (std.mem.indexOfNone(u8, files, "0123456789") != null or
            std.mem.indexOfNone(u8, rehashed, "0123456789") != null) continue;
        // One string of an environment may not pass 128 KiB (`execve`): past this a tree is left
        // out, as one the script did not print is, rather than every later job failing to start.
        if (env.items.len + digest.len + tree.len + 2 > max_tool_trees_env) continue;
        try env.print(arena, "{s}{s} {s}", .{ if (env.items.len > 0) "\n" else "", digest, tree });
        try note.print(arena, "{s}{s} ({s} files, {s} read)", .{
            if (note.items.len > 0) ", " else "",
            tree[tool_cache_dir.len + 1 ..],
            files,
            rehashed,
        });
    }
    return .{
        .env = env.items,
        .note = if (note.items.len == 0)
            "Tool cache: no trees to check"
        else
            try std.fmt.allocPrint(arena, "Tool cache: checked {s}", .{note.items}),
    };
}

const max_tool_trees_env = 64 << 10;

/// What tool_trees.sh lets into a tree's path: no spaces, quotes or newlines.
const path_chars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._+-/";

/// `from` the job image, behind a private registry's credentials when there are any, with a
/// container job's cache variables and its own `env:` set on it.
fn writeImage(
    q: *Query,
    arena: Allocator,
    transport: Transport,
    ev: *Evaluator,
    job: job_mod.Job,
    plan: BasePlan,
    secrets: *Secrets,
    err_msg: *[]const u8,
) !void {
    if (job.container) |jc| {
        // A private image: its registry's credentials.
        if (try registryAuth(
            arena,
            ev,
            transport,
            secrets,
            jc,
            plan.job_image,
            err_msg,
        )) |auth| {
            try q.call("withRegistryAuth", auth);
        } else if (err_msg.len > 0) return error.BaseContainerFailed;
    }
    try writeFrom(q, plan.pulled orelse plan.job_image, plan.zig_local_env);
    if (job.container != null) for (plan.cache_ids, 0..) |_, i| {
        // Before the container's env, so its own value wins.
        if (package_cache_dirs[i].env.len == 0 or !plan.cache_used[i]) continue;
        try q.call(
            "withEnvVariable",
            .{ .name = package_cache_dirs[i].env, .value = package_cache_dirs[i].path },
        );
    };
    // The container's env, as `docker create -e` sets it: every step sees it. What carries a
    // secret goes in as a Dagger secret, as the job's env does (#101).
    var plain: std.ArrayList(job_mod.EnvVar) = .empty;
    var secret: std.ArrayList(SecretRef) = .empty;
    splitEnv(
        arena,
        transport,
        job,
        null,
        secrets,
        plan.container_env,
        &plain,
        &secret,
        err_msg,
    ) catch
        return error.BaseContainerFailed;
    try writeEnvNodes(q, plain.items, secret.items);
    // The container's own PATH, which GitHub's runner reads from the container and puts after the
    // $GITHUB_PATH directories (`ContainerInfo.ContainerRuntimePath`, see `Exec.container_path`).
    if (job.container != null)
        try q.leafArgs("zig_runtime_path", "envVariable", .{ .name = "PATH" });
}

/// `from` the image, and Zig's local cache directory when it has a volume: the first nodes of
/// every job's base container, which depend on nothing of the job.
fn writeFrom(q: *Query, image: []const u8, zig_local_env: ?[]const u8) !void {
    try q.call("from", .{ .address = image });
    // Before the container's env too, so its value (or the workflow's) wins.
    if (zig_local_env) |dir| try q.call(
        "withEnvVariable",
        .{ .name = "ZIG_LOCAL_CACHE_DIR", .value = dir },
    );
}

/// A `container:` job's own `env:`, evaluated, without the names the job's env sets: those win
/// on GitHub (`docker exec -e` over `docker create -e`), and a secret variable and a plain one of
/// one name would leave it to the engine which of them a step sees. Null when it cannot be
/// evaluated (the reason in `ev.diag`).
fn containerEnv(arena: Allocator, ev: *Evaluator, job: job_mod.Job) !?[]const job_mod.EnvVar {
    const jc = job.container orelse return &.{};
    const env = ev.renderEnv(jc.env, try ev.scope(&.{})) catch return null;
    var out: std.ArrayList(job_mod.EnvVar) = .empty;
    for (env) |e| {
        for (ev.job_env.items) |j| {
            if (std.mem.eql(u8, j.name, e.name)) break;
        } else try out.append(arena, e);
    }
    return out.items;
}

/// The pre-provisioned image for the default image's job (`provisioned.zig`), when this build pins
/// one that is current and the operator has not turned it off: `sync`ed, so a registry that cannot
/// be reached, or an image that cannot be pulled, is found here and not in the middle of the job's
/// base container. Null provisions with apt (`writeProvision`); `note` says why when a pull failed,
/// and which image when it did not.
fn pulledBase(
    arena: Allocator,
    transport: Transport,
    opts: Options,
    as_runner: bool,
    note: *?[]const u8,
) !?[]const u8 {
    const ref = try provisioned.reference(arena, opts.provisioned_image, opts.provisioned_pins, .of(as_runner)) orelse
        return null;
    var q: Query = .init(arena);
    try q.open("container");
    try q.call("from", .{ .address = ref });
    try q.leaf("sync");
    var why: []const u8 = "";
    _ = gql(arena, transport, try q.finish(), &why) catch |e| {
        note.* = try provisioned.fallbackNote(arena, ref, if (why.len > 0) why else @errorName(e));
        return null;
    };
    note.* = try provisioned.usedNote(arena, ref);
    return ref;
}

/// Provisioning in the default image, the workspace and RUNNER_TEMP, the step user, and the
/// workdir.
fn writeProvisionAndWorkspace(q: *Query, arena: Allocator, ev: *Evaluator, plan: BasePlan) !void {
    if (plan.provision and plan.pulled == null) try writeProvision(q, plan.as_runner);
    // The job's workspace and RUNNER_TEMP, the step user's in the default image (cached per
    // repository). A job container's user may be unable to make them; its steps then report
    // that themselves.
    // With `uv_env_in_cache`, `.venv` in the workspace is a symlink to the environment in the
    // cache, so `uv run`, `.venv/bin/...` and `activate` all keep working. The link is made
    // here, before the checkout, which merges the repository over it and leaves it.
    const link = if (plan.uv_env) |e| try std.fmt.allocPrint(
        arena,
        " && ln -sfn {s} {s}/.venv",
        .{ e, ev.workspace },
    ) else "";
    const chown = if (plan.as_runner) chown_runner else "";
    const mk = if (plan.provision)
        try std.fmt.allocPrint(
            arena,
            "mkdir -p {s} {s}{s}{s}",
            .{ ev.workspace, ev.temp, link, chown },
        )
    else
        try std.fmt.allocPrint(
            arena,
            "mkdir -p {s} {s}{s} 2>/dev/null || true",
            .{ ev.workspace, ev.temp, link },
        );
    try q.call("withExec", .{ .args = &[_][]const u8{ "sh", "-c", mk } });
    if (plan.as_runner) {
        try q.call("withUser", .{ .name = runner_user });
        try q.call("withEnvVariable", .{ .name = "HOME", .value = runner_home });
    }
    try q.call("withWorkdir", .{ .path = ev.workspace });
}

/// The provisioning exec (`provision_script`, or `provision_runner_script` with the step user):
/// the one expensive node of the base container, and a job-independent one, cached per engine.
fn writeProvision(q: *Query, as_runner: bool) !void {
    const script = if (as_runner) provision_runner_script else provision_script;
    try q.call("withExec", .{ .args = &[_][]const u8{ "sh", "-c", script } });
}

/// One cache volume mount per package manager the job uses (`cachesUsed`), owned by the step user
/// when steps run as it. Zig's global cache is the job's own, never a volume: Zig trusts the
/// outputs it finds in `o/` without checking them, so a shared one would let one job plant a binary
/// every later job runs. It starts as the seed, mounted as a directory whose writes go with the
/// job's container, or empty in the container without one; only its package tarballs (`p/`, which
/// Zig hashes again when it unpacks them) are in a volume.
fn writeCacheMounts(q: *Query, arena: Allocator, plan: BasePlan) !void {
    for (plan.cache_ids, 0..) |id, i| {
        if (!plan.cache_used[i]) continue;
        const path = if (plan.as_runner) try runnerCachePath(
            arena,
            i,
        ) else package_cache_dirs[i].path;
        const owner: ?[]const u8 = if (plan.as_runner) runner_user else null;
        const zig = std.mem.eql(u8, package_cache_dirs[i].name, zig_packages);
        if (zig) if (plan.zig_seed) |seed|
            try q.call("withMountedDirectory", .{ .path = path, .source = seed, .owner = owner });
        try q.call("withMountedCache", .{
            .path = if (zig) try std.mem.concat(arena, u8, &.{ path, "/p" }) else path,
            .cache = id,
            .owner = owner,
        });
    }
    if (plan.zig_builtin) |id| try q.call("withMountedCache", .{
        .path = try zigBuiltinDir(arena, plan.as_runner),
        .cache = id,
        .owner = if (plan.as_runner) runner_user else null,
    });
    if (plan.zig_local) |id| try writeZigLocalMount(q, id, plan.as_runner);
}

/// The values that identify this run: the event payload, the ran marker, uv's environment, and the
/// default variables — volatile under step caching, so they do not reach exec cache keys.
fn writeRunEnv(q: *Query, ev: *Evaluator, plan: BasePlan) !void {
    // The event payload, as on GitHub (actions read it through GITHUB_EVENT_PATH). It differs on
    // every run, so with step caching it travels in a volatile variable that each step writes to
    // the file; a payload too large for one variable is written into the container instead.
    const event = try ev.eventJson();
    if (plan.step_cache and event.len <= max_event_env) {
        try q.call("withVolatileVariable", .{ .name = event_env, .value = event });
    } else {
        try q.call("withNewFile", .{ .path = event_path, .contents = event });
    }
    if (plan.step_cache)
        try q.call("withVolatileVariable", .{ .name = ran_env, .value = plan.ran_marker });
    // Every step's markers carry it, with step caching or without (`mark_env`).
    try q.call(envVarNode(plan.step_cache), .{ .name = mark_env, .value = plan.mark });
    // After the roll and not in the base container's first nodes (`writeFrom`), which are the
    // pre-warm's: the generation the job resolved, so a roll another job starts later does not
    // move this job's target directory under a running cargo.
    // A `container:`'s own `env:` wins over the runner's, as over Zig's (`writeFrom`) and natively.
    if (plan.cargo_target_env) |dir| {
        const own = for (plan.container_env) |e| {
            if (std.mem.eql(u8, e.name, "CARGO_TARGET_DIR")) break true;
        } else false;
        if (!own) try q.call("withEnvVariable", .{ .name = "CARGO_TARGET_DIR", .value = dir });
    }
    if (plan.uv_env) |e| {
        try q.call("withEnvVariable", .{ .name = "UV_PROJECT_ENVIRONMENT", .value = e });
        // The environment outlives the job, and `uv venv` refuses to replace one that exists
        // ("A virtual environment already exists at ..."), where on a hosted runner the
        // workspace is new every job and it always succeeds. This keeps `uv venv` meaning
        // "make me a fresh environment"; `uv sync` still reconciles the one that is there.
        try q.call("withEnvVariable", .{ .name = "UV_VENV_CLEAR", .value = "1" });
    }
    for (try ev.defaultEnv()) |e| {
        // Run-specific values do not take part in exec cache keys, so unchanged steps are reused.
        const node = envVarNode(plan.step_cache and isVolatile(e.name));
        try q.call(node, .{ .name = e.name, .value = e.value });
    }
}

/// Workflow- and job-level env is part of every step's environment, but for the defaults GitHub
/// sets again over it (`Evaluator.withoutReapplied`); what carries a secret goes in as a Dagger
/// secret.
fn writeJobEnv(
    q: *Query,
    arena: Allocator,
    transport: Transport,
    ev: *Evaluator,
    job: job_mod.Job,
    secrets: *Secrets,
    err_msg: *[]const u8,
) !void {
    var plain: std.ArrayList(job_mod.EnvVar) = .empty;
    var secret: std.ArrayList(SecretRef) = .empty;
    splitEnv(
        arena,
        transport,
        job,
        null,
        secrets,
        try ev.withoutReapplied(ev.job_env.items),
        &plain,
        &secret,
        err_msg,
    ) catch
        return error.BaseContainerFailed;
    try writeEnvNodes(q, plain.items, secret.items);
}

/// The job's name as GitHub shows it: its display name, else its key in the workflow, else "job".
fn jobLabel(job: job_mod.Job) []const u8 {
    if (job.display_name.len > 0) return job.display_name;
    return if (job.github.job.len > 0) job.github.job else "job";
}

/// What the job runs in, decided before any step: the image, whether it is provisioned and steps
/// run as the runner user, uv's environment, the package cache volumes, and this job's run marker.
/// On failure the message is in `err_msg` and the caller fails the job with it.
pub fn basePlan(
    arena: Allocator,
    io: std.Io,
    transport: Transport,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    step_cache: bool,
    mark: []const u8,
    secrets: *Secrets,
    err_msg: *[]const u8,
) !BasePlan {
    // `container:` replaces the image every step runs in.
    // The default image's bare name (`container: ubuntu:24.04`) is the pinned default.
    const job_image: []const u8 = resolveImage(if (job.container) |jc| (ev.render(
        jc.image,
        try ev.scope(&.{}),
    ) catch "") else opts.image);
    if (job_image.len == 0) {
        err_msg.* = try std.fmt.allocPrint(arena, "container: has no image: {s}", .{ev.diag});
        return error.BaseContainerFailed;
    }
    const container_env = try containerEnv(arena, ev, job) orelse {
        err_msg.* = try std.fmt.allocPrint(
            arena,
            "could not evaluate the container's env: {s}",
            .{ev.diag},
        );
        return error.BaseContainerFailed;
    };
    const provision = opts.provision and std.mem.eql(u8, job_image, default_image);
    const as_runner = provision and opts.step_user == .runner;
    const ran_marker = opts.test_ran_marker orelse ran: {
        var raw: [12]u8 = undefined;
        io.random(&raw);
        break :ran try arena.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
    };
    var pulled_note: ?[]const u8 = null;
    const pulled = if (provision) try pulledBase(arena, transport, opts, as_runner, &pulled_note) else null;
    var zig_seed_note: ?[]const u8 = null;
    const zig_seed = try zigSeedFor(arena, transport, job, opts, pulled, &zig_seed_note);
    const volumes = try cacheVolumeIds(
        arena,
        transport,
        ev,
        job,
        opts,
        job_image,
        container_env,
        as_runner,
        step_cache,
        secrets,
        err_msg,
    );
    var generation: ?[]const u8 = null;
    if (volumes.zig_local) |id| if (opts.zig_local_cache_max_mb > 0) {
        generation = try rollZigLocal(arena, transport, id, opts.zig_local_cache_max_mb, as_runner, pulled, ran_marker);
        if (generation == null and opts.cargo_target_cache) logfmt.warn(
            "cargo_target_unpinned",
            "backend=dagger why={f}",
            .{logfmt.q("the roll printed no generation")},
        );
    };
    if (volumes.zig_builtin) |id| if (zig_seed) |seed|
        try seedBuiltin(arena, transport, id, seed, as_runner, pulled, ran_marker);
    return .{
        .container_env = container_env,
        .job_image = job_image,
        .provision = provision,
        .pulled = pulled,
        .pulled_note = pulled_note,
        .as_runner = as_runner,
        .step_cache = step_cache,
        .uv_env = try uvEnvFor(arena, opts, job, as_runner, step_cache),
        .cache_ids = volumes.ids,
        .cache_used = cachesUsedIn(job, std.mem.eql(
            u8,
            try packageCacheScope(arena, ev, job.github.repository, opts.trusted),
            "repo",
        )),
        .zig_local = volumes.zig_local,
        .zig_builtin = volumes.zig_builtin,
        .zig_local_env = if (opts.zig_local_cache and opts.package_caches and
            job.github.repository.len > 0)
            zigLocalCacheEnv(as_runner, opts.zig_local_cache_max_mb)
        else
            null,
        .cargo_target_env = if (opts.cargo_target_cache and opts.zig_local_cache and
            opts.package_caches and job.github.repository.len > 0)
            try cargoTargetIn(arena, as_runner, opts.zig_local_cache_max_mb, generation)
        else
            null,
        .zig_seed = zig_seed,
        .zig_seed_note = zig_seed_note,
        .zig_local_note = if (opts.zig_local_cache and volumes.ids.len > 0 and
            volumes.zig_local == null)
            "Zig local cache: this job's own (not kept between untrusted jobs)"
        else
            null,
        .outputs_volume = volumes.outputs,
        .tool_trees = volumes.tool_trees,
        .zig_discover = if (opts.zig_seed_registry) |r| if (std.mem.eql(
            u8,
            try packageCacheScope(arena, ev, job.github.repository, opts.trusted),
            "repo",
        )) r else null else null,
        .ran_marker = ran_marker,
        .mark = mark,
    };
}

/// uv's project environment, inside its cache volume so uv can hardlink into it (see `uvEnvPath`).
/// Null when there is no cache volume to put it in, and when the job's steps are cached: a cache
/// volume's content is not part of a step's key and a replayed step's writes into one are not made
/// again, so a replayed `uv sync` would leave the environment another commit's job synced there,
/// and later steps would run against its dependencies (#70). Left in the workspace, the environment
/// is part of the container each step produces, and a replay restores it exactly; uv's download
/// and wheel cache stays in its volume, content-addressed and safe to share.
fn uvEnvFor(
    arena: Allocator,
    opts: Options,
    job: job_mod.Job,
    as_runner: bool,
    step_cache: bool,
) !?[]const u8 {
    if (!opts.uv_env_in_cache or !opts.package_caches or job.github.repository.len == 0)
        return null;
    if (step_cache) return null;
    const i = for (
        package_cache_dirs,
        0..,
    ) |d, n| (if (std.mem.eql(u8, d.name, "uv")) break n) else return null;
    // Without its volume the venv would land in the container: a job that runs no uv has none.
    if (!cachesUsed(job)[i]) return null;
    const path = if (job.container != null)
        package_cache_dirs[i].path
    else if (as_runner)
        try runnerCachePath(arena, i)
    else
        package_cache_dirs[i].path;
    return try uvEnvPath(arena, path, job.github.ref);
}

const CacheVolumes = struct {
    ids: []const []const u8 = &.{},
    zig_local: ?[]const u8 = null,
    zig_builtin: ?[]const u8 = null,
    outputs: ?[]const u8 = null,
    tool_trees: ?[]const u8 = null,
};

/// Package managers' caches persist across jobs in Dagger cache volumes (see `package_cache_dirs`):
/// one query asks for every volume's id, and for Zig's local cache's with `zig_local_cache`. None
/// when caches are off or there is no repository to key them by.
///
/// The same query registers the secrets the base container needs (`baseSecrets`) and, being sent
/// anyway, those the job's steps will (`stepSecrets`), and asks for the output-key store: one round
/// trip where each was one of its own. Without caches the secrets the base needs go in it alone;
/// with neither, nothing is sent. Should the query fail with secrets in it, it is sent again
/// without them, which are then registered when first needed, failing as they always did.
fn cacheVolumeIds(
    arena: Allocator,
    transport: Transport,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    job_image: []const u8,
    container_env: []const job_mod.EnvVar,
    as_runner: bool,
    step_cache: bool,
    secrets: *Secrets,
    err_msg: *[]const u8,
) !CacheVolumes {
    const caches = opts.package_caches and job.github.repository.len > 0;
    const needed = try baseSecrets(arena, ev, job, container_env);
    if (!caches and (try secrets.missing(arena, needed)).len == 0) return .{};
    const ahead = try std.mem.concat(arena, []const u8, &.{ needed, try stepSecrets(arena, job) });
    const pending = try secrets.missing(arena, ahead);
    const set_up: SetUpQuery = .{
        .ev = ev,
        .job = job,
        .opts = opts,
        .job_image = job_image,
        .as_runner = as_runner,
        .caches = caches,
        .outputs_key = try outputKeysKey(arena, ev, job, opts, step_cache),
        .tool_trees_key = if (caches)
            try toolTreesKey(arena, ev, job, opts, job_image, as_runner)
        else
            null,
    };
    var msg: []const u8 = "";
    if (try set_up.send(arena, transport, secrets, pending, &msg)) |v| return v;
    if (!caches) return .{};
    if (pending.len == 0) {
        err_msg.* = msg;
        return error.BaseContainerFailed;
    }
    return try set_up.send(arena, transport, secrets, &.{}, err_msg) orelse
        error.BaseContainerFailed;
}

/// `cacheVolumeIds`' query: the cache volumes with `caches`, the output-key store with
/// `outputs_key`, and the secrets asked for.
const SetUpQuery = struct {
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    job_image: []const u8,
    as_runner: bool,
    caches: bool,
    outputs_key: ?[]const u8,
    tool_trees_key: ?[]const u8,

    /// Sends the query with `pending` registered. Null, with the reason in `err_msg`, when it
    /// failed or lacked an answer.
    fn send(
        u: SetUpQuery,
        arena: Allocator,
        transport: Transport,
        secrets: *Secrets,
        pending: []const []const u8,
        err_msg: *[]const u8,
    ) !?CacheVolumes {
        var q: Query = .init(arena);
        try secrets.write(arena, &q, pending);
        if (u.outputs_key) |key| {
            try q.callAs("cout", "cacheVolume", .{ .key = key });
            try q.leaf("id");
            try q.close(1);
        }
        if (u.tool_trees_key) |key| {
            try q.callAs("ctt", "cacheVolume", .{ .key = key });
            try q.leaf("id");
            try q.close(1);
        }
        if (u.caches) try writeCacheVolumes(&q, arena, u.ev, u.job, u.opts, u.job_image, u.as_runner);
        const data = gql(arena, transport, try q.finish(), err_msg) catch return null;
        if (!try secrets.read(arena, data, pending)) {
            err_msg.* = "Dagger returned no secret id";
            return null;
        }
        var out: CacheVolumes = .{};
        if (u.outputs_key != null)
            out.outputs = if (jsonFind(data, "cout")) |v| jsonFindString(v, "id") else null;
        if (u.tool_trees_key != null)
            out.tool_trees = if (jsonFind(data, "ctt")) |v| jsonFindString(v, "id") else null;
        if (!u.caches) return out;
        const no_volume = "Dagger returned no cache volume";
        const ids = try arena.alloc([]const u8, package_cache_dirs.len);
        for (ids, 0..) |*id, i| {
            const v = jsonFind(data, try std.fmt.allocPrint(arena, "c{d}", .{i})) orelse {
                err_msg.* = no_volume;
                return null;
            };
            id.* = jsonFindString(v, "id") orelse {
                err_msg.* = no_volume;
                return null;
            };
        }
        out.ids = ids;
        if (try zigLocalShared(arena, u.ev, u.job, u.opts)) {
            const v = jsonFind(data, "czl") orelse {
                err_msg.* = no_volume;
                return null;
            };
            out.zig_local = jsonFindString(v, "id") orelse {
                err_msg.* = no_volume;
                return null;
            };
            const b = jsonFind(data, "czb") orelse {
                err_msg.* = no_volume;
                return null;
            };
            out.zig_builtin = jsonFindString(b, "id") orelse {
                err_msg.* = no_volume;
                return null;
            };
        }
        return out;
    }
};

/// Whether the job keeps Zig's local cache in its volume (`zig_local_cache`): only in the `repo`
/// scope. Zig runs the outputs it finds there without checking them, so in `untrusted`, where every
/// job is a stranger's, one job could plant what the next one runs; there the cache is the job's
/// own, in its container at the same path (so the base container's recipe is the pre-warm's), and
/// "Set up job" says so. In `repo` every job is code the runner vouches for: a shared cache risks
/// only what a compromised trusted job could do anyway.
fn zigLocalShared(arena: Allocator, ev: *Evaluator, job: job_mod.Job, opts: Options) !bool {
    if (!opts.zig_local_cache) return false;
    const scope = try packageCacheScope(arena, ev, job.github.repository, opts.trusted);
    return std.mem.eql(u8, scope, "repo");
}

/// The key of the volume `verifyToolTrees` keeps its lists in, beside the tool cache's own (the
/// same scope, image and user), or null when the job's trees are not checked (`tool_trees` off).
fn toolTreesKey(
    arena: Allocator,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    job_image: []const u8,
    as_runner: bool,
) !?[]const u8 {
    if (!opts.tool_trees) return null;
    const scope = try packageCacheScope(arena, ev, job.github.repository, opts.trusted);
    return try std.fmt.allocPrint(arena, "zig-runner/{s}/{s}/tool-trees/{s}{s}", .{
        job.github.repository,
        scope,
        // The tool cache's own key drops the digest (`imageName`); its lists follow the same volume.
        imageName(job_image),
        if (as_runner) "/" ++ runner_user else "",
    });
}

/// One `cacheVolume` per package manager (`c<i>`), and Zig's local cache's (`czl`) and its
/// `builtin.zig` files' (`czb`).
fn writeCacheVolumes(
    q: *Query,
    arena: Allocator,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    job_image: []const u8,
    as_runner: bool,
) !void {
    const scope = try packageCacheScope(arena, ev, job.github.repository, opts.trusted);
    // Its own volume, so the engine can collect it (it only grows) without the global cache.
    if (try zigLocalShared(arena, ev, job, opts)) {
        const key = try std.fmt.allocPrint(
            arena,
            "zig-runner/{s}/{s}/zig-local{s}",
            .{ job.github.repository, scope, if (as_runner) "/" ++ runner_user else "" },
        );
        try q.callAs("czl", "cacheVolume", .{ .key = key });
        try q.leaf("id");
        try q.close(1);
        try q.callAs("czb", "cacheVolume", .{ .key = try std.fmt.allocPrint(
            arena,
            "zig-runner/{s}/{s}/zig-builtin{s}",
            .{ job.github.repository, scope, if (as_runner) "/" ++ runner_user else "" },
        ) });
        try q.leaf("id");
        try q.close(1);
    }
    for (package_cache_dirs, 0..) |d, i| {
        // The tool cache holds binaries built for one image (glibc or musl, its libraries), so
        // each image has its own: by name, as a rebuild of the same release (a new digest) runs
        // them alike, and a digest update keeps the volume.
        const key = if (std.mem.eql(u8, d.name, "toolcache"))
            try std.fmt.allocPrint(
                arena,
                "zig-runner/{s}/{s}/{s}/{s}",
                .{ job.github.repository, scope, d.name, imageName(job_image) },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "zig-runner/{s}/{s}/{s}",
                .{ job.github.repository, scope, d.name },
            );
        // Volumes root filled hold files `runner_user` cannot write: steps that run as it get
        // their own.
        const user_key = if (as_runner) try std.mem.concat(
            arena,
            u8,
            &.{ key, "/", runner_user },
        ) else key;
        try q.callAs(
            try std.fmt.allocPrint(arena, "c{d}", .{i}),
            "cacheVolume",
            .{ .key = user_key },
        );
        try q.leaf("id");
        try q.close(1);
    }
}

/// The secrets the base container is made with: a private job image's registry password, and
/// job-level and container env that carries one.
fn baseSecrets(
    arena: Allocator,
    ev: *Evaluator,
    job: job_mod.Job,
    container_env: []const job_mod.EnvVar,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (job.container) |jc| if (try registryCredentials(ev, jc)) |c| try out.append(arena, c.pass);
    for (ev.job_env.items) |e| if (containsSecret(job, e.value)) try out.append(arena, e.value);
    for (container_env) |e| if (containsSecret(job, e.value)) try out.append(arena, e.value);
    return out.items;
}

/// Secrets the job's steps will register if nothing else does: the job token, which every action
/// gets (ACTIONS_RUNTIME_TOKEN) and OIDC requests use, and GITHUB_TOKEN, which fetches checkouts
/// and the job's own repository's actions. One costs only its field in a query sent anyway.
fn stepSecrets(arena: Allocator, job: job_mod.Job) ![]const []const u8 {
    var actions = false;
    var fetches = false;
    for (job.steps) |st| switch (st.action) {
        .uses => {
            actions = true;
            fetches = true;
        },
        .docker => actions = true,
        .checkout => fetches = true,
        else => {},
    };
    var out: std.ArrayList([]const u8) = .empty;
    if ((actions or job.runtime.id_token_url.len > 0) and containsSecret(job, job.job_token))
        try out.append(arena, job.job_token);
    if (fetches) for (job.secret_vars) |sv| {
        if (std.mem.eql(u8, sv.name, "GITHUB_TOKEN") and sv.value.len > 0)
            try out.append(arena, sv.value);
    };
    return out.items;
}

/// The Exec a job's steps run through, from everything decided before the first step.
pub fn execFor(
    arena: Allocator,
    io: std.Io,
    transport: Transport,
    sh: *JobLog,
    ev: *Evaluator,
    job: *const job_mod.Job,
    opts: Options,
    plan: BasePlan,
    container_id: []const u8,
    secrets: Secrets,
    step_cache: bool,
) !Exec {
    // What the base container set as Dagger secrets (`writeJobEnv`, `writeImage`).
    var secret_vars: std.StringHashMapUnmanaged(void) = .empty;
    const job_env = try ev.withoutReapplied(ev.job_env.items);
    for ([_][]const job_mod.EnvVar{ job_env, plan.container_env }) |env| for (env) |e| {
        if (containsSecret(job.*, e.value)) try secret_vars.put(arena, e.name, {});
    };
    return .{
        .arena = arena,
        .io = io,
        .transport = transport,
        .sh = sh,
        .ev = ev,
        .job = job,
        .container_id = container_id,
        .secrets = secrets,
        .next_fc = @intCast(job.steps.len + 1),
        .js_runtime = opts.js_runtime,
        .step_cache = step_cache,
        // Mounted at the same path for every step user (`runnerCachePath`).
        .tool_cache = if (plan.cache_ids.len > tool_cache_index and
            plan.cache_used[tool_cache_index]) tool_cache_dir else null,
        .enforce_volatile = step_cache and opts.enforce_volatile,
        .output_keys = try outputKeysKey(arena, ev, job.*, opts, step_cache),
        .outputs_volume = plan.outputs_volume,
        .outputs_days = opts.output_keys_days,
        .event_from_env = step_cache and (try ev.eventJson()).len <= max_event_env,
        .job_secret_env = secret_vars.count() > 0,
        .secret_vars = secret_vars,
        // Per job, not per run: a run's matrix jobs share its id and attempt, and a step that must
        // run in each of them would otherwise be replayed from the first one's result.
        .run_nonce = try std.fmt.allocPrint(
            arena,
            "{s}, job {s}",
            .{ try runNonce(arena, io, ev), plan.ran_marker },
        ),
        .ran_marker = plan.ran_marker,
        .dir_owner = if (plan.as_runner) runner_user else null,
        .execs = try zeroed(arena, u32, logSteps(job.steps.len)),
        .next_log_step = @intCast(job.steps.len + 1),
        .loaded = try nulls(arena, Exec.LoadResult, job.steps.len),
        .pre_state = try emptySlices(arena, job_mod.EnvVar, job.steps.len),
        .summaries = try emptySlices(arena, u8, logSteps(job.steps.len)),
        .job_image = plan.job_image,
        .observer = opts.observer,
    };
}

/// "Set up job": what GitHub's runner logs before the first step, including fetching every action.
/// As on GitHub, an action that cannot be resolved (even one whose step would be skipped) fails
/// "Set up job" with one error naming them all, and no step runs: that is the Result returned. So
/// does `defaults.run` that cannot be read or evaluated.
pub fn setUpJob(x: *Exec, opts: Options, results: []StepResult) !?Result {
    const arena = x.arena;
    try x.logSetUp(opts);
    if (try evalRunDefaults(x)) |why| return try failSetUp(x, results, why);
    try warnDroppedContainerSettings(x);
    var downloaded: std.StringHashMapUnmanaged(void) = .empty;
    var unresolved: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (x.job.steps, 1..) |step, n| if (step.action == .uses and !step.action.uses.local) {
        const lr = try x.loadFor(@intCast(n), step.action.uses);
        if (lr == .unresolved) try unresolved.put(arena, lr.unresolved, {});
        if (lr != .ok) continue;
        const u = step.action.uses;
        const label = try std.fmt.allocPrint(arena, "{s}/{s}@{s}", .{ u.owner, u.name, u.ref });
        if ((try downloaded.getOrPut(arena, label)).found_existing) continue;
        x.setUpLine(if (lr.ok.sha.len > 0)
            try std.fmt.allocPrint(
                arena,
                "Download action repository '{s}' (SHA:{s})",
                .{ label, lr.ok.sha },
            )
        else
            try std.fmt.allocPrint(arena, "Download action repository '{s}'", .{label}));
    };
    if (unresolved.count() > 0)
        return try failSetUp(x, results, try std.mem.join(arena, ". ", unresolved.keys()));
    const job = x.job;
    x.setUpLine(try std.fmt.allocPrint(arena, "Complete job name: {s}", .{jobLabel(job.*)}));
    return null;
}

/// "Set up job" failed with `why`: logged as its error, and no step runs.
fn failSetUp(x: *Exec, results: []StepResult, why: []const u8) !Result {
    x.sh.errorLine(0, why);
    var failed = try finish(x.arena, x.sh, results, "");
    failed.succeeded = false;
    failed.job_error = null;
    failed.set_up_failed = true;
    return failed;
}

/// A `container:` job's `options`, `ports` and `volumes` are not read on this path: the job runs
/// without them, and the log says which (#368). A warning, not a failure, so jobs that fell back
/// to Dagger with these set keep running. Values are rendered and logged through the job's log,
/// which masks secrets; one that cannot be evaluated is named without its value. Not on the native
/// backend, which takes a job only when it carries all of them out (`container_options.unsupported`).
fn warnDroppedContainerSettings(x: *Exec) !void {
    if (x.native != null) return;
    const jc = x.job.container orelse return;
    const sc = try x.ev.scope(&.{});
    if (jc.options) |t| {
        const text = std.mem.trim(u8, x.ev.render(t, sc) catch "(not evaluated)", " \t\n");
        if (text.len > 0) x.setUpLine(try std.fmt.allocPrint(
            x.arena,
            "##[warning]Job container options not supported here and ignored: {s}",
            .{text},
        ));
    }
    inline for (.{ .{ "ports", jc.ports }, .{ "volumes", jc.volumes } }) |field| {
        if (field[1].len > 0) {
            var list: std.ArrayList(u8) = .empty;
            for (field[1]) |t| {
                if (list.items.len > 0) try list.appendSlice(x.arena, ", ");
                try list.appendSlice(x.arena, x.ev.render(t, sc) catch "(not evaluated)");
            }
            x.setUpLine(try std.fmt.allocPrint(
                x.arena,
                "##[warning]Job container " ++ field[0] ++ " not supported here and ignored: {s}",
                .{list.items},
            ));
        }
    }
}

/// Evaluates `defaults.run` into `Exec.default_shell` and `default_working_directory`, once for
/// the job as GitHub's runner does in "Set up job"; an empty value counts as unset (actions/runner
/// src/Runner.Worker/JobExtension.cs 277-293). Returns why, when it cannot.
fn evalRunDefaults(x: *Exec) !?[]const u8 {
    if (x.job.defaults_error) |why| return why;
    const d = x.job.defaults_run;
    const sc = try x.ev.scope(&.{});
    if (d.shell) |t| {
        const v = x.ev.render(t, sc) catch return try std.fmt.allocPrint(
            x.arena,
            "defaults.run.shell: {s}",
            .{x.ev.diag},
        );
        if (v.len > 0) x.default_shell = v;
    }
    if (d.working_directory) |t| {
        const v = x.ev.render(t, sc) catch return try std.fmt.allocPrint(
            x.arena,
            "defaults.run.working-directory: {s}",
            .{x.ev.diag},
        );
        if (v.len > 0) x.default_working_directory = v;
    }
    return null;
}

fn zeroed(arena: Allocator, comptime T: type, n: usize) ![]T {
    const s = try arena.alloc(T, n);
    @memset(s, 0);
    return s;
}

fn nulls(arena: Allocator, comptime T: type, n: usize) ![]?T {
    const s = try arena.alloc(?T, n);
    @memset(s, null);
    return s;
}

fn emptySlices(arena: Allocator, comptime T: type, n: usize) ![][]const T {
    const s = try arena.alloc([]const T, n);
    @memset(s, &.{});
    return s;
}

/// Linux limits one environment string to 128 KiB; larger payloads are written as a file instead.
pub const max_event_env = 100 * 1024;

/// `<run_id>.<run_attempt>`, or the time when the job has no run id (`--exec-job`).
fn runNonce(arena: Allocator, io: std.Io, ev: *const Evaluator) ![]const u8 {
    const id = ev.githubString("run_id");
    if (id.len > 0)
        return std.fmt.allocPrint(arena, "{s}.{s}", .{ id, ev.githubString("run_attempt") });
    return std.fmt.allocPrint(arena, "t{d}", .{std.Io.Clock.real.now(io).toMilliseconds()});
}

/// Package managers' cache directories (for root, the default images' user), each mounted from its
/// own cache volume. Their contents are caches the tools validate themselves, so sharing them
/// between jobs is safe; they are keyed by repository (see `packageCacheScope`).
///
/// A `container:` image may put them elsewhere (the golang image's GOPATH is /go), so in a
/// container job a tool with a variable naming its cache directory gets the variable pointing at
/// the volume. The paths stay the default image's: Go keys compiled packages on their source
/// directory, so a module cache at one path everywhere lets every image share the build cache. The
/// container's or the workflow's own value wins (and the tool then works without the volume).
///
/// `tools` are the words that say a job uses one (`cachesUsed`).
pub const package_cache_dirs = [_]struct {
    name: []const u8,
    path: []const u8,
    env: []const u8 = "",
    tools: []const []const u8,
}{
    // RUNNER_TOOL_CACHE: what setup-node, setup-python, setup-go and the like download and unpack,
    // found again by the next job instead of fetched (GitHub's images come with it filled). Any
    // action may install into it, so every job with one mounts it.
    .{
        .name = "toolcache",
        .path = "/opt/hostedtoolcache",
        .tools = &.{ "hostedtoolcache", "runner_tool_cache" },
    },
    .{ .name = "npm", .path = "/root/.npm", .env = "npm_config_cache", .tools = &node_tools },
    .{ .name = "pnpm", .path = "/root/.local/share/pnpm/store", .tools = &.{ "pnpm", "corepack" } },
    .{ .name = "yarn", .path = "/usr/local/share/.cache/yarn", .tools = &.{ "yarn", "corepack" } },
    .{
        .name = "pip",
        .path = "/root/.cache/pip",
        .env = "PIP_CACHE_DIR",
        .tools = &.{ "pip", "pipx", "python" },
    },
    .{ .name = "uv", .path = "/root/.cache/uv", .env = "UV_CACHE_DIR", .tools = &.{ "uv", "uvx" } },
    .{ .name = "go-mod", .path = "/root/go/pkg/mod", .env = "GOMODCACHE", .tools = &go_tools },
    .{ .name = "go-build", .path = "/root/.cache/go-build", .env = "GOCACHE", .tools = &go_tools },
    .{ .name = "cargo-registry", .path = "/root/.cargo/registry", .tools = &rust_tools },
    .{ .name = "cargo-git", .path = "/root/.cargo/git", .tools = &rust_tools },
    .{
        .name = "bun",
        .path = "/root/.bun/install/cache",
        .env = "BUN_INSTALL_CACHE_DIR",
        .tools = &.{ "bun", "bunx" },
    },
    // Zig's global cache, of which only the package tarballs are in the volume (`writeCacheMounts`).
    // Decided by `usesZig`, as the seed is.
    .{
        .name = zig_packages,
        .path = "/root/.cache/zig",
        .env = "ZIG_GLOBAL_CACHE_DIR",
        .tools = &.{},
    },
    .{
        .name = "gradle",
        .path = "/root/.gradle/caches",
        .tools = &.{ "gradle", "gradlew", "java" },
    },
    .{
        .name = "maven",
        .path = "/root/.m2/repository",
        .tools = &.{ "mvn", "mvnw", "maven", "java" },
    },
    // Not package caches, but state tools rewrite on every run, kept out of the container's
    // filesystem so that what a step leaves there is what it produced (see `Options.output_keys`).
    // Node's compile cache: V8 code npm and Node write and Node validates, which also lets them
    // start faster. No variable: NODE_COMPILE_CACHE would turn it on for every Node program; this
    // is where Node puts it when a program turns it on. And Go's local telemetry counters.
    .{
        .name = "node-compile-cache",
        .path = "/tmp/node-compile-cache",
        .tools = &(node_tools ++ .{ "pnpm", "yarn", "corepack" }),
    },
    .{ .name = "go-telemetry", .path = "/root/.config/go/telemetry", .tools = &go_tools },
};
/// The name of the `package_cache_dirs` entry that holds Zig's package cache.
pub const zig_packages = "zig-packages";
const node_tools = [_][]const u8{ "npm", "npx", "node", "nodejs" };
const go_tools = [_][]const u8{ "go", "golang", "gofmt" };
const rust_tools = [_][]const u8{ "cargo", "rust", "rustup", "rustc" };

/// Which package caches the job mounts: those whose `tools` a `run:` script or an action's owner or
/// name names as a word (`setup-node`, `python3 -m pip`), and Zig's when `usesZig`. Each mount costs
/// every step engine time (about 45 ms of CPU for all of them), so a job pays only for those it
/// plausibly uses: a miss there costs a cold cache, the tool filling its directory under the home
/// directory as on a fresh machine. The tool cache is the exception, mounted for every job: it is
/// under /opt, where the step user cannot make it, so a miss there failed the job (v0.22.0: a
/// script file that installs into it, such as zig-runner's install-zig.sh, names it nowhere in the
/// workflow). A step's key holds its mounts, so a job's keys change only when its mounts do.
pub fn cachesUsed(job: job_mod.Job) [package_cache_dirs.len]bool {
    var used: [package_cache_dirs.len]bool = @splat(false);
    for (job.steps) |st| for (package_cache_dirs, &used) |d, *u| switch (st.action) {
        .script => |s| switch (s.script) {
            inline else => |t| u.* = u.* or namesAny(t, d.tools),
        },
        .uses => |a| u.* = u.* or std.mem.eql(u8, d.name, "toolcache") or
            namesAny(a.owner, d.tools) or namesAny(a.name, d.tools),
        else => {},
    };
    for (package_cache_dirs, &used) |d, *u| {
        if (std.mem.eql(u8, d.name, zig_packages)) u.* = usesZig(job);
        if (std.mem.eql(u8, d.name, "toolcache")) u.* = true;
    }
    return used;
}

/// `cachesUsed`, and in the `repo` scope the cargo registry and git volumes for a job that runs
/// Zig too: Zig's build system runs cargo for a project with Rust in it (zig-runner's own `zr-net`),
/// and the script that does so names neither. Not in `untrusted`: cargo does not check the sources
/// it finds unpacked in the registry again, and `build-zr-net.sh` builds from them offline, so one
/// untrusted job could plant crate source that another's build compiles. An untrusted Zig job keeps
/// a `CARGO_HOME` of its own in the job's temp directory and downloads and checks every crate.
pub fn cachesUsedIn(job: job_mod.Job, repo_scope: bool) [package_cache_dirs.len]bool {
    var used = cachesUsed(job);
    if (repo_scope and usesZig(job)) for (package_cache_dirs, &used) |d, *u| {
        if (std.mem.startsWith(u8, d.name, "cargo-")) u.* = true;
    };
    return used;
}

/// Whether `text` holds one of `words` as a word of its own, ignoring case: no letter, digit or `_`
/// on either side, except digits after it (`python3`, `pip3`). So `go` is not in `cargo`.
fn namesAny(text: []const u8, words: []const []const u8) bool {
    for (words) |word| {
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(text, from, word)) |at| : (from = at + 1) {
            const end = at + word.len;
            const before = at > 0 and
                (std.ascii.isAlphanumeric(text[at - 1]) or text[at - 1] == '_');
            const after = end < text.len and
                (std.ascii.isAlphabetic(text[end]) or text[end] == '_');
            if (!before and !after) return true;
        }
    }
    return false;
}

/// Which volumes the job shares: `repo`, the repository's trusted jobs', only for a job the runner
/// vouches for (`Options.trusted`, `trust.vouches`); every other job gets `untrusted`, so untrusted
/// code cannot plant content in the caches trusted jobs read (GitHub scopes its cache by branch for
/// the same reason). Several of them are not checked again on use (Go's module cache, Zig's local
/// cache, cargo's sources, the tool cache's binaries). It fails closed (#105): it used to give a
/// separate scope only to a pull request whose head repository was named and was another, so a
/// same-repository pull request, a `workflow_run` or `issue_comment` a fork triggered, or a fork's
/// pull request whose repository was deleted all shared `repo`. A fork's pull request stays apart
/// even on a runner that vouches for pull requests.
pub fn packageCacheScope(
    arena: Allocator,
    ev: *Evaluator,
    repository: []const u8,
    trusted: bool,
) ![]const u8 {
    if (!trusted) return "untrusted";
    const ctxs = [_]expr.Value.Entry{.{ .key = "github", .value = ev.github }};
    const head = expr.evalString(
        arena,
        "github.event.pull_request.head.repo.full_name",
        .{ .contexts = &ctxs },
    ) catch "";
    return if (head.len > 0 and !std.ascii.eqlIgnoreCase(head, repository)) "untrusted" else "repo";
}

// The Zig cache seed (`Options.zig_seeds`): the global cache `zig build --help` leaves on a trivial
// `build.zig`, so no Zig job compiles the build runner (Zig 0.17's "maker") itself: 104 s on one
// core and about 1 GB; a cold `zig build test` of zig-runner went from 146 s to 49 s (README.md).
// Zig trusts what it finds in `o/` without checking it, so the seed comes from trusted inputs only:
// the Zig tarball, checked against the pinned sha256 inside the exec, and a `build.zig` the runner
// writes. Nothing a job produced or can write goes in, which is why one seed may go to every
// repository's jobs, `repo` and `untrusted` alike, and what a job adds to it stays in that job
// (`writeCacheMounts`). The engine caches the exec by its recipe, so
// it runs once per engine, and Zig builds it bit for bit the same. Zig keys it on its version, the
// OS and ABI and the CPU model, which the exec's `zig` detects in the default image on the engine's
// host just as a job's does there.

/// The project the seed is built from, outside where Zig is unpacked: Zig names a file in its
/// cache relative to the first of its directories that holds it.
pub const zig_seed_project = "/zig-runner-seed";
pub const zig_seed_build_zig =
    \\const std = @import("std");
    \\pub fn build(b: *std.Build) void {
    \\    _ = b;
    \\}
    \\
;
/// Where the seed is built.
pub const zig_seed_dir = "/zig-seed";

/// The seed for this job, built or found in the engine's cache, when the runner has any (one per
/// verified Zig release, `Options.zig_seeds`), the job has cache volumes and it runs Zig
/// (`usesZig`), so no other job's recipe changes. With several, one directory holds them all: Zig
/// keys every entry on its version, so they do not collide. A seed that cannot be built is left
/// out, and with none the job runs unseeded, its global cache still its own. `note` says which,
/// for "Set up job".
fn zigSeedFor(
    arena: Allocator,
    transport: Transport,
    job: job_mod.Job,
    opts: Options,
    pulled: ?[]const u8,
    note: *?[]const u8,
) !?[]const u8 {
    if (!opts.package_caches or job.github.repository.len == 0 or !usesZig(job)) return null;
    const unverified = if (opts.zig_seeds_unverified.len == 0) "" else try std.fmt.allocPrint(
        arena,
        "; not seeded from Zig {s}: its tarball's signature was not verified",
        .{try std.mem.join(arena, ", ", opts.zig_seeds_unverified)},
    );
    if (opts.zig_seeds.len == 0) {
        if (unverified.len > 0) note.* = try std.fmt.allocPrint(
            arena,
            "Zig global cache not seeded, this job's own{s}",
            .{unverified},
        );
        return null;
    }
    var ids: std.ArrayList([]const u8) = .empty;
    var seeded: std.ArrayList(u8) = .empty;
    var msg: []const u8 = "";
    for (opts.zig_seeds) |seed| {
        const doc = try zigSeedDocument(arena, seed, opts.step_user == .runner, pulled);
        const data = gql(arena, transport, doc, &msg) catch continue;
        const id = jsonFindString(data, "sync") orelse continue;
        try ids.append(arena, id);
        if (seeded.items.len > 0) try seeded.appendSlice(arena, ", ");
        try seeded.appendSlice(arena, seed.version);
    }
    const id = switch (ids.items.len) {
        0 => null,
        1 => ids.items[0],
        else => merged: {
            var q: Query = .init(arena);
            try q.call("loadDirectoryFromID", .{ .id = ids.items[0] });
            for (ids.items[1..]) |more|
                try q.call("withDirectory", .{ .path = "/", .source = more });
            try q.leaf("sync");
            const data = gql(arena, transport, try q.finish(), &msg) catch break :merged null;
            break :merged jsonFindString(data, "sync");
        },
    };
    note.* = if (id != null)
        try std.fmt.allocPrint(
            arena,
            "Zig global cache seeded from Zig {s}{s}",
            .{ seeded.items, unverified },
        )
    else
        try std.fmt.allocPrint(arena, "Zig cache seed not built, running unseeded: {s}{s}", .{
            if (msg.len > 0) msg else "Dagger returned no directory",
            unverified,
        });
    return id;
}

/// The seed's query, evaluated (`sync`) where a failure leaves the job unseeded, not in the base
/// container. One writer for the job (`zigSeedFor`) and the pre-warm (`warmDocuments`), so both
/// send the same document and the seed the pre-warm built is the one the job finds.
fn zigSeedDocument(arena: Allocator, seed: config.ZigSeed, as_runner: bool, pulled: ?[]const u8) ![]const u8 {
    var q: Query = .init(arena);
    try q.open("container");
    try q.call("from", .{ .address = pulled orelse default_image });
    // The base container's own provisioning (curl and xz), which the engine has cached.
    if (pulled == null) try writeProvision(&q, as_runner);
    try q.call("withNewFile", .{
        .path = zig_seed_project ++ "/build.zig",
        .contents = zig_seed_build_zig,
    });
    const script = try zigSeedScript(arena, seed);
    try q.call("withExec", .{ .args = &[_][]const u8{ "sh", "-c", script } });
    try q.call("directory", .{ .path = zig_seed_dir });
    try q.leaf("sync");
    return q.finish();
}

/// The exec that builds the seed: Zig for the engine host's architecture (the runner's own: they
/// share a machine), checked against its pinned sha256 before it runs, then `zig build --help`,
/// and the cache without `tmp/`.
pub fn zigSeedScript(arena: Allocator, seed: config.ZigSeed) ![]const u8 {
    const tree = try std.fmt.allocPrint(
        arena,
        "zig-{s}-linux-{s}",
        .{ @tagName(builtin.cpu.arch), seed.version },
    );
    return std.fmt.allocPrint(
        arena,
        "set -e; cd /tmp; " ++
            "curl -fsSL -o zig.tar.xz {s}; " ++
            "echo '{s}  zig.tar.xz' | sha256sum -c --quiet; tar -xJf zig.tar.xz; cd {s}; " ++
            "ZIG_GLOBAL_CACHE_DIR={s} /tmp/{s}/zig build --help >/dev/null; rm -rf {s}/tmp",
        .{
            try zig_release.tarballUrl(arena, seed.version),
            seed.sha256,
            zig_seed_project,
            zig_seed_dir,
            tree,
            zig_seed_dir,
        },
    );
}

/// Whether a job looks like it runs Zig: a `run:` script or an action that names it
/// (`mlugg/setup-zig`). A miss runs the job unseeded, as before; a false hit costs its Zig volume
/// the seed's 60 MB.
pub fn usesZig(job: job_mod.Job) bool {
    for (job.steps) |st| switch (st.action) {
        .script => |s| switch (s.script) {
            inline else => |t| if (std.ascii.findIgnoreCase(t, "zig") != null) return true,
        },
        .uses => |u| if (std.ascii.findIgnoreCase(u.owner, "zig") != null or
            std.ascii.findIgnoreCase(u.name, "zig") != null) return true,
        else => {},
    };
    return false;
}

// The pre-warm (`loop.Warmer`): what every job of this runner builds before its first step and
// that depends on nothing of a job, built with no job at all, at startup and when the engine comes
// back after a restart, so the first job finds it in the engine's cache. The engine caches by
// recipe, so the documents are written by the job's own writers: the base container's from and
// provisioning nodes (`writeFrom`, `writeProvision`) and the Zig seed (`zigSeedDocument`). Nothing
// of a job goes in (no volume, mount, secret, registry credential nor workspace), so no scope's
// data can reach another through it.

/// The pre-warm's documents: the base container's prefix as `basePlan` derives it for a job with
/// cache volumes, evaluated (`sync`); what its image resolves to; and the Zig seed when a Zig job
/// would get one (one per verified seed); and the provisioned packages' fingerprint, on top of
/// the base, when provisioned.
const WarmDocuments = struct {
    base: []const u8,
    image_ref: []const u8,
    seeds: []const []const u8,
    packages: ?[]const u8,
};

fn warmDocuments(arena: Allocator, opts: Options, pulled: ?[]const u8) !WarmDocuments {
    const image = resolveImage(opts.image);
    const provision = opts.provision and std.mem.eql(u8, image, default_image);
    const as_runner = provision and opts.step_user == .runner;
    var docs: [2][]const u8 = undefined;
    for (&docs, [_][]const u8{ "sync", "stdout" }) |*doc, leaf| {
        var q: Query = .init(arena);
        try q.open("container");
        try writeFrom(
            &q,
            pulled orelse image,
            if (opts.package_caches and opts.zig_local_cache)
                zigLocalCacheEnv(as_runner, opts.zig_local_cache_max_mb)
            else
                null,
        );
        if (provision and pulled == null) try writeProvision(&q, as_runner);
        if (std.mem.eql(u8, leaf, "stdout")) try q.call("withExec", .{
            .args = &[_][]const u8{ "sh", "-c", package_fingerprint_script },
        });
        try q.leaf(leaf);
        doc.* = try q.finish();
    }
    var ref: Query = .init(arena);
    try ref.open("container");
    try ref.call("from", .{ .address = pulled orelse image });
    try ref.leaf("imageRef");
    const seeds = try arena.alloc([]const u8, if (opts.package_caches) opts.zig_seeds.len else 0);
    for (seeds, opts.zig_seeds[0..seeds.len]) |*doc, z|
        doc.* = try zigSeedDocument(arena, z, opts.step_user == .runner, pulled);
    return .{
        .base = docs[0],
        .image_ref = try ref.finish(),
        .seeds = seeds,
        .packages = if (provision) docs[1] else null,
    };
}

/// What the pre-warm built: the image as the engine resolved it (with its digest when the
/// registry gave one, as services do for a job's images), whether the seed was built too, and the
/// provisioned packages' fingerprint (`package_fingerprint_script`) when there is one.
pub const Warmed = struct {
    image: []const u8,
    seeded: bool,
    packages: ?[]const u8 = null,
    /// Set when the pre-provisioned image could not be pulled and apt provisioned instead
    /// (`provisioned.fallbackNote`).
    pulled_note: ?[]const u8 = null,
};

/// Sends the pre-warm's documents, the base container first. On failure the message is in
/// `err_msg`.
pub fn warm(arena: Allocator, transport: Transport, opts: Options, err_msg: *[]const u8) !Warmed {
    const image_name = resolveImage(opts.image);
    const provision = opts.provision and std.mem.eql(u8, image_name, default_image);
    const pulled = if (provision) try provisioned.reference(
        arena,
        opts.provisioned_image,
        opts.provisioned_pins,
        .of(opts.step_user == .runner),
    ) else null;
    var pulled_note: ?[]const u8 = null;
    var docs = try warmDocuments(arena, opts, pulled);
    _ = gql(arena, transport, docs.base, err_msg) catch |e| {
        // The pre-provisioned image could not be pulled: provision with apt, as before it.
        const ref = pulled orelse return error.BaseContainerFailed;
        pulled_note = try provisioned.fallbackNote(arena, ref, if (err_msg.len > 0) err_msg.* else @errorName(e));
        err_msg.* = "";
        docs = try warmDocuments(arena, opts, null);
        _ = gql(arena, transport, docs.base, err_msg) catch return error.BaseContainerFailed;
    };
    // The base is built: what is left is a name for the log, and the engine may refuse `imageRef`
    // for a container it just pulled, so a failure is the unpinned name, as a missing field is.
    var ignored: []const u8 = "";
    const image = if (gql(arena, transport, docs.image_ref, &ignored)) |ref|
        jsonFindString(ref, "imageRef") orelse resolveImage(opts.image)
    else |_|
        resolveImage(opts.image);
    // Only a name for the log: a fingerprint that cannot be read leaves it out.
    var packages: ?[]const u8 = null;
    if (docs.packages) |doc| {
        if (gql(arena, transport, doc, &ignored)) |r| {
            if (jsonFindString(r, "stdout")) |out| packages = std.mem.trim(u8, out, " \n");
        } else |_| {}
    }
    for (docs.seeds) |seed| _ = gql(arena, transport, seed, err_msg) catch
        return error.ZigSeedFailed;
    return .{ .image = image, .seeded = docs.seeds.len > 0, .packages = packages, .pulled_note = pulled_note };
}

/// The pins of a pre-provisioned image published for the scripts this build has.
fn currentPins(arena: Allocator) !provisioned.Pins {
    const digest = "sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    return .{
        .root = .{ .fingerprint = try arena.dupe(u8, &provisioned.fingerprint(.root)), .digest = digest },
        .runner = .{ .fingerprint = try arena.dupe(u8, &provisioned.fingerprint(.runner)), .digest = digest },
    };
}

test "a repo-scope Zig job mounts cargo's crate caches (a Zig build may run cargo), an untrusted one and a plain one do not" {
    const zig = [_]job_mod.Step{testStep("zig build test")};
    const plain = [_]job_mod.Step{testStep("make")};
    const cargo = [_]job_mod.Step{testStep("cargo test")};
    for (package_cache_dirs, 0..) |d, i| {
        if (!std.mem.startsWith(u8, d.name, "cargo-")) continue;
        try std.testing.expect(cachesUsedIn(testJob(&zig), true)[i]);
        try std.testing.expect(!cachesUsedIn(testJob(&zig), false)[i]);
        try std.testing.expect(cachesUsedIn(testJob(&cargo), true)[i]);
        try std.testing.expect(cachesUsedIn(testJob(&cargo), false)[i]);
        try std.testing.expect(!cachesUsedIn(testJob(&plain), true)[i]);
    }
}

/// The `withMountedCache(...)` call of a document that mounts the volume `cache` (quoted).
fn mountArgs(doc: []const u8, cache: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, doc, at, "withMountedCache(")) |start| {
        const end = std.mem.indexOfScalarPos(u8, doc, start, ')') orelse return null;
        const call = doc[start .. end + 1];
        if (std.mem.indexOf(u8, call, cache) != null) return call;
        at = end;
    }
    return null;
}

const test_zig_seed: config.ZigSeed = .{
    .version = "0.17.0",
    .sha256 = "1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026",
};
const seed_answer = "{\"data\":{\"container\":{\"from\":{\"withExec\":{\"withNewFile\":{\"withExec\":{\"directory\":{\"sync\":\"SEED\"}}}}}}}}";

/// One job through the fake session, `seed` answering the seed query when one is expected: the
/// documents sent, and the job's log.
const SeedRun = struct {
    seen: []const []const u8,
    log: []const u8,

    /// `text` with this job's random `mark_env` value replaced, so two jobs' documents compare.
    fn masked(r: SeedRun, arena: Allocator, text: []const u8) ![]const u8 {
        const prefix = mark_env ++ "\",value:\"";
        for (r.seen) |d| if (std.mem.indexOf(u8, d, prefix)) |at| {
            const rest = d[at + prefix.len ..];
            const mark = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
            return std.mem.replaceOwned(u8, arena, text, mark, "MARK");
        };
        return text;
    }
};
test "usesZig: a script or an action that names Zig" {
    const uses_setup = usesStep("s", "mlugg", "setup-zig", "v2", &.{});
    const uses_node = usesStep("s", "actions", "setup-node", "v4", &.{});
    try std.testing.expect(usesZig(testJob(&.{testStep("zig build test --summary all")})));
    try std.testing.expect(usesZig(testJob(&.{ testStep("echo hi"), uses_setup })));
    try std.testing.expect(!usesZig(testJob(&.{ testStep("npm ci"), uses_node })));
}

test "cachesUsed: a job mounts the caches of the tools it names, Zig's as usesZig decides, and the tool cache always" {
    const zig_only = cachesUsed(testJob(&.{testStep("zig build test --summary all")}));
    for (package_cache_dirs, zig_only) |d, u| {
        const want = std.mem.eql(u8, d.name, zig_packages) or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(want, u);
    }
    // A script file that installs into the tool cache names it nowhere in the workflow (v0.22.0).
    const nothing = cachesUsed(testJob(&.{testStep(".github/scripts/install-tools.sh")}));
    for (package_cache_dirs, nothing) |d, u| {
        try std.testing.expectEqual(std.mem.eql(u8, d.name, "toolcache"), u);
    }
    // `go` is a word of its own: not in `cargo`, though it is in `setup-go`.
    const cargo = cachesUsed(testJob(&.{testStep("cargo build --release")}));
    for (package_cache_dirs, cargo) |d, u| {
        const want = std.mem.startsWith(u8, d.name, "cargo-") or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(want, u);
    }
    const setup_go = cachesUsed(testJob(&.{usesStep("s", "actions", "setup-go", "v5", &.{})}));
    for (package_cache_dirs, setup_go) |d, u| {
        const go = std.mem.startsWith(u8, d.name, "go-") or std.mem.eql(u8, d.name, "toolcache");
        try std.testing.expectEqual(go, u);
    }
    try std.testing.expect(cachesUsed(testJob(&.{testStep("python3 -m pip install .")}))[4]);
}

test "a job that uses every cache mounts byte for byte what it did when every job mounted all" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{
        testStep("hostedtoolcache; npm; pnpm; yarn; pip; uv; go; cargo; bun; zig; gradle; mvn"),
    };
    const used = cachesUsed(testJob(&steps));
    for (used) |u| try std.testing.expect(u);
    const ids = try arena.alloc([]const u8, package_cache_dirs.len);
    for (ids, 0..) |*id, i| id.* = try std.fmt.allocPrint(arena, "V{d}", .{i});
    var docs: [2][]const u8 = undefined;
    for (&docs, [_]bool{ false, true }) |*doc, decided| {
        var plan: BasePlan = .{
            .job_image = default_image,
            .provision = true,
            .as_runner = true,
            .step_cache = true,
            .uv_env = null,
            .cache_ids = ids,
            .ran_marker = "r",
            .mark = "m",
        };
        if (decided) plan.cache_used = used;
        var q: Query = .init(arena);
        try q.open("container");
        try writeCacheMounts(&q, arena, plan);
        try q.leaf("id");
        doc.* = try q.finish();
    }
    try std.testing.expectEqualStrings(docs[0], docs[1]);
    const mounts = std.mem.count(u8, docs[1], "withMountedCache");
    try std.testing.expectEqual(package_cache_dirs.len, mounts);
}

const zig_tree = tool_cache_dir ++ "/zig/0.17.0/zig-x86_64-linux-0.17.0";
const zig_digest = "310d0a4a95f328f94a350c4339226a4796daee589472b23f2a816d18874efaed";

test "toolTreesVerdict keeps only well-formed lines for trees in the tool cache" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const node = tool_cache_dir ++ "/node/22.1.0/x64";
    const out = zig_digest ++ " " ++ zig_tree ++ " 19500 0\n" ++
        // Outside the tool cache, through a dot-named directory, an odd path, a short digest,
        // uppercase hex, a missing or an extra field, a count that is not one: all left out.
        zig_digest ++ " /etc/x/y/z 1 1\n" ++
        zig_digest ++ " " ++ tool_cache_dir ++ "/zig/../../etc 1 1\n" ++
        zig_digest ++ " " ++ tool_cache_dir ++ "/a/b/c\"d 1 1\n" ++
        zig_digest[1..] ++ " " ++ node ++ " 1 1\n" ++
        "310D0A4A95F328F94A350C4339226A4796DAEE589472B23F2A816D18874EFAED " ++ node ++ " 1 1\n" ++
        zig_digest ++ " " ++ node ++ " 1\n" ++
        zig_digest ++ " " ++ node ++ " 1 1 1\n" ++
        zig_digest ++ " " ++ node ++ " 7 x\n" ++
        zig_digest ++ " " ++ node ++ " 7 7\n";
    const v = try toolTreesVerdict(arena, out);
    try std.testing.expectEqualStrings(zig_digest ++ " " ++ zig_tree ++ "\n" ++ zig_digest ++ " " ++ node, v.env);
    try std.testing.expectEqualStrings("Tool cache: checked zig/0.17.0/zig-x86_64-linux-0.17.0 (19500 files, 0 read), node/22.1.0/x64 (7 files, 7 read)", v.note);
    const none = try toolTreesVerdict(arena, "");
    try std.testing.expectEqualStrings("", none.env);
    try std.testing.expectEqualStrings("Tool cache: no trees to check", none.note);
}
