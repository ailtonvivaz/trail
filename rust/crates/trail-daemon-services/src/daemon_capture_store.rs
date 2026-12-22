//! The gallery: one `<id>.trailcapture` package per Capture, newest first by id. Exports are
//! written beside it, never into a package.

use std::fmt::Display;
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use serde::Deserialize;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{DeviceFrameLayerRole, DeviceFrameMaskPolarity, ScreenVideoSound};

use crate::daemon_capture_exports::duplicate_export;
use crate::daemon_capture_format::{DaemonCaptureFormat, DaemonCaptureId};
use crate::daemon_capture_manifest::{
    DaemonCaptureFrame, DaemonCaptureFrameArt, DaemonCaptureFrameArtLayer, DaemonCaptureFrameLayer,
    DaemonCaptureManifest, DaemonCaptureWriter,
};

static LOG: Logger = Logger::new(Area::Daemon, "captures");

#[derive(Debug, Clone)]
pub struct DaemonCaptureStore {
    pub directory: PathBuf,
    pub exports_directory: PathBuf,
}

impl DaemonCaptureStore {
    pub fn new(directory: impl Into<PathBuf>, exports_directory: impl Into<PathBuf>) -> Self {
        Self { directory: directory.into(), exports_directory: exports_directory.into() }
    }

    pub fn make_package(&self, created_at: SystemTime) -> TrailResult<(String, PathBuf)> {
        std::fs::create_dir_all(&self.directory).map_err(|error| failed(&self.directory, &error))?;
        let capture_id = DaemonCaptureId::make(created_at);
        let folder = self.folder(&capture_id);
        std::fs::create_dir(&folder).map_err(|error| failed(&folder, &error))?;
        Ok((capture_id, folder))
    }

    pub fn write(&self, manifest: &DaemonCaptureManifest) -> TrailResult<()> {
        let file = self.folder(&manifest.id).join(DaemonCaptureFormat::MANIFEST_FILENAME);
        let data = DaemonCaptureFormat::encode(manifest).map_err(|error| failed(&file, &error))?;
        crate::atomic_file::write(&file, &data).map_err(|error| failed(&file, &error))
    }

    /// Writes the frame's artwork into the package and returns its manifest entry.
    pub fn write_frame(&self, art: &DaemonCaptureFrameArt, capture_id: &str) -> TrailResult<DaemonCaptureFrame> {
        let package = self.folder(capture_id);
        let folder = package.join(DaemonCaptureFormat::FRAME_FOLDER);
        std::fs::create_dir_all(&folder).map_err(|error| failed(&folder, &error))?;
        let mut layers = Vec::with_capacity(art.layers.len());
        for (index, layer) in art.layers.iter().enumerate() {
            let name = layer.role.as_str().replace('_', "-");
            let suffix = if index == 0 { String::new() } else { format!("-{}", index + 1) };
            let file = format!("{}/{name}{suffix}.png", DaemonCaptureFormat::FRAME_FOLDER);
            let path = package.join(&file);
            crate::atomic_file::write(&path, &layer.png).map_err(|error| failed(&path, &error))?;
            layers.push(DaemonCaptureFrameLayer {
                role: layer.role.as_str().to_owned(),
                mask_polarity: layer.mask_polarity.map(|polarity| polarity.as_str().to_owned()),
                file,
                source: layer.source_rect,
                destination: layer.destination_rect,
            });
        }
        Ok(DaemonCaptureFrame {
            size: art.frame_size,
            screen_rect: art.display_rect,
            corner_radii: art.corner_radii,
            content_rotation: art.content_rotation,
            layers,
        })
    }

    /// The frame kept with a Capture, with its artwork read back; layers this reader does not
    /// know are left out.
    pub fn frame_art(manifest: &DaemonCaptureManifest, folder: &Path) -> Option<DaemonCaptureFrameArt> {
        let frame = manifest.frame.as_ref()?;
        let mut layers = Vec::with_capacity(frame.layers.len());
        for layer in &frame.layers {
            let Some(role) = DeviceFrameLayerRole::from_raw(&layer.role) else {
                LOG.debug(
                    "Frame layer of an unknown role left out",
                    &[("capture", LogValue::id(&manifest.id)), ("role", LogValue::private(&layer.role))],
                );
                continue;
            };
            match std::fs::read(folder.join(&layer.file)) {
                Ok(png) => layers.push(DaemonCaptureFrameArtLayer {
                    role,
                    mask_polarity: layer.mask_polarity.as_deref().and_then(DeviceFrameMaskPolarity::from_raw),
                    source_rect: layer.source,
                    destination_rect: layer.destination,
                    png,
                }),
                Err(error) => {
                    LOG.debug(
                        "Capture frame layer unreadable",
                        &[("capture", LogValue::id(&manifest.id)), ("error.type", LogValue::error(&error))],
                    );
                    return None;
                }
            }
        }
        Some(DaemonCaptureFrameArt {
            frame_size: frame.size,
            display_rect: frame.screen_rect,
            corner_radii: frame.corner_radii,
            content_rotation: frame.content_rotation,
            layers,
        })
    }

    pub fn folder(&self, capture_id: &str) -> PathBuf {
        self.directory.join(format!("{capture_id}.{}", DaemonCaptureFormat::PACKAGE_EXTENSION))
    }

    /// A fresh folder for one export of `capture_id`, outside its package.
    pub fn make_export_folder(&self, capture_id: &str, export_id: uuid::Uuid) -> TrailResult<PathBuf> {
        if !DaemonCaptureId::is_valid(capture_id) {
            return Err(not_a_capture_id(capture_id));
        }
        let parent = self.exports_directory.join(capture_id);
        std::fs::create_dir_all(&parent).map_err(|error| failed(&parent, &error))?;
        let folder = parent.join(export_id.hyphenated().to_string());
        // The directory itself reserves the attempt, including after its receipt ages out.
        match std::fs::create_dir(&folder) {
            Ok(()) => Ok(folder),
            Err(error) if error.kind() == io::ErrorKind::AlreadyExists => Err(duplicate_export()),
            Err(error) => Err(failed(&folder, &error)),
        }
    }

    pub fn manifest(&self, capture_id: &str) -> TrailResult<Option<DaemonCaptureManifest>> {
        if !DaemonCaptureId::is_valid(capture_id) {
            return Ok(None);
        }
        let folder = self.folder(capture_id);
        if !folder.exists() {
            return Ok(None);
        }
        Self::read_gallery_package(&folder).map(Some)
    }

    /// Only the gallery uses the folder name to resolve a capture by ID. An external copy may
    /// have any name, but a gallery lookup must read the exact package it requested.
    fn read_gallery_package(folder: &Path) -> TrailResult<DaemonCaptureManifest> {
        let attributes = std::fs::symlink_metadata(folder).map_err(|error| failed(folder, &error))?;
        if !attributes.is_dir() {
            return Err(invalid("The gallery entry is not a capture folder."));
        }
        let manifest = Self::read(folder)?;
        if folder.file_stem().and_then(|stem| stem.to_str()) != Some(manifest.id.as_str()) {
            return Err(invalid("The folder name does not match the capture ID."));
        }
        Ok(manifest)
    }

    /// Every Capture on disk, newest first; a package this reader cannot open is skipped.
    pub fn manifests(&self) -> Vec<DaemonCaptureManifest> {
        let entries = match std::fs::read_dir(&self.directory) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug("No gallery folder yet", &[("error.type", LogValue::error(&error))]);
                return Vec::new();
            }
        };
        let mut manifests: Vec<DaemonCaptureManifest> = entries
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .filter(|path| {
                !path.file_name().is_some_and(|name| name.to_string_lossy().starts_with('.'))
                    && path.extension().is_some_and(|extension| extension == DaemonCaptureFormat::PACKAGE_EXTENSION)
            })
            .filter_map(|package| match Self::read_gallery_package(&package) {
                Ok(manifest) => Some(manifest),
                Err(error) => {
                    let name = package.file_name().unwrap_or_default().to_string_lossy().into_owned();
                    LOG.debug(
                        "Skipping a package this reader cannot open",
                        &[
                            ("capture.package", LogValue::private(name)),
                            ("error.type", LogValue::error(&error)),
                        ],
                    );
                    None
                }
            })
            .collect();
        manifests.sort_by(|left, right| right.id.cmp(&left.id));
        manifests
    }

    pub fn delete(&self, capture_id: &str) -> TrailResult<()> {
        if !DaemonCaptureId::is_valid(capture_id) {
            return Err(not_a_capture_id(capture_id));
        }
        let folder = self.folder(capture_id);
        std::fs::remove_dir_all(&folder).map_err(|error| failed(&folder, &error))?;
        let exports = self.exports_directory.join(capture_id);
        if exports.exists()
            && let Err(error) = std::fs::remove_dir_all(&exports)
        {
            LOG.debug(
                "Exports of a deleted Capture left",
                &[("capture", LogValue::id(capture_id)), ("error.type", LogValue::error(&error))],
            );
        }
        Ok(())
    }

    /// Reads a package's manifest: any version this reader knows, upgraded to the current model.
    /// A version written by a newer Trail is refused with `unsupportedCaptureFormat`.
    pub fn read(package: &Path) -> TrailResult<DaemonCaptureManifest> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Header {
            format_version: i64,
            writer: Option<DaemonCaptureWriter>,
        }
        let file = package.join(DaemonCaptureFormat::MANIFEST_FILENAME);
        let data = std::fs::read(&file).map_err(|error| failed(&file, &error))?;
        let header: Header = serde_json::from_slice(&data).map_err(|error| failed(&file, &error))?;
        let (oldest, newest) = (*DaemonCaptureFormat::READABLE.start(), *DaemonCaptureFormat::READABLE.end());
        if !DaemonCaptureFormat::READABLE.contains(&header.format_version) {
            let writer = header
                .writer
                .map_or_else(|| "a newer Trail".to_owned(), |writer| format!("{} {}", writer.name, writer.version));
            let code = if header.format_version > newest {
                TrailErrorCode::UnsupportedCaptureFormat
            } else {
                TrailErrorCode::InvalidArgument
            };
            return Err(TrailError::new(
                code,
                format!("The Capture was made by {writer}, in a format this Trail cannot read. Update Trail to open it."),
            )
            .detail("formatVersion", header.format_version.to_string())
            .detail("readableFormatVersions", format!("{oldest}-{newest}")));
        }
        // Only version 1 exists: it decodes straight into the current model.
        let manifest: DaemonCaptureManifest =
            serde_json::from_slice(&data).map_err(|error| failed(&file, &error))?;
        // The id names folders (gallery, exports): a package from elsewhere never reaches outside them.
        if !DaemonCaptureId::is_valid(&manifest.id) {
            return Err(invalid("The Capture's id is not valid.").detail("captureId", manifest.id));
        }
        validate_files(&manifest, package)?;
        refuse_symlinks(package)?;
        Ok(manifest)
    }
}

/// Trail never writes a symlink into a package; one from elsewhere could lead the daemon's writes
/// (a redrawn preview) or deletes outside it, so a package holding any is refused.
fn refuse_symlinks(package: &Path) -> TrailResult<()> {
    let mut folders = vec![package.to_path_buf()];
    while let Some(folder) = folders.pop() {
        let entries = match std::fs::read_dir(&folder) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug("Package entry unreadable", &[("error.type", LogValue::error(&error))]);
                return Err(symbolic_link(&folder));
            }
        };
        for entry in entries {
            let kind = entry.and_then(|entry| entry.file_type().map(|kind| (entry.path(), kind)));
            match kind {
                Ok((path, kind)) if kind.is_symlink() => return Err(symbolic_link(&path)),
                Ok((path, kind)) if kind.is_dir() => folders.push(path),
                Ok(_) => {}
                Err(error) => {
                    LOG.debug("Package entry unreadable", &[("error.type", LogValue::error(&error))]);
                    return Err(symbolic_link(&folder));
                }
            }
        }
    }
    Ok(())
}

/// Every file the manifest names stays inside the package: relative, no `..`, and no symlink
/// leading out. A package from elsewhere never makes the daemon read outside it.
fn validate_files(manifest: &DaemonCaptureManifest, package: &Path) -> TrailResult<()> {
    let mut files: Vec<&str> = Vec::new();
    if let Some(image) = &manifest.image {
        files.push(&image.file);
    }
    if let Some(video) = &manifest.video {
        files.push(&video.timeline);
        files.extend(video.segments.iter().map(|segment| segment.file.as_str()));
        if let ScreenVideoSound::Recorded(track) = &video.sound {
            files.push(&track.file);
        }
    }
    if let Some(frame) = &manifest.frame {
        files.extend(frame.layers.iter().map(|layer| layer.file.as_str()));
    }
    if let Some(preview) = &manifest.preview {
        files.push(&preview.file);
        files.extend([&preview.thumbnail, &preview.quick_look].into_iter().flatten().map(String::as_str));
    }
    let base = package.canonicalize().map_err(|error| failed(package, &error))?;
    for file in files {
        let outside = file.is_empty()
            || Path::new(file).has_root()
            || file.split('/').any(|component| component == "..")
            || {
                // A file not written yet (a preview still drawing) resolves to itself, under the
                // package.
                let joined = base.join(file);
                let resolved = joined.canonicalize().unwrap_or(joined);
                resolved == base || !resolved.starts_with(&base)
            };
        if outside {
            return Err(invalid("The Capture names a file outside its package.").detail("file", file));
        }
    }
    Ok(())
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

fn not_a_capture_id(capture_id: &str) -> TrailError {
    invalid("Not a Capture id.").detail("captureId", capture_id)
}

fn symbolic_link(path: &Path) -> TrailError {
    invalid("The Capture package holds a symbolic link.")
        .detail("file", path.file_name().unwrap_or_default().to_string_lossy().into_owned())
}

pub(crate) fn failed(path: &Path, cause: &dyn Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "The Capture could not be read or written.")
        .detail("path", path.display().to_string())
        .detail("cause", cause.to_string())
}
