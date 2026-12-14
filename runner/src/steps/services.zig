//! Services and the job container: "Initialize containers" pulls the job's container and starts
//! each of the job's `services:`, bound to the job under their names with their ports forwarded
//! to localhost, and "Stop containers" prints their logs and stops them.

const std = @import("std");
const job_mod = @import("../job.zig");
const expr = @import("../expr.zig");
const Exec = @import("Exec.zig");
const native_services = @import("../native/services.zig");
const container_options = @import("../native/container_options.zig");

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

/// A service's `image`, `env`, `ports` and `options:` as written, evaluated.
const Spec = struct {
    image: []const u8,
    env: []const job_mod.EnvVar,
    ports: []const Port,
    /// Gitea's `cmd:`, evaluated; empty when the service has none.
    cmd: []const []const u8 = &.{},
    /// Its `options:` as written, evaluated: the health checks' (`health.healthFor`) ...
    options_text: []const u8 = "",
    /// ... and what the rest ask for, every one carried out (`container_options.parseFor`).
    options: container_options.Options = .{},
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
    // Carried out or refused by name, never ignored, as a job container's are: the literal ones
    // were checked before the job ran (`container_options.serviceUnsupported`), these with what
    // their expressions gave.
    var why: []const u8 = "";
    var options_text: []const u8 = "";
    var options: container_options.Options = .{};
    if (svc.options) |t| {
        options_text = ev.render(t, sc) catch {
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Could not evaluate the options of " ++
                "service '{s}': {s}", .{ svc.name, ev.diag }));
            return null;
        };
        options = container_options.parseFor(arena, options_text, &why, .{ .service = svc.name }) catch |e| {
            if (e == error.OutOfMemory) return e;
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Unsupported options for service " ++
                "'{s}': {s}", .{ svc.name, why }));
            return null;
        };
    }
    for (svc.volumes) |t| {
        const raw = ev.render(t, sc) catch {
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Could not evaluate the volumes of " ++
                "service '{s}': {s}", .{ svc.name, ev.diag }));
            return null;
        };
        // An anonymous volume is the service's own directory, gone with the job as the service is.
        container_options.serviceVolume(arena, svc.name, raw, &why) catch |e| {
            if (e == error.OutOfMemory) return e;
            x.sh.errorLine(ls, try std.fmt.allocPrint(arena, "Unsupported volume for service " ++
                "'{s}': {s}", .{ svc.name, why }));
            return null;
        };
    }
    return .{
        .image = image,
        .env = env,
        .ports = ports.items,
        .cmd = cmd.items,
        .options_text = options_text,
        .options = options,
    };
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
