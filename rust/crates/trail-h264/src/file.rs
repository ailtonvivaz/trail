//! H.264 for files: one picture in, one out, on the caller's thread. The processor does both, so a
//! file comes out the same on every computer.

use bytes::Bytes;
use openh264::OpenH264API;
use openh264::decoder::{DecodedYUV, Decoder, DecoderConfig, Flush};
use openh264::formats::YUVSource;
use trail_android_stream::{AndroidH264AnnexBConverter, H264EncoderConfiguration};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_screen_recording::{EncodedVideoColors, H264DecoderParameters};

use crate::file_picture::FilePicture;
use crate::open_h264::OpenH264Engine;
use crate::scroll_search;
use crate::worker::encoder_failure;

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
    size: (usize, usize),
    encoded: Vec<u8>,
    pictures: usize,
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
            size,
            encoded: Vec::new(),
            pictures: 0,
        })
    }

    /// Encodes a picture of the file's size, and may leave marks nobody sees in it.
    pub fn encode(&mut self, picture: &mut FilePicture, at_nanoseconds: u64) -> TrailResult<EncodedPicture> {
        let (width, height) = self.size;
        if (picture.width, picture.height) != self.size {
            return Err(encoder_failure("A picture of the file has another size."));
        }
        scroll_search::shorten(&mut picture.planes[..width * height], width, height, self.pictures);
        self.pictures += 1;
        let index = u64::try_from(u128::from(at_nanoseconds) * u128::from(RATE) / 1_000_000_000).unwrap_or(u64::MAX);
        self.encoded.clear();
        self.engine.encode_planes(&picture.planes, self.size, index, false, &mut self.encoded)?;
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

/// Decodes a file's access units, given in order. A picture may come out some units after its own,
/// so pictures are counted as they come out: the first is 0.
pub struct H264FileDecoder {
    decoder: Decoder,
    parameters: H264DecoderParameters,
    started: bool,
    unit: Vec<u8>,
    pictures: u64,
    halved: bool,
}

fn undecodable(cause: impl std::fmt::Display) -> TrailError {
    TrailError::new(TrailErrorCode::Internal, "A recorded picture could not be decoded.")
        .detail("cause", cause.to_string())
}

impl H264FileDecoder {
    /// `configuration` is the file's `avcC` record.
    pub fn open(configuration: &[u8]) -> TrailResult<Self> {
        let parameters = H264DecoderParameters::read(configuration)?;
        let decoder = Decoder::with_api_config(
            OpenH264API::from_source(),
            DecoderConfig::new().flush_after_decode(Flush::NoFlush),
        )
        .map_err(undecodable)?;
        Ok(Self { decoder, parameters, started: false, unit: Vec::new(), pictures: 0, halved: false })
    }

    /// Pictures come out at half their size: for one that is going to be drawn smaller still, most of
    /// the work is in the pixels that go away.
    #[must_use]
    pub fn halved(mut self, halved: bool) -> Self {
        self.halved = halved;
        self
    }

    /// How many pictures came out.
    pub fn pictures(&self) -> u64 {
        self.pictures
    }

    /// Decodes the next access unit. Only the picture `wanted` is turned into colors and returned,
    /// when it is the one that comes out.
    pub fn decode(&mut self, payload: &[u8], wanted: u64) -> TrailResult<Option<DecodedPicture>> {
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
        self.pictures += 1;
        Ok((self.pictures == wanted + 1).then(|| colored(&picture, self.parameters.colors, self.halved)))
    }

    /// After the last access unit, brings out the pictures the decoder still holds. Returns the one
    /// `wanted`, when it is one of them.
    pub fn finish(&mut self, wanted: u64) -> TrailResult<Option<DecodedPicture>> {
        let mut found = None;
        for picture in self.decoder.flush_remaining().map_err(undecodable)? {
            self.pictures += 1;
            if self.pictures == wanted + 1 {
                found = Some(colored(&picture, self.parameters.colors, self.halved));
            }
        }
        Ok(found)
    }

    /// After the last access unit, every picture the decoder still holds, in order.
    pub fn remaining(&mut self) -> TrailResult<Vec<DecodedPicture>> {
        let (colors, halved) = (self.parameters.colors, self.halved);
        let held = self.decoder.flush_remaining().map_err(undecodable)?;
        let held: Vec<DecodedPicture> = held.iter().map(|picture| colored(picture, colors, halved)).collect();
        self.pictures += held.len() as u64;
        Ok(held)
    }
}

fn colored(picture: &DecodedYUV<'_>, colors: EncodedVideoColors, halved: bool) -> DecodedPicture {
    if halved && picture.dimensions().0 >= 2 && picture.dimensions().1 >= 2 {
        return colored_by_half(picture, colors);
    }
    let (width, height) = picture.dimensions();
    let weights = Weights::of(colors, width * height);
    let mut rgba = vec![255; width * height * 4];
    let strides = picture.strides();
    let (luma, cb, cr) = (picture.y(), picture.u(), picture.v());
    // Two rows share their chroma, and so do two pixels of each.
    let chroma_width = width.div_ceil(2);
    let (mut wide_cb, mut wide_cr) = (vec![0; chroma_width * 2], vec![0; chroma_width * 2]);
    for (pair, rows) in rgba.chunks_mut(width * 4 * 2).enumerate() {
        widened(&cb[pair * strides.1..][..chroma_width], &mut wide_cb);
        widened(&cr[pair * strides.2..][..chroma_width], &mut wide_cr);
        for (row, pixels) in rows.chunks_exact_mut(width * 4).enumerate() {
            let luma = &luma[(pair * 2 + row) * strides.0..][..width];
            for (((pixel, &luma), &cb), &cr) in pixels.chunks_exact_mut(4).zip(luma).zip(&wide_cb).zip(&wide_cr) {
                let [red, green, blue] = weights.color(luma, cb, cr);
                pixel.copy_from_slice(&[red, green, blue, 255]);
            }
        }
    }
    DecodedPicture { width, height, rgba }
}

fn widened(from: &[u8], to: &mut [u8]) {
    for (pair, &value) in to.chunks_exact_mut(2).zip(from) {
        pair.copy_from_slice(&[value, value]);
    }
}

/// One pixel for every two by two: the average of their luma with the chroma they share.
fn colored_by_half(picture: &DecodedYUV<'_>, colors: EncodedVideoColors) -> DecodedPicture {
    let (whole_width, whole_height) = picture.dimensions();
    let weights = Weights::of(colors, whole_width * whole_height);
    let (width, height) = (whole_width / 2, whole_height / 2);
    let mut rgba = vec![255; width * height * 4];
    let strides = picture.strides();
    let (luma, cb, cr) = (picture.y(), picture.u(), picture.v());
    for (y, row) in rgba.chunks_exact_mut(width * 4).enumerate() {
        let upper = luma[2 * y * strides.0..][..2 * width].chunks_exact(2);
        let lower = luma[(2 * y + 1) * strides.0..][..2 * width].chunks_exact(2);
        let chroma = cb[y * strides.1..][..width].iter().zip(&cr[y * strides.2..][..width]);
        for (((pixel, upper), lower), (&cb, &cr)) in row.chunks_exact_mut(4).zip(upper).zip(lower).zip(chroma) {
            let sum: u16 = upper.iter().chain(lower).map(|&luma| u16::from(luma)).sum();
            pixel[..3].copy_from_slice(&weights.color(((sum + 2) / 4) as u8, cb, cr));
        }
    }
    DecodedPicture { width, height, rgba }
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
        let (black, luma, chroma) = if colors.full_range { (0, 1.0, 1.0) } else { (16, 255.0 / 219.0, 255.0 / 224.0) };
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

    /// Nothing here overflows. Saying so lets a build that checks for it do several pixels at once
    /// too.
    fn color(&self, luma: u8, cb: u8, cr: u8) -> [u8; 3] {
        let luma = i32::from(luma).wrapping_sub(self.black).wrapping_mul(self.luma).wrapping_add(1 << 15);
        let (cb, cr) = (i32::from(cb) - 128, i32::from(cr) - 128);
        let byte = |value: i32| (value >> 16).clamp(0, 255) as u8;
        let (red, blue) = (self.red_cr.wrapping_mul(cr), self.blue_cb.wrapping_mul(cb));
        let green = self.green_cb.wrapping_mul(cb).wrapping_add(self.green_cr.wrapping_mul(cr));
        [byte(luma.wrapping_add(red)), byte(luma.wrapping_add(green)), byte(luma.wrapping_add(blue))]
    }
}

#[cfg(test)]
mod tests {
    use openh264::encoder::{Encoder, EncoderConfig, Profile, VuiConfig};
    use openh264::formats::{RgbSliceU8, YUVBuffer};

    use super::*;

    const SIZE: (usize, usize) = (64, 48);

    fn color(index: u64) -> [u8; 3] {
        [[200, 40, 40], [40, 180, 60], [50, 60, 210], [230, 230, 230], [20, 20, 20]][index as usize % 5]
    }

    fn filled([red, green, blue]: [u8; 3]) -> FilePicture {
        let mut picture = FilePicture::new(SIZE.0, SIZE.1);
        picture.paint(&[red, green, blue, 255].repeat(SIZE.0 * SIZE.1), 0..SIZE.0, 0..SIZE.1);
        picture
    }

    fn assert_color(picture: &DecodedPicture, index: u64) {
        assert_eq!((picture.width, picture.height), SIZE);
        let center = (24 * 64 + 32) * 4;
        for (seen, drawn) in picture.rgba[center..center + 3].iter().zip(color(index)) {
            assert!(seen.abs_diff(drawn) <= 6, "picture {index}: {seen} for {drawn}");
        }
    }

    /// Every picture, each asked for by its place, whenever the decoder lets it out.
    fn assert_all_decode(configuration: &[u8], units: &[Bytes]) {
        let mut decoder = H264FileDecoder::open(configuration).unwrap();
        for unit in units {
            let next = decoder.pictures();
            if let Some(picture) = decoder.decode(unit, next).unwrap() {
                assert_color(&picture, next);
            }
        }
        let last = units.len() as u64 - 1;
        if decoder.pictures() <= last {
            assert_color(&decoder.finish(last).unwrap().unwrap(), last);
        }
        assert_eq!(decoder.pictures(), units.len() as u64);
    }

    #[test]
    fn pictures_written_to_a_file_come_back_in_their_colors() {
        let mut encoder = H264FileEncoder::open(SIZE, 2_000_000).unwrap();
        let (mut configuration, mut units) = (None, Vec::new());
        for index in 0..12 {
            let picture = encoder.encode(&mut filled(color(index)), index * 100_000_000).unwrap();
            assert!(picture.is_keyframe || index > 0);
            configuration = configuration.or(picture.configuration);
            units.push(picture.payload);
        }
        assert_all_decode(&configuration.unwrap(), &units);
    }

    #[test]
    fn a_halved_picture_keeps_its_colors() {
        let written = H264FileEncoder::open(SIZE, 2_000_000).unwrap().encode(&mut filled(color(1)), 0).unwrap();
        let mut decoder = H264FileDecoder::open(&written.configuration.unwrap()).unwrap().halved(true);
        let early = decoder.decode(&written.payload, 0).unwrap();
        let picture = early.or_else(|| decoder.finish(0).unwrap()).unwrap();
        assert_eq!((picture.width, picture.height), (SIZE.0 / 2, SIZE.1 / 2));
        for (seen, drawn) in picture.rgba[..3].iter().zip(color(1)) {
            assert!(seen.abs_diff(drawn) <= 6, "{seen} for {drawn}");
        }
    }

    #[test]
    fn a_profile_whose_pictures_come_out_late_decodes_whole() {
        let settings = EncoderConfig::new().profile(Profile::High).skip_frames(false).vui(VuiConfig::bt709());
        let mut encoder = Encoder::with_api_config(OpenH264API::from_source(), settings).unwrap();
        let converter = AndroidH264AnnexBConverter::default();
        let (mut configuration, mut units) = (None, Vec::new());
        for index in 0..12 {
            let pixels = color(index).repeat(SIZE.0 * SIZE.1);
            // This library's own conversion has other colors: gray is the same in every one.
            let gray: Vec<u8> = pixels.chunks_exact(3).flat_map(|pixel| [pixel[0]; 3]).collect();
            let source = YUVBuffer::from_rgb8_source(RgbSliceU8::new(&gray, SIZE));
            let unit = converter.convert_access_unit(&encoder.encode(&source).unwrap().to_vec()).unwrap();
            configuration = configuration.or(unit.decoder_configuration);
            units.push(unit.payload);
        }
        let mut decoder = H264FileDecoder::open(&configuration.unwrap()).unwrap();
        for unit in &units {
            decoder.decode(unit, u64::MAX - 1).unwrap();
        }
        assert!(decoder.pictures() < 12, "this stream does not come out late");
        let held = decoder.remaining().unwrap();
        assert!(held.last().unwrap().rgba[0].abs_diff(color(11)[0]) <= 6);
        assert_eq!(decoder.pictures(), 12);
    }
}
