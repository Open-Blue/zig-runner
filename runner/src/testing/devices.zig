//! Tests of the host's devices in real jobs (`../native/devices.zig`, `RUNNER_NATIVE_DEVICES`):
//! who gets which nodes and driver files, with harmless nodes in place of the real ones, so that
//! any machine shows it; and a virtual machine made and a GPU's memory written on one that has
//! them. As root: a rootless runner gives none.

comptime {
    @import("only.zig").tests();
}

const std = @import("std");
const linux = std.os.linux;
const Backend = @import("../native/Backend.zig");
const devices = @import("../native/devices.zig");
const oci_layer = @import("../native/oci/layer.zig");
const job_mod = @import("../job.zig");
const job_steps = @import("../steps.zig");
const config = @import("../config.zig");
const sink = @import("../sink.zig");
const testregistry = @import("testregistry.zig");
const testStep = @import("steps.zig").testStep;
const testJob = @import("steps.zig").testJob;

const Allocator = std.mem.Allocator;
const testing = std.testing;
const expectLines = Backend.expectLines;

const triple = @tagName(@import("builtin").cpu.arch) ++ "-linux-gnu";

/// Every entry of the step's /dev that is a character device or a block device, with its numbers
/// and mode, on one line between `before` and `]`. `stat` and `ls` are the host's.
inline fn listDev(comptime before: []const u8) []const u8 {
    return comptime "echo \"" ++ before ++ "$(cd /dev; for f in $(ls); do { [ -c $f ] || [ -b $f ]; } && [ ! -L $f ] && " ++
        "stat -c '%n=%t:%T:%a' $f; done | tr '\\n' ' ')]\"";
}

/// The nodes a job with no device has, as `listDev` prints them.
const plain_dev = [_][]const u8{ "full=1:7:666 ", "null=1:3:666 ", "random=1:8:666 ", "tty=5:0:666 ", "urandom=1:9:666 ", "zero=1:5:666 " };

const Ran = struct {
    ok: bool,
    text: []const u8,
    /// The runner error, then the log.
    why: []const u8,

    /// The nodes `listDev(before)` printed that every job does not have.
    fn extra(r: Ran, arena: Allocator, before: []const u8) ![]const u8 {
        // The step's output, not its script in the log's group.
        const from = std.mem.indexOf(u8, r.text, try std.mem.concat(arena, u8, &.{ " stdout] ", before })) orelse {
            std.debug.print("no {s} in:\n{s}\n", .{ before, r.why });
            return error.TestUnexpectedResult;
        };
        const rest = r.text[from + " stdout] ".len + before.len ..];
        var list: []const u8 = rest[0..std.mem.indexOfScalar(u8, rest, ']').?];
        for (plain_dev) |n| {
            try testing.expect(std.mem.indexOf(u8, list, n) != null);
            list = try std.mem.replaceOwned(u8, arena, list, n, "");
        }
        return std.mem.trim(u8, list, " ");
    }
};

const Who = struct { trusted: bool = true, step_cache: bool = false, hooks: job_steps.hooks.Paths = .{} };

fn run(arena: Allocator, cfg: Backend.Config, job: job_mod.Job, who: Who) !Ran {
    var w: std.Io.Writer.Allocating = .init(arena);
    var log: sink.LogSink = .{ .stdout = .{ .writer = &w.writer } };
    const res = try job_steps.run(arena, testing.io, .{
        .native = cfg,
        .step_user = .root,
        .trusted = who.trusted,
        .step_cache = who.step_cache,
        .hooks = who.hooks,
        .gpa = testing.allocator,
    }, job, &log);
    const why = if (res.runner_error) |e| try std.mem.concat(arena, u8, &.{ e, "\n", w.written() }) else w.written();
    return .{ .ok = res.succeeded, .text = w.written(), .why = why };
}

fn expectRan(r: Ran) !void {
    if (r.ok) return;
    std.debug.print("ERROR the job failed:\n{s}\n", .{r.why});
    return error.TestUnexpectedResult;
}

/// The job failed for `says`, before any step of it ran (each echoes `ran-`).
fn expectRefused(r: Ran, says: []const []const u8) !void {
    errdefer std.debug.print("ERROR not refused so:\n{s}\n", .{r.why});
    try testing.expect(!r.ok);
    try expectLines(r.why, says);
    try testing.expect(std.mem.indexOf(u8, r.text, "ran-") == null);
}

fn needRoot() !void {
    if (linux.geteuid() != 0) return Backend.skip(false, "it needs root");
}

/// A driver file of the test's own, on the host: world-executable, as nvidia-smi is.
fn driverFile(arena: Allocator, tmp: *testing.TmpDir, name: []const u8, text: []const u8) ![]const u8 {
    try tmp.dir.createDirPath(testing.io, "driver");
    const at = try std.fmt.allocPrintSentinel(arena, "{s}/driver/{s}", .{ try tmp.dir.realPathFileAlloc(testing.io, ".", arena), name }, 0);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = try std.fmt.allocPrint(arena, "driver/{s}", .{name}), .data = text });
    _ = linux.chmod(at, 0o755);
    return at;
}

/// An image with a library directory of its own (`/usr/lib/<triple>`), as every distribution's is:
/// the tests' programs, the host's, are under /hostusr (`imageConfig`).
fn imageLayers(arena: Allocator) ![]const []const u8 {
    var t: oci_layer.TestTar = .{ .a = arena };
    for ([_][]const u8{
        "usr/", "usr/bin/", "usr/lib/", "usr/lib/" ++ triple ++ "/", "hostusr/", "etc/",  "etc/ssl/",
        "tmp/", "dev/",     "proc/",    "sys/",                      "root/",    "home/",
    }) |d| try t.add(.{ .path = d, .kind = .directory, .mode = if (std.mem.eql(u8, d, "tmp/")) 0o1777 else 0o755 });
    for ([_][2][]const u8{ .{ "bin", "hostusr/bin" }, .{ "lib", "hostusr/lib" }, .{ "lib64", "hostusr/lib64" } }) |l|
        try t.add(.{ .path = l[0], .kind = .symlink, .link = l[1] });
    try t.add(.{ .path = "etc/passwd", .body = "root:x:0:0:root:/root:/bin/sh\n" });
    try t.add(.{ .path = "etc/group", .body = "root:x:0:\n" });
    for ([_][]const u8{ "etc/hosts", "etc/resolv.conf", "etc/ld.so.cache" }) |f| try t.add(.{ .path = f });
    return arena.dupe([]const u8, &.{try t.finish()});
}

const image_env = "\"PATH=/hostusr/bin:/usr/bin\",\"PYTHONHOME=/hostusr\"";

/// `cfg` for a job in `imageLayers`' image.
fn imageConfig(arena: Allocator, cfg: Backend.Config) !Backend.Config {
    var c = cfg;
    const binds = try arena.dupe(@TypeOf(cfg.binds[0]), cfg.binds);
    for (binds) |*b| if (std.mem.eql(u8, b.at, "/usr")) {
        b.at = "/hostusr";
    };
    c.binds = binds;
    return c;
}

/// A pull request from a fork's repository, as the forge's context has it.
fn forkContext(arena: Allocator) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"github":{"t":2,"d":[{"k":"repository","v":"o/r"},{"k":"event","v":{"t":2,"d":[
        \\{"k":"pull_request","v":{"t":2,"d":[{"k":"head","v":{"t":2,"d":[{"k":"repo","v":{"t":2,
        \\"d":[{"k":"full_name","v":"fork/r"}]}}]}}]}}]}}]}}
    , .{});
}

test "native devices: a job with no container has every device allowed, made for it alone; one not vouched for, a fork's pull request and a Docker action have none" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    const action = "zr-test/tool:1";
    cfg.images = try @import("../native/docker_action.zig").testImage(arena, &tmp, action, "{\"config\":{\"Env\":[\"PATH=/usr/bin:/bin\"]}}");
    const program = try driverFile(arena, &tmp, "smi", "#!/bin/sh\necho a card\n");
    cfg.devices = devices.testAllowed(&.{.{ .host = program, .at = "/opt/gpu/smi" }});

    var in_action = testStep("");
    in_action.action = .{ .docker = .{ .image = action, .inputs = &.{
        .{ .name = "entrypoint", .value = .{ .lit = "sh" } },
        .{ .name = "args", .value = .{ .lit = "-c \"echo action-kvm=$(ls /dev | grep -c -e kvm -e nvidia) smi=$(ls -d /opt/gpu 2>&1 | wc -l)\"" } },
    } } };
    const job = testJob(&.{
        testStep(listDev("ran-first[") ++
            "; head -c 3 /dev/nvidia0 | od -An -tx1; echo x > /dev/kvm; /opt/gpu/smi" ++
            "; (echo no > /opt/gpu/smi) 2>/dev/null && echo written || echo read-only" ++
            "; grep -o ' /opt/gpu/smi ro,[a-z,]*' /proc/self/mountinfo" ++
            // Root of the job, which may make a pipe and no device.
            "; mknod /dev/more c 1 3 2>/dev/null && echo made || echo no-more-nodes"),
        in_action,
        // Another step's sandbox, made anew.
        testStep(listDev("ran-later[")),
    });
    const got = try run(arena, cfg, job, .{ .step_cache = true });
    try expectRan(got);
    const all = "kvm=1:3:666 nvidia-uvm=1:7:666 nvidia0=1:5:666 nvidia1=1:5:666 nvidiactl=1:3:666";
    try testing.expectEqualStrings(all, try got.extra(arena, "ran-first["));
    try testing.expectEqualStrings(all, try got.extra(arena, "ran-later["));
    try expectLines(got.text, &.{
        "stdout]  00 00 00\n",
        "stdout] a card\n",
        "stdout] read-only\n",
        "stdout]  /opt/gpu/smi ro,nosuid,nodev",
        "stdout] no-more-nodes\n",
        "action-kvm=0",
        "Devices: /dev/kvm, /dev/nvidiactl, /dev/nvidia-uvm, /dev/nvidia0, /dev/nvidia1, allowed by RUNNER_NATIVE_DEVICES",
    });

    // The setting off.
    var off = cfg;
    off.devices = .{};
    const probe = testJob(&.{testStep(listDev("ran-probe[") ++ "; ls /opt/gpu 2>/dev/null || echo no-driver")});
    const without = try run(arena, off, probe, .{});
    try expectRan(without);
    try testing.expectEqualStrings("", try without.extra(arena, "ran-probe["));
    try expectLines(without.text, &.{"stdout] no-driver\n"});

    // Vouched for by nobody: a public repository's job, and a fork's pull request on a runner that
    // vouches for the repository's own.
    var unvouched = cfg;
    unvouched.vouched = false;
    unvouched.job_limits = true;
    var fork = probe;
    fork.context_data = try forkContext(arena);
    for ([_]Ran{ try run(arena, unvouched, probe, .{ .trusted = false }), try run(arena, cfg, fork, .{}) }) |r| {
        try expectRan(r);
        try testing.expectEqualStrings("", try r.extra(arena, "ran-probe["));
        try expectLines(r.text, &.{"stdout] no-driver\n"});
        try testing.expect(std.mem.indexOf(u8, r.text, "Devices:") == null);
    }
}

test "native devices: no step of a job that has one is replayed; the same job without one is" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    const job = testJob(&.{testStep("echo \"at $(date +%s%N).\"")});
    const at = struct {
        fn at(r: Ran) ![]const u8 {
            try expectRan(r);
            // The step's output, not the script's echo of itself.
            const from = std.mem.indexOf(u8, r.text, "\nat ") orelse std.mem.lastIndexOf(u8, r.text, "at 1").?;
            return r.text[from..][0..std.mem.indexOfScalar(u8, r.text[from..], '.').?];
        }
    }.at;
    const first = try at(try run(arena, cfg, job, .{ .step_cache = true }));
    try testing.expectEqualStrings(first, try at(try run(arena, cfg, job, .{ .step_cache = true })));
    cfg.devices = devices.testAllowed(&.{});
    const with = try run(arena, cfg, job, .{ .step_cache = true });
    const second = try at(with);
    try testing.expect(!std.mem.eql(u8, first, second));
    try expectLines(with.text, &.{"Step cache: off for this job"});
    try testing.expect(!std.mem.eql(u8, second, try at(try run(arena, cfg, job, .{ .step_cache = true }))));
}

test "native devices: a job container has what its options ask for and no more, the driver's libraries where its own loader looks; asking for what it may not have fails it by name" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try imageConfig(arena, try Backend.testConfig(arena, &tmp));
    const img = try testregistry.testImage(arena, "test/img", "1", try imageLayers(arena), image_env, true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/img:1");
    cfg.devices = devices.testAllowed(&.{
        .{ .host = try driverFile(arena, &tmp, "libcuda.so.1.2.3", "the library\n"), .at = "libcuda.so.1" },
        .{ .host = try driverFile(arena, &tmp, "smi", "#!/bin/sh\necho a card\n"), .at = "/usr/bin/nvidia-smi" },
    });
    const probe = [_]job_mod.Step{testStep(listDev("ran-dev[") ++
        "; cat /usr/lib/" ++ triple ++ "/libcuda.so.1 2>/dev/null || echo no-library; /usr/bin/nvidia-smi 2>/dev/null || echo no-smi")};
    const gpu = [_][]const u8{ "stdout] the library\n", "stdout] a card\n" };
    const no_gpu = [_][]const u8{ "stdout] no-library\n", "stdout] no-smi\n" };
    const Case = struct { options: []const u8, has: []const u8, says: []const []const u8 = &no_gpu };
    for ([_]Case{
        .{ .options = "", .has = "" },
        .{ .options = "--device /dev/kvm", .has = "kvm=1:3:666" },
        .{ .options = "--device=/dev/kvm:/dev/kvm --cpus 1", .has = "kvm=1:3:666" },
        .{ .options = "--gpus all", .has = "nvidia-uvm=1:7:666 nvidia0=1:5:666 nvidia1=1:5:666 nvidiactl=1:3:666", .says = &gpu },
        .{ .options = "--gpus device=1 --device /dev/kvm", .has = "kvm=1:3:666 nvidia-uvm=1:7:666 nvidia1=1:5:666 nvidiactl=1:3:666", .says = &gpu },
    }) |c| {
        errdefer std.debug.print("options: {s}\n", .{c.options});
        var job = testJob(&probe);
        job.container = .{ .name = "", .image = .{ .lit = image }, .options = .{ .lit = c.options } };
        const r = try run(arena, cfg, job, .{});
        try expectRan(r);
        try testing.expectEqualStrings(c.has, try r.extra(arena, "ran-dev["));
        try expectLines(r.text, c.says);
    }

    // Refused: more cards than there are, a kind the operator does not allow, any other device, a
    // job not vouched for, and a fork's pull request; from an expression as from a literal.
    var no_kvm = cfg;
    no_kvm.devices.kvm = null;
    var unvouched = cfg;
    unvouched.vouched = false;
    unvouched.job_limits = true;
    unvouched.devices = .{};
    const fork = try forkContext(arena);
    const matrix = try std.json.parseFromSliceLeaky(std.json.Value, arena,
        \\{"matrix":{"t":2,"d":[{"k":"opts","v":"--device /dev/kvm"}]}}
    , .{});
    const Refused = struct { cfg: Backend.Config, options: job_mod.Template, context: ?std.json.Value = null, trusted: bool = true, says: []const u8 };
    for ([_]Refused{
        .{ .cfg = cfg, .options = .{ .lit = "--gpus 3" }, .says = "more GPUs, or another, than this machine has (2)" },
        .{ .cfg = no_kvm, .options = .{ .lit = "--device /dev/kvm" }, .says = "RUNNER_NATIVE_DEVICES does not allow kvm" },
        .{ .cfg = no_kvm, .options = .{ .expr = "matrix.opts" }, .context = matrix, .says = "RUNNER_NATIVE_DEVICES does not allow kvm" },
        .{ .cfg = cfg, .options = .{ .lit = "--device /dev/fuse" }, .says = "is not a device jobs can be given" },
        .{ .cfg = unvouched, .options = .{ .lit = "--gpus all" }, .trusted = false, .says = "a job the runner does not vouch for" },
        .{ .cfg = cfg, .options = .{ .lit = "--device /dev/kvm" }, .context = fork, .says = "a job the runner does not vouch for" },
    }) |c| {
        var job = testJob(&probe);
        if (c.context) |v| job.context_data = v;
        job.container = .{ .name = "", .image = .{ .lit = image }, .options = c.options };
        const r = try run(arena, c.cfg, job, .{ .trusted = c.trusted });
        errdefer std.debug.print("for: {s}\n", .{c.says});
        try expectRefused(r, &.{c.says});
    }
}

test "native devices: the operator's job hooks have the devices the job's steps have, and none where the job has none" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.devices = devices.testAllowed(&.{});
    var in_image = try imageConfig(arena, cfg);
    in_image.devices = cfg.devices;
    const img = try testregistry.testImage(arena, "test/img", "1", try imageLayers(arena), image_env, true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const image = try server.image(arena, "test/img:1");
    const who: Who = .{ .hooks = .{
        .started = try driverFile(arena, &tmp, "started.sh", comptime listDev("ran-started[")),
        .completed = try driverFile(arena, &tmp, "completed.sh", comptime listDev("ran-completed[")),
    } };
    const Case = struct { options: ?[]const u8 = null, fork: bool = false, has: []const u8 };
    for ([_]Case{
        .{ .has = "kvm=1:3:666 nvidia-uvm=1:7:666 nvidia0=1:5:666 nvidia1=1:5:666 nvidiactl=1:3:666" },
        .{ .options = "--device /dev/kvm", .has = "kvm=1:3:666" },
        .{ .options = "", .has = "" },
        .{ .fork = true, .has = "" },
    }) |c| {
        errdefer std.debug.print("options: {s}, a fork's: {}\n", .{ c.options orelse "(no container)", c.fork });
        var job = testJob(&.{testStep(comptime listDev("ran-step["))});
        if (c.fork) job.context_data = try forkContext(arena);
        if (c.options) |o| job.container = .{ .name = "", .image = .{ .lit = image }, .options = .{ .lit = o } };
        const r = try run(arena, if (c.options == null) cfg else in_image, job, who);
        try expectRan(r);
        for ([_][]const u8{ "ran-started[", "ran-step[", "ran-completed[" }) |at|
            try testing.expectEqualStrings(c.has, try r.extra(arena, at));
    }
}

/// A step's shell function: a container of `zr-test/run:1` with HostConfig `$1` that runs `$2`, its
/// output, or the API's refusal.
const docker_run =
    \\c() { curl -sS --max-time 120 --unix-socket /var/run/docker.sock "$@"; }
    \\try() {
    \\id=$(c -X POST -H 'Content-Type: application/json' -d "{\"Image\":\"zr-test/run:1\",\"Tty\":true,\"HostConfig\":$1,\"Cmd\":[\"sh\",\"-c\",\"$2\"]}" http://localhost/v1.52/containers/create)
    \\case $id in *'"Id":"'*) ;; *) echo "$id"; return ;; esac
    \\id=${id#*'"Id":"'}; id=${id%%'"'*}
    \\c -X POST "http://localhost/v1.52/containers/$id/start"; c -X POST "http://localhost/v1.52/containers/$id/wait" >/dev/null
    \\c "http://localhost/v1.52/containers/$id/logs?stdout=1" | tr -d '\r'
    \\}
    \\
;

test "native devices: docker run --device /dev/kvm and --gpus in a step give its container those alone, and are refused where the job may have none" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.docker_api = true;
    cfg.docker_api_untrusted = true;
    cfg.service_binds = cfg.binds;
    cfg.images = try @import("../native/docker_action.zig").testImage(arena, &tmp, "zr-test/run:1", "{\"config\":{\"Env\":[\"PATH=/usr/bin:/bin\"]}}");
    try tmp.dir.symLink(testing.io, try @import("../native/images.zig").key(arena, "zr-test/run:1"), "images/zr-test+run:1", .{});
    cfg.devices = devices.testAllowed(&.{.{ .host = try driverFile(arena, &tmp, "smi", "#!/bin/sh\necho a card\n"), .at = "/opt/smi" }});

    const list = "echo $(ls /dev | grep -e kvm -e nvidia) smi=$(/opt/smi 2>/dev/null)";
    const kvm = "{\"Devices\":[{\"PathOnHost\":\"/dev/kvm\",\"PathInContainer\":\"/dev/kvm\",\"CgroupPermissions\":\"rwm\"}]}";
    const gpus = "{\"DeviceRequests\":[{\"Driver\":\"\",\"Count\":-1,\"DeviceIDs\":null,\"Capabilities\":[[\"gpu\"]],\"Options\":{}}]}";
    const card = "{\"DeviceRequests\":[{\"Driver\":\"\",\"Count\":0,\"DeviceIDs\":[\"1\"],\"Capabilities\":[[\"gpu\"]],\"Options\":{}}]}";
    const third = "{\"DeviceRequests\":[{\"Count\":3,\"Capabilities\":[[\"gpu\"]]}]}";
    const script = docker_run ++
        "c -X POST 'http://localhost/v1.52/images/create?fromImage=zr-test/run&tag=1' >/dev/null\n" ++
        "echo \"ran-none: $(try '{}' '" ++ list ++ "')\"\n" ++
        "echo \"stdout] ran-kvm: $(try '" ++ kvm ++ "' '" ++ list ++ "')\"\n" ++
        "echo \"ran-gpus: $(try '" ++ gpus ++ "' '" ++ list ++ "')\"\n" ++
        "echo \"ran-card: $(try '" ++ card ++ "' '" ++ list ++ "')\"\n" ++
        "echo \"ran-third: $(try '" ++ third ++ "' '" ++ list ++ "')\"\n";
    const job = testJob(&.{testStep(script)});
    const got = try run(arena, cfg, job, .{});
    try expectRan(got);
    try expectLines(got.text, &.{
        "stdout] ran-none: smi=\n",
        "stdout] ran-kvm: kvm smi=\n",
        "stdout] ran-gpus: nvidia-uvm nvidia0 nvidia1 nvidiactl smi=a card\n",
        "stdout] ran-card: nvidia-uvm nvidia1 nvidiactl smi=a card\n",
        "more GPUs, or another, than this machine has (2)",
    });
    // Nothing for the containers of a job that may have none, though it has the API.
    var fork = job;
    fork.context_data = try forkContext(arena);
    const refused = try run(arena, cfg, fork, .{});
    try expectRan(refused);
    try expectLines(refused.text, &.{ "stdout] ran-none: smi=\n", "stdout] ran-kvm: {\"message\":\"the container's `--device /dev/kvm` asks", "stdout] ran-gpus: {\"message\":\"the container's `--gpus` asks" });
    try testing.expect(std.mem.indexOf(u8, refused.text, "a card") == null);
}

/// The devices of `kind` this machine has, as the runner finds them, or the test is skipped.
fn real(arena: Allocator, comptime kind: devices.Kind) !devices.Allowed {
    var why: devices.Refusal = .{};
    return devices.detect(arena, testing.io, "", @tagName(kind), &why) catch |e| switch (e) {
        error.Refused => return Backend.skip(false, try std.fmt.allocPrint(arena, "no {s} for a job on this machine: it {s}", .{ @tagName(kind), why.why })),
        else => return e,
    };
}

test "native devices: a runner's setting reaches the jobs it vouches for, with what is on the machine then, and no other job" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const want = (try real(arena, .kvm)).kvm.?;
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GH_SCOPE", "o/r");
    try env.put("GH_TOKEN", "x");
    try env.put("RUNNER_BACKEND", "native");
    try env.put("RUNNER_NATIVE_STORE", "/nonexistent/store");
    const none = try config.Config.load(&env, &.{"runner"});
    try testing.expect((try Backend.configFor(arena, testing.io, &env, &none, true)).?.devices.none());
    try env.put("RUNNER_NATIVE_DEVICES", "kvm");
    var cfg = try config.Config.load(&env, &.{"runner"});
    const vouched = (try Backend.configFor(arena, testing.io, &env, &cfg, true)).?;
    try testing.expectEqual(want, vouched.devices.kvm.?);
    try testing.expect(vouched.devices.nvidia == null);
    try testing.expect((try Backend.configFor(arena, testing.io, &env, &cfg, false)).?.devices.none());
}

/// Asks the kernel for its KVM version and makes a virtual machine with one processor.
const kvm_test =
    \\python3 -B - <<'EOF'
    \\import fcntl, os
    \\k = os.open("/dev/kvm", os.O_RDWR | os.O_CLOEXEC)
    \\print("ran-kvm version", fcntl.ioctl(k, 0xAE00, 0))
    \\vm = fcntl.ioctl(k, 0xAE01, 0)
    \\cpu = fcntl.ioctl(vm, 0xAE41, 0)
    \\print("ran-kvm made a machine", vm > 2 and cpu > 2)
    \\EOF
;

test "native devices: a step makes a virtual machine with the real /dev/kvm, with no container and in one" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try Backend.testConfig(arena, &tmp);
    cfg.devices = try real(arena, .kvm);
    const said = [_][]const u8{ "ran-kvm version 12\n", "ran-kvm made a machine True\n" };
    var job = testJob(&.{testStep(kvm_test)});
    const bare = try run(arena, cfg, job, .{});
    try expectRan(bare);
    try expectLines(bare.text, &said);

    const img = try testregistry.testImage(arena, "test/img", "1", try imageLayers(arena), image_env, true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/img:1") }, .options = .{ .lit = "--device /dev/kvm" } };
    const contained = try run(arena, try imageConfig(arena, cfg), job, .{});
    try expectRan(contained);
    try expectLines(contained.text, &said);
}

/// By the driver's own API: a card's memory filled and read back, then a program for it compiled
/// from text and run, which takes the library the driver compiles with.
const cuda_test =
    \\python3 -B - <<'EOF'
    \\import ctypes as C, sys
    \\cu = C.CDLL("/usr/lib/TRIPLE/libcuda.so.1")
    \\def ok(name, *args):
    \\    rc = getattr(cu, name)(*args)
    \\    if rc: sys.exit("ran-%s failed: %d" % (name, rc))
    \\n = C.c_int(); dev = C.c_int(); ctx = C.c_void_p(); mem = C.c_uint64(); mod = C.c_void_p(); fn = C.c_void_p()
    \\ok("cuInit", 0); ok("cuDeviceGetCount", C.byref(n)); ok("cuDeviceGet", C.byref(dev), 0)
    \\ok("cuCtxCreate_v2", C.byref(ctx), 0, dev)
    \\ok("cuMemAlloc_v2", C.byref(mem), C.c_size_t(4096))
    \\ok("cuMemsetD32_v2", mem, C.c_uint(7), C.c_size_t(1024))
    \\out = (C.c_uint * 1024)()
    \\ok("cuMemcpyDtoH_v2", out, mem, C.c_size_t(4096))
    \\print("ran-cuda sum", sum(out), "cards", n.value)
    \\ptx = b""".version 7.0
    \\.target sm_50
    \\.address_size 64
    \\.visible .entry f(.param .u64 p) {
    \\  .reg .b64 %rd<2>;
    \\  .reg .b32 %r<2>;
    \\  ld.param.u64 %rd1, [p];
    \\  mov.u32 %r1, 4242;
    \\  st.global.u32 [%rd1], %r1;
    \\  ret;
    \\}
    \\\0"""
    \\ok("cuModuleLoadData", C.byref(mod), ptx); ok("cuModuleGetFunction", C.byref(fn), mod, b"f")
    \\arg = (C.c_void_p * 1)(C.cast(C.byref(mem), C.c_void_p))
    \\ok("cuLaunchKernel", fn, 1, 1, 1, 1, 1, 1, 0, None, arg, None); ok("cuCtxSynchronize")
    \\ok("cuMemcpyDtoH_v2", out, mem, C.c_size_t(4))
    \\print("ran-cuda kernel", out[0])
    \\EOF
;

test "native devices: a container job computes on a real NVIDIA GPU by the driver's library, and nvidia-smi names it" {
    try needRoot();
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var cfg = try imageConfig(arena, try Backend.testConfig(arena, &tmp));
    cfg.devices = try real(arena, .nvidia);
    const img = try testregistry.testImage(arena, "test/img", "1", try imageLayers(arena), image_env, true);
    var server: testregistry.Server = .{ .routes = img.routes };
    try server.start();
    defer server.stop();
    const script = try std.mem.replaceOwned(u8, arena, cuda_test, "TRIPLE", triple);
    var job = testJob(&.{ testStep(script), testStep("/usr/bin/nvidia-smi --query-gpu=driver_version --format=csv,noheader | sed 's/^/ran-smi /'") });
    job.container = .{ .name = "", .image = .{ .lit = try server.image(arena, "test/img:1") }, .options = .{ .lit = "--gpus all" } };
    const got = try run(arena, cfg, job, .{});
    try expectRan(got);
    const nv = cfg.devices.nvidia.?;
    try expectLines(got.text, &.{
        try std.fmt.allocPrint(arena, "ran-cuda sum 7168 cards {d}\n", .{nv.cards.len}),
        "ran-cuda kernel 4242\n",
        try std.fmt.allocPrint(arena, "ran-smi {s}\n", .{nv.version}),
    });
}
