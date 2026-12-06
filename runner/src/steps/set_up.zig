//! "Set up job": the base container the job's steps start from (the image, provisioning of the
//! default image, the workspace, package cache volumes and the job's env), built in one query
//! with the job's actions loaded, and the `Exec` the steps run with.

const std = @import("std");
const builtin = @import("builtin");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const config = @import("../config.zig");
const zig_release = @import("../zig_release.zig");
const JobLog = @import("JobLog.zig");
const Evaluator = @import("Evaluator.zig");
const Backend = @import("../native/Backend.zig");
const Exec = @import("Exec.zig");
const Transport = @import("../steps.zig").Transport;
const Secrets = @import("../steps.zig").Secrets;
const Options = @import("../steps.zig").Options;
const StepResult = @import("../steps.zig").StepResult;
const Result = @import("../steps.zig").Result;
const containsSecret = @import("../steps.zig").containsSecret;
const logSteps = @import("../steps.zig").logSteps;
const finish = @import("../steps.zig").finish;
const default_image = @import("../steps.zig").default_image;
const resolveImage = @import("../steps.zig").resolveImage;
const work_root = @import("../steps.zig").work_root;
const runner_user = @import("../steps.zig").runner_user;
const runner_home = @import("../steps.zig").runner_home;
const docker_home = @import("../steps.zig").docker_home;
const outputKeysKey = @import("output_keys.zig").outputKeysKey;
const testStep = @import("testing.zig").testStep;
const testJob = @import("testing.zig").testJob;
const usesStep = @import("testing.zig").usesStep;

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

/// What the job runs in, decided before any step (`basePlan`).
const BasePlan = struct {
    job_image: []const u8,
    provision: bool,
    as_runner: bool,
    step_cache: bool,
    uv_env: ?[]const u8,
    ran_marker: []const u8,
    /// The job's `mark_env` value (`JobLog.mark`).
    mark: []const u8,
    /// A `container:` job's own `env:` (`containerEnv`); empty for any other job.
    container_env: []const job_mod.EnvVar = &.{},
};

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

/// What steps are given: one `DIGEST TREE` line per tree checked, TREE an absolute path.
pub const tool_trees_env = "ZIG_RUNNER_TOOL_TREES";
const tool_cache_index = for (package_cache_dirs, 0..) |d, i| {
    if (std.mem.eql(u8, d.name, "toolcache")) break i;
} else unreachable;
/// Where the tool cache volume (`toolcache` in `package_cache_dirs`) is mounted in the job's
/// container.
pub const tool_cache_dir = package_cache_dirs[tool_cache_index].path;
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
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    step_cache: bool,
    mark: []const u8,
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
    return .{
        .container_env = container_env,
        .job_image = job_image,
        .provision = provision,
        .as_runner = as_runner,
        .step_cache = step_cache,
        .uv_env = try uvEnvFor(arena, opts, job, as_runner, step_cache),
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

/// The Exec a job's steps run through, from everything decided before the first step.
pub fn execFor(
    arena: Allocator,
    io: std.Io,
    transport: Transport,
    native: *Backend,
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
        .native = native,
        .sh = sh,
        .ev = ev,
        .job = job,
        .container_id = container_id,
        .secrets = secrets,
        .next_fc = @intCast(job.steps.len + 1),
        .js_runtime = opts.js_runtime,
        .step_cache = step_cache,
        // Mounted at the same path for every step user (`runnerCachePath`).
        .enforce_volatile = step_cache and opts.enforce_volatile,
        .output_keys = try outputKeysKey(arena, ev, job.*, opts, step_cache),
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
