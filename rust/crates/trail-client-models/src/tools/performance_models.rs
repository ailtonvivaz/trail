//! Performance samples.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::{ResponseMetadata, SafeDiagnostic, Timestamp, TrailClientError};
use crate::{invalid_output, is_canonical_identifier, wire_metadata};

crate::wire_enum! {
    PerformanceTargetSource {
        ExplicitProcess => "explicit_process",
        Application => "application",
        Foreground => "foreground",
        Unresolved => "unresolved",
    }
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceMetrics {
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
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

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceDiskIOMetrics {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub read_bytes: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub written_bytes: Option<u64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub read_bytes_per_second: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub written_bytes_per_second: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceNetworkMetrics {
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub received_bytes_per_second: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub sent_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub open_socket_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub established_connection_count: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceFrameMetrics {
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub jank_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dropped_frame_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_frame_count: Option<i64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub p50_milliseconds: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub p90_milliseconds: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub p95_milliseconds: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub p99_milliseconds: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub frame_deadline_milliseconds: Option<f64>,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub refresh_rate_hz: Option<f64>,
}

crate::wire_enum! {
    PerformanceHangState {
        Responsive => "responsive",
        Stale => "stale",
        Hung => "hung",
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceHangMetrics {
    pub state: PerformanceHangState,
    #[serde(
        skip_serializing_if = "Option::is_none",
        serialize_with = "crate::numbers"
    )]
    pub observed_stall_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason_code: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceSample {
    #[serde(rename = "deviceId")]
    pub device_id: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub generation: u64,
    pub captured_at: Timestamp,
    #[serde(rename = "applicationId", skip_serializing_if = "Option::is_none")]
    pub application_id: Option<String>,
    #[serde(rename = "selectedProcessId", skip_serializing_if = "Option::is_none")]
    pub selected_process_id: Option<i64>,
    pub target_source: PerformanceTargetSource,
    pub metrics: PerformanceMetrics,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    /// Stable code behind `note`: clients map it to their own text and show `note` only for a
    /// code they do not know.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub note_code: Option<String>,
    pub diagnostics: Vec<SafeDiagnostic>,
    pub metadata: ResponseMetadata,
}

// --- Wire ---

impl TryFrom<api::PerformanceSampleResponse> for PerformanceSample {
    type Error = TrailClientError;

    /// Of the metrics, a client reads the CPU share and the resident memory.
    fn try_from(source: api::PerformanceSampleResponse) -> Result<Self, TrailClientError> {
        let invalid = || invalid_output("performanceSample.response");
        let generation = u64::try_from(source.generation).ok().filter(|v| *v > 0);
        let target_source = PerformanceTargetSource::from_raw(source.target_source.as_str());
        let (Some(generation), Some(target_source)) = (generation, target_source) else {
            return Err(invalid());
        };
        let metrics = &source.metrics;
        if !is_canonical_identifier(&source.device_id)
            || source.session_id.is_empty()
            || source
                .application_id
                .as_ref()
                .is_some_and(|v| v.is_empty() || v.len() > 255)
            || source.selected_process_id.is_some_and(|v| v <= 0)
            || metrics
                .cpu_percent
                .is_some_and(|v| !(v.is_finite() && v >= 0.0))
            || metrics.resident_memory_bytes.is_some_and(|v| v <= 0)
            || source
                .note
                .as_ref()
                .is_some_and(|v| v.is_empty() || v.len() > 4096)
            || source.metadata.correlation_id.is_empty()
        {
            return Err(invalid());
        }
        Ok(Self {
            captured_at: Timestamp::parse(&source.captured_at).ok_or_else(invalid)?,
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            application_id: source.application_id,
            selected_process_id: source.selected_process_id,
            target_source,
            metrics: PerformanceMetrics {
                cpu_percent: source.metrics.cpu_percent,
                resident_memory_bytes: source
                    .metrics
                    .resident_memory_bytes
                    .and_then(|v| u64::try_from(v).ok()),
                ..PerformanceMetrics::default()
            },
            note: source.note,
            note_code: source.note_code.map(|code| code.as_str().to_owned()),
            diagnostics: Vec::new(),
            metadata: wire_metadata(source.metadata),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_sample_is_read_from_the_wire_and_checked() {
        let wire: api::PerformanceSampleResponse = serde_json::from_value(json!({
            "deviceId": "ios-simulator:fixture", "sessionId": "session", "generation": 2,
            "capturedAt": "2026-01-02T03:04:05Z", "targetSource": "foreground",
            "metrics": {"cpuPercent": 12.0, "residentMemoryBytes": 1024},
            "noteCode": "no_foreground_process",
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let sample = PerformanceSample::try_from(wire.clone()).unwrap();
        assert_eq!(
            serde_json::to_string(&sample).unwrap(),
            r#"{"deviceId":"ios-simulator:fixture","sessionId":"session","generation":2,"capturedAt":"2026-01-02T03:04:05Z","targetSource":"foreground","metrics":{"cpuPercent":12,"residentMemoryBytes":1024},"noteCode":"no_foreground_process","diagnostics":[],"metadata":{"protocolVersion":{"major":0,"minor":5},"correlationId":"c"}}"#
        );

        let mut broken = wire;
        broken.metrics.resident_memory_bytes = Some(0);
        let error = PerformanceSample::try_from(broken).unwrap_err();
        assert_eq!(error.detail("field"), Some("performanceSample.response"));
    }

    #[test]
    fn metric_keys_keep_their_spelling() {
        let metrics = PerformanceMetrics {
            disk_io: Some(PerformanceDiskIOMetrics::default()),
            memory: Some(PerformanceMemoryMetrics {
                total_pss_bytes: Some(1),
                ..Default::default()
            }),
            frames: Some(PerformanceFrameMetrics {
                p50_milliseconds: Some(16.0),
                refresh_rate_hz: Some(60.0),
                ..Default::default()
            }),
            ..Default::default()
        };
        assert_eq!(
            serde_json::to_string(&metrics).unwrap(),
            r#"{"memory":{"totalPSSBytes":1},"diskIo":{},"frames":{"p50Milliseconds":16,"refreshRateHz":60}}"#
        );
    }
}
