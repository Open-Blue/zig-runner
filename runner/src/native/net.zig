//! A job's own network on a root runner (docs/native-backend.md, P1): a network namespace for all
//! of the job's steps, joined to a bridge of the runner's (`bridge`) by a veth pair, with an
//! address of its own and a default route through the bridge. So each job has its own `lo` and
//! port space, and no step reaches the host's 127.0.0.1, as BuildKit's CNI network gives each
//! exec.
//!
//! Links, addresses and routes are made over rtnetlink here, with no `ip`; the NAT that takes the
//! jobs' traffic out, and the rules that keep them from the host and each other, over nftables
//! netlink (`natRules`, `nft.zig`), with no `iptables`.

const std = @import("std");
const logfmt = @import("../logfmt.zig");
const builtin = @import("builtin");
const linux = std.os.linux;
const nft = @import("nft.zig");

const Allocator = std.mem.Allocator;

/// The runner's bridge. It is the host's, shared by every runner on the host, as the slots are
/// (`slots_dir`).
pub const bridge = "zr0";
/// Slots beyond this have no address (`Subnet.jobAddress`) and no range of ids.
pub const max_slots = 250;

/// Where the slots' locks live: a fixed path on the host, not under a runner's store, since a
/// slot names host-wide things (the veth `zrh<n>`, the address, the range of ids) that two runners
/// with different stores would otherwise both take. A directory only root may enter, so no other
/// user can hold a slot's lock. tmpfs: the locks go with a reboot, as the veths do.
pub const slots_dir = "/run/zig-runner/slots";

/// An IPv4 prefix, `a.b.c.d/p` (0 to 32 bits, no host bits set; a bare address is its /32): one
/// of the private ranges a job may not reach (`lan_blocked`), or one an operator lets it reach
/// anyway (`RUNNER_NATIVE_EGRESS_ALLOW`).
pub const Prefix = struct {
    base: [4]u8,
    len: u6,

    pub fn parse(text: []const u8) error{InvalidNativeEgressAllow}!Prefix {
        const slash = std.mem.indexOfScalar(u8, text, '/');
        const base = parseIp4(if (slash) |s| text[0..s] else text) orelse return error.InvalidNativeEgressAllow;
        const len: u6 = if (slash) |s| std.fmt.parseInt(u6, text[s + 1 ..], 10) catch
            return error.InvalidNativeEgressAllow else 32;
        if (len > 32) return error.InvalidNativeEgressAllow;
        const p: Prefix = .{ .base = base, .len = len };
        if (std.mem.readInt(u32, &base, .big) & ~p.mask() != 0) return error.InvalidNativeEgressAllow;
        return p;
    }

    pub fn mask(p: Prefix) u32 {
        // Shifted in 64 bits, so a /0 shifts every bit out rather than overflowing the shift.
        return @truncate(@as(u64, 0xffff_ffff) << (32 - p.len));
    }

    pub fn contains(p: Prefix, addr: [4]u8) bool {
        return std.mem.readInt(u32, &addr, .big) & p.mask() == std.mem.readInt(u32, &p.base, .big);
    }

    /// Whether `parseList` takes `text`, with nothing allocated (the configuration's check).
    pub fn checkList(text: []const u8) error{InvalidNativeEgressAllow}!void {
        var it = std.mem.tokenizeAny(u8, text, ", \t");
        var n: usize = 0;
        while (it.next()) |part| : (n += 1) {
            if (n == max_egress_allow) return error.InvalidNativeEgressAllow;
            _ = try parse(part);
        }
    }

    /// `RUNNER_NATIVE_EGRESS_ALLOW`: prefixes separated by commas or spaces, at most
    /// `max_egress_allow`.
    pub fn parseList(arena: Allocator, text: []const u8) error{ InvalidNativeEgressAllow, OutOfMemory }![]const Prefix {
        var out: std.ArrayList(Prefix) = .empty;
        var it = std.mem.tokenizeAny(u8, text, ", \t");
        while (it.next()) |part| {
            if (out.items.len == max_egress_allow) return error.InvalidNativeEgressAllow;
            try out.append(arena, try parse(part));
        }
        return out.items;
    }
};

/// The most prefixes `RUNNER_NATIVE_EGRESS_ALLOW` may name: each is a rule per uplink.
pub const max_egress_allow = 16;

/// What a job may not reach of the networks around the host, through its uplinks: the private
/// ranges (RFC 1918), the shared address space carriers and Tailscale use (RFC 6598),
/// link-local, where cloud metadata services answer (RFC 3927), and Azure's wire server
/// (168.63.129.16, its VM agent's configuration; its DNS stays a job's nameserver where the host's
/// is, as the nameservers' accepts come first). A job reaches the internet as
/// before, and its nameservers and the instance the runner serves (Gitea, Forgejo) wherever they
/// are; anything else on the host's LAN, a router, a NAS, another machine, only when
/// `RUNNER_NATIVE_EGRESS_ALLOW` names it.
pub const lan_blocked = [_]Prefix{
    .{ .base = .{ 10, 0, 0, 0 }, .len = 8 },
    .{ .base = .{ 172, 16, 0, 0 }, .len = 12 },
    .{ .base = .{ 192, 168, 0, 0 }, .len = 16 },
    .{ .base = .{ 100, 64, 0, 0 }, .len = 10 },
    .{ .base = .{ 169, 254, 0, 0 }, .len = 16 },
    .{ .base = .{ 168, 63, 129, 16 }, .len = 32 },
};

test "an egress prefix: a bare address is its /32, host bits and long prefixes are refused" {
    try std.testing.expectEqual(Prefix{ .base = .{ 192, 168, 1, 5 }, .len = 32 }, try Prefix.parse("192.168.1.5"));
    try std.testing.expectEqual(Prefix{ .base = .{ 10, 0, 0, 0 }, .len = 8 }, try Prefix.parse("10.0.0.0/8"));
    try std.testing.expectEqual(Prefix{ .base = .{ 0, 0, 0, 0 }, .len = 0 }, try Prefix.parse("0.0.0.0/0"));
    for ([_][]const u8{ "10.0.0.1/8", "10.0.0.0/33", "10.0.0.0/64", "10.0.0/8", "fd00::/8", "nas.local", "10.0.0.0/", "" }) |bad|
        try std.testing.expectError(error.InvalidNativeEgressAllow, Prefix.parse(bad));
    var buf: [24]u8 = undefined;
    for (lan_blocked) |p| try std.testing.expectEqual(p, try Prefix.parse(try std.fmt.bufPrint(&buf, "{d}.{d}.{d}.{d}/{d}", .{ p.base[0], p.base[1], p.base[2], p.base[3], p.len })));
}

test "the blocked ranges cover the LAN, the tailnet and metadata, and not the internet" {
    const blocked = struct {
        fn in(addr: [4]u8) bool {
            for (lan_blocked) |p| if (p.contains(addr)) return true;
            return false;
        }
    }.in;
    for ([_][4]u8{ .{ 192, 168, 1, 1 }, .{ 10, 1, 2, 3 }, .{ 172, 20, 0, 1 }, .{ 100, 100, 100, 100 }, .{ 169, 254, 169, 254 }, .{ 168, 63, 129, 16 } }) |a|
        try std.testing.expect(blocked(a));
    for ([_][4]u8{ .{ 1, 1, 1, 1 }, .{ 140, 82, 112, 3 }, .{ 172, 32, 0, 1 }, .{ 100, 128, 0, 1 }, .{ 11, 0, 0, 1 }, .{ 168, 63, 129, 17 } }) |a|
        try std.testing.expect(!blocked(a));
}

test "the egress allow list: commas or spaces, at most its limit" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const list = try Prefix.parseList(a.allocator(), "192.168.1.5, 10.0.0.0/8 172.16.4.0/24");
    try std.testing.expectEqual(@as(usize, 3), list.len);
    try std.testing.expectEqual(@as(usize, 0), (try Prefix.parseList(a.allocator(), "")).len);
    try std.testing.expectError(error.InvalidNativeEgressAllow, Prefix.parseList(a.allocator(), "10.0.0.0/8,bad"));
    var many: std.ArrayList(u8) = .empty;
    for (0..max_egress_allow + 1) |_| try many.appendSlice(a.allocator(), "1.0.0.1 ");
    try std.testing.expectError(error.InvalidNativeEgressAllow, Prefix.parseList(a.allocator(), many.items));
}

/// The jobs' network (`RUNNER_NATIVE_SUBNET`): the bridge is its first address, and slot n's job
/// its 259th + n (`jobAddress`). A prefix of 8 to 23 bits, so there is room for every slot.
pub const Subnet = struct {
    base: [4]u8,
    prefix: u8,

    /// Not podman's 10.88.0.0/16, Docker's 172.17.0.0/16 or its pools' 172.18-31 and
    /// 192.168.x, nor libvirt's 192.168.122.0/24.
    pub const default: Subnet = .{ .base = .{ 10, 211, 0, 0 }, .prefix = 16 };
    pub const default_text = "10.211.0.0/16";

    /// `a.b.c.d/p`, with no host bits set and 8 <= p <= 23.
    pub fn parse(text: []const u8) error{InvalidNativeSubnet}!Subnet {
        const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidNativeSubnet;
        const prefix = std.fmt.parseInt(u8, text[slash + 1 ..], 10) catch
            return error.InvalidNativeSubnet;
        if (prefix < 8 or prefix > 23) return error.InvalidNativeSubnet;
        var base: [4]u8 = undefined;
        var octets = std.mem.splitScalar(u8, text[0..slash], '.');
        for (&base) |*b| b.* = std.fmt.parseInt(u8, octets.next() orelse
            return error.InvalidNativeSubnet, 10) catch return error.InvalidNativeSubnet;
        if (octets.next() != null) return error.InvalidNativeSubnet;
        const s: Subnet = .{ .base = base, .prefix = prefix };
        if (s.int() & ~s.mask() != 0) return error.InvalidNativeSubnet;
        return s;
    }

    pub fn gateway(s: Subnet) [4]u8 {
        return bytes(s.int() + 1);
    }

    /// Slot `n`'s address.
    pub fn jobAddress(s: Subnet, slot: u32) [4]u8 {
        std.debug.assert(slot < max_slots);
        return bytes(s.int() + 256 + 2 + slot);
    }

    pub fn format(s: Subnet, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const b = s.base;
        try w.print("{d}.{d}.{d}.{d}/{d}", .{ b[0], b[1], b[2], b[3], s.prefix });
    }

    /// Whether the network `dest`/`mask` (host order) shares an address with this one.
    pub fn overlaps(s: Subnet, dest: u32, mask_: u32) bool {
        const m = s.mask() & mask_;
        return s.int() & m == dest & m;
    }

    fn int(s: Subnet) u32 {
        return std.mem.readInt(u32, &s.base, .big);
    }

    fn mask(s: Subnet) u32 {
        return ~@as(u32, 0) << @intCast(32 - @as(u32, s.prefix));
    }

    fn bytes(v: u32) [4]u8 {
        var out: [4]u8 = undefined;
        std.mem.writeInt(u32, &out, v, .big);
        return out;
    }
};

/// A job's services' network (#901): each service has a network namespace of its own, joined to
/// the job's by a veth pair, as a container on Docker's bridge is to the job's. So a step's
/// connection to a service, by its name, or on `localhost` through the port relay
/// (`forward.zig`), comes from the job's end of the pair, never from the service's own loopback,
/// which stays the service's alone (its health check's, its init's). Service `n` has the `/30`
/// at `4n` of this range: the job's end (`zs<n>`) is its first address, the service's (`eth0`
/// there) its second. Link-local, so it shadows nothing a job reaches (the jobs' rules block the
/// range beyond the host); it never leaves the job's namespace, where the services' traffic out
/// is masqueraded as the job's (`nft.servicesRules`).
pub const services_subnet: Subnet = .{ .base = .{ 169, 254, 42, 0 }, .prefix = 24 };
/// A job's services beyond this have no address in `services_subnet`.
pub const max_services = 64;
/// The job's end of a service's veth pair: `zs<n>` (`serviceLink`).
pub const service_link_prefix = "zs";

/// Service `n`'s address, which its name stands for in the job's hosts file.
pub fn serviceAddress(n: u32) [4]u8 {
    std.debug.assert(n < max_services);
    return Subnet.bytes(services_subnet.int() + 4 * n + 2);
}

/// The job's end of service `n`'s pair: the service's default route, and where a step's
/// connection to it comes from.
pub fn serviceGateway(n: u32) [4]u8 {
    std.debug.assert(n < max_services);
    return Subnet.bytes(services_subnet.int() + 4 * n + 1);
}

pub fn serviceLink(buf: *[16]u8, n: u32) []const u8 {
    // `zs` and a u32 fit: the empty name, which no link has, is never returned.
    return std.fmt.bufPrint(buf, service_link_prefix ++ "{d}", .{n}) catch buf[0..0];
}

/// Service `n`'s own network namespace, made by its helper (`sandbox.zig`), which is in the job's
/// network namespace with the capabilities to change it (as the host's root, or as the root of a
/// rootless job's own user namespace): the job's namespace forwarding, with its services' rules
/// (`nft.servicesRules`); then a new namespace for the helper, with `lo` up as the job's is
/// (`upLoopback`), what the job's namespace allows a step (`ports below 1024`, ping) and no IPv6
/// but its loopback's; and the pair between the two, addressed, with the service's default route
/// through the job's end. The namespace goes with the service's last process, and the pair with
/// it. On failure, what failed.
pub fn serviceUp(arena: Allocator, n: u32) ?[]const u8 {
    if (n >= max_services) return "give the service an address (too many services)";
    var job = Socket.open() catch return "open rtnetlink in the job's namespace";
    defer job.close();
    if (!writeSysctl(arena, "/proc/sys/net/ipv4/ip_forward", "1")) return "turn on forwarding in the job's namespace";
    if (nft.servicesRules(services_subnet)) |why|
        return std.fmt.allocPrint(arena, "make the services' rules in the job's namespace: {s}", .{why}) catch "make the services' rules";
    // The job's ping range, for the service's: all ids on a root runner's job, the range its user
    // namespace maps on a rootless one's, where no more can be written.
    var ping_buf: [64]u8 = undefined;
    const ping = readSmall("/proc/sys/net/ipv4/ping_group_range", &ping_buf) orelse return "read the job's ping range";
    const job_open = linux.open("/proc/self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(job_open) != .SUCCESS) return "open the job's network namespace";
    const job_ns = std.math.lossyCast(linux.fd_t, job_open);
    defer _ = linux.close(job_ns);
    if (linux.errno(linux.unshare(linux.CLONE.NEWNET)) != .SUCCESS) return "unshare(net) for the service";
    var svc = Socket.open() catch return "open rtnetlink in the service's namespace";
    defer svc.close();
    const sysctls = [_][2][]const u8{
        .{ "/proc/sys/net/ipv4/ip_unprivileged_port_start", "0" },
        .{ "/proc/sys/net/ipv4/ping_group_range", ping },
        .{ "/proc/sys/net/ipv6/conf/default/disable_ipv6", "1" },
    };
    for (sysctls) |kv| if (!writeSysctl(arena, kv[0], kv[1]))
        return std.fmt.allocPrint(arena, "set {s} in the service's namespace", .{kv[0]}) catch "set a sysctl";
    const svc_open = linux.open("/proc/self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(svc_open) != .SUCCESS) return "open the service's network namespace";
    const svc_ns = std.math.lossyCast(linux.fd_t, svc_open);
    defer _ = linux.close(svc_ns);
    job.addServiceVeth(n, svc_ns) catch return "make the service's veth pair";
    // The job's end has no IPv6, as the job's `eth0` has none: a sysctl of the job's namespace.
    var buf: [16]u8 = undefined;
    const link = serviceLink(&buf, n);
    const v6 = std.fmt.allocPrint(arena, "/proc/sys/net/ipv6/conf/{s}/disable_ipv6", .{link}) catch return "a path";
    if (linux.errno(linux.setns(job_ns, linux.CLONE.NEWNET)) != .SUCCESS) return "enter the job's namespace";
    const wrote = writeSysctl(arena, v6, "1");
    if (linux.errno(linux.setns(svc_ns, linux.CLONE.NEWNET)) != .SUCCESS) return "go back to the service's namespace";
    if (!wrote) return "turn IPv6 off on the service's link";
    const j = job.index(link) orelse return "find the service's link";
    job.addAddress(j, serviceGateway(n), 30) catch return "address the job's end of the service's link";
    job.up(j) catch return "bring the job's end of the service's link up";
    svc.upLoopback() catch return "bring the service's lo up";
    const eth = svc.index("eth0") orelse return "find the service's eth0";
    svc.addAddress(eth, serviceAddress(n), 30) catch return "address the service's eth0";
    svc.up(eth) catch return "bring the service's eth0 up";
    svc.defaultRoute(serviceGateway(n)) catch return "route the service's traffic through the job";
    return null;
}

/// The host's end of slot `n`'s veth pair; the job's end is named `eth0` inside its namespace.
pub fn hostLink(buf: *[16]u8, slot: u32) []const u8 {
    return std.fmt.bufPrint(buf, "zrh{d}", .{slot}) catch unreachable;
}

/// Whether the host has a link named `name`, from sysfs. Not `Socket.index` for one that is
/// usually not there: asking the kernel for a link's index by name makes it run `modprobe
/// netdev-<name>` (`dev_load`) when there is none and the caller may load modules, a process
/// started and waited for, which took 5 ms a job, and more with jobs starting together.
pub fn linkExists(name: []const u8) bool {
    var path: [64]u8 = undefined;
    const p = std.fmt.bufPrintSentinel(&path, "/sys/class/net/{s}", .{name}, 0) catch return true;
    return linux.errno(linux.access(p, 0)) == .SUCCESS;
}

/// The helper's subcommand that makes a job's network (`main.zig` dispatches it):
/// `zig-runner native-net <namespace file> <slot> <subnet> <runner pid>`.
pub const command = "native-net";

/// The helper's entry: the bridge (if it is not there), a new network namespace kept by
/// bind-mounting it over `path`, with what a step needs in it (`lo`, ports below 1024 and ping
/// without capabilities on the host's, since the namespace's owner is the host's root, not the
/// job's; no IPv6 on its `eth0`, whose link-local address would reach the host past the IPv4
/// rules), then the slot's veth pair, isolated on the bridge, its address and the default route.
/// The runner holds the slot's lock until the helper has ended (`Backend.jobNetwork`), so a veth
/// of the slot that is there is a dead job's, and is removed first. A helper whose runner has
/// died no longer has that lock (it is close-on-exec, and the runner's death lets it go), so
/// another job may hold the slot: the helper ends, before it removes or makes anything of the
/// slot's, once its parent is no longer the runner that started it (`parent_text`, its pid).
/// A helper, as a thread of the runner must not change its namespace. Exits 0, or 1 with why on
/// stderr.
pub fn upMain(
    arena: Allocator,
    path: []const u8,
    slot_text: []const u8,
    subnet_text: []const u8,
    parent_text: []const u8,
) u8 {
    const parent = std.fmt.parseInt(linux.pid_t, parent_text, 10) catch return fail("a runner pid", .INVAL);
    const slot = std.fmt.parseInt(u32, slot_text, 10) catch return fail("a slot number", .INVAL);
    if (slot >= max_slots) return fail("a slot number", .INVAL);
    const subnet = Subnet.parse(subnet_text) catch return fail("a subnet", .INVAL);
    var host = Socket.open() catch return fail("open rtnetlink", .ACCES);
    host.ensureBridge(subnet) catch return fail("make the bridge " ++ bridge, .INVAL);
    const bridge_ipv6 = "/proc/sys/net/ipv6/conf/" ++ bridge ++ "/disable_ipv6";
    if (!sysctlIs(arena, bridge_ipv6, "1") and !writeSysctl(arena, bridge_ipv6, "1"))
        return fail("turn IPv6 off on the bridge", .ACCES);
    // The job's address is its alone before its port exists: nothing it sends is let through as
    // another's (#603). Here, in the host's namespace: after the unshare below, nftables would be
    // the job's own. Not made, no network. Like the veth below, only for the runner that holds
    // the slot's lock: a dead runner's helper changes nothing of the slot's.
    if (linux.getppid() != parent) return fail("find the runner that holds the slot's lock", .SRCH);
    // The job's own end of the veth gets a MAC chosen here, so that the pin below can name it
    // before the veth exists, and the port's static entry for it needs no lookup (#616).
    const mac = randomMac() orelse return fail("get a MAC address for the veth", .IO);
    if (nft.pinSource(slot, subnet.jobAddress(slot), mac)) |why| {
        const what = std.fmt.allocPrint(arena, "pin the job's source address and MAC: {s}", .{why}) catch "pin the job's source address and MAC";
        return fail(what, .INVAL);
    }
    // For the port's link-local rule below: a socket of the host's namespace, kept past the unshare.
    var guard = nft.Guard.open() orelse return fail("open an nftables socket", .ACCES);
    defer guard.close();
    // The host's namespace, to go back to for the port's own sysctl (`/proc/sys/net` is the calling
    // thread's namespace's).
    const host_ns_open = linux.open("/proc/self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(host_ns_open) != .SUCCESS) return fail("open the host's namespace", linux.errno(host_ns_open));
    const host_ns = std.math.lossyCast(linux.fd_t, host_ns_open);
    defer _ = linux.close(host_ns);
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) return fail("unshare(net)", linux.errno(unshared));
    var job = Socket.open() catch return fail("open rtnetlink in the job's namespace", .ACCES);
    const sysctls = [_][2][]const u8{
        .{ "/proc/sys/net/ipv4/ip_unprivileged_port_start", "0" },
        .{ "/proc/sys/net/ipv4/ping_group_range", "0 2147483647" },
        // For the links made from here on: `eth0` gets no IPv6, `lo` keeps its ::1.
        .{ "/proc/sys/net/ipv6/conf/default/disable_ipv6", "1" },
    };
    for (sysctls) |kv| if (!writeSysctl(arena, kv[0], kv[1])) return fail("set a sysctl", .ACCES);
    const flags: linux.O = .{ .ACCMODE = .RDONLY, .CREAT = true, .CLOEXEC = true };
    const file = linux.open(z(arena, path), flags, 0o444);
    if (linux.errno(file) != .SUCCESS) return fail("make the namespace's file", linux.errno(file));
    _ = linux.close(@intCast(file));
    const kept = linux.mount("/proc/self/ns/net", z(arena, path), null, linux.MS.BIND, 0);
    if (linux.errno(kept) != .SUCCESS) return fail("keep the namespace", linux.errno(kept));
    const ns = linux.open("/proc/self/ns/net", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(ns) != .SUCCESS) return fail("open the namespace", linux.errno(ns));
    if (linux.getppid() != parent) return fail("find the runner that holds the slot's lock", .SRCH);
    host.deleteVeth(slot);
    // Again: the delete may have waited for the kernel's lock for link changes, and the runner
    // may have died meanwhile.
    if (linux.getppid() != parent) return fail("find the runner that holds the slot's lock", .SRCH);
    host.addVeth(slot, @intCast(ns), mac, true) catch return fail("make the veth pair", .INVAL);
    // The port has no IPv6 (before it is up: no link-local address is made, and a frame handed
    // up on it, to any address of the host's, reaches no socket). The sysctl is the host's: a
    // step into its namespace and back. Fatal: it is a layer that nothing else of the port's
    // IPv6 has (the ingress rule below is best-effort).
    const port_ipv6 = std.fmt.allocPrint(arena, "/proc/sys/net/ipv6/conf/zrh{d}/disable_ipv6", .{slot}) catch return fail("a path", .NOMEM);
    if (linux.errno(linux.setns(host_ns, linux.CLONE.NEWNET)) != .SUCCESS) return fail("enter the host's namespace", .PERM);
    const wrote = writeSysctl(arena, port_ipv6, "1");
    if (linux.errno(linux.setns(std.math.lossyCast(linux.fd_t, ns), linux.CLONE.NEWNET)) != .SUCCESS) return fail("go back to the job's namespace", .PERM);
    if (!wrote) return fail("turn IPv6 off on the job's port", .ACCES);
    switch (guard.dropLinkLocal(slot)) {
        .made => {},
        .unsupported => |e| logfmt.warn("netdev_linklocal_drop_unsupported", "slot={d} err={t}", .{ slot, e }),
        .failed => |why| {
            const what = std.fmt.allocPrint(arena, "drop the port's link-local frames: {s}", .{why}) catch "drop the port's link-local frames";
            return fail(what, .INVAL);
        },
    }
    host.upPort(slot) catch return fail("bring the port up", .INVAL);
    job.configureJob(subnet, slot) catch return fail("configure the job's network", .INVAL);
    return 0;
}

/// A random unicast, locally administered MAC address: the job's end of its veth (`addVeth`).
fn randomMac() ?[6]u8 {
    var mac: [6]u8 = undefined;
    var got: usize = 0;
    while (got < mac.len) {
        const n = linux.getrandom(mac[got..].ptr, mac.len - got, 0);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS) return null;
        got += n;
    }
    mac[0] = (mac[0] & 0xfe) | 0x02;
    return mac;
}

/// Whether a sysctl already has `value`: writing it again is a request to the kernel for nothing,
/// and its IPv6 ones wait for the lock that link changes take.
fn sysctlIs(arena: Allocator, path: []const u8, value: []const u8) bool {
    const fd = linux.open(z(arena, path), .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    const f: linux.fd_t = std.math.cast(linux.fd_t, fd) orelse return false;
    defer _ = linux.close(f);
    var buf: [8]u8 = undefined;
    const n = linux.read(f, &buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return false;
    return std.mem.eql(u8, std.mem.trim(u8, buf[0..n], " \n"), value);
}

/// A small /proc file's text, its trailing newline dropped; null when it cannot be read.
fn readSmall(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    const f: linux.fd_t = std.math.cast(linux.fd_t, fd) orelse return null;
    defer _ = linux.close(f);
    const n = linux.read(f, buf.ptr, buf.len);
    if (linux.errno(n) != .SUCCESS) return null;
    return std.mem.trim(u8, buf[0..n], " \n");
}

/// Writes a sysctl; true when it took, or when the kernel has no such file under an IPv6 that is
/// off altogether (`ipv6.disable=1`), where there is nothing to turn off.
pub fn writeSysctl(arena: Allocator, path: []const u8, value: []const u8) bool {
    const fd = linux.open(z(arena, path), .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) == .NOENT and std.mem.indexOf(u8, path, "/ipv6/") != null) return true;
    if (linux.errno(fd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(fd));
    const n = linux.write(@intCast(fd), value.ptr, value.len);
    return linux.errno(n) == .SUCCESS;
}

fn fail(what: []const u8, e: linux.E) u8 {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "native net: {s} failed ({s})\n", .{
        what,
        @tagName(e),
    }) catch
        "native net: failed\n";
    _ = linux.write(2, msg.ptr, msg.len);
    return 1;
}

fn z(arena: Allocator, s: []const u8) [*:0]const u8 {
    const out: [:0]const u8 = arena.dupeSentinel(u8, s, 0) catch "";
    return out.ptr;
}

/// An rtnetlink socket in the network namespace the calling thread was in when it was opened,
/// with a datagram socket of that namespace for looking links up by name (`index`). A socket stays
/// in the namespace it was made in, whichever the thread moves to: `upMain` holds one for the
/// host's and one for the job's.
pub const Socket = struct {
    fd: linux.fd_t,
    ioctl_fd: linux.fd_t,
    seq: u32 = 1,

    pub fn open() !Socket {
        const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.RAW | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.NetlinkSocket;
        const dgram = linux.socket(linux.AF.INET, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(dgram) != .SUCCESS) {
            _ = linux.close(@intCast(rc));
            return error.NetlinkSocket;
        }
        return .{ .fd = @intCast(rc), .ioctl_fd = @intCast(dgram) };
    }

    pub fn close(s: *Socket) void {
        _ = linux.close(s.fd);
        _ = linux.close(s.ioctl_fd);
    }

    /// Sends one request and reads its acknowledgement: the kernel's errno, `.SUCCESS` for none.
    fn request(s: *Socket, msg: *Message) linux.E {
        s.seq += 1;
        msg.finish(s.seq);
        const sent = linux.sendto(s.fd, msg.buf[0..msg.len].ptr, msg.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return linux.errno(sent);
        var buf: [4096]u8 align(4) = undefined;
        while (true) {
            const n = linux.recvfrom(s.fd, &buf, buf.len, 0, null, null);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) return linux.errno(n);
            var off: usize = 0;
            while (off + @sizeOf(linux.nlmsghdr) <= n) {
                const h: *const linux.nlmsghdr = @ptrCast(@alignCast(&buf[off]));
                if (h.seq == s.seq and h.type == .ERROR) {
                    const at = off + @sizeOf(linux.nlmsghdr);
                    const code: *const i32 = @ptrCast(@alignCast(&buf[at]));
                    if (code.* == 0) return .SUCCESS;
                    return @fromBackingInt(@intCast(@as(u16, @intCast(-code.*))));
                }
                off += std.mem.alignForward(usize, h.len, 4);
                if (h.len == 0) break;
            }
        }
    }

    /// A link's index in the socket's namespace, or null when there is none of that name.
    pub fn index(s: *Socket, name: []const u8) ?i32 {
        var req: extern struct { name: [16]u8, index: i32, pad: [20]u8 } = .{
            .name = @splat(0),
            .index = 0,
            .pad = @splat(0),
        };
        @memcpy(req.name[0..name.len], name);
        const siocgifindex = 0x8933;
        if (linux.errno(linux.ioctl(s.ioctl_fd, siocgifindex, @intFromPtr(&req))) != .SUCCESS)
            return null;
        return req.index;
    }

    /// Makes the bridge, gives it the gateway's address and brings it up; none of it is an error
    /// when it is there already.
    pub fn ensureBridge(s: *Socket, subnet: Subnet) !void {
        // Every request below takes the kernel's one lock for link changes, which seven jobs
        // starting together queue for, so a bridge that is as wanted (the usual case) is only
        // read, which takes none.
        const ready = s.bridgeReady(subnet);
        if (ready and s.bridgeNoLinkLocalLearn()) return;
        if (!ready) {
            var m: Message = .init(.RTM_NEWLINK, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
            m.ifinfo(0, 0);
            m.attrString(ifla_ifname, bridge);
            const info = m.begin(ifla_linkinfo);
            m.attrString(ifla_info_kind, "bridge");
            m.end(info);
            try expect(s.request(&m), true);
        }
        const i = s.index(bridge) orelse return error.NoBridge;
        // Frames to 01:80:c2:00:00:0X are handled before the bridge's netfilter hooks (the jobs'
        // pins are on them) and learned from like any other, unless the bridge is told not to
        // (#616): a bridge a runner of an earlier version made is set here too. A kernel that cannot
        // is logged, not fatal.
        var opt: Message = .init(.RTM_NEWLINK, 0);
        opt.ifinfo(i, 0);
        const info = opt.begin(ifla_linkinfo);
        opt.attrString(ifla_info_kind, "bridge");
        const data = opt.begin(ifla_info_data);
        opt.attrBytes(ifla_br_multi_boolopt, std.mem.asBytes(&BoolOpt{ .optval = 1 << br_boolopt_no_ll_learn, .optmask = 1 << br_boolopt_no_ll_learn }));
        opt.end(data);
        opt.end(info);
        // Best-effort: the port's own settings already stop learning from link-local frames, this
        // is the second layer, and an older kernel (before 5.12) has no such option.
        const set = s.request(&opt);
        if (set != .SUCCESS) {
            if (!optionUnsupported(set)) return error.Netlink;
            logfmt.warn("bridge_no_linklocal_learn_unsupported", "bridge=" ++ bridge ++ " err={t}", .{set});
        }
        if (ready) return;
        try s.addAddress(i, subnet.gateway(), subnet.prefix);
        try s.up(i);
    }

    /// Whether the bridge has `BR_BOOLOPT_NO_LL_LEARN` set, read from the kernel (a read takes no
    /// lock for link changes); false when it cannot be told.
    fn bridgeNoLinkLocalLearn(s: *Socket) bool {
        const i = s.index(bridge) orelse return false;
        var m: Message = .init(.RTM_GETLINK, 0);
        m.flags = linux.NLM_F_REQUEST;
        m.ifinfo(i, 0);
        m.finish(s.seq + 1);
        s.seq += 1;
        const sent = linux.sendto(s.fd, m.buf[0..m.len].ptr, m.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return false;
        var buf: [8192]u8 align(4) = undefined;
        const n = linux.recvfrom(s.fd, &buf, buf.len, 0, null, null);
        if (linux.errno(n) != .SUCCESS) return false;
        const hdr_len = @sizeOf(linux.nlmsghdr) + @sizeOf(IfInfoMsg);
        if (n < hdr_len) return false;
        const found = findAttr(buf[hdr_len..n], &.{ ifla_linkinfo, ifla_info_data, ifla_br_multi_boolopt }) orelse return false;
        if (found.len < @sizeOf(BoolOpt)) return false;
        const opt = std.mem.bytesToValue(BoolOpt, found[0..@sizeOf(BoolOpt)]);
        const bit = 1 << br_boolopt_no_ll_learn;
        return opt.optmask & bit != 0 and opt.optval & bit != 0;
    }

    /// Whether the bridge is up and has the gateway's address with the subnet's prefix.
    fn bridgeReady(s: *Socket, subnet: Subnet) bool {
        const siocgifflags = 0x8913;
        const siocgifaddr = 0x8915;
        const siocgifnetmask = 0x891b;
        var req: extern struct { name: [16]u8, data: [24]u8 } = .{ .name = @splat(0), .data = @splat(0) };
        @memcpy(req.name[0..bridge.len], bridge);
        if (linux.errno(linux.ioctl(s.ioctl_fd, siocgifflags, @intFromPtr(&req))) != .SUCCESS) return false;
        if (std.mem.readInt(u16, req.data[0..2], .little) & iff_up == 0) return false;
        if (linux.errno(linux.ioctl(s.ioctl_fd, siocgifaddr, @intFromPtr(&req))) != .SUCCESS) return false;
        if (!std.mem.eql(u8, req.data[4..8], &subnet.gateway())) return false;
        if (linux.errno(linux.ioctl(s.ioctl_fd, siocgifnetmask, @intFromPtr(&req))) != .SUCCESS) return false;
        return @popCount(std.mem.readInt(u32, req.data[4..8], .big)) == subnet.prefix;
    }

    /// Makes the veth pair of slot `n`, its job's end in the namespace `netns` (a file
    /// descriptor) and named `eth0` there, its host's end on the bridge, isolated
    /// (`IFLA_BRPORT_ISOLATED`: the bridge forwards nothing between two isolated ports, so one
    /// job cannot reach another's address), and down. The job's end has the MAC `mac`; the port is left down (`upPort`); with
    /// `fdb_guard` the port learns no source addresses (`IFLA_BRPORT_LEARNING` off, so a job's
    /// frames cannot add entries to the bridge's table or move another job's), floods no unknown
    /// unicast (`IFLA_BRPORT_UNICAST_FLOOD` off: nothing is unknown, the one address behind the
    /// port is a static entry of the bridge's table), and the entry is made before the port is up
    /// (#616). The entry goes with the port when the veth is deleted.
    pub fn addVeth(s: *Socket, slot: u32, netns: linux.fd_t, mac: [6]u8, fdb_guard: bool) !void {
        var buf: [16]u8 = undefined;
        const host = hostLink(&buf, slot);
        var m: Message = .init(.RTM_NEWLINK, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
        m.ifinfo(0, 0);
        m.attrString(ifla_ifname, host);
        const info = m.begin(ifla_linkinfo);
        m.attrString(ifla_info_kind, "veth");
        const data = m.begin(ifla_info_data);
        const peer = m.begin(veth_info_peer);
        m.ifinfo(0, 0);
        m.attrString(ifla_ifname, "eth0");
        m.attrBytes(ifla_address, &mac);
        m.attrU32(ifla_net_ns_fd, @intCast(netns));
        m.end(peer);
        m.end(data);
        m.end(info);
        try expect(s.request(&m), false);
        const i = s.index(host) orelse return error.NoVeth;
        const b = s.index(bridge) orelse return error.NoBridge;
        var master: Message = .init(.RTM_NEWLINK, 0);
        master.ifinfo(i, 0);
        master.attrU32(ifla_master, @intCast(b));
        try expect(s.request(&master), false);
        var iso: Message = .init(.RTM_SETLINK, 0);
        iso.put(IfInfoMsg, .{ .family = af_bridge, .index = i });
        const protinfo = iso.begin(ifla_protinfo | nla_f_nested);
        iso.attrBytes(ifla_brport_isolated, &.{1});
        if (fdb_guard) {
            iso.attrBytes(ifla_brport_learning, &.{0});
            iso.attrBytes(ifla_brport_unicast_flood, &.{0});
        }
        iso.end(protinfo);
        try expect(s.request(&iso), false);
        if (fdb_guard) {
            // `bridge fdb add <mac> dev <port> master static`: not local (a frame for it is not
            // passed up to the host), and exclusive: a MAC that is another slot's entry already
            // fails the job's network, and does not move that entry.
            var fdb: Message = .init(.RTM_NEWNEIGH, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
            fdb.put(NdMsg, .{ .family = af_bridge, .index = i, .state = nud_noarp, .flags = ntf_master });
            fdb.attrBytes(nda_lladdr, &mac);
            try expect(s.request(&fdb), false);
        }
    }

    /// Brings slot `n`'s host-side port up (`addVeth` leaves it down, for what must be in place first).
    pub fn upPort(s: *Socket, slot: u32) !void {
        var buf: [16]u8 = undefined;
        try s.up(s.index(hostLink(&buf, slot)) orelse return error.NoVeth);
    }

    /// Removes slot `n`'s veth pair (both ends go with the host's); none there is no error.
    pub fn deleteVeth(s: *Socket, slot: u32) void {
        var buf: [16]u8 = undefined;
        if (!linkExists(hostLink(&buf, slot))) return;
        const i = s.index(hostLink(&buf, slot)) orelse return;
        var m: Message = .init(.RTM_DELLINK, 0);
        m.ifinfo(i, 0);
        switch (s.request(&m)) {
            // Gone meanwhile: what was wanted.
            .SUCCESS, .NODEV => {},
            else => |e| logfmt.warn("veth_not_deleted", "slot={d} err={t}", .{ slot, e }),
        }
    }

    /// Inside a job's namespace: `lo` and `eth0` up, `lo` with `lo_ipv6` too, `eth0` with slot
    /// `n`'s address, and the default route through the bridge.
    pub fn configureJob(s: *Socket, subnet: Subnet, slot: u32) !void {
        const lo = s.index("lo") orelse return error.NoLoopback;
        try s.up(lo);
        try s.addLoopbackIpv6(lo);
        const eth = s.index("eth0") orelse return error.NoVeth;
        try s.addAddress(eth, subnet.jobAddress(slot), subnet.prefix);
        try s.up(eth);
        try s.defaultRoute(subnet.gateway());
    }

    /// The default route, through `gw`.
    fn defaultRoute(s: *Socket, gw: [4]u8) !void {
        var m: Message = .init(.RTM_NEWROUTE, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
        m.put(RtMsg, .{});
        m.attrBytes(rta_gateway, &gw);
        try expect(s.request(&m), false);
    }

    /// Service `n`'s veth pair (`serviceUp`): `zs<n>` in the socket's namespace (the job's), its
    /// peer `eth0` made in the namespace `netns` (a file descriptor, the service's), both down.
    fn addServiceVeth(s: *Socket, n: u32, netns: linux.fd_t) !void {
        var buf: [16]u8 = undefined;
        var m: Message = .init(.RTM_NEWLINK, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
        m.ifinfo(0, 0);
        m.attrString(ifla_ifname, serviceLink(&buf, n));
        const info = m.begin(ifla_linkinfo);
        m.attrString(ifla_info_kind, "veth");
        const data = m.begin(ifla_info_data);
        const peer = m.begin(veth_info_peer);
        m.ifinfo(0, 0);
        m.attrString(ifla_ifname, "eth0");
        m.attrU32(ifla_net_ns_fd, std.math.cast(u32, netns) orelse return error.Netlink);
        m.end(peer);
        m.end(data);
        m.end(info);
        try expect(s.request(&m), false);
    }

    /// `lo` up, with `lo_ipv6` as a root runner's job has it (`configureJob`): a rootless
    /// job's network has nothing else of the socket's to make (`rootless_net.zig`; slirp4netns
    /// makes its `tap0`).
    pub fn upLoopback(s: *Socket) !void {
        const lo = s.index("lo") orelse return error.NoLoopback;
        try s.up(lo);
        try s.addLoopbackIpv6(lo);
    }

    /// `lo_ipv6` on the job's `lo`. Where the kernel has no IPv6 (`ipv6.disable=1`) or `lo` has
    /// it off, `lo` has no ::1 either, `localhost` is 127.0.0.1 alone, and there is nothing to add.
    fn addLoopbackIpv6(s: *Socket, lo: i32) !void {
        var m: Message = .init(.RTM_NEWADDR, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
        m.put(IfAddrMsg, .{
            .family = linux.AF.INET6,
            .prefixlen = 128,
            .flags = ifa_f_nodad,
            .index = std.math.cast(u32, lo) orelse return error.Netlink,
        });
        m.attrBytes(ifa_local, &lo_ipv6);
        switch (s.request(&m)) {
            .SUCCESS, .EXIST, .AFNOSUPPORT, .ACCES => {},
            else => |e| {
                std.log.debug("rtnetlink: {s}", .{@tagName(e)});
                return error.Netlink;
            },
        }
    }

    fn addAddress(s: *Socket, i: i32, addr: [4]u8, prefix: u8) !void {
        var m: Message = .init(.RTM_NEWADDR, linux.NLM_F_CREATE | linux.NLM_F_EXCL);
        m.put(IfAddrMsg, .{ .index = @intCast(i), .prefixlen = prefix });
        m.attrBytes(ifa_local, &addr);
        m.attrBytes(ifa_address, &addr);
        try expect(s.request(&m), true);
    }

    fn up(s: *Socket, i: i32) !void {
        var m: Message = .init(.RTM_NEWLINK, 0);
        m.ifinfo(i, iff_up);
        try expect(s.request(&m), false);
    }
};

fn expect(e: linux.E, exist_ok: bool) !void {
    if (e == .SUCCESS or (exist_ok and e == .EXIST)) return;
    std.log.debug("rtnetlink: {s}", .{@tagName(e)});
    return error.Netlink;
}

const ifla_address = 1;
const ifla_br_multi_boolopt = 46;
const br_boolopt_no_ll_learn = 0;
/// `struct br_boolopt_multi`.
const BoolOpt = extern struct { optval: u32, optmask: u32 };
const ifla_ifname = 3;
const ifla_master = 10;
const ifla_protinfo = 12;
const ifla_brport_learning = 8;
const ifla_brport_unicast_flood = 9;
const ifla_brport_isolated = 33;
const nda_lladdr = 2;
/// `NUD_NOARP`: a static entry. `NUD_PERMANENT` (0x80) is a local one, the bridge's own address:
/// the bridge passes a frame for it up to the host, not on to the port.
const nud_noarp = 0x40;
const ntf_master = 0x04;
const nla_f_nested = 0x8000;
const af_bridge = 7;
const ifla_linkinfo = 18;
const ifla_net_ns_fd = 28;
const ifla_info_kind = 1;
const ifla_info_data = 2;
const veth_info_peer = 1;
const ifa_address = 1;
const ifa_local = 2;
const ifa_f_nodad = 0x02;
/// An IPv6 address of the job's `lo` besides ::1 (fe80::1/128, link-local), which leads nowhere:
/// it is there for glibc's `AI_ADDRCONFIG`, which counts any IPv6 address but ::1 as IPv6
/// configured. Without one (the job's `eth0` has no IPv6), a client's `localhost` is 127.0.0.1
/// alone while a server's, asked with no hints, is ::1 first: Node's `server.listen(port,
/// 'localhost')` then listens on ::1 and `net.connect(port, 'localhost')` is refused at
/// 127.0.0.1. GitHub's runner has eth0's link-local address, so both get ::1 there.
const lo_ipv6 = [16]u8{ 0xfe, 0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
const rta_gateway = 5;
const iff_up = 1;

const IfInfoMsg = extern struct {
    family: u8 = 0,
    pad: u8 = 0,
    type: u16 = 0,
    index: i32 = 0,
    flags: u32 = 0,
    change: u32 = 0,
};

const NdMsg = extern struct {
    family: u8 = 0,
    pad1: u8 = 0,
    pad2: u16 = 0,
    index: i32 = 0,
    state: u16 = 0,
    flags: u8 = 0,
    type: u8 = 0,
};

const IfAddrMsg = extern struct {
    family: u8 = linux.AF.INET,
    prefixlen: u8,
    flags: u8 = 0,
    scope: u8 = 0,
    index: u32,
};

/// A default route in the main table, as `ip route add default via ...` sends it.
const RtMsg = extern struct {
    family: u8 = linux.AF.INET,
    dst_len: u8 = 0,
    src_len: u8 = 0,
    tos: u8 = 0,
    table: u8 = 254,
    protocol: u8 = 3,
    scope: u8 = 0,
    type: u8 = 1,
    flags: u32 = 0,
};

/// Whether the kernel's answer to setting the bridge's `no_linklocal_learn` says it has no such
/// option (one before 5.12 answers `EOPNOTSUPP` or `EINVAL`), which `ensureBridge` carries on past:
/// any other answer fails the job's network.
fn optionUnsupported(e: linux.E) bool {
    return e == .OPNOTSUPP or e == .INVAL;
}

test "an older kernel's answer to the bridge option is carried on past, any other is not" {
    try std.testing.expect(optionUnsupported(.OPNOTSUPP));
    try std.testing.expect(optionUnsupported(.INVAL));
    try std.testing.expect(!optionUnsupported(.PERM));
    try std.testing.expect(!optionUnsupported(.NODEV));
    try std.testing.expect(!optionUnsupported(.NOMEM));
}

/// The payload of the attribute reached by nesting `path` (each but the last a nested one) in the
/// attributes `buf` holds.
fn findAttr(buf: []const u8, path: []const u16) ?[]const u8 {
    var off: usize = 0;
    while (off + @sizeOf(linux.rtattr) <= buf.len) {
        const len = std.mem.readInt(u16, buf[off..][0..2], .little);
        const kind = std.mem.readInt(u16, buf[off + 2 ..][0..2], .little) & 0x3fff;
        if (len < @sizeOf(linux.rtattr) or off + len > buf.len) return null;
        const payload = buf[off + @sizeOf(linux.rtattr) .. off + len];
        if (kind == path[0]) return if (path.len == 1) payload else findAttr(payload, path[1..]);
        off += std.mem.alignForward(usize, len, 4);
    }
    return null;
}

/// One netlink request being built: a header, a fixed part, then attributes, nested ones with
/// `begin` and `end`.
const Message = struct {
    /// Zeroed: `put` and `attrBytes` round to 4 bytes, and the kernel is sent those pad bytes too
    /// (Valgrind's memcheck reported them uninitialised in `ensureBridge`'s request).
    buf: [1024]u8 align(4) = @splat(0),
    len: usize = @sizeOf(linux.nlmsghdr),
    type: linux.NetlinkMessageType,
    flags: u16,

    fn init(t: linux.NetlinkMessageType, flags: u16) Message {
        return .{ .type = t, .flags = linux.NLM_F_REQUEST | linux.NLM_F_ACK | flags };
    }

    fn put(m: *Message, comptime T: type, v: T) void {
        const bytes = std.mem.asBytes(&v);
        @memcpy(m.buf[m.len..][0..bytes.len], bytes);
        m.len = std.mem.alignForward(usize, m.len + bytes.len, 4);
    }

    fn ifinfo(m: *Message, i: i32, flags: u32) void {
        m.put(IfInfoMsg, .{ .index = i, .flags = flags, .change = if (flags != 0) flags else 0 });
    }

    fn attrBytes(m: *Message, t: u16, data: []const u8) void {
        const hdr: linux.rtattr = .{
            .len = @intCast(@sizeOf(linux.rtattr) + data.len),
            .type = .{ .link = @fromBackingInt(@intCast(t)) },
        };
        @memcpy(m.buf[m.len..][0..@sizeOf(linux.rtattr)], std.mem.asBytes(&hdr));
        @memcpy(m.buf[m.len + @sizeOf(linux.rtattr) ..][0..data.len], data);
        m.len = std.mem.alignForward(usize, m.len + hdr.len, 4);
    }

    fn attrString(m: *Message, t: u16, s: []const u8) void {
        var term: [32]u8 = @splat(0);
        @memcpy(term[0..s.len], s);
        m.attrBytes(t, term[0 .. s.len + 1]);
    }

    fn attrU32(m: *Message, t: u16, v: u32) void {
        m.attrBytes(t, std.mem.asBytes(&v));
    }

    fn begin(m: *Message, t: u16) usize {
        const at = m.len;
        m.attrBytes(t, &.{});
        return at;
    }

    fn end(m: *Message, at: usize) void {
        const len: u16 = @intCast(m.len - at);
        @memcpy(m.buf[at..][0..2], std.mem.asBytes(&len));
    }

    fn finish(m: *Message, seq: u32) void {
        const h: linux.nlmsghdr = .{
            .len = @intCast(m.len),
            .type = m.type,
            .flags = m.flags,
            .seq = seq,
            .pid = 0,
        };
        @memcpy(m.buf[0..@sizeOf(linux.nlmsghdr)], std.mem.asBytes(&h));
    }
};

/// An address and port of the host's own instance (a Gitea or Forgejo) that jobs may reach, and
/// nothing else of the host's: `addr` as the instance's URL names it. On the loopback, a job
/// reaches it at the bridge's address, where the runner forwards it (`gitea/reach.zig`).
pub const Reach = struct {
    addr: [4]u8,
    port: u16,

    pub fn loopback(r: Reach) bool {
        return r.addr[0] == 127;
    }
};

/// The most instances a runner lets its jobs reach: its own, and the address its tasks name.
pub const max_reach = 8;

var reach_list: [max_reach]Reach = undefined;
var reach_len: usize = 0;
var reach_mu: std.atomic.Mutex = .unlocked;

/// Lets jobs reach `r` from now on: the next job's rules (`natRules`) carry it. False when the
/// list is full. Called by a Gitea or Forgejo runner for its instance's address, and for the one
/// its tasks name (`github.server_url`), which may be another (a tailnet name for the same host).
pub fn allow(r: Reach) bool {
    while (!reach_mu.tryLock()) std.atomic.spinLoopHint();
    defer reach_mu.unlock();
    for (reach_list[0..reach_len]) |have| if (std.meta.eql(have, r)) return true;
    if (reach_len == max_reach) return false;
    reach_list[reach_len] = r;
    reach_len += 1;
    // Recorded for the host's other processes, whose rules would otherwise leave it out.
    nft.publishReach(linux.getpid(), reach_list[0..reach_len]);
    return true;
}

/// This process's instances and nameservers forgotten by the others: at its end (a pid that is
/// gone is ignored anyway).
pub fn forget() void {
    nft.forget(linux.getpid());
}

/// What `allow` was told, copied into `buf`.
pub fn allowed(buf: *[max_reach]Reach) []const Reach {
    while (!reach_mu.tryLock()) std.atomic.spinLoopHint();
    defer reach_mu.unlock();
    @memcpy(buf[0..reach_len], reach_list[0..reach_len]);
    return buf[0..reach_len];
}

/// What the runner needs from the host for its jobs' traffic to leave, and nothing more:
///
/// - IPv4 forwarding on. It is host-wide and stays on (other runners' jobs need it too); the
///   runner says so in its log when it turns it on, and warns when the host's FORWARD policy would
///   then route for anyone (ACCEPT, or no filter at all).
/// - The jobs' rules, over nftables netlink (`nft.zig`): their addresses masqueraded on the way
///   out; from `zr0` nothing into the host but replies, and nothing forwarded but out through the
///   host's uplinks (the interfaces of its default routes), so never to another job, to Docker's
///   containers or to the host's other networks; but DNS to the jobs' nameservers (`dns`,
///   `Resolver`), on port 53 only, wherever they are; and the one port of each instance `allow`
///   was told of (`Reach`); never to the private ranges around the host (`lan_blocked`) but
///   those `egress_allow` names (`RUNNER_NATIVE_EGRESS_ALLOW`); to `zr0` replies only. The host's
///   iptables-nft `FORWARD` and `DOCKER-USER` chains (Docker's and ufw's, whose policies drop)
///   accept the bridge's traffic and leave the deciding to the runner's table.
/// - To `zr0` from the host's own processes (`OUTPUT`), replies only, as routed traffic to it:
///   nothing reaches a job that the job did not ask for, its services' ports included (P6).
///
/// On failure, what went wrong.
pub fn natRules(
    arena: Allocator,
    io: std.Io,
    subnet: Subnet,
    ups: []const []const u8,
    dns: []const [4]u8,
    reach: []const Reach,
    egress_allow: []const Prefix,
) !?[]const u8 {
    if (ups.len == 0) return no_uplink_why;
    const fwd = (try readProcCancelable(arena, io, ip_forward_path)) orelse "0";
    const legacy = (try readProcCancelable(arena, io, ip_tables_names_path)) orelse "";
    const found = forwardFindings(fwd, nft.forwardPolicy(), legacy);
    if (found.forwarding_off) {
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ip_forward_path, .data = "1" }) catch |e| {
            // A cancel is the job's stop, not the host refusing: it is returned, never the reason.
            if (e == error.Canceled) return error.Canceled;
            return try std.fmt.allocPrint(arena, "cannot turn on IPv4 forwarding: {s}", .{
                @errorName(e),
            });
        };
        logfmt.warn("ip_forward_turned_on", "sysctl=net.ipv4.ip_forward value=1 detail={f}", .{
            logfmt.q("host-wide, for the jobs' NAT; it stays on (docs/native-backend.md)"),
        });
    }
    if (found.policy_accepts) logfmt.warn("forward_policy_accepts", "detail={f}", .{logfmt.q(policy_accepts_why)});
    if (found.legacy_tables) logfmt.warn("iptables_legacy_tables", "detail={f}", .{logfmt.q(legacy_tables_why)});
    return nft.apply(subnet, ups, dns, reach, egress_allow, linux.getpid());
}

pub const ip_forward_path = "/proc/sys/net/ipv4/ip_forward";
pub const ip_tables_names_path = "/proc/net/ip_tables_names";
pub const no_uplink_why = "the host has no default route for the jobs' traffic to leave by";
pub const policy_accepts_why = "the host's FORWARD policy is ACCEPT (or it has no filter), so " ++
    "with IPv4 forwarding on it routes for its neighbours; set it to DROP (the jobs' traffic has " ++
    "rules of its own)";
pub const legacy_tables_why = "this host has iptables-legacy tables (" ++ ip_tables_names_path ++
    "), which the jobs' nftables rules do not reach; a legacy FORWARD policy of DROP would cut " ++
    "the jobs' traffic";

/// What the host's forwarding set-up means for the jobs' network, found from what was read and
/// changing nothing: `natRules` warns of it and then acts, and `zig-runner --check` reports it
/// (`check.zig`). `ip_forward` is `ip_forward_path`'s text, `ip_tables_names` the legacy tables'
/// list (`ip_tables_names_path`, empty where the kernel has none).
pub const ForwardFindings = struct {
    /// IPv4 forwarding is off: `natRules` turns it on, host-wide, and it stays on.
    forwarding_off: bool,
    /// `policy_accepts_why`.
    policy_accepts: bool,
    /// `legacy_tables_why`: rules made with iptables-legacy are not nftables', so a legacy
    /// FORWARD policy of DROP would drop the jobs' traffic past the runner's accepts.
    legacy_tables: bool,
};

pub fn forwardFindings(ip_forward: []const u8, policy: nft.Policy, ip_tables_names: []const u8) ForwardFindings {
    return .{
        .forwarding_off = !std.mem.startsWith(u8, ip_forward, "1"),
        .policy_accepts = policy != .drop,
        .legacy_tables = std.mem.indexOf(u8, ip_tables_names, "filter") != null,
    };
}

test "the host's forwarding set-up is found from what was read" {
    const bare = forwardFindings("0\n", .none, "");
    try std.testing.expect(bare.forwarding_off and bare.policy_accepts and !bare.legacy_tables);
    const firewalled = forwardFindings("1\n", .drop, "");
    try std.testing.expect(!firewalled.forwarding_off and !firewalled.policy_accepts);
    try std.testing.expect(forwardFindings("1\n", .accept, "").policy_accepts);
    // Legacy tables matter when one is the filter table: nat alone leaves the jobs' traffic alone.
    try std.testing.expect(forwardFindings("1\n", .drop, "nat\nfilter\n").legacy_tables);
    try std.testing.expect(!forwardFindings("1\n", .drop, "nat\n").legacy_tables);
}

/// The host's uplinks: the interfaces of its IPv4 default routes (`/proc/net/route`), the bridge
/// left out.
pub fn uplinks(arena: Allocator, io: std.Io) ![]const []const u8 {
    const text = (try routeTable(arena, io)) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = routes(text);
    while (it.next()) |r| {
        if (r.dest != 0 or r.mask != 0 or std.mem.eql(u8, r.iface, bridge)) continue;
        for (out.items) |o| {
            if (std.mem.eql(u8, o, r.iface)) break;
        } else try out.append(arena, try arena.dupe(u8, r.iface));
    }
    return out.items;
}

/// Why the jobs' subnet cannot be used here: a route of the host's (an interface's network,
/// Docker's or podman's bridge, a VPN) other than the bridge's covers some of it. Null when none
/// does. Default routes are left out: everything overlaps them.
pub fn subnetClash(arena: Allocator, io: std.Io, subnet: Subnet) !?[]const u8 {
    return clashIn(arena, (try routeTable(arena, io)) orelse return null, subnet);
}

fn routeTable(arena: Allocator, io: std.Io) std.Io.Cancelable!?[]const u8 {
    return readProcCancelable(arena, io, "/proc/net/route");
}

/// A /proc file's contents, read to its end (up to 1 MiB): /proc reports its files' sizes as 0,
/// so a read sized by `stat` (`readFileAlloc`) gets nothing. A cancel cannot be returned here, so
/// it is re-armed for the caller's next cancelation point (std.Io delivers it once).
pub fn readProc(arena: Allocator, io: std.Io, path: []const u8) ?[]const u8 {
    return readProcCancelable(arena, io, path) catch {
        io.recancel();
        return null;
    };
}

/// `readProc`, with a cancel returned: the file is not missing, and nothing is to be decided as if
/// it were.
fn readProcCancelable(arena: Allocator, io: std.Io, path: []const u8) std.Io.Cancelable!?[]const u8 {
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch |e|
        return if (e == error.Canceled) error.Canceled else null;
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 1 << 20) {
        const n = f.readStreaming(io, &.{&buf}) catch |e| switch (e) {
            error.EndOfStream => break,
            error.Canceled => return error.Canceled,
            else => return null,
        };
        if (n == 0) break;
        out.appendSlice(arena, buf[0..n]) catch return null;
    }
    return out.items;
}

fn clashIn(arena: Allocator, text: []const u8, subnet: Subnet) !?[]const u8 {
    var it = routes(text);
    while (it.next()) |r| {
        if (r.mask == 0 or std.mem.eql(u8, r.iface, bridge)) continue;
        if (subnet.overlaps(r.dest, r.mask)) return try std.fmt.allocPrint(arena, "the jobs' " ++
            "subnet {f} (RUNNER_NATIVE_SUBNET) overlaps a route on {s}", .{ subnet, r.iface });
    }
    return null;
}

/// The lines of `/proc/net/route`: an interface, then its destination and mask as the kernel
/// prints a network-order address, in hex of the host's byte order.
fn routes(text: []const u8) RouteIterator {
    var lines = std.mem.splitScalar(u8, text, '\n');
    _ = lines.next();
    return .{ .lines = lines };
}

const Route = struct { iface: []const u8, dest: u32, mask: u32 };

const RouteIterator = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn next(it: *RouteIterator) ?Route {
        while (it.lines.next()) |line| {
            var f = std.mem.tokenizeAny(u8, line, " \t");
            var cols: [8][]const u8 = undefined;
            var n: usize = 0;
            while (f.next()) |c| : (n += 1) {
                if (n == cols.len) break;
                cols[n] = c;
            }
            if (n < cols.len) continue;
            const dest = std.fmt.parseInt(u32, cols[1], 16) catch continue;
            const mask = std.fmt.parseInt(u32, cols[7], 16) catch continue;
            return .{ .iface = cols[0], .dest = fromRouteHex(dest), .mask = fromRouteHex(mask) };
        }
        return null;
    }
};

/// An address as `/proc/net/route` prints it (a network-order word read in the host's order) in
/// host order.
fn fromRouteHex(v: u32) u32 {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, builtin.cpu.arch.endian());
    return std.mem.readInt(u32, &b, .big);
}

/// The resolver a job's steps get on a root runner, made from the host's as Docker makes a
/// container's on its default bridge: the host's /etc/resolv.conf with the nameservers a job's
/// network cannot reach left out (the loopback's, such as systemd-resolved's 127.0.0.53 stub, and
/// IPv6 ones, as the job has no IPv6), its search domains and options kept. Where that leaves
/// none, systemd-resolved's own list of upstream servers is tried, and then Docker's and
/// BuildKit's fallback, Google's public resolvers.
///
/// The nameservers it names are what the jobs' rules let through, on port 53 only, out of
/// whichever interface the host routes them by (`nft.zig`): Tailscale's MagicDNS (100.100.100.100
/// through `tailscale0`), a resolver on the LAN or on the host itself, none of them behind an
/// uplink. Read again for each job, so a host whose resolver changes while the runner runs
/// (Tailscale coming up) gives the next job the new one, and the rules follow
/// (`Backend.natRulesFor`).
pub const Resolver = struct {
    /// The job's /etc/resolv.conf.
    conf: []const u8,
    /// Its nameservers: IPv4, none on the loopback or in the jobs' subnet, at most `max_nameservers`.
    nameservers: []const [4]u8,
    /// The host's resolver named none a job can reach: these are the public fallback's.
    fallback: bool,
    /// The host's file it was made from; "" with only the fallback's.
    source: []const u8,
};

/// The host's resolver files, in the order they are tried: /etc/resolv.conf, then the upstream
/// servers systemd-resolved lists when /etc/resolv.conf names only its stub.
pub const resolv_paths = [_][]const u8{ "/etc/resolv.conf", "/run/systemd/resolve/resolv.conf" };

/// glibc's MAXNS: the resolver reads no more than three nameservers.
pub const max_nameservers = 3;

/// The job's resolver tries each query `retry_attempts` times, `retry_timeout` seconds apart
/// (glibc's and musl's `options timeout: attempts:`), unless its host's file says otherwise.
const retry_timeout = 2;
const retry_attempts = 5;

/// What Docker and BuildKit fall back to when the host names no nameserver a container can
/// reach.
pub const fallback_nameservers = [_][4]u8{ .{ 8, 8, 8, 8 }, .{ 8, 8, 4, 4 } };

/// The job's resolver from the first of `paths` that names a nameserver it can reach, else the
/// first readable one's search domains and options with the public fallback.
pub fn jobResolver(arena: Allocator, io: std.Io, paths: []const []const u8, subnet: Subnet) !Resolver {
    var first: ?Resolver = null;
    for (paths) |p| {
        // A cancel is not a file missing: taken for one, the job was given the public fallback.
        const text = std.Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(64 * 1024)) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => continue,
        };
        const r = try filterResolvConf(arena, text, subnet, p);
        if (!r.fallback) return r;
        if (first == null) first = r;
    }
    return first orelse try filterResolvConf(arena, "", subnet, "");
}

/// A host's resolv.conf for a job's network (`Resolver`): every line kept but the nameservers a
/// job cannot reach, and those past `max_nameservers`.
pub fn filterResolvConf(arena: Allocator, text: []const u8, subnet: Subnet, source: []const u8) !Resolver {
    var out: std.ArrayList(u8) = .empty;
    var kept: std.ArrayList([4]u8) = .empty;
    var has_timeout = false;
    var has_attempts = false;
    try out.print(arena, "# The host's resolver ({s}) for the job's network: only its IPv4 " ++
        "nameservers off the loopback (zig-runner).\n", .{if (source.len > 0) source else "none"});
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const key = words.next() orelse continue;
        if (std.mem.eql(u8, key, "nameserver")) {
            const addr = parseIp4(words.next() orelse continue) orelse continue;
            if (!reachableNameserver(addr, subnet) or kept.items.len == max_nameservers) continue;
            for (kept.items) |k| {
                if (std.mem.eql(u8, &k, &addr)) break;
            } else try kept.append(arena, addr);
            continue;
        }
        if (std.mem.eql(u8, key, "options")) while (words.next()) |opt| {
            has_timeout = has_timeout or std.mem.startsWith(u8, opt, "timeout:");
            has_attempts = has_attempts or std.mem.startsWith(u8, opt, "attempts:");
        };
        try out.print(arena, "{s}\n", .{line});
    }
    // A job has one nameserver where its host may have two (Tailscale's second is an IPv6 one), so
    // a query the first loses has no other to go to: glibc's default of two tries 5 s apart left a
    // job with "Could not resolve host" after 10 s for one lost packet. Shorter, more tries, the
    // same 10 s in all, and a host's own choice kept.
    if (!has_timeout or !has_attempts) try out.print(arena, "options{s}{s}\n", .{
        if (has_timeout) "" else std.fmt.comptimePrint(" timeout:{d}", .{retry_timeout}),
        if (has_attempts) "" else std.fmt.comptimePrint(" attempts:{d}", .{retry_attempts}),
    });
    const fallback = kept.items.len == 0;
    if (fallback) try kept.appendSlice(arena, &fallback_nameservers);
    for (kept.items) |a| try out.print(arena, "nameserver {d}.{d}.{d}.{d}\n", .{ a[0], a[1], a[2], a[3] });
    return .{ .conf = out.items, .nameservers = kept.items, .fallback = fallback, .source = source };
}

/// Whether a job's network can reach a nameserver at `addr`: not on the loopback (the host's own,
/// out of a job's namespace), not 0.0.0.0/8, and not in the jobs' subnet (the bridge's address,
/// where nothing of the host's answers a job, or another job's).
fn reachableNameserver(addr: [4]u8, subnet: Subnet) bool {
    if (addr[0] == 127 or addr[0] == 0) return false;
    return !subnet.overlaps(std.mem.readInt(u32, &addr, .big), ~@as(u32, 0));
}

/// A dotted IPv4 address, or null for anything else (an IPv6 address, a name).
pub fn parseIp4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    for (&out) |*b| {
        const part = parts.next() orelse return null;
        if (part.len == 0 or part.len > 3) return null;
        b.* = std.fmt.parseInt(u8, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return out;
}

test "a host's resolver for a job's network: loopback and IPv6 nameservers out, search and options kept" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const sub = Subnet.default;
    // Tailscale's, as razorbill has it: MagicDNS over IPv4 and IPv6.
    const ts = try filterResolvConf(arena, "# generated by tailscale\nnameserver 100.100.100.100\n" ++
        "nameserver fd7a:115c:a1e0::53\nsearch tail74f5b5.ts.net\n", sub, "/etc/resolv.conf");
    try std.testing.expect(!ts.fallback);
    try std.testing.expectEqual(@as(usize, 1), ts.nameservers.len);
    try std.testing.expectEqual([4]u8{ 100, 100, 100, 100 }, ts.nameservers[0]);
    try std.testing.expect(std.mem.indexOf(u8, ts.conf, "nameserver 100.100.100.100\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts.conf, "search tail74f5b5.ts.net\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, ts.conf, "fd7a") == null);
    // One nameserver left, so a lost query is retried sooner and more often than glibc's default.
    try std.testing.expect(std.mem.indexOf(u8, ts.conf, "options timeout:2 attempts:5\n") != null);
    // A host's own choice is kept, and only what it leaves out is added.
    const own = try filterResolvConf(arena, "nameserver 10.0.0.1\noptions edns0 timeout:1\n", sub, "x");
    try std.testing.expect(std.mem.indexOf(u8, own.conf, "options edns0 timeout:1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, own.conf, "options attempts:5\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, own.conf, "timeout:2") == null);
    const both = try filterResolvConf(arena, "nameserver 10.0.0.1\noptions timeout:3 attempts:1\n", sub, "x");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, both.conf, "options"));
    // systemd-resolved's stub: nothing reachable, so the fallback, with its options kept.
    const stub = try filterResolvConf(arena, "nameserver 127.0.0.53\noptions edns0 trust-ad\n" ++
        "search lan\n", sub, "/etc/resolv.conf");
    try std.testing.expect(stub.fallback);
    try std.testing.expectEqualSlices([4]u8, &fallback_nameservers, stub.nameservers);
    try std.testing.expect(std.mem.indexOf(u8, stub.conf, "options edns0 trust-ad\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, stub.conf, "127.0.0.53") == null);
    try std.testing.expect(std.mem.indexOf(u8, stub.conf, "nameserver 8.8.8.8\n") != null);
    // IPv6 only, the jobs' own subnet, 0.0.0.0 and a name: none reachable.
    const none = try filterResolvConf(arena, "nameserver ::1\nnameserver 2001:4860:4860::8888\n" ++
        "nameserver 10.211.0.1\nnameserver 0.0.0.0\nnameserver dns.example\n", sub, "x");
    try std.testing.expect(none.fallback);
    // At most three, each once; the order kept.
    const many = try filterResolvConf(arena, "nameserver 10.0.0.1\nnameserver 10.0.0.1\n" ++
        "nameserver 127.0.0.1\nnameserver 192.168.1.1\nnameserver 1.1.1.1\nnameserver 9.9.9.9\n", sub, "x");
    try std.testing.expectEqualSlices([4]u8, &.{ .{ 10, 0, 0, 1 }, .{ 192, 168, 1, 1 }, .{ 1, 1, 1, 1 } }, many.nameservers);
    try std.testing.expect(std.mem.indexOf(u8, many.conf, "9.9.9.9") == null);
    try std.testing.expectEqual(@as(?[4]u8, null), parseIp4("1.2.3"));
    try std.testing.expectEqual(@as(?[4]u8, null), parseIp4("1.2.3.256"));
    try std.testing.expectEqual(@as(?[4]u8, null), parseIp4("1.2.3.4.5"));
}

test "the job's resolver: the first file with a nameserver a job can reach, else the first one read" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const arena = a.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "stub", .data = "nameserver 127.0.0.53\nsearch lan\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "upstream", .data = "nameserver 192.168.1.1\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const stub = try std.fmt.allocPrint(arena, "{s}/stub", .{root});
    const upstream = try std.fmt.allocPrint(arena, "{s}/upstream", .{root});
    const missing = try std.fmt.allocPrint(arena, "{s}/missing", .{root});
    const r = try jobResolver(arena, io, &.{ missing, stub, upstream }, Subnet.default);
    try std.testing.expectEqualStrings(upstream, r.source);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 1 }, r.nameservers[0]);
    const only_stub = try jobResolver(arena, io, &.{stub}, Subnet.default);
    try std.testing.expect(only_stub.fallback);
    try std.testing.expect(std.mem.indexOf(u8, only_stub.conf, "search lan\n") != null);
    const nothing = try jobResolver(arena, io, &.{missing}, Subnet.default);
    try std.testing.expect(nothing.fallback);
    try std.testing.expectEqualStrings("", nothing.source);
}

test "slots' addresses and links" {
    const sub = Subnet.default;
    try std.testing.expectEqual([4]u8{ 10, 211, 0, 1 }, sub.gateway());
    try std.testing.expectEqual([4]u8{ 10, 211, 1, 2 }, sub.jobAddress(0));
    try std.testing.expectEqual([4]u8{ 10, 211, 1, 251 }, sub.jobAddress(249));
    const small = try Subnet.parse("192.168.64.0/23");
    try std.testing.expectEqual([4]u8{ 192, 168, 65, 251 }, small.jobAddress(max_slots - 1));
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("zrh7", hostLink(&buf, 7));
}

test "services' addresses: a /30 each in the link-local range, the job's end first, none on the loopback" {
    try std.testing.expectEqual([4]u8{ 169, 254, 42, 1 }, serviceGateway(0));
    try std.testing.expectEqual([4]u8{ 169, 254, 42, 2 }, serviceAddress(0));
    try std.testing.expectEqual([4]u8{ 169, 254, 42, 6 }, serviceAddress(1));
    try std.testing.expectEqual([4]u8{ 169, 254, 42, 253 }, serviceGateway(max_services - 1));
    try std.testing.expectEqual([4]u8{ 169, 254, 42, 254 }, serviceAddress(max_services - 1));
    // Never a job's or a host's: in the range the jobs' rules keep a job from beyond the host.
    var blocked = false;
    for (lan_blocked) |p| blocked = blocked or p.contains(serviceAddress(0));
    try std.testing.expect(blocked);
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("zs3", serviceLink(&buf, 3));
}

test "the jobs' subnet: what parses, and a clash with the host's routes" {
    try std.testing.expectEqual(Subnet.default, try Subnet.parse(Subnet.default_text));
    var text: [32]u8 = undefined;
    const printed = try std.fmt.bufPrint(&text, "{f}", .{Subnet.default});
    try std.testing.expectEqualStrings(Subnet.default_text, printed);
    const bad = [_][]const u8{
        "10.211.0.0",      "10.211.0.1/16", "10.211.0.0/24", "10.211.0.0/7", "10.211.0/16",
        "10.211.0.0.0/16", "10.256.0.0/16", "10.211.0.0/x",  "",
    };
    for (bad) |b| try std.testing.expectError(error.InvalidNativeSubnet, Subnet.parse(b));
    // podman's 10.88.0.0/16 and Docker's 172.17.0.0/16 on a little-endian host, a default route,
    // and the bridge's own route.
    const table =
        \\Iface Destination Gateway  Flags RefCnt Use Metric Mask  MTU Window IRTT
        \\wlp0s20f3 00000000 0101A8C0 0003 0 0 600 00000000 0 0 0
        \\podman0 0000580A 00000000 0001 0 0 0 0000FFFF 0 0 0
        \\docker0 000011AC 00000000 0001 0 0 0 0000FFFF 0 0 0
        \\zr0 0000D30A 00000000 0001 0 0 0 0000FFFF 0 0 0
        \\
    ;
    if (builtin.cpu.arch.endian() != .little) return;
    const a = std.testing.allocator;
    try std.testing.expect(try clashIn(a, table, Subnet.default) == null);
    const podman = (try clashIn(a, table, try Subnet.parse("10.88.0.0/16"))).?;
    defer a.free(podman);
    try std.testing.expect(std.mem.indexOf(u8, podman, "podman0") != null);
    // A wider subnet covering Docker's.
    const wide = (try clashIn(a, table, try Subnet.parse("172.16.0.0/12"))).?;
    defer a.free(wide);
    try std.testing.expect(std.mem.indexOf(u8, wide, "docker0") != null);
    var it = routes(table);
    try std.testing.expectEqualStrings("wlp0s20f3", it.next().?.iface);
    // The real table, read whole although /proc says it is empty: at least its header.
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const real = readProc(arena.allocator(), std.testing.io, "/proc/net/route").?;
    try std.testing.expect(std.mem.startsWith(u8, real, "Iface"));
}
