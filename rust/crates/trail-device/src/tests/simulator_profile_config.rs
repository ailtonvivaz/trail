use std::collections::BTreeSet;

use time::OffsetDateTime;

use crate::{
    SimulatorFeatureEnablement, SimulatorFeatureId, SimulatorFeatureNotice,
    SimulatorFeatureNoticeOrigin, SimulatorProfileCondition, SimulatorProfileConfig,
    SimulatorProfileConfiguring, SimulatorProfileDeviceConfig, SimulatorProfileSettings,
    SimulatorProfileState, StaticSimulatorProfileConfiguration,
};

fn features(names: &[&str]) -> BTreeSet<SimulatorFeatureId> {
    names
        .iter()
        .map(|&name| SimulatorFeatureId::new(name))
        .collect()
}

fn slim() -> SimulatorProfileConfig {
    SimulatorProfileConfig {
        is_slim_enabled: true,
        ..SimulatorProfileConfig::default()
    }
}

fn with_device(
    mut config: SimulatorProfileConfig,
    device: SimulatorProfileDeviceConfig,
) -> SimulatorProfileConfig {
    config.devices.insert("SIM-A".into(), device);
    config
}

#[test]
fn a_device_with_nothing_of_its_own_follows_the_global_profile() {
    let settings = slim().settings("SIM-A");
    assert!(settings.is_slim_enabled);
    assert!(settings.enabled_features.is_empty());
    assert!(!settings.keeps_wallpaper_gallery());
}

#[test]
fn a_devices_own_say_wins_over_the_global_one() {
    let device = SimulatorProfileDeviceConfig {
        is_slim_enabled: Some(false),
        ..Default::default()
    };
    let config = with_device(slim(), device);
    let settings = config.settings("SIM-A");
    assert!(!settings.is_slim_enabled);
    assert!(settings.keeps_wallpaper_gallery());
    assert!(config.settings("SIM-B").is_slim_enabled);
}

#[test]
fn the_wallpaper_gallery_goes_with_the_wallpaper_feature() {
    assert!(!slim().settings("SIM-A").keeps_wallpaper_gallery());
    let device = SimulatorProfileDeviceConfig {
        enabled_features: features(&[SimulatorProfileSettings::WALLPAPER_FEATURE]),
        ..Default::default()
    };
    assert!(
        with_device(slim(), device)
            .settings("SIM-A")
            .keeps_wallpaper_gallery()
    );
    assert!(
        SimulatorProfileConfig::stock()
            .settings("SIM-B")
            .keeps_wallpaper_gallery()
    );
}

#[test]
fn a_feature_turned_on_for_a_device_beats_a_global_disable() {
    let global = SimulatorProfileConfig {
        disabled_features: features(&["photos-library"]),
        ..slim()
    };
    let device = SimulatorProfileDeviceConfig {
        enabled_features: features(&["photos-library"]),
        ..Default::default()
    };
    let config = with_device(global, device);
    let settings = config.settings("SIM-A");
    assert_eq!(settings.enabled_features, features(&["photos-library"]));
    assert!(settings.disabled_features.is_empty());
    assert_eq!(
        config.settings("SIM-B").disabled_features,
        features(&["photos-library"])
    );
}

#[test]
fn kept_labels_add_up() {
    let labels = |names: &[&str]| {
        names
            .iter()
            .map(|&name| name.to_owned())
            .collect::<BTreeSet<_>>()
    };
    let global = SimulatorProfileConfig {
        keep_labels: labels(&["com.apple.apsd"]),
        ..slim()
    };
    let device = SimulatorProfileDeviceConfig {
        keep_labels: labels(&["com.apple.triald"]),
        ..Default::default()
    };
    assert_eq!(
        with_device(global, device).settings("SIM-A").keep_labels,
        labels(&["com.apple.apsd", "com.apple.triald"])
    );
}

#[test]
fn enablement_reasons_travel_with_the_devices_settings() {
    let device = SimulatorProfileDeviceConfig {
        enabled_features: features(&["photos-library"]),
        enablement_reasons: vec![SimulatorFeatureEnablement::new(
            SimulatorFeatureId::new("photos-library"),
            "action:addmedia",
        )],
        ..Default::default()
    };
    let settings = with_device(slim(), device).settings("SIM-A");
    let reasons: Vec<_> = settings
        .enablement_reasons
        .iter()
        .map(|e| e.reason.as_str())
        .collect();
    assert_eq!(reasons, ["action:addmedia"]);
}

#[test]
fn the_default_slims_every_simulator() {
    assert!(SimulatorProfileConfig::default().is_slim_enabled);
    assert!(
        SimulatorProfileConfig::default()
            .settings("SIM-A")
            .is_slim_enabled
    );
    let empty: SimulatorProfileConfig = serde_json::from_str("{}").unwrap();
    assert!(empty.is_slim_enabled);
}

#[test]
fn a_config_reads_back_the_same() {
    let device = SimulatorProfileDeviceConfig {
        enabled_features: features(&["push"]),
        notices: vec![SimulatorFeatureNotice {
            feature: SimulatorFeatureId::new("photos-library"),
            origin: SimulatorFeatureNoticeOrigin::Action {
                name: "addmedia".into(),
            },
            raised_at: OffsetDateTime::from_unix_timestamp(1_790_000_000).unwrap(),
        }],
        ..Default::default()
    };
    let config = with_device(slim(), device);
    let decoded: SimulatorProfileConfig =
        serde_json::from_str(&serde_json::to_string(&config).unwrap()).unwrap();
    assert_eq!(decoded, config);
}

#[test]
fn a_document_with_presets_still_reads_without_them() {
    let json =
        r#"{"isSlimEnabled": true, "preset": "lean", "devices": {"SIM-A": {"preset": "minimal"}}}"#;
    let config: SimulatorProfileConfig = serde_json::from_str(json).unwrap();
    assert!(config.is_slim_enabled);
    assert!(config.settings("SIM-A").is_slim_enabled);
    assert!(!config.settings("SIM-A").keeps_wallpaper_gallery());
}

#[test]
fn a_platform_the_mechanism_does_not_cover_says_stock() {
    assert_eq!(
        SimulatorProfileState::unmanaged().condition,
        SimulatorProfileCondition::Stock
    );
    assert!(
        SimulatorProfileState::unmanaged()
            .desired_disabled
            .is_empty()
    );
}

#[tokio::test]
async fn a_read_only_config_refuses_a_change() {
    let configuration = StaticSimulatorProfileConfiguration::new(slim());
    assert!(configuration.settings("SIM-A").await.is_slim_enabled);
    assert!(configuration.set_slim(false, None).await.is_err());
}
