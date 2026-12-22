//! Dates inside encoded models are seconds since 2001-01-01T00:00:00Z.

use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Deserializer, Serializer, de::Error};

const REFERENCE_UNIX_SECONDS: f64 = 978_307_200.0;

fn seconds_since_reference(date: SystemTime) -> f64 {
    let unix = match date.duration_since(UNIX_EPOCH) {
        Ok(after) => after.as_secs_f64(),
        Err(before) => -before.duration().as_secs_f64(),
    };
    unix - REFERENCE_UNIX_SECONDS
}

fn from_seconds_since_reference(seconds: f64) -> Option<SystemTime> {
    let unix = seconds + REFERENCE_UNIX_SECONDS;
    let span = Duration::try_from_secs_f64(unix.abs()).ok()?;
    if unix < 0.0 {
        UNIX_EPOCH.checked_sub(span)
    } else {
        UNIX_EPOCH.checked_add(span)
    }
}

pub(crate) mod required {
    use super::*;

    pub fn serialize<S: Serializer>(date: &SystemTime, serializer: S) -> Result<S::Ok, S::Error> {
        let seconds = seconds_since_reference(*date);
        if seconds.fract() == 0.0 && seconds.abs() < 9.0e15 {
            serializer.serialize_i64(seconds as i64)
        } else {
            serializer.serialize_f64(seconds)
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<SystemTime, D::Error> {
        from_seconds_since_reference(f64::deserialize(deserializer)?)
            .ok_or_else(|| D::Error::custom("date out of range"))
    }
}

pub(crate) mod optional {
    use super::*;

    pub fn serialize<S: Serializer>(
        date: &Option<SystemTime>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        match date {
            Some(date) => super::required::serialize(date, serializer),
            None => serializer.serialize_none(),
        }
    }

    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<SystemTime>, D::Error> {
        Option::<f64>::deserialize(deserializer)?
            .map(|seconds| {
                from_seconds_since_reference(seconds)
                    .ok_or_else(|| D::Error::custom("date out of range"))
            })
            .transpose()
    }
}
