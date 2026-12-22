#![cfg(target_os = "macos")]

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use trail_base::{TrailError, TrailErrorCode, TrailErrorDetail, TrailResult};
use trail_ios_toolchain::{
    SimulatorCommand, SimulatorCommandExecuting, SimulatorCommandResult, SimulatorCommandTermination,
    SimulatorRunningCommand, SubprocessCommandExecutor, TailLineBounds, with_trail_timeout,
};

fn detail(key: &str, value: &str) -> TrailErrorDetail {
    TrailErrorDetail::new(key, value)
}

fn bounds(max_lines: usize, max_line_bytes: usize, stderr_limit_bytes: usize) -> TailLineBounds {
    TailLineBounds { max_lines, max_line_bytes, stderr_limit_bytes }
}

fn shell(script: &str) -> SimulatorCommand {
    SimulatorCommand::new("/bin/sh", ["-c", script])
}

fn fixture() -> SimulatorCommand {
    SimulatorCommand::new("fixture", Vec::<String>::new())
}

struct StaticCommandExecutor {
    result: SimulatorCommandResult,
}

impl StaticCommandExecutor {
    fn new(exit: i32, standard_output: &str, standard_error: &str) -> Self {
        Self {
            result: SimulatorCommandResult {
                termination: SimulatorCommandTermination::Exited(exit),
                standard_output: standard_output.to_owned(),
                standard_error: standard_error.to_owned(),
            },
        }
    }
}

#[async_trait]
impl SimulatorCommandExecuting for StaticCommandExecutor {
    async fn run(&self, _: SimulatorCommand, _: Duration) -> TrailResult<SimulatorCommandResult> {
        Ok(self.result.clone())
    }

    fn start(&self, _: SimulatorCommand) -> Arc<dyn SimulatorRunningCommand> {
        panic!("The static command executor does not start processes")
    }
}

#[tokio::test]
async fn standard_input_reaches_the_subprocess_byte_for_byte_and_closes() {
    let sample = "olá 日本 🎉\nlinha 2";
    let command = SimulatorCommand::new("/bin/cat", Vec::<String>::new())
        .standard_input(sample.as_bytes())
        .output_limit_bytes(64 * 1024);
    let result = SubprocessCommandExecutor.run(command, Duration::from_secs(2)).await.unwrap();

    assert_eq!(result.termination, SimulatorCommandTermination::Exited(0));
    assert_eq!(result.standard_output, sample);
    assert_eq!(result.standard_error, "");
}

#[test]
fn a_timeout_names_the_executable_and_the_leading_words_of_the_command() {
    let boot = SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "boot", "5A1F2C3D-0000-4000-8000-123456789ABC"]);
    assert_eq!(
        boot.diagnostic_details(),
        vec![
            detail("executable", "/usr/bin/xcrun"),
            detail("arguments", "simctl boot 5A1F2C3D-0000-4000-8000-123456789ABC"),
        ]
    );
}

#[test]
fn a_timeout_never_carries_arguments_past_the_first_one_that_is_not_a_plain_word() {
    let open_url =
        SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "openurl", "https://example.com/?token=secret", "booted"]);
    assert_eq!(open_url.leading_arguments_for_diagnostics(), "simctl openurl");

    let flag_value = SimulatorCommand::new("/usr/bin/xcrun", ["simctl", "launch", "tok=abc"]);
    assert_eq!(flag_value.leading_arguments_for_diagnostics(), "simctl launch");

    let no_arguments = SimulatorCommand::new("/bin/cat", Vec::<String>::new());
    assert_eq!(no_arguments.diagnostic_details(), vec![detail("executable", "/bin/cat")]);
}

#[tokio::test]
async fn a_subprocess_that_outlives_its_deadline_fails_with_the_command_in_the_error() {
    let command = SimulatorCommand::new("/bin/sleep", ["5"]);
    let error = SubprocessCommandExecutor.run(command, Duration::from_millis(50)).await.unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert_eq!(
        error.details,
        vec![detail("operation", "subprocess"), detail("executable", "/bin/sleep"), detail("arguments", "5")]
    );
}

#[tokio::test]
async fn the_streaming_executor_bounds_the_tail_caps_stderr_and_returns_nonzero_exits() {
    let command = shell("printf 'one\\ntwo\\nthree\\nfour\\n'; printf 'stderr-data' >&2; exit 7").output_limit_bytes(9);
    let result =
        SubprocessCommandExecutor.run_tail_lines(command, bounds(4, 32, 6), Duration::from_secs(5)).await.unwrap();

    assert_eq!(result.termination, SimulatorCommandTermination::Exited(7));
    assert_eq!(result.retained_lines, ["three", "four"]);
    assert_eq!(result.standard_error, "stderr");
    assert_eq!(result.discarded_line_count, 2);
}

#[tokio::test]
async fn the_streaming_executor_drops_oversized_lines_without_keeping_partial_data() {
    let command = shell("printf 'small\\n123456\\nfinal\\n'");
    let result =
        SubprocessCommandExecutor.run_tail_lines(command, bounds(4, 5, 64), Duration::from_secs(5)).await.unwrap();

    assert_eq!(result.termination, SimulatorCommandTermination::Exited(0));
    assert_eq!(result.retained_lines, ["small", "final"]);
    assert_eq!(result.discarded_line_count, 1);
}

#[tokio::test]
async fn the_default_evicts_the_oldest_lines_to_fit_the_byte_budget() {
    let executor = StaticCommandExecutor::new(0, "one\ntwo\nthree\nfour\n", "");
    let result = executor
        .run_tail_lines(fixture().output_limit_bytes(9), bounds(4, 64, 64), Duration::from_nanos(1))
        .await
        .unwrap();

    assert_eq!(result.retained_lines, ["three", "four"]);
    assert_eq!(result.discarded_line_count, 2);
}

#[tokio::test]
async fn a_line_over_only_the_byte_budget_is_dropped_once() {
    let executor = StaticCommandExecutor::new(0, "oversized\nok\n", "");
    let result = executor
        .run_tail_lines(fixture().output_limit_bytes(2), bounds(4, 64, 64), Duration::from_nanos(1))
        .await
        .unwrap();

    assert_eq!(result.retained_lines, ["ok"]);
    assert_eq!(result.discarded_line_count, 1);
}

#[tokio::test]
async fn the_default_bounds_the_tail_of_a_finished_command() {
    let executor = StaticCommandExecutor::new(9, "first\nsecond\nthird\n", "abcdef");
    let result = executor.run_tail_lines(fixture(), bounds(2, 64, 3), Duration::from_nanos(1)).await.unwrap();

    assert_eq!(result.termination, SimulatorCommandTermination::Exited(9));
    assert_eq!(result.retained_lines, ["second", "third"]);
    assert_eq!(result.standard_error, "abc");
    assert_eq!(result.discarded_line_count, 1);
}

#[tokio::test]
async fn tail_bounds_reject_zero_before_a_command_is_started() {
    let executor = StaticCommandExecutor::new(0, "", "");
    let nanosecond = Duration::from_nanos(1);
    let cases = [
        (fixture(), bounds(0, 1, 1), nanosecond),
        (fixture(), bounds(1, 0, 1), nanosecond),
        (fixture(), bounds(1, 1, 0), nanosecond),
        (fixture(), bounds(1, 1, 1), Duration::ZERO),
        (fixture().output_limit_bytes(0), bounds(1, 1, 1), nanosecond),
    ];
    for (command, bounds, timeout) in cases {
        let error: TrailError = executor.run_tail_lines(command, bounds, timeout).await.unwrap_err();
        assert_eq!(error.code, TrailErrorCode::InvalidArgument);
    }
}

/// Sets a flag when it is dropped, which is how a future learns it was cancelled.
struct DropFlag(Arc<std::sync::atomic::AtomicBool>);

impl Drop for DropFlag {
    fn drop(&mut self) {
        self.0.store(true, std::sync::atomic::Ordering::SeqCst);
    }
}

#[tokio::test]
async fn a_deadline_returns_while_the_operation_is_pending_and_cancels_it() {
    let cancelled = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let flag = DropFlag(cancelled.clone());
    let error = with_trail_timeout::<()>(Duration::from_nanos(1), "ignores-cancellation", Vec::new(), async move {
        let _flag = flag;
        std::future::pending().await
    })
    .await
    .unwrap_err();

    assert_eq!(error.code, TrailErrorCode::Timeout);
    assert!(error.details.contains(&detail("operation", "ignores-cancellation")));
    assert!(cancelled.load(std::sync::atomic::Ordering::SeqCst));
}

async fn wait_for_line(path: &Path) -> String {
    let started = Instant::now();
    loop {
        match std::fs::read_to_string(path) {
            Ok(text) if text.ends_with('\n') => return text.trim_end().to_owned(),
            _ => assert!(started.elapsed() < Duration::from_secs(30), "{} was not written", path.display()),
        }
        tokio::time::sleep(Duration::from_millis(10)).await;
    }
}

/// Writes its process id to `ready` once the trap is in place, and `x` to `interrupted` when it
/// is interrupted.
fn trapping_shell(directory: &Path, before_exit: &str) -> SimulatorCommand {
    let script = format!(
        "trap '{before_exit}echo x > \"$1/interrupted\"; exit 0' INT; echo $$ > \"$1/ready\"; \
         while :; do sleep 0.05; done"
    );
    SimulatorCommand::new("/bin/sh", ["-c".to_owned(), script, "sh".to_owned(), directory.display().to_string()])
}

#[tokio::test]
async fn a_command_whose_future_is_dropped_is_interrupted() {
    let directory = tempfile::tempdir().unwrap();
    let command = trapping_shell(directory.path(), "");
    let ready = directory.path().join("ready");
    tokio::select! {
        result = SubprocessCommandExecutor.run(command, Duration::from_secs(60)) => {
            panic!("the command ended by itself: {result:?}")
        }
        _ = wait_for_line(&ready) => {}
    }

    assert_eq!(wait_for_line(&directory.path().join("interrupted")).await, "x");
}

#[tokio::test]
async fn terminate_returns_only_after_the_process_is_gone() {
    let directory = tempfile::tempdir().unwrap();
    let running = SubprocessCommandExecutor.start(trapping_shell(directory.path(), "sleep 0.3; "));
    let pid = wait_for_line(&directory.path().join("ready")).await;

    assert_eq!(running.terminate().await, None);

    let alive = std::process::Command::new("/bin/kill").args(["-0", &pid]).output().unwrap();
    assert!(!alive.status.success(), "the process is still there");
    assert_eq!(std::fs::read_to_string(directory.path().join("interrupted")).unwrap(), "x\n");
    assert_eq!(running.wait().await.unwrap_err().code, TrailErrorCode::Cancelled);
}
