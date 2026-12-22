//! What a command writes: its result, its diagnostics and its failure, as text or as one JSON
//! envelope per line.

use serde::Serialize;
use serde_json::{Map, Value, json};
use trail_client::installation::Notice;
use trail_client::{Surface, TrailClientError, TrailClientErrorCode, TrailErrorReport};
use trail_client_models::SafeDiagnostic;

use crate::environment::CommandEnvironment;
use crate::invocation::{CommandError, CommandFailure, Operation};
use crate::trail_command_error_details as details;

pub struct TrailCommandOutput<'a> {
    environment: &'a dyn CommandEnvironment,
}

impl<'a> TrailCommandOutput<'a> {
    pub fn new(environment: &'a dyn CommandEnvironment) -> Self {
        Self { environment }
    }

    /// A result: its envelope with `--json`, the text otherwise.
    pub fn success<T: Serialize + ?Sized>(&self, command: &str, payload: &T, json: bool, human: &str) -> Operation {
        let notice = self.take_notice();
        if json {
            let mut envelope = json!({
                "schemaVersion": 1,
                "command": command,
                "status": "success",
                "data": encoded(payload)?,
            });
            add_notice(&mut envelope, notice);
            self.environment.write_standard_output(&line(&envelope));
        } else {
            self.environment.write_standard_output(&terminated(human));
        }
        Ok(())
    }

    /// A result whose text form this build cannot write yet: the envelope works, the text says so.
    pub fn success_without_text<T: Serialize + ?Sized>(&self, command: &str, payload: &T, json: bool) -> Operation {
        if json {
            return self.success(command, payload, json, "");
        }
        Err(TrailClientError::new(
            TrailClientErrorCode::CapabilityUnavailable,
            "The text output of this command is not available in this build. Run it with --json.",
        )
        .into())
    }

    pub fn diagnostics(&self, diagnostics: &[SafeDiagnostic]) {
        for diagnostic in diagnostics {
            let fields: Vec<String> =
                diagnostic.fields.iter().map(|field| format!("{}={}", field.key, field.value)).collect();
            let suffix = if fields.is_empty() { String::new() } else { format!(" ({})", fields.join(" ")) };
            self.diagnostic(&diagnostic.code, &format!("{}{suffix}", diagnostic.message));
        }
    }

    pub fn diagnostic(&self, code: &str, message: &str) {
        self.environment.write_standard_error(&format!("diagnostic [{code}]: {message}\n"));
    }

    /// Ends a command: prints what went wrong and turns it into the exit code.
    pub fn finish(&self, command: &str, json: bool, outcome: Operation) -> Result<(), CommandFailure> {
        match outcome {
            Ok(()) => Ok(()),
            Err(CommandError::Exit(code)) => Err(CommandFailure::Exit(code)),
            Err(CommandError::Client(error)) => {
                self.failure(command, &error, json);
                Err(CommandFailure::FAILED)
            }
        }
    }

    pub fn failure(&self, command: &str, error: &TrailClientError, json: bool) {
        let notice = self.take_notice();
        let code = error.code.as_str();
        if json {
            let listed: Vec<Value> =
                error.details.iter().map(|detail| json!({"key": detail.key, "value": detail.value})).collect();
            let causes: Vec<&str> = error.causes.iter().map(|cause| cause.as_str()).collect();
            let payload = json!({
                "code": code,
                "message": error.message,
                "retryable": error.retryable,
                "correlationId": error.correlation_id,
                "details": listed,
                "causes": causes,
            });
            // The two commands that stream events end with an event rather than a result.
            let mut envelope = match command {
                "session.hold" | "stream" => {
                    json!({"schemaVersion": 1, "command": command, "type": "error", "error": payload})
                }
                _ => json!({"schemaVersion": 1, "command": command, "status": "error", "error": payload}),
            };
            add_notice(&mut envelope, notice);
            self.environment.write_standard_output(&line(&envelope));
        }
        self.environment.write_standard_error(&format!("error [{code}]: {}\n", error.message));
        if let Some(guidance) = error.guidance(&Surface::CLI) {
            self.environment.write_standard_error(&format!("next: {guidance}\n"));
        }
        // A repair the person can run belongs in front of them, not only in `--json`.
        if let Some(remediation) = error.detail_value("remediation") {
            self.environment.write_standard_error(&format!("remediation: {remediation}\n"));
        }
        let lines = if error.code == TrailClientErrorCode::ConfirmationRequired {
            details::confirmation_lines(&error.details)
        } else {
            details::lines(&error.details)
        };
        for line in lines {
            self.environment.write_standard_error(&format!("{line}\n"));
        }
        if !TrailErrorReport::is_placeholder(&error.correlation_id) {
            self.environment.write_standard_error(&format!("  correlationId: {}\n", error.correlation_id));
        }
    }

    pub fn cleanup_failure(&self, error: &TrailClientError, operation: &str) {
        self.environment.write_standard_error(&format!(
            "diagnostic [cleanup_failed]: {operation} failed: {}: {}\n",
            error.code.as_str(),
            error.message
        ));
    }

    /// Takes the client's coexistence notice (once per process) and warns about it on standard
    /// error. The caller puts the returned value in its `--json` envelope.
    pub fn take_notice(&self) -> Option<Notice> {
        let notice = self.environment.take_daemon_notice()?;
        self.environment.write_standard_error(&format!("warning [{}]: {}\n", notice.as_str(), notice.message()));
        Some(notice)
    }
}

fn add_notice(envelope: &mut Value, notice: Option<Notice>) {
    if let (Some(notice), Value::Object(members)) = (notice, envelope) {
        members.insert("notice".to_owned(), Value::from(notice.as_str()));
    }
}

pub(crate) fn encoded<T: Serialize + ?Sized>(value: &T) -> Result<Value, TrailClientError> {
    serde_json::to_value(value).map_err(|_| {
        TrailClientError::new(TrailClientErrorCode::Internal, "The CLI JSON output could not be encoded.")
    })
}

/// One line of JSON with every object's keys in order.
pub(crate) fn line(value: &Value) -> String {
    format!("{}\n", ordered(value))
}

fn ordered(value: &Value) -> Value {
    match value {
        Value::Object(members) => {
            let mut names: Vec<&String> = members.keys().collect();
            names.sort();
            let mut sorted = Map::new();
            for name in names {
                sorted.insert(name.clone(), ordered(&members[name]));
            }
            Value::Object(sorted)
        }
        Value::Array(items) => Value::Array(items.iter().map(ordered).collect()),
        other => other.clone(),
    }
}

fn terminated(text: &str) -> String {
    if text.ends_with('\n') { text.to_owned() } else { format!("{text}\n") }
}
