use std::time::Duration;

use crate::runtime_watcher::IosSimulatorRuntimeWatcher;

async fn signalled(stream: &mut trail_base::EventStream<()>) -> bool {
    tokio::time::timeout(Duration::from_secs(5), stream.next()).await.is_ok_and(|value| value.is_some())
}

#[tokio::test]
async fn a_folder_that_appears_and_an_entry_added_to_it_are_both_signalled() {
    let root = tempfile::tempdir().unwrap();
    let images = root.path().join("Images");
    let mut changes = IosSimulatorRuntimeWatcher::changes(vec![images.clone()], Duration::from_millis(20));
    std::fs::create_dir(&images).unwrap();
    std::fs::write(images.join("images.plist"), b"a").unwrap();
    assert!(signalled(&mut changes).await);
    std::fs::write(images.join("runtime.dmg"), b"b").unwrap();
    assert!(signalled(&mut changes).await);
}
