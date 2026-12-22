//! What both transports work out before they touch their own wire: which keys a text becomes, where
//! a point lands in the panel's native buffer, and what the action resolved to.
//!
//! This is product logic, not transport: it must not drift between the two.

use std::collections::HashSet;

use trail_base::{TrailError, TrailErrorCode, TrailResult};
use trail_runtime::{
    InputKey, InputKeyModifier, InputKeyModifierExt, InputResolution, InputResolutionMethod, NormalizedPoint,
    PhysicalInputAction, ScreenDisplay, ScreenGeometry,
};
use unicode_normalization::UnicodeNormalization;
use unicode_segmentation::UnicodeSegmentation;

/// A modifier held around a key, by its HID keyboard usage.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum IosSimulatorKeyModifier {
    Control = 0xE0,
    Shift = 0xE1,
    Option = 0xE2,
    Command = 0xE3,
}

impl From<InputKeyModifier> for IosSimulatorKeyModifier {
    fn from(modifier: InputKeyModifier) -> Self {
        match modifier {
            InputKeyModifier::Shift => Self::Shift,
            InputKeyModifier::Control => Self::Control,
            InputKeyModifier::Option => Self::Option,
            InputKeyModifier::Command => Self::Command,
        }
    }
}

/// One key press with the modifiers held around it, outermost first.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct IosSimulatorKeystroke {
    pub usage: u32,
    pub modifiers: Vec<IosSimulatorKeyModifier>,
}

impl IosSimulatorKeystroke {
    pub fn new(usage: u32, modifiers: Vec<IosSimulatorKeyModifier>) -> Self {
        Self { usage, modifiers }
    }

    pub fn plain(usage: u32) -> Self {
        Self::new(usage, Vec::new())
    }

    pub fn shifted(usage: u32, shifted: bool) -> Self {
        Self::new(usage, if shifted { vec![IosSimulatorKeyModifier::Shift] } else { Vec::new() })
    }
}

/// A point normalized in a panel's native digitizer buffer.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DigitizerPoint {
    pub x: f64,
    pub y: f64,
}

pub struct IosSimulatorInputPlan;

impl IosSimulatorInputPlan {
    /// The pause between two keystrokes. Back to back, a React Native field with an input mask (a
    /// controlled TextInput whose JavaScript rewrites the value on every change) lost keys that
    /// arrived while it re-rendered: `fill 12345678909` read "123.456.789-0", then
    /// "124.567.890-9" (a production app); three digits at a time came through whole. At 50 ms the
    /// same field still lost about one key in 55 (2 of 10 CPFs typed into an empty field, the 2nd
    /// and the 7th digit), while one key per command (~1 s apart) lost none in 44; 100 ms is still
    /// faster than a person types.
    pub const INTER_KEY_MILLISECONDS: u64 = 100;

    /// The start and end of the action's contact; both at the origin for one without a contact of
    /// its own (several fingers map each frame's points themselves).
    pub fn resolved_points(
        action: &PhysicalInputAction,
        geometry: &ScreenGeometry,
    ) -> (DigitizerPoint, DigitizerPoint) {
        use PhysicalInputAction as Action;
        let origin = DigitizerPoint { x: 0.0, y: 0.0 };
        let (start, end) = match action {
            Action::Tap { point } | Action::DoubleTap { point } | Action::LongPress { point, .. } => (*point, *point),
            Action::Swipe { from, to, .. } | Action::Drag { from, to, .. } => (*from, *to),
            Action::MultiTouch(_)
            | Action::TypeFocused { .. }
            | Action::PressKey { .. }
            | Action::Home
            | Action::Back { .. }
            | Action::AppSwitcher
            | Action::Shake
            | Action::PressButton { .. } => return (origin, origin),
        };
        (Self::native_digitizer_point(start, geometry), Self::native_digitizer_point(end, geometry))
    }

    /// Digitizer coordinates are normalized in the target panel's native buffer, whatever the
    /// interface orientation; `point` is normalized in the upright viewport.
    pub fn native_digitizer_point(point: NormalizedPoint, geometry: &ScreenGeometry) -> DigitizerPoint {
        Self::digitizer_point(point, geometry.display.as_ref())
    }

    /// The display a live gesture's touch-down maps through. A multi-panel device: the lit panel. A
    /// single-panel device: the live stream geometry (the frame the person is touching), else the
    /// host's witness of the turn. Never `None` on a turned device: the digitizer stays native
    /// (portrait) while the interface turns, so a landscape gesture fed upright points drew
    /// somewhere else (iPad Pro 13-inch) while a finite tap, mapped through the same geometry,
    /// landed.
    pub fn interactive_pointer_display(
        multi_panel_display: Option<ScreenDisplay>,
        live_geometry: Option<&ScreenGeometry>,
        host_witness: Option<&ScreenGeometry>,
    ) -> Option<ScreenDisplay> {
        multi_panel_display.or_else(|| live_geometry.or(host_witness).and_then(|geometry| geometry.display))
    }

    /// The one upright→digitizer conversion for finite and interactive input.
    pub fn digitizer_point(point: NormalizedPoint, display: Option<&ScreenDisplay>) -> DigitizerPoint {
        let (x, y) = display.map_or((point.x, point.y), |display| display.native_normalized(point.x, point.y));
        DigitizerPoint { x, y }
    }

    pub fn resolution(action: &PhysicalInputAction, geometry: &ScreenGeometry) -> Option<InputResolution> {
        use PhysicalInputAction as Action;
        let (point, end_point) = match action {
            Action::Tap { point } | Action::DoubleTap { point } | Action::LongPress { point, .. } => (*point, None),
            Action::Swipe { from, to, .. } | Action::Drag { from, to, .. } => (*from, Some(*to)),
            _ => return None,
        };
        let mut resolution = InputResolution::new(InputResolutionMethod::ExplicitPoint);
        resolution.point = Some(point);
        resolution.end_point = end_point;
        resolution.geometry = Some(*geometry);
        Some(resolution)
    }

    /// A named key with the modifiers held around it, in `InputKeyModifier`'s order.
    pub fn keystroke(key: InputKey, modifiers: &HashSet<InputKeyModifier>) -> IosSimulatorKeystroke {
        IosSimulatorKeystroke::new(
            Self::usage(key),
            InputKeyModifier::ordered(modifiers).into_iter().map(Into::into).collect(),
        )
    }

    pub fn usage(key: InputKey) -> u32 {
        match key {
            InputKey::Return => 0x28,
            InputKey::Escape => 0x29,
            InputKey::DeleteBackward => 0x2A,
            InputKey::Tab => 0x2B,
            InputKey::Space => 0x2C,
            InputKey::ArrowRight => 0x4F,
            InputKey::ArrowLeft => 0x50,
            InputKey::ArrowDown => 0x51,
            InputKey::ArrowUp => 0x52,
        }
    }

    pub fn keyboard_plan(text: &str) -> TrailResult<Vec<IosSimulatorKeystroke>> {
        // Precomposed form: "é" typed as `e` + U+0301 is the same letter, and one dead key.
        let composed: String = text.nfc().collect();
        let mut plan = Vec::new();
        for (offset, character) in composed.graphemes(true).enumerate() {
            // SwiftUI can submit a vertical text field on Return. Option-Return inserts a line break
            // without leaving the field. CRLF is one break.
            if matches!(character, "\n" | "\r" | "\r\n") {
                plan.push(IosSimulatorKeystroke::new(
                    Self::usage(InputKey::Return),
                    vec![IosSimulatorKeyModifier::Option],
                ));
                continue;
            }
            for scalar in character.chars() {
                plan.extend(keystrokes(scalar).ok_or_else(|| Self::untypeable(character, offset))?);
            }
        }
        Ok(plan)
    }

    /// The refusal for text the keyboard has no key for. It names the character and where it is,
    /// and the way that does type it: the caller fixes the request instead of guessing, and the text
    /// is never silently dropped or pasted behind their back.
    pub fn untypeable(character: &str, offset: usize) -> TrailError {
        TrailError::new(
            TrailErrorCode::InputUnsupported,
            format!(
                "The iOS keyboard has no key for \"{character}\" (character {offset}), so nothing was typed. \
                 Send text the US keyboard types (letters, digits, punctuation and accented Latin letters), \
                 or set the value another way (a deep link or the app's own data)."
            ),
        )
        .detail("reason", "untypeable_character")
        .detail("unsupportedCharacter", character)
        .detail("characterOffset", offset.to_string())
    }

    /// Accented Latin letters the way a person types them on a US keyboard: the Option dead key for
    /// the accent, then the base letter (⌥E, E → é). ç has its own key (⌥C).
    pub fn dead_key_strokes(scalar: char) -> Option<Vec<IosSimulatorKeystroke>> {
        use IosSimulatorKeyModifier::{Option as Alt, Shift};
        match scalar {
            'ç' => return Some(vec![IosSimulatorKeystroke::new(0x06, vec![Alt])]),
            'Ç' => return Some(vec![IosSimulatorKeystroke::new(0x06, vec![Alt, Shift])]),
            _ => {}
        }
        let decomposed: Vec<char> = std::iter::once(scalar).nfd().collect();
        let [base, mark] = decomposed[..] else { return None };
        let letter = ascii_keystroke(u8::try_from(base).ok().filter(u8::is_ascii)?)?;
        if !(0x04..=0x1D).contains(&letter.usage) {
            return None;
        }
        let dead_key = match mark {
            '\u{0301}' => 0x08, // acute, ⌥E
            '\u{0300}' => 0x35, // grave, ⌥`
            '\u{0302}' => 0x0C, // circumflex, ⌥I
            '\u{0303}' => 0x11, // tilde, ⌥N
            '\u{0308}' => 0x18, // diaeresis, ⌥U
            _ => return None,
        };
        Some(vec![IosSimulatorKeystroke::new(dead_key, vec![Alt]), letter])
    }

    pub fn unsupported(message: &str) -> TrailError {
        TrailError::new(TrailErrorCode::InputUnsupported, message)
    }

    pub fn unknown_outcome(error: TrailError) -> TrailError {
        if error.code == TrailErrorCode::ActionOutcomeUnknown {
            return error;
        }
        TrailError::new(
            TrailErrorCode::ActionOutcomeUnknown,
            "The HID action began, but its terminal dispatch could not be proven.",
        )
        .detail("cause", error.code.as_str())
    }
}

fn keystrokes(scalar: char) -> Option<Vec<IosSimulatorKeystroke>> {
    if scalar.is_ascii() {
        return ascii_keystroke(scalar as u8).map(|stroke| vec![stroke]);
    }
    IosSimulatorInputPlan::dead_key_strokes(scalar)
}

fn ascii_keystroke(byte: u8) -> Option<IosSimulatorKeystroke> {
    let (usage, shifted) = match byte {
        b'a'..=b'z' => (0x04 + u32::from(byte - b'a'), false),
        b'A'..=b'Z' => (0x04 + u32::from(byte - b'A'), true),
        b'1'..=b'9' => (0x1E + u32::from(byte - b'1'), false),
        b'0' => (0x27, false),
        b'\t' => (0x2B, false),
        b' ' => (0x2C, false),
        b'-' => (0x2D, false),
        b'_' => (0x2D, true),
        b'=' => (0x2E, false),
        b'+' => (0x2E, true),
        b'[' => (0x2F, false),
        b'{' => (0x2F, true),
        b']' => (0x30, false),
        b'}' => (0x30, true),
        b'\\' => (0x31, false),
        b'|' => (0x31, true),
        b';' => (0x33, false),
        b':' => (0x33, true),
        b'\'' => (0x34, false),
        b'"' => (0x34, true),
        b'`' => (0x35, false),
        b'~' => (0x35, true),
        b',' => (0x36, false),
        b'<' => (0x36, true),
        b'.' => (0x37, false),
        b'>' => (0x37, true),
        b'/' => (0x38, false),
        b'?' => (0x38, true),
        b'!' => (0x1E, true),
        b'@' => (0x1F, true),
        b'#' => (0x20, true),
        b'$' => (0x21, true),
        b'%' => (0x22, true),
        b'^' => (0x23, true),
        b'&' => (0x24, true),
        b'*' => (0x25, true),
        b'(' => (0x26, true),
        b')' => (0x27, true),
        _ => return None,
    };
    Some(IosSimulatorKeystroke::shifted(usage, shifted))
}
