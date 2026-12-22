use std::io::Cursor;

use plist::{Dictionary, Value};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::native::property_list_as_xml;

/// A property list in any format: binary, XML or old-style ASCII (what `simctl listapps` prints).
/// An unparsable one is logged.
pub(crate) fn parse(data: &[u8]) -> Option<Value> {
    let start = data.iter().position(|byte| !byte.is_ascii_whitespace()).unwrap_or(0);
    let tagged = data.starts_with(b"bplist00")
        || [&b"<?xml"[..], b"<!DOCTYPE", b"<plist"].iter().any(|tag| data[start..].starts_with(tag));
    let xml;
    let data = if tagged {
        data
    } else {
        xml = property_list_as_xml(data)?;
        &xml
    };
    match Value::from_reader(Cursor::new(data)) {
        Ok(value) => Some(value),
        Err(error) => {
            LOG.debug("Could not parse a property list", &[("cause", LogValue::error(&error))]);
            None
        }
    }
}

pub(crate) fn parse_dictionary(data: &[u8]) -> Option<Dictionary> {
    parse(data)?.into_dictionary()
}

pub(crate) fn string<'a>(dictionary: &'a Dictionary, key: &str) -> Option<&'a str> {
    dictionary.get(key).and_then(Value::as_string)
}

/// The array at `key` when every element of it is a string.
pub(crate) fn strings<'a>(dictionary: &'a Dictionary, key: &str) -> Option<Vec<&'a str>> {
    dictionary.get(key)?.as_array()?.iter().map(Value::as_string).collect()
}

pub(crate) fn dictionary<'a>(dictionary: &'a Dictionary, key: &str) -> Option<&'a Dictionary> {
    dictionary.get(key).and_then(Value::as_dictionary)
}
