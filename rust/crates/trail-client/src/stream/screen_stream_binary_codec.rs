//! The encoded media models and the strict codec for the version-one `TRS1` binary envelope.
//!
//! Numeric values are deliberately centralized here: public stream models do not expose wire
//! ordinals, and future protocol versions cannot silently change the v1 mapping.

use bytes::{BufMut as _, Bytes, BytesMut};

use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

pub struct ScreenStreamBinaryLimits;

impl ScreenStreamBinaryLimits {
    pub const HEADER_BYTES: usize = 44;
    pub const MAXIMUM_PAYLOAD_BYTES: usize = 8 * 1_024 * 1_024;
    /// The largest valid TRS1 message: the fixed header plus the largest payload.
    pub const MAXIMUM_MESSAGE_BYTES: usize = Self::HEADER_BYTES + Self::MAXIMUM_PAYLOAD_BYTES;
}

macro_rules! closed_enum {
    ($(#[$meta:meta])* $name:ident { $($case:ident = $raw:literal),+ }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        pub enum $name {
            $($case),+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$case),+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$case => $raw),+
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|case| case.as_str() == raw)
            }
        }
    };
}

closed_enum!(ScreenStreamCodec { H264 = "h264", Hevc = "hevc" });
closed_enum!(ScreenStreamFormat { Avcc = "avcc", AnnexB = "annexb" });
closed_enum!(ScreenStreamChunkKind { Configuration = "configuration", Keyframe = "keyframe", Delta = "delta" });

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
#[non_exhaustive]
pub struct ScreenStreamEpoch {
    pub raw_value: u64,
}

impl ScreenStreamEpoch {
    pub fn new(raw_value: u64) -> TrailClientResult<Self> {
        if raw_value == 0 {
            return Err(invalid_argument("A screen stream epoch must be positive."));
        }
        Ok(Self { raw_value })
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct ScreenStreamGeometry {
    pub width: u32,
    pub height: u32,
    /// Clockwise quarter turns the interface is drawn at on the panel for this epoch's frames;
    /// `None` when the daemon does not declare it. It travels with the frames, so a client turns
    /// the picture exactly when the frames drawn at the new turn arrive.
    pub content_rotation: Option<u8>,
}

impl ScreenStreamGeometry {
    pub fn new(width: u32, height: u32, content_rotation: Option<u8>) -> TrailClientResult<Self> {
        if width == 0 || height == 0 {
            return Err(invalid_argument("Screen stream dimensions must be positive 32-bit values."));
        }
        if content_rotation.is_some_and(|turns| turns > 3) {
            return Err(invalid_argument("Screen stream content rotation must be 0 to 3 quarter turns."));
        }
        Ok(Self { width, height, content_rotation })
    }
}

/// One bounded, encoded frame/configuration unit from the screen stream wire.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct EncodedScreenChunk {
    pub kind: ScreenStreamChunkKind,
    pub codec: ScreenStreamCodec,
    pub format: ScreenStreamFormat,
    pub epoch: ScreenStreamEpoch,
    pub sequence: u64,
    pub captured_at_monotonic_nanoseconds: u64,
    pub geometry: ScreenStreamGeometry,
    pub payload: Bytes,
}

impl EncodedScreenChunk {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        kind: ScreenStreamChunkKind,
        codec: ScreenStreamCodec,
        format: ScreenStreamFormat,
        epoch: ScreenStreamEpoch,
        sequence: u64,
        captured_at_monotonic_nanoseconds: u64,
        geometry: ScreenStreamGeometry,
        payload: impl Into<Bytes>,
    ) -> TrailClientResult<Self> {
        let payload = payload.into();
        if sequence == 0 {
            return Err(invalid_argument("A screen stream sequence must be positive."));
        }
        if payload.is_empty() || payload.len() > ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(invalid_argument("A screen stream payload must be non-empty and bounded.")
                .detail("maximumBytes", ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES.to_string()));
        }
        Ok(Self { kind, codec, format, epoch, sequence, captured_at_monotonic_nanoseconds, geometry, payload })
    }
}

const MAGIC: u32 = 0x5452_5331; // "TRS1"
const SUPPORTED_FLAGS: u8 = 0;
const COMPANION_FLAG: u8 = 0x01;
/// Flag 2 declares the epoch's content rotation, in bits 2-3.
const CONTENT_ROTATION_FLAG: u8 = 0x02;
const CONTENT_ROTATION_SHIFT: u8 = 2;
const CONTENT_ROTATION_MASK: u8 = 0x0C;

pub struct ScreenStreamBinaryCodec;

impl ScreenStreamBinaryCodec {
    pub fn encode(chunk: &EncodedScreenChunk) -> TrailClientResult<Bytes> {
        let unrepresentable = || invalid_argument("The screen stream chunk cannot be represented by TRS1.");
        let geometry = chunk.geometry;
        if chunk.epoch.raw_value == 0
            || chunk.sequence == 0
            || chunk.format != ScreenStreamFormat::Avcc
            || geometry.width == 0
            || geometry.height == 0
            || chunk.payload.is_empty()
            || chunk.payload.len() > ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES
        {
            return Err(unrepresentable());
        }
        let payload_length = u32::try_from(chunk.payload.len()).map_err(|_| unrepresentable())?;

        let mut encoded = BytesMut::with_capacity(ScreenStreamBinaryLimits::HEADER_BYTES + chunk.payload.len());
        encoded.put_u32(MAGIC);
        encoded.put_u8(kind_byte(chunk.kind));
        encoded.put_u8(codec_byte(chunk.codec));
        encoded.put_u8(format_byte(chunk.format)?);
        let mut flags = SUPPORTED_FLAGS;
        if let Some(turns) = geometry.content_rotation {
            flags |= CONTENT_ROTATION_FLAG | (turns << CONTENT_ROTATION_SHIFT);
        }
        encoded.put_u8(flags);
        encoded.put_u64(chunk.epoch.raw_value);
        encoded.put_u64(chunk.sequence);
        encoded.put_u64(chunk.captured_at_monotonic_nanoseconds);
        encoded.put_u32(geometry.width);
        encoded.put_u32(geometry.height);
        encoded.put_u32(payload_length);
        encoded.put_slice(&chunk.payload);
        Ok(encoded.freeze())
    }

    pub fn decode(encoded: Bytes) -> TrailClientResult<EncodedScreenChunk> {
        let (chunk, companion) = Self::decode_tagged(encoded)?;
        if companion {
            return Err(protocol_mismatch("The TRS1 message uses unsupported flags."));
        }
        Ok(chunk)
    }

    /// The chunk and whether flag 1 marks it as the companion panel's sequence. The payload shares
    /// the message's storage.
    pub fn decode_tagged(encoded: Bytes) -> TrailClientResult<(EncodedScreenChunk, bool)> {
        let Some((header, _)) = encoded.split_first_chunk::<{ ScreenStreamBinaryLimits::HEADER_BYTES }>() else {
            return Err(protocol_mismatch("The TRS1 message is shorter than its fixed header."));
        };
        let magic = big_endian_u32(header, 0);
        let (kind, codec, format, flags) = (header[4], header[5], header[6], header[7]);
        let epoch = big_endian_u64(header, 8);
        let sequence = big_endian_u64(header, 16);
        let captured_at = big_endian_u64(header, 24);
        let width = big_endian_u32(header, 32);
        let height = big_endian_u32(header, 36);
        let declared_length = big_endian_u32(header, 40);

        if magic != MAGIC {
            return Err(protocol_mismatch("The screen stream binary magic is not TRS1."));
        }
        let known_flags = COMPANION_FLAG | CONTENT_ROTATION_FLAG | CONTENT_ROTATION_MASK;
        if flags & !known_flags != 0 || (flags & CONTENT_ROTATION_FLAG == 0 && flags & CONTENT_ROTATION_MASK != 0) {
            return Err(protocol_mismatch("The TRS1 message uses unsupported flags."));
        }
        let content_rotation =
            (flags & CONTENT_ROTATION_FLAG != 0).then_some((flags & CONTENT_ROTATION_MASK) >> CONTENT_ROTATION_SHIFT);
        if epoch == 0 {
            return Err(protocol_mismatch("The TRS1 epoch must be positive."));
        }
        if sequence == 0 {
            return Err(protocol_mismatch("The TRS1 sequence must be positive."));
        }
        if width == 0 || height == 0 {
            return Err(protocol_mismatch("The TRS1 dimensions must be positive."));
        }
        let payload_length = usize::try_from(declared_length).unwrap_or(usize::MAX);
        if payload_length == 0 || payload_length > ScreenStreamBinaryLimits::MAXIMUM_PAYLOAD_BYTES {
            return Err(protocol_mismatch("The TRS1 payload length is empty or exceeds its bound."));
        }
        if encoded.len() != ScreenStreamBinaryLimits::HEADER_BYTES + payload_length {
            return Err(protocol_mismatch("The TRS1 payload length does not match the message size."));
        }

        let kind = decode_kind(kind)?;
        let codec = decode_codec(codec)?;
        let format = decode_format(format)?;
        let invalid_values = |_| protocol_mismatch("The TRS1 message contains an invalid epoch or geometry.");
        let epoch = ScreenStreamEpoch::new(epoch).map_err(invalid_values)?;
        let geometry = ScreenStreamGeometry::new(width, height, content_rotation).map_err(invalid_values)?;

        let payload = encoded.slice(ScreenStreamBinaryLimits::HEADER_BYTES..);
        let chunk = EncodedScreenChunk::new(kind, codec, format, epoch, sequence, captured_at, geometry, payload)
            .map_err(|_| protocol_mismatch("The TRS1 message cannot be represented as a stream chunk."))?;
        Ok((chunk, flags & COMPANION_FLAG != 0))
    }
}

fn big_endian_u32(header: &[u8; ScreenStreamBinaryLimits::HEADER_BYTES], offset: usize) -> u32 {
    header[offset..offset + 4].iter().fold(0, |value, byte| (value << 8) | u32::from(*byte))
}

fn big_endian_u64(header: &[u8; ScreenStreamBinaryLimits::HEADER_BYTES], offset: usize) -> u64 {
    header[offset..offset + 8].iter().fold(0, |value, byte| (value << 8) | u64::from(*byte))
}

fn kind_byte(kind: ScreenStreamChunkKind) -> u8 {
    match kind {
        ScreenStreamChunkKind::Configuration => 1,
        ScreenStreamChunkKind::Keyframe => 2,
        ScreenStreamChunkKind::Delta => 3,
    }
}

fn codec_byte(codec: ScreenStreamCodec) -> u8 {
    match codec {
        ScreenStreamCodec::H264 => 1,
        ScreenStreamCodec::Hevc => 2,
    }
}

fn format_byte(format: ScreenStreamFormat) -> TrailClientResult<u8> {
    match format {
        ScreenStreamFormat::Avcc => Ok(1),
        ScreenStreamFormat::AnnexB => Err(invalid_argument("TRS1 v1 only supports length-prefixed (AVCC) framing.")),
    }
}

fn decode_kind(byte: u8) -> TrailClientResult<ScreenStreamChunkKind> {
    match byte {
        1 => Ok(ScreenStreamChunkKind::Configuration),
        2 => Ok(ScreenStreamChunkKind::Keyframe),
        3 => Ok(ScreenStreamChunkKind::Delta),
        _ => Err(protocol_mismatch("The TRS1 chunk kind is unknown.")),
    }
}

fn decode_codec(byte: u8) -> TrailClientResult<ScreenStreamCodec> {
    match byte {
        1 => Ok(ScreenStreamCodec::H264),
        2 => Ok(ScreenStreamCodec::Hevc),
        _ => Err(protocol_mismatch("The TRS1 codec is unknown.")),
    }
}

fn decode_format(byte: u8) -> TrailClientResult<ScreenStreamFormat> {
    if byte != 1 {
        return Err(protocol_mismatch("TRS1 v1 only supports H.264 in AVCC format."));
    }
    Ok(ScreenStreamFormat::Avcc)
}

fn protocol_mismatch(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, message)
}

fn invalid_argument(message: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
}
