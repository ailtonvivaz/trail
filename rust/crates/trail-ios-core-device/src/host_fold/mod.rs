//! The host authority for a foldable simulator: which panel is lit, its upright geometry, and the
//! fold itself.
//!
//! Hinge samples and display reports stream in for the life of the Session and feed
//! `IosLitPanelSettle`, the lit-panel rule Device Hub applies; a read, a geometry or a change only
//! reports a panel once that machine settles. The lit panel's geometry joins the device type's
//! panel shape with the rotation the guest reports for it, and every settled change of panel or
//! rotation is pushed to the geometry observer. A change sweeps the hinge Device Hub-style, sets
//! the device orientation of a pose, confirms the hinge reached its target from the guest's own
//! reading and waits, bounded, for the expected panel to light.

mod change;
mod mapping;
mod readings;

use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::time::Duration;

use trail_base::{
    Buffering, ContinuousRuntimeClock, EventStream, OwnedTask, SharedClock, TrailError, TrailErrorCode, TrailResult,
    event_stream, monotonic_deadline,
};
use trail_device::{DeviceFoldChangeSubscribers, DeviceFoldState};
use trail_ios_toolchain::LOG;
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry, ScreenPixelSize};

use crate::display_report::IosCoreDeviceDisplayReport;
use crate::fold_hardware::IosFoldHardware;
use crate::lit_panel_settle::{
    IosFoldPanel, IosFoldPanelLayout, IosLitPanelSettle, IosLitPanelSettlePolicy, IosLitPanelState,
};
use crate::native::system_uptime;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct IosHostFoldTiming {
    /// Readings must settle this soon for a status read.
    pub read_settle_timeout: Duration,
    /// After a sweep, the guest's hinge reading must reach the target this soon.
    pub hinge_reach_timeout: Duration,
    /// After the hinge reached its target, the expected panel must light this soon. SpringBoard
    /// takes seconds to swap panels; the settle machine's own timeout bounds an oscillation.
    pub panel_settle_timeout: Duration,
    pub poll: Duration,
    /// Device Hub plays its slider at 60 Hz.
    pub sweep_frame: Duration,
    /// A guest reading this close to the target counts as reached. Measured on iPhone Duo
    /// (Xcode 27.2): 110° reads 108.8°–109.6°, 70° reads 69.2°, 130° reads 128.3°–132.5°. Below
    /// `DevicePosePreset::MATCH_TOLERANCE_DEGREES`, so a reached pose is reported by name.
    pub hinge_reach_tolerance_degrees: f64,
    /// How long an orientation this Session set wins over the guest's motion state, which lags a
    /// set; past it, the reading wins again.
    pub orientation_confirm: Duration,
    /// A reading stream that ends again soon after the last one ended signals observers only after
    /// this delay, doubling up to `monitor_end_backoff_maximum`; a stream that delivers a fresh
    /// reading resets it. Keeps a CoreDevice that ends its streams right away from turning "ended →
    /// re-read → subscribe → ended" into a loop.
    pub monitor_end_backoff: Duration,
    pub monitor_end_backoff_maximum: Duration,
}

impl Default for IosHostFoldTiming {
    fn default() -> Self {
        Self {
            read_settle_timeout: Duration::from_secs(3),
            hinge_reach_timeout: Duration::from_secs(3),
            panel_settle_timeout: Duration::from_secs(8),
            poll: Duration::from_millis(50),
            sweep_frame: Duration::from_nanos(16_666_667),
            hinge_reach_tolerance_degrees: 5.0,
            orientation_confirm: Duration::from_secs(3),
            monitor_end_backoff: Duration::from_secs(1),
            monitor_end_backoff_maximum: Duration::from_secs(30),
        }
    }
}

/// Host uptime in seconds.
pub type IosUptime = Arc<dyn Fn() -> f64 + Send + Sync>;
/// Called with the controller's state locked: an observer must not call back into the controller.
pub type IosGeometryObserver = Arc<dyn Fn(ScreenGeometry) + Send + Sync>;
/// Called with the controller's state locked: an observer must not call back into the controller.
pub type IosHingeObserver = Arc<dyn Fn(f64) + Send + Sync>;

struct State {
    settle: IosLitPanelSettle,
    latest_angle: Option<f64>,
    latest_report: Option<IosCoreDeviceDisplayReport>,
    /// The device orientation this Session last set. It wins over the reported rotation, which
    /// follows the interface and stays put while the foreground app locks its orientation.
    orientation: Option<DevicePhysicalOrientation>,
    /// The physical orientation the guest's motion provider reports, set from anywhere (Device Hub
    /// included); it wins over the one this Session set. `None` when the provider has none.
    reported_orientation: Option<DevicePhysicalOrientation>,
    /// The last orientation any motion state stream read, kept when the stream ends, so the first
    /// reading of a new subscription can tell a change from the same value sent again.
    last_motion_reading: Option<DevicePhysicalOrientation>,
    /// An orientation this Session just set, until the guest reports it (or the deadline, host
    /// uptime, passes): the motion state lags a set by a few seconds, and its stale reading must
    /// not undo the change.
    pending_orientation: Option<(DevicePhysicalOrientation, f64)>,
    hinge_verified: bool,
    reads_motion_state: bool,
    monitors: Vec<OwnedTask<()>>,
    /// Tells a late end of a replaced subscription from the end of the current one.
    monitor_generation: u64,
    monitor_failure: Option<TrailError>,
    /// Reading streams that ended in a row without a fresh reading in between.
    monitor_end_streak: u32,
    /// The delayed "a stream ended" signal of a repeated end.
    pending_end_signal: Option<OwnedTask<()>>,
    is_closed: bool,
    geometry_observer: Option<IosGeometryObserver>,
    hinge_observer: Option<IosHingeObserver>,
    published_geometry: Option<ScreenGeometry>,
    pending_evaluation: Option<OwnedTask<()>>,
    /// Open `changes()` streams, told about every reading and every change this Session makes.
    change_subscribers: DeviceFoldChangeSubscribers,
}

pub struct IosHostFoldController {
    hardware: Arc<dyn IosFoldHardware>,
    layout: IosFoldPanelLayout,
    timing: IosHostFoldTiming,
    now: IosUptime,
    /// Owns every wait (poll, sweep frame, backoff, settle re-check); `now` stays the host uptime
    /// that the guest's samples are stamped with, so the two must advance together in a test.
    clock: SharedClock,
    weak: Weak<IosHostFoldController>,
    state: Mutex<State>,
}

fn shutting_down() -> TrailError {
    TrailError::new(TrailErrorCode::RunnerUnavailable, "The iOS Simulator Session is shutting down.")
}

impl IosHostFoldController {
    pub fn new(hardware: Arc<dyn IosFoldHardware>) -> Arc<Self> {
        Self::with(
            hardware,
            IosFoldPanelLayout::IPHONE_DUO,
            IosLitPanelSettlePolicy::default(),
            IosHostFoldTiming::default(),
            Arc::new(system_uptime),
            ContinuousRuntimeClock::shared(),
        )
    }

    pub fn with(
        hardware: Arc<dyn IosFoldHardware>,
        layout: IosFoldPanelLayout,
        policy: IosLitPanelSettlePolicy,
        timing: IosHostFoldTiming,
        now: IosUptime,
        clock: SharedClock,
    ) -> Arc<Self> {
        Arc::new_cyclic(|weak| Self {
            hardware,
            layout,
            timing,
            now,
            clock,
            weak: weak.clone(),
            state: Mutex::new(State {
                settle: IosLitPanelSettle::new(layout, policy),
                latest_angle: None,
                latest_report: None,
                orientation: None,
                reported_orientation: None,
                last_motion_reading: None,
                pending_orientation: None,
                hinge_verified: false,
                reads_motion_state: false,
                monitors: Vec::new(),
                monitor_generation: 0,
                monitor_failure: None,
                monitor_end_streak: 0,
                pending_end_signal: None,
                is_closed: false,
                geometry_observer: None,
                hinge_observer: None,
                published_geometry: None,
                pending_evaluation: None,
                change_subscribers: DeviceFoldChangeSubscribers::new(),
            }),
        })
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every critical section leaves the state whole.
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn now(&self) -> f64 {
        (self.now)()
    }

    /// Runs `action` on this controller after `delay` on its clock, unless it is gone by then.
    fn after(&self, delay: Duration, action: impl FnOnce(&Self) + Send + 'static) -> OwnedTask<()> {
        let clock = self.clock.clone();
        let weak = self.weak.clone();
        let deadline = monotonic_deadline(delay, clock.now());
        OwnedTask::spawn(async move {
            clock.sleep_until(deadline).await;
            if let Some(controller) = weak.upgrade() {
                action(&controller);
            }
        })
    }

    pub async fn state(&self) -> TrailResult<DeviceFoldState> {
        self.start_monitoring().await?;
        let panel = self.settled_panel(None, self.timing.read_settle_timeout).await?;
        self.fold_state(&mut self.lock(), panel)
    }

    /// Upright geometry of the lit panel, once the lit panel is settled and reported.
    ///
    /// Right after boot the hinge reading settles the panel before the guest's first display
    /// report arrives; the geometry needs that report (rotation), so it is awaited within the same
    /// read budget instead of failing the first read.
    pub async fn screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.start_monitoring().await?;
        let deadline = self.now() + self.timing.read_settle_timeout.as_secs_f64();
        let mut panel = self.settled_panel(None, self.timing.read_settle_timeout).await?;
        loop {
            let reported = self
                .lock()
                .latest_report
                .as_ref()
                .is_some_and(|report| report.display(self.layout.screen_id(panel)).is_some());
            if reported || self.now() >= deadline {
                break;
            }
            self.clock.sleep_for(self.timing.poll).await;
            self.throw_if_monitor_failed()?;
            if let IosLitPanelState::Settled(current, _) = self.lock().settle.state(self.now()) {
                panel = current;
            }
        }
        self.panel_geometry(&mut self.lock(), panel)
    }

    /// Calls `observer` with every hinge reading the guest reports (videos record them), and now
    /// with the latest one, when there is one.
    pub async fn observe_hinge(&self, observer: IosHingeObserver) -> TrailResult<()> {
        self.lock().hinge_observer = Some(observer.clone());
        self.start_monitoring().await?;
        if let Some(angle) = self.lock().latest_angle {
            observer(angle);
        }
        Ok(())
    }

    /// Starts the readings and calls `observer` with every settled change of lit panel or rotation
    /// (the current geometry first), until `close()`.
    pub async fn observe_geometry(&self, observer: IosGeometryObserver) -> TrailResult<()> {
        {
            let mut state = self.lock();
            state.geometry_observer = Some(observer);
            state.published_geometry = None;
        }
        self.start_monitoring().await?;
        self.evaluate_geometry(&mut self.lock());
        Ok(())
    }

    /// An unselected integrated panel just drew a live framebuffer frame (`native_pixel_size`).
    /// When closing onto the cover or opening upright, this confirms the panel lit seconds before
    /// CoreDevice's `Display.active` catches up. Held sideways (e.g. a 70° tent opened to 110°),
    /// the guest briefly renders the inner panel and then keeps the cover lit (measured on iPhone
    /// Duo), so sideways inner draws do not override the display report. `drawn_at`: when the frame
    /// was drawn, on the `now` clock (system uptime); `None` is now.
    pub fn observe_panel_drawn(&self, native_pixel_size: ScreenPixelSize, drawn_at: Option<f64>) {
        let mut state = self.lock();
        if state.is_closed {
            return;
        }
        let Some(panel) = self
            .hardware
            .screen_map()
            .and_then(|map| map.screen_id_matching(native_pixel_size))
            .and_then(|screen_id| self.layout.panel(Some(screen_id)))
        else {
            return;
        };
        if panel == IosFoldPanel::Inner && !self.is_upright_for_inner_confirmation(&mut state) {
            return;
        }
        let at = drawn_at.unwrap_or_else(|| self.now());
        state.settle.observe_panel_drawn(panel, at);
        LOG.debug(
            "Fold panel drawn confirmed",
            &[
                ("panel", trail_logging::LogValue::private(panel.as_str())),
                ("uptime", trail_logging::LogValue::public(at)),
                ("state", trail_logging::LogValue::private(mapping::describe(state.settle.state(at)))),
            ],
        );
        self.evaluate_geometry(&mut state);
        state.change_subscribers.signal();
    }

    fn is_upright_for_inner_confirmation(&self, state: &mut State) -> bool {
        matches!(
            self.physical_orientation(state, IosFoldPanel::Cover),
            Some(DevicePhysicalOrientation::Portrait | DevicePhysicalOrientation::PortraitUpsideDown)
        )
    }

    pub fn close(&self) {
        {
            let mut state = self.lock();
            if state.is_closed {
                return;
            }
            state.is_closed = true;
            state.monitors.clear();
            state.pending_evaluation = None;
            state.pending_end_signal = None;
            state.geometry_observer = None;
            state.change_subscribers.finish_all();
        }
        self.hardware.close();
    }

    /// "The fold may have changed", for observers that re-read `state()` on a signal: every hinge
    /// reading, display report and physical orientation change the CoreDevice streams push (Device
    /// Hub's slider and picker included), every change this Session makes, and the end of a reading
    /// stream (the next read subscribes again). No device round trip: the readings are already
    /// streamed in. The lit panel settles by time after the last reading, which `state()` waits
    /// for. Ends with `close()`; fails `capability_unavailable` without a hinge.
    pub async fn changes(&self) -> TrailResult<EventStream<()>> {
        self.start_monitoring().await?;
        let mut state = self.lock();
        // `close()` may have run while this waited: `finish_all()` is behind us, so a subscriber
        // added now would never end (and its observer would hold the Session's lease).
        if state.is_closed {
            LOG.debug("Fold change signal requested while the Session closed; ended at once", &[]);
            let (sender, stream) = event_stream(Buffering::Newest(1));
            sender.finish();
            return Ok(stream);
        }
        Ok(state.change_subscribers.add())
    }
}
