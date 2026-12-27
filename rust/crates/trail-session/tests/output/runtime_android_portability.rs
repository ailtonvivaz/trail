//! An Android emulator goes through the same lifecycle, output and input paths as any device.

use std::collections::HashMap;
use std::sync::Arc;

use trail_base::{DeviceId, DeviceNamespace};
use trail_device::{DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState};
use trail_runtime::{
    DevicePhysicalOrientation, InputAction, InputActionKind, InputCompletionPolicy, PerceptionRole,
    PhysicalInputAction, PlatformActionResult, PlatformPerceptionNode, PlatformPerceptionObservation,
    PlatformScreenshot, ScreenGeometry, ScreenPixelSize,
};
use trail_session::testing::{FakeInputFixture, FakeOutputFixture, FakeSessionAdapter, RuntimeConformanceHarness};

use crate::output::helpers::{center_tap, png_header, rect, request};
use crate::output::support::runtime_with;

const APPLICATION_ID: &str = "com.example.app";

#[tokio::test]
async fn android_exercises_the_shared_r1_r3_capabilities_without_a_platform_branch() {
    let device_id = DeviceId::new(DeviceNamespace::AndroidEmulator, "emulator-5554").unwrap();
    let mut init = DeviceDescriptorInit::new(device_id.clone(), "Pixel", "Android 16", DeviceObservedState::Started, 1);
    init.boot_identity = Some("android-boot-conformance".to_owned());
    let device = DeviceDescriptor::new(init).unwrap();
    let geometry = ScreenGeometry::new(
        rect(0.0, 0.0, 50.0, 100.0),
        Some(ScreenPixelSize::new(100, 200).unwrap()),
        2.0,
        Some(DevicePhysicalOrientation::Portrait),
        None,
        None,
    )
    .unwrap();
    let screenshot = PlatformScreenshot::new(png_header(100, 200), geometry, "a".repeat(64)).unwrap();
    let root = PlatformPerceptionNode::new(
        0,
        None,
        PerceptionRole::Application,
        "android.view.View",
        geometry.viewport_in_screen_points,
        true,
    );
    let mut button = PlatformPerceptionNode::new(
        1,
        Some(0),
        PerceptionRole::Button,
        "android.widget.Button",
        rect(5.0, 10.0, 40.0, 20.0),
        true,
    );
    button.accessibility_identifier = Some("continue".to_owned());
    button.label = Some("Continue".to_owned());
    let perception = PlatformPerceptionObservation::new(APPLICATION_ID, geometry, vec![root, button]);
    let adapter = Arc::new(FakeSessionAdapter::with_fixtures(
        "fake-android-emulator",
        DeviceNamespace::AndroidEmulator,
        vec![device],
        Some(FakeOutputFixture::new(geometry, screenshot, HashMap::from([(APPLICATION_ID.to_owned(), perception)]))),
        Some(FakeInputFixture::with_result(PlatformActionResult {
            resolution: None,
            resolution_nanoseconds: 10,
            dispatch_nanoseconds: 20,
            touches: Vec::new(),
        })),
        None,
    ));
    let runtime = runtime_with(vec![adapter.clone()], 100).unwrap().runtime;

    let lifecycle = RuntimeConformanceHarness::exercise_shared_lifecycle(&runtime, &device_id).await.unwrap();
    assert_eq!(lifecycle.first_session_id, lifecycle.second_session_id);
    assert_eq!(lifecycle.generation, 1);
    assert_eq!(lifecycle.final_snapshots.first().map(|snapshot| snapshot.owners.is_empty()), Some(true));

    let output = RuntimeConformanceHarness::exercise_output_slice(&runtime, &device_id, APPLICATION_ID).await.unwrap();
    assert_eq!(output.screen.session_id, lifecycle.first_session_id);
    assert_eq!(output.screenshot.geometry, geometry);
    assert_eq!(output.perception.device_id, device_id);
    assert_eq!(output.perception.application_id, APPLICATION_ID);
    let element_ids: Vec<&str> = output.perception.elements.iter().map(|element| element.element_id.as_str()).collect();
    assert_eq!(element_ids, ["node-0", "node-1"]);

    let requests = vec![
        center_tap("00000000-0000-4000-8000-000000000001"),
        request(
            "00000000-0000-4000-8000-000000000002",
            InputAction::Physical(PhysicalInputAction::Back { best_effort: false }),
            InputCompletionPolicy::dispatch(),
        ),
    ];
    let input = RuntimeConformanceHarness::exercise_input_slice(&runtime, &device_id, requests).await.unwrap();
    let receipt_devices: Vec<&DeviceId> = input.receipts.iter().map(|receipt| &receipt.device_id).collect();
    assert_eq!(receipt_devices, [&device_id, &device_id]);
    assert_eq!(input.receipts.iter().map(|receipt| receipt.sequence).collect::<Vec<_>>(), [1, 2]);
    assert_eq!(
        input.receipts.iter().map(|receipt| receipt.kind).collect::<Vec<_>>(),
        [InputActionKind::Tap, InputActionKind::Back]
    );
    assert!(input.receipts.iter().all(|receipt| receipt.session_id == lifecycle.first_session_id));
    assert_eq!(input.final_snapshots.first().map(|snapshot| snapshot.owners.is_empty()), Some(true));
    assert_eq!(adapter.create_count(), 1);

    let shutdown = runtime.shutdown().await;
    assert_eq!(shutdown.cleanup_failures, Vec::new());
    assert!(adapter.resource_ledger().is_empty());
    assert!(runtime.session_snapshots().is_empty());
}
