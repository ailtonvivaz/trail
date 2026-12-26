//! Who uses a device.

use std::sync::Arc;

use trail_daemon_application::DaemonApplication;

use super::{refuse_parameters, state_topic};
use crate::observations::signaled_observation_source::device_of;
use crate::observations::{
    ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed,
};

/// `deviceDrivers` (device, state): who uses the device, the payload of `POST /v0/device-drivers`
/// (`DeviceDriversResponse`). Recomputed at every lease acquired or released and when a client's
/// 15 s grace ends; never reads the device or opens a Session. Every subscriber gets the same list
/// (a client hides its own entry). Params: none.
pub(super) fn device_drivers(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("deviceDrivers", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("deviceDrivers", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut changes = application.device_drivers().changes(&device_id);
                    while let Some(snapshot) = changes.next().await {
                        values.send(trail_wire::device_drivers(
                            &snapshot.drivers,
                            snapshot.controller.as_ref(),
                            &device_id,
                        ));
                    }
                    Ok(())
                }))
            })
        })))
    })
}
