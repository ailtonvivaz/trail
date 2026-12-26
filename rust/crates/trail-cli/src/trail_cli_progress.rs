//! The spinner a person at a terminal sees while a command waits.

use std::future::Future;
use std::time::Duration;

use tokio::sync::mpsc;
use tokio::time::{Instant, interval_at};
use trail_client::{TrailProgress, TrailProgressReporter};

use crate::environment::CommandEnvironment;

const APPEARANCE_DELAY: Duration = Duration::from_millis(200);
const FRAME_INTERVAL: Duration = Duration::from_millis(100);
/// The command reports its own stages: the reporter only has to say when they change.
const HEARTBEAT: Duration = Duration::from_secs(3600);

const FRAMES: [&str; 10] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"];
const CLEAR_LINE: &str = "\r\u{1b}[2K";
const HIDE_CURSOR: &str = "\u{1b}[?25l";
const SHOW_CURSOR: &str = "\u{1b}[?25h";

fn is_enabled(environment: &dyn CommandEnvironment, json: bool) -> bool {
    !json
        && environment.standard_error_is_tty()
        && environment.variable("CI").is_none_or(|value| value.trim().is_empty())
        && environment.variable("TERM").is_none_or(|term| term.to_lowercase() != "dumb")
}

/// Runs `operation` showing `stage`; the stages Trail reports inside it replace that label.
pub async fn with_progress<T>(
    environment: &dyn CommandEnvironment,
    json: bool,
    stage: &str,
    operation: impl Future<Output = T>,
) -> T {
    show_progress(
        environment,
        json,
        stage,
        |next| if next.ends_with('…') { next } else { format!("{next}…") },
        operation,
    )
    .await
}

/// `with_progress` for a command that words its stages itself: each is shown as it is reported.
pub async fn with_stage_progress<T>(
    environment: &dyn CommandEnvironment,
    json: bool,
    stage: &str,
    operation: impl Future<Output = T>,
) -> T {
    show_progress(environment, json, stage, |next| next, operation).await
}

async fn show_progress<T>(
    environment: &dyn CommandEnvironment,
    json: bool,
    stage: &str,
    labelled: fn(String) -> String,
    operation: impl Future<Output = T>,
) -> T {
    if !is_enabled(environment, json) {
        return operation.await;
    }
    let (sender, mut stages) = mpsc::unbounded_channel();
    let reporter = TrailProgressReporter::new(HEARTBEAT, move |update| {
        // The receiver is gone once the operation ended; there is nothing left to label.
        let _ended = sender.send(update.stage);
        std::future::ready(())
    });
    let operation = TrailProgress::reporting(reporter, stage, operation);
    tokio::pin!(operation);
    let mut label = stage.to_owned();
    let mut frame = 0;
    let mut visible = false;
    let mut ticks = interval_at(Instant::now() + APPEARANCE_DELAY, FRAME_INTERVAL);
    let value = loop {
        tokio::select! {
            value = &mut operation => break value,
            Some(next) = stages.recv() => {
                label = labelled(next);
            }
            _ = ticks.tick() => {
                let cursor = if visible { "" } else { HIDE_CURSOR };
                environment.write_standard_error(&format!("{cursor}{CLEAR_LINE}{} {label}", FRAMES[frame]));
                visible = true;
                frame = (frame + 1) % FRAMES.len();
            }
        }
    };
    if visible {
        environment.write_standard_error(&format!("{CLEAR_LINE}{SHOW_CURSOR}"));
    }
    value
}
