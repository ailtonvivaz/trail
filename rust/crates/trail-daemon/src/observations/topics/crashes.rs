//! The `crashes` topic.

use std::sync::Arc;

use serde::Serialize;
use trail_api as api;
use trail_base::{Buffering, EventStream, event_stream};
use trail_daemon_application::DaemonApplication;
use trail_diagnostics::CrashAssemblerChange;
use trail_logging::{Area, Logger};
use trail_stream::ObservationTopicClass;

use crate::observations::{FlowObservationFeed, ObservationFeed, ObservationTopicDescriptor, ObservationTopicScope};

static LOG: Logger = Logger::new(Area::Daemon, "observations");

/// One event: `{"change":…,"crash":…}`.
#[derive(Debug, Clone, Serialize)]
struct CrashEvent {
    change: &'static str,
    crash: api::CrashSummary,
}

/// `crashes` (global, flow): every crash as it is created or changes. On a host where no platform
/// watches crashes the topic exists and stays silent.
pub(super) fn crashes(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    ObservationTopicDescriptor {
        name: "crashes".to_owned(),
        topic_class: ObservationTopicClass::Flow,
        scope: ObservationTopicScope::Global,
        make_feed: Arc::new(move |_, _| {
            let application = application.clone();
            let feed: Arc<dyn ObservationFeed> = Arc::new(FlowObservationFeed::stream(move || {
                let events = events(&application);
                Box::pin(async move { Ok(events) })
            }));
            Box::pin(async move { Ok(feed) })
        }),
    }
}

fn events(application: &DaemonApplication) -> EventStream<CrashEvent> {
    let (sender, events) = event_stream(Buffering::Unbounded);
    let Some(mut changes) = application.observe_crashes() else {
        LOG.debug("Crash topic opened on a host without crash capture; it stays silent", &[]);
        // Held until the consumer leaves, so the topic stays open.
        let held = sender.clone();
        sender.on_termination(move |_| drop(held));
        return events;
    };
    let relayed = sender.clone();
    let relay = tokio::spawn(async move {
        while let Some(change) = changes.next().await {
            relayed.send(event(&change));
        }
    });
    let relay = relay.abort_handle();
    sender.on_termination(move |_| relay.abort());
    events
}

fn event(change: &CrashAssemblerChange) -> CrashEvent {
    CrashEvent { change: trail_wire::crash_change_name(change), crash: trail_wire::crash_summary(change.report()) }
}
