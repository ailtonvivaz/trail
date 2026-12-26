use std::path::{Path, PathBuf};

use crate::version::IosSimulatorVersion;

/// How the resolver arrived at the Xcode it uses. Every choice is observable: without this a
/// toolchain bug turns into a ghost hunt.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorToolchainSelection {
    /// `DEVELOPER_DIR` named it.
    DeveloperDir,
    /// `xcode-select -p` named it.
    XcodeSelect,
    /// Neither named an Xcode that can drive this Mac's simulator, so Trail picked the installed
    /// Xcode that matches it, for itself only.
    MatchedSimulator,
}

impl IosSimulatorToolchainSelection {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::DeveloperDir => "developer_dir",
            Self::XcodeSelect => "xcode_select",
            Self::MatchedSimulator => "matched_simulator",
        }
    }
}

/// The Xcode the user selected that Trail did not use because it cannot drive this Mac's simulator.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorSteppedOverXcode {
    pub version: String,
    pub developer_directory: PathBuf,
}

/// The single, resolved Xcode toolchain every in-process iOS Simulator integration uses.
///
/// Trail runs on Xcode 26.2 and newer. The two layouts differ: Xcode 27 ships
/// `SimulatorKit.framework` in `<Xcode>/Contents/SharedFrameworks` and carries
/// `Contents/Applications/DeviceHub.app`, while Xcode 26 keeps SimulatorKit under
/// `<Xcode>/Contents/Developer/Library/PrivateFrameworks` and has no Device Hub at all. HID input,
/// the framebuffer stream and the host-side Accessibility bridge all resolve through this type so
/// they can never disagree about which Xcode is active.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorToolchain {
    /// `<Xcode>/Contents/Developer`, as `xcode-select -p` reports it.
    pub developer_directory: PathBuf,
    /// `CFBundleShortVersionString` of the selected Xcode, e.g. `27.2`.
    pub xcode_version: String,
    /// `ProductBuildVersion` of the selected Xcode, e.g. `27B48`, when published.
    pub xcode_build_version: Option<String>,
    /// `xcode_version` already read, so no consumer parses it again.
    pub version: IosSimulatorVersion,
    /// This Xcode's `SimulatorKit.framework` binary, in whichever layout it ships.
    pub simulator_kit_path: PathBuf,
    /// How this Xcode was picked.
    pub selection: IosSimulatorToolchainSelection,
    /// The Xcode `xcode-select` / `DEVELOPER_DIR` named that Trail stepped over; present only with
    /// [`IosSimulatorToolchainSelection::MatchedSimulator`].
    pub stepped_over: Option<IosSimulatorSteppedOverXcode>,
}

impl IosSimulatorToolchain {
    /// The oldest Xcode Trail was verified against, symbol by symbol.
    pub const MINIMUM_XCODE_VERSION: IosSimulatorVersion = IosSimulatorVersion::new(26, 2);
    /// The oldest host Trail runs on.
    pub const MINIMUM_MAC_OS_VERSION: IosSimulatorVersion = IosSimulatorVersion::new(26, 3);
    pub const CORE_SIMULATOR_PATH: &'static str =
        "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator";
    /// Where `SimulatorKit.framework` can live inside `<Xcode>/Contents`, newest layout first.
    pub const SIMULATOR_KIT_RELATIVE_PATHS: [&'static str; 2] = [
        "SharedFrameworks/SimulatorKit.framework/SimulatorKit",
        "Developer/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
    ];

    /// `<Xcode>/Contents`.
    pub fn contents_directory(&self) -> &Path {
        self.developer_directory.parent().unwrap_or(&self.developer_directory)
    }

    /// Only Xcode 26 ships Simulator; Xcode 27 replaced it with Device Hub and this path does not
    /// exist there. Note the different parent: Simulator lives under the developer directory.
    pub fn simulator_application_path(&self) -> PathBuf {
        self.developer_directory.join("Applications/Simulator.app")
    }
}
