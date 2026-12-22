//! How instants are written: ISO 8601 in UTC with whole seconds (`2027-01-01T00:00:00Z`).

use serde::{Deserialize, Deserializer, Serializer};
use time::format_description::well_known::Rfc3339;
use time::{OffsetDateTime, UtcOffset};

pub fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
    let whole = date
        .to_offset(UtcOffset::UTC)
        .replace_nanosecond(0)
        .map_err(serde::ser::Error::custom)?;
    serializer.serialize_str(&whole.format(&Rfc3339).map_err(serde::ser::Error::custom)?)
}

pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
    let raw = String::deserialize(deserializer)?;
    OffsetDateTime::parse(&raw, &Rfc3339).map_err(serde::de::Error::custom)
}
