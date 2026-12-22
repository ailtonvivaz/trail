//! Host readiness, shell frames, sessions, tool capabilities and the other one-off operations.

use trail_base::{DeviceEnvironment, DevicePlatform};
use trail_logging::{Area, LogValue, Logger};

use super::*;

const DOCTOR_LOG: Logger = Logger::new(Area::Client, "doctor");

impl TryFrom<trail_api::DeviceShellFrameDiagnosis> for DeviceShellFrameDiagnosis {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceShellFrameDiagnosis) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("deviceShellFrame.diagnosis");
        let state =
            DeviceShellFrameState::from_raw(source.state.as_str()).ok_or_else(invalid)?;
        if source.device_id.is_empty() {
            return Err(invalid());
        }
        let reason = source
            .unrepairable_reason
            .map(|reason| {
                mapped(
                    reason.as_str(),
                    DeviceShellFrameUnrepairableReason::from_raw,
                    "deviceShellFrame.unrepairableReason",
                )
            })
            .transpose()?;
        let repair = source.repair.map(|plan| DeviceShellFrameRepairPlan {
            config_path: plan.config_path,
            lines: plan.lines,
            skin_path: plan.skin_path,
            art_source: plan.art_source,
        });
        let consistent = match state {
            DeviceShellFrameState::Available | DeviceShellFrameState::FrameDisabled => {
                repair.is_none() != reason.is_none()
            }
            _ => repair.is_none() && reason.is_none(),
        };
        if !consistent {
            return Err(invalid_output("deviceShellFrame.repair"));
        }
        Ok(Self {
            device_id: source.device_id,
            state,
            hardware_model: source.hardware_model,
            declared_skin_path: source.declared_skin_path,
            repair,
            unrepairable_reason: reason,
        })
    }
}

/// Advisories are warnings only: one this client can't read is dropped (and logged), never a
/// reason for the Doctor's verdict to fail.
fn shell_frame_advisories(
    source: Vec<trail_api::DeviceShellFrameDiagnosis>,
) -> Vec<DeviceShellFrameDiagnosis> {
    source
        .into_iter()
        .filter_map(|wire| match DeviceShellFrameDiagnosis::try_from(wire) {
            Ok(diagnosis) => Some(diagnosis),
            Err(error) => {
                DOCTOR_LOG.debug(
                    "Shell frame advisory dropped",
                    &[("error", LogValue::error(&error))],
                );
                None
            }
        })
        .collect()
}

impl TryFrom<trail_api::DeviceShellFrameDiagnosisResponse> for DeviceShellFrameDiagnosisReport {
    type Error = TrailClientError;

    fn try_from(
        source: trail_api::DeviceShellFrameDiagnosisResponse,
    ) -> Result<Self, Self::Error> {
        Ok(Self {
            diagnosis: source.diagnosis.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceShellFrameRepairResponse> for DeviceShellFrameRepairReport {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceShellFrameRepairResponse) -> Result<Self, Self::Error> {
        if source.applied != source.backup_path.is_some() {
            return Err(invalid_output("deviceShellFrame.backupPath"));
        }
        Ok(Self {
            diagnosis: source.diagnosis.try_into()?,
            applied: source.applied,
            backup_path: source.backup_path,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::ReadinessCheck> for ReadinessCheck {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ReadinessCheck) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("hostReadiness.check");
        let status = ReadinessCheckStatus::from_raw(source.status.as_str()).ok_or_else(invalid)?;
        if source.code.is_empty()
            || (status != ReadinessCheckStatus::Passed && source.diagnostic.is_none())
        {
            return Err(invalid());
        }
        Ok(Self {
            code: source.code,
            status,
            diagnostic: source.diagnostic.map(safe_diagnostic),
        })
    }
}

fn readiness_checks(
    source: Vec<trail_api::ReadinessCheck>,
) -> Result<Vec<ReadinessCheck>, TrailClientError> {
    source.into_iter().map(ReadinessCheck::try_from).collect()
}

fn host_toolchain(
    source: trail_api::HostToolchainEvidence,
) -> Result<HostToolchainEvidence, TrailClientError> {
    if source.selection.is_empty() || source.path.is_empty() || source.version.is_empty() {
        return Err(invalid_output("hostReadiness.toolchain"));
    }
    let payload_skew = source
        .payload_skew
        .map(|skew| {
            if skew.installed_version.is_empty() || skew.repair_command.is_empty() {
                return Err(invalid_output("hostReadiness.toolchain.payloadSkew"));
            }
            Ok(HostToolchainPayloadSkew {
                installed_version: skew.installed_version,
                repair_command: skew.repair_command,
            })
        })
        .transpose()?;
    Ok(HostToolchainEvidence {
        selection: source.selection,
        path: source.path,
        version: source.version,
        build: source.build,
        payload_skew,
        selected_version: source.selected_version,
        selected_path: source.selected_path,
    })
}

fn host_probe(
    probe: trail_api::HostReadinessProbe,
) -> Result<HostReadinessProbe, TrailClientError> {
    let invalid = || invalid_output("hostReadiness.probe");
    let platform = DevicePlatform::ALL
        .into_iter()
        .find(|platform| platform.as_str() == probe.platform.as_str())
        .ok_or_else(invalid)?;
    let status = HostReadinessStatus::from_raw(probe.status.as_str()).ok_or_else(invalid)?;
    if probe.adapter_id.is_empty() || probe.available_device_count < 0 {
        return Err(invalid());
    }
    let diagnostic = probe.diagnostic.map(safe_diagnostic);
    let setup_reason = probe
        .setup_reason
        .map(|reason| {
            mapped(
                reason.as_str(),
                HostPlatformSetupReason::from_raw,
                "hostReadiness.setupReason",
            )
        })
        .transpose()?;
    if (status == HostReadinessStatus::NotConfigured) != setup_reason.is_some() {
        return Err(invalid_output("hostReadiness.setupReason"));
    }
    match status {
        HostReadinessStatus::Ready => {
            if probe.available_device_count <= 0 || diagnostic.is_some() {
                return Err(invalid_output("hostReadiness.ready"));
            }
        }
        HostReadinessStatus::Blocked
        | HostReadinessStatus::Unavailable
        | HostReadinessStatus::NotConfigured => {
            if probe.available_device_count != 0 || diagnostic.is_none() {
                return Err(invalid_output("hostReadiness.unavailable"));
            }
        }
    }
    let toolchain = probe.toolchain.map(host_toolchain).transpose()?;
    let environment = probe
        .environment
        .map(|wire| {
            DeviceEnvironment::ALL
                .into_iter()
                .find(|environment| environment.as_str() == wire.as_str())
                .ok_or_else(|| invalid_output("hostReadiness.environment"))
        })
        .transpose()?;
    let host_checks = readiness_checks(probe.host_checks.unwrap_or_default())?;
    let physical_devices = probe
        .physical_devices
        .unwrap_or_default()
        .into_iter()
        .map(|device| {
            if device.device_id.is_empty() {
                return Err(invalid_output("hostReadiness.physicalDevices.deviceId"));
            }
            Ok(PhysicalDeviceReadiness {
                device_id: device.device_id,
                name: device.name,
                checks: readiness_checks(device.checks)?,
            })
        })
        .collect::<Result<_, TrailClientError>>()?;
    Ok(HostReadinessProbe {
        adapter_id: probe.adapter_id,
        platform,
        status,
        available_device_count: probe.available_device_count,
        diagnostic,
        setup_reason,
        toolchain,
        shell_frame_advisories: shell_frame_advisories(
            probe.shell_frame_advisories.unwrap_or_default(),
        ),
        environment: environment.unwrap_or_else(|| default_probe_environment(platform)),
        host_checks,
        physical_devices,
    })
}

impl TryFrom<trail_api::HostReadinessResponse> for HostReadinessReport {
    type Error = TrailClientError;

    fn try_from(source: trail_api::HostReadinessResponse) -> Result<Self, Self::Error> {
        let probes: Vec<HostReadinessProbe> = source
            .probes
            .into_iter()
            .map(host_probe)
            .collect::<Result<_, _>>()?;
        let order = |probe: &HostReadinessProbe| {
            (probe.platform != DevicePlatform::Ios, probe.adapter_id.clone())
        };
        let ordered = probes.windows(2).all(|pair| order(&pair[0]) <= order(&pair[1]));
        let distinct: std::collections::BTreeSet<_> =
            probes.iter().map(|probe| &probe.adapter_id).collect();
        let any_ready = probes
            .iter()
            .any(|probe| probe.status == HostReadinessStatus::Ready);
        let none_configured = !probes.is_empty()
            && probes
                .iter()
                .all(|probe| probe.status == HostReadinessStatus::NotConfigured);
        if distinct.len() != probes.len()
            || !ordered
            || source.can_use_trail != any_ready
            || (source.configuration_required == Some(true) && !none_configured)
        {
            return Err(invalid_output("hostReadiness.report"));
        }
        Ok(Self {
            can_use_trail: source.can_use_trail,
            configuration_required: source.configuration_required.unwrap_or(false),
            probes,
            poll_exceptions: source
                .poll_exceptions
                .unwrap_or_default()
                .into_iter()
                .map(|exception| ObservationPollException {
                    code: exception.code,
                    topics: exception.topics,
                    platforms: exception
                        .platforms
                        .into_iter()
                        .map(|platform| match platform {
                            trail_api::DevicePlatform::Ios => DevicePlatform::Ios,
                            trail_api::DevicePlatform::Android => DevicePlatform::Android,
                        })
                        .collect(),
                    interval_milliseconds: exception.interval_milliseconds,
                    reason: exception.reason,
                })
                .collect(),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<trail_api::DeviceForgetResponse> for DeviceForgetReceipt {
    fn from(source: trail_api::DeviceForgetResponse) -> Self {
        Self {
            device_id: source.device_id,
            metadata: wire_metadata(source.metadata),
        }
    }
}

impl From<trail_api::DeviceDeleteResponse> for DeviceDeleteReceipt {
    fn from(source: trail_api::DeviceDeleteResponse) -> Self {
        Self {
            device_id: source.device_id,
            metadata: wire_metadata(source.metadata),
        }
    }
}

impl TryFrom<trail_api::SessionListResponse> for SessionList {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SessionListResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            sessions: source
                .sessions
                .into_iter()
                .map(SessionSnapshot::try_from)
                .collect::<Result<_, _>>()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<trail_api::DeviceLockState> for DeviceLockState {
    fn from(source: trail_api::DeviceLockState) -> Self {
        match source {
            trail_api::DeviceLockState::Locked => Self::Locked,
            trail_api::DeviceLockState::Unlocking => Self::Unlocking,
            trail_api::DeviceLockState::Unlocked => Self::Unlocked,
        }
    }
}

impl TryFrom<trail_api::SessionProbeResponse> for SessionProbeResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::SessionProbeResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            session: source.session.try_into()?,
            released: source.released,
            round_trip_milliseconds: source.round_trip_milliseconds,
            device_lock: source.device_lock.map(DeviceLockState::from),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DevicePresentationResponse> for DevicePresentationResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DevicePresentationResponse) -> Result<Self, Self::Error> {
        if !is_canonical_identifier(&source.device_id) {
            return Err(invalid_output("devicePresentation.deviceId"));
        }
        Ok(Self {
            device_id: source.device_id,
            metadata: wire_metadata(source.metadata),
        })
    }
}

fn tool_operation(
    source: trail_api::ToolOperationAvailability,
) -> Result<ToolOperationAvailability, TrailClientError> {
    let invalid = || invalid_output("toolCapabilities.operation");
    let status = ToolCapabilityStatus::from_raw(source.status.as_str()).ok_or_else(invalid)?;
    if !is_canonical_identifier(&source.operation_id)
        || (status != ToolCapabilityStatus::Ready && source.diagnostic.is_none())
    {
        return Err(invalid());
    }
    Ok(ToolOperationAvailability {
        operation_id: source.operation_id,
        status,
        diagnostic: source.diagnostic.map(safe_diagnostic),
    })
}

fn tool_capability(
    source: trail_api::ToolCapabilityAvailability,
) -> Result<ToolCapabilityAvailability, TrailClientError> {
    let invalid = || invalid_output("toolCapabilities.capabilities");
    let id = ToolCapabilityId::from_raw(source.capability_id.as_str()).ok_or_else(invalid)?;
    let status = ToolCapabilityStatus::from_raw(source.status.as_str()).ok_or_else(invalid)?;
    let operations: Vec<ToolOperationAvailability> = source
        .operations
        .into_iter()
        .map(tool_operation)
        .collect::<Result<_, _>>()?;
    // Sorted by id, each once.
    if operations.is_empty()
        || !operations
            .windows(2)
            .all(|pair| pair[0].operation_id < pair[1].operation_id)
    {
        return Err(invalid_output("toolCapabilities.operations"));
    }
    let all = |status| operations.iter().all(|operation| operation.status == status);
    let aggregate = if all(ToolCapabilityStatus::Ready) {
        ToolCapabilityStatus::Ready
    } else if all(ToolCapabilityStatus::Unavailable) {
        ToolCapabilityStatus::Unavailable
    } else {
        ToolCapabilityStatus::Degraded
    };
    if status != aggregate
        || (status != ToolCapabilityStatus::Ready && source.diagnostic.is_none())
    {
        return Err(invalid_output("toolCapabilities.status"));
    }
    Ok(ToolCapabilityAvailability {
        capability_id: id,
        status,
        operations,
        diagnostic: source.diagnostic.map(safe_diagnostic),
    })
}

impl TryFrom<trail_api::ToolCapabilitiesResponse> for ToolCapabilityReport {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ToolCapabilitiesResponse) -> Result<Self, Self::Error> {
        let invalid = || invalid_output("toolCapabilities.identity");
        let generation = positive(source.generation).ok_or_else(invalid)?;
        if !is_canonical_identifier(&source.provider_id)
            || !is_canonical_identifier(&source.device_id)
            || !is_canonical_identifier(&source.session_id)
        {
            return Err(invalid());
        }
        let mut capabilities: Vec<ToolCapabilityAvailability> =
            Vec::with_capacity(source.capabilities.len());
        let mut seen = std::collections::BTreeSet::new();
        for capability in source.capabilities {
            if !seen.insert(capability.capability_id.as_str()) {
                return Err(invalid_output("toolCapabilities.capabilities"));
            }
            capabilities.push(tool_capability(capability)?);
        }
        if !capabilities
            .windows(2)
            .all(|pair| pair[0].capability_id.as_str() < pair[1].capability_id.as_str())
        {
            return Err(invalid_output("toolCapabilities.order"));
        }
        Ok(Self {
            provider_id: source.provider_id,
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            capabilities,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::ProtectedScreen> for ProtectedScreen {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ProtectedScreen) -> Result<Self, Self::Error> {
        let kind = mapped(
            source.kind.as_str(),
            ProtectedScreenKind::from_raw,
            "protectedScreen.kind",
        )?;
        let credential = source
            .credential
            .map(|credential| {
                mapped(
                    credential.as_str(),
                    ProtectedScreenCredential::from_raw,
                    "protectedScreen.credential",
                )
            })
            .transpose()?;
        // `credential` belongs to the kinds that ask for it and `packageName` to the others.
        if credential.is_some() && !kind.asks_for_credential() {
            return Err(invalid_output("protectedScreen.credential"));
        }
        if source
            .package_name
            .as_ref()
            .is_some_and(|name| kind.asks_for_credential() || name.is_empty())
        {
            return Err(invalid_output("protectedScreen.packageName"));
        }
        Ok(Self {
            kind,
            credential,
            package_name: source.package_name,
            keyboard_shown: source.keyboard_shown.unwrap_or(false),
        })
    }
}

impl TryFrom<trail_api::ProtectedScreenResponse> for ProtectedScreenResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::ProtectedScreenResponse) -> Result<Self, Self::Error> {
        let generation = session_identity(
            &source.device_id,
            &source.session_id,
            source.generation,
            "protectedScreen.identity",
        )?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            protected_screen: source
                .protected_screen
                .map(ProtectedScreen::try_from)
                .transpose()?,
            capture_shows_protected_screens: source
                .capture_shows_protected_screens
                .unwrap_or(false),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<trail_api::DeviceOrientationChangeResponse> for DeviceOrientationChangeResult {
    type Error = TrailClientError;

    fn try_from(source: trail_api::DeviceOrientationChangeResponse) -> Result<Self, Self::Error> {
        let field = "deviceOrientationChange.identity";
        let generation = session_identity(
            &source.device_id,
            &source.session_id,
            source.generation,
            field,
        )?;
        let sequence = positive(source.sequence)
            .filter(|_| source.duration_milliseconds >= 0)
            .ok_or_else(|| invalid_output(field))?;
        let orientation = mapped(
            source.orientation.as_str(),
            DevicePhysicalOrientation::from_raw,
            field,
        )?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            sequence,
            orientation,
            duration_milliseconds: source.duration_milliseconds,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<trail_api::ShutdownResponse> for DaemonShutdownResult {
    fn from(source: trail_api::ShutdownResponse) -> Self {
        Self {
            accepted: source.accepted,
            daemon_boot_id: source.daemon_boot_id,
            metadata: wire_metadata(source.metadata),
        }
    }
}
