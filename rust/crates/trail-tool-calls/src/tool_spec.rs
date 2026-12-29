//! The tools a plan can call: their argument keys, how each reads in a line, and how its arguments
//! become the wire request of its own call.

use std::collections::BTreeSet;

use trail_application::{NotificationOperation, PushMessage, url_string_with_scheme};
use trail_base::shortest_decimal;

use crate::step_reader::StepReader;
use crate::{
    ToolCall, ToolCallApplication, ToolCallAssertion, ToolCallError, ToolCallInput, ToolCallObject, ToolCallScroll,
    ToolCallValue, ToolCallVariables, ToolCallWait,
};

/// The defaults a tool applies to an argument left out, the same numbers its single call uses.
pub struct ToolCallDefaults;

impl ToolCallDefaults {
    pub const LONG_PRESS_MILLISECONDS: i64 = 650;
    pub const SWIPE_MILLISECONDS: i64 = 300;
    pub const BUTTON_HOLD_MILLISECONDS: i64 = 100;
    pub const SYNCHRONIZATION_TIMEOUT_MILLISECONDS: i64 = 10_000;
    pub const POLL_INTERVAL_MILLISECONDS: i64 = 100;
    pub const QUIET_WINDOW_MILLISECONDS: i64 = 300;
    pub const VISUAL_DIFFERENCE_THRESHOLD_PERMILLE: i64 = 20;
}

type Keys = &'static [&'static str];
type Built<T = ToolCall> = Result<T, ToolCallError>;

pub(crate) struct ToolSpec {
    pub(crate) name: &'static str,
    kind: ToolKind,
}

#[derive(Clone, Copy)]
enum ToolKind {
    /// An input action of the wire kind `kind`; `keys` are the ones it takes beside its target's.
    Input {
        kind: &'static str,
        target: Target,
        keys: Keys,
    },
    Scroll,
    WaitForElement,
    WaitForSettled,
    AssertElement,
    SendPush,
    OpenNotifications,
    /// The operations of the tool, the first being the default of a tool that has one.
    Application {
        operations: Keys,
        keys: Keys,
    },
}

#[derive(Clone, Copy)]
enum Target {
    /// `point` or `query`, exactly one.
    Either,
    /// Only the screen (`point`, `from`/`to` or nothing).
    Screen,
    /// Only an element (`query`).
    Element,
    /// The focused field, or an element with `query`.
    FocusedOrElement,
}

const INPUT_KEYS: Keys = &["completion", "expectScreenReader"];
const ELEMENT_KEYS: Keys = &["query", "application", "scrollIntoView"];
const ELEMENT_WAIT_KEYS: Keys =
    &["applicationId", "query", "until", "text", "timeoutMilliseconds", "pollIntervalMilliseconds"];
const WAIT_POLICY_KEYS: Keys = &[
    "signal",
    "timeoutMilliseconds",
    "pollIntervalMilliseconds",
    "quietWindowMilliseconds",
    "visualDifferenceThresholdPermille",
];
const SCROLL_KEYS: Keys =
    &["applicationId", "until", "direction", "within", "maxSwipes", "timeoutMs", "expectScreenReader"];

const fn input(name: &'static str, kind: &'static str, target: Target, keys: Keys) -> ToolSpec {
    ToolSpec { name, kind: ToolKind::Input { kind, target, keys } }
}

const fn application(name: &'static str, operations: Keys, keys: Keys) -> ToolSpec {
    ToolSpec { name, kind: ToolKind::Application { operations, keys } }
}

impl ToolSpec {
    /// In the order they are documented.
    pub(crate) const ALL: &'static [Self] = &[
        input("tap", "tap", Target::Either, &["fingers"]),
        input("double_tap", "doubleTap", Target::Either, &[]),
        input("long_press", "longPress", Target::Either, &["durationMilliseconds"]),
        input("swipe", "swipe", Target::Screen, &["from", "to", "durationMilliseconds", "fingers"]),
        input("type_text", "type", Target::FocusedOrElement, &["text"]),
        input("fill", "fill", Target::Element, &["text"]),
        input("clear_text", "fill", Target::Element, &[]),
        input("press_key", "pressKey", Target::Screen, &["key", "modifiers"]),
        input("press_button", "pressButton", Target::Screen, &["button", "holdMilliseconds"]),
        input("go_back", "back", Target::Screen, &["bestEffort"]),
        input("go_home", "home", Target::Screen, &[]),
        Self { name: "scroll", kind: ToolKind::Scroll },
        Self { name: "wait_for_element", kind: ToolKind::WaitForElement },
        Self { name: "wait_for_settled", kind: ToolKind::WaitForSettled },
        Self { name: "assert_element", kind: ToolKind::AssertElement },
        application("launch_app", &["launch", "activate"], &["applicationId", "relaunch", "arguments"]),
        application("open_url", &["open_url"], &["url"]),
        application("terminate_app", &["terminate"], &["applicationId"]),
        application("erase_app", &["uninstall", "reset", "clear_data"], &["applicationId"]),
        Self { name: "send_push", kind: ToolKind::SendPush },
        Self { name: "open_notifications", kind: ToolKind::OpenNotifications },
    ];

    pub(crate) fn named(name: &str) -> Option<&'static Self> {
        Self::ALL.iter().find(|spec| spec.name == name)
    }

    pub(crate) fn keys(&self) -> BTreeSet<&'static str> {
        let (own, shared): (Keys, &[Keys]) = match self.kind {
            ToolKind::Input { target, keys, .. } => match target {
                Target::Either => (keys, &[INPUT_KEYS, ELEMENT_KEYS, &["point"]]),
                Target::Element | Target::FocusedOrElement => (keys, &[INPUT_KEYS, ELEMENT_KEYS]),
                Target::Screen => (keys, &[INPUT_KEYS]),
            },
            ToolKind::SendPush => (&["applicationId", "title", "body", "data", "payload"], &[]),
            ToolKind::OpenNotifications => (&[], &[]),
            ToolKind::Scroll => (SCROLL_KEYS, &[]),
            ToolKind::WaitForElement | ToolKind::AssertElement => (ELEMENT_WAIT_KEYS, &[]),
            ToolKind::WaitForSettled => (WAIT_POLICY_KEYS, &[&["applicationId"]]),
            ToolKind::Application { operations: [_], keys } => (keys, &[]),
            ToolKind::Application { keys, .. } => (keys, &[&["operation"]]),
        };
        own.iter().chain(shared.iter().copied().flatten()).copied().collect()
    }

    /// The step in a few words: the tool, its target and what it waits for.
    pub(crate) fn summary(&self, arguments: &ToolCallObject) -> String {
        let said = |key: &str| describe(arguments.get(key));
        let words = match self.kind {
            ToolKind::Input { .. } => vec![describe_target(arguments)],
            ToolKind::Scroll => {
                let target = match arguments.get("until") {
                    Some(ToolCallValue::Object(until)) => describe_target(until),
                    _ => None,
                };
                vec![said("direction"), target.map(|target| format!("to {target}"))]
            }
            ToolKind::WaitForElement | ToolKind::AssertElement => vec![describe_target(arguments), said("until")],
            ToolKind::SendPush => vec![said("applicationId")],
            ToolKind::OpenNotifications => Vec::new(),
            ToolKind::WaitForSettled => Vec::new(),
            ToolKind::Application { .. } => vec![said("operation"), said("applicationId"), said("url")],
        };
        words.into_iter().flatten().fold(self.name.to_owned(), |line, word| format!("{line} {word}"))
    }

    /// The wire request of the call, from arguments whose keys the tool takes.
    pub(crate) fn build(&self, reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
        match self.kind {
            ToolKind::Input { kind, target, .. } => self.input(reader, arguments, kind, target),
            ToolKind::SendPush => push(reader, arguments),
            ToolKind::OpenNotifications => Ok(ToolCall::Notification(NotificationOperation::OpenNotifications)),
            ToolKind::Scroll => scroll(reader, arguments),
            ToolKind::WaitForElement => wait_for_element(reader, arguments),
            ToolKind::WaitForSettled => wait_for_settled(reader, arguments),
            ToolKind::AssertElement => assert_element(reader, arguments),
            ToolKind::Application { operations, .. } => self.application(reader, arguments, operations),
        }
    }

    fn input(&self, reader: &StepReader<'_>, arguments: &ToolCallObject, kind: &'static str, target: Target) -> Built {
        let name = self.name;
        let query = reader.query(arguments.get("query"), "query")?;
        match target {
            Target::Either if arguments.contains_key("point") == query.is_some() => {
                return Err(reader.error(None, format!("{name} takes either point or query.")));
            }
            Target::Element if query.is_none() => return Err(missing_query(reader)),
            _ => {}
        }
        let targets_element = query.is_some();
        let mut action = ToolCallObject::new();
        match query {
            Some(query) => {
                action.insert("scope".to_owned(), "element".into());
                action.insert("query".to_owned(), query);
                let foreground = || ToolCallValue::Object([("kind".to_owned(), "foreground".into())].into());
                let application = arguments.get("application").cloned().unwrap_or_else(foreground);
                action.insert("application".to_owned(), application);
            }
            None => {
                if let Some(key) =
                    ["application", "scrollIntoView"].into_iter().find(|key| arguments.contains_key(*key))
                {
                    return Err(reader.error(Some(key), format!("{key} goes with query.")));
                }
                action.insert("scope".to_owned(), "physical".into());
            }
        }
        action.insert("kind".to_owned(), kind.into());
        for key in ["point", "from", "to", "text", "key", "modifiers", "button", "fingers"] {
            if let Some(value) = arguments.get(key) {
                action.insert(key.to_owned(), value.clone());
            }
        }
        if action.get("fingers") == Some(&ToolCallValue::Integer(1)) {
            action.remove("fingers");
        }
        let mut given_or = |key: &str, default: ToolCallValue| {
            action.insert(key.to_owned(), arguments.get(key).cloned().unwrap_or(default));
        };
        match name {
            "long_press" => {
                given_or("durationMilliseconds", ToolCallValue::Integer(ToolCallDefaults::LONG_PRESS_MILLISECONDS));
            }
            "swipe" => given_or("durationMilliseconds", ToolCallValue::Integer(ToolCallDefaults::SWIPE_MILLISECONDS)),
            "press_button" => {
                given_or("holdMilliseconds", ToolCallValue::Integer(ToolCallDefaults::BUTTON_HOLD_MILLISECONDS));
            }
            "go_back" => given_or("bestEffort", ToolCallValue::Bool(false)),
            "fill" | "clear_text" => given_or("text", "".into()),
            _ => {}
        }
        let completion = arguments.get("completion").map(|value| policy(value.clone(), None));
        Ok(ToolCall::Input(ToolCallInput {
            action: reader.wire(&ToolCallValue::Object(action), None)?,
            completion: completion.map(|policy| reader.wire(&policy, Some("completion"))).transpose()?,
            expect_screen_reader: optional_wire(reader, arguments, "expectScreenReader")?,
            scroll_into_view: reader.bool(arguments.get("scrollIntoView"), "scrollIntoView")?.unwrap_or(false),
            targets_element,
        }))
    }

    fn application(&self, reader: &StepReader<'_>, arguments: &ToolCallObject, operations: Keys) -> Built {
        let choices = operations.join(", ");
        let operation = match arguments.get("operation") {
            Some(ToolCallValue::String(named)) if operations.contains(&named.as_str()) => named,
            Some(_) => return Err(reader.error(Some("operation"), format!("operation is one of {choices}."))),
            None if self.name == "erase_app" => {
                return Err(reader.error(Some("operation"), format!("Missing argument operation: {choices}.")));
            }
            None => operations[0],
        };
        let url = reader.text(arguments.get("url"), "url")?;
        if self.name == "open_url" && url.as_deref().and_then(url_string_with_scheme).is_none() {
            return Err(reader.error(Some("url"), "url is an absolute URL."));
        }
        let operation = reader.wire(&operation.into(), Some("operation"))?;
        let list = match arguments.get("arguments") {
            None => None,
            Some(value) => {
                Some(texts(value).ok_or_else(|| reader.error(Some("arguments"), "arguments is a list of text."))?)
            }
        };
        Ok(ToolCall::Application(ToolCallApplication {
            operation,
            application_id: reader.text(arguments.get("applicationId"), "applicationId")?,
            url,
            relaunch: reader.bool(arguments.get("relaunch"), "relaunch")?,
            arguments: list,
        }))
    }
}

fn push(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
    if arguments.contains_key("payload") && ["title", "body", "data"].iter().any(|key| arguments.contains_key(*key)) {
        return Err(reader.error(Some("payload"), "Use a complete payload or provide title, body and data separately."));
    }
    if let Some((field, _)) = arguments.iter().find(|(_, value)| matches!(value, ToolCallValue::Null)) {
        return Err(reader.error(Some(field), "Omit unused push fields instead of passing null."));
    }
    let application_id = reader
        .text(arguments.get("applicationId"), "applicationId")?
        .ok_or_else(|| reader.error(Some("applicationId"), "Name the app to test."))?;
    let message = PushMessage::new(
        application_id,
        reader.text(arguments.get("title"), "title")?,
        reader.text(arguments.get("body"), "body")?,
        optional_wire(reader, arguments, "data")?,
        optional_wire(reader, arguments, "payload")?,
    )
    .map_err(|error| reader.error(error.detail_value("field"), error.message.clone()))?;
    Ok(ToolCall::Notification(NotificationOperation::SendPush(message)))
}

/// Every item of a list of texts; `None` for anything else.
fn texts(value: &ToolCallValue) -> Option<Vec<String>> {
    let ToolCallValue::Array(items) = value else { return None };
    items
        .iter()
        .map(|item| match item {
            ToolCallValue::String(text) => Some(text.clone()),
            _ => None,
        })
        .collect()
}

fn optional_wire<Wire: serde::de::DeserializeOwned>(
    reader: &StepReader<'_>,
    arguments: &ToolCallObject,
    key: &str,
) -> Built<Option<Wire>> {
    arguments.get(key).map(|value| reader.wire(value, Some(key))).transpose()
}

fn missing_query(reader: &StepReader<'_>) -> ToolCallError {
    reader.error(Some("query"), "Missing argument query.")
}

/// A completion or wait policy with the knobs it leaves out filled, as the single call does.
fn policy(value: ToolCallValue, mode: Option<&str>) -> ToolCallValue {
    let ToolCallValue::Object(mut policy) = value else { return value };
    if let Some(mode) = mode {
        policy.insert("mode".to_owned(), mode.into());
    }
    let mut fill = |key: &str, default: ToolCallValue| policy.entry(key.to_owned()).or_insert(default).clone();
    fill("signal", "semantic".into());
    let timeout =
        fill("timeoutMilliseconds", ToolCallValue::Integer(ToolCallDefaults::SYNCHRONIZATION_TIMEOUT_MILLISECONDS));
    // Left-out knobs never exceed a short timeout the step gave.
    let within = |default: i64| match timeout {
        ToolCallValue::Integer(timeout) => ToolCallValue::Integer(default.min(timeout)),
        _ => ToolCallValue::Integer(default),
    };
    fill("pollIntervalMilliseconds", within(ToolCallDefaults::POLL_INTERVAL_MILLISECONDS));
    fill("quietWindowMilliseconds", within(ToolCallDefaults::QUIET_WINDOW_MILLISECONDS));
    fill(
        "visualDifferenceThresholdPermille",
        ToolCallValue::Integer(ToolCallDefaults::VISUAL_DIFFERENCE_THRESHOLD_PERMILLE),
    );
    ToolCallValue::Object(policy)
}

/// The wait of `mode` with the knobs of `keys` the step gave.
fn wait(
    reader: &StepReader<'_>,
    arguments: &ToolCallObject,
    keys: Keys,
    mode: &str,
    element: Option<trail_api::ElementWaitCondition>,
) -> Built {
    let mut knobs: ToolCallObject =
        keys.iter().filter_map(|key| Some(((*key).to_owned(), arguments.get(*key)?.clone()))).collect();
    if let Some(timeout) = reader.step_timeout {
        knobs.entry("timeoutMilliseconds".to_owned()).or_insert(ToolCallValue::Integer(timeout));
    }
    let application_id = reader.text(arguments.get("applicationId"), "applicationId")?;
    if let Some(application_id) = &application_id {
        knobs.insert("applicationId".to_owned(), application_id.as_str().into());
    }
    let policy = reader.wire(&policy(ToolCallValue::Object(knobs), Some(mode)), None)?;
    Ok(ToolCall::Wait(ToolCallWait { application_id, policy, element }))
}

fn wait_for_settled(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
    wait(reader, arguments, WAIT_POLICY_KEYS, "settled", None)
}

fn wait_for_element(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
    let element = condition(reader, arguments)?;
    wait(reader, arguments, &["timeoutMilliseconds", "pollIntervalMilliseconds"], "element", Some(element))
}

fn assert_element(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
    let given = |key: &str| reader.integer(arguments.get(key), key);
    Ok(ToolCall::AssertElement(ToolCallAssertion {
        application_id: reader.text(arguments.get("applicationId"), "applicationId")?,
        element: condition(reader, arguments)?,
        timeout_milliseconds: given("timeoutMilliseconds")?.or(reader.step_timeout),
        poll_interval_milliseconds: given("pollIntervalMilliseconds")?,
    }))
}

fn condition(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built<trail_api::ElementWaitCondition> {
    let query = reader.query(arguments.get("query"), "query")?.ok_or_else(|| missing_query(reader))?;
    let mut condition = ToolCallObject::from([("query".to_owned(), query)]);
    for key in ["until", "text"] {
        if let Some(value) = arguments.get(key) {
            condition.insert(key.to_owned(), value.clone());
        }
    }
    reader.wire(&ToolCallValue::Object(condition), None)
}

fn scroll(reader: &StepReader<'_>, arguments: &ToolCallObject) -> Built {
    let until = match arguments.get("until") {
        None => None,
        Some(ToolCallValue::Object(until)) => {
            if let Some(unknown) = until.keys().find(|key| !["query", "until", "text"].contains(&key.as_str())) {
                let field = format!("until.{unknown}");
                return Err(reader.error(Some(&field), format!("Unknown argument {field}.")));
            }
            // A target to scroll to is actionable unless said otherwise, as the single call reads it.
            let mut until = until.clone();
            let state = if until.contains_key("text") { "hasText" } else { "actionable" };
            until.entry("until".to_owned()).or_insert(state.into());
            Some(condition(reader, &until)?)
        }
        Some(_) => return Err(reader.error(Some("until"), "until is an object with query, until and text.")),
    };
    let within = reader.query(arguments.get("within"), "within")?;
    Ok(ToolCall::Scroll(ToolCallScroll {
        until,
        within: within.map(|query| reader.wire(&query, Some("within"))).transpose()?,
        direction: optional_wire(reader, arguments, "direction")?,
        expect_screen_reader: optional_wire(reader, arguments, "expectScreenReader")?,
        application_id: reader.text(arguments.get("applicationId"), "applicationId")?,
        max_swipes: reader.integer(arguments.get("maxSwipes"), "maxSwipes")?,
        timeout_milliseconds: reader.integer(arguments.get("timeoutMs"), "timeoutMs")?,
    }))
}

/// The target as a person reads it: `@e3`, `"Save"`, `id login.email`, `0.5,0.8`.
fn describe_target(arguments: &ToolCallObject) -> Option<String> {
    let point = |key: &str| describe_point(arguments.get(key));
    if let Some(point) = point("point") {
        return Some(point);
    }
    if let (Some(from), Some(to)) = (point("from"), point("to")) {
        return Some(format!("{from} → {to}"));
    }
    match arguments.get("query") {
        Some(ToolCallValue::String(text)) if ToolCallVariables::is_element_reference(text) => Some(text.clone()),
        Some(ToolCallValue::String(text)) => Some(format!("\"{text}\"")),
        Some(ToolCallValue::Object(query)) => {
            let said = |key: &str| describe(query.get(key));
            let reference = said("elementId").map(|id| if id.starts_with('@') { id } else { format!("@{id}") });
            let parts = [
                reference,
                said("accessibilityIdentifier").map(|id| format!("id {id}")),
                said("label").map(|label| format!("label \"{label}\"")),
                said("value").map(|value| format!("\"{value}\"")),
                said("role"),
            ];
            let parts: Vec<String> = parts.into_iter().flatten().collect();
            (!parts.is_empty()).then(|| parts.join(" "))
        }
        _ => describe(arguments.get("key")).or_else(|| describe(arguments.get("button"))),
    }
}

fn describe_point(value: Option<&ToolCallValue>) -> Option<String> {
    let Some(ToolCallValue::Object(point)) = value else { return None };
    let number = |key: &str| match point.get(key)? {
        ToolCallValue::Integer(number) => Some(number.to_string()),
        ToolCallValue::Unsigned(number) => Some(number.to_string()),
        ToolCallValue::Number(number) => Some(shortest_decimal(*number)),
        _ => None,
    };
    Some(format!("{},{}", number("x")?, number("y")?))
}

fn describe(value: Option<&ToolCallValue>) -> Option<String> {
    match value {
        Some(ToolCallValue::String(text)) => Some(text.clone()),
        _ => None,
    }
}
