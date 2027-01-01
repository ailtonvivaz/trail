//! What the device stream pushes. Called on the library's generation thread; nothing here blocks.

use std::sync::Arc;

use bytes::Bytes;
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_device_contracts::{IosDeviceMirrorError, IosDevicePixelSize, IosDeviceStreamEvent};
use trail_logging::LogValue;
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamEvent, ScreenStreamFormat,
    ScreenStreamProducerStatistics, ScreenStreamStatistics,
};

use super::lifecycle::LOG;
use super::{Configured, IosDeviceScreenStreamHub};
use crate::mailbox::IosDeviceBoundedScreenStreamMailbox;

type Mailboxes = Vec<Arc<IosDeviceBoundedScreenStreamMailbox>>;

enum AccessUnitAdmission {
    SynchronizationPoint {
        configured: Configured,
        configuration_sequence: u64,
        keyframe_sequence: u64,
        mailboxes: Mailboxes,
    },
    Delta {
        configured: Configured,
        sequence: u64,
        mailboxes: Mailboxes,
        needs_keyframe: bool,
    },
    Failure(TrailError),
}

impl IosDeviceScreenStreamHub {
    pub fn receive(self: &Arc<Self>, event: IosDeviceStreamEvent) {
        match event {
            IosDeviceStreamEvent::ParameterSets { vps, sps, pps, visible_pixels } => {
                match (self.options.configure)(&vps, &sps, &pps, visible_pixels) {
                    Ok(configuration) => self.receive_codec_configuration(
                        ScreenStreamCodec::Hevc,
                        configuration.hvc_c,
                        configuration.visible_pixels,
                    ),
                    Err(error) => {
                        drop(self.begin_shutdown(Some(error)));
                    }
                }
            }
            IosDeviceStreamEvent::CodecConfiguration { codec, data, visible_pixels } => {
                self.receive_codec_configuration(codec, Bytes::from(data), visible_pixels);
            }
            IosDeviceStreamEvent::AccessUnit { data, is_sync, .. } => self.receive_access_unit(data, is_sync),
            IosDeviceStreamEvent::Pcm { data, host_nanoseconds } => self.receive_pcm(data, host_nanoseconds),
            IosDeviceStreamEvent::Stalled(detail) => {
                LOG.debug(
                    "device screen stream stalled",
                    &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
                );
                self.lock().keyframe_requested_at = None;
                self.request_keyframe();
                self.publish_statistics();
                self.check_takeover();
            }
            IosDeviceStreamEvent::Ended(detail) => {
                LOG.debug(
                    "device screen stream ended",
                    &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
                );
                drop(self.begin_shutdown(Some(IosDeviceMirrorError::disconnected(
                    &self.device_id,
                    "The connection to the physical device was lost.",
                ))));
            }
            IosDeviceStreamEvent::Issue(detail) => LOG.debug(
                "device screen stream: best-effort step failed",
                &[("device", LogValue::id(&self.device_id)), ("detail", LogValue::private(detail))],
            ),
        }
    }

    fn receive_pcm(&self, data: Bytes, host_nanoseconds: u64) {
        let (monitor, recording) = {
            let state = self.lock();
            if state.stopped || state.stream.is_none() || self.options.cmio_stream_opener.is_none() {
                return;
            }
            (state.monitor.clone(), state.recording.upgrade())
        };
        if let Some(monitor) = monitor {
            monitor(&data);
        }
        if let Some(recording) = recording {
            recording.receive_pcm(data, host_nanoseconds);
        }
    }

    fn receive_codec_configuration(&self, codec: ScreenStreamCodec, payload: Bytes, visible: IosDevicePixelSize) {
        let upright = self.options.cmio_stream_opener.is_some();
        let (mailboxes, notify_orientation) = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            if state.configured.as_ref().is_some_and(|current| {
                current.codec == codec && current.config_payload == payload && current.visible_pixels == visible
            }) {
                return;
            }
            let previous_visible = state.configured.as_ref().map(|current| current.visible_pixels);
            let Some(screen) = state.screen else { return };
            let geometry = if upright {
                upright_geometry(visible, screen.scale).unwrap_or_else(|error| {
                    LOG.debug(
                        "CMIO stream geometry rejected; keeping lockdown geometry",
                        &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                    );
                    screen
                })
            } else {
                screen
            };
            // The first configuration of an open keeps the epoch the open bumped; a later one
            // changes it only when the encoded picture changed size (the screen geometry itself is
            // the lockdown one).
            if let Some(previous) = previous_visible.filter(|previous| *previous != visible) {
                state.epoch_raw_value = state.epoch_raw_value.checked_add(1).unwrap_or(1);
                LOG.debug(
                    "device screen stream picture size changed; new epoch",
                    &[
                        ("from", LogValue::private(format!("{previous:?}"))),
                        ("to", LogValue::private(format!("{visible:?}"))),
                    ],
                );
            }
            let epoch = match ScreenStreamEpoch::new(state.epoch_raw_value) {
                Ok(epoch) => epoch,
                Err(error) => {
                    LOG.debug(
                        "screen stream epoch rejected; the configuration was not applied",
                        &[("error.type", LogValue::error_type(&error)), ("error", LogValue::error(&error))],
                    );
                    return;
                }
            };
            state.configured =
                Some(Configured { epoch, codec, config_payload: payload, visible_pixels: visible, geometry });
            state.awaiting_synchronization_point = true;
            let orientation_changed = upright
                && previous_visible
                    .is_none_or(|previous| (previous.width > previous.height) != (visible.width > visible.height));
            (state.mailboxes.values().cloned().collect::<Mailboxes>(), orientation_changed)
        };
        if notify_orientation {
            self.picture_orientation_signals.signal();
        }
        // Decoders restart from the next keyframe, which carries the new configuration.
        for mailbox in mailboxes {
            mailbox.await_next_synchronization_point();
        }
    }

    fn receive_access_unit(self: &Arc<Self>, payload: Bytes, is_sync: bool) {
        let captured_at = self.options.clock.now();
        let admission = {
            let mut state = self.lock();
            // Before the first configuration (or after the hub stopped) nothing can be decoded.
            if state.stopped {
                return;
            }
            let Some(configured) = state.configured.clone() else { return };
            let mailboxes: Mailboxes = state.mailboxes.values().cloned().collect();
            state.encoded_frame_count = state.encoded_frame_count.wrapping_add(1);
            state.encoded_byte_count = state.encoded_byte_count.wrapping_add(payload.len() as u64);
            if is_sync {
                state.keyframe_count = state.keyframe_count.wrapping_add(1);
                state.keyframe_requested_at = None;
                state.awaiting_synchronization_point = false;
                if state.encoded_sequence <= u64::MAX - 2 {
                    let configuration_sequence = state.encoded_sequence + 1;
                    state.encoded_sequence = configuration_sequence + 1;
                    AccessUnitAdmission::SynchronizationPoint {
                        configured,
                        configuration_sequence,
                        keyframe_sequence: state.encoded_sequence,
                        mailboxes,
                    }
                } else {
                    AccessUnitAdmission::Failure(sequence_exhausted())
                }
            } else if state.encoded_sequence < u64::MAX {
                state.encoded_sequence += 1;
                AccessUnitAdmission::Delta {
                    configured,
                    sequence: state.encoded_sequence,
                    mailboxes,
                    needs_keyframe: state.awaiting_synchronization_point,
                }
            } else {
                AccessUnitAdmission::Failure(sequence_exhausted())
            }
        };
        if let Err(error) = self.deliver(admission, payload, captured_at) {
            // A `TrailError` passes through as it is.
            drop(self.begin_shutdown(Some(error)));
        }
    }

    fn deliver(&self, admission: AccessUnitAdmission, payload: Bytes, captured_at: u64) -> TrailResult<()> {
        let chunk = |configured: &Configured, kind, sequence, payload| {
            EncodedScreenChunk::new(
                kind,
                configured.codec,
                ScreenStreamFormat::Avcc,
                configured.epoch,
                sequence,
                captured_at,
                configured.geometry,
                payload,
            )
        };
        match admission {
            AccessUnitAdmission::SynchronizationPoint {
                configured,
                configuration_sequence,
                keyframe_sequence,
                mailboxes,
            } => {
                let configuration = chunk(
                    &configured,
                    ScreenStreamChunkKind::Configuration,
                    configuration_sequence,
                    configured.config_payload.clone(),
                )?;
                let keyframe = chunk(&configured, ScreenStreamChunkKind::Keyframe, keyframe_sequence, payload)?;
                for mailbox in mailboxes {
                    mailbox.offer_synchronization_point(configuration.clone(), keyframe.clone());
                }
                self.publish_statistics();
            }
            AccessUnitAdmission::Delta { configured, sequence, mailboxes, needs_keyframe } => {
                // Deltas while the parameter sets changed, or while a subscriber waits for its
                // synchronization point, cannot be decoded: make sure a keyframe is coming. A
                // subscriber asks only once and the device ignores a request made while its encoder
                // starts, so the hub re-asks on every delta, rate-limited by `request_keyframe`.
                if needs_keyframe || mailboxes.iter().any(|mailbox| mailbox.is_awaiting_keyframe()) {
                    self.request_keyframe();
                }
                let delta = chunk(&configured, ScreenStreamChunkKind::Delta, sequence, payload)?;
                for mailbox in mailboxes {
                    mailbox.offer(ScreenStreamEvent::Chunk(delta.clone()));
                }
            }
            AccessUnitAdmission::Failure(error) => return Err(error),
        }
        Ok(())
    }

    fn publish_statistics(&self) {
        let (epoch, mailboxes, producer) = {
            let state = self.lock();
            if state.stopped {
                return;
            }
            let Some(configured) = &state.configured else { return };
            let active = u64::from(state.stream.is_some());
            let producer = ScreenStreamProducerStatistics {
                encoded_frame_count: state.encoded_frame_count,
                keyframe_count: state.keyframe_count,
                encoded_byte_count: state.encoded_byte_count,
                active_source_count: active,
                active_encoder_count: active,
                active_subscriber_count: state.mailboxes.len() as u64,
                ..Default::default()
            };
            (configured.epoch, state.mailboxes.values().cloned().collect::<Mailboxes>(), producer)
        };
        for mailbox in mailboxes {
            mailbox.offer(ScreenStreamEvent::Statistics(Box::new(ScreenStreamStatistics::new(
                self.options.clock.now(),
                epoch,
                producer,
                mailbox.statistics_snapshot(),
            ))));
        }
    }

    /// Asks the device for a keyframe unless one is already on its way.
    pub(super) fn request_keyframe(&self) {
        let now = self.options.clock.now();
        let stream = {
            let mut state = self.lock();
            if state.stopped {
                return;
            }
            let Some(stream) = state.stream.clone() else { return };
            if state.keyframe_requested_at.is_some_and(|at| now.wrapping_sub(at) < Self::KEYFRAME_RETRY_NANOSECONDS) {
                return;
            }
            state.keyframe_requested_at = Some(now);
            stream
        };
        stream.request_keyframe();
    }
}

fn upright_geometry(visible: IosDevicePixelSize, scale: f64) -> TrailResult<ScreenGeometry> {
    ScreenGeometry::new(
        ScreenRect::new(0.0, 0.0, visible.width as f64 / scale, visible.height as f64 / scale)?,
        Some(ScreenPixelSize::new(visible.width, visible.height)?),
        scale,
        None,
        None,
        None,
    )
}

fn sequence_exhausted() -> TrailError {
    TrailError::new(
        TrailErrorCode::HostTransportUnavailable,
        "The physical device encoded screen chunk sequence exhausted its sequence space.",
    )
}
