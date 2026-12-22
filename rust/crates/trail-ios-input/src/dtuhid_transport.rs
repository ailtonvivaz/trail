//! The `dtuhidd` input transport: every button, key and touch goes through the guest digitizer
//! service (`IosSimulatorDtuhidConnection`).
//!
//! Xcode 27's CoreSimulator drops legacy Indigo buttons and keys on every boot, and this is the path
//! Device Hub itself uses, so it survives Device Hub attaching. A touch names its panel by an
//! explicit target: the main-screen alias on a single-panel device, the lit panel's listed
//! touchscreen on a multi-panel one (`IosSimulatorTouchscreenDirectory`). Keys belong to the whole
//! device and type into whichever panel's app has focus. When `dtuhidd` cannot take an event the
//! action fails typed: this transport never falls back to another one; that choice is made once, up
//! front, by `IosSimulatorInputTransportSelector`.

use std::sync::{Arc, LazyLock};
use std::time::Duration;

use async_trait::async_trait;
use tokio::sync::{Mutex, OwnedMutexGuard};
use tokio::time::Instant;
use trail_base::{TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_ios_frame::IosHardwareButtonUsage;
use trail_runtime::{
    HardwareButtonPhase, InteractivePointerEvent, MultiTouchPlan, PerformedTouch, PhysicalInputAction,
    PlatformActionResult, ScreenDisplay, ScreenGeometry,
};

use crate::dtuhid_connection::IosSimulatorDtuhidTiming;
use crate::dtuhid_session::DtuhidSession;
use crate::input_plan::{IosSimulatorInputPlan, IosSimulatorKeystroke};
use crate::input_transport::{DispatchStart, IosSimulatorInputTransport, IosSimulatorInputTransportKind};

/// How long a tap keeps the finger down. 50 ms registered every time it was tried (measured iPhone
/// 17 Pro, iOS 27.2: 40/40 on a SwiftUI button, 24/24 on React Native tabs in a production app,
/// 10/10 on a UIKit list row in Settings; the SwiftUI button also took 40/40 at 25 and 12 ms).
/// `TRAIL_IOS_TAP_HOLD_MS` overrides it in the daemon's environment, to measure another hold
/// (performance probes). Never set in product use.
static TAP_HOLD_MILLISECONDS: LazyLock<u64> = LazyLock::new(|| {
    std::env::var("TRAIL_IOS_TAP_HOLD_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .map_or(50, |value| value.clamp(1, 1_000))
});

/// Two Home presses this far apart open the App Switcher (measured on iPhone 18 Pro, 27.2; Baguette
/// uses the same gap). A single press needs no hold between down and up.
const APP_SWITCHER_PRESS_GAP_MILLISECONDS: u64 = 150;

type Guard = OwnedMutexGuard<DtuhidSession>;

pub struct IosSimulatorDtuhidTransport {
    session: Arc<Mutex<DtuhidSession>>,
}

async fn pause(milliseconds: u64) {
    tokio::time::sleep(Duration::from_millis(milliseconds)).await;
}

impl IosSimulatorDtuhidTransport {
    pub fn new(udid: &str) -> Self {
        Self::with_timing(udid, IosSimulatorDtuhidTiming::default())
    }

    pub fn with_timing(udid: &str, timing: IosSimulatorDtuhidTiming) -> Self {
        Self { session: Arc::new(Mutex::new(DtuhidSession::new(udid, timing))) }
    }

    /// A reused connection that failed its reactivation (the peer went away, its XPC connection was
    /// invalidated) is rebuilt once inside the same call. A connection that was just created and
    /// failed already spent the full liveness retry budget.
    pub(crate) fn should_reconnect(reused_connection: bool, already_reconnected: bool, error: &TrailError) -> bool {
        reused_connection && !already_reconnected && error.code == TrailErrorCode::DeviceNotReady
    }

    async fn lock(&self) -> Guard {
        Arc::clone(&self.session).lock_owned().await
    }

    async fn type_text(mut session: Guard, plan: Vec<IosSimulatorKeystroke>) -> TrailResult<Guard> {
        if plan.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Input text must not be empty."));
        }
        let mut dispatched = false;
        for (position, stroke) in plan.into_iter().enumerate() {
            // A caller that goes away stops here, between keys, with nothing held down.
            if position > 0 {
                pause(IosSimulatorInputPlan::INTER_KEY_MILLISECONDS).await;
            }
            let (returned, result) = run_to_completion(async move {
                let result = session.press(&stroke).await;
                (session, result)
            })
            .await;
            session = returned;
            if let Err(error) = result {
                return Err(if dispatched { IosSimulatorInputPlan::unknown_outcome(error) } else { error });
            }
            dispatched = true;
        }
        Ok(session)
    }
}

/// The finite actions that run to their end once they start.
async fn dispatch(
    session: &mut DtuhidSession,
    action: PhysicalInputAction,
    geometry: ScreenGeometry,
    target: u64,
    multi_touch: Option<MultiTouchPlan>,
) -> TrailResult<()> {
    use PhysicalInputAction as Action;
    let (start, end) = IosSimulatorInputPlan::resolved_points(&action, &geometry);
    match action {
        Action::Tap { .. } => session.tap(start, *TAP_HOLD_MILLISECONDS, target).await,
        Action::DoubleTap { .. } => {
            session.tap(start, 80, target).await?;
            pause(100).await;
            session.tap(start, 80, target).await.map_err(IosSimulatorInputPlan::unknown_outcome)
        }
        Action::LongPress { duration, .. } => session.tap(start, duration.milliseconds, target).await,
        Action::Swipe { duration, .. } => session.gesture(start, end, 0, duration.milliseconds, target).await,
        Action::Drag { hold_duration, move_duration, .. } => {
            session.gesture(start, end, hold_duration.milliseconds, move_duration.milliseconds, target).await
        }
        Action::PressKey { key, modifiers } => session.press(&IosSimulatorInputPlan::keystroke(key, &modifiers)).await,
        Action::Home => session.press_home().await,
        Action::AppSwitcher => {
            session.press_home().await?;
            pause(APP_SWITCHER_PRESS_GAP_MILLISECONDS).await;
            session.press_home().await.map_err(IosSimulatorInputPlan::unknown_outcome)
        }
        Action::MultiTouch(_) => match multi_touch {
            Some(plan) => session.play_multi_touch(&plan, geometry, target).await,
            None => Ok(()),
        },
        Action::TypeFocused { .. } | Action::Back { .. } | Action::Shake | Action::PressButton { .. } => Ok(()),
    }
}

#[async_trait]
impl IosSimulatorInputTransport for IosSimulatorDtuhidTransport {
    fn kind(&self) -> IosSimulatorInputTransportKind {
        IosSimulatorInputTransportKind::Dtuhid
    }

    /// Pays the `dtuhidd` demand launch and per-peer service creation before the first input; a
    /// multi-panel device also lists its touchscreens so its first touch names a panel at once.
    async fn prepare(&self, multi_panel: bool) -> TrailResult<()> {
        let mut session = self.lock().await;
        session.ready_dtu().await?;
        if multi_panel {
            session.ready_touchscreens().await?.prepare().await?;
        }
        Ok(())
    }

    async fn perform(
        &self,
        action: &PhysicalInputAction,
        geometry: ScreenGeometry,
        on_dispatch_start: DispatchStart,
    ) -> TrailResult<PlatformActionResult> {
        use PhysicalInputAction as Action;
        let resolution_started = Instant::now();
        let text_plan = match action {
            Action::TypeFocused { text } => Some(IosSimulatorInputPlan::keyboard_plan(text)?),
            _ => None,
        };
        let multi_touch = match action {
            Action::MultiTouch(gesture) => {
                let viewport = geometry.viewport_in_screen_points;
                Some((gesture, gesture.plan(viewport.width / viewport.height)?))
            }
            _ => None,
        };
        let resolution_time = resolution_started.elapsed();

        let mut session = self.lock().await;
        session.ready_dtu().await?;
        let target = session.action_target(action, geometry.display).await?;
        let dispatch_started = Instant::now();
        on_dispatch_start().await;
        match action {
            Action::TypeFocused { .. } => {
                Self::type_text(session, text_plan.unwrap_or_default()).await?;
            }
            Action::Back { .. } => {
                return Err(IosSimulatorInputPlan::unsupported("System Back is unavailable on iOS Simulator."));
            }
            Action::Shake => {
                return Err(IosSimulatorInputPlan::unsupported(
                    "iOS Simulator Shake is dispatched by the Session host bridge.",
                ));
            }
            Action::PressButton { .. } => {
                return Err(IosSimulatorInputPlan::unsupported(
                    "iOS Simulator hardware buttons are dispatched by the Session with the chrome's usage.",
                ));
            }
            _ => {
                let action = action.clone();
                let plan = multi_touch.as_ref().map(|(_, plan)| plan.clone());
                run_to_completion(async move { dispatch(&mut session, action, geometry, target, plan).await }).await?;
            }
        }
        let touches = match &multi_touch {
            Some((gesture, plan)) => gesture.performed_touches(plan, 0),
            None => PerformedTouch::from_action(action, 0).into_iter().collect(),
        };
        Ok(PlatformActionResult {
            resolution: IosSimulatorInputPlan::resolution(action, &geometry),
            resolution_nanoseconds: nanoseconds(resolution_time),
            dispatch_nanoseconds: nanoseconds(dispatch_started.elapsed()),
            touches,
        })
    }

    /// The Session resolves the gesture's display before touch-down; its `content_rotation` maps
    /// every phase's upright point to the native digitizer (a turned single panel too) and a
    /// multi-panel device's touches go to its touchscreen. The gesture stays on that display until
    /// it ends.
    async fn perform_interactive_pointer(
        &self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
        voice_over_reads_touch: bool,
    ) -> TrailResult<()> {
        let mut session = self.lock().await;
        let event = event.clone();
        run_to_completion(async move { session.interactive_pointer(&event, panel, voice_over_reads_touch).await }).await
    }

    async fn send_hardware_button(&self, usage: IosHardwareButtonUsage, phase: HardwareButtonPhase) -> TrailResult<()> {
        let mut session = self.lock().await;
        run_to_completion(async move { session.hardware_button(usage, phase).await }).await
    }

    async fn close(&self) {
        let mut session = self.lock().await;
        run_to_completion(async move { session.close().await }).await;
    }
}

pub(crate) fn nanoseconds(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}
