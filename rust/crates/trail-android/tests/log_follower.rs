//! The `adb logcat` subprocess: closing it reaps the process, and a failing exit is typed.

#![cfg(unix)]

use trail_android::command::AndroidCommand;
use trail_android::{AndroidLogFollowing, AndroidLogSourceEvent, AndroidSubprocessLogFollower};
use trail_base::{TrailErrorCode, TrailErrorDetail};

fn shell(script: &str) -> AndroidCommand {
    AndroidCommand::new("/bin/sh", ["-c", script])
}

#[tokio::test]
async fn closing_a_live_source_stops_and_reaps_its_process() {
    let command = shell("printf 'ready\\n'; trap 'exit 0' INT TERM; while :; do sleep 1; done");
    let mut source = AndroidSubprocessLogFollower.open(command, 1024, 8).await.unwrap();

    let first = source.events.next().await.unwrap();
    assert_eq!(first, Some(AndroidLogSourceEvent::Line("ready".to_owned())));

    tokio::join!(source.close(), source.close());
    assert_eq!(source.events.next().await.unwrap(), None);
    // Closing again must not signal a process that is already reaped.
    source.close().await;
}

#[tokio::test]
async fn a_nonzero_exit_is_a_typed_failure_without_the_processs_output() {
    let command = shell("printf 'secret path' >&2; exit 7");
    let mut source = AndroidSubprocessLogFollower.open(command, 1024, 8).await.unwrap();

    let error = loop {
        match source.events.next().await {
            Ok(Some(_)) => {}
            Ok(None) => panic!("the stream ended without a failure"),
            Err(error) => break error,
        }
    };

    assert_eq!(error.code, TrailErrorCode::HostTransportUnavailable);
    assert!(error.retryable);
    assert_eq!(error.details, [TrailErrorDetail::new("exitCode", "7")]);
    assert!(!error.message.contains("secret"));
    source.close().await;
}
