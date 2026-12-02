//! gato-relay: keeps one IMAP IDLE connection per account and sends APNs
//! alerts for new mail. See docs/relay-protocol.md for the app contract.

pub mod api;
pub mod apns;
pub mod cli;
pub mod config;
pub mod crypto;
pub mod db;
pub mod oauth;
pub mod supervisor;
pub mod watcher;

use std::sync::Arc;
use std::time::Duration;

/// Everything the HTTP handlers and the watchers share.
pub struct App {
    pub pool: sqlx::PgPool,
    pub psk: [u8; crypto::KEY_LEN],
    pub master_key: [u8; crypto::KEY_LEN],
    pub notifier: apns::Notifier,
    /// Shared HTTPS client (APNs over HTTP/2 and the Microsoft token endpoint).
    pub http: reqwest::Client,
    pub tls: tokio_rustls::TlsConnector,
    pub supervisor: supervisor::Supervisor,
    pub timing: Timing,
}

#[derive(Debug, Clone)]
pub struct Timing {
    /// Re-issue IDLE before servers drop it (RFC 2177 says < 29 min).
    pub idle_renew: Duration,
    /// NOOP interval when the server has no IDLE.
    pub poll_interval: Duration,
    pub backoff_cap: Duration,
    /// Wait after an authentication failure (a PUT restarts immediately).
    pub auth_retry: Duration,
    /// Per IMAP command / connect.
    pub io_timeout: Duration,
}

impl Default for Timing {
    fn default() -> Self {
        Timing {
            idle_renew: Duration::from_secs(25 * 60),
            poll_interval: Duration::from_secs(2 * 60),
            backoff_cap: Duration::from_secs(5 * 60),
            auth_retry: Duration::from_secs(30 * 60),
            io_timeout: Duration::from_secs(60),
        }
    }
}

pub fn http_client() -> reqwest::Client {
    reqwest::Client::builder()
        .use_rustls_tls()
        .https_only(true)
        .timeout(Duration::from_secs(30))
        .connect_timeout(Duration::from_secs(15))
        .pool_max_idle_per_host(1)
        .pool_idle_timeout(Duration::from_secs(10 * 60))
        .http2_keep_alive_interval(Duration::from_secs(5 * 60))
        .http2_keep_alive_while_idle(true)
        .user_agent(concat!("gato-relay/", env!("CARGO_PKG_VERSION")))
        .build()
        .expect("reqwest client")
}

/// TLS for IMAP: Mozilla roots via webpki-roots. `accept_invalid_certs` is the
/// test-only escape hatch for the self-signed Dovecot in infra/test.
pub fn imap_tls(accept_invalid_certs: bool) -> tokio_rustls::TlsConnector {
    use rustls::{ClientConfig, RootCertStore};
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let builder = ClientConfig::builder_with_provider(provider.clone())
        .with_safe_default_protocol_versions()
        .expect("ring supports the default protocol versions");
    let config = if accept_invalid_certs {
        builder
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(insecure::AcceptAnyCert(provider)))
            .with_no_client_auth()
    } else {
        let mut roots = RootCertStore::empty();
        roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
        builder.with_root_certificates(roots).with_no_client_auth()
    };
    tokio_rustls::TlsConnector::from(Arc::new(config))
}

mod insecure {
    use rustls::DigitallySignedStruct;
    use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
    use rustls::crypto::CryptoProvider;
    use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
    use std::sync::Arc;

    /// Accepts any certificate but still checks handshake signatures.
    #[derive(Debug)]
    pub struct AcceptAnyCert(pub Arc<CryptoProvider>);

    impl ServerCertVerifier for AcceptAnyCert {
        fn verify_server_cert(
            &self,
            _end_entity: &CertificateDer<'_>,
            _intermediates: &[CertificateDer<'_>],
            _server_name: &ServerName<'_>,
            _ocsp: &[u8],
            _now: UnixTime,
        ) -> Result<ServerCertVerified, rustls::Error> {
            Ok(ServerCertVerified::assertion())
        }

        fn verify_tls12_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(message, cert, dss, &self.0.signature_verification_algorithms)
        }

        fn verify_tls13_signature(
            &self,
            message: &[u8],
            cert: &CertificateDer<'_>,
            dss: &DigitallySignedStruct,
        ) -> Result<HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(message, cert, dss, &self.0.signature_verification_algorithms)
        }

        fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
            self.0.signature_verification_algorithms.supported_schemes()
        }
    }
}
