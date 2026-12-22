//! The JSON files the location stores keep: compact, keys sorted, dates in whole seconds, and
//! replaced atomically.

use serde::Serialize;
use serde_json::{Map, Value};
use std::io::{self, Write};
use std::path::Path;

/// Numbers as the files spell them: an integral value has no fraction, and a very small one uses
/// a signed exponent of at least two digits.
struct Numbers;

impl serde_json::ser::Formatter for Numbers {
    fn write_f64<W: ?Sized + Write>(&mut self, writer: &mut W, value: f64) -> io::Result<()> {
        if value != 0.0 && value.abs() < 1e-4 {
            let text = format!("{value:e}");
            let (mantissa, exponent) = text.split_once('e').unwrap_or((&text, "0"));
            let exponent: i32 = exponent.parse().unwrap_or(0);
            return write!(writer, "{mantissa}e-{:02}", exponent.unsigned_abs());
        }
        if value.fract() == 0.0 && value.abs() < 9_007_199_254_740_992.0 {
            return write!(writer, "{value:.0}");
        }
        write!(writer, "{value}")
    }
}

fn sorted(value: Value) -> Value {
    match value {
        Value::Object(object) => {
            let mut entries: Vec<(String, Value)> = object.into_iter().collect();
            entries.sort_by(|a, b| a.0.cmp(&b.0));
            Value::Object(entries.into_iter().map(|(key, value)| (key, sorted(value))).collect::<Map<_, _>>())
        }
        Value::Array(items) => Value::Array(items.into_iter().map(sorted).collect()),
        other => other,
    }
}

pub(crate) fn encode(value: &impl Serialize) -> Result<Vec<u8>, serde_json::Error> {
    let value = sorted(serde_json::to_value(value)?);
    let mut data = Vec::new();
    value.serialize(&mut serde_json::Serializer::with_formatter(&mut data, Numbers))?;
    Ok(data)
}

/// Creates the folder, writes a sibling temporary file and renames it over `path`.
pub(crate) fn write_atomically(path: &Path, data: &[u8]) -> io::Result<()> {
    let directory = path.parent().filter(|parent| !parent.as_os_str().is_empty());
    if let Some(directory) = directory {
        std::fs::create_dir_all(directory)?;
    }
    let mut name = std::ffi::OsString::from(".");
    name.push(path.file_name().unwrap_or_default());
    name.push(format!(".{}.tmp", uuid::Uuid::new_v4()));
    let temporary = path.with_file_name(name);
    let written = (|| {
        let mut file = std::fs::File::create_new(&temporary)?;
        file.write_all(data)?;
        file.sync_all()?;
        std::fs::rename(&temporary, path)
    })();
    if written.is_err()
        && let Err(error) = std::fs::remove_file(&temporary)
        && error.kind() != io::ErrorKind::NotFound
    {
        crate::location_places_models::LOG.debug(
            "A temporary location file was not removed after a failed write",
            &[("cause", trail_logging::LogValue::error(&error))],
        );
    }
    written
}

/// `Date` fields as ISO 8601 in UTC without fractions.
pub(crate) mod iso8601 {
    use serde::{Deserialize, Deserializer, Serializer};
    use time::OffsetDateTime;
    use time::format_description::well_known::Rfc3339;

    pub(crate) fn serialize<S: Serializer>(date: &OffsetDateTime, serializer: S) -> Result<S::Ok, S::Error> {
        let whole = date
            .to_offset(time::UtcOffset::UTC)
            .replace_nanosecond(0)
            .map_err(serde::ser::Error::custom)?;
        serializer.serialize_str(&whole.format(&Rfc3339).map_err(serde::ser::Error::custom)?)
    }

    pub(crate) fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<OffsetDateTime, D::Error> {
        let text = String::deserialize(deserializer)?;
        if text.contains('.') {
            return Err(serde::de::Error::custom("Expected date string to be ISO8601-formatted."));
        }
        OffsetDateTime::parse(&text, &Rfc3339)
            .map_err(|_| serde::de::Error::custom("Expected date string to be ISO8601-formatted."))
    }
}
