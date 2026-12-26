//! The operations of `Contracts/openapi.yaml`, and a request body for each that reaches no device.

use serde_json::{Map, Value, json};
use std::path::PathBuf;
use yaml_rust2::{Yaml, YamlLoader};

/// A device nobody has: every device operation stops at finding it.
pub const MISSING_DEVICE: &str = "android-emulator:Trail_Conformance_Missing";

#[derive(Debug, Clone)]
pub struct Operation {
    pub id: String,
    pub method: String,
    pub path: String,
    /// The JSON body schema, resolved one level.
    pub body: Option<Value>,
    /// Without it, a request with no body runs the operation.
    pub body_required: bool,
}

pub struct Contract {
    root: Value,
}

impl Contract {
    pub fn load() -> Result<Self, String> {
        let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Contracts/openapi.yaml");
        let text = std::fs::read_to_string(&path).map_err(|error| format!("{}: {error}", path.display()))?;
        let documents = YamlLoader::load_from_str(&text).map_err(|error| error.to_string())?;
        Ok(Self { root: json_of(documents.first().ok_or("an empty contract")?) })
    }

    pub fn operations(&self) -> Vec<Operation> {
        let mut operations = Vec::new();
        for (path, methods) in self.root["paths"].as_object().into_iter().flatten() {
            for (method, operation) in methods.as_object().into_iter().flatten() {
                let Some(id) = operation["operationId"].as_str() else { continue };
                let schema = &operation["requestBody"]["content"]["application/json"]["schema"];
                operations.push(Operation {
                    id: id.into(),
                    method: method.to_uppercase(),
                    path: path.clone(),
                    body: (!schema.is_null()).then(|| self.resolved(schema).clone()),
                    body_required: operation["requestBody"]["required"] == true,
                });
            }
        }
        operations
    }

    fn resolved<'a>(&'a self, schema: &'a Value) -> &'a Value {
        match schema["$ref"].as_str().and_then(|reference| reference.rsplit('/').next()) {
            Some(name) => self.resolved(&self.root["components"]["schemas"][name]),
            None => schema,
        }
    }

    pub fn requires(&self, schema: &Value, property: &str) -> bool {
        schema["required"].as_array().is_some_and(|required| required.iter().any(|name| name == property))
    }

    /// The smallest value the schema accepts, with every `deviceId` naming [`MISSING_DEVICE`].
    pub fn minimal(&self, schema: &Value) -> Value {
        let schema = self.resolved(schema);
        if let Some(constant) = schema.get("const") {
            return constant.clone();
        }
        if let Some(first) = schema["enum"].as_array().and_then(|values| values.first()) {
            return first.clone();
        }
        for choice in ["oneOf", "anyOf"] {
            if let Some(first) = schema[choice].as_array().and_then(|options| options.first()) {
                return self.minimal(first);
            }
        }
        match schema["type"].as_str() {
            Some("object") => {
                let mut object = Map::new();
                for name in schema["required"].as_array().into_iter().flatten().filter_map(Value::as_str) {
                    let value = if name == "deviceId" {
                        json!(MISSING_DEVICE)
                    } else {
                        self.minimal(&schema["properties"][name])
                    };
                    object.insert(name.into(), value);
                }
                Value::Object(object)
            }
            Some("array") => {
                let count = schema["minItems"].as_u64().unwrap_or(0);
                Value::Array((0..count).map(|_| self.minimal(&schema["items"])).collect())
            }
            Some("string") => match schema["format"].as_str() {
                Some("uuid") => json!("11111111-2222-3333-4444-555555555555"),
                Some("date-time") => json!("2026-01-01T00:00:00Z"),
                _ => json!("x".repeat(schema["minLength"].as_u64().unwrap_or(0).max(1) as usize)),
            },
            Some("integer") => json!(schema["minimum"].as_i64().unwrap_or(0).max(0)),
            Some("number") => json!(schema["minimum"].as_f64().unwrap_or(0.0).max(0.0)),
            Some("boolean") => json!(false),
            _ => Value::Null,
        }
    }
}

fn json_of(yaml: &Yaml) -> Value {
    match yaml {
        Yaml::Real(text) => text.parse::<f64>().map_or(Value::Null, |number| json!(number)),
        Yaml::Integer(number) => json!(number),
        Yaml::String(text) => json!(text),
        Yaml::Boolean(value) => json!(value),
        Yaml::Array(values) => Value::Array(values.iter().map(json_of).collect()),
        Yaml::Hash(entries) => Value::Object(
            entries
                .iter()
                .filter_map(|(key, value)| {
                    let key = match key {
                        Yaml::String(text) => text.clone(),
                        Yaml::Integer(number) => number.to_string(),
                        _ => return None,
                    };
                    Some((key, json_of(value)))
                })
                .collect(),
        ),
        _ => Value::Null,
    }
}
