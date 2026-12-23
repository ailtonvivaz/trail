//! Reads AVC (`avcC`) and HEVC (`hvcC`) decoder configuration records: the length of the NAL size
//! prefix and the picture's size, from the sequence parameter set. Also validates length-prefixed
//! access units.

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenPixelSize;
use trail_stream::ScreenStreamCodec;

/// What a segment needs to know of its decoder configuration. The record itself goes into the file
/// as it came.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncodedVideoFormat {
    pub nal_unit_header_length: usize,
    pub coded_size: ScreenPixelSize,
    /// The part of the coded picture that shows, anchored at its top left.
    pub visible_size: ScreenPixelSize,
}

impl EncodedVideoFormat {
    /// `visible_size` larger than the coded picture (or absent) is the coded size.
    pub fn read(
        codec: ScreenStreamCodec,
        configuration: &[u8],
        visible_size: Option<ScreenPixelSize>,
    ) -> TrailResult<Self> {
        let (nal_unit_header_length, sps) = match codec {
            ScreenStreamCodec::H264 => parse_avcc(configuration)?,
            ScreenStreamCodec::Hevc => parse_hvcc(configuration)?,
        };
        let dimensions = match codec {
            ScreenStreamCodec::H264 => sps.get(1..).and_then(|sps| h264_dimensions(&mut Bits::new(sps))),
            ScreenStreamCodec::Hevc => hevc_dimensions(sps),
        };
        let coded_size = dimensions
            .filter(|&(width, height)| width <= u64::from(u16::MAX) && height <= u64::from(u16::MAX))
            .and_then(|(width, height)| ScreenPixelSize::new(width as i64, height as i64).ok())
            .ok_or_else(|| {
                TrailError::new(
                    TrailErrorCode::HostTransportUnavailable,
                    "The video stream's decoder configuration was rejected.",
                )
                .detail("codec", codec.as_str())
            })?;
        let visible_size = visible_size
            .filter(|visible| visible.width <= coded_size.width && visible.height <= coded_size.height)
            .unwrap_or(coded_size);
        Ok(Self { nal_unit_header_length, coded_size, visible_size })
    }

    /// Whether `payload` is one or more non-empty NAL units, each behind its big-endian length.
    pub fn contains_only_bounded_nal_units(payload: &[u8], header_length: usize) -> bool {
        if payload.is_empty() || ![1, 2, 4].contains(&header_length) {
            return false;
        }
        let mut rest = payload;
        while !rest.is_empty() {
            let Some((header, body)) = rest.split_at_checked(header_length) else { return false };
            let length = header.iter().fold(0usize, |length, &byte| (length << 8) | usize::from(byte));
            match body.split_at_checked(length) {
                Some((_, next)) if length > 0 => rest = next,
                _ => return false,
            }
        }
        true
    }
}

/// How an H.264 stream says its colors were turned into luma and chroma.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct EncodedVideoColors {
    pub full_range: bool,
    /// The standard's `matrix_coefficients`; `None` when the stream does not say.
    pub matrix: Option<u8>,
}

/// An H.264 decoder configuration (`avcC`) as a decoder of plain NAL units takes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct H264DecoderParameters {
    pub nal_unit_header_length: usize,
    /// The sequence and picture parameter sets, each a NAL unit without its length.
    pub parameter_sets: Vec<Vec<u8>>,
    pub colors: EncodedVideoColors,
}

impl H264DecoderParameters {
    pub fn read(configuration: &[u8]) -> TrailResult<Self> {
        let (nal_unit_header_length, sps) = parse_avcc(configuration)?;
        let colors = h264_colors(sps).unwrap_or(EncodedVideoColors { full_range: false, matrix: None });
        let mut parameter_sets = Vec::new();
        let mut cursor = 6;
        for _ in 0..configuration[5] & 0b0001_1111 {
            parameter_sets.push(read_length_prefixed(configuration, &mut cursor)?.to_vec());
        }
        let count = configuration.get(cursor).copied().unwrap_or(0);
        cursor += 1;
        for _ in 0..count {
            parameter_sets.push(read_length_prefixed(configuration, &mut cursor)?.to_vec());
        }
        Ok(Self { nal_unit_header_length, parameter_sets, colors })
    }
}

/// `None` when the parameter set says nothing of its colors.
fn h264_colors(sps: &[u8]) -> Option<EncodedVideoColors> {
    let mut bits = Bits::new(sps.get(1..)?);
    h264_dimensions(&mut bits)?;
    if bits.bit()? == 0 {
        return None; // no video usability information
    }
    if bits.bit()? == 1 && bits.take(8)? == 255 {
        bits.skip(32)?; // sar_width, sar_height
    }
    if bits.bit()? == 1 {
        bits.skip(1)?; // overscan_appropriate_flag
    }
    if bits.bit()? == 0 {
        return None; // no video signal type
    }
    bits.skip(3)?; // video_format
    let full_range = bits.bit()? == 1;
    let matrix = if bits.bit()? == 1 {
        bits.skip(16)?; // color_primaries, transfer_characteristics
        u8::try_from(bits.take(8)?).ok().filter(|matrix| *matrix != 2) // 2: unspecified
    } else {
        None
    };
    Some(EncodedVideoColors { full_range, matrix })
}

fn invalid_configuration(message: &'static str) -> TrailError {
    TrailError::new(TrailErrorCode::ProtocolMismatch, message)
}

fn nal_header_length(byte: u8, unsupported: &'static str) -> TrailResult<usize> {
    let length = usize::from(byte & 0b0000_0011) + 1;
    if length == 3 { Err(invalid_configuration(unsupported)) } else { Ok(length) }
}

fn read_length_prefixed<'a>(bytes: &'a [u8], cursor: &mut usize) -> TrailResult<&'a [u8]> {
    let Some(&[high, low]) = bytes.get(*cursor..*cursor + 2) else {
        return Err(invalid_configuration("Decoder configuration parameter set is truncated."));
    };
    let length = usize::from(u16::from_be_bytes([high, low]));
    *cursor += 2;
    match bytes.get(*cursor..*cursor + length) {
        Some(set) if length > 0 => {
            *cursor += length;
            Ok(set)
        }
        _ => Err(invalid_configuration("Decoder configuration parameter set length is out of bounds.")),
    }
}

/// The NAL length size and the first sequence parameter set.
fn parse_avcc(bytes: &[u8]) -> TrailResult<(usize, &[u8])> {
    if bytes.len() < 7
        || bytes[0] != 1
        || bytes[4] & 0b1111_1100 != 0b1111_1100
        || bytes[5] & 0b1110_0000 != 0b1110_0000
    {
        return Err(invalid_configuration("Invalid H.264 avcC decoder configuration record."));
    }
    let header_length = nal_header_length(bytes[4], "Unsupported H.264 NAL length size.")?;
    let mut cursor = 6;
    let sps_count = bytes[5] & 0b0001_1111;
    let mut first = None;
    for _ in 0..sps_count {
        let set = read_length_prefixed(bytes, &mut cursor)?;
        if set.first().map(|byte| byte & 0x1f) != Some(7) {
            return Err(invalid_configuration("H.264 avcC record contains a non-SPS unit in the SPS list."));
        }
        first.get_or_insert(set);
    }
    let Some(sps) = first else { return Err(invalid_configuration("H.264 avcC record is missing SPS.")) };
    let Some(&pps_count) = bytes.get(cursor) else {
        return Err(invalid_configuration("H.264 avcC record is truncated before PPS."));
    };
    cursor += 1;
    if pps_count == 0 {
        return Err(invalid_configuration("H.264 avcC record is missing PPS."));
    }
    for _ in 0..pps_count {
        let set = read_length_prefixed(bytes, &mut cursor)?;
        if set.first().map(|byte| byte & 0x1f) != Some(8) {
            return Err(invalid_configuration("H.264 avcC record contains a non-PPS unit in the PPS list."));
        }
    }
    Ok((header_length, sps))
}

fn parse_hvcc(bytes: &[u8]) -> TrailResult<(usize, &[u8])> {
    const VPS: u8 = 32;
    const SPS: u8 = 33;
    const PPS: u8 = 34;
    if bytes.len() < 23 || bytes[0] != 1 {
        return Err(invalid_configuration("Invalid HEVC hvcC decoder configuration record."));
    }
    let header_length = nal_header_length(bytes[21], "Unsupported HEVC NAL length size.")?;
    let (mut has_vps, mut sps, mut has_pps) = (false, None, false);
    let mut cursor = 23;
    for _ in 0..bytes[22] {
        let Some(&[kind, high, low]) = bytes.get(cursor..cursor + 3) else {
            return Err(invalid_configuration("HEVC hvcC record is truncated in NAL array header."));
        };
        let kind = kind & 0b0011_1111;
        cursor += 3;
        for _ in 0..u16::from_be_bytes([high, low]) {
            let nal = read_length_prefixed(bytes, &mut cursor)?;
            if nal.len() < 2 {
                return Err(invalid_configuration("HEVC hvcC parameter set is truncated."));
            }
            if ![VPS, SPS, PPS].contains(&kind) {
                continue;
            }
            if (nal[0] >> 1) & 0b0011_1111 != kind {
                return Err(invalid_configuration("HEVC hvcC parameter set NAL type does not match its array."));
            }
            match kind {
                VPS => has_vps = true,
                SPS => {
                    sps.get_or_insert(nal);
                }
                _ => has_pps = true,
            }
        }
    }
    match sps {
        Some(sps) if has_vps && has_pps => Ok((header_length, sps)),
        _ => Err(invalid_configuration("HEVC hvcC record is missing VPS, SPS or PPS.")),
    }
}

/// Reads the bits of a parameter set, past its emulation prevention bytes. `None` past the end.
struct Bits {
    bytes: Vec<u8>,
    offset: usize,
}

impl Bits {
    fn new(escaped: &[u8]) -> Self {
        let mut bytes = Vec::with_capacity(escaped.len());
        let mut zeros = 0;
        for &byte in escaped {
            if zeros >= 2 && byte == 0x03 {
                zeros = 0;
                continue;
            }
            zeros = if byte == 0 { zeros + 1 } else { 0 };
            bytes.push(byte);
        }
        Self { bytes, offset: 0 }
    }

    fn bit(&mut self) -> Option<u64> {
        let byte = *self.bytes.get(self.offset / 8)?;
        let bit = (byte >> (7 - self.offset % 8)) & 1;
        self.offset += 1;
        Some(u64::from(bit))
    }

    fn take(&mut self, count: usize) -> Option<u64> {
        (0..count).try_fold(0u64, |value, _| Some((value << 1) | self.bit()?))
    }

    fn skip(&mut self, count: usize) -> Option<()> {
        self.offset += count;
        (self.offset <= self.bytes.len() * 8).then_some(())
    }

    /// Unsigned Exp-Golomb; values past 32 bits are malformed.
    fn ue(&mut self) -> Option<u64> {
        let mut zeros = 0;
        while self.bit()? == 0 {
            zeros += 1;
            if zeros > 32 {
                return None;
            }
        }
        Some((1u64 << zeros) - 1 + self.take(zeros)?)
    }

    fn se(&mut self) -> Option<i64> {
        let value = self.ue()?;
        let magnitude = value.div_ceil(2) as i64;
        Some(if value % 2 == 1 { magnitude } else { -magnitude })
    }
}

/// Leaves `bits` just past the picture's size.
fn h264_dimensions(bits: &mut Bits) -> Option<(u64, u64)> {
    let profile = bits.take(8)?;
    bits.skip(16)?; // constraint flags, level_idc
    bits.ue()?; // seq_parameter_set_id
    let mut chroma_format = 1;
    let mut separate_planes = false;
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
        chroma_format = bits.ue()?;
        if chroma_format == 3 {
            separate_planes = bits.bit()? == 1;
        }
        bits.ue()?; // bit_depth_luma_minus8
        bits.ue()?; // bit_depth_chroma_minus8
        bits.skip(1)?; // qpprime_y_zero_transform_bypass_flag
        if bits.bit()? == 1 {
            for list in 0..if chroma_format == 3 { 12 } else { 8 } {
                if bits.bit()? == 1 {
                    skip_scaling_list(bits, if list < 6 { 16 } else { 64 })?;
                }
            }
        }
    }
    bits.ue()?; // log2_max_frame_num_minus4
    match bits.ue()? {
        0 => {
            bits.ue()?;
        }
        1 => {
            bits.skip(1)?;
            bits.se()?;
            bits.se()?;
            for _ in 0..bits.ue()?.min(256) {
                bits.se()?;
            }
        }
        _ => {}
    }
    bits.ue()?; // max_num_ref_frames
    bits.skip(1)?; // gaps_in_frame_num_value_allowed_flag
    let width = (bits.ue()? + 1) * 16;
    let map_units = bits.ue()? + 1;
    let field_factor = 2 - bits.bit()?; // frame_mbs_only_flag
    if field_factor == 2 {
        bits.skip(1)?; // mb_adaptive_frame_field_flag
    }
    bits.skip(1)?; // direct_8x8_inference_flag
    let height = map_units * 16 * field_factor;
    if bits.bit()? == 0 {
        return Some((width, height));
    }
    let chroma_array = if separate_planes { 0 } else { chroma_format };
    let crop_x = if chroma_array == 1 || chroma_array == 2 { 2 } else { 1 };
    let crop_y = field_factor * if chroma_array == 1 { 2 } else { 1 };
    let (left, right, top, bottom) = (bits.ue()?, bits.ue()?, bits.ue()?, bits.ue()?);
    Some((width.checked_sub(crop_x * (left + right))?, height.checked_sub(crop_y * (top + bottom))?))
}

fn skip_scaling_list(bits: &mut Bits, size: usize) -> Option<()> {
    let (mut last, mut next) = (8i64, 8i64);
    for _ in 0..size {
        if next != 0 {
            next = (last + bits.se()?).rem_euclid(256);
        }
        if next != 0 {
            last = next;
        }
    }
    Some(())
}

fn hevc_dimensions(sps: &[u8]) -> Option<(u64, u64)> {
    let mut bits = Bits::new(sps.get(2..)?);
    bits.skip(4)?; // sps_video_parameter_set_id
    let sub_layers = bits.take(3)? as usize; // sps_max_sub_layers_minus1
    bits.skip(1)?; // sps_temporal_id_nesting_flag
    bits.skip(96)?; // general profile_tier_level
    let mut present = Vec::with_capacity(sub_layers);
    for _ in 0..sub_layers {
        present.push((bits.bit()? == 1, bits.bit()? == 1));
    }
    if sub_layers > 0 {
        bits.skip((8 - sub_layers) * 2)?;
    }
    for (profile, level) in present {
        if profile {
            bits.skip(88)?;
        }
        if level {
            bits.skip(8)?;
        }
    }
    bits.ue()?; // sps_seq_parameter_set_id
    let chroma_format = bits.ue()?;
    if chroma_format == 3 {
        bits.skip(1)?;
    }
    let (width, height) = (bits.ue()?, bits.ue()?);
    if bits.bit()? == 0 {
        return Some((width, height));
    }
    let sub_width = if chroma_format == 1 || chroma_format == 2 { 2 } else { 1 };
    let sub_height = if chroma_format == 1 { 2 } else { 1 };
    let (left, right, top, bottom) = (bits.ue()?, bits.ue()?, bits.ue()?, bits.ue()?);
    Some((width.checked_sub(sub_width * (left + right))?, height.checked_sub(sub_height * (top + bottom))?))
}
