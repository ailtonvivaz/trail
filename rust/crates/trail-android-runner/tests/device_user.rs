use crate::support;

use std::path::Path;

use support::{QueueRunner, failure, success};
use trail_android::command::CommandErrorKind;
use trail_android_runner::{AndroidDeviceUser, AndroidDeviceUserResolver, AndroidShellCommand};

#[test]
fn get_current_user_output_is_the_user_id_and_anything_else_is_not() {
    assert_eq!(AndroidDeviceUser::parse("0\n"), Some(AndroidDeviceUser::OWNER));
    assert_eq!(AndroidDeviceUser::parse(" 150 \r\n").map(|user| user.id), Some(150));
    for bad in ["", "\n", "Error: no such command", "-1", "10 11", "१२"] {
        assert_eq!(AndroidDeviceUser::parse(bad), None, "{bad}");
    }
}

#[test]
fn the_flag_comes_from_one_place_in_both_shapes() {
    let user = AndroidDeviceUser::new(150);
    assert_eq!(user.arguments(), ["--user", "150"]);
    let mut words = vec!["pm".into(), "path".into()];
    words.extend(user.words());
    words.push("pkg".into());
    assert_eq!(AndroidShellCommand { words }.script(), "pm path --user 150 pkg");
}

#[tokio::test]
async fn the_current_user_comes_from_the_device() {
    let runner = QueueRunner::with_user([], "150\n");
    let user = AndroidDeviceUser::resolve(Path::new("adb"), "TESTSERIAL01", &runner).await;
    assert_eq!(user.id, 150);
    assert_eq!(runner.user_queries(), [["-s", "TESTSERIAL01", "shell", "am", "get-current-user"]]);
}

#[tokio::test]
async fn a_failed_malformed_or_throwing_query_falls_back_to_user_zero() {
    // A command that does not end in `am get-current-user` never reaches the queue, so failure and
    // a throwing runner are their own fakes.
    for runner in [
        Answer::Result(failure("boom")),
        Answer::Result(success("Error: unknown command\n")),
        Answer::Error(CommandErrorKind::SubprocessFailed),
    ] {
        let runner = UserRunner::new(runner);
        let user = AndroidDeviceUser::resolve(Path::new("adb"), "TESTSERIAL01", &runner).await;
        assert_eq!(user, AndroidDeviceUser::OWNER);
    }
}

#[tokio::test]
async fn the_resolver_asks_once_per_serial_and_retries_after_a_failed_query() {
    let runner = UserRunner::new(Answer::Result(success("10\n")));
    let resolver = AndroidDeviceUserResolver::new();
    resolver.current(Path::new("adb"), "TESTSERIAL01", &runner).await;
    let second = resolver.current(Path::new("adb"), "TESTSERIAL01", &runner).await;
    assert_eq!(second.id, 10);
    assert_eq!(runner.asked(), 1);

    let failing = UserRunner::new(Answer::Result(failure("boom")));
    let other = AndroidDeviceUserResolver::new();
    other.current(Path::new("adb"), "TESTSERIAL01", &failing).await;
    other.current(Path::new("adb"), "TESTSERIAL01", &failing).await;
    assert_eq!(failing.asked(), 2);
}

enum Answer {
    Result(trail_android::command::CommandResult),
    Error(CommandErrorKind),
}

struct UserRunner {
    answer: Answer,
    asked: std::sync::atomic::AtomicUsize,
}

impl UserRunner {
    fn new(answer: Answer) -> Self {
        Self { answer, asked: Default::default() }
    }

    fn asked(&self) -> usize {
        self.asked.load(std::sync::atomic::Ordering::SeqCst)
    }
}

impl trail_android::command::CommandRunner for UserRunner {
    async fn run(
        &self,
        command: trail_android::command::AndroidCommand,
        _timeout: std::time::Duration,
    ) -> Result<trail_android::command::CommandResult, trail_android::command::CommandError> {
        self.asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        match &self.answer {
            Answer::Result(result) => Ok(result.clone()),
            Answer::Error(kind) => Err(trail_android::command::CommandError::new(*kind, &command, None)),
        }
    }
}
