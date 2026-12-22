use trail_base::{DeviceId, DeviceNamespace, TrailErrorCode};
use trail_diagnostics::*;

fn application(id: &str) -> Option<String> {
    Some(id.to_owned())
}

fn backfill(scope: LogBackfillScope, id: Option<&str>) -> Result<LogBackfillRequest, trail_base::TrailError> {
    LogBackfillRequest::with_defaults(scope, id.map(str::to_owned))
}

#[test]
fn a_backfill_request_has_bounded_defaults_and_scope_specific_identity() {
    let device = backfill(LogBackfillScope::Device, None).unwrap();
    assert_eq!(device.application_id, None);
    assert_eq!(device.limit, LogBackfillLimits::DEFAULT_LIMIT);
    assert_eq!(device.lookback_seconds, LogBackfillLimits::DEFAULT_LOOKBACK_SECONDS);
    let sample = LogBackfillRequest::new(
        LogBackfillScope::Application,
        application("com.example.SampleApp"),
        LogBackfillLimits::MAXIMUM_LIMIT,
        LogBackfillLimits::MAXIMUM_LOOKBACK_SECONDS,
        None,
    )
    .unwrap();
    assert_eq!(sample.application_id.as_deref(), Some("com.example.SampleApp"));
    assert!(backfill(LogBackfillScope::Device, Some("com.example.app")).is_err());
    assert!(backfill(LogBackfillScope::Application, None).is_err());
    assert!(backfill(LogBackfillScope::Application, Some("com..example")).is_err());
    assert!(backfill(LogBackfillScope::Application, Some(" com.example.app")).is_err());
}

#[test]
fn logs_follow_and_performance_accept_interior_underscores() {
    for id in ["com.example_app.release", "com.example_.release_"] {
        assert_eq!(backfill(LogBackfillScope::Application, Some(id)).unwrap().application_id.as_deref(), Some(id));
        let follow = LogFollowRequest::new(LogBackfillScope::Application, application(id), None).unwrap();
        assert_eq!(follow.application_id.as_deref(), Some(id));
        assert_eq!(PerformanceSampleRequest::new(application(id), None).unwrap().application_id.as_deref(), Some(id));
    }
}

#[test]
fn logs_follow_and_performance_reject_injection_and_invalid_labels() {
    let oversized = "a".repeat(LogBackfillLimits::MAXIMUM_APPLICATION_ID_BYTES + 1);
    for id in [
        "com.example;id",
        "com.example$(id)",
        "com.example app",
        "com..example",
        "com._example",
        "com.example-",
        oversized.as_str(),
    ] {
        assert!(backfill(LogBackfillScope::Application, Some(id)).is_err(), "{id}");
        assert!(LogFollowRequest::new(LogBackfillScope::Application, application(id), None).is_err(), "{id}");
        assert!(PerformanceSampleRequest::new(application(id), None).is_err(), "{id}");
    }
    let maximum = "a".repeat(LogBackfillLimits::MAXIMUM_APPLICATION_ID_BYTES);
    assert!(backfill(LogBackfillScope::Application, Some(&maximum)).is_ok());
}

#[test]
fn a_request_rejects_values_outside_the_bounds() {
    let request = |limit, lookback| LogBackfillRequest::new(LogBackfillScope::Device, None, limit, lookback, None);
    assert!(request(0, 30).is_err());
    assert!(request(LogBackfillLimits::MAXIMUM_LIMIT + 1, 30).is_err());
    assert!(request(1, 0).is_err());
    assert!(request(1, LogBackfillLimits::MAXIMUM_LOOKBACK_SECONDS + 1).is_err());
}

#[test]
fn javascript_logs_need_an_application() {
    let error = LogFollowRequest::new(LogBackfillScope::Device, None, Some(LogSource::Javascript)).unwrap_err();
    assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    assert_eq!(error.detail_value("field"), Some("source"));
}

#[test]
fn a_decoded_request_takes_defaults_and_stays_validated() {
    let request: LogBackfillRequest = serde_json::from_str(r#"{"scope":"device"}"#).unwrap();
    assert_eq!((request.limit, request.lookback_seconds), (200, 30));
    assert!(serde_json::from_str::<LogBackfillRequest>(r#"{"scope":"device","limit":0}"#).is_err());
    assert_eq!(serde_json::to_string(&request).unwrap(), r#"{"scope":"device","limit":200,"lookbackSeconds":30}"#);
}

#[test]
fn a_log_entry_keeps_the_wire_keys_and_defaults_to_the_system_source() {
    let entry: LogEntry =
        serde_json::from_str(r#"{"raw":"r","severity":"info","message":"m","processId":1}"#).unwrap();
    assert_eq!((entry.source, entry.process_id), (LogSource::System, Some(1)));
    assert_eq!(
        serde_json::to_string(&entry).unwrap(),
        r#"{"raw":"r","severity":"info","message":"m","processId":1,"source":"system"}"#
    );
}

#[test]
fn a_log_archive_export_needs_an_absolute_directory_and_a_positive_lookback() {
    let temporary = std::env::temp_dir().to_string_lossy().into_owned();
    assert!(LogArchiveExportRequest::new(None, temporary.clone()).is_ok());
    assert!(LogArchiveExportRequest::new(Some(0), temporary).is_err());
    assert!(LogArchiveExportRequest::new(None, "relative/folder").is_err());
}

#[test]
fn rich_metrics_round_trip_without_synthesizing_absent_families() {
    let metrics = PerformanceMetrics {
        cpu_percent: Some(212.5),
        resident_memory_bytes: Some(512 * 1_024 * 1_024),
        memory: Some(
            PerformanceMemoryMetrics {
                physical_footprint_bytes: Some(480 * 1_024 * 1_024),
                peak_physical_footprint_bytes: Some(600 * 1_024 * 1_024),
                virtual_memory_bytes: Some(4 * 1_024 * 1_024 * 1_024),
                wired_memory_bytes: Some(32 * 1_024 * 1_024),
                ..Default::default()
            }
            .validated()
            .unwrap(),
        ),
        process: Some(PerformanceProcessMetrics {
            thread_count: Some(42),
            running_thread_count: Some(3),
            file_descriptor_count: Some(128),
        }),
        disk_io: Some(PerformanceDiskIOMetrics {
            read_bytes: Some(1_000),
            written_bytes: Some(2_000),
            read_bytes_per_second: Some(0.0),
            written_bytes_per_second: Some(123.5),
        }),
        network: Some(PerformanceNetworkMetrics {
            open_socket_count: Some(8),
            established_connection_count: Some(3),
            ..Default::default()
        }),
        frames: Some(PerformanceFrameMetrics {
            jank_percent: Some(0.0),
            dropped_frame_count: Some(0),
            total_frame_count: Some(120),
            p50_milliseconds: Some(8.0),
            p90_milliseconds: Some(12.0),
            p95_milliseconds: Some(16.0),
            p99_milliseconds: Some(24.0),
            ..Default::default()
        }),
        hang: None,
    }
    .validated()
    .unwrap();
    let json = serde_json::to_value(&metrics).unwrap();
    assert!(json.get("diskIo").is_some());
    assert!(json.get("hang").is_none());
    assert_eq!(serde_json::from_value::<PerformanceMetrics>(json).unwrap(), metrics);
}

#[test]
fn observed_zeros_are_valid_and_empty_metrics_are_rejected() {
    let disk = PerformanceDiskIOMetrics {
        read_bytes: Some(0),
        written_bytes: Some(0),
        read_bytes_per_second: Some(0.0),
        written_bytes_per_second: Some(0.0),
    };
    assert!(disk.validated().is_ok());
    let network = PerformanceNetworkMetrics {
        received_bytes_per_second: Some(0.0),
        sent_bytes_per_second: Some(0.0),
        open_socket_count: Some(0),
        established_connection_count: Some(0),
    };
    assert!(network.validated().is_ok());
    let process = PerformanceProcessMetrics {
        thread_count: Some(4),
        running_thread_count: Some(0),
        file_descriptor_count: Some(0),
    };
    assert!(process.validated().is_ok());
    assert!(PerformanceMemoryMetrics::default().validated().is_err());
    assert!(PerformanceProcessMetrics::default().validated().is_err());
    assert!(PerformanceDiskIOMetrics::default().validated().is_err());
    assert!(PerformanceNetworkMetrics::default().validated().is_err());
    assert!(PerformanceFrameMetrics::default().validated().is_err());
}

#[test]
fn inconsistent_observations_are_rejected() {
    let process = PerformanceProcessMetrics {
        thread_count: Some(2),
        running_thread_count: Some(3),
        ..Default::default()
    };
    assert!(process.validated().is_err());
    let dropped = PerformanceFrameMetrics {
        dropped_frame_count: Some(11),
        total_frame_count: Some(10),
        ..Default::default()
    };
    assert!(dropped.validated().is_err());
    let unordered = PerformanceFrameMetrics {
        total_frame_count: Some(10),
        p50_milliseconds: Some(20.0),
        p90_milliseconds: Some(10.0),
        ..Default::default()
    };
    assert!(unordered.validated().is_err());
}

#[test]
fn app_data_rejects_paths_outside_the_container_and_bounds_pages() {
    for source in ["/tmp/data", "../data", "Library/../data", "Library//data", "."] {
        assert!(AppDataReadContentRequest::new("com.example.app", source).is_err(), "{source}");
    }
    let table = |offset, limit| {
        AppDataReadTableRequest::new("com.example.app", "Library/data.sqlite", "items", offset, limit, false)
    };
    assert!(table(0, AppDataLimits::DEFAULT_PAGE_LIMIT).is_ok());
    assert!(table(-1, AppDataLimits::DEFAULT_PAGE_LIMIT).is_err());
    assert!(table(0, AppDataLimits::MAXIMUM_PAGE_LIMIT + 1).is_err());
}

#[test]
fn app_data_results_keep_their_keys() {
    let result = AppDataSourceListResult {
        device_id: DeviceId::new(DeviceNamespace::AndroidEmulator, "TESTSERIAL01").unwrap(),
        session_id: "session-1".into(),
        generation: 1,
        application_id: "com.example.app".into(),
        sources: vec![AppDataSource { kind: AppDataSourceKind::Sqlite, name: "data".into(), source_id: "a/b".into() }],
        note: None,
        truncated: false,
    };
    assert_eq!(
        serde_json::to_string(&result).unwrap(),
        r#"{"deviceID":"android-emulator:TESTSERIAL01","sessionID":"session-1","generation":1,"applicationID":"com.example.app","sources":[{"kind":"sqlite","name":"data","sourceID":"a/b"}],"truncated":false}"#
    );
}

#[test]
fn sources_merge_by_time_only_when_every_entry_has_a_full_date() {
    let entry = |raw: &str, timestamp: &str| {
        let mut entry = LogEntry::new(raw, LogSeverity::Info, raw);
        entry.source_timestamp = Some(timestamp.to_owned());
        entry
    };
    let raws = |entries: Vec<LogEntry>| entries.into_iter().map(|entry| entry.raw).collect::<Vec<_>>();
    let system = vec![
        entry("s1", "2026-08-02 10:00:00.000000+0000"),
        entry("s2", "2026-08-02 10:00:02.000+0000"),
    ];
    let javascript = vec![entry("j1", "2026-08-02 07:00:01-0300"), entry("j2", "2026-08-02 10:00:02+0000")];
    assert_eq!(raws(LogSourceMerge::merge(system.clone(), javascript)), ["s1", "j1", "s2", "j2"]);
    let yearless = vec![entry("j1", "08-02 10:00:01.000")];
    assert_eq!(raws(LogSourceMerge::merge(system, yearless)), ["s1", "s2", "j1"]);
    let now = std::time::SystemTime::now();
    let written = LogSourceMerge::timestamp(now);
    let read = LogSourceMerge::date(Some(&written)).unwrap();
    assert!(now.duration_since(read).unwrap().as_micros() < 1);
}
