//! The paired iPhones and iPads, one user-only file each under `runtime/remote-access/clients/`.
//! Revoking deletes the file: the device's next connection is refused (the remote request policy).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_host::{DaemonInfrastructureError, DaemonInfrastructureResult, DaemonSecureFile};
use trail_logging::{Area, LogValue, Logger};

use crate::random::lowercase_hex;
use crate::support::{certificate, dates, swift_json};

static LOG: Logger = Logger::new(Area::Daemon, "remote-clients");

/// A paired iPhone or iPad: the device the person allowed at the Mac, and the client certificate
/// this daemon issued for its Secure Enclave key.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct RemoteClientRecord {
    #[serde(rename = "clientID")]
    pub client_id: String,
    #[serde(rename = "deviceName")]
    pub device_name: String,
    #[serde(rename = "deviceModel")]
    pub device_model: String,
    /// SHA-256 (lowercase hex) of the client key's SubjectPublicKeyInfo DER: how a connection's
    /// certificate is matched to this record.
    #[serde(rename = "keyFingerprint")]
    pub key_fingerprint: String,
    /// The client's current certificate; replaced each time the device renews it.
    #[serde(rename = "certificateDER", with = "base64_data")]
    pub certificate_der: Vec<u8>,
    #[serde(rename = "pairedAt", with = "dates::iso8601_date")]
    pub paired_at: SystemTime,
    #[serde(
        rename = "lastSeenAt",
        with = "dates::optional_iso8601_date",
        default,
        skip_serializing_if = "Option::is_none"
    )]
    pub last_seen_at: Option<SystemTime>,
}

impl RemoteClientRecord {
    /// Trail Mobile's greeting over the cable. A fresh nonce on every read keeps a stable
    /// key fingerprint off the socket. Only a list hint, never a pairing or access credential.
    pub fn usb_identity(key_hash: &[u8; 32], nonce: &[u8; 32]) -> [u8; 64] {
        let digest =
            Sha256::new().chain_update(b"trail.mobile.usb.v1").chain_update(nonce).chain_update(key_hash).finalize();
        let mut reply = [0; 64];
        reply[..32].copy_from_slice(nonce);
        reply[32..].copy_from_slice(&digest);
        reply
    }

    /// When the current certificate stops working; `None` when it cannot be read.
    pub fn certificate_expires_at(&self) -> Option<SystemTime> {
        certificate::read_certificate(&self.certificate_der).map(|parts| parts.not_after)
    }
}

/// `Data` as JSON writes it: standard base64 with padding.
mod base64_data {
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use serde::{Deserialize, Deserializer, Serializer};

    pub(super) fn serialize<S: Serializer>(data: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(data))
    }

    pub(super) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
        let text = String::deserialize(deserializer)?;
        STANDARD.decode(text).map_err(|_| serde::de::Error::custom("expected base64 data"))
    }
}

#[derive(Default)]
struct StoreState {
    records: HashMap<String, RemoteClientRecord>,
    loaded: bool,
}

/// The paired clients, read from their folder the first time they are needed.
pub struct RemoteClientStore {
    directory: PathBuf,
    state: Mutex<StoreState>,
}

impl RemoteClientStore {
    const MAXIMUM_FILE_BYTES: usize = 64 * 1024;
    /// `last_seen_at` is written at most this often per client, in seconds.
    pub const LAST_SEEN_WRITE_INTERVAL: f64 = 60.0;

    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self { directory: directory.into(), state: Mutex::new(StoreState::default()) }
    }

    fn state(&self) -> MutexGuard<'_, StoreState> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn list(&self) -> DaemonInfrastructureResult<Vec<RemoteClientRecord>> {
        let mut state = self.state();
        self.load_if_needed(&mut state)?;
        let mut records: Vec<RemoteClientRecord> = state.records.values().cloned().collect();
        records.sort_by(|left, right| {
            left.paired_at.cmp(&right.paired_at).then_with(|| left.client_id.cmp(&right.client_id))
        });
        Ok(records)
    }

    pub fn client(&self, key_fingerprint: &str) -> DaemonInfrastructureResult<Option<RemoteClientRecord>> {
        let mut state = self.state();
        self.load_if_needed(&mut state)?;
        Ok(state.records.values().find(|record| record.key_fingerprint == key_fingerprint).cloned())
    }

    /// Saves a newly paired client. A key paired before is paired once: its older record goes, so
    /// revoking the new client ID never leaves the same key authenticating. Returns the client IDs
    /// it replaced, whose open connections the caller must close.
    pub fn add(&self, record: RemoteClientRecord) -> DaemonInfrastructureResult<Vec<String>> {
        let mut state = self.state();
        self.load_if_needed(&mut state)?;
        let older: Vec<String> = state
            .records
            .values()
            .filter(|older| older.key_fingerprint == record.key_fingerprint && older.client_id != record.client_id)
            .map(|older| older.client_id.clone())
            .collect();
        let mut superseded = Vec::with_capacity(older.len());
        for client_id in older {
            state.records.remove(&client_id);
            DaemonSecureFile::remove_if_present(&self.file(&client_id))?;
            superseded.push(client_id);
        }
        self.write(&record)?;
        state.records.insert(record.client_id.clone(), record);
        Ok(superseded)
    }

    /// Forgets the client; false when it was not paired.
    pub fn revoke(&self, client_id: &str) -> DaemonInfrastructureResult<bool> {
        let mut state = self.state();
        self.load_if_needed(&mut state)?;
        if state.records.remove(client_id).is_none() {
            return Ok(false);
        }
        DaemonSecureFile::remove_if_present(&self.file(client_id))?;
        Ok(true)
    }

    /// Keeps the certificate a paired client just renewed; `None` when it is not (or no longer)
    /// paired, so a revoked device never gets a record back.
    pub fn replace_certificate(
        &self,
        client_id: &str,
        certificate_der: Vec<u8>,
    ) -> DaemonInfrastructureResult<Option<RemoteClientRecord>> {
        let mut state = self.state();
        self.load_if_needed(&mut state)?;
        let Some(mut record) = state.records.get(client_id).cloned() else { return Ok(None) };
        record.certificate_der = certificate_der;
        self.write(&record)?;
        state.records.insert(client_id.to_owned(), record.clone());
        Ok(Some(record))
    }

    /// Returns whether the last-seen date changed, at most once per `LAST_SEEN_WRITE_INTERVAL`.
    pub fn touch(&self, client_id: &str, now: SystemTime) -> bool {
        let mut state = self.state();
        let Some(mut record) = state.records.get(client_id).cloned() else { return false };
        if let Some(last) = record.last_seen_at
            && dates::interval(now, last) < Self::LAST_SEEN_WRITE_INTERVAL
        {
            return false;
        }
        record.last_seen_at = Some(now);
        state.records.insert(client_id.to_owned(), record.clone());
        if let Err(error) = self.write(&record) {
            LOG.debug(
                "Remote client last-seen write failed",
                &[("client", LogValue::id(client_id)), ("error.type", LogValue::error(&error))],
            );
        }
        true
    }

    pub fn key_fingerprint(subject_public_key_info_der: &[u8]) -> String {
        lowercase_hex(&Sha256::digest(subject_public_key_info_der))
    }

    fn load_if_needed(&self, state: &mut StoreState) -> DaemonInfrastructureResult<()> {
        if state.loaded {
            return Ok(());
        }
        DaemonSecureFile::prepare_directory(&self.directory)?;
        let entries = std::fs::read_dir(&self.directory).map_err(|error| {
            DaemonInfrastructureError::from_io("list_directory", self.directory.to_string_lossy(), &error)
        })?;
        for entry in entries {
            let entry = entry.map_err(|error| {
                DaemonInfrastructureError::from_io("list_directory", self.directory.to_string_lossy(), &error)
            })?;
            let name = entry.file_name().to_string_lossy().into_owned();
            if !name.ends_with(".json") {
                continue;
            }
            match self.read_record(&entry.path(), &name) {
                Ok(record) => {
                    state.records.insert(record.client_id.clone(), record);
                }
                // A damaged record pairs nobody: that device pairs again.
                Err(reason) => LOG.debug(
                    "Ignoring an unreadable paired-client record",
                    &[("file", LogValue::private(&name)), ("error.type", LogValue::public(reason))],
                ),
            }
        }
        state.loaded = true;
        Ok(())
    }

    fn read_record(&self, path: &Path, name: &str) -> Result<RemoteClientRecord, &'static str> {
        let data = DaemonSecureFile::read_user_only(path, Self::MAXIMUM_FILE_BYTES)
            .map_err(|_| "DaemonInfrastructureError")?;
        let record: RemoteClientRecord = serde_json::from_slice(&data).map_err(|_| "DecodingError")?;
        if self.file(&record.client_id).file_name().map(|file| file.to_string_lossy().into_owned()).as_deref()
            != Some(name)
        {
            return Err("DaemonInfrastructureError");
        }
        Ok(record)
    }

    fn write(&self, record: &RemoteClientRecord) -> DaemonInfrastructureResult<()> {
        DaemonSecureFile::prepare_directory(&self.directory)?;
        let data = swift_json::to_vec(record)
            .map_err(|_| DaemonInfrastructureError::invalid_state("remote_client_record_encoding_failed"))?;
        DaemonSecureFile::write_atomically(&data, &self.file(&record.client_id))
    }

    fn file(&self, client_id: &str) -> PathBuf {
        // Client IDs are daemon-made (`client-<hex>`); never a path from the wire.
        let safe: String = client_id
            .chars()
            .filter(|character| character.is_alphabetic() || character.is_numeric() || *character == '-')
            .collect();
        self.directory.join(format!("{safe}.json"))
    }
}
