//! A touch screen Trail plugs into a physical device through scrcpy's UHID messages, for the
//! touches the screen reader reads.
//!
//! TalkBack's touch exploration only sees touches that pass through the accessibility input
//! filter. Touches injected with `InputManager.injectInputEvent` (scrcpy's INJECT_TOUCH_EVENT)
//! skip it and reach the app; a UHID device is a kernel input device, so its fingers reach
//! TalkBack as a person's do (measured on a moto g54, TalkBack 17.1). The device lives as long as
//! the scrcpy control socket that created it.

use bytes::{BufMut, Bytes, BytesMut};
use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::InteractivePointerEvent;

use super::android_scrcpy_protocol::AndroidScrcpyControlMessage;

pub struct AndroidScrcpyUhidTouchScreen;

/// A finger on the panel: `x` and `y` are 0...1 in the panel's natural orientation, whatever
/// the interface's; Android turns them itself.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct AndroidScrcpyUhidFinger {
    pub id: u8,
    pub is_down: bool,
    pub x: f64,
    pub y: f64,
}

impl AndroidScrcpyUhidTouchScreen {
    pub const ID: u16 = 2;
    pub const NAME: &'static str = "Trail touch screen";
    /// Fingers one report carries: the most a Trail gesture has.
    pub const MAXIMUM_FINGERS: usize = InteractivePointerEvent::MAXIMUM_FINGER_COUNT;
    pub const LOGICAL_MAXIMUM: u16 = 0x7FFF;

    /// Time for `InputReader` to add the touch screen before its first finger counts (100 ms was
    /// enough on a moto g54).
    pub const SETTLE_NANOSECONDS: u64 = 300_000_000;
    /// How long a tap's finger stays down.
    pub const TAP_NANOSECONDS: u64 = 50_000_000;

    pub fn create() -> AndroidScrcpyControlMessage {
        AndroidScrcpyControlMessage::UhidCreate {
            id: Self::ID,
            vendor_id: 0,
            product_id: 0,
            name: Self::NAME.to_owned(),
            report_descriptor: Self::report_descriptor(),
        }
    }

    /// A HID touch screen: per finger, tip switch, contact identifier, X and Y; then the contact
    /// count. It declares no Contact Count Maximum: the kernel would read that feature from the
    /// device and scrcpy never answers.
    pub fn report_descriptor() -> Bytes {
        const FINGER: &[u8] = &[
            0x05, 0x0D, 0x09, 0x22, 0xA1, 0x02, // Digitizer, Finger, Collection (Logical)
            0x09, 0x42, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x01, 0x81, 0x02, // Tip Switch
            0x95, 0x07, 0x81, 0x03, // padding
            0x09, 0x51, 0x25, 0x09, 0x75, 0x08, 0x95, 0x01, 0x81, 0x02, // Contact Identifier 0...9
            0x05, 0x01, 0x26, 0xFF, 0x7F, 0x75, 0x10, 0x95, 0x01, // Generic Desktop, 0...32767
            0x09, 0x30, 0x81, 0x02, 0x09, 0x31, 0x81, 0x02, 0xC0, // X, Y, End Collection
        ];
        let mut descriptor = BytesMut::new();
        descriptor.put_slice(&[0x05, 0x0D, 0x09, 0x04, 0xA1, 0x01]); // Digitizer, Touch Screen, Application
        for _ in 0..Self::MAXIMUM_FINGERS {
            descriptor.put_slice(FINGER);
        }
        descriptor.put_slice(&[
            0x05,
            0x0D,
            0x09,
            0x54,
            0x15,
            0x00,
            0x25,
            Self::MAXIMUM_FINGERS as u8, // Contact Count
            0x75,
            0x08,
            0x95,
            0x01,
            0x81,
            0x02,
            0xC0,
        ]);
        descriptor.freeze()
    }

    pub fn report(fingers: &[AndroidScrcpyUhidFinger]) -> TrailResult<Bytes> {
        if !(1..=Self::MAXIMUM_FINGERS).contains(&fingers.len()) {
            return Err(TrailError::new(
                TrailErrorCode::InvalidArgument,
                format!("A touch screen report carries 1 through {} fingers.", Self::MAXIMUM_FINGERS),
            ));
        }
        let mut data = BytesMut::new();
        for finger in fingers {
            data.put_u8(u8::from(finger.is_down));
            data.put_u8(finger.id);
            for coordinate in [finger.x, finger.y] {
                let value = (coordinate.clamp(0.0, 1.0) * f64::from(Self::LOGICAL_MAXIMUM)).round() as u16;
                data.put_u16_le(value);
            }
        }
        data.put_bytes(0, (Self::MAXIMUM_FINGERS - fingers.len()) * 6);
        data.put_u8(fingers.len() as u8);
        Ok(data.freeze())
    }
}
