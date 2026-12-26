//! How a Session drives the simulator's HID.
//!
//! The seam is here, one level below the Session's input contract: what changes between Xcode
//! versions is only the way an event reaches the guest.

use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use async_trait::async_trait;
use trail_base::TrailResult;
use trail_ios_frame::IosHardwareButtonUsage;
use trail_ios_toolchain::{
    IosSimulatorGuestService, IosSimulatorGuestServiceAvailability, IosSimulatorGuestServices, IosSimulatorVersion, LOG,
};
use trail_logging::LogValue;
use trail_runtime::{
    HardwareButtonPhase, InteractivePointerEvent, PhysicalInputAction, PlatformActionResult, ScreenDisplay,
    ScreenGeometry,
};

use crate::dtuhid_transport::IosSimulatorDtuhidTransport;
use crate::indigo_transport::IosSimulatorIndigoTransport;

/// Told once, right before the first event of an action leaves the host.
pub type DispatchStart = Box<dyn FnOnce() -> Pin<Box<dyn Future<Output = ()> + Send>> + Send>;

/// A gesture or a key chord that has begun always ends: dropping one of these futures after the
/// first event went out leaves the rest of that gesture running in a task of its own.
#[async_trait]
pub trait IosSimulatorInputTransport: Send + Sync {
    fn kind(&self) -> IosSimulatorInputTransportKind;

    /// Pays whatever the transport sets up before its first event. `multi_panel` is an iPhone Duo,
    /// whose touches have to name a panel.
    async fn prepare(&self, multi_panel: bool) -> TrailResult<()>;

    async fn perform(
        &self,
        action: &PhysicalInputAction,
        geometry: ScreenGeometry,
        on_dispatch_start: DispatchStart,
    ) -> TrailResult<PlatformActionResult>;

    /// A live gesture: `Began` once, then `Moved`/`Ended`/`Cancelled` in sequence. `panel` on
    /// `Began` is the display the gesture lands on
    /// (`IosSimulatorInputPlan::interactive_pointer_display`): its `content_rotation` maps the
    /// upright point to the native digitizer, and a multi-panel device's touches name it. Later
    /// phases pass `None` and stay on the `Began` display. `voice_over_reads_touch` on `Began`:
    /// VoiceOver is on, and it reads a finger at rest (a tap) only from the digitizer path, so a
    /// one-finger gesture lands there.
    async fn perform_interactive_pointer(
        &self,
        event: &InteractivePointerEvent,
        panel: Option<ScreenDisplay>,
        voice_over_reads_touch: bool,
    ) -> TrailResult<()>;

    /// One edge of a hardware button press, by the HID usage the device's chrome declares. The
    /// caller owns the hold between down and up.
    async fn send_hardware_button(&self, usage: IosHardwareButtonUsage, phase: HardwareButtonPhase) -> TrailResult<()>;

    async fn close(&self);
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorInputTransportKind {
    /// The guest `dtuhidd` digitizer service. Only Xcode 27's CoreSimulator ships it.
    Dtuhid,
    /// Legacy Indigo HID messages over `SimDeviceLegacyHIDClient`, which both Xcode 26's and
    /// Xcode 27's SimulatorKit export.
    Indigo,
}

impl IosSimulatorInputTransportKind {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Dtuhid => "dtuhid",
            Self::Indigo => "indigo",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorInputTransportReason {
    Overridden,
    /// `dtuhidd` is in the host's CoreSimulator and that CoreSimulator is new enough.
    DtuhiddPresent,
    /// The host's CoreSimulator has no `dtuhidd`: an Xcode 26-only machine.
    DtuhiddMissing,
    /// `dtuhidd` is on disk but its CoreSimulator predates the version that drives it.
    CoreSimulatorTooOld,
}

impl IosSimulatorInputTransportReason {
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Overridden => "overridden",
            Self::DtuhiddPresent => "dtuhidd_present",
            Self::DtuhiddMissing => "dtuhidd_missing",
            Self::CoreSimulatorTooOld => "core_simulator_too_old",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorInputTransportSelection {
    pub kind: IosSimulatorInputTransportKind,
    pub reason: IosSimulatorInputTransportReason,
    /// The host's CoreSimulator version, when it could be read.
    pub core_simulator_version: Option<String>,
}

/// Picks the input transport from an observed fact, never from trial and error.
#[derive(Clone)]
pub struct IosSimulatorInputTransportSelector {
    pub environment: HashMap<String, String>,
    pub services: IosSimulatorGuestServices,
}

impl Default for IosSimulatorInputTransportSelector {
    fn default() -> Self {
        Self {
            environment: std::env::vars_os()
                .filter_map(|(key, value)| Some((key.into_string().ok()?, value.into_string().ok()?)))
                .collect(),
            services: IosSimulatorGuestServices::default(),
        }
    }
}

impl IosSimulatorInputTransportSelector {
    /// Forces a transport, so the one this host would not pick can still be exercised here.
    /// `TRAIL_IOS_INPUT_TRANSPORT=indigo` runs the whole Indigo path on an Xcode 27 machine without
    /// downgrading anything.
    pub const OVERRIDE_ENVIRONMENT_KEY: &'static str = "TRAIL_IOS_INPUT_TRANSPORT";
    pub const MINIMUM_CORE_SIMULATOR_VERSION: IosSimulatorVersion =
        IosSimulatorGuestServices::MINIMUM_CORE_SIMULATOR_VERSION;

    pub fn select(&self) -> IosSimulatorInputTransportSelection {
        let reported = self.services.core_simulator_version_text();
        let forced = self
            .environment
            .get(Self::OVERRIDE_ENVIRONMENT_KEY)
            .map(|value| value.trim())
            .filter(|value| !value.is_empty());
        if let Some(forced) = forced {
            let kind = match forced.to_lowercase().as_str() {
                "dtuhid" => Some(IosSimulatorInputTransportKind::Dtuhid),
                "indigo" => Some(IosSimulatorInputTransportKind::Indigo),
                _ => None,
            };
            if let Some(kind) = kind {
                return IosSimulatorInputTransportSelection {
                    kind,
                    reason: IosSimulatorInputTransportReason::Overridden,
                    core_simulator_version: reported,
                };
            }
            LOG.debug(
                "The input transport override is not a transport name; ignoring it",
                &[("variable", LogValue::private(Self::OVERRIDE_ENVIRONMENT_KEY))],
            );
        }
        self.observed(reported)
    }

    fn observed(&self, reported: Option<String>) -> IosSimulatorInputTransportSelection {
        use IosSimulatorInputTransportKind::{Dtuhid, Indigo};
        use IosSimulatorInputTransportReason as Reason;
        let (kind, reason) = match self.services.availability(IosSimulatorGuestService::Digitizer) {
            IosSimulatorGuestServiceAvailability::Available => (Dtuhid, Reason::DtuhiddPresent),
            IosSimulatorGuestServiceAvailability::Missing => (Indigo, Reason::DtuhiddMissing),
            IosSimulatorGuestServiceAvailability::CoreSimulatorTooOld => (Indigo, Reason::CoreSimulatorTooOld),
        };
        IosSimulatorInputTransportSelection { kind, reason, core_simulator_version: reported }
    }
}

pub struct IosSimulatorInputTransportFactory;

impl IosSimulatorInputTransportFactory {
    pub fn make(udid: &str) -> Arc<dyn IosSimulatorInputTransport> {
        Self::make_selected(udid, &IosSimulatorInputTransportSelector::default().select())
    }

    pub fn make_selected(
        udid: &str,
        selection: &IosSimulatorInputTransportSelection,
    ) -> Arc<dyn IosSimulatorInputTransport> {
        LOG.notice(
            "iOS Simulator input transport",
            &[
                ("kind", LogValue::public(selection.kind.as_str())),
                ("reason", LogValue::private(selection.reason.as_str())),
                ("coreSimulator", LogValue::private(selection.core_simulator_version.as_deref().unwrap_or("unknown"))),
            ],
        );
        match selection.kind {
            IosSimulatorInputTransportKind::Dtuhid => Arc::new(IosSimulatorDtuhidTransport::new(udid)),
            IosSimulatorInputTransportKind::Indigo => Arc::new(IosSimulatorIndigoTransport::new(udid)),
        }
    }
}
