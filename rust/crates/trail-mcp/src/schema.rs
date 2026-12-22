//! JSON Schema (draft 2020-12) pieces the tool definitions are built from.

use serde_json::{Map, Value, json};

pub const DIALECT: &str = "https://json-schema.org/draft/2020-12/schema";

fn object_fields(properties: &[(&str, Value)], required: &[&str]) -> Map<String, Value> {
    let mut fields = Map::new();
    fields.insert("type".into(), "object".into());
    fields.insert(
        "properties".into(),
        Value::Object(
            properties
                .iter()
                .map(|(name, schema)| ((*name).to_owned(), schema.clone()))
                .collect(),
        ),
    );
    fields.insert("additionalProperties".into(), false.into());
    if !required.is_empty() {
        fields.insert("required".into(), json!(required));
    }
    fields
}

pub fn object(properties: &[(&str, Value)], required: &[&str]) -> Value {
    Value::Object(object_fields(properties, required))
}

pub fn root_object(properties: &[(&str, Value)], required: &[&str]) -> Value {
    as_root(object(properties, required))
}

/// `schema` (an object schema) as the root of an input or output schema.
pub fn as_root(mut schema: Value) -> Value {
    if let Value::Object(fields) = &mut schema {
        fields.insert("$schema".into(), DIALECT.into());
    }
    schema
}

pub fn root_one_of(schemas: Vec<Value>) -> Value {
    json!({ "$schema": DIALECT, "type": "object", "oneOf": schemas })
}

pub fn root_any_of(schemas: Vec<Value>) -> Value {
    json!({ "$schema": DIALECT, "type": "object", "anyOf": schemas })
}

pub fn array(items: Value) -> Value {
    json!({ "type": "array", "items": items })
}

pub fn bounded_array(items: Value, maximum_items: usize) -> Value {
    json!({ "type": "array", "items": items, "maxItems": maximum_items })
}

pub fn string() -> Value {
    json!({ "type": "string" })
}

pub fn described_string(description: &str) -> Value {
    json!({ "type": "string", "description": description })
}

pub fn enumeration(words: &[&str]) -> Value {
    json!({ "type": "string", "enum": words })
}

pub fn described_enumeration(description: &str, words: &[&str]) -> Value {
    json!({ "type": "string", "description": description, "enum": words })
}

pub fn bounded_string(maximum_length: usize) -> Value {
    json!({ "type": "string", "maxLength": maximum_length })
}

pub fn constant_string(value: &str) -> Value {
    json!({ "type": "string", "const": value })
}

/// A bound as JSON writes it: a whole number without a fraction.
fn bound(value: f64) -> Value {
    if value.fract() == 0.0 && value.abs() < 9.0e15 {
        Value::from(value as i64)
    } else {
        Value::from(value)
    }
}

fn typed(kind: &str, minimum: Option<Value>, maximum: Option<Value>) -> Value {
    let mut fields = Map::new();
    fields.insert("type".into(), kind.into());
    if let Some(minimum) = minimum {
        fields.insert("minimum".into(), minimum);
    }
    if let Some(maximum) = maximum {
        fields.insert("maximum".into(), maximum);
    }
    Value::Object(fields)
}

pub fn number() -> Value {
    typed("number", None, None)
}

pub fn number_range(minimum: Option<f64>, maximum: Option<f64>) -> Value {
    typed("number", minimum.map(bound), maximum.map(bound))
}

pub fn integer() -> Value {
    typed("integer", None, None)
}

pub fn integer_range(minimum: Option<i64>, maximum: Option<i64>) -> Value {
    typed(
        "integer",
        minimum.map(Value::from),
        maximum.map(Value::from),
    )
}

pub fn boolean() -> Value {
    json!({ "type": "boolean" })
}

pub fn described_boolean(description: &str) -> Value {
    json!({ "type": "boolean", "description": description })
}
