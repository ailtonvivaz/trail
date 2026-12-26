//! Where a device plays on the host.

use std::sync::Arc;

use trail_daemon_application::DaemonApplication;

use super::{refuse_parameters, state_topic};
use crate::observations::{
    ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed, device_of,
};

/// `soundOutput` (device, state): the device's output on the host, why nobody hears it and its
/// level, sent by its controller at each change. The device is listened to only while someone
/// subscribes.
pub(super) fn sound_output(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("soundOutput", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("soundOutput", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut states = application.sound_output_changes(&device_id).await;
                    while let Some(state) = states.next().await {
                        values.send(trail_wire::sound_output_state(&state));
                    }
                    Ok(())
                }))
            })
        })))
    })
}
