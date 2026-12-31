//! `uses:` actions on the native backend: each remote action fetched by git in the job's image into
//! the job's layers, at `/github/_actions/<owner>/<repo>/<ref>` (`mountFor`), and its `action.yml`
//! read from there.
//!
//! Whether a job can run is decided before the job starts, for the whole job. What a `uses:`
//! action is, though, is in its `action.yml`. So `preload` fetches every remote action the job
//! uses, its composite actions' nested ones too, before "Set up job", with nothing logged, and
//! says why the job cannot run natively when one of them is something native cannot run yet; the
//! job then fails, saying so. Otherwise "Set up job" takes the loaded actions from the Backend
//! (`Exec.loadAction`) and logs them.
//!
//! What runs natively: Docker actions, with a `docker://` image from the native image store or
//! built from their Dockerfile (`docker_action.zig`, `dockerfile.zig`), and composite actions,
//! whose steps are scripts, nested actions and checkouts like the job's. JavaScript actions need
//! a JavaScript runtime mounted in the job's image, from the runner's image store (`js.zig`).
//! Local actions (`uses: ./path`) are not judged before the job: each is read from the
//! workspace when its step runs, whatever the steps before it wrote, and fails saying why when
//! native cannot run it.

const std = @import("std");
const job_mod = @import("../job.zig");
const action = @import("../action.zig");
const expr = @import("../expr.zig");
const job_steps = @import("../steps.zig");
const native_reused_note = @import("../steps/JobLog.zig").native_reused_note;
const Backend = @import("Backend.zig");
const sandbox = @import("sandbox.zig");
const images = @import("images.zig");
const docker_action = @import("docker_action.zig");
const tarball = @import("tarball.zig");
const fetch_retry = @import("../steps/fetch_retry.zig");
const checkout_mod = @import("../steps/checkout.zig");
const Exec = @import("../steps/Exec.zig");
const js = @import("../steps/js.zig");
const config = @import("../config.zig");

const Allocator = std.mem.Allocator;

/// `Exec.loadAction`'s key for an action, so the loaded ones fill its map.
/// It names where the action is fetched from, so `self:` and `$/` of one repository at one commit
/// are one fetch.
pub fn key(arena: Allocator, job: job_mod.Job, u: job_mod.Uses) ![]const u8 {
    const from = try u.resolve(arena, job);
    return std.fmt.allocPrint(arena, "{s} {s}/{s}@{s}", .{ from.server, from.repository, u.path, from.ref });
}

/// Fetches and reads every remote action of `job` into `b.actions`, and says why the job cannot
/// run natively, or null. An action that cannot be fetched or read is not a reason: native
/// "Set up job" fails with it.
pub fn preload(b: *Backend, job: job_mod.Job, js_runtime: config.JsRuntime) !?[]const u8 {
    b.js_runtime = js_runtime;
    for (job.steps) |step| switch (step.action) {
        // A step that never runs (`if: false`) pulls nothing and decides nothing (#351), but its
        // action is fetched: "Set up job" resolves every action, as GitHub's runner does, and
        // looks for the pres of a composite's actions, whatever the step's `if:`.
        .uses => |u| if (try expr.neverTrue(b.arena, step.condition)) {
            if (try fetchOnly(b, job, u, 0)) |why| return why;
        } else if (try reasonFor(b, job, u, 0)) |why| return why,
        else => {},
    };
    return null;
}

/// The remote action `u` fetched, and through a composite action its remote actions: what "Set up
/// job" reads of a step that never runs (`preload`). Only an action with a `pre` is judged, as
/// its pre runs whatever the step's `if:` (GitHub's rule, `Exec.runPre`); why it cannot run
/// natively, or null.
fn fetchOnly(b: *Backend, job: job_mod.Job, u: job_mod.Uses, depth: u32) anyerror!?[]const u8 {
    if (depth > max_depth or u.local) return null;
    const k = try key(b.arena, job, u);
    const lr = b.actions.get(k) orelse lr: {
        const fetched = try fetch(b, job, u);
        try b.actions.put(b.arena, k, fetched);
        break :lr fetched;
    };
    const act = switch (lr) {
        .ok => |a| a,
        .failed, .unresolved => return null,
    };
    switch (act.meta.runs) {
        .composite => |steps| for (steps) |st| {
            const nested = nestedRepo(st) orelse continue;
            if (try fetchOnly(b, job, nested, depth + 1)) |why| return why;
        },
        .node => |nd| if (nd.pre != null) return reasonFor(b, job, u, depth),
        .docker => |dk| if (dk.pre_entrypoint != null) return reasonFor(b, job, u, depth),
    }
    return null;
}

/// A composite step's `uses:` when it names a remote action other than actions/checkout, which
/// is the built-in checkout.
fn nestedRepo(st: action.Step) ?job_mod.Uses {
    const r = switch (action.parseUses(st.uses orelse return null) orelse return null) {
        .repo => |r| r,
        .docker, .local => return null,
    };
    const checkout = std.ascii.eqlIgnoreCase(r.owner, "actions") and
        std.ascii.eqlIgnoreCase(r.name, "checkout") and r.path.len == 0;
    if (checkout) return null;
    return .{ .owner = r.owner, .name = r.name, .path = r.path, .ref = r.ref, .inputs = &.{} };
}

/// GitHub nests composite actions at most this deep (`actions.max_composite_depth`).
const max_depth = 10;

fn reasonFor(b: *Backend, job: job_mod.Job, u: job_mod.Uses, depth: u32) anyerror!?[]const u8 {
    const arena = b.arena;
    if (depth > max_depth) return null;
    // A local action is read when its step runs, from the workspace the steps before it left.
    if (u.local) return null;
    const k = try key(arena, job, u);
    const lr = b.actions.get(k) orelse lr: {
        const fetched = try fetch(b, job, u);
        try b.actions.put(arena, k, fetched);
        break :lr fetched;
    };
    const act = switch (lr) {
        .ok => |a| a,
        .failed, .unresolved => return null,
    };
    return judge(b, job, act.meta, act.ref_label, .{ .dir = act.dir, .sub = act.sub }, depth);
}

/// Where a fetched action's Dockerfile is, for `docker_action.buildReason`.
const Tree = struct { dir: []const u8, sub: []const u8 };

/// Why an action with metadata `meta` cannot run natively, or null.
fn judge(
    b: *Backend,
    job: job_mod.Job,
    meta: action.Metadata,
    label: []const u8,
    where: Tree,
    depth: u32,
) anyerror!?[]const u8 {
    const arena = b.arena;
    switch (meta.runs) {
        // The runtime from the image store (`js.zig`).
        .node => {
            // The musl build on a musl image (`container: alpine`), as `js.zig` mounts it.
            const rt = (if (b.isMusl()) js.runtimes_musl else js.runtimes).get(b.js_runtime);
            return switch (try docker_action.find(arena, b.gpa, b.io, b.images_dir, b.store_cfg.root, rt.image, .none, b.image_tag_ttl_s, &b.held)) {
                .image => null,
                .missing => |why| try std.fmt.allocPrint(arena, "{s} is a JavaScript action, " ++
                    "and its runtime is not here: {s}", .{ label, why }),
            };
        },
        .docker => |dk| {
            if (std.mem.startsWith(u8, dk.image, "docker://"))
                return imageReason(b, dk.image["docker://".len..]);
            const from = if (where.sub.len > 0) where.sub else ".";
            const rel = try std.fs.path.resolvePosix(arena, &.{ from, dk.image });
            return docker_action.buildReason(b, .{
                .dir = where.dir,
                .context = std.fs.path.dirnamePosix(rel) orelse ".",
                .dockerfile = std.fs.path.basenamePosix(rel),
            }, label);
        },
        .composite => |steps| for (steps) |st| {
            // As a job's step that never runs: fetched for "Set up job", not judged.
            if (st.condition) |c| if (try expr.neverTrue(arena, c)) {
                if (nestedRepo(st)) |nested| if (try fetchOnly(b, job, nested, depth + 1)) |why| return why;
                continue;
            };
            const text = st.uses orelse continue;
            const parsed = action.parseUses(text) orelse continue;
            switch (parsed) {
                .docker => |image| if (try imageReason(b, image)) |why| return why,
                // Read when its step runs, as the job's own local actions are.
                .local => {},
                .repo => {
                    const nested = nestedRepo(st) orelse continue;
                    if (try reasonFor(b, job, nested, depth + 1)) |why| return why;
                },
            }
        },
    }
    return null;
}

/// `Exec.loadLocal` on this backend: the local action's `action.yml` read from the workspace as
/// the job's last step left it, layer by layer through no symlink (`Backend.readFile`), with
/// the shared messages (`Exec`). Its files are in the job's layers already: nothing is mounted.
pub fn loadLocal(b: *Backend, x: *Exec, u: job_mod.Uses) !Exec.LoadResult {
    const arena = b.arena;
    const abs = if (u.path.len > 0)
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ x.ev.workspace, u.path })
    else
        x.ev.workspace;
    const label = try std.fmt.allocPrint(arena, "./{s}", .{u.path});
    for ([_][]const u8{ "action.yml", "action.yaml" }) |name| {
        const text = (try b.readFile(try std.fmt.allocPrint(arena, "{s}/{s}", .{ abs, name }))) orelse continue;
        const meta = switch (try action.parse(arena, text)) {
            .ok => |m| m,
            .invalid => |why| return .{ .failed = try std.fmt.allocPrint(
                arena,
                "{s} of {s} {s}",
                .{ name, label, why },
            ) },
        };
        try x.mounted_actions.put(arena, abs, {});
        return .{ .ok = .{ .meta = meta, .dir = "native", .mount = abs, .path = abs, .ref_label = label } };
    }
    return .{ .failed = try std.fmt.allocPrint(
        arena,
        "Can't find 'action.yml' or 'action.yaml' under '{s}'. Did you forget to run " ++
            "actions/checkout before running your local action?",
        .{abs},
    ) };
}

fn imageReason(b: *Backend, image: []const u8) !?[]const u8 {
    return switch (try docker_action.find(b.arena, b.gpa, b.io, b.images_dir, b.store_cfg.root, image, b.deniedToJob(), b.image_tag_ttl_s, &b.held)) {
        .missing => |why| why,
        .image => |img| try docker_action.userReason(b.arena, &.{img.rootfs}, image, img.user),
    };
}

/// Where git reads its global config in the job's image (`git_config_file`).
pub const git_config_path = "/etc/zig-runner-gitconfig";

/// git's global config for the fetch: `safe.directory`, because the fetch is the job's root's and
/// a file:// source is the host's (its files are nobody's to the job's root on a root runner), and
/// git's ownership check would refuse to read it. It is a file and not the environment's config
/// (`GIT_CONFIG_COUNT`, `-c`) because a local fetch spawns `upload-pack` with that stripped
/// (git's `local_repo_env`), and git before 2.50 reads `safe.directory` only from a global or
/// system file there. Written by the runner, bound read-only for the step and gone after it.
///
/// No automatic maintenance or gc either: git 2.48 and later start `git maintenance run --auto`
/// in the background after a fetch, which takes `.git/objects/maintenance.lock` and writes the
/// repository while the step goes on. The checkout's `find . -exec touch` then met the lock gone
/// ("touch: setting times of './.git/objects/maintenance.lock': No such file or directory", the
/// checkout failed), and a fetch into a layer could still be written after its step had ended.
/// Only the runner's own fetches read this file; a job's own git keeps its defaults.
pub const git_config_file: sandbox.Spec.File = .{
    .path = git_config_path,
    .contents = @embedFile("../embedded/gitconfig"),
};

test "the runner's git config turns off git's automatic maintenance and gc, as git reads it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "gitconfig", .data = git_config_file.contents });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const script = try std.fmt.allocPrint(arena,
        \\command -v git >/dev/null || exit 77
        \\export GIT_CONFIG_GLOBAL='{s}/gitconfig' GIT_CONFIG_NOSYSTEM=1
        \\echo "$(git config --global --get maintenance.auto) $(git config --global --get gc.auto) $(git config --global --get safe.directory)"
    , .{root});
    const res = try std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", script } });
    if (res.term == .exited and res.term.exited == 77) return error.SkipZigTest;
    errdefer std.debug.print("git read: {s}{s}\n", .{ res.stdout, res.stderr });
    try std.testing.expect(res.term == .exited and res.term.exited == 0);
    try std.testing.expectEqualStrings("false 0 *\n", res.stdout);
}

/// git's environment in the job's image before the base is made (the container's env is not set
/// yet): its PATH and HOME, no prompt, its global config the runner's own (`git_config_file`: the
/// image's `~/.gitconfig` is not read, so the fetch is the same in every image), and the rest of
/// its config through the environment, never a command line: the job's token for the job's own
/// repository (`own`), as actions/checkout has it.
/// git's stall limit, for an action's fetch and the built-in checkout alike.
pub const git_low_speed_limit = "1000";
pub const git_low_speed_time = "30";

fn gitEnv(b: *Backend, job: job_mod.Job, own: bool) ![]const []const u8 {
    const arena = b.arena;
    const server = std.mem.trimEnd(u8, job.github.server_url, "/");
    var env: std.ArrayList([]const u8) = .empty;
    try env.appendSlice(arena, &.{
        "PATH=" ++ Backend.image_path,
        "HOME=/root",
        "GIT_TERMINAL_PROMPT=0",
        "GIT_CONFIG_GLOBAL=" ++ git_config_path,
        // A transfer that moves less than 1 KB/s for 30 s is a stalled one, not a slow one
        // (an action's fetch is small): git ends it, and `fetch_retry` tries again.
        "GIT_HTTP_LOW_SPEED_LIMIT=" ++ git_low_speed_limit,
        "GIT_HTTP_LOW_SPEED_TIME=" ++ git_low_speed_time,
    });
    var git_config: std.ArrayList([2][]const u8) = .empty;
    if (own and job.gitToken().len > 0) {
        const basic = try std.fmt.allocPrint(arena, "x-access-token:{s}", .{job.gitToken()});
        const enc = std.base64.standard.Encoder;
        const b64 = try arena.alloc(u8, enc.calcSize(basic.len));
        try git_config.append(arena, .{
            try std.fmt.allocPrint(arena, "http.{s}/.extraheader", .{server}),
            try std.fmt.allocPrint(arena, "AUTHORIZATION: basic {s}", .{enc.encode(b64, basic)}),
        });
    }
    if (git_config.items.len == 0) return env.items;
    try env.append(arena, try std.fmt.allocPrint(arena, "GIT_CONFIG_COUNT={d}", .{git_config.items.len}));
    for (git_config.items, 0..) |c, i| {
        try env.append(arena, try std.fmt.allocPrint(arena, "GIT_CONFIG_KEY_{d}={s}", .{ i, c[0] }));
        try env.append(arena, try std.fmt.allocPrint(arena, "GIT_CONFIG_VALUE_{d}={s}", .{ i, c[1] }));
    }
    return env.items;
}

/// The action's repository fetched at its ref into a new layer of the job, as the built-in
/// checkout fetches (`Backend.fetchCheckout`): only the commit, with the job's token for the job's
/// own repository and anonymously for others. `Loaded.dir` is the
/// repository's host directory in that layer, for a Dockerfile's build context.
fn fetch(b: *Backend, job: job_mod.Job, u: job_mod.Uses) !Exec.LoadResult {
    const arena = b.arena;
    const from = try u.resolve(arena, job);
    const repository = from.repository;
    const server = from.server;
    const ref = from.ref;
    const sub = if (u.path.len > 0) try std.fmt.allocPrint(arena, "/{s}", .{u.path}) else "";
    const ref_label = try std.fmt.allocPrint(arena, "{s}{s}@{s}", .{ repository, sub, ref });
    // Before anything is made of them: they name a directory and go to git and a URL.
    if (from.problem()) |why| return .{ .unresolved = try std.fmt.allocPrint(
        arena,
        "Unable to resolve action `{s}`: {s}",
        .{ ref_label, why },
    ) };
    const mount = try mountFor(arena, job, from);
    const tree_key = try std.fmt.allocPrint(arena, "{s} {s}@{s}", .{ server, repository, ref });
    if (b.fetched_trees.get(tree_key)) |prev|
        return readAction(b, u, ref_label, repository, ref, mount, prev.layer, prev.sha);
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    // Nothing is removed: on the default server a ref `v1/b` is a directory inside `v1`'s (as on
    // GitHub), so deleting a mount would delete the other tree. What a fetch of this same directory
    // left half-made (a failed fetch of this server's repository at this ref: the mount names the
    // server, the repository and the ref) is made over: `git init` and `remote set-url` are
    // repeatable, and the fetch and the checkout overwrite.
    try w.writeAll("set -e\nmkdir -p ");
    try job_steps.shellQuote(w, mount);
    try w.writeAll(" && cd ");
    try job_steps.shellQuote(w, mount);
    const url = try std.fmt.allocPrint(arena, "{s}/{s}.git", .{ server, repository });
    try w.writeAll("\ngit init -q\n(git remote add origin ");
    try job_steps.shellQuote(w, url);
    try w.writeAll(" || git remote set-url origin ");
    try job_steps.shellQuote(w, url);
    try w.writeAll(")");
    // `--progress` over `-q`: git prints the server's progress once it is connected, which is what
    // the quiet limit listens for (`Backend.fetch_quiet_limit_ms`); an explicit `--progress` wins
    // over `-q` (git's `transport_set_verbosity`). The progress comes before `rev-parse`'s line,
    // which stays the output's last.
    try w.writeAll("\ngit -c protocol.version=2 fetch -q --progress --depth=1 --no-tags -- origin ");
    try job_steps.shellQuote(w, ref);
    try w.writeAll("\ngit checkout -q --detach FETCH_HEAD\nrm -f .git/FETCH_HEAD\n" ++
        "git rev-parse HEAD\n");
    try tarball.handOver(w, mount, b.uid, b.gid);

    var out: Backend.Captured = .{ .arena = arena };
    var tar_sha: []const u8 = "";
    var ended: sandbox.Ended = .{ .code = 0, .failure = "" };
    // Why the last attempt failed, when it was the runner that stopped it (its time limit).
    var stopped: []const u8 = "";
    // A network failure is tried again (`fetch_retry.zig`), each time in a new layer: the one a
    // failed attempt left, with its half-made `.git`, is dropped first, as for a missing git.
    // Each attempt is stopped at `attempt_limit_ms`, after `fetch_quiet_limit_ms` with nothing
    // printed (a connection that never came up), or at the job's cancel (`Backend.execLimited`),
    // and a transfer that stalls ends by git's own low-speed limit (`gitEnv`).
    const cancel = if (b.cancel) |c| &c.requested else null;
    var retry = fetch_retry.Retrying.init(b.io, cancel, b.fetch_backoff_ms, "action", &b.fetch_budget, b.live_log, 0);
    // Once the image is known to have no git, its script is not run again.
    if (!b.no_git) {
        var env = try gitEnv(b, job, from.token);
        var sha256 = checkout_mod.isSha256(ref);
        if (sha256) env = try std.mem.concat(arena, []const u8, &.{ env, &.{checkout_mod.sha256_env} });
        while (true) {
            out = .{ .arena = arena };
            const mark = b.layers_pushed;
            const ran = try b.execLimited(&.{ "sh", "-c", aw.written() }, env, &.{git_config_file}, 0, 0, out.output(), b.fetch_attempt_limit_ms, b.fetch_quiet_limit_ms);
            ended = ran.ended;
            // `sh` found no git in the image (any image may be the job's, not only the provisioned
            // default one): the action's tarball instead (`tarball.zig`), here and for the job's later
            // fetches.
            if (Backend.gitMissing(ended, &out)) {
                b.dropPushedSince(mark);
                b.no_git = true;
                break;
            }
            if (ended.failure.len == 0 and ended.code == 0) break;
            if (!sha256 and checkout_mod.remoteIsSha256(out.text.items)) {
                sha256 = true;
                env = try std.mem.concat(arena, []const u8, &.{ env, &.{checkout_mod.sha256_env} });
                b.dropPushedSince(mark);
                continue;
            }
            stopped = if (ran.timed_out)
                try std.fmt.allocPrint(arena, "the fetch took longer than {d} seconds", .{b.fetch_attempt_limit_ms / 1000})
            else if (ran.silent)
                try Backend.quietWhy(arena, b.fetch_quiet_limit_ms)
            else
                "";
            const why = if (stopped.len > 0) stopped else if (ended.failure.len > 0) ended.failure else out.text.items;
            const again = try retry.plan(arena, ref_label, why, stopped.len > 0 or fetch_retry.transientText(why));
            // The failed attempt's layer goes whether another follows or not (when it made one:
            // a run that failed before it started leaves the job's earlier layer on top).
            b.dropPushedSince(mark);
            if (!again or !retry.wait()) break;
        }
    }
    if (b.no_git) {
        // The archive is downloaded by this process, from the host's network, where git ran in the
        // job's: a host the workflow names (`https://host/o/r@v1`) is not the host's to reach (a
        // port probe of its loopback, its LAN, a metadata service), however it is spelt or where it
        // redirects. Only the instance's own servers are (`isInstanceServer`).
        if (!isInstanceServer(job, server)) return .{ .unresolved = try std.fmt.allocPrint(
            arena,
            "Unable to resolve action `{s}`: it is on {s}, and the job's image has no git: " ++
                "an action on a server other than the instance's needs git in the image, " ++
                "the runner does not fetch other hosts from its own network",
            .{ ref_label, server },
        ) };
        if (tarball.refProblem(ref)) |why| return .{ .unresolved = try std.fmt.allocPrint(
            arena,
            "Unable to resolve action `{s}`: {s}",
            .{ ref_label, why },
        ) };
        // The job's token goes where it is GitHub's own repository (its API's tarball), or to the
        // instance's archive of any repository the job's token is for (`from.token`).
        const token = job.gitToken();
        var src = if (!from.token or token.len == 0)
            try tarball.actionSource(arena, server, repository, ref)
        else if (job.github.forge == .github and u.source == .default)
            try tarball.checkoutSource(arena, server, repository, ref, token)
        else
            try tarball.instanceSource(arena, server, repository, ref, token);
        src.backoff_ms = b.fetch_backoff_ms;
        // The tarball's own attempts, from the first (not what the git script used up). A
        // lookup, a connection or a stream that fails is tried again (a 5xx or a 429 already is,
        // in `tarball.download`).
        var tar_retry = fetch_retry.Retrying.init(b.io, cancel, b.fetch_backoff_ms, "action", &b.fetch_budget, b.live_log, 0);
        while (true) switch (try tarball.fetchInto(b, mount, src, if (checkout_mod.isSha(ref)) ref else null, 0, 0, .{ .uid = b.uid, .gid = b.gid })) {
            .sha => |s| {
                tar_sha = s;
                break;
            },
            .failed => |why| {
                if (try tar_retry.again(arena, ref_label, why, fetch_retry.transientDownload(why))) continue;
                return .{ .unresolved = try std.fmt.allocPrint(
                    arena,
                    "Unable to resolve action `{s}`: {s}",
                    .{ ref_label, why },
                ) };
            },
        };
    } else if (ended.failure.len > 0 or ended.code != 0) return .{
        .unresolved = try std.fmt.allocPrint(
            arena,
            "Unable to resolve action `{s}`: {s}{s}",
            .{
                ref_label,
                if (stopped.len > 0) stopped else if (ended.failure.len > 0) ended.failure else out.tail(),
                // The instance would have answered a token it takes; this job has none to send.
                if (from.token and job.gitToken().len == 0 and job.github.forge != .github)
                    " (the task has no GITHUB_TOKEN secret, so the fetch had no credentials)"
                else
                    "",
            },
        ),
    };
    const sha = if (b.no_git) tar_sha else out.tail();
    // The tree is the commit's, whoever fetched it and when: keyed so, the base and the steps
    // above it keep their keys from job to job (`Backend.keyFetched`).
    // Whose it is counts too: the same commit fetched for another step user is another tree.
    if (checkout_mod.isSha(sha)) try b.keyFetched(try std.fmt.allocPrint(arena, "an action's tree: {s}/{s}.git " ++
        "at {s} in {s}, its directories too, of {d}:{d}", .{ server, repository, sha, mount, b.uid, b.gid }));

    const layer = try b.layerPath(b.layers.items.len - 1);
    if (checkout_mod.isSha(sha)) try b.fetched_trees.put(arena, tree_key, .{ .layer = layer, .sha = sha });
    return readAction(b, u, ref_label, repository, ref, mount, layer, sha);
}

/// Whether `server` (as `Uses.resolve` gives it) is one the instance named: its own address, or the
/// default actions URL it sent with the task. Not a host a workflow names.
fn isInstanceServer(job: job_mod.Job, server: []const u8) bool {
    const own = std.mem.trimEnd(u8, job.github.server_url, "/");
    const actions = std.mem.trimEnd(u8, job.github.actions_url, "/");
    return std.mem.eql(u8, server, own) or (actions.len > 0 and std.mem.eql(u8, server, actions));
}

/// Where the tree is mounted: GitHub's `/github/_actions/<repository>/<ref>` for the job's default
/// server (as before: `github.action_path` is that, the ref as written), and, for a tree from any
/// other server, under `@<server>` (its whole URL, scheme included, as one escaped segment: `http`
/// and `https` of one host, and two servers' `o/r@v1`, are two trees) with the ref as one directory
/// name (its `/` escaped, so that no mount is inside another, as `o/r@a/b` would be in `o/r@a`).
fn mountFor(arena: Allocator, job: job_mod.Job, from: job_mod.Resolved) ![]const u8 {
    const default = std.mem.trimEnd(u8, if (job.github.actions_url.len > 0) job.github.actions_url else job.github.server_url, "/");
    if (std.mem.eql(u8, from.server, default))
        return std.fmt.allocPrint(arena, "/github/_actions/{s}/{s}", .{ from.repository, from.ref });
    const server = try escapeSegment(arena, from.server);
    const ref = try escapeSegment(arena, from.ref);
    return std.fmt.allocPrint(arena, "/github/_actions/@{s}/{s}/{s}", .{ server, from.repository, ref });
}

test "mountFor: GitHub's path for the default server, one tree per server and scheme otherwise" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var job = std.mem.zeroInit(job_mod.Job, .{});
    job.github.server_url = "https://git.example.org";
    const u: job_mod.Uses = .{ .owner = "o", .name = "r", .ref = "release/v1" };
    // The default server: the path GitHub's runner has, its ref as written.
    try std.testing.expectEqualStrings("/github/_actions/o/r/release/v1", try mountFor(arena, job, try u.resolve(arena, job)));
    var other = u;
    other.source = .url;
    other.url = "http://h.example";
    const plain = try mountFor(arena, job, try other.resolve(arena, job));
    other.url = "https://h.example";
    const tls = try mountFor(arena, job, try other.resolve(arena, job));
    try std.testing.expectEqualStrings("/github/_actions/@https%3A%2F%2Fh.example/o/r/release%2Fv1", tls);
    try std.testing.expect(!std.mem.eql(u8, plain, tls));
}

/// `s` as one path segment, injectively: letters, digits and `-._+@` kept, every other byte as
/// `%XX` (so `h:80` and `h_80` are two names, and `%` itself is escaped).
fn escapeSegment(arena: Allocator, s: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "-._+@", c) != null) {
            try out.append(arena, c);
        } else try out.print(arena, "%{X:0>2}", .{c});
    }
    return out.items;
}

test "escapeSegment: no two inputs share a name, and a ref's slash does not nest a directory" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try std.testing.expectEqualStrings("a%2Fb", try escapeSegment(arena, "a/b"));
    try std.testing.expectEqualStrings("h%3A80", try escapeSegment(arena, "h:80"));
    try std.testing.expectEqualStrings("h_80", try escapeSegment(arena, "h_80"));
    try std.testing.expectEqualStrings("100%25", try escapeSegment(arena, "100%"));
    try std.testing.expectEqualStrings("v1.2-rc+x@y", try escapeSegment(arena, "v1.2-rc+x@y"));
    try std.testing.expect(!std.mem.eql(u8, try escapeSegment(arena, "a/b"), try escapeSegment(arena, "a%2Fb")));
}

/// The action's `action.yml` (or `.yaml`) in `layer`, where its repository's tree is at `mount`.
fn readAction(
    b: *Backend,
    u: job_mod.Uses,
    ref_label: []const u8,
    repository: []const u8,
    ref: []const u8,
    mount: []const u8,
    layer: []const u8,
    sha: []const u8,
) !Exec.LoadResult {
    const arena = b.arena;
    const dir = try std.fmt.allocPrint(arena, "{s}{s}", .{ layer, mount });
    const path = try std.fs.path.resolvePosix(arena, &.{ mount, u.path });
    var name: []const u8 = "action.yml";
    const text = for ([_][]const u8{ "action.yml", "action.yaml" }) |n| {
        const p = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, n });
        switch (try sandbox.readIn(arena, layer, p, Backend.max_read)) {
            .text => |t| {
                name = n;
                break t;
            },
            .missing, .whiteout => {},
        }
    } else return .{ .failed = try std.fmt.allocPrint(
        arena,
        "{s} has no action.yml or action.yaml",
        .{ref_label},
    ) };
    const meta = switch (try action.parse(arena, text)) {
        .ok => |m| m,
        .invalid => |why| return .{ .failed = try std.fmt.allocPrint(
            arena,
            "{s} of {s} {s}",
            .{ name, ref_label, why },
        ) },
    };
    return .{ .ok = .{
        .meta = meta,
        .dir = dir,
        .mount = mount,
        .path = path,
        .sub = u.path,
        .ref_label = ref_label,
        .sha = if (checkout_mod.isSha(sha)) sha else "",
        .repository = repository,
        .ref = ref,
    } };
}

// --- tests ---

const sink = @import("../sink.zig");
const testStep = @import("../testing/steps.zig").testStep;
const testJob = @import("../testing/steps.zig").testJob;
const usesStep = @import("../testing/steps.zig").usesStep;

/// A repository `o/<name>` at `<tmp>/git/o/<name>.git`, bare, holding `files` in one commit
/// tagged `v1`: what the job fetches as `file:///srv/git/o/<name>.git` (`testActions`).
fn testRepo(arena: Allocator, tmp: *std.testing.TmpDir, name: []const u8, files: []const [2][]const u8) !void {
    return testRepoAt(arena, tmp, "", name, files);
}

/// `testRepo` whose commits are `hash`'s (`sha1`, `sha256`); its commit.
fn testRepoOf(arena: Allocator, tmp: *std.testing.TmpDir, hash: []const u8, name: []const u8, files: []const [2][]const u8) ![]const u8 {
    return makeRepo(arena, tmp, hash, "", name, files);
}

/// `testRepo` on another server: `file:///srv/git/<server>/o/<name>.git`, for `server` not "".
fn testRepoAt(arena: Allocator, tmp: *std.testing.TmpDir, server: []const u8, name: []const u8, files: []const [2][]const u8) !void {
    _ = try makeRepo(arena, tmp, "sha1", server, name, files);
}

fn makeRepo(arena: Allocator, tmp: *std.testing.TmpDir, hash: []const u8, server: []const u8, name: []const u8, files: []const [2][]const u8) ![]const u8 {
    const io = std.testing.io;
    const at = if (server.len > 0) try std.fmt.allocPrint(arena, "{s}/", .{server}) else "";
    const work = try std.fmt.allocPrint(arena, "work/{s}{s}", .{ at, name });
    try tmp.dir.createDirPath(io, work);
    for (files) |f| {
        if (std.fs.path.dirnamePosix(f[0])) |d| try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "{s}/{s}", .{ work, d }));
    }
    for (files) |f| try tmp.dir.writeFile(io, .{
        .sub_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ work, f[0] }),
        .data = f[1],
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try tmp.dir.createDirPath(io, try std.fmt.allocPrint(arena, "git/{s}o", .{at}));
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const script = try std.fmt.allocPrint(arena,
        \\set -e
        \\export GIT_DEFAULT_HASH={s}
        \\cd '{s}/{s}'
        \\git init -q -b main . && git add -A
        \\git -c user.name=t -c user.email=t@t commit -q -m one && git tag v1 && git branch v1/b
        \\git clone -q --bare . '{s}/git/{s}o/{s}.git'
        \\git rev-parse HEAD
    , .{ hash, root, work, root, at, name });
    const res = try std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", script } });
    if (res.term != .exited or res.term.exited != 0) {
        std.debug.print("{s}\n", .{res.stderr});
        return error.GitFailed;
    }
    return std.mem.trim(u8, res.stdout, "\n");
}

/// A native backend whose jobs fetch actions from `<tmp>/git`, bound in at /srv/git, with
/// `zr-test/base:1` in the image store.
fn testActions(arena: Allocator, tmp: *std.testing.TmpDir) !Backend.Config {
    var cfg = try Backend.testConfig(arena, tmp);
    cfg.images = try docker_action.testImage(arena, tmp, "zr-test/base:1",
        \\{"config":{"Env":["PATH=/usr/bin:/bin"]}}
    );
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "rootfs/srv/git");
    try tmp.dir.createDirPath(io, "git");
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.binds, &.{.{
        .host = try std.fmt.allocPrint(arena, "{s}/git", .{root}),
        .at = "/srv/git",
    }} });
    return cfg;
}

test "uses: actions natively: a Dockerfile action built in layers, an image action, a composite one" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "dock", &.{
        .{
            "action.yml",
            \\inputs:
            \\  who:
            \\    default: nobody
            \\runs:
            \\  using: docker
            \\  image: Dockerfile
            \\  args:
            \\    - ${{ inputs.who }}
        },
        .{
            "Dockerfile",
            \\FROM zr-test/base:1
            \\COPY entrypoint.sh /entrypoint.sh
            \\RUN chmod 755 /entrypoint.sh && echo built-by-run > /built
            \\ENTRYPOINT ["/entrypoint.sh"]
        },
        .{ "entrypoint.sh", "#!/bin/sh\necho \"hello $1 from $(cat /built) in $PWD\"\n" ++
            "echo greeting=hi >> \"$GITHUB_OUTPUT\"\n" },
    });
    try testRepo(arena, &tmp, "img", &.{.{
        "action.yml",
        \\inputs:
        \\  x: {}
        \\runs:
        \\  using: docker
        \\  image: docker://zr-test/base:1
        \\  entrypoint: sh
        \\  args: ["-c", "echo image action $INPUT_X"]
    }});
    try testRepo(arena, &tmp, "comp", &.{.{
        "action.yml",
        \\inputs:
        \\  v: {}
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: echo composite ${{ inputs.v }} at ${{ github.action_path }}
        \\    - uses: o/img@v1
        \\      with:
        \\        x: nested
    }});

    const who = [_]job_mod.Input{.{ .name = "who", .value = .{ .lit = "world" } }};
    const v = [_]job_mod.Input{.{ .name = "v", .value = .{ .lit = "7" } }};
    var s2 = testStep("echo OUT=$OUT");
    s2.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.dock.outputs.greeting" } }};
    const steps = [_]job_mod.Step{
        usesStep("dock", "o", "dock", "v1", &who),
        s2,
        usesStep("comp", "o", "comp", "v1", &v),
        // Built again: every layer from the store.
        usesStep("again", "o", "dock", "v1", &who),
    };
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
    const expect = [_][]const u8{
        "Engine: native",
        "Download action repository 'o/dock@v1' (SHA:",
        "Download action repository 'o/comp@v1' (SHA:",
        "image: built from Dockerfile",
        "hello world from built-by-run in /github/workspace",
        "OUT=hi",
        "composite 7 at /github/_actions/o/comp/v1",
        "image action nested",
    };
    for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
        std.debug.print("missing {s}\n", .{e});
        return error.TestUnexpectedResult;
    };
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "from built-by-run"));
    // The two layers the build made (the COPY and the RUN), stored once by their keys.
    const io = std.testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}/layers", .{cfg.store}), .{ .iterate = true });
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (!std.mem.startsWith(u8, e.name, ".new-")) n += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), n);
}

test "a Dockerfile's RUN is made again on another day, with what follows it; the COPY before it is not" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "dock", &.{
        .{ "action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{
            "Dockerfile",
            \\FROM zr-test/base:1
            \\COPY a /a
            \\RUN date +%s%N > /made
            \\COPY a /b
            \\ENTRYPOINT ["cat", "/made"]
        },
        .{ "a", "a\n" },
    });
    var job = testJob(&.{usesStep("dock", "o", "dock", "v1", &.{})});
    job.github.server_url = "file:///srv/git";
    const io = std.testing.io;
    for ([_]u64{ 100, 100, 101 }, [_]usize{ 3, 3, 5 }) |day, layers| {
        cfg.today = day;
        const got = try Backend.runNativeJob(arena, cfg, job, .root);
        errdefer std.debug.print("day {d}:\n{s}\n", .{ day, got.text });
        try std.testing.expect(got.res.succeeded);
        var dir = try std.Io.Dir.cwd().openDir(io, try std.fmt.allocPrint(arena, "{s}/layers", .{cfg.store}), .{ .iterate = true });
        defer dir.close(io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |e| n += @intFromBool(!std.mem.startsWith(u8, e.name, ".new-"));
        try std.testing.expectEqual(layers, n);
    }
}

test "an action whose step never runs is fetched for Set up job, not judged: the job stays native" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // Its steps would fail the job if they were judged: an image not in the store.
    try testRepo(arena, &tmp, "dead", &.{.{
        "action.yml",
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - uses: o/inner@v1
        \\    - uses: docker://zr-test/missing:1
    }});
    try testRepo(arena, &tmp, "inner", &.{.{ "action.yml", "runs:\n  using: composite\n  steps:\n    - shell: sh\n      run: echo inner\n" }});
    // A composite that runs, with a step that never does.
    try testRepo(arena, &tmp, "live", &.{.{
        "action.yml",
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - if: false
        \\      uses: o/dead@v1
        \\    - shell: sh
        \\      run: echo live ran
    }});
    var dead = usesStep("dead", "o", "dead", "v1", &.{});
    dead.condition = "false";
    const steps = [_]job_mod.Step{ dead, usesStep("live", "o", "live", "v1", &.{}) };
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    try std.testing.expectEqual(job_steps.Outcome.skipped, res.steps[0].outcome);
    try std.testing.expectEqual(job_steps.Outcome.success, res.steps[1].outcome);
    try std.testing.expect(std.mem.indexOf(u8, text, "Engine: native") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Download action repository 'o/dead@v1' (SHA:") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "live ran") != null);
}

test "a job with an action keeps its steps cached: the action's tree is keyed by its commit" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "comp", &.{.{
        "action.yml",
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: echo composite step
    }});
    const steps = [_]job_mod.Step{ usesStep("comp", "o", "comp", "v1", &.{}), testStep("echo after the action") };
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";
    var texts: [2][]const u8 = undefined;
    for (&texts, [_][]const u8{ "ran-1", "ran-2" }) |*text, ran| {
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .step_cache = true,
            .test_ran_marker = ran,
            .gpa = std.testing.allocator,
        }, job, &log);
        text.* = w.written();
        errdefer std.debug.print("{s}\n", .{text.*});
        try std.testing.expect(std.mem.indexOf(u8, text.*, "Engine: native") != null);
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
    }
    // Fetched again by the second job, the same commit: the same key, so the base and the steps
    // above it are the first job's. Unkeyed, nothing above the fetch was ever replayed.
    errdefer std.debug.print("first:\n{s}\nsecond:\n{s}\n", .{ texts[0], texts[1] });
    try std.testing.expect(std.mem.indexOf(u8, texts[0], native_reused_note) == null);
    try std.testing.expect(std.mem.count(u8, texts[1], native_reused_note) >= 1);
    try std.testing.expect(std.mem.indexOf(u8, texts[1], "after the action") != null);
}

test "an action in a SHA-256 repository, at a tag and at its commit, is fetched and keyed as any other" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    const sha = try testRepoOf(arena, &tmp, "sha256", "comp", &.{.{
        "action.yml",
        "runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: echo composite step\n",
    }});
    try std.testing.expectEqual(@as(usize, 64), sha.len);
    const downloaded = try std.fmt.allocPrint(arena, "(SHA:{s})", .{sha});
    for ([_][]const u8{ "v1", sha }, 0..) |ref, i| {
        // The step after differs, so that the second ref's first job replays nothing of the first's.
        const after = testStep(try std.fmt.allocPrint(arena, "echo after-{d}", .{i}));
        var job = testJob(&.{ usesStep("comp", "o", "comp", ref, &.{}), after });
        job.github.server_url = "file:///srv/git";
        for (0..2) |run| {
            var w: std.Io.Writer.Allocating = .init(arena);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            const res = try job_steps.run(arena, std.testing.io, .{
                .native = cfg,
                .step_user = .root,
                .step_cache = true,
                .test_ran_marker = try std.fmt.allocPrint(arena, "ran-{d}-{d}", .{ i, run }),
                .gpa = std.testing.allocator,
            }, job, &log);
            const text = w.written();
            errdefer std.debug.print("{s}, run {d}:\n{s}\n", .{ ref, run, text });
            for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
            try std.testing.expect(std.mem.indexOf(u8, text, "composite step") != null);
            try std.testing.expect(std.mem.indexOf(u8, text, downloaded) != null);
            if (run == 1) try std.testing.expect(std.mem.indexOf(u8, text, native_reused_note) != null);
        }
    }
}

test "root runner: an action's files are the step user's, who may change them, and its tree is kept per user" {
    try Backend.requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try Backend.runnerRootfs(arena, try tmp.dir.realPathFileAlloc(io, ".", arena));
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/etc/os-release", .data = "ID=ubuntu\nVERSION_ID=\"24.04\"\n" });
    // As setup-dotnet's first version did: the action changes the mode of a script of its own.
    try testRepo(arena, &tmp, "comp", &.{
        .{
            "action.yml",
            \\runs:
            \\  using: composite
            \\  steps:
            \\    - shell: bash
            \\      run: |
            \\        cd "$GITHUB_ACTION_PATH"
            \\        echo "uid=$(id -u) not-mine=$(find . ! -user "$(id -u)" | wc -l) os=$ImageOS"
            \\        chmod 700 sub/install.sh && sub/install.sh && touch sub/new && git status --porcelain
            \\        mkdir ../beside ../../../_cache && echo made-beside
        },
        .{ "sub/install.sh", "#!/bin/sh\necho installed\n" },
    });
    var job = testJob(&.{ usesStep("comp", "o", "comp", "v1", &.{}), testStep("echo after=$ImageOS") });
    job.github.server_url = "file:///srv/git";
    // One store for all: the runner user's job must not be given the tree root's job kept.
    for ([_]config.StepUser{ .root, .runner, .root, .runner }, 0..) |user, i| {
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, io, .{
            .native = cfg,
            .step_user = user,
            .step_cache = true,
            .test_ran_marker = try std.fmt.allocPrint(arena, "ran-{d}", .{i}),
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{t}:\n{s}\n", .{ user, text });
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        try Backend.expectLines(text, &.{
            if (user == .root) "uid=0 not-mine=0 os=ubuntu24" else "uid=1001 not-mine=0 os=ubuntu24",
            "stdout] installed",
            "?? sub/new",
            "stdout] made-beside",
            "after=ubuntu24",
        });
        // The second job of each user has the first's tree, and so its steps.
        try std.testing.expectEqual(i >= 2, std.mem.indexOf(u8, text, native_reused_note) != null);
    }
    // The job's own `env:` wins.
    job.env = &.{.{ .name = "ImageOS", .value = .{ .lit = "mine" } }};
    const own = try Backend.runNativeJob(arena, cfg, job, .runner);
    try Backend.expectLines(own.text, &.{"after=mine"});
}

test "an action is fetched from the server its `uses` names: the default actions URL, self: or $/" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    const composite =
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: echo composite ran
    ;
    try testRepo(arena, &tmp, "comp", &.{ .{ "action.yml", composite }, .{ "sub/action.yml", composite } });
    var steps = [_]job_mod.Step{
        usesStep("dflt", "o", "comp", "v1", &.{}),
        usesStep("dflt_sub", "o", "comp", "v1", &.{}),
        usesStep("inst", "o", "comp", "v1", &.{}),
        usesStep("inst_sub", "o", "comp", "v1", &.{}),
        usesStep("self", "", "", "", &.{}),
    };
    // Two actions of one repository at one ref, one at its root and one in a directory, share the
    // tree: one fetch.
    steps[1].action.uses.path = "sub";
    steps[3].action.uses.path = "sub";
    steps[2].action.uses.source = .instance;
    steps[3].action.uses.source = .instance;
    steps[4].action.uses.source = .workflow_repo;
    // The job where the default actions URL has the repository and the instance has nothing runs
    // the first step; the one where it is the other way round runs the other two, `$/` being the
    // job's own repository (`o/comp`) at its commit (here the tag).
    for ([_]struct { run: []const job_mod.Step, server: []const u8, actions: []const u8 }{
        .{ .run = steps[0..2], .server = "file:///srv/nowhere", .actions = "file:///srv/git" },
        .{ .run = steps[2..5], .server = "file:///srv/git", .actions = "file:///srv/nowhere" },
    }) |c| {
        var job = testJob(c.run);
        job.github.repository = "o/comp";
        job.github.sha = "v1";
        job.github.server_url = c.server;
        job.github.actions_url = c.actions;
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expectEqual(c.run.len, res.steps.len);
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        try std.testing.expectEqual(c.run.len, std.mem.count(u8, text, "stdout] composite ran"));
    }
}

test "an action's failed fetch leaves nothing the next fetch of the same repository and ref trips on" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "comp", &.{.{
        "action.yml",
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: echo composite ran
    }});
    // The first names a server with nothing (its fetch dies after `git init` and `remote add`), the
    // second the same repository at the same ref on the server that has it.
    var steps = [_]job_mod.Step{
        usesStep("nowhere", "o", "comp", "v1", &.{}),
        usesStep("here", "o", "comp", "v1", &.{}),
    };
    steps[0].action.uses.source = .url;
    steps[0].action.uses.url = "file:///srv/nowhere";
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(std.mem.indexOf(u8, text, "remote origin already exists") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Unable to resolve action `o/comp@v1`") != null);
    try std.testing.expect(res.steps.len >= 1);
}

test "a ref with a slash and the ref that is its prefix are two trees, in either order" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // The tag `v1` and the branch `v1/b`: on the job's default server `/github/_actions/o/comp/v1/b`
    // is inside `.../v1`, as on GitHub. Each tree has a file the other has not, and the action says
    // which files its directory holds when it runs.
    const action_yml = "runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: |\n        echo \"tree[${{ github.action_path }}]: $(ls ${{ github.action_path }} | tr '\\n' ' ')\"\n";
    try testRepo(arena, &tmp, "comp", &.{ .{ "action.yml", action_yml }, .{ "only-v1.txt", "v1\n" } });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const branch = try std.process.run(arena, std.testing.io, .{ .argv = &.{
        "sh", "-c",
        try std.fmt.allocPrint(arena,
            \\set -e
            \\git clone -q '{s}/git/o/comp.git' '{s}/branch-work'
            \\cd '{s}/branch-work'
            \\git checkout -q v1/b && git rm -q only-v1.txt && echo b > only-b.txt && git add only-b.txt
            \\git -c user.name=t -c user.email=t@t commit -q -m branch && git push -q origin v1/b
        , .{ root, root, root }),
    } });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, branch.term);
    for ([_][2][]const u8{ .{ "v1/b", "v1" }, .{ "v1", "v1/b" } }) |order| {
        var steps = [_]job_mod.Step{
            usesStep("first", "o", "comp", order[0], &.{}),
            usesStep("second", "o", "comp", order[1], &.{}),
        };
        var job = testJob(&steps);
        job.github.server_url = "file:///srv/git";
        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, std.testing.io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
        // Each step ran from its own tree, both after both fetches (not only its action.yml).
        const tag = lineWith(text, "tree[/github/_actions/o/comp/v1]: action.yml") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, tag, "only-v1.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, tag, "only-b.txt") == null);
        const br = lineWith(text, "tree[/github/_actions/o/comp/v1/b]: action.yml") orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, br, "only-b.txt") != null);
        try std.testing.expect(std.mem.indexOf(u8, br, "only-v1.txt") == null);
    }
}

/// The line of `text` that holds `needle`, or null.
fn lineWith(text: []const u8, needle: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, needle) orelse return null;
    const start = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |i| i + 1 else 0;
    return text[start .. std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len];
}

test "an action's name or ref that moves a path or starts an option is not fetched, and two servers' o/comp@v1 are two trees" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    const first = "runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: echo from-first-server\n";
    const second = "runs:\n  using: composite\n  steps:\n    - shell: bash\n      run: echo from-second-server\n";
    try testRepo(arena, &tmp, "comp", &.{.{ "action.yml", first }});
    try testRepoAt(arena, &tmp, "x", "comp", &.{.{ "action.yml", second }});
    // None of these reaches git: each is refused with its reason, before a directory is made or a
    // command run (the third would run `touch` as git's upload-pack, were it passed on).
    var bad = [_]job_mod.Step{
        usesStep("dots", "o", "comp", "../../..", &.{}),
        usesStep("owner", "..", "comp", "v1", &.{}),
        usesStep("option", "o", "comp", "--upload-pack=touch /tmp/pwned", &.{}),
        usesStep("odd", "o", "comp", "a b", &.{}),
    };
    var job = testJob(&bad);
    job.github.server_url = "file:///srv/git";
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    _ = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, text, "Unable to resolve action `"));
    try std.testing.expect(std.mem.indexOf(u8, text, "path segment") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "starts with `-`") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "Download action repository") == null);

    // The same repository and ref on two servers: each is its own tree, each runs its own action.
    var two = [_]job_mod.Step{
        usesStep("one", "o", "comp", "v1", &.{}),
        usesStep("two", "o", "comp", "v1", &.{}),
    };
    two[1].action.uses.source = .url;
    two[1].action.uses.url = "file:///srv/git/x";
    job = testJob(&two);
    job.github.server_url = "file:///srv/git";
    w.clearRetainingCapacity();
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text2 = w.written();
    errdefer std.debug.print("{s}\n", .{text2});
    for (res.steps) |st| try std.testing.expectEqual(job_steps.Outcome.success, st.outcome);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text2, "stdout] from-first-server"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text2, "stdout] from-second-server"));
}

test "a Dockerfile action whose base image changed under its tag is built again, not replayed" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "dock", &.{
        .{ "action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{
            "Dockerfile",
            \\FROM zr-test/base:1
            \\RUN cp /image-marker /built
            \\ENTRYPOINT ["/bin/cat", "/built"]
        },
    });
    var job = testJob(&.{usesStep("dock", "o", "dock", "v1", &.{})});
    job.github.server_url = "file:///srv/git";
    const Run = struct {
        fn go(ar: Allocator, c: Backend.Config, j: job_mod.Job) ![]const u8 {
            var w: std.Io.Writer.Allocating = .init(ar);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            const res = try job_steps.run(ar, std.testing.io, .{
                .native = c,
                .step_user = .root,
                .gpa = std.testing.allocator,
            }, j, &log);
            errdefer std.debug.print("{s}\n", .{w.written()});
            try std.testing.expect(res.succeeded);
            return w.written();
        }
    };
    try std.testing.expect(std.mem.indexOf(u8, try Run.go(arena, cfg, job), "in the image") != null);
    // Replaced, as a pull of the moved tag gives a new tree (`docker_action.baseId`).
    const marker = try std.fmt.allocPrint(arena, "images/{s}/rootfs/image-marker", .{try images.key(arena, "zr-test/base:1")});
    try tmp.dir.deleteFile(std.testing.io, marker);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = marker, .data = "moved under its tag\n" });
    const again = try Run.go(arena, cfg, job);
    errdefer std.debug.print("{s}\n", .{again});
    try std.testing.expect(std.mem.indexOf(u8, again, "moved under its tag") != null);
}

test "a Dockerfile's RUN stopped by a native cancel stores no layer, though its script exits 0" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // A script that ends 0 during the stop, with its work half done.
    try testRepo(arena, &tmp, "half", &.{
        .{ "action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{ "Dockerfile", Backend.ownSleeps(arena, "FROM zr-test/base:1\nRUN trap 'echo half-done > /half-done; exit 0' INT; " ++
            "sleep 613.78 & wait\n") },
    });
    var job = testJob(&.{usesStep("half", "o", "half", "v1", &.{})});
    job.github.server_url = "file:///srv/git";
    const r = try Backend.runCancelled(arena, cfg, job, .{
        .when = "613.78",
        .step_cache = true,
    });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try std.testing.expectEqual(job_steps.Outcome.cancelled, r.res.steps[0].outcome);
    const layers_path = try std.fmt.allocPrint(arena, "{s}/layers", .{cfg.store});
    var stored = try std.Io.Dir.cwd().openDir(io, layers_path, .{ .iterate = true });
    defer stored.close(io);
    var it = stored.iterate();
    while (try it.next(io)) |e| {
        const built = try std.fmt.allocPrint(arena, "{s}/fs/half-done", .{e.name});
        try std.testing.expectError(error.FileNotFound, stored.access(io, built, .{}));
    }
}

test "each post script of a native job hears its own SIGINT at the job's limit" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // Each action's main run leaves a file; its post script finds it, and waits to be told.
    for ([_][]const u8{ "1", "2" }) |n| try testRepo(arena, &tmp, try std.fmt.allocPrint(
        arena,
        "post{s}",
        .{n},
    ), &.{.{
        "action.yml",
        try std.fmt.allocPrint(arena,
            \\runs:
            \\  using: docker
            \\  image: docker://zr-test/base:1
            \\  entrypoint: sh
            \\  post-entrypoint: sh
            \\  args:
            \\    - -c
            \\    - if [ -e seen{0s} ]; then echo started-{0s}; trap 'echo heard-int-{0s}; exit 0' INT; sleep 613.8{0s} & wait; else touch seen{0s}; fi
        , .{n}),
    }});
    var job = testJob(&.{
        usesStep("post1", "o", "post1", "v1", &.{}),
        usesStep("post2", "o", "post2", "v1", &.{}),
        testStep(Backend.ownSleeps(arena, "sleep 613.79")),
    });
    job.github.server_url = "file:///srv/git";
    // The ladder's window opens 3 s in: the first post script hears SIGINT then, and the second
    // must hear one of its own, not the rest of the first's ladder.
    const r = try Backend.runCancelled(arena, cfg, job, .{ .when = "613.79", .grace_ms = 13_000 });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try Backend.expectLines(r.text, &.{
        "heard-int-2",
        "heard-int-1",
        "The job's cancel limit is near",
    });
}

test "root runner: a post step that runs as a non-root user, signalled at its start, hears its SIGINT" {
    // A rootless runner runs a Docker action as root only, and refuses this one.
    try Backend.requireRoot();
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // Its PID 1 changed to a uid that is not the helper's, so it is not dumpable: its executable's
    // link may be unreadable to the helper, and the hold must still tell its exec (`Warning.execed`).
    const user_images = try docker_action.testImage(arena, &tmp, "zr-test/user:1",
        \\{"config":{"User":"1000","Env":["PATH=/usr/bin:/bin"]}}
    );
    try std.testing.expectEqualStrings(cfg.images, user_images);
    // The main run is `true`; the post script traps at once and waits to be told. The limit is
    // already near when it starts, so its SIGINT comes within a tick.
    try testRepo(arena, &tmp, "user", &.{.{
        "action.yml",
        \\runs:
        \\  using: docker
        \\  image: docker://zr-test/user:1
        \\  entrypoint: "true"
        \\  post-entrypoint: sh
        \\  args:
        \\    - -c
        \\    - trap 'echo heard-int-user; exit 0' INT; echo started-user; sleep 613.85 & wait
        ,
    }});
    var job = testJob(&.{
        usesStep("user", "o", "user", "v1", &.{}),
        testStep(Backend.ownSleeps(arena, "sleep 613.86")),
    });
    job.github.server_url = "file:///srv/git";
    const r = try Backend.runCancelled(arena, cfg, job, .{ .when = "613.86", .grace_ms = 10_000 });
    errdefer std.debug.print("took {d} ms:\n{s}\n", .{ r.took_ms, r.text });
    try Backend.expectLines(r.text, &.{"heard-int-user"});
}

test "preload: a JavaScript action or an image not in the store is a reason the job cannot run natively; a local one is read later" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try testRepo(arena, &tmp, "js", &.{.{ "action.yml", "runs:\n  using: node20\n  main: index.js\n" }});
    try testRepo(arena, &tmp, "far", &.{.{ "action.yml", "runs:\n  using: docker\n  image: docker://zr-test/other:1\n" }});
    try testRepo(arena, &tmp, "jspre", &.{.{ "action.yml", "runs:\n  using: node24\n  pre: pre.js\n  main: main.js\n" }});
    // Multi-stage builds and `ADD` of an archive are native now; `RUN --network` is still not.
    try testRepo(arena, &tmp, "multi", &.{
        .{ "action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{ "Dockerfile", "FROM scratch\nRUN --network=none true\n" },
    });
    const Case = struct { step: job_mod.Step, why: ?[]const u8 };
    var local = testStep("");
    local.action = .{ .uses = .{ .owner = "", .name = "", .path = "act", .ref = "", .local = true } };
    // The same action in a step that never runs is not looked at (#351).
    var never = usesStep("f", "o", "far", "v1", &.{});
    never.condition = "false";
    // But one with a pre is: its pre runs whatever the step's `if:`.
    var never_pre = usesStep("p", "o", "jspre", "v1", &.{});
    never_pre.condition = "false";
    for ([_]Case{
        .{ .step = never, .why = null },
        .{ .step = never_pre, .why = "o/jspre@v1 is a JavaScript action" },
        .{ .step = usesStep("j", "o", "js", "v1", &.{}), .why = "o/js@v1 is a JavaScript action" },
        // Read when its step runs (`loadLocal`), from the workspace the steps before it left.
        .{ .step = local, .why = null },
        .{ .step = usesStep("f", "o", "far", "v1", &.{}), .why = "zr-test/other:1 is not in the tests' images directory" },
        .{ .step = usesStep("m", "o", "multi", "v1", &.{}), .why = "line 2: `RUN --network` is not native yet" },
        // One that cannot be fetched is not a reason: native "Set up job" fails with it.
        .{ .step = usesStep("n", "o", "nope", "v1", &.{}), .why = null },
    }) |c| {
        var job = testJob(&.{c.step});
        job.github.server_url = "file:///srv/git";
        var b = try Backend.init(arena, std.testing.io, std.testing.allocator, cfg);
        defer b.deinit();
        const why = try preload(&b, job, .bun);
        if (c.why) |want| {
            errdefer std.debug.print("got: {?s}\n", .{why});
            try std.testing.expect(std.mem.indexOf(u8, why orelse "", want) != null);
        } else try std.testing.expect(why == null);
    }
}

test "JavaScript actions natively: pre, main and post with their inputs, state, outputs and post-if" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    // The runtime's image, as `js.runtimes` names it, with a stand-in for Bun that runs the
    // "JavaScript" as a shell script: what is tested is everything around the runtime.
    const rt = js.runtimes.get(.bun);
    cfg.images = try docker_action.testImage(arena, &tmp, rt.image, "{}");
    const bin = try std.fmt.allocPrint(arena, "images/{s}/rootfs{s}", .{ try images.key(arena, rt.image), rt.binary });
    try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix(bin).?);
    try tmp.dir.writeFile(io, .{
        .sub_path = bin,
        .data = "#!/bin/sh\nexec /bin/sh \"$@\"\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    try testRepo(arena, &tmp, "js", &.{
        .{
            "action.yml",
            \\inputs:
            \\  who:
            \\    default: nobody
            \\runs:
            \\  using: node24
            \\  pre: pre.js
            \\  main: main.js
            \\  post: post.js
            \\  post-if: success()
        },
        .{ "pre.js", "echo \"pre $INPUT_WHO\"; echo phase=pre >> \"$GITHUB_STATE\"\n" },
        .{ "main.js", "echo \"main $INPUT_WHO state=$STATE_phase repo=$GITHUB_ACTION_REPOSITORY " ++
            "node=$(command -v node) npx=$(command -v npx)\"\n" ++
            "echo out=42 >> \"$GITHUB_OUTPUT\"; echo phase=main >> \"$GITHUB_STATE\"\n" },
        .{ "post.js", "echo \"post state=$STATE_phase\"\n" },
    });
    try testRepo(arena, &tmp, "jsno", &.{
        .{ "action.yml", "runs:\n  using: node20\n  main: main.js\n  post: post.js\n  post-if: failure()\n" },
        .{ "main.js", "echo second main\n" },
        .{ "post.js", "echo never\n" },
    });
    const who = [_]job_mod.Input{.{ .name = "who", .value = .{ .lit = "world" } }};
    var s2 = testStep("echo OUT=$OUT");
    s2.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.js.outputs.out" } }};
    // Then with a process an earlier step left running, whose sandbox the actions share
    // (`Backend.KeptSandbox`): the runtime is bound in it only once the first action needs it.
    for ([_][]const u8{ "true", Backend.leaves }) |before| {
        var job = testJob(&.{ testStep(before), usesStep("js", "o", "js", "v1", &who), s2, usesStep("no", "o", "jsno", "v1", &.{}), testStep(Backend.left_runs) });
        job.github.server_url = "file:///srv/git";

        var w: std.Io.Writer.Allocating = .init(arena);
        var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
        const res = try job_steps.run(arena, io, .{
            .native = cfg,
            .step_user = .root,
            .gpa = std.testing.allocator,
        }, job, &log);
        const text = w.written();
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(res.succeeded);
        const expect = [_][]const u8{
            "Engine: native",
            "pre world",
            "main world state=pre repo=o/js node=/github/_runtime/bin/node npx=/github/_runtime/bin/npx",
            "OUT=42",
            "second main",
            "post state=main",
        };
        for (expect) |e| if (std.mem.indexOf(u8, text, e) == null) {
            std.debug.print("missing {s}\n", .{e});
            return error.TestUnexpectedResult;
        };
        try std.testing.expect(std.mem.indexOf(u8, text, "never") == null);
        if (before.len > "true".len) try Backend.expectLeft(cfg, text);
    }
}

test "native step cache: a step after a JavaScript action replays only when the action left the same and could change nothing else" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    const shared = try Backend.testShare(arena, &tmp, &cfg);
    const rt = js.runtimes.get(.bun);
    cfg.images = try docker_action.testImage(arena, &tmp, rt.image, "{}");
    const bin = try std.fmt.allocPrint(arena, "images/{s}/rootfs{s}", .{ try images.key(arena, rt.image), rt.binary });
    try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix(bin).?);
    try tmp.dir.writeFile(io, .{
        .sub_path = bin,
        .data = "#!/bin/sh\nexec /bin/sh \"$@\"\n",
        .flags = .{ .permissions = .fromMode(0o755) },
    });
    const reads = "{\"Contents\":\"read\",\"Packages\":\"none\"}";
    const user_secret = [_]job_mod.Input{.{ .name = "key", .value = .{ .lit = "s3cr3t-of-user" } }};
    const own_token = [_]job_mod.Input{.{ .name = "token", .value = .{ .lit = "tok-of-job" } }};
    const Case = struct {
        name: []const u8,
        main: []const u8 = "echo x >> /shared/actions; echo same > /left; m=$(cat /proc/sys/kernel/random/uuid); " ++
            "printf 'FROM<<%s\\naction\\n%s\\n' \"$m\" \"$m\" >> \"$GITHUB_ENV\"\n",
        with: []const job_mod.Input = &own_token,
        permissions: []const u8 = reads,
        secrets: []const []const u8 = &.{ "tok-of-job", "s3cr3t-of-user" },
        /// How often the step after the action runs in two jobs.
        runs: usize = 2,
    };
    for ([_]Case{
        .{ .name = "same", .runs = 1 },
        .{ .name = "bare", .with = &.{}, .secrets = &.{}, .runs = 1 },
        .{ .name = "differs", .main = "echo x >> /shared/n; wc -l < /shared/n > /left\n" },
        .{ .name = "env", .main = "echo x >> /shared/e; echo \"FROM=$(wc -l < /shared/e)\" >> \"$GITHUB_ENV\"\n" },
        .{ .name = "writes", .permissions = "{\"Contents\":\"read\",\"Packages\":\"write\"}" },
        .{ .name = "untold", .permissions = "" },
        .{ .name = "secret", .with = &user_secret },
        .{ .name = "token", .main = "echo \"$INPUT_TOKEN\" > /left\n" },
        .{ .name = "base64", .main = "printf 'x:%s' \"$INPUT_TOKEN\" | base64 > /left\n" },
        // Only a root runner keeps the process: rootless, it ended with its step.
        .{ .name = "process", .main = Backend.leaves, .runs = if (std.os.linux.geteuid() == 0) 2 else 1 },
        .{ .name = "tool", .main = "mkdir -p \"$RUNNER_TOOL_CACHE/made-$$-$(date +%N)\"\n" },
    }) |c| {
        try testRepo(arena, &tmp, c.name, &.{
            .{ "action.yml", "inputs:\n  token: {}\n  key: {}\nruns:\n  using: node24\n  main: main.js\n" },
            .{ "main.js", c.main },
        });
        const after = try std.fmt.allocPrint(arena, "echo x >> /shared/{s}; echo \"after FROM=$FROM\"", .{c.name});
        var job = testJob(&.{ usesStep("js", "o", c.name, "v1", c.with), usesStep("again", "o", c.name, "v1", c.with), testStep(after) });
        job.github.server_url = "file:///srv/git";
        job.job_token = "tok-of-job";
        job.secrets = c.secrets;
        job.token_permissions = c.permissions;
        for ([_][]const u8{ "1", "2" }) |n| {
            var w: std.Io.Writer.Allocating = .init(arena);
            var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
            log.setSecrets(try @import("../redact.zig").expand(arena, job.secrets));
            const res = try job_steps.run(arena, io, .{
                .native = cfg,
                .step_user = .root,
                .step_cache = true,
                .test_ran_marker = try std.mem.concat(arena, u8, &.{ c.name, n }),
                .gpa = std.testing.allocator,
                .package_caches = true,
                .trusted = true,
                .tool_trees = true,
            }, job, &log);
            errdefer std.debug.print("{s}, job {s}:\n{s}\n", .{ c.name, n, w.written() });
            try std.testing.expect(res.succeeded);
            if (std.mem.eql(u8, c.name, "same")) try Backend.expectLines(w.written(), &.{"after FROM=action"});
        }
        errdefer std.debug.print("case {s}\n", .{c.name});
        try std.testing.expectEqual(c.runs, Backend.runs(arena, shared, c.name));
        // The action itself runs each time: two uses in two jobs, of the two cases so far.
        if (std.mem.eql(u8, c.name, "bare")) try std.testing.expectEqual(8, Backend.runs(arena, shared, "actions"));
    }
}

test "a JavaScript action Bun refuses runs again with Node natively, and the steps after it run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    // Both runtimes' images, as `js.runtimes` names them: a stand-in for Bun that refuses the
    // action's code as Bun does an ESM and CommonJS mix, and one for Node that runs it as a shell
    // script.
    const bun = js.runtimes.get(.bun);
    const node = js.runtimes.get(.node);
    for ([_][3][]const u8{
        .{ bun.image, bun.binary, "#!/bin/sh\n" ++
            "echo 'error: Cannot use import statement with CommonJS-only features'\nexit 1\n" },
        .{ node.image, node.binary, "#!/bin/sh\nRAN_BY=node exec /bin/sh \"$@\"\n" },
    }) |r| {
        cfg.images = try docker_action.testImage(arena, &tmp, r[0], "{}");
        const bin = try std.fmt.allocPrint(arena, "images/{s}/rootfs{s}", .{ try images.key(arena, r[0]), r[1] });
        try tmp.dir.createDirPath(io, std.fs.path.dirnamePosix(bin).?);
        try tmp.dir.writeFile(io, .{
            .sub_path = bin,
            .data = r[2],
            .flags = .{ .permissions = .fromMode(0o755) },
        });
    }
    try testRepo(arena, &tmp, "esm", &.{
        .{ "action.yml", "runs:\n  using: node24\n  main: main.js\n" },
        .{ "main.js", "echo \"ran by $RAN_BY\"; echo out=from-node >> \"$GITHUB_OUTPUT\"\n" },
    });
    var after = testStep("echo after OUT=$OUT");
    after.env = &.{.{ .name = "OUT", .value = .{ .expr = "steps.esm.outputs.out" } }};
    // A second action Bun refuses: the runtimes are bound already, and Node's mount point made.
    var job = testJob(&.{ usesStep("esm", "o", "esm", "v1", &.{}), after, usesStep("again", "o", "esm", "v1", &.{}) });
    job.github.server_url = "file:///srv/git";

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    try Backend.expectLines(text, &.{
        "Bun could not load this action's code; running it with Node instead.",
        "ran by node",
        "after OUT=from-node",
    });
    // Both actions ran with Node, each after Bun refused it.
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "ran by node"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, text, "running it with Node instead"));
}

/// The job's own repository `o/r` with `files`, served so a job can fetch its commit by sha with
/// no blobs (a checkout, `readOwn`); its commit.
fn ownRepo(arena: Allocator, tmp: *std.testing.TmpDir, files: []const [2][]const u8) ![]const u8 {
    try testRepo(arena, tmp, "r", files);
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const script = try std.fmt.allocPrint(arena,
        \\set -e
        \\cd '{s}/git/o/r.git'
        \\git config uploadpack.allowFilter true
        \\git config uploadpack.allowAnySHA1InWant true
        \\git rev-parse v1
    , .{root});
    const res = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", script } });
    if (res.term != .exited or res.term.exited != 0) return error.GitFailed;
    return std.mem.trim(u8, res.stdout, "\n");
}

test "local actions natively: judged from the job's commit before the job, read from the workspace in it" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try tmp.dir.createDirPath(std.testing.io, "work/r/.github/actions/hello");
    try tmp.dir.createDirPath(std.testing.io, "work/r/.github/actions/img");
    try tmp.dir.createDirPath(std.testing.io, "work/r/.github/actions/built");
    try tmp.dir.createDirPath(std.testing.io, "work/r/.github/actions/onbuild");
    try tmp.dir.createDirPath(std.testing.io, "work/r/.github/actions/built/data");
    const sha = try ownRepo(arena, &tmp, &.{
        .{
            ".github/actions/hello/action.yml",
            \\inputs:
            \\  x: {}
            \\runs:
            \\  using: composite
            \\  steps:
            \\    - shell: bash
            \\      run: echo local composite ${{ inputs.x }}
            \\    - uses: ./.github/actions/img
        },
        .{
            ".github/actions/img/action.yml",
            \\runs:
            \\  using: docker
            \\  image: docker://zr-test/base:1
            \\  entrypoint: sh
            \\  args: ["-c", "echo local image action in $PWD"]
        },
        .{ ".github/actions/built/action.yml", "runs:\n  using: docker\n  image: Dockerfile\n  args: [\"local\"]\n" },
        // A Dockerfile action of the repository itself, built from the workspace's files (the
        // context is the Dockerfile's directory): a COPY from it, a RUN, a stage's COPY --from.
        .{
            ".github/actions/built/Dockerfile",
            \\FROM zr-test/base:1 AS build
            \\COPY entrypoint.sh /out/entrypoint.sh
            \\RUN chmod 755 /out/entrypoint.sh && echo built-by-run > /out/built
            \\FROM zr-test/base:1
            \\COPY --from=build /out /
            \\COPY data /data
            \\ENTRYPOINT ["/entrypoint.sh"]
        },
        .{ ".github/actions/built/entrypoint.sh", "#!/bin/sh\necho \"built $1: $(cat /built) $(cat /data/a) in $PWD\"\n" },
        .{ ".github/actions/built/data/a", "data-a" },
        .{ ".github/actions/onbuild/action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{ ".github/actions/onbuild/Dockerfile", "FROM zr-test/base:1\nONBUILD RUN true\n" },
    });
    const x = [_]job_mod.Input{.{ .name = "x", .value = .{ .lit = "yes" } }};
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    var hello = testStep("");
    hello.action = .{ .uses = .{ .owner = "", .name = "", .path = ".github/actions/hello", .ref = "", .inputs = &x, .local = true } };
    var built = testStep("");
    built.action = .{ .uses = .{ .owner = "", .name = "", .path = ".github/actions/built", .ref = "", .local = true } };
    var job = testJob(&.{ co, hello, built });
    job.github.server_url = "file:///srv/git";
    job.github.sha = sha;

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    const text = w.written();
    errdefer std.debug.print("{s}\n", .{text});
    try std.testing.expect(res.succeeded);
    for ([_][]const u8{
        "Engine: native",
        "local composite yes",
        "local image action in /github/workspace",
        "built local: built-by-run data-a in /github/workspace",
    }) |e|
        if (std.mem.indexOf(u8, text, e) == null) {
            std.debug.print("missing {s}\n", .{e});
            return error.TestUnexpectedResult;
        };
}

test "a local action no commit holds is read from the workspace when its step runs, not refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // An earlier step makes the action, as a checkout of another repository would.
    var make = testStep("mkdir -p \"$GITHUB_WORKSPACE/made\" && printf 'runs:\\n  using: composite\\n  steps:\\n" ++
        "    - shell: bash\\n      run: echo made-by-an-earlier-step\\n' > \"$GITHUB_WORKSPACE/made/action.yml\"");
    make.name = "make";
    var use = testStep("");
    use.action = .{ .uses = .{ .owner = "", .name = "", .path = "made", .ref = "", .local = true } };
    var job = testJob(&.{ make, use });
    job.github.server_url = "file:///srv/git";

    // `preload` does not judge it: the step reads it from the workspace, where the step before
    // made it.
    var b = try Backend.init(arena, std.testing.io, std.testing.allocator, cfg);
    defer b.deinit();
    try std.testing.expect((try preload(&b, job, .bun)) == null);

    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    errdefer std.debug.print("{s}\n", .{w.written()});
    try std.testing.expect(res.succeeded);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "made-by-an-earlier-step") != null);
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "cannot run natively") == null);
}

/// Runs `steps` natively, in a job at `sha` of `o/r`: what its log says, and whether it succeeded.
fn runNatively(arena: Allocator, cfg: Backend.Config, steps: []const job_mod.Step, sha: []const u8) !struct {
    succeeded: bool,
    log: []const u8,
} {
    var job = testJob(steps);
    job.github.server_url = "file:///srv/git";
    job.github.sha = sha;
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
    }, job, &log);
    return .{ .succeeded = res.succeeded, .log = w.written() };
}

fn expectLog(log: []const u8, wanted: []const []const u8) !void {
    for (wanted) |e| if (std.mem.indexOf(u8, log, e) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ e, log });
        return error.TestUnexpectedResult;
    };
}

fn localUses(path: []const u8) job_mod.Step {
    var st = testStep("");
    st.action = .{ .uses = .{ .owner = "", .name = "", .path = path, .ref = "", .local = true } };
    return st;
}

test "no engine: a Dockerfile local action an earlier step wrote, action.yml and Dockerfile both, is built and run" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    const sha = try ownRepo(arena, &tmp, &.{.{ "README", "x\n" }});
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    const make = testStep(
        \\d="$GITHUB_WORKSPACE/made"; mkdir -p "$d"
        \\printf 'runs:\n  using: docker\n  image: Dockerfile\n' > "$d/action.yml"
        \\printf 'FROM zr-test/base:1\nRUN echo ws-built > /marker\nENTRYPOINT ["sh","-c","echo ran $(cat /marker)"]\n' > "$d/Dockerfile"
    );
    const res = try runNatively(arena, cfg, &.{ co, make, localUses("made") }, sha);
    errdefer std.debug.print("{s}\n", .{res.log});
    try std.testing.expect(res.succeeded);
    try expectLog(res.log, &.{ "Engine: native", "ran ws-built" });
}

test "no engine: a local action whose action.yml is in the commit and whose Dockerfile an earlier step wrote is built, not refused" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    try tmp.dir.createDirPath(std.testing.io, "work/r/act");
    const sha = try ownRepo(arena, &tmp, &.{.{ "act/action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" }});
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    const make = testStep(
        \\printf 'FROM zr-test/base:1\nENTRYPOINT ["sh","-c","echo late-dockerfile"]\n' > "$GITHUB_WORKSPACE/act/Dockerfile"
    );
    const res = try runNatively(arena, cfg, &.{ co, make, localUses("act") }, sha);
    errdefer std.debug.print("{s}\n", .{res.log});
    try std.testing.expect(res.succeeded);
    try expectLog(res.log, &.{"late-dockerfile"});
    try std.testing.expect(std.mem.indexOf(u8, res.log, "is not in o/r") == null);
}

test "no engine: a local action is judged from the Dockerfile an earlier step changed, not the commit's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    // The commit's Dockerfile has an ONBUILD, which the builder refuses; the step replaces it.
    try tmp.dir.createDirPath(std.testing.io, "work/r/act");
    const sha = try ownRepo(arena, &tmp, &.{
        .{ "act/action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{ "act/Dockerfile", "FROM zr-test/base:1\nONBUILD RUN true\n" },
    });
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    const change = testStep(
        \\printf 'FROM zr-test/base:1\nENTRYPOINT ["sh","-c","echo changed-dockerfile"]\n' > "$GITHUB_WORKSPACE/act/Dockerfile"
    );
    const res = try runNatively(arena, cfg, &.{ co, change, localUses("act") }, sha);
    errdefer std.debug.print("{s}\n", .{res.log});
    try std.testing.expect(res.succeeded);
    try expectLog(res.log, &.{"changed-dockerfile"});
}

test "no engine: a local action whose Dockerfile an earlier step spoiled fails its step, though the commit's is fine" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    try tmp.dir.createDirPath(std.testing.io, "work/r/act");
    const bad = try ownRepo(arena, &tmp, &.{
        .{ "act/action.yml", "runs:\n  using: docker\n  image: Dockerfile\n" },
        .{ "act/Dockerfile", "FROM zr-test/base:1\nENTRYPOINT [\"sh\",\"-c\",\"echo commit-dockerfile\"]\n" },
    });
    const spoil = testStep(
        \\printf 'FROM zr-test/base:1\nONBUILD RUN true\n' > "$GITHUB_WORKSPACE/act/Dockerfile"
    );
    const failed = try runNatively(arena, cfg, &.{ co, spoil, localUses("act") }, bad);
    try std.testing.expect(!failed.succeeded);
    try expectLog(failed.log, &.{"ONBUILD"});
    try std.testing.expect(std.mem.indexOf(u8, failed.log, "commit-dockerfile") == null);
}

test "no engine: a node local action in an image with no JavaScript runtime fails its step, saying why" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const cfg = try testActions(arena, &tmp);
    const sha = try ownRepo(arena, &tmp, &.{.{ "README", "x\n" }});
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    const make = testStep(
        \\d="$GITHUB_WORKSPACE/js"; mkdir -p "$d"
        \\printf 'runs:\n  using: node20\n  main: index.js\n' > "$d/action.yml"
        \\echo 'console.log("ne" + "ver")' > "$d/index.js"
    );
    const res = try runNatively(arena, cfg, &.{ co, make, localUses("js") }, sha);
    errdefer std.debug.print("{s}\n", .{res.log});
    try std.testing.expect(!res.succeeded);
    try expectLog(res.log, &.{ "JavaScript", "runtime" });
    try std.testing.expect(std.mem.indexOf(u8, res.log, "never") == null);
}

/// A `git` for the job's image that says `fail_text` (and exits 128) at its `fetch`, the first
/// `fails` times it is asked (counted in `/srv/ctr/n`, which outlives the layers), and is the
/// host's git after. Bound over `/usr/bin/git`, with the real one at `/srv/bin/realgit`. Null
/// when this machine has no git to put under it.
fn testFlakyGit(arena: Allocator, tmp: *std.testing.TmpDir, cfg: *Backend.Config, fails: u32, fail_text: []const u8) !void {
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "rootfs/srv/bin");
    // Where the count is kept: writable by whoever the job's root is, and outliving the layers a
    // failed attempt's tree is dropped with.
    try tmp.dir.createDirPath(io, "rootfs/srv/ctr");
    try tmp.dir.createDirPath(io, "ctr");
    const ctr = try std.fmt.allocPrint(arena, "{s}/ctr", .{root});
    const made = try std.process.run(arena, io, .{ .argv = &.{ "chmod", "777", ctr } });
    if (made.term != .exited or made.term.exited != 0) return error.SkipZigTest;
    try tmp.dir.writeFile(io, .{ .sub_path = "rootfs/srv/bin/realgit", .data = "" });
    // What the fetch does while it fails: say `fail_text`, (`hang`) never answer and print
    // nothing, or (`talk_then_quiet`) print a progress line, say nothing for 3 s, then fetch.
    const body: []const u8 = if (std.mem.eql(u8, fail_text, hang))
        "      exec sleep 3600"
    else if (std.mem.eql(u8, fail_text, talk_then_quiet))
        "      echo 'remote: Enumerating objects: 3, done.' >&2; sleep 3; exec /srv/bin/realgit \"$@\""
    else
        try std.fmt.allocPrint(arena, "      cat >&2 <<'MSG'\n{s}\nMSG", .{fail_text});
    try tmp.dir.writeFile(io, .{ .sub_path = "flaky-git.sh", .flags = .{ .permissions = .fromMode(0o755) }, .data = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\for a in "$@"; do
        \\  if [ "$a" = fetch ]; then
        \\    n=$(cat /srv/ctr/n 2>/dev/null || echo 0); n=$((n + 1)); echo $n > /srv/ctr/n
        \\    if [ $n -le {d} ]; then
        \\{s}
        \\      exit 128; fi
        \\  fi
        \\done
        \\exec /srv/bin/realgit "$@"
        \\
    , .{ fails, body }) });
    cfg.binds = try std.mem.concat(arena, sandbox.Spec.Bind, &.{ cfg.binds, &.{
        .{ .host = try std.fmt.allocPrint(arena, "{s}/flaky-git.sh", .{root}), .at = "/usr/bin/git" },
        .{ .host = "/usr/bin/git", .at = "/srv/bin/realgit" },
        .{ .host = ctr, .at = "/srv/ctr", .read_only = false },
    } });
}

/// `testFlakyGit`'s `fail_text` for a fetch that never answers.
const hang = "HANG";
/// `testFlakyGit`'s `fail_text` for a fetch that is connected (it printed) and then quiet for 3 s
/// before it fetches: not a failure, it is the real git after.
const talk_then_quiet = "TALK";

const dns_failure = "fatal: unable to access 'https://github.com/o/comp.git/': Could not resolve host: github.com";

fn flakyJob(arena: Allocator, tmp: *std.testing.TmpDir, cfg: Backend.Config, cancel: ?*job_steps.Cancel) !struct { res: job_steps.Result, text: []const u8, fetches: u32 } {
    try testRepo(arena, tmp, "comp", &.{.{
        "action.yml",
        \\runs:
        \\  using: composite
        \\  steps:
        \\    - shell: bash
        \\      run: echo composite step ran
    }});
    const steps = [_]job_mod.Step{usesStep("comp", "o", "comp", "v1", &.{})};
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";
    job.secret_vars = &.{.{ .name = "GITHUB_TOKEN", .value = "tok-123" }};
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    log.setSecrets(try @import("../redact.zig").expand(arena, &.{"tok-123"}));
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
        .cancel = cancel,
    }, job, &log);
    const n = tmp.dir.readFileAlloc(std.testing.io, "ctr/n", arena, .limited(16)) catch "0";
    return .{ .res = res, .text = w.written(), .fetches = std.fmt.parseInt(u32, std.mem.trim(u8, n, "\n"), 10) catch 0 };
}

test "fetch retry: a native action fetch that fails on DNS twice is tried again, each time from a clean layer, and the job runs" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    try testFlakyGit(arena, &tmp, &cfg, 2, dns_failure);
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[0].outcome);
    // The third fetch was the first that worked; the first two were said, with the git error.
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "##[warning]Failed to fetch action 'o/comp@v1' (attempt "));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "(attempt 1 of 5): fatal: unable to access 'https://github.com/o/comp.git/': Could not resolve host: github.com. Retrying in ") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "(attempt 2 of 5)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Download action repository 'o/comp@v1' (SHA:") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "composite step ran") != null);
}

test "fetch retry: a native action fetch that never gets through gives up after max_attempts and fails Set up job with the git error" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    try testFlakyGit(arena, &tmp, &cfg, 1000, dns_failure);
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(!r.res.succeeded and r.res.set_up_failed);
    try std.testing.expectEqual(fetch_retry.max_attempts, r.fetches);
    try std.testing.expectEqual(@as(usize, fetch_retry.max_attempts - 1), std.mem.count(u8, r.text, "##[warning]Failed to fetch action"));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "##[error]Unable to resolve action `o/comp@v1`: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Could not resolve host: github.com") != null);
}

test "fetch retry: a native action fetch that fails for good (no such repository, refused credentials) is not tried again" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_][]const u8{
        "remote: Repository not found.\nfatal: repository 'https://github.com/o/comp.git/' not found",
        "fatal: could not read Username for 'https://github.com': terminal prompts disabled",
        "fatal: couldn't find remote ref v1",
    }) |text| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg = try testActions(arena, &tmp);
        cfg.fetch_backoff_ms = 1;
        try testFlakyGit(arena, &tmp, &cfg, 1000, text);
        const r = try flakyJob(arena, &tmp, cfg, null);
        errdefer std.debug.print("{s}\n", .{r.text});
        try std.testing.expect(!r.res.succeeded and r.res.set_up_failed);
        try std.testing.expectEqual(@as(u32, 1), r.fetches);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "Failed to fetch action") == null);
    }
}

test "fetch retry: a job's cancel during an action fetch's backoff stops the waiting at once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    // An hour's wait: only the cancel can end it.
    cfg.fetch_backoff_ms = 60 * 60 * 1000;
    try testFlakyGit(arena, &tmp, &cfg, 1000, dns_failure);
    var cancel: job_steps.Cancel = .{};
    const io = std.testing.io;
    const T = struct {
        fn later(c: *job_steps.Cancel, where: std.Io, dir: std.Io.Dir) void {
            // After the first attempt failed and its wait began (the counter is its fetch's).
            var tries: u32 = 0;
            while (tries < 600) : (tries += 1) {
                var buf: [16]u8 = undefined;
                const got = dir.readFile(where, "ctr/n", &buf) catch &.{};
                if (got.len > 0) break;
                where.sleep(.fromMilliseconds(50), .awake) catch return;
            }
            where.sleep(.fromMilliseconds(500), .awake) catch return;
            c.requested.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, T.later, .{ &cancel, io, tmp.dir });
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    const r = try flakyJob(arena, &tmp, cfg, &cancel);
    th.join();
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - t0 < 120_000);
    // One attempt: no second one after the cancel.
    try std.testing.expectEqual(@as(u32, 1), r.fetches);
}

/// A job of one checkout step of the repository `o/r` (at `<tmp>/git/o/r.git`, which the fake
/// git's `fetch` fails for), after `first`, a step that runs before it.
fn checkoutJob(arena: Allocator, tmp: *std.testing.TmpDir, cfg: Backend.Config, first: ?[]const u8, cancel: ?*job_steps.Cancel) !struct { res: job_steps.Result, text: []const u8, fetches: u32 } {
    const sha = try ownRepo(arena, tmp, &.{.{ "README", "x\n" }});
    var co = testStep("");
    co.action = .{ .checkout = &.{} };
    const steps = [_]job_mod.Step{ testStep(first orelse "true"), co };
    var job = testJob(&steps);
    job.github.server_url = "file:///srv/git";
    job.github.sha = sha;
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, std.testing.io, .{
        .native = cfg,
        .step_user = .root,
        .gpa = std.testing.allocator,
        .cancel = cancel,
    }, job, &log);
    const n = tmp.dir.readFileAlloc(std.testing.io, "ctr/n", arena, .limited(16)) catch "0";
    return .{ .res = res, .text = w.written(), .fetches = std.fmt.parseInt(u32, std.mem.trim(u8, n, "\n"), 10) catch 0 };
}

test "fetch retry: a checkout that fails on DNS twice is tried again from a clean clone, and the step succeeds" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    try testFlakyGit(arena, &tmp, &cfg, 2, dns_failure);
    const r = try checkoutJob(arena, &tmp, cfg, null, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "##[warning]Failed to fetch repository 'o/r@"));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Could not resolve host: github.com. Retrying in ") != null);
}

test "fetch retry: a checkout that never gets through gives up after max_attempts, and a masked value stays out of its warnings" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    try testFlakyGit(arena, &tmp, &cfg, 1000, "fatal: unable to access 'https://x-access-token:SEKRET-VALUE@github.com/o/r.git/': Could not resolve host: github.com");
    const r = try checkoutJob(arena, &tmp, cfg, "echo ::add-mask::SEKRET-VALUE", null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(!r.res.succeeded);
    try std.testing.expectEqual(fetch_retry.max_attempts, r.fetches);
    try std.testing.expectEqual(@as(usize, fetch_retry.max_attempts - 1), std.mem.count(u8, r.text, "##[warning]Failed to fetch repository 'o/r@"));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "could not fetch o/r@") != null);
    var lines = std.mem.splitScalar(u8, r.text, '\n');
    while (lines.next()) |line| if (std.mem.indexOf(u8, line, "Failed to fetch repository") != null or std.mem.indexOf(u8, line, "could not fetch") != null)
        try std.testing.expect(std.mem.indexOf(u8, line, "SEKRET-VALUE") == null);
}

test "fetch retry: a checkout that fails for good is not tried again" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_][]const u8{
        "remote: Repository not found.\nfatal: repository 'https://github.com/o/r.git/' not found",
        "fatal: couldn't find remote ref v9",
    }) |text| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg = try testActions(arena, &tmp);
        cfg.fetch_backoff_ms = 1;
        try testFlakyGit(arena, &tmp, &cfg, 1000, text);
        const r = try checkoutJob(arena, &tmp, cfg, null, null);
        errdefer std.debug.print("{s}\n", .{r.text});
        try std.testing.expect(!r.res.succeeded);
        try std.testing.expectEqual(@as(u32, 1), r.fetches);
        try std.testing.expect(std.mem.indexOf(u8, r.text, "Failed to fetch repository") == null);
    }
}

test "fetch retry: a job's cancel during a checkout's backoff stops the waiting at once" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 60 * 60 * 1000;
    try testFlakyGit(arena, &tmp, &cfg, 1000, dns_failure);
    var cancel: job_steps.Cancel = .{};
    const io = std.testing.io;
    const T = struct {
        fn later(c: *job_steps.Cancel, where: std.Io, dir: std.Io.Dir) void {
            var tries: u32 = 0;
            while (tries < 600) : (tries += 1) {
                var buf: [16]u8 = undefined;
                const got = dir.readFile(where, "ctr/n", &buf) catch &.{};
                if (got.len > 0) break;
                where.sleep(.fromMilliseconds(50), .awake) catch return;
            }
            where.sleep(.fromMilliseconds(500), .awake) catch return;
            c.requested.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, T.later, .{ &cancel, io, tmp.dir });
    const t0 = std.Io.Clock.awake.now(io).toMilliseconds();
    const r = try checkoutJob(arena, &tmp, cfg, null, &cancel);
    th.join();
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(std.Io.Clock.awake.now(io).toMilliseconds() - t0 < 120_000);
    try std.testing.expectEqual(@as(u32, 1), r.fetches);
}

test "fetch retry: an action fetch that never answers is stopped at the attempt's limit and tried again" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    cfg.fetch_attempt_limit_ms = 2000;
    try testFlakyGit(arena, &tmp, &cfg, 2, hang);
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[0].outcome);
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "the fetch took longer than 2 seconds. Retrying in "));
}

test "fetch retry: the job's budget ends the retries of a network that never answers" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    cfg.fetch_attempt_limit_ms = 1000;
    // Two attempts' time and a little more: a third is made, a fourth is not.
    cfg.fetch_budget_ms = 2500;
    try testFlakyGit(arena, &tmp, &cfg, 1000, hang);
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(!r.res.succeeded and r.res.set_up_failed);
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "Unable to resolve action `o/comp@v1`: the fetch took longer than 1 seconds") != null);
}

test "fetch retry: an action fetch that prints nothing is stopped at the quiet limit, well before the attempt's, and tried again" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    // The attempt's own limit is an hour: only the silence can end the hung fetches.
    cfg.fetch_attempt_limit_ms = 60 * 60 * 1000;
    cfg.fetch_quiet_limit_ms = 1000;
    try testFlakyGit(arena, &tmp, &cfg, 2, hang);
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(job_steps.Outcome.success, r.res.steps[0].outcome);
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "##[warning]Failed to fetch action 'o/comp@v1' (attempt "));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "nothing came back for 1 seconds (a connection that never came up). Retrying in "));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "took longer than") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.text, "composite step ran") != null);
}

test "fetch retry: a checkout that prints nothing is stopped at the quiet limit and tried again, and the step succeeds" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    cfg.fetch_quiet_limit_ms = 1000;
    try testFlakyGit(arena, &tmp, &cfg, 2, hang);
    const r = try checkoutJob(arena, &tmp, cfg, null, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expect(r.res.succeeded);
    try std.testing.expectEqual(@as(u32, 3), r.fetches);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "##[warning]Failed to fetch repository 'o/r@"));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, r.text, "nothing came back for 1 seconds (a connection that never came up). Retrying in "));
}

test "fetch retry: a fetch that printed and then goes quiet past the quiet limit is not stopped, an action's or a checkout's" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    for ([_]bool{ false, true }) |is_checkout| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var cfg = try testActions(arena, &tmp);
        cfg.fetch_backoff_ms = 1;
        cfg.fetch_quiet_limit_ms = 1000;
        // The first fetch prints a progress line, then says nothing for 3 s before it fetches.
        try testFlakyGit(arena, &tmp, &cfg, 1, talk_then_quiet);
        const r = if (is_checkout) blk: {
            const c = try checkoutJob(arena, &tmp, cfg, null, null);
            break :blk .{ c.res, c.text, c.fetches };
        } else blk: {
            const f = try flakyJob(arena, &tmp, cfg, null);
            break :blk .{ f.res, f.text, f.fetches };
        };
        const res: job_steps.Result, const text: []const u8, const fetches: u32 = r;
        errdefer std.debug.print("{s}\n", .{text});
        try std.testing.expect(res.succeeded);
        try std.testing.expectEqual(@as(u32, 1), fetches);
        try std.testing.expect(std.mem.indexOf(u8, text, "Failed to fetch") == null);
        try std.testing.expect(std.mem.indexOf(u8, text, "nothing came back") == null);
    }
}

test "the fetch scripts print git's progress: an explicit --progress wins over -q" {
    // What the quiet limit listens for (`Backend.fetch_quiet_limit_ms`): with `-q` alone git prints
    // nothing at all, connected or not; with `--progress` too, the server's progress once connected.
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // The host's git, which the test container (the overlayfs pass) does not have.
    const has = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", "command -v git >/dev/null || exit 77" } });
    if (has.term == .exited and has.term.exited == 77) return error.SkipZigTest;
    _ = try ownRepo(arena, &tmp, &.{.{ "README", "x\n" }});
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    for ([_]bool{ false, true }) |progress| {
        const script = try std.fmt.allocPrint(arena,
            \\set -e
            \\d='{s}/fetched-{d}'
            \\git init -q "$d" && cd "$d"
            \\git remote add origin 'file://{s}/git/o/r.git'
            \\git -c protocol.version=2 fetch -q {s}--depth=1 --no-tags -- origin v1
        , .{ root, @intFromBool(progress), root, if (progress) "--progress " else "" });
        const res = try std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", script } });
        errdefer std.debug.print("{s}\n{s}\n", .{ res.stdout, res.stderr });
        try std.testing.expect(res.term == .exited and res.term.exited == 0);
        try std.testing.expectEqual(progress, res.stdout.len + res.stderr.len > 0);
    }
    const backend = @embedFile("Backend.zig");
    const self = @embedFile("actions.zig");
    try std.testing.expect(std.mem.indexOf(u8, backend, "\\ngit -c protocol.version=2 fetch -q --progress --no-tags") != null);
    try std.testing.expect(std.mem.indexOf(u8, self, "\\ngit -c protocol.version=2 fetch -q --progress --depth=1 --no-tags -- origin ") != null);
}

test "fetch retry: an action fetch's warning never carries the job's secret" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try testActions(arena, &tmp);
    cfg.fetch_backoff_ms = 1;
    try testFlakyGit(arena, &tmp, &cfg, 1, "fatal: unable to access 'https://x-access-token:tok-123@github.com/o/comp.git/': Could not resolve host: github.com");
    const r = try flakyJob(arena, &tmp, cfg, null);
    errdefer std.debug.print("{s}\n", .{r.text});
    try std.testing.expectEqual(@as(u32, 2), r.fetches);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.text, "##[warning]Failed to fetch action 'o/comp@v1' (attempt 1 of 5): fatal: unable to access 'https://x-access-token:***@github.com"));
    try std.testing.expect(std.mem.indexOf(u8, r.text, "tok-123") == null);
}

test "fetch retry: a fetch still making progress is not stopped at the old 120 seconds; the attempt limit is the tarball's 15 minutes" {
    // A 150 MB repository over 1 MB/s takes 150 s and succeeded before any limit existed: an
    // attempt may take as long as the tarball download's deadline (stalls end by git's low-speed
    // limit, `gitEnv`), on the backend and on the config that makes it.
    const old_limit_ms: u64 = 120 * 1000;
    const cfg: Backend.Config = .{};
    try std.testing.expect(cfg.fetch_attempt_limit_ms >= 5 * old_limit_ms);
    try std.testing.expectEqual(Backend.default_fetch_attempt_limit_ms, cfg.fetch_attempt_limit_ms);
}

test "git's stall limit: 1 KB/s for 30 s, in an action's fetch and in the built-in checkout's git" {
    try std.testing.expectEqual(@as(u32, 1000), try std.fmt.parseInt(u32, git_low_speed_limit, 10));
    try std.testing.expectEqual(@as(u32, 30), try std.fmt.parseInt(u32, git_low_speed_time, 10));
    // The checkout builds its env in `Backend.fetchCheckout`; both must name the limits, or a stalled
    // clone never errors and the retry never starts (the review of #601).
    const checkout = @embedFile("Backend.zig");
    try std.testing.expect(std.mem.indexOf(u8, checkout, "\"GIT_HTTP_LOW_SPEED_LIMIT\", .value = native_actions.git_low_speed_limit") != null);
    try std.testing.expect(std.mem.indexOf(u8, checkout, "\"GIT_HTTP_LOW_SPEED_TIME\", .value = native_actions.git_low_speed_time") != null);
}
