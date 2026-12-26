//! Dates inside observation payloads. REST writes a contract `date-time` as text; the observation
//! channel writes it as seconds since 2001-01-01, a number, and its clients read nothing else there.

use std::borrow::Cow;

use serde_json::Value;
use time::OffsetDateTime;
use time::format_description::well_known::Rfc3339;

/// The contract's `date-time` fields. No observation payload uses one of these names for a text
/// that is not a date. The microphone's events have a `timestamp` that is a number: their topic is not
/// read through here.
const DATE_FIELDS: [&str; 23] = [
    "addedAt",
    "capturedAt",
    "certificateExpiresAt",
    "coverageStart",
    "createdAt",
    "customTime",
    "decidedAt",
    "deviceTime",
    "endedAt",
    "expiresAt",
    "finishedAt",
    "installedAt",
    "lastSeenAt",
    "lastUsedAt",
    "occurredAt",
    "pairedAt",
    "pausedUntil",
    "raisedAt",
    "requestedAt",
    "since",
    "startedAt",
    "timestamp",
    "updatedAt",
];

/// 2001-01-01T00:00:00Z in Unix seconds.
const REFERENCE_DATE: i64 = 978_307_200;

/// Rewrites the date texts of a payload as the numbers the channel carries.
pub fn write_as_numbers(payload: &mut Value) {
    each_date(payload, &mut |date| {
        let Some(instant) = date.as_str().and_then(|text| OffsetDateTime::parse(text, &Rfc3339).ok()) else { return };
        let whole = instant.unix_timestamp() - REFERENCE_DATE;
        *date = match instant.nanosecond() {
            0 => Value::from(whole),
            fraction => Value::from(whole as f64 + f64::from(fraction) / 1e9),
        };
    });
}

/// The message with its date numbers as the texts the contract types read; the message itself when
/// it is not JSON, which its reader then reports.
pub fn read_as_texts(message: &str) -> Cow<'_, str> {
    let Ok(mut payload) = serde_json::from_str::<Value>(message) else { return Cow::Borrowed(message) };
    let mut changed = false;
    each_date(&mut payload, &mut |date| {
        let Some(seconds) = date.as_f64() else { return };
        let nanoseconds = ((seconds + REFERENCE_DATE as f64) * 1e6).round() as i128 * 1_000;
        let text = OffsetDateTime::from_unix_timestamp_nanos(nanoseconds).ok().and_then(|at| at.format(&Rfc3339).ok());
        if let Some(text) = text {
            *date = Value::String(text);
            changed = true;
        }
    });
    if changed { Cow::Owned(payload.to_string()) } else { Cow::Borrowed(message) }
}

fn each_date(value: &mut Value, change: &mut impl FnMut(&mut Value)) {
    match value {
        Value::Array(items) => items.iter_mut().for_each(|item| each_date(item, change)),
        Value::Object(fields) => {
            for (name, field) in fields {
                if DATE_FIELDS.contains(&name.as_str()) && !field.is_object() && !field.is_array() {
                    change(field);
                } else {
                    each_date(field, change);
                }
            }
        }
        _ => {}
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    #[test]
    fn a_date_travels_as_seconds_since_2001_and_comes_back() {
        let text = json!({ "value": { "clock": { "customTime": "2001-01-02T00:00:00Z" }, "items": [
            { "timestamp": "2001-01-01T00:00:01.5Z", "name": "2001-01-01T00:00:00Z" }, { "timestamp": null },
        ] } });
        let mut payload = text.clone();

        write_as_numbers(&mut payload);

        assert_eq!(
            payload,
            json!({ "value": { "clock": { "customTime": 86_400 }, "items": [
                { "timestamp": 1.5, "name": "2001-01-01T00:00:00Z" }, { "timestamp": null },
            ] } })
        );
        assert_eq!(serde_json::from_str::<Value>(&read_as_texts(&payload.to_string())).unwrap(), text);
    }

    /// The list above is every `date-time` the contract names.
    #[test]
    fn every_date_of_the_contract_is_listed() {
        let contract = include_str!("../../../../Contracts/openapi.yaml");
        let mut name = "";
        let mut listed: Vec<&str> = Vec::new();
        for line in contract.lines() {
            let field = line.trim_start();
            if line.len() - field.len() == 8
                && let Some((key, _)) = field.split_once(':')
            {
                name = key;
            }
            if line.contains("format: date-time") {
                listed.push(name);
            }
        }
        listed.sort_unstable();
        listed.dedup();
        assert_eq!(listed, DATE_FIELDS);
    }
}
