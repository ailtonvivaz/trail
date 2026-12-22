//! Saved deep links, one document per application.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_application::{SavedDeepLink, SavedDeepLinkCollection, SavedDeepLinkLimits, absolute_url_string};
use trail_base::TrailError;
use trail_logging::{Area, LogValue, Logger};

use crate::foundation_json::{self, Layout, Slashes};
use trail_host::DaemonSecureFile;
use crate::text::trimmed;

static LOG: Logger = Logger::new(Area::Daemon, "deep-links");

const CURRENT_SCHEMA_VERSION: u16 = 1;
const IDENTIFIER_ATTEMPT_LIMIT: usize = 8;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DaemonDeepLinkStoreLimits {
    pub maximum_links_per_application: usize,
    pub maximum_document_byte_count: usize,
}

impl DaemonDeepLinkStoreLimits {
    pub fn new(
        maximum_links_per_application: usize,
        maximum_document_byte_count: usize,
    ) -> Result<Self, DaemonDeepLinkStoreError> {
        let invalid = |reason: &str| DaemonDeepLinkStoreError::InvalidLimits { reason: reason.to_owned() };
        if maximum_links_per_application == 0 {
            return Err(invalid("maximumLinksPerApplication"));
        }
        if maximum_document_byte_count == 0 {
            return Err(invalid("maximumDocumentByteCount"));
        }
        Ok(Self {
            maximum_links_per_application,
            maximum_document_byte_count,
        })
    }
}

impl Default for DaemonDeepLinkStoreLimits {
    fn default() -> Self {
        Self {
            maximum_links_per_application: 500,
            maximum_document_byte_count: 2 * 1_024 * 1_024,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DaemonDeepLinkStoreError {
    InvalidLimits { reason: String },
    InvalidIdentifier,
    IdentifierGenerationFailed,
    CollectionLimitExceeded { application_id: String, maximum: usize },
    DocumentLimitExceeded { application_id: String, maximum_byte_count: usize },
    CorruptCollection { application_id: String, path: String, reason: String },
    Io { operation: String, path: String, description: String },
    /// The application id or the link breaks the saved deep link contract.
    Contract(TrailError),
}

impl fmt::Display for DaemonDeepLinkStoreError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidLimits { reason } => write!(f, "invalidLimits({reason})"),
            Self::InvalidIdentifier => f.write_str("invalidIdentifier"),
            Self::IdentifierGenerationFailed => f.write_str("identifierGenerationFailed"),
            Self::CollectionLimitExceeded { .. } => f.write_str("collectionLimitExceeded"),
            Self::DocumentLimitExceeded { .. } => f.write_str("documentLimitExceeded"),
            Self::CorruptCollection { .. } => f.write_str("corruptCollection"),
            Self::Io { operation, .. } => write!(f, "io({operation})"),
            Self::Contract(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for DaemonDeepLinkStoreError {}

impl From<TrailError> for DaemonDeepLinkStoreError {
    fn from(error: TrailError) -> Self {
        Self::Contract(error)
    }
}

type StoreResult<T> = Result<T, DaemonDeepLinkStoreError>;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredLink {
    id: String,
    name: String,
    url: String,
    #[serde(rename = "createdAt", with = "crate::dates::iso8601")]
    created_at: SystemTime,
    sequence: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Document {
    #[serde(rename = "schemaVersion")]
    schema_version: u16,
    #[serde(rename = "applicationId")]
    application_id: String,
    #[serde(rename = "nextSequence")]
    next_sequence: u64,
    links: Vec<StoredLink>,
}

pub type MakeUuid = Arc<dyn Fn() -> uuid::Uuid + Send + Sync>;
pub type Now = Arc<dyn Fn() -> SystemTime + Send + Sync>;

/// Persistence of application-scoped saved deep links.
///
/// The store owns the complete read-modify-write transaction. Each candidate document is written
/// atomically before the in-memory cache advances, so concurrent callers cannot lose an update and
/// failed writes cannot expose state that was never persisted.
pub struct DaemonDeepLinkStore {
    directory: PathBuf,
    limits: DaemonDeepLinkStoreLimits,
    now: Now,
    make_uuid: MakeUuid,
    documents: Mutex<HashMap<String, Document>>,
}

impl DaemonDeepLinkStore {
    pub fn new(data_directory: &Path) -> Self {
        Self::with(
            data_directory,
            DaemonDeepLinkStoreLimits::default(),
            Arc::new(SystemTime::now),
            Arc::new(uuid::Uuid::new_v4),
        )
    }

    pub fn with(data_directory: &Path, limits: DaemonDeepLinkStoreLimits, now: Now, make_uuid: MakeUuid) -> Self {
        Self {
            directory: data_directory.join("deep-links").join("v1"),
            limits,
            now,
            make_uuid,
            documents: Mutex::new(HashMap::new()),
        }
    }

    fn documents(&self) -> MutexGuard<'_, HashMap<String, Document>> {
        self.documents.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub fn list(&self, application_id: &str) -> StoreResult<SavedDeepLinkCollection> {
        let document = self.load_document(&mut self.documents(), application_id)?;
        self.collection(&document)
    }

    /// `url` is the absolute, encoded string (`absolute_url_string`).
    pub fn save(&self, application_id: &str, url: &str, name: Option<&str>) -> StoreResult<SavedDeepLink> {
        let mut documents = self.documents();
        let mut document = self.load_document(&mut documents, application_id)?;
        if document.links.len() >= self.limits.maximum_links_per_application {
            return Err(DaemonDeepLinkStoreError::CollectionLimitExceeded {
                application_id: application_id.to_owned(),
                maximum: self.limits.maximum_links_per_application,
            });
        }
        let Some(next_sequence) = document.next_sequence.checked_add(1) else {
            return Err(self.corruption(application_id, "sequence-overflow"));
        };

        let resolved_name = name.map(trimmed).filter(|name| !name.is_empty()).unwrap_or(url);
        let taken: HashSet<&str> = document.links.iter().map(|link| link.id.as_str()).collect();
        let id = self.create_unique_identifier(&taken)?;
        let link = SavedDeepLink::new(id, application_id, resolved_name, url, (self.now)())?;
        let stored = StoredLink {
            id: link.id.clone(),
            name: link.name.clone(),
            url: link.url.clone(),
            created_at: link.created_at,
            sequence: document.next_sequence,
        };
        document.schema_version = CURRENT_SCHEMA_VERSION;
        document.next_sequence = next_sequence;
        document.links.insert(0, stored);
        self.persist(&document)?;
        documents.insert(application_id.to_owned(), document);
        Ok(link)
    }

    pub fn delete(&self, application_id: &str, id: &str) -> StoreResult<bool> {
        if !is_safe_identifier(id) {
            return Err(DaemonDeepLinkStoreError::InvalidIdentifier);
        }
        let mut documents = self.documents();
        let mut document = self.load_document(&mut documents, application_id)?;
        let count = document.links.len();
        document.links.retain(|link| link.id != id);
        if document.links.len() == count {
            return Ok(false);
        }
        self.persist(&document)?;
        documents.insert(application_id.to_owned(), document);
        Ok(true)
    }

    fn load_document(
        &self,
        documents: &mut HashMap<String, Document>,
        application_id: &str,
    ) -> StoreResult<Document> {
        // Validate before deriving a filename or consulting the cache.
        SavedDeepLinkCollection::new(application_id, Vec::new())?;
        if let Some(cached) = documents.get(application_id) {
            return Ok(cached.clone());
        }

        let path = self.document_path(application_id);
        if !path.exists() {
            return Ok(Document {
                schema_version: CURRENT_SCHEMA_VERSION,
                application_id: application_id.to_owned(),
                next_sequence: 0,
                links: Vec::new(),
            });
        }

        let data = DaemonSecureFile::read_user_only(&path, self.limits.maximum_document_byte_count)
            .map_err(|error| io_failure("read", &path, &error))?;
        let decoded: Document = serde_json::from_slice(&data)
            .map_err(|error| self.corruption(application_id, &format!("decode:{error}")))?;
        let validated = self.validate(decoded, application_id)?;
        documents.insert(application_id.to_owned(), validated.clone());
        Ok(validated)
    }

    fn validate(&self, mut document: Document, application_id: &str) -> StoreResult<Document> {
        if document.schema_version != CURRENT_SCHEMA_VERSION {
            return Err(self.corruption(application_id, "unsupported-schema-version"));
        }
        if document.application_id != application_id {
            return Err(self.corruption(application_id, "application-identity-mismatch"));
        }
        if document.links.len() > self.limits.maximum_links_per_application {
            return Err(self.corruption(application_id, "entry-limit"));
        }

        let mut seen_ids = HashSet::new();
        let mut seen_sequences = HashSet::new();
        for stored in &document.links {
            if !(stored.sequence < document.next_sequence
                && seen_sequences.insert(stored.sequence)
                && seen_ids.insert(stored.id.clone())
                && absolute_url_string(&stored.url).as_deref() == Some(stored.url.as_str()))
            {
                return Err(self.corruption(application_id, "invalid-entry"));
            }
            if let Err(error) = SavedDeepLink::new(
                stored.id.clone(),
                application_id,
                stored.name.clone(),
                stored.url.clone(),
                stored.created_at,
            ) {
                return Err(self.corruption(application_id, &format!("invalid-entry:{error}")));
            }
        }

        document
            .links
            .sort_by(|left, right| right.sequence.cmp(&left.sequence).then_with(|| left.id.cmp(&right.id)));
        Ok(document)
    }

    fn collection(&self, document: &Document) -> StoreResult<SavedDeepLinkCollection> {
        let application_id = document.application_id.as_str();
        let mut links = Vec::with_capacity(document.links.len());
        for stored in &document.links {
            if absolute_url_string(&stored.url).as_deref() != Some(stored.url.as_str()) {
                return Err(self.corruption(application_id, "cached-url-invalid"));
            }
            let link = SavedDeepLink::new(
                stored.id.clone(),
                application_id,
                stored.name.clone(),
                stored.url.clone(),
                stored.created_at,
            )
            .map_err(|error| self.corruption(application_id, &format!("cached-entry-invalid:{error}")))?;
            links.push(link);
        }
        SavedDeepLinkCollection::new(application_id, links)
            .map_err(|error| self.corruption(application_id, &format!("cached-collection-invalid:{error}")))
    }

    fn persist(&self, document: &Document) -> StoreResult<()> {
        let path = self.document_path(&document.application_id);
        let data = foundation_json::encode(document, Layout::Pretty, Slashes::Escaped)
            .map_err(|error| io_failure("encode", &path, &error))?;
        if data.len() > self.limits.maximum_document_byte_count {
            return Err(DaemonDeepLinkStoreError::DocumentLimitExceeded {
                application_id: document.application_id.clone(),
                maximum_byte_count: self.limits.maximum_document_byte_count,
            });
        }
        DaemonSecureFile::write_atomically(&data, &path).map_err(|error| io_failure("write", &path, &error))
    }

    fn create_unique_identifier(&self, existing: &HashSet<&str>) -> StoreResult<String> {
        for _ in 0..IDENTIFIER_ATTEMPT_LIMIT {
            let id = format!("dl_{}", (self.make_uuid)().simple());
            if is_safe_identifier(&id) && !existing.contains(id.as_str()) {
                return Ok(id);
            }
        }
        Err(DaemonDeepLinkStoreError::IdentifierGenerationFailed)
    }

    fn document_path(&self, application_id: &str) -> PathBuf {
        let digest = crate::text::hex(&Sha256::digest(application_id.as_bytes()));
        self.directory.join(format!("app-{digest}.json"))
    }

    fn corruption(&self, application_id: &str, reason: &str) -> DaemonDeepLinkStoreError {
        let path = self.document_path(application_id).display().to_string();
        LOG.debug(
            "Saved deep-link collection is corrupt.",
            &[
                ("app", LogValue::hash(application_id)),
                // The file name is an unkeyed digest of the app id: hashed, or it names the app.
                ("path", LogValue::hash(&path)),
                ("reason", LogValue::private(reason)),
            ],
        );
        DaemonDeepLinkStoreError::CorruptCollection {
            application_id: application_id.to_owned(),
            path,
            reason: reason.to_owned(),
        }
    }
}

fn io_failure(operation: &str, path: &Path, cause: &dyn fmt::Display) -> DaemonDeepLinkStoreError {
    DaemonDeepLinkStoreError::Io {
        operation: operation.to_owned(),
        path: path.display().to_string(),
        description: cause.to_string(),
    }
}

fn is_safe_identifier(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= SavedDeepLinkLimits::MAXIMUM_ID_BYTE_COUNT
        && value.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'-')
}
