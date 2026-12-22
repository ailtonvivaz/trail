use crate::text::prefix_characters;
use serde::{Deserialize, Deserializer, Serialize};
use std::time::SystemTime;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;

/// The log source to query within one device Session.
///
/// An application-scoped request has a single, canonical bundle identifier. A device-scoped
/// request deliberately has none: accepting an ignored application identifier would make the
/// request identity ambiguous across the daemon, client, and CLI boundaries.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogBackfillScope {
    Device,
    Application,
}

impl LogBackfillScope {
    pub const ALL: [Self; 2] = [Self::Device, Self::Application];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Device => "device",
            Self::Application => "application",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// The normalized severity Trail assigns to a source log entry.
///
/// `source_level` on [`LogEntry`] remains the unmodified platform spelling. This enum is the
/// stable product-level classification used for filtering and presentation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogSeverity {
    Critical,
    Error,
    Warning,
    Notice,
    Info,
    Debug,
    Trace,
    Unknown,
}

impl LogSeverity {
    pub const ALL: [Self; 8] = [
        Self::Critical,
        Self::Error,
        Self::Warning,
        Self::Notice,
        Self::Info,
        Self::Debug,
        Self::Trace,
        Self::Unknown,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Critical => "critical",
            Self::Error => "error",
            Self::Warning => "warning",
            Self::Notice => "notice",
            Self::Info => "info",
            Self::Debug => "debug",
            Self::Trace => "trace",
            Self::Unknown => "unknown",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Bounds shared by log backfill requests and native provider payload validation.
///
/// These are byte limits rather than character limits because every exposed value crosses a
/// JSON/NDJSON boundary.
pub struct LogBackfillLimits;

impl LogBackfillLimits {
    pub const DEFAULT_LIMIT: i64 = 200;
    pub const MAXIMUM_LIMIT: i64 = 2000;
    pub const DEFAULT_LOOKBACK_SECONDS: i64 = 30;
    pub const MAXIMUM_LOOKBACK_SECONDS: i64 = 300;

    pub const MAXIMUM_APPLICATION_ID_BYTES: usize = 255;
    pub const MAXIMUM_RAW_LINE_BYTES: usize = 256 * 1024;
    pub const MAXIMUM_AGGREGATE_RAW_BYTES: usize = 16 * 1024 * 1024;
    pub const MAXIMUM_MESSAGE_BYTES: usize = 128 * 1024;
    pub const MAXIMUM_SOURCE_TIMESTAMP_BYTES: usize = 256;
    pub const MAXIMUM_SOURCE_LEVEL_BYTES: usize = 64;
    pub const MAXIMUM_TAG_BYTES: usize = 4096;
    pub const MAXIMUM_PROCESS_BYTES: usize = 4096;
    pub const MAXIMUM_SUBSYSTEM_BYTES: usize = 4096;
    pub const MAXIMUM_CATEGORY_BYTES: usize = 4096;
    pub const MAXIMUM_DIAGNOSTICS: usize = 32;
}

/// A finite request for recent, structured device logs.
///
/// The request is value-identifiable and travels unchanged into [`LogBackfillResult`] so callers
/// can always associate a response with its scope, application filter, and bounds.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LogBackfillRequest {
    pub scope: LogBackfillScope,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    pub limit: i64,
    pub lookback_seconds: i64,
    /// Only entries from this source; `None` reads every source the app has.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source: Option<LogSource>,
}

impl LogBackfillRequest {
    pub fn new(
        scope: LogBackfillScope,
        application_id: Option<String>,
        limit: i64,
        lookback_seconds: i64,
        source: Option<LogSource>,
    ) -> TrailResult<Self> {
        // JavaScript belongs to one React Native app; a device-wide read has no app to inspect.
        if source == Some(LogSource::Javascript) && scope != LogBackfillScope::Application {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "JavaScript logs are read for one application.",
            )
            .detail("field", "source")
            .detail("scope", scope.as_str()));
        }
        if !(1..=LogBackfillLimits::MAXIMUM_LIMIT).contains(&limit) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Log backfill limit must be within the supported range.",
            )
            .detail("field", "limit")
            .detail("minimum", "1")
            .detail("maximum", LogBackfillLimits::MAXIMUM_LIMIT.to_string()));
        }
        if !(1..=LogBackfillLimits::MAXIMUM_LOOKBACK_SECONDS).contains(&lookback_seconds) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Log backfill lookback must be within the supported range.",
            )
            .detail("field", "lookbackSeconds")
            .detail("minimum", "1")
            .detail("maximum", LogBackfillLimits::MAXIMUM_LOOKBACK_SECONDS.to_string()));
        }
        match scope {
            LogBackfillScope::Device => {
                if application_id.is_some() {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "Device-scoped log backfill must not include an application identifier.",
                    )
                    .detail("scope", scope.as_str())
                    .detail("field", "applicationId"));
                }
            }
            LogBackfillScope::Application => {
                if !application_id.as_deref().is_some_and(is_canonical_bundle_id) {
                    return Err(TrailError::new(
                        TrailErrorCode::InvalidArgument,
                        "Application-scoped log backfill requires a canonical bundle identifier.",
                    )
                    .detail("scope", scope.as_str())
                    .detail("field", "applicationId"));
                }
            }
        }
        Ok(Self { scope, application_id, limit, lookback_seconds, source })
    }

    /// A request with the default bounds, for every source.
    pub fn with_defaults(scope: LogBackfillScope, application_id: Option<String>) -> TrailResult<Self> {
        Self::new(
            scope,
            application_id,
            LogBackfillLimits::DEFAULT_LIMIT,
            LogBackfillLimits::DEFAULT_LOOKBACK_SECONDS,
            None,
        )
    }
}

impl<'de> Deserialize<'de> for LogBackfillRequest {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            scope: LogBackfillScope,
            #[serde(rename = "applicationId")]
            application_id: Option<String>,
            limit: Option<i64>,
            lookback_seconds: Option<i64>,
            source: Option<LogSource>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Self::new(
            raw.scope,
            raw.application_id,
            raw.limit.unwrap_or(LogBackfillLimits::DEFAULT_LIMIT),
            raw.lookback_seconds.unwrap_or(LogBackfillLimits::DEFAULT_LOOKBACK_SECONDS),
            raw.source,
        )
        .map_err(|error| serde::de::Error::custom(error.message))
    }
}

/// A canonical bundle ID is an exact, non-empty sequence of ASCII labels.
///
/// Case is deliberately preserved: real iOS bundle IDs such as `com.example.SampleApp` are valid
/// identities. Canonicality here rejects normalizable variants (whitespace, separators, empty
/// labels, wildcards) without rewriting a caller's identifier.
fn is_canonical_bundle_id(value: &str) -> bool {
    value.len() <= LogBackfillLimits::MAXIMUM_APPLICATION_ID_BYTES
        && value == value.trim()
        && value.split('.').all(is_canonical_bundle_label)
}

fn is_canonical_bundle_label(label: &str) -> bool {
    let (Some(first), Some(last)) = (label.bytes().next(), label.bytes().last()) else {
        return false;
    };
    first.is_ascii_alphanumeric()
        && (last.is_ascii_alphanumeric() || last == b'_')
        && label.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_')
}

/// Where a log entry came from. `System` is the platform log (os_log/logcat); `Javascript` is a
/// React Native app's console and uncaught errors, read through its inspector.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogSource {
    #[default]
    System,
    Javascript,
}

impl LogSource {
    pub const ALL: [Self; 2] = [Self::System, Self::Javascript];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::Javascript => "javascript",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// One frame of a JavaScript stack. After Metro symbolicates it, `url` is the source file and
/// `is_internal` marks frames outside the app's code (React, polyfills, `node_modules`), so a
/// reader can point at the first frame that is the app's.
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct JavaScriptStackFrame {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub function_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<i64>,
    #[serde(rename = "internal")]
    pub is_internal: bool,
}

impl JavaScriptStackFrame {
    pub fn new(
        function_name: Option<String>,
        url: Option<String>,
        line: Option<i64>,
        column: Option<i64>,
        is_internal: bool,
    ) -> Self {
        let bounded = |value: Option<String>, count| {
            value.filter(|value| !value.is_empty()).map(|value| prefix_characters(&value, count))
        };
        Self { function_name: bounded(function_name, 1_024), url: bounded(url, 4_096), line, column, is_internal }
    }
}

impl<'de> Deserialize<'de> for JavaScriptStackFrame {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        #[derive(Deserialize)]
        #[serde(rename_all = "camelCase")]
        struct Raw {
            function_name: Option<String>,
            url: Option<String>,
            line: Option<i64>,
            column: Option<i64>,
            #[serde(rename = "internal")]
            is_internal: Option<bool>,
        }
        let raw = Raw::deserialize(deserializer)?;
        Ok(Self::new(raw.function_name, raw.url, raw.line, raw.column, raw.is_internal.unwrap_or(false)))
    }
}

/// What only a JavaScript entry carries: the console call (`log`, `warn`, …) or that it was an
/// uncaught exception, and the stack (outermost call last, at most 32 frames).
#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct JavaScriptLogDetail {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub console_type: Option<String>,
    pub is_exception: bool,
    pub stack: Vec<JavaScriptStackFrame>,
}

impl JavaScriptLogDetail {
    pub const MAXIMUM_FRAMES: usize = 32;

    pub fn new(console_type: Option<String>, is_exception: bool, mut stack: Vec<JavaScriptStackFrame>) -> Self {
        stack.truncate(Self::MAXIMUM_FRAMES);
        Self { console_type: console_type.map(|value| prefix_characters(&value, 64)), is_exception, stack }
    }

    /// The first frame in the app's own code, else the first frame.
    pub fn origin(&self) -> Option<&JavaScriptStackFrame> {
        self.stack.iter().find(|frame| !frame.is_internal).or_else(|| self.stack.first())
    }
}

/// One normalized log entry while preserving the original source representation.
///
/// `raw` is never parsed or regenerated by the domain layer. Native providers keep it exactly as
/// emitted so a caller can inspect or copy the original platform record.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct LogEntry {
    pub raw: String,
    pub severity: LogSeverity,
    #[serde(rename = "sourceTimestamp", skip_serializing_if = "Option::is_none")]
    pub source_timestamp: Option<String>,
    #[serde(rename = "sourceLevel", skip_serializing_if = "Option::is_none")]
    pub source_level: Option<String>,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tag: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub process: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub subsystem: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub category: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
    #[serde(rename = "threadId", skip_serializing_if = "Option::is_none")]
    pub thread_id: Option<i64>,
    #[serde(default, deserialize_with = "source_or_system")]
    pub source: LogSource,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub javascript: Option<JavaScriptLogDetail>,
}

fn source_or_system<'de, D: Deserializer<'de>>(deserializer: D) -> Result<LogSource, D::Error> {
    Ok(Option::<LogSource>::deserialize(deserializer)?.unwrap_or_default())
}

impl LogEntry {
    /// A system entry with only its text; set the other fields as the source names them.
    pub fn new(raw: impl Into<String>, severity: LogSeverity, message: impl Into<String>) -> Self {
        Self {
            raw: raw.into(),
            severity,
            source_timestamp: None,
            source_level: None,
            message: message.into(),
            tag: None,
            process: None,
            subsystem: None,
            category: None,
            process_id: None,
            thread_id: None,
            source: LogSource::System,
            javascript: None,
        }
    }

    /// The same entry with another JavaScript detail (e.g. its stack symbolicated).
    pub fn replacing_javascript(&self, detail: Option<JavaScriptLogDetail>) -> Self {
        Self { javascript: detail, ..self.clone() }
    }
}

/// Native provider output before Trail binds it to a particular Session generation.
///
/// Providers must preserve the original entry order. The reader validates that bounded payload
/// and adds provenance after the provider completes.
#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogBackfillProviderPayload {
    pub entries: Vec<LogEntry>,
    pub truncated: bool,
    pub dropped_line_count: i64,
    pub diagnostics: Vec<SafeDiagnostic>,
    /// Where the Trail-held log ring starts (physical iPhone only); `None` when the source has no
    /// such bound.
    #[serde(default, with = "crate::dates::optional", skip_serializing_if = "Option::is_none")]
    pub coverage_start: Option<SystemTime>,
}

/// A validated finite log backfill bound to the Session that produced it.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogBackfillResult {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub request: LogBackfillRequest,
    pub entries: Vec<LogEntry>,
    pub truncated: bool,
    pub dropped_line_count: i64,
    pub diagnostics: Vec<SafeDiagnostic>,
    #[serde(default, with = "crate::dates::optional", skip_serializing_if = "Option::is_none")]
    pub coverage_start: Option<SystemTime>,
}
