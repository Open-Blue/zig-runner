# The network library (zr-net)

All of the runner's HTTP, the live WebSocket feed, the database's TLS and the RS256 signing of its
JWTs go through one library in Rust, `runner/rust/zr-net` (hyper, rustls with `ring`, tokio-tungstenite), behind a small C ABI.
The runner has one network and TLS stack, with exact timings and no shims around `std.Io`. Zig's
`std.http.Client` is not used in production.

This is the design as it stands. The R1-R6 series that built it, its oracle against the std client,
and its measurements are in git history (`git show 9394a58e:docs/rust-net.md`).

## Linking: musl, unwind and a second heap

Rust's standard library calls libc, and tokio is built on it, so the runner links musl and
libunwind, both Zig's bundled builds (`link_libc = true`; no system libc, no cross toolchain). The
Rust staticlib (`libzr_net.a`) is an ordinary link input. The vendored C (zstd, zlib-ng) stays
`-ffreestanding`. `build.zig`'s default target is `abi = .musl`, and `zig-modules.sh` adds
`-target native-native-musl` when a caller gives none: a musl archive in a glibc binary is two
libcs in one process, and tests fail.

What linking libc changes:

- **`std`'s POSIX wrappers go through musl** (errno, `pread`, `pthread_create`). The test suite
  runs on this build.
- **Raw `clone`/`unshare`/`vfork`** in the native backend bypass musl's bookkeeping. That is safe
  only because every such child execs or runs async-signal-safe code, so **the runtime starts
  lazily, on the first network call, and never in a helper subcommand** (`native-step`, `userns`,
  the health helper).
- **A second heap.** Rust allocates with musl's malloc. A `#[global_allocator]` wrapper counts it
  (`zr_net_heap_bytes`, shown as `rust=` in `health: proc` and the job-end stats). When malloc
  returns null the process aborts (Rust's `handle_alloc_error`); the bounds that matter are the
  response cap (`max_response`, 16 MiB by default in `net_client`) and hyper's limit on a response head.
- **`panic = "abort"`**: a Rust panic aborts the runner, as a Zig panic does. Clippy denies
  `unwrap`, `expect` and indexing outside tests (see "Risks").

## Crate layout

```
runner/rust/
  rust-toolchain.toml      Rust 1.100.1, both musl targets (for a plain `cargo` typed by hand)
  deny.toml                cargo-deny: licenses, advisories, sources, bans
  zr-net/
    Cargo.toml, Cargo.lock   (lock committed; builds are --locked)
    src/lib.rs             the C ABI, nothing else; every export is a thin wrapper
    src/runtime.rs         the one tokio runtime
    src/client.rs, call.rs, proxy.rs, roots.rs   the HTTP client
    src/body.rs            streaming bodies
    src/ws.rs              WebSocket
    src/tls.rs             sans-IO rustls for Postgres
    src/rsa.rs             RS256 signing with ring
    fuzz/                  cargo-fuzz targets
runner/src/zr_net.zig      the Zig side: externs, error mapping, typed wrappers
runner/src/net_client.zig  the HTTP client's Zig API (`fetch`, `open`, `Ws`)
runner/src/tls_stream.zig  Postgres TLS's Zig side
```

One crate, `staticlib` for Zig and `rlib` for `cargo test`. Release profile: `opt-level = "s"`,
`lto = true`, `codegen-units = 1`, `strip`, `panic = "abort"`.

### ABI rules

- C types only: integers, pointer and length pairs (never NUL-terminated input), opaque handles.
  No Rust type crosses. Every export is `zr_net_*`.
- A handle has one owner and one `free`. `free` with work in flight cancels it first and returns
  once Rust no longer uses any Zig buffer. Zig never frees Rust memory and Rust never frees Zig's.
- Results are `extern struct`s with a `size` first field, so fields append without breaking.
- The only callback is a wake: one byte written to a descriptor. Rust never runs Zig code.
- `zr_net_version()` is checked when the runtime starts; a mismatched archive aborts with both
  versions printed.

### Error mapping

Rust returns negative codes from one `#[repr(i32)]` enum and writes a short message into a caller
buffer. `net_client.zig` maps them to `net_client.Error`: `DnsFailed`, `ConnectionRefused`,
`ConnectionTimedOut`, `ConnectionFailed`, `TlsUnknownIssuer`, `TlsCertificateExpired`,
`TlsNameMismatch`, `TlsCertificate`, `TlsFailed`, `TlsProtocol` (a handshake broken for good, not
retried), `Timeout`, `TooManyRedirects`, `BodyTooLarge`, `ProtocolError`, `ProxyFailed`,
`NetworkIo`, `StaleConnection`, `UploadFailed`, `WebSocketRefused`, `WebSocketClosed`,
`AddressRefused` and the rest of that set.

## Threading and the runtime

- **One multi-threaded tokio runtime per process**, workers named `zr-net`. By default one worker
  per core the process may use (`std::thread::available_parallelism`: the affinity mask and the
  cgroup's `cpu.max`; exported as `zr_net_cores`), up to `WORKER_CAP` = 8. `RUNNER_NET_THREADS`
  overrides it. Idle workers cost nothing measurable. `max_blocking_threads` is 4 (`getaddrinfo`).
- **Started lazily** by the first network call, **stopped at exit** (`zr_net_runtime_stop`: tasks
  cancelled, workers joined within 5 s). Every task that can call the library is awaited before
  `main` frees the client.

### Workers and concurrent pulls

Measured on a 12-thread laptop against loopback servers: as many workers as streams (up to the
cores) reach a thread-per-stream's wall time within 5% at tokio's lower CPU; 8 and 12 workers gave
the same time, hence the cap. Pulling a 64 MiB layer at a time instead of 8 at once was 3.1-3.5
times slower. So an image pull chooses its own concurrency when it starts
(`Gate.fetchConcurrency`): the layers still to fetch, the cores not taken by the pool's other
running jobs, at most 8 and at least 2, fewer while the memory gate says there is not room for
4 MiB a download (`Gate.fetch_mb`). It logs `native: <image>: <n> layers, fetching <k> at a time
(<why>; <cores> cores)`. A real pull is bound by the store's disk work (`fsync`), not the download.

### Threads and cgroups

The runner places processes, not itself, in a job's cgroup (`sandbox.joinCgroup` runs in the step
helper, a child). A fork copies only the calling thread, so no helper contains a tokio worker, and
the runtime's threads stay in the runner's own cgroup: network time is the runner's. No code calls
`joinCgroup` in the runner's main process.

### How a Zig caller waits

Each call has a descriptor (the Zig end of a socket pair). The library writes one byte when the
call's state changes, and Zig waits on it with `std.Io`, so `http.within`'s deadline and the job's
cancel apply exactly where the caller blocks. A cancel calls `free`, which drops the request
future and closes its connection; a connection with a half-written body is never pooled.

## HTTP semantics

`net_client.fetch` takes a whole response; `net_client.open` streams one. Both write one
`request:` line through `github/request_log.zig` (`RUNNER_LOG_REQUESTS`) with exact phases: DNS
around `getaddrinfo`, connect around the TCP connect, TLS around the handshake, first byte from the
request handed over to the head parsed, and the total. A reused connection reports no DNS, connect
or TLS of its own; with redirects the phases are the last hop's.

- **Connections.** hyper's `http1` connection API under the library's own pool, keyed by scheme,
  host, port and proxy: at most 8 idle per host, 90 s idle. HTTP/1.1 only. Every socket gets
  `TCP_NODELAY`, keepalive (60 s idle, 10 s apart, 3 probes) and `TCP_USER_TIMEOUT` (90 s), the
  #100 lesson (a dead connection once hung 17 minutes). Connect has 10 s per address, the TLS
  handshake 10 s; the first byte and body silence are limits per call.
- **Stale connections.** A kept connection found closed before anything was sent is replaced
  silently, for any method. One that died after the request was written is retried once on a new
  connection only for an idempotent method (GET, HEAD, PUT, DELETE, OPTIONS, TRACE).
- **Which calls are sent again** after a `Timeout`, `NetworkIo` or `StaleConnection` is each call's
  own declaration (`broker.Resend`), not the method's. `.once_more`: GETs, DELETEs, the results
  service's signed-URL requests, and the POSTs the server answers the same twice (`acquirejob`,
  `renewjob`, `completejob`; Gitea's `Declare` and `UpdateLog`), as actions/runner's `RunServer`
  retries them. `.never`: session creation, `acknowledge`, the results service's metadata and
  step updates, and Gitea's `Register`, `FetchTask`, `UpdateTask` and `UpdateStepSummary`; their
  callers ask again on their own beat.
- **Redirects.** Followed by the library up to each call's limit. `Authorization`, `Cookie` and
  `Proxy-Authorization` are dropped when the origin (scheme, host, port) changes. 303 (and 301 or
  302 for a POST) becomes a GET without its body; 307 and 308 keep both. https to http is refused.
  A streamed request body cannot be repeated, so a 307 or 308 for it is `ProtocolError`.
- **Proxies** (`proxy.rs`, a pure function with its own test table): `HTTPS_PROXY`, `HTTP_PROXY`
  (lower case wins), `NO_PROXY` as curl documents it (domains, `*`, IPs, CIDRs, ports; loopback
  never proxied), `user:pass@` as Basic `Proxy-Authorization`. https targets are tunnelled with
  CONNECT. No SOCKS, no https proxies.
- **Roots** (`roots.rs`): the system's, through `rustls-native-certs` (`SSL_CERT_FILE`,
  `SSL_CERT_DIR`, the usual paths), loaded once per process, read again after an hour, and again
  when a handshake fails with an unknown issuer (at most once a minute; the connection is then made
  once more). No built-in roots: a machine with none fails naming the paths searched. Shared with
  Postgres.
- **User-Agent** `zig-runner/<version>` (GitHub refuses requests with none); a call may override
  it. **No `Accept-Encoding`** unless a call asks, and no automatic decompression. No cookies.

## Streaming

`FLAG_STREAM_RESPONSE` finishes the call at the head; the library reads the body into a bounded
queue (1 MiB, `QUEUE_LIMIT`) and stops reading while it is full, so TCP's window stops the server.
The caller takes bytes with `zr_net_body_read`. `FLAG_STREAM_REQUEST` takes a declared length and
the caller writes through a queue of the same size; a short or failing writer ends the call with
`UploadFailed`, never a hung request. The caller is woken after 128 KiB or when the connection has
nothing more at once, and the writer when half the queue is free. Reads use a fixed 256 KiB buffer
(`READ_BUF`), and `alloc.rs` keeps up to 16 freed blocks of 32-512 KiB, since musl maps and unmaps
each large allocation. `total_ms` bounds the whole call, `read_idle_ms` a body that stops,
`first_byte_ms` the head.

Users: Zig release tarballs (`zig_release.zig`: streamed into BLAKE2b-512 for minisign and SHA-256,
never kept whole), the results service's blob uploads, the OCI registry (manifests, blobs and the
token service), and action and repository tarballs (`native/tarball.zig`: one 15-minute deadline per
download, mid-body cuts retried only up to 64 MiB). Over TLS the library is faster than std's
client was (rustls with ring decrypts faster); over plain loopback it uses about 25% more CPU
for a blob, from tokio's epoll-and-read per arrival of data.

## The WebSocket feed

`github/feed.zig` runs on `ws.rs` through `net_client.Ws`: tokio-tungstenite for the handshake and
framing, on the connection the HTTP client makes (`Client::transport`), so the feed has the same
proxy, roots, socket options and timings as a request. `open` has the 30 s upgrade deadline and
writes one `request:` line for the upgrade.

- **Queues.** One task per connection polls the stream and the send queue together. Sends go
  through a queue of at most 64 KiB; `send` says "full" and the caller is woken below half.
  Messages are written in frames of at most `max_frame` (the feed passes 1024, as actions/runner
  does). Received messages wait in a 1 MiB queue of their own; one that does not fit is dropped
  and counted, and pings are still answered.
- **Control frames are the library's.** A peer's ping is answered while the caller does nothing.
  A peer's close ends the connection cleanly, and what was still queued is counted as `unsent`.
  `close` sends what is queued and a close frame (1000), waits for the peer's (the feed passes 1 s),
  and drops the connection 3 s after the close was asked for (`close_flush_ms`), so a peer that
  stopped reading never holds a job's end for `TCP_USER_TIMEOUT`.
- **What a lost connection loses**: the send queue (at most 64 KiB), the message being framed,
  tungstenite's write buffer (at most 64 KiB) and the kernel's. The live feed is only the live
  view (every step's log is uploaded whole), so `live.zig` reopens the feed and logs how many
  queued messages were never sent; nothing is sent again.
- **Memory**: about 63 KiB per `wss://` connection (tungstenite's buffers set to 16 KiB from the
  default 128 KiB).

## Postgres TLS

Zig keeps the socket, the `SSLRequest` exchange and `std.Io` cancellation (`pg.zig`). After the
`S`, `tls_stream.zig` drives the sans-IO handle (`tls.rs`: no I/O, no threads, no tokio;
`zr_net_tls_*`) and gives `pg.zig` an `Io.Reader` and `Io.Writer`, so the protocol code is
untouched. The handshake runs on the caller's thread inside the connect's deadline. Errors carry a
kind (`unknown_issuer`, `name_mismatch`, `expired`, `certificate`, `alert`, `protocol`, `eof`,
`config`) and the library's text.

- **Configuration** (libpq's names): `sslmode=require`, `verify-full` and `verify-ca` check the
  chain and the name; `no-verify`; `disable`. `sslrootcert`, `sslcert`, `sslkey` in the URL, or
  `PGSSLROOTCERT`, `PGSSLCERT`, `PGSSLKEY`; without `sslkey` the key is looked for in `sslcert`'s
  file. `sslrootcert` replaces the system roots.
- **Client certificates**: PEM chain and key, ECDSA (PKCS#8, SEC1) and RSA (PKCS#8, PKCS#1).
- **Stricter than older clients, for private CAs** (rustls-webpki): a CA certificate presented as
  the server's own is refused (`certificate`), a name only in the subject with no subjectAltName is
  `name_mismatch`, an IP address needs an IP SAN. `.github/scripts/pg-tls-fixture.sh` makes an
  acceptable CA, server and client set. `sslmode=no-verify` is unaffected.
- **Memory**: about 40 KB of Rust heap per connection, none after `close`.

## RS256

The runner signs two JWTs with RS256 (RSASSA-PKCS1-v1_5, SHA-256): the JIT runner's client
assertion, with the key in `.credentials_rsaparams`, and a GitHub App's, with the App's private key.
Both go through `zr_net_rs256_sign` (`rsa.rs`), which signs with ring's `RsaKeyPair` and
`RSA_PKCS1_SHA256`: the ring rustls already links, not a second copy. The runner once had its
own RSA code (`github/rsa_sign.zig`), as Zig's std only verifies RSA.

- **The key as its parts**: `n`, `e`, `d`, `p`, `q`, `dP`, `dQ`, `qInv`, big-endian, leading zero
  bytes allowed (`zr_net.RsaKey`). Zig reads them from the formats it is given: the JSON of
  `.credentials_rsaparams` (.NET's RSAParameters, `github/auth.zig`) and a PKCS#1 or PKCS#8 PEM,
  whose base64 and DER it decodes (`github/app.zig`). ring signs with the CRT values, so a key
  without them is refused.
- **Stateless**: the key is checked and the pair built on each call, then dropped; nothing is kept
  and no handle crosses. A JWT is signed about once an hour.
- **Errors**: -1 a key ring refuses (`InvalidKey`: parts that do not agree, primes not a multiple of
  512 bits, a modulus over 4096 bits, a public exponent under 65537), -2 a modulus under 2048 bits
  (`ModulusTooSmall`), -3 an output shorter than the modulus (`BufferTooSmall`). An App's key is
  signed with once when it is read, so a key ring refuses is `BadKey` at the start.
- **Checked** against Go's `crypto/rsa` weekly, byte for byte (`rsa-diff.sh`, docs/CI.md), through
  the same Zig call the runner makes.

## Build

- **One recipe.** `build.zig` (`addZrNet`) and `zig-modules.sh` (CI's tests, Valgrind, TSan, e2e,
  and `build-binaries.sh` for the release) both run `.github/scripts/build-zr-net.sh <arch> <out>`,
  so `zig build` and the release give byte-identical binaries (CI's "Binaries (same as zig
  build)" compares them). Both arches, cross-built on either host. The only C compiler cargo needs
  (for ring) is `zig cc` (`zig-cc.sh`).
- **Run by `zig build` only when its inputs change.** The script writes a dependency file for
  `addZrNet` (the crate's sources from cargo's dep-info, `Cargo.toml`, `Cargo.lock`, the build
  scripts), and Zig caches the step on those files' contents. Running it on every build, as before,
  rewrote the archive with the same bytes but a new mtime, which Zig takes as a changed link input:
  every `zig build` relinked the runner and recompiled the tests. The environment (`RUSTFLAGS`,
  `CARGO_TARGET_DIR`) is not an input.
- **`Cargo.lock` committed, `--locked` always.** No `cargo vendor`: cargo checks every crate
  against the lock's checksums. Dependabot proposes updates weekly.
- **Toolchain without rustup.** `install-rust.sh` unpacks cargo, rustc and rust-std (the host and
  both musl targets) from static.rust-lang.org, each tarball SHA-256-pinned, into
  `RUNNER_TOOL_CACHE/rust/1.99.1/<arch>` (or `~/.cache/zig-runner-rust`), and checks the tree
  against a pinned digest of its files on every run, so a job that wrote the tool cache cannot swap
  the compiler. About 45 s and 1 GB on first use per machine. The scripts put that tree first on
  `PATH` and log what they used; a hosted runner's rustup is never used.

### The build cache

On GitHub's runners, the Database tests, Tests (x86_64), End to end and Native tests as root jobs
restore the unpacked toolchain and `runner/rust/target` with `.github/actions/rust-cache` (actions/cache), under exact
keys of the OS, architecture, the action, the install and build scripts, `runner/rust/**`,
`install-zig.sh` and the job. A miss is a full build, never a restore from older inputs. Only a
push to main saves; pull requests restore main's entries and save none (their own filled the 10 GB
on 2026-11-20). Jobs that do not run on a push to main find no entry and build cold. The release
builds never use the cache.

**The runner image is not in the keys**, because nothing the build produces reads it: every C
compile, link and archive of the cargo builds goes through the pinned Zig, the host's build
scripts and proc-macros included (`zig-cc-env.sh`, `zig-cc-host.sh`, `zig-ar.sh`), and the Rust
is the digest-pinned tree. Checked by `rust-image-free-check.sh` (failing `cc`, `ld` and `ar`
first on `PATH`), run by the Database tests job when the Rust build's inputs change. The image is
still logged.

### Supply chain

`runner/rust/deny.toml` (licenses allow-list: MIT, Apache-2.0, Apache-2.0 WITH LLVM-exception,
ISC, BSD-3-Clause, Unicode-3.0, Zlib; advisories; crates.io only; wildcards denied), run by
`.github/scripts/cargo-deny.sh` in `security.yml` on pull requests and weekly. GitHub's dependency
review reads `Cargo.lock`. `docs/THIRD_PARTY.md` lists the direct dependencies.

## Validation

- **Tests**: `cargo test` through the C ABI as Zig drives it (`.github/scripts/cargo-test.sh`), and
  the Zig suite against in-process servers (`testing/github_testserver.zig`, `ws_server.zig`): phases,
  redirects and credentials, proxies, stale connections, streaming bounds, cancels, the feed's
  frames on the wire, and live Postgres TLS with client certificates and a private CA in the
  Database tests job.
- **Fuzzing** at the ABI, where untrusted bytes enter: the Zig targets `HTTP responses`,
  `HTTP streams` and `TLS records` (`zig-fuzz.sh`, `src/testing/fuzz_corpus/`), and cargo-fuzz under
  AddressSanitizer (`http_response`, `request_spec`, `tls_records`, `ws_frames`;
  `zr-net-fuzz.sh`). Pull requests that change the runner build them; the nightly run fuzzes them.
- **Valgrind** (`zig-valgrind.sh`) runs the tests that call into Rust. A static musl binary hides
  malloc from it, so it checks Zig's buffers and Rust's reads but not Rust's heap blocks; the
  allocation counter covers those (bytes in use return to 0 after `stop`).

### ThreadSanitizer

An uninstrumented Rust archive is invisible to TSan: it reports false races at the hand-over
between Zig and tokio threads and misses real ones. So TSan builds link an **instrumented**
archive: `build-zr-net.sh ... tsan` builds the gnu target with a pinned nightly
(`install-rust-nightly.sh`, digest-checked tarballs) and `-Zsanitizer=thread
-Zbuild-std=std,panic_abort`. `zig-modules.sh` and `build.zig` (`-Dsanitize-thread`) choose it
whenever Zig builds with `-fsanitize-thread`; `cargo-test.sh tsan` runs the crate's tests under it.
`.github/tsan.supp` holds two entries, each with its reason: tokio's epoll registration (the
kernel orders it; TSan cannot model `epoll_ctl` to `epoll_wait`) and a thread-leak report for an
idle blocking-pool thread at a test process's end. ring's C is not instrumented.

## Risks

- **A panic aborts the runner.** Clippy's `unwrap_used`, `expect_used` and `indexing_slicing` are
  denied outside tests (`src/lib.rs`), and `.github/scripts/clippy.sh` runs clippy with
  `-D warnings` in CI, with a clippy of the pinned Rust's version.
- **Two heaps and the runtime's threads** in a small process: counted (`rust=`), and measured at
  about 63 KiB per feed connection.
- **rustls's strictness with private CAs** and no built-in roots: both fail with precise errors.
- **Two languages in one build**: a Zig-only developer needs the Rust toolchain, which
  `install-rust.sh` installs on first use (1 GB, which matters on a Pi's SD card).
