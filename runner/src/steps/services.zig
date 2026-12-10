//! Services and the job container: "Initialize containers" pulls the job's container and starts
//! each of the job's `services:`, bound to the job under their names with their ports forwarded
//! to localhost, and "Stop containers" prints their logs and stops them.

const std = @import("std");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const Exec = @import("Exec.zig");
const shellQuote = @import("../steps.zig").shellQuote;
const busybox_path = @import("../steps.zig").busybox_path;
const native_services = @import("../native/services.zig");

const Allocator = std.mem.Allocator;

/// A published service port: steps reach `localhost:<host>`, forwarded to the service's
/// `container`.
pub const Port = struct { host: u16, container: u16 };

/// `5432`, `5432:5432`, `127.0.0.1:15432:5432`, `5432/tcp`. On GitHub a bare container port is
/// published on a random host port (read back as `job.services.<name>.ports[...]`); here it keeps
/// its own number. Null for UDP and what is not a port.
fn parsePort(text: []const u8) ?Port {
    var t = std.mem.trim(u8, text, " ");
    if (std.mem.indexOfScalar(u8, t, '/')) |slash| {
        if (!std.ascii.eqlIgnoreCase(t[slash + 1 ..], "tcp")) return null;
        t = t[0..slash];
    }
    var parts: [3][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, t, ':');
    while (it.next()) |p| {
        if (n == 3) return null;
        parts[n] = p;
        n += 1;
    }
    const container = std.fmt.parseInt(u16, parts[n - 1], 10) catch return null;
    const host = if (n >= 2 and parts[n - 2].len > 0) std.fmt.parseInt(u16, parts[n - 2], 10) catch
        return null else container;
    if (container == 0 or host == 0) return null;
    return .{ .host = host, .container = container };
}

/// Shell lines that forward each published port from localhost (IPv4 and IPv6) to its service, with
/// busybox's `tcpsvd` and `nc`, in the background for the step's duration.
fn forwardPrelude(arena: Allocator, services: []const Exec.RunningService) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    for (services) |r| for (r.ports) |p| {
        for ([_][]const u8{ "127.0.0.1", "::1" }) |addr| {
            try w.print(
                "\"" ++ busybox_path ++ "\" tcpsvd {s} {d} \"" ++ busybox_path ++ "\" nc ",
                .{ addr, p.host },
            );
            try shellQuote(w, r.name);
            try w.print(" {d} >/dev/null 2>&1 &\n", .{p.container});
        }
    };
    return aw.written();
}

/// The `options:` of a service that are not carried out, as written. Health checks are: the service
/// is ready when its ports accept connections (`--health-*` is accepted and not run).
fn ignoredOptions(arena: Allocator, options: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeAny(u8, options, " \t\n");
    var skip_value = false;
    var in_quote: ?u8 = null;
    while (it.next()) |tok| {
        if (in_quote) |q| {
            if (tok[tok.len - 1] == q) in_quote = null;
            continue;
        }
        if (skip_value) {
            skip_value = false;
            if (tok[0] == '"' or tok[0] == '\'') {
                if (tok.len == 1 or tok[tok.len - 1] != tok[0]) in_quote = tok[0];
            }
            continue;
        }
        if (std.mem.startsWith(u8, tok, "--health-")) {
            skip_value = std.mem.indexOfScalar(u8, tok, '=') == null;
            continue;
        }
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, tok);
    }
    return out.items;
}

/// "Initialize containers": starts each of the job's `services:` and keeps it running for the
/// whole job (an explicitly started service lives until the session ends, so its data carries
/// from step to step), then binds them to the job's container under their names and forwards
/// their published ports to localhost in every step. False when one could not start: the job
/// then fails without running its steps, as on GitHub.
pub fn startServices(x: *Exec) !bool {
    return native_services.start(x.native, x);
}

/// The job's own container (built with the job, see `runSteps`): what it was pulled as, and
/// whether it is musl-based, for JavaScript actions' runtime. False when the pull failed.
pub fn pullJobContainer(x: *Exec, ls: u32) !void {
    const arena = x.arena;
    x.sh.append(ls, "##[group]Starting job container");
    x.sh.append(ls, try std.fmt.allocPrint(arena, "Pulling {s}", .{x.job_image}));
    // On the native backend the image was pulled for the job's base (`Backend.prepareRootfs`).
    const b = x.native;
    if (b.image) |img| x.sh.append(ls, try std.fmt.allocPrint(arena, "Digest: {s}", .{img.digest}));
    // Whether its JavaScript actions need the musl runtime.
    x.musl = b.isMusl();
    x.sh.append(ls, "##[endgroup]");
}

/// A service's `image`, `env` and `ports` as written, evaluated; its unsupported options noted.
const Spec = struct {
    image: []const u8,
    env: []const job_mod.EnvVar,
    ports: []const Port,
    /// Gitea's `cmd:`, evaluated; empty when the service has none.
    cmd: []const []const u8 = &.{},
};

/// What a service container needs to start (its image, env and ports) with expressions evaluated,
/// or null with the failure logged.
pub fn serviceSpec(x: *Exec, ls: u32, sc: expr.Scope, svc: job_mod.Service) !?Spec {
    const arena = x.arena;
    const ev = x.ev;
    const image = ev.render(svc.image, sc) catch "";
    if (image.len == 0) {
        x.sh.errorLine(
            ls,
            try std.fmt.allocPrint(arena, "The service '{s}' has no image: {s}", .{
                svc.name,
                ev.diag,
            }),
        );
        return null;
    }
    const env = ev.renderEnv(svc.env, sc) catch {
        x.sh.errorLine(
            ls,
            try std.fmt.allocPrint(arena, "Could not evaluate the env of service '{s}': " ++
                "{s}", .{ svc.name, ev.diag }),
        );
        return null;
    };
    var ports: std.ArrayList(Port) = .empty;
    for (svc.ports) |t| {
        const text = ev.render(t, sc) catch "";
        const port = parsePort(text) orelse {
            x.sh.errorLine(
                ls,
                try std.fmt.allocPrint(arena, "Unsupported port '{s}' for service '{s}' " ++
                    "(TCP ports only: 'container', 'host:container' or " ++
                    "'ip:host:container')", .{ text, svc.name }),
            );
            return null;
        };
        try ports.append(arena, port);
    }
    var cmd: std.ArrayList([]const u8) = .empty;
    for (svc.cmd) |t| {
        const arg = ev.render(t, sc) catch {
            x.sh.errorLine(
                ls,
                try std.fmt.allocPrint(arena, "Could not evaluate the cmd of service '{s}': {s}", .{ svc.name, ev.diag }),
            );
            return null;
        };
        try cmd.append(arena, arg);
    }
    x.sh.append(ls, try std.fmt.allocPrint(arena, "Image: {s}", .{image}));
    if (svc.options) |t| {
        const ignored = try ignoredOptions(arena, ev.render(t, sc) catch "");
        if (ignored.len > 0) x.sh.append(
            ls,
            try std.fmt.allocPrint(arena, "##[warning]Service options not supported and " ++
                "ignored: {s}", .{ignored}),
        );
    }
    if (svc.volumes.len > 0)
        x.sh.append(ls, "##[warning]Service volumes are not supported and were ignored.");
    return .{ .image = image, .env = env, .ports = ports.items, .cmd = cmd.items };
}

/// "Stop containers", after the post scripts, as GitHub's runner ends a job with services.
pub fn stopServices(x: *Exec) !void {
    return native_services.stop(x.native, x);
}

test "service ports: as GitHub writes them" {
    try std.testing.expectEqual(Port{ .host = 5432, .container = 5432 }, parsePort("5432:5432").?);
    try std.testing.expectEqual(Port{ .host = 6379, .container = 6379 }, parsePort("6379").?);
    try std.testing.expectEqual(Port{ .host = 15432, .container = 5432 }, parsePort("127.0.0.1:15432:5432").?);
    try std.testing.expectEqual(Port{ .host = 80, .container = 80 }, parsePort(" 80/tcp ").?);
    try std.testing.expect(parsePort("53/udp") == null);
    try std.testing.expect(parsePort("http") == null);
    try std.testing.expect(parsePort("0") == null);
}

test "service options: health checks are accepted, the rest reported" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    try std.testing.expectEqualStrings("", try ignoredOptions(ar, "--health-cmd \"pg_isready -U postgres\" --health-interval 2s --health-timeout=5s --health-retries 30"));
    try std.testing.expectEqualStrings("--shm-size 1g", try ignoredOptions(ar, "--health-cmd 'redis-cli ping' --shm-size 1g"));
}

test "each published port is forwarded from localhost to its service" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const svcs = [_]Exec.RunningService{.{ .name = "postgres", .id = "S", .ports = &.{.{ .host = 15432, .container = 5432 }} }};
    try std.testing.expectEqualStrings(
        "\"" ++ busybox_path ++ "\" tcpsvd 127.0.0.1 15432 \"" ++ busybox_path ++ "\" nc 'postgres' 5432 >/dev/null 2>&1 &\n" ++
            "\"" ++ busybox_path ++ "\" tcpsvd ::1 15432 \"" ++ busybox_path ++ "\" nc 'postgres' 5432 >/dev/null 2>&1 &\n",
        try forwardPrelude(a.allocator(), &svcs),
    );
}
