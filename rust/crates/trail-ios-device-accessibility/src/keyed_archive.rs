//! The `NSKeyedArchiver` subset the remote accessibility service uses.

use std::fmt;

use trail_base::shortest_decimal;

use crate::axp_messages::{AxpAttribute, AxpTranslationObject, AxpTranslatorResponse};
use crate::binary_plist::{BinaryPlist, BinaryPlistError, BinaryPlistValue};
use crate::keyed_archive_builder::KeyedArchiveBuilder;

#[derive(Debug, Clone, PartialEq)]
pub struct KeyedArchiveEntry {
    pub key: KeyedArchiveValue,
    pub value: KeyedArchiveValue,
}

impl KeyedArchiveEntry {
    pub fn new(key: KeyedArchiveValue, value: KeyedArchiveValue) -> Self {
        Self { key, value }
    }
}

/// A value read from (or written to) an `NSKeyedArchiver` graph.
#[derive(Debug, Clone, PartialEq)]
pub enum KeyedArchiveValue {
    Null,
    Bool(bool),
    Integer(i64),
    Real(f64),
    String(String),
    Data(Vec<u8>),
    Array(Vec<KeyedArchiveValue>),
    /// Keys are values: the service keys attribute dictionaries by integer.
    Dictionary(Vec<KeyedArchiveEntry>),
    Rect {
        x: f64,
        y: f64,
        width: f64,
        height: f64,
    },
    Point {
        x: f64,
        y: f64,
    },
    Object(AxpTranslationObject),
    Response(Box<AxpTranslatorResponse>),
    /// Any class the codec does not model, with its fields.
    Other {
        class_name: String,
        fields: Vec<KeyedArchiveField>,
    },
}

impl KeyedArchiveValue {
    pub fn integer_value(&self) -> Option<i64> {
        match self {
            Self::Integer(value) => Some(*value),
            Self::Real(value) => {
                let whole = value.trunc();
                // `i64::MAX as f64` is 2^63, one past the largest value that fits.
                (whole >= i64::MIN as f64 && whole < i64::MAX as f64).then_some(whole as i64)
            }
            Self::Bool(value) => Some(i64::from(*value)),
            _ => None,
        }
    }

    pub fn unsigned_value(&self) -> Option<u64> {
        self.integer_value().map(|value| value as u64)
    }

    pub fn bool_value(&self) -> Option<bool> {
        match self {
            Self::Bool(value) => Some(*value),
            Self::Integer(value) => Some(*value != 0),
            _ => None,
        }
    }

    pub fn string_value(&self) -> Option<&str> {
        match self {
            Self::String(value) => Some(value),
            _ => None,
        }
    }

    /// Text of a value attribute: strings as they are, numbers in decimal.
    pub fn text(&self) -> String {
        match self {
            Self::String(value) => value.clone(),
            Self::Integer(value) => value.to_string(),
            Self::Real(value) => real_text(*value),
            Self::Bool(value) => if *value { "1" } else { "0" }.to_owned(),
            _ => String::new(),
        }
    }

    /// Dictionary lookup by integer key (attribute numbers).
    pub fn value_for_integer_key(&self, key: i64) -> Option<&Self> {
        let Self::Dictionary(entries) = self else { return None };
        entries
            .iter()
            .find(|entry| !matches!(entry.key, Self::String(_)) && entry.key.integer_value() == Some(key))
            .map(|entry| &entry.value)
    }

    /// Dictionary lookup by string key.
    pub fn value_for_string_key(&self, key: &str) -> Option<&Self> {
        let Self::Dictionary(entries) = self else { return None };
        entries.iter().find(|entry| entry.key.string_value() == Some(key)).map(|entry| &entry.value)
    }

    pub fn value_for(&self, attribute: AxpAttribute) -> Option<&Self> {
        self.value_for_integer_key(attribute.raw_value())
    }
}

/// A real number as text, a whole one keeping its `.0`.
fn real_text(value: f64) -> String {
    if value.is_nan() {
        return "nan".to_owned();
    }
    if value.is_infinite() {
        return if value > 0.0 { "inf" } else { "-inf" }.to_owned();
    }
    let text = shortest_decimal(value);
    if text.contains(['.', 'e']) { text } else { format!("{text}.0") }
}

#[derive(Debug, Clone, PartialEq)]
pub struct KeyedArchiveField {
    pub name: String,
    pub value: KeyedArchiveValue,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum KeyedArchiveError {
    Plist(BinaryPlistError),
    Malformed(&'static str),
    TooDeep,
    /// Shared `UID`s expand into more objects than the archive's size allows.
    TooLarge,
}

impl fmt::Display for KeyedArchiveError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self, f)
    }
}

impl std::error::Error for KeyedArchiveError {}

const MAXIMUM_DEPTH: usize = 200;
/// Bound on the recursion through both `UID`s and inline containers, so that no archive can exhaust
/// the stack. An honest archive nests a few levels per `UID`.
const MAXIMUM_NESTING: usize = 1_000;

pub struct KeyedArchive;

impl KeyedArchive {
    pub fn decode(data: &[u8]) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        let plist = BinaryPlist::decode(data).map_err(KeyedArchiveError::Plist)?;
        let Some(BinaryPlistValue::Array(objects)) = plist.get("$objects") else {
            return Err(KeyedArchiveError::Malformed("no $objects"));
        };
        let Some(root) = plist.get("$top").and_then(|top| top.get("root")) else {
            return Err(KeyedArchiveError::Malformed("no root"));
        };
        let mut resolver = Resolver {
            objects,
            maximum_resolves: data.len().saturating_mul(4).max(4_096),
            depth: 0,
            nesting: 0,
            resolves: 0,
        };
        resolver.resolve(root)
    }

    /// Archives a value as the root of a keyed archive.
    pub fn encode(value: &KeyedArchiveValue) -> Vec<u8> {
        let mut builder = KeyedArchiveBuilder::new();
        let root = builder.add(value);
        builder.finish(root)
    }
}

struct Resolver<'a> {
    objects: &'a [BinaryPlistValue],
    /// Bound on the `UID`s resolved. The archiver shares objects by `UID`, so a shared subtree is
    /// expanded once per reference; an honest archive stays within a small multiple of its size,
    /// while objects referencing the next level twice would expand to 2^depth without ever passing
    /// the depth bound.
    maximum_resolves: usize,
    depth: usize,
    nesting: usize,
    resolves: usize,
}

impl<'a> Resolver<'a> {
    fn resolve(&mut self, value: &'a BinaryPlistValue) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        if self.nesting >= MAXIMUM_NESTING {
            return Err(KeyedArchiveError::TooDeep);
        }
        self.nesting += 1;
        let result = self.resolve_nested(value);
        self.nesting -= 1;
        result
    }

    fn resolve_nested(&mut self, value: &'a BinaryPlistValue) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        let BinaryPlistValue::Uid(uid) = value else { return self.scalar(value) };
        let objects = self.objects;
        let object = usize::try_from(*uid)
            .ok()
            .and_then(|index| objects.get(index))
            .ok_or(KeyedArchiveError::Malformed("object out of range"))?;
        if self.depth > MAXIMUM_DEPTH {
            return Err(KeyedArchiveError::TooDeep);
        }
        self.resolves += 1;
        if self.resolves > self.maximum_resolves {
            return Err(KeyedArchiveError::TooLarge);
        }
        self.depth += 1;
        let result = self.resolve_object(object);
        self.depth -= 1;
        result
    }

    fn scalar(&mut self, value: &'a BinaryPlistValue) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        Ok(match value {
            BinaryPlistValue::Null => KeyedArchiveValue::Null,
            BinaryPlistValue::Bool(flag) => KeyedArchiveValue::Bool(*flag),
            BinaryPlistValue::Integer(number) => KeyedArchiveValue::Integer(*number),
            BinaryPlistValue::Real(number) => KeyedArchiveValue::Real(*number),
            BinaryPlistValue::String(text) => KeyedArchiveValue::String(text.clone()),
            BinaryPlistValue::Data(data) => KeyedArchiveValue::Data(data.clone()),
            BinaryPlistValue::Array(items) => KeyedArchiveValue::Array(self.items(items)?),
            BinaryPlistValue::Dictionary(entries) => {
                let mut fields = Vec::with_capacity(entries.len());
                for entry in entries {
                    fields.push(KeyedArchiveField { name: entry.key.clone(), value: self.resolve(&entry.value)? });
                }
                KeyedArchiveValue::Other { class_name: String::new(), fields }
            }
            BinaryPlistValue::Uid(_) => return Err(KeyedArchiveError::Malformed("unexpected uid")),
        })
    }

    fn items(&mut self, items: &'a [BinaryPlistValue]) -> Result<Vec<KeyedArchiveValue>, KeyedArchiveError> {
        let mut resolved = Vec::new();
        for item in items {
            resolved.push(self.resolve(item)?);
        }
        Ok(resolved)
    }

    fn list(&mut self, value: Option<&'a BinaryPlistValue>) -> Result<Vec<KeyedArchiveValue>, KeyedArchiveError> {
        match value {
            Some(BinaryPlistValue::Array(items)) => self.items(items),
            _ => Ok(Vec::new()),
        }
    }

    fn field(&mut self, object: &'a BinaryPlistValue, key: &str) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        match object.get(key) {
            Some(value) => self.resolve(value),
            None => Ok(KeyedArchiveValue::Null),
        }
    }

    fn class_name(&self, object: &BinaryPlistValue) -> &'a str {
        let objects = self.objects;
        let Some(BinaryPlistValue::Uid(uid)) = object.get("$class") else { return "" };
        usize::try_from(*uid)
            .ok()
            .and_then(|index| objects.get(index))
            .and_then(|class| class.get("$classname"))
            .and_then(BinaryPlistValue::string)
            .unwrap_or("")
    }

    fn resolve_object(&mut self, object: &'a BinaryPlistValue) -> Result<KeyedArchiveValue, KeyedArchiveError> {
        if object.string() == Some("$null") {
            return Ok(KeyedArchiveValue::Null);
        }
        let BinaryPlistValue::Dictionary(entries) = object else { return self.scalar(object) };
        if object.get("$class").is_none() {
            return self.scalar(object);
        }
        let name = self.class_name(object);
        Ok(match name {
            "NSDictionary" | "NSMutableDictionary" => {
                let keys = self.list(object.get("NS.keys"))?;
                let values = self.list(object.get("NS.objects"))?;
                if keys.len() != values.len() {
                    return Err(KeyedArchiveError::Malformed("dictionary arity"));
                }
                KeyedArchiveValue::Dictionary(
                    keys.into_iter().zip(values).map(|(key, value)| KeyedArchiveEntry { key, value }).collect(),
                )
            }
            "NSArray" | "NSMutableArray" | "NSSet" | "NSMutableSet" | "NSOrderedSet" => {
                KeyedArchiveValue::Array(self.list(object.get("NS.objects"))?)
            }
            "NSString" | "NSMutableString" => self.field(object, "NS.string")?,
            "NSAttributedString" | "NSMutableAttributedString" => self.field(object, "NSString")?,
            "NSData" | "NSMutableData" => self.field(object, "NS.data")?,
            "NSValue" if object.get("NS.rectval").is_some() => {
                let parts = numbers(&self.field(object, "NS.rectval")?.text());
                let [x, y, width, height] = parts[..] else { return Err(KeyedArchiveError::Malformed("rect")) };
                KeyedArchiveValue::Rect { x, y, width, height }
            }
            "NSValue" if object.get("NS.pointval").is_some() => {
                let parts = numbers(&self.field(object, "NS.pointval")?.text());
                let [x, y] = parts[..] else { return Err(KeyedArchiveError::Malformed("point")) };
                KeyedArchiveValue::Point { x, y }
            }
            "AXPTranslationObject" => {
                let object_id = match self.field(object, "objectID")? {
                    KeyedArchiveValue::Integer(number) => number as u64,
                    _ => 0,
                };
                KeyedArchiveValue::Object(AxpTranslationObject {
                    pid: self.field(object, "pid")?.integer_value().unwrap_or(0),
                    object_id,
                    is_application_element: self.field(object, "isApplicationElement")?.bool_value().unwrap_or(false),
                })
            }
            "AXPTranslatorResponse" => {
                let translation = match self.field(object, "associatedTranslationObject")? {
                    KeyedArchiveValue::Object(value) => Some(value),
                    _ => None,
                };
                KeyedArchiveValue::Response(Box::new(AxpTranslatorResponse {
                    request_type: self.field(object, "associatedRequestType")?.integer_value().unwrap_or(0),
                    attribute: self.field(object, "attribute")?.integer_value().unwrap_or(0),
                    notification: self.field(object, "notification")?.integer_value().unwrap_or(0),
                    error: self.field(object, "error")?.integer_value().unwrap_or(0),
                    object: translation,
                    result: self.field(object, "resultData")?,
                }))
            }
            _ => {
                let mut fields = Vec::new();
                for entry in entries.iter().filter(|entry| entry.key != "$class") {
                    fields.push(KeyedArchiveField { name: entry.key.clone(), value: self.resolve(&entry.value)? });
                }
                KeyedArchiveValue::Other { class_name: name.to_owned(), fields }
            }
        })
    }
}

fn numbers(text: &str) -> Vec<f64> {
    text.split(['{', '}', ',', ' ']).filter_map(|part| part.parse().ok()).collect()
}
