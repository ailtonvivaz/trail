//! Pure incremental parser for the pinned scrcpy video socket.
//!
//! Partial units remain buffered, complete units are split off the buffer as shared value events
//! (no copy of a payload), and both announced payload size and retained bytes are independently
//! bounded before allocation can grow.

use bytes::{Buf, Bytes, BytesMut};
use trail_stream::{ScreenStreamChunkKind, ScreenStreamCodec};

use super::android_scrcpy_protocol::{
    AndroidScrcpyParserEvent, AndroidScrcpyParserLimits, AndroidScrcpyProtocol, AndroidScrcpyProtocolError,
    AndroidScrcpySessionGeometry, AndroidScrcpyStreamMetadata, AndroidScrcpyVideoPacket,
};

enum Stage {
    DeviceName,
    Codec { device_name: String },
    Packets,
}

struct PendingPacket {
    kind: ScreenStreamChunkKind,
    presentation_timestamp: u64,
    payload_size: usize,
}

pub struct AndroidScrcpyParser {
    limits: AndroidScrcpyParserLimits,
    stage: Stage,
    storage: BytesMut,
    pending_packet: Option<PendingPacket>,
}

impl AndroidScrcpyParser {
    pub fn new(limits: AndroidScrcpyParserLimits) -> Result<Self, AndroidScrcpyProtocolError> {
        if limits.maximum_payload_bytes == 0
            || limits.maximum_buffered_bytes < limits.maximum_payload_bytes
            || limits.maximum_buffered_bytes
                < AndroidScrcpyProtocol::DEVICE_NAME_LENGTH + AndroidScrcpyProtocol::CODEC_IDENTIFIER_LENGTH
        {
            return Err(AndroidScrcpyProtocolError::InvalidLimits);
        }
        Ok(Self {
            limits,
            stage: Stage::DeviceName,
            storage: BytesMut::with_capacity(limits.maximum_buffered_bytes.min(64 * 1_024)),
            pending_packet: None,
        })
    }

    pub fn buffered_byte_count(&self) -> usize {
        self.storage.len()
    }

    pub fn feed(&mut self, bytes: &[u8]) -> Result<Vec<AndroidScrcpyParserEvent>, AndroidScrcpyProtocolError> {
        if bytes.is_empty() {
            return Ok(Vec::new());
        }
        let attempted = self.buffered_byte_count() + bytes.len();
        if attempted > self.limits.maximum_buffered_bytes {
            return Err(AndroidScrcpyProtocolError::BufferLimitExceeded {
                limit: self.limits.maximum_buffered_bytes,
                attempted,
            });
        }
        self.storage.extend_from_slice(bytes);

        let mut events = Vec::new();
        loop {
            match &self.stage {
                Stage::DeviceName => {
                    let Some(raw_name) = self.consume(AndroidScrcpyProtocol::DEVICE_NAME_LENGTH) else {
                        return Ok(events);
                    };
                    let name_bytes = raw_name.split(|&byte| byte == 0).next().unwrap_or_default();
                    let device_name = match std::str::from_utf8(name_bytes) {
                        Ok(name) if !name.is_empty() => name.to_owned(),
                        _ => return Err(AndroidScrcpyProtocolError::InvalidDeviceName),
                    };
                    self.stage = Stage::Codec { device_name };
                }
                Stage::Codec { device_name } => {
                    let device_name = device_name.clone();
                    let Some(raw) = self.consume(AndroidScrcpyProtocol::CODEC_IDENTIFIER_LENGTH) else {
                        return Ok(events);
                    };
                    let codec = if raw.is_ascii() { String::from_utf8_lossy(&raw).into_owned() } else { String::new() };
                    if codec != AndroidScrcpyProtocol::H264_CODEC_IDENTIFIER {
                        return Err(AndroidScrcpyProtocolError::UnsupportedCodec(codec));
                    }
                    events.push(AndroidScrcpyParserEvent::Metadata(AndroidScrcpyStreamMetadata {
                        device_name,
                        codec: ScreenStreamCodec::H264,
                    }));
                    self.stage = Stage::Packets;
                }
                Stage::Packets => {
                    if let Some(pending) = &self.pending_packet {
                        let (kind, presentation_timestamp, size) =
                            (pending.kind, pending.presentation_timestamp, pending.payload_size);
                        let Some(payload) = self.consume(size) else {
                            return Ok(events);
                        };
                        events.push(AndroidScrcpyParserEvent::Video(AndroidScrcpyVideoPacket {
                            kind,
                            presentation_timestamp,
                            payload,
                        }));
                        self.pending_packet = None;
                        continue;
                    }
                    let Some(mut header) = self.consume(AndroidScrcpyProtocol::PACKET_HEADER_LENGTH) else {
                        return Ok(events);
                    };
                    let first = header[0];
                    if first & AndroidScrcpyProtocol::SESSION_PACKET_FLAG != 0 {
                        header.advance(4);
                        let width = i64::from(header.get_u32());
                        let height = i64::from(header.get_u32());
                        events
                            .push(AndroidScrcpyParserEvent::Session(AndroidScrcpySessionGeometry::new(width, height)?));
                        continue;
                    }
                    let flagged_timestamp = header.get_u64();
                    let payload_size = header.get_u32() as usize;
                    if payload_size == 0 || payload_size > self.limits.maximum_payload_bytes {
                        return Err(AndroidScrcpyProtocolError::InvalidPayloadSize {
                            size: payload_size,
                            limit: self.limits.maximum_payload_bytes,
                        });
                    }
                    let kind = if first & AndroidScrcpyProtocol::CONFIGURATION_PACKET_FLAG != 0 {
                        ScreenStreamChunkKind::Configuration
                    } else if first & AndroidScrcpyProtocol::KEYFRAME_PACKET_FLAG != 0 {
                        ScreenStreamChunkKind::Keyframe
                    } else {
                        ScreenStreamChunkKind::Delta
                    };
                    self.pending_packet = Some(PendingPacket {
                        kind,
                        presentation_timestamp: flagged_timestamp & !AndroidScrcpyProtocol::PACKET_FLAG_MASK,
                        payload_size,
                    });
                }
            }
        }
    }

    /// The next `count` bytes, shared with the buffer; `None` until they have all arrived.
    fn consume(&mut self, count: usize) -> Option<Bytes> {
        (self.storage.len() >= count).then(|| self.storage.split_to(count).freeze())
    }
}
