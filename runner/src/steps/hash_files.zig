//! `hashFiles()` in a job: glob.zig's search over the job's container through Dagger's API
//! (`Fs`), and the found files hashed by `sha256sum` there.

const std = @import("std");
const expr = @import("../expr.zig");
const Exec = @import("Exec.zig");

const Allocator = std.mem.Allocator;

/// `hashFiles(patterns)`, as GitHub computes it: the SHA-256 of the SHA-256 digests of the
/// files its patterns find under the workspace, "" when none. The search is glob.zig
/// (@actions/glob, as GitHub's runner uses it), asking Dagger what is in the job's container
/// (`Fs`); the files are hashed by `sha256sum` there, in the order the search found them,
/// which is GitHub's, so the result is the hash GitHub computes for the same files.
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
