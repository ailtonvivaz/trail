//! Physical Android location Tool: confirmation, restore ledger, feeder.

use std::sync::Arc;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use trail_android_device::AndroidMockLocationRestore;
use trail_base::TrailErrorCode;
use trail_device::{DeviceRestoreEntry, DeviceRestoreKey, DeviceRestoreLedger, DeviceRestoreProcess};
use trail_location::{LocationCoordinates, LocationSessionAccess, LocationToolProvider};
use trail_runtime::SessionCallConfirmation;
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus, ToolProvider};

use super::device_support::{DeviceFixture, PHONE_BOOT, original_mock_location};

fn coordinates() -> LocationCoordinates {
    LocationCoordinates::new(-23.55, -46.63).unwrap()
}

fn moved() -> LocationCoordinates {
    LocationCoordinates::new(-22.9, -43.2).unwrap()
}

fn access(fixture: &DeviceFixture) -> Arc<dyn LocationSessionAccess> {
    Arc::new(fixture.context())
}

async fn confirmed_set(fixture: &DeviceFixture) {
    let access = access(fixture);
    SessionCallConfirmation::scope(true, fixture.provider.set_location(coordinates(), &access)).await.unwrap();
}

#[tokio::test]
async fn without_confirmation_nothing_runs() {
    let fixture = DeviceFixture::open().await;

    let error = fixture.provider.set_location(coordinates(), &access(&fixture)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("effect"), Some("location.simulate"));
    assert!(fixture.phone.events.lock().unwrap().is_empty());
    assert!(fixture.entries().is_empty());
}

#[tokio::test]
async fn the_original_is_in_the_ledger_before_the_device_is_touched() {
    let fixture = DeviceFixture::open().await;

    confirmed_set(&fixture).await;

    assert_eq!(*fixture.phone.events.lock().unwrap(), ["read", "simulate(ledger=1)"]);
    let entry = fixture.entries().into_iter().next().unwrap();
    assert_eq!(entry.key, DeviceRestoreKey::LOCATION_SIMULATION);
    let original: AndroidMockLocationRestore = serde_json::from_slice(&entry.original).unwrap();
    assert_eq!(original, original_mock_location());
}

#[tokio::test]
async fn a_second_set_in_the_session_moves_the_feeder_without_a_new_confirmation() {
    let fixture = DeviceFixture::open().await;
    confirmed_set(&fixture).await;

    fixture.provider.set_location(moved(), &access(&fixture)).await.unwrap();

    assert_eq!(*fixture.phone.simulated.lock().unwrap(), [coordinates().latitude, moved().latitude]);
}

#[tokio::test]
async fn clear_stops_the_simulation_and_forgets_the_restore_entry() {
    let fixture = DeviceFixture::open().await;
    confirmed_set(&fixture).await;

    fixture.provider.clear_location(&access(&fixture)).await.unwrap();

    assert_eq!(fixture.phone.events.lock().unwrap().last().map(String::as_str), Some("clear"));
    assert!(fixture.entries().is_empty());
}

#[tokio::test]
async fn clear_with_no_simulation_in_the_session_keeps_a_pending_entry() {
    let fixture = DeviceFixture::open().await;
    let original = serde_json::to_vec(&original_mock_location()).unwrap();
    let entry: DeviceRestoreEntry = serde_json::from_value(serde_json::json!({
        "key": DeviceRestoreKey::LOCATION_SIMULATION,
        "original": STANDARD.encode(original),
        "lifetime": "session",
        "owner": DeviceRestoreProcess::owner(),
        "sessionID": "earlier-session",
        "recordedAt": 0,
    }))
    .unwrap();
    let context = fixture.context();
    fixture.ledger.record(entry, context.device_id()).unwrap();

    fixture.provider.clear_location(&access(&fixture)).await.unwrap();

    assert_eq!(fixture.entries().len(), 1);
}

#[tokio::test]
async fn the_capability_is_ready_with_adb_for_all_three_operations() {
    let fixture = DeviceFixture::open().await;

    let catalog = fixture.provider.capabilities(&fixture.context()).await.unwrap();

    let location = catalog.iter().find(|capability| capability.id == ToolCapabilityId::Location).unwrap();
    assert_eq!(location.status, ToolCapabilityStatus::Ready);
    let operations: Vec<&str> = location.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(operations, ["clear", "current", "set"]);
    assert!(location.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
}

#[tokio::test]
async fn without_adb_the_capability_is_unavailable_with_the_host_diagnostic() {
    let fixture = DeviceFixture::open_with(PHONE_BOOT, None).await;

    let catalog = fixture.provider.capabilities(&fixture.context()).await.unwrap();

    let location = catalog.iter().find(|capability| capability.id == ToolCapabilityId::Location).unwrap();
    assert_eq!(location.status, ToolCapabilityStatus::Unavailable);
    assert!(location.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Unavailable));
    assert_eq!(
        location.diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str()),
        Some("android_adb_unavailable")
    );
}
