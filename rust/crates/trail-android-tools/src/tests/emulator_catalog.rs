//! The provider's identity and what its catalog says.

use std::sync::Arc;

use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_base::{DeviceNamespace, TrailErrorCode};
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus, ToolProvider};

use super::support::{Session, provider_without_sdk, toolbox};
use crate::AndroidToolsPolicy;

#[test]
fn provider_identity_does_not_need_android_host_tools() {
    let provider = provider_without_sdk();

    assert_eq!(ToolProvider::provider_id(&provider), "android-emulator-tools");
    assert_eq!(provider.namespace(), DeviceNamespace::AndroidEmulator);
    assert_eq!(provider.adb_executable_path, None);
    assert_eq!(
        provider.host_tool_diagnostic.map(|diagnostic| diagnostic.code),
        Some("android_host_tool_not_found".to_owned())
    );
}

#[test]
fn command_and_stream_deadlines_are_positive() {
    let policy = AndroidToolsPolicy::default();

    assert!(!policy.command_timeout.is_zero());
    assert!(!policy.stream_termination_timeout.is_zero());
}

#[tokio::test]
async fn the_catalog_lists_only_the_served_capabilities_and_probes_the_runner() {
    let session = Session::open().await;
    let toolbox = toolbox(provider_without_sdk());

    let report = toolbox.capabilities(session.handle.access()).await.unwrap();

    assert_eq!(report.provider_id, "android-emulator-tools");
    assert_eq!(report.device_id, *session.handle.access().device_id());
    assert_eq!(report.session_id, session.handle.access().session_id());
    assert_eq!(report.generation, session.handle.access().generation());
    let listed: Vec<_> = report.capabilities.iter().map(|capability| (capability.id, capability.status)).collect();
    use ToolCapabilityId::{
        Accessibility, AppData, Biometrics, Camera, Clipboard, Location, Logs, Network, Performance, Permissions,
        Regional, ScreenReader,
    };
    use ToolCapabilityStatus::{Ready, Unavailable};
    assert_eq!(
        listed,
        [
            (Accessibility, Unavailable),
            (AppData, Unavailable),
            (Biometrics, Unavailable),
            (Camera, Unavailable),
            (Clipboard, Ready),
            (Location, Unavailable),
            (Logs, Unavailable),
            (Network, Unavailable),
            (Performance, Unavailable),
            (Permissions, Unavailable),
            (Regional, Unavailable),
            (ScreenReader, Unavailable),
        ]
    );
}

trait MissingCapability: Send + Sync {}

#[tokio::test]
async fn borrowing_the_platform_connection_needs_the_live_lease_and_an_offered_capability() {
    let session = Session::open().await;
    let access = session.handle.access();
    let borrow = |connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move {
        connection.read_clipboard().await
    };

    let value = access.with_platform_connection(borrow).await.unwrap();
    assert_eq!(value, "seed");

    let missing = access
        .with_platform_connection(|_connection: Arc<dyn MissingCapability>| async move { Ok(()) })
        .await
        .unwrap_err();
    assert_eq!(missing.code, TrailErrorCode::CapabilityUnavailable);

    session.handle.close();
    let released = access.with_platform_connection(borrow).await.unwrap_err();
    assert_eq!(released.code, TrailErrorCode::SessionStale);
}
