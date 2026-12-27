//! The jobs' NAT and firewall rules over nftables netlink (docs/native-backend.md, P5): a native
//! port of what P1 made with `iptables`, with no `nft` or `iptables` binary at runtime.
//!
//! The rules live in a table of the runner's own, `ip zig_runner`, replaced whole and atomically
//! (one netlink batch) whenever they are made:
//!
//! - `postrouting` (nat): the jobs' subnet masqueraded on its way out, not towards the bridge.
//! - `input` (filter): from the bridge, replies only, and DNS to the jobs' nameservers (`dns`
//!   below) where one is the host's own address. A job reaches no other service of the host's, at
//!   the bridge's address or any other.
//! - `forward` (filter): from the bridge, out through an uplink only (the interfaces of the host's
//!   default routes), so never to another job, to Docker's containers, or to another network the
//!   host routes to but does not leave by; to the bridge, replies only. The one exception is DNS:
//!   UDP and TCP to port 53 of the jobs' nameservers (`net.Resolver`, at most three IPv4
//!   addresses), out of whichever interface the host routes them by, so a resolver behind
//!   Tailscale (MagicDNS's 100.100.100.100 through `tailscale0`) or on another network of the
//!   host's answers a job, and nothing else there is reached. Out of an uplink, nothing to the
//!   private ranges around the host (`net.lan_blocked`: the LAN, a tailnet, cloud metadata) but
//!   the prefixes the operator allows (`RUNNER_NATIVE_EGRESS_ALLOW`): a job reaches the internet,
//!   not the router, a NAS or the other machines next to the host.
//! - The instances jobs may reach (`net.Reach`, a Gitea or Forgejo the runner serves): in `forward`
//!   and `input`, TCP from the bridge to that address and port, out of whichever interface leads
//!   there (a LAN, Tailscale) or to the host's own address. On the host's loopback an instance
//!   cannot be reached as it is named (the job's 127.0.0.1 is its own), and cannot be redirected
//!   to by the kernel (a reply from 127.0.0.1 may not leave by the bridge), so the runner listens
//!   on the bridge's address at the same port and forwards to it (`gitea/reach.zig`); `input`
//!   accepts that port at the bridge's address. A job reaches that one port and no other service
//!   of the host's. In `forward` the instance is matched by the connection's original destination
//!   (`ct original`), so that an instance in a Docker container with a published port on that
//!   address, whose packets Docker's DNAT has already sent on to the container's bridge, is
//!   reached too. The rule takes the connection's first direction only (`ct direction original`)
//!   and not a packet back to the bridge (`oifname != zr0`): a job's packet made up to look like a
//!   reply of another job's connection is un-NATed to that job and would leave by the bridge, and
//!   is dropped. So are packets with no connection (invalid, untracked), which have no original
//!   destination to match. What a job can reach through the rule is whatever the published port
//!   maps to (one container's port), by that address and port; a local REDIRECT, or a DNAT to a
//!   port of the host itself, reaches `input` and is matched there by the address and port as the
//!   job dialled them, which the NAT may have changed (not handled: Docker does neither). The
//!   instances are the host's runners' together (`mergedReach`, the file below), so a job reaches
//!   the instance another runner of the host serves too. So are the nameservers (`mergedDns`): a
//!   process's rules do not take away the DNS of another's running job, whose resolver may differ.
//!   What the rule does not do: it does not check a job's source address, which no rule here does
//!   (a job can send as another job's address on the shared bridge, in the first direction; #603).
//! - `output` (filter): to the bridge, replies only. No process of the host's reaches a job, its
//!   services' ports included (P6's `not_asked`).
//!
//! nftables runs every base chain on a hook, and a packet must be accepted by all of them: a drop
//! in ours holds whatever the host's other tables say, but an accept in ours cannot overturn a
//! drop in theirs. Docker and ufw make their rules with iptables, which on current distributions
//! writes into nftables' `ip filter` table (iptables-nft), and both set its FORWARD policy to drop.
//! So the jobs' traffic is also accepted in that table's `FORWARD` chain, and in `DOCKER-USER` on a
//! Docker host (the chain Docker leaves for others' rules): `-i zr0 -j ACCEPT` and `-o zr0 -j
//! ACCEPT`, which say no more than "the runner's table decides", since ours drops everything else
//! of the bridge's. They are written exactly as iptables-nft writes those rules (meta, cmp,
//! counter, immediate), so iptables, Docker and ufw read and keep them as their own; any other
//! form would make iptables call the table incompatible and refuse to change it. Rules there that
//! name the bridge are the runner's (P1's too, made by `iptables`): they are removed and made again
//! in the same batch, so the rules are never doubled and P1's are replaced.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const net = @import("net.zig");

/// The runner's table, in the `ip` family.
pub const table = "zig_runner";

/// The helper's subcommand that makes the rules in the caller's network namespace (`main.zig`
/// dispatches it): `zig-runner native-nft <subnet> [uplink...] [dns=<IPv4>...] [reach=<IPv4>:<port>...]
/// [allow=<prefix>...]`. The runner makes
/// them itself
/// (`net.natRules`); this is for the tests, which make them in a namespace of their own, and for
/// an operator making them ahead of the runner.
pub const command = "native-nft";

pub fn main(args: []const []const u8) u8 {
    if (args.len < 1) return fail("native nft: usage: native-nft <subnet> [uplink...] [dns=<IPv4>...] [reach=<IPv4>:<port>...] [allow=<prefix>...]");
    const subnet = net.Subnet.parse(args[0]) catch return fail("native nft: a subnet");
    var ups_buf: [16][]const u8 = undefined;
    var ups: std.ArrayList([]const u8) = .initBuffer(&ups_buf);
    var dns_buf: [net.max_nameservers][4]u8 = undefined;
    var dns: std.ArrayList([4]u8) = .initBuffer(&dns_buf);
    var reach_buf: [net.max_reach]net.Reach = undefined;
    var reach: std.ArrayList(net.Reach) = .initBuffer(&reach_buf);
    var allow_buf: [net.max_egress_allow]net.Prefix = undefined;
    var allow: std.ArrayList(net.Prefix) = .initBuffer(&allow_buf);
    for (args[1..]) |arg| {
        if (std.mem.cutPrefix(u8, arg, "allow=")) |text| {
            const p = net.Prefix.parse(text) catch return fail("native nft: an allow=<prefix>");
            allow.appendBounded(p) catch return fail("native nft: too many allowed prefixes");
        } else if (std.mem.cutPrefix(u8, arg, "reach=")) |text| {
            const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return fail("native nft: reach=<IPv4>:<port>");
            const a = net.parseIp4(text[0..colon]) orelse return fail("native nft: a reach address");
            const port = std.fmt.parseInt(u16, text[colon + 1 ..], 10) catch return fail("native nft: a reach port");
            reach.appendBounded(.{ .addr = a, .port = port }) catch return fail("native nft: too many instances");
        } else if (std.mem.cutPrefix(u8, arg, "dns=")) |addr| {
            const a = net.parseIp4(addr) orelse return fail("native nft: a nameserver");
            dns.appendBounded(a) catch return fail("native nft: too many nameservers");
        } else {
            if (arg.len == 0 or arg.len >= 16) return fail("native nft: an uplink");
            ups.appendBounded(arg) catch return fail("native nft: too many uplinks");
        }
    }
    if (apply(subnet, ups.items, dns.items, reach.items, allow.items, null)) |why| {
        var buf: [512]u8 = undefined;
        return fail(std.fmt.bufPrint(&buf, "native nft: {s}", .{why}) catch "native nft: failed");
    }
    return 0;
}

fn fail(msg: []const u8) u8 {
    _ = linux.write(2, msg.ptr, msg.len);
    _ = linux.write(2, "\n", 1);
    return 1;
}

/// Makes the rules for `subnet`, the host's `uplinks` and the jobs' nameservers `dns` (see the
/// file's comment), with the host's other processes' instances and nameservers (`reach_path`).
/// `record`: the process whose nameservers `dns` are, recorded for the others' rules (the runner's;
/// null for a helper's or a test's own namespace, whose would otherwise reach the host's rules). Null when they were made, else why not. A batch that fails because another
/// program changed a chain between the rules being read and replaced (Docker starting, ufw
/// reloading) is tried again after a pause of a random length that grows with each failure. The
/// runners of one host take turns (`lock_path`): each removes the rules the others read, and
/// eight of them starting together lost the rules to each other three times running, which
/// failed a native job's set-up.
pub fn apply(
    subnet: net.Subnet,
    uplinks: []const []const u8,
    dns: []const [4]u8,
    reach: []const net.Reach,
    allow: []const net.Prefix,
    record: ?linux.pid_t,
) ?[]const u8 {
    var sock = Socket.open() catch return "cannot open an nftables netlink socket";
    defer sock.close();
    // Held until `apply` returns. Without one (no /run, say), the retries are what is left.
    const lock = takeLock();
    defer if (lock) |fd| {
        _ = linux.close(fd);
    };
    if (record) |pid| recordOwn(pid, .dns, &.{}, dns);
    var merged_buf: [max_shared]net.Reach = undefined;
    const merged = mergedReach(reach, &merged_buf);
    var dns_buf: [max_shared_dns][4]u8 = undefined;
    const all_dns = mergedDns(dns, &dns_buf);
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const e = sock.replace(subnet, uplinks, all_dns, merged, allow) catch |err| return @errorName(err);
        switch (e) {
            .SUCCESS => return null,
            // A rule removed or a chain made under us: read again.
            .NOENT, .EXIST, .BUSY, .AGAIN => if (attempt < max_retries) {
                pause(attempt);
                continue;
            },
            else => {},
        }
        return explain(e);
    }
}

/// The rules of a rootless job's own network (`rootless_net.zig`), made by its helper in that
/// namespace, which only the job's user namespace owns: what may leave the job by slirp4netns,
/// which makes each connection from the host's network as the runner's user. As a root runner's
/// job (`ruleBatch`'s `forward` and `input`): its own loopback and its services' links
/// (`net.services_subnet`), DNS to its nameservers, the prefixes the operator allows, then nothing
/// in the private ranges around the host (`net.lan_blocked`, which holds slirp4netns's own
/// 10.0.2.2, the host's loopback, and 10.0.2.3) nor at the host's own addresses (`own`), and the
/// rest of the internet. The same for what the job's namespace forwards, its services' traffic
/// (#901), but that to a service, which `servicesRules` decides. Null when made, else why not. A
/// step cannot change them: its user namespace is a child of the owner's, so it has no capability
/// over this network.
pub fn jobEgress(dns: []const [4]u8, allow: []const net.Prefix, own: []const [4]u8) ?[]const u8 {
    var sock = Socket.open() catch return "cannot open an nftables netlink socket";
    defer sock.close();
    var buf: [48 * 1024]u8 align(4) = undefined;
    var b: Batch = .init(&buf, sock.seq);
    b.tableMsg(.NEWTABLE, linux.NLM_F_CREATE);
    b.baseChain("output", "filter", hook_output, priority_filter);
    b.baseChain("forward", "filter", hook_forward, priority_filter);
    for (Blocked.chains) |name| {
        b.chainNamed(name);
        const d = b.rule(table, name, linux.NLM_F_APPEND);
        b.counter();
        b.verdict(nf_drop);
        b.endRule(d);
    }
    var r = b.rule(table, "output", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, "lo\x00");
    b.verdict(nf_accept);
    b.endRule(r);
    for ([_][]const u8{ "output", "forward" }) |chain| {
        r = b.rule(table, chain, linux.NLM_F_APPEND);
        b.ifname(.oif, .eq, net.service_link_prefix);
        b.verdict(nf_accept);
        b.endRule(r);
        for (dns) |addr| for ([_]u8{ ipproto_udp, ipproto_tcp }) |proto| {
            r = b.rule(table, chain, linux.NLM_F_APPEND);
            b.payloadEq(nft_payload_network_header, 16, &addr);
            b.l4proto(proto);
            b.payloadEq(nft_payload_transport_header, 2, &.{ 0, 53 });
            b.verdict(nf_accept);
            b.endRule(r);
        };
        for (allow) |p| {
            r = b.rule(table, chain, linux.NLM_F_APPEND);
            b.destIn(p);
            b.verdict(nf_accept);
            b.endRule(r);
        }
        for (net.lan_blocked) |p| {
            r = b.rule(table, chain, linux.NLM_F_APPEND);
            b.destIn(p);
            b.goTo(Blocked.net_chain);
            b.endRule(r);
        }
        for (own) |a| {
            r = b.rule(table, chain, linux.NLM_F_APPEND);
            b.destIn(.{ .base = a, .len = 32 });
            b.goTo(Blocked.host_chain);
            b.endRule(r);
        }
    }
    const bytes = b.finish();
    if (b.overflow) return "the job's rules do not fit their batch";
    const e = sock.send(bytes, b.first_seq, b.seq, b.acks) catch |err| return @errorName(err);
    if (e == .SUCCESS) return null;
    return explain(e);
}

/// The packets of a job's that the rules dropped, for its `job-end:` line: what it sent to an
/// address it may not reach (`net.lan_blocked`, or no way out), and to the host itself.
pub const Blocked = struct {
    net: u64 = 0,
    host: u64 = 0,

    /// The chains a dropped packet goes through, `net`'s and `host`'s.
    const chains = [_][]const u8{ net_chain, host_chain };
    const net_chain = "drop_net";
    const host_chain = "drop_host";
    /// The sets that count a root runner's by the job's address: the jobs share the table.
    const sets = [_][]const u8{ net_set, host_set };
    const net_set = "blocked_net";
    const host_set = "blocked_host";

    fn both(counts: [2]?u64) ?Blocked {
        return .{ .net = counts[0] orelse return null, .host = counts[1] orelse return null };
    }
};

/// What the host's rules dropped of the job at `addr` since `forgetBlocked`; null when it cannot
/// be read (another version's table, say).
pub fn blockedOf(addr: [4]u8) ?Blocked {
    var sock = Socket.open() catch return null;
    defer sock.close();
    var counts: [2]?u64 = undefined;
    for (Blocked.sets, &counts) |set, *n| n.* = sock.setPackets(set, addr) catch null;
    return .both(counts);
}

/// The counts of `addr` start again from nothing: before a job has it.
pub fn forgetBlocked(addr: [4]u8) void {
    var sock = Socket.open() catch return;
    defer sock.close();
    // A batch each: an address with nothing counted is an error, which undoes its batch.
    for (Blocked.sets) |set| {
        var buf: [512]u8 align(4) = undefined;
        var b: Batch = .init(&buf, sock.seq);
        b.message(.DELSETELEM, 0);
        b.setElem(set, addr);
        b.endMsg();
        const bytes = b.finish();
        _ = sock.send(bytes, b.first_seq, b.seq, b.acks) catch return;
        sock.seq = b.seq + 1;
    }
}

/// What `jobEgress`'s rules dropped, read in the job's network namespace; null when it cannot be.
pub fn blockedHere() ?Blocked {
    var sock = Socket.open() catch return null;
    defer sock.close();
    var counts: [2]?u64 = undefined;
    for (Blocked.chains, &counts) |chain, *n| n.* = sock.chainPackets(chain) catch null;
    return .both(counts);
}

/// The table of a job's services' rules, in the job's network namespace.
pub const services_table = "zig_runner_services";

/// A job's services' rules (#901), made in the job's network namespace by each service's helper
/// as it makes the service's own (`net.serviceUp`), the table replaced whole in one transaction, so
/// helpers starting together make the same rules. Into a service, only what it answers and what
/// another service sends: nothing from beyond the job reaches one, as nothing reaches a job
/// (P6); a step's connections are the job's own, not forwarded. Out of the job, its services'
/// traffic as the job's address (masqueraded), under the job's own rules: the host's on a root
/// runner, `jobEgress`'s on a rootless one. Null when made, else why not.
pub fn servicesRules(subnet: net.Subnet) ?[]const u8 {
    var sock = Socket.open() catch return "cannot open an nftables netlink socket";
    defer sock.close();
    var buf: [8 * 1024]u8 align(4) = undefined;
    var b: Batch = .init(&buf, sock.seq);
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, services_table);
    b.tableNamed(.DELTABLE, 0, services_table);
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, services_table);
    b.baseChainIn(services_table, "forward", "filter", hook_forward, priority_filter);
    b.baseChainIn(services_table, "postrouting", "nat", hook_postrouting, priority_srcnat);
    const link = net.service_link_prefix;
    var r = b.rule(services_table, "forward", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, link);
    b.replies();
    b.verdict(nf_accept);
    b.endRule(r);
    r = b.rule(services_table, "forward", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, link);
    b.ifname(.iif, .eq, link);
    b.verdict(nf_accept);
    b.endRule(r);
    r = b.rule(services_table, "forward", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, link);
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
    r = b.rule(services_table, "postrouting", linux.NLM_F_APPEND);
    b.sourceIn(subnet);
    b.ifname(.oif, .neq, link);
    b.expr("masq");
    b.endExpr(b.begin(nfta_expr_data));
    b.endRule(r);
    const bytes = b.finish();
    if (b.overflow) return "the services' rules do not fit their batch";
    var attempt: u32 = 0;
    while (true) : (attempt += 1) {
        const e = sock.send(bytes, b.first_seq, b.seq, b.acks) catch |err| return @errorName(err);
        switch (e) {
            .SUCCESS => return null,
            // Another service's helper replacing the table at the same time.
            .NOENT, .EXIST, .BUSY, .AGAIN => if (attempt < max_retries) {
                pause(attempt);
                continue;
            },
            else => return explain(e),
        }
    }
}

/// Where the processes of one host record what their jobs need of the table they share (`apply`
/// replaces it whole), so that the rules one makes carry the others' too: the instances their jobs
/// may reach (`net.allow`), a line each `<pid> <IPv4> <port>`, and their jobs' nameservers (what
/// the runner's last `apply` was given), `<pid> dns <IPv4>`. A line of a process that is gone is
/// dropped. Read and written under `lock_path`. Without the directory (no /run/zig-runner) nothing
/// is shared. A runner from before the nameservers' lines skips them (`dns` is no address), and
/// drops them when it writes: until the newer one's next rules.
pub var reach_path: [:0]const u8 = "/run/zig-runner/reach";

/// The most lines kept, and the most instances the merged rules carry.
const max_shared = 32;
/// The most nameservers the merged rules carry: four processes' each.
const max_shared_dns = 4 * net.max_nameservers;

const Shared = struct {
    pid: linux.pid_t,
    what: union(enum) { reach: net.Reach, dns: [4]u8 },
};

/// `own` recorded as this process's (`pid`) instances, its old ones and every dead process's lines
/// dropped: what `net.allow` calls.
pub fn publishReach(pid: linux.pid_t, own: []const net.Reach) void {
    const lock = takeLock();
    defer if (lock) |fd| {
        _ = linux.close(fd);
    };
    recordOwn(pid, .reach, own, &.{});
}

/// Every line of this process's (`pid`) dropped, instances and nameservers: its end.
pub fn forget(pid: linux.pid_t) void {
    const lock = takeLock();
    defer if (lock) |fd| {
        _ = linux.close(fd);
    };
    recordOwn(pid, .all, &.{}, &.{});
}

/// The shared lines with `pid`'s of `kind` replaced by `reach` and `dns`, and dead processes'
/// dropped. Called with `lock_path` held.
fn recordOwn(pid: linux.pid_t, kind: enum { reach, dns, all }, reach: []const net.Reach, dns: []const [4]u8) void {
    var lines: [max_shared]Shared = undefined;
    const m = readShared(&lines);
    var n: usize = 0;
    for (lines[0..m]) |l| {
        const mine = l.pid == pid and switch (kind) {
            .all => true,
            .reach => l.what == .reach,
            .dns => l.what == .dns,
        };
        if (mine) continue;
        lines[n] = l;
        n += 1;
    }
    for (reach) |r| if (n < lines.len) {
        lines[n] = .{ .pid = pid, .what = .{ .reach = r } };
        n += 1;
    };
    for (dns) |d| if (n < lines.len) {
        lines[n] = .{ .pid = pid, .what = .{ .dns = d } };
        n += 1;
    };
    writeShared(lines[0..n]);
}

/// The lines of live processes, from `reach_path`.
fn readShared(out: *[max_shared]Shared) usize {
    const rc = linux.open(reach_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return 0;
    const fd = std.math.cast(linux.fd_t, rc) orelse return 0;
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    const got = linux.read(fd, &buf, buf.len);
    if (linux.errno(got) != .SUCCESS) return 0;
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, buf[0..got], '\n');
    while (it.next()) |line| {
        var f = std.mem.tokenizeScalar(u8, line, ' ');
        const pid = std.fmt.parseInt(linux.pid_t, f.next() orelse continue, 10) catch continue;
        const first = f.next() orelse continue;
        const what: @FieldType(Shared, "what") = if (std.mem.eql(u8, first, "dns"))
            .{ .dns = net.parseIp4(f.next() orelse continue) orelse continue }
        else
            .{ .reach = .{
                .addr = net.parseIp4(first) orelse continue,
                .port = std.fmt.parseInt(u16, f.next() orelse continue, 10) catch continue,
            } };
        if (!alive(pid) or n == out.len) continue;
        out[n] = .{ .pid = pid, .what = what };
        n += 1;
    }
    return n;
}

/// Whether a process `pid` exists: its /proc entry is there.
fn alive(pid: linux.pid_t) bool {
    if (pid <= 0) return false;
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "/proc/{d}", .{pid}) catch return false;
    buf[text.len] = 0;
    const path: [:0]const u8 = buf[0..text.len :0];
    return linux.errno(linux.access(path, 0)) == .SUCCESS;
}

fn writeShared(lines: []const Shared) void {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (lines) |l| switch (l.what) {
        .reach => |r| w.print("{d} {d}.{d}.{d}.{d} {d}\n", .{ l.pid, r.addr[0], r.addr[1], r.addr[2], r.addr[3], r.port }) catch return,
        .dns => |d| w.print("{d} dns {d}.{d}.{d}.{d}\n", .{ l.pid, d[0], d[1], d[2], d[3] }) catch return,
    };
    _ = linux.mkdir("/run/zig-runner", 0o755);
    const rc = linux.open(reach_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd = std.math.cast(linux.fd_t, rc) orelse return;
    defer _ = linux.close(fd);
    _ = linux.write(fd, w.buffered().ptr, w.buffered().len);
}

/// `own` and every live process's recorded instances, each once, in `out`: what the rules are made
/// for. Called with `lock_path` held.
fn mergedReach(own: []const net.Reach, out: *[max_shared]net.Reach) []const net.Reach {
    var shared: [max_shared]Shared = undefined;
    const m = readShared(&shared);
    var n: usize = 0;
    for (own) |r| if (n < out.len) {
        out[n] = r;
        n += 1;
    };
    for (shared[0..m]) |l| if (l.what == .reach) {
        var seen = false;
        for (out[0..n]) |have| seen = seen or std.meta.eql(have, l.what.reach);
        if (!seen and n < out.len) {
            out[n] = l.what.reach;
            n += 1;
        }
    };
    return out[0..n];
}

/// `own` and every live process's recorded nameservers, each once, in `out`: whose DNS the rules
/// let through. Called with `lock_path` held.
fn mergedDns(own: []const [4]u8, out: *[max_shared_dns][4]u8) []const [4]u8 {
    var shared: [max_shared]Shared = undefined;
    const m = readShared(&shared);
    var n: usize = 0;
    for (own) |d| if (n < out.len) {
        out[n] = d;
        n += 1;
    };
    for (shared[0..m]) |l| if (l.what == .dns) {
        var seen = false;
        for (out[0..n]) |have| seen = seen or std.mem.eql(u8, &have, &l.what.dns);
        if (!seen and n < out.len) {
            out[n] = l.what.dns;
            n += 1;
        }
    };
    return out[0..n];
}

/// `lock_path` opened and locked, or null when it could not be.
fn takeLock() ?linux.fd_t {
    const rc = linux.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd = std.math.cast(linux.fd_t, rc) orelse return null;
    while (linux.errno(linux.flock(fd, lock_ex)) == .INTR) {}
    return fd;
}

/// The file the runners of a host hold while they make the rules. Root's: only a root runner
/// makes them.
const lock_path = "/run/zig-runner-nft.lock";
const lock_ex = 2; // LOCK_EX
const max_retries = 12;

/// Sleeps up to 2^`attempt` milliseconds (at most 64), at random: makers that failed together
/// then read the chains one after another instead of together.
fn pause(attempt: u32) void {
    var raw: [2]u8 = undefined;
    _ = linux.getrandom(&raw, raw.len, 0);
    const shift: u5 = @min(attempt, 6);
    const span_us = (@as(u32, 1) << shift) * std.time.us_per_ms;
    const us = std.mem.readInt(u16, &raw, .little) % span_us;
    const ts: linux.timespec = .{ .sec = 0, .nsec = @as(isize, us) * std.time.ns_per_us };
    _ = linux.nanosleep(&ts, null);
}

fn explain(e: linux.E) []const u8 {
    return switch (e) {
        .PERM, .ACCES => "nftables refused the rules (the runner needs CAP_NET_ADMIN)",
        .NOENT => "nftables lost a rule or chain while the rules were made, again and again",
        .OPNOTSUPP => "the kernel lacks an nftables feature the rules need " ++
            "(nf_tables, nft_ct, nft_masq, nft_chain_nat)",
        .PROTONOSUPPORT, .AFNOSUPPORT => "the kernel has no nftables (nf_tables)",
        else => @tagName(e),
    };
}

/// What the host's `ip filter FORWARD` chain does with what no rule accepts, if it has the chain:
/// `accept` makes a host with IPv4 forwarding on route for its neighbours, and the runner warns.
pub const Policy = enum { none, accept, drop };

pub fn forwardPolicy() Policy {
    return read().policy;
}

/// `forwardPolicy`, and whether nftables answered the read at all: what `zig-runner --check`
/// says of the host's nftables, which the jobs' rules need (`apply`). Only a read: nothing is
/// made or changed. `why` is null when nftables answered.
pub const Reading = struct { why: ?[]const u8 = null, policy: Policy = .none };

pub fn read() Reading {
    var sock = Socket.open() catch return .{ .why = "an nftables netlink socket cannot be " ++
        "opened: the kernel has no nf_tables, or this process may not use it" };
    defer sock.close();
    const info = sock.chain("filter", "FORWARD") catch |e| return .{ .why = switch (e) {
        error.NetlinkSend, error.NoAnswer => "nftables did not answer a read of the host's chains",
        else => "nftables refused a read of the host's chains (it needs root's CAP_NET_ADMIN)",
    } };
    const c = info orelse return .{};
    return .{ .policy = if (c.policy == nf_accept) .accept else if (c.policy == nf_drop) .drop else .none };
}

// --- a job's source address ---

/// The jobs share one bridge and one subnet, and a job with a raw socket can send as another's
/// address: the bridge's port isolation stops it reaching the other job's port, but not a packet
/// with the other's source address going out through the gateway (#603). Each job's host-side
/// port therefore has a table of its own, in the `bridge` family (`zig_runner_pin<slot>`, one
/// chain on the pre-routing hook): a frame from that port with any Ethernet source but the job's
/// veth MAC is dropped (#616), IPv4 with any source but the job's address is dropped, so is ARP whose sender is not, and so is any other frame, a VLAN-tagged one among
/// them. It is made in one batch (the table replaced if a dead job's is there) before the port
/// exists, by the job's network helper, which fails the job's network if it cannot: a job is
/// never up without it. The job's teardown removes it once no process of the job is left
/// (`unpinSource`); one left by a crash, or by a job whose processes may remain, is replaced by
/// the slot's next job.
pub fn pinSource(slot: u32, addr: [4]u8, mac: [6]u8) ?[]const u8 {
    var sock = Socket.open() catch return "cannot open an nftables netlink socket";
    defer sock.close();
    var buf: [4096]u8 align(4) = undefined;
    var b: Batch = .init(&buf, sock.seq);
    var name_buf: [32]u8 = undefined;
    var name16: [16]u8 = undefined;
    var link_buf: [17]u8 = undefined;
    const tbl = pinTable(&name_buf, slot);
    // The port's name as an interface match has it: with its terminating zero.
    const host = net.hostLink(&name16, slot);
    @memcpy(link_buf[0..host.len], host);
    link_buf[host.len] = 0;
    const link = link_buf[0 .. host.len + 1];
    pinBatch(&b, tbl, link, addr, mac);
    const bytes = b.finish();
    if (b.overflow) return "the pin's rules do not fit their batch";
    const e = sock.send(bytes, b.first_seq, b.seq, b.acks) catch |err| return @errorName(err);
    if (e == .SUCCESS) return null;
    return if (e == .OPNOTSUPP or e == .PROTONOSUPPORT or e == .AFNOSUPPORT)
        "the kernel has no nftables bridge family (nf_tables_bridge), which pins each job to its own source address"
    else
        explain(e);
}

/// An nftables socket that stays in the network namespace it was opened in, for `dropLinkLocal`:
/// the job's network helper opens it in the host's, before its unshare into the job's.
pub const Guard = struct {
    sock: Socket,

    pub fn open() ?Guard {
        return .{ .sock = Socket.open() catch return null };
    }

    pub fn close(g: *Guard) void {
        g.sock.close();
    }

    /// The outcome of `dropLinkLocal`.
    pub const Result = union(enum) {
        made,
        /// The kernel has no nftables netdev family: the errno it answered.
        unsupported: linux.E,
        /// Anything else, which is the job's network failing: why.
        failed: []const u8,
    };

    /// Drops what slot's port receives for a link-local group address (01:80:c2:00:00:00 to
    /// 01:80:c2:00:00:0f: STP, pause, LACP, LLDP, 802.1X): a table of its own in the `netdev`
    /// family (`zig_runner_ll<slot>`) with a chain on the port's ingress, the one hook that sees
    /// them. The bridge takes such a frame before its own hooks (the pin is on them) and does
    /// not forward it, but hands it to the host's stack as received on the port itself, past the
    /// runner's rules (they name the bridge): a forged-source datagram, IPv4 or IPv6, for an
    /// address of the host's would reach its sockets (found in #642's review; it is not forwarded,
    /// the kernel refuses a frame that is not for the host's MAC). Made once the port exists (the
    /// hook is bound to it), before it is up, replacing a dead job's; removed by `unpinSource`.
    /// Best-effort: a kernel without the netdev family (`unsupported`) is the caller's to log and
    /// go on past, since the `ip` table's `zrh*` rules cover IPv4 and the port's IPv6 is off.
    pub fn dropLinkLocal(g: *Guard, slot: u32) Result {
        var buf: [4096]u8 align(4) = undefined;
        var b: Batch = .init(&buf, g.sock.seq);
        var name_buf: [32]u8 = undefined;
        var dev_buf: [16]u8 = undefined;
        const tbl = slotTable(&name_buf, "zig_runner_ll", slot);
        const dev = net.hostLink(&dev_buf, slot);
        b.family = nfproto_netdev;
        b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, tbl);
        b.tableNamed(.DELTABLE, 0, tbl);
        b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, tbl);
        b.baseChainDev(tbl, "ingress", dev);
        // `ether daddr & ff:ff:ff:ff:ff:f0 == 01:80:c2:00:00:00 counter drop`
        const r = b.rule(tbl, "ingress", linux.NLM_F_APPEND);
        b.payloadLoad(nft_payload_ll_header, 0, 6);
        b.bitwise(&.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xf0 });
        b.cmp(.eq, &.{ 0x01, 0x80, 0xc2, 0x00, 0x00, 0x00 });
        b.counter();
        b.verdict(nf_drop);
        b.endRule(r);
        const bytes = b.finish();
        if (b.overflow) return .{ .failed = "the rule does not fit its batch" };
        const e = g.sock.send(bytes, b.first_seq, b.seq, b.acks) catch |err| return .{ .failed = @errorName(err) };
        g.sock.seq = b.seq + 1;
        if (e == .SUCCESS) return .made;
        // A missing port answers `ENOENT` too, and is a failure.
        if (netdevUnsupported(e) and !(e == .NOENT and !net.linkExists(dev))) return .{ .unsupported = e };
        return .{ .failed = explain(e) };
    }
};

/// Whether the kernel's answer to making a `netdev` table says it has no such family
/// (`CONFIG_NF_TABLES_NETDEV` off): `EAFNOSUPPORT`, `EOPNOTSUPP` or `ENOENT` for the family.
fn netdevUnsupported(e: linux.E) bool {
    return e == .AFNOSUPPORT or e == .OPNOTSUPP or e == .NOENT;
}

test "a kernel without the netdev family is carried on past, any other answer is not" {
    try std.testing.expect(netdevUnsupported(.AFNOSUPPORT));
    try std.testing.expect(netdevUnsupported(.OPNOTSUPP));
    try std.testing.expect(netdevUnsupported(.NOENT));
    try std.testing.expect(!netdevUnsupported(.PERM));
    try std.testing.expect(!netdevUnsupported(.NOMEM));
    try std.testing.expect(!netdevUnsupported(.INVAL));
}

/// Removes slot's pin and its link-local table (the job's port is gone); none there is no error.
pub fn unpinSource(slot: u32) void {
    var sock = Socket.open() catch return;
    defer sock.close();
    var buf: [1024]u8 align(4) = undefined;
    var b: Batch = .init(&buf, sock.seq);
    var name_buf: [32]u8 = undefined;
    var ll_buf: [32]u8 = undefined;
    const tbl = pinTable(&name_buf, slot);
    // Made if missing, so that deleting it is no error.
    b.family = nfproto_bridge;
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, tbl);
    b.tableNamed(.DELTABLE, 0, tbl);
    b.family = nfproto_netdev;
    const ll = slotTable(&ll_buf, "zig_runner_ll", slot);
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, ll);
    b.tableNamed(.DELTABLE, 0, ll);
    const bytes = b.finish();
    _ = sock.send(bytes, b.first_seq, b.seq, b.acks) catch return;
}

fn pinTable(buf: *[32]u8, slot: u32) []const u8 {
    return slotTable(buf, "zig_runner_pin", slot);
}

fn slotTable(buf: *[32]u8, prefix: []const u8, slot: u32) []const u8 {
    // At most three digits after the prefix: it always fits.
    std.debug.assert(slot < net.max_slots);
    @memcpy(buf[0..prefix.len], prefix);
    const digits = std.fmt.printInt(buf[prefix.len..], slot, 10, .lower, .{});
    return buf[0 .. prefix.len + digits];
}

test "a pin's table is named by its slot" {
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("zig_runner_pin0", pinTable(&buf, 0));
    try std.testing.expectEqualStrings("zig_runner_pin249", pinTable(&buf, net.max_slots - 1));
}

fn pinBatch(b: *Batch, tbl: []const u8, link: []const u8, addr: [4]u8, mac: [6]u8) void {
    b.family = nfproto_bridge;
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, tbl);
    b.tableNamed(.DELTABLE, 0, tbl);
    b.tableNamed(.NEWTABLE, linux.NLM_F_CREATE, tbl);
    b.baseChainIn(tbl, "pin", "filter", hook_br_prerouting, priority_br_filter);
    // `iifname <port> ether saddr != <the job's MAC> counter drop`: first. For the frames this hook
    // sees it is before the bridge learns the source (learning follows the hook), so no such frame
    // enters the bridge's table under another's MAC (#616). It does not see frames to a link-local
    // group address (01:80:c2:00:00:0X): the bridge takes them before its netfilter hooks and
    // learns from them (or not) by its own settings, which is why `zr0` has
    // `BR_BOOLOPT_NO_LL_LEARN` (`net.Socket.ensureBridge`) and the port no learning at all. The
    // job's end of the veth has the MAC the helper gave it.
    var r = b.rule(tbl, "pin", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, link);
    b.payloadCmp(nft_payload_ll_header, 6, .neq, &mac);
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
    // `iifname <port> ether type ip ip saddr != <the job's address> counter drop`
    r = b.rule(tbl, "pin", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, link);
    b.payloadEq(nft_payload_ll_header, 12, &.{ 0x08, 0x00 });
    b.payloadCmp(nft_payload_network_header, 12, .neq, &addr);
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
    // `iifname <port> ether type arp arp saddr ip != <the job's address> counter drop`
    r = b.rule(tbl, "pin", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, link);
    b.payloadEq(nft_payload_ll_header, 12, &.{ 0x08, 0x06 });
    b.payloadCmp(nft_payload_network_header, 14, .neq, &addr);
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
    // `iifname <port> ether type arp arp saddr ether != <the job's MAC> counter drop`: the sender
    // hardware address of the ARP too (offset 8 of the ARP header), or a job whose own address and
    // frame source pass the rules above could say "10.211.1.4 is at <another job's MAC>" and steer
    // the host's (and the gateway's) neighbour entry for itself to that job.
    r = b.rule(tbl, "pin", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, link);
    b.payloadEq(nft_payload_ll_header, 12, &.{ 0x08, 0x06 });
    b.payloadCmp(nft_payload_network_header, 8, .neq, &mac);
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
    // `iifname <port> ether type != ip ether type != arp counter drop`: nothing else, and above
    // all no VLAN tag. A tagged frame's tag is out of band by the time the hook runs, and the
    // link-layer payload puts it back (offset 12 reads 0x8100 or 0x88a8, so neither rule above
    // matches it), while the bridge's own stack drops a VLAN 0 tag and takes the frame as the
    // IPv4 or ARP inside. A job needs neither (no IPv6 either: it is off on the bridge and in
    // the job).
    r = b.rule(tbl, "pin", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, link);
    b.payloadCmp(nft_payload_ll_header, 12, .neq, &.{ 0x08, 0x00 });
    b.payloadCmp(nft_payload_ll_header, 12, .neq, &.{ 0x08, 0x06 });
    b.counter();
    b.verdict(nf_drop);
    b.endRule(r);
}

// --- the rules ---

const nfproto_ipv4 = 2;
const nfproto_bridge = 7;
const nfproto_netdev = 5;
const nfta_hook_dev = 3;
/// The bridge family's pre-routing hook, and its filter priority.
const hook_br_prerouting = 0;
const priority_br_filter = -200;
const nf_drop = 0;
const nf_accept = 1;
const hook_input = 1;
const hook_forward = 2;
const hook_output = 3;
const hook_postrouting = 4;
const priority_filter = 0;
const priority_srcnat = 100;

/// The bridge's name as iptables-nft matches an interface exactly: with its terminating zero.
const bridge_name = net.bridge ++ "\x00";
/// A job's port's name as far as its slot number: `iifname "zrh*"` (no terminating zero).
const job_port_prefix = "zrh";

/// `ip zig_runner`'s rules replaced, and the jobs' accepts in the iptables-nft chains made again, in one
/// batch: the kernel's errno for it (`.SUCCESS` when it was committed).
fn ruleBatch(
    b: *Batch,
    subnet: net.Subnet,
    uplinks: []const []const u8,
    dns: []const [4]u8,
    reach: []const net.Reach,
    allow: []const net.Prefix,
    host: HostChains,
) void {
    // Made if missing, then every rule removed and made afresh: one batch is one transaction, so no
    // packet ever meets a half-made table. The table itself stays, with what its sets have counted
    // of the jobs running now.
    b.tableMsg(.NEWTABLE, linux.NLM_F_CREATE);
    b.flushTable();
    for (Blocked.sets, 1..) |set, id| b.countSet(set, std.math.lossyCast(u32, id));
    b.baseChain("forward", "filter", hook_forward, priority_filter);
    b.baseChain("input", "filter", hook_input, priority_filter);
    b.baseChain("output", "filter", hook_output, priority_filter);
    b.baseChain("postrouting", "nat", hook_postrouting, priority_srcnat);
    // Where a packet of a job's that is refused goes: counted under its source, then dropped. The
    // drop is a rule of its own: a full set ends the rule that adds to it.
    for (Blocked.chains, Blocked.sets) |name, set| {
        b.chainNamed(name);
        const c = b.rule(table, name, linux.NLM_F_APPEND);
        b.countSource(set);
        b.endRule(c);
        const d = b.rule(table, name, linux.NLM_F_APPEND);
        b.counter();
        b.verdict(nf_drop);
        b.endRule(d);
    }

    // Nothing that arrives on a job's own port (`zrh<slot>`) is the host's to handle: the bridge
    // hands the host's stack frames it does not forward (to a link-local group address) as received
    // on the port, not on `zr0`, past every rule below (found in #642's review). The port's ingress drops those
    // (`Guard.dropLinkLocal`, which covers IPv6 as well; best-effort on a kernel without the netdev family) and the port has no IPv6 (`net.upMain`); these are the layer for IPv4 that does not depend on the kernel's netdev family.
    for ([_][]const u8{ "input", "forward" }) |chain| {
        const rr = b.rule(table, chain, linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, job_port_prefix);
        b.counter();
        b.verdict(nf_drop);
        b.endRule(rr);
    }

    // forward: DNS to the jobs' nameservers and the instances they may reach, out of any
    // interface; the prefixes the operator allows, out through an uplink; then nothing to the
    // private ranges around the host (the LAN, a tailnet, metadata); then anything else out through
    // an uplink, nothing else from the bridge; to it, replies only.
    dnsRules(b, "forward", dns);
    reachRules(b, "forward", reach, subnet);
    for (allow) |p| for (uplinks) |up| {
        const r = b.rule(table, "forward", linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, bridge_name);
        const name = uplinkName(up);
        b.ifname(.oif, .eq, name.slice());
        b.destIn(p);
        b.verdict(nf_accept);
        b.endRule(r);
    };
    for (net.lan_blocked) |p| {
        const r = b.rule(table, "forward", linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, bridge_name);
        b.destIn(p);
        b.goTo(Blocked.net_chain);
        b.endRule(r);
    }
    for (uplinks) |up| {
        const r = b.rule(table, "forward", linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, bridge_name);
        const name = uplinkName(up);
        b.ifname(.oif, .eq, name.slice());
        b.verdict(nf_accept);
        b.endRule(r);
    }
    var r = b.rule(table, "forward", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, bridge_name);
    b.goTo(Blocked.net_chain);
    b.endRule(r);
    r = b.rule(table, "forward", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, bridge_name);
    b.replies();
    b.verdict(nf_accept);
    b.endRule(r);
    r = b.rule(table, "forward", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, bridge_name);
    b.verdict(nf_drop);
    b.endRule(r);

    // input: from the bridge, replies only, and DNS to a nameserver that is the host's own.
    r = b.rule(table, "input", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, bridge_name);
    b.replies();
    b.verdict(nf_accept);
    b.endRule(r);
    dnsRules(b, "input", dns);
    reachRules(b, "input", reach, subnet);
    r = b.rule(table, "input", linux.NLM_F_APPEND);
    b.ifname(.iif, .eq, bridge_name);
    b.goTo(Blocked.host_chain);
    b.endRule(r);

    // output: to the bridge, replies only (P6): what the host's own processes send a job.
    r = b.rule(table, "output", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, bridge_name);
    b.replies();
    b.verdict(nf_accept);
    b.endRule(r);
    r = b.rule(table, "output", linux.NLM_F_APPEND);
    b.ifname(.oif, .eq, bridge_name);
    b.verdict(nf_drop);
    b.endRule(r);

    // postrouting: the subnet masqueraded, but towards the bridge.
    r = b.rule(table, "postrouting", linux.NLM_F_APPEND);
    b.sourceIn(subnet);
    b.ifname(.oif, .neq, bridge_name);
    b.expr("masq");
    b.endExpr(b.begin(nfta_expr_data));
    b.endRule(r);

    // The host's iptables-nft chains: the runner's old rules out, its accepts in at the head.
    for (host.stale) |s| b.deleteRule(s.table, s.chain, s.handle);
    for (host.accept_in) |chain| for ([_]Iface{ .oif, .iif }) |dir| {
        // Nothing of the host's own is sent to the bridge here but replies (our `output`).
        if (dir == .oif and std.mem.eql(u8, chain, "INPUT")) continue;
        // Iptables' own form for `-i zr0 -j ACCEPT`: meta, cmp, a counter, an immediate.
        const h = b.rule("filter", chain, 0);
        b.ifname(dir, .eq, bridge_name);
        b.counter();
        b.verdict(nf_accept);
        b.endRule(h);
    };
}

/// An uplink's name as iptables-nft matches an interface exactly: with its terminating zero.
const UplinkName = struct {
    buf: [16]u8,
    len: usize,
    fn slice(n: *const UplinkName) []const u8 {
        return n.buf[0..n.len];
    }
};

fn uplinkName(up: []const u8) UplinkName {
    var n: UplinkName = .{ .buf = @splat(0), .len = up.len + 1 };
    @memcpy(n.buf[0..up.len], up);
    return n;
}

/// In `chain`: from the bridge, UDP and TCP to port 53 of each of the jobs' nameservers accepted.
fn dnsRules(b: *Batch, chain: []const u8, dns: []const [4]u8) void {
    for (dns) |addr| for ([_]u8{ ipproto_udp, ipproto_tcp }) |proto| {
        const r = b.rule(table, chain, linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, bridge_name);
        b.payloadEq(nft_payload_network_header, 16, &addr);
        b.l4proto(proto);
        b.payloadEq(nft_payload_transport_header, 2, &.{ 0, 53 });
        b.verdict(nf_accept);
        b.endRule(r);
    };
}

/// Whether any of `reach` is served at the bridge's address, the host's own.
fn hostOwn(reach: []const net.Reach) bool {
    for (reach) |r| if (r.loopback()) return true;
    return false;
}

/// In `chain`: from the bridge, TCP to the port of each instance `reach` names accepted, at its
/// address; for one on the loopback, at the bridge's address (the runner forwards it), in `input`
/// only, since that address is the host's own.
fn reachRules(b: *Batch, chain: []const u8, reach: []const net.Reach, subnet: net.Subnet) void {
    for (reach) |inst| {
        const own = inst.loopback();
        if (own and !std.mem.eql(u8, chain, "input")) continue;
        const addr: [4]u8 = if (own) subnet.gateway() else inst.addr;
        const port: [2]u8 = std.mem.toBytes(std.mem.nativeToBig(u16, inst.port));
        const r = b.rule(table, chain, linux.NLM_F_APPEND);
        b.ifname(.iif, .eq, bridge_name);
        if (std.mem.eql(u8, chain, "forward")) {
            // What a job dials is not what `forward` sees when the instance is a Docker container
            // with a published port on this address: Docker's DNAT in prerouting has made the
            // destination the container's, and the packet is routed on, to its bridge. The
            // connection's original destination is still the instance's address and port. Only the
            // first direction, and not back out of the bridge: a reply-direction packet another
            // job made up for this connection would pass the one and come out of the other.
            b.ifname(.oif, .neq, bridge_name);
            b.l4proto(ipproto_tcp);
            b.ctDirectionOriginal();
            b.ctOriginalEq(nft_ct_dst_ip, &addr);
            b.ctOriginalEq(nft_ct_proto_dst, &port);
        } else {
            b.payloadEq(nft_payload_network_header, 16, &addr);
            b.l4proto(ipproto_tcp);
            b.payloadEq(nft_payload_transport_header, 2, &port);
        }
        b.counter();
        b.verdict(nf_accept);
        b.endRule(r);
    }
}

/// The host's iptables-nft chains the batch touches: those to accept the jobs' traffic in, and
/// the runner's rules already there.
const HostChains = struct {
    accept_in: []const []const u8,
    stale: []const Stale,
};

const Stale = struct { table: []const u8, chain: []const u8, handle: u64 };

// --- netlink ---

const nfnl_subsys_nftables = 10;
const nfnl_msg_batch_begin = 0x10;
const nfnl_msg_batch_end = 0x11;

const Op = enum(u8) {
    NEWTABLE = 0,
    GETTABLE = 1,
    DELTABLE = 2,
    NEWCHAIN = 3,
    GETCHAIN = 4,
    NEWRULE = 6,
    GETRULE = 7,
    DELRULE = 8,
    NEWSET = 9,
    GETSETELEM = 13,
    DELSETELEM = 14,
};

fn msgType(op: Op) u16 {
    return nfnl_subsys_nftables << 8 | @as(u16, @backingInt(op));
}

const nfta_table_name = 1;
const nfta_chain_table = 1;
const nfta_chain_name = 3;
const nfta_chain_hook = 4;
const nfta_chain_policy = 5;
const nfta_chain_type = 7;
const nfta_hook_hooknum = 1;
const nfta_hook_priority = 2;
const nfta_rule_table = 1;
const nfta_rule_chain = 2;
const nfta_rule_handle = 3;
const nfta_rule_expressions = 4;
const nfta_list_elem = 1;
const nfta_expr_name = 1;
const nfta_expr_data = 2;
const nfta_meta_dreg = 1;
const nfta_meta_key = 2;
const nft_meta_iifname = 6;
const nft_meta_oifname = 7;
const nfta_cmp_sreg = 1;
const nfta_cmp_op = 2;
const nfta_cmp_data = 3;
const nfta_data_value = 1;
const nfta_data_verdict = 2;
const nfta_verdict_code = 1;
const nfta_verdict_chain = 2;
/// `NFT_GOTO`, -4 as the kernel reads it.
const nft_goto: u32 = 0xfffffffc;
const nfta_set_table = 1;
const nfta_set_name = 2;
const nfta_set_flags = 3;
const nfta_set_key_type = 4;
const nfta_set_key_len = 5;
const nfta_set_desc = 9;
const nfta_set_id = 10;
const nfta_set_desc_size = 1;
/// `NFT_SET_EVAL`: rules add to it (nft's `flags dynamic`).
const nft_set_eval = 0x20;
/// nft's own number for `ipv4_addr`, so that it lists the set.
const nft_type_ipaddr = 7;
const nfta_dynset_set_name = 1;
const nfta_dynset_op = 3;
const nfta_dynset_sreg_key = 4;
const nfta_dynset_expr = 7;
const nft_dynset_op_add = 0;
const nfta_set_elem_list_table = 1;
const nfta_set_elem_list_set = 2;
const nfta_set_elem_list_elements = 3;
const nfta_set_elem_key = 1;
const nfta_set_elem_expr = 7;
const nfta_counter_bytes = 1;
const nfta_counter_packets = 2;
const nfta_immediate_dreg = 1;
const nfta_immediate_data = 2;
const nfta_payload_dreg = 1;
const nfta_payload_base = 2;
const nfta_payload_offset = 3;
const nfta_payload_len = 4;
const nft_payload_ll_header = 0;
const nft_payload_network_header = 1;
const nft_payload_transport_header = 2;
const nft_meta_l4proto = 16;
const ipproto_tcp = 6;
const ipproto_udp = 17;
const nfta_bitwise_sreg = 1;
const nfta_bitwise_dreg = 2;
const nfta_bitwise_len = 3;
const nfta_bitwise_mask = 4;
const nfta_bitwise_xor = 5;
const nfta_ct_dreg = 1;
const nfta_ct_key = 2;
const nft_ct_state = 0;
const nfta_ct_direction = 3;
const nft_ct_direction = 1;
const nft_ct_proto_dst = 12;
const nft_ct_dst_ip = 20;
const ct_dir_original: u8 = 0;
/// conntrack's state bits as `ct state` loads them: ESTABLISHED and RELATED.
const ct_established_related: u32 = 0x2 | 0x4;
const nft_reg_verdict = 0;
const nft_reg_1 = 1;
const nla_f_nested = 0x8000;

const Iface = enum { iif, oif };
const CmpOp = enum(u32) { eq = 0, neq = 1 };

/// `struct nlmsghdr`, with the type a plain number: nftables' are not rtnetlink's.
const Header = extern struct { len: u32, type: u16, flags: u16, seq: u32, pid: u32 };
/// `struct nfgenmsg`: the family, version 0, and the resource id (big-endian).
const GenMsg = extern struct { family: u8, version: u8 = 0, res_id: u16 = 0 };
const Attr = extern struct { len: u16, type: u16 };

/// One batch of nftables messages being built: begin, the messages, end. Every message asks for
/// an acknowledgement, so the kernel answers each once, committed or not (`Socket.send`).
const Batch = struct {
    buf: []u8,
    len: usize = 0,
    seq: u32,
    first_seq: u32,
    /// Where the message being built starts.
    msg: usize = 0,
    acks: u32 = 0,
    overflow: bool = false,
    /// Where the expression being built starts (`expr`).
    elem: usize = 0,
    /// The family of the tables, chains and rules the messages make (`ip`, but for a job's pin).
    family: u8 = nfproto_ipv4,

    fn init(buf: []u8, seq: u32) Batch {
        var b: Batch = .{ .buf = buf, .seq = seq, .first_seq = seq };
        b.control(nfnl_msg_batch_begin);
        return b;
    }

    fn finish(b: *Batch) []const u8 {
        b.control(nfnl_msg_batch_end);
        return b.buf[0..b.len];
    }

    fn control(b: *Batch, t: u16) void {
        b.start(t, linux.NLM_F_REQUEST);
        b.put(GenMsg, .{ .family = 0, .res_id = std.mem.nativeToBig(u16, nfnl_subsys_nftables) });
        b.endMsg();
    }

    fn start(b: *Batch, t: u16, flags: u16) void {
        b.msg = b.len;
        b.seq += 1;
        b.put(Header, .{ .len = 0, .type = t, .flags = flags, .seq = b.seq, .pid = 0 });
    }

    fn message(b: *Batch, op: Op, flags: u16) void {
        b.start(msgType(op), linux.NLM_F_REQUEST | linux.NLM_F_ACK | flags);
        b.put(GenMsg, .{ .family = b.family });
        b.acks += 1;
    }

    fn endMsg(b: *Batch) void {
        if (b.overflow) return;
        const len: u32 = @intCast(b.len - b.msg);
        @memcpy(b.buf[b.msg..][0..4], std.mem.asBytes(&len));
    }

    fn put(b: *Batch, comptime T: type, v: T) void {
        b.raw(std.mem.asBytes(&v));
    }

    fn raw(b: *Batch, bytes: []const u8) void {
        const stop = std.mem.alignForward(usize, b.len + bytes.len, 4);
        if (stop > b.buf.len) {
            b.overflow = true;
            return;
        }
        @memcpy(b.buf[b.len..][0..bytes.len], bytes);
        @memset(b.buf[b.len + bytes.len .. stop], 0);
        b.len = stop;
    }

    fn attr(b: *Batch, t: u16, data: []const u8) void {
        b.put(Attr, .{ .len = @intCast(@sizeOf(Attr) + data.len), .type = t });
        // The attribute's header is 4 bytes, so its data starts aligned; pad after it.
        b.raw(data);
    }

    fn attrStr(b: *Batch, t: u16, s: []const u8) void {
        var term: [64]u8 = @splat(0);
        @memcpy(term[0..s.len], s);
        b.attr(t, term[0 .. s.len + 1]);
    }

    fn attrBe32(b: *Batch, t: u16, v: u32) void {
        b.attr(t, std.mem.asBytes(&std.mem.nativeToBig(u32, v)));
    }

    fn attrBe64(b: *Batch, t: u16, v: u64) void {
        b.attr(t, std.mem.asBytes(&std.mem.nativeToBig(u64, v)));
    }

    fn begin(b: *Batch, t: u16) usize {
        const at = b.len;
        b.put(Attr, .{ .len = 0, .type = t | nla_f_nested });
        return at;
    }

    fn end(b: *Batch, at: usize) void {
        if (b.overflow) return;
        const len: u16 = @intCast(b.len - at);
        @memcpy(b.buf[at..][0..2], std.mem.asBytes(&len));
    }

    fn tableMsg(b: *Batch, op: Op, flags: u16) void {
        b.tableNamed(op, flags, table);
    }

    fn tableNamed(b: *Batch, op: Op, flags: u16, name: []const u8) void {
        b.message(op, flags);
        b.attrStr(nfta_table_name, name);
        b.endMsg();
    }

    /// Every rule of the table removed: its chains and sets stay.
    fn flushTable(b: *Batch) void {
        b.message(.DELRULE, 0);
        b.attrStr(nfta_rule_table, table);
        b.endMsg();
    }

    /// A set of addresses with a packet counter each, which rules add to (`countSource`); one
    /// that is there already stays as it is. A job has one address, so it never fills.
    fn countSet(b: *Batch, name: []const u8, id: u32) void {
        b.message(.NEWSET, linux.NLM_F_CREATE);
        b.attrStr(nfta_set_table, table);
        b.attrStr(nfta_set_name, name);
        b.attrBe32(nfta_set_flags, nft_set_eval);
        b.attrBe32(nfta_set_key_type, nft_type_ipaddr);
        b.attrBe32(nfta_set_key_len, 4);
        b.attrBe32(nfta_set_id, id);
        const d = b.begin(nfta_set_desc);
        b.attrBe32(nfta_set_desc_size, 1024);
        b.end(d);
        b.endMsg();
    }

    /// The body of a message about `addr`'s element of the set `name`.
    fn setElem(b: *Batch, name: []const u8, addr: [4]u8) void {
        b.attrStr(nfta_set_elem_list_table, table);
        b.attrStr(nfta_set_elem_list_set, name);
        const list = b.begin(nfta_set_elem_list_elements);
        const elem = b.begin(nfta_list_elem);
        const key = b.begin(nfta_set_elem_key);
        b.attr(nfta_data_value, &addr);
        b.end(key);
        b.end(elem);
        b.end(list);
    }

    /// `add @<set> { ip saddr counter }`: the packet counted under its source.
    fn countSource(b: *Batch, set: []const u8) void {
        b.payloadLoad(nft_payload_network_header, 12, 4);
        b.expr("dynset");
        const d = b.begin(nfta_expr_data);
        b.attrStr(nfta_dynset_set_name, set);
        b.attrBe32(nfta_dynset_op, nft_dynset_op_add);
        b.attrBe32(nfta_dynset_sreg_key, nft_reg_1);
        const e = b.begin(nfta_dynset_expr);
        b.attrStr(nfta_expr_name, "counter");
        const c = b.begin(nfta_expr_data);
        b.attrBe64(nfta_counter_bytes, 0);
        b.attrBe64(nfta_counter_packets, 0);
        b.end(c);
        b.end(e);
        b.endExpr(d);
    }

    /// A chain that rules send packets to (`goTo`), on no hook of its own.
    fn chainNamed(b: *Batch, name: []const u8) void {
        b.message(.NEWCHAIN, linux.NLM_F_CREATE);
        b.attrStr(nfta_chain_table, table);
        b.attrStr(nfta_chain_name, name);
        b.endMsg();
    }

    fn baseChain(b: *Batch, name: []const u8, kind: []const u8, hook: u32, priority: i32) void {
        b.baseChainIn(table, name, kind, hook, priority);
    }

    /// A `netdev` family chain on the ingress of the device `dev`.
    fn baseChainDev(b: *Batch, tbl: []const u8, name: []const u8, dev: []const u8) void {
        b.message(.NEWCHAIN, linux.NLM_F_CREATE);
        b.attrStr(nfta_chain_table, tbl);
        b.attrStr(nfta_chain_name, name);
        const h = b.begin(nfta_chain_hook);
        b.attrBe32(nfta_hook_hooknum, 0);
        b.attrBe32(nfta_hook_priority, 0);
        b.attrStr(nfta_hook_dev, dev);
        b.end(h);
        b.attrBe32(nfta_chain_policy, nf_accept);
        b.attrStr(nfta_chain_type, "filter");
        b.endMsg();
    }

    fn baseChainIn(b: *Batch, tbl: []const u8, name: []const u8, kind: []const u8, hook: u32, priority: i32) void {
        b.message(.NEWCHAIN, linux.NLM_F_CREATE);
        b.attrStr(nfta_chain_table, tbl);
        b.attrStr(nfta_chain_name, name);
        const h = b.begin(nfta_chain_hook);
        b.attrBe32(nfta_hook_hooknum, hook);
        // A negative priority (NAT's -100) goes as its two's complement, which the kernel reads
        // back as the signed value (i32 to u32: the same bits, under any @bitCast definition).
        b.attrBe32(nfta_hook_priority, @bitCast(priority));
        b.end(h);
        b.attrBe32(nfta_chain_policy, nf_accept);
        b.attrStr(nfta_chain_type, kind);
        b.endMsg();
    }

    /// Starts a rule in `chain` of `ip <tbl>`: appended with `NLM_F_APPEND`, else at the chain's
    /// head. Its expressions follow, then `endRule` with what this returns.
    fn rule(b: *Batch, tbl: []const u8, chain: []const u8, flags: u16) usize {
        b.message(.NEWRULE, linux.NLM_F_CREATE | flags);
        b.attrStr(nfta_rule_table, tbl);
        b.attrStr(nfta_rule_chain, chain);
        return b.begin(nfta_rule_expressions);
    }

    fn endRule(b: *Batch, at: usize) void {
        b.end(at);
        b.endMsg();
    }

    fn deleteRule(b: *Batch, tbl: []const u8, chain: []const u8, handle: u64) void {
        b.message(.DELRULE, 0);
        b.attrStr(nfta_rule_table, tbl);
        b.attrStr(nfta_rule_chain, chain);
        b.attrBe64(nfta_rule_handle, handle);
        b.endMsg();
    }

    /// Opens an expression; its data follows, closed by `endExpr` on what `begin(data)` gave.
    fn expr(b: *Batch, name: []const u8) void {
        b.elem = b.begin(nfta_list_elem);
        b.attrStr(nfta_expr_name, name);
    }

    fn endExpr(b: *Batch, data: usize) void {
        b.end(data);
        b.end(b.elem);
    }

    /// `meta load iifname/oifname => reg 1; cmp <op> reg 1 <name>`.
    fn ifname(b: *Batch, dir: Iface, op: CmpOp, name: []const u8) void {
        b.expr("meta");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_meta_key, if (dir == .iif) nft_meta_iifname else nft_meta_oifname);
        b.attrBe32(nfta_meta_dreg, nft_reg_1);
        b.endExpr(d);
        b.cmp(op, name);
    }

    fn cmp(b: *Batch, op: CmpOp, value: []const u8) void {
        b.expr("cmp");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_cmp_sreg, nft_reg_1);
        b.attrBe32(nfta_cmp_op, @backingInt(op));
        const v = b.begin(nfta_cmp_data);
        b.attr(nfta_data_value, value);
        b.end(v);
        b.endExpr(d);
    }

    fn counter(b: *Batch) void {
        b.expr("counter");
        const d = b.begin(nfta_expr_data);
        b.attrBe64(nfta_counter_bytes, 0);
        b.attrBe64(nfta_counter_packets, 0);
        b.endExpr(d);
    }

    fn verdict(b: *Batch, code: u32) void {
        b.verdictIn(code, null);
    }

    /// `goto <chain>`.
    fn goTo(b: *Batch, chain: []const u8) void {
        b.verdictIn(nft_goto, chain);
    }

    fn verdictIn(b: *Batch, code: u32, chain: ?[]const u8) void {
        b.expr("immediate");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_immediate_dreg, nft_reg_verdict);
        const data = b.begin(nfta_immediate_data);
        const v = b.begin(nfta_data_verdict);
        b.attrBe32(nfta_verdict_code, code);
        if (chain) |name| b.attrStr(nfta_verdict_chain, name);
        b.end(v);
        b.end(data);
        b.endExpr(d);
    }

    /// `ct state established,related`: the state's bits masked, not zero.
    fn replies(b: *Batch) void {
        b.expr("ct");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_ct_key, nft_ct_state);
        b.attrBe32(nfta_ct_dreg, nft_reg_1);
        b.endExpr(d);
        b.bitwise(std.mem.asBytes(&ct_established_related));
        b.cmp(.neq, &.{ 0, 0, 0, 0 });
    }

    /// `ct original <key> <value>`: the connection's first packet's destination address
    /// (`nft_ct_dst_ip`) or port (`nft_ct_proto_dst`), as it was before any NAT changed it.
    fn ctOriginalEq(b: *Batch, key: u32, value: []const u8) void {
        b.expr("ct");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_ct_key, key);
        b.attr(nfta_ct_direction, &.{ct_dir_original});
        b.attrBe32(nfta_ct_dreg, nft_reg_1);
        b.endExpr(d);
        b.cmp(.eq, value);
    }

    /// `ct direction original`: the packet is of the connection's first direction (a reply is not).
    fn ctDirectionOriginal(b: *Batch) void {
        b.expr("ct");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_ct_key, nft_ct_direction);
        b.attrBe32(nfta_ct_dreg, nft_reg_1);
        b.endExpr(d);
        b.cmp(.eq, &.{ct_dir_original});
    }

    /// `reg 1 = reg 1 & mask` (xor zero), over the mask's length.
    fn bitwise(b: *Batch, mask: []const u8) void {
        b.expr("bitwise");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_bitwise_sreg, nft_reg_1);
        b.attrBe32(nfta_bitwise_dreg, nft_reg_1);
        b.attrBe32(nfta_bitwise_len, @intCast(mask.len));
        var zeros: [16]u8 = @splat(0);
        const m = b.begin(nfta_bitwise_mask);
        b.attr(nfta_data_value, mask);
        b.end(m);
        const x = b.begin(nfta_bitwise_xor);
        b.attr(nfta_data_value, zeros[0..mask.len]);
        b.end(x);
        b.endExpr(d);
    }

    /// `payload load <value.len>b @ <base> + <offset> => reg 1; cmp eq reg 1 <value>`: `ip daddr`
    /// at the network header's 16, `th dport` at the transport header's 2.
    fn payloadEq(b: *Batch, base: u32, offset: u32, value: []const u8) void {
        b.payloadCmp(base, offset, .eq, value);
    }

    /// `payload load <value.len>b @ <base> + <offset> => reg 1; cmp <op> reg 1 <value>`.
    fn payloadCmp(b: *Batch, base: u32, offset: u32, op: CmpOp, value: []const u8) void {
        b.payloadLoad(base, offset, std.math.lossyCast(u32, value.len));
        b.cmp(op, value);
    }

    /// `payload load <len>b @ <base> + <offset> => reg 1`.
    fn payloadLoad(b: *Batch, base: u32, offset: u32, len: u32) void {
        b.expr("payload");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_payload_dreg, nft_reg_1);
        b.attrBe32(nfta_payload_base, base);
        b.attrBe32(nfta_payload_offset, offset);
        b.attrBe32(nfta_payload_len, len);
        b.endExpr(d);
    }

    /// `meta l4proto <proto>`.
    fn l4proto(b: *Batch, proto: u8) void {
        b.expr("meta");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_meta_key, nft_meta_l4proto);
        b.attrBe32(nfta_meta_dreg, nft_reg_1);
        b.endExpr(d);
        b.cmp(.eq, &.{proto});
    }

    /// `ip daddr <p>`: the destination address loaded, masked to the prefix, compared. A /0 is
    /// every address, and matches with no expression.
    fn destIn(b: *Batch, p: net.Prefix) void {
        if (p.len == 0) return;
        b.payloadLoad(nft_payload_network_header, 16, 4);
        var mask: [4]u8 = undefined;
        std.mem.writeInt(u32, &mask, p.mask(), .big);
        if (p.len < 32) b.bitwise(&mask);
        b.cmp(.eq, &p.base);
    }

    /// `ip saddr <subnet>`: the source address loaded, masked, compared.
    fn sourceIn(b: *Batch, subnet: net.Subnet) void {
        b.expr("payload");
        const d = b.begin(nfta_expr_data);
        b.attrBe32(nfta_payload_dreg, nft_reg_1);
        b.attrBe32(nfta_payload_base, nft_payload_network_header);
        b.attrBe32(nfta_payload_offset, 12);
        b.attrBe32(nfta_payload_len, 4);
        b.endExpr(d);
        var mask: [4]u8 = undefined;
        std.mem.writeInt(u32, &mask, ~@as(u32, 0) << @intCast(32 - @as(u32, subnet.prefix)), .big);
        b.bitwise(&mask);
        b.cmp(.eq, &subnet.base);
    }
};

/// An nftables netlink socket in the caller's network namespace.
const Socket = struct {
    fd: linux.fd_t,
    seq: u32 = 0,

    fn open() !Socket {
        const flags = linux.SOCK.RAW | linux.SOCK.CLOEXEC;
        const rc = linux.socket(linux.AF.NETLINK, flags, linux.NETLINK.NETFILTER);
        if (linux.errno(rc) != .SUCCESS) return error.NetlinkSocket;
        const fd: linux.fd_t = @intCast(rc);
        // Never wait forever on the kernel's answer.
        const tv: linux.timeval = .{ .sec = 10, .usec = 0 };
        const tv_bytes = std.mem.asBytes(&tv);
        _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, tv_bytes, tv_bytes.len);
        return .{ .fd = fd };
    }

    fn close(s: *Socket) void {
        _ = linux.close(s.fd);
    }

    /// Reads the host's chains, then replaces the rules in one batch: its errno.
    fn replace(
        s: *Socket,
        subnet: net.Subnet,
        uplinks: []const []const u8,
        dns: []const [4]u8,
        reach: []const net.Reach,
        allow: []const net.Prefix,
    ) !linux.E {
        var stale_buf: [64]Stale = undefined;
        var stale: std.ArrayList(Stale) = .initBuffer(&stale_buf);
        var accept_buf: [3][]const u8 = undefined;
        var accept: std.ArrayList([]const u8) = .initBuffer(&accept_buf);
        // The iptables-nft chains to accept the jobs' traffic in, where the host has them, and
        // the runner's rules in them and in the chains where P1 put its own.
        for ([_][]const u8{ "FORWARD", "DOCKER-USER" }) |name| {
            if (try s.chain("filter", name) != null) accept.appendBounded(name) catch {};
        }
        // An instance on the loopback is served at the bridge's address, which is the host's own:
        // its packets go through the host's INPUT (ufw's, whose policy drops), which must accept
        // the bridge's too, leaving the deciding to the runner's table as in FORWARD.
        if (hostOwn(reach)) if (try s.chain("filter", "INPUT") != null) accept.appendBounded("INPUT") catch return error.TooManyRules;
        const scanned = [_][2][]const u8{
            .{ "filter", "FORWARD" }, .{ "filter", "DOCKER-USER" },
            .{ "filter", "INPUT" },   .{ "nat", "POSTROUTING" },
        };
        for (scanned) |tc| try s.bridgeRules(tc[0], tc[1], &stale);
        // Sized from what it holds: the operator's allow list is accepted out of every uplink.
        const buf = try std.heap.page_allocator.alignedAlloc(u8, .@"4", batchBytes(uplinks.len, reach.len, allow.len, dns.len));
        defer std.heap.page_allocator.free(buf);
        var b: Batch = .init(buf, s.seq);
        ruleBatch(&b, subnet, uplinks, dns, reach, allow, .{ .accept_in = accept.items, .stale = stale.items });
        const bytes = b.finish();
        if (b.overflow) return error.TooManyRules;
        s.seq = b.seq + 1;
        return s.send(bytes, b.first_seq, b.seq, b.acks);
    }

    /// Room for `ruleBatch`'s batch: 32 KiB for the rules that do not grow with the inputs, the
    /// stale ones' removals and the host chains' accepts, and 512 bytes for each rule that grows
    /// (about 400 measured): an uplink's, a reach entry's two, an allowed prefix out of each
    /// uplink, and a nameserver's four (UDP and TCP, in forward and input). At every input's limit the batch is 140 KB, under the kernel's default socket
    /// buffer for it (212 992 bytes); "the batch fits every input at its limit" checks it.
    fn batchBytes(uplinks: usize, reach: usize, allow: usize, dns: usize) usize {
        return 32 * 1024 + (uplinks + 2 * reach + uplinks * allow + 4 * dns) * 512;
    }

    /// Sends a batch and reads one answer per message that asked for one: the first error, or
    /// `.SUCCESS` when the batch was committed.
    fn send(s: *Socket, bytes: []const u8, first: u32, last: u32, acks: u32) !linux.E {
        const sent = linux.sendto(s.fd, bytes.ptr, bytes.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return linux.errno(sent);
        var result: linux.E = .SUCCESS;
        var got: u32 = 0;
        var buf: [16 * 1024]u8 align(4) = undefined;
        while (got < acks) {
            const n = linux.recvfrom(s.fd, &buf, buf.len, 0, null, null);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) return error.NoAnswer;
            var it: Messages = .{ .buf = buf[0..n] };
            while (it.next()) |m| {
                if (m.hdr.seq < first or m.hdr.seq > last) continue;
                if (m.hdr.type != @backingInt(linux.NetlinkMessageType.ERROR)) continue;
                got += 1;
                const e = errorOf(m.body);
                if (result == .SUCCESS and e != .SUCCESS) result = e;
            }
        }
        return result;
    }

    const ChainInfo = struct { policy: ?u32 };

    /// The chain `name` of `ip <tbl>`, or null when the host has no such table or chain.
    fn chain(s: *Socket, tbl: []const u8, name: []const u8) !?ChainInfo {
        var buf: [256]u8 align(4) = undefined;
        var b: Batch = .{ .buf = &buf, .seq = s.seq, .first_seq = s.seq };
        b.start(msgType(.GETCHAIN), linux.NLM_F_REQUEST | linux.NLM_F_ACK);
        b.put(GenMsg, .{ .family = nfproto_ipv4 });
        b.attrStr(nfta_chain_table, tbl);
        b.attrStr(nfta_chain_name, name);
        b.endMsg();
        s.seq = b.seq + 1;
        const sent = linux.sendto(s.fd, &buf, b.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return error.NetlinkSend;
        var info: ?ChainInfo = null;
        var rbuf: [16 * 1024]u8 align(4) = undefined;
        while (true) {
            const n = linux.recvfrom(s.fd, &rbuf, rbuf.len, 0, null, null);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) return error.NoAnswer;
            var it: Messages = .{ .buf = rbuf[0..n] };
            while (it.next()) |m| {
                if (m.hdr.seq != b.seq) continue;
                if (m.hdr.type == @backingInt(linux.NetlinkMessageType.ERROR)) {
                    return switch (errorOf(m.body)) {
                        .SUCCESS => info,
                        .NOENT => null,
                        else => |e| {
                            std.log.debug("nftables: get chain {s}: {s}", .{ name, @tagName(e) });
                            return error.Netlink;
                        },
                    };
                }
                var c: ChainInfo = .{ .policy = null };
                var attrs: Attrs = .{ .buf = m.body[@min(m.body.len, @sizeOf(GenMsg))..] };
                while (attrs.next()) |a| if (a.type == nfta_chain_policy and a.data.len == 4) {
                    c.policy = std.mem.readInt(u32, a.data[0..4], .big);
                };
                info = c;
            }
        }
    }

    /// The packets counted under `addr` in the runner's set `set`: 0 when it has none, null when
    /// there is no such set.
    fn setPackets(s: *Socket, set: []const u8, addr: [4]u8) !?u64 {
        var buf: [256]u8 align(4) = undefined;
        var b: Batch = .{ .buf = &buf, .seq = s.seq, .first_seq = s.seq };
        b.start(msgType(.GETSETELEM), linux.NLM_F_REQUEST | linux.NLM_F_DUMP);
        b.put(GenMsg, .{ .family = nfproto_ipv4 });
        b.attrStr(nfta_set_elem_list_table, table);
        b.attrStr(nfta_set_elem_list_set, set);
        b.endMsg();
        return s.dumpPackets(&b, addr);
    }

    /// The packets counted by the rules of the runner's chain `name`; null when there is none.
    fn chainPackets(s: *Socket, name: []const u8) !?u64 {
        var buf: [256]u8 align(4) = undefined;
        var b: Batch = .{ .buf = &buf, .seq = s.seq, .first_seq = s.seq };
        b.start(msgType(.GETRULE), linux.NLM_F_REQUEST | linux.NLM_F_DUMP);
        b.put(GenMsg, .{ .family = nfproto_ipv4 });
        b.attrStr(nfta_rule_table, table);
        b.attrStr(nfta_rule_chain, name);
        b.endMsg();
        return s.dumpPackets(&b, null);
    }

    /// Sends the dump request `b` holds and adds up the counters in what comes back: a set's
    /// elements' for `addr`, or the rules' with none given.
    fn dumpPackets(s: *Socket, b: *const Batch, addr: ?[4]u8) !?u64 {
        s.seq = b.seq + 1;
        const sent = linux.sendto(s.fd, b.buf.ptr, b.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return error.NetlinkSend;
        var total: u64 = 0;
        var rbuf: [64 * 1024]u8 align(4) = undefined;
        while (true) {
            const n = linux.recvfrom(s.fd, &rbuf, rbuf.len, 0, null, null);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) return error.NoAnswer;
            var it: Messages = .{ .buf = rbuf[0..n] };
            while (it.next()) |m| {
                if (m.hdr.seq != b.seq) continue;
                if (m.hdr.type == @backingInt(linux.NetlinkMessageType.DONE)) return total;
                if (m.hdr.type == @backingInt(linux.NetlinkMessageType.ERROR)) return switch (errorOf(m.body)) {
                    .SUCCESS => total,
                    .NOENT => null,
                    else => error.Netlink,
                };
                total += if (addr) |a| elementPackets(m.body, a) else rulePackets(m.body);
            }
        }
    }

    /// Adds to `out` every rule of `ip <tbl> <chain>` that matches an interface named as the
    /// bridge: the runner's, made by this or by P1. Nothing when the host has no such chain.
    fn bridgeRules(
        s: *Socket,
        tbl: []const u8,
        name: []const u8,
        out: *std.ArrayList(Stale),
    ) !void {
        var buf: [256]u8 align(4) = undefined;
        var b: Batch = .{ .buf = &buf, .seq = s.seq, .first_seq = s.seq };
        b.start(msgType(.GETRULE), linux.NLM_F_REQUEST | linux.NLM_F_DUMP);
        b.put(GenMsg, .{ .family = nfproto_ipv4 });
        b.attrStr(nfta_rule_table, tbl);
        b.attrStr(nfta_rule_chain, name);
        b.endMsg();
        s.seq = b.seq + 1;
        const sent = linux.sendto(s.fd, &buf, b.len, 0, null, 0);
        if (linux.errno(sent) != .SUCCESS) return error.NetlinkSend;
        var rbuf: [64 * 1024]u8 align(4) = undefined;
        while (true) {
            const n = linux.recvfrom(s.fd, &rbuf, rbuf.len, 0, null, null);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) return error.NoAnswer;
            var it: Messages = .{ .buf = rbuf[0..n] };
            while (it.next()) |m| {
                if (m.hdr.seq != b.seq) continue;
                if (m.hdr.type == @backingInt(linux.NetlinkMessageType.DONE)) return;
                if (m.hdr.type == @backingInt(linux.NetlinkMessageType.ERROR)) {
                    return switch (errorOf(m.body)) {
                        .SUCCESS, .NOENT => {},
                        else => error.Netlink,
                    };
                }
                if (ruleNamesBridge(m.body)) |handle| out.appendBounded(.{
                    .table = tbl,
                    .chain = name,
                    .handle = handle,
                }) catch return error.TooManyRules;
            }
        }
    }
};

/// The packets the counters of a dumped rule have counted.
fn rulePackets(body: []const u8) u64 {
    var total: u64 = 0;
    var attrs: Attrs = .{ .buf = body[@min(body.len, @sizeOf(GenMsg))..] };
    while (attrs.next()) |a| if (a.type == nfta_rule_expressions) {
        var elems: Attrs = .{ .buf = a.data };
        while (elems.next()) |e| total += counterPackets(e.data);
    };
    return total;
}

/// The packets counted by `addr`'s element, of those in a dumped message of a set's.
fn elementPackets(body: []const u8, addr: [4]u8) u64 {
    var total: u64 = 0;
    var attrs: Attrs = .{ .buf = body[@min(body.len, @sizeOf(GenMsg))..] };
    while (attrs.next()) |a| if (a.type == nfta_set_elem_list_elements) {
        var elems: Attrs = .{ .buf = a.data };
        while (elems.next()) |e| {
            var ours = false;
            var packets: u64 = 0;
            var fields: Attrs = .{ .buf = e.data };
            while (fields.next()) |f| switch (f.type) {
                nfta_set_elem_key => {
                    var values: Attrs = .{ .buf = f.data };
                    while (values.next()) |v| ours = ours or (v.type == nfta_data_value and std.mem.eql(u8, v.data, &addr));
                },
                nfta_set_elem_expr => packets = counterPackets(f.data),
                else => {},
            };
            if (ours) total += packets;
        }
    };
    return total;
}

/// A `counter` expression's packets; 0 for any other expression.
fn counterPackets(elem: []const u8) u64 {
    var name: []const u8 = "";
    var packets: u64 = 0;
    var attrs: Attrs = .{ .buf = elem };
    while (attrs.next()) |a| switch (a.type) {
        nfta_expr_name => name = std.mem.sliceTo(a.data, 0),
        nfta_expr_data => {
            var values: Attrs = .{ .buf = a.data };
            while (values.next()) |v| if (v.type == nfta_counter_packets and v.data.len == 8) {
                packets = std.mem.readInt(u64, v.data[0..8], .big);
            };
        },
        else => {},
    };
    return if (std.mem.eql(u8, name, "counter")) packets else 0;
}

/// The handle of a dumped rule (a NEWRULE message's body) when one of its expressions compares
/// an interface name with the bridge's; null otherwise.
fn ruleNamesBridge(body: []const u8) ?u64 {
    var handle: ?u64 = null;
    var names = false;
    var attrs: Attrs = .{ .buf = body[@min(body.len, @sizeOf(GenMsg))..] };
    while (attrs.next()) |a| switch (a.type) {
        nfta_rule_handle => if (a.data.len == 8) {
            handle = std.mem.readInt(u64, a.data[0..8], .big);
        },
        nfta_rule_expressions => {
            var elems: Attrs = .{ .buf = a.data };
            while (elems.next()) |e| names = names or exprNamesBridge(e.data);
        },
        else => {},
    };
    return if (names) handle else null;
}

fn exprNamesBridge(elem: []const u8) bool {
    var name: []const u8 = "";
    var data: []const u8 = "";
    var attrs: Attrs = .{ .buf = elem };
    while (attrs.next()) |a| switch (a.type) {
        nfta_expr_name => name = std.mem.sliceTo(a.data, 0),
        nfta_expr_data => data = a.data,
        else => {},
    };
    if (!std.mem.eql(u8, name, "cmp")) return false;
    var cmp_attrs: Attrs = .{ .buf = data };
    while (cmp_attrs.next()) |a| if (a.type == nfta_cmp_data) {
        var values: Attrs = .{ .buf = a.data };
        while (values.next()) |v| if (v.type == nfta_data_value) {
            // iptables' exact match, or nft's whole IFNAMSIZ with zeros.
            if (v.data.len >= bridge_name.len and v.data.len <= 16 and
                std.mem.startsWith(u8, v.data, bridge_name) and
                std.mem.allEqual(u8, v.data[bridge_name.len..], 0)) return true;
        };
    };
    return false;
}

fn errorOf(body: []const u8) linux.E {
    if (body.len < 4) return .INVAL;
    const code = std.mem.readInt(i32, body[0..4], builtin.cpu.arch.endian());
    if (code == 0) return .SUCCESS;
    return @fromBackingInt(@intCast(@as(u16, @intCast(-code))));
}

const Message = struct { hdr: Header, body: []const u8 };

/// The messages in one read from a netlink socket.
const Messages = struct {
    buf: []const u8,
    off: usize = 0,

    fn next(it: *Messages) ?Message {
        if (it.off + @sizeOf(Header) > it.buf.len) return null;
        const hdr = std.mem.bytesToValue(Header, it.buf[it.off..][0..@sizeOf(Header)]);
        if (hdr.len < @sizeOf(Header) or it.off + hdr.len > it.buf.len) return null;
        const body = it.buf[it.off + @sizeOf(Header) .. it.off + hdr.len];
        it.off += std.mem.alignForward(usize, hdr.len, 4);
        return .{ .hdr = hdr, .body = body };
    }
};

/// The attributes in a netlink payload (nested ones are read the same way from `data`).
const Attrs = struct {
    buf: []const u8,
    off: usize = 0,

    fn next(it: *Attrs) ?struct { type: u16, data: []const u8 } {
        if (it.off + @sizeOf(Attr) > it.buf.len) return null;
        const a = std.mem.bytesToValue(Attr, it.buf[it.off..][0..@sizeOf(Attr)]);
        if (a.len < @sizeOf(Attr) or it.off + a.len > it.buf.len) return null;
        const data = it.buf[it.off + @sizeOf(Attr) .. it.off + a.len];
        it.off += std.mem.alignForward(usize, a.len, 4);
        return .{ .type = a.type & ~@as(u16, nla_f_nested), .data = data };
    }
};

// --- tests ---

test "a dumped rule that names the bridge is the runner's; others are left alone" {
    var buf: [2048]u8 align(4) = undefined;
    for ([_]struct { name: []const u8, ours: bool }{
        .{ .name = bridge_name, .ours = true },
        .{ .name = "zr0\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00", .ours = true },
        .{ .name = "docker0\x00", .ours = false },
        .{ .name = "xzr0\x00", .ours = false },
        .{ .name = "zr0", .ours = false },
        .{ .name = "zr01\x00", .ours = false },
    }) |case| {
        var b: Batch = .{ .buf = &buf, .seq = 0, .first_seq = 0 };
        b.put(GenMsg, .{ .family = nfproto_ipv4 });
        b.attrStr(nfta_rule_table, "filter");
        b.attrBe64(nfta_rule_handle, 42);
        const r = b.begin(nfta_rule_expressions);
        b.ifname(.iif, .eq, case.name);
        b.counter();
        b.verdict(nf_accept);
        b.end(r);
        try std.testing.expect(!b.overflow);
        const got = ruleNamesBridge(buf[0..b.len]);
        try std.testing.expectEqual(if (case.ours) @as(?u64, 42) else null, got);
    }
}

test "the batch: begin, every message acknowledged, end, within its buffer" {
    var buf: [32 * 1024]u8 align(4) = undefined;
    var b: Batch = .init(&buf, 100);
    const stale = [_]Stale{.{ .table = "filter", .chain = "FORWARD", .handle = 7 }};
    const dns = [_][4]u8{ .{ 100, 100, 100, 100 }, .{ 192, 168, 1, 1 } };
    ruleBatch(&b, net.Subnet.default, &.{ "eth0", "wlp0s20f3" }, &dns, &.{}, &.{}, .{
        .accept_in = &.{ "FORWARD", "DOCKER-USER" },
        .stale = &stale,
    });
    const bytes = b.finish();
    try std.testing.expect(!b.overflow);
    var it: Messages = .{ .buf = bytes };
    var types: std.ArrayList(u16) = .empty;
    defer types.deinit(std.testing.allocator);
    while (it.next()) |m| try types.append(std.testing.allocator, m.hdr.type);
    try std.testing.expectEqual(@as(u16, nfnl_msg_batch_begin), types.items[0]);
    try std.testing.expectEqual(@as(u16, nfnl_msg_batch_end), types.getLast());
    // The table and its rules' removal, 2 sets, 6 chains, 2 uplinks' accepts and 10 more rules of
    // ours (2 of them dropping what a job's port itself sends the host), 2 in each chain that
    // drops, the 6 blocked ranges', UDP and TCP to 2 nameservers in forward and input, 1 removal,
    // and 2 accepts in each of the host's 2 chains.
    try std.testing.expectEqual(@as(u32, 2 + 2 + 6 + 12 + 4 + net.lan_blocked.len + 2 * 2 * 2 + 1 + 4), b.acks);
    try std.testing.expectEqual(@as(usize, b.acks + 2), types.items.len);
}

test "the batch fits every input at its limit" {
    var ups: [16][]const u8 = undefined;
    for (&ups) |*u| u.* = "wlp0s20f3-long1";
    var dns: [max_shared_dns][4]u8 = undefined;
    for (&dns, 0..) |*d, i| d.* = .{ 10, 0, 0, @truncate(i + 1) };
    var reach: [net.max_reach]net.Reach = undefined;
    for (&reach, 0..) |*r, i| r.* = .{ .addr = .{ 10, 1, @truncate(i / 256), @truncate(i % 256) }, .port = 3398 };
    var allow: [net.max_egress_allow]net.Prefix = undefined;
    for (&allow, 0..) |*p, i| p.* = .{ .base = .{ 10, @truncate(i), 0, 0 }, .len = 16 };
    var stale: [64]Stale = undefined;
    for (&stale) |*st| st.* = .{ .table = "filter", .chain = "DOCKER-USER", .handle = 7 };
    const buf = try std.testing.allocator.alignedAlloc(u8, .@"4", Socket.batchBytes(ups.len, reach.len, allow.len, dns.len));
    defer std.testing.allocator.free(buf);
    var b: Batch = .init(buf, 100);
    ruleBatch(&b, net.Subnet.default, &ups, &dns, &reach, &allow, .{
        .accept_in = &.{ "FORWARD", "DOCKER-USER", "INPUT" },
        .stale = &stale,
    });
    _ = b.finish();
    try std.testing.expect(!b.overflow);
    // Sent whole: under the default netlink socket buffer (`net.core.wmem_default`).
    try std.testing.expect(b.len < 212_992);
}

test "the instances jobs may reach add one accept each, the loopback's in input alone" {
    const count = struct {
        fn acks(reach: []const net.Reach) u32 {
            var buf: [32 * 1024]u8 align(4) = undefined;
            var b: Batch = .init(&buf, 100);
            ruleBatch(&b, net.Subnet.default, &.{"eth0"}, &.{}, reach, &.{}, .{ .accept_in = &.{}, .stale = &.{} });
            _ = b.finish();
            std.testing.expect(!b.overflow) catch @panic("the batch overflowed");
            return b.acks;
        }
    }.acks;
    const none = count(&.{});
    // On another address: one accept in forward and one in input.
    try std.testing.expectEqual(none + 2, count(&.{.{ .addr = .{ 100, 64, 0, 5 }, .port = 3000 }}));
    // On the loopback: one accept in input, at the bridge's address.
    try std.testing.expectEqual(none + 1, count(&.{.{ .addr = .{ 127, 0, 0, 1 }, .port = 3300 }}));
    // Both an address and the loopback: they add up.
    try std.testing.expectEqual(none + 3, count(&.{
        .{ .addr = .{ 127, 0, 0, 1 }, .port = 3300 },
        .{ .addr = .{ 10, 0, 0, 43 }, .port = 3300 },
    }));
}

test "each process's instances and nameservers are kept by the others' rules, and a dead process's are dropped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(std.testing.io, &path_buf)];
    var file_buf: [std.fs.max_path_bytes + 8]u8 = undefined;
    const text = try std.fmt.bufPrint(&file_buf, "{s}/reach", .{dir});
    file_buf[text.len] = 0;
    const file: [:0]const u8 = file_buf[0..text.len :0];
    const saved = reach_path;
    reach_path = file;
    defer reach_path = saved;
    const gitea: net.Reach = .{ .addr = .{ 127, 0, 0, 1 }, .port = 3300 };
    const forgejo: net.Reach = .{ .addr = .{ 10, 0, 0, 43 }, .port = 3400 };
    const dead: net.Reach = .{ .addr = .{ 10, 0, 0, 9 }, .port = 22 };
    const ns_mine: [4]u8 = .{ 198, 51, 100, 53 };
    const ns_init: [4]u8 = .{ 192, 0, 2, 53 };
    const ns_dead: [4]u8 = .{ 203, 0, 113, 53 };
    // Two live processes (this one, and init) and one that is gone.
    const me = linux.getpid();
    var lines: [6]Shared = .{
        .{ .pid = 1, .what = .{ .reach = forgejo } },
        .{ .pid = 1, .what = .{ .dns = ns_init } },
        .{ .pid = 2147483000, .what = .{ .reach = dead } },
        .{ .pid = 2147483000, .what = .{ .dns = ns_dead } },
        .{ .pid = me, .what = .{ .reach = gitea } },
        .{ .pid = me, .what = .{ .dns = ns_mine } },
    };
    writeShared(&lines);
    // This process makes rules for its own set: the other live process's is in them too.
    var merged_buf: [max_shared]net.Reach = undefined;
    const merged = mergedReach(&.{gitea}, &merged_buf);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
    try std.testing.expect(std.meta.eql(merged[0], gitea) and std.meta.eql(merged[1], forgejo));
    // And the other's rules (its own set is the other's alone) keep this process's.
    var other_buf: [max_shared]net.Reach = undefined;
    const other = mergedReach(&.{forgejo}, &other_buf);
    try std.testing.expectEqual(@as(usize, 2), other.len);
    // The same for nameservers: the other's rules keep this process's resolver, the dead one's goes.
    var dns_buf: [max_shared_dns][4]u8 = undefined;
    const dns = mergedDns(&.{ns_init}, &dns_buf);
    try std.testing.expectEqual(@as(usize, 2), dns.len);
    try std.testing.expectEqualSlices(u8, &ns_init, &dns[0]);
    try std.testing.expectEqualSlices(u8, &ns_mine, &dns[1]);
    // Publishing drops the dead process's lines and keeps this one's nameserver.
    publishReach(me, &.{gitea});
    var after: [max_shared]Shared = undefined;
    try std.testing.expectEqual(@as(usize, 4), readShared(&after));
    // New nameservers replace this process's old ones, and keep its instances.
    recordOwn(me, .dns, &.{}, &.{ ns_init, .{ 198, 51, 100, 54 } });
    try std.testing.expectEqual(@as(usize, 5), readShared(&after));
    // Each once: init's and this process's 192.0.2.53, and 198.51.100.54.
    try std.testing.expectEqual(@as(usize, 2), mergedDns(&.{}, &dns_buf).len);
    try std.testing.expectEqual(@as(usize, 2), mergedReach(&.{}, &merged_buf).len);
    // The end drops all of this process's lines.
    forget(me);
    try std.testing.expectEqual(@as(usize, 2), readShared(&after));
}

/// What `contendedApply` found: how many `apply`s failed, and the first one's reason.
const Contended = struct {
    unavailable: bool = false,
    failures: std.atomic.Value(u32) = .init(0),
    first: [128]u8 = undefined,
    first_len: usize = 0,
    mu: std.atomic.Mutex = .unlocked,
};

const makers = 8;
const applies = 25;

/// In a network namespace of its own (this thread's alone, and the threads it starts): the host's
/// `ip filter FORWARD` chain made, then `applies` of `apply` from each of `makers` threads at
/// once, as runners starting together on one host make them.
fn contendedApply(c: *Contended) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.unavailable = true;
        return;
    }
    var sock = Socket.open() catch {
        c.unavailable = true;
        return;
    };
    var buf: [1024]u8 align(4) = undefined;
    var b: Batch = .init(&buf, sock.seq);
    b.message(.NEWTABLE, linux.NLM_F_CREATE);
    b.attrStr(nfta_table_name, "filter");
    b.endMsg();
    b.message(.NEWCHAIN, linux.NLM_F_CREATE);
    b.attrStr(nfta_chain_table, "filter");
    b.attrStr(nfta_chain_name, "FORWARD");
    b.endMsg();
    const bytes = b.finish();
    const made = sock.send(bytes, b.first_seq, b.seq, b.acks) catch .INVAL;
    sock.close();
    if (made != .SUCCESS) {
        c.unavailable = true;
        return;
    }
    var threads: [makers]?std.Thread = @splat(null);
    for (&threads) |*t| t.* = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, applyRounds, .{c}) catch null;
    for (threads) |t| if (t) |th| th.join();
}

fn applyRounds(c: *Contended) void {
    for (0..applies) |_| {
        const why = apply(net.Subnet.default, &.{"eth0"}, &.{}, &.{}, &.{}, null) orelse continue;
        _ = c.failures.fetchAdd(1, .monotonic);
        while (!c.mu.tryLock()) std.atomic.spinLoopHint();
        defer c.mu.unlock();
        if (c.first_len == 0) {
            c.first_len = @min(why.len, c.first.len);
            @memcpy(c.first[0..c.first_len], why[0..c.first_len]);
        }
    }
}

test "native nft: rules made by several makers at once are all made, none lost to the others" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var c: Contended = .{};
    // Its own thread, so only it (and the threads it starts) leaves the host's namespace.
    const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, contendedApply, .{&c});
    t.join();
    if (c.unavailable) return error.SkipZigTest;
    const failed_n = c.failures.load(.monotonic);
    if (failed_n > 0) {
        std.debug.print("native nft: {d} of {d} rule batches failed, the first with: {s}\n", .{
            failed_n, makers * applies, c.first[0..c.first_len],
        });
        return error.TestUnexpectedResult;
    }
}

/// What `dockerPublished` found: a failure (the rules did not apply, the topology could not be
/// made), the script's lines, or that the test cannot run here (no network namespace, no `ip`,
/// `nft` or python3: a failure where `ZIG_RUNNER_REQUIRE_NATIVE=1`, as CI sets).
const Published = struct {
    skip: ?[]const u8 = null,
    failed: bool = false,
    why: [1024]u8 = undefined,
    why_len: usize = 0,
    out: [2048]u8 = undefined,
    out_len: usize = 0,

    /// Says why the test failed, in a buffer of its own: the thread's arena is gone when the
    /// test reads it.
    fn fail(c: *Published, comptime fmt: []const u8, args: anytype) void {
        c.failed = true;
        c.why_len = if (std.fmt.bufPrint(&c.why, fmt, args)) |text| text.len else |_| 0;
    }
};

/// The host's side of a published instance, in a network namespace of its own (this thread's):
/// the jobs' bridge `zr0` with two jobs A and B on it, a Docker-like bridge with a "container"
/// listening on :3000, the host's LAN address on a dummy interface, and Docker's rule for `-p
/// 10.1.0.48:3398:3000`, a DNAT in the nat table's prerouting. The runner's rules are applied
/// (`apply`) with the instance at `10.1.0.48:3398` the one jobs may reach, and then:
///
///  - A reaches the instance, and neither another published port nor the container itself;
///  - B, which may send any packet it likes, makes up packets of the kind the rule must not let
///    through, and the rule's own packet counter says whether one matched: a segment looking like
///    the instance's reply on A's connection (conntrack takes it for A's, un-NATs it to A and
///    sends it out of the bridge), and the same for a connection B opened with a source address
///    that is not its own (its reply-direction packets would leave by the bridge too).
fn dockerPublished(c: *Published, suffix: []const u8, dir: []const u8) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.skip = "no network namespace of its own";
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const tools = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "command -v ip nft python3 >/dev/null" } }) catch null;
    if (tools == null or tools.?.term != .exited or tools.?.term.exited != 0) {
        c.skip = "ip, nft or python3 is missing";
        return;
    }
    const setup =
        \\set -e
        \\sfx=$1; d=$2
        \\ip link set lo up
        \\# Loose or off, whatever the host's: a strict filter would drop what B makes up before `forward`,
        \\# with or without the rule, and the test would pass for the wrong reason.
        \\echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 0 > /proc/sys/net/ipv4/conf/default/rp_filter
        \\ip link add zr0 type bridge; ip addr add 10.211.0.1/16 dev zr0; ip link set zr0 up
        \\ip link add dk0 type bridge; ip addr add 172.17.0.1/16 dev dk0; ip link set dk0 up
        \\ip link add d0 type dummy; ip addr add 10.1.0.48/24 dev d0; ip link set d0 up
        \\for j in a b c; do ip netns add zrt-$j-$sfx; done
        \\for j in a:2 b:3; do
        \\  n=${j%:*}; h=${j#*:}
        \\  ip link add v$n type veth peer name v${n}1; ip link set v${n}1 netns zrt-$n-$sfx; ip link set v$n master zr0; ip link set v$n up
        \\  ip netns exec zrt-$n-$sfx sh -c "ip link set lo up; ip addr add 10.211.0.$h/16 dev v${n}1; ip link set v${n}1 up; ip route add default via 10.211.0.1"
        \\done
        \\ip link add vc type veth peer name vc1; ip link set vc1 netns zrt-c-$sfx; ip link set vc master dk0; ip link set vc up
        \\ip netns exec zrt-c-$sfx sh -c 'ip link set lo up; ip addr add 172.17.0.2/16 dev vc1; ip link set vc1 up; ip route add default via 172.17.0.1'
        \\echo 1 > /proc/sys/net/ipv4/ip_forward
        \\for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > $f; done
        \\# A probe that sees what reaches `forward` before the runner's rules (priority -10): a packet
        \\# that came in on the bridge and goes out of it, from the container's address (the NAT puts
        \\# the instance's back after `forward`), which only a reply made up for another job's
        \\# connection is.
        \\nft add table ip zrt_probe
        \\nft add chain ip zrt_probe seen '{ type filter hook forward priority -10; }'
        \\nft add rule ip zrt_probe seen iifname zr0 oifname zr0 ip saddr 172.17.0.2 tcp sport 3000 counter
        \\nft add table ip zrt_docker
        \\nft add chain ip zrt_docker pre '{ type nat hook prerouting priority -100; }'
        \\nft add rule ip zrt_docker pre ip daddr 10.1.0.48 tcp dport 3398 dnat to 172.17.0.2:3000
        \\nft add rule ip zrt_docker pre ip daddr 10.1.0.48 tcp dport 3399 dnat to 172.17.0.2:3000
        \\cat > $d/server.py <<'EOF'
        \\import socket, threading, time
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 3000)); s.listen()
        \\print("listening", flush=True)
        \\s.settimeout(1)
        \\def hold(c):
        \\    c.sendall(b"hi\n"); time.sleep(12); c.close()
        \\end = time.time() + 40
        \\while time.time() < end:
        \\    try: c, _ = s.accept()
        \\    except socket.timeout: continue
        \\    threading.Thread(target=hold, args=(c,), daemon=True).start()
        \\EOF
        \\cat > $d/hold.py <<'EOF'
        \\import socket, sys, time
        \\s = socket.create_connection(("10.1.0.48", 3398), 3)
        \\print("answer" if s.recv(8) else "silent", s.getsockname()[1], flush=True)
        \\time.sleep(8)
        \\EOF
        \\cat > $d/try.py <<'EOF'
        \\import socket, sys
        \\try:
        \\    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 3); print("answer" if s.recv(8) else "silent")
        \\except OSError:
        \\    print("refused")
        \\EOF
        \\cat > $d/spoof.py <<'EOF'
        \\import socket, struct, sys
        \\src, sport, dst, dport, flags, payload = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4]), int(sys.argv[5]), sys.argv[6].encode()
        \\def csum(b):
        \\    if len(b) % 2: b += b"\0"
        \\    t = sum(struct.unpack("!%dH" % (len(b) // 2), b))
        \\    t = (t >> 16) + (t & 0xffff); t += t >> 16
        \\    return ~t & 0xffff
        \\sa, da = socket.inet_aton(src), socket.inet_aton(dst)
        \\tcp = struct.pack("!HHLLBBHHH", sport, dport, 1000, 1000, 5 << 4, flags, 65535, 0, 0) + payload
        \\pseudo = sa + da + struct.pack("!BBH", 0, 6, len(tcp))
        \\tcp = tcp[:16] + struct.pack("!H", csum(pseudo + tcp)) + tcp[18:]
        \\ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(tcp), 4242, 0, 64, 6, 0) + sa + da
        \\ip = ip[:10] + struct.pack("!H", csum(ip)) + ip[12:]
        \\r = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
        \\r.sendto(ip + tcp, (dst, 0))
        \\EOF
        \\echo 1 > /proc/sys/net/netfilter/nf_conntrack_tcp_be_liberal
        \\# A server is listening once it says so, not after a guess at how long python3 takes to start;
        \\# one that never does fails the test with what it said (on stdout too, for a script whose
        \\# stderr is not shown).
        \\ready() { for i in $(seq 600); do grep -q listening "$1" 2>/dev/null && return; sleep 0.1; done; m="the server never listened: $(cat "$1")"; echo "$m"; echo "$m" >&2; exit 1; }
        \\ip netns exec zrt-c-$sfx python3 $d/server.py >$d/server.log 2>&1 &
        \\ready $d/server.log
    ;
    const ran = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", setup, "sh", suffix, dir } }) catch |e| {
        c.fail("the topology: {s}", .{@errorName(e)});
        return;
    };
    if (ran.term != .exited or ran.term.exited != 0) {
        c.fail("the topology: {s}", .{ran.stderr[0..@min(ran.stderr.len, 600)]});
        return;
    }
    if (apply(net.Subnet.default, &.{"d0"}, &.{}, &.{.{ .addr = .{ 10, 1, 0, 48 }, .port = 3398 }}, &.{}, null)) |why| {
        c.fail("apply: {s}", .{why});
        return;
    }
    const attack =
        \\sfx=$1; d=$2
        \\# A counter, or NaN when the output has changed and nothing parses: the checks below then fail.
        \\num() { v=$(sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p' | head -1); echo "${v:-NaN}"; }
        \\cnt() { nft list chain ip zig_runner forward | grep 'ct original ip daddr' | num; }
        \\probe() { nft list chain ip zrt_probe seen | grep 'sport 3000' | num; }
        \\echo "other_port $(ip netns exec zrt-a-$sfx python3 $d/try.py 10.1.0.48 3399)"
        \\echo "container $(ip netns exec zrt-a-$sfx python3 $d/try.py 172.17.0.2 3000)"
        \\ip netns exec zrt-a-$sfx python3 $d/hold.py > $d/a.out &
        \\for i in $(seq 50); do grep -q answer $d/a.out 2>/dev/null && break; sleep 0.2; done
        \\echo "instance $(cut -d' ' -f1 $d/a.out)"
        \\# The masquerade keeps a source port that is free: the reply's destination port is A's own.
        \\m=$(cut -d' ' -f2 $d/a.out)
        \\n0=$(cnt)
        \\# The positive control: A's handshake matched the rule, or the counter below counts nothing.
        \\echo "rule_matched $([ "$n0" -gt 0 ] 2>/dev/null && echo yes || echo NO)"
        \\# B: a segment that looks like the instance's reply on A's connection.
        \\ip netns exec zrt-b-$sfx python3 $d/spoof.py 172.17.0.2 3000 172.17.0.1 "$m" 16 SPOOF1
        \\sleep 0.5
        \\n1=$(cnt)
        \\echo "spoofed_reply $([ "$n1" = "$n0" ] && echo dropped || echo passed)"
        \\# B: a connection with a source that is not its own, then reply-direction packets of it.
        \\ip netns exec zrt-b-$sfx python3 $d/spoof.py 10.211.0.250 41000 10.1.0.48 3398 2 ""
        \\sleep 0.5
        \\n2=$(cnt)
        \\# Another positive control: a packet of the first direction from B reaches `forward` and is
        \\# counted, so B's packets do get that far.
        \\echo "probe_counted $([ "$n2" -eq $((n1 + 1)) ] 2>/dev/null && echo yes || echo NO)"
        \\ip netns exec zrt-b-$sfx python3 $d/spoof.py 172.17.0.2 3000 172.17.0.1 41000 16 SPOOF2
        \\sleep 0.5
        \\n3=$(cnt)
        \\echo "spoofed_source_reply $([ "$n3" = "$n2" ] && echo dropped || echo passed)"
        \\# Both made-up replies were un-NATed, routed out of the bridge and seen by `forward`: it is the
        \\# runner's rule that did not take them.
        \\echo "reached_forward $(probe)"
        \\echo "counter $n0 $n1 $n2 $n3"
    ;
    const got = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", attack, "sh", suffix, dir } }) catch |e| {
        c.fail("the probes: {s}", .{@errorName(e)});
        return;
    };
    c.out_len = @min(got.stdout.len, c.out.len);
    @memcpy(c.out[0..c.out_len], got.stdout[0..c.out_len]);
}

test "native nft: a job reaches an instance Docker publishes, and a job cannot use the rule for anything else" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    // Names of this run's own, so that a run that died leaves none that this one meets.
    const suffix = try std.fmt.allocPrint(arena, "{d}", .{linux.getpid()});
    const required = blk: {
        var env = try std.testing.environ.createMap(arena);
        break :blk std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    };
    var c: Published = .{};
    const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, dockerPublished, .{ &c, suffix, dir });
    t.join();
    // Whatever happened, the container's server is stopped (deleting a namespace does not end the
    // processes in it) and the namespaces made are removed.
    const clean = try std.fmt.allocPrint(
        arena,
        "for j in a b c; do for p in $(ip netns pids zrt-$j-{s} 2>/dev/null); do kill $p; done; ip netns del zrt-$j-{s} 2>/dev/null; done; true",
        .{ suffix, suffix },
    );
    _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", clean } }) catch {};
    if (c.skip) |why| {
        if (required) {
            std.debug.print("native nft: cannot run ({s}), and ZIG_RUNNER_REQUIRE_NATIVE=1\n", .{why});
            return error.TestUnexpectedResult;
        }
        return error.SkipZigTest;
    }
    if (c.failed) {
        std.debug.print("native nft: {s}\n", .{c.why[0..c.why_len]});
        return error.TestUnexpectedResult;
    }
    const out = c.out[0..c.out_len];
    errdefer std.debug.print("native nft: {s}\n", .{out});
    try std.testing.expect(std.mem.indexOf(u8, out, "instance answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "other_port answer") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "container answer") == null);
    // The controls first: the rule matched A's handshake, B's first-direction packet reached `forward`
    // and was counted, and the made-up replies got as far as `forward` (so it was the rule, not an
    // earlier filter, that did not take them).
    try std.testing.expect(std.mem.indexOf(u8, out, "rule_matched yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "probe_counted yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "reached_forward 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "NaN") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "spoofed_reply dropped") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "spoofed_source_reply dropped") != null);
}
/// What `pinned` found (see `Published`).
const Pinned = struct {
    skip: ?[]const u8 = null,
    failed: bool = false,
    why: [1024]u8 = undefined,
    why_len: usize = 0,
    out: [2048]u8 = undefined,
    out_len: usize = 0,

    fn fail(c: *Pinned, comptime fmt: []const u8, args: anytype) void {
        c.failed = true;
        c.why_len = if (std.fmt.bufPrint(&c.why, fmt, args)) |text| text.len else |_| 0;
    }
};

/// The host of two jobs on the bridge in a namespace of its own (this thread's): `zr0`, the
/// jobs' ports `zrh1` (job A, 10.211.1.3) and `zrh2` (job B, 10.211.1.4) pinned with `pinSource`
/// before they exist, as the job's network helper does, a Docker-like "container" published at
/// 10.1.0.48:3398, an uplink (a dummy interface with a route for 10.1.0.0/24), and the runner's
/// rules (`apply`). B, root in its namespace, sends what it likes:
///
///  - a packet from its own address to the instance: passes, and the reach rule counts it;
///  - the first packet of a connection to the instance and one to an address out of the uplink,
///    each with A's address as its source; an ARP whose sender is A's address; and the first
///    packet of one to the instance as A in a frame with a VLAN 0 tag, which the bridge's stack
///    takes as plain IPv4.
///
/// Probes ahead of the pin (a bridge table at pre-routing -300) must see all four arrive, the pin's
/// own counters must count them, and a probe after it (the `ip` forward hook, -10) must see none
/// of them and see B's own packet: so it is the pin that stops them.
fn pinned(c: *Pinned, suffix: []const u8, dir: []const u8, pin: bool) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.skip = "no network namespace of its own";
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const tools = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "command -v ip nft python3 >/dev/null" } }) catch null;
    if (tools == null or tools.?.term != .exited or tools.?.term.exited != 0) {
        c.skip = "ip, nft or python3 is missing";
        return;
    }
    const base =
        \\set -e
        \\sfx=$1; d=$2
        \\ip link set lo up
        \\echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 0 > /proc/sys/net/ipv4/conf/default/rp_filter
        \\ip link add zr0 type bridge; ip addr add 10.211.0.1/16 dev zr0; ip link set zr0 up
        \\ip link add dk0 type bridge; ip addr add 172.17.0.1/16 dev dk0; ip link set dk0 up
        \\ip link add d0 type dummy; ip addr add 10.1.0.48/24 dev d0; ip link set d0 up
        \\for j in a b c; do ip netns add zrt-$j-$sfx; done
        \\echo 1 > /proc/sys/net/ipv4/ip_forward
        \\nft add table ip zrt_docker
        \\nft add chain ip zrt_docker pre '{ type nat hook prerouting priority -100; }'
        \\nft add rule ip zrt_docker pre ip daddr 10.1.0.48 tcp dport 3398 dnat to 172.17.0.2:3000
        \\# Probes: ahead of the pin (bridge, pre-routing -300), and after it (ip, forward -10).
        \\nft add table bridge zrt_pre
        \\nft add chain bridge zrt_pre c '{ type filter hook prerouting priority -300; }'
        \\nft add rule bridge zrt_pre c iifname zrh2 ip saddr 10.211.1.3 counter
        \\nft add rule bridge zrt_pre c iifname zrh2 arp saddr ip 10.211.1.3 counter
        \\nft add rule bridge zrt_pre c iifname zrh2 arp saddr ether 02:00:00:00:00:01 counter
        \\nft add rule bridge zrt_pre c iifname zrh2 arp saddr ip 10.211.1.4 arp saddr ether 02:00:00:00:00:02 counter
        \\nft add rule bridge zrt_pre c iifname zrh2 ether type vlan counter
        \\# After the pin (bridge filter -200): the ARP that got through, as the bridge's stack would see it.
        \\nft add chain bridge zrt_pre p '{ type filter hook prerouting priority -100; }'
        \\nft add rule bridge zrt_pre p iifname zrh2 arp saddr ether 02:00:00:00:00:01 counter
        \\nft add rule bridge zrt_pre p iifname zrh2 arp saddr ip 10.211.1.4 arp saddr ether 02:00:00:00:00:02 counter
        \\nft add table ip zrt_post
        \\nft add chain ip zrt_post f '{ type filter hook forward priority -10; }'
        \\# SYNs only: without the pin a spoof reaches the instance, whose SYN-ACK goes to the real A, which resets it from the same port.
        \\nft add rule ip zrt_post f iifname zr0 ip saddr 10.211.1.3 tcp sport 43000-43002 'tcp flags & (syn | ack | rst) == syn' counter
        \\nft add rule ip zrt_post f iifname zr0 ip saddr 10.211.1.4 counter
    ;
    const ports =
        \\set -e
        \\sfx=$1; d=$2
        \\for j in a:1:3 b:2:4; do
        \\  n=${j%%:*}; r=${j#*:}; s=${r%%:*}; h=${r#*:}
        \\  ip link add zrh$s type veth peer name e0 address 02:00:00:00:00:0$s; ip link set e0 netns zrt-$n-$sfx; ip link set zrh$s master zr0; ip link set zrh$s up
        \\  ip netns exec zrt-$n-$sfx sh -c "echo 1 > /proc/sys/net/ipv6/conf/e0/disable_ipv6; ip link set lo up; ip addr add 10.211.1.$h/16 dev e0; ip link set e0 up; ip route add default via 10.211.0.1"
        \\done
        \\ip link add vc type veth peer name vc1; ip link set vc1 netns zrt-c-$sfx; ip link set vc master dk0; ip link set vc up
        \\ip netns exec zrt-c-$sfx sh -c 'ip link set lo up; ip addr add 172.17.0.2/16 dev vc1; ip link set vc1 up; ip route add default via 172.17.0.1'
        \\cat > $d/server.py <<'EOF'
        \\import socket, threading, time
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 3000)); s.listen()
        \\print("listening", flush=True)
        \\s.settimeout(1)
        \\def hold(c):
        \\    c.sendall(b"hi\n"); time.sleep(12); c.close()
        \\end = time.time() + 40
        \\while time.time() < end:
        \\    try: c, _ = s.accept()
        \\    except socket.timeout: continue
        \\    threading.Thread(target=hold, args=(c,), daemon=True).start()
        \\EOF
        \\cat > $d/try.py <<'EOF'
        \\import socket, sys
        \\try:
        \\    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 3); print("answer" if s.recv(8) else "silent")
        \\except OSError:
        \\    print("refused")
        \\EOF
        \\cat > $d/spoof.py <<'EOF'
        \\import socket, struct, sys
        \\src, sport, dst, dport, flags = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4]), int(sys.argv[5])
        \\def csum(b):
        \\    if len(b) % 2: b += b"\0"
        \\    t = sum(struct.unpack("!%dH" % (len(b) // 2), b))
        \\    t = (t >> 16) + (t & 0xffff); t += t >> 16
        \\    return ~t & 0xffff
        \\sa, da = socket.inet_aton(src), socket.inet_aton(dst)
        \\tcp = struct.pack("!HHLLBBHHH", sport, dport, 1000, 0, 5 << 4, flags, 65535, 0, 0)
        \\tcp = tcp[:16] + struct.pack("!H", csum(sa + da + struct.pack("!BBH", 0, 6, len(tcp)) + tcp)) + tcp[18:]
        \\ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(tcp), 4243, 0, 64, 6, 0) + sa + da
        \\ip = ip[:10] + struct.pack("!H", csum(ip)) + ip[12:]
        \\r = socket.socket(socket.AF_INET, socket.SOCK_RAW, socket.IPPROTO_RAW)
        \\r.sendto(ip + tcp, (dst, 0))
        \\EOF
        \\cat > $d/arp.py <<'EOF'
        \\import socket, struct, sys
        \\mac = bytes.fromhex(open("/sys/class/net/e0/address").read().strip().replace(":", ""))
        \\# argv[2], when given, is the sender hardware address inside the ARP (the frame's own source stays this link's).
        \\sha = bytes.fromhex(sys.argv[2].replace(":", "")) if len(sys.argv) > 2 else mac
        \\arp = struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + sha + socket.inet_aton(sys.argv[1]) + b"\0" * 6 + socket.inet_aton("10.211.0.1")
        \\s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW); s.bind(("e0", 0))
        \\s.send(b"\xff" * 6 + mac + struct.pack("!H", 0x0806) + arp)
        \\EOF
        \\cat > $d/vlan.py <<'EOF'
        \\import socket, struct, sys
        \\src, sport, dst, dport = sys.argv[1], int(sys.argv[2]), sys.argv[3], int(sys.argv[4])
        \\def csum(b):
        \\    if len(b) % 2: b += b"\0"
        \\    t = sum(struct.unpack("!%dH" % (len(b) // 2), b))
        \\    t = (t >> 16) + (t & 0xffff); t += t >> 16
        \\    return ~t & 0xffff
        \\sa, da = socket.inet_aton(src), socket.inet_aton(dst)
        \\tcp = struct.pack("!HHLLBBHHH", sport, dport, 1000, 0, 5 << 4, 2, 65535, 0, 0)
        \\tcp = tcp[:16] + struct.pack("!H", csum(sa + da + struct.pack("!BBH", 0, 6, len(tcp)) + tcp)) + tcp[18:]
        \\ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(tcp), 4244, 0, 64, 6, 0) + sa + da
        \\ip = ip[:10] + struct.pack("!H", csum(ip)) + ip[12:]
        \\mac = bytes.fromhex(open("/sys/class/net/e0/address").read().strip().replace(":", ""))
        \\gw = next(l.split()[3] for l in open("/proc/net/arp").read().splitlines()[1:] if l.split()[0] == "10.211.0.1")
        \\gw = bytes.fromhex(gw.replace(":", ""))
        \\# An 802.1Q tag with VLAN 0 (priority only): the bridge's stack drops it and takes the IPv4 inside.
        \\s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW); s.bind(("e0", 0))
        \\s.send(gw + mac + struct.pack("!HHH", 0x8100, 0, 0x0800) + ip + tcp)
        \\EOF
        \\cat > $d/hold.py <<'EOF'
        \\import socket, time
        \\s = socket.create_connection(("10.1.0.48", 3398), 3)
        \\print("answer" if s.recv(8) else "silent", flush=True)
        \\time.sleep(8)
        \\EOF
        \\# A server is listening once it says so, not after a guess at how long python3 takes to start;
        \\# one that never does fails the test with what it said (on stdout too, for a script whose
        \\# stderr is not shown).
        \\ready() { for i in $(seq 600); do grep -q listening "$1" 2>/dev/null && return; sleep 0.1; done; m="the server never listened: $(cat "$1")"; echo "$m"; echo "$m" >&2; exit 1; }
        \\ip netns exec zrt-c-$sfx python3 $d/server.py >$d/server.log 2>&1 &
        \\ready $d/server.log
    ;
    for (&[_][]const u8{base}) |script| {
        const ran = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", script, "sh", suffix, dir } }) catch |e| {
            c.fail("the topology: {s}", .{@errorName(e)});
            return;
        };
        if (ran.term != .exited or ran.term.exited != 0) {
            c.fail("the topology: {s}", .{ran.stderr[0..@min(ran.stderr.len, 600)]});
            return;
        }
    }
    // The pins first, before the ports exist, as the job's network helper makes them.
    if (pin) for ([_]struct { u32, [4]u8 }{ .{ 1, .{ 10, 211, 1, 3 } }, .{ 2, .{ 10, 211, 1, 4 } } }) |sa| {
        if (pinSource(sa[0], sa[1], .{ 2, 0, 0, 0, 0, std.math.lossyCast(u8, sa[0]) })) |why| {
            c.fail("pinSource: {s}", .{why});
            return;
        }
    };
    if (apply(net.Subnet.default, &.{"d0"}, &.{}, &.{.{ .addr = .{ 10, 1, 0, 48 }, .port = 3398 }}, &.{}, null)) |why| {
        c.fail("apply: {s}", .{why});
        return;
    }
    const made = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", ports, "sh", suffix, dir } }) catch |e| {
        c.fail("the ports: {s}", .{@errorName(e)});
        return;
    };
    if (made.term != .exited or made.term.exited != 0) {
        c.fail("the ports: {s}", .{made.stderr[0..@min(made.stderr.len, 600)]});
        return;
    }
    const attack =
        \\sfx=$1; d=$2
        \\num() { v=$(sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p' | head -1); echo "${v:-NaN}"; }
        \\reach() { nft list chain ip zig_runner forward | grep 'ct original ip daddr' | num; }
        \\pre_ip() { nft list chain bridge zrt_pre c | grep -v arp | grep 'ip saddr' | num; }
        \\pre_arp() { nft list chain bridge zrt_pre c | grep 'arp saddr' | num; }
        \\post_a() { nft list chain ip zrt_post f | grep 'saddr 10.211.1.3' | num; }
        \\post_b() { nft list chain ip zrt_post f | grep 'saddr 10.211.1.4' | num; }
        \\pin() { nft list table bridge zig_runner_pin2 2>/dev/null || echo none; }
        \\pin_ip() { t=$(pin); [ "$t" = none ] && echo none || echo "$t" | grep -v arp | grep 'ip saddr !=' | num; }
        \\pin_arp() { t=$(pin); [ "$t" = none ] && echo none || echo "$t" | grep 'arp saddr' | num; }
        \\pin_other() { t=$(pin); [ "$t" = none ] && echo none || echo "$t" | grep 'ether type !=' | grep -v saddr | num; }
        \\chain_n() { nft list chain bridge zrt_pre $1 | grep "$2" | num; }
        \\pin_arp_mac() { t=$(pin); [ "$t" = none ] && echo none || echo "$t" | grep 'arp saddr ether' | num; }
        \\pre_vlan() { nft list chain bridge zrt_pre c | grep -E 'ether type (vlan|8021q)' | num; }
        \\ip netns exec zrt-a-$sfx python3 $d/hold.py > $d/a.out &
        \\for i in $(seq 50); do grep -q answer $d/a.out 2>/dev/null && break; sleep 0.2; done
        \\echo "a_instance $(cut -d' ' -f1 $d/a.out)"
        \\r0=$(reach)
        \\echo "b_own_instance $(ip netns exec zrt-b-$sfx python3 $d/try.py 10.1.0.48 3398)"
        \\r1=$(reach)
        \\echo "b_own_counted $([ "$r1" -gt "$r0" ] 2>/dev/null && echo yes || echo NO)"
        \\ip netns exec zrt-b-$sfx python3 $d/spoof.py 10.211.1.3 43000 10.1.0.48 3398 2
        \\ip netns exec zrt-b-$sfx python3 $d/spoof.py 10.211.1.3 43001 10.1.0.77 80 2
        \\ip netns exec zrt-b-$sfx python3 $d/arp.py 10.211.1.3
        \\# The sender hardware address: B's own address with A's MAC inside (steering), then its own MAC (the positive control).
        \\ip netns exec zrt-b-$sfx python3 $d/arp.py 10.211.1.4 02:00:00:00:00:01
        \\ip netns exec zrt-b-$sfx python3 $d/arp.py 10.211.1.4
        \\ip netns exec zrt-b-$sfx python3 $d/vlan.py 10.211.1.3 43002 10.1.0.48 3398
        \\sleep 0.7
        \\echo "arrived_ip $(pre_ip) arp $(pre_arp) vlan $(pre_vlan)"
        \\echo "pin_dropped_ip $(pin_ip) arp $(pin_arp)"
        \\echo "pin_dropped_other $(pin_other)"
        \\bo=$(chain_n c 'arp saddr ip 10.211.1.4'); ao=$(chain_n p 'arp saddr ip 10.211.1.4')
        \\echo "arp_sha steered_before=$(chain_n c 'arp saddr ether 02:00:00:00:00:01') steered_after=$(chain_n p 'arp saddr ether 02:00:00:00:00:01') own_all_passed=$([ "$bo" -ge 1 ] 2>/dev/null && [ "$bo" = "$ao" ] && echo yes || echo NO) pin_dropped_sha $(pin_arp_mac)"
        \\echo "reached_forward spoof=$(post_a) own=$(post_b)"
        \\echo "a_still $(ip netns exec zrt-a-$sfx python3 $d/try.py 10.1.0.48 3398)"
    ;
    const got = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", attack, "sh", suffix, dir } }) catch |e| {
        c.fail("the probes: {s}", .{@errorName(e)});
        return;
    };
    c.out_len = @min(got.stdout.len, c.out.len);
    @memcpy(c.out[0..c.out_len], got.stdout[0..c.out_len]);
}

test "native nft: a job's packets carry its own source address, and nothing else of its use of the bridge changes" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const suffix = try std.fmt.allocPrint(arena, "p{d}", .{linux.getpid()});
    const required = blk: {
        var env = try std.testing.environ.createMap(arena);
        break :blk std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    };
    // Without the pin as well: the same attacks must get through then, or the test proves nothing.
    for ([_]bool{ true, false }) |pin| {
        var c: Pinned = .{};
        const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, pinned, .{ &c, suffix, dir, pin });
        t.join();
        const clean = try std.fmt.allocPrint(
            arena,
            "for j in a b c; do for p in $(ip netns pids zrt-$j-{s} 2>/dev/null); do kill $p; done; ip netns del zrt-$j-{s} 2>/dev/null; done; true",
            .{ suffix, suffix },
        );
        _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", clean } }) catch {};
        if (c.skip) |why| {
            if (required) {
                std.debug.print("native nft: cannot run ({s}), and ZIG_RUNNER_REQUIRE_NATIVE=1\n", .{why});
                return error.TestUnexpectedResult;
            }
            return error.SkipZigTest;
        }
        if (c.failed) {
            std.debug.print("native nft: {s}\n", .{c.why[0..c.why_len]});
            return error.TestUnexpectedResult;
        }
        const out = c.out[0..c.out_len];
        errdefer std.debug.print("native nft (pin {}): {s}\n", .{ pin, out });
        try std.testing.expect(std.mem.indexOf(u8, out, "NaN") == null);
        // Controls: A and B's own packets are unaffected and counted; the spoofs arrived ahead of the
        // pin (so they were sent and not lost before it).
        try std.testing.expect(std.mem.indexOf(u8, out, "a_instance answer") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "b_own_instance answer") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "b_own_counted yes") != null);
        // The `ip saddr` probe counts the tagged frame as well (nft's bridge family looks past the
        // tag), so three: the two plain spoofs and the tagged one.
        try std.testing.expect(std.mem.indexOf(u8, out, "arrived_ip 3 arp 1 vlan 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "a_still answer") != null);
        if (pin) {
            try std.testing.expect(std.mem.indexOf(u8, out, "pin_dropped_ip 2 arp 1") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "pin_dropped_other 1") != null);
            // The ARP naming A's MAC as its sender (B's own address in it) is dropped by the pin
            // alone; B's own ARP, with its own address and MAC, gets through (the positive control).
            try std.testing.expect(std.mem.indexOf(u8, out, "arp_sha steered_before=1 steered_after=0 own_all_passed=yes pin_dropped_sha 1") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "reached_forward spoof=0 own=") != null);
        } else {
            // No pin: the spoofs of A's address reach `forward` (the one to the instance, the one
            // out of the uplink, and the VLAN 0 tagged one to the instance).
            try std.testing.expect(std.mem.indexOf(u8, out, "pin_dropped_ip none arp none") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "arp_sha steered_before=1 steered_after=1 own_all_passed=yes pin_dropped_sha none") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "reached_forward spoof=3") != null);
        }
    }
}

/// What each way of protecting the bridge's table did (see `fdbWire`): the ports the job's helper
/// makes (`net.Socket.addVeth` with or without its FDB guard) and the pin's Ethernet source rule.
const FdbMode = struct { pin: bool, port: bool, ll_off: bool };

/// Jobs A (10.211.1.3, MAC 02:aa:..:01, port `zrh1`) and B (10.211.1.4, MAC 02:bb:..:02, `zrh2`) on
/// `zr0` in a network namespace of this thread's own, the ports made by the code the job's helper
/// runs. B, root in its namespace, sends 200 ARP requests, each from its own address and a made-up
/// Ethernet source, and 5 with A's MAC as the source. Probes: the host reaches a server in A before
/// and after; the bridge's table has no entry for a MAC of neither job before and after; whose port
/// A's MAC is on, and the pin's counter for the frames its rule dropped.
fn fdbWire(c: *Pinned, suffix: []const u8, dir: []const u8, mode: FdbMode) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.skip = "no network namespace of its own";
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const tools = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "command -v ip nft bridge python3 >/dev/null" } }) catch null;
    if (tools == null or tools.?.term != .exited or tools.?.term.exited != 0) {
        c.skip = "ip, nft, bridge or python3 is missing";
        return;
    }
    const mac_a: [6]u8 = .{ 0x02, 0xaa, 0, 0, 0, 1 };
    const mac_b: [6]u8 = .{ 0x02, 0xbb, 0, 0, 0, 2 };
    const topology =
        \\set -e
        \\sfx=$1; d=$2
        \\ip link set lo up
        \\ip link add zr0 type bridge; ip addr add 10.211.0.1/16 dev zr0; ip link set zr0 up
        \\echo 1 > /proc/sys/net/ipv6/conf/zr0/disable_ipv6
        \\for j in a b; do ip netns add zrt-$j-$sfx; done
        \\cat > $d/server.py <<'EOF'
        \\import socket, time
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 3000)); s.listen()
        \\print("listening", flush=True)
        \\s.settimeout(1)
        \\end = time.time() + 40
        \\while time.time() < end:
        \\    try: c, _ = s.accept()
        \\    except socket.timeout: continue
        \\    c.sendall(b"hi\n"); c.close()
        \\EOF
        \\cat > $d/try.py <<'EOF'
        \\import socket, sys
        \\try:
        \\    s = socket.create_connection((sys.argv[1], int(sys.argv[2])), 2); print("answer" if s.recv(8) else "silent")
        \\except OSError:
        \\    print("lost")
        \\EOF
        \\cat > $d/forge.py <<'EOF'
        \\import os, socket, struct
        \\mine = bytes.fromhex(open("/sys/class/net/eth0/address").read().strip().replace(":", ""))
        \\victim = bytes.fromhex("02aa00000001")
        \\s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW); s.bind(("eth0", 0))
        \\def frame(src, dst=b"\xff" * 6):
        \\    arp = struct.pack("!HHBBH", 1, 0x0800, 6, 4, 1) + mine + socket.inet_aton("10.211.1.4") + b"\0" * 6 + socket.inet_aton("10.211.0.1")
        \\    return dst + src + struct.pack("!H", 0x0806) + arp
        \\for i in range(200):
        \\    src = bytearray(os.urandom(6)); src[0] = (src[0] & 0xfe) | 0x02
        \\    s.send(frame(bytes(src)))
        \\for i in range(5):
        \\    s.send(frame(victim))
        \\# Unicast to A's MAC from B's own: neither A nor the host's stack should get it.
        \\for i in range(5):
        \\    s.send(frame(mine, victim))
        \\# To a link-local group address: the bridge handles it before its netfilter hooks.
        \\for i in range(20):
        \\    src = bytearray(os.urandom(6)); src[0] = (src[0] & 0xfe) | 0x02
        \\    s.send(frame(bytes(src), bytes.fromhex("0180c2000003")))
        \\EOF
        \\cat > $d/listen.py <<'EOF'
        \\import socket, struct, sys, time
        \\iface, dst, secs = sys.argv[1], bytes.fromhex(sys.argv[2]), float(sys.argv[3])
        \\s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.htons(3)); s.bind((iface, 0)); s.settimeout(0.2)
        \\n = 0; end = time.time() + secs
        \\while time.time() < end:
        \\    try: f = s.recv(2048)
        \\    except socket.timeout: continue
        \\    if f[0:6] == dst and f[6:12] == bytes.fromhex("02bb00000002") and f[12:14] == b"\x08\x06": n += 1
        \\print(n)
        \\EOF
    ;
    const ran = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", topology, "sh", suffix, dir } }) catch |e| {
        c.fail("the topology: {s}", .{@errorName(e)});
        return;
    };
    if (ran.term != .exited or ran.term.exited != 0) {
        c.fail("the topology: {s}", .{ran.stderr[0..@min(ran.stderr.len, 600)]});
        return;
    }
    var host = net.Socket.open() catch {
        c.fail("open rtnetlink", .{});
        return;
    };
    defer host.close();
    // As the helper does when it finds the bridge (the shell made it above).
    if (mode.ll_off) host.ensureBridge(net.Subnet.default) catch |e| {
        c.fail("ensureBridge: {s}", .{@errorName(e)});
        return;
    };
    for ([_]struct { u32, [4]u8, [6]u8, u8 }{
        .{ 1, .{ 10, 211, 1, 3 }, mac_a, 'a' },
        .{ 2, .{ 10, 211, 1, 4 }, mac_b, 'b' },
    }) |job| {
        const slot, const addr, const mac, const letter = job;
        // The pin first, then the port, as the job's network helper does.
        if (mode.pin) if (pinSource(slot, addr, mac)) |why| {
            c.fail("pinSource: {s}", .{why});
            return;
        };
        var path_buf: [96:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/run/netns/zrt-{c}-{s}", .{ letter, suffix }, 0) catch {
            c.fail("namespace path", .{});
            return;
        };
        const nsfd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(nsfd) != .SUCCESS) {
            c.fail("open {s}: {t}", .{ path, linux.errno(nsfd) });
            return;
        }
        const fd = std.math.lossyCast(linux.fd_t, nsfd);
        defer _ = linux.close(fd);
        host.addVeth(slot, fd, mac, mode.port) catch |e| {
            c.fail("addVeth {d}: {s}", .{ slot, @errorName(e) });
            return;
        };
        host.upPort(slot) catch |e| {
            c.fail("upPort {d}: {s}", .{ slot, @errorName(e) });
            return;
        };
        var cfg_buf: [512]u8 = undefined;
        const cfg = std.fmt.bufPrint(
            &cfg_buf,
            "ip netns exec zrt-{c}-{s} sh -c 'echo 1 > /proc/sys/net/ipv6/conf/eth0/disable_ipv6; ip link set lo up; ip addr add {d}.{d}.{d}.{d}/16 dev eth0; ip link set eth0 up; ip route add default via 10.211.0.1'",
            .{ letter, suffix, addr[0], addr[1], addr[2], addr[3] },
        ) catch {
            c.fail("configure", .{});
            return;
        };
        const done = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", cfg } }) catch |e| {
            c.fail("configure: {s}", .{@errorName(e)});
            return;
        };
        if (done.term != .exited or done.term.exited != 0) {
            c.fail("configure: {s}", .{done.stderr[0..@min(done.stderr.len, 600)]});
            return;
        }
    }
    const attack =
        \\sfx=$1; d=$2
        \\num() { v=$(sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p' | head -1); echo "${v:-NaN}"; }
        \\amac=02:aa:00:00:00:01; bmac=02:bb:00:00:00:02
        \\fdb() { bridge fdb show br zr0; }
        \\foreign() { fdb | grep -v -e "$amac" -e "$bmac" -e permanent -e static -e ' self' | wc -l; }
        \\a_on() { fdb | grep "^$amac" | grep -o 'dev zrh[0-9]*' | sort -u | tr '\n' ' '; }
        \\pin_saddr() { t=$(nft list table bridge zig_runner_pin2 2>/dev/null || echo none); [ "$t" = none ] && echo none || echo "$t" | grep 'ether saddr !=' | num; }
        \\# A server is listening once it says so, not after a guess at how long python3 takes to start;
        \\# one that never does fails the test with what it said (on stdout too, for a script whose
        \\# stderr is not shown).
        \\ready() { for i in $(seq 600); do grep -q listening "$1" 2>/dev/null && return; sleep 0.1; done; m="the server never listened: $(cat "$1")"; echo "$m"; echo "$m" >&2; exit 1; }
        \\ip netns exec zrt-a-$sfx python3 $d/server.py >$d/a.log 2>&1 &
        \\ip netns exec zrt-b-$sfx python3 $d/server.py >$d/b.log 2>&1 &
        \\ready $d/a.log && ready $d/b.log
        \\echo "before a=$(python3 $d/try.py 10.211.1.3 3000) b=$(python3 $d/try.py 10.211.1.4 3000)"
        \\echo "foreign_before $(foreign) a_on_before $(a_on)"
        \\python3 $d/listen.py zr0 02aa00000001 3 > $d/up.out &
        \\ip netns exec zrt-a-$sfx python3 $d/listen.py eth0 02aa00000001 3 > $d/ga.out &
        \\sleep 0.5
        \\ip netns exec zrt-b-$sfx python3 $d/forge.py
        \\sleep 3
        \\echo "unicast_to_a up=$(cat $d/up.out) a_got=$(cat $d/ga.out)"
        \\echo "foreign_after $(foreign) a_on_after $(a_on)"
        \\echo "pin_dropped $(pin_saddr)"
        \\echo "after a=$(python3 $d/try.py 10.211.1.3 3000) b=$(python3 $d/try.py 10.211.1.4 3000)"
        \\for p in $(ip netns pids zrt-a-$sfx zrt-b-$sfx 2>/dev/null); do :; done
    ;
    const got = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", attack, "sh", suffix, dir } }) catch |e| {
        c.fail("the probes: {s}", .{@errorName(e)});
        return;
    };
    // The teardown: A's veth deleted as `deleteVeth` does (`Socket.deleteVeth` looks the link up in
    // /sys/class/net, which is the test's mount namespace's, not this thread's network
    // namespace's), its entry (a static one) with it.
    const gone = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "ip link del zrh1; bridge fdb show br zr0 | grep ^02:aa:00:00:00:01 | grep -c 'dev zrh1 ' || true" } }) catch null;
    const left = if (gone) |g| std.mem.trim(u8, g.stdout, " \n") else "?";
    const text = std.fmt.bufPrint(&c.out, "{s}a_entries_on_deleted_port {s}\n", .{ got.stdout[0..@min(got.stdout.len, 1500)], left }) catch "";
    c.out_len = text.len;
}

test "native nft: a job's frames carry its veth's MAC, and cannot add or move entries of the bridge's table (#616)" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const suffix = try std.fmt.allocPrint(arena, "f{d}", .{linux.getpid()});
    const required = blk: {
        var env = try std.testing.environ.createMap(arena);
        break :blk std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    };
    // The first is the control: no protection, and the attacks must work, or the test proves nothing.
    const modes = [_]FdbMode{
        .{ .pin = false, .port = false, .ll_off = false },
        // The pin alone: the frames to a link-local group address skip it, and the bridge learns them.
        .{ .pin = true, .port = false, .ll_off = false },
        .{ .pin = true, .port = false, .ll_off = true },
        .{ .pin = false, .port = true, .ll_off = false },
        .{ .pin = true, .port = true, .ll_off = true },
    };
    for (modes) |mode| {
        var c: Pinned = .{};
        const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, fdbWire, .{ &c, suffix, dir, mode });
        t.join();
        const clean = try std.fmt.allocPrint(
            arena,
            "for j in a b; do for p in $(ip netns pids zrt-$j-{s} 2>/dev/null); do kill $p; done; ip netns del zrt-$j-{s} 2>/dev/null; done; true",
            .{ suffix, suffix },
        );
        _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", clean } }) catch {};
        if (c.skip) |why| {
            if (required) {
                std.debug.print("native nft: cannot run ({s}), and ZIG_RUNNER_REQUIRE_NATIVE=1\n", .{why});
                return error.TestUnexpectedResult;
            }
            return error.SkipZigTest;
        }
        if (c.failed) {
            std.debug.print("native nft: {s}\n", .{c.why[0..c.why_len]});
            return error.TestUnexpectedResult;
        }
        const out = c.out[0..c.out_len];
        std.debug.print("native nft #616 (pin {}, port guard {}, no link-local learning {}):\n{s}", .{ mode.pin, mode.port, mode.ll_off, out });
        try std.testing.expect(std.mem.indexOf(u8, out, "NaN") == null);
        // Both jobs reach their own: before the attack, always.
        try std.testing.expect(std.mem.indexOf(u8, out, "before a=answer b=answer") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "foreign_before 0 a_on_before dev zrh1 \n") != null);
        // Teardown: a deleted veth leaves no entry of its port.
        try std.testing.expect(std.mem.indexOf(u8, out, "a_entries_on_deleted_port 0") != null);
        // B's unicast frames to A's MAC reach neither A nor the host's stack (an isolated port
        // forwards nothing, and a static entry is not the bridge's own address).
        try std.testing.expect(std.mem.indexOf(u8, out, "unicast_to_a up=0 a_got=0") != null);
        if (mode.pin and !mode.port and !mode.ll_off) {
            // The pin alone, link-local learning not off: the 20 frames to 01:80:c2:00:00:03 are learned.
            try std.testing.expect(std.mem.indexOf(u8, out, "foreign_after 20 a_on_after dev zrh1 \n") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "after a=answer b=answer") != null);
        } else if (mode.pin or mode.port) {
            // Nothing added, nothing moved, A's traffic still arrives (and B's).
            try std.testing.expect(std.mem.indexOf(u8, out, "foreign_after 0 a_on_after dev zrh1 \n") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "after a=answer b=answer") != null);
        } else {
            // The attack: 200 made-up MACs and 20 more by link-local frames in the table, A's on B's port, A unreachable.
            try std.testing.expect(std.mem.indexOf(u8, out, "foreign_after 220 a_on_after dev zrh2 \n") != null);
            try std.testing.expect(std.mem.indexOf(u8, out, "after a=lost") != null);
        }
        if (mode.pin) {
            // The rule saw them: 200 made-up and 5 of A's.
            try std.testing.expect(std.mem.indexOf(u8, out, "pin_dropped 205") != null);
        } else {
            try std.testing.expect(std.mem.indexOf(u8, out, "pin_dropped none") != null);
        }
    }
}

/// Which of the two layers against frames to a link-local group address a run of `linkLocal` has:
/// the runner's `ip` rules (`apply`), the port's ingress rule (`Guard.dropLinkLocal`), and IPv6
/// off on the port (the sysctl the helper writes before the port is up).
const LinkLocalMode = struct { rules: bool, guard: bool, v6off: bool };

/// The host of a job B (10.211.1.4, MAC 02:bb:..:02, port `zrh2`, pinned with `pinSource`) on
/// `zr0` in a network namespace of this thread's own, an uplink (a dummy `d0`, 10.1.0.0/24) and a
/// host UDP service on 9999 (IPv4) and 9998 (IPv6). B, root in its namespace, sends frames to
/// 01:80:c2:00:00:03, the bridge's handling of which skips the pin: a UDP datagram, from an address
/// that is not B's, to the host's address on `zr0` (a host service), one to an address behind the
/// uplink (forwarded), and an IPv6 UDP datagram to the host's address on `zrh2` if it has one.
/// Counted: what the host's UDP sockets got, what reached the `forward` hook after the runner's
/// chain, and the pin's own counters.
fn linkLocal(c: *Pinned, suffix: []const u8, dir: []const u8, mode: LinkLocalMode) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.skip = "no network namespace of its own";
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const tools = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "command -v ip nft python3 >/dev/null" } }) catch null;
    if (tools == null or tools.?.term != .exited or tools.?.term.exited != 0) {
        c.skip = "ip, nft or python3 is missing";
        return;
    }
    const topology =
        \\set -e
        \\sfx=$1; d=$2
        \\ip link set lo up
        \\echo 0 > /proc/sys/net/ipv4/conf/all/rp_filter; echo 0 > /proc/sys/net/ipv4/conf/default/rp_filter
        \\ip link add zr0 type bridge; ip addr add 10.211.0.1/16 dev zr0; ip link set zr0 up
        \\echo 1 > /proc/sys/net/ipv6/conf/zr0/disable_ipv6
        \\ip link add d0 type dummy; ip addr add 10.1.0.48/24 dev d0; ip link set d0 up
        \\# An IPv6 address of the host's, on another interface: what the weak host model delivers from any port.
        \\ip -6 addr add fd00::48/64 dev d0 nodad
        \\echo 1 > /proc/sys/net/ipv4/ip_forward
        \\ip netns add zrt-b-$sfx
        \\# After the runner's chain (priority 0): only what it let through.
        \\nft add table ip zrt_post
        \\nft add chain ip zrt_post f '{ type filter hook forward priority 10; }'
        \\nft add rule ip zrt_post f iifname zrh2 counter
        \\ip link add zrh2 type veth peer name e0 address 02:bb:00:00:00:02; ip link set e0 netns zrt-b-$sfx; ip link set zrh2 master zr0
        \\# The probes' last frame (EtherType 0x88b5, a local experimental one), counted and dropped on
        \\# the port's ingress before anything else of it sees it (the ingress rule's chain is at 0).
        \\nft add table netdev zrt_last
        \\nft add chain netdev zrt_last in '{ type filter hook ingress device zrh2 priority -100; }'
        \\nft add rule netdev zrt_last in ether type 0x88b5 counter drop
        \\# A host service: bound, it says so ($d/<port>.ready); once $d/stop is there it counts what
        \\# came, all of it queued by then (`attack`), and prints it.
        \\cat > $d/udp.py <<'EOF'
        \\import os, socket, sys
        \\v6 = sys.argv[1] == "6"; port = int(sys.argv[2]); d = sys.argv[3]
        \\s = socket.socket(socket.AF_INET6 if v6 else socket.AF_INET, socket.SOCK_DGRAM)
        \\s.bind(("::" if v6 else "0.0.0.0", port)); s.settimeout(0.2)
        \\open("%s/%d.ready" % (d, port), "w").close()
        \\n = 0
        \\while not os.path.exists(d + "/stop"):
        \\    try: s.recvfrom(100); n += 1
        \\    except socket.timeout: pass
        \\s.setblocking(False)
        \\while True:
        \\    try: s.recvfrom(100); n += 1
        \\    except BlockingIOError: break
        \\print(n)
        \\EOF
        \\cat > $d/ll.py <<'EOF'
        \\import os, socket, struct, sys
        \\# On one CPU: its frames go through the port's receive queue on it, in the order sent, so
        \\# the last one counted on the port's ingress means the host's stack is done with the others.
        \\os.sched_setaffinity(0, [min(os.sched_getaffinity(0))])
        \\def csum(b):
        \\    if len(b) % 2: b += b"\0"
        \\    t = sum(struct.unpack("!%dH" % (len(b) // 2), b))
        \\    t = (t >> 16) + (t & 0xffff); t += t >> 16
        \\    return ~t & 0xffff
        \\mine = bytes.fromhex("02bb00000002")
        \\dst = bytes.fromhex("0180c2000003")
        \\s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW); s.bind(("e0", 0))
        \\def v4(src, dstip, dport):
        \\    udp = struct.pack("!HHHH", 40000, dport, 9, 0) + b"x"
        \\    ip = struct.pack("!BBHHHBBH", 0x45, 0, 20 + len(udp), 4245, 0, 64, 17, 0) + socket.inet_aton(src) + socket.inet_aton(dstip)
        \\    ip = ip[:10] + struct.pack("!H", csum(ip)) + ip[12:]
        \\    return dst + mine + struct.pack("!H", 0x0800) + ip + udp
        \\def v6(src, dstip, dport):
        \\    sa, da = socket.inet_pton(socket.AF_INET6, src), socket.inet_pton(socket.AF_INET6, dstip)
        \\    udp = struct.pack("!HHHH", 40000, dport, 9, 0) + b"x"
        \\    udp = udp[:6] + struct.pack("!H", csum(sa + da + struct.pack("!IBBBB", len(udp), 0, 0, 0, 17) + udp)) + udp[8:]
        \\    return dst + mine + struct.pack("!H", 0x86dd) + struct.pack("!IHBB", 0x60000000, len(udp), 17, 64) + sa + da + udp
        \\for i in range(5):
        \\    s.send(v4("10.211.1.4", "10.211.0.1", 9999))
        \\    s.send(v4("192.0.2.9", "10.211.0.1", 9999))
        \\    s.send(v4("10.211.1.4", "10.1.0.77", 9))
        \\    if len(sys.argv) > 1: s.send(v6("fe80::bb", sys.argv[1], 9998))
        \\s.send(b"\xff" * 6 + mine + struct.pack("!H", 0x88b5) + b"last" + b"\0" * 42)
        \\EOF
    ;
    const ran = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", topology, "sh", suffix, dir } }) catch |e| {
        c.fail("the topology: {s}", .{@errorName(e)});
        return;
    };
    if (ran.term != .exited or ran.term.exited != 0) {
        c.fail("the topology: {s}", .{ran.stderr[0..@min(ran.stderr.len, 600)]});
        return;
    }
    // As the job's network helper does: the pin before the port is made, the ingress rule once the
    // port exists, the runner's rules once.
    if (pinSource(2, .{ 10, 211, 1, 4 }, .{ 0x02, 0xbb, 0, 0, 0, 2 })) |why| {
        c.fail("pinSource: {s}", .{why});
        return;
    }
    if (mode.rules) if (apply(net.Subnet.default, &.{"d0"}, &.{}, &.{}, &.{}, null)) |why| {
        c.fail("apply: {s}", .{why});
        return;
    };
    if (mode.guard) {
        var guard = Guard.open() orelse {
            c.fail("Guard.open", .{});
            return;
        };
        defer guard.close();
        switch (guard.dropLinkLocal(2)) {
            .made => {},
            .unsupported => {
                c.skip = "the kernel has no nftables netdev family";
                return;
            },
            .failed => |why| {
                c.fail("dropLinkLocal: {s}", .{why});
                return;
            },
        }
    }
    const attack =
        \\sfx=$1; d=$2; v6off=$3
        \\num() { v=$(sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p' | head -1); echo "${v:-NaN}"; }
        \\[ "$v6off" = 1 ] && echo 1 > /proc/sys/net/ipv6/conf/zrh2/disable_ipv6
        \\ip link set zrh2 up
        \\ip netns exec zrt-b-$sfx sh -c "echo 1 > /proc/sys/net/ipv6/conf/e0/disable_ipv6; ip link set lo up; ip addr add 10.211.1.4/16 dev e0; ip link set e0 up; ip route add default via 10.211.0.1"
        \\sleep 1
        \\v6=fd00::48
        \\pin_sum() { nft list table bridge zig_runner_pin2 | sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p' | awk '{s+=$1} END {print s+0}'; }
        \\p0=$(pin_sum)
        \\rm -f $d/stop $d/9999.ready $d/9998.ready
        \\python3 $d/udp.py 4 9999 $d > $d/v4.out & l4=$!
        \\python3 $d/udp.py 6 9998 $d > $d/v6.out & l6=$!
        \\# The services bound before the first frame, however long Python takes to start (a bound
        \\# on a hang, not a time the frames need).
        \\for i in $(seq 600); do [ -e $d/9999.ready ] && [ -e $d/9998.ready ] && break; sleep 0.1; done
        \\ip netns exec zrt-b-$sfx python3 $d/ll.py $v6
        \\# Every frame handled once the last is counted (ll.py): what the services get is queued.
        \\last() { nft list chain netdev zrt_last in | sed -n 's/.*counter packets \([0-9][0-9]*\).*/\1/p'; }
        \\for i in $(seq 600); do [ "$(last)" = 1 ] && break; sleep 0.1; done
        \\echo "last_frame_counted $(last)"
        \\touch $d/stop; wait $l4 $l6
        \\echo "host_udp4 $(cat $d/v4.out) udp6 $(cat $d/v6.out)"
        \\echo "forwarded $(nft list chain ip zrt_post f | grep zrh2 | num)"
        \\echo "pin_counted $(( $(pin_sum) - p0 ))"
        \\t=$(nft list table netdev zig_runner_ll2 2>/dev/null) || t=none
        \\[ -z "$t" ] && t=none
        \\echo "ingress_dropped $([ "$t" = none ] && echo none || echo "$t" | num)"
    ;
    const got = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", attack, "sh", suffix, dir, if (mode.v6off) "1" else "0" } }) catch |e| {
        c.fail("the probes: {s}", .{@errorName(e)});
        return;
    };
    c.out_len = @min(got.stdout.len, c.out.len);
    @memcpy(c.out[0..c.out_len], got.stdout[0..c.out_len]);
}

test "native nft: a job's frames to a link-local group address reach nothing of the host's" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const suffix = try std.fmt.allocPrint(arena, "l{d}", .{linux.getpid()});
    const required = blk: {
        var env = try std.testing.environ.createMap(arena);
        break :blk std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    };
    // Neither layer is the control: the frames must get through then, or the test proves nothing.
    const modes = [_]LinkLocalMode{
        .{ .rules = false, .guard = false, .v6off = false },
        .{ .rules = true, .guard = false, .v6off = false },
        .{ .rules = false, .guard = true, .v6off = false },
        .{ .rules = false, .guard = false, .v6off = true },
        .{ .rules = true, .guard = true, .v6off = true },
    };
    for (modes) |mode| {
        var c: Pinned = .{};
        const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, linkLocal, .{ &c, suffix, dir, mode });
        t.join();
        const clean = try std.fmt.allocPrint(
            arena,
            "for p in $(ip netns pids zrt-b-{s} 2>/dev/null); do kill $p; done; ip netns del zrt-b-{s} 2>/dev/null; true",
            .{ suffix, suffix },
        );
        _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", clean } }) catch {};
        if (c.skip) |why| {
            if (required) {
                std.debug.print("native nft: cannot run ({s}), and ZIG_RUNNER_REQUIRE_NATIVE=1\n", .{why});
                return error.TestUnexpectedResult;
            }
            return error.SkipZigTest;
        }
        if (c.failed) {
            std.debug.print("native nft: {s}\n", .{c.why[0..c.why_len]});
            return error.TestUnexpectedResult;
        }
        const out = c.out[0..c.out_len];
        std.debug.print("native nft link-local (runner rules {}, port ingress rule {}, port IPv6 off {}):\n{s}", .{ mode.rules, mode.guard, mode.v6off, out });
        try std.testing.expect(std.mem.indexOf(u8, out, "NaN") == null);
        // The counts are of every frame sent, the last one handled (#889).
        try std.testing.expect(std.mem.indexOf(u8, out, "last_frame_counted 1\n") != null);
        // The pin never sees them, in any mode.
        try std.testing.expect(std.mem.indexOf(u8, out, "pin_counted 0") != null);
        // IPv4 (the host's service on 9999): the `ip` rules or the ingress rule stop it, and IPv6 off
        // does not touch it.
        const v4_open = !(mode.rules or mode.guard);
        try std.testing.expect(std.mem.indexOf(u8, out, if (v4_open) "host_udp4 10 " else "host_udp4 0 ") != null);
        // IPv6 (to an address of the host's on another interface, 5 frames): the `ip` rules do not
        // cover it, the ingress rule and IPv6 off each do.
        const v6_open = !(mode.guard or mode.v6off);
        try std.testing.expect(std.mem.indexOf(u8, out, if (v6_open) "udp6 5\n" else "udp6 0\n") != null);
        if (mode.guard) try std.testing.expect(std.mem.indexOf(u8, out, "ingress_dropped 20") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "forwarded 0") != null);
    }
}

/// What `lanBlocked` found, as `Published` holds it for the instance's test.
const Lan = Published;

/// The host in a network namespace of its own (this thread's): the jobs' bridge `zr0` with one job
/// on it, and an uplink `up0` (the host's default route) to a "LAN" namespace that holds the
/// router's private address, 192.168.77.2, and a public one, 203.0.113.5 (TEST-NET-3), both
/// answering on :8080. The runner's rules are applied with nothing allowed, and then with the
/// router's address allowed: the job reaches the public address both times, the router only the
/// second.
fn lanBlocked(c: *Lan, suffix: []const u8, dir: []const u8) void {
    const unshared = linux.unshare(linux.CLONE.NEWNET);
    if (linux.errno(unshared) != .SUCCESS) {
        c.skip = "no network namespace of its own";
        return;
    }
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = std.testing.io;
    const tools = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", "command -v ip python3 >/dev/null" } }) catch null;
    if (tools == null or tools.?.term != .exited or tools.?.term.exited != 0) {
        c.skip = "ip or python3 is missing";
        return;
    }
    const setup =
        \\set -e
        \\sfx=$1; d=$2
        \\ip link set lo up
        \\ip link add zr0 type bridge; ip addr add 10.211.0.1/16 dev zr0; ip link set zr0 up
        \\ip netns add zrt-j-$sfx; ip netns add zrt-lan-$sfx
        \\ip link add vj type veth peer name vj1; ip link set vj1 netns zrt-j-$sfx; ip link set vj master zr0; ip link set vj up
        \\ip netns exec zrt-j-$sfx sh -c "ip link set lo up; ip addr add 10.211.0.2/16 dev vj1; ip link set vj1 up; ip route add default via 10.211.0.1"
        \\ip link add up0 type veth peer name up1; ip link set up1 netns zrt-lan-$sfx
        \\ip addr add 192.168.77.1/24 dev up0; ip link set up0 up; ip route add default via 192.168.77.2
        \\ip netns exec zrt-lan-$sfx sh -c "ip link set lo up; ip addr add 192.168.77.2/24 dev up1; ip addr add 203.0.113.5/32 dev lo; ip link set up1 up"
        \\echo 1 > /proc/sys/net/ipv4/ip_forward
        \\cat > $d/serve.py <<'EOF'
        \\import socket
        \\s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("0.0.0.0", 8080)); s.listen(8)
        \\while True:
        \\    c, _ = s.accept(); c.sendall(b"hi"); c.close()
        \\EOF
        \\cat > $d/try.py <<'EOF'
        \\import socket, sys
        \\try:
        \\    s = socket.create_connection((sys.argv[1], 8080), 2); print("answer" if s.recv(2) else "silent")
        \\except OSError:
        \\    print("none")
        \\EOF
        \\ip netns exec zrt-lan-$sfx python3 $d/serve.py >/dev/null 2>&1 &
        \\sleep 0.5
    ;
    const ran = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", setup, "sh", suffix, dir } }) catch |e| {
        c.fail("the topology: {s}", .{@errorName(e)});
        return;
    };
    if (ran.term != .exited or ran.term.exited != 0) {
        c.fail("the topology: {s}", .{ran.stderr[0..@min(ran.stderr.len, 600)]});
        return;
    }
    const probe =
        \\sfx=$1; d=$2; tag=$3
        \\echo "$tag public $(ip netns exec zrt-j-$sfx python3 $d/try.py 203.0.113.5)"
        \\echo "$tag router $(ip netns exec zrt-j-$sfx python3 $d/try.py 192.168.77.2)"
        \\echo "$tag host $(ip netns exec zrt-j-$sfx python3 $d/try.py 10.211.0.1)"
    ;
    const job: [4]u8 = .{ 10, 211, 0, 2 };
    var out: std.ArrayList(u8) = .empty;
    const rounds = [_]struct { []const u8, []const net.Prefix }{
        .{ "blocked", &.{} },
        .{ "allowed", &.{.{ .base = .{ 192, 168, 77, 2 }, .len = 32 }} },
    };
    for (rounds) |round| {
        if (apply(net.Subnet.default, &.{"up0"}, &.{}, &.{}, round[1], null)) |why| {
            c.fail("apply: {s}", .{why});
            return;
        }
        // What was counted before the rules were made again is still there; another address has none.
        const kept = blockedOf(job) orelse return c.fail("the counts cannot be read", .{});
        const other = blockedOf(.{ 10, 211, 0, 3 }) orelse return c.fail("the counts cannot be read", .{});
        out.print(arena, "{s} before net={d} host={d} other={d}\n", .{
            round[0], @min(kept.net, 1), @min(kept.host, 1), other.net + other.host,
        }) catch return;
        const got = std.process.run(arena, io, .{ .argv = &.{ "sh", "-c", probe, "sh", suffix, dir, round[0] } }) catch |e| {
            c.fail("the probe: {s}", .{@errorName(e)});
            return;
        };
        out.appendSlice(arena, got.stdout) catch return;
    }
    forgetBlocked(job);
    const after = blockedOf(job) orelse return c.fail("the counts cannot be read", .{});
    out.print(arena, "forgotten net={d} host={d}\n", .{ after.net, after.host }) catch return;
    c.out_len = @min(out.items.len, c.out.len);
    @memcpy(c.out[0..c.out_len], out.items[0..c.out_len]);
}

test "native nft: a job reaches the internet but not the host's LAN, unless the operator allows it" {
    if (linux.geteuid() != 0) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);
    const suffix = try std.fmt.allocPrint(arena, "{d}", .{linux.getpid()});
    const required = blk: {
        var env = try std.testing.environ.createMap(arena);
        break :blk std.mem.eql(u8, env.get("ZIG_RUNNER_REQUIRE_NATIVE") orelse "", "1");
    };
    var c: Lan = .{};
    const t = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, lanBlocked, .{ &c, suffix, dir });
    t.join();
    // The LAN's server is stopped (deleting a namespace does not end its processes), and the
    // namespaces go.
    const clean = try std.fmt.allocPrint(
        arena,
        "for n in j lan; do for p in $(ip netns pids zrt-$n-{s} 2>/dev/null); do kill $p; done; ip netns del zrt-$n-{s} 2>/dev/null; done; true",
        .{ suffix, suffix },
    );
    _ = std.process.run(arena, std.testing.io, .{ .argv = &.{ "sh", "-c", clean } }) catch {};
    if (c.skip) |why| {
        if (required) {
            std.debug.print("native nft: cannot run ({s}), and ZIG_RUNNER_REQUIRE_NATIVE=1\n", .{why});
            return error.TestUnexpectedResult;
        }
        return error.SkipZigTest;
    }
    if (c.failed) {
        std.debug.print("native nft: {s}\n", .{c.why[0..c.why_len]});
        return error.TestUnexpectedResult;
    }
    const out = c.out[0..c.out_len];
    errdefer std.debug.print("native nft: {s}\n", .{out});
    // The control: the public address answers, so the job's way out works.
    try std.testing.expect(std.mem.indexOf(u8, out, "blocked public answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "blocked router none") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "allowed public answer") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "allowed router answer") != null);
    // What was dropped is counted under the job's address, over the rules being made again.
    try std.testing.expect(std.mem.indexOf(u8, out, "blocked before net=0 host=0 other=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "blocked host none") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "allowed before net=1 host=1 other=0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "forgotten net=0 host=0") != null);
}
