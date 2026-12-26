//! Strict decoding of tool arguments.

use serde::Deserialize;
use serde_json::{Map, Value, json};
use trail_mcp::arguments::{TrailMcpArgumentError, decode, object};
use trail_mcp::schema;

#[derive(Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
enum Mode {
    Fast,
}

#[derive(Debug, PartialEq, Deserialize)]
struct Arguments {
    name: String,
    mode: Mode,
}

fn decoded(arguments: Value) -> Result<Arguments, TrailMcpArgumentError> {
    let arguments: Map<String, Value> = serde_json::from_value(arguments).unwrap();
    decode(arguments, &["name", "mode"])
}

#[test]
fn decodes_a_valid_closed_object() {
    assert_eq!(
        decoded(json!({ "name": "sample", "mode": "fast" })),
        Ok(Arguments { name: "sample".into(), mode: Mode::Fast })
    );
}

#[test]
fn rejects_unknown_keys_before_decoding() {
    assert_eq!(
        decoded(json!({ "name": "sample", "mode": "fast", "token": "secret" })),
        Err(TrailMcpArgumentError::new("Unknown argument: token."))
    );
}

#[test]
fn rejects_missing_and_invalid_enum_values() {
    for arguments in [json!({ "name": "sample" }), json!({ "name": "sample", "mode": "slow" })] {
        assert_eq!(decoded(arguments), Err(TrailMcpArgumentError::new("Tool arguments are invalid.")));
    }
}

#[test]
fn rejects_unknown_nested_keys_with_a_qualified_path() {
    let value = json!({ "kind": "tap", "secret": true });
    assert_eq!(
        object(Some(&value), "action", &["kind"]),
        Err(TrailMcpArgumentError::new("Unknown argument: action.secret."))
    );
}

#[test]
fn root_schemas_close_additional_properties() {
    let root = schema::root_object(&[("name", schema::string())], &["name"]);
    assert_eq!(root["$schema"], schema::DIALECT);
    assert_eq!(root["additionalProperties"], false);
    assert_eq!(root["required"], json!(["name"]));
}
