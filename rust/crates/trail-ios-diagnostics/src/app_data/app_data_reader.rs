//! UserDefaults, AsyncStorage, MMKV and SQLite databases of one app's data container. Nothing in
//! the container is written: a database is read from a copy.

use std::ffi::OsString;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{
    AppDataContent, AppDataEntry, AppDataGroup, AppDataLimits, AppDataSource, AppDataSourceKind,
    AppDataSourceListPayload, AppDataTablePage,
};
use trail_logging::LogValue;
use uuid::Uuid;

use super::container_scan::{ContainerScan, visible_entries};
use super::{
    IosSimulatorMmkvReader, IosSimulatorSqliteReader, LOG, SqliteReadOnlyDatabase, plist_values, truncate_app_data_text,
};
use crate::native;

const MMKV_NOTE: &str = "MMKV is encrypted, corrupted, or uses an unsupported format version.";

/// Why a file of the container was not read.
enum FileFailure {
    /// It is not a regular file, or is larger than the bound.
    Bound(TrailError),
    Io(std::io::Error),
}

impl From<FileFailure> for TrailError {
    fn from(failure: FileFailure) -> Self {
        match failure {
            FileFailure::Bound(error) => error,
            FileFailure::Io(error) => read_failure(&error),
        }
    }
}

pub(super) fn read_failure<E: std::error::Error + 'static>(error: &E) -> TrailError {
    LOG.debug("App Data file read failed", &[("cause", LogValue::error(error))]);
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "Could not read application data from the iOS Simulator.")
        .retryable(true)
}

/// A regular file of at most the bound; a link is not one.
fn bounded_data(path: &Path) -> Result<Vec<u8>, FileFailure> {
    use std::io::Read as _;
    let metadata = path.symlink_metadata().map_err(FileFailure::Io)?;
    let bound = AppDataLimits::MAXIMUM_FILE_BYTES;
    let too_large = || {
        FileFailure::Bound(
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The App Data source exceeds the supported file bound.",
            )
            .detail("sourceId", file_name(path)),
        )
    };
    if !metadata.is_file() || metadata.len() > bound as u64 {
        return Err(too_large());
    }
    let mut data = Vec::new();
    // The app may be writing: never read past the bound.
    std::fs::File::open(path)
        .and_then(|file| file.take(bound as u64 + 1).read_to_end(&mut data))
        .map_err(FileFailure::Io)?;
    if data.len() > bound { Err(too_large()) } else { Ok(data) }
}

fn file_name(path: &Path) -> String {
    path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default()
}

/// The copy of a database lives only while it is read.
struct SnapshotDirectory(PathBuf);

impl Drop for SnapshotDirectory {
    fn drop(&mut self) {
        if let Err(error) = std::fs::remove_dir_all(&self.0) {
            LOG.debug(
                "Could not remove an App Data snapshot",
                &[("path", LogValue::private(self.0.display())), ("cause", LogValue::error(&error))],
            );
        }
    }
}

#[derive(Debug, Clone)]
pub struct IosSimulatorAppDataReader {
    pub container: PathBuf,
    pub application_id: String,
    cancelled: Arc<AtomicBool>,
}

impl IosSimulatorAppDataReader {
    pub fn new(container: impl Into<PathBuf>, application_id: impl Into<String>) -> Self {
        Self { container: container.into(), application_id: application_id.into(), cancelled: Arc::default() }
    }

    /// Raised by a caller that stops waiting; the read in progress then ends.
    pub(super) fn cancellation(&self) -> Arc<AtomicBool> {
        self.cancelled.clone()
    }

    pub(super) fn check_cancelled(&self) -> TrailResult<()> {
        if self.cancelled.load(Ordering::Relaxed) {
            return Err(TrailError::new(TrailErrorCode::Cancelled, "Reading iOS Simulator App Data was cancelled."));
        }
        Ok(())
    }

    pub fn list_sources(&self) -> TrailResult<AppDataSourceListPayload> {
        self.check_cancelled()?;
        let source = |kind, name: String, source_id: String| AppDataSource { kind, name, source_id };
        let mut sources = Vec::new();

        let preferences = self.preferences_id();
        if self.source_path(&preferences).exists() {
            sources.push(source(AppDataSourceKind::UserDefaults, "UserDefaults".to_owned(), preferences));
        }

        let candidates = [
            ("Documents/RCTAsyncLocalStorage_V1".to_owned(), "AsyncStorage (legacy)"),
            (format!("Library/Application Support/{}/RCTAsyncLocalStorage_V1", self.application_id), "AsyncStorage"),
        ];
        let available: Vec<_> =
            candidates.into_iter().filter(|(path, _)| self.source_path(path).join("manifest.json").exists()).collect();
        let only_one = available.len() == 1;
        for (path, name) in available {
            let name = if only_one { "AsyncStorage" } else { name };
            sources.push(source(AppDataSourceKind::AsyncStorage, name.to_owned(), path));
        }

        let mut scan = ContainerScan::default();
        for root in ["Documents", "Library"] {
            self.walk(root, 1, &mut scan)?;
        }

        scan.sqlite_files.sort();
        for relative in scan.sqlite_files {
            self.check_cancelled()?;
            match self.with_sqlite_snapshot(&self.source_path(&relative), IosSimulatorSqliteReader::classify) {
                Ok(kind) => {
                    let name = format!("{} ({})", kind.label(), file_name(Path::new(&relative)));
                    sources.push(source(kind.source_kind(), name, relative));
                }
                Err(error) => LOG.debug(
                    "Skipping an App Data database",
                    &[("source", LogValue::private(&relative)), ("cause", LogValue::error(&error))],
                ),
            }
        }

        scan.mmkv_directories.sort();
        for directory in scan.mmkv_directories {
            self.check_cancelled()?;
            let listed = visible_entries(&self.source_path(&directory)).and_then(|files| {
                for (name, path) in files {
                    if !path.symlink_metadata()?.is_file() || name.ends_with(".crc") {
                        continue;
                    }
                    let id = format!("{directory}/{name}");
                    sources.push(source(AppDataSourceKind::Mmkv, format!("MMKV ({name})"), id));
                }
                Ok(())
            });
            if let Err(error) = listed {
                LOG.debug(
                    "Skipping an MMKV directory",
                    &[("directory", LogValue::private(&directory)), ("cause", LogValue::error(&error))],
                );
            }
        }

        sources
            .sort_by(|left, right| (left.kind.as_str(), &left.source_id).cmp(&(right.kind.as_str(), &right.source_id)));
        let truncated = sources.len() > AppDataLimits::MAXIMUM_SOURCES;
        sources.truncate(AppDataLimits::MAXIMUM_SOURCES);
        let note = if sources.is_empty() {
            Some("No persisted App Data is available yet. Run the application and try again.".to_owned())
        } else if truncated {
            Some("The App Data source list reached its supported bound.".to_owned())
        } else {
            None
        };
        Ok(AppDataSourceListPayload { sources, note, truncated })
    }

    pub fn read_content(&self, source_id: &str) -> TrailResult<AppDataContent> {
        self.check_cancelled()?;
        let path = self.existing_source_path(source_id)?;
        if source_id == self.preferences_id() {
            return self.read_user_defaults(&path);
        }
        if file_name(&path) == "RCTAsyncLocalStorage_V1" {
            return self.read_async_storage(&path);
        }
        if source_id.split('/').any(|segment| segment == "mmkv") {
            return Ok(read_mmkv(&path));
        }
        if IosSimulatorSqliteReader::is_sqlite_file(&path) {
            return self.with_sqlite_snapshot(&path, |database| {
                let kind = IosSimulatorSqliteReader::classify(database)?;
                let (tables, truncated) = IosSimulatorSqliteReader::table_metadata(database, kind)?;
                Ok(AppDataContent::Tables { tables, note: None, truncated })
            });
        }
        Err(TrailError::new(TrailErrorCode::TargetNotFound, "The requested App Data source is not recognized.")
            .detail("reason", "not_listed")
            .detail("sourceId", source_id))
    }

    pub fn read_table(
        &self,
        source_id: &str,
        table: &str,
        offset: i64,
        limit: i64,
        include_internal: bool,
    ) -> TrailResult<AppDataTablePage> {
        self.check_cancelled()?;
        let path = self.existing_source_path(source_id)?;
        if !IosSimulatorSqliteReader::is_sqlite_file(&path) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The requested App Data source is not a database.",
            )
            .detail("sourceId", source_id));
        }
        self.with_sqlite_snapshot(&path, |database| {
            let kind = IosSimulatorSqliteReader::classify(database)?;
            IosSimulatorSqliteReader::read_page(database, kind, table, offset, limit, include_internal)
        })
    }

    fn preferences_id(&self) -> String {
        format!("Library/Preferences/{}.plist", self.application_id)
    }

    /// The path `source_id` names inside the container, `.` and `..` resolved by text.
    pub(super) fn source_path(&self, source_id: &str) -> PathBuf {
        let mut path = self.container.clone();
        for component in source_id.split('/').filter(|segment| !segment.is_empty()) {
            path.push(component);
        }
        let mut normalized = PathBuf::new();
        for component in path.components() {
            match component {
                Component::CurDir => {}
                Component::ParentDir => {
                    normalized.pop();
                }
                other => normalized.push(other),
            }
        }
        normalized
    }

    /// The real path of an existing source, refused when links lead outside the container.
    fn existing_source_path(&self, source_id: &str) -> TrailResult<PathBuf> {
        let resolve = |path: &Path| match std::fs::canonicalize(path) {
            Ok(path) => Some(path),
            Err(error) => {
                LOG.debug(
                    "Could not resolve an App Data path",
                    &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
                );
                None
            }
        };
        resolve(&self.container)
            .zip(resolve(&self.source_path(source_id)))
            .filter(|(root, candidate)| candidate != root && candidate.starts_with(root))
            .map(|(_, candidate)| candidate)
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::TargetNotFound,
                    "The requested App Data source does not exist inside the application container.",
                )
                .detail("reason", "not_listed")
                .detail("sourceId", source_id)
            })
    }

    fn read_user_defaults(&self, path: &Path) -> TrailResult<AppDataContent> {
        let unreadable = |error: &dyn std::fmt::Display| {
            LOG.debug(
                "Could not read UserDefaults",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::private(error))],
            );
            Ok(AppDataContent::KeyValue {
                groups: Vec::new(),
                note: Some("No UserDefaults have been persisted yet. Run the application and try again.".to_owned()),
                truncated: false,
            })
        };
        let data = match bounded_data(path) {
            Ok(data) => data,
            Err(FileFailure::Bound(error)) => return Err(error),
            Err(FileFailure::Io(error)) => return unreadable(&error),
        };
        let value: plist::Value = match plist::from_bytes(&data) {
            Ok(value) => value,
            Err(error) => return unreadable(&error),
        };
        let mut entries: Vec<AppDataEntry> = Vec::new();
        let mut truncated = false;
        plist_values::flatten(&value, "", &mut entries, &mut truncated);
        entries.sort_by(|left, right| left.key.cmp(&right.key));
        Ok(AppDataContent::KeyValue {
            groups: vec![AppDataGroup { name: file_name(path), entries, truncated }],
            note: None,
            truncated,
        })
    }

    fn read_async_storage(&self, directory: &Path) -> TrailResult<AppDataContent> {
        let data = bounded_data(&directory.join("manifest.json"))?;
        let manifest: serde_json::Value = serde_json::from_slice(&data).map_err(|error| read_failure(&error))?;
        let serde_json::Value::Object(manifest) = manifest else {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "The AsyncStorage manifest is invalid.",
            )
            .detail("sourceId", file_name(directory)));
        };
        let mut keys: Vec<&String> = manifest.keys().collect();
        keys.sort();
        let mut entries = Vec::new();
        let mut truncated = false;
        for key in keys {
            self.check_cancelled()?;
            if entries.len() >= AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP {
                truncated = true;
                break;
            }
            let raw = match manifest.get(key) {
                // A large value is in a file of its own, named by the key's digest.
                Some(serde_json::Value::Null) | None => {
                    let digest: String = native::md5(key.as_bytes()).iter().map(|byte| format!("{byte:02x}")).collect();
                    match bounded_data(&directory.join(digest)) {
                        Ok(data) => String::from_utf8_lossy(&data).into_owned(),
                        Err(failure) => {
                            LOG.debug(
                                "An AsyncStorage value file is missing",
                                &[
                                    ("key", LogValue::private(key)),
                                    ("cause", LogValue::error(&TrailError::from(failure))),
                                ],
                            );
                            "(value file is missing)".to_owned()
                        }
                    }
                }
                Some(serde_json::Value::String(value)) => value.clone(),
                Some(other) => sorted_json(other),
            };
            let (value, cut) = truncate_app_data_text(&raw);
            entries.push(AppDataEntry {
                key: key.clone(),
                value,
                value_type: Some("string".to_owned()),
                truncated: cut,
            });
            truncated |= cut;
        }
        Ok(AppDataContent::KeyValue {
            groups: vec![AppDataGroup { name: "manifest.json".to_owned(), entries, truncated }],
            note: None,
            truncated,
        })
    }

    /// Runs `operation` on a private copy of the database and its write-ahead log.
    fn with_sqlite_snapshot<T>(
        &self,
        source: &Path,
        operation: impl FnOnce(&SqliteReadOnlyDatabase) -> TrailResult<T>,
    ) -> TrailResult<T> {
        let directory = std::env::temp_dir().join(format!("trail-appdata-{}", Uuid::new_v4()));
        std::fs::create_dir(&directory).map_err(|error| read_failure(&error))?;
        let directory = SnapshotDirectory(directory);
        let copied = directory.0.join("db.sqlite");
        std::fs::copy(source, &copied).map_err(|error| read_failure(&error))?;
        let with_suffix = |path: &Path, suffix: &str| {
            let mut name = OsString::from(path);
            name.push(suffix);
            PathBuf::from(name)
        };
        for suffix in ["-wal", "-shm"] {
            let sidecar = with_suffix(source, suffix);
            if !sidecar.exists() {
                continue;
            }
            if let Err(error) = std::fs::copy(&sidecar, with_suffix(&copied, suffix)) {
                LOG.debug(
                    "A SQLite sidecar disappeared during an App Data snapshot",
                    &[("path", LogValue::private(sidecar.display())), ("cause", LogValue::error(&error))],
                );
            }
        }
        let database = SqliteReadOnlyDatabase::open(&copied, self.cancellation())?;
        let result = operation(&database);
        drop(database);
        result
    }
}

/// JSON with sorted keys and escaped slashes.
fn sorted_json(value: &serde_json::Value) -> String {
    match value {
        serde_json::Value::Array(values) => {
            format!("[{}]", values.iter().map(sorted_json).collect::<Vec<_>>().join(","))
        }
        serde_json::Value::Object(object) => {
            let mut keys: Vec<&String> = object.keys().collect();
            keys.sort();
            let entries: Vec<String> = keys
                .into_iter()
                .filter_map(|key| {
                    let name = sorted_json(&serde_json::Value::from(key.as_str()));
                    object.get(key).map(|value| format!("{name}:{}", sorted_json(value)))
                })
                .collect();
            format!("{{{}}}", entries.join(","))
        }
        serde_json::Value::String(_) => value.to_string().replace('/', "\\/"),
        serde_json::Value::Number(number) => {
            number.as_f64().filter(|_| number.is_f64()).map_or_else(|| number.to_string(), plist_values::json_number)
        }
        other => other.to_string(),
    }
}

fn read_mmkv(path: &Path) -> AppDataContent {
    let parsed: Result<Vec<AppDataEntry>, TrailError> = bounded_data(path)
        .map_err(TrailError::from)
        .and_then(|data| IosSimulatorMmkvReader::parse(&data).map_err(|error| read_failure(&error)));
    match parsed {
        Ok(mut entries) => {
            let count = entries.len();
            entries.truncate(AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP);
            let truncated = count > entries.len() || entries.iter().any(|entry| entry.truncated);
            AppDataContent::KeyValue {
                groups: vec![AppDataGroup { name: file_name(path), entries, truncated }],
                note: None,
                truncated,
            }
        }
        Err(error) => {
            LOG.debug(
                "Could not parse an MMKV source",
                &[("path", LogValue::private(path.display())), ("cause", LogValue::error(&error))],
            );
            AppDataContent::KeyValue { groups: Vec::new(), note: Some(MMKV_NOTE.to_owned()), truncated: false }
        }
    }
}
