//! H.264 for files: one picture in, one out, on the caller's thread. The processor does both, so a
//! file comes out the same on every computer.

use std::sync::Arc;

use bytes::Bytes;
use openh264::decoder::{Decoder, DecoderConfig};
use openh264::formats::YUVSource;
use openh264::OpenH264API;
use trail_android_stream::{AndroidH264AnnexBConverter, H264EncoderConfiguration};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_screen_recording::{EncodedVideoColors, H264DecoderParameters};

use crate::open_h264::OpenH264Engine;
use crate::picture::PicturePool;
use crate::worker::{Engine, encoder_failure};

const START_CODE: [u8; 4] = [0, 0, 0, 1];
/// The clock the encoder shares its bits on.
const RATE: u32 = 60;

/// An encoded picture as an MP4 file keeps it.
pub struct EncodedPicture {
    pub is_keyframe: bool,
    /// The `avcC` record, with every key frame.
    pub configuration: Option<Bytes>,
    pub payload: Bytes,
}

pub struct H264FileEncoder {
    engine: OpenH264Engine,
    converter: AndroidH264AnnexBConverter,
    pool: Arc<PicturePool>,
    size: (usize, usize),
    encoded: Vec<u8>,
}

impl H264FileEncoder {
    /// Both sides are even.
    pub fn open(size: (usize, usize), average_bit_rate: usize) -> TrailResult<Self> {
        let configuration = H264EncoderConfiguration {
            target_frame_rate: RATE,
            average_bit_rate: u32::try_from(average_bit_rate).unwrap_or(u32::MAX).max(1),
            maximum_key_frame_interval: RATE * 4,
        };
        Ok(Self {
            engine: OpenH264Engine::open(&configuration)?,
            converter: AndroidH264AnnexBConverter::default(),
            pool: Arc::default(),
            size,
            encoded: Vec::new(),
        })
    }

    /// Encodes RGBA pixels, rows top-down and back to back; opacity is not looked at.
    pub fn encode(&mut self, rgba: &[u8], at_nanoseconds: u64) -> TrailResult<EncodedPicture> {
        let picture = self.pool.filled(self.size.0, self.size.1, |bgra| {
            for (target, source) in bgra.chunks_exact_mut(4).zip(rgba.chunks_exact(4)) {
                target.copy_from_slice(&[source[2], source[1], source[0], source[3]]);
            }
        });
        let index = u64::try_from(u128::from(at_nanoseconds) * u128::from(RATE) / 1_000_000_000).unwrap_or(u64::MAX);
        self.encoded.clear();
        self.engine.encode(&picture, index, false, &mut self.encoded)?;
        let unit = self.converter.convert_access_unit(&self.encoded).map_err(|error| {
            encoder_failure("The H.264 encoder answered an access unit Trail cannot read.")
                .detail("reason", error.to_string())
        })?;
        Ok(EncodedPicture {
            is_keyframe: unit.is_keyframe,
            configuration: unit.decoder_configuration,
            payload: unit.payload,
        })
    }
}

/// A decoded picture: RGBA, opaque, rows top-down and back to back.
pub struct DecodedPicture {
    pub width: usize,
    pub height: usize,
    pub rgba: Vec<u8>,
}

pub struct H264FileDecoder {
    decoder: Decoder,
    parameters: H264DecoderParameters,
    started: bool,
    unit: Vec<u8>,
}

fn undecodable(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "A recorded picture could not be decoded.")
        .detail("cause", cause.to_string())
}

impl H264FileDecoder {
    /// `configuration` is the file's `avcC` record.
    pub fn open(configuration: &[u8]) -> TrailResult<Self> {
        let parameters = H264DecoderParameters::read(configuration)?;
        let decoder =
            Decoder::with_api_config(OpenH264API::from_source(), DecoderConfig::new()).map_err(undecodable)?;
        Ok(Self { decoder, parameters, started: false, unit: Vec::new() })
    }

    /// Decodes the next access unit. Every one has to be decoded, in order; only one that is
    /// `wanted` is turned into colors. `None` too when the decoder has no picture for it.
    pub fn decode(&mut self, payload: &[u8], wanted: bool) -> TrailResult<Option<DecodedPicture>> {
        self.unit.clear();
        if !std::mem::replace(&mut self.started, true) {
            for set in &self.parameters.parameter_sets {
                self.unit.extend(START_CODE);
                self.unit.extend(set);
            }
        }
        let mut rest = payload;
        while !rest.is_empty() {
            let (header, body) = rest
                .split_at_checked(self.parameters.nal_unit_header_length)
                .ok_or_else(|| undecodable("a unit ends early"))?;
            let length = header.iter().fold(0usize, |length, &byte| (length << 8) | usize::from(byte));
            let (unit, next) = body.split_at_checked(length).ok_or_else(|| undecodable("a unit ends early"))?;
            self.unit.extend(START_CODE);
            self.unit.extend(unit);
            rest = next;
        }
        let Some(picture) = self.decoder.decode(&self.unit).map_err(undecodable)? else { return Ok(None) };
        if !wanted {
            return Ok(None);
        }
        let (width, height) = picture.dimensions();
        let weights = Weights::of(self.parameters.colors, width * height);
        let mut rgba = vec![255; width * height * 4];
        let strides = picture.strides();
        let (luma, cb, cr) = (picture.y(), picture.u(), picture.v());
        for (y, row) in rgba.chunks_exact_mut(width * 4).enumerate() {
            let luma = &luma[y * strides.0..][..width];
            let cb = &cb[y / 2 * strides.1..][..width.div_ceil(2)];
            let cr = &cr[y / 2 * strides.2..][..width.div_ceil(2)];
            for (x, pixel) in row.chunks_exact_mut(4).enumerate() {
                pixel[..3].copy_from_slice(&weights.color(luma[x], cb[x / 2], cr[x / 2]));
            }
        }
        Ok(Some(DecodedPicture { width, height, rgba }))
    }
}

/// How luma and chroma become colors, in 16-bit fixed point.
struct Weights {
    black: i32,
    luma: i32,
    red_cr: i32,
    green_cb: i32,
    green_cr: i32,
    blue_cb: i32,
}

impl Weights {
    /// A stream that does not say its matrix has the one Android gives its size: BT.601 up to
    /// standard definition, BT.709 above.
    fn of(colors: EncodedVideoColors, pixels: usize) -> Self {
        let (red, blue) = match colors.matrix {
            Some(1) => (0.2126, 0.0722),
            Some(9 | 10) => (0.2627, 0.0593),
            Some(_) => (0.299, 0.114),
            None if pixels > 720 * 576 => (0.2126, 0.0722),
            None => (0.299, 0.114),
        };
        let green = 1.0 - red - blue;
        let (black, luma, chroma) =
            if colors.full_range { (0, 1.0, 1.0) } else { (16, 255.0 / 219.0, 255.0 / 224.0) };
        let fixed = |weight: f64| (weight * 65_536.0).round() as i32;
        Self {
            black,
            luma: fixed(luma),
            red_cr: fixed(2.0 * (1.0 - red) * chroma),
            green_cb: fixed(-2.0 * blue * (1.0 - blue) / green * chroma),
            green_cr: fixed(-2.0 * red * (1.0 - red) / green * chroma),
            blue_cb: fixed(2.0 * (1.0 - blue) * chroma),
        }
    }

    fn color(&self, luma: u8, cb: u8, cr: u8) -> [u8; 3] {
        let luma = (i32::from(luma) - self.black) * self.luma + (1 << 15);
        let (cb, cr) = (i32::from(cb) - 128, i32::from(cr) - 128);
        let byte = |value: i32| (value >> 16).clamp(0, 255) as u8;
        [
            byte(luma + self.red_cr * cr),
            byte(luma + self.green_cb * cb + self.green_cr * cr),
            byte(luma + self.blue_cb * cb),
        ]
    }
}
