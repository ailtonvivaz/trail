//! Which files of a container may be App Data.

use std::os::macos::fs::MetadataExt as _;
use std::path::{Path, PathBuf};

use trail_base::TrailResult;
use trail_logging::LogValue;

use super::{IosSimulatorAppDataReader, IosSimulatorSqliteReader, LOG};

const MAXIMUM_WALK_DEPTH: usize = 5;
const MAXIMUM_WALK_ENTRIES: usize = 20_000;
const SKIPPED_DIRECTORIES: [&str; 4] = ["WebKit", "Cookies", "Saved Application State", "SplashBoard"];
const SKIPPED_FILES: [&str; 1] = ["Cache.db"];
/// The file flag that hides an item from a listing.
const UF_HIDDEN: u32 = 0x8000;

#[derive(Default)]
pub(super) struct ContainerScan {
    pub(super) sqlite_files: Vec<String>,
    pub(super) mmkv_directories: Vec<String>,
    visited_entries: usize,
}

/// The names and paths of the items of `directory` that are not hidden, by name.
pub(super) fn visible_entries(directory: &Path) -> std::io::Result<Vec<(String, PathBuf)>> {
    let mut entries = Vec::new();
    for entry in std::fs::read_dir(directory)? {
        let entry = entry?;
        let name = entry.file_name().to_string_lossy().into_owned();
        let hidden = name.starts_with('.')
            || match entry.path().symlink_metadata() {
                Ok(metadata) => metadata.st_flags() & UF_HIDDEN != 0,
                Err(error) => {
                    LOG.debug(
                        "Could not read the flags of an App Data entry",
                        &[("name", LogValue::private(&name)), ("cause", LogValue::error(&error))],
                    );
                    false
                }
            };
        if !hidden {
            entries.push((name, entry.path()));
        }
    }
    entries.sort();
    Ok(entries)
}

impl IosSimulatorAppDataReader {
    /// Walks without following links, bounded in depth and number of entries.
    pub(super) fn walk(&self, relative: &str, depth: usize, scan: &mut ContainerScan) -> TrailResult<()> {
        if depth > MAXIMUM_WALK_DEPTH || scan.visited_entries >= MAXIMUM_WALK_ENTRIES {
            return Ok(());
        }
        let entries = match visible_entries(&self.source_path(relative)) {
            Ok(entries) => entries,
            Err(error) => {
                LOG.debug(
                    "Could not scan an App Data directory",
                    &[("directory", LogValue::private(relative)), ("cause", LogValue::error(&error))],
                );
                return Ok(());
            }
        };
        for (name, path) in entries {
            self.check_cancelled()?;
            if scan.visited_entries >= MAXIMUM_WALK_ENTRIES {
                return Ok(());
            }
            scan.visited_entries += 1;
            let relative_path = format!("{relative}/{name}");
            let kind = match path.symlink_metadata() {
                Ok(metadata) => metadata.file_type(),
                Err(error) => {
                    LOG.debug(
                        "Could not inspect an App Data entry",
                        &[("entry", LogValue::private(&relative_path)), ("cause", LogValue::error(&error))],
                    );
                    continue;
                }
            };
            if kind.is_dir() {
                if SKIPPED_DIRECTORIES.contains(&name.as_str())
                    || name.starts_with("com.apple.")
                    || name == "RCTAsyncLocalStorage_V1"
                {
                    continue;
                }
                if name == "mmkv" {
                    scan.mmkv_directories.push(relative_path);
                } else {
                    self.walk(&relative_path, depth + 1, scan)?;
                }
            } else if kind.is_file()
                && !SKIPPED_FILES.contains(&name.as_str())
                && !["-wal", "-shm", "-journal"].iter().any(|suffix| name.ends_with(suffix))
                && IosSimulatorSqliteReader::is_sqlite_file(&path)
            {
                scan.sqlite_files.push(relative_path);
            }
        }
        Ok(())
    }
}
