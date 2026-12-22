//! VoiceOver keyboard commands sent through the Universal Control virtual keyboard of a physical
//! iPhone or iPad.
//!
//! This is the only host input VoiceOver reads on iOS 26, and it is also used on iOS 27. Usages are
//! HID keyboard page 0x07. A chord lists the modifiers first and the key last; the sender presses
//! them in order and releases them in reverse. Key combinations follow Apple's "Control VoiceOver
//! with Magic Keyboard".

use trail_tools::ScreenReaderCommand;

pub(crate) struct IosDeviceVoiceOverKeys;

impl IosDeviceVoiceOverKeys {
    pub const CONTROL: u16 = 0xE0;
    pub const SHIFT: u16 = 0xE1;
    pub const OPTION: u16 = 0xE2;
    pub const COMMAND: u16 = 0xE3;

    /// The VoiceOver modifier (VO): Control + Option.
    pub const VOICE_OVER: [u16; 2] = [Self::CONTROL, Self::OPTION];

    const RIGHT_ARROW: u16 = 0x4F;
    const LEFT_ARROW: u16 = 0x50;
    const DOWN_ARROW: u16 = 0x51;
    const UP_ARROW: u16 = 0x52;
    const HOME: u16 = 0x4A;
    const END: u16 = 0x4D;
    const SPACE: u16 = 0x2C;
    const ESCAPE: u16 = 0x29;
    const HYPHEN: u16 = 0x2D;
    const M: u16 = 0x10;

    /// The key chord (modifiers first, key last) that performs `command` through the keyboard.
    ///
    /// - First and last are VO+Home and VO+End: Ctrl+arrows depend on Quick Nav and failed on
    ///   iPhone.
    /// - Scroll uses Quick Nav's Option+arrow: up and down are proven on iPad iOS 26; left and right
    ///   are not yet proven on hardware.
    /// - Never VO+Page Up: it opens Notification Center.
    /// - Magic tap is VO+Hyphen (`MagicTap` KeyChord "-" in the VoiceOverServices
    ///   DefaultCommandProfile.plist), proven on iOS 26 and 27.
    pub fn chord(command: ScreenReaderCommand) -> Vec<u16> {
        use ScreenReaderCommand as Command;
        let voice_over = |keys: &[u16]| [Self::VOICE_OVER.as_slice(), keys].concat();
        match command {
            Command::Next => voice_over(&[Self::RIGHT_ARROW]),
            Command::Previous => voice_over(&[Self::LEFT_ARROW]),
            Command::First => voice_over(&[Self::HOME]),
            Command::Last => voice_over(&[Self::END]),
            Command::Activate => voice_over(&[Self::SPACE]),
            Command::LongPress => voice_over(&[Self::SHIFT, Self::M]),
            Command::RotorNext => voice_over(&[Self::COMMAND, Self::RIGHT_ARROW]),
            Command::RotorPrevious => voice_over(&[Self::COMMAND, Self::LEFT_ARROW]),
            Command::RotorDown => voice_over(&[Self::COMMAND, Self::DOWN_ARROW]),
            Command::RotorUp => voice_over(&[Self::COMMAND, Self::UP_ARROW]),
            Command::Escape => vec![Self::ESCAPE],
            Command::MagicTap => voice_over(&[Self::HYPHEN]),
            Command::ScrollUp => vec![Self::OPTION, Self::UP_ARROW],
            Command::ScrollDown => vec![Self::OPTION, Self::DOWN_ARROW],
            Command::ScrollLeft => vec![Self::OPTION, Self::LEFT_ARROW],
            Command::ScrollRight => vec![Self::OPTION, Self::RIGHT_ARROW],
        }
    }
}
