//! What the published surface never exposes or accepts.

use std::collections::BTreeSet;

use serde_json::{Map, Value};
use trail_mcp::catalog;
use trail_mcp::result::ToolFailure;
use trail_mcp::tool_context::ToolContext;

use crate::tools::daemon::{FakeDaemon, Handlers};

/// The dotted paths of every property a schema declares.
fn property_paths(schema: &Value, prefix: &str, paths: &mut BTreeSet<String>) {
    match schema {
        Value::Object(fields) => {
            for (key, nested) in fields {
                match nested.as_object() {
                    Some(properties) if key == "properties" => {
                        for (name, property) in properties {
                            let path = if prefix.is_empty() { name.clone() } else { format!("{prefix}.{name}") };
                            property_paths(property, &path, paths);
                            paths.insert(path);
                        }
                    }
                    _ => property_paths(nested, prefix, paths),
                }
            }
        }
        Value::Array(values) => values.iter().for_each(|value| property_paths(value, prefix, paths)),
        _ => {}
    }
}

/// Properties whose name reads like a secret or an endpoint and is neither.
fn is_domain_property(tool: &str, path: &str) -> bool {
    match (tool, path) {
        ("list_network_flows", "flows.url" | "events.url")
        // Which credential the lock screen asks for, never its value.
        | ("get_screen" | "take_screenshot", "protectedScreen.credential")
        // The URL the device opens (a deep link), and the URL schemes an app declares.
        | ("open_url", "url")
        | ("get_app", "urlSchemes")
        // The Mac's camera permission state.
        | ("get_camera", "catalog.authorization")
        // A count of the target process's open sockets.
        | ("sample_performance", "metrics.network.openSocketCount")
        // The script a JavaScript stack frame points at inside the app's bundle.
        | ("get_logs", "entries.javascript.stack.url")
        | ("get_crash" | "list_crashes", "report.javascriptFrames.url")
        | ("list_deep_links" | "save_deep_link" | "delete_deep_link", "url" | "links.url") => true,
        // How a physical device is plugged in.
        _ => {
            path.contains("physicalConnection.transports")
                || path.contains("physicalConnection.activeTransport")
                || path.ends_with("devices.lastTransport")
                || path.ends_with("device.lastTransport")
                || path == "devices.transport"
        }
    }
}

/// The one-time links an agent asks for to add a device. Each is a short-lived secret, answered only
/// by the call that makes it.
fn is_one_time_link(tool: &str, path: &str) -> bool {
    matches!(
        (tool, path),
        ("invite_network_sharing_device", "url") | ("pair_remote_client", "pairingSession.pairingUrl")
    )
}

/// The mirror page's address on this computer, which the tool is there to give: it carries no secret.
fn is_mirror_page_address(tool: &str, path: &str) -> bool {
    matches!(tool, "get_web" | "set_web") && path == "url"
}

/// The only file paths an agent may pass.
fn is_allowed_path(tool: &str, path: &str) -> bool {
    matches!(
        (tool, path),
        ("install_app" | "export_network_flows" | "transfer_capture" | "get_capture" | "export_diagnostics", "path")
            | ("get_scenario" | "run_scenario" | "set_microphone" | "save_microphone_preset", "path")
            | ("set_camera_source", "selection.source.path")
            | ("set_network_proxy", "configuration.caCertificatePath")
    )
}

#[test]
fn schemas_expose_no_infrastructure_secret_and_only_domain_paths() {
    const TERMS: [&str; 7] = ["auth", "bearer", "credential", "token", "socket", "transport", "url"];
    let mut violations = Vec::new();
    let mut found = 0;
    for tool in catalog::current() {
        let mut inputs = BTreeSet::new();
        property_paths(&tool.input_schema, "", &mut inputs);
        let mut all = inputs.clone();
        if let Some(output) = &tool.output_schema {
            property_paths(output, "", &mut all);
        }
        found += all.len();
        for path in &all {
            let lower = path.to_lowercase();
            let expected = is_domain_property(&tool.name, path)
                || is_one_time_link(&tool.name, path)
                || is_mirror_page_address(&tool.name, path);
            if !expected && TERMS.iter().any(|term| lower.contains(term)) {
                violations.push(format!("{}:{path}", tool.name));
            }
        }
        for path in &inputs {
            let endpoint = path.rsplit('.').next() == Some("endpoint");
            let file = path.to_lowercase().contains("path") && !is_allowed_path(&tool.name, path);
            if endpoint || file {
                violations.push(format!("{}:{path}", tool.name));
            }
        }
    }
    assert!(found > 0);
    assert_eq!(violations, Vec::<String>::new());
}

/// The places of a schema that declare an object without closing it.
fn open_objects(schema: &Value, location: &str, open: &mut Vec<String>) {
    match schema {
        Value::Object(fields) => {
            let declares = fields.get("type").is_some_and(|kind| kind == "object") || fields.contains_key("properties");
            let composes = !fields.contains_key("properties")
                && ["oneOf", "anyOf", "allOf"].iter().any(|key| fields.contains_key(*key));
            if declares && !composes && fields.get("additionalProperties") != Some(&Value::Bool(false)) {
                open.push(location.to_owned());
            }
            for (key, nested) in fields {
                open_objects(nested, &format!("{location}.{key}"), open);
            }
        }
        Value::Array(values) => {
            for (index, nested) in values.iter().enumerate() {
                open_objects(nested, &format!("{location}[{index}]"), open);
            }
        }
        _ => {}
    }
}

#[test]
fn every_object_of_the_schemas_is_closed() {
    // A batch step's key is the tool's name and its answer is that tool's, so these stay open; the
    // decoder rejects unknown keys in each step.
    let allowed = [
        "run_batch.input$.properties.steps.items",
        "get_batch.output$.properties.result",
        "get_batch.output$.properties.steps.items",
        // App-defined JSON keys are delivered as message data. The tool's arguments,
        // including the target device and app, remain closed and are decoded separately.
        "send_push.input$.properties.payload",
    ];
    let mut violations = Vec::new();
    for tool in catalog::current() {
        let output = tool.output_schema.as_ref().unwrap_or_else(|| panic!("{} has no output schema", tool.name));
        for (kind, schema) in [("input", &tool.input_schema), ("output", output)] {
            let mut open = Vec::new();
            open_objects(schema, "$", &mut open);
            violations.extend(open.into_iter().map(|location| format!("{}.{kind}{location}", tool.name)));
        }
    }
    violations.retain(|violation| !allowed.contains(&violation.as_str()));
    assert_eq!(violations, Vec::<String>::new());
}

#[tokio::test]
async fn a_forbidden_argument_is_refused_before_the_daemon_hears_of_it() {
    const FORBIDDEN: [&str; 10] =
        ["auth", "authorization", "bearer", "credential", "token", "endpoint", "socket", "transport", "url", "path"];
    let daemon = FakeDaemon::new(Handlers::default());
    let definitions = catalog::definitions(ToolContext::new(daemon.clone(), None));
    let mut accepted = Vec::new();
    for definition in &definitions {
        for field in FORBIDDEN {
            // A Capture package the agent reads is a legitimate `path`.
            if definition.tool.name == "get_capture" && field == "path" {
                continue;
            }
            let mut arguments = Map::new();
            arguments.insert(field.to_owned(), "synthetic-secret".into());
            if !matches!(definition.handler.call(arguments).await, Err(ToolFailure::Arguments(_))) {
                accepted.push(format!("{}:{field}", definition.tool.name));
            }
        }
    }
    assert_eq!(accepted, Vec::<String>::new());
    assert_eq!(daemon.invocations(), []);
}
