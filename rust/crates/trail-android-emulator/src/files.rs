//! File operations this crate needs that the standard library does not give in one call.

use std::io::Write as _;
use std::path::{Component, Path, PathBuf};

/// Writes `contents` to a temporary file beside `path`, then renames it into place: a reader sees
/// the old file or the new one, never half of it.
pub(crate) fn write_atomically(path: &Path, contents: &[u8]) -> std::io::Result<()> {
    let directory = path.parent().unwrap_or_else(|| Path::new("."));
    let name = path.file_name().map_or_else(|| "file".into(), |name| name.to_string_lossy());
    let staging = directory.join(format!(".{name}.trail-{}", uuid::Uuid::new_v4()));
    let written = std::fs::File::create(&staging).and_then(|mut file| {
        file.write_all(contents)?;
        file.sync_all()
    });
    let renamed = written.and_then(|()| std::fs::rename(&staging, path));
    if renamed.is_err() && staging.exists() {
        // The staging file never became the target; leaving it would only add clutter.
        if let Err(error) = std::fs::remove_file(&staging) {
            trail_android::log::DEVICE.debug(
                "Staging file not removed after a failed write",
                &[("error", trail_logging::LogValue::private(error))],
            );
        }
    }
    renamed
}

/// Whether the file at `path` can be opened for reading now.
pub(crate) fn is_readable_file(path: &Path) -> bool {
    std::fs::File::open(path).is_ok()
}

/// Whether `path` is a directory now.
pub(crate) fn is_directory(path: &Path) -> bool {
    std::fs::metadata(path).is_ok_and(|metadata| metadata.is_dir())
}

/// `path` made absolute, with `.` and `..` resolved by name. Links are not followed.
pub(crate) fn standardized(path: &Path) -> PathBuf {
    // Only an empty path, or a missing working directory, cannot be made absolute.
    let absolute = std::path::absolute(path).unwrap_or_else(|_| path.to_path_buf());
    let mut result = PathBuf::new();
    for component in absolute.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                result.pop();
            }
            other => result.push(other),
        }
    }
    result
}

/// `path` with every link resolved, or as it is when it does not exist.
pub(crate) fn resolving_links(path: &Path) -> PathBuf {
    trail_host::paths::canonicalize(path).unwrap_or_else(|error| {
        trail_android::log::DEVICE.debug(
            "Path links not resolved, using the path as it is",
            &[("error", trail_logging::LogValue::error(&error))],
        );
        path.to_path_buf()
    })
}

/// The folder of an AVD as its pointer declares it: the `path=` of `<avd_home>/<avd_name>.ini`,
/// else `<avd_home>/<avd_name>.avd`.
pub(crate) fn avd_installation_folder(avd_name: &str, avd_home: &Path) -> PathBuf {
    trail_android::emulator::avd::installation_folder(avd_name, avd_home, &|path| {
        std::fs::read_to_string(path)
            .inspect_err(|error| {
                trail_android::log::DEVICE.debug(
                    "AVD ini unreadable, using the default folder",
                    &[("error", trail_logging::LogValue::private(error))],
                );
            })
            .ok()
    })
}
