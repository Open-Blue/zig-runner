//! What `tsan-mremap-check.sh` runs under ThreadSanitizer, with src/tsan_mremap.zig as the module
//! `mremap` or an empty file in its place:
//!
//! - `stack`: a buffer grown by `mremap` onto a finished thread's stack, then written. No race, and
//!   reported as one without the module.
//! - `race`: two threads writing a buffer the page allocator grew by `mremap`, with nothing between
//!   them. A race, reported with the module and without.
const std = @import("std");
const linux = std.os.linux;

comptime {
    _ = @import("mremap");
}

extern "c" fn pthread_attr_setstack(*std.c.pthread_attr_t, *anyopaque, usize) c_int;

const stack_len = 1 << 20;
/// Relaxed, both: they tell the main thread where the worker is, not (to TSan) that it came first.
var worker_tid: std.atomic.Value(i32) = .init(0);
var wrote: std.atomic.Value(bool) = .init(false);

fn onStack(_: ?*anyopaque) callconv(.c) ?*anyopaque {
    // The outermost frame, as a pool worker's last writes are (`std.Thread`'s `entryFn`).
    var local: [64]u8 = undefined;
    @memset(&local, 1);
    std.mem.doNotOptimizeAway(&local);
    worker_tid.store(linux.gettid(), .monotonic);
    return null;
}

fn stack() !void {
    const pa = std.heap.page_allocator;
    // The stack is given, not glibc's, which would keep it for another thread.
    const its = try pa.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_max), stack_len);
    var attr: std.c.pthread_attr_t = undefined;
    if (std.c.pthread_attr_init(&attr) != .SUCCESS) return error.Attr;
    if (pthread_attr_setstack(&attr, its.ptr, its.len) != 0) return error.Attr;
    var t: std.c.pthread_t = undefined;
    if (std.c.pthread_create(&t, &attr, onStack, null) != .SUCCESS) return error.Spawn;
    if (std.c.pthread_detach(t) != .SUCCESS) return error.Detach;
    // Until the kernel has no such thread: from there on, nothing else uses the stack.
    while (worker_tid.load(.monotonic) == 0) try std.Thread.yield();
    while (linux.errno(linux.tgkill(linux.getpid(), worker_tid.load(.monotonic), @fromBackingInt(0))) != .SRCH)
        try std.Thread.yield();

    const small = try pa.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), stack_len / 2);
    // `FIXED`: where the kernel's own choice lands only sometimes.
    const p = std.c.mremap(small.ptr, small.len, stack_len, .{ .MAYMOVE = true, .FIXED = true }, @as(*anyopaque, its.ptr));
    if (p != @as(*anyopaque, its.ptr)) return error.NotMoved;
    @memset(its, 2);
}

fn scribble(b: []u8) void {
    @memset(b, 3);
    wrote.store(true, .monotonic);
}

fn race() !void {
    const pa = std.heap.page_allocator;
    const small = try pa.alloc(u8, 64 * 1024);
    const p = pa.rawRemap(small, .@"1", 1 << 20, @returnAddress()) orelse return error.NotGrown;
    const b = p[0 .. 1 << 20];
    const t = try std.Thread.spawn(.{}, scribble, .{b});
    while (!wrote.load(.monotonic)) try std.Thread.yield();
    @memset(b, 4);
    t.join();
}

pub fn main(init: std.process.Init.Minimal) !void {
    var args = init.args.iterate();
    _ = args.next();
    const what = args.next() orelse return error.Usage;
    if (std.mem.eql(u8, what, "stack")) try stack() else if (std.mem.eql(u8, what, "race")) try race() else return error.Usage;
    std.debug.print("{s}: done\n", .{what});
}
