//! The capture proxy's private root and the per-host certificates it signs.

use std::collections::HashMap;
use std::fmt;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use ring::rand::SystemRandom;
use ring::signature::{ECDSA_P256_SHA256_ASN1_SIGNING, EcdsaKeyPair, KeyPair};
use rustls::ServerConfig;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use trail_host::DaemonSecureFile;
use trail_remote::x509;

use crate::support::pem;

const ROOT_KEY_FILE: &str = "root-key.pem";
const ROOT_CERTIFICATE_FILE: &str = "root-cert.pem";
const PRIVATE_KEY_LABEL: &str = "PRIVATE KEY";
const CERTIFICATE_LABEL: &str = "CERTIFICATE";
const ROOT_COMMON_NAME: &str = "Trail Local Capture CA";
/// `keyEncipherment`, the third bit of a KeyUsage.
const KEY_ENCIPHERMENT: u8 = 0x20;
/// id-ce-subjectAltName.
const SUBJECT_ALTERNATIVE_NAME: &[u8] = &[0x55, 0x1D, 0x11];
/// `dNSName` and `iPAddress` of a GeneralName: primitive context tags 2 and 7.
const DNS_NAME: u8 = x509::CONTEXT_SPECIFIC | 2;
const IP_ADDRESS: u8 = x509::CONTEXT_SPECIFIC | 7;

const ROOT_BACKDATE: Duration = Duration::from_secs(3_600);
const ROOT_LIFETIME: Duration = Duration::from_secs(10 * 365 * 24 * 3_600);
const LEAF_BACKDATE: Duration = Duration::from_secs(300);
const LEAF_LIFETIME: Duration = Duration::from_secs(30 * 24 * 3_600);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    // Every critical section here leaves the state whole even if it panics.
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Debug)]
pub enum NetworkProxyCertificateAuthorityError {
    /// Only one of the root's two files is there.
    IncompletePersistedIdentity,
    /// The root certificate is not the certificate of the root key.
    PersistedIdentityMismatch,
    /// A persisted file is not the document it should be.
    UnreadablePersistedIdentity(&'static str),
    Storage(String),
    Cryptography(&'static str),
}

impl fmt::Display for NetworkProxyCertificateAuthorityError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::IncompletePersistedIdentity => f.write_str("The network proxy's root identity is incomplete."),
            Self::PersistedIdentityMismatch => {
                f.write_str("The network proxy's root certificate does not match its key.")
            }
            Self::UnreadablePersistedIdentity(what) => write!(f, "The network proxy's {what} could not be read."),
            Self::Storage(message) => write!(f, "The network proxy's root identity could not be stored: {message}"),
            Self::Cryptography(action) => write!(f, "The network proxy could not {action}."),
        }
    }
}

impl std::error::Error for NetworkProxyCertificateAuthorityError {}

type AuthorityResult<T> = Result<T, NetworkProxyCertificateAuthorityError>;

/// What the proxy answers a TLS handshake for one host with.
#[derive(Clone)]
pub struct NetworkProxyTLSIdentity {
    pub certificate_der: Vec<u8>,
    pub server_config: Arc<ServerConfig>,
}

impl fmt::Debug for NetworkProxyTLSIdentity {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("NetworkProxyTLSIdentity").finish_non_exhaustive()
    }
}

struct SigningKey {
    pkcs8: Vec<u8>,
    pair: EcdsaKeyPair,
}

impl SigningKey {
    fn generate() -> AuthorityResult<Self> {
        let failed = || NetworkProxyCertificateAuthorityError::Cryptography("make a key");
        let document = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, &SystemRandom::new())
            .map_err(|_| failed())?;
        Self::from_pkcs8(document.as_ref()).ok_or_else(failed)
    }

    fn from_pkcs8(pkcs8: &[u8]) -> Option<Self> {
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_ASN1_SIGNING, pkcs8, &SystemRandom::new()).ok()?;
        Some(Self { pkcs8: pkcs8.to_vec(), pair })
    }

    fn subject_public_key_info(&self) -> AuthorityResult<Vec<u8>> {
        let point: [u8; 65] = self
            .pair
            .public_key()
            .as_ref()
            .try_into()
            .map_err(|_| NetworkProxyCertificateAuthorityError::Cryptography("read a public key"))?;
        Ok(x509::p256_subject_public_key_info(&point))
    }

    fn sign(&self, message: &[u8]) -> AuthorityResult<Vec<u8>> {
        self.pair
            .sign(&SystemRandom::new(), message)
            .map(|signature| signature.as_ref().to_vec())
            .map_err(|_| NetworkProxyCertificateAuthorityError::Cryptography("sign a certificate"))
    }
}

#[derive(Default)]
struct Leaves {
    by_host: HashMap<String, (NetworkProxyTLSIdentity, u64)>,
    access_counter: u64,
}

/// Loads or creates one private Trail root and lazily signs per-host leaves. The cache is bounded
/// because a traffic can encounter arbitrary hosts supplied by the inspected app.
pub struct NetworkProxyCertificateAuthority {
    root_key: SigningKey,
    root_name: Vec<u8>,
    root_certificate_der: Vec<u8>,
    leaves: Mutex<Leaves>,
}

impl NetworkProxyCertificateAuthority {
    pub const MAXIMUM_CACHED_LEAF_COUNT: usize = 512;

    /// The root persisted in `storage_directory`, created there when it has none. Without a
    /// directory the root lives only as long as the value.
    pub fn new(storage_directory: Option<&Path>, now: SystemTime) -> AuthorityResult<Self> {
        if let Some(directory) = storage_directory {
            let key_path = directory.join(ROOT_KEY_FILE);
            let certificate_path = directory.join(ROOT_CERTIFICATE_FILE);
            let (key_exists, certificate_exists) = (key_path.exists(), certificate_path.exists());
            if key_exists || certificate_exists {
                if !(key_exists && certificate_exists) {
                    return Err(NetworkProxyCertificateAuthorityError::IncompletePersistedIdentity);
                }
                return Self::load(&key_path, &certificate_path);
            }
        }

        let root_key = SigningKey::generate()?;
        let root_name = x509::common_name(ROOT_COMMON_NAME);
        let extensions =
            vec![x509::authority_basic_constraints(0), x509::key_usage(x509::KEY_CERT_SIGN | x509::CRL_SIGN)];
        let root_certificate_der = certificate(
            &root_key,
            &root_name,
            &root_name,
            &root_key.subject_public_key_info()?,
            (now - ROOT_BACKDATE, now + ROOT_LIFETIME),
            &extensions,
        )?;
        let authority = Self { root_key, root_name, root_certificate_der, leaves: Mutex::default() };
        if let Some(directory) = storage_directory {
            authority.persist(directory)?;
        }
        Ok(authority)
    }

    fn load(key_path: &Path, certificate_path: &Path) -> AuthorityResult<Self> {
        let read = |path: &Path, label: &str, what: &'static str| -> AuthorityResult<Vec<u8>> {
            let text = std::fs::read_to_string(path).map_err(storage)?;
            pem::decode(&text)
                .filter(|document| document.label == label)
                .map(|document| document.der)
                .ok_or(NetworkProxyCertificateAuthorityError::UnreadablePersistedIdentity(what))
        };
        let pkcs8 = read(key_path, PRIVATE_KEY_LABEL, "root key")?;
        let root_key = SigningKey::from_pkcs8(&pkcs8)
            .ok_or(NetworkProxyCertificateAuthorityError::UnreadablePersistedIdentity("root key"))?;
        let root_certificate_der = read(certificate_path, CERTIFICATE_LABEL, "root certificate")?;
        let parts = x509::read_certificate(&root_certificate_der)
            .ok_or(NetworkProxyCertificateAuthorityError::UnreadablePersistedIdentity("root certificate"))?;
        if parts.subject_public_key_info != root_key.subject_public_key_info()? {
            return Err(NetworkProxyCertificateAuthorityError::PersistedIdentityMismatch);
        }
        Ok(Self { root_key, root_name: parts.subject, root_certificate_der, leaves: Mutex::default() })
    }

    pub fn root_certificate_pem(&self) -> String {
        pem::encode(CERTIFICATE_LABEL, &self.root_certificate_der)
    }

    pub fn root_certificate_der(&self) -> &[u8] {
        &self.root_certificate_der
    }

    /// The identity for `host`, signed on first use.
    pub fn identity(&self, host: &str, now: SystemTime) -> AuthorityResult<NetworkProxyTLSIdentity> {
        let host = host.to_lowercase();
        let mut leaves = lock(&self.leaves);
        leaves.access_counter = leaves.access_counter.wrapping_add(1);
        let access = leaves.access_counter;
        if let Some((identity, last_access)) = leaves.by_host.get_mut(&host) {
            *last_access = access;
            return Ok(identity.clone());
        }
        let identity = self.leaf(&host, now)?;
        leaves.by_host.insert(host, (identity.clone(), access));
        if leaves.by_host.len() > Self::MAXIMUM_CACHED_LEAF_COUNT {
            let oldest = leaves.by_host.iter().min_by_key(|(_, (_, last))| *last).map(|(host, _)| host.clone());
            if let Some(oldest) = oldest {
                leaves.by_host.remove(&oldest);
            }
        }
        Ok(identity)
    }

    fn leaf(&self, host: &str, now: SystemTime) -> AuthorityResult<NetworkProxyTLSIdentity> {
        let key = SigningKey::generate()?;
        let name = match host.parse::<IpAddr>() {
            Ok(IpAddr::V4(address)) => x509::encode(IP_ADDRESS, &address.octets()),
            Ok(IpAddr::V6(address)) => x509::encode(IP_ADDRESS, &address.octets()),
            Err(_) => x509::encode(DNS_NAME, host.as_bytes()),
        };
        let alternative_names = x509::sequence(&[
            &x509::object_identifier_encoding(SUBJECT_ALTERNATIVE_NAME),
            &x509::encode(x509::OCTET_STRING, &x509::sequence(&[&name])),
        ]);
        let extensions = vec![
            x509::end_entity_basic_constraints(),
            x509::key_usage(x509::DIGITAL_SIGNATURE | KEY_ENCIPHERMENT),
            x509::extended_key_usage(&[x509::oid::SERVER_AUTH]),
            alternative_names,
        ];
        let certificate_der = certificate(
            &self.root_key,
            &self.root_name,
            &x509::common_name(host),
            &key.subject_public_key_info()?,
            (now - LEAF_BACKDATE, now + LEAF_LIFETIME),
            &extensions,
        )?;
        let server_config = server_config(certificate_der.clone(), key.pkcs8)
            .ok_or(NetworkProxyCertificateAuthorityError::Cryptography("use a host certificate"))?;
        Ok(NetworkProxyTLSIdentity { certificate_der, server_config: Arc::new(server_config) })
    }

    /// The key is readable only by this user; the certificate is what devices are told to trust.
    fn persist(&self, directory: &Path) -> AuthorityResult<()> {
        std::fs::create_dir_all(directory).map_err(storage)?;
        let key = pem::encode(PRIVATE_KEY_LABEL, &self.root_key.pkcs8);
        DaemonSecureFile::write_atomically(key.as_bytes(), &directory.join(ROOT_KEY_FILE)).map_err(storage)?;
        DaemonSecureFile::write_atomically(
            self.root_certificate_pem().as_bytes(),
            &directory.join(ROOT_CERTIFICATE_FILE),
        )
        .map_err(storage)?;
        Ok(())
    }
}

fn storage(error: impl fmt::Display) -> NetworkProxyCertificateAuthorityError {
    NetworkProxyCertificateAuthorityError::Storage(error.to_string())
}

fn certificate(
    issuer_key: &SigningKey,
    issuer: &[u8],
    subject: &[u8],
    subject_public_key_info: &[u8],
    (not_before, not_after): (SystemTime, SystemTime),
    extensions: &[Vec<u8>],
) -> AuthorityResult<Vec<u8>> {
    let mut serial_number = [0u8; 16];
    getrandom::fill(&mut serial_number)
        .map_err(|_| NetworkProxyCertificateAuthorityError::Cryptography("draw a serial number"))?;
    // A positive, non-zero magnitude.
    serial_number[0] = (serial_number[0] & 0x7F) | 0x40;
    let fields = x509::CertificateFields {
        serial_number: &serial_number,
        not_before,
        not_after,
        issuer,
        subject,
        subject_public_key_info,
        extensions,
    };
    let tbs = x509::tbs_certificate(&fields)
        .ok_or(NetworkProxyCertificateAuthorityError::Cryptography("date a certificate"))?;
    let signature = issuer_key.sign(&tbs)?;
    Ok(x509::signed_certificate(&tbs, &signature))
}

fn server_config(certificate_der: Vec<u8>, pkcs8: Vec<u8>) -> Option<ServerConfig> {
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let mut config = ServerConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .ok()?
        .with_no_client_auth()
        .with_single_cert(
            vec![CertificateDer::from(certificate_der)],
            PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(pkcs8)),
        )
        .ok()?;
    config.alpn_protocols = vec![b"http/1.1".to_vec()];
    Some(config)
}

/// Loads the authority on first use and keeps it.
pub struct NetworkProxyCertificateAuthorityStore {
    storage_directory: PathBuf,
    authority: Mutex<Option<Arc<NetworkProxyCertificateAuthority>>>,
}

impl NetworkProxyCertificateAuthorityStore {
    pub fn new(storage_directory: impl Into<PathBuf>) -> Self {
        Self { storage_directory: storage_directory.into(), authority: Mutex::default() }
    }

    /// Reads or writes the root's files: call it off the runtime's threads.
    pub fn load(&self) -> AuthorityResult<Arc<NetworkProxyCertificateAuthority>> {
        let mut authority = lock(&self.authority);
        if let Some(authority) = authority.as_ref() {
            return Ok(authority.clone());
        }
        let created =
            Arc::new(NetworkProxyCertificateAuthority::new(Some(&self.storage_directory), SystemTime::now())?);
        *authority = Some(created.clone());
        Ok(created)
    }
}
