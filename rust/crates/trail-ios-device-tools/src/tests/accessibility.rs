//! Accessibility adjustments, the tree payload and the service restart.

use std::sync::atomic::{AtomicUsize, Ordering};

use async_trait::async_trait;
use serde_json::json;
use trail_base::TrailResult;
use trail_device::DeviceRestoreKey;
use trail_ios_device_accessibility::{
    IosDeviceAccessibilityRestartResult, IosDeviceAccessibilityServiceRestarting, IosDeviceAccessibilityTreeNode,
    IosDeviceAccessibilityTreeReading,
};
use trail_ios_device_contracts::*;
use trail_ios_device_diagnostics::IosDeviceCallError;
use trail_runtime::{ConfirmableEffect, ConfirmationRequest, ScreenGeometry, ScreenPoint, ScreenRect};
use trail_tools::{
    AccessibilityServiceRestartPayload, AccessibilitySettingKey, AccessibilitySettingsCatalog,
    AccessibilitySettingsReadMode, ToolCapabilityId, ToolCapabilityStatus, accessibility_limits,
};

use super::{Call, FakeChangeGuard, FakeIosDeviceState, GuardEvent, Script};
use crate::accessibility::IosDeviceAccessibilityMapper;
use crate::{IosDeviceStateCapabilities, IosDeviceToolsProvider};

const BUNDLE_ID: &str = "com.example.app";

#[test]
fn every_canonical_text_size_round_trips_through_the_camel_case_wire_name() {
    let expected = [
        ("XS", "extraSmall"),
        ("S", "small"),
        ("M", "medium"),
        ("L", "large"),
        ("XL", "extraLarge"),
        ("XXL", "extraExtraLarge"),
        ("XXXL", "extraExtraExtraLarge"),
        ("AX1", "accessibilityMedium"),
        ("AX2", "accessibilityLarge"),
        ("AX3", "accessibilityExtraLarge"),
        ("AX4", "accessibilityExtraExtraLarge"),
        ("AX5", "accessibilityExtraExtraExtraLarge"),
    ];
    assert_eq!(AccessibilitySettingsCatalog::IOS_CONTENT_SIZES, expected.map(|(canonical, _)| canonical));
    for (canonical, wire) in expected {
        let json = IosDeviceAccessibilityMapper::wire_json(AccessibilitySettingKey::TextSize, canonical).unwrap();
        assert_eq!(json, format!("\"{wire}\""));
        let value = IosDeviceAccessibilityMapper::catalog_value(AccessibilitySettingKey::TextSize, &json);
        assert_eq!(value.as_deref(), Some(canonical));
    }
}

async fn state_of(script: Script, key: AccessibilitySettingKey) -> (bool, Option<String>) {
    let payload = IosDeviceToolsProvider::read_accessibility_settings(
        AccessibilitySettingsReadMode::Full,
        &FakeIosDeviceState::new(script),
    )
    .await
    .unwrap();
    let state = payload.settings.into_iter().find(|state| state.key == key).unwrap();
    (state.supported, state.reason)
}

#[tokio::test]
async fn an_unknown_text_size_name_is_unsupported() {
    let mut script = Script::default();
    script.settings.values.clear();
    script.settings.values.insert(IosDeviceConfigurationSetting::TextSize, "\"extra-small\"".into());
    let state = state_of(script, AccessibilitySettingKey::TextSize).await;
    assert_eq!(state, (false, Some("ios_device_value_unrecognized".into())));
}

#[tokio::test]
async fn increase_contrast_is_read_by_its_action_and_set_through_the_typed_write() {
    let key = AccessibilitySettingKey::IncreaseContrast;
    let fake = FakeIosDeviceState::new(Script { increase_contrast: Some(true), ..Script::default() });
    let initial =
        IosDeviceToolsProvider::read_accessibility_settings(AccessibilitySettingsReadMode::Full, &fake).await.unwrap();
    let value = initial.settings.iter().find(|state| state.key == key).and_then(|state| state.value.clone());
    assert_eq!(value.as_deref(), Some("on"));
    assert_eq!(fake.invocations(), ["com.apple.coredevice.action.getdeviceincreasecontrast"]);

    let guard = FakeChangeGuard::default();
    let payload = IosDeviceToolsProvider::change_accessibility_setting(key, "off", &fake, &guard).await.unwrap();
    assert_eq!(payload.previous.value.as_deref(), Some("on"));
    assert_eq!(payload.current.value.as_deref(), Some("off"));
    assert!(
        fake.calls().contains(&Call::ApplySetting(IosDeviceConfigurationSetting::IncreaseContrast, "false".into()))
    );
    assert_eq!(
        guard.events().last(),
        Some(&GuardEvent::Record(
            DeviceRestoreKey::accessibility(IosDeviceConfigurationSetting::IncreaseContrast),
            json!({ "setting": "increaseContrast", "valueJSON": "true" }),
        ))
    );
}

#[tokio::test]
async fn a_refused_increase_contrast_getter_makes_it_unsupported() {
    let script = Script { increase_contrast: None, ..Script::default() };
    let state = state_of(script, AccessibilitySettingKey::IncreaseContrast).await;
    assert_eq!(state, (false, Some("ios_device_setting_unreadable".into())));
}

#[tokio::test]
async fn button_shapes_is_show_borders_on_the_wire() {
    let key = AccessibilitySettingKey::ButtonShapes;
    assert_eq!(IosDeviceAccessibilityMapper::setting(key), Some(IosDeviceConfigurationSetting::ShowBorders));
    let fake = FakeIosDeviceState::default();
    let guard = FakeChangeGuard::default();
    let payload = IosDeviceToolsProvider::change_accessibility_setting(key, "on", &fake, &guard).await.unwrap();
    assert_eq!(payload.previous.value.as_deref(), Some("off"));
    assert_eq!(payload.current.value.as_deref(), Some("on"));
    assert!(fake.calls().contains(&Call::ApplySetting(IosDeviceConfigurationSetting::ShowBorders, "true".into())));
    assert_eq!(
        guard.events().last(),
        Some(&GuardEvent::Record(
            DeviceRestoreKey::accessibility(IosDeviceConfigurationSetting::ShowBorders),
            json!({ "setting": "showBorders", "valueJSON": "false" }),
        ))
    );
}

// Tree

fn geometry() -> ScreenGeometry {
    let viewport = ScreenRect::new(0.0, 0.0, 402.0, 874.0).unwrap();
    ScreenGeometry::new(viewport, None, 3.0, None, None, None).unwrap()
}

fn reading(nodes: Vec<IosDeviceAccessibilityTreeNode>) -> IosDeviceAccessibilityTreeReading {
    IosDeviceAccessibilityTreeReading {
        application_id: BUNDLE_ID.into(),
        geometry: geometry(),
        nodes,
        truncation_reason: None,
        keyboard_frame: None,
    }
}

fn child(index: usize, role: &str) -> IosDeviceAccessibilityTreeNode {
    IosDeviceAccessibilityTreeNode {
        parent_index: Some(0),
        depth: 1,
        ..IosDeviceAccessibilityTreeNode::new(index, role)
    }
}

#[test]
fn the_payload_carries_the_app_on_every_node_the_roles_the_flags_and_the_keyboard_frame() {
    let nodes = vec![
        IosDeviceAccessibilityTreeNode {
            label: Some("Example".into()),
            ..IosDeviceAccessibilityTreeNode::new(0, "AXApplication")
        },
        IosDeviceAccessibilityTreeNode {
            label: Some("Pay".into()),
            identifier: Some("pay".into()),
            frame_in_screen_points: Some(ScreenRect::new(20.0, 100.0, 120.0, 44.0).unwrap()),
            native_role: "automation:9".into(),
            ..child(1, "AXButton")
        },
        IosDeviceAccessibilityTreeNode {
            subrole: Some("AXSecureTextField".into()),
            secure: true,
            ..child(2, "AXTextField")
        },
        IosDeviceAccessibilityTreeNode {
            value: Some("1".into()),
            checkable: true,
            checked: Some(true),
            activation_point_in_screen_points: Some(ScreenPoint::new(320.0, 200.0).unwrap()),
            ..child(3, "AXSwitch")
        },
    ];
    let keyboard = ScreenRect::new(0.0, 500.0, 402.0, 300.0).unwrap();
    let payload = IosDeviceToolsProvider::tree_payload(&IosDeviceAccessibilityTreeReading {
        keyboard_frame: Some(keyboard),
        ..reading(nodes)
    })
    .unwrap();

    assert_eq!(payload.application_id.as_deref(), Some(BUNDLE_ID));
    assert!(payload.nodes.iter().all(|node| node.application_id.as_deref() == Some(BUNDLE_ID)));
    let roles: Vec<Option<&str>> = payload.nodes.iter().map(|node| node.role.as_deref()).collect();
    assert_eq!(roles, ["AXApplication", "AXButton", "AXTextField", "AXSwitch"].map(Some));
    assert_eq!(payload.nodes[1].identifier.as_deref(), Some("pay"));
    assert_eq!(payload.nodes[1].native_role.as_deref(), Some("automation:9"));
    assert!(payload.nodes[2].secure && payload.nodes[2].value.is_none());
    assert_eq!(payload.nodes[3].checked, Some(true));
    assert_eq!(payload.nodes[3].activation_point_in_screen_points, Some(ScreenPoint::new(320.0, 200.0).unwrap()));
    assert_eq!(payload.keyboard_frame, Some(keyboard));
    assert_eq!(payload.truncation_reason, None);
}

#[test]
fn a_walk_longer_than_the_bound_is_cut_at_it_and_says_node_limit() {
    let limit = accessibility_limits::MAXIMUM_NODE_COUNT;
    let nodes = (0..limit + 5)
        .map(|index| match index {
            0 => IosDeviceAccessibilityTreeNode::new(0, "AXGroup"),
            _ => child(index, "AXGroup"),
        })
        .collect();
    let payload = IosDeviceToolsProvider::tree_payload(&reading(nodes)).unwrap();
    assert_eq!(payload.nodes.len(), limit);
    assert_eq!(payload.truncation_reason.as_deref(), Some("node_limit"));
}

#[test]
fn a_walk_the_phone_cut_keeps_its_own_reason() {
    let cut = IosDeviceAccessibilityTreeReading {
        truncation_reason: Some("time_budget".into()),
        ..reading(vec![IosDeviceAccessibilityTreeNode::new(0, "AXApplication")])
    };
    let payload = IosDeviceToolsProvider::tree_payload(&cut).unwrap();
    assert_eq!(payload.truncation_reason.as_deref(), Some("time_budget"));
}

#[test]
fn a_hit_node_maps_like_a_tree_node_with_the_owner_the_connection_named() {
    let node = IosDeviceAccessibilityTreeNode::new(0, "AXButton");
    let owned = IosDeviceToolsProvider::accessibility_node(&node, Some(BUNDLE_ID)).unwrap();
    assert_eq!(owned.application_id.as_deref(), Some(BUNDLE_ID));
    assert_eq!(IosDeviceToolsProvider::accessibility_node(&node, None).unwrap().application_id, None);
}

#[test]
fn the_accessibility_capability_offers_the_tree_and_the_hit_test_next_to_the_settings() {
    let report = IosDeviceStateCapabilities::report(&[IosDeviceServiceName::CONFIGURATION.to_owned()], true);
    let entry = report.iter().find(|entry| entry.id == ToolCapabilityId::Accessibility).unwrap();
    for operation in ["tree", "hitTest", "settings.read", "settings.set", "settings.restore", "restartService"] {
        assert!(
            entry.operations.iter().any(|entry| entry.id == operation && entry.status == ToolCapabilityStatus::Ready)
        );
    }
    let without = IosDeviceStateCapabilities::report(&[], true);
    let entry = without.iter().find(|entry| entry.id == ToolCapabilityId::Accessibility).unwrap();
    assert!(
        entry.operations.iter().all(|operation| {
            operation.status == ToolCapabilityStatus::Unavailable && operation.diagnostic.is_some()
        })
    );
}

// Restart

struct FakeRestartingConnection {
    outcome: TrailResult<IosDeviceAccessibilityRestartResult>,
    restarts: AtomicUsize,
}

impl FakeRestartingConnection {
    fn new(outcome: TrailResult<IosDeviceAccessibilityRestartResult>) -> Self {
        Self { outcome, restarts: AtomicUsize::new(0) }
    }
}

#[async_trait]
impl IosDeviceAccessibilityServiceRestarting for FakeRestartingConnection {
    async fn restart_accessibility_service(&self) -> TrailResult<IosDeviceAccessibilityRestartResult> {
        self.restarts.fetch_add(1, Ordering::SeqCst);
        self.outcome.clone()
    }
}

#[tokio::test]
async fn the_connections_result_becomes_the_payload_once() {
    let connection = FakeRestartingConnection::new(Ok(IosDeviceAccessibilityRestartResult {
        recovered: true,
        elapsed_milliseconds: 1_800,
    }));
    let payload = IosDeviceToolsProvider::restart_over(&connection).await.unwrap();
    assert_eq!(payload, AccessibilityServiceRestartPayload { recovered: true, elapsed_milliseconds: 1_800 });
    assert_eq!(connection.restarts.load(Ordering::SeqCst), 1);
}

#[tokio::test]
async fn a_service_that_did_not_come_back_is_reported_not_failed() {
    let connection = FakeRestartingConnection::new(Ok(IosDeviceAccessibilityRestartResult {
        recovered: false,
        elapsed_milliseconds: 5_000,
    }));
    let payload = IosDeviceToolsProvider::restart_over(&connection).await.unwrap();
    assert!(!payload.recovered);
    assert_eq!(payload.elapsed_milliseconds, 5_000);
}

#[tokio::test]
async fn a_refused_confirmation_reaches_the_caller_as_confirmation_required() {
    let refusal = ConfirmationRequest::new(
        ConfirmableEffect::ACCESSIBILITY_SERVICE_RESTART,
        "Kills the iPhone's accessibility daemon.",
    )
    .required_error();
    let connection = FakeRestartingConnection::new(Err(refusal.clone()));
    let result = IosDeviceToolsProvider::restart_over(&connection).await;
    assert_eq!(result, Err(IosDeviceCallError::Trail(refusal)));
}
