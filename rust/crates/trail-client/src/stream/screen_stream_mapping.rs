//! The checks between the wire messages of the screen stream and what the client sends and
//! publishes: bounds, protocol version, correlation and the fenced identity.

use trail_api::ProtocolVersion;

use super::screen_stream::{
    ScreenPointerContact, ScreenPointerEvent, ScreenStreamClosed, ScreenStreamCommand, ScreenStreamOpened,
    ScreenStreamStatistics, ScreenTouch,
};
use super::screen_stream_protocol::OpenRequest;
use crate::error::code_from_wire;
use crate::{TrailClientError, TrailClientErrorCode, TrailClientResult};

const REQUEST_ID_MAXIMUM_BYTES: usize = 256;
const DEVICE_ID_MAXIMUM_BYTES: usize = 512;
const IDENTITY_MAXIMUM_BYTES: usize = 256;
const ERROR_MESSAGE_MAXIMUM_BYTES: usize = 16 * 1024;
const HISTOGRAM_BUCKETS: usize = 15;

pub(super) fn make_request_id() -> String {
    uuid::Uuid::new_v4().to_string()
}

pub(super) fn wire_screen_stream_open(
    request_id: &str,
    request: &OpenRequest,
    watch: bool,
) -> TrailClientResult<trail_api::ScreenStreamOpen> {
    require_string(request_id, "requestId", REQUEST_ID_MAXIMUM_BYTES)?;
    require_string(&request.device_id, "deviceId", DEVICE_ID_MAXIMUM_BYTES)?;
    require_string(&request.client_instance_id, "clientInstanceId", IDENTITY_MAXIMUM_BYTES)?;
    Ok(trail_api::ScreenStreamOpen {
        r#type: "stream.open".to_owned(),
        request_id: request_id.to_owned(),
        device_id: request.device_id.clone(),
        client_kind: request.client_kind,
        client_instance_id: request.client_instance_id.clone(),
        // Absent unless asked: a daemon without the field refuses only a watch.
        watch: watch.then_some(true),
    })
}

pub(super) fn wire_screen_stream_request_keyframe(
    request_id: &str,
) -> TrailClientResult<trail_api::ScreenStreamRequestKeyframe> {
    require_request_id(request_id)?;
    Ok(trail_api::ScreenStreamRequestKeyframe {
        r#type: "stream.requestKeyframe".to_owned(),
        request_id: request_id.to_owned(),
    })
}

pub(super) fn wire_screen_stream_ping(
    request_id: &str,
    client_sent_at_monotonic_nanoseconds: u64,
) -> TrailClientResult<trail_api::ScreenStreamPing> {
    require_request_id(request_id)?;
    Ok(trail_api::ScreenStreamPing {
        r#type: "ping".to_owned(),
        request_id: request_id.to_owned(),
        client_sent_at_monotonic_nanoseconds,
    })
}

pub(super) fn wire_screen_stream_pointer(
    request_id: &str,
    event: &ScreenPointerEvent,
) -> TrailClientResult<trail_api::ScreenStreamPointer> {
    require_request_id(request_id)?;
    require_string(&event.gesture_id, "gestureId", IDENTITY_MAXIMUM_BYTES)?;
    if event.sequence == 0 {
        return Err(invalid_output("screenStream.pointer"));
    }
    let contacts = event
        .contacts
        .iter()
        .map(|contact| trail_api::ScreenStreamPointerContact {
            id: i32::from(contact.id),
            phase: contact.phase,
            point: contact.point.clone(),
        })
        .collect();
    Ok(trail_api::ScreenStreamPointer {
        r#type: "stream.pointer".to_owned(),
        request_id: request_id.to_owned(),
        gesture_id: event.gesture_id.clone(),
        gesture_sequence: event.sequence,
        contacts,
    })
}

pub(super) fn wire_screen_stream_command(
    request_id: &str,
    command: &ScreenStreamCommand,
) -> TrailClientResult<trail_api::ScreenStreamCommand> {
    require_request_id(request_id)?;
    let mut wire = trail_api::ScreenStreamCommand {
        r#type: "stream.command".to_owned(),
        request_id: request_id.to_owned(),
        command: wire_command_kind(command),
        text: None,
        degrees: None,
        orientation: None,
        button: None,
        button_phase: None,
    };
    match command {
        ScreenStreamCommand::Type(text) => {
            require_string(text, "screenStream.command.text", ERROR_MESSAGE_MAXIMUM_BYTES)?;
            wire.text = Some(text.clone());
        }
        ScreenStreamCommand::Home
        | ScreenStreamCommand::Back
        | ScreenStreamCommand::AppSwitcher
        | ScreenStreamCommand::Shake => {}
        ScreenStreamCommand::Hinge { degrees } => {
            if !(0.0..=180.0).contains(degrees) {
                return Err(TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "The hinge angle must be within 0...180 degrees.",
                ));
            }
            wire.degrees = Some(*degrees);
        }
        ScreenStreamCommand::Orientation(orientation) => wire.orientation = Some(*orientation),
        ScreenStreamCommand::Button(button, phase) => {
            wire.button = Some(*button);
            wire.button_phase = Some(*phase);
        }
    }
    Ok(wire)
}

pub(super) fn wire_screen_stream_close(request_id: &str) -> TrailClientResult<trail_api::ScreenStreamClose> {
    require_request_id(request_id)?;
    Ok(trail_api::ScreenStreamClose { r#type: "stream.close".to_owned(), request_id: request_id.to_owned() })
}

pub(super) fn wire_command_kind(command: &ScreenStreamCommand) -> trail_api::ScreenStreamCommandKind {
    use trail_api::ScreenStreamCommandKind as Kind;
    match command {
        ScreenStreamCommand::Type(_) => Kind::Type,
        ScreenStreamCommand::Home => Kind::Home,
        ScreenStreamCommand::Back => Kind::Back,
        ScreenStreamCommand::AppSwitcher => Kind::AppSwitcher,
        ScreenStreamCommand::Shake => Kind::Shake,
        ScreenStreamCommand::Hinge { .. } => Kind::Hinge,
        ScreenStreamCommand::Orientation(_) => Kind::Orientation,
        ScreenStreamCommand::Button(..) => Kind::Button,
    }
}

pub(super) fn screen_stream_opened(
    source: trail_api::ScreenStreamOpenedEvent,
    expected_version: ProtocolVersion,
    expected_correlation_id: &str,
    reconnected: bool,
) -> TrailClientResult<ScreenStreamOpened> {
    validate_header(&source.version, source.sequence, &source.correlation_id, expected_version)?;
    if source.sequence != 1 || source.correlation_id != expected_correlation_id || source.generation == 0 {
        return Err(invalid_output("screenStream.opened"));
    }
    require_identity(&source.stream_id, "streamId")?;
    require_string(&source.device_id, "deviceId", DEVICE_ID_MAXIMUM_BYTES)?;
    require_identity(&source.session_id, "sessionId")?;
    // The generated codec enum and the constant `avcc` format are the profile allow-list; the HEVC
    // profile is the physical iPhone's native stream.
    Ok(ScreenStreamOpened {
        stream_id: source.stream_id,
        device_id: source.device_id,
        session_id: source.session_id,
        generation: source.generation,
        reconnected,
    })
}

/// The fields every event of an admitted stream carries.
pub(super) struct EventIdentity<'a> {
    pub version: &'a trail_api::ScreenStreamProtocolVersion,
    pub sequence: u64,
    pub correlation_id: &'a str,
    pub stream_id: &'a str,
    pub device_id: &'a str,
    pub session_id: &'a str,
    pub generation: u64,
}

macro_rules! identity {
    ($event:expr) => {
        $crate::stream::screen_stream_mapping::EventIdentity {
            version: &$event.version,
            sequence: $event.sequence,
            correlation_id: &$event.correlation_id,
            stream_id: &$event.stream_id,
            device_id: &$event.device_id,
            session_id: &$event.session_id,
            generation: $event.generation,
        }
    };
}
pub(super) use identity;

pub(super) fn validate_active_identity(
    event: EventIdentity<'_>,
    expected_version: ProtocolVersion,
    expected: &ScreenStreamOpened,
) -> TrailClientResult<()> {
    validate_header(event.version, event.sequence, event.correlation_id, expected_version)?;
    require_identity(event.stream_id, "streamId")?;
    require_string(event.device_id, "deviceId", DEVICE_ID_MAXIMUM_BYTES)?;
    require_identity(event.session_id, "sessionId")?;
    if event.generation == 0
        || event.stream_id != expected.stream_id
        || event.device_id != expected.device_id
        || event.session_id != expected.session_id
        || event.generation != expected.generation
    {
        return Err(invalid_output("screenStream.identity"));
    }
    Ok(())
}

pub(super) fn screen_stream_statistics(
    source: ScreenStreamStatistics,
) -> TrailClientResult<ScreenStreamStatistics> {
    if source.epoch == 0 {
        return Err(invalid_output("screenStream.statistics.epoch"));
    }
    let histograms = [
        &source.producer.capture_to_encode_start_nanoseconds,
        &source.producer.encode_nanoseconds,
        &source.subscriber.queue_nanoseconds,
        &source.subscriber.first_synchronization_point_nanoseconds,
        &source.transport.queue_nanoseconds,
        &source.transport.write_nanoseconds,
    ];
    if !histograms.into_iter().all(is_valid_duration_histogram) {
        return Err(invalid_output("screenStream.statistics.histogram"));
    }
    Ok(source)
}

/// Fifteen cumulative buckets ending at the sample count, and totals that agree with them.
pub(super) fn is_valid_duration_histogram(histogram: &trail_api::ScreenStreamDurationHistogram) -> bool {
    let counts = &histogram.cumulative_bucket_counts;
    counts.len() == HISTOGRAM_BUCKETS
        && counts.is_sorted()
        && counts.last() == Some(&histogram.sample_count)
        && (histogram.sample_count > 0 || (histogram.total_nanoseconds == 0 && histogram.maximum_nanoseconds == 0))
        && histogram.maximum_nanoseconds <= histogram.total_nanoseconds
}

pub(super) fn screen_stream_touch(source: trail_api::ScreenStreamTouchEvent) -> TrailClientResult<ScreenTouch> {
    let in_unit = |x: f64, y: f64| (0.0..=1.0).contains(&x) && (0.0..=1.0).contains(&y);
    // A pointer is one frame of fingers; a gesture has a path and a length.
    let is_pointer = source.kind == trail_api::ScreenStreamTouchKind::Pointer;
    let path_fits = if is_pointer { source.points.is_empty() } else { (1..=3).contains(&source.points.len()) };
    if source.touch_id.is_empty()
        || source.touch_id.len() > 256
        || !path_fits
        || is_pointer != source.contacts.is_some()
        || is_pointer != source.duration_ms.is_none()
        || source.duration_ms.is_some_and(|duration| duration < 0)
    {
        return Err(invalid_output("screenStream.touch"));
    }
    if !source.points.iter().all(|point| in_unit(point.x, point.y) && point.ms >= 0) {
        return Err(invalid_output("screenStream.touch.points"));
    }
    let invalid_contacts = || invalid_output("screenStream.touch.contacts");
    let contacts = source
        .contacts
        .unwrap_or_default()
        .into_iter()
        .map(|contact| {
            let id = u8::try_from(contact.id).map_err(|_| invalid_contacts())?;
            if id > ScreenPointerContact::MAXIMUM_IDENTIFIER || !in_unit(contact.point.x, contact.point.y) {
                return Err(invalid_contacts());
            }
            ScreenPointerContact::new(id, contact.phase, contact.point)
        })
        .collect::<TrailClientResult<Vec<_>>>()?;
    let repeats = contacts.iter().enumerate().any(|(i, a)| contacts[..i].iter().any(|b| a.id == b.id));
    if (is_pointer && !(1..=ScreenPointerEvent::MAXIMUM_FINGER_COUNT).contains(&contacts.len())) || repeats {
        return Err(invalid_contacts());
    }
    // The generated `ClientKind` already rejects a kind this build does not know.
    if source.author.as_ref().is_some_and(|author| author.instance_id.is_empty()) {
        return Err(invalid_output("clientAuthor"));
    }
    Ok(ScreenTouch {
        touch_id: source.touch_id,
        kind: source.kind,
        driver: source.driver,
        points: source.points,
        duration_milliseconds: source.duration_ms.and_then(|duration| u64::try_from(duration).ok()),
        contacts,
        author: source.author,
    })
}

pub(super) fn screen_stream_closed(source: trail_api::ScreenStreamClosedEvent) -> ScreenStreamClosed {
    ScreenStreamClosed {
        stream_id: source.stream_id,
        device_id: source.device_id,
        session_id: source.session_id,
        reason: source.reason,
    }
}

pub(super) fn screen_stream_pre_open_error(
    source: trail_api::ScreenStreamPreOpenErrorEvent,
    expected_version: ProtocolVersion,
    expected_correlation_id: &str,
) -> TrailClientResult<TrailClientError> {
    validate_header(&source.version, source.sequence, &source.correlation_id, expected_version)?;
    if source.sequence != 1 || source.correlation_id != expected_correlation_id {
        return Err(invalid_output("screenStream.preOpenError"));
    }
    screen_stream_error(
        source.error_code,
        source.error_message,
        source.retryable,
        source.correlation_id,
        source.error_details,
    )
}

pub(super) fn screen_stream_admission_error(
    source: trail_api::ScreenStreamActiveErrorEvent,
    expected_version: ProtocolVersion,
    expected_correlation_id: &str,
) -> TrailClientResult<TrailClientError> {
    validate_header(&source.version, source.sequence, &source.correlation_id, expected_version)?;
    if source.sequence != 1 || source.correlation_id != expected_correlation_id || source.generation == 0 {
        return Err(invalid_output("screenStream.admissionError"));
    }
    require_identity(&source.stream_id, "streamId")?;
    require_string(&source.device_id, "deviceId", DEVICE_ID_MAXIMUM_BYTES)?;
    require_identity(&source.session_id, "sessionId")?;
    active_error(source)
}

pub(super) fn screen_stream_active_error(
    source: trail_api::ScreenStreamActiveErrorEvent,
    expected_version: ProtocolVersion,
    expected: &ScreenStreamOpened,
) -> TrailClientResult<TrailClientError> {
    validate_active_identity(identity!(source), expected_version, expected)?;
    active_error(source)
}

/// The error of an admitted stream, whose release reason must agree with its code.
fn active_error(source: trail_api::ScreenStreamActiveErrorEvent) -> TrailClientResult<TrailClientError> {
    use trail_api::ScreenStreamActiveErrorEventReason as Reason;
    let cancelled_code = source.error_code == trail_api::ErrorCode::Cancelled;
    let coherent = match source.reason {
        Reason::Cancelled => cancelled_code && !source.retryable,
        Reason::Invalidated => !cancelled_code,
    };
    if !coherent {
        return Err(invalid_output("screenStream.error.reason"));
    }
    screen_stream_error(
        source.error_code,
        source.error_message,
        source.retryable,
        source.correlation_id,
        source.error_details,
    )
}

pub(super) fn screen_stream_error(
    code: trail_api::ErrorCode,
    message: String,
    retryable: bool,
    correlation_id: String,
    details: Option<Vec<trail_api::ErrorDetail>>,
) -> TrailClientResult<TrailClientError> {
    require_string(&message, "errorMessage", ERROR_MESSAGE_MAXIMUM_BYTES)?;
    let mut error = TrailClientError::new(code_from_wire(code), message)
        .retryable(retryable)
        .correlation_id(correlation_id);
    for detail in details.unwrap_or_default() {
        error = error.detail(detail.key, detail.value);
    }
    Ok(error)
}

fn validate_header(
    version: &trail_api::ScreenStreamProtocolVersion,
    sequence: u64,
    correlation_id: &str,
    expected_version: ProtocolVersion,
) -> TrailClientResult<()> {
    if version.major != 0
        || expected_version.major != ProtocolVersion::CURRENT.major
        || version.minor != i64::from(expected_version.minor)
        || sequence == 0
    {
        return Err(invalid_output("screenStream.versionOrSequence"));
    }
    require_request_id(correlation_id)
}

fn require_request_id(value: &str) -> TrailClientResult<()> {
    require_string(value, "requestId", REQUEST_ID_MAXIMUM_BYTES)
}

fn require_identity(value: &str, field: &str) -> TrailClientResult<()> {
    require_string(value, field, IDENTITY_MAXIMUM_BYTES)
}

fn require_string(value: &str, field: &str, maximum_bytes: usize) -> TrailClientResult<()> {
    if value.is_empty() || value.len() > maximum_bytes {
        return Err(invalid_output(&format!("screenStream.{field}")));
    }
    Ok(())
}

pub(super) fn invalid_output(field: &str) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::ProtocolMismatch, "The daemon returned invalid output data.")
        .detail("field", field)
}
