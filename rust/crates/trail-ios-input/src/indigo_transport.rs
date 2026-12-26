//! The Indigo input transport: HID messages built by SimulatorKit and handed to
//! `SimDeviceLegacyHIDClient`.
//!
//! Xcode 26 puts no CoreDevice service in the guest at all, only `CoreSimulatorBridge`; the whole
//! `dt*` family is Xcode 27's. Both Xcode 26's and Xcode 27's SimulatorKit export the
//! `IndigoHIDMessage*` symbols and `SimDeviceLegacyHIDClient`, so one implementation serves both.
//!
//! What it does not do is iPhone Duo: naming a panel needs the per-panel touchscreen service, which
//! is Xcode 27's, and a Duo cannot run on Xcode 26 in the first place. `prepare` says so rather than
//! quietly driving the wrong panel.

use std::sync::Arc;

use async_trait::async_trait;
use tokio::sync::{Mutex, OwnedMutexGuard};
use tokio::time::Instant;
use trail_base::{TrailError, TrailErrorCode, TrailResult, run_to_completion};
use trail_ios_frame::IosHardwareButtonUsage;
use trail_runtime::{
    HardwareButtonPhase, InteractivePointerEvent, PerformedTouch, PhysicalInputAction, PlatformActionResult,
    ScreenDisplay, ScreenGeometry,
};

use crate::dtuhid_transport::nanoseconds;
use crate::indigo_session::IndigoSession;
use crate::input_plan::{IosSimulatorInputPlan, IosSimulatorKeystroke};
use crate::input_transport::{DispatchStart, IosSimulatorInputTransport, IosSimulatorInputTransportKind};
use crate::navigation_style::IosSystemNavigationStyle;

/// Indigo's built-in digitizer slot. On a multi-panel device the slot belongs to whichever
/// integrated panel registered last (iPhone Duo: the inner panel), so touches there must name the
/// lit panel's own registration, `0x40000000 | screenID` (Baguette's measurement).
pub(crate) const BUILT_IN_DIGITIZER_SLOT: u32 = 0x32;

pub(crate) fn digitizer_target(display: Option<&ScreenDisplay>) -> u32 {
    display
        .filter(|display| display.is_foldable())
        .and_then(|display| u32::try_from(display.identifier).ok())
        .filter(|identifier| *identifier < 0x4000_0000)
        .map_or(BUILT_IN_DIGITIZER_SLOT, |identifier| 0x4000_0000 | identifier)
}

/// Multi-finger input is not proven on the Indigo digitizer (Xcode 26 only; Xcode 27 uses the
/// dtuhid transport), so it is refused instead of sent unverified.
pub(crate) fn multi_touch_unsupported() -> TrailError {
    IosSimulatorInputPlan::unsupported(
        "Multi-finger input on the iOS Simulator needs Xcode 27: the Indigo transport does not support it.",
    )
}

pub struct IosSimulatorIndigoTransport {
    session: Arc<Mutex<IndigoSession>>,
}

impl IosSimulatorIndigoTransport {
    pub fn new(udid: &str) -> Self {
        Self { session: Arc::new(Mutex::new(IndigoSession::new(udid))) }
    }

    async fn lock(&self) -> OwnedMutexGuard<IndigoSession> {
        Arc::clone(&self.session).lock_owned().await
    }

    async fn type_text(
        mut session: OwnedMutexGuard<IndigoSession>,
        plan: Vec<IosSimulatorKeystroke>,
    ) -> TrailResult<()> {
        if plan.is_empty() {
            return Err(TrailError::new(TrailErrorCode::InvalidArgument, "Input text must not be empty."));
        }
        let mut dispatched = false;
        for (position, stroke) in plan.into_iter().enumerate() {
            // A caller that goes away stops here, between keys, with nothing held down.
            if position > 0 {
                tokio::time::sleep(std::time::Duration::from_millis(IosSimulatorInputPlan::INTER_KEY_MILLISECONDS))
                    .await;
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
        Ok(())
    }
}

#[async_trait]
impl IosSimulatorInputTransport for IosSimulatorIndigoTransport {
    fn kind(&self) -> IosSimulatorInputTransportKind {
        IosSimulatorInputTransportKind::Indigo
    }

    async fn prepare(&self, multi_panel: bool) -> TrailResult<()> {
        if multi_panel {
            return Err(IosSimulatorInputPlan::unsupported(
                "iPhone Duo input needs Xcode 27: the Indigo transport cannot name a panel.",
            ));
        }
        let mut session = self.lock().await;
        run_to_completion(async move { session.ensure_ready().await }).await
    }

    async fn perform(
        &self,
        action: &PhysicalInputAction,
        geometry: ScreenGeometry,
        on_dispatch_start: DispatchStart,
    ) -> TrailResult<PlatformActionResult> {
        use PhysicalInputAction as Action;
        let resolution_started = Instant::now();
        if matches!(action, Action::MultiTouch(_)) {
            return Err(multi_touch_unsupported());
        }
        let text_plan = match action {
            Action::TypeFocused { text } => Some(IosSimulatorInputPlan::keyboard_plan(text)?),
            _ => None,
        };
        let target = digitizer_target(geometry.display.as_ref());
        let resolution_time = resolution_started.elapsed();

        let mut session = self.lock().await;
        session.ensure_ready().await?;
        let dispatch_started = Instant::now();
        on_dispatch_start().await;
        match action {
            Action::TypeFocused { .. } => Self::type_text(session, text_plan.unwrap_or_default()).await?,
            Action::MultiTouch(_) => return Err(multi_touch_unsupported()),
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
                let style = IosSystemNavigationStyle::resolve(None, &geometry);
                run_to_completion(async move { session.dispatch(action, geometry, target, style).await }).await?;
            }
        }
        Ok(PlatformActionResult {
            resolution: IosSimulatorInputPlan::resolution(action, &geometry),
            resolution_nanoseconds: nanoseconds(resolution_time),
            dispatch_nanoseconds: nanoseconds(dispatch_started.elapsed()),
            touches: PerformedTouch::from_action(action, 0).into_iter().collect(),
        })
    }

    /// The Session resolves the gesture's display before touch-down; its `content_rotation` maps
    /// every phase's upright point to the native digitizer (a turned single panel too) and a
    /// multi-panel device's touches name it. The gesture stays on that display until it ends.
    async fn perform_interactive_pointer(
        &self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
        _voice_over_reads_touch: bool,
    ) -> TrailResult<()> {
        if event.finger_count() != 1 {
            return Err(multi_touch_unsupported());
        }
        let mut session = self.lock().await;
        let event = event.clone();
        run_to_completion(async move { session.interactive_pointer(&event, panel).await }).await
    }

    /// SimulatorKit's legacy button message carries Indigo button codes, not the HID usages the
    /// DeviceKit chrome declares, and no mapping between them is known: say so instead of guessing.
    async fn send_hardware_button(
        &self,
        usage: IosHardwareButtonUsage,
        _phase: HardwareButtonPhase,
    ) -> TrailResult<()> {
        Err(TrailError::new(
            TrailErrorCode::InputUnsupported,
            "Hardware buttons need Xcode 27's CoreDevice HID path on iOS Simulator.",
        )
        .detail("usagePage", usage.page.to_string())
        .detail("usage", usage.code.to_string()))
    }

    async fn close(&self) {
        let mut session = self.lock().await;
        run_to_completion(async move { session.close().await }).await;
    }
}
