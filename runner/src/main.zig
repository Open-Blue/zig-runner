const std = @import("std");
const builtin = @import("builtin");
const Config = @import("config.zig").Config;
const loop = @import("loop.zig");
const job_steps = @import("steps.zig");
const provisioned = @import("steps/provisioned.zig");
const sandbox = @import("native/sandbox.zig");
const net = @import("native/net.zig");
const nft = @import("native/nft.zig");
const key_diff = @import("native/key_diff.zig");
const proc_stats = @import("proc_stats.zig");
const metrics = @import("metrics.zig");
const collector = @import("native/collector.zig");

const forward = @import("native/forward.zig");
const container_exec = @import("native/container_exec.zig");
const rootless_net = @import("native/rootless_net.zig");
const tool_trees = @import("native/tool_trees.zig");
const native_publish = @import("native/publish.zig");
const trust = @import("trust.zig");
const job_mod = @import("job.zig");
const db = @import("db.zig");
const pg = @import("pg.zig");
const redact = @import("redact.zig");
const sink = @import("sink.zig");
const net_client = @import("net_client.zig");
const request_log = @import("github/request_log.zig");
const zig_release = @import("zig_release.zig");
const broker = @import("github/broker.zig");
const results = @import("github/results.zig");
const jitconfig = @import("github/jitconfig.zig");
const timefmt = @import("timefmt.zig");
const gitea_poller = @import("gitea/poller.zig");
const app = @import("github/app.zig");
const build_version = @import("version.zig");
const logfmt = @import("logfmt.zig");
const scale = @import("scale.zig");
const token_cmd = @import("token_cmd.zig");
const check = @import("check.zig");
const devices = @import("native/devices.zig");
const env_file = @import("env_file.zig");

/// Warnings and errors in one format (`logfmt`). Stack traces are allowed in a `-Dstrip` build too
/// (Zig allows them only with debug info), as in the release's, stripped after the build: a leak
/// report and a panic give their addresses, which the release's debug info resolves
/// (docs/OPERATIONS.md, "Reading a leak report").
pub const std_options: std.Options = .{ .logFn = logfmt.logFn, .allow_stack_tracing = true };

/// How many frames of each allocation's stack the heap keeps in a ReleaseSafe build, so that a leak
/// reported at exit says where it was allocated (`RUNNER_ALLOC_TRACE_FRAMES`, 0 for none). Zig's own
/// `SafeAllocator` keeps 7 in Debug and none in ReleaseSafe.
const alloc_trace_frames = 8;
const alloc_trace_frames_max = 32;

/// `RUNNER_ALLOC_TRACE_FRAMES`: read before anything is allocated, so not by `Config`. A value that
/// is not 0 to 32 is said, and the default kept.
fn traceFrames(environ: *const std.process.Environ.Map) usize {
    const v = environ.get("RUNNER_ALLOC_TRACE_FRAMES") orelse return alloc_trace_frames;
    const n = std.fmt.parseInt(usize, v, 10) catch alloc_trace_frames_max + 1;
    if (n <= alloc_trace_frames_max) return n;
    logfmt.warn("config", "setting=RUNNER_ALLOC_TRACE_FRAMES value={f} using={d} detail=\"not 0 to 32\"", .{
        logfmt.q(v), alloc_trace_frames,
    });
    return alloc_trace_frames;
}

/// The runner's heap in a ReleaseSafe build: `std.process.Init`'s keeps no allocation's stack there.
/// Its own canary, so that memory freed into the wrong one panics instead of being taken.
var traced_heap: std.heap.SafeAllocator = undefined;

fn heapFor(process_gpa: std.mem.Allocator, frames: usize) std.mem.Allocator {
    if (builtin.mode != .safe) return process_gpa;
    traced_heap = .init(std.heap.page_allocator, .{ .stack_trace_frames = frames, .canary = 0x523a110c });
    return traced_heap.allocator();
}

comptime {
    _ = @import("sha256.zig");
    _ = @import("zr_net.zig");
    _ = @import("net_client.zig");
    _ = @import("sink.zig");
    _ = @import("native/Backend.zig");
    _ = @import("native/docker_api.zig");
    _ = @import("native/buildkit.zig");
    _ = @import("native/api_buildx.zig");
    _ = @import("native/api_binfmt.zig");
    _ = @import("hpack.zig");
    _ = @import("h2.zig");
    _ = @import("protobuf.zig");
    _ = @import("native/docker_images.zig");
    _ = @import("native/api_build.zig");
    _ = @import("native/docker_containers.zig");
    _ = @import("native/container_names.zig");
    _ = @import("native/api_networks.zig");
    _ = @import("native/api_volumes.zig");
    _ = @import("native/api_events.zig");
    _ = @import("native/api_health.zig");
    _ = @import("native/api_run.zig");
    _ = @import("native/container_exec.zig");
    _ = @import("native/cgroup.zig");
    _ = @import("native/Store.zig");
    _ = @import("native/evict.zig");
    _ = @import("native/disk.zig");
    _ = @import("native/reaper.zig");
    _ = @import("native/collector.zig");
    _ = @import("proc_stats.zig");
    _ = @import("metrics.zig");
    _ = @import("steps/step_end.zig");
    _ = @import("steps/fetch_retry.zig");
    _ = @import("github/request_log.zig");
    _ = @import("native/sync_choice.zig");
    _ = @import("native/sandbox.zig");
    _ = @import("native/net.zig");
    _ = @import("native/dns_probe.zig");
    _ = @import("native/seccomp.zig");
    _ = @import("native/nft.zig");
    _ = @import("native/key_diff.zig");
    _ = @import("native/oci/layer.zig");
    _ = @import("native/oci/landing.zig");
    _ = @import("native/oci/zstd.zig");
    _ = @import("c_alloc.zig");
    _ = @import("tsan_mremap.zig");
    _ = @import("native/oci/libzstd.zig");
    _ = @import("native/oci/zlibng.zig");
    _ = @import("native/oci/registry.zig");
    _ = @import("native/oci/Store.zig");
    _ = @import("native/oci/image.zig");
    _ = @import("native/oci/push.zig");
    _ = @import("native/phases.zig");
    _ = @import("native/services.zig");
    _ = @import("native/health.zig");
    _ = @import("native/memory_stall.zig");
    _ = @import("native/container_options.zig");
    _ = @import("native/devices.zig");
    _ = @import("native/images.zig");
    _ = @import("native/forward.zig");
    _ = @import("native/rootless_net.zig");
    _ = @import("native/publish.zig");
    _ = @import("native/volumes.zig");
    _ = @import("native/docker_action.zig");
    _ = @import("native/dockerfile.zig");
    _ = @import("native/layer_view.zig");
    _ = @import("native/layers.zig");
    _ = @import("native/tool_trees.zig");
    _ = @import("native/hash_files.zig");
    _ = @import("native/actions.zig");
    _ = @import("native/tarball.zig");
    _ = @import("redact.zig");
    _ = @import("yaml.zig");
    _ = @import("action.zig");
    _ = @import("config.zig");
    _ = @import("check.zig");
    _ = @import("env_file.zig");
    _ = @import("admission.zig");
    _ = @import("github/http.zig");
    _ = @import("gitea/state.zig");
    _ = @import("gitea/task.zig");
    _ = @import("gitea/job.zig");
    _ = @import("gitea/client.zig");
    _ = @import("gitea/poller.zig");
    _ = @import("gitea/report.zig");
    _ = @import("gitea/run.zig");
    _ = @import("gitea/reach.zig");
    _ = @import("gitea/cache.zig");
    _ = @import("github/jitconfig.zig");
    _ = @import("github/scaleset.zig");
    _ = @import("github/registration.zig");
    _ = @import("github/auth.zig");
    _ = @import("github/app.zig");
    _ = @import("github/broker.zig");
    _ = @import("github/runservice.zig");
    _ = @import("github/results.zig");
    _ = @import("github/feed.zig");
    _ = @import("json_text.zig");
    _ = @import("live.zig");
    _ = @import("job.zig");
    _ = @import("trust.zig");
    _ = @import("steps.zig");
    _ = @import("loop.zig");
    _ = @import("loop/job.zig");
    _ = @import("loop/exchange.zig");
    _ = @import("loop/job_image.zig");
    _ = @import("loop/upload.zig");
    _ = @import("loop/idle.zig");
    _ = @import("scale.zig");
    _ = @import("cluster.zig");
    _ = @import("logfmt.zig");
    _ = @import("timefmt.zig");
    _ = @import("uuid.zig");
    _ = @import("expr.zig");
    _ = @import("glob.zig");
    _ = @import("context.zig");
    _ = @import("commands.zig");
    _ = @import("regex.zig");
    _ = @import("minisign.zig");
    _ = @import("zig_release.zig");
    _ = @import("token_cmd.zig");
    _ = @import("matcher.zig");
    _ = @import("pg.zig");
    _ = @import("db.zig");
    _ = @import("pgsink.zig");
}

// Test support and the tests in it, which only the test build compiles (`testing/only.zig`). Not in
// a `test` block: a run with a filter leaves out the blocks it does not name, and these files with it.
comptime {
    if (builtin.is_test) {
        _ = @import("testing/alloc_failures.zig");
        _ = @import("testing/dbtest.zig");
        _ = @import("testing/devices.zig");
        _ = @import("testing/dockerfile_oracle.zig");
        _ = @import("testing/fuzz.zig");
        _ = @import("testing/job_oracle.zig");
        _ = @import("testing/key_vectors.zig");
        _ = @import("testing/store_crash.zig");
        _ = @import("testing/store_stress.zig");
        _ = @import("testing/testregistry.zig");
    }
}

const Exit = loop.Exit;

pub fn main(process_init: std.process.Init) !u8 {
    // Every allocation of the runner's, counted (`proc_stats.heap`), for the health and job-end
    // lines: a leak then shows as a heap that grows, not only at exit.
    var init = process_init;
    init.gpa = proc_stats.heap.allocator(heapFor(process_init.gpa, traceFrames(process_init.environ_map)));
    // A leak is reported here, as the process's own allocator reports one after `main` returns.
    defer if (builtin.mode == .safe) {
        _ = traced_heap.deinit();
    };
    const arena = init.arena.allocator();
    const io = init.io;

    var err_buf: [1024]u8 = undefined;
    var err_w: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buf);
    const err = &err_w.interface;
    defer err.flush() catch {};

    const args = try init.minimal.args.toSlice(arena);
    // A native step's sandbox (`native/sandbox.zig`): before anything else, so nothing has
    // started a thread when it makes its namespaces.
    if (args.len == 2 and std.mem.eql(u8, args[1], sandbox.command)) return sandbox.main(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], forward.command)) return forward.main(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], container_exec.command)) return container_exec.main(arena);
    if (args.len == 6 and std.mem.eql(u8, args[1], net.command))
        return net.upMain(arena, args[2], args[3], args[4], args[5]);
    if (args.len == 5 and std.mem.eql(u8, args[1], sandbox.userns_command))
        return sandbox.usernsMain(arena, args[2], args[3], args[4]);
    if (args.len >= 3 and std.mem.eql(u8, args[1], nft.command)) return nft.main(args[2..]);
    if (args.len >= 4 and std.mem.eql(u8, args[1], rootless_net.command)) return rootless_net.main(arena, io, args[2..]);
    if (args.len >= 2 and std.mem.eql(u8, args[1], key_diff.command)) return keyDiff(arena, init, args[2..]);
    if (try printVersionIfAsked(io, args)) return @backingInt(Exit.done);
    // `zig-runner scale`: the poller that starts runner machines when jobs wait for them
    // (`scale.zig`), on the host the machines live on. None of the runner's settings apply.
    if (args.len >= 2 and std.mem.eql(u8, args[1], "scale")) {
        installStopSignals();
        defer net_client.deinit();
        var out_buf: [4096]u8 = undefined;
        var out_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
        defer out_w.interface.flush() catch |e| std.log.debug("scale: stdout: {t}", .{e});
        return scale.main(init, args[2..], &out_w.interface);
    }
    // `zig-runner token` (`token_cmd.zig`): a registration token, made with the runner's credentials.
    if (args.len >= 2 and std.mem.eql(u8, args[1], token_cmd.command)) {
        defer net_client.deinit();
        return tokenMain(init, args, err);
    }
    if (try printProvisionIfAsked(io, args)) return @backingInt(Exit.done);

    if (try readEnvFile(arena, io, init.environ_map, args, err)) |code| return code;
    var cfg = Config.load(init.environ_map, args) catch |e| {
        try logfmt.line(err, .err, "config", "detail={f}", .{logfmt.q(Config.explain(e) orelse @errorName(e))});
        return @backingInt(Exit.config);
    };
    request_log.enabled.store(cfg.log_requests, .monotonic);
    if (metrics.refusal(cfg.metrics_listen, std.os.linux.geteuid())) |why| {
        try logfmt.line(err, .err, "config", "setting=RUNNER_METRICS_LISTEN detail={f}", .{logfmt.q(why)});
        return @backingInt(Exit.config);
    }
    // The host paths jobs may bind are checked once, now: a bad entry is the operator's to fix,
    // never a list quietly narrower or wider than the one they wrote.
    // The list every job is then held to (`Backend.configFor`), never read from the setting again.
    if (cfg.native_host_paths.len > 0) {
        // A rootless runner's job root is the runner's own user on the host, with no idmapping:
        // what it wrote there would be the runner's, and it could change the runner's files.
        if (std.os.linux.geteuid() != 0) {
            try logfmt.line(err, .err, "config", "setting=RUNNER_NATIVE_HOST_PATHS detail={f}", .{logfmt.q(
                "host paths need a root runner (a rootless runner's jobs are its own user on the host); unset it",
            )});
            return @backingInt(Exit.config);
        }
        var refusal: job_steps.Backend.HostPathRefusal = .{};
        cfg.native_host_allowed = job_steps.Backend.hostPathsOf(arena, io, init.environ_map, &cfg, &refusal) catch |e| {
            try logfmt.line(err, .err, "config", "setting=RUNNER_NATIVE_HOST_PATHS entry={f} why={f} err={t}", .{
                logfmt.q(refusal.entry),
                logfmt.q(refusal.why),
                e,
            });
            return @backingInt(Exit.config);
        };
    }

    // `--check` says it on a line of its own (`check.zig`).
    if (!cfg.check) for (std.enums.values(job_steps.hooks.Which)) |which| {
        const path = cfg.hooks.of(which);
        if (path.len == 0) continue;
        const why = try job_steps.hooks.refusal(arena, io, path) orelse continue;
        try logfmt.line(err, .err, "config", "setting={s} path={f} why={f}", .{
            which.setting(), logfmt.q(path), logfmt.q(why),
        });
        return @backingInt(Exit.config);
    };

    var found: devices.Allowed = .{};
    if (try devices.refusedAtStart(arena, io, cfg.native_devices, std.os.linux.geteuid(), &found)) |r| {
        // A driver that is not loaded yet may be soon: a code systemd restarts on.
        const code: Exit = if (r.may_pass) .native else .config;
        try logfmt.line(err, .err, "config", "setting=" ++ devices.setting ++ " entry={f} why={f} exit={d}", .{
            logfmt.q(r.entry), logfmt.q(r.why), @backingInt(code),
        });
        return @backingInt(code);
    }

    // Where logs and run state go: DATABASE_URL / PG* when set, else stdout only.
    const pg_cfg = cfg.pgConfig(arena, init.environ_map) catch |e| {
        try logfmt.line(err, .err, "config", "setting=database err={t}", .{e});
        return @backingInt(Exit.config);
    };
    const secrets = try allSecrets(arena, &cfg, pg_cfg);
    // The ports a job container must never publish on the host (`native/publish.zig`).
    cfg.native_reserved_ports = try native_publish.reservedPorts(arena, if (pg_cfg) |p| p.port else null, &.{
        cfg.docker_socket,
        init.environ_map.get("DOCKER_HOST") orelse "",
    });

    var out_buf: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    var console_lock: sink.StdoutSink.Lock = .{ .io = io, .file = &stdout };
    var console: sink.LogSink = .{
        .stdout = .{
            .writer = &stdout.interface,
            .secrets = secrets,
            .lock = &console_lock,
            .journal = sink.isJournal(init.environ_map.get("JOURNAL_STREAM"), std.Io.File.stdout().handle),
        },
    };
    defer console.close();

    var db_sink: sink.LogSink = undefined;
    var log: *sink.LogSink = &console;
    var store: ?db.Store = null;
    const live = !cfg.dry_run and cfg.exec_job == null and !cfg.db_check and !cfg.check;
    if (pg_cfg) |dbcfg| if (live and cfg.platform == .github) {
        try openDatabase(init, dbcfg, &cfg, &console, secrets, err, &db_sink, &store);
        log = &db_sink;
    } else if (live) try console.say(
        "the database is not used for Gitea and Forgejo jobs: their task ids would collide with " ++
            "GitHub's job ids in a shared store (#520), so their logs go to the console only",
    );
    defer if (store != null) {
        log.close();
        store.?.close();
    };

    const name = try runnerName(arena, io, cfg.name_prefix);

    if (cfg.check) return machineCheck(init, &cfg, &stdout.interface, err);
    if (cfg.db_check) return dbCheck(init, pg_cfg, secrets, &stdout.interface, err);
    if (cfg.exec_job) |path| return execJobFile(init, &cfg, path, log, err);
    if (cfg.dry_run) return dryRun(arena, log, name, &cfg);
    if (cfg.env_file) |path| try warnReadable(io, err, "--env-file", path);
    if (cfg.gh_app) |settings| switch (settings.key) {
        .file => |path| try warnReadable(io, err, "GH_APP_PRIVATE_KEY_FILE", path),
        .pem => {},
    };
    var app_auth: app.Auth = undefined;
    if (cfg.gh_app) |settings| {
        app_auth = startApp(arena, io, settings, cfg.scope, log, err) catch |e| return switch (e) {
            error.AppConfig => @backingInt(Exit.config),
            // Stopped while waiting for GitHub's rate limit to reset (`firstToken`).
            error.AppStopped => @backingInt(Exit.done),
            error.AppRejected => @backingInt(Exit.github),
            else => e,
        };
        cfg.app_auth = &app_auth;
    }
    if (cfg.platform != .github) return giteaMain(init, &cfg, log, err, secrets, name);

    // The network library's client, which every call uses (the live feed included), is made on first
    // use and freed here, once the runners are done (`net_client.zig`).
    defer net_client.deinit();
    var zig_seeds: zig_release.Registry = .{ .io = io, .gpa = init.gpa, .online = true };
    defer zig_seeds.deinit();
    const warm: WarmUp = .{ .arena = arena, .init = init, .cfg = &cfg, .err = err, .zig_seeds = &zig_seeds };
    const stale = switch (try checkThenWarm(runnerOf(init, &cfg, log, err, secrets, name), &cfg, warm)) {
        .exit => |code| return @backingInt(code),
        .stale => |ids| ids,
    };
    installStopSignals();
    // Removed while the runners start, not before: that wait was 60 s every restart that found any.
    var sweep: StaleSweep = .{ .gpa = init.gpa, .io = io, .cfg = &cfg, .log = log };
    sweep.start(stale);
    defer sweep.stop();
    const result = runPool(init, &cfg, log, err, secrets, name, if (store) |*st| st else null);
    // A job's upkeep of the store that its end handed to a thread is let finish: its syncs and the
    // eviction of what a failed one left in doubt without a limit, its collect within one
    // (`collector.drain`). A second signal ends the wait at once. A collect still running then is
    // cut short by ending the process here, which the store survives as it does a crash: returning
    // would tear down the `Io` its thread still uses (a race ThreadSanitizer found in the store's
    // stress workers, which ended the same way).
    collector.drainSync(io);
    if (!collector.drain(io, 5000)) {
        sweep.stop();
        std.process.exit(result catch 1);
    }
    return result;
}

/// What the start downloads before any runner listens, once the platform has taken the
/// credentials (`checkThenWarm`, `gitea_poller.pool`): the native probe, which pulls the default
/// image into an empty store, and the Zig seeds' tarballs (which it waits for only with
/// `RUNNER_PREWARM=before-listen`), about 87 MB together on a new machine.
/// A token the platform refuses then stops the runner before any of it (#799). The pool's own
/// pre-warm (`loop.Warmer`) comes after, as before.
const WarmUp = struct {
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *Config,
    err: *std.Io.Writer,
    /// The caller's, and must outlive the pool.
    zig_seeds: *zig_release.Registry,

    /// The exit code to stop with, or null when the runners may start.
    pub fn run(w: WarmUp) !?Exit {
        if (try refuseUnusableNative(w.arena, w.init.io, w.init, w.cfg, w.err)) |code| return code;
        try resolveZigSeeds(w.arena, w.init, w.cfg, w.zig_seeds);
        return null;
    }
};

/// What a GitHub start does before its pool, or the exit code to stop with instead.
const Started = union(enum) { exit: Exit, stale: []const u64 };

/// A GitHub start, in its order: the credentials first, by the start's own calls to GitHub
/// (`settleRegistrations`), then `warm.run`'s downloads. A list of registrations that GitHub
/// refuses for the credentials stops the runner as a refused registration does, with its message
/// and exit 2, before anything is downloaded (#799). Any other failure to list (the network, the
/// rate limit) does not say the credentials are bad: the start goes on, and the registration
/// meets it again, as before.
fn checkThenWarm(c: loop.Runner, cfg: *Config, warm: anytype) !Started {
    // Registered from a registration token (#899): no credential lists or removes runners, and the
    // runners kept are the slots' own, not stale ones.
    if (cfg.github_registrations) {
        if (try warm.run()) |code| return .{ .exit = code };
        return .{ .stale = &.{} };
    }
    var refusal: jitconfig.Refusal = .{};
    const stale = settleRegistrations(c.arena, c.io, cfg, c.log, &refusal) catch |e| switch (e) {
        error.GithubRejected => {
            try loop.sayRefused(c, e, refusal);
            try c.err.flush();
            return .{ .exit = .github };
        },
        else => return e,
    };
    if (try warm.run()) |code| return .{ .exit = code };
    return .{ .stale = stale };
}

/// The start's downloads (`WarmUp`), counted.
const FakeWarm = struct {
    runs: u32 = 0,

    fn run(w: *FakeWarm) !?Exit {
        w.runs += 1;
        return null;
    }
};

test "a token GitHub refuses stops the start before its downloads, as a refused registration does" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var server: @import("testing/github_testserver.zig").Server = undefined;
    try server.start();
    defer server.stop();
    var url_buf: [64]u8 = undefined;
    var cfg: Config = .{
        .gh_token = "placeholder-token",
        .scope = .{ .repo = .{ .owner = "o", .name = "r" } },
        .name_prefix = "r",
        .github_api = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "")),
    };
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w } };
    var c = loop.testRunner(arena, &log, &w, &cfg);
    c.secrets = &.{"placeholder-token"};

    // 401: exit 2 with the registration's message, and nothing downloaded (#799).
    server.runners_unknown_token = true;
    var warm: FakeWarm = .{};
    const refused = try checkThenWarm(c, &cfg, &warm);
    try std.testing.expect(refused == .exit and refused.exit == .github);
    try std.testing.expectEqual(@as(u8, 2), @backingInt(refused.exit));
    try std.testing.expectEqual(@as(u32, 0), warm.runs);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "error: kind=github_registration " ++
        "err=GithubRejected http=401 message=\"Bad credentials\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "placeholder-token") == null);

    // 403, a token without the permission: the same, with the hint.
    server.runners_unknown_token = false;
    server.runners_refuse = true;
    w.end = 0;
    const forbidden = try checkThenWarm(c, &cfg, &warm);
    try std.testing.expect(forbidden == .exit and forbidden.exit == .github);
    try std.testing.expectEqual(@as(u32, 0), warm.runs);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "kind=github_registration_hint") != null);

    // Credentials GitHub takes: the downloads are made, once, and the runners may start.
    server.runners_refuse = false;
    w.end = 0;
    const ok = try checkThenWarm(c, &cfg, &warm);
    try std.testing.expect(ok == .stale and ok.stale.len == 0);
    try std.testing.expectEqual(@as(u32, 1), warm.runs);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "github_registration") == null);

    // GitHub not answering says nothing of the credentials: the start goes on, as before.
    cfg.github_api = try arena.dupe(u8, server.url(&url_buf, "127.0.0.1", "/unavailable"));
    const unsure = try checkThenWarm(c, &cfg, &warm);
    try std.testing.expect(unsure == .stale);
    try std.testing.expectEqual(@as(u32, 2), warm.runs);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "github_registration") == null);
}

/// The runner every task of the pool starts from.
fn runnerOf(
    init: std.process.Init,
    cfg: *const Config,
    log: *sink.LogSink,
    err: *std.Io.Writer,
    secrets: []const []const u8,
    name: []const u8,
) loop.Runner {
    return .{
        .arena = init.arena.allocator(),
        .gpa = init.gpa,
        .io = init.io,
        .environ = init.environ_map,
        .cfg = cfg,
        .log = log,
        .err = err,
        .secrets = secrets,
        .name = name,
    };
}

/// `--env-file=PATH`: the file's settings put into the environment, over what it had, as systemd
/// gives the service its `EnvironmentFile=` (`env_file.zig`), so that `--check` sees what the
/// service sees. Its values are never written out. The exit code to stop with, or null.
fn readEnvFile(
    arena: std.mem.Allocator,
    io: std.Io,
    environ: *std.process.Environ.Map,
    args: []const [:0]const u8,
    err: *std.Io.Writer,
) !?u8 {
    const path = env_file.path(args, &Config.value_less_flags) catch |e| {
        try logfmt.line(err, .err, "config", "detail={f}", .{logfmt.q(Config.explain(e).?)});
        return @backingInt(Exit.config);
    } orelse return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20)) catch |e| {
        try logfmt.line(err, .err, "config", "setting=--env-file path={f} err={t} detail={f}", .{
            logfmt.q(path),
            e,
            logfmt.q("the env file cannot be read (it holds the service's credentials, so it is " ++
                "usually root's alone: run the check as root)"),
        });
        return @backingInt(Exit.config);
    };
    const parsed = try env_file.parse(arena, text);
    if (parsed.ignored > 0) logfmt.warn("config", "setting=--env-file path={f} ignored={d} detail={f}", .{
        logfmt.q(path),
        parsed.ignored,
        logfmt.q("assignments to names that are not variables' are ignored, as systemd ignores them"),
    });
    try env_file.apply(environ, parsed);
    return null;
}

/// Said once at the start: a file that holds a credential can be read by more than its owner.
fn warnReadable(io: std.Io, err: *std.Io.Writer, setting: []const u8, path: []const u8) !void {
    const mode = env_file.readableByOthers(io, path) orelse return;
    try logfmt.line(err, .warn, "credential_file_readable", "setting={s} path={f} mode={o:0>4} detail={f}", .{
        setting,
        logfmt.q(path),
        mode,
        logfmt.q("it holds a credential other users can read: chmod 600 it"),
    });
}

/// `zig-runner token` (`token_cmd.zig`, #949): a registration token for the scope, made with the
/// runner's settings (the environment, or `--env-file`), alone on stdout, or set in the env file
/// `--write` names. The token is in no line of stderr.
fn tokenMain(init: std.process.Init, args: []const [:0]const u8, err: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var out_buf: [1024]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
    const out = &out_w.interface;
    defer out.flush() catch |e| std.log.debug("token: stdout: {t}", .{e});
    const opts = token_cmd.parseArgs(args[2..]) catch |e| {
        try logfmt.line(err, .err, "token", "err={t} detail={f}", .{ e, logfmt.q("see zig-runner token --help") });
        return @backingInt(Exit.config);
    };
    if (opts.help) {
        try out.writeAll(token_cmd.usage);
        return @backingInt(Exit.done);
    }
    // As the runner reads it: `args[1..]`, the command's name taking the program's place.
    if (try readEnvFile(arena, io, init.environ_map, args[1..], err)) |code| return code;
    const github = std.mem.eql(u8, init.environ_map.get("RUNNER_PLATFORM") orelse "github", "github");
    if (github) if (opts.scope) |s| try init.environ_map.put("GH_SCOPE", token_cmd.githubScope(s));
    var cfg = Config.load(init.environ_map, &.{"zig-runner"}) catch |e| {
        try logfmt.line(err, .err, "config", "detail={f}", .{logfmt.q(Config.explain(e) orelse @errorName(e))});
        return @backingInt(Exit.config);
    };
    var failure: token_cmd.Failure = .{};
    const minted = if (cfg.platform == .github) blk: {
        if (opts.write != null) {
            try logfmt.line(err, .err, "token", "setting=--write detail={f}", .{logfmt.q(
                "the GitHub runner registers its runners with GH_TOKEN or the App and reads no " ++
                    "registration token: leave out --write, and the token is printed",
            )});
            return @backingInt(Exit.config);
        }
        var auth: app.Auth = undefined;
        if (cfg.gh_app) |settings| {
            auth = app.Auth.init(arena, io, settings, cfg.scope) catch |e| {
                try logfmt.line(err, .err, "config", "setting=GH_APP_PRIVATE_KEY err={t}", .{e});
                return @backingInt(Exit.config);
            };
            cfg.app_auth = &auth;
        }
        break :blk token_cmd.mintGithub(arena, io, &cfg, &failure);
    } else blk: {
        const scope = opts.scope orelse if (cfg.gitea_scope.len > 0) cfg.gitea_scope else cfg.forgejo_job_pick;
        if (!Config.validForgejoJobPick(scope)) {
            try logfmt.line(err, .err, "token", "setting=--scope value={f} detail={f}", .{ logfmt.q(scope), logfmt.q(
                "--scope names where the token registers runners: repo:<owner>/<name>, org:<name>, user or admin",
            ) });
            return @backingInt(Exit.config);
        }
        if (cfg.gitea_api_token.len == 0) {
            try logfmt.line(err, .err, "token", "missing=RUNNER_GITEA_API_TOKEN detail={f}", .{logfmt.q(
                "an access token of an owner or admin of the scope makes the registration token " ++
                    "(docs/GITEA.md, \"Making a registration token\")",
            )});
            return @backingInt(Exit.config);
        }
        break :blk token_cmd.mintForge(arena, io, &cfg, scope, &failure);
    };
    const t = minted catch |e| {
        try logfmt.line(err, .err, "token", "err={t} http={d} message={f}", .{
            e, @backingInt(failure.status), logfmt.q(failure.message),
        });
        return @backingInt(Exit.github);
    };
    if (opts.write) |path| {
        token_cmd.writeEnvFile(arena, io, path, token_cmd.forge_setting, t.token) catch |e| {
            try logfmt.line(err, .err, "token", "setting=--write path={f} err={t} detail={f}", .{
                logfmt.q(path), e,
                logfmt.q(switch (e) {
                    error.NotSimple, error.Unchanged => "the file's " ++ token_cmd.forge_setting ++
                        " line goes on past its line (a backslash or a quote): set it by hand, or leave out --write",
                    else => "the env file cannot be written",
                }),
            });
            return @backingInt(Exit.config);
        };
        try err.print("zig-runner token: {s} set in {s}\n", .{ token_cmd.forge_setting, path });
        return @backingInt(Exit.done);
    }
    try out.print("{s}\n", .{t.token});
    if (t.expires_at.len > 0) try err.print("zig-runner token: expires at {s}\n", .{t.expires_at});
    return @backingInt(Exit.done);
}

/// `--check` (`check.zig`): its lines on stdout; an error of the check's own exits
/// `Exit.internal`, apart from a machine that is not ready (`Exit.native`).
fn machineCheck(init: std.process.Init, cfg: *const Config, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    return check.run(arena, init.io, init.gpa, init.environ_map, cfg, out) catch |e| {
        out.flush() catch |fe| std.log.debug("check: stdout: {t}", .{fe});
        try logfmt.line(err, .err, "check_failed", "err={t}", .{e});
        return @backingInt(Exit.internal);
    };
}

/// A job native cannot run fails, so a machine that cannot run native steps would fail every job: found now, before
/// registering, not per job. The exit code to stop with, or null.
fn refuseUnusableNative(
    arena: std.mem.Allocator,
    io: std.Io,
    init: std.process.Init,
    cfg: *const Config,
    err: *std.Io.Writer,
) !?Exit {
    const native = job_steps.Backend.configFor(arena, io, init.environ_map, cfg, true) catch |e| {
        try logfmt.line(err, .err, "config", "detail=\"the native backend is not configured\" err={t}", .{e});
        return .config;
    };
    if (try nativeRefusal(arena, io, init.gpa, native, job_steps.Backend.reprobe, .{})) |why| {
        // May pass later (nftables busy, no network yet for the image): a code systemd and
        // compose restart on, after the retries.
        try logfmt.line(err, .err, "native_unusable", "why={f} exit={d} " ++
            "effect=\"systemd restarts the runner, which refuses again until the machine can\"", .{
            logfmt.q(why), @backingInt(Exit.native),
        });
        return .native;
    }
    return null;
}

/// The Zig seeds' tarballs are checked once, outside any job (`zig_release.zig`), and what was
/// verified is kept in the state directory for the next start (`zig_release.kept_file`); the tool
/// caches' Zig versions join them as `repo` jobs find them. One not verified yet does not hold the
/// start, unless the runner is to be warm before it listens. `zig_seeds` is the caller's, made for
/// this process, and must outlive the pool.
fn resolveZigSeeds(
    arena: std.mem.Allocator,
    init: std.process.Init,
    cfg: *Config,
    zig_seeds: *zig_release.Registry,
) !void {
    if (cfg.zig_seed) |*s| {
        cfg.zig_seeds = s[0..1];
    } else if (cfg.package_caches) {
        const state_dir = try cfg.stateDir(arena, init.environ_map);
        const r = if (cfg.prewarm and cfg.prewarm_before_listen)
            try zig_seeds.configuredNow(arena, cfg.zig_seed_versions, state_dir)
        else
            try zig_seeds.configured(arena, cfg.zig_seed_versions, state_dir);
        cfg.zig_seeds = r.seeds;
        cfg.zig_seeds_unverified = r.unverified;
        cfg.zig_seed_registry = zig_seeds;
    }
}

/// A Gitea or Forgejo pool (`gitea/poller.zig`): none of the GitHub set-up above applies (App,
/// registrations to settle, stale sweep, database). The native and Zig seed checks (`WarmUp`, run
/// by the pool once the instance took the runner's registration), the HTTP client and the end's
/// wait for the native store's upkeep are the jobs' own, as GitHub's.
fn giteaMain(
    init: std.process.Init,
    cfg: *Config,
    log: *sink.LogSink,
    err: *std.Io.Writer,
    secrets: []const []const u8,
    name: []const u8,
) !u8 {
    const arena = init.arena.allocator();
    // The network library's process-wide client (the instance's calls go through it), freed once
    // the runners are done.
    defer net_client.deinit();
    var zig_seeds: zig_release.Registry = .{ .io = init.io, .gpa = init.gpa, .online = true };
    defer zig_seeds.deinit();
    const warm: WarmUp = .{ .arena = arena, .init = init, .cfg = cfg, .err = err, .zig_seeds = &zig_seeds };
    // The instances this process let its jobs reach are forgotten by the others' rules.
    defer net.forget();
    installStopSignals();
    // The last job out's tool-cache walks, on threads of their own, end before the process does.
    defer tool_trees.process_idle_walks.stopAll(init.io);
    const result = gitea_poller.pool(runnerOf(init, cfg, log, err, secrets, name), cfg.runners, warm);
    // As after a GitHub pool: a job's upkeep of the store that its end handed to a thread is let
    // finish before the process ends.
    collector.drainSync(init.io);
    const code: u8 = @backingInt(try result);
    if (!collector.drain(init.io, 5000)) std.process.exit(code);
    return code;
}

/// How `nativeRefusal` retries: a failure may be transient (nftables busy, a module not loaded,
/// the network or registry not up for the default image), so it is tried again after a pause
/// that doubles, `attempts` times in all (about 75 s with the defaults).
const Retry = struct { attempts: u32 = 5, first_wait_ms: u32 = 5000 };

/// Why a runner cannot start: the native backend's probe (`Backend.reprobe`, passed as `probe`)
/// found the machine unable to run native steps on each of the attempts. Null when an attempt
/// passed. (`Backend.usable` remembers a failure for five minutes, so the same answer
/// would burn every job in that time.)
fn nativeRefusal(
    arena: std.mem.Allocator,
    io: std.Io,
    gpa: std.mem.Allocator,
    native: ?job_steps.Backend.Config,
    probe: anytype,
    retry: Retry,
) error{Canceled}!?[]const u8 {
    const n = native orelse return "the native backend is not configured";
    var why: ?[]const u8 = null;
    var wait_ms = retry.first_wait_ms;
    var attempt: u32 = 0;
    while (attempt < retry.attempts) : (attempt += 1) {
        why = try probe(arena, io, gpa, n) orelse return null;
        if (loop.stopRequested() or attempt + 1 == retry.attempts) break;
        logfmt.warn("native_not_usable", "why={f} retry_ms={d}", .{ logfmt.q(why.?), wait_ms });
        io.sleep(.fromMilliseconds(wait_ms), .awake) catch break;
        wait_ms *|= 2;
    }
    return why;
}

test "a runner refuses to start when the native probe fails" {
    const stub = struct {
        var calls: u32 = 0;
        var fail_first: u32 = 100;
        fn probe(_: std.mem.Allocator, _: std.Io, _: std.mem.Allocator, _: job_steps.Backend.Config) error{Canceled}!?[]const u8 {
            calls += 1;
            if (calls > fail_first) return null;
            return "nftables is busy";
        }
    };
    const arena = std.testing.allocator;
    const io = std.testing.io;
    const native: job_steps.Backend.Config = .{};
    // Every runner is native: the probe's reason is the refusal.
    const retry: Retry = .{ .attempts = 3, .first_wait_ms = 0 };
    const why = (try nativeRefusal(arena, io, arena, native, stub.probe, retry)).?;
    try std.testing.expectEqualStrings("nftables is busy", why);
    // Tried again before giving up, since a failure may pass.
    try std.testing.expectEqual(@as(u32, 3), stub.calls);
    // And a failure that passes on the way lets the runner start.
    stub.calls = 0;
    stub.fail_first = 2;
    try std.testing.expect(try nativeRefusal(arena, io, arena, native, stub.probe, retry) == null);
    try std.testing.expectEqual(@as(u32, 3), stub.calls);
}

/// The GitHub App's installation tokens, with the first one minted now: a key GitHub does not
/// take, or an App not installed on GH_SCOPE, is said once at startup, not as a registration
/// failure later. Neither the key nor the token is ever written out.
fn startApp(
    arena: std.mem.Allocator,
    io: std.Io,
    settings: @import("config.zig").GhApp,
    scope: @import("config.zig").Scope,
    log: *sink.LogSink,
    err: *std.Io.Writer,
) !app.Auth {
    var a = app.Auth.init(arena, io, settings, scope) catch |e| {
        switch (settings.key) {
            .file => |path| try logfmt.line(err, .err, "config", "setting=GH_APP_PRIVATE_KEY_FILE path={f} err={t}", .{
                logfmt.q(path), e,
            }),
            .pem => try logfmt.line(err, .err, "config", "setting=GH_APP_PRIVATE_KEY err={t}", .{e}),
        }
        return error.AppConfig;
    };
    var refusal: jitconfig.Refusal = .{};
    _ = firstToken(&a, arena, io, &refusal, &app_start_delays_ms, std.math.maxInt(i64)) catch |e| {
        // Stopped while GitHub's rate limit was waited out: nothing to fix, nothing to say.
        if (e == error.RateLimited) return error.AppStopped;
        try logfmt.line(err, .err, "github_app", "app={f} err={t} http={d} message={f}", .{
            logfmt.q(settings.id), e, @backingInt(refusal.status), logfmt.q(refusal.message),
        });
        try logfmt.line(err, .err, "github_app_hint", "hint={f}", .{logfmt.q(
            if (appTransient(e, refusal.status))
                "GitHub could not be reached, or did not answer, through every retry: " ++
                    "check the machine's DNS and network; the App's settings were not tried."
            else
                "The App must be installed on GH_SCOPE with \"Administration: read " ++
                    "and write\" (a repository) or \"Self-hosted runners: read and write\" (an " ++
                    "organization).",
        )});
        return error.AppRejected;
    };
    try log.say(try std.fmt.allocPrint(
        arena,
        "GitHub App {s}: installation {d}, token refreshed 5 minutes before it expires",
        .{ settings.id, a.installation_id.? },
    ));
    return a;
}

/// The waits between tries of the first App token: 31 s in all. A resolver or network that is
/// back within that does not stop the runner at its start (a hosted VM's one lookup of
/// api.github.com failed, 2026-11-19, and the runner exited before its first job).
const app_start_delays_ms = [_]u32{ 1000, 2000, 4000, 8000, 16000 };

/// Whether the App's token may come on another try: the name server, the connection, or GitHub
/// answering 5xx or 429. A refusal (4xx) or a bad key is said at once.
fn appTransient(e: anyerror, status: std.http.Status) bool {
    if (e == error.AppRejected) return results.transientStatus(status);
    return results.transientError(e);
}

/// `auth.token`, tried again after each of `delays_ms` while it fails transiently and no stop
/// signal came; each retry is a `github_app_retry` warning. GitHub's rate limit, spent, is waited
/// out (at most `limit_max_ms` a time) and asked again until a stop, without using up a delay:
/// the App's settings are not at fault. A stop during that wait is `error.RateLimited`.
fn firstToken(
    auth: anytype,
    arena: std.mem.Allocator,
    io: std.Io,
    refusal: *jitconfig.Refusal,
    delays_ms: []const u32,
    limit_max_ms: i64,
) ![]const u8 {
    var attempt: usize = 0;
    while (true) {
        refusal.* = .{};
        if (auth.token(arena, io, refusal)) |t| return t else |e| {
            if (e == error.RateLimited) {
                const ms = @min(refusal.limit_ms.?, limit_max_ms);
                const until_ms = std.Io.Clock.real.now(io).toMilliseconds() +| ms;
                logfmt.warn("github_rate_limited", "what=app_token http={d} until={f} wait_s={d} " ++
                    "message={f} action={f}", .{
                    @backingInt(refusal.status),
                    logfmt.q(timefmt.isoTime(arena, until_ms) catch "?"),
                    @divTrunc(ms + std.time.ms_per_s - 1, std.time.ms_per_s),
                    logfmt.q(refusal.message),
                    logfmt.q("GitHub's API rate limit is spent: the runner waits for it to reset, " ++
                        "then asks again"),
                });
                loop.sleepOrStop(io, std.math.lossyCast(u32, ms)) catch return e;
                if (loop.stopRequested()) return e;
                continue;
            }
            if (!appTransient(e, refusal.status) or attempt == delays_ms.len or loop.stopRequested())
                return e;
            logfmt.warn("github_app_retry", "err={t} http={d} try={d} retry_ms={d}", .{
                e, @backingInt(refusal.status), attempt + 1, delays_ms[attempt],
            });
            io.sleep(.fromMilliseconds(delays_ms[attempt]), .awake) catch return e;
            attempt += 1;
        }
    }
}

test "the first App token is tried again on a network failure, not on a refusal" {
    const Stub = struct {
        calls: u32 = 0,
        fail_first: u32,
        fail_with: anyerror,
        fail_status: std.http.Status = .ok,
        fn token(s: *@This(), _: std.mem.Allocator, _: std.Io, refusal: *jitconfig.Refusal) ![]const u8 {
            s.calls += 1;
            if (s.calls > s.fail_first) return "tok";
            refusal.status = s.fail_status;
            if (s.fail_with == error.RateLimited) refusal.limit_ms = 3_600_000;
            return s.fail_with;
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const delays = [_]u32{ 0, 0, 0 };
    var refusal: jitconfig.Refusal = .{};

    // A lookup that fails twice, then passes: the runner starts.
    var dns: Stub = .{ .fail_first = 2, .fail_with = error.DnsFailed };
    try std.testing.expectEqualStrings("tok", try firstToken(&dns, arena, io, &refusal, &delays, 0));
    try std.testing.expectEqual(@as(u32, 3), dns.calls);

    // GitHub busy (503) past every retry: one try and one per delay, then the error.
    var busy: Stub = .{ .fail_first = 100, .fail_with = error.AppRejected, .fail_status = .service_unavailable };
    try std.testing.expectError(error.AppRejected, firstToken(&busy, arena, io, &refusal, &delays, 0));
    try std.testing.expectEqual(@as(u32, 4), busy.calls);
    try std.testing.expect(appTransient(error.AppRejected, refusal.status));

    // Not installed (404): said at once, and the installation hint is the one given.
    var refused: Stub = .{ .fail_first = 100, .fail_with = error.AppRejected, .fail_status = .not_found };
    try std.testing.expectError(error.AppRejected, firstToken(&refused, arena, io, &refusal, &delays, 0));
    try std.testing.expectEqual(@as(u32, 1), refused.calls);
    try std.testing.expect(!appTransient(error.AppRejected, refusal.status));

    // A bad key is not the network's.
    try std.testing.expect(!appTransient(error.BadKey, .ok));

    // GitHub's rate limit, more times than there are delays: waited out (shortened here), not a
    // reason to stop the runner, and no hint about the App's installation.
    var limited: Stub = .{ .fail_first = 5, .fail_with = error.RateLimited, .fail_status = .forbidden };
    try std.testing.expectEqualStrings("tok", try firstToken(&limited, arena, io, &refusal, &delays, 0));
    try std.testing.expectEqual(@as(u32, 6), limited.calls);

    // A stop during that wait, a full hour of it: ends it, with the rate limit as the error.
    loop.stop_signals.store(1, .release);
    defer loop.stop_signals.store(0, .release);
    var stopped: Stub = .{ .fail_first = 100, .fail_with = error.RateLimited, .fail_status = .forbidden };
    try std.testing.expectError(error.RateLimited, firstToken(&stopped, arena, io, &refusal, &delays, std.math.maxInt(i64)));
    try std.testing.expectEqual(@as(u32, 1), stopped.calls);
}

/// The runners, until a stop signal: `cfg.runners` of them in one process (see `loop.pool`).
fn runPool(
    init: std.process.Init,
    cfg: *const Config,
    log: *sink.LogSink,
    err: *std.Io.Writer,
    secrets: []const []const u8,
    name: []const u8,
    store: ?*db.Store,
) !u8 {
    // The last job out's tool-cache walks, on threads of their own, end before the process does.
    defer tool_trees.process_idle_walks.stopAll(init.io);
    var c = runnerOf(init, cfg, log, err, secrets, name);
    c.store = store;
    return @backingInt(try loop.pool(c, cfg.runners));
}

/// `--version`, answered before the configuration is read, so that asking which binary this is
/// never needs a token: the question is usually asked of a machine whose behaviour is a surprise,
/// where every other answer is in doubt. True when it was asked and answered.
fn printVersionIfAsked(io: std.Io, args: []const [:0]const u8) !bool {
    for (args[1..]) |arg| if (std.mem.eql(u8, arg, "--version")) {
        var out_buf: [256]u8 = undefined;
        var w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
        try w.interface.print(
            "zig-runner {s} (runner protocol {s})\n",
            .{ build_version.string, broker.version },
        );
        try w.interface.flush();
        return true;
    };
    return false;
}

/// `key-diff <key-a> <key-b>`: the components of two native step keys side by side
/// (`key_diff.run`), from the store `RUNNER_NATIVE_STORE` names, or the default one. Answered
/// before the configuration is read, as `--version` is: it reads the store and needs no token.
fn keyDiff(arena: std.mem.Allocator, init: std.process.Init, args: []const [:0]const u8) !u8 {
    var out_buf: [4096]u8 = undefined;
    var out_w: std.Io.File.Writer = .initStreaming(.stdout(), init.io, &out_buf);
    var err_buf: [1024]u8 = undefined;
    var err_w: std.Io.File.Writer = .initStreaming(.stderr(), init.io, &err_buf);
    const root = try Config.defaultNativeStore(arena, init.environ_map);
    const list = try arena.alloc([]const u8, args.len);
    for (args, list) |a, *l| l.* = a;
    const code = try key_diff.run(arena, init.io, list, root, &out_w.interface, &err_w.interface);
    try out_w.interface.flush();
    try err_w.interface.flush();
    return code;
}

/// `--provision-script`: the shell script `ubuntu:24.04` is provisioned with when steps run as the
/// runner user (`set_up.provisionScript`), for making the native backend's rootfs
/// (docs/native-backend.md, "The rootfs"; .github/scripts/e2e.sh); `--provision-script=VARIANT` is
/// another release's or user's (`26.04-root`). `--provisioned-image=VARIANT` prints the image
/// the pre-provisioned image is built on and its fingerprint (`provisioned.describe`), for the
/// workflow that builds and tags it. Answered, as `--version`, before the configuration is read.
fn printProvisionIfAsked(io: std.Io, args: []const [:0]const u8) !bool {
    for (args[1..]) |arg| {
        const script = std.mem.eql(u8, arg, "--provision-script") or
            std.mem.startsWith(u8, arg, "--provision-script=");
        const image = std.mem.startsWith(u8, arg, "--provisioned-image=");
        if (!script and !image) continue;
        const variant = std.meta.stringToEnum(
            provisioned.Variant,
            if (std.mem.indexOfScalar(u8, arg, '=')) |at| arg[at + 1 ..] else "24.04-runner",
        ) orelse {
            logfmt.err("bad_argument", "arg={f} expected=24.04-root|24.04-runner|26.04-root|26.04-runner", .{logfmt.q(arg)});
            return error.InvalidArgument;
        };
        var out_buf: [256]u8 = undefined;
        var w: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buf);
        if (script) try w.interface.print("{s}\n", .{variant.script()}) else try provisioned.describe(&w.interface, variant);
        try w.interface.flush();
        return true;
    }
    return false;
}

/// Everything that must never appear in output: the configuration's secrets, and the database
/// password when there is one.
fn allSecrets(
    arena: std.mem.Allocator,
    cfg: *const Config,
    pg_cfg: ?pg.Config,
) ![]const []const u8 {
    var secret_buf: [Config.secrets_max][]const u8 = undefined;
    var list: std.ArrayList([]const u8) = .empty;
    try list.appendSlice(arena, cfg.secrets(&secret_buf));
    if (pg_cfg) |p| if (p.password.len > 0) try list.append(arena, p.password);
    return list.items;
}

/// The database, for logs and run state. Dialled once here so a wrong password or a stopped
/// database is in the journal at startup rather than at the first job — but never fatal. The
/// database holds logs and run state, both of which the runner is documented to treat as a logging
/// concern and never as a job failure (SPEC §5.1); refusing to start made an optional subsystem
/// able to take CI down, and with systemd's restart policy it crash-looped with jobs queued behind
/// it. The store and the log sink both dial again as work arrives, so this recovers on its own.
/// `db_sink` and `store` are the caller's, because the caller's `log` points at the sink.
fn openDatabase(
    init: std.process.Init,
    dbcfg: pg.Config,
    cfg: *const Config,
    console: *sink.LogSink,
    secrets: []const []const u8,
    err: *std.Io.Writer,
    db_sink: *sink.LogSink,
    store: *?db.Store,
) !void {
    const io = init.io;
    store.* = db.Store.open(init.gpa, io, dbcfg, null) catch |e| lazy: {
        var e_buf: [128]u8 = undefined;
        var e_w: std.Io.Writer = .fixed(&e_buf);
        redact.write(&e_w, @errorName(e), secrets) catch {};
        try logfmt.line(err, .warn, "database_unavailable", "err={f} action=console_logging_and_retry", .{logfmt.q(e_w.buffered())});
        // Flushed here, not left to the `defer`: this is the first message the runner writes
        // that is followed by the process *continuing*, and without the flush it sat in the
        // buffer for the life of the pool. A warning nobody can read is the silent failure the
        // probe exists to prevent (checked on the Pi: the line was missing from the journal).
        try err.flush();
        break :lazy .init(init.gpa, io, dbcfg, null);
    };
    db_sink.* = .{ .postgres = .{
        .gpa = init.gpa,
        .io = io,
        .cfg = dbcfg,
        .inner = console,
        .secrets = secrets,
        .flush_lines = cfg.log_flush_lines,
        .flush_ms = cfg.log_flush_ms,
    } };
    try db_sink.postgres.startFlusher();
    // Rows are written in the background from here on: neither a slow database nor one that has
    // stopped answering holds up a job (`Store.writer`).
    try store.*.?.startWriter();
}

/// The registration name: the configured prefix and a random suffix, new for every process.
fn runnerName(arena: std.mem.Allocator, io: std.Io, prefix: []const u8) ![]const u8 {
    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    return std.fmt.allocPrint(arena, "{s}-{x}", .{ prefix, suffix });
}

/// Before registering: the repository's current name if it moved (GitHub's redirects for the old
/// name cannot carry a registration). Returns the registrations a stopped runner could not remove
/// (see `jitconfig.staleRegistrations`), for `StaleSweep` to remove while the runners start.
/// GitHub refusing the list for the credentials (`jitconfig.refusesCredentials`) is
/// `error.GithubRejected`, with why in `refusal`.
fn settleRegistrations(
    arena: std.mem.Allocator,
    io: std.Io,
    cfg: *Config,
    log: *sink.LogSink,
    refusal: *jitconfig.Refusal,
) ![]const u64 {
    if (jitconfig.movedRepo(arena, io, cfg)) |now| {
        const was = cfg.scope.repo;
        try log.say(try std.fmt.allocPrint(
            arena,
            "GH_SCOPE {s}/{s} moved to {s}/{s}: registering there (set GH_SCOPE to it)",
            .{ was.owner, was.name, now.repo.owner, now.repo.name },
        ));
        cfg.scope = now;
    }
    const candidates = jitconfig.staleRegistrations(arena, io, cfg, refusal) catch |e| {
        if (e == error.GithubRejected and jitconfig.refusesCredentials(refusal.status)) return e;
        return &.{};
    };
    if (candidates.len > 0) try log.say(try std.fmt.allocPrint(
        arena,
        "{d} offline registration(s) named {s}-* look left behind; removing those still offline " ++
            "in {d} s",
        .{ candidates.len, cfg.name_prefix, jitconfig.stale_confirm_seconds },
    ));
    return candidates;
}

/// Removes the registrations `settleRegistrations` found, those still offline once
/// `stale_confirm_seconds` have passed, while the runners start. It only removes ids from that
/// list, and the runners' own registrations are made after it, so it never touches theirs.
const StaleSweep = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: *const Config,
    log: *sink.LogSink,
    /// Its own: the process's arena is not for use from another task.
    arena: std.heap.ArenaAllocator = undefined,
    candidates: []const u64 = &.{},
    task: ?std.Io.Future(void) = null,

    fn start(s: *StaleSweep, candidates: []const u64) void {
        if (candidates.len == 0) return;
        s.arena = .init(s.gpa);
        s.candidates = s.arena.allocator().dupe(u64, candidates) catch return s.arena.deinit();
        s.task = s.io.concurrent(run, .{s}) catch {
            s.arena.deinit();
            return;
        };
    }

    /// A stop before the wait is over leaves them for the next start.
    fn stop(s: *StaleSweep) void {
        if (s.task) |*t| {
            t.cancel(s.io);
            s.arena.deinit();
        }
    }

    fn run(s: *StaleSweep) void {
        s.io.sleep(.fromSeconds(jitconfig.stale_confirm_seconds), .awake) catch return;
        const arena = s.arena.allocator();
        const removed = jitconfig.removeStillStale(arena, s.io, s.cfg, s.candidates);
        const line = std.fmt.allocPrint(
            arena,
            "removed {d} stale registration(s) named {s}-*, which a stopped runner left behind",
            .{ removed, s.cfg.name_prefix },
        ) catch return;
        s.log.say(line) catch {};
    }
};

/// `--dry-run`: the configuration was valid; say what would have been registered, and stop. With
/// `RUNNER_SCALE_SET`, the scale set the pool would listen as instead (`loop.Listener`).
fn dryRun(arena: std.mem.Allocator, log: *sink.LogSink, name: []const u8, cfg: *const Config) !u8 {
    try log.say(try dryRunLine(arena, name, cfg));
    return @backingInt(Exit.done);
}

fn dryRunLine(arena: std.mem.Allocator, name: []const u8, cfg: *const Config) ![]const u8 {
    if (cfg.github_registrations) return std.fmt.allocPrint(
        arena,
        "dry run: would run {d} runners registered from a registration token, with labels '{s}' " ++
            "(each slot's kept one, else one registered with RUNNER_GITHUB_REGISTRATION_TOKEN{s})",
        .{ cfg.runners, cfg.labels, if (cfg.github_registration_token.len == 0) ", not set" else "" },
    );
    if (cfg.scale_set.len == 0) return std.fmt.allocPrint(
        arena,
        "dry run: would register runner '{s}' with labels '{s}'",
        .{ name, cfg.labels },
    );
    return std.fmt.allocPrint(
        arena,
        "dry run: would listen as runner scale set '{s}' (runner group {d}, labels '{s}') for " ++
            "{d} runners, each job decided on by the memory gate before it is acquired",
        .{ cfg.scale_set, cfg.runner_group_id, cfg.labels, cfg.runners },
    );
}

/// SIGTERM / SIGINT stop the runners gracefully (see `loop.stop_signals`); a second one exits.
/// Installed with the kernel's rt_sigaction, not libc's `sigaction`: under ThreadSanitizer libc's
/// is TSan's, whose handler holds an asynchronous signal until the thread it landed on makes its
/// next call TSan intercepts. The kernel gives a process's signal to its main thread, which waits
/// on a raw futex until the pool ends and makes none, so a TSan-built runner never stopped (#628).
fn installStopSignals() void {
    const act: std.os.linux.Sigaction = .{
        .handler = .{ .handler = onStopSignal },
        .mask = std.os.linux.sigemptyset(),
        .flags = std.os.linux.SA.RESTART,
    };
    _ = std.os.linux.sigaction(.TERM, &act, null);
    _ = std.os.linux.sigaction(.INT, &act, null);
}

/// The first signal asks the runners to stop; a second exits at once, with the shell's code for a
/// process ended by SIGINT (128 + 2). Only what is safe in a handler TSan does not know of: a
/// relaxed add (TSan's stronger orders take a lock the interrupted thread may hold) and the
/// exit_group system call, not libc's `exit` and its atexit handlers.
fn onStopSignal(_: std.os.linux.SIG) callconv(.c) void {
    if (loop.stop_signals.fetchAdd(1, .monotonic) >= 1) std.os.linux.exit_group(130);
}

test "a SIGTERM stops the runners while the thread it lands on waits on a raw futex, under ThreadSanitizer too (#628)" {
    const linux = std.os.linux;
    const io = std.testing.io;
    var old_term: linux.Sigaction = undefined;
    var old_int: linux.Sigaction = undefined;
    _ = linux.sigaction(.TERM, null, &old_term);
    _ = linux.sigaction(.INT, null, &old_int);
    defer _ = linux.sigaction(.TERM, &old_term, null);
    defer _ = linux.sigaction(.INT, &old_int, null);
    loop.stop_signals.store(0, .release);
    defer loop.stop_signals.store(0, .release);
    installStopSignals();

    const T = struct {
        done: std.atomic.Value(u32) = .init(0),
        /// Whether the runner's wait ended for a stop, read there: a signal TSan held would run
        /// once the main thread wakes, too late.
        stopped: bool = false,
        /// As a runner waits for a job: `sleepOrStop`'s steps, which end at a stop; then it wakes
        /// the main thread, as the pool's end does. 60 s at most, so that a signal never handled
        /// fails the test rather than hang it.
        fn runner(t: *@This()) void {
            loop.sleepOrStop(io, 60_000) catch {};
            t.stopped = loop.stopRequested();
            t.done.store(1, .release);
            _ = linux.futex_3arg(&t.done.raw, .{ .cmd = .WAKE, .private = true }, 1);
        }
        /// The signal from outside the main thread, as systemd's, once that thread waits in the
        /// futex call (its `syscall` file starts with the call's number), where the kernel gives
        /// it the signal. The raw kill: TSan's would mark the signal the sender's own.
        fn sender() void {
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/proc/self/task/{d}/syscall", .{linux.getpid()}) catch return;
            var want_buf: [16]u8 = undefined;
            const want = std.fmt.bufPrint(&want_buf, "{d} ", .{@backingInt(linux.SYS.futex)}) catch return;
            var tries: u32 = 0;
            while (tries < 1000) : (tries += 1) {
                var buf: [256]u8 = undefined;
                const text = std.Io.Dir.cwd().readFile(io, path, &buf) catch break;
                if (std.mem.startsWith(u8, text, want)) break;
                io.sleep(.fromMilliseconds(10), .awake) catch break;
            }
            _ = linux.kill(linux.getpid(), .TERM);
        }
    };
    var t: T = .{};
    const runner = try std.Thread.spawn(.{}, T.runner, .{&t});
    const sender = try std.Thread.spawn(.{}, T.sender, .{});
    // As `main` waits for the pool: on a raw futex, in no call TSan intercepts.
    while (t.done.load(.acquire) == 0) _ = linux.futex_4arg(&t.done.raw, .{ .cmd = .WAIT, .private = true }, 0, null);
    sender.join();
    runner.join();

    // The handler ran, once, while the main thread waited: the runner stopped for the signal, not
    // at the end of its wait.
    try std.testing.expect(t.stopped);
    try std.testing.expectEqual(@as(u32, 1), loop.stop_signals.load(.acquire));
}

/// `--exec-job`, a dev helper: runs a saved acquirejob response through the native backend.
fn execJobFile(
    init: std.process.Init,
    cfg: *const Config,
    path: []const u8,
    log: *sink.LogSink,
    err: *std.Io.Writer,
) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const json = std.Io.Dir.cwd().readFileAlloc(
        io,
        path,
        arena,
        .limited(16 * 1024 * 1024),
    ) catch |e| {
        try err.print("cannot read {s}: {s}\n", .{ path, @errorName(e) });
        return @backingInt(Exit.config);
    };
    const job = job_mod.parse(arena, json) catch |e| {
        try err.print("cannot parse job: {s}\n", .{@errorName(e)});
        return @backingInt(Exit.config);
    };
    log.setSecrets(try @import("redact.zig").expand(arena, job.secrets));
    // A native job's last-out walk of the tool cache runs on a thread: ended before this returns.
    defer tool_trees.process_idle_walks.stopAll(io);
    const res = try job_steps.run(arena, io, .{
        .image = if (cfg.image.len > 0) cfg.image else job_steps.default_image,
        .js_runtime = cfg.js_runtime,
        .gpa = init.gpa,
        .package_caches = cfg.package_caches,
        .tool_trees = cfg.tool_trees,
        .uv_env_in_cache = cfg.uv_env_in_cache,
        .zig_local_cache = cfg.zig_local_cache,
        .zig_local_cache_max_mb = cfg.zig_local_cache_max_mb,
        .cargo_target_cache = cfg.cargo_target_cache,
        .cargo_target_cache_max_mb = cfg.cargo_target_cache_max_mb,
        .zig_seeds = if (cfg.zig_seed) |*s| s[0..1] else &.{},
        .step_cache = cfg.step_cache,
        .step_user = cfg.step_user,
        .provisioned_image = cfg.provisioned_image,
        .enforce_volatile = cfg.enforce_volatile,
        .sink_job_id = job.check_run_id,
        // A saved job is held to the same rule as one from GitHub: native steps only where the
        // runner's trusted refs vouch for it.
        .native = try job_steps.Backend.configFor(
            arena,
            io,
            init.environ_map,
            cfg,
            trust.vouches(cfg.trusted_refs, cfg.trusted_events, job.github),
        ),
    }, job, log);
    for (res.steps, job.steps, 1..) |r, st, n| {
        try err.print(
            "step {d} [{s}] {s}: {s} (exit {d})\n",
            .{ n, st.name, @tagName(st.action), @tagName(r.outcome), r.exit_code },
        );
    }
    // The annotations too: they are what `::error`, `::warning` and the problem matchers produce,
    // they go to GitHub with completejob, and without them printed here there is no way to see from
    // a local replay whether a matcher matched anything.
    for (res.annotations) |a| {
        try err.print("annotation {s}", .{a.an.level});
        if (a.an.file) |f| try err.print(" {s}", .{f});
        if (a.an.line) |l| try err.print(":{s}", .{l});
        if (a.an.col) |c| try err.print(":{s}", .{c});
        if (a.an.title) |t| try err.print(" [{s}]", .{t});
        try err.print(" {s}\n", .{a.an.message});
    }
    if (res.runner_error) |m| try err.print("job error:\n{s}\n", .{m});
    try err.print("job {s}\n", .{if (res.succeeded) "succeeded" else "failed"});
    return @backingInt(if (res.succeeded) Exit.done else Exit.github);
}

/// `--db-check`: connect with the configured settings and report what is there. Prints no
/// credentials and no host name (CI logs of public repositories are public).
fn dbCheck(
    init: std.process.Init,
    pg_cfg: ?pg.Config,
    secrets: []const []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    defer out.flush() catch {};

    const cfg = pg_cfg orelse {
        try logfmt.line(err, .err, "config", "setting=database detail=\"no database configured: set DATABASE_URL or " ++
            "PGHOST/PGUSER/PGDATABASE (and PGPASSWORD, PGSSLMODE)\"", .{});
        return @backingInt(Exit.config);
    };
    const c = pg.Client.connect(init.gpa, io, cfg) catch |e| {
        var e_buf: [128]u8 = undefined;
        var e_w: std.Io.Writer = .fixed(&e_buf);
        redact.write(&e_w, @errorName(e), secrets) catch {};
        try logfmt.line(err, .err, "database_unavailable", "err={f}", .{logfmt.q(e_w.buffered())});
        return @backingInt(Exit.db);
    };
    defer c.close();

    try out.print(
        "connected (TLS {s}, sslmode={s})\n",
        .{ if (c.tls != null) "on" else "off", @tagName(cfg.sslmode) },
    );
    const version = (try c.query(arena, "select version()"))[0][0] orelse "?";
    const server = version[0 .. std.mem.indexOf(u8, version, " on ") orelse version.len];
    try out.print("server: {s}\n", .{server});
    const ts = try c.query(
        arena,
        "select extversion from pg_extension where extname = 'timescaledb'",
    );
    try out.print("timescaledb: {s}\n", .{if (ts.len > 0) ts[0][0].? else "not installed"});

    const tables = try c.query(
        arena,
        "select string_agg(tablename, ' ' order by tablename) from pg_tables " ++
            "where schemaname = current_schema() and " ++
            "tablename in ('runs','jobs','steps','job_logs')",
    );
    const listed: ?[]const u8 = if (tables.len > 0) tables[0][0] else null;
    try out.print(
        "tables in the default schema: {s}\n",
        .{listed orelse "none (apply db/migrations/001_init.sql)"},
    );
    if (ts.len > 0) {
        const ht = try c.query(
            arena,
            "select count(*) from timescaledb_information.hypertables " ++
                "where hypertable_schema = current_schema() and hypertable_name = 'job_logs'",
        );
        try out.print(
            "job_logs is a hypertable: {s}\n",
            .{if (std.mem.eql(u8, ht[0][0].?, "1")) "yes" else "no"},
        );
    }
    const leftovers = try c.query(
        arena,
        "select count(*) from information_schema.schemata where schema_name like 'zig\\_it\\_%'",
    );
    try out.print("leftover test schemas (zig_it_*): {s}\n", .{leftovers[0][0].?});
    return @backingInt(Exit.done);
}

test "a dry run says the scale set it would listen as, or the runner it would register (#231)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var cfg: Config = .{ .gh_token = "t", .scope = undefined, .runners = 3 };
    try std.testing.expectEqualStrings(
        "dry run: would register runner 'zig-1' with labels 'self-hosted,linux,zig'",
        try dryRunLine(a.allocator(), "zig-1", &cfg),
    );
    cfg.scale_set = "zig-prod";
    try std.testing.expectEqualStrings("dry run: would listen as runner scale set 'zig-prod' " ++
        "(runner group 1, labels 'self-hosted,linux,zig') for 3 runners, each job decided on by " ++
        "the memory gate before it is acquired", try dryRunLine(a.allocator(), "zig-1", &cfg));
    cfg.scale_set = "";
    cfg.github_registrations = true;
    try std.testing.expectEqualStrings("dry run: would run 3 runners registered from a registration " ++
        "token, with labels 'self-hosted,linux,zig' (each slot's kept one, else one registered with " ++
        "RUNNER_GITHUB_REGISTRATION_TOKEN, not set)", try dryRunLine(a.allocator(), "zig-1", &cfg));
}

test "RUNNER_ALLOC_TRACE_FRAMES: 8 by default, 0 for none, and the default for a value out of range" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectEqual(@as(usize, 8), traceFrames(&env));
    try env.put("RUNNER_ALLOC_TRACE_FRAMES", "0");
    try std.testing.expectEqual(@as(usize, 0), traceFrames(&env));
    try env.put("RUNNER_ALLOC_TRACE_FRAMES", "16");
    try std.testing.expectEqual(@as(usize, 16), traceFrames(&env));
    try env.put("RUNNER_ALLOC_TRACE_FRAMES", "33");
    try std.testing.expectEqual(@as(usize, 8), traceFrames(&env));
    try env.put("RUNNER_ALLOC_TRACE_FRAMES", "many");
    try std.testing.expectEqual(@as(usize, 8), traceFrames(&env));
}
