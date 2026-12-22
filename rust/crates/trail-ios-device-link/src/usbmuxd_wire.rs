//! The usbmuxd plist protocol: a 16-byte little-endian header (total length including the header,
//! protocol version 1, message type 8 = plist, tag) followed by an XML property list.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

pub(crate) const HEADER_LENGTH: usize = 16;
const PROTOCOL_VERSION: u32 = 1;
const PLIST_MESSAGE_TYPE: u32 = 8;
/// A hard ceiling so a corrupt length cannot make the client allocate without bound.
const MAXIMUM_BODY_LENGTH: usize = 4 * 1024 * 1024;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Header {
    pub length: u32,
    pub version: u32,
    pub message: u32,
    pub tag: u32,
}

impl Header {
    pub fn body_length(&self) -> usize {
        (self.length as usize).saturating_sub(HEADER_LENGTH)
    }
}

pub(crate) fn encode(body: plist::Dictionary, tag: u32) -> TrailResult<Vec<u8>> {
    let mut xml = Vec::new();
    plist::Value::Dictionary(body)
        .to_writer_xml(&mut xml)
        .map_err(|_| malformed("The usbmuxd message could not be encoded."))?;
    let length = u32::try_from(HEADER_LENGTH + xml.len()).map_err(|_| malformed("The usbmuxd message is too long."))?;
    let mut data = Vec::with_capacity(HEADER_LENGTH + xml.len());
    for field in [length, PROTOCOL_VERSION, PLIST_MESSAGE_TYPE, tag] {
        data.extend_from_slice(&field.to_le_bytes());
    }
    data.extend_from_slice(&xml);
    Ok(data)
}

pub(crate) fn decode_header(data: &[u8]) -> TrailResult<Header> {
    let (fields, rest) = data.as_chunks::<4>();
    let ([length, version, message, tag], []) = (fields, rest) else {
        return Err(malformed("The usbmuxd header is not 16 bytes."));
    };
    let header = Header {
        length: u32::from_le_bytes(*length),
        version: u32::from_le_bytes(*version),
        message: u32::from_le_bytes(*message),
        tag: u32::from_le_bytes(*tag),
    };
    let length = header.length as usize;
    if length < HEADER_LENGTH || length - HEADER_LENGTH > MAXIMUM_BODY_LENGTH {
        return Err(malformed("The usbmuxd message length is out of range."));
    }
    Ok(header)
}

pub(crate) fn decode_body(data: &[u8]) -> TrailResult<plist::Dictionary> {
    plist::Value::from_reader(std::io::Cursor::new(data))
        .ok()
        .and_then(plist::Value::into_dictionary)
        .ok_or_else(|| malformed("The usbmuxd message is not a property list dictionary."))
}

fn malformed(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::HostTransportUnavailable, message)
}
