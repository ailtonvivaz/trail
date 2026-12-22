//! Performance samples.

use trail_api as api;
use trail_base::TrailResult;
use trail_diagnostics::{
    PerformanceDiskIOMetrics, PerformanceFrameMetrics, PerformanceHangMetrics,
    PerformanceHangState, PerformanceMemoryMetrics, PerformanceNetworkMetrics, PerformanceNote,
    PerformanceProcessMetrics, PerformanceSample, PerformanceTargetSource,
};

use crate::core::{diagnostic, exact_int, metadata, wire_date};

same_names!(fn target_source(PerformanceTargetSource) -> api::PerformanceTargetSource {
    ExplicitProcess, Application, Foreground, Unresolved,
});
same_names!(fn note_code(PerformanceNote) -> api::PerformanceNoteCode {
    ApplicationNotRunning, NoApplicationSelected, NoForegroundProcess, ProcessUnavailable,
    MetricsUnavailable, MetricsPartial,
});
same_names!(fn hang_state(PerformanceHangState) -> api::PerformanceHangState {
    Responsive, Stale, Hung,
});

fn counter(value: Option<u64>, field: &str) -> TrailResult<Option<i64>> {
    value.map(|value| exact_int(value, field)).transpose()
}

pub fn performance_sample(
    source: &PerformanceSample,
    correlation_id: &str,
    version: api::ProtocolVersion,
) -> TrailResult<api::PerformanceSampleResponse> {
    let metrics = &source.metrics;
    Ok(api::PerformanceSampleResponse {
        device_id: source.device_id.as_str().to_owned(),
        session_id: source.session_id.clone(),
        generation: exact_int(source.generation, "generation")?,
        captured_at: wire_date(source.captured_at.into()),
        application_id: source.application_id.clone(),
        selected_process_id: source.selected_process_id,
        target_source: target_source(source.target_source),
        metrics: api::PerformanceMetrics {
            cpu_percent: metrics.cpu_percent,
            resident_memory_bytes: counter(metrics.resident_memory_bytes, "residentMemoryBytes")?,
            memory: metrics.memory.as_ref().map(memory).transpose()?,
            process: metrics.process.as_ref().map(process),
            disk_io: metrics.disk_io.as_ref().map(disk_io).transpose()?,
            network: metrics.network.as_ref().map(network),
            frames: metrics.frames.as_ref().map(frames),
            hang: metrics.hang.as_ref().map(hang),
        },
        note: source.note().map(str::to_owned),
        note_code: source.note_code.map(note_code),
        diagnostics: (!source.diagnostics.is_empty())
            .then(|| source.diagnostics.iter().map(diagnostic).collect()),
        metadata: metadata(correlation_id, version),
    })
}

fn memory(source: &PerformanceMemoryMetrics) -> TrailResult<api::PerformanceMemoryMetrics> {
    Ok(api::PerformanceMemoryMetrics {
        physical_footprint_bytes: counter(
            source.physical_footprint_bytes,
            "physicalFootprintBytes",
        )?,
        peak_physical_footprint_bytes: counter(
            source.peak_physical_footprint_bytes,
            "peakPhysicalFootprintBytes",
        )?,
        virtual_memory_bytes: counter(source.virtual_memory_bytes, "virtualMemoryBytes")?,
        wired_memory_bytes: counter(source.wired_memory_bytes, "wiredMemoryBytes")?,
        total_pss_bytes: counter(source.total_pss_bytes, "totalPSSBytes")?,
        java_heap_bytes: counter(source.java_heap_bytes, "javaHeapBytes")?,
        native_heap_bytes: counter(source.native_heap_bytes, "nativeHeapBytes")?,
        graphics_bytes: counter(source.graphics_bytes, "graphicsBytes")?,
        code_bytes: counter(source.code_bytes, "codeBytes")?,
        stack_bytes: counter(source.stack_bytes, "stackBytes")?,
        system_bytes: counter(source.system_bytes, "systemBytes")?,
    })
}

fn process(source: &PerformanceProcessMetrics) -> api::PerformanceProcessMetrics {
    api::PerformanceProcessMetrics {
        thread_count: source.thread_count,
        running_thread_count: source.running_thread_count,
        file_descriptor_count: source.file_descriptor_count,
    }
}

fn disk_io(source: &PerformanceDiskIOMetrics) -> TrailResult<api::PerformanceDiskIOMetrics> {
    Ok(api::PerformanceDiskIOMetrics {
        read_bytes: counter(source.read_bytes, "readBytes")?,
        written_bytes: counter(source.written_bytes, "writtenBytes")?,
        read_bytes_per_second: source.read_bytes_per_second,
        written_bytes_per_second: source.written_bytes_per_second,
    })
}

fn network(source: &PerformanceNetworkMetrics) -> api::PerformanceNetworkMetrics {
    api::PerformanceNetworkMetrics {
        received_bytes_per_second: source.received_bytes_per_second,
        sent_bytes_per_second: source.sent_bytes_per_second,
        open_socket_count: source.open_socket_count,
        established_connection_count: source.established_connection_count,
    }
}

fn frames(source: &PerformanceFrameMetrics) -> api::PerformanceFrameMetrics {
    api::PerformanceFrameMetrics {
        jank_percent: source.jank_percent,
        dropped_frame_count: source.dropped_frame_count,
        total_frame_count: source.total_frame_count,
        p50_milliseconds: source.p50_milliseconds,
        p90_milliseconds: source.p90_milliseconds,
        p95_milliseconds: source.p95_milliseconds,
        p99_milliseconds: source.p99_milliseconds,
        frame_deadline_milliseconds: source.frame_deadline_milliseconds,
        refresh_rate_hz: source.refresh_rate_hz,
    }
}

fn hang(source: &PerformanceHangMetrics) -> api::PerformanceHangMetrics {
    api::PerformanceHangMetrics {
        state: hang_state(source.state),
        observed_stall_milliseconds: source.observed_stall_milliseconds,
        reason_code: source.reason_code.clone(),
    }
}
