use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::SystemTime;

use ring::signature::{ECDSA_P256_SHA256_ASN1, UnparsedPublicKey};
use rustls::client::ResolvesClientCert;
use rustls::pki_types::ServerName;
use rustls::sign::CertifiedKey;
use rustls::{ClientConfig, SignatureScheme};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_rustls::{TlsAcceptor, TlsConnector};
use trail_remote::testing::{AuthorityServerVerifier, TestDeviceKey};
use trail_remote::{DaemonRemoteIdentity, DaemonRemoteIdentityError};
use x509_parser::prelude::{FromDer, X509Certificate};

/// `<temporary>/identity`, the folder itself not created yet.
fn identity_directory() -> (tempfile::TempDir, PathBuf) {
    let root = tempfile::tempdir().unwrap();
    let directory = root.path().join("identity");
    (root, directory)
}

fn certificate(der: &[u8]) -> X509Certificate<'_> {
    let (rest, certificate) = X509Certificate::from_der(der).unwrap();
    assert!(rest.is_empty());
    certificate
}

#[test]
fn the_identity_survives_a_restart_same_daemon_id_and_fingerprint() {
    let (_root, directory) = identity_directory();
    let first = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();
    let second = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();

    assert_eq!(first.daemon_id(), second.daemon_id());
    assert_eq!(first.fingerprint(), second.fingerprint());
    assert_eq!(first.fingerprint().len(), 64);
    let server = certificate(second.server_certificate_der());
    let authority = certificate(second.authority_certificate_der());
    assert_eq!(server.issuer().as_raw(), authority.subject().as_raw());
}

#[cfg(unix)]
#[test]
fn keys_and_the_folder_are_user_only() {
    use std::os::unix::fs::PermissionsExt;
    let mode = |path: &std::path::Path| std::fs::metadata(path).unwrap().permissions().mode() & 0o777;
    let (_root, directory) = identity_directory();
    DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();

    assert_eq!(mode(&directory), 0o700);
    for file in ["authority-key.pem", "server-key.pem", "daemon-id"] {
        assert_eq!(mode(&directory.join(file)), 0o600, "{file}");
    }
}

#[test]
fn a_partly_written_identity_is_reported_never_replaced() {
    let (_root, directory) = identity_directory();
    DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();
    std::fs::remove_file(directory.join("server-key.pem")).unwrap();

    assert!(matches!(
        DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()),
        Err(DaemonRemoteIdentityError::IncompletePersistedIdentity)
    ));
}

#[test]
fn a_signing_request_becomes_a_client_certificate_the_authority_issued() {
    let (_root, directory) = identity_directory();
    let identity = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();
    let client_key = TestDeviceKey::generate();

    let issued = identity
        .issue_client_certificate(&client_key.signing_request("iPhone"), "client-1", SystemTime::now())
        .unwrap();

    let certificate = certificate(&issued.der);
    let authority = certificate_of(&identity);
    assert_eq!(certificate.public_key().raw, client_key.subject_public_key_info().as_slice());
    assert_eq!(certificate.issuer().as_raw(), authority.subject().as_raw());
    let authority_key =
        UnparsedPublicKey::new(&ECDSA_P256_SHA256_ASN1, authority.public_key().subject_public_key.data.to_vec());
    assert!(authority_key.verify(certificate.tbs_certificate.as_ref(), &certificate.signature_value.data).is_ok());
    let usage = certificate.extended_key_usage().unwrap().unwrap().value;
    assert!(usage.client_auth);
    assert!(!usage.server_auth);
    assert!(!certificate.basic_constraints().unwrap().unwrap().value.ca);
}

fn certificate_of(identity: &DaemonRemoteIdentity) -> X509Certificate<'_> {
    certificate(identity.authority_certificate_der())
}

#[test]
fn a_signing_request_whose_signature_does_not_match_its_key_is_refused() {
    let (_root, directory) = identity_directory();
    let identity = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();
    let mut bytes = TestDeviceKey::generate().signing_request("iPhone");
    // The signature is the last bytes of the DER: flip one.
    let index = bytes.len() - 2;
    bytes[index] ^= 0x01;

    assert!(matches!(
        identity.issue_client_certificate(&bytes, "client-2", SystemTime::now()),
        Err(DaemonRemoteIdentityError::InvalidSigningRequestSignature)
    ));
}

#[test]
fn garbage_is_not_a_signing_request() {
    let (_root, directory) = identity_directory();
    let identity = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();

    assert!(matches!(
        identity.issue_client_certificate(&[1, 2, 3], "client-3", SystemTime::now()),
        Err(DaemonRemoteIdentityError::MalformedSigningRequest)
    ));
}

/// Remembers the certificate authorities the server named, and presents a certificate when it has
/// one.
#[derive(Debug, Default)]
struct RecordingResolver {
    hints: Mutex<Vec<Vec<u8>>>,
    certified: Option<Arc<CertifiedKey>>,
}

impl ResolvesClientCert for RecordingResolver {
    fn resolve(&self, root_hint_subjects: &[&[u8]], _sigschemes: &[SignatureScheme]) -> Option<Arc<CertifiedKey>> {
        *self.hints.lock().unwrap() = root_hint_subjects.iter().map(|subject| subject.to_vec()).collect();
        self.certified.clone()
    }

    fn has_certs(&self) -> bool {
        self.certified.is_some()
    }
}

fn client_configuration(identity: &DaemonRemoteIdentity, resolver: Arc<RecordingResolver>) -> Arc<ClientConfig> {
    #[allow(deprecated)]
    let provider = rustls::crypto::ring::default_provider();
    let configuration = ClientConfig::builder_with_provider(Arc::new(provider))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .unwrap()
        .dangerous()
        .with_custom_certificate_verifier(AuthorityServerVerifier::new(identity.authority_certificate_der()))
        .with_client_cert_resolver(resolver);
    Arc::new(configuration)
}

/// A TLS session between the identity's listener configuration and `client`, over memory: the
/// certificates each side saw of the other.
async fn handshake(identity: &DaemonRemoteIdentity, client: Arc<ClientConfig>) -> (usize, usize) {
    let (client_side, server_side) = tokio::io::duplex(64 * 1024);
    let acceptor = TlsAcceptor::from(identity.server_tls_configuration().unwrap());
    let server = tokio::spawn(async move {
        let mut stream = acceptor.accept(server_side).await.unwrap();
        let presented = stream.get_ref().1.peer_certificates().map_or(0, <[_]>::len);
        let mut byte = [0u8; 1];
        stream.read_exact(&mut byte).await.unwrap();
        stream.write_all(&byte).await.unwrap();
        stream.flush().await.unwrap();
        presented
    });
    let connector = TlsConnector::from(client);
    let mut stream = connector.connect(ServerName::try_from("trail.invalid").unwrap(), client_side).await.unwrap();
    let chain = stream.get_ref().1.peer_certificates().map_or(0, <[_]>::len);
    stream.write_all(b"x").await.unwrap();
    stream.flush().await.unwrap();
    let mut echo = [0u8; 1];
    stream.read_exact(&mut echo).await.unwrap();
    (chain, server.await.unwrap())
}

#[tokio::test]
async fn the_remote_listener_asks_for_a_client_certificate_without_requiring_one() {
    let (_root, directory) = identity_directory();
    let identity = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();

    // Without a certificate the handshake completes (pairing), the server having named its
    // authority and presented the server certificate with the authority behind it.
    let anonymous = Arc::new(RecordingResolver::default());
    let (chain, presented) = handshake(&identity, client_configuration(&identity, anonymous.clone())).await;
    assert_eq!(chain, 2);
    assert_eq!(presented, 0);
    let authority = certificate_of(&identity);
    assert_eq!(*anonymous.hints.lock().unwrap(), vec![authority.subject().as_raw().to_vec()]);

    // A certificate the authority issued is presented and validated.
    let key = TestDeviceKey::generate();
    let issued =
        identity.issue_client_certificate(&key.signing_request("iPhone"), "client-tls", SystemTime::now()).unwrap();
    let paired = trail_remote::testing::tls_client_configuration(
        identity.authority_certificate_der(),
        Some((&issued.der, &key)),
    );
    let (chain, presented) = handshake(&identity, paired).await;
    assert_eq!((chain, presented), (2, 1));
}

#[test]
fn a_client_certificate_lasts_90_days_and_a_longer_one_is_not_accepted_even_if_the_authority_signed_it() {
    let (_root, directory) = identity_directory();
    let identity = DaemonRemoteIdentity::load_or_create(&directory, SystemTime::now()).unwrap();
    let now = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_800_000_000);
    let issued = identity
        .issue_client_certificate(&TestDeviceKey::generate().signing_request("iPhone"), "client-short", now)
        .unwrap();
    let day = 24.0 * 3_600.0;
    assert_eq!(issued.not_valid_after, adding(now, 90.0 * day));
    let validity = certificate(&issued.der).validity().clone();
    let read = |seconds: i64| SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(seconds.try_into().unwrap());
    assert_eq!(read(validity.not_after.timestamp()), issued.not_valid_after);
    assert!(DaemonRemoteIdentity::accepts_client_validity(
        read(validity.not_before.timestamp()),
        read(validity.not_after.timestamp())
    ));
    // What this daemon issued before certificates were short.
    assert!(!DaemonRemoteIdentity::accepts_client_validity(adding(now, -3_600.0), adding(now, 10.0 * 365.0 * day)));
}

fn adding(date: SystemTime, seconds: f64) -> SystemTime {
    if seconds >= 0.0 {
        date + std::time::Duration::from_secs_f64(seconds)
    } else {
        date - std::time::Duration::from_secs_f64(-seconds)
    }
}

#[test]
fn mobile_usb_identity_matches_the_apps_greeting() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/117
    use trail_remote::{RemoteClientRecord, TrailRemotePairingSAS};

    let hash = TrailRemotePairingSAS::key_hash(b"test spki").try_into().unwrap();
    let nonce = std::array::from_fn(|i| u8::try_from(i).unwrap());
    let expected = TrailRemotePairingSAS::bytes(concat!(
        "000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
        "1914e1631c4e9f76f56070ae16c550c8c4eb61f2d68b10fd2cff1b7b56de9669"
    ))
    .unwrap();
    assert_eq!(RemoteClientRecord::usb_identity(&hash, &nonce).as_slice(), expected);
}
