use std::fs;
use std::time::Duration;

use trail_base::EventStream;

use crate::{IosSimulatorApplicationInventoryWatcher, IosSimulatorRegionalWatcher};

async fn signaled(stream: &mut EventStream<()>, within: Duration) -> bool {
    tokio::time::timeout(within, stream.next()).await.is_ok_and(|value| value.is_some())
}

const SOON: Duration = Duration::from_secs(5);
const QUIET: Duration = Duration::from_millis(300);

#[tokio::test]
async fn the_inventory_watch_moves_down_to_the_bundle_folder_as_it_appears() {
    let device = tempfile::tempdir().unwrap();
    let mut changes = IosSimulatorApplicationInventoryWatcher::changes_in(device.path());
    let bundles = device.path().join("data/Containers/Bundle/Application");

    fs::create_dir_all(&bundles).unwrap();
    assert!(signaled(&mut changes, SOON).await);

    fs::create_dir(bundles.join("installed")).unwrap();
    assert!(signaled(&mut changes, SOON).await);
}

#[tokio::test]
async fn only_the_global_preferences_count_as_a_regional_change() {
    let device = tempfile::tempdir().unwrap();
    let preferences = device.path().join("data/Library/Preferences");
    fs::create_dir_all(&preferences).unwrap();
    let mut changes = IosSimulatorRegionalWatcher::changes_in(device.path());

    fs::write(preferences.join("com.example.app.plist"), b"x").unwrap();
    assert!(!signaled(&mut changes, QUIET).await);

    fs::write(preferences.join("next"), b"x").unwrap();
    fs::rename(preferences.join("next"), preferences.join(".GlobalPreferences.plist")).unwrap();
    assert!(signaled(&mut changes, SOON).await);
}
