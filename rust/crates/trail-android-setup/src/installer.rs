//! Unpacks a downloaded SDK package into the SDK and swaps it in.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, UNIX_EPOCH};

use trail_android::command::{AndroidCommand, SubprocessRunner};
use trail_base::{OnDrop, run_to_completion};
use trail_logging::{Area, LogValue, Logger};

use crate::archive::{ArchiveExtractor, ExtractError, ZipExtractor};
use crate::commands::HostCommands;
use crate::files;
use crate::manifest::{AndroidRepositoryHost, WallClock, system_wall_clock};

static LOG: Logger = Logger::new(Area::Android, "setup.install");

/// Why installing an SDK package failed. `failure_class_name` is the raw name of the shared
/// `PlatformSetupFailureClass` the caller maps to (tool, disk, integrity, unknown); the detail is
/// for the debug log only.
#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum AndroidPackageInstallError {
    #[error("tool: {detail}")]
    Tool { detail: String },
    #[error("disk: {detail}")]
    Disk { detail: String },
    #[error("integrity: {reason}")]
    Integrity { reason: String },
    #[error("unknown: {detail}")]
    Unknown { detail: String },
    /// The caller stopped waiting; only the install's own task ever sees this.
    #[error("cancelled")]
    Cancelled,
}

impl AndroidPackageInstallError {
    pub fn failure_class_name(&self) -> &'static str {
        match self {
            Self::Tool { .. } => "tool",
            Self::Disk { .. } => "disk",
            Self::Integrity { .. } => "integrity",
            Self::Unknown { .. } | Self::Cancelled => "unknown",
        }
    }

    fn from_io(error: &std::io::Error) -> Self {
        if files::is_out_of_space(error) {
            Self::Disk { detail: "no space left on device".to_owned() }
        } else {
            Self::Unknown { detail: error.kind().to_string() }
        }
    }

    fn integrity(reason: &str) -> Self {
        Self::Integrity { reason: reason.to_owned() }
    }
}

/// A parsed `source.properties` (`key=value` per line, `#` comments).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AndroidSourceProperties {
    pub values: BTreeMap<String, String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidSourceDependency {
    pub path: String,
    pub revision: Option<String>,
}

impl AndroidSourceProperties {
    pub fn parse(text: &str) -> Self {
        let values = text
            .split(['\n', '\r'])
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.starts_with('#'))
            .filter_map(|line| line.split_once('='))
            .map(|(key, value)| (key.trim().to_owned(), value.trim().to_owned()))
            .filter(|(key, _)| !key.is_empty())
            .collect();
        Self { values }
    }

    pub fn read(path: &Path) -> std::io::Result<Self> {
        Ok(Self::parse(&std::fs::read_to_string(path)?))
    }

    pub fn revision(&self) -> Option<&str> {
        self.values.get("Pkg.Revision").map(String::as_str)
    }

    /// `Pkg.Dependencies=emulator#35.4.9` (comma separated when several).
    pub fn dependencies(&self) -> Vec<AndroidSourceDependency> {
        let Some(raw) = self.values.get("Pkg.Dependencies") else { return Vec::new() };
        raw.split(',')
            .filter_map(|entry| {
                let mut parts = entry.trim().splitn(2, '#').filter(|part| !part.is_empty());
                let path = parts.next()?.to_owned();
                Some(AndroidSourceDependency { path, revision: parts.next().map(str::to_owned) })
            })
            .collect()
    }
}

/// Extracts a downloaded SDK package zip into `<sdk>/<path>` and swaps it in atomically.
///
/// The zip is extracted into `<sdk>/.temp/x-<package>/`, so the SDK is untouched until the
/// extracted folder is validated. The zip and the extraction folder are deleted on every outcome:
/// the downloader keeps partials, the installer does not.
///
/// The work runs in a task of its own. Dropping the future of `install` asks it to stop: it gives
/// up at the next file, cleans up, and the SDK stays as it was.
#[derive(Clone)]
pub struct AndroidPackageInstaller {
    extractor: Arc<dyn ArchiveExtractor>,
    commands: Arc<dyn HostCommands>,
    host: AndroidRepositoryHost,
    now: WallClock,
}

impl Default for AndroidPackageInstaller {
    fn default() -> Self {
        Self::new(Arc::new(ZipExtractor), Arc::new(SubprocessRunner), AndroidRepositoryHost::current())
    }
}

const HOST_TOOL_TIMEOUT: Duration = Duration::from_secs(120);

impl AndroidPackageInstaller {
    pub fn new(
        extractor: Arc<dyn ArchiveExtractor>,
        commands: Arc<dyn HostCommands>,
        host: AndroidRepositoryHost,
    ) -> Self {
        Self { extractor, commands, host, now: system_wall_clock() }
    }

    /// `platform-tools` -> `platform-tools`; `system-images;android-36;google_apis;arm64-v8a` ->
    /// `system-images/android-36/google_apis/arm64-v8a`.
    pub fn destination(package: &str, sdk_root: &Path) -> Result<PathBuf, AndroidPackageInstallError> {
        let components: Vec<&str> = package.split(';').collect();
        let unsafe_component =
            |part: &&str| part.is_empty() || *part == "." || *part == ".." || part.contains(std::path::is_separator);
        if components.iter().any(unsafe_component) {
            return Err(AndroidPackageInstallError::integrity("package path"));
        }
        Ok(components.into_iter().fold(sdk_root.to_path_buf(), |path, part| path.join(part)))
    }

    /// Returns the installed folder.
    pub async fn install(
        &self,
        zip: &Path,
        package: &str,
        sdk_root: &Path,
    ) -> Result<PathBuf, AndroidPackageInstallError> {
        let cancelled = Arc::new(AtomicBool::new(false));
        let flag = cancelled.clone();
        let stop = OnDrop::new(move || flag.store(true, Ordering::SeqCst));
        let installer = self.clone();
        let (zip, package, sdk_root) = (zip.to_path_buf(), package.to_owned(), sdk_root.to_path_buf());
        let result =
            run_to_completion(async move { installer.perform(&zip, &package, &sdk_root, cancelled).await }).await;
        stop.disarm();
        result
    }

    async fn perform(
        &self,
        zip: &Path,
        package: &str,
        sdk_root: &Path,
        cancelled: Arc<AtomicBool>,
    ) -> Result<PathBuf, AndroidPackageInstallError> {
        let destination = Self::destination(package, sdk_root)?;
        let sanitized = sanitize(package);
        let temp_root = sdk_root.join(".temp");
        let extraction = temp_root.join(format!("x-{sanitized}"));
        let _cleanup = OnDrop::new(|| {
            remove(zip, &LOG, "zip");
            remove(&extraction, &LOG, "extraction");
        });
        let check = || match cancelled.load(Ordering::SeqCst) {
            true => Err(AndroidPackageInstallError::Cancelled),
            false => Ok(()),
        };

        let cleared = match std::fs::remove_dir_all(&extraction) {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error),
            _ => std::fs::create_dir_all(&extraction),
        };
        cleared.map_err(|error| {
            LOG.debug(
                "Extraction directory could not be prepared",
                &[("path", LogValue::private(extraction.display())), ("error", LogValue::error(&error))],
            );
            AndroidPackageInstallError::from_io(&error)
        })?;

        self.extract(zip, &extraction, cancelled.clone()).await?;
        check()?;

        let package_folder = locate_top_folder(&extraction)?;
        if !package_folder.join("source.properties").exists() {
            LOG.debug("Extracted package has no source.properties", &[("package", LogValue::private(package))]);
            return Err(AndroidPackageInstallError::integrity("source.properties"));
        }

        for file in apple_double_files(&package_folder) {
            remove(&file, &LOG, "AppleDouble");
        }
        self.remove_quarantine(&package_folder).await;
        check()?;

        self.swap(&package_folder, &destination, &sanitized, &temp_root)?;

        if package == "emulator" {
            self.verify_codesign(&destination.join("emulator")).await;
        }
        Ok(destination)
    }

    async fn extract(
        &self,
        zip: &Path,
        directory: &Path,
        cancelled: Arc<AtomicBool>,
    ) -> Result<(), AndroidPackageInstallError> {
        let extractor = self.extractor.clone();
        let (zip, directory) = (zip.to_path_buf(), directory.to_path_buf());
        let result = tokio::task::spawn_blocking(move || extractor.extract(&zip, &directory, &cancelled)).await;
        let error = match result {
            Ok(Ok(())) => return Ok(()),
            Ok(Err(error)) => error,
            Err(error) => ExtractError::Failed(error.to_string()),
        };
        LOG.debug("Package extraction failed", &[("error", LogValue::private(&error))]);
        Err(match error {
            ExtractError::Disk => AndroidPackageInstallError::Disk { detail: "no space left on device".to_owned() },
            ExtractError::Cancelled => AndroidPackageInstallError::Cancelled,
            ExtractError::Failed(detail) => AndroidPackageInstallError::Tool { detail },
        })
    }

    /// macOS marks downloaded files and asks the user before running them; other hosts have no such
    /// mark.
    async fn remove_quarantine(&self, folder: &Path) {
        if !self.host.is_macos() {
            return;
        }
        let folder = folder.to_string_lossy().into_owned();
        let command = AndroidCommand::new("/usr/bin/xattr", ["-dr", "com.apple.quarantine", folder.as_str()]);
        match self.commands.execute(command, HOST_TOOL_TIMEOUT).await {
            Ok(result) if result.termination.succeeded() => {}
            Ok(result) => LOG.debug(
                "xattr quarantine removal reported failure",
                &[("termination", LogValue::private(format!("{:?}", result.termination)))],
            ),
            Err(error) => LOG.debug("xattr quarantine removal could not run", &[("error", LogValue::error(&error))]),
        }
    }

    async fn verify_codesign(&self, binary: &Path) {
        if !self.host.is_macos() {
            return;
        }
        let binary = binary.to_string_lossy().into_owned();
        let command = AndroidCommand::new("/usr/bin/codesign", ["--verify", "--deep", "--strict", binary.as_str()]);
        match self.commands.execute(command, HOST_TOOL_TIMEOUT).await {
            Ok(result) => LOG.debug(
                "Emulator codesign verification",
                &[
                    ("passed", LogValue::public(result.termination.succeeded())),
                    ("stderr", LogValue::private(&result.standard_error)),
                ],
            ),
            Err(error) => {
                LOG.debug("Emulator codesign verification could not run", &[("error", LogValue::error(&error))]);
            }
        }
    }

    /// Moves the previous install aside, renames the new folder in, then deletes the old one. If
    /// the rename fails, the old install is moved back.
    fn swap(
        &self,
        new: &Path,
        destination: &Path,
        sanitized: &str,
        temp_root: &Path,
    ) -> Result<(), AndroidPackageInstallError> {
        let move_aside = || -> std::io::Result<Option<PathBuf>> {
            if let Some(parent) = destination.parent() {
                std::fs::create_dir_all(parent)?;
            }
            if !destination.exists() {
                return Ok(None);
            }
            let stamp = (self.now)().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
            let aside = temp_root.join(format!("old-{sanitized}-{stamp}"));
            std::fs::rename(destination, &aside)?;
            Ok(Some(aside))
        };
        let old = move_aside().map_err(|error| {
            LOG.debug(
                "Previous install could not be moved aside",
                &[("path", LogValue::private(destination.display())), ("error", LogValue::error(&error))],
            );
            AndroidPackageInstallError::from_io(&error)
        })?;
        if let Err(error) = std::fs::rename(new, destination) {
            LOG.debug(
                "New install could not be moved into place",
                &[("path", LogValue::private(destination.display())), ("error", LogValue::error(&error))],
            );
            if let Some(old) = &old
                && let Err(restore) = std::fs::rename(old, destination)
            {
                LOG.debug(
                    "Previous install could not be restored",
                    &[("path", LogValue::private(old.display())), ("error", LogValue::error(&restore))],
                );
            }
            return Err(AndroidPackageInstallError::from_io(&error));
        }
        if let Some(old) = old {
            remove(&old, &LOG, "old install");
        }
        Ok(())
    }
}

fn remove(path: &Path, log: &Logger, reason: &'static str) {
    files::remove_logged(path, log, "Cleanup failed", reason);
}

/// A package path as a file name.
pub(crate) fn sanitize(package: &str) -> String {
    package.chars().map(|c| if c.is_alphanumeric() || ".-_".contains(c) { c } else { '_' }).collect()
}

/// The zip has exactly one top-level folder (`platform-tools/`, `emulator/`, `arm64-v8a/`).
fn locate_top_folder(extraction: &Path) -> Result<PathBuf, AndroidPackageInstallError> {
    let listed = std::fs::read_dir(extraction).and_then(Iterator::collect::<std::io::Result<Vec<_>>>);
    let entries = listed.map_err(|error| {
        LOG.debug("Extraction directory could not be listed", &[("error", LogValue::error(&error))]);
        AndroidPackageInstallError::from_io(&error)
    })?;
    let folders: Vec<PathBuf> = entries
        .into_iter()
        .filter(|entry| {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with("._") || name == "__MACOSX" || name == ".DS_Store" {
                return false;
            }
            entry
                .file_type()
                .inspect_err(|error| {
                    LOG.debug("Extracted entry type unreadable", &[("error", LogValue::error(error))]);
                })
                .is_ok_and(|kind| kind.is_dir())
        })
        .map(|entry| entry.path())
        .collect();
    match folders.as_slice() {
        [folder] => Ok(folder.clone()),
        _ => {
            LOG.debug("Extracted package has no single top folder", &[("count", LogValue::public(folders.len()))]);
            Err(AndroidPackageInstallError::integrity("top folder"))
        }
    }
}

/// The `._*` AppleDouble files under `directory`, links not followed.
fn apple_double_files(directory: &Path) -> Vec<PathBuf> {
    let entries = match std::fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) => {
            LOG.debug("Extracted folder not listed", &[("error", LogValue::error(&error))]);
            return Vec::new();
        }
    };
    let mut found = Vec::new();
    for entry in entries.flatten() {
        if entry.file_name().to_string_lossy().starts_with("._") {
            found.push(entry.path());
        } else if entry.file_type().is_ok_and(|kind| kind.is_dir()) {
            found.extend(apple_double_files(&entry.path()));
        }
    }
    found
}
