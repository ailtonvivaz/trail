//! The device's tools: permissions, clipboard, biometrics, language and region, app data,
//! performance, logs and the network proxy.

use std::time::Duration;

use trail_base::{DeviceId, TrailResult};
use trail_diagnostics::{
    AppDataContentResult, AppDataListSourcesRequest, AppDataReadContentRequest, AppDataReadTableRequest,
    AppDataSourceListResult, AppDataTableResult, LogArchiveExportRequest, LogArchiveExportResult, LogBackfillRequest,
    LogBackfillResult, PerformanceSample, PerformanceSampleRequest,
};
use trail_network::{
    NetworkProxyClearResult, NetworkProxyConfiguration, NetworkProxyConfigurationResult, NetworkProxyProbeRequest,
    NetworkProxyProbeResult,
};
use trail_runtime::SessionOwnerRequest;
use trail_tools::{
    AppPermissionsResult, BiometricEnrollmentResult, BiometricMatchOutcome, BiometricMatchResult,
    BiometricPromptResult, ClipboardReadResult, ClipboardWriteResult, PermissionKind, PermissionMutationResult,
    PermissionStatus, RegionalChanges, RegionalMutationResult, RegionalPreviewResult, RegionalSettingsResult,
    ToolCapabilityReport,
};

use super::DaemonApplication;
use super::signals::notify_when_done;

impl DaemonApplication {
    pub async fn tool_capabilities(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ToolCapabilityReport> {
        self.require_admission()?;
        self.runtime.tool_capabilities(device_id, owner).await
    }

    pub async fn read_log_backfill(
        &self,
        device_id: &DeviceId,
        request: &LogBackfillRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LogBackfillResult> {
        self.require_admission()?;
        self.runtime.read_log_backfill(device_id, request, owner).await
    }

    pub async fn export_log_archive(
        &self,
        device_id: &DeviceId,
        request: &LogArchiveExportRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<LogArchiveExportResult> {
        self.require_admission()?;
        self.runtime.export_log_archive(device_id, request, owner).await
    }

    pub async fn sample_performance(
        &self,
        device_id: &DeviceId,
        request: &PerformanceSampleRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PerformanceSample> {
        self.require_admission()?;
        self.runtime.sample_performance(device_id, request, owner).await
    }

    pub async fn list_app_permissions(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppPermissionsResult> {
        self.require_admission()?;
        self.runtime.list_app_permissions(device_id, bundle_id, owner).await
    }

    /// How often the `permissions` topic re-reads without a signal, per the device's provider.
    pub fn permissions_safety_interval(&self, device_id: &DeviceId) -> Duration {
        self.runtime.permissions_safety_interval(device_id)
    }

    pub async fn set_app_permission(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        kind: PermissionKind,
        status: PermissionStatus,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PermissionMutationResult> {
        self.require_admission()?;
        let perform = self.runtime.set_app_permission(device_id, bundle_id, kind, status, owner);
        self.crashes.expecting_exit(device_id, Some(bundle_id), perform).await
    }

    pub async fn reset_app_permissions(
        &self,
        device_id: &DeviceId,
        bundle_id: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<PermissionMutationResult> {
        self.require_admission()?;
        let perform = self.runtime.reset_app_permissions(device_id, bundle_id, owner);
        self.crashes.expecting_exit(device_id, Some(bundle_id), perform).await
    }

    pub async fn read_clipboard(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ClipboardReadResult> {
        self.require_admission()?;
        self.runtime.read_clipboard(device_id, owner).await
    }

    pub async fn write_clipboard(
        &self,
        device_id: &DeviceId,
        text: &str,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<ClipboardWriteResult> {
        self.require_admission()?;
        self.runtime.write_clipboard(device_id, text, owner).await
    }

    pub async fn detect_biometric_prompt(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricPromptResult> {
        self.require_admission()?;
        self.runtime.detect_biometric_prompt(device_id, owner).await
    }

    pub async fn get_biometric_enrollment(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricEnrollmentResult> {
        self.require_admission()?;
        self.runtime.get_biometric_enrollment(device_id, owner).await
    }

    pub async fn set_biometric_enrollment(
        &self,
        device_id: &DeviceId,
        enrolled: bool,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricEnrollmentResult> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.biometric_enrollment, device_id);
        self.runtime.set_biometric_enrollment(device_id, enrolled, owner).await
    }

    pub async fn respond_to_biometric_prompt(
        &self,
        device_id: &DeviceId,
        outcome: BiometricMatchOutcome,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<BiometricMatchResult> {
        self.require_admission()?;
        self.runtime.respond_to_biometric_prompt(device_id, outcome, owner).await
    }

    pub async fn regional_settings(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalSettingsResult> {
        self.require_admission()?;
        self.runtime.regional_settings(device_id, owner).await
    }

    pub async fn preview_regional_changes(
        &self,
        device_id: &DeviceId,
        changes: &RegionalChanges,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalPreviewResult> {
        self.require_admission()?;
        self.runtime.preview_regional_changes(device_id, changes, owner).await
    }

    pub async fn apply_regional_changes(
        &self,
        device_id: &DeviceId,
        changes: &RegionalChanges,
        relaunch_arguments: &[String],
        owner: &SessionOwnerRequest,
    ) -> TrailResult<RegionalMutationResult> {
        self.require_admission()?;
        let _changed = notify_when_done(&self.signals.regional, device_id);
        self.runtime.apply_regional_changes(device_id, changes, relaunch_arguments, owner).await
    }

    pub async fn list_app_data_sources(
        &self,
        device_id: &DeviceId,
        request: &AppDataListSourcesRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataSourceListResult> {
        self.require_admission()?;
        self.runtime.list_app_data_sources(device_id, request, owner).await
    }

    pub async fn read_app_data_content(
        &self,
        device_id: &DeviceId,
        request: &AppDataReadContentRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataContentResult> {
        self.require_admission()?;
        self.runtime.read_app_data_content(device_id, request, owner).await
    }

    pub async fn read_app_data_table(
        &self,
        device_id: &DeviceId,
        request: &AppDataReadTableRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<AppDataTableResult> {
        self.require_admission()?;
        self.runtime.read_app_data_table(device_id, request, owner).await
    }

    pub async fn configure_network_proxy(
        &self,
        device_id: &DeviceId,
        request: &NetworkProxyConfiguration,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyConfigurationResult> {
        self.require_admission()?;
        self.runtime.configure_network_proxy(device_id, request, owner).await
    }

    pub async fn clear_network_proxy(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyClearResult> {
        self.require_admission()?;
        self.runtime.clear_network_proxy(device_id, owner).await
    }

    pub async fn probe_network_proxy(
        &self,
        device_id: &DeviceId,
        request: &NetworkProxyProbeRequest,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<NetworkProxyProbeResult> {
        self.require_admission()?;
        self.runtime.probe_network_proxy(device_id, request, owner).await
    }
}
