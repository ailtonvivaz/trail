use std::collections::HashMap;
use std::ffi::OsStr;
use std::path::{Component, Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::LogValue;

use crate::LOG;
use crate::guest_services::IosSimulatorGuestServices;
use crate::property_list::{PropertyList, read_property_list};
use crate::toolchain::{IosSimulatorSteppedOverXcode, IosSimulatorToolchain, IosSimulatorToolchainSelection};
use crate::toolchain_error::IosSimulatorToolchainError;
use crate::version::{IosSimulatorVersion, OperatingSystemVersion};
use crate::xcode_discovery::IosSimulatorXcodeDiscovery;

pub type FileExists = Arc<dyn Fn(&Path) -> bool + Send + Sync>;
pub type ReadPropertyList = Arc<dyn Fn(&Path) -> Option<PropertyList> + Send + Sync>;
pub type SelectDeveloperDirectory = Arc<dyn Fn() -> TrailResult<String> + Send + Sync>;

/// Resolves the Xcode Trail drives the simulator with: **the active one, and only the active
/// one**. `DEVELOPER_DIR` when it is set, otherwise whatever `xcode-select -p` reports.
///
/// Trail does not scan for installed Xcodes and take the highest: the active toolchain is a
/// statement the user already made, and every other Apple tool obeys it. Not scanning also avoids a
/// hole: Trail loads SimulatorKit out of whatever it resolves, so a *found* bundle claiming
/// `com.apple.dt.Xcode` and version 99 would have to be ruled out by location and code signature.
/// A bundle nobody selected is never looked at, so there is nothing to rule out.
///
/// Picking Xcode 26 does **not** bring the Xcode 26 guest back: CoreSimulator is global and is the
/// newest one the machine has ever had. Which input transport Trail uses is decided from the guest,
/// not from this version: see [`IosSimulatorGuestServices`].
#[derive(Clone)]
pub struct IosSimulatorToolchainResolver {
    pub environment: HashMap<String, String>,
    pub select_developer_directory: SelectDeveloperDirectory,
    pub file_exists: FileExists,
    pub read_property_list: ReadPropertyList,
    pub operating_system_version: OperatingSystemVersion,
    pub discovery: IosSimulatorXcodeDiscovery,
}

impl Default for IosSimulatorToolchainResolver {
    fn default() -> Self {
        Self {
            environment: std::env::vars_os()
                .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
                .collect(),
            select_developer_directory: Arc::new(|| run_tool("/usr/bin/xcode-select", ["-p"])),
            file_exists: Arc::new(Path::exists),
            read_property_list: Arc::new(read_property_list),
            operating_system_version: host_operating_system_version(),
            discovery: IosSimulatorXcodeDiscovery::default(),
        }
    }
}

enum Rejection {
    NotAnXcodeInstallation,
    VersionUnreadable,
    TooOld(String),
    SimulatorKitMissing,
}

impl IosSimulatorToolchainResolver {
    pub fn resolve(&self) -> Result<IosSimulatorToolchain, IosSimulatorToolchainError> {
        self.require_supported_host()?;
        let (directory, selection) = if let Some(directory) = self.developer_directory_override() {
            (directory, IosSimulatorToolchainSelection::DeveloperDir)
        } else if let Some(directory) = self.selected_developer_directory() {
            (directory, IosSimulatorToolchainSelection::XcodeSelect)
        } else {
            return Err(IosSimulatorToolchainError::DeveloperDirectoryUnavailable);
        };
        match self.inspect(&directory, selection) {
            Ok(toolchain) => Ok(self.matched_to_simulator(&toolchain).unwrap_or(toolchain)),
            Err(rejection) => Err(rejected(rejection, directory)),
        }
    }

    /// `CoreSimulator.framework` is one per Mac and comes from whichever Xcode ran its first launch
    /// last, not from the selected one, so the two can be generations apart. Measured: with Xcode
    /// 26.2 selected against a CoreSimulator 27 guest, the selected Xcode's frameworks cannot drive
    /// the simulator. Nothing the person can do about it is cheap: `xcode-select -s` needs `sudo`
    /// and changes the Mac for every tool, and installing the older package does nothing because
    /// PackageKit refuses to downgrade.
    ///
    /// So Trail fixes it for itself and says nothing: another Xcode inside this process costs the
    /// person nothing, touches no other tool, and leaves their `xcode-select` exactly as they left
    /// it. It only ever substitutes UPWARD, only when the active Xcode genuinely cannot drive the
    /// simulator, and never when the two already agree.
    ///
    /// Trail loads SimulatorKit out of whatever this returns, so a bundle nobody selected must be
    /// ruled in rather than merely found. [`IosSimulatorXcodeDiscovery`] takes only
    /// `/Applications`, only a bundle whose identifier is `com.apple.dt.Xcode`, and only one whose
    /// code signature chains to Apple; then the candidate still goes through the same `inspect` as
    /// a selected one.
    pub fn matched_to_simulator(&self, active: &IosSimulatorToolchain) -> Option<IosSimulatorToolchain> {
        let required = self.simulator_xcode_version()?;
        if active.version >= required {
            return None;
        }
        let Some(directory) = self.discovery.developer_directory(required, Some(&active.developer_directory)) else {
            LOG.debug(
                "The active Xcode cannot drive this Mac's simulator, and no installed Xcode matches it",
                &[("active", LogValue::private(&active.xcode_version)), ("required", LogValue::private(required))],
            );
            return None;
        };
        let matched = self.inspect(&directory, IosSimulatorToolchainSelection::MatchedSimulator).ok()?;
        LOG.notice(
            "Driving another Xcode than the selected one, in this process only: the simulator is newer",
            &[
                ("xcode", LogValue::private(&matched.xcode_version)),
                ("selected", LogValue::private(&active.xcode_version)),
                ("simulator", LogValue::private(required)),
            ],
        );
        Some(IosSimulatorToolchain {
            stepped_over: Some(IosSimulatorSteppedOverXcode {
                version: active.xcode_version.clone(),
                developer_directory: active.developer_directory.clone(),
            }),
            ..matched
        })
    }

    /// The Xcode generation the installed CoreSimulator came from, read from the framework.
    fn simulator_xcode_version(&self) -> Option<IosSimulatorVersion> {
        let info = (self.read_property_list)(Path::new(IosSimulatorGuestServices::CORE_SIMULATOR_INFO_PATH))?;
        IosSimulatorVersion::parse(info.get("DTPlatformVersion")?.as_string()?)
    }

    /// Fails with [`IosSimulatorToolchainError::MacOsTooOld`] on a host below the minimum.
    pub fn require_supported_host(&self) -> Result<(), IosSimulatorToolchainError> {
        let OperatingSystemVersion { major, minor, patch } = self.operating_system_version;
        if IosSimulatorVersion::new(major, minor) < IosSimulatorToolchain::MINIMUM_MAC_OS_VERSION {
            return Err(IosSimulatorToolchainError::MacOsTooOld { version: format!("{major}.{minor}.{patch}") });
        }
        Ok(())
    }

    /// Validates `xcodebuild -version` output (`Xcode 27.2\nBuild version 27B48`) against the
    /// minimum and returns the reported version.
    pub fn require_supported_xcode(
        xcodebuild_version_output: &str,
        developer_directory: &Path,
    ) -> Result<String, IosSimulatorToolchainError> {
        let mut words = xcodebuild_version_output.lines().find(|line| !line.is_empty()).unwrap_or("").split(' ');
        let reported = match (words.next(), words.find(|word| !word.is_empty())) {
            (Some("Xcode"), Some(reported)) => reported,
            _ => "",
        };
        let Some(version) = IosSimulatorVersion::parse(reported) else {
            return Err(IosSimulatorToolchainError::XcodeVersionUnreadable {
                developer_directory: developer_directory.to_owned(),
            });
        };
        if version < IosSimulatorToolchain::MINIMUM_XCODE_VERSION {
            return Err(IosSimulatorToolchainError::XcodeTooOld {
                version: reported.to_owned(),
                developer_directory: developer_directory.to_owned(),
            });
        }
        Ok(reported.to_owned())
    }

    fn inspect(
        &self,
        developer_directory: &Path,
        selection: IosSimulatorToolchainSelection,
    ) -> Result<IosSimulatorToolchain, Rejection> {
        // A selected directory can still name something that is not an Xcode (the Xcodes installer,
        // a stale path), so it has to carry Xcode's own `xcodebuild`.
        let contents = developer_directory
            .parent()
            .filter(|contents| {
                developer_directory.file_name() == Some(OsStr::new("Developer"))
                    && contents.file_name() == Some(OsStr::new("Contents"))
                    && (self.file_exists)(&developer_directory.join("usr/bin/xcodebuild"))
            })
            .ok_or(Rejection::NotAnXcodeInstallation)?;
        let plist = (self.read_property_list)(&contents.join("version.plist")).ok_or(Rejection::VersionUnreadable)?;
        let text = |key: &str| plist.get(key).and_then(plist::Value::as_string).map(str::to_owned);
        let reported = text("CFBundleShortVersionString").ok_or(Rejection::VersionUnreadable)?;
        let version = IosSimulatorVersion::parse(&reported).ok_or(Rejection::VersionUnreadable)?;
        if version < IosSimulatorToolchain::MINIMUM_XCODE_VERSION {
            return Err(Rejection::TooOld(reported));
        }
        let simulator_kit_path = IosSimulatorToolchain::SIMULATOR_KIT_RELATIVE_PATHS
            .iter()
            .map(|path| contents.join(path))
            .find(|path| (self.file_exists)(path))
            .ok_or(Rejection::SimulatorKitMissing)?;
        Ok(IosSimulatorToolchain {
            developer_directory: developer_directory.to_owned(),
            xcode_version: reported,
            xcode_build_version: text("ProductBuildVersion"),
            version,
            simulator_kit_path,
            selection,
            stepped_over: None,
        })
    }

    fn developer_directory_override(&self) -> Option<PathBuf> {
        let value = self.environment.get("DEVELOPER_DIR")?.trim();
        (!value.is_empty()).then(|| normalized(value))
    }

    fn selected_developer_directory(&self) -> Option<PathBuf> {
        match (self.select_developer_directory)() {
            Ok(raw) => {
                let raw = raw.trim();
                (!raw.is_empty()).then(|| normalized(raw))
            }
            Err(error) => {
                LOG.debug(
                    "xcode-select could not report the developer directory",
                    &[("cause", LogValue::error(&error))],
                );
                None
            }
        }
    }
}

/// Projects a turned-down candidate onto the typed error, naming the directory it came from.
fn rejected(rejection: Rejection, developer_directory: PathBuf) -> IosSimulatorToolchainError {
    match rejection {
        Rejection::NotAnXcodeInstallation => IosSimulatorToolchainError::NotAnXcodeInstallation { developer_directory },
        Rejection::VersionUnreadable => IosSimulatorToolchainError::XcodeVersionUnreadable { developer_directory },
        Rejection::TooOld(version) => IosSimulatorToolchainError::XcodeTooOld { version, developer_directory },
        Rejection::SimulatorKitMissing => IosSimulatorToolchainError::SimulatorKitMissing {
            path: developer_directory
                .parent()
                .unwrap_or(&developer_directory)
                .join(IosSimulatorToolchain::SIMULATOR_KIT_RELATIVE_PATHS[0]),
        },
    }
}

/// `DEVELOPER_DIR` accepts the bundle itself, exactly like `xcrun`.
fn normalized(path: &str) -> PathBuf {
    let expanded = match (path.strip_prefix('~'), std::env::home_dir()) {
        (Some(rest), Some(home)) if rest.is_empty() || rest.starts_with('/') => home.join(rest.trim_start_matches('/')),
        _ => PathBuf::from(path),
    };
    let mut standard = PathBuf::new();
    for component in expanded.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir => {
                standard.pop();
            }
            other => standard.push(other),
        }
    }
    if standard.extension() == Some(OsStr::new("app")) { standard.join("Contents/Developer") } else { standard }
}

fn host_operating_system_version() -> OperatingSystemVersion {
    read_property_list(Path::new("/System/Library/CoreServices/SystemVersion.plist"))
        .and_then(|plist| OperatingSystemVersion::parse(plist.get("ProductVersion")?.as_string()?))
        .unwrap_or(OperatingSystemVersion { major: 0, minor: 0, patch: 0 })
}

/// Runs a small host tool to its end, blocking, and returns what it printed.
pub(crate) fn run_tool<S: AsRef<OsStr>>(
    executable: &str,
    arguments: impl IntoIterator<Item = S>,
) -> TrailResult<String> {
    let failed = |status: String| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, format!("{executable} failed.")).detail("status", status)
    };
    let output = std::process::Command::new(executable)
        .args(arguments)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .map_err(|error| failed(error.to_string()))?;
    if !output.status.success() {
        return Err(failed(output.status.code().map_or_else(|| "signaled".to_owned(), |code| code.to_string())));
    }
    Ok(String::from_utf8_lossy(&output.stdout).into_owned())
}
