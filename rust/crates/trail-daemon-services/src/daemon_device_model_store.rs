//! Resolves the 3D model of a foldable device and serves it content-addressed.

use std::collections::{HashMap, HashSet};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::SystemTime;

use async_trait::async_trait;
use sha2::{Digest, Sha256};
use tokio::sync::OnceCell;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::DeviceFoldState;
use trail_logging::{Area, LogValue, Logger};

static LOG: Logger = Logger::new(Area::Daemon, "device-model");

const HASH_READ_BYTES: usize = 1_024 * 1_024;

/// What a device model shows.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonDeviceModelKind {
    /// A multi-panel device with a real hinge.
    Foldable3d,
}

impl DaemonDeviceModelKind {
    pub const fn as_str(self) -> &'static str {
        "foldable3d"
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DaemonDeviceModelFormat {
    Usdz,
    AndroidFoldArt,
}

impl DaemonDeviceModelFormat {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Usdz => "usdz",
            Self::AndroidFoldArt => "androidFoldArt",
        }
    }
}

/// A model file the host can provide for one device. `path` is absolute and never leaves the
/// daemon: clients only see `source_description` (toolchain build and a path relative to the
/// toolchain) and the content digest.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonDeviceModelFile {
    pub path: PathBuf,
    pub kind: DaemonDeviceModelKind,
    pub format: DaemonDeviceModelFormat,
    /// Where the host found the model, without any absolute host path.
    pub source_description: String,
    /// The finishes the model carries (for example Dark and Light).
    pub variants: Vec<String>,
}

/// Finds the model file for a device the Runtime reports as foldable. Which toolchain carries which
/// model is host knowledge and stays behind this seam; the store only asks the device's own fold
/// capability whether it has a hinge.
#[async_trait]
pub trait DaemonDeviceModelSource: Send + Sync {
    /// `hardware_model`: the device's (`DeviceDescriptor.hardware_model`), `None` when the catalog
    /// does not list it.
    async fn model_file(
        &self,
        device_id: &DeviceId,
        hardware_model: Option<&str>,
        fold: &DeviceFoldState,
    ) -> Option<DaemonDeviceModelFile>;
}

/// The device a model is resolved for, inside a finite Session.
#[async_trait]
pub trait DeviceModelSession: Send + Sync {
    fn device_id(&self) -> DeviceId;
    async fn fold_state(&self) -> TrailResult<DeviceFoldState>;
}

/// The descriptor exposed to the wire layer. The model bytes are read in bounded chunks through
/// [`DaemonDeviceModelStore::read_chunk`], never embedded here.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonDeviceModelResolution {
    pub device_id: DeviceId,
    pub kind: DaemonDeviceModelKind,
    pub format: DaemonDeviceModelFormat,
    pub sha256: String,
    pub byte_count: u64,
    pub source_revision: String,
    pub variants: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonDeviceModelChunk {
    pub device_id: DeviceId,
    pub sha256: String,
    /// Size of the whole model file.
    pub byte_count: u64,
    pub offset: u64,
    pub data: Vec<u8>,
}

/// What tells one version of a file from another without reading it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct FileIdentity {
    pub path: PathBuf,
    pub file: file_id::FileId,
    pub size: u64,
    pub modified_at: SystemTime,
}

#[derive(Debug, Clone)]
struct Resolved {
    file: DaemonDeviceModelFile,
    identity: FileIdentity,
    resolution: DaemonDeviceModelResolution,
}

#[derive(Default)]
struct State {
    /// A cell per file identity: callers for the same file share one hashing, and a failed one is
    /// tried again by the next.
    digests: HashMap<FileIdentity, Arc<OnceCell<String>>>,
    resolved_by_device: HashMap<DeviceId, Resolved>,
}

/// Resolves the 3D model of a foldable device and serves it content-addressed.
///
/// The digest is computed once per file identity (path, inode, size, modification time) and kept in
/// memory. A chunk is read only from the file this store resolved for that device and digest; the
/// file identity is checked before and after every read, so a model that changed under the daemon
/// (the toolchain updated or switched) fails `observation_stale` (`reason=asset_changed`) instead of
/// serving bytes that do not match the digest.
pub struct DaemonDeviceModelStore {
    source: Arc<dyn DaemonDeviceModelSource>,
    state: Mutex<State>,
}

impl DaemonDeviceModelStore {
    pub const MAXIMUM_MODEL_BYTES: u64 = 64 * 1_024 * 1_024;
    pub const MAXIMUM_CHUNK_BYTES: u64 = 4 * 1_024 * 1_024;
    pub const MAXIMUM_SOURCE_REVISION_BYTES: usize = 256;

    pub fn new(source: Arc<dyn DaemonDeviceModelSource>) -> Self {
        Self {
            source,
            state: Mutex::new(State::default()),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Runs inside a finite Session: the device's own fold capability says whether it has a hinge.
    pub async fn resolve(
        &self,
        session: &dyn DeviceModelSession,
        hardware_model: Option<&str>,
    ) -> TrailResult<DaemonDeviceModelResolution> {
        let device_id = session.device_id();
        let fold = match session.fold_state().await {
            Ok(fold) => fold,
            Err(error) if error.code == TrailErrorCode::CapabilityUnavailable => {
                LOG.debug(
                    "Device has no fold capability; no 3D model",
                    &[
                        ("deviceId", LogValue::id(&device_id)),
                        ("cause", LogValue::private(&error.message)),
                    ],
                );
                return Err(unavailable("device_not_foldable", &device_id));
            }
            Err(error) => return Err(error),
        };
        let Some(file) = self.source.model_file(&device_id, hardware_model, &fold).await else {
            LOG.debug(
                "No host model for foldable device",
                &[
                    ("deviceId", LogValue::id(&device_id)),
                    ("panelCount", LogValue::public(fold.panel_count)),
                ],
            );
            return Err(unavailable("model_unavailable", &device_id));
        };
        self.resolve_file(file, device_id).await
    }

    /// One bounded chunk of the model resolved for `device_id` and `sha256`. Never opens a Session
    /// and never reads a file this store did not resolve.
    pub fn read_chunk(
        &self,
        device_id: &DeviceId,
        sha256: &str,
        offset: i64,
        length: i64,
    ) -> TrailResult<DaemonDeviceModelChunk> {
        let request = u64::try_from(offset).ok().zip(u64::try_from(length).ok()).filter(|(_, length)| {
            is_digest(sha256) && (1..=Self::MAXIMUM_CHUNK_BYTES).contains(length)
        });
        let Some((offset, length)) = request else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The device model chunk request is invalid.",
            ));
        };
        let resolved = self
            .state()
            .resolved_by_device
            .get(device_id)
            .filter(|resolved| resolved.resolution.sha256 == sha256)
            .cloned();
        let Some(resolved) = resolved else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The requested device model was not resolved by this daemon; resolve it again.",
            )
            .detail("deviceId", device_id.to_string())
            .detail("reason", "model_unavailable"));
        };
        let byte_count = resolved.identity.size;
        if offset >= byte_count {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The device model chunk starts past the end of the model.",
            )
            .detail("offset", offset.to_string())
            .detail("byteCount", byte_count.to_string()));
        }
        let count = length.min(byte_count - offset);
        self.require_unchanged(&resolved, device_id)?;
        let data = match read_range(&resolved.file.path, offset, count) {
            Ok(data) => data,
            Err(error) => {
                LOG.debug(
                    "Reading the device model file failed",
                    &[("deviceId", LogValue::id(device_id)), ("cause", LogValue::error(&error))],
                );
                self.state().resolved_by_device.remove(device_id);
                return Err(changed(device_id));
            }
        };
        // The identity read after the bytes proves they came from the file the digest describes.
        self.require_unchanged(&resolved, device_id)?;
        if data.len() as u64 != count {
            self.state().resolved_by_device.remove(device_id);
            return Err(changed(device_id));
        }
        Ok(DaemonDeviceModelChunk {
            device_id: device_id.clone(),
            sha256: sha256.to_owned(),
            byte_count,
            offset,
            data,
        })
    }

    async fn resolve_file(
        &self,
        file: DaemonDeviceModelFile,
        device_id: DeviceId,
    ) -> TrailResult<DaemonDeviceModelResolution> {
        let identity = match Self::identity(&file.path) {
            Ok(identity) => identity,
            Err(error) => {
                LOG.debug(
                    "The host model file is unreadable",
                    &[("deviceId", LogValue::id(&device_id)), ("cause", LogValue::error(&error))],
                );
                return Err(unavailable("model_unavailable", &device_id));
            }
        };
        if !(1..=Self::MAXIMUM_MODEL_BYTES).contains(&identity.size) {
            LOG.debug(
                "The host model file is empty or too large to serve",
                &[
                    ("deviceId", LogValue::id(&device_id)),
                    ("byteCount", LogValue::public(identity.size)),
                ],
            );
            return Err(unavailable("model_unavailable", &device_id));
        }
        let source_revision = format!(
            "{}@{}",
            file.source_description,
            crate::dates::unix_seconds(identity.modified_at).floor() as i64
        );
        if file.source_description.is_empty()
            || Path::new(&file.source_description).has_root()
            || source_revision.len() > Self::MAXIMUM_SOURCE_REVISION_BYTES
        {
            return Err(TrailError::new(
                TrailErrorCode::Internal,
                "The host described the device model with an invalid source revision.",
            ));
        }

        let sha256 = self.digest(&identity, &file.path).await?;
        // Hashing reads the whole file: it must still be the same file afterwards.
        if current_identity(&file.path, &device_id).as_ref() != Some(&identity) {
            self.state().digests.remove(&identity);
            return Err(changed(&device_id));
        }
        let resolution = DaemonDeviceModelResolution {
            device_id: device_id.clone(),
            kind: file.kind,
            format: file.format,
            sha256,
            byte_count: identity.size,
            source_revision,
            variants: file.variants.clone(),
        };
        let mut state = self.state();
        state.resolved_by_device.insert(
            device_id,
            Resolved {
                file,
                identity,
                resolution: resolution.clone(),
            },
        );
        // Only digests some device still points at are worth keeping.
        let live: HashSet<FileIdentity> = state.resolved_by_device.values().map(|r| r.identity.clone()).collect();
        state.digests.retain(|identity, _| live.contains(identity));
        Ok(resolution)
    }

    async fn digest(&self, identity: &FileIdentity, path: &Path) -> TrailResult<String> {
        let cell = Arc::clone(self.state().digests.entry(identity.clone()).or_default());
        let path = path.to_owned();
        let size = identity.size;
        cell.get_or_try_init(|| async move {
            match tokio::task::spawn_blocking(move || sha256_of(&path, size)).await {
                Ok(digest) => digest,
                Err(error) => Err(TrailError::new(
                    TrailErrorCode::Internal,
                    "Hashing the device model did not finish.",
                )
                .detail("cause", error.to_string())),
            }
        })
        .await
        .cloned()
    }

    fn require_unchanged(&self, resolved: &Resolved, device_id: &DeviceId) -> TrailResult<()> {
        if current_identity(&resolved.file.path, device_id).as_ref() == Some(&resolved.identity) {
            return Ok(());
        }
        self.state().resolved_by_device.remove(device_id);
        Err(changed(device_id))
    }

    pub fn identity(path: &Path) -> TrailResult<FileIdentity> {
        let not_regular = || {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The device model is not a regular file.",
            )
        };
        // The link itself, never what it points at.
        let metadata = std::fs::symlink_metadata(path).map_err(|_| not_regular())?;
        if !metadata.is_file() {
            return Err(not_regular());
        }
        Ok(FileIdentity {
            path: path.to_owned(),
            file: file_id::get_file_id(path).map_err(|_| not_regular())?,
            size: metadata.len(),
            modified_at: metadata.modified().map_err(|_| not_regular())?,
        })
    }
}

/// The file's identity now; `None` (logged) when it is gone or no longer a regular file.
fn current_identity(path: &Path, device_id: &DeviceId) -> Option<FileIdentity> {
    match DaemonDeviceModelStore::identity(path) {
        Ok(identity) => Some(identity),
        Err(error) => {
            LOG.debug(
                "The resolved device model file is gone",
                &[("deviceId", LogValue::id(device_id)), ("cause", LogValue::error(&error))],
            );
            None
        }
    }
}

fn read_range(path: &Path, offset: u64, count: u64) -> std::io::Result<Vec<u8>> {
    let mut file = std::fs::File::open(path)?;
    file.seek(SeekFrom::Start(offset))?;
    let mut data = Vec::new();
    file.take(count).read_to_end(&mut data)?;
    Ok(data)
}

fn sha256_of(path: &Path, expected_size: u64) -> TrailResult<String> {
    let read_failed = |error: std::io::Error| {
        TrailError::new(TrailErrorCode::Internal, "The device model could not be read.")
            .detail("cause", error.to_string())
    };
    let mut file = std::fs::File::open(path).map_err(read_failed)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; HASH_READ_BYTES];
    let mut total = 0;
    loop {
        let count = file.read(&mut buffer).map_err(read_failed)?;
        if count == 0 {
            break;
        }
        hasher.update(&buffer[..count]);
        total += count as u64;
        if total > expected_size {
            break;
        }
    }
    if total != expected_size {
        return Err(TrailError::new(
            TrailErrorCode::ObservationStale,
            "The device model changed while it was being read.",
        )
        .detail("reason", "asset_changed"));
    }
    Ok(crate::text::hex(&hasher.finalize()))
}

fn unavailable(reason: &str, device_id: &DeviceId) -> TrailError {
    let message = match reason {
        "device_not_foldable" => "This device has no hinge, so it has no 3D model.",
        _ => "The host has no 3D model for this device.",
    };
    TrailError::new(TrailErrorCode::CapabilityUnavailable, message)
        .detail("deviceId", device_id.to_string())
        .detail("reason", reason)
}

fn changed(device_id: &DeviceId) -> TrailError {
    TrailError::new(
        TrailErrorCode::ObservationStale,
        "The device model changed since it was resolved; resolve it again.",
    )
    .detail("deviceId", device_id.to_string())
    .detail("reason", "asset_changed")
}

fn is_digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

/// The host has no model to offer (a daemon without a toolchain, tests that never resolve one).
pub struct UnavailableDeviceModelSource;

#[async_trait]
impl DaemonDeviceModelSource for UnavailableDeviceModelSource {
    async fn model_file(
        &self,
        _: &DeviceId,
        _: Option<&str>,
        _: &DeviceFoldState,
    ) -> Option<DaemonDeviceModelFile> {
        None
    }
}
