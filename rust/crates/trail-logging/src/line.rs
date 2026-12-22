//! The text of one line in a Trail log file:
//!
//! ```text
//! 2026-11-20T12:00:00.123Z notice  daemon[4242] runtime.session: Session retiring
//! ```
//!
//! UTC with milliseconds, so lines of different processes sort together. A message that spans lines
//! keeps them, each continuation indented by a tab: a line that starts with a timestamp is always
//! the start of an entry.

use crate::{LogEntry, LogLevel};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn format_line(entry: &LogEntry, process: &str, process_id: u32) -> String {
    let message = if entry.message.contains(['\n', '\r']) {
        entry.message.replace("\r\n", "\n").split(['\n', '\r']).collect::<Vec<_>>().join("\n\t")
    } else {
        entry.message.clone()
    };
    format!(
        "{} {:<7} {process}[{process_id}] {}: {message}\n",
        timestamp(entry.date),
        entry.level.name(),
        entry.category
    )
}

/// The level of a line this module wrote, or `None` for a continuation or foreign line.
pub fn level_of_line(line: &str) -> Option<LogLevel> {
    let mut fields = line.split(' ').filter(|field| !field.is_empty());
    let date = fields.next()?;
    let level = fields.next()?;
    if date.len() != 24 || !date.ends_with('Z') {
        return None;
    }
    LogLevel::from_name(level)
}

/// ISO 8601, UTC, milliseconds. Computed by hand: this runs for every debug line of every process.
pub fn timestamp(date: SystemTime) -> String {
    let milliseconds = match date.duration_since(UNIX_EPOCH) {
        Ok(after) => i64::try_from(after.as_millis()).unwrap_or(i64::MAX),
        // Rounded down, away from 1970.
        Err(before) => -i64::try_from(before.duration().as_nanos().div_ceil(1_000_000)).unwrap_or(i64::MAX),
    };
    let millisecond = milliseconds.rem_euclid(1_000);
    let seconds = milliseconds.div_euclid(1_000);
    let second_of_day = seconds.rem_euclid(86_400);
    let days = seconds.div_euclid(86_400);

    // Civil date from days since 1970-01-01 (Howard Hinnant's algorithm).
    let shifted = days + 719_468;
    let era = shifted.div_euclid(146_097);
    let day_of_era = shifted.rem_euclid(146_097);
    let year_of_era = (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_index = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_index + 2) / 5 + 1;
    let month = if month_index < 10 { month_index + 3 } else { month_index - 9 };
    let year = year_of_era + era * 400 + i64::from(month <= 2);

    format!(
        "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{millisecond:03}Z",
        second_of_day / 3_600,
        second_of_day / 60 % 60,
        second_of_day % 60
    )
}
