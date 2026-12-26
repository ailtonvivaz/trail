//! Converts the bounded H.264 Annex-B payloads emitted by scrcpy into the AVCC representation
//! consumed by Trail's screen-stream transport. This is framing conversion only; NAL bytes are
//! never decoded or re-encoded.

use std::ops::Range;

use bytes::{BufMut, Bytes, BytesMut};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamLimits};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidH264AnnexBConversionError {
    EmptyPayload,
    MissingStartCode,
    EmptyNalUnit,
    InvalidNalHeader(u8),
    TruncatedNalUnit { unit_type: u8 },
    UnexpectedConfigurationNalUnit { unit_type: u8 },
    MissingSequenceParameterSet,
    MissingPictureParameterSet,
    MissingPicture,
    TooManySequenceParameterSets(usize),
    TooManyPictureParameterSets(usize),
    ParameterSetTooLarge(usize),
    MalformedSequenceParameterSet,
    OutputTooLarge { attempted: usize, limit: usize },
}

impl std::fmt::Display for AndroidH264AnnexBConversionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for AndroidH264AnnexBConversionError {}

use AndroidH264AnnexBConversionError as Error;

struct NalUnit {
    range: Range<usize>,
    unit_type: u8,
}

struct HighProfileFields {
    chroma_format: u8,
    bit_depth_luma_minus_eight: u8,
    bit_depth_chroma_minus_eight: u8,
}

const IDR: u8 = 5;
const SPS: u8 = 7;
const PPS: u8 = 8;
const DELIMITER: u8 = 9;
const FILLER: u8 = 12;

const PROFILES_WITH_CONFIGURATION_EXTENSION: [u8; 14] =
    [44, 83, 86, 100, 110, 118, 122, 128, 134, 135, 138, 139, 144, 244];

/// One encoded picture, ready for a decoder.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidH264AccessUnit {
    pub is_keyframe: bool,
    /// The `avcC` record of the parameter sets that came with the picture.
    pub decoder_configuration: Option<Bytes>,
    /// The picture alone, in AVCC framing.
    pub payload: Bytes,
}

#[derive(Debug, Clone, Copy)]
pub struct AndroidH264AnnexBConverter {
    maximum_output_bytes: usize,
}

impl Default for AndroidH264AnnexBConverter {
    fn default() -> Self {
        Self::new(ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES)
    }
}

impl AndroidH264AnnexBConverter {
    /// `maximum_output_bytes` must be positive; a zero bound would refuse every payload.
    pub fn new(maximum_output_bytes: usize) -> Self {
        Self { maximum_output_bytes }
    }

    /// The AVCC form is built in one buffer: the start codes become lengths, so the bytes are
    /// written once.
    pub fn convert(&self, kind: ScreenStreamChunkKind, payload: &[u8]) -> Result<Bytes, Error> {
        let units = self.parse_nal_units(payload)?;
        match kind {
            ScreenStreamChunkKind::Configuration => self.make_decoder_configuration(&units, payload),
            ScreenStreamChunkKind::Keyframe | ScreenStreamChunkKind::Delta => self.make_access_unit(&units, payload),
        }
    }

    /// Splits what an encoder wrote for one picture: its parameter sets go to the decoder's
    /// configuration, and delimiters and filler, which AVCC does without, are left out.
    pub fn convert_access_unit(&self, payload: &[u8]) -> Result<AndroidH264AccessUnit, Error> {
        let mut units = self.parse_nal_units(payload)?;
        units.retain(|unit| unit.unit_type != DELIMITER && unit.unit_type != FILLER);
        let (sets, picture): (Vec<_>, Vec<_>) =
            units.into_iter().partition(|unit| unit.unit_type == SPS || unit.unit_type == PPS);
        if picture.is_empty() {
            return Err(Error::MissingPicture);
        }
        let decoder_configuration =
            if sets.is_empty() { None } else { Some(self.make_decoder_configuration(&sets, payload)?) };
        Ok(AndroidH264AccessUnit {
            is_keyframe: picture.iter().any(|unit| unit.unit_type == IDR),
            decoder_configuration,
            payload: self.make_access_unit(&picture, payload)?,
        })
    }

    fn parse_nal_units(&self, payload: &[u8]) -> Result<Vec<NalUnit>, Error> {
        if payload.is_empty() {
            return Err(Error::EmptyPayload);
        }
        if payload.len() > self.maximum_output_bytes {
            return Err(Error::OutputTooLarge { attempted: payload.len(), limit: self.maximum_output_bytes });
        }
        let first_length = start_code_length(payload, 0).ok_or(Error::MissingStartCode)?;
        let mut units = Vec::new();
        let mut unit_start = first_length;
        loop {
            let next = (unit_start..payload.len()).find_map(|at| start_code_length(payload, at).map(|len| (at, len)));
            let mut unit_end = next.map_or(payload.len(), |(at, _)| at);
            while unit_end > unit_start && payload[unit_end - 1] == 0 {
                unit_end -= 1;
            }
            if unit_end <= unit_start {
                return Err(Error::EmptyNalUnit);
            }
            let header = payload[unit_start];
            let unit_type = header & 0x1F;
            if header & 0x80 != 0 || unit_type == 0 {
                return Err(Error::InvalidNalHeader(header));
            }
            units.push(NalUnit { range: unit_start..unit_end, unit_type });
            let Some((at, length)) = next else { return Ok(units) };
            unit_start = at + length;
            if unit_start >= payload.len() {
                return Err(Error::EmptyNalUnit);
            }
        }
    }

    fn make_access_unit(&self, units: &[NalUnit], payload: &[u8]) -> Result<Bytes, Error> {
        let mut output_size = 0;
        for unit in units {
            if unit.range.len() < 2 {
                return Err(Error::TruncatedNalUnit { unit_type: unit.unit_type });
            }
            output_size = self.checked_output_size(output_size, 4 + unit.range.len())?;
        }
        let mut result = BytesMut::with_capacity(output_size);
        for unit in units {
            result.put_u32(unit.range.len() as u32);
            result.put_slice(&payload[unit.range.clone()]);
        }
        Ok(result.freeze())
    }

    fn make_decoder_configuration(&self, units: &[NalUnit], payload: &[u8]) -> Result<Bytes, Error> {
        if let Some(unit) = units.iter().find(|u| u.unit_type != 7 && u.unit_type != 8) {
            return Err(Error::UnexpectedConfigurationNalUnit { unit_type: unit.unit_type });
        }
        let sequence_sets: Vec<&NalUnit> = units.iter().filter(|u| u.unit_type == 7).collect();
        let picture_sets: Vec<&NalUnit> = units.iter().filter(|u| u.unit_type == 8).collect();
        let Some(first_sps) = sequence_sets.first().copied() else {
            return Err(Error::MissingSequenceParameterSet);
        };
        if picture_sets.is_empty() {
            return Err(Error::MissingPictureParameterSet);
        }
        if sequence_sets.len() > 31 {
            return Err(Error::TooManySequenceParameterSets(sequence_sets.len()));
        }
        if picture_sets.len() > usize::from(u8::MAX) {
            return Err(Error::TooManyPictureParameterSets(picture_sets.len()));
        }
        if first_sps.range.len() < 5 {
            return Err(Error::TruncatedNalUnit { unit_type: first_sps.unit_type });
        }
        for unit in sequence_sets.iter().chain(&picture_sets) {
            let minimum = if unit.unit_type == 7 { 5 } else { 2 };
            if unit.range.len() < minimum {
                return Err(Error::TruncatedNalUnit { unit_type: unit.unit_type });
            }
            if unit.range.len() > usize::from(u16::MAX) {
                return Err(Error::ParameterSetTooLarge(unit.range.len()));
            }
        }

        let sps = &payload[first_sps.range.clone()];
        let (profile, compatibility, level) = (sps[1], sps[2], sps[3]);
        let high = self.high_profile_fields(profile, sps)?;

        let mut output_size = 7;
        for unit in sequence_sets.iter().chain(&picture_sets) {
            output_size = self.checked_output_size(output_size, 2 + unit.range.len())?;
        }
        if high.is_some() {
            output_size = self.checked_output_size(output_size, 4)?;
        }

        let mut result = BytesMut::with_capacity(output_size);
        result.put_u8(1); // configurationVersion
        result.put_u8(profile);
        result.put_u8(compatibility);
        result.put_u8(level);
        result.put_u8(0xFF); // reserved + lengthSizeMinusOne = 3 (four-byte NAL lengths)
        result.put_u8(0xE0 | sequence_sets.len() as u8);
        for unit in &sequence_sets {
            result.put_u16(unit.range.len() as u16);
            result.put_slice(&payload[unit.range.clone()]);
        }
        result.put_u8(picture_sets.len() as u8);
        for unit in &picture_sets {
            result.put_u16(unit.range.len() as u16);
            result.put_slice(&payload[unit.range.clone()]);
        }
        if let Some(fields) = high {
            result.put_u8(0xFC | fields.chroma_format);
            result.put_u8(0xF8 | fields.bit_depth_luma_minus_eight);
            result.put_u8(0xF8 | fields.bit_depth_chroma_minus_eight);
            result.put_u8(0); // numOfSequenceParameterSetExt
        }
        Ok(result.freeze())
    }

    fn high_profile_fields(&self, profile: u8, sps: &[u8]) -> Result<Option<HighProfileFields>, Error> {
        let rbsp = make_rbsp(&sps[1..])?;
        let mut reader = BitReader { bytes: &rbsp, bit_offset: 0 };
        reader.read_bits(8)?; // profile_idc
        reader.read_bits(8)?; // constraint flags and reserved bits
        reader.read_bits(8)?; // level_idc
        reader.read_unsigned_exp_golomb()?; // seq_parameter_set_id
        if !PROFILES_WITH_CONFIGURATION_EXTENSION.contains(&profile) {
            return Ok(None);
        }
        let chroma_format = reader.read_unsigned_exp_golomb()?;
        if chroma_format > 3 {
            return Err(Error::MalformedSequenceParameterSet);
        }
        if chroma_format == 3 {
            reader.read_bit()?;
        }
        let luma = reader.read_unsigned_exp_golomb()?;
        let chroma = reader.read_unsigned_exp_golomb()?;
        if luma > 4 || chroma > 4 {
            return Err(Error::MalformedSequenceParameterSet);
        }
        Ok(Some(HighProfileFields {
            chroma_format: chroma_format as u8,
            bit_depth_luma_minus_eight: luma as u8,
            bit_depth_chroma_minus_eight: chroma as u8,
        }))
    }

    fn checked_output_size(&self, current: usize, adding: usize) -> Result<usize, Error> {
        match current.checked_add(adding) {
            Some(attempted) if attempted <= self.maximum_output_bytes => Ok(attempted),
            attempted => Err(Error::OutputTooLarge {
                attempted: attempted.unwrap_or(usize::MAX),
                limit: self.maximum_output_bytes,
            }),
        }
    }
}

fn start_code_length(bytes: &[u8], offset: usize) -> Option<usize> {
    if offset + 2 >= bytes.len() || bytes[offset] != 0 || bytes[offset + 1] != 0 {
        return None;
    }
    if offset + 3 < bytes.len() && bytes[offset + 2] == 0 && bytes[offset + 3] == 1 {
        return Some(4);
    }
    (bytes[offset + 2] == 1).then_some(3)
}

/// The escaped SPS payload without its NAL header → its RBSP.
pub(crate) fn make_rbsp(escaped: &[u8]) -> Result<Vec<u8>, Error> {
    let mut result = Vec::with_capacity(escaped.len());
    let mut zero_count = 0;
    let mut index = 0;
    while index < escaped.len() {
        let byte = escaped[index];
        if zero_count >= 2 && byte == 0x03 {
            if index + 1 >= escaped.len() || escaped[index + 1] > 0x03 {
                return Err(Error::MalformedSequenceParameterSet);
            }
            // H.264 7.4.1: the emulation prevention byte ends the zero run, so `00 00 03 00 03`
            // is the RBSP `00 00 00 03`, not `00 00 00`.
            zero_count = 0;
            index += 1;
            continue;
        }
        result.push(byte);
        zero_count = if byte == 0 { zero_count + 1 } else { 0 };
        index += 1;
    }
    Ok(result)
}

struct BitReader<'a> {
    bytes: &'a [u8],
    bit_offset: usize,
}

impl BitReader<'_> {
    fn read_bit(&mut self) -> Result<u8, Error> {
        if self.bit_offset >= self.bytes.len() * 8 {
            return Err(Error::MalformedSequenceParameterSet);
        }
        let byte = self.bytes[self.bit_offset / 8];
        let shift = 7 - (self.bit_offset % 8);
        self.bit_offset += 1;
        Ok((byte >> shift) & 1)
    }

    fn read_bits(&mut self, count: usize) -> Result<u64, Error> {
        if count > 64 {
            return Err(Error::MalformedSequenceParameterSet);
        }
        let mut value = 0;
        for _ in 0..count {
            value = (value << 1) | u64::from(self.read_bit()?);
        }
        Ok(value)
    }

    fn read_unsigned_exp_golomb(&mut self) -> Result<u64, Error> {
        let mut leading_zeros = 0;
        while self.read_bit()? == 0 {
            leading_zeros += 1;
            if leading_zeros >= 64 {
                return Err(Error::MalformedSequenceParameterSet);
            }
        }
        if leading_zeros == 0 {
            return Ok(0);
        }
        let suffix = self.read_bits(leading_zeros)?;
        Ok(((1u64 << leading_zeros) - 1) + suffix)
    }
}
