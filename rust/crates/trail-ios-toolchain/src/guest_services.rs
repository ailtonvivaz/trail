use std::path::{Path, PathBuf};
use std::sync::Arc;

use trail_logging::LogValue;

use crate::LOG;
use crate::property_list::read_property_list;
use crate::toolchain::IosSimulatorToolchain;
use crate::toolchain_resolver::{FileExists, ReadPropertyList};
use crate::version::IosSimulatorVersion;

/// A guest service Trail depends on, by the name of its executable.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorGuestService {
    /// Touch, keys and buttons.
    Digitizer,
    /// The device pasteboard behind `devicectl device pasteboard`.
    Pasteboard,
}

impl IosSimulatorGuestService {
    pub const ALL: [Self; 2] = [Self::Digitizer, Self::Pasteboard];

    pub const fn executable_name(self) -> &'static str {
        match self {
            Self::Digitizer => "dtuhidd",
            Self::Pasteboard => "dtpasteboardd",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorGuestServiceAvailability {
    Available,
    /// This CoreSimulator does not ship the service at all: an Xcode 26-only host.
    Missing,
    /// The service is on disk under a CoreSimulator that predates the one that drives it.
    CoreSimulatorTooOld,
}

/// Which CoreDevice services the host's CoreSimulator puts inside the simulator guest.
///
/// This is the one observed fact several decisions hang on. It does not ask which Xcode is
/// selected: `CoreSimulator.framework` is global and comes from the newest Xcode the machine has
/// ever had, so selecting Xcode 26 on a machine that also has 27 does **not** take the `dt*` family
/// away. Measured: Xcode 26.2's payload puts only `CoreSimulatorBridge` in the guest, while the
/// whole `dt*` family (`dtuhidd`, `dtpasteboardd`, …) is Xcode 27's.
#[derive(Clone)]
pub struct IosSimulatorGuestServices {
    pub file_exists: FileExists,
    pub read_property_list: ReadPropertyList,
}

impl Default for IosSimulatorGuestServices {
    fn default() -> Self {
        Self { file_exists: Arc::new(Path::exists), read_property_list: Arc::new(read_property_list) }
    }
}

impl IosSimulatorGuestServices {
    pub const GUEST_EXECUTABLE_DIRECTORY: &'static str =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Platforms/iphoneos/usr/libexec";
    pub const CORE_SIMULATOR_INFO_PATH: &'static str =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/Info.plist";
    pub const MINIMUM_CORE_SIMULATOR_VERSION: IosSimulatorVersion = IosSimulatorVersion::new(1155, 4);

    pub fn path_of(service: IosSimulatorGuestService) -> PathBuf {
        Path::new(Self::GUEST_EXECUTABLE_DIRECTORY).join(service.executable_name())
    }

    /// The host CoreSimulator's version as it reports it, e.g. `1174.20`.
    pub fn core_simulator_version_text(&self) -> Option<String> {
        let info = (self.read_property_list)(Path::new(Self::CORE_SIMULATOR_INFO_PATH))?;
        Some(info.get("CFBundleShortVersionString")?.as_string()?.to_owned())
    }

    /// Whether this CoreSimulator puts CoreDevice services in the guest at all.
    ///
    /// The `dt*` family travels together: Xcode 27 installs all of it and Xcode 26 none of it, so
    /// any one of them answers for the rest. Everything Trail drives through CoreDevice (the hinge,
    /// motion, per-panel touchscreens, display info) needs this.
    pub fn has_core_device_services(&self) -> bool {
        IosSimulatorGuestService::ALL
            .into_iter()
            .any(|service| self.availability(service) == IosSimulatorGuestServiceAvailability::Available)
    }

    pub fn availability(&self, service: IosSimulatorGuestService) -> IosSimulatorGuestServiceAvailability {
        if !(self.file_exists)(&Self::path_of(service)) {
            return IosSimulatorGuestServiceAvailability::Missing;
        }
        let text = self.core_simulator_version_text();
        let version = text.as_deref().and_then(IosSimulatorVersion::parse);
        if version.is_none_or(|version| version < Self::MINIMUM_CORE_SIMULATOR_VERSION) {
            // The two facts disagree, which is worth saying out loud rather than trusting the file
            // alone.
            LOG.debug(
                "A guest service is installed under a CoreSimulator too old for it",
                &[
                    ("service", LogValue::public(service.executable_name())),
                    ("coreSimulator", LogValue::private(text.as_deref().unwrap_or("unknown"))),
                ],
            );
            return IosSimulatorGuestServiceAvailability::CoreSimulatorTooOld;
        }
        IosSimulatorGuestServiceAvailability::Available
    }
}

/// The installed simulator payload is older than the Xcode Trail is driving.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorPayloadSkew {
    /// The Xcode generation the payload came from, e.g. `26.2`.
    pub installed_version: String,
    /// The active Xcode, e.g. `27.2`.
    pub active_xcode_version: String,
    /// What the user can run to put the active Xcode's payload back.
    pub repair_command: String,
}

/// Who owns the global CoreSimulator, and whether it is in step with the active Xcode.
///
/// `CoreSimulator.framework` lives in `/Library`, not inside any Xcode, and is installed by the
/// `XcodeSystemResources` package. Every Xcode carries its own copy of that package, so which Xcode
/// ran its first launch last decides the simulator every tool on the machine gets.
///
/// **The installed version is read from the framework, never from the package receipt.** PackageKit
/// does not downgrade a component, so running an older Xcode's package finishes successfully, writes
/// its receipt, and installs nothing. The framework's own `Info.plist` carries `DTPlatformVersion`,
/// the Xcode generation it came from, and that is the fact.
///
/// Because PackageKit refuses to go backwards, the repair command only works in the direction that
/// installs something NEWER. Trail reports the skew and hands over the exact command. It never
/// repairs on its own: the cure needs `sudo`, writes to `/Library`, and changes the simulator for
/// every tool on the machine.
#[derive(Clone)]
pub struct IosSimulatorSystemResources {
    pub read_installed_version: Arc<dyn Fn() -> Option<String> + Send + Sync>,
}

impl Default for IosSimulatorSystemResources {
    fn default() -> Self {
        Self { read_installed_version: Arc::new(installed_version) }
    }
}

impl IosSimulatorSystemResources {
    /// Where each Xcode keeps its own copy, relative to `<Xcode>/Contents`.
    pub const PACKAGE_RELATIVE_PATH: &'static str = "Resources/Packages/XcodeSystemResources.pkg";

    /// `None` when the payload matches or is newer, or when the framework cannot be read at all: an
    /// unreadable framework is not evidence of skew.
    pub fn skew(&self, toolchain: &IosSimulatorToolchain) -> Option<IosSimulatorPayloadSkew> {
        let reported = (self.read_installed_version)();
        let installed = reported.as_deref().and_then(IosSimulatorVersion::parse);
        let (Some(reported), Some(installed)) = (reported, installed) else {
            LOG.debug("CoreSimulator did not report the Xcode it came from; not claiming skew", &[]);
            return None;
        };
        (installed < toolchain.version).then(|| IosSimulatorPayloadSkew {
            installed_version: reported,
            active_xcode_version: toolchain.xcode_version.clone(),
            repair_command: Self::repair_command(toolchain),
        })
    }

    pub fn repair_command(toolchain: &IosSimulatorToolchain) -> String {
        let package = toolchain.contents_directory().join(Self::PACKAGE_RELATIVE_PATH);
        format!("sudo installer -pkg \"{}\" -target /", package.display())
    }
}

/// The Xcode generation the installed CoreSimulator came from, e.g. `27.2`, read from the framework
/// itself. One plist read, no subprocess.
fn installed_version() -> Option<String> {
    let info = read_property_list(Path::new(IosSimulatorGuestServices::CORE_SIMULATOR_INFO_PATH))?;
    Some(info.get("DTPlatformVersion")?.as_string()?.to_owned()).filter(|version| !version.is_empty())
}
