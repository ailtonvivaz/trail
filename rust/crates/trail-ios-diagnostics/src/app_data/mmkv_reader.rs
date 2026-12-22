//! The on-disk format of MMKV, unencrypted.

use std::collections::BTreeMap;

use trail_diagnostics::AppDataEntry;

use super::truncate_app_data_text;

/// Why a file is not readable MMKV.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MmkvError(pub &'static str);

impl std::fmt::Display for MmkvError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(self.0)
    }
}

impl std::error::Error for MmkvError {}

pub struct IosSimulatorMmkvReader;

impl IosSimulatorMmkvReader {
    /// The entries, by key. The data starts after a 4 or an 8 byte header.
    pub fn parse(data: &[u8]) -> Result<Vec<AppDataEntry>, MmkvError> {
        parse_body(data, 4).or_else(|first| parse_body(data, 8).map_err(|_| first))
    }
}

fn parse_body(data: &[u8], start: usize) -> Result<Vec<AppDataEntry>, MmkvError> {
    if data.len() < start + 2 {
        return Err(MmkvError("file too small"));
    }
    let declared = u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize;
    let end = start.saturating_add(declared).min(data.len());
    let mut values: BTreeMap<&str, (String, &'static str)> = BTreeMap::new();
    let mut position = start;
    while position < end {
        let (key_length, key_start) = read_varint(data, position, end)?;
        if key_length == 0 {
            break;
        }
        let key_end = key_start.checked_add(key_length).filter(|key_end| *key_end <= end);
        let (key_end, key) = key_end
            .and_then(|key_end| Some((key_end, std::str::from_utf8(&data[key_start..key_end]).ok()?)))
            .filter(|(_, key)| !key.chars().any(is_control_character))
            .ok_or(MmkvError("invalid key"))?;
        let (value_length, value_start) = read_varint(data, key_end, end)?;
        let value_end = value_start
            .checked_add(value_length)
            .filter(|value_end| *value_end <= end)
            .ok_or(MmkvError("value overrun"))?;
        if value_length == 0 {
            values.remove(key);
        } else {
            values.insert(key, decode_value(&data[value_start..value_end]));
        }
        position = value_end;
    }
    if values.is_empty() && declared > 8 {
        return Err(MmkvError("no entries"));
    }
    Ok(values
        .into_iter()
        .map(|(key, (value, value_type))| {
            let (value, truncated) = truncate_app_data_text(&value);
            AppDataEntry { key: key.to_owned(), value, value_type: Some(value_type.to_owned()), truncated }
        })
        .collect())
}

/// MMKV does not say a value's type: it is read as the first of string, bool, int and text that
/// fits the bytes.
fn decode_value(data: &[u8]) -> (String, &'static str) {
    if data.is_empty() {
        return (String::new(), "empty");
    }
    // A string is its own length, then its bytes.
    if let Ok((length, next)) = read_varint(data, 0, data.len())
        && length == data.len() - next
        && let Ok(text) = std::str::from_utf8(&data[next..])
        && !has_unsupported_controls(text)
    {
        return (text.to_owned(), "string");
    }
    if data.len() == 1 && data[0] <= 1 {
        return ((data[0] == 1).to_string(), "bool");
    }
    if data.len() <= 10
        && let Ok((number, next)) = read_varint(data, 0, data.len())
        && next == data.len()
    {
        return (number.to_string(), "int");
    }
    if let Ok(text) = std::str::from_utf8(data)
        && !has_unsupported_controls(text)
    {
        return (text.to_owned(), "string");
    }
    let preview: String = data.iter().take(32).map(|byte| format!("{byte:02x}")).collect();
    let more = if data.len() > 32 { "…" } else { "" };
    (format!("0x{preview}{more} ({} bytes)", data.len()), "bytes")
}

fn read_varint(data: &[u8], position: usize, end: usize) -> Result<(usize, usize), MmkvError> {
    let mut value = 0_u64;
    let mut shift = 0;
    let mut next = position;
    loop {
        if next >= end || shift > 35 {
            return Err(MmkvError("varint overrun"));
        }
        let byte = data[next];
        value += u64::from(byte & 0x7F) << shift;
        next += 1;
        if byte & 0x80 == 0 {
            return Ok((usize::try_from(value).map_err(|_| MmkvError("varint overrun"))?, next));
        }
        shift += 7;
    }
}

fn has_unsupported_controls(value: &str) -> bool {
    value.chars().any(|c| c < ' ' && !matches!(c, '\n' | '\r' | '\t'))
}

/// Unicode general categories Cc and Cf.
fn is_control_character(character: char) -> bool {
    character.is_control()
        || matches!(
            u32::from(character),
            0x00AD
                | 0x0600..=0x0605
                | 0x061C
                | 0x06DD
                | 0x070F
                | 0x0890..=0x0891
                | 0x08E2
                | 0x180E
                | 0x200B..=0x200F
                | 0x202A..=0x202E
                | 0x2060..=0x2064
                | 0x2066..=0x206F
                | 0xFEFF
                | 0xFFF9..=0xFFFB
                | 0x110BD
                | 0x110CD
                | 0x13430..=0x1343F
                | 0x1BCA0..=0x1BCA3
                | 0x1D173..=0x1D17A
                | 0xE0001
                | 0xE0020..=0xE007F
        )
}
