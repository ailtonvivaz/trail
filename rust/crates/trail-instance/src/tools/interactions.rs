use super::{Feature, PermissionChange, Provider};
use async_trait::async_trait;
use std::time::Duration;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_tools::{
    AppPermission, AppPermissionsProviderPayload, BiometricEnrollmentChangeObserving, BiometricMatchOutcome,
    BiometricModality, BiometricPromptProviderPayload, BiometricsToolProvider, ClipboardChangeObserving,
    ClipboardToolProvider, PermissionChangeImpact, PermissionKind, PermissionStatus, PermissionsChangeObserving,
    PermissionsToolProvider, ToolSessionContext,
};

#[async_trait]
impl ClipboardToolProvider for Provider {
    async fn read_clipboard(&self, context: &ToolSessionContext) -> TrailResult<String> {
        self.with(context, |connection| async move { connection.service(Feature::Clipboard)?.read_clipboard().await })
            .await
    }
    async fn write_clipboard(&self, text: &str, context: &ToolSessionContext) -> TrailResult<()> {
        self.with(context, |connection| async move {
            let service = connection.service(Feature::Clipboard)?;
            service.write_clipboard(text).await?;
            connection.events.clipboard.notify_all();
            if service.read_clipboard().await? != text {
                return Err(crate::uncertain());
            }
            Ok(())
        })
        .await
    }
}

#[async_trait]
impl ClipboardChangeObserving for Provider {
    async fn clipboard_changes(&self, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.with(context, |connection| async move {
            connection.require_feature(Feature::Clipboard)?;
            Ok(connection.events.clipboard.changes(None))
        })
        .await
    }
}

impl Provider {
    async fn permissions(
        &self,
        bundle: &str,
        change: Option<PermissionChange>,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        self.with(context, |connection| async move {
            connection.require_app(bundle)?;
            if let Some(PermissionChange::Reset) = change {
                connection.require_feature(Feature::ResetPermissions)?;
            }
            let result = connection.service(Feature::Permissions)?.permissions(change).await?;
            if change.is_some() {
                connection.events.permissions.notify_all();
                connection.events.screen.notify_all();
                if matches!(
                    change,
                    Some(PermissionChange::Reset | PermissionChange::Set(PermissionKind::Microphone, _))
                ) {
                    connection.events.microphone.signal.notify_all();
                }
            }
            if result.bundle_id != bundle {
                return Err(crate::invalid_reply("permission_application"));
            }
            if let Some(PermissionChange::Set(kind, status)) = change
                && !result.permissions.iter().any(|p| p.kind == kind && p.status == status)
            {
                return Err(crate::uncertain());
            }
            if matches!(change, Some(PermissionChange::Reset))
                && result
                    .permissions
                    .iter()
                    .any(|p| !p.settable_statuses.is_empty() && p.status != PermissionStatus::NotDetermined)
            {
                return Err(crate::uncertain());
            }
            Ok(result)
        })
        .await
    }
}

/// These grants change in the running app. Clients use the impact for each
/// choice to decide whether to confirm a restart before sending it.
pub fn simulated_permission(
    kind: PermissionKind,
    status: PermissionStatus,
    choices: Vec<PermissionStatus>,
    native_identifiers: Vec<String>,
) -> AppPermission {
    let impacts = choices.iter().map(|&choice| (choice, PermissionChangeImpact::None)).collect();
    AppPermission::new(kind, status, choices, native_identifiers, impacts, None)
}

#[async_trait]
impl PermissionsToolProvider for Provider {
    async fn list_permissions(
        &self,
        bundle: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        self.permissions(bundle, None, context).await
    }
    async fn set_permission(
        &self,
        bundle: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        self.permissions(bundle, Some(PermissionChange::Set(kind, status)), context).await
    }
    async fn reset_permissions(
        &self,
        bundle: &str,
        context: &ToolSessionContext,
    ) -> TrailResult<AppPermissionsProviderPayload> {
        self.permissions(bundle, Some(PermissionChange::Reset), context).await
    }
}

#[async_trait]
impl PermissionsChangeObserving for Provider {
    fn permissions_safety_interval(&self) -> Duration {
        Duration::from_secs(30)
    }
    async fn permission_changes(&self, bundle: &str, context: &ToolSessionContext) -> TrailResult<EventStream<()>> {
        self.with(context, |connection| async move {
            connection.require_app(bundle)?;
            connection.require_feature(Feature::Permissions)?;
            Ok(connection.events.permissions.changes(None))
        })
        .await
    }
}

#[async_trait]
impl BiometricsToolProvider for Provider {
    async fn detect_biometric_prompt(
        &self,
        context: &ToolSessionContext,
    ) -> TrailResult<BiometricPromptProviderPayload> {
        self.with(
            context,
            |connection| async move { connection.service(Feature::Biometrics)?.biometric_prompt().await },
        )
        .await
    }
    async fn biometric_sensor(&self, context: &ToolSessionContext) -> Option<BiometricModality> {
        match self
            .with(context, |connection| async move { Ok(connection.service(Feature::Biometrics)?.biometric_sensor()) })
            .await
        {
            Ok(sensor) => sensor,
            Err(error) => {
                trail_logging::Logger::new(trail_logging::Area::Tools, "instance-biometrics")
                    .debug("Sensor unavailable", &[("error.code", trail_logging::LogValue::public(error.code))]);
                None
            }
        }
    }
    async fn biometric_enrollment(&self, context: &ToolSessionContext) -> TrailResult<bool> {
        self.with(context, |connection| async move { connection.service(Feature::Biometrics)?.enrollment(None).await })
            .await
    }
    async fn set_biometric_enrollment(&self, enrolled: bool, context: &ToolSessionContext) -> TrailResult<bool> {
        self.with(context, |connection| async move {
            let value = connection.service(Feature::Biometrics)?.enrollment(Some(enrolled)).await?;
            connection.events.biometrics.notify_all();
            connection.events.screen.notify_all();
            if value != enrolled {
                return Err(crate::uncertain());
            }
            Ok(value)
        })
        .await
    }
    async fn respond_to_biometric_prompt(
        &self,
        outcome: BiometricMatchOutcome,
        context: &ToolSessionContext,
    ) -> TrailResult<()> {
        self.with(context, |connection| async move {
            connection.service(Feature::Biometrics)?.biometric_answer(outcome).await?;
            connection.events.input();
            Ok(())
        })
        .await
    }
}

#[async_trait]
impl BiometricEnrollmentChangeObserving for Provider {
    async fn biometric_enrollment_changes(&self, id: &DeviceId) -> TrailResult<EventStream<()>> {
        Ok(self.instances.events(id)?.biometrics.changes(None))
    }
}
