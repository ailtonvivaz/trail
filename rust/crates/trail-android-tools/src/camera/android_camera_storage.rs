//! The files the Emulator's camera scene reads: composed images and prepared videos.

use std::path::{Path, PathBuf};
use std::time::SystemTime;

use trail_base::{DeviceId, OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_host::paths::standardized;
use trail_logging::{Area, LogValue, Logger};
use trail_tools::CameraSource;

use super::{AndroidCameraCanvas, AndroidCameraPng, AndroidCameraVideoPreparing};

static LOG: Logger = Logger::new(Area::Android, "camera");

#[derive(Debug, Clone)]
pub struct AndroidCameraStorage {
    pub data_directory: PathBuf,
    pub canvas: AndroidCameraCanvas,
    interop_root: PathBuf,
}

impl AndroidCameraStorage {
    pub const SCENE_VIDEO_PREFIX: &'static str = "scene-video-";
    pub const RECENT_VIDEOS_KEPT: usize = 2;

    /// Storage whose interoperability files live in the temporary folder.
    pub fn new(data_directory: &Path) -> Self {
        Self {
            data_directory: standardized(data_directory),
            canvas: AndroidCameraCanvas::EMULATOR_DEFAULT,
            interop_root: standardized(&std::env::temp_dir().join("Trail").join("android-camera")),
        }
    }

    pub fn with_interop_root(
        data_directory: &Path,
        canvas: AndroidCameraCanvas,
        interop_root: &Path,
    ) -> TrailResult<Self> {
        let interop_root = standardized(interop_root);
        validate_interop_root(&interop_root)?;
        Ok(Self { data_directory: standardized(data_directory), canvas, interop_root })
    }

    /// The composed preview image of a device (`source.png`).
    pub fn source_url(&self, device_id: &DeviceId) -> TrailResult<PathBuf> {
        validate_interop_root(&self.interop_root)?;
        Ok(self
            .interop_root
            .join(stable_key(self.data_directory.to_string_lossy().as_bytes()))
            .join(safe_device_key(device_id.native_identifier()))
            .join("source.png"))
    }

    /// The image the Emulator scene reads. Named by content: the Emulator skips a reload whose
    /// `scene.mode` equals the current one, so a new image must be a new path.
    pub fn scene_image_url(&self, png: &[u8], device_id: &DeviceId) -> TrailResult<PathBuf> {
        Ok(self.device_directory(device_id)?.join(format!("scene-{}.png", stable_key(png))))
    }

    /// Composes `source` for the camera canvas, keeps it as the preview (`source.png`) and writes
    /// the scene copy. Returns the scene image path.
    pub fn prepare_image_scene(&self, source: &CameraSource, device_id: &DeviceId) -> TrailResult<String> {
        let path = source.path.as_deref().ok_or_else(|| invalid_source_field("path"))?;
        let input = AndroidCameraPng::read_source(Path::new(path))?;
        let composed = AndroidCameraPng::compose(&input, self.canvas, source.fit)?;
        self.write_source(&composed, device_id)?;
        let scene = self.scene_image_url(&composed, device_id)?;
        if !scene.exists() {
            write_atomically(&scene, &composed).map_err(|error| file_error(&scene, &error))?;
        }
        Ok(scene.to_string_lossy().into_owned())
    }

    /// The prepared video the Emulator scene reads for `source` with its fit, composed once and
    /// reused: named by the source file (path, size, modification date), the fit and the canvas,
    /// so a changed fit or an edited file is a new path (the Emulator skips a reload of the same
    /// `scene.mode`) and coming back to an earlier choice finds it ready.
    pub async fn prepare_video_scene(
        &self,
        source: &CameraSource,
        device_id: &DeviceId,
        preparer: &dyn AndroidCameraVideoPreparing,
    ) -> TrailResult<String> {
        let path = source.path.as_deref().ok_or_else(|| invalid_source_field("path"))?;
        let input = Path::new(path);
        let metadata = std::fs::metadata(input).map_err(|error| file_error(input, &error))?;
        let modified = metadata
            .modified()
            .and_then(|time| time.duration_since(SystemTime::UNIX_EPOCH).map_err(std::io::Error::other))
            .map_err(|error| file_error(input, &error))?;
        let identity = [
            "v1".to_owned(),
            standardized(input).to_string_lossy().into_owned(),
            metadata.len().to_string(),
            modified.as_nanos().to_string(),
            source.fit.as_str().to_owned(),
            format!("{}x{}", self.canvas.width, self.canvas.height),
            self.canvas.background.component().to_string(),
        ]
        .join("|");
        let directory = self.device_directory(device_id)?;
        let scene = directory.join(format!("{}{}.mp4", Self::SCENE_VIDEO_PREFIX, stable_key(identity.as_bytes())));
        if scene.exists() {
            // Most recently used first when old prepared videos are trimmed.
            std::fs::File::options()
                .write(true)
                .open(&scene)
                .and_then(|file| file.set_modified(SystemTime::now()))
                .map_err(|error| file_error(&scene, &error))?;
            return Ok(scene.to_string_lossy().into_owned());
        }
        std::fs::create_dir_all(&directory).map_err(|error| file_error(&directory, &error))?;
        // Composed beside the final name and moved in whole, so a failed or cancelled export never
        // leaves a broken file that a later choice would reuse.
        let partial = directory.join(format!(".partial-{}.mp4", uuid::Uuid::new_v4()));
        let abandoned = OnDrop::new({
            let partial = partial.clone();
            move || {
                if let Err(error) = remove_if_present(&partial) {
                    LOG.debug(
                        "Android Camera partial video stays after a cancelled export",
                        &[("error", LogValue::private(&error))],
                    );
                }
            }
        });
        let composed = preparer
            .compose(input, &partial, self.canvas, source.fit)
            .await
            .and_then(|()| std::fs::rename(&partial, &scene).map_err(|error| file_error(&scene, &error)));
        abandoned.disarm();
        if let Err(error) = composed {
            if let Err(cleanup) = remove_if_present(&partial) {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The Android Camera video could not be prepared, and its partial file stays.",
                )
                .retryable(true)
                .detail("path", partial.to_string_lossy())
                .detail("cause", error.to_string())
                .detail("cleanup", cleanup.to_string()));
            }
            return Err(error);
        }
        Ok(scene.to_string_lossy().into_owned())
    }

    /// Removes the scene files the Emulator no longer shows: every scene image other than
    /// `keeping`, and prepared videos beyond the `recent_videos` most recently used ones besides
    /// `keeping` (switching the fit back and forth reuses them). Fails with the first failure after
    /// trying every file; callers treat cleanup as best effort.
    pub fn remove_scene_files(
        &self,
        keeping: Option<&str>,
        device_id: &DeviceId,
        recent_videos: usize,
    ) -> TrailResult<()> {
        let directory = self.device_directory(device_id)?;
        if !directory.exists() {
            return Ok(());
        }
        let kept = keeping.map(|path| standardized(Path::new(path)));
        let mut removable = Vec::new();
        let mut videos: Vec<(PathBuf, SystemTime)> = Vec::new();
        let entries = std::fs::read_dir(&directory).map_err(|error| file_error(&directory, &error))?;
        for entry in entries {
            let entry = entry.map_err(|error| file_error(&directory, &error))?;
            let path = entry.path();
            if kept.as_ref() == Some(&standardized(&path)) {
                continue;
            }
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with(Self::SCENE_VIDEO_PREFIX) && name.ends_with(".mp4") {
                let used = entry
                    .metadata()
                    .and_then(|metadata| metadata.modified())
                    .map_err(|error| file_error(&path, &error))?;
                videos.push((path, used));
            } else if name.starts_with("scene-") && name.ends_with(".png") {
                removable.push(path);
            }
        }
        videos.sort_by_key(|video| std::cmp::Reverse(video.1));
        removable.extend(videos.into_iter().skip(recent_videos).map(|video| video.0));
        let mut first_error = None;
        for path in removable {
            if let Err(error) = std::fs::remove_file(&path) {
                first_error.get_or_insert_with(|| file_error(&path, &error));
            }
        }
        first_error.map_or(Ok(()), Err)
    }

    pub fn is_scene_image(&self, path: &str, device_id: &DeviceId) -> bool {
        let directory = match self.device_directory(device_id) {
            Ok(directory) => directory,
            Err(error) => {
                LOG.debug("Android Camera folder is unavailable", &[("error", LogValue::error(&error))]);
                return false;
            }
        };
        let path = standardized(Path::new(path));
        path.parent() == Some(standardized(&directory).as_path())
            && path.file_name().is_some_and(|name| name.to_string_lossy().starts_with("scene-"))
    }

    pub fn write_source(&self, data: &[u8], device_id: &DeviceId) -> TrailResult<()> {
        let target = self.source_url(device_id)?;
        let directory = self.device_directory(device_id)?;
        std::fs::create_dir_all(&directory).map_err(|error| file_error(&directory, &error))?;
        write_atomically(&target, data).map_err(|error| file_error(&target, &error))
    }

    pub fn read_source(&self, device_id: &DeviceId) -> TrailResult<Option<Vec<u8>>> {
        let target = self.source_url(device_id)?;
        if !target.exists() {
            return Ok(None);
        }
        AndroidCameraPng::read_source(&target).map(Some)
    }

    fn device_directory(&self, device_id: &DeviceId) -> TrailResult<PathBuf> {
        let mut directory = self.source_url(device_id)?;
        directory.pop();
        Ok(directory)
    }
}

fn validate_interop_root(root: &Path) -> TrailResult<()> {
    if !root.to_string_lossy().chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Ok(());
    }
    Err(TrailError::new(
        TrailErrorCode::InvalidArgument,
        "The Android Camera interoperability root contains an unsafe character.",
    )
    .detail("field", "interopRoot"))
}

/// FNV-1a of `bytes`, as 16 hexadecimal digits.
pub(super) fn stable_key(bytes: &[u8]) -> String {
    let hash = bytes
        .iter()
        .fold(14_695_981_039_346_656_037_u64, |hash, byte| (hash ^ u64::from(*byte)).wrapping_mul(1_099_511_628_211));
    format!("{hash:016x}")
}

fn safe_device_key(identifier: &str) -> String {
    let sanitized: String =
        identifier.chars().map(|c| if c.is_ascii_alphanumeric() || "_-.".contains(c) { c } else { '_' }).collect();
    let readable = if sanitized == "." || sanitized == ".." { "_device" } else { &sanitized };
    format!("{readable}-{}", stable_key(identifier.as_bytes()))
}

/// Writes beside `target` and renames over it, so a reader never sees half a file.
pub(super) fn write_atomically(target: &Path, contents: &[u8]) -> std::io::Result<()> {
    let staging = target.with_file_name(format!(".trail-{}", uuid::Uuid::new_v4()));
    let written = std::fs::write(&staging, contents).and_then(|()| std::fs::rename(&staging, target));
    if written.is_err()
        && let Err(error) = remove_if_present(&staging)
    {
        LOG.debug("Android Camera staging file stays after a failed write", &[("error", LogValue::private(&error))]);
    }
    written
}

fn remove_if_present(path: &Path) -> std::io::Result<()> {
    match std::fs::remove_file(path) {
        Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn file_error(path: &Path, error: &std::io::Error) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, "The Android Camera files could not be accessed.")
        .retryable(true)
        .detail("path", path.to_string_lossy())
        .detail("cause", error.to_string())
}

fn invalid_source_field(field: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The Android Camera source is incomplete.").detail("field", field)
}
