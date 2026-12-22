//! A retained body after its `Content-Encoding` was undone. The daemon keeps the bytes exactly as they
//! crossed the wire (the reference's sha256 and byte count describe them), so this is only the readable
//! view of them.

use std::io::Read;

use flate2::{Decompress, FlushDecompress, Status};

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct NetworkDecodedBody {
    /// The bytes after every supported encoding was undone (the raw bytes when none applied).
    pub data: Vec<u8>,
    /// The encodings that were undone, in the order they were undone (outermost first).
    pub decoded_encodings: Vec<String>,
    /// The first encoding that could not be undone; `data` is then still encoded with it.
    pub undecoded_encoding: Option<String>,
    /// True when the stream ended early (a truncated capture) or hit the size cap; `data` holds
    /// everything decoded up to that point.
    pub incomplete: bool,
}

pub struct NetworkBodyDecoder;

impl NetworkBodyDecoder {
    /// Upper bound for a decoded body, so a hostile or corrupt stream cannot exhaust memory.
    pub const MAXIMUM_DECODED_BYTES: usize = 64 * 1024 * 1024;

    /// Undoes the `Content-Encoding` list (`gzip`, `deflate`, `br`) from the outermost layer in.
    pub fn decode(data: &[u8], content_encoding: Option<&str>) -> NetworkDecodedBody {
        let encodings: Vec<String> = content_encoding
            .unwrap_or_default()
            .split(',')
            .map(|encoding| encoding.trim().to_lowercase())
            .filter(|encoding| !encoding.is_empty() && encoding != "identity")
            .collect();
        let mut body = NetworkDecodedBody {
            data: data.to_vec(),
            decoded_encodings: Vec::new(),
            undecoded_encoding: None,
            incomplete: false,
        };
        // Encodings are listed in the order they were applied; undo them last to first.
        for encoding in encodings.into_iter().rev() {
            let Some((decoded, incomplete)) = undo(&body.data, &encoding) else {
                body.undecoded_encoding = Some(encoding);
                break;
            };
            body.data = decoded;
            body.incomplete |= incomplete;
            body.decoded_encodings.push(encoding);
        }
        body
    }
}

fn undo(data: &[u8], encoding: &str) -> Option<(Vec<u8>, bool)> {
    match encoding {
        "gzip" | "x-gzip" => inflate(&data[gzip_payload_offset(data)?..]),
        // HTTP "deflate" is zlib-wrapped (RFC 1950), but servers also send raw deflate.
        "deflate" => inflate(&data[zlib_header_length(data)..]),
        "br" => unbrotli(data),
        _ => None,
    }
}

/// Raw deflate. `None` when nothing comes out of a non-empty stream: the bytes are not this encoding.
fn inflate(input: &[u8]) -> Option<(Vec<u8>, bool)> {
    if input.is_empty() {
        return Some((Vec::new(), false));
    }
    let mut decoder = Decompress::new(false);
    let mut output = Vec::new();
    let mut chunk = vec![0; 64 * 1024];
    let incomplete = loop {
        let consumed = decoder.total_in();
        let produced_before = decoder.total_out();
        let remaining = input.get(usize::try_from(consumed).ok()?..)?;
        let status = decoder.decompress(remaining, &mut chunk, FlushDecompress::None);
        let produced = usize::try_from(decoder.total_out() - produced_before).ok()?;
        output.extend_from_slice(&chunk[..produced]);
        if output.len() >= NetworkBodyDecoder::MAXIMUM_DECODED_BYTES {
            break true;
        }
        match status {
            Ok(Status::StreamEnd) => break false,
            Err(_) => break true,
            // No progress with nothing left to give: a truncated stream.
            Ok(_) if produced == 0 && decoder.total_in() == consumed => break true,
            Ok(_) => {}
        }
    };
    (!(output.is_empty() && incomplete)).then_some((output, incomplete))
}

fn unbrotli(input: &[u8]) -> Option<(Vec<u8>, bool)> {
    if input.is_empty() {
        return Some((Vec::new(), false));
    }
    let mut decoder = brotli_decompressor::Decompressor::new(input, 64 * 1024);
    let mut output = Vec::new();
    let mut chunk = vec![0; 64 * 1024];
    let incomplete = loop {
        match decoder.read(&mut chunk) {
            Ok(0) => break false,
            Ok(count) => {
                output.extend_from_slice(&chunk[..count]);
                if output.len() >= NetworkBodyDecoder::MAXIMUM_DECODED_BYTES {
                    break true;
                }
            }
            // A truncated or corrupt stream: what came out so far is kept.
            Err(_) => break true,
        }
    };
    (!(output.is_empty() && incomplete)).then_some((output, incomplete))
}

/// Length of the RFC 1950 header when `data` starts with one, else 0 (raw deflate).
fn zlib_header_length(data: &[u8]) -> usize {
    match data {
        [first, second, ..] if first & 0x0F == 8 && (u32::from(*first) << 8 | u32::from(*second)) % 31 == 0 => 2,
        _ => 0,
    }
}

/// Offset of the deflate stream inside a gzip member (RFC 1952), `None` when not gzip.
fn gzip_payload_offset(data: &[u8]) -> Option<usize> {
    let bytes = &data[..data.len().min(4096)];
    if bytes.len() < 10 || bytes[0] != 0x1F || bytes[1] != 0x8B || bytes[2] != 8 {
        return None;
    }
    let flags = bytes[3];
    let mut offset = 10;
    if flags & 0x04 != 0 {
        if bytes.len() < offset + 2 {
            return None;
        }
        offset += 2 + usize::from(bytes[offset]) + (usize::from(bytes[offset + 1]) << 8);
    }
    for flag in [0x08, 0x10] {
        if flags & flag != 0 {
            let start = offset.min(bytes.len());
            offset = start + bytes[start..].iter().position(|byte| *byte == 0)? + 1;
        }
    }
    if flags & 0x02 != 0 {
        offset += 2;
    }
    (offset <= bytes.len()).then_some(offset)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gzip_header_parsing_skips_the_optional_fields() {
        let plain = [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 2, 0xFF, 0xCB];
        assert_eq!(gzip_payload_offset(&plain), Some(10));
        // Extra field of 2 bytes, a file name, a comment and a header checksum.
        let full = [0x1F, 0x8B, 8, 0x1E, 0, 0, 0, 0, 0, 0xFF, 2, 0, 9, 9, b'n', 0, b'c', 0, 0, 0, 0xCB];
        assert_eq!(gzip_payload_offset(&full), Some(20));
        assert_eq!(gzip_payload_offset(b"hello trail"), None);
    }
}
