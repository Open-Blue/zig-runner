//! The network library (`rust/zr-net`, docs/rust-net.md) behind its C ABI. R1: the version and the
//! runtime's lifetime; the HTTP, WebSocket and TLS calls arrive with R2 to R6. And RS256 signing
//! with ring (`rs256Sign`), for the runner's JWTs.
const std = @import("std");

extern fn zr_net_version() [*:0]const u8;
extern fn zr_net_runtime_start(threads: u32) i32;
extern fn zr_net_selftest(n: u32) i64;
extern fn zr_net_runtime_stop() void;
extern fn zr_net_heap_bytes() usize;
extern fn zr_net_heap_peak() usize;
extern fn zr_net_heap_allocations() u64;

/// What Rust holds of the process's memory (`proc_stats.heap` counts Zig's allocator only): bytes
/// in use now, the most there were, and the allocations made.
pub const Heap = struct { bytes: usize, peak: usize, allocations: u64 };

pub fn heap() Heap {
    return .{ .bytes = zr_net_heap_bytes(), .peak = zr_net_heap_peak(), .allocations = zr_net_heap_allocations() };
}

/// The library's version, as `Cargo.toml` names it.
pub fn version() []const u8 {
    return std.mem.span(zr_net_version());
}

pub const Error = error{ RuntimeStart, RuntimeStopped };

extern fn zr_net_cores() u32;

/// The cores the process may use (affinity and cgroup quota), as the library counts them.
pub fn cores() u32 {
    return @max(1, zr_net_cores());
}

/// Starts the runtime if it is not running (idempotent); `threads` 0 is the default.
pub fn start(threads: u32) Error!void {
    if (zr_net_runtime_start(threads) < 0) return error.RuntimeStart;
}

/// A task's round trip through the runtime's workers: `n + 1`.
pub fn selftest(n: u32) Error!i64 {
    const r = zr_net_selftest(n);
    if (r < 0) return error.RuntimeStopped;
    return r;
}

pub fn stop() void {
    zr_net_runtime_stop();
}

/// An RSA private key's parts, big-endian, leading zero bytes allowed: what a PEM's RSAPrivateKey
/// and `.credentials_rsaparams` hold.
pub const RsaKey = struct {
    n: []const u8,
    e: []const u8,
    d: []const u8,
    p: []const u8,
    q: []const u8,
    dp: []const u8,
    dq: []const u8,
    qinv: []const u8,
};

const CRsaKey = extern struct {
    n: [*]const u8,
    n_len: usize,
    e: [*]const u8,
    e_len: usize,
    d: [*]const u8,
    d_len: usize,
    p: [*]const u8,
    p_len: usize,
    q: [*]const u8,
    q_len: usize,
    dp: [*]const u8,
    dp_len: usize,
    dq: [*]const u8,
    dq_len: usize,
    qinv: [*]const u8,
    qinv_len: usize,
};

extern fn zr_net_rs256_sign(key: *const CRsaKey, msg: [*]const u8, msg_len: usize, out: [*]u8, out_cap: usize) isize;

pub const SignError = error{
    /// ring refused the key: parts that do not agree, primes not a multiple of 512 bits, a modulus
    /// over 4096 bits, a public exponent under 65537.
    InvalidKey,
    /// The modulus is under 2048 bits.
    ModulusTooSmall,
    BufferTooSmall,
};

/// The longest signature `rs256Sign` makes: ring signs with keys of 4096 bits at most.
pub const rs256_max_len = 512;

/// `msg` signed with RS256 (RSASSA-PKCS1-v1_5, SHA-256) by ring, in the front of `out`: as many
/// bytes as the modulus has. Deterministic, so the same key and message give the same bytes.
pub fn rs256Sign(out: []u8, key: RsaKey, msg: []const u8) SignError![]u8 {
    const c: CRsaKey = .{
        .n = key.n.ptr,
        .n_len = key.n.len,
        .e = key.e.ptr,
        .e_len = key.e.len,
        .d = key.d.ptr,
        .d_len = key.d.len,
        .p = key.p.ptr,
        .p_len = key.p.len,
        .q = key.q.ptr,
        .q_len = key.q.len,
        .dp = key.dp.ptr,
        .dp_len = key.dp.len,
        .dq = key.dq.ptr,
        .dq_len = key.dq.len,
        .qinv = key.qinv.ptr,
        .qinv_len = key.qinv.len,
    };
    const r = zr_net_rs256_sign(&c, msg.ptr, msg.len, out.ptr, out.len);
    return switch (r) {
        -2 => error.ModulusTooSmall,
        -3 => error.BufferTooSmall,
        else => out[0 .. std.math.cast(usize, r) orelse return error.InvalidKey],
    };
}

/// The version `Cargo.toml` names, which the archive linked in must have: a stale archive is a build
/// mistake that should stop the runner, not misbehave. Read by `main`.
pub const expected_version = "0.2.0";

test "the runtime starts, runs a task through the ABI and stops" {
    try std.testing.expectEqualStrings(expected_version, version());
    // Another test of this process may have started it (the first network call does).
    stop();
    try std.testing.expectError(error.RuntimeStopped, selftest(1));
    try start(2);
    try start(2);
    try std.testing.expectEqual(@as(i64, 42), try selftest(41));
    stop();
    stop();
    try std.testing.expectError(error.RuntimeStopped, selftest(1));
    // Again: a stopped runtime starts anew.
    try start(0);
    try std.testing.expectEqual(@as(i64, 1), try selftest(0));
    stop();
}
