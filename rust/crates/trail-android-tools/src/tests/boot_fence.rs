//! A Session never gets results from another boot of the device.

use std::sync::Arc;

use trail_base::TrailErrorCode;
use trail_location::{LocationAppliedProvenance, LocationCoordinates};

use super::support::{BOOT, FakeAdb, FakeControl, OTHER_BOOT, Session, provider, provider_with, toolbox};

#[tokio::test]
async fn the_sessions_boot_identity_fences_resolution_and_retires_the_generation() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[OTHER_BOOT]);
    let session = Session::open().await;
    let provider = provider(adb);

    let error = provider.require_instance(&session.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(error.detail_value("expectedBootIdentity"), Some(BOOT));
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    session.assert_retired().await;
}

#[tokio::test]
async fn a_location_change_is_not_published_across_boots() {
    let adb = FakeAdb::new();
    adb.boot_identities(&[BOOT, OTHER_BOOT]);
    let control = Arc::new(FakeControl::default());
    let session = Session::open().await;
    let toolbox = toolbox(provider_with(adb, Some(control.clone())));
    let coordinates = LocationCoordinates::new(-23.55, -46.63).unwrap();

    let error = toolbox
        .set_location(coordinates, None, LocationAppliedProvenance::Direct, session.handle.access())
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(*control.gps_sets.lock().unwrap(), [(-23.55, -46.63)]);
    session.assert_retired().await;
}
