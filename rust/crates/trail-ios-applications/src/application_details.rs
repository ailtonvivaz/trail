//! One installed app read on demand, its export, and its data container.

use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::sync::LazyLock;
use std::time::SystemTime;

use plist::{Dictionary, Value};
use regex::Regex;
use trail_application::{ApplicationBuildType, ApplicationDetails, ApplicationExportDestination, InstalledApplication};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_host::paths::{resolving_symlinks, standardized};
use trail_ios_profile::SimulatorAppEntitlements;
use trail_ios_toolchain::{LOG, SimulatorCommand};
use trail_logging::LogValue;

use crate::application_provider::{INSTALL_TIMEOUT, IosSimulatorApplicationProvider, blocking, installed_application};
use crate::property_list::{parse_dictionary, string, strings};

static CONTAINER_UUID: LazyLock<Option<Regex>> =
    LazyLock::new(|| Regex::new("^[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}$").ok());

const DATA_ROOTS: [&str; 4] = ["Documents", "Library", "tmp", "SystemData"];
const CONTAINER_METADATA: &str = ".com.apple.mobile_container_manager.metadata.plist";

impl IosSimulatorApplicationProvider {
    async fn application_record(&self, application_id: &str) -> TrailResult<Option<Dictionary>> {
        let mut records = self.installed_application_records().await?;
        Ok(records.remove(application_id).and_then(Value::into_dictionary))
    }

    /// Quits the app and empties its data container; the app stays installed and closed.
    pub async fn clear_application_data(&self, application_id: &str) -> TrailResult<()> {
        self.terminate_application(application_id).await?;
        let container = self.data_container(application_id).await?;
        let device = self.device_set.join(self.udid());
        blocking(move || clear_data_container(&container, &device)).await
    }

    pub async fn application_details(
        &self,
        application_id: &str,
        include_data_size: bool,
    ) -> TrailResult<ApplicationDetails> {
        let Some(info) = self.application_record(application_id).await? else {
            return Err(not_installed(application_id));
        };
        let application = installed_application(application_id, &info)?;
        let bundle = string(&info, "Path").map(PathBuf::from);
        // A system app's data lives in the shared system containers, never offered.
        let mut data_container = None;
        if !application.is_system {
            match self.data_container(application_id).await {
                Ok(container) => data_container = Some(container),
                Err(error) => LOG.debug(
                    "No data container",
                    &[("app", LogValue::hash(application_id)), ("error", LogValue::error(&error))],
                ),
            }
        }
        blocking(move || Ok(read_details(application, bundle.as_deref(), data_container.as_deref(), include_data_size)))
            .await
    }

    /// Copies the installed `.app` into `directory` (never over an existing file).
    pub async fn export_application(&self, application_id: &str, directory: &Path) -> TrailResult<Vec<PathBuf>> {
        let info = self.application_record(application_id).await?;
        let Some((info, source)) = info.as_ref().and_then(|info| Some((info, PathBuf::from(string(info, "Path")?))))
        else {
            return Err(not_installed(application_id));
        };
        if string(info, "ApplicationType") != Some("User") {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "System applications cannot be exported.")
                .detail("applicationId", application_id));
        }
        let destination = directory.join(source.file_name().unwrap_or_default());
        ApplicationExportDestination::prepare(directory, std::slice::from_ref(&destination))?;
        let command =
            SimulatorCommand::new("/usr/bin/ditto", [source.display().to_string(), destination.display().to_string()])
                .output_limit_bytes(64 * 1_024);
        let result = self.command_executor.run(command, INSTALL_TIMEOUT).await?;
        if !result.termination.succeeded() {
            // A half-copied bundle would block every retry into the same folder.
            if destination.exists()
                && let Err(error) = remove_item(&destination)
            {
                LOG.debug(
                    "Partial export left",
                    &[("path", LogValue::private(destination.display())), ("error", LogValue::error(&error))],
                );
            }
            return Err(TrailError::new(TrailErrorCode::Internal, "The application could not be copied.")
                .detail("operation", "export")
                .detail("nativeError", result.standard_error.chars().take(4_096).collect::<String>()));
        }
        Ok(vec![destination])
    }

    async fn data_container(&self, application_id: &str) -> TrailResult<PathBuf> {
        let result = self.simctl(&["get_app_container", self.udid(), application_id, "data"]).await?;
        let path = result.standard_output.trim();
        // Without the trailing separator a folder path may carry.
        Ok(Path::new(path).components().collect())
    }
}

fn not_installed(application_id: &str) -> TrailError {
    TrailError::new(TrailErrorCode::ApplicationNotInstalled, "The application is not installed.")
        .detail("applicationId", application_id)
}

fn read_details(
    application: InstalledApplication,
    bundle: Option<&Path>,
    data_container: Option<&Path>,
    include_data_size: bool,
) -> ApplicationDetails {
    let plist = bundle.and_then(|bundle| match fs::read(bundle.join("Info.plist")) {
        Ok(data) => parse_dictionary(&data),
        Err(error) => {
            LOG.debug("App Info.plist unreadable", &[("error", LogValue::error(&error))]);
            None
        }
    });
    let plist = plist.unwrap_or_default();
    let entitlements = bundle.map_or_else(SimulatorAppEntitlements::unknown, SimulatorAppEntitlements::read);
    // The data container survives updates (the bundle moves to a new folder on each one), but it
    // is made at the first launch: the install is the earlier of the two.
    let bundle_created = bundle.and_then(creation_date);
    let installed_at = [data_container.and_then(creation_date), bundle_created].into_iter().flatten().min();
    let mut details = ApplicationDetails::new(application);
    details.installed_at = installed_at;
    details.updated_at = bundle_created;
    fill_build_metadata(&mut details, &plist);
    details.build_type = entitlements
        .debuggable
        .map(|debuggable| if debuggable { ApplicationBuildType::Debug } else { ApplicationBuildType::Release });
    details.link_domains = entitlements.link_domains;
    details.bundle_size_bytes = bundle.map(directory_size);
    details.data_size_bytes = data_container.filter(|_| include_data_size).map(directory_size);
    details.data_container_path = data_container.map(|container| container.display().to_string());
    details.normalized()
}

/// Only fields declared by the build. Both installed apps and uninstalled
/// simulator builds use the same version and URL scheme interpretation.
pub(super) fn fill_build_metadata(details: &mut ApplicationDetails, plist: &Dictionary) {
    details.minimum_os_version = string(plist, "MinimumOSVersion").map(str::to_owned);
    details.target_sdk_version = string(plist, "DTPlatformVersion").map(str::to_owned);
    details.xcode_version = string(plist, "DTXcode").and_then(xcode_version);
    details.xcode_build = string(plist, "DTXcodeBuild").map(str::to_owned);
    details.url_schemes = url_schemes(plist);
}

/// `DTXcode` packs the version in four digits, "2620" for 26.2 and "1501" for 15.0.1.
pub(crate) fn xcode_version(dtxcode: &str) -> Option<String> {
    let digits = dtxcode.trim_matches(|c: char| c.is_whitespace() && c != '\n' && c != '\r');
    if digits.len() != 4 || !digits.is_ascii() {
        return None;
    }
    let number = |range: std::ops::Range<usize>| digits.get(range)?.parse::<i32>().ok();
    let (major, minor, patch) = (number(0..2)?, number(2..3)?, number(3..4)?);
    Some(if patch == 0 { format!("{major}.{minor}") } else { format!("{major}.{minor}.{patch}") })
}

/// `CFBundleURLSchemes` of every `CFBundleURLTypes` entry, without web schemes.
pub(crate) fn url_schemes(info: &Dictionary) -> Vec<String> {
    let types: Option<Vec<&Dictionary>> = info
        .get("CFBundleURLTypes")
        .and_then(Value::as_array)
        .and_then(|types| types.iter().map(Value::as_dictionary).collect());
    let mut schemes: Vec<String> = Vec::new();
    for entry in types.unwrap_or_default() {
        for scheme in strings(entry, "CFBundleURLSchemes").unwrap_or_default() {
            let web = ["http", "https"].contains(&scheme.to_lowercase().as_str());
            if !web && !schemes.iter().any(|known| known == scheme) {
                schemes.push(scheme.to_owned());
            }
        }
    }
    schemes
}

fn creation_date(path: &Path) -> Option<SystemTime> {
    match fs::symlink_metadata(path).and_then(|metadata| metadata.created()) {
        Ok(created) => Some(created),
        Err(error) => {
            LOG.debug(
                "No creation date",
                &[("path", LogValue::private(path.display())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

/// Allocated size of every regular file under `root`; what cannot be read is left out and logged.
pub(crate) fn directory_size(root: &Path) -> i64 {
    let skipped = |path: &Path, error: &io::Error| {
        LOG.debug(
            "Size walk skipped a folder",
            &[("path", LogValue::private(path.display())), ("error", LogValue::error(error))],
        );
    };
    let mut total: i64 = 0;
    let mut unreadable: usize = 0;
    let mut pending = vec![root.to_path_buf()];
    while let Some(folder) = pending.pop() {
        let entries = match fs::read_dir(&folder) {
            Ok(entries) => entries,
            Err(error) => {
                skipped(&folder, &error);
                continue;
            }
        };
        for entry in entries {
            // `DirEntry::metadata` does not follow links.
            match entry.and_then(|entry| Ok((entry.path(), entry.metadata()?))) {
                Ok((path, metadata)) if metadata.is_dir() => pending.push(path),
                Ok((_, metadata)) if metadata.is_file() => {
                    total += i64::try_from(metadata.blocks()).unwrap_or(0) * 512;
                }
                Ok(_) => {}
                Err(_) => unreadable += 1,
            }
        }
    }
    if unreadable > 0 {
        // One line for the walk, not one per file: the size leaves those files out.
        LOG.debug(
            "Size walk skipped unreadable files",
            &[("path", LogValue::private(root.display())), ("count", LogValue::public(unreadable))],
        );
    }
    total
}

/// Removes a file, a link (not what it points to) or a folder with its contents.
fn remove_item(path: &Path) -> io::Result<()> {
    if fs::symlink_metadata(path)?.is_dir() { fs::remove_dir_all(path) } else { fs::remove_file(path) }
}

/// Empties a data container, only when it is one of `device`'s own.
pub(crate) fn clear_data_container(supplied: &Path, device: &Path) -> TrailResult<()> {
    let forbidden = |message: &str| TrailError::new(TrailErrorCode::Forbidden, message);
    let io_failure = |error: io::Error| TrailError::new(TrailErrorCode::Internal, error.to_string());
    let standardized_path = standardized(supplied);
    let container = standardized(&resolving_symlinks(&standardized_path));
    let expected_root = standardized(&resolving_symlinks(&device.join("data/Containers/Data/Application")));
    let leaf = container.file_name().and_then(|leaf| leaf.to_str()).unwrap_or_default();
    let is_container = standardized_path == container
        && container.parent() == Some(expected_root.as_path())
        && CONTAINER_UUID.as_ref().is_some_and(|uuid| uuid.is_match(leaf));
    if !is_container {
        return Err(forbidden("The Simulator data container failed its device-bound safety check."));
    }

    for entry in fs::read_dir(&container).map_err(io_failure)? {
        let entry = entry.map_err(io_failure)?;
        let path = entry.path();
        let name = entry.file_name();
        if name == CONTAINER_METADATA {
            continue;
        }
        if !DATA_ROOTS.iter().any(|root| name == *root) {
            remove_item(&path).map_err(io_failure)?;
            continue;
        }
        if !path.exists() {
            fs::create_dir(&path).map_err(io_failure)?;
        }
        if !fs::symlink_metadata(&path).map_err(io_failure)?.is_dir() {
            return Err(forbidden("A preserved Simulator data root failed its directory safety check."));
        }
        for child in fs::read_dir(&path).map_err(io_failure)? {
            remove_item(&child.map_err(io_failure)?.path()).map_err(io_failure)?;
        }
    }
    for root in DATA_ROOTS {
        let path = container.join(root);
        if !path.exists() {
            fs::create_dir(&path).map_err(io_failure)?;
        }
    }
    Ok(())
}
