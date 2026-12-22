use super::{ToolSessionContext, TrailToolbox};
use crate::accessibility::{
    AccessibilityHitTestResult, AccessibilityServiceRestartResult, AccessibilitySettingKey,
    AccessibilitySettingMutationResult, AccessibilitySettingState, AccessibilitySettingsCatalog,
    AccessibilitySettingsChangeObserving, AccessibilitySettingsPayload, AccessibilitySettingsReadMode,
    AccessibilitySettingsResult, AccessibilityToolProvider, AccessibilityTreeBuilder, AccessibilityTreeOptions,
    AccessibilityTreeResult,
};
use std::sync::Arc;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult, capability_of};
use trail_runtime::NormalizedPoint;
use trail_session::DeviceSessionAccess;

impl TrailToolbox {
    /// The canonical accessibility tree (`AccessibilityTreeBuilder`), the same for the API, CLI, MCP
    /// and Desktop.
    pub async fn accessibility_tree(
        &self,
        options: &AccessibilityTreeOptions,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilityTreeResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.accessibility_provider(&context)?.accessibility_tree(&context).await?;
        Ok(AccessibilityTreeResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            document: AccessibilityTreeBuilder::document(&payload, context.device_id().namespace(), options),
        })
    }

    pub async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilityHitTestResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.accessibility_provider(&context)?.accessibility_hit_test(point, &context).await?;
        Ok(AccessibilityHitTestResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            point,
            geometry: payload.geometry,
            node: payload.node,
        })
    }

    pub async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilitySettingsResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.accessibility_provider(&context)?.accessibility_settings(mode, &context).await?;
        Ok(settings_result(payload, &context))
    }

    /// The platform's catalog (its keys and steps) is the provider's; it validates the value.
    pub async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilitySettingMutationResult> {
        let context = ToolSessionContext::new(access);
        let payload =
            self.accessibility_provider(&context)?.apply_accessibility_setting(key, value, &context).await?;
        Ok(AccessibilitySettingMutationResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            previous: payload.previous,
            current: payload.current,
        })
    }

    pub async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilitySettingsResult> {
        AccessibilitySettingsCatalog::validate_restore_snapshot(settings, None)?;
        let context = ToolSessionContext::new(access);
        let payload =
            self.accessibility_provider(&context)?.restore_accessibility_settings(settings, &context).await?;
        Ok(settings_result(payload, &context))
    }

    /// Restarts the device's accessibility service; the provider asks for confirmation itself.
    pub async fn restart_accessibility_service(
        &self,
        access: &DeviceSessionAccess,
    ) -> TrailResult<AccessibilityServiceRestartResult> {
        let context = ToolSessionContext::new(access);
        let payload = self.accessibility_provider(&context)?.restart_accessibility_service(&context).await?;
        Ok(AccessibilityServiceRestartResult {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            recovered: payload.recovered,
            elapsed_milliseconds: payload.elapsed_milliseconds,
        })
    }

    /// Opens the provider's accessibility settings change signal. A provider without one answers
    /// `capability_unavailable`: the observer then re-reads on its safety interval only.
    pub async fn accessibility_settings_changes(&self, device_id: &DeviceId) -> TrailResult<EventStream<()>> {
        let provider = self.provider_of(device_id.namespace())?;
        let Some(observing) = capability_of::<dyn AccessibilitySettingsChangeObserving, _>(&provider) else {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not signal accessibility settings changes.",
            )
            .detail("providerId", provider.provider_id())
            .detail("capability", "accessibility")
            .detail("operation", "observe"));
        };
        observing.accessibility_settings_changes(device_id).await
    }

    fn accessibility_provider(&self, context: &ToolSessionContext) -> TrailResult<Arc<dyn AccessibilityToolProvider>> {
        let (_, provider) = self.tool::<dyn AccessibilityToolProvider>(context, |base| {
            TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "The Tool provider does not implement accessibility inspection.",
            )
            .detail("providerId", base.provider_id())
            .detail("namespace", context.device_id().namespace().as_str())
            .detail("capability", "accessibility")
        })?;
        Ok(provider)
    }
}

fn settings_result(payload: AccessibilitySettingsPayload, context: &ToolSessionContext) -> AccessibilitySettingsResult {
    AccessibilitySettingsResult {
        device_id: context.device_id().clone(),
        session_id: context.session_id().to_owned(),
        generation: context.generation(),
        mode: payload.mode,
        catalog: payload.catalog,
        settings: payload.settings,
    }
}
