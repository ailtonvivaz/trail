//! The simulated camera: the host's cameras, the source an app is fed and what the platform can do
//! with it.

use std::collections::HashSet;

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;

use crate::text::{is_control_scalar, trimmed};

pub mod camera_tool_limits {
    pub const MAXIMUM_IDENTIFIER_BYTES: usize = 255;
    pub const MAXIMUM_HOST_CAMERA_NAME_BYTES: usize = 512;
    pub const MAXIMUM_HOST_CAMERA_DEVICES: usize = 128;
    pub const MAXIMUM_PATH_BYTES: usize = 4096;
    pub const MAXIMUM_PREVIEW_WIDTH: i64 = 4096;
    pub const MAXIMUM_CODE_PAYLOAD_BYTES: usize = 4096;
    pub const MAXIMUM_DETECTED_CODES: usize = 64;
}

macro_rules! string_enum {
    ($(#[$meta:meta])* $name:ident { $($(#[$variant_meta:meta])* $variant:ident = $raw:literal,)+ }) => {
        $(#[$meta])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
        pub enum $name {
            $($(#[$variant_meta])* #[serde(rename = $raw)] $variant,)+
        }

        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant),+];

            pub fn as_str(self) -> &'static str {
                match self {
                    $(Self::$variant => $raw),+
                }
            }

            pub fn from_raw(raw: &str) -> Option<Self> {
                Self::ALL.iter().copied().find(|value| value.as_str() == raw)
            }
        }
    };
}

/// Not empty, no white space around it, bounded and free of control characters.
fn is_canonical(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty()
        && value == trimmed(value)
        && value.len() <= maximum_bytes
        && !value.chars().any(is_control_scalar)
}

string_enum! {
    /// Host-side Camera authorization. `notApplicable` is for a host whose cameras need no grant;
    /// the Android Emulator reads the Mac camera as a child of Trail, so it reports Trail's grant.
    HostCameraAuthorizationState {
        Authorized = "authorized",
        Denied = "denied",
        Restricted = "restricted",
        NotDetermined = "notDetermined",
        NotApplicable = "notApplicable",
    }
}

string_enum! {
    /// Provider-observed nature of a host Camera device. Providers must preserve virtual and Desk
    /// View devices in the catalog; presentation policy belongs to the consumer.
    HostCameraKind {
        BuiltIn = "builtIn",
        External = "external",
        Continuity = "continuity",
        DeskView = "deskView",
        Virtual = "virtual",
        Unknown = "unknown",
    }
}

/// One host Camera device. `id` is the provider's stable identifier and is suitable for
/// `CameraSource::webcam_id`; it is never a positional index synthesized by Trail.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "HostCameraDeviceSource", rename_all = "camelCase")]
#[non_exhaustive]
pub struct HostCameraDevice {
    pub id: String,
    pub name: String,
    pub kind: HostCameraKind,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selected: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_default: Option<bool>,
    pub diagnostics: Vec<SafeDiagnostic>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct HostCameraDeviceSource {
    id: String,
    name: String,
    kind: HostCameraKind,
    supported: bool,
    selected: Option<bool>,
    is_default: Option<bool>,
    diagnostics: Option<Vec<SafeDiagnostic>>,
}

impl TryFrom<HostCameraDeviceSource> for HostCameraDevice {
    type Error = TrailError;

    fn try_from(source: HostCameraDeviceSource) -> TrailResult<Self> {
        Self::new(
            source.id,
            source.name,
            source.kind,
            source.supported,
            source.selected,
            source.is_default,
            source.diagnostics.unwrap_or_default(),
        )
    }
}

impl HostCameraDevice {
    pub fn new(
        id: impl Into<String>,
        name: impl Into<String>,
        kind: HostCameraKind,
        supported: bool,
        selected: Option<bool>,
        is_default: Option<bool>,
        diagnostics: Vec<SafeDiagnostic>,
    ) -> TrailResult<Self> {
        let (id, name) = (id.into(), name.into());
        let invalid = |field: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, "Host Camera device metadata is invalid.")
                .detail("field", field)
        };
        if !is_canonical(&id, camera_tool_limits::MAXIMUM_IDENTIFIER_BYTES) {
            return Err(invalid("id"));
        }
        if !is_canonical(&name, camera_tool_limits::MAXIMUM_HOST_CAMERA_NAME_BYTES) {
            return Err(invalid("name"));
        }
        Ok(Self { id, name, kind, supported, selected, is_default, diagnostics })
    }
}

/// Side-effect-free host Camera discovery result. Authorization is catalog-wide because TCC is
/// granted to the responsible host process, not independently to each capture device.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "HostCameraCatalogSource")]
#[non_exhaustive]
pub struct HostCameraCatalog {
    pub authorization: HostCameraAuthorizationState,
    pub devices: Vec<HostCameraDevice>,
    pub diagnostics: Vec<SafeDiagnostic>,
}

#[derive(Deserialize)]
struct HostCameraCatalogSource {
    authorization: HostCameraAuthorizationState,
    devices: Vec<HostCameraDevice>,
    diagnostics: Option<Vec<SafeDiagnostic>>,
}

impl TryFrom<HostCameraCatalogSource> for HostCameraCatalog {
    type Error = TrailError;

    fn try_from(source: HostCameraCatalogSource) -> TrailResult<Self> {
        Self::new(source.authorization, source.devices, source.diagnostics.unwrap_or_default())
    }
}

impl HostCameraCatalog {
    pub fn new(
        authorization: HostCameraAuthorizationState,
        devices: Vec<HostCameraDevice>,
        diagnostics: Vec<SafeDiagnostic>,
    ) -> TrailResult<Self> {
        let mut identifiers = HashSet::new();
        if devices.len() > camera_tool_limits::MAXIMUM_HOST_CAMERA_DEVICES
            || !devices.iter().all(|device| identifiers.insert(&device.id))
            || devices.iter().filter(|d| d.selected == Some(true)).count() > 1
            || devices.iter().filter(|d| d.is_default == Some(true)).count() > 1
        {
            return Err(TrailError::new(TrailErrorCode::ProtocolMismatch, "Host Camera catalog is invalid.")
                .detail("field", "devices"));
        }
        Ok(Self { authorization, devices, diagnostics })
    }
}

string_enum! {
    CameraPreviewFormat {
        Png = "png",
        Jpeg = "jpeg",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "PreviewRequestSource", rename_all = "camelCase")]
#[non_exhaustive]
pub struct CameraPreviewRequest {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub max_width: Option<i64>,
    pub format: CameraPreviewFormat,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct PreviewRequestSource {
    max_width: Option<i64>,
    format: Option<CameraPreviewFormat>,
}

impl TryFrom<PreviewRequestSource> for CameraPreviewRequest {
    type Error = TrailError;

    fn try_from(source: PreviewRequestSource) -> TrailResult<Self> {
        Self::new(source.max_width, source.format.unwrap_or(CameraPreviewFormat::Png))
    }
}

impl CameraPreviewRequest {
    pub fn new(max_width: Option<i64>, format: CameraPreviewFormat) -> TrailResult<Self> {
        if max_width.is_some_and(|width| !(1..=camera_tool_limits::MAXIMUM_PREVIEW_WIDTH).contains(&width)) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Camera preview width is invalid.")
                .detail("field", "maxWidth"));
        }
        Ok(Self { max_width, format })
    }
}

string_enum! {
    CameraPreviewOrigin {
        DeviceFrame = "device-frame",
        InjectedSource = "injected-source",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraFrameRect {
    pub x: i64,
    pub y: i64,
    pub width: i64,
    pub height: i64,
}

string_enum! {
    CameraFrameGeometrySource {
        TrailCanonical = "trail-canonical",
        PlatformDictated = "platform-dictated",
    }
}

/// Geometry of the fixed Camera sensor presented to the guest app. `safe_area` is the portion that
/// survives when the app fills its screen while preserving the simulated screen aspect.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraFrameGeometry {
    pub width: i64,
    pub height: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub safe_area: Option<CameraFrameRect>,
    pub source: CameraFrameGeometrySource,
}

/// Honest coverage of one app-facing Camera API surface.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraSurfaceCoverage {
    pub id: String,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

fn base64_out<S: Serializer>(data: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&STANDARD.encode(data))
}

fn base64_in<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
    let text = String::deserialize(deserializer)?;
    STANDARD.decode(text).map_err(serde::de::Error::custom)
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraPreviewFrame {
    pub format: CameraPreviewFormat,
    #[serde(serialize_with = "base64_out", deserialize_with = "base64_in")]
    pub data: Vec<u8>,
    pub width: i64,
    pub height: i64,
    pub origin: CameraPreviewOrigin,
    pub safe_area: CameraFrameRect,
}

string_enum! {
    CameraCodeSymbology {
        Qr = "qr",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "FrameCodeSource")]
#[non_exhaustive]
pub struct CameraFrameCode {
    pub payload: String,
    pub symbology: CameraCodeSymbology,
}

#[derive(Deserialize)]
struct FrameCodeSource {
    payload: String,
    symbology: CameraCodeSymbology,
}

impl TryFrom<FrameCodeSource> for CameraFrameCode {
    type Error = TrailError;

    fn try_from(source: FrameCodeSource) -> TrailResult<Self> {
        Self::new(source.payload, source.symbology)
    }
}

impl CameraFrameCode {
    pub fn new(payload: impl Into<String>, symbology: CameraCodeSymbology) -> TrailResult<Self> {
        let payload = payload.into();
        if payload.is_empty() || payload.len() > camera_tool_limits::MAXIMUM_CODE_PAYLOAD_BYTES {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Camera code payload is invalid.")
                .detail("field", "payload"));
        }
        Ok(Self { payload, symbology })
    }
}

string_enum! {
    CameraSourceKind {
        Image = "image",
        Video = "video",
        Webcam = "webcam",
        Pattern = "pattern",
        Blue = "blue",
        Red = "red",
    }
}

string_enum! {
    CameraSourceFit {
        Contain = "contain",
        Cover = "cover",
    }
}

/// One validated source requested by a Camera consumer.
///
/// Image and video sources carry a host path. Webcam sources may select a stable AVFoundation
/// device identifier, or leave it `None` to let the native provider choose its default camera.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "CameraSourceSource")]
#[non_exhaustive]
pub struct CameraSource {
    pub kind: CameraSourceKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(rename = "webcamId", skip_serializing_if = "Option::is_none")]
    pub webcam_id: Option<String>,
    pub fit: CameraSourceFit,
    /// Whether the picture is flipped horizontally, like a selfie camera. Absent means the kind's
    /// default: on for a webcam, off for an image and a video.
    pub mirror: bool,
}

#[derive(Deserialize)]
struct CameraSourceSource {
    kind: CameraSourceKind,
    path: Option<String>,
    #[serde(rename = "webcamId")]
    webcam_id: Option<String>,
    fit: Option<CameraSourceFit>,
    mirror: Option<bool>,
}

impl TryFrom<CameraSourceSource> for CameraSource {
    type Error = TrailError;

    fn try_from(source: CameraSourceSource) -> TrailResult<Self> {
        Self::new(
            source.kind,
            source.path,
            source.webcam_id,
            source.fit.unwrap_or(CameraSourceFit::Contain),
            source.mirror,
        )
    }
}

impl CameraSource {
    pub fn default_mirror(kind: CameraSourceKind) -> bool {
        kind == CameraSourceKind::Webcam
    }

    pub fn new(
        kind: CameraSourceKind,
        path: Option<String>,
        webcam_id: Option<String>,
        fit: CameraSourceFit,
        mirror: Option<bool>,
    ) -> TrailResult<Self> {
        let invalid = |field: &str| {
            TrailError::new(TrailErrorCode::InvalidArgument, "Camera source is invalid.").detail("field", field)
        };
        let bounded =
            |value: &Option<String>, maximum| value.as_deref().is_some_and(|value| is_canonical(value, maximum));
        match kind {
            CameraSourceKind::Image | CameraSourceKind::Video => {
                if !bounded(&path, camera_tool_limits::MAXIMUM_PATH_BYTES) {
                    return Err(invalid("path"));
                }
                if webcam_id.is_some() {
                    return Err(invalid("webcamId"));
                }
            }
            CameraSourceKind::Webcam => {
                if path.is_some() {
                    return Err(invalid("path"));
                }
                if webcam_id.is_some() && !bounded(&webcam_id, camera_tool_limits::MAXIMUM_IDENTIFIER_BYTES) {
                    return Err(invalid("webcamId"));
                }
            }
            CameraSourceKind::Pattern | CameraSourceKind::Blue | CameraSourceKind::Red => {
                if path.is_some() || webcam_id.is_some() || fit != CameraSourceFit::Contain || mirror == Some(true) {
                    return Err(invalid("source"));
                }
            }
        }
        Ok(Self { kind, path, webcam_id, fit, mirror: mirror.unwrap_or_else(|| Self::default_mirror(kind)) })
    }
}

/// App-scoped Camera selection. The guest hook is fail-closed and therefore never accepts a
/// wildcard bundle allowlist; callers must identify the app whose AVFoundation surface is driven.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "SelectionSource")]
#[non_exhaustive]
pub struct CameraSourceSelection {
    pub source: CameraSource,
    /// Test content is only sent with the selection. Runtime snapshots report presence alone.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub qr: Option<String>,
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

#[derive(Deserialize)]
struct SelectionSource {
    source: CameraSource,
    qr: Option<String>,
    #[serde(rename = "applicationId")]
    application_id: String,
}

impl TryFrom<SelectionSource> for CameraSourceSelection {
    type Error = TrailError;

    fn try_from(source: SelectionSource) -> TrailResult<Self> {
        Self::new(source.source, source.application_id)?.with_qr(source.qr)
    }
}

impl CameraSourceSelection {
    pub fn new(source: CameraSource, application_id: impl Into<String>) -> TrailResult<Self> {
        let application_id = application_id.into();
        if !is_canonical(&application_id, camera_tool_limits::MAXIMUM_IDENTIFIER_BYTES) {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Camera application ID is invalid.")
                .detail("field", "applicationId"));
        }
        Ok(Self { source, application_id, qr: None })
    }

    pub fn with_qr(mut self, payload: Option<String>) -> TrailResult<Self> {
        if let Some(text) = &payload {
            if !matches!(self.source.kind, CameraSourceKind::Blue | CameraSourceKind::Red)
                || text.is_empty()
                || text.len() > 256
                || text.contains('\0')
            {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "Use 1 to 256 UTF-8 bytes of QR text with a blue or red camera source.",
                )
                .detail("field", "qr"));
            }
        }
        self.qr = payload;
        Ok(self)
    }
}

string_enum! {
    CameraRuntimeState {
        Off = "off",
        Pending = "pending",
        Active = "active",
        Failed = "failed",
    }
}

string_enum! {
    /// Whether the target app currently holds the replaced camera open (demand-driven capture on
    /// iOS Simulator). Absent when the platform does not observe app capture sessions (e.g.
    /// Android).
    CameraAppCaptureState {
        Waiting = "waiting",
        Streaming = "streaming",
        Closed = "closed",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraRuntimeSnapshot {
    pub state: CameraRuntimeState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub has_qr_code: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_state: Option<CameraAppCaptureState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_source: Option<CameraSource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_source: Option<CameraSource>,
    #[serde(rename = "applicationID", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "processID", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

impl CameraRuntimeSnapshot {
    /// A snapshot that reports only its state.
    pub fn new(state: CameraRuntimeState) -> Self {
        Self {
            state,
            has_qr_code: None,
            capture_state: None,
            active_source: None,
            pending_source: None,
            application_id: None,
            process_id: None,
            diagnostic: None,
        }
    }
}

string_enum! {
    /// Describes who may authorize a cold boot. Providers never reboot a device implicitly.
    CameraColdBootPolicy {
        Unsupported = "unsupported",
        UserApprovalRequired = "user-approval-required",
    }
}

string_enum! {
    CameraApplyTiming {
        Immediate = "immediate",
        NextCameraOpen = "next-camera-open",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(from = "DescriptionSource", rename_all = "camelCase")]
pub struct CameraCapabilityDescription {
    pub supported_sources: Vec<CameraSourceKind>,
    pub requires_cold_boot: Vec<CameraSourceKind>,
    /// The supported sources whose `fit` changes what the app sees. A source outside it is shaped
    /// by the platform (the Android Emulator crops a webcam itself) and reports the fit it gets.
    pub fit_sources: Vec<CameraSourceKind>,
    /// The supported sources whose `mirror` changes what the app sees. A source outside it is not
    /// mirrored by the platform (the Android Emulator cannot flip its webcam) and reports
    /// `mirror` false.
    pub mirror_sources: Vec<CameraSourceKind>,
    pub cold_boot_policy: CameraColdBootPolicy,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cold_boot_hint: Option<String>,
    pub applies_on: CameraApplyTiming,
    pub surfaces: Vec<CameraSurfaceCoverage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub preview_origin: Option<CameraPreviewOrigin>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<CameraFrameGeometry>,
    pub runtime: CameraRuntimeSnapshot,
    pub warnings: Vec<SafeDiagnostic>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct DescriptionSource {
    supported_sources: Vec<CameraSourceKind>,
    requires_cold_boot: Vec<CameraSourceKind>,
    /// Absent: every supported source takes the fit.
    fit_sources: Option<Vec<CameraSourceKind>>,
    /// Absent: every supported source takes the mirror.
    mirror_sources: Option<Vec<CameraSourceKind>>,
    cold_boot_policy: CameraColdBootPolicy,
    cold_boot_hint: Option<String>,
    applies_on: CameraApplyTiming,
    surfaces: Vec<CameraSurfaceCoverage>,
    preview_origin: Option<CameraPreviewOrigin>,
    frame: Option<CameraFrameGeometry>,
    runtime: CameraRuntimeSnapshot,
    warnings: Vec<SafeDiagnostic>,
}

impl From<DescriptionSource> for CameraCapabilityDescription {
    fn from(source: DescriptionSource) -> Self {
        let supported = source.supported_sources;
        Self {
            fit_sources: source.fit_sources.unwrap_or_else(|| supported.clone()),
            mirror_sources: source.mirror_sources.unwrap_or_else(|| supported.clone()),
            supported_sources: supported,
            requires_cold_boot: source.requires_cold_boot,
            cold_boot_policy: source.cold_boot_policy,
            cold_boot_hint: source.cold_boot_hint,
            applies_on: source.applies_on,
            surfaces: source.surfaces,
            preview_origin: source.preview_origin,
            frame: source.frame,
            runtime: source.runtime,
            warnings: source.warnings,
        }
    }
}

impl CameraCapabilityDescription {
    /// A description with no cold boot, applying at once, in which every supported source takes
    /// the fit and the mirror.
    pub fn new(supported_sources: Vec<CameraSourceKind>, runtime: CameraRuntimeSnapshot) -> Self {
        Self {
            fit_sources: supported_sources.clone(),
            mirror_sources: supported_sources.clone(),
            supported_sources,
            requires_cold_boot: Vec::new(),
            cold_boot_policy: CameraColdBootPolicy::Unsupported,
            cold_boot_hint: None,
            applies_on: CameraApplyTiming::Immediate,
            surfaces: Vec::new(),
            preview_origin: None,
            frame: None,
            runtime,
            warnings: Vec::new(),
        }
    }
}

string_enum! {
    CameraMutationOperation {
        SetSource = "set_source",
        Clear = "clear",
        RestartRuntime = "restart_runtime",
        ReleaseRuntime = "release_runtime",
    }
}

string_enum! {
    CameraTransactionDisposition {
        Committed = "committed",
        Unchanged = "unchanged",
        RolledBack = "rolled_back",
        RollbackFailed = "rollback_failed",
    }
}

/// Complete transaction outcome. A provider reports both the primary failure and an independent
/// rollback failure, so callers never mistake partially restored state for a successful rollback.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraTransactionReport {
    pub operation: CameraMutationOperation,
    pub disposition: CameraTransactionDisposition,
    pub previous: CameraRuntimeSnapshot,
    pub current: CameraRuntimeSnapshot,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failure: Option<SafeDiagnostic>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rollback_failure: Option<SafeDiagnostic>,
}

impl CameraTransactionReport {
    pub fn committed(&self) -> bool {
        matches!(self.disposition, CameraTransactionDisposition::Committed | CameraTransactionDisposition::Unchanged)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CameraMutationPayload {
    pub report: CameraTransactionReport,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CameraRuntimeHealthPayload {
    pub healthy: bool,
    pub runtime: CameraRuntimeSnapshot,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CameraActivationConfirmationPayload {
    pub confirmed: bool,
    pub runtime: CameraRuntimeSnapshot,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CameraPreviewPayload {
    pub frame: Option<CameraPreviewFrame>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct CameraCodesPayload {
    pub codes: Option<Vec<CameraFrameCode>>,
}

impl CameraCodesPayload {
    pub fn new(codes: Option<Vec<CameraFrameCode>>) -> TrailResult<Self> {
        if codes.as_ref().map_or(0, Vec::len) > camera_tool_limits::MAXIMUM_DETECTED_CODES {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Camera code result exceeds its bound.")
                .detail("field", "codes"));
        }
        Ok(Self { codes })
    }
}

macro_rules! session_result {
    ($name:ident { $($(#[$field_meta:meta])* $field:ident: $type:ty),+ $(,)? }) => {
        #[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
        pub struct $name {
            #[serde(rename = "deviceId")]
            pub device_id: DeviceId,
            #[serde(rename = "sessionId")]
            pub session_id: String,
            pub generation: u64,
            $($(#[$field_meta])* pub $field: $type,)+
        }
    };
}

session_result!(CameraDescriptionResult { description: CameraCapabilityDescription });
session_result!(CameraMutationResult { report: CameraTransactionReport });
session_result!(CameraRuntimeHealthResult { healthy: bool, runtime: CameraRuntimeSnapshot });
session_result!(CameraActivationConfirmationResult { confirmed: bool, runtime: CameraRuntimeSnapshot });
session_result!(CameraPreviewResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    frame: Option<CameraPreviewFrame>,
});
session_result!(CameraCodesResult {
    #[serde(skip_serializing_if = "Option::is_none")]
    codes: Option<Vec<CameraFrameCode>>,
});
