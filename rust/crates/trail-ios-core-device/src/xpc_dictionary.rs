//! Typed, validating reads of one XPC dictionary. Every failure names the field path, so a reply
//! the protocol does not describe surfaces as one `protocol_mismatch` error rather than a silently
//! defaulted value.

use trail_base::{TrailError, TrailErrorCode, TrailResult};

use crate::native::{XpcObject, XpcType};

#[derive(Debug, Clone)]
pub struct IosXpcDictionary {
    pub object: XpcObject,
    pub path: String,
}

impl IosXpcDictionary {
    pub fn new(object: XpcObject, path: impl Into<String>) -> TrailResult<Self> {
        let path = path.into();
        if object.kind() != XpcType::Dictionary {
            return Err(Self::malformed(&path, "is not a dictionary"));
        }
        Ok(Self { object, path })
    }

    pub fn optional_value(&self, key: &str) -> Option<XpcObject> {
        self.object.get(key)
    }

    pub fn value(&self, key: &str) -> TrailResult<XpcObject> {
        self.object.get(key).ok_or_else(|| Self::malformed(&self.field(key), "is missing"))
    }

    pub fn dictionary(&self, key: &str) -> TrailResult<IosXpcDictionary> {
        Self::new(self.value(key)?, self.field(key))
    }

    pub fn array(&self, key: &str) -> TrailResult<Vec<XpcObject>> {
        self.value(key)?.as_array().ok_or_else(|| Self::malformed(&self.field(key), "is not an array"))
    }

    pub fn string(&self, key: &str) -> TrailResult<String> {
        self.value(key)?.as_string().ok_or_else(|| Self::malformed(&self.field(key), "is not a string"))
    }

    pub fn optional_string(&self, key: &str) -> TrailResult<Option<String>> {
        self.optional_value(key).map(|_| self.string(key)).transpose()
    }

    pub fn boolean(&self, key: &str) -> TrailResult<bool> {
        self.value(key)?.as_bool().ok_or_else(|| Self::malformed(&self.field(key), "is not a boolean"))
    }

    pub fn optional_boolean(&self, key: &str) -> TrailResult<Option<bool>> {
        self.optional_value(key).map(|_| self.boolean(key)).transpose()
    }

    /// Signed or unsigned XPC integers, which providers use interchangeably for counts and ids.
    pub fn integer(&self, key: &str) -> TrailResult<i64> {
        Self::integer_value(&self.value(key)?, &self.field(key))
    }

    pub fn optional_integer(&self, key: &str) -> TrailResult<Option<i64>> {
        self.optional_value(key).map(|_| self.integer(key)).transpose()
    }

    pub fn double(&self, key: &str) -> TrailResult<f64> {
        Self::double_value(&self.value(key)?, &self.field(key))
    }

    pub fn integer_value(value: &XpcObject, path: &str) -> TrailResult<i64> {
        value
            .as_int64()
            .or_else(|| value.as_uint64().and_then(|value| i64::try_from(value).ok()))
            .ok_or_else(|| Self::malformed(path, "is not an integer"))
    }

    /// A finite number; integers are accepted because a provider may encode a whole value as one.
    pub fn double_value(value: &XpcObject, path: &str) -> TrailResult<f64> {
        let number = match value.kind() {
            XpcType::Double => value.as_double().unwrap_or(f64::NAN),
            XpcType::Int64 | XpcType::Uint64 => Self::integer_value(value, path)? as f64,
            _ => return Err(Self::malformed(path, "is not a number")),
        };
        if !number.is_finite() {
            return Err(Self::malformed(path, "is not finite"));
        }
        Ok(number)
    }

    pub(crate) fn field(&self, key: &str) -> String {
        format!("{}.{key}", self.path)
    }

    pub fn malformed(path: &str, problem: &str) -> TrailError {
        TrailError::new(
            TrailErrorCode::ProtocolMismatch,
            "The iOS Simulator CoreDevice service sent a reply Trail does not understand.",
        )
        .detail("field", path)
        .detail("problem", problem)
    }
}
