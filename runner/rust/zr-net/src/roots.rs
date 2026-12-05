//! The trusted roots, loaded once and shared by every connection: the system's (the bundle
//! `SSL_CERT_FILE` names, or `SSL_CERT_DIR`, or the usual system paths), kept for an hour and then
//! read again, so a bundle that was updated reaches a runner that has run for weeks. A PEM given
//! by the caller (`sslrootcert`) replaces them, as libpq's does.
use rustls::pki_types::{pem::PemObject, CertificateDer};
use rustls::RootCertStore;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const KEEP: Duration = Duration::from_secs(3600);
/// The least time between two reads of the bundle that a certificate unknown to the roots may cause: a server
/// that presents a chain nobody trusts must not make every handshake read the bundle again.
const REFRESH_AFTER_UNKNOWN: Duration = Duration::from_secs(60);
/// What was read, when, and whether an unknown issuer asked for a new read (`stale`).
struct Cached {
    at: Instant,
    store: Arc<RootCertStore>,
    stale: bool,
}
static NATIVE: Mutex<Option<Cached>> = Mutex::new(None);

/// The roots of a PEM bundle; an error names what was wrong with it.
pub fn from_pem(pem: &[u8]) -> Result<Arc<RootCertStore>, String> {
    let mut store = RootCertStore::empty();
    let mut n = 0;
    for c in CertificateDer::pem_slice_iter(pem) {
        let c = c.map_err(|e| format!("root certificates: {e}"))?;
        store.add(c).map_err(|e| format!("root certificate: {e}"))?;
        n += 1;
    }
    if n == 0 {
        return Err("root certificates: the file holds no certificate".into());
    }
    Ok(Arc::new(store))
}

/// A handshake met a certificate whose issuer is not in the system's roots: the bundle may have been
/// updated since it was read (a CA added after the runner started, which is what the std client's
/// `renew` was for), so the next `native()` reads it again, if it was read more than a minute ago.
/// True when it will.
pub fn refresh_after_unknown_issuer() -> bool {
    refresh_if_older_than(REFRESH_AFTER_UNKNOWN)
}

fn refresh_if_older_than(age: Duration) -> bool {
    let mut slot = NATIVE.lock().unwrap_or_else(|e| e.into_inner());
    match slot.as_mut() {
        // The old store stays until a new one is read: a bundle that cannot be read now (a file
        // being replaced) must not leave the runner with no roots.
        Some(c) if c.at.elapsed() >= age => {
            c.stale = true;
            true
        }
        // Never read: the next call reads it anyway.
        None => true,
        _ => false,
    }
}

/// The system's roots. A read that fails keeps the roots already held (and is not tried again until
/// they are an hour old or an unknown issuer asks, a minute later at the soonest): only the first
/// read of all is an error.
pub fn native() -> Result<Arc<RootCertStore>, String> {
    let held = {
        let slot = NATIVE.lock().unwrap_or_else(|e| e.into_inner());
        match slot.as_ref() {
            Some(c) if !c.stale && c.at.elapsed() < KEEP => return Ok(c.store.clone()),
            other => other.map(|c| c.store.clone()),
        }
    };
    // Read outside the lock, so other handshakes are not held for the file read, and off the
    // runtime's worker when there is one to spare (a read of the bundle takes some milliseconds).
    let loaded = match tokio::runtime::Handle::try_current() {
        Ok(h) if h.runtime_flavor() == tokio::runtime::RuntimeFlavor::MultiThread => tokio::task::block_in_place(read_native),
        _ => read_native(),
    };
    let mut slot = NATIVE.lock().unwrap_or_else(|e| e.into_inner());
    match loaded {
        Ok(store) => {
            *slot = Some(Cached { at: Instant::now(), store: store.clone(), stale: false });
            Ok(store)
        }
        Err(why) => match held {
            Some(store) => {
                *slot = Some(Cached { at: Instant::now(), store: store.clone(), stale: false });
                Ok(store)
            }
            None => Err(why),
        },
    }
}

fn read_native() -> Result<Arc<RootCertStore>, String> {
    let loaded = rustls_native_certs::load_native_certs();
    let mut store = RootCertStore::empty();
    // Bundles hold certificates rustls refuses now and then (a negative serial): those are skipped.
    let (added, _ignored) = store.add_parsable_certificates(loaded.certs);
    if added == 0 {
        let why = loaded.errors.first().map(|e| e.to_string()).unwrap_or_default();
        return Err(format!("no root certificates found (SSL_CERT_FILE, SSL_CERT_DIR, /etc/ssl/certs): {why}"));
    }
    Ok(Arc::new(store))
}

/// Drops the roots held, so the next `native()` reads the bundle the environment names now. Tests
/// that set `SSL_CERT_FILE` call it, under `runtime::test_lock`, before and after.
#[cfg(test)]
pub(crate) fn forget() {
    *NATIVE.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_bundle_updated_after_it_was_read_is_read_again_after_an_unknown_issuer_but_not_every_time() {
        let _g = crate::runtime::test_lock();
        let dir = std::env::temp_dir().join(format!("zr-roots-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("dir");
        let file = dir.join("bundle.pem");
        let ca = |name: &str| {
            let mut p = rcgen::CertificateParams::new(vec![]).expect("params");
            p.distinguished_name.push(rcgen::DnType::CommonName, name);
            p.is_ca = rcgen::IsCa::Ca(rcgen::BasicConstraints::Unconstrained);
            let k = rcgen::KeyPair::generate().expect("key");
            p.self_signed(&k).expect("ca").pem()
        };
        let (a, b) = (ca("roots test A"), ca("roots test B"));
        std::env::set_var("SSL_CERT_FILE", &file);
        std::env::remove_var("SSL_CERT_DIR");
        std::fs::write(&file, &a).expect("write");
        forget();
        assert_eq!(native().expect("roots").len(), 1);
        // A CA is added to the bundle after it was read: the cache still has the old one...
        std::fs::write(&file, format!("{a}{b}")).expect("write");
        assert_eq!(native().expect("roots").len(), 1);
        // ...and an unknown issuer within the minute does not read the bundle again (a hostile server
        // could otherwise make every handshake do it)...
        assert!(!refresh_after_unknown_issuer());
        assert_eq!(native().expect("roots").len(), 1);
        // ...but one after it does.
        assert!(refresh_if_older_than(Duration::ZERO));
        assert_eq!(native().expect("roots").len(), 2);
        // A bundle that cannot be read when it is asked for again keeps the roots already held.
        std::fs::remove_file(&file).expect("remove");
        assert!(refresh_if_older_than(Duration::ZERO));
        assert_eq!(native().expect("the held roots, not an error").len(), 2);
        std::env::remove_var("SSL_CERT_FILE");
        forget();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
