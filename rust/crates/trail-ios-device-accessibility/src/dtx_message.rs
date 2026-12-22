//! DTX messages: the framing of the Instruments-style services (`go-ios` `dtx_codec`, MIT,
//! documents it).

use std::collections::HashMap;
use std::fmt;

use crate::keyed_archive::{KeyedArchive, KeyedArchiveValue};

/// One DTX message.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DtxMessage {
    pub identifier: u32,
    pub conversation_index: u32,
    pub channel: i32,
    pub expects_reply: bool,
    pub kind: u32,
    /// Auxiliary arguments, each the raw bytes of one typed value (archives for this service).
    pub arguments: Vec<Vec<u8>>,
    pub payload: Vec<u8>,
    /// Size on the wire, header included (logging only: never the content).
    pub wire_bytes: usize,
}

impl DtxMessage {
    /// Message kinds seen on this service. Others are kept as raw values.
    pub const ACKNOWLEDGEMENT: u32 = 0;
    pub const INVOKE: u32 = 2;
    pub const RESULT: u32 = 3;
    pub const BLOCK_COMPRESSED: u32 = 0x0707;

    pub fn new(identifier: u32, kind: u32) -> Self {
        Self { identifier, kind, ..Self::default() }
    }

    /// The selector of an invoke: the payload is an archived string.
    pub fn selector(&self) -> Option<String> {
        if self.payload.is_empty() {
            return None;
        }
        // A payload that is no archived string is no selector.
        match KeyedArchive::decode(&self.payload) {
            Ok(KeyedArchiveValue::String(text)) => Some(text),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DtxError {
    OutOfSync,
    FrameTooLarge(usize),
    MalformedPayload,
    /// Fragments of unfinished messages hold more bytes than `DtxCodec::MAXIMUM_PARTIAL_BYTES` in
    /// total.
    PartialTooLarge,
    /// More unfinished fragmented messages at once than `DtxCodec::MAXIMUM_PARTIAL_MESSAGES`.
    TooManyPartials,
}

impl fmt::Display for DtxError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self, f)
    }
}

impl std::error::Error for DtxError {}

pub struct DtxCodec;

impl DtxCodec {
    pub const MAGIC: [u8; 4] = [0x79, 0x5B, 0x3D, 0x1F];
    pub const HEADER_SIZE: usize = 32;
    pub const MAXIMUM_FRAME_BYTES: usize = 256 * 1024 * 1024;
    /// Ceiling for the bytes held by unfinished fragmented messages, all ids together. A fragmented
    /// tree reply is one message, and the largest real trees are a few MB, so 256 MiB (one frame's
    /// ceiling) leaves a wide margin while a hostile device cannot grow memory without bound by
    /// opening fragment series.
    pub const MAXIMUM_PARTIAL_BYTES: usize = 256 * 1024 * 1024;
    /// Ceiling for unfinished fragmented messages at once. The service has a handful of requests in
    /// flight (one tree walk plus notifications); 64 is far above that.
    pub const MAXIMUM_PARTIAL_MESSAGES: usize = 64;

    /// Invoke of `selector` with archived arguments, as the host sends it.
    pub fn invoke(identifier: u32, selector: &str, arguments: Vec<Vec<u8>>, expects_reply: bool) -> Vec<u8> {
        Self::encode(&DtxMessage {
            identifier,
            expects_reply,
            kind: DtxMessage::INVOKE,
            arguments,
            payload: KeyedArchive::encode(&KeyedArchiveValue::String(selector.to_owned())),
            ..DtxMessage::default()
        })
    }

    pub fn encode(message: &DtxMessage) -> Vec<u8> {
        let mut auxiliary = Vec::new();
        for argument in &message.arguments {
            auxiliary.extend_from_slice(&0x0Au32.to_le_bytes());
            auxiliary.extend_from_slice(&0x02u32.to_le_bytes());
            auxiliary.extend_from_slice(&(argument.len() as u32).to_le_bytes());
            auxiliary.extend_from_slice(argument);
        }
        let auxiliary_with_header = if auxiliary.is_empty() { 0 } else { auxiliary.len() as u32 + 16 };
        let payload_length = message.payload.len() as u32;
        let length = 16 + auxiliary_with_header + payload_length;
        let mut out = Vec::with_capacity(Self::HEADER_SIZE + length as usize);
        out.extend_from_slice(&Self::MAGIC);
        out.extend_from_slice(&(Self::HEADER_SIZE as u32).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&1u16.to_le_bytes());
        for word in [
            length,
            message.identifier,
            message.conversation_index,
            message.channel as u32,
            u32::from(message.expects_reply),
            message.kind,
            auxiliary_with_header,
            auxiliary_with_header + payload_length,
            0,
        ] {
            out.extend_from_slice(&word.to_le_bytes());
        }
        if !auxiliary.is_empty() {
            for word in [496, 0, auxiliary.len() as u32, 0] {
                out.extend_from_slice(&u32::to_le_bytes(word));
            }
            out.extend_from_slice(&auxiliary);
        }
        out.extend_from_slice(&message.payload);
        out
    }

    /// Splits the typed auxiliary values into raw argument bytes.
    pub fn parse_arguments(mut bytes: &[u8]) -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        while let Some(kind) = take_u32(&mut bytes) {
            let length = match kind {
                0x0A => continue,
                0x01 | 0x02 => match take_u32(&mut bytes) {
                    Some(length) => length as usize,
                    None => return out,
                },
                0x03 => 4,
                0x06 | 0x09 => 8,
                _ => return out,
            };
            let Some((value, rest)) = bytes.split_at_checked(length) else { return out };
            out.push(value.to_vec());
            bytes = rest;
        }
        out
    }
}

fn take_u32(bytes: &mut &[u8]) -> Option<u32> {
    let (word, rest) = bytes.split_first_chunk::<4>()?;
    *bytes = rest;
    Some(u32::from_le_bytes(*word))
}

fn u32_at(bytes: &[u8], at: usize) -> u32 {
    bytes.get(at..at + 4).and_then(|word| word.try_into().ok()).map_or(0, u32::from_le_bytes)
}

fn u16_at(bytes: &[u8], at: usize) -> u16 {
    bytes.get(at..at + 2).and_then(|word| word.try_into().ok()).map_or(0, u16::from_le_bytes)
}

/// Reassembles messages from the byte stream of a connection: chunks arrive at arbitrary
/// boundaries, and a message may be split in fragments (the first fragment is a bare header, the
/// rest carry the body).
#[derive(Default)]
pub struct DtxStreamDecoder {
    buffer: Vec<u8>,
    partial: HashMap<u32, Vec<u8>>,
    partial_bytes: usize,
}

impl DtxStreamDecoder {
    pub fn new() -> Self {
        Self::default()
    }

    /// Feeds one chunk and returns every message completed by it.
    pub fn feed(&mut self, chunk: &[u8]) -> Result<Vec<DtxMessage>, DtxError> {
        self.buffer.extend_from_slice(chunk);
        let buffer = std::mem::take(&mut self.buffer);
        let mut consumed = 0;
        let result = self.drain(&buffer, &mut consumed);
        self.buffer = buffer;
        self.buffer.drain(..consumed);
        result
    }

    fn drain(&mut self, buffer: &[u8], consumed: &mut usize) -> Result<Vec<DtxMessage>, DtxError> {
        const HEADER: usize = DtxCodec::HEADER_SIZE;
        let mut messages = Vec::new();
        while buffer.len() - *consumed >= HEADER {
            let remaining = &buffer[*consumed..];
            let header = &remaining[..HEADER];
            if header[..4] != DtxCodec::MAGIC {
                return Err(DtxError::OutOfSync);
            }
            let fragment = u16_at(header, 8);
            let fragments = u16_at(header, 10);
            let length = u32_at(header, 12) as usize;
            let identifier = u32_at(header, 16);
            if fragments > 1 && fragment == 0 {
                self.partial_bytes -= self.partial.remove(&identifier).map_or(0, |body| body.len());
                if self.partial.len() >= DtxCodec::MAXIMUM_PARTIAL_MESSAGES {
                    return Err(DtxError::TooManyPartials);
                }
                self.partial.insert(identifier, Vec::new());
                *consumed += HEADER;
                continue;
            }
            if length > DtxCodec::MAXIMUM_FRAME_BYTES {
                return Err(DtxError::FrameTooLarge(length));
            }
            if remaining.len() < HEADER + length {
                break;
            }
            let frame_body = &remaining[HEADER..HEADER + length];
            *consumed += HEADER + length;
            let reassembled;
            let body: &[u8] = if fragments > 1 {
                if !self.partial.contains_key(&identifier) && self.partial.len() >= DtxCodec::MAXIMUM_PARTIAL_MESSAGES {
                    return Err(DtxError::TooManyPartials);
                }
                if self.partial_bytes + frame_body.len() > DtxCodec::MAXIMUM_PARTIAL_BYTES {
                    return Err(DtxError::PartialTooLarge);
                }
                self.partial.entry(identifier).or_default().extend_from_slice(frame_body);
                self.partial_bytes += frame_body.len();
                if fragment != fragments - 1 {
                    continue;
                }
                reassembled = self.partial.remove(&identifier).unwrap_or_default();
                self.partial_bytes -= reassembled.len();
                &reassembled
            } else {
                frame_body
            };
            if body.len() < 16 {
                continue;
            }
            let kind = u32_at(body, 0);
            let auxiliary_length = u32_at(body, 4) as usize;
            let total = u32_at(body, 8) as usize;
            if 16 + total > body.len() || auxiliary_length > total {
                return Err(DtxError::MalformedPayload);
            }
            let arguments = if auxiliary_length > 16 {
                DtxCodec::parse_arguments(&body[32..16 + auxiliary_length])
            } else {
                Vec::new()
            };
            messages.push(DtxMessage {
                identifier,
                conversation_index: u32_at(header, 20),
                channel: u32_at(header, 24) as i32,
                expects_reply: u32_at(header, 28) == 1,
                kind,
                arguments,
                payload: body[16 + auxiliary_length..16 + total].to_vec(),
                wire_bytes: HEADER + body.len(),
            });
        }
        Ok(messages)
    }
}
