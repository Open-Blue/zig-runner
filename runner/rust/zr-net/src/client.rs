//! The HTTP/1.1 client: hyper's connection API under our own pool, connector and timers, so the
//! figures of the `request:` line are exact: DNS is timed around the resolver, connect around the
//! TCP connect (`TCP_NODELAY`, keepalive and `TCP_USER_TIMEOUT` set there), TLS around the
//! handshake, first byte from the request being handed to the connection to the response's head.
//! Bodies are read whole (`run`) or streamed (`open` and `pump`, R4, through `body.rs`'s bounded
//! queues). Redirects are followed here, and the credentials stay behind when one leaves the
//! origin.
use crate::body::{DownStream, Payload, ReqBody};
use crate::proxy::Proxy;
use crate::roots;
use http::{header, HeaderName, HeaderValue, Method, Uri};
use http_body_util::BodyExt;
use hyper::body::{Bytes, Incoming};
use hyper::client::conn::http1;
use hyper_util::rt::TokioIo;
use rustls::pki_types::ServerName;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::net::TcpStream;

/// The size of the buffer a connection reads into (see `connect`).
const READ_BUF: usize = 256 * 1024;

/// A figure that was not measured.
pub const UNKNOWN: u64 = u64::MAX;

#[repr(i32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[allow(dead_code)]
pub enum Code {
    Ok = 0,
    BadUrl = 1,
    Dns = 2,
    ConnectRefused = 3,
    ConnectTimeout = 4,
    ConnectFailed = 5,
    TlsUnknownIssuer = 6,
    TlsExpired = 7,
    TlsNameMismatch = 8,
    TlsCertificate = 9,
    TlsFailed = 10,
    Timeout = 11,
    Canceled = 12, // reported by the caller's side, which cancels
    TooManyRedirects = 13,
    BodyTooLarge = 14,
    Protocol = 15,
    Proxy = 16,
    Io = 17,
    Config = 18,
    /// A kept connection that turned out to be closed after part of a streamed body had been taken
    /// from the caller: the body cannot be repeated here, the caller sends it again.
    Stale = 19,
    /// The server did not accept the WebSocket upgrade (`ws.rs`): it answered with another status.
    WsRefused = 20,
    /// What rustls's classification (`tls::classify`) leaves in its catch-all (`Kind::Protocol`): malformed or
    /// unexpected records (`InvalidMessage`, `DecryptError`, `PeerMisbehaved`, `PeerIncompatible`, `General`...), which
    /// is what a peer that does not speak TLS (a captive portal answering plain HTTP on 443) or shares no protocol
    /// version or cipher with us produces. Not a flaky link's failure (alerts and EOF are `TlsFailed`), so a caller
    /// does not try again.
    TlsProtocol = 21,
    /// The address a connection would go to is one the request refuses (`Deny`): nothing was sent to it.
    AddressRefused = 22,
    /// As `AddressRefused`, for a private range, which the operator may allow.
    AddressPrivate = 23,
    /// A name through a proxy, whose address cannot be checked here (the operator may trust the proxy).
    AddressViaProxy = 24,
}

/// Address classes a request refuses to connect to, checked on the address the socket is about to be
/// connected to, on every hop of a redirect chain (so `127.1`, `2130706433`, a name that resolves to
/// one, and a redirect to one are all caught). IPv4 embedded in an IPv6 address (mapped, compatible,
/// NAT64 `64:ff9b::/96`, 6to4) is judged as the IPv4 it carries.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Deny {
    pub bits: u8,
    /// IPv4 ranges also refused (the runner's own subnet, the Docker bridges): `Deny::with_ranges`.
    pub ranges: &'static [(u32, u8)],
}

type Ranges = &'static [(u32, u8)];

/// The range lists made so far, kept for the life of the process: one per distinct text.
fn leaked_ranges(text: &str) -> Ranges {
    static MADE: std::sync::Mutex<Vec<(String, Ranges)>> = std::sync::Mutex::new(Vec::new());
    let mut made = MADE.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((_, r)) = made.iter().find(|(t, _)| t == text) {
        return r;
    }
    let list: Vec<(u32, u8)> = text
        .split([',', ' ', '\n'])
        .filter_map(|c| {
            let (ip, p) = c.trim().split_once('/')?;
            let ip: std::net::Ipv4Addr = ip.parse().ok()?;
            let p: u8 = p.parse().ok().filter(|p| *p <= 32)?;
            Some((u32::from(ip), p))
        })
        .collect();
    let r: Ranges = Box::leak(list.into_boxed_slice());
    made.push((text.to_string(), r));
    r
}

/// A host written as the C library's `inet_aton` reads it: one to four numbers, each decimal, `0x`
/// hex or `0` octal, the last filling the remaining bytes (`127.1`, `2130706433`, `0x7f.1`,
/// `0177.0.0.1`). None when it is not such a form (a name).
pub(crate) fn inet_aton(host: &str) -> Option<std::net::Ipv4Addr> {
    let parts: Vec<&str> = host.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return None;
    }
    let mut nums = Vec::with_capacity(parts.len());
    for p in &parts {
        let n = if let Some(h) = p.strip_prefix("0x").or_else(|| p.strip_prefix("0X")) {
            u64::from_str_radix(h, 16).ok()?
        } else if p.len() > 1 && p.starts_with('0') {
            u64::from_str_radix(p, 8).ok()?
        } else {
            p.parse::<u64>().ok().filter(|_| p.bytes().all(|b| b.is_ascii_digit()))?
        };
        nums.push(n);
    }
    let (last, head) = nums.split_last()?;
    if head.iter().any(|n| *n > 255) || *last >= 1u64 << (8 * (5 - nums.len() as u32)) {
        return None;
    }
    let mut v: u64 = *last;
    for (i, n) in head.iter().enumerate() {
        v |= n << (8 * (3 - i as u32));
    }
    Some(std::net::Ipv4Addr::from(v as u32))
}

impl Deny {
    pub const NONE: Deny = Deny { bits: 0, ranges: &[] };
    /// Loopback (127/8, ::1) and the unspecified address (0/8, ::).
    pub const LOOPBACK: u8 = 1;
    /// Link-local (169.254/16, fe80::/10), which includes the cloud metadata endpoints.
    pub const LINK_LOCAL: u8 = 2;
    /// Private ranges: RFC1918, CGNAT 100.64/10 (tailnets), unique-local fc00::/7.
    pub const PRIVATE: u8 = 4;
    /// Through a proxy the proxy connects and resolves, so a name cannot be checked: refused unless
    /// this says the operator trusts the proxy's own egress policy.
    pub const VIA_PROXY: u8 = 8;
    pub const LOCAL: Deny = Deny { bits: Self::LOOPBACK | Self::LINK_LOCAL, ranges: &[] };

    pub const fn bits(bits: u8) -> Deny {
        Deny { bits, ranges: &[] }
    }

    /// `ranges`: `a.b.c.d/p` entries separated by commas, refused whatever else is allowed.
    pub fn with_ranges(self, ranges: &str) -> Deny {
        Deny { ranges: leaked_ranges(ranges), ..self }
    }

    pub fn on(self) -> bool {
        self.bits & 7 != 0 || !self.ranges.is_empty()
    }

    pub fn via_proxy(self) -> bool {
        self.bits & Self::VIA_PROXY != 0
    }

    /// `refuses` with the code that tells the kinds apart: `AddressPrivate` is the one the operator may allow.
    pub fn refusal(self, ip: std::net::IpAddr) -> Option<(Code, &'static str)> {
        self.refuses(ip).map(|why| (if why.starts_with("private") { Code::AddressPrivate } else { Code::AddressRefused }, why))
    }

    /// Why `ip` is refused, or None. Always refused when the request denies anything: link-local
    /// and the cloud metadata addresses (AWS fd00:ec2::254, Alibaba 100.100.100.200, Azure's
    /// WireServer 168.63.129.16, Oracle's 192.0.0.192 in 192.0.0.0/24; GCP, Oracle, DigitalOcean,
    /// OpenStack and Azure IMDS answer on 169.254.169.254), the benchmarking range 198.18/15, and
    /// the given `ranges`.
    pub fn refuses(self, ip: std::net::IpAddr) -> Option<&'static str> {
        use std::net::IpAddr;
        if !self.on() {
            return None;
        }
        match ip {
            IpAddr::V4(v) => self.refuses_v4(v),
            IpAddr::V6(v) => {
                let s = v.segments();
                let [a, b, c, d, e, f, g, h] = s;
                let embedded = if (a, b, c, d, e) == (0, 0, 0, 0, 0) && (f == 0xffff || (f == 0 && (g, h) != (0, 0) && (g, h) != (0, 1))) {
                    // ::ffff:a.b.c.d (mapped) and ::a.b.c.d (compatible; ::1 stays the IPv6 loopback)
                    Some(std::net::Ipv4Addr::new((g >> 8) as u8, g as u8, (h >> 8) as u8, h as u8))
                } else if (a, b, c, d, e, f) == (0x64, 0xff9b, 0, 0, 0, 0) {
                    // NAT64 64:ff9b::a.b.c.d
                    Some(std::net::Ipv4Addr::new((g >> 8) as u8, g as u8, (h >> 8) as u8, h as u8))
                } else if a == 0x2002 {
                    // 6to4 2002:a.b.c.d::
                    Some(std::net::Ipv4Addr::new((b >> 8) as u8, b as u8, (c >> 8) as u8, c as u8))
                } else {
                    None
                };
                if let Some(v4) = embedded {
                    if let Some(w) = self.refuses_v4(v4) {
                        return Some(w);
                    }
                }
                if v.is_unspecified() || v.is_loopback() {
                    return (self.bits & Self::LOOPBACK != 0).then_some("loopback or unspecified");
                }
                if s[0] & 0xffc0 == 0xfe80 {
                    return Some("link-local");
                }
                if s == [0xfd00, 0x0ec2, 0, 0, 0, 0, 0, 0x0254] {
                    return Some("a cloud metadata address (AWS)");
                }
                if (a, b, c) == (0x64, 0xff9b, 1) {
                    return Some("NAT64 local-use (64:ff9b:1::/48)");
                }
                if s[0] & 0xfe00 == 0xfc00 {
                    return (self.bits & Self::PRIVATE != 0).then_some("private (unique-local)");
                }
                None
            }
        }
    }

    fn refuses_v4(self, v: std::net::Ipv4Addr) -> Option<&'static str> {
        let o = v.octets();
        let n = u32::from(v);
        if o[0] == 0 || o[0] == 127 {
            return (self.bits & Self::LOOPBACK != 0).then_some("loopback or unspecified");
        }
        if o[0] == 169 && o[1] == 254 {
            return Some("link-local (cloud metadata)");
        }
        match o {
            [100, 100, 100, 200] => return Some("a cloud metadata address (Alibaba)"),
            [168, 63, 129, 16] => return Some("a cloud metadata address (Azure WireServer)"),
            [192, 0, 0, _] => return Some("IETF protocol assignments 192.0.0.0/24 (Oracle metadata 192.0.0.192)"),
            [198, 18 | 19, _, _] => return Some("benchmarking range 198.18.0.0/15"),
            _ => {}
        }
        for (base, p) in self.ranges {
            let mask = if *p == 0 { 0 } else { u32::MAX << (32 - *p as u32) };
            if n & mask == base & mask {
                return Some("the runner's own network or a Docker bridge");
            }
        }
        if v.is_private() || (o[0] == 100 && o[1] & 0xc0 == 64) {
            return (self.bits & Self::PRIVATE != 0).then_some("private or shared (RFC1918, CGNAT)");
        }
        None
    }
}

pub type Fail = (Code, String);

pub(crate) trait Rw: AsyncRead + AsyncWrite + Unpin + Send {}
impl<T: AsyncRead + AsyncWrite + Unpin + Send> Rw for T {}
pub(crate) type Stream = Box<dyn Rw>;

/// What one request measured, nanoseconds; `UNKNOWN` where nothing was.
#[derive(Clone, Copy, Debug)]
pub struct Timings {
    pub dns: u64,
    pub connect: u64,
    pub tls: u64,
    pub ttfb: u64,
    pub total: u64,
    pub bytes_in: u64,
    pub redirects: u32,
    pub reused: bool,
}

impl Default for Timings {
    fn default() -> Self {
        Timings { dns: UNKNOWN, connect: UNKNOWN, tls: UNKNOWN, ttfb: UNKNOWN, total: UNKNOWN, bytes_in: 0, redirects: 0, reused: false }
    }
}

pub struct Settings {
    pub user_agent: String,
    pub connect_timeout: Duration,
    pub tls_timeout: Duration,
    pub idle_timeout: Duration,
    pub max_idle_per_host: usize,
    pub proxy: Proxy,
    /// PEM roots that replace the system's.
    pub roots_pem: Vec<u8>,
}

#[derive(Clone, PartialEq, Eq, Hash)]
struct Key {
    https: bool,
    host: String,
    port: u16,
    deny: Deny,
    proxy: Option<(String, u16)>,
}

struct Idle {
    sender: http1::SendRequest<ReqBody>,
    since: Instant,
    dns: u64,
    connect: u64,
    tls: u64,
}

pub struct Client {
    pub settings: Settings,
    pool: Mutex<HashMap<Key, Vec<Idle>>>,
}

pub struct Spec {
    pub method: Method,
    pub url: String,
    pub headers: Vec<(HeaderName, HeaderValue)>,
    pub body: Payload,
    pub max_redirects: u32,
    pub max_response: usize,
    pub first_byte: Option<Duration>,
    pub read_idle: Option<Duration>,
    /// A connection made for this request, not one the pool kept (a streamed body sent again after a
    /// kept connection turned out to be dead).
    pub fresh: bool,
    /// Addresses not connected to, on every hop (none for most requests).
    pub deny: Deny,
}

/// A response whose head has been read: its body is still on the connection.
pub struct Head {
    pub parts: http::response::Parts,
    pub incoming: Incoming,
    pub minor: u8,
    key: Key,
    idle: Idle,
}

pub struct Done {
    pub status: u16,
    /// `name: value` lines, names lower-case, `\n` between.
    pub headers: Vec<u8>,
    pub body: Vec<u8>,
    pub minor: u8,
    pub timings: Timings,
}

fn ns(d: Duration) -> u64 {
    d.as_nanos().min((UNKNOWN - 1) as u128) as u64
}

/// The most time a redirect's own body is read for, to reuse its connection.
const REDIRECT_BODY_LIMIT: Duration = Duration::from_secs(2);

fn is_redirect(s: u16) -> bool {
    matches!(s, 301 | 302 | 303 | 307 | 308)
}

pub(crate) struct Target {
    pub(crate) https: bool,
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) path: String,
}

/// A URL as a message may show it: scheme and host (userinfo cut), never the path or the query,
/// which can carry a signature or a token (an Azure SAS `sig=`, a feed's access token).
pub(crate) fn origin_of(url: &str) -> String {
    // A scheme is the run of scheme characters at the very start: a `://` further in (a query's
    // `next=https://x`) is not one.
    let n = url.find(|c: char| !(c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))).unwrap_or(url.len());
    let (scheme, rest) = match url.get(n..).and_then(|t| t.strip_prefix("://")) {
        Some(rest) if n > 0 => (url.get(..n).unwrap_or(""), rest),
        _ => ("", url),
    };
    let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
    let host = authority.rsplit_once('@').map_or(authority, |(_, h)| h);
    if scheme.is_empty() { host.to_string() } else { format!("{scheme}://{host}") }
}

pub(crate) fn parse_url(url: &str) -> Result<Target, Fail> {
    let bad = |m: &str| (Code::BadUrl, format!("{}: {m}", origin_of(url)));
    let uri: Uri = url.parse().map_err(|e: http::uri::InvalidUri| bad(&e.to_string()))?;
    let https = match uri.scheme_str() {
        Some("https") => true,
        Some("http") => false,
        _ => return Err(bad("not an http or https URL")),
    };
    let host = uri.host().ok_or_else(|| bad("no host"))?.trim_matches(['[', ']']).to_string();
    let port = uri.port_u16().unwrap_or(if https { 443 } else { 80 });
    let path = uri.path_and_query().map(|p| p.as_str().to_string()).unwrap_or_else(|| "/".into());
    Ok(Target { https, host, port, path: if path.is_empty() { "/".into() } else { path } })
}

impl Target {
    fn origin(&self) -> (bool, &str, u16) {
        (self.https, &self.host, self.port)
    }
    fn authority(&self) -> String {
        let h = if self.host.contains(':') { format!("[{}]", self.host) } else { self.host.clone() };
        let default = if self.https { 443 } else { 80 };
        if self.port == default {
            h
        } else {
            format!("{h}:{}", self.port)
        }
    }
    fn url(&self) -> String {
        format!("{}://{}{}", if self.https { "https" } else { "http" }, self.authority(), self.path)
    }
}

/// `location` resolved against the URL it came from (absolute, scheme-relative, absolute-path or
/// relative path), as a URL.
fn resolve(base: &Target, location: &str) -> Result<String, Fail> {
    if location.starts_with("http://") || location.starts_with("https://") {
        return Ok(location.to_string());
    }
    let scheme = if base.https { "https" } else { "http" };
    if let Some(rest) = location.strip_prefix("//") {
        return Ok(format!("{scheme}://{rest}"));
    }
    let path = if location.starts_with('/') {
        location.to_string()
    } else {
        let dir = base.path.split(['?', '#']).next().unwrap_or("/");
        let dir = &dir[..dir.rfind('/').map_or(0, |i| i + 1)];
        format!("{dir}{location}")
    };
    Ok(format!("{scheme}://{}{path}", base.authority()))
}

/// The methods RFC 9110 (9.2.2) defines as idempotent: sending one twice has the effect of once.
fn idempotent(m: &Method) -> bool {
    matches!(*m, Method::GET | Method::HEAD | Method::PUT | Method::DELETE | Method::OPTIONS | Method::TRACE)
}

/// A request that failed because the connection was closed or reset, not because of anything it
/// said. The server may have read, and acted on, the request before that: only an idempotent
/// method's may be sent again on this evidence (`retry_after`).
fn is_dead(e: &hyper::Error) -> bool {
    // `is_canceled`: hyper gives the request back unwritten when the connection closed under it (it logs "operation was canceled"); nothing was sent, which is what makes a resend safe for any method.
    if e.is_closed() || e.is_incomplete_message() || e.is_canceled() {
        return true;
    }
    let mut src = std::error::Error::source(e);
    while let Some(x) = src {
        if let Some(io) = x.downcast_ref::<std::io::Error>() {
            return matches!(io.kind(), std::io::ErrorKind::ConnectionReset | std::io::ErrorKind::BrokenPipe | std::io::ErrorKind::UnexpectedEof | std::io::ErrorKind::ConnectionAborted);
        }
        src = x.source();
    }
    false
}

/// Tests have longer: a loaded machine can hold one up for more than 200 ms.
const RESEND_WITHIN: Duration = if cfg!(test) { Duration::from_secs(60) } else { Duration::from_millis(200) };

/// Whether a request that failed with `e` may be sent again on a connection made now, once.
/// `e.is_closed()` on a kept connection means the request was never written to it, so any method
/// may be sent again. The other signs of a dead connection (closed or reset after the request was
/// written, no complete answer) do not say whether the server acted on it before it went: a POST
/// could be done twice. Those allow only an idempotent method's (RFC 9110), on a kept connection
/// or a new one, and not a body the caller writes and the library cannot take back, which is
/// told to the caller as `Stale` (`once`).
fn retry_after(e: &hyper::Error, method: &Method, reused: bool, sent: Duration) -> bool {
    if sent >= RESEND_WITHIN {
        return false;
    }
    (reused && e.is_closed()) || (is_dead(e) && idempotent(method))
}

fn tls_kind(e: &std::io::Error) -> Code {
    if let Some(inner) = e.get_ref().and_then(|i| i.downcast_ref::<rustls::Error>()) {
        return match crate::tls::classify(inner) {
            crate::tls::Kind::UnknownIssuer => Code::TlsUnknownIssuer,
            crate::tls::Kind::Expired => Code::TlsExpired,
            crate::tls::Kind::NameMismatch => Code::TlsNameMismatch,
            crate::tls::Kind::Certificate => Code::TlsCertificate,
            crate::tls::Kind::Protocol => Code::TlsProtocol,
            _ => Code::TlsFailed,
        };
    }
    Code::TlsFailed
}

fn tune(s: &TcpStream) {
    let _ = s.set_nodelay(true);
    let sock = socket2::SockRef::from(s);
    let ka = socket2::TcpKeepalive::new()
        .with_time(Duration::from_secs(60))
        .with_interval(Duration::from_secs(10))
        .with_retries(3);
    let _ = sock.set_tcp_keepalive(&ka);
    // The same 90 s as the keepalive's, for data sent that is never acknowledged (#100).
    let _ = sock.set_tcp_user_timeout(Some(Duration::from_secs(90)));
}

impl Client {
    pub fn new(settings: Settings) -> Client {
        Client { settings, pool: Mutex::new(HashMap::new()) }
    }

    fn tls_config(&self) -> Result<Arc<rustls::ClientConfig>, Fail> {
        let roots = if self.settings.roots_pem.is_empty() { roots::native() } else { roots::from_pem(&self.settings.roots_pem) }
            .map_err(|m| (Code::Config, m))?;
        let provider = crate::tls::provider();
        let mut cfg = rustls::ClientConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .map_err(|e| (Code::Config, e.to_string()))?
            .with_root_certificates(roots)
            .with_no_client_auth();
        cfg.alpn_protocols = vec![b"http/1.1".to_vec()];
        Ok(Arc::new(cfg))
    }

    /// TCP to `host:port`: resolved (timed), each address tried in turn (timed together).
    async fn tcp(&self, host: &str, port: u16, deny: Deny, t: &mut (u64, u64)) -> Result<TcpStream, Fail> {
        let started = Instant::now();
        let addrs: Vec<SocketAddr> = match host.parse::<std::net::IpAddr>() {
            Ok(ip) => vec![SocketAddr::new(ip, port)],
            Err(_) => tokio::net::lookup_host((host, port))
                .await
                .map_err(|e| (Code::Dns, format!("{host}: {e}")))?
                .collect(),
        };
        t.0 = ns(started.elapsed());
        if addrs.is_empty() {
            return Err((Code::Dns, format!("{host}: no addresses")));
        }
        let started = Instant::now();
        let mut last: Fail = (Code::ConnectFailed, String::new());
        for a in addrs {
            // The address about to be connected to, whatever form the URL or the name's answer had.
            if let Some((code, why)) = deny.refusal(a.ip()) {
                last = (code, format!("{host}: {} is {why}, which this request does not connect to", a.ip()));
                continue;
            }
            match tokio::time::timeout(self.settings.connect_timeout, TcpStream::connect(a)).await {
                Ok(Ok(s)) => {
                    tune(&s);
                    t.1 = ns(started.elapsed());
                    return Ok(s);
                }
                Ok(Err(e)) => {
                    let code = if e.kind() == std::io::ErrorKind::ConnectionRefused { Code::ConnectRefused } else { Code::ConnectFailed };
                    last = (code, format!("{a}: {e}"));
                }
                Err(_) => last = (Code::ConnectTimeout, format!("{a}: no answer within {:?}", self.settings.connect_timeout)),
            }
        }
        t.1 = ns(started.elapsed());
        Err(last)
    }

    /// The bytes of a new connection to `target`, before any protocol runs on it: through the proxy when
    /// there is one (CONNECT for https), TLS when the target is https. With the DNS and connect times,
    /// and the TLS handshake's (`UNKNOWN` where there was none). The HTTP client and the WebSocket
    /// (`ws.rs`) both connect here, so the proxy, roots, timeouts and socket options are one policy.
    pub(crate) async fn transport(&self, target: &Target, via: Option<&crate::proxy::Target>) -> Result<(Stream, (u64, u64), u64), Fail> {
        self.transport_deny(target, via, Deny::NONE).await
    }

    /// `transport` that does not connect to the addresses `deny` names. Through a proxy the proxy's
    /// address is what is connected to, so the target's is resolved here and checked as well (best
    /// effort: the proxy resolves again itself).
    pub(crate) async fn transport_deny(&self, target: &Target, via: Option<&crate::proxy::Target>, deny: Deny) -> Result<(Stream, (u64, u64), u64), Fail> {
        match self.transport_once(target, via, deny).await {
            // The system's roots may have been updated since they were read (a CA added after the
            // runner started): they are read again, at most once a minute, and the connection is
            // made once more. A certificate the new roots do not know is the same error again.
            Err((Code::TlsUnknownIssuer, _)) if self.settings.roots_pem.is_empty() && roots::refresh_after_unknown_issuer() => self.transport_once(target, via, deny).await,
            r => r,
        }
    }

    async fn transport_once(&self, target: &Target, via: Option<&crate::proxy::Target>, deny: Deny) -> Result<(Stream, (u64, u64), u64), Fail> {
        let mut t = (UNKNOWN, UNKNOWN);
        if let (Some(p), true) = (via, deny.on()) {
            // The proxy connects to the target and resolves its name itself, so what this client
            // checks is not what is connected to. An address written out is checked exactly; a name
            // is refused unless the operator trusts the proxy's own egress policy (`VIA_PROXY`).
            // One trailing dot is the same name (`127.0.0.1.`), and what proxies and curl connect to.
            let host = target.host.trim_matches(['[', ']']);
            let host = host.strip_suffix('.').unwrap_or(host);
            match host.parse::<std::net::IpAddr>().ok().or_else(|| inet_aton(host).map(std::net::IpAddr::V4)).ok_or(()) {
                Ok(ip) => {
                    if let Some((code, why)) = deny.refusal(ip) {
                        return Err((code, format!("{}: {ip} is {why}, which this request does not connect to", target.host)));
                    }
                }
                Err(_) if !deny.via_proxy() => {
                    return Err((Code::AddressViaProxy, format!("{}: the request goes through the proxy {}:{}, which resolves the name itself, so its address cannot be checked; refused (the operator opts in with RUNNER_NATIVE_ADD_VIA_PROXY=1, trusting the proxy's egress policy)", target.host, p.host, p.port)));
                }
                Err(_) => {}
            }
        }
        let mut tls_ns = UNKNOWN;
        let mut stream: Stream = match via {
            Some(p) => Box::new(self.tcp(&p.host, p.port, Deny::NONE, &mut t).await.map_err(|(c, m)| (if c == Code::Dns || c == Code::ConnectRefused || c == Code::ConnectTimeout { c } else { Code::Proxy }, format!("proxy {}:{}: {m}", p.host, p.port)))?),
            None => Box::new(self.tcp(&target.host, target.port, deny, &mut t).await?),
        };
        if let (Some(p), true) = (via, target.https) {
            // CONNECT: the tunnel to the target, whose TLS then runs inside it.
            let authority = target.authority();
            let mut req = format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n");
            if let Some(a) = &p.authorization {
                req.push_str(&format!("Proxy-Authorization: {a}\r\n"));
            }
            req.push_str("\r\n");
            stream.write_all(req.as_bytes()).await.map_err(|e| (Code::Proxy, format!("proxy: {e}")))?;
            let mut head = Vec::new();
            let mut b = [0u8; 1];
            while !head.ends_with(b"\r\n\r\n") {
                if head.len() > 8192 || stream.read(&mut b).await.map_err(|e| (Code::Proxy, format!("proxy: {e}")))? == 0 {
                    return Err((Code::Proxy, "the proxy closed or sent no valid answer to CONNECT".into()));
                }
                head.push(b[0]);
            }
            let line = String::from_utf8_lossy(head.split(|&c| c == b'\r').next().unwrap_or(b"")).to_string();
            if line.split(' ').nth(1) != Some("200") {
                return Err((Code::Proxy, format!("the proxy refused CONNECT {authority}: {line}")));
            }
        }
        if target.https {
            let started = Instant::now();
            let cfg = self.tls_config()?;
            let name = ServerName::try_from(target.host.clone()).map_err(|e| (Code::BadUrl, format!("{}: {e}", target.host)))?;
            let handshake = tokio_rustls::TlsConnector::from(cfg).connect(name, stream);
            let tls = match tokio::time::timeout(self.settings.tls_timeout, handshake).await {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => return Err((tls_kind(&e), format!("TLS to {}: {e}", target.host))),
                Err(_) => return Err((Code::Timeout, format!("TLS to {}: no handshake within {:?}", target.host, self.settings.tls_timeout))),
            };
            tls_ns = ns(started.elapsed());
            stream = Box::new(tls);
        }
        Ok((stream, t, tls_ns))
    }

    /// A new connection for `key`: through the proxy when there is one, TLS when the target is https.
    async fn connect(&self, target: &Target, via: Option<&crate::proxy::Target>, deny: Deny) -> Result<(Idle, bool), Fail> {
        let (stream, t, tls_ns) = self.transport_deny(target, via, deny).await?;
        // A read buffer of one fixed size: hyper's adaptive one grows to hundreds of KiB, and each
        // chunk of that size is a fresh mapping (musl's malloc maps what is over 128 KiB), faulted in
        // and returned for every read of a big download; 64 KiB is reused from the heap.
        let (sender, conn) = http1::Builder::new()
            .read_buf_exact_size(Some(READ_BUF))
            .handshake::<_, ReqBody>(TokioIo::new(stream))
            .await
            .map_err(|e| (Code::Protocol, format!("HTTP/1.1 handshake: {e}")))?;
        tokio::spawn(async move {
            let _ = conn.await;
        });
        Ok((Idle { sender, since: Instant::now(), dns: t.0, connect: t.1, tls: tls_ns }, false))
    }

    fn take(&self, key: &Key) -> Option<Idle> {
        let mut pool = self.pool.lock().unwrap_or_else(|e| e.into_inner());
        let list = pool.get_mut(key)?;
        while let Some(i) = list.pop() {
            if !i.sender.is_closed() && i.since.elapsed() < self.settings.idle_timeout {
                return Some(i);
            }
        }
        None
    }

    fn put(&self, key: Key, idle: Idle) {
        let mut pool = self.pool.lock().unwrap_or_else(|e| e.into_inner());
        let list = pool.entry(key).or_default();
        list.retain(|i| !i.sender.is_closed());
        if list.len() < self.settings.max_idle_per_host {
            list.push(Idle { since: Instant::now(), ..idle });
        }
    }

    /// One request to one origin, no redirects: the response's head, its body still unread.
    #[allow(clippy::too_many_arguments)]
    async fn once(&self, target: &Target, method: &Method, headers: &[(HeaderName, HeaderValue)], body: &Payload, spec: &Spec, t: &mut Timings, again: bool) -> Result<Head, Fail> {
        let via = self.settings.proxy.for_url(target.https, &target.host, target.port).cloned();
        let key = Key { https: target.https, host: target.host.clone(), port: target.port, deny: spec.deny, proxy: via.as_ref().map(|p| (p.host.clone(), p.port)) };
        let kept = if spec.fresh { None } else { self.take(&key) };
        let (mut idle, reused) = match kept {
            Some(i) => (i, true),
            None => self.connect(target, via.as_ref(), spec.deny).await?,
        };
        t.reused = reused;
        // A reused connection has no DNS, connect or TLS of its own to report.
        (t.dns, t.connect, t.tls) = if reused { (UNKNOWN, UNKNOWN, UNKNOWN) } else { (idle.dns, idle.connect, idle.tls) };

        let plain_proxy = via.is_some() && !target.https;
        let mut req = http::Request::builder().method(method.clone());
        req = req.uri(if plain_proxy { target.url() } else { target.path.clone() });
        let Some(h) = req.headers_mut() else { return Err((Code::Protocol, "the request could not be built".to_string())) };
        h.insert(header::HOST, HeaderValue::from_str(&target.authority()).map_err(|e| (Code::BadUrl, e.to_string()))?);
        h.insert(header::USER_AGENT, HeaderValue::from_str(&self.settings.user_agent).map_err(|e| (Code::Config, e.to_string()))?);
        for (n, v) in headers {
            h.insert(n.clone(), v.clone());
        }
        if plain_proxy {
            if let Some(a) = via.as_ref().and_then(|p| p.authorization.as_ref()) {
                h.insert("proxy-authorization", HeaderValue::from_str(a).map_err(|e| (Code::Config, e.to_string()))?);
            }
        }
        if !body.is_empty() || matches!(*method, Method::POST | Method::PUT | Method::PATCH) {
            h.insert(header::CONTENT_LENGTH, HeaderValue::from(body.len()));
        }
        let req = req.body(body.body()).map_err(|e| (Code::Protocol, e.to_string()))?;

        let sent = Instant::now();
        let ready = idle.sender.ready().await;
        if ready.is_err() && reused {
            // The kept connection was closed since: nothing was sent, so a new one is no repeat.
            return self.fresh(target, via.as_ref(), method, headers, body, spec, t, again).await;
        }
        ready.map_err(|e| (Code::Io, format!("connection: {e}")))?;
        let send = idle.sender.send_request(req);
        let resp = match spec.first_byte {
            Some(d) => tokio::time::timeout(d, send).await.map_err(|_| (Code::Timeout, format!("no answer within {d:?}")))?,
            None => send.await,
        };
        let resp = match resp {
            Ok(r) => r,
            // A connection that was closed, or is gone, when the request reached it, so that no
            // answer came: sent again once, on a new connection, as `retry_after` allows.
            Err(e) if !again && retry_after(&e, method, reused, sent.elapsed()) && (reused || !body.is_stream()) => {
                // A body the caller writes has been taken from it, perhaps: it sends it again.
                if body.is_stream() {
                    return Err((Code::Stale, format!("a kept connection was closed: {e}")));
                }
                return self.fresh(target, via.as_ref(), method, headers, body, spec, t, again).await;
            }
            Err(e) => return Err((Code::Io, format!("{e}"))),
        };
        t.ttfb = ns(sent.elapsed());
        let (parts, incoming) = resp.into_parts();
        let minor = if parts.version == http::Version::HTTP_10 { 0 } else { 1 };
        Ok(Head { parts, incoming, minor, key, idle })
    }

    /// The same request on a connection made now, after a kept one turned out to be closed.
    #[allow(clippy::too_many_arguments)]
    fn fresh<'a>(&'a self, target: &'a Target, via: Option<&'a crate::proxy::Target>, method: &'a Method, headers: &'a [(HeaderName, HeaderValue)], body: &'a Payload, spec: &'a Spec, t: &'a mut Timings, _again: bool) -> std::pin::Pin<Box<dyn std::future::Future<Output = Result<Head, Fail>> + Send + 'a>> {
        Box::pin(async move {
        // The pool entry for this key is dropped with the dead connection; a new one is made by
        // taking nothing: `once` with an empty pool would loop, so connect here and put it in.
        let key = Key { https: target.https, host: target.host.clone(), port: target.port, deny: spec.deny, proxy: via.map(|p| (p.host.clone(), p.port)) };
        self.pool.lock().unwrap_or_else(|e| e.into_inner()).remove(&key);
        self.once(target, method, headers, body, spec, t, true).await
        })
    }

    /// Gives the connection of a response whose body was read to its end back to the pool, unless
    /// it is one that should not be reused.
    fn recycle(&self, head: Head) {
        let keep = head.parts.version != http::Version::HTTP_10
            && !head.parts.headers.get(header::CONNECTION).is_some_and(|v| v.as_bytes().eq_ignore_ascii_case(b"close"))
            && !head.idle.sender.is_closed();
        if keep {
            self.put(head.key, head.idle);
        }
    }

    /// The whole body of `incoming`, at most `limit` bytes.
    async fn drain(incoming: &mut Incoming, limit: usize, read_idle: Option<Duration>) -> Result<Vec<u8>, Fail> {
        let mut out = Vec::new();
        loop {
            let next = incoming.frame();
            let frame = match read_idle {
                Some(d) => tokio::time::timeout(d, next).await.map_err(|_| (Code::Timeout, format!("the body stopped for {d:?}")))?,
                None => next.await,
            };
            match frame {
                None => return Ok(out),
                Some(Err(e)) => return Err((Code::Io, format!("body: {e}"))),
                Some(Ok(f)) => {
                    if let Some(d) = f.data_ref() {
                        if out.len() + d.len() > limit {
                            return Err((Code::BodyTooLarge, format!("the response is over {limit} bytes")));
                        }
                        out.extend_from_slice(d);
                    }
                }
            }
        }
    }

    pub async fn run(&self, spec: Spec) -> Result<Done, (Fail, Timings)> {
        let started = Instant::now();
        let mut t = Timings::default();
        let r = async {
            let mut head = self.follow(&spec, &mut t).await?;
            let body = Self::drain(&mut head.incoming, spec.max_response, spec.read_idle).await?;
            t.bytes_in += body.len() as u64;
            let (parts, minor) = (head.parts.clone(), head.minor);
            self.recycle(head);
            Ok::<_, Fail>((parts, body, minor))
        }
        .await;
        t.total = ns(started.elapsed());
        match r {
            Ok((parts, body, minor)) => Ok(Done { status: parts.status.as_u16(), headers: header_lines(&parts), body, minor, timings: t }),
            Err(f) => Err((f, t)),
        }
    }

    /// A request answered with its head, redirects followed: the body is read by `pump`.
    pub async fn open(&self, spec: &Spec, t: &mut Timings) -> Result<Head, Fail> {
        self.follow(spec, t).await
    }

    /// Reads the body of `head` into `down` as it arrives, at most `spec.max_response` bytes (a
    /// `usize::MAX` for none), waiting while the caller has not taken what is queued. The
    /// connection goes back to the pool when the body ended cleanly.
    pub async fn pump(&self, mut head: Head, spec: &Spec, down: &DownStream, t: &mut Timings) -> Result<(), Fail> {
        loop {
            let mut next = std::pin::pin!(head.incoming.frame());
            let waiting = async {
                // Data the reader has not been woken for is announced when the connection has
                // nothing more at once (the poll below finds nothing), not before: a wake is a
                // thread switch, and a download that outruns its reader sends many frames at a time.
                if down.has_unannounced() {
                    match std::future::poll_fn(|cx| std::task::Poll::Ready(std::future::Future::poll(next.as_mut(), cx))).await {
                        std::task::Poll::Ready(f) => f,
                        std::task::Poll::Pending => {
                            down.announce();
                            next.await
                        }
                    }
                } else {
                    next.await
                }
            };
            let frame = match spec.read_idle {
                Some(d) => tokio::time::timeout(d, waiting).await.map_err(|_| (Code::Timeout, format!("the body stopped for {d:?}")))?,
                None => waiting.await,
            };
            match frame {
                None => break,
                Some(Err(e)) => return Err((Code::Io, format!("body: {e}"))),
                Some(Ok(f)) => {
                    if let Ok(d) = f.into_data() {
                        if d.is_empty() {
                            continue;
                        }
                        t.bytes_in += d.len() as u64;
                        if t.bytes_in > spec.max_response as u64 {
                            return Err((Code::BodyTooLarge, format!("the response is over {} bytes", spec.max_response)));
                        }
                        down.push(d).await;
                    }
                }
            }
        }
        self.recycle(head);
        Ok(())
    }

    async fn follow(&self, spec: &Spec, t: &mut Timings) -> Result<Head, Fail> {
        let mut target = parse_url(&spec.url)?;
        let mut method = spec.method.clone();
        let mut headers = spec.headers.clone();
        let mut body = spec.body.clone();
        loop {
            let mut head = self.once(&target, &method, &headers, &body, spec, t, false).await?;
            let status = head.parts.status.as_u16();
            let Some(location) = head.parts.headers.get(header::LOCATION).and_then(|v| v.to_str().ok()).filter(|_| is_redirect(status)).map(str::to_string) else {
                return Ok(head);
            };
            if t.redirects >= spec.max_redirects {
                return Err((Code::TooManyRedirects, format!("more than {} redirects", spec.max_redirects)));
            }
            let next = parse_url(&resolve(&target, &location)?)?;
            if target.https && !next.https {
                return Err((Code::Protocol, "a redirect from https to http is refused".into()));
            }
            // What carries credentials stays at the origin that was given them.
            if next.origin() != target.origin() {
                for n in [header::AUTHORIZATION, header::COOKIE, header::PROXY_AUTHORIZATION] {
                    headers.retain(|(h, _)| *h != n);
                }
            }
            // 303 turns anything into GET; 301 and 302 do for POST, as browsers and curl do; 307 and
            // 308 keep the method and the body.
            if status == 303 || (matches!(status, 301 | 302) && method == Method::POST) {
                if method != Method::HEAD {
                    method = Method::GET;
                }
                body = Payload::Bytes(Bytes::new());
                headers.retain(|(h, _)| *h != header::CONTENT_TYPE && *h != header::CONTENT_LENGTH);
            } else if body.is_stream() {
                return Err((Code::Protocol, format!("a {status} redirect would send a streamed body again")));
            }
            // The redirect's own body is read (a little of it) so that its connection can be reused.
            // It is read for `REDIRECT_BODY_LIMIT` at most, whatever `read_idle` says (none: for ever): a
            // server that sends a redirect and then trickles or stalls its body must not hold the request.
            // The connection is dropped when that ends, and the redirect followed.
            let idle = spec.read_idle.map_or(REDIRECT_BODY_LIMIT, |d| d.min(REDIRECT_BODY_LIMIT));
            if let Ok(Ok(_small)) = tokio::time::timeout(REDIRECT_BODY_LIMIT, Self::drain(&mut head.incoming, 64 * 1024, Some(idle))).await {
                self.recycle(head);
            }
            target = next;
            t.redirects += 1;
        }
    }
}

/// The headers of a response as `name: value\n` lines, names lower-case.
pub fn header_lines(parts: &http::response::Parts) -> Vec<u8> {
    let mut headers = Vec::new();
    for (n, v) in parts.headers.iter() {
        headers.extend_from_slice(n.as_str().as_bytes());
        headers.extend_from_slice(b": ");
        headers.extend_from_slice(v.as_bytes());
        headers.push(b'\n');
    }
    headers
}

/// Header lines `Name: value\n...` as the caller sends them.
pub fn parse_headers(lines: &[u8]) -> Result<Vec<(HeaderName, HeaderValue)>, Fail> {
    let mut out = Vec::new();
    for line in lines.split(|&b| b == b'\n').filter(|l| !l.is_empty()) {
        let colon = line.iter().position(|&b| b == b':').ok_or((Code::BadUrl, "a header without a colon".to_string()))?;
        let (name, rest) = line.split_at_checked(colon).unwrap_or((line, &[]));
        let name = HeaderName::from_bytes(name).map_err(|e| (Code::BadUrl, format!("header name: {e}")))?;
        let value = HeaderValue::from_bytes(rest.get(1..).unwrap_or(&[]).trim_ascii()).map_err(|e| (Code::BadUrl, format!("header value: {e}")))?;
        out.push((name, value));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_url_in_a_message_keeps_its_host_and_nothing_after() {
        assert_eq!(origin_of("https://acct.blob.core.windows.net/c/b?sig=SECRET&se=1"), "https://acct.blob.core.windows.net");
        assert_eq!(origin_of("wss://user:pw@feed.example:8443/x/TOKEN"), "wss://feed.example:8443");
        assert_eq!(origin_of("example.com/a?sig=SECRET"), "example.com");
        assert_eq!(origin_of("h.example/a?sig=SECRET&next=https://x"), "h.example");
        assert_eq!(origin_of("h.example?next=https://u:p@x/SECRET"), "h.example");
        let Err((_, m)) = parse_url("ftp://h.example/p?sig=SECRET") else { panic!("ftp parsed") };
        assert!(!m.contains("SECRET") && m.contains("ftp://h.example"), "{m}");
    }
    use rcgen::{BasicConstraints, CertificateParams, DnType, IsCa, KeyPair, KeyUsagePurpose, SanType};
    use rustls::pki_types::PrivateKeyDer;
    use std::sync::atomic::{AtomicU32, Ordering};
    use tokio::io::{AsyncBufReadExt, BufReader};
    use tokio::net::TcpListener;

    struct Server {
        port: u16,
        accepts: Arc<AtomicU32>,
        hits: Arc<AtomicU32>,
        /// Delays before the TLS handshake starts and before a response, for the timing tests.
        ca_pem: String,
    }

    struct Opts {
        tls: bool,
        tls_delay: Duration,
        reply_delay: Duration,
        names: Vec<&'static str>,
        /// Requests to /drop so far: each is read to its end and the connection closed unanswered,
        /// as a server that did the work and went away.
        hits: Arc<AtomicU32>,
    }

    fn opts() -> Opts {
        Opts { tls: false, tls_delay: Duration::ZERO, reply_delay: Duration::ZERO, names: vec!["localhost", "127.0.0.1"], hits: Arc::new(AtomicU32::new(0)) }
    }

    fn tls_acceptor(names: &[&str]) -> (tokio_rustls::TlsAcceptor, String) {
        let mut p = CertificateParams::new(vec![]).unwrap();
        static N: AtomicU32 = AtomicU32::new(0);
        p.distinguished_name.push(DnType::CommonName, format!("test CA {}", N.fetch_add(1, Ordering::SeqCst)));
        p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
        p.key_usages = vec![KeyUsagePurpose::KeyCertSign];
        let ca_key = KeyPair::generate().unwrap();
        let ca = p.self_signed(&ca_key).unwrap();
        let issuer = rcgen::Issuer::new(p, ca_key);
        let mut lp = CertificateParams::new(vec![]).unwrap();
        lp.subject_alt_names = names
            .iter()
            .map(|n| match n.parse::<std::net::IpAddr>() {
                Ok(ip) => SanType::IpAddress(ip),
                Err(_) => SanType::DnsName((*n).try_into().unwrap()),
            })
            .collect();
        lp.extended_key_usages = vec![rcgen::ExtendedKeyUsagePurpose::ServerAuth];
        let k = KeyPair::generate().unwrap();
        let cert = lp.signed_by(&k, &issuer).unwrap();
        let cfg = rustls::ServerConfig::builder_with_provider(crate::tls::provider())
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.der().clone()], PrivateKeyDer::try_from(k.serialize_der()).unwrap())
            .unwrap();
        (tokio_rustls::TlsAcceptor::from(Arc::new(cfg)), ca.pem())
    }

    /// Reads one request: its line, its headers (lower-case names) and its body.
    async fn read_request<S: AsyncRead + Unpin>(r: &mut BufReader<S>) -> Option<(String, String, Vec<(String, String)>, Vec<u8>)> {
        let mut line = String::new();
        if r.read_line(&mut line).await.ok()? == 0 {
            return None;
        }
        let mut parts = line.split_whitespace();
        let (m, p) = (parts.next()?.to_string(), parts.next()?.to_string());
        let mut headers = Vec::new();
        loop {
            let mut h = String::new();
            r.read_line(&mut h).await.ok()?;
            let h = h.trim_end();
            if h.is_empty() {
                break;
            }
            let (n, v) = h.split_once(':')?;
            headers.push((n.to_ascii_lowercase(), v.trim().to_string()));
        }
        let len: usize = headers.iter().find(|(n, _)| n == "content-length").and_then(|(_, v)| v.parse().ok()).unwrap_or(0);
        let mut body = vec![0u8; len];
        r.read_exact(&mut body).await.ok()?;
        Some((m, p, headers, body))
    }

    async fn serve_conn<S: AsyncRead + AsyncWrite + Unpin>(stream: S, o: Arc<Opts>, port: u16) {
        let mut r = BufReader::new(stream);
        while let Some((m, p, h, body)) = read_request(&mut r).await {
            tokio::time::sleep(o.reply_delay).await;
            let auth = h.iter().find(|(n, _)| n == "authorization").map(|(_, v)| v.as_str()).unwrap_or("-");
            let ua = h.iter().find(|(n, _)| n == "user-agent").map(|(_, v)| v.as_str()).unwrap_or("-");
            let (status, extra, body): (&str, String, Vec<u8>) = match p.as_str() {
                "/echo" => ("200 OK", String::new(), format!("{m} {auth} {} ua={ua}", String::from_utf8_lossy(&body)).into_bytes()),
                "/same" => ("302 Found", format!("Location: http://127.0.0.1:{port}/echo\r\n"), vec![]),
                "/other" => ("302 Found", format!("Location: http://localhost:{port}/echo\r\n"), vec![]),
                "/relative" => ("302 Found", "Location: /echo\r\n".into(), vec![]),
                "/see-other" => ("303 See Other", "Location: /echo\r\n".into(), vec![]),
                "/temporary" => ("307 Temporary Redirect", "Location: /echo\r\n".into(), vec![]),
                "/loop" => ("302 Found", "Location: /loop\r\n".into(), vec![]),
                "/to-metadata" => ("302 Found", "Location: http://169.254.169.254/latest/meta-data/\r\n".into(), vec![]),
                "/to-mapped" => ("302 Found", "Location: http://[::ffff:169.254.169.254]/\r\n".into(), vec![]),
                "/to-short-loopback" => ("302 Found", "Location: http://127.1:1/\r\n".into(), vec![]),
                "/to-http" => ("302 Found", format!("Location: http://127.0.0.1:{port}/echo\r\n"), vec![]),
                "/redirect-stall" => {
                    // A redirect that promises a body and sends none.
                    let _ = r.get_mut().write_all(b"HTTP/1.1 302 Found\r\nLocation: /echo\r\nContent-Length: 1000\r\n\r\n").await;
                    continue;
                }
                "/big" => ("200 OK", String::new(), vec![b'x'; 100_000]),
                "/close" => ("200 OK", "Connection: close\r\n".into(), b"bye".to_vec()),
                "/nothing" => ("204 No Content", String::new(), vec![]),
                "/drop" => {
                    o.hits.fetch_add(1, Ordering::SeqCst);
                    break;
                }
                _ => ("404 Not Found", String::new(), b"{\"message\":\"Not Found\"}".to_vec()),
            };
            let head = format!("HTTP/1.1 {status}\r\n{extra}Content-Length: {}\r\nX-Test: a\r\n\r\n", body.len());
            let w = r.get_mut();
            if status.starts_with("204") {
                let _ = w.write_all(b"HTTP/1.1 204 No Content\r\n\r\n").await;
            } else {
                let _ = w.write_all(head.as_bytes()).await;
                let _ = w.write_all(&body).await;
            }
            let _ = w.flush().await;
            if p == "/close" {
                break;
            }
        }
    }

    async fn server(o: Opts) -> Server {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = l.local_addr().unwrap().port();
        let accepts = Arc::new(AtomicU32::new(0));
        let (acceptor, ca_pem) = tls_acceptor(&o.names);
        let hits = o.hits.clone();
        let o = Arc::new(o);
        let n = accepts.clone();
        tokio::spawn(async move {
            loop {
                let Ok((s, _)) = l.accept().await else { return };
                n.fetch_add(1, Ordering::SeqCst);
                let (o, acceptor) = (o.clone(), acceptor.clone());
                tokio::spawn(async move {
                    if o.tls {
                        // The delay runs from the ClientHello's arrival, not from the accept: the client
                        // measures from just before it sends it, and a client stalled between the connect
                        // and that point (a loaded machine) would otherwise find the delay already spent
                        // and measure only the handshake's round trips.
                        let _ = s.peek(&mut [0u8; 1]).await;
                        tokio::time::sleep(o.tls_delay).await;
                        if let Ok(t) = acceptor.accept(s).await {
                            serve_conn(t, o, port).await;
                        }
                    } else {
                        serve_conn(s, o, port).await;
                    }
                });
            }
        });
        Server { port, accepts, hits, ca_pem }
    }

    fn client(roots: &str, proxy: Proxy) -> Client {
        Client::new(Settings {
            user_agent: "zr-test/1".into(),
            connect_timeout: Duration::from_secs(5),
            tls_timeout: Duration::from_secs(5),
            idle_timeout: Duration::from_secs(30),
            max_idle_per_host: 4,
            proxy,
            roots_pem: roots.as_bytes().to_vec(),
        })
    }

    fn spec(method: Method, url: String) -> Spec {
        Spec { method, url, headers: vec![], body: Payload::Bytes(Bytes::new()), max_redirects: 3, max_response: 1 << 20, first_byte: None, read_idle: None, fresh: false, deny: Deny::NONE }
    }

    fn auth() -> Vec<(HeaderName, HeaderValue)> {
        vec![(header::AUTHORIZATION, HeaderValue::from_static("Bearer t0k"))]
    }

    fn text(d: &Done) -> String {
        String::from_utf8_lossy(&d.body).into_owned()
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn get_post_user_agent_headers_and_a_kept_connection() {
        let s = server(opts()).await;
        let c = client("", Proxy::default());
        let url = |p: &str| format!("http://127.0.0.1:{}{p}", s.port);
        let d = c.run(spec(Method::GET, url("/echo"))).await.ok().unwrap();
        assert_eq!((d.status, text(&d).as_str()), (200, "GET -  ua=zr-test/1"));
        assert!(String::from_utf8_lossy(&d.headers).contains("x-test: a\n"));
        assert!(!d.timings.reused);
        // The second request rides the first one's connection, which has no DNS or connect of its own.
        let mut sp = spec(Method::POST, url("/echo"));
        sp.headers = auth();
        sp.body = Payload::Bytes(Bytes::from_static(b"payload"));
        let d = c.run(sp).await.ok().unwrap();
        assert_eq!(text(&d), "POST Bearer t0k payload ua=zr-test/1");
        assert!(d.timings.reused && d.timings.connect == UNKNOWN && d.timings.dns == UNKNOWN);
        assert_eq!(s.accepts.load(Ordering::SeqCst), 1);
        // 204, 404 with a body, and a response that closes the connection: the next one is new.
        assert_eq!(c.run(spec(Method::GET, url("/nothing"))).await.ok().unwrap().status, 204);
        let d = c.run(spec(Method::GET, url("/missing"))).await.ok().unwrap();
        assert_eq!((d.status, text(&d).as_str()), (404, "{\"message\":\"Not Found\"}"));
        assert_eq!(c.run(spec(Method::GET, url("/close"))).await.ok().unwrap().status, 200);
        let d = c.run(spec(Method::GET, url("/echo"))).await.ok().unwrap();
        assert!(!d.timings.reused);
        assert_eq!(s.accepts.load(Ordering::SeqCst), 2);
    }

    /// A kept connection whose server reads a request and closes it without a word: the server may
    /// have done what the request asked. Only a method that may be repeated is sent again.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_request_the_server_may_have_acted_on_is_sent_again_only_if_its_method_is_idempotent() {
        let url = |s: &Server, p: &str| format!("http://127.0.0.1:{}{p}", s.port);
        for (method, again) in [(Method::POST, false), (Method::PATCH, false), (Method::GET, true), (Method::PUT, true), (Method::DELETE, true)] {
            let s = server(opts()).await;
            let c = client("", Proxy::default());
            // The first request leaves a kept connection, which the second one rides.
            c.run(spec(Method::GET, url(&s, "/echo"))).await.ok().unwrap();
            let mut sp = spec(method.clone(), url(&s, "/drop"));
            sp.body = Payload::Bytes(Bytes::from_static(b"create"));
            let r = c.run(sp).await;
            assert!(r.is_err(), "{method}: the server never answers");
            let (hits, accepts) = (s.hits.load(Ordering::SeqCst), s.accepts.load(Ordering::SeqCst));
            // Sent again once, on a new connection, or not at all.
            assert_eq!((hits, accepts), if again { (2, 2) } else { (1, 1) }, "{method}");
        }
    }

    /// A limit of 0 is no body at all, not no limit.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_response_limit_of_zero_allows_no_body() {
        let s = server(opts()).await;
        let c = client("", Proxy::default());
        let url = |p: &str| format!("http://127.0.0.1:{}{p}", s.port);
        let mut sp = spec(Method::GET, url("/echo"));
        sp.max_response = 0;
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::BodyTooLarge));
        let mut sp = spec(Method::GET, url("/nothing"));
        sp.max_response = 0;
        assert_eq!(c.run(sp).await.ok().unwrap().status, 204);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn redirects_keep_credentials_at_their_origin_only() {
        let s = server(opts()).await;
        let c = client("", Proxy::default());
        let url = |h: &str, p: &str| format!("http://{h}:{}{p}", s.port);
        let go = |p: &'static str| {
            let mut sp = spec(Method::GET, url("127.0.0.1", p));
            sp.headers = auth();
            c.run(sp)
        };
        // Same origin (also through a relative Location): the token goes along.
        assert_eq!(text(&go("/same").await.ok().unwrap()), "GET Bearer t0k  ua=zr-test/1");
        assert_eq!(text(&go("/relative").await.ok().unwrap()), "GET Bearer t0k  ua=zr-test/1");
        // Another host name (localhost): it does not.
        let d = go("/other").await.ok().unwrap();
        assert_eq!(text(&d), "GET -  ua=zr-test/1");
        assert_eq!(d.timings.redirects, 1);
        // 303 makes a POST a GET without its body; 307 keeps both.
        let mut sp = spec(Method::POST, url("127.0.0.1", "/see-other"));
        sp.body = Payload::Bytes(Bytes::from_static(b"data"));
        assert_eq!(text(&c.run(sp).await.ok().unwrap()), "GET -  ua=zr-test/1");
        let mut sp = spec(Method::POST, url("127.0.0.1", "/temporary"));
        sp.body = Payload::Bytes(Bytes::from_static(b"data"));
        assert_eq!(text(&c.run(sp).await.ok().unwrap()), "POST - data ua=zr-test/1");
        // A loop ends at the limit, with its own error; 0 redirects returns the 302 itself.
        let Err(((code, _), t)) = c.run(spec(Method::GET, url("127.0.0.1", "/loop"))).await else { panic!() };
        assert_eq!((code, t.redirects), (Code::TooManyRedirects, 3));
        let mut sp = spec(Method::GET, url("127.0.0.1", "/same"));
        sp.max_redirects = 0;
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::TooManyRedirects));
    }

    fn ip(s: &str) -> std::net::IpAddr {
        s.parse().unwrap()
    }

    #[test]
    fn refusal_tells_private_from_always() {
        let d = Deny::bits(Deny::LOCAL.bits | Deny::PRIVATE);
        assert_eq!(d.refusal(ip("10.0.0.1")).map(|r| r.0), Some(Code::AddressPrivate));
        assert_eq!(d.refusal(ip("fd7a:115c:a1e0::1")).map(|r| r.0), Some(Code::AddressPrivate));
        assert_eq!(d.refusal(ip("127.0.0.1")).map(|r| r.0), Some(Code::AddressRefused));
        assert_eq!(d.refusal(ip("169.254.169.254")).map(|r| r.0), Some(Code::AddressRefused));
        assert_eq!(d.refusal(ip("8.8.8.8")), None);
    }

    #[test]
    fn inet_aton_reads_the_numeric_shorthands() {
        for (host, want) in [("127.1", "127.0.0.1"), ("2130706433", "127.0.0.1"), ("0x7f.1", "127.0.0.1"), ("0177.0.0.1", "127.0.0.1"), ("0x7f000001", "127.0.0.1"), ("169.254.43518", "169.254.169.254"), ("0", "0.0.0.0"), ("1.2.3.4", "1.2.3.4")] {
            assert_eq!(super::inet_aton(host), Some(want.parse().unwrap()), "{host}");
        }
        for name in ["metadata.example", "1.2.3.4.5", "256.1.1.1", "1.2.3.99999999", "0x", "08", "", "a.1"] {
            assert_eq!(super::inet_aton(name), None, "{name}");
        }
    }

    #[test]
    fn deny_classifies_every_form_of_a_refused_address() {
        let local = Deny::LOCAL;
        for refused in [
            "127.0.0.1", "127.255.255.254", "0.0.0.0", "0.1.2.3", "169.254.169.254", "169.254.0.1", "::1", "::", "fe80::1", "febf::1",
            // embedded IPv4: mapped, compatible, NAT64, 6to4
            "::ffff:127.0.0.1", "::ffff:169.254.169.254", "::127.0.0.1", "::a9fe:a9fe", "64:ff9b::7f00:1", "64:ff9b::a9fe:a9fe", "2002:7f00:1::", "2002:a9fe:a9fe::1",
            // the metadata list, the benchmarking range, IETF assignments, NAT64 local-use: always
            "fd00:ec2::254", "100.100.100.200", "168.63.129.16", "192.0.0.192", "192.0.0.1", "198.18.0.1", "198.19.255.255", "64:ff9b:1::1", "::ffff:100.100.100.200", "64:ff9b::6464:64c8",
        ] {
            assert!(local.refuses(ip(refused)).is_some(), "{refused} must be refused");
        }
        for allowed in ["93.184.216.34", "1.1.1.1", "2606:4700::1111", "10.0.0.1", "192.168.1.1", "100.64.0.1", "::ffff:8.8.8.8", "64:ff9b::808:808", "2002:808:808::1", "fec0::1"] {
            assert!(local.refuses(ip(allowed)).is_none(), "{allowed} is not local");
        }
        // The private set: RFC1918, CGNAT (tailnets), unique-local (the EC2 IPv6 metadata address is one).
        let all = Deny::bits(Deny::LOCAL.bits | Deny::PRIVATE);
        for refused in ["10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1", "100.64.0.1", "100.127.255.255", "fd7a:115c:a1e0::1", "::ffff:10.1.1.1", "64:ff9b::a00:1", "::ffff:100.100.100.100"] {
            assert!(all.refuses(ip(refused)).is_some(), "{refused} must be refused");
        }
        for allowed in ["172.15.255.255", "172.32.0.1", "100.63.255.255", "100.128.0.1", "8.8.8.8", "2606:4700::1111"] {
            assert!(all.refuses(ip(allowed)).is_none(), "{allowed} is public");
        }
        assert!(Deny::NONE.refuses(ip("127.0.0.1")).is_none());
        // The runner's own subnet and a Docker bridge, refused even when the private ranges are allowed.
        let ranges = Deny::LOCAL.with_ranges("10.211.0.0/16,172.17.0.0/16");
        for refused in ["10.211.1.3", "10.211.255.255", "172.17.0.2", "::ffff:10.211.0.1"] {
            assert!(ranges.refuses(ip(refused)).is_some(), "{refused} must be refused");
        }
        for allowed in ["10.212.0.1", "172.18.0.1", "192.168.1.1", "10.0.0.1"] {
            assert!(ranges.refuses(ip(allowed)).is_none(), "{allowed} is allowed with the private ranges");
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn deny_refuses_the_connected_address_of_every_hop_and_any_written_form() {
        let s = server(opts()).await;
        let c = client("", Proxy::default());
        // Loopback is the test server's own address: a request that refuses it never reaches it.
        let mut sp = spec(Method::GET, format!("http://127.0.0.1:{}/echo", s.port));
        sp.deny = Deny::LOCAL;
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::AddressRefused));
        assert_eq!(s.hits.load(Ordering::SeqCst), 0, "nothing reached the server");
        assert_eq!(s.accepts.load(Ordering::SeqCst), 0, "not even a TCP connection was made");
        // Other written forms of 127.0.0.1 (the C library's inet_aton forms) and a name for it.
        for host in ["127.1", "2130706433", "0x7f.1", "0177.0.0.1", "localhost", "[::1]", "[::ffff:7f00:1]", "0"] {
            let mut sp = spec(Method::GET, format!("http://{host}:{}/echo", s.port));
            sp.deny = Deny::LOCAL;
            let Err(((code, m), _)) = c.run(sp).await else { panic!("{host} must not connect") };
            assert_eq!(code, Code::AddressRefused, "{host}: {m}");
        }
        assert_eq!((s.hits.load(Ordering::SeqCst), s.accepts.load(Ordering::SeqCst)), (0, 0));
        // A hop that is allowed (loopback not refused here) redirecting to link-local, to a mapped
        // form of it, or to 127.1: refused at the second hop, with the first one counted.
        for path in ["/to-metadata", "/to-mapped"] {
            let mut sp = spec(Method::GET, format!("http://127.0.0.1:{}{path}", s.port));
            sp.deny = Deny::bits(Deny::LINK_LOCAL);
            let Err(((code, m), t)) = c.run(sp).await else { panic!("{path} must be refused") };
            assert_eq!((code, t.redirects), (Code::AddressRefused, 1), "{path}: {m}");
            assert!(m.contains("link-local"), "{m}");
        }
        let mut sp = spec(Method::GET, format!("http://127.0.0.1:{}/to-short-loopback", s.port));
        sp.deny = Deny::bits(Deny::LOOPBACK);
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::AddressRefused));
        // The same chain without the flag still follows (the redirect to 169.254.169.254 would time out,
        // so only its refusal is asserted for the denying clients above); a plain request is unaffected.
        let d = c.run(spec(Method::GET, format!("http://127.0.0.1:{}/echo", s.port))).await.ok().unwrap();
        assert_eq!(d.status, 200);
        // The pool works for requests that do not deny: the second one reuses the connection.
        let d = c.run(spec(Method::GET, format!("http://127.0.0.1:{}/echo", s.port))).await.ok().unwrap();
        assert_eq!(d.status, 200);
        assert!(d.timings.reused, "the second request reused the kept connection");
        let accepted = s.accepts.load(Ordering::SeqCst);
        // A connection kept for a request without the denial is not used by one with it.
        let mut sp = spec(Method::GET, format!("http://127.0.0.1:{}/echo", s.port));
        sp.deny = Deny::LOCAL;
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::AddressRefused));
        assert_eq!(s.accepts.load(Ordering::SeqCst), accepted, "the kept connection was not used, and none was made");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn deny_through_a_proxy_fails_closed_for_names_and_checks_written_addresses() {
        let s = server(opts()).await;
        // A proxy that is never reached: nothing may connect to it for a refused request.
        let proxy = server(opts()).await;
        let p = Proxy::new(&format!("http://127.0.0.1:{}", proxy.port), "", "");
        let c = client("", p);
        let mut sp = spec(Method::GET, "http://metadata.example/latest".to_string());
        sp.deny = Deny::bits(Deny::LINK_LOCAL);
        let Err(((code, m), _)) = c.run(sp).await else { panic!("a name through a proxy must be refused") };
        assert_eq!(code, Code::AddressViaProxy);
        assert!(m.contains(&format!("127.0.0.1:{}", proxy.port)) && m.contains("RUNNER_NATIVE_ADD_VIA_PROXY"), "{m}");
        // An address written out is checked exactly, whatever the proxy would do with it.
        let mut sp = spec(Method::GET, "http://169.254.169.254/latest".to_string());
        sp.deny = Deny::bits(Deny::LINK_LOCAL | Deny::VIA_PROXY);
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::AddressRefused));
        // Numeric shorthands are addresses, not names, even with the opt-in.
        for host in ["127.1", "2130706433", "0x7f.1", "0177.0.0.1", "0xa9fea9fe", "169.254.169.254.", "127.0.0.1.", "127.1.", "[::1]"] {
            let mut sp = spec(Method::GET, format!("http://{host}/x"));
            sp.deny = Deny::bits(Deny::LOCAL.bits | Deny::VIA_PROXY);
            assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::AddressRefused), "{host}");
        }
        assert_eq!((proxy.accepts.load(Ordering::SeqCst), s.accepts.load(Ordering::SeqCst)), (0, 0), "the proxy was never connected to");
        // With the operator's opt-in a name goes through the proxy (trusting its own egress policy).
        let mut sp = spec(Method::GET, "http://metadata.example/echo".to_string());
        sp.deny = Deny::bits(Deny::LINK_LOCAL | Deny::VIA_PROXY);
        let r = c.run(sp).await;
        assert!(r.is_ok() || r.err().map(|e| e.0 .0) != Some(Code::AddressViaProxy));
        assert!(proxy.accepts.load(Ordering::SeqCst) >= 1, "the opt-in reached the proxy");
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn a_redirect_whose_body_never_comes_is_followed_after_the_bound_not_waited_for() {
        let s = server(opts()).await;
        let c = client("", Proxy::default());
        let started = Instant::now();
        // read_idle is none (no limit asked): the redirect's body is still bounded.
        let d = c.run(spec(Method::GET, format!("http://127.0.0.1:{}/redirect-stall", s.port))).await.ok().unwrap();
        assert_eq!(text(&d), "GET -  ua=zr-test/1");
        assert_eq!(d.timings.redirects, 1);
        assert!(started.elapsed() < Duration::from_secs(10), "{:?}", started.elapsed());
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn tls_trusts_the_given_roots_and_says_why_it_does_not() {
        let s = server(Opts { tls: true, ..opts() }).await;
        let url = format!("https://localhost:{}/echo", s.port);
        let d = client(&s.ca_pem, Proxy::default()).run(spec(Method::GET, url.clone())).await.ok().unwrap();
        assert_eq!(text(&d), "GET -  ua=zr-test/1");
        assert!(d.timings.tls != UNKNOWN);
        // An address the certificate names.
        let d = client(&s.ca_pem, Proxy::default()).run(spec(Method::GET, format!("https://127.0.0.1:{}/echo", s.port))).await;
        assert!(d.is_ok());
        // Another CA's roots: unknown issuer.
        let other = server(Opts { tls: true, ..opts() }).await;
        let Err(((code, m), _)) = client(&other.ca_pem, Proxy::default()).run(spec(Method::GET, url)).await else { panic!() };
        assert_eq!(code, Code::TlsUnknownIssuer, "{m}");
        // A name the certificate does not have.
        let names = server(Opts { tls: true, names: vec!["db.example"], ..opts() }).await;
        let Err(((code, _), _)) = client(&names.ca_pem, Proxy::default()).run(spec(Method::GET, format!("https://localhost:{}/echo", names.port))).await else { panic!() };
        assert_eq!(code, Code::TlsNameMismatch);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn each_phase_is_measured_where_it_happens() {
        let s = server(Opts { tls: true, tls_delay: Duration::from_millis(150), reply_delay: Duration::from_millis(100), ..opts() }).await;
        let c = client(&s.ca_pem, Proxy::default());
        let d = c.run(spec(Method::GET, format!("https://localhost:{}/echo", s.port))).await.ok().unwrap();
        let t = d.timings;
        let ms = |n: u64| n as f64 / 1e6;
        // The handshake waited 150 ms before the server began it; the answer 100 ms after the request.
        assert!((150.0..400.0).contains(&ms(t.tls)), "tls {} ms", ms(t.tls));
        assert!((100.0..300.0).contains(&ms(t.ttfb)), "ttfb {} ms", ms(t.ttfb));
        // Connect is the loopback's: small, and neither delay is counted in it. DNS is measured, but
        // its length is the host's resolver's (a hosted runner took 600 ms for localhost), so no
        // bound: the two windows above already show the delays were not counted in it.
        assert!(t.dns != UNKNOWN, "dns not measured");
        assert!(ms(t.connect) < 50.0, "connect {} ms", ms(t.connect));
        assert!(ms(t.total) >= ms(t.tls) + ms(t.ttfb));
        assert!(ms(t.total) < ms(t.dns) + ms(t.connect) + ms(t.tls) + ms(t.ttfb) + 100.0);
        // The next one rides the same connection: no phase of its own but the first byte.
        let d = c.run(spec(Method::GET, format!("https://localhost:{}/echo", s.port))).await.ok().unwrap();
        assert!(d.timings.reused && d.timings.tls == UNKNOWN && d.timings.ttfb != UNKNOWN);
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn sockets_have_nodelay_keepalive_and_a_limit_on_unacked_data() {
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let s = TcpStream::connect(l.local_addr().unwrap()).await.unwrap();
        tune(&s);
        assert!(s.nodelay().unwrap());
        let sock = socket2::SockRef::from(&s);
        assert!(sock.keepalive().unwrap());
        assert_eq!(sock.tcp_user_timeout().unwrap(), Some(Duration::from_secs(90)));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn limits_and_timeouts_end_a_request_with_their_own_error() {
        let s = server(Opts { reply_delay: Duration::from_millis(400), ..opts() }).await;
        let c = client("", Proxy::default());
        let url = |p: &str| format!("http://127.0.0.1:{}{p}", s.port);
        let mut sp = spec(Method::GET, url("/echo"));
        sp.first_byte = Some(Duration::from_millis(100));
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::Timeout));
        let fast = server(opts()).await;
        let mut sp = spec(Method::GET, format!("http://127.0.0.1:{}/big", fast.port));
        sp.max_response = 1000;
        assert_eq!(c.run(sp).await.err().map(|e| e.0 .0), Some(Code::BodyTooLarge));
        // Nothing listens there.
        let free = TcpListener::bind("127.0.0.1:0").await.unwrap().local_addr().unwrap().port();
        assert_eq!(c.run(spec(Method::GET, format!("http://127.0.0.1:{free}/"))).await.err().map(|e| e.0 .0), Some(Code::ConnectRefused));
        assert_eq!(c.run(spec(Method::GET, "ftp://x/".into())).await.err().map(|e| e.0 .0), Some(Code::BadUrl));
        let r = client("", Proxy::default()).run(spec(Method::GET, "http://no-such-host.invalid/".into())).await;
        assert_eq!(r.err().map(|e| e.0 .0), Some(Code::Dns));
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn proxies_carry_http_requests_and_tunnel_https_ones() {
        // The proxy: reads a request or a CONNECT, forwards it to the origin it names, and counts.
        let origin = server(Opts { tls: true, names: vec!["origin.test"], ..opts() }).await;
        let plain = server(opts()).await;
        let l = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let pport = l.local_addr().unwrap().port();
        let seen: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let log = seen.clone();
        let (oport, pport_plain) = (origin.port, plain.port);
        tokio::spawn(async move {
            loop {
                let Ok((mut s, _)) = l.accept().await else { return };
                let log = log.clone();
                tokio::spawn(async move {
                    let mut head = Vec::new();
                    let mut b = [0u8; 1];
                    while !head.ends_with(b"\r\n\r\n") {
                        if s.read(&mut b).await.unwrap_or(0) == 0 {
                            return;
                        }
                        head.push(b[0]);
                    }
                    let text = String::from_utf8_lossy(&head).to_string();
                    let first = text.lines().next().unwrap_or("").to_string();
                    log.lock().unwrap().push(format!("{first} | {}", text.lines().filter(|l| l.to_ascii_lowercase().starts_with("proxy-authorization")).collect::<String>()));
                    if first.starts_with("CONNECT") {
                        let Ok(mut up) = TcpStream::connect(("127.0.0.1", oport)).await else { return };
                        let _ = s.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await;
                        let _ = tokio::io::copy_bidirectional(&mut s, &mut up).await;
                    } else {
                        // An absolute-form request: forwarded to the plain origin as an origin-form one.
                        let Ok(mut up) = TcpStream::connect(("127.0.0.1", pport_plain)).await else { return };
                        let rewritten = text.replacen(&first, "GET /echo HTTP/1.1", 1);
                        let _ = up.write_all(rewritten.as_bytes()).await;
                        let _ = tokio::io::copy_bidirectional(&mut s, &mut up).await;
                    }
                });
            }
        });
        let proxy = Proxy::new(&format!("http://u:p@127.0.0.1:{pport}"), &format!("http://u:p@127.0.0.1:{pport}"), "");
        let c = client(&origin.ca_pem, proxy);
        // https: a CONNECT to the origin's name, then TLS inside it.
        let d = c.run(spec(Method::GET, format!("https://origin.test:{}/echo", origin.port))).await;
        let d = d.ok().unwrap();
        assert_eq!(text(&d), "GET -  ua=zr-test/1");
        // http: the request line is absolute-form and the proxy's credentials ride in the head.
        let d = c.run(spec(Method::GET, format!("http://origin.test:{}/echo", plain.port))).await.ok().unwrap();
        assert_eq!(d.status, 200);
        let seen = seen.lock().unwrap().clone();
        let auth = format!("proxy-authorization: Basic {}", crate::proxy::base64(b"u:p"));
        assert_eq!(seen[0], format!("CONNECT origin.test:{} HTTP/1.1 | Proxy-Authorization: Basic {}", origin.port, crate::proxy::base64(b"u:p")), "{seen:?}");
        assert!(seen[1].starts_with(&format!("GET http://origin.test:{}/echo HTTP/1.1", plain.port)) && seen[1].ends_with(&auth), "{seen:?}");
        // A proxy that refuses CONNECT is its own error.
        let refuse = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let rport = refuse.local_addr().unwrap().port();
        tokio::spawn(async move {
            while let Ok((mut s, _)) = refuse.accept().await {
                tokio::spawn(async move {
                    let mut buf = [0u8; 512];
                    let _ = s.read(&mut buf).await;
                    let _ = s.write_all(b"HTTP/1.1 403 Forbidden\r\n\r\n").await;
                });
            }
        });
        let c = client(&origin.ca_pem, Proxy::new("", &format!("http://127.0.0.1:{rport}"), ""));
        let Err(((code, m), _)) = c.run(spec(Method::GET, "https://origin.test:1/".into())).await else { panic!() };
        assert_eq!(code, Code::Proxy, "{m}");
    }

    #[test]
    fn a_tls_failure_of_the_link_is_told_from_one_the_peer_broke_for_good() {
        let wrap = |e: rustls::Error| std::io::Error::other(e);
        // An alert of the server's own trouble, or the connection going in the handshake: a flaky
        // network's, tried again by callers.
        assert_eq!(tls_kind(&wrap(rustls::Error::AlertReceived(rustls::AlertDescription::InternalError))), Code::TlsFailed);
        assert_eq!(tls_kind(&std::io::Error::from(std::io::ErrorKind::UnexpectedEof)), Code::TlsFailed);
        // No shared version or cipher (a handshake_failure or protocol_version alert from the server
        // too: the same hello gets the same answer on every try), or garbage records: not.
        assert_eq!(tls_kind(&wrap(rustls::Error::AlertReceived(rustls::AlertDescription::HandshakeFailure))), Code::TlsProtocol);
        assert_eq!(tls_kind(&wrap(rustls::Error::General("no shared cipher".into()))), Code::TlsProtocol);
        assert_eq!(tls_kind(&wrap(rustls::Error::PeerIncompatible(rustls::PeerIncompatible::Tls12NotOffered))), Code::TlsProtocol);
    }
}
