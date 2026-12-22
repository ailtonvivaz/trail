//! The controls of the simulator's virtual-machine provider, the ones Device Hub's hinge slider
//! and orientation picker send. The guest's `locationd` turns a report into a hinge angle or a
//! device orientation.
//!
//! Wire format from idb `IndigoVendorDefinedEvent.virtualMachineControl` (MIT, Meta) and sim-use
//! `VendorDefinedHID.swift` (Apache-2.0).

use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use trail_base::{OnDrop, TrailError, TrailErrorCode, TrailResult};
use trail_ios_toolchain::LOG;
use trail_logging::LogValue;

use crate::channel::IosCoreDeviceChannel;
use crate::native::{SerializableValue, XpcObject, serialize_binary};

/// Device orientations the orientation picker accepts, in the provider's vocabulary (device
/// convention: `LandscapeLeft` turns the interface to landscape-right).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum IosVirtualMachineOrientation {
    Portrait,
    PortraitUpsideDown,
    LandscapeLeft,
    LandscapeRight,
}

impl IosVirtualMachineOrientation {
    pub const ALL: [Self; 4] = [Self::Portrait, Self::PortraitUpsideDown, Self::LandscapeLeft, Self::LandscapeRight];

    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Portrait => "portrait",
            Self::PortraitUpsideDown => "pud",
            Self::LandscapeLeft => "landscape-left",
            Self::LandscapeRight => "landscape-right",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum IosVirtualMachineControl {
    /// `0` closed … `180` flat.
    Hinge {
        degrees: f64,
    },
    Orientation(IosVirtualMachineOrientation),
}

impl IosVirtualMachineControl {
    pub const SERVICE: &'static str = "com.apple.coredevice.feature.remote.hid.vendordefined";
    pub const PROVIDER: &'static str = "com.apple.Virtualization.VirtualMachines";
    pub const USAGE_PAGE: u64 = 0xFF61;
    pub const USAGE: u64 = 0x5B;

    pub const fn source(&self) -> &'static str {
        match self {
            Self::Hinge { .. } => "hinge-slider-control",
            Self::Orientation(_) => "orientation-picker-control",
        }
    }

    pub fn validated(self) -> TrailResult<Self> {
        if let Self::Hinge { degrees } = self
            && !(degrees.is_finite() && (0.0..=180.0).contains(&degrees))
        {
            let text = if degrees.is_nan() { "nan".to_owned() } else { format!("{degrees:?}") };
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                "A hinge angle must be between 0 and 180 degrees.",
            )
            .detail("degrees", text));
        }
        Ok(self)
    }

    /// The payload as an IOKit binary property list (`OSSerializeBinary`), serialized by IOKit's
    /// own `IOCFSerialize` so the guest's `OSUnserializeBinary` reads exactly what it expects.
    pub fn serialized_payload(&self) -> TrailResult<Vec<u8>> {
        let (value, kind) = match self.validated()? {
            Self::Hinge { degrees } => (SerializableValue::Number(degrees), "range"),
            Self::Orientation(orientation) => (SerializableValue::Text(orientation.as_str()), "enum"),
        };
        serialize_binary(&[
            ("provider", SerializableValue::Text(Self::PROVIDER)),
            ("source", SerializableValue::Text(self.source())),
            ("type", SerializableValue::Text(kind)),
            ("value", value),
        ])
        .ok_or_else(|| {
            TrailError::new(TrailErrorCode::Internal, "The virtual-machine control report could not be serialized.")
                .detail("source", self.source())
        })
    }

    /// The `dtuhidd` `IndigoVendorDefinedEvent` carrying this report.
    pub fn message(&self) -> TrailResult<XpcObject> {
        let data = self.serialized_payload()?;
        let payload = XpcObject::dictionary([
            ("usagePage", XpcObject::uint64(Self::USAGE_PAGE)),
            ("usage", XpcObject::uint64(Self::USAGE)),
            ("version", XpcObject::uint64(0)),
            ("data", XpcObject::data(&data)),
        ]);
        Ok(XpcObject::dictionary([
            ("messageType", XpcObject::string("IndigoVendorDefinedEvent")),
            ("isBarrier", XpcObject::boolean(false)),
            ("featureIdentifier", XpcObject::string(Self::SERVICE)),
            ("payload", payload),
        ]))
    }

    /// `dtuhidd` answers a bare barrier once everything sent before it has been dispatched.
    pub fn barrier() -> XpcObject {
        XpcObject::dictionary([("isBarrier", XpcObject::boolean(true))])
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct IosVirtualMachineControlTiming {
    /// Covers a demand launch of `dtuhidd`.
    pub barrier_timeout: Duration,
    /// The new peer's services appearing after its first message.
    pub activation_tail: Duration,
}

impl Default for IosVirtualMachineControlTiming {
    fn default() -> Self {
        Self { barrier_timeout: Duration::from_secs(4), activation_tail: Duration::from_millis(800) }
    }
}

pub type IosVirtualMachineControlConnect = Arc<dyn Fn() -> TrailResult<Arc<dyn IosCoreDeviceChannel>> + Send + Sync>;

#[derive(Default)]
struct State {
    channel: Option<Arc<dyn IosCoreDeviceChannel>>,
    activated: bool,
}

/// Drives the hinge and orientation of a simulator through the guest `dtuhidd` vendor-defined
/// service, over one connection held for the life of the Session.
///
/// `dtuhidd` creates its per-peer services when a peer first speaks (~0.8 s) and drops them, with
/// any report not yet taken, when the peer disconnects. So the connection is kept, activated once
/// by a barrier round trip plus a tail, and every report is followed by a barrier so `apply`
/// returns only once the daemon has dispatched it. The effect on the device (fold angle, lit
/// panel) is confirmed by reading CoreDevice back, not here.
pub struct IosVirtualMachineControlWriter {
    connect: IosVirtualMachineControlConnect,
    timing: IosVirtualMachineControlTiming,
    state: Mutex<State>,
    /// Serializes `apply`, so activation runs once and reports keep their order.
    gate: tokio::sync::Mutex<()>,
}

impl IosVirtualMachineControlWriter {
    pub fn new(timing: IosVirtualMachineControlTiming, connect: IosVirtualMachineControlConnect) -> Self {
        Self { connect, timing, state: Mutex::new(State::default()), gate: tokio::sync::Mutex::new(()) }
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    pub async fn apply(&self, control: IosVirtualMachineControl) -> TrailResult<()> {
        let message = control.message()?;
        let _turn = self.gate.lock().await;
        let channel = self.current_channel()?;
        if !self.lock().activated {
            self.barrier(channel.as_ref()).await?;
            tokio::time::sleep(self.timing.activation_tail).await;
            self.lock().activated = true;
        }
        // An unconfirmed report, failed or abandoned, drops the connection.
        let unconfirmed = OnDrop::new(|| self.drop_channel(&channel));
        let confirmed = match channel.send(&message) {
            Ok(()) => self.barrier(channel.as_ref()).await,
            Err(error) => Err(error),
        };
        match confirmed {
            Ok(()) => {
                unconfirmed.disarm();
                Ok(())
            }
            Err(error) => {
                LOG.debug(
                    "virtual-machine control report not confirmed",
                    &[("source", LogValue::private(control.source())), ("cause", LogValue::error(&error))],
                );
                Err(error)
            }
        }
    }

    pub fn close(&self) {
        let channel = std::mem::take(&mut *self.lock()).channel;
        if let Some(channel) = channel {
            channel.cancel();
        }
    }

    fn current_channel(&self) -> TrailResult<Arc<dyn IosCoreDeviceChannel>> {
        if let Some(channel) = self.lock().channel.clone()
            && !channel.is_invalidated()
        {
            return Ok(channel);
        }
        let channel = (self.connect)()?;
        *self.lock() = State { channel: Some(channel.clone()), activated: false };
        Ok(channel)
    }

    /// A channel whose report was not confirmed may have lost its peer services; the next report
    /// reconnects and re-activates.
    fn drop_channel(&self, channel: &Arc<dyn IosCoreDeviceChannel>) {
        {
            let mut state = self.lock();
            let is_current = state
                .channel
                .as_ref()
                .is_some_and(|current| std::ptr::addr_eq(Arc::as_ptr(current), Arc::as_ptr(channel)));
            if is_current {
                *state = State::default();
            }
        }
        channel.cancel();
    }

    async fn barrier(&self, channel: &dyn IosCoreDeviceChannel) -> TrailResult<()> {
        channel.request(IosVirtualMachineControl::barrier(), self.timing.barrier_timeout).await.map(drop)
    }
}
