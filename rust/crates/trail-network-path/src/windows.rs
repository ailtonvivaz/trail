//! The connectivity Windows reports.

use trail_base::{Buffering, EventStream, event_stream};
use trail_logging::{Area, LogValue, Logger};
use trail_windows::ConnectivityWatch;

static LOG: Logger = Logger::new(Area::Daemon, "network-path");

pub(crate) fn reachability() -> Option<EventStream<bool>> {
    let (sender, stream) = event_stream(Buffering::Newest(1));
    let updates = sender.clone();
    let watch = match ConnectivityWatch::new(move |reachable| {
        updates.send(reachable);
    }) {
        Ok(watch) => watch,
        Err(error) => {
            LOG.debug("Network changes cannot be watched", &[("error", LogValue::error(&error))]);
            return None;
        }
    };
    sender.on_termination(move |_| drop(watch));
    Some(stream)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    #[tokio::test]
    async fn the_current_state_comes_first() {
        let mut states = super::reachability().unwrap();
        let first = tokio::time::timeout(Duration::from_secs(10), states.next()).await.unwrap();
        assert!(first.is_some());
    }
}
