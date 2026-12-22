//! The receipts of a Capture's exports, beside the exported files. Only this process knows which
//! renders are running: a receipt without a terminal update after a restart is therefore
//! interrupted, even when the writer left a playable file.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};
use trail_base::{ChangeSignal, SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_host::file_identity;
use trail_logging::{Area, LogValue, Logger};

use crate::daemon_capture_format::DaemonCaptureId;
use crate::daemon_capture_manifest::{
    DaemonCaptureExport, DaemonCaptureKind, DaemonCaptureStatus,
};
use crate::daemon_capture_store::{failed, DaemonCaptureStore};
use crate::foundation_json::{self, Layout, Slashes};

static LOG: Logger = Logger::new(Area::Daemon, "capture-exports");

pub(crate) fn duplicate_export() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "This export ID has already been used for this capture.")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DaemonCaptureExportPhase {
    Rendering,
    Completed,
    Failed,
    Interrupted,
    Unavailable,
}

impl DaemonCaptureExportPhase {
    pub const ALL: [Self; 5] = [Self::Rendering, Self::Completed, Self::Failed, Self::Interrupted, Self::Unavailable];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Rendering => "rendering",
            Self::Completed => "completed",
            Self::Failed => "failed",
            Self::Interrupted => "interrupted",
            Self::Unavailable => "unavailable",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DaemonCaptureExportStatus {
    #[serde(rename = "exportID")]
    pub export_id: String,
    pub phase: DaemonCaptureExportPhase,
    #[serde(rename = "startedAt", with = "crate::dates::reference_date")]
    pub started_at: SystemTime,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub progress: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<DaemonCaptureExport>,
}

#[derive(Default)]
struct Progress {
    percentage: Option<i64>,
    notified: Option<u64>,
}

/// One running render. The renderer can report every frame: reads always see its furthest point,
/// but the gallery refreshes at most once a second per render, plus the start and end of the
/// attempt.
pub struct DaemonCaptureExportJob {
    pub capture_id: String,
    pub source: PathBuf,
    pub export_id: String,
    pub folder: PathBuf,
    changes: ChangeSignal<i64>,
    clock: SharedClock,
    state: Mutex<Progress>,
}

impl DaemonCaptureExportJob {
    const NOTIFICATION_INTERVAL: Duration = Duration::from_secs(1);

    pub fn progress(&self) -> Option<i64> {
        self.state().percentage
    }

    pub fn report(&self, fraction: f64) {
        if !fraction.is_finite() {
            return;
        }
        let percentage = 99.min((fraction.clamp(0.0, 1.0) * 100.0) as i64);
        let notify = {
            let mut state = self.state();
            if percentage <= state.percentage.unwrap_or(-1) {
                false
            } else {
                state.percentage = Some(percentage);
                let now = self.clock.now();
                let due = state.notified.is_none_or(|last| {
                    u128::from(now.saturating_sub(last)) >= Self::NOTIFICATION_INTERVAL.as_nanos()
                });
                if due {
                    state.notified = Some(now);
                }
                due
            }
        };
        if notify {
            self.changes.notify_all();
        }
    }

    fn state(&self) -> MutexGuard<'_, Progress> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// A package can gain a preview or a new title while a render runs. Its directory must stay the
/// same, whereas the exported file must also retain the exact revision we wrote.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Identity {
    volume: u64,
    inode: u64,
    /// Seconds since 2001.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    created: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    modified: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    change_seconds: Option<i64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    change_nanoseconds: Option<i64>,
}

impl Identity {
    /// A folder's identity, or with `byte_count` that of a regular file of exactly that size.
    fn at(path: &Path, byte_count: Option<u64>) -> Option<Self> {
        let entry = match file_identity(path) {
            Ok(entry) => entry,
            Err(error) => {
                LOG.debug("Export identity unavailable", &[("error.type", LogValue::error(&error))]);
                return None;
            }
        };
        match byte_count {
            Some(count) if !(entry.is_file && entry.length == count) => return None,
            None if !entry.is_directory => return None,
            _ => {}
        }
        Some(Self {
            volume: entry.volume,
            inode: entry.inode,
            created: entry.created.map(crate::dates::seconds_since_2001),
            modified: None,
            change_seconds: byte_count.map(|_| entry.changed_seconds),
            change_nanoseconds: byte_count.map(|_| entry.changed_nanoseconds),
        })
    }
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Receipt {
    package: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    source: Option<Identity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    kind: Option<DaemonCaptureKind>,
    #[serde(default, with = "crate::dates::reference_date::optional", skip_serializing_if = "Option::is_none")]
    captured_at: Option<SystemTime>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    reservation: Option<Identity>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    output: Option<Identity>,
    status: DaemonCaptureExportStatus,
}

/// The export attempts of the gallery's Captures. The daemon holds one and changes it one call at
/// a time.
pub struct DaemonCaptureExports {
    store: DaemonCaptureStore,
    changes: ChangeSignal<i64>,
    clock: SharedClock,
    active: HashMap<PathBuf, Arc<DaemonCaptureExportJob>>,
}

impl DaemonCaptureExports {
    pub const RECENT_LIMIT: usize = 8;

    pub fn new(store: DaemonCaptureStore, changes: ChangeSignal<i64>, clock: SharedClock) -> Self {
        Self { store, changes, clock, active: HashMap::new() }
    }

    pub fn is_exporting(&self, capture_id: &str) -> bool {
        self.active.values().any(|job| job.capture_id == capture_id)
    }

    pub fn begin(
        &mut self,
        capture: &DaemonCaptureStatus,
        export_id: Option<&str>,
    ) -> TrailResult<Arc<DaemonCaptureExportJob>> {
        let capture_id = capture.manifest.id.clone();
        let id = export_id.map_or_else(|| uuid::Uuid::new_v4().to_string(), str::to_owned);
        let parsed = parse_uuid(&id).filter(|_| DaemonCaptureId::is_valid(&capture_id));
        let Some(uuid) = parsed else {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Invalid capture or export ID."));
        };
        let mut receipts = self.read(&capture_id)?;
        let taken = self
            .active
            .values()
            .any(|job| job.capture_id == capture_id && parse_uuid(&job.export_id) == Some(uuid))
            || receipts.iter().any(|receipt| parse_uuid(&receipt.status.export_id) == Some(uuid));
        if taken {
            return Err(duplicate_export());
        }
        let package = resolving_symlinks(&capture.directory);
        let Some(source) = Identity::at(&package, None) else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The capture package is no longer available.",
            ));
        };
        let folder = self.store.make_export_folder(&capture_id, uuid)?;
        let Some(reservation) = Identity::at(&folder, None) else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The export folder could not be confirmed."));
        };
        let job = Arc::new(DaemonCaptureExportJob {
            capture_id: capture_id.clone(),
            source: capture.directory.clone(),
            export_id: id.clone(),
            folder: folder.clone(),
            changes: self.changes.clone(),
            clock: self.clock.clone(),
            state: Mutex::new(Progress::default()),
        });
        let status = DaemonCaptureExportStatus {
            export_id: id,
            phase: DaemonCaptureExportPhase::Rendering,
            started_at: SystemTime::now(),
            progress: None,
            result: None,
        };
        receipts.insert(
            0,
            Receipt {
                package: package.to_string_lossy().into_owned(),
                source: Some(source),
                kind: Some(capture.manifest.kind),
                captured_at: Some(capture.manifest.created_at),
                reservation: Some(reservation),
                output: None,
                status,
            },
        );
        if let Err(error) = self.save(receipts, &capture_id) {
            // Without its receipt the reserved folder would refuse a retry with the same export ID.
            if let Err(cleanup) = std::fs::remove_dir_all(&folder) {
                LOG.debug(
                    "Unreceipted export folder kept",
                    &[("capture", LogValue::id(&capture_id)), ("error.type", LogValue::error(&cleanup))],
                );
            }
            return Err(error);
        }
        self.active.insert(folder, job.clone());
        self.changes.notify_all();
        Ok(job)
    }

    pub fn finish(
        &mut self,
        job: &Arc<DaemonCaptureExportJob>,
        result: Option<DaemonCaptureExport>,
        interrupted: bool,
    ) -> TrailResult<()> {
        if !self.active.get(&job.folder).is_some_and(|active| Arc::ptr_eq(active, job)) {
            return Err(TrailError::new(TrailErrorCode::Internal, "The export is no longer active."));
        }
        let finished = self.record(job, result, interrupted);
        self.active.remove(&job.folder);
        self.changes.notify_all();
        finished
    }

    fn record(
        &mut self,
        job: &DaemonCaptureExportJob,
        result: Option<DaemonCaptureExport>,
        interrupted: bool,
    ) -> TrailResult<()> {
        let mut receipts = self.read(&job.capture_id)?;
        let Some(index) = receipts.iter().position(|receipt| receipt.status.export_id == job.export_id) else {
            return Err(TrailError::new(TrailErrorCode::Internal, "The export receipt is missing."));
        };
        let mut receipt = receipts.remove(index);
        if let Some(result) = result {
            let package = resolving_symlinks(&job.source);
            let unchanged = package.to_string_lossy() == receipt.package.as_str()
                && receipt.source.is_some()
                && Identity::at(&package, None) == receipt.source
                && Some(result.kind) == receipt.kind
                && result.export_id.as_deref() == Some(job.export_id.as_str())
                && result.capture_id == job.capture_id;
            let output = unchanged
                .then(|| output_identity(&result, &job.folder, receipt.reservation.as_ref()))
                .flatten();
            let Some(output) = output else {
                // The render ended: its receipt is terminal even when the file cannot be confirmed.
                receipt.status.phase = DaemonCaptureExportPhase::Failed;
                receipts.insert(0, receipt);
                self.save(receipts, &job.capture_id)?;
                return Err(TrailError::new(TrailErrorCode::Internal, "The exported file could not be confirmed."));
            };
            receipt.output = Some(output);
            receipt.status.phase = DaemonCaptureExportPhase::Completed;
            if result.kind == DaemonCaptureKind::Video {
                receipt.status.progress = Some(100);
            }
            receipt.status.result = Some(result);
        } else {
            receipt.status.phase = if interrupted {
                DaemonCaptureExportPhase::Interrupted
            } else {
                DaemonCaptureExportPhase::Failed
            };
        }
        receipts.insert(0, receipt);
        self.save(receipts, &job.capture_id)
    }

    pub fn including_exports(&self, capture: &DaemonCaptureStatus) -> DaemonCaptureStatus {
        let mut capture = capture.clone();
        capture.exports = None;
        let id = capture.manifest.id.clone();
        match self.read(&id) {
            Ok(receipts) if receipts.is_empty() => {}
            Ok(receipts) => {
                let package = resolving_symlinks(&capture.directory);
                let Some(source) = Identity::at(&package, None) else { return capture };
                let exports: Vec<DaemonCaptureExportStatus> = receipts
                    .iter()
                    .filter(|receipt| {
                        package.to_string_lossy() == receipt.package.as_str()
                            && receipt.source.as_ref() == Some(&source)
                            && receipt.kind == Some(capture.manifest.kind)
                            && receipt.captured_at.map(crate::dates::seconds_since_2001)
                                == Some(crate::dates::seconds_since_2001(capture.manifest.created_at))
                    })
                    .map(|receipt| self.current(receipt, &id))
                    .collect();
                capture.exports = (!exports.is_empty()).then_some(exports);
            }
            Err(error) => LOG.debug(
                "Export receipts unreadable",
                &[("capture", LogValue::id(&id)), ("error.type", LogValue::error(&error))],
            ),
        }
        capture
    }

    fn current(&self, receipt: &Receipt, capture_id: &str) -> DaemonCaptureExportStatus {
        let mut status = receipt.status.clone();
        let folder = self.directory(capture_id).join(status.export_id.to_lowercase());
        match status.phase {
            DaemonCaptureExportPhase::Rendering => {
                status.progress = self.active.get(&folder).and_then(|job| job.progress());
            }
            DaemonCaptureExportPhase::Completed => {
                // A client can move its export out of the gallery after it receives the result.
                let kept = status.result.as_ref().is_some_and(|result| {
                    result.capture_id == capture_id
                        && result.export_id.as_deref() == Some(status.export_id.as_str())
                        && Some(result.kind) == receipt.kind
                        && receipt.output.is_some()
                        && output_identity(result, &folder, receipt.reservation.as_ref()) == receipt.output
                });
                if !kept {
                    status.phase = DaemonCaptureExportPhase::Unavailable;
                    status.progress = None;
                    status.result = None;
                }
            }
            _ => {}
        }
        status
    }

    fn directory(&self, capture_id: &str) -> PathBuf {
        self.store.exports_directory.join(capture_id)
    }

    fn read(&self, capture_id: &str) -> TrailResult<Vec<Receipt>> {
        if !DaemonCaptureId::is_valid(capture_id) {
            return Ok(Vec::new());
        }
        let parent = self.directory(capture_id);
        if !parent.exists() {
            return Ok(Vec::new());
        }
        if Identity::at(&parent, None).is_none() {
            return Err(TrailError::new(TrailErrorCode::Internal, "The export directory could not be confirmed."));
        }
        let file = parent.join("receipts.json");
        if !file.exists() {
            return Ok(Vec::new());
        }
        let attributes = std::fs::symlink_metadata(&file).map_err(|error| failed(&file, &error))?;
        if !attributes.is_file() {
            return Err(TrailError::new(TrailErrorCode::Internal, "The export receipts are not a regular file."));
        }
        let data = std::fs::read(&file).map_err(|error| failed(&file, &error))?;
        let mut receipts: Vec<Receipt> = serde_json::from_slice(&data).map_err(|error| failed(&file, &error))?;
        receipts.retain(|receipt| {
            parse_uuid(&receipt.status.export_id).is_some()
                && (receipt.status.phase == DaemonCaptureExportPhase::Completed) == receipt.status.result.is_some()
        });
        for receipt in &mut receipts {
            if receipt.status.phase == DaemonCaptureExportPhase::Rendering
                && !self.active.contains_key(&parent.join(receipt.status.export_id.to_lowercase()))
            {
                receipt.status.phase = DaemonCaptureExportPhase::Interrupted;
            }
        }
        Ok(recent(receipts))
    }

    fn save(&self, receipts: Vec<Receipt>, capture_id: &str) -> TrailResult<()> {
        let file = self.directory(capture_id).join("receipts.json");
        let data = foundation_json::encode(&recent(receipts), Layout::Compact, Slashes::Escaped)
            .map_err(|error| failed(&file, &error))?;
        crate::atomic_file::write(&file, &data).map_err(|error| failed(&file, &error))
    }
}

/// Every running render and the most recent finished ones.
fn recent(mut receipts: Vec<Receipt>) -> Vec<Receipt> {
    let mut finished = 0;
    receipts.retain(|receipt| {
        if receipt.status.phase == DaemonCaptureExportPhase::Rendering {
            return true;
        }
        finished += 1;
        finished <= DaemonCaptureExports::RECENT_LIMIT
    });
    receipts
}

fn output_identity(result: &DaemonCaptureExport, folder: &Path, reservation: Option<&Identity>) -> Option<Identity> {
    let reservation = reservation?;
    let confirmed = result.width > 0
        && result.height > 0
        && result.byte_count > 0
        && result.file.parent() == Some(folder)
        && Identity::at(folder, None).as_ref() == Some(reservation);
    if !confirmed {
        return None;
    }
    Identity::at(&result.file, Some(result.byte_count))
}

/// A UUID written with its hyphens, in any case.
fn parse_uuid(text: &str) -> Option<uuid::Uuid> {
    uuid::Uuid::try_parse(text)
        .ok()
        .filter(|uuid| uuid.hyphenated().to_string() == text.to_lowercase())
}

/// The path with its symbolic links followed, in the form the system hands out: a `/private`
/// prefix that the shorter path already leads to is left off.
fn resolving_symlinks(path: &Path) -> PathBuf {
    let Ok(resolved) = path.canonicalize() else { return path.to_path_buf() };
    if let Ok(below) = resolved.strip_prefix("/private") {
        let shorter = Path::new("/").join(below);
        if shorter.canonicalize().is_ok_and(|same| same == resolved) {
            return shorter;
        }
    }
    resolved
}
