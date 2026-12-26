//! What one Session holds of `dtuhidd`: its connections, the live gesture and the finger
//! bookkeeping, and the events written over them.

use std::collections::HashMap;
use std::sync::Arc;
use std::time::Duration;

use tokio::time::Instant;
use trail_base::TrailResult;
use trail_ios_frame::IosHardwareButtonUsage;
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;
use trail_runtime::{DigitizerContactIdentifiers, HardwareButtonPhase, PhysicalInputAction, ScreenDisplay};

use crate::booted_device::{DeviceResolver, blocking};
use crate::dtuhid_channel::IosSimulatorDtuhidChannel;
use crate::dtuhid_connection::{IosSimulatorDtuhidConnection, IosSimulatorDtuhidTiming};
use crate::dtuhid_transport::{IosSimulatorDtuhidTransport, nanoseconds};
use crate::dtuhid_wire::{self as wire, ButtonState, ConsumerButton, ContactPhase, DIGITIZER_SERVICE, Edge};
use crate::input_plan::{DigitizerPoint, IosSimulatorInputPlan, IosSimulatorKeystroke};
use crate::native::IosSimulatorXpcChannel;
use crate::touch_tracker::IosSimulatorInteractiveTouchTracker;
use crate::touchscreens::{IosSimulatorTouchscreenDirectory, MAIN_SCREEN_ALIAS, UNIVERSAL_HID_SERVICE};

mod pointer;

pub(crate) const KEY_HOLD: Duration = Duration::from_millis(40);
/// The guest dropped the lift of a contact that lasted only a report or two (8 and 24 ms in a
/// user-visible lift): the finger stayed down in the app. A lift that comes sooner waits.
const MINIMUM_CONTACT_DURATION: Duration = Duration::from_millis(50);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TouchPhase {
    Down,
    Move,
    Up,
}

struct ActivePointer {
    gesture_id: String,
    /// Touchscreen (and panel) the gesture began on; every later phase stays on it.
    target: u64,
    display: Option<ScreenDisplay>,
    sequence: u64,
    /// Which wire each frame takes and which fingers are still down (see the tracker).
    tracker: IosSimulatorInteractiveTouchTracker,
}

pub(crate) struct DtuhidSession {
    udid: String,
    timing: IosSimulatorDtuhidTiming,
    resolver: DeviceResolver,
    dtu: Option<Arc<IosSimulatorDtuhidConnection>>,
    touchscreens: Option<Arc<IosSimulatorTouchscreenDirectory>>,
    /// Universal HID service connection that carries multi-contact reports; opened on the first
    /// multi-finger gesture and closed with the transport.
    universal_hid: Option<Arc<dyn IosSimulatorDtuhidChannel>>,
    active_pointer: Option<ActivePointer>,
    /// Each finger's 0x09 contact identifier (a lifted finger's identifier reused at once left that
    /// finger down in the guest).
    contact_identifiers: DigitizerContactIdentifiers,
    /// The origin of the identifiers' clock.
    started: Instant,
    /// When each finger still down landed, for `MINIMUM_CONTACT_DURATION`.
    contact_landed_at: HashMap<u8, Instant>,
    /// When the finger on the digitizer path landed, for the hand-over to 0x09.
    digitizer_landed_at: Option<Instant>,
    /// Screen edges the current contact began on, carried by each of its events.
    contact_edge: Edge,
}

impl DtuhidSession {
    pub(crate) fn new(udid: &str, timing: IosSimulatorDtuhidTiming) -> Self {
        Self {
            udid: udid.to_owned(),
            timing,
            resolver: DeviceResolver::new(false),
            dtu: None,
            touchscreens: None,
            universal_hid: None,
            active_pointer: None,
            contact_identifiers: DigitizerContactIdentifiers::new(),
            started: Instant::now(),
            contact_landed_at: HashMap::new(),
            digitizer_landed_at: None,
            contact_edge: Edge::default(),
        }
    }

    fn contact_clock(&self) -> u64 {
        nanoseconds(self.started.elapsed())
    }

    fn release_contacts(&mut self) {
        let now = self.contact_clock();
        self.contact_identifiers.release_all(now);
        self.contact_landed_at.clear();
    }

    async fn connect(&mut self, service: &'static str, label: &str) -> TrailResult<Arc<dyn IosSimulatorDtuhidChannel>> {
        let device = self.resolver.resolve_for_input(&self.udid).await?;
        let label = format!("app.vivaz.trail.ios-simulator.{label}.{}", self.udid);
        let channel = blocking(move || IosSimulatorXpcChannel::connect(&device, service, &label)).await?;
        Ok(Arc::new(channel))
    }

    /// A connection whose peer went away re-proves liveness (its services were reset) before the
    /// next event; a healthy one costs one lock read.
    pub(crate) async fn ready_dtu(&mut self) -> TrailResult<Arc<IosSimulatorDtuhidConnection>> {
        let mut reconnected = false;
        loop {
            let reused = self.dtu.is_some();
            let connection = match &self.dtu {
                Some(connection) => Arc::clone(connection),
                None => {
                    let channel = self.connect(DIGITIZER_SERVICE, "dtuhid").await?;
                    let connection = Arc::new(IosSimulatorDtuhidConnection::new(channel, self.timing));
                    self.dtu = Some(Arc::clone(&connection));
                    connection
                }
            };
            let Err(error) = connection.activate_if_needed().await else { return Ok(connection) };
            connection.close();
            self.dtu = None;
            if !IosSimulatorDtuhidTransport::should_reconnect(reused, reconnected, &error) {
                return Err(error);
            }
            reconnected = true;
            LOG.debug(
                "dtuhid connection was stale; reconnecting once",
                &[("udid", LogValue::id(&self.udid)), ("cause", LogValue::error(&error))],
            );
        }
    }

    pub(crate) async fn ready_touchscreens(&mut self) -> TrailResult<Arc<IosSimulatorTouchscreenDirectory>> {
        if let Some(touchscreens) = &self.touchscreens {
            return Ok(Arc::clone(touchscreens));
        }
        let channel = self.connect(UNIVERSAL_HID_SERVICE, "touchscreens").await?;
        let directory = Arc::new(IosSimulatorTouchscreenDirectory::new(channel, self.timing.liveness_timeout));
        self.touchscreens = Some(Arc::clone(&directory));
        Ok(directory)
    }

    async fn ready_universal_hid(&mut self) -> TrailResult<Arc<dyn IosSimulatorDtuhidChannel>> {
        if let Some(channel) = &self.universal_hid {
            return Ok(Arc::clone(channel));
        }
        let channel = self.connect(UNIVERSAL_HID_SERVICE, "universalhid").await?;
        self.universal_hid = Some(Arc::clone(&channel));
        Ok(channel)
    }

    /// Where a finite action's contact lands; buttons and keys carry no contact.
    pub(crate) async fn action_target(
        &mut self,
        action: &PhysicalInputAction,
        display: Option<ScreenDisplay>,
    ) -> TrailResult<u64> {
        use PhysicalInputAction as Action;
        match action {
            Action::Tap { .. }
            | Action::DoubleTap { .. }
            | Action::LongPress { .. }
            | Action::Swipe { .. }
            | Action::Drag { .. }
            | Action::MultiTouch(_) => self.touch_target(display).await,
            Action::TypeFocused { .. }
            | Action::PressKey { .. }
            | Action::Home
            | Action::AppSwitcher
            | Action::Back { .. }
            | Action::Shake
            | Action::PressButton { .. } => Ok(MAIN_SCREEN_ALIAS),
        }
    }

    async fn touch_target(&mut self, display: Option<ScreenDisplay>) -> TrailResult<u64> {
        match display {
            Some(display) if display.is_foldable() => self.ready_touchscreens().await?.target(display.identifier).await,
            _ => Ok(MAIN_SCREEN_ALIAS),
        }
    }

    pub(crate) async fn tap(&mut self, point: DigitizerPoint, hold_milliseconds: u64, target: u64) -> TrailResult<()> {
        self.touch(point, TouchPhase::Down, true, target).await?;
        tokio::time::sleep(Duration::from_millis(hold_milliseconds)).await;
        self.touch(point, TouchPhase::Up, false, target).await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    pub(crate) async fn gesture(
        &mut self,
        start: DigitizerPoint,
        end: DigitizerPoint,
        initial_hold_milliseconds: u64,
        movement_milliseconds: u64,
        target: u64,
    ) -> TrailResult<()> {
        self.touch(start, TouchPhase::Down, true, target).await?;
        let moved = async {
            if initial_hold_milliseconds > 0 {
                tokio::time::sleep(Duration::from_millis(initial_hold_milliseconds)).await;
            }
            let steps = movement_milliseconds.div_ceil(16).max(1);
            let step_duration = Duration::from_millis((movement_milliseconds / steps).max(1));
            for index in 1..=steps {
                tokio::time::sleep(step_duration).await;
                let progress = index as f64 / steps as f64;
                let point = DigitizerPoint {
                    x: start.x + (end.x - start.x) * progress,
                    y: start.y + (end.y - start.y) * progress,
                };
                self.touch(point, TouchPhase::Move, false, target).await?;
            }
            self.touch(end, TouchPhase::Up, false, target).await
        };
        moved.await.map_err(IosSimulatorInputPlan::unknown_outcome)
    }

    async fn touch(&mut self, point: DigitizerPoint, phase: TouchPhase, began: bool, target: u64) -> TrailResult<()> {
        let connection = self.ready_dtu().await?;
        if began {
            self.contact_edge = Edge::starting_at(point.x, point.y);
        }
        let phase = match phase {
            TouchPhase::Down if began => ContactPhase::Start,
            TouchPhase::Down | TouchPhase::Move => ContactPhase::Position,
            TouchPhase::Up => ContactPhase::End,
        };
        connection.send(&wire::touch(point.x, point.y, phase, self.contact_edge, target))?;
        connection.send_barrier().await;
        Ok(())
    }

    pub(crate) async fn press(&mut self, stroke: &IosSimulatorKeystroke) -> TrailResult<()> {
        let connection = self.ready_dtu().await?;
        let mut down_modifiers = Vec::new();
        let mut key_down = false;
        let pressed = async {
            for &modifier in &stroke.modifiers {
                connection.send(&wire::key(modifier as u64, ButtonState::Down, false))?;
                down_modifiers.push(modifier);
            }
            connection.send(&wire::key(u64::from(stroke.usage), ButtonState::Down, false))?;
            key_down = true;
            tokio::time::sleep(KEY_HOLD).await;
            connection.send(&wire::key(u64::from(stroke.usage), ButtonState::Up, false))?;
            key_down = false;
            for &modifier in stroke.modifiers.iter().rev() {
                connection.send(&wire::key(modifier as u64, ButtonState::Up, false))?;
                down_modifiers.pop();
            }
            connection.confirm_key_release().await
        }
        .await;
        let Err(error) = pressed else { return Ok(()) };
        // A chord that fails midway must not leave keys held down in the guest: release
        // best-effort, key first, then the modifiers that already went down in reverse order.
        if key_down && let Err(release) = connection.send(&wire::key(u64::from(stroke.usage), ButtonState::Up, false)) {
            LOG.debug(
                "Best-effort key release after a failed chord failed",
                &[("usage", LogValue::public(stroke.usage)), ("cause", LogValue::error(&release))],
            );
        }
        for &modifier in down_modifiers.iter().rev() {
            if let Err(release) = connection.send(&wire::key(modifier as u64, ButtonState::Up, false)) {
                LOG.debug(
                    "Best-effort modifier release after a failed chord failed",
                    &[("usage", LogValue::public(modifier as u32)), ("cause", LogValue::error(&release))],
                );
            }
        }
        if key_down || !down_modifiers.is_empty() {
            connection.send_barrier().await;
            return Err(IosSimulatorInputPlan::unknown_outcome(error));
        }
        Err(error)
    }

    pub(crate) async fn hardware_button(
        &mut self,
        usage: IosHardwareButtonUsage,
        phase: HardwareButtonPhase,
    ) -> TrailResult<()> {
        let connection = self.ready_dtu().await?;
        let button = ConsumerButton { page: usage.page, code: usage.code };
        let state = if phase == HardwareButtonPhase::Down { ButtonState::Down } else { ButtonState::Up };
        connection.send(&wire::button(button, state))?;
        connection.send_barrier().await;
        Ok(())
    }

    /// The Consumer "Menu" button is SpringBoard's Home on every iPhone, Face ID models included:
    /// no edge gesture, no frame lookup, one XPC send each way.
    pub(crate) async fn press_home(&mut self) -> TrailResult<()> {
        let connection = self.ready_dtu().await?;
        connection.send(&wire::button(ConsumerButton::HOME, ButtonState::Down))?;
        connection
            .send(&wire::button(ConsumerButton::HOME, ButtonState::Up))
            .map_err(IosSimulatorInputPlan::unknown_outcome)?;
        connection.send_barrier().await;
        Ok(())
    }
}
