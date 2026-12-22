//! Wall-clock dates the way the files and certificates of remote access write them.
//!
//! Intervals between two dates are signed seconds, as a date minus another is: a clock set back
//! gives a negative one, never an error.

use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use time::OffsetDateTime;

/// The wall clock: certificate validity, pairing windows and the dates kept on disk follow it.
/// Injected so a test sets the date.
pub type WallClock = Arc<dyn Fn() -> SystemTime + Send + Sync>;

/// The system's wall clock.
pub fn system_wall_clock() -> WallClock {
    Arc::new(SystemTime::now)
}

/// `later` minus `earlier`, in seconds; negative when `later` comes first.
pub(crate) fn interval(later: SystemTime, earlier: SystemTime) -> f64 {
    match later.duration_since(earlier) {
        Ok(after) => after.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    }
}

/// `date` moved by `seconds`, which may be negative.
pub(crate) fn adding(date: SystemTime, seconds: f64) -> SystemTime {
    let span = Duration::from_secs_f64(seconds.abs());
    if seconds >= 0.0 {
        date.checked_add(span).unwrap_or(date)
    } else {
        date.checked_sub(span).unwrap_or(date)
    }
}

/// Seconds since 1970, signed.
pub(crate) fn unix_seconds(date: SystemTime) -> f64 {
    interval(date, UNIX_EPOCH)
}

pub(crate) fn from_unix_seconds(seconds: f64) -> SystemTime {
    adding(UNIX_EPOCH, seconds)
}

/// Seconds from 1970 to 2001-01-01, the reference date a date is kept relative to when it is
/// written as a plain number.
const REFERENCE_DATE_UNIX_SECONDS: f64 = 978_307_200.0;

pub(crate) fn reference_seconds(date: SystemTime) -> f64 {
    unix_seconds(date) - REFERENCE_DATE_UNIX_SECONDS
}

pub(crate) fn from_reference_seconds(seconds: f64) -> SystemTime {
    from_unix_seconds(seconds + REFERENCE_DATE_UNIX_SECONDS)
}

/// The whole second a date names on a certificate: the nearest one, halves away from zero.
pub(crate) fn certificate_seconds(date: SystemTime) -> i64 {
    unix_seconds(date).round() as i64
}

/// `2026-12-22T09:30:00Z`: whole seconds, the fraction dropped.
pub(crate) fn iso8601(date: SystemTime) -> String {
    let seconds = unix_seconds(date).floor() as i64;
    match OffsetDateTime::from_unix_timestamp(seconds) {
        Ok(moment) => format!(
            "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
            moment.year(),
            u8::from(moment.month()),
            moment.day(),
            moment.hour(),
            moment.minute(),
            moment.second()
        ),
        // Out of the calendar's range: the epoch, as nothing sensible is left to write.
        Err(_) => "1970-01-01T00:00:00Z".to_owned(),
    }
}

/// Reads `2026-12-22T09:30:00Z` or with an offset (`+01:00`); a fraction of a second is not
/// part of the format and makes the text unreadable.
pub(crate) fn parse_iso8601(text: &str) -> Option<SystemTime> {
    let bytes = text.as_bytes();
    if bytes.len() < 20 {
        return None;
    }
    let number = |range: std::ops::Range<usize>| -> Option<i64> {
        let part = text.get(range)?;
        if part.bytes().all(|byte| byte.is_ascii_digit()) { part.parse().ok() } else { None }
    };
    if bytes[4] != b'-' || bytes[7] != b'-' || !matches!(bytes[10], b'T' | b't') || bytes[13] != b':' || bytes[16] != b':'
    {
        return None;
    }
    let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
    let (hour, minute, second) = (number(11..13)?, number(14..16)?, number(17..19)?);
    let offset_seconds = match &text[19..] {
        "Z" | "z" => 0,
        zone if zone.len() == 6 && matches!(zone.as_bytes()[0], b'+' | b'-') && zone.as_bytes()[3] == b':' => {
            let hours = number(20..22)?;
            let minutes = number(23..25)?;
            let magnitude = hours * 3600 + minutes * 60;
            if zone.starts_with('-') { -magnitude } else { magnitude }
        }
        _ => return None,
    };
    let month = time::Month::try_from(u8::try_from(month).ok()?).ok()?;
    let date = time::Date::from_calendar_date(i32::try_from(year).ok()?, month, u8::try_from(day).ok()?).ok()?;
    let clock = time::Time::from_hms(u8::try_from(hour).ok()?, u8::try_from(minute).ok()?, u8::try_from(second).ok()?)
        .ok()?;
    let moment = date.with_time(clock).assume_utc();
    Some(from_unix_seconds((moment.unix_timestamp() - offset_seconds) as f64))
}

/// A certificate's validity bound: UTCTime from 1950 through 2049, GeneralizedTime otherwise.
pub(crate) fn certificate_time(seconds: i64) -> Option<(u8, String)> {
    let moment = OffsetDateTime::from_unix_timestamp(seconds).ok()?;
    let year = moment.year();
    let rest = format!(
        "{:02}{:02}{:02}{:02}{:02}Z",
        u8::from(moment.month()),
        moment.day(),
        moment.hour(),
        moment.minute(),
        moment.second()
    );
    if (1950..2050).contains(&year) {
        Some((crate::support::der::UTC_TIME, format!("{:02}{rest}", year % 100)))
    } else if (0..=9999).contains(&year) {
        Some((crate::support::der::GENERALIZED_TIME, format!("{year:04}{rest}")))
    } else {
        None
    }
}

/// Serde for a date written as ISO 8601 whole seconds (`2026-12-22T09:30:00Z`).
pub(crate) mod iso8601_date {
    use serde::{Deserialize, Deserializer, Serializer};
    use std::time::SystemTime;

    pub(crate) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&super::iso8601(*date))
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        super::parse_iso8601(&text).ok_or_else(|| serde::de::Error::custom("expected an ISO 8601 date"))
    }
}

/// [`iso8601_date`] for an optional date: absent and `null` are both no date.
pub(crate) mod optional_iso8601_date {
    use serde::{Deserialize, Deserializer, Serializer};
    use std::time::SystemTime;

    pub(crate) fn serialize<S: Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => serializer.serialize_str(&super::iso8601(*date)),
            None => serializer.serialize_none(),
        }
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
        match Option::<String>::deserialize(deserializer)? {
            Some(text) => super::parse_iso8601(&text)
                .map(Some)
                .ok_or_else(|| serde::de::Error::custom("expected an ISO 8601 date")),
            None => Ok(None),
        }
    }
}

/// Serde for a date written as a number: seconds since 2001-01-01.
pub(crate) mod reference_date {
    use serde::{Deserialize, Deserializer, Serializer};
    use std::time::SystemTime;

    pub(crate) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_f64(super::reference_seconds(*date))
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        Ok(super::from_reference_seconds(f64::deserialize(deserializer)?))
    }
}

/// [`reference_date`] for an optional date.
pub(crate) mod optional_reference_date {
    use serde::{Deserialize, Deserializer, Serializer};
    use std::time::SystemTime;

    pub(crate) fn serialize<S: Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => serializer.serialize_f64(super::reference_seconds(*date)),
            None => serializer.serialize_none(),
        }
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
        Ok(Option::<f64>::deserialize(deserializer)?.map(super::from_reference_seconds))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn iso8601_drops_the_fraction_and_reads_offsets() {
        let date = from_unix_seconds(1_800_000_000.75);
        assert_eq!(iso8601(date), "2027-01-15T08:00:00Z");
        assert_eq!(parse_iso8601("2027-01-15T08:00:00Z"), Some(from_unix_seconds(1_800_000_000.0)));
        assert_eq!(parse_iso8601("2027-01-15T09:00:00+01:00"), Some(from_unix_seconds(1_800_000_000.0)));
        assert_eq!(parse_iso8601("2027-01-15T08:00:00.5Z"), None);
        assert_eq!(parse_iso8601("2027-13-15T08:00:00Z"), None);
    }

    #[test]
    fn certificate_times_switch_to_generalized_from_2050() {
        assert_eq!(certificate_time(1_800_000_000), Some((crate::support::der::UTC_TIME, "270115080000Z".to_owned())));
        let after = certificate_time(2_556_144_000).unwrap();
        assert_eq!(after, (crate::support::der::GENERALIZED_TIME, "20510101000000Z".to_owned()));
    }

    #[test]
    fn certificate_seconds_round_to_the_nearest() {
        assert_eq!(certificate_seconds(from_unix_seconds(10.5)), 11);
        assert_eq!(certificate_seconds(from_unix_seconds(10.49)), 10);
    }

    #[test]
    fn intervals_are_signed() {
        let earlier = from_unix_seconds(100.0);
        let later = from_unix_seconds(160.0);
        assert_eq!(interval(later, earlier), 60.0);
        assert_eq!(interval(earlier, later), -60.0);
        assert_eq!(adding(later, -60.0), earlier);
    }
}
