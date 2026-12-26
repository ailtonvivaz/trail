//! The Trail-owned subset of the scrcpy video/control wire protocol, as the pinned 5.0.1 server
//! speaks it (the layout is unchanged since 4.0).

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::ScreenOrientation;
use trail_stream::{ScreenStreamChunkKind, ScreenStreamCodec, ScreenStreamLimits};

use bytes::{BufMut, Bytes, BytesMut};

pub struct AndroidScrcpyProtocol;

impl AndroidScrcpyProtocol {
    pub const SERVER_VERSION: &'static str = "5.0.1";
    pub const DEVICE_NAME_LENGTH: usize = 64;
    pub const CODEC_IDENTIFIER_LENGTH: usize = 4;
    pub const PACKET_HEADER_LENGTH: usize = 12;
    pub const RESET_VIDEO_CONTROL_MESSAGE: &'static [u8] = &[17];
    pub const H264_CODEC_IDENTIFIER: &'static str = "h264";

    pub(crate) const SESSION_PACKET_FLAG: u8 = 0x80;
    pub(crate) const CONFIGURATION_PACKET_FLAG: u8 = 0x40;
    pub(crate) const KEYFRAME_PACKET_FLAG: u8 = 0x20;
    pub(crate) const PACKET_FLAG_MASK: u64 = 0xE000_0000_0000_0000;
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyStreamMetadata {
    pub device_name: String,
    pub codec: ScreenStreamCodec,
}

/// Pixel geometry announced by a scrcpy session packet. A new value denotes a display geometry
/// transition (including rotation); the hub remains responsible for reconciling it with the
/// Runner's point-space geometry and assigning the next stream epoch.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[non_exhaustive]
pub struct AndroidScrcpySessionGeometry {
    pub pixel_width: i64,
    pub pixel_height: i64,
    pub orientation: ScreenOrientation,
}

impl AndroidScrcpySessionGeometry {
    pub fn new(pixel_width: i64, pixel_height: i64) -> Result<Self, AndroidScrcpyProtocolError> {
        if pixel_width <= 0 || pixel_height <= 0 {
            return Err(AndroidScrcpyProtocolError::InvalidGeometry { width: pixel_width, height: pixel_height });
        }
        let orientation = if pixel_width < pixel_height {
            ScreenOrientation::Portrait
        } else if pixel_width > pixel_height {
            ScreenOrientation::Landscape
        } else {
            ScreenOrientation::Unknown
        };
        Ok(Self { pixel_width, pixel_height, orientation })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyVideoPacket {
    pub kind: ScreenStreamChunkKind,
    pub presentation_timestamp: u64,
    pub payload: Bytes,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyParserEvent {
    Metadata(AndroidScrcpyStreamMetadata),
    Session(AndroidScrcpySessionGeometry),
    Video(AndroidScrcpyVideoPacket),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub struct AndroidScrcpyParserLimits {
    pub maximum_payload_bytes: usize,
    pub maximum_buffered_bytes: usize,
}

impl AndroidScrcpyParserLimits {
    pub const PRODUCTION: Self = Self {
        maximum_payload_bytes: ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES,
        maximum_buffered_bytes: ScreenStreamLimits::MAXIMUM_PAYLOAD_BYTES + 4_096,
    };
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyProtocolError {
    InvalidLimits,
    BufferLimitExceeded { limit: usize, attempted: usize },
    UnsupportedCodec(String),
    InvalidDeviceName,
    InvalidGeometry { width: i64, height: i64 },
    InvalidPayloadSize { size: usize, limit: usize },
}

impl std::fmt::Display for AndroidScrcpyProtocolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for AndroidScrcpyProtocolError {}

/// `MotionEvent` actions the server forwards unchanged for a finger.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyTouchAction {
    Down = 0,
    Up = 1,
    Move = 2,
    Cancel = 3,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyKeyAction {
    Down = 0,
    Up = 1,
}

/// `KeyEvent` keycodes Trail injects.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AndroidScrcpyKeycode {
    Home = 3,
    Back = 4,
    DpadUp = 19,
    DpadDown = 20,
    DpadLeft = 21,
    DpadRight = 22,
    AltLeft = 57,
    ShiftLeft = 59,
    Tab = 61,
    Space = 62,
    Enter = 66,
    Delete = 67,
    Escape = 111,
    CtrlLeft = 113,
    MetaLeft = 117,
    AppSwitch = 187,
}

/// `KeyEvent` meta state bits (`META_*_ON`), the left-hand variants a hardware keyboard sets:
/// the generic bit and the side bit together, as Android itself reports them.
pub struct AndroidScrcpyMetaState;

impl AndroidScrcpyMetaState {
    pub const SHIFT: i32 = 0x1 | 0x40;
    pub const ALT: i32 = 0x2 | 0x10;
    pub const CONTROL: i32 = 0x1000 | 0x2000;
    pub const META: i32 = 0x1_0000 | 0x2_0000;
}

/// Input the pinned scrcpy server injects from its control socket.
///
/// Layouts are the server's `ControlMessageReader` (big-endian) at tag v5.0.1 (same as v4.0), the
/// version Trail ships (`AndroidScrcpyServerDescriptor`):
/// - INJECT_KEYCODE (0): action u8, keycode i32, repeat i32, metaState i32 — 14 bytes.
/// - INJECT_TEXT (1): length u32, UTF-8 bytes (at most 300).
/// - INJECT_TOUCH_EVENT (2): action u8, pointerId u64, x i32, y i32, screenWidth u16,
///   screenHeight u16, pressure u16 (fixed point, 1.0 = 0xFFFF), actionButton u32, buttons u32
///   — 32 bytes. The server drops a positional event whose screen size is not the size of the
///   video it currently encodes, so the position is in that frame's pixels.
/// - UHID_CREATE (12): id u16, vendorId u16, productId u16, name length u8 + UTF-8 name,
///   report descriptor length u16 + descriptor. The server creates a kernel input device
///   (`/dev/uhid`) that lives as long as the control socket.
/// - UHID_INPUT (13): id u16, report length u16 + report.
/// - UHID_DESTROY (14): id u16.
#[derive(Debug, Clone, PartialEq)]
pub enum AndroidScrcpyControlMessage {
    Keycode {
        action: AndroidScrcpyKeyAction,
        keycode: AndroidScrcpyKeycode,
        repeat: i32,
        meta_state: i32,
    },
    Text(String),
    UhidCreate {
        id: u16,
        vendor_id: u16,
        product_id: u16,
        name: String,
        report_descriptor: Bytes,
    },
    UhidInput {
        id: u16,
        report: Bytes,
    },
    UhidDestroy {
        id: u16,
    },
    Touch {
        action: AndroidScrcpyTouchAction,
        pointer_id: u64,
        x: i32,
        y: i32,
        screen_width: u16,
        screen_height: u16,
        pressure: f64,
    },
}

fn invalid(message: &str) -> TrailError {
    TrailError::new(TrailErrorCode::InvalidArgument, message)
}

impl AndroidScrcpyControlMessage {
    /// scrcpy's `POINTER_ID_GENERIC_FINGER`: a touch, not a mouse.
    pub const GENERIC_FINGER_POINTER_ID: u64 = u64::MAX - 1;
    pub const MAXIMUM_TEXT_BYTES: usize = 300;

    pub fn key(action: AndroidScrcpyKeyAction, keycode: AndroidScrcpyKeycode, meta_state: i32) -> Self {
        Self::Keycode { action, keycode, repeat: 0, meta_state }
    }

    pub fn encoded(&self) -> TrailResult<Bytes> {
        let mut data = BytesMut::new();
        match self {
            Self::Keycode { action, keycode, repeat, meta_state } => {
                data.put_u8(0);
                data.put_u8(*action as u8);
                data.put_i32(*keycode as i32);
                data.put_i32(*repeat);
                data.put_i32(*meta_state);
            }
            Self::Text(text) => {
                let bytes = text.as_bytes();
                if bytes.is_empty() || bytes.len() > Self::MAXIMUM_TEXT_BYTES {
                    return Err(invalid("scrcpy injects 1 through 300 UTF-8 bytes of text per message."));
                }
                data.put_u8(1);
                data.put_u32(bytes.len() as u32);
                data.put_slice(bytes);
            }
            Self::Touch { action, pointer_id, x, y, screen_width, screen_height, pressure } => {
                let inside = *screen_width > 0
                    && *screen_height > 0
                    && *x >= 0
                    && *y >= 0
                    && *x < i32::from(*screen_width)
                    && *y < i32::from(*screen_height);
                if !(inside && pressure.is_finite() && (0.0..=1.0).contains(pressure)) {
                    return Err(invalid("A scrcpy touch must lie inside its video frame with a pressure in 0...1."));
                }
                data.put_u8(2);
                data.put_u8(*action as u8);
                data.put_u64(*pointer_id);
                data.put_i32(*x);
                data.put_i32(*y);
                data.put_u16(*screen_width);
                data.put_u16(*screen_height);
                data.put_u16(Self::fixed_point_pressure(*pressure));
                data.put_u32(0); // actionButton: none for a finger
                data.put_u32(0); // buttons: none for a finger
            }
            Self::UhidCreate { id, vendor_id, product_id, name, report_descriptor } => {
                let name_bytes = name.as_bytes();
                if name_bytes.len() > usize::from(u8::MAX)
                    || report_descriptor.is_empty()
                    || report_descriptor.len() > usize::from(u16::MAX)
                {
                    return Err(invalid(
                        "A scrcpy UHID device needs a name of at most 255 bytes and a report descriptor.",
                    ));
                }
                data.put_u8(12);
                data.put_u16(*id);
                data.put_u16(*vendor_id);
                data.put_u16(*product_id);
                data.put_u8(name_bytes.len() as u8);
                data.put_slice(name_bytes);
                data.put_u16(report_descriptor.len() as u16);
                data.put_slice(report_descriptor);
            }
            Self::UhidInput { id, report } => {
                if report.is_empty() || report.len() > usize::from(u16::MAX) {
                    return Err(invalid("A scrcpy UHID input report cannot be empty."));
                }
                data.put_u8(13);
                data.put_u16(*id);
                data.put_u16(report.len() as u16);
                data.put_slice(report);
            }
            Self::UhidDestroy { id } => {
                data.put_u8(14);
                data.put_u16(*id);
            }
        }
        Ok(data.freeze())
    }

    /// Splits `text` into INJECT_TEXT messages of at most 300 UTF-8 bytes, never inside a
    /// character (grapheme cluster).
    pub fn text_messages(text: &str) -> Vec<Self> {
        let mut messages = Vec::new();
        let mut chunk = String::new();
        for grapheme in graphemes(text) {
            if chunk.len() + grapheme.len() > Self::MAXIMUM_TEXT_BYTES && !chunk.is_empty() {
                messages.push(Self::Text(std::mem::take(&mut chunk)));
            }
            chunk.push_str(grapheme);
        }
        if !chunk.is_empty() {
            messages.push(Self::Text(chunk));
        }
        messages
    }

    /// scrcpy's `sc_float_to_u16fp`: `f * 2^16`, with 1.0 saturating to 0xFFFF.
    pub fn fixed_point_pressure(pressure: f64) -> u16 {
        let scaled = (pressure * 65_536.0) as u32;
        if scaled >= 0xFFFF { 0xFFFF } else { scaled as u16 }
    }
}

fn graphemes(text: &str) -> impl Iterator<Item = &str> {
    use unicode_segmentation::UnicodeSegmentation;
    text.graphemes(true)
}
