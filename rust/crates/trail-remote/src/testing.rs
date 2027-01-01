//! Test support for this crate and the daemon's: a device key that signs pairing requests and proves a
//! nearby pairing code, and a TLS client that trusts a daemon's authority.

use std::sync::Arc;
use std::time::SystemTime;

use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair};
use rustls::client::WebPkiServerVerifier;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{CertificateError, DigitallySignedStruct, SignatureScheme};
use trail_base::TrailResult;
use trail_pairing_proof::{DeviceAttempt, ProofContext};

use crate::support::der::{self, oid};
use crate::support::signing_request::p256_subject_public_key_info;
use crate::support::tls::crypto_provider;
use crate::{RemotePairingCoordinator, RemotePairingRequest, TrailRemotePairingKey};

/// A P-256 key as a device holds it.
pub struct TestDeviceKey {
    pair: EcdsaKeyPair,
    pkcs8: Vec<u8>,
}

impl TestDeviceKey {
    pub fn generate() -> Self {
        let random = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &random).expect("key generation");
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8.as_ref(), &random)
            .expect("generated key reads back");
        Self { pair, pkcs8: pkcs8.as_ref().to_vec() }
    }

    /// The uncompressed public point.
    pub fn point(&self) -> [u8; 65] {
        self.pair.public_key().as_ref().try_into().expect("P-256 points are 65 bytes")
    }

    pub fn subject_public_key_info(&self) -> Vec<u8> {
        p256_subject_public_key_info(&self.point())
    }

    /// The PKCS #8 document of the key.
    pub fn pkcs8_der(&self) -> &[u8] {
        &self.pkcs8
    }

    /// A signing request for this key with the subject `CN=<common_name>`.
    pub fn signing_request(&self, common_name: &str) -> Vec<u8> {
        let subject = der::sequence(&[&der::set(&[&der::sequence(&[
            &der::object_identifier_encoding(oid::COMMON_NAME),
            &der::encode(der::UTF8_STRING, common_name.as_bytes()),
        ])])]);
        let info = der::sequence(&[
            &der::small_integer_encoding(0),
            &subject,
            &self.subject_public_key_info(),
            &der::encode(der::CONTEXT_SPECIFIC | der::CONSTRUCTED, &[]),
        ]);
        let signature = self.pair.sign(&SystemRandom::new(), &info).expect("signing");
        der::sequence(&[
            &info,
            &der::sequence(&[&der::object_identifier_encoding(oid::ECDSA_WITH_SHA256)]),
            &der::bit_string_encoding(0, signature.as_ref()),
        ])
    }
}

/// The person enters `code` on the device with `key`, whose connection met `authority_fingerprint`: a whole
/// attempt, which ends with the device's proof or with the device refusing the Mac's.
pub fn enter_code(
    pairing: &RemotePairingCoordinator,
    request_id: &str,
    key: &TestDeviceKey,
    authority_fingerprint: &[u8; 32],
    code: &str,
    now: SystemTime,
) -> TrailResult<RemotePairingRequest> {
    let (attempt, message) = DeviceAttempt::start(code).expect("six digits");
    let begun = pairing.begin_attempt(request_id, &message, now)?;
    match check_answer(attempt, key, authority_fingerprint, request_id, begun.number, &begun.proof) {
        Some(proof) => pairing.finish_attempt(request_id, begun.number, &proof, now),
        None => pairing.reject_attempt(request_id, begun.number, now),
    }
}

/// The device's proof, when the Mac's `answer` proves that it knows the code; `None` when it does not.
pub fn check_answer(
    attempt: DeviceAttempt,
    key: &TestDeviceKey,
    authority_fingerprint: &[u8; 32],
    request_id: &str,
    number: usize,
    answer: &[u8],
) -> Option<Vec<u8>> {
    let device_key_hash =
        TrailRemotePairingKey::hash(&key.subject_public_key_info()).try_into().expect("a SHA-256 digest");
    let context =
        ProofContext { authority_fingerprint, device_key_hash: &device_key_hash, request_id, attempt: number };
    attempt.check(&context, answer).ok()
}

/// Checks the server's chain against a daemon's authority, not its name: the listener's
/// certificate names no host, and a device pins the authority instead.
#[derive(Debug)]
pub struct AuthorityServerVerifier {
    inner: Arc<WebPkiServerVerifier>,
}

impl AuthorityServerVerifier {
    pub fn new(authority_der: &[u8]) -> Arc<Self> {
        let mut roots = rustls::RootCertStore::empty();
        roots.add(CertificateDer::from(authority_der.to_vec())).expect("the authority is a certificate");
        let inner = WebPkiServerVerifier::builder_with_provider(Arc::new(roots), Arc::new(crypto_provider()))
            .build()
            .expect("a verifier for the authority");
        Arc::new(Self { inner })
    }
}

impl ServerCertVerifier for AuthorityServerVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp_response: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        match self.inner.verify_server_cert(end_entity, intermediates, server_name, ocsp_response, now) {
            Err(rustls::Error::InvalidCertificate(
                CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. },
            )) => Ok(ServerCertVerified::assertion()),
            other => other,
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls12_signature(message, cert, dss)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        self.inner.verify_tls13_signature(message, cert, dss)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.inner.supported_verify_schemes()
    }
}

/// A TLS 1.3 client that trusts `authority_der` and presents `client` (a certificate and its key)
/// when given.
pub fn tls_client_configuration(
    authority_der: &[u8],
    client: Option<(&[u8], &TestDeviceKey)>,
) -> Arc<rustls::ClientConfig> {
    let builder = rustls::ClientConfig::builder_with_provider(Arc::new(crypto_provider()))
        .with_protocol_versions(&[&rustls::version::TLS13])
        .expect("TLS 1.3")
        .dangerous()
        .with_custom_certificate_verifier(AuthorityServerVerifier::new(authority_der));
    let configuration = match client {
        Some((certificate, key)) => builder
            .with_client_auth_cert(
                vec![CertificateDer::from(certificate.to_vec())],
                PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key.pkcs8_der().to_vec())),
            )
            .expect("a client certificate and its key"),
        None => builder.with_no_client_auth(),
    };
    Arc::new(configuration)
}
