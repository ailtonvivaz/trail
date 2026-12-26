//! A bounded, content-addressed store for captured HTTP body bytes.

use std::collections::HashMap;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::support::{atomic_write, swift_json};
use crate::tools::network_event_models::{NetworkBodyReference, is_sha256};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct NetworkBodyStoreLimits {
    pub maximum_captured_bytes_per_body: usize,
    pub maximum_stored_bytes: usize,
    pub maximum_entry_count: usize,
}

impl NetworkBodyStoreLimits {
    pub const DEFAULT: Self = Self {
        maximum_captured_bytes_per_body: 4 * 1_024 * 1_024,
        maximum_stored_bytes: 256 * 1_024 * 1_024,
        maximum_entry_count: 2_048,
    };

    pub fn new(
        maximum_captured_bytes_per_body: usize,
        maximum_stored_bytes: usize,
        maximum_entry_count: usize,
    ) -> Result<Self, NetworkBodyStoreError> {
        if maximum_stored_bytes < maximum_captured_bytes_per_body {
            return Err(NetworkBodyStoreError::InvalidLimits { reason: "maximumStoredBytes".into() });
        }
        if maximum_entry_count == 0 {
            return Err(NetworkBodyStoreError::InvalidLimits { reason: "maximumEntryCount".into() });
        }
        Ok(Self { maximum_captured_bytes_per_body, maximum_stored_bytes, maximum_entry_count })
    }
}

impl Default for NetworkBodyStoreLimits {
    fn default() -> Self {
        Self::DEFAULT
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NetworkBodyStoreStatistics {
    pub entry_count: usize,
    pub stored_byte_count: usize,
    /// Oldest first. Reads do not mutate this deterministic FIFO order.
    pub sha256_in_eviction_order: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkBodyStoreError {
    InvalidLimits { reason: String },
    InvalidDeclaredByteCount { declared: i64, supplied: usize },
    MissingBody { sha256: String },
    InvalidBodyFile { sha256: String },
    CorruptBody { sha256: String, expected_byte_count: i64, actual_byte_count: usize, actual_sha256: String },
    CorruptIndex { reason: String },
    Io { operation: String, path: String, description: String },
}

impl fmt::Display for NetworkBodyStoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidLimits { reason } => write!(f, "invalidLimits(reason: {reason:?})"),
            Self::InvalidDeclaredByteCount { declared, supplied } => {
                write!(f, "invalidDeclaredByteCount(declared: {declared}, supplied: {supplied})")
            }
            Self::MissingBody { sha256 } => write!(f, "missingBody(sha256: {sha256:?})"),
            Self::InvalidBodyFile { sha256 } => write!(f, "invalidBodyFile(sha256: {sha256:?})"),
            Self::CorruptBody { sha256, expected_byte_count, actual_byte_count, actual_sha256 } => write!(
                f,
                "corruptBody(sha256: {sha256:?}, expectedByteCount: {expected_byte_count}, actualByteCount: {actual_byte_count}, actualSHA256: {actual_sha256:?})"
            ),
            Self::CorruptIndex { reason } => write!(f, "corruptIndex(reason: {reason:?})"),
            Self::Io { operation, path, description } => {
                write!(f, "io(operation: {operation:?}, path: {path:?}, description: {description:?})")
            }
        }
    }
}

impl std::error::Error for NetworkBodyStoreError {}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Entry {
    sha256: String,
    #[serde(rename = "capturedCount")]
    captured_count: i64,
    sequence: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct Manifest {
    version: i64,
    #[serde(rename = "nextSequence")]
    next_sequence: u64,
    entries: Vec<Entry>,
}

#[derive(Default)]
struct State {
    entries_by_sha256: HashMap<String, Entry>,
    next_sequence: u64,
    is_prepared: bool,
}

const MANIFEST_VERSION: i64 = 1;
const MANIFEST_FILENAME: &str = "index.json";
const BODY_EXTENSION: &str = "body";

/// A bounded, content-addressed store for captured HTTP body bytes.
///
/// The digest addresses the bytes that are actually retained. `byte_count` on the returned
/// reference continues to describe the complete observed body, so truncated traffic remain
/// honest without pretending that unavailable bytes participated in the digest.
///
/// Every operation is synchronous file work done under one lock, in call order.
pub struct NetworkBodyStore {
    directory: PathBuf,
    limits: NetworkBodyStoreLimits,
    state: Mutex<State>,
}

type StoreResult<T> = Result<T, NetworkBodyStoreError>;

impl NetworkBodyStore {
    pub fn new(directory: impl AsRef<Path>, limits: NetworkBodyStoreLimits) -> Self {
        Self {
            directory: trail_host::paths::standardized(directory.as_ref()),
            limits,
            state: Mutex::new(State::default()),
        }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // The state is replaced whole at the end of each step, so a panic leaves it consistent.
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    #[allow(clippy::too_many_arguments)]
    pub fn store(
        &self,
        supplied_bytes: &[u8],
        declared_byte_count: Option<i64>,
        media_type: Option<String>,
        charset: Option<String>,
        content_encoding: Option<String>,
        filename: Option<String>,
    ) -> StoreResult<NetworkBodyReference> {
        let mut state = self.lock();
        self.prepare_if_needed(&mut state)?;

        let supplied_count = supplied_bytes.len();
        let byte_count = declared_byte_count.unwrap_or(supplied_count as i64);
        if byte_count < 0 || (byte_count as u64) < supplied_count as u64 {
            return Err(NetworkBodyStoreError::InvalidDeclaredByteCount {
                declared: byte_count,
                supplied: supplied_count,
            });
        }
        let captured = &supplied_bytes[..supplied_count.min(self.limits.maximum_captured_bytes_per_body)];
        let sha256 = sha256_hex(captured);
        let captured_count = captured.len() as i64;
        let reference = NetworkBodyReference::new(
            sha256.clone(),
            byte_count,
            captured_count,
            media_type,
            charset,
            content_encoding,
            filename,
            captured_count < byte_count,
        )
        .map_err(|error| NetworkBodyStoreError::CorruptIndex { reason: error.message })?;

        if let Some(existing) = state.entries_by_sha256.get(&sha256).cloned() {
            self.read_and_verify(&existing)?;
            return Ok(reference);
        }

        let path = self.body_path(&sha256);
        perform_io("write-body", &path, || atomic_write(&path, captured))?;
        let sequence = state.next_sequence;
        state.next_sequence = sequence
            .checked_add(1)
            .ok_or_else(|| NetworkBodyStoreError::CorruptIndex { reason: "sequence-overflow".into() })?;
        state.entries_by_sha256.insert(sha256.clone(), Entry { sha256, captured_count, sequence });
        self.evict_if_needed(&mut state)?;
        self.persist_manifest(&state)?;
        Ok(reference)
    }

    pub fn read(&self, reference: &NetworkBodyReference) -> StoreResult<Vec<u8>> {
        let mut state = self.lock();
        self.prepare_if_needed(&mut state)?;
        let Some(entry) = state.entries_by_sha256.get(&reference.sha256).cloned() else {
            return Err(NetworkBodyStoreError::MissingBody { sha256: reference.sha256.clone() });
        };
        let data = self.read_and_verify(&entry)?;
        if data.len() as i64 != reference.captured_count {
            return Err(NetworkBodyStoreError::CorruptBody {
                sha256: reference.sha256.clone(),
                expected_byte_count: reference.captured_count,
                actual_byte_count: data.len(),
                actual_sha256: sha256_hex(&data),
            });
        }
        Ok(data)
    }

    pub fn statistics(&self) -> StoreResult<NetworkBodyStoreStatistics> {
        let mut state = self.lock();
        self.prepare_if_needed(&mut state)?;
        let ordered = ordered_entries(&state);
        Ok(NetworkBodyStoreStatistics {
            entry_count: ordered.len(),
            stored_byte_count: stored_byte_count(&ordered)? as usize,
            sha256_in_eviction_order: ordered.into_iter().map(|entry| entry.sha256).collect(),
        })
    }

    fn prepare_if_needed(&self, state: &mut State) -> StoreResult<()> {
        if state.is_prepared {
            return Ok(());
        }
        perform_io("create-directory", &self.directory, || std::fs::create_dir_all(&self.directory))?;

        let mut recovered_entries: HashMap<String, Entry> = HashMap::new();
        let mut recovered_next_sequence: u64 = 0;
        let manifest_path = self.directory.join(MANIFEST_FILENAME);
        if manifest_path.exists() {
            let manifest_data = perform_io("read-index", &manifest_path, || std::fs::read(&manifest_path))?;
            let manifest: Manifest = serde_json::from_slice(&manifest_data)
                .map_err(|error| NetworkBodyStoreError::CorruptIndex { reason: error.to_string() })?;
            if manifest.version != MANIFEST_VERSION {
                return Err(NetworkBodyStoreError::CorruptIndex { reason: "unsupported-version".into() });
            }
            recovered_next_sequence = manifest.next_sequence;
            for entry in manifest.entries {
                if !is_sha256(&entry.sha256) || entry.captured_count < 0 {
                    return Err(NetworkBodyStoreError::CorruptIndex { reason: "invalid-entry".into() });
                }
                if recovered_entries.contains_key(&entry.sha256) {
                    return Err(NetworkBodyStoreError::CorruptIndex { reason: "duplicate-entry".into() });
                }
                let path = self.body_path(&entry.sha256);
                if !path.exists() {
                    // A stale manifest can be left by a process termination between an eviction
                    // and its atomic index replacement. Missing entries are repaired below.
                    continue;
                }
                let size = body_file_size(&path, &entry.sha256)?;
                if size != entry.captured_count as u64 {
                    return Err(NetworkBodyStoreError::CorruptIndex { reason: "body-size-mismatch".into() });
                }
                let candidate = entry
                    .sequence
                    .checked_add(1)
                    .ok_or_else(|| NetworkBodyStoreError::CorruptIndex { reason: "sequence-overflow".into() })?;
                recovered_entries.insert(entry.sha256.clone(), entry);
                recovered_next_sequence = recovered_next_sequence.max(candidate);
            }
        }

        let names = perform_io("list-directory", &self.directory, || {
            std::fs::read_dir(&self.directory)?
                .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
                .collect::<std::io::Result<Vec<String>>>()
        })?;
        let mut orphaned: Vec<String> = names
            .into_iter()
            .filter(|name| !name.starts_with('.'))
            .filter_map(|name| {
                let sha256 = name.strip_suffix(&format!(".{BODY_EXTENSION}"))?.to_owned();
                (is_sha256(&sha256) && !recovered_entries.contains_key(&sha256)).then_some(sha256)
            })
            .collect();
        orphaned.sort();
        for sha256 in orphaned {
            let path = self.body_path(&sha256);
            let byte_count = body_file_size(&path, &sha256)?;
            let orphaned_data = perform_io("read-body", &path, || std::fs::read(&path))?;
            let actual_sha256 = sha256_hex(&orphaned_data);
            if actual_sha256 != sha256 {
                return Err(NetworkBodyStoreError::CorruptBody {
                    sha256,
                    expected_byte_count: byte_count as i64,
                    actual_byte_count: orphaned_data.len(),
                    actual_sha256,
                });
            }
            let sequence = recovered_next_sequence;
            let incremented = sequence
                .checked_add(1)
                .ok_or_else(|| NetworkBodyStoreError::CorruptIndex { reason: "sequence-overflow".into() })?;
            recovered_entries.insert(sha256.clone(), Entry { sha256, captured_count: byte_count as i64, sequence });
            recovered_next_sequence = incremented;
        }

        state.entries_by_sha256 = recovered_entries;
        state.next_sequence = recovered_next_sequence;
        state.is_prepared = true;
        let finished = self.evict_if_needed(state).and_then(|()| self.persist_manifest(state));
        if finished.is_err() {
            state.is_prepared = false;
        }
        finished
    }

    fn evict_if_needed(&self, state: &mut State) -> StoreResult<()> {
        let mut entries = ordered_entries(state);
        let mut stored = stored_byte_count(&entries)?;
        let mut index = 0;
        while entries.len() - index > self.limits.maximum_entry_count
            || stored > self.limits.maximum_stored_bytes as i64
        {
            let Some(victim) = entries.get(index) else {
                return Err(NetworkBodyStoreError::CorruptIndex { reason: "eviction-underflow".into() });
            };
            let path = self.body_path(&victim.sha256);
            perform_io("evict-body", &path, || std::fs::remove_file(&path))?;
            state.entries_by_sha256.remove(&victim.sha256);
            stored -= victim.captured_count;
            index += 1;
        }
        entries.clear();
        Ok(())
    }

    fn read_and_verify(&self, entry: &Entry) -> StoreResult<Vec<u8>> {
        let path = self.body_path(&entry.sha256);
        if !path.exists() {
            return Err(NetworkBodyStoreError::MissingBody { sha256: entry.sha256.clone() });
        }
        body_file_size(&path, &entry.sha256)?;
        let data = perform_io("read-body", &path, || std::fs::read(&path))?;
        let actual_sha256 = sha256_hex(&data);
        if data.len() as i64 != entry.captured_count || actual_sha256 != entry.sha256 {
            return Err(NetworkBodyStoreError::CorruptBody {
                sha256: entry.sha256.clone(),
                expected_byte_count: entry.captured_count,
                actual_byte_count: data.len(),
                actual_sha256,
            });
        }
        Ok(data)
    }

    fn persist_manifest(&self, state: &State) -> StoreResult<()> {
        let manifest =
            Manifest { version: MANIFEST_VERSION, next_sequence: state.next_sequence, entries: ordered_entries(state) };
        let data = swift_json::to_vec(&manifest)
            .map_err(|error| NetworkBodyStoreError::CorruptIndex { reason: error.to_string() })?;
        let path = self.directory.join(MANIFEST_FILENAME);
        perform_io("write-index", &path, || atomic_write(&path, &data))
    }

    fn body_path(&self, sha256: &str) -> PathBuf {
        self.directory.join(format!("{sha256}.{BODY_EXTENSION}"))
    }
}

fn ordered_entries(state: &State) -> Vec<Entry> {
    let mut entries: Vec<Entry> = state.entries_by_sha256.values().cloned().collect();
    entries.sort_by(|left, right| (left.sequence, &left.sha256).cmp(&(right.sequence, &right.sha256)));
    entries
}

fn stored_byte_count(entries: &[Entry]) -> StoreResult<i64> {
    entries.iter().try_fold(0i64, |total, entry| {
        total
            .checked_add(entry.captured_count)
            .ok_or_else(|| NetworkBodyStoreError::CorruptIndex { reason: "stored-byte-count-overflow".into() })
    })
}

/// The size of a body file that is a regular file and not a link.
fn body_file_size(path: &Path, sha256: &str) -> StoreResult<u64> {
    let metadata = perform_io("inspect-body", path, || std::fs::symlink_metadata(path))?;
    if !metadata.file_type().is_file() {
        return Err(NetworkBodyStoreError::InvalidBodyFile { sha256: sha256.to_owned() });
    }
    Ok(metadata.len())
}

fn perform_io<T>(operation: &str, path: &Path, body: impl FnOnce() -> std::io::Result<T>) -> StoreResult<T> {
    body().map_err(|error| NetworkBodyStoreError::Io {
        operation: operation.to_owned(),
        path: path.display().to_string(),
        description: error.to_string(),
    })
}

pub(crate) fn sha256_hex(data: &[u8]) -> String {
    let digest = Sha256::digest(data);
    let mut text = String::with_capacity(64);
    for byte in digest {
        text.push_str(&format!("{byte:02x}"));
    }
    text
}

#[cfg(test)]
mod tests {
    use super::*;

    fn limits(per_body: usize, stored: usize, entries: usize) -> NetworkBodyStoreLimits {
        NetworkBodyStoreLimits::new(per_body, stored, entries).unwrap()
    }

    fn store_bytes(store: &NetworkBodyStore, bytes: &[u8]) -> NetworkBodyReference {
        store.store(bytes, None, None, None, None, None).unwrap()
    }

    fn expect_missing(reference: &NetworkBodyReference, store: &NetworkBodyStore) {
        assert_eq!(
            store.read(reference).unwrap_err(),
            NetworkBodyStoreError::MissingBody { sha256: reference.sha256.clone() }
        );
    }

    #[test]
    fn stores_a_bounded_prefix_with_complete_typed_metadata() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), limits(4, 16, 4));
        let reference = store
            .store(
                b"abcdefgh",
                None,
                Some("text/plain".into()),
                Some("utf-8".into()),
                Some("gzip".into()),
                Some("sample.txt".into()),
            )
            .unwrap();

        assert_eq!(reference.sha256, "88d4266fd4e6338d13b845fcf289579d209c897823b9217da3e161936f031589");
        assert_eq!(reference.byte_count, 8);
        assert_eq!(reference.captured_count, 4);
        assert_eq!(reference.media_type.as_deref(), Some("text/plain"));
        assert_eq!(reference.charset.as_deref(), Some("utf-8"));
        assert_eq!(reference.content_encoding.as_deref(), Some("gzip"));
        assert_eq!(reference.filename.as_deref(), Some("sample.txt"));
        assert!(reference.truncated);
        assert_eq!(store.read(&reference).unwrap(), b"abcd");
    }

    #[test]
    fn an_observed_complete_size_may_exceed_an_already_bounded_supplied_prefix() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), limits(8, 16, 4));
        let reference = store.store(b"prefix", Some(800), None, None, None, None).unwrap();
        assert_eq!(reference.byte_count, 800);
        assert_eq!(reference.captured_count, 6);
        assert!(reference.truncated);
        assert_eq!(store.read(&reference).unwrap(), b"prefix");
    }

    #[test]
    fn concurrent_equal_bodies_coalesce_into_one_content_addressed_entry() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), limits(1_024, 8_192, 64));
        let body = vec![0x5au8; 512];
        let references: Vec<NetworkBodyReference> = std::thread::scope(|scope| {
            let handles: Vec<_> = (0..32)
                .map(|_| {
                    scope.spawn(|| {
                        store.store(&body, None, Some("application/octet-stream".into()), None, None, None).unwrap()
                    })
                })
                .collect();
            handles.into_iter().map(|handle| handle.join().unwrap()).collect()
        });
        let digests: std::collections::HashSet<&String> =
            references.iter().map(|reference| &reference.sha256).collect();
        assert_eq!(digests.len(), 1);
        let statistics = store.statistics().unwrap();
        assert_eq!(statistics.entry_count, 1);
        assert_eq!(statistics.stored_byte_count, body.len());
        assert_eq!(store.read(&references[0]).unwrap(), body);
    }

    #[test]
    fn body_corruption_is_detected_by_size_and_digest() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), NetworkBodyStoreLimits::DEFAULT);
        let reference = store_bytes(&store, b"original");
        atomic_write(&directory.path().join(format!("{}.body", reference.sha256)), b"corrupt").unwrap();

        match store.read(&reference).unwrap_err() {
            NetworkBodyStoreError::CorruptBody { sha256, expected_byte_count, actual_byte_count, actual_sha256 } => {
                assert_eq!(sha256, reference.sha256);
                assert_eq!(expected_byte_count, reference.captured_count);
                assert_eq!(actual_byte_count, 7);
                assert_ne!(actual_sha256, reference.sha256);
            }
            other => panic!("Unexpected store error: {other}"),
        }
    }

    #[test]
    fn fifo_eviction_is_stable_across_store_restart() {
        let directory = tempfile::tempdir().unwrap();
        let limits = limits(4, 8, 2);
        let first_store = NetworkBodyStore::new(directory.path(), limits);
        let first = store_bytes(&first_store, b"aaaa");
        let second = store_bytes(&first_store, b"bbbb");
        let third = store_bytes(&first_store, b"cccc");

        let first_statistics = first_store.statistics().unwrap();
        assert_eq!(first_statistics.sha256_in_eviction_order, vec![second.sha256.clone(), third.sha256.clone()]);
        expect_missing(&first, &first_store);
        assert_eq!(first_store.read(&second).unwrap(), b"bbbb");
        assert_eq!(first_store.read(&third).unwrap(), b"cccc");

        let restarted_store = NetworkBodyStore::new(directory.path(), limits);
        assert_eq!(restarted_store.statistics().unwrap(), first_statistics);
        expect_missing(&first, &restarted_store);
        assert_eq!(restarted_store.read(&second).unwrap(), b"bbbb");
        assert_eq!(restarted_store.read(&third).unwrap(), b"cccc");
    }

    #[test]
    fn storage_bytes_independently_evict_the_oldest_body() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), limits(5, 6, 10));
        let first = store_bytes(&store, b"11111");
        let second = store_bytes(&store, b"22");
        expect_missing(&first, &store);
        assert_eq!(store.read(&second).unwrap(), b"22");
        assert_eq!(store.statistics().unwrap().stored_byte_count, 2);
    }

    #[test]
    fn a_corrupt_persistent_index_fails_with_a_typed_error() {
        let directory = tempfile::tempdir().unwrap();
        atomic_write(&directory.path().join("index.json"), b"not-json").unwrap();
        let store = NetworkBodyStore::new(directory.path(), NetworkBodyStoreLimits::DEFAULT);
        assert!(matches!(store.statistics(), Err(NetworkBodyStoreError::CorruptIndex { .. })));
    }

    #[test]
    fn declared_byte_count_cannot_be_smaller_than_supplied_bytes() {
        let directory = tempfile::tempdir().unwrap();
        let store = NetworkBodyStore::new(directory.path(), NetworkBodyStoreLimits::DEFAULT);
        assert_eq!(
            store.store(b"four", Some(3), None, None, None, None).unwrap_err(),
            NetworkBodyStoreError::InvalidDeclaredByteCount { declared: 3, supplied: 4 }
        );
    }

    #[test]
    fn orphaned_bodies_are_recovered_in_digest_order_and_the_index_keeps_swift_bytes() {
        let directory = tempfile::tempdir().unwrap();
        let persisted = {
            let store = NetworkBodyStore::new(directory.path(), limits(8, 64, 8));
            store_bytes(&store, b"persisted")
        };
        let orphan_sha256 = sha256_hex(b"orphan");
        std::fs::write(directory.path().join(format!("{orphan_sha256}.body")), b"orphan").unwrap();

        let reopened = NetworkBodyStore::new(directory.path(), limits(8, 64, 8));
        assert_eq!(
            reopened.statistics().unwrap().sha256_in_eviction_order,
            vec![persisted.sha256.clone(), orphan_sha256.clone()]
        );
        assert_eq!(reopened.read(&persisted).unwrap(), b"persiste");
        let manifest = std::fs::read_to_string(directory.path().join("index.json")).unwrap();
        assert_eq!(
            manifest,
            format!(
                r#"{{"entries":[{{"capturedCount":8,"sequence":0,"sha256":"{}"}},{{"capturedCount":6,"sequence":1,"sha256":"{}"}}],"nextSequence":2,"version":1}}"#,
                persisted.sha256, orphan_sha256
            )
        );
        assert_eq!(
            NetworkBodyStoreLimits::new(8, 4, 1).unwrap_err(),
            NetworkBodyStoreError::InvalidLimits { reason: "maximumStoredBytes".into() }
        );
    }
}
