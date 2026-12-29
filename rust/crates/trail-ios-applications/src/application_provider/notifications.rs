//! Local pushes go to the named simulator and app. A successful command confirms
//! simulator acceptance only. It cannot tell us if an alert appeared or a handler ran.

use serde_json::{Map, Value, json};
use trail_application::{NotificationOperation, PushMessage};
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
        let bytes = payload(message)?;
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
            .standard_input(bytes)
            .output_limit_bytes(COMMAND_OUTPUT_LIMIT_BYTES);
        let result = self
            .command_executor
            .run(command, COMMAND_TIMEOUT)
            .await
            .map_err(|error| unknown_outcome().detail("cause", error.code.as_str()))?;
        check_result(&result)?;
        Ok(None)
    }
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

fn payload(message: &PushMessage) -> TrailResult<Vec<u8>> {
    let app = &message.application_id;
    if app.is_empty()
        || app.len() > 255
        || app.starts_with('-')
        || !app.bytes().all(|c| c.is_ascii_alphanumeric() || b".-".contains(&c))
    {
        return Err(invalid("Enter an iOS bundle identifier.").detail("field", "applicationId"));
    }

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
    let bytes = Value::Object(fields).to_string().into_bytes();
    if bytes.len() > 4096 {
        return Err(invalid("Reduce the APNs payload to 4096 bytes or less, including the JSON structure."));
    }
    Ok(bytes)
}

fn unknown_outcome() -> TrailError {
    TrailError::new(
        TrailErrorCode::ActionOutcomeUnknown,
        "The iOS Simulator did not confirm the push. Check the app before sending another push.",
    )
}

fn check_result(result: &SimulatorCommandResult) -> TrailResult<()> {
    match result.termination {
        SimulatorCommandTermination::Exited(0) => return Ok(()),
        SimulatorCommandTermination::Signaled(_) => return Err(unknown_outcome()),
        SimulatorCommandTermination::Exited(_) => {}
    }
    let error = native_error(result);
    if error.contains("(domain=UNErrorDomain, code=2003)") {
        return Err(TrailError::new(
            TrailErrorCode::CapabilityUnavailable,
            "Open the app and allow notifications. If you already declined, turn them on in Settings > Notifications.",
        )
        .detail("reason", "notifications_not_authorized"));
    }
    Err(TrailError::new(
        TrailErrorCode::CapabilityUnavailable,
        "The iOS Simulator rejected the push. Check the APNs payload and the simulator's notification services.",
    )
    .detail("capability", "sendPush"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_size_limit_counts_utf8_and_the_entire_envelope() {
        let mut push = PushMessage {
            application_id: "com.example.app".into(),
            title: None,
            body: Some("é".into()),
            data: Default::default(),
        };
        let overhead = r#"{"aps":{"alert":{"body":""}}}"#.len();
        push.body.as_mut().unwrap().push_str(&"x".repeat(4096 - overhead - "é".len()));
        assert_eq!(payload(&push).unwrap().len(), 4096);
        push.body.as_mut().unwrap().push('x');
        assert_eq!(payload(&push).unwrap_err().code, TrailErrorCode::InvalidArgument);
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
            let error = check_result(&result).unwrap_err();
            assert_eq!(error.code, code);
            assert_eq!(error.detail_value("reason"), None);
            assert!(!format!("{error:?}").contains("private text"));
        }
    }
}
