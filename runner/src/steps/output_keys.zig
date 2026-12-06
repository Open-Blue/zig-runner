//! Output keys: the container a step after an always-run step starts from, keyed on what the
//! step produced (stored by digest in a cache volume) rather than on the step itself.

const std = @import("std");
const job_mod = @import("../job.zig");
const Evaluator = @import("Evaluator.zig");
const Options = @import("../steps.zig").Options;
const packageCacheScope = @import("set_up.zig").packageCacheScope;

const Allocator = std.mem.Allocator;

/// The key of the output-key store (see `Exec.output_keys`); null when output keys are off.
pub fn outputKeysKey(
    arena: Allocator,
    ev: *Evaluator,
    job: job_mod.Job,
    opts: Options,
    step_cache: bool,
) !?[]const u8 {
    if (!(step_cache and opts.output_keys and job.github.repository.len > 0)) return null;
    const scope = try packageCacheScope(arena, ev, job.github.repository, opts.trusted);
    return try std.fmt.allocPrint(arena, "zig-runner/{s}/{s}/step-outputs", .{
        job.github.repository,
        scope,
    });
}
