//! The plain values that travel. The host rebuilds Runtime types from them, so a malformed guest
//! response cannot bypass an invariant.

use serde::{Deserialize, Serialize};

use super::{AndroidRunnerProtocolVersion, AndroidRunnerScreenReaderEntry, AndroidRunnerScreenReaderFocus};

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerEnvelope<Payload> {
    pub(crate) version: AndroidRunnerProtocolVersion,
    #[serde(rename = "type")]
    pub(crate) kind: String,
    #[serde(rename = "requestID", skip_serializing_if = "Option::is_none")]
    pub(crate) request_id: Option<String>,
    pub(crate) payload: Payload,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerHandshakeClaims {
    pub(crate) product: String,
    pub(crate) platform: String,
    #[serde(rename = "protocolVersion")]
    pub(crate) protocol_version: AndroidRunnerProtocolVersion,
    #[serde(rename = "buildIdentity")]
    pub(crate) build_identity: String,
    #[serde(rename = "artifactGeneration")]
    pub(crate) artifact_generation: String,
    #[serde(rename = "daemonBootID")]
    pub(crate) daemon_boot_id: String,
    #[serde(rename = "deviceID")]
    pub(crate) device_id: String,
    #[serde(rename = "bootIdentity")]
    pub(crate) boot_identity: String,
    #[serde(rename = "sessionID")]
    pub(crate) session_id: String,
    #[serde(rename = "generationOrdinal")]
    pub(crate) generation_ordinal: u64,
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) nonce: String,
    #[serde(rename = "runnerChallenge")]
    pub(crate) runner_challenge: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAcceptedPayload {
    pub(crate) proof: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerHandshakePayload {
    pub(crate) claims: AndroidRunnerHandshakeClaims,
    pub(crate) authentication: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerEmptyPayload {}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerInstancePayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenRectPayload {
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) width: f64,
    pub(crate) height: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenPixelSizePayload {
    pub(crate) width: i64,
    pub(crate) height: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenCornerRadiiPayload {
    #[serde(rename = "topLeft")]
    pub(crate) top_left: f64,
    #[serde(rename = "topRight")]
    pub(crate) top_right: f64,
    #[serde(rename = "bottomRight")]
    pub(crate) bottom_right: f64,
    #[serde(rename = "bottomLeft")]
    pub(crate) bottom_left: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenGeometryPayload {
    #[serde(rename = "viewportInScreenPoints")]
    pub(crate) viewport_in_screen_points: AndroidRunnerScreenRectPayload,
    #[serde(rename = "pixelSize", skip_serializing_if = "Option::is_none")]
    pub(crate) pixel_size: Option<AndroidRunnerScreenPixelSizePayload>,
    pub(crate) scale: f64,
    pub(crate) orientation: String,
    #[serde(rename = "devicePhysicalOrientation", skip_serializing_if = "Option::is_none")]
    pub(crate) device_physical_orientation: Option<String>,
    #[serde(rename = "surfaceRotation", skip_serializing_if = "Option::is_none")]
    pub(crate) surface_rotation: Option<i64>,
    #[serde(rename = "cornerRadii", skip_serializing_if = "Option::is_none")]
    pub(crate) corner_radii: Option<AndroidRunnerScreenCornerRadiiPayload>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) geometry: AndroidRunnerScreenGeometryPayload,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPerceptionRequestPayload {
    #[serde(rename = "applicationID")]
    pub(crate) application_id: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPerceptionNodePayload {
    pub(crate) index: i64,
    #[serde(rename = "parentIndex", skip_serializing_if = "Option::is_none")]
    pub(crate) parent_index: Option<i64>,
    pub(crate) role: String,
    #[serde(rename = "platformRole")]
    pub(crate) platform_role: String,
    #[serde(rename = "accessibilityIdentifier", skip_serializing_if = "Option::is_none")]
    pub(crate) accessibility_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) placeholder: Option<String>,
    #[serde(rename = "frameInScreenPoints")]
    pub(crate) frame_in_screen_points: AndroidRunnerScreenRectPayload,
    pub(crate) enabled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) focused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) selected: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) checkable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) checked: Option<bool>,
    #[serde(rename = "systemOwner", skip_serializing_if = "Option::is_none")]
    pub(crate) system_owner: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) scrollable: Option<bool>,
    #[serde(rename = "canScrollForward", skip_serializing_if = "Option::is_none")]
    pub(crate) can_scroll_forward: Option<bool>,
    #[serde(rename = "canScrollBackward", skip_serializing_if = "Option::is_none")]
    pub(crate) can_scroll_backward: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPerceptionSnapshotPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "applicationID")]
    pub(crate) application_id: String,
    pub(crate) geometry: AndroidRunnerScreenGeometryPayload,
    pub(crate) nodes: Vec<AndroidRunnerPerceptionNodePayload>,
    pub(crate) truncated: bool,
    #[serde(rename = "truncationReason", skip_serializing_if = "Option::is_none")]
    pub(crate) truncation_reason: Option<String>,
    #[serde(rename = "keyboardVisible")]
    pub(crate) keyboard_visible: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerFusedMockSetPayload {
    pub(crate) latitude: f64,
    pub(crate) longitude: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerFusedMockResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) active: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneSetPayload {
    #[serde(rename = "packageName")]
    pub(crate) package_name: String,
    #[serde(rename = "audioBytes")]
    pub(crate) audio_bytes: i64,
    #[serde(rename = "loop")]
    pub(crate) loop_audio: bool,
    pub(crate) live: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneStreamPayload {
    #[serde(rename = "audioBase64")]
    pub(crate) audio_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneAudioPayload {
    pub(crate) offset: i64,
    #[serde(rename = "audioBase64")]
    pub(crate) audio_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) active: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneAudioResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) accepted: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerSpeechStartPayload {
    pub(crate) text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) voice: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) language: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerSpeechStartedPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) id: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerSpeechReadPayload {
    pub(crate) id: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerSpeechStatePayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) state: String,
    #[serde(rename = "wavBase64", skip_serializing_if = "Option::is_none")]
    pub(crate) wav_base64: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerMicrophoneStatePayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) active: bool,
    pub(crate) recording: bool,
    pub(crate) recordings: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerRegionalLocalesPayload {
    pub(crate) languages: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerRegionalLocalesResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) languages: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerRegionalSupportedResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) languages: Vec<String>,
    #[serde(rename = "timeZones")]
    pub(crate) time_zones: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAccessibilityTreeRequestPayload {
    #[serde(rename = "maximumNodeCount")]
    pub(crate) maximum_node_count: i64,
    #[serde(rename = "maximumDepth")]
    pub(crate) maximum_depth: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAccessibilityHitTestRequestPayload {
    pub(crate) x: f64,
    pub(crate) y: f64,
    #[serde(rename = "maximumNodeCount")]
    pub(crate) maximum_node_count: i64,
    #[serde(rename = "maximumDepth")]
    pub(crate) maximum_depth: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAccessibilityNodePayload {
    pub(crate) index: i64,
    #[serde(rename = "parentIndex", skip_serializing_if = "Option::is_none")]
    pub(crate) parent_index: Option<i64>,
    pub(crate) depth: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) subrole: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) value: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) help: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) placeholder: Option<String>,
    #[serde(rename = "roleDescription", skip_serializing_if = "Option::is_none")]
    pub(crate) role_description: Option<String>,
    #[serde(rename = "frameInScreenPoints", skip_serializing_if = "Option::is_none")]
    pub(crate) frame_in_screen_points: Option<AndroidRunnerScreenRectPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) enabled: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) focused: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) selected: Option<bool>,
    #[serde(rename = "traitsRaw", skip_serializing_if = "Option::is_none")]
    pub(crate) traits_raw: Option<u64>,
    pub(crate) secure: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) heading: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) checkable: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) checked: Option<bool>,
    #[serde(rename = "className", skip_serializing_if = "Option::is_none")]
    pub(crate) class_name: Option<String>,
    #[serde(rename = "packageName", skip_serializing_if = "Option::is_none")]
    pub(crate) package_name: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAccessibilityTreePayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) geometry: AndroidRunnerScreenGeometryPayload,
    pub(crate) nodes: Vec<AndroidRunnerAccessibilityNodePayload>,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub(crate) application_id: Option<String>,
    #[serde(rename = "truncationReason", skip_serializing_if = "Option::is_none")]
    pub(crate) truncation_reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerAccessibilityHitTestPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) geometry: AndroidRunnerScreenGeometryPayload,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) node: Option<AndroidRunnerAccessibilityNodePayload>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerClipboardWritePayload {
    #[serde(rename = "textBase64")]
    pub(crate) text_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerClipboardSupportPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) read: bool,
    pub(crate) write: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerClipboardReadPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "textBase64")]
    pub(crate) text_base64: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerClipboardWriteResultPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "byteCount")]
    pub(crate) byte_count: i64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerJournalBatch {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "elapsedRealtimeMs")]
    pub(crate) elapsed_realtime_ms: i64,
    pub(crate) entries: Vec<AndroidRunnerScreenReaderEntry>,
    pub(crate) next: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) focus: Option<AndroidRunnerScreenReaderFocus>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenReaderEventsRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) since: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerScreenReaderFocusResult {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) focused: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerElementTargetPayload {
    #[serde(rename = "accessibilityIdentifier", skip_serializing_if = "Option::is_none")]
    pub(crate) accessibility_identifier: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) label: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) role: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) ordinal: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerNormalizedPointPayload {
    pub(crate) x: f64,
    pub(crate) y: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerActionRequestPayload {
    #[serde(rename = "actionID")]
    pub(crate) action_id: String,
    pub(crate) scope: String,
    pub(crate) kind: String,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub(crate) application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) target: Option<AndroidRunnerElementTargetPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) point: Option<AndroidRunnerNormalizedPointPayload>,
    #[serde(rename = "endPoint", skip_serializing_if = "Option::is_none")]
    pub(crate) end_point: Option<AndroidRunnerNormalizedPointPayload>,
    #[serde(rename = "durationMilliseconds", skip_serializing_if = "Option::is_none")]
    pub(crate) duration_milliseconds: Option<u64>,
    #[serde(rename = "holdDurationMilliseconds", skip_serializing_if = "Option::is_none")]
    pub(crate) hold_duration_milliseconds: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) text: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerActionResolutionPayload {
    pub(crate) method: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) target: Option<AndroidRunnerElementTargetPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) point: Option<AndroidRunnerNormalizedPointPayload>,
    #[serde(rename = "endPoint", skip_serializing_if = "Option::is_none")]
    pub(crate) end_point: Option<AndroidRunnerNormalizedPointPayload>,
    #[serde(rename = "frameInScreenPoints", skip_serializing_if = "Option::is_none")]
    pub(crate) frame_in_screen_points: Option<AndroidRunnerScreenRectPayload>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) geometry: Option<AndroidRunnerScreenGeometryPayload>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPerformedTouchPointPayload {
    pub(crate) x: f64,
    pub(crate) y: f64,
    pub(crate) ms: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPerformedTouchPayload {
    pub(crate) kind: String,
    pub(crate) points: Vec<AndroidRunnerPerformedTouchPointPayload>,
    #[serde(rename = "durationMilliseconds")]
    pub(crate) duration_milliseconds: u64,
    #[serde(rename = "startMilliseconds")]
    pub(crate) start_milliseconds: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerActionPerformedPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "actionID")]
    pub(crate) action_id: String,
    pub(crate) scope: String,
    pub(crate) kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) resolution: Option<AndroidRunnerActionResolutionPayload>,
    #[serde(rename = "resolutionNanoseconds")]
    pub(crate) resolution_nanoseconds: u64,
    #[serde(rename = "dispatchNanoseconds")]
    pub(crate) dispatch_nanoseconds: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) touches: Option<Vec<AndroidRunnerPerformedTouchPayload>>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPointerRequestPayload {
    #[serde(rename = "gestureID")]
    pub(crate) gesture_id: String,
    pub(crate) sequence: u64,
    pub(crate) phase: String,
    pub(crate) point: AndroidRunnerNormalizedPointPayload,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerPointerPerformedPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    #[serde(rename = "gestureID")]
    pub(crate) gesture_id: String,
    pub(crate) sequence: u64,
    pub(crate) phase: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub(crate) struct AndroidRunnerErrorPayload {
    #[serde(rename = "runnerInstanceID")]
    pub(crate) runner_instance_id: String,
    pub(crate) code: String,
    pub(crate) message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) retryable: Option<bool>,
}
