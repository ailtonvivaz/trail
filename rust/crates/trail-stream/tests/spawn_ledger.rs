use std::future::Future;
use std::sync::Arc;
use std::task::{Context, Waker};
use std::time::{Duration, UNIX_EPOCH};

use trail_base::testing::FakeRuntimeClock;
use trail_stream::{
    SpawnLedger, SpawnLedgerReporter, SpawnLedgerWindow, SpawnOutcome, SpawnSignature,
};

#[test]
fn a_signature_keeps_the_work_and_drops_what_differs_per_call() {
    let cases: [(&str, &[&str], &str, &str); 10] = [
        (
            "/Users/dev/Library/Android/sdk/platform-tools/adb",
            &["-s", "emulator-5554", "shell", "dumpsys", "fingerprint"],
            "adb",
            "shell dumpsys fingerprint",
        ),
        (
            "adb",
            &[
                "-s",
                "emulator-5556",
                "shell",
                "dumpsys activity activities; ps -A",
            ],
            "adb",
            "shell dumpsys activity activities",
        ),
        (
            "xcrun",
            &[
                "simctl",
                "spawn",
                "8F2A7C1E-1B2C-4D3E-9F10-AABBCCDDEEFF",
                "launchctl",
                "list",
            ],
            "xcrun",
            "simctl spawn launchctl list",
        ),
        (
            "xcrun",
            &["simctl", "list", "devices", "--json"],
            "xcrun",
            "simctl list devices",
        ),
        (
            "adb",
            &["-s", "emulator-5554", "emu", "avd", "name"],
            "adb",
            "emu avd name",
        ),
        (
            "adb",
            &["-s", "emulator-5554", "shell", "cat", "/proc/1234/stat"],
            "adb",
            "shell cat",
        ),
        (
            "adb",
            &[
                "-s",
                "emulator-5554",
                "forward",
                "tcp:0",
                "localabstract:trail",
            ],
            "adb",
            "forward",
        ),
        (
            "/usr/bin/pkill",
            &["-KILL", "-f", "/tmp/workspace"],
            "pkill",
            "",
        ),
        (
            "adb",
            &["-s", "emulator-5554", "shell", "input", "text", "hunter2"],
            "adb",
            "shell input text",
        ),
        (
            "adb",
            &["shell", "settings put secure some_key some_value"],
            "adb",
            "shell settings put",
        ),
    ];
    for (executable, arguments, name, subcommand) in cases {
        assert_eq!(
            SpawnSignature::make(executable, arguments),
            SpawnSignature::new(name, subcommand)
        );
    }
}

#[test]
fn two_devices_running_the_same_command_share_one_row() {
    let ledger = SpawnLedger::new(true);
    for serial in ["emulator-5554", "emulator-5556"] {
        ledger.record(
            "adb",
            &["-s", serial, "shell", "getprop", "sys.boot_completed"],
            20_000_000,
            SpawnOutcome::Finished,
        );
    }
    let entries = ledger.snapshot();
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0].count, 2);
    assert_eq!(entries[0].total_nanoseconds, 40_000_000);
    assert_eq!(entries[0].mean_nanoseconds(), Some(20_000_000));
}

#[tokio::test]
async fn a_disabled_ledger_records_nothing_and_still_runs_the_work() {
    let ledger = SpawnLedger::new(false);
    let value: Result<u8, ()> = ledger.measure("adb", &["devices"], async { Ok(7) }).await;
    ledger.record_start("adb", &["logcat"]);
    assert_eq!(value, Ok(7));
    assert!(ledger.snapshot().is_empty());
}

#[tokio::test]
async fn a_failed_spawn_is_counted_and_the_error_reaches_the_caller() {
    let ledger = SpawnLedger::new(true);
    let result: Result<(), &str> = ledger
        .measure("adb", &["devices"], async { Err("refused") })
        .await;
    assert_eq!(result, Err("refused"));
    let entry = &ledger.snapshot()[0];
    assert_eq!((entry.count, entry.failures), (1, 1));
}

#[tokio::test]
async fn a_cancelled_spawn_counts_as_a_failure() {
    let ledger = SpawnLedger::new(true);
    let work = std::future::pending::<Result<(), ()>>();
    let mut measured = Box::pin(ledger.measure("adb", &["devices"], work));
    let mut context = Context::from_waker(Waker::noop());
    assert!(measured.as_mut().poll(&mut context).is_pending());
    drop(measured);
    let entry = &ledger.snapshot()[0];
    assert_eq!((entry.count, entry.failures), (1, 1));
}

#[test]
fn a_long_running_process_is_counted_and_never_timed() {
    let ledger = SpawnLedger::new(true);
    ledger.record_start(
        "adb",
        &["-s", "emulator-5554", "logcat", "-v", "threadtime"],
    );
    let entry = &ledger.snapshot()[0];
    assert_eq!(entry.signature.subcommand, "logcat");
    assert_eq!((entry.count, entry.long_running), (1, 1));
    assert_eq!(entry.total_nanoseconds, 0);
    assert_eq!(entry.mean_nanoseconds(), None);
}

#[test]
fn draining_closes_the_window_busiest_signature_first() {
    let ledger = SpawnLedger::new(true);
    ledger.record("xcrun", &["simctl", "list"], 1, SpawnOutcome::Finished);
    for _ in 0..3 {
        ledger.record("adb", &["devices"], 5, SpawnOutcome::Finished);
    }
    let window = ledger.drain();
    let executables: Vec<&str> = window
        .iter()
        .map(|e| e.signature.executable.as_str())
        .collect();
    assert_eq!(executables, ["adb", "xcrun"]);
    assert_eq!(window[0].maximum_nanoseconds, 5);
    assert!(ledger.drain().is_empty());
}

#[test]
fn each_window_is_one_json_line_appended_to_the_file() {
    let directory = tempfile::tempdir().unwrap();
    let ledger = Arc::new(SpawnLedger::new(true));
    let reporter = SpawnLedgerReporter::new(ledger.clone(), &directory.path().join("logs"), 60.0);

    ledger.record("adb", &["devices"], 9, SpawnOutcome::Finished);
    reporter.flush(UNIX_EPOCH + Duration::from_secs(1_800_000_000));
    reporter.flush(UNIX_EPOCH + Duration::from_secs(1_800_000_060));

    let file = directory
        .path()
        .join("logs")
        .join(SpawnLedgerReporter::FILE_NAME);
    let text = std::fs::read_to_string(file).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(
        lines[1],
        r#"{"endedAt":"2027-01-15T08:01:00Z","entries":[],"totalSpawns":0,"windowSeconds":60}"#
    );

    let first: SpawnLedgerWindow = serde_json::from_str(lines[0]).unwrap();
    assert_eq!(first.total_spawns, 1);
    assert_eq!(
        first.entries[0].signature,
        SpawnSignature::new("adb", "devices")
    );
}

#[tokio::test]
async fn a_running_reporter_closes_a_window_each_interval_and_the_last_one_when_dropped() {
    let directory = tempfile::tempdir().unwrap();
    let file = directory.path().join(SpawnLedgerReporter::FILE_NAME);
    let clock = Arc::new(FakeRuntimeClock::new(0));
    let reporter =
        SpawnLedgerReporter::new(Arc::new(SpawnLedger::new(true)), directory.path(), 60.0)
            .with_clock(clock.clone());
    let task = tokio::spawn(async move { reporter.run().await });

    clock.advance_to_sleep_until(60_000_000_000).await;
    clock.wait_for_sleep_until(120_000_000_000).await;
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());

    assert_eq!(std::fs::read_to_string(file).unwrap().lines().count(), 2);
}
