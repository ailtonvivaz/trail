use crate::accessibility::{
    AccessibilityHitTestPayload, AccessibilityServiceRestartPayload, AccessibilitySettingKey,
    AccessibilitySettingMutationPayload, AccessibilitySettingState, AccessibilitySettingsPayload,
    AccessibilitySettingsReadMode, AccessibilityTreePayload,
};
use crate::toolbox::{ToolProvider, ToolSessionContext};
use async_trait::async_trait;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_runtime::NormalizedPoint;

#[async_trait]
pub trait AccessibilityToolProvider: ToolProvider {
    async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload>;

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload>;

    async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload>;

    async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload>;

    async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload>;

    /// Restarts the device's accessibility service when it went silent. A platform without one to
    /// restart answers `capability_unavailable`; the physical iOS provider restarts `axauditd` after
    /// the Session's confirmation.
    async fn restart_accessibility_service(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload>;
}

/// An accessibility provider that can tell when the device's accessibility settings may have
/// changed outside Trail, so an observer re-reads on a platform signal instead of on a blind timer.
///
/// Optional: a provider without it is observed on the safety interval alone. A signal carries no
/// value, only "read again"; it may fire for changes that are not a setting (the reader drops an
/// equal reading), but it must not miss one the read would see. The signal watches host state and
/// needs no Session.
#[async_trait]
pub trait AccessibilitySettingsChangeObserving: AccessibilityToolProvider {
    /// Signals until the stream is dropped, which releases whatever the provider holds for it. A
    /// signal must not cost a device round trip.
    async fn accessibility_settings_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>>;
}
