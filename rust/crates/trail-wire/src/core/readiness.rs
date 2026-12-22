//! Health of the daemon, readiness of the host and the shell frames of its emulators.

use trail_api as api;
use trail_device::{
    DeviceShellFrameDiagnosis, DeviceShellFrameRepairResult, DeviceShellFrameState,
    DeviceShellFrameUnrepairableReason, HostPlatformSetup, HostPlatformSetupReason,
    HostReadinessReport, HostReadinessStatus, HostToolchainEvidence, ObservationPollException,
    PhysicalDeviceReadiness, ReadinessCheck, ReadinessCheckStatus,
};

use crate::core::inputs::{DaemonAdapterDescriptor, DaemonAdapterStatus, DaemonHealthSnapshot};
use crate::core::mapping::{device_platform_wire, diagnostic, same_variants};
use crate::core::metadata::metadata;
use crate::core::screen::device_environment;

pub fn health(
    source: &DaemonHealthSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::HealthResponse {
    api::HealthResponse {
        status: "ready".to_owned(),
        daemon_boot_id: source.daemon_boot_id.clone(),
        adapters: source.adapters.iter().map(adapter).collect(),
        metadata: metadata(correlation_id, version),
    }
}

fn adapter(source: &DaemonAdapterDescriptor) -> api::AdapterHealth {
    api::AdapterHealth {
        adapter_id: source.adapter_id.clone(),
        status: adapter_status(source.status),
        diagnostic: source.diagnostic.as_ref().map(diagnostic),
    }
}

same_variants!(fn adapter_status(DaemonAdapterStatus) -> api::AdapterHealthStatus {
    Ready, Degraded, Unavailable, NotConfigured,
});

same_variants!(fn readiness_status(HostReadinessStatus) -> api::HostReadinessStatus {
    Ready, Blocked, Unavailable, NotConfigured,
});

same_variants!(fn readiness_check_status(ReadinessCheckStatus) -> api::ReadinessCheckStatus {
    Passed, Attention, Blocked, Unknown,
});

same_variants!(fn shell_frame_state(DeviceShellFrameState) -> api::DeviceShellFrameState {
    Available, FrameDisabled, SkinNotDeclared, SkinPathMissing, NoHardwareProfile, ConfigUnreadable,
});

same_variants!(
    fn unrepairable_reason(DeviceShellFrameUnrepairableReason) -> api::DeviceShellFrameUnrepairableReason {
        SkinNotOnThisMac, NoHardwareProfile, ConfigUnreadable,
    }
);

fn setup_reason(source: HostPlatformSetupReason) -> api::HostPlatformSetupReason {
    match source {
        HostPlatformSetupReason::XcodeNotInstalled => {
            api::HostPlatformSetupReason::XcodeNotInstalled
        }
        HostPlatformSetupReason::XcodeUnsupported => api::HostPlatformSetupReason::XcodeUnsupported,
        HostPlatformSetupReason::MacOsUnsupported => api::HostPlatformSetupReason::MacosUnsupported,
        HostPlatformSetupReason::AndroidSdkNotFound => {
            api::HostPlatformSetupReason::AndroidSdkNotFound
        }
    }
}

pub(crate) fn host_platform_setup(source: &HostPlatformSetup) -> api::HostPlatformSetup {
    api::HostPlatformSetup {
        adapter_id: source.adapter_id.clone(),
        platform: device_platform_wire(source.platform),
        reason: setup_reason(source.reason),
    }
}

pub fn host_readiness(
    source: &HostReadinessReport,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::HostReadinessResponse {
    api::HostReadinessResponse {
        can_use_trail: source.can_use_trail,
        configuration_required: Some(source.configuration_required),
        probes: source
            .probes
            .iter()
            .map(|probe| api::HostReadinessProbe {
                adapter_id: probe.adapter_id.clone(),
                platform: device_platform_wire(probe.platform),
                status: readiness_status(probe.status),
                available_device_count: probe.available_device_count,
                diagnostic: probe.diagnostic.as_ref().map(diagnostic),
                setup_reason: probe.setup_reason.map(setup_reason),
                toolchain: probe.toolchain.as_ref().map(host_toolchain_evidence),
                shell_frame_advisories: (!probe.shell_frame_advisories.is_empty()).then(|| {
                    probe
                        .shell_frame_advisories
                        .iter()
                        .map(device_shell_frame_diagnosis)
                        .collect()
                }),
                environment: Some(device_environment(probe.environment)),
                host_checks: (!probe.host_checks.is_empty())
                    .then(|| probe.host_checks.iter().map(readiness_check).collect()),
                physical_devices: (!probe.physical_devices.is_empty()).then(|| {
                    probe
                        .physical_devices
                        .iter()
                        .map(physical_device_readiness)
                        .collect()
                }),
            })
            .collect(),
        poll_exceptions: Some(
            source
                .poll_exceptions
                .iter()
                .map(observation_poll_exception)
                .collect(),
        ),
        metadata: metadata(correlation_id, version),
    }
}

fn readiness_check(source: &ReadinessCheck) -> api::ReadinessCheck {
    api::ReadinessCheck {
        code: source.code.clone(),
        status: readiness_check_status(source.status),
        diagnostic: source.diagnostic.as_ref().map(diagnostic),
    }
}

fn physical_device_readiness(source: &PhysicalDeviceReadiness) -> api::PhysicalDeviceReadiness {
    api::PhysicalDeviceReadiness {
        device_id: source.device_id.as_str().to_owned(),
        name: source.name.clone(),
        checks: source.checks.iter().map(readiness_check).collect(),
    }
}

pub fn observation_poll_exception(
    source: &ObservationPollException,
) -> api::ObservationPollException {
    api::ObservationPollException {
        code: source.code.clone(),
        topics: source.topics.clone(),
        platforms: source
            .platforms
            .iter()
            .copied()
            .map(device_platform_wire)
            .collect(),
        interval_milliseconds: source.interval_milliseconds,
        reason: source.reason.clone(),
    }
}

fn host_toolchain_evidence(source: &HostToolchainEvidence) -> api::HostToolchainEvidence {
    api::HostToolchainEvidence {
        selection: source.selection.clone(),
        path: source.path.clone(),
        version: source.version.clone(),
        build: source.build.clone(),
        payload_skew: source
            .payload_skew
            .as_ref()
            .map(|skew| api::HostToolchainPayloadSkew {
                installed_version: skew.installed_version.clone(),
                repair_command: skew.repair_command.clone(),
            }),
        selected_version: source.selected_version.clone(),
        selected_path: source.selected_path.clone(),
    }
}

pub fn device_shell_frame_diagnosis(
    source: &DeviceShellFrameDiagnosis,
) -> api::DeviceShellFrameDiagnosis {
    api::DeviceShellFrameDiagnosis {
        device_id: source.device_id.as_str().to_owned(),
        state: shell_frame_state(source.state),
        hardware_model: source.hardware_model.clone(),
        declared_skin_path: source.declared_skin_path.clone(),
        repair: source
            .repair
            .as_ref()
            .map(|plan| api::DeviceShellFrameRepairPlan {
                config_path: plan.config_path.clone(),
                lines: plan.lines.clone(),
                skin_path: plan.skin_path.clone(),
                art_source: plan.art_source.clone(),
            }),
        unrepairable_reason: source.unrepairable_reason.map(unrepairable_reason),
    }
}

pub fn device_shell_frame_diagnosis_response(
    source: &DeviceShellFrameDiagnosis,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceShellFrameDiagnosisResponse {
    api::DeviceShellFrameDiagnosisResponse {
        diagnosis: device_shell_frame_diagnosis(source),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_shell_frame_repair_response(
    source: &DeviceShellFrameRepairResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceShellFrameRepairResponse {
    api::DeviceShellFrameRepairResponse {
        diagnosis: device_shell_frame_diagnosis(&source.diagnosis),
        applied: source.applied,
        backup_path: source.backup_path.clone(),
        metadata: metadata(correlation_id, version),
    }
}
