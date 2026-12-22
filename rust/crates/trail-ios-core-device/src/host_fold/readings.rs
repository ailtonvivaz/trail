//! The reading streams: subscribing, taking readings in, publishing the geometry and handling a
//! stream that ends.

use trail_base::stream::ThrowingEventStream;
use trail_base::{OwnedTask, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::DevicePhysicalOrientation;

use super::mapping::describe;
use super::{IosHostFoldController, State, shutting_down};
use crate::display_report::IosCoreDeviceDisplayReport;
use crate::lit_panel_settle::IosLitPanelState;
use crate::motion::{IosDeviceMotionStateSample, IosHingeAngleSample};

impl IosHostFoldController {
    pub(super) async fn start_monitoring(&self) -> TrailResult<()> {
        let verified = {
            let state = self.lock();
            if state.is_closed {
                return Err(shutting_down());
            }
            state.hinge_verified
        };
        if !verified {
            let capabilities = self.hardware.motion_capabilities().await?;
            if !capabilities.hinge_angle {
                return Err(TrailError::new(
                    TrailErrorCode::CapabilityUnavailable,
                    "This device has no hinge to read or move.",
                )
                .detail("capability", "fold"));
            }
            let mut state = self.lock();
            // `close()` may have run while this waited: never subscribe on closed hardware.
            if state.is_closed {
                return Err(shutting_down());
            }
            state.hinge_verified = true;
            state.reads_motion_state = capabilities.device_motion_state;
        }
        let mut state = self.lock();
        if !state.monitors.is_empty() {
            return Ok(());
        }
        if state.is_closed {
            return Err(shutting_down());
        }
        state.monitor_failure = None;
        state.monitor_generation += 1;
        let generation = state.monitor_generation;
        let hinge = self.hardware.hinge_angles();
        let reports = self.hardware.display_reports();
        let motion_states = state.reads_motion_state.then(|| self.hardware.device_motion_states());
        let mut monitors = vec![
            self.monitor(hinge, Self::observe_hinge_sample, move |controller, error| {
                controller.monitor_ended("hinge", generation, error);
            }),
            self.monitor(reports, Self::observe_report, move |controller, error| {
                controller.monitor_ended("display", generation, error);
            }),
        ];
        // Enrichment only: if it ends, orientation falls back to what this Session set and the
        // reported rotation, and the fold keeps working.
        if let Some(motion_states) = motion_states {
            monitors.push(self.monitor(motion_states, Self::observe_motion, move |controller, error| {
                controller.motion_state_ended(generation, error);
            }));
        }
        state.monitors = monitors;
        Ok(())
    }

    /// Takes in every reading of `stream` (`first` marks the one a new subscription sends first),
    /// then reports how it ended.
    fn monitor<T: Send + 'static>(
        &self,
        mut stream: ThrowingEventStream<T, TrailError>,
        observe: fn(&Self, T, bool),
        ended: impl FnOnce(&Self, Option<TrailError>) + Send + 'static,
    ) -> OwnedTask<()> {
        let weak = self.weak.clone();
        OwnedTask::spawn(async move {
            let mut first = true;
            let error = loop {
                match stream.next().await {
                    Ok(Some(reading)) => {
                        let Some(controller) = weak.upgrade() else { return };
                        observe(&controller, reading, first);
                        first = false;
                    }
                    Ok(None) => break None,
                    Err(error) => break Some(error),
                }
            };
            if let Some(controller) = weak.upgrade() {
                ended(&controller, error);
            }
        })
    }

    /// `first`: the reading a new subscription sends first, the current value. It signals only when
    /// it differs from what this Session already knew (it changed while no stream was open); the
    /// same value again is no change, and signalling it would make every re-subscription look like
    /// one (a stream that keeps ending would loop re-reads).
    fn observe_hinge_sample(&self, sample: IosHingeAngleSample, first: bool) {
        LOG.debug(
            "Hinge reading",
            &[
                ("degrees", LogValue::public(sample.degrees)),
                ("uptime", LogValue::public(sample.uptime)),
                ("first", LogValue::public(first)),
            ],
        );
        let mut state = self.lock();
        let changed = state.latest_angle != Some(sample.degrees);
        state.latest_angle = Some(sample.degrees);
        if let Some(observer) = &state.hinge_observer {
            observer(sample.degrees);
        }
        state.settle.observe_angle(sample.degrees, sample.uptime);
        self.evaluate_geometry(&mut state);
        Self::signal_reading(&mut state, first, changed);
    }

    fn signal_reading(state: &mut State, first: bool, changed: bool) {
        if !first {
            // A live stream: repeated ends are no longer "in a row".
            state.monitor_end_streak = 0;
        }
        if first && !changed {
            return;
        }
        state.change_subscribers.signal();
    }

    fn observe_motion(&self, sample: IosDeviceMotionStateSample, first: bool) {
        let mut state = self.lock();
        // The current orientation (`propertyA`) tracked every pose and Device Hub change measured
        // on iPhone Duo; the second field did not follow the same values. A flat or unknown reading
        // keeps the last upright one.
        let physical = match sample.orientation {
            DevicePhysicalOrientation::FaceUp | DevicePhysicalOrientation::FaceDown => state.reported_orientation,
            DevicePhysicalOrientation::Unknown => None,
            orientation => Some(orientation),
        };
        if state.pending_orientation.is_some_and(|(pending, _)| physical == Some(pending)) {
            state.pending_orientation = None;
        }
        let changed = physical != state.last_motion_reading;
        state.last_motion_reading = physical;
        if physical == state.reported_orientation {
            if !first {
                state.monitor_end_streak = 0;
            }
            return;
        }
        state.reported_orientation = physical;
        self.evaluate_geometry(&mut state);
        Self::signal_reading(&mut state, first, changed);
    }

    fn motion_state_ended(&self, generation: u64, error: Option<TrailError>) {
        let mut state = self.lock();
        // The whole subscription may have ended already (`monitor_ended`): the next one sends the
        // motion state again, and its end is signalled (with its backoff) there.
        if generation != state.monitor_generation || state.monitors.is_empty() {
            return;
        }
        LOG.debug(
            "Device motion state stream ended; orientation falls back to the Session's",
            &[("cause", cause(error.as_ref()))],
        );
        state.reported_orientation = None;
        self.evaluate_geometry(&mut state);
        // Within a run of ends with no fresh reading, the monitor end's backoff signals instead:
        // an immediate signal here would keep the re-subscription loop going.
        if state.monitor_end_streak == 0 {
            state.change_subscribers.signal();
        }
    }

    fn observe_report(&self, report: IosCoreDeviceDisplayReport, first: bool) {
        let mut state = self.lock();
        let changed = state.latest_report.as_ref() != Some(&report);
        let at = self.now();
        state.settle.observe_report(&report, at);
        if changed {
            // Which panel the guest says is active, and each backlight, against the hinge readings:
            // the timeline that tells when the lit panel really changed.
            let panels: Vec<String> = report
                .integrated()
                .map(|display| {
                    format!(
                        "{}:{}/{}",
                        display.screen_id.map_or_else(|| "-".to_owned(), |id| id.to_string()),
                        display.is_active.map_or_else(|| "-".to_owned(), |active| active.to_string()),
                        display.backlight.map_or("-", |state| state.as_str()),
                    )
                })
                .collect();
            LOG.debug(
                "Display report",
                &[
                    ("panels", LogValue::private(panels.join(","))),
                    ("uptime", LogValue::public(at)),
                    ("state", LogValue::private(describe(state.settle.state(at)))),
                ],
            );
        }
        state.latest_report = Some(report);
        self.evaluate_geometry(&mut state);
        Self::signal_reading(&mut state, first, changed);
    }

    /// Publishes the lit panel's geometry when it settles on a new panel or rotation. While the
    /// panel is transitioning, it looks again once the settle window has passed: the machine
    /// settles by time as well as by readings.
    pub(super) fn evaluate_geometry(&self, state: &mut State) {
        if state.is_closed {
            return;
        }
        let Some(observer) = state.geometry_observer.clone() else { return };
        let IosLitPanelState::Settled(panel, _) = state.settle.state(self.now()) else {
            self.schedule_evaluation(state);
            return;
        };
        let geometry = match self.panel_geometry(state, panel) {
            Ok(geometry) => geometry,
            Err(error) => {
                LOG.debug(
                    "Lit-panel geometry unavailable",
                    &[("panel", LogValue::private(panel.as_str())), ("cause", LogValue::error(&error))],
                );
                return;
            }
        };
        if state.published_geometry == Some(geometry) {
            return;
        }
        state.published_geometry = Some(geometry);
        observer(geometry);
    }

    fn schedule_evaluation(&self, state: &mut State) {
        let delay = std::time::Duration::from_secs_f64(state.settle.policy.settle_seconds.max(0.05))
            + std::time::Duration::from_millis(50);
        state.pending_evaluation = Some(self.after(delay, |controller| {
            controller.evaluate_geometry(&mut controller.lock());
        }));
    }

    /// A stream that ends leaves the readings stale: a wait in flight fails with the cause, and the
    /// next read or change subscribes again (each stream sends the current state first).
    fn monitor_ended(&self, stream: &'static str, generation: u64, error: Option<TrailError>) {
        let mut state = self.lock();
        if state.is_closed || state.monitors.is_empty() || generation != state.monitor_generation {
            return;
        }
        LOG.debug(
            "Fold monitor stream ended",
            &[("stream", LogValue::private(stream)), ("cause", cause(error.as_ref()))],
        );
        state.monitor_failure = Some(error.unwrap_or_else(|| {
            TrailError::new(TrailErrorCode::DeviceNotReady, "The iOS Simulator stopped reporting the fold.")
                .retryable(true)
                .detail("stream", stream)
        }));
        state.monitors.clear();
        // Observers read again: the read subscribes again or reports why it cannot. A stream that
        // ends again before any fresh reading waits a growing delay first, so a CoreDevice that
        // ends its streams right away cannot loop re-reads.
        state.monitor_end_streak += 1;
        state.pending_end_signal = None;
        if state.monitor_end_streak <= 1 {
            state.change_subscribers.signal();
            return;
        }
        let exponent = (state.monitor_end_streak - 2).min(16);
        let delay =
            self.timing.monitor_end_backoff.saturating_mul(1 << exponent).min(self.timing.monitor_end_backoff_maximum);
        LOG.debug(
            "Fold monitor ended again without a fresh reading; signalling observers later",
            &[
                ("streak", LogValue::public(state.monitor_end_streak)),
                ("delayMs", LogValue::public(delay.as_millis() as u64)),
            ],
        );
        // A newer end replaces this wait and a close drops it: that one decides.
        state.pending_end_signal = Some(self.after(delay, |controller| {
            let state = controller.lock();
            if !state.is_closed {
                state.change_subscribers.signal();
            }
        }));
    }

    pub(super) fn throw_if_monitor_failed(&self) -> TrailResult<()> {
        self.lock().monitor_failure.take().map_or(Ok(()), Err)
    }
}

fn cause(error: Option<&TrailError>) -> LogValue {
    error.map_or_else(|| LogValue::private("finished"), LogValue::private)
}
