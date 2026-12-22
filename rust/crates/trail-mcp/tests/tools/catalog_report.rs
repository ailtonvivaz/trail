//! The catalog report: what `tools/list` costs, per selection.

use serde_json::{Value, json};
use trail_mcp::{
    TrailMcpCatalogReport, TrailMcpToolSelection, TrailMcpToolSelectionError, TrailToolset, catalog, instructions,
};

fn basic(tool_names: &[&str]) -> TrailMcpToolSelection {
    let names = tool_names.iter().map(|name| (*name).to_owned()).collect();
    TrailMcpToolSelection::new(Some([TrailToolset::Basic].into_iter().collect()), false, names)
}

#[test]
fn basic_toolset_reports_39_tools_six_loaded_upfront_with_totals_equal_to_the_rows() {
    let report = TrailMcpCatalogReport::make(&basic(&[])).unwrap();

    assert_eq!(report.tool_count, 39);
    assert_eq!(report.tools.len(), 39);
    assert_eq!(report.always_load_count, 6);
    let mut loaded: Vec<&str> =
        report.tools.iter().filter(|entry| entry.always_load).map(|entry| entry.name.as_str()).collect();
    loaded.sort_unstable();
    let mut expected = catalog::ALWAYS_LOAD_TOOL_NAMES;
    expected.sort_unstable();
    assert_eq!(loaded, expected);
    assert_eq!(report.visible_bytes, report.tools.iter().map(|entry| entry.visible_bytes).sum::<usize>());
    assert_eq!(report.output_schema_bytes, report.tools.iter().map(|entry| entry.output_schema_bytes).sum::<usize>());
    assert_eq!(report.wire_bytes, report.tools.iter().map(|entry| entry.wire_bytes).sum::<usize>());
    let enabled = [TrailToolset::Basic].into_iter().collect();
    assert_eq!(report.instructions_bytes, instructions::instructions(&enabled, true).len());
    assert_eq!(
        report.always_load_visible_bytes,
        report.tools.iter().filter(|entry| entry.always_load).map(|entry| entry.visible_bytes).sum::<usize>()
    );
    let largest = report.largest_visible_tool.expect("a largest tool");
    assert_eq!(Some(largest.visible_bytes), report.tools.iter().map(|entry| entry.visible_bytes).max());
    assert!(report.tools.iter().any(|entry| entry.name == largest.name));
}

#[test]
fn visible_bytes_match_the_tools_the_server_publishes() {
    let selection = basic(&[]);
    let report = TrailMcpCatalogReport::make(&selection).unwrap();
    let published = catalog::selected(&selection).unwrap();

    let visible: usize = published
        .iter()
        .map(|tool| {
            let value: Value = json!({
                "name": tool.name,
                "description": tool.description,
                "inputSchema": tool.input_schema,
            });
            serde_json::to_vec(&value).unwrap().len()
        })
        .sum();
    assert_eq!(report.visible_bytes, visible);
    let names: Vec<&str> = report.tools.iter().map(|entry| entry.name.as_str()).collect();
    assert_eq!(names, published.iter().map(|tool| tool.name.as_str()).collect::<Vec<_>>());
    for (entry, tool) in report.tools.iter().zip(&published) {
        assert_eq!(entry.description_bytes, tool.description.len(), "{}", tool.name);
        assert_eq!(entry.wire_bytes, serde_json::to_vec(tool).unwrap().len(), "{}", tool.name);
    }
}

#[test]
fn an_exact_tool_joins_the_toolsets_and_an_unknown_one_is_rejected() {
    let report = TrailMcpCatalogReport::make(&basic(&["get_logs"])).unwrap();
    assert_eq!(report.tool_count, 40);
    assert_eq!(report.tools.iter().filter(|entry| entry.always_load).count(), 6);

    let unknown = TrailMcpToolSelection::new(None, false, vec!["unknown_tool".to_owned()]);
    assert_eq!(
        TrailMcpCatalogReport::make(&unknown),
        Err(TrailMcpToolSelectionError::UnknownTool("unknown_tool".to_owned()))
    );
}
