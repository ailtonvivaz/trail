use crate::context::DiagnosticsContext;
use crate::logs::{LogBackfillScope, LogFollowRequest};
use serde::{Deserialize, Serialize};
use std::time::SystemTime;
use trail_base::{DeviceId, TrailError, TrailErrorCode, TrailResult};
use trail_device::SafeDiagnostic;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PerformanceTargetSource {
    ExplicitProcess,
    Application,
    Foreground,
    Unresolved,
}

impl PerformanceTargetSource {
    pub const ALL: [Self; 4] = [Self::ExplicitProcess, Self::Application, Self::Foreground, Self::Unresolved];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ExplicitProcess => "explicit_process",
            Self::Application => "application",
            Self::Foreground => "foreground",
            Self::Unresolved => "unresolved",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

/// Why a sample has no (or partial) observation, as a stable code the Desktop maps to its own text.
/// CLI and MCP show `text`, in English.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PerformanceNote {
    /// The named application has no running process.
    ApplicationNotRunning,
    /// The Session has no selected application and the request named none.
    NoApplicationSelected,
    /// No foreground application process could be found.
    NoForegroundProcess,
    /// The process ended, or the platform could not sample it.
    ProcessUnavailable,
    /// The platform reported neither CPU nor memory for the process.
    MetricsUnavailable,
    /// The platform reported only some of the process metrics.
    MetricsPartial,
}

impl PerformanceNote {
    pub const ALL: [Self; 6] = [
        Self::ApplicationNotRunning,
        Self::NoApplicationSelected,
        Self::NoForegroundProcess,
        Self::ProcessUnavailable,
        Self::MetricsUnavailable,
        Self::MetricsPartial,
    ];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::ApplicationNotRunning => "application_not_running",
            Self::NoApplicationSelected => "no_application_selected",
            Self::NoForegroundProcess => "no_foreground_process",
            Self::ProcessUnavailable => "process_unavailable",
            Self::MetricsUnavailable => "metrics_unavailable",
            Self::MetricsPartial => "metrics_partial",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }

    /// The English text for CLI, MCP and logs.
    pub fn text(self) -> &'static str {
        match self {
            Self::ApplicationNotRunning => "The requested application is not running.",
            Self::NoApplicationSelected => {
                "No application is selected in the Session; name an application or a process."
            }
            Self::NoForegroundProcess => "No foreground application process was available to sample.",
            Self::ProcessUnavailable => "The resolved process ended or could not be sampled.",
            Self::MetricsUnavailable => "The resolved process could not be sampled.",
            Self::MetricsPartial => "Some process metrics were unavailable.",
        }
    }
}

#[non_exhaustive]
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PerformanceSampleRequest {
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "processId", skip_serializing_if = "Option::is_none")]
    pub process_id: Option<i64>,
}

impl PerformanceSampleRequest {
    pub fn new(application_id: Option<String>, process_id: Option<i64>) -> TrailResult<Self> {
        if let Some(application_id) = &application_id {
            LogFollowRequest::new(LogBackfillScope::Application, Some(application_id.clone()), None)?;
        }
        if process_id.is_some_and(|process| process <= 0) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A performance process ID must be positive.",
            )
            .detail("field", "processId"));
        }
        Ok(Self { application_id, process_id })
    }
}

fn is_rate(value: f64) -> bool {
    value.is_finite() && value >= 0.0
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cpu_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub resident_memory_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub memory: Option<PerformanceMemoryMetrics>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub process: Option<PerformanceProcessMetrics>,
    #[serde(rename = "diskIo", skip_serializing_if = "Option::is_none")]
    pub disk_io: Option<PerformanceDiskIOMetrics>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub network: Option<PerformanceNetworkMetrics>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frames: Option<PerformanceFrameMetrics>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub hang: Option<PerformanceHangMetrics>,
}

impl PerformanceMetrics {
    /// The metrics, once their observations are finite and positive.
    pub fn validated(self) -> TrailResult<Self> {
        if !self.cpu_percent.is_none_or(is_rate) || self.resident_memory_bytes == Some(0) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance metrics must be finite positive observations.",
            ));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceMemoryMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub physical_footprint_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub peak_physical_footprint_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub virtual_memory_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub wired_memory_bytes: Option<u64>,
    #[serde(rename = "totalPSSBytes", skip_serializing_if = "Option::is_none")]
    pub total_pss_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub java_heap_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native_heap_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub graphics_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub stack_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub system_bytes: Option<u64>,
}

impl PerformanceMemoryMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        let required_positive = [
            self.physical_footprint_bytes,
            self.peak_physical_footprint_bytes,
            self.virtual_memory_bytes,
            self.total_pss_bytes,
        ];
        let observed_breakdown = [
            self.wired_memory_bytes,
            self.java_heap_bytes,
            self.native_heap_bytes,
            self.graphics_bytes,
            self.code_bytes,
            self.stack_bytes,
            self.system_bytes,
        ];
        let observed = required_positive.iter().chain(&observed_breakdown).any(Option::is_some);
        let peak_covers = self
            .peak_physical_footprint_bytes
            .zip(self.physical_footprint_bytes)
            .is_none_or(|(peak, footprint)| peak >= footprint);
        if !observed || required_positive.contains(&Some(0)) || !peak_covers {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance memory metrics must contain valid observations.",
            )
            .detail("field", "memory"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceProcessMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub thread_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub running_thread_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub file_descriptor_count: Option<i64>,
}

impl PerformanceProcessMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        let observed = self.thread_count.is_some()
            || self.running_thread_count.is_some()
            || self.file_descriptor_count.is_some();
        let running_fits =
            self.running_thread_count.zip(self.thread_count).is_none_or(|(running, threads)| running <= threads);
        if !observed
            || self.thread_count.is_some_and(|count| count <= 0)
            || self.running_thread_count.is_some_and(|count| count < 0)
            || self.file_descriptor_count.is_some_and(|count| count < 0)
            || !running_fits
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance process metrics must contain valid observed counts.",
            )
            .detail("field", "process"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceDiskIOMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub written_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub written_bytes_per_second: Option<f64>,
}

impl PerformanceDiskIOMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        let rates = [self.read_bytes_per_second, self.written_bytes_per_second];
        let observed =
            self.read_bytes.is_some() || self.written_bytes.is_some() || rates.iter().any(Option::is_some);
        if !observed || !rates.into_iter().flatten().all(is_rate) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance disk I/O metrics must contain finite observations.",
            )
            .detail("field", "diskIo"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceNetworkMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub received_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub sent_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub open_socket_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub established_connection_count: Option<i64>,
}

impl PerformanceNetworkMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        let rates = [self.received_bytes_per_second, self.sent_bytes_per_second];
        let observed = rates.iter().any(Option::is_some)
            || self.open_socket_count.is_some()
            || self.established_connection_count.is_some();
        let established_fits = self
            .established_connection_count
            .zip(self.open_socket_count)
            .is_none_or(|(established, open)| established <= open);
        if !observed
            || !rates.into_iter().flatten().all(is_rate)
            || self.open_socket_count.is_some_and(|count| count < 0)
            || self.established_connection_count.is_some_and(|count| count < 0)
            || !established_fits
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance network metrics must contain finite observations.",
            )
            .detail("field", "network"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceFrameMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub jank_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dropped_frame_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_frame_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub p50_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub p90_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub p95_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub p99_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub frame_deadline_milliseconds: Option<f64>,
    #[serde(rename = "refreshRateHz", skip_serializing_if = "Option::is_none")]
    pub refresh_rate_hz: Option<f64>,
}

impl PerformanceFrameMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        let durations = [
            self.p50_milliseconds,
            self.p90_milliseconds,
            self.p95_milliseconds,
            self.p99_milliseconds,
            self.frame_deadline_milliseconds,
            self.refresh_rate_hz,
        ];
        let observed = self.jank_percent.is_some()
            || self.dropped_frame_count.is_some()
            || self.total_frame_count.is_some()
            || durations.iter().any(Option::is_some);
        let percentiles: Vec<f64> =
            [self.p50_milliseconds, self.p90_milliseconds, self.p95_milliseconds, self.p99_milliseconds]
                .into_iter()
                .flatten()
                .collect();
        let dropped_fits =
            self.dropped_frame_count.zip(self.total_frame_count).is_none_or(|(dropped, total)| dropped <= total);
        if !observed
            || !self.jank_percent.is_none_or(|jank| jank.is_finite() && (0.0..=100.0).contains(&jank))
            || self.dropped_frame_count.is_some_and(|count| count < 0)
            || self.total_frame_count.is_some_and(|count| count <= 0)
            || !dropped_fits
            || !durations.into_iter().flatten().all(|value| value.is_finite() && value > 0.0)
            || !percentiles.windows(2).all(|pair| pair[0] <= pair[1])
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance frame metrics must contain valid observations.",
            )
            .detail("field", "frames"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum PerformanceHangState {
    Responsive,
    Stale,
    Hung,
}

impl PerformanceHangState {
    pub const ALL: [Self; 3] = [Self::Responsive, Self::Stale, Self::Hung];

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Responsive => "responsive",
            Self::Stale => "stale",
            Self::Hung => "hung",
        }
    }

    pub fn from_raw(raw: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|value| value.as_str() == raw)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceHangMetrics {
    pub state: PerformanceHangState,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub observed_stall_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason_code: Option<String>,
}

impl PerformanceHangMetrics {
    pub fn validated(self) -> TrailResult<Self> {
        if !self.observed_stall_milliseconds.is_none_or(is_rate)
            || !self.reason_code.as_deref().is_none_or(|code| !code.is_empty() && code == code.trim())
        {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "Performance hang metrics must contain valid observations.",
            )
            .detail("field", "hang"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceSample {
    #[serde(rename = "deviceId")]
    pub device_id: DeviceId,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    #[serde(with = "crate::dates")]
    pub captured_at: SystemTime,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "selectedProcessId", skip_serializing_if = "Option::is_none")]
    pub selected_process_id: Option<i64>,
    pub target_source: PerformanceTargetSource,
    pub metrics: PerformanceMetrics,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note_code: Option<PerformanceNote>,
    pub diagnostics: Vec<SafeDiagnostic>,
}

impl PerformanceSample {
    /// A sample of the Session of `context`, without a note or diagnostics.
    pub fn new(
        context: &dyn DiagnosticsContext,
        captured_at: SystemTime,
        application_id: Option<String>,
        selected_process_id: Option<i64>,
        target_source: PerformanceTargetSource,
        metrics: PerformanceMetrics,
    ) -> Self {
        Self {
            device_id: context.device_id().clone(),
            session_id: context.session_id().to_owned(),
            generation: context.generation(),
            captured_at,
            application_id,
            selected_process_id,
            target_source,
            metrics,
            note_code: None,
            diagnostics: Vec::new(),
        }
    }

    /// The English text of `note_code`.
    pub fn note(&self) -> Option<&'static str> {
        self.note_code.map(PerformanceNote::text)
    }
}
