use crate::*;

type Parsers = AndroidPerformanceParsers;

#[test]
fn process_stat_uses_the_last_parenthesis_and_sums_utime_and_stime() {
    let output = "1234 (my (weird) app) S 1 1 1 0 -1 0 0 0 0 0 30 20";
    assert_eq!(Parsers::process_jiffies(output), Some(50));
    assert_eq!(Parsers::process_jiffies("garbage, no parens"), None);
}

#[test]
fn system_stat_sums_only_the_aggregate_cpu_row() {
    let output = "cpu  100 200 300 400 0 0 0 0 0 0\ncpu0 10 20 30 40 0 0 0 0 0 0";
    assert_eq!(Parsers::system_jiffies(output), Some(1000));
    assert_eq!(Parsers::system_jiffies("cpu0 1 2 3"), None);
}

#[test]
fn cpu_percent_is_a_one_decimal_delta_and_rejects_stale_counters() {
    let snapshot = |process, system| AndroidCpuJiffySnapshot { process, system };
    let first = snapshot(150, 1000);
    assert_eq!(Parsers::cpu_percent(first, snapshot(200, 1100)), Some(50.0));
    assert_eq!(Parsers::cpu_percent(first, snapshot(140, 1100)), None);
    assert_eq!(Parsers::cpu_percent(first, snapshot(160, 1000)), None);
}

#[test]
fn app_summary_total_pss_wins_and_is_in_bytes() {
    let output = "** MEMINFO in pid 555 [com.acme.app] **\n  TOTAL                       999     888\n  TOTAL PSS:      12345\n  Java Heap:       1000";
    assert_eq!(Parsers::total_pss_bytes(output), Some(12_641_280));
}

#[test]
fn the_legacy_total_row_is_a_fallback_and_zero_is_absent() {
    let total = Parsers::total_pss_bytes;
    assert_eq!(total("  TOTAL 100 2 3\n"), Some(102_400));
    assert_eq!(total("  TOTAL SWAP PSS: 777\n  TOTAL 100 2 3\n"), Some(102_400));
    assert_eq!(total("  TOTAL SWAP PSS: 777\n"), None);
    assert_eq!(total("  TOTAL PSS: 0\n"), None);
    assert_eq!(total("  TOTAL PSS: -1\n"), None);
    assert_eq!(total("No process found\n"), None);
}

#[test]
fn process_detail_keeps_native_observations_and_computes_io_rates() {
    let output = "555 (app) S 1 1 1 0 -1 0 0 0 0 0 150 0\n@@@\ncpu  1000 0 0 0 0 0 0 0 0 0\n@@@\nName:\tapp\nThreads:\t18\n@@@\n73\n@@@\nrchar: 1\nread_bytes: 4096\nwrite_bytes: 8192";
    let snapshot = Parsers::process_snapshot(output).unwrap();
    assert_eq!(snapshot.cpu.process, 150);
    assert_eq!(snapshot.thread_count, Some(18));
    assert_eq!(snapshot.file_descriptor_count, Some(73));
    assert_eq!(snapshot.disk_read_bytes, Some(4_096));
    assert_eq!(snapshot.disk_written_bytes, Some(8_192));
    assert_eq!(Parsers::bytes_per_second(Some(4_096), Some(6_144), 500_000_000), Some(4_096.0));
    assert_eq!(Parsers::bytes_per_second(Some(8_192), Some(4_096), 500_000_000), None);
    let none_open = Parsers::process_snapshot(&output.replace("\n73\n", "\n0\n")).unwrap();
    assert_eq!(none_open.file_descriptor_count, Some(0));
}

#[test]
fn the_memory_breakdown_keeps_observed_zero_categories() {
    let measurement = Parsers::memory(
        "App Summary\nJava Heap:      1000\nNative Heap:    2000\nCode:            300\nStack:             0\nGraphics:        400\nSystem:          500\nTOTAL PSS:      4200",
    );
    assert_eq!(
        measurement,
        AndroidMemoryMeasurement {
            total_pss_bytes: Some(4_300_800),
            java_heap_bytes: Some(1_024_000),
            native_heap_bytes: Some(2_048_000),
            graphics_bytes: Some(409_600),
            code_bytes: Some(307_200),
            stack_bytes: Some(0),
            system_bytes: Some(512_000),
        }
    );
}

#[test]
fn gfxinfo_exposes_only_a_consistent_frame_window() {
    let frame = Parsers::frames(
        "Total frames rendered: 120\nJanky frames: 12 (10.00%)\n50th percentile: 8ms\n90th percentile: 12ms\n95th percentile: 16ms\n99th percentile: 24ms",
    )
    .unwrap();
    assert_eq!(frame.total_frame_count, 120);
    assert_eq!(frame.dropped_frame_count, Some(12));
    assert_eq!(frame.jank_percent, Some(10.0));
    assert_eq!(frame.p50_milliseconds, Some(8.0));
    assert_eq!(frame.p99_milliseconds, Some(24.0));
    assert_eq!(Parsers::frames("Total frames rendered: 0\n"), None);
    assert_eq!(Parsers::frames("Total frames rendered: 5\nJanky frames: 6 (120.0%)"), None);
}
