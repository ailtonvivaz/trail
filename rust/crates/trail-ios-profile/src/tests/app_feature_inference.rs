use std::path::{Path, PathBuf};

use super::support::*;
use crate::app_binary::SimulatorAppBinary;
use crate::app_feature_inference::*;
use crate::{SimulatorAppFeatureInference, SimulatorFeatureCatalog};

struct Bundle {
    directory: tempfile::TempDir,
}

impl Bundle {
    fn new<const N: usize>(info: [(&str, plist::Value); N]) -> Self {
        let bundle = Self { directory: tempfile::tempdir().unwrap() };
        write_plist(&bundle.path().join("Info.plist"), dictionary(info));
        bundle
    }

    fn path(&self) -> PathBuf {
        self.directory.path().to_owned()
    }

    fn add_extension(&self, name: &str, point: &str) {
        let info = dictionary([
            ("CFBundleIdentifier", format!("com.example.app.{name}").into()),
            ("NSExtension", dictionary([("NSExtensionPointIdentifier", point.into())])),
        ]);
        write_plist(&self.path().join("PlugIns").join(name).join("Info.plist"), info);
    }
}

fn identifier() -> (&'static str, plist::Value) {
    ("CFBundleIdentifier", "com.example.app".into())
}

fn found(evidence: &[trail_device::SimulatorAppFeatureEvidence]) -> std::collections::BTreeSet<&str> {
    evidence.iter().map(|item| item.feature.as_str()).collect()
}

/// `codesign` on an unsigned Simulator build: exits clean with nothing to say.
fn inference() -> SimulatorAppFeatureInference {
    SimulatorAppFeatureInference::new(ScriptedExecutor::new(|_| succeeded("")))
}

#[test]
fn a_linked_system_framework_says_what_the_app_reaches_for() {
    let evidence = framework_evidence(&[
        "/System/Library/Frameworks/PassKit.framework/PassKit",
        "/System/Library/Frameworks/AppIntents.framework/AppIntents",
        "/System/Library/Frameworks/UIKit.framework/UIKit",
        "@rpath/PassKit.framework/PassKit",
    ]);

    let features: Vec<_> = evidence.iter().map(|item| item.feature.as_str()).collect();
    assert_eq!(features, ["wallet-apple-pay", "siri-intelligence"]);
    assert_eq!(evidence[0].evidence, "PassKit.framework");
}

#[test]
fn the_mach_o_reader_lists_a_real_binarys_libraries() {
    let binary = SimulatorAppBinary::read(Path::new("/usr/bin/true")).unwrap();

    assert!(binary.linked_libraries.iter().any(|library| library.starts_with("/usr/lib/libSystem")));
    assert_eq!(SimulatorAppBinary::read(Path::new("/etc/hosts")), None);
}

#[test]
fn an_sdk_the_app_ships_is_read() {
    let bundle = Bundle::new([]);
    let sdk = bundle.path().join("Frameworks/True.framework");
    std::fs::create_dir_all(&sdk).unwrap();
    std::fs::copy("/usr/bin/true", sdk.join("True")).unwrap();

    assert!(embedded_framework_evidence(&bundle.path()).is_empty());
    let webkit = framework_evidence(&["/System/Library/Frameworks/WebKit.framework/WebKit"]);
    assert_eq!(found(&webkit), ["safari-browsing"].into());
}

#[test]
fn app_intents_count_for_siri() {
    let bundle = Bundle::new([]);
    let metadata = bundle.path().join("Metadata.appintents");
    std::fs::create_dir_all(&metadata).unwrap();
    std::fs::write(metadata.join("extract.actionsdata"), r#"{"actions":{"OpenFlowIntent":{}}}"#).unwrap();

    let evidence = app_intents_evidence(&bundle.path());

    assert_eq!(evidence.len(), 1);
    assert_eq!(evidence[0].feature, feature("siri-intelligence"));
    assert_eq!(evidence[0].evidence, "App Intent OpenFlowIntent");
}

#[test]
fn an_app_that_asks_for_push_needs_push() {
    let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>aps-environment</key><string>development</string>
  <key>com.apple.developer.associated-domains</key>
  <array><string>applinks:example.com</string></array>
  <key>com.apple.security.application-groups</key><array/>
</dict></plist>"#;

    let evidence = entitlement_evidence(xml);

    assert_eq!(found(&evidence), ["push", "universal-links"].into());
    assert!(evidence.iter().any(|item| item.evidence == "aps-environment"));
}

#[test]
fn an_entitlement_family_is_read_by_its_prefix() {
    let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>com.apple.developer.healthkit.access</key><array/>
  <key>com.apple.developer.icloud-container-identifiers</key><array/>
</dict></plist>"#;

    assert_eq!(found(&entitlement_evidence(xml)), ["health-home-fitness", "icloud-sync"].into());
}

#[test]
fn an_unsigned_build_says_nothing() {
    assert!(entitlement_evidence("").is_empty());
    assert!(entitlement_evidence("not a plist").is_empty());
}

#[test]
fn usage_descriptions_say_what_the_app_will_ask_for() {
    let bundle = Bundle::new([
        identifier(),
        ("NSPhotoLibraryUsageDescription", "To pick a photo".into()),
        ("NSUserTrackingUsageDescription", "To measure ads".into()),
        ("NSSupportsLiveActivities", true.into()),
    ]);

    assert_eq!(
        found(&info_plist_evidence(&bundle.path())),
        ["photos-library", "tracking-transparency", "widgets-live-activities"].into()
    );
}

#[test]
fn background_modes_say_what_the_app_keeps_running_for() {
    let modes = ["voip", "audio", "remote-notification", "fetch"].map(plist::Value::from);
    let bundle =
        Bundle::new([identifier(), ("UIBackgroundModes", plist::Value::Array(modes.to_vec()))]);

    let evidence = info_plist_evidence(&bundle.path());

    assert_eq!(found(&evidence), ["calling-callkit", "now-playing", "push"].into());
    assert!(evidence.iter().any(|item| item.evidence == "UIBackgroundModes: voip"));
}

#[test]
fn extensions_are_read_from_the_apps_plug_ins() {
    let bundle = Bundle::new([identifier()]);
    bundle.add_extension("Widget.appex", "com.apple.widgetkit-extension");
    bundle.add_extension("Notify.appex", "com.apple.usernotifications.service");
    bundle.add_extension("Share.appex", "com.apple.share-services");

    assert_eq!(found(&extension_evidence(&bundle.path())), ["widgets-live-activities", "push"].into());
}

#[tokio::test]
async fn a_quiet_bundle_needs_nothing() {
    let bundle = Bundle::new([identifier()]);

    assert!(inference().inspect(&bundle.path()).await.is_empty());
}

#[tokio::test]
async fn one_feature_is_reported_once() {
    let bundle = Bundle::new([identifier(), ("NSSupportsLiveActivities", true.into())]);
    bundle.add_extension("Widget.appex", "com.apple.widgetkit-extension");

    let evidence = inference().inspect(&bundle.path()).await;

    assert_eq!(evidence.len(), 1);
    assert_eq!(evidence[0].feature, feature("widgets-live-activities"));
}

#[test]
fn every_feature_the_inference_names_is_in_the_catalog() {
    let catalog = SimulatorFeatureCatalog::bundled().unwrap();
    let named = ENTITLEMENT_FEATURES
        .iter()
        .map(|rule| rule.1)
        .chain(INFO_PLIST_FEATURES.iter().map(|rule| rule.1))
        .chain(EXTENSION_POINT_FEATURES.iter().map(|rule| rule.1));

    let unknown: Vec<_> = named.filter(|id| catalog.feature(&feature(id)).is_none()).collect();

    assert!(unknown.is_empty(), "{unknown:?}");
}
