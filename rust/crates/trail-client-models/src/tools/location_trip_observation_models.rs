//! Following a trip.

use std::future::Future;
use std::pin::Pin;

use trail_base::EventStream;

use crate::{LocationTripStatus, TrailClientError};

#[derive(Debug, Clone, PartialEq)]
pub struct LocationTripObservationOpened {
    pub stream_id: String,
    pub device_id: String,
    pub snapshot: LocationTripStatus,
}

type CloseFuture = Pin<Box<dyn Future<Output = Result<(), TrailClientError>> + Send>>;
type CloseOperation = Box<dyn Fn() -> CloseFuture + Send + Sync>;

/// An open trip stream: the status when it opened and every later one. A failed stream yields the
/// error and ends.
pub struct LocationTripFollow {
    pub opened: LocationTripObservationOpened,
    pub events: EventStream<Result<LocationTripStatus, TrailClientError>>,
    close: CloseOperation,
}

impl LocationTripFollow {
    pub fn new<F, Fut>(
        opened: LocationTripObservationOpened,
        events: EventStream<Result<LocationTripStatus, TrailClientError>>,
        close: F,
    ) -> Self
    where
        F: Fn() -> Fut + Send + Sync + 'static,
        Fut: Future<Output = Result<(), TrailClientError>> + Send + 'static,
    {
        Self {
            opened,
            events,
            close: Box::new(move || Box::pin(close())),
        }
    }

    pub async fn close(&self) -> Result<(), TrailClientError> {
        (self.close)().await
    }
}

impl std::fmt::Debug for LocationTripFollow {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter
            .debug_struct("LocationTripFollow")
            .field("opened", &self.opened)
            .finish_non_exhaustive()
    }
}
