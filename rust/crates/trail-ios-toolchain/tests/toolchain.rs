#![cfg(target_os = "macos")]

use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use trail_base::{TrailErrorCode, TrailErrorDetail};
use trail_ios_toolchain::{
    IosSimulatorGuestServices, IosSimulatorSystemResources, IosSimulatorToolchain, IosSimulatorToolchainError,
    IosSimulatorToolchainResolver, IosSimulatorToolchainSelection, IosSimulatorVersion, IosSimulatorXcodeDiscovery,
    OperatingSystemVersion, PropertyList,
};

#[derive(Clone, Copy, PartialEq)]
enum Layout {
    /// Xcode 27: `Contents/SharedFrameworks`.
    Shared,
    /// Xcode 26: `Contents/Developer/Library/PrivateFrameworks`.
    DeveloperPrivate,
    /// SimulatorKit is in neither place.
    Missing,
}

/// One installed Xcode, as the fakes below see it.
#[derive(Clone, Copy)]
struct FakeXcode {
    bundle: &'static str,
    version: Option<&'static str>,
    build: Option<&'static str>,
    layout: Layout,
}

impl FakeXcode {
    fn developer(self) -> String {
        format!("{}/Contents/Developer", self.bundle)
    }

    fn contents(self) -> String {
        format!("{}/Contents", self.bundle)
    }

    fn xcodebuild_path(self) -> String {
        format!("{}/usr/bin/xcodebuild", self.developer())
    }

    fn simulator_kit_path(self) -> Option<String> {
        let contents = self.contents();
        match self.layout {
            Layout::Shared => Some(format!("{contents}/SharedFrameworks/SimulatorKit.framework/SimulatorKit")),
            Layout::DeveloperPrivate => {
                Some(format!("{contents}/Developer/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"))
            }
            Layout::Missing => None,
        }
    }
}

const XCODE_27: FakeXcode = FakeXcode {
    bundle: "/Applications/Xcode-27.2.0.app",
    version: Some("27.2"),
    build: Some("27B48"),
    layout: Layout::Shared,
};
const XCODE_26: FakeXcode = FakeXcode {
    bundle: "/Applications/Xcode-26.2.0.app",
    version: Some("26.2"),
    build: Some("17C52"),
    layout: Layout::DeveloperPrivate,
};
const XCODE_26_1: FakeXcode = FakeXcode {
    bundle: "/Applications/Xcode-26.1.0.app",
    version: Some("26.1"),
    build: Some("17B60"),
    layout: Layout::DeveloperPrivate,
};
const MAC_OS_27: OperatingSystemVersion = OperatingSystemVersion { major: 27, minor: 2, patch: 0 };
const MAC_OS_26: OperatingSystemVersion = OperatingSystemVersion { major: 26, minor: 6, patch: 0 };

fn plist(entries: &[(&str, &str)]) -> PropertyList {
    entries.iter().map(|(key, value)| ((*key).to_owned(), plist::Value::from(*value))).collect()
}

/// `selected` is what `xcode-select -p` reports; `installed` is what exists on disk. Only the active
/// one is ever resolved, so the rest is there to prove it is not consulted.
fn resolver(
    environment: &[(&str, &str)],
    selected: Option<String>,
    installed: &[FakeXcode],
    os: OperatingSystemVersion,
) -> IosSimulatorToolchainResolver {
    let files: HashSet<PathBuf> = installed
        .iter()
        .flat_map(|xcode| xcode.simulator_kit_path().into_iter().chain([xcode.xcodebuild_path()]))
        .map(PathBuf::from)
        .collect();
    let versions: HashMap<PathBuf, FakeXcode> = installed
        .iter()
        .map(|xcode| (PathBuf::from(format!("{}/version.plist", xcode.contents())), *xcode))
        .collect();
    IosSimulatorToolchainResolver {
        environment: environment.iter().map(|(key, value)| ((*key).to_owned(), (*value).to_owned())).collect(),
        select_developer_directory: Arc::new(move || match &selected {
            Some(selected) => Ok(format!("{selected}\n")),
            None => Err(trail_base::TrailError::new(TrailErrorCode::Internal, "no such file")),
        }),
        file_exists: Arc::new(move |path: &Path| files.contains(path)),
        read_property_list: Arc::new(move |path: &Path| {
            let xcode = versions.get(path)?;
            let mut entries = vec![("CFBundleShortVersionString", xcode.version?)];
            if let Some(build) = xcode.build {
                entries.push(("ProductBuildVersion", build));
            }
            Some(plist(&entries))
        }),
        operating_system_version: os,
        discovery: IosSimulatorXcodeDiscovery::default(),
    }
}

fn selected(xcode: FakeXcode, installed: &[FakeXcode]) -> IosSimulatorToolchainResolver {
    resolver(&[], Some(xcode.developer()), installed, MAC_OS_27)
}

fn too_old(xcode: FakeXcode, version: &str) -> IosSimulatorToolchainError {
    IosSimulatorToolchainError::XcodeTooOld {
        version: version.to_owned(),
        developer_directory: xcode.developer().into(),
    }
}

#[test]
fn xcode_27_resolves_simulator_kit_from_shared_frameworks() {
    let toolchain = selected(XCODE_27, &[XCODE_27]).resolve().unwrap();
    assert_eq!(toolchain.developer_directory, PathBuf::from(XCODE_27.developer()));
    assert_eq!(toolchain.xcode_version, "27.2");
    assert_eq!(toolchain.xcode_build_version.as_deref(), Some("27B48"));
    assert_eq!(toolchain.version, IosSimulatorVersion::new(27, 2));
    assert_eq!(toolchain.simulator_kit_path, PathBuf::from(XCODE_27.simulator_kit_path().unwrap()));
    assert!(!toolchain.simulator_kit_path.display().to_string().contains("PrivateFrameworks"));
    assert_eq!(toolchain.selection, IosSimulatorToolchainSelection::XcodeSelect);
}

#[test]
fn xcode_26_resolves_simulator_kit_from_the_private_frameworks_layout() {
    let toolchain = selected(XCODE_26, &[XCODE_26]).resolve().unwrap();
    assert_eq!(toolchain.xcode_version, "26.2");
    assert_eq!(toolchain.simulator_kit_path, PathBuf::from(XCODE_26.simulator_kit_path().unwrap()));
    assert!(toolchain.simulator_kit_path.display().to_string().contains("Developer/Library/PrivateFrameworks"));
}

#[test]
fn the_active_xcode_wins_even_with_a_higher_one_installed() {
    let toolchain = selected(XCODE_26, &[XCODE_26, XCODE_27]).resolve().unwrap();
    assert_eq!(toolchain.xcode_version, "26.2");
    assert_eq!(toolchain.selection, IosSimulatorToolchainSelection::XcodeSelect);
}

#[test]
fn with_only_xcode_26_installed_it_is_used() {
    let toolchain = selected(XCODE_26, &[XCODE_26]).resolve().unwrap();
    assert_eq!(toolchain.xcode_version, "26.2");
    assert_eq!(toolchain.selection, IosSimulatorToolchainSelection::XcodeSelect);
}

#[test]
fn developer_dir_wins_over_xcode_select_and_accepts_the_bundle_path() {
    let toolchain = resolver(
        &[("DEVELOPER_DIR", XCODE_26.bundle)],
        Some(XCODE_27.developer()),
        &[XCODE_26, XCODE_27],
        MAC_OS_27,
    )
    .resolve()
    .unwrap();
    assert_eq!(toolchain.developer_directory, PathBuf::from(XCODE_26.developer()));
    assert_eq!(toolchain.xcode_version, "26.2");
    assert_eq!(toolchain.selection, IosSimulatorToolchainSelection::DeveloperDir);
}

#[test]
fn a_developer_dir_below_the_minimum_fails_typed_naming_the_directory() {
    let developer = XCODE_26_1.developer();
    let result = resolver(
        &[("DEVELOPER_DIR", &developer)],
        Some(XCODE_27.developer()),
        &[XCODE_26_1, XCODE_27],
        MAC_OS_27,
    )
    .resolve();
    assert_eq!(result, Err(too_old(XCODE_26_1, "26.1")));

    let error = too_old(XCODE_26_1, "26.1").trail_error(TrailErrorCode::CapabilityUnavailable);
    assert!(error.message.contains("Trail requires Xcode 26.2 or later"));
    assert!(error.message.contains("the active Xcode is 26.1"));
    assert!(error.details.contains(&TrailErrorDetail::new("reason", "xcode_unsupported")));
    assert!(error.details.contains(&TrailErrorDetail::new("requiredXcodeVersion", "26.2")));
}

#[test]
fn a_selected_xcode_below_the_minimum_fails_even_with_a_newer_one_installed() {
    let result = selected(XCODE_26_1, &[XCODE_26_1, XCODE_27]).resolve();
    assert_eq!(result, Err(too_old(XCODE_26_1, "26.1")));
}

#[test]
fn command_line_tools_are_not_an_xcode_installation() {
    let result =
        resolver(&[], Some("/Library/Developer/CommandLineTools".to_owned()), &[XCODE_27], MAC_OS_27).resolve();
    assert_eq!(
        result,
        Err(IosSimulatorToolchainError::NotAnXcodeInstallation {
            developer_directory: "/Library/Developer/CommandLineTools".into()
        })
    );
}

#[test]
fn a_supported_xcode_without_simulator_kit_is_turned_down_saying_so() {
    let broken = FakeXcode { layout: Layout::Missing, ..XCODE_27 };
    match selected(broken, &[broken]).resolve() {
        Err(IosSimulatorToolchainError::SimulatorKitMissing { path }) => {
            assert!(path.display().to_string().contains("SharedFrameworks/SimulatorKit.framework"));
        }
        other => panic!("expected SimulatorKitMissing, got {other:?}"),
    }
}

#[test]
fn an_application_that_only_looks_like_xcode_is_not_one() {
    // The Xcodes installer has a version of its own but no `Contents/Developer/usr/bin/xcodebuild`.
    let installer = "/Applications/Xcodes.app";
    let mut resolver = selected(XCODE_27, &[XCODE_27]);
    resolver.environment = HashMap::from([("DEVELOPER_DIR".to_owned(), installer.to_owned())]);
    resolver.read_property_list = Arc::new(move |path: &Path| {
        (path == Path::new(installer).join("Contents/version.plist"))
            .then(|| plist(&[("CFBundleShortVersionString", "2.5")]))
    });
    assert_eq!(
        resolver.resolve(),
        Err(IosSimulatorToolchainError::NotAnXcodeInstallation {
            developer_directory: format!("{installer}/Contents/Developer").into()
        })
    );
}

#[test]
fn nothing_selected_is_no_developer_directory() {
    assert_eq!(
        resolver(&[], None, &[], MAC_OS_27).resolve(),
        Err(IosSimulatorToolchainError::DeveloperDirectoryUnavailable)
    );
}

#[test]
fn mac_os_below_the_minimum_fails_typed_before_any_xcode_probing() {
    let os = OperatingSystemVersion { major: 26, minor: 2, patch: 1 };
    let old = IosSimulatorToolchainError::MacOsTooOld { version: "26.2.1".to_owned() };
    assert_eq!(resolver(&[], Some(XCODE_27.developer()), &[XCODE_27], os).resolve(), Err(old.clone()));
    let error = old.trail_error(TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.message, "Trail requires macOS 26.3 or later (found 26.2.1).");
}

#[test]
fn mac_os_26_3_and_up_is_supported() {
    let toolchain = resolver(&[], Some(XCODE_26.developer()), &[XCODE_26], MAC_OS_26).resolve().unwrap();
    assert_eq!(toolchain.xcode_version, "26.2");
}

#[test]
fn xcodebuild_version_output_is_validated_against_the_minimum() {
    let require = |output: &str, xcode: FakeXcode| {
        IosSimulatorToolchainResolver::require_supported_xcode(output, Path::new(&xcode.developer()))
    };
    assert_eq!(require("Xcode 26.2\nBuild version 17C52\n", XCODE_26), Ok("26.2".to_owned()));
    assert_eq!(require("Xcode 26.1\nBuild version 17B60\n", XCODE_26_1), Err(too_old(XCODE_26_1, "26.1")));
    assert_eq!(
        require("xcode-select: error: tool 'xcodebuild' requires Xcode", XCODE_27),
        Err(IosSimulatorToolchainError::XcodeVersionUnreadable { developer_directory: XCODE_27.developer().into() })
    );
}

fn toolchain(
    bundle: &str,
    version: &str,
    build: &str,
    selection: IosSimulatorToolchainSelection,
) -> IosSimulatorToolchain {
    IosSimulatorToolchain {
        developer_directory: format!("{bundle}/Contents/Developer").into(),
        xcode_version: version.to_owned(),
        xcode_build_version: Some(build.to_owned()),
        version: IosSimulatorVersion::parse(version).unwrap(),
        simulator_kit_path: format!("{bundle}/Contents/SharedFrameworks/SimulatorKit.framework/SimulatorKit").into(),
        selection,
        stepped_over: None,
    }
}

fn skew_against_xcode_27(installed: Option<&str>) -> Option<trail_ios_toolchain::IosSimulatorPayloadSkew> {
    let installed = installed.map(str::to_owned);
    let resources = IosSimulatorSystemResources { read_installed_version: Arc::new(move || installed.clone()) };
    resources.skew(&toolchain(XCODE_27.bundle, "27.2", "27B48", IosSimulatorToolchainSelection::XcodeSelect))
}

#[test]
fn a_payload_from_an_older_xcode_is_reported_with_the_command_that_puts_it_back() {
    let skew = skew_against_xcode_27(Some("26.2")).unwrap();
    assert_eq!(skew.installed_version, "26.2");
    assert_eq!(skew.active_xcode_version, "27.2");
    assert_eq!(
        skew.repair_command,
        "sudo installer -pkg \"/Applications/Xcode-27.2.0.app/Contents/Resources/Packages/XcodeSystemResources.pkg\" \
         -target /"
    );
}

#[test]
fn a_payload_that_matches_or_is_ahead_of_the_active_xcode_is_not_skew() {
    assert_eq!(skew_against_xcode_27(Some("27.2")), None);
    // Installing the older package fixes nothing, so there is no repair command to give.
    assert_eq!(skew_against_xcode_27(Some("28.0")), None);
}

#[test]
fn an_unreadable_package_is_not_evidence_of_skew() {
    assert_eq!(skew_against_xcode_27(None), None);
    assert_eq!(skew_against_xcode_27(Some("unknown")), None);
}

#[test]
fn versions_read_and_order_against_the_minimum() {
    let version = |text| IosSimulatorVersion::parse(text).unwrap();
    assert!(version("26.1") < version("26.2"));
    assert!(version("26.2") < version("26.10"));
    assert!(version("26.10") < version("27.0"));
    assert!(version("26.2") >= IosSimulatorToolchain::MINIMUM_XCODE_VERSION);
    assert!(version("26.1") < IosSimulatorToolchain::MINIMUM_XCODE_VERSION);
}

const MATCHED_26: &str = "/Applications/Xcode-26.2.0.app";
const MATCHED_27: &str = "/Applications/Xcode-27.2.0.app";
const NOT_XCODE: &str = "/Applications/Xcodes.app";

/// Which bundle a path belongs to, with its version and identifier, so one fake file system answers
/// for all of them.
fn bundle_of(path: &Path) -> Option<(&'static str, &'static str)> {
    [
        (MATCHED_26, "26.2", "com.apple.dt.Xcode"),
        (MATCHED_27, "27.2", "com.apple.dt.Xcode"),
        (NOT_XCODE, "4.0", "com.robotsandpencils.XcodesApp"),
    ]
    .into_iter()
    .find(|(bundle, ..)| path.starts_with(bundle))
    .map(|(_, version, identifier)| (version, identifier))
}

fn bundle_property_list(path: &Path) -> Option<PropertyList> {
    let (version, identifier) = bundle_of(path)?;
    if path.ends_with("Contents/Info.plist") {
        Some(plist(&[("CFBundleIdentifier", identifier)]))
    } else if path.ends_with("version.plist") {
        Some(plist(&[("CFBundleShortVersionString", version), ("ProductBuildVersion", "TEST")]))
    } else {
        None
    }
}

/// Enough of a Mac for the resolver: two Xcodes in `/Applications`, a CoreSimulator that says which
/// Xcode installed it, and a signature verifier that only trusts `apple_signed`.
fn matching_resolver(
    selected: &str,
    simulator_from_xcode: Option<&'static str>,
    apple_signed: &'static [&'static str],
    installed: &'static [&'static str],
) -> IosSimulatorToolchainResolver {
    let developer = format!("{selected}/Contents/Developer");
    let environment = HashMap::from([("DEVELOPER_DIR".to_owned(), developer.clone())]);
    IosSimulatorToolchainResolver {
        environment,
        select_developer_directory: Arc::new(move || Ok(developer.clone())),
        file_exists: Arc::new(|_: &Path| true),
        read_property_list: Arc::new(move |path: &Path| {
            if path == Path::new(IosSimulatorGuestServices::CORE_SIMULATOR_INFO_PATH) {
                return simulator_from_xcode.map(|version| plist(&[("DTPlatformVersion", version)]));
            }
            bundle_property_list(path)
        }),
        operating_system_version: MAC_OS_27,
        discovery: IosSimulatorXcodeDiscovery::new(
            "/Applications",
            Arc::new(move |_: &Path| Some(installed.iter().map(|name| (*name).to_owned()).collect())),
            Arc::new(bundle_property_list),
            Arc::new(move |bundle: &Path| apple_signed.iter().any(|signed| bundle == Path::new(signed))),
        ),
    }
}

const SIGNED: &[&str] = &[MATCHED_26, MATCHED_27];
const INSTALLED: &[&str] = &["Xcode-26.2.0.app", "Xcode-27.2.0.app", "Xcodes.app"];

fn active_26() -> IosSimulatorToolchain {
    toolchain(MATCHED_26, "26.2", "17C52", IosSimulatorToolchainSelection::DeveloperDir)
}

#[test]
fn a_selected_xcode_behind_the_simulator_is_swapped_for_the_one_that_matches() {
    let matched = matching_resolver(MATCHED_26, Some("27.2"), SIGNED, INSTALLED)
        .matched_to_simulator(&active_26())
        .unwrap();
    assert_eq!(matched.developer_directory, PathBuf::from(format!("{MATCHED_27}/Contents/Developer")));
    assert_eq!(matched.selection, IosSimulatorToolchainSelection::MatchedSimulator);
}

#[test]
fn an_xcode_that_already_matches_is_left_alone() {
    let active = toolchain(MATCHED_27, "27.2", "27B48", IosSimulatorToolchainSelection::XcodeSelect);
    let resolver = matching_resolver(MATCHED_27, Some("27.2"), SIGNED, INSTALLED);
    assert_eq!(resolver.matched_to_simulator(&active), None);
}

#[test]
fn a_bundle_that_claims_to_be_xcode_but_is_not_apple_signed_is_never_used() {
    let resolver = matching_resolver(MATCHED_26, Some("27.2"), &[MATCHED_26], INSTALLED);
    assert_eq!(resolver.matched_to_simulator(&active_26()), None);
}

#[test]
fn with_no_installed_xcode_that_matches_nothing_is_swapped() {
    let resolver = matching_resolver(MATCHED_26, Some("27.2"), SIGNED, &["Xcode-26.2.0.app", "Xcodes.app"]);
    assert_eq!(resolver.matched_to_simulator(&active_26()), None);
}

#[test]
fn an_unreadable_core_simulator_is_no_reason_to_swap() {
    let resolver = matching_resolver(MATCHED_26, None, SIGNED, INSTALLED);
    assert_eq!(resolver.matched_to_simulator(&active_26()), None);
}
