//! Reading a client's JSON message the way the daemon's other clients expect it to be read: of two
//! fields with one name the first counts, an integer field takes any number that is exactly that
//! integer (`1.0`, `1e2`), and a field that is absent or `null` is simply not there.

use std::fmt;

use serde::de::{Deserialize, DeserializeOwned, Deserializer, IgnoredAny, MapAccess, Visitor};
use serde_json::Value;
use serde_json::value::RawValue;

/// The message does not have the shape it should.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct InboundShapeError;

impl fmt::Display for InboundShapeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("The message does not have the expected shape.")
    }
}

impl std::error::Error for InboundShapeError {}

type Shaped<T> = Result<T, InboundShapeError>;

/// A JSON object whose fields are read on demand.
pub struct InboundObject<'a> {
    fields: Vec<(String, &'a RawValue)>,
}

impl<'a> InboundObject<'a> {
    /// The object `text` holds; anything else is a shape error.
    pub fn parse(text: &'a str) -> Shaped<Self> {
        serde_json::from_str(text).map_err(|_| InboundShapeError)
    }

    fn raw(&self, key: &str) -> Option<&'a RawValue> {
        self.fields.iter().find(|(name, _)| name == key).map(|(_, raw)| *raw)
    }

    /// The field's raw value, `None` when absent or `null`.
    fn present(&self, key: &str) -> Option<&'a RawValue> {
        self.raw(key).filter(|raw| raw.get() != "null")
    }

    pub fn string(&self, key: &str) -> Shaped<Option<String>> {
        self.present(key).map(|raw| serde_json::from_str(raw.get()).map_err(|_| InboundShapeError)).transpose()
    }

    pub fn required_string(&self, key: &str) -> Shaped<String> {
        self.string(key)?.ok_or(InboundShapeError)
    }

    pub fn unsigned(&self, key: &str) -> Shaped<Option<u64>> {
        self.present(key)
            .map(|raw| exact_integer(raw.get()).and_then(|value| u64::try_from(value).ok()).ok_or(InboundShapeError))
            .transpose()
    }

    pub fn signed(&self, key: &str) -> Shaped<Option<i64>> {
        self.present(key)
            .map(|raw| exact_integer(raw.get()).and_then(|value| i64::try_from(value).ok()).ok_or(InboundShapeError))
            .transpose()
    }

    pub fn required_signed(&self, key: &str) -> Shaped<i64> {
        self.signed(key)?.ok_or(InboundShapeError)
    }

    pub fn object(&self, key: &str) -> Shaped<Option<InboundObject<'a>>> {
        self.present(key).map(|raw| Self::parse(raw.get())).transpose()
    }

    /// An object whose every value is text, in the order its names first appear.
    pub fn string_map(&self, key: &str) -> Shaped<Option<Vec<(String, String)>>> {
        let Some(object) = self.object(key)? else { return Ok(None) };
        let mut entries = Vec::with_capacity(object.fields.len());
        for (name, raw) in &object.fields {
            let value: String = serde_json::from_str(raw.get()).map_err(|_| InboundShapeError)?;
            entries.push((name.clone(), value));
        }
        Ok(Some(entries))
    }
}

/// `text` read as `T` the way [`InboundObject`] reads a message, at every depth: of two fields with
/// one name the first counts, and a number that is exactly an integer is that integer.
pub(crate) fn decode_inbound<T: DeserializeOwned>(text: &str) -> Shaped<T> {
    let raw: &RawValue = serde_json::from_str(text).map_err(|_| InboundShapeError)?;
    serde_json::from_value(normalized(raw)?).map_err(|_| InboundShapeError)
}

fn normalized(raw: &RawValue) -> Shaped<Value> {
    let text = raw.get();
    match text.trim_start().as_bytes().first() {
        Some(b'{') => {
            let object = InboundObject::parse(text)?;
            let mut fields = serde_json::Map::with_capacity(object.fields.len());
            for (name, value) in &object.fields {
                fields.insert(name.clone(), normalized(value)?);
            }
            Ok(Value::Object(fields))
        }
        Some(b'[') => {
            let items: Vec<&RawValue> = serde_json::from_str(text).map_err(|_| InboundShapeError)?;
            items.into_iter().map(normalized).collect::<Shaped<Vec<_>>>().map(Value::Array)
        }
        Some(b'-' | b'0'..=b'9') => {
            let integer = exact_integer(text);
            if let Some(value) = integer.and_then(|value| i64::try_from(value).ok()) {
                return Ok(Value::from(value));
            }
            if let Some(value) = integer.and_then(|value| u64::try_from(value).ok()) {
                return Ok(Value::from(value));
            }
            serde_json::from_str(text).map_err(|_| InboundShapeError)
        }
        _ => serde_json::from_str(text).map_err(|_| InboundShapeError),
    }
}

/// The integer a JSON number stands for exactly; `None` for anything else.
fn exact_integer(text: &str) -> Option<i128> {
    let digits = text.strip_prefix('-').unwrap_or(text);
    if digits.is_empty() || !digits.bytes().next().is_some_and(|byte| byte.is_ascii_digit()) {
        return None;
    }
    if digits.bytes().all(|byte| byte.is_ascii_digit())
        && let Ok(value) = text.parse::<i128>()
    {
        return Some(value);
    }
    let value: f64 = text.parse().ok()?;
    // Every integer this far from zero is outside the 64-bit range the callers accept.
    let limit = 18_446_744_073_709_551_616.0_f64;
    if !value.is_finite() || value.fract() != 0.0 || value.abs() >= limit {
        return None;
    }
    // `value` is integral and below 2^64 in magnitude, so the conversion is exact.
    #[allow(clippy::cast_possible_truncation)]
    Some(value as i128)
}

impl<'de: 'a, 'a> Deserialize<'de> for InboundObject<'a> {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct ObjectVisitor;

        impl<'de> Visitor<'de> for ObjectVisitor {
            type Value = InboundObject<'de>;

            fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
                formatter.write_str("a JSON object")
            }

            fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Self::Value, A::Error> {
                let mut fields: Vec<(String, &'de RawValue)> = Vec::new();
                while let Some(key) = map.next_key::<String>()? {
                    if fields.iter().any(|(name, _)| *name == key) {
                        map.next_value::<IgnoredAny>()?;
                    } else {
                        let raw: &'de RawValue = map.next_value()?;
                        fields.push((key, raw));
                    }
                }
                Ok(InboundObject { fields })
            }
        }

        deserializer.deserialize_map(ObjectVisitor)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_whole_message_is_read_with_the_same_rules_at_every_depth() {
        #[derive(serde::Deserialize, Debug, PartialEq)]
        #[serde(deny_unknown_fields)]
        struct Inner {
            id: i32,
            x: f64,
        }
        #[derive(serde::Deserialize, Debug, PartialEq)]
        #[serde(deny_unknown_fields)]
        struct Message {
            r#type: String,
            sequence: u64,
            contacts: Vec<Inner>,
            watch: Option<bool>,
        }
        let message: Message = decode_inbound(
            r#" {"type":"a","type":"b","sequence":1e2,"contacts":[{"id":2.0,"x":1,"x":"no"},{"id":-0,"x":0.5}],"watch":null} "#,
        )
        .unwrap();
        assert_eq!(
            message,
            Message {
                r#type: "a".into(),
                sequence: 100,
                contacts: vec![Inner { id: 2, x: 1.0 }, Inner { id: 0, x: 0.5 }],
                watch: None,
            }
        );
        assert_eq!(decode_inbound::<u64>("18446744073709551615"), Ok(u64::MAX));
        assert_eq!(decode_inbound::<u64>("1.5"), Err(InboundShapeError));
        assert_eq!(
            decode_inbound::<Message>(r#"{"type":"a","sequence":1,"contacts":[],"extra":1}"#),
            Err(InboundShapeError)
        );
        assert_eq!(decode_inbound::<Message>(r#"{"type":"a"} x"#), Err(InboundShapeError));
    }

    #[test]
    fn the_first_of_two_fields_counts_and_the_second_is_not_read() {
        let object = InboundObject::parse(r#"{"type":"observe.ping","type":5,"id":"a"}"#).unwrap();
        assert_eq!(object.required_string("type").unwrap(), "observe.ping");
        assert_eq!(object.string("id").unwrap(), Some("a".into()));
        assert_eq!(object.string("missing").unwrap(), None);
    }

    #[test]
    fn integers_take_any_number_that_is_exactly_an_integer() {
        let object = InboundObject::parse(
            r#"{"a":1.0,"b":1e2,"c":1.5,"d":-1,"e":"1","f":null,"g":18446744073709551615,"h":18446744073709551616,"i":-0}"#,
        )
        .unwrap();
        assert_eq!(object.unsigned("a").unwrap(), Some(1));
        assert_eq!(object.unsigned("b").unwrap(), Some(100));
        assert!(object.unsigned("c").is_err());
        assert!(object.unsigned("d").is_err());
        assert_eq!(object.signed("d").unwrap(), Some(-1));
        assert!(object.unsigned("e").is_err());
        assert_eq!(object.unsigned("f").unwrap(), None);
        assert_eq!(object.unsigned("g").unwrap(), Some(u64::MAX));
        assert!(object.unsigned("h").is_err());
        assert_eq!(object.unsigned("i").unwrap(), Some(0));
    }

    #[test]
    fn only_an_object_is_an_object() {
        assert!(InboundObject::parse("[]").is_err());
        assert!(InboundObject::parse(r#"{"a":1} x"#).is_err());
        let object = InboundObject::parse(r#"{"params":{"a":"1","a":"2","b":"3"},"bad":{"a":1}}"#).unwrap();
        assert_eq!(
            object.string_map("params").unwrap(),
            Some(vec![("a".into(), "1".into()), ("b".into(), "3".into())])
        );
        assert!(object.string_map("bad").is_err());
    }
}
