use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

use plist::Value;
use trail_device::{SimulatorAppFeatureEvidence, SimulatorFeatureId};
use trail_ios_toolchain::{LOG, SharedCommandExecutor, SimulatorCommand, read_property_list};
use trail_logging::LogValue;

use crate::app_binary::SimulatorAppBinary;
use crate::runtime_inventory::directory_names;

/// Entitlement key to the feature it needs. Prefix keys match any entitlement under them.
pub(crate) const ENTITLEMENT_FEATURES: [(&str, &str, bool); 16] = [
    ("aps-environment", "push", false),
    ("com.apple.developer.aps-environment", "push", false),
    ("com.apple.developer.associated-domains", "universal-links", false),
    ("com.apple.developer.in-app-payments", "wallet-apple-pay", false),
    ("com.apple.developer.pass-type-identifiers", "wallet-apple-pay", false),
    ("com.apple.developer.devicecheck.appattest-environment", "app-attest", false),
    ("com.apple.developer.healthkit", "health-home-fitness", true),
    ("com.apple.developer.homekit", "health-home-fitness", false),
    ("com.apple.developer.siri", "siri-intelligence", false),
    ("com.apple.developer.icloud-container", "icloud-sync", true),
    ("com.apple.developer.ubiquity", "icloud-sync", true),
    ("com.apple.developer.applesignin", "apple-account", false),
    ("com.apple.developer.contacts", "contacts", true),
    ("com.apple.developer.game-center", "game-center", false),
    ("com.apple.developer.family-controls", "family-screen-time", false),
    ("com.apple.developer.icloud-services", "icloud-sync", false),
];

/// `UIBackgroundModes` entry to the feature it needs.
pub(crate) const BACKGROUND_MODE_FEATURES: [(&str, &str); 3] =
    [("voip", "calling-callkit"), ("audio", "now-playing"), ("remote-notification", "push")];

/// Info.plist key to the feature it needs.
pub(crate) const INFO_PLIST_FEATURES: [(&str, &str); 14] = [
    ("NSSupportsLiveActivities", "widgets-live-activities"),
    ("NSPhotoLibraryUsageDescription", "photos-library"),
    ("NSPhotoLibraryAddUsageDescription", "photos-library"),
    ("NSContactsUsageDescription", "contacts"),
    ("NSCalendarsUsageDescription", "calendar-reminders"),
    ("NSCalendarsFullAccessUsageDescription", "calendar-reminders"),
    ("NSRemindersUsageDescription", "calendar-reminders"),
    ("NSRemindersFullAccessUsageDescription", "calendar-reminders"),
    ("NSHealthShareUsageDescription", "health-home-fitness"),
    ("NSHealthUpdateUsageDescription", "health-home-fitness"),
    ("NSHomeKitUsageDescription", "health-home-fitness"),
    ("NSUserTrackingUsageDescription", "tracking-transparency"),
    ("NSSiriUsageDescription", "siri-intelligence"),
    ("NSSpeechRecognitionUsageDescription", "siri-intelligence"),
];

/// `NSExtensionPointIdentifier` of a bundled extension to the feature it needs.
pub(crate) const EXTENSION_POINT_FEATURES: [(&str, &str); 7] = [
    ("com.apple.widgetkit-extension", "widgets-live-activities"),
    ("com.apple.intents-service", "siri-intelligence"),
    ("com.apple.intents-ui-service", "siri-intelligence"),
    ("com.apple.appintents-extension", "siri-intelligence"),
    ("com.apple.usernotifications.service", "push"),
    ("com.apple.usernotifications.content-extension", "push"),
    ("com.apple.spotlight.index", "spotlight"),
];

/// System framework the app links to the feature behind it. Linking says the app reaches for it
/// even when no entitlement or usage string is needed (a Wallet pass, an App Intent).
const FRAMEWORK_FEATURES: [(&str, &str); 25] = [
    ("PassKit", "wallet-apple-pay"),
    ("AppIntents", "siri-intelligence"),
    ("Intents", "siri-intelligence"),
    ("IntentsUI", "siri-intelligence"),
    ("StoreKit", "storekit"),
    ("Contacts", "contacts"),
    ("ContactsUI", "contacts"),
    ("EventKit", "calendar-reminders"),
    ("EventKitUI", "calendar-reminders"),
    ("Photos", "photos-library"),
    ("PhotosUI", "photos-library"),
    ("HealthKit", "health-home-fitness"),
    ("HomeKit", "health-home-fitness"),
    ("GameKit", "game-center"),
    ("CallKit", "calling-callkit"),
    ("WidgetKit", "widgets-live-activities"),
    ("ActivityKit", "widgets-live-activities"),
    ("AppTrackingTransparency", "tracking-transparency"),
    ("CloudKit", "icloud-sync"),
    ("DeviceCheck", "app-attest"),
    ("MapKit", "maps-apple"),
    ("MediaPlayer", "now-playing"),
    ("FamilyControls", "family-screen-time"),
    ("CoreSpotlight", "spotlight"),
    // A web view checks pages against Safe Browsing, one of the Safari services.
    ("WebKit", "safari-browsing"),
];

/// Embedded frameworks read for what they link; past this many, the rest are skipped.
const EMBEDDED_FRAMEWORK_LIMIT: usize = 200;

/// Reads an app bundle to guess which guest features it will reach for.
///
/// Without this, an app that wants push on a Simulator with push off gets no token and no error,
/// and whoever is testing it spends an afternoon on a bug that is not there. So at install Trail
/// reads what the app declares about itself (its entitlements, its Info.plist, its extensions)
/// and, for anything the profile has turned off, raises an offer.
///
/// It only ever guesses and offers. Nothing changes until the person says yes, and a wrong guess
/// costs a line in the Device tab.
#[derive(Clone)]
pub struct SimulatorAppFeatureInference {
    command_executor: SharedCommandExecutor,
    timeout: Duration,
}

impl SimulatorAppFeatureInference {
    pub fn new(command_executor: SharedCommandExecutor) -> Self {
        Self { command_executor, timeout: Duration::from_secs(20) }
    }

    #[must_use]
    pub fn timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// Everything the bundle says about itself, sorted and without repeats.
    pub async fn inspect(&self, bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
        let signed = self.entitlement_evidence_of_signature(bundle).await;
        let bundle: PathBuf = bundle.to_owned();
        let read = tokio::task::spawn_blocking(move || combined_evidence(&bundle, signed)).await;
        read.unwrap_or_else(|error| {
            LOG.debug("Reading an app bundle did not finish", &[("cause", LogValue::error(&error))]);
            Vec::new()
        })
    }

    async fn entitlement_evidence_of_signature(&self, bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
        let path = bundle.to_string_lossy();
        let command =
            SimulatorCommand::new("/usr/bin/codesign", ["-d", "--entitlements", ":-", "--xml", &*path])
                .output_limit_bytes(1024 * 1024);
        match self.command_executor.run(command, self.timeout).await {
            Ok(result) if result.termination.succeeded() => entitlement_evidence(&result.standard_output),
            Ok(_) => Vec::new(),
            Err(error) => {
                LOG.debug(
                    "Could not read an app's signed entitlements; its own Info.plist still speaks",
                    &[("bundle", LogValue::private(path)), ("cause", LogValue::error(&error))],
                );
                Vec::new()
            }
        }
    }
}

/// The most specific evidence names the feature: an entitlement, then a usage string or an
/// extension, then a linked framework or a shipped App Intent.
fn combined_evidence(
    bundle: &Path,
    signed: Vec<SimulatorAppFeatureEvidence>,
) -> Vec<SimulatorAppFeatureEvidence> {
    let (linked_frameworks, binary_symbols): (Vec<_>, Vec<_>) =
        binary_evidence(bundle).into_iter().partition(|item| item.evidence.ends_with(".framework"));
    let ordered = [
        signed,
        binary_symbols,
        info_plist_evidence(bundle),
        extension_evidence(bundle),
        linked_frameworks,
        app_intents_evidence(bundle),
        embedded_framework_evidence(bundle),
    ];
    let mut found: BTreeMap<SimulatorFeatureId, String> = BTreeMap::new();
    for item in ordered.into_iter().flatten() {
        found.entry(item.feature).or_insert(item.evidence);
    }
    found.into_iter().map(|(feature, evidence)| SimulatorAppFeatureEvidence { feature, evidence }).collect()
}

fn item(feature: &str, evidence: impl Into<String>) -> SimulatorAppFeatureEvidence {
    SimulatorAppFeatureEvidence { feature: SimulatorFeatureId::new(feature), evidence: evidence.into() }
}

/// `codesign` prints the entitlements plist; an unsigned Simulator build prints nothing, which is
/// not an error, only silence.
pub(crate) fn entitlement_evidence(xml: &str) -> Vec<SimulatorAppFeatureEvidence> {
    if xml.is_empty() {
        return Vec::new();
    }
    let entitlements = match plist::from_bytes::<Value>(xml.as_bytes()) {
        Ok(Value::Dictionary(entitlements)) => entitlements,
        Ok(_) => return Vec::new(),
        Err(error) => {
            LOG.debug("Entitlements did not parse", &[("cause", LogValue::error(&error))]);
            return Vec::new();
        }
    };
    let mut evidence = Vec::new();
    for key in entitlements.keys() {
        for (rule, feature, is_prefix) in ENTITLEMENT_FEATURES {
            if if is_prefix { key.starts_with(rule) } else { key == rule } {
                evidence.push(item(feature, key.clone()));
            }
        }
    }
    evidence
}

/// The app's executable (and, in a Debug build, the `.debug.dylib` that holds its code): the
/// entitlements a Simulator build embeds, and the system frameworks it links.
fn binary_evidence(bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
    let info = read_property_list(&bundle.join("Info.plist"));
    let Some(executable) = info.as_ref().and_then(|info| info.get("CFBundleExecutable")?.as_string()) else {
        return Vec::new();
    };
    let mut evidence = Vec::new();
    for name in [executable.to_owned(), format!("{executable}.debug.dylib")] {
        let path = bundle.join(&name);
        if !path.exists() {
            continue;
        }
        let Some(binary) = SimulatorAppBinary::read(&path) else {
            LOG.debug(
                "Not a readable Mach-O; the bundle's plists still speak",
                &[("name", LogValue::private(name))],
            );
            continue;
        };
        if let Some(xml) = &binary.entitlements_xml {
            evidence.extend(entitlement_evidence(xml));
        }
        evidence.extend(framework_evidence(&binary.linked_libraries));
    }
    evidence
}

/// The SDKs the app ships in `Frameworks/`: an SDK that links a system framework reaches for its
/// service on the app's behalf ("Qualtrics → StoreKit.framework").
pub(crate) fn embedded_framework_evidence(bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
    let folder = bundle.join("Frameworks");
    let mut evidence = Vec::new();
    for name in sorted_names(&folder).into_iter().take(EMBEDDED_FRAMEWORK_LIMIT) {
        let (sdk, binary) = if let Some(sdk) = name.strip_suffix(".framework") {
            (sdk, folder.join(&name).join(sdk))
        } else if let Some(sdk) = name.strip_suffix(".dylib") {
            (sdk, folder.join(&name))
        } else {
            continue;
        };
        let Some(read) = SimulatorAppBinary::read(&binary) else { continue };
        evidence.extend(framework_evidence(&read.linked_libraries).into_iter().map(|found| {
            SimulatorAppFeatureEvidence { evidence: format!("{sdk} → {}", found.evidence), ..found }
        }));
    }
    evidence
}

/// `/System/Library/Frameworks/PassKit.framework/PassKit` is "PassKit.framework" for Wallet.
pub(crate) fn framework_evidence<S: AsRef<str>>(linked_libraries: &[S]) -> Vec<SimulatorAppFeatureEvidence> {
    linked_libraries
        .iter()
        .filter_map(|path| {
            let path = path.as_ref();
            if !path.starts_with("/System/Library/Frameworks/") {
                return None;
            }
            let name = path.rsplit('/').find(|part| !part.is_empty())?;
            let (_, feature) = FRAMEWORK_FEATURES.iter().find(|(framework, _)| *framework == name)?;
            Some(item(feature, format!("{name}.framework")))
        })
        .collect()
}

/// App Intents the app ships (`Metadata.appintents`), which Siri and Shortcuts run.
pub(crate) fn app_intents_evidence(bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
    let actions = bundle.join("Metadata.appintents").join("extract.actionsdata");
    if !actions.exists() {
        return Vec::new();
    }
    let read = || -> Result<serde_json::Value, Box<dyn std::error::Error>> {
        Ok(serde_json::from_slice(&std::fs::read(&actions)?)?)
    };
    let json = match read() {
        Ok(json) => json,
        Err(error) => {
            LOG.debug("Could not read an app's App Intents", &[("cause", LogValue::private(error))]);
            return Vec::new();
        }
    };
    let first = json.get("actions").and_then(|actions| actions.as_object()).and_then(|actions| actions.keys().min());
    first.map(|first| item("siri-intelligence", format!("App Intent {first}"))).into_iter().collect()
}

pub(crate) fn info_plist_evidence(bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
    let Some(info) = read_property_list(&bundle.join("Info.plist")) else { return Vec::new() };
    let mut evidence: Vec<_> = INFO_PLIST_FEATURES
        .iter()
        .filter(|(key, _)| info.contains_key(key))
        .map(|(key, feature)| item(feature, *key))
        .collect();
    let modes: Option<Vec<&str>> = info
        .get("UIBackgroundModes")
        .and_then(Value::as_array)
        .and_then(|modes| modes.iter().map(Value::as_string).collect());
    for mode in modes.unwrap_or_default() {
        if let Some((_, feature)) = BACKGROUND_MODE_FEATURES.iter().find(|(known, _)| *known == mode) {
            evidence.push(item(feature, format!("UIBackgroundModes: {mode}")));
        }
    }
    evidence
}

pub(crate) fn extension_evidence(bundle: &Path) -> Vec<SimulatorAppFeatureEvidence> {
    let plug_ins = bundle.join("PlugIns");
    sorted_names(&plug_ins)
        .into_iter()
        .filter(|name| name.ends_with(".appex"))
        .filter_map(|name| {
            let info = read_property_list(&plug_ins.join(name).join("Info.plist"))?;
            // Older extensions say it under `NSExtension`, ExtensionKit ones under
            // `EXAppExtensionAttributes`.
            let point_of = |container: &str, key: &str| info.get(container)?.as_dictionary()?.get(key)?.as_string();
            let point = point_of("NSExtension", "NSExtensionPointIdentifier")
                .or_else(|| point_of("EXAppExtensionAttributes", "EXExtensionPointIdentifier"))?;
            let (_, feature) = EXTENSION_POINT_FEATURES.iter().find(|(known, _)| *known == point)?;
            Some(item(feature, point))
        })
        .collect()
}

/// Empty for a directory the bundle does not have.
fn sorted_names(directory: &Path) -> Vec<String> {
    let mut names = directory_names(directory).unwrap_or_else(|error| {
        if error.kind() != std::io::ErrorKind::NotFound {
            LOG.debug("Could not list part of an app bundle", &[("cause", LogValue::error(&error))]);
        }
        Vec::new()
    });
    names.sort();
    names
}
