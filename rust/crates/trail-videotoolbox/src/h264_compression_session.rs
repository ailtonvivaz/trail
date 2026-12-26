//! One VideoToolbox compression session: how it is configured, how a frame is answered and how it is
//! torn down.

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use async_trait::async_trait;
use tokio::sync::oneshot;
use trail_android_stream::{
    H264CompressionOutcome, H264Encoder, H264EncoderConfiguration, H264Picture, h264_picture_failure,
};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_logging::{Area, LogValue, Logger};

use crate::h264_avcc::read_sample;
use crate::native::{CompressionSession, FrameReport, PixelBuffer, PixelBufferPool, Property, PropertyValue};
use crate::pending_frames::{VideoToolboxCallbackContext, VideoToolboxPendingToken, closed_session};
use crate::session_selector::{H264RateControlMode, H264SessionSelector};

static LOG: Logger = Logger::new(Area::Media, "h264-encoding");

/// `kVTParameterErr`, for a size VideoToolbox cannot be asked about.
const PARAMETER_ERROR: i32 = -12_902;

struct State {
    session: CompressionSession,
    pool: Option<PixelBufferPool>,
    invalidated: bool,
}

pub(crate) struct VideoToolboxH264CompressionSession {
    width: usize,
    height: usize,
    target_frame_rate: i32,
    context: Arc<VideoToolboxCallbackContext>,
    /// Held across every call into the session, so they never overlap. The output callback does not
    /// take it.
    state: Mutex<State>,
}

impl VideoToolboxH264CompressionSession {
    pub(crate) fn new(width: i64, height: i64, configuration: &H264EncoderConfiguration) -> TrailResult<Self> {
        let target_frame_rate = i32::try_from(configuration.target_frame_rate).ok().filter(|rate| *rate > 0);
        let Some(target_frame_rate) = target_frame_rate
            .filter(|_| configuration.average_bit_rate > 0 && configuration.maximum_key_frame_interval > 0)
        else {
            return Err(invalid_configuration());
        };
        let size = |side: i64| i32::try_from(side).ok().filter(|side| *side > 0);
        let (Some(width), Some(height)) = (size(width), size(height)) else {
            return Err(creation_error(PARAMETER_ERROR));
        };
        let context = Arc::new(VideoToolboxCallbackContext::default());
        let session = H264SessionSelector::make(
            |mode| configured_session(width, height, configuration, mode, &context),
            |error| {
                LOG.debug(
                    "video_toolbox_low_latency_setup_failed_using_compatible",
                    &[("cause", LogValue::private(error))],
                );
            },
        )?;
        Ok(Self {
            width: width as usize,
            height: height as usize,
            target_frame_rate,
            context,
            state: Mutex::new(State { session, pool: None, invalidated: false }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update leaves the session usable or marked invalid.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn submit(
        &self,
        picture: &PixelBuffer,
        frame_index: u64,
        force_keyframe: bool,
    ) -> TrailResult<oneshot::Receiver<TrailResult<H264CompressionOutcome>>> {
        let (completion, answer) = oneshot::channel();
        let (token, status, dropped) = {
            let state = self.lock();
            if state.invalidated {
                return Err(closed_session());
            }
            let token = self.context.register(completion)?;
            let (status, dropped) = state.session.encode(
                picture,
                i64::try_from(frame_index).unwrap_or(i64::MAX),
                self.target_frame_rate,
                force_keyframe,
                token.raw_value(),
            );
            (token, status, dropped)
        };
        // A frame the callback already answered keeps that answer.
        if status != 0 {
            self.context.resolve(token, || Err(video_toolbox_error("VideoToolbox rejected an H.264 frame.", status)));
        } else if dropped {
            self.context.resolve(token, || Ok(H264CompressionOutcome::Dropped));
        }
        Ok(answer)
    }

    fn invalidate(&self) {
        let flush_status = {
            let mut state = self.lock();
            if state.invalidated {
                return;
            }
            state.invalidated = true;
            state.pool = None;
            let flush_status = state.session.complete_frames();
            if flush_status != 0 {
                LOG.debug(
                    "video_toolbox_flush_before_invalidation_failed",
                    &[("osStatus", LogValue::public(flush_status))],
                );
            }
            state.session.invalidate();
            flush_status
        };
        let pending_error = if flush_status == 0 {
            TrailError::new(
                TrailErrorCode::Cancelled,
                "The VideoToolbox compression session closed before a frame completed.",
            )
        } else {
            video_toolbox_error("VideoToolbox could not flush a pending H.264 frame before closing.", flush_status)
        };
        let failed = self.context.fail_all(&pending_error);
        if failed > 0 {
            LOG.debug("video_toolbox_invalidation_failed_pending_frames", &[("count", LogValue::public(failed))]);
        }
    }
}

impl Drop for VideoToolboxH264CompressionSession {
    fn drop(&mut self) {
        self.invalidate();
    }
}

#[async_trait]
impl H264Encoder for VideoToolboxH264CompressionSession {
    fn make_picture(&self) -> TrailResult<Box<dyn H264Picture>> {
        let mut state = self.lock();
        if state.invalidated {
            return Err(closed_session());
        }
        if state.pool.is_none() {
            let pool = PixelBufferPool::new(self.width, self.height)
                .map_err(|status| h264_picture_failure("pixel_buffer_pool_failed", status))?;
            state.pool = Some(pool);
        }
        let Some(pool) = &state.pool else { return Err(h264_picture_failure("pixel_buffer_pool_failed", 0)) };
        let buffer = pool.buffer().map_err(|status| h264_picture_failure("pixel_buffer_failed", status))?;
        Ok(Box::new(buffer))
    }

    async fn encode(
        &self,
        picture: &dyn H264Picture,
        frame_index: u64,
        force_keyframe: bool,
    ) -> TrailResult<H264CompressionOutcome> {
        let picture: &dyn std::any::Any = picture;
        let Some(picture) = picture.downcast_ref::<PixelBuffer>() else {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "The VideoToolbox H.264 encoder was handed a picture it did not make.",
            ));
        };
        let answer = self.submit(picture, frame_index, force_keyframe)?;
        // Only a context dropped with the frame pending leaves it unanswered.
        answer.await.unwrap_or_else(|_| Err(closed_session()))
    }

    fn change_bit_rate(&self, average_bit_rate: u32) -> TrailResult<()> {
        if average_bit_rate == 0 {
            return Err(invalid_configuration());
        }
        let state = self.lock();
        if state.invalidated {
            return Err(closed_session());
        }
        set(&state.session, Property::AverageBitRate, PropertyValue::Number(average_bit_rate.into()))
    }

    fn close(&self) {
        self.invalidate();
    }
}

fn configured_session(
    width: i32,
    height: i32,
    configuration: &H264EncoderConfiguration,
    mode: H264RateControlMode,
    context: &Arc<VideoToolboxCallbackContext>,
) -> TrailResult<CompressionSession> {
    let context = context.clone();
    let session = CompressionSession::create(
        width,
        height,
        mode == H264RateControlMode::LowLatency,
        Box::new(move |report| answer(&context, report)),
    )
    .map_err(creation_error)?;
    // A session that cannot be configured is invalidated by its drop.
    configure(&session, configuration, mode)?;
    Ok(session)
}

fn configure(
    session: &CompressionSession,
    configuration: &H264EncoderConfiguration,
    mode: H264RateControlMode,
) -> TrailResult<()> {
    use PropertyValue::{Bool, Number};

    set(session, Property::RealTime, Bool(true))?;
    set(session, Property::AllowFrameReordering, Bool(false))?;
    // Low-latency rate control picks the low-delay DPB itself. Apple Silicon rejects AllowOpenGOP
    // and PrioritizeEncodingSpeedOverQuality with it, and ReferenceBufferCount turns the 60 Hz path
    // into an all-intra, drop-heavy stream, so none is layered on it.
    if mode == H264RateControlMode::Compatible {
        set(session, Property::AllowOpenGop, Bool(false))?;
        set(session, Property::PrioritizeEncodingSpeedOverQuality, Bool(true))?;
    }
    set(session, Property::MaximizePowerEfficiency, Bool(false))?;
    set(session, Property::ProfileLevel, PropertyValue::Profile(mode))?;
    set(session, Property::ExpectedFrameRate, Number(configuration.target_frame_rate.into()))?;
    set(session, Property::AverageBitRate, Number(configuration.average_bit_rate.into()))?;
    set(session, Property::MaxKeyFrameInterval, Number(configuration.maximum_key_frame_interval.into()))?;
    let status = session.prepare_to_encode_frames();
    if status != 0 {
        return Err(video_toolbox_error("VideoToolbox could not prepare the H.264 encoder.", status));
    }
    Ok(())
}

fn set(session: &CompressionSession, property: Property, value: PropertyValue) -> TrailResult<()> {
    let status = session.set(property, value);
    if status != 0 {
        return Err(video_toolbox_error("VideoToolbox rejected an H.264 encoder property.", status));
    }
    Ok(())
}

/// Runs on VideoToolbox's thread: reads the sample and hands it over without blocking.
fn answer(context: &VideoToolboxCallbackContext, report: FrameReport<'_>) {
    let Some(token) = VideoToolboxPendingToken::from_raw(report.token) else {
        LOG.debug("video_toolbox_callback_without_pending_frame_token", &[]);
        return;
    };
    let resolved = context.resolve(token, || {
        if report.status != 0 {
            return Err(video_toolbox_error("VideoToolbox failed while encoding an H.264 frame.", report.status));
        }
        if report.dropped {
            return Ok(H264CompressionOutcome::Dropped);
        }
        match &report.sample {
            Some(sample) => read_sample(sample).map(H264CompressionOutcome::Encoded),
            None => Err(TrailError::new(
                TrailErrorCode::HostTransportUnavailable,
                "VideoToolbox completed an H.264 frame without a sample buffer.",
            )
            .retryable(true)),
        }
    });
    if !resolved {
        LOG.debug("video_toolbox_late_callback_ignored", &[("token", LogValue::private(token.raw_value()))]);
    }
}

fn invalid_configuration() -> TrailError {
    TrailError::new(
        TrailErrorCode::InvalidArgument,
        "The H.264 frame rate, bit rate and key-frame interval must be positive.",
    )
}

fn creation_error(status: i32) -> TrailError {
    status_error(
        TrailErrorCode::CapabilityUnavailable,
        "A VideoToolbox H.264 compression session could not be created.",
        status,
    )
}

pub(crate) fn video_toolbox_error(message: &str, status: i32) -> TrailError {
    status_error(TrailErrorCode::HostTransportUnavailable, message, status)
}

fn status_error(code: TrailErrorCode, message: &str, status: i32) -> TrailError {
    TrailError::new(code, message)
        .retryable(code == TrailErrorCode::HostTransportUnavailable)
        .detail("osStatus", status.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::native::profile_level;

    #[test]
    fn low_latency_uses_the_high_profile_and_the_fallback_the_main_one() {
        assert_eq!(profile_level(H264RateControlMode::LowLatency).to_string(), "H264_High_AutoLevel");
        assert_eq!(profile_level(H264RateControlMode::Compatible).to_string(), "H264_Main_AutoLevel");
    }
}
