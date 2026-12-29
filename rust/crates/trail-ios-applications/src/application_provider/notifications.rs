//! Local pushes go to the named simulator and app. A successful command confirms
//! simulator acceptance only. It cannot tell us if an alert appeared or a handler ran.

use serde_json::{Map, Value, json};
use trail_application::{NotificationOperation, PushContent, PushFields, PushMessage};
use trail_ios_toolchain::SimulatorCommandTermination;

use super::{
    COMMAND_OUTPUT_LIMIT_BYTES, COMMAND_TIMEOUT, IosSimulatorApplicationProvider, SimulatorCommand,
    SimulatorCommandResult, TrailError, TrailErrorCode, TrailResult, native_error,
};

impl IosSimulatorApplicationProvider {
    pub async fn perform_notification(&self, operation: &NotificationOperation) -> TrailResult<Option<bool>> {
        let NotificationOperation::SendPush(message) = operation else {
            // SpringBoard also owns the home and lock screens. Its presence alone
            // cannot confirm that Notification Center opened.
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "Trail cannot verify that Notification Center opened in the iOS Simulator. Tap the banner when it appears.",
            )
            .detail("capability", "openNotifications"));
        };

        let app = &message.application_id;
        let payload = payload(message)?;
        // An unknown app can get the same authorization error as an installed
        // app with notifications off. Check the full inventory, including hidden apps.
        if !self.is_application_installed(app).await? {
            return Err(TrailError::new(
                TrailErrorCode::ApplicationNotInstalled,
                "Install the app on this iOS Simulator before sending a push.",
            )
            .detail("applicationId", app));
        }

        // Keep the payload out of process arguments, files and error details.
        let command = SimulatorCommand::new(self.xcrun_path.clone(), ["simctl", "push", self.udid(), app, "-"])
            .standard_input(payload.bytes)
            .output_limit_bytes(COMMAND_OUTPUT_LIMIT_BYTES);
        let result = self
            .command_executor
            .run(command, COMMAND_TIMEOUT)
            .await
            .map_err(|error| unknown_outcome().detail("cause", error.code.as_str()))?;
        check_result(&result, payload.background)?;
        Ok(None)
    }
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message).detail("reason", "push_invalid_apns")
}

#[cfg_attr(test, derive(Debug))]
struct Payload {
    bytes: Vec<u8>,
    background: bool,
}

fn payload(message: &PushMessage) -> TrailResult<Payload> {
    let app = &message.application_id;
    if app.is_empty()
        || app.len() > 255
        || app.starts_with('-')
        || !app.bytes().all(|c| c.is_ascii_alphanumeric() || b".-".contains(&c))
    {
        return Err(invalid("Enter an iOS bundle identifier.").detail("field", "applicationId"));
    }

    match &message.content {
        PushContent::Payload(document) => encode_apns(app, document.clone().into_iter().collect()),
        PushContent::Fields(fields) => encode_fields(app, fields),
    }
}

fn encode_fields(app: &str, message: &PushFields) -> TrailResult<Payload> {
    let mut fields = Map::new();
    if message.data.len() > 100 {
        return Err(invalid("Use at most 100 push data fields."));
    }
    for (key, value) in &message.data {
        if key.is_empty() || key.contains('\0') || matches!(key.as_str(), "aps" | "Simulator Target Bundle") {
            return Err(invalid("Use nonempty data keys. iOS reserves aps and Simulator Target Bundle."));
        }
        fields.insert(key.clone(), Value::String(value.clone()));
    }
    if message.title.iter().chain(&message.body).chain(message.data.values()).any(|value| value.contains('\0')) {
        return Err(invalid("Push text cannot contain a null character."));
    }
    let mut alert = Map::new();
    for (key, value) in [("title", &message.title), ("body", &message.body)] {
        if let Some(text) = value.as_ref().filter(|text| !text.is_empty()) {
            alert.insert(key.to_owned(), Value::String(text.clone()));
        }
    }
    let aps = if !alert.is_empty() {
        json!({"alert": alert})
    } else if !fields.is_empty() {
        json!({"content-available": 1})
    } else {
        return Err(invalid("Provide a notification title, body or data."));
    };
    fields.insert("aps".into(), aps);
    encode_apns(app, fields)
}

fn encode_apns(app: &str, mut fields: Map<String, Value>) -> TrailResult<Payload> {
    // A simulator file can name a destination. Only the caller selects the app.
    if let Some(target) = fields.remove("Simulator Target Bundle")
        && target.as_str() != Some(app)
    {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Set Simulator Target Bundle to the selected app's bundle ID or remove it.",
        )
        .detail("reason", "push_wrong_application")
        .detail("field", "Simulator Target Bundle"));
    }
    let aps = fields
        .get("aps")
        .and_then(Value::as_object)
        .filter(|aps| !aps.is_empty())
        .ok_or_else(|| invalid("Include a nonempty aps object in the APNs payload.").detail("field", "aps"))?;
    if let Some(alert) = aps.get("alert") {
        if !alert.is_string() && !alert.is_object() {
            return Err(invalid("Use a string or an object for aps.alert.").detail("field", "aps.alert"));
        }
        for key in ["title", "subtitle", "body"] {
            if alert.get(key).is_some_and(|value| !value.is_string()) {
                return Err(
                    invalid(&format!("Use a string for aps.alert.{key}.")).detail("field", format!("aps.alert.{key}"))
                );
            }
        }
    }
    for flag in ["content-available", "mutable-content"] {
        if aps.get(flag).is_some_and(|value| value.as_f64() != Some(1.0)) {
            return Err(invalid(&format!("Set aps.{flag} to the number 1 or remove it."))
                .detail("field", format!("aps.{flag}")));
        }
    }
    if aps.get("badge").is_some_and(|value| !value.is_number()) {
        return Err(invalid("Use a number for aps.badge.").detail("field", "aps.badge"));
    }
    if aps.get("sound").is_some_and(|value| !value.is_string() && !value.is_object()) {
        return Err(invalid("Use a sound name or a sound object for aps.sound.").detail("field", "aps.sound"));
    }
    let background =
        aps.contains_key("content-available") && !["alert", "badge", "sound"].iter().any(|key| aps.contains_key(*key));
    let bytes = Value::Object(fields).to_string().into_bytes();
    if bytes.len() > 4096 {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Reduce the APNs payload to 4096 bytes or less, including the JSON structure.",
        )
        .detail("reason", "push_too_large"));
    }
    Ok(Payload { bytes, background })
}

fn unknown_outcome() -> TrailError {
    TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        "The iOS Simulator did not confirm the push. Check the app before sending another push.",
    )
}

fn check_result(result: &SimulatorCommandResult, background: bool) -> TrailResult<()> {
    match result.termination {
        SimulatorCommandTermination::Exited(0) => return Ok(()),
        SimulatorCommandTermination::Signaled(_) => return Err(unknown_outcome()),
        SimulatorCommandTermination::Exited(_) => {}
    }
    let error = native_error(result);
    if error.contains("(domain=UNErrorDomain, code=2003)") {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Notifications aren't allowed. Open the app to allow them or use Settings > Notifications. Check the app before retrying. It may have processed the push.",
        )
        .detail("reason", "notifications_not_authorized"));
    }
    if background {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "The iOS Simulator rejected the background push. Add a title or body to send an alert, or test background delivery through APNs.",
        )
        .detail("capability", "sendPush")
        .detail("reason", "push_background_rejected"));
    }
    Err(TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The iOS Simulator rejected the push. Check the APNs payload and the simulator's notification services.",
    )
    .detail("capability", "sendPush")
    .detail("reason", "push_rejected"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode(value: Value) -> TrailResult<Payload> {
        encode_apns("com.example.app", value.as_object().unwrap().clone())
    }

    #[test]
    fn a_simulator_file_cannot_redirect_the_push_or_add_routing_metadata_to_the_app_data() {
        let mut file = json!({
            "Simulator Target Bundle": "com.example.app",
            "aps": {"mutable-content": 1, "alert": {"title": "Ready", "subtitle": "Today", "body": "Pick up"}},
            "order": {"items": [42, true, null]}
        });
        let payload = encode(file.clone()).unwrap();
        assert!(!payload.background);
        file.as_object_mut().unwrap().remove("Simulator Target Bundle");
        assert_eq!(serde_json::from_slice::<Value>(&payload.bytes).unwrap(), file);

        for target in [json!("com.example.other"), json!(true), Value::Null] {
            file["Simulator Target Bundle"] = target;
            let error = encode(file.clone()).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            assert_eq!(error.detail_value("field"), Some("Simulator Target Bundle"));
            assert!(!format!("{error:?}").contains("com.example.other"));
        }
    }

    #[test]
    fn background_delivery_requires_content_available_without_an_alert_badge_or_sound() {
        assert!(encode(json!({"aps":{"content-available": 1}})).unwrap().background);
        for spelling in ["1", "1.0", "1e0"] {
            let one: Value = serde_json::from_str(spelling).unwrap();
            assert!(encode(json!({"aps":{"content-available": one}})).unwrap().background);
            assert!(!encode(json!({"aps":{"alert":"Ready","mutable-content": one}})).unwrap().background);
        }
        for visible in [
            json!({"alert": "Hello"}),
            json!({"alert": {"loc-key": "READY"}}),
            json!({"badge": 0}),
            json!({"sound": "default"}),
            json!({"sound": {"critical": 1, "name": "default", "volume": 0.5}}),
        ] {
            let mut aps = visible;
            aps["content-available"] = json!(1);
            assert!(!encode(json!({"aps": aps})).unwrap().background);
        }
    }

    #[test]
    fn invalid_apns_fields_report_the_key_without_echoing_the_payload() {
        for (mut fields, key) in [
            (json!({}), "aps"),
            (json!({"aps":{}}), "aps"),
            (json!({"aps":[]}), "aps"),
            (json!({"aps":{"alert":false}}), "aps.alert"),
            (json!({"aps":{"alert":{"body":123}}}), "aps.alert.body"),
            (json!({"aps":{"content-available":"1"}}), "aps.content-available"),
            (json!({"aps":{"mutable-content":true}}), "aps.mutable-content"),
            (json!({"aps":{"badge":"1"}}), "aps.badge"),
            (json!({"aps":{"sound":[]}}), "aps.sound"),
        ] {
            fields["order"] = json!("private text");
            let error = encode(fields).unwrap_err();
            assert_eq!(error.code, TrailErrorCode::InvalidArgument);
            assert_eq!(error.detail_value("field"), Some(key));
            assert!(!format!("{error:?}").contains("private text"));
        }
    }

    #[test]
    fn the_size_limit_counts_utf8_and_the_entire_envelope() {
        let mut push = PushFields { title: None, body: Some("é".into()), data: Default::default() };
        let overhead = r#"{"aps":{"alert":{"body":""}}}"#.len();
        push.body.as_mut().unwrap().push_str(&"x".repeat(4096 - overhead - "é".len()));
        assert_eq!(encode_fields("com.example.app", &push).unwrap().bytes.len(), 4096);
        push.body.as_mut().unwrap().push('x');
        assert_eq!(encode_fields("com.example.app", &push).unwrap_err().code, TrailErrorCode::InvalidArgument);
    }

    #[test]
    fn an_interrupted_command_is_uncertain_and_an_unrelated_error_is_not_a_permission_denial() {
        for (termination, code) in [
            (SimulatorCommandTermination::Signaled(9), TrailErrorCode::ActionOutcomeUnknown),
            (SimulatorCommandTermination::Exited(1), TrailErrorCode::CapabilityUnavailable),
        ] {
            let result = SimulatorCommandResult {
                termination,
                standard_error: "Failure (domain=UNErrorDomain, code=20030): private text".into(),
                standard_output: String::new(),
            };
            let error = check_result(&result, false).unwrap_err();
            assert_eq!(error.code, code);
            let reason = (code == TrailErrorCode::CapabilityUnavailable).then_some("push_rejected");
            assert_eq!(error.detail_value("reason"), reason);
            assert!(!format!("{error:?}").contains("private text"));
        }
    }
}
