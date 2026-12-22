//! Which panel is lit, how it is turned, and who follows it.

use std::collections::HashMap;
use std::sync::Arc;

use tokio::task::AbortHandle;
use trail_base::{Buffering, EventSender, EventStream, TrailError, TrailErrorCode, TrailResult, event_stream};
use trail_ios_core_device::{
    IosCoreDeviceDisplayRotation, IosFoldHardware, IosHostFoldController, IosSimulatorPurpleOrientation,
    IosSingleDisplayTurn, native::system_uptime,
};
use trail_ios_toolchain::native::{IosSimulatorPrivateFrameworks, resolve_simulator_device};
use trail_ios_toolchain::{IosSimulatorToolchainResolver, LOG};
use trail_logging::LogValue;
use trail_runtime::{DevicePhysicalOrientation, ScreenGeometry};

use super::{IosSimulatorSessionConnection, locked};

#[derive(Default)]
pub(super) struct DisplayState {
    pub(super) screenshot_geometry_seed: Option<ScreenGeometry>,
    /// The `SimDeviceType`'s portrait geometry, read once per generation.
    pub(super) host_geometry_seed: Option<ScreenGeometry>,
    /// Integrated panels of the `SimDeviceType`, read once per generation.
    panel_count: Option<usize>,
    lit_panel_observer_attached: bool,
    /// The lit-panel and fold authority of a multi-panel device, created on first use.
    host_fold: Option<Arc<IosHostFoldController>>,
    /// The CoreDevice display reports of a single-display device, while its stream is open.
    single_display: Option<SingleDisplayObserver>,
    /// The single display's reported interface rotation and the orientation Trail held it in.
    turn: IosSingleDisplayTurn,
    /// Subscribers of the geometry signal on a single-display device, told on each turn.
    subscribers: HashMap<u64, EventSender<()>>,
    next_subscriber: u64,
    closed: bool,
}

struct SingleDisplayObserver {
    hardware: Arc<dyn IosFoldHardware>,
    task: AbortHandle,
}

/// What the teardown still has to close.
pub(super) struct ClosedDisplay {
    pub(super) host_fold: Option<Arc<IosHostFoldController>>,
    pub(super) single_display_hardware: Option<Arc<dyn IosFoldHardware>>,
}

impl DisplayState {
    pub(super) fn close(&mut self) -> ClosedDisplay {
        self.closed = true;
        // Dropping the senders ends the geometry signals.
        self.subscribers.clear();
        let single = self.single_display.take();
        if let Some(observer) = &single {
            observer.task.abort();
        }
        ClosedDisplay {
            host_fold: self.host_fold.take(),
            single_display_hardware: single.map(|observer| observer.hardware),
        }
    }
}

impl IosSimulatorSessionConnection {
    /// A multi-panel device: the lit panel's host geometry. A single-panel device: the host's
    /// geometry with the turn Trail sent or CoreDevice reported.
    pub(super) async fn current_screen_geometry(&self) -> TrailResult<ScreenGeometry> {
        self.require_available()?;
        if self.is_multi_panel().await? {
            let geometry = self.fold_controller().await?.screen_geometry().await?;
            self.require_available()?;
            return Ok(geometry);
        }
        self.turned_host_seed().await
    }

    /// The host's portrait geometry with the turn the host witnessed.
    pub(super) async fn turned_host_seed(&self) -> TrailResult<ScreenGeometry> {
        let seed = self.host_seed_geometry().await?;
        locked(&self.display).turn.applied(seed)
    }

    /// Live framebuffer geometry while the stream source runs, else the `SimDeviceType` seed.
    pub(super) async fn host_geometry(&self) -> TrailResult<ScreenGeometry> {
        match self.stream_hub.current_geometry() {
            Some(live) => Ok(live),
            None => self.host_seed_geometry().await,
        }
    }

    async fn host_seed_geometry(&self) -> TrailResult<ScreenGeometry> {
        let kept = locked(&self.display).host_geometry_seed;
        if let Some(seed) = kept {
            return Ok(seed);
        }
        let resolved = self.host_screen_geometry.resolve().await?;
        self.require_available()?;
        locked(&self.display).host_geometry_seed = Some(resolved);
        Ok(resolved)
    }

    /// Several integrated panels in the `SimDeviceType` (iPhone Duo).
    pub(super) async fn is_multi_panel(&self) -> TrailResult<bool> {
        let kept = locked(&self.display).panel_count;
        if let Some(count) = kept {
            return Ok(count > 1);
        }
        let count = self.host_screen_geometry.integrated_panel_count().await?;
        self.require_available()?;
        locked(&self.display).panel_count = Some(count);
        Ok(count > 1)
    }

    pub(super) async fn fold_controller(&self) -> TrailResult<Arc<IosHostFoldController>> {
        let unavailable = |message: &str| {
            TrailError::new(TrailErrorCode::CapabilityUnavailable, message).detail("capability", "fold")
        };
        if !self.is_multi_panel().await? {
            return Err(unavailable("This device has a single display and no hinge."));
        }
        self.require_available()?;
        let mut display = locked(&self.display);
        if let Some(fold) = &display.host_fold {
            return Ok(fold.clone());
        }
        // The hinge is driven through CoreDevice, and Xcode 26's CoreSimulator puts no CoreDevice
        // service in the guest at all. Say that, rather than failing opaquely when the first XPC
        // connection finds nothing to connect to.
        if !self.guest_services.has_core_device_services() {
            let version = self.guest_services.core_simulator_version_text();
            return Err(unavailable(
                "iPhone Duo needs Xcode 27: this CoreSimulator installs no CoreDevice service in the simulator, \
                 so the hinge cannot be driven.",
            )
            .detail("coreSimulatorVersion", version.as_deref().unwrap_or("unknown")));
        }
        if display.closed {
            return Err(session_closed());
        }
        let controller = IosHostFoldController::new((self.fold_hardware)()?);
        display.host_fold = Some(controller.clone());
        Ok(controller)
    }

    /// Holds the device in `orientation`; the guest reports it back in the screen geometry. A
    /// foldable (a virtual-machine device) turns through its fold's orientation control, which
    /// keeps the turn with the hinge readings; a classic simulator takes Simulator.app's
    /// orientation event.
    pub(super) async fn hold_orientation(&self, orientation: DevicePhysicalOrientation) -> TrailResult<()> {
        self.require_available()?;
        if self.is_multi_panel().await? {
            self.fold_controller().await?.set_orientation(orientation).await?;
            return self.require_available();
        }
        let udid = self.udid().to_owned();
        let sent = tokio::task::spawn_blocking(move || {
            let code = TrailErrorCode::CapabilityUnavailable;
            let resolver = IosSimulatorToolchainResolver::default();
            let frameworks = IosSimulatorPrivateFrameworks::load_active(false, &resolver)
                .map_err(|error| error.trail_error(code))?;
            let device = resolve_simulator_device(&udid, &frameworks.toolchain, true, code)?;
            IosSimulatorPurpleOrientation::send(orientation, &device)
        });
        sent.await.unwrap_or_else(|_| {
            Err(TrailError::new(TrailErrorCode::Internal, "Turning the iOS Simulator did not finish."))
        })?;
        locked(&self.display).turn.held = Some(orientation);
        LOG.debug("Device orientation sent", &[("orientation", LogValue::public(orientation.as_str()))]);
        // The display observer reports a turn the interface takes; one it refuses (portrait only
        // apps, upside down on an iPhone) changes only the physical orientation.
        self.stream_hub.invalidate_active_display();
        self.require_available()
    }

    /// Follows whichever display this device streams from.
    pub(super) async fn attach_display_observer(&self) -> TrailResult<()> {
        if self.is_multi_panel().await? {
            return self.attach_lit_panel_observer().await;
        }
        self.attach_single_display_observer();
        Ok(())
    }

    /// The hub asks the Session for the geometry of each new epoch.
    fn give_hub_the_display_resolver(&self) {
        let session = self.this.clone();
        self.stream_hub.set_display_resolver(Arc::new(move || {
            let session = session.clone();
            Box::pin(async move { session.upgrade().ok_or_else(session_closed)?.current_screen_geometry().await })
        }));
    }

    /// The host lit-panel authority drives the stream: every settled change of panel or rotation
    /// re-resolves the stream's panel (a new geometry epoch), and so does damage on an unselected
    /// panel. A single-panel stream follows its rotation instead.
    pub(super) async fn attach_lit_panel_observer(&self) -> TrailResult<()> {
        if locked(&self.display).lit_panel_observer_attached {
            return Ok(());
        }
        let controller = self.fold_controller().await?;
        if std::mem::replace(&mut locked(&self.display).lit_panel_observer_attached, true) {
            return Ok(());
        }
        self.give_hub_the_display_resolver();
        let (panels, runtime) = (Arc::downgrade(&controller), tokio::runtime::Handle::current());
        self.stream_hub.set_unselected_panel_draw_observer(Some(Arc::new(move |size| {
            let Some(controller) = panels.upgrade() else { return };
            // Stamped when the panel drew, not when the controller gets to it: the hinge samples
            // are stamped at their reading too, and a late stamp let a frame from before a new
            // motion confirm it.
            let drawn_at = system_uptime();
            // The controller schedules its settling on the runtime.
            runtime.spawn(async move { controller.observe_panel_drawn(size, Some(drawn_at)) });
        })));
        let hub = self.stream_hub.clone();
        let observed = controller
            .observe_geometry(Arc::new(move |geometry: ScreenGeometry| {
                let display = geometry.display;
                LOG.debug(
                    "Lit panel changed",
                    &[
                        ("display", LogValue::public(display.map_or(-1, |display| display.identifier))),
                        ("rotation", LogValue::public(display.map_or(-1, |display| display.content_rotation))),
                    ],
                );
                hub.invalidate_active_display();
            }))
            .await;
        if observed.is_err() {
            locked(&self.display).lit_panel_observer_attached = false;
            self.stream_hub.set_unselected_panel_draw_observer(None);
        }
        observed
    }

    /// A single display's framebuffer keeps its native shape when the device turns, so the stream
    /// sees no change of its own. CoreDevice reports each display's rotation (Xcode 27 lists every
    /// iPhone's displays, as `devicectl device info displays` does): on a change the stream
    /// resolves the turned geometry (the interface's own rotation), streams upright and every
    /// client learns the turn, whoever turned the device (Trail, Device Hub, the guest).
    fn attach_single_display_observer(&self) {
        let mut display = locked(&self.display);
        if display.single_display.is_some() || display.lit_panel_observer_attached || display.closed {
            return;
        }
        let hardware = match (self.fold_hardware)() {
            Ok(hardware) => hardware,
            Err(error) => {
                LOG.debug("Display rotation observer unavailable", &[("cause", LogValue::error(&error))]);
                return;
            }
        };
        self.give_hub_the_display_resolver();
        let mut reports = hardware.display_reports();
        let session = self.this.clone();
        let task = tokio::spawn(async move {
            let mut last = None;
            loop {
                let report = match reports.next().await {
                    Ok(Some(report)) => report,
                    Ok(None) => break,
                    Err(error) => {
                        LOG.debug("Display rotation observer ended", &[("cause", LogValue::error(&error))]);
                        break;
                    }
                };
                let Some(panel) = report.integrated().next() else { continue };
                let rotation = panel.rotation;
                if last == Some(rotation) {
                    continue;
                }
                // The first report too: a stream opened on a turned device starts native.
                let first = last.replace(rotation).is_none();
                LOG.debug(
                    "Display rotation changed",
                    &[("rotation", LogValue::private(format!("{rotation:?}"))), ("first", LogValue::public(first))],
                );
                let Some(session) = session.upgrade() else { return };
                session.single_display_rotated(rotation, panel.screen_id);
            }
            if let Some(session) = session.upgrade() {
                session.single_display_observer_ended();
            }
        });
        display.single_display = Some(SingleDisplayObserver { hardware, task: task.abort_handle() });
    }

    fn single_display_rotated(&self, rotation: IosCoreDeviceDisplayRotation, screen_id: Option<i64>) {
        let mut display = locked(&self.display);
        display.turn.reported(IosSingleDisplayTurn::turns_for_rotation(rotation), screen_id);
        self.stream_hub.invalidate_active_display();
        for subscriber in display.subscribers.values() {
            subscriber.send(());
        }
    }

    /// The display reports ended (CoreDevice went away; the teardown aborts the task instead): the
    /// geometry signal ends so its observer opens it again, which attaches a new observer.
    fn single_display_observer_ended(&self) {
        let mut display = locked(&self.display);
        if display.closed {
            return;
        }
        if let Some(observer) = display.single_display.take() {
            observer.hardware.close();
        }
        display.subscribers.clear();
    }

    /// "The screen geometry may have changed". A multi-panel device: the fold controller's signal
    /// (hinge, display reports, physical orientation, this Session's own changes). A single
    /// display: each rotation the CoreDevice display reports push (Device Hub, the guest, Trail),
    /// through the same observer the stream uses, which also keeps the reported turn the host
    /// geometry read applies.
    pub(super) async fn geometry_changes(&self) -> TrailResult<EventStream<()>> {
        self.require_available()?;
        if self.is_multi_panel().await? {
            return self.fold_controller().await?.changes().await;
        }
        self.attach_single_display_observer();
        let mut display = locked(&self.display);
        if display.single_display.is_none() {
            return Err(TrailError::new(
                TrailErrorCode::CapabilityUnavailable,
                "This Simulator does not report its display rotation.",
            )
            .detail("capability", "screenGeometryChanges"));
        }
        let (sender, stream) = event_stream(Buffering::Newest(1));
        display.next_subscriber += 1;
        let id = display.next_subscriber;
        let session = self.this.clone();
        sender.on_termination(move |termination| {
            // A finished signal was already removed, with the lock held.
            if termination == trail_base::Termination::Cancelled
                && let Some(session) = session.upgrade()
            {
                locked(&session.display).subscribers.remove(&id);
            }
        });
        display.subscribers.insert(id, sender);
        Ok(stream)
    }
}

fn session_closed() -> TrailError {
    TrailError::new(TrailErrorCode::Cancelled, "The iOS Simulator Session is closed.")
}
