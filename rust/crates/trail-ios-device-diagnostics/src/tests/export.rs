use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_diagnostics::LogArchiveExportRequest;
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand,
};

use super::support::*;
use crate::{HostLogArchiveReader, IosDeviceDiagnosticsProvider, IosDeviceLogArchiveReading};

/// Answers the `tar` unpack the way the host does, creating nothing itself.
#[derive(Default)]
struct RecordingExecutor {
    runs: Mutex<Vec<SimulatorCommand>>,
}

#[async_trait]
impl SimulatorCommandExecuting for RecordingExecutor {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        self.runs.lock().unwrap().push(command);
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(0),
            standard_output: String::new(),
            standard_error: String::new(),
        })
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("the export never starts a long-running command")
    }
}

#[tokio::test]
async fn the_export_writes_the_archive_directory_from_the_devices_archive() {
    let fake = FakeDevice::new(Script { archive_bytes: 4_096, ..Script::default() });
    let directory = tempfile::tempdir().unwrap();
    let archive =
        IosDeviceDiagnosticsProvider::available_archive_url(directory.path(), &device_id(), at(1_764_000_000)).unwrap();
    let name = archive.file_name().unwrap().to_str().unwrap();
    assert!(name.starts_with("device-00008130-001C-"), "{name}");
    assert!(name.ends_with(".logarchive"), "{name}");

    let tar = directory.path().join("device.tar");
    let bytes = IosDeviceDiagnosticsProvider::export_archive(&fake, at(0), &tar, 1_024 * 1_024).await.unwrap();
    let executor = Arc::new(RecordingExecutor::default());
    HostLogArchiveReader::new(executor.clone()).unpack(&tar, &archive, Duration::from_secs(1)).await.unwrap();

    assert_eq!(bytes, 4_096);
    assert_eq!(fake.record(|record| record.archives.len()), 1);
    assert!(archive.is_dir());
    let runs = executor.runs.lock().unwrap();
    let expected =
        ["-xf".to_owned(), tar.to_string_lossy().into_owned(), "-C".to_owned(), archive.to_string_lossy().into_owned()];
    assert_eq!(
        runs[0],
        SimulatorCommand::new(trail_ios_toolchain::tar_program(), expected).output_limit_bytes(64 * 1_024)
    );
}

#[test]
fn an_export_never_replaces_an_earlier_one() {
    let directory = tempfile::tempdir().unwrap();
    let available = || {
        IosDeviceDiagnosticsProvider::available_archive_url(directory.path(), &device_id(), at(1_764_000_000)).unwrap()
    };
    let first = available();
    std::fs::create_dir_all(&first).unwrap();
    let second = available();
    assert_ne!(first, second);
    assert!(second.to_str().unwrap().ends_with("-2.logarchive"));
}

#[test]
fn the_request_refuses_a_relative_destination_and_a_lookback_below_a_second() {
    assert!(LogArchiveExportRequest::new(None, "relative/dir").is_err());
    let absolute = std::env::temp_dir().to_string_lossy().into_owned();
    assert!(LogArchiveExportRequest::new(Some(0), &absolute).is_err());
    assert!(LogArchiveExportRequest::new(Some(5), &absolute).is_ok());
}
