use std::time::Duration;

use async_trait::async_trait;
use futures_util::StreamExt;
use trail_args::{Arg, arguments};
use trail_base::TrailErrorDetail;
use trail_client::stream::{ScreenStreamChunkKind, ScreenStreamEvent};
use trail_client::{TrailClientError, TrailClientErrorCode, TrailClientResult};

use crate::environment::{CommandEnvironment, CommandScreenStream};
use crate::*;

arguments! {
    pub struct StreamCommand {
        device: Option<String> = Arg::option().help(help::DEVICE),
        duration_seconds: Option<f64> = Arg::option().long("duration").alias("duration-seconds").help("Stop after this positive number of seconds (default: 5)."),
        json: bool = Arg::flag().help("Emit stream events as NDJSON."),
    }
}

impl StreamCommand {
    pub fn command() -> Command {
        Command::new("stream")
            .about("Observe the encoded screen stream without decoding or saving it.")
            .parses::<Self>()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StreamTermination {
    Interrupted,
    DurationElapsed,
    RemoteClosed,
}

impl StreamTermination {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Interrupted => "interrupted",
            Self::DurationElapsed => "duration_elapsed",
            Self::RemoteClosed => "remoteClosed",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct StreamCadenceSnapshot {
    pub observed_frame_count: u64,
    pub elapsed_nanoseconds: u64,
    pub average_interval_nanoseconds: u64,
    pub average_frames_per_second: f64,
}

/// The frame rate of the current epoch, from the timestamps of its frames.
#[derive(Debug, Default)]
pub struct StreamCadenceTracker {
    epoch: Option<u64>,
    first_frame_timestamp: Option<u64>,
    last_frame_timestamp: Option<u64>,
    frame_count: u64,
}

impl StreamCadenceTracker {
    pub fn observe(&mut self, event: &ScreenStreamEvent) -> Option<StreamCadenceSnapshot> {
        match event {
            ScreenStreamEvent::Opened(opened) => {
                if opened.reconnected {
                    self.reset(None);
                }
                None
            }
            ScreenStreamEvent::Ready(ready) => self.of_epoch(ready.epoch.raw_value),
            ScreenStreamEvent::Chunk(chunk) => {
                if self.epoch != Some(chunk.epoch.raw_value) {
                    self.reset(Some(chunk.epoch.raw_value));
                }
                if chunk.kind == ScreenStreamChunkKind::Configuration {
                    return None;
                }
                self.record_frame(chunk.captured_at_monotonic_nanoseconds);
                self.snapshot()
            }
            ScreenStreamEvent::Statistics(statistics) => self.of_epoch(statistics.epoch.raw_value),
            // The cadence is the lit panel's; a companion panel only draws during a fold, and a
            // touch carries no frame.
            ScreenStreamEvent::Companion(_) | ScreenStreamEvent::Touch(_) | ScreenStreamEvent::Closed(_) => None,
            ScreenStreamEvent::Reconnecting(_) => {
                self.reset(None);
                None
            }
        }
    }

    fn of_epoch(&self, epoch: u64) -> Option<StreamCadenceSnapshot> {
        if self.epoch == Some(epoch) { self.snapshot() } else { None }
    }

    fn record_frame(&mut self, timestamp: u64) {
        if self.last_frame_timestamp.is_some_and(|last| timestamp < last) {
            self.reset(self.epoch);
        }
        self.first_frame_timestamp.get_or_insert(timestamp);
        self.last_frame_timestamp = Some(timestamp);
        self.frame_count += 1;
    }

    fn snapshot(&self) -> Option<StreamCadenceSnapshot> {
        let (first, last) = (self.first_frame_timestamp?, self.last_frame_timestamp?);
        if self.frame_count < 2 || last <= first {
            return None;
        }
        let intervals = self.frame_count - 1;
        let elapsed = last - first;
        Some(StreamCadenceSnapshot {
            observed_frame_count: self.frame_count,
            elapsed_nanoseconds: elapsed,
            average_interval_nanoseconds: elapsed / intervals,
            average_frames_per_second: intervals as f64 * 1_000_000_000.0 / elapsed as f64,
        })
    }

    fn reset(&mut self, epoch: Option<u64>) {
        *self = Self { epoch, ..Self::default() };
    }
}

pub(crate) fn validated_stream_duration(seconds: f64) -> TrailClientResult<Duration> {
    let nanoseconds = seconds * 1_000_000_000.0;
    if !(seconds.is_finite() && seconds > 0.0 && nanoseconds <= i64::MAX as f64) {
        let mut error = TrailClientError::new(
            TrailClientErrorCode::InvalidArgument,
            "The stream duration must be a positive finite number of seconds.",
        );
        error.details = vec![TrailErrorDetail::new("duration", swift_double(seconds))];
        return Err(error);
    }
    Ok(Duration::from_nanos(nanoseconds.ceil() as u64))
}

struct StreamConsumption {
    termination: Option<StreamTermination>,
    error: Option<CommandError>,
    close_invoked: bool,
}

async fn consume_stream(
    stream: &mut CommandScreenStream,
    duration: Duration,
    json: bool,
    environment: &dyn CommandEnvironment,
    output: &TrailCommandOutput<'_>,
) -> StreamConsumption {
    let mut close_invoked = false;
    let events = &mut stream.events;
    let closer = &stream.closer;
    let outcome: Operation<StreamTermination> = async {
        let consume = async {
            let mut cadence = StreamCadenceTracker::default();
            while let Some(event) = events.next().await {
                let event = event?;
                let snapshot = cadence.observe(&event);
                output.stream_event(&event, snapshot, json)?;
                if matches!(event, ScreenStreamEvent::Closed(_)) {
                    return Ok(StreamTermination::RemoteClosed);
                }
            }
            Err(unterminated("The screen stream ended without a terminal event."))
        };
        tokio::pin!(consume);
        let first = tokio::select! {
            biased;
            finished = &mut consume => return finished,
            () = environment.wait_for_interrupt() => StreamTermination::Interrupted,
            waited = environment.wait_for_duration(duration) => {
                waited?;
                StreamTermination::DurationElapsed
            }
        };
        // The events keep being read while close releases the connection's lease: that is what
        // turns it into a clean close.
        close_invoked = true;
        let close = async { closer.close().await.map_err(CommandError::from) };
        tokio::try_join!(close, &mut consume).map(|_| first)
    }
    .await;
    match outcome {
        Ok(termination) => StreamConsumption { termination: Some(termination), error: None, close_invoked },
        Err(error) => StreamConsumption { termination: None, error: Some(error), close_invoked },
    }
}

fn unterminated(message: &str) -> CommandError {
    let mut error = TrailClientError::new(TrailClientErrorCode::DaemonUnavailable, message);
    error.retryable = true;
    error.into()
}

/// A stream that already ended in an error reports that same error from close: the stream's
/// failure, not a cleanup one.
fn is_same_terminal(close: &TrailClientError, stream: &CommandError) -> bool {
    matches!(stream, CommandError::Client(stream) if close.code == stream.code
        && close.correlation_id == stream.correlation_id
        && close.message == stream.message)
}

#[async_trait]
impl TrailRun for StreamCommand {
    async fn run(self: Box<Self>, environment: &dyn CommandEnvironment) -> Result<(), CommandFailure> {
        let output = TrailCommandOutput::new(environment);
        let outcome: Operation = async {
            let duration = validated_stream_duration(self.duration_seconds.unwrap_or(5.0))?;
            let selected = select_device(self.device.as_deref(), environment)?;
            let mut stream = with_progress(
                environment,
                self.json,
                "Opening stream…",
                environment.open_screen_stream(&selected),
            )
            .await?;
            let consumption = consume_stream(&mut stream, duration, self.json, environment, &output).await;
            let mut failure = consumption.error;
            if !consumption.close_invoked
                && let Err(error) = stream.closer.close().await
            {
                match &failure {
                    Some(found) if !is_same_terminal(&error, found) => {
                        output.cleanup_failure(&error, "Screen stream close");
                    }
                    Some(_) => {}
                    None => failure = Some(error.into()),
                }
            }
            if let Some(failure) = failure {
                return Err(failure);
            }
            match consumption.termination {
                Some(termination) => output.stream_stopped(termination, self.json),
                None => Ok(()),
            }
        }
        .await;
        output.finish("stream", self.json, outcome)
    }
}
