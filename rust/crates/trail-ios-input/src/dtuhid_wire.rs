//! Wire vocabulary of the guest `dtuhidd` digitizer service (Xcode 27 / CoreSimulator ≥ 1155.4).
//!
//! From that CoreSimulator the guest drops legacy Indigo button and keyboard messages on every
//! boot, and legacy touch is unreliable, so `dtuhidd` (the CoreDevice HID path Device Hub itself
//! uses) is the input transport. Each event is a plain XPC dictionary: a `messageType`
//! discriminator, the `featureIdentifier` (the service name), an `isBarrier` flag and a typed
//! `payload`. Enumerations ride as `uint64`, coordinates as `double`, normalized top-left `0...1`.
//! Shapes derived from idb's `FBSimulatorControl/HID/DTUHIDModels.swift` (MIT, Meta).

use trail_runtime::ScreenEdges;

use crate::native::XpcObject;

pub(crate) const DIGITIZER_SERVICE: &str = "com.apple.coredevice.feature.remote.hid.digitizer";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ContactPhase {
    Start = 0,
    Position = 1,
    End = 2,
}

/// `HIDButtonState` is 1-based: `0` is rejected at decode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ButtonState {
    Down = 1,
    Up = 2,
}

/// HID Consumer-page (0x0C) usage of a hardware button.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ConsumerButton {
    pub page: u64,
    pub code: u64,
}

impl ConsumerButton {
    /// Consumer "Menu": SpringBoard's Home on every iPhone, Face ID models included.
    pub(crate) const HOME: Self = Self { page: 0x0C, code: 0x40 };
}

/// Screen edges a contact begins on, in the DTU wire's bit layout. Which edges a contact starts on
/// is the shared [`ScreenEdges`] rule (the physical iPhone uses the same one).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Edge(pub u64);

impl Edge {
    pub(crate) const BOTTOM: Self = Self(0x01);
    pub(crate) const LEFT: Self = Self(0x02);
    pub(crate) const RIGHT: Self = Self(0x04);
    pub(crate) const TOP: Self = Self(0x08);

    /// `x` and `y` are normalized in the digitizer's native space.
    pub(crate) fn starting_at(x: f64, y: f64) -> Self {
        let edges = ScreenEdges::starting_at_xy(x, y);
        let bits = [
            (ScreenEdges::BOTTOM, Self::BOTTOM),
            (ScreenEdges::TOP, Self::TOP),
            (ScreenEdges::LEFT, Self::LEFT),
            (ScreenEdges::RIGHT, Self::RIGHT),
        ];
        Self(bits.iter().filter(|(shared, _)| edges.contains(*shared)).fold(0, |all, (_, wire)| all | wire.0))
    }

    pub(crate) fn is_empty(self) -> bool {
        self.0 == 0
    }
}

pub(crate) fn touch(x: f64, y: f64, phase: ContactPhase, edge: Edge, target: u64) -> XpcObject {
    let mut point = XpcObject::dictionary();
    point.set_double("x", x);
    point.set_double("y", y);
    let mut payload = XpcObject::dictionary();
    payload.set_value("pointOne", point);
    payload.set_uint64("eventType", phase as u64);
    payload.set_uint64("edge", edge.0);
    payload.set_uint64("target", target);
    envelope("IndigoDigitizerEvent", payload, false)
}

pub(crate) fn button(button: ConsumerButton, state: ButtonState) -> XpcObject {
    let mut payload = XpcObject::dictionary();
    payload.set_uint64("usagePage", button.page);
    payload.set_uint64("usageCode", button.code);
    payload.set_uint64("state", state as u64);
    envelope("IndigoButtonEvent", payload, false)
}

pub(crate) fn key(usage: u64, state: ButtonState, is_barrier: bool) -> XpcObject {
    let mut payload = XpcObject::dictionary();
    payload.set_uint64("usageCode", usage);
    payload.set_uint64("state", state as u64);
    envelope("IndigoKeyboardButtonEvent", payload, is_barrier)
}

/// Usage `0` ("no event indicated") as a barrier: the daemon answers and the guest sees nothing.
pub(crate) fn liveness_probe() -> XpcObject {
    key(0, ButtonState::Up, true)
}

fn envelope(message_type: &str, payload: XpcObject, is_barrier: bool) -> XpcObject {
    let mut message = XpcObject::dictionary();
    message.set_string("messageType", message_type);
    message.set_bool("isBarrier", is_barrier);
    message.set_string("featureIdentifier", DIGITIZER_SERVICE);
    message.set_value("payload", payload);
    message
}
