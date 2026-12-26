use std::collections::HashSet;

use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::InputActionKind;
use trail_session::testing::RuntimeConformanceHarness;

use crate::fixture::AndroidHardeningFixture;

#[derive(Debug, Clone, Copy)]
enum AndroidClosedParitySlice {
    Session,
    Output,
    Input,
}

/// The closed parity slices stay Session-scoped on Android.
async fn closed_parity_matrix(slice: AndroidClosedParitySlice) {
    let fixture = AndroidHardeningFixture::new();
    let device_id = &fixture.device.device_id;

    match slice {
        AndroidClosedParitySlice::Session => {
            let result =
                RuntimeConformanceHarness::exercise_shared_lifecycle(&fixture.runtime, device_id).await.unwrap();
            assert_eq!(result.first_session_id, result.second_session_id);
            assert_eq!(result.generation, 1);
            let idle = result.final_snapshots.first().expect("the idle Session's snapshot");
            assert_eq!(idle.refcount, 0);
            assert!(idle.owners.is_empty());
            assert!(idle.claims.is_empty());
        }
        AndroidClosedParitySlice::Output => {
            let result = RuntimeConformanceHarness::exercise_output_slice(
                &fixture.runtime,
                device_id,
                AndroidHardeningFixture::APPLICATION_ID,
            )
            .await
            .unwrap();
            assert_eq!(result.screen.geometry, fixture.geometry);
            assert_eq!(result.screenshot.geometry, fixture.geometry);
            assert_eq!(result.perception.application_id, AndroidHardeningFixture::APPLICATION_ID);
            let element_ids: Vec<&str> =
                result.perception.elements.iter().map(|element| element.element_id.as_str()).collect();
            assert_eq!(element_ids, ["node-0", "node-1"]);
            let idle = result.final_snapshots.first().expect("the idle Session's snapshot");
            assert_eq!(idle.refcount, 0);
            assert!(idle.owners.is_empty());
        }
        AndroidClosedParitySlice::Input => {
            let result = RuntimeConformanceHarness::exercise_input_slice(
                &fixture.runtime,
                device_id,
                AndroidHardeningFixture::input_requests(),
            )
            .await
            .unwrap();
            let sequences: Vec<u64> = result.receipts.iter().map(|receipt| receipt.sequence).collect();
            assert_eq!(sequences, [1, 2]);
            let kinds: Vec<InputActionKind> = result.receipts.iter().map(|receipt| receipt.kind).collect();
            assert_eq!(kinds, [InputActionKind::Tap, InputActionKind::Back]);
            assert!(result.receipts.iter().all(|receipt| receipt.device_id == *device_id));
            let generations: HashSet<u64> = result.receipts.iter().map(|receipt| receipt.generation).collect();
            assert_eq!(generations, HashSet::from([1]));
            let idle = result.final_snapshots.first().expect("the idle Session's snapshot");
            assert_eq!(idle.refcount, 0);
            assert!(idle.owners.is_empty());
        }
    }

    assert_eq!(fixture.adapter.create_count(), 1);
    fixture.assert_drained().await;
}

#[tokio::test]
async fn closed_parity_device_and_session() {
    closed_parity_matrix(AndroidClosedParitySlice::Session).await;
}

#[tokio::test]
async fn closed_parity_output_and_perception() {
    closed_parity_matrix(AndroidClosedParitySlice::Output).await;
}

#[tokio::test]
async fn closed_parity_input() {
    closed_parity_matrix(AndroidClosedParitySlice::Input).await;
}

/// Invalidation fences stale Android access and advances exactly one generation.
#[tokio::test]
async fn invalidation_fences_generation() {
    let fixture = AndroidHardeningFixture::new();
    let device_id = &fixture.device.device_id;
    let first =
        fixture.runtime.open_session(device_id, &AndroidHardeningFixture::owner("generation-one")).await.unwrap();
    assert_eq!(first.access().generation(), 1);

    fixture.runtime.invalidate_session(
        device_id,
        TrailError::new(TrailErrorCode::DeviceChanged, "The Android hardening fixture advanced its boot identity."),
    );

    let stale = first.access().ping().await.expect_err("access from the retired generation is refused");
    assert_eq!(stale.code, TrailErrorCode::SessionStale);

    let replacement =
        fixture.runtime.open_session(device_id, &AndroidHardeningFixture::owner("generation-two")).await.unwrap();
    assert_eq!(replacement.access().generation(), 2);
    assert_ne!(replacement.access().session_id(), first.access().session_id());
    replacement.close();
    first.close();

    fixture.assert_drained().await;
}
