//! What every TLS connection shares: the crypto provider, and what an error of rustls's means.
use rustls::crypto::{ring, CryptoProvider};
use rustls::{AlertDescription, CertificateError, Error};
use std::sync::Arc;

/// What went wrong, for the caller to tell a certificate problem from a protocol one.
#[derive(Clone, Copy, Debug)]
pub enum Kind {
    /// The server's certificate is not signed by a trusted root.
    UnknownIssuer,
    /// Expired or not yet valid.
    Expired,
    /// The certificate is not for this host name or address.
    NameMismatch,
    /// Any other certificate problem (revoked, a CA used as a leaf, a bad signature...).
    Certificate,
    /// The server sent an alert that another try may get past: an internal error, a close, a
    /// certificate it refused (`bad_certificate`, `certificate_required`). An alert that says the two sides cannot agree is `Protocol` (`classify`).
    Alert,
    /// Anything else: malformed records, no shared protocol version or cipher, and an alert that
    /// says so (`handshake_failure`, `protocol_version`, `insufficient_security`, `illegal_parameter`,
    /// `decode_error`, `no_application_protocol`): the same hello gets the same answer every time.
    Protocol,
}

/// The crypto provider of every TLS connection zr-net makes (the HTTP client's and so the
/// WebSocket's, in `client.rs`): rustls's *ring* provider with its defaults.
///
/// rustls 0.23.48 deprecated `ring::default_provider` because *ring* has no post-quantum key
/// exchange (no ML-KEM, so no `X25519MLKEM768`). It still works (removing it would be a breaking
/// release), and the provider cannot be put together any other way: its random source and key
/// loader are private to rustls. The one provider rustls has with post-quantum groups is aws-lc-rs:
/// a second, much larger C and assembly library for `zig cc` to cross-build on both arches into
/// byte-identical archives (docs/rust-net.md, "Build"), and the crypto of every connection
/// swapped, for one key exchange group. `expect`, not `allow`: if this stops being deprecated, or
/// goes, the build says so here.
#[expect(deprecated, reason = "ring has no post-quantum key exchange; see above")]
pub fn provider() -> Arc<CryptoProvider> {
    Arc::new(ring::default_provider())
}

pub fn classify(e: &Error) -> Kind {
    match e {
        Error::InvalidCertificate(CertificateError::UnknownIssuer) => Kind::UnknownIssuer,
        Error::InvalidCertificate(CertificateError::Expired | CertificateError::NotValidYet) => Kind::Expired,
        Error::InvalidCertificate(CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. }) => {
            Kind::NameMismatch
        }
        Error::InvalidCertificate(_) | Error::NoCertificatesPresented | Error::UnsupportedNameType => Kind::Certificate,
        // An alert that says the two sides cannot agree (no shared version, cipher or parameters) comes
        // again on every try: a protocol failure, not retried. `illegal_parameter`, `decode_error` and
        // `no_application_protocol` are in it too: each says our hello (the same bytes every try) or
        // its answer is not one the peer takes, which a retry does not change. Any other (an internal
        // error, a close, a refused client certificate) is the server's own trouble, and may pass.
        Error::AlertReceived(
            AlertDescription::HandshakeFailure
            | AlertDescription::ProtocolVersion
            | AlertDescription::InsufficientSecurity
            | AlertDescription::IllegalParameter
            | AlertDescription::DecodeError
            | AlertDescription::NoApplicationProtocol,
        ) => Kind::Protocol,
        Error::AlertReceived(_) => Kind::Alert,
        _ => Kind::Protocol,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn an_alert_that_no_try_gets_past_is_a_protocol_failure_and_the_rest_may_pass() {
        let alert = |a| classify(&Error::AlertReceived(a));
        for a in [AlertDescription::HandshakeFailure, AlertDescription::ProtocolVersion, AlertDescription::InsufficientSecurity] {
            assert!(matches!(alert(a), Kind::Protocol));
        }
        for a in [AlertDescription::IllegalParameter, AlertDescription::DecodeError, AlertDescription::NoApplicationProtocol] {
            assert!(matches!(alert(a), Kind::Protocol));
        }
        for a in [AlertDescription::InternalError, AlertDescription::CloseNotify, AlertDescription::UserCanceled, AlertDescription::BadCertificate, AlertDescription::CertificateRequired] {
            assert!(matches!(alert(a), Kind::Alert));
        }
    }

    #[test]
    fn roots_come_from_ssl_cert_file() {
        // The environment and the roots held are the process's: under the lock the roots test also
        // takes, and from a fresh read (a store another test left held came back with its 2 roots).
        let _g = crate::runtime::test_lock();
        let key = rcgen::KeyPair::generate().unwrap();
        let ca = rcgen::CertificateParams::new(vec!["a".into()]).unwrap().self_signed(&key).unwrap();
        let path = std::env::temp_dir().join(format!("zr-net-roots-{}.pem", std::process::id()));
        std::fs::write(&path, ca.pem()).unwrap();
        std::env::set_var("SSL_CERT_FILE", &path);
        std::env::remove_var("SSL_CERT_DIR");
        crate::roots::forget();
        let store = crate::roots::native().unwrap();
        std::fs::remove_file(&path).ok();
        std::env::remove_var("SSL_CERT_FILE");
        crate::roots::forget();
        assert_eq!(store.roots.len(), 1);
    }
}
