//! Docker actions (`runs.using: docker` and `docker://` steps): the image pulled or built, the
//! command run under busybox with the workspace copied in and back, and registry credentials
//! for private images.

const std = @import("std");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const action = @import("../action.zig");
const Evaluator = @import("Evaluator.zig");
const Exec = @import("Exec.zig");
const SecretRef = @import("../steps.zig").SecretRef;
const splitEnv = @import("../steps.zig").splitEnv;
const inputEnv = @import("../steps.zig").inputEnv;
const shownInputs = @import("../steps.zig").shownInputs;
const shellQuote = @import("../steps.zig").shellQuote;
const busybox_path = @import("../steps.zig").busybox_path;
const docker_home = @import("../steps.zig").docker_home;
const event_dir = @import("../steps.zig").event_dir;
const event_env = @import("../steps.zig").event_env;
const event_path = @import("../steps.zig").event_path;
const ActionOut = @import("Exec.zig").ActionOut;
const DockerRun = @import("Exec.zig").DockerRun;
const ImageInfo = @import("Exec.zig").ImageInfo;
const Loaded = @import("Exec.zig").Loaded;
const Phase = @import("Exec.zig").Phase;
const stream_prologue = @import("scripts.zig").stream_prologue;
const writeMarkerEcho = @import("scripts.zig").writeMarkerEcho;
const fc_dir = @import("scripts.zig").fc_dir;
const fc_kinds = @import("scripts.zig").fc_kinds;
const fcPath = @import("scripts.zig").fcPath;
const writeEnvCommand = @import("scripts.zig").writeEnvCommand;
const writeCombinedFileCommands = @import("scripts.zig").writeCombinedFileCommands;
const writeEndMarker = @import("scripts.zig").writeEndMarker;
const FakeExec = @import("testing.zig").FakeExec;
const runFaked = @import("testing.zig").runFaked;
const envValue = @import("testing.zig").envValue;
const testJob = @import("testing.zig").testJob;
const usesStep = @import("testing.zig").usesStep;

const Allocator = std.mem.Allocator;

/// An argument of a Docker action's command: its text, or the alias of the Dagger secret that
/// holds it (`secretAlias`), which the script expands as one word whatever it holds, so the
/// arguments are the same either way.
const Arg = union(enum) { text: []const u8, alias: []const u8 };

/// The busybox `sh -c` script that runs a Docker action's command `argv` as step `n`: as
/// `stepScriptFc`, with the image's command in place of a shell script, and busybox's own `mkdir`,
/// `printf` and `env` (the image may have none).
pub fn containerScript(
    arena: Allocator,
    n: u32,
    fc: u32,
    argv: []const Arg,
    env: []const job_mod.EnvVar,
    secret_env: []const []const u8,
    always_run: ?[]const u8,
    write_event: bool,
    withhold_volatile: bool,
    action_name: []const u8,
) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll(stream_prologue);
    try writeMarkerEcho(w, "begin", n);
    try w.writeAll("B=" ++ busybox_path ++ "\n\"$B\" mkdir -p " ++ fc_dir ++ " " ++
        docker_home ++ " " ++ event_dir ++ " && : ");
    for (fc_kinds) |k| try w.print("> {s} ", .{try fcPath(arena, k, fc)});
    try w.writeByte('\n');
    if (always_run) |why| {
        try w.writeAll(": ");
        try shellQuote(w, why);
        try w.writeByte('\n');
    }
    if (write_event) try w.writeAll("if [ -n \"${" ++ event_env ++ "+x}\" ]; then " ++
        "\"$B\" printf '%s' \"$" ++ event_env ++ "\" > " ++ event_path ++ "; fi\n");
    // An argument's alias is the shell's, not the action's: the command does not inherit it.
    var env_cmd: std.Io.Writer.Allocating = .init(arena);
    try env_cmd.writer.writeAll("\"$B\" env ");
    for (argv) |a| if (a == .alias) try env_cmd.writer.print("-u {s} ", .{a.alias});
    try writeEnvCommand(
        w,
        arena,
        env_cmd.written(),
        env,
        secret_env,
        write_event,
        withhold_volatile,
        fc,
        action_name,
    );
    for (argv) |a| {
        switch (a) {
            .text => |t| try shellQuote(w, t),
            .alias => |name| try w.print("\"${s}\"", .{name}),
        }
        try w.writeByte(' ');
    }
    try w.writeAll("\nrc=$?\n");
    try writeEndMarker(w, n);
    try w.writeAll(": ");
    for (fc_kinds) |k| try w.print(">> {s} ", .{try fcPath(arena, k, fc)});
    try w.writeByte('\n');
    try writeCombinedFileCommands(w, arena, "\"$B\" ", fc);
    try w.writeAll("exit $rc\n");
    return aw.written();
}

/// Splits `with: args` of a `docker://` step into arguments as GitHub's runner does (it hands the
/// string to `docker run`): at whitespace, with double quotes grouping and `\"` a literal quote.
fn splitArgs(arena: Allocator, s: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var in_arg = false;
    var quoted = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len and s[i + 1] == '"') {
            try cur.append(arena, '"');
            in_arg = true;
            i += 1;
        } else if (c == '"') {
            quoted = !quoted;
            in_arg = true;
        } else if (!quoted and std.ascii.isWhitespace(c)) {
            if (in_arg) try out.append(arena, try cur.toOwnedSlice(arena));
            in_arg = false;
        } else {
            try cur.append(arena, c);
            in_arg = true;
        }
    }
    if (in_arg) try out.append(arena, try cur.toOwnedSlice(arena));
    return out.items;
}

/// The registry an image is pulled from, for its credentials: the first part of the reference when
/// it names a host (a dot, a port or `localhost`), else Docker Hub.
pub fn registryHost(image: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, image, '/') orelse return "docker.io";
    const first = image[0..slash];
    if (std.mem.indexOfAny(u8, first, ".:") != null or std.mem.eql(u8, first, "localhost"))
        return first;
    return "docker.io";
}

/// A registry username and password (the job container's or a service's), evaluated; null
/// without both.
pub fn registryCredentials(
    ev: *Evaluator,
    svc: job_mod.Service,
) !?struct { user: []const u8, pass: []const u8 } {
    const ut = svc.username orelse return null;
    const pt = svc.password orelse return null;
    const sc = try ev.scope(&.{});
    const user = ev.render(ut, sc) catch "";
    const pass = ev.render(pt, sc) catch "";
    if (user.len == 0 or pass.len == 0) return null;
    return .{ .user = user, .pass = pass };
}

/// Runs a Docker action (`runs.using: docker`) and registers its `post-entrypoint`.
pub fn runDocker(
    x: *Exec,
    num: u32,
    act: Loaded,
    u: job_mod.Uses,
    dk: @FieldType(action.Runs, "docker"),
    inputs: []const expr.Value.Entry,
    step_env: []const job_mod.EnvVar,
    step_secret: []const SecretRef,
) !ActionOut {
    const failed: ActionOut = .{ .failed = true, .exit_code = 1 };
    const dr = (try x.dockerRunFor(
        num,
        act,
        u,
        dk,
        inputs,
        step_env,
        step_secret,
        dk.entrypoint,
    )) orelse return failed;
    const out = (try x.runContainer(num, .main, dr, try x.preState(num))) orelse return failed;
    if (dk.post_entrypoint) |post| {
        var p = dr;
        p.entrypoint = post;
        try x.posts.append(x.arena, .{
            .num = num,
            .name = try x.extraName("Post", num, act),
            .act = act,
            .u = u,
            .script = post,
            .condition = dk.post_if orelse "always()",
            .inputs = inputs,
            .step_env = step_env,
            .step_secret = step_secret,
            .state = try std.mem.concat(
                x.arena,
                job_mod.EnvVar,
                &.{ try x.preState(num), out.state },
            ),
            .docker = p,
        });
    }
    return .{ .failed = out.code != 0, .exit_code = out.code, .outputs = out.outputs };
}

/// How a Docker action runs: its image (`docker://<image>`, or built from the Dockerfile in its
/// directory, with the Dockerfile's directory as the context, as GitHub builds it), and its
/// `args` and `env:` evaluated with its `inputs` in scope. Null when they cannot be evaluated
/// (logged).
/// A Docker action's environment: the step's `env:`, its inputs as INPUT_*, and the action's
/// own `env:` evaluated; null, with the step failed, when one of those cannot be evaluated.
pub fn dockerEnv(
    x: *Exec,
    num: u32,
    act: Loaded,
    action_env: []const action.KeyValue,
    sc: expr.Scope,
    step_env: []const job_mod.EnvVar,
    step_secret: []const SecretRef,
    inputs: []const expr.Value.Entry,
) !?[]const job_mod.EnvVar {
    const arena = x.arena;
    var env: std.ArrayList(job_mod.EnvVar) = .empty;
    try env.appendSlice(arena, step_env);
    try env.appendSlice(arena, try inputEnv(arena, inputs));
    const given = env.items.len;
    for (action_env) |e| {
        const value = expr.interpolate(arena, e.value, sc) catch {
            _ = try x.actionFailed(num, "could not evaluate env '{s}' of {s}: {s}", .{
                e.name,
                act.ref_label,
                x.ev.diag,
            });
            return null;
        };
        // The action's env only fills names the job's env, the step's and its inputs leave
        // unset, as GitHub's `ContainerActionHandler.cs` (~160-169) does.
        const set = for (env.items[0..given]) |g| {
            if (std.mem.eql(u8, g.name, e.name)) break true;
        } else for (step_secret) |sr| {
            if (std.mem.eql(u8, sr.name, e.name)) break true;
        } else for (x.ev.job_env.items) |j| {
            if (std.mem.eql(u8, j.name, e.name)) break true;
        } else false;
        if (!set) try env.append(arena, .{ .name = e.name, .value = value });
    }
    return env.items;
}

/// The `DockerRun` of the `runs: docker` action `act`: its args evaluated against `inputs`, its
/// env, and its image pulled (`docker://`) or built from the action's Dockerfile. Null, with the
/// step failed, when an expression does not evaluate. `Exec.dockerRunFor`.
pub fn runFor(
    x: *Exec,
    num: u32,
    act: Loaded,
    _: job_mod.Uses,
    dk: @FieldType(action.Runs, "docker"),
    inputs: []const expr.Value.Entry,
    step_env: []const job_mod.EnvVar,
    step_secret: []const SecretRef,
    entrypoint: ?[]const u8,
) !?DockerRun {
    const arena = x.arena;
    const ev = x.ev;
    const saved_inputs = ev.inputs;
    defer ev.inputs = saved_inputs;
    ev.inputs = .{ .object = inputs };
    ev.diag = "";
    const sc = try ev.scope(step_env);

    var args: ?[]const []const u8 = null;
    if (dk.args) |list| {
        const out = try arena.alloc([]const u8, list.len);
        for (list, out) |a, *dst| dst.* = expr.interpolate(arena, a, sc) catch {
            _ = try x.actionFailed(num, "could not evaluate the args of {s}: {s}", .{
                act.ref_label,
                ev.diag,
            });
            return null;
        };
        args = out;
    }
    const env = try x.dockerEnv(num, act, dk.env, sc, step_env, step_secret, inputs) orelse return null;

    const image: DockerRun.Image = if (std.mem.startsWith(u8, dk.image, "docker://"))
        .{ .pull = dk.image["docker://".len..] }
    else img: {
        const from = if (act.sub.len > 0) act.sub else ".";
        const rel = try std.fs.path.resolveAllocPosix(arena, &.{ from, dk.image });
        break :img .{ .build = .{
            .dir = act.dir,
            .context = std.fs.path.dirnamePosix(rel) orelse ".",
            .dockerfile = std.fs.path.basenamePosix(rel),
            .path = act.path,
        } };
    };
    return .{
        .image = image,
        .entrypoint = entrypoint,
        .args = args,
        .env = env,
        .secret = step_secret,
        .label = act.ref_label,
        .repository = act.repository,
        .ref = act.ref,
        .shown = try shownInputs(arena, inputs),
        .step_env = step_env,
        .step_secret = step_secret,
    };
}

/// `uses: docker://<image>`: the image runs as a Docker action, with `with: args` (split as a
/// command line) and `with: entrypoint`; every input also arrives as INPUT_<NAME>.
pub fn runImageStep(
    x: *Exec,
    num: u32,
    d: @FieldType(job_mod.Action, "docker"),
    sc: expr.Scope,
    step_env: []const job_mod.EnvVar,
    step_secret: []const SecretRef,
) !ActionOut {
    const arena = x.arena;
    const ev = x.ev;
    const inputs = try arena.alloc(expr.Value.Entry, d.inputs.len);
    for (d.inputs, inputs) |in, *dst| {
        ev.diag = "";
        dst.* = .{ .key = in.name, .value = .{ .string = ev.render(in.value, sc) catch
            return x.actionFailed(
                num,
                "could not evaluate input '{s}': {s}",
                .{ in.name, ev.diag },
            ) } };
    }
    var args: ?[]const []const u8 = null;
    var entrypoint: ?[]const u8 = null;
    for (inputs) |in| {
        if (std.ascii.eqlIgnoreCase(in.key, "args"))
            args = try splitArgs(arena, in.value.string);
        if (std.ascii.eqlIgnoreCase(in.key, "entrypoint") and in.value.string.len > 0)
            entrypoint = in.value.string;
    }
    const label = try std.fmt.allocPrint(arena, "docker://{s}", .{d.image});
    const shown = try arena.alloc(job_mod.EnvVar, inputs.len);
    for (inputs, shown) |in, *dst| dst.* = .{ .name = in.key, .value = in.value.string };
    const dr: DockerRun = .{
        .image = .{ .pull = d.image },
        .entrypoint = entrypoint,
        .args = args,
        .env = try std.mem.concat(
            arena,
            job_mod.EnvVar,
            &.{ step_env, try inputEnv(arena, inputs) },
        ),
        .secret = step_secret,
        .label = label,
        .shown = shown,
        .step_env = step_env,
        .step_secret = step_secret,
    };
    const out = (try x.runContainer(num, .main, dr, &.{})) orelse
        return .{ .failed = true, .exit_code = 1 };
    return .{ .failed = out.code != 0, .exit_code = out.code, .outputs = out.outputs };
}

/// Runs a Docker action's container as (part of) step `num`, as GitHub does with `docker run`:
/// the job's workspace is copied in at /github/workspace (the working directory), with the
/// event file, the file commands and /github/home, and the workspace is copied back into the
/// job's container afterwards, deletions included. The command is started by a static busybox
/// (`busybox_image`), so images without a shell work too. Null when the image could not be
/// pulled or built (logged).
/// The step's log group, with the image the action runs in.
pub fn logContainerStart(x: *Exec, num: u32, phase: Phase, dr: DockerRun) !void {
    const arena = x.arena;
    const image_line = switch (dr.image) {
        .pull => |ref| try std.fmt.allocPrint(arena, "image: {s}", .{ref}),
        .build => |b| try std.fmt.allocPrint(arena, "image: built from {s}", .{
            try std.fs.path.resolveAllocPosix(arena, &.{ b.context, b.dockerfile }),
        }),
    };
    try x.logGroup(num, phase, dr.label, dr.shown, dr.step_env, dr.step_secret, &.{image_line});
}

/// Runs one phase of a Docker action in its container, and returns its
/// exit code, outputs and state (`Exec.Out`); null when the container could not be set up (the step
/// is already failed).
pub fn runContainer(
    x: *Exec,
    num: u32,
    phase: Phase,
    dr: DockerRun,
    state: []const job_mod.EnvVar,
) !?Exec.Out {
    if (phase == .main) try x.logContainerStart(num, phase, dr);
    // In its image's filesystem (`native/docker_action.zig`).
    return @import("../native/docker_action.zig").run(x.native, x, num, dr, state);
}

/// As `docker run [--entrypoint E] image [args]`: the action's entrypoint and args over the
/// image's. Null, with the step failed, when neither gives anything to run.
pub fn containerArgv(x: *Exec, num: u32, dr: DockerRun, img: ImageInfo) !?[]const []const u8 {
    const arena = x.arena;
    var argv: std.ArrayList([]const u8) = .empty;
    if (dr.entrypoint) |ep| {
        try argv.append(arena, ep);
        if (dr.args) |a| try argv.appendSlice(arena, a);
    } else {
        try argv.appendSlice(arena, img.entrypoint);
        try argv.appendSlice(arena, dr.args orelse img.cmd);
    }
    if (argv.items.len == 0) {
        _ = try x.actionFailed(
            num,
            "{s}: the image has no entrypoint or command, and the action gives none",
            .{dr.label},
        );
        return null;
    }
    return argv.items;
}

/// What a Docker action's container gets in its environment, split into plain variables and
/// Dagger secrets.
pub const ContainerEnv = struct { plain: []const job_mod.EnvVar, secret: []const SecretRef };

/// The job's env (workflow, job, GITHUB_ENV) without the defaults GitHub sets again over it
/// (`Evaluator.withoutReapplied`; `writeActionEnv` sets them), then the step's and the action's,
/// then the runtime's and the OIDC token when the job has one — as on GitHub.
pub fn containerEnv(x: *Exec, dr: DockerRun, state: []const job_mod.EnvVar) !ContainerEnv {
    const arena = x.arena;
    var env: std.ArrayList(job_mod.EnvVar) = .empty;
    try env.appendSlice(arena, try x.ev.withoutReapplied(x.ev.job_env.items));
    try env.appendSlice(arena, dr.env);
    try env.append(arena, .{ .name = "HOME", .value = docker_home });
    if (dr.repository.len > 0) {
        try env.append(arena, .{ .name = "GITHUB_ACTION_REPOSITORY", .value = dr.repository });
        try env.append(arena, .{ .name = "GITHUB_ACTION_REF", .value = dr.ref });
    }
    try x.runtimeEnv(&env, state);
    var plain: std.ArrayList(job_mod.EnvVar) = .empty;
    var secret: std.ArrayList(SecretRef) = .empty;
    try secret.appendSlice(arena, dr.secret);
    try splitEnv(
        arena,
        x.job.*,
        x.sh,
        &x.secrets,
        env.items,
        &plain,
        &secret,
    );
    if (try x.idToken()) |t| {
        try plain.append(arena, t.url);
        try secret.append(arena, t.token);
    }
    return .{ .plain = plain.items, .secret = secret.items };
}

test "service credentials go to the image's registry" {
    try std.testing.expectEqualStrings("docker.io", registryHost("postgres:17"));
    try std.testing.expectEqualStrings("docker.io", registryHost("bitnami/postgresql:17"));
    try std.testing.expectEqualStrings("ghcr.io", registryHost("ghcr.io/acme/db:1"));
    try std.testing.expectEqualStrings("localhost:5000", registryHost("localhost:5000/db"));
}

test "a Docker action's runs.env only fills names the job, the step and its inputs leave unset" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();

    const action_yml =
        \\inputs:
        \\  who:
        \\    default: nobody
        \\runs:
        \\  using: docker
        \\  image: docker://zr-test/tool:1
        \\  env:
        \\    GREETING: from the action
        \\    FROM_JOB: from the action
        \\    INPUT_WHO: from the action
        \\    ONLY_ACTION: from the action
    ;
    const inputs = [_]job_mod.Input{.{ .name = "who", .value = .{ .lit = "world" } }};
    var step = usesStep("dock", "o", "dock", "v1", &inputs);
    step.env = &.{.{ .name = "GREETING", .value = .{ .lit = "from the step" } }};
    const steps = [_]job_mod.Step{step};
    var job = testJob(&steps);
    job.env = &.{.{ .name = "FROM_JOB", .value = .{ .lit = "from the job" } }};
    job.secrets = &.{"ghs_jobtoken"};
    job.job_token = "ghs_jobtoken";
    var fake: FakeExec = .{
        .arena = arena,
        .answers = &.{},
        .repos = &.{.{ .url = "https://github.com/o/dock.git", .files = &.{.{ "action.yml", action_yml }} }},
        .images = &.{"zr-test/tool:1"},
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ran = try runFaked(arena, &tmp, &fake, .{}, job);
    errdefer std.debug.print("{s}\n", .{ran.text});
    try std.testing.expect(ran.res.succeeded);
    // The action's exec: its env, whatever the image runs.
    const env = fake.envs.items[fake.envs.items.len - 1];
    try std.testing.expectEqualStrings("from the step", envValue(env, "GREETING").?);
    try std.testing.expectEqualStrings("from the job", envValue(env, "FROM_JOB").?);
    try std.testing.expectEqualStrings("world", envValue(env, "INPUT_WHO").?);
    try std.testing.expectEqualStrings("from the action", envValue(env, "ONLY_ACTION").?);
}

test "splitArgs splits like a command line, with double quotes" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const got = try splitArgs(a.allocator(), "  -c \"echo hi there\"  a\\\"b 'x y' \"\"");
    const want = [_][]const u8{ "-c", "echo hi there", "a\"b", "'x", "y'", "" };
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |wnt, g| try std.testing.expectEqualStrings(wnt, g);
}
