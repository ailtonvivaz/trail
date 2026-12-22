//! The binary frame of the screen stream (`TRS1`): a fixed 44-byte big-endian header and the
//! encoded payload.
//!
//! | Bytes | Field |
//! | --- | --- |
//! | 0..4 | magic `TRS1` |
//! | 4 | chunk kind: 1 configuration, 2 keyframe, 3 delta |
//! | 5 | codec: 1 H.264, 2 HEVC |
//! | 6 | format: 1 avcc, 2 Annex B |
//! | 7 | flags: 0x01 companion panel, 0x02 content rotation declared (quarter turns in bits 2-3) |
//! | 8..16 | epoch |
//! | 16..24 | sequence |
//! | 24..32 | capture time, monotonic nanoseconds |
//! | 32..36 | pixel width |
//! | 36..40 | pixel height |
//! | 40..44 | payload length |

use hyper::body::Bytes;
use trail_base::TrailError;
use trail_runtime::{ScreenGeometry, ScreenPixelSize, ScreenRect, ScreenStreamEpoch};
use trail_stream::{
    EncodedScreenChunk, ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamFormat, ScreenStreamLimits,
};

/// Why a frame could not be written or read.
#[derive(Debug, Clone, PartialEq)]
pub enum ScreenStreamWireCodecError {
    HeaderTooShort {
        actual_bytes: usize,
    },
    InvalidMagic,
    UnknownChunkKind(u8),
    UnknownCodec(u8),
    UnknownFormat(u8),
    UnsupportedFlags(u8),
    InvalidEpoch,
    InvalidSequence,
    InvalidGeometry {
        width: u32,
        height: u32,
    },
    EmptyPayload,
    PayloadTooLarge {
        declared_bytes: usize,
        maximum_bytes: usize,
    },
    LengthMismatch {
        declared_payload_bytes: usize,
        actual_frame_bytes: usize,
    },
    GeometryOutOfRange {
        width: f64,
        height: f64,
    },
    /// A decoded value the screen models refuse.
    Domain(TrailError),
}

impl std::fmt::Display for ScreenStreamWireCodecError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for ScreenStreamWireCodecError {}

impl From<TrailError> for ScreenStreamWireCodecError {
    fn from(error: TrailError) -> Self {
        Self::Domain(error)
    }
}

/// The header and the shared payload of one frame, so a writer can send both without first
/// copying them into one buffer.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct ScreenStreamWireSegments {
    pub header: Bytes,
    pub payload: Bytes,
}

impl ScreenStreamWireSegments {
    pub fn byte_count(&self) -> usize {
        self.header.len() + self.payload.len()
    }

    pub fn materialized(&self) -> Vec<u8> {
        let mut frame = Vec::with_capacity(self.byte_count());
        frame.extend_from_slice(&self.header);
        frame.extend_from_slice(&self.payload);
        frame
    }
}

/// A decoded frame with the flags that do not belong to the chunk itself.
#[derive(Debug, Clone, PartialEq)]
pub struct ScreenStreamTaggedChunk {
    pub chunk: EncodedScreenChunk,
    /// The chunk belongs to the companion panel's sequence.
    pub companion: bool,
    /// The interface's clockwise quarter turns on the panel, when the frame declares them.
    pub content_rotation: Option<i64>,
}

pub struct ScreenStreamWireCodec;

impl ScreenStreamWireCodec {
    pub const HEADER_LENGTH: usize = 44;

    const MAGIC: [u8; 4] = [0x54, 0x52, 0x53, 0x31];
    const NO_FLAGS: u8 = 0;
    /// The chunk belongs to the companion panel's sequence, not the lit panel's.
    pub const COMPANION_FLAG: u8 = 0x01;
    /// The chunk's epoch declares the interface's turn on the panel (the clockwise quarter turns
    /// in bits 2-3), so a client turns the picture with the frames that carry it instead of a
    /// geometry read that arrives before or after them.
    pub const CONTENT_ROTATION_FLAG: u8 = 0x02;
    pub const CONTENT_ROTATION_SHIFT: u8 = 2;
    pub const CONTENT_ROTATION_MASK: u8 = 0x0C;

    pub fn encode(chunk: &EncodedScreenChunk) -> Result<Vec<u8>, ScreenStreamWireCodecError> {
        Ok(Self::encode_segments(chunk, false, false)?.materialized())
    }

    pub fn encode_segments(
        chunk: &EncodedScreenChunk,
        companion: bool,
        declares_content_rotation: bool,
    ) -> Result<ScreenStreamWireSegments, ScreenStreamWireCodecError> {
        let (width, height) = Self::pixel_dimensions(&chunk.geometry)?;
        let payload_length =
            u32::try_from(chunk.payload.len()).map_err(|_| ScreenStreamWireCodecError::PayloadTooLarge {
                declared_bytes: chunk.payload.len(),
                maximum_bytes: ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES,
            })?;

        let mut header = Vec::with_capacity(Self::HEADER_LENGTH);
        header.extend_from_slice(&Self::MAGIC);
        header.push(Self::kind_code(chunk.kind));
        header.push(Self::codec_code(chunk.codec));
        header.push(Self::format_code(chunk.format));
        let mut flags = if companion { Self::COMPANION_FLAG } else { Self::NO_FLAGS };
        if declares_content_rotation && let Some(display) = &chunk.geometry.display {
            flags |= Self::CONTENT_ROTATION_FLAG
                | (((display.content_rotation & 0x03) as u8) << Self::CONTENT_ROTATION_SHIFT);
        }
        header.push(flags);
        header.extend_from_slice(&chunk.epoch.raw_value().to_be_bytes());
        header.extend_from_slice(&chunk.sequence.to_be_bytes());
        header.extend_from_slice(&chunk.captured_at_monotonic_nanoseconds.to_be_bytes());
        header.extend_from_slice(&width.to_be_bytes());
        header.extend_from_slice(&height.to_be_bytes());
        header.extend_from_slice(&payload_length.to_be_bytes());
        debug_assert_eq!(header.len(), Self::HEADER_LENGTH);
        Ok(ScreenStreamWireSegments { header: Bytes::from(header), payload: chunk.payload.clone() })
    }

    pub fn decode(frame: &[u8]) -> Result<EncodedScreenChunk, ScreenStreamWireCodecError> {
        Ok(Self::decode_tagged(frame)?.chunk)
    }

    pub fn decode_tagged(frame: &[u8]) -> Result<ScreenStreamTaggedChunk, ScreenStreamWireCodecError> {
        if frame.len() < Self::HEADER_LENGTH {
            return Err(ScreenStreamWireCodecError::HeaderTooShort { actual_bytes: frame.len() });
        }
        if frame[0..4] != Self::MAGIC {
            return Err(ScreenStreamWireCodecError::InvalidMagic);
        }

        let kind = Self::chunk_kind(frame[4])?;
        let codec = Self::codec(frame[5])?;
        let format = Self::format(frame[6])?;
        let flags = frame[7];
        let known_flags = Self::COMPANION_FLAG | Self::CONTENT_ROTATION_FLAG | Self::CONTENT_ROTATION_MASK;
        if flags & !known_flags != 0
            || (flags & Self::CONTENT_ROTATION_FLAG == 0 && flags & Self::CONTENT_ROTATION_MASK != 0)
        {
            return Err(ScreenStreamWireCodecError::UnsupportedFlags(flags));
        }
        let content_rotation = (flags & Self::CONTENT_ROTATION_FLAG != 0)
            .then(|| i64::from((flags & Self::CONTENT_ROTATION_MASK) >> Self::CONTENT_ROTATION_SHIFT));

        let epoch_value = read_u64(frame, 8);
        if epoch_value == 0 {
            return Err(ScreenStreamWireCodecError::InvalidEpoch);
        }
        let sequence = read_u64(frame, 16);
        if sequence == 0 {
            return Err(ScreenStreamWireCodecError::InvalidSequence);
        }
        let captured_at = read_u64(frame, 24);
        let width = read_u32(frame, 32);
        let height = read_u32(frame, 36);
        if width == 0 || height == 0 {
            return Err(ScreenStreamWireCodecError::InvalidGeometry { width, height });
        }

        let declared_payload_length = read_u32(frame, 40) as usize;
        if declared_payload_length == 0 {
            return Err(ScreenStreamWireCodecError::EmptyPayload);
        }
        if declared_payload_length > ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(ScreenStreamWireCodecError::PayloadTooLarge {
                declared_bytes: declared_payload_length,
                maximum_bytes: ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES,
            });
        }
        let expected_frame_length = Self::HEADER_LENGTH + declared_payload_length;
        if frame.len() != expected_frame_length {
            return Err(ScreenStreamWireCodecError::LengthMismatch {
                declared_payload_bytes: declared_payload_length,
                actual_frame_bytes: frame.len(),
            });
        }

        let pixel_size = ScreenPixelSize::new(i64::from(width), i64::from(height))?;
        let viewport = ScreenRect::new(0.0, 0.0, f64::from(width), f64::from(height))?;
        let geometry = ScreenGeometry::new(viewport, Some(pixel_size), 1.0, None, None, None)?;
        let payload = Bytes::copy_from_slice(&frame[Self::HEADER_LENGTH..expected_frame_length]);
        let chunk = EncodedScreenChunk::new(
            kind,
            codec,
            format,
            ScreenStreamEpoch::new(epoch_value)?,
            sequence,
            captured_at,
            geometry,
            payload,
        )?;
        Ok(ScreenStreamTaggedChunk { chunk, companion: flags & Self::COMPANION_FLAG != 0, content_rotation })
    }

    fn kind_code(kind: ScreenStreamChunkKind) -> u8 {
        match kind {
            ScreenStreamChunkKind::Configuration => 0x01,
            ScreenStreamChunkKind::Keyframe => 0x02,
            ScreenStreamChunkKind::Delta => 0x03,
        }
    }

    fn chunk_kind(code: u8) -> Result<ScreenStreamChunkKind, ScreenStreamWireCodecError> {
        match code {
            0x01 => Ok(ScreenStreamChunkKind::Configuration),
            0x02 => Ok(ScreenStreamChunkKind::Keyframe),
            0x03 => Ok(ScreenStreamChunkKind::Delta),
            other => Err(ScreenStreamWireCodecError::UnknownChunkKind(other)),
        }
    }

    fn codec_code(codec: ScreenStreamCodec) -> u8 {
        match codec {
            ScreenStreamCodec::H264 => 0x01,
            ScreenStreamCodec::Hevc => 0x02,
        }
    }

    fn codec(code: u8) -> Result<ScreenStreamCodec, ScreenStreamWireCodecError> {
        match code {
            0x01 => Ok(ScreenStreamCodec::H264),
            0x02 => Ok(ScreenStreamCodec::Hevc),
            other => Err(ScreenStreamWireCodecError::UnknownCodec(other)),
        }
    }

    fn format_code(format: ScreenStreamFormat) -> u8 {
        match format {
            ScreenStreamFormat::Avcc => 0x01,
            ScreenStreamFormat::AnnexB => 0x02,
        }
    }

    fn format(code: u8) -> Result<ScreenStreamFormat, ScreenStreamWireCodecError> {
        match code {
            0x01 => Ok(ScreenStreamFormat::Avcc),
            0x02 => Ok(ScreenStreamFormat::AnnexB),
            other => Err(ScreenStreamWireCodecError::UnknownFormat(other)),
        }
    }

    /// The pixel size of `geometry`, or its viewport times its scale when it has none.
    fn pixel_dimensions(geometry: &ScreenGeometry) -> Result<(u32, u32), ScreenStreamWireCodecError> {
        let (width, height) = match geometry.pixel_size {
            Some(size) => (size.width as f64, size.height as f64),
            None => (
                (geometry.viewport_in_screen_points.width * geometry.scale).round(),
                (geometry.viewport_in_screen_points.height * geometry.scale).round(),
            ),
        };
        let maximum = f64::from(u32::MAX);
        let in_range = |value: f64| value.is_finite() && (1.0..=maximum).contains(&value);
        if !in_range(width) || !in_range(height) {
            return Err(ScreenStreamWireCodecError::GeometryOutOfRange { width, height });
        }
        Ok((width as u32, height as u32))
    }
}

fn read_u64(frame: &[u8], offset: usize) -> u64 {
    frame[offset..offset + 8].iter().fold(0, |value, byte| (value << 8) | u64::from(*byte))
}

fn read_u32(frame: &[u8], offset: usize) -> u32 {
    frame[offset..offset + 4].iter().fold(0, |value, byte| (value << 8) | u32::from(*byte))
}
