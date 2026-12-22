//! The device shells the daemon resolved, cached on disk by content.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use futures_util::FutureExt;
use futures_util::future::{BoxFuture, Shared};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    DeviceFrameButtonArtwork, DeviceFrameCornerRadii, DeviceFrameLayerRole, DeviceFrameMaskPolarity,
    DeviceFrameSnapshot, HardwareButton, PlatformDeviceFrame, ScreenGeometry, ScreenPixelSize, ScreenRect,
    device_frame_limits,
};

use crate::foundation_json::{self, Layout, Slashes};

/// 2: hardware buttons. 3: their caps, drawn apart from the shell. 4: the well's own rect. A cached
/// manifest of another version is resolved again.
const SCHEMA_VERSION: i64 = 4;
const MANIFEST_FILENAME: &str = "manifest.json";
const ASSETS_DIRECTORY_NAME: &str = "assets";
const SUPPORTED_CONTENT_TYPES: [&str; 5] = ["image/png", "image/jpeg", "image/webp", "image/svg+xml", "image/avif"];

/// The cache-safe result exposed to the wire layer. Layer bytes deliberately stay in the
/// content-addressed cache and are read through `read_asset`, never embedded in this descriptor.
///
/// `session_id`/`generation` are absent for a shell resolved from host metadata without a Session
/// (stopped, booting or not-yet-ready device): the portrait shell of the device type.
#[derive(Debug, Clone, PartialEq)]
pub struct DaemonDeviceFrameResolution {
    pub manifest: DaemonDeviceFrameManifest,
    pub session_id: Option<String>,
    pub generation: Option<u64>,
    pub resolved_at_monotonic_nanoseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct DaemonDeviceFrameAsset {
    pub device_id: DeviceId,
    pub revision: String,
    pub sha256: String,
    pub content_type: String,
    pub data: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonDeviceFrameLayer {
    pub role: DeviceFrameLayerRole,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub mask_polarity: Option<DeviceFrameMaskPolarity>,
    pub pixel_size: ScreenPixelSize,
    pub source_rect: ScreenRect,
    pub destination_rect: ScreenRect,
    pub content_type: String,
    pub sha256: String,
    pub byte_count: usize,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DaemonDeviceFrameButton {
    pub button: HardwareButton,
    pub rect: ScreenRect,
    /// The cap, inline: a few kilobytes, part of the frame's revision.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub artwork: Option<DeviceFrameButtonArtwork>,
}

/// On-disk manifest. It intentionally contains only canonical, portable descriptor data; there are
/// no host paths, URLs, or provider implementation identifiers in this format.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DaemonDeviceFrameManifest {
    pub schema_version: i64,
    #[serde(rename = "deviceID")]
    pub device_id: DeviceId,
    pub source_revision: String,
    pub revision: String,
    pub screen_geometry: ScreenGeometry,
    pub frame_size: ScreenPixelSize,
    pub display_rect: ScreenRect,
    pub corner_radii: DeviceFrameCornerRadii,
    pub layers: Vec<DaemonDeviceFrameLayer>,
    pub buttons: Vec<DaemonDeviceFrameButton>,
}

/// The manifest without its revision: what the revision is the digest of.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct UnsignedManifest<'a> {
    schema_version: i64,
    #[serde(rename = "deviceID")]
    device_id: &'a DeviceId,
    source_revision: &'a str,
    screen_geometry: ScreenGeometry,
    frame_size: ScreenPixelSize,
    display_rect: ScreenRect,
    corner_radii: DeviceFrameCornerRadii,
    layers: &'a [DaemonDeviceFrameLayer],
    buttons: &'a [DaemonDeviceFrameButton],
}

/// The device a frame is resolved for, inside a finite Session.
#[async_trait]
pub trait DeviceFrameSession: Send + Sync {
    fn device_id(&self) -> DeviceId;
    fn session_id(&self) -> String;
    fn generation(&self) -> u64;
    async fn screen_geometry(&self) -> TrailResult<ScreenGeometry>;
    async fn resolve_device_frame(&self) -> TrailResult<Option<DeviceFrameSnapshot>>;
}

#[derive(Debug, Clone, PartialEq)]
struct ResolvedCore {
    manifest: DaemonDeviceFrameManifest,
    session_id: String,
    generation: u64,
    resolved_at_monotonic_nanoseconds: u64,
}

impl ResolvedCore {
    fn response(&self) -> DaemonDeviceFrameResolution {
        DaemonDeviceFrameResolution {
            manifest: self.manifest.clone(),
            session_id: Some(self.session_id.clone()),
            generation: Some(self.generation),
            resolved_at_monotonic_nanoseconds: self.resolved_at_monotonic_nanoseconds,
        }
    }
}

type Resolving = Shared<BoxFuture<'static, TrailResult<ResolvedCore>>>;

/// The key of one resolution: a geometry within a generation of a device.
struct Entry<T> {
    device_id: DeviceId,
    generation: u64,
    geometry: ScreenGeometry,
    value: T,
}

impl<T> Entry<T> {
    fn matches(&self, device_id: &DeviceId, generation: u64, geometry: &ScreenGeometry) -> bool {
        self.device_id == *device_id && self.generation == generation && self.geometry == *geometry
    }
}

#[derive(Default)]
struct State {
    resolved: Vec<Entry<DaemonDeviceFrameResolution>>,
    /// Session-less shells are static per device type, so one manifest per device suffices.
    shell_by_device: HashMap<DeviceId, DaemonDeviceFrameManifest>,
    in_flight: Vec<Entry<(u64, Resolving)>>,
    next_flight: u64,
    /// Bumped by `invalidate`; a resolution that started under an older count is not cached.
    invalidations: HashMap<DeviceId, u64>,
}

/// Serializes finite frame resolution per device generation and screen geometry, and owns the disk
/// cache. A new generation or a new geometry within it (a foldable lighting another panel, a
/// rotation) asks the Runtime once; later consumers of that same pair coalesce on the in-flight
/// work or reuse its manifest.
pub struct DaemonDeviceFrameStore {
    directory: PathBuf,
    state: Arc<Mutex<State>>,
}

impl DaemonDeviceFrameStore {
    pub fn new(directory: impl Into<PathBuf>) -> Self {
        Self {
            directory: directory.into(),
            state: Arc::new(Mutex::new(State::default())),
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn resolve(&self, session: Arc<dyn DeviceFrameSession>) -> TrailResult<DaemonDeviceFrameResolution> {
        let geometry = session.screen_geometry().await?;
        let device_id = session.device_id();
        let generation = session.generation();

        let (flight, invalidation, resolving) = {
            let mut state = self.state();
            if let Some(entry) = state.resolved.iter().find(|e| e.matches(&device_id, generation, &geometry)) {
                return Ok(entry.value.clone());
            }
            let invalidation = state.invalidations.get(&device_id).copied().unwrap_or(0);
            if let Some(entry) = state.in_flight.iter().find(|e| e.matches(&device_id, generation, &geometry)) {
                let resolving = entry.value.1.clone();
                (None, invalidation, resolving)
            } else {
                // A task of its own, shared only for this generation: it runs to its end and keeps
                // the disk materialization off the lock while concurrent consumers join it.
                let task = tokio::spawn(resolve_and_publish(session, self.directory.clone()));
                let resolving = async move {
                    task.await.unwrap_or_else(|error| {
                        Err(TrailError::new(
                            TrailErrorCode::Internal,
                            "Resolving the device frame did not finish.",
                        )
                        .detail("cause", error.to_string()))
                    })
                }
                .boxed()
                .shared();
                state.next_flight += 1;
                let flight = state.next_flight;
                state.in_flight.push(Entry {
                    device_id: device_id.clone(),
                    generation,
                    geometry,
                    value: (flight, resolving.clone()),
                });
                (Some(flight), invalidation, resolving)
            }
        };

        let outcome = resolving.await;
        let Some(flight) = flight else {
            return outcome.map(|resolved| resolved.response());
        };
        let mut state = self.state();
        let current = state.invalidations.get(&device_id).copied().unwrap_or(0) == invalidation;
        if current {
            state.in_flight.retain(|entry| entry.value.0 != flight);
        }
        let response = outcome?.response();
        if current {
            // Earlier generations of this device can no longer be asked for.
            state
                .resolved
                .retain(|entry| entry.device_id != device_id || entry.generation == generation);
            state.resolved.retain(|entry| !entry.matches(&device_id, generation, &geometry));
            state.resolved.push(Entry {
                device_id,
                generation,
                geometry,
                value: response.clone(),
            });
        }
        // Otherwise the host configuration changed while this ran: answer it, keep nothing.
        Ok(response)
    }

    /// Forgets what was resolved for the device after its host configuration changed (a repaired
    /// shell), so the next request resolves it again. Published assets stay on disk: they are
    /// content-addressed and harmless.
    pub fn invalidate(&self, device_id: &DeviceId) {
        let mut state = self.state();
        state.resolved.retain(|entry| entry.device_id != *device_id);
        // A resolution already running read the configuration before the change: new requests must
        // not join it, and its result is not cached.
        state.in_flight.retain(|entry| entry.device_id != *device_id);
        state.shell_by_device.remove(device_id);
        *state.invalidations.entry(device_id.clone()).or_default() += 1;
    }

    /// Publishes a Session-less shell into the same content-addressed cache, so its layers are read
    /// through `read_asset` like a live frame.
    pub fn publish_shell(
        &self,
        frame: &PlatformDeviceFrame,
        device_id: &DeviceId,
        resolved_at_monotonic_nanoseconds: u64,
    ) -> TrailResult<DaemonDeviceFrameResolution> {
        let mut state = self.state();
        let cached = state
            .shell_by_device
            .get(device_id)
            .filter(|cached| cached.source_revision == frame.source_revision)
            .cloned();
        let manifest = match cached {
            Some(cached) => cached,
            None => {
                let manifest = manifest_of(device_id, frame)?;
                publish(&manifest, frame, &self.directory)?;
                state.shell_by_device.insert(device_id.clone(), manifest.clone());
                manifest
            }
        };
        Ok(DaemonDeviceFrameResolution {
            manifest,
            session_id: None,
            generation: None,
            resolved_at_monotonic_nanoseconds,
        })
    }

    /// Cache-only read used by the binary endpoint. It never opens a DeviceSession and cannot cause
    /// a provider, emulator, or simulator call.
    pub fn read_asset(
        &self,
        device_id: &DeviceId,
        revision: &str,
        sha256: &str,
    ) -> TrailResult<DaemonDeviceFrameAsset> {
        if !(is_digest(revision) && is_digest(sha256)) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The device frame asset identity is invalid.",
            ));
        }
        let absent = || {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The requested device frame asset is not present in the daemon cache.",
            )
        };
        let not_cached = || absent().detail("deviceId", device_id.to_string()).detail("revision", revision);
        let frame_directory = self.directory.join(safe_device_directory_name(device_id)).join(revision);
        let manifest: DaemonDeviceFrameManifest = std::fs::read(frame_directory.join(MANIFEST_FILENAME))
            .ok()
            .and_then(|data| serde_json::from_slice(&data).ok())
            .ok_or_else(not_cached)?;
        let layer = manifest
            .layers
            .iter()
            .find(|layer| layer.sha256 == sha256)
            .filter(|_| {
                manifest.schema_version == SCHEMA_VERSION
                    && manifest.device_id == *device_id
                    && manifest.revision == revision
            })
            .ok_or_else(not_cached)?;
        let data = std::fs::read(frame_directory.join(ASSETS_DIRECTORY_NAME).join(&layer.sha256))
            .map_err(|_| absent().detail("sha256", sha256))?;
        if data.len() != layer.byte_count || digest(&data) != layer.sha256 {
            return Err(TrailError::new(
                TrailErrorCode::ProtocolMismatch,
                "The cached device frame asset failed its integrity check.",
            )
            .detail("sha256", sha256));
        }
        Ok(DaemonDeviceFrameAsset {
            device_id: device_id.clone(),
            revision: revision.to_owned(),
            sha256: sha256.to_owned(),
            content_type: layer.content_type.clone(),
            data,
        })
    }
}

async fn resolve_and_publish(session: Arc<dyn DeviceFrameSession>, directory: PathBuf) -> TrailResult<ResolvedCore> {
    let Some(snapshot) = session.resolve_device_frame().await? else {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "A physical device frame is not available for this device.",
        )
        .detail("deviceId", session.device_id().to_string()));
    };
    if !(snapshot.device_id == session.device_id()
        && snapshot.generation == session.generation()
        && snapshot.session_id == session.session_id())
    {
        return Err(TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The Runtime returned a device frame for a different Session.",
        ));
    }
    let manifest = manifest_of(&snapshot.device_id, &snapshot.frame)?;
    publish(&manifest, &snapshot.frame, &directory)?;
    Ok(ResolvedCore {
        manifest,
        session_id: snapshot.session_id,
        generation: snapshot.generation,
        resolved_at_monotonic_nanoseconds: snapshot.resolved_at_monotonic_nanoseconds,
    })
}

fn manifest_of(device_id: &DeviceId, frame: &PlatformDeviceFrame) -> TrailResult<DaemonDeviceFrameManifest> {
    let invalid = || {
        TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The Runtime returned an invalid device frame layer.",
        )
    };
    let layers = frame
        .layers
        .iter()
        .map(|layer| {
            if !(SUPPORTED_CONTENT_TYPES.contains(&layer.content_type.as_str())
                && layer.data.len() <= device_frame_limits::MAXIMUM_ASSET_BYTES
                && digest(&layer.data) == layer.sha256)
            {
                return Err(invalid());
            }
            Ok(DaemonDeviceFrameLayer {
                role: layer.role,
                mask_polarity: layer.mask_polarity,
                pixel_size: layer.pixel_size,
                source_rect: layer.source_rect,
                destination_rect: layer.destination_rect,
                content_type: layer.content_type.clone(),
                sha256: layer.sha256.clone(),
                byte_count: layer.data.len(),
            })
        })
        .collect::<TrailResult<Vec<_>>>()?;
    let buttons: Vec<DaemonDeviceFrameButton> = frame
        .buttons
        .iter()
        .map(|button| DaemonDeviceFrameButton {
            button: button.button,
            rect: button.rect,
            artwork: button.artwork.clone(),
        })
        .collect();
    let unsigned = UnsignedManifest {
        schema_version: SCHEMA_VERSION,
        device_id,
        source_revision: &frame.source_revision,
        screen_geometry: frame.screen_geometry,
        frame_size: frame.frame_size,
        display_rect: frame.display_rect,
        corner_radii: frame.corner_radii,
        layers: &layers,
        buttons: &buttons,
    };
    let encoded = foundation_json::encode(&unsigned, Layout::Compact, Slashes::Plain).map_err(|error| {
        TrailError::new(TrailErrorCode::Internal, "The device frame manifest could not be encoded.")
            .detail("cause", error.to_string())
    })?;
    Ok(DaemonDeviceFrameManifest {
        schema_version: SCHEMA_VERSION,
        device_id: device_id.clone(),
        source_revision: frame.source_revision.clone(),
        revision: digest(&encoded),
        screen_geometry: frame.screen_geometry,
        frame_size: frame.frame_size,
        display_rect: frame.display_rect,
        corner_radii: frame.corner_radii,
        layers,
        buttons,
    })
}

fn publish(
    manifest: &DaemonDeviceFrameManifest,
    frame: &PlatformDeviceFrame,
    cache_directory: &Path,
) -> TrailResult<()> {
    let device_directory = cache_directory.join(safe_device_directory_name(&manifest.device_id));
    let final_directory = device_directory.join(&manifest.revision);
    let final_manifest = final_directory.join(MANIFEST_FILENAME);
    if final_manifest.exists() {
        return Ok(());
    }

    let failed = |error: &dyn std::fmt::Display| {
        TrailError::new(TrailErrorCode::Internal, "The device frame could not be cached.")
            .detail("cause", error.to_string())
    };
    std::fs::create_dir_all(&device_directory).map_err(|e| failed(&e))?;
    let temporary = device_directory.join(format!(".pending-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir(&temporary).map_err(|e| failed(&e))?;
    let assets = temporary.join(ASSETS_DIRECTORY_NAME);
    std::fs::create_dir(&assets).map_err(|e| failed(&e))?;
    for layer in &frame.layers {
        crate::atomic_file::write(&assets.join(&layer.sha256), &layer.data).map_err(|e| failed(&e))?;
    }
    let data = foundation_json::encode(manifest, Layout::Compact, Slashes::Plain).map_err(|e| failed(&e))?;
    crate::atomic_file::write(&temporary.join(MANIFEST_FILENAME), &data).map_err(|e| failed(&e))?;
    if let Err(error) = std::fs::rename(&temporary, &final_directory) {
        // A second daemon should never race this process (the registry lock enforces that), but
        // tolerate an already-complete immutable publication instead of overwriting it.
        if !final_manifest.exists() {
            return Err(failed(&error));
        }
    }
    Ok(())
}

fn safe_device_directory_name(device_id: &DeviceId) -> String {
    let stem: String = device_id
        .as_str()
        .bytes()
        .take(80)
        .map(|byte| {
            if byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_' {
                char::from(byte)
            } else {
                '_'
            }
        })
        .collect();
    let digest = digest(device_id.as_str().as_bytes());
    format!("{stem}-{}", &digest[..16])
}

fn digest(data: &[u8]) -> String {
    crate::text::hex(&Sha256::digest(data))
}

fn is_digest(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}
