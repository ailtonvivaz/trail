//! Physical Android Tools over the Session's adb route.

use trail_android::AndroidClipboardRestore;
use trail_base::{DeviceNamespace, TrailErrorCode};
use trail_device::{DeviceRestoreKey, DeviceRestoreLifetime};
use trail_diagnostics::{CrashEvidenceProvider, CrashWatchTarget};
use trail_runtime::SessionCallConfirmation;
use trail_session::SessionGenerationEvent;
use trail_tools::{
    AccessibilitySettingKey, AccessibilityToolProvider, ClipboardToolProvider, ToolCapabilityAvailability,
    ToolCapabilityId, ToolCapabilityStatus, ToolProvider,
};

use super::device_support::{DeviceFixture, PHONE_BOOT, PHONE_SERIAL, phone_provider};
use super::support::FakeAdb;
use crate::NETWORK_UNSUPPORTED_MESSAGE;

async fn catalog(fixture: &DeviceFixture) -> Vec<ToolCapabilityAvailability> {
    fixture.provider.capabilities(&fixture.context()).await.unwrap()
}

fn capability(catalog: &[ToolCapabilityAvailability], id: ToolCapabilityId) -> &ToolCapabilityAvailability {
    catalog.iter().find(|capability| capability.id == id).unwrap()
}

#[tokio::test]
async fn the_catalog_offers_the_shared_tools_and_none_of_the_emulator_only_ones() {
    use ToolCapabilityId::{
        Accessibility, AppData, Biometrics, Camera, Clipboard, Location, Logs, Performance, Permissions, Regional,
        ScreenReader,
    };
    let fixture = DeviceFixture::open().await;

    let catalog = catalog(&fixture).await;

    let ids: Vec<ToolCapabilityId> = catalog.iter().map(|capability| capability.id).collect();
    for id in [Logs, Performance, ScreenReader, Accessibility, Clipboard, Permissions, AppData, Regional, Location] {
        assert!(ids.contains(&id), "{id:?}");
    }
    for id in [Camera, Biometrics] {
        assert!(!ids.contains(&id), "{id:?}");
    }
    assert_eq!(capability(&catalog, Clipboard).status, ToolCapabilityStatus::Ready);
}

#[tokio::test]
async fn the_crash_watch_follows_the_session_the_phone_has_and_reads_the_apps_through_it() {
    let fixture = DeviceFixture::open().await;
    let device_id = fixture.context().device_id().clone();
    assert!(fixture.provider.requires_session());

    let error = fixture
        .provider
        .installed_applications(&CrashWatchTarget::new(device_id.clone(), Vec::new(), None))
        .await
        .unwrap_err();
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);

    let Some(SessionGenerationEvent::Ready(session)) = fixture.runtime.session_generations(&device_id).next().await
    else {
        panic!("expected the live generation");
    };
    let target = CrashWatchTarget::new(device_id, Vec::new(), Some(session));
    let applications = fixture.provider.installed_applications(&target).await.unwrap();
    let ids: Vec<&str> = applications.iter().map(|application| application.application_id.as_str()).collect();
    assert_eq!(ids, ["com.example.app"]);
}

#[tokio::test]
async fn network_offers_app_inspection_but_no_device_wide_proxy() {
    let fixture = DeviceFixture::open().await;

    let catalog = catalog(&fixture).await;

    let network = capability(&catalog, ToolCapabilityId::Network);
    assert_eq!(network.status, ToolCapabilityStatus::Ready);
    assert!(network.diagnostic.is_none());
    let operations: Vec<&str> = network.operations.iter().map(|operation| operation.id.as_str()).collect();
    assert_eq!(operations, ["clear", "configure", "inspect", "probe"]);
    for operation in &network.operations {
        if operation.id == "inspect" {
            assert_eq!(operation.status, ToolCapabilityStatus::Ready);
        } else {
            assert_eq!(operation.status, ToolCapabilityStatus::Unavailable);
            assert_eq!(operation.diagnostic.as_ref().unwrap().message, NETWORK_UNSUPPORTED_MESSAGE);
        }
    }
}

#[tokio::test]
async fn a_tool_reads_the_clipboard_through_the_sessions_runner() {
    let fixture = DeviceFixture::open().await;

    assert_eq!(fixture.provider.read_clipboard(&fixture.context()).await.unwrap(), "order 1234");
}

#[tokio::test]
async fn a_clipboard_write_without_confirmation_changes_and_records_nothing() {
    let fixture = DeviceFixture::open().await;

    let error = fixture.provider.write_clipboard("new text", &fixture.context()).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("effect"), Some("clipboard.write"));
    assert_eq!(fixture.provider.read_clipboard(&fixture.context()).await.unwrap(), "order 1234");
    assert!(fixture.entries().is_empty());
}

#[tokio::test]
async fn a_confirmed_clipboard_write_records_the_text_the_device_had() {
    let fixture = DeviceFixture::open().await;
    let context = fixture.context();

    SessionCallConfirmation::scope(true, fixture.provider.write_clipboard("first", &context)).await.unwrap();
    // Confirmed once per Session; the ledger keeps the first original.
    fixture.provider.write_clipboard("second", &context).await.unwrap();

    assert_eq!(fixture.provider.read_clipboard(&context).await.unwrap(), "second");
    let entry = fixture.entries().into_iter().next().unwrap();
    assert_eq!(entry.key, DeviceRestoreKey::CLIPBOARD_TEXT);
    assert_eq!(entry.lifetime, DeviceRestoreLifetime::Session);
    let original: AndroidClipboardRestore = serde_json::from_slice(&entry.original).unwrap();
    assert_eq!(original.text, "order 1234");
}

#[tokio::test]
async fn an_accessibility_change_without_confirmation_runs_no_command_and_records_nothing() {
    let fixture = DeviceFixture::open().await;

    let error = fixture
        .provider
        .apply_accessibility_setting(AccessibilitySettingKey::ReduceMotion, "on", &fixture.context())
        .await
        .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::ConfirmationRequired);
    assert_eq!(error.detail_value("effect"), Some("accessibility.settings.change"));
    assert!(fixture.entries().is_empty());
}

#[tokio::test]
async fn the_adb_target_is_the_session_generations_own_route_and_boot() {
    let fixture = DeviceFixture::open().await;
    let context = fixture.context();

    let instance = fixture.provider.require_instance(&context).await.unwrap();

    assert_eq!(instance.serial, PHONE_SERIAL);
    assert_eq!(instance.boot_identity, PHONE_BOOT);
    fixture.provider.confirm_instance(&instance, &context).await.unwrap();
}

#[tokio::test]
async fn a_route_that_reports_another_boot_fails_as_device_changed() {
    let fixture = DeviceFixture::open_with("another-boot", Some("/test/adb")).await;
    let context = fixture.context();

    assert!(fixture.provider.require_instance(&context).await.is_err());
    let error = fixture.provider.require_instance(&context).await.unwrap_err();

    assert!(matches!(error.code, TrailErrorCode::DeviceChanged | TrailErrorCode::SessionStale), "{:?}", error.code);
}

#[test]
fn the_provider_serves_the_physical_android_namespace() {
    let provider = phone_provider(Some("/test/adb"), FakeAdb::new());

    assert_eq!(ToolProvider::namespace(&provider), DeviceNamespace::AndroidDevice);
    assert_eq!(ToolProvider::provider_id(&provider), "android-device-tools");
}

#[tokio::test]
async fn without_adb_every_operation_is_unavailable() {
    let fixture = DeviceFixture::open_with(PHONE_BOOT, None).await;

    assert!(fixture.provider.require_instance(&fixture.context()).await.is_err());
    let catalog = catalog(&fixture).await;
    assert_eq!(capability(&catalog, ToolCapabilityId::Logs).status, ToolCapabilityStatus::Unavailable);
}
