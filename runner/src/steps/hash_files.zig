//! `hashFiles()` in a job: the expression evaluator's hook, which hands the search and the hashing
//! to the native backend (`native/hash_files.zig`), over the job's layers.

const std = @import("std");
const expr = @import("../expr.zig");
const Exec = @import("Exec.zig");

const Allocator = std.mem.Allocator;

/// `hashFiles(patterns)`, as GitHub computes it: the SHA-256 of the SHA-256 digests of the
/// files its patterns find under the workspace, "" when none. The search is glob.zig
/// (@actions/glob, as GitHub's runner uses it) over the job's layers, and the files are hashed in
/// the order the search found them, which is GitHub's, so the result is the hash GitHub computes
/// for the same files.
pub fn hashFiles(
    ptr: *anyopaque,
    arena: Allocator,
    args: []const []const u8,
) Allocator.Error!expr.HashFiles.Result {
    const x: *Exec = @ptrCast(@alignCast(ptr));
    const ws = x.ev.workspace;
    // Its files are in the layers (`native/hash_files.zig`).
    return x.native.hashFiles(arena, ws, args);
}
