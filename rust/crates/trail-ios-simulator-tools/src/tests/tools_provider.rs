use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use async_trait::async_trait;
use tempfile::TempDir;
use trail_base::{DeviceNamespace, TrailErrorCode, TrailResult};
use trail_ios_accessibility::{
    IosSimulatorAccessibilityInspecting, IosSimulatorGuestAccessibilitySettingsControlling,
    IosSimulatorHostAccessibilitySettingsControlling,
};
use trail_ios_hooks::IosSimulatorHooksCoordinator;
use trail_ios_toolchain::SimulatorCommand;
use trail_location::{LocationAppliedProvenance, LocationAppliedState, LocationCoordinates, LocationMutation};
use trail_runtime::{NormalizedPoint, ScreenGeometry, ScreenPoint, ScreenRect};
use trail_tools::{
    AccessibilityNode, AccessibilityNodeInit, AccessibilitySettingKey, AccessibilitySettingState,
    AccessibilitySettingsCatalog, AccessibilitySettingsReadMode, AccessibilityTreeOptions, BiometricMatchOutcome,
    BiometricModality, ClipboardContract, NormalizedRect, ToolCapabilityAvailability, ToolCapabilityId,
    ToolCapabilityStatus, ToolProvider, ToolSessionContext,
};

use crate::IosSimulatorToolsProvider;
use crate::tests::support::{ScriptedExecutor, Session, configuration, guest_services, success, toolbox, words};

const UDID: &str = "TOOLS-TEST";

fn provider(data: &TempDir, executor: Arc<ScriptedExecutor>) -> IosSimulatorToolsProvider {
    IosSimulatorToolsProvider::new(configuration(data.path(), "/usr/bin/xcrun"), executor)
}

/// Keeps the clipboard and the biometric enrollment the commands write.
fn recording_executor() -> Arc<ScriptedExecutor> {
    let mut enrolled = false;
    let mut clipboard = String::new();
    ScriptedExecutor::new(move |command: &SimulatorCommand| {
        let arguments = &command.arguments;
        if let Some(index) = arguments.iter().position(|a| a == "-s") {
            enrolled = arguments[index + 2] == "1";
        }
        if arguments.starts_with(&words(&["devicectl", "device", "pasteboard", "copy"]))
            && let Some(input) = &command.standard_input
        {
            clipboard = String::from_utf8_lossy(input).into_owned();
        }
        Ok(if arguments.starts_with(&words(&["devicectl", "device", "pasteboard", "paste"])) {
            success(&clipboard)
        } else if arguments.iter().any(|a| a == "-g") {
            success(if enrolled { "1\n" } else { "0\n" })
        } else {
            success("")
        })
    })
}

#[tokio::test]
async fn location_set_and_clear_use_exact_bounded_simctl_commands() {
    let data = TempDir::new().unwrap();
    let executor = ScriptedExecutor::silent();
    let toolbox = toolbox(provider(&data, executor.clone()));
    let session = Session::open(UDID).await;
    let access = session.access();
    let coordinates = LocationCoordinates::new(-23.55052, -46.633308).unwrap();

    let set = toolbox.set_location(coordinates, None, LocationAppliedProvenance::Direct, &access).await.unwrap();
    let after_set = toolbox.current_location(&access).await.unwrap();
    let clear = toolbox.clear_location(&access).await.unwrap();
    let after_clear = toolbox.current_location(&access).await.unwrap();

    assert_eq!(set.mutation, LocationMutation::Set);
    assert_eq!(set.coordinates, Some(coordinates));
    assert_eq!(
        after_set.state,
        LocationAppliedState::Set {
            coordinates,
            provenance: LocationAppliedProvenance::Direct,
            revision: 1,
            place: None
        }
    );
    assert_eq!(clear.mutation, LocationMutation::Clear);
    assert_eq!(clear.coordinates, None);
    assert_eq!(
        after_clear.state,
        LocationAppliedState::Cleared { provenance: LocationAppliedProvenance::Direct, revision: 2 }
    );
    let command = |arguments: &[&str]| {
        SimulatorCommand::new("/usr/bin/xcrun", arguments.iter().copied()).output_limit_bytes(64 * 1_024)
    };
    assert_eq!(
        executor.commands(),
        [
            command(&["simctl", "location", UDID, "set", "-23.55052,-46.633308"]),
            command(&["simctl", "location", UDID, "clear"]),
        ]
    );
}

#[tokio::test]
async fn unknown_location_is_typed_unavailable_and_runs_no_command() {
    let data = TempDir::new().unwrap();
    let executor = ScriptedExecutor::silent();
    let toolbox = toolbox(provider(&data, executor.clone()));
    let session = Session::open(UDID).await;
    let access = session.access();

    let error = toolbox.current_location(&access).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    let detail = |key: &str| error.details.iter().find(|d| d.key == key).map(|d| d.value.as_str());
    assert_eq!(detail("deviceId"), Some(session.device_id.as_str()));
    assert_eq!(detail("sessionId"), Some(access.session_id()));
    assert_eq!(detail("capability"), Some("location"));
    assert_eq!(detail("operation"), Some("current"));
    assert_eq!(detail("state"), Some("unknown"));
    assert!(executor.commands().is_empty());
}

struct RecordingInspector {
    observed: Mutex<Vec<ScreenPoint>>,
    label: &'static str,
    identifier: Option<&'static str>,
    frame: Option<ScreenRect>,
}

impl RecordingInspector {
    fn new(label: &'static str, identifier: Option<&'static str>, frame: Option<ScreenRect>) -> Arc<Self> {
        Arc::new(Self { observed: Mutex::default(), label, identifier, frame })
    }
}

#[async_trait]
impl IosSimulatorAccessibilityInspecting for RecordingInspector {
    async fn capture_tree(&self, _: &str, _: ScreenGeometry) -> TrailResult<Vec<AccessibilityNode>> {
        let node = |index, parent_index, depth, role: &str, label: &str| {
            AccessibilityNode::new(AccessibilityNodeInit {
                index,
                parent_index,
                depth,
                role: Some(role.to_owned()),
                label: Some(label.to_owned()),
                ..Default::default()
            })
        };
        Ok(vec![node(0, None, 0, "AXApplication", "Root")?, node(1, Some(0), 1, "AXButton", "Continue")?])
    }

    async fn hit_test_batch(
        &self,
        _: &str,
        points: &[ScreenPoint],
        _: ScreenGeometry,
    ) -> TrailResult<Vec<Option<AccessibilityNode>>> {
        *self.observed.lock().unwrap() = points.to_vec();
        points
            .iter()
            .map(|_| {
                AccessibilityNode::new(AccessibilityNodeInit {
                    role: Some("AXButton".to_owned()),
                    label: Some(self.label.to_owned()),
                    identifier: self.identifier.map(str::to_owned),
                    frame_in_screen_points: self.frame,
                    ..Default::default()
                })
                .map(Some)
            })
            .collect()
    }
}

/// The fake Session's screen: 100 by 200 points.
async fn screen_session() -> Session {
    Session::open_with_screen(UDID).await
}

#[tokio::test]
async fn accessibility_tree_and_hit_test_keep_the_sessions_geometry() {
    let data = TempDir::new().unwrap();
    let inspector = RecordingInspector::new("Continue", None, None);
    let mut provider = provider(&data, ScriptedExecutor::silent());
    provider.accessibility.inspector = inspector.clone();
    let toolbox = toolbox(provider);
    let session = screen_session().await;
    let access = session.access();

    let tree = toolbox.accessibility_tree(&AccessibilityTreeOptions::default(), &access).await.unwrap();
    let text = serde_json::to_string(&tree.document).unwrap();
    assert!(text.contains("Root") && text.contains("Continue"), "{text}");

    let point = NormalizedPoint::new(0.25, 0.75).unwrap();
    let hit = toolbox.accessibility_hit_test(point, &access).await.unwrap();
    assert_eq!(hit.node.and_then(|node| node.label).as_deref(), Some("Continue"));
    assert_eq!(hit.point, point);
    assert_eq!(*inspector.observed.lock().unwrap(), [ScreenPoint::new(25.0, 150.0).unwrap()]);
}

#[tokio::test]
async fn biometrics_batches_the_prompt_scan_and_confirms_enrollment() {
    let data = TempDir::new().unwrap();
    let frame = ScreenRect::new(20.0, 60.0, 40.0, 20.0).unwrap();
    let inspector = RecordingInspector::new("Face ID", Some("faceid"), Some(frame));
    let executor = recording_executor();
    let mut provider = provider(&data, executor.clone());
    provider.accessibility.inspector = inspector.clone();
    let toolbox = toolbox(provider);
    let session = screen_session().await;
    let access = session.access();

    let prompt = toolbox.detect_biometric_prompt(&access).await.unwrap();
    let enrollment = toolbox.set_biometric_enrollment(true, &access).await.unwrap();
    let response = toolbox.respond_to_biometric_prompt(BiometricMatchOutcome::Match, &access).await.unwrap();

    assert!(prompt.active);
    assert_eq!(prompt.modality, BiometricModality::Face);
    assert_eq!(prompt.anchor, Some(NormalizedRect::new(0.2, 0.3, 0.4, 0.1).unwrap()));
    assert!(enrollment.enrolled);
    assert_eq!(response.outcome, BiometricMatchOutcome::Match);

    let observed = inspector.observed.lock().unwrap().clone();
    let expected: [(f64, f64); 17] = [
        (50.0, 110.0),
        (50.0, 100.0),
        (50.0, 90.0),
        (50.0, 120.0),
        (50.0, 80.0),
        (50.0, 70.0),
        (50.0, 130.0),
        (40.0, 100.0),
        (60.0, 100.0),
        (40.0, 110.0),
        (60.0, 110.0),
        (36.0, 66.0),
        (36.0, 106.0),
        (40.0, 124.0),
        (64.0, 66.0),
        (64.0, 106.0),
        (50.0, 60.0),
    ];
    assert_eq!(observed.len(), expected.len());
    for (actual, (x, y)) in observed.iter().zip(expected) {
        assert!((actual.x - x).abs() < 0.000_001 && (actual.y - y).abs() < 0.000_001, "{actual:?}");
    }
    let key = "com.apple.BiometricKit.enrollmentChanged";
    let notify = |arguments: &[&str]| {
        let mut command = words(&["simctl", "spawn", UDID, "notifyutil"]);
        command.extend(words(arguments));
        command
    };
    assert_eq!(
        executor.arguments(),
        [
            notify(&["-s", key, "1"]),
            notify(&["-p", key]),
            notify(&["-g", key]),
            notify(&["-p", "com.apple.BiometricKit_Sim.pearl.match"]),
            notify(&["-p", "com.apple.BiometricKit_Sim.fingerTouch.match"]),
        ]
    );
}

#[tokio::test]
async fn clipboard_round_trips_unicode_and_empty_text_through_devicectl() {
    let data = TempDir::new().unwrap();
    let executor = recording_executor();
    let mut provider = provider(&data, executor.clone());
    provider.guest_services = guest_services(true, "1174.20");
    let toolbox = toolbox(provider);
    let session = Session::open(UDID).await;
    let access = session.access();
    let sample = "olá 日本 🎉\nlinha 2";

    let write = toolbox.write_clipboard(sample, &access).await.unwrap();
    let read = toolbox.read_clipboard(&access).await.unwrap();
    toolbox.write_clipboard("", &access).await.unwrap();
    let empty = toolbox.read_clipboard(&access).await.unwrap();

    assert_eq!(write.byte_count, sample.len());
    assert_eq!(read.text, sample);
    assert!(empty.text.is_empty());
    let copy = words(&["devicectl", "device", "pasteboard", "copy", "--quiet", "--device", UDID]);
    let paste = words(&["devicectl", "device", "pasteboard", "paste", "--quiet", "--device", UDID]);
    let commands = executor.commands();
    assert_eq!(executor.arguments(), [copy.clone(), paste.clone(), copy, paste]);
    let inputs: Vec<Option<Vec<u8>>> = commands.into_iter().map(|command| command.standard_input).collect();
    assert_eq!(inputs, [Some(sample.as_bytes().to_vec()), None, Some(Vec::new()), None]);
}

#[test]
fn clipboard_rejects_more_than_4_mib() {
    let oversized = "a".repeat(ClipboardContract::MAXIMUM_UTF8_BYTES + 1);
    assert!(ClipboardContract::validate(&oversized).is_err());
}

struct FakeSettings {
    values: Mutex<HashMap<AccessibilitySettingKey, String>>,
    unavailable_guest_key: AccessibilitySettingKey,
}

impl FakeSettings {
    fn new(unavailable_guest_key: AccessibilitySettingKey) -> Arc<Self> {
        use AccessibilitySettingKey as Key;
        let values = [
            (Key::Appearance, "light"),
            (Key::TextSize, "L"),
            (Key::BoldText, "off"),
            (Key::IncreaseContrast, "off"),
            (Key::ReduceMotion, "off"),
            (Key::ReduceTransparency, "off"),
            (Key::ButtonShapes, "off"),
            (Key::InvertColors, "off"),
            (Key::ColorFilter, "none"),
        ];
        let values = values.into_iter().map(|(key, value)| (key, value.to_owned())).collect();
        Arc::new(Self { values: Mutex::new(values), unavailable_guest_key })
    }
}

#[async_trait]
impl IosSimulatorHostAccessibilitySettingsControlling for FakeSettings {
    async fn read_host_setting(&self, key: AccessibilitySettingKey, _: &str) -> TrailResult<String> {
        Ok(self.values.lock().unwrap()[&key].clone())
    }

    async fn set_host_setting(&self, key: AccessibilitySettingKey, value: &str, _: &str) -> TrailResult<()> {
        self.values.lock().unwrap().insert(key, value.to_owned());
        Ok(())
    }
}

#[async_trait]
impl IosSimulatorGuestAccessibilitySettingsControlling for FakeSettings {
    async fn read_guest_settings(
        &self,
        _: &str,
    ) -> TrailResult<HashMap<AccessibilitySettingKey, AccessibilitySettingState>> {
        let values = self.values.lock().unwrap().clone();
        values
            .into_iter()
            .filter(|(key, _)| !key.is_fast_host_setting())
            .map(|(key, value)| {
                let state = if key == self.unavailable_guest_key {
                    AccessibilitySettingState::new(key, None, false, Some("Private symbol unavailable.".to_owned()))?
                } else {
                    AccessibilitySettingState::new(key, Some(value), true, None)?
                };
                Ok((key, state))
            })
            .collect()
    }

    async fn set_guest_setting(&self, key: AccessibilitySettingKey, value: &str, _: &str) -> TrailResult<()> {
        self.values.lock().unwrap().insert(key, value.to_owned());
        Ok(())
    }
}

#[tokio::test]
async fn accessibility_settings_read_set_and_restore_idempotently() {
    use AccessibilitySettingKey as Key;
    let data = TempDir::new().unwrap();
    let controller = FakeSettings::new(Key::ColorFilter);
    let mut provider = provider(&data, ScriptedExecutor::silent());
    provider.accessibility.host_settings = controller.clone();
    provider.accessibility.guest_settings = controller;
    let toolbox = toolbox(provider);
    let session = Session::open(UDID).await;
    let access = session.access();

    let fast = toolbox.accessibility_settings(AccessibilitySettingsReadMode::Fast, &access).await.unwrap();
    assert_eq!(
        fast.settings.iter().map(|state| state.key).collect::<Vec<_>>(),
        [Key::Appearance, Key::TextSize, Key::IncreaseContrast]
    );

    let original = toolbox.accessibility_settings(AccessibilitySettingsReadMode::Full, &access).await.unwrap();
    // iOS lists only its own settings: no display size.
    let listed: Vec<Key> = AccessibilitySettingsCatalog::ios().iter().map(|descriptor| descriptor.key).collect();
    assert_eq!(original.catalog.iter().map(|descriptor| descriptor.key).collect::<Vec<_>>(), listed);
    assert_eq!(original.settings.iter().map(|state| state.key).collect::<Vec<_>>(), listed);
    assert!(!listed.contains(&Key::DisplaySize));
    let setting = |key| original.settings.iter().find(|state| state.key == key).unwrap();
    assert_eq!(setting(Key::TextSize).value.as_deref(), Some("L"));
    assert!(!setting(Key::ColorFilter).supported);
    assert!(setting(Key::ReduceMotion).supported);

    let mutation = toolbox.apply_accessibility_setting(Key::ReduceMotion, "on", &access).await.unwrap();
    assert_eq!(mutation.previous.value.as_deref(), Some("off"));
    assert_eq!(mutation.current.value.as_deref(), Some("on"));
    toolbox.apply_accessibility_setting(Key::Appearance, "dark", &access).await.unwrap();

    for _ in 0..2 {
        let restored = toolbox.restore_accessibility_settings(&original.settings, &access).await.unwrap();
        assert_eq!(restored.settings, original.settings);
    }
}

#[tokio::test]
async fn a_non_ios_namespace_is_rejected_without_native_work() {
    let data = TempDir::new().unwrap();
    let executor = ScriptedExecutor::silent();
    let provider = provider(&data, executor.clone());
    let session = Session::open_namespace(DeviceNamespace::AndroidEmulator, UDID).await;
    let access = session.access();

    let error = provider.capabilities(&ToolSessionContext::new(&access)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    let detail = |key: &str| error.details.iter().find(|d| d.key == key).map(|d| d.value.clone());
    assert_eq!(detail("expectedNamespace").as_deref(), Some(DeviceNamespace::IosSimulator.as_str()));
    assert_eq!(detail("actualNamespace").as_deref(), Some(DeviceNamespace::AndroidEmulator.as_str()));
    assert_eq!(detail("deviceId").as_deref(), Some(session.device_id.as_str()));
    assert_eq!(detail("sessionId").as_deref(), Some(access.session_id()));
    assert!(executor.commands().is_empty());
}

fn with_dylib(data: &TempDir, executor: Arc<ScriptedExecutor>, present: bool) -> IosSimulatorToolsProvider {
    let configuration = configuration(data.path(), "/usr/bin/xcrun");
    let dylib = data.path().join("TrailHooks.dylib");
    let hooks = IosSimulatorHooksCoordinator::new(configuration.clone(), executor.clone()).dylib_resolver(Arc::new(
        move || {
            let dylib = present.then(|| dylib.clone());
            Box::pin(async move { Ok(dylib) }) as _
        },
    ));
    IosSimulatorToolsProvider::new(configuration, executor).with_hooks(hooks)
}

fn capability(capabilities: &[ToolCapabilityAvailability], id: ToolCapabilityId) -> &ToolCapabilityAvailability {
    capabilities.iter().find(|capability| capability.id == id).unwrap()
}

fn operation_ids(capability: &ToolCapabilityAvailability) -> Vec<&str> {
    capability.operations.iter().map(|operation| operation.id.as_str()).collect()
}

const CAMERA_OPERATIONS: [&str; 10] =
    ["clear", "codes", "confirm", "describe", "health", "host-cameras", "preview", "release", "restart", "set"];

#[tokio::test]
async fn discovery_reports_the_implemented_capabilities_in_the_session_context() {
    use ToolCapabilityId as Id;
    let data = TempDir::new().unwrap();
    let executor = ScriptedExecutor::silent();
    let toolbox = toolbox(with_dylib(&data, executor.clone(), true));
    let session = Session::open(UDID).await;
    let access = session.access();

    let report = toolbox.capabilities(&access).await.unwrap();

    assert_eq!(report.provider_id, "ios-simulator-tools");
    assert_eq!(report.device_id, session.device_id);
    assert_eq!(report.session_id, access.session_id());
    assert_eq!(report.generation, 1);
    assert_eq!(
        report.capabilities.iter().map(|capability| capability.id).collect::<Vec<_>>(),
        [
            Id::Accessibility,
            Id::AppData,
            Id::Biometrics,
            Id::Camera,
            Id::Clipboard,
            Id::Location,
            Id::Logs,
            Id::Network,
            Id::Performance,
            Id::Permissions,
            Id::Regional,
            Id::ScreenReader,
        ]
    );
    let accessibility = capability(&report.capabilities, Id::Accessibility);
    assert_eq!(operation_ids(accessibility), ["hitTest", "settings.read", "settings.restore", "settings.set", "tree"]);
    let camera = capability(&report.capabilities, Id::Camera);
    assert_eq!(operation_ids(camera), CAMERA_OPERATIONS);
    assert_eq!(operation_ids(capability(&report.capabilities, Id::Network)), ["clear", "configure", "probe"]);
    assert_eq!(operation_ids(capability(&report.capabilities, Id::Location)), ["clear", "current", "set"]);
    assert_eq!(operation_ids(capability(&report.capabilities, Id::Performance)), ["sample"]);
    for id in [Id::Accessibility, Id::Camera, Id::Logs, Id::Network, Id::Performance, Id::Location] {
        let capability = capability(&report.capabilities, id);
        assert_eq!(capability.status, ToolCapabilityStatus::Ready);
        assert!(capability.diagnostic.is_none());
        assert!(capability.operations.iter().all(|operation| operation.status == ToolCapabilityStatus::Ready));
    }
    assert!(executor.commands().is_empty());
}

#[tokio::test]
async fn discovery_without_hooks_reports_network_unavailable_and_runs_no_command() {
    use ToolCapabilityId as Id;
    let data = TempDir::new().unwrap();
    let executor = ScriptedExecutor::silent();
    let provider = with_dylib(&data, executor.clone(), false);
    let session = Session::open(UDID).await;

    let capabilities = provider.capabilities(&ToolSessionContext::new(&session.access())).await.unwrap();

    assert_eq!(
        capabilities.iter().map(|capability| capability.id).collect::<Vec<_>>(),
        [
            Id::AppData,
            Id::Logs,
            Id::Performance,
            Id::Accessibility,
            Id::Location,
            Id::Permissions,
            Id::Biometrics,
            Id::Clipboard,
            Id::Network,
            Id::Camera,
            Id::Regional,
            Id::ScreenReader,
        ]
    );
    let code = "ios_simulator_hooks_binary_unavailable";
    let network = capability(&capabilities, Id::Network);
    assert_eq!(network.status, ToolCapabilityStatus::Unavailable);
    assert_eq!(network.diagnostic.as_ref().map(|d| d.code.as_str()), Some(code));
    assert_eq!(operation_ids(network), ["clear", "configure", "probe"]);
    for operation in &network.operations {
        assert_eq!(operation.status, ToolCapabilityStatus::Unavailable);
        assert_eq!(operation.diagnostic.as_ref().map(|d| d.code.as_str()), Some(code));
    }
    let camera = capability(&capabilities, Id::Camera);
    assert_eq!(camera.status, ToolCapabilityStatus::Degraded);
    assert_eq!(camera.diagnostic.as_ref().map(|d| d.code.as_str()), Some(code));
    for operation in &camera.operations {
        let expected = if operation.id == "host-cameras" {
            ToolCapabilityStatus::Ready
        } else {
            ToolCapabilityStatus::Unavailable
        };
        assert_eq!(operation.status, expected, "{}", operation.id);
    }
    assert!(executor.commands().is_empty());
}
