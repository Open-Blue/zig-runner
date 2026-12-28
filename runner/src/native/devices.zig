//! The host's devices a job may have (docs/native-backend.md, "Devices"): `/dev/kvm` and NVIDIA
//! GPUs, and nothing else of the host's `/dev`.
//!
//! Off by default. The operator allows them by kind with `RUNNER_NATIVE_DEVICES` (`kvm`, `nvidia`,
//! comma-separated), and only a root runner's jobs that the runner vouches for get one. A job
//! container asks as Docker's users do (`options: --device /dev/kvm`, `--gpus all`), and so does a
//! `docker run` in a step (`docker_containers.zig`); a job with no `container:` has every allowed
//! device, as a step on GitHub's machines has the machine's.
//!
//! Each kind is looked for when the runner starts (`detect`: a kind that is not there is the
//! operator's to fix, and the runner refuses to start) and again for each job (`present`), which a
//! driver updated since, or a card that is gone, closes for the job.
//!
//! The sandbox makes nodes of its own for them (`sandbox.stageNodes`), of the numbers found here,
//! so the host's nodes keep their owners and modes. A GPU's user libraries must be the kernel
//! module's exact version, so they are the host's, bound read-only: the ones libnvidia-container
//! calls `compute` and `utility`, by the names programs load them by, and `nvidia-smi`.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const Allocator = std.mem.Allocator;

/// The operator's setting, named in every refusal.
pub const setting = "RUNNER_NATIVE_DEVICES";

pub const Kind = enum { kvm, nvidia };

/// A character device, at `/dev/<name>` in the job.
pub const Node = struct { name: []const u8, major: u32, minor: u32 };

/// A file of the host's NVIDIA driver, as the job sees it.
pub const File = struct {
    /// Canonical: every symlink resolved.
    host: []const u8,
    /// A library's name (`libcuda.so.1`), bound into the image's own library directory
    /// (`sandbox.libraryDir`), or a program's absolute path.
    at: []const u8,
};

const Nvidia = struct {
    version: []const u8,
    /// What every GPU needs: `nvidiactl` and `nvidia-uvm`.
    control: []const Node,
    /// The cards, in nvidia-smi's order (their PCI addresses'), which `device=0` counts in.
    cards: []const Node,
    files: []const File,
};

/// What of the setting this machine has.
pub const Allowed = struct {
    kvm: ?Node = null,
    nvidia: ?Nvidia = null,

    pub fn none(a: Allowed) bool {
        return a.kvm == null and a.nvidia == null;
    }
};

/// What a job, or a container of its, asked for.
pub const Ask = struct {
    kvm: bool = false,
    gpus: Gpus = .none,

    const Gpus = union(enum) {
        none,
        all,
        /// `--gpus 2`: the first two.
        count: u32,
        /// `--gpus device=0,2`: a bit for each index.
        cards: u64,
    };

    pub fn any(a: Ask) bool {
        return a.kvm or a.gpus != .none;
    }
};

/// What a sandbox is given.
pub const Given = struct {
    nodes: []const Node = &.{},
    files: []const File = &.{},

    pub fn any(g: Given) bool {
        return g.nodes.len > 0;
    }

    /// The nodes' names, for "Set up job".
    pub fn names(g: Given, arena: Allocator) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (g.nodes, 0..) |n, i| try out.print(arena, "{s}/dev/{s}", .{ if (i == 0) "" else ", ", n.name });
        return out.items;
    }
};

/// Why an entry of the setting was refused.
pub const Refusal = struct {
    entry: []const u8 = "",
    why: []const u8 = "",
    /// The machine lacks it, which may pass (a driver that loads after the runner at boot); else
    /// the setting is wrong.
    may_pass: bool = false,
};

pub const Error = error{ Refused, OutOfMemory, Canceled };

/// The kinds `raw` (the setting's value) names, each found on this machine; on `error.Refused`,
/// `refusal` says which is not and why. `root` is "" (a test's: a directory that stands for `/`).
pub fn detect(arena: Allocator, io: std.Io, root: []const u8, raw: []const u8, refusal: *Refusal) Error!Allowed {
    var out: Allowed = .{};
    var it = std.mem.tokenizeAny(u8, raw, ", \t");
    while (it.next()) |entry| {
        refusal.entry = entry;
        const kind = std.meta.stringToEnum(Kind, entry) orelse
            return refuse(refusal, "is not a device jobs can be given (kvm, nvidia)");
        refusal.may_pass = true;
        try find(arena, io, root, kind, &out, refusal);
    }
    return out;
}

/// Why the runner refuses to start with the setting `raw`, or null: `found` is then what it has.
pub fn refusedAtStart(arena: Allocator, io: std.Io, raw: []const u8, uid: u32, found: *Allowed) error{ OutOfMemory, Canceled }!?Refusal {
    if (raw.len == 0) return null;
    if (uid != 0) return .{ .entry = raw, .why = "needs a root runner (a rootless runner's jobs are its own user on the host); unset it" };
    var r: Refusal = .{};
    found.* = detect(arena, io, "", raw, &r) catch |e| switch (e) {
        error.Refused => return r,
        else => |x| return x,
    };
    return null;
}

/// The kinds `raw` names that this machine has now; `closed` says which it does not, and why.
pub fn present(arena: Allocator, io: std.Io, raw: []const u8, closed: *std.ArrayList(Refusal)) !Allowed {
    var out: Allowed = .{};
    var it = std.mem.tokenizeAny(u8, raw, ", \t");
    while (it.next()) |entry| {
        const kind = std.meta.stringToEnum(Kind, entry) orelse continue;
        var refusal: Refusal = .{ .entry = entry };
        find(arena, io, "", kind, &out, &refusal) catch |e| switch (e) {
            error.Refused => try closed.append(arena, refusal),
            else => |x| return x,
        };
    }
    return out;
}

fn find(arena: Allocator, io: std.Io, root: []const u8, kind: Kind, out: *Allowed, refusal: *Refusal) Error!void {
    switch (kind) {
        .kvm => {
            const n = try node(arena, root, "kvm") orelse return refuse(refusal, "needs /dev/kvm, which " ++
                "is not here (the kvm module is not loaded, or this machine is a VM without nested " ++
                "virtualization)");
            // `KVM_MINOR` of the misc devices' major (Documentation/admin-guide/devices.txt).
            if (n.major != 10 or n.minor != 232) return refuse(refusal, "needs /dev/kvm to be KVM's " ++
                "device (10:232), and it is another");
            out.kvm = n;
        },
        .nvidia => out.nvidia = try nvidia(arena, io, root, refusal),
    }
}

fn refuse(refusal: *Refusal, why: []const u8) Error {
    refusal.why = why;
    return error.Refused;
}

/// `<root>/dev/<name>`, or null when it is not a character device.
fn node(arena: Allocator, root: []const u8, name: []const u8) Allocator.Error!?Node {
    const z = try std.fmt.allocPrintSentinel(arena, "{s}/dev/{s}", .{ root, name }, 0);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or st.mode & linux.S.IFMT != linux.S.IFCHR) return null;
    return .{ .name = name, .major = st.rdev_major, .minor = st.rdev_minor };
}

/// The NVIDIA devices' major (`NV_MAJOR_DEVICE_NUMBER`), and nvidiactl's minor. nvidia-uvm's major
/// is the kernel's choice, in /proc/devices.
const nvidia_major = 195;
const nvidiactl_minor = 255;

/// The most of a /proc or /sys file read.
const proc_max = 16 << 10;

/// `libcuda.so.1` and what it and `nvidia-smi` load by name: libnvidia-container's `compute` and
/// `utility` libraries (`nvc_info.c`), but for the debugger's, OpenCL's (whose loader wants files
/// of the image's too), nvidia-persistenced's and confidential computing's.
const libraries = [_]struct {
    name: []const u8,
    /// Its name ends in the driver's version rather than in a number of its own.
    versioned: bool = false,
    /// Not every driver has it.
    optional: bool = false,
    /// The name without a number too, which `ctypes` and `dlopen` in the wild ask for.
    short: []const u8 = "",
}{
    .{ .name = "libcuda.so.1", .short = "libcuda.so" },
    .{ .name = "libnvidia-ml.so.1" },
    .{ .name = "libnvidia-ptxjitcompiler.so.1" },
    .{ .name = "libnvidia-nvvm.so.4", .optional = true },
    .{ .name = "libnvidia-nvvm70.so.4", .optional = true },
    .{ .name = "libnvidia-gpucomp.so.", .versioned = true, .optional = true },
    .{ .name = "libnvidia-tileiras.so.", .versioned = true, .optional = true },
};

const triple = switch (builtin.cpu.arch) {
    .aarch64 => "aarch64-linux-gnu",
    else => "x86_64-linux-gnu",
};

/// Where a system keeps 64-bit libraries: Debian's and Ubuntu's directory, the others', and the
/// rest's. The host's driver is looked for in each, and it is bound into the first an image has.
pub const library_dirs = [_][]const u8{ "/usr/lib/" ++ triple, "/usr/lib64", "/usr/lib" };

fn nvidia(arena: Allocator, io: std.Io, root: []const u8, refusal: *Refusal) Error!Nvidia {
    const raw = try read(arena, io, root, "/sys/module/nvidia/version") orelse
        return refuse(refusal, "needs NVIDIA's kernel driver, which is not loaded");
    const version = std.mem.trim(u8, raw, " \n");

    const majors = try read(arena, io, root, "/proc/devices") orelse "";
    const ctl = try node(arena, root, "nvidiactl");
    const uvm = try node(arena, root, "nvidia-uvm");
    if (ctl == null or uvm == null) return refuse(refusal, "needs /dev/nvidiactl and /dev/nvidia-uvm, " ++
        "which the driver makes when it is first used (enable nvidia-persistenced, or run " ++
        "`nvidia-modprobe -u -c=0`, before the runner starts)");
    if (ctl.?.major != nvidia_major or ctl.?.minor != nvidiactl_minor or
        uvm.?.minor != 0 or uvm.?.major != (majorOf(majors, "nvidia-uvm") orelse 0))
        return refuse(refusal, "needs /dev/nvidiactl and /dev/nvidia-uvm to be the driver's devices, and they are others");

    var cards: std.ArrayList(Node) = .empty;
    for (try gpuDirs(arena, io, root)) |pci| {
        const info = try read(arena, io, root, try std.fmt.allocPrint(arena, "/proc/driver/nvidia/gpus/{s}/information", .{pci})) orelse continue;
        const minor = deviceMinor(info) orelse continue;
        const card = try node(arena, root, try std.fmt.allocPrint(arena, "nvidia{d}", .{minor})) orelse continue;
        if (card.major == nvidia_major and card.minor == minor) try cards.append(arena, card);
    }
    if (cards.items.len == 0) return refuse(refusal, "finds no GPU: the driver has none, or none has its /dev/nvidia<n>");
    if (cards.items.len > 64) return refuse(refusal, "finds more than 64 GPUs");

    var files: std.ArrayList(File) = .empty;
    for (libraries) |l| {
        const name = if (l.versioned) try std.mem.concat(arena, u8, &.{ l.name, version }) else l.name;
        const host = for (library_dirs) |dir| {
            const path = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ root, dir, name });
            const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch |e| {
                if (e == error.Canceled) return error.Canceled;
                continue;
            };
            break real;
        } else {
            if (l.optional) continue;
            return refuse(refusal, try std.fmt.allocPrint(arena, "needs the driver's {s}, which is in none of {s}", .{
                name, try std.mem.join(arena, ", ", &library_dirs),
            }));
        };
        // The kernel module takes calls from its own version's libraries alone.
        if (!l.optional and !std.mem.endsWith(u8, host, version)) return refuse(refusal, try std.fmt.allocPrint(
            arena,
            "finds {s}, which is not of the loaded driver's version {s} (a driver updated without a reboot)",
            .{ host, version },
        ));
        try files.append(arena, .{ .host = host, .at = name });
        if (l.short.len > 0) try files.append(arena, .{ .host = host, .at = l.short });
    }
    const smi = "/usr/bin/nvidia-smi";
    if (std.Io.Dir.cwd().realPathFileAlloc(io, try std.mem.concat(arena, u8, &.{ root, smi }), arena)) |host| {
        try files.append(arena, .{ .host = host, .at = smi });
    } else |e| if (e == error.Canceled) return error.Canceled;
    return .{
        .version = version,
        .control = try arena.dupe(Node, &.{ ctl.?, uvm.? }),
        .cards = cards.items,
        .files = files.items,
    };
}

fn read(arena: Allocator, io: std.Io, root: []const u8, path: []const u8) Error!?[]const u8 {
    const full = try std.mem.concat(arena, u8, &.{ root, path });
    // `readFileAlloc` takes a file of size 0 for an empty one, as most of /proc says it is.
    return std.Io.Dir.cwd().readFile(io, full, try arena.alloc(u8, proc_max)) catch |e|
        if (e == error.Canceled) error.Canceled else null;
}

/// The cards' PCI addresses, sorted.
fn gpuDirs(arena: Allocator, io: std.Io, root: []const u8) Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const path = try std.mem.concat(arena, u8, &.{ root, "/proc/driver/nvidia/gpus" });
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e|
        return if (e == error.Canceled) error.Canceled else &.{};
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch |e| return if (e == error.Canceled) error.Canceled else out.items) |e|
        try out.append(arena, try arena.dupe(u8, e.name));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return out.items;
}

/// `Device Minor:` of a card's `information`.
fn deviceMinor(info: []const u8) ?u32 {
    const key = "Device Minor:";
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, key))
        return std.fmt.parseInt(u32, std.mem.trim(u8, l[key.len..], " \t"), 10) catch null;
    return null;
}

/// `name`'s major in /proc/devices.
fn majorOf(text: []const u8, name: []const u8) ?u32 {
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |l| {
        var words = std.mem.tokenizeScalar(u8, l, ' ');
        const major = std.fmt.parseInt(u32, words.next() orelse continue, 10) catch continue;
        if (std.mem.eql(u8, words.next() orelse continue, name)) return major;
    }
    return null;
}

/// `--device HOST[:CONTAINER][:PERMISSIONS]`, or the Docker API's three: `/dev/kvm` as itself, to
/// be read and written. Why not, or null and `ask` has it.
pub fn askDevice(ask: *Ask, host: []const u8, container: []const u8, permissions: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, host, "/dev/nvidia")) return "names a GPU's node, which is no use without " ++
        "its driver's libraries: `--gpus` asks for both";
    if (!std.mem.eql(u8, host, "/dev/kvm")) return "is not a device jobs can be given: only /dev/kvm is, " ++
        "and GPUs with `--gpus`";
    if (!std.mem.eql(u8, container, host)) return "puts /dev/kvm at another path, which is not carried out";
    if (std.mem.indexOfScalar(u8, permissions, 'r') == null or std.mem.indexOfScalar(u8, permissions, 'w') == null or
        std.mem.indexOfNone(u8, permissions, "rwm") != null)
        return "asks for permissions other than `rwm` or `rw`, which are not carried out";
    ask.kvm = true;
    return null;
}

/// `--device`'s value as the flag writes it.
pub fn parseDevice(ask: *Ask, value: []const u8) ?[]const u8 {
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, value, ':');
    while (it.next()) |p| : (n += 1) {
        if (n == parts.len) return "is not HOST[:CONTAINER][:PERMISSIONS]";
        parts[n] = p;
    }
    // Two parts are a path in the container, or permissions (docker/cli, `parseLinuxDevice`).
    const second_is_path = n == 2 and std.mem.startsWith(u8, parts[1], "/");
    return askDevice(
        ask,
        parts[0],
        if (n == 3 or second_is_path) parts[1] else parts[0],
        if (n == 3) parts[2] else if (n == 2 and !second_is_path) parts[1] else "rwm",
    );
}

/// `--gpus`' value (docker/cli, `opts/gpus.go`): `all`, a number, or a CSV of `device=`, `count=`,
/// `capabilities=` and `driver=`, where a field with commas in it is quoted.
pub fn parseGpus(ask: *Ask, value: []const u8) ?[]const u8 {
    const unread = "is not `all`, a number, or `device=` with the cards' numbers";
    var gpus: Ask.Gpus = .none;
    var rest = value;
    while (rest.len > 0) {
        var field: []const u8 = undefined;
        if (rest[0] == '"') {
            const end = std.mem.indexOfScalarPos(u8, rest, 1, '"') orelse return unread;
            field = rest[1..end];
            rest = rest[end + 1 ..];
            if (rest.len > 0 and rest[0] != ',') return unread;
        } else {
            const end = std.mem.indexOfScalar(u8, rest, ',') orelse rest.len;
            field = rest[0..end];
            rest = rest[end..];
        }
        if (rest.len > 0) rest = rest[1..];
        const eq = std.mem.indexOfScalar(u8, field, '=');
        const key = if (eq) |i| field[0..i] else "count";
        const v = if (eq) |i| field[i + 1 ..] else field;
        if (std.mem.eql(u8, key, "driver")) {
            if (!std.mem.eql(u8, v, "nvidia")) return "names a driver other than nvidia";
        } else if (std.mem.eql(u8, key, "capabilities")) {
            var caps = std.mem.splitScalar(u8, v, ',');
            while (caps.next()) |c| if (!capability(c)) return only_compute;
        } else if (std.mem.eql(u8, key, "count")) {
            if (gpus != .none) return "names GPUs twice";
            const n = std.fmt.parseInt(u32, v, 10) catch 0;
            if (n == 0 and !std.mem.eql(u8, v, "all")) return unread;
            gpus = if (n == 0) .all else .{ .count = n };
        } else if (std.mem.eql(u8, key, "device")) {
            if (gpus != .none) return "names GPUs twice";
            var set: u64 = 0;
            var ids = std.mem.splitScalar(u8, v, ',');
            while (ids.next()) |id| set |= cardBit(id) orelse return by_number;
            gpus = .{ .cards = set };
        } else return unread;
    }
    ask.gpus = if (gpus == .none) .all else gpus;
    return null;
}

pub const only_compute = "asks for a GPU capability other than compute and utility, which are what " ++
    "jobs are given";
pub const by_number = "names a GPU by something other than its number in nvidia-smi";

/// A capability a job's GPU has (`gpu` is Docker's word for the device itself).
pub fn capability(c: []const u8) bool {
    for ([_][]const u8{ "gpu", "nvidia", "compute", "utility" }) |ok| if (std.mem.eql(u8, c, ok)) return true;
    return false;
}

/// A card's bit in `Ask.Gpus.cards`, from its index as text.
pub fn cardBit(id: []const u8) ?u64 {
    const i = std.fmt.parseInt(u6, id, 10) catch return null;
    return @as(u64, 1) << i;
}

/// Why a job gets nothing of what `ask` names, for its kinds alone, or null. `who` is whose option
/// it is, as the refusal starts.
pub fn whyNot(comptime who: []const u8, ask: Ask, allowed: Allowed, vouched: bool) ?[]const u8 {
    if (ask.kvm) if (kindRefusal(who ++ " `--device /dev/kvm`", "kvm", allowed.kvm != null, vouched)) |why| return why;
    if (ask.gpus != .none) return kindRefusal(who ++ " `--gpus`", "nvidia", allowed.nvidia != null, vouched);
    return null;
}

fn kindRefusal(comptime flag: []const u8, comptime kind: []const u8, allowed: bool, vouched: bool) ?[]const u8 {
    if (!vouched) return flag ++ " asks for a device of the host's, which a job the runner does not vouch for (a " ++
        "fork's pull request included) never gets, whatever " ++ setting ++ " allows";
    if (!allowed) return flag ++ " asks for a device of the host's that jobs are not given here: " ++ setting ++
        " does not allow " ++ kind ++ ", or it is gone since the runner started";
    return null;
}

/// What `ask` gets of `allowed`, or null and `why`, in the words of `whyNot`.
pub fn give(arena: Allocator, allowed: Allowed, ask: Ask, why: *[]const u8) Allocator.Error!?Given {
    var nodes: std.ArrayList(Node) = .empty;
    var files: []const File = &.{};
    if (ask.kvm) try nodes.append(arena, allowed.kvm orelse {
        why.* = whyNot("the", ask, allowed, true).?;
        return null;
    });
    if (ask.gpus != .none) {
        const nv = allowed.nvidia orelse {
            why.* = whyNot("the", ask, allowed, true).?;
            return null;
        };
        files = nv.files;
        try nodes.appendSlice(arena, nv.control);
        const have = nv.cards.len;
        switch (ask.gpus) {
            .none => unreachable,
            .all => try nodes.appendSlice(arena, nv.cards),
            .count => |n| {
                if (n > have) return tooMany(arena, have, why);
                try nodes.appendSlice(arena, nv.cards[0..n]);
            },
            .cards => |set| {
                var left = set;
                for (nv.cards) |c| {
                    if (left & 1 != 0) try nodes.append(arena, c);
                    left >>= 1;
                }
                if (left != 0) return tooMany(arena, have, why);
            },
        }
    }
    return .{ .nodes = nodes.items, .files = files };
}

fn tooMany(arena: Allocator, have: usize, why: *[]const u8) Allocator.Error!?Given {
    why.* = try std.fmt.allocPrint(arena, "more GPUs, or another, than this machine has ({d})", .{have});
    return null;
}

/// Everything allowed: a job's with no `container:`.
pub fn everything(arena: Allocator, allowed: Allowed) Allocator.Error!Given {
    if (allowed.none()) return .{};
    var why: []const u8 = "";
    return (try give(arena, allowed, .{
        .kvm = allowed.kvm != null,
        .gpus = if (allowed.nvidia != null) .all else .none,
    }, &why)).?;
}

const testing = std.testing;

/// Harmless nodes in place of the real ones, for tests of what a sandbox is given on a machine
/// with neither: `/dev/kvm` is the null device's, the GPU's are null, zero and full.
pub fn testAllowed(files: []const File) Allowed {
    return .{
        .kvm = .{ .name = "kvm", .major = 1, .minor = 3 },
        .nvidia = .{
            .version = "1.2.3",
            .control = &.{ .{ .name = "nvidiactl", .major = 1, .minor = 3 }, .{ .name = "nvidia-uvm", .major = 1, .minor = 7 } },
            .cards = &.{ .{ .name = "nvidia0", .major = 1, .minor = 5 }, .{ .name = "nvidia1", .major = 1, .minor = 5 } },
            .files = files,
        },
    };
}

test "devices: --device takes /dev/kvm as itself and nothing else" {
    for ([_][]const u8{ "/dev/kvm", "/dev/kvm:/dev/kvm", "/dev/kvm:/dev/kvm:rwm", "/dev/kvm:rw", "/dev/kvm:/dev/kvm:rw" }) |v| {
        var ask: Ask = .{};
        try testing.expectEqual(null, parseDevice(&ask, v));
        try testing.expect(ask.kvm and ask.gpus == .none);
    }
    for ([_][]const u8{
        "",                   "/dev",             "/dev/sda",  "/dev/fuse",             "/dev/kvm2",
        "/dev/../dev/kvm",    "/dev/kvm:/dev/x",  "kvm",       "/dev/kvm:/dev/kvm:rw:", "/dev/kvm:r",
        "/dev/kvm:/dev/kvm:", "/dev/kvm:rwx",     "/dev/mem",  "/dev/nvidia0",          "/dev/nvidiactl",
        "nvidia.com/gpu=all", "/dev/nvidia-caps", "/dev/kvm:", "/dev/kvm/",
    }) |v| {
        var ask: Ask = .{};
        if (parseDevice(&ask, v) == null) {
            std.debug.print("taken: {s}\n", .{v});
            return error.TestUnexpectedResult;
        }
        try testing.expect(!ask.any());
    }
}

test "devices: --gpus as docker's CLI reads it, by number, for compute" {
    const Case = struct { v: []const u8, want: ?Ask.Gpus };
    for ([_]Case{
        .{ .v = "all", .want = .all },
        .{ .v = "2", .want = .{ .count = 2 } },
        .{ .v = "count=all", .want = .all },
        .{ .v = "device=1", .want = .{ .cards = 2 } },
        .{ .v = "\"device=0,2\"", .want = .{ .cards = 5 } },
        .{ .v = "all,capabilities=utility", .want = .all },
        .{ .v = "capabilities=compute", .want = .all },
        .{ .v = "driver=nvidia,count=1,\"capabilities=compute,utility\"", .want = .{ .count = 1 } },
        .{ .v = "0", .want = null },
        .{ .v = "-1", .want = null },
        .{ .v = "some", .want = null },
        .{ .v = "all,1", .want = null },
        .{ .v = "device=0,1", .want = null },
        .{ .v = "device=GPU-16550fd2", .want = null },
        .{ .v = "device=64", .want = null },
        .{ .v = "\"device=0", .want = null },
        .{ .v = "driver=amd,count=1", .want = null },
        .{ .v = "all,capabilities=graphics", .want = null },
        .{ .v = "all,options=x", .want = null },
    }) |c| {
        var ask: Ask = .{};
        const why = parseGpus(&ask, c.v);
        errdefer std.debug.print("{s}: {s}\n", .{ c.v, why orelse "taken" });
        try testing.expectEqual(c.want == null, why != null);
        if (c.want) |w| try testing.expectEqual(w, ask.gpus) else try testing.expect(!ask.any());
    }
}

test "devices: a job gets the nodes it asked for, a card by its number, and a refusal naming the setting" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const lib: []const File = &.{.{ .host = "/x", .at = "libcuda.so.1" }};
    const allowed = testAllowed(lib);
    var why: []const u8 = "";
    const kvm = (try give(arena, allowed, .{ .kvm = true }, &why)).?;
    try testing.expectEqualStrings("/dev/kvm", try kvm.names(arena));
    try testing.expectEqual(0, kvm.files.len);
    const second = (try give(arena, allowed, .{ .gpus = .{ .cards = 2 } }, &why)).?;
    try testing.expectEqualStrings("/dev/nvidiactl, /dev/nvidia-uvm, /dev/nvidia1", try second.names(arena));
    try testing.expectEqual(1, second.files.len);
    const one = (try give(arena, allowed, .{ .gpus = .{ .count = 1 } }, &why)).?;
    try testing.expectEqualStrings("/dev/nvidiactl, /dev/nvidia-uvm, /dev/nvidia0", try one.names(arena));
    try testing.expectEqualStrings(
        "/dev/kvm, /dev/nvidiactl, /dev/nvidia-uvm, /dev/nvidia0, /dev/nvidia1",
        try (try everything(arena, allowed)).names(arena),
    );
    try testing.expect(!(try everything(arena, .{})).any());
    for ([_]Ask{ .{ .gpus = .{ .count = 3 } }, .{ .gpus = .{ .cards = 4 } }, .{ .gpus = .{ .cards = 5 } } }) |ask| {
        try testing.expectEqual(null, try give(arena, allowed, ask, &why));
        try testing.expect(std.mem.indexOf(u8, why, "(2)") != null);
    }
    for ([_]Ask{ .{ .kvm = true }, .{ .gpus = .all } }) |ask| {
        try testing.expectEqual(null, try give(arena, .{}, ask, &why));
        try testing.expect(std.mem.indexOf(u8, why, setting) != null);
    }
}

test "devices: what the setting names is found on the machine, or refused saying what is missing" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var r: Refusal = .{};
    try testing.expect((try detect(arena, io, root, "", &r)).none());
    // At the start: a kind that is not one is the setting's fault, whatever the machine; nothing
    // for a rootless runner.
    var found: Allowed = .{};
    try testing.expectEqual(null, try refusedAtStart(arena, io, "", 1000, &found));
    try testing.expect(!(try refusedAtStart(arena, io, "fuse", 0, &found)).?.may_pass);
    const rootless = (try refusedAtStart(arena, io, "kvm", 1000, &found)).?;
    try testing.expect(!rootless.may_pass and std.mem.indexOf(u8, rootless.why, "root runner") != null);
    try testing.expectError(error.Refused, detect(arena, io, root, "kvm", &r));
    try testing.expect(r.may_pass);
    try expectRefusal(arena, root, "fuse", "is not a device jobs can be given");
    try expectRefusal(arena, root, "kvm", "needs /dev/kvm");
    try expectRefusal(arena, root, "nvidia", "driver, which is not loaded");
    try testing.expectEqual(null, try node(arena, "", "shm"));
    try testing.expectEqual(1, majorOf((try read(arena, io, "", "/proc/devices")).?, "mem").?);

    // A machine of files: its nodes need root to make.
    if (linux.geteuid() != 0) {
        std.debug.print("native backend test skipped: making its device nodes needs root\n", .{});
        return error.SkipZigTest;
    }
    const lib = "usr/lib/" ++ triple;
    const gpus = "proc/driver/nvidia/gpus/";
    for ([_][]const u8{ "dev", "sys/module/nvidia", gpus ++ "0000:01:00.0", gpus ++ "0000:06:00.0", lib, "usr/bin" }) |d|
        try tmp.dir.createDirPath(io, d);
    const texts = [_][2][]const u8{
        .{ "sys/module/nvidia/version", "595.1.2\n" },
        .{ "proc/devices", "Character devices:\n195 nvidia\n195 nvidiactl\n235 nvidia-uvm\n\nBlock devices:\n  8 sd\n" },
        // nvidia-smi's first card is not the first node.
        .{ gpus ++ "0000:01:00.0/information", "Model: \t\t A\nDevice Minor: \t 1\n" },
        .{ gpus ++ "0000:06:00.0/information", "Model: \t\t B\nDevice Minor: \t 0\n" },
        .{ lib ++ "/libcuda.so.595.1.2", "" },
        .{ lib ++ "/libnvidia-ml.so.595.1.2", "" },
        .{ lib ++ "/libnvidia-ptxjitcompiler.so.595.1.2", "" },
        .{ lib ++ "/libnvidia-tileiras.so.595.1.2", "" },
        .{ "usr/bin/nvidia-smi", "" },
    };
    for (texts) |t| try tmp.dir.writeFile(io, .{ .sub_path = t[0], .data = t[1] });
    for ([_][]const u8{ "libcuda", "libnvidia-ml" }) |l| try tmp.dir.symLink(
        io,
        try std.fmt.allocPrint(arena, "{s}.so.595.1.2", .{l}),
        try std.fmt.allocPrint(arena, lib ++ "/{s}.so.1", .{l}),
        .{},
    );
    try testNode(arena, root, "kvm", 10, 231);
    try expectRefusal(arena, root, "kvm", "it is another");
    try testNode(arena, root, "kvm", 10, 232);
    try expectRefusal(arena, root, "nvidia", "nvidia-persistenced");
    try testNode(arena, root, "nvidiactl", 195, 255);
    try testNode(arena, root, "nvidia-uvm", 236, 0);
    try expectRefusal(arena, root, "kvm,nvidia", "they are others");
    try testNode(arena, root, "nvidia-uvm", 235, 0);
    try expectRefusal(arena, root, "nvidia", "finds no GPU");
    try testNode(arena, root, "nvidia0", 195, 0);
    try testNode(arena, root, "nvidia1", 195, 1);
    try expectRefusal(arena, root, "nvidia", "libnvidia-ptxjitcompiler.so.1");
    // Another version's library, as an update leaves it until the reboot.
    try tmp.dir.writeFile(io, .{ .sub_path = lib ++ "/libnvidia-ptxjitcompiler.so.600.1", .data = "" });
    try tmp.dir.symLink(io, "libnvidia-ptxjitcompiler.so.600.1", lib ++ "/libnvidia-ptxjitcompiler.so.1", .{});
    try expectRefusal(arena, root, "nvidia", "not of the loaded driver's version 595.1.2");
    try tmp.dir.deleteFile(io, lib ++ "/libnvidia-ptxjitcompiler.so.1");
    try tmp.dir.symLink(io, "libnvidia-ptxjitcompiler.so.595.1.2", lib ++ "/libnvidia-ptxjitcompiler.so.1", .{});

    const got = try detect(arena, io, root, "nvidia, kvm", &r);
    try testing.expectEqual(Node{ .name = "kvm", .major = 10, .minor = 232 }, got.kvm.?);
    const nv = got.nvidia.?;
    try testing.expectEqualStrings("595.1.2", nv.version);
    try testing.expectEqual(2, nv.cards.len);
    try testing.expectEqualStrings("nvidia1", nv.cards[0].name);
    try testing.expectEqualStrings("nvidia0", nv.cards[1].name);
    var at: std.ArrayList(u8) = .empty;
    for (nv.files) |f| {
        try testing.expect(std.mem.startsWith(u8, f.host, root));
        try at.print(arena, "{s} ", .{f.at});
    }
    try testing.expectEqualStrings("libcuda.so.1 libcuda.so libnvidia-ml.so.1 libnvidia-ptxjitcompiler.so.1 " ++
        "libnvidia-tileiras.so.595.1.2 /usr/bin/nvidia-smi ", at.items);
}

fn testNode(arena: Allocator, root: []const u8, name: []const u8, major: u32, minor: u32) !void {
    const z = try std.fmt.allocPrintSentinel(arena, "{s}/dev/{s}", .{ root, name }, 0);
    _ = linux.unlink(z);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, z, linux.S.IFCHR | 0o600, number(major, minor))));
}

fn expectRefusal(arena: Allocator, root: []const u8, raw: []const u8, want: []const u8) !void {
    var r: Refusal = .{};
    try testing.expectError(error.Refused, detect(arena, testing.io, root, raw, &r));
    errdefer std.debug.print("{s}: {s}\n", .{ r.entry, r.why });
    try testing.expect(std.mem.indexOf(u8, r.why, want) != null);
}

/// `makedev`, as `mknod` takes it (the kernel's `new_decode_dev`).
pub fn number(major: u32, minor: u32) u32 {
    return (minor & 0xff) | (major << 8) | ((minor & ~@as(u32, 0xff)) << 12);
}

test "devices: a node's number as mknod takes it" {
    try testing.expectEqual(0x0ae8, number(10, 232));
    try testing.expectEqual(0x1ee45, number(0x1ee, 0x45));
    try testing.expectEqual(0x1230c345, number(0xc3, 0x12345));
}
