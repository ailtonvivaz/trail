//! The accessibility capability as the toolbox sees it. The tree and hit test are reads; the
//! changes and the service restart run in the Session's mutation order.

use std::future::Future;
use std::sync::{Arc, Mutex, PoisonError};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::{IosDeviceCallKind, IosDeviceStateToolsConnection};
use trail_ios_device_diagnostics::{IosDeviceMissingService, IosDeviceToolCall};
use trail_runtime::NormalizedPoint;
use trail_session::DeviceSessionAccess;
use trail_tools::{
    AccessibilityHitTestPayload, AccessibilityServiceRestartPayload, AccessibilitySettingKey,
    AccessibilitySettingMutationPayload, AccessibilitySettingState, AccessibilitySettingsPayload,
    AccessibilitySettingsReadMode, AccessibilityToolProvider, AccessibilityTreePayload, ToolCapabilityId,
    ToolSessionContext,
};

use crate::change_guard::IosDeviceSessionChangeGuard;
use crate::tool_provider::IosDeviceToolsProvider;
use trail_ios_device_accessibility::{IosDeviceAccessibilityServiceRestarting, IosDeviceAccessibilityTreeConnection};

/// Runs `operation` as one change of the Session and returns what it produced.
async fn in_order<T, F, Fut>(
    access: &DeviceSessionAccess,
    label: &str,
    omitted: &'static str,
    operation: F,
) -> TrailResult<T>
where
    T: Send + 'static,
    F: FnOnce() -> Fut + Send + 'static,
    Fut: Future<Output = TrailResult<T>> + Send + 'static,
{
    let produced = Arc::new(Mutex::new(None));
    let output = produced.clone();
    access
        .perform_ordered_mutation(label, true, move || async move {
            let value = operation().await?;
            *output.lock().unwrap_or_else(PoisonError::into_inner) = Some(value);
            Ok(())
        })
        .await?;
    let value = produced.lock().unwrap_or_else(PoisonError::into_inner).take();
    value.ok_or_else(|| TrailError::new(TrailErrorCode::Internal, omitted))
}

#[async_trait]
impl AccessibilityToolProvider for IosDeviceToolsProvider {
    async fn accessibility_tree(&self, context: &ToolSessionContext) -> TrailResult<AccessibilityTreePayload> {
        self.require_ios_device(context)?;
        let reading = IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Accessibility,
            "tree",
            IosDeviceMissingService::DeveloperDiskImage,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceAccessibilityTreeConnection>| async move {
                Ok(connection.read_accessibility_tree(None).await?)
            },
        )
        .await?;
        Self::tree_payload(&reading)
    }

    async fn accessibility_hit_test(
        &self,
        point: NormalizedPoint,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityHitTestPayload> {
        self.require_ios_device(context)?;
        let reading = IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Accessibility,
            "hitTest",
            IosDeviceMissingService::DeveloperDiskImage,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceAccessibilityTreeConnection>| async move {
                Ok(connection.accessibility_hit_test(point).await?)
            },
        )
        .await?;
        let node = reading
            .node
            .as_ref()
            .map(|node| Self::accessibility_node(node, reading.application_id.as_deref()))
            .transpose()?;
        Ok(AccessibilityHitTestPayload { geometry: reading.geometry, node })
    }

    async fn accessibility_settings(
        &self,
        mode: AccessibilitySettingsReadMode,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.require_ios_device(context)?;
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Accessibility,
            "settings.read",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::read_accessibility_settings(mode, connection.as_ref()).await
            },
        )
        .await
    }

    async fn apply_accessibility_setting(
        &self,
        key: AccessibilitySettingKey,
        value: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingMutationPayload> {
        self.require_ios_device(context)?;
        let (session, value) = (context.clone(), value.to_owned());
        in_order(
            &context.access,
            "tools.accessibility.settings.set",
            "The accessibility setting mutation omitted its confirmed result.",
            move || async move {
                let change_guard = IosDeviceSessionChangeGuard::new(&session.access);
                IosDeviceToolCall::state(
                    &session,
                    ToolCapabilityId::Accessibility,
                    "settings.set",
                    IosDeviceMissingService::OsVersion,
                    IosDeviceCallKind::Change,
                    |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                        Self::change_accessibility_setting(key, &value, connection.as_ref(), &change_guard).await
                    },
                )
                .await
            },
        )
        .await
    }

    async fn restore_accessibility_settings(
        &self,
        settings: &[AccessibilitySettingState],
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilitySettingsPayload> {
        self.require_ios_device(context)?;
        let (session, targets) = (context.clone(), settings.to_vec());
        in_order(
            &context.access,
            "tools.accessibility.settings.restore",
            "The accessibility settings restore omitted its result.",
            move || async move {
                let change_guard = IosDeviceSessionChangeGuard::new(&session.access);
                IosDeviceToolCall::state(
                    &session,
                    ToolCapabilityId::Accessibility,
                    "settings.restore",
                    IosDeviceMissingService::OsVersion,
                    IosDeviceCallKind::Change,
                    |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                        Self::put_back_accessibility_settings(&targets, connection.as_ref(), &change_guard).await
                    },
                )
                .await
            },
        )
        .await?;
        IosDeviceToolCall::state(
            context,
            ToolCapabilityId::Accessibility,
            "settings.restore",
            IosDeviceMissingService::OsVersion,
            IosDeviceCallKind::Read,
            |connection: Arc<dyn IosDeviceStateToolsConnection>| async move {
                Self::read_accessibility_settings(AccessibilitySettingsReadMode::Full, connection.as_ref()).await
            },
        )
        .await
    }

    /// Kills `axauditd` so launchd reopens it (the service that went silent). The connection asks
    /// the Session's confirmation itself (`accessibility.service.restart`, once per Session) before
    /// anything is killed. An ordered mutation: nothing else runs on the Session while the daemon
    /// restarts.
    async fn restart_accessibility_service(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<AccessibilityServiceRestartPayload> {
        self.require_ios_device(context)?;
        let session = context.clone();
        in_order(
            &context.access,
            "tools.accessibility.service.restart",
            "The accessibility service restart omitted its result.",
            move || async move {
                IosDeviceToolCall::state(
                    &session,
                    ToolCapabilityId::Accessibility,
                    "restartService",
                    IosDeviceMissingService::OsVersion,
                    IosDeviceCallKind::Change,
                    |connection: Arc<dyn IosDeviceAccessibilityServiceRestarting>| async move {
                        Self::restart_over(connection.as_ref()).await
                    },
                )
                .await
            },
        )
        .await
    }
}

impl IosDeviceToolsProvider {
    pub(crate) async fn restart_over(
        connection: &dyn IosDeviceAccessibilityServiceRestarting,
    ) -> Result<AccessibilityServiceRestartPayload, trail_ios_device_diagnostics::IosDeviceCallError> {
        let result = connection.restart_accessibility_service().await?;
        Ok(AccessibilityServiceRestartPayload {
            recovered: result.recovered,
            elapsed_milliseconds: result.elapsed_milliseconds,
        })
    }
}
