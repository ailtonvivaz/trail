//! Maps what the device's `os_trace_relay` delivers to Trail's neutral log model.

use std::collections::BTreeMap;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::Value;
use trail_diagnostics::{LogEntry, LogSeverity, dates};
use trail_ios_device_contracts::IosDeviceLogEntry;
use trail_logging::LogValue;

use crate::IosDeviceToolsLog;

pub struct IosDeviceLogRecordMapper;

impl IosDeviceLogRecordMapper {
    /// The text the device redacts dynamic values to when the app is not signed for development.
    pub const PRIVATE_MARKER: &'static str = "<private>";

    pub fn entry(record: &IosDeviceLogEntry) -> LogEntry {
        let present = |value: &Option<String>| value.clone().filter(|text| !text.is_empty());
        let process = Some(record.process.clone()).filter(|text| !text.is_empty());
        let subsystem = present(&record.subsystem);
        let category = present(&record.category);
        let mut entry = LogEntry::new(Self::raw(record), Self::severity(&record.level), record.message.clone());
        entry.source_timestamp = Some(dates::format(Self::timestamp(record.timestamp_micros)));
        entry.source_level = Some(record.level.clone());
        entry.tag = subsystem.clone().or_else(|| category.clone()).or_else(|| process.clone());
        entry.process = process;
        entry.subsystem = subsystem;
        entry.category = category;
        entry.process_id = Some(i64::from(record.pid));
        entry.thread_id = Some(i64::try_from(record.thread_id).unwrap_or(i64::MAX));
        entry
    }

    pub fn severity(level: &str) -> LogSeverity {
        match level {
            "fault" => LogSeverity::Critical,
            "error" => LogSeverity::Error,
            "notice" => LogSeverity::Notice,
            "info" => LogSeverity::Info,
            "debug" => LogSeverity::Debug,
            _ => LogSeverity::Unknown,
        }
    }

    /// Whether the device redacted a dynamic value of this entry.
    pub fn is_redacted(entry: &LogEntry) -> bool {
        entry.message.contains(Self::PRIVATE_MARKER)
    }

    fn timestamp(micros: i64) -> SystemTime {
        let span = Duration::from_micros(micros.unsigned_abs());
        let moved = if micros < 0 { UNIX_EPOCH.checked_sub(span) } else { UNIX_EPOCH.checked_add(span) };
        moved.unwrap_or(UNIX_EPOCH)
    }

    /// The entry as one JSON line: the device sends binary packets, so the "raw" record is what the
    /// relay decoded, with stable key order and `/` escaped.
    fn raw(record: &IosDeviceLogEntry) -> String {
        let text = serde_json::to_value(record).and_then(|value| {
            let sorted: BTreeMap<String, Value> = serde_json::from_value(value)?;
            serde_json::to_string(&sorted)
        });
        match text {
            // A `/` only occurs inside a JSON string, where the escape means the same.
            Ok(text) => text.replace('/', "\\/"),
            // A value of plain fields cannot fail; if it ever does, the message is still the entry.
            Err(error) => {
                IosDeviceToolsLog::LOGS.debug(
                    "a device log entry could not be re-encoded as its raw line",
                    &[("error", LogValue::error(&error))],
                );
                record.message.clone()
            }
        }
    }
}
