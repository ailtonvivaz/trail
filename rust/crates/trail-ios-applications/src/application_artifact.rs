//! What the iOS Simulator accepts to install: a simulator `.app`, or an `.ipa` whose `Payload/`
//! holds one. Each rejection carries a `reason` detail so every client (CLI, desktop, MCP) can say
//! what is wrong with the file, not just that simctl failed.

use std::collections::HashSet;
use std::fs;
use std::io;
use std::os::unix::fs::DirBuilderExt as _;
use std::path::{Path, PathBuf};

use plist::Dictionary;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::property_list::{parse_dictionary, string, strings};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Kind {
    ApplicationBundle,
    Archive,
}

/// Stable `reason` detail values; clients map them to their own copy.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Reason {
    UnsupportedArtifact,
    ArtifactMissing,
    UnreadableArchive,
    ArchiveWithoutApplication,
    DeviceBuild,
}

impl Reason {
    fn as_str(self) -> &'static str {
        match self {
            Self::UnsupportedArtifact => "unsupported_artifact",
            Self::ArtifactMissing => "artifact_missing",
            Self::UnreadableArchive => "unreadable_archive",
            Self::ArchiveWithoutApplication => "archive_without_application",
            Self::DeviceBuild => "device_build",
        }
    }
}

fn lowercase_extension(path: &Path) -> String {
    path.extension().map(|extension| extension.to_string_lossy().to_lowercase()).unwrap_or_default()
}

pub(crate) fn kind(path: &Path) -> TrailResult<Kind> {
    // The item itself: a link is neither a directory nor a regular file.
    let metadata = fs::symlink_metadata(path).ok();
    match lowercase_extension(path).as_str() {
        "app" => {
            if !metadata.is_some_and(|metadata| metadata.is_dir()) {
                return Err(rejection(
                    Reason::ArtifactMissing,
                    path,
                    "The .app bundle does not exist or is not a directory.",
                ));
            }
            Ok(Kind::ApplicationBundle)
        }
        "ipa" => {
            if !metadata.is_some_and(|metadata| metadata.is_file()) {
                return Err(rejection(
                    Reason::ArtifactMissing,
                    path,
                    "The .ipa does not exist or is not a regular file.",
                ));
            }
            Ok(Kind::Archive)
        }
        _ => Err(rejection(Reason::UnsupportedArtifact, path, "The iOS Simulator installs a .app bundle or an .ipa.")),
    }
}

/// Refuses a build made for a physical device. Xcode stamps the platform in Info.plist; a bundle
/// without that stamp is left to simctl.
pub(crate) fn validate_simulator_bundle(bundle: &Path) -> TrailResult<()> {
    let platforms = supported_platforms(bundle);
    if platforms.is_empty() || platforms.contains("iphonesimulator") || !platforms.contains("iphoneos") {
        return Ok(());
    }
    Err(rejection(
        Reason::DeviceBuild,
        bundle,
        "The app was built for a physical device; the iOS Simulator needs a simulator build.",
    ))
}

/// The single `.app` an extracted `.ipa` carries under `Payload/`.
pub(crate) fn payload_application(extraction: &Path, archive: &Path) -> TrailResult<PathBuf> {
    let entries = fs::read_dir(extraction.join("Payload"))
        .and_then(|entries| entries.map(|entry| entry.map(|entry| entry.path())).collect::<io::Result<Vec<_>>>())
        .map_err(|error| {
            LOG.debug("The .ipa Payload folder cannot be listed", &[("cause", LogValue::error(&error))]);
            rejection(Reason::ArchiveWithoutApplication, archive, "The .ipa has no Payload folder.")
        })?;
    let mut applications = entries.into_iter().filter(|entry| lowercase_extension(entry) == "app");
    match (applications.next(), applications.next()) {
        (Some(application), None) => Ok(application),
        _ => Err(rejection(
            Reason::ArchiveWithoutApplication,
            archive,
            "The .ipa must hold exactly one .app under Payload/.",
        )),
    }
}

pub(crate) fn unreadable_archive(archive: &Path, native_error: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The .ipa could not be extracted.")
        .detail("reason", Reason::UnreadableArchive.as_str())
        .detail("bundlePath", archive.display().to_string())
        .detail("nativeError", native_error.chars().take(4_096).collect::<String>())
}

/// A temporary folder only this user reads, removed when dropped.
pub(crate) struct ExtractionDirectory(PathBuf);

impl ExtractionDirectory {
    pub(crate) fn make() -> TrailResult<Self> {
        let directory = std::env::temp_dir().join(format!("trail-ipa-{}", uuid::Uuid::new_v4()));
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&directory)
            .map_err(|error| TrailError::new(TrailErrorCode::Internal, error.to_string()))?;
        Ok(Self(directory))
    }

    pub(crate) fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ExtractionDirectory {
    fn drop(&mut self) {
        if let Err(error) = fs::remove_dir_all(&self.0) {
            LOG.debug(
                "IPA extraction cleanup failed",
                &[("path", LogValue::private(self.0.display())), ("error", LogValue::error(&error))],
            );
        }
    }
}

/// The bundle's `CFBundleIdentifier`, or `None` when Info.plist cannot say.
pub(crate) fn bundle_identifier(bundle: &Path) -> Option<String> {
    let info = info(bundle)?;
    string(&info, "CFBundleIdentifier").filter(|identifier| !identifier.is_empty()).map(str::to_owned)
}

fn info(bundle: &Path) -> Option<Dictionary> {
    let path = bundle.join("Info.plist");
    match fs::read(&path) {
        Ok(data) => parse_dictionary(&data),
        Err(error) => {
            LOG.debug(
                "App Info.plist unreadable",
                &[("path", LogValue::private(path.display())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

fn supported_platforms(bundle: &Path) -> HashSet<String> {
    // Without Info.plist the platform check is left to simctl.
    let Some(info) = info(bundle) else { return HashSet::new() };
    let mut platforms: HashSet<String> =
        strings(&info, "CFBundleSupportedPlatforms").unwrap_or_default().into_iter().map(str::to_lowercase).collect();
    if let Some(platform) = string(&info, "DTPlatformName") {
        platforms.insert(platform.to_lowercase());
    }
    platforms
}

fn rejection(reason: Reason, path: &Path, message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
        .detail("reason", reason.as_str())
        .detail("bundlePath", path.display().to_string())
}
