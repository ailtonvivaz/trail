//! Pure mapping from one physical Android device's presence to a `DeviceDescriptor`.
//!
//! A physical device is never `stopped`: it is `started` when a route is usable and its Android is
//! one the Runner runs on, and `unavailable` with a diagnostic when it needs something from the
//! user (authorize this computer, reconnect the cable) or cannot run Trail's Runner at all.

use trail_android::adb::AdbConnectionState;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{
    DeviceDescriptor, DeviceDescriptorInit, DeviceObservedState, DeviceTransport, DiagnosticField,
    PhysicalDeviceConnection, PhysicalDeviceDiagnostic, SafeDiagnostic,
};

use crate::{AndroidPhysicalDeviceObservation, AndroidPhysicalRoute};

pub struct AndroidDeviceDescriptorMapper;

impl AndroidDeviceDescriptorMapper {
    /// The lowest API level Trail's Runner installs on (`minSdk` of `android`).
    pub const MINIMUM_SDK_LEVEL: i64 = 26;

    /// `session_route` is the route the live Session rides on, if any: a Session never changes route
    /// (a cable plugged in under a Wi-Fi Session leaves it on Wi-Fi), so while that route is still
    /// usable it is the one shown in use; otherwise the preferred usable route (USB first).
    pub fn descriptor(
        observation: &AndroidPhysicalDeviceObservation,
        session_route: Option<&AndroidPhysicalRoute>,
        observed_monotonic_nanoseconds: u64,
    ) -> TrailResult<DeviceDescriptor> {
        let identity = observation.identity.as_ref();
        // adb's `model:` attribute spells spaces as underscores (`moto_g54_5G`).
        let model = identity
            .and_then(|identity| non_empty(&identity.model))
            .or_else(|| observation.model.as_ref().and_then(|model| non_empty(&model.replace('_', " "))));
        let runtime = identity
            .and_then(|identity| non_empty(&identity.release_version))
            .map_or_else(|| "Android".to_owned(), |release| format!("Android {release}"));

        let diagnostic = Self::unusable_diagnostic(observation);
        let state = if diagnostic.is_none() { DeviceObservedState::Started } else { DeviceObservedState::Unavailable };

        let live_session_route = session_route.and_then(|session| {
            observation.routes.iter().find(|route| {
                // A replug is a new transport id: that Session's route is over.
                route.adb_serial == session.adb_serial
                    && route.transport_id == session.transport_id
                    && route.state == AdbConnectionState::Device
            })
        });
        let Some(shown_route) =
            live_session_route.or_else(|| observation.active_route()).or_else(|| observation.routes.first())
        else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A physical Android device needs at least one adb route.",
            )
            .detail("deviceId", observation.device_id.as_str()));
        };
        let mut init = DeviceDescriptorInit::new(
            observation.device_id.clone(),
            model.clone().unwrap_or_else(|| observation.serial_number.clone()),
            runtime,
            state,
            observed_monotonic_nanoseconds,
        );
        // The vendor's commercial name when it sets one apart from the model, else the model
        // itself, which is already the name people know (`Pixel 8`, `moto g54 5G`).
        init.model_name = identity.and_then(|identity| identity.market_name.clone()).or_else(|| model.clone());
        // `ro.product.manufacturer` as the device spells it: Redmi and POCO say "Xiaomi".
        init.manufacturer = identity.and_then(|identity| non_empty(&identity.manufacturer));
        init.boot_identity = identity.and_then(|identity| identity.boot_id.clone());
        init.diagnostic = diagnostic;
        init.physical_connection = Some(PhysicalDeviceConnection::new(
            observation.routes.iter().map(|route| route.transport),
            shown_route.transport,
            model.clone().unwrap_or_else(|| "unknown".to_owned()),
            // Known without asking the phone: it is set up when a network route exists.
            Some(observation.routes.iter().any(|route| route.transport == DeviceTransport::Network)),
            None,
        )?);
        init.hardware_model = model;
        DeviceDescriptor::new(init)
    }

    /// Why Trail cannot work with the device now, or `None` when it can: no usable route (not
    /// authorized, offline), or an Android older than the Runner runs on. The descriptor and
    /// the adapter's power state both answer from this one rule.
    pub fn unusable_diagnostic(observation: &AndroidPhysicalDeviceObservation) -> Option<SafeDiagnostic> {
        if let Some(unusable) = observation.diagnostic() {
            return Some(unusable);
        }
        let sdk_level = observation.identity.as_ref()?.sdk_level?;
        (sdk_level < Self::MINIMUM_SDK_LEVEL).then(|| {
            PhysicalDeviceDiagnostic::OsVersionUnsupported.diagnostic_with_message(
                "Trail needs Android 8.0 (API 26) or later on this device.",
                vec![
                    DiagnosticField::new("sdkLevel", sdk_level.to_string()),
                    DiagnosticField::new("minimumSdkLevel", Self::MINIMUM_SDK_LEVEL.to_string()),
                ],
            )
        })
    }
}

fn non_empty(value: &str) -> Option<String> {
    (!value.is_empty()).then(|| value.to_owned())
}
