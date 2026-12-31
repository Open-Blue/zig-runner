//! `docker build` through the job's Docker API (`docker_api.zig`, #448): the API's `Builder`,
//! building with the runner's own Dockerfile builder (`docker_action.buildImageWith`), the one
//! a Dockerfile action is built with.
//!
//! A build runs on the API connection's thread, and the Backend is the job thread's. They share
//! it safely by time and by place:
//!
//! - Time. A client is a process in one of the job's sandboxes, so it can only ask while the job
//!   thread waits on that sandbox (`Backend.runIn`). Then the job thread does nothing with the
//!   Backend but write the step's output (into its arena, which is thread-safe). `Builds.open`
//!   and `close` bracket that wait. A build asked for outside it is refused. When the sandbox
//!   ends, `close` stops the build (its RUN killed, no step, pull or download begun after) and
//!   waits for it to return before the job goes on. A pull, download or copy already under way
//!   runs to its own limits first.
//! - Place. A build uses nothing the step's run does (`Backend.BuildAt`): not its `Running`, its
//!   overlay's directories (`AU`, `AW`, `AM`, and `AX`, `AC` for its container), or a flatten of
//!   the job's layers under it. Its RUNs have no Docker socket, because a build asked for from a
//!   build would wait for the one it is in. Builds run one at a time.
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Backend = @import("Backend.zig");
const sandbox = @import("sandbox.zig");
const docker_api = @import("docker_api.zig");
const docker_images = @import("docker_images.zig");
const docker_action = @import("docker_action.zig");
const dockerfile = @import("dockerfile.zig");
const images = @import("images.zig");

pub const Builds = struct {
    io: std.Io,
    mu: std.Io.Mutex = .init,
    /// The Backend while the job thread waits on a sandbox (`open`); null otherwise.
    backend: ?*Backend = null,
    /// The builds between `enter` and `leave`, which `close` waits for.
    inside: u32 = 0,
    /// Held by the build running: one at a time, as they share their directories. A container's
    /// start or pull holds it too, as they use the Backend (`api_run.zig`).
    one: std.Io.Mutex = .init,
    /// What the build running runs now; stopped for good by `close`.
    running: sandbox.Running = .{},
    /// Set by `close`: the build pulls, downloads and builds nothing more (`dockerfile.Sources.stop`).
    stopping: std.atomic.Value(bool) = .init(false),

    pub fn builder(x: *Builds) docker_api.Builder {
        return .{ .ptr = x, .buildFn = build, .stopping = &x.stopping };
    }

    /// The job thread waits on a sandbox from now on: builds may run, on `b`.
    pub fn open(x: *Builds, b: *Backend) void {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        // No build is inside: the last `close` waited for them all, and none entered since.
        x.running = .{};
        x.stopping.store(false, .release);
        x.backend = b;
    }

    /// The sandbox has ended: no build starts, what one runs is stopped (a RUN not started yet
    /// is stopped as soon as it starts), and each returns before this does.
    pub fn close(x: *Builds) void {
        {
            x.mu.lockUncancelable(x.io);
            defer x.mu.unlock(x.io);
            x.backend = null;
        }
        x.stopping.store(true, .release);
        x.running.stop(x.io);
        while (true) {
            x.mu.lockUncancelable(x.io);
            const n = x.inside;
            x.mu.unlock(x.io);
            if (n == 0) return;
            // Not a cancelable sleep: the job must not go on while a build is inside.
            _ = linux.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
        }
    }

    /// The Backend, while a step's sandbox runs, counted in `inside` until `leave`: what a build,
    /// or a container's start or pull (`api_run.zig`), may use of it. Null when no step runs.
    pub fn enter(x: *Builds) ?*Backend {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        const b = x.backend orelse return null;
        x.inside += 1;
        return b;
    }

    pub fn leave(x: *Builds) void {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        x.inside -= 1;
    }

    pub fn isOpen(x: *Builds) bool {
        x.mu.lockUncancelable(x.io);
        defer x.mu.unlock(x.io);
        return x.backend != null;
    }

    fn build(ptr: *anyopaque, a: Allocator, req: docker_api.BuildRequest, progress: docker_api.Progress) anyerror!docker_api.Built {
        const x: *Builds = @ptrCast(@alignCast(ptr));
        const ended = "the step that asked for this build has ended";
        const b = x.enter() orelse return .{ .failed = ended };
        defer x.leave();
        x.one.lockUncancelable(x.io);
        defer x.one.unlock(x.io);
        // It may have ended while another build ran.
        if (!x.isOpen()) return .{ .failed = ended };

        // The build's own arena, freed when it returns.
        var own: std.heap.ArenaAllocator = .init(b.gpa);
        defer own.deinit();
        const args = try a.alloc(dockerfile.Var, req.args.len);
        for (req.args, args) |from, *to| to.* = .{ .name = from.name, .value = from.value };
        var out: Said = .{ .progress = progress };
        var materials: std.ArrayList(docker_images.Material) = .empty;
        var plan: ?dockerfile.Plan = null;
        const built = try docker_action.buildImageWith(b, .{
            .dir = req.context,
            .context = "",
            .dockerfile = req.dockerfile,
        }, .{
            .build_args = args,
            .target = req.target,
            .no_cache = req.no_cache,
            .labels = labels: {
                const ls = try a.alloc(images.Label, req.labels.len);
                for (req.labels, ls) |l, *o| o.* = .{ .name = l.name, .value = l.value };
                break :labels ls;
            },
            .dockerfile_text = req.dockerfile_text,
            .materials = &materials,
            .plan = if (req.plan != null or req.secret_uses != null) &plan else null,
            .secrets = req.secrets,
            .api = .{
                .running = &x.running,
                .binds = try bindsOf(a, b),
                .out = out.output(),
                // The server is the job's while a build runs: it stops after the job's last step.
                .images = &b.docker_api_server.?.images,
                .stop = &x.stopping,
                .auth = req.auth,
                .arena = own.allocator(),
            },
        });
        // Into the request's arena before the build's goes: the server keeps what it needs.
        return switch (built) {
            .failed => |why| .{ .failed = if (x.running.wasStopped(x.io)) ended else try a.dupe(u8, why) },
            .image => |img| .{ .image = blk: {
                var image = try imageOf(a, img.lowers, img.config, img.base, realMs());
                const ms = try a.alloc(docker_images.Material, materials.items.len);
                for (materials.items, ms) |m, *o| o.* = .{ .ref = try a.dupe(u8, m.ref), .digest = try a.dupe(u8, m.digest) };
                image.materials = ms;
                if (req.plan) |dest| if (plan) |p| {
                    dest.* = try stagesOf(a, p);
                };
                if (req.secret_uses) |dest| if (plan) |p| {
                    const uses = try dockerfile.secretsOf(a, p);
                    for (uses) |*u| u.id = try a.dupe(u8, u.id);
                    dest.* = uses;
                };
                break :blk image;
            } },
        };
    }
};

/// The stages the image needs and their steps that make a layer, copied out of the build's arena
/// in the builder's terms (`docker_api.BuildStage`).
fn stagesOf(a: Allocator, p: dockerfile.Plan) ![]const docker_api.BuildStage {
    var out: std.ArrayList(docker_api.BuildStage) = .empty;
    for (p.stages, 0..) |st, i| {
        if (!st.needed) continue;
        var steps: std.ArrayList(docker_api.BuildStep) = .empty;
        for (st.steps) |step| {
            const op: docker_api.BuildStep.Op = switch (step.op) {
                .none => continue,
                .run => |r| .{ .run = .{
                    .args = try dupeAll(a, r.argv),
                    .env = try dupeAll(a, r.env),
                    .workdir = try a.dupe(u8, r.workdir),
                    .user = try a.dupe(u8, r.user),
                    .cache_targets = targets: {
                        const ts = try a.alloc([]const u8, r.mounts.len);
                        for (r.mounts, ts) |m, *t| t.* = try a.dupe(u8, m.target);
                        break :targets ts;
                    },
                } },
                .copy => |c| .{ .copy = .{
                    .from = switch (c.from) {
                        .context => .context,
                        .stage => |n| .{ .stage = n },
                        .rootfs => .image,
                    },
                    .sources = sources: {
                        const ss = try a.alloc(docker_api.BuildStep.Source, c.sources.len);
                        for (c.sources, ss) |src, *o| o.* = switch (src) {
                            .path => |path| .{ .path = try a.dupe(u8, path) },
                            .inline_file => |f| .{ .heredoc = try a.dupe(u8, f.name) },
                            .url => |u| .{ .url = try a.dupe(u8, u.url) },
                        };
                        break :sources ss;
                    },
                    .dest = try a.dupe(u8, c.dest),
                    .chown = try a.dupe(u8, c.chown),
                    .chmod = c.chmod,
                    .unpack = c.unpack,
                } },
                .mkdir => |m| .{ .workdir = .{
                    .path = try a.dupe(u8, m.path),
                    .user = try a.dupe(u8, m.user),
                } },
            };
            try steps.append(a, .{ .line = step.line, .key = try a.dupe(u8, &step.key), .op = op });
        }
        try out.append(a, .{
            .index = i,
            .name = try a.dupe(u8, st.name),
            .base = switch (st.base) {
                .image => |im| .{ .image = try a.dupe(u8, im.ref) },
                .stage => |n| .{ .stage = n },
                .scratch => .scratch,
            },
            .steps = steps.items,
        });
    }
    return out.items;
}

/// A RUN's output, and its announcement, as the build's progress.
const Said = struct {
    progress: docker_api.Progress,

    fn output(s: *Said) sandbox.Output {
        return .{ .ptr = s, .chunkFn = chunk };
    }

    fn chunk(ptr: *anyopaque, bytes: []const u8) void {
        const s: *Said = @ptrCast(@alignCast(ptr));
        s.progress.say(bytes);
    }
};

/// The job's binds but its Docker API's socket.
fn bindsOf(a: Allocator, b: *const Backend) ![]const sandbox.Spec.Bind {
    const kept = try a.alloc(sandbox.Spec.Bind, b.binds.len);
    var n: usize = 0;
    for (b.binds) |bd| {
        if (std.mem.eql(u8, bd.at, docker_api.socket_at)) continue;
        kept[n] = bd;
        n += 1;
    }
    return kept[0..n];
}

/// The built image as the job's index keeps it. Its ID is a digest of what it is, its layers
/// (top first) and its config, so the same build is the same image, as Docker's is. `base` is where
/// its base came from (`docker_images.Image.base`), which is not what it is.
pub fn imageOf(
    a: Allocator,
    lowers: []const []const u8,
    config: images.Image,
    base: []const u8,
    created_ms: i64,
) !docker_images.Image {
    var h: Sha256 = .init(.{});
    for (lowers) |l| field(&h, l);
    h.update("\x01");
    for ([_][]const []const u8{ config.entrypoint, config.cmd, config.env }) |list| {
        for (list) |item| field(&h, item);
        h.update("\x01");
    }
    field(&h, config.workdir);
    field(&h, config.user);
    for (config.labels) |l| {
        field(&h, l.name);
        field(&h, l.value);
    }
    if (config.healthcheck) |c| field(&h, try std.json.Stringify.valueAlloc(a, c, .{}));
    field(&h, try std.json.Stringify.valueAlloc(a, config.declared, .{}));
    const id = try std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(h.finalResult(), .lower)});
    // Copied: what the build made is in its own arena, gone when it returns.
    return .{
        .id = id,
        .created_ms = created_ms,
        .config = .{
            .entrypoint = try dupeAll(a, config.entrypoint),
            .cmd = try dupeAll(a, config.cmd),
            .env = try dupeAll(a, config.env),
            .workdir = try a.dupe(u8, config.workdir),
            .user = try a.dupe(u8, config.user),
            .labels = try docker_images.dupeLabels(a, config.labels),
            .healthcheck = if (config.healthcheck) |c| try c.dupe(a) else null,
            .declared = try config.declared.dupe(a),
        },
        .lowers = try dupeAll(a, lowers),
        .base = try a.dupe(u8, base),
    };
}

fn dupeAll(a: Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |i, *o| o.* = try a.dupe(u8, i);
    return out;
}

/// `bytes` into `h`, its length first: no two lists of fields hash alike.
fn field(h: *Sha256, bytes: []const u8) void {
    var len: [8]u8 = undefined;
    std.mem.writeInt(u64, &len, bytes.len, .little);
    h.update(&len);
    h.update(bytes);
}

fn realMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

test "an API build's image ID is what the image is: its layers and its config" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try imageOf(a, &.{ "/s/1/fs", "/i/rootfs" }, .{ .rootfs = "", .cmd = &.{"sh"} }, "", 1);
    // When it was made, and where its base was pulled from, are not what it is.
    const same = try imageOf(a, &.{ "/s/1/fs", "/i/rootfs" }, .{ .rootfs = "", .cmd = &.{"sh"} }, "alpine", 2);
    try std.testing.expectEqualStrings(one.id, same.id);
    try std.testing.expect(docker_images.validId(one.id));
    // A field's bytes are not another's: a cmd of "s","h" is not one of "sh".
    const split = try imageOf(a, &.{ "/s/1/fs", "/i/rootfs" }, .{ .rootfs = "", .cmd = &.{ "s", "h" } }, "", 1);
    try std.testing.expect(!std.mem.eql(u8, one.id, split.id));
    const moved = try imageOf(a, &.{ "/i/rootfs", "/s/1/fs" }, .{ .rootfs = "", .cmd = &.{"sh"} }, "", 1);
    try std.testing.expect(!std.mem.eql(u8, one.id, moved.id));
    // A label is the config too, and is kept.
    const labelled = try imageOf(a, &.{ "/s/1/fs", "/i/rootfs" }, .{
        .rootfs = "",
        .cmd = &.{"sh"},
        .labels = &.{.{ .name = "team", .value = "ci" }},
    }, "", 1);
    try std.testing.expect(!std.mem.eql(u8, one.id, labelled.id));
    try std.testing.expectEqualStrings("team", labelled.config.labels[0].name);
    try std.testing.expectEqualStrings("ci", labelled.config.labels[0].value);
    // And its health check.
    const checked = try imageOf(a, &.{ "/s/1/fs", "/i/rootfs" }, .{
        .rootfs = "",
        .cmd = &.{"sh"},
        .healthcheck = .{ .test_cmd = &.{ "CMD", "/ready" }, .retries = 2 },
    }, "", 1);
    try std.testing.expect(!std.mem.eql(u8, one.id, checked.id));
    const declared = try imageOf(arena.allocator(), &.{"/a"}, .{ .rootfs = "", .declared = .{ .stop_signal = "SIGINT" } }, "", 1);
    try std.testing.expectEqualStrings("SIGINT", declared.config.declared.stop_signal);
    try std.testing.expect(!std.mem.eql(u8, declared.id, (try imageOf(arena.allocator(), &.{"/a"}, .{ .rootfs = "" }, "", 1)).id));
    try std.testing.expectEqualStrings("/ready", checked.config.healthcheck.?.test_cmd[1]);
    try std.testing.expectEqual(@as(u32, 2), checked.config.healthcheck.?.retries);
}

test "a build asked for while no sandbox runs is refused, and close waits for the builds inside" {
    var x: Builds = .{ .io = std.testing.io };
    try std.testing.expectEqual(null, x.enter());
    var b: Backend = undefined;
    x.open(&b);
    try std.testing.expectEqual(&b, x.enter().?);
    const Leaver = struct {
        fn run(builds: *Builds) void {
            builds.io.sleep(.fromMilliseconds(50), .awake) catch {};
            builds.leave();
        }
    };
    var t = try std.Thread.spawn(.{}, Leaver.run, .{&x});
    x.close();
    // Returned only once the build left.
    try std.testing.expectEqual(0, x.inside);
    t.join();
    try std.testing.expectEqual(null, x.enter());
    try std.testing.expect(x.running.wasStopped(x.io));
}

test "an API build's plan, for a mode=max provenance: the stages the image needs, their base and the steps that make a layer" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const k: [64]u8 = @splat('7');
    const p: dockerfile.Plan = .{ .final = 2, .stages = &.{
        .{ .name = "build", .base = .{ .image = .{ .ref = "golang:1.25", .layers = &.{"/store/l1"} } }, .steps = &.{
            .{ .key = k, .line = 3, .op = .{ .mkdir = .{ .path = "/src", .user = "" } } },
            .{ .key = k, .line = 4, .op = .none },
            .{ .key = k, .line = 5, .op = .{ .run = .{
                .argv = &.{ "/bin/sh", "-c", "go build" },
                .env = &.{"GO=1"},
                .workdir = "/src",
                .user = "",
                .mounts = &.{.{ .id = "go", .target = "/root/.cache" }},
            } } },
        }, .config = .{ .rootfs = "" }, .key = k, .shell = &.{}, .needed = true },
        .{
            .name = "test",
            .base = .{ .stage = 0 },
            .steps = &.{},
            .config = .{ .rootfs = "" },
            .key = k,
            .shell = &.{},
            .needed = false,
        },
        .{ .name = "", .base = .scratch, .steps = &.{
            .{ .key = k, .line = 9, .op = .{ .copy = .{
                .from = .{ .stage = 0 },
                .sources = &.{ .{ .path = "/out/app" }, .{ .inline_file = .{ .name = "conf", .content = "x" } } },
                .dest = "/usr/bin/",
                .chown = "1000",
                .chmod = 0o755,
            } } },
            .{ .key = k, .line = 10, .op = .{ .copy = .{
                .from = .{ .rootfs = &.{"/store/l2"} },
                .sources = &.{.{ .path = "/bin/sh" }},
                .dest = "/bin/sh",
                .chown = "",
                .chmod = null,
            } } },
        }, .config = .{ .rootfs = "" }, .key = k, .shell = &.{}, .needed = true },
    } };
    const got = try stagesOf(arena, p);
    // The stage nothing needs is not built, and is not said.
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqual(@as(usize, 2), got[1].index);
    try std.testing.expectEqualStrings("golang:1.25", got[0].base.image);
    try std.testing.expect(got[1].base == .scratch);
    // A step with no layer (`ENV`, `ARG`, ...) is not one.
    try std.testing.expectEqual(@as(usize, 2), got[0].steps.len);
    try std.testing.expectEqualStrings("/src", got[0].steps[0].op.workdir.path);
    const run = got[0].steps[1].op.run;
    try std.testing.expectEqual(@as(u32, 5), got[0].steps[1].line);
    try std.testing.expectEqualStrings(&k, got[0].steps[1].key);
    try std.testing.expectEqualStrings("go build", run.args[2]);
    try std.testing.expectEqualStrings("/root/.cache", run.cache_targets[0]);
    const copy = got[1].steps[0].op.copy;
    try std.testing.expectEqual(@as(u32, 0), copy.from.stage);
    try std.testing.expectEqualStrings("/out/app", copy.sources[0].path);
    try std.testing.expectEqualStrings("conf", copy.sources[1].heredoc);
    try std.testing.expectEqual(@as(?u32, 0o755), copy.chmod);
    // An image's files are its layers to the builder: the image is among the materials.
    try std.testing.expect(got[1].steps[1].op.copy.from == .image);
}
