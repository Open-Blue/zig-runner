//! `zig-runner setup --vm`: the runner in an Incus virtual machine of its own. The host's part is
//! here: it makes the machine from Ubuntu's own cloud image, copies this program in, and runs the
//! plain `setup` there, which is the rest. The machine stays on and starts with the host.
//!
//! The token is asked for first, and goes in on standard input, never on a command line. A machine
//! whose `setup` registered nothing is deleted again.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Exit = @import("loop.zig").Exit;
const net = @import("native/net.zig");
const setup = @import("setup_cmd.zig");

const image_version = "26.04";
const image_alias = "zig-runner-ubuntu-" ++ image_version;
const image_url = "https://cloud-images.ubuntu.com/releases/" ++ image_version ++ "/release/";
const image_base = "ubuntu-" ++ image_version ++ "-server-cloudimg-" ++ switch (builtin.cpu.arch) {
    .aarch64 => "arm64",
    else => "amd64",
};
const image_files = [_][]const u8{ image_base ++ "-lxd.tar.xz", image_base ++ ".img" };

const disk_gib = 60;
/// What the host keeps for itself when memory is counted.
const host_mib = 2048;
const gib = 1024;

const qemu_packages = switch (builtin.cpu.arch) {
    .aarch64 => "qemu-system-arm qemu-efi-aarch64",
    else => "qemu-system-x86 ovmf",
};

/// The machine's name in Incus for the runner `name`: letters, digits and dashes alone.
fn machineName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const text = try std.fmt.allocPrint(arena, "zig-runner-{s}", .{name});
    for (text) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '-';
    };
    return std.mem.trimEnd(u8, text, "-");
}

/// An Incus size (`8GiB`, `8GB`, `512MiB`, `50%` of `total_mib`) in MiB, or null when it is none.
fn sizeMib(text: []const u8, total_mib: u64) ?u64 {
    const mib = 1 << 20;
    const units = [_]struct { []const u8, u64 }{
        .{ "TiB", 1 << 40 },             .{ "GiB", 1 << 30 }, .{ "MiB", mib },
        .{ "TB", 1e12 },                 .{ "GB", 1e9 },      .{ "MB", 1e6 },
        .{ "%", total_mib * mib / 100 },
    };
    for (units) |u| if (std.mem.endsWith(u8, text, u[0])) {
        const n = std.fmt.parseInt(u32, text[0 .. text.len - u[0].len], 10) catch return null;
        return (std.math.mul(u64, n, u[1]) catch return null) / mib;
    };
    return null;
}

const Instance = struct {
    name: []const u8,
    status: []const u8 = "",
    type: []const u8 = "",
    expanded_config: std.json.ArrayHashMap([]const u8) = .{},
};

/// The memory promised to the instances that run or start with the host, in MiB.
fn promisedMib(instances: []const Instance, total_mib: u64) u64 {
    var sum: u64 = 0;
    for (instances) |i| {
        const config = i.expanded_config.map;
        const on = std.ascii.eqlIgnoreCase(i.status, "Running") or std.mem.eql(u8, config.get("boot.autostart") orelse "", "true");
        if (!on) continue;
        // A virtual machine with no limit has Incus's default, 1 GiB; a container has none.
        const limit = config.get("limits.memory") orelse if (std.mem.eql(u8, i.type, "virtual-machine")) "1GiB" else continue;
        sum += sizeMib(limit, total_mib) orelse 0;
    }
    return sum;
}

/// The memory a new machine has unless it is told: 8 GiB, or half of a smaller host.
fn defaultMemoryMib(total_mib: u64) u64 {
    return @min(8 * gib, total_mib / 2 / gib * gib);
}

/// The lines of `sums` (a `SHA256SUMS`) for `image_files`, or null when one is not there.
fn sumsOf(arena: Allocator, sums: []const u8) Allocator.Error!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (image_files) |file| {
        var lines = std.mem.tokenizeScalar(u8, sums, '\n');
        while (lines.next()) |l| {
            var words = std.mem.tokenizeAny(u8, l, " *");
            const sum = words.next() orelse continue;
            if (sum.len == 64 and std.mem.eql(u8, words.rest(), file)) {
                try out.print(arena, "{s}  {s}\n", .{ sum, file });
                break;
            }
        } else return null;
    }
    return out.items;
}

/// The runner's name in the inner `setup`'s last words.
fn registeredIn(said: []const u8) ?[]const u8 {
    const before = "Done: runner ";
    const at = (std.mem.indexOf(u8, said, before) orelse return null) + before.len;
    const end = std.mem.indexOfScalarPos(u8, said, at, ' ') orelse return null;
    return said[at..end];
}

/// What `setup` said in the machine from its last check on: before it are the questions `--firewall`
/// answered.
fn lastCheck(said: []const u8) []const u8 {
    return std.mem.trimEnd(u8, said[std.mem.lastIndexOf(u8, said, "Checking this machine...") orelse 0 ..], "\n");
}

const Host = struct {
    s: setup.Setup,

    const Ran = struct { ok: bool, out: []const u8, err: []const u8 };

    fn run(h: Host, argv: []const []const u8) !Ran {
        const r = std.process.run(h.s.arena, h.s.io, .{ .argv = argv, .stdout_limit = .limited(16 << 20), .stderr_limit = .limited(1 << 20) }) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => return .{ .ok = false, .out = "", .err = @errorName(e) },
        };
        return .{ .ok = r.term == .exited and r.term.exited == 0, .out = r.stdout, .err = std.mem.trim(u8, r.stderr, " \r\n") };
    }

    /// Incus's API at `path`, or null when it does not answer or not as `T`.
    fn query(h: Host, comptime T: type, path: []const u8) !?T {
        const r = try h.run(&.{ "incus", "query", path });
        if (!r.ok) return null;
        return std.json.parseFromSliceLeaky(T, h.s.arena, r.out, .{ .ignore_unknown_fields = true }) catch |e|
            if (e == error.OutOfMemory) error.OutOfMemory else null;
    }

    /// The rule an earlier `setup` added here, brought up to date when it does not let Incus through.
    fn openFirewall(h: Host) !bool {
        const s = h.s;
        const now = Io.Dir.cwd().readFileAlloc(s.io, setup.firewall_path, s.arena, .limited(64 << 10)) catch |e|
            return e == error.FileNotFound;
        if (std.mem.indexOf(u8, now, "incusbr0") != null) return true;
        try s.say("Letting Incus's network through the firewall rule setup added before...", .{});
        try Io.Dir.cwd().deleteFile(s.io, setup.firewall_path);
        try s.write(setup.firewall_path, setup.firewall_unit, .fromMode(0o644));
        return s.runs(&.{ "systemctl", "daemon-reload" }) and s.runs(&.{ "systemctl", "restart", "zig-runner-firewall.service" });
    }

    /// Ubuntu's image in Incus's store: downloaded once, and checked against Ubuntu's own sums.
    /// Why not, or null.
    fn fetchImage(h: Host) !?[]const u8 {
        const s = h.s;
        if ((try h.run(&.{ "incus", "image", "info", image_alias })).ok) return null;
        try s.say("Downloading Ubuntu {s} (about 800 MB, this once)...", .{image_version});
        var suffix: [4]u8 = undefined;
        s.io.random(&suffix);
        const dir = try std.fmt.allocPrint(s.arena, "/var/tmp/zig-runner-image-{x}", .{suffix});
        try Io.Dir.cwd().createDir(s.io, dir, .fromMode(0o700));
        defer Io.Dir.cwd().deleteTree(s.io, dir) catch |e| std.log.debug("setup: {s} not removed: {t}", .{ dir, e });

        const sums = try h.run(&.{ "curl", "-fsSL", "--retry", "3", image_url ++ "SHA256SUMS" });
        if (!sums.ok) return sums.err;
        try s.write(try std.fs.path.join(s.arena, &.{ dir, "sums" }), try sumsOf(s.arena, sums.out) orelse
            return "Ubuntu's SHA256SUMS does not name the image", .fromMode(0o600));
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(s.arena, &.{ "curl", "-fsSL", "--retry", "3", "--parallel", "--output-dir", dir });
        for (image_files) |f| try argv.appendSlice(s.arena, &.{ "-o", f, try std.fmt.allocPrint(s.arena, "{s}{s}", .{ image_url, f }) });
        const got = try h.run(argv.items);
        if (!got.ok) return got.err;
        const check = try h.run(&.{ "sh", "-c", "cd \"$1\" && sha256sum --check --strict sums", "sh", dir });
        if (!check.ok) return try std.fmt.allocPrint(s.arena, "the download is not what Ubuntu published: {s}", .{check.err});
        const import = try h.run(&.{
            "incus",                                                  "image",
            "import",                                                 try std.fs.path.join(s.arena, &.{ dir, image_files[0] }),
            try std.fs.path.join(s.arena, &.{ dir, image_files[1] }), "--alias",
            image_alias,
        });
        return if (import.ok) null else import.err;
    }

    /// Whether `argv` succeeds in the machine within `seconds`.
    fn waitFor(h: Host, machine: []const u8, seconds: usize, argv: []const []const u8) !bool {
        const full = try std.mem.concat(h.s.arena, []const u8, &.{ &.{ "incus", "exec", machine, "--" }, argv });
        const start = Io.Clock.awake.now(h.s.io);
        while (true) {
            if ((try h.run(full)).ok) return true;
            if (start.durationTo(Io.Clock.awake.now(h.s.io)).toSeconds() >= seconds) return false;
            try h.s.io.sleep(.fromSeconds(2), .awake);
        }
    }

    /// `setup` in the machine, the token on its standard input: its exit code and what it said.
    fn inner(h: Host, machine: []const u8, o: setup.Options, name: []const u8, token: []const u8) !struct { code: u8, said: []const u8 } {
        const s = h.s;
        var child = try std.process.spawn(s.io, .{
            .argv = &.{
                "incus",                                                      "exec",
                machine,                                                      "--",
                "/root/zig-runner",                                           "setup",
                "--firewall",                                                 "--token=-",
                try std.fmt.allocPrint(s.arena, "--url={s}", .{o.url}),       try std.fmt.allocPrint(s.arena, "--name={s}", .{name}),
                try std.fmt.allocPrint(s.arena, "--labels={s}", .{o.labels}),
            },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        defer child.kill(s.io);
        try child.stdin.?.writeStreamingAll(s.io, try std.fmt.allocPrint(s.arena, "{s}\n", .{token}));
        child.stdin.?.close(s.io);
        child.stdin = null;
        var buf: [4096]u8 = undefined;
        var r = child.stdout.?.readerStreaming(s.io, &buf);
        const said = try r.interface.allocRemaining(s.arena, .limited(1 << 20));
        const term = try child.wait(s.io);
        return .{ .code = if (term == .exited) term.exited else @backingInt(Exit.internal), .said = said };
    }

    fn has(h: Host, machine: []const u8) !bool {
        return (try h.run(&.{ "incus", "config", "show", machine })).ok;
    }

    fn delete(h: Host, machine: []const u8) !void {
        const r = try h.run(&.{ "incus", "delete", "--force", machine });
        if (!r.ok) try h.s.say("The machine is still there: sudo incus delete --force {s} ({s})", .{ machine, r.err });
    }
};

const Profile = struct { devices: std.json.ArrayHashMap(std.json.ArrayHashMap([]const u8)) = .{} };
const Resources = struct { space: struct { used: u64 = 0, total: u64 = 0 } = .{} };

pub fn main(s: setup.Setup, o: setup.Options, target: setup.Target, sudo_user: ?[]const u8) !u8 {
    const arena = s.arena;
    const h: Host = .{ .s = s };
    if (!s.exists("/dev/kvm")) return s.stop(.native, "this machine cannot run virtual machines (there is no /dev/kvm): turn on " ++
        "virtualization in its firmware, or leave --vm out", .{});
    if (!s.runs(&.{ "curl", "--version" })) return s.stop(.native, "curl is missing: install it (sudo apt install curl)", .{});
    const profile = try h.query(Profile, "/1.0/profiles/default") orelse return s.stop(.native, "Incus is not set up here. On Ubuntu:\n" ++
        "  sudo apt install incus " ++ qemu_packages ++ "\n  sudo incus admin init --minimal\nThen run this again", .{});
    const root = profile.devices.map.get("root");
    if (root == null or profile.devices.map.get("eth0") == null) return s.stop(.native, "Incus's default profile has no disk or no " ++
        "network. A new Incus gets both from: sudo incus admin init --minimal", .{});

    const meminfo = net.readProc(arena, s.io, "/proc/meminfo") orelse "";
    const total = setup.memTotalMib(meminfo) orelse return s.stop(.native, "this machine's memory could not be read", .{});
    const cpus = if (o.cpus.len > 0) o.cpus else try std.fmt.allocPrint(arena, "{d}", .{@min(4, std.Thread.getCpuCount() catch 1)});
    const memory = if (o.memory.len > 0)
        sizeMib(o.memory, total) orelse return s.stop(.config, "--memory takes a size such as 8GiB", .{})
    else
        defaultMemoryMib(total);
    if ((std.fmt.parseInt(u16, cpus, 10) catch 0) == 0) return s.stop(.config, "--cpus takes a number", .{});
    const instances = try h.query([]const Instance, "/1.0/instances?recursion=1&all-projects=true") orelse
        return s.stop(.native, "Incus does not list its machines", .{});
    const promised = promisedMib(instances, total);
    if (promised + memory + host_mib > total) {
        try s.say("{s}: {d} MiB for the new virtual machine, {d} MiB for those Incus runs already and {d} MiB for this machine itself are more than its {d} MiB.", .{
            if (o.overcommit) "Warning" else "Too little memory", memory, promised, host_mib, total,
        });
        if (!o.overcommit) return s.stop(.native, "give it less with --memory, or accept this with --overcommit", .{});
    }
    if (root.?.map.get("pool")) |pool| if (try h.query(Resources, try std.fmt.allocPrint(arena, "/1.0/storage-pools/{s}/resources", .{pool}))) |r| {
        const free = (r.space.total -| r.space.used) >> 30;
        if (r.space.total > 0 and free < disk_gib) {
            try s.say("{s}: the machine's disk may grow to {d} GiB, and Incus's storage has {d} GiB free.", .{
                if (o.overcommit) "Warning" else "Too little disk", disk_gib, free,
            });
            if (!o.overcommit) return s.stop(.native, "free some, or accept this with --overcommit", .{});
        }
    };

    var name = o.name;
    var machine = try machineName(arena, name);
    if (name.len > 0) {
        if (try h.has(machine)) return s.stop(.config, "there is a machine named {s} already. Choose another --name, or leave it out", .{machine});
    } else for (1..1000) |n| {
        name = try setup.nameFor(arena, target.named, n);
        machine = try machineName(arena, name);
        if (setup.validName(name) and !try h.has(machine)) break;
    } else return s.stop(.config, "no free name for the runner: give one with --name", .{});

    const token = if (o.token.len > 0) o.token else try s.findToken(target, sudo_user) orelse return s.stop(.config, "no token was given", .{});
    if (!setup.validToken(token)) return s.stop(.config, "that is not a token", .{});

    if (!try h.openFirewall()) return s.stop(.native, "the firewall rule an earlier setup added blocks virtual machines, and could " ++
        "not be updated: systemctl status zig-runner-firewall says why", .{});
    if (try h.fetchImage()) |why| return s.stop(.native, "Ubuntu's image could not be had: {s}", .{why});
    try s.say("Making the virtual machine {s} ({s} CPUs, {d} MiB)...", .{ machine, cpus, memory });
    const made = try h.run(&.{
        "incus",                                                          "init",
        image_alias,                                                      machine,
        "--vm",                                                           "-c",
        try std.fmt.allocPrint(arena, "limits.cpu={s}", .{cpus}),         "-c",
        try std.fmt.allocPrint(arena, "limits.memory={d}MiB", .{memory}), "-c",
        "boot.autostart=true",                                            "-d",
        std.fmt.comptimePrint("root,size={d}GiB", .{disk_gib}),
    });
    if (!made.ok) return s.stop(.native, "Incus did not make it: {s}", .{made.err});
    var keep = false;
    defer if (!keep) h.delete(machine) catch |e| std.log.debug("setup: {s} not deleted: {t}", .{ machine, e });
    const started = try h.run(&.{ "incus", "start", machine });
    if (!started.ok) return s.stop(.native, "it did not start: {s}", .{started.err});
    if (!try h.waitFor(machine, 180, &.{"true"})) return s.stop(.native, "it started, and did not answer in 3 minutes", .{});
    // Ubuntu grows the disk in its first boot, and setup's check measures it.
    if (!try h.waitFor(machine, 180, &.{ "sh", "-c", "cloud-init status | grep -q 'status: done'" }))
        return s.stop(.native, "its first boot did not finish in 3 minutes", .{});
    if (!try h.waitFor(machine, 60, &.{ "curl", "-sS", "-o", "/dev/null", "--max-time", "5", try origin(arena, o.url) }))
        return s.stop(.native, "it cannot reach {s}. A firewall on this machine often blocks Incus's network. With ufw:\n" ++
            "  sudo ufw allow in on incusbr0\n  sudo ufw route allow in on incusbr0\n  sudo ufw route allow out on incusbr0\n" ++
            "With Docker, see docs/running.md, \"In a virtual machine\"", .{try origin(arena, o.url)});

    try s.say("Setting up the runner in it...", .{});
    const self = try std.process.executablePathAlloc(s.io, arena);
    const pushed = try h.run(&.{ "incus", "file", "push", "--mode=0755", self, try std.fmt.allocPrint(arena, "{s}/root/zig-runner", .{machine}) });
    if (!pushed.ok) return s.stop(.native, "this program could not be copied into it: {s}", .{pushed.err});
    const r = try h.inner(machine, o, name, token);
    // Registered, though its service did not start: kept, for its log.
    keep = r.code == @backingInt(Exit.done) or r.code == @backingInt(Exit.internal);
    if (r.code != @backingInt(Exit.done)) {
        try s.say("{s}", .{lastCheck(r.said)});
        if (keep) try s.say("That is in the virtual machine: sudo incus exec {s} -- bash", .{machine});
        return r.code;
    }
    _ = try h.run(&.{ "incus", "exec", machine, "--", "rm", "/root/zig-runner" });
    try s.say(
        \\
        \\Done: runner {[runner]s} is registered and running in the virtual machine {[machine]s}.
        \\  It runs jobs with:  runs-on: [{[labels]s}]
        \\  It takes jobs from: main and tags starting with v. Any other job, pull requests too, fails.
        \\  Log:                sudo incus exec {[machine]s} -- journalctl -u zig-runner@{[name]s} -f
        \\  A shell in it:      sudo incus exec {[machine]s} -- bash
        \\  Delete it:          sudo incus delete --force {[machine]s}, then remove the runner on its page
        \\Run setup --vm again to add another.
    , .{ .runner = registeredIn(r.said) orelse name, .machine = machine, .labels = o.labels, .name = name });
    return @backingInt(Exit.done);
}

/// `https://host` of a page.
fn origin(arena: Allocator, url: []const u8) Allocator.Error![]const u8 {
    const host = (std.mem.indexOf(u8, url, "://") orelse return url) + 3;
    return arena.dupe(u8, url[0 .. std.mem.indexOfScalarPos(u8, url, host, '/') orelse url.len]);
}

const testing = std.testing;

test "a runner's machine has a name Incus takes" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    try testing.expectEqualStrings("zig-runner-test-repo-2", try machineName(arena, "test-repo-2"));
    try testing.expectEqualStrings("zig-runner-a-b-js", try machineName(arena, "a_b.js"));
    try testing.expectEqualStrings("zig-runner-x", try machineName(arena, "x_"));
    try testing.expectEqualStrings("https://github.com", try origin(arena, "https://github.com/o/r"));
    try testing.expectEqualStrings("http://10.0.0.2:3000", try origin(arena, "http://10.0.0.2:3000"));
}

test "Incus's sizes, and the memory its machines are promised" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const cases = [_]struct { []const u8, ?u64 }{
        .{ "8GiB", 8192 }, .{ "512MiB", 512 }, .{ "8GB", 7629 }, .{ "1TiB", 1 << 20 }, .{ "1TB", 953674 }, .{ "4294967295TiB", null }, .{ "50%", 8000 }, .{ "8", null }, .{ "GiB", null }, .{ "-1GiB", null },
    };
    for (cases) |c| try testing.expectEqual(c[1], sizeMib(c[0], 16000));
    try testing.expectEqual(8192, defaultMemoryMib(32000));
    try testing.expectEqual(3072, defaultMemoryMib(7900));

    const list = try std.json.parseFromSliceLeaky([]const Instance, a.allocator(),
        \\[{"name":"on","status":"Running","type":"virtual-machine","expanded_config":{"limits.memory":"6GiB"},"more":1},
        \\ {"name":"sleeps","status":"Stopped","type":"virtual-machine","expanded_config":{"limits.memory":"10GiB","boot.autostart":"false"}},
        \\ {"name":"boots","status":"Stopped","type":"virtual-machine","expanded_config":{"limits.memory":"4GiB","boot.autostart":"true"}},
        \\ {"name":"unset","status":"Running","type":"virtual-machine","expanded_config":{}},
        \\ {"name":"container","status":"Running","type":"container","expanded_config":{}}]
    , .{ .ignore_unknown_fields = true });
    try testing.expectEqual((6 + 4 + 1) * gib, promisedMib(list, 32000));
}

test "the image is checked against both of its sums, or not used" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const sum: [64]u8 = @splat('a');
    const line = "{s} *{s}\n";
    const other = try std.fmt.allocPrint(a.allocator(), line, .{ sum, "ubuntu-26.04-server-cloudimg-riscv64.img" });
    const one = try std.fmt.allocPrint(a.allocator(), "{s}" ++ line, .{ other, sum, image_files[0] });
    const both = try std.fmt.allocPrint(a.allocator(), "{s}" ++ line, .{ one, sum, image_files[1] });
    try testing.expectEqual(null, try sumsOf(a.allocator(), one));
    const got = (try sumsOf(a.allocator(), both)).?;
    try testing.expectEqual(2, std.mem.count(u8, got, "\n"));
    try testing.expect(std.mem.indexOf(u8, got, "riscv64") == null);
}

test "the runner's name is read from what setup says in the machine" {
    try testing.expectEqualStrings("vm-r-0a", registeredIn("Checking...\n\nDone: runner vm-r-0a is registered and\n").?);
    try testing.expectEqual(null, registeredIn("Not set up: no\n"));
    try testing.expectEqualStrings("Checking this machine...\n  ready\n\nNot set up: no", lastCheck("Checking this machine...\n  a rule\nChecking this machine...\n  ready\n\nNot set up: no\n"));
    try testing.expectEqualStrings("Not set up: no", lastCheck("Not set up: no\n"));
}
