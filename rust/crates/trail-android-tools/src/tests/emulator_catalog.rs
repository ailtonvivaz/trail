//! The provider's identity and what its catalog says.

use trail_base::DeviceNamespace;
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
    let listed: Vec<_> = report.capabilities.iter().map(|capability| (capability.id, capability.status)).collect();
    use ToolCapabilityId::{
        Accessibility, AppData, Biometrics, Camera, Clipboard, Location, Logs, Network, Performance, Permissions,
        Regional, ScreenReader,
    };
    use ToolCapabilityStatus::{Degraded, Ready, Unavailable};
    assert_eq!(
        listed,
        [
            (Accessibility, Degraded),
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
