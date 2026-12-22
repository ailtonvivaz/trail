//! Location, clipboard and accessibility settings.

use std::collections::HashMap;
use std::time::Duration;

use serde_json::json;
use trail_base::{DeviceId, DeviceNamespace, TrailError, TrailErrorCode};
use trail_device::{DeviceRestoreKey, PhysicalDeviceDiagnostic};
use trail_ios_device_contracts::*;
use trail_ios_device_diagnostics::{IosDeviceCallError, IosDeviceMissingService, IosDeviceStateToolsErrors};
use trail_location::LocationCoordinates;
use trail_runtime::{ConfirmableEffect, SessionComponentFailure};
use trail_tools::{
    AccessibilitySettingKey, AccessibilitySettingState, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
    ToolCapabilityId,
};

use super::{Call, FakeChangeGuard, FakeIosDeviceState, GuardEvent, Script};
use crate::IosDeviceToolsProvider;
use crate::accessibility::IosDeviceAccessibilityMapper;

fn device_id() -> DeviceId {
    DeviceId::new(DeviceNamespace::IosDevice, "00008130-001C").unwrap()
}

fn coordinates(latitude: f64, longitude: f64) -> LocationCoordinates {
    LocationCoordinates::new(latitude, longitude).unwrap()
}

fn settings(payload: &AccessibilitySettingsPayload) -> HashMap<AccessibilitySettingKey, AccessibilitySettingState> {
    payload.settings.iter().map(|state| (state.key, state.clone())).collect()
}

fn value(payload: &AccessibilitySettingsPayload, key: AccessibilitySettingKey) -> Option<String> {
    settings(payload)[&key].value.clone()
}

async fn read_settings(mode: AccessibilitySettingsReadMode, fake: &FakeIosDeviceState) -> AccessibilitySettingsPayload {
    IosDeviceToolsProvider::read_accessibility_settings(mode, fake).await.unwrap()
}

// Location

#[tokio::test]
async fn simulating_confirms_records_not_simulated_before_the_change_then_moves_the_device() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    IosDeviceToolsProvider::simulate_location(coordinates(-23.55, -46.63), &fake, &guard).await.unwrap();
    assert_eq!(
        guard.events(),
        [
            GuardEvent::Confirm(ConfirmableEffect::LOCATION_SIMULATE),
            GuardEvent::Record(DeviceRestoreKey::LOCATION_SIMULATION, json!({ "simulated": false })),
        ]
    );
    assert_eq!(fake.calls(), [Call::Simulate(-23.55, -46.63)]);
}

#[tokio::test]
async fn a_refused_confirmation_changes_nothing_and_records_nothing() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::new(false);
    let result = IosDeviceToolsProvider::simulate_location(coordinates(1.0, 2.0), &fake, &guard).await;
    assert!(matches!(result, Err(IosDeviceCallError::Trail(_))));
    assert!(guard.events().is_empty());
    assert!(fake.calls().is_empty());
}

#[tokio::test]
async fn clearing_clears_the_device_and_forgets_the_ledger_entry() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    IosDeviceToolsProvider::clear_simulated_location(&fake, &guard).await.unwrap();
    assert_eq!(fake.calls(), [Call::Clear]);
    assert_eq!(guard.events(), [GuardEvent::Forget(DeviceRestoreKey::LOCATION_SIMULATION)]);
}

#[tokio::test]
async fn a_failed_clear_keeps_the_ledger_entry_so_the_session_end_tries_again() {
    let fake = FakeIosDeviceState::new(Script {
        failure: Some(IosDeviceServiceFailure::Unavailable("gone".into())),
        ..Script::default()
    });
    let guard = FakeChangeGuard::default();
    let result = IosDeviceToolsProvider::clear_simulated_location(&fake, &guard).await;
    assert!(matches!(result, Err(IosDeviceCallError::Service(_))));
    assert!(guard.events().is_empty());
}

fn told(failure: IosDeviceServiceFailure, capability: ToolCapabilityId, kind: IosDeviceCallKind) -> TrailError {
    IosDeviceStateToolsErrors::trail_error(
        &failure,
        capability,
        "set",
        IosDeviceMissingService::DeveloperDiskImage,
        &device_id(),
        kind,
    )
}

#[test]
fn a_missing_instruments_hub_is_told_as_a_missing_developer_disk_image() {
    let error = told(
        IosDeviceServiceFailure::Unsupported("the device does not offer com.apple.instruments.dtservicehub".into()),
        ToolCapabilityId::Location,
        IosDeviceCallKind::Change,
    );
    assert_eq!(error.code, TrailErrorCode::CapabilityUnavailable);
    assert_eq!(error.detail_value("reason"), Some(PhysicalDeviceDiagnostic::DeveloperDiskImageMissing.as_str()));
}

#[test]
fn a_timeout_leaves_a_change_unknown_and_a_read_retryable_and_both_keep_the_session() {
    let timeout = IosDeviceServiceFailure::Timeout("slow".into());
    let change = told(timeout.clone(), ToolCapabilityId::Location, IosDeviceCallKind::Change);
    assert_eq!(change.code, TrailErrorCode::ActionOutcomeUnknown);
    assert!(!change.retryable && change.is_generation_intact());
    let read = told(timeout, ToolCapabilityId::Performance, IosDeviceCallKind::Read);
    assert_eq!(read.code, TrailErrorCode::Timeout);
    assert!(read.retryable && read.is_generation_intact());
}

#[test]
fn a_lost_tunnel_is_told_as_not_ready_and_carries_no_marker_so_the_session_is_retired() {
    let error =
        told(IosDeviceServiceFailure::TunnelLost("gone".into()), ToolCapabilityId::Location, IosDeviceCallKind::Change);
    assert_eq!(error.code, TrailErrorCode::DeviceNotReady);
    assert!(!error.is_generation_intact());
    assert!(!error.spares_session());
}

// Clipboard

#[tokio::test]
async fn writing_confirms_records_the_text_the_device_had_then_writes() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    IosDeviceToolsProvider::write_clipboard_text("hello", &fake, &guard).await.unwrap();
    assert_eq!(fake.calls(), [Call::ReadClipboard, Call::WriteClipboard("hello".into())]);
    let events = guard.events();
    assert_eq!(events.first(), Some(&GuardEvent::Confirm(ConfirmableEffect::CLIPBOARD_WRITE)));
    let Some(GuardEvent::Record(key, original)) = events.last() else { panic!("expected the ledger record") };
    assert_eq!(*key, DeviceRestoreKey::CLIPBOARD_TEXT);
    let restore: IosDeviceClipboardRestore = serde_json::from_value(original.clone()).unwrap();
    assert_eq!(restore.text.as_deref(), Some("before"));
    assert!(!guard.last_summary().contains("not text"));
}

#[tokio::test]
async fn non_text_content_is_named_in_the_confirmation_since_it_cannot_be_put_back() {
    let fake = FakeIosDeviceState::new(Script {
        clipboard: IosDeviceClipboardSnapshot {
            item_count: 1,
            types: vec!["public.png".into()],
            promised_count: 1,
            ..IosDeviceClipboardSnapshot::default()
        },
        ..Script::default()
    });
    let guard = FakeChangeGuard::default();
    IosDeviceToolsProvider::write_clipboard_text("x", &fake, &guard).await.unwrap();
    assert!(guard.last_summary().contains("not text"));
    let events = guard.events();
    let Some(GuardEvent::Record(_, original)) = events.last() else { panic!("expected the ledger record") };
    let restore: IosDeviceClipboardRestore = serde_json::from_value(original.clone()).unwrap();
    assert_eq!(restore.text, None);
}

#[tokio::test]
async fn a_refused_confirmation_writes_nothing() {
    let fake = FakeIosDeviceState::default();
    let result = IosDeviceToolsProvider::write_clipboard_text("x", &fake, &FakeChangeGuard::new(false)).await;
    assert!(result.is_err());
    assert!(!fake.calls().contains(&Call::WriteClipboard("x".into())));
}

#[tokio::test]
async fn reading_returns_the_inline_text_and_a_non_text_pasteboard_reads_as_empty() {
    let text = IosDeviceToolsProvider::read_clipboard_text(&FakeIosDeviceState::default()).await.unwrap();
    assert_eq!(text, "before");
    let image = FakeIosDeviceState::new(Script {
        clipboard: IosDeviceClipboardSnapshot {
            item_count: 1,
            types: vec!["public.png".into()],
            ..IosDeviceClipboardSnapshot::default()
        },
        ..Script::default()
    });
    assert_eq!(IosDeviceToolsProvider::read_clipboard_text(&image).await.unwrap(), "");
}

#[tokio::test]
async fn a_promised_text_is_told_and_never_resolved() {
    let fake = FakeIosDeviceState::new(Script {
        clipboard: IosDeviceClipboardSnapshot {
            item_count: 1,
            types: vec!["public.utf8-plain-text".into()],
            text_promised: true,
            promised_count: 1,
            ..IosDeviceClipboardSnapshot::default()
        },
        ..Script::default()
    });
    let result = IosDeviceToolsProvider::read_clipboard_text(&fake).await;
    assert!(matches!(result, Err(IosDeviceCallError::Trail(_))));
    assert_eq!(fake.calls(), [Call::ReadClipboard]);
}

#[tokio::test]
async fn a_pushed_change_is_one_signal_and_dropping_the_stream_closes_the_channel() {
    let fake = FakeIosDeviceState::default();
    let mut stream = IosDeviceToolsProvider::open_clipboard_changes(&fake).await.unwrap();
    fake.push_clipboard_change();
    assert!(stream.next().await.is_some());
    drop(stream);
    // The termination closes the channel on its own task.
    tokio::time::timeout(Duration::from_secs(10), async {
        while fake.channels()[0].close_count() != 1 {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("the channel was not closed");
}

// Accessibility settings

#[tokio::test]
async fn a_read_maps_the_wire_values_to_the_catalog_steps_in_canonical_order() {
    use AccessibilitySettingKey as Key;
    let payload = read_settings(AccessibilitySettingsReadMode::Full, &FakeIosDeviceState::default()).await;
    let keys: Vec<Key> = payload.catalog.iter().map(|descriptor| descriptor.key).collect();
    assert_eq!(
        keys,
        [
            Key::Appearance,
            Key::TextSize,
            Key::IncreaseContrast,
            Key::ReduceMotion,
            Key::ReduceTransparency,
            Key::ButtonShapes,
            Key::ColorFilter,
        ]
    );
    assert_eq!(value(&payload, Key::Appearance).as_deref(), Some("light"));
    assert_eq!(value(&payload, Key::TextSize).as_deref(), Some("L"));
    assert_eq!(value(&payload, Key::ReduceMotion).as_deref(), Some("off"));
    assert_eq!(value(&payload, Key::ColorFilter).as_deref(), Some("none"));
}

#[tokio::test]
async fn a_fast_read_reports_only_the_fast_settings() {
    use AccessibilitySettingKey as Key;
    let payload = read_settings(AccessibilitySettingsReadMode::Fast, &FakeIosDeviceState::default()).await;
    let keys: Vec<Key> = payload.settings.iter().map(|state| state.key).collect();
    assert_eq!(keys, [Key::Appearance, Key::TextSize, Key::IncreaseContrast]);
}

#[tokio::test]
async fn a_refused_setting_or_an_unknown_name_is_unsupported_with_a_reason() {
    use AccessibilitySettingKey as Key;
    use IosDeviceConfigurationSetting as Setting;
    let fake = FakeIosDeviceState::new(Script {
        settings: IosDeviceConfigurationSnapshot {
            values: HashMap::from([
                (Setting::Appearance, "\"light\"".to_owned()),
                (Setting::TextSize, "\"gigantic\"".to_owned()),
                (Setting::ReduceMotion, "true".to_owned()),
                (Setting::ColorFilter, r#"{"enabled":true,"filterType":"Sepia"}"#.to_owned()),
            ]),
            unreadable: HashMap::from([(Setting::ReduceTransparency, "refused".to_owned())]),
        },
        ..Script::default()
    });
    let states = settings(&read_settings(AccessibilitySettingsReadMode::Full, &fake).await);
    assert!(!states[&Key::TextSize].supported);
    assert_eq!(states[&Key::TextSize].reason.as_deref(), Some("ios_device_value_unrecognized"));
    assert_eq!(states[&Key::ReduceTransparency].reason.as_deref(), Some("ios_device_setting_unreadable"));
    assert!(!states[&Key::ColorFilter].supported);
    assert_eq!(states[&Key::ReduceMotion].value.as_deref(), Some("on"));
}

#[tokio::test]
async fn applying_confirms_records_the_raw_original_writes_and_confirms_without_rereading() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    let payload = IosDeviceToolsProvider::change_accessibility_setting(
        AccessibilitySettingKey::Appearance,
        "dark",
        &fake,
        &guard,
    )
    .await
    .unwrap();
    assert_eq!(payload.previous.value.as_deref(), Some("light"));
    assert_eq!(payload.current.value.as_deref(), Some("dark"));
    assert_eq!(
        guard.events(),
        [
            GuardEvent::Confirm(ConfirmableEffect::ACCESSIBILITY_SETTINGS_CHANGE),
            GuardEvent::Record(
                DeviceRestoreKey::accessibility(IosDeviceConfigurationSetting::Appearance),
                json!({ "setting": "appearance", "valueJSON": "\"light\"" }),
            ),
        ]
    );
    assert_eq!(
        fake.calls(),
        [Call::ReadSettings, Call::ApplySetting(IosDeviceConfigurationSetting::Appearance, "\"dark\"".into())]
    );
}

#[tokio::test]
async fn every_mutation_reads_the_device_first_so_the_original_is_never_stale() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    for (value, previous) in [("XL", "L"), ("XXL", "XL"), ("XXXL", "XXL")] {
        let payload = IosDeviceToolsProvider::change_accessibility_setting(
            AccessibilitySettingKey::TextSize,
            value,
            &fake,
            &guard,
        )
        .await
        .unwrap();
        assert_eq!(payload.previous.value.as_deref(), Some(previous));
        assert_eq!(payload.current.value.as_deref(), Some(value));
    }
    let apply = |wire: &str| Call::ApplySetting(IosDeviceConfigurationSetting::TextSize, wire.into());
    assert_eq!(
        fake.calls(),
        [
            Call::ReadSettings,
            apply("\"extraLarge\""),
            Call::ReadSettings,
            apply("\"extraExtraLarge\""),
            Call::ReadSettings,
            apply("\"extraExtraExtraLarge\""),
        ]
    );
}

#[tokio::test]
async fn a_setting_changed_on_the_iphone_is_what_the_ledger_records_as_the_original() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    read_settings(AccessibilitySettingsReadMode::Full, &fake).await;
    fake.change_setting_on_device(IosDeviceConfigurationSetting::Appearance, "\"dark\"");

    let payload = IosDeviceToolsProvider::change_accessibility_setting(
        AccessibilitySettingKey::Appearance,
        "light",
        &fake,
        &guard,
    )
    .await
    .unwrap();
    assert_eq!(payload.previous.value.as_deref(), Some("dark"));
    let events = guard.events();
    let Some(GuardEvent::Record(_, original)) = events.last() else { panic!("expected the ledger record") };
    assert_eq!(*original, json!({ "setting": "appearance", "valueJSON": "\"dark\"" }));
}

#[tokio::test]
async fn a_failed_apply_invalidates_the_cache_so_the_next_mutation_rereads() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    let apply = |value: &'static str| {
        let (fake, guard) = (&fake, &guard);
        async move {
            IosDeviceToolsProvider::change_accessibility_setting(AccessibilitySettingKey::TextSize, value, fake, guard)
                .await
        }
    };
    let reads = || fake.calls().iter().filter(|call| **call == Call::ReadSettings).count();

    read_settings(AccessibilitySettingsReadMode::Full, &fake).await;
    apply("XL").await.unwrap();
    assert_eq!(reads(), 2);

    fake.set_failure(Some(IosDeviceServiceFailure::Timeout("slow".into())));
    assert!(matches!(apply("XXL").await, Err(IosDeviceCallError::Service(_))));

    fake.set_failure(None);
    let recovered = apply("XXL").await.unwrap();
    assert_eq!(recovered.previous.value.as_deref(), Some("XL"));
    assert_eq!(recovered.current.value.as_deref(), Some("XXL"));
    assert_eq!(reads(), 4);
}

#[tokio::test]
async fn text_size_and_color_filter_are_written_with_the_service_names() {
    use AccessibilitySettingKey as Key;
    let fake = FakeIosDeviceState::default();
    IosDeviceToolsProvider::change_accessibility_setting(Key::TextSize, "AX3", &fake, &FakeChangeGuard::default())
        .await
        .unwrap();
    assert!(
        fake.calls().contains(&Call::ApplySetting(
            IosDeviceConfigurationSetting::TextSize,
            "\"accessibilityExtraLarge\"".into()
        ))
    );
    let wire = |key, value| IosDeviceAccessibilityMapper::wire_json(key, value);
    assert_eq!(wire(Key::ColorFilter, "none").as_deref(), Some(r#"{"enabled":false}"#));
    assert_eq!(wire(Key::ColorFilter, "protanopia").as_deref(), Some(r#"{"enabled":true,"filterType":"Protanopia"}"#));
    assert_eq!(wire(Key::ReduceMotion, "on").as_deref(), Some("true"));
    assert_eq!(wire(Key::BoldText, "on"), None);
}

#[tokio::test]
async fn a_setting_or_value_outside_the_physical_catalog_is_refused_before_anything_runs() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    for (key, value) in [(AccessibilitySettingKey::BoldText, "on"), (AccessibilitySettingKey::Appearance, "sepia")] {
        let result = IosDeviceToolsProvider::change_accessibility_setting(key, value, &fake, &guard).await;
        assert!(matches!(result, Err(IosDeviceCallError::Trail(_))));
    }
    assert!(fake.calls().is_empty());
    assert!(guard.events().is_empty());
}

#[tokio::test]
async fn a_setting_the_device_will_not_read_is_not_changed() {
    let fake = FakeIosDeviceState::new(Script {
        settings: IosDeviceConfigurationSnapshot {
            values: HashMap::new(),
            unreadable: HashMap::from([(IosDeviceConfigurationSetting::ReduceMotion, "refused".to_owned())]),
        },
        ..Script::default()
    });
    let guard = FakeChangeGuard::default();
    let result = IosDeviceToolsProvider::change_accessibility_setting(
        AccessibilitySettingKey::ReduceMotion,
        "on",
        &fake,
        &guard,
    )
    .await;
    assert!(result.is_err());
    assert!(!guard.events().iter().any(|event| matches!(event, GuardEvent::Record(..))));
    assert!(!fake.calls().contains(&Call::ApplySetting(IosDeviceConfigurationSetting::ReduceMotion, "true".into())));
}

#[tokio::test]
async fn a_refused_confirmation_changes_no_setting() {
    let fake = FakeIosDeviceState::default();
    let result = IosDeviceToolsProvider::change_accessibility_setting(
        AccessibilitySettingKey::ReduceMotion,
        "on",
        &fake,
        &FakeChangeGuard::new(false),
    )
    .await;
    assert!(result.is_err());
    assert!(fake.calls().is_empty());
}

#[tokio::test]
async fn restoring_a_snapshot_rewrites_only_what_differs_and_confirms_by_reading() {
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    IosDeviceToolsProvider::change_accessibility_setting(AccessibilitySettingKey::ReduceMotion, "on", &fake, &guard)
        .await
        .unwrap();
    let snapshot = read_settings(AccessibilitySettingsReadMode::Full, &FakeIosDeviceState::default()).await.settings;
    IosDeviceToolsProvider::put_back_accessibility_settings(&snapshot, &fake, &guard).await.unwrap();
    let writes: Vec<String> = fake
        .calls()
        .into_iter()
        .filter_map(|call| match call {
            Call::ApplySetting(setting, value) => Some(format!("{}={value}", setting.as_str())),
            _ => None,
        })
        .collect();
    assert_eq!(writes, ["reduceMotion=true", "reduceMotion=false"]);
}

#[tokio::test]
async fn a_restore_snapshot_that_is_not_the_platform_catalog_is_refused() {
    let partial =
        [AccessibilitySettingState::new(AccessibilitySettingKey::Appearance, Some("dark".to_owned()), true, None)
            .unwrap()];
    let result = IosDeviceToolsProvider::put_back_accessibility_settings(
        &partial,
        &FakeIosDeviceState::default(),
        &FakeChangeGuard::default(),
    )
    .await;
    assert!(result.is_err());
}
