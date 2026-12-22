use std::collections::BTreeSet;
use std::sync::Arc;
use std::time::SystemTime;

use tempfile::TempDir;
use trail_daemon_services::DaemonSimulatorProfileStore;
use trail_device::{
    SimulatorFeatureId, SimulatorFeatureNotice, SimulatorFeatureNoticeOrigin, SimulatorProfileConfig,
    SimulatorProfileConfiguring, SimulatorProfileSettings,
};

fn feature(name: &str) -> SimulatorFeatureId {
    SimulatorFeatureId::new(name)
}

fn seeded(directory: &TempDir, slim: bool) -> DaemonSimulatorProfileStore {
    let seed = SimulatorProfileConfig { is_slim_enabled: slim, ..Default::default() };
    DaemonSimulatorProfileStore::with(directory.path(), seed, Arc::new(SystemTime::now))
}

fn offer(name: &str, action: &str) -> SimulatorFeatureNotice {
    let origin = SimulatorFeatureNoticeOrigin::Action { name: action.to_owned() };
    SimulatorFeatureNotice::new(feature(name), origin)
}

fn reasons(settings: &SimulatorProfileSettings) -> Vec<&str> {
    settings.enablement_reasons.iter().map(|entry| entry.reason.as_str()).collect()
}

#[tokio::test]
async fn a_trail_never_told_anything_uses_what_its_environment_seeded() {
    let directory = TempDir::new().unwrap();

    assert!(seeded(&directory, true).configuration().await.is_slim_enabled);
}

#[tokio::test]
async fn what_a_surface_changes_is_on_disk_before_the_answer_comes_back() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());

    store.set_slim(true, None).await.unwrap();
    store.set_feature(feature("photos-library"), true, "action:addmedia", "SIM-A").await.unwrap();

    // A second daemon, the same answers.
    let settings = seeded(&directory, false).settings("SIM-A").await;
    assert!(settings.is_slim_enabled);
    assert_eq!(settings.enabled_features, BTreeSet::from([feature("photos-library")]));
    assert_eq!(reasons(&settings), ["action:addmedia"]);
}

#[tokio::test]
async fn a_feature_turned_on_for_one_device_stays_on_for_its_next_boot_and_only_for_it() {
    let directory = TempDir::new().unwrap();
    let store = seeded(&directory, true);

    let widgets = feature("widgets-live-activities");
    store.set_feature(widgets.clone(), true, "app:com.example.app", "SIM-A").await.unwrap();

    assert_eq!(store.settings("SIM-A").await.enabled_features, BTreeSet::from([widgets]));
    assert!(store.settings("SIM-B").await.enabled_features.is_empty());
}

#[tokio::test]
async fn turning_a_feature_back_off_forgets_why_it_had_been_turned_on() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());
    let photos = feature("photos-library");
    store.set_feature(photos.clone(), true, "action:addmedia", "SIM-A").await.unwrap();

    let settings = store.set_feature(photos.clone(), false, "user", "SIM-A").await.unwrap();

    assert!(settings.enabled_features.is_empty());
    assert_eq!(settings.disabled_features, BTreeSet::from([photos]));
    assert!(settings.enablement_reasons.is_empty());
}

#[tokio::test]
async fn slim_can_be_turned_off_for_one_device_without_touching_the_rest() {
    let directory = TempDir::new().unwrap();
    let store = seeded(&directory, true);

    store.set_slim(false, Some("SIM-A")).await.unwrap();

    assert!(!store.settings("SIM-A").await.is_slim_enabled);
    assert!(store.settings("SIM-B").await.is_slim_enabled);
}

#[tokio::test]
async fn resetting_a_device_gives_it_back_the_global_profile() {
    let directory = TempDir::new().unwrap();
    let store = seeded(&directory, true);
    store.set_slim(false, Some("SIM-A")).await.unwrap();

    let settings = store.reset_device("SIM-A").await.unwrap();

    assert!(settings.is_slim_enabled);
    assert!(settings.enabled_features.is_empty());
}

#[tokio::test]
async fn choosing_a_devices_whole_set_replaces_it_and_answers_the_offers_it_covers() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());
    store.raise_notice(offer("push", "openurl"), "SIM-A").await.unwrap();
    store.set_feature(feature("photos-library"), true, "earlier", "SIM-A").await.unwrap();

    let push = BTreeSet::from([feature("push")]);
    let settings = store.set_device_features(true, push.clone(), "every feature on", "SIM-A").await.unwrap();

    assert!(settings.is_slim_enabled);
    assert_eq!(settings.enabled_features, push);
    assert_eq!(reasons(&settings), ["every feature on"]);
    assert!(store.notices("SIM-A").await.is_empty());
    // SIM-B keeps the global settings: none of SIM-A's features.
    assert!(store.settings("SIM-B").await.enabled_features.is_empty());
}

#[tokio::test]
async fn the_wallpaper_gallery_goes_with_a_devices_wallpaper_stopped_while_it_is_off() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());
    store.set_slim(true, None).await.unwrap();

    let wallpaper = feature(SimulatorProfileSettings::WALLPAPER_FEATURE);
    store.set_feature(wallpaper, true, "user", "SIM-A").await.unwrap();

    assert!(store.settings("SIM-A").await.keeps_wallpaper_gallery());
    assert!(!store.settings("SIM-B").await.keeps_wallpaper_gallery());
}

#[tokio::test]
async fn the_same_offer_is_not_made_twice_and_a_feature_already_on_is_never_offered() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());
    let notice = offer("photos-library", "addmedia");

    store.raise_notice(notice.clone(), "SIM-A").await.unwrap();
    store.raise_notice(notice.clone(), "SIM-A").await.unwrap();
    assert_eq!(store.notices("SIM-A").await.len(), 1);

    store.set_feature(feature("photos-library"), true, "action:addmedia", "SIM-A").await.unwrap();
    assert!(store.notices("SIM-A").await.is_empty());

    store.raise_notice(notice, "SIM-A").await.unwrap();
    assert!(store.notices("SIM-A").await.is_empty());
}

#[tokio::test]
async fn an_offer_can_be_dismissed_without_turning_anything_on() {
    let directory = TempDir::new().unwrap();
    let store = DaemonSimulatorProfileStore::new(directory.path());
    store.raise_notice(offer("photos-library", "addmedia"), "SIM-A").await.unwrap();

    store.clear_notice(&feature("photos-library"), "SIM-A").await.unwrap();

    assert!(store.notices("SIM-A").await.is_empty());
    assert!(store.settings("SIM-A").await.enabled_features.is_empty());
}

#[tokio::test]
async fn a_document_trail_cannot_read_costs_the_defaults_not_a_boot() {
    let directory = TempDir::new().unwrap();
    let store = seeded(&directory, true);
    std::fs::write(store.file(), b"not json").unwrap();

    assert!(store.configuration().await.is_slim_enabled);
}

#[tokio::test(flavor = "multi_thread")]
async fn two_surfaces_changing_different_devices_keep_both_edits() {
    let directory = TempDir::new().unwrap();
    let store = Arc::new(DaemonSimulatorProfileStore::new(directory.path()));

    let edits: Vec<_> = (0..8)
        .map(|index| {
            let store = store.clone();
            tokio::spawn(async move {
                let reason = format!("action:{index}");
                store.set_feature(feature("push"), true, &reason, &format!("SIM-{index}")).await
            })
        })
        .collect();
    for edit in edits {
        edit.await.unwrap().unwrap();
    }

    let config = store.configuration().await;
    assert_eq!(config.devices.len(), 8);
    let push = BTreeSet::from([feature("push")]);
    assert!(config.devices.values().all(|device| device.enabled_features == push));
}
