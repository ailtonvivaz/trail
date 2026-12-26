use std::sync::{Arc, Mutex};
use std::time::Duration;

use async_trait::async_trait;
use trail_base::{TrailErrorCode, TrailResult};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand, SimulatorTailLineResult, TailLineBounds,
};

use crate::{HostLogArchiveReader, IosDeviceLogArchiveLines, IosDeviceLogArchiveQuery, IosDeviceLogArchiveReading};

/// Records the host commands and answers what the test scripted: the `tar` unpack, then the
/// `log show` tail.
#[derive(Default)]
struct ScriptedHost {
    unpack: (i32, &'static str),
    tail: (i32, Vec<String>, &'static str, usize),
    runs: Mutex<Vec<SimulatorCommand>>,
    tails: Mutex<Vec<SimulatorCommand>>,
}

#[async_trait]
impl SimulatorCommandExecuting for ScriptedHost {
    async fn run(&self, command: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        self.runs.lock().unwrap().push(command);
        Ok(SimulatorCommandResult {
            termination: SimulatorCommandTermination::Exited(self.unpack.0),
            standard_output: String::new(),
            standard_error: self.unpack.1.to_owned(),
        })
    }

    async fn run_tail_lines(
        &self,
        command: SimulatorCommand,
        _: TailLineBounds,
        _: Duration,
    ) -> TrailResult<SimulatorTailLineResult> {
        self.tails.lock().unwrap().push(command);
        let (code, lines, standard_error, discarded) = &self.tail;
        Ok(SimulatorTailLineResult {
            termination: SimulatorCommandTermination::Exited(*code),
            retained_lines: lines.clone(),
            standard_error: (*standard_error).to_owned(),
            discarded_line_count: *discarded,
        })
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        unreachable!("the archive reader never starts a long-running command")
    }
}

async fn read(host: &Arc<ScriptedHost>, process_id: Option<u32>) -> TrailResult<IosDeviceLogArchiveLines> {
    let work = tempfile::tempdir().unwrap();
    let query = IosDeviceLogArchiveQuery {
        process_id,
        max_lines: 100,
        max_line_bytes: 1_024,
        standard_error_limit_bytes: 1_024,
        timeout: Duration::from_secs(1),
    };
    HostLogArchiveReader::new(host.clone()).read_lines(&work.path().join("a.tar"), work.path(), query).await
}

/// The command as text, for assertions on its parts.
fn text(command: &SimulatorCommand) -> String {
    format!("{command:?}")
}

#[tokio::test]
async fn unpacks_the_tar_and_reads_it_with_log_show() {
    let host = Arc::new(ScriptedHost {
        tail: (0, vec![r#"{"eventMessage":"a"}"#.to_owned()], "", 3),
        ..ScriptedHost::default()
    });
    let lines = read(&host, None).await.unwrap();
    assert_eq!(lines.retained_lines, [r#"{"eventMessage":"a"}"#]);
    assert_eq!(lines.discarded_line_count, 3);

    let unpack = text(&host.runs.lock().unwrap()[0]);
    assert_eq!(host.runs.lock().unwrap()[0].executable, trail_ios_toolchain::tar_program());
    assert!(unpack.contains("-xf") && unpack.contains("device.logarchive"));
    let show = text(&host.tails.lock().unwrap()[0]);
    assert!(show.contains("/usr/bin/log") && show.contains("show") && show.contains("--archive"));
    assert!(show.contains("ndjson") && !show.contains("--predicate"));
}

#[tokio::test]
async fn an_application_read_adds_the_exact_pid_predicate() {
    let host = Arc::new(ScriptedHost::default());
    read(&host, Some(412)).await.unwrap();
    let show = text(&host.tails.lock().unwrap()[0]);
    assert!(show.contains(r#""--predicate", "processID == 412""#), "{show}");
}

#[tokio::test]
async fn a_failed_unpack_or_read_is_a_host_failure() {
    let unpack_fails =
        Arc::new(ScriptedHost { unpack: (1, "tar: Unrecognized archive format"), ..ScriptedHost::default() });
    assert!(read(&unpack_fails, None).await.is_err());
    assert!(unpack_fails.tails.lock().unwrap().is_empty());

    let read_fails = Arc::new(ScriptedHost { tail: (1, Vec::new(), "log: bad archive", 0), ..ScriptedHost::default() });
    let error = read(&read_fails, None).await.unwrap_err();
    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
}
