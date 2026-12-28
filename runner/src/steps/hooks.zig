//! The operator's job hooks, set as GitHub's runner has them: `ACTIONS_RUNNER_HOOK_JOB_STARTED` and
//! `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` in the runner's own environment, each the absolute path of a
//! script on the host (`JobHookProvider.cs`). They are the steps "Set up runner", before the job's
//! containers, and "Complete runner", after them.
//!
//! Unlike GitHub's, which run on the host as the runner's user, these run in the job's sandbox, as
//! its steps do: the runner reads the file for each job and binds it there read-only. A job sets
//! none of it: the paths are the runner's own settings, and a hook starts with the environment the
//! runner makes, without what the workflow's `env:` or a step's GITHUB_ENV and GITHUB_PATH added
//! (`Backend.runner_env`), so no `BASH_ENV` or PATH of the job's comes between it and its script.

const std = @import("std");
const steps = @import("../steps.zig");
const Exec = steps.Exec;
const scripts = @import("scripts.zig");
const Allocator = std.mem.Allocator;

pub const Which = enum {
    started,
    completed,

    pub fn setting(w: Which) []const u8 {
        return switch (w) {
            .started => "ACTIONS_RUNNER_HOOK_JOB_STARTED",
            .completed => "ACTIONS_RUNNER_HOOK_JOB_COMPLETED",
        };
    }

    fn stepName(w: Which) []const u8 {
        return switch (w) {
            .started => "Set up runner",
            .completed => "Complete runner",
        };
    }

    fn kind(w: Which) steps.ExtraKind {
        return switch (w) {
            .started => .started_hook,
            .completed => .completed_hook,
        };
    }
};

/// Each hook's script on the host; empty for none.
pub const Paths = struct {
    started: []const u8 = "",
    completed: []const u8 = "",

    pub fn of(p: Paths, w: Which) []const u8 {
        return switch (w) {
            .started => p.started,
            .completed => p.completed,
        };
    }

    pub fn any(p: Paths) bool {
        return p.started.len > 0 or p.completed.len > 0;
    }
};

const max_bytes = 1 << 20;

/// Why the runner cannot use the script at `path`, or null: said when it starts and by `--check`,
/// so a wrong setting is the operator's to see and not each job's failure.
pub fn refusal(arena: Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    if (!std.fs.path.isAbsolutePosix(path)) return "not an absolute path";
    if (shellOf(path) == null) return "not a .sh or .ps1 file";
    _ = read(arena, io, path) catch |e| switch (e) {
        error.Canceled, error.OutOfMemory => |x| return x,
        else => return try std.fmt.allocPrint(arena, "cannot read it: {t}", .{e}),
    };
    return null;
}

/// By the file's extension, as GitHub's runner (`GetDefaultShellForScript`): `bash -e` for `.sh`,
/// or `sh -e` where the image has no bash, and `pwsh` for `.ps1`.
fn shellOf(path: []const u8) ?union(enum) { default, pwsh } {
    if (std.mem.endsWith(u8, path, ".sh")) return .default;
    if (std.mem.endsWith(u8, path, ".ps1")) return .pwsh;
    return null;
}

fn read(arena: Allocator, io: std.Io, path: []const u8) ![]const u8 {
    // Asked first: opening a FIFO would wait for its writer.
    if ((try std.Io.Dir.cwd().statFile(io, path, .{})).kind != .file) return error.NotAFile;
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_bytes));
}

/// Runs a hook, when it is set, as a step of its own. A hook that fails fails the job, and the
/// job's steps then see `failure()`, as on GitHub. It has no timeout, and a cancelled job's hooks
/// still run (their condition is `always()`).
pub fn run(x: *Exec, which: Which) !void {
    const path = x.hooks.of(which);
    if (path.len == 0) return;
    const ls = x.next_log_step;
    x.next_log_step += 1;
    const started = std.Io.Clock.real.now(x.io).toMilliseconds();
    x.startExtra(which.kind(), ls, which.stepName(), started);
    // Failed too when the runner could not run it, whose error is passed on.
    const ran = ranWell(x, which, path, ls);
    const ok = ran catch false;
    if (!ok) {
        x.hook_failed = true;
        x.ev.job_failed = true;
    }
    try x.addExtra(.{
        .kind = which.kind(),
        .name = which.stepName(),
        .log_step = ls,
        .outcome = if (ok) .success else .failure,
        .started_ms = started,
        .completed_ms = std.Io.Clock.real.now(x.io).toMilliseconds(),
    });
    _ = try ran;
}

/// The hook's log and its script's run; whether it ended well.
fn ranWell(x: *Exec, which: Which, path: []const u8, ls: u32) !bool {
    const arena = x.arena;
    x.sh.append(ls, try std.fmt.allocPrint(arena, "A job {t} hook has been configured by the " ++
        "self-hosted runner administrator", .{which}));
    const script = read(arena, x.io, path) catch |e| switch (e) {
        error.Canceled, error.OutOfMemory => |c| return c,
        else => {
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "The runner cannot read its job {t} " ++
                "hook '{s}' ({s}): {t}", .{ which, path, which.setting(), e }));
            return false;
        },
    };
    const shell: ?[]const u8 = switch (shellOf(path) orelse {
        x.sh.errorLine(ls, "The hook's script is not a .sh or .ps1 file");
        return false;
    }) {
        .default => null,
        .pwsh => "pwsh",
    };
    x.sh.append(ls, try std.fmt.allocPrint(arena, "##[group]Run '{s}'", .{path}));
    x.sh.append(ls, try scripts.shellLine(arena, shell));
    x.sh.append(ls, "##[endgroup]");
    if (x.watch) |w| w.begin(ls, 0, true);
    const ran = x.execScript(ls, ls, .{ .run = .{
        .script = script,
        .shell = shell,
        .working_directory = null,
        .env = &.{},
        .hook = true,
    } }, "", &.{}, &.{});
    const stopped = if (x.watch) |w| w.end() != .none else false;
    const out = ran catch |e| if (e == error.RunnerFailed and stopped) return false else return e;
    if (out.code != 0) steps.logExitCode(x.sh, ls, out);
    return out.code == 0;
}

const fakes = @import("../testing/steps.zig");
const testStep = fakes.testStep;

const TestHooks = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    paths: Paths = .{},

    fn init() TestHooks {
        return .{ .arena = .init(std.testing.allocator), .tmp = std.testing.tmpDir(.{}) };
    }

    fn deinit(t: *TestHooks) void {
        t.tmp.cleanup();
        t.arena.deinit();
    }

    fn write(t: *TestHooks, name: []const u8, text: []const u8) ![]const u8 {
        const io = std.testing.io;
        try t.tmp.dir.writeFile(io, .{ .sub_path = name, .data = text });
        return t.tmp.dir.realPathFileAlloc(io, name, t.arena.allocator());
    }

    fn both(t: *TestHooks) !void {
        t.paths = .{
            .started = try t.write("begin.sh", "echo from-the-started-script\n"),
            .completed = try t.write("end.sh", "echo from-the-completed-script\n"),
        };
    }
};

fn expectExtras(res: steps.Result, names: []const []const u8, outcomes: []const steps.Outcome) !void {
    try std.testing.expectEqual(names.len, res.extra.len);
    for (res.extra, names, outcomes) |e, name, outcome| {
        try std.testing.expectEqualStrings(name, e.name);
        try std.testing.expectEqual(outcome, e.outcome);
    }
}

test "the job hooks are the first and last steps, with none of the job's environment" {
    var t: TestHooks = .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try t.both();
    var fake: fakes.FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = "started out\n", .fc = &.{.{ "env", "FROM_HOOK=yes\n" }} },
        .{ .fc = &.{ .{ "env", "BASH_ENV=/job/steals\n" }, .{ "path", "/job/bin\n" } } },
        .{ .out = "completed out\n" },
    } };
    var job = fakes.testJob(&.{testStep("the job's step")});
    // Neither a hook nor what stands before one is the workflow's to set.
    job.env = &.{
        .{ .name = "LD_PRELOAD", .value = .{ .lit = "/job/x.so" } },
        .{ .name = "ACTIONS_RUNNER_HOOK_JOB_COMPLETED", .value = .{ .lit = "" } },
    };
    for ([_]bool{ false, true }) |cached| {
        fake.next = 0;
        fake.scripts.clearRetainingCapacity();
        fake.envs.clearRetainingCapacity();
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const got = try fakes.runFaked(arena, &tmp, &fake, .{ .hooks = t.paths, .step_cache = cached }, job);
        try std.testing.expect(got.res.succeeded);
        try expectExtras(got.res, &.{ "Set up runner", "Complete runner" }, &.{ .success, .success });
        try std.testing.expectEqual(steps.ExtraKind.started_hook, got.res.extra[0].kind);
        try std.testing.expectEqual(steps.ExtraKind.completed_hook, got.res.extra[1].kind);
        for ([_][]const u8{
            "A job started hook has been configured by the self-hosted runner administrator",
            try std.fmt.allocPrint(arena, "##[group]Run '{s}'", .{t.paths.started}),
            "shell: /usr/bin/bash -e {0}",
            "started out",
            "A job completed hook has been configured by the self-hosted runner administrator",
            "completed out",
        }) |line| try std.testing.expect(std.mem.indexOf(u8, got.text, line) != null);
        for ([_]usize{ 1, 3 }) |n| {
            const hook = try fakes.fakeStep(&fake, n);
            // The file is the sandbox's to bind: its text is in no command.
            try std.testing.expect(std.mem.indexOf(u8, hook.script, "from-the-") == null);
            for ([_][]const u8{ "LD_PRELOAD", "BASH_ENV", "FROM_HOOK", "ACTIONS_RUNNER_HOOK_JOB_COMPLETED" }) |name|
                try std.testing.expectEqual(null, fakes.envValue(hook.env, name));
            try std.testing.expect(std.mem.indexOf(u8, fakes.envValue(hook.env, "PATH").?, "/job/bin") == null);
            try std.testing.expectEqualStrings("true", fakes.envValue(hook.env, "GITHUB_ACTIONS").?);
            try std.testing.expect(fakes.envValue(hook.env, "GITHUB_EVENT_PATH") != null);
            // Never replayed.
            try std.testing.expectEqual(cached, std.mem.indexOf(u8, hook.script, "job hook (run ") != null);
        }
        // What the hook put in GITHUB_ENV is the steps', as on GitHub.
        const step = try fakes.fakeStep(&fake, 2);
        try std.testing.expectEqualStrings("yes", fakes.envValue(step.env, "FROM_HOOK").?);
        try std.testing.expectEqualStrings("/job/x.so", fakes.envValue(step.env, "LD_PRELOAD").?);
    }
}

test "a started hook that fails fails the job: only what runs after a failure does, and the completed hook" {
    var t: TestHooks = .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try t.both();
    var cleanup = testStep("cleanup");
    cleanup.condition = "always()";
    const unreadable: Paths = .{ .started = "/nonexistent/hook.sh", .completed = t.paths.completed };
    for ([_]Paths{ t.paths, unreadable }, 0..) |paths, i| {
        const answers = [_]fakes.FakeExec.Answer{ .{ .code = 3 }, .{ .out = "cleaned\n" }, .{} };
        var fake: fakes.FakeExec = .{ .arena = arena, .answers = answers[i..] };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const got = try fakes.runFaked(arena, &tmp, &fake, .{ .hooks = paths }, fakes.testJob(&.{ testStep("main"), cleanup }));
        try std.testing.expect(!got.res.succeeded and got.res.runner_error == null);
        try std.testing.expectEqual(steps.Outcome.skipped, got.res.steps[0].outcome);
        try std.testing.expectEqual(steps.Outcome.success, got.res.steps[1].outcome);
        try expectExtras(got.res, &.{ "Set up runner", "Complete runner" }, &.{ .failure, .success });
        const why = if (i == 0) "Process completed with exit code 3." else "ACTIONS_RUNNER_HOOK_JOB_STARTED): FileNotFound";
        try std.testing.expect(std.mem.indexOf(u8, got.text, why) != null);
    }
}

test "the completed hook runs whatever the job came to, and one that fails fails the job" {
    var t: TestHooks = .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    try t.both();
    const only: Paths = .{ .completed = t.paths.completed };
    const Case = struct { step: i32, hook: i32, cancelled: bool = false };
    for ([_]Case{
        .{ .step = 0, .hook = 0 },
        .{ .step = 1, .hook = 0 },
        .{ .step = 0, .hook = 2 },
        .{ .step = 0, .hook = 0, .cancelled = true },
    }) |case| {
        const answers = [_]fakes.FakeExec.Answer{ .{ .code = case.step }, .{ .code = case.hook } };
        var fake: fakes.FakeExec = .{ .arena = arena, .answers = answers[@intFromBool(case.cancelled)..] };
        var cancel: steps.Cancel = .{};
        if (case.cancelled) cancel.request(std.math.maxInt(i64));
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const got = try fakes.runFaked(arena, &tmp, &fake, .{ .hooks = only, .cancel = &cancel }, fakes.testJob(&.{testStep("main")}));
        try expectExtras(got.res, &.{"Complete runner"}, &.{if (case.hook == 0) .success else .failure});
        try std.testing.expectEqual(case.step == 0 and case.hook == 0 and !case.cancelled, got.res.succeeded);
        try std.testing.expectEqual(case.cancelled, got.res.cancelled);
    }
}

test "a hook the runner cannot use is refused by name when it starts" {
    var t: TestHooks = .init();
    defer t.deinit();
    const arena = t.arena.allocator();
    const io = std.testing.io;
    try std.testing.expectEqual(null, try refusal(arena, io, try t.write("ok.sh", "true\n")));
    try std.testing.expectEqual(null, try refusal(arena, io, try t.write("ok.ps1", "exit 0\n")));
    try t.tmp.dir.createDirPath(io, "dir.sh");
    const Case = struct { path: []const u8, why: []const u8 };
    for ([_]Case{
        .{ .path = "hook.sh", .why = "not an absolute path" },
        .{ .path = try t.write("hook.py", "x"), .why = "not a .sh or .ps1 file" },
        .{ .path = "/nonexistent/hook.sh", .why = "cannot read it: FileNotFound" },
        .{ .path = try t.tmp.dir.realPathFileAlloc(io, "dir.sh", arena), .why = "cannot read it: NotAFile" },
        .{ .path = try t.write("big.sh", try arena.alloc(u8, max_bytes + 1)), .why = "cannot read it: StreamTooLong" },
    }) |c| try std.testing.expectEqualStrings(c.why, (try refusal(arena, io, c.path)).?);
}
