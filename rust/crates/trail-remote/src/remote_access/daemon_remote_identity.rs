//! Who this daemon is to a paired iPhone or iPad (Trail Remote): a private certificate authority
//! that stays the same across restarts and builds, the server certificate the remote listener
//! presents, and the client certificates it issues at pairing. A client pins the authority by
//! `fingerprint` (from the pairing QR) and authenticates with a certificate this authority issued
//! for its Secure Enclave key (mTLS).
//!
//! Kept as user-only files under `<data>/runtime/remote-access/identity/`, not in the Mac's
//! Keychain: `traild` runs headless and its binary changes with every build, and a Keychain ACL
//! tied to the signature would prompt on boot.

use std::path::Path;
use std::sync::Arc;
use std::time::SystemTime;

use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use sha2::{Digest, Sha256};
use thiserror::Error;
use trail_host::{DaemonInfrastructureError, DaemonSecureFile};
use uuid::Uuid;
use zeroize::Zeroizing;

use crate::random::{lowercase_hex, random_bytes};
use crate::support::certificate::{self, CertificateFields, CertificateParts};
use crate::support::der::oid;
use crate::support::signing_request::{SigningRequest, p256_subject_public_key_info};
use crate::support::{dates, pem, tls};

/// Why the identity could not be read, made or used.
#[derive(Debug, Clone, PartialEq, Eq, Error)]
pub enum DaemonRemoteIdentityError {
    #[error("the persisted remote identity is incomplete")]
    IncompletePersistedIdentity,
    #[error("the persisted remote identity does not hold together")]
    PersistedIdentityMismatch,
    #[error("the signing request is malformed")]
    MalformedSigningRequest,
    #[error("the client key is not a P-256 key")]
    UnsupportedClientKey,
    #[error("the signing request is not signed by its own key")]
    InvalidSigningRequestSignature,
    #[error("the client certificate is malformed")]
    MalformedClientCertificate,
    /// A file of the identity is not the PEM document, key or certificate it should be.
    #[error("the remote identity file {0} is unreadable")]
    UnreadablePersistedIdentity(&'static str),
    /// Reading or writing the identity's files failed.
    #[error(transparent)]
    Storage(#[from] DaemonInfrastructureError),
    /// The system could not make a key, a serial number or a signature, or TLS refused them.
    #[error("the remote identity could not {0}")]
    Cryptography(&'static str),
}

pub type DaemonRemoteIdentityResult<T> = Result<T, DaemonRemoteIdentityError>;

/// A certificate this identity issued: its DER and when it stops working.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct IssuedCertificate {
    pub der: Vec<u8>,
    pub not_valid_after: SystemTime,
}

/// The files of the identity, in the order they are written.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum IdentityFile {
    AuthorityKey,
    AuthorityCertificate,
    ServerKey,
    ServerCertificate,
    DaemonId,
}

impl IdentityFile {
    const ALL: [Self; 5] =
        [Self::DaemonId, Self::AuthorityKey, Self::AuthorityCertificate, Self::ServerKey, Self::ServerCertificate];

    fn name(self) -> &'static str {
        match self {
            Self::DaemonId => "daemon-id",
            Self::AuthorityKey => "authority-key.pem",
            Self::AuthorityCertificate => "authority-cert.pem",
            Self::ServerKey => "server-key.pem",
            Self::ServerCertificate => "server-cert.pem",
        }
    }
}

const PRIVATE_KEY_LABEL: &str = "PRIVATE KEY";
const CERTIFICATE_LABEL: &str = "CERTIFICATE";

/// One P-256 key: its PKCS #8 document, kept to write it and to hand it to TLS, and the pair that
/// signs with it.
struct IdentityKey {
    pkcs8: Zeroizing<Vec<u8>>,
    pair: EcdsaKeyPair,
}

impl IdentityKey {
    fn generate() -> DaemonRemoteIdentityResult<Self> {
        let random = SystemRandom::new();
        let document = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &random)
            .map_err(|_| DaemonRemoteIdentityError::Cryptography("make a key"))?;
        Self::from_pkcs8(document.as_ref()).ok_or(DaemonRemoteIdentityError::Cryptography("make a key"))
    }

    fn from_pkcs8(pkcs8: &[u8]) -> Option<Self> {
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8, &SystemRandom::new()).ok()?;
        Some(Self { pkcs8: Zeroizing::new(pkcs8.to_vec()), pair })
    }

    /// The key's SubjectPublicKeyInfo DER.
    fn subject_public_key_info(&self) -> DaemonRemoteIdentityResult<Vec<u8>> {
        let point: [u8; 65] = self
            .pair
            .public_key()
            .as_ref()
            .try_into()
            .map_err(|_| DaemonRemoteIdentityError::Cryptography("read its public key"))?;
        Ok(p256_subject_public_key_info(&point))
    }

    fn sign(&self, message: &[u8]) -> DaemonRemoteIdentityResult<Vec<u8>> {
        let signature = self
            .pair
            .sign(&SystemRandom::new(), message)
            .map_err(|_| DaemonRemoteIdentityError::Cryptography("sign a certificate"))?;
        Ok(signature.as_ref().to_vec())
    }
}

/// A certificate's DER and the parts read from it.
#[derive(Debug, Clone)]
struct IdentityCertificate {
    der: Vec<u8>,
    parts: CertificateParts,
}

impl IdentityCertificate {
    fn from_der(der: Vec<u8>) -> Option<Self> {
        let parts = certificate::read_certificate(&der)?;
        Some(Self { der, parts })
    }
}

struct IdentityState {
    daemon_id: String,
    authority_certificate: IdentityCertificate,
    server_certificate: IdentityCertificate,
    authority_key: IdentityKey,
    server_key: IdentityKey,
}

/// The daemon's remote identity; cheap to clone.
#[derive(Clone)]
pub struct DaemonRemoteIdentity {
    state: Arc<IdentityState>,
}

impl std::fmt::Debug for DaemonRemoteIdentity {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.debug_struct("DaemonRemoteIdentity").field("daemon_id", &self.state.daemon_id).finish_non_exhaustive()
    }
}

impl DaemonRemoteIdentity {
    pub const DIRECTORY_NAME: &'static str = "identity";
    const MAXIMUM_FILE_BYTES: usize = 64 * 1024;

    /// How long a client certificate lasts, in seconds. Short on purpose: a copied certificate (its
    /// key cannot be copied out of the Secure Enclave, but a device can be lost) stops working on
    /// its own, and a paired device in use renews long before (`renew_client_certificate`).
    pub const CLIENT_LIFETIME: f64 = 90.0 * 24.0 * 3_600.0;
    /// A certificate is issued valid from a little before now, so a device whose clock runs
    /// slightly behind accepts it.
    pub const ISSUE_BACKDATE: f64 = 3_600.0;

    const AUTHORITY_LIFETIME: f64 = 20.0 * 365.0 * 24.0 * 3_600.0;
    const SERVER_LIFETIME: f64 = 10.0 * 365.0 * 24.0 * 3_600.0;

    /// Stable identifier of this daemon's remote identity, advertised by Bonjour and the QR.
    pub fn daemon_id(&self) -> &str {
        &self.state.daemon_id
    }

    pub fn authority_certificate_der(&self) -> &[u8] {
        &self.state.authority_certificate.der
    }

    pub fn server_certificate_der(&self) -> &[u8] {
        &self.state.server_certificate.der
    }

    /// The authority's Name, DER: the issuer of every certificate it signs.
    pub fn authority_subject(&self) -> &[u8] {
        &self.state.authority_certificate.parts.subject
    }

    /// SHA-256 of the authority certificate's DER, lowercase hex: what a client pins.
    pub fn fingerprint(&self) -> String {
        Self::fingerprint_of(&self.state.authority_certificate.der)
    }

    pub fn fingerprint_of(certificate_der: &[u8]) -> String {
        lowercase_hex(&Sha256::digest(certificate_der))
    }

    /// Loads the identity kept in `directory`, or creates it the first time. A partly written
    /// identity is an error, never silently replaced: paired clients would stop trusting it.
    pub fn load_or_create(directory: &Path, now: SystemTime) -> DaemonRemoteIdentityResult<Self> {
        DaemonSecureFile::prepare_directory(directory)?;
        let present = IdentityFile::ALL.iter().filter(|file| directory.join(file.name()).exists()).count();
        if present != 0 {
            if present != IdentityFile::ALL.len() {
                return Err(DaemonRemoteIdentityError::IncompletePersistedIdentity);
            }
            return Self::load(directory);
        }
        let identity = Self::create(now)?;
        identity.persist(directory)?;
        Ok(identity)
    }

    /// Issues the client certificate for a paired device from its certificate signing request,
    /// which proves the device holds the key (a Secure Enclave P-256 key).
    pub fn issue_client_certificate(
        &self,
        csr_der: &[u8],
        client_id: &str,
        now: SystemTime,
    ) -> DaemonRemoteIdentityResult<IssuedCertificate> {
        let request = SigningRequest::parse(csr_der).map_err(|_| DaemonRemoteIdentityError::MalformedSigningRequest)?;
        let Some(point) = request.p256_point() else {
            return Err(DaemonRemoteIdentityError::UnsupportedClientKey);
        };
        if !request.is_valid_signature() {
            return Err(DaemonRemoteIdentityError::InvalidSigningRequestSignature);
        }
        self.client_certificate(&p256_subject_public_key_info(point), client_id, now)
    }

    /// Issues a fresh certificate for the key of a certificate this authority issued before. The
    /// caller already proved it holds that key: the TLS connection it asks on authenticated with
    /// it. Nothing but the validity changes.
    pub fn renew_client_certificate(
        &self,
        current_der: &[u8],
        client_id: &str,
        now: SystemTime,
    ) -> DaemonRemoteIdentityResult<IssuedCertificate> {
        let current =
            certificate::read_certificate(current_der).ok_or(DaemonRemoteIdentityError::MalformedClientCertificate)?;
        let Some(point) = certificate::p256_point(&current.subject_public_key_info) else {
            return Err(DaemonRemoteIdentityError::UnsupportedClientKey);
        };
        self.client_certificate(&p256_subject_public_key_info(&point), client_id, now)
    }

    /// Whether a presented client certificate's validity span is one this daemon issues. A
    /// certificate valid for longer (issued before certificates were short) is not accepted even
    /// though the authority signed it: that device pairs again.
    pub fn accepts_client_validity(not_before: SystemTime, not_after: SystemTime) -> bool {
        dates::interval(not_after, not_before) <= Self::CLIENT_LIFETIME + Self::ISSUE_BACKDATE + 60.0
    }

    fn client_certificate(
        &self,
        subject_public_key_info: &[u8],
        client_id: &str,
        now: SystemTime,
    ) -> DaemonRemoteIdentityResult<IssuedCertificate> {
        let not_after = dates::adding(now, Self::CLIENT_LIFETIME);
        let der = Self::certificate(
            CertificateFields {
                serial_number: &serial_number()?,
                not_before: dates::adding(now, -Self::ISSUE_BACKDATE),
                not_after,
                issuer: self.authority_subject(),
                subject: &certificate::common_name(client_id),
                subject_public_key_info,
                extensions: &[
                    certificate::end_entity_basic_constraints(),
                    certificate::key_usage(certificate::DIGITAL_SIGNATURE),
                    certificate::extended_key_usage(&[oid::CLIENT_AUTH]),
                ],
            },
            &self.state.authority_key,
        )?;
        Ok(IssuedCertificate {
            der,
            not_valid_after: dates::from_unix_seconds(dates::certificate_seconds(not_after) as f64),
        })
    }

    /// The remote listener's TLS: it presents the server certificate and asks every client for
    /// one, accepting a connection without (pairing) but validating any certificate presented
    /// against this authority. Which client it is, and whether it is still paired, is decided per
    /// request (the remote request policy). TLS 1.3 only: 1.2 sends the client certificate in the
    /// clear (iOS 13+ speaks 1.3).
    pub fn server_tls_configuration(&self) -> DaemonRemoteIdentityResult<Arc<rustls::ServerConfig>> {
        let refused = |_| DaemonRemoteIdentityError::Cryptography("make the listener's TLS configuration");
        let provider = Arc::new(tls::crypto_provider());
        let authority = CertificateDer::from(self.state.authority_certificate.der.clone());
        let mut roots = rustls::RootCertStore::empty();
        roots.add(authority.clone()).map_err(|_| DaemonRemoteIdentityError::Cryptography("trust its authority"))?;
        let verifier = rustls::server::WebPkiClientVerifier::builder_with_provider(Arc::new(roots), provider.clone())
            .allow_unauthenticated()
            .build()
            .map_err(|_| DaemonRemoteIdentityError::Cryptography("verify client certificates"))?;
        let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(self.state.server_key.pkcs8.to_vec()));
        let configuration = rustls::ServerConfig::builder_with_provider(provider)
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(refused)?
            .with_client_cert_verifier(verifier)
            .with_single_cert(vec![CertificateDer::from(self.state.server_certificate.der.clone()), authority], key)
            .map_err(refused)?;
        Ok(Arc::new(configuration))
    }

    fn create(now: SystemTime) -> DaemonRemoteIdentityResult<Self> {
        let daemon_id = Uuid::new_v4().to_string().to_lowercase();
        let prefix: String = daemon_id.chars().take(8).collect();
        let authority_key = IdentityKey::generate()?;
        let authority_name = certificate::common_name(&format!("Trail Remote CA {prefix}"));
        let authority_der = Self::certificate(
            CertificateFields {
                serial_number: &serial_number()?,
                not_before: dates::adding(now, -3_600.0),
                not_after: dates::adding(now, Self::AUTHORITY_LIFETIME),
                issuer: &authority_name,
                subject: &authority_name,
                subject_public_key_info: &authority_key.subject_public_key_info()?,
                extensions: &[
                    certificate::authority_basic_constraints(0),
                    certificate::key_usage(certificate::KEY_CERT_SIGN | certificate::CRL_SIGN),
                ],
            },
            &authority_key,
        )?;
        let server_key = IdentityKey::generate()?;
        let server_der = Self::certificate(
            CertificateFields {
                serial_number: &serial_number()?,
                not_before: dates::adding(now, -3_600.0),
                not_after: dates::adding(now, Self::SERVER_LIFETIME),
                issuer: &authority_name,
                subject: &certificate::common_name(&format!("Trail {prefix}")),
                subject_public_key_info: &server_key.subject_public_key_info()?,
                extensions: &[
                    certificate::end_entity_basic_constraints(),
                    certificate::key_usage(certificate::DIGITAL_SIGNATURE),
                    certificate::extended_key_usage(&[oid::SERVER_AUTH]),
                ],
            },
            &authority_key,
        )?;
        let made = |der| {
            IdentityCertificate::from_der(der).ok_or(DaemonRemoteIdentityError::Cryptography("read back a certificate"))
        };
        Ok(Self {
            state: Arc::new(IdentityState {
                daemon_id,
                authority_certificate: made(authority_der)?,
                server_certificate: made(server_der)?,
                authority_key,
                server_key,
            }),
        })
    }

    fn certificate(fields: CertificateFields<'_>, issuer_key: &IdentityKey) -> DaemonRemoteIdentityResult<Vec<u8>> {
        let tbs = certificate::tbs_certificate(&fields)
            .ok_or(DaemonRemoteIdentityError::Cryptography("write a certificate's dates"))?;
        let signature = issuer_key.sign(&tbs)?;
        Ok(certificate::signed_certificate(&tbs, &signature))
    }

    fn load(directory: &Path) -> DaemonRemoteIdentityResult<Self> {
        let text = |file: IdentityFile| -> DaemonRemoteIdentityResult<String> {
            let data = DaemonSecureFile::read_user_only(&directory.join(file.name()), Self::MAXIMUM_FILE_BYTES)?;
            Ok(String::from_utf8_lossy(&data).trim().to_owned())
        };
        let key = |file: IdentityFile| -> DaemonRemoteIdentityResult<IdentityKey> {
            let unreadable = DaemonRemoteIdentityError::UnreadablePersistedIdentity(file.name());
            let (label, der) = pem::decode(&text(file)?).ok_or_else(|| unreadable.clone())?;
            if label != PRIVATE_KEY_LABEL {
                return Err(unreadable);
            }
            IdentityKey::from_pkcs8(&der).ok_or(unreadable)
        };
        let certificate = |file: IdentityFile| -> DaemonRemoteIdentityResult<IdentityCertificate> {
            let unreadable = DaemonRemoteIdentityError::UnreadablePersistedIdentity(file.name());
            let (label, der) = pem::decode(&text(file)?).ok_or_else(|| unreadable.clone())?;
            if label != CERTIFICATE_LABEL {
                return Err(unreadable);
            }
            IdentityCertificate::from_der(der).ok_or(unreadable)
        };
        let daemon_id = text(IdentityFile::DaemonId)?;
        let authority_key = key(IdentityFile::AuthorityKey)?;
        let authority = certificate(IdentityFile::AuthorityCertificate)?;
        let server_key = key(IdentityFile::ServerKey)?;
        let server = certificate(IdentityFile::ServerCertificate)?;
        if daemon_id.is_empty()
            || authority.parts.subject_public_key_info != authority_key.subject_public_key_info()?
            || server.parts.subject_public_key_info != server_key.subject_public_key_info()?
            || server.parts.issuer != authority.parts.subject
        {
            return Err(DaemonRemoteIdentityError::PersistedIdentityMismatch);
        }
        Ok(Self {
            state: Arc::new(IdentityState {
                daemon_id,
                authority_certificate: authority,
                server_certificate: server,
                authority_key,
                server_key,
            }),
        })
    }

    fn persist(&self, directory: &Path) -> DaemonRemoteIdentityResult<()> {
        let write = |text: &str, file: IdentityFile| -> DaemonRemoteIdentityResult<()> {
            DaemonSecureFile::write_atomically(text.as_bytes(), &directory.join(file.name()))?;
            Ok(())
        };
        let state = &self.state;
        // Certificates first and the daemon ID last: an interrupted first run leaves an incomplete
        // identity, which `load_or_create` reports instead of half-trusting.
        write(&pem::encode(PRIVATE_KEY_LABEL, &state.authority_key.pkcs8), IdentityFile::AuthorityKey)?;
        write(&pem::encode(CERTIFICATE_LABEL, &state.authority_certificate.der), IdentityFile::AuthorityCertificate)?;
        write(&pem::encode(PRIVATE_KEY_LABEL, &state.server_key.pkcs8), IdentityFile::ServerKey)?;
        write(&pem::encode(CERTIFICATE_LABEL, &state.server_certificate.der), IdentityFile::ServerCertificate)?;
        write(&state.daemon_id, IdentityFile::DaemonId)
    }
}

/// A random 20-byte serial number.
fn serial_number() -> DaemonRemoteIdentityResult<Vec<u8>> {
    random_bytes(20).map_err(|_| DaemonRemoteIdentityError::Cryptography("make a serial number"))
}
