import TrailTools

/// VoiceOver keyboard commands sent through the Universal Control virtual keyboard of a physical iPhone/iPad.
///
/// This is the only host input VoiceOver reads on iOS 26, and it is also used on iOS 27. Usages are HID keyboard
/// page 0x07. A chord lists the modifiers first and the key last; the sender presses them in order and releases
/// them in reverse. Key combinations follow Apple's
/// "Control VoiceOver with Magic Keyboard".
enum IOSDeviceVoiceOverKeys {
    static let control: UInt16 = 0xE0
    static let shift: UInt16 = 0xE1
    static let option: UInt16 = 0xE2
    static let command: UInt16 = 0xE3

    /// The VoiceOver modifier (VO): Control + Option.
    static let voiceOver: [UInt16] = [control, option]

    private static let rightArrow: UInt16 = 0x4F
    private static let leftArrow: UInt16 = 0x50
    private static let downArrow: UInt16 = 0x51
    private static let upArrow: UInt16 = 0x52
    private static let home: UInt16 = 0x4A
    private static let end: UInt16 = 0x4D
    private static let space: UInt16 = 0x2C
    private static let escape: UInt16 = 0x29
    private static let hyphen: UInt16 = 0x2D
    private static let m: UInt16 = 0x10

    /// The key chord (modifiers first, key last) that performs `command` through the keyboard.
    ///
    /// - First and last are VO+Home and VO+End: Ctrl+arrows depend on Quick Nav and failed on iPhone.
    /// - Scroll uses Quick Nav's Option+arrow: up and down are proven on iPad iOS 26; left and right are not yet
    ///   proven on hardware.
    /// - Never VO+Page Up: it opens Notification Center.
    /// - Magic tap is VO+Hyphen (`MagicTap` KeyChord "-" in the VoiceOverServices DefaultCommandProfile.plist),
    ///   proven on iOS 26 and 27.
    static func chord(for command: ScreenReaderCommand) -> [UInt16] {
        switch command {
        case .next: voiceOver + [rightArrow]
        case .previous: voiceOver + [leftArrow]
        case .first: voiceOver + [home]
        case .last: voiceOver + [end]
        case .activate: voiceOver + [space]
        case .longPress: voiceOver + [shift, m]
        case .rotorNext: voiceOver + [self.command, rightArrow]
        case .rotorPrevious: voiceOver + [self.command, leftArrow]
        case .rotorDown: voiceOver + [self.command, downArrow]
        case .rotorUp: voiceOver + [self.command, upArrow]
        case .escape: [escape]
        case .magicTap: voiceOver + [hyphen]
        case .scrollUp: [option, upArrow]
        case .scrollDown: [option, downArrow]
        case .scrollLeft: [option, leftArrow]
        case .scrollRight: [option, rightArrow]
        }
    }
}
