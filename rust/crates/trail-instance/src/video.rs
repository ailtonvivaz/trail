//! H.264 framing for the shared instance feed. Partial packets live on the producer,
//! independently of each consumer's next read.
use std::{sync::Arc, time::Duration};

use async_trait::async_trait;
use bytes::Bytes;
use futures_util::future::BoxFuture;
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenGeometry;
use trail_stream::{
    EncodedScreenChunk, H264AnnexBConverter, ScreenStreamChunkKind as Kind, ScreenStreamCodec, ScreenStreamEpoch,
    ScreenStreamFormat, ScreenStreamLimits,
};

use super::{InstanceControl, connection::GeometryFeed, disconnected, hub::Feed, invalid_reply};

/// The wait before each new channel after a loss.
const REATTACH: [Duration; 4] =
    [Duration::ZERO, Duration::from_millis(250), Duration::from_millis(500), Duration::from_secs(1)];
/// A channel that lasts this long earns the attempts back.
const STABLE_NANOSECONDS: u64 = 5_000_000_000;

pub const MAX_FRAME_BYTES: usize = ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES;

pub struct Frame {
    pub geometry: ScreenGeometry,
    pub keyframe: bool,
    pub annex_b: Vec<u8>,
}

#[async_trait]
pub trait Video: Send {
    /// Wait without a deadline on a still screen. Bound the packet once the first byte arrives.
    async fn frame(&mut self) -> TrailResult<Frame>;
    /// A supervised relaunch retires the old encoder while the app target stays live.
    fn retired(&self) -> bool {
        false
    }
    /// Changes this video's rate while a frame is being read. `None`: the engine has one rate.
    fn pacer(&self) -> Option<Arc<dyn Pacer>> {
        None
    }
}

#[async_trait]
pub trait Pacer: Send + Sync {
    /// At most this many pictures per second; `None` is every picture.
    async fn pace(&self, maximum_per_second: Option<u8>) -> TrailResult<()>;
}

/// The rate one video channel was asked for. A change runs beside the frames, which never wait
/// for the engine to answer it.
struct Rate {
    /// `None`: not known, so the next frame asks again.
    asked: Option<Option<u8>>,
    change: Option<BoxFuture<'static, TrailResult<()>>>,
    failed: bool,
}

impl Rate {
    /// Every channel starts at every picture.
    fn new() -> Self {
        Self { asked: Some(None), change: None, failed: false }
    }

    /// The next frame, following the viewers' rate as it changes. Neither read is dropped for the
    /// other: a packet or a command can be half done.
    async fn next(&mut self, source: &mut Box<dyn Video>, feed: &Feed) -> TrailResult<Frame> {
        let pacer = source.pacer();
        let mut frame = std::pin::pin!(source.frame());
        // Without this a mirror in use could stay slow. One attempt per frame bounds it.
        if std::mem::take(&mut self.failed) {
            self.asked = None;
        }
        loop {
            let wanted = feed.rate();
            if self.change.is_none()
                && self.asked != Some(wanted)
                && let Some(pacer) = pacer.clone()
            {
                self.asked = Some(wanted);
                self.change = Some(Box::pin(async move { pacer.pace(wanted).await }));
            }
            tokio::select! {
                biased;
                _ = feed.paced.notified() => {}
                changed = async { self.change.as_mut().expect("a running change").await }, if self.change.is_some() => {
                    self.change = None;
                    if let Err(error) = changed {
                        self.failed = true;
                        super::registry::LOG.debug(
                            "The app video keeps its rate",
                            &[("error.code", trail_logging::LogValue::public(error.code))],
                        );
                    }
                }
                frame = &mut frame => return frame,
            }
        }
    }
}

/// The engine closes an app's video when the Mac's encoder falls behind, which many apps drawing at
/// once can cause. The app is still there: only its video is opened again, and its Session stays.
struct Channel<'a> {
    control: &'a dyn InstanceControl,
    clock: &'a SharedClock,
    losses: usize,
    opened_at: u64,
    /// The channel in use sent a picture. Without this an encoder that never draws could be
    /// restored forever.
    delivered: bool,
}

impl<'a> Channel<'a> {
    fn new(control: &'a dyn InstanceControl, clock: &'a SharedClock) -> Self {
        Self { control, clock, losses: 0, opened_at: clock.now(), delivered: false }
    }

    fn opened(&mut self) {
        self.opened_at = self.clock.now();
        self.delivered = false;
    }

    /// The channel in use ended. A still screen sends no second picture, so what earns the
    /// attempts back is how long the channel lasted, not when a picture came.
    fn closed(&mut self) {
        if self.delivered && self.clock.now().saturating_sub(self.opened_at) >= STABLE_NANOSECONDS {
            self.losses = 0;
        }
        self.delivered = false;
    }

    async fn open(&mut self) -> TrailResult<Box<dyn Video>> {
        self.closed();
        match self.control.video().await {
            Err(error) => self.reopen(error).await,
            Ok(source) => {
                self.opened();
                Ok(source)
            }
        }
    }

    /// The caller has already dropped the channel that failed with `error`.
    async fn reopen(&mut self, mut error: TrailError) -> TrailResult<Box<dyn Video>> {
        self.closed();
        loop {
            let lost = matches!(error.detail_value("reason"), Some("instance_disconnected" | "engine_busy"));
            if !lost || self.control.ended().is_cancelled() {
                return Err(error);
            }
            let Some(wait) = REATTACH.get(self.losses) else { return Err(interrupted()) };
            self.losses += 1;
            super::registry::LOG.debug(
                "Restoring the app video after a closed channel",
                &[("error.code", trail_logging::LogValue::public(error.code))],
            );
            if !wait.is_zero() {
                self.clock.sleep_for(*wait).await;
            }
            match self.control.video().await {
                Ok(source) => {
                    self.opened();
                    return Ok(source);
                }
                Err(next) => error = next,
            }
        }
    }
}

/// Never a stale Session: the app runs, and the viewer may ask for its video again.
fn interrupted() -> TrailError {
    TrailError::new(
        TrailErrorCode::Timeout,
        "The app's video was interrupted. Try again, or close other app instances if it continues.",
    )
    .retryable(true)
    .detail("reason", "instance_video_interrupted")
}

/// The first channel of a feed, with the same patience as the ones that follow.
pub(super) async fn open(control: &dyn InstanceControl, clock: &SharedClock) -> TrailResult<Box<dyn Video>> {
    Channel::new(control, clock).open().await
}

pub(super) async fn produce(
    mut source: Box<dyn Video>,
    control: &dyn InstanceControl,
    feed: &Feed,
    clock: &SharedClock,
    geometry: &GeometryFeed,
) -> TrailResult<()> {
    let mut encoder = Framing::default();
    let mut channel = Channel::new(control, clock);
    let mut rate = Rate::new();
    loop {
        let frame = tokio::select! {
            biased;
            _ = feed.synchronize.notified(), if !encoder.fresh => {
                // The engines start each new viewer with configuration and a keyframe.
                drop(source);
                source = channel.open().await?;
                encoder.fresh = true;
                rate = Rate::new();
                continue;
            }
            frame = rate.next(&mut source, feed) => match frame {
                Err(error) if source.retired() && !control.ended().is_cancelled() => {
                    super::registry::LOG.debug("Reattaching the viewer after an app relaunch",
                        &[("error.code", trail_logging::LogValue::public(error.code))]);
                    drop(source);
                    source = channel.open().await?;
                    encoder.fresh = true;
                    rate = Rate::new();
                    continue;
                }
                Err(error) => {
                    drop(source);
                    source = channel.reopen(error).await?;
                    encoder.fresh = true;
                    rate = Rate::new();
                    continue;
                }
                Ok(frame) => frame,
            },
        };
        let viewport = frame.geometry;
        let changed = encoder.current.as_ref().map(|value| value.0) != Some(viewport);
        let stamp = clock.now();
        let chunks = encoder.encode(frame, stamp)?;
        channel.delivered = true;
        if changed {
            geometry.record_frame(viewport);
        }
        feed.publish(&chunks);
    }
}

struct Framing {
    sequence: u64,
    epoch: u64,
    current: Option<(ScreenGeometry, Bytes)>,
    fresh: bool,
}

impl Default for Framing {
    fn default() -> Self {
        Self { sequence: 0, epoch: 0, current: None, fresh: true }
    }
}

impl Framing {
    fn encode(&mut self, frame: Frame, stamp: u64) -> TrailResult<Vec<EncodedScreenChunk>> {
        let unit = H264AnnexBConverter::default()
            .convert_access_unit(&frame.annex_b)
            .map_err(|_| invalid_reply("instance_video_annex_b"))?;
        if unit.is_keyframe != frame.keyframe || (self.fresh && !unit.is_keyframe) {
            return Err(invalid_reply("instance_video_keyframe"));
        }
        let mut out = Vec::with_capacity(2);
        if let Some(configuration) = unit.decoder_configuration {
            if !unit.is_keyframe {
                return Err(invalid_reply("instance_video_configuration"));
            }
            let current = (frame.geometry, configuration.clone());
            if self.fresh || self.current.as_ref() != Some(&current) {
                self.epoch = self.epoch.checked_add(1).ok_or_else(disconnected)?;
                self.current = Some(current);
            }
            out.push(self.chunk(Kind::Configuration, frame.geometry, configuration, stamp)?);
        } else if self.fresh || self.current.as_ref().map(|v| v.0) != Some(frame.geometry) {
            return Err(invalid_reply("instance_video_configuration"));
        }
        self.fresh = false;
        let kind = if unit.is_keyframe { Kind::Keyframe } else { Kind::Delta };
        out.push(self.chunk(kind, frame.geometry, unit.payload, stamp)?);
        Ok(out)
    }

    fn chunk(
        &mut self,
        kind: Kind,
        geometry: ScreenGeometry,
        payload: Bytes,
        stamp: u64,
    ) -> TrailResult<EncodedScreenChunk> {
        self.sequence = self.sequence.checked_add(1).ok_or_else(disconnected)?;
        EncodedScreenChunk::new(
            kind,
            ScreenStreamCodec::H264,
            ScreenStreamFormat::Avcc,
            ScreenStreamEpoch::new(self.epoch)?,
            self.sequence,
            stamp,
            geometry,
            payload,
        )
    }
}

#[cfg(test)]
mod instance_tests {
    use super::*;
    use trail_runtime::{ScreenPixelSize, ScreenRect};

    fn picture(keyframe: bool, width: i64) -> Frame {
        let geometry = ScreenGeometry::new(
            ScreenRect::new(0., 0., width as f64, 600.).unwrap(),
            Some(ScreenPixelSize::new(width, 600).unwrap()),
            1.,
            None,
            None,
            None,
        )
        .unwrap();
        let annex_b = if keyframe {
            vec![0, 0, 0, 1, 0x67, 66, 0, 30, 0x80, 0, 0, 1, 0x68, 0x80, 0, 0, 1, 0x65, 0x80]
        } else {
            vec![0, 0, 0, 1, 0x41, 0x80]
        };
        Frame { geometry, keyframe, annex_b }
    }

    #[test]
    fn the_first_picture_and_each_resynchronization_start_with_configuration() {
        let mut codec = Framing::default();
        assert!(codec.encode(picture(false, 320), 1).is_err());
        let first = codec.encode(picture(true, 320), 2).unwrap();
        assert_eq!(first.len(), 2);
        assert_eq!(first[0].kind, Kind::Configuration);
        assert_eq!(first[1].kind, Kind::Keyframe);
        assert_eq!(&first[1].payload[..], &[0, 0, 0, 2, 0x65, 0x80]);
        assert_eq!(first[1].epoch, first[0].epoch);
        let next = codec.encode(picture(false, 320), 3).unwrap();
        assert_eq!(next.len(), 1);
        assert_eq!(next[0].kind, Kind::Delta);
        assert_eq!(next[0].sequence, 3);
        assert_eq!(next[0].epoch, first[1].epoch);
        assert!(codec.encode(picture(false, 400), 4).is_err());
        codec.fresh = true;
        let sync = codec.encode(picture(true, 320), 5).unwrap();
        assert_ne!(first[0].epoch, sync[0].epoch);
        assert_eq!(sync[0].sequence, 4);
    }

    #[test]
    fn a_keyframe_flag_cannot_turn_a_delta_into_a_keyframe() {
        let mut frame = picture(false, 320);
        frame.keyframe = true;
        assert!(Framing::default().encode(frame, 1).is_err());
    }
}
