//! Adapt the engine's accessibility nodes once on the host. The shared
//! AccessibilityTreeBuilder owns role normalization, filtering, order and redaction.
use super::{Provider, SETTINGS};
use crate::{unavailable, uncertain};
use async_trait::async_trait;
use trail_base::{DeviceId, DeviceNamespace, EventStream, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{NormalizedPoint, PerceptionRole, PlatformPerceptionObservation};
use trail_tools::{
    AccessibilityHitTestPayload, AccessibilityNode, AccessibilityNodeInit, AccessibilityServiceRestartPayload,
    AccessibilitySettingKey, AccessibilitySettingMutationPayload, AccessibilitySettingState,
    AccessibilitySettingsCatalog, AccessibilitySettingsChangeObserving, AccessibilitySettingsPayload,
    AccessibilitySettingsReadMode, AccessibilityToolProvider, AccessibilityTreePayload, ToolSessionContext,
    accessibility_limits,
};

fn ios_role(role: &str, secure: bool) -> &str {
    if secure {
        return "AXSecureTextField";
    }
    match role {
        "application" => "AXApplication",
        "button" => "AXButton",
        "textField" => "AXTextField",
        "text" => "AXStaticText",
        "header" => "AXHeading",
        "switch" => "AXSwitch",
        "image" => "AXImage",
        "searchField" => "AXSearchField",
        "slider" => "AXSlider",
        "link" => "AXLink",
        "scrollView" => "AXScrollArea",
        "cell" => "AXCell",
        "tabBar" => "AXTabBar",
        "picker" => "AXPicker",
        _ => role,
    }
}

fn payload(
    namespace: DeviceNamespace,
    observation: PlatformPerceptionObservation,
) -> TrailResult<AccessibilityTreePayload> {
    let limit = accessibility_limits::MAXIMUM_NODE_COUNT;
    let mut truncation = observation.truncation_reason;
    if observation.nodes.len() > limit {
        truncation = Some("node_limit".into());
    }
    let mut nodes: Vec<AccessibilityNode> = Vec::with_capacity(observation.nodes.len().min(limit));
    for item in observation.nodes.into_iter().take(limit) {
        let depth = if let Some(parent) = item.parent_index {
            nodes
                .get(parent)
                .ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::ProtocolMismatch,
                        "An accessibility parent must precede its children.",
                    )
                })?
                .depth
                + 1
        } else {
            0
        };
        if depth > accessibility_limits::MAXIMUM_DEPTH {
            truncation = Some("depth_limit".into());
            break;
        }
        let secure = item.role == PerceptionRole::SecureTextField;
        let role = if namespace == DeviceNamespace::IosInstance {
            ios_role(&item.platform_role, secure).to_owned()
        } else {
            item.platform_role.clone()
        };
        nodes.push(AccessibilityNode::new(AccessibilityNodeInit {
            index: nodes.len(),
            parent_index: item.parent_index,
            depth,
            role: Some(role),
            native_role: Some(item.platform_role),
            frame_in_screen_points: Some(item.frame_in_screen_points),
            activation_point_in_screen_points: item.activation_point_in_screen_points,
            label: item.label.or(item.title),
            identifier: item.accessibility_identifier,
            placeholder: item.placeholder,
            value: if secure { None } else { item.value },
            secure,
            enabled: Some(item.enabled),
            focused: item.focused,
            selected: item.selected,
            heading: item.heading,
            checkable: item.checkable,
            checked: item.checked,
            application_id: Some(observation.application_id.clone()),
            ..Default::default()
        })?);
    }
    AccessibilityTreePayload::new(observation.geometry, nodes, Some(observation.application_id), truncation, None)
}

fn supported(
    snapshot: &AccessibilitySettingsPayload,
    key: AccessibilitySettingKey,
) -> TrailResult<AccessibilitySettingState> {
    snapshot
        .settings
        .iter()
        .find(|state| state.key == key && state.supported)
        .cloned()
        .ok_or_else(|| unavailable("set_accessibility_settings"))
}

#[async_trait]
impl AccessibilityToolProvider for Provider {
    async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload> {
        self.with(context, |connection| async move { payload(self.namespace, connection.read_elements(None).await?.0) })
            .await
    }

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        self.with(context, |connection| async move {
            connection.require_feature(crate::Feature::HitTest)?;
            let (observation, index) = connection.read_elements(Some(point)).await?;
            let tree = payload(self.namespace, observation)?;
            let node = index
                .map(|n| tree.nodes.get(n).cloned().ok_or_else(|| crate::invalid_reply("accessibility_hit")))
                .transpose()?;
            Ok(AccessibilityHitTestPayload { geometry: tree.geometry, node })
        })
        .await
    }

    async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.with(context, |connection| async move { connection.service_for(SETTINGS)?.settings(mode).await }).await
    }

    async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        self.with(context, |connection| async move {
            let service = connection.service_for(SETTINGS)?;
            let snapshot = service.settings(AccessibilitySettingsReadMode::Full).await?;
            AccessibilitySettingsCatalog::validate(key, value, &snapshot.catalog)?;
            let previous = supported(&snapshot, key)?;
            if previous.value.as_deref() != Some(value) {
                service.change_setting(key, value).await?;
                connection.events.accessibility.notify_all();
                connection.events.screen.notify_all();
            }
            let current = supported(&service.settings(AccessibilitySettingsReadMode::Full).await?, key)?;
            if current.value.as_deref() != Some(value) {
                return Err(uncertain());
            }
            Ok(AccessibilitySettingMutationPayload { previous, current })
        })
        .await
    }

    async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.with(context, |connection| async move {
            let service = connection.service_for(SETTINGS)?;
            let snapshot = service.settings(AccessibilitySettingsReadMode::Full).await?;
            let keys = snapshot.catalog.iter().map(|d| d.key).collect::<Vec<_>>();
            AccessibilitySettingsCatalog::validate_restore_snapshot(settings, Some(&keys))?;
            for state in settings {
                if let Some(value) = &state.value {
                    supported(&snapshot, state.key)?;
                    AccessibilitySettingsCatalog::validate(state.key, value, &snapshot.catalog)?;
                }
            }
            for (old, state) in snapshot.settings.iter().zip(settings) {
                if old.value != state.value
                    && let Some(value) = &state.value
                {
                    service.change_setting(state.key, value).await?;
                    connection.events.accessibility.notify_all();
                    connection.events.screen.notify_all();
                }
            }
            let current = service.settings(AccessibilitySettingsReadMode::Full).await?;
            if settings.iter().zip(&current.settings).any(|(a, b)| a.supported && a.value != b.value) {
                return Err(uncertain());
            }
            Ok(current)
        })
        .await
    }

    async fn restart_accessibility_service(
        &self,
        _: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload> {
        Err(unavailable("restart_accessibility_service"))
    }
}

#[async_trait]
impl AccessibilitySettingsChangeObserving for Provider {
    async fn accessibility_settings_changes(&self, id: &DeviceId) -> TrailResult<EventStream<()>> {
        Ok(self.instances.events(id)?.accessibility.changes(None))
    }
}
