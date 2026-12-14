//! The HTTP client's throughput through its C ABI, as the runner drives it (`call.rs`), over TLS to a
//! loopback server: for comparing builds of the library (its opt-level, its allocator; docs/BENCHMARKS.md,
//! "The network library's build"). `runner/tools/netbench.sh` builds the variants and runs them in turn,
//! against one server process built the release's way, so only the client's build differs.
//!
//!     netbench serve CA_PEM_OUT          prints the port, serves until killed
//!     netbench client PORT CA_PEM ROUNDS
//!
//! The client prints one line per round and benchmark: `<benchmark>\t<nanoseconds>` (wall), and
//! `<benchmark>-cpu\t<nanoseconds>` (the client process's user and system CPU). The benchmarks:
//! - small: 400 sequential 1 KiB GETs on a kept connection (a job's API calls).
//! - fresh: 40 GETs on new connections, each a TLS 1.3 handshake (ECDSA P-256).
//! - download: one 256 MiB response, streamed and read 64 KiB at a time (a cache or layer download).
//! - upload: one 128 MiB request body, streamed (a cache upload).
//! - parallel: 16 concurrent 2 MiB GETs read whole (artifact and action downloads at once).
use std::io::Write;
use std::mem::MaybeUninit;
use std::os::fd::FromRawFd;
use std::sync::Arc;
use std::time::{Duration, Instant};

use socket2::Socket;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use zr_net::call::*;

fn main() {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("serve") => serve(&args[2]),
        Some("client") => client(args[2].parse().unwrap(), &args[3], args[4].parse().unwrap()),
        _ => {
            eprintln!("usage: netbench serve CA_PEM_OUT | netbench client PORT CA_PEM ROUNDS");
            std::process::exit(2);
        }
    }
}

// --- the server ---

fn serve(ca_out: &str) {
    use rcgen::{BasicConstraints, CertificateParams, DnType, IsCa, KeyPair, KeyUsagePurpose, SanType};
    let mut p = CertificateParams::new(vec![]).unwrap();
    p.distinguished_name.push(DnType::CommonName, "netbench CA");
    p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    p.key_usages = vec![KeyUsagePurpose::KeyCertSign];
    let ca_key = KeyPair::generate().unwrap();
    let ca = p.self_signed(&ca_key).unwrap();
    let issuer = rcgen::Issuer::new(p, ca_key);
    let mut lp = CertificateParams::new(vec![]).unwrap();
    lp.subject_alt_names = vec![SanType::IpAddress("127.0.0.1".parse().unwrap())];
    lp.extended_key_usages = vec![rcgen::ExtendedKeyUsagePurpose::ServerAuth];
    let k = KeyPair::generate().unwrap();
    let cert = lp.signed_by(&k, &issuer).unwrap();
    let cfg = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
        .with_safe_default_protocol_versions()
        .unwrap()
        .with_no_client_auth()
        .with_single_cert(vec![cert.der().clone()], rustls::pki_types::PrivateKeyDer::try_from(k.serialize_der()).unwrap())
        .unwrap();
    let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(cfg));
    std::fs::write(ca_out, ca.pem()).unwrap();

    let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
    rt.block_on(async move {
        let l = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        println!("{}", l.local_addr().unwrap().port());
        std::io::stdout().flush().unwrap();
        let payload: Arc<Vec<u8>> = Arc::new((0..1u32 << 20).map(|i| (i.wrapping_mul(2654435761) >> 7) as u8).collect());
        loop {
            let (s, _) = l.accept().await.unwrap();
            s.set_nodelay(true).unwrap();
            let (acceptor, payload) = (acceptor.clone(), payload.clone());
            tokio::spawn(async move {
                let Ok(tls) = acceptor.accept(s).await else { return };
                let _ = connection(tls, &payload).await;
            });
        }
    });
}

/// HTTP/1.1 with keep-alive: `/bytes/N` answers N bytes; a request body is read and dropped.
async fn connection<S: tokio::io::AsyncRead + tokio::io::AsyncWrite + Unpin>(s: S, payload: &[u8]) -> std::io::Result<()> {
    let mut r = BufReader::with_capacity(64 * 1024, s);
    loop {
        let mut line = String::new();
        if r.read_line(&mut line).await? == 0 {
            return Ok(());
        }
        let path = line.split_whitespace().nth(1).unwrap_or("/").to_string();
        let (mut body_len, mut chunked) = (0u64, false);
        loop {
            let mut h = String::new();
            r.read_line(&mut h).await?;
            let h = h.trim_end().to_ascii_lowercase();
            if h.is_empty() {
                break;
            }
            if let Some(v) = h.strip_prefix("content-length:") {
                body_len = v.trim().parse().unwrap_or(0);
            }
            if h.starts_with("transfer-encoding:") && h.contains("chunked") {
                chunked = true;
            }
        }
        if chunked {
            loop {
                let mut size = String::new();
                r.read_line(&mut size).await?;
                let n = u64::from_str_radix(size.trim(), 16).unwrap_or(0);
                tokio::io::copy(&mut (&mut r).take(n + 2), &mut tokio::io::sink()).await?;
                if n == 0 {
                    break;
                }
            }
        } else {
            tokio::io::copy(&mut (&mut r).take(body_len), &mut tokio::io::sink()).await?;
        }
        let n: usize = path.strip_prefix("/bytes/").and_then(|n| n.parse().ok()).unwrap_or(0);
        let w = r.get_mut();
        w.write_all(format!("HTTP/1.1 200 OK\r\ncontent-length: {n}\r\n\r\n").as_bytes()).await?;
        let mut left = n;
        while left > 0 {
            let k = left.min(payload.len());
            w.write_all(&payload[..k]).await?;
            left -= k;
        }
        w.flush().await?;
    }
}

// --- the client ---

struct Started {
    call: *mut Call,
    fd: Socket,
}

impl Started {
    fn wait(&self) {
        let mut b = [MaybeUninit::<u8>::uninit(); 64];
        self.fd.recv(&mut b).unwrap();
    }
    fn info(&self) -> Info {
        loop {
            let mut i: Info = unsafe { std::mem::zeroed() };
            if unsafe { zr_net_call_result(self.call, &mut i) } == 0 {
                return i;
            }
            self.wait();
        }
    }
}

impl Drop for Started {
    fn drop(&mut self) {
        unsafe { zr_net_call_free(self.call) };
    }
}

fn start(c: *mut std::ffi::c_void, method: &str, url: &str, flags: u32, body_len: usize) -> Started {
    let spec = RequestSpec {
        method: method.as_ptr(),
        method_len: method.len(),
        url: url.as_ptr(),
        url_len: url.len(),
        headers: std::ptr::null(),
        headers_len: 0,
        body: std::ptr::null(),
        body_len,
        max_redirects: 0,
        max_response: usize::MAX,
        first_byte_ms: 0,
        read_idle_ms: 0,
        flags,
        total_ms: 0,
        deny_ranges: std::ptr::null(),
        deny_ranges_len: 0,
    };
    let (mut call, mut fd) = (std::ptr::null_mut(), -1);
    assert_eq!(unsafe { zr_net_call_start(c.cast(), &spec, &mut call, &mut fd, std::ptr::null_mut(), 0) }, 0);
    let fd = unsafe { Socket::from_raw_fd(fd) };
    fd.set_read_timeout(Some(Duration::from_secs(60))).unwrap();
    Started { call, fd }
}

fn get(c: *mut std::ffi::c_void, url: &str, flags: u32, want: usize) {
    let s = start(c, "GET", url, flags, 0);
    let i = s.info();
    assert!(i.error == 0 && i.status == 200 && i.body_len == want, "GET {url}: error {} status {} body {}", i.error, i.status, i.body_len);
}

fn cpu_ns() -> u64 {
    let mut ru: Rusage = unsafe { std::mem::zeroed() };
    unsafe { getrusage(0, &mut ru) };
    let tv = |t: [i64; 2]| t[0] as u64 * 1_000_000_000 + t[1] as u64 * 1000;
    tv(ru.utime) + tv(ru.stime)
}

#[repr(C)]
struct Rusage {
    utime: [i64; 2],
    stime: [i64; 2],
    rest: [i64; 14],
}
extern "C" {
    fn getrusage(who: i32, usage: *mut Rusage) -> i32;
}

fn client(port: u16, ca_path: &str, rounds: u32) {
    assert_eq!(zr_net::zr_net_runtime_start(2), 0);
    let ca = std::fs::read(ca_path).unwrap();
    let cfg = ClientConfig { user_agent: b"netbench".as_ptr(), user_agent_len: 8, roots: ca.as_ptr(), roots_len: ca.len(), connect_timeout_ms: 0, tls_timeout_ms: 0, idle_timeout_ms: 0, max_idle_per_host: 32, flags: 0 };
    // The client's type is the library's own and not public: an opaque pointer here, as in Zig.
    let mut c = std::ptr::null_mut();
    assert_eq!(unsafe { zr_net_client_new(&cfg, &mut c, std::ptr::null_mut(), 0) }, 0);
    let c: *mut std::ffi::c_void = c.cast();
    let base = format!("https://127.0.0.1:{port}");

    type Bench = (&'static str, Box<dyn Fn()>);
    let benches: Vec<Bench> = vec![
        ("small", {
            let url = format!("{base}/bytes/1024");
            Box::new(move || (0..400).for_each(|_| get(c, &url, 0, 1024)))
        }),
        ("fresh", {
            let url = format!("{base}/bytes/1024");
            Box::new(move || (0..40).for_each(|_| get(c, &url, FLAG_FRESH, 1024)))
        }),
        ("download", {
            let url = format!("{base}/bytes/{}", 256usize << 20);
            Box::new(move || {
                let s = start(c, "GET", &url, FLAG_STREAM_RESPONSE, 0);
                assert_eq!(s.info().status, 200);
                let mut b = vec![0u8; 64 * 1024];
                let mut total = 0usize;
                loop {
                    let mut n = 0usize;
                    match unsafe { zr_net_body_read(s.call, b.as_mut_ptr(), b.len(), &mut n, std::ptr::null_mut(), 0) } {
                        0 => total += n,
                        1 => s.wait(),
                        2 => break,
                        rc => panic!("download: {rc}"),
                    }
                }
                assert_eq!(total, 256 << 20);
            })
        }),
        ("upload", {
            let url = format!("{base}/bytes/0");
            Box::new(move || {
                let len = 128usize << 20;
                let s = start(c, "PUT", &url, FLAG_STREAM_REQUEST, len);
                let chunk: Vec<u8> = (0..64 * 1024).map(|i| i as u8).collect();
                let mut sent = 0usize;
                while sent < len {
                    let mut taken = 0usize;
                    let want = chunk.len().min(len - sent);
                    match unsafe { zr_net_body_write(s.call, chunk.as_ptr(), want, &mut taken) } {
                        0 => sent += taken,
                        1 => s.wait(),
                        rc => panic!("upload: {rc} after {sent}"),
                    }
                }
                let i = s.info();
                assert!(i.error == 0 && i.status == 200, "upload: error {} status {}", i.error, i.status);
            })
        }),
        ("parallel", {
            let url = format!("{base}/bytes/{}", 2usize << 20);
            Box::new(move || {
                let calls: Vec<Started> = (0..16).map(|_| start(c, "GET", &url, 0, 0)).collect();
                for s in &calls {
                    let i = s.info();
                    assert!(i.error == 0 && i.body_len == 2 << 20, "parallel: error {} body {}", i.error, i.body_len);
                }
            })
        }),
    ];
    let mut out = std::io::stdout().lock();
    for (name, run) in &benches {
        run(); // checks it works, warms the pool
        for _ in 0..rounds {
            let (t0, c0) = (Instant::now(), cpu_ns());
            run();
            let (wall, cpu) = (t0.elapsed().as_nanos(), cpu_ns() - c0);
            writeln!(out, "{name}\t{wall}\n{name}-cpu\t{cpu}").unwrap();
        }
    }
    out.flush().unwrap();
    unsafe { zr_net_client_free(c.cast()) };
}
