//! The accessibility tree and settings, read by the Simulator's accessibility tools.

use std::path::Path;

use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_ios_accessibility::IOS_ACCESSIBILITY_SETTINGS_PREFERENCE_FILES;
use trail_runtime::NormalizedPoint;
use trail_tools::{
    AccessibilityHitTestPayload, AccessibilityServiceRestartPayload, AccessibilitySettingKey,
    AccessibilitySettingMutationPayload, AccessibilitySettingState, AccessibilitySettingsChangeObserving,
    AccessibilitySettingsPayload, AccessibilitySettingsReadMode, AccessibilityToolProvider, AccessibilityTreePayload,
    ToolSessionContext,
};

use crate::permissions::{IosSimulatorPermissionsChangeWatcher, IosSimulatorWatchTarget, simulator_data_directory};
use crate::provider::IosSimulatorToolsProvider;

#[async_trait]
impl AccessibilityToolProvider for IosSimulatorToolsProvider {
    async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload> {
        self.accessibility.accessibility_tree(context).await
    }

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        self.accessibility.accessibility_hit_test(point, context).await
    }

    async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.accessibility.accessibility_settings(mode, context).await
    }

    async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        self.accessibility.apply_accessibility_setting(key, value, context).await
    }

    async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.accessibility.restore_accessibility_settings(settings, context).await
    }

    async fn restart_accessibility_service(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload> {
        self.accessibility.restart_accessibility_service(context).await
    }
}

#[async_trait]
impl AccessibilitySettingsChangeObserving for IosSimulatorToolsProvider {
    /// Signals on writes to the preference files the accessibility settings persist to, inside the
    /// device's data directory (file-system events, no process spawned). cfprefsd replaces them
    /// atomically, which the folder watch sees. A signal is any change to them, not only a setting
    /// the catalog lists: the reader drops an unchanged reading.
    async fn accessibility_settings_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        self.require_device(device_id, "The iOS Simulator Tools provider cannot serve this device namespace.")?;
        let udid = device_id.native_identifier();
        let data = simulator_data_directory(udid);
        let targets = accessibility_settings_targets(&data);
        Ok(IosSimulatorPermissionsChangeWatcher::open(targets, &data, &format!("ax-{udid}")))
    }
}

pub(crate) fn accessibility_settings_targets(data: &Path) -> Vec<IosSimulatorWatchTarget> {
    vec![IosSimulatorWatchTarget::new(data.join("Library/Preferences"), &IOS_ACCESSIBILITY_SETTINGS_PREFERENCE_FILES)]
}
