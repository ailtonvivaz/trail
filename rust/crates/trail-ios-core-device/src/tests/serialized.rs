//! Independent reader of XNU's `OSSerializeBinary` format
//! (`libkern/c++/OSSerializeBinary.cpp`): signature `0x000000D3`, then little-endian 32-bit
//! headers `end(1) | type(7) | length(24)`, payloads padded to 4 bytes.

use std::collections::HashMap;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Value {
    Text(String),
    Number { bits: u64, width: u32 },
}

const DICTIONARY: u32 = 0x01;
const NUMBER: u32 = 0x04;
const SYMBOL: u32 = 0x08;
const STRING: u32 = 0x09;

struct Cursor<'a> {
    bytes: &'a [u8],
    offset: usize,
}

impl Cursor<'_> {
    fn word(&mut self) -> Option<u32> {
        let word = self.bytes.get(self.offset..self.offset + 4)?;
        self.offset += 4;
        Some(u32::from_le_bytes(word.try_into().ok()?))
    }

    fn text(&mut self, length: usize) -> Option<String> {
        let padded = (length + 3) & !3;
        let bytes = self.bytes.get(self.offset..self.offset + padded)?;
        self.offset += padded;
        String::from_utf8(bytes[..length].to_vec()).ok()
    }
}

/// `None` when the bytes are not a well-formed dictionary of strings and numbers.
pub fn decode(data: &[u8]) -> Option<HashMap<String, Value>> {
    let mut cursor = Cursor { bytes: data, offset: 0 };
    if cursor.word()? != 0x0000_00D3 {
        return None;
    }
    let root = cursor.word()?;
    if (root >> 24) & 0x7F != DICTIONARY {
        return None;
    }
    let count = root & 0x00FF_FFFF;
    let mut result = HashMap::new();
    for index in 0..count {
        let key_header = cursor.word()?;
        if (key_header >> 24) & 0x7F != SYMBOL {
            return None;
        }
        let key = cursor.text((key_header & 0x00FF_FFFF) as usize)?.strip_suffix('\0')?.to_owned();
        let header = cursor.word()?;
        if (header & 0x8000_0000 != 0) != (index == count - 1) {
            return None;
        }
        let value = match (header >> 24) & 0x7F {
            STRING => Value::Text(cursor.text((header & 0x00FF_FFFF) as usize)?),
            NUMBER => {
                let low = u64::from(cursor.word()?);
                let high = u64::from(cursor.word()?);
                Value::Number { bits: high << 32 | low, width: header & 0x00FF_FFFF }
            }
            _ => return None,
        };
        result.insert(key, value);
    }
    (cursor.offset == data.len()).then_some(result)
}
