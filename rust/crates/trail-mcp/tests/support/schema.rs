//! Checks a tool's structured content against its output schema, for the subset of JSON Schema the
//! Trail tools emit. A closed object schema rejects any field the model gains later, and MCP clients
//! then reject the whole response.

use serde_json::Value;

pub fn violations(value: &Value, schema: &Value) -> Vec<String> {
    let mut found = Vec::new();
    check(value, schema, "$", &mut found);
    found
}

fn check(value: &Value, schema: &Value, path: &str, found: &mut Vec<String>) {
    let Some(schema) = schema.as_object() else {
        found.push(format!("{path}: schema is not an object"));
        return;
    };
    let matching = |branch: &Value| {
        let mut own = Vec::new();
        check(value, branch, path, &mut own);
        own.is_empty()
    };
    if let Some(branches) = schema.get("anyOf").and_then(Value::as_array)
        && !branches.iter().any(matching)
    {
        found.push(format!("{path}: matches no anyOf branch"));
    }
    if let Some(branches) = schema.get("oneOf").and_then(Value::as_array) {
        let matches = branches.iter().filter(|branch| matching(branch)).count();
        if matches != 1 {
            found.push(format!("{path}: matches {matches} oneOf branches"));
        }
    }
    if let Some(kind) = schema.get("type").and_then(Value::as_str)
        && !is_type(value, kind)
    {
        found.push(format!("{path}: expected {kind}, got {value}"));
        return;
    }
    if let Some(constant) = schema.get("const")
        && constant != value
    {
        found.push(format!("{path}: expected const {constant}"));
    }
    if let Some(allowed) = schema.get("enum").and_then(Value::as_array)
        && !allowed.contains(value)
    {
        found.push(format!("{path}: {value} is not in enum"));
    }
    if let (Some(minimum), Some(actual)) = (schema.get("minimum").and_then(Value::as_f64), value.as_f64())
        && actual < minimum
    {
        found.push(format!("{path}: {actual} is below {minimum}"));
    }
    if let Some(object) = value.as_object() {
        let properties = schema.get("properties").and_then(Value::as_object);
        for required in schema.get("required").and_then(Value::as_array).into_iter().flatten() {
            if let Some(required) = required.as_str()
                && !object.contains_key(required)
            {
                found.push(format!("{path}: missing required {required}"));
            }
        }
        for (key, child) in object {
            match properties.and_then(|properties| properties.get(key)) {
                Some(property) => check(child, property, &format!("{path}.{key}"), found),
                None if schema.get("additionalProperties") == Some(&Value::Bool(false)) => {
                    found.push(format!("{path}: unexpected property {key}"));
                }
                None => {}
            }
        }
    }
    if let (Some(array), Some(items)) = (value.as_array(), schema.get("items")) {
        for (index, element) in array.iter().enumerate() {
            check(element, items, &format!("{path}[{index}]"), found);
        }
    }
}

fn is_type(value: &Value, kind: &str) -> bool {
    match kind {
        "object" => value.is_object(),
        "array" => value.is_array(),
        "string" => value.is_string(),
        "boolean" => value.is_boolean(),
        "integer" => value.is_i64() || value.is_u64() || value.as_f64().is_some_and(|number| number.fract() == 0.0),
        "number" => value.is_number(),
        "null" => value.is_null(),
        _ => false,
    }
}
