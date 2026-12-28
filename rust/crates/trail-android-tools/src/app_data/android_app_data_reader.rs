//! Reads an application's preferences, databases and MMKV files without changing any of them.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    AppDataContent, AppDataGroup, AppDataLimits, AppDataSource, AppDataSourceKind, AppDataSourceListPayload,
    AppDataTablePage,
};
use trail_logging::{Area, LogValue, Logger};
use uuid::Uuid;

use super::android_app_data_command_client::exceeds_bound;
use super::android_app_data_shell::{DISCOVERY_SEPARATOR, discovery_command};
use super::{
    AndroidAppDataCommandClient, AndroidAppDataMmkvReader, AndroidAppDataSourceReference, AndroidAppDataSourceToken,
    AndroidAppDataSqliteDatabase, AndroidAppDataSqliteKind, AndroidAppDataSqliteReader, AndroidSharedPreferencesParser,
};
use crate::text::is_newline;

pub(super) static LOG: Logger = Logger::new(Area::Android, "app-data.reader");

/// How many databases a listing opens to tell Room from plain SQLite.
const MAXIMUM_DISCOVERY_CLASSIFICATIONS: usize = 16;

/// The transport supplies only bounded reads from one application. File formats,
/// source IDs, discovery limits and consistency checks are shared by all transports.
#[async_trait::async_trait]
pub trait AndroidAppDataStorage: Send + Sync {
    async fn list_sources(&self, application_id: &str) -> TrailResult<Option<[String; 3]>>;
    async fn preferences(&self, application_id: &str) -> TrailResult<Option<String>>;
    async fn read_binary(
        &self,
        relative_path: &str,
        application_id: &str,
        maximum_bytes: usize,
    ) -> TrailResult<Vec<u8>>;
    async fn remote_file_exists(&self, relative_path: &str, application_id: &str) -> TrailResult<bool>;
    async fn verify_boot_fence(&self) -> TrailResult<()>;
}

#[async_trait::async_trait]
impl AndroidAppDataStorage for AndroidAppDataCommandClient {
    async fn list_sources(&self, application_id: &str) -> TrailResult<Option<[String; 3]>> {
        let command = discovery_command(application_id);
        let result = self.text_result(&["shell", &command], 2 * 1_024 * 1_024, "app-data-discovery").await?;
        if !result.termination.succeeded() {
            LOG.debug(
                "Android App Data run-as discovery was denied",
                &[
                    ("applicationId", LogValue::private(application_id)),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            );
            return Ok(None);
        }
        let mut blocks = result.standard_output.split(DISCOVERY_SEPARATOR);
        Ok(Some(std::array::from_fn(|_| blocks.next().unwrap_or("").to_owned())))
    }
    async fn preferences(&self, application_id: &str) -> TrailResult<Option<String>> {
        let result = self.list_container_directory("shared_prefs", application_id).await?;
        Ok(result.termination.succeeded().then_some(result.standard_output))
    }
    async fn read_binary(
        &self,
        relative_path: &str,
        application_id: &str,
        maximum_bytes: usize,
    ) -> TrailResult<Vec<u8>> {
        AndroidAppDataCommandClient::read_binary(self, relative_path, application_id, maximum_bytes).await
    }
    async fn remote_file_exists(&self, relative_path: &str, application_id: &str) -> TrailResult<bool> {
        AndroidAppDataCommandClient::remote_file_exists(self, relative_path, application_id).await
    }
    async fn verify_boot_fence(&self) -> TrailResult<()> {
        AndroidAppDataCommandClient::verify_boot_fence(self).await
    }
}

pub struct AndroidAppDataReader<C = AndroidAppDataCommandClient> {
    pub client: C,
    pub application_id: String,
    pub temporary_directory: PathBuf,
}

/// A failure of this computer, not of the device.
fn read_failure<E: std::error::Error + 'static>(error: &E) -> TrailError {
    LOG.debug("Android App Data read failed", &[("cause", LogValue::error(error))]);
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read Android application data.")
        .retryable(true)
        .cause(TrailErrorCode::Internal)
}

/// The snapshot's folder, removed with the value.
struct SnapshotDirectory(PathBuf);

impl SnapshotDirectory {
    fn create(parent: &Path) -> TrailResult<Self> {
        let path = parent.join(format!("trail-android-app-data-{}", Uuid::new_v4()));
        std::fs::create_dir(&path).map_err(|error| read_failure(&error))?;
        Ok(Self(path))
    }
}

impl Drop for SnapshotDirectory {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0) {
            LOG.debug(
                "Could not remove Android App Data snapshot",
                &[("path", LogValue::private(self.0.display())), ("cause", LogValue::error(&error))],
            );
        }
    }
}

#[derive(PartialEq, Eq)]
pub(super) struct SqliteSnapshot {
    database: Vec<u8>,
    wal: Option<Vec<u8>>,
    journal: Option<Vec<u8>>,
}

pub(super) struct Discovery {
    pub sources: Vec<AppDataSource>,
    pub sqlite_candidates: Vec<String>,
    pub note: Option<String>,
    pub truncated: bool,
}

fn source(kind: AppDataSourceKind, name: impl Into<String>, source_id: impl Into<String>) -> AppDataSource {
    AppDataSource { kind, name: name.into(), source_id: source_id.into() }
}

impl<C: AndroidAppDataStorage> AndroidAppDataReader<C> {
    pub fn new(client: C, application_id: impl Into<String>) -> Self {
        Self { client, application_id: application_id.into(), temporary_directory: std::env::temp_dir() }
    }

    pub async fn list_sources(&self) -> TrailResult<AppDataSourceListPayload> {
        AndroidAppDataSourceToken::validate_application_id(&self.application_id)?;
        let discovery = self.discover().await?;
        let mut sources = discovery.sources;
        let remaining = AppDataLimits::MAXIMUM_SOURCES.saturating_sub(sources.len());
        let mut truncated = discovery.truncated || discovery.sqlite_candidates.len() > remaining;
        for (index, path) in discovery.sqlite_candidates.into_iter().take(remaining).enumerate() {
            let file_name = path.rsplit('/').next().unwrap_or(&path).to_owned();
            let is_room = index < MAXIMUM_DISCOVERY_CLASSIFICATIONS && self.is_room_database(&path).await;
            sources.push(if is_room {
                source(AppDataSourceKind::Room, format!("Room ({file_name})"), path)
            } else {
                source(AppDataSourceKind::Sqlite, format!("SQLite ({file_name})"), path)
            });
        }
        sources
            .sort_by(|left, right| (left.kind.as_str(), &left.source_id).cmp(&(right.kind.as_str(), &right.source_id)));
        truncated = truncated || sources.len() > AppDataLimits::MAXIMUM_SOURCES;
        sources.truncate(AppDataLimits::MAXIMUM_SOURCES);
        let note = discovery.note.or_else(|| {
            if sources.is_empty() {
                Some("No persisted App Data is available yet. Run the application and try again.".to_owned())
            } else if truncated {
                Some("The Android App Data source list reached its supported bound.".to_owned())
            } else {
                None
            }
        });
        Ok(AppDataSourceListPayload { sources, note, truncated })
    }

    /// A database that cannot be classified is listed as plain SQLite.
    async fn is_room_database(&self, path: &str) -> bool {
        match self.with_sqlite_snapshot(path, false, AndroidAppDataSqliteReader::classify).await {
            Ok(kind) => kind == AndroidAppDataSqliteKind::Room,
            Err(error) => {
                LOG.debug(
                    "Could not classify Android App Data database",
                    &[("source", LogValue::private(path)), ("cause", LogValue::error(&error))],
                );
                false
            }
        }
    }

    pub async fn read_content(&self, source_id: &str) -> TrailResult<AppDataContent> {
        AndroidAppDataSourceToken::validate_application_id(&self.application_id)?;
        match AndroidAppDataSourceReference::parse(source_id)? {
            AndroidAppDataSourceReference::SharedPreferences => self.read_shared_preferences().await,
            AndroidAppDataSourceReference::AsyncStorage => {
                self.with_sqlite_snapshot(source_id, true, AndroidAppDataSqliteReader::read_async_storage).await
            }
            AndroidAppDataSourceReference::Mmkv { file_name } => {
                let data =
                    self.client.read_binary(source_id, &self.application_id, AppDataLimits::MAXIMUM_FILE_BYTES).await?;
                Ok(match AndroidAppDataMmkvReader::parse(&data) {
                    Ok(parsed) => AppDataContent::KeyValue {
                        groups: vec![AppDataGroup {
                            name: file_name,
                            entries: parsed.entries,
                            truncated: parsed.truncated,
                        }],
                        note: None,
                        truncated: parsed.truncated,
                    },
                    Err(error) => {
                        LOG.debug(
                            "Could not parse Android MMKV App Data",
                            &[("source", LogValue::private(source_id)), ("cause", LogValue::error(&error))],
                        );
                        AppDataContent::KeyValue {
                            groups: Vec::new(),
                            note: Some(AndroidAppDataMmkvReader::UNREADABLE_NOTE.to_owned()),
                            truncated: false,
                        }
                    }
                })
            }
            AndroidAppDataSourceReference::Database { .. } => {
                let (tables, truncated) =
                    self.with_sqlite_snapshot(source_id, true, AndroidAppDataSqliteReader::table_metadata).await?;
                Ok(AppDataContent::Tables { tables, note: None, truncated })
            }
        }
    }

    pub async fn read_table(
        &self,
        source_id: &str,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailResult<AppDataTablePage> {
        AndroidAppDataSourceToken::validate_application_id(&self.application_id)?;
        match AndroidAppDataSourceReference::parse(source_id)? {
            // RKStorage is still a database, whatever its key-value projection.
            AndroidAppDataSourceReference::Database { .. } | AndroidAppDataSourceReference::AsyncStorage => {}
            AndroidAppDataSourceReference::SharedPreferences | AndroidAppDataSourceReference::Mmkv { .. } => {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "The requested Android App Data source is not a database.",
                )
                .detail("sourceId", source_id));
            }
        }
        let table = table.to_owned();
        self.with_sqlite_snapshot(source_id, true, move |database| {
            AndroidAppDataSqliteReader::read_page(database, &table, offset, limit, include_internal)
        })
        .await
    }

    pub(super) async fn discover(&self) -> TrailResult<Discovery> {
        let Some(blocks) = self.client.list_sources(&self.application_id).await? else {
            return Ok(Discovery {
                sources: Vec::new(),
                sqlite_candidates: Vec::new(),
                note: Some(
                    "The application is not debuggable, so Android denied read-only container access.".to_owned(),
                ),
                truncated: false,
            });
        };
        let blocks = blocks.each_ref().map(String::as_str);
        let mut truncated = blocks.iter().any(|block| {
            block.split(is_newline).filter(|line| !line.is_empty()).count() > AppDataLimits::MAXIMUM_SOURCES
        });
        let [preferences, databases, mmkv_files] = blocks.map(AndroidAppDataSourceToken::safe_remote_names);
        let mut sources = Vec::new();
        let mut sqlite_candidates = Vec::new();
        if preferences.iter().any(|name| name.ends_with(".xml")) {
            sources.push(source(AppDataSourceKind::UserDefaults, "SharedPreferences", "shared_prefs"));
        }
        let is_full = |sources: &[AppDataSource], candidates: &[String]| {
            sources.len() + candidates.len() > AppDataLimits::MAXIMUM_SOURCES
        };
        for file in databases {
            if ["-wal", "-shm", "-journal"].iter().any(|suffix| file.ends_with(suffix)) {
                continue;
            }
            if is_full(&sources, &sqlite_candidates) {
                truncated = true;
                continue;
            }
            let source_id = format!("databases/{file}");
            if file == "RKStorage" {
                sources.push(source(AppDataSourceKind::AsyncStorage, "AsyncStorage", source_id));
            } else {
                sqlite_candidates.push(source_id);
            }
        }
        for file in mmkv_files.iter().filter(|file| !file.starts_with('.') && !file.ends_with(".crc")) {
            if is_full(&sources, &sqlite_candidates) {
                truncated = true;
                continue;
            }
            sources.push(source(AppDataSourceKind::Mmkv, format!("MMKV ({file})"), format!("files/mmkv/{file}")));
        }
        sqlite_candidates.sort();
        Ok(Discovery { sources, sqlite_candidates, note: None, truncated })
    }

    async fn read_shared_preferences(&self) -> TrailResult<AppDataContent> {
        let Some(listing) = self.client.preferences(&self.application_id).await? else {
            return Ok(AppDataContent::KeyValue {
                groups: Vec::new(),
                note: Some("SharedPreferences is unavailable or Android denied run-as access.".to_owned()),
                truncated: false,
            });
        };
        let mut files = AndroidAppDataSourceToken::safe_remote_names(&listing);
        files.retain(|name| name.ends_with(".xml"));
        files.sort();
        let mut truncated = files.len() > AppDataLimits::MAXIMUM_GROUPS;
        let mut groups = Vec::new();
        let mut remaining_bytes = AppDataLimits::MAXIMUM_FILE_BYTES;
        let mut is_incomplete = false;
        for file in files.into_iter().take(AppDataLimits::MAXIMUM_GROUPS) {
            if remaining_bytes == 0 {
                truncated = true;
                break;
            }
            let path = format!("shared_prefs/{file}");
            let data = match self.client.read_binary(&path, &self.application_id, remaining_bytes).await {
                Ok(data) => data,
                Err(error) => {
                    let reaches_bound = error.code == TrailErrorCode::CapabilityUnavailable
                        && error.details.iter().any(|detail| detail.key == "reason" && detail.value == "output_bound");
                    if error.code != TrailErrorCode::TargetNotFound && !reaches_bound {
                        return Err(error);
                    }
                    LOG.debug(
                        "SharedPreferences file could not be read",
                        &[
                            ("file", LogValue::private(&file)),
                            ("reachesBound", LogValue::public(reaches_bound)),
                            ("cause", LogValue::error(&error)),
                        ],
                    );
                    is_incomplete = true;
                    truncated = true;
                    if reaches_bound {
                        break;
                    }
                    continue;
                }
            };
            remaining_bytes = remaining_bytes.saturating_sub(data.len());
            match AndroidSharedPreferencesParser::parse(&data) {
                Ok(parsed) => {
                    truncated = truncated || parsed.truncated;
                    groups.push(AppDataGroup { name: file, entries: parsed.entries, truncated: parsed.truncated });
                }
                Err(_) => {
                    LOG.debug("Skipping malformed SharedPreferences file", &[("file", LogValue::private(&file))]);
                    is_incomplete = true;
                    truncated = true;
                }
            }
        }
        let note =
            is_incomplete.then(|| "One or more SharedPreferences files could not be read completely.".to_owned());
        Ok(AppDataContent::KeyValue { groups, note, truncated })
    }

    /// Runs `operation` on a copy of the database, off the async threads. A caller that stops
    /// waiting interrupts the query; the copy goes away when the work ends.
    async fn with_sqlite_snapshot<R: Send + 'static>(
        &self,
        relative_path: &str,
        requires_stable_snapshot: bool,
        operation: impl FnOnce(&AndroidAppDataSqliteDatabase) -> TrailResult<R> + Send + 'static,
    ) -> TrailResult<R> {
        AndroidAppDataSourceToken::validate(relative_path)?;
        let snapshot = self.capture_sqlite_snapshot(relative_path, requires_stable_snapshot).await?;
        if !AndroidAppDataSqliteReader::has_sqlite_header(&snapshot.database) {
            return Err(TrailError::new(
                TrailErrorCode::TargetNotFound,
                "The requested Android App Data source is not a SQLite database.",
            )
            .detail("sourceId", relative_path));
        }
        let cancelled = Arc::new(AtomicBool::new(false));
        let raised = cancelled.clone();
        let _cancellation = OnDrop::new(move || raised.store(true, Ordering::Relaxed));
        let parent = self.temporary_directory.clone();
        tokio::task::spawn_blocking(move || {
            let directory = SnapshotDirectory::create(&parent)?;
            let path = directory.0.join("db.sqlite");
            let write = |path: &Path, data: &[u8]| std::fs::write(path, data).map_err(|error| read_failure(&error));
            write(&path, &snapshot.database)?;
            if let Some(wal) = &snapshot.wal {
                write(&directory.0.join("db.sqlite-wal"), wal)?;
            }
            if let Some(journal) = &snapshot.journal {
                write(&directory.0.join("db.sqlite-journal"), journal)?;
            }
            // Dropped before the folder, which a host may refuse to remove while the file is open.
            let database = AndroidAppDataSqliteDatabase::open_cancellable(&path, cancelled)?;
            operation(&database)
        })
        .await
        .map_err(|error| read_failure(&error))?
    }

    /// Two equal reads in a row are a coherent copy: the app may write between the files.
    async fn capture_sqlite_snapshot(
        &self,
        relative_path: &str,
        requires_stable_snapshot: bool,
    ) -> TrailResult<SqliteSnapshot> {
        let mut previous = self.capture_sqlite_generation(relative_path).await?;
        self.client.verify_boot_fence().await?;
        if !requires_stable_snapshot {
            return Ok(previous);
        }
        for attempt in 1..=3 {
            let current = self.capture_sqlite_generation(relative_path).await?;
            self.client.verify_boot_fence().await?;
            if current == previous {
                return Ok(current);
            }
            LOG.debug(
                "Android App Data SQLite snapshot changed during capture",
                &[("source", LogValue::private(relative_path)), ("attempt", LogValue::public(attempt))],
            );
            previous = current;
        }
        Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The Android App Data database changed too quickly to capture coherently.",
        )
        .retryable(true)
        .detail("sourceId", relative_path)
        .detail("reason", "unstable_snapshot"))
    }

    async fn capture_sqlite_generation(&self, relative_path: &str) -> TrailResult<SqliteSnapshot> {
        let mut remaining_bytes = AppDataLimits::MAXIMUM_FILE_BYTES;
        let database = self.client.read_binary(relative_path, &self.application_id, remaining_bytes).await?;
        remaining_bytes = remaining_bytes.saturating_sub(database.len());
        let wal = self.read_sqlite_sidecar(&format!("{relative_path}-wal"), remaining_bytes).await?;
        remaining_bytes = remaining_bytes.saturating_sub(wal.as_ref().map_or(0, Vec::len));
        let journal = self.read_sqlite_sidecar(&format!("{relative_path}-journal"), remaining_bytes).await?;
        Ok(SqliteSnapshot { database, wal, journal })
    }

    async fn read_sqlite_sidecar(&self, relative_path: &str, remaining_bytes: usize) -> TrailResult<Option<Vec<u8>>> {
        if !self.client.remote_file_exists(relative_path, &self.application_id).await? {
            return Ok(None);
        }
        if remaining_bytes == 0 {
            return Err(exceeds_bound(
                relative_path,
                "The Android App Data SQLite snapshot exceeds the aggregate read bound.",
            ));
        }
        match self.client.read_binary(relative_path, &self.application_id, remaining_bytes).await {
            Ok(data) => Ok(Some(data)),
            Err(error) if error.code == TrailErrorCode::TargetNotFound => {
                LOG.debug(
                    "Optional SQLite sidecar disappeared during App Data capture",
                    &[("source", LogValue::private(relative_path)), ("cause", LogValue::error(&error))],
                );
                Ok(None)
            }
            Err(error) => Err(error),
        }
    }
}

#[cfg(test)]
#[path = "../tests/app_data_reader.rs"]
mod tests;
