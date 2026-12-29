//! Simulated pushes to Android test apps and opening the notification shade.

use crate::arguments::decode;
use crate::schema;
use crate::support;
use crate::tool::Tool;
use crate::tool_context::{Handlers, ToolAnswer, ToolArguments, ToolContext, answer};
use serde::Deserialize;
use serde_json::json;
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
        description: "Simulates a Firebase message for your debuggable Android test app. Provide a notification title or body, data with string values, or both. The receipt confirms receiver acceptance. Check notificationsAllowed, then use open_notifications to look for the alert.".into(),
        input_schema: schema::root_object(&[
            ("applicationId", schema::described_string("Package name of your test app.")),
            ("deviceId", support::device_id_schema()),
            ("title", schema::string()),
            ("body", schema::string()),
            ("data", json!({"type":"object", "additionalProperties":{"type":"string"}})),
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
    data: Option<std::collections::BTreeMap<String, String>>,
}

async fn send(context: ToolContext, arguments: ToolArguments) -> ToolAnswer {
    let push: Push = decode(arguments, &["deviceId", "applicationId", "title", "body", "data"])?;
    let device = context.device(push.device_id.as_deref())?;
    let action = NotificationAction::SendPush {
        application_id: push.application_id,
        title: push.title,
        body: push.body,
        data: push.data,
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
