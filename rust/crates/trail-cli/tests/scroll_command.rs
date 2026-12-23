//! `trail scroll` and `--scroll-into-view`.

#[macro_use]
mod support;

use std::sync::Mutex;

use async_trait::async_trait;
use serde_json::json;
use support::{Harness, locked, run};
use trail_cli::environment::DaemonEnvironment;
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};
use trail_client_models::{
    ActionReceipt, ActionTiming, ElementMatchKind, ElementWaitOutcome, ElementWaitState, ElementWaitUntil, InputAction,
    InputActionKind, InputActionSummary, InputCompletionPolicy, InputOutcome, InputScope, PerceptionRole,
    ResponseMetadata, ScrollDirection, ScrollLimits, ScrollOutcome, ScrollRequest, ScrollResult, TrailProtocolVersion,
};

const DEVICE: &str = "ios:explicit";

#[derive(Default)]
struct Fake {
    harness: Harness,
    call: Mutex<Option<(String, ScrollRequest)>>,
    input_scroll_into_view: Mutex<Option<bool>>,
    scroll_error: Option<TrailClientError>,
}

impl Fake {
    fn new() -> Self {
        Self { harness: Harness::new(), ..Self::default() }
    }

    fn request(&self) -> ScrollRequest {
        locked(&self.call).clone().unwrap().1
    }

    fn reached_the_daemon(&self) -> bool {
        locked(&self.call).is_some()
    }
}

command_environment!(Fake);
unused_families!(Fake: ApplicationEnvironment, LocationEnvironment, NetworkEnvironment, ObservationEnvironment, ScreenReaderEnvironment, RegionalEnvironment, DevicePairingEnvironment, ScenarioEnvironment, BatchEnvironment, UpdateEnvironment);

fn metadata() -> ResponseMetadata {
    ResponseMetadata { protocol_version: TrailProtocolVersion::CURRENT, correlation_id: "corr-cli-scroll".to_owned() }
}

#[async_trait]
impl DaemonEnvironment for Fake {
    async fn perform_input(
        &self,
        device_id: &str,
        _action: InputAction,
        _completion: InputCompletionPolicy,
        scroll_into_view: bool,
        _expect_screen_reader: Option<trail_api::ScreenReaderExpectation>,
    ) -> TrailClientResult<ActionReceipt> {
        *locked(&self.input_scroll_into_view) = Some(scroll_into_view);
        Ok(ActionReceipt {
            action_id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee".to_owned(),
            device_id: device_id.to_owned(),
            session_id: "session-cli-scroll".to_owned(),
            generation: 1,
            sequence: 1,
            kind: InputActionKind::Tap,
            scope: InputScope::Element,
            outcome: InputOutcome::Performed,
            action: InputActionSummary::new(InputActionKind::Tap, InputScope::Element),
            resolution: None,
            timing: ActionTiming {
                queue_nanoseconds: 1,
                resolution_nanoseconds: 1,
                dispatch_nanoseconds: 1,
                total_nanoseconds: 3,
            },
            synchronization: None,
            typed_field: None,
            scroll: Some(ScrollOutcome {
                swipes: 2,
                direction: ScrollDirection::Down,
                container_id: None,
                reached_end: false,
            }),
            screen_reader: None,
            metadata: metadata(),
        })
    }

    async fn scroll(&self, device_id: &str, request: ScrollRequest) -> TrailClientResult<ScrollResult> {
        let element = request.until.as_ref().map(|condition| ElementWaitOutcome {
            until: condition.until,
            satisfied: true,
            state: ElementWaitState::Actionable,
            matched_by: Some(ElementMatchKind::Exact),
            text_matched_by: None,
            candidate_count: 1,
            element: None,
            covered_by: None,
            system_owner: None,
        });
        let result = ScrollResult {
            device_id: device_id.to_owned(),
            application_id: request.application_id.clone().unwrap_or_else(|| "app.selected".to_owned()),
            scroll: ScrollOutcome {
                swipes: 3,
                direction: ScrollDirection::Down,
                container_id: Some("node-2".to_owned()),
                reached_end: false,
            },
            element,
            terminal_snapshot: None,
            screen_reader: None,
            metadata: metadata(),
        };
        *locked(&self.call) = Some((device_id.to_owned(), request));
        self.scroll_error.clone().map_or(Ok(result), Err)
    }
}

#[tokio::test]
async fn a_query_scrolls_until_the_element_is_actionable_in_auto_direction_with_the_defaults() {
    let fake = Fake::new();
    let arguments = ["scroll", "Pagar", "--role", "button", "--app", "app.example", "--device", DEVICE];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(locked(&fake.call).as_ref().unwrap().0, DEVICE);
    let request = fake.request();
    assert_eq!(request.application_id.as_deref(), Some("app.example"));
    let until = request.until.unwrap();
    assert_eq!(until.until, ElementWaitUntil::Actionable);
    assert_eq!(until.query.value.as_deref(), Some("Pagar"));
    assert_eq!(until.query.role, Some(PerceptionRole::Button));
    assert_eq!(request.direction, ScrollDirection::Auto);
    assert_eq!(request.within, None);
    assert_eq!(request.max_swipes, ScrollLimits::DEFAULT_MAX_SWIPES);
    assert_eq!(request.timeout_milliseconds, ScrollLimits::DEFAULT_TIMEOUT_MILLISECONDS);
    assert_eq!(fake.harness.output(), "scrolled 3 swipes down · element actionable\n");
}

#[tokio::test]
async fn a_direction_word_can_still_name_a_real_element() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["scroll", "down", "--device", DEVICE]).await, 0, "{}", fake.harness.errors());
    assert_eq!(fake.request().until.unwrap().query.value.as_deref(), Some("down"));
}

#[tokio::test]
async fn only_a_missing_lone_direction_word_suggests_the_option() {
    let cases: [(&[&str], bool); 9] = [
        (&["up"], true),
        (&["down"], true),
        (&["left"], true),
        (&["right"], true),
        (&["auto"], false),
        (&["Pagar"], false),
        (&["down", "--role", "button"], false),
        (&["left", "--direction", "up"], false),
        (&["right", "--until", "appears"], false),
    ];
    for (arguments, suggests) in cases {
        let failure = TrailClientError::new(TrailClientErrorCode::TargetNotFound, "The list ended.")
            .detail("reason", "end_of_list");
        let fake = Fake { scroll_error: Some(failure), ..Fake::new() };
        let all = [&["scroll"], arguments, &["--device", DEVICE, "--json"]].concat();
        assert_eq!(run(&fake, &all).await, 1);
        let hint = format!(
            "The positional argument names an element. To scroll one page, use `trail scroll --direction {}`.",
            arguments[0]
        );
        let mut details = vec![json!({"key": "reason", "value": "end_of_list"})];
        if suggests {
            details.push(json!({"key": "remediation", "value": hint}));
        }
        let envelope: serde_json::Value = serde_json::from_str(&fake.harness.output()).unwrap();
        assert_eq!(envelope["error"]["code"], "target_not_found");
        assert_eq!(envelope["error"]["details"], json!(details));
        let errors = fake.harness.errors();
        assert_eq!(errors.contains(&format!("remediation: {hint}\n")), suggests, "{arguments:?}: {errors}");
        assert_eq!(errors.lines().any(|line| line.starts_with("next:")), !suggests, "{arguments:?}: {errors}");
    }
}

#[tokio::test]
async fn detail_is_not_an_accepted_option() {
    let fake = Fake::new();
    let arguments = ["scroll", "Pagar", "--app", "app.example", "--device", DEVICE, "--detail", "full"];
    assert_ne!(run(&fake, &arguments).await, 0);
    assert!(!fake.reached_the_daemon());
}

#[tokio::test]
async fn no_query_scrolls_one_page_and_every_option_reaches_the_request() {
    let page = Fake::new();
    assert_eq!(run(&page, &["scroll", "--device", DEVICE]).await, 0, "{}", page.harness.errors());
    assert!(page.request().until.is_none());

    let fake = Fake::new();
    let arguments = [
        "scroll",
        "--label",
        "Total",
        "--until",
        "has-text",
        "--text",
        "R$ 10",
        "--direction",
        "up",
        "--within-id",
        "feed",
        "--within-role",
        "list",
        "--max-swipes",
        "4",
        "--timeout-ms",
        "9000",
        "--device",
        DEVICE,
    ];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    let request = fake.request();
    let until = request.until.unwrap();
    assert_eq!(until.until, ElementWaitUntil::HasText);
    assert_eq!(until.text.as_deref(), Some("R$ 10"));
    assert_eq!(until.query.label.as_deref(), Some("Total"));
    assert_eq!(request.direction, ScrollDirection::Up);
    let within = request.within.unwrap();
    assert_eq!(within.accessibility_identifier.as_deref(), Some("feed"));
    assert_eq!(within.role, Some(PerceptionRole::List));
    assert_eq!(request.max_swipes, 4);
    assert_eq!(request.timeout_milliseconds, 9_000);
}

#[tokio::test]
async fn json_emits_one_envelope_with_the_outcome() {
    let fake = Fake::new();
    assert_eq!(run(&fake, &["scroll", "--device", DEVICE, "--json"]).await, 0, "{}", fake.harness.errors());
    let envelope = fake.harness.json();
    assert_eq!(envelope["command"], json!("scroll"));
    // The ScrollBrief: flat movement, no container id, no metadata.
    assert_eq!(envelope["data"], json!({"swipes": 3, "direction": "down", "reachedEnd": false}));
    assert_eq!(fake.harness.output().lines().count(), 1);
}

#[tokio::test]
async fn bad_combinations_are_refused_before_any_device_is_touched() {
    let cases: [&[&str]; 6] = [
        &["scroll", "--until", "appears"],
        &["scroll", "Pagar", "--until", "disappears"],
        &["scroll", "Pagar", "--direction", "sideways"],
        &["scroll", "Pagar", "--max-swipes", "0"],
        &["scroll", "Pagar", "--within-role", "nope"],
        &["scroll", "Pagar", "--text", "x", "--until", "actionable"],
    ];
    for case in cases {
        let fake = Fake::new();
        let mut arguments = case.to_vec();
        arguments.extend(["--device", DEVICE]);
        assert_ne!(run(&fake, &arguments).await, 0, "{arguments:?} should fail");
        assert!(!fake.reached_the_daemon(), "{arguments:?} reached the daemon");
    }
}

#[tokio::test]
async fn input_takes_scroll_into_view_for_an_element_action_and_refuses_it_for_a_point() {
    let fake = Fake::new();
    let arguments = ["tap", "Pagar", "--app", "app.example", "--scroll-into-view", "--device", DEVICE];
    assert_eq!(run(&fake, &arguments).await, 0, "{}", fake.harness.errors());
    assert_eq!(*locked(&fake.input_scroll_into_view), Some(true));

    let point = Fake::new();
    let arguments = ["tap", "--at", "0.5,0.5", "--scroll-into-view", "--device", DEVICE];
    assert_ne!(run(&point, &arguments).await, 0);
    assert_eq!(*locked(&point.input_scroll_into_view), None);
}
