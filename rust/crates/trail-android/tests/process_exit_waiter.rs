//! Waiting for a process that is not a child of the waiter to exit.

#![cfg(unix)]

use std::process::{Child, Command};
use std::time::Duration;

use trail_android::process_exit_waiter::wait_for_exit;
use trail_base::ContinuousRuntimeClock;

/// Kills and reaps the process when the test ends.
struct Sleeper(Child);

impl Sleeper {
    fn start() -> Self {
        Self(Command::new("/bin/sleep").arg("30").spawn().unwrap())
    }
}

impl Drop for Sleeper {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[tokio::test]
async fn a_running_process_is_reported_exited_when_it_ends() {
    let mut process = Sleeper::start();
    let pid = process.0.id();

    let exited = tokio::spawn(async move {
        wait_for_exit(pid, Duration::from_secs(20), &ContinuousRuntimeClock).await
    });
    tokio::time::sleep(Duration::from_millis(50)).await;
    process.0.kill().unwrap();
    process.0.wait().unwrap();

    assert!(exited.await.unwrap());
}

#[tokio::test]
async fn a_process_that_outlives_the_timeout_is_still_running() {
    let process = Sleeper::start();

    let exited = wait_for_exit(process.0.id(), Duration::from_millis(30), &ContinuousRuntimeClock).await;

    assert!(!exited);
}

#[tokio::test]
async fn a_process_that_is_already_gone_returns_at_once() {
    let mut process = Command::new("/usr/bin/true").spawn().unwrap();
    process.wait().unwrap();

    assert!(wait_for_exit(process.id(), Duration::from_secs(1), &ContinuousRuntimeClock).await);
}
