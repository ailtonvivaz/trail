//! The crash collection the daemon owns.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_diagnostics::{CrashAttachment, CrashProcessRole, CrashReport};
use trail_logging::{Area, LogValue, Logger};

use crate::daemon_capture_format::{DaemonCaptureFormat, DaemonCaptureId};

static LOG: Logger = Logger::new(Area::Daemon, "crashes");

/// Which crashes a listing or a clear means.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DaemonCrashFilter {
    pub device_id: Option<DeviceId>,
    pub application_id: Option<String>,
    /// Only crashes that occurred at or after this instant.
    pub since: Option<SystemTime>,
    /// System processes appear only when asked (scope "All").
    pub include_system: bool,
    pub limit: Option<i64>,
}

impl DaemonCrashFilter {
    pub fn admits(&self, report: &CrashReport) -> bool {
        if self.device_id.as_ref().is_some_and(|device| report.device_id != *device) {
            return false;
        }
        if self.application_id.is_some() && report.application_id != self.application_id {
            return false;
        }
        if self.since.is_some_and(|since| report.occurred_at < since) {
            return false;
        }
        self.include_system || report.process_role != CrashProcessRole::System
    }
}

/// What an export wrote: a folder named after the crash, inside the folder asked for.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonCrashExport {
    pub crash_id: String,
    pub folder: PathBuf,
    /// Relative to `folder`.
    pub files: Vec<String>,
}

/// The crash collection the daemon owns: one folder per crash, surviving restarts.
///
/// ```text
/// <productData>/crashes/<ULID>/crash.json
/// <productData>/crashes/<ULID>/sources/<raw copies>
/// ```
/// Ids are the gallery's ULIDs, so they sort by time and never name a folder outside the
/// collection. A folder this reader cannot decode is skipped, never migrated.
#[derive(Debug, Clone)]
pub struct DaemonCrashStore {
    pub directory: PathBuf,
}

impl DaemonCrashStore {
    pub const REPORT_FILENAME: &'static str = "crash.json";
    pub const SOURCES_FOLDER: &'static str = "sources";
    /// System reports of deleted crashes, per device: the system keeps its reports after Trail
    /// forgets a crash, so without this list the next history read would bring it back.
    pub const FORGOTTEN_FILENAME: &'static str = "forgotten-system-reports.json";
    /// How long a crash stays in the collection, counted from when it happened (7 days; a candidate
    /// for a user setting).
    pub const RETENTION: Duration = Duration::from_secs(7 * 24 * 3_600);

    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self {
            directory: directory.into(),
        }
    }

    pub fn make_id(date: SystemTime) -> String {
        DaemonCaptureId::make(date)
    }

    pub fn is_valid_id(text: &str) -> bool {
        DaemonCaptureId::is_valid(text)
    }

    pub fn folder(&self, crash_id: &str) -> PathBuf {
        self.directory.join(crash_id)
    }

    pub fn write(&self, report: &CrashReport) -> TrailResult<()> {
        require_valid(&report.id)?;
        let folder = self.folder(&report.id);
        std::fs::create_dir_all(&folder).map_err(|e| io_error("create folder", &folder, &e))?;
        let file = folder.join(Self::REPORT_FILENAME);
        let data = DaemonCaptureFormat::encode(report).map_err(|e| io_error("encode", &file, &e))?;
        crate::atomic_file::write(&file, &data).map_err(|e| io_error("write", &file, &e))
    }

    /// Copies a system report's raw bytes next to the crash and returns its path inside the crash's
    /// folder (what `CrashSource.file` names). A copy already there is kept.
    pub fn keep(&self, attachment: &CrashAttachment, crash_id: &str) -> TrailResult<String> {
        require_valid(crash_id)?;
        let sources = self.folder(crash_id).join(Self::SOURCES_FOLDER);
        std::fs::create_dir_all(&sources).map_err(|e| io_error("create folder", &sources, &e))?;
        let name = match attachment {
            CrashAttachment::File(file) => {
                let name = Self::safe_name(&file_name(file));
                let target = sources.join(&name);
                if !target.exists() {
                    std::fs::copy(file, &target).map_err(|e| io_error("copy", &target, &e))?;
                }
                name
            }
            CrashAttachment::Contents { name: suggested, data } => {
                let name = Self::safe_name(suggested);
                let target = sources.join(&name);
                if !target.exists() {
                    crate::atomic_file::write(&target, data).map_err(|e| io_error("write", &target, &e))?;
                }
                name
            }
        };
        Ok(format!("{}/{name}", Self::SOURCES_FOLDER))
    }

    pub fn report(&self, crash_id: &str) -> TrailResult<Option<CrashReport>> {
        if !Self::is_valid_id(crash_id) {
            return Ok(None);
        }
        let file = self.folder(crash_id).join(Self::REPORT_FILENAME);
        if !file.exists() {
            return Ok(None);
        }
        let data = std::fs::read(&file).map_err(|e| io_error("read", &file, &e))?;
        serde_json::from_slice(&data)
            .map(Some)
            .map_err(|e| io_error("decode", &file, &e))
    }

    /// Every crash the filter admits, newest first; a folder that does not read is skipped.
    pub fn reports(&self, filter: &DaemonCrashFilter) -> Vec<CrashReport> {
        let mut admitted: Vec<CrashReport> = self.all().into_iter().filter(|report| filter.admits(report)).collect();
        if let Some(limit) = filter.limit {
            admitted.truncate(usize::try_from(limit).unwrap_or(0));
        }
        admitted
    }

    /// Every system report already in the collection for `device_id`, and those of crashes the user
    /// deleted (the assembler's dedup).
    pub fn known_system_report_ids(&self, device_id: &DeviceId) -> HashSet<String> {
        let mut known = self.forgotten_system_report_ids(device_id);
        for report in self.all().iter().filter(|report| report.device_id == *device_id) {
            known.extend(report.known_system_report_ids());
        }
        known
    }

    /// System reports that must never become a crash again on `device_id`.
    pub fn forgotten_system_report_ids(&self, device_id: &DeviceId) -> HashSet<String> {
        self.read_forgotten()
            .remove(&device_id.to_string())
            .unwrap_or_default()
            .into_iter()
            .collect()
    }

    /// Remembers system reports whose crash the user deleted (or that belong to one).
    pub fn forget(&self, system_report_ids: &HashSet<String>, device_id: &DeviceId) -> TrailResult<()> {
        if system_report_ids.is_empty() {
            return Ok(());
        }
        let mut forgotten = self.read_forgotten();
        let entry = forgotten.entry(device_id.to_string()).or_default();
        let merged: BTreeSet<String> = entry.iter().chain(system_report_ids).cloned().collect();
        *entry = merged.into_iter().collect();
        let file = self.directory.join(Self::FORGOTTEN_FILENAME);
        std::fs::create_dir_all(&self.directory).map_err(|e| io_error("create folder", &self.directory, &e))?;
        let data = DaemonCaptureFormat::encode(&forgotten).map_err(|e| io_error("encode", &file, &e))?;
        crate::atomic_file::write(&file, &data).map_err(|e| io_error("write", &file, &e))
    }

    fn read_forgotten(&self) -> BTreeMap<String, Vec<String>> {
        let file = self.directory.join(Self::FORGOTTEN_FILENAME);
        if !file.exists() {
            return BTreeMap::new();
        }
        let loaded = std::fs::read(&file)
            .map_err(|error| LogValue::error(&error))
            .and_then(|data| serde_json::from_slice(&data).map_err(|error| LogValue::error(&error)));
        match loaded {
            Ok(forgotten) => forgotten,
            Err(reason) => {
                // An unreadable list is dropped; deleted crashes may then come back once.
                LOG.debug("Forgotten crash reports unreadable", &[("error.type", reason)]);
                BTreeMap::new()
            }
        }
    }

    /// Resolves a full id or a unique prefix (any case), as the CLI accepts for Captures.
    pub fn resolve(&self, reference: &str) -> TrailResult<String> {
        let wanted = reference.to_uppercase();
        if wanted.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "A crash id is required.")
                .detail("crashId", reference));
        }
        if Self::is_valid_id(&wanted) {
            return Ok(wanted);
        }
        let mut matches: Vec<String> = self.crash_ids();
        matches.retain(|id| id.starts_with(&wanted));
        if matches.len() == 1 {
            return Ok(matches.remove(0));
        }
        let message = if matches.is_empty() {
            "No crash has this id."
        } else {
            "More than one crash starts with this id."
        };
        Err(TrailError::new(TrailErrorCode::InvalidArgument, message)
            .detail("crashId", reference)
            .detail("matches", matches.len().to_string()))
    }

    /// Copies `crash.json` and the raw sources kept with the crash into `<directory>/<crash id>/`.
    /// `directory` must be an absolute path to an existing folder; an existing export is never
    /// overwritten (the next free `<id>-2`, `<id>-3`… is used).
    pub fn export(&self, crash_id: &str, directory: &str) -> TrailResult<DaemonCrashExport> {
        require_valid(crash_id)?;
        let refused = |message: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, message).detail("directory", directory)
        };
        let base = Path::new(directory);
        if !base.is_absolute() {
            return Err(refused("The export folder must be an absolute path."));
        }
        if !base.is_dir() {
            return Err(refused("The export folder does not exist."));
        }
        let source = self.folder(crash_id);
        if !source.join(Self::REPORT_FILENAME).exists() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "No crash has this id.")
                .detail("crashId", crash_id));
        }
        let mut target = base.join(crash_id);
        let mut suffix = 2;
        while target.exists() {
            target = base.join(format!("{crash_id}-{suffix}"));
            suffix += 1;
        }
        let mut files = Vec::new();
        copy_tree(&source, &target, "", &mut files).map_err(|e| io_error("copy", &target, &e))?;
        files.sort();
        Ok(DaemonCrashExport {
            crash_id: crash_id.to_owned(),
            folder: target,
            files,
        })
    }

    /// Deletes crashes; their system reports are remembered as forgotten first, so the system's
    /// copies never bring them back. Returns the crashes deleted (with what they were).
    pub fn delete(&self, crash_ids: &[String]) -> TrailResult<Vec<CrashReport>> {
        for crash_id in crash_ids {
            require_valid(crash_id)?;
        }
        let mut deleted = Vec::new();
        for crash_id in crash_ids {
            let folder = self.folder(crash_id);
            if !folder.exists() {
                continue;
            }
            let report = match self.report(crash_id) {
                Ok(report) => report,
                Err(error) => {
                    LOG.debug(
                        "Deleting a crash this reader cannot open",
                        &[("crash", LogValue::id(crash_id)), ("error.type", LogValue::error(&error))],
                    );
                    None
                }
            };
            if let Some(report) = report {
                self.forget(&report.known_system_report_ids(), &report.device_id)?;
                deleted.push(report);
            }
            std::fs::remove_dir_all(&folder).map_err(|e| io_error("delete", &folder, &e))?;
        }
        Ok(deleted)
    }

    /// Deletes the crashes that happened before `cutoff`. Unlike a delete, their system reports are
    /// not remembered: history already skips reports older than the retention, and the forgotten
    /// list would otherwise grow with every crash ever captured. Returns the crashes deleted.
    pub fn expire(&self, cutoff: SystemTime) -> TrailResult<Vec<CrashReport>> {
        let mut expired = self.all();
        expired.retain(|report| report.occurred_at < cutoff);
        for report in &expired {
            let folder = self.folder(&report.id);
            std::fs::remove_dir_all(&folder).map_err(|e| io_error("delete", &folder, &e))?;
        }
        Ok(expired)
    }

    /// Deletes what the filter admits and returns the crashes deleted.
    pub fn delete_matching(&self, filter: &DaemonCrashFilter) -> TrailResult<Vec<CrashReport>> {
        let mut unlimited = filter.clone();
        unlimited.limit = None;
        let ids: Vec<String> = self.reports(&unlimited).into_iter().map(|report| report.id).collect();
        self.delete(&ids)
    }

    fn crash_ids(&self) -> Vec<String> {
        let entries = std::fs::read_dir(&self.directory).and_then(|entries| {
            entries
                .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
                .collect::<std::io::Result<Vec<_>>>()
        });
        match entries {
            Ok(mut names) => {
                names.retain(|name| Self::is_valid_id(name));
                names.sort_by(|left, right| right.cmp(left));
                names
            }
            Err(error) => {
                LOG.debug("No crash collection folder yet", &[("error.type", LogValue::error(&error))]);
                Vec::new()
            }
        }
    }

    fn all(&self) -> Vec<CrashReport> {
        self.crash_ids()
            .into_iter()
            .filter_map(|crash_id| match self.report(&crash_id) {
                Ok(report) => report,
                Err(error) => {
                    LOG.debug(
                        "Skipping a crash this reader cannot open",
                        &[("crash", LogValue::id(&crash_id)), ("error.type", LogValue::error(&error))],
                    );
                    None
                }
            })
            .collect()
    }

    /// A file name that stays a single component inside `sources/`.
    pub fn safe_name(name: &str) -> String {
        let cleaned = name.replace(['/', ':'], "-");
        let cleaned = cleaned.trim_matches('.');
        if cleaned.is_empty() {
            "source".to_owned()
        } else {
            cleaned.to_owned()
        }
    }
}

fn file_name(path: &Path) -> String {
    path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

/// Copies a folder, collecting the files it holds by their path inside it.
fn copy_tree(source: &Path, target: &Path, prefix: &str, files: &mut Vec<String>) -> std::io::Result<()> {
    std::fs::create_dir(target)?;
    for entry in std::fs::read_dir(source)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let inside = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
        if entry.file_type()?.is_dir() {
            copy_tree(&entry.path(), &target.join(&name), &inside, files)?;
        } else {
            std::fs::copy(entry.path(), target.join(&name))?;
            files.push(inside);
        }
    }
    Ok(())
}

fn require_valid(crash_id: &str) -> TrailResult<()> {
    if DaemonCaptureId::is_valid(crash_id) {
        Ok(())
    } else {
        Err(TrailError::new(TrailErrorCode::InvalidArgument, "Not a crash id.").detail("crashId", crash_id))
    }
}

fn io_error(operation: &str, path: &Path, cause: &dyn std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The crash collection could not be read or written.")
        .detail("operation", operation)
        .detail("path", path.display().to_string())
        .detail("cause", cause.to_string())
}
