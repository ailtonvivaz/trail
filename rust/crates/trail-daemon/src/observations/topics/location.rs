//! Simulated location: where a device is, its trip and the saved places.

use std::sync::Arc;
use std::time::Duration;

use trail_api as api;
use trail_base::{DeviceId, EventStream, TrailResult};
use trail_daemon_application::DaemonApplication;
use trail_runtime::SessionClientKind::Unknown;

use super::device_topic::{SAFETY_INTERVAL, device_topic, keyed_topic, observer};
use super::{CORRELATION, VERSION, global_state, refuse_parameters, signaled_feed, state_topic};
use crate::observations::{
    ObservationKey, ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed,
    device_of,
};

/// `location` (device, state): the device's simulated location as `POST /v0/location-readbacks`
/// reads it. Read again after every location set or cleared through the daemon (any client), every
/// status of the device's trip and, on the Android Emulator, every move of the guest's GPS fix
/// (the Runner's push: Extended Controls, `adb emu geo fix`). The iOS Simulator cannot be read back
/// (the answer is what Trail applied), so a location set outside Trail never shows. 30 s safety
/// read on both.
///
/// Side effect on Android: the push needs an active GPS request (with GPS off, a `geo fix` never
/// reaches the guest, so a passive listener hears nothing), and Android shows its location
/// indicator in the status bar while somebody observes this topic.
pub(super) fn location(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    keyed_topic("location", move |key| {
        refuse_parameters(key)?;
        Ok(device_topic(&application, "location", SAFETY_INTERVAL, location_changes, location_state))
    })
}

async fn location_changes(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<EventStream<()>> {
    let owner = observer(Unknown, "tools.location.observe-changes")?;
    Ok(application.observe_location_changes(&device_id, &owner))
}

async fn location_state(
    application: Arc<DaemonApplication>,
    device_id: DeviceId,
    _key: ObservationKey,
) -> TrailResult<api::LocationReadbackResponse> {
    let owner = observer(Unknown, "tools.location.current")?;
    let result = application.current_location(&device_id, &owner).await?;
    trail_wire::location_readback(&result, CORRELATION, VERSION)
}

/// `locationTrip` (device, state): the device's trip, the payload of the trip read route. The trip
/// player publishes every status it takes as it takes it; nothing is read on a timer. `idle` until
/// the device's first trip since the daemon started; a finished trip stays in its terminal phase
/// until the next one starts.
pub(super) fn location_trip(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("locationTrip", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("locationTrip", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut statuses = application.observe_location_trip(&device_id);
                    while let Some(status) = statuses.next().await {
                        values.send(trail_wire::location_trip(&device_id, &status, CORRELATION, VERSION)?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}

/// `locationTripPath` (device, state): the road of the device's trip, published once per trip: the
/// `locationTrip` status repeats `pathRevision` and a client draws the road when the two match.
/// Revision 0 with no points until the device's first trip and after a teleport or clear.
pub(super) fn location_trip_path(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("locationTripPath", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("locationTripPath", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut roads = application.observe_location_trip_path(&device_id);
                    while let Some(road) = roads.next().await {
                        values.send(trail_wire::location_trip_path(
                            &device_id,
                            road.path_revision,
                            &road.points,
                            road.destination.as_ref(),
                            CORRELATION,
                            VERSION,
                        )?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}

/// `locationPlaces` (global, state): the saved places as `/v0/location-places` answers. Only the
/// daemon writes the file: read after every change made through it, plus a 30 s safety read.
pub(super) fn location_places(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("locationPlaces", move |key| {
        refuse_parameters(key)?;
        let (signals, reading) = (application.clone(), application.clone());
        signaled_feed(
            "locationPlaces",
            Some(SAFETY_INTERVAL),
            Duration::from_millis(150),
            move || signals.location_places_changes(),
            move || {
                let application = reading.clone();
                async move {
                    let places = application.location_places()?;
                    Ok(trail_wire::location_places(&places, CORRELATION, VERSION))
                }
            },
        )
    })
}
