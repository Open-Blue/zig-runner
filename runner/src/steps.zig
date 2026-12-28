//! Runs a job's steps (DESIGN §4, SPEC §6) on the native backend (`native/Backend.zig`): each step
//! a script in a sandbox of its own, on an overlay of the layers the steps before it left.
//!
//! Steps run one at a time, so the runner decides what to run next from earlier results
//! (conditions, expressions, step outputs), and every step gives its real exit code and separate
//! stdout and stderr, even one replayed from the step store.
const std = @import("std");
const logfmt = @import("logfmt.zig");
const job_mod = @import("job.zig");
const sink = @import("sink.zig");
const broker = @import("github/broker.zig");
const build_version = @import("version.zig");
const expr = @import("expr.zig");
const context = @import("context.zig");
const commands = @import("commands.zig");
const config = @import("config.zig");
const zig_release = @import("zig_release.zig");
const basePlan = @import("steps/set_up.zig").basePlan;
const evaluateContainer = @import("steps/set_up.zig").evaluateContainer;
const Base = @import("steps/set_up.zig").Base;
pub const Backend = @import("native/Backend.zig");
const docker_action = @import("native/docker_action.zig");
const memory_stall = @import("native/memory_stall.zig");
const nft = @import("native/nft.zig");
const execFor = @import("steps/set_up.zig").execFor;
const setUpJob = @import("steps/set_up.zig").setUpJob;
const JobLog = @import("steps/JobLog.zig");
const StepMeter = @import("steps/step_end.zig").Meter;
const native_reused_note = @import("steps/JobLog.zig").native_reused_note;
const noteReusedSteps = @import("steps/JobLog.zig").noteReusedSteps;
const Evaluator = @import("steps/Evaluator.zig");
const StepCtx = @import("steps/Evaluator.zig").StepCtx;
const shellLine = @import("steps/scripts.zig").shellLine;
const testregistry = @import("testing/testregistry.zig");
const oci_layer = @import("native/oci/layer.zig");
const testStep = @import("testing/steps.zig").testStep;
const testJob = @import("testing/steps.zig").testJob;
const usesStep = @import("testing/steps.zig").usesStep;
const FakeExec = @import("testing/steps.zig").FakeExec;
const runFaked = @import("testing/steps.zig").runFaked;
const fakeStep = @import("testing/steps.zig").fakeStep;
const hasEnv = @import("testing/steps.zig").hasEnv;
const envValue = @import("testing/steps.zig").envValue;

const admission = @import("admission.zig");

const Allocator = std.mem.Allocator;

pub const ubuntu = @import("steps/ubuntu.zig");
pub const hooks = @import("steps/hooks.zig");

/// The image a job runs in without `container:` when nothing names another, and the shared base
/// its chain starts from (set_up.zig provisions it).
pub const default_image = ubuntu.default.image();
pub const resolveImage = ubuntu.resolve;

/// An image without its digest: what binaries built in it depend on (its release), not which
/// rebuild of it the pin names.
pub fn imageName(image: []const u8) []const u8 {
    const at = std.mem.indexOfScalar(u8, image, '@') orelse return image;
    return image[0..at];
}
/// Where a Docker action sees the job's workspace, as on GitHub.
pub const docker_workspace = "/github/workspace";
/// GitHub's runner works under /home/runner/work; a `container:` job sees it as /__w.
pub const work_root = "/home/runner/work";
pub const container_work_root = "/__w";

/// The job's workspace, where GitHub's runner puts it: `<work>/<repo>/<repo>` (checked next to
/// `ubuntu-latest`). Scripts and tools that record absolute paths then see the same ones.
pub fn jobWorkspace(arena: Allocator, job: job_mod.Job) ![]const u8 {
    const repo = job.github.repository;
    const name = if (std.mem.lastIndexOfScalar(
        u8,
        repo,
        '/',
    )) |i| repo[i + 1 ..] else if (repo.len > 0) repo else "workspace";
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ jobWorkRoot(job), name, name });
}

/// RUNNER_TEMP: `<work>/_temp`, as on GitHub.
pub fn jobTemp(arena: Allocator, job: job_mod.Job) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/_temp", .{jobWorkRoot(job)});
}

fn jobWorkRoot(job: job_mod.Job) []const u8 {
    return if (job.container != null) container_work_root else work_root;
}
/// What every step marker line starts with (`JobLog.scan` reads them).
pub const marker = "::zig-step::";

/// The user steps run as in the default image with `Options.step_user = .runner`, as on GitHub's
/// hosted runners: uid 1001, home /home/runner, passwordless sudo, and /github (the workspace, file
/// commands, the event) its own. Tests that expect file permissions to hold (writing a 0400 file
/// fails) behave as on GitHub; root ignores them.
pub const runner_user = "runner";
pub const runner_home = "/home/runner";

/// Writes `s` as one single-quoted shell word.
pub fn shellQuote(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('\'');
    for (s) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

/// Evaluates an `if:` condition. Null when v0 cannot evaluate it. `job_failed` is true once a step
/// failed without continue-on-error.
pub fn evalCondition(cond: []const u8, job_failed: bool) ?bool {
    const c = std.mem.trim(u8, cond, " ");
    if (std.mem.eql(u8, c, "success()")) return !job_failed;
    if (std.mem.eql(u8, c, "always()")) return true;
    if (std.mem.eql(u8, c, "failure()")) return job_failed;
    if (std.mem.eql(u8, c, "cancelled()")) return false;
    return null;
}

/// A checkout step after its repository was fetched, or failed to be.
pub const Fetched = struct {
    /// The fetched tree (on the native backend, `"native"`: the tree is in the step's layer), or
    /// why it could not be fetched.
    result: union(enum) { dir: []const u8, failed: []const u8 },
    repo: []const u8,
    /// What was checked out, for the log (a short sha or the requested ref).
    ref_label: []const u8,
    /// Absolute directory inside the container.
    mount: []const u8,
    /// The ref the checkout stands for (`refs/heads/main`, `refs/pull/7/merge`, a bare name from
    /// `with: ref:`), or null for a sha or a repository's default branch. See
    /// `checkout.refCommands`.
    git_ref: ?[]const u8 = null,
    /// What was asked for, for the step's log: the URL, the ref or commit, the depth and tags.
    url: []const u8 = "",
    want: []const u8 = "",
    depth: u32 = 1,
    tags: bool = false,
    /// What fetched it, for the step's log: git in the job's image, or the repository's tarball
    /// (`Backend.fetchCheckout` sets it).
    fetched_with: []const u8 = "git",
    /// `sparse-checkout`'s patterns, empty for the whole tree, and whether they are directories
    /// (cone mode) or gitignore-style patterns.
    sparse: []const []const u8 = &.{},
    sparse_cone: bool = true,
    /// Set when the patterns were not applied: the repository's tarball has the whole tree, as
    /// actions/checkout's download without git has.
    sparse_unapplied: bool = false,
};

/// A step with its expressions evaluated, ready to become a script.
pub const Resolved = union(enum) {
    run: struct {
        script: []const u8,
        /// `bash`, `sh`, or null for the default.
        shell: ?[]const u8,
        working_directory: ?[]const u8,
        env: []const job_mod.EnvVar,
        /// Names of env variables whose values are secrets. The `i`th arrives in the
        /// sandbox as `ZIG_SECRET_<i>` and the script gives it its real name (any name works, see
        /// `secretAlias`).
        secret_env: []const []const u8 = &.{},
        /// Set for steps that must run every time (they use secrets or read run-specific values): a
        /// line with a per-run value, so the step never matches an earlier run's cache entry.
        always_run: ?[]const u8 = null,
        /// Write the event payload from the volatile ZIG_RUNNER_EVENT variable to
        /// GITHUB_EVENT_PATH.
        write_event: bool = false,
        /// Give this step `volatile_sentinel` in place of the run-specific values (see
        /// `Options.enforce_volatile`). Set for a step that is *not* always-run, where a real value
        /// would be one it could read without the runner knowing and be replayed with.
        withhold_volatile: bool = false,
        /// The script holds a secret, so its file (`scripts.scriptPath`) is written by the sandbox
        /// and removed after, instead of by the command, which the step's key records (#101).
        script_mounted: bool = false,
        /// One of the operator's job hooks (`steps/hooks.zig`): always run, its script bound
        /// read-only, and with the runner's environment, none of the job's.
        hook: bool = false,
        /// The working directory holds a secret, so it is a secret variable under this alias
        /// (`secretAlias`) and `working_directory` is null: in the command, its `cd` would be in
        /// the step's key (#102).
        working_directory_alias: ?[]const u8 = null,
        /// Whose job it is. A Forgejo job's `GITHUB_ACTION`, `GITHUB_ACTION_PATH`, `_REPOSITORY`
        /// and `_REF` each get a `FORGEJO_` twin with the same value, as forgejo-runner sets them
        /// (`act/runner/run_context.go`, `withGithubEnv`; docs/GITEA.md); and what is withheld from
        /// a step (`withhold_volatile`) is under the forge's own names too (`forgeCopy`).
        forge: job_mod.Forge = .github,
    },
    checkout: Fetched,
};

/// HOME in a Docker action's container, shared by the job's Docker actions, as GitHub mounts one
/// /github/home into each.
pub const docker_home = "/github/home";

/// Inputs as INPUT_<NAME> (upper case, spaces as underscores, as `@actions/core` reads them).
pub fn inputEnv(arena: Allocator, inputs: []const expr.Value.Entry) ![]const job_mod.EnvVar {
    const out = try arena.alloc(job_mod.EnvVar, inputs.len);
    for (inputs, out) |in, *dst| {
        const name = try std.ascii.allocUpperString(
            arena,
            try std.mem.replaceOwned(u8, arena, in.key, " ", "_"),
        );
        dst.* = .{
            .name = try std.fmt.allocPrint(arena, "INPUT_{s}", .{name}),
            .value = in.value.string,
        };
    }
    return out;
}

/// The inputs an action gets, for the log as GitHub shows them: every one with a value (given or
/// defaulted), in the action's order, then any it does not declare.
pub fn shownInputs(arena: Allocator, inputs: []const expr.Value.Entry) ![]const job_mod.EnvVar {
    var out: std.ArrayList(job_mod.EnvVar) = .empty;
    for (inputs) |in| if (in.value == .string and in.value.string.len > 0) {
        try out.append(arena, .{ .name = in.key, .value = in.value.string });
    };
    return out.items;
}

/// What a step ended as; `not_run` is a step that never started (an earlier one stopped the job).
pub const Outcome = enum { not_run, success, failure, skipped, cancelled };

/// How one step went, as `Result.steps` lists them.
pub const StepResult = struct {
    /// The step's display name with expressions evaluated; empty when it was never evaluated.
    name: []const u8 = "",
    /// Whether `continue-on-error` applied (evaluated), so a failure does not fail the job.
    continued: bool = false,
    outcome: Outcome = .not_run,
    exit_code: i32 = 0,
    started_ms: i64 = 0,
    completed_ms: i64 = 0,
    /// How long the job's priority paused the step (`Watch`): its `timeout-minutes` ran that
    /// much longer.
    paused_ms: i64 = 0,
};

/// A native job's teardown (`Backend.deinit`): the services, the cgroup, the network, the job's
/// directory and the store's eviction. The job's result does not depend on any of it, so
/// `runNative` can hand it to the caller to run after the result is reported. It holds the job's
/// slot, subnet, cgroup and store lock until it has run, so it must run before the caller starts
/// another job, and before the memory gate lets go of the job (`admission.Gate.ended`).
const Teardown = struct {
    backend: *Backend,
    arena: Allocator,
    phases: ?[]const u8 = null,
    done: bool = false,

    /// Tears the job down, once; later calls return the phases again. Cancel-protected inside,
    /// so a runner that is stopping still finishes it.
    pub fn run(t: *Teardown) ?[]const u8 {
        if (t.done) return t.phases;
        t.done = true;
        t.backend.deinit();
        t.phases = t.backend.timings.text(t.arena, null, .all) catch null;
        return t.phases;
    }

    /// What the rules dropped of the job's traffic, once `run` has.
    pub fn blocked(t: *const Teardown) ?nft.Blocked {
        return t.backend.blocked;
    }
};

/// How a job went: every step, the runner's own error if it had one, and the annotations.
pub const Result = struct {
    steps: []StepResult,
    /// Set when the runner itself failed, not a step (an image pull, the sandbox, a job native
    /// cannot run): what went wrong.
    runner_error: ?[]const u8,
    /// False if any step failed without continue-on-error, or the runner failed before running
    /// them.
    succeeded: bool,
    /// GitHub cancelled the job while it ran (a cancel in the UI, or the job's `timeout-minutes`).
    cancelled: bool = false,
    /// Actions' `pre` and `post` scripts that ran, as GitHub shows them: steps of their own.
    extra: []const ExtraStep = &.{},
    /// The first log step number not used (see `ExtraStep.log_step`); 0 means `steps.len + 1`.
    next_log_step: u32 = 0,
    /// The job's outputs, evaluated after its steps (see `job_mod.Job.outputs`), and what to log
    /// about them in "Complete job".
    outputs: []const job_mod.EnvVar = &.{},
    output_lines: []const []const u8 = &.{},
    /// `environment.url`, evaluated after the steps, for completejob; null when there is none or
    /// it was not set (see `environmentUrl`).
    environment_url: ?[]const u8 = null,
    annotations: []const Annotation = &.{},
    /// $GITHUB_STEP_SUMMARY per log step (index = log step - 1; empty when none was written).
    summaries: []const []const u8 = &.{},
    /// On the native backend: where the job's time went, phase by phase (`native/phases.zig`),
    /// its teardown included, for the runner's own log (.github/scripts/native-phases.sh).
    native_phases: ?[]const u8 = null,
    /// With `native_phases`: what the network's rules dropped of the job's traffic.
    blocked: ?nft.Blocked = null,
    /// With `Options.defer_teardown`, a native job's teardown not run yet: the caller runs it
    /// (`Teardown.run`) once it has reported the result, on every path out, and then has the
    /// phases. Null when the job is torn down.
    teardown: ?*Teardown = null,
    /// "Set up job" failed (an action could not be resolved), so no step ran.
    set_up_failed: bool = false,
};

/// An annotation and the log step it came from (mapped to GitHub's step number at completion).
pub const Annotation = struct { step: u32, an: commands.Annotation };

/// The largest answer to an exec's query read with its recorded output in it (`Exec.Recorded`): a
/// step served from the cache with more output than this is not replayed. The answer is held about
/// three times over while it is read and parsed, so this keeps a step's cost in the low tens of MB.
pub const max_recorded_bytes = 4 * 1024 * 1024;

/// A `pre` or `post` script that ran: a step of its own in GitHub's list ("Pre Run x@v1",
/// "Post Run x@v1"). Its lines are logged under `log_step`, a number after the job's own steps
/// (0 is "Set up job", 1..n the job's steps).
///
/// `started_hook` and `completed_hook` are the operator's (`steps/hooks.zig`), first and last.
pub const ExtraKind = enum { pre, post, initialize, stop, started_hook, completed_hook };

/// A step the runner adds to the job's own (see `ExtraKind`), shown to GitHub like any other.
pub const ExtraStep = struct {
    /// `initialize` and `stop` are "Initialize containers" and "Stop containers", which GitHub
    /// lists with the pre and post steps but numbers apart from them (see `upload.shownSteps`).
    kind: ExtraKind,
    name: []const u8,
    log_step: u32,
    outcome: Outcome,
    started_ms: i64,
    completed_ms: i64,
};

/// Log step numbers a job can use: its steps, at most one `pre` and one `post` each, and
/// "Initialize containers" and "Stop containers" for its services, and the runner's two hooks.
pub fn logSteps(n: usize) usize {
    return n * 3 + 5;
}

/// How `Watch` stops the running step: kills it, or warns it first with a signal.
pub const Control = struct {
    ptr: *anyopaque,
    /// Kills the running step, from another task; false when none was running. Null when there is
    /// no way to: steps then run to their end.
    abortFn: ?*const fn (ptr: *anyopaque) bool = null,
    /// Sends `sig` to every process of the running step, which goes on until it ends or `abort`
    /// ends it. Null when there is no way to: `Watch` then aborts at once.
    warnFn: ?*const fn (ptr: *anyopaque, sig: std.os.linux.SIG) Warned = null,
    /// The job's memory, looked at while a step runs (`memory_stall.Stall`): a step stalled at the
    /// job's memory limit is stopped as a memory kill would stop it. Null: never looked at.
    memory: ?*memory_stall.Stall = null,

    fn abort(c: Control) bool {
        return if (c.abortFn) |f| f(c.ptr) else false;
    }

    fn warn(c: Control, sig: std.os.linux.SIG) Warned {
        return c.warnFn.?(c.ptr, sig);
    }

    /// What `warnFn` found: nothing running; a step, now told; or a wait with no process to warn,
    /// ended as `abortFn` ends it.
    pub const Warned = enum { nothing, warned, ended };
};

/// Now, on the clock a job's deadlines are on (ms): a step's `timeout-minutes` and the job's cancel
/// limit are durations the runner counts itself (GitHub gives the cancel's as a span, not a time),
/// so they run on the awake clock, which NTP stepping the wall clock, a date set by hand or a VM's
/// resume never moves. A forward step of the wall clock would end every running step at once as
/// past its timeout; a backward one would put the kill off by as much. The wall clock is for
/// timestamps that are shown or sent (a step's `started_ms`).
pub fn deadlineNow(io: std.Io) i64 {
    return std.Io.Clock.awake.now(io).toMilliseconds();
}

/// Set by the runner when the job is cancelled (GitHub's `JobCancellation` message, GitHub no
/// longer having the job, or the runner stopping), read by the job.
pub const Cancel = struct {
    requested: std.atomic.Value(bool) = .init(false),
    /// When whatever still runs is stopped too (the grace period GitHub gives after a cancel), on
    /// `deadlineNow`'s clock; 0 for none.
    hard_deadline_ms: std.atomic.Value(i64) = .init(0),
    /// Why, for the job's log: the first reason given.
    why: std.atomic.Value(Why) = .init(.none),

    pub const Why = enum(u8) {
        none,
        github,
        runner_stopping,
        job_lost,
        /// The job ran past its `timeout-minutes` (Gitea and Forgejo leave that to the runner;
        /// GitHub enforces it itself, and cancels through the session).
        job_timeout,

        fn text(why: Why) []const u8 {
            return switch (why) {
                .none, .github => "The job was cancelled",
                .runner_stopping => "The runner is stopping",
                .job_lost => "GitHub no longer has the job",
                .job_timeout => "The job exceeded its maximum execution time",
            };
        }
    };

    /// Cancels the job, with whatever still runs after it stopped at `hard_deadline_ms`. Called
    /// from the runner's tasks, possibly more than once (GitHub cancels, then the runner stops):
    /// the earliest deadline holds, so a later, longer grace period never extends a shorter one.
    pub fn request(c: *Cancel, hard_deadline_ms: i64) void {
        c.requestBecause(hard_deadline_ms, .github);
    }

    /// `request`, saying why when it was not GitHub's cancel.
    pub fn requestBecause(c: *Cancel, hard_deadline_ms: i64, why: Why) void {
        _ = c.why.cmpxchgStrong(.none, why, .acq_rel, .acquire);
        var cur = c.hard_deadline_ms.load(.acquire);
        while (cur == 0 or hard_deadline_ms < cur) {
            cur = c.hard_deadline_ms.cmpxchgWeak(cur, hard_deadline_ms, .acq_rel, .acquire) orelse
                break;
        }
        c.requested.store(true, .release);
    }
};

/// Stops a step that runs past its `timeout-minutes`, or that is running when the job is cancelled
/// and whose condition no longer holds (`survivesCancel`), by killing it (`Control.abort`). A
/// task of its own checks every 200 ms; `begin` and `end` bracket
/// each step, so an interrupt meant for one step never reaches the next.
///
/// A control that can warn a step (`Control.warnFn`, the native backend's) gets GitHub's ladder
/// first, whatever the reason for the stop (actions/runner `ProcessInvoker.cs`,
/// `CancelAndKillProcessTree`): SIGINT, SIGTERM `sigint_ms` later, the kill `sigterm_ms` after
/// that, each only if the step has not ended. The whole of it fits inside the job's cancel limit
/// (`ladderMs`), and a step that outlives the ladder is killed by `abort`, tried again on every
/// tick until something was there to kill. The timing lives here and not in the helper so that a
/// second cancel, which can only bring `Cancel.hard_deadline_ms` forward, shortens a ladder under
/// way. Everything here is on `deadlineNow`'s clock (the step's deadline, the job's limit, the
/// ladder), never the wall clock, so a wall clock stepped either way neither ends a step early nor
/// puts its kill off.
pub const Watch = struct {
    io: std.Io,
    control: Control,
    cancel: ?*Cancel,
    /// Where a step is told why it was stopped; the log's step is `step`.
    log: ?*JobLog = null,
    mu: std.Io.Mutex = .init,
    in_step: bool = false,
    /// The running step's log step, 0 when `begin` was not told one.
    step: u32 = 0,
    deadline_ms: i64 = 0,
    /// How long the job has been paused (priority freeze). A step's deadline moves by what this
    /// gained since `begin`, so a pause never eats its `timeout-minutes`; null: never paused.
    paused: ?admission.PauseClock = null,
    paused_base_ms: i64 = 0,
    /// How long the step that `end` ended was paused, for its `step-end:` line.
    last_paused_ms: i64 = 0,
    /// The running step keeps running through a cancel, until the grace period ends
    /// (`survivesCancel`).
    survives_cancel: bool = false,
    /// A cancel arrived while this step ran and its query is still to be aborted.
    cancel_pending: bool = false,
    cancel_seen: bool = false,
    interrupt: Interrupt = .none,
    /// The ladder under way; null when no step is being stopped.
    ladder: ?Ladder = null,
    /// Why the step was stopped for a memory stall (`memory_stalled`), its error line; until the
    /// next `begin`.
    stall_buf: [512]u8 = undefined,
    stall_len: usize = 0,
    done: std.atomic.Value(bool) = .init(false),

    /// `memory_stalled`: the job stalled at its memory limit (`Control.memory`), and the step was
    /// killed at once, as the kernel's OOM kill would have: a step that waits for memory cannot
    /// act on a signal.
    const Interrupt = enum { none, timed_out, cancelled, memory_stalled };

    /// `_sigintTimeout` and `_sigtermTimeout` in `ProcessInvoker.cs`, which are fixed there too.
    const sigint_ms = 7_500;
    const sigterm_ms = 2_500;
    const ladder_ms = sigint_ms + sigterm_ms;

    const Ladder = struct {
        started_ms: i64,
        terminated: bool = false,
    };

    /// A line for the step's log, written once `mu` is let go: a sink that blocks holds up this
    /// task, and so the next stage, but not `begin` or `end`.
    const Note = struct {
        step: u32 = 0,
        len: usize = 0,
        buf: [256]u8 = undefined,
    };

    pub fn begin(w: *Watch, step: u32, deadline_ms: i64, survives_cancel: bool) void {
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        w.beginLocked(step, w.pausedTotal(), deadline_ms, survives_cancel);
    }

    /// `begin` for a step given `timeout_ms` from now (0: none). The job's pause so far is read
    /// before the deadline is taken, so a pause under way as the step starts never takes from
    /// its timeout, however long the start waits for `mu` or the gate's lock: taken the other
    /// way round, the pause in that wait was in the base and not added to the deadline.
    pub fn start(w: *Watch, step: u32, timeout_ms: i64, survives_cancel: bool) void {
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        const base = w.pausedTotal();
        const deadline_ms = if (timeout_ms > 0) deadlineNow(w.io) + timeout_ms else 0;
        w.beginLocked(step, base, deadline_ms, survives_cancel);
    }

    fn beginLocked(w: *Watch, step: u32, paused_base_ms: i64, deadline_ms: i64, survives_cancel: bool) void {
        w.in_step = true;
        w.step = step;
        w.ladder = null;
        w.deadline_ms = deadline_ms;
        w.paused_base_ms = paused_base_ms;
        w.survives_cancel = survives_cancel;
        w.interrupt = .none;
        w.cancel_pending = false;
        w.stall_len = 0;
    }

    /// The error line of a step stopped for a memory stall (`end` returned `memory_stalled`).
    fn stallLine(w: *const Watch) []const u8 {
        return w.stall_buf[0..w.stall_len];
    }

    /// How the step was interrupted, if it was. A step past its timeout in a job since cancelled
    /// is cancelled, as GitHub tells them apart once the step has ended (`StepsRunner.cs`).
    pub fn end(w: *Watch) Interrupt {
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        w.last_paused_ms = if (w.in_step) w.pausedTotal() - w.paused_base_ms else 0;
        w.in_step = false;
        w.step = 0;
        w.ladder = null;
        w.deadline_ms = 0;
        w.survives_cancel = false;
        w.cancel_pending = false;
        defer w.interrupt = .none;
        const cancelled = if (w.cancel) |c| c.requested.load(.acquire) else false;
        return if (w.interrupt == .timed_out and cancelled) .cancelled else w.interrupt;
    }

    fn run(w: *Watch) void {
        while (!w.done.load(.acquire)) {
            w.io.sleep(.fromMilliseconds(200), .awake) catch return;
            w.tick(deadlineNow(w.io));
        }
    }

    /// One look, at `now` on `deadlineNow`'s clock.
    fn tick(w: *Watch, now: i64) void {
        var note: Note = .{};
        w.check(now, &note);
        if (note.len > 0) if (w.log) |log| log.append(note.step, note.buf[0..note.len]);
    }

    fn check(w: *Watch, now: i64, note: *Note) void {
        w.mu.lockUncancelable(w.io);
        defer w.mu.unlock(w.io);
        if (w.cancel) |c| {
            if (!w.cancel_seen and c.requested.load(.acquire)) {
                w.cancel_seen = true;
                w.cancel_pending = w.in_step and !w.survives_cancel;
            }
            const hard = c.hard_deadline_ms.load(.acquire);
            // Past the grace period nothing runs on: whatever is in flight is ended. A ladder
            // starts in time to end with it.
            if (w.cancel_seen and hard > 0 and now > hard - w.graceMs()) w.cancel_pending = true;
        }
        if (w.ladder) |*l| return w.climb(l, now, note);
        if (w.cancel_pending and w.stop(now, .cancelled, note)) {
            w.cancel_pending = false;
            return;
        }
        if (w.in_step and w.deadline_ms > 0 and now > w.deadline_ms + w.pausedSince() and
            w.stop(now, .timed_out, note))
        {
            w.deadline_ms = 0;
            return;
        }
        if (w.in_step and w.interrupt == .none) if (w.control.memory) |m| {
            const line = m.check(w.io, w.step, now, &w.stall_buf) orelse return;
            // Between two execs nothing runs to stop: the window goes on, and a stall that holds
            // is found again.
            if (!w.control.abort()) return;
            w.stall_len = line.len;
            w.interrupt = .memory_stalled;
        };
    }

    /// The job's whole paused time so far (0 where nothing can pause it).
    fn pausedTotal(w: *const Watch) i64 {
        return if (w.paused) |p| p.total() else 0;
    }

    /// What the running step has been paused for: its deadline is that much later.
    fn pausedSince(w: *const Watch) i64 {
        return @max(0, w.pausedTotal() - w.paused_base_ms);
    }

    /// What the control needs of the job's cancel limit to stop a step.
    fn graceMs(w: *const Watch) i64 {
        return if (w.control.warnFn != null) ladder_ms else 0;
    }

    /// How long a ladder begun at `started_ms` lasts: its full length, or less to end by the
    /// job's cancel limit. `Cancel.request` only ever brings the limit forward, so this never
    /// grows, and a second cancel shortens the ladder but cannot lengthen it.
    fn ladderMs(w: *const Watch, started_ms: i64) i64 {
        const c = w.cancel orelse return ladder_ms;
        const hard = c.hard_deadline_ms.load(.acquire);
        return if (hard > 0) @min(ladder_ms, hard - started_ms) else ladder_ms;
    }

    /// The ladder's last stage, in ms: its share of the whole when the job's limit cut it short.
    fn ladderTail(length_ms: i64) i64 {
        return @divTrunc(length_ms * sigterm_ms, ladder_ms);
    }

    /// Starts stopping what is running: its ladder, or at once when the control has none or the
    /// job's limit is already here. False when nothing was running.
    fn stop(w: *Watch, now: i64, why: Interrupt, note: *Note) bool {
        const length = w.ladderMs(now);
        if (w.control.warnFn == null or length <= 0) {
            if (!w.control.abort()) return false;
            w.say(note, "{s}: the step is stopped.", .{w.reason(why)});
        } else switch (w.control.warn(.INT)) {
            .nothing => return false,
            .ended => w.say(note, "{s}: the step is stopped.", .{w.reason(why)}),
            .warned => {
                w.ladder = .{ .started_ms = now };
                w.say(note, "{s}: stopping the step with SIGINT, then SIGTERM in {d} ms and " ++
                    "SIGKILL in {d} ms.", .{ w.reason(why), length - ladderTail(length), length });
            },
        }
        w.interrupt = why;
        return true;
    }

    /// The ladder's next stage, once it is due. Its kill stays due until there is something to
    /// kill: between two execs of a step there is not, and the next one must not run on.
    fn climb(w: *Watch, l: *Ladder, now: i64, note: *Note) void {
        const length = w.ladderMs(l.started_ms);
        const elapsed = now - l.started_ms;
        if (elapsed >= length) {
            if (!w.control.abort()) return;
            w.ladder = null;
            w.say(note, "The step did not stop: killing it.", .{});
            return;
        }
        if (l.terminated or elapsed < length - ladderTail(length)) return;
        // Between two execs there is no one to tell: the next exec is, as with SIGINT.
        switch (w.control.warn(.TERM)) {
            .nothing => return,
            .ended => {},
            .warned => w.say(note, "The step is still running: SIGTERM sent.", .{}),
        }
        l.terminated = true;
    }

    /// Why the step is being stopped, for its log.
    fn reason(w: *const Watch, why: Interrupt) []const u8 {
        if (why == .timed_out) return "The step ran past its timeout-minutes";
        if (w.survives_cancel) return "The job's cancel limit is near";
        const c = w.cancel orelse return Cancel.Why.github.text();
        return c.why.load(.acquire).text();
    }

    /// A line in the step's own log. Outside `begin` and `end` there is none to write to.
    fn say(w: *const Watch, note: *Note, comptime fmt: []const u8, args: anytype) void {
        if (w.log == null or w.step == 0) return;
        const text = std.fmt.bufPrint(&note.buf, fmt, args) catch return;
        note.step = w.step;
        note.len = text.len;
    }
};

/// Told when each step starts and finishes, so run state can be recorded at those transitions.
pub const Observer = struct {
    ptr: *anyopaque,
    startedFn: *const fn (ptr: *anyopaque, number: u32, name: []const u8, started_ms: i64) void,
    finishedFn: *const fn (ptr: *anyopaque, number: u32, result: StepResult) void,
    /// The steps the runner adds ("Pre ...", "Post ...", "Initialize containers", "Stop
    /// containers"), by log step (see `ExtraStep`); optional.
    extraStartedFn: ?*const fn (
        ptr: *anyopaque,
        kind: ExtraKind,
        log_step: u32,
        name: []const u8,
        started_ms: i64,
    ) void = null,
    extraFinishedFn: ?*const fn (ptr: *anyopaque, e: ExtraStep) void = null,
    /// Before the post steps: how many will run, and whether "Stop containers" follows (GitHub
    /// numbers them apart from the steps before, see `upload.shownSteps`).
    postsFn: ?*const fn (ptr: *anyopaque, posts: u32, stop: bool) void = null,

    fn started(o: Observer, number: u32, name: []const u8, started_ms: i64) void {
        o.startedFn(o.ptr, number, name, started_ms);
    }
    fn finished(o: Observer, number: u32, result: StepResult) void {
        o.finishedFn(o.ptr, number, result);
    }
};

/// How `run` runs a job: its image, user, native backend and the observer told of each step.
pub const Options = struct {
    observer: ?Observer = null,
    /// Where each step's `step-end:` line is written as the step ends (`steps/step_end.zig`); the
    /// caller logs them. Null: none.
    step_ends: ?*std.Io.Writer.Allocating = null,
    image: []const u8 = default_image,
    /// What the job is told of how its image was chosen, in "Set up job" ("": nothing).
    image_note: []const u8 = "",
    /// The other Ubuntu releases that `warmNative` has ready besides `image`, for a runner whose
    /// labels name more than one.
    warm_too: []const ubuntu.Release = &.{},
    /// Installed into the image before the job (one cached exec). Used for the default image only,
    /// which has no git; a custom image is expected to bring what it needs.
    provision: bool = true,
    /// Pull the pre-provisioned default image where this build pins one, instead of provisioning
    /// (`RUNNER_PROVISIONED_IMAGE`); `provisioned_pins` is what it pins (tests give their own).
    provisioned_image: bool = true,
    provisioned_pins: @import("steps/provisioned.zig").Pins = @import("steps/provisioned.zig").pinned,
    /// How long the job has been paused by its priority: its steps' deadlines move by it
    /// (`Watch.paused`) and "Complete job" says it. `runNative` gives the job's gate's; tests give
    /// their own.
    pause: ?admission.PauseClock = null,
    /// Key under which output lines are written to the sink.
    sink_job_id: u64 = 0,
    /// The name the runner registered under (`runner.name`, RUNNER_NAME).
    runner_name: []const u8 = "zig-runner",
    /// What runs JavaScript actions.
    js_runtime: config.JsRuntime = .bun,
    /// Mount `package_cache_dirs` from persistent cache volumes, scoped to the repository. The
    /// runner turns this on (`RUNNER_PACKAGE_CACHES`, on by default).
    package_caches: bool = false,
    /// `Config.tool_trees`: "Set up job" checks the tool cache's trees and hands steps their
    /// digests (`Backend.checkToolTrees`). Off here, on in the runner.
    tool_trees: bool = false,
    /// The runner vouches for the job (`trust.vouches`): its package caches and output-key store
    /// are the repository's shared `repo` volumes. Otherwise they are `untrusted` ones (see
    /// `packageCacheScope`).
    trusted: bool = false,
    /// Give a step that did not name a run-specific value `volatile_sentinel` instead of the real
    /// one, and `withheld_event` instead of the event payload. On by default: without it, such a step is replayed with an
    /// earlier run's value: withholding it discharges the one hypothesis behind step caching that
    /// the runner can discharge rather than assume (docs/SPEC.md).
    /// `RUNNER_ENFORCE_VOLATILE=false` restores GitHub's behaviour for a workflow that needs it.
    enforce_volatile: bool = true,
    /// Reuse unchanged steps' results across runs (see `volatile_env`). The runner turns this on
    /// (`RUNNER_STEP_CACHE`, on by default).
    step_cache: bool = false,
    /// Who steps run as in the default image (provisioned; see `runner_user`).
    step_user: config.StepUser = .root,
    /// `Config.uv_env_in_cache`: uv's project environment goes inside its cache volume, in jobs
    /// whose steps are not cached (see `uvEnvFor`).
    uv_env_in_cache: bool = true,
    /// `Config.zig_local_cache`: Zig's local cache goes in a cache volume of its own.
    zig_local_cache: bool = false,
    /// `Config.zig_local_cache_max_mb`: past it, Zig's local cache starts over in a new generation
    /// (`set_up.rollZigLocal`). 0, the default here, keeps it in the volume's root, unbounded.
    zig_local_cache_max_mb: u32 = 0,
    /// `Config.cargo_target_cache`: the workspace's cargo target directories are kept between
    /// jobs (`Backend.takeCargoTargets`).
    cargo_target_cache: bool = false,
    /// `Config.cargo_target_cache_max_mb`: past it, a kept target directory starts over. 0, the
    /// default here, keeps it whatever its size.
    cargo_target_cache_max_mb: u32 = 0,
    /// `Config.zig_seeds`: the verified Zig releases Zig jobs' global cache is seeded from (see
    /// `Backend.buildSeed`); empty for none.
    zig_seeds: []const config.ZigSeed = &.{},
    /// `Config.zig_seeds_unverified`: releases left unseeded because they did not verify.
    zig_seeds_unverified: []const []const u8 = &.{},
    /// `Config.zig_seed_registry`: told the Zig versions a `repo` job's tool cache holds.
    zig_seed_registry: ?*zig_release.Registry = null,
    /// The operator's job hooks (`Config.hooks`).
    hooks: hooks.Paths = .{},
    /// Set by the runner when GitHub cancels the job.
    cancel: ?*Cancel = null,
    /// The native backend's configuration (`Backend.configFor`); null fails every job, saying
    /// the runner is not set to run jobs natively.
    native: ?Backend.Config = null,
    /// A native job is not torn down before `run` returns: its result carries the teardown
    /// (`Result.teardown`), for the caller to run after reporting it.
    defer_teardown: bool = false,
    /// What "Set up job" says of the job's ids (set by `runNative`, `Backend.idsNote`).
    backend_note: ?[]const u8 = null,
    /// Backs the native backend's long-lived buffers and tasks; must be thread-safe.
    gpa: Allocator = std.heap.smp_allocator,
    /// Tests: the first wait before a remote action's fetch is tried again (`fetch_retry.zig`).
    test_fetch_backoff_ms: i64 = @import("steps/fetch_retry.zig").default_base_ms,
    /// Tests: this job's `ran_env` value instead of a random one.
    test_ran_marker: ?[]const u8 = null,
    /// Tests: what a minute of `timeout-minutes` is, in ms.
    test_timeout_unit_ms: i64 = std.time.ms_per_min,
};

/// The first value under `key` anywhere in `v` (searched depth first), or null.
pub fn jsonFind(v: std.json.Value, key: []const u8) ?std.json.Value {
    if (v != .object) return null;
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, key)) return e.value_ptr.*;
        if (jsonFind(e.value_ptr.*, key)) |f| return f;
    }
    return null;
}

/// `jsonFind`, when what it finds is a string.
pub fn jsonFindString(v: std.json.Value, key: []const u8) ?[]const u8 {
    const f = jsonFind(v, key) orelse return null;
    return if (f == .string) f.string else null;
}

// --- secrets in the environment ---

/// Whether a value contains a secret. Such env values reach the step as secret variables, under
/// an alias (`scripts.secretAlias`), so they are not written into the command (which the step's
/// key records, and any user on the host could read on its command line). Very short secret values
/// are ignored: they would match unrelated text.
pub fn containsSecret(job: job_mod.Job, value: []const u8) bool {
    for (job.secrets) |sec|
        if (sec.len >= min_secret_len and std.mem.indexOf(u8, value, sec) != null) return true;
    return false;
}

/// The shortest secret or mask that a value is checked for: a shorter one would match unrelated
/// text.
const min_secret_len = 3;

/// Whether a value contains a secret (`containsSecret`) or a value the job's steps masked so far
/// (`::add-mask::`, through `sh`; none before the first step). A step can pass a masked value on
/// through GITHUB_ENV, and it is then as secret as the job's own (#101).
pub fn holdsSecret(job: job_mod.Job, sh: ?*JobLog, value: []const u8) bool {
    if (containsSecret(job, value)) return true;
    const log = sh orelse return false;
    return log.holdsSecret(value, min_secret_len);
}

/// A secret-bearing variable: its name, and the id (`Secrets`) its value goes by.
pub const SecretRef = struct { name: []const u8, id: []const u8 };

/// The job's secret values, each named once per job (`zig-secret-<n>`) however many steps use it
/// (the job token reaches every action, a step's secret env every run of it). The native backend
/// hands each step the value its name stands for (`Backend.execScript`), so no value is written
/// into a script or a key.
pub const Secrets = struct {
    /// Secrets named so far.
    counter: u32 = 0,
    ids: std.StringHashMapUnmanaged([]const u8) = .empty,

    /// The values in `plaintexts` not registered yet, each once.
    pub fn missing(s: *const Secrets, arena: Allocator, plaintexts: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (plaintexts) |p| {
            if (s.ids.contains(p)) continue;
            for (out.items) |o| {
                if (std.mem.eql(u8, o, p)) break;
            } else try out.append(arena, p);
        }
        return out.items;
    }

    /// Names the values not named yet.
    pub fn register(
        s: *Secrets,
        arena: Allocator,
        plaintexts: []const []const u8,
        err_msg: *[]const u8,
    ) !void {
        _ = err_msg;
        for (try s.missing(arena, plaintexts)) |p| {
            s.counter += 1;
            try s.ids.put(arena, p, try std.fmt.allocPrint(arena, "zig-secret-{d}", .{s.counter}));
        }
    }
};

/// `plaintext`'s id (`Secrets`), named if it is not yet.
pub fn newSecret(
    arena: Allocator,
    secrets: *Secrets,
    plaintext: []const u8,
    err_msg: *[]const u8,
) ![]const u8 {
    try secrets.register(arena, &.{plaintext}, err_msg);
    return secrets.ids.get(plaintext).?;
}

/// Splits env into plain variables and secret-bearing ones (`holdsSecret`, named in `secrets`).
pub fn splitEnv(
    arena: Allocator,
    job: job_mod.Job,
    sh: ?*JobLog,
    secrets: *Secrets,
    env: []const job_mod.EnvVar,
    plain: *std.ArrayList(job_mod.EnvVar),
    secret: *std.ArrayList(SecretRef),
    err_msg: *[]const u8,
) !void {
    var values: std.ArrayList([]const u8) = .empty;
    for (env) |e| if (holdsSecret(job, sh, e.value)) try values.append(arena, e.value);
    try secrets.register(arena, values.items, err_msg);
    for (env) |e| {
        if (holdsSecret(job, sh, e.value)) {
            try secret.append(arena, .{ .name = e.name, .id = secrets.ids.get(e.value).? });
        } else {
            try plain.append(arena, e);
        }
    }
}

// --- running a job ---

/// Runs `job` to its end on the native backend (`opts.native`) and returns how each step went. A
/// job the backend or the machine cannot run fails before any step, saying why.
pub fn run(
    arena: Allocator,
    io: std.Io,
    opts: Options,
    job: job_mod.Job,
    log: *sink.LogSink,
) !Result {
    const cfg = opts.native orelse
        return failNotNative(arena, io, opts, job, log, "this runner is not set to run jobs natively.");
    // What the job uses, then what this machine can do (found once per process).
    const why = Backend.unsupported(io, job, opts, cfg) orelse
        try docker_action.unsupported(arena, opts.gpa, io, job, cfg) orelse
        try Backend.usable(arena, io, opts.gpa, cfg);
    if (why) |w| {
        const note = try std.fmt.allocPrint(arena, "{s}.", .{w});
        logfmt.warn("job_not_native", "why={f}", .{logfmt.q(note)});
        return failNotNative(arena, io, opts, job, log, note);
    }
    return runNative(arena, io, opts, cfg, job, log);
}

/// A job the native backend cannot run: fails before any step, saying why (`why`, a sentence),
/// rather than running anywhere else.
fn failNotNative(
    arena: Allocator,
    io: std.Io,
    opts: Options,
    job: job_mod.Job,
    log: *sink.LogSink,
    why: []const u8,
) !Result {
    const results = try arena.alloc(StepResult, job.steps.len);
    @memset(results, .{});
    var sh = try jobLogFor(arena, io, opts, job, log);
    defer sh.flush();
    return fail(&sh, results, try std.fmt.allocPrint(arena, "this job cannot run natively: {s} " ++
        "zig-runner runs steps natively only (its Dagger backend is gone).", .{why}));
}

/// The job on the native backend (`native/Backend.zig`). The step cache is the native layer
/// store's (`native/Store.zig`). What the native backend has no counterpart for yet is off for the
/// job: output keys, and the tool cache's checked trees (a replayed step that points into the tool
/// cache's volume runs again, `Exec.tool_cache`). They are caches, so a job's results do not depend
/// on them. The cache volumes, Zig's local cache and seeds are the backend's own
/// (`native/volumes.zig`): off here for the shared code, and handed to the backend as they were.
fn runNative(
    arena: Allocator,
    io: std.Io,
    opts_in: Options,
    cfg: Backend.Config,
    job: job_mod.Job,
    log: *sink.LogSink,
) !Result {
    var opts = opts_in;
    opts.package_caches = false;
    opts.zig_local_cache = false;
    opts.cargo_target_cache = false;
    opts.zig_seeds = &.{};
    opts.zig_seeds_unverified = &.{};
    opts.zig_seed_registry = null;
    opts.tool_trees = false;
    const results = try arena.alloc(StepResult, job.steps.len);
    @memset(results, .{});
    var sh = try jobLogFor(arena, io, opts, job, log);
    defer sh.flush();
    // After the last step: each replayed step's log ends with the note.
    defer noteReusedSteps(&sh, native_reused_note);
    // What failed and on which path, as "Set up job" says it (`Backend.initWhy`).
    var why: []const u8 = "";
    const made = Backend.initWhy(arena, io, opts.gpa, cfg, &why) catch |e| {
        // No memory: the job ends with the error, as anywhere else.
        if (e == error.OutOfMemory) return e;
        // A cancel, the task's or GitHub's, is not a set-up that failed.
        if (stoppedSetUp(opts, e)) return stoppedBeforeSteps(io, &sh, results);
        const what = if (why.len > 0) why else @errorName(e);
        // A job that would have no limits (P4, P5's `job_limits`, #367; `Backend.jobCgroup` says
        // why).
        if (e == error.NoJobLimits) return try fail(&sh, results, try std.fmt.allocPrint(
            arena,
            "this job cannot run natively: {s}.",
            .{what},
        ));
        // Its store, cgroup, slot, resolver or network could not be made.
        return try fail(&sh, results, try std.fmt.allocPrint(
            arena,
            "this job cannot run natively: the native set-up failed (could not make the job's " ++
                "sandbox: {s}).",
            .{what},
        ));
    };
    // In the arena, so the teardown can outlive this call (`Teardown`).
    const b = try arena.create(Backend);
    b.* = made;
    var teardown: Teardown = .{ .backend = b, .arena = arena };
    // Once: after the steps, here or when the caller says (`Options.defer_teardown`), or on an
    // error.
    var handed_over = false;
    defer if (!handed_over) {
        _ = teardown.run();
    };
    b.caches = .of(opts_in);
    // The runtime its JavaScript actions get, for the preload in the base (`native/actions.zig`).
    b.js_runtime = opts.js_runtime;
    b.cancel = opts.cancel;
    // Which ids the job's steps have, as "Set up job" says (`Backend.idsNote`).
    opts.backend_note = try b.idsNote(arena);
    var result = runSteps(arena, io, opts, job, &sh, results, b.control(), b) catch |e| switch (e) {
        // What its `uses:` actions are is known once they are fetched, in the job's image as the
        // base pulled and provisioned it, and the base itself can fail to be made: either way
        // before anything is logged (`native/actions.zig`, `Backend.base`).
        error.NotNative => return try fail(&sh, results, try std.fmt.allocPrint(
            arena,
            "this job cannot run natively: {s}. zig-runner runs steps natively only (its Dagger " ++
                "backend is gone).",
            .{b.not_native},
        )),
        else => return e,
    };
    if (opts.defer_teardown) {
        // The caller reports the result first and runs the teardown after (`Teardown.run`). The
        // arena is the caller's, and lives until it has.
        const kept = try arena.create(Teardown);
        kept.* = teardown;
        handed_over = true;
        result.teardown = kept;
        return result;
    }
    result.native_phases = teardown.run();
    result.blocked = teardown.blocked();
    return result;
}

/// Whether a native set-up that failed with `e`, before any step ran, was stopped rather than
/// failed: by the task's cancel (`error.Canceled`, or `error.Stopped`, which a wait that took it
/// re-arms it for), or by GitHub's while it ran. Such a job is not said to have failed: see
/// `stoppedBeforeSteps`.
fn stoppedSetUp(opts: Options, e: anyerror) bool {
    if (e == error.Canceled or e == error.Stopped) return true;
    if (opts.cancel) |c| if (c.requested.load(.acquire)) return true;
    return false;
}

/// The end of a job stopped before it had a sandbox for its steps (`stoppedSetUp`): the task's
/// cancel goes on up as `error.Canceled`, whoever took it first having re-armed it, and GitHub's
/// ends the job cancelled, with nothing of it run and no error of the runner's.
fn stoppedBeforeSteps(io: std.Io, sh: *JobLog, results: []StepResult) !Result {
    try io.checkCancel();
    sh.flush();
    return .{ .steps = results, .runner_error = null, .succeeded = false, .cancelled = true };
}

/// What every task of a job shares: the log, and one slot per log step — the job's steps, then
/// their `pre` and `post` scripts (see `ExtraStep`) — for live lines, endings, commands, replays
/// and counts, plus a buffer per service for its output.
fn jobLogFor(
    arena: Allocator,
    io: std.Io,
    opts: Options,
    job: job_mod.Job,
    log: *sink.LogSink,
) !JobLog {
    const n = logSteps(job.steps.len);
    const live = try arena.alloc(std.atomic.Value(u32), n);
    const ended = try arena.alloc(std.atomic.Value(bool), n);
    for (live, ended) |*l, *e| {
        l.* = .init(0);
        e.* = .init(false);
    }
    const replayed_steps = try arena.alloc(bool, n);
    @memset(replayed_steps, false);
    const step_commands = try arena.alloc(JobLog.StepCommands, n);
    @memset(step_commands, .{});
    const line_counts = try arena.alloc(u32, n);
    @memset(line_counts, 0);
    const service_logs = try arena.alloc(std.ArrayList([]const u8), job.services.len);
    @memset(service_logs, .empty);
    const service_dropped = try arena.alloc(u32, job.services.len);
    @memset(service_dropped, 0);
    const mark = mark: {
        var raw: [12]u8 = undefined;
        io.random(&raw);
        break :mark try arena.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
    };
    return .{
        .io = io,
        .arena = arena,
        .log = log,
        .sink_job_id = opts.sink_job_id,
        .live_lines = live,
        .ended = ended,
        .mark = mark,
        .commands = step_commands,
        .replayed_steps = replayed_steps,
        .line_counts = line_counts,
        .service_logs = service_logs,
        .service_dropped = service_dropped,
        .step_debug = stepDebug(arena, job),
        .workspace = try jobWorkspace(arena, job),
    };
}

/// Told by `warmNative` before it makes anything: false gives up (a stop came while it waited for
/// the memory gate), so nothing holds what this hands out.
pub const Ready = struct {
    ptr: *anyopaque,
    readyFn: *const fn (ptr: *anyopaque) bool,
};

/// The native pre-warm (`Backend.warm`): the image's pull and provisioning and the Zig cache
/// seeds, made in a sandbox's job directory and cgroup of their own with no job, as a job makes
/// them, so the first job on an empty store finds them. `ready` is told first (the memory gate)
/// and false gives up; `opts.cancel` stops a build under way. On failure the message is in
/// `err_msg`.
pub fn warmNative(
    arena: Allocator,
    io: std.Io,
    opts: Options,
    ready: Ready,
    err_msg: *[]const u8,
) anyerror!Backend.Warmed {
    const cfg = opts.native orelse return error.NeedsNative;
    // What a job asks first: a machine that cannot run native steps has nothing to warm.
    if (try Backend.usable(arena, io, opts.gpa, cfg)) |no| {
        err_msg.* = no;
        return error.NativeUnusable;
    }
    if (!ready.readyFn(ready.ptr)) return error.Cancelled;
    var why: []const u8 = "";
    var b = Backend.initWhy(arena, io, opts.gpa, cfg, &why) catch |e| {
        // A cancel (the runner's stop) leaves nothing to say of the warm.
        if (e != error.Canceled) err_msg.* = if (why.len > 0) why else @errorName(e);
        return e;
    };
    defer b.deinit();
    b.cancel = opts.cancel;
    // A stop kills the sandbox that is building, as it does a step.
    var watch: Watch = .{ .io = io, .control = b.control(), .cancel = opts.cancel };
    watch.begin(0, 0, false);
    var watching = io.concurrent(Watch.run, .{&watch}) catch null;
    defer if (watching) |*f| {
        watch.done.store(true, .release);
        f.cancel(io);
    };
    const image = resolveImage(opts.image);
    const provision = opts.provision and ubuntu.Release.of(image) != null;
    return b.warm(.{
        .image = image,
        .too = if (opts.provision) opts.warm_too else &.{},
        .provision = provision,
        .as_runner = provision and opts.step_user == .runner,
        .seeds = if (opts.package_caches) opts.zig_seeds else &.{},
    }, err_msg);
}

/// actions/checkout's inputs and defaults, in its order, for the step's log header (the token is
/// the job's GITHUB_TOKEN, a secret; `repository` is the job's).
const checkout_defaults = [_][2][]const u8{
    .{
        "repository",
        "",
    },
    .{ "token", "***" },
    .{ "ssh-strict", "true" },
    .{
        "ssh-user",
        "git",
    },
    .{ "persist-credentials", "true" },
    .{ "clean", "true" },
    .{
        "sparse-checkout-cone-mode",
        "true",
    },
    .{ "fetch-depth", "1" },
    .{ "fetch-tags", "false" },
    .{
        "show-progress",
        "true",
    },
    .{ "lfs", "false" },
    .{ "submodules", "false" },
    .{ "set-safe-directory", "true" },
};

/// Opens a `run:` step's log as GitHub's runner does: the command folded away with its shell and
/// the env it gets (workflow, job and step `env:`, and GITHUB_ENV; secret values are masked by the
/// log).
fn logRunHeader(
    arena: Allocator,
    sh: *JobLog,
    num: u32,
    script: []const u8,
    shell: ?[]const u8,
    env: []const job_mod.EnvVar,
) !void {
    sh.append(num, try std.fmt.allocPrint(arena, "##[group]Run {s}", .{firstLine(script)}));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, script, "\n"), '\n');
    while (lines.next()) |l| sh.append(num, l);
    sh.append(num, try shellLine(arena, shell));
    if (env.len > 0) {
        sh.append(num, "env:");
        for (env) |e| sh.append(
            num,
            try std.fmt.allocPrint(arena, "  {s}: {s}", .{ e.name, firstLine(e.value) }),
        );
    }
    sh.append(num, "##[endgroup]");
}

/// What GitHub's runner logs when a script exits non-zero (ScriptHandler.cs ~354). Nothing for a
/// step a workflow or file command failed: that failure is the step's `CommandResult`, merged in
/// after the process (StepsRunner.cs ~348), and its own error line already says why.
pub fn logExitCode(sh: *JobLog, num: u32, out: Exec.Out) void {
    if (out.code == 0 or out.command_failed) return;
    sh.errorLine(
        num,
        std.fmt.allocPrint(sh.arena, "Process completed with exit code {d}.", .{out.code}) catch
            return,
    );
}

/// The `env` context a step sees: the job's (workflow, job, GITHUB_ENV), then the step's own.
pub fn envContext(
    arena: Allocator,
    job_env: []const job_mod.EnvVar,
    step_env: []const job_mod.EnvVar,
) ![]const job_mod.EnvVar {
    var out: std.ArrayList(job_mod.EnvVar) = .empty;
    try out.appendSlice(arena, job_env);
    for (step_env) |e| try Evaluator.putEnv(arena, &out, e.name, e.value);
    return out.items;
}

/// A `run:` step's script, shell and working directory, evaluated, with its header logged as GitHub
/// logs it. Null when evaluation failed: the step has been failed and recorded, and the loop moves
/// on.
fn prepareScript(
    x: *Exec,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    coe: bool,
    sc1: expr.Scope,
    step_env: []const job_mod.EnvVar,
    plain_step_env: []const job_mod.EnvVar,
    sc: @FieldType(job_mod.Action, "script"),
) !?Resolved {
    const arena = x.arena;
    const ev = x.ev;
    const script = ev.render(sc.script, sc1) catch {
        const msg = try std.fmt.allocPrint(arena, "could not evaluate the script: {s}", .{ev.diag});
        try failStep(ev, x.sh, x.observer, step, res, num, msg, coe);
        return null;
    };
    // `defaults.run` fills in a shell the step leaves out or empty, and a working directory it
    // leaves out (actions/runner src/Runner.Worker/Handlers/ScriptHandler.cs 155-180).
    // An expression in either that cannot be evaluated fails the step, as the script's does:
    // GitHub's runner evaluates them with the step's inputs (`EvaluateStepInputs`).
    const own_shell: ?[]const u8 = if (sc.shell) |t| ev.render(t, sc1) catch {
        const msg = try std.fmt.allocPrint(arena, "could not evaluate shell: {s}", .{ev.diag});
        try failStep(ev, x.sh, x.observer, step, res, num, msg, coe);
        return null;
    } else null;
    const shell = if (own_shell != null and own_shell.?.len > 0) own_shell else x.default_shell;
    if (shell) |sh_name| if (!job_mod.validShell(sh_name)) {
        try failStep(
            ev,
            x.sh,
            x.observer,
            step,
            res,
            num,
            try job_mod.unsupportedShell(arena, sh_name),
            coe,
        );
        return null;
    };
    const wd: ?[]const u8 = if (sc.working_directory) |t| ev.render(t, sc1) catch {
        const msg = try std.fmt.allocPrint(
            arena,
            "could not evaluate working-directory: {s}",
            .{ev.diag},
        );
        try failStep(ev, x.sh, x.observer, step, res, num, msg, coe);
        return null;
    } else x.default_working_directory;
    try logRunHeader(
        arena,
        x.sh,
        num,
        script,
        shell,
        try envContext(arena, ev.job_env.items, step_env),
    );
    return .{ .run = .{
        .script = script,
        .shell = shell,
        .working_directory = wd,
        .env = plain_step_env,
    } };
}

/// The built-in checkout: its inputs evaluated and logged as GitHub logs an action's, then the
/// repository fetched. Null when the inputs could not be evaluated, were unsupported, or the fetch
/// failed: the step has been failed and recorded, and the loop moves on.
fn prepareCheckout(
    x: *Exec,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    coe: bool,
    sc1: expr.Scope,
    step_env: []const job_mod.EnvVar,
    inputs: []const job_mod.Input,
) !?Fetched {
    const arena = x.arena;
    const ev = x.ev;
    const sh = x.sh;
    const rendered = ev.renderEnv(inputs, sc1) catch {
        const msg = try std.fmt.allocPrint(
            arena,
            "could not evaluate the checkout inputs: {s}",
            .{ev.diag},
        );
        try failStep(ev, sh, x.observer, step, res, num, msg, coe);
        return null;
    };
    try logCheckoutHeader(x, num, step, rendered, step_env);
    const co = switch (try job_mod.checkoutFromInputs(arena, try job_mod.workspaceRelative(arena, rendered, ev.workspace))) {
        .ok => |c| c,
        .unsupported => |why| {
            try failStep(ev, sh, x.observer, step, res, num, why, coe);
            return null;
        },
    };
    const f = try x.native.fetchCheckout(x, co, num);
    if (f.result == .failed) {
        try failStep(ev, sh, x.observer, step, res, num, f.result.failed, coe);
        return null;
    }
    return f;
}

/// As GitHub opens an action's log: the action, the inputs the workflow gave it, then
/// actions/checkout's defaults (the same in v4 to v6), then the env.
fn logCheckoutHeader(
    x: *Exec,
    num: u32,
    step: job_mod.Step,
    rendered: []const job_mod.EnvVar,
    step_env: []const job_mod.EnvVar,
) !void {
    const arena = x.arena;
    const sh = x.sh;
    const uses = if (step.uses.len > 0) step.uses else "actions/checkout";
    sh.append(num, try std.fmt.allocPrint(arena, "##[group]Run {s}", .{uses}));
    sh.append(num, "with:");
    for (rendered) |in| sh.append(
        num,
        try std.fmt.allocPrint(arena, "  {s}: {s}", .{ in.name, firstLine(in.value) }),
    );
    for (checkout_defaults) |d| {
        const given = for (rendered) |in| (if (std.mem.eql(
            u8,
            in.name,
            d[0],
        )) break true) else false;
        if (given) continue;
        const value = if (std.mem.eql(u8, d[0], "repository")) x.job.github.repository else d[1];
        sh.append(num, try std.fmt.allocPrint(arena, "  {s}: {s}", .{ d[0], value }));
    }
    const co_env = try envContext(arena, x.ev.job_env.items, step_env);
    if (co_env.len > 0) {
        sh.append(num, "env:");
        for (co_env) |e| sh.append(
            num,
            try std.fmt.allocPrint(arena, "  {s}: {s}", .{ e.name, firstLine(e.value) }),
        );
    }
    sh.append(num, "##[endgroup]");
}

/// One step of the job: its condition, env and timeout evaluated, then run as a script, a checkout,
/// an action or an image, and recorded. Null means the loop moves to the next step — the step ran,
/// was skipped, or was failed and recorded; a Result means the runner failed and the job is over.
fn runStep(
    x: *Exec,
    watch: *Watch,
    cancel: ?*Cancel,
    results: []StepResult,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
) !?Result {
    const ev = x.ev;
    const arena = x.arena;
    res.name = step.name;
    if (cancel) |c| if (c.requested.load(.acquire)) {
        ev.cancelled = true;
    };
    // 1. Step env, with the job env visible. GitHub's runner evaluates it before the condition,
    // so `if:` sees it, and an error fails the step whatever its condition says
    // (`StepsRunner.cs` ~114-139).
    ev.diag = "";
    const sc0 = try ev.scope(&.{});
    const step_env = ev.renderEnv(step.env, sc0) catch {
        const msg = try std.fmt.allocPrint(arena, "could not evaluate env: {s}", .{ev.diag});
        // Not continued: GitHub completes the step as failed here (`StepsRunner.cs` ~131-138)
        // and never reaches `ApplyContinueOnError`, which only `RunStepAsync` calls (~353).
        try failStep(ev, x.sh, x.observer, step, res, num, msg, false);
        return null;
    };
    const sc1 = try ev.scope(step_env);

    // 2. The name and condition, with the step env visible; then continue-on-error and the
    // step's own inputs.
    if (!try stepCondition(x, step, res, num, sc1)) return null;
    const coe = std.mem.eql(u8, ev.render(step.continue_on_error, sc1) catch "false", "true");
    res.continued = coe;
    const written: ?[]const u8 = if (step.timeout_minutes) |t| ev.render(t, sc1) catch null else null;
    const minutes_ms = timeoutMs(written);
    const timeout_ms = @divTrunc(minutes_ms, std.time.ms_per_min) *| x.timeout_unit_ms;
    // GitHub's message on a timeout names the whole minutes it waited.
    const limit: ?[]const u8 = if (minutes_ms > 0)
        try std.fmt.allocPrint(arena, "{d}", .{@divTrunc(minutes_ms, 60_000)})
    else
        written;

    // Env that carries a secret reaches the step under an alias (`scripts.secretAlias`), the rest
    // in the script.
    var plain: std.ArrayList(job_mod.EnvVar) = .empty;
    var secret: std.ArrayList(SecretRef) = .empty;
    x.splitStepEnv(step_env, &plain, &secret) catch |e| {
        const msg = try std.fmt.allocPrint(arena, "the step's secrets could not be set up: {t}", .{e});
        try failStep(ev, x.sh, x.observer, step, res, num, msg, coe);
        return null;
    };

    const how: StepRun = .{
        .coe = coe,
        .timeout = limit,
        .timeout_ms = timeout_ms,
        .scope = sc1,
        .survives_cancel = try survivesCancel(ev, step.condition, step_env),
    };
    var resolved: Resolved = undefined;
    var mount_buf: [1]Mount = undefined;
    var mounts: []const Mount = &.{};
    switch (step.action) {
        .unsupported => |why| {
            try failStep(ev, x.sh, x.observer, step, res, num, why, coe);
            return null;
        },
        .script => |sc| {
            const env = plain.items;
            resolved = try prepareScript(x, step, res, num, coe, sc1, step_env, env, sc) orelse
                return null;
        },
        .checkout => |inputs| {
            const f = try prepareCheckout(x, step, res, num, coe, sc1, step_env, inputs) orelse
                return null;
            resolved = .{ .checkout = f };
            const dir = f.result.dir;
            mount_buf[0] = .{ .dir = .{ .path = f.mount, .id = dir, .owner = x.dir_owner } };
            mounts = &mount_buf;
        },
        .uses, .docker => {
            return runActionStep(x, watch, results, step, res, num, how, plain.items, secret.items);
        },
    }
    return runResolvedStep(x, watch, results, step, res, num, how, resolved, mounts, secret.items);
}

/// What a step runs under once its env is evaluated: continue-on-error, its timeout as written and
/// in milliseconds (0 for none), and the scope its expressions see.
const StepRun = struct {
    coe: bool,
    timeout: ?[]const u8,
    timeout_ms: i64,
    scope: expr.Scope,
    /// The step's condition still holds once the job is cancelled (`survivesCancel`).
    survives_cancel: bool,
};

/// Whether a step keeps running when the job is cancelled while it runs. GitHub's runner then
/// evaluates the step's condition again, with the job cancelled, and stops the step only when it
/// no longer holds or cannot be evaluated (`StepsRunner.cs` ~141-183): an `if: always()` or
/// `if: cancelled()` step runs on. Nothing the condition reads changes while the step runs but the
/// job's status, so it is evaluated here, before the step, with the job taken as cancelled.
fn survivesCancel(ev: *Evaluator, condition: []const u8, step_env: []const job_mod.EnvVar) !bool {
    const was = ev.cancelled;
    defer ev.cancelled = was;
    ev.cancelled = true;
    const diag = ev.diag;
    defer ev.diag = diag;
    return expr.evalCondition(ev.arena, condition, try ev.scope(step_env)) catch false;
}

/// `timeout-minutes` in milliseconds, whole minutes: GitHub's runner casts the number to an
/// `Int32` (`ConvertToStepTimeout` in PipelineTemplateConverter.cs), so `1.5` is one minute and
/// `0.5` no timeout at all. 0 when absent, unparsable or not positive. At most a year: a larger
/// number (`1e300`, `inf`) would not fit, and converting it panics.
fn timeoutMs(timeout: ?[]const u8) i64 {
    const t = timeout orelse return 0;
    const minutes = std.fmt.parseFloat(f64, std.mem.trim(u8, t, " ")) catch return 0;
    if (!(minutes >= 1)) return 0;
    return @intFromFloat(@trunc(@min(minutes, 366 * 24 * 60)) * 60_000);
}

test "timeoutMs reads timeout-minutes, and a number too large to hold is a year" {
    try std.testing.expectEqual(@as(i64, 0), timeoutMs(null));
    // Whole minutes, as GitHub's cast to an integer leaves them.
    try std.testing.expectEqual(@as(i64, 60_000), timeoutMs(" 1.5 "));
    try std.testing.expectEqual(@as(i64, 0), timeoutMs("0.5"));
    try std.testing.expectEqual(@as(i64, 120_000), timeoutMs("2.99"));
    try std.testing.expectEqual(@as(i64, 0), timeoutMs("-1"));
    try std.testing.expectEqual(@as(i64, 0), timeoutMs("nan"));
    const year: i64 = 366 * 24 * 60 * 60_000;
    try std.testing.expectEqual(year, timeoutMs("1e300"));
    try std.testing.expectEqual(year, timeoutMs("inf"));
}

/// The step's name and condition, evaluated in `sc` (the job env and the step's). False when the
/// step was skipped or its condition could not be evaluated: it has been recorded and the loop
/// moves on.
fn stepCondition(x: *Exec, step: job_mod.Step, res: *StepResult, num: u32, sc: expr.Scope) !bool {
    const ev = x.ev;
    const arena = x.arena;
    // Evaluated with `secrets` in scope, and shown on GitHub, in the live view and in the database.
    if (step.name_expr) |ne| res.name = try x.sh.redacted(arena, expr.evalString(arena, ne, sc) catch step.name);
    const should_run = expr.evalCondition(arena, step.condition, sc) catch {
        const msg = try std.fmt.allocPrint(
            arena,
            "could not evaluate the condition '{s}': {s}",
            .{ step.condition, ev.diag },
        );
        try failStep(ev, x.sh, x.observer, step, res, num, msg, false);
        return false;
    };
    if (!should_run) {
        res.outcome = .skipped;
        try ev.record(step, .skipped, false, &.{});
        if (x.observer) |o| o.finished(num, res.*);
        return false;
    }
    return true;
}

/// A `uses:` action or a `docker://` image step: timed, watched for its timeout, and recorded.
fn runActionStep(
    x: *Exec,
    watch: *Watch,
    results: []StepResult,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    how: StepRun,
    plain: []const job_mod.EnvVar,
    secret: []const SecretRef,
) !?Result {
    res.started_ms = std.Io.Clock.real.now(x.io).toMilliseconds();
    if (x.observer) |o| o.started(num, res.name, res.started_ms);
    watch.start(num, how.timeout_ms, how.survives_cancel);
    const ran = switch (step.action) {
        .uses => |u| x.runAction(num, u, how.scope, plain, secret, false),
        .docker => |d| x.runImageStep(num, d, how.scope, plain, secret),
        else => unreachable,
    };
    const intr = watch.end();
    res.paused_ms = watch.last_paused_ms;
    // However it ended, a step stopped was stopped, as on GitHub (`ThrowIfCancellationRequested`):
    // an exec's failure here, a Dockerfile's `RUN` for one, is the stop's doing.
    if (intr != .none) {
        _ = ran catch |e| if (e == error.Canceled) return e;
        try stepInterrupted(
            x.ev,
            x.sh,
            x.observer,
            step,
            res,
            num,
            how.coe,
            intr,
            how.timeout orelse "",
            watch.stallLine(),
        );
        return null;
    }
    const out = ran catch |e| {
        try runnerFailed(x, e);
        return try failOnRunner(x, x.observer, res, num, how.coe, results);
    };
    try recordOutcome(
        x,
        step,
        res,
        num,
        how.coe,
        if (out.failed) .failure else .success,
        out.exit_code,
        out.outputs,
    );
    return null;
}

/// A script or a checkout, resolved, run through `execScript`: timed, watched for its timeout, and
/// recorded. A checkout also queues its post step, as actions/checkout has one.
fn runResolvedStep(
    x: *Exec,
    watch: *Watch,
    results: []StepResult,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    how: StepRun,
    resolved: Resolved,
    mounts: []const Mount,
    secret: []const SecretRef,
) !?Result {
    res.started_ms = std.Io.Clock.real.now(x.io).toMilliseconds();
    if (x.observer) |o| o.started(num, res.name, res.started_ms);
    watch.start(num, how.timeout_ms, how.survives_cancel);
    const name = if (step.context_name.len > 0) step.context_name else step.id;
    const ran = x.execScript(num, num, resolved, name, secret, mounts);
    const intr = watch.end();
    res.paused_ms = watch.last_paused_ms;
    // However it ended, a step stopped was stopped, as on GitHub (`ThrowIfCancellationRequested`):
    // an exec's failure here, a Dockerfile's `RUN` for one, is the stop's doing.
    if (intr != .none) {
        _ = ran catch |e| if (e == error.Canceled) return e;
        try stepInterrupted(
            x.ev,
            x.sh,
            x.observer,
            step,
            res,
            num,
            how.coe,
            intr,
            how.timeout orelse "",
            watch.stallLine(),
        );
        return null;
    }
    const out = ran catch |e| {
        try runnerFailed(x, e);
        return try failOnRunner(x, x.observer, res, num, how.coe, results);
    };
    if (resolved == .run and out.code != 0) logExitCode(x.sh, num, out);
    // As actions/checkout, a post step once the checkout ran (see `Post.checkout`).
    if (resolved == .checkout) try appendCheckoutPost(x, num, res.name);
    try recordOutcome(
        x,
        step,
        res,
        num,
        how.coe,
        if (out.code == 0) .success else .failure,
        out.code,
        out.outputs,
    );
    return null;
}

/// What every step ends with: its times and outcome on the result, the evaluator told, the job
/// marked failed unless the step continues on error, and the observer told it finished.
/// A composite action's step whose condition was false, as `steps.<id>` sees it.
/// `s` with its expressions evaluated, itself when there is none or they fail, null for null.
/// A JavaScript action's script as a `run:` step: no shell, no working directory.
pub fn scriptRun(script: []const u8, env: []const job_mod.EnvVar) Resolved {
    return .{ .run = .{ .script = script, .shell = null, .working_directory = null, .env = env } };
}

/// The `steps` context entry of a step that did not run, so later conditions see it as skipped.
pub fn skippedStep(id: []const u8) StepCtx {
    return .{ .id = id, .outcome = "skipped", .conclusion = "skipped", .outputs = &.{} };
}

fn recordOutcome(
    x: *Exec,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    coe: bool,
    outcome: Outcome,
    exit_code: i32,
    outputs: []const job_mod.EnvVar,
) !void {
    res.completed_ms = std.Io.Clock.real.now(x.io).toMilliseconds();
    res.outcome = outcome;
    res.exit_code = exit_code;
    try x.ev.record(step, res.outcome, coe, outputs);
    if (res.outcome == .failure and !coe) x.ev.job_failed = true;
    if (x.observer) |o| o.finished(num, res.*);
}

fn appendCheckoutPost(x: *Exec, num: u32, name: []const u8) !void {
    try x.posts.append(x.arena, .{
        .num = num,
        .name = try std.fmt.allocPrint(x.arena, "Post {s}", .{name}),
        .act = undefined,
        .u = undefined,
        .script = "",
        .condition = "always()",
        .inputs = &.{},
        .step_env = &.{},
        .step_secret = &.{},
        .state = &.{},
        .checkout = true,
    });
}

fn runSteps(
    arena: Allocator,
    io: std.Io,
    opts_in: Options,
    job: job_mod.Job,
    sh: *JobLog,
    results: []StepResult,
    control: Control,
    /// The job's native backend (`runNative`): the base is made there, and each exec goes there
    /// (`Exec.execScript`).
    native: *Backend,
) !Result {
    // A native job's pauses are its gate's (`admission.Gate.pausedMs`).
    var opts = opts_in;
    if (opts.pause == null) if (native.gate) |g| {
        opts.pause = g.pauseClock();
    };
    var result = try runStepsPaused(arena, io, opts, job, sh, results, control, native);
    // On every way out, a failed job's too: "Complete job" says how long the job was paused.
    try pausedNote(arena, opts.pause, &result);
    return result;
}

fn runStepsPaused(
    arena: Allocator,
    io: std.Io,
    opts_in: Options,
    job_in: job_mod.Job,
    sh: *JobLog,
    results: []StepResult,
    control: Control,
    native: *Backend,
) !Result {
    // Its container's `ports:`, `volumes:` and `options:` are made literal below
    // (`evaluateContainer`), where the evaluator, which points at it, sees them.
    var job = job_in;
    // Each step's `step-end:` line (`steps/step_end.zig`), made as the step finishes.
    var opts = opts_in;
    var meter: StepMeter = undefined;
    if (opts_in.step_ends) |out| {
        meter = .{
            .inner = opts_in.observer,
            .io = io,
            .out = out,
            .job = opts_in.sink_job_id,
            .timings = &native.timings,
            .cgroup = if (native.job_cgroup) |j| j.stepsDir() else null,
        };
        opts.observer = meter.observer();
    }
    var ev = try Evaluator.init(arena, &job);
    ev.runner_name = opts.runner_name;
    ev.runner_debug = sh.step_debug;
    var err_msg: []const u8 = "";
    // Services hold state a cached step would not have changed (a migration replayed from cache
    // leaves a fresh database empty), so a job with services runs every step.
    const no_services = job.services.len == 0;
    const step_cache = opts.step_cache and !optsOutOfStepCache(ev.job_env.items) and no_services;
    const secrets: Secrets = .{};
    // Before the image and anything of the job's base: a refused value fails the job here.
    evaluateContainer(arena, &ev, &job, opts, &err_msg) catch |e| switch (e) {
        error.BaseContainerFailed => return fail(sh, results, err_msg),
        else => return e,
    };
    const plan = basePlan(arena, io, &ev, job, opts, step_cache, sh.mark, &err_msg) catch |e| switch (e) {
        error.BaseContainerFailed => return fail(sh, results, err_msg),
        else => return e,
    };
    const base: Base = base: {
        const b = native;
        b.live_log = sh;
        b.base(&ev, plan, &err_msg) catch |e| {
            if (e == error.NotNative or e == error.OutOfMemory) return e;
            // A cancel, the task's or GitHub's, is not a set-up that failed.
            if (stoppedSetUp(opts, e)) return stoppedBeforeSteps(io, sh, results);
            // Before any step, and before "Set up job" has said anything: a native set-up that
            // failed (the image's pull, its provisioning, the base) is said as the job not being
            // able to run natively (`runNative`), unless the job is at fault.
            const why = if (e == error.BaseContainerFailed) err_msg else @errorName(e);
            if (!b.job_fault) {
                b.not_native = try std.fmt.allocPrint(arena, "the native set-up failed ({s})", .{why});
                return error.NotNative;
            }
            if (e == error.BaseContainerFailed) return fail(sh, results, err_msg);
            return e;
        };
        break :base .{
            .id = "native",
            .runtime_path = b.runtime_path,
            .tool_trees = b.tool_trees,
        };
    };
    var x = try execFor(arena, io, sh, &ev, &job, opts, plan, base.id, secrets, step_cache, native);
    x.container_path = base.runtime_path;
    x.timeout_unit_ms = opts.test_timeout_unit_ms;
    x.fetch_backoff_ms = opts.test_fetch_backoff_ms;
    x.tool_trees = base.tool_trees;
    x.hooks = opts.hooks;
    ev.hash_files = .{ .ptr = &x, .hashFn = Exec.hashFiles };

    var watch: Watch = .{ .io = io, .control = control, .cancel = opts.cancel, .log = sh };
    // A pause by the job's priority moves its steps' deadlines (`Watch.paused`).
    watch.paused = opts.pause;
    var watching: ?std.Io.Future(void) = null;
    if (control.abortFn != null) watching = io.concurrent(Watch.run, .{&watch}) catch null;
    x.watch = &watch;
    defer if (watching) |*f| {
        watch.done.store(true, .release);
        f.cancel(io);
    };

    if (try setUpJob(&x, opts, results)) |failed| return failed;
    if (base.tool_trees_note) |note| x.setUpLine(note);
    if (opts.image_note.len > 0) x.setUpLine(opts.image_note);
    if (opts.backend_note) |note| x.setUpLine(note);
    for (native.notes.items) |note| x.setUpLine(note);
    if (sh.step_debug) x.setUpLine(try std.fmt.allocPrint(arena, "##[debug]Native " ++
        "set-up took {d} ms: {s}", .{ native.timings.setUpMs(), try native.timings.text(arena, null, .set_up) }));

    hooks.run(&x, .started) catch |e| {
        try runnerFailed(&x, e);
        return endEarly(&x, try finish(arena, sh, results, x.err_msg));
    };
    // Not after a hook that failed, as on GitHub, whose condition here is `success()`.
    x.containers = (job.container != null or !no_services) and !x.hook_failed;
    if (x.containers) {
        if (!try x.startServices()) return endEarly(&x, try servicesFailed(&x, arena, sh, results));
    }
    if (try runPres(&x, arena, sh, results, job)) |failed| return endEarly(&x, failed);
    for (job.steps, results, 1..) |step, *res, n| {
        const num: u32 = @intCast(n);
        if (try runStep(&x, &watch, opts.cancel, results, step, res, num)) |finished|
            return endEarly(&x, finished);
    }
    return finishJob(&x, opts, results);
}

/// A job over before its post steps (the runner failed, or a service): the completed hook runs all
/// the same, and the steps the hooks were are shown.
fn endEarly(x: *Exec, result: Result) !Result {
    if (!x.hooks.any()) return result;
    hooks.run(x, .completed) catch |e| try runnerFailed(x, e);
    var out = result;
    out.succeeded = false;
    out.extra = x.extra.items;
    out.next_log_step = x.next_log_step;
    return out;
}

/// The job, failed at "Initialize containers": every step not run, the service steps shown.
fn servicesFailed(x: *Exec, arena: Allocator, sh: *JobLog, results: []StepResult) !Result {
    var failed = try finish(arena, sh, results, "");
    failed.succeeded = false;
    failed.runner_error = null;
    failed.extra = x.extra.items;
    failed.next_log_step = x.next_log_step;
    return failed;
}

/// JavaScript actions' `pre` scripts, before any step, as on GitHub. The job's result when the
/// runner failed on one; null to go on.
fn runPres(
    x: *Exec,
    arena: Allocator,
    sh: *JobLog,
    results: []StepResult,
    job: job_mod.Job,
) !?Result {
    for (job.steps, 1..) |step, n| if (step.action == .uses) {
        if (x.watch) |w| w.begin(0, 0, true);
        defer if (x.watch) |w| {
            _ = w.end();
        };
        x.runPre(@intCast(n), step) catch |e| {
            try runnerFailed(x, e);
            return try finish(arena, sh, results, x.err_msg);
        };
    };
    return null;
}

/// After the last step: the `post` scripts, last first, then the services, then the job's result
/// and outputs.
fn finishJob(x: *Exec, opts: Options, results: []StepResult) !Result {
    const arena = x.arena;
    const job = x.job;
    const stopping = x.containers;
    if (x.posts.items.len > 0 or stopping)
        if (opts.observer) |o| if (o.postsFn) |f| f(o.ptr, @intCast(x.posts.items.len), stopping);
    x.runPosts() catch |e| {
        try runnerFailed(x, e);
        return endEarly(x, try finish(arena, x.sh, results, x.err_msg));
    };
    if (x.containers) try x.stopServices();
    hooks.run(x, .completed) catch |e| {
        try runnerFailed(x, e);
        return finish(arena, x.sh, results, x.err_msg);
    };
    var result = try finish(arena, x.sh, results, "");
    if (x.hook_failed) result.succeeded = false;
    if (opts.cancel) |c| if (c.requested.load(.acquire)) {
        x.ev.cancelled = true;
    };
    if (x.ev.cancelled) {
        result.cancelled = true;
        result.succeeded = false;
    }
    result.extra = x.extra.items;
    result.next_log_step = x.next_log_step;
    // They leave the runner other than through the log, whichever forge they go to: masked here,
    // when every mask the steps added is known.
    for (x.summaries) |*md| if (md.len > 0) {
        md.* = x.sh.redactedOrWithheld(arena, md.*);
    };
    result.summaries = x.summaries;
    try jobOutputs(arena, x.ev, x.sh, job.*, &result);
    try environmentUrl(arena, x.ev, x.sh, job.*, &result);
    return result;
}

/// "Complete job" says how long the job's priority paused it, when it did: its step and job
/// timeouts were extended by that time (`Watch.paused`, `admission.Gate.pausedMs`). Pre and post
/// scripts have no timeout of their own and no `step-end:` line: their pauses are only in this.
fn pausedNote(arena: Allocator, pause: ?admission.PauseClock, result: *Result) !void {
    const ms = (pause orelse return).total();
    if (ms <= 0) return;
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(arena, result.output_lines);
    try lines.append(arena, try std.fmt.allocPrint(arena, "Native steps: this job was paused " ++
        "for {d}.{d} s by its priority (RUNNER_PRIORITY_FREEZE); its step and job timeouts " ++
        "ran that much longer.", .{ @divTrunc(ms, 1000), @divTrunc(@mod(ms, 1000), 100) }));
    result.output_lines = lines.items;
}

/// Evaluates `environment.url` after the job outputs, as GitHub's runner does when it finishes a
/// job (`FinalizeJob` in JobExtension.cs): one that would carry a secret is not set, with GitHub's
/// warning, and one that cannot be evaluated fails the job.
fn environmentUrl(
    arena: Allocator,
    ev: *Evaluator,
    sh: *JobLog,
    job: job_mod.Job,
    result: *Result,
) !void {
    const url = job.environment.url orelse return;
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.appendSlice(arena, result.output_lines);
    try lines.append(arena, "Evaluate and set environment url");
    defer result.output_lines = lines.items;
    ev.diag = "";
    const value = ev.render(url, try ev.scope(&.{})) catch {
        try lines.append(arena, "##[error]Failed to evaluate environment url");
        if (ev.diag.len > 0)
            try lines.append(arena, try std.fmt.allocPrint(arena, "##[error]{s}", .{ev.diag}));
        result.succeeded = false;
        return;
    };
    if (containsSecret(job, value) or sh.holdsSecret(value, 1)) {
        try lines.append(arena, try std.fmt.allocPrint(arena, "##[warning]Skip setting " ++
            "environment url as environment '{s}' may contain secret.", .{job.environment.name}));
        return;
    }
    try lines.append(
        arena,
        try std.fmt.allocPrint(arena, "Evaluated environment url: {s}", .{value}),
    );
    result.environment_url = value;
}

/// Evaluates the job's outputs as GitHub's runner does when it finishes a job: against the final
/// contexts (the steps' outputs and outcomes), each output a string. One that would carry a secret
/// is dropped with GitHub's warning (later jobs could read it); one that cannot be evaluated is
/// dropped with the reason.
fn jobOutputs(arena: Allocator, ev: *Evaluator, sh: *JobLog, job: job_mod.Job, result: *Result) !void {
    if (job.outputs.len == 0) return;
    var outs: std.ArrayList(job_mod.EnvVar) = .empty;
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(arena, "Evaluate and set job outputs");
    for (job.outputs) |o| {
        ev.diag = "";
        const sc = try ev.scope(&.{});
        const value = ev.render(o.value, sc) catch {
            try lines.append(
                arena,
                try std.fmt.allocPrint(arena, "##[warning]Could not evaluate output " ++
                    "'{s}': {s}", .{ o.name, ev.diag }),
            );
            continue;
        };
        // Against every secret and mask, in every form (`::add-mask::` values too: an OIDC-minted
        // token is one), as GitHub's runner checks job outputs.
        if (containsSecret(job, value) or sh.holdsSecret(value, 1)) {
            try lines.append(
                arena,
                try std.fmt.allocPrint(arena, "##[warning]Skip output '{s}' since it may " ++
                    "contain secret.", .{o.name}),
            );
            continue;
        }
        try outs.append(arena, .{ .name = o.name, .value = value });
        try lines.append(arena, try std.fmt.allocPrint(arena, "Set output '{s}'", .{o.name}));
    }
    result.outputs = outs.items;
    result.output_lines = lines.items;
}

/// A directory mounted into the container for one exec.
pub const Mount = union(enum) {
    /// `owner`: who owns the copy (`Exec.dir_owner`), so steps that do not run as root can write
    /// it.
    dir: struct { path: []const u8, id: []const u8, owner: ?[]const u8 = null },
    file: struct { path: []const u8, id: []const u8, permissions: u32 },
    new_file: struct { path: []const u8, contents: []const u8, permissions: u32 },
};

pub const Exec = @import("steps/Exec.zig");

/// Where a job's event payload is written.
pub const event_dir = "/github/workflow";
pub const event_path = event_dir ++ "/event.json";
/// The volatile variable that carries the event payload when step caching is on.
pub const event_env = "ZIG_RUNNER_EVENT";
/// A value new for every job, in a volatile variable (not part of exec cache keys). Each step
/// writes it with its file commands, so the runner knows for certain whether a step ran in this job
/// or its result was replayed from the step store, instead of guessing from whether its log lines
/// arrived in time.
pub const ran_env = "ZIG_RUNNER_RAN";
/// The job's secret that its step markers carry (`writeMarkerEcho`): a value new for every job,
/// which a step's own program does not see (`env -u`, as `ran_env`), so a step cannot print another
/// step's `begin` or `end` and have its lines counted as that step's (issue #71). Not `ran_env`'s
/// value: that one is written to the step's file commands, where later steps can read it.
///
/// It is volatile under step caching (not part of exec cache keys); the scripts name the variable,
/// not its value. A replayed exec's recorded output carries an earlier job's value, which
/// `replayRecorded` learns from the recorded `begin` marker, the first line the script prints.
///
/// It keeps out text, not a determined step: one running as the same user can read the value
/// from its parent shell's /proc/<pid>/environ, and steps have sudo anyway.
pub const mark_env = "ZIG_RUNNER_MARK";

/// Default variables that identify the run rather than its inputs. With step caching they are
/// volatile: they reach every step but do not take part in exec cache keys.
/// RUNNER_NAME belongs here too: a pool registers every job under a new name, so as an input it
/// would make every job's keys new and no step would ever be reused.
/// So do the commit and the refs: as inputs they made every step of a new commit miss, even steps
/// before the checkout. A step whose script names one of these still runs every time
/// (`readsRunSpecific`), and a step that reads the commit some other way still sees a new workspace
/// (`.git` included) after a checkout, so its key changes with the commit anyway.
pub const volatile_env = [_][]const u8{
    "GITHUB_RUN_ID",           "GITHUB_RUN_NUMBER",   "GITHUB_RUN_ATTEMPT",  "GITHUB_ACTOR",
    "GITHUB_TRIGGERING_ACTOR", "RUNNER_NAME",         "GITHUB_SHA",          "GITHUB_REF",
    "GITHUB_REF_NAME",         "GITHUB_REF_TYPE",     "GITHUB_BASE_REF",     "GITHUB_HEAD_REF",
    "GITHUB_ACTOR_ID",         "GITHUB_WORKFLOW_REF", "GITHUB_WORKFLOW_SHA", "GITHUB_REF_PROTECTED",
};

/// The `GITHUB_` variables, less that prefix, that a Forgejo job has again as `FORGEJO_`, as
/// forgejo-runner copies them (docs/GITEA.md has the table).
const forgejo_copies = [_][]const u8{
    "WORKFLOW",  "RUN_ATTEMPT", "RUN_ID",     "RUN_NUMBER", "ACTOR",        "REPOSITORY",        "EVENT_NAME",       "EVENT_PATH",
    "WORKSPACE", "SHA",         "REF",        "REF_NAME",   "REF_TYPE",     "JOB",               "REPOSITORY_OWNER", "RETENTION_DAYS",
    "BASE_REF",  "HEAD_REF",    "SERVER_URL", "API_URL",    "WORKFLOW_REF",
    // Empty here, as their GitHub names are outside an action; an action's steps get
    // both set to the action's (`scripts.writeEnvCommand`, `docker_action.processEnv`).
    "ACTION_REPOSITORY", "ACTION_REF",
};

/// The forge's own name for the variable `name`, which its jobs have with the same value; null
/// when it has none.
pub fn forgeCopy(arena: Allocator, forge: job_mod.Forge, name: []const u8) Allocator.Error!?[]const u8 {
    if (!std.mem.startsWith(u8, name, "GITHUB_")) return null;
    const part = name["GITHUB_".len..];
    switch (forge) {
        .github => return null,
        .gitea => return if (std.mem.eql(u8, part, "RUN_ID")) "GITEA_RUN_ID" else null,
        .forgejo => {
            for (forgejo_copies) |c| if (std.mem.eql(u8, c, part))
                return try std.fmt.allocPrint(arena, "FORGEJO_{s}", .{part});
            return null;
        },
    }
}

/// `name` as GitHub has it: `GITEA_<X>` and `FORGEJO_<X>` are `GITHUB_<X>` again (`forgeCopy`), so
/// what differs between runs under one name does under the other.
fn githubPart(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ "GITHUB_", "GITEA_", "FORGEJO_" }) |p|
        if (std.mem.startsWith(u8, name, p)) return name[p.len..];
    return null;
}

/// Whether `script` names the variable `name`, or one of the forges' copies of it.
fn namesVariable(script: []const u8, name: []const u8) bool {
    if (std.mem.indexOf(u8, script, name) != null) return true;
    const part = githubPart(name) orelse return false;
    for ([_][]const u8{ "GITEA_", "FORGEJO_" }) |p| {
        var at: usize = 0;
        while (std.mem.indexOfPos(u8, script, at, p)) |i| : (at = i + 1)
            if (std.mem.startsWith(u8, script[i + p.len ..], part)) return true;
    }
    return false;
}

/// What a step that did not name a run-specific value is given instead of one.
///
/// `readsRunSpecific` below is a syntactic test — it looks for the name in the script text — and it
/// cannot be made sound: a script reaches the value through a file it sources, a program that reads
/// the environment, or a name built from pieces. Such a step is then replayed with an earlier run's
/// value, which is wrong rather than merely stale (docs/STUDY.md experiment 2, and the B1 check in
/// properties/). So a step that did not name one does not get one. The value is a constant, so the
/// step's cache key is unaffected; it is in the script's own `env` prefix, so it is part of that
/// key and cannot vary; and it is visible, so a step that prints it says so in its log.
///
/// This is a deliberate divergence from GitHub's runner, which always sets the real values. See
/// docs/SPEC.md "Where this runner differs from GitHub's" for why it is sound: an unmarked step's
/// input becomes a function of its cache key.
pub const volatile_sentinel = "zig-runner-withheld";

/// What a replayable step finds at GITHUB_EVENT_PATH instead of the event payload: the payload
/// differs on every run and is not part of the cache key, so a step that read it without naming it
/// would be replayed with an earlier run's (issue #68: a `workflow_dispatch` input read by a script
/// in a file). It is `volatile_sentinel` as a JSON string, so a parser reads it and anything that
/// looks inside fails (`jq .inputs.version`: cannot index string) instead of quietly getting
/// another run's answer. A step that names GITHUB_EVENT_PATH or the file runs every time, and gets
/// the real one.
pub const withheld_event = "\"" ++ volatile_sentinel ++ "\"";

/// Whether a script names a variable whose value differs between runs while the cache key does not
/// (the volatile ones, and the event payload: its variable or its file). Scripts the step runs from
/// files are not looked into; such a step is given `volatile_sentinel` and `withheld_event` instead.
pub fn readsRunSpecific(script: []const u8) bool {
    for (volatile_env) |v| if (namesVariable(script, v)) return true;
    return namesVariable(script, "GITHUB_EVENT_PATH") or
        std.mem.indexOf(u8, script, event_path) != null;
}

/// Whether a script runs the Docker CLI: `docker` or `docker-compose` as a command's name. buildx,
/// which `docker build`, `docker buildx` and `docker compose` go through, reads the event payload
/// itself for a `docker-container` builder (setup-buildx-action's) and fails on `withheld_event`.
/// Such a step loses no replay: one that used the job's Docker API is never kept
/// (`Backend.execScript`). One that runs docker from a script in a file is not seen here.
pub fn runsDocker(script: []const u8) bool {
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, script, at, "docker")) |i| {
        at = i + "docker".len;
        if (i > 0 and (std.ascii.isAlphanumeric(script[i - 1]) or std.mem.indexOfScalar(u8, "_-.$/", script[i - 1]) != null)) continue;
        const rest = script[at..];
        const after = if (std.mem.startsWith(u8, rest, "-compose")) rest["-compose".len..] else rest;
        if (after.len > 0 and (after[0] == ' ' or after[0] == '\t')) return true;
    }
    return false;
}

/// Whether `name` is an environment variable whose value differs between jobs, so it is kept out of
/// exec cache keys: a forge's own copy of one (`forgeCopy`) as much as GitHub's.
pub fn isVolatile(name: []const u8) bool {
    const part = githubPart(name);
    for (volatile_env) |v| {
        if (std.mem.eql(u8, v, name)) return true;
        if (part) |p| if (githubPart(v)) |q| if (std.mem.eql(u8, p, q)) return true;
    }
    return false;
}

/// `ZIG_RUNNER_STEP_CACHE: false` in the workflow's or job's env turns step caching off for the
/// job.
fn optsOutOfStepCache(job_env: []const job_mod.EnvVar) bool {
    for (job_env) |e| if (std.mem.eql(u8, e.name, "ZIG_RUNNER_STEP_CACHE"))
        return std.ascii.eqlIgnoreCase(e.value, "false") or std.mem.eql(u8, e.value, "0");
    return false;
}

/// The `id` under alias `key` of a query result, or null.
pub fn idOf(data: std.json.Value, key: []const u8) ?[]const u8 {
    const v = jsonFind(data, key) orelse return null;
    return jsonFindString(v, "id");
}

/// What Bun prints when it refuses a program before running any of it, so the program can be run
/// again with Node. actions/setup-python v7's bundle mixes an ES `import` with CommonJS `exports`,
/// which Node accepts.
pub const bun_load_errors = [_][]const u8{"error: Cannot use import statement with CommonJS-only " ++
    "features"};

/// `ACTIONS_STEP_DEBUG` set to true, as a secret or a repository variable, shows `::debug::` lines.
fn stepDebug(arena: Allocator, job: job_mod.Job) bool {
    for (job.secret_vars) |sv| {
        if (!std.mem.eql(u8, sv.name, "ACTIONS_STEP_DEBUG")) continue;
        return std.ascii.eqlIgnoreCase(sv.value, "true");
    }
    if (job.context_data == .object) if (job.context_data.object.get("vars")) |vars| {
        const v = context.fromContextData(arena, vars) catch return false;
        if (v == .object) for (v.object) |e| if (std.mem.eql(u8, e.key, "ACTIONS_STEP_DEBUG")) {
            return e.value == .string and std.ascii.eqlIgnoreCase(e.value.string, "true");
        };
    };
    return false;
}

/// Whether the object `v` has no `key` (ignoring case), or has it as an empty string: what
/// Gitea and Forgejo send for the keys only a runner can know (`"workspace": ""`), which the
/// runner then fills in as for a key GitHub leaves out.
pub fn lacksValue(v: expr.Value, key: []const u8) bool {
    if (v != .object) return true;
    for (v.object) |e| if (std.ascii.eqlIgnoreCase(e.key, key))
        return e.value == .string and e.value.string.len == 0;
    return true;
}

/// `base` (an object, or null) with `extra` entries added or replaced.
pub fn withEntries(arena: Allocator, base: expr.Value, extra: []const expr.Value.Entry) !expr.Value {
    var list: std.ArrayList(expr.Value.Entry) = .empty;
    if (base == .object) for (base.object) |e| {
        var replaced = false;
        for (extra) |x| if (std.ascii.eqlIgnoreCase(x.key, e.key)) {
            replaced = true;
        };
        if (!replaced) try list.append(arena, e);
    };
    try list.appendSlice(arena, extra);
    return .{ .object = list.items };
}

/// The first line of `s` once its surrounding whitespace is trimmed.
pub fn firstLine(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \n\r\t");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

/// A step its timeout, a memory stall or the job's cancellation stopped, logged as GitHub's runner
/// logs it. A timed out or stalled step failed (continue-on-error applies); a cancelled one is
/// `cancelled`, and so is the job.
fn stepInterrupted(
    ev: *Evaluator,
    sh: *JobLog,
    observer: ?Observer,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    coe: bool,
    intr: Watch.Interrupt,
    timeout: []const u8,
    stall_line: []const u8,
) !void {
    res.completed_ms = std.Io.Clock.real.now(sh.io).toMilliseconds();
    res.exit_code = 1;
    switch (intr) {
        .timed_out => {
            sh.errorLine(
                num,
                try std.fmt.allocPrint(ev.arena, "The action '{s}' has timed out after {s} " ++
                    "minutes.", .{ res.name, std.mem.trim(u8, timeout, " ") }),
            );
            res.outcome = .failure;
            if (!coe) ev.job_failed = true;
        },
        // As a memory kill's step: failed with 137, its reason said (`memory_stall.line`).
        .memory_stalled => {
            sh.errorLine(num, stall_line);
            res.exit_code = 137;
            res.outcome = .failure;
            if (!coe) ev.job_failed = true;
        },
        .cancelled, .none => {
            sh.errorLine(num, "The operation was canceled.");
            res.outcome = .cancelled;
            ev.cancelled = true;
        },
    }
    try ev.record(step, res.outcome, coe, &.{});
    if (observer) |o| o.finished(num, res.*);
}

/// A step's run (or a `pre` or `post` script's) that returned `e`: `error.RunnerFailed` has its
/// reason in `x.err_msg` already; any other error but the task's cancel, which goes on up, is the
/// runner's own failure in the step, and gets its name as the reason. Either fails the step and
/// the job (`failOnRunner`), never the runner: an error let through here once stopped the whole
/// runner, and with `RestartPreventExitStatus` its pool stayed down.
fn runnerFailed(x: *Exec, e: anyerror) error{Canceled}!void {
    if (e == error.Canceled) return error.Canceled;
    if (e == error.RunnerFailed) return;
    // A wait that took the task's cancel re-arms it (`stoppedSetUp`): the cancel goes on up.
    if (e == error.Stopped) try x.io.checkCancel();
    x.err_msg = std.fmt.allocPrint(x.arena, "the runner failed in this step: {t}", .{e}) catch
        @errorName(e);
}

/// The runner itself failed during a step (`error.RunnerFailed`: the sandbox, an image, a
/// secret; or any other error, `runnerFailed`): the step and the job fail with what went wrong.
fn failOnRunner(
    x: *Exec,
    observer: ?Observer,
    res: *StepResult,
    num: u32,
    coe: bool,
    results: []StepResult,
) !Result {
    res.* = .{
        .name = res.name,
        .continued = coe,
        .outcome = .failure,
        .exit_code = 1,
        .started_ms = res.started_ms,
        .completed_ms = std.Io.Clock.real.now(x.io).toMilliseconds(),
        .paused_ms = res.paused_ms,
    };
    x.sh.append(num, try std.fmt.allocPrint(x.arena, "Runner error: {s}", .{x.err_msg}));
    if (observer) |o| o.finished(num, res.*);
    return finish(x.arena, x.sh, results, x.err_msg);
}

/// Logs why a step could not run and marks it failed (the job too, unless continue-on-error).
fn failStep(
    ev: *Evaluator,
    sh: *JobLog,
    observer: ?Observer,
    step: job_mod.Step,
    res: *StepResult,
    num: u32,
    msg: []const u8,
    coe: bool,
) !void {
    // An error line, as GitHub's runner logs a step's own failure (and an annotation): what the
    // log's reader and the instance's UI look for.
    sh.errorLine(num, msg);
    const name = res.name;
    res.* = .{ .name = name, .continued = coe, .outcome = .failure, .exit_code = 1 };
    try ev.record(step, .failure, coe, &.{});
    if (!coe) ev.job_failed = true;
    if (observer) |o| o.finished(num, res.*);
}

fn fail(sh: *JobLog, results: []StepResult, msg: []const u8) !Result {
    JobLog.noCancelSaid(msg);
    sh.flush();
    return .{ .steps = results, .runner_error = msg, .succeeded = false };
}

/// Builds the job's `Result` from its steps' results: flushes the log, and keeps the runner's
/// message with the log's last lines as `runner_error` when there is one or a step did not run
/// though none failed.
pub fn finish(arena: Allocator, sh: *JobLog, results: []StepResult, runner_msg: []const u8) !Result {
    JobLog.noCancelSaid(runner_msg);
    sh.flush();
    var any_failed = false;
    var any_not_run = false;
    for (results) |res| {
        if (res.outcome == .failure and !res.continued) any_failed = true;
        if (res.outcome == .not_run) any_not_run = true;
    }
    var runner_error: ?[]const u8 = null;
    if ((any_not_run and !any_failed) or runner_msg.len > 0) {
        sh.mu.lockUncancelable(sh.io);
        defer sh.mu.unlock(sh.io);
        const tail = try std.mem.join(arena, "\n", sh.tail[0..sh.tail_len]);
        runner_error = if (runner_msg.len > 0)
            try std.fmt.allocPrint(
                arena,
                "{s}{s}{s}",
                .{ runner_msg, if (tail.len > 0) "\n" else "", tail },
            )
        else
            tail;
    }
    return .{
        .steps = results,
        .runner_error = runner_error,
        .succeeded = !any_failed and runner_error == null,
        .annotations = sh.annotations.items,
    };
}

// --- tests ---

const FakeAbort = struct {
    in_flight: bool = false,
    aborted: u32 = 0,

    fn abort(ptr: *anyopaque) bool {
        const f: *FakeAbort = @ptrCast(@alignCast(ptr));
        if (!f.in_flight) return false;
        f.aborted += 1;
        f.in_flight = false;
        return true;
    }
    fn control(f: *FakeAbort) Control {
        return .{ .ptr = f, .abortFn = abort };
    }
};

test "a step whose job stalls at its memory limit is stopped at once, saying so; one only busy there is not" {
    const io = std.testing.io;
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a.allocator());
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.max", .data = "268435456\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "memory.peak", .data = "267386880\n" });
    // The job's cgroup as its processes spend `stalled` per mille of the time waiting for memory,
    // reaching its limit all along; the watch ticks every 100 ms over a window of 1.6 s.
    for ([_]struct { stalled: u64, stops: bool }{ .{ .stalled = 900, .stops = true }, .{ .stalled = 20, .stops = false } }) |case| {
        var f: FakeAbort = .{};
        var stall: memory_stall.Stall = .{ .dir = dir, .window = .{ .window_ms = 1600, .pct = 50 } };
        var control = f.control();
        control.memory = &stall;
        var w: Watch = .{ .io = io, .control = control, .cancel = null };
        w.begin(1, 0, false);
        f.in_flight = true;
        var now: i64 = 0;
        while (now <= 4000) : (now += 100) {
            var buf: [128]u8 = undefined;
            const ms: u64 = @abs(now);
            try tmp.dir.writeFile(io, .{ .sub_path = "memory.pressure", .data = try std.fmt.bufPrint(&buf, "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" ++
                "full avg10=0.00 avg60=0.00 avg300=0.00 total={d}\n", .{ms * case.stalled}) });
            try tmp.dir.writeFile(io, .{ .sub_path = "memory.events", .data = try std.fmt.bufPrint(&buf, "low 0\nhigh 0\nmax {d}\noom 0\noom_kill 0\n", .{ms}) });
            w.tick(now);
            if (f.aborted > 0) break;
        }
        if (!case.stops) {
            try std.testing.expectEqual(@as(u32, 0), f.aborted);
            try std.testing.expectEqual(Watch.Interrupt.none, w.end());
            continue;
        }
        // Not before the window was seen whole, and killed at once: no ladder.
        try std.testing.expect(now >= 1600);
        try std.testing.expectEqual(@as(u32, 1), f.aborted);
        try std.testing.expectEqual(Watch.Interrupt.memory_stalled, w.end());
        try std.testing.expectEqualStrings("The job stalled at its memory limit (256 MB, " ++
            "RUNNER_NATIVE_MEMORY_MAX_MB) for 1 s: its processes spent 90% of that time waiting for " ++
            "memory, with nothing killed, so the step was stopped. The job's memory peak was 255 MB. " ++
            "Give the job more memory (RUNNER_NATIVE_MEMORY_MAX_MB), or run fewer of its processes at once.", w.stallLine());
        // The next step starts a window of its own, and its line is gone.
        w.begin(2, 0, false);
        try std.testing.expectEqualStrings("", w.stallLine());
        _ = w.end();
    }
}

test "a step past its timeout is stopped, and only that step" {
    var f: FakeAbort = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null };
    w.begin(0, 1_000, false);
    f.in_flight = true;
    w.tick(999);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    w.tick(1_001);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
    // The next step has no timeout: nothing reaches it.
    w.begin(0, 0, false);
    f.in_flight = true;
    w.tick(5_000);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
}

/// A job's paused time that the test sets by hand.
const FakePaused = struct {
    n: std.atomic.Value(i64) = .init(0),

    fn set(f: *FakePaused, ms: i64) void {
        f.n.store(ms, .release);
    }

    fn clock(f: *const FakePaused) admission.PauseClock {
        return .{ .counter = &f.n };
    }
};

test "a step paused for longer than its time left does not time out while paused, and does at the extended deadline" {
    var f: FakeAbort = .{};
    var p: FakePaused = .{ .n = .init(300) }; // paused before the step: not the step's
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null, .paused = p.clock() };
    w.begin(0, 1_000, false);
    f.in_flight = true;
    // Paused from 500 on: the clock runs past the deadline and the step does not time out.
    p.set(300 + 4_000);
    w.tick(4_500);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    // Thawed at 4500 (paused 4000): the deadline is 1000 + 4000, and the step ran 1000 of it.
    w.tick(5_000);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    w.tick(5_001);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
    try std.testing.expectEqual(@as(i64, 4_000), w.last_paused_ms);
}

test "pauses of one step add up, a pause under way at the step's end is counted to it, and the next step starts at none" {
    var f: FakeAbort = .{};
    var p: FakePaused = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null, .paused = p.clock() };
    w.begin(0, 1_000, false);
    f.in_flight = true;
    p.set(500); // a first pause, ended
    w.tick(1_400);
    p.set(500 + 700); // a second, under way
    w.tick(1_800);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    // The step ends in the middle of the second pause: what ran of it is the step's.
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
    try std.testing.expectEqual(@as(i64, 1_200), w.last_paused_ms);
    // The next step begins in the same pause: only what comes after counts for it.
    w.begin(0, 3_000, false); // began at 2_000, 1_000 ms allowed
    f.in_flight = true;
    p.set(1_200 + 100);
    w.tick(3_050); // 1_050 ms in the step, 100 of them paused
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    w.tick(3_101); // 1_101 in the step, 100 paused: past 1_000 + 100
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
    try std.testing.expectEqual(@as(i64, 100), w.last_paused_ms);
    // A step that never ran has paused nothing.
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
    try std.testing.expectEqual(@as(i64, 0), w.last_paused_ms);
}

test "a cancel during a pause still stops the step, whatever the pause has added to its deadline" {
    var f: FakeAbort = .{};
    var c: Cancel = .{};
    var p: FakePaused = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c, .paused = p.clock() };
    w.begin(0, 60_000, false);
    f.in_flight = true;
    p.set(30_000);
    c.hard_deadline_ms.store(100_000, .release);
    c.requested.store(true, .release);
    w.tick(2_000);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

/// A job's cgroup in `dir` as its processes spend 90 % of the time waiting for memory at its limit,
/// from now until `stop`: its `memory.pressure` and `memory.events`, each replaced whole (a rename)
/// every 20 ms, so a read never sees half of one.
fn stallInto(dir: std.Io.Dir, stop: *std.atomic.Value(bool)) void {
    const io = std.testing.io;
    const t0 = deadlineNow(io);
    while (!stop.load(.acquire)) {
        const ms: u64 = @abs(deadlineNow(io) - t0);
        var buf: [160]u8 = undefined;
        const pressure = std.fmt.bufPrint(&buf, "some avg10=0.00 avg60=0.00 avg300=0.00 total=0\n" ++
            "full avg10=0.00 avg60=0.00 avg300=0.00 total={d}\n", .{ms * 900}) catch return;
        dir.writeFile(io, .{ .sub_path = "p.new", .data = pressure }) catch return;
        dir.rename("p.new", dir, "memory.pressure", io) catch return;
        const events = std.fmt.bufPrint(&buf, "low 0\nhigh 0\nmax {d}\noom 0\noom_kill 0\n", .{ms}) catch return;
        dir.writeFile(io, .{ .sub_path = "e.new", .data = events }) catch return;
        dir.rename("e.new", dir, "memory.events", io) catch return;
        io.sleep(.fromMilliseconds(20), .awake) catch return;
    }
}

test "a whole job: a step stalled at its job's memory limit fails as a memory kill does, saying so, and the job goes on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "cgroup");
    var cg = try tmp.dir.openDir(io, "cgroup", .{});
    defer cg.close(io);
    try cg.writeFile(io, .{ .sub_path = "memory.max", .data = "268435456\n" });
    try cg.writeFile(io, .{ .sub_path = "memory.peak", .data = "268435456\n" });
    var stop: std.atomic.Value(bool) = .init(false);
    var stalling = try io.concurrent(stallInto, .{ cg, &stop });
    defer {
        stop.store(true, .release);
        stalling.await(io);
    }
    var after = testStep("after");
    after.condition = "always()";
    const steps = [_]job_mod.Step{ testStep("stalls"), after };
    // The first holds until it is stopped; the watch's window is 1.6 s.
    var fake: FakeExec = .{
        .arena = arena,
        .answers = &.{ .{ .hold = true }, .{ .out = "after-the-stall\n" } },
        .memory_dir = try tmp.dir.realPathFileAlloc(io, "cgroup", arena),
        .memory_stall_ms = 1600,
    };
    const r = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    try std.testing.expectEqual(@as(u32, 1), fake.aborted.load(.acquire));
    try std.testing.expectEqual(Outcome.failure, r.res.steps[0].outcome);
    try std.testing.expectEqual(@as(i32, 137), r.res.steps[0].exit_code);
    try std.testing.expectEqual(Outcome.success, r.res.steps[1].outcome);
    try std.testing.expect(!r.res.succeeded);
    for ([_][]const u8{
        "##[error]The job stalled at its memory limit (256 MB, RUNNER_NATIVE_MEMORY_MAX_MB) for ",
        // The share is what the samples saw (90 % but for how late the writer and the watch's
        // ticks came), the window at least 1.6 s.
        "% of that time waiting for memory, with nothing killed, so the step was stopped. " ++
            "The job's memory peak was 256 MB.",
        "after-the-stall",
    }) |want| if (std.mem.indexOf(u8, r.text, want) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ want, r.text });
        return error.TestUnexpectedResult;
    };
    // Not a timeout's or a cancel's.
    try std.testing.expect(std.mem.indexOf(u8, r.text, "The operation was canceled") == null);
}

/// Ends the job's pause in `pool`'s slot 0, as `Admission.thaw` does once the steps are thawed, when
/// its step has run `run_ms` while paused: past its timeout, and the watch's looks past that.
const PauseEnd = struct {
    pool: *admission.Admission,
    fake: *FakeExec,
    run_ms: i64,
    /// How many times the step had been stopped when the pause ended.
    stopped_while_paused: u32 = 0,
    ended: bool = false,
    /// When it ended, on `deadlineNow`'s clock.
    thawed_ms: i64 = 0,

    fn run(e: *PauseEnd) void {
        const io = std.testing.io;
        // From when the step runs, not from the job's start: what comes before it (a sandbox, a
        // checkout) takes as long as the machine makes it, over a second under load.
        while (!e.fake.holding.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch return;
        io.sleep(.fromMilliseconds(e.run_ms), .awake) catch return;
        e.pool.mu.lockUncancelable(io);
        defer e.pool.mu.unlock(io);
        e.stopped_while_paused = e.fake.aborted.load(.acquire);
        const s = &e.pool.slots[0];
        e.thawed_ms = deadlineNow(io);
        s.paused_total_ms += e.thawed_ms - s.paused_since_ms;
        s.paused = false;
        e.ended = true;
    }
};

test "a whole job: a step paused longer than its timeout is not stopped while paused, only at the extended deadline, and the pause is reported" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var hog = testStep("hog");
    hog.timeout_minutes = .{ .lit = "1" };
    const steps = [_]job_mod.Step{hog};
    // The job's gate slot is paused from the start, and the step's minute is 300 ms. The pause
    // ends once the step has run 700 ms of it: its 300 ms, and two of the watch's 200 ms looks.
    var slots = [_]admission.Admission.Slot{.{}};
    var pool: admission.Admission = .init(io, .{}, &slots);
    var gate: admission.Gate = .{ .pool = &pool, .slot = 0 };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .hold = true }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var ends: std.Io.Writer.Allocating = .init(arena);
    slots[0].paused = true;
    slots[0].paused_since_ms = deadlineNow(io);
    var pause_end: PauseEnd = .{ .pool = &pool, .fake = &fake, .run_ms = 700 };
    var ending = try io.concurrent(PauseEnd.run, .{&pause_end});
    defer ending.cancel(io);
    const res = (try runFaked(arena, &tmp, &fake, .{
        .test_timeout_unit_ms = 300,
        .pause = gate.pauseClock(),
        .step_ends = &ends,
    }, testJob(&steps))).res;
    const done_ms = deadlineNow(io);
    // Done by now, unless the step ended before it held (and then `ended` says so).
    ending.cancel(io);
    // Not stopped while paused, though it ran past its timeout; stopped once the pause was over.
    try std.testing.expect(pause_end.ended);
    try std.testing.expectEqual(@as(u32, 0), pause_end.stopped_while_paused);
    try std.testing.expectEqual(@as(u32, 1), fake.aborted.load(.acquire));
    // At the extended deadline: the step had its whole 300 ms after the pause, as it had none
    // before it.
    try std.testing.expect(done_ms - pause_end.thawed_ms >= 300);
    try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
    // The step's pause: at least what it ran paused, at most the job's.
    const pause_was = slots[0].paused_total_ms;
    try std.testing.expect(res.steps[0].paused_ms >= 700 and res.steps[0].paused_ms <= pause_was);
    try std.testing.expect(std.mem.indexOf(u8, ends.written(), " paused_ms=") != null);
    // "Complete job" says the job's pause, as it was.
    const said = try std.fmt.allocPrint(arena, "this job was paused for {d}.{d} s by its priority", .{
        @divTrunc(pause_was, 1000), @divTrunc(@mod(pause_was, 1000), 100),
    });
    var told = false;
    for (res.output_lines) |l| told = told or std.mem.indexOf(u8, l, said) != null;
    try std.testing.expect(told);
}

test "a pause under way as a step starts takes nothing from its timeout, however long the start waits for the gate" {
    const io = std.testing.io;
    var f: FakeAbort = .{};
    var slots = [_]admission.Admission.Slot{.{}};
    var pool: admission.Admission = .init(io, .{}, &slots);
    var gate: admission.Gate = .{ .pool = &pool, .slot = 0 };
    var w: Watch = .{ .io = io, .control = f.control(), .cancel = null, .paused = gate.pauseClock() };
    slots[0].paused = true;
    slots[0].paused_since_ms = deadlineNow(io);
    // The gate's lock is held as the step starts (a thaw, another runner's check), with the job
    // paused all the while.
    pool.mu.lockUncancelable(io);
    var starting = try io.concurrent(Watch.start, .{ &w, 1, 300, false });
    try io.sleep(.fromMilliseconds(200), .awake);
    // The pause ends as the lock is let go: from here the step has its whole 300 ms.
    const thawed = deadlineNow(io);
    slots[0].paused_total_ms = thawed - slots[0].paused_since_ms;
    slots[0].paused = false;
    pool.mu.unlock(io);
    starting.await(io);
    f.in_flight = true;
    w.tick(thawed + 300);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    w.tick(thawed + 10_000);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
}

test "a deadline passed between a step's queries stops its next query" {
    var f: FakeAbort = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null };
    w.begin(0, 1_000, false);
    w.tick(2_000); // no query in flight
    f.in_flight = true;
    w.tick(2_200);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
}

test "a cancel stops the running step, not the always() steps after it, until the grace period ends" {
    var f: FakeAbort = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.in_flight = true;
    c.hard_deadline_ms.store(10_000, .release);
    c.requested.store(true, .release);
    w.tick(1_000);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
    // An `if: always()` step after it runs.
    w.begin(0, 0, false);
    f.in_flight = true;
    w.tick(2_000);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
    // Past the grace period, whatever runs is stopped.
    w.begin(0, 0, false);
    f.in_flight = true;
    w.tick(10_001);
    try std.testing.expectEqual(@as(u32, 2), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "an if: always() step runs on through a cancel, until the grace period ends" {
    var f: FakeAbort = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, true);
    f.in_flight = true;
    c.hard_deadline_ms.store(10_000, .release);
    c.requested.store(true, .release);
    w.tick(1_000);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    w.tick(10_001);
    try std.testing.expectEqual(@as(u32, 1), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

/// A control with a ladder, as the native backend's: the signals it was asked to send.
const FakeWarn = struct {
    fake: FakeAbort = .{},
    sent: [8]std.os.linux.SIG = undefined,
    n: usize = 0,
    /// What runs is a wait with no process (`Backend.warn`).
    waiting: bool = false,

    fn warn(ptr: *anyopaque, sig: std.os.linux.SIG) Control.Warned {
        const f: *FakeWarn = @ptrCast(@alignCast(ptr));
        if (!f.fake.in_flight) return .nothing;
        f.sent[f.n] = sig;
        // Stored for a test that polls `n` from another thread (the one that stops a stuck log).
        @atomicStore(usize, &f.n, f.n + 1, .release);
        return if (f.waiting) .ended else .warned;
    }
    fn abort(ptr: *anyopaque) bool {
        const f: *FakeWarn = @ptrCast(@alignCast(ptr));
        return FakeAbort.abort(&f.fake);
    }
    fn control(f: *FakeWarn) Control {
        return .{ .ptr = f, .abortFn = abort, .warnFn = warn };
    }
    fn signals(f: *const FakeWarn) []const std.os.linux.SIG {
        return f.sent[0..f.n];
    }
};

test "a cancel climbs GitHub's ladder: SIGINT, SIGTERM 7500 ms on, the kill 2500 ms after that" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    c.request(1_000_000);
    w.tick(1_000);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    w.tick(8_499);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    w.tick(8_500);
    w.tick(8_700);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    w.tick(10_999);
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    w.tick(11_000);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "a step past its timeout takes the same ladder, and no limit cuts it short" {
    var f: FakeWarn = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null };
    w.begin(0, 1_000, false);
    f.fake.in_flight = true;
    w.tick(1_001);
    w.tick(8_501);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    w.tick(11_001);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());
}

test "a ladder ends by the job's cancel limit, in proportion, and a second cancel only shortens" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    // 4 s left of the limit: SIGTERM three quarters of the way, the kill at the limit.
    c.request(5_000);
    w.tick(1_000);
    w.tick(3_999);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    // A later cancel with more time changes nothing.
    c.request(60_000);
    w.tick(4_000);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    // A second cancel with less brings the kill forward.
    c.request(4_500);
    w.tick(4_400);
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    w.tick(4_500);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "a second cancel at once skips what is left of a ladder" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    c.request(100_000);
    w.tick(1_000);
    c.request(1_500);
    w.tick(1_600);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
}

test "a job already past its limit is stopped with no ladder" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    c.request(900);
    w.tick(1_000);
    try std.testing.expectEqual(@as(usize, 0), f.n);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "an if: always() step's ladder ends with the job's limit, not after it" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, true);
    f.fake.in_flight = true;
    c.request(100_000);
    w.tick(1_000);
    w.tick(90_000);
    try std.testing.expectEqual(@as(usize, 0), f.n);
    w.tick(90_001);
    w.tick(97_501);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    w.tick(99_999);
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    w.tick(100_000);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "a step that ended during its ladder takes none of it to the next step" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    c.request(100_000);
    w.tick(1_000);
    f.fake.in_flight = false;
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
    // An `if: always()` step after it hears nothing, and is not killed when the ladder would have
    // ended.
    w.begin(0, 0, true);
    f.fake.in_flight = true;
    w.tick(8_600);
    w.tick(11_100);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
}

test "a ladder's kill that finds nothing between two execs reaches the next exec" {
    // A timeout's: `stop` has cleared the deadline.
    var f: FakeWarn = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null };
    w.begin(0, 1_000, false);
    f.fake.in_flight = true;
    w.tick(1_001);
    f.fake.in_flight = false;
    w.tick(11_001);
    f.fake.in_flight = true;
    w.tick(11_201);
    try std.testing.expectEqual(@as(u32, 1), f.fake.aborted);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, w.end());

    // A cancel's, with the job's limit far off.
    var g: FakeWarn = .{};
    var c: Cancel = .{};
    var x: Watch = .{ .io = std.testing.io, .control = g.control(), .cancel = &c };
    x.begin(0, 0, false);
    g.fake.in_flight = true;
    c.request(300_000);
    x.tick(1_000);
    g.fake.in_flight = false;
    x.tick(11_000);
    g.fake.in_flight = true;
    x.tick(11_200);
    try std.testing.expectEqual(@as(u32, 1), g.fake.aborted);
}

test "a ladder's SIGTERM that finds nothing between two execs reaches the next exec" {
    var f: FakeWarn = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = null };
    w.begin(0, 1_000, false);
    f.fake.in_flight = true;
    w.tick(1_001);
    f.fake.in_flight = false;
    w.tick(8_501);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{.INT}, f.signals());
    f.fake.in_flight = true;
    w.tick(8_701);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    // Once.
    w.tick(8_901);
    try std.testing.expectEqualSlices(std.os.linux.SIG, &.{ .INT, .TERM }, f.signals());
    try std.testing.expectEqual(@as(u32, 0), f.fake.aborted);
}

test "a job cancelled during a timeout's ladder reports the step cancelled, as GitHub does" {
    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 1_000, false);
    f.fake.in_flight = true;
    w.tick(1_001);
    c.request(100_000);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
    // A timeout alone stays one.
    var g: FakeWarn = .{};
    var y: Watch = .{ .io = std.testing.io, .control = g.control(), .cancel = null };
    y.begin(0, 1_000, false);
    g.fake.in_flight = true;
    y.tick(1_001);
    try std.testing.expectEqual(Watch.Interrupt.timed_out, y.end());
}

test "a wait with no process to warn starts no ladder" {
    var f: FakeWarn = .{ .waiting = true };
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    w.begin(0, 0, false);
    f.fake.in_flight = true;
    c.request(100_000);
    w.tick(1_000);
    try std.testing.expect(w.ladder == null);
    w.tick(8_600);
    try std.testing.expectEqual(@as(usize, 1), f.n);
    try std.testing.expectEqual(Watch.Interrupt.cancelled, w.end());
}

test "a stuck log does not hold the watch's lock, so the step's end is not held up" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &aw.writer } };
    var live = [_]std.atomic.Value(u32){ .init(0), .init(0) };
    var ended = [_]std.atomic.Value(bool){ .init(false), .init(false) };
    var replayed = [_]bool{ false, false };
    var cmds = [_]JobLog.StepCommands{ .{}, .{} };
    var line_counts = [_]u32{ 0, 0, 0 };
    var sh: JobLog = .{ .io = io, .arena = arena, .log = &log, .sink_job_id = 0, .live_lines = &live, .ended = &ended, .replayed_steps = &replayed, .commands = &cmds, .line_counts = &line_counts, .mark = "m" };

    var f: FakeWarn = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = io, .control = f.control(), .cancel = &c, .log = &sh };
    w.begin(1, 0, false);
    f.fake.in_flight = true;
    c.request(100_000);
    const Tick = struct {
        fn run(watch: *Watch) void {
            watch.tick(1_000);
        }
    };
    // The log is stuck for as long as this holds its lock.
    sh.mu.lockUncancelable(io);
    var unlocked = false;
    defer if (!unlocked) sh.mu.unlock(io);
    var ticking = try io.concurrent(Tick.run, .{&w});
    defer ticking.cancel(io);
    for (0..500) |_| {
        if (@atomicLoad(usize, &f.n, .acquire) > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqual(@as(usize, 1), f.n);
    try io.sleep(.fromMilliseconds(50), .awake);
    const free = w.mu.tryLock();
    if (free) w.mu.unlock(io);
    unlocked = true;
    sh.mu.unlock(io);
    try std.testing.expect(free);
}

test "a cancel's first reason is the one the job is told" {
    var c: Cancel = .{};
    c.requestBecause(5_000, .runner_stopping);
    c.request(4_000);
    try std.testing.expectEqual(Cancel.Why.runner_stopping, c.why.load(.acquire));
    try std.testing.expectEqual(@as(i64, 4_000), c.hard_deadline_ms.load(.acquire));
}

test "survivesCancel: the step's condition, evaluated with the job cancelled" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var job = testJob(&.{});
    var ev = try Evaluator.init(arena, &job);
    const go: []const job_mod.EnvVar = &.{.{ .name = "GO", .value = "yes" }};
    for ([_]struct { []const u8, bool }{
        .{ "always()", true },
        .{ "cancelled()", true },
        .{ "success()", false },
        .{ "failure()", false },
        .{ "!cancelled()", false },
        .{ "always() && env.GO == 'yes'", true },
        .{ "fromJSON('{')", false },
    }) |case| try std.testing.expectEqual(case[1], try survivesCancel(&ev, case[0], go));
    // The job itself is not cancelled by asking.
    try std.testing.expect(!ev.cancelled);
}

test "a second cancel can shorten the grace period, never lengthen it" {
    var c: Cancel = .{};
    c.request(10_000);
    try std.testing.expect(c.requested.load(.acquire));
    try std.testing.expectEqual(@as(i64, 10_000), c.hard_deadline_ms.load(.acquire));
    c.request(50_000); // GitHub's 5 minutes, after the runner's stop cancelled the job
    try std.testing.expectEqual(@as(i64, 10_000), c.hard_deadline_ms.load(.acquire));
    c.request(2_000); // GitHub no longer has the job: nothing runs on
    try std.testing.expectEqual(@as(i64, 2_000), c.hard_deadline_ms.load(.acquire));
}

test "a whole job: a step past its timeout fails the job, unless it may: what needs success is skipped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_]bool{ false, true }) |may_fail| {
        var hog = testStep("hog");
        hog.timeout_minutes = .{ .lit = "1" };
        if (may_fail) hog.continue_on_error = .{ .lit = "true" };
        var after = testStep("after");
        after.condition = "success()";
        var on_failure = testStep("on-failure");
        on_failure.condition = "failure()";
        // One of the last two runs, whichever way it goes.
        var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .hold = true }, .{ .out = "ran\n" } } };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const res = (try runFaked(arena, &tmp, &fake, .{
            .test_timeout_unit_ms = 300,
        }, testJob(&.{ hog, after, on_failure }))).res;
        try std.testing.expectEqual(@as(u32, 1), fake.aborted.load(.acquire));
        const outcomes: [3]Outcome = if (may_fail) .{ .failure, .success, .skipped } else .{ .failure, .skipped, .success };
        for (outcomes, res.steps) |expected, got| try std.testing.expectEqual(expected, got.outcome);
        try std.testing.expectEqual(may_fail, res.succeeded);
        try std.testing.expect(!res.cancelled);
    }
}

/// Cancels the job, with no time left, once its step runs.
fn cancelOnceHeld(fake: *FakeExec, cancel: *Cancel) void {
    const io = std.testing.io;
    while (!fake.holding.load(.acquire)) io.sleep(.fromMilliseconds(5), .awake) catch return;
    cancel.request(deadlineNow(io));
}

test "a whole job: one cancelled in its last step is cancelled, not failed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // Two actions whose posts ask how the job ended: the step's own end is what tells them.
    var fake: FakeExec = .{
        .arena = arena,
        .answers = &.{ .{ .out = "main\n" }, .{ .out = "main\n" }, .{ .hold = true }, .{ .out = "post-ran\n" } },
        .repos = &.{
            .{ .url = "https://github.com/o/ok.git", .files = &.{
                .{ "action.yml", "runs:\n  using: node24\n  main: m.js\n  post: p.js\n  post-if: success()\n" },
                .{ "m.js", "" },
                .{ "p.js", "" },
            } },
            .{ .url = "https://github.com/o/cancelled.git", .files = &.{
                .{ "action.yml", "runs:\n  using: node24\n  main: m.js\n  post: p.js\n  post-if: cancelled()\n" },
                .{ "m.js", "" },
                .{ "p.js", "" },
            } },
        },
    };
    var cancel: Cancel = .{};
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cancelling = try std.testing.io.concurrent(cancelOnceHeld, .{ &fake, &cancel });
    defer cancelling.cancel(std.testing.io);
    const steps = [_]job_mod.Step{
        usesStep("ok", "o", "ok", "v1", &.{}),
        usesStep("cancelled", "o", "cancelled", "v1", &.{}),
        testStep("last"),
    };
    const ran = try runFaked(arena, &tmp, &fake, .{ .cancel = &cancel }, testJob(&steps));
    const res = ran.res;
    errdefer std.debug.print("{s}\n", .{ran.text});
    for ([_]Outcome{ .success, .success, .cancelled }, res.steps) |expected, got| try std.testing.expectEqual(expected, got.outcome);
    try std.testing.expect(res.cancelled and !res.succeeded);
    try std.testing.expectEqual(@as(usize, 1), res.extra.len);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 4)).script, "o/cancelled/v1/p.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, ran.text, "post-ran") != null);
}

test "a cancel before the first step: the steps that survive it run and are reported (#437)" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var hog = testStep("hog");
    var after = testStep("after");
    after.condition = "success()";
    var always = testStep("always");
    always.condition = "always()";
    var on_cancel = testStep("on-cancel");
    on_cancel.condition = "cancelled()";
    hog.name = "Hog";
    const steps = [_]job_mod.Step{ hog, after, always, on_cancel };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .out = "a\n" }, .{ .out = "b\n" } } };
    var rec: Recorder = .{ .arena = arena };
    var cancel: Cancel = .{};
    cancel.request(deadlineNow(std.testing.io) + 100_000);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const res = (try runFaked(arena, &tmp, &fake, .{
        .cancel = &cancel,
        .observer = .{ .ptr = &rec, .startedFn = Recorder.started, .finishedFn = Recorder.finished },
    }, testJob(&steps))).res;
    // Hog and After are skipped; Always and On cancel run, and each is told to the observer (the
    // live view), so the step list names all four.
    const want = [_][]const u8{
        "finish 1 Hog skipped",
        "finish 2 n skipped",
        "start 3 n t",
        "finish 3 n success",
        "start 4 n t",
        "finish 4 n success",
    };
    try std.testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |expected, got| try std.testing.expectEqualStrings(expected, got);
    const outcomes = [_]Outcome{ .skipped, .skipped, .success, .success };
    for (outcomes, res.steps) |expected, got| try std.testing.expectEqual(expected, got.outcome);
    try std.testing.expect(res.cancelled and !res.succeeded);
}

test "a cancel between steps does not stop the next step" {
    var f: FakeAbort = .{};
    var c: Cancel = .{};
    var w: Watch = .{ .io = std.testing.io, .control = f.control(), .cancel = &c };
    c.requested.store(true, .release);
    w.tick(1_000);
    w.begin(0, 0, false);
    f.in_flight = true;
    w.tick(1_200);
    try std.testing.expectEqual(@as(u32, 0), f.aborted);
    try std.testing.expectEqual(Watch.Interrupt.none, w.end());
}

test "evalCondition" {
    try std.testing.expectEqual(@as(?bool, true), evalCondition("success()", false));
    try std.testing.expectEqual(@as(?bool, false), evalCondition("success()", true));
    try std.testing.expectEqual(@as(?bool, true), evalCondition("failure()", true));
    try std.testing.expectEqual(@as(?bool, true), evalCondition(" always() ", true));
    try std.testing.expectEqual(@as(?bool, null), evalCondition("github.ref == 'x'", false));
}

test "step caching: GITHUB_ENV cannot set the run marker or the runner's other variables" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{ testStep("setup"), testStep("./test.sh") };
    // Set for the steps, `ZIG_RUNNER_RAN` would be what every later step writes as its ran
    // marker: a step replayed from an earlier job would pass for one that ran in this one, and a
    // failure kept from an earlier run would be shown as this run's. The markers' secret, the
    // event and the secret aliases are the runner's too.
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .fc = &.{.{ "env", "MODE=ci\nZIG_RUNNER_RAN=forged\nZIG_RUNNER_MARK=m\nZIG_RUNNER_EVENT={\"forged\":1}\nZIG_SECRET_0=s\n" }} },
        .{ .out = "passed\n" },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{ .step_cache = true, .test_ran_marker = "j1" }, testJob(&steps));
    // Refused with an error annotation each; the step that wrote them goes on.
    try std.testing.expect(faked.res.succeeded);
    try std.testing.expectEqual(@as(usize, 2), fake.next);
    const s2 = try fakeStep(&fake, 2);
    try std.testing.expectEqualStrings("ci", envValue(s2.env, "MODE").?);
    for ([_][]const u8{ "ZIG_RUNNER_RAN", "ZIG_RUNNER_MARK", "ZIG_RUNNER_EVENT", "ZIG_SECRET_0" }) |name| {
        const refused = try std.fmt.allocPrint(arena, "##[error]Can't store {s} using '$GITHUB_ENV' command: it is the runner's own.", .{name});
        try std.testing.expect(std.mem.indexOf(u8, faked.text, refused) != null);
    }
    try std.testing.expect(!std.mem.eql(u8, envValue(s2.env, "ZIG_RUNNER_MARK") orelse "", "m"));
    try std.testing.expect(!std.mem.eql(u8, envValue(s2.env, "ZIG_RUNNER_EVENT") orelse "", "{\"forged\":1}"));
    try std.testing.expect(envValue(s2.env, "ZIG_SECRET_0") == null);
    // The next step still writes the job's own marker, from the runner's variable.
    try std.testing.expectEqualStrings("j1", envValue(s2.env, "ZIG_RUNNER_RAN").?);
    try std.testing.expect(std.mem.indexOf(u8, s2.script, "::zig-file-command::ran' \"${ZIG_RUNNER_RAN-}\"") != null);
}

test "run applies conditions, and logs each step's output as its own, once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var s3 = testStep("c");
    s3.condition = "always()";
    var s4 = testStep("d");
    s4.condition = "success()";
    const steps = [_]job_mod.Step{ testStep("a"), testStep("b"), s3, s4 };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = "from-a\n" },
        .{ .code = 3, .out = "from-b\n" },
        .{ .out = "from-c\n" },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expectEqual(Outcome.success, res.steps[0].outcome);
    try std.testing.expectEqual(Outcome.failure, res.steps[1].outcome);
    try std.testing.expectEqual(@as(i32, 3), res.steps[1].exit_code);
    try std.testing.expectEqual(Outcome.success, res.steps[2].outcome); // always()
    try std.testing.expectEqual(Outcome.skipped, res.steps[3].outcome); // success() after a failure
    try std.testing.expect(!res.succeeded);
    // The skipped step runs nothing.
    try std.testing.expectEqual(@as(usize, 3), fake.next);
    try std.testing.expectError(error.NoSuchStep, fakeStep(&fake, 4));
    // Each step's output is logged as its own, once.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, faked.text, "[job 0 step 1 stdout] from-a\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, faked.text, "[job 0 step 2 stdout] from-b\n"));
}

test "a step's output is logged once, and its markers are not output" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{testStep("a")};
    // The step's own markers come with its output, as its script prints them.
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .out = "live-line\n" }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    try std.testing.expect(faked.res.succeeded);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, faked.text, "live-line\n"));
    // The markers carry the job's secret, so they are markers, not output.
    try std.testing.expect(std.mem.indexOf(u8, faked.text, marker) == null);
}

test "a matcher and a mask in a step's last lines are its own, and apply to the steps after it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{ testStep("flood"), testStep("use") };
    // Step 1's last lines add a matcher and a mask, which step 2 uses.
    const matcher_json = "{\"problemMatcher\":[{\"owner\":\"late\",\"pattern\":[{\"regexp\":" ++
        "\"^A:(.+):(\\\\d+): (.+)$\",\"file\":1,\"line\":2,\"message\":3}]}]}";
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{
            .out = "early\nlate\n::add-matcher::/m.json\n::add-mask::latesecret\n",
            .files = &.{.{ "/m.json", matcher_json }},
        },
        .{ .out = "A:f1:1: matcher hit\nmask latesecret end\n" },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    const got = faked.text;
    // The late line is step 1's, logged before anything of step 2's.
    const late = std.mem.indexOf(u8, got, "[job 0 step 1 stdout] late\n") orelse
        return error.TestUnexpectedResult;
    const step2 = std.mem.indexOf(u8, got, "[job 0 step 2 ") orelse
        return error.TestUnexpectedResult;
    try std.testing.expect(late < step2);
    // Step 2's line matched the matcher; the mask held for step 2.
    try std.testing.expectEqual(@as(usize, 1), res.annotations.len);
    try std.testing.expectEqual(@as(u32, 2), res.annotations[0].step);
    try std.testing.expectEqualStrings("matcher hit", res.annotations[0].an.message);
    try std.testing.expect(std.mem.indexOf(u8, got, "latesecret") == null);
    try std.testing.expect(std.mem.indexOf(u8, got, "mask *** end") != null);
}

test "run evaluates expressions in conditions, names, env, scripts and the steps context" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "variables":{"TOKEN":{"value":"s3cr3t-value","isSecret":true}},
        \\ "environmentVariables":[{"type":2,"map":[{"Key":{"lit":"JOB_ENV"},"Value":{"type":3,"expr":"format('{0}-job', github.ref_name)"}},{"Key":{"lit":"JOB_SECRET"},"Value":{"type":3,"expr":"secrets.TOKEN"}}]}],
        \\ "contextData":{"matrix":null,"github":{"t":2,"d":[{"k":"ref","v":"refs/heads/main"},{"k":"ref_name","v":"main"},{"k":"sha","v":"abc123"},{"k":"repository","v":"o/r"}]}},
        \\ "steps":[
        \\  {"type":"action","reference":{"type":"script"},"id":"s1","contextName":"first","name":"first","condition":"success()",
        \\   "displayNameToken":{"type":3,"expr":"format('Build {0}', github.ref_name)"},
        \\   "environment":{"type":2,"map":[{"Key":{"lit":"STEP_ENV"},"Value":{"type":3,"expr":"github.sha"}}]},
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"type":3,"expr":"format('echo {0} $STEP_ENV {1}', github.sha, env.JOB_ENV)"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s2","contextName":"__run","name":"__run","condition":"success() && (github.ref == 'refs/heads/main')",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo on-main"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s3","contextName":"__run_2","name":"__run_2","condition":"success() && (github.ref == 'refs/heads/other')",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo never"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s4","contextName":"__run_3","name":"__run_3","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"type":3,"expr":"format('echo outcome={0} skipped={1}', steps.first.outcome, steps.__run_2.outcome)"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s5","contextName":"__run_4","name":"__run_4","condition":"success()",
        \\   "environment":{"type":2,"map":[{"Key":{"lit":"DB_PASSWORD"},"Value":{"type":3,"expr":"secrets.TOKEN"}},{"Key":{"lit":"WITH_SECRET"},"Value":{"type":3,"expr":"format('user:{0}@host', secrets.TOKEN)"}}]},
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo uses-secret-env"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s6","contextName":"__run_5","name":"__run_5","condition":"always()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo cleanup"}}]}}
        \\ ]}
    ;
    const job = try job_mod.parse(arena, json);
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{}, .{}, .{}, .{}, .{} } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    const res = faked.res;
    // Names and outcomes.
    try std.testing.expectEqualStrings("Build main", res.steps[0].name);
    try std.testing.expectEqual(Outcome.success, res.steps[0].outcome);
    try std.testing.expectEqual(Outcome.success, res.steps[1].outcome);
    try std.testing.expectEqual(Outcome.skipped, res.steps[2].outcome); // condition false
    try std.testing.expectEqual(Outcome.success, res.steps[3].outcome);
    try std.testing.expectEqual(Outcome.success, res.steps[4].outcome);
    try std.testing.expectEqual(Outcome.success, res.steps[5].outcome);
    try std.testing.expect(res.succeeded);
    // Five steps ran: the skipped one did not.
    try std.testing.expectEqual(@as(usize, 5), fake.next);
    // Evaluated scripts: sha, step env, job env (from an expression), steps.* outcomes.
    const s1 = try fakeStep(&fake, 1);
    try std.testing.expect(std.mem.indexOf(u8, s1.script, "echo abc123 $STEP_ENV main-job") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1.script, "STEP_ENV=abc123") != null);
    try std.testing.expectEqualStrings("main-job", envValue(s1.env, "JOB_ENV").?);
    // `__run_2` is a generated id, which GitHub leaves out of the steps context: it reads as empty.
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 3)).script, "echo outcome=success skipped=") != null);
    // The secret is in no step's script, whatever env carries it.
    for (fake.scripts.items) |script|
        try std.testing.expect(std.mem.indexOf(u8, script, "s3cr3t-value") == null);
    // Nor in the log.
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "s3cr3t-value") == null);
}

test "defaults.run gives run: steps their shell and working directory unless they set their own" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // The workflow's defaults.run, then the job's, which replaces it whole: the workflow's
    // working-directory is gone, and the job's comes from an expression.
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"t"}}}]},
        \\ "defaults":[{"type":2,"map":[{"Key":{"lit":"run"},"Value":{"type":2,"map":[{"Key":{"lit":"working-directory"},"Value":{"lit":"wf"}}]}}]},
        \\  {"type":2,"map":[{"Key":{"lit":"run"},"Value":{"type":2,"map":[{"Key":{"lit":"shell"},"Value":{"lit":"bash"}},{"Key":{"lit":"working-directory"},"Value":{"type":3,"expr":"format('app-{0}', github.ref_name)"}}]}}]}],
        \\ "contextData":{"github":{"t":2,"d":[{"k":"ref_name","v":"main"}]}},
        \\ "steps":[
        \\  {"type":"action","reference":{"type":"script"},"id":"s1","contextName":"__run","name":"__run","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"false | true"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s2","contextName":"__run_2","name":"__run_2","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo own"}},{"Key":{"lit":"shell"},"Value":{"lit":"sh"}},{"Key":{"lit":"workingDirectory"},"Value":{"lit":"own"}}]}}
        \\ ]}
    ;
    const job = try job_mod.parse(arena, json);
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{},
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    try std.testing.expectEqual(@as(usize, 2), fake.next);
    // The step without its own: the defaults' `bash` (pipefail, so `false | true` fails as on
    // GitHub) in the job's directory, and the log header says so.
    const s1 = (try fakeStep(&fake, 1)).script;
    try std.testing.expect(std.mem.indexOf(u8, s1, "cd 'app-main' && ") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "'bash' '--noprofile' '--norc' '-e' '-o' 'pipefail' '/tmp/zig-runner-step-1.sh'") != null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "shell: /usr/bin/bash --noprofile --norc -e -o pipefail {0}") != null);
    // The step's own settings win.
    const s2 = (try fakeStep(&fake, 2)).script;
    try std.testing.expect(std.mem.indexOf(u8, s2, "cd 'own' && ") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "'sh' '-e' '/tmp/zig-runner-step-2.sh'") != null);
    try std.testing.expect(std.mem.indexOf(u8, s2, "app-main") == null);
}

test "defaults.run that cannot be evaluated fails Set up job, and no step runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{testStep("echo never")};
    var job = testJob(&steps);
    job.defaults_run = .{ .shell = .{ .expr = "no_such_function()" } };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    const res = faked.res;
    try std.testing.expect(!res.succeeded);
    try std.testing.expect(res.set_up_failed);
    // No step ran.
    try std.testing.expectEqual(@as(usize, 0), fake.next);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "defaults.run.shell: ") != null);
}

test "a step's shell or working-directory that cannot be evaluated fails the step" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var bad_shell = testStep("echo never");
    bad_shell.action.script.shell = .{ .expr = "no_such_function()" };
    var bad_wd = testStep("echo never");
    bad_wd.action.script.working_directory = .{ .expr = "fromJSON('not json')" };
    bad_wd.condition = "always()";
    var after = testStep("echo after");
    after.condition = "always()";
    const steps = [_]job_mod.Step{ bad_shell, bad_wd, after };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(!res.succeeded);
    try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
    try std.testing.expectEqual(Outcome.failure, res.steps[1].outcome);
    try std.testing.expectEqual(Outcome.success, res.steps[2].outcome);
    // Neither ran: the only exec is the last step's.
    try std.testing.expectEqual(@as(usize, 1), fake.next);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 1)).script, "echo after") != null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "could not evaluate shell: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "could not evaluate working-directory: ") != null);
}

test "the steps context holds only steps with an id of their own, as on GitHub" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // A step without `id:` fails but continues on error; GitHub leaves its generated `__run` out
    // of `steps`, so `contains(steps.*.outcome, 'failure')` is false. A step without any name is
    // left out too.
    var unnamed_fails = testStep("exit 1");
    unnamed_fails.context_name = "__run";
    unnamed_fails.continue_on_error = .{ .lit = "true" };
    const nameless = testStep("true");
    var named = testStep("true");
    named.context_name = "build";
    var check = testStep("");
    check.action.script.script = .{ .expr = "format('echo any-failure={0} generated={1} " ++
        "named={2}', contains(steps.*.outcome, 'failure'), steps.__run.outcome, " ++
        "join(steps.*.outcome, ','))" };
    const steps = [_]job_mod.Step{ unnamed_fails, nameless, named, check };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .code = 1 },
        .{},
        .{},
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    try std.testing.expectEqual(@as(usize, 4), fake.next);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 4)).script, "echo any-failure=false generated= named=success") != null);
}

test "file commands: outputs feed steps.<id>.outputs, GITHUB_ENV and GITHUB_PATH reach later steps" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const json =
        \\{"plan":{"planId":"p"},"jobId":"j","resources":{"endpoints":[{"authorization":{"parameters":{"AccessToken":"ghs_jobtoken"}}}]},
        \\ "contextData":{"github":{"t":2,"d":[{"k":"sha","v":"abc"},{"k":"repository","v":"o/r"},{"k":"ref_name","v":"main"}]}},
        \\ "steps":[
        \\  {"type":"action","reference":{"type":"script"},"id":"s1","contextName":"build","name":"build","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo producing"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s2","contextName":"use","name":"use","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"type":3,"expr":"format('echo version={0} multi={1} env=$FROM_ENV sha={2}', steps.build.outputs.version, steps.build.outputs.notes, env.GITHUB_SHA)"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s3","contextName":"bad","name":"bad","condition":"success()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo writes garbage"}}]}},
        \\  {"type":"action","reference":{"type":"script"},"id":"s4","contextName":"after","name":"after","condition":"always()",
        \\   "inputs":{"type":2,"map":[{"Key":{"lit":"script"},"Value":{"lit":"echo done"}}]}}
        \\ ]}
    ;
    const job = try job_mod.parse(arena, json);
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = "producing\n", .fc = &.{
            .{ "output", "version=1.2.3\nnotes<<EOF\nline a\nline b\nEOF\n" },
            .{ "env", "FROM_ENV=hello\nGITHUB_SHA=evil\nCI=false\nGITHUB_TOKEN=pat\nNODE_OPTIONS=--require=/x.js\n" },
            .{ "path", "/opt/tool/bin\n" },
        } },
        .{ .out = "x\n" },
        .{ .out = "y\n", .fc = &.{
            .{ "output", "this is not valid\n" },
            .{ "env", "BEFORE=1\nnope\nAFTER=2\n" },
        } },
        .{ .out = "z\n" },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    const res = faked.res;
    const log = faked.text;
    const s1 = try fakeStep(&fake, 1);
    const s2 = try fakeStep(&fake, 2);
    const s3 = try fakeStep(&fake, 3);
    const s4 = try fakeStep(&fake, 4);
    // The job's defaults reach the first step.
    try std.testing.expect(hasEnv(s1.env, "GITHUB_SHA=abc"));
    try std.testing.expect(hasEnv(s1.env, "CI=true"));
    // Each step's script writes all of its file commands into one file.
    try std.testing.expect(std.mem.indexOf(u8, s1.script, "/github/file_commands/all_1") != null);
    // Outputs (including a multi-line one) were evaluated into step 2's script.
    try std.testing.expect(std.mem.indexOf(u8, s2.script, "echo version=1.2.3 multi=line a\nline b env=$FROM_ENV sha=evil") != null);
    // GITHUB_ENV and GITHUB_PATH apply to the next step, GITHUB_* and CI included. A default
    // GitHub sets again over the env context keeps its value in the step's env, but the env
    // context has what the step wrote (above); NODE_OPTIONS alone is refused, as an error
    // annotation that does not fail the step.
    try std.testing.expect(hasEnv(s2.env, "FROM_ENV=hello"));
    try std.testing.expect(envValue(s2.env, "PATH") != null);
    try std.testing.expect(std.mem.startsWith(u8, envValue(s2.env, "PATH").?, "/opt/tool/bin:"));
    try std.testing.expect(!hasEnv(s2.env, "GITHUB_SHA=evil"));
    try std.testing.expect(hasEnv(s2.env, "CI=false"));
    try std.testing.expect(hasEnv(s2.env, "GITHUB_TOKEN=pat"));
    try std.testing.expect(envValue(s2.env, "NODE_OPTIONS") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "##[error]Can't store NODE_OPTIONS output parameter using '$GITHUB_ENV' command.") != null);
    try std.testing.expectEqual(Outcome.success, res.steps[0].outcome);
    // The exports stay for the steps after.
    try std.testing.expect(hasEnv(s3.env, "FROM_ENV=hello"));
    // A malformed file command fails the step that wrote it, with GitHub's two errors; always()
    // still runs. What came before the bad line applies, as on GitHub; nothing after it.
    try std.testing.expectEqual(Outcome.failure, res.steps[2].outcome);
    try std.testing.expect(std.mem.indexOf(u8, log, "##[error]Unable to process file command 'output' successfully.") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "##[error]invalid format 'this is not valid' on line 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "##[error]Unable to process file command 'env' successfully.") != null);
    // Its process exited 0, so no exit code is logged, as on GitHub (#214).
    try std.testing.expect(std.mem.indexOf(u8, log, "Process completed with exit code") == null);
    try std.testing.expect(hasEnv(s4.env, "BEFORE=1"));
    try std.testing.expect(envValue(s4.env, "AFTER") == null);
    try std.testing.expectEqual(Outcome.success, res.steps[3].outcome);
}

test "GITHUB_PATH: newest directory first, each once, also before a step env or GITHUB_ENV PATH" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var custom = testStep("custom");
    custom.env = &.{.{ .name = "PATH", .value = .{ .lit = "/custom" } }};
    var last = testStep("last");
    last.env = &.{.{ .name = "PATH", .value = .{ .lit = "/x" } }};
    const steps = [_]job_mod.Step{ testStep("first"), custom, last };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .fc = &.{.{ "path", "/a\n/b\n/a\n/c\n" }} },
        .{ .fc = &.{ .{ "env", "PATH=/env\n" }, .{ "path", "/b\n" } } },
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    try std.testing.expect(faked.res.succeeded);
    // GitHub keeps [/b, /a, /c] and prepends it reversed, before the image's PATH.
    const s2 = try fakeStep(&fake, 2);
    try std.testing.expect(std.mem.startsWith(u8, envValue(s2.env, "PATH").?, "/c:/a:/b:/"));
    try std.testing.expect(std.mem.indexOf(u8, s2.script, "PATH=/c:/a:/b:/custom") != null);
    // /b again moves to the front, here and before the next step's own PATH; a PATH set
    // through GITHUB_ENV keeps every directory in front of it, and replaces the image's.
    const s3 = try fakeStep(&fake, 3);
    try std.testing.expectEqualStrings("/b:/c:/a:/env", envValue(s3.env, "PATH").?);
    try std.testing.expect(std.mem.indexOf(u8, s3.script, "PATH=/b:/c:/a:/x") != null);
}

test "GITHUB_PATH in a container job: the directories, then the container's own PATH, over any PATH" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var custom = testStep("custom");
    custom.env = &.{.{ .name = "PATH", .value = .{ .lit = "/custom" } }};
    const steps = [_]job_mod.Step{ testStep("first"), custom, testStep("last") };
    // The container's image, from a registry, with its own PATH.
    const own = "/usr/local/bin:/usr/bin";
    var tar: oci_layer.TestTar = .{ .a = arena };
    try tar.add(.{ .path = "etc/passwd", .body = "root:x:0:0:root:/root:/bin/sh\n" });
    const img = try testregistry.testImage(arena, "test/node", "20", &.{try tar.finish()}, "\"PATH=" ++ own ++ "\"", false);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    var job = testJob(&steps);
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/node:20") } };
    var fake: FakeExec = .{
        .arena = arena,
        .answers = &.{
            .{ .fc = &.{.{ "path", "/a\n/b\n" }} },
            .{ .fc = &.{.{ "env", "PATH=/from-github-env\n" }} },
            .{},
        },
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ran = try runFaked(arena, &tmp, &fake, .{}, job);
    errdefer std.debug.print("{s}\n", .{ran.text});
    try std.testing.expect(ran.res.succeeded);
    // GitHub's `docker exec -e PATH="<directories>:<container PATH>"` comes after the step's env.
    const second = try fakeStep(&fake, 2);
    try std.testing.expectEqualStrings("/b:/a:" ++ own, envValue(second.env, "PATH").?);
    try std.testing.expect(std.mem.indexOf(u8, second.script, "/custom") == null);
    // ...and after a PATH written to GITHUB_ENV.
    const third = try fakeStep(&fake, 3);
    try std.testing.expectEqualStrings("/b:/a:" ++ own, envValue(third.env, "PATH").?);
    try std.testing.expect(std.mem.indexOf(u8, third.script, "/from-github-env") == null);
}

test "an output set twice keeps its last value, case-insensitively; GITHUB_OUTPUT beats set-output" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var first = testStep("x");
    first.context_name = "p";
    var after = testStep("");
    after.action.script.script = .{ .expr = "format('echo v={0} legacy={1} both={2}', " ++
        "steps.p.outputs.v, steps.p.outputs.LEGACY, steps.p.outputs.both)" };
    const steps = [_]job_mod.Step{ first, after };
    const legacy = "::set-output name=Legacy::old\n::set-output name=legacy::new\n" ++
        "::set-output name=both::from-command\n";
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = legacy, .fc = &.{.{ "output", "v=1\nV=2\nboth=from-file\n" }} },
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    try std.testing.expect(faked.res.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 2)).script, "echo v=2 legacy=new both=from-file") != null);
}

const Recorder = struct {
    events: std.ArrayList([]const u8) = .empty,
    arena: Allocator,

    fn started(ptr: *anyopaque, number: u32, name: []const u8, started_ms: i64) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        const msg = std.fmt.allocPrint(
            self.arena,
            "start {d} {s} {s}",
            .{ number, name, if (started_ms > 0) "t" else "-" },
        ) catch return;
        self.events.append(self.arena, msg) catch {};
    }

    fn finished(ptr: *anyopaque, number: u32, r: StepResult) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
        const msg = std.fmt.allocPrint(
            self.arena,
            "finish {d} {s} {s}",
            .{ number, r.name, @tagName(r.outcome) },
        ) catch return;
        self.events.append(self.arena, msg) catch {};
    }
};

test "the observer sees each step start and finish, including skipped and failed-to-evaluate steps" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var s2 = testStep("never");
    s2.condition = "failure()";
    var s3 = testStep("x");
    s3.action = .{ .unsupported = "not supported here" };
    const steps = [_]job_mod.Step{ testStep("ok"), s2, s3, testStep("bad") };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .out = "a\n" }} };
    var rec: Recorder = .{ .arena = arena };
    var step_ends: std.Io.Writer.Allocating = .init(arena);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // step 3 is unsupported (fails without running); step 4 is skipped by success() afterwards.
    _ = try runFaked(arena, &tmp, &fake, .{
        .observer = .{ .ptr = &rec, .startedFn = Recorder.started, .finishedFn = Recorder.finished },
        .step_ends = &step_ends,
        .sink_job_id = 55,
    }, testJob(&steps));

    // Each step's `step-end:` line has its time and result; what it did not measure is `?`, and a
    // step that never ran measured nothing.
    var lines = std.mem.splitScalar(u8, step_ends.written(), '\n');
    const tail = " cpu_ms=? mem_peak=? io_read=? io_write=? majflt=? minflt=? spawn_ms=? " ++
        "namespaces_ms=? overlay_ms=? binds_ms=? root_ms=? exit_ms=?";
    const first = lines.next().?;
    try std.testing.expect(std.mem.startsWith(u8, first, "step-end: job=55 step=1 name='n' result=success wall_ms="));
    for ([_][]const u8{
        "step-end: job=55 step=2 name='n' result=skipped wall_ms=0.0" ++ tail,
        "step-end: job=55 step=3 name='n' result=failure wall_ms=0.0" ++ tail,
        "step-end: job=55 step=4 name='n' result=skipped wall_ms=0.0" ++ tail,
    }) |expected| try std.testing.expectEqualStrings(expected, lines.next().?);

    const want = [_][]const u8{
        "start 1 n t", // the step has begun, with a start time
        "finish 1 n success",
        "finish 2 n skipped", // failure() was false: reported once, never "started"
        "finish 3 n failure", // unsupported: reported once, never "started"
        "finish 4 n skipped", // success() after a failure
    };
    try std.testing.expectEqual(want.len, rec.events.items.len);
    for (want, rec.events.items) |expected, got| try std.testing.expectEqualStrings(expected, got);
}

// --- composite actions ---

test "steps see the name the runner registered under" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var st = testStep("");
    st.action.script.script = .{ .expr = "format('echo {0}', runner.name)" };
    const steps = [_]job_mod.Step{st};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{}} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try runFaked(arena, &tmp, &fake, .{ .runner_name = "zig-1a2b3c4d" }, testJob(&steps));
    const s1 = try fakeStep(&fake, 1);
    try std.testing.expectEqualStrings("zig-1a2b3c4d", envValue(s1.env, "RUNNER_NAME").?);
    try std.testing.expect(std.mem.indexOf(u8, s1.script, "echo zig-1a2b3c4d") != null);
}

test "the workspace is where GitHub's runner puts it, /__w in a container job" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var job = testJob(&.{});
    job.github.repository = "Lementknight/zig-actions-runner";
    try std.testing.expectEqualStrings("/home/runner/work/zig-actions-runner/zig-actions-runner", try jobWorkspace(arena, job));
    try std.testing.expectEqualStrings("/home/runner/work/_temp", try jobTemp(arena, job));
    job.container = .{ .name = "", .image = .{ .lit = "golang:1.26" } };
    try std.testing.expectEqualStrings("/__w/zig-actions-runner/zig-actions-runner", try jobWorkspace(arena, job));
    try std.testing.expectEqualStrings("/__w/_temp", try jobTemp(arena, job));
}

test "logs read like GitHub's: Set up job, then each step's header with its shell, env or inputs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var run_step = testStep("echo one\necho two");
    run_step.env = &.{
        .{ .name = "GREETING", .value = .{ .lit = "hi" } },
        .{ .name = "TOKEN", .value = .{ .lit = "s3cr3t-value" } },
    };
    var sh_step = testStep("echo own");
    sh_step.action.script.shell = .{ .lit = "sh" };
    const steps = [_]job_mod.Step{ run_step, sh_step };
    var job = testJob(&steps);
    job.secrets = &.{"s3cr3t-value"};
    job.display_name = "build (linux)";
    job.runner_group = "Default";
    job.token_permissions = "{\"Contents\":\"read\",\"PullRequests\":\"write\"}";
    job.env = &.{.{ .name = "FROM_JOB", .value = .{ .lit = "j" } }};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{}, .{} } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{ .runner_name = "zig-1a2b3c4d" }, job);
    try std.testing.expect(faked.res.succeeded);
    const out = faked.text;
    const want_in_order = [_][]const u8{
        // GitHub's protocol version, then this build's own, which is the line a job's log is read
        // for when a machine is behaving unexpectedly.
        "[job 0 step 0 stdout] Current runner version: '" ++ broker.version ++ "' (zig-runner " ++ build_version.string ++ ")",
        "[job 0 step 0 stdout] Runner name: 'zig-1a2b3c4d'",
        "[job 0 step 0 stdout] Runner group name: 'Default'",
        "[job 0 step 0 stdout] ##[group]GITHUB_TOKEN Permissions",
        "[job 0 step 0 stdout] Contents: read",
        "[job 0 step 0 stdout] PullRequests: write",
        "[job 0 step 0 stdout] Secret source: Actions",
        "[job 0 step 0 stdout] Prepare workflow directory",
        "[job 0 step 0 stdout] Complete job name: build (linux)",
        "[job 0 step 1 stdout] ##[group]Run echo one",
        "[job 0 step 1 stdout] echo one",
        "[job 0 step 1 stdout] echo two",
        "[job 0 step 1 stdout] shell: /usr/bin/bash -e {0}",
        "[job 0 step 1 stdout] env:",
        "[job 0 step 1 stdout]   FROM_JOB: j",
        "[job 0 step 1 stdout]   GREETING: hi",
        "[job 0 step 1 stdout]   TOKEN: ***",
        "[job 0 step 1 stdout] ##[endgroup]",
        "[job 0 step 2 stdout] ##[group]Run echo own",
        "[job 0 step 2 stdout] shell: /usr/bin/sh -e {0}",
    };
    var at: usize = 0;
    for (want_in_order) |want| {
        const i = std.mem.indexOfPos(u8, out, at, want) orelse {
            std.debug.print("missing (in order): {s}\nlog:\n{s}\n", .{ want, out });
            return error.TestUnexpectedResult;
        };
        at = i + want.len;
    }
    // The default shell is GitHub's `bash -e` (no pipefail); an explicit `sh` stays `sh -e`.
    const s1 = (try fakeStep(&fake, 1)).script;
    try std.testing.expect(std.mem.indexOf(u8, s1, "printf '%s' 'echo one\necho two' > /tmp/zig-runner-step-1.sh") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "\"$zig_shell\" '-e' '/tmp/zig-runner-step-1.sh'") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 2)).script, "'sh' '-e' '/tmp/zig-runner-step-") != null);
}

test "masks a step sets, and the job's secrets, keep a job output and a step's name from leaving unmasked" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // The step's name names a secret; the step masks an OIDC-style token and outputs it (#96).
    var st = testStep("mint");
    st.context_name = "m";
    st.name_expr = "format('Deploy with {0}', 'hunter2-secret')";
    const steps = [_]job_mod.Step{st};
    var job = testJob(&steps);
    job.secrets = &.{"hunter2-secret"};
    job.outputs = &.{
        .{ .name = "token", .value = .{ .expr = "steps.m.outputs.token" } },
        .{ .name = "fine", .value = .{ .lit = "ok" } },
    };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = "::add-mask::minted-token-123\n", .fc = &.{.{ "output", "token=minted-token-123\n" }} },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    try std.testing.expectEqualStrings("Deploy with ***", res.steps[0].name);
    try std.testing.expectEqual(@as(usize, 1), res.outputs.len);
    try std.testing.expectEqualStrings("fine", res.outputs[0].name);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "minted-token-123") == null);
}

test "job outputs are evaluated after the steps; one carrying a secret is skipped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var st = testStep("echo version=1.2.3 >> $GITHUB_OUTPUT");
    st.context_name = "v";
    const steps = [_]job_mod.Step{st};
    var job = testJob(&steps);
    job.secrets = &.{"s3cr3t-value"};
    job.outputs = &.{
        .{ .name = "version", .value = .{ .expr = "steps.v.outputs.version" } },
        .{ .name = "literal", .value = .{ .lit = "fixed" } },
        .{ .name = "combined", .value = .{ .expr = "format('v={0}', steps.v.outputs.version)" } },
        .{ .name = "leak", .value = .{ .lit = "token s3cr3t-value" } },
    };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .fc = &.{.{ "output", "version=1.2.3\n" }} }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const res = (try runFaked(arena, &tmp, &fake, .{}, job)).res;
    try std.testing.expect(res.succeeded);
    try std.testing.expectEqual(@as(usize, 3), res.outputs.len);
    try std.testing.expectEqualStrings("version", res.outputs[0].name);
    try std.testing.expectEqualStrings("1.2.3", res.outputs[0].value);
    try std.testing.expectEqualStrings("fixed", res.outputs[1].value);
    try std.testing.expectEqualStrings("v=1.2.3", res.outputs[2].value);
    const want = [_][]const u8{ "Evaluate and set job outputs", "Set output 'version'", "Set output 'literal'", "Set output 'combined'", "##[warning]Skip output 'leak' since it may contain secret." };
    try std.testing.expectEqual(want.len, res.output_lines.len);
    for (want, res.output_lines) |wnt, got| try std.testing.expectEqualStrings(wnt, got);
}

test "environment.url is evaluated after the steps and reported, unless it carries a secret" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var st = testStep("echo page=https://pr-7.example.test >> $GITHUB_OUTPUT");
    st.context_name = "deploy";
    const steps = [_]job_mod.Step{st};
    const Case = struct { url: job_mod.Template, want: ?[]const u8, line: []const u8, ok: bool };
    const cases = [_]Case{
        .{ .url = .{ .expr = "steps.deploy.outputs.page" }, .want = "https://pr-7.example.test", .line = "Evaluated environment url: https://pr-7.example.test", .ok = true },
        .{ .url = .{ .lit = "https://x.test/?t=s3cr3t-value" }, .want = null, .line = "##[warning]Skip setting environment url as environment 'preview' may contain secret.", .ok = true },
        // GitHub fails the job when the url cannot be evaluated.
        .{ .url = .{ .expr = "fromJSON('not json')" }, .want = null, .line = "##[error]Failed to evaluate environment url", .ok = false },
    };
    for (cases) |c| {
        var job = testJob(&steps);
        job.secrets = &.{"s3cr3t-value"};
        job.environment = .{ .name = "preview", .url = c.url };
        var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .fc = &.{.{ "output", "page=https://pr-7.example.test\n" }} }} };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const res = (try runFaked(arena, &tmp, &fake, .{}, job)).res;
        try std.testing.expectEqual(c.ok, res.succeeded);
        if (c.want) |u| try std.testing.expectEqualStrings(u, res.environment_url.?) else try std.testing.expect(res.environment_url == null);
        try std.testing.expectEqualStrings("Evaluate and set environment url", res.output_lines[0]);
        try std.testing.expectEqualStrings(c.line, res.output_lines[1]);
    }
}

test "workflow commands in a step's output: masks, groups, annotations, debug, set-output, stop-commands" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var after = testStep("");
    after.action.script.script = .{ .expr = "format('echo got={0}', steps.cmds.outputs.legacy)" };
    var first = testStep("x");
    first.context_name = "cmds";
    const steps = [_]job_mod.Step{ first, after };
    const out1 =
        "before s3cr3t-token\n::add-mask::s3cr3t-token\nafter s3cr3t-token\n" ++
        "::group::Install%25\ninside\n::endgroup::\n" ++
        "::error file=a.js,line=1::bad%0Asecond line\n::warning::careful\n::debug::hidden\n" ++
        "::set-output name=legacy::42\n" ++
        "::stop-commands::tok\n::group::not a group\n::add-mask::not-masked\n::tok::\n::notice::back\n";
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .out = out1 }, .{ .out = "s3cr3t-token in step 2\n" } } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    const want =
        \\[job 0 step 1 stdout] before s3cr3t-token
        \\[job 0 step 1 stdout] after ***
        \\[job 0 step 1 stdout] ##[group]Install%
        \\[job 0 step 1 stdout] inside
        \\[job 0 step 1 stdout] ##[endgroup]
        \\[job 0 step 1 stdout] ##[error]bad
        \\[job 0 step 1 stdout] second line
        \\[job 0 step 1 stdout] ##[warning]careful
        \\[job 0 step 1 stdout] ::stop-commands::tok
        \\[job 0 step 1 stdout] ::group::not a group
        \\[job 0 step 1 stdout] ::tok::
        \\[job 0 step 1 stdout] ##[notice]back
    ;
    const got = faked.text;
    var it = std.mem.splitScalar(u8, want, '\n');
    var pos: usize = 0;
    while (it.next()) |line| {
        const i = std.mem.indexOfPos(u8, got, pos, line) orelse {
            std.debug.print("missing, in order: {s}\n--- log:\n{s}\n", .{ line, got });
            return error.TestUnexpectedResult;
        };
        pos = i + line.len;
    }
    // Lines that must not be logged: the mask command, debug (ACTIONS_STEP_DEBUG is off). The
    // lines that stop and resume commands are, as GitHub logs them.
    for ([_][]const u8{ "add-mask::s3cr3t", "hidden", "::set-output" }) |no| try std.testing.expect(std.mem.indexOf(u8, got, no) == null);
    // While stopped, commands are plain text; afterwards they work again.
    try std.testing.expect(std.mem.indexOf(u8, got, "] ::group::not a group") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "] ::add-mask::not-masked") != null);
    try std.testing.expect(std.mem.indexOf(u8, got, "##[notice]back") != null);
    // The mask holds for later steps, and set-output reached steps.<id>.outputs.
    try std.testing.expect(std.mem.indexOf(u8, got, "[job 0 step 2 stdout] *** in step 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 2)).script, "echo got=42") != null);
    // Annotations for completejob: the error points to its file; the others, to their line in the
    // step's log.
    try std.testing.expectEqual(@as(usize, 3), res.annotations.len);
    const err = res.annotations[0];
    try std.testing.expectEqual(@as(u32, 1), err.step);
    try std.testing.expectEqualStrings("a.js", err.an.file.?);
    try std.testing.expectEqualStrings("1", err.an.line.?);
    try std.testing.expectEqualStrings("bad\nsecond line", err.an.message);
    var n: u32 = 0;
    var lines = std.mem.splitScalar(u8, got, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "[job 0 step 1 stdout] ")) continue;
        n += 1;
        if (std.mem.endsWith(u8, l, "##[warning]careful")) break;
    }
    try std.testing.expectEqualStrings("warning", res.annotations[1].an.level);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{d}", .{n}), res.annotations[1].an.line.?);
    try std.testing.expectEqualStrings("notice", res.annotations[2].an.level);
}

test "stop-commands: a long token is masked, a refused one fails the step and stops nothing" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{testStep("x")};
    const out1 = "::stop-commands::a1b2c3d4e5f6\n::warning::stopped\n::a1b2c3d4e5f6::\n" ++
        "::stop-commands::pause-logging\n::add-mask::hidden-after\nsee hidden-after\n";
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .out = out1 }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    const want =
        \\[job 0 step 1 stdout] ::stop-commands::***
        \\[job 0 step 1 stdout] ::warning::stopped
        \\[job 0 step 1 stdout] ::***::
        \\[job 0 step 1 stdout] ##[error]You cannot use a endToken that is an empty string, the string 'pause-logging', or another workflow command.
        \\[job 0 step 1 stdout] see ***
    ;
    const got = faked.text;
    var it = std.mem.splitScalar(u8, want, '\n');
    var pos: usize = 0;
    while (it.next()) |line| {
        const i = std.mem.indexOfPos(u8, got, pos, line) orelse {
            std.debug.print("missing, in order: {s}\n--- log:\n{s}\n", .{ line, got });
            return error.TestUnexpectedResult;
        };
        pos = i + line.len;
    }
    try std.testing.expect(std.mem.indexOf(u8, got, "a1b2c3d4e5f6") == null);
    // The refused token failed the step, though its process succeeded.
    try std.testing.expect(!res.succeeded);
    try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
}

test "set-env and add-path fail the step, unless ACTIONS_ALLOW_UNSECURE_COMMANDS is true" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var after = testStep("");
    after.action.script.script = .{ .expr = "format('echo x={0}', env.X)" };
    after.condition = "always()";
    const steps = [_]job_mod.Step{ testStep("x"), after };
    const out1 = "::set-env name=X::1\n::add-path::/opt/x\n" ++
        "::set-env name=NODE_OPTIONS::--require=/x.js\n";
    for ([_]?[]const u8{ null, "false", "True" }) |allow| {
        var job = testJob(&steps);
        if (allow) |v| job.env = &.{.{ .name = "ACTIONS_ALLOW_UNSECURE_COMMANDS", .value = .{ .lit = v } }};
        const allowed = allow != null and std.mem.eql(u8, allow.?, "True");
        var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .out = out1 }, .{} } };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const faked = try runFaked(arena, &tmp, &fake, .{}, job);
        const res = faked.res;
        const got = faked.text;
        const step2 = try fakeStep(&fake, 2);
        if (allowed) {
            // As GitHub: the variable and the directory reach the next step; NODE_OPTIONS is
            // refused with an error that does not fail the step.
            try std.testing.expect(res.succeeded);
            try std.testing.expectEqual(Outcome.success, res.steps[0].outcome);
            try std.testing.expectEqualStrings("1", envValue(step2.env, "X").?);
            try std.testing.expect(std.mem.startsWith(u8, envValue(step2.env, "PATH").?, "/opt/x:/"));
            try std.testing.expect(std.mem.indexOf(u8, step2.script, "echo x=1") != null);
            try std.testing.expect(envValue(step2.env, "NODE_OPTIONS") == null);
            try std.testing.expect(std.mem.indexOf(u8, got, "##[error]Can't update NODE_OPTIONS environment variable using ::set-env:: command.") != null);
            try std.testing.expect(std.mem.indexOf(u8, got, "is disabled") == null);
        } else {
            // Each command is an error that fails the step, though its process succeeded.
            try std.testing.expect(!res.succeeded);
            try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
            try std.testing.expect(std.mem.indexOf(u8, got, "##[error]Unable to process command '::set-env name=X::1' successfully.") != null);
            try std.testing.expect(std.mem.indexOf(u8, got, "##[error]The `set-env` command is disabled.") != null);
            try std.testing.expect(std.mem.indexOf(u8, got, "##[error]Unable to process command '::add-path::/opt/x' successfully.") != null);
            try std.testing.expect(std.mem.indexOf(u8, got, "##[error]The `add-path` command is disabled.") != null);
            // No exit code is logged: GitHub logs only the process's own, and it exited 0
            // (#214).
            try std.testing.expect(std.mem.indexOf(u8, got, "Process completed with exit code") == null);
            try std.testing.expect(envValue(step2.env, "X") == null);
            try std.testing.expect(std.mem.indexOf(u8, envValue(step2.env, "PATH") orelse "", "/opt/x") == null);
        }
    }
}

test "ACTIONS_STEP_DEBUG shows ::debug:: lines" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{testStep("x")};
    var job = testJob(&steps);
    job.secret_vars = &.{.{ .name = "ACTIONS_STEP_DEBUG", .value = "true" }};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .out = "::debug::shown%0Anow\n" }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    _ = faked.res;
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "##[debug]shown\n[job 0 step 1 stdout] now\n") != null);
}

test "what a step writes to GITHUB_STEP_SUMMARY is kept for upload" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{ testStep("x"), testStep("y") };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .fc = &.{.{ "step_summary", "# Results\n| a | b |\n" }} }, .{} } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    errdefer std.debug.print("{s}\n", .{faked.text});
    // A job that never ran its steps has none: a failure here, not an index out of bounds.
    try std.testing.expect(res.summaries.len >= 2);
    try std.testing.expectEqualStrings("# Results\n| a | b |\n", res.summaries[0]);
    try std.testing.expectEqualStrings("", res.summaries[1]);
}

test "a malformed GITHUB_STATE fails the step that wrote it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{testStep("x")};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{ .fc = &.{.{ "state", "pid=7\nnot state\n" }} }} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(!res.succeeded);
    try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "##[error]Unable to process file command 'state' successfully.") != null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "##[error]invalid format 'not state' on line 2") != null);
}

test "the 1 MiB summary limit is per file: a composite's steps add up past it, one file over is dropped" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const composite =
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: one
        \\    - shell: bash
        \\      run: two
    ;
    const steps = [_]job_mod.Step{ usesStep("sum", "o", "sum", "v1", &.{}), testStep("big") };
    const summary = struct {
        fn of(ar: Allocator, size: usize) ![]const u8 {
            const text = try ar.alloc(u8, size);
            @memset(text, 'a');
            return text;
        }
    }.of;
    var fake: FakeExec = .{
        .arena = arena,
        .answers = &.{
            .{ .fc = &.{.{ "step_summary", try summary(arena, 700 * 1024) }} },
            .{ .fc = &.{.{ "step_summary", try summary(arena, 700 * 1024) }} },
            .{ .fc = &.{.{ "step_summary", try summary(arena, 1024 * 1024 + 1) }} },
        },
        .repos = &.{.{ .url = "https://github.com/o/sum.git", .files = &.{.{ "action.yml", composite }} }},
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const ran = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = ran.res;
    try std.testing.expectEqual(@as(usize, 1400 * 1024), res.summaries[0].len);
    try std.testing.expectEqual(@as(usize, 0), res.summaries[1].len);
    try std.testing.expect(std.mem.indexOf(u8, ran.text, "[job 0 step 2 stdout] ##[error]$GITHUB_STEP_SUMMARY upload aborted, supports content up to a size of 1024k, got 1024k.") != null);
    try std.testing.expect(std.mem.indexOf(u8, ran.text, "step 1 stdout] ##[error]$GITHUB_STEP_SUMMARY") == null);
}

test "with id-token: write, every step can request OIDC tokens, and so always runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{ testStep("one"), testStep("two") };
    for ([_]bool{ true, false }) |granted| {
        var job = testJob(&steps);
        job.secrets = &.{"ghs_jobtoken"};
        job.job_token = "ghs_jobtoken";
        if (granted) job.runtime.id_token_url = "https://token.test/idtoken?api-version=2.0";
        var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{}, .{} } };
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const res = (try runFaked(arena, &tmp, &fake, .{ .step_cache = true }, job)).res;
        try std.testing.expect(res.succeeded);
        try std.testing.expectEqual(@as(usize, 2), fake.next);
        for (fake.scripts.items) |script| try std.testing.expect(std.mem.indexOf(u8, script, "ghs_") == null);
        for (1..3) |n| {
            const s = try fakeStep(&fake, n);
            if (!granted) {
                try std.testing.expect(std.mem.indexOf(u8, s.script, "ACTIONS_ID_TOKEN") == null);
                try std.testing.expect(envValue(s.env, "ACTIONS_ID_TOKEN_REQUEST_URL") == null);
                continue;
            }
            try std.testing.expect(std.mem.indexOf(u8, s.script, "'ACTIONS_ID_TOKEN_REQUEST_URL=https://token.test/idtoken?api-version=2.0'") != null);
            try std.testing.expect(std.mem.indexOf(u8, s.script, "'ACTIONS_ID_TOKEN_REQUEST_TOKEN='") != null);
            try std.testing.expect(std.mem.indexOf(u8, s.script, "runs this step every time: it can request OIDC tokens (id-token: write)") != null);
        }
    }
}

test "a script that names the commit or a ref runs every time; one that does not can be replayed" {
    try std.testing.expect(readsRunSpecific("go build -ldflags \"-X main.commit=$GITHUB_SHA\" ./..."));
    try std.testing.expect(readsRunSpecific("if [ \"$GITHUB_REF\" = refs/heads/main ]; then ./deploy.sh; fi"));
    try std.testing.expect(readsRunSpecific("echo ${GITHUB_HEAD_REF}"));
    try std.testing.expect(!readsRunSpecific("go test ./..."));
    for ([_][]const u8{ "docker buildx build .", "set -e\ndocker compose up --wait", "x=$(docker build -q .)", "A=1 docker\tps", "docker-compose up -d", "cat docker/x && docker run a" }) |s|
        try std.testing.expect(runsDocker(s));
    for ([_][]const u8{ "go test ./docker", "cp docker/a.conf .", "make docker-build", "echo $docker x", "apt-get install -y docker.io", "my-docker run", "docker" }) |s|
        try std.testing.expect(!runsDocker(s));
    try std.testing.expect(isVolatile("GITHUB_SHA") and isVolatile("GITHUB_REF_NAME") and !isVolatile("GITHUB_REPOSITORY"));
    // Gitea's and Forgejo's own names for them.
    try std.testing.expect(readsRunSpecific("echo $GITEA_RUN_ID") and readsRunSpecific("echo ${FORGEJO_SHA}"));
    try std.testing.expect(readsRunSpecific("jq . $FORGEJO_EVENT_PATH") and !readsRunSpecific("echo $FORGEJO_REPOSITORY $GITEA_ACTIONS"));
    try std.testing.expect(isVolatile("GITEA_RUN_ID") and isVolatile("FORGEJO_REF_NAME"));
    try std.testing.expect(!isVolatile("FORGEJO_REPOSITORY") and !isVolatile("GITEA_ACTIONS") and !isVolatile("FORGEJO_NAME") and !isVolatile("SHA"));
}

test "a step summary is masked before it leaves the steps: the job's secrets, and masks steps add" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const steps = [_]job_mod.Step{ testStep("x"), testStep("y") };
    var job = testJob(&steps);
    job.secrets = &.{"s3cr3t-value"};
    // The second step's mask is the first step's to hide too: the summaries go out at the end.
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .fc = &.{.{ "step_summary", "# s3cr3t-value and later-mask\n" }} },
        .{ .out = "::add-mask::later-mask\n", .fc = &.{.{ "step_summary", "later-mask, czNjcjN0LXZhbHVl\n" }} },
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const res = (try runFaked(arena, &tmp, &fake, .{}, job)).res;
    try std.testing.expect(res.summaries.len >= 2);
    try std.testing.expectEqualStrings("# *** and ***\n", res.summaries[0]);
    try std.testing.expectEqualStrings("***, ***\n", res.summaries[1]);
}

test "a step whose env fails to evaluate fails the job, continue-on-error or not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // 20 characters, 8^5 times: past GitHub's 1 MiB expression memory.
    const f8 = "format('{0}{0}{0}{0}{0}{0}{0}{0}', ";
    var huge = testStep("huge");
    huge.env = &.{.{
        .name = "HUGE",
        .value = .{ .expr = f8 ++ f8 ++ f8 ++ f8 ++ f8 ++ "'xxxxxxxxxxxxxxxxxxxx')))))" },
    }};
    huge.continue_on_error = .{ .lit = "true" };
    const steps = [_]job_mod.Step{ huge, testStep("b") };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{}} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "could not evaluate env: the " ++
        "expression needs more than the 1048576 bytes") != null);
    // As on GitHub, continue-on-error is not applied to a step that never ran: it failed, the
    // job failed, and the next step (success()) was skipped.
    try std.testing.expect(!res.succeeded);
    // It ran nothing.
    try std.testing.expectEqual(@as(usize, 0), fake.next);
    try std.testing.expectEqual(Outcome.failure, res.steps[0].outcome);
    try std.testing.expect(!res.steps[0].continued);
    try std.testing.expectEqual(Outcome.skipped, res.steps[1].outcome);
}

test "a step's if: and name see its own env, and an env error fails it whatever its if: says" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var gated = testStep("gated");
    gated.env = &.{.{ .name = "GO", .value = .{ .lit = "yes" } }};
    gated.condition = "env.GO == 'yes'";
    gated.name_expr = "format('go {0}', env.GO)";
    var bad = testStep("bad");
    bad.env = &.{.{ .name = "BAD", .value = .{ .expr = "fromJSON('{')" } }};
    bad.condition = "false";
    const steps = [_]job_mod.Step{ gated, bad };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{}} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expectEqual(Outcome.success, res.steps[0].outcome);
    try std.testing.expectEqualStrings("go yes", res.steps[0].name);
    try std.testing.expectEqual(@as(usize, 1), fake.next);
    // GitHub evaluates the env first and fails the step on an error, before its `if:`.
    try std.testing.expectEqual(Outcome.failure, res.steps[1].outcome);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "could not evaluate env: ") != null);
    try std.testing.expect(!res.succeeded);
}

test "a step's env cannot change the variables GitHub sets again, though its env context has them" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var step = testStep("");
    step.action.script.script = .{ .expr = "format('echo ctx={0}', env.RUNNER_TEMP)" };
    step.env = &.{
        .{ .name = "RUNNER_TEMP", .value = .{ .lit = "/elsewhere" } },
        .{ .name = "GITHUB_ACTIONS", .value = .{ .lit = "false" } },
        .{ .name = "CI", .value = .{ .lit = "false" } },
        .{ .name = "OWN", .value = .{ .lit = "kept" } },
    };
    const steps = [_]job_mod.Step{step};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{.{}} };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, testJob(&steps));
    const res = faked.res;
    try std.testing.expect(res.succeeded);
    const s1 = (try fakeStep(&fake, 1)).script;
    // GitHub's handlers set the github and runner contexts' variables (and GITHUB_ACTIONS) over
    // the step's env (ScriptHandler.cs), so the process keeps the runner's values; CI, which
    // GitHub sets only when nothing else has, and any other name are the step's.
    try std.testing.expect(std.mem.indexOf(u8, s1, "'RUNNER_TEMP=/elsewhere'") == null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "'GITHUB_ACTIONS=false'") == null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "'CI=false'") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1, "'OWN=kept'") != null);
    // The env context, and the log header, have what the step wrote.
    try std.testing.expect(std.mem.indexOf(u8, s1, "echo ctx=/elsewhere") != null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, "  RUNNER_TEMP: /elsewhere") != null);
}

test "a value masked before it is passed on through GITHUB_ENV is a secret to the steps after" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    // Not one of the job's secrets: a token a step minted (an OIDC exchange) and masked.
    const minted = "minted-token-4242";
    const steps = [_]job_mod.Step{ testStep("./mint-token"), testStep("./deploy.sh") };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .out = "::add-mask::" ++ minted ++ "\n", .fc = &.{.{ "env", "TOKEN=" ++ minted ++ "\n" }} },
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{ .step_cache = true, .test_ran_marker = "j1" }, testJob(&steps));
    try std.testing.expect(faked.res.succeeded);
    for (fake.scripts.items) |script| try std.testing.expect(std.mem.indexOf(u8, script, minted) == null);
    try std.testing.expect(std.mem.indexOf(u8, faked.text, minted) == null);
    const deploy = try fakeStep(&fake, 2);
    try std.testing.expect(std.mem.indexOf(u8, deploy.script, "runs this step every time: it uses " ++
        "secrets (run ") != null);
}

test "a value in GITHUB_ENV masked by a later step makes the steps after that one always run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const late = "masked-later-4242";
    const steps = [_]job_mod.Step{
        testStep("./export-value"),
        testStep("./mask-it"),
        testStep("./deploy.sh"),
    };
    var fake: FakeExec = .{ .arena = arena, .answers = &.{
        .{ .fc = &.{.{ "env", "VALUE=" ++ late ++ "\n" }} },
        .{ .out = "::add-mask::" ++ late ++ "\n" },
        .{},
    } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{ .step_cache = true, .test_ran_marker = "j1" }, testJob(&steps));
    try std.testing.expect(faked.res.succeeded);
    // The step that masks it got it as a plain variable (nothing said it was secret yet), and
    // nothing can take that back; the steps after it run every time.
    try std.testing.expect(std.mem.indexOf(u8, (try fakeStep(&fake, 2)).script, "runs this step every time") == null);
    const deploy = try fakeStep(&fake, 3);
    try std.testing.expect(std.mem.indexOf(u8, deploy.script, late) == null);
    try std.testing.expect(std.mem.indexOf(u8, deploy.script, "runs this step every time: it uses " ++
        "secrets (run ") != null);
}

test "a secret variable set again through GITHUB_ENV as a plain value loses its secret first" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const secret = "job_s3cr3t-value";
    const steps = [_]job_mod.Step{ testStep("./reset-token"), testStep("./use-token") };
    var job = testJob(&steps);
    job.secrets = &.{secret};
    job.env = &.{.{ .name = "TOKEN", .value = .{ .lit = secret } }};
    var fake: FakeExec = .{ .arena = arena, .answers = &.{ .{ .fc = &.{.{ "env", "TOKEN=anonymous\n" }} }, .{} } };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const faked = try runFaked(arena, &tmp, &fake, .{}, job);
    try std.testing.expect(faked.res.succeeded);
    for (fake.scripts.items) |script| try std.testing.expect(std.mem.indexOf(u8, script, secret) == null);
    try std.testing.expectEqualStrings("anonymous", envValue((try fakeStep(&fake, 2)).env, "TOKEN").?);
}

test "an image's name is what is before its digest" {
    try std.testing.expectEqualStrings("ubuntu:24.04", imageName(default_image));
    try std.testing.expectEqualStrings("custom/image:1", imageName("custom/image:1"));
}
