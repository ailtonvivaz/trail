//! Every long-lived or binary `adb` child starts with adb's mDNS off until the user asks for Wi-Fi:
//! an adb server it brings up must not make macOS ask for Local Network on Trail's behalf.
//!
//! Nothing here binds the process-wide intent, so "off" is what a process that never bound it gets.
//! Unix only: it reads the environment a child got through `/usr/bin/env`.
#![cfg(unix)]

use std::time::Duration;

use trail_android::command::AndroidCommand;
use trail_android::{
    AndroidApplicationContextEventStreamOpening, AndroidLogFollowing, AndroidLogSourceEvent, AndroidScreenshotCommand,
    AndroidScreenshotCommandExecuting, AndroidSubprocessApplicationContextEventStreamOpener,
    AndroidSubprocessLogFollower, AndroidSubprocessScreenshotCommandExecutor,
};

const ENV: &str = "/usr/bin/env";

fn assert_mdns_is_off(environment: &[String]) {
    for expected in ["ADB_MDNS=0", "ADB_MDNS_OPENSCREEN=0"] {
        assert!(environment.iter().any(|line| line == expected), "{expected} is missing");
    }
}

#[tokio::test]
async fn a_screenshot_command_starts_with_adb_mdns_off() {
    let command = AndroidScreenshotCommand::new(ENV, Vec::<String>::new(), 1 << 20, 1 << 16);
    let result = AndroidSubprocessScreenshotCommandExecutor.run(command, Duration::from_secs(10)).await.unwrap();
    let output = String::from_utf8_lossy(&result.standard_output);
    assert_mdns_is_off(&output.lines().map(str::to_owned).collect::<Vec<_>>());
}

#[tokio::test]
async fn a_log_follow_starts_with_adb_mdns_off_and_keeps_its_own_environment() {
    let mut command = AndroidCommand::new(ENV, Vec::<String>::new());
    command.environment.insert("TRAIL_LOG_FOLLOW_TEST".to_owned(), "own".to_owned());
    let mut source = AndroidSubprocessLogFollower.open(command, 1 << 16, 4096).await.unwrap();
    let mut lines = Vec::new();
    // The follow ends with its child, as a failure: a log stream is never expected to end.
    while let Ok(Some(event)) = source.events.next().await {
        if let AndroidLogSourceEvent::Line(line) = event {
            lines.push(line);
        }
    }
    assert_mdns_is_off(&lines);
    assert!(lines.iter().any(|line| line == "TRAIL_LOG_FOLLOW_TEST=own"));
}

#[tokio::test]
async fn an_activity_event_stream_starts_with_adb_mdns_off() {
    let opener = AndroidSubprocessApplicationContextEventStreamOpener::new("test", 4096, false);
    let mut stream = opener.open(AndroidCommand::new(ENV, Vec::<String>::new()));
    let mut lines = Vec::new();
    while let Ok(Some(line)) = stream.lines.next().await {
        lines.push(line);
    }
    assert_mdns_is_off(&lines);
}
