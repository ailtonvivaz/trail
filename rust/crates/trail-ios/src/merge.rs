//! One answer out of the daemon's and the provider's: the provider speaks for iOS alone, whatever
//! else its process sees on the host.

use trail_api as api;
use trail_base::{DeviceId, DevicePlatform, TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DevicePresence, DeviceReferenceCatalog,
    DeviceTransport, DiagnosticField, PhysicalDeviceConnection, SafeDiagnostic, SessionReadiness,
};

/// Whether a canonical device id names an iOS device; `false` for any other selector.
pub fn is_ios(device_id: &str) -> bool {
    DeviceId::parse(device_id)
        .is_ok_and(|device_id| !device_id.is_instance() && device_id.namespace().platform() == DevicePlatform::Ios)
}

/// `list` without what the provider says of other platforms.
pub fn ios_devices(mut list: api::DeviceListResponse) -> api::DeviceListResponse {
    list.devices.retain(|device| is_ios(&device.device_id));
    list.diagnostics.retain(is_about_ios);
    let ios_required = list.not_configured.as_ref().is_some_and(|setups| {
        setups.iter().filter(|setup| setup.platform == api::DevicePlatform::Ios).count() == IOS_ADAPTERS
    });
    if let Some(setups) = &mut list.not_configured {
        setups.retain(|setup| setup.platform == api::DevicePlatform::Ios);
    }
    list.configuration_required = Some(ios_required);
    list
}

/// The simulators and the iPhones.
const IOS_ADAPTERS: usize = 2;

fn is_about_ios(diagnostic: &api::SafeDiagnostic) -> bool {
    let fields = diagnostic.fields.as_deref().unwrap_or_default();
    fields.iter().any(|field| match field.key.as_str() {
        "adapterId" => field.value.starts_with("ios"),
        "deviceId" => is_ios(&field.value),
        _ => false,
    })
}

/// The devices of both in the order they are listed, each with the reference that names it alone.
/// `ios` is what [`ios_devices`] kept, or why the provider had no answer.
pub fn merged_devices(
    mut own: api::DeviceListResponse,
    ios: Result<api::DeviceListResponse, TrailError>,
) -> TrailResult<api::DeviceListResponse> {
    let ios = match ios {
        Ok(ios) => ios,
        Err(error) => {
            own.diagnostics.push(api::SafeDiagnostic {
                code: "adapter_discovery_failed".to_owned(),
                message: "A device adapter could not complete discovery.".to_owned(),
                fields: Some(vec![
                    api::ErrorDetail { key: "adapterId".to_owned(), value: "ios-provider".to_owned() },
                    api::ErrorDetail { key: "cause".to_owned(), value: error.code.as_str().to_owned() },
                ]),
            });
            return Ok(own);
        }
    };
    let required = |list: &api::DeviceListResponse| list.configuration_required.unwrap_or(false);
    own.configuration_required = Some(required(&own) && required(&ios));
    own.diagnostics.extend(ios.diagnostics);
    own.not_configured.get_or_insert_default().extend(ios.not_configured.unwrap_or_default());
    let mut devices = own
        .devices
        .into_iter()
        .chain(ios.devices)
        .map(|device| Ok((descriptor(&device)?, device)))
        .collect::<TrailResult<Vec<_>>>()?;
    devices.sort_by(|(left, _), (right, _)| left.deterministic_cmp(right));
    let descriptors: Vec<DeviceDescriptor> = devices.iter().map(|(descriptor, _)| descriptor.clone()).collect();
    let references = DeviceReferenceCatalog::default().references(&descriptors)?;
    own.devices = devices
        .into_iter()
        .map(|(descriptor, mut device)| {
            if let Some(reference) = references.get(&descriptor.device_id) {
                device.reference.clone_from(reference);
            }
            device
        })
        .collect();
    Ok(own)
}

/// The open Sessions of both, by device.
pub fn sessions(mut own: Vec<api::SessionSnapshot>, provider: Vec<api::SessionSnapshot>) -> Vec<api::SessionSnapshot> {
    own.extend(provider.into_iter().filter(|session| is_ios(&session.device_id)));
    own.sort_by(|left, right| left.device_id.cmp(&right.device_id));
    own
}

pub fn session_list(mut own: api::SessionListResponse, provider: api::SessionListResponse) -> api::SessionListResponse {
    own.sessions = sessions(own.sessions, provider.sessions);
    own
}

/// The crashes of both, newest first, at most `limit` of them (50 without one).
pub fn crash_list(
    mut own: api::CrashListResponse,
    provider: api::CrashListResponse,
    limit: Option<i64>,
) -> api::CrashListResponse {
    own.crashes.extend(provider.crashes.into_iter().filter(|crash| is_ios(&crash.device_id)));
    // Both write their dates in one format, which sorts as text.
    own.crashes.sort_by(|left, right| right.occurred_at.cmp(&left.occurred_at));
    own.crashes.truncate(limit.and_then(|limit| usize::try_from(limit).ok()).unwrap_or(50));
    own
}

pub fn health(mut own: api::HealthResponse, provider: api::HealthResponse) -> api::HealthResponse {
    own.adapters.extend(provider.adapters.into_iter().filter(|adapter| adapter.adapter_id.starts_with("ios")));
    own.adapters.sort_by(|left, right| left.adapter_id.cmp(&right.adapter_id));
    own
}

pub fn host_readiness(
    mut own: api::HostReadinessResponse,
    provider: api::HostReadinessResponse,
) -> api::HostReadinessResponse {
    let ios: Vec<_> = provider.probes.into_iter().filter(|probe| probe.platform == api::DevicePlatform::Ios).collect();
    own.can_use_trail |= ios.iter().any(|probe| probe.status == api::HostReadinessStatus::Ready);
    own.probes.extend(ios);
    // Clients refuse a report in another order: iOS first, then by adapter.
    own.probes.sort_by(|left, right| {
        let key =
            |probe: &api::HostReadinessProbe| (probe.platform != api::DevicePlatform::Ios, probe.adapter_id.clone());
        key(left).cmp(&key(right))
    });
    own.configuration_required = Some(
        !own.probes.is_empty()
            && own.probes.iter().all(|probe| probe.status == api::HostReadinessStatus::NotConfigured),
    );
    let ios_polls = provider.poll_exceptions.unwrap_or_default().into_iter().filter_map(|mut exception| {
        exception.platforms.retain(|platform| *platform == api::DevicePlatform::Ios);
        (!exception.platforms.is_empty()).then_some(exception)
    });
    own.poll_exceptions.get_or_insert_default().extend(ios_polls);
    own
}

fn known<T>(value: Option<T>, field: &str) -> TrailResult<T> {
    value.ok_or_else(|| {
        TrailError::new(TrailErrorCode::ProtocolMismatch, "The iOS provider listed a device this daemon cannot read.")
            .detail("field", field)
    })
}

/// The device as the daemon's own selection reads it.
pub(crate) fn descriptor(device: &api::DeviceDescriptor) -> TrailResult<DeviceDescriptor> {
    let device_id = DeviceId::parse(&device.device_id)?;
    let observed_state = known(DeviceObservedState::from_raw(device.observed_state.as_str()), "observedState")?;
    let mut init = DeviceDescriptorInit::new(
        device_id,
        &device.name,
        &device.runtime,
        observed_state,
        u64::try_from(device.observed_monotonic_nanoseconds).unwrap_or(0),
    );
    init.hardware_model.clone_from(&device.hardware_model);
    init.model_name.clone_from(&device.model_name);
    init.manufacturer.clone_from(&device.manufacturer);
    init.boot_identity.clone_from(&device.boot_identity);
    init.session_readiness = known(SessionReadiness::from_raw(device.session_readiness.as_str()), "sessionReadiness")?;
    init.diagnostic = device.diagnostic.as_ref().map(|diagnostic| {
        let fields = diagnostic.fields.iter().flatten().map(|field| DiagnosticField::new(&field.key, &field.value));
        SafeDiagnostic::new(&diagnostic.code, &diagnostic.message, fields.collect())
    });
    init.physical_connection = device.physical_connection.as_ref().map(connection).transpose()?;
    init.presence =
        device.presence.map(|presence| known(DevicePresence::from_raw(presence.as_str()), "presence")).transpose()?;
    init.is_known = device.known.unwrap_or(false);
    init.last_seen_milliseconds = device.last_seen_milliseconds;
    init.last_transport = device.last_transport.map(transport).transpose()?;
    DeviceDescriptor::new(init)
}

fn transport(source: api::DeviceTransport) -> TrailResult<DeviceTransport> {
    known(DeviceTransport::from_raw(source.as_str()), "transport")
}

fn connection(source: &api::PhysicalDeviceConnection) -> TrailResult<PhysicalDeviceConnection> {
    PhysicalDeviceConnection::new(
        source.transports.iter().copied().map(transport).collect::<TrailResult<Vec<_>>>()?,
        transport(source.active_transport)?,
        &source.hardware_model,
        source.wireless_set_up,
        source.network_address.clone(),
    )
}

#[cfg(test)]
mod readiness_tests {
    use serde_json::{Value, json};

    use super::*;

    fn report(probes: Value) -> api::HostReadinessResponse {
        serde_json::from_value(json!({
            "canUseTrail": false,
            "probes": probes,
            "metadata": { "correlationId": "corr-1", "protocolVersion": { "major": 0, "minor": 5 } },
        }))
        .unwrap()
    }

    fn probe(adapter: &str, platform: &str, status: &str) -> Value {
        json!({ "adapterId": adapter, "platform": platform, "status": status, "availableDeviceCount": 0 })
    }

    #[test]
    fn readiness_lists_ios_first_and_then_by_adapter() {
        let own = report(json!([
            probe("android-device", "android", "unavailable"),
            probe("android-emulator", "android", "unavailable"),
        ]));
        let provider = report(json!([
            probe("ios-simulator", "ios", "ready"),
            probe("ios-device", "ios", "unavailable"),
            probe("android-other", "android", "ready"),
        ]));

        let merged = host_readiness(own, provider);

        let adapters: Vec<_> = merged.probes.iter().map(|probe| probe.adapter_id.as_str()).collect();
        assert_eq!(adapters, ["ios-device", "ios-simulator", "android-device", "android-emulator"]);
        assert!(merged.can_use_trail);
        assert_eq!(merged.configuration_required, Some(false));
    }
}
