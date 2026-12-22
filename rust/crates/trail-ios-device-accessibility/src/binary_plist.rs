//! A binary property list (`bplist00`) reader and writer that keeps the `UID` type.
//!
//! `NSKeyedArchiver` graphs reference objects by `UID`, which general property list readers hide.
//! Only what the service sends and accepts is covered. Every size, offset and count read here comes
//! from the device.

use std::fmt;

#[derive(Debug, Clone, PartialEq)]
pub enum BinaryPlistValue {
    Null,
    Bool(bool),
    /// Integers keep the raw 64 bits.
    Integer(i64),
    Real(f64),
    String(String),
    Data(Vec<u8>),
    Array(Vec<BinaryPlistValue>),
    Dictionary(Vec<BinaryPlistEntry>),
    Uid(u64),
}

impl BinaryPlistValue {
    pub fn string(&self) -> Option<&str> {
        match self {
            Self::String(value) => Some(value),
            _ => None,
        }
    }

    /// Dictionary lookup by string key.
    pub fn get(&self, key: &str) -> Option<&Self> {
        match self {
            Self::Dictionary(entries) => entries.iter().find(|entry| entry.key == key).map(|entry| &entry.value),
            _ => None,
        }
    }
}

/// One dictionary entry; plist dictionaries here always have string keys.
#[derive(Debug, Clone, PartialEq)]
pub struct BinaryPlistEntry {
    pub key: String,
    pub value: BinaryPlistValue,
}

impl BinaryPlistEntry {
    pub fn new(key: impl Into<String>, value: BinaryPlistValue) -> Self {
        Self { key: key.into(), value }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BinaryPlistError {
    NotBinaryPlist,
    Truncated,
    Malformed(&'static str),
    Unsupported(u8),
    TooDeep,
    /// The references expand into more objects than the file can hold without sharing a container
    /// (a DAG whose shared arrays would cost exponential time and memory to expand).
    TooLarge,
}

impl fmt::Display for BinaryPlistError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self, f)
    }
}

impl std::error::Error for BinaryPlistError {}

const HEADER: &[u8; 8] = b"bplist00";
const TRAILER_SIZE: usize = 32;
const MAXIMUM_DEPTH: usize = 200;
const MAXIMUM_OBJECTS: usize = 4_000_000;

pub struct BinaryPlist;

impl BinaryPlist {
    pub fn decode(bytes: &[u8]) -> Result<BinaryPlistValue, BinaryPlistError> {
        if bytes.len() < HEADER.len() + TRAILER_SIZE || &bytes[..HEADER.len()] != HEADER {
            return Err(BinaryPlistError::NotBinaryPlist);
        }
        let trailer = bytes.len() - TRAILER_SIZE;
        let offset_size = usize::from(bytes[trailer + 6]);
        let ref_size = usize::from(bytes[trailer + 7]);
        let count = read_big_endian(bytes, trailer + 8, 8)?;
        let top = read_big_endian(bytes, trailer + 16, 8)?;
        let table_offset = read_big_endian(bytes, trailer + 24, 8)?;
        let malformed = BinaryPlistError::Malformed("trailer");
        if !((1..=8).contains(&offset_size)
            && (1..=8).contains(&ref_size)
            && count > 0
            && count <= MAXIMUM_OBJECTS
            && top < count
            && table_offset >= 8
            && table_offset <= trailer)
        {
            return Err(malformed);
        }
        // The table check reports overflow so the bounds do not silently depend on the limits above.
        match count.checked_mul(offset_size).and_then(|size| table_offset.checked_add(size)) {
            Some(end) if end <= trailer => {}
            _ => return Err(malformed),
        }
        let mut reader = Reader {
            bytes,
            offset_size,
            ref_size,
            count,
            table_offset,
            trailer_offset: trailer,
            maximum_visits: bytes.len() + 1,
            visits: 0,
        };
        reader.object(top, 0)
    }

    pub fn encode(root: &BinaryPlistValue) -> Vec<u8> {
        crate::binary_plist_writer::encode(root)
    }
}

struct Reader<'a> {
    bytes: &'a [u8],
    offset_size: usize,
    ref_size: usize,
    count: usize,
    table_offset: usize,
    trailer_offset: usize,
    /// Bound on the objects the walk expands. Writers share leaves (strings, numbers, UIDs) but
    /// never containers, so an honest file expands to at most one object per reference slot (at
    /// least 1 byte each) plus the top. Depth alone does not bound the work: arrays referencing the
    /// next level twice expand to 2^depth objects without ever passing the depth bound.
    maximum_visits: usize,
    visits: usize,
}

impl Reader<'_> {
    fn object(&mut self, index: usize, depth: usize) -> Result<BinaryPlistValue, BinaryPlistError> {
        if depth > MAXIMUM_DEPTH {
            return Err(BinaryPlistError::TooDeep);
        }
        self.visits += 1;
        if self.visits > self.maximum_visits {
            return Err(BinaryPlistError::TooLarge);
        }
        if index >= self.count {
            return Err(BinaryPlistError::Malformed("object reference"));
        }
        // index < count, and the table was validated.
        let offset = read_big_endian(self.bytes, self.table_offset + index * self.offset_size, self.offset_size)?;
        if offset < 8 || offset >= self.trailer_offset {
            return Err(BinaryPlistError::Malformed("object offset"));
        }
        let marker = self.bytes[offset];
        let low = usize::from(marker & 0x0F);
        match marker >> 4 {
            0x0 => match marker {
                0x00 => Ok(BinaryPlistValue::Null),
                0x08 => Ok(BinaryPlistValue::Bool(false)),
                0x09 => Ok(BinaryPlistValue::Bool(true)),
                _ => Err(BinaryPlistError::Unsupported(marker)),
            },
            0x1 => {
                let size = 1usize << low;
                if size > 16 {
                    return Err(BinaryPlistError::Malformed("integer size"));
                }
                self.require_end(offset + 1 + size)?;
                // 16-byte integers are rare; the low 8 bytes hold the value that matters here.
                let start = if size == 16 { offset + 9 } else { offset + 1 };
                Ok(BinaryPlistValue::Integer(read_big_endian_64(self.bytes, start, size.min(8))? as i64))
            }
            0x2 => {
                let size = 1usize << low;
                self.require_end(offset + 1 + size)?;
                match size {
                    4 => {
                        let bits = read_big_endian(self.bytes, offset + 1, 4)? as u32;
                        Ok(BinaryPlistValue::Real(f64::from(f32::from_bits(bits))))
                    }
                    8 => Ok(BinaryPlistValue::Real(f64::from_bits(read_big_endian_64(self.bytes, offset + 1, 8)?))),
                    _ => Err(BinaryPlistError::Unsupported(marker)),
                }
            }
            0x3 => {
                // Date: kept as its raw seconds so nothing is lost.
                self.require_end(offset + 9)?;
                Ok(BinaryPlistValue::Real(f64::from_bits(read_big_endian_64(self.bytes, offset + 1, 8)?)))
            }
            0x4 => {
                let (length, start) = self.length_and_start(offset, low)?;
                self.require(start, length, 1)?;
                Ok(BinaryPlistValue::Data(self.bytes[start..start + length].to_vec()))
            }
            0x5 => {
                let (length, start) = self.length_and_start(offset, low)?;
                self.require(start, length, 1)?;
                Ok(BinaryPlistValue::String(String::from_utf8_lossy(&self.bytes[start..start + length]).into_owned()))
            }
            0x6 => {
                let (length, start) = self.length_and_start(offset, low)?;
                self.require(start, length, 2)?;
                let units: Vec<u16> = self.bytes[start..start + length * 2]
                    .chunks_exact(2)
                    .map(|pair| u16::from_be_bytes([pair[0], pair[1]]))
                    .collect();
                Ok(BinaryPlistValue::String(String::from_utf16_lossy(&units)))
            }
            0x8 => {
                let size = low + 1;
                self.require_end(offset + 1 + size)?;
                Ok(BinaryPlistValue::Uid(read_big_endian_64(self.bytes, offset + 1, size.min(8))?))
            }
            0xA | 0xC => {
                let (length, start) = self.length_and_start(offset, low)?;
                self.require(start, length, self.ref_size)?;
                // Not reserved up front: nested arrays would each reserve a device-chosen size.
                let mut items = Vec::new();
                for item in 0..length {
                    let reference = read_big_endian(self.bytes, start + item * self.ref_size, self.ref_size)?;
                    items.push(self.object(reference, depth + 1)?);
                }
                Ok(BinaryPlistValue::Array(items))
            }
            0xD => {
                let (length, start) = self.length_and_start(offset, low)?;
                self.require(start, length, self.ref_size * 2)?;
                let mut entries = Vec::new();
                for item in 0..length {
                    let key_reference = read_big_endian(self.bytes, start + item * self.ref_size, self.ref_size)?;
                    let value_reference =
                        read_big_endian(self.bytes, start + (length + item) * self.ref_size, self.ref_size)?;
                    let BinaryPlistValue::String(key) = self.object(key_reference, depth + 1)? else {
                        return Err(BinaryPlistError::Malformed("dictionary key"));
                    };
                    let value = self.object(value_reference, depth + 1)?;
                    entries.push(BinaryPlistEntry { key, value });
                }
                Ok(BinaryPlistValue::Dictionary(entries))
            }
            _ => Err(BinaryPlistError::Unsupported(marker)),
        }
    }

    fn require_end(&self, end: usize) -> Result<(), BinaryPlistError> {
        if end <= self.trailer_offset { Ok(()) } else { Err(BinaryPlistError::Truncated) }
    }

    /// Requires `count * unit` bytes starting at `start` to fit before the trailer. `count` comes
    /// from the device, so every step reports overflow.
    fn require(&self, start: usize, count: usize, unit: usize) -> Result<(), BinaryPlistError> {
        let end = count.checked_mul(unit).and_then(|span| start.checked_add(span));
        self.require_end(end.ok_or(BinaryPlistError::Truncated)?)
    }

    /// Length from the marker nibble, or from the integer object that follows when the nibble is 0xF.
    fn length_and_start(&self, offset: usize, low: usize) -> Result<(usize, usize), BinaryPlistError> {
        if low != 0x0F {
            return Ok((low, offset + 1));
        }
        self.require_end(offset + 2)?;
        let marker = self.bytes[offset + 1];
        if marker >> 4 != 0x1 {
            return Err(BinaryPlistError::Malformed("length marker"));
        }
        let size = 1usize << (marker & 0x0F);
        if size > 8 {
            return Err(BinaryPlistError::Malformed("length size"));
        }
        self.require_end(offset + 2 + size)?;
        let length = read_big_endian(self.bytes, offset + 2, size)?;
        Ok((length, offset + 2 + size))
    }
}

fn read_big_endian(bytes: &[u8], offset: usize, size: usize) -> Result<usize, BinaryPlistError> {
    let value = read_big_endian_64(bytes, offset, size)?;
    i64::try_from(value)
        .ok()
        .and_then(|value| usize::try_from(value).ok())
        .ok_or(BinaryPlistError::Malformed("value out of range"))
}

fn read_big_endian_64(bytes: &[u8], offset: usize, size: usize) -> Result<u64, BinaryPlistError> {
    if !(1..=8).contains(&size) {
        return Err(BinaryPlistError::Truncated);
    }
    let slice = offset.checked_add(size).and_then(|end| bytes.get(offset..end)).ok_or(BinaryPlistError::Truncated)?;
    Ok(slice.iter().fold(0, |value, byte| value << 8 | u64::from(*byte)))
}
