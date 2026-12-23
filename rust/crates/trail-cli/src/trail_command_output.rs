//! What a command writes: its result, its diagnostics and its failure, as text or as one JSON
//! envelope per line.

use serde::Serialize;
use serde_json::{Map, Value, json};
use trail_api as api;
use trail_client::installation::Notice;
use trail_client::stream::{EncodedScreenChunk, ScreenStreamEvent, ScreenStreamGeometry};
use trail_client::{Surface, TrailClientError, TrailClientErrorCode, TrailErrorReport};
use trail_client_models::{SafeDiagnostic, SessionHoldEvent};

use crate::environment::CommandEnvironment;
use crate::invocation::{CommandError, CommandFailure, Operation};
use crate::trail_brief_descriptions::raw;
use crate::trail_command_error_details as details;
use crate::trail_stream_command::{StreamCadenceSnapshot, StreamTermination};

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
        let remediation = error.detail_value("remediation");
        // A specific scroll repair takes precedence over generic advice to retry the query.
        let has_scroll_hint =
            command == "scroll" && error.code == TrailClientErrorCode::TargetNotFound && remediation.is_some();
        if let Some(guidance) = error.guidance(&Surface::CLI).filter(|_| !has_scroll_hint) {
            self.environment.write_standard_error(&format!("next: {guidance}\n"));
        }
        // A repair the person can run belongs in front of them, not only in `--json`.
        if let Some(remediation) = remediation {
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

    pub fn hold_event(&self, event: &SessionHoldEvent, json: bool) -> Operation {
        // The first event of the process carries the coexistence notice, like a one-shot result.
        let notice = self.take_notice();
        if json {
            let (kind, sequence, correlation_id, data) = match event {
                SessionHoldEvent::Acquired { sequence, correlation_id, session } => {
                    ("session.acquired", sequence, correlation_id, json!({"session": encoded(session)?}))
                }
                SessionHoldEvent::Released { sequence, correlation_id, device_id, session_id, reason } => (
                    "session.released",
                    sequence,
                    correlation_id,
                    json!({"deviceId": device_id, "sessionId": session_id, "reason": encoded(reason)?}),
                ),
            };
            let mut envelope = json!({
                "schemaVersion": 1,
                "command": "session.hold",
                "type": kind,
                "sequence": sequence,
                "correlationId": correlation_id,
                "data": data,
            });
            add_notice(&mut envelope, notice);
            self.environment.write_standard_output(&line(&envelope));
        } else {
            let text = match event {
                SessionHoldEvent::Acquired { session, .. } => format!(
                    "Session acquired for {} ({}). Press Ctrl-C to release.\n",
                    session.device_id, session.session_id
                ),
                SessionHoldEvent::Released { device_id, session_id, reason, .. } => {
                    format!("Session released for {device_id} ({session_id}): {}.\n", raw(reason))
                }
            };
            self.environment.write_standard_output(&text);
        }
        Ok(())
    }

    pub fn stream_event(
        &self,
        event: &ScreenStreamEvent,
        cadence: Option<StreamCadenceSnapshot>,
        json: bool,
    ) -> Operation {
        // The first event of the process carries the coexistence notice, like a one-shot result.
        let notice = self.take_notice();
        if json {
            let (kind, data) = stream_event_data(event, cadence)?;
            let mut envelope = json!({"schemaVersion": 1, "command": "stream", "type": kind, "data": data});
            add_notice(&mut envelope, notice);
            self.environment.write_stream_output(&line(&envelope))?;
        } else {
            self.environment.write_stream_output(&stream_event_text(event, cadence))?;
        }
        Ok(())
    }

    pub fn stream_stopped(&self, termination: StreamTermination, json: bool) -> Operation {
        if termination == StreamTermination::RemoteClosed {
            return Ok(());
        }
        let text = if json {
            line(&json!({
                "schemaVersion": 1,
                "command": "stream",
                "type": "stream.stopped",
                "data": {"reason": termination.as_str()},
            }))
        } else if termination == StreamTermination::Interrupted {
            "Stream stopped after interrupt.\n".to_owned()
        } else {
            "Stream stopped after its duration elapsed.\n".to_owned()
        };
        self.environment.write_stream_output(&text)?;
        Ok(())
    }

    /// Takes the client's coexistence notice (once per process) and warns about it on standard
    /// error. The caller puts the returned value in its `--json` envelope.
    pub fn take_notice(&self) -> Option<Notice> {
        let notice = self.environment.take_daemon_notice()?;
        self.environment.write_standard_error(&format!("warning [{}]: {}\n", notice.as_str(), notice.message()));
        Some(notice)
    }
}

fn geometry_data(geometry: ScreenStreamGeometry) -> Value {
    let mut data = json!({"width": geometry.width, "height": geometry.height});
    // Absent when the daemon declares no turn of the interface on the panel.
    insert(&mut data, "contentRotation", geometry.content_rotation.map(Value::from));
    data
}

fn insert(object: &mut Value, key: &str, value: Option<Value>) {
    if let (Some(value), Value::Object(members)) = (value, object) {
        members.insert(key.to_owned(), value);
    }
}

fn cadence_data(cadence: StreamCadenceSnapshot) -> Value {
    json!({
        "source": "captured_frame_timestamps",
        "observedFrameCount": cadence.observed_frame_count,
        "elapsedNanoseconds": cadence.elapsed_nanoseconds,
        "averageIntervalNanoseconds": cadence.average_interval_nanoseconds,
        "averageFramesPerSecond": cadence.average_frames_per_second,
    })
}

fn chunk_data(chunk: &EncodedScreenChunk, cadence: Option<StreamCadenceSnapshot>) -> Result<Value, TrailClientError> {
    let mut data = json!({
        "kind": chunk.kind.as_str(),
        "codec": chunk.codec.as_str(),
        "format": chunk.format.as_str(),
        "epoch": chunk.epoch.raw_value,
        "sequence": chunk.sequence,
        "capturedAtMonotonicNanoseconds": chunk.captured_at_monotonic_nanoseconds,
        "geometry": geometry_data(chunk.geometry),
        "byteCount": chunk.payload.len(),
    });
    insert(&mut data, "cadence", cadence.map(cadence_data));
    Ok(data)
}

fn stream_event_data(
    event: &ScreenStreamEvent,
    cadence: Option<StreamCadenceSnapshot>,
) -> Result<(&'static str, Value), TrailClientError> {
    Ok(match event {
        ScreenStreamEvent::Opened(opened) => (
            "stream.opened",
            json!({
                "streamId": opened.stream_id,
                "deviceId": opened.device_id,
                "sessionId": opened.session_id,
                "generation": opened.generation,
                "reconnected": opened.reconnected,
            }),
        ),
        ScreenStreamEvent::Ready(ready) => (
            "stream.ready",
            json!({
                "epoch": ready.epoch.raw_value,
                "sequence": ready.sequence,
                "geometry": geometry_data(ready.geometry),
            }),
        ),
        ScreenStreamEvent::Chunk(chunk) => ("stream.chunk", chunk_data(chunk, cadence)?),
        ScreenStreamEvent::Companion(chunk) => ("stream.companion", chunk_data(chunk, None)?),
        ScreenStreamEvent::Statistics(statistics) => {
            let mut data = json!({
                "sampledAtMonotonicNanoseconds": statistics.sampled_at_monotonic_nanoseconds,
                "epoch": statistics.epoch,
                "producer": encoded(&statistics.producer)?,
                "subscriber": encoded(&statistics.subscriber)?,
                "transport": encoded(&statistics.transport)?,
            });
            insert(&mut data, "cadence", cadence.map(cadence_data));
            ("stream.statistics", data)
        }
        ScreenStreamEvent::Touch(touch) => {
            let points: Vec<Value> = touch
                .points
                .iter()
                .map(|point| json!({"x": number_value(point.x), "y": number_value(point.y), "milliseconds": point.ms}))
                .collect();
            let mut data = json!({
                "touchID": touch.touch_id,
                "kind": encoded(&touch.kind)?,
                "driver": encoded(&touch.driver)?,
                "points": points,
            });
            insert(&mut data, "durationMilliseconds", touch.duration_milliseconds.map(Value::from));
            // A pointer frame's fingers; a gesture has none.
            if touch.kind == api::ScreenStreamTouchKind::Pointer {
                let mut contacts = Vec::new();
                for contact in &touch.contacts {
                    contacts.push(json!({
                        "id": contact.id,
                        "phase": encoded(&contact.phase)?,
                        "x": number_value(contact.point.x),
                        "y": number_value(contact.point.y),
                    }));
                }
                insert(&mut data, "contacts", Some(Value::Array(contacts)));
            }
            if let Some(author) = &touch.author {
                insert(&mut data, "author", Some(encoded(author)?));
            }
            ("stream.touch", data)
        }
        ScreenStreamEvent::Reconnecting(reconnect) => (
            "stream.reconnecting",
            json!({
                "attempt": reconnect.attempt,
                "delayMilliseconds": reconnect.delay_milliseconds,
                "cause": reconnect.cause.as_str(),
            }),
        ),
        ScreenStreamEvent::Closed(closed) => (
            "stream.closed",
            json!({
                "streamId": closed.stream_id,
                "deviceId": closed.device_id,
                "sessionId": closed.session_id,
                "reason": encoded(&closed.reason)?,
            }),
        ),
    })
}

/// A whole number is written without a fraction.
pub(crate) fn number_value(value: f64) -> Value {
    if value.fract() == 0.0 && value.abs() < 9_007_199_254_740_992.0 {
        Value::from(value as i64)
    } else {
        Value::from(value)
    }
}

fn cadence_description(cadence: StreamCadenceSnapshot) -> String {
    format!(
        "cadence={:.2}fps averageInterval={}ns observedFrames={}",
        cadence.average_frames_per_second, cadence.average_interval_nanoseconds, cadence.observed_frame_count
    )
}

fn stream_event_text(event: &ScreenStreamEvent, cadence: Option<StreamCadenceSnapshot>) -> String {
    match event {
        ScreenStreamEvent::Opened(opened) => {
            let reconnect = if opened.reconnected { " (reconnected)" } else { "" };
            format!(
                "Stream opened for {} (stream {}, session {}, generation {}){reconnect}.\n",
                opened.device_id, opened.stream_id, opened.session_id, opened.generation
            )
        }
        ScreenStreamEvent::Ready(ready) => format!(
            "Stream ready after first frame: epoch={} sequence={} dimensions={}x{}.\n",
            ready.epoch.raw_value, ready.sequence, ready.geometry.width, ready.geometry.height
        ),
        ScreenStreamEvent::Chunk(chunk) => {
            let cadence = cadence.map(|found| format!(" {}", cadence_description(found))).unwrap_or_default();
            format!(
                "{}: codec={} format={} epoch={} sequence={} timestamp={}ns dimensions={}x{} bytes={}{cadence}.\n",
                chunk.kind.as_str(),
                chunk.codec.as_str(),
                chunk.format.as_str(),
                chunk.epoch.raw_value,
                chunk.sequence,
                chunk.captured_at_monotonic_nanoseconds,
                chunk.geometry.width,
                chunk.geometry.height,
                chunk.payload.len()
            )
        }
        ScreenStreamEvent::Companion(chunk) => format!(
            "companion {}: epoch={} sequence={} dimensions={}x{} bytes={}.\n",
            chunk.kind.as_str(),
            chunk.epoch.raw_value,
            chunk.sequence,
            chunk.geometry.width,
            chunk.geometry.height,
            chunk.payload.len()
        ),
        ScreenStreamEvent::Statistics(statistics) => {
            let cadence = cadence.map_or_else(|| "cadence=unavailable".to_owned(), cadence_description);
            format!(
                "Stream statistics: epoch={} sampledAt={}ns captured={} encoded={} coalesced={} dropped={} keyframes={} bytes={} {cadence}.\n",
                statistics.epoch,
                statistics.sampled_at_monotonic_nanoseconds,
                statistics.producer.captured_frame_count,
                statistics.producer.encoded_frame_count,
                statistics.producer.coalesced_frame_count,
                statistics.subscriber.dropped_frame_count,
                statistics.producer.keyframe_count,
                statistics.producer.encoded_byte_count
            )
        }
        ScreenStreamEvent::Touch(touch) => {
            // A pointer frame lists each finger with its phase; a gesture lists its path.
            let points: Vec<String> = if touch.kind == api::ScreenStreamTouchKind::Pointer {
                touch
                    .contacts
                    .iter()
                    .map(|contact| {
                        format!(
                            "#{}:{}({:.3},{:.3})",
                            contact.id,
                            raw(&contact.phase),
                            contact.point.x,
                            contact.point.y
                        )
                    })
                    .collect()
            } else {
                touch.points.iter().map(|point| format!("({:.3},{:.3})@{}ms", point.x, point.y, point.ms)).collect()
            };
            let duration = touch.duration_milliseconds.map(|found| format!(" duration={found}ms")).unwrap_or_default();
            let author = touch
                .author
                .as_ref()
                .map(|found| format!(" author={}", stream_touch_author(found)))
                .unwrap_or_default();
            format!(
                "Touch {} by {}: id={}{duration}{author} points={}.\n",
                raw(&touch.kind),
                raw(&touch.driver),
                touch.touch_id,
                points.join(" ")
            )
        }
        ScreenStreamEvent::Reconnecting(reconnect) => format!(
            "Stream reconnecting: attempt={} delay={}ms cause={}.\n",
            reconnect.attempt,
            reconnect.delay_milliseconds,
            reconnect.cause.as_str()
        ),
        ScreenStreamEvent::Closed(closed) => format!(
            "Stream closed for {} (stream {}, session {}): {}.\n",
            closed.device_id,
            closed.stream_id,
            closed.session_id,
            raw(&closed.reason)
        ),
    }
}

/// `"Claude Code" (cli cli-claude-…)`, or `cli cli-…` for a client without a name.
pub(crate) fn stream_touch_author(author: &api::ClientAuthor) -> String {
    let id = format!("{} {}", raw(&author.kind), raw(&author.instance_id));
    match &author.name {
        Some(name) => format!("\"{}\" ({id})", raw(name)),
        None => id,
    }
}

fn add_notice(envelope: &mut Value, notice: Option<Notice>) {
    if let (Some(notice), Value::Object(members)) = (notice, envelope) {
        members.insert("notice".to_owned(), Value::from(notice.as_str()));
    }
}

pub(crate) fn encoded<T: Serialize + ?Sized>(value: &T) -> Result<Value, TrailClientError> {
    serde_json::to_value(value)
        .map_err(|_| TrailClientError::new(TrailClientErrorCode::Internal, "The CLI JSON output could not be encoded."))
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
