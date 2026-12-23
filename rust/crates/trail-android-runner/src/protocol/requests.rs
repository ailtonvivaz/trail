//! Framing and every request the host sends.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::Serialize;
use trail_android::AndroidRunnerSpeechRequest;
use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::{
    ElementTarget, InputActionKind, InputKey, InputScope, InteractivePointerEvent, NormalizedPoint, PerceptionRequest,
    PhysicalInputAction, PlatformElementInputAction, PlatformInputAction, PlatformInputActionRequest,
};

use super::*;
use crate::canonical_json;
use crate::error::{AndroidRunnerError, RunnerResult};

/// What an action is on the wire: the already grounded platform action, flattened. Public action
/// summaries keep the user's semantic query; native targets never leak back into them.
pub(crate) struct PlatformActionSummary {
    pub(crate) scope: InputScope,
    pub(crate) kind: InputActionKind,
    pub(crate) application_id: Option<String>,
    pub(crate) target: Option<ElementTarget>,
    pub(crate) point: Option<NormalizedPoint>,
    pub(crate) end_point: Option<NormalizedPoint>,
    pub(crate) duration_milliseconds: Option<u64>,
    pub(crate) hold_duration_milliseconds: Option<u64>,
    pub(crate) key: Option<InputKey>,
    pub(crate) text: Option<String>,
}

impl PlatformActionSummary {
    fn empty(scope: InputScope, kind: InputActionKind) -> Self {
        Self {
            scope,
            kind,
            application_id: None,
            target: None,
            point: None,
            end_point: None,
            duration_milliseconds: None,
            hold_duration_milliseconds: None,
            key: None,
            text: None,
        }
    }

    pub(crate) fn new(action: &PlatformInputAction) -> Self {
        match action {
            PlatformInputAction::Physical(action) => Self::physical(action),
            PlatformInputAction::Element(action) => Self::element(action),
        }
    }

    fn physical(action: &PhysicalInputAction) -> Self {
        use InputActionKind as Kind;
        use PhysicalInputAction as Action;
        let empty = |kind| Self::empty(InputScope::Physical, kind);
        match action {
            Action::Tap { point } => Self { point: Some(*point), ..empty(Kind::Tap) },
            Action::DoubleTap { point } => Self { point: Some(*point), ..empty(Kind::DoubleTap) },
            Action::LongPress { point, duration } => Self {
                point: Some(*point),
                duration_milliseconds: Some(duration.milliseconds),
                ..empty(Kind::LongPress)
            },
            Action::Swipe { from, to, duration } => Self {
                point: Some(*from),
                end_point: Some(*to),
                duration_milliseconds: Some(duration.milliseconds),
                ..empty(Kind::Swipe)
            },
            Action::Drag { from, to, hold_duration, move_duration } => Self {
                point: Some(*from),
                end_point: Some(*to),
                duration_milliseconds: Some(move_duration.milliseconds),
                hold_duration_milliseconds: Some(hold_duration.milliseconds),
                ..empty(Kind::Drag)
            },
            Action::TypeFocused { text } => Self { text: Some(text.clone()), ..empty(Kind::Type) },
            // The Runner's key injection carries no meta state: a key with modifiers is sent below it
            // (Emulator chord, scrcpy meta state) and never here.
            Action::PressKey { key, .. } => Self { key: Some(*key), ..empty(Kind::PressKey) },
            Action::Home => empty(Kind::Home),
            Action::Back { .. } => empty(Kind::Back),
            Action::AppSwitcher => empty(Kind::AppSwitcher),
            Action::Shake => empty(Kind::Shake),
            Action::PressButton { hold, .. } => {
                Self { hold_duration_milliseconds: Some(hold.milliseconds), ..empty(Kind::PressButton) }
            }
            // Several fingers never reach the Runner: the Emulator's `sendTouch` and scrcpy inject
            // them below the guest. The Runner refuses the kind by name if one ever does.
            Action::MultiTouch(gesture) => {
                let summary = gesture.summary();
                Self {
                    point: summary.point,
                    end_point: summary.end_point,
                    duration_milliseconds: summary.duration_milliseconds,
                    ..empty(summary.kind)
                }
            }
        }
    }

    fn element(action: &PlatformElementInputAction) -> Self {
        use InputActionKind as Kind;
        use PlatformElementInputAction as Action;
        let kind = match action {
            Action::Tap { .. } => Kind::Tap,
            Action::DoubleTap { .. } => Kind::DoubleTap,
            Action::LongPress { .. } => Kind::LongPress,
            Action::Type { .. } => Kind::Type,
            Action::Fill { .. } => Kind::Fill,
        };
        let mut summary = Self {
            application_id: Some(action.application_id().to_owned()),
            target: Some(action.target().clone()),
            ..Self::empty(InputScope::Element, kind)
        };
        match action {
            Action::LongPress { duration, .. } => summary.duration_milliseconds = Some(duration.milliseconds),
            Action::Type { text, .. } | Action::Fill { text, .. } => summary.text = Some(text.clone()),
            Action::Tap { .. } | Action::DoubleTap { .. } => {}
        }
        summary
    }
}

pub(crate) fn target_payload(target: &ElementTarget) -> Result<AndroidRunnerElementTargetPayload, TrailError> {
    if target.accessibility_identifier.is_none()
        && target.label.is_none()
        && target.title.is_none()
        && target.text.is_none()
        && target.role.is_none()
    {
        return Err(TrailError::new(
            TrailErrorCode::InvalidArgument,
            "Android Runner input requires a grounded semantic element target.",
        ));
    }
    Ok(AndroidRunnerElementTargetPayload {
        accessibility_identifier: target.accessibility_identifier.clone(),
        label: target.label.clone(),
        title: target.title.clone(),
        text: target.text.clone(),
        role: target.role.map(|role| role.as_str().to_owned()),
        ordinal: target.ordinal,
    })
}

fn point_payload(point: NormalizedPoint) -> AndroidRunnerNormalizedPointPayload {
    AndroidRunnerNormalizedPointPayload { x: point.x, y: point.y }
}

impl AndroidRunnerPrivateProtocol {
    pub const VERSION: AndroidRunnerProtocolVersion = AndroidRunnerProtocolVersion {
        major: crate::ANDROID_RUNNER_PROTOCOL_MAJOR,
        minor: crate::ANDROID_RUNNER_PROTOCOL_MINOR,
    };
    pub const MAXIMUM_CONTROL_FRAME_SIZE: usize = 1_048_576;
    pub const MAXIMUM_PERCEPTION_FRAME_SIZE: usize = 8_388_608;
    pub const MAXIMUM_TOOL_FRAME_SIZE: usize = 8_388_608;
    pub const MAXIMUM_PERCEPTION_AGGREGATE_TEXT_BYTES: usize = 2 * 1024 * 1024;
    pub const MAXIMUM_ACCESSIBILITY_NODE_COUNT: i64 = 3000;
    pub const MAXIMUM_ACCESSIBILITY_DEPTH: i64 = 60;
    pub const MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD: usize = 16384;
    pub const MAXIMUM_ACCESSIBILITY_AGGREGATE_TEXT_BYTES: usize = 2 * 1024 * 1024;
    pub const MAXIMUM_CLIPBOARD_UTF8_BYTES: usize = 4 * 1024 * 1024;
    pub const MAXIMUM_INBOUND_FRAME_SIZE: usize = Self::MAXIMUM_PERCEPTION_FRAME_SIZE + 4;
    pub const MAXIMUM_IDENTITY_FIELD_BYTES: usize = 512;
    pub const MAXIMUM_REQUEST_ID_BYTES: usize = 128;
    pub const MINIMUM_SECRET_BYTES: usize = 32;
    pub const AUTHENTICATION_BYTE_COUNT: usize = 32;
    pub const AUTHENTICATION_BASE64_BYTE_COUNT: usize = 44;
    /// Smallest Runner challenge: 16 random bytes in base64 (the Runner draws 32).
    pub const MINIMUM_CHALLENGE_BASE64_BYTES: usize = 24;
    /// Domain separator of the host's proof in `runner.accepted`; never reused for another HMAC.
    pub const ACCEPTED_PROOF_DOMAIN: &str = "trail.android-runner.accepted.v1";
    pub const MAXIMUM_RUNNER_ERROR_BYTES: usize = 16384;
    /// The largest push frame; anything bigger is a response and is not decoded.
    pub const MAXIMUM_PUSH_FRAME_SIZE: usize = 1_024;
    pub const MAXIMUM_REGIONAL_LOCALES: usize = 16;
    /// Upper bounds on the supported lists: the device reports about 600 languages and 420 zones.
    pub const MAXIMUM_REGIONAL_SUPPORTED_ITEMS: usize = 4_096;
    /// Ten minutes of mono signed 16-bit PCM at 48 kHz.
    pub const MAXIMUM_MICROPHONE_AUDIO_BYTES: i64 = 48_000 * 2 * 600;
    /// Raw bytes of one audio chunk; in base64 it stays under the control frame limit.
    pub const MAXIMUM_MICROPHONE_CHUNK_BYTES: usize = 524_288;
    pub const MAXIMUM_SPEECH_TEXT_BYTES: usize = 16_384;
    pub const MAXIMUM_SPEECH_NAME_BYTES: usize = 255;
    /// The largest WAV file a speech brings; in base64 it stays under the tool frame limit.
    pub const MAXIMUM_SPEECH_WAV_BYTES: usize = 6_000_000;

    pub(crate) fn encode<Payload: Serialize>(
        envelope: &AndroidRunnerEnvelope<Payload>,
        maximum_body_size: usize,
    ) -> RunnerResult<Vec<u8>> {
        let body = canonical_json::to_vec(envelope)
            .map_err(|_| AndroidRunnerError::from(AndroidRunnerPrivateProtocolError::MalformedFrame))?;
        Self::require_body_size(body.len(), maximum_body_size)?;
        Ok(body)
    }

    pub fn frame(body: &[u8], maximum_body_size: usize) -> Result<Vec<u8>, AndroidRunnerPrivateProtocolError> {
        Self::require_body_size(body.len(), maximum_body_size)?;
        let length = u32::try_from(body.len()).map_err(|_| AndroidRunnerPrivateProtocolError::FrameTooLarge)?;
        let mut frame = Vec::with_capacity(body.len() + 4);
        frame.extend_from_slice(&length.to_be_bytes());
        frame.extend_from_slice(body);
        Ok(frame)
    }

    /// The bound `decode_frame_length` applies, for a body the reader already took off the socket.
    pub fn require_body_size(count: usize, maximum_body_size: usize) -> Result<(), AndroidRunnerPrivateProtocolError> {
        if count == 0 {
            return Err(AndroidRunnerPrivateProtocolError::MalformedFrame);
        }
        if !Self::is_supported_inbound_body_size(maximum_body_size) || count > maximum_body_size {
            return Err(AndroidRunnerPrivateProtocolError::FrameTooLarge);
        }
        Ok(())
    }

    /// Validates the fixed-width prefix before a caller allocates or reads a body buffer.
    pub fn decode_frame_length(
        header: &[u8],
        maximum_body_size: usize,
    ) -> Result<usize, AndroidRunnerPrivateProtocolError> {
        let header: [u8; 4] = header.try_into().map_err(|_| AndroidRunnerPrivateProtocolError::MalformedFrame)?;
        let length = usize::try_from(u32::from_be_bytes(header))
            .map_err(|_| AndroidRunnerPrivateProtocolError::FrameTooLarge)?;
        Self::require_body_size(length, maximum_body_size)?;
        Ok(length)
    }

    pub(crate) fn is_supported_inbound_body_size(value: usize) -> bool {
        value == Self::MAXIMUM_CONTROL_FRAME_SIZE || value == Self::MAXIMUM_PERCEPTION_FRAME_SIZE
    }

    pub(crate) fn is_bounded_identity(value: &str) -> bool {
        !value.is_empty() && value.len() <= Self::MAXIMUM_IDENTITY_FIELD_BYTES
    }

    pub(crate) fn validate_request_id(request_id: &str) -> Result<(), AndroidRunnerPrivateProtocolError> {
        if request_id.is_empty() || request_id.len() > Self::MAXIMUM_REQUEST_ID_BYTES {
            return Err(AndroidRunnerPrivateProtocolError::RequestMismatch);
        }
        Ok(())
    }

    fn request_body<Payload: Serialize>(kind: &str, request_id: &str, payload: Payload) -> RunnerResult<Vec<u8>> {
        Self::bounded_request_body(kind, request_id, payload, Self::MAXIMUM_CONTROL_FRAME_SIZE)
    }

    fn bounded_request_body<Payload: Serialize>(
        kind: &str,
        request_id: &str,
        payload: Payload,
        maximum_body_size: usize,
    ) -> RunnerResult<Vec<u8>> {
        Self::validate_request_id(request_id)?;
        Self::encode(
            &AndroidRunnerEnvelope {
                version: Self::VERSION,
                kind: kind.to_owned(),
                request_id: Some(request_id.to_owned()),
                payload,
            },
            maximum_body_size,
        )
    }

    fn empty_request(kind: &str, request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::request_body(kind, request_id, AndroidRunnerEmptyPayload {})
    }

    pub(crate) fn ping_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::PING, request_id)
    }

    pub(crate) fn shutdown_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::SHUTDOWN, request_id)
    }

    /// The subscribe request of `push`.
    pub(crate) fn subscribe_body(push: AndroidRunnerPush, request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(&push.request_type(), request_id)
    }

    pub(crate) fn screen_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::SCREEN_GET, request_id)
    }

    pub(crate) fn perception_body(request_id: &str, application_id: &str) -> RunnerResult<Vec<u8>> {
        if PerceptionRequest::new(application_id).is_err() {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "applicationID" }.into());
        }
        Self::request_body(
            message_type::PERCEPTION_SNAPSHOT,
            request_id,
            AndroidRunnerPerceptionRequestPayload { application_id: application_id.to_owned() },
        )
    }

    pub(crate) fn validate_accessibility_request_limits(
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> Result<(), AndroidRunnerPrivateProtocolError> {
        if maximum_node_count != Self::MAXIMUM_ACCESSIBILITY_NODE_COUNT
            || maximum_depth != Self::MAXIMUM_ACCESSIBILITY_DEPTH
        {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "accessibility.limits" });
        }
        Ok(())
    }

    pub(crate) fn accessibility_tree_body(
        request_id: &str,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> RunnerResult<Vec<u8>> {
        Self::validate_accessibility_request_limits(maximum_node_count, maximum_depth)?;
        Self::request_body(
            message_type::ACCESSIBILITY_TREE,
            request_id,
            AndroidRunnerAccessibilityTreeRequestPayload { maximum_node_count, maximum_depth },
        )
    }

    pub(crate) fn accessibility_hit_test_body(
        request_id: &str,
        point: NormalizedPoint,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> RunnerResult<Vec<u8>> {
        Self::validate_accessibility_request_limits(maximum_node_count, maximum_depth)?;
        Self::request_body(
            message_type::ACCESSIBILITY_HIT_TEST,
            request_id,
            AndroidRunnerAccessibilityHitTestRequestPayload {
                x: point.x,
                y: point.y,
                maximum_node_count,
                maximum_depth,
            },
        )
    }

    pub(crate) fn screen_reader_events_body(request_id: &str, since: Option<u64>) -> RunnerResult<Vec<u8>> {
        Self::request_body(
            message_type::SCREEN_READER_EVENTS,
            request_id,
            AndroidRunnerScreenReaderEventsRequest { since },
        )
    }

    pub(crate) fn screen_reader_focus_body(request_id: &str, point: NormalizedPoint) -> RunnerResult<Vec<u8>> {
        Self::request_body(message_type::SCREEN_READER_FOCUS, request_id, point_payload(point))
    }

    pub(crate) fn clipboard_support_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::CLIPBOARD_SUPPORT, request_id)
    }

    pub(crate) fn clipboard_read_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::CLIPBOARD_READ, request_id)
    }

    pub(crate) fn clipboard_write_body(request_id: &str, text: &str) -> RunnerResult<Vec<u8>> {
        Self::validate_request_id(request_id)?;
        let byte_count = text.len();
        if byte_count > Self::MAXIMUM_CLIPBOARD_UTF8_BYTES {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Clipboard text exceeds the 4 MiB UTF-8 limit.",
            )
            .detail("maximumBytes", Self::MAXIMUM_CLIPBOARD_UTF8_BYTES.to_string())
            .detail("actualBytes", byte_count.to_string())
            .into());
        }
        Self::bounded_request_body(
            message_type::CLIPBOARD_WRITE,
            request_id,
            AndroidRunnerClipboardWritePayload { text_base64: STANDARD.encode(text) },
            Self::MAXIMUM_TOOL_FRAME_SIZE,
        )
    }

    pub(crate) fn regional_locales_read_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::REGIONAL_LOCALES_READ, request_id)
    }

    pub(crate) fn regional_supported_read_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::REGIONAL_SUPPORTED_READ, request_id)
    }

    pub(crate) fn regional_locales_write_body(request_id: &str, languages: &[String]) -> RunnerResult<Vec<u8>> {
        if !(1..=Self::MAXIMUM_REGIONAL_LOCALES).contains(&languages.len())
            || !languages.iter().all(|tag| Self::is_locale_tag(tag))
        {
            return Err(
                TrailError::new(TrailErrorCode::InvalidArgument, "Locale list must hold 1 to 16 BCP 47 tags.").into()
            );
        }
        Self::request_body(
            message_type::REGIONAL_LOCALES_WRITE,
            request_id,
            AndroidRunnerRegionalLocalesPayload { languages: languages.to_vec() },
        )
    }

    pub(crate) fn is_locale_tag(tag: &str) -> bool {
        (1..=64).contains(&tag.len()) && tag.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
    }

    pub(crate) fn location_fused_mock_set_body(
        request_id: &str,
        latitude: f64,
        longitude: f64,
    ) -> RunnerResult<Vec<u8>> {
        if !(-90.0..=90.0).contains(&latitude) || !(-180.0..=180.0).contains(&longitude) {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "location.coordinate" }.into());
        }
        Self::request_body(
            message_type::LOCATION_FUSED_MOCK_SET,
            request_id,
            AndroidRunnerFusedMockSetPayload { latitude, longitude },
        )
    }

    pub(crate) fn location_fused_mock_clear_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::LOCATION_FUSED_MOCK_CLEAR, request_id)
    }

    /// The Runner's own package name rule: dot-separated Java identifiers, at least two segments.
    pub(crate) fn is_package_name(name: &str) -> bool {
        if !(1..=255).contains(&name.len()) {
            return false;
        }
        let segments: Vec<&str> = name.split('.').collect();
        segments.len() >= 2
            && segments.iter().all(|segment| {
                segment.bytes().next().is_some_and(|first| first.is_ascii_alphabetic())
                    && segment.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'_')
            })
    }

    pub(crate) fn microphone_set_body(
        request_id: &str,
        package_name: &str,
        audio_bytes: i64,
        loop_audio: bool,
        live: bool,
    ) -> RunnerResult<Vec<u8>> {
        let mismatch = |field| AndroidRunnerError::from(AndroidRunnerPrivateProtocolError::FieldMismatch { field });
        if !Self::is_package_name(package_name) {
            return Err(mismatch("microphone.packageName"));
        }
        if !(0..=Self::MAXIMUM_MICROPHONE_AUDIO_BYTES).contains(&audio_bytes) || audio_bytes % 2 != 0 {
            return Err(mismatch("microphone.audioBytes"));
        }
        if live && (audio_bytes != 0 || loop_audio) {
            return Err(mismatch("microphone.live"));
        }
        Self::request_body(
            message_type::MICROPHONE_SET,
            request_id,
            AndroidRunnerMicrophoneSetPayload { package_name: package_name.to_owned(), audio_bytes, loop_audio, live },
        )
    }

    fn is_audio_chunk(chunk: &[u8]) -> bool {
        (2..=Self::MAXIMUM_MICROPHONE_CHUNK_BYTES).contains(&chunk.len()) && chunk.len().is_multiple_of(2)
    }

    pub(crate) fn microphone_stream_body(request_id: &str, chunk: &[u8]) -> RunnerResult<Vec<u8>> {
        if !Self::is_audio_chunk(chunk) {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "microphone.stream" }.into());
        }
        // No line breaks: the Runner decodes with NO_WRAP.
        Self::request_body(
            message_type::MICROPHONE_STREAM,
            request_id,
            AndroidRunnerMicrophoneStreamPayload { audio_base64: STANDARD.encode(chunk) },
        )
    }

    pub(crate) fn microphone_audio_body(request_id: &str, offset: i64, chunk: &[u8]) -> RunnerResult<Vec<u8>> {
        // A chunk is at most 512 KiB, so its length fits.
        if !Self::is_audio_chunk(chunk)
            || offset < 0
            || offset % 2 != 0
            || offset > Self::MAXIMUM_MICROPHONE_AUDIO_BYTES - chunk.len() as i64
        {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "microphone.audio" }.into());
        }
        // No line breaks: the Runner decodes with NO_WRAP.
        Self::request_body(
            message_type::MICROPHONE_AUDIO,
            request_id,
            AndroidRunnerMicrophoneAudioPayload { offset, audio_base64: STANDARD.encode(chunk) },
        )
    }

    pub(crate) fn speech_start_body(request_id: &str, speech: &AndroidRunnerSpeechRequest) -> RunnerResult<Vec<u8>> {
        let fits = |value: &str, limit| !value.trim().is_empty() && value.len() <= limit;
        let names = [&speech.voice, &speech.language];
        if !fits(&speech.text, Self::MAXIMUM_SPEECH_TEXT_BYTES)
            || names.into_iter().flatten().any(|name| !fits(name, Self::MAXIMUM_SPEECH_NAME_BYTES))
        {
            return Err(AndroidRunnerPrivateProtocolError::FieldMismatch { field: "speech.start" }.into());
        }
        let AndroidRunnerSpeechRequest { text, voice, language } = speech.clone();
        Self::request_body(
            message_type::SPEECH_START,
            request_id,
            AndroidRunnerSpeechStartPayload { text, voice, language },
        )
    }

    pub(crate) fn speech_read_body(request_id: &str, id: i64) -> RunnerResult<Vec<u8>> {
        Self::request_body(message_type::SPEECH_READ, request_id, AndroidRunnerSpeechReadPayload { id })
    }

    pub(crate) fn microphone_clear_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::MICROPHONE_CLEAR, request_id)
    }

    pub(crate) fn microphone_state_body(request_id: &str) -> RunnerResult<Vec<u8>> {
        Self::empty_request(message_type::MICROPHONE_STATE, request_id)
    }

    pub(crate) fn action_body(request_id: &str, request: &PlatformInputActionRequest) -> RunnerResult<Vec<u8>> {
        let unsupported =
            |message| AndroidRunnerError::from(TrailError::new(TrailErrorCode::InputUnsupported, message));
        match &request.action {
            PlatformInputAction::Physical(PhysicalInputAction::Shake) => {
                return Err(unsupported("Android Shake is a host-fenced sensor action, not a Runner action."));
            }
            PlatformInputAction::Physical(PhysicalInputAction::PressButton { .. }) => {
                return Err(unsupported("Android hardware buttons are injected by the host, not the Runner."));
            }
            _ => {}
        }
        let summary = PlatformActionSummary::new(&request.action);
        let target = summary.target.as_ref().map(target_payload).transpose()?;
        Self::request_body(
            message_type::ACTION_PERFORM,
            request_id,
            AndroidRunnerActionRequestPayload {
                action_id: request.action_id.clone(),
                scope: summary.scope.as_str().to_owned(),
                kind: summary.kind.as_str().to_owned(),
                application_id: summary.application_id,
                target,
                point: summary.point.map(point_payload),
                end_point: summary.end_point.map(point_payload),
                duration_milliseconds: summary.duration_milliseconds,
                hold_duration_milliseconds: summary.hold_duration_milliseconds,
                key: summary.key.map(|key| key.as_str().to_owned()),
                text: summary.text,
            },
        )
    }

    pub(crate) fn interactive_pointer_body(request_id: &str, event: &InteractivePointerEvent) -> RunnerResult<Vec<u8>> {
        let invalid = |message| AndroidRunnerError::from(TrailError::new(TrailErrorCode::InvalidArgument, message));
        if event.gesture_id.len() > 256 {
            return Err(invalid("The Android Runner pointer gesture ID exceeds its private protocol limit."));
        }
        if event.sequence > i64::MAX as u64 {
            return Err(invalid("The Android Runner pointer sequence exceeds its private protocol limit."));
        }
        Self::request_body(
            message_type::POINTER_PERFORM,
            request_id,
            AndroidRunnerPointerRequestPayload {
                gesture_id: event.gesture_id.clone(),
                sequence: event.sequence,
                phase: event.phase().as_str().to_owned(),
                point: point_payload(event.point()),
            },
        )
    }
}
