//! `docker/setup-qemu-action`, answered from the host's binfmt handlers (docs/docker-api.md,
//! "QEMU's binfmt handlers").
//!
//! The action runs `docker run --rm --privileged tonistiigi/binfmt` three times: with `--version`,
//! with `--install <platforms>`, which registers QEMU's user-mode emulators in the kernel's
//! `binfmt_misc`, and with no arguments, whose JSON says which platforms the machine can run. A
//! privileged container is never given (`docker_containers.parseCreate`), and the registration is
//! the host's, not a job's: `binfmt_misc` is one table for the whole machine (or user namespace),
//! so one job's handlers would run every later job's foreign binaries, and its interpreter would
//! be whatever binary that job put there.
//!
//! So no container runs and nothing is registered. These three commands of that image are
//! answered from what the operator registered on the host (`/proc/sys/fs/binfmt_misc`, read
//! only): the version says what answers; the status lists the handlers there; an install succeeds
//! when the handlers it asks for are there already, and otherwise fails saying how the operator
//! registers them. Only a handler with the F (fix-binary) flag counts: the kernel opened its
//! interpreter when it was registered, so it runs in a job's sandbox, where the host's
//! `/usr/bin/qemu-*` is not. Any other command of the image (`--uninstall`, an entrypoint of its
//! own) is refused by name.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const docker_images = @import("docker_images.zig");

/// Where the kernel's handlers are, as the runner sees them.
pub const host_dir = "/proc/sys/fs/binfmt_misc";

/// Which of the image's commands a container of it is.
pub const Command = union(enum) {
    version,
    status,
    /// The platforms asked for, as given: `all`, or a comma-separated list.
    install: []const u8,
};

pub const Create = union(enum) {
    /// Not tonistiigi/binfmt: a container like any.
    other,
    /// The command, and the create's body without `Privileged`, for the create's every other
    /// option to be checked as any container's are.
    binfmt: struct { command: Command, body: []const u8 },
    /// Not served: why, for a 501.
    refused: []const u8,
};

/// Whether `ref` is `tonistiigi/binfmt` on Docker Hub (any tag or digest).
pub fn isBinfmtImage(ref: []const u8) bool {
    const name = ref[0 .. std.mem.indexOfScalar(u8, ref, '@') orelse ref.len];
    var buf: [400]u8 = undefined;
    const n = docker_images.normalize(&buf, name) catch return false;
    return std.mem.startsWith(u8, n, "tonistiigi/binfmt:");
}

/// What the create with `body` (its JSON) is.
pub fn classify(a: Allocator, body: []const u8) !Create {
    var v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        return .other;
    };
    if (v != .object) return .other;
    const image = if (v.object.get("Image")) |i| (if (i == .string) i.string else "") else "";
    if (!isBinfmtImage(image)) return .other;
    if (v.object.get("Entrypoint")) |ep| if (!emptyList(ep))
        return .{ .refused = "a tonistiigi/binfmt container with an entrypoint of its own: only its --version, " ++
            "--install and status are answered, from the host's binfmt handlers" };
    var words: std.ArrayList([]const u8) = .empty;
    if (v.object.get("Cmd")) |c| switch (c) {
        .null => {},
        .array => |l| for (l.items) |w| try words.append(a, if (w == .string) w.string else return .other),
        else => return .other,
    };
    const w = words.items;
    const command: Command = if (w.len == 0)
        .status
    else if (w.len == 1 and std.mem.eql(u8, w[0], "--version"))
        .version
    else if (w.len == 2 and std.mem.eql(u8, w[0], "--install") and w[1].len > 0)
        .{ .install = w[1] }
    else
        return .{ .refused = try std.fmt.allocPrint(a, "tonistiigi/binfmt {s}: a job does not change the host's " ++
            "binfmt handlers; only its --version, --install of handlers already there, and status are answered", .{
            try clean(a, try std.mem.join(a, " ", w)),
        }) };
    // Privileged is what the image needs to register; nothing is registered here, so it asks for
    // nothing. Any other option is the container's own check's.
    if (v.object.getPtr("HostConfig")) |hc| if (hc.* == .object) {
        _ = hc.object.orderedRemove("Privileged");
    };
    return .{ .binfmt = .{ .command = command, .body = try std.json.Stringify.valueAlloc(a, v, .{}) } };
}

/// A container of the image's answer: what it writes, and its exit code.
pub const Answer = struct { stdout: []const u8, stderr: []const u8, code: i32 };

/// One of QEMU's emulators: the platforms it runs, the handler `tonistiigi/binfmt` (and Debian's
/// and Ubuntu's `qemu-user-binfmt`) registers it as, and the names `--install` takes for it.
const Emulator = struct { platforms: []const []const u8, handler: []const u8, names: []const []const u8 };

const emulators = [_]Emulator{
    .{ .platforms = &.{"linux/amd64"}, .handler = "qemu-x86_64", .names = &.{ "amd64", "x86_64" } },
    .{ .platforms = &.{"linux/arm64"}, .handler = "qemu-aarch64", .names = &.{ "arm64", "aarch64" } },
    .{ .platforms = &.{ "linux/arm/v7", "linux/arm/v6" }, .handler = "qemu-arm", .names = &.{"arm"} },
    .{ .platforms = &.{"linux/riscv64"}, .handler = "qemu-riscv64", .names = &.{"riscv64"} },
    .{ .platforms = &.{"linux/ppc64le"}, .handler = "qemu-ppc64le", .names = &.{"ppc64le"} },
    .{ .platforms = &.{"linux/s390x"}, .handler = "qemu-s390x", .names = &.{"s390x"} },
    .{ .platforms = &.{"linux/386"}, .handler = "qemu-i386", .names = &.{ "386", "i386" } },
    .{ .platforms = &.{"linux/mips64le"}, .handler = "qemu-mips64el", .names = &.{ "mips64le", "mips64el" } },
    .{ .platforms = &.{"linux/mips64"}, .handler = "qemu-mips64", .names = &.{"mips64"} },
    .{ .platforms = &.{"linux/loong64"}, .handler = "qemu-loongarch64", .names = &.{ "loong64", "loongarch64" } },
};

fn own() []const u8 {
    return switch (builtin.cpu.arch) {
        .x86_64 => "amd64",
        .aarch64 => "arm64",
        else => @tagName(builtin.cpu.arch),
    };
}

/// What a handler file of `binfmt_misc` says: there and enabled, and with the F flag.
const Handler = enum {
    missing,
    disabled,
    not_fixed,
    usable,

    fn text(h: Handler) []const u8 {
        return switch (h) {
            .missing => "not registered",
            .disabled => "registered, disabled",
            .not_fixed => "registered without the F flag, so its interpreter is not found in a job's sandbox",
            .usable => "registered",
        };
    }
};

fn handlerOf(a: Allocator, dir: []const u8, name: []const u8) !Handler {
    const path = try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0);
    var buf: [4096]u8 = undefined;
    const text = readProc(path, &buf) orelse return .missing;
    var lines = std.mem.splitScalar(u8, text, '\n');
    if (!std.mem.eql(u8, lines.first(), "enabled")) return .disabled;
    while (lines.next()) |line| if (std.mem.startsWith(u8, line, "flags:")) {
        return if (std.mem.indexOfScalar(u8, line["flags:".len..], 'F') != null) .usable else .not_fixed;
    };
    return .not_fixed;
}

/// A file of `binfmt_misc` read to its end, as much of it as fits in `buf`; null when it cannot be
/// opened. procfs's files say they are empty (a size of 0), so it is read by `read` until it ends,
/// not by the size a reader of `std.Io` goes by (which reads nothing of them).
fn readProc(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    defer _ = linux.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const got = linux.read(fd, buf[n..].ptr, buf.len - n);
        if (linux.errno(got) == .INTR) continue;
        if (linux.errno(got) != .SUCCESS) return null;
        if (got == 0) break;
        n += got;
    }
    return buf[0..n];
}

const pre_register = "an operator registers them on the host once, with the F flag: " ++
    "`docker run --privileged --rm tonistiigi/binfmt --install all` as root, or Ubuntu's qemu-user-binfmt " ++
    "package (docs/docker-api.md, \"QEMU's binfmt handlers\")";

/// The answer to `command`, from the handlers in `dir` (`host_dir`).
pub fn answer(a: Allocator, dir: []const u8, command: Command) !Answer {
    switch (command) {
        .version => return .{
            .stdout = "binfmt/zig-runner: no container runs; the host's binfmt handlers (" ++ host_dir ++
                ") answer, and a job registers none\n",
            .stderr = "",
            .code = 0,
        },
        .status => return .{ .stdout = try statusJson(a, dir), .stderr = "", .code = 0 },
        .install => |asked| {
            var out: std.ArrayList(u8) = .empty;
            var missing: std.ArrayList(u8) = .empty;
            var foreign: usize = 0;
            const all = std.mem.eql(u8, asked, "all");
            for (emulators) |e| {
                const native = std.mem.eql(u8, e.names[0], own());
                if (!all and !askedFor(asked, e)) continue;
                if (native) {
                    if (!all) try out.print(a, "installing: {s} native: nothing to do\n", .{e.names[0]});
                    continue;
                }
                const h = try handlerOf(a, dir, e.handler);
                if (h == .usable) {
                    foreign += 1;
                    try out.print(a, "installing: {s} already registered on this host ({s}, flag F): OK\n", .{ e.names[0], e.handler });
                } else if (!all) {
                    try missing.print(a, "{s}{s} ({s})", .{ if (missing.items.len > 0) ", " else "", e.names[0], h.text() });
                }
            }
            if (!all) if (unknownName(asked)) |name| {
                return .{ .stdout = out.items, .stderr = try std.fmt.allocPrint(a, "zig-runner: tonistiigi/binfmt --install " ++
                    "{s}: no QEMU emulator is named {s}\n", .{ try clean(a, asked), try clean(a, name) }), .code = 1 };
            };
            if (all and foreign == 0) try missing.appendSlice(a, "any platform but this machine's own (none registered)");
            if (missing.items.len > 0) return .{
                .stdout = out.items,
                .stderr = try std.fmt.allocPrint(a, "zig-runner: QEMU's binfmt handlers are not on this host for {s}, and " ++
                    "a job does not register them (docker run --privileged): " ++ pre_register ++ "\n", .{missing.items}),
                .code = 1,
            };
            try out.appendSlice(a, try statusJson(a, dir));
            return .{ .stdout = out.items, .stderr = "", .code = 0 };
        },
    }
}

fn askedFor(asked: []const u8, e: Emulator) bool {
    var it = std.mem.tokenizeScalar(u8, asked, ',');
    while (it.next()) |raw| {
        const name = bareName(raw);
        for (e.names) |n| if (std.mem.eql(u8, n, name)) return true;
        if (std.mem.eql(u8, name, e.handler)) return true;
    }
    return false;
}

/// A platform as `--install` takes it: `arm64`, `linux/arm64`, `linux/arm/v7`, `qemu-aarch64`.
fn bareName(raw: []const u8) []const u8 {
    const t = std.mem.trim(u8, raw, " ");
    const no_os = if (std.mem.startsWith(u8, t, "linux/")) t["linux/".len..] else t;
    return no_os[0 .. std.mem.indexOfScalar(u8, no_os, '/') orelse no_os.len];
}

fn unknownName(asked: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, asked, ',');
    outer: while (it.next()) |raw| {
        const name = bareName(raw);
        for (emulators) |e| {
            for (e.names) |n| if (std.mem.eql(u8, n, name)) continue :outer;
            if (std.mem.eql(u8, name, e.handler)) continue :outer;
        }
        return raw;
    }
    return null;
}

/// The image's status, as it prints it: the platforms this machine runs (its own, and each
/// usable handler's), and the emulators registered.
fn statusJson(a: Allocator, dir: []const u8) ![]const u8 {
    var supported: std.ArrayList([]const u8) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    try supported.append(a, try std.fmt.allocPrint(a, "linux/{s}", .{own()}));
    for (emulators) |e| {
        if (std.mem.eql(u8, e.names[0], own())) continue;
        if (try handlerOf(a, dir, e.handler) != .usable) continue;
        try supported.appendSlice(a, e.platforms);
        try names.append(a, e.handler);
    }
    const text = try std.json.Stringify.valueAlloc(a, .{ .supported = supported.items, .emulators = names.items }, .{});
    return std.fmt.allocPrint(a, "{s}\n", .{text});
}

fn emptyList(v: std.json.Value) bool {
    return switch (v) {
        .null => true,
        .array => |l| l.items.len == 0,
        .string => |s| s.len == 0,
        else => false,
    };
}

/// A name of the client's, printable and short, for a message.
fn clean(a: Allocator, text: []const u8) ![]const u8 {
    const out = try a.dupe(u8, text[0..@min(text.len, 120)]);
    for (out) |*ch| if (ch.* < 0x20 or ch.* >= 0x7f) {
        ch.* = '?';
    };
    return out;
}

// --- tests ---

const testing = std.testing;

/// The create `docker run --rm --privileged tonistiigi/binfmt <args>` sends, its other options
/// at the CLI's zero values.
fn cliCreate(a: Allocator, image: []const u8, cmd: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"Image\":\"{s}\",\"Cmd\":{s},\"Entrypoint\":null,\"AttachStdout\":true," ++
        "\"HostConfig\":{{\"AutoRemove\":true,\"Privileged\":true,\"Binds\":null}}}}", .{ image, cmd });
}

test "binfmt: setup-qemu's three commands of tonistiigi/binfmt are recognised, Privileged dropped; anything else is refused or is another container" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { image: []const u8, cmd: []const u8, want: std.meta.Tag(Command) }{
        .{ .image = "docker.io/tonistiigi/binfmt:latest", .cmd = "[\"--version\"]", .want = .version },
        .{ .image = "tonistiigi/binfmt", .cmd = "null", .want = .status },
        .{ .image = "tonistiigi/binfmt:qemu-v9.2.2", .cmd = "[]", .want = .status },
        .{ .image = "tonistiigi/binfmt@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", .cmd = "[\"--install\",\"all\"]", .want = .install },
    }) |c| {
        const got = try classify(a, try cliCreate(a, c.image, c.cmd));
        try testing.expectEqual(c.want, std.meta.activeTag(got.binfmt.command));
        try testing.expect(std.mem.indexOf(u8, got.binfmt.body, "Privileged") == null);
        try testing.expect(std.mem.indexOf(u8, got.binfmt.body, "\"AutoRemove\":true") != null);
    }
    const uninstall = try classify(a, try cliCreate(a, "tonistiigi/binfmt", "[\"--uninstall\",\"qemu-*\"]"));
    try testing.expect(std.mem.indexOf(u8, uninstall.refused, "--uninstall qemu-*: a job does not change") != null);
    const ep = try classify(a, "{\"Image\":\"tonistiigi/binfmt\",\"Entrypoint\":[\"/bin/sh\"]}");
    try testing.expect(ep == .refused);
    for ([_][]const u8{ "multiarch/qemu-user-static", "example.com/tonistiigi/binfmt", "tonistiigi/binfmtx", "alpine" }) |image|
        try testing.expect(try classify(a, try cliCreate(a, image, "[]")) == .other);
}

/// A `binfmt_misc` directory of handlers, as the kernel shows them.
fn fakeHandlers(dir: std.Io.Dir, handlers: []const struct { name: []const u8, text: []const u8 }) !void {
    for (handlers) |h| try dir.writeFile(testing.io, .{ .sub_path = h.name, .data = h.text });
}

const fixed = "enabled\ninterpreter /usr/bin/qemu-x\nflags: POCF\noffset 0\nmagic 7f454c46\n";

test "binfmt: an install succeeds only for handlers the host has, with the F flag; otherwise it says how to pre-register them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const foreign = if (builtin.cpu.arch == .x86_64) "arm64" else "amd64";
    const foreign_handler = if (builtin.cpu.arch == .x86_64) "qemu-aarch64" else "qemu-x86_64";
    const foreign_platform = if (builtin.cpu.arch == .x86_64) "linux/arm64" else "linux/amd64";

    // None registered: every install fails, and says what to do; the status is this machine's own.
    const none = try answer(a, dir, .{ .install = "all" });
    try testing.expectEqual(@as(i32, 1), none.code);
    try testing.expect(std.mem.indexOf(u8, none.stderr, "docker run --privileged --rm tonistiigi/binfmt --install all") != null);
    // setup-qemu shows the last line of stderr: the whole message is one line.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, none.stderr, "\n"));
    const own_status = try answer(a, dir, .status);
    try testing.expectEqualStrings("{\"supported\":[\"linux/" ++ comptime own() ++ "\"],\"emulators\":[]}\n", own_status.stdout);

    // One handler with F, one without, one disabled.
    try fakeHandlers(tmp.dir, &.{
        .{ .name = "status", .text = "enabled\n" },
        .{ .name = "register", .text = "" },
        .{ .name = foreign_handler, .text = fixed },
        .{ .name = "qemu-riscv64", .text = "enabled\ninterpreter /usr/bin/qemu-riscv64\nflags: \noffset 0\n" },
        .{ .name = "qemu-s390x", .text = "disabled\ninterpreter /usr/bin/qemu-s390x\nflags: F\n" },
    });
    const all = try answer(a, dir, .{ .install = "all" });
    try testing.expectEqual(@as(i32, 0), all.code);
    try testing.expect(std.mem.indexOf(u8, all.stdout, "installing: " ++ foreign ++ " already registered") != null);
    try testing.expect(std.mem.endsWith(u8, all.stdout, "{\"supported\":[\"linux/" ++ comptime own() ++ "\",\"" ++
        foreign_platform ++ "\"],\"emulators\":[\"" ++ foreign_handler ++ "\"]}\n"));
    const named = try answer(a, dir, .{ .install = "linux/" ++ foreign ++ "," ++ comptime own() });
    try testing.expectEqual(@as(i32, 0), named.code);
    try testing.expect(std.mem.indexOf(u8, named.stdout, comptime own() ++ " native") != null);
    const without_f = try answer(a, dir, .{ .install = foreign ++ ",riscv64,s390x" });
    try testing.expectEqual(@as(i32, 1), without_f.code);
    try testing.expect(std.mem.indexOf(u8, without_f.stderr, "riscv64 (registered without the F flag") != null);
    try testing.expect(std.mem.indexOf(u8, without_f.stderr, "s390x (registered, disabled)") != null);
    try testing.expect(std.mem.indexOf(u8, without_f.stderr, foreign ++ " (") == null);
    const unknown = try answer(a, dir, .{ .install = foreign ++ ",vax" });
    try testing.expectEqual(@as(i32, 1), unknown.code);
    try testing.expect(std.mem.indexOf(u8, unknown.stderr, "no QEMU emulator is named vax") != null);
    const version = try answer(a, dir, .version);
    try testing.expect(std.mem.startsWith(u8, version.stdout, "binfmt/zig-runner"));
}
