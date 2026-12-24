//! What a result carries: budgets, the summary line, and what of a failure crosses to the agent.

use std::sync::{Arc, Mutex};

use base64::Engine;
use serde_json::{Value, json};
use trail_base::TrailErrorDetail;
use trail_client::{TrailClientError, TrailClientErrorCode};
use trail_logging::{LogDestination, LogEntry, LogLevel, LogSink};
use trail_mcp::arguments::TrailMcpArgumentError;
use trail_mcp::result::{
    self, CallToolResult, Content, MAXIMUM_MEDIA_BYTES, MAXIMUM_STRUCTURED_CONTENT_BYTES, MAXIMUM_SUMMARY_BYTES,
    ResponseLimitKind, ToolFailure, TrailMcpErrorPayload,
};

fn success(text: &str, output: Value) -> Result<CallToolResult, ToolFailure> {
    result::success(text, output, Vec::new())
}

fn text(result: &CallToolResult) -> &str {
    match result.content.first() {
        Some(Content::Text { text }) => text,
        other => panic!("no text: {other:?}"),
    }
}

fn payload(result: &CallToolResult) -> TrailMcpErrorPayload {
    assert_eq!(result.is_error, Some(true));
    serde_json::from_str(text(result)).unwrap()
}

fn error(code: TrailClientErrorCode, details: &[(&str, &str)]) -> TrailClientError {
    let mut error = TrailClientError::new(code, "raw daemon words");
    error.details = details.iter().map(|(key, value)| TrailErrorDetail::new(*key, *value)).collect();
    error
}

fn failure(error: TrailClientError, tool: &str) -> CallToolResult {
    result::failure(&ToolFailure::Client(error), tool)
}

#[test]
fn success_contains_text_and_structured_output() {
    let result = success("Completed.", json!({ "value": "ready" })).unwrap();
    assert_eq!(result.is_error, Some(false));
    assert_eq!(result.structured_content, Some(json!({ "value": "ready" })));
    assert_eq!(result.content, [Content::Text { text: "Completed.".into() }]);
}

#[test]
fn an_image_result_carries_the_png_once_outside_the_structure() {
    let png = [0x89, 0x50, 0x4E, 0x47];
    let result =
        result::image("Captured.", &png, "image/png", json!({ "value": "metadata-only" }), Vec::new()).unwrap();
    assert_eq!(result.structured_content, Some(json!({ "value": "metadata-only" })));
    let image =
        Content::Image { data: base64::engine::general_purpose::STANDARD.encode(png), mime_type: "image/png".into() };
    assert_eq!(result.content.iter().filter(|content| **content == image).count(), 1);
}

#[test]
fn structured_content_and_media_enforce_their_budgets() {
    let large = json!({ "value": "x".repeat(MAXIMUM_STRUCTURED_CONTENT_BYTES + 1) });
    assert!(matches!(
        success("Too large.", large),
        Err(ToolFailure::ResponseLimit { kind: ResponseLimitKind::StructuredContent, .. })
    ));
    let media = vec![0; MAXIMUM_MEDIA_BYTES + 1];
    assert!(matches!(
        result::image("Too large.", &media, "image/png", json!({}), Vec::new()),
        Err(ToolFailure::ResponseLimit { kind: ResponseLimitKind::Media, .. })
    ));
}

#[test]
fn a_response_limit_is_typed_and_actionable() {
    let limit = ToolFailure::ResponseLimit {
        kind: ResponseLimitKind::StructuredContent,
        actual_bytes: 300_000,
        maximum_bytes: 262_144,
    };
    let result = result::failure(&limit, "get_logs");
    assert_eq!(result.is_error, Some(true));
    assert!(text(&result).contains("response_too_large"));
    assert!(text(&result).contains("Narrow or page"));
}

/// Every line the process logged.
#[derive(Default)]
struct Recorded(Mutex<Vec<String>>);

impl LogSink for Recorded {
    fn write(&self, entry: &LogEntry) {
        self.0.lock().unwrap().push(format!("{} {}", entry.level.name(), entry.message));
    }
}

#[test]
fn trail_errors_expose_only_the_safe_allow_list() {
    let logs = Arc::new(Recorded::default());
    trail_logging::add_destination(LogDestination::new(logs.clone(), LogLevel::Debug));
    let secret = "bearer-secret-value";
    let message = format!("Request failed with bearer {secret} at /private/registry.json.");
    let mut failed = TrailClientError::new(TrailClientErrorCode::DeviceNotReady, message.clone());
    failed.retryable = true;
    failed.correlation_id = "correlation-safe".into();
    failed.details = vec![TrailErrorDetail::new("token", secret)];
    failed.causes = vec![TrailClientErrorCode::RunnerUnavailable];
    let result = failure(failed, "get_screen");
    let wire = serde_json::to_string(&result).unwrap();
    let logged = logs.0.lock().unwrap().join("\n");

    assert_eq!(result.is_error, Some(true));
    assert_eq!(result.structured_content, None);
    assert!(!wire.contains(secret) && !wire.contains(&message));
    assert!(wire.contains("Trail could not complete the tool call."));
    assert!(wire.contains("device_not_ready"));
    assert!(wire.contains("runner_unavailable"));
    // The payload has no correlationId; the log line always does.
    assert!(!wire.contains("correlation-safe"));
    assert!(!logged.contains(secret) && !logged.contains(&message), "{logged}");
    assert!(logged.contains("device_not_ready"), "{logged}");
    assert!(logged.contains("correlation-safe"), "{logged}");
}

#[test]
fn a_failures_text_is_one_line_of_json() {
    let failed = error(
        TrailClientErrorCode::ApplicationNotForeground,
        &[
            ("presence", "background"),
            ("applicationId", "com.example"),
            ("path", "/private/secret"),
            ("nativeError", "NSPOSIXErrorDomain 2"),
            ("field", "a"),
            ("field", "b"),
            ("field", "a"),
        ],
    );
    let result = failure(failed, "snapshot");
    let line = text(&result);
    for forbidden in ["\n", "/private/secret", "NSPOSIXErrorDomain", "raw daemon words", "correlationId", "causes"] {
        assert!(!line.contains(forbidden), "{forbidden:?} in {line}");
    }
    let payload = payload(&result);
    assert_eq!(payload.code, "application_not_foreground");
    assert!(payload.causes.is_empty());
    let expected = [("applicationId", "com.example"), ("field", "a, b"), ("presence", "background")]
        .map(|(key, value)| (key.to_owned(), value.to_owned()));
    assert_eq!(payload.details, Some(expected.into_iter().collect()));
    assert_eq!(payload.user_decision, None);
}

#[test]
fn what_the_user_decided_rides_inside_the_failures_json() {
    let failed = result::failure(&ToolFailure::Arguments(TrailMcpArgumentError::new("Bad.")), "delete_capture");
    let noted = result::noting_user_decision("The user confirmed.", failed);
    let payload = payload(&noted);
    assert_eq!(noted.structured_content, None);
    assert_eq!(payload.code, "invalid_argument");
    assert_eq!(payload.message, "Bad.");
    assert_eq!(payload.user_decision.as_deref(), Some("The user confirmed."));
}

#[test]
fn a_successs_text_is_a_single_bounded_summary_line() {
    let multiline = success("first\nsecond", json!({ "value": "v" })).unwrap();
    assert_eq!(multiline.content, [Content::Text { text: "first second".into() }]);
    let long = success(&"é".repeat(MAXIMUM_SUMMARY_BYTES), json!({ "value": "v" })).unwrap();
    assert!(text(&long).len() <= MAXIMUM_SUMMARY_BYTES);
    assert!(text(&long).ends_with('…'));
    assert_eq!(long.structured_content, Some(json!({ "value": "v" })));
}

#[test]
fn unknown_errors_are_generic() {
    let result = result::failure(&ToolFailure::Unexpected("SyntheticFailure"), "list_devices");
    let wire = serde_json::to_string(&result).unwrap();
    assert_eq!(result.structured_content, None);
    assert!(wire.contains("internal"));
    assert!(wire.contains("Trail could not complete the tool call."));
    assert!(!wire.contains("SyntheticFailure"));
}

fn guidance(code: TrailClientErrorCode, reason: Option<&str>) -> Option<String> {
    let details: Vec<(&str, &str)> = reason.map(|reason| ("reason", reason)).into_iter().collect();
    result::agent_guidance(&error(code, &details))
}

#[test]
fn errors_met_while_driving_say_what_to_do_next() {
    use TrailClientErrorCode as Code;
    for (code, hint) in [
        (Code::InputUnsupported, "back button"),
        (Code::TargetNotActionable, "scroll it into view"),
        (Code::DeviceNotReady, "start_device"),
        (Code::DeviceAmbiguous, "deviceId"),
    ] {
        assert!(guidance(code, None).is_some_and(|text| text.contains(hint)), "{}", code.as_str());
    }
    for (code, hint) in [
        (Code::TargetNotFound, "snapshot"),
        (Code::TargetAmbiguous, "role or an index"),
        (Code::RunnerUnavailable, "list_devices"),
        (Code::Timeout, "Do not repeat"),
        (Code::ActionOutcomeUnknown, "Do not repeat"),
        (Code::DaemonUnavailable, "Trail app"),
    ] {
        let text = guidance(code, None).unwrap();
        assert!(text.contains(hint), "{text}");
        assert!(text.len() <= 300, "{text}");
    }
}

#[test]
fn an_ambiguous_device_names_its_candidates() {
    let failed = error(
        TrailClientErrorCode::DeviceAmbiguous,
        &[("candidateCount", "2"), ("candidate", "ios-simulator:a"), ("candidate", "ios-simulator:b")],
    );
    let details = payload(&failure(failed, "tap")).details.unwrap();
    assert_eq!(details["candidate"], "ios-simulator:a, ios-simulator:b");
    assert_eq!(details["candidateCount"], "2");
}

#[test]
fn the_app_in_front_crosses_the_boundary_and_the_message_names_it() {
    let failed = error(
        TrailClientErrorCode::ApplicationNotForeground,
        &[("foregroundApplicationId", "com.other.app"), ("observed", "com.other.app")],
    );
    let payload = payload(&failure(failed, "tap"));
    let details = [("foregroundApplicationId".to_owned(), "com.other.app".to_owned())];
    assert_eq!(payload.details, Some(details.into_iter().collect()));
    assert!(payload.message.contains("com.other.app is in front"), "{}", payload.message);
}

#[test]
fn a_known_cause_keeps_the_generic_answer() {
    let mut failed = error(TrailClientErrorCode::TargetNotActionable, &[]);
    failed.causes = vec![TrailClientErrorCode::RunnerUnavailable];
    assert_eq!(result::agent_guidance(&failed), None);
}

#[test]
fn the_shared_table_gives_the_agent_these_words() {
    use TrailClientErrorCode as Code;
    let says = |code, reason, expected: &str| assert_eq!(guidance(code, reason).as_deref(), Some(expected));
    says(
        Code::DeviceNotReady,
        None,
        "The device is not running or not ready yet. list_devices shows its state: start a stopped one with \
         start_device; if it is starting, retry in a few seconds.",
    );
    says(
        Code::InputUnsupported,
        None,
        "This device does not take that input. iOS has no physical back: tap the app's own back button (often \
         accessibilityIdentifier BackButton) or swipe from the left edge. list_capabilities lists what each \
         device supports.",
    );
    says(
        Code::TargetNotActionable,
        None,
        "The element is there but cannot take the action now: it may be disabled, off screen, or covered (a tab \
         bar, a keyboard, an overlay). Read the frame in snapshot, scroll it into view or dismiss what covers \
         it, then retry.",
    );
    says(
        Code::DeviceAmbiguous,
        None,
        "More than one device is running and this call named none. List them with list_devices, ask the user \
         which one if it is not clear, and call again with its deviceId.",
    );
    says(
        Code::DeviceNotReady,
        Some("device_locked"),
        "The device is locked. Stop and ask the owner to unlock it privately. Never request, enter or store the \
         PIN. Check app focus and read a fresh snapshot before continuing. More in \
         skill://trail/references/recovery.md.",
    );
    says(
        Code::DeviceNotReady,
        Some("device_unlocking"),
        "The device was just unlocked and Trail is still preparing it. Retry this tool in a few seconds.",
    );
}
