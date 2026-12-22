//! The accessibility tree and the accessibility settings of a device.

use trail_api as api;
use trail_client_models::{
    AccessibilityHitTestResult, AccessibilityServiceRestartResult, AccessibilitySettingKey,
    AccessibilitySettingMutationResult, AccessibilitySettingState, AccessibilitySettingsReadMode,
    AccessibilitySettingsResult, AccessibilityTreeResult, NormalizedPoint,
};

use super::{invalid_argument, mapped, protocol_mismatch, send, validate_resolved_device_id};
use crate::{TrailClient, TrailClientResult};

impl TrailClient {
    pub async fn capture_accessibility_tree(
        &self,
        device_id: &str,
        detail: api::AccessibilityTreeDetail,
        application_id: Option<&str>,
        include: &[api::AccessibilityTreeLayer],
    ) -> TrailClientResult<AccessibilityTreeResult> {
        self.validate_operation_identity(device_id)?;
        if application_id.is_some_and(|id| id.is_empty() || id.len() > 255) {
            return Err(invalid_argument("Accessibility tree application filter must be a non-empty identifier."));
        }
        let request = api::AccessibilityTreeRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            detail: Some(detail),
            application_id: application_id.map(str::to_owned),
            include: (!include.is_empty()).then(|| include.to_vec()),
        };
        let result: AccessibilityTreeResult = mapped(send!(self, capture_accessibility_tree, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.tree")?;
        Ok(result)
    }

    pub async fn accessibility_hit_test(
        &self,
        device_id: &str,
        point: NormalizedPoint,
    ) -> TrailClientResult<AccessibilityHitTestResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::AccessibilityHitTestRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            point: point.into(),
        };
        let result: AccessibilityHitTestResult = mapped(send!(self, accessibility_hit_test, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.hitTest")?;
        if result.point != point {
            return Err(protocol_mismatch("The daemon returned an accessibility hit-test for a different request."));
        }
        Ok(result)
    }

    pub async fn read_accessibility_settings(
        &self,
        device_id: &str,
        mode: api::AccessibilitySettingsReadMode,
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::AccessibilitySettingsRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            mode,
        };
        let result: AccessibilitySettingsResult = mapped(send!(self, read_accessibility_settings, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.settings")?;
        if AccessibilitySettingsReadMode::from_raw(mode.as_str()) != Some(result.mode) {
            return Err(protocol_mismatch("The daemon returned accessibility settings for a different request."));
        }
        Ok(result)
    }

    pub async fn apply_accessibility_setting(
        &self,
        device_id: &str,
        key: api::AccessibilitySettingKey,
        value: &str,
    ) -> TrailClientResult<AccessibilitySettingMutationResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::AccessibilitySettingMutationRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            key,
            value: value.to_owned(),
        };
        let result: AccessibilitySettingMutationResult = mapped(send!(self, apply_accessibility_setting, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.setting")?;
        if AccessibilitySettingKey::from_raw(key.as_str()) != Some(result.current.key)
            || result.current.value.as_deref() != Some(value)
        {
            return Err(protocol_mismatch("The daemon did not confirm the requested accessibility setting."));
        }
        Ok(result)
    }

    pub async fn restart_accessibility_service(
        &self,
        device_id: &str,
    ) -> TrailClientResult<AccessibilityServiceRestartResult> {
        self.validate_operation_identity(device_id)?;
        let request = api::AccessibilityServiceRestartRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
        };
        let result: AccessibilityServiceRestartResult = mapped(send!(self, restart_accessibility_service, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.serviceRestart")?;
        Ok(result)
    }

    /// Puts back a full settings snapshot read from the same device.
    pub async fn restore_accessibility_settings(
        &self,
        device_id: &str,
        settings: &[AccessibilitySettingState],
    ) -> TrailClientResult<AccessibilitySettingsResult> {
        self.validate_operation_identity(device_id)?;
        let keys: Vec<_> = settings.iter().map(|setting| setting.key).collect();
        if keys.is_empty() || !AccessibilitySettingKey::is_canonical(&keys) {
            return Err(invalid_argument("Accessibility restore requires one full settings snapshot of the device."));
        }
        let request = api::AccessibilitySettingsRestoreRequest {
            device_id: device_id.to_owned(),
            client_kind: self.client_kind,
            client_instance_id: self.client_instance_id.clone(),
            settings: settings.iter().map(Into::into).collect(),
        };
        let result: AccessibilitySettingsResult = mapped(send!(self, restore_accessibility_settings, request))?;
        validate_resolved_device_id(&result.device_id, "accessibility.restore")?;
        let restored = settings
            .iter()
            .all(|wanted| result.settings.iter().any(|found| found.key == wanted.key && found.value == wanted.value));
        if result.mode != AccessibilitySettingsReadMode::Full || !restored {
            return Err(protocol_mismatch("The daemon did not confirm the restored accessibility settings."));
        }
        Ok(result)
    }
}
