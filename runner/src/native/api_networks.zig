//! `docker network` and a container's networks through the job's Docker API (`docker_api.zig`;
//! docs/decisions/0041-one-network-per-job.md): what `docker compose` makes one of per project.
//!
//! A job has one network, its own, and every container is in it. So a network here is a record: a
//! name, an ID and labels, which containers join and leave, and the aliases each joined with. What
//! it does for a container is names (`container_names.zig`). What it does not do is keep containers
//! apart, and an option that asks for that (`--internal`, a subnet, another driver) is refused by
//! name, never taken and not carried out.
//!
//! The records are the containers' table's, under its lock (`docker_containers.Table`): which
//! containers are in a network, and whether it may go, is theirs to say.

const std = @import("std");
const Allocator = std.mem.Allocator;
const docker_containers = @import("docker_containers.zig");
const container_names = @import("container_names.zig");

const Label = docker_containers.Label;
const Refusal = docker_containers.Refusal;
const eql = docker_containers.eql;
const isZero = docker_containers.isZero;
const stringOf = docker_containers.stringOf;
const clean = docker_containers.clean;

/// The most networks a job makes at once.
pub const max_networks = 64;
/// The most networks a container is in, and aliases it has in one.
const max_joined = 32;
const max_aliases = 64;
/// A create's, a connect's or a disconnect's body.
pub const max_body = 64 << 10;

/// What inspect says a network is.
pub const what_it_is = "a name on the job's one network: its containers reach every container and step of the job";
pub const what_label = "zig-runner";

pub const Network = struct {
    arena: std.heap.ArenaAllocator,
    id: [64]u8,
    name: []const u8,
    labels: []const Label,
    attachable: bool,
    created_ms: i64,
};

/// The network Docker has without one made: here too, the job's own by its name.
pub const default_name = "bridge";

pub const Set = struct {
    list: std.ArrayList(*Network) = .empty,
    /// `bridge`'s ID, and when the job's API started.
    default_id: [64]u8,
    default_created_ms: i64 = 0,

    pub fn deinit(s: *Set, gpa: Allocator) void {
        for (s.list.items) |n| free(gpa, n);
        s.list.deinit(gpa);
    }

    fn free(gpa: Allocator, n: *Network) void {
        n.arena.deinit();
        gpa.destroy(n);
    }

    /// The network `name` is, as Docker looks one up: by ID, by name, or by the start of one ID.
    pub fn find(s: *const Set, name: []const u8) ?Ref {
        if (name.len == 0) return null;
        if (eql(name, default_name) or eql(name, "default") or eql(name, &s.default_id)) return s.default();
        for (s.list.items) |n| if (eql(&n.id, name)) return refOf(n);
        for (s.list.items) |n| if (eql(n.name, name)) return refOf(n);
        var found: ?Ref = if (std.mem.startsWith(u8, &s.default_id, name)) s.default() else null;
        for (s.list.items) |n| if (std.mem.startsWith(u8, &n.id, name)) {
            if (found != null) return null;
            found = refOf(n);
        };
        return found;
    }

    pub fn default(s: *const Set) Ref {
        return .{ .id = s.default_id, .name = default_name, .made = null };
    }

    pub fn add(s: *Set, gpa: Allocator, id: [64]u8, req: Create, now_ms: i64) !void {
        if (eql(req.name, default_name)) return error.NameInUse;
        for (s.list.items) |n| if (eql(n.name, req.name)) return error.NameInUse;
        if (s.list.items.len >= max_networks) return error.Full;
        const n = try gpa.create(Network);
        errdefer gpa.destroy(n);
        n.* = .{ .arena = .init(gpa), .id = id, .name = "", .labels = &.{}, .attachable = req.attachable, .created_ms = now_ms };
        errdefer n.arena.deinit();
        const a = n.arena.allocator();
        n.name = try a.dupe(u8, req.name);
        n.labels = try docker_containers.copyLabels(a, req.labels);
        try s.list.append(gpa, n);
    }

    pub fn remove(s: *Set, gpa: Allocator, id: [64]u8) void {
        for (s.list.items, 0..) |n, i| if (eql(&n.id, &id)) {
            _ = s.list.orderedRemove(i);
            return free(gpa, n);
        };
    }
};

/// A network found (`Set.find`): `made` is null for the default one.
pub const Ref = struct { id: [64]u8, name: []const u8, made: ?*const Network };

fn refOf(n: *const Network) Ref {
    return .{ .id = n.id, .name = n.name, .made = n };
}

/// A network a container asks to be in: by name or ID, and what else it is called there.
pub const Join = struct {
    network: []const u8,
    aliases: []const []const u8 = &.{},
};

/// `POST /networks/create`'s body, checked.
pub const Create = struct {
    name: []const u8,
    labels: []const Label = &.{},
    attachable: bool = false,
};

pub fn Parsed(comptime T: type) type {
    return union(enum) { ok: T, refused: Refusal };
}

fn refuse(comptime T: type, status: u16, message: []const u8) Parsed(T) {
    return .{ .refused = .{ .status = status, .message = message } };
}

fn notYet(comptime T: type, a: Allocator, comptime fmt: []const u8, args: anytype) !Parsed(T) {
    return refuse(T, 501, try std.fmt.allocPrint(a, "not supported by zig-runner yet: " ++ fmt, args));
}

/// Each option carried out or refused by name, as a container's are (`docker_containers.parseCreate`).
pub fn parseCreate(a: Allocator, body: []const u8) !Parsed(Create) {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
        return refuse(Create, 400, "the network's config is not JSON");
    if (root != .object) return refuse(Create, 400, "the network's config is not a JSON object");
    var req: Create = .{ .name = "" };
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const v = kv.value_ptr.*;
        if (eql(key, "Name")) {
            req.name = stringOf(v) orelse return refuse(Create, 400, "the network's Name is not a string");
        } else if (eql(key, "Labels")) {
            req.labels = (try docker_containers.labelsOf(a, v)) orelse
                return refuse(Create, 400, "the network's Labels are not an object of strings");
        } else if (eql(key, "Driver")) {
            const d = stringOf(v) orelse return refuse(Create, 400, "the network's Driver is not a string");
            if (d.len > 0 and !eql(d, "bridge") and !eql(d, "default")) return notYet(Create, a, "the network driver {s} " ++
                "(docker network create -d); a network is a name on the job's one network", .{try clean(a, d)});
        } else if (eql(key, "Scope")) {
            const scope = stringOf(v) orelse "?";
            if (scope.len > 0 and !eql(scope, "local")) return notYet(Create, a, "the network scope {s}", .{try clean(a, scope)});
        } else if (eql(key, "Internal")) {
            if (!isZero(v)) return notYet(Create, a, "an internal network (docker network create --internal): " ++
                "a container has the job's network, and what it reaches", .{});
        } else if (eql(key, "Attachable")) {
            // Swarm's; a bridge network is one any container may join, as here.
            req.attachable = v == .bool and v.bool;
        } else if (eql(key, "CheckDuplicate")) {
            // Older clients'; a name is always one network's, as in Docker since 25.
        } else if (eql(key, "EnableIPv4")) {
            if (v == .bool and !v.bool) return notYet(Create, a, "a network without IPv4", .{});
        } else if (eql(key, "IPAM")) {
            if (v == .null) continue;
            if (v != .object) return refuse(Create, 400, "the network's IPAM is not an object");
            var opts = v.object.iterator();
            while (opts.next()) |o| {
                if (eql(o.key_ptr.*, "Driver") and eql(stringOf(o.value_ptr.*) orelse "?", "default")) continue;
                if (!isZero(o.value_ptr.*)) return notYet(Create, a, "a network's own addresses (IPAM {s}; docker " ++
                    "network create --subnet and the like): a container has the job's address", .{try clean(a, o.key_ptr.*)});
            }
        } else if (eql(key, "Options")) {
            if (v == .null) continue;
            if (v != .object) return refuse(Create, 400, "the network's Options are not an object");
            var opts = v.object.iterator();
            while (opts.next()) |o| return notYet(Create, a, "the network option {s} (docker network create -o)", .{try clean(a, o.key_ptr.*)});
        } else if (!isZero(v)) {
            return notYet(Create, a, "the network's {s}", .{try clean(a, key)});
        }
    }
    if (!docker_containers.validName(req.name) or req.name[0] == '/')
        return refuse(Create, 400, try std.fmt.allocPrint(a, "invalid network name \"{s}\": only [a-zA-Z0-9][a-zA-Z0-9_.-] are " ++
            "allowed, two characters at least", .{try clean(a, req.name)}));
    if (eql(req.name, "host") or eql(req.name, "none") or eql(req.name, "default"))
        return refuse(Create, 403, try std.fmt.allocPrint(a, "operation is not permitted on predefined {s} network", .{req.name}));
    return .{ .ok = req };
}

/// One endpoint of a container's `EndpointsConfig`, or a connect's `EndpointConfig`: its aliases.
/// `network` is its key, for the message.
fn parseEndpoint(a: Allocator, network: []const u8, v: std.json.Value) !Parsed([]const []const u8) {
    const T = []const []const u8;
    if (v == .null) return .{ .ok = &.{} };
    if (v != .object) return refuse(T, 400, "a network's endpoint is not an object");
    var aliases: []const []const u8 = &.{};
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (eql(key, "Aliases")) {
            aliases = (try docker_containers.strslice(a, kv.value_ptr.*)) orelse
                return refuse(T, 400, "a network's Aliases are not a list of strings");
            if (aliases.len > max_aliases) return refuse(T, 400, std.fmt.comptimePrint("more than {d} aliases on one network", .{max_aliases}));
            for (aliases) |alias| if (!container_names.valid(alias))
                return refuse(T, 400, try std.fmt.allocPrint(a, "invalid network alias \"{s}\": only [a-zA-Z0-9_.-] are allowed", .{try clean(a, alias)}));
        } else if (eql(key, "NetworkID") or eql(key, "EndpointID") or eql(key, "DNSNames")) {
            // The daemon's own to say; a client sends back what an inspect gave it.
        } else if (!isZero(kv.value_ptr.*)) {
            return notYet(T, a, "{s} on the network {s}: a container has the job's address, and is found by its " ++
                "name and aliases", .{ try clean(a, key), try clean(a, network) });
        }
    }
    return .{ .ok = aliases };
}

/// A container's networks, from its `NetworkMode` (checked: "" for the default) and its
/// `EndpointsConfig`.
pub fn parseJoins(a: Allocator, mode: []const u8, endpoints: std.json.Value) !Parsed([]const Join) {
    const T = []const Join;
    const first = if (mode.len == 0 or eql(mode, "default")) default_name else mode;
    var out: std.ArrayList(Join) = .empty;
    try out.append(a, .{ .network = first });
    if (endpoints == .null) return .{ .ok = out.items };
    if (endpoints != .object) return refuse(T, 400, "the container's EndpointsConfig is not an object");
    var it = endpoints.object.iterator();
    while (it.next()) |kv| {
        const name = if (eql(kv.key_ptr.*, "default")) default_name else kv.key_ptr.*;
        const aliases = switch (try parseEndpoint(a, name, kv.value_ptr.*)) {
            .ok => |list| list,
            .refused => |r| return .{ .refused = r },
        };
        if (eql(name, default_name) and aliases.len > 0) return refuse(T, 400, alias_on_default);
        if (eql(name, first)) {
            out.items[0].aliases = aliases;
            continue;
        }
        if (out.items.len >= max_joined) return refuse(T, 400, std.fmt.comptimePrint("a container in more than {d} networks", .{max_joined}));
        try out.append(a, .{ .network = name, .aliases = aliases });
    }
    return .{ .ok = out.items };
}

/// Docker's own words.
pub const alias_on_default = "invalid endpoint settings: network-scoped aliases are only supported for user-defined networks";

/// `POST /networks/{id}/connect` and `/disconnect`: the container, and a connect's aliases.
pub const Change = struct { container: []const u8, aliases: []const []const u8 = &.{} };

pub fn parseChange(a: Allocator, network: []const u8, body: []const u8) !Parsed(Change) {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch
        return refuse(Change, 400, "the request is not JSON");
    if (root != .object) return refuse(Change, 400, "the request is not a JSON object");
    var out: Change = .{ .container = "" };
    var it = root.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (eql(key, "Container")) {
            out.container = stringOf(kv.value_ptr.*) orelse return refuse(Change, 400, "the Container is not a string");
        } else if (eql(key, "EndpointConfig")) {
            out.aliases = switch (try parseEndpoint(a, network, kv.value_ptr.*)) {
                .ok => |list| list,
                .refused => |r| return .{ .refused = r },
            };
        } else if (eql(key, "Force")) {
            // Of a disconnect whose container is gone or stuck: neither is one here.
        } else if (!isZero(kv.value_ptr.*)) {
            return notYet(Change, a, "the option {s}", .{try clean(a, key)});
        }
    }
    if (out.container.len == 0) return refuse(Change, 400, "the request names no Container");
    return .{ .ok = out };
}

// --- tests ---

const testing = std.testing;

/// What Compose 5.8.1 sends for `networks: {back: {}}`, and docker CLI 29.1 for `docker network
/// create zrnet`, recorded against Docker.
const compose_create =
    \\{"Name":"app_back","Driver":"","Scope":"","IPAM":null,"Internal":false,"Attachable":false,"Ingress":false,"ConfigOnly":false,"ConfigFrom":null,"Options":null,"Labels":{"com.docker.compose.network":"back","com.docker.compose.project":"app"}}
;
const cli_create =
    \\{"Name":"zrnet","Driver":"bridge","Scope":"","IPAM":{"Driver":"default","Options":{},"Config":[]},"Internal":false,"Attachable":false,"Ingress":false,"ConfigOnly":false,"ConfigFrom":null,"Options":{},"Labels":{}}
;

test "a network as Compose and the docker CLI make one is taken; what would keep containers apart is refused by name" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = (try parseCreate(a, compose_create)).ok;
    try testing.expectEqualStrings("app_back", c.name);
    try testing.expectEqual(@as(usize, 2), c.labels.len);
    try testing.expectEqualStrings("zrnet", (try parseCreate(a, cli_create)).ok.name);
    const Case = struct { body: []const u8, status: u16, says: []const u8 };
    for ([_]Case{
        .{ .body = "{\"Name\":\"n1\",\"Internal\":true}", .status = 501, .says = "--internal" },
        .{ .body = "{\"Name\":\"n1\",\"Driver\":\"macvlan\"}", .status = 501, .says = "driver macvlan" },
        .{ .body = "{\"Name\":\"n1\",\"IPAM\":{\"Driver\":\"default\",\"Config\":[{\"Subnet\":\"10.9.0.0/16\"}]}}", .status = 501, .says = "IPAM Config" },
        .{ .body = "{\"Name\":\"n1\",\"EnableIPv6\":true}", .status = 501, .says = "EnableIPv6" },
        .{ .body = "{\"Name\":\"n1\",\"Options\":{\"com.docker.network.bridge.name\":\"br9\"}}", .status = 501, .says = "com.docker.network.bridge.name" },
        .{ .body = "{\"Name\":\"n1\",\"Ingress\":true}", .status = 501, .says = "Ingress" },
        .{ .body = "{\"Name\":\"\"}", .status = 400, .says = "invalid network name" },
        .{ .body = "{\"Name\":\"a b\"}", .status = 400, .says = "invalid network name" },
        .{ .body = "{\"Name\":\"host\"}", .status = 403, .says = "predefined host network" },
        .{ .body = "[]", .status = 400, .says = "not a JSON object" },
        .{ .body = "{", .status = 400, .says = "not JSON" },
    }) |case| {
        const r = (try parseCreate(a, case.body)).refused;
        errdefer std.debug.print("ERROR for {s}: {d} {s}\n", .{ case.body, r.status, r.message });
        try testing.expectEqual(case.status, r.status);
        try testing.expect(std.mem.indexOf(u8, r.message, case.says) != null);
    }
}

test "a container's networks: its mode's first, each with its aliases; an address of its own, or an alias on the default one, refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fn = struct {
        fn joins(al: Allocator, mode: []const u8, text: []const u8) !Parsed([]const Join) {
            return parseJoins(al, mode, try std.json.parseFromSliceLeaky(std.json.Value, al, text, .{}));
        }
    };
    // Compose's, with every other field at its zero.
    const one = (try Fn.joins(a, "app_back", "{\"app_back\":{\"IPAMConfig\":{},\"Links\":null,\"Aliases\":[\"app-db-1\",\"db\"],\"DriverOpts\":null,\"GwPriority\":0,\"NetworkID\":\"\",\"IPPrefixLen\":0,\"DNSNames\":null}}")).ok;
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "app-db-1", "db" }), one[0].aliases);
    const two = (try Fn.joins(a, "front", "{\"back\":{\"Aliases\":[\"api\"]},\"front\":{}}")).ok;
    try testing.expectEqual(@as(usize, 2), two.len);
    try testing.expectEqualStrings("front", two[0].network);
    try testing.expectEqualStrings("back", two[1].network);
    // `docker run` with no network, and one whose client names the default.
    try testing.expectEqualStrings("bridge", (try Fn.joins(a, "", "null")).ok[0].network);
    try testing.expectEqual(@as(usize, 1), (try Fn.joins(a, "default", "{\"default\":{\"Aliases\":null}}")).ok.len);
    const Case = struct { text: []const u8, status: u16, says: []const u8 };
    for ([_]Case{
        .{ .text = "{\"n1\":{\"IPAMConfig\":{\"IPv4Address\":\"10.9.0.2\"}}}", .status = 501, .says = "IPAMConfig on the network n1" },
        .{ .text = "{\"n1\":{\"Links\":[\"db:pg\"]}}", .status = 501, .says = "Links" },
        .{ .text = "{\"n1\":{\"MacAddress\":\"02:00:00:00:00:01\"}}", .status = 501, .says = "MacAddress" },
        .{ .text = "{\"n1\":{\"Aliases\":[\"x\\n1.2.3.4 github.com\"]}}", .status = 400, .says = "invalid network alias" },
        .{ .text = "{\"default\":{\"Aliases\":[\"x\"]}}", .status = 400, .says = "user-defined networks" },
        .{ .text = "[]", .status = 400, .says = "not an object" },
    }) |case| {
        const r = (try Fn.joins(a, "", case.text)).refused;
        errdefer std.debug.print("ERROR for {s}: {d} {s}\n", .{ case.text, r.status, r.message });
        try testing.expectEqual(case.status, r.status);
        try testing.expect(std.mem.indexOf(u8, r.message, case.says) != null);
    }
}
