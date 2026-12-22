//! Frames copied out of the framebuffer and encoded as H.264.

use std::collections::HashSet;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;

use bytes::Bytes;
use trail_android_stream::{
    H264CompressionOutcome, H264Encoder, H264EncoderConfiguration, H264EncoderFactory, H264Picture,
};
use trail_base::{SharedClock, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{ScreenGeometry, ScreenStreamEpoch};
use trail_stream::{ScreenStreamLimits, ScreenStreamProducerMetricsRecorder, ScreenStreamSaturating};
use trail_videotoolbox::VideoToolboxH264EncoderFactory;

use super::framebuffer::{CallbackQueue, IosSimulatorFramebuffer, Surface};
use crate::native::{BGRA, PixelRotation};

#[derive(Debug, Clone, PartialEq)]
pub struct IosSimulatorH264EncodedFrame {
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenGeometry,
    pub is_keyframe: bool,
    /// The `avcC` record. Present exactly once, on the first IDR of an epoch.
    pub decoder_configuration: Option<Bytes>,
    /// Length-prefixed H.264 NAL units matching `decoder_configuration` (AVCC, not Annex B).
    pub payload: Bytes,
}

#[derive(Debug, Clone, PartialEq)]
pub enum IosSimulatorH264EncodingOutcome {
    Encoded(Box<IosSimulatorH264EncodedFrame>),
    Dropped,
    Unchanged,
}

pub type IosSimulatorH264Completion = Box<dyn FnOnce(TrailResult<IosSimulatorH264EncodingOutcome>) + Send + 'static>;

pub trait IosSimulatorH264Encoding: Send + Sync {
    /// Confined to the media queue of the encoder. Every accepted frame completes exactly once.
    fn encode(
        &self,
        frame: &IosSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        force_keyframe: bool,
        completion: IosSimulatorH264Completion,
    );

    /// Confined to the media queue and idempotent.
    fn invalidate(&self);
}

pub type IosH264CompressionCompletion = Box<dyn FnOnce(TrailResult<H264CompressionOutcome>) + Send + 'static>;

/// One compression session, completing on the media queue.
pub trait IosH264CompressionSession: Send + Sync {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>>;
    fn encode(
        &self,
        picture: Arc<dyn H264Picture>,
        frame_index: u64,
        force_keyframe: bool,
        completion: IosH264CompressionCompletion,
    );
    fn close(&self);
}

pub trait IosH264CompressionSessionFactory: Send + Sync {
    fn make_session(
        &self,
        width: usize,
        height: usize,
        configuration: &H264EncoderConfiguration,
        media_queue: &CallbackQueue,
    ) -> TrailResult<Box<dyn IosH264CompressionSession>>;
}

/// The Mac's VideoToolbox. Encodes run on `runtime`.
#[derive(Debug, Clone)]
pub struct VideoToolboxCompressionSessions {
    runtime: tokio::runtime::Handle,
}

impl VideoToolboxCompressionSessions {
    pub fn new(runtime: tokio::runtime::Handle) -> Self {
        Self { runtime }
    }
}

impl IosH264CompressionSessionFactory for VideoToolboxCompressionSessions {
    fn make_session(
        &self,
        width: usize,
        height: usize,
        configuration: &H264EncoderConfiguration,
        media_queue: &CallbackQueue,
    ) -> TrailResult<Box<dyn IosH264CompressionSession>> {
        let encoder = VideoToolboxH264EncoderFactory.make_encoder(width as i64, height as i64, configuration)?;
        Ok(Box::new(VideoToolboxSession {
            encoder: Arc::from(encoder),
            runtime: self.runtime.clone(),
            media_queue: media_queue.clone(),
        }))
    }
}

struct VideoToolboxSession {
    encoder: Arc<dyn H264Encoder>,
    runtime: tokio::runtime::Handle,
    media_queue: CallbackQueue,
}

impl IosH264CompressionSession for VideoToolboxSession {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>> {
        self.encoder.make_picture()
    }

    fn encode(
        &self,
        picture: Arc<dyn H264Picture>,
        frame_index: u64,
        force_keyframe: bool,
        completion: IosH264CompressionCompletion,
    ) {
        let encoder = self.encoder.clone();
        let queue = self.media_queue.clone();
        self.runtime.spawn(async move {
            let result = encoder.encode(&*picture, frame_index, force_keyframe).await;
            queue.exec_async(move || completion(result));
        });
    }

    fn close(&self) {
        self.encoder.close();
    }
}

/// What the synchronous work on the media queue costs before a frame reaches VideoToolbox:
/// comparing it with the last one and copying it out of the surface SimulatorKit keeps writing to.
#[derive(Default)]
struct PreparationCost {
    frames: u64,
    unchanged: u64,
    compare_nanoseconds: u64,
    copy_nanoseconds: u64,
    maximum_nanoseconds: u64,
}

const LOG_PREPARATION_EVERY_FRAMES: u64 = 120;

#[derive(Default)]
struct State {
    invalidated: bool,
    preparation: PreparationCost,
    configured_epochs: HashSet<ScreenStreamEpoch>,
    /// The session reports its `avcC` when it changes; each epoch needs it once.
    decoder_configuration: Option<Bytes>,
    last_accepted: Option<Arc<dyn H264Picture>>,
    presentation_frame_index: u64,
}

struct Rotation {
    session: PixelRotation,
    surface: Surface,
}

struct Inner {
    /// Source framebuffer size.
    width: usize,
    height: usize,
    encoded_width: usize,
    encoded_height: usize,
    metrics: Arc<ScreenStreamProducerMetricsRecorder>,
    clock: SharedClock,
    state: Mutex<State>,
}

pub struct IosSimulatorH264Encoder {
    inner: Arc<Inner>,
    rotation: Option<Rotation>,
    session: Box<dyn IosH264CompressionSession>,
}

impl IosSimulatorH264Encoder {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        media_queue: &CallbackQueue,
        width: usize,
        height: usize,
        quarter_turns: i64,
        configuration: &H264EncoderConfiguration,
        metrics: Arc<ScreenStreamProducerMetricsRecorder>,
        clock: SharedClock,
        sessions: &dyn IosH264CompressionSessionFactory,
    ) -> TrailResult<Self> {
        if width == 0 || height == 0 {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "An H.264 encoder requires positive pixel dimensions.",
            ));
        }
        let turns = quarter_turns.rem_euclid(4);
        let (encoded_width, encoded_height) = if turns % 2 == 1 { (height, width) } else { (width, height) };
        let rotation = if turns == 0 {
            None
        } else {
            let surface = Surface::new_bgra(encoded_width, encoded_height)
                .ok_or_else(|| pixel_buffer_error("A stable H.264 pixel buffer could not be allocated."))?;
            Some(Rotation { session: PixelRotation::new(turns)?, surface })
        };
        let session = sessions.make_session(encoded_width, encoded_height, configuration, media_queue)?;
        Ok(Self {
            inner: Arc::new(Inner {
                width,
                height,
                encoded_width,
                encoded_height,
                metrics,
                clock,
                state: Mutex::default(),
            }),
            rotation,
            session,
        })
    }

    fn prepare(
        &self,
        frame: &IosSimulatorFramebuffer,
        epoch: ScreenStreamEpoch,
        force_keyframe: bool,
    ) -> TrailResult<Option<Arc<dyn H264Picture>>> {
        let started = Instant::now();
        let turned = self.rotation.is_some();
        let baseline = self.inner.lock().last_accepted.clone().filter(|_| !force_keyframe);
        if !turned
            && let Some(baseline) = &baseline
            && self.inner.surface_matches(&frame.surface, &**baseline)?
        {
            self.inner.record_preparation(nanoseconds(started), 0, true);
            return Ok(None);
        }
        let compared = nanoseconds(started);
        let picture = self.stable_copy(frame, epoch)?;
        self.inner.record_preparation(compared, nanoseconds(started).saturating_sub(compared), false);
        // A turned frame is compared after the turn: the baseline holds the turned copy.
        if turned
            && let Some(baseline) = &baseline
            && pictures_match(&*picture, &**baseline)?
        {
            return Ok(None);
        }
        Ok(Some(picture))
    }

    fn stable_copy(
        &self,
        frame: &IosSimulatorFramebuffer,
        epoch: ScreenStreamEpoch,
    ) -> TrailResult<Arc<dyn H264Picture>> {
        require_bgra(&frame.surface)?;
        let mut picture = self.session.make_picture().map_err(|error| {
            with_status(pixel_buffer_error("A stable H.264 pixel buffer could not be allocated."), &error)
        })?;
        let source = match &self.rotation {
            Some(rotation) => {
                rotation.session.rotate(&frame.surface, &rotation.surface)?;
                &rotation.surface
            }
            None => &frame.surface,
        };
        let row = self.inner.encoded_width * 4;
        let rows = self.inner.encoded_height;
        let copied = source
            .read(|bytes, stride| {
                let mut fits = stride >= row;
                picture
                    .write(&mut |destination, destination_stride| {
                        fits &= destination_stride >= row;
                        if fits {
                            for (into, from) in
                                destination.chunks_mut(destination_stride).zip(bytes.chunks(stride)).take(rows)
                            {
                                into[..row].copy_from_slice(&from[..row]);
                            }
                        }
                    })
                    .map_err(|error| {
                        with_status(pixel_buffer_error("The stable H.264 pixel buffer could not be locked."), &error)
                    })?;
                if fits {
                    Ok(())
                } else {
                    Err(TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The H.264 pixel-copy row stride is smaller than the native frame.",
                    ))
                }
            })
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The iOS Simulator framebuffer could not be locked for H.264 encoding.",
                )
                .retryable(true)
            })?;
        copied?;
        self.inner.metrics.record_stable_pixel_copy(epoch, row * rows);
        Ok(Arc::from(picture))
    }
}

impl IosSimulatorH264Encoding for IosSimulatorH264Encoder {
    fn encode(
        &self,
        frame: &IosSimulatorFramebuffer,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        force_keyframe: bool,
        completion: IosSimulatorH264Completion,
    ) {
        let refused = if self.inner.lock().invalidated {
            Some(TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator H.264 encoder is closed."))
        } else if sequence == 0 {
            Some(TrailError::new(TrailErrorCode::InvalidArgument, "An encoded screen frame sequence must be positive."))
        } else if frame.width != self.inner.width || frame.height != self.inner.height {
            Some(
                TrailError::new(
                    TrailErrorCode::DeviceChanged,
                    "The iOS Simulator framebuffer geometry changed during an encode epoch.",
                )
                .retryable(true)
                .detail("expected", format!("{}x{}", self.inner.width, self.inner.height))
                .detail("actual", format!("{}x{}", frame.width, frame.height)),
            )
        } else {
            None
        };
        if let Some(error) = refused {
            completion(Err(error));
            return;
        }
        let picture = match self.prepare(frame, epoch, force_keyframe) {
            Ok(Some(picture)) => picture,
            Ok(None) => return completion(Ok(IosSimulatorH264EncodingOutcome::Unchanged)),
            Err(error) => return completion(Err(error)),
        };
        let index = {
            let mut state = self.inner.lock();
            state.presentation_frame_index += 1;
            state.last_accepted = Some(picture.clone());
            state.presentation_frame_index
        };
        let inner = self.inner.clone();
        let captured_at = frame.captured_at_monotonic_nanoseconds;
        let started = inner.clock.now();
        self.session.encode(
            picture,
            index,
            force_keyframe,
            Box::new(move |result| {
                inner
                    .metrics
                    .record_encode(epoch.raw_value(), ScreenStreamSaturating::elapsed(started, inner.clock.now()));
                completion(inner.outcome(result, geometry, epoch, sequence, captured_at, force_keyframe));
            }),
        );
    }

    fn invalidate(&self) {
        {
            let mut state = self.inner.lock();
            if state.invalidated {
                return;
            }
            state.invalidated = true;
            state.configured_epochs.clear();
            state.last_accepted = None;
        }
        self.session.close();
    }
}

impl Inner {
    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the fields consistent.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn outcome(
        &self,
        result: TrailResult<H264CompressionOutcome>,
        geometry: ScreenGeometry,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        captured_at: u64,
        force_keyframe: bool,
    ) -> TrailResult<IosSimulatorH264EncodingOutcome> {
        let output = match result? {
            H264CompressionOutcome::Dropped => {
                self.metrics.record_producer_dropped_frame(epoch);
                return Ok(IosSimulatorH264EncodingOutcome::Dropped);
            }
            H264CompressionOutcome::Encoded(output) => output,
        };
        self.metrics.record_encoded_payload_materialization(epoch.raw_value(), output.payload.len());
        if output.payload.is_empty() || output.payload.len() > ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "VideoToolbox produced an empty or oversized H.264 access unit.",
            )
            .detail("bytes", output.payload.len().to_string())
            .detail("maximumBytes", ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES.to_string()));
        }
        if force_keyframe && !output.is_keyframe {
            return Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "VideoToolbox did not honor the forced H.264 IDR request.",
            )
            .retryable(true));
        }
        let mut decoder_configuration = None;
        if output.is_keyframe {
            let mut state = self.lock();
            if let Some(configuration) = output.decoder_configuration.filter(|bytes| !bytes.is_empty()) {
                state.decoder_configuration = Some(configuration);
            }
            if !state.invalidated
                && !state.configured_epochs.contains(&epoch)
                && let Some(configuration) = state.decoder_configuration.clone()
            {
                state.configured_epochs.insert(epoch);
                decoder_configuration = Some(configuration);
            }
            if !state.configured_epochs.contains(&epoch) {
                return Err(TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The first H.264 IDR of an epoch did not contain avcC configuration.",
                ));
            }
        }
        Ok(IosSimulatorH264EncodingOutcome::Encoded(Box::new(IosSimulatorH264EncodedFrame {
            epoch,
            sequence,
            captured_at_monotonic_nanoseconds: captured_at,
            geometry,
            is_keyframe: output.is_keyframe,
            decoder_configuration,
            payload: output.payload,
        })))
    }

    fn surface_matches(&self, surface: &Surface, baseline: &dyn H264Picture) -> TrailResult<bool> {
        require_bgra(surface)?;
        if baseline.width() != self.width || baseline.height() != self.height {
            return Err(unsupported_surface());
        }
        let row = self.width * 4;
        let height = self.height;
        surface
            .read(|bytes, stride| {
                let mut equal = None;
                baseline
                    .read(&mut |other, other_stride| {
                        if stride >= row && other_stride >= row {
                            equal = Some(rows_match(bytes, stride, other, other_stride, row, height));
                        }
                    })
                    .map_err(|error| {
                        with_status(
                            pixel_buffer_error("The stable H.264 comparison buffer could not be locked."),
                            &error,
                        )
                    })?;
                equal.ok_or_else(|| {
                    TrailError::new(
                        TrailErrorCode::HostTransportUnavailable,
                        "The H.264 pixel-comparison row stride is smaller than the native frame.",
                    )
                })
            })
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The iOS Simulator framebuffer could not be locked for comparison.",
                )
                .retryable(true)
            })?
    }

    fn record_preparation(&self, compare: u64, copy: u64, unchanged: bool) {
        let line = {
            let mut state = self.lock();
            let cost = &mut state.preparation;
            cost.frames += 1;
            cost.unchanged += u64::from(unchanged);
            cost.compare_nanoseconds += compare;
            cost.copy_nanoseconds += copy;
            cost.maximum_nanoseconds = cost.maximum_nanoseconds.max(compare + copy);
            if cost.frames < LOG_PREPARATION_EVERY_FRAMES {
                return;
            }
            std::mem::take(cost)
        };
        LOG.debug(
            "Stream frame preparation",
            &[
                ("frames", LogValue::public(line.frames)),
                ("unchanged", LogValue::public(line.unchanged)),
                ("compareUsAvg", LogValue::public(line.compare_nanoseconds / line.frames / 1_000)),
                ("copyUsAvg", LogValue::public(line.copy_nanoseconds / line.frames / 1_000)),
                ("maxUs", LogValue::public(line.maximum_nanoseconds / 1_000)),
            ],
        );
    }
}

fn nanoseconds(since: Instant) -> u64 {
    u64::try_from(since.elapsed().as_nanos()).unwrap_or(u64::MAX)
}

fn unsupported_surface() -> TrailError {
    TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The iOS Simulator framebuffer is not a supported BGRA surface.",
    )
}

fn require_bgra(surface: &Surface) -> TrailResult<()> {
    if surface.pixel_format() == BGRA && surface.bytes_per_element() >= 4 { Ok(()) } else { Err(unsupported_surface()) }
}

fn pixel_buffer_error(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message.to_owned()).retryable(true)
}

/// Carries the Core Video status of the failed call, when it reported one.
fn with_status(error: TrailError, cause: &TrailError) -> TrailError {
    match cause.details.iter().find(|detail| detail.key == "status") {
        Some(detail) => error.detail("cvReturn", detail.value.clone()),
        None => error,
    }
}

fn rows_match(left: &[u8], left_stride: usize, right: &[u8], right_stride: usize, row: usize, rows: usize) -> bool {
    left.chunks(left_stride).zip(right.chunks(right_stride)).take(rows).all(|(a, b)| a[..row] == b[..row])
}

/// Byte-compares two stable pictures of the same shape.
fn pictures_match(left: &dyn H264Picture, right: &dyn H264Picture) -> TrailResult<bool> {
    if left.width() != right.width() || left.height() != right.height() {
        return Ok(false);
    }
    let (row, rows) = (left.width() * 4, left.height());
    let mut equal = false;
    let mut inner = Ok(());
    left.read(&mut |a, a_stride| {
        inner = right.read(&mut |b, b_stride| equal = rows_match(a, a_stride, b, b_stride, row, rows));
    })
    .map_err(|error| with_status(pixel_buffer_error("The turned H.264 frame could not be locked."), &error))?;
    inner.map_err(|error| {
        with_status(pixel_buffer_error("The stable H.264 comparison buffer could not be locked."), &error)
    })?;
    Ok(equal)
}
