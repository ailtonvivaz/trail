//! The three ways the documents on disk write an instant.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Deserializer, Serializer};
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

/// Seconds from 1970 to 2001, the origin of the documents that write an instant as a number.
const REFERENCE_DATE_SECONDS: f64 = 978_307_200.0;

/// Seconds since 1970, negative before it.
pub(crate) fn unix_seconds(date: SystemTime) -> f64 {
    match date.duration_since(UNIX_EPOCH) {
        Ok(after) => after.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    }
}

pub(crate) fn from_unix_seconds(seconds: f64) -> SystemTime {
    let span = Duration::try_from_secs_f64(seconds.abs()).unwrap_or(Duration::MAX);
    let date = if seconds < 0.0 { UNIX_EPOCH.checked_sub(span) } else { UNIX_EPOCH.checked_add(span) };
    date.unwrap_or(UNIX_EPOCH)
}

fn parse(text: &str) -> Option<SystemTime> {
    OffsetDateTime::parse(text, &Rfc3339).ok().map(SystemTime::from)
}

/// ISO 8601 in UTC with whole seconds; a reader refuses fractions.
pub(crate) mod iso8601 {
    use super::*;

    pub(crate) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        let whole = OffsetDateTime::from(*date).replace_nanosecond(0).map_err(serde::ser::Error::custom)?;
        serializer.serialize_str(&whole.format(&Rfc3339).map_err(serde::ser::Error::custom)?)
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        parse(&text)
            .filter(|_| !text.contains('.'))
            .ok_or_else(|| serde::de::Error::custom("Expected date string to be ISO8601-formatted."))
    }
}

/// Seconds since 2001 as a number.
pub(crate) mod reference_date {
    use super::*;

    pub(crate) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_f64(unix_seconds(*date) - REFERENCE_DATE_SECONDS)
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        Ok(from_unix_seconds(f64::deserialize(deserializer)? + REFERENCE_DATE_SECONDS))
    }

    pub(crate) mod optional {
        use super::*;

        pub(crate) fn serialize<S: Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
            match date {
                Some(date) => super::serialize(date, serializer),
                None => serializer.serialize_none(),
            }
        }

        pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
            let seconds = Option::<f64>::deserialize(deserializer)?;
            Ok(seconds.map(|seconds| from_unix_seconds(seconds + REFERENCE_DATE_SECONDS)))
        }
    }
}

/// RFC 3339 with milliseconds; a reader also takes whole seconds.
pub(crate) mod milliseconds {
    use std::time::SystemTime;

    use serde::{Deserialize, Deserializer, Serializer};

    pub(crate) fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&trail_diagnostics::dates::format(*date))
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        trail_diagnostics::dates::parse(&text).ok_or_else(|| serde::de::Error::custom("invalid date"))
    }
}

pub(crate) mod optional_milliseconds {
    use std::time::SystemTime;

    use serde::{Deserialize, Deserializer, Serializer};

    pub(crate) fn serialize<S: Serializer>(date: &Option<SystemTime>, serializer: S) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => super::milliseconds::serialize(date, serializer),
            None => serializer.serialize_none(),
        }
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Option<SystemTime>, D::Error> {
        let text = Option::<String>::deserialize(deserializer)?;
        text.map(|text| {
            trail_diagnostics::dates::parse(&text).ok_or_else(|| serde::de::Error::custom("invalid date"))
        })
        .transpose()
    }
}

/// The same number `reference_date` writes, for values compared exactly against a document.
pub(crate) fn seconds_since_2001(date: SystemTime) -> f64 {
    unix_seconds(date) - REFERENCE_DATE_SECONDS
}
