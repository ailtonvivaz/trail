//! The on-disk format of MMKV, unencrypted.

use std::collections::BTreeMap;

use trail_diagnostics::{AppDataEntry, AppDataLimits};

use super::android_app_data_parsers::AndroidAppDataTextLimit;
use crate::text::utf8_prefix;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AndroidMmkvContent {
    pub entries: Vec<AppDataEntry>,
    pub truncated: bool,
}

/// Why a file is not readable MMKV.
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("{0}")]
pub struct MmkvError(pub &'static str);

struct Decoded {
    value: String,
    value_type: &'static str,
    truncated: bool,
}

pub struct AndroidAppDataMmkvReader;

impl AndroidAppDataMmkvReader {
    pub const UNREADABLE_NOTE: &'static str = "MMKV is encrypted, corrupt, or uses an unsupported on-disk format.";

    pub fn parse(data: &[u8]) -> Result<AndroidMmkvContent, MmkvError> {
        Self::parse_body(data, 4).or_else(|first| Self::parse_body(data, 8).map_err(|_| first))
    }

    fn parse_body(data: &[u8], start: usize) -> Result<AndroidMmkvContent, MmkvError> {
        if data.len() < start + 2 {
            return Err(MmkvError("file too small"));
        }
        let declared = u32::from_le_bytes([data[0], data[1], data[2], data[3]]) as usize;
        let end = start.saturating_add(declared).min(data.len());
        let mut values: BTreeMap<&str, Decoded> = BTreeMap::new();
        let mut truncated = false;
        let mut position = start;
        while position < end {
            let (key_length, key_start) = Self::read_varint(data, position, end)?;
            if key_length == 0 {
                break;
            }
            let key_end = key_start.checked_add(key_length).filter(|key_end| *key_end <= end);
            let key = key_end
                .and_then(|key_end| std::str::from_utf8(&data[key_start..key_end]).ok())
                .filter(|key| key.len() <= AppDataLimits::MAXIMUM_NAME_BYTES && !key.chars().any(char::is_control))
                .ok_or(MmkvError("invalid key"))?;
            let (value_length, value_start) = Self::read_varint(data, key_start + key_length, end)?;
            let value_end = value_start
                .checked_add(value_length)
                .filter(|value_end| *value_end <= end)
                .ok_or(MmkvError("value overrun"))?;
            if value_length == 0 {
                values.remove(key);
            } else if !values.contains_key(key) && values.len() >= AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP {
                truncated = true;
            } else {
                let bytes = &data[value_start..value_end];
                let bounded = &bytes[..bytes.len().min(AppDataLimits::MAXIMUM_CELL_BYTES + 10)];
                values.insert(key, Self::decode_value(bounded, value_length));
            }
            position = value_end;
        }
        if values.is_empty() && declared > 8 {
            return Err(MmkvError("no entries"));
        }
        let entries = values
            .into_iter()
            .map(|(key, decoded)| {
                let (value, cut) = AndroidAppDataTextLimit::truncate(&decoded.value);
                let entry_truncated = decoded.truncated || cut;
                truncated |= entry_truncated;
                AppDataEntry {
                    key: key.to_owned(),
                    value,
                    value_type: Some(decoded.value_type.to_owned()),
                    truncated: entry_truncated,
                }
            })
            .collect();
        Ok(AndroidMmkvContent { entries, truncated })
    }

    /// `data` is the value's first bytes, at most a cell and a little; `length` is its whole size.
    fn decode_value(data: &[u8], length: usize) -> Decoded {
        let decoded = |value: String, value_type, truncated| Decoded { value, value_type, truncated };
        // A string is its own length, then its bytes.
        if let Ok((inner, next)) = Self::read_varint(data, 0, data.len())
            && length.checked_sub(next) == Some(inner)
            && let Some((value, truncated)) = Self::bounded_utf8(&data[next..], inner)
            && !Self::contains_unsupported_controls(&value)
        {
            return decoded(value, "string", truncated);
        }
        if length == 1 && data[0] <= 1 {
            return decoded((data[0] == 1).to_string(), "bool", false);
        }
        if length <= 10
            && let Ok((number, next)) = Self::read_varint(data, 0, length)
            && next == length
        {
            return decoded(number.to_string(), "int", false);
        }
        if let Some((value, truncated)) = Self::bounded_utf8(data, length)
            && !Self::contains_unsupported_controls(&value)
        {
            return decoded(value, "string", truncated);
        }
        let preview: String = data.iter().take(32).map(|byte| format!("{byte:02x}")).collect();
        let more = if length > 32 { "…" } else { "" };
        decoded(format!("0x{preview}{more} ({length} bytes)"), "bytes", false)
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
                let value = usize::try_from(value).map_err(|_| MmkvError("varint overrun"))?;
                return Ok((value, next));
            }
            shift += 7;
        }
    }

    fn bounded_utf8(data: &[u8], length: usize) -> Option<(String, bool)> {
        if length <= AppDataLimits::MAXIMUM_CELL_BYTES {
            let value = std::str::from_utf8(data.get(..length)?).ok()?;
            return Some((value.to_owned(), false));
        }
        let prefix = utf8_prefix(data, AppDataLimits::MAXIMUM_CELL_BYTES - "…".len())?;
        Some((format!("{prefix}…"), true))
    }

    fn contains_unsupported_controls(value: &str) -> bool {
        value.chars().any(|c| c < ' ' && !matches!(c, '\n' | '\r' | '\t'))
    }
}
