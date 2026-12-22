//! The few reads of a property list the artifact needs.

use std::io::Cursor;

use plist::{Dictionary, Value};

pub(crate) fn parse_dictionary(data: &[u8]) -> Option<Dictionary> {
    match Value::from_reader(Cursor::new(data)) {
        Ok(value) => value.into_dictionary(),
        Err(error) => {
            trail_ios_toolchain::LOG
                .debug("property list not parsed", &[("error", trail_logging::LogValue::error(&error))]);
            None
        }
    }
}

pub(crate) fn string(dictionary: &Dictionary, key: &str) -> Option<String> {
    dictionary.get(key).and_then(Value::as_string).map(str::to_owned)
}

/// An array of strings; empty when the key is absent or any element is not a string.
pub(crate) fn strings(dictionary: &Dictionary, key: &str) -> Vec<String> {
    dictionary
        .get(key)
        .and_then(Value::as_array)
        .and_then(|values| values.iter().map(|value| value.as_string().map(str::to_owned)).collect::<Option<Vec<_>>>())
        .unwrap_or_default()
}
