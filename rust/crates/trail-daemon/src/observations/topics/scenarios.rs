//! The device's latest Scenario Run.

use std::sync::Arc;

use trail_daemon_application::DaemonApplication;

use super::{CORRELATION, VERSION, refuse_parameters, state_topic};
use crate::observations::{
    ObservationTopicDescriptor, ObservationTopicRegistry, ObservationTopicScope, StateObservationFeed, device_of,
};

/// `scenarioRun` (device, state): the device's latest Scenario Run, in the shape of the Run read
/// route (`ScenarioRunResponse`). The Run controller publishes every change the runner makes
/// (started, each step, the verdict); nothing is read on a timer. No value until the device's
/// first Run since the daemon started; a finished Run stays until the next one.
pub(super) fn scenario_run(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    state_topic("scenarioRun", ObservationTopicScope::Device, move |key| {
        let device_id = device_of("scenarioRun", key)?;
        refuse_parameters(key)?;
        let application = application.clone();
        Ok(Arc::new(StateObservationFeed::new(move || {
            let (application, device_id) = (application.clone(), device_id.clone());
            Box::pin(async move {
                Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                    let mut runs = application.scenario_run_states().changes(&device_id);
                    while let Some(run) = runs.next().await {
                        values.send(trail_wire::scenario_run_response(&run, None, CORRELATION, VERSION)?);
                    }
                    Ok(())
                }))
            })
        })))
    })
}
