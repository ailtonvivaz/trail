use std::collections::HashMap;

use trail_diagnostics::{AppDataEntry, AppDataLimits};

use crate::*;

#[test]
fn source_tokens_reject_traversal_and_shell_metacharacters() {
    for source_id in ["../etc/passwd", "/etc/passwd", "databases/../x", "a//b", "", "databases/x;rm"] {
        assert!(AndroidAppDataSourceToken::validate(source_id).is_err(), "{source_id}");
    }
}

#[test]
fn source_references_reject_sidecars_and_nested_paths() {
    for source_id in [
        "databases/app.db-wal",
        "databases/app.db-shm",
        "databases/app.db-journal",
        "databases/nested/app.db",
        "files/mmkv/.hidden",
        "files/mmkv/store.crc",
        "files/mmkv/nested/store",
    ] {
        assert!(AndroidAppDataSourceReference::parse(source_id).is_err(), "{source_id}");
    }
}

#[test]
fn shared_preferences_decode_scalar_types_and_entities() {
    let data = "<?xml version='1.0' encoding='utf-8' standalone='yes' ?>\n<map>\n  <string name=\"name\">Ana &amp; Bia</string>\n  <boolean name=\"active\" value=\"true\" />\n  <int name=\"age\" value=\"30\" />\n</map>";
    let result = AndroidSharedPreferencesParser::parse(data.as_bytes()).unwrap();
    let entries: Vec<String> = result
        .entries
        .iter()
        .map(|entry| format!("{}:{}={}", entry.key, entry.value_type.as_deref().unwrap_or(""), entry.value))
        .collect();
    assert_eq!(entries, ["active:boolean=true", "age:int=30", "name:string=Ana & Bia"]);
    assert!(!result.truncated);
}

fn assert_bounded(entry: &AppDataEntry) {
    assert!(entry.truncated);
    assert!(entry.value.ends_with('…'));
    assert!(entry.value.len() <= AppDataLimits::MAXIMUM_CELL_BYTES);
}

#[test]
fn shared_preferences_values_are_truncated_at_the_cell_bound() {
    let value = "🙂".repeat(AppDataLimits::MAXIMUM_CELL_BYTES);
    let data = format!("<map><string name=\"large\">{value}</string></map>");
    let result = AndroidSharedPreferencesParser::parse(data.as_bytes()).unwrap();
    assert_bounded(&result.entries[0]);
    assert!(result.truncated);
}

#[test]
fn shared_preferences_reject_dtd_entities() {
    let data = "<!DOCTYPE map [<!ENTITY repeated \"secret\">]>\n<map><string name=\"value\">&repeated;</string></map>";
    assert_eq!(AndroidSharedPreferencesParser::parse(data.as_bytes()), Err(MalformedSharedPreferences));
}

fn varint(mut value: usize) -> Vec<u8> {
    let mut bytes = Vec::new();
    loop {
        let byte = (value & 0x7F) as u8;
        value >>= 7;
        bytes.push(if value > 0 { byte | 0x80 } else { byte });
        if value == 0 {
            return bytes;
        }
    }
}

fn mmkv_entry(key: &str, value: &[u8]) -> Vec<u8> {
    [&varint(key.len()), key.as_bytes(), &varint(value.len()), value].concat()
}

fn protobuf_string(value: &str) -> Vec<u8> {
    [&varint(value.len()), value.as_bytes()].concat()
}

/// A body behind its little-endian size.
fn mmkv_file(body: &[u8]) -> Vec<u8> {
    [&u32::try_from(body.len()).unwrap().to_le_bytes(), body].concat()
}

#[test]
fn mmkv_keeps_the_latest_value_applies_tombstones_and_renders_binary() {
    let body = [
        mmkv_entry("name", &protobuf_string("ana")),
        mmkv_entry("count", &varint(42)),
        mmkv_entry("flag", &[1]),
        mmkv_entry("blob", &[0xFF, 0xFE, 0xFD, 0, 1, 2, 3, 4, 5, 6, 7, 8]),
        mmkv_entry("gone", &protobuf_string("temporary")),
        mmkv_entry("name", &protobuf_string("bia")),
        mmkv_entry("gone", &[]),
    ]
    .concat();
    let entries = AndroidAppDataMmkvReader::parse(&mmkv_file(&body)).unwrap().entries;
    assert_eq!(entries.len(), 4);
    let by_key: HashMap<&str, (&str, &str)> = entries
        .iter()
        .map(|entry| (entry.key.as_str(), (entry.value.as_str(), entry.value_type.as_deref().unwrap())))
        .collect();
    assert_eq!(by_key["name"], ("bia", "string"));
    assert_eq!(by_key["count"], ("42", "int"));
    assert_eq!(by_key["flag"].0, "true");
    assert_eq!(by_key["blob"].1, "bytes");
    assert!(by_key["blob"].0.starts_with("0x"));
    assert!(!by_key.contains_key("gone"));
}

#[test]
fn mmkv_accepts_the_extended_header() {
    let body = mmkv_entry("name", &protobuf_string("trail"));
    let size = u32::try_from(body.len() + 4).unwrap().to_le_bytes();
    let data = [&size[..], &0xE7E7_C71B_u32.to_le_bytes(), &body].concat();
    let entries = AndroidAppDataMmkvReader::parse(&data).unwrap().entries;
    assert_eq!(entries.len(), 1);
    assert_eq!((entries[0].key.as_str(), entries[0].value.as_str()), ("name", "trail"));
}

#[test]
fn mmkv_returns_a_bounded_partial_result_for_a_large_map() {
    let body: Vec<u8> = (0..=AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP)
        .flat_map(|index| mmkv_entry(&format!("key-{index}"), &varint(index + 2)))
        .collect();
    let parsed = AndroidAppDataMmkvReader::parse(&mmkv_file(&body)).unwrap();
    assert_eq!(parsed.entries.len(), AppDataLimits::MAXIMUM_ENTRIES_PER_GROUP);
    assert!(parsed.truncated);
}

#[test]
fn mmkv_bounds_a_large_value() {
    let value = "🙂".repeat(AppDataLimits::MAXIMUM_CELL_BYTES);
    let body = mmkv_entry("large", &protobuf_string(&value));
    let parsed = AndroidAppDataMmkvReader::parse(&mmkv_file(&body)).unwrap();
    assert_bounded(&parsed.entries[0]);
    assert!(parsed.truncated);
}
