//! Performance samples.

use serde::{Deserialize, Serialize};
use trail_api as api;

use crate::basics::safe_diagnostic;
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
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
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
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub read_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub written_bytes_per_second: Option<f64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceNetworkMetrics {
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub received_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub sent_bytes_per_second: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub open_socket_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub established_connection_count: Option<i64>,
}

#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PerformanceFrameMetrics {
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub jank_percent: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub dropped_frame_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub total_frame_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub p50_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub p90_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub p95_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub p99_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
    pub frame_deadline_milliseconds: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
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
    #[serde(skip_serializing_if = "Option::is_none", serialize_with = "crate::numbers")]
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

fn invalid_sample() -> TrailClientError {
    invalid_output("performanceSample.response")
}

fn count(value: Option<i64>, minimum: i64) -> Result<Option<i64>, TrailClientError> {
    if value.is_some_and(|v| v < minimum) {
        return Err(invalid_sample());
    }
    Ok(value)
}

fn bytes(value: Option<i64>, minimum: i64) -> Result<Option<u64>, TrailClientError> {
    count(value, minimum)?.map(u64::try_from).transpose().map_err(|_| invalid_sample())
}

fn nonnegative(value: Option<f64>) -> Result<Option<f64>, TrailClientError> {
    if value.is_some_and(|v| !v.is_finite() || v < 0.0) {
        return Err(invalid_sample());
    }
    Ok(value)
}

fn positive(value: Option<f64>) -> Result<Option<f64>, TrailClientError> {
    if value == Some(0.0) {
        return Err(invalid_sample());
    }
    nonnegative(value)
}

fn rate(value: Option<f64>) -> Result<Option<f64>, TrailClientError> {
    if value.is_some_and(|v| v >= i64::MAX as f64) {
        return Err(invalid_sample());
    }
    nonnegative(value)
}

fn fits(part: Option<i64>, total: Option<i64>) -> bool {
    part.zip(total).is_none_or(|(part, total)| part <= total)
}

fn memory(source: api::PerformanceMemoryMetrics) -> Result<PerformanceMemoryMetrics, TrailClientError> {
    if !fits(source.physical_footprint_bytes, source.peak_physical_footprint_bytes) {
        return Err(invalid_sample());
    }
    Ok(PerformanceMemoryMetrics {
        physical_footprint_bytes: bytes(source.physical_footprint_bytes, 1)?,
        peak_physical_footprint_bytes: bytes(source.peak_physical_footprint_bytes, 1)?,
        virtual_memory_bytes: bytes(source.virtual_memory_bytes, 1)?,
        wired_memory_bytes: bytes(source.wired_memory_bytes, 0)?,
        total_pss_bytes: bytes(source.total_pss_bytes, 1)?,
        java_heap_bytes: bytes(source.java_heap_bytes, 0)?,
        native_heap_bytes: bytes(source.native_heap_bytes, 0)?,
        graphics_bytes: bytes(source.graphics_bytes, 0)?,
        code_bytes: bytes(source.code_bytes, 0)?,
        stack_bytes: bytes(source.stack_bytes, 0)?,
        system_bytes: bytes(source.system_bytes, 0)?,
    })
}

fn process(source: api::PerformanceProcessMetrics) -> Result<PerformanceProcessMetrics, TrailClientError> {
    if !fits(source.running_thread_count, source.thread_count) {
        return Err(invalid_sample());
    }
    Ok(PerformanceProcessMetrics {
        thread_count: count(source.thread_count, 1)?,
        running_thread_count: count(source.running_thread_count, 0)?,
        file_descriptor_count: count(source.file_descriptor_count, 0)?,
    })
}

fn disk_io(source: api::PerformanceDiskIOMetrics) -> Result<PerformanceDiskIOMetrics, TrailClientError> {
    Ok(PerformanceDiskIOMetrics {
        read_bytes: bytes(source.read_bytes, 0)?,
        written_bytes: bytes(source.written_bytes, 0)?,
        read_bytes_per_second: rate(source.read_bytes_per_second)?,
        written_bytes_per_second: rate(source.written_bytes_per_second)?,
    })
}

fn network(source: api::PerformanceNetworkMetrics) -> Result<PerformanceNetworkMetrics, TrailClientError> {
    if !fits(source.established_connection_count, source.open_socket_count) {
        return Err(invalid_sample());
    }
    Ok(PerformanceNetworkMetrics {
        received_bytes_per_second: rate(source.received_bytes_per_second)?,
        sent_bytes_per_second: rate(source.sent_bytes_per_second)?,
        open_socket_count: count(source.open_socket_count, 0)?,
        established_connection_count: count(source.established_connection_count, 0)?,
    })
}

fn frames(source: api::PerformanceFrameMetrics) -> Result<PerformanceFrameMetrics, TrailClientError> {
    let percentiles =
        [source.p50_milliseconds, source.p90_milliseconds, source.p95_milliseconds, source.p99_milliseconds];
    if source.jank_percent.is_some_and(|v| !(0.0..=100.0).contains(&v))
        || !fits(source.dropped_frame_count, source.total_frame_count)
        || !percentiles.into_iter().flatten().is_sorted()
    {
        return Err(invalid_sample());
    }
    Ok(PerformanceFrameMetrics {
        jank_percent: source.jank_percent,
        dropped_frame_count: count(source.dropped_frame_count, 0)?,
        total_frame_count: count(source.total_frame_count, 1)?,
        p50_milliseconds: positive(source.p50_milliseconds)?,
        p90_milliseconds: positive(source.p90_milliseconds)?,
        p95_milliseconds: positive(source.p95_milliseconds)?,
        p99_milliseconds: positive(source.p99_milliseconds)?,
        frame_deadline_milliseconds: positive(source.frame_deadline_milliseconds)?,
        refresh_rate_hz: positive(source.refresh_rate_hz)?,
    })
}

fn hang(source: api::PerformanceHangMetrics) -> Result<PerformanceHangMetrics, TrailClientError> {
    if source.reason_code.as_ref().is_some_and(|v| v.is_empty() || v.len() > 256) {
        return Err(invalid_sample());
    }
    Ok(PerformanceHangMetrics {
        state: PerformanceHangState::from_raw(source.state.as_str()).ok_or_else(invalid_sample)?,
        observed_stall_milliseconds: nonnegative(source.observed_stall_milliseconds)?,
        reason_code: source.reason_code,
    })
}

fn diagnostic(source: api::SafeDiagnostic) -> Result<SafeDiagnostic, TrailClientError> {
    let diagnostic = safe_diagnostic(source);
    if diagnostic.code.is_empty() || diagnostic.message.is_empty() || diagnostic.fields.iter().any(|f| f.key.is_empty())
    {
        return Err(invalid_sample());
    }
    Ok(diagnostic)
}

impl TryFrom<api::PerformanceSampleResponse> for PerformanceSample {
    type Error = TrailClientError;

    fn try_from(source: api::PerformanceSampleResponse) -> Result<Self, TrailClientError> {
        let generation = u64::try_from(source.generation).ok().filter(|v| *v > 0);
        let target_source = PerformanceTargetSource::from_raw(source.target_source.as_str());
        let (Some(generation), Some(target_source)) = (generation, target_source) else {
            return Err(invalid_sample());
        };
        let metrics = source.metrics;
        if !is_canonical_identifier(&source.device_id)
            || source.session_id.is_empty()
            || source.application_id.as_ref().is_some_and(|v| v.is_empty() || v.len() > 255)
            || source.selected_process_id.is_some_and(|v| v <= 0)
            || source.note.as_ref().is_some_and(|v| v.is_empty() || v.len() > 4096)
            || source.metadata.correlation_id.is_empty()
        {
            return Err(invalid_sample());
        }
        Ok(Self {
            captured_at: Timestamp::parse(&source.captured_at).ok_or_else(invalid_sample)?,
            device_id: source.device_id,
            session_id: source.session_id,
            generation,
            application_id: source.application_id,
            selected_process_id: source.selected_process_id,
            target_source,
            metrics: PerformanceMetrics {
                cpu_percent: nonnegative(metrics.cpu_percent)?,
                resident_memory_bytes: bytes(metrics.resident_memory_bytes, 1)?,
                memory: metrics.memory.map(memory).transpose()?,
                process: metrics.process.map(process).transpose()?,
                disk_io: metrics.disk_io.map(disk_io).transpose()?,
                network: metrics.network.map(network).transpose()?,
                frames: metrics.frames.map(frames).transpose()?,
                hang: metrics.hang.map(hang).transpose()?,
            },
            note: source.note,
            note_code: source.note_code.map(|code| code.as_str().to_owned()),
            diagnostics: source
                .diagnostics
                .unwrap_or_default()
                .into_iter()
                .map(diagnostic)
                .collect::<Result<_, _>>()?,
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
    fn a_sample_preserves_all_metrics_and_diagnostic_fields() {
        let expected = json!({
            "deviceId": "ios-simulator:fixture", "sessionId": "session", "generation": 2,
            "capturedAt": "2026-01-02T03:04:05Z", "targetSource": "application",
            "applicationId": "com.example.app", "selectedProcessId": 42,
            "metrics": {
                "cpuPercent": 125.5, "residentMemoryBytes": 1024,
                "memory": {
                    "physicalFootprintBytes": 101, "peakPhysicalFootprintBytes": 102,
                    "virtualMemoryBytes": 103, "wiredMemoryBytes": 0, "totalPSSBytes": 104,
                    "javaHeapBytes": 105, "nativeHeapBytes": 106, "graphicsBytes": 107,
                    "codeBytes": 108, "stackBytes": 109, "systemBytes": 110
                },
                "process": {"threadCount": 4, "runningThreadCount": 0, "fileDescriptorCount": 0},
                "diskIo": {
                    "readBytes": 0, "writtenBytes": 200,
                    "readBytesPerSecond": 0, "writtenBytesPerSecond": 20.5
                },
                "network": {
                    "receivedBytesPerSecond": 21.5, "sentBytesPerSecond": 22.5,
                    "openSocketCount": 2, "establishedConnectionCount": 0
                },
                "frames": {
                    "jankPercent": 100, "droppedFrameCount": 0, "totalFrameCount": 10,
                    "p50Milliseconds": 17.5, "p90Milliseconds": 18.5, "p95Milliseconds": 19.5,
                    "p99Milliseconds": 20.5, "frameDeadlineMilliseconds": 16.7, "refreshRateHz": 60
                },
                "hang": {"state": "stale", "observedStallMilliseconds": 0, "reasonCode": "stale_sample"}
            },
            "diagnostics": [{"code": "partial", "message": "Partial sample.",
                "fields": [{"key": "source", "value": "process"}]}],
            "note": "Some metrics are unavailable.", "noteCode": "metrics_partial",
            "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        });
        let wire: api::PerformanceSampleResponse = serde_json::from_value(expected.clone()).unwrap();
        let sample = PerformanceSample::try_from(wire).unwrap();
        assert_eq!(serde_json::to_value(sample).unwrap(), expected);
    }

    #[test]
    fn a_sample_rejects_invalid_metric_values_and_diagnostics() {
        let wire: api::PerformanceSampleResponse = serde_json::from_value(json!({
            "deviceId": "ios-simulator:fixture", "sessionId": "session", "generation": 2,
            "capturedAt": "2026-01-02T03:04:05Z", "targetSource": "foreground",
            "metrics": {}, "metadata": {"protocolVersion": {"major": 0, "minor": 5}, "correlationId": "c"}
        }))
        .unwrap();
        let reject = |sample: api::PerformanceSampleResponse| {
            let error = PerformanceSample::try_from(sample).unwrap_err();
            assert_eq!(error.detail("field"), Some("performanceSample.response"));
        };
        for metrics in [
            json!({"memory": {"totalPSSBytes": 0}}),
            json!({"memory": {"wiredMemoryBytes": -1}}),
            json!({"memory": {"physicalFootprintBytes": 2, "peakPhysicalFootprintBytes": 1}}),
            json!({"process": {"threadCount": 0}}),
            json!({"process": {"threadCount": 1, "runningThreadCount": 2}}),
            json!({"process": {"runningThreadCount": -1}}),
            json!({"process": {"fileDescriptorCount": -1}}),
            json!({"diskIo": {"readBytes": -1}}),
            json!({"diskIo": {"writtenBytesPerSecond": -0.1}}),
            json!({"diskIo": {"readBytesPerSecond": i64::MAX as f64}}),
            json!({"network": {"openSocketCount": -1}}),
            json!({"network": {"openSocketCount": 0, "establishedConnectionCount": 1}}),
            json!({"frames": {"jankPercent": 100.1}}),
            json!({"frames": {"totalFrameCount": 0}}),
            json!({"frames": {"totalFrameCount": 1, "droppedFrameCount": 2}}),
            json!({"frames": {"p50Milliseconds": 8, "p99Milliseconds": 7}}),
            json!({"frames": {"refreshRateHz": 0}}),
            json!({"hang": {"state": "hung", "reasonCode": ""}}),
            json!({"hang": {"state": "hung", "reasonCode": "a".repeat(257)}}),
            json!({"hang": {"state": "hung", "observedStallMilliseconds": -1}}),
        ] {
            reject(api::PerformanceSampleResponse {
                metrics: serde_json::from_value(metrics).unwrap(),
                ..wire.clone()
            });
        }
        for diagnostic in [
            json!({"code": "", "message": "Partial sample."}),
            json!({"code": "partial", "message": ""}),
            json!({"code": "partial", "message": "Partial sample.", "fields": [{"key": "", "value": ""}]}),
        ] {
            reject(api::PerformanceSampleResponse {
                diagnostics: Some(vec![serde_json::from_value(diagnostic).unwrap()]),
                ..wire.clone()
            });
        }
        for rate in [f64::INFINITY, f64::NAN] {
            let mut sample = wire.clone();
            let mut network: api::PerformanceNetworkMetrics = serde_json::from_value(json!({})).unwrap();
            network.received_bytes_per_second = Some(rate);
            sample.metrics.network = Some(network);
            reject(sample);
        }
    }

    #[test]
    fn metric_keys_keep_their_spelling() {
        let metrics = PerformanceMetrics {
            disk_io: Some(PerformanceDiskIOMetrics::default()),
            memory: Some(PerformanceMemoryMetrics { total_pss_bytes: Some(1), ..Default::default() }),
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
