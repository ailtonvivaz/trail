//! Changing the fold: the hinge sweep, the orientation and the wait for the expected panel.

use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_device::{DeviceFoldChangeRequest, DeviceFoldDrive, DeviceFoldState, DeviceFoldTarget};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::DevicePhysicalOrientation;

use super::IosHostFoldController;
use super::mapping::describe;
use crate::lit_panel_settle::{IosFoldPanel, IosLitPanelState};
use crate::virtual_machine_control::IosVirtualMachineControl;

impl IosHostFoldController {
    pub async fn change(&self, request: DeviceFoldChangeRequest) -> TrailResult<DeviceFoldState> {
        self.start_monitoring().await?;
        let target = request.target;
        let current = self.settled_panel(None, self.timing.read_settle_timeout).await?;
        let expected = target.expected_posture().map(Self::panel);
        // The guest switches panels on the way out of (or into) the closed fold, with hysteresis:
        // a cover-lit pose is reached opening from 0°, and so is the inner panel from a partly open
        // cover (measured, Xcode 27.2: from a 70° tent, 110° keeps the cover lit, and from 0° it
        // lights the inner panel).
        let passes_through_closed = {
            let state = self.lock();
            (target.is_reached_from_closed() && current == IosFoldPanel::Inner)
                || (expected == Some(IosFoldPanel::Inner)
                    && current == IosFoldPanel::Cover
                    && state.latest_angle.unwrap_or(0.0) > state.settle.policy.closed_at_or_below_degrees)
        };
        if passes_through_closed {
            // Coming down from open keeps the inner panel lit well below a cover-lit pose's angle.
            self.move_hinge(DeviceFoldTarget::FOLDED_ANGLE_DEGREES, request.sweep_milliseconds).await?;
            self.settled_panel(Some(IosFoldPanel::Cover), self.timing.panel_settle_timeout).await?;
        }
        let lit_before_sweep = if passes_through_closed { IosFoldPanel::Cover } else { current };
        let changes_panel = expected.is_some_and(|expected| expected != lit_before_sweep);
        let mut wanted = request.orientation;
        let held = self.lock().orientation;
        if changes_panel
            && let Some(held) = held
            && held != DevicePhysicalOrientation::Portrait
        {
            // Held on its side (a tent), the device keeps the cover lit when it opens, even flat to
            // 130° (measured, Xcode 27.2): stand it upright before moving to another panel.
            self.set_orientation(DevicePhysicalOrientation::Portrait).await?;
            // A change that names no orientation leaves the device held as it was: it turns back
            // once the new panel is lit.
            wanted = wanted.or(Some(held));
        }
        // Without a panel to light on the way, the device turns while the hinge sweeps, as a hand
        // does; a new panel must light upright first, so the turn then follows it. Turned at the
        // closed fold on the way to a tent, the guest lights the inner panel for a moment about a
        // second after the cover settles (measured, Xcode 27.2): it turns after the sweep.
        let turns_while_sweeping = !changes_panel && !passes_through_closed;
        if turns_while_sweeping && let Some(wanted) = wanted {
            self.set_orientation(wanted).await?;
        }
        self.move_hinge(target.angle_degrees(), request.sweep_milliseconds).await?;
        if expected.is_some() {
            self.settled_panel(expected, self.timing.panel_settle_timeout).await?;
        }
        if !turns_while_sweeping && let Some(wanted) = wanted {
            self.set_orientation(wanted).await?;
        }
        let reached = self.settled_panel(expected, self.timing.panel_settle_timeout).await?;
        self.fold_state(&mut self.lock(), reached)
    }

    /// Applies a continuous drive at once: the hinge with no sweep and no wait for a panel. The
    /// geometry observer reports any panel the guest lights afterwards.
    pub async fn drive(&self, drive: DeviceFoldDrive) -> TrailResult<()> {
        self.start_monitoring().await?;
        match drive {
            DeviceFoldDrive::Hinge { degrees } => {
                let started = self.now();
                self.hardware.apply(IosVirtualMachineControl::Hinge { degrees }).await?;
                LOG.debug(
                    "Fold drive applied",
                    &[
                        ("degrees", LogValue::public(degrees)),
                        ("applyMs", LogValue::public((self.now() - started) * 1_000.0)),
                    ],
                );
                // The commanded angle marks the fold as moving right away, so a panel the guest
                // lights on the way is published only once it settles (the readings follow).
                let mut state = self.lock();
                let now = self.now();
                state.settle.observe_angle(degrees, now);
                self.evaluate_geometry(&mut state);
                state.change_subscribers.signal();
            }
        }
        Ok(())
    }

    /// Turns the foldable through its orientation control, keeping the turn with the hinge readings
    /// (the reported rotation follows the interface, not the device).
    pub async fn set_orientation(&self, wanted: DevicePhysicalOrientation) -> TrailResult<()> {
        self.start_monitoring().await?;
        let control = Self::control_for(wanted)?;
        self.hardware.apply(IosVirtualMachineControl::Orientation(control)).await?;
        let mut state = self.lock();
        state.orientation = Some(wanted);
        state.change_subscribers.signal();
        if state.reads_motion_state {
            let confirm = self.timing.orientation_confirm;
            state.pending_orientation = Some((wanted, self.now() + confirm.as_secs_f64()));
            // Unconfirmed past the deadline, the reading wins again: publish it.
            let clock = self.clock.clone();
            let weak = self.weak.clone();
            let deadline = trail_base::monotonic_deadline(confirm + Duration::from_millis(10), clock.now());
            tokio::spawn(async move {
                clock.sleep_until(deadline).await;
                if let Some(controller) = weak.upgrade() {
                    controller.evaluate_geometry(&mut controller.lock());
                }
            });
        }
        self.evaluate_geometry(&mut state);
        Ok(())
    }

    /// Waits until the settle machine names a panel (`expected`, when given).
    pub(super) async fn settled_panel(
        &self,
        expected: Option<IosFoldPanel>,
        timeout: Duration,
    ) -> TrailResult<IosFoldPanel> {
        let deadline = self.now() + timeout.as_secs_f64();
        let mut last: IosLitPanelState;
        loop {
            self.throw_if_monitor_failed()?;
            last = self.lock().settle.state(self.now());
            if let IosLitPanelState::Settled(panel, _) = last
                && expected.is_none_or(|expected| expected == panel)
            {
                return Ok(panel);
            }
            if self.now() >= deadline {
                break;
            }
            self.clock.sleep_for(self.timing.poll).await;
        }
        // A read names the panel it can: a hinge dragged slowly keeps the fold moving past any
        // deadline, and failing the read then would fail every observer of a healthy device.
        if expected.is_none()
            && let Some(panel) = self.lock().settle.best_known_panel()
        {
            LOG.debug(
                "Lit panel unsettled at the read deadline; reporting the best-known panel",
                &[("panel", LogValue::private(panel.as_str())), ("state", LogValue::private(describe(last)))],
            );
            return Ok(panel);
        }
        let message = if expected.is_none() {
            "The lit panel of the foldable did not settle in time."
        } else {
            "The foldable did not light the expected panel in time."
        };
        let mut error =
            TrailError::new(TrailErrorCode::Timeout, message).retryable(true).detail("state", describe(last));
        if let Some(expected) = expected {
            error = error.detail("expectedPanel", expected.as_str());
        }
        Err(error)
    }

    /// Plays a Device Hub-style sweep (ease-out, 60 Hz, paced by elapsed time so slow reports never
    /// stretch it), then waits for the guest's reading to reach the target.
    async fn move_hinge(&self, target: f64, sweep_milliseconds: u64) -> TrailResult<()> {
        let start = self.lock().latest_angle.unwrap_or(target);
        let duration = sweep_milliseconds as f64 / 1_000.0;
        let tolerance = self.timing.hinge_reach_tolerance_degrees;
        if duration > 0.0 && (target - start).abs() > tolerance {
            let began = self.now();
            loop {
                let progress = ((self.now() - began) / duration).min(1.0);
                let eased = 1.0 - (1.0 - progress).powi(3);
                let degrees = start + (target - start) * eased;
                self.hardware.apply(IosVirtualMachineControl::Hinge { degrees }).await?;
                if progress >= 1.0 {
                    break;
                }
                self.clock.sleep_for(self.timing.sweep_frame).await;
            }
        } else {
            self.hardware.apply(IosVirtualMachineControl::Hinge { degrees: target }).await?;
        }
        let deadline = self.now() + self.timing.hinge_reach_timeout.as_secs_f64();
        loop {
            self.throw_if_monitor_failed()?;
            if self.lock().latest_angle.is_some_and(|angle| (angle - target).abs() <= tolerance) {
                return Ok(());
            }
            if self.now() >= deadline {
                break;
            }
            self.clock.sleep_for(self.timing.poll).await;
        }
        let reading = self.lock().latest_angle.map_or_else(|| "none".to_owned(), |angle| format!("{angle:?}"));
        Err(TrailError::new(TrailErrorCode::Timeout, "The foldable's hinge did not reach the requested angle in time.")
            .retryable(true)
            .detail("targetDegrees", format!("{target:?}"))
            .detail("readingDegrees", reading))
    }
}
