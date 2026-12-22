//! The host's cameras and the camera a simulated or emulated device shows its apps.

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD;
use serde::{Deserialize, Deserializer, Serialize, Serializer};

use trail_api as api;

use crate::basics::{safe_diagnostic, wire_metadata};
use crate::{
    ResponseMetadata, SafeDiagnostic, TrailClientError, TrailClientErrorCode, TrailClientKind,
    TrailErrorDetail,
};

crate::wire_enum! {
    HostCameraAuthorizationState {
        Authorized => "authorized",
        Denied => "denied",
        Restricted => "restricted",
        NotDetermined => "not-determined",
        NotApplicable => "not-applicable",
    }
}

crate::wire_enum! {
    HostCameraKind {
        BuiltIn => "built-in",
        External => "external",
        Continuity => "continuity",
        DeskView => "desk-view",
        Virtual => "virtual",
        Unknown => "unknown",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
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

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct HostCameraCatalog {
    pub authorization: HostCameraAuthorizationState,
    pub devices: Vec<HostCameraDevice>,
    pub diagnostics: Vec<SafeDiagnostic>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct HostCameraCatalogResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub catalog: HostCameraCatalog,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    CameraPreviewFormat {
        Png => "png",
        Jpeg => "jpeg",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "PreviewRequestSource")]
#[non_exhaustive]
pub struct CameraPreviewRequest {
    #[serde(rename = "maxWidth", skip_serializing_if = "Option::is_none")]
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
    type Error = TrailClientError;

    fn try_from(source: PreviewRequestSource) -> Result<Self, Self::Error> {
        Self::new(
            source.max_width,
            source.format.unwrap_or(CameraPreviewFormat::Png),
        )
    }
}

impl CameraPreviewRequest {
    pub fn new(
        max_width: Option<i64>,
        format: CameraPreviewFormat,
    ) -> Result<Self, TrailClientError> {
        if max_width.is_some_and(|width| !(1..=4096).contains(&width)) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Camera preview width is invalid.",
            )
            .with_details(vec![TrailErrorDetail::new("field", "maxWidth")]));
        }
        Ok(Self { max_width, format })
    }
}

crate::wire_enum! {
    CameraPreviewOrigin {
        DeviceFrame => "device-frame",
        InjectedSource => "injected-source",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraFrameRect {
    pub x: i64,
    pub y: i64,
    pub width: i64,
    pub height: i64,
}

crate::wire_enum! {
    CameraFrameGeometrySource {
        TrailCanonical => "trail-canonical",
        PlatformDictated => "platform-dictated",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraFrameGeometry {
    pub width: i64,
    pub height: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub safe_area: Option<CameraFrameRect>,
    pub source: CameraFrameGeometrySource,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraSurfaceCoverage {
    pub id: String,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraPreviewFrame {
    pub format: CameraPreviewFormat,
    /// The encoded picture; written as Base64.
    #[serde(serialize_with = "write_base64", deserialize_with = "read_base64")]
    pub data: Vec<u8>,
    pub width: i64,
    pub height: i64,
    pub origin: CameraPreviewOrigin,
    pub safe_area: CameraFrameRect,
}

fn write_base64<S: Serializer>(data: &[u8], serializer: S) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(&STANDARD.encode(data))
}

fn read_base64<'de, D: Deserializer<'de>>(deserializer: D) -> Result<Vec<u8>, D::Error> {
    let text = String::deserialize(deserializer)?;
    STANDARD.decode(text).map_err(serde::de::Error::custom)
}

crate::wire_enum! {
    CameraCodeSymbology {
        Qr => "qr",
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
    type Error = TrailClientError;

    fn try_from(source: FrameCodeSource) -> Result<Self, Self::Error> {
        Self::new(source.payload, source.symbology)
    }
}

impl CameraFrameCode {
    pub fn new(
        payload: impl Into<String>,
        symbology: CameraCodeSymbology,
    ) -> Result<Self, TrailClientError> {
        let payload = payload.into();
        if payload.is_empty() || payload.len() > 4096 {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned an invalid Camera code.",
            )
            .with_details(vec![TrailErrorDetail::new("field", "payload")]));
        }
        Ok(Self { payload, symbology })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraPreviewResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame: Option<CameraPreviewFrame>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraCodesResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codes: Option<Vec<CameraFrameCode>>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    CameraSourceKind {
        Image => "image",
        Video => "video",
        Webcam => "webcam",
    }
}

crate::wire_enum! {
    CameraSourceFit {
        Contain => "contain",
        Cover => "cover",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "SourceFields")]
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
struct SourceFields {
    kind: CameraSourceKind,
    path: Option<String>,
    #[serde(rename = "webcamId")]
    webcam_id: Option<String>,
    fit: Option<CameraSourceFit>,
    mirror: Option<bool>,
}

impl TryFrom<SourceFields> for CameraSource {
    type Error = TrailClientError;

    fn try_from(source: SourceFields) -> Result<Self, Self::Error> {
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
    ) -> Result<Self, TrailClientError> {
        let path = validate_optional(path, "path", 4096)?;
        let webcam_id = validate_optional(webcam_id, "webcamId", 255)?;
        match kind {
            CameraSourceKind::Image | CameraSourceKind::Video => {
                if path.is_none() || webcam_id.is_some() {
                    return Err(invalid_source("source"));
                }
            }
            CameraSourceKind::Webcam => {
                if path.is_some() {
                    return Err(invalid_source("path"));
                }
            }
        }
        Ok(Self {
            kind,
            path,
            webcam_id,
            fit,
            mirror: mirror.unwrap_or_else(|| Self::default_mirror(kind)),
        })
    }
}

/// Non-empty, within `maximum_bytes`, with no surrounding blanks and no control or format
/// characters.
fn is_canonical_text(value: &str, maximum_bytes: usize) -> bool {
    !value.is_empty()
        && value.len() <= maximum_bytes
        && value.trim_matches(|c: char| c.is_whitespace() || c == '\u{200B}') == value
        && !value.chars().any(is_control_or_format)
}

/// General categories `Cc` and `Cf`.
fn is_control_or_format(c: char) -> bool {
    c.is_control()
        || matches!(u32::from(c),
            0xAD | 0x600..=0x605 | 0x61C | 0x6DD | 0x70F | 0x890..=0x891 | 0x8E2 | 0x180E
            | 0x200B..=0x200F | 0x202A..=0x202E | 0x2060..=0x2064 | 0x2066..=0x206F | 0xFEFF
            | 0xFFF9..=0xFFFB | 0x110BD | 0x110CD | 0x13430..=0x1343F | 0x1BCA0..=0x1BCA3
            | 0x1D173..=0x1D17A | 0xE0001 | 0xE0020..=0xE007F)
}

fn validate_optional(
    value: Option<String>,
    field: &str,
    maximum_bytes: usize,
) -> Result<Option<String>, TrailClientError> {
    match value {
        Some(value) if !is_canonical_text(&value, maximum_bytes) => Err(invalid_source(field)),
        value => Ok(value),
    }
}

fn invalid_source(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::InvalidArgument,
        "Camera source is invalid.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(try_from = "SelectionSource")]
#[non_exhaustive]
pub struct CameraSourceSelection {
    pub source: CameraSource,
    #[serde(rename = "applicationId")]
    pub application_id: String,
}

#[derive(Deserialize)]
struct SelectionSource {
    source: CameraSource,
    #[serde(rename = "applicationId")]
    application_id: String,
}

impl TryFrom<SelectionSource> for CameraSourceSelection {
    type Error = TrailClientError;

    fn try_from(source: SelectionSource) -> Result<Self, Self::Error> {
        Self::new(source.source, source.application_id)
    }
}

impl CameraSourceSelection {
    pub fn new(
        source: CameraSource,
        application_id: impl Into<String>,
    ) -> Result<Self, TrailClientError> {
        let application_id = application_id.into();
        if !is_canonical_text(&application_id, 255) {
            return Err(TrailClientError::new(
                TrailClientErrorCode::InvalidArgument,
                "Camera application ID is invalid.",
            )
            .with_details(vec![TrailErrorDetail::new("field", "applicationId")]));
        }
        Ok(Self {
            source,
            application_id,
        })
    }
}

crate::wire_enum! {
    CameraRuntimeState {
        Off => "off",
        Pending => "pending",
        Active => "active",
        Failed => "failed",
    }
}

crate::wire_enum! {
    CameraAppCaptureState {
        Waiting => "waiting",
        Streaming => "streaming",
        Closed => "closed",
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CameraRuntimeSnapshot {
    pub state: CameraRuntimeState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capture_state: Option<CameraAppCaptureState>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active_source: Option<CameraSource>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_source: Option<CameraSource>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub diagnostic: Option<SafeDiagnostic>,
}

impl CameraRuntimeSnapshot {
    /// A snapshot in `state` with nothing else known.
    pub fn new(state: CameraRuntimeState) -> Self {
        Self {
            state,
            capture_state: None,
            active_source: None,
            pending_source: None,
            application_id: None,
            process_id: None,
            diagnostic: None,
        }
    }
}

crate::wire_enum! {
    CameraColdBootPolicy {
        Unsupported => "unsupported",
        UserApprovalRequired => "user-approval-required",
    }
}

crate::wire_enum! {
    CameraApplyTiming {
        Immediate => "immediate",
        NextCameraOpen => "next-camera-open",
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
    /// The supported sources whose `mirror` changes what the app sees. A source outside it is
    /// not mirrored by the platform (the Android Emulator cannot flip its webcam) and reports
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
    fit_sources: Option<Vec<CameraSourceKind>>,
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
        // Absent: every supported source takes the fit and the mirror.
        let fit_sources = source
            .fit_sources
            .unwrap_or_else(|| source.supported_sources.clone());
        let mirror_sources = source
            .mirror_sources
            .unwrap_or_else(|| source.supported_sources.clone());
        Self {
            supported_sources: source.supported_sources,
            requires_cold_boot: source.requires_cold_boot,
            fit_sources,
            mirror_sources,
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
    /// No cold boot, applied at once, every supported source taking the fit and the mirror.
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

crate::wire_enum! {
    CameraMutationOperation {
        SetSource => "set_source",
        Clear => "clear",
        RestartRuntime => "restart_runtime",
        ReleaseRuntime => "release_runtime",
    }
}

crate::wire_enum! {
    CameraTransactionDisposition {
        Committed => "committed",
        Unchanged => "unchanged",
        RolledBack => "rolled_back",
        RollbackFailed => "rollback_failed",
    }
}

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
        matches!(
            self.disposition,
            CameraTransactionDisposition::Committed | CameraTransactionDisposition::Unchanged
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraDescriptionResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub description: CameraCapabilityDescription,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraMutationResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub report: CameraTransactionReport,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraRuntimeHealthResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub healthy: bool,
    pub runtime: CameraRuntimeSnapshot,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CameraActivationConfirmationResult {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub confirmed: bool,
    pub runtime: CameraRuntimeSnapshot,
    pub metadata: ResponseMetadata,
}

fn invalid_camera(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid Camera wire data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn invalid_parity(field: &str) -> TrailClientError {
    TrailClientError::new(
        TrailClientErrorCode::ProtocolMismatch,
        "The daemon returned invalid Desktop parity data.",
    )
    .with_details(vec![TrailErrorDetail::new("field", field)])
}

fn client_kind(kind: TrailClientKind) -> api::ClientKind {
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

impl From<CameraSourceKind> for api::CameraSourceKind {
    fn from(kind: CameraSourceKind) -> Self {
        match kind {
            CameraSourceKind::Image => Self::Image,
            CameraSourceKind::Video => Self::Video,
            CameraSourceKind::Webcam => Self::Webcam,
        }
    }
}

impl From<CameraSourceFit> for api::CameraSourceFit {
    fn from(fit: CameraSourceFit) -> Self {
        match fit {
            CameraSourceFit::Contain => Self::Contain,
            CameraSourceFit::Cover => Self::Cover,
        }
    }
}

impl From<CameraPreviewFormat> for api::CameraPreviewFormat {
    fn from(format: CameraPreviewFormat) -> Self {
        match format {
            CameraPreviewFormat::Png => Self::Png,
            CameraPreviewFormat::Jpeg => Self::Jpeg,
        }
    }
}

impl From<&CameraSource> for api::CameraSource {
    fn from(source: &CameraSource) -> Self {
        Self {
            kind: source.kind.into(),
            path: source.path.clone(),
            webcam_id: source.webcam_id.clone(),
            fit: source.fit.into(),
            mirror: Some(source.mirror),
        }
    }
}

/// The body of the Camera routes that only name a device and who asks.
pub fn camera_device_request(
    device_id: &str,
    kind: TrailClientKind,
    client_instance_id: &str,
) -> api::CameraDeviceRequest {
    api::CameraDeviceRequest {
        device_id: device_id.to_owned(),
        client_kind: client_kind(kind),
        client_instance_id: client_instance_id.to_owned(),
    }
}

impl CameraSourceSelection {
    pub fn wire_request(
        &self,
        device_id: &str,
        kind: TrailClientKind,
        client_instance_id: &str,
    ) -> api::CameraSetSourceRequest {
        api::CameraSetSourceRequest {
            device_id: device_id.to_owned(),
            client_kind: client_kind(kind),
            client_instance_id: client_instance_id.to_owned(),
            application_id: self.application_id.clone(),
            source: (&self.source).into(),
        }
    }
}

impl CameraPreviewRequest {
    pub fn wire_request(
        &self,
        device_id: &str,
        kind: TrailClientKind,
        client_instance_id: &str,
    ) -> api::CameraPreviewRequest {
        api::CameraPreviewRequest {
            device_id: device_id.to_owned(),
            client_kind: client_kind(kind),
            client_instance_id: client_instance_id.to_owned(),
            max_width: self.max_width,
            format: self.format.into(),
        }
    }
}

/// The headers that describe a preview picture, as the response carried them; absent or
/// unreadable ones are `None`.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct CameraPreviewFrameHeaders<'a> {
    pub width: Option<i64>,
    pub height: Option<i64>,
    pub origin: Option<&'a str>,
    pub safe_area_x: Option<f64>,
    pub safe_area_y: Option<f64>,
    pub safe_area_width: Option<f64>,
    pub safe_area_height: Option<f64>,
}

/// The headers that say which device and Session a preview answer is about.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CameraPreviewProvenance {
    pub device_id: Option<String>,
    pub session_id: Option<String>,
    pub generation: Option<i64>,
    pub correlation_id: Option<String>,
}

/// The largest preview body a client collects.
pub const CAMERA_PREVIEW_MAXIMUM_BYTES: usize = 32 * 1024 * 1024;

/// A header number that names an integer exactly.
fn exact_integer(value: Option<f64>) -> Option<i64> {
    value
        .filter(|value| value.is_finite() && value.fract() == 0.0 && value.abs() < i64::MAX as f64)
        .map(|value| value as i64)
}

impl CameraPreviewFrame {
    pub fn from_response(
        format: CameraPreviewFormat,
        data: Vec<u8>,
        headers: CameraPreviewFrameHeaders<'_>,
    ) -> Result<Self, TrailClientError> {
        let invalid = || invalid_camera("camera.preview");
        if data.is_empty() {
            return Err(invalid());
        }
        let width = headers.width.filter(|width| (1..=4096).contains(width));
        let height = headers.height.filter(|height| (1..=4096).contains(height));
        let origin = headers.origin.and_then(CameraPreviewOrigin::from_raw);
        let x = exact_integer(headers.safe_area_x).filter(|x| *x >= 0);
        let y = exact_integer(headers.safe_area_y).filter(|y| *y >= 0);
        let area_width = exact_integer(headers.safe_area_width).filter(|width| *width >= 0);
        let area_height = exact_integer(headers.safe_area_height).filter(|height| *height >= 0);
        let (
            Some(width),
            Some(height),
            Some(origin),
            Some(x),
            Some(y),
            Some(area_width),
            Some(area_height),
        ) = (width, height, origin, x, y, area_width, area_height)
        else {
            return Err(invalid());
        };
        if x.saturating_add(area_width) > width || y.saturating_add(area_height) > height {
            return Err(invalid());
        }
        Ok(Self {
            format,
            data,
            width,
            height,
            origin,
            safe_area: CameraFrameRect {
                x,
                y,
                width: area_width,
                height: area_height,
            },
        })
    }
}

impl CameraPreviewResult {
    /// A preview answer from its headers; `frame` is absent when the device had no picture.
    pub fn from_response(
        provenance: CameraPreviewProvenance,
        protocol_version: crate::TrailProtocolVersion,
        frame: Option<CameraPreviewFrame>,
    ) -> Result<Self, TrailClientError> {
        let generation = provenance
            .generation
            .and_then(|value| u64::try_from(value).ok())
            .filter(|generation| *generation > 0);
        let (Some(device_id), Some(session_id), Some(generation), Some(correlation_id)) = (
            provenance.device_id,
            provenance.session_id.filter(|id| !id.is_empty()),
            generation,
            provenance.correlation_id.filter(|id| !id.is_empty()),
        ) else {
            return Err(invalid_camera("camera.preview.provenance"));
        };
        if device_id.is_empty() || device_id.len() > 1_024 || device_id.trim() != device_id {
            return Err(TrailClientError::new(
                TrailClientErrorCode::ProtocolMismatch,
                "The daemon returned an invalid resolved device identity.",
            )
            .with_details(vec![TrailErrorDetail::new("context", "camera.preview")]));
        }
        Ok(Self {
            device_id,
            session_id,
            generation,
            frame,
            metadata: ResponseMetadata {
                protocol_version,
                correlation_id,
            },
        })
    }
}

fn generation(value: i64) -> Result<u64, TrailClientError> {
    u64::try_from(value)
        .ok()
        .filter(|generation| *generation > 0)
        .ok_or_else(|| invalid_camera("camera.generation"))
}

/// Not empty and without surrounding blanks.
fn is_token(value: &str) -> bool {
    !value.is_empty() && value.trim_matches(|c: char| c.is_whitespace() || c == '\u{200B}') == value
}

fn source_kind(value: api::CameraSourceKind) -> Result<CameraSourceKind, TrailClientError> {
    CameraSourceKind::from_raw(value.as_str()).ok_or_else(|| invalid_camera("camera.sourceKind"))
}

fn source_kinds(
    values: Vec<api::CameraSourceKind>,
) -> Result<Vec<CameraSourceKind>, TrailClientError> {
    values.into_iter().map(source_kind).collect()
}

/// Each kind at most once, in canonical order.
fn is_canonical_kinds(kinds: &[CameraSourceKind]) -> bool {
    CameraSourceKind::ALL
        .iter()
        .filter(|kind| kinds.contains(kind))
        .eq(kinds.iter())
}

impl TryFrom<api::CameraSource> for CameraSource {
    type Error = TrailClientError;

    fn try_from(source: api::CameraSource) -> Result<Self, Self::Error> {
        let kind = CameraSourceKind::from_raw(source.kind.as_str());
        let fit = CameraSourceFit::from_raw(source.fit.as_str());
        let (Some(kind), Some(fit)) = (kind, fit) else {
            return Err(invalid_camera("camera.source"));
        };
        Self::new(kind, source.path, source.webcam_id, fit, source.mirror)
    }
}

impl TryFrom<api::CameraRuntimeSnapshot> for CameraRuntimeSnapshot {
    type Error = TrailClientError;

    fn try_from(source: api::CameraRuntimeSnapshot) -> Result<Self, Self::Error> {
        let state = CameraRuntimeState::from_raw(source.state.as_str()).filter(|_| {
            source.process_id.is_none_or(|process| process > 0)
                && source.application_id.as_deref().is_none_or(is_token)
        });
        let state = state.ok_or_else(|| invalid_camera("camera.runtime"))?;
        let capture_state = source
            .capture_state
            .map(|value| {
                CameraAppCaptureState::from_raw(value.as_str())
                    .ok_or_else(|| invalid_camera("camera.runtime.captureState"))
            })
            .transpose()?;
        Ok(Self {
            state,
            capture_state,
            active_source: source
                .active_source
                .map(CameraSource::try_from)
                .transpose()?,
            pending_source: source
                .pending_source
                .map(CameraSource::try_from)
                .transpose()?,
            application_id: source.application_id,
            process_id: source.process_id,
            diagnostic: source.diagnostic.map(safe_diagnostic),
        })
    }
}

fn surface(source: api::CameraSurfaceCoverage) -> Result<CameraSurfaceCoverage, TrailClientError> {
    let valid = is_token(&source.id)
        && source.id.len() <= 64
        && source
            .note
            .as_ref()
            .is_none_or(|note| !note.is_empty() && note.len() <= 1024);
    if !valid {
        return Err(invalid_camera("camera.description.surfaces"));
    }
    Ok(CameraSurfaceCoverage {
        id: source.id,
        supported: source.supported,
        note: source.note,
    })
}

fn frame_geometry(
    source: api::CameraFrameGeometry,
) -> Result<CameraFrameGeometry, TrailClientError> {
    let geometry_source = CameraFrameGeometrySource::from_raw(source.source.as_str())
        .filter(|_| (1..=16384).contains(&source.width) && (1..=16384).contains(&source.height))
        .ok_or_else(|| invalid_camera("camera.description.frame"))?;
    let safe_area = source
        .safe_area
        .map(|rect| {
            let inside = rect.x >= 0
                && rect.y >= 0
                && rect.width > 0
                && rect.height > 0
                && rect.x.saturating_add(rect.width) <= source.width
                && rect.y.saturating_add(rect.height) <= source.height;
            if !inside {
                return Err(invalid_camera("camera.description.frame.safeArea"));
            }
            Ok(CameraFrameRect {
                x: rect.x,
                y: rect.y,
                width: rect.width,
                height: rect.height,
            })
        })
        .transpose()?;
    Ok(CameraFrameGeometry {
        width: source.width,
        height: source.height,
        safe_area,
        source: geometry_source,
    })
}

fn valid_cold_boot(
    policy: CameraColdBootPolicy,
    sources: &[CameraSourceKind],
    hint: Option<&str>,
) -> bool {
    match policy {
        CameraColdBootPolicy::Unsupported => sources.is_empty() && hint.is_none(),
        CameraColdBootPolicy::UserApprovalRequired => {
            !sources.is_empty() && hint.is_some_and(|hint| !hint.is_empty() && hint.len() <= 8192)
        }
    }
}

impl TryFrom<api::CameraDescription> for CameraCapabilityDescription {
    type Error = TrailClientError;

    fn try_from(source: api::CameraDescription) -> Result<Self, Self::Error> {
        let invalid = || invalid_camera("camera.description");
        let supported = source_kinds(source.supported_sources)?;
        let cold_boot = source_kinds(source.requires_cold_boot)?;
        let fit = source.fit_sources.map(source_kinds).transpose()?;
        let mirror = source.mirror_sources.map(source_kinds).transpose()?;
        let preview_origin = source
            .preview_origin
            .map(|value| {
                CameraPreviewOrigin::from_raw(value.as_str())
                    .ok_or_else(|| invalid_camera("camera.description.previewOrigin"))
            })
            .transpose()?;
        let among_supported = |kinds: &[CameraSourceKind]| {
            is_canonical_kinds(kinds) && kinds.iter().all(|kind| supported.contains(kind))
        };
        let cold_boot_policy =
            CameraColdBootPolicy::from_raw(source.cold_boot_policy.as_str()).ok_or_else(invalid)?;
        let applies_on =
            CameraApplyTiming::from_raw(source.applies_on.as_str()).ok_or_else(invalid)?;
        if !(is_canonical_kinds(&supported)
            && among_supported(&cold_boot)
            && fit.as_deref().is_none_or(among_supported)
            && mirror.as_deref().is_none_or(among_supported)
            && valid_cold_boot(
                cold_boot_policy,
                &cold_boot,
                source.cold_boot_hint.as_deref(),
            ))
        {
            return Err(invalid());
        }
        Ok(Self {
            fit_sources: fit.unwrap_or_else(|| supported.clone()),
            mirror_sources: mirror.unwrap_or_else(|| supported.clone()),
            supported_sources: supported,
            requires_cold_boot: cold_boot,
            cold_boot_policy,
            cold_boot_hint: source.cold_boot_hint,
            applies_on,
            surfaces: source
                .surfaces
                .into_iter()
                .map(surface)
                .collect::<Result<_, _>>()?,
            preview_origin,
            frame: source.frame.map(frame_geometry).transpose()?,
            runtime: source.runtime.try_into()?,
            warnings: source.warnings.into_iter().map(safe_diagnostic).collect(),
        })
    }
}

impl TryFrom<api::CameraCodeReadResponse> for CameraCodesResult {
    type Error = TrailClientError;

    fn try_from(source: api::CameraCodeReadResponse) -> Result<Self, Self::Error> {
        let codes = source
            .codes
            .map(|codes| {
                codes
                    .into_iter()
                    .map(|code| {
                        let symbology = CameraCodeSymbology::from_raw(code.symbology.as_str())
                            .ok_or_else(|| invalid_camera("camera.codes.symbology"))?;
                        CameraFrameCode::new(code.payload, symbology)
                    })
                    .collect::<Result<Vec<_>, _>>()
            })
            .transpose()?;
        if codes.as_ref().is_some_and(|codes| codes.len() > 64) {
            return Err(invalid_camera("camera.codes.count"));
        }
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            codes,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CameraDescriptionResponse> for CameraDescriptionResult {
    type Error = TrailClientError;

    fn try_from(source: api::CameraDescriptionResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            description: source.description.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CameraTransactionReport> for CameraTransactionReport {
    type Error = TrailClientError;

    fn try_from(source: api::CameraTransactionReport) -> Result<Self, Self::Error> {
        let operation = CameraMutationOperation::from_raw(source.operation.as_str());
        let disposition = CameraTransactionDisposition::from_raw(source.disposition.as_str());
        let (Some(operation), Some(disposition)) = (operation, disposition) else {
            return Err(invalid_camera("camera.transaction"));
        };
        Ok(Self {
            operation,
            disposition,
            previous: source.previous.try_into()?,
            current: source.current.try_into()?,
            failure: source.failure.map(safe_diagnostic),
            rollback_failure: source.rollback_failure.map(safe_diagnostic),
        })
    }
}

impl TryFrom<api::CameraMutationResponse> for CameraMutationResult {
    type Error = TrailClientError;

    fn try_from(source: api::CameraMutationResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            report: source.report.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CameraRuntimeHealthResponse> for CameraRuntimeHealthResult {
    type Error = TrailClientError;

    fn try_from(source: api::CameraRuntimeHealthResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            healthy: source.healthy,
            runtime: source.runtime.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CameraActivationConfirmationResponse> for CameraActivationConfirmationResult {
    type Error = TrailClientError;

    fn try_from(source: api::CameraActivationConfirmationResponse) -> Result<Self, Self::Error> {
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation: generation(source.generation)?,
            confirmed: source.confirmed,
            runtime: source.runtime.try_into()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::HostCameraCatalogResponse> for HostCameraCatalogResult {
    type Error = TrailClientError;

    fn try_from(source: api::HostCameraCatalogResponse) -> Result<Self, Self::Error> {
        let invalid = || invalid_parity("hostCameraCatalog");
        let generation = u64::try_from(source.generation).map_err(|_| invalid())?;
        let authorization =
            HostCameraAuthorizationState::from_raw(source.catalog.authorization.as_str())
                .ok_or_else(invalid)?;
        let devices = source
            .catalog
            .devices
            .into_iter()
            .map(|device| {
                Ok(HostCameraDevice {
                    kind: HostCameraKind::from_raw(device.kind.as_str()).ok_or_else(invalid)?,
                    id: device.id,
                    name: device.name,
                    supported: device.supported,
                    selected: device.selected,
                    is_default: device.is_default,
                    diagnostics: device
                        .diagnostics
                        .into_iter()
                        .map(safe_diagnostic)
                        .collect(),
                })
            })
            .collect::<Result<_, TrailClientError>>()?;
        Ok(Self {
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            catalog: HostCameraCatalog {
                authorization,
                devices,
                diagnostics: source
                    .catalog
                    .diagnostics
                    .into_iter()
                    .map(safe_diagnostic)
                    .collect(),
            },
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::{Value, json};

    use super::*;

    const DEVICE: &str = "ios-simulator:11111111-2222-3333-4444-555555555555";

    fn source(
        kind: CameraSourceKind,
        path: Option<&str>,
        webcam_id: Option<&str>,
    ) -> Result<CameraSource, TrailClientError> {
        CameraSource::new(
            kind,
            path.map(str::to_owned),
            webcam_id.map(str::to_owned),
            CameraSourceFit::Contain,
            None,
        )
    }

    fn description(android: bool) -> Value {
        if android {
            json!({
                "supportedSources": ["image", "video", "webcam"],
                "requiresColdBoot": ["video", "webcam"],
                "fitSources": ["image", "video"], "mirrorSources": [],
                "coldBootPolicy": "user-approval-required",
                "coldBootHint": "-camera-back imagefile:/tmp/trail/source.png",
                "appliesOn": "next-camera-open",
                "surfaces": [{"id": "preview", "supported": true}],
                "previewOrigin": "injected-source",
                "frame": {"width": 640, "height": 480,
                          "safeArea": {"x": 0, "y": 0, "width": 360, "height": 480},
                          "source": "platform-dictated"},
                "runtime": {"state": "off"}, "warnings": [],
            })
        } else {
            json!({
                "supportedSources": ["image", "video", "webcam"], "requiresColdBoot": [],
                "coldBootPolicy": "unsupported", "appliesOn": "immediate",
                "surfaces": [
                    {"id": "preview", "supported": true},
                    {"id": "picker", "supported": false, "note": "Outside the current surface."},
                ],
                "previewOrigin": "device-frame",
                "frame": {"width": 1080, "height": 1440,
                          "safeArea": {"x": 210, "y": 0, "width": 660, "height": 1440},
                          "source": "trail-canonical"},
                "runtime": {"state": "off"}, "warnings": [],
            })
        }
    }

    fn read_description(value: Value) -> Result<CameraCapabilityDescription, TrailClientError> {
        let wire: api::CameraDescription = serde_json::from_value(value).expect("description");
        wire.try_into()
    }

    #[test]
    fn file_and_webcam_sources_enforce_their_disjoint_payloads() {
        let image = source(CameraSourceKind::Image, Some("/tmp/frame.png"), None).expect("image");
        assert_eq!(image.path.as_deref(), Some("/tmp/frame.png"));
        assert_eq!(image.webcam_id, None);
        let webcam =
            source(CameraSourceKind::Webcam, None, Some("camera-built-in")).expect("webcam");
        assert_eq!(webcam.path, None);
        assert_eq!(webcam.webcam_id.as_deref(), Some("camera-built-in"));
        assert!(source(CameraSourceKind::Video, None, None).is_err());
        assert!(
            source(
                CameraSourceKind::Webcam,
                Some("/tmp/not-a-webcam.mov"),
                None
            )
            .is_err()
        );
        assert!(
            source(
                CameraSourceKind::Image,
                Some("/tmp/frame.png"),
                Some("contradictory")
            )
            .is_err()
        );
    }

    #[test]
    fn camera_selection_requires_one_canonical_application_identity() {
        let webcam = source(CameraSourceKind::Webcam, None, None).expect("webcam");
        let selection =
            CameraSourceSelection::new(webcam.clone(), "com.example.app").expect("selection");
        assert_eq!(selection.application_id, "com.example.app");
        assert!(CameraSourceSelection::new(webcam.clone(), " com.example.app").is_err());
        assert!(CameraSourceSelection::new(webcam, "").is_err());
    }

    #[test]
    fn mirror_defaults_per_kind_and_a_payload_without_it_decodes_to_the_default() {
        let read = |text: &str| serde_json::from_str::<CameraSource>(text).expect("source");
        assert!(read(r#"{"kind":"webcam","fit":"cover"}"#).mirror);
        assert!(!read(r#"{"kind":"image","path":"/tmp/frame.png","fit":"contain"}"#).mirror);
        assert!(read(r#"{"kind":"image","path":"/tmp/frame.png","mirror":true}"#).mirror);
        let explicit = read(r#"{"kind":"webcam","fit":"cover","mirror":false}"#);
        assert!(!explicit.mirror);
        let text = serde_json::to_string(&explicit).expect("json");
        assert_eq!(text, r#"{"kind":"webcam","fit":"cover","mirror":false}"#);
        assert_eq!(read(&text), explicit);
    }

    #[test]
    fn decoding_cannot_bypass_source_or_application_validation() {
        for text in [
            r#"{"source":{"kind":"webcam","fit":"cover"},"applicationId":" com.example.app"}"#,
            r#"{"source":{"kind":"video","fit":"contain"},"applicationId":"com.example.app"}"#,
        ] {
            assert!(serde_json::from_str::<CameraSourceSelection>(text).is_err());
        }
        assert!(serde_json::from_str::<CameraPreviewRequest>(r#"{"maxWidth":4097}"#).is_err());
        assert!(
            serde_json::from_str::<CameraFrameCode>(r#"{"payload":"","symbology":"qr"}"#).is_err()
        );
    }

    #[test]
    fn a_description_prints_stable_keys_and_defaults_fit_and_mirror_to_every_source() {
        let described = read_description(description(false)).expect("description");
        let value = serde_json::to_value(&described).expect("json");
        assert_eq!(value["coldBootPolicy"], "unsupported");
        assert_eq!(value["requiresColdBoot"], json!([]));
        assert_eq!(value["previewOrigin"], "device-frame");
        assert_eq!(value["fitSources"], json!(["image", "video", "webcam"]));
        assert_eq!(value["mirrorSources"], json!(["image", "video", "webcam"]));
        assert_eq!(value["frame"]["source"], "trail-canonical");
        assert_eq!(value["surfaces"][1]["id"], "picker");
    }

    #[test]
    fn android_cold_boot_guidance_and_injected_geometry_are_preserved() {
        let described = read_description(description(true)).expect("description");
        assert_eq!(
            described.requires_cold_boot,
            [CameraSourceKind::Video, CameraSourceKind::Webcam]
        );
        assert!(described.mirror_sources.is_empty());
        let value = serde_json::to_value(&described).expect("json");
        assert_eq!(value["coldBootPolicy"], "user-approval-required");
        assert_eq!(value["appliesOn"], "next-camera-open");
        assert_eq!(value["previewOrigin"], "injected-source");
        assert_eq!(value["frame"]["source"], "platform-dictated");
    }

    #[test]
    fn a_description_that_contradicts_itself_is_refused() {
        let mut unordered = description(false);
        unordered["supportedSources"] = json!(["video", "image"]);
        let mut hintless = description(true);
        hintless
            .as_object_mut()
            .expect("object")
            .remove("coldBootHint");
        for value in [unordered, hintless] {
            assert_eq!(
                read_description(value),
                Err(invalid_camera("camera.description"))
            );
        }
    }

    #[test]
    fn a_set_source_request_carries_identity_application_and_source() {
        let video = CameraSource::new(
            CameraSourceKind::Video,
            Some("/tmp/clip.mov".to_owned()),
            None,
            CameraSourceFit::Cover,
            Some(true),
        )
        .expect("video");
        let selection = CameraSourceSelection::new(video, "com.example.app").expect("selection");
        let request = selection.wire_request(DEVICE, TrailClientKind::Cli, "cli-camera-01");
        assert_eq!(
            serde_json::to_value(request).expect("json"),
            json!({
                "deviceId": DEVICE, "clientKind": "cli", "clientInstanceId": "cli-camera-01",
                "applicationId": "com.example.app",
                "source": {"kind": "video", "path": "/tmp/clip.mov", "fit": "cover", "mirror": true},
            })
        );
    }

    #[test]
    fn a_preview_frame_stays_inside_its_picture_and_prints_base64() {
        let headers = CameraPreviewFrameHeaders {
            width: Some(320),
            height: Some(240),
            origin: Some("device-frame"),
            safe_area_x: Some(0.0),
            safe_area_y: Some(10.0),
            safe_area_width: Some(320.0),
            safe_area_height: Some(220.0),
        };
        let frame =
            CameraPreviewFrame::from_response(CameraPreviewFormat::Png, vec![1, 2, 3], headers)
                .expect("frame");
        assert_eq!(serde_json::to_value(&frame).expect("json")["data"], "AQID");
        let outside = CameraPreviewFrameHeaders {
            safe_area_height: Some(231.0),
            ..headers
        };
        assert_eq!(
            CameraPreviewFrame::from_response(CameraPreviewFormat::Png, vec![1], outside),
            Err(invalid_camera("camera.preview"))
        );
        assert_eq!(
            CameraPreviewResult::from_response(
                CameraPreviewProvenance::default(),
                crate::TrailProtocolVersion::CURRENT,
                None,
            ),
            Err(invalid_camera("camera.preview.provenance"))
        );
    }

    #[test]
    fn a_code_read_keeps_no_frame_distinct_from_an_empty_detection() {
        let read = |codes: Value| -> CameraCodesResult {
            let mut value = json!({
                "deviceId": DEVICE, "sessionId": "session-camera", "generation": 8,
                "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"},
            });
            if !codes.is_null() {
                value["codes"] = codes;
            }
            let wire: api::CameraCodeReadResponse =
                serde_json::from_value(value).expect("codes response");
            wire.try_into().expect("codes")
        };
        assert_eq!(read(Value::Null).codes, None);
        assert_eq!(read(json!([])).codes, Some(Vec::new()));
    }

    #[test]
    fn a_transaction_is_committed_when_committed_or_unchanged() {
        let runtime = CameraRuntimeSnapshot::new(CameraRuntimeState::Off);
        for (disposition, committed) in [
            (CameraTransactionDisposition::Committed, true),
            (CameraTransactionDisposition::Unchanged, true),
            (CameraTransactionDisposition::RolledBack, false),
            (CameraTransactionDisposition::RollbackFailed, false),
        ] {
            let report = CameraTransactionReport {
                operation: CameraMutationOperation::Clear,
                disposition,
                previous: runtime.clone(),
                current: runtime.clone(),
                failure: None,
                rollback_failure: None,
            };
            assert_eq!(report.committed(), committed);
        }
    }
}
