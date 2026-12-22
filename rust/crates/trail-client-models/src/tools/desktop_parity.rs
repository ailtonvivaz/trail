//! What a client checks before it sends a device-scoped, Deep Link, Location or Network capture
//! request.

use trail_api as api;

use crate::{
    ApplicationAnnouncement, LocationCoordinates, LocationTravelMode, LocationTripControlAction,
    LocationTripDestination, SavedLocationPlace, ScreenReaderCommand, ScreenReaderCommandEffect,
    ScreenReaderCommandPath, ScreenReaderCommandResult, ScreenReaderCursor,
    ScreenReaderCursorFrame, ScreenReaderCursorTarget, ScreenReaderKind, ScreenReaderReadKind,
    ScreenReaderReadResult, ScreenReaderSpeechRate, ScreenReaderSpeechRateScale, ScreenReaderState,
    ScreenReaderStateResult, ScreenReaderUtterance, ScreenReaderUtteranceOrigin,
    ScreenReaderVariant, Timestamp, TrailClientError, TrailClientErrorCode, TrailClientKind,
    TrailErrorDetail, invalid_output, invalid_wire_integer, is_blank_scalar, is_control_scalar,
    trimmed, wire_metadata,
};

/// Longest identifier a request carries, in UTF-8 bytes.
const IDENTIFIER_BYTES: usize = 1_024;

fn invalid(field: &str, message: impl Into<String>) -> TrailClientError {
    TrailClientError::new(TrailClientErrorCode::InvalidArgument, message)
        .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn require(valid: bool, field: &str, message: &str) -> Result<(), TrailClientError> {
    if valid {
        Ok(())
    } else {
        Err(invalid(field, message))
    }
}

/// Neither the device ID nor the client instance ID may be empty.
pub fn validate_operation_identity(
    device_id: &str,
    client_instance_id: &str,
) -> Result<(), TrailClientError> {
    require(
        !device_id.is_empty(),
        "deviceId",
        "The device ID must not be empty.",
    )?;
    require(
        !client_instance_id.is_empty(),
        "clientInstanceId",
        "The client instance ID must not be empty.",
    )
}

/// The device and the client of a device-scoped Desktop parity operation.
pub fn validate_desktop_parity_target(
    device_id: &str,
    client_instance_id: &str,
) -> Result<(), TrailClientError> {
    validate_operation_identity(device_id, client_instance_id)?;
    validate_identity(device_id, "deviceId", IDENTIFIER_BYTES)?;
    validate_identity(client_instance_id, "clientInstanceId", IDENTIFIER_BYTES)
}

fn validate_identity(
    value: &str,
    field: &str,
    maximum_byte_count: usize,
) -> Result<(), TrailClientError> {
    require(
        !value.is_empty() && value.len() <= maximum_byte_count && value == trimmed(value),
        field,
        "A Desktop parity operation identifier is invalid.",
    )
}

fn has_blank_or_control(value: &str) -> bool {
    value
        .chars()
        .any(|c| is_blank_scalar(c) || is_control_scalar(c))
}

/// An application identifier as the icon request takes it.
pub fn validate_parity_application_id(value: &str) -> Result<(), TrailClientError> {
    validate_identity(value, "applicationId", 255)?;
    require(
        !has_blank_or_control(value),
        "applicationId",
        "The application identifier is invalid.",
    )
}

/// The revision an icon request may hint: a lowercase SHA-256 in hexadecimal.
pub fn validate_icon_revision_hint(value: &str) -> Result<(), TrailClientError> {
    require(
        value.len() == 64
            && value
                .bytes()
                .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
        "revisionHint",
        "The application icon revision hint is invalid.",
    )
}

pub fn validate_deep_link_application_id(value: &str) -> Result<(), TrailClientError> {
    validate_identity(value, "applicationId", 300)?;
    require(
        !has_blank_or_control(value),
        "applicationId",
        "The saved Deep Link application identifier is invalid.",
    )
}

pub fn validate_saved_deep_link_id(value: &str) -> Result<(), TrailClientError> {
    validate_identity(value, "linkId", 64)?;
    require(
        value
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-'),
        "linkId",
        "The saved Deep Link identifier is invalid.",
    )
}

pub fn validate_saved_deep_link_name(value: &str) -> Result<(), TrailClientError> {
    validate_identity(value, "name", 4_096)?;
    require(
        !value.chars().any(is_control_scalar),
        "name",
        "The saved Deep Link name is invalid.",
    )
}

/// A saved Deep Link keeps an absolute URL, written without blanks or control characters.
pub fn validate_saved_deep_link_url(value: &str) -> Result<(), TrailClientError> {
    let has_scheme = value
        .split_once(':')
        .is_some_and(|(scheme, _)| is_valid_url_scheme(scheme));
    require(
        value.len() <= 4_096 && has_scheme && !has_blank_or_control(value),
        "url",
        "A saved Deep Link requires a canonical absolute URL.",
    )
}

fn is_valid_url_scheme(value: &str) -> bool {
    let mut characters = value.chars();
    characters
        .next()
        .is_some_and(|first| first.is_ascii_alphabetic())
        && characters.all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '-' | '.'))
}

pub fn validate_saved_location_place(place: &SavedLocationPlace) -> Result<(), TrailClientError> {
    validate_saved_location_name(&place.name, "name")?;
    validate_saved_location_coordinates(place.coordinates)?;
    require(
        place.updated_at >= place.created_at,
        "updatedAt",
        "A saved Location update time must not precede its creation time.",
    )
}

fn validate_saved_location_name(value: &str, field: &str) -> Result<(), TrailClientError> {
    validate_identity(value, field, 256)?;
    require(
        !value.chars().any(is_control_scalar),
        field,
        "A saved Location name is invalid.",
    )
}

fn validate_saved_location_coordinates(
    coordinates: LocationCoordinates,
) -> Result<(), TrailClientError> {
    require(
        coordinates.latitude.is_finite() && (-90.0..=90.0).contains(&coordinates.latitude),
        "latitude",
        "A saved Location latitude is invalid.",
    )?;
    require(
        coordinates.longitude.is_finite() && (-180.0..=180.0).contains(&coordinates.longitude),
        "longitude",
        "A saved Location longitude is invalid.",
    )
}

fn validate_location_text(
    value: &str,
    field: &str,
    maximum_byte_count: usize,
) -> Result<(), TrailClientError> {
    if trimmed(value).is_empty() || value.len() > maximum_byte_count {
        return Err(invalid(
            field,
            format!("The Location {field} must be 1 to {maximum_byte_count} bytes of text."),
        ));
    }
    Ok(())
}

/// A place search: the text, and how many results when the caller says.
pub fn validate_location_search(query: &str, limit: Option<i64>) -> Result<(), TrailClientError> {
    validate_location_text(query, "query", 256)?;
    require(
        limit.is_none_or(|limit| (1..=10).contains(&limit)),
        "limit",
        "The Location search limit must be between 1 and 10.",
    )
}

pub fn validate_location_trip_destination(
    destination: &LocationTripDestination,
) -> Result<(), TrailClientError> {
    match destination {
        LocationTripDestination::Place(place) => {
            validate_saved_location_name(&place.name, "destination.place.name")?;
            validate_saved_location_coordinates(place.coordinates)
        }
        LocationTripDestination::Coordinates(point) => validate_saved_location_coordinates(*point),
        LocationTripDestination::PlaceId(id) => {
            validate_location_text(id, "destination.placeId", 512)
        }
        LocationTripDestination::Query(text) => {
            validate_location_text(text, "destination.query", 256)
        }
    }
}

/// `configure` takes a mode and no other action does.
pub fn validate_location_trip_control(
    action: LocationTripControlAction,
    mode: Option<LocationTravelMode>,
) -> Result<(), TrailClientError> {
    if action == LocationTripControlAction::Configure {
        require(
            mode.is_some(),
            "mode",
            "Location trip configuration requires a mode.",
        )
    } else {
        require(
            mode.is_none(),
            "action",
            "Only the configure action accepts a Location trip mode.",
        )
    }
}

/// The capture a Network operation names.
pub fn validate_parity_network_traffic_id(value: &str) -> Result<(), TrailClientError> {
    validate_identity(value, "trafficId", 255)?;
    require(
        !value.chars().any(is_control_scalar),
        "trafficId",
        "The Network capture identifier is invalid.",
    )
}

pub fn validate_network_event_backfill_limit(limit: i64) -> Result<(), TrailClientError> {
    require(
        (1..=5_000).contains(&limit),
        "limit",
        "The Network event backfill limit is invalid.",
    )
}

/// Who the client is, as a request says it.
pub(super) fn wire_client_kind(kind: TrailClientKind) -> api::ClientKind {
    match kind {
        TrailClientKind::Cli => api::ClientKind::Cli,
        TrailClientKind::Desktop => api::ClientKind::Desktop,
        TrailClientKind::Mcp => api::ClientKind::Mcp,
        TrailClientKind::Remote => api::ClientKind::Remote,
        TrailClientKind::Test => api::ClientKind::Test,
        TrailClientKind::Unknown => api::ClientKind::Unknown,
        TrailClientKind::Daemon => api::ClientKind::Daemon,
    }
}

impl From<api::ScreenReaderVariant> for ScreenReaderVariant {
    fn from(source: api::ScreenReaderVariant) -> Self {
        match source {
            api::ScreenReaderVariant::Google => Self::Google,
            api::ScreenReaderVariant::Samsung => Self::Samsung,
        }
    }
}

impl From<api::ScreenReaderState> for ScreenReaderState {
    fn from(source: api::ScreenReaderState) -> Self {
        Self {
            enabled: source.enabled,
            reader: match source.reader {
                api::ScreenReaderKind::VoiceOver => ScreenReaderKind::VoiceOver,
                api::ScreenReaderKind::TalkBack => ScreenReaderKind::TalkBack,
            },
            variant: source.variant.map(Into::into),
            installed_variants: source
                .installed_variants
                .map(|variants| variants.into_iter().map(Into::into).collect()),
            touch_reaches_reader: source.touch_reaches_reader,
        }
    }
}

impl From<api::ScreenReaderSpeechRate> for ScreenReaderSpeechRate {
    fn from(source: api::ScreenReaderSpeechRate) -> Self {
        Self {
            value: source.value,
            scale: match source.scale {
                api::ScreenReaderSpeechRateScale::Percent => ScreenReaderSpeechRateScale::Percent,
                api::ScreenReaderSpeechRateScale::Multiplier => {
                    ScreenReaderSpeechRateScale::Multiplier
                }
            },
            minimum: source.minimum,
            maximum: source.maximum,
            step: source.step,
            default_value: source.default_value,
        }
    }
}

impl From<api::ScreenReaderCursor> for ScreenReaderCursor {
    fn from(source: api::ScreenReaderCursor) -> Self {
        Self {
            element_id: source.element_id,
            frame: source.frame.map(|frame| ScreenReaderCursorFrame {
                x: frame.x,
                y: frame.y,
                width: frame.width,
                height: frame.height,
            }),
            label: source.label,
            application_id: source.application_id,
            rotor: source.rotor,
        }
    }
}

fn spoken_at(text: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output("screenReader.timestamp"))
}

/// Also each `screenReaderSpeech` observation event.
impl TryFrom<api::ScreenReaderUtterance> for ScreenReaderUtterance {
    type Error = TrailClientError;

    fn try_from(source: api::ScreenReaderUtterance) -> Result<Self, Self::Error> {
        Ok(Self {
            text: source.text,
            timestamp: spoken_at(&source.timestamp)?,
            mark: source.mark.max(0).unsigned_abs(),
            group: source.group,
            interrupted: source.interrupted,
            origin: source
                .origin
                .and_then(|origin| ScreenReaderUtteranceOrigin::from_raw(origin.as_str())),
            started_at: source.started_at.as_deref().map(spoken_at).transpose()?,
            ended_at: source.ended_at.as_deref().map(spoken_at).transpose()?,
        })
    }
}

impl TryFrom<api::ApplicationAnnouncement> for ApplicationAnnouncement {
    type Error = TrailClientError;

    fn try_from(source: api::ApplicationAnnouncement) -> Result<Self, Self::Error> {
        Ok(Self {
            text: source.text,
            kind: source.kind.as_str().to_owned(),
            priority: source.priority.map(|priority| priority.as_str().to_owned()),
            application_id: source.application_id,
            timestamp: spoken_at(&source.timestamp)?,
            mark: source.mark.max(0).unsigned_abs(),
        })
    }
}

fn screen_reader_generation(value: i64) -> Result<u64, TrailClientError> {
    u64::try_from(value).map_err(|_| invalid_wire_integer("screenReader.generation"))
}

fn utterances(
    source: Vec<api::ScreenReaderUtterance>,
) -> Result<Vec<ScreenReaderUtterance>, TrailClientError> {
    source.into_iter().map(TryInto::try_into).collect()
}

/// Also the `screenReader` observation topic's payload.
impl TryFrom<api::ScreenReaderStateResponse> for ScreenReaderStateResult {
    type Error = TrailClientError;

    fn try_from(source: api::ScreenReaderStateResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: screen_reader_generation(source.generation)?,
            state: source.state.into(),
            speech_rate: source.speech_rate.map(Into::into),
            caption_panel: source.caption_panel,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::ScreenReaderCommandResponse> for ScreenReaderCommandResult {
    type Error = TrailClientError;

    fn try_from(source: api::ScreenReaderCommandResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: screen_reader_generation(source.generation)?,
            command: source
                .command
                .and_then(|command| ScreenReaderCommand::from_raw(command.as_str())),
            path: ScreenReaderCommandPath::from_raw(source.path.as_str())
                .unwrap_or(ScreenReaderCommandPath::Gesture),
            cursor: source.cursor.map(Into::into),
            utterances: utterances(source.utterances)?,
            effect: source
                .effect
                .and_then(|effect| ScreenReaderCommandEffect::from_raw(effect.as_str())),
            elapsed_milliseconds: source.elapsed_ms,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl ScreenReaderReadResult {
    /// The answer to a read of `requested`; also the `screenReaderCursor` observation topic's
    /// payload.
    pub fn from_wire(
        source: api::ScreenReaderReadResponse,
        requested: ScreenReaderReadKind,
    ) -> Result<Self, TrailClientError> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: screen_reader_generation(source.generation)?,
            read: ScreenReaderReadKind::from_raw(source.read.as_str()).unwrap_or(requested),
            cursor: source.cursor.map(Into::into),
            utterances: source.utterances.map(utterances).transpose()?,
            announcements: source
                .announcements
                .map(|list| {
                    list.into_iter()
                        .map(ApplicationAnnouncement::try_from)
                        .collect::<Result<Vec<_>, _>>()
                })
                .transpose()?,
            next: source.next.map(|next| next.max(0).unsigned_abs()),
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<&ScreenReaderCursorTarget> for api::ScreenReaderCursorTarget {
    fn from(source: &ScreenReaderCursorTarget) -> Self {
        match source {
            ScreenReaderCursorTarget::Element { id } => Self {
                element_id: Some(id.clone()),
                point: None,
            },
            ScreenReaderCursorTarget::Point(point) => Self {
                element_id: None,
                point: Some(api::NormalizedPoint {
                    x: point.x,
                    y: point.y,
                }),
            },
        }
    }
}

/// The request that reads the reader, or changes what is given.
pub fn screen_reader_state_request(
    device_id: &str,
    client_kind: TrailClientKind,
    client_instance_id: &str,
    enabled: Option<bool>,
    speech_rate: Option<f64>,
    caption_panel: Option<bool>,
) -> api::ScreenReaderStateRequest {
    api::ScreenReaderStateRequest {
        device_id: device_id.to_owned(),
        client_kind: wire_client_kind(client_kind),
        client_instance_id: client_instance_id.to_owned(),
        enabled,
        speech_rate,
        caption_panel,
    }
}

/// The request that runs a command of the reader, or moves its cursor.
pub fn screen_reader_command_request(
    device_id: &str,
    client_kind: TrailClientKind,
    client_instance_id: &str,
    command: Option<ScreenReaderCommand>,
    move_to: Option<&ScreenReaderCursorTarget>,
) -> api::ScreenReaderCommandRequest {
    api::ScreenReaderCommandRequest {
        device_id: device_id.to_owned(),
        client_kind: wire_client_kind(client_kind),
        client_instance_id: client_instance_id.to_owned(),
        command: command.map(|command| match command {
            ScreenReaderCommand::Next => api::ScreenReaderCommand::Next,
            ScreenReaderCommand::Previous => api::ScreenReaderCommand::Previous,
            ScreenReaderCommand::First => api::ScreenReaderCommand::First,
            ScreenReaderCommand::Last => api::ScreenReaderCommand::Last,
            ScreenReaderCommand::Activate => api::ScreenReaderCommand::Activate,
            ScreenReaderCommand::LongPress => api::ScreenReaderCommand::LongPress,
            ScreenReaderCommand::RotorNext => api::ScreenReaderCommand::RotorNext,
            ScreenReaderCommand::RotorPrevious => api::ScreenReaderCommand::RotorPrevious,
            ScreenReaderCommand::RotorDown => api::ScreenReaderCommand::RotorDown,
            ScreenReaderCommand::RotorUp => api::ScreenReaderCommand::RotorUp,
            ScreenReaderCommand::ScrollUp => api::ScreenReaderCommand::ScrollUp,
            ScreenReaderCommand::ScrollDown => api::ScreenReaderCommand::ScrollDown,
            ScreenReaderCommand::ScrollLeft => api::ScreenReaderCommand::ScrollLeft,
            ScreenReaderCommand::ScrollRight => api::ScreenReaderCommand::ScrollRight,
            ScreenReaderCommand::Escape => api::ScreenReaderCommand::Escape,
            ScreenReaderCommand::MagicTap => api::ScreenReaderCommand::MagicTap,
        }),
        move_to: move_to.map(Into::into),
    }
}

/// The request that reads the cursor, the speech or the announcements since a mark.
pub fn screen_reader_read_request(
    device_id: &str,
    client_kind: TrailClientKind,
    client_instance_id: &str,
    read: ScreenReaderReadKind,
    since: Option<u64>,
) -> api::ScreenReaderReadRequest {
    api::ScreenReaderReadRequest {
        device_id: device_id.to_owned(),
        client_kind: wire_client_kind(client_kind),
        client_instance_id: client_instance_id.to_owned(),
        read: match read {
            ScreenReaderReadKind::Cursor => api::ScreenReaderReadKind::Cursor,
            ScreenReaderReadKind::Speech => api::ScreenReaderReadKind::Speech,
            ScreenReaderReadKind::Announcements => api::ScreenReaderReadKind::Announcements,
        },
        since: since.map(|since| i64::try_from(since).unwrap_or(i64::MAX)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Timestamp;

    const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";

    #[track_caller]
    fn assert_invalid(field: &str, result: Result<(), TrailClientError>) {
        let error = result.expect_err("expected an invalid argument");
        assert_eq!(error.code, TrailClientErrorCode::InvalidArgument);
        assert_eq!(error.detail("field"), Some(field));
    }

    #[test]
    fn a_missing_client_identity_is_refused() {
        assert_invalid(
            "clientInstanceId",
            validate_desktop_parity_target(DEVICE, ""),
        );
        assert_invalid(
            "deviceId",
            validate_desktop_parity_target(" invalid-device", "c"),
        );
    }

    #[test]
    fn an_application_icon_takes_a_canonical_target_and_revision() {
        assert_invalid(
            "applicationId",
            validate_parity_application_id("com.example. invalid"),
        );
        assert_invalid("revisionHint", validate_icon_revision_hint(&"A".repeat(64)));
        assert_invalid("revisionHint", validate_icon_revision_hint(&"٠".repeat(32)));
        assert!(validate_icon_revision_hint(&"a0".repeat(32)).is_ok());
    }

    #[test]
    fn saved_deep_links_take_canonical_inputs() {
        assert_invalid(
            "applicationId",
            validate_deep_link_application_id("com.example. invalid"),
        );
        assert_invalid("name", validate_saved_deep_link_name("  Settings  "));
        assert_invalid("url", validate_saved_deep_link_url("settings/profile"));
        assert_invalid("linkId", validate_saved_deep_link_id("link/one"));
        assert!(validate_saved_deep_link_url("exampleapp://settings").is_ok());
    }

    #[test]
    fn a_saved_place_is_not_updated_before_it_was_created() {
        let place = SavedLocationPlace {
            id: uuid::Uuid::nil(),
            name: "São Paulo".to_owned(),
            detail: None,
            coordinates: LocationCoordinates::new(-23.5505, -46.6333).unwrap(),
            place_id: None,
            pinned: false,
            last_used_at: Timestamp::from_unix_seconds(20).unwrap(),
            created_at: Timestamp::from_unix_seconds(20).unwrap(),
            updated_at: Timestamp::from_unix_seconds(10).unwrap(),
        };
        assert_invalid("updatedAt", validate_saved_location_place(&place));
    }

    #[test]
    fn a_trip_takes_a_destination_and_a_mode_only_to_configure() {
        assert_invalid(
            "destination.query",
            validate_location_trip_destination(&LocationTripDestination::Query("  ".to_owned())),
        );
        assert_invalid("query", validate_location_search("", None));
        assert_invalid("limit", validate_location_search("park", Some(11)));
        assert_invalid(
            "action",
            validate_location_trip_control(
                LocationTripControlAction::Pause,
                Some(LocationTravelMode::Walk),
            ),
        );
        assert_invalid(
            "mode",
            validate_location_trip_control(LocationTripControlAction::Configure, None),
        );
    }

    #[test]
    fn network_operations_take_a_canonical_capture_and_limit() {
        assert_invalid(
            "trafficId",
            validate_parity_network_traffic_id(" capture-one"),
        );
        assert_invalid("limit", validate_network_event_backfill_limit(0));
    }

    #[test]
    fn a_read_answer_maps_speech_and_clamps_negative_marks() {
        let response: api::ScreenReaderReadResponse = serde_json::from_str(
            r#"{"deviceId":"d","sessionId":"s","generation":2,"read":"speech",
                "utterances":[{"text":"Ada","timestamp":"2026-01-02T03:04:05.250Z","mark":-1,
                  "origin":"element"}],
                "next":-4,
                "metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#,
        )
        .unwrap();
        let result =
            ScreenReaderReadResult::from_wire(response, ScreenReaderReadKind::Cursor).unwrap();
        assert_eq!(result.read, ScreenReaderReadKind::Speech);
        assert_eq!(result.next, Some(0));
        let utterance = &result.utterances.unwrap()[0];
        assert_eq!(utterance.mark, 0);
        assert_eq!(utterance.origin, Some(ScreenReaderUtteranceOrigin::Element));
    }
}
