//! Wire shape of platform setup (`/v0/platform-setup*`, topic `platformSetup`).

use trail_api as api;
use trail_device::{
    PlatformSetupBlock, PlatformSetupCatalog, PlatformSetupEntry, PlatformSetupFailureClass, PlatformSetupJobState,
    PlatformSetupOutcome, PlatformSetupPhase, PlatformSetupReason, PlatformSetupSnapshot, PlatformSetupStatus,
    PlatformSetupStep, PlatformSetupStepKind,
};

use crate::core::mapping::{device_platform_wire, milliseconds, same_variants};
use crate::core::metadata::metadata;

pub fn platform_setup_response(
    snapshot: &PlatformSetupSnapshot,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PlatformSetupResponse {
    api::PlatformSetupResponse {
        platforms: snapshot.platforms.iter().map(platform_setup_entry).collect(),
        disk: api::PlatformSetupDisk { free_bytes: snapshot.disk.free_bytes, volume: snapshot.disk.volume.clone() },
        metadata: metadata(correlation_id, version),
    }
}

pub fn platform_setup_job_response(
    job: &PlatformSetupJobState,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PlatformSetupJobResponse {
    api::PlatformSetupJobResponse { job: platform_setup_job(job), metadata: metadata(correlation_id, version) }
}

pub fn platform_setup_cancel_response(
    job: Option<&PlatformSetupJobState>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PlatformSetupCancelResponse {
    api::PlatformSetupCancelResponse { job: job.map(platform_setup_job), metadata: metadata(correlation_id, version) }
}

pub fn platform_setup_license_response(
    id: &str,
    text: &str,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PlatformSetupLicenseResponse {
    api::PlatformSetupLicenseResponse {
        id: id.to_owned(),
        text: text.to_owned(),
        metadata: metadata(correlation_id, version),
    }
}

same_variants!(fn setup_status(PlatformSetupStatus) -> api::PlatformSetupStatus {
    Checking, Ready, NeedsAction, Unsupported,
});

fn setup_reason(source: PlatformSetupReason) -> api::PlatformSetupReason {
    use PlatformSetupReason as From;
    use api::PlatformSetupReason as To;
    match source {
        From::XcodeNotInstalled => To::XcodeNotInstalled,
        From::XcodeUnsupported => To::XcodeUnsupported,
        From::XcodeNeedsFirstLaunch => To::XcodeNeedsFirstLaunch,
        From::MacOsUnsupported => To::MacosUnsupported,
        From::RuntimeMissing => To::RuntimeMissing,
        From::DeviceMissing => To::DeviceMissing,
        From::ToolsMissing => To::ToolsMissing,
        From::ToolsOutdated => To::ToolsOutdated,
        From::AppleUsbServiceMissing => To::AppleUsbServiceMissing,
        From::AppleUsbServiceStopped => To::AppleUsbServiceStopped,
        From::AdministratorUnreachable => To::AdministratorUnreachable,
    }
}

same_variants!(fn step_kind(PlatformSetupStepKind) -> api::PlatformSetupStepKind {
    Download, Install, CreateDevice, Remove,
});

same_variants!(fn setup_phase(PlatformSetupPhase) -> api::PlatformSetupPhase {
    Preparing, Downloading, WaitingNetwork, Stalled, Installing, Creating, Cancelling,
});

same_variants!(fn failure_class(PlatformSetupFailureClass) -> api::PlatformSetupFailureClass {
    Network, Server, Timeout, Disk, Tool, Integrity, InUse, Unknown,
});

pub fn platform_setup_entry(source: &PlatformSetupEntry) -> api::PlatformSetupEntry {
    api::PlatformSetupEntry {
        platform: device_platform_wire(source.platform),
        status: setup_status(source.status),
        reason: source.reason.map(setup_reason),
        toolchain: source.toolchain.as_ref().map(|toolchain| api::PlatformSetupToolchain {
            name: toolchain.name.clone(),
            version: toolchain.version.clone(),
            path: toolchain.path.clone(),
            minimum_version: toolchain.minimum_version.clone(),
        }),
        system: source.system.as_ref().map(|system| api::PlatformSetupSystem {
            name: system.name.clone(),
            version: system.version.clone(),
            build: system.build.clone(),
            installed: system.installed,
        }),
        device: source.device.as_ref().map(|device| api::PlatformSetupDevice {
            name: device.name.clone(),
            model_id: device.model_id.clone(),
            exists: device.exists,
        }),
        plan: source.plan.iter().map(platform_setup_step).collect(),
        job: source.job.as_ref().map(platform_setup_job),
        component_jobs: (!source.component_jobs.is_empty())
            .then(|| source.component_jobs.iter().map(platform_setup_job).collect()),
        licenses: Some(
            source
                .licenses
                .iter()
                .map(|license| api::PlatformSetupLicense { id: license.id.clone(), accepted: license.accepted })
                .collect(),
        ),
        catalog: source.catalog.as_ref().map(platform_setup_catalog),
        components: Some(
            source
                .components
                .iter()
                .map(|component| api::PlatformSetupComponent {
                    id: component.id.clone(),
                    installed: component.installed,
                    version: component.version.clone(),
                    path: component.path.clone(),
                    distribution: component.distribution.as_ref().map(|package| api::PlatformComponentDistribution {
                        version: package.version.clone(),
                        source: package.source.clone(),
                        license_id: package.license_id.clone(),
                        download_bytes: package.download_bytes,
                        managed: package.managed,
                    }),
                })
                .collect(),
        ),
    }
}

pub fn platform_setup_catalog(source: &PlatformSetupCatalog) -> api::PlatformSetupCatalog {
    api::PlatformSetupCatalog {
        models: source
            .models
            .iter()
            .map(|model| api::PlatformSetupCatalogModel { id: model.id.clone(), name: model.name.clone() })
            .collect(),
        systems: source
            .systems
            .iter()
            .map(|system| api::PlatformSetupCatalogSystem {
                version: system.version.clone(),
                build: system.build.clone(),
                installed: system.installed,
                download_bytes: system.download_bytes,
                unsupported_reason: system.unsupported_reason.map(setup_reason),
                model_ids: system.model_ids.clone(),
            })
            .collect(),
    }
}

pub fn platform_setup_step(source: &PlatformSetupStep) -> api::PlatformSetupStep {
    api::PlatformSetupStep {
        kind: step_kind(source.kind),
        download_bytes: source.download_bytes,
        peak_disk_bytes: source.peak_disk_bytes,
        blocked_by: source.blocked_by.as_ref().map(platform_setup_block),
        component: source.component.clone(),
    }
}

pub fn platform_setup_block(source: &PlatformSetupBlock) -> api::PlatformSetupBlock {
    let block =
        |kind| api::PlatformSetupBlock { kind, need_bytes: None, free_bytes: None, reason: None, device_id: None };
    match source {
        PlatformSetupBlock::InsufficientDisk { need_bytes, free_bytes } => api::PlatformSetupBlock {
            need_bytes: Some(*need_bytes),
            free_bytes: Some(*free_bytes),
            ..block(api::PlatformSetupBlockKind::InsufficientDisk)
        },
        PlatformSetupBlock::Toolchain { reason } => api::PlatformSetupBlock {
            reason: Some(setup_reason(*reason)),
            ..block(api::PlatformSetupBlockKind::Toolchain)
        },
        PlatformSetupBlock::DeviceInUse { device_id } => api::PlatformSetupBlock {
            device_id: Some(device_id.clone()),
            ..block(api::PlatformSetupBlockKind::DeviceInUse)
        },
    }
}

pub fn platform_setup_job(source: &PlatformSetupJobState) -> api::PlatformSetupJob {
    let mut class = None;
    let outcome = source.outcome.as_ref().map(|outcome| match *outcome {
        PlatformSetupOutcome::Succeeded {} => api::PlatformSetupOutcome::Succeeded,
        PlatformSetupOutcome::Cancelled {} => api::PlatformSetupOutcome::Cancelled,
        PlatformSetupOutcome::Failed { class: failure } => {
            class = Some(failure_class(failure));
            api::PlatformSetupOutcome::Failed
        }
        PlatformSetupOutcome::Interrupted {} => api::PlatformSetupOutcome::Interrupted,
    });
    api::PlatformSetupJob {
        id: source.id.clone(),
        platform: device_platform_wire(source.platform),
        steps: source.steps.iter().copied().map(step_kind).collect(),
        phase: setup_phase(source.phase),
        outcome,
        failure_class: class,
        bytes_done: source.bytes_done,
        bytes_total: source.bytes_total,
        bytes_per_second: source.bytes_per_second,
        consecutive_failures: source.consecutive_failures,
        started_at_milliseconds: milliseconds(source.started_at),
        updated_at_milliseconds: milliseconds(source.updated_at),
        step_index: source.step_index,
        resumable: Some(source.resumable),
        bytes_resumed_from: source.bytes_resumed_from,
        component: source.component.clone(),
    }
}
