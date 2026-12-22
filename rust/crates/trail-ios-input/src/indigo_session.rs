//! What one Session holds of the Indigo transport: the HID client, the live gesture, and the events
//! written over them.

use std::sync::Arc;
use std::time::Duration;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_ios_toolchain::native::{BOOTED_STATE, PlatformObject};
use trail_logging::LogValue;
use trail_runtime::{
    InteractivePointerEvent, InteractivePointerPhase, PhysicalInputAction, ScreenDisplay, ScreenGeometry,
};

use crate::booted_device::{DeviceResolver, blocking};
use crate::indigo_transport::digitizer_target;
use crate::input_plan::{DigitizerPoint, IosSimulatorInputPlan, IosSimulatorKeystroke};
use crate::native::{IndigoClient, IndigoContact, IndigoMessage, IndigoSymbols, absolute_time};
use crate::navigation_style::IosSystemNavigationStyle;

const KEY_HOLD: Duration = Duration::from_millis(40);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TouchPhase {
    Down,
    Move,
    Up,
}

impl TouchPhase {
    fn event_mask(self) -> u32 {
        match self {
            Self::Down | Self::Move => 0x07,
            Self::Up => 0x06,
        }
    }
}

#[derive(Clone)]
struct ActivePointer {
    gesture_id: String,
    identifier: u32,
    /// Panel the gesture began on; every later phase stays on it.
    target: u32,
    display: Option<ScreenDisplay>,
    sequence: u64,
    point: DigitizerPoint,
}

/// Whether a live HID client must be thrown away before the next event.
/// `SimDeviceLegacyHIDClient` reports no invalidation and its send completion carries no error Trail
/// can read, so a client that outlives its guest boot would swallow touches silently. The device
/// state is the signal. An unreadable state keeps the client: rebuilding on every event would drop
/// an interactive pointer between a drag's down and up, and a dead client still surfaces as a
/// not-booted state later.
pub(crate) fn client_needs_recreation(device_state: Option<u64>) -> bool {
    device_state.is_some_and(|state| state != BOOTED_STATE)
}

pub(crate) struct IndigoSession {
    udid: String,
    resolver: DeviceResolver,
    symbols: Option<IndigoSymbols>,
    client: Option<Arc<IndigoClient>>,
    /// The `SimDevice` the live `client` was built for; its `state` gates the next event.
    client_device: Option<PlatformObject>,
    is_warmed: bool,
    next_touch_identifier: u32,
    active_pointer: Option<ActivePointer>,
}

fn pause(milliseconds: u64) -> tokio::time::Sleep {
    tokio::time::sleep(Duration::from_millis(milliseconds))
}

fn between(start: DigitizerPoint, end: DigitizerPoint, progress: f64) -> DigitizerPoint {
    DigitizerPoint { x: start.x + (end.x - start.x) * progress, y: start.y + (end.y - start.y) * progress }
}

fn stale_phase() -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, "The interactive pointer phase is stale or out of order.")
}

impl IndigoSession {
    pub(crate) fn new(udid: &str) -> Self {
        Self {
            udid: udid.to_owned(),
            resolver: DeviceResolver::new(true),
            symbols: None,
            client: None,
            client_device: None,
            is_warmed: false,
            next_touch_identifier: 0,
            active_pointer: None,
        }
    }

    pub(crate) async fn ensure_ready(&mut self) -> TrailResult<()> {
        if self.client.is_some() {
            let device = self.client_device.clone();
            let state = blocking(move || Ok(device.and_then(|device| device.unsigned("state")))).await?;
            let Some(state) = state else {
                LOG.debug("Indigo HID client kept; device state unreadable", &[("udid", LogValue::id(&self.udid))]);
                return Ok(());
            };
            if !client_needs_recreation(Some(state)) {
                return Ok(());
            }
            LOG.debug(
                "Indigo HID client discarded; the device left Booted",
                &[("udid", LogValue::id(&self.udid)), ("state", LogValue::public(state))],
            );
            // The guest services died with the boot: no cleanup message can reach them.
            self.client = None;
            self.client_device = None;
            self.is_warmed = false;
            self.active_pointer = None;
        }
        let symbols = self.resolve_symbols().await?;
        let device = self.resolver.resolve_for_input(&self.udid).await?;
        let label = format!("app.vivaz.trail.ios-simulator.hid.{}", self.udid);
        let for_client = device.clone();
        let client = Arc::new(blocking(move || IndigoClient::new(&for_client, &label)).await?);
        self.client_device = Some(device);
        self.client = Some(Arc::clone(&client));
        if let Some(message) = symbols.create_pointer_service() {
            client.send(message).await?;
        }
        if let Some(message) = symbols.create_mouse_service() {
            client.send(message).await?;
        }
        self.is_warmed = true;
        Ok(())
    }

    async fn resolve_symbols(&mut self) -> TrailResult<IndigoSymbols> {
        if let Some(symbols) = self.symbols {
            return Ok(symbols);
        }
        let frameworks = self.resolver.frameworks(TrailErrorCode::InputUnsupported).await?;
        let simulator_kit = frameworks
            .simulator_kit
            .ok_or_else(|| IosSimulatorInputPlan::unsupported("SimulatorKit.framework could not be loaded."))?;
        let symbols = IndigoSymbols::resolve(simulator_kit).ok_or_else(|| {
            IosSimulatorInputPlan::unsupported("The active Xcode does not expose the required HID symbols.")
        })?;
        self.symbols = Some(symbols);
        Ok(symbols)
    }

    fn client(&self, unavailable: &str) -> TrailResult<(IndigoSymbols, Arc<IndigoClient>)> {
        match (self.symbols, &self.client) {
            (Some(symbols), Some(client)) => Ok((symbols, Arc::clone(client))),
            _ => Err(IosSimulatorInputPlan::unsupported(unavailable)),
        }
    }

    /// The finite actions that run to their end once they start.
    pub(crate) async fn dispatch(
        &mut self,
        action: PhysicalInputAction,
        geometry: ScreenGeometry,
        target: u32,
        style: IosSystemNavigationStyle,
    ) -> TrailResult<()> {
        use PhysicalInputAction as Action;
        let (start, end) = IosSimulatorInputPlan::resolved_points(&action, &geometry);
        match action {
            Action::Tap { .. } => self.tap(start, 110, target).await,
            Action::DoubleTap { .. } => {
                self.tap(start, 80, target).await?;
                pause(100).await;
                self.tap(start, 80, target).await.map_err(IosSimulatorInputPlan::unknown_outcome)
            }
            Action::LongPress { duration, .. } => self.tap(start, duration.milliseconds, target).await,
            Action::Swipe { duration, .. } => self.gesture(start, end, 0, duration.milliseconds, target).await,
            Action::Drag { hold_duration, move_duration, .. } => {
                self.gesture(start, end, hold_duration.milliseconds, move_duration.milliseconds, target).await
            }
            Action::PressKey { key, modifiers } => self.press(&IosSimulatorInputPlan::keystroke(key, &modifiers)).await,
            Action::Home => self.open_home(style).await,
            Action::AppSwitcher => self.open_app_switcher(style).await,
            Action::MultiTouch(_)
            | Action::TypeFocused { .. }
            | Action::Back { .. }
            | Action::Shake
            | Action::PressButton { .. } => Ok(()),
        }
    }

    pub(crate) async fn interactive_pointer(
        &mut self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
    ) -> TrailResult<()> {
        let phase = event.phase();
        if phase == InteractivePointerPhase::Began {
            if self.active_pointer.is_some() {
                return Err(TrailError::new(
                    TrailErrorCode::ClaimConflict,
                    "An interactive pointer gesture is already active.",
                ));
            }
            if event.sequence != 1 {
                return Err(TrailError::new(
                    TrailErrorCode::InvalidArgument,
                    "An interactive pointer must begin at sequence one.",
                ));
            }
            self.ensure_ready().await?;
            let point = IosSimulatorInputPlan::digitizer_point(event.point(), panel.as_ref());
            let target = digitizer_target(panel.as_ref());
            let identifier = self.new_touch_identifier();
            self.touch(point, identifier, TouchPhase::Down, target).await?;
            self.active_pointer = Some(ActivePointer {
                gesture_id: event.gesture_id.clone(),
                identifier,
                target,
                display: panel,
                sequence: event.sequence,
                point,
            });
            return Ok(());
        }
        let mut active = self
            .active_pointer
            .clone()
            .filter(|active| {
                active.gesture_id == event.gesture_id && active.sequence.checked_add(1) == Some(event.sequence)
            })
            .ok_or_else(stale_phase)?;
        let point = IosSimulatorInputPlan::digitizer_point(event.point(), active.display.as_ref());
        let moved = phase == InteractivePointerPhase::Moved;
        let touch_phase = if moved { TouchPhase::Move } else { TouchPhase::Up };
        self.touch(point, active.identifier, touch_phase, active.target)
            .await
            .map_err(IosSimulatorInputPlan::unknown_outcome)?;
        if moved {
            active.sequence = event.sequence;
            active.point = point;
            self.active_pointer = Some(active);
        } else {
            self.active_pointer = None;
        }
        Ok(())
    }

    pub(crate) async fn close(&mut self) {
        if !self.is_warmed || self.client.is_none() {
            return;
        }
        if let Some(active) = self.active_pointer.take()
            && let Err(error) = self.touch(active.point, active.identifier, TouchPhase::Up, active.target).await
        {
            LOG.debug(
                "Best-effort active pointer release failed",
                &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
            );
        }
        if let Some(symbols) = self.symbols
            && let Some(client) = &self.client
            && let Some(message) = symbols.remove_pointer_service()
            && let Err(error) = client.send(message).await
        {
            LOG.debug(
                "Best-effort HID pointer service cleanup failed",
                &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
            );
        }
        self.client = None;
        self.client_device = None;
        self.is_warmed = false;
    }

    async fn tap(&mut self, point: DigitizerPoint, hold_milliseconds: u64, target: u32) -> TrailResult<()> {
        let identifier = self.new_touch_identifier();
        self.touch(point, identifier, TouchPhase::Down, target).await?;
        pause(hold_milliseconds).await;
        self.touch(point, identifier, TouchPhase::Up, target).await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    async fn gesture(
        &mut self,
        start: DigitizerPoint,
        end: DigitizerPoint,
        initial_hold_milliseconds: u64,
        movement_milliseconds: u64,
        target: u32,
    ) -> TrailResult<()> {
        let identifier = self.new_touch_identifier();
        self.touch(start, identifier, TouchPhase::Down, target).await?;
        let moved = async {
            if initial_hold_milliseconds > 0 {
                pause(initial_hold_milliseconds).await;
            }
            let steps = movement_milliseconds.div_ceil(16).max(1);
            let step_milliseconds = (movement_milliseconds / steps).max(1);
            for index in 1..=steps {
                pause(step_milliseconds).await;
                let point = between(start, end, index as f64 / steps as f64);
                self.touch(point, identifier, TouchPhase::Move, target).await?;
            }
            self.touch(end, identifier, TouchPhase::Up, target).await
        };
        moved.await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    pub(crate) async fn press(&mut self, stroke: &IosSimulatorKeystroke) -> TrailResult<()> {
        const ARBITRARY: &str = "SimulatorKit arbitrary HID is unavailable.";
        self.client(ARBITRARY)?;
        let mut down_modifiers = Vec::new();
        let mut key_down = false;
        let pressed = async {
            for &modifier in &stroke.modifiers {
                self.send_key(modifier as u32, 1).await?;
                down_modifiers.push(modifier);
            }
            self.send_key(stroke.usage, 1).await?;
            key_down = true;
            tokio::time::sleep(KEY_HOLD).await;
            self.send_key(stroke.usage, 2).await?;
            key_down = false;
            for &modifier in stroke.modifiers.iter().rev() {
                self.send_key(modifier as u32, 2).await?;
                down_modifiers.pop();
            }
            Ok(())
        }
        .await;
        let Err(error) = pressed else { return Ok(()) };
        // A chord that fails midway must not leave keys held down in the guest: release
        // best-effort, key first, then the modifiers that already went down in reverse order.
        if key_down && let Err(release) = self.send_key(stroke.usage, 2).await {
            LOG.debug(
                "Best-effort key release after a failed chord failed",
                &[("usage", LogValue::public(stroke.usage)), ("cause", LogValue::error(&release))],
            );
        }
        for &modifier in down_modifiers.iter().rev() {
            if let Err(release) = self.send_key(modifier as u32, 2).await {
                LOG.debug(
                    "Best-effort modifier release after a failed chord failed",
                    &[("usage", LogValue::public(modifier as u32)), ("cause", LogValue::error(&release))],
                );
            }
        }
        if key_down || !down_modifiers.is_empty() {
            return Err(IosSimulatorInputPlan::unknown_outcome(error));
        }
        Err(error)
    }

    /// A key of the keyboard usage page.
    async fn send_key(&self, usage: u32, operation: u32) -> TrailResult<()> {
        const UNBUILT: &str = "SimulatorKit could not build a key event.";
        let (symbols, client) = self.client(UNBUILT)?;
        let message =
            symbols.key(0x32, 0x07, usage, operation).ok_or_else(|| IosSimulatorInputPlan::unsupported(UNBUILT))?;
        client.send(message).await
    }

    async fn press_home(&mut self) -> TrailResult<()> {
        let (symbols, client) = self.client("SimulatorKit Home input is unavailable.")?;
        let built = |message: Option<IndigoMessage>, failure: &str| {
            message.ok_or_else(|| IosSimulatorInputPlan::unsupported(failure))
        };
        let down = built(symbols.button(0, 1, 0x33), "SimulatorKit could not build the Home press.")?;
        client.send(down).await?;
        let release = async {
            pause(100).await;
            let up = built(symbols.button(0, 2, 0x33), "SimulatorKit could not build the Home release.")?;
            client.send(up).await
        };
        release.await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    async fn open_home(&mut self, style: IosSystemNavigationStyle) -> TrailResult<()> {
        match style {
            IosSystemNavigationStyle::EdgeGesture => {
                let from = DigitizerPoint { x: 0.5, y: 0.95 };
                self.bottom_edge_gesture(from, DigitizerPoint { x: 0.5, y: 0.35 }, 160, 0).await
            }
            IosSystemNavigationStyle::HomeButton => self.press_home().await,
        }
    }

    async fn open_app_switcher(&mut self, style: IosSystemNavigationStyle) -> TrailResult<()> {
        match style {
            IosSystemNavigationStyle::EdgeGesture => {
                let from = DigitizerPoint { x: 0.5, y: 0.95 };
                self.bottom_edge_gesture(from, DigitizerPoint { x: 0.5, y: 0.50 }, 350, 700).await
            }
            IosSystemNavigationStyle::HomeButton => {
                self.press_home().await?;
                pause(120).await;
                self.press_home().await.map_err(IosSimulatorInputPlan::unknown_outcome)
            }
        }
    }

    async fn bottom_edge_gesture(
        &mut self,
        start: DigitizerPoint,
        end: DigitizerPoint,
        movement_milliseconds: u64,
        final_hold_milliseconds: u64,
    ) -> TrailResult<()> {
        let (symbols, client) = self.client("SimulatorKit system edge gestures are unavailable.")?;
        let send = async |point: DigitizerPoint, event_type: i32| {
            let message = symbols.mouse_event(point.x, point.y, event_type, 3).ok_or_else(|| {
                IosSimulatorInputPlan::unsupported("SimulatorKit could not build the system edge gesture.")
            })?;
            client.send(message).await
        };
        let steps = movement_milliseconds.div_ceil(16).max(2);
        let step_milliseconds = (movement_milliseconds / steps).max(1);
        send(start, 1).await?;
        let moved = async {
            for index in 1..=steps {
                pause(step_milliseconds).await;
                send(between(start, end, index as f64 / steps as f64), 1).await?;
            }
            if final_hold_milliseconds > 0 {
                let hold_steps = final_hold_milliseconds.div_ceil(50).max(1);
                let hold_step_milliseconds = (final_hold_milliseconds / hold_steps).max(1);
                for _ in 0..hold_steps {
                    pause(hold_step_milliseconds).await;
                    send(end, 1).await?;
                }
            }
            send(end, 2).await
        };
        moved.await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    async fn touch(
        &mut self,
        point: DigitizerPoint,
        identifier: u32,
        phase: TouchPhase,
        target: u32,
    ) -> TrailResult<()> {
        let (symbols, client) = self.client("SimulatorKit digitizer input is unavailable.")?;
        let message = symbols.digitizer(
            absolute_time(),
            IndigoContact {
                x: point.x,
                y: point.y,
                identifier,
                event_mask: phase.event_mask(),
                touching: phase != TouchPhase::Up,
                target,
            },
        )?;
        client.send(message).await
    }

    fn new_touch_identifier(&mut self) -> u32 {
        self.next_touch_identifier = self.next_touch_identifier.wrapping_add(1).max(1);
        self.next_touch_identifier
    }
}
