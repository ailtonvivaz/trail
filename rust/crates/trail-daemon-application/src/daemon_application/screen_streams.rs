//! Connections that show a device's screen: the mirror, which can also drive it, and the watch of
//! a Session that somebody else holds.

use std::sync::Arc;

use async_trait::async_trait;
use futures_util::FutureExt;
use trail_base::{DeviceId, EventStream, TrailError, TrailErrorCode, TrailResult, this_host};
use trail_daemon_runtime::DaemonRuntimeService;
use trail_daemon_services::{
    FollowingWatchStream, OpenedSession, ScreenOpenFailure, ScreenStreamController, SessionHoldReleaseReason,
    open_screen_with_usb_recovery,
};
use trail_device::DeviceHolder;
use trail_runtime::SessionOwnerRequest;
use trail_stream::ScreenStream;

use super::DaemonApplication;
use super::connections::{require_connection_id, stopped_admission, vacate};

/// Why the screen of a device could not be watched.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WatchOpenError {
    /// What the daemon that holds the device answered, or what Trail found out about it.
    Trail(TrailError),
    /// The daemon that holds the device could not be reached, or did not answer as one.
    Unreachable,
}

impl From<TrailError> for WatchOpenError {
    fn from(error: TrailError) -> Self {
        Self::Trail(error)
    }
}

impl WatchOpenError {
    fn or(self, unreachable: impl FnOnce() -> TrailError) -> TrailError {
        match self {
            Self::Trail(error) => error,
            Self::Unreachable => unreachable(),
        }
    }
}

/// Relays a watch-only stream from the other Trail on this computer that holds a device.
#[async_trait]
pub trait WatchStreamRelay: Send + Sync {
    /// `holder` published a data folder.
    async fn open(&self, holder: &DeviceHolder, device_id: &DeviceId) -> Result<ScreenStream, WatchOpenError>;
}

/// For a daemon that reaches no other Trail.
pub struct UnavailableWatchStreamRelay;

#[async_trait]
impl WatchStreamRelay for UnavailableWatchStreamRelay {
    async fn open(&self, _holder: &DeviceHolder, _device_id: &DeviceId) -> Result<ScreenStream, WatchOpenError> {
        let message = "This Trail cannot relay another Trail's screen.";
        Err(TrailError::new(TrailErrorCode::CapabilityUnavailable, message).into())
    }
}

impl DaemonApplication {
    /// Opens the connection's screen stream. `watch` shows the screen of a Session this daemon
    /// already has without changing anything on it (`RuntimeCoordinator::watch_screen_stream`): it
    /// waits for one, takes no lease and no input, and `owner` only names who asked.
    ///
    /// The wait of a watch has no deadline of its own: closing the connection or stopping the
    /// daemon ends it.
    pub async fn open_screen_stream(
        &self,
        connection_id: &str,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
        watch: bool,
    ) -> TrailResult<Arc<ScreenStreamController>> {
        let _work = self.admit_work()?;
        require_connection_id(connection_id, "Screen stream connection ID must not be empty.")?;
        let place = self.occupants.reserve_opening(
            connection_id,
            device_id,
            true,
            "A daemon connection is already bound to this identifier.",
        )?;
        let on_close = vacate(&self.occupants);
        let stopped = || stopped_admission("The daemon stopped admission while opening the screen stream.");
        let controller = if watch {
            tokio::select! {
                biased;
                () = place.terminated() => return Err(cancelled("open screen stream")),
                stream = self.watch_screen_stream(device_id) => {
                    ScreenStreamController::watching(connection_id, stream?, on_close)
                }
            }
        } else {
            // The device is opening a stream for it: that runs to its end, and one that arrives
            // after the connection went away is closed below.
            let (session, stream) = self.open_mirrored_session(device_id, owner).await?;
            ScreenStreamController::new(connection_id, session, stream, on_close)
        };
        let controller = Arc::new(controller);
        if let Err(_place) = place.bind(controller.clone()) {
            controller.close(SessionHoldReleaseReason::DaemonShutdown).await;
            return Err(stopped());
        }
        Ok(controller)
    }

    /// Ends the opening of a connection that went away. False when it opens nothing.
    pub fn terminate_pending_screen_stream_open(&self, connection_id: &str) -> bool {
        self.occupants.terminate_pending(connection_id)
    }

    /// Watches the screen of a Session of `device_id` and keeps following the device
    /// ([`FollowingWatchStream`]): when another Trail on this computer holds it, relays a
    /// watch-only stream from that daemon (so Trail Desktop and Trail Mobile both work through
    /// their own daemon); otherwise watches this daemon's own Session passively.
    async fn watch_screen_stream(&self, device_id: &DeviceId) -> TrailResult<ScreenStream> {
        let stretches = WatchStretches {
            device_id: device_id.clone(),
            runtime: self.runtime.clone(),
            relay: self.watch_stream_relay.clone(),
        };
        let first = stretches.open().await.map_err(|error| {
            error.or(|| {
                TrailError::new(TrailErrorCode::Internal, "The daemon could not open screen stream.")
                    .cause(TrailErrorCode::Internal)
            })
        })?;
        let open_next = move || {
            let stretches = stretches.clone();
            async move {
                stretches.open().await.map_err(|error| {
                    error.or(|| {
                        let message = "The next watched screen stream could not open.";
                        TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
                    })
                })
            }
            .boxed()
        };
        Ok(FollowingWatchStream::make(first, Arc::new(open_next)))
    }

    /// Opens a Session and its screen stream, transparently trying again when a cold screen
    /// capture on a physical iPhone starts the USB configuration switch macOS makes for it
    /// (configuration 4 to 5) before the first frame arrives. Because this settles before
    /// `stream.opened` is sent, no client sees a disconnect or `invalidated`.
    async fn open_mirrored_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<(OpenedSession, ScreenStream)> {
        open_screen_with_usb_recovery(device_id, self.stream_clock.as_ref(), || async {
            self.try_mirrored_session(device_id, owner).await.map_err(ScreenOpenFailure::Mirror)
        })
        .await
    }

    async fn try_mirrored_session(
        &self,
        device_id: &DeviceId,
        owner: &SessionOwnerRequest,
    ) -> TrailResult<(OpenedSession, ScreenStream)> {
        let session = self.runtime.open_session(device_id, owner).await?;
        match session.handle.access().open_screen_stream().await {
            Ok(stream) => Ok((session, stream)),
            Err(error) => {
                session.handle.close();
                Err(error)
            }
        }
    }
}

fn cancelled(operation: &str) -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The daemon operation was cancelled.").detail("operation", operation)
}

/// Opens the stretches of one watch, each from whoever has the device by then.
#[derive(Clone)]
struct WatchStretches {
    device_id: DeviceId,
    runtime: Arc<DaemonRuntimeService>,
    relay: Arc<dyn WatchStreamRelay>,
}

impl WatchStretches {
    /// One stretch: relayed from the other Trail on this computer that holds the device, or this
    /// daemon's own Session. While it waits for a Session of its own, another Trail taking the
    /// device switches it to the relay. A holder that published no data folder cannot be relayed
    /// and fails at once.
    async fn open(&self) -> Result<ScreenStream, WatchOpenError> {
        loop {
            // Subscribed before the check, so a holder arriving in between is still seen.
            let holder_changes = self.runtime.holder_changes();
            if let Some(holder) = self.runtime.foreign_holder(&self.device_id) {
                if holder.data_home.is_empty() {
                    return Err(TrailError::new(
                        TrailErrorCode::DeviceInUse,
                        concat!("Another Trail on ", this_host!(), " holds the device and cannot be watched."),
                    )
                    .detail("reason", "holder_not_watchable")
                    .into());
                }
                return self.relay.open(&holder, &self.device_id).await;
            }
            if let Some(own) = self.watch_own_session(holder_changes).await? {
                return Ok(own);
            }
        }
    }

    /// This daemon's own Session of the device, or `None` once another Trail holds the device.
    async fn watch_own_session(&self, mut holder_changes: EventStream<()>) -> TrailResult<Option<ScreenStream>> {
        let held_elsewhere = async {
            while holder_changes.next().await.is_some() {
                if self.runtime.foreign_holder(&self.device_id).is_some() {
                    return Ok(None);
                }
            }
            let message = "Trail closed while waiting for a Session to watch.";
            Err(TrailError::new(TrailErrorCode::DaemonUnavailable, message).retryable(true))
        };
        tokio::select! {
            own = self.runtime.watch_screen_stream(&self.device_id) => own.map(Some),
            held = held_elsewhere => held,
        }
    }
}
