//! The SDK license acceptance files.

use std::path::{Path, PathBuf};

use trail_logging::{Area, LogValue, Logger};

use crate::files;

static LOG: Logger = Logger::new(Area::Android, "setup.license");

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidLicenseError {
    /// The license has no hash Trail knows (for example `android-sdk-preview-license`).
    #[error("unsupported license {id}")]
    Unsupported { id: String },
    #[error("disk: {detail}")]
    Disk { detail: String },
    #[error("unknown: {detail}")]
    Unknown { detail: String },
}

impl AndroidLicenseError {
    pub fn failure_class_name(&self) -> &'static str {
        match self {
            Self::Disk { .. } => "disk",
            Self::Unsupported { .. } | Self::Unknown { .. } => "unknown",
        }
    }
}

/// Reads and appends the SDK license acceptance files (`<sdk>/licenses/<id>`), the same files
/// `sdkmanager --licenses` writes. Accepting only ever appends a line; existing lines (including
/// hashes of other licenses accepted elsewhere) are never rewritten or removed.
#[derive(Debug, Clone, Copy, Default)]
pub struct AndroidLicenseStore;

impl AndroidLicenseStore {
    /// License id -> the hash `sdkmanager` records. `android-sdk-preview-license` is deliberately
    /// absent: its hash is unknown, so Trail cannot accept it.
    pub const KNOWN_HASHES: [(&'static str, &'static str); 2] = [
        ("android-sdk-license", "24333f8a63b6825ea9c5514f83c2829b004d1fee"),
        ("android-sdk-arm-dbt-license", "859f317696f67ef3d7f30a50a5560e7834b43903"),
    ];

    pub fn hash(id: &str) -> Option<&'static str> {
        Self::KNOWN_HASHES.iter().find(|(known, _)| *known == id).map(|(_, hash)| *hash)
    }

    pub fn file_path(id: &str, sdk_root: &Path) -> PathBuf {
        sdk_root.join("licenses").join(id)
    }

    /// True when `<sdk>/licenses/<id>` contains the license hash on some line. Unknown ids are
    /// never accepted.
    pub fn is_accepted(&self, id: &str, sdk_root: &Path) -> bool {
        let Some(hash) = Self::hash(id) else { return false };
        let path = Self::file_path(id, sdk_root);
        if !path.exists() {
            return false;
        }
        match std::fs::read_to_string(&path) {
            Ok(content) => lines(&content).any(|line| line == hash),
            Err(error) => {
                LOG.debug(
                    "License file could not be read",
                    &[("id", LogValue::private(id)), ("error", LogValue::error(&error))],
                );
                false
            }
        }
    }

    /// Appends each license hash that is not yet present. Validates every id before writing
    /// anything.
    pub fn accept<S: AsRef<str>>(&self, ids: &[S], sdk_root: &Path) -> Result<(), AndroidLicenseError> {
        let hashes = ids
            .iter()
            .map(|id| {
                let id = id.as_ref();
                Self::hash(id)
                    .map(|hash| (id, hash))
                    .ok_or_else(|| AndroidLicenseError::Unsupported { id: id.to_owned() })
            })
            .collect::<Result<Vec<_>, _>>()?;
        for (id, hash) in hashes {
            append(id, hash, sdk_root).map_err(|error| {
                LOG.debug(
                    "License could not be recorded",
                    &[("id", LogValue::private(id)), ("error", LogValue::error(&error))],
                );
                if files::is_out_of_space(&error) {
                    AndroidLicenseError::Disk { detail: "no space left on device".to_owned() }
                } else {
                    AndroidLicenseError::Unknown { detail: error.kind().to_string() }
                }
            })?;
        }
        Ok(())
    }
}

fn append(id: &str, hash: &str, sdk_root: &Path) -> std::io::Result<()> {
    let path = AndroidLicenseStore::file_path(id, sdk_root);
    std::fs::create_dir_all(sdk_root.join("licenses"))?;
    let mut content = String::new();
    if path.exists() {
        content = std::fs::read_to_string(&path)?;
        if lines(&content).any(|line| line == hash) {
            return Ok(());
        }
        if !content.is_empty() && !content.ends_with('\n') {
            content.push('\n');
        }
    }
    content.push_str(hash);
    content.push('\n');
    files::write_atomically(&path, content.as_bytes(), &LOG)
}

fn lines(content: &str) -> impl Iterator<Item = &str> {
    content.split(['\n', '\r']).map(str::trim).filter(|line| !line.is_empty())
}
