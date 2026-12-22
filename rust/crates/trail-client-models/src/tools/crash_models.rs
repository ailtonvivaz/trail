//! Crash collection. Every value is what the daemon read from the evidence, never guessed.

use std::time::Duration;

use serde::{Deserialize, Serialize};
use time::OffsetDateTime;
use trail_api as api;

use super::log_models::JavaScriptStackFrame;
use crate::{
    ResponseMetadata, Timestamp, TrailClientError, TrailClientErrorCode, TrailErrorDetail,
};
use crate::{invalid_output, wire_metadata};

crate::wire_enum! {
    /// How the process ended, read from an explicit field of its evidence.
    CrashKind {
        Signal => "signal",
        ObjcException => "objc_exception",
        SwiftFatal => "swift_fatal",
        JavaException => "java_exception",
        NativeSignal => "native_signal",
        Anr => "anr",
        JsFatal => "js_fatal",
        Unknown => "unknown",
    }
}

crate::wire_enum! {
    CrashCompleteness {
        // Known from the death itself; the system report is not in yet.
        Provisional => "provisional",
        // The system report is attached.
        Complete => "complete",
    }
}

crate::wire_enum! {
    CrashPendingReason {
        AwaitingSystemReport => "awaiting_system_report",
        SystemReportNotFound => "system_report_not_found",
    }
}

crate::wire_enum! {
    CrashProcessRole {
        Application => "application",
        System => "system",
    }
}

crate::wire_enum! {
    CrashDiscovery {
        // Trail saw the process die.
        Live => "live",
        // Found in the system's reports, from a time Trail was not watching.
        History => "history",
    }
}

crate::wire_enum! {
    CrashSourceKind {
        ProcessExit => "process_exit",
        ProcessLog => "process_log",
        SystemReport => "system_report",
        CrashBuffer => "crash_buffer",
        Dropbox => "dropbox",
        Tombstone => "tombstone",
    }
}

crate::wire_enum! {
    CrashDetail {
        Summary => "summary",
        Full => "full",
    }
}

/// The platform's own words for the exception or signal.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashException {
    #[serde(rename = "type", skip_serializing_if = "Option::is_none")]
    pub kind: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub signal: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subtype: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub codes: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub termination: Option<String>,
}

/// One stack frame as the report wrote it.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashFrame {
    pub index: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub symbol: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub symbol_offset: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_offset: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    /// The source line, as read, when the frame came from text (Android).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub raw: Option<String>,
}

impl CrashFrame {
    /// `File.swift:142` when the report located the frame in source.
    pub fn source_location(&self) -> Option<String> {
        let file = self.file.as_ref()?;
        Some(match self.line {
            Some(line) => format!("{file}:{line}"),
            None => file.clone(),
        })
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashThread {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub index: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub queue: Option<String>,
    pub frames: Vec<CrashFrame>,
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashApplicationInfo {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub build: Option<String>,
}

/// Where a piece of the crash came from, kept raw.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashSource {
    pub kind: CrashSourceKind,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    /// The copy kept with the crash, relative to its folder in the collection.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub excerpt: Option<String>,
    pub captured_at: Timestamp,
    #[serde(rename = "systemReportId", skip_serializing_if = "Option::is_none")]
    pub system_report_id: Option<String>,
}

/// The compact view: message cut to 1 KiB, the crashed thread's first 8 frames, then those the
/// report located in source (at most 16).
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashSummary {
    pub id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub process_name: String,
    #[serde(rename = "pid", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i32>,
    pub process_role: CrashProcessRole,
    pub discovery: CrashDiscovery,
    pub kind: CrashKind,
    pub completeness: CrashCompleteness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_reason: Option<CrashPendingReason>,
    pub occurred_at: Timestamp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception: Option<CrashException>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The app's version and build as the system report wrote them.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<CrashApplicationInfo>,
    pub frames: Vec<CrashFrame>,
}

impl CrashSummary {
    /// The first line to show: the message's first line, else exception and signal, as written.
    /// `None` when the crash carries neither (the caller says so in its own words).
    pub fn headline(&self) -> Option<String> {
        if let Some(first) = self
            .message
            .as_deref()
            .and_then(|message| message.split('\n').find(|line| !line.is_empty()))
        {
            return Some(first.to_owned());
        }
        let exception = self.exception.as_ref()?;
        let parts: Vec<&str> = [&exception.kind, &exception.signal]
            .into_iter()
            .filter_map(|part| part.as_deref())
            .collect();
        (!parts.is_empty()).then(|| parts.join(" "))
    }
}

/// A crash with everything the collection holds.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashReport {
    pub id: String,
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub process_name: String,
    #[serde(rename = "pid", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i32>,
    pub process_role: CrashProcessRole,
    pub discovery: CrashDiscovery,
    pub kind: CrashKind,
    pub completeness: CrashCompleteness,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub pending_reason: Option<CrashPendingReason>,
    pub occurred_at: Timestamp,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception: Option<CrashException>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub crashed_thread: Option<CrashThread>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub exception_frames: Option<Vec<CrashFrame>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub javascript_frames: Option<Vec<JavaScriptStackFrame>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub application: Option<CrashApplicationInfo>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub os_version: Option<String>,
    #[serde(rename = "systemReportId", skip_serializing_if = "Option::is_none")]
    pub system_report_id: Option<String>,
    pub sources: Vec<CrashSource>,
}

/// Which crashes a listing means. System processes appear only when asked.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CrashListQuery {
    #[serde(rename = "deviceId", skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub since: Option<Timestamp>,
    pub include_system: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub limit: Option<i64>,
}

impl CrashListQuery {
    /// `30s`, `10m`, `2h`, `1d` back from `now`, or an ISO 8601 instant: what the CLI's `--since`
    /// and the MCP tool's `since` accept.
    pub fn since_parsing(text: &str, now: OffsetDateTime) -> Result<Timestamp, TrailClientError> {
        let mut characters = text.chars();
        let seconds_per_unit = match characters.next_back() {
            Some('s') => Some(1.0),
            Some('m') => Some(60.0),
            Some('h') => Some(3_600.0),
            Some('d') => Some(86_400.0),
            _ => None,
        };
        let back = seconds_per_unit.and_then(|unit| {
            let value: f64 = characters.as_str().parse().ok()?;
            if !(value >= 0.0 && value.is_finite()) {
                return None;
            }
            let span = Duration::try_from_secs_f64(value * unit).ok()?;
            now.checked_sub(time::Duration::try_from(span).ok()?)
        });
        back.map(Timestamp)
            .or_else(|| Timestamp::parse(text))
            .ok_or_else(|| {
                TrailClientError::new(
                    TrailClientErrorCode::InvalidArgument,
                    "since takes a duration (30s, 10m, 2h, 1d) or an ISO 8601 instant.",
                )
                .with_details(vec![TrailErrorDetail::new("since", text)])
            })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashListResult {
    pub crashes: Vec<CrashSummary>,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashReadResult {
    pub summary: CrashSummary,
    /// Only with [`CrashDetail::Full`].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub report: Option<CrashReport>,
    /// The crash's folder on the daemon's host; a source's `file` is relative to it.
    pub path: String,
    pub metadata: ResponseMetadata,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashExportResult {
    #[serde(rename = "crashId")]
    pub crash_id: String,
    /// The folder written, on the daemon's host.
    pub path: String,
    /// Relative to `path`.
    pub files: Vec<String>,
    pub metadata: ResponseMetadata,
}

/// What a deletion means: these ids, or every crash a filter admits.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum CrashDeletion {
    Ids(Vec<String>),
    Matching {
        device_id: Option<String>,
        application_id: Option<String>,
        include_system: bool,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CrashDeleteResult {
    pub deleted: Vec<String>,
    pub metadata: ResponseMetadata,
}

crate::wire_enum! {
    CrashChangeKind {
        Created => "created",
        Updated => "updated",
    }
}

/// A crash created or changed, as the device observation stream sends it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct CrashChange {
    pub kind: CrashChangeKind,
    pub crash: CrashSummary,
}

// --- Wire ---

/// Reads a value of a set shared with the contract; an unknown one is a protocol error.
fn crash_enum<T>(
    raw: &str,
    from_raw: fn(&str) -> Option<T>,
    field: &str,
) -> Result<T, TrailClientError> {
    from_raw(raw).ok_or_else(|| {
        TrailClientError::new(
            TrailClientErrorCode::ProtocolMismatch,
            "The daemon sent a crash value this client does not know.",
        )
        .with_details(vec![
            TrailErrorDetail::new("field", field),
            TrailErrorDetail::new("value", raw),
        ])
    })
}

fn date(text: &str, field: &str) -> Result<Timestamp, TrailClientError> {
    Timestamp::parse(text).ok_or_else(|| invalid_output(field))
}

impl From<api::CrashException> for CrashException {
    fn from(source: api::CrashException) -> Self {
        Self {
            kind: source.r#type,
            signal: source.signal,
            subtype: source.subtype,
            codes: source.codes,
            termination: source.termination,
        }
    }
}

impl From<api::CrashFrame> for CrashFrame {
    fn from(source: api::CrashFrame) -> Self {
        Self {
            index: source.index,
            image: source.image,
            symbol: source.symbol,
            symbol_offset: source.symbol_offset,
            image_offset: source.image_offset,
            file: source.file,
            line: source.line,
            raw: source.raw,
        }
    }
}

fn frames(source: Vec<api::CrashFrame>) -> Vec<CrashFrame> {
    source.into_iter().map(Into::into).collect()
}

fn application_info(source: api::CrashApplicationInfo) -> CrashApplicationInfo {
    CrashApplicationInfo {
        version: source.version,
        build: source.build,
    }
}

impl TryFrom<api::CrashSummary> for CrashSummary {
    type Error = TrailClientError;

    fn try_from(source: api::CrashSummary) -> Result<Self, TrailClientError> {
        Ok(Self {
            id: source.id,
            device_id: source.device_id,
            application_id: source.application_id,
            process_name: source.process_name,
            process_id: source.pid,
            process_role: crash_enum(
                source.process_role.as_str(),
                CrashProcessRole::from_raw,
                "processRole",
            )?,
            discovery: crash_enum(
                source.discovery.as_str(),
                CrashDiscovery::from_raw,
                "discovery",
            )?,
            kind: crash_enum(source.kind.as_str(), CrashKind::from_raw, "kind")?,
            completeness: crash_enum(
                source.completeness.as_str(),
                CrashCompleteness::from_raw,
                "completeness",
            )?,
            pending_reason: source
                .pending_reason
                .map(|value| {
                    crash_enum(
                        value.as_str(),
                        CrashPendingReason::from_raw,
                        "pendingReason",
                    )
                })
                .transpose()?,
            occurred_at: date(&source.occurred_at, "crash.occurredAt")?,
            exception: source.exception.map(Into::into),
            message: source.message,
            application: source.application.map(application_info),
            frames: frames(source.frames),
        })
    }
}

fn crash_source(source: api::CrashSource) -> Result<CrashSource, TrailClientError> {
    Ok(CrashSource {
        kind: crash_enum(
            source.kind.as_str(),
            CrashSourceKind::from_raw,
            "sources.kind",
        )?,
        reference: source.reference,
        file: source.file,
        excerpt: source.excerpt,
        captured_at: date(&source.captured_at, "crash.capturedAt")?,
        system_report_id: source.system_report_id,
    })
}

impl TryFrom<api::CrashReport> for CrashReport {
    type Error = TrailClientError;

    fn try_from(source: api::CrashReport) -> Result<Self, TrailClientError> {
        Ok(Self {
            id: source.id,
            device_id: source.device_id,
            application_id: source.application_id,
            process_name: source.process_name,
            process_id: source.pid,
            process_role: crash_enum(
                source.process_role.as_str(),
                CrashProcessRole::from_raw,
                "processRole",
            )?,
            discovery: crash_enum(
                source.discovery.as_str(),
                CrashDiscovery::from_raw,
                "discovery",
            )?,
            kind: crash_enum(source.kind.as_str(), CrashKind::from_raw, "kind")?,
            completeness: crash_enum(
                source.completeness.as_str(),
                CrashCompleteness::from_raw,
                "completeness",
            )?,
            pending_reason: source
                .pending_reason
                .map(|value| {
                    crash_enum(
                        value.as_str(),
                        CrashPendingReason::from_raw,
                        "pendingReason",
                    )
                })
                .transpose()?,
            occurred_at: date(&source.occurred_at, "crash.occurredAt")?,
            exception: source.exception.map(Into::into),
            message: source.message,
            crashed_thread: source.crashed_thread.map(|thread| CrashThread {
                index: thread.index,
                name: thread.name,
                queue: thread.queue,
                frames: frames(thread.frames),
            }),
            exception_frames: source.exception_frames.map(frames),
            javascript_frames: source
                .javascript_frames
                .map(|frames| frames.into_iter().map(Into::into).collect()),
            application: source.application.map(application_info),
            os_version: source.os_version,
            system_report_id: source.system_report_id,
            sources: source
                .sources
                .into_iter()
                .map(crash_source)
                .collect::<Result<_, _>>()?,
        })
    }
}

impl TryFrom<api::CrashListResponse> for CrashListResult {
    type Error = TrailClientError;

    fn try_from(source: api::CrashListResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            crashes: source
                .crashes
                .into_iter()
                .map(CrashSummary::try_from)
                .collect::<Result<_, _>>()?,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CrashReadResponse> for CrashReadResult {
    type Error = TrailClientError;

    fn try_from(source: api::CrashReadResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            summary: source.summary.try_into()?,
            report: source.report.map(CrashReport::try_from).transpose()?,
            path: source.path,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CrashExportResponse> for CrashExportResult {
    type Error = TrailClientError;

    fn try_from(source: api::CrashExportResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            crash_id: source.crash_id,
            path: source.path,
            files: source.files,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl TryFrom<api::CrashDeleteResponse> for CrashDeleteResult {
    type Error = TrailClientError;

    fn try_from(source: api::CrashDeleteResponse) -> Result<Self, TrailClientError> {
        Ok(Self {
            deleted: source.deleted,
            metadata: wire_metadata(source.metadata),
        })
    }
}

impl From<CrashDetail> for api::CrashDetail {
    fn from(source: CrashDetail) -> Self {
        match source {
            CrashDetail::Summary => Self::Summary,
            CrashDetail::Full => Self::Full,
        }
    }
}

impl From<CrashListQuery> for api::CrashListRequest {
    fn from(source: CrashListQuery) -> Self {
        Self {
            device_id: source.device_id,
            application_id: source.application_id,
            since: source.since.map(|since| since.to_string()),
            include_system: Some(source.include_system),
            limit: source.limit,
        }
    }
}

impl From<CrashDeletion> for api::CrashDeleteRequest {
    fn from(source: CrashDeletion) -> Self {
        match source {
            CrashDeletion::Ids(ids) => Self {
                crash_ids: Some(ids),
                filter: None,
            },
            CrashDeletion::Matching {
                device_id,
                application_id,
                include_system,
            } => Self {
                crash_ids: None,
                filter: Some(api::CrashFilter {
                    device_id,
                    application_id,
                    include_system: Some(include_system),
                }),
            },
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn occurred_at() -> Timestamp {
        Timestamp::from_unix_seconds(1_800_000_000).unwrap()
    }

    #[test]
    fn a_summary_maps_every_field_and_the_headline_reads_message_else_exception() {
        let wire: api::CrashSummary = serde_json::from_value(json!({
            "id": "01JCRASH000000000000000000", "deviceId": "ios-simulator:fixture",
            "applicationId": "com.example.app", "processName": "Example", "pid": 42,
            "processRole": "application", "discovery": "live", "kind": "swift_fatal",
            "completeness": "provisional", "pendingReason": "awaiting_system_report",
            "occurredAt": "2027-01-15T08:00:00Z",
            "exception": {"type": "EXC_BREAKPOINT", "signal": "SIGTRAP"},
            "message": "Fatal error: boom\nsecond line",
            "frames": [{"index": 1, "image": "Example", "symbol": "f()", "file": "App.swift", "line": 9}]
        }))
        .unwrap();
        let summary = CrashSummary::try_from(wire).unwrap();
        assert_eq!(summary.kind, CrashKind::SwiftFatal);
        assert_eq!(summary.process_id, Some(42));
        assert_eq!(
            summary.pending_reason,
            Some(CrashPendingReason::AwaitingSystemReport)
        );
        assert_eq!(summary.occurred_at, occurred_at());
        assert_eq!(summary.headline().as_deref(), Some("Fatal error: boom"));
        assert_eq!(
            summary.frames[0].source_location().as_deref(),
            Some("App.swift:9")
        );
        let written = serde_json::to_value(&summary).unwrap();
        assert_eq!(written["pid"], 42);
        assert_eq!(written["exception"]["type"], "EXC_BREAKPOINT");

        let mut bare = summary;
        bare.message = None;
        assert_eq!(bare.headline().as_deref(), Some("EXC_BREAKPOINT SIGTRAP"));
        bare.exception = None;
        assert_eq!(bare.headline(), None);
    }

    #[test]
    fn every_crash_value_has_the_wires_raw_value() {
        for kind in CrashKind::ALL {
            assert!(serde_json::from_value::<api::CrashKind>(json!(kind.as_str())).is_ok());
        }
        for value in CrashSourceKind::ALL {
            assert!(serde_json::from_value::<api::CrashSourceKind>(json!(value.as_str())).is_ok());
        }
        for value in CrashDetail::ALL {
            assert!(serde_json::from_value::<api::CrashDetail>(json!(value.as_str())).is_ok());
        }
    }

    #[test]
    fn since_takes_a_duration_or_an_instant() {
        let now = occurred_at().0;
        let since = |text| CrashListQuery::since_parsing(text, now);
        assert_eq!(
            since("2h").unwrap(),
            Timestamp::from_unix_seconds(1_800_000_000 - 7_200).unwrap()
        );
        assert_eq!(
            since("1.5m").unwrap(),
            Timestamp::from_unix_seconds(1_800_000_000 - 90).unwrap()
        );
        assert_eq!(since("2027-01-15T08:00:00Z").unwrap(), occurred_at());
        for bad in ["", "h", "-1s", "infs", "5w", "yesterday"] {
            assert_eq!(since(bad).unwrap_err().detail("since"), Some(bad));
        }
    }

    #[test]
    fn a_deletion_names_ids_or_a_filter() {
        let ids = api::CrashDeleteRequest::from(CrashDeletion::Ids(vec!["a".into()]));
        assert_eq!(
            serde_json::to_value(ids).unwrap(),
            json!({"crashIds": ["a"]})
        );
        let matching = api::CrashDeleteRequest::from(CrashDeletion::Matching {
            device_id: None,
            application_id: Some("com.example.app".into()),
            include_system: false,
        });
        assert_eq!(
            serde_json::to_value(matching).unwrap(),
            json!({"filter": {"applicationId": "com.example.app", "includeSystem": false}})
        );
    }
}
