//! The runner's network stack behind a C ABI (docs/rust-net.md). Zig sees plain integers, byte
//! pointers and opaque handles; no Rust type crosses.
//!
//! R1: the library's version and the lifetime of the tokio runtime. R2: the count of what Rust
//! allocates. R3 to R5: the HTTP client. R6: the WebSocket (`ws`). And
//! RS256 signing for the runner's JWTs (`rsa`), with the ring that rustls brings.

// The policy of docs/rust-net.md ("Risks"): a panic aborts the runner, so no `unwrap`, `expect` or
// index that can panic in the library; each exception says why it cannot. Tests may.
#![cfg_attr(not(test), deny(clippy::unwrap_used, clippy::expect_used, clippy::indexing_slicing))]

mod alloc;
mod body;
// `call` is public for the fuzz targets (fuzz/), which drive the C ABI as Zig does.
pub mod call;
mod client;
mod proxy;
mod roots;
mod rsa;
mod runtime;
/// Public for examples/netbench.rs.
pub mod tls;
pub mod ws;

#[global_allocator]
static COUNTING: alloc::Counting = alloc::Counting;

use core::ffi::c_char;

/// The crate's version, NUL-terminated, for the runner to compare with what it was built for.
#[no_mangle]
pub extern "C" fn zr_net_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr().cast()
}

/// Starts the runtime with `threads` workers (0: the default of 2). Idempotent: 0 when it runs
/// already or now, a negative errno-style code when it cannot start.
#[no_mangle]
pub extern "C" fn zr_net_runtime_start(threads: u32) -> i32 {
    runtime::start(threads)
}

/// The cores this process may use (affinity and cgroup quota), for sizing what Zig runs at once.
#[no_mangle]
pub extern "C" fn zr_net_cores() -> u32 {
    runtime::cores() as u32
}

/// Runs `n` as a task on the runtime and returns `n + 1`, proving that the worker threads and the
/// ABI work end to end. Negative when the runtime is not running.
#[no_mangle]
pub extern "C" fn zr_net_selftest(n: u32) -> i64 {
    runtime::selftest(n)
}

/// Stops the runtime and joins its threads; safe to call twice or without a start.
#[no_mangle]
pub extern "C" fn zr_net_runtime_stop() {
    runtime::stop()
}

/// Bytes Rust has allocated and not freed now.
#[no_mangle]
pub extern "C" fn zr_net_heap_bytes() -> usize {
    alloc::in_use()
}

/// The most bytes Rust ever held at once.
#[no_mangle]
pub extern "C" fn zr_net_heap_peak() -> usize {
    alloc::peak()
}

/// How many allocations Rust has made.
#[no_mangle]
pub extern "C" fn zr_net_heap_allocations() -> u64 {
    alloc::allocations()
}

/// Signs `msg` with RS256 (RSASSA-PKCS1-v1_5, SHA-256) with the RSA key `key`, into `out`: the
/// signature's length (the modulus's bytes), or a negative `rsa::Error`: -1 a key ring refuses,
/// -2 a modulus under 2048 bits, -3 `out` shorter than the modulus. Deterministic: the same key
/// and message give the same bytes. Nothing is kept between calls.
///
/// # Safety
/// `key` is valid for a read and each of its pointers for its length (or the length is 0); `msg`
/// is valid for `msg_len` bytes (or `msg_len` is 0); `out` for `out_cap`.
#[no_mangle]
pub unsafe extern "C" fn zr_net_rs256_sign(key: *const rsa::Key, msg: *const u8, msg_len: usize, out: *mut u8, out_cap: usize) -> isize {
    let msg = if msg_len == 0 || msg.is_null() { &[][..] } else { std::slice::from_raw_parts(msg, msg_len) };
    let out = if out_cap == 0 || out.is_null() { &mut [][..] } else { std::slice::from_raw_parts_mut(out, out_cap) };
    match rsa::sign(&(*key).parts(), msg, out) {
        // A signature is at most 512 bytes (ring's 4096-bit limit).
        Ok(n) => n as isize,
        Err(e) => e as isize,
    }
}
