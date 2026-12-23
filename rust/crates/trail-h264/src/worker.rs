//! An encoder on a thread of its own. Encoding blocks for milliseconds and an encoder's calls must
//! never overlap, so one thread owns it and takes the frames in order.

use std::sync::{Arc, Mutex, PoisonError, mpsc};

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_android_stream::{
    AndroidH264AnnexBConverter, H264CompressionOutcome, H264CompressionOutput, H264Encoder, H264Picture,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::picture::{MemoryPicture, PicturePool, Pixels};

pub(crate) static LOG: Logger = Logger::new(Area::Media, "h264-encoding");

/// One way of encoding, used by one thread.
pub(crate) trait Engine {
    /// Appends the frame's access unit to `output` in Annex B framing, parameter sets included when
    /// it is an IDR picture. Leaving `output` empty drops the frame.
    fn encode(
        &mut self,
        pixels: &Pixels,
        frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> TrailResult<()>;

    fn change_bit_rate(&mut self, average_bit_rate: u32) -> TrailResult<()>;
}

enum Job {
    Encode {
        pixels: Arc<Pixels>,
        frame_index: u64,
        force_keyframe: bool,
        answer: oneshot::Sender<TrailResult<H264CompressionOutcome>>,
    },
    BitRate(u32),
}

pub(crate) struct ThreadedEncoder {
    width: usize,
    height: usize,
    pool: Arc<PicturePool>,
    /// `None` once closed: the thread answers what it already took and ends.
    jobs: Mutex<Option<mpsc::Sender<Job>>>,
}

impl ThreadedEncoder {
    /// Opens an engine on its thread and waits until it is ready. `on_failure` runs when the engine
    /// fails to encode a frame.
    pub(crate) fn start<E: Engine>(
        width: usize,
        height: usize,
        open: impl FnOnce() -> TrailResult<E> + Send + 'static,
        on_failure: impl Fn() + Send + 'static,
    ) -> TrailResult<Self> {
        let (jobs, received) = mpsc::channel();
        let (ready, opened) = mpsc::sync_channel(1);
        let run = move || {
            // `start` waits for this answer, so it is always taken.
            let mut engine = match open() {
                Ok(engine) => {
                    let _ = ready.send(Ok(()));
                    engine
                }
                Err(error) => {
                    let _ = ready.send(Err(error));
                    return;
                }
            };
            serve(&mut engine, &received, &on_failure);
        };
        std::thread::Builder::new().name("h264-encoder".to_owned()).spawn(run).map_err(|error| {
            encoder_failure("The H.264 encoder's thread could not be started.").detail("cause", error.to_string())
        })?;
        opened.recv().unwrap_or_else(|_| Err(encoder_failure("The H.264 encoder stopped while it was opening.")))?;
        Ok(Self { width, height, pool: Arc::default(), jobs: Mutex::new(Some(jobs)) })
    }

    fn send(&self, job: Job) -> TrailResult<()> {
        let jobs = self.jobs.lock().unwrap_or_else(PoisonError::into_inner);
        jobs.as_ref().ok_or_else(closed)?.send(job).map_err(|_| closed())
    }
}

fn serve(engine: &mut impl Engine, jobs: &mpsc::Receiver<Job>, on_failure: &impl Fn()) {
    let converter = AndroidH264AnnexBConverter::default();
    let mut encoded = Vec::new();
    while let Ok(job) = jobs.recv() {
        match job {
            Job::Encode { pixels, frame_index, force_keyframe, answer } => {
                encoded.clear();
                let outcome = engine.encode(&pixels, frame_index, force_keyframe, &mut encoded);
                drop(pixels);
                if outcome.is_err() {
                    on_failure();
                }
                // Nobody waits for an abandoned frame.
                let _ = answer.send(outcome.and_then(|()| compression_outcome(&converter, &encoded)));
            }
            Job::BitRate(average_bit_rate) => {
                if let Err(error) = engine.change_bit_rate(average_bit_rate) {
                    LOG.debug("h264_bit_rate_change_failed", &[("cause", LogValue::private(error))]);
                }
            }
        }
    }
}

fn compression_outcome(converter: &AndroidH264AnnexBConverter, encoded: &[u8]) -> TrailResult<H264CompressionOutcome> {
    if encoded.is_empty() {
        return Ok(H264CompressionOutcome::Dropped);
    }
    let unit = converter.convert_access_unit(encoded).map_err(|error| {
        encoder_failure("The H.264 encoder answered an access unit Trail cannot read.")
            .detail("reason", error.to_string())
    })?;
    if unit.is_keyframe && unit.decoder_configuration.is_none() {
        return Err(encoder_failure("The H.264 encoder answered a key frame without its parameter sets."));
    }
    Ok(H264CompressionOutcome::Encoded(H264CompressionOutput {
        is_keyframe: unit.is_keyframe,
        decoder_configuration: unit.decoder_configuration,
        payload: unit.payload,
    }))
}

#[async_trait]
impl H264Encoder for ThreadedEncoder {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>> {
        if self.jobs.lock().unwrap_or_else(PoisonError::into_inner).is_none() {
            return Err(closed());
        }
        Ok(Box::new(self.pool.picture(self.width, self.height)))
    }

    async fn encode(
        &self,
        picture: &dyn H264Picture,
        frame_index: u64,
        force_keyframe: bool,
    ) -> TrailResult<H264CompressionOutcome> {
        let picture: &dyn std::any::Any = picture;
        let picture = picture.downcast_ref::<MemoryPicture>().filter(|it| it.has_size(self.width, self.height));
        let Some(picture) = picture else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The H.264 encoder was handed a picture it did not make.",
            ));
        };
        let (answer, answered) = oneshot::channel();
        self.send(Job::Encode { pixels: picture.submit(), frame_index, force_keyframe, answer })?;
        // Only a thread that died leaves the frame unanswered.
        answered.await.unwrap_or_else(|_| Err(encoder_failure("The H.264 encoder stopped before a frame was encoded.")))
    }

    fn change_bit_rate(&self, average_bit_rate: u32) -> TrailResult<()> {
        if average_bit_rate == 0 {
            return Err(invalid_configuration());
        }
        self.send(Job::BitRate(average_bit_rate))
    }

    fn close(&self) {
        self.jobs.lock().unwrap_or_else(PoisonError::into_inner).take();
    }
}

fn closed() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The H.264 encoder is closed.")
}

pub(crate) fn encoder_failure(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message).retryable(true)
}

pub(crate) fn invalid_configuration() -> TrailError {
    TrailError::new(
        TrailErrorCode::InvalidArgument,
        "The H.264 frame rate, bit rate and key-frame interval must be positive.",
    )
}
