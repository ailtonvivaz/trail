//! The host facts that are files, not commands: which Xcode generation owns the shared
//! CoreSimulator, whether the shared frameworks moved together, the device type profiles, the device
//! chrome and the two guest services Trail picks its input and clipboard routes from. They decide
//! what Trail can do on a host and none of them shows in `xcodebuild -version`.
//!
//! Read once: a development archive writes them as `host/summary.txt`, a release archive as typed
//! facts in `host/facts.json`. On a host that is not a Mac all of them are absent.

use std::fs;
use std::path::Path;

use plist::{Dictionary, Value};
use trail_logging::LogValue;

use crate::diagnostics_exporter::LOG;
use crate::diagnostics_fact::DiagnosticsFact;

/// The keys of a bundle's `Info.plist` the export reads.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(crate) struct BundleInfo {
    pub(crate) short_version: Option<String>,
    pub(crate) bundle_version: Option<String>,
    pub(crate) xcode: Option<String>,
    pub(crate) xcode_build: Option<String>,
    pub(crate) platform_version: Option<String>,
}

impl BundleInfo {
    pub(crate) fn new(plist: &Dictionary) -> Self {
        let value = |key: &str| plist.get(key).map(text_of);
        Self {
            short_version: value("CFBundleShortVersionString"),
            bundle_version: value("CFBundleVersion"),
            xcode: value("DTXcode"),
            xcode_build: value("DTXcodeBuild"),
            platform_version: value("DTPlatformVersion"),
        }
    }
}

fn text_of(value: &Value) -> String {
    match value {
        Value::String(text) => text.clone(),
        Value::Integer(number) => number.to_string(),
        Value::Real(number) => number.to_string(),
        Value::Boolean(flag) => u8::from(*flag).to_string(),
        other => format!("{other:?}"),
    }
}

/// The operating system's product version and build, as macOS records them.
pub(crate) struct SystemVersion {
    pub(crate) version: Option<String>,
    pub(crate) build: Option<String>,
}

impl SystemVersion {
    pub(crate) fn read(system_root: &Path) -> Self {
        let file = system_root.join("System").join("Library").join("CoreServices").join("SystemVersion.plist");
        let dictionary = read_plist(&file);
        let value = |key: &str| dictionary.as_ref().and_then(|plist| plist.get(key)).map(text_of);
        Self { version: value("ProductVersion"), build: value("ProductBuildVersion") }
    }

    /// `Version 27.2 (Build 26B118)`, or what the host calls itself elsewhere.
    pub(crate) fn description(system_root: &Path) -> String {
        match Self::read(system_root) {
            Self { version: Some(version), build: Some(build) } => format!("Version {version} (Build {build})"),
            _ => sysinfo::System::long_os_version().unwrap_or_else(|| "unknown".to_owned()),
        }
    }

    /// Major, minor and patch.
    pub(crate) fn numbers(&self) -> Option<[i64; 3]> {
        let mut parts = self.version.as_deref()?.split('.');
        let mut numbers = [parts.next()?.parse().ok()?, 0, 0];
        for number in &mut numbers[1..] {
            *number = parts.next().map_or(Some(0), |part| part.parse().ok())?;
        }
        Some(numbers)
    }
}

/// The `Info.plist` of the app bundle that holds `executable` (`<app>/Contents/MacOS/<name>`).
pub(crate) fn bundle_info_of_app(executable: &Path) -> Option<BundleInfo> {
    let contents = executable.parent()?.parent()?;
    read_plist(&contents.join("Info.plist")).map(|plist| BundleInfo::new(&plist))
}

pub(crate) struct XcodeApp {
    /// The app's file name: a development archive only (users rename their Xcodes).
    pub(crate) file_name: String,
    pub(crate) info: Option<BundleInfo>,
}

pub(crate) struct DeviceTypeProfile {
    /// Development archive only.
    pub(crate) file_name: String,
    pub(crate) info: Option<BundleInfo>,
    pub(crate) has_displays: bool,
}

/// The shared frameworks besides CoreSimulator, in the order they are reported.
const SHARED_FRAMEWORKS: [&str; 4] = ["CoreDevice", "CoreDeviceUtilities", "ROCKit", "DVTDownloads"];
const GUEST_SERVICE_NAMES: [&str; 2] = ["dtuhidd", "dtpasteboardd"];

pub(crate) struct DiagnosticsHostFacts {
    pub(crate) xcodes: Vec<XcodeApp>,
    pub(crate) core_simulator: Option<BundleInfo>,
    pub(crate) frameworks: Vec<(&'static str, Option<BundleInfo>)>,
    /// Development archive only, to say where no profile was found.
    pub(crate) profiles_folder: String,
    pub(crate) device_type_profile: Option<DeviceTypeProfile>,
    /// `None` when there is no DeviceKit chrome folder.
    pub(crate) device_kit_chromes: Option<usize>,
    pub(crate) guest_services: Vec<(&'static str, bool)>,
}

impl DiagnosticsHostFacts {
    pub(crate) fn read(system_root: &Path) -> Self {
        let developer = system_root.join("Library").join("Developer");
        let frameworks_folder = developer.join("PrivateFrameworks");
        let applications = system_root.join("Applications");

        let mut names = contents_of(&applications).unwrap_or_default();
        names.retain(|name| {
            name.ends_with(".app")
                && (name == "Xcode.app" || name.starts_with("Xcode-") || name.starts_with("Xcode_"))
        });
        names.sort();
        let xcodes = names
            .into_iter()
            .map(|file_name| {
                let info = read_plist(&applications.join(&file_name).join("Contents").join("Info.plist"))
                    .map(|plist| BundleInfo::new(&plist));
                XcodeApp { file_name, info }
            })
            .collect();

        let profiles = developer.join("CoreSimulator").join("Profiles").join("DeviceTypes");
        let mut profile_names = contents_of(&profiles).unwrap_or_default();
        profile_names.retain(|name| name.starts_with("iPhone") && name.ends_with(".simdevicetype"));
        profile_names.sort();
        let device_type_profile = profile_names.into_iter().next().map(|file_name| {
            let bundle = profiles.join(&file_name);
            let capabilities = read_plist(&bundle.join("Contents").join("Resources").join("capabilities.plist"));
            let has_displays = capabilities
                .as_ref()
                .and_then(|plist| plist.get("capabilities"))
                .and_then(Value::as_dictionary)
                .is_some_and(|capabilities| capabilities.contains_key("displays"));
            DeviceTypeProfile { file_name, info: bundle_info(&bundle), has_displays }
        });

        let core_simulator = frameworks_folder.join("CoreSimulator.framework");
        let guest = core_simulator
            .join("Resources")
            .join("Platforms")
            .join("iphoneos")
            .join("usr")
            .join("libexec");
        Self {
            xcodes,
            core_simulator: bundle_info(&core_simulator),
            frameworks: SHARED_FRAMEWORKS
                .into_iter()
                .map(|name| (name, bundle_info(&frameworks_folder.join(format!("{name}.framework")))))
                .collect(),
            profiles_folder: profiles.display().to_string(),
            device_type_profile,
            device_kit_chromes: contents_of(&developer.join("DeviceKit").join("Chrome"))
                .map(|names| names.iter().filter(|name| name.ends_with(".devicechrome")).count()),
            guest_services: GUEST_SERVICE_NAMES.into_iter().map(|name| (name, guest.join(name).exists())).collect(),
        }
    }

    /// The development archive's text.
    pub(crate) fn summary_lines(&self) -> Vec<String> {
        fn text(value: Option<&String>) -> &str {
            value.map_or("unknown", String::as_str)
        }
        let presence = |present: bool| if present { "present" } else { "absent" };
        let names: Vec<&str> = self.xcodes.iter().map(|xcode| xcode.file_name.as_str()).collect();
        let xcodes = if names.is_empty() { "none under /Applications".to_owned() } else { names.join(", ") };
        let mut lines = vec![format!("every Xcode here: {xcodes}")];
        match &self.core_simulator {
            // Raw keys, not a guess at which Xcode installed it: DTXcode/DTXcodeBuild name the Xcode
            // that built the framework, DTPlatformVersion the SDK platform Trail matches against.
            Some(info) => lines.push(format!(
                "CoreSimulator: {} ({}) DTXcode={} DTXcodeBuild={} DTPlatformVersion={}",
                text(info.short_version.as_ref()),
                text(info.bundle_version.as_ref()),
                text(info.xcode.as_ref()),
                text(info.xcode_build.as_ref()),
                text(info.platform_version.as_ref()),
            )),
            None => lines.push("CoreSimulator: absent".to_owned()),
        }
        for (name, info) in &self.frameworks {
            let version = info.as_ref().map_or("absent", |info| text(info.bundle_version.as_ref()));
            lines.push(format!("{name}: {version}"));
        }
        match &self.device_type_profile {
            Some(profile) => {
                let version = text(profile.info.as_ref().and_then(|info| info.bundle_version.as_ref()));
                lines.push(format!("device type profile: {} v{version}", profile.file_name));
                lines.push(format!("capabilities.displays: {}", presence(profile.has_displays)));
            }
            None => lines.push(format!("device type profile: none under {}", self.profiles_folder)),
        }
        lines.push(match self.device_kit_chromes {
            Some(count) => format!("DeviceKit: present ({count} chromes)"),
            None => "DeviceKit: absent".to_owned(),
        });
        for (name, present) in &self.guest_services {
            lines.push(format!("guest {name}: {}", presence(*present)));
        }
        lines
    }

    /// The release archive's typed facts: versions and presence only, never a file name or a path.
    pub(crate) fn fact(&self) -> DiagnosticsFact {
        use DiagnosticsFact as Fact;
        fn versions(info: Option<&BundleInfo>) -> Fact {
            let Some(info) = info else { return Fact::Object(vec![("present", Fact::Flag(false))]) };
            Fact::Object(vec![
                ("present", Fact::Flag(true)),
                ("shortVersion", Fact::version(info.short_version.as_deref())),
                ("bundleVersion", Fact::version(info.bundle_version.as_deref())),
                ("xcode", Fact::version(info.xcode.as_deref())),
                ("xcodeBuild", Fact::version(info.xcode_build.as_deref())),
                ("platformVersion", Fact::version(info.platform_version.as_deref())),
            ])
        }
        let xcodes = self.xcodes.iter().map(|xcode| {
            let info = xcode.info.as_ref();
            Fact::Object(vec![
                ("version", Fact::version(info.and_then(|info| info.short_version.as_deref()))),
                ("xcode", Fact::version(info.and_then(|info| info.xcode.as_deref()))),
                ("build", Fact::version(info.and_then(|info| info.xcode_build.as_deref()))),
            ])
        });
        Fact::Object(vec![
            ("xcodesInApplications", Fact::List(xcodes.collect())),
            ("coreSimulator", versions(self.core_simulator.as_ref())),
            (
                "frameworks",
                Fact::Object(self.frameworks.iter().map(|(name, info)| (*name, versions(info.as_ref()))).collect()),
            ),
            (
                "deviceTypeProfile",
                self.device_type_profile.as_ref().map_or(Fact::Absent, |profile| {
                    let version = profile.info.as_ref().and_then(|info| info.bundle_version.as_deref());
                    Fact::Object(vec![
                        ("version", Fact::version(version)),
                        ("capabilitiesDisplays", Fact::Flag(profile.has_displays)),
                    ])
                }),
            ),
            (
                "deviceKit",
                Fact::Object(vec![
                    ("present", Fact::Flag(self.device_kit_chromes.is_some())),
                    ("chromes", Fact::integer(self.device_kit_chromes)),
                ]),
            ),
            (
                "guestServices",
                Fact::Object(self.guest_services.iter().map(|(name, present)| (*name, Fact::Flag(*present))).collect()),
            ),
        ])
    }
}

fn bundle_info(bundle: &Path) -> Option<BundleInfo> {
    [&["Versions", "A", "Resources"][..], &["Contents"][..], &["Resources"][..]].into_iter().find_map(|folders| {
        let folder = folders.iter().fold(bundle.to_path_buf(), |path, folder| path.join(folder));
        read_plist(&folder.join("Info.plist")).map(|plist| BundleInfo::new(&plist))
    })
}

/// A property list file as a dictionary; `None` when there is none. A file that is there and cannot
/// be read is logged: it is a fact about the host, not a reason to fail the export.
pub(crate) fn read_plist(file: &Path) -> Option<Dictionary> {
    if !file.exists() {
        return None;
    }
    match Value::from_file(file) {
        Ok(value) => value.into_dictionary(),
        Err(error) => {
            LOG.debug(
                "Host property list unreadable",
                &[("file", LogValue::private(file.display())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}

/// A folder's entries; `None` when there is no such folder.
fn contents_of(folder: &Path) -> Option<Vec<String>> {
    if !folder.is_dir() {
        return None;
    }
    match fs::read_dir(folder) {
        Ok(entries) => {
            Some(entries.filter_map(Result::ok).map(|entry| entry.file_name().to_string_lossy().into_owned()).collect())
        }
        Err(error) => {
            LOG.debug(
                "Host folder unreadable",
                &[("folder", LogValue::private(folder.display())), ("error", LogValue::error(&error))],
            );
            None
        }
    }
}
