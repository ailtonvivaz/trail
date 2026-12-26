use std::sync::Arc;
use std::time::{Duration, Instant};

use trail_base::TrailErrorCode;
use trail_tools::{
    CameraApplyTiming, CameraRuntimeState, CameraSourceFit, CameraSourceKind, CameraToolProvider,
    CameraTransactionDisposition, HostCameraAuthorizationState, HostCameraKind, ToolCapabilityId, ToolCapabilityStatus,
};

use super::camera_support::{
    BUILT_IN_ID, DESK_ID, FakeInventory, ProviderFixture, Target, UnansweredInventory, default_host_cameras,
    host_camera, inventory_entry, selection, webcam,
};
use super::support::{BOOT, FakeAdb, OTHER_BOOT, on_device, provider, provider_without_sdk};

fn staged(camera_back: Option<&'static str>) -> Target {
    Target::Staged { camera_back, scene: None }
}

#[test]
fn discovery_exposes_the_live_or_staged_behavior() {
    let capability = provider(FakeAdb::new()).camera_capability();

    assert_eq!(capability.id, ToolCapabilityId::Camera);
    assert_eq!(capability.status, ToolCapabilityStatus::Degraded);
    let operation = |id: &str| capability.operations.iter().find(|operation| operation.id == id).unwrap();
    let code = |id: &str| operation(id).diagnostic.as_ref().map(|diagnostic| diagnostic.code.as_str());
    assert_eq!(code("set"), Some("android_camera_set_cold_boot_conditional"));
    assert_eq!(code("clear"), Some("android_camera_clear_cold_boot_conditional"));
    assert_eq!(code("restart"), Some("android_camera_restart_reloads_scene"));
    for id in ["set", "preview", "confirm", "health", "restart"] {
        assert_eq!(operation(id).status, ToolCapabilityStatus::Degraded, "{id}");
    }
    assert_eq!(operation("host-cameras").status, ToolCapabilityStatus::Ready);
    assert_eq!(operation("codes").status, ToolCapabilityStatus::Unavailable);
}

#[test]
fn missing_host_tools_make_every_operation_unavailable() {
    let capability = provider_without_sdk().camera_capability();

    assert_eq!(capability.status, ToolCapabilityStatus::Unavailable);
    assert!(capability.diagnostic.is_some());
    assert!(
        capability.operations.iter().all(|operation| {
            operation.status == ToolCapabilityStatus::Unavailable && operation.diagnostic.is_some()
        })
    );
}

#[tokio::test]
async fn code_reading_is_typed_unavailable() {
    let fixture = ProviderFixture::new().await;

    let error = fixture.provider.read_camera_codes(&fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
}

#[tokio::test]
async fn the_catalog_maps_the_emulators_cameras_by_id_without_inventing_kind_or_grant() {
    let cameras = vec![
        host_camera("CAM-A", "FaceTime HD"),
        host_camera("CAM-B", "Desk View Camera"),
        host_camera("CAM-C", "Virtual Camera"),
    ];
    let target = Target::Live(trail_android_emulator::AndroidEmulatorCameraScene::Off);
    let fixture = ProviderFixture::with(target, cameras, None).await;
    let context = fixture.context();
    let source = webcam(Some("CAM-B"), CameraSourceFit::Contain);
    fixture.provider.set_camera_source(&selection(source), &context).await.unwrap();

    let catalog = fixture.provider.list_host_cameras(&context).await.unwrap();

    assert_eq!(catalog.authorization, HostCameraAuthorizationState::NotApplicable);
    let ids: Vec<_> = catalog.devices.iter().map(|device| device.id.as_str()).collect();
    assert_eq!(ids, ["CAM-A", "CAM-B", "CAM-C"]);
    assert!(
        catalog.devices.iter().all(|device| {
            device.supported && device.kind == HostCameraKind::Unknown && device.diagnostics.is_empty()
        })
    );
    let selected: Vec<_> = catalog.devices.iter().map(|device| device.selected).collect();
    assert_eq!(selected, [Some(false), Some(true), Some(false)]);
    let defaults: Vec<_> = catalog.devices.iter().map(|device| device.is_default).collect();
    assert_eq!(defaults, [Some(true), Some(false), Some(false)]);
    assert!(catalog.diagnostics.is_empty());
}

#[tokio::test]
async fn nothing_is_selected_while_the_camera_is_not_a_webcam() {
    let fixture = ProviderFixture::new().await;

    let catalog = fixture.provider.list_host_cameras(&fixture.context()).await.unwrap();

    let selected: Vec<_> = catalog.devices.iter().map(|device| device.selected).collect();
    assert_eq!(selected, [Some(false), Some(false)]);
}

#[tokio::test]
async fn the_catalog_joins_the_host_inventory_for_kind_and_grant() {
    let inventory = FakeInventory::new(
        HostCameraAuthorizationState::Authorized,
        None,
        vec![
            inventory_entry("BUILTIN-1", "FaceTime HD", HostCameraKind::BuiltIn),
            inventory_entry("VIRTUAL-1", "Virtual Camera", HostCameraKind::Virtual),
        ],
    );
    let cameras = vec![
        host_camera("BUILTIN-1", "FaceTime HD"),
        host_camera("VIRTUAL-1", "Virtual Camera"),
        host_camera("MISSING-1", "Gone Camera"),
    ];
    let target = Target::Live(trail_android_emulator::AndroidEmulatorCameraScene::Off);
    let fixture = ProviderFixture::with(target, cameras, Some(inventory.clone())).await;

    let catalog = fixture.provider.list_host_cameras(&fixture.context()).await.unwrap();

    assert_eq!(catalog.authorization, HostCameraAuthorizationState::Authorized);
    let kinds: Vec<_> = catalog.devices.iter().map(|device| device.kind).collect();
    assert_eq!(kinds, [HostCameraKind::BuiltIn, HostCameraKind::Virtual, HostCameraKind::Unknown]);
    assert_eq!(*inventory.requests.lock().unwrap(), 0);
}

#[tokio::test]
async fn a_staged_emulator_lists_the_host_inventory() {
    let inventory = FakeInventory::new(
        HostCameraAuthorizationState::Authorized,
        None,
        vec![inventory_entry("BUILTIN-1", "FaceTime HD", HostCameraKind::BuiltIn)],
    );
    let fixture = ProviderFixture::with(staged(None), default_host_cameras(), Some(inventory)).await;

    let catalog = fixture.provider.list_host_cameras(&fixture.context()).await.unwrap();

    assert_eq!(catalog.devices.len(), 1);
    assert_eq!(catalog.devices[0].id, "BUILTIN-1");
    assert_eq!(catalog.devices[0].kind, HostCameraKind::BuiltIn);
    assert_eq!(catalog.devices[0].is_default, Some(true));
    assert_eq!(fixture.control.host_camera_calls(), 0);
}

#[tokio::test]
async fn a_webcam_without_the_grant_warns_and_reads_unhealthy() {
    let inventory = FakeInventory::new(
        HostCameraAuthorizationState::NotDetermined,
        Some(HostCameraAuthorizationState::Authorized),
        Vec::new(),
    );
    let target = Target::Live(trail_android_emulator::AndroidEmulatorCameraScene::Off);
    let fixture = ProviderFixture::with(target, default_host_cameras(), Some(inventory.clone())).await;
    let context = fixture.context();
    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Contain);
    fixture.provider.set_camera_source(&selection(source), &context).await.unwrap();
    assert!(fixture.provider.camera_runtime_health(&context).await.unwrap().healthy);

    inventory.change(HostCameraAuthorizationState::Denied);
    let description = fixture.provider.describe_camera(&context).await.unwrap();

    assert_eq!(description.runtime.active_source.map(|source| source.kind), Some(CameraSourceKind::Webcam));
    assert!(description.warnings.iter().any(|w| w.code == "android_camera_host_authorization_denied"));
    assert!(!fixture.provider.camera_runtime_health(&context).await.unwrap().healthy);
}

#[tokio::test]
async fn a_refused_grant_fails_the_webcam_without_touching_the_emulator() {
    let inventory = FakeInventory::new(
        HostCameraAuthorizationState::NotDetermined,
        Some(HostCameraAuthorizationState::Denied),
        Vec::new(),
    );
    let target = Target::Live(trail_android_emulator::AndroidEmulatorCameraScene::Off);
    let fixture = ProviderFixture::with(target, default_host_cameras(), Some(inventory.clone())).await;
    let context = fixture.context();

    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Contain);
    let error = fixture.provider.set_camera_source(&selection(source), &context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("authorization"), Some("denied"));
    assert_eq!(*inventory.requests.lock().unwrap(), 1);
    assert!(fixture.control.set_calls().is_empty());
    let description = fixture.provider.describe_camera(&context).await.unwrap();
    assert_eq!(description.runtime.state, CameraRuntimeState::Off);
}

#[tokio::test]
async fn an_unanswered_prompt_answers_instead_of_holding_the_device() {
    let target = Target::Live(trail_android_emulator::AndroidEmulatorCameraScene::Off);
    let fixture = ProviderFixture::with(target, default_host_cameras(), Some(Arc::new(UnansweredInventory))).await;
    let started = Instant::now();

    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Contain);
    let error = fixture.provider.set_camera_source(&selection(source), &fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("host_camera_authorization_prompted"));
    // Without the grace the call never returns; the bound only covers a loaded test machine.
    assert!(started.elapsed() < Duration::from_secs(60));
    assert!(fixture.control.set_calls().is_empty());
}

#[tokio::test]
async fn the_catalog_keeps_the_emulators_own_failure() {
    let fixture = ProviderFixture::new().await;
    fixture.control.fail_host_camera_calls();

    let error = fixture.provider.list_host_cameras(&fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Internal);
}

#[tokio::test]
async fn a_live_set_switches_the_camera_across_the_provider() {
    let fixture = ProviderFixture::new().await;
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);

    let report =
        fixture.provider.set_camera_source(&selection(source.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source, Some(source));
    assert_eq!(fixture.control.scene_modes(), [format!("webcam:{DESK_ID}")]);
    let description = fixture.provider.describe_camera(&fixture.context()).await.unwrap();
    assert_eq!(description.applies_on, CameraApplyTiming::Immediate);
    assert!(description.requires_cold_boot.is_empty());
}

#[tokio::test]
async fn a_staged_restart_names_the_device_cold_boot() {
    let fixture = ProviderFixture::with(staged(None), default_host_cameras(), None).await;

    let error = fixture.provider.restart_camera_runtime(&fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("cold_boot_required"));
    assert_eq!(error.detail_value("requiredFlag"), Some("-camera-back virtualscene"));
    assert!(fixture.control.set_calls().is_empty());
    assert!(!fixture.adb.commands().iter().any(|command| command.arguments.contains(&"-avd".to_owned())));
}

#[tokio::test]
async fn a_live_restart_reloads_the_scene() {
    let fixture = ProviderFixture::new().await;
    let context = fixture.context();
    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Contain);
    fixture.provider.set_camera_source(&selection(source), &context).await.unwrap();

    fixture.provider.restart_camera_runtime(&context).await.unwrap();

    assert_eq!(fixture.control.scene_modes().len(), 2);
}

#[tokio::test]
async fn clear_revokes_a_pending_source_without_a_cold_boot() {
    let fixture = ProviderFixture::with(staged(None), default_host_cameras(), None).await;
    let context = fixture.context();
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);
    let prepared = fixture.provider.set_camera_source(&selection(source.clone()), &context).await.unwrap().report;
    assert_eq!(prepared.current.state, CameraRuntimeState::Pending);
    assert_eq!(prepared.current.pending_source, Some(source));

    let cleared = fixture.provider.clear_camera(&context).await.unwrap().report;

    assert_eq!(cleared.disposition, CameraTransactionDisposition::Committed);
    assert_eq!(cleared.previous.state, CameraRuntimeState::Pending);
    assert_eq!(cleared.current.state, CameraRuntimeState::Off);
    assert_eq!(cleared.current.pending_source, None);
    assert_eq!(cleared.current.application_id, None);
    assert_eq!(cleared.current.diagnostic, None);
}

#[tokio::test]
async fn clear_while_another_boots_webcam_shows_names_the_cold_boot() {
    let fixture = ProviderFixture::with(staged(Some("webcam0")), default_host_cameras(), None).await;

    let report = fixture.provider.clear_camera(&fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source.map(|source| source.kind), Some(CameraSourceKind::Webcam));
    let diagnostic = report.current.diagnostic.unwrap();
    assert!(diagnostic.code.ends_with("_requires_cold_boot"));
    assert!(diagnostic.fields.iter().any(|f| f.key == "requiredFlag" && f.value == "-camera-back virtualscene"));
}

#[tokio::test]
async fn a_boot_change_during_the_operation_is_rejected() {
    let fixture = ProviderFixture::new().await;
    fixture.adb.boot_identities(&[BOOT, OTHER_BOOT]);

    let error = fixture.provider.describe_camera(&fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::DeviceChanged);
    assert_eq!(error.detail_value("expectedBootIdentity"), Some(BOOT));
    assert_eq!(error.detail_value("actualBootIdentity"), Some(OTHER_BOOT));
    let boot_reads = on_device(&["shell", "cat", "/proc/sys/kernel/random/boot_id"]);
    assert_eq!(fixture.adb.count(&boot_reads), 2);
    fixture.session.assert_retired().await;
}

#[tokio::test]
async fn operations_are_fenced_to_the_active_session_lease() {
    let fixture = ProviderFixture::new().await;
    let context = fixture.context();
    fixture.session.handle.close();

    let error = fixture.provider.describe_camera(&context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::SessionStale);
    assert!(fixture.adb.commands().is_empty());
    assert_eq!(fixture.control.host_camera_calls(), 0);
}
