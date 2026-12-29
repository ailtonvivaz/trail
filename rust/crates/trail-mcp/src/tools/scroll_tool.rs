//! The tools of this group: names, text, schemas and hints, and what each one does.

use crate::arguments::{self, decode};
use crate::common;
use crate::result::ToolFailure;
use crate::schema;
use crate::support;
use crate::support::{QUERY_KEYS, QueryArguments, UntilArguments, text_queries};
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer, refuse};
use crate::values::*;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use trail_client_models::{
    PerceptionFormat, ScreenReaderExpectation, ScrollBrief, ScrollDirection, ScrollLimits, ScrollOptions,
    ScrollRequest, ScrollResult,
};

pub(crate) fn scroll() -> Tool {
    Tool {
        name: "scroll".into(),
        title: "Scroll".into(),
        description: "Scrolls the app until an element qualifies (until: an element query plus appears, actionable (default) or hasText), or one page without until. direction auto follows the target, or goes down and turns back once at the end; up, down, left, right say where the content advances. within names the container (default: the target's scrollable ancestor, else the largest on screen). Answers swipes, direction, reachedEnd, element.state when there is a target, and screen (lines; elements with format full). Failures say swipes and direction: target_not_found (reason end_of_list, max_swipes, text_mismatch), target_not_actionable (reason target_covered, target_not_hittable), target_ambiguous, scroll_container_not_found, timeout. Use this instead of swipe plus snapshot loops; to act on the element after, use tap (or another input tool) with scrollIntoView.".into(),
        input_schema: schema::root_object(&[("applicationId", schema::described_string("Scroll the selected app in focus or the focused app.")),("deviceId", support::device_id_schema()),("direction", schema::described_enumeration("Where the content advances: down reveals what is below. auto (default) follows the target.", &values::<ScrollDirection>())),("expectScreenReader", schema::enumeration(&["on","off"])),("format", schema::described_enumeration("compact (default): one line per element (`e12 button \"Pay\" #pay [disabled]`) plus state. full: the elements as JSON with frames and stable IDs.", &values::<PerceptionFormat>())),("maxSwipes", schema::integer_range(Some(1), Some(50))),("timeoutMs", schema::integer_range(Some(1), Some(60000))),("until", schema::object(&[("query", query_schema()),("text", schema::described_string("Only with until=hasText.")),("until", schema::described_enumeration("appears: on screen. actionable (default): on screen, enabled, not moving, nothing on top. hasText: on screen with value/label/title equal to text.", &["appears","actionable","hasText"]))], &["query"])),("within", query_schema())], &[]),
        annotations: support::mutating_annotations("Scroll", false, false),
        output_schema: Some(schema::root_object(&[("direction", schema::enumeration(&values::<ScrollDirection>())),("element", schema::object(&[("state", schema::enumeration(&values::<ElementWaitState>()))], &["state"])),("reachedEnd", schema::boolean()),("screen", schema::object(&[("app", schema::string()),("elements", schema::bounded_array(common::agent_perception_element(), 128)),("keyboard", schema::boolean()),("lines", schema::array(schema::string())),("omitted", schema::integer_range(Some(1), None)),("presence", schema::enumeration(&values::<ApplicationPresence>())),("readiness", schema::enumeration(&values::<PerceptionReadiness>())),("screenReader", schema::enumeration(&values::<ScreenReaderKind>())),("truncated", schema::boolean())], &["app"])),("swipes", schema::integer_range(Some(0), None))], &["swipes","direction","reachedEnd"])),
        meta: None,
    }
}

fn query_schema() -> Value {
    json!({"anyOf": [json!({"minLength": 1,"type": "string"}),json!({"additionalProperties": false,"anyOf": [json!({"required": ["value"]}),json!({"required": ["label"]}),json!({"required": ["accessibilityIdentifier"]}),json!({"required": ["role"]}),json!({"required": ["elementId"]})],"properties": json!({"accessibilityIdentifier": schema::string(),"elementId": schema::string(),"index": schema::integer_range(Some(0), None),"label": schema::string(),"role": role_schema(),"value": schema::string()}),"type": "object"})]})
}

fn role_schema() -> Value {
    schema::enumeration(&values::<PerceptionRole>())
}

pub(crate) fn take_full_page_screenshot() -> Tool {
    Tool {
        name: "take_full_page_screenshot".into(),
        title: "Take a Full-Page Screenshot".into(),
        description: "Scrolls from top to bottom, joins pages into one PNG and tries to return to the starting position. Scrolling can load content, send analytics or mark items as seen. Use within as in scroll to choose a vertical container. Trail uses the largest by default. At maxPages (10) or timeoutMs (30000), returns the pages joined so far. Use take_screenshot for the visible screen.".into(),
        input_schema: schema::root_object(&[
            ("deviceId",support::device_id_schema()),
            ("applicationId",schema::string()),
            ("within",query_schema()),
            ("maxPages",schema::integer_range(Some(1),Some(50))),
            ("timeoutMs",schema::integer_range(Some(1),Some(60000))),
        ],&[]),
        annotations: support::mutating_annotations("Take a Full-Page Screenshot",false,false),
        output_schema: Some(schema::root_object(&[
            ("deviceId",schema::string()),
            ("pages",schema::integer_range(Some(1),Some(50))),
            ("stop",schema::enumeration(&["end","maxPages","timeout","size"])),
            ("reachedEnd",schema::boolean()),
            ("positionRestored",schema::boolean()),
        ],&["deviceId","pages","stop","reachedEnd","positionRestored"])),
        meta: None,
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct FullPageArguments {
    device_id: Option<String>,
    application_id: Option<String>,
    within: Option<QueryArguments>,
    max_pages: Option<i64>,
    timeout_ms: Option<i64>,
}

async fn full_page(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments = text_queries(arguments);
    if let Some(within) = arguments.get("within") {
        arguments::object(Some(within), "within", QUERY_KEYS)?;
    }
    let options: FullPageArguments =
        decode(arguments, &["deviceId", "applicationId", "within", "maxPages", "timeoutMs"])?;
    let device = context.device(options.device_id.as_deref())?;
    let request = ScrollRequest::for_full_page(ScrollOptions {
        application_id: options.application_id,
        within: options.within.map(QueryArguments::query).transpose()?,
        max_swipes: options.max_pages.unwrap_or(10),
        timeout_milliseconds: u64::try_from(options.timeout_ms.unwrap_or(30000)).unwrap_or(0),
        ..Default::default()
    })?;
    let image = context.client.full_page_screenshot(&device, request).await?;
    let details = json!({"deviceId":device,"pages":image.pages,"stop":image.stop,
        "reachedEnd":image.stop == "end","positionRestored":image.restored});
    crate::result::image(&image.summary(), &image.png, "image/png", details, Vec::new())
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("take_full_page_screenshot", full_page);
    handlers.tool("scroll", run);
}

const KEYS: &[&str] = &[
    "deviceId",
    "applicationId",
    "until",
    "direction",
    "within",
    "maxSwipes",
    "timeoutMs",
    "format",
    "expectScreenReader",
];

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Arguments {
    device_id: Option<String>,
    application_id: Option<String>,
    until: Option<UntilArguments>,
    direction: Option<ScrollDirection>,
    within: Option<QueryArguments>,
    max_swipes: Option<i64>,
    timeout_ms: Option<i64>,
    format: Option<PerceptionFormat>,
    expect_screen_reader: Option<ScreenReaderExpectation>,
}

impl Arguments {
    fn request(self) -> Result<ScrollRequest, ToolFailure> {
        let timeout_milliseconds = match self.timeout_ms.map(u64::try_from) {
            None => ScrollLimits::DEFAULT_TIMEOUT_MILLISECONDS,
            Some(Ok(timeout)) if timeout >= 1 => timeout,
            Some(_) => return refuse("timeoutMs must be at least 1."),
        };
        Ok(ScrollRequest::new(ScrollOptions {
            application_id: self.application_id,
            until: self.until.map(UntilArguments::condition).transpose()?,
            direction: self.direction.unwrap_or(ScrollDirection::Auto),
            within: self.within.map(QueryArguments::query).transpose()?,
            max_swipes: self.max_swipes.unwrap_or(ScrollLimits::DEFAULT_MAX_SWIPES),
            timeout_milliseconds,
            expect_screen_reader: self.expect_screen_reader,
        })?)
    }
}

async fn run(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let arguments = text_queries(arguments);
    arguments::reject_unknown_keys(&arguments, KEYS, None)?;
    if let Some(until) = arguments.get("until") {
        UntilArguments::check_keys(until)?;
    }
    if let Some(within) = arguments.get("within") {
        arguments::object(Some(within), "within", QUERY_KEYS)?;
    }
    let arguments: Arguments = decode(arguments, KEYS)?;
    let device = context.device(arguments.device_id.as_deref())?;
    let format = arguments.format.unwrap_or(PerceptionFormat::Compact);
    let result = context.client.scroll_agent(&device, arguments.request()?).await?;
    if let Some(terminal) = &result.terminal_snapshot {
        context.observations.record_snapshot(terminal, Some(&device));
    }
    answer(&summary(&result), &ScrollBrief::new(&result, format))
}

fn summary(result: &ScrollResult) -> String {
    let outcome = &result.scroll;
    let plural = if outcome.swipes == 1 { "" } else { "s" };
    let mut text = format!("Scrolled {} swipe{plural} {}", outcome.swipes, outcome.direction.as_str());
    if outcome.reached_end {
        text += ", end of the container";
    }
    if let Some(element) = &result.element {
        text += &format!("; element {}", element.state.as_str());
        if element.satisfied {
            text += " (satisfied)";
        }
    }
    text + "."
}
