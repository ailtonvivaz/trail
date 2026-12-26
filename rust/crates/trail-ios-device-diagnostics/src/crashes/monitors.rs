//! The termination channels: which processes get one, and what their events tell.

use std::sync::Arc;

use trail_diagnostics::CrashProcessExit;
use trail_ios_device_contracts::{
    IosDeviceChannelEvent, IosDeviceProcessTermination, IosDeviceServiceFailure, IosDeviceServicesJson,
};
use trail_logging::LogValue;

use super::watcher::{ChannelEvent, Monitor};
use crate::{IosDeviceCrashWatcher, IosDeviceToolsLog};

impl IosDeviceCrashWatcher {
    pub(super) async fn handle(self: &Arc<Self>, received: ChannelEvent) {
        {
            let state = self.state();
            let current = state.monitors.get(&received.pid).is_some_and(|monitor| monitor.token == received.token);
            if state.stopped || !current {
                return;
            }
        }
        match received.event {
            IosDeviceChannelEvent::Element(data) => {
                let termination = IosDeviceServicesJson::decode_termination(&data).unwrap_or_else(|error| {
                    IosDeviceToolsLog::CRASHES.debug(
                        "termination status unreadable",
                        &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                    );
                    // The pid still ended: only the signal is unknown.
                    IosDeviceProcessTermination {
                        pid: received.pid,
                        terminating_signal: None,
                        was_core_dump_created: None,
                        exit_code: None,
                    }
                });
                self.termination_reported(&termination);
            }
            IosDeviceChannelEvent::Ended(failure) => self.channel_dropped(received.pid, failure).await,
            IosDeviceChannelEvent::Issue(text) => IosDeviceToolsLog::CRASHES.debug(
                "termination channel event unreadable",
                &[("device", LogValue::id(&self.udid)), ("detail", LogValue::private(text))],
            ),
        }
    }

    /// The channel ended with no status: reopen it once, else only log. Never ends the watch.
    async fn channel_dropped(&self, pid: u32, failure: Option<IosDeviceServiceFailure>) {
        {
            let mut state = self.state();
            let Some(reopened) = state.monitors.get(&pid).map(|monitor| monitor.reopened) else {
                return;
            };
            IosDeviceToolsLog::CRASHES.debug(
                "termination channel dropped",
                &[
                    ("device", LogValue::id(&self.udid)),
                    ("reopened", LogValue::private(reopened)),
                    (
                        "error",
                        LogValue::private(failure.as_ref().map_or("ended without status", |failure| failure.message())),
                    ),
                ],
            );
            state.monitors.remove(&pid);
            if reopened || !state.tracked.contains_key(&pid) {
                state.unmonitorable.insert(pid);
                return;
            }
        }
        self.open_monitor(pid, true).await;
    }

    /// The device said `pid` is gone: reports it unless Trail asked for it.
    pub(super) fn termination_reported(self: &Arc<Self>, termination: &IosDeviceProcessTermination) {
        let pid = termination.pid;
        let (channel, process) = {
            let mut state = self.state();
            let channel = state.monitors.remove(&pid).and_then(|monitor| monitor.channel);
            let process = state.tracked.remove(&pid);
            if process.is_some() {
                state.terminated.insert(pid);
            }
            (channel, process)
        };
        self.close(channel.into_iter().collect());
        let Some(process) = process else {
            return;
        };
        self.exited(pid, process, (self.now)(), Some(termination));
        // A process ended: another may have taken its place, and a monitor slot is free.
        self.request_refresh();
    }

    /// True for a fatal signal or a core dump; `SIGKILL`/`SIGTERM` and a plain exit are not by
    /// themselves.
    pub fn is_crash_like(termination: &IosDeviceProcessTermination) -> bool {
        CrashProcessExit::fatal(termination.terminating_signal, termination.was_core_dump_created)
    }

    pub(super) fn description(termination: &IosDeviceProcessTermination) -> Option<String> {
        let mut parts = Vec::new();
        if let Some(signal) = termination.terminating_signal {
            parts.push(format!("signal={signal}"));
        }
        if termination.was_core_dump_created == Some(true) {
            parts.push("coreDump=true".to_owned());
        }
        if let Some(code) = termination.exit_code {
            parts.push(format!("exitCode={code}"));
        }
        Some(parts.join(" ")).filter(|text| !text.is_empty())
    }

    /// Opens monitors for the tracked processes worth one (the app under test, or one Trail opened)
    /// that have none, in priority order (app under test, opened by Trail, newest pid), up to the
    /// cap. Other app processes get none: each channel is a service connection on the phone. At the
    /// cap, a process of a higher rank takes the slot of the lowest-ranked monitored one: an app
    /// relaunched by Trail gets a new pid and must be watched.
    pub(super) async fn fill_monitors(&self, under_test: Option<String>) {
        let under_test = under_test.as_deref();
        let candidates = {
            let state = self.state();
            let mut candidates: Vec<(bool, bool, u32)> = state
                .tracked
                .keys()
                .filter(|pid| !state.monitors.contains_key(pid) && !state.unmonitorable.contains(pid))
                .map(|pid| state.rank(*pid, under_test))
                .filter(|(is_under_test, by_trail, _)| *is_under_test || *by_trail)
                .collect();
            candidates.sort_unstable_by(|lhs, rhs| rhs.cmp(lhs));
            candidates
        };
        for (_, _, pid) in candidates {
            let evicted = {
                let mut state = self.state();
                if state.stopped {
                    return;
                }
                if state.monitors.len() < self.configuration.maximum_monitored_processes {
                    None
                } else {
                    let candidate = state.rank(pid, under_test);
                    let lowest = state.monitors.keys().map(|pid| state.rank(*pid, under_test)).min();
                    let Some(lowest) = lowest.filter(|lowest| (candidate.0 || candidate.1) && *lowest < candidate)
                    else {
                        return;
                    };
                    // The process stays tracked, and the next re-reading tells if it left.
                    state.monitors.remove(&lowest.2).map(|monitor| (lowest.2, monitor.channel))
                }
            };
            if let Some((evicted, channel)) = evicted {
                self.close(channel.into_iter().collect());
                IosDeviceToolsLog::CRASHES.debug(
                    "termination channel yielded to a higher-priority process",
                    &[("device", LogValue::id(&self.udid)), ("pid", LogValue::public(i64::from(evicted)))],
                );
            }
            self.open_monitor(pid, false).await;
        }
    }

    async fn open_monitor(&self, pid: u32, reopened: bool) {
        let token = {
            let mut state = self.state();
            if state.stopped {
                return;
            }
            state.next_token += 1;
            let token = state.next_token;
            state.monitors.insert(pid, Monitor { token, channel: None, reopened });
            token
        };
        let sink = self.channel_sink.clone();
        let opened = self
            .services
            .open_termination_monitor(
                pid,
                Arc::new(move |event| {
                    sink.send(ChannelEvent { pid, token, event });
                }),
            )
            .await;
        match opened {
            Ok(channel) => {
                let unused = {
                    let mut state = self.state();
                    let stopped = state.stopped;
                    match state.monitors.get_mut(&pid) {
                        Some(monitor) if !stopped && monitor.token == token => {
                            monitor.channel = Some(channel);
                            None
                        }
                        _ => Some(channel),
                    }
                };
                match unused {
                    Some(channel) => self.close(vec![channel]),
                    None => IosDeviceToolsLog::CRASHES.debug(
                        "termination channel opened",
                        &[
                            ("device", LogValue::id(&self.udid)),
                            ("pid", LogValue::public(i64::from(pid))),
                            ("reopened", LogValue::public(reopened)),
                        ],
                    ),
                }
            }
            Err(error) => {
                {
                    let mut state = self.state();
                    if state.monitors.get(&pid).is_some_and(|monitor| monitor.token == token) {
                        state.monitors.remove(&pid);
                    }
                    state.unmonitorable.insert(pid);
                }
                IosDeviceToolsLog::CRASHES.debug(
                    "termination channel not opened",
                    &[("device", LogValue::id(&self.udid)), ("error", LogValue::error(&error))],
                );
            }
        }
    }
}
