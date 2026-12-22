//! Each brief model encodes exactly the brief JSON and leaves a key at its default value out.

use std::collections::BTreeMap;

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::{Value, json};
use trail_base::{DeviceEnvironment, DevicePlatform};

use crate::*;

fn metadata() -> ResponseMetadata {
    ResponseMetadata {
        protocol_version: TrailProtocolVersion::CURRENT,
        correlation_id: "brief-test".to_owned(),
    }
}

fn geometry() -> ScreenGeometry {
    ScreenGeometry {
        viewport_in_screen_points: ScreenRect {
            x: 0.0,
            y: 0.0,
            width: 402.0,
            height: 874.0,
        },
        pixel_size: Some(ScreenPixelSize {
            width: 1206,
            height: 2622,
        }),
        scale: 3.0,
        orientation: ScreenOrientation::Portrait,
        device_physical_orientation: None,
        display: None,
        corner_radii: None,
    }
}

fn element(index: i64, role: PerceptionRole, label: &str, heading: Option<bool>) -> PerceptionElement {
    PerceptionElement {
        element_id: format!("node-{index}"),
        stable_id: format!("stable-{index}"),
        parent_element_id: None,
        index,
        depth: 0,
        role,
        platform_role: "XCUIElementTypeOther".to_owned(),
        accessibility_identifier: None,
        label: Some(label.to_owned()),
        title: None,
        value: None,
        placeholder: None,
        frame_in_screen_points: ScreenRect {
            x: 0.0,
            y: index as f64 * 40.0,
            width: 300.0,
            height: 40.0,
        },
        enabled: true,
        focused: None,
        selected: None,
        heading,
        checkable: None,
        checked: None,
        system_owner: None,
        scrollable: None,
        can_scroll_forward: None,
        can_scroll_backward: None,
        clipped_fields: None,
        offscreen: None,
        covered_by: None,
    }
}

fn snapshot() -> PerceptionSnapshot {
    PerceptionSnapshot {
        snapshot_id: "snapshot-1".to_owned(),
        projection: PerceptionProjection::Agent,
        device_id: "ios-simulator:1".to_owned(),
        application_id: "com.apple.Preferences".to_owned(),
        geometry: geometry(),
        quality: PerceptionQuality::Complete,
        truncated: false,
        truncation_reason: None,
        omitted_element_count: 0,
        keyboard_visible: None,
        readiness: Some(PerceptionReadiness::Ready),
        elements: vec![
            element(0, PerceptionRole::Text, "Settings", Some(true)),
            element(1, PerceptionRole::Button, "General", None),
        ],
        offscreen: None,
        presence: None,
        screen_reader: None,
        session_id: "session-1".to_owned(),
        generation: 1,
        mutation_sequence: 2,
        captured_at_monotonic_nanoseconds: 3,
        semantic_fingerprint: "a".repeat(64),
        metadata: metadata(),
    }
}

fn lines() -> Value {
    json!(["e0 text \"Settings\" [heading]", "e1 button \"General\""])
}

fn screen_json() -> Value {
    json!({"app": "com.apple.Preferences", "lines": lines()})
}

fn reader(enabled: bool, reader: ScreenReaderKind) -> ScreenReaderState {
    ScreenReaderState {
        enabled,
        reader,
        variant: None,
        installed_variants: None,
        touch_reaches_reader: None,
    }
}

fn synchronization(
    mode: SynchronizationMode,
    terminal: SynchronizationTerminal,
    changed: bool,
    after: Option<PerceptionSnapshot>,
) -> SynchronizationResult {
    SynchronizationResult {
        mode,
        signal: SynchronizationSignal::Semantic,
        terminal,
        changed,
        observation_count: 3,
        baseline: Some(snapshot().reference()),
        terminal_snapshot: after.map(Box::new),
        visual_baseline: None,
        terminal_visual_observation: None,
        timing: SynchronizationTiming {
            first_change_nanoseconds: Some(1),
            settle_nanoseconds: Some(2),
            total_nanoseconds: 3,
        },
        failure_code: None,
        element: None,
    }
}

fn outcome(until: ElementWaitUntil, satisfied: bool, state: ElementWaitState) -> ElementWaitOutcome {
    ElementWaitOutcome {
        until,
        satisfied,
        state,
        matched_by: None,
        text_matched_by: None,
        candidate_count: i64::from(satisfied),
        element: None,
        covered_by: None,
        system_owner: None,
    }
}

fn receipt(synchronization: Option<SynchronizationResult>) -> ActionReceipt {
    ActionReceipt {
        action_id: "action-1".to_owned(),
        device_id: "ios-simulator:1".to_owned(),
        session_id: "session-1".to_owned(),
        generation: 1,
        sequence: 4,
        kind: InputActionKind::Tap,
        scope: InputScope::Element,
        outcome: InputOutcome::Performed,
        action: InputActionSummary::new(InputActionKind::Tap, InputScope::Element),
        resolution: Some(InputResolution {
            method: InputResolutionMethod::NativeElement,
            point: None,
            end_point: None,
            frame_in_screen_points: None,
            geometry: None,
            matched_by: Some(ElementMatchKind::Exact),
        }),
        timing: ActionTiming {
            queue_nanoseconds: 1,
            resolution_nanoseconds: 1,
            dispatch_nanoseconds: 1,
            total_nanoseconds: 3,
        },
        synchronization,
        typed_field: None,
        scroll: None,
        screen_reader: None,
        metadata: metadata(),
    }
}

fn descriptor(reference: &str, state: DeviceObservedState) -> DeviceDescriptor {
    DeviceDescriptor {
        device_id: format!("ios-simulator:{reference}-0000-0000-0000-000000000000"),
        reference: reference.to_owned(),
        platform: DevicePlatform::Ios,
        environment: DeviceEnvironment::Simulator,
        name: "Example Phone".to_owned(),
        runtime: "iOS 27.2".to_owned(),
        hardware_model: None,
        model_name: None,
        manufacturer: None,
        observed_state: state,
        boot_identity: Some("boot-secret".to_owned()),
        session_readiness: SessionReadiness::NotProbed,
        diagnostic: None,
        screen_reader: None,
        physical_connection: None,
        observed_monotonic_nanoseconds: 9,
        holder: None,
        presence: None,
        is_known: false,
        last_seen_milliseconds: None,
        last_transport: None,
        display_state: None,
        usage: Some(DeviceUsage::free()),
    }
}

fn list(devices: Vec<DeviceDescriptor>) -> DeviceList {
    DeviceList {
        devices,
        diagnostics: Vec::new(),
        not_configured: Vec::new(),
        configuration_required: false,
        metadata: metadata(),
    }
}

fn encodes(value: &impl Serialize, expected: Value) {
    assert_eq!(serde_json::to_value(value).unwrap(), expected);
}

fn round_trips<T: Serialize + DeserializeOwned + PartialEq + std::fmt::Debug>(value: &T) {
    let decoded: T = serde_json::from_str(&serde_json::to_string(value).unwrap()).unwrap();
    assert_eq!(&decoded, value);
}

#[test]
fn a_default_screen_is_the_app_and_its_lines() {
    let mut source = snapshot();
    source.presence = Some(ApplicationPresence::Foreground);
    let brief = ScreenBrief::new(&source, PerceptionFormat::Compact);
    encodes(&brief, screen_json());
    round_trips(&brief);
}

#[test]
fn only_what_departs_from_the_default_is_encoded() {
    let mut source = snapshot();
    source.presence = Some(ApplicationPresence::Visible);
    source.screen_reader = Some(reader(true, ScreenReaderKind::VoiceOver));
    source.keyboard_visible = Some(true);
    source.readiness = Some(PerceptionReadiness::Loading);
    source.quality = PerceptionQuality::Truncated;
    source.truncated = true;
    source.truncation_reason = Some("element_budget".to_owned());
    source.omitted_element_count = 4;
    let brief = ScreenBrief::new(&source, PerceptionFormat::Compact);
    encodes(
        &brief,
        json!({"app": "com.apple.Preferences", "presence": "visible",
               "screenReader": "voiceOver", "keyboard": true, "readiness": "loading",
               "truncated": true, "omitted": 4, "lines": lines()}),
    );
    round_trips(&brief);
}

#[test]
fn a_reader_that_is_off_and_a_keyboard_that_is_down_leave_no_key() {
    let mut source = snapshot();
    source.screen_reader = Some(reader(false, ScreenReaderKind::TalkBack));
    source.keyboard_visible = Some(false);
    encodes(
        &ScreenBrief::new(&source, PerceptionFormat::Compact),
        screen_json(),
    );
}

#[test]
fn format_full_gives_elements_in_place_of_lines() {
    let brief = ScreenBrief::new(&snapshot(), PerceptionFormat::Full);
    let value = serde_json::to_value(&brief).unwrap();
    let keys: Vec<&String> = value.as_object().unwrap().keys().collect();
    assert_eq!(keys, ["app", "elements"]);
    round_trips(&brief);
}

#[test]
fn an_action_with_a_wait_is_the_verdict_and_the_screen() {
    let brief = ActionBrief::new(
        &receipt(Some(synchronization(
            SynchronizationMode::Change,
            SynchronizationTerminal::Changed,
            true,
            Some(snapshot()),
        ))),
        PerceptionFormat::Compact,
    );
    encodes(
        &brief,
        json!({"outcome": "performed", "changed": true, "terminal": "changed",
               "screen": screen_json()}),
    );
    round_trips(&brief);
}

#[test]
fn an_action_without_a_wait_is_only_the_verdict() {
    let verdict = json!({"outcome": "performed"});
    encodes(
        &ActionBrief::new(&receipt(None), PerceptionFormat::Compact),
        verdict.clone(),
    );
    let dispatch = synchronization(
        SynchronizationMode::Dispatch,
        SynchronizationTerminal::Changed,
        true,
        None,
    );
    encodes(
        &ActionBrief::new(&receipt(Some(dispatch)), PerceptionFormat::Compact),
        verdict,
    );
}

#[test]
fn a_failed_wait_names_the_failure_and_does_not_claim_whether_the_screen_changed() {
    let mut failed = synchronization(
        SynchronizationMode::Change,
        SynchronizationTerminal::Failed,
        false,
        None,
    );
    failed.failure_code = Some(TrailClientErrorCode::SessionStale);
    let brief = ActionBrief::new(&receipt(Some(failed)), PerceptionFormat::Compact);
    assert_eq!(brief.terminal, Some(SynchronizationTerminal::Failed));
    assert_eq!(brief.failure_code, Some(TrailClientErrorCode::SessionStale));
    assert_eq!(brief.changed, None);
}

#[test]
fn match_field_scroll_and_element_state_appear_only_when_they_exist() {
    let mut wait = synchronization(
        SynchronizationMode::Change,
        SynchronizationTerminal::Satisfied,
        false,
        None,
    );
    wait.element = Some(outcome(
        ElementWaitUntil::Actionable,
        true,
        ElementWaitState::Actionable,
    ));
    let mut source = receipt(Some(wait));
    source.resolution.as_mut().unwrap().matched_by = Some(ElementMatchKind::Tolerant);
    source.typed_field = Some(TypedFieldReading {
        value: Some("123.456.789-09".to_owned()),
        secure: false,
        clipped: false,
    });
    source.scroll = Some(ScrollOutcome {
        swipes: 2,
        direction: ScrollDirection::Down,
        container_id: Some("node-7".to_owned()),
        reached_end: true,
    });
    let brief = ActionBrief::new(&source, PerceptionFormat::Compact);
    encodes(
        &brief,
        json!({"outcome": "performed", "changed": false, "terminal": "satisfied",
               "matchedBy": "tolerant", "field": {"value": "123.456.789-09"},
               "scrolled": {"swipes": 2, "direction": "down", "reachedEnd": true},
               "element": {"state": "actionable"}}),
    );
    round_trips(&brief);

    for (field, expected) in [
        (
            TypedFieldReading {
                value: None,
                secure: true,
                clipped: false,
            },
            json!({"secure": true}),
        ),
        (
            TypedFieldReading {
                value: Some("ab…".to_owned()),
                secure: false,
                clipped: true,
            },
            json!({"value": "ab…", "clipped": true}),
        ),
    ] {
        let mut source = receipt(None);
        source.typed_field = Some(field);
        encodes(
            &ActionBrief::new(&source, PerceptionFormat::Compact),
            json!({"outcome": "performed", "field": expected}),
        );
    }
}

#[test]
fn a_wait_is_the_terminal_whether_it_changed_and_the_screen() {
    let settled = synchronization(
        SynchronizationMode::Change,
        SynchronizationTerminal::Settled,
        false,
        Some(snapshot()),
    );
    let brief = SynchronizationBrief::new(&settled, PerceptionFormat::Compact);
    encodes(
        &brief,
        json!({"terminal": "settled", "changed": false, "screen": screen_json()}),
    );
    round_trips(&brief);
    let wait = SynchronizationWaitResult {
        synchronization: settled,
        metadata: metadata(),
    };
    assert_eq!(
        SynchronizationBrief::of_wait(&wait, PerceptionFormat::Compact),
        brief
    );
}

#[test]
fn a_timed_out_element_wait_carries_failure_code_and_element_state() {
    let mut wait = synchronization(
        SynchronizationMode::Element,
        SynchronizationTerminal::TimedOut,
        false,
        None,
    );
    wait.failure_code = Some(TrailClientErrorCode::Timeout);
    wait.element = Some(outcome(
        ElementWaitUntil::Appears,
        false,
        ElementWaitState::NotFound,
    ));
    let brief = SynchronizationBrief::new(&wait, PerceptionFormat::Compact);
    encodes(
        &brief,
        json!({"terminal": "timedOut", "changed": false, "failureCode": "timeout",
               "element": {"state": "notFound"}}),
    );
    round_trips(&brief);
}

fn scroll_result(scroll: ScrollOutcome) -> ScrollResult {
    ScrollResult {
        device_id: "ios-simulator:1".to_owned(),
        application_id: "com.apple.Preferences".to_owned(),
        scroll,
        element: None,
        terminal_snapshot: None,
        screen_reader: None,
        metadata: metadata(),
    }
}

#[test]
fn a_scroll_is_the_movement_and_the_screen_flat() {
    let mut result = scroll_result(ScrollOutcome {
        swipes: 1,
        direction: ScrollDirection::Down,
        container_id: Some("node-4".to_owned()),
        reached_end: false,
    });
    result.terminal_snapshot = Some(snapshot());
    let brief = ScrollBrief::new(&result, PerceptionFormat::Compact);
    encodes(
        &brief,
        json!({"swipes": 1, "direction": "down", "reachedEnd": false, "screen": screen_json()}),
    );
    round_trips(&brief);
}

#[test]
fn a_scroll_with_a_target_adds_its_element_state() {
    let mut result = scroll_result(ScrollOutcome {
        swipes: 3,
        direction: ScrollDirection::Up,
        container_id: None,
        reached_end: true,
    });
    result.element = Some(outcome(
        ElementWaitUntil::Appears,
        true,
        ElementWaitState::Present,
    ));
    encodes(
        &ScrollBrief::new(&result, PerceptionFormat::Compact),
        json!({"swipes": 3, "direction": "up", "reachedEnd": true,
               "element": {"state": "present"}}),
    );
}

#[test]
fn a_device_is_a_reference_a_name_platform_environment_state_and_use() {
    let brief = DeviceListBrief::new(
        &list(vec![descriptor("6c72e7cf", DeviceObservedState::Stopped)]),
        &BTreeMap::new(),
    );
    encodes(
        &brief,
        json!({"devices": [{"ref": "6c72e7cf", "name": "Example Phone", "platform": "ios",
                            "environment": "simulator", "state": "off", "use": "free"}]}),
    );
    round_trips(&brief);
}

#[test]
fn the_model_follows_the_name_unless_it_is_the_name() {
    let mut named = descriptor("6c72e7cf", DeviceObservedState::Stopped);
    named.model_name = Some("iPhone 17 Pro".to_owned());
    let mut same = descriptor("abcd1234", DeviceObservedState::Stopped);
    same.name = "Pixel 8".to_owned();
    same.model_name = Some("Pixel 8".to_owned());
    let brief = DeviceListBrief::new(&list(vec![named, same]), &BTreeMap::new());
    let models: Vec<_> = brief.devices.iter().map(|d| d.model.as_deref()).collect();
    assert_eq!(models, [Some("iPhone 17 Pro"), None]);
}

#[test]
fn use_lock_transport_and_reader_show_only_when_present() {
    let mut mine = descriptor("6c72e7cf", DeviceObservedState::Started);
    mine.screen_reader = Some(reader(true, ScreenReaderKind::VoiceOver));
    mine.usage = Some(DeviceUsage {
        state: DeviceUsageState::InUse,
        requested: true,
        ..DeviceUsage::free()
    });
    let mut theirs = descriptor("abcd1234", DeviceObservedState::Started);
    theirs.holder = Some(TrailDeviceHolder {
        process_id: 1,
        data_home: "/Users/dev/home".to_owned(),
        executable: Some("/usr/local/bin/traild".to_owned()),
        build_identity: None,
        since_milliseconds: 5,
    });
    let mut physical = descriptor("feed0001", DeviceObservedState::Started);
    physical.environment = DeviceEnvironment::Physical;
    physical.physical_connection = Some(PhysicalDeviceConnection {
        transports: vec![DeviceTransport::Network],
        active_transport: DeviceTransport::Network,
        hardware_model: "iPhone17,1".to_owned(),
        wireless_set_up: None,
        network_address: None,
    });
    let locks = BTreeMap::from([(physical.device_id.clone(), DeviceLockState::Locked)]);
    let brief = DeviceListBrief::new(&list(vec![mine, theirs, physical]), &locks);
    let common = |reference: &str, environment: &str, usage: &str| {
        json!({"ref": reference, "name": "Example Phone", "platform": "ios",
               "environment": environment, "state": "on", "use": usage})
    };
    let mut first = common("6c72e7cf", "simulator", "thisTrail");
    first["screenReader"] = json!("voiceOver");
    let mut third = common("feed0001", "physical", "free");
    third["lock"] = json!("locked");
    third["transport"] = json!("wifi");
    encodes(
        &brief,
        json!({"devices": [first, common("abcd1234", "simulator", "otherTrail"), third]}),
    );
    round_trips(&brief);
}

#[test]
fn an_unlocked_device_has_no_lock_key_and_setup_shows_only_when_not_empty() {
    let device = descriptor("6c72e7cf", DeviceObservedState::Stopped);
    let locks = BTreeMap::from([(device.device_id.clone(), DeviceLockState::Unlocked)]);
    let mut source = list(vec![device]);
    source.diagnostics = vec![SafeDiagnostic {
        code: "adb_missing".to_owned(),
        message: "adb is not installed.".to_owned(),
        fields: Vec::new(),
    }];
    source.not_configured = vec![HostPlatformSetup {
        adapter_id: "android".to_owned(),
        platform: DevicePlatform::Android,
        reason: HostPlatformSetupReason::AndroidSdkNotFound,
    }];
    source.configuration_required = true;
    encodes(
        &DeviceListBrief::new(&source, &locks),
        json!({"devices": [{"ref": "6c72e7cf", "name": "Example Phone", "platform": "ios",
                            "environment": "simulator", "state": "off", "use": "free"}],
               "notConfigured": [{"adapterId": "android", "platform": "android",
                                  "reason": "android_sdk_not_found"}],
               "diagnostics": [{"code": "adb_missing", "message": "adb is not installed.",
                                "fields": []}]}),
    );
}

#[test]
fn a_power_result_is_the_device_reference_and_its_state() {
    let started = DeviceStartReceipt {
        device: descriptor("6c72e7cf", DeviceObservedState::Started),
        already_started: false,
        metadata: metadata(),
    };
    encodes(
        &DevicePowerBrief::from(&started),
        json!({"device": "6c72e7cf", "state": "on"}),
    );
    let stopped = DeviceStopReceipt {
        device: descriptor("6c72e7cf", DeviceObservedState::Stopped),
        already_stopped: false,
        metadata: metadata(),
    };
    encodes(
        &DevicePowerBrief::from(&stopped),
        json!({"device": "6c72e7cf", "state": "off"}),
    );
}

fn operation(operation: ApplicationOperation, app: Option<&str>) -> ApplicationOperationReceipt {
    ApplicationOperationReceipt {
        operation,
        device_id: "ios-simulator:1".to_owned(),
        application_id: app.map(str::to_owned),
        selected_application_id: app.map(str::to_owned),
        session_id: "session-1".to_owned(),
        generation: 1,
        sequence: 6,
        metadata: metadata(),
    }
}

#[test]
fn an_application_operation_is_the_operation_the_app_and_completed() {
    let brief = ApplicationBrief::from(&operation(ApplicationOperation::Launch, Some("com.x")));
    encodes(
        &brief,
        json!({"operation": "launch", "app": "com.x", "completed": true}),
    );
    round_trips(&brief);
    encodes(
        &ApplicationBrief::from(&operation(ApplicationOperation::OpenUrl, None)),
        json!({"operation": "open_url", "completed": true}),
    );
}

#[test]
fn the_front_application_shows_visible_only_on_a_split_screen() {
    let context = |visible: &[&str]| ApplicationContextSnapshot {
        device_id: "ios-simulator:1".to_owned(),
        session_id: "s".to_owned(),
        session_generation: 1,
        surface: ApplicationContextSurface::Application,
        surface_application_id: Some("com.x".to_owned()),
        visible_application_ids: Some(visible.iter().map(|id| (*id).to_owned()).collect()),
        selected_application_id: Some("com.x".to_owned()),
        application_presence: None,
        observation_generation: None,
        observation_sequence: None,
        observed_at_monotonic_nanoseconds: None,
        health: ApplicationContextHealth::Healthy,
        last_failure_code: None,
        metrics: ApplicationContextMetrics {
            event_count: 0,
            pull_count: 0,
            recovery_count: 0,
            ignored_observation_count: 0,
        },
        metadata: metadata(),
    };
    let single = json!({"deviceId": "ios-simulator:1", "selectedApplicationId": "com.x",
                        "app": "com.x", "surface": "application"});
    encodes(
        &ApplicationFrontBrief::from(&context(&["com.x"])),
        single.clone(),
    );
    let mut split = single;
    split["visible"] = json!(["com.x", "com.y"]);
    encodes(
        &ApplicationFrontBrief::from(&context(&["com.x", "com.y"])),
        split,
    );
}

#[test]
fn the_application_list_and_info_drop_metadata_and_empty_lists() {
    let app = InstalledApplication {
        application_id: "com.x".to_owned(),
        name: "X".to_owned(),
        is_system: false,
        bundle_path: None,
        version: Some("1.0".to_owned()),
        build: None,
    };
    let entry = json!({"applicationID": "com.x", "name": "X", "isSystem": false,
                       "version": "1.0"});
    encodes(
        &ApplicationListBrief::from(&ApplicationList {
            applications: vec![app.clone()],
            selected_application_id: Some("com.x".to_owned()),
            metadata: metadata(),
        }),
        json!({"applications": [entry], "selectedApplicationId": "com.x"}),
    );
    let details = ApplicationDetails {
        application: app,
        installed_at: None,
        updated_at: None,
        minimum_os_version: Some("17.0".to_owned()),
        target_sdk_version: None,
        compile_sdk_version: None,
        xcode_version: None,
        xcode_build: None,
        build_type: Some(ApplicationBuildType::Debug),
        url_schemes: Vec::new(),
        link_domains: Vec::new(),
        bundle_size_bytes: None,
        data_size_bytes: None,
        data_container_path: None,
        data_access: None,
        distribution: None,
        metadata: metadata(),
    };
    encodes(
        &ApplicationInfoBrief::from(&details),
        json!({"application": entry, "minimumOSVersion": "17.0", "buildType": "debug"}),
    );
}

#[test]
fn screen_info_is_the_viewport_the_scale_and_the_orientation() {
    let info = ScreenInfo {
        device_id: "ios-simulator:1".to_owned(),
        geometry: geometry(),
        session_id: "s".to_owned(),
        generation: 1,
        captured_at_monotonic_nanoseconds: 5,
        metadata: metadata(),
    };
    let brief = ScreenInfoBrief::from(&info);
    // Integral numbers print without a fraction.
    assert_eq!(
        serde_json::to_string(&brief).unwrap(),
        r#"{"viewport":[402,874],"scale":3,"orientation":"portrait"}"#
    );
    round_trips(&brief);
}
