use std::path::Path;
use std::sync::Arc;

use trail_android_emulator::{AndroidEmulatorCameraScene, AndroidEmulatorEnvironmentFile};
use trail_base::TrailErrorCode;
use trail_tools::{
    CameraApplyTiming, CameraColdBootPolicy, CameraFrameGeometrySource, CameraFrameRect, CameraMutationOperation,
    CameraPreviewFormat, CameraPreviewOrigin, CameraPreviewRequest, CameraRuntimeState, CameraSource, CameraSourceFit,
    CameraSourceKind, CameraTransactionDisposition, HostCameraAuthorizationState, HostCameraKind,
};

use super::camera_support::{
    APPLICATION, BUILT_IN_ID, BarrierControl, CANVAS, DESK_ID, FakeInventory, RegistryFixture, SettableLocator, Target,
    default_host_cameras, host_camera, inventory_entry, sandbox, sandboxed_storage, selection, solid, webcam,
    webcam_scene,
};
use super::support::Session;
use crate::{
    AndroidCameraBackground::{Black, White},
    AndroidCameraEmulatorTarget, AndroidCameraPng, AndroidCameraRegistry, AndroidCameraSelectionStore,
};

fn png_request(max_width: Option<i64>) -> CameraPreviewRequest {
    CameraPreviewRequest::new(max_width, CameraPreviewFormat::Png).unwrap()
}

fn saved(fixture: &RegistryFixture) -> bool {
    AndroidCameraSelectionStore::new(&fixture.storage.data_directory)
        .load(fixture.context().device_id())
        .unwrap()
        .is_some()
}

#[tokio::test]
async fn a_live_emulator_describes_immediate_switching_and_measured_geometry() {
    let fixture = RegistryFixture::new().await;

    let description = fixture.registry.describe(&fixture.context()).await.unwrap();

    use CameraSourceKind::{Image, Video, Webcam};
    assert_eq!(description.supported_sources, [Image, Video, Webcam]);
    assert!(description.requires_cold_boot.is_empty());
    assert_eq!(description.fit_sources, [Image, Video]);
    assert!(description.mirror_sources.is_empty());
    assert_eq!(description.cold_boot_hint, None);
    assert_eq!(description.cold_boot_policy, CameraColdBootPolicy::Unsupported);
    assert_eq!(description.applies_on, CameraApplyTiming::Immediate);
    assert_eq!(description.preview_origin, Some(CameraPreviewOrigin::InjectedSource));
    let frame = description.frame.unwrap();
    assert_eq!(frame.source, CameraFrameGeometrySource::PlatformDictated);
    assert_eq!(frame.safe_area, Some(CameraFrameRect { x: 0, y: 0, width: 36, height: 48 }));
    assert_eq!(description.runtime.state, CameraRuntimeState::Off);
    assert!(description.warnings.is_empty());
}

#[tokio::test]
async fn a_staged_target_describes_the_cold_boot_every_source_needs() {
    let fixture = RegistryFixture::staged().await;

    let description = fixture.registry.describe(&fixture.context()).await.unwrap();

    assert_eq!(
        description.requires_cold_boot,
        [CameraSourceKind::Image, CameraSourceKind::Video, CameraSourceKind::Webcam]
    );
    assert_eq!(description.cold_boot_hint.as_deref(), Some("-camera-back virtualscene"));
    assert_eq!(description.cold_boot_policy, CameraColdBootPolicy::UserApprovalRequired);
    assert_eq!(description.applies_on, CameraApplyTiming::NextCameraOpen);
    assert_eq!(description.runtime.state, CameraRuntimeState::Off);
    assert!(description.warnings.is_empty());
}

#[tokio::test]
async fn a_live_image_applies_immediately_and_is_read_back() {
    let fixture = RegistryFixture::new().await;
    let source = fixture.image("input.png", Black);

    let report = fixture.registry.set_source(&selection(source.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.disposition, CameraTransactionDisposition::Committed);
    assert_eq!(report.previous.state, CameraRuntimeState::Off);
    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source, Some(source));
    assert_eq!(report.current.pending_source, None);
    assert_eq!(report.current.application_id.as_deref(), Some(APPLICATION));
    assert_eq!(report.current.diagnostic, None);
    let modes = fixture.control.scene_modes();
    assert_eq!(modes.len(), 1);
    let path = modes[0].strip_prefix("imagefile:").unwrap();
    assert!(fixture.storage.is_scene_image(path, fixture.context().device_id()));
    assert_eq!(AndroidCameraPng::dimensions(&std::fs::read(path).unwrap()), Some((CANVAS.width, CANVAS.height)));
    // The environment Trail sets is the whole file the Emulator replaces.
    assert_eq!(fixture.control.set_calls()[0].get("version").map(String::as_str), Some("1"));
    assert_eq!(fixture.control.shown_scene(), AndroidEmulatorCameraScene::Image { path: path.to_owned() });
}

#[tokio::test]
async fn a_different_image_gets_a_new_path_and_the_old_one_is_removed() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    for (name, background) in [("black.png", Black), ("white.png", White)] {
        let source = fixture.image(name, background);
        fixture.registry.set_source(&selection(source), &context).await.unwrap();
    }

    let modes = fixture.control.scene_modes();
    assert_eq!(modes.len(), 2);
    let first = modes[0].strip_prefix("imagefile:").unwrap();
    let second = modes[1].strip_prefix("imagefile:").unwrap();
    assert_ne!(first, second);
    assert!(!Path::new(first).exists());
    assert!(Path::new(second).exists());
    assert_eq!(fixture.control.shown_scene(), AndroidEmulatorCameraScene::Image { path: second.to_owned() });
}

#[tokio::test]
async fn a_live_video_applies_immediately_from_the_composed_file() {
    let fixture = RegistryFixture::new().await;
    let video = fixture.video(CameraSourceFit::Contain);

    let report = fixture.registry.set_source(&selection(video.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source, Some(video.clone()));
    let prepared = fixture.prepared_video().unwrap();
    assert_ne!(prepared.to_str(), video.path.as_deref());
    assert!(prepared.file_name().unwrap().to_string_lossy().starts_with("scene-video-"));
    assert!(prepared.exists());
    assert_eq!(*fixture.preparer.composed.lock().unwrap(), [CameraSourceFit::Contain]);
}

#[tokio::test]
async fn a_videos_fit_is_composed_into_a_new_file_and_an_earlier_choice_is_reused() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let mut paths = Vec::new();
    for fit in [CameraSourceFit::Contain, CameraSourceFit::Cover, CameraSourceFit::Contain] {
        fixture.registry.set_source(&selection(fixture.video(fit)), &context).await.unwrap();
        paths.push(fixture.prepared_video().unwrap());
    }

    assert_ne!(paths[0], paths[1]);
    assert_eq!(paths[2], paths[0]);
    assert_eq!(*fixture.preparer.composed.lock().unwrap(), [CameraSourceFit::Contain, CameraSourceFit::Cover]);
    assert!(paths[1].exists());
    let active = fixture.registry.describe(&context).await.unwrap().runtime.active_source.unwrap();
    assert_eq!(active, fixture.video(CameraSourceFit::Contain));
}

#[tokio::test]
async fn a_webcam_reads_cover() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();

    let requested = webcam(Some(DESK_ID), CameraSourceFit::Contain);
    let report = fixture.registry.set_source(&selection(requested), &context).await.unwrap().report;

    assert_eq!(report.current.active_source.unwrap().fit, CameraSourceFit::Cover);
    assert_eq!(fixture.control.scene_modes(), [format!("webcam:{DESK_ID}")]);
    let runtime = fixture.registry.describe(&context).await.unwrap().runtime;
    assert_eq!(runtime.active_source.unwrap().fit, CameraSourceFit::Cover);
}

#[tokio::test]
async fn a_video_file_that_is_gone_is_rejected_before_any_emulator_call() {
    let fixture = RegistryFixture::new().await;
    let gone = super::camera_support::file_source(
        CameraSourceKind::Video,
        &fixture.directory.path().join("gone.mp4"),
        CameraSourceFit::Contain,
    );

    let error = fixture.registry.set_source(&selection(gone), &fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("reason"), Some("source_file_unavailable"));
    assert!(fixture.control.set_calls().is_empty());
}

#[tokio::test]
async fn a_live_webcam_by_stable_id_applies_immediately() {
    let fixture = RegistryFixture::new().await;
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);

    let report = fixture.registry.set_source(&selection(source.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source, Some(source));
    assert_eq!(report.current.diagnostic, None);
    assert_eq!(fixture.control.scene_modes(), [format!("webcam:{DESK_ID}")]);
}

#[tokio::test]
async fn a_webcam_by_default_or_label_names_the_camera_it_opened() {
    for (requested, expected) in [(None, BUILT_IN_ID), (Some("webcam0"), BUILT_IN_ID), (Some("webcam1"), DESK_ID)] {
        let fixture = RegistryFixture::new().await;

        let source = webcam(requested, CameraSourceFit::Contain);
        let report = fixture.registry.set_source(&selection(source), &fixture.context()).await.unwrap().report;

        assert_eq!(fixture.control.scene_modes(), [format!("webcam:{expected}")]);
        assert_eq!(report.current.active_source.unwrap().webcam_id.as_deref(), Some(expected));
    }
}

#[tokio::test]
async fn an_unknown_webcam_is_unavailable_without_touching_the_emulator() {
    let fixture = RegistryFixture::new().await;
    for requested in ["webcam-missing", "webcam7"] {
        let source = webcam(Some(requested), CameraSourceFit::Cover);

        let error = fixture.registry.set_source(&selection(source), &fixture.context()).await.unwrap_err();

        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
        assert_eq!(error.detail_value("reason"), Some("webcam_unavailable"));
        assert_eq!(error.detail_value("webcamId"), Some(requested));
    }
    assert!(fixture.control.set_calls().is_empty());
    assert!(!saved(&fixture));
}

#[tokio::test]
async fn a_webcam_with_no_camera_connected_is_unavailable() {
    let fixture = RegistryFixture::with(Target::Live(AndroidEmulatorCameraScene::Off), Vec::new(), None).await;

    let source = webcam(None, CameraSourceFit::Cover);
    let error = fixture.registry.set_source(&selection(source), &fixture.context()).await.unwrap_err();

    assert_eq!(error.detail_value("reason"), Some("webcam_unavailable"));
    assert_eq!(error.detail_value("webcamId"), Some("default"));
    assert!(fixture.control.set_calls().is_empty());
}

#[tokio::test]
async fn live_clear_sets_the_black_scene_and_reads_off() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source.clone()), &context).await.unwrap();

    let report = fixture.registry.clear(&context).await.unwrap().report;

    assert_eq!(report.disposition, CameraTransactionDisposition::Committed);
    assert_eq!(report.previous.state, CameraRuntimeState::Active);
    assert_eq!(report.previous.active_source, Some(source));
    assert_eq!(report.current.state, CameraRuntimeState::Off);
    assert_eq!(report.current.active_source, None);
    assert_eq!(report.current.pending_source, None);
    assert_eq!(report.current.application_id, None);
    assert_eq!(report.current.diagnostic, None);
    assert_eq!(fixture.control.scene_modes().last().map(String::as_str), Some("color:#000000"));
    assert!(!saved(&fixture));
}

#[tokio::test]
async fn live_clear_of_an_image_drops_its_scene_image() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    fixture.registry.set_source(&selection(fixture.image("input.png", Black)), &context).await.unwrap();
    let path = fixture.control.scene_modes()[0].strip_prefix("imagefile:").unwrap().to_owned();

    fixture.registry.clear(&context).await.unwrap();

    assert!(!Path::new(&path).exists());
}

#[tokio::test]
async fn clearing_an_off_camera_is_unchanged() {
    let fixture = RegistryFixture::new().await;

    let report = fixture.registry.clear(&fixture.context()).await.unwrap().report;

    assert_eq!(report.disposition, CameraTransactionDisposition::Unchanged);
    assert_eq!(report.current.state, CameraRuntimeState::Off);
}

#[tokio::test]
async fn describe_reports_scenes_set_outside_trail_as_what_they_are() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let shown = |scene: AndroidEmulatorCameraScene| {
        fixture.control.show_outside_trail(&scene);
        fixture.registry.describe(&context)
    };

    let runtime = shown(webcam_scene(DESK_ID)).await.unwrap().runtime;
    assert_eq!(runtime.state, CameraRuntimeState::Active);
    assert_eq!(runtime.active_source.unwrap().webcam_id.as_deref(), Some(DESK_ID));
    assert_eq!(runtime.application_id, None);

    for (scene, kind, path) in [
        (AndroidEmulatorCameraScene::Video { path: "/media/qr.mp4".into() }, CameraSourceKind::Video, "/media/qr.mp4"),
        (
            AndroidEmulatorCameraScene::Image { path: "/media/room.png".into() },
            CameraSourceKind::Image,
            "/media/room.png",
        ),
    ] {
        let runtime = shown(scene).await.unwrap().runtime;
        let expected =
            CameraSource::new(kind, Some(path.to_owned()), None, CameraSourceFit::Contain, Some(false)).unwrap();
        assert_eq!(runtime.active_source, Some(expected));
    }

    let foreign = AndroidEmulatorCameraScene::Other { scene_mode: "scenefile:/room.obj".into() };
    let runtime = shown(foreign).await.unwrap().runtime;
    assert_eq!(runtime.state, CameraRuntimeState::Off);
    assert_eq!(runtime.active_source, None);
}

#[tokio::test]
async fn the_saved_selection_describes_the_scene_only_while_it_still_matches() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &context).await.unwrap();
    let runtime = fixture.registry.describe(&context).await.unwrap().runtime;
    assert_eq!(runtime.application_id.as_deref(), Some(APPLICATION));

    fixture.control.show_outside_trail(&webcam_scene(DESK_ID));
    let runtime = fixture.registry.describe(&context).await.unwrap().runtime;

    assert_eq!(runtime.active_source.unwrap().webcam_id.as_deref(), Some(DESK_ID));
    assert_eq!(runtime.application_id, None);
}

#[tokio::test]
async fn a_new_session_reads_the_same_device_truth_and_keeps_the_selection() {
    let fixture = RegistryFixture::new().await;
    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source.clone()), &fixture.context()).await.unwrap();
    let second = Session::open().await;

    let confirmation = fixture.registry.confirm(&second.context()).await.unwrap();

    assert!(confirmation.confirmed);
    assert_eq!(confirmation.runtime.active_source, Some(source));
    assert_eq!(confirmation.runtime.application_id.as_deref(), Some(APPLICATION));
}

#[tokio::test]
async fn a_staged_set_writes_the_environment_file_and_is_pending() {
    let fixture = RegistryFixture::staged().await;
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);

    let report = fixture.registry.set_source(&selection(source.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Pending);
    assert_eq!(report.current.active_source, None);
    assert_eq!(report.current.pending_source, Some(source));
    assert_eq!(report.current.application_id.as_deref(), Some(APPLICATION));
    let diagnostic = report.current.diagnostic.unwrap();
    assert_eq!(diagnostic.code, "android_camera_cold_boot_required");
    assert!(diagnostic.fields.iter().any(|f| f.key == "requiredFlag" && f.value == "-camera-back virtualscene"));
    assert_eq!(fixture.environment_file.scene(), Some(webcam_scene(DESK_ID)));
    assert!(fixture.control.set_calls().is_empty());
}

#[tokio::test]
async fn staged_webcams_resolve_through_the_host_inventory() {
    let inventory = FakeInventory::new(
        HostCameraAuthorizationState::Authorized,
        None,
        vec![
            inventory_entry("INV-1", "Inventory Cam", HostCameraKind::BuiltIn),
            inventory_entry("INV-2", "Second Cam", HostCameraKind::External),
        ],
    );
    let target = Target::Staged { camera_back: None, scene: None };
    let fixture = RegistryFixture::with(target, default_host_cameras(), Some(inventory)).await;

    let cameras = fixture.registry.host_cameras(&fixture.context()).await.unwrap();
    assert_eq!(cameras, [host_camera("INV-1", "Inventory Cam"), host_camera("INV-2", "Second Cam")]);
    assert_eq!(fixture.control.host_camera_calls(), 0);

    let source = webcam(Some("webcam1"), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &fixture.context()).await.unwrap();
    assert_eq!(fixture.environment_file.scene(), Some(webcam_scene("INV-2")));
}

#[tokio::test]
async fn live_host_cameras_come_from_the_emulator() {
    let fixture = RegistryFixture::new().await;

    let cameras = fixture.registry.host_cameras(&fixture.context()).await.unwrap();

    assert_eq!(cameras, default_host_cameras());
    assert_eq!(fixture.control.host_camera_calls(), 1);
}

#[tokio::test]
async fn a_staged_video_waits_for_the_cold_boot() {
    let fixture = RegistryFixture::staged().await;
    let video = fixture.video(CameraSourceFit::Contain);

    let report = fixture.registry.set_source(&selection(video.clone()), &fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Pending);
    assert_eq!(report.current.pending_source, Some(video));
    let Some(AndroidEmulatorCameraScene::Video { path }) = fixture.environment_file.scene() else {
        panic!("A staged video scene is expected");
    };
    assert!(Path::new(&path).file_name().unwrap().to_string_lossy().starts_with("scene-video-"));
}

#[tokio::test]
async fn a_boot_with_its_own_webcam_stays_active_while_the_next_scene_waits() {
    let target = Target::Staged { camera_back: Some("webcam0"), scene: None };
    let fixture = RegistryFixture::with(target, default_host_cameras(), None).await;
    let context = fixture.context();

    let before = fixture.registry.describe(&context).await.unwrap().runtime;
    assert_eq!(before.state, CameraRuntimeState::Active);
    assert_eq!(before.active_source, Some(webcam(Some("webcam0"), CameraSourceFit::Cover)));
    assert_eq!(before.diagnostic.unwrap().code, "android_camera_clear_requires_cold_boot");

    let video = fixture.video(CameraSourceFit::Contain);
    let report = fixture.registry.set_source(&selection(video.clone()), &context).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.active_source.unwrap().kind, CameraSourceKind::Webcam);
    assert_eq!(report.current.pending_source, Some(video));
    assert_eq!(report.current.diagnostic.unwrap().code, "android_camera_switch_requires_cold_boot");
}

#[tokio::test]
async fn a_staged_clear_while_the_boots_webcam_shows_asks_for_the_cold_boot() {
    let target = Target::Staged { camera_back: Some("webcam0"), scene: Some(webcam_scene(BUILT_IN_ID)) };
    let fixture = RegistryFixture::with(target, default_host_cameras(), None).await;

    let report = fixture.registry.clear(&fixture.context()).await.unwrap().report;

    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(report.current.pending_source, None);
    assert_eq!(report.current.diagnostic.unwrap().code, "android_camera_clear_requires_cold_boot");
    assert_eq!(fixture.environment_file.scene(), Some(AndroidEmulatorCameraScene::Off));
}

#[tokio::test]
async fn a_staged_clear_of_a_pending_scene_reads_off() {
    let fixture = RegistryFixture::staged().await;
    let context = fixture.context();
    let source = webcam(None, CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &context).await.unwrap();

    let report = fixture.registry.clear(&context).await.unwrap().report;

    assert_eq!(report.previous.state, CameraRuntimeState::Pending);
    assert_eq!(report.current.state, CameraRuntimeState::Off);
    assert_eq!(report.current.diagnostic, None);
    assert_eq!(fixture.environment_file.scene(), Some(AndroidEmulatorCameraScene::Off));
}

#[tokio::test]
async fn a_pending_source_activates_once_a_trail_boot_shows_it() {
    let fixture = RegistryFixture::staged().await;
    let context = fixture.context();
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source.clone()), &context).await.unwrap();
    let before = fixture.registry.confirm(&context).await.unwrap();
    assert!(!before.confirmed);
    assert_eq!(before.runtime.state, CameraRuntimeState::Pending);

    fixture.control.show_outside_trail(&webcam_scene(DESK_ID));
    fixture.locator.set(AndroidCameraEmulatorTarget::Live {
        control: fixture.control.clone(),
        environment_file: fixture.environment_file.clone(),
    });
    let after = fixture.registry.confirm(&context).await.unwrap();

    assert!(after.confirmed);
    assert_eq!(after.runtime.state, CameraRuntimeState::Active);
    assert_eq!(after.runtime.active_source, Some(source));
    assert_eq!(after.runtime.application_id.as_deref(), Some(APPLICATION));
}

#[tokio::test]
async fn a_failed_switch_saves_no_selection_and_leaves_the_camera_as_it_was() {
    let fixture = RegistryFixture::new().await;
    fixture.control.fail_sets();
    let context = fixture.context();

    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Cover);
    let error = fixture.registry.set_source(&selection(source), &context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Internal);
    assert!(!saved(&fixture));
    assert_eq!(fixture.control.shown_scene(), AndroidEmulatorCameraScene::Off);
    let runtime = fixture.registry.describe(&context).await.unwrap().runtime;
    assert_eq!(runtime.state, CameraRuntimeState::Off);
}

#[tokio::test]
async fn a_failed_image_switch_keeps_the_previous_scene_image() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    fixture.registry.set_source(&selection(fixture.image("black.png", Black)), &context).await.unwrap();
    let first = fixture.control.scene_modes()[0].strip_prefix("imagefile:").unwrap().to_owned();

    fixture.control.fail_sets();
    let white = fixture.image("white.png", White);
    fixture.registry.set_source(&selection(white), &context).await.unwrap_err();

    assert!(Path::new(&first).exists());
    assert_eq!(fixture.control.shown_scene(), AndroidEmulatorCameraScene::Image { path: first });
}

#[tokio::test]
async fn an_emulator_that_shows_another_scene_is_a_protocol_mismatch() {
    let fixture = RegistryFixture::new().await;
    fixture.control.report_instead(AndroidEmulatorCameraScene::Off);

    let source = webcam(Some(BUILT_IN_ID), CameraSourceFit::Cover);
    let error = fixture.registry.set_source(&selection(source), &fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ProtocolMismatch);
    assert!(error.retryable);
    assert_eq!(error.detail_value("requested"), Some(format!("webcam:{BUILT_IN_ID}").as_str()));
    assert_eq!(error.detail_value("shown"), Some("color:#000000"));
    assert!(!saved(&fixture));
}

#[tokio::test]
async fn a_live_restart_sends_the_current_scene_again() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &context).await.unwrap();

    let report = fixture.registry.restart(&context).await.unwrap().report;

    assert_eq!(report.operation, CameraMutationOperation::RestartRuntime);
    assert_eq!(report.disposition, CameraTransactionDisposition::Unchanged);
    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(fixture.control.scene_modes(), [format!("webcam:{DESK_ID}"), format!("webcam:{DESK_ID}")]);
}

#[tokio::test]
async fn a_staged_restart_needs_the_user_approved_cold_boot() {
    let fixture = RegistryFixture::staged().await;

    let error = fixture.registry.restart(&fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert!(error.retryable);
    assert_eq!(error.detail_value("reason"), Some("cold_boot_required"));
    assert_eq!(error.detail_value("requiredFlag"), Some("-camera-back virtualscene"));
    assert_eq!(error.detail_value("deviceId"), Some(fixture.context().device_id().as_str()));
    assert!(fixture.control.set_calls().is_empty());
}

#[tokio::test]
async fn release_leaves_the_source_as_it_is() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let source = webcam(Some(DESK_ID), CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &context).await.unwrap();

    let report = fixture.registry.release(&context).await.unwrap().report;

    assert_eq!(report.operation, CameraMutationOperation::ReleaseRuntime);
    assert_eq!(report.disposition, CameraTransactionDisposition::Unchanged);
    assert_eq!(report.previous, report.current);
    assert_eq!(report.current.state, CameraRuntimeState::Active);
    assert_eq!(fixture.control.scene_modes().len(), 1);
}

#[tokio::test]
async fn health_reports_the_grounded_state() {
    let fixture = RegistryFixture::new().await;

    let health = fixture.registry.health(&fixture.context()).await.unwrap();

    assert!(health.healthy);
    assert_eq!(health.runtime.state, CameraRuntimeState::Off);
}

#[tokio::test]
async fn a_suspended_stale_session_cannot_overwrite_a_newer_owner() {
    let directory = sandbox();
    let (old_session, new_session) = (Session::open().await, Session::open().await);
    let barrier = Arc::new(BarrierControl::default());
    let locator = SettableLocator::new(AndroidCameraEmulatorTarget::Live {
        control: barrier.clone(),
        environment_file: AndroidEmulatorEnvironmentFile::new(directory.path()),
    });
    let registry = AndroidCameraRegistry::with_storage(sandboxed_storage(directory.path()), locator);
    let (old, new) = (old_session.context(), new_session.context());
    assert!(old.session_id() != new.session_id() || old.generation() != new.generation());

    let old_grounding = tokio::spawn({
        let (registry, old) = (registry.clone(), old.clone());
        async move { registry.describe(&old).await }
    });
    barrier.wait_for_invocations(1).await;
    let new_grounding = tokio::spawn(async move { registry.describe(&new).await });
    barrier.wait_for_invocations(2).await;

    barrier.resume(1, &webcam_scene(BUILT_IN_ID));
    assert_eq!(new_grounding.await.unwrap().unwrap().runtime.state, CameraRuntimeState::Active);
    barrier.resume(0, &AndroidEmulatorCameraScene::Off);
    assert_eq!(old_grounding.await.unwrap().unwrap_err().code, TrailErrorCode::SessionStale);
}

#[tokio::test]
async fn preview_returns_the_composed_image_with_a_positive_scaled_safe_area() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    fixture.registry.set_source(&selection(fixture.image("input.png", Black)), &context).await.unwrap();

    let frame = fixture.registry.preview(&png_request(Some(1)), &context).await.unwrap().frame.unwrap();

    assert_eq!(frame.format, CameraPreviewFormat::Png);
    assert_eq!(frame.origin, CameraPreviewOrigin::InjectedSource);
    assert_eq!((frame.width, frame.height), (1, 1));
    assert_eq!((frame.safe_area.width, frame.safe_area.height), (1, 1));
    let full = fixture.registry.preview(&png_request(None), &context).await.unwrap().frame.unwrap();
    assert_eq!((full.width, full.height), (CANVAS.width, CANVAS.height));
}

#[tokio::test]
async fn a_staged_image_previews_while_pending() {
    let fixture = RegistryFixture::staged().await;
    let context = fixture.context();
    fixture.registry.set_source(&selection(fixture.image("input.png", Black)), &context).await.unwrap();

    let frame = fixture.registry.preview(&png_request(None), &context).await.unwrap().frame.unwrap();

    assert_eq!(frame.width, CANVAS.width);
}

#[tokio::test]
async fn a_video_previews_its_prepared_first_frame() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    let video = fixture.video(CameraSourceFit::Contain);
    fixture.registry.set_source(&selection(video), &context).await.unwrap();

    let frame = fixture.registry.preview(&png_request(None), &context).await.unwrap().frame.unwrap();

    assert_eq!((frame.width, frame.height), (CANVAS.width, CANVAS.height));
    assert_eq!(frame.safe_area.width, CANVAS.safe_area().width);
    assert_eq!(*fixture.preparer.posters.lock().unwrap(), [fixture.prepared_video().unwrap()]);
}

#[tokio::test]
async fn a_webcam_and_an_empty_camera_have_no_frame() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    assert_eq!(fixture.registry.preview(&png_request(None), &context).await.unwrap().frame, None);

    let source = webcam(None, CameraSourceFit::Cover);
    fixture.registry.set_source(&selection(source), &context).await.unwrap();

    assert_eq!(fixture.registry.preview(&png_request(None), &context).await.unwrap().frame, None);
}

#[tokio::test]
async fn preview_rejects_a_png_with_a_corrupt_payload() {
    let fixture = RegistryFixture::new().await;
    let context = fixture.context();
    fixture.registry.set_source(&selection(fixture.image("input.png", Black)), &context).await.unwrap();
    let mut png = solid(CANVAS.width, CANVAS.height, White);
    let payload = png.windows(4).position(|window| window == b"IDAT").unwrap() + 4;
    png[payload] ^= 0xFF;
    std::fs::write(fixture.registry.source_url(context.device_id()).unwrap(), png).unwrap();

    let error = fixture.registry.preview(&png_request(None), &context).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("reason"), Some("png_decode_failed"));
}

#[tokio::test]
async fn jpeg_preview_is_a_typed_unavailable_format() {
    let fixture = RegistryFixture::new().await;
    let request = CameraPreviewRequest::new(None, CameraPreviewFormat::Jpeg).unwrap();

    let error = fixture.registry.preview(&request, &fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("format"), Some("jpeg"));
}
