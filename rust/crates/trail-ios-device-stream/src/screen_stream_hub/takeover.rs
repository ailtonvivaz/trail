//! Another client takes the screen.

use std::collections::HashSet;
use std::sync::Arc;

use tokio::sync::watch;
use trail_base::monotonic_deadline;
use trail_ios_device_contracts::{IosDeviceMediaStatus, IosDeviceMirrorError};
use trail_logging::LogValue;
use trail_stream::ScreenStreamTerminal;

use super::IosDeviceScreenStreamHub;
use super::lifecycle::{LOG, log_abandoned_work};

impl IosDeviceScreenStreamHub {
    /// On a stall, waits for the keyframe the stall asked for: a still screen sends nothing but
    /// still answers it. No frame within the grace and another client's stream on the media server
    /// means the device moved the video there. Without one (a slow link) the stream goes on
    /// waiting. A stream another client left listed (it dies by its timeout) does not count while
    /// ours still gets frames.
    pub(super) fn check_takeover(self: &Arc<Self>) {
        if self.options.cmio_stream_opener.is_some() {
            return;
        }
        let mut state = self.lock();
        let Some(session) = state.stream_session_id else { return };
        if state.stopped || state.takeover_check.is_some() {
            return;
        }
        let frames = state.encoded_frame_count;
        let (running, finished) = watch::channel(());
        state.takeover_check = Some(finished);
        let hub = self.clone();
        self.runtime.spawn(async move {
            hub.run_takeover_check(session, frames).await;
            hub.lock().takeover_check = None;
            drop(running);
        });
    }

    async fn run_takeover_check(self: &Arc<Self>, session: uuid::Uuid, frames_at_stall: u64) {
        let clock = &self.options.clock;
        clock.sleep_until(monotonic_deadline(self.options.takeover_grace, clock.now())).await;
        let silent = {
            let state = self.lock();
            state.stream_session_id == Some(session) && state.encoded_frame_count == frames_at_stall
        };
        if !silent {
            return;
        }
        let status = match self.generation.media_status().await {
            Ok(status) => status,
            Err(failure) => {
                LOG.debug(
                    "device media status unreadable after a stall; the stream waits",
                    &[
                        ("device", LogValue::id(&self.device_id)),
                        ("error.type", LogValue::error_type(&failure)),
                        ("error", LogValue::error(&failure)),
                    ],
                );
                return;
            }
        };
        let mut ours = self.marker.ids();
        ours.insert(session.to_string());
        if !Self::another_client_streams(&status, &ours) {
            return;
        }
        let hub = self.clone();
        if self.enqueue(async move { hub.yield_screen(session).await }).await.is_err() {
            log_abandoned_work();
        }
    }

    /// Whether the media server runs a stream that is not one of `ours` (lowercase client session
    /// ids). An unnamed stream is not ours either; an answer that lists nothing tells nothing.
    pub fn another_client_streams(status: &IosDeviceMediaStatus, ours: &HashSet<String>) -> bool {
        status.streams.iter().any(|stream| stream.client_session_id.as_ref().is_none_or(|id| !ours.contains(id)))
    }

    /// Waits for the running stall check, if any (tests: the signal that it decided).
    pub async fn takeover_check_finished(&self) {
        let running = self.lock().takeover_check.clone();
        if let Some(mut running) = running {
            // Nothing is ever sent: the channel closes when the check ends.
            while running.changed().await.is_ok() {}
        }
    }

    /// Ends the subscribers of `session` with `media_session_taken` and stops it on the device,
    /// unless a new open already replaced it.
    async fn yield_screen(self: Arc<Self>, session: uuid::Uuid) {
        let mailboxes: Vec<_> = {
            let mut state = self.lock();
            if state.stopped || state.stream_session_id != Some(session) {
                return;
            }
            state.mailboxes.drain().map(|(_, mailbox)| mailbox).collect()
        };
        LOG.debug(
            "another client took the device's screen; the mirror pauses",
            &[("device", LogValue::id(&self.device_id)), ("subscribers", LogValue::public(mailboxes.len()))],
        );
        // A subscriber failure: the Session and its input stay; only this stream ends.
        let terminal = ScreenStreamTerminal::subscriber_failure(IosDeviceMirrorError::taken(&self.device_id));
        for mailbox in mailboxes {
            mailbox.finish(terminal.clone());
        }
        self.close_open_stream().await;
    }
}
