use std::sync::Arc;

use tempfile::TempDir;
use trail_daemon_services::{
    FilePhysicalDevicePreferencesStore, PhysicalDevicePreferences, PhysicalDevicePreferencesController,
    PhysicalDevicePreferencesStoring,
};
use trail_device::{LocalNetworkIntent, WirelessOnPlugPolicy};

fn preferences(turn_on_wireless_when_plugged: bool) -> PhysicalDevicePreferences {
    PhysicalDevicePreferences { turn_on_wireless_when_plugged, local_network_intent: false }
}

fn controller(
    directory: &TempDir,
    policy: &Arc<WirelessOnPlugPolicy>,
    intent: &Arc<LocalNetworkIntent>,
) -> PhysicalDevicePreferencesController {
    let store = Arc::new(FilePhysicalDevicePreferencesStore::new(directory.path()));
    PhysicalDevicePreferencesController::new(store, policy.clone(), intent.clone())
}

/// Lets the persistence task run until the intent is on disk.
async fn intent_saved(directory: &TempDir) -> bool {
    let reader = FilePhysicalDevicePreferencesStore::new(directory.path());
    for _ in 0..1000 {
        if reader.load().await.local_network_intent {
            return true;
        }
        tokio::task::yield_now().await;
    }
    false
}

#[tokio::test]
async fn no_file_means_the_defaults_wi_fi_on_plug_is_off() {
    let directory = TempDir::new().unwrap();
    let store = FilePhysicalDevicePreferencesStore::new(directory.path());

    assert_eq!(store.load().await, preferences(false));
}

#[tokio::test]
async fn saved_preferences_read_back_in_a_file_with_the_documented_key() {
    let directory = TempDir::new().unwrap();
    let store = FilePhysicalDevicePreferencesStore::new(directory.path());

    store.save(preferences(true)).await.unwrap();

    let reopened = FilePhysicalDevicePreferencesStore::new(directory.path());
    assert!(reopened.load().await.turn_on_wireless_when_plugged);
    assert_eq!(store.file(), directory.path().join("devices").join("preferences.json"));
    let text = std::fs::read_to_string(store.file()).unwrap();
    assert!(text.contains("\"turnOnWirelessWhenPlugged\" : true"));
}

#[tokio::test]
async fn a_corrupted_file_reads_as_off_instead_of_failing_and_the_next_save_repairs_it() {
    let directory = TempDir::new().unwrap();
    let store = FilePhysicalDevicePreferencesStore::new(directory.path());
    std::fs::create_dir_all(store.file().parent().unwrap()).unwrap();
    std::fs::write(store.file(), b"{ not json").unwrap();

    assert!(!store.load().await.turn_on_wireless_when_plugged);
    store.save(preferences(true)).await.unwrap();
    assert!(store.load().await.turn_on_wireless_when_plugged);
}

#[tokio::test]
async fn a_save_leaves_no_temporary_file_next_to_the_document() {
    let directory = TempDir::new().unwrap();
    let store = FilePhysicalDevicePreferencesStore::new(directory.path());

    store.save(preferences(true)).await.unwrap();
    store.save(preferences(false)).await.unwrap();

    let siblings: Vec<_> =
        std::fs::read_dir(store.file().parent().unwrap()).unwrap().map(|entry| entry.unwrap().file_name()).collect();
    assert_eq!(siblings, ["preferences.json"]);
}

#[tokio::test]
async fn the_controller_loads_the_file_into_the_policy_and_a_change_is_saved_applied_and_pushed() {
    let directory = TempDir::new().unwrap();
    let seed = FilePhysicalDevicePreferencesStore::new(directory.path());
    seed.save(preferences(true)).await.unwrap();
    let policy = Arc::new(WirelessOnPlugPolicy::new(false));
    let controller = controller(&directory, &policy, &Arc::new(LocalNetworkIntent::new(false)));

    controller.load().await;
    assert!(policy.is_enabled());

    let mut changes = controller.changes().await;
    let snapshot = changes.next().await.unwrap();
    assert!(snapshot.turn_on_wireless_when_plugged, "snapshot first");
    controller.set(false).await.unwrap();
    assert!(!changes.next().await.unwrap().turn_on_wireless_when_plugged);
    assert!(!policy.is_enabled());
    assert!(!seed.load().await.turn_on_wireless_when_plugged);
}

#[tokio::test]
async fn a_file_written_before_the_local_network_intent_existed_still_reads_with_the_intent_off() {
    let directory = TempDir::new().unwrap();
    let store = FilePhysicalDevicePreferencesStore::new(directory.path());
    std::fs::create_dir_all(store.file().parent().unwrap()).unwrap();
    std::fs::write(store.file(), br#"{"turnOnWirelessWhenPlugged":true}"#).unwrap();

    let loaded = store.load().await;

    assert!(loaded.turn_on_wireless_when_plugged);
    assert!(!loaded.local_network_intent);
}

#[tokio::test]
async fn turning_wi_fi_on_for_plugged_devices_grants_local_network_and_is_remembered() {
    let directory = TempDir::new().unwrap();
    let intent = Arc::new(LocalNetworkIntent::new(false));
    let policy = Arc::new(WirelessOnPlugPolicy::new(false));
    let first = controller(&directory, &policy, &intent);
    first.load().await;
    assert!(!intent.is_granted(), "loading preferences never asks for Local Network");

    first.set(true).await.unwrap();
    assert!(intent.is_granted());
    assert!(intent_saved(&directory).await);

    // The next daemon starts with the intent restored from the file.
    let restored = Arc::new(LocalNetworkIntent::new(false));
    let next = controller(&directory, &Arc::new(WirelessOnPlugPolicy::new(false)), &restored);
    next.load().await;
    assert!(restored.is_granted());
}

#[tokio::test]
async fn a_gesture_elsewhere_in_the_daemon_is_saved_by_the_controller() {
    let directory = TempDir::new().unwrap();
    let intent = Arc::new(LocalNetworkIntent::new(false));
    let first = controller(&directory, &Arc::new(WirelessOnPlugPolicy::new(false)), &intent);
    first.load().await;

    intent.grant();

    assert!(intent_saved(&directory).await);
}
