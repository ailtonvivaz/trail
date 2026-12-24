//! Decoding and validating everything the Runner sends back.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::de::DeserializeOwned;
use serde::de::value::{Error as ValueError, StrDeserializer};
use serde::{Deserialize, de::IntoDeserializer};
use trail_android::{
    AndroidRunnerMicrophoneResult, AndroidRunnerMicrophoneState, AndroidRunnerSpeech, AndroidRunnerSpeechFailure,
};
use trail_base::{TrailError, TrailErrorCode};
use trail_runtime::{
    DevicePhysicalOrientation, ElementTarget, ElementTargetSelectors, InputActionKind, InputResolution,
    InputResolutionMethod, InputScope, InteractivePointerEvent, NormalizedPoint, PerceptionRequest, PerceptionRole,
    PerformedTouch, PerformedTouchPoint, PlatformActionResult, PlatformInputActionRequest, PlatformPerceptionNode,
    PlatformPerceptionObservation, ScreenCornerRadii, ScreenGeometry, ScreenOrientation, ScreenPixelSize, ScreenRect,
    ScreenTouchKind, perception_limits,
};

use super::requests::{PlatformActionSummary, target_payload};
use super::*;
use crate::error::{AndroidRunnerError, RunnerResult};
use trail_android::single_display;

const FUSED_MOCK_REASONS: [&str; 2] = ["play_services_unavailable", "mock_mode_refused"];
const MICROPHONE_REASONS: [&str; 2] = ["app_not_found", "routing_refused"];

fn mismatch(field: &'static str) -> AndroidRunnerError {
    AndroidRunnerPrivateProtocolError::FieldMismatch { field }.into()
}

/// The value of a wire enum spelled `raw`.
fn wire_enum<T: DeserializeOwned>(raw: &str) -> Option<T> {
    let deserializer: StrDeserializer<'_, ValueError> = raw.into_deserializer();
    // An unknown spelling is the only failure; the caller names the field.
    T::deserialize(deserializer).ok()
}

/// The part of an envelope every message has.
#[derive(Deserialize)]
struct EnvelopeHeader {
    #[serde(rename = "version")]
    _version: AndroidRunnerProtocolVersion,
    #[serde(rename = "type")]
    kind: String,
    #[serde(rename = "requestID")]
    _request_id: Option<String>,
}

/// Just enough of an envelope to tell the Runner's push from a response.
#[derive(Deserialize)]
struct PushProbe {
    #[serde(rename = "type")]
    kind: String,
    #[serde(rename = "requestID")]
    request_id: Option<String>,
}

/// The Runner's semantic failures: transport, fencing and malformed-wire failures stay host-owned.
fn remote_error_code(code: &str) -> Option<(TrailErrorCode, bool)> {
    Some(match code {
        "invalid_argument" => (TrailErrorCode::InvalidArgument, false),
        "application_not_foreground" => (TrailErrorCode::ApplicationNotForeground, true),
        "application_context_changed" => (TrailErrorCode::ApplicationContextChanged, false),
        "capability_unavailable" => (TrailErrorCode::CapabilityUnavailable, false),
        "target_not_found" => (TrailErrorCode::TargetNotFound, false),
        "target_ambiguous" => (TrailErrorCode::TargetAmbiguous, false),
        "target_not_actionable" => (TrailErrorCode::TargetNotActionable, false),
        "input_unsupported" => (TrailErrorCode::InputUnsupported, false),
        "system_overlay_present" => (TrailErrorCode::SystemOverlayPresent, false),
        "timeout" => (TrailErrorCode::Timeout, true),
        _ => return None,
    })
}

impl AndroidRunnerPrivateProtocol {
    pub(crate) fn decode<Payload: DeserializeOwned>(
        body: &[u8],
        maximum_body_size: usize,
    ) -> RunnerResult<AndroidRunnerEnvelope<Payload>> {
        Self::require_body_size(body.len(), maximum_body_size)?;
        serde_json::from_slice(body).map_err(|_| AndroidRunnerPrivateProtocolError::MalformedFrame.into())
    }

    pub(crate) fn require_exact_version(actual: AndroidRunnerProtocolVersion, field: &'static str) -> RunnerResult<()> {
        if actual == Self::VERSION { Ok(()) } else { Err(mismatch(field)) }
    }

    fn validate_response_envelope<Payload>(
        envelope: &AndroidRunnerEnvelope<Payload>,
        expected_type: &str,
        request_id: &str,
        runner_instance_id: &str,
        expected_runner_instance_id: &str,
    ) -> RunnerResult<()> {
        Self::require_exact_version(envelope.version, "envelope.version")?;
        if envelope.kind != expected_type {
            return Err(AndroidRunnerPrivateProtocolError::UnexpectedMessage {
                expected: expected_type.to_owned(),
                actual: envelope.kind.clone(),
            }
            .into());
        }
        Self::validate_request_id(request_id)?;
        if envelope.request_id.as_deref() != Some(request_id) {
            return Err(AndroidRunnerPrivateProtocolError::RequestMismatch.into());
        }
        if !Self::is_bounded_identity(runner_instance_id) || runner_instance_id != expected_runner_instance_id {
            return Err(AndroidRunnerPrivateProtocolError::RunnerInstanceMismatch.into());
        }
        Ok(())
    }

    fn throw_remote_error_if_present(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<()> {
        if body.is_empty() || body.len() > Self::MAXIMUM_PERCEPTION_FRAME_SIZE {
            return Err(AndroidRunnerPrivateProtocolError::FrameTooLarge.into());
        }
        let header: EnvelopeHeader = serde_json::from_slice(body)
            .map_err(|_| AndroidRunnerError::from(AndroidRunnerPrivateProtocolError::MalformedFrame))?;
        if header.kind != message_type::ERROR {
            return Ok(());
        }
        let envelope: AndroidRunnerEnvelope<AndroidRunnerErrorPayload> =
            Self::decode(body, Self::MAXIMUM_CONTROL_FRAME_SIZE)?;
        Self::validate_response_envelope(
            &envelope,
            message_type::ERROR,
            request_id,
            &envelope.payload.runner_instance_id,
            runner_instance_id,
        )?;
        let payload = envelope.payload;
        if payload.message.trim().is_empty() || payload.message.len() > Self::MAXIMUM_RUNNER_ERROR_BYTES {
            return Err(AndroidRunnerPrivateProtocolError::MalformedFrame.into());
        }
        let (code, retryable) = remote_error_code(&payload.code).ok_or_else(|| mismatch("runner.error.code"))?;
        Err(TrailError::new(code, payload.message)
            .retryable(retryable || payload.retryable == Some(true))
            .detail("origin", "authenticated-android-runner")
            .into())
    }

    /// A remote error, or the payload of a response of `expected_type` to `request_id` from this
    /// Runner, `instance` reading the Runner that signed it.
    fn response<Payload: DeserializeOwned>(
        body: &[u8],
        expected_type: &str,
        request_id: &str,
        runner_instance_id: &str,
        maximum_body_size: usize,
        instance: impl Fn(&Payload) -> &str,
    ) -> RunnerResult<Payload> {
        Self::throw_remote_error_if_present(body, request_id, runner_instance_id)?;
        let envelope: AndroidRunnerEnvelope<Payload> = Self::decode(body, maximum_body_size)?;
        Self::validate_response_envelope(
            &envelope,
            expected_type,
            request_id,
            instance(&envelope.payload),
            runner_instance_id,
        )?;
        Ok(envelope.payload)
    }

    /// A response that only names its Runner. A `runner.error` here is an unexpected message.
    fn validate_instance_response(
        body: &[u8],
        expected_type: &str,
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<()> {
        Self::validate_request_id(request_id)?;
        if !Self::is_bounded_identity(runner_instance_id) {
            return Err(AndroidRunnerPrivateProtocolError::RunnerInstanceMismatch.into());
        }
        let envelope: AndroidRunnerEnvelope<AndroidRunnerInstancePayload> =
            Self::decode(body, Self::MAXIMUM_CONTROL_FRAME_SIZE)?;
        Self::validate_response_envelope(
            &envelope,
            expected_type,
            request_id,
            &envelope.payload.runner_instance_id,
            runner_instance_id,
        )
    }

    pub(crate) fn validate_pong(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<()> {
        Self::validate_instance_response(body, message_type::PONG, request_id, runner_instance_id)
    }

    pub(crate) fn validate_subscribed(
        push: AndroidRunnerPush,
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<()> {
        Self::validate_instance_response(body, &push.answer_type(), request_id, runner_instance_id)
    }

    pub(crate) fn validate_closing(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<()> {
        Self::validate_instance_response(body, message_type::CLOSING, request_id, runner_instance_id)
    }

    /// The Runner's unsolicited push `body` is, or `None` for a response.
    pub(crate) fn push(body: &[u8]) -> Option<AndroidRunnerPush> {
        if body.len() > Self::MAXIMUM_PUSH_FRAME_SIZE {
            return None;
        }
        // What does not parse is not a push: the request waiting for a response reports it.
        let probe: PushProbe = serde_json::from_slice(body).ok()?;
        if probe.request_id.is_some() {
            return None;
        }
        AndroidRunnerPush::ALL.into_iter().find(|push| push.changed_type() == probe.kind)
    }

    pub(crate) fn screen_geometry(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<ScreenGeometry> {
        let payload: AndroidRunnerScreenPayload = Self::response(
            body,
            message_type::SCREEN,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerScreenPayload| &payload.runner_instance_id,
        )?;
        geometry(&payload.geometry)
    }

    pub fn perception_observation(
        body: &[u8],
        request: &PerceptionRequest,
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<PlatformPerceptionObservation> {
        let payload: AndroidRunnerPerceptionSnapshotPayload = Self::response(
            body,
            message_type::PERCEPTION_SNAPSHOT_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_PERCEPTION_FRAME_SIZE,
            |payload: &AndroidRunnerPerceptionSnapshotPayload| &payload.runner_instance_id,
        )?;
        if payload.application_id != request.application_id
            || payload.nodes.is_empty()
            || payload.nodes.len() > perception_limits::MAXIMUM_NODES
        {
            return Err(mismatch("perception"));
        }
        validate_truncation(payload.truncated, payload.truncation_reason.as_deref())?;
        validate_perception_preorder(&payload.nodes)?;
        validate_perception_aggregate_text_bytes(&payload.nodes, payload.truncation_reason.as_deref())?;
        let nodes = payload
            .nodes
            .into_iter()
            .enumerate()
            .map(|(index, node)| perception_node(node, index))
            .collect::<RunnerResult<Vec<_>>>()?;
        let mut observation =
            PlatformPerceptionObservation::new(payload.application_id, geometry(&payload.geometry)?, nodes);
        observation.truncated = payload.truncated;
        observation.truncation_reason = payload.truncation_reason;
        observation.keyboard_visible = Some(payload.keyboard_visible);
        Ok(observation)
    }

    pub(crate) fn accessibility_tree_snapshot(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> RunnerResult<AndroidRunnerAccessibilitySnapshot> {
        Self::validate_accessibility_request_limits(maximum_node_count, maximum_depth)?;
        let payload: AndroidRunnerAccessibilityTreePayload = Self::response(
            body,
            message_type::ACCESSIBILITY_TREE_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerAccessibilityTreePayload| &payload.runner_instance_id,
        )?;
        if payload.nodes.is_empty() || payload.nodes.len() > usize::try_from(maximum_node_count).unwrap_or(0) {
            return Err(mismatch("accessibility.nodes"));
        }
        validate_accessibility_preorder(&payload.nodes, maximum_depth)?;
        validate_accessibility_aggregate_text_bytes(&payload.nodes)?;
        let nodes = payload
            .nodes
            .into_iter()
            .enumerate()
            .map(|(index, node)| accessibility_node(node, Some(index), maximum_node_count, maximum_depth))
            .collect::<RunnerResult<Vec<_>>>()?;
        let reason_known =
            payload.truncation_reason.as_deref().is_none_or(|reason| ["node_limit", "depth_limit"].contains(&reason));
        let application_bounded = payload.application_id.as_deref().is_none_or(|id| !id.is_empty() && id.len() <= 255);
        if !reason_known || !application_bounded {
            return Err(mismatch("accessibility.tree"));
        }
        Ok(AndroidRunnerAccessibilitySnapshot {
            geometry: geometry(&payload.geometry)?,
            nodes,
            application_id: payload.application_id,
            truncation_reason: payload.truncation_reason,
        })
    }

    pub(crate) fn accessibility_hit_test_result(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        maximum_node_count: i64,
        maximum_depth: i64,
    ) -> RunnerResult<AndroidRunnerAccessibilityHitTest> {
        Self::validate_accessibility_request_limits(maximum_node_count, maximum_depth)?;
        let payload: AndroidRunnerAccessibilityHitTestPayload = Self::response(
            body,
            message_type::ACCESSIBILITY_HIT_TEST_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerAccessibilityHitTestPayload| &payload.runner_instance_id,
        )?;
        if let Some(node) = &payload.node {
            validate_accessibility_aggregate_text_bytes(std::slice::from_ref(node))?;
        }
        Ok(AndroidRunnerAccessibilityHitTest {
            geometry: geometry(&payload.geometry)?,
            node: payload
                .node
                .map(|node| accessibility_node(node, None, maximum_node_count, maximum_depth))
                .transpose()?,
        })
    }

    pub(crate) fn screen_reader_focused(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<bool> {
        let payload: AndroidRunnerScreenReaderFocusResult = Self::response(
            body,
            message_type::SCREEN_READER_FOCUS_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerScreenReaderFocusResult| &payload.runner_instance_id,
        )?;
        Ok(payload.focused)
    }

    pub(crate) fn screen_reader_events(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<AndroidRunnerJournalBatch> {
        Self::response(
            body,
            message_type::SCREEN_READER_EVENTS_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerJournalBatch| &payload.runner_instance_id,
        )
    }

    pub(crate) fn regional_supported(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<AndroidRunnerRegionalSupported> {
        let payload: AndroidRunnerRegionalSupportedResultPayload = Self::response(
            body,
            message_type::REGIONAL_SUPPORTED_READ_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerRegionalSupportedResultPayload| &payload.runner_instance_id,
        )?;
        if payload.languages.len() > Self::MAXIMUM_REGIONAL_SUPPORTED_ITEMS
            || !payload.languages.iter().all(|tag| Self::is_locale_tag(tag))
        {
            return Err(mismatch("regional.supported.languages"));
        }
        if payload.time_zones.len() > Self::MAXIMUM_REGIONAL_SUPPORTED_ITEMS
            || !payload.time_zones.iter().all(|zone| (1..=64).contains(&zone.len()))
        {
            return Err(mismatch("regional.supported.timeZones"));
        }
        Ok(AndroidRunnerRegionalSupported { languages: payload.languages, time_zones: payload.time_zones })
    }

    pub(crate) fn regional_locales(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_type: &str,
    ) -> RunnerResult<Vec<String>> {
        let payload: AndroidRunnerRegionalLocalesResultPayload = Self::response(
            body,
            expected_type,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerRegionalLocalesResultPayload| &payload.runner_instance_id,
        )?;
        if payload.languages.len() > Self::MAXIMUM_REGIONAL_LOCALES
            || !payload.languages.iter().all(|tag| Self::is_locale_tag(tag))
        {
            return Err(mismatch("regional.languages"));
        }
        Ok(payload.languages)
    }

    pub(crate) fn fused_mock_result(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_type: &str,
    ) -> RunnerResult<AndroidRunnerFusedMockResult> {
        let payload: AndroidRunnerFusedMockResultPayload = Self::response(
            body,
            expected_type,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerFusedMockResultPayload| &payload.runner_instance_id,
        )?;
        if payload.reason.as_deref().is_some_and(|reason| !FUSED_MOCK_REASONS.contains(&reason)) {
            return Err(mismatch("location.reason"));
        }
        Ok(AndroidRunnerFusedMockResult { active: payload.active, reason: payload.reason })
    }

    /// The answer to a microphone set (`microphone.set-result`) or clear.
    pub(crate) fn microphone_result(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_type: &str,
    ) -> RunnerResult<AndroidRunnerMicrophoneResult> {
        let payload: AndroidRunnerMicrophoneResultPayload = Self::response(
            body,
            expected_type,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerMicrophoneResultPayload| &payload.runner_instance_id,
        )?;
        if payload.reason.as_deref().is_some_and(|reason| payload.active || !MICROPHONE_REASONS.contains(&reason)) {
            return Err(mismatch("microphone.reason"));
        }
        Ok(AndroidRunnerMicrophoneResult { active: payload.active, reason: payload.reason })
    }

    pub(crate) fn microphone_audio_accepted(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_type: &str,
    ) -> RunnerResult<bool> {
        let payload: AndroidRunnerMicrophoneAudioResultPayload = Self::response(
            body,
            expected_type,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerMicrophoneAudioResultPayload| &payload.runner_instance_id,
        )?;
        Ok(payload.accepted)
    }

    pub(crate) fn speech_started(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<i64> {
        let payload: AndroidRunnerSpeechStartedPayload = Self::response(
            body,
            message_type::SPEECH_STARTED,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerSpeechStartedPayload| &payload.runner_instance_id,
        )?;
        Ok(payload.id)
    }

    pub(crate) fn speech(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<AndroidRunnerSpeech> {
        let payload: AndroidRunnerSpeechStatePayload = Self::response(
            body,
            message_type::SPEECH_READ_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerSpeechStatePayload| &payload.runner_instance_id,
        )?;
        match (payload.state.as_str(), payload.wav_base64, payload.reason.as_deref()) {
            ("pending", None, None) => Ok(AndroidRunnerSpeech::Pending),
            ("done", Some(audio), None) => {
                let wav = STANDARD.decode(audio).map_err(|_| mismatch("speech.wavBase64"))?;
                if wav.is_empty() || wav.len() > Self::MAXIMUM_SPEECH_WAV_BYTES {
                    return Err(mismatch("speech.wavBase64"));
                }
                Ok(AndroidRunnerSpeech::Done(wav))
            }
            ("failed", None, Some(reason)) => {
                let failure = match reason {
                    "no_voice" => AndroidRunnerSpeechFailure::NoVoice,
                    "voice_unavailable" => AndroidRunnerSpeechFailure::VoiceUnavailable,
                    "language_unavailable" => AndroidRunnerSpeechFailure::LanguageUnavailable,
                    "speech_failed" => AndroidRunnerSpeechFailure::SpeechFailed,
                    "replaced" => AndroidRunnerSpeechFailure::Replaced,
                    _ => return Err(mismatch("speech.reason")),
                };
                Ok(AndroidRunnerSpeech::Failed(failure))
            }
            _ => Err(mismatch("speech.state")),
        }
    }

    pub(crate) fn microphone_state(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<AndroidRunnerMicrophoneState> {
        let payload: AndroidRunnerMicrophoneStatePayload = Self::response(
            body,
            message_type::MICROPHONE_STATE_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerMicrophoneStatePayload| &payload.runner_instance_id,
        )?;
        if payload.recordings < 0 || (!payload.active && payload.recording) {
            return Err(mismatch("microphone.state"));
        }
        Ok(AndroidRunnerMicrophoneState {
            active: payload.active,
            recording: payload.recording,
            recordings: payload.recordings,
        })
    }

    pub(crate) fn clipboard_tools_support(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
    ) -> RunnerResult<AndroidRunnerClipboardToolsSupport> {
        let payload: AndroidRunnerClipboardSupportPayload = Self::response(
            body,
            message_type::CLIPBOARD_SUPPORT_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerClipboardSupportPayload| &payload.runner_instance_id,
        )?;
        Ok(AndroidRunnerClipboardToolsSupport { read: payload.read, write: payload.write })
    }

    pub(crate) fn clipboard_read_text(body: &[u8], request_id: &str, runner_instance_id: &str) -> RunnerResult<String> {
        let payload: AndroidRunnerClipboardReadPayload = Self::response(
            body,
            message_type::CLIPBOARD_READ_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_TOOL_FRAME_SIZE,
            |payload: &AndroidRunnerClipboardReadPayload| &payload.runner_instance_id,
        )?;
        decode_clipboard_text(&payload.text_base64)
    }

    pub(crate) fn clipboard_write_byte_count(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_byte_count: usize,
    ) -> RunnerResult<usize> {
        let payload: AndroidRunnerClipboardWriteResultPayload = Self::response(
            body,
            message_type::CLIPBOARD_WRITE_RESULT,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerClipboardWriteResultPayload| &payload.runner_instance_id,
        )?;
        if expected_byte_count > Self::MAXIMUM_CLIPBOARD_UTF8_BYTES
            || usize::try_from(payload.byte_count) != Ok(expected_byte_count)
        {
            return Err(mismatch("clipboard.byteCount"));
        }
        Ok(expected_byte_count)
    }

    pub(crate) fn action_result(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_request: &PlatformInputActionRequest,
    ) -> RunnerResult<PlatformActionResult> {
        let payload: AndroidRunnerActionPerformedPayload = Self::response(
            body,
            message_type::ACTION_PERFORMED,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerActionPerformedPayload| &payload.runner_instance_id,
        )?;
        let summary = PlatformActionSummary::new(&expected_request.action);
        if payload.action_id != expected_request.action_id
            || payload.scope != summary.scope.as_str()
            || payload.kind != summary.kind.as_str()
        {
            return Err(mismatch("action.response"));
        }
        let resolution = payload.resolution.map(action_resolution).transpose()?;
        validate_action_resolution(resolution.as_ref(), &summary)?;
        Ok(PlatformActionResult {
            resolution,
            resolution_nanoseconds: payload.resolution_nanoseconds,
            dispatch_nanoseconds: payload.dispatch_nanoseconds,
            touches: payload
                .touches
                .unwrap_or_default()
                .into_iter()
                .map(performed_touch)
                .collect::<RunnerResult<_>>()?,
        })
    }

    pub(crate) fn validate_interactive_pointer_result(
        body: &[u8],
        request_id: &str,
        runner_instance_id: &str,
        expected_event: &InteractivePointerEvent,
    ) -> RunnerResult<()> {
        let payload: AndroidRunnerPointerPerformedPayload = Self::response(
            body,
            message_type::POINTER_PERFORMED,
            request_id,
            runner_instance_id,
            Self::MAXIMUM_CONTROL_FRAME_SIZE,
            |payload: &AndroidRunnerPointerPerformedPayload| &payload.runner_instance_id,
        )?;
        if payload.gesture_id != expected_event.gesture_id
            || payload.sequence != expected_event.sequence
            || payload.phase != expected_event.phase().as_str()
        {
            return Err(mismatch("pointer.response"));
        }
        Ok(())
    }
}

/// A touch the Runner reports, checked like every other field it sends: a known kind, one to three
/// points inside the screen.
fn performed_touch(payload: AndroidRunnerPerformedTouchPayload) -> RunnerResult<PerformedTouch> {
    let kind = match payload.kind.as_str() {
        "tap" => ScreenTouchKind::Tap,
        "doubleTap" => ScreenTouchKind::DoubleTap,
        "longPress" => ScreenTouchKind::LongPress,
        "swipe" => ScreenTouchKind::Swipe,
        "drag" => ScreenTouchKind::Drag,
        _ => return Err(mismatch("action.touches")),
    };
    let inside = |value: f64| (0.0..=1.0).contains(&value);
    if !(1..=3).contains(&payload.points.len()) || !payload.points.iter().all(|p| inside(p.x) && inside(p.y)) {
        return Err(mismatch("action.touches"));
    }
    Ok(PerformedTouch {
        kind,
        points: payload.points.iter().map(|p| PerformedTouchPoint { x: p.x, y: p.y, ms: p.ms }).collect(),
        duration_milliseconds: payload.duration_milliseconds,
        start_milliseconds: payload.start_milliseconds,
    })
}

fn geometry(payload: &AndroidRunnerScreenGeometryPayload) -> RunnerResult<ScreenGeometry> {
    let viewport = rect(&payload.viewport_in_screen_points)?;
    let pixel_size = payload
        .pixel_size
        .as_ref()
        .map(|size| ScreenPixelSize::new(size.width, size.height))
        .transpose()
        .map_err(|_| mismatch("geometry.pixelSize"))?;
    let declared: ScreenOrientation =
        wire_enum(&payload.orientation).ok_or_else(|| mismatch("geometry.orientation"))?;
    let physical = payload
        .device_physical_orientation
        .as_deref()
        .map(|raw| {
            wire_enum::<DevicePhysicalOrientation>(raw).ok_or_else(|| mismatch("geometry.devicePhysicalOrientation"))
        })
        .transpose()?;
    let display = match payload.surface_rotation {
        Some(surface_rotation) => {
            let pixel_size = pixel_size.ok_or_else(|| mismatch("geometry.pixelSize"))?;
            Some(
                single_display::display(pixel_size, surface_rotation, None)
                    .map_err(|_| mismatch("geometry.surfaceRotation"))?,
            )
        }
        None => None,
    };
    let corner_radii = payload
        .corner_radii
        .as_ref()
        .map(|raw| ScreenCornerRadii::new(raw.top_left, raw.top_right, raw.bottom_right, raw.bottom_left))
        .transpose()
        .map_err(|_| mismatch("geometry.cornerRadii"))?;
    let geometry = ScreenGeometry::new(viewport, pixel_size, payload.scale, physical, display, corner_radii)
        .map_err(|_| mismatch("geometry"))?;
    if geometry.orientation != declared {
        return Err(mismatch("geometry.orientation"));
    }
    Ok(geometry)
}

fn rect(payload: &AndroidRunnerScreenRectPayload) -> RunnerResult<ScreenRect> {
    ScreenRect::new(payload.x, payload.y, payload.width, payload.height).map_err(|_| mismatch("geometry.rect"))
}

fn element_target(payload: &AndroidRunnerElementTargetPayload) -> RunnerResult<ElementTarget> {
    let role = payload
        .role
        .as_deref()
        .map(|raw| wire_enum::<PerceptionRole>(raw).ok_or_else(|| mismatch("action.target.role")))
        .transpose()?;
    ElementTarget::new(ElementTargetSelectors {
        stable_id: None,
        accessibility_identifier: payload.accessibility_identifier.clone(),
        label: payload.label.clone(),
        title: payload.title.clone(),
        text: payload.text.clone(),
        role,
        ordinal: payload.ordinal,
    })
    .map_err(|_| mismatch("action.target"))
}

fn normalized_point(payload: &AndroidRunnerNormalizedPointPayload) -> RunnerResult<NormalizedPoint> {
    NormalizedPoint::new(payload.x, payload.y).map_err(|_| mismatch("action.point"))
}

fn action_resolution(payload: AndroidRunnerActionResolutionPayload) -> RunnerResult<InputResolution> {
    let method: InputResolutionMethod =
        wire_enum(&payload.method).ok_or_else(|| mismatch("action.resolution.method"))?;
    let mut resolution = InputResolution::new(method);
    resolution.target = payload.target.as_ref().map(element_target).transpose()?;
    resolution.point = payload.point.as_ref().map(normalized_point).transpose()?;
    resolution.end_point = payload.end_point.as_ref().map(normalized_point).transpose()?;
    resolution.frame_in_screen_points = payload.frame_in_screen_points.as_ref().map(rect).transpose()?;
    resolution.geometry = payload.geometry.as_ref().map(geometry).transpose()?;
    Ok(resolution)
}

fn validate_action_resolution(
    resolution: Option<&InputResolution>,
    summary: &PlatformActionSummary,
) -> RunnerResult<()> {
    use InputActionKind as Kind;
    let failed = || mismatch("action.resolution");
    match (summary.scope, summary.kind) {
        (InputScope::Physical, kind @ (Kind::Tap | Kind::DoubleTap | Kind::LongPress | Kind::Swipe | Kind::Drag)) => {
            let resolution = resolution.ok_or_else(failed)?;
            let end_point = if matches!(kind, Kind::Swipe | Kind::Drag) { summary.end_point } else { None };
            let valid = resolution.method == InputResolutionMethod::ExplicitPoint
                && resolution.point == summary.point
                && resolution.end_point == end_point
                && resolution.geometry.is_some()
                && resolution.target.is_none()
                && resolution.frame_in_screen_points.is_none();
            valid.then_some(()).ok_or_else(failed)
        }
        (InputScope::Physical, Kind::Type | Kind::PressKey | Kind::Home | Kind::Back | Kind::AppSwitcher) => {
            resolution.is_none().then_some(()).ok_or_else(failed)
        }
        (InputScope::Element, Kind::Tap | Kind::DoubleTap | Kind::LongPress | Kind::Type | Kind::Fill) => {
            let expected =
                summary.target.as_ref().map(|target| element_target(&target_payload(target)?)).transpose()?;
            let resolution = resolution.ok_or_else(failed)?;
            let valid = resolution.method == InputResolutionMethod::NativeElement
                && resolution.target == expected
                && resolution.frame_in_screen_points.is_some()
                && resolution.point.is_none()
                && resolution.end_point.is_none()
                && resolution.geometry.is_none();
            valid.then_some(()).ok_or_else(failed)
        }
        _ => Err(mismatch("action.kind")),
    }
}

fn validate_perception_text(
    value: &str,
    field: &'static str,
    requires_content: bool,
    maximum_bytes: usize,
) -> RunnerResult<()> {
    if value.len() > maximum_bytes || (requires_content && value.trim().is_empty()) {
        return Err(mismatch(field));
    }
    Ok(())
}

fn perception_node(
    payload: AndroidRunnerPerceptionNodePayload,
    expected_index: usize,
) -> RunnerResult<PlatformPerceptionNode> {
    let index = usize::try_from(payload.index).ok().filter(|&index| index == expected_index);
    let index = index.ok_or_else(|| mismatch("perception.index"))?;
    let parent_index = match payload.parent_index {
        None if expected_index == 0 => None,
        Some(parent) if expected_index > 0 => Some(
            usize::try_from(parent)
                .ok()
                .filter(|&parent| parent < expected_index)
                .ok_or_else(|| mismatch("perception.parentIndex"))?,
        ),
        _ => return Err(mismatch("perception.parentIndex")),
    };
    let role: PerceptionRole = wire_enum(&payload.role).ok_or_else(|| mismatch("perception.role"))?;
    validate_perception_text(
        &payload.platform_role,
        "perception.platformRole",
        true,
        perception_limits::MAXIMUM_PLATFORM_ROLE_BYTES,
    )?;
    for text in
        [&payload.accessibility_identifier, &payload.label, &payload.title, &payload.value, &payload.placeholder]
            .into_iter()
            .flatten()
    {
        validate_perception_text(text, "perception.text", false, perception_limits::MAXIMUM_TEXT_BYTES)?;
    }
    if payload.checked.is_some() && payload.checkable != Some(true) {
        return Err(mismatch("perception.checked"));
    }
    if (payload.can_scroll_forward.is_some() || payload.can_scroll_backward.is_some())
        && payload.scrollable != Some(true)
    {
        return Err(mismatch("perception.canScroll"));
    }
    if let Some(owner) = &payload.system_owner {
        if role != PerceptionRole::Window {
            return Err(mismatch("perception.systemOwner"));
        }
        validate_perception_text(
            owner,
            "perception.systemOwner",
            true,
            perception_limits::MAXIMUM_APPLICATION_ID_BYTES,
        )?;
    }
    let mut node = PlatformPerceptionNode::new(
        index,
        parent_index,
        role,
        payload.platform_role,
        rect(&payload.frame_in_screen_points)?,
        payload.enabled,
    );
    node.accessibility_identifier = payload.accessibility_identifier;
    node.label = payload.label;
    node.title = payload.title;
    node.value = payload.value;
    node.placeholder = payload.placeholder;
    node.focused = payload.focused;
    node.selected = payload.selected;
    node.heading = payload.heading;
    node.checkable = payload.checkable;
    node.checked = payload.checked;
    node.system_owner = payload.system_owner;
    node.scrollable = payload.scrollable;
    node.can_scroll_forward = payload.can_scroll_forward;
    node.can_scroll_backward = payload.can_scroll_backward;
    Ok(node.normalized())
}

fn validate_perception_preorder(nodes: &[AndroidRunnerPerceptionNodePayload]) -> RunnerResult<()> {
    let mut open_path: Vec<i64> = Vec::with_capacity(nodes.len());
    for (expected_index, node) in (0_i64..).zip(nodes) {
        if node.index != expected_index {
            return Err(mismatch("perception.index"));
        }
        if expected_index == 0 {
            if node.parent_index.is_some() {
                return Err(mismatch("perception.parentIndex"));
            }
            open_path.push(expected_index);
            continue;
        }
        let parent_depth = node
            .parent_index
            .filter(|&parent| parent >= 0 && parent < expected_index)
            .and_then(|parent| open_path.iter().rposition(|&open| open == parent))
            .ok_or_else(|| mismatch("perception.preorder"))?;
        open_path.truncate(parent_depth + 1);
        open_path.push(expected_index);
    }
    Ok(())
}

fn validate_truncation(truncated: bool, reason: Option<&str>) -> RunnerResult<()> {
    match (truncated, reason) {
        (true, Some(reason)) => {
            validate_perception_text(reason, "perception.truncationReason", true, perception_limits::MAXIMUM_TEXT_BYTES)
        }
        (false, None) => Ok(()),
        _ => Err(mismatch("perception.truncationReason")),
    }
}

/// Bounds all guest-controlled descriptive text together, after each individual field has its own
/// limit, so a valid-looking 10k-node tree cannot consume unbounded memory through many small fields.
fn validate_perception_aggregate_text_bytes(
    nodes: &[AndroidRunnerPerceptionNodePayload],
    truncation_reason: Option<&str>,
) -> RunnerResult<()> {
    let texts = truncation_reason.into_iter().chain(nodes.iter().flat_map(|node| {
        [
            Some(node.platform_role.as_str()),
            node.accessibility_identifier.as_deref(),
            node.label.as_deref(),
            node.title.as_deref(),
            node.value.as_deref(),
            node.placeholder.as_deref(),
        ]
        .into_iter()
        .flatten()
    }));
    let mut remaining = AndroidRunnerPrivateProtocol::MAXIMUM_PERCEPTION_AGGREGATE_TEXT_BYTES;
    for text in texts {
        remaining = remaining.checked_sub(text.len()).ok_or_else(|| mismatch("perception.aggregateTextBytes"))?;
    }
    Ok(())
}

fn validate_accessibility_preorder(
    nodes: &[AndroidRunnerAccessibilityNodePayload],
    maximum_depth: i64,
) -> RunnerResult<()> {
    let failed = || mismatch("accessibility.preorder");
    let mut ancestor_at_depth: Vec<i64> = Vec::new();
    for (expected_index, node) in (0_i64..).zip(nodes) {
        if node.index != expected_index || node.depth < 0 || node.depth > maximum_depth {
            return Err(failed());
        }
        let depth = usize::try_from(node.depth).map_err(|_| failed())?;
        if depth == 0 {
            if node.parent_index.is_some() {
                return Err(mismatch("accessibility.parentIndex"));
            }
            ancestor_at_depth = vec![node.index];
            continue;
        }
        if depth > ancestor_at_depth.len() || node.parent_index != Some(ancestor_at_depth[depth - 1]) {
            return Err(failed());
        }
        ancestor_at_depth.truncate(depth);
        ancestor_at_depth.push(node.index);
    }
    Ok(())
}

fn validate_accessibility_aggregate_text_bytes(nodes: &[AndroidRunnerAccessibilityNodePayload]) -> RunnerResult<()> {
    let mut remaining = AndroidRunnerPrivateProtocol::MAXIMUM_ACCESSIBILITY_AGGREGATE_TEXT_BYTES;
    for node in nodes {
        let fields = [
            &node.role,
            &node.subrole,
            &node.label,
            &node.identifier,
            &node.value,
            &node.help,
            &node.placeholder,
            &node.role_description,
            &node.class_name,
            &node.package_name,
        ];
        for text in fields.into_iter().flatten() {
            if text.len() > AndroidRunnerPrivateProtocol::MAXIMUM_ACCESSIBILITY_TEXT_BYTES_PER_FIELD {
                return Err(mismatch("accessibility.textBytes"));
            }
            remaining = remaining.checked_sub(text.len()).ok_or_else(|| mismatch("accessibility.textBytes"))?;
        }
    }
    Ok(())
}

fn accessibility_node(
    payload: AndroidRunnerAccessibilityNodePayload,
    expected_index: Option<usize>,
    maximum_node_count: i64,
    maximum_depth: i64,
) -> RunnerResult<AndroidRunnerAccessibilityNode> {
    let valid = payload.index >= 0
        && payload.index < maximum_node_count
        && expected_index.is_none_or(|expected| usize::try_from(payload.index) == Ok(expected))
        && payload.depth >= 0
        && payload.depth <= maximum_depth
        && payload.parent_index.is_none_or(|parent| parent >= 0 && parent < payload.index)
        && (payload.depth == 0) == payload.parent_index.is_none()
        && !(payload.secure && payload.value.is_some())
        && (payload.checked.is_none() || payload.checkable == Some(true));
    if !valid {
        return Err(mismatch("accessibility.node"));
    }
    Ok(AndroidRunnerAccessibilityNode {
        index: payload.index,
        parent_index: payload.parent_index,
        depth: payload.depth,
        role: payload.role,
        subrole: payload.subrole,
        label: payload.label,
        identifier: payload.identifier,
        value: payload.value,
        help: payload.help,
        placeholder: payload.placeholder,
        role_description: payload.role_description,
        frame_in_screen_points: payload.frame_in_screen_points.as_ref().map(rect).transpose()?,
        enabled: payload.enabled,
        focused: payload.focused,
        selected: payload.selected,
        traits_raw: payload.traits_raw,
        secure: payload.secure,
        heading: payload.heading,
        checkable: payload.checkable,
        checked: payload.checked,
        class_name: payload.class_name,
        package_name: payload.package_name,
    })
}

fn decode_clipboard_text(text_base64: &str) -> RunnerResult<String> {
    let failed = || mismatch("clipboard.textBase64");
    let maximum_base64_bytes = AndroidRunnerPrivateProtocol::MAXIMUM_CLIPBOARD_UTF8_BYTES.div_ceil(3) * 4;
    if text_base64.len() > maximum_base64_bytes {
        return Err(failed());
    }
    let data = STANDARD.decode(text_base64).map_err(|_| failed())?;
    if data.len() > AndroidRunnerPrivateProtocol::MAXIMUM_CLIPBOARD_UTF8_BYTES || STANDARD.encode(&data) != text_base64
    {
        return Err(failed());
    }
    String::from_utf8(data).map_err(|_| failed())
}
