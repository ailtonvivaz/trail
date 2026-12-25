//! Cisco's OpenH264, on the processor.

use std::ffi::c_int;

use openh264::encoder::{
    BitRate, Complexity, Encoder, EncoderConfig, FrameRate, IntraFramePeriod, RateControlMode, UsageType, VuiConfig,
};
use openh264::formats::YUVSlices;
use openh264::{OpenH264API, Timestamp};
use trail_android_stream::H264EncoderConfiguration;
use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::color::{Chroma, Planes, convert};
use crate::picture::Pixels;
use crate::worker::{Engine, encoder_failure};

pub(crate) struct OpenH264Engine {
    configuration: H264EncoderConfiguration,
    encoder: Encoder,
    /// The library reads its configuration with the first frame; a change before it is a new
    /// encoder.
    started: bool,
    /// The memory of the three planes of a frame, one after the other.
    planes: Vec<u8>,
}

impl OpenH264Engine {
    pub(crate) fn open(configuration: &H264EncoderConfiguration) -> TrailResult<Self> {
        let encoder = encoder(configuration)?;
        Ok(Self { configuration: *configuration, encoder, started: false, planes: Vec::new() })
    }
}

fn encoder(configuration: &H264EncoderConfiguration) -> TrailResult<Encoder> {
    let settings = EncoderConfig::new()
        .bitrate(BitRate::from_bps(configuration.average_bit_rate))
        .max_frame_rate(FrameRate::from_hz(configuration.target_frame_rate as f32))
        .intra_frame_period(IntraFramePeriod::from_num_frames(configuration.maximum_key_frame_interval))
        .rate_control_mode(RateControlMode::Bitrate)
        // The Emulator sends a frame only when the screen changes: a skipped last one would leave
        // the mirror behind until the next change.
        .skip_frames(false)
        .usage_type(UsageType::ScreenContentRealTime)
        // Neither exists for screen content.
        .adaptive_quantization(false)
        .background_detection(false)
        .complexity(Complexity::Low)
        // One slice per frame is encoded by one thread; the others would only wait.
        .num_threads(1)
        .vui(VuiConfig::bt709());
    Encoder::with_api_config(OpenH264API::from_source(), settings).map_err(|error| {
        TrailError::new(TrailErrorCode::CapabilityUnavailable, "The OpenH264 encoder could not be created.")
            .detail("cause", error.to_string())
    })
}

impl OpenH264Engine {
    /// Encodes a picture in 4:2:0, its three planes one after the other.
    pub(crate) fn encode_planes(
        &mut self,
        planes: &[u8],
        (width, height): (usize, usize),
        frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> TrailResult<()> {
        let (luma, chroma) = planes.split_at(width * height);
        let (cb, cr) = chroma.split_at(width * height / 4);
        let source = YUVSlices::new((luma, cb, cr), (width, height), (width, width / 2, width / 2));

        // The first frame is an IDR picture by itself.
        if force_keyframe && self.started {
            self.encoder.force_intra_frame();
        }
        let milliseconds = frame_index.saturating_mul(1_000) / u64::from(self.configuration.target_frame_rate);
        let encoded =
            self.encoder.encode_at(&source, Timestamp::from_millis(milliseconds.min(i64::MAX as u64))).map_err(
                |error| encoder_failure("OpenH264 failed to encode a frame.").detail("cause", error.to_string()),
            )?;
        encoded.write_vec(output);
        self.started = true;
        Ok(())
    }
}

impl Engine for OpenH264Engine {
    fn encode(
        &mut self,
        pixels: &Pixels,
        frame_index: u64,
        force_keyframe: bool,
        output: &mut Vec<u8>,
    ) -> TrailResult<()> {
        let picture = pixels.even_part();
        let (width, height) = (picture.width, picture.height);
        let (luma_size, chroma_size) = (width * height, width * height / 4);
        let mut all = std::mem::take(&mut self.planes);
        all.resize(luma_size + chroma_size * 2, 0);
        let (luma, chroma) = all.split_at_mut(luma_size);
        let (cb, cr) = chroma.split_at_mut(chroma_size);
        let chroma = Chroma::Planar { cb, cr, stride: width / 2 };
        convert(picture, &mut Planes { luma, luma_stride: width, chroma, width, height });
        let encoded = self.encode_planes(&all, (width, height), frame_index, force_keyframe, output);
        self.planes = all;
        encoded
    }

    fn change_bit_rate(&mut self, average_bit_rate: u32) -> TrailResult<()> {
        let raised = average_bit_rate > self.configuration.average_bit_rate;
        self.configuration.average_bit_rate = average_bit_rate;
        if !self.started {
            self.encoder = encoder(&self.configuration)?;
            return Ok(());
        }
        let limit = openh264_sys2::ENCODER_OPTION_MAX_BITRATE;
        let target = openh264_sys2::ENCODER_OPTION_BITRATE;
        // The target never passes the limit, not even between the two calls.
        for option in if raised { [limit, target] } else { [target, limit] } {
            let status = set_bit_rate(&mut self.encoder, option, average_bit_rate);
            if status != 0 {
                return Err(encoder_failure("OpenH264 rejected a bit rate.").detail("status", status.to_string()));
            }
        }
        Ok(())
    }
}

#[allow(unsafe_code)]
fn set_bit_rate(encoder: &mut Encoder, option: openh264_sys2::ENCODER_OPTION, bits_per_second: u32) -> c_int {
    let mut information = openh264_sys2::SBitrateInfo {
        iLayer: openh264_sys2::SPATIAL_LAYER_ALL,
        iBitrate: c_int::try_from(bits_per_second).unwrap_or(c_int::MAX),
    };
    // SAFETY: both options take a pointer to an `SBitrateInfo`, read during the call. The encoder is
    // initialized: the caller encoded a frame with it.
    unsafe { encoder.raw_api().set_option(option, (&raw mut information).cast()) }
}
