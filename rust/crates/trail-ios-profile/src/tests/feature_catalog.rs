use trail_device::SimulatorFeatureId;

use super::support::*;
use crate::{SimulatorFeatureCatalog, SimulatorProfileRequest, SimulatorProfileResolution};

/// Jobs that are useless, or noisy, without another job of the same feature.
const CONSUMER_PROVIDER_PAIRS: [(&str, &str); 9] = [
    ("com.apple.chronod", "com.apple.navd"),
    ("com.apple.liveactivitiesd", "com.apple.chronod"),
    ("com.apple.assetsd.nebulad", "com.apple.assetsd"),
    ("com.apple.medialibraryd", "com.apple.assetsd"),
    ("com.apple.mediaanalysisd.service", "com.apple.mediaanalysisd"),
    ("com.apple.spotlightknowledged.updater", "com.apple.spotlightknowledged"),
    ("com.apple.fitcore.session", "com.apple.fitcore"),
    ("com.apple.contacts.postersyncd", "com.apple.contactsd"),
    ("com.apple.ids_simd", "com.apple.identityservicesd"),
];

fn catalog() -> SimulatorFeatureCatalog {
    SimulatorFeatureCatalog::bundled().unwrap()
}

fn resolve(enabled: &[&str]) -> SimulatorProfileResolution {
    let request = SimulatorProfileRequest { enabled_features: features(enabled), ..Default::default() };
    catalog().resolve(&request, None)
}

fn disables(resolution: &SimulatorProfileResolution, label: &str) -> bool {
    resolution.desired_disabled_labels.iter().any(|known| known == label)
}

fn ids<'a>(features: impl IntoIterator<Item = &'a SimulatorFeatureId>) -> Vec<&'a str> {
    features.into_iter().map(SimulatorFeatureId::as_str).collect()
}

#[test]
fn the_shipped_catalog_loads() {
    let catalog = catalog();

    assert_eq!(catalog.version, 2);
    assert!(!catalog.features.is_empty());
    assert!(catalog.supports_runtime_build("24B114"));
    assert!(catalog.supports_runtime_build("24B91014"));
    assert!(catalog.supports_runtime_build("24C64"));
    assert!(!catalog.supports_runtime_build("24C1"));
}

#[test]
fn no_feature_claims_a_label_trail_may_never_touch() {
    let catalog = catalog();

    let claimed: Vec<_> = catalog.cataloged_labels().into_iter().filter(|label| catalog.is_excluded(label)).collect();

    assert!(claimed.is_empty(), "{claimed:?}");
}

#[test]
fn the_list_follows_the_catalog_order_and_hidden_ones_come_after() {
    let catalog = catalog();

    assert_eq!(
        ids(catalog.listed_features().into_iter().map(|feature| &feature.id)),
        [
            "push",
            "universal-links",
            "widgets-live-activities",
            "photos-library",
            "safari-browsing",
            "contacts",
            "calendar-reminders",
            "wallet-apple-pay",
            "tracking-transparency",
            "storekit",
            "health-home-fitness",
            "game-center",
            "icloud-sync",
            "apple-account",
            "maps-apple",
            "now-playing",
            "siri-intelligence",
            "spotlight",
            "keyboard-intelligence",
            "family-screen-time",
            "app-attest",
            "calling-callkit",
            "wallpaper",
        ]
    );
    let hidden = catalog.features.iter().filter(|feature| feature.hidden);
    assert_eq!(
        hidden.map(|feature| feature.id.clone()).collect::<std::collections::BTreeSet<_>>(),
        features(&[
            "telemetry-diagnostics",
            "system-extras",
            "photos-analysis",
            "continuity-connectivity",
            "mail-exchange",
            "messaging-facetime",
            "apple-apps-content",
            "region-assets",
        ])
    );
    let device = catalog.features.iter().filter(|feature| feature.is_device_feature);
    assert_eq!(ids(device.map(|feature| &feature.id)), ["keyboard-intelligence", "wallpaper"]);
}

#[test]
fn game_center_is_its_own_feature_and_gamed_is_never_touched() {
    let catalog = catalog();

    assert_eq!(catalog.feature(&feature("game-center")).unwrap().labels, strings(&["com.apple.gamesaved"]));
    let content = catalog.feature(&feature("apple-apps-content")).unwrap();
    assert!(!content.labels.iter().any(|label| label == "com.apple.gamesaved"));
    assert!(catalog.is_excluded("com.apple.gamed"));
    assert!(catalog.is_excluded("com.apple.DeviceConfigurationAgent"));
}

#[test]
fn a_feature_carries_its_own_providers() {
    let catalog = catalog();

    for (consumer, provider) in CONSUMER_PROVIDER_PAIRS {
        let owners: Vec<_> =
            catalog.features.iter().filter(|feature| feature.labels.iter().any(|label| label == consumer)).collect();
        assert!(!owners.is_empty(), "no feature owns {consumer}");
        for owner in owners {
            assert!(
                owner.labels.iter().any(|label| label == provider),
                "{} has {consumer} without {provider}",
                owner.id
            );
        }
    }
}

#[test]
fn nothing_turned_on_means_everything_off() {
    let resolution = resolve(&[]);

    assert_eq!(resolution.desired_disabled_labels, catalog().cataloged_labels().into_iter().collect::<Vec<_>>());
    assert!(resolution.enabled_features.is_empty());
}

#[test]
fn every_listed_feature_on_leaves_the_hidden_ones_off() {
    let listed = catalog().listed_feature_ids();
    let request = SimulatorProfileRequest { enabled_features: listed.clone(), ..Default::default() };

    let resolution = catalog().resolve(&request, None);

    assert!(disables(&resolution, "com.apple.triald"));
    assert!(!disables(&resolution, "com.apple.apsd"));
    assert_eq!(resolution.enabled_features.into_iter().collect::<std::collections::BTreeSet<_>>(), listed);
}

#[test]
fn a_hidden_feature_cannot_be_turned_on() {
    let resolution = resolve(&["telemetry-diagnostics"]);

    assert!(disables(&resolution, "com.apple.triald"));
    assert!(!resolution.enabled_features.contains(&feature("telemetry-diagnostics")));
}

#[test]
fn a_label_shared_with_an_enabled_feature_stays_loaded() {
    let keyboard = resolve(&["keyboard-intelligence"]);
    assert!(!disables(&keyboard, "com.apple.mobileassetd"));
    assert!(disables(&keyboard, "com.apple.countryd"));

    let maps = resolve(&["maps-apple"]);
    assert!(!disables(&maps, "com.apple.navd"));
}

#[test]
fn turning_a_feature_on_turns_on_what_it_depends_on() {
    let resolution = resolve(&["widgets-live-activities"]);

    assert_eq!(resolution.features_forced_on_by_dependency, vec![feature("wallpaper")]);
    assert!(!disables(&resolution, "com.apple.PosterBoard"));
    assert!(!disables(&resolution, "com.apple.chronod"));
}

#[test]
fn keep_labels_win_over_the_profile() {
    let request = SimulatorProfileRequest { keep_labels: set(&["com.apple.apsd"]), ..Default::default() };

    assert!(!disables(&catalog().resolve(&request, None), "com.apple.apsd"));
}

#[test]
fn a_label_the_runtime_has_no_job_for_is_reported() {
    let mut available = catalog().cataloged_labels();
    available.remove("com.apple.apsd");

    let resolution = catalog().resolve(&SimulatorProfileRequest::default(), Some(&available));

    assert_eq!(resolution.missing_in_runtime, strings(&["com.apple.apsd"]));
    assert!(!disables(&resolution, "com.apple.apsd"));
}

#[test]
fn an_unknown_feature_is_reported() {
    let resolution = resolve(&["time-travel"]);

    assert_eq!(resolution.unknown_features, vec![feature("time-travel")]);
    assert!(!resolution.enabled_features.contains(&feature("time-travel")));
}

#[test]
fn a_feature_turned_off_by_hand_beats_one_turned_on() {
    let request = SimulatorProfileRequest {
        enabled_features: features(&["push"]),
        disabled_features: features(&["push"]),
        ..Default::default()
    };

    let resolution = catalog().resolve(&request, None);

    assert!(disables(&resolution, "com.apple.apsd"));
    assert!(resolution.disabled_features.contains(&feature("push")));
}

#[test]
fn a_malformed_catalog_is_an_error() {
    assert!(SimulatorFeatureCatalog::decode(br#"{"version": 1}"#).is_err());
}

/// What Trail reads the screen and drives a device with is never a profile's to turn off.
#[test]
fn what_trail_runs_on_is_out_of_reach() {
    let catalog = catalog();
    let needed = [
        "com.apple.AccessibilityUIServer",
        "com.apple.accessibility.axassetsd",
        "com.apple.accessibility.axremoted",
        "com.apple.accessibility.heard",
        "com.apple.accessibility.axAuditDaemon.deviceservice",
        "com.apple.assistivetouchd",
        "com.apple.testmanagerd",
        "com.apple.SpringBoard",
        "com.apple.runningboardd",
        "com.apple.installd",
        "com.apple.mobile.installd",
        "com.apple.lsd",
        "com.apple.notifyd",
        "com.apple.distnoted",
        "com.apple.distnoted.xpc.daemon",
        "com.apple.pasteboard.pasted",
        "com.apple.tccd",
        "com.apple.CoreSimulatorBridge",
    ];

    let cataloged = catalog.cataloged_labels();
    for label in needed {
        assert!(catalog.is_excluded(label), "{label} must stay out of every profile");
        assert!(!cataloged.contains(label), "{label} is claimed by a feature");
    }
    assert!(catalog.is_excluded("com.apple.accessibility.anything-added-later"));
    assert!(cataloged.iter().all(|label| !label.starts_with("com.apple.accessibility.")));
}
