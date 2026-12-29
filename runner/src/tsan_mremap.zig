//! `mremap` for ThreadSanitizer builds, and only for them: an interceptor TSan's runtime lacks.
//!
//! Zig's page allocator grows a large allocation with `mremap`, which may move it. TSan intercepts
//! `mmap` and `munmap`, forgetting what it knew of the range, but not `mremap`: a buffer moved to
//! where something else was is checked against accesses to what was there before. The usual one is a
//! finished thread's stack. `std.Io.Threaded` detaches its workers, so nothing TSan sees orders a
//! worker's last writes before the buffer's; and as the thread ends, TSan clears its record of the
//! stack in whole pages only, which leaves the page the outermost frames share with the thread's
//! TLS. The kernel does order the two (it gave the range out again), so the race reported is not one
//! (JobLog's test against an upload test's worker, in the Database tests, 2026-12-27).
//!
//! Here the new range is mapped first with the `mmap` TSan sees, which counts as a write of all of it
//! by this thread, and the pages are then moved onto it. Accesses after the move are checked as any
//! others, so a real race on the grown buffer is still reported.
//!
//! `.github/scripts/test/tsan-mremap-check.sh` checks all of this, and fails once a program without this
//! file is no longer reported: Zig's TSan then intercepts `mremap` (or its page allocator's stopped
//! mattering), and this file, its import in `main.zig` and the check can go.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

comptime {
    if (builtin.sanitize_thread and builtin.os.tag == .linux) @export(&mremap, .{ .name = "mremap" });
}

/// libc's `mremap`. Its last argument is variadic there, passed as any other on x86_64 and arm64,
/// and read only when `FIXED` says it is given.
fn mremap(old: [*]u8, old_len: usize, new_len: usize, flags: linux.MREMAP, fixed: ?[*]align(std.heap.page_size_min) u8) callconv(.c) *anyopaque {
    // In place, or shrunk: it stays where it is, a range TSan knows nothing else of.
    if (!flags.MAYMOVE or (!flags.FIXED and !flags.DONTUNMAP and new_len <= old_len)) {
        const rc = linux.mremap(old, old_len, new_len, flags, fixed);
        return if (failed(rc)) std.c.MAP_FAILED else old;
    }
    // It leaves `errno` as `mmap` set it.
    const to = std.posix.mmap(if (flags.FIXED) fixed else null, new_len, .{}, .{
        .TYPE = .PRIVATE,
        .ANONYMOUS = true,
        .FIXED = flags.FIXED,
    }, -1, 0) catch return std.c.MAP_FAILED;
    var onto = flags;
    onto.FIXED = true;
    if (failed(linux.mremap(old, old_len, new_len, onto, to.ptr))) {
        const e = std.c._errno().*;
        std.posix.munmap(to);
        std.c._errno().* = e;
        return std.c.MAP_FAILED;
    }
    return to.ptr;
}

/// Whether the system call failed, its error then in `errno`, as libc leaves it.
fn failed(rc: usize) bool {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return false;
    std.c._errno().* = @backingInt(e);
    return true;
}
