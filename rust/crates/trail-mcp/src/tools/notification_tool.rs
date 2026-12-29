//! Simulated pushes on iOS and Android, and the Android notification shade.

use crate::arguments::{TrailMcpArgumentError, decode};
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;
use trail_client::NotificationAction;

fn receipt() -> serde_json::Value {
    schema::root_object(
        &[
            ("operation", schema::enumeration(&["send_push", "open_notifications"])),
            ("applicationId", schema::string()),
            ("deviceId", schema::string()),
            ("notificationsAllowed", schema::boolean()),
        ],
        &["operation", "deviceId"],
    )
}

pub(crate) fn send_push() -> Tool {
    Tool {
        name: "send_push".into(),
        title: "Send a simulated push".into(),
        description: "Send a simulated push to iOS Simulator or a debuggable Android app with Firebase. Use title, body and string data or a complete payload. Acceptance only. Tap the iOS banner. On Android, check notificationsAllowed and use open_notifications.".into(),
        input_schema: schema::root_object(&[
            ("applicationId", schema::described_string("Bundle ID or package name.")),
            ("deviceId", support::device_id_schema()),
            ("title", schema::string()),
            ("body", schema::string()),
            ("data", schema::bounded_array(schema::object(&[("key", schema::string()), ("value", schema::string())], &["key", "value"]), 100)),
            ("payload", serde_json::json!({"type":"object", "additionalProperties":true, "description":"APNs with aps on iOS, or notification and/or data on Android."})),
        ], &["applicationId"]),
        annotations: support::mutating_annotations("Send a simulated push", false, false),
        output_schema: Some(receipt()),
        meta: None,
    }
}

pub(crate) fn open_notifications() -> Tool {
    Tool {
        name: "open_notifications".into(),
        title: "Open notifications".into(),
        description: "Opens the Android notification shade. Use snapshot and tap with applicationId set to com.android.systemui to read and open a notification.".into(),
        input_schema: schema::root_object(&[("deviceId", support::device_id_schema())], &[]),
        annotations: support::mutating_annotations("Open notifications", false, true),
        output_schema: Some(receipt()),
        meta: None,
    }
}

pub(super) fn bind(handlers: &mut Handlers) {
    handlers.tool("send_push", send);
    handlers.tool("open_notifications", open);
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Push {
    device_id: Option<String>,
    application_id: String,
    title: Option<String>,
    body: Option<String>,
    data: Option<Vec<DataField>>,
    payload: Option<std::collections::BTreeMap<String, serde_json::Value>>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct DataField {
    key: String,
    value: String,
}

async fn send(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    if arguments.values().any(serde_json::Value::is_null) {
        return Err(TrailMcpArgumentError::new("Omit unused push fields instead of passing null.").into());
    }
    if let Some(payload) = arguments.get("payload") {
        if !payload.is_object() {
            return Err(TrailMcpArgumentError::new("Provide the push payload as a JSON object.").into());
        }
        if ["title", "body", "data"].iter().any(|key| arguments.contains_key(*key)) {
            return Err(TrailMcpArgumentError::new("Use payload without title, body or data.").into());
        }
    }
    let push: Push = decode(arguments, &["deviceId", "applicationId", "title", "body", "data", "payload"])?;
    let device = context.device(push.device_id.as_deref())?;
    let mut data = std::collections::BTreeMap::new();
    for field in push.data.unwrap_or_default() {
        if data.insert(field.key, field.value).is_some() {
            return Err(TrailMcpArgumentError::new("Use each push data key only once.").into());
        }
    }
    let action = NotificationAction::SendPush {
        application_id: push.application_id,
        title: push.title,
        body: push.body,
        data: (!data.is_empty()).then_some(data),
        payload: push.payload,
    };
    let result = context.client.perform_notification(&device, action).await?;
    answer(&result.text(), &result)
}

async fn open(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    #[derive(Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Device {
        device_id: Option<String>,
    }
    let input: Device = decode(arguments, &["deviceId"])?;
    let device = context.device(input.device_id.as_deref())?;
    let result = context.client.perform_notification(&device, NotificationAction::OpenNotifications).await?;
    answer(&result.text(), &result)
}
