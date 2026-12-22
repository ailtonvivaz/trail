//! What command lines parse to, and the descriptions that need no environment.

#[macro_use]
mod support;

use support::parsed;
use trail_cli::input_brief_description;
use trail_client_models::{
    ActionReceipt, ActionTiming, InputActionKind, InputActionSummary, InputOutcome, InputResolution,
    InputResolutionMethod, InputScope, ResponseMetadata, ScreenReaderKind, ScreenReaderState, TrailProtocolVersion,
};

fn line(arguments: &[&str]) -> String {
    parsed(arguments).unwrap_or_else(|exit| panic!("{arguments:?}: {}{}", exit.stdout, exit.stderr))
}

#[test]
fn the_version_flag_reports_the_product_protocol_and_build() {
    let exit = parsed(&["--version"]).unwrap_err();
    assert_eq!(exit.code, 0);
    assert!(exit.stdout.starts_with("trail "), "{}", exit.stdout);
    assert!(exit.stdout.contains(&format!(" (protocol {}, build ", TrailProtocolVersion::CURRENT)), "{}", exit.stdout);
    assert!(exit.stdout.ends_with(")\n"), "{}", exit.stdout);
}

#[test]
fn mcp_routes_to_serve_with_its_selection() {
    let serve = |toolsets: &str, tools: &str, calls: u32| {
        format!(
            "MCPCommandServe {{ selection: MCPCommandSelection {{ toolset_names: {toolsets}, tool_names: {tools} }}, \
             maximum_concurrent_calls: {calls} }}"
        )
    };
    assert_eq!(line(&["mcp"]), serve("[]", "[]", 8));
    assert_eq!(line(&["mcp", "--toolset", "basic"]), serve(r#"["basic"]"#, "[]", 8));
    assert_eq!(
        line(&[
            "mcp",
            "--toolset",
            "device",
            "--toolset",
            "network",
            "--tool",
            "get_logs",
            "--max-concurrent-calls",
            "3",
        ]),
        serve(r#"["device", "network"]"#, r#"["get_logs"]"#, 3)
    );
    assert_eq!(
        line(&["mcp", "catalog", "--toolset", "basic", "--json"]),
        r#"MCPCommandCatalog { selection: MCPCommandSelection { toolset_names: ["basic"], tool_names: [] }, json: true }"#
    );
}

#[test]
fn logs_export_parses_as_a_subcommand_and_plain_logs_still_parses() {
    let logs = |app: &str| {
        format!(
            "LogsCommand {{ device: None, app: {app}, limit: 200, seconds: 30, json: false, follow: false, source: None }}"
        )
    };
    assert_eq!(
        line(&["logs", "export", "--archive", "/tmp/a"]),
        format!(r#"LogsExportCommand {{ logs: Parent({}), archive: "/tmp/a", lookback: None }}"#, logs("None"))
    );
    assert_eq!(line(&["logs", "--app", "com.example.app"]), logs(r#"Some("com.example.app")"#));
}

#[test]
fn crash_lists_shows_exports_and_clears_with_confirmation() {
    assert!(line(&["crash", "show", "01J", "--full", "--wait", "20"]).starts_with("CrashShowCommand {"));
    assert!(line(&["crash", "list", "--all", "--since", "10m"]).starts_with("CrashListCommand {"));
    assert!(line(&["crash", "export", "01J", "--output", "/tmp"]).starts_with("CrashExportCommand {"));
    assert!(line(&["crash", "clear", "--yes"]).starts_with("CrashClearCommand {"));
    assert!(parsed(&["crash", "clear"]).is_err());
    assert!(parsed(&["crash", "clear", "01J", "--app", "com.example.app", "--yes"]).is_err());
}

fn receipt(screen_reader: Option<ScreenReaderState>) -> ActionReceipt {
    ActionReceipt {
        action_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee".to_owned(),
        device_id: "ios-device:00008150-001A2B3C4D5E6F70".to_owned(),
        session_id: "session-brief".to_owned(),
        generation: 1,
        sequence: 1,
        kind: InputActionKind::Tap,
        scope: InputScope::Physical,
        outcome: InputOutcome::Performed,
        action: InputActionSummary::new(InputActionKind::Tap, InputScope::Physical),
        resolution: Some(InputResolution {
            method: InputResolutionMethod::ExplicitPoint,
            point: None,
            end_point: None,
            frame_in_screen_points: None,
            geometry: None,
            matched_by: None,
        }),
        timing: ActionTiming {
            queue_nanoseconds: 1,
            resolution_nanoseconds: 2,
            dispatch_nanoseconds: 3,
            total_nanoseconds: 6,
        },
        synchronization: None,
        typed_field: None,
        scroll: None,
        screen_reader,
        metadata: ResponseMetadata {
            protocol_version: TrailProtocolVersion::CURRENT,
            correlation_id: "cli-brief-notice".to_owned(),
        },
    }
}

#[test]
fn the_brief_names_the_screen_reader_command_only_when_a_touch_bypasses_the_reader() {
    let reader = |enabled, touch_reaches_reader| {
        let mut state = ScreenReaderState::new(enabled, ScreenReaderKind::VoiceOver);
        state.touch_reaches_reader = touch_reaches_reader;
        state
    };
    let bypassed = input_brief_description(&receipt(Some(reader(true, Some(false)))));
    assert!(bypassed.starts_with("tap performed\n"), "{bypassed}");
    assert!(
        bypassed.ends_with(
            "VoiceOver is on, but on iOS 26 Trail's touches reach the app, not VoiceOver: this acted on the app \
             directly. To drive VoiceOver use `trail screen-reader do`."
        ),
        "{bypassed}"
    );
    for state in [Some(reader(true, None)), Some(reader(false, Some(false))), None] {
        assert_eq!(input_brief_description(&receipt(state)), "tap performed");
    }
}
