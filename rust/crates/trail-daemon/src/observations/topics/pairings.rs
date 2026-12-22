//! Physical devices being paired and what adb says of the local network.

use std::future::Future;
use std::sync::Arc;

use trail_base::EventStream;
use trail_daemon_application::DaemonApplication;

use super::{CORRELATION, FeedResult, VERSION, global_state};
use crate::observations::{ObservationTopicDescriptor, ObservationTopicRegistry, ObservedValue, StateObservationFeed};

/// `devicePairings` (global, state): every pairing attempt of a physical device that is running or
/// ended in the last minute, pushed by the platform adapter at each state change. A snapshot on
/// subscribing, then one value per change; nothing is read on a timer. The value carries no code and
/// no QR payload.
pub(super) fn device_pairings(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("devicePairings", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        changed_readings(
            move || signals.physical_device_pairing_changes(),
            move || {
                let application = reads.clone();
                async move {
                    let pairings = application.physical_device_pairings().await;
                    trail_wire::physical_device_pairings(&pairings, CORRELATION, VERSION)
                }
            },
        )
    })
}

/// `adbLocalNetworkBlocked` (global, state): macOS keeps adb from the local network.
pub(super) fn adb_local_network_blocked(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("adbLocalNetworkBlocked", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        changed_readings(
            move || signals.adb_local_network_evidence_changes(),
            move || {
                let application = reads.clone();
                async move { application.is_adb_local_network_blocked().await }
            },
        )
    })
}

/// `adbServerRestartOffered` (global, state): restarting the adb server would let it see the network.
pub(super) fn adb_server_restart_offered(application: &Arc<DaemonApplication>) -> ObservationTopicDescriptor {
    let application = application.clone();
    global_state("adbServerRestartOffered", move |_| {
        let (signals, reads) = (application.clone(), application.clone());
        changed_readings(
            move || signals.adb_local_network_evidence_changes(),
            move || {
                let application = reads.clone();
                async move { application.is_adb_server_restart_offered().await }
            },
        )
    })
}

/// The value now, then again after a signal that changed it.
fn changed_readings<Value: ObservedValue, Reading>(
    signals: impl Fn() -> EventStream<()> + Send + Sync + 'static,
    read: impl Fn() -> Reading + Send + Sync + 'static,
) -> FeedResult
where
    Reading: Future<Output = Value> + Send + 'static,
{
    let (signals, read) = (Arc::new(signals), Arc::new(read));
    Ok(Arc::new(StateObservationFeed::new(move || {
        let (signals, read) = (signals.clone(), read.clone());
        Box::pin(async move {
            Ok(ObservationTopicRegistry::relay(true, move |values| async move {
                // Subscribed before the first read, so no change falls between the two; a host
                // without the platform never signals and still gets its snapshot.
                let mut signals = signals();
                let mut last = read().await;
                values.send(last.clone());
                while signals.next().await.is_some() {
                    // A signal may show nothing new: only a different value is sent.
                    let next = read().await;
                    if next != last {
                        last = next.clone();
                        values.send(next);
                    }
                }
                Ok(())
            }))
        })
    })))
}

#[cfg(test)]
mod tests {
    use std::sync::Mutex;

    use trail_base::{Buffering, event_stream};

    use super::*;
    use crate::locking::locked;
    use crate::observations::ObservationEmitter;

    #[tokio::test]
    async fn it_sends_the_value_now_then_one_per_change_and_nothing_for_a_signal_that_changed_nothing() {
        let current = Arc::new(Mutex::new(Vec::<&str>::new()));
        let (signal, signals) = event_stream(Buffering::Unbounded);
        let signals = Mutex::new(Some(signals));
        let read = current.clone();
        let feed = changed_readings(
            move || locked(&signals).take().expect("the signals open once"),
            move || {
                let value = locked(&read).clone();
                async move { value }
            },
        )
        .unwrap_or_else(|_| panic!("the feed is made"));
        let (sender, mut bodies) = event_stream(Buffering::Unbounded);
        let _running = trail_base::OwnedTask::spawn(async move {
            let emitter = ObservationEmitter::new(move |body| {
                sender.send(String::from_utf8(body).unwrap());
                Box::pin(async {})
            });
            feed.run(emitter).await
        });
        assert_eq!(bodies.next().await.as_deref(), Some("[]"));
        // The signal in the middle changed nothing: the next value is the last change.
        for (value, expected) in
            [("waitingForScan", Some("[\"waitingForScan\"]")), ("connected", Some("[\"connected\"]"))]
        {
            signal.send(());
            tokio::task::yield_now().await;
            *locked(&current) = vec![value];
            signal.send(());
            assert_eq!(bodies.next().await.as_deref(), expected);
        }
    }
}
