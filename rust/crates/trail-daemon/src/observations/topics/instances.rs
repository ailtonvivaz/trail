use std::sync::Arc;
use std::time::Duration;

use super::{CORRELATION, VERSION, global_state, signaled_feed};
use crate::observations::ObservationTopicDescriptor;
use trail_daemon_application::DaemonApplication;

pub(super) fn instances(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let instances = application.runtime().instances().clone();
    global_state("instances", move |_| {
        let (signals, snapshot) = (instances.clone(), instances.clone());
        signaled_feed(
            "instances",
            None,
            Duration::ZERO,
            move || signals.changes(),
            move || {
                let instances = snapshot.list();
                async move { Ok(trail_wire::instances_response(instances, CORRELATION, VERSION)) }
            },
        )
    })
}
