//! The provider's identity and what its catalog says.

use std::sync::Arc;

use trail_android::tooling::{HostEnvironment, HostPlatform};
use trail_android_emulator::{AndroidEmulatorAdapter, AndroidEmulatorAdapterHost, AndroidEmulatorConfiguration};
use trail_android_runner::AndroidRunnerClipboardToolsConnection;
use trail_base::{DeviceNamespace, TrailErrorCode};
use trail_device::HostToolchainEvidence;
use trail_session::SessionAdapter;
use trail_tools::{ToolCapabilityId, ToolCapabilityStatus, ToolProvider};

use super::support::{FakeAdb, Session, on_device, output, provider_without_sdk, toolbox};
use crate::{AndroidEmulatorPlatform, AndroidToolsPolicy};

#[test]
fn provider_identity_does_not_need_android_host_tools() {
    let provider = provider_without_sdk();

    assert_eq!(ToolProvider::provider_id(&provider), "android-emulator-tools");
    assert_eq!(provider.namespace(), DeviceNamespace::AndroidEmulator);
    assert_eq!(provider.adb_executable_path(), None);
    assert_eq!(
        provider.host_tool_diagnostic().map(|diagnostic| diagnostic.code),
        Some("android_host_tool_not_found".to_owned())
    );
}

#[tokio::test]
async fn sdk_installed_after_startup_enables_network_on_the_existing_provider() {
    // Regression test for https://github.com/ailtonvivaz/trail/issues/155
    let home = tempfile::tempdir().unwrap();
    let root = home.path();
    let mut environment = HostEnvironment::new(
        [("HOME", root.to_str().unwrap()), ("LOCALAPPDATA", root.to_str().unwrap())],
        HostPlatform::current(),
    );
    environment.package_manager_directories.clear();
    let sdk =
        if cfg!(target_os = "macos") { root.join("Library/Android/sdk") } else { root.join("Android").join("Sdk") };
    let host = AndroidEmulatorAdapterHost {
        configuration: AndroidEmulatorConfiguration::new(root, root, root),
        environment,
        ..Default::default()
    };
    let runner = FakeAdb::new();
    let adapter = AndroidEmulatorAdapter::from_host(host, runner.clone(), root.join("avd"));
    let provider = AndroidEmulatorPlatform::provider(adapter.clone());
    let tools = toolbox(provider.clone());
    assert_eq!(provider.network_capability().status, ToolCapabilityStatus::Unavailable);

    let adb = sdk.join("platform-tools").join(trail_host::process::executable_name("adb"));
    let emulator = sdk.join("emulator").join(trail_host::process::executable_name("emulator"));
    for path in [&adb, &emulator] {
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, []).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
        }
    }
    std::fs::write(sdk.join("platform-tools/source.properties"), "Pkg.Revision=37.0.1\n").unwrap();
    assert_eq!(
        adapter.host_toolchain_evidence().await,
        Some(HostToolchainEvidence::new("known_location", sdk.to_string_lossy(), "37.0.1"))
    );
    // A second SDK search would now fail. Tools must use the adapter's published resolution.
    std::fs::remove_file(emulator).unwrap();
    let session = Session::open().await;
    let identity = on_device(&["shell", "id"]);
    runner.script(identity.clone(), [output("uid=0(root)")]);
    let restarted = tools.prepare_network_proxy(session.handle.access()).await.unwrap();
    assert!(!restarted);
    assert_eq!(provider.adb_executable_path(), Some(adb.as_path()));
    assert_eq!(provider.host_tool_diagnostic(), None);
    assert_eq!(provider.network_capability().status, ToolCapabilityStatus::Degraded);
    assert_eq!(
        runner.arguments(),
        [
            vec!["devices".to_owned(), "-l".to_owned()],
            on_device(&["emu", "avd", "name"]),
            on_device(&["shell", "getprop", "sys.boot_completed"]),
            on_device(&["shell", "cat", "/proc/sys/kernel/random/boot_id"]),
            on_device(&["shell", "getprop", "ro.build.flavor"]),
            on_device(&["shell", "getprop", "ro.product.name"]),
            on_device(&["shell", "getprop", "ro.product.system.name"]),
            identity,
        ]
    );
    assert!(runner.commands().iter().all(|command| command.executable == adb));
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
    let borrow =
        |connection: Arc<dyn AndroidRunnerClipboardToolsConnection>| async move { connection.read_clipboard().await };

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
