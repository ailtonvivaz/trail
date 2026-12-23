//! The published catalog against the recorded replies of the server.

use serde_json::Value;
use trail_mcp::{TrailMcpCatalogReport, TrailMcpToolSelection, catalog, instructions};

fn golden(text: &str) -> Value {
    serde_json::from_str(text).expect("golden files are JSON")
}

fn reply(golden: &Value, id: u64) -> &Value {
    golden
        .as_array()
        .and_then(|replies| replies.iter().find(|reply| reply["id"] == id))
        .map(|reply| &reply["result"])
        .expect("the golden holds this reply")
}

/// The golden texts are the Mac's; another host has its own name in them.
fn as_recorded(actual: &Value) -> Value {
    serde_json::from_str(&actual.to_string().replace(trail_base::THIS_HOST, "this Mac")).unwrap()
}

/// Where two documents first differ, short enough to read.
fn first_difference(actual: &Value, expected: &Value, path: &str) -> String {
    match (actual, expected) {
        (Value::Object(a), Value::Object(e)) => a
            .keys()
            .chain(e.keys())
            .find(|key| a.get(*key) != e.get(*key))
            .map(|key| match (a.get(key), e.get(key)) {
                (Some(a), Some(e)) => first_difference(a, e, &format!("{path}/{key}")),
                (a, e) => format!("{path}/{key}: {a:?} != {e:?}"),
            })
            .unwrap_or_default(),
        (Value::Array(a), Value::Array(e)) if a.len() == e.len() => a
            .iter()
            .zip(e)
            .enumerate()
            .find(|(_, (a, e))| a != e)
            .map(|(index, (a, e))| first_difference(a, e, &format!("{path}/{index}")))
            .unwrap_or_default(),
        (a, e) => format!("{path}: {a} != {e}"),
    }
}

fn assert_tools_match(selection: &TrailMcpToolSelection, golden: &Value) {
    let tools = catalog::selected(selection).unwrap();
    let expected = reply(golden, 2)["tools"].as_array().unwrap();
    let names: Vec<&str> = tools.iter().map(|tool| tool.name.as_str()).collect();
    let expected_names: Vec<&str> = expected.iter().map(|tool| tool["name"].as_str().unwrap()).collect();
    assert_eq!(names, expected_names);
    for (tool, expected) in tools.iter().zip(expected) {
        let actual = as_recorded(&serde_json::to_value(tool).unwrap());
        assert!(&actual == expected, "{}: {}", tool.name, first_difference(&actual, expected, ""));
    }
    assert_eq!(
        instructions::instructions(&selection.starting_toolsets(), true),
        reply(golden, 1)["instructions"].as_str().unwrap()
    );
}

#[test]
fn publishes_every_tool_as_recorded() {
    let selection = TrailMcpToolSelection::from_names(&["all".to_owned()], Vec::new()).unwrap();
    assert_tools_match(&selection, &golden(include_str!("golden/mcp-all.json")));
}

#[test]
fn publishes_the_default_toolsets_as_recorded() {
    assert_tools_match(&TrailMcpToolSelection::default(), &golden(include_str!("golden/mcp-default.json")));
}

#[test]
fn reports_the_recorded_byte_counts() {
    let report = TrailMcpCatalogReport::make(&TrailMcpToolSelection::default()).unwrap();
    assert_eq!(serde_json::to_value(report).unwrap(), golden(include_str!("golden/mcp-catalog.json"))["data"]);
}
