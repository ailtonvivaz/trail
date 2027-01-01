//! Opening, closing and shutting down the device stream, in the order they were asked.

use std::future::Future;
use std::sync::Arc;

use tokio::sync::{oneshot, watch};
use trail_base::{OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::{
    IosDeviceMediaFailure, IosDeviceMirrorError, IosDeviceStream, IosDeviceStreamEventHandler, PhysicalDeviceMirroring,
};
use trail_logging::{Area, LogValue, Logger};
use trail_runtime::{CleanupFailure, SessionTeardownReport};
use trail_stream::ScreenStreamTerminal;

use super::{IosDeviceScreenStreamHub, State, closed_error};
use crate::mirror_admission::IosDeviceMirrorAdmission;

pub(super) static LOG: Logger = Logger::new(Area::Ios, "device-mirror");

pub(super) fn log_abandoned_work() {
    LOG.debug("device screen stream work ended without finishing", &[]);
}

pub(super) fn unconfirmed_report() -> SessionTeardownReport {
    SessionTeardownReport::new(
        false,
        vec![CleanupFailure::new(
            "ios-device-media-stream",
            TrailErrorCode::HostTransportUnavailable,
            "The screen stream's stop on the device was not confirmed.",
        )],
    )
}

impl IosDeviceScreenStreamHub {
    /// Appends `work` to the serialized open/close chain. The work runs to its end even when the
    /// caller stops waiting for it.
    pub(super) fn enqueue<T: Send + 'static>(
        &self,
        work: impl Future<Output = T> + Send + 'static,
    ) -> oneshot::Receiver<T> {
        self.chain(&mut self.lock(), work)
    }

    fn chain<T: Send + 'static>(
        &self,
        state: &mut State,
        work: impl Future<Output = T> + Send + 'static,
    ) -> oneshot::Receiver<T> {
        let (done, next) = oneshot::channel::<()>();
        let previous = state.lifecycle.replace(next);
        let (answer, result) = oneshot::channel();
        self.runtime.spawn(async move {
            if let Some(previous) = previous {
                // Nothing is ever sent: the link resolves when its operation drops it.
                let _ = previous.await;
            }
            let value = work.await;
            if answer.send(value).is_err() {
                LOG.debug("nobody waits for the device screen stream work any more", &[]);
            }
            drop(done);
        });
        result
    }

    pub(super) async fn ensure_open(self: Arc<Self>) -> TrailResult<()> {
        {
            let state = self.lock();
            if state.stopped {
                return Err(closed_error(&state));
            }
            if state.stream.is_some() {
                return Ok(());
            }
        }

        let session_id = uuid::Uuid::new_v4();
        // The screen's size first: without it nothing can be described, and the device is not
        // touched.
        let screen = (self.screen_geometry)().await?;
        self.lock().screen = Some(screen);

        let weak = Arc::downgrade(&self);
        let events: IosDeviceStreamEventHandler = Arc::new(move |event| {
            if let Some(hub) = weak.upgrade() {
                hub.receive(event);
            }
        });

        let opened = if let Some(opener) = &self.options.cmio_stream_opener {
            if self.generation.info().transport != trail_device::DeviceTransport::Usb {
                return Err(IosDeviceMirrorError::unavailable(
                    &self.device_id,
                    &format!(
                        "Screen mirroring on iOS {} or earlier requires a USB cable. Connect the cable to mirror \
                         this device.",
                        PhysicalDeviceMirroring::LAST_CORE_MEDIA_IO_MAJOR_VERSION
                    ),
                    "cmio_requires_usb",
                ));
            }
            LOG.debug("device CMIO screen stream opening", &[("device", LogValue::id(&self.device_id))]);
            self.begin_epoch();
            opener(events).await
        } else {
            IosDeviceMirrorAdmission {
                generation: self.generation.clone(),
                marker: self.marker.clone(),
                device_id: self.device_id.clone(),
            }
            .admit()
            .await?;
            // Marked before the stream is asked for: a daemon killed from here on leaves an orphan
            // the next open recognises as ours.
            self.marker.add(session_id);
            // The epoch is bumped before the open so what the open delivers belongs to it.
            LOG.debug("device screen stream opening", &[("device", LogValue::id(&self.device_id))]);
            self.begin_epoch();
            self.generation.open_stream(session_id, Self::DEVICE_SESSION_TIMEOUT, events).await
        };

        let stream = match opened {
            Ok(stream) => stream,
            Err(failure) => {
                LOG.debug(
                    "device screen stream did not open",
                    &[
                        ("device", LogValue::id(&self.device_id)),
                        ("failure", LogValue::private(format!("{failure:?}"))),
                    ],
                );
                if matches!(failure, IosDeviceMediaFailure::Refused(_)) {
                    // The device answered with an error: nothing was started.
                    self.marker.remove(session_id);
                }
                return Err(IosDeviceMirrorError::open(&failure, &self.device_id));
            }
        };

        // Exactly one monitor for the USB stream, even when a recording joins a mirror.
        let monitor = self.options.cmio_monitor.as_ref().filter(|_| self.options.cmio_stream_opener.is_some());
        let refused = {
            let mut state = self.lock();
            if state.stopped {
                Some(closed_error(&state))
            } else {
                // Only an accepted stream gets one: a new monitor takes over the device's sound.
                state.monitor = monitor.map(|make| make(&self.device_id));
                state.stream = Some(stream.clone());
                state.stream_session_id = Some(session_id);
                None
            }
        };
        match refused {
            None => Ok(()),
            Some(error) => {
                // The hub stopped while the stream opened: it must not outlive the hub.
                self.close(stream, session_id).await;
                Err(error)
            }
        }
    }

    fn begin_epoch(&self) {
        let mut state = self.lock();
        state.epoch_raw_value = state.epoch_raw_value.checked_add(1).unwrap_or(1);
        state.configured = None;
        state.awaiting_synchronization_point = false;
        state.keyframe_requested_at = None;
    }

    /// Closes the device stream when no subscriber is left (and the hub is still running).
    pub(super) async fn close_if_idle(&self) {
        let idle = {
            let state = self.lock();
            state.mailboxes.is_empty() && !state.stopped
        };
        if idle {
            self.close_open_stream().await;
        }
    }

    /// Takes the open stream, if any, and stops it on the device. `true` when nothing is left
    /// running.
    pub(super) async fn close_open_stream(&self) -> bool {
        let taken = {
            let mut state = self.lock();
            match (state.stream.clone(), state.stream_session_id) {
                (Some(stream), Some(session)) => {
                    state.stream = None;
                    state.stream_session_id = None;
                    state.configured = None;
                    state.awaiting_synchronization_point = false;
                    state.keyframe_requested_at = None;
                    state.recording = Default::default();
                    Some((stream, session, state.monitor.take()))
                }
                _ => None,
            }
        };
        match taken {
            Some((stream, session, monitor)) => {
                drop(monitor);
                self.close(stream, session).await
            }
            None => true,
        }
    }

    async fn close(&self, stream: Arc<dyn IosDeviceStream>, session_id: uuid::Uuid) -> bool {
        match stream.close().await {
            Ok(()) => {
                if self.options.cmio_stream_opener.is_none() {
                    self.marker.remove(session_id);
                }
                LOG.debug("device screen stream stop confirmed", &[("device", LogValue::id(&self.device_id))]);
                true
            }
            Err(failure) => {
                // Not confirmed: the marker keeps the session, so the next open stops it as our
                // orphan.
                LOG.debug(
                    "device screen stream stop was not confirmed",
                    &[
                        ("device", LogValue::id(&self.device_id)),
                        ("error.type", LogValue::error_type(&failure)),
                        ("error", LogValue::error(&failure)),
                    ],
                );
                false
            }
        }
    }

    pub(super) fn remove_subscriber(self: &Arc<Self>, identifier: u64) {
        let (removed, became_idle) = {
            let mut state = self.lock();
            let removed = state.mailboxes.remove(&identifier);
            let became_idle = removed.is_some() && state.mailboxes.is_empty() && !state.stopped;
            if became_idle {
                state.idle_close = None;
            }
            (removed, became_idle)
        };
        if let Some(mailbox) = removed {
            trail_stream::PlatformScreenStreamSubscription::cancel(&*mailbox);
        }
        // The last subscriber is gone: the mirror is not visible, so free the device's media
        // session once the linger passes without a new subscriber (`close_if_idle` checks again).
        if !became_idle {
            return;
        }
        let linger = self.options.idle_linger;
        // A lingering USB capture would keep the phone's speaker silent after the mirror closes.
        if linger.is_zero() || self.options.cmio_stream_opener.is_some() {
            let hub = self.clone();
            drop(self.enqueue(async move { hub.close_if_idle().await }));
            return;
        }
        let weak = Arc::downgrade(self);
        let task = {
            let _runtime = self.runtime.enter();
            OwnedTask::spawn(async move {
                tokio::time::sleep(linger).await;
                if let Some(hub) = weak.upgrade() {
                    let closing = hub.clone();
                    drop(hub.enqueue(async move { closing.close_if_idle().await }));
                }
            })
        };
        let mut state = self.lock();
        if state.mailboxes.is_empty() && !state.stopped {
            state.idle_close = Some(task);
        }
    }

    pub(super) fn begin_shutdown(
        self: &Arc<Self>,
        error: Option<TrailError>,
    ) -> watch::Receiver<Option<SessionTeardownReport>> {
        self.picture_orientation_signals.finish();
        let mut state = self.lock();
        if let Some(shutdown) = &state.shutdown {
            return shutdown.clone();
        }
        state.stopped = true;
        state.terminal_error = error.clone();
        state.idle_close = None;
        let mailboxes: Vec<_> = state.mailboxes.drain().map(|(_, mailbox)| mailbox).collect();
        state.configured = None;
        let (report, receiver) = watch::channel(None);
        let hub = self.clone();
        drop(self.chain(&mut state, async move {
            for mailbox in mailboxes {
                match &error {
                    Some(error) => mailbox.finish(ScreenStreamTerminal::producer_failure(error.clone())),
                    None => trail_stream::PlatformScreenStreamSubscription::cancel(&*mailbox),
                }
            }
            let confirmed = hub.close_open_stream().await;
            report.send_replace(Some(if confirmed {
                SessionTeardownReport::new(true, Vec::new())
            } else {
                unconfirmed_report()
            }));
        }));
        state.shutdown = Some(receiver.clone());
        receiver
    }
}
