//! The `locationTrip` topic as a follow: an opened snapshot, then every later status.
//!
//! The channel reconnects by itself: after the snapshot, `Stale`, `Current` and gap elements carry
//! no status and are skipped (the next value is the truth). Before the snapshot, `Stale` fails the
//! open.

use std::fmt;

use tokio::sync::oneshot;
use trail_api::LocationTripStatusResponse as Status;
use trail_base::{Buffering, EventSender, EventStream, OwnedTask, event_stream};
use trail_logging::{Area, LogValue, Logger};

use super::live_connection::TrailObservationStream;
use super::topic::TrailObserved;
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

static LOG: Logger = Logger::new(Area::Client, "location-trip-observation");

#[derive(Debug, Clone, PartialEq)]
pub struct LocationTripOpened {
    pub stream_id: String,
    pub device_id: String,
    pub snapshot: Status,
}

/// An open trip stream. A failed stream yields the error and ends; dropping it stops following.
pub struct LocationTripFollow {
    pub opened: LocationTripOpened,
    /// Latest-only: a slow reader sees the newest status.
    pub events: EventStream<TrailClientResult<Status>>,
    sender: EventSender<TrailClientResult<Status>>,
    relay: OwnedTask<()>,
}

impl LocationTripFollow {
    pub fn close(&self) {
        self.relay.cancel();
        self.sender.finish();
    }
}

impl fmt::Debug for LocationTripFollow {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LocationTripFollow").field("opened", &self.opened).finish_non_exhaustive()
    }
}

pub struct LocationTripObservationBridge;

impl LocationTripObservationBridge {
    /// Waits for the first status of `upstream`, the device's `locationTrip` observation.
    pub async fn open(
        device_id: &str,
        upstream: TrailObservationStream<Status>,
    ) -> TrailClientResult<LocationTripFollow> {
        let (sender, events) = event_stream(Buffering::Newest(1));
        let (first, snapshot) = oneshot::channel();
        // Dropping this future drops the task with it, and with it the observation.
        let relay = OwnedTask::spawn(relay(device_id.to_owned(), upstream, first, sender.clone()));
        let opened = snapshot.await.unwrap_or_else(|_| Err(ended()))?;
        Ok(LocationTripFollow {
            opened: LocationTripOpened {
                stream_id: format!(
                    "observation:locationTrip:{device_id}:{}",
                    uuid::Uuid::new_v4().to_string().to_uppercase()
                ),
                device_id: opened.device_id.clone(),
                snapshot: opened,
            },
            events,
            sender,
            relay,
        })
    }
}

fn ended() -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, "The Location trip observation ended.")
        .retryable(true)
}

async fn relay(
    device_id: String,
    mut upstream: TrailObservationStream<Status>,
    first: oneshot::Sender<TrailClientResult<Status>>,
    events: EventSender<TrailClientResult<Status>>,
) {
    // Holds the sender until the first status, or the reason there is none, settles the open.
    let mut first = Some(first);
    while let Some(observed) = upstream.next().await {
        match observed {
            Ok(TrailObserved::Value { value, .. } | TrailObserved::Event { value, .. }) => match first.take() {
                // An open that was abandoned aborts this task.
                Some(open) => drop(open.send(Ok(value))),
                None => drop(events.send(Ok(value))),
            },
            Ok(TrailObserved::Stale(error)) => {
                if let Some(open) = first.take() {
                    drop(open.send(Err(error)));
                    return;
                }
                LOG.debug(
                    "Location trip observation stale; the channel reconnects",
                    &[("device.id", LogValue::id(&device_id)), ("error.code", LogValue::public(error.code))],
                );
            }
            Ok(TrailObserved::Current | TrailObserved::Dropped { .. } | TrailObserved::Resynchronized) => {}
            Err(error) => {
                LOG.debug(
                    "Location trip observation ended with an error",
                    &[("device.id", LogValue::id(&device_id)), ("error.type", LogValue::error_type(&error))],
                );
                match first.take() {
                    Some(open) => drop(open.send(Err(error))),
                    None => drop(events.send(Err(error))),
                }
                events.finish();
                return;
            }
        }
    }
    if let Some(open) = first.take() {
        drop(open.send(Err(ended())));
    }
    events.finish();
}
