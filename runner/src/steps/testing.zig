//! Fakes and fixtures shared by the tests of `steps.zig` and the files split out of it: a
//! scripted Dagger session (`FakeSession`), the answers it gives, and the steps and jobs the tests
//! run.

const std = @import("std");
const job_mod = @import("../job.zig");
const Transport = @import("../steps.zig").Transport;
const ran_env = @import("../steps.zig").ran_env;
const mark_env = @import("../steps.zig").mark_env;
const marker = @import("../steps.zig").marker;
const scripts = @import("scripts.zig");
const docker_action = @import("../native/docker_action.zig");
const images = @import("../native/images.zig");
const config = @import("../config.zig");
const js = @import("js.zig");
const Backend = @import("../native/Backend.zig");
const sandbox = @import("../native/sandbox.zig");
const sink = @import("../sink.zig");
const redact = @import("../redact.zig");
const runJob = @import("../steps.zig").run;
const Options = @import("../steps.zig").Options;
const Result = @import("../steps.zig").Result;

const Allocator = std.mem.Allocator;

pub fn testStep(script: []const u8) job_mod.Step {
    return .{
        .id = "x",
        .name = "n",
        .condition = "success()",
        .action = .{ .script = .{
            .script = .{ .lit = script },
            .shell = null,
            .working_directory = null,
        } },
    };
}

pub fn testJob(steps: []const job_mod.Step) job_mod.Job {
    return .{
        .plan_id = "p",
        .job_id = "j",
        .job_token = "t",
        .check_run_id = 1,

        .secrets = &.{},
        .github = .{
            .repository = "o/r",
            .sha = "0123456789012345678901234567890123456789",
            .ref = "refs/heads/x",
        },
        .steps = steps,
    };
}

/// Every document in `seen` carries `secret` only as a `setSecret` value: not in an exec's args,
/// its key or anything else the engine keeps (#101).
pub fn expectSecretOnlyInSetSecret(seen: []const []const u8, secret: []const u8) !void {
    for (seen) |d| {
        var rest = d;
        while (std.mem.indexOf(u8, rest, secret)) |at| : (rest = rest[at + secret.len ..]) {
            const before = rest[0..at];
            const call = std.mem.lastIndexOf(u8, before, "setSecret(name:") orelse
                return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOfScalar(u8, before[call..], ')') == null);
        }
    }
}

pub fn braceBalanced(doc: []const u8) bool {
    var depth: i32 = 0;
    var in_str = false;
    var i: usize = 0;
    while (i < doc.len) : (i += 1) {
        const c = doc[i];
        if (in_str) {
            if (c == '\\') i += 1 else if (c == '"') in_str = false;
        } else switch (c) {
            '"' => in_str = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth < 0) return false;
            },
            else => {},
        }
    }
    return depth == 0 and !in_str;
}

/// A scripted stand-in for the Dagger session: answers queries in order and records them.
pub const FakeSession = struct {
    answers: []const []const u8,
    next: usize = 0,
    seen: std.ArrayList([]const u8) = .empty,
    arena: Allocator,

    fn send(ptr: *anyopaque, _: Allocator, doc: []const u8, limit: usize) anyerror![]const u8 {
        const self: *FakeSession = @ptrCast(@alignCast(ptr));
        try self.seen.append(self.arena, try self.arena.dupe(u8, doc));
        defer self.next += 1;
        if (self.next >= self.answers.len) return error.NoMoreAnswers;
        if (self.answers[self.next].len > limit) return error.ResponseTooLarge;
        return self.answers[self.next];
    }

    pub fn transport(self: *FakeSession) Transport {
        return .{ .ptr = self, .sendFn = send };
    }
};

/// A session child that logs nothing: closing its stderr ends the log stream at once, so no step
/// waits out `live_grace_ms` for lines that cannot come (`JobLog.stream_ended`).
pub const fake_child = "printf '0 tok\\n'; exec 2>&-; cat >/dev/null";
pub const base_answer = "{\"data\":{\"container\":{\"from\":{\"withWorkdir\":{\"id\":\"C0\"}}}}}";

pub fn exec(arena: Allocator, id: []const u8, code: i32, out: []const u8) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{{\"data\":{{\"loadContainerFromID\":{{\"withExec\":{{\"id\":\"{s}\"," ++
            "\"exitCode\":{d},\"stdout\":\"{s}\",\"stderr\":\"\"}}}}}}}}",
        .{ id, code, out },
    );
}

pub fn execFc(
    arena: Allocator,
    id: []const u8,
    out: []const u8,
    fc_output: []const u8,
    fc_env: []const u8,
    fc_path: []const u8,
) ![]const u8 {
    return std.fmt.allocPrint(
        arena,
        "{{\"data\":{{\"loadContainerFromID\":{{\"withExec\":{{\"id\":\"{s}\"," ++
            "\"exitCode\":0,\"stdout\":\"{s}\",\"stderr\":\"\"," ++
            "\"fc_output\":{{\"contents\":\"{s}\"}}," ++
            "\"fc_env\":{{\"contents\":\"{s}\"}}," ++
            "\"fc_path\":{{\"contents\":\"{s}\"}}}}}}}}}}",
        .{ id, out, fc_output, fc_env, fc_path },
    );
}

pub fn treeAnswer(arena: Allocator, dir: []const u8, entries: []const []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.print(
        "{{\"data\":{{\"git\":{{\"ref\":{{\"tree\":{{\"id\":\"{s}\",\"entries\":",
        .{dir},
    );
    try std.json.Stringify.value(entries, .{}, &aw.writer);
    try aw.writer.writeAll("}}}}}");
    return aw.written();
}

pub fn fileAnswer(arena: Allocator, contents: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll("{\"data\":{\"loadDirectoryFromID\":{\"file\":{\"contents\":");
    try std.json.Stringify.value(contents, .{}, &aw.writer);
    try aw.writer.writeAll("}}}}");
    return aw.written();
}

pub fn usesStep(
    id: []const u8,
    owner: []const u8,
    name: []const u8,
    ref: []const u8,
    inputs: []const job_mod.Input,
) job_mod.Step {
    return .{
        .id = id,
        .context_name = id,
        .name = "uses",
        .condition = "success()",
        .action = .{ .uses = .{ .owner = owner, .name = name, .ref = ref, .inputs = inputs } },
    };
}

/// A stand-in for the native sandbox in the tests of the steps code (`Backend.Config.test_exec`),
/// so they run where no sandbox can be made. Each step's exec takes the next answer: its output
/// goes out as the step's would, live, and its file commands are written where the step's script
/// would have put them (`scripts.combine`), with the job's ran marker from the exec's env. Execs
/// that are not a step's (no combined file in their script: the base's, a fetch's) exit 0 and
/// take no answer. Every exec's script and env are kept, in order.
pub const FakeExec = struct {
    arena: Allocator,
    answers: []const Answer,
    next: usize = 0,
    /// Each exec's script (`sh -c`'s argument, or its argv joined by spaces), and its env.
    scripts: std.ArrayList([]const u8) = .empty,
    envs: std.ArrayList([]const []const u8) = .empty,
    /// Whether an exec is holding (`Answer.hold`), and how many times one was stopped.
    holding: std.atomic.Value(bool) = .init(false),
    aborted: std.atomic.Value(u32) = .init(0),
    /// The repositories an action's fetch finds: its URL (`<server>/<owner>/<name>.git`) and files.
    repos: []const Repo = &.{},
    /// Images in the job's image store (`docker://` steps and image actions), each with a shell
    /// entrypoint: references as a workflow writes them.
    images: []const []const u8 = &.{},

    pub const Repo = struct {
        url: []const u8,
        files: []const [2][]const u8,
        /// The commit the fetch prints.
        sha: []const u8 = "0123456789abcdef0123456789abcdef01234567",
    };

    pub const Answer = struct {
        code: i32 = 0,
        out: []const u8 = "",
        /// File commands the step wrote: a kind of `scripts.fc_kinds` and its file's text each.
        fc: []const [2][]const u8 = &.{},
        /// The ran marker, when not the exec's own (a result replayed from an earlier job).
        ran: ?[]const u8 = null,
        /// `out` as is, without the step's begin and end markers around it that its script
        /// prints (`scripts.zig`).
        bare: bool = false,
        /// Files the exec leaves in the job's filesystem: an absolute path and its text each.
        files: []const [2][]const u8 = &.{},
        /// The exec goes on until it is stopped (`Backend.abort`, a timeout's or a cancel's),
        /// and ends killed.
        hold: bool = false,
    };

    /// A job's exec (`Backend.Config.test_exec`).
    pub fn run(
        f: *FakeExec,
        arena: Allocator,
        argv: []const []const u8,
        env: []const []const u8,
        layer: []const u8,
        out: sandbox.Output,
    ) anyerror!sandbox.Ended {
        const script = if (argv.len == 3 and std.mem.eql(u8, argv[1], "-c"))
            argv[2]
        else
            try std.mem.join(f.arena, " ", argv);
        try f.scripts.append(f.arena, try f.arena.dupe(u8, script));
        try f.envs.append(f.arena, try f.arena.dupe([]const u8, env));
        if (std.mem.indexOf(u8, script, "git checkout -q --detach FETCH_HEAD") != null) return f.fetch(arena, script, layer, out);
        // A look at the job's commit for a local action (`native/actions.zig`'s `readOwn`): the
        // commit holds none, so the step reads it from the workspace.
        if (std.mem.indexOf(u8, script, "zig-runner-preflight-") != null) return .{ .code = 3, .failure = "" };
        const all = combinedPath(script) orelse return .{ .code = 0, .failure = "" };
        if (f.next >= f.answers.len) return error.NoMoreAnswers;
        const a = f.answers[f.next];
        f.next += 1;
        const ran = a.ran orelse valueIn(env, ran_env) orelse "";
        const step = stepNumber(script);
        const mark = valueIn(env, mark_env) orelse "";
        if (!a.bare) if (step) |n| out.chunkFn(out.ptr, try std.fmt.allocPrint(arena, marker ++ "begin {s} {s}\n", .{ n, mark }));
        if (a.out.len > 0) out.chunkFn(out.ptr, a.out);
        if (!a.bare) if (step) |n| out.chunkFn(out.ptr, try std.fmt.allocPrint(arena, marker ++ "end {s} {s}\n", .{ n, mark }));
        const io = std.testing.io;
        for (a.files) |file| {
            const at = try std.fmt.allocPrint(arena, "{s}{s}", .{ layer, file[0] });
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(at).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = at, .data = file[1] });
        }
        // A step stopped by a timeout or a cancel never gets to write its file commands.
        if (a.hold) {
            f.holding.store(true, .release);
            defer f.holding.store(false, .release);
            while (f.aborted.load(.acquire) == 0) try io.sleep(.fromMilliseconds(5), .awake);
            return .{ .code = 137, .failure = "", .killed = true };
        }
        const path = try std.fmt.allocPrint(arena, "{s}{s}", .{ layer, all });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = try scripts.combine(arena, a.fc, ran),
        });
        return .{ .code = a.code, .failure = "" };
    }

    /// An action's fetch (`native/actions.zig`): the repository's files in its mount, and the
    /// commit printed; a repository not in `repos` fails as git does.
    fn fetch(f: *FakeExec, arena: Allocator, script: []const u8, layer: []const u8, out: sandbox.Output) !sandbox.Ended {
        const url = quotedAfter(script, "git remote add origin ") orelse return error.NoFetchUrl;
        const mount = quotedAfter(script, "mkdir -p ") orelse return error.NoFetchMount;
        for (f.repos) |r| {
            if (!std.mem.eql(u8, r.url, url)) continue;
            const io = std.testing.io;
            for (r.files) |file| {
                const at = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ layer, mount, file[0] });
                try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(at).?);
                try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = at, .data = file[1] });
            }
            out.chunkFn(out.ptr, try std.fmt.allocPrint(arena, "{s}\n", .{r.sha}));
            return .{ .code = 0, .failure = "" };
        }
        out.chunkFn(out.ptr, try std.fmt.allocPrint(arena, "fatal: repository '{s}' not found\n", .{url}));
        return .{ .code = 128, .failure = "" };
    }

    /// The single-quoted word after `prefix` in `script`.
    fn quotedAfter(script: []const u8, prefix: []const u8) ?[]const u8 {
        const at = std.mem.indexOf(u8, script, prefix) orelse return null;
        const rest = script[at + prefix.len ..];
        if (rest.len == 0 or rest[0] != '\'') return null;
        const end = std.mem.indexOfScalarPos(u8, rest, 1, '\'') orelse return null;
        return rest[1..end];
    }

    /// Stops the exec under way (`Backend.abort`); false when none is holding.
    pub fn abort(f: *FakeExec) bool {
        // Counted even before an exec holds, so a stop that comes first is not lost (the hold
        // then ends at once, as a sandbox killed while starting would).
        _ = f.aborted.fetchAdd(1, .acq_rel);
        return f.holding.load(.acquire);
    }

    /// The log step a script's markers name (`echo '::zig-step::begin <n>'`), as text.
    fn stepNumber(script: []const u8) ?[]const u8 {
        const prefix = marker ++ "begin ";
        const at = std.mem.indexOf(u8, script, prefix) orelse return null;
        var end = at + prefix.len;
        while (end < script.len and std.ascii.isDigit(script[end])) end += 1;
        return if (end > at + prefix.len) script[at + prefix.len .. end] else null;
    }

    fn valueIn(env: []const []const u8, name: []const u8) ?[]const u8 {
        return envValue(env, name);
    }

    /// The combined file (`scripts.fcPath("all", n)`) a step's script writes, if it is a step's.
    fn combinedPath(script: []const u8) ?[]const u8 {
        const prefix = scripts.fc_dir ++ "/all_";
        const at = std.mem.indexOf(u8, script, prefix) orelse return null;
        var end = at + prefix.len;
        while (end < script.len and std.ascii.isDigit(script[end])) end += 1;
        return if (end > at + prefix.len) script[at..end] else null;
    }
};

/// What a job run on a `FakeExec` gave (`runFaked`): its result, and its log as text.
pub const Faked = struct { res: Result, text: []const u8 };

/// Runs `job` on the native backend with `fake` answering its execs: in `tmp`, a rootfs of
/// directories only (the base needs nothing from it) and the job's store. `opts` as given, with
/// the native backend's config and a gpa added.
pub fn runFaked(
    arena: Allocator,
    tmp: *std.testing.TmpDir,
    fake: *FakeExec,
    opts_in: Options,
    job: job_mod.Job,
) !Faked {
    const io = std.testing.io;
    for ([_][]const u8{ "rootfs/etc", "rootfs/tmp", "rootfs/home", "store" }) |p|
        try tmp.dir.createDirPath(io, p);
    try tmp.dir.writeFile(io, .{
        .sub_path = "rootfs/etc/passwd",
        .data = "root:x:0:0:root:/root:/bin/bash\nrunner:x:1001:1001::/home/runner:/bin/bash\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/etc/group", .data = "root:x:0:\nrunner:x:1001:\n" });
    var cfg = try Backend.testConfigAt(arena, try tmp.dir.realPathFileAlloc(io, ".", arena), "/fake-exec");
    cfg.test_exec = fake;
    // The JavaScript runtimes' images, as `js.runtimes` names them, with a file where each binary
    // is: the fake runs no JavaScript.
    for ([_]config.JsRuntime{ .bun, .node }) |which| {
        const rt = js.runtimes.get(which);
        cfg.images = try docker_action.testImage(arena, tmp, rt.image, "{}");
        const rootfs = try std.fmt.allocPrint(arena, "images/{s}/rootfs", .{try images.key(arena, rt.image)});
        const bin = try std.fmt.allocPrint(arena, "{s}{s}", .{ rootfs, rt.binary });
        try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix(bin).?);
        try tmp.dir.writeFile(io, .{ .sub_path = bin, .data = "", .flags = .{ .permissions = .fromMode(0o755) } });
        if (rt.npm_dir) |npm| try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}{s}", .{ rootfs, npm }));
    }
    for (fake.images) |ref| cfg.images = try docker_action.testImage(arena, tmp, ref,
        \\{"config":{"Env":["PATH=/usr/bin:/bin"],"Entrypoint":["/bin/sh","-c"],"Cmd":["true"]}}
    );
    var opts = opts_in;
    opts.native = cfg;
    opts.gpa = std.testing.allocator;
    // The runner without an engine, as it will be: what native cannot do fails, never goes to Dagger.
    opts.engineless = true;
    var env: std.process.Environ.Map = .init(arena);
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    // As the runner's loop does: the log masks the job's secrets.
    log.setSecrets(try redact.expand(arena, job.secrets));
    const res = try runJob(arena, io, &env, opts, job, &log);
    return .{ .res = res, .text = w.written() };
}

/// Step `n`'s exec on a `FakeExec` (1-based, counting only the execs of steps): its script and env.
pub fn fakeStep(f: *const FakeExec, n: usize) !struct { script: []const u8, env: []const []const u8 } {
    var seen: usize = 0;
    for (f.scripts.items, f.envs.items) |script, env| {
        if (FakeExec.combinedPath(script) == null) continue;
        seen += 1;
        if (seen == n) return .{ .script = script, .env = env };
    }
    return error.NoSuchStep;
}

/// Whether `env` holds `entry` ("NAME=value") as is.
pub fn hasEnv(env: []const []const u8, entry: []const u8) bool {
    for (env) |e| if (std.mem.eql(u8, e, entry)) return true;
    return false;
}

/// The value of `name` in `env`, the last one set.
pub fn envValue(env: []const []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (env) |e| {
        if (e.len > name.len and e[name.len] == '=' and std.mem.startsWith(u8, e, name))
            found = e[name.len + 1 ..];
    }
    return found;
}
