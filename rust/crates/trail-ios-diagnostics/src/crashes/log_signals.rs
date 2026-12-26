//! The crash lines processes write about themselves, from one narrowed `log stream`.

use std::sync::Arc;
use std::time::{Duration, SystemTime};

use tokio_util::sync::CancellationToken;
use trail_base::{EventSender, TrailResult};
use trail_diagnostics::{CrashEvidence, CrashLogSignalReader, LogFollowLimits};
use trail_ios_shared::{IosLogBackfillParser, IosLogFollowLine};
use trail_ios_toolchain::SimulatorCommand;
use trail_logging::LogValue;

use super::LOG;
use super::crash_watcher::UserProcesses;
use crate::{IosSimulatorLogFollowing, IosSimulatorLogSourceEvent};

const FIRST_REOPEN_DELAY: Duration = Duration::from_secs(1);
const LONGEST_REOPEN_DELAY: Duration = Duration::from_secs(30);

pub(super) struct LogSignals {
    pub(super) follower: Arc<dyn IosSimulatorLogFollowing>,
    pub(super) command: SimulatorCommand,
    pub(super) maximum_line_bytes: usize,
    pub(super) processes: Arc<UserProcesses>,
    pub(super) output: EventSender<TrailResult<CrashEvidence>>,
}

impl LogSignals {
    /// Reads the stream, and reopens it when it ends, until `stop`.
    pub(super) async fn run(self, stop: CancellationToken) {
        let mut delay = FIRST_REOPEN_DELAY;
        while !stop.is_cancelled() {
            let opened = tokio::select! {
                () = stop.cancelled() => return,
                opened = self.follower.open(
                    self.command.clone(),
                    self.maximum_line_bytes,
                    LogFollowLimits::MAXIMUM_BUFFERED_EVENTS,
                ) => opened,
            };
            let ended = match opened {
                Ok(mut source) => {
                    delay = FIRST_REOPEN_DELAY;
                    let ended = tokio::select! {
                        () = stop.cancelled() => Ok(()),
                        ended = async {
                            while let Some(event) = source.events.next().await {
                                self.read(event?).await;
                            }
                            TrailResult::Ok(())
                        } => ended,
                    };
                    source.close().await;
                    ended
                }
                Err(error) => Err(error),
            };
            if let Err(error) = ended {
                LOG.debug(
                    "Crash log stream ended; reopening",
                    &[("device", LogValue::id(self.processes.udid())), ("cause", LogValue::error(&error))],
                );
            }
            tokio::select! {
                () = stop.cancelled() => return,
                () = tokio::time::sleep(delay) => {}
            }
            delay = (delay * 2).min(LONGEST_REOPEN_DELAY);
        }
    }

    async fn read(&self, event: IosSimulatorLogSourceEvent) {
        let IosSimulatorLogSourceEvent::Line(raw) = event else { return };
        let IosLogFollowLine::Entry(entry) =
            IosLogBackfillParser::new().parse_follow_line(&raw, self.maximum_line_bytes)
        else {
            return;
        };
        let Some(signal) = CrashLogSignalReader::new().signal(&entry, SystemTime::now()) else { return };
        if let Some(pid) = signal.pid
            && !self.processes.is_user_application(pid).await
        {
            LOG.debug(
                "Crash log line of a system process ignored",
                &[("device", LogValue::id(self.processes.udid())), ("pid", LogValue::public(pid))],
            );
            return;
        }
        self.output.send(Ok(CrashEvidence::LogSignal(signal)));
    }
}
