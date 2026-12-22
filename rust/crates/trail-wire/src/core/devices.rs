//! Devices: the list, lifecycle, holders, preferences, drivers and control.

use std::collections::{HashMap, HashSet};

use trail_api as api;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDiscoverySnapshot, DeviceDisplayState, DeviceHolder, DeviceLockState,
    DeviceObservedState, DevicePresence, DevicePresentationReceipt, DeviceReferenceCatalog,
    DeviceTransport, PhysicalDeviceConnection,
};
use trail_daemon_services::PhysicalDevicePreferences;
use trail_runtime::{
    DeviceUsage, DeviceUsageState, ScreenReaderState, ScreenTouchAuthor, SessionClientKind,
    SessionReadiness,
};
use trail_session::DeviceControlHolder;

use crate::core::errors::error_code;
use crate::core::inputs::{
    DaemonDeviceRestartResult, DaemonDeviceStartResult, DaemonDeviceStopResult, DeviceDriverEntry,
    DeviceUsageProjection,
};
use crate::core::mapping::{clamped, device_platform_wire, diagnostic, same_variants};
use crate::core::metadata::metadata;
use crate::core::perception::screen_reader_state;
use crate::core::readiness::host_platform_setup;
use crate::core::screen::device_environment;

/// What the list adds to a descriptor, by device.
#[derive(Debug, Default)]
pub struct DeviceListContext<'a> {
    /// The reader of each device with a ready Session, only in the REST list; the observation
    /// stream carries no reader.
    pub screen_readers: Option<&'a HashMap<DeviceId, ScreenReaderState>>,
    pub holders: Option<&'a HashMap<DeviceId, DeviceHolder>>,
    pub stopping: Option<&'a HashSet<DeviceId>>,
    pub usage: Option<&'a HashMap<DeviceId, DeviceUsageProjection>>,
}

pub fn device_list(
    source: &DeviceDiscoverySnapshot,
    context: &DeviceListContext<'_>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::DeviceListResponse> {
    let references = DeviceReferenceCatalog::default().references(&source.devices)?;
    let devices = source
        .devices
        .iter()
        .map(|descriptor| {
            let id = &descriptor.device_id;
            let reference = references.get(id).ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::Internal,
                    "Device reference projection omitted a discovered device.",
                )
            })?;
            let holder = context.holders.and_then(|holders| holders.get(id));
            let projection = context.usage.and_then(|usage| usage.get(id));
            let mut wire = device(descriptor, reference, holder.map(device_holder_wire));
            wire.screen_reader = context
                .screen_readers
                .and_then(|readers| readers.get(id))
                .map(screen_reader_state);
            wire.presence = descriptor.presence.map(device_presence);
            wire.known = Some(descriptor.is_known);
            wire.last_seen_milliseconds = descriptor.last_seen_milliseconds;
            wire.last_transport = descriptor.last_transport.map(device_transport);
            wire.display_state = Some(device_display_state(DeviceDisplayState::derive(
                descriptor,
                holder.is_some(),
                context
                    .stopping
                    .is_some_and(|stopping| stopping.contains(id)),
                projection.map(|projection| &projection.usage),
            )));
            wire.usage = Some(match projection {
                Some(projection) => device_usage(projection),
                None => device_usage(&DeviceUsageProjection {
                    usage: DeviceUsage::new(DeviceUsageState::Free, false),
                    clients: Vec::new(),
                }),
            });
            Ok(wire)
        })
        .collect::<TrailResult<Vec<_>>>()?;
    Ok(api::DeviceListResponse {
        devices,
        diagnostics: source.diagnostics.iter().map(diagnostic).collect(),
        not_configured: Some(
            source
                .not_configured
                .iter()
                .map(host_platform_setup)
                .collect(),
        ),
        configuration_required: Some(source.configuration_required),
        metadata: metadata(correlation_id, version),
    })
}

fn device(
    source: &DeviceDescriptor,
    reference: &str,
    holder: Option<api::DeviceHolder>,
) -> api::DeviceDescriptor {
    api::DeviceDescriptor {
        device_id: source.device_id.as_str().to_owned(),
        reference: reference.to_owned(),
        platform: device_platform_wire(source.platform),
        environment: device_environment(source.environment),
        name: source.name.clone(),
        runtime: source.runtime.clone(),
        hardware_model: source.hardware_model.clone(),
        model_name: source.model_name.clone(),
        manufacturer: source.manufacturer.clone(),
        observed_state: observed_state(source.observed_state),
        boot_identity: source.boot_identity.clone(),
        session_readiness: session_readiness(source.session_readiness),
        diagnostic: source.diagnostic.as_ref().map(diagnostic),
        screen_reader: None,
        physical_connection: source.physical_connection.as_ref().map(physical_connection),
        presence: None,
        known: None,
        last_seen_milliseconds: None,
        last_transport: None,
        display_state: None,
        usage: None,
        observed_monotonic_nanoseconds: clamped(source.observed_monotonic_nanoseconds),
        holder,
    }
}

same_variants!(fn observed_state(DeviceObservedState) -> api::DeviceObservedState {
    Stopped, Started, Transitioning, Unavailable, Unknown,
});

same_variants!(pub(crate) fn session_readiness(SessionReadiness) -> api::SessionReadiness {
    NotProbed, Probing, Ready, Failed,
});

same_variants!(fn device_transport(DeviceTransport) -> api::DeviceTransport { Usb, Network });

same_variants!(fn device_presence(DevicePresence) -> api::DevicePresence {
    Connected, Disconnected,
});

same_variants!(fn device_display_state(DeviceDisplayState) -> api::DeviceDisplayState {
    Starting, Stopping, Off, Disconnected, InUseByOtherTrail, NeedsAttention, Connected, On,
    Opening, InUse, Reconnecting, Failed,
});

same_variants!(pub fn device_usage_state(DeviceUsageState) -> api::DeviceUsageState {
    Free, Opening, InUse, Reconnecting, Failed,
});

same_variants!(pub fn client_kind(SessionClientKind) -> api::ClientKind {
    Cli, Desktop, Mcp, Remote, Test, Unknown, Daemon,
});

same_variants!(pub fn device_lock(DeviceLockState) -> api::DeviceLockState {
    Locked, Unlocking, Unlocked,
});

fn physical_connection(source: &PhysicalDeviceConnection) -> api::PhysicalDeviceConnection {
    api::PhysicalDeviceConnection {
        transports: source
            .transports
            .iter()
            .copied()
            .map(device_transport)
            .collect(),
        active_transport: device_transport(source.active_transport),
        hardware_model: source.hardware_model.clone(),
        wireless_set_up: source.wireless_set_up,
        network_address: source.network_address.clone(),
    }
}

fn device_usage(source: &DeviceUsageProjection) -> api::DeviceUsage {
    api::DeviceUsage {
        state: device_usage_state(source.usage.state),
        requested: source.usage.requested,
        active_operations: clamped(source.usage.active_operations),
        failure_code: source.usage.failure_code.map(error_code),
        failure_reason: source.usage.failure_reason.clone(),
        clients: source
            .clients
            .iter()
            .map(|client| api::DeviceUsageClient {
                kind: client_kind(client.author.kind),
                instance_id: client.author.instance_id.clone(),
                name: client.author.name.clone(),
                active: Some(client.active),
            })
            .collect(),
    }
}

pub fn device_start(
    source: &DaemonDeviceStartResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceStartResponse {
    api::DeviceStartResponse {
        device: device(&source.device, &source.reference, None),
        already_started: source.already_started,
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_stop(
    source: &DaemonDeviceStopResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceStopResponse {
    api::DeviceStopResponse {
        device: device(&source.device, &source.reference, None),
        already_stopped: source.already_stopped,
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_restart(
    source: &DaemonDeviceRestartResult,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceRestartResponse {
    api::DeviceRestartResponse {
        device: device(&source.device, &source.reference, None),
        was_stopped: source.was_stopped,
        metadata: metadata(correlation_id, version),
    }
}

/// The Trail holding a device, as it is on the wire.
pub fn device_holder_wire(source: &DeviceHolder) -> api::DeviceHolder {
    api::DeviceHolder {
        process_id: source.process_id,
        data_home: source.data_home.clone(),
        executable: source.executable.clone(),
        build_identity: source.build_identity.clone(),
        since_milliseconds: source.since_milliseconds,
    }
}

pub fn device_forget(
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceForgetResponse {
    api::DeviceForgetResponse {
        device_id: device_id.as_str().to_owned(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_delete(
    device_id: &DeviceId,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceDeleteResponse {
    api::DeviceDeleteResponse {
        device_id: device_id.as_str().to_owned(),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_take_over(
    device_id: &DeviceId,
    previous_holder: Option<&DeviceHolder>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceTakeOverResponse {
    api::DeviceTakeOverResponse {
        device_id: device_id.as_str().to_owned(),
        previous_holder: previous_holder.map(device_holder_wire),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_presentation(
    source: &DevicePresentationReceipt,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DevicePresentationResponse {
    api::DevicePresentationResponse {
        device_id: source.device_id.as_str().to_owned(),
        metadata: metadata(correlation_id, version),
    }
}

/// `POST /v0/device-uses`.
pub fn device_use(
    device_id: &DeviceId,
    projection: &DeviceUsageProjection,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceUseResponse {
    api::DeviceUseResponse {
        device_id: device_id.as_str().to_owned(),
        usage: device_usage(projection),
        metadata: metadata(correlation_id, version),
    }
}

/// `POST /v0/device-use-releases`.
pub fn device_use_release(
    device_id: &DeviceId,
    released: bool,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceUseReleaseResponse {
    api::DeviceUseReleaseResponse {
        device_id: device_id.as_str().to_owned(),
        released,
        metadata: metadata(correlation_id, version),
    }
}

/// `GET /v0/physical-device-preferences`, its change, and the `physicalDevicePreferences` topic.
pub fn physical_device_preferences(
    source: &PhysicalDevicePreferences,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::PhysicalDevicePreferencesResponse {
    api::PhysicalDevicePreferencesResponse {
        turn_on_wireless_when_plugged: source.turn_on_wireless_when_plugged,
        metadata: metadata(correlation_id, version),
    }
}

/// Who uses one device, plus its current single-agent exclusive controller if any.
pub fn device_drivers(
    drivers: &[DeviceDriverEntry],
    controller: Option<&DeviceControlHolder>,
    device_id: &DeviceId,
) -> api::DeviceDriversResponse {
    api::DeviceDriversResponse {
        device_id: device_id.as_str().to_owned(),
        drivers: drivers
            .iter()
            .map(|driver| api::DeviceDriver {
                client: client_author(&driver.author),
                active: driver.active,
                since_monotonic_nanoseconds: clamped(driver.since_monotonic_nanoseconds),
            })
            .collect(),
        controller: controller.map(device_driver),
    }
}

pub fn device_driver(holder: &DeviceControlHolder) -> api::DeviceDriver {
    api::DeviceDriver {
        client: api::ClientAuthor {
            kind: client_kind(holder.client_kind),
            instance_id: holder.client_instance_id.clone(),
            name: holder.client_name.clone(),
        },
        active: holder.active,
        since_monotonic_nanoseconds: clamped(holder.since_monotonic_nanoseconds),
    }
}

pub fn device_control(
    device_id: &DeviceId,
    controller: Option<&DeviceControlHolder>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceControlResponse {
    api::DeviceControlResponse {
        device_id: device_id.as_str().to_owned(),
        controller: controller.map(device_driver),
        metadata: metadata(correlation_id, version),
    }
}

pub fn device_control_release(
    device_id: &DeviceId,
    previous_controller: Option<&DeviceControlHolder>,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> api::DeviceControlReleaseResponse {
    api::DeviceControlReleaseResponse {
        device_id: device_id.as_str().to_owned(),
        released: previous_controller.is_some(),
        previous_controller: previous_controller.map(device_driver),
        metadata: metadata(correlation_id, version),
    }
}

/// The client behind an owner or a touch.
pub fn client_author(source: &ScreenTouchAuthor) -> api::ClientAuthor {
    api::ClientAuthor {
        kind: client_kind(source.kind),
        instance_id: source.instance_id.clone(),
        name: source.name.clone(),
    }
}

