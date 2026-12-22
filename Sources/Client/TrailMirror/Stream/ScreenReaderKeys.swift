import SwiftUI
import TrailClient

/// What a screen reader shortcut runs.
public enum ScreenReaderShortcut: Hashable, Sendable, CaseIterable {
    /// Turns the reader on or off.
    case toggle
    case next, previous, first, last
    case activate, longPress, magicTap, escape
    case rotorPrevious, rotorNext, rotorUp, rotorDown
    case speakItem, captionPanel, increaseSpeechRate, decreaseSpeechRate
    case home, shortcutList

    /// The reader's command, when the shortcut is one; the others act on the reader's settings, the
    /// device or the app.
    public var command: ScreenReaderCommand? {
        switch self {
        case .next: .next
        case .previous: .previous
        case .first: .first
        case .last: .last
        case .activate: .activate
        case .longPress: .longPress
        case .magicTap: .magicTap
        case .escape: .escape
        case .rotorPrevious: .rotorPrevious
        case .rotorNext: .rotorNext
        case .rotorUp: .rotorUp
        case .rotorDown: .rotorDown
        case .toggle, .speakItem, .captionPanel, .increaseSpeechRate, .decreaseSpeechRate, .home, .shortcutList: nil
        }
    }

    /// The shortcut a pressed key stands for; `character` is the key's own, without its modifiers.
    public init?(character: Character, modifiers: EventModifiers) {
        let modifiers = modifiers.intersection([.command, .control, .option, .shift])
        guard let match = Self.allCases.first(where: {
            $0.keys.key.character == character && $0.keys.modifiers == modifiers
        }) else { return nil }
        self = match
    }

    /// The keys of VoiceOver on an iPhone with a keyboard; those of VoiceOver on the Mac where the
    /// iPhone has none. VO is Control-Option.
    public var keys: KeyboardShortcut {
        let vo: EventModifiers = [.control, .option]
        return switch self {
        // Command-F5, the Mac's own, never reaches an app: the system turns the Mac's VoiceOver on.
        case .toggle: KeyboardShortcut(Self.functionKey(5), modifiers: vo)
        case .next: KeyboardShortcut(.rightArrow, modifiers: vo)
        case .previous: KeyboardShortcut(.leftArrow, modifiers: vo)
        case .first: KeyboardShortcut(.home, modifiers: vo)
        case .last: KeyboardShortcut(.end, modifiers: vo)
        case .activate: KeyboardShortcut(.space, modifiers: vo)
        case .longPress: KeyboardShortcut("m", modifiers: vo.union(.shift))
        case .magicTap: KeyboardShortcut("-", modifiers: vo)
        case .escape: KeyboardShortcut(.upArrow, modifiers: vo.union(.shift))
        case .rotorPrevious: KeyboardShortcut(.leftArrow, modifiers: vo.union(.command))
        case .rotorNext: KeyboardShortcut(.rightArrow, modifiers: vo.union(.command))
        case .rotorUp: KeyboardShortcut(.upArrow, modifiers: vo.union(.command))
        case .rotorDown: KeyboardShortcut(.downArrow, modifiers: vo.union(.command))
        case .speakItem: KeyboardShortcut(Self.functionKey(3), modifiers: vo)
        case .captionPanel: KeyboardShortcut(Self.functionKey(10), modifiers: vo.union(.command))
        case .increaseSpeechRate: KeyboardShortcut(.upArrow, modifiers: vo.union([.command, .shift]))
        case .decreaseSpeechRate: KeyboardShortcut(.downArrow, modifiers: vo.union([.command, .shift]))
        case .home: KeyboardShortcut("h", modifiers: vo)
        case .shortcutList: KeyboardShortcut("k", modifiers: vo)
        }
    }

    /// AppKit's function key scalars: F1 is U+F704.
    private static func functionKey(_ number: UInt32) -> KeyEquivalent {
        KeyEquivalent(Character(Unicode.Scalar(0xF703 + number)!))
    }
}

/// An arrow key, for Quick Nav.
public enum ScreenReaderArrow: Hashable, Sendable {
    case up, down, left, right

    public init?(_ key: KeyEquivalent) {
        switch key {
        case .upArrow: self = .up
        case .downArrow: self = .down
        case .leftArrow: self = .left
        case .rightArrow: self = .right
        default: return nil
        }
    }
}

/// Quick Nav: arrows alone drive the reader. Two arrows pressed together are one chord, so a single
/// arrow acts when it is released, once it is known that no other joined it.
public struct ScreenReaderQuickNav: Sendable {
    public enum Outcome: Equatable, Sendable {
        /// Not Quick Nav's: the key goes where it would without it.
        case passThrough
        /// Taken, with nothing to run (yet).
        case taken
        case toggle
        case run(ScreenReaderCommand)
    }

    private var held: Set<ScreenReaderArrow> = []
    /// Arrows pressed whose release means nothing: a chord's, a scroll's, or one the device already got.
    private var spent: Set<ScreenReaderArrow> = []

    public init() {}

    /// Forgets the held keys: the window lost the keyboard and their releases will not arrive.
    public mutating func reset() {
        held.removeAll()
        spent.removeAll()
    }

    public mutating func pressed(
        _ arrow: ScreenReaderArrow,
        modifiers: EventModifiers,
        isOn: Bool
    ) -> Outcome {
        let modifiers = modifiers.intersection([.command, .control, .option, .shift])
        guard modifiers.isEmpty || (isOn && modifiers == .option) else { return .passThrough }
        // The key repeats while held: one press runs one command.
        guard !held.contains(arrow) else { return isOn ? .taken : .passThrough }
        held.insert(arrow)

        if modifiers == .option {
            spent.insert(arrow)
            return .run(Self.scroll(arrow))
        }
        if held == [.left, .right] {
            spent = held
            return .toggle
        }
        guard isOn else {
            spent.insert(arrow)
            return .passThrough
        }
        guard held.count > 1 else { return .taken }
        spent.formUnion(held)
        return Self.chord(held).map(Outcome.run) ?? .taken
    }

    public mutating func released(_ arrow: ScreenReaderArrow, isOn: Bool) -> Outcome {
        guard held.remove(arrow) != nil else { return .passThrough }
        guard spent.remove(arrow) == nil else { return isOn ? .taken : .passThrough }
        return isOn ? .run(Self.single(arrow)) : .passThrough
    }

    private static func single(_ arrow: ScreenReaderArrow) -> ScreenReaderCommand {
        switch arrow {
        case .right: .next
        case .left: .previous
        case .up: .rotorUp
        case .down: .rotorDown
        }
    }

    private static func chord(_ arrows: Set<ScreenReaderArrow>) -> ScreenReaderCommand? {
        switch arrows {
        case [.up, .right]: .rotorNext
        case [.up, .left]: .rotorPrevious
        case [.up, .down]: .activate
        default: nil
        }
    }

    private static func scroll(_ arrow: ScreenReaderArrow) -> ScreenReaderCommand {
        switch arrow {
        case .up: .scrollUp
        case .down: .scrollDown
        case .left: .scrollLeft
        case .right: .scrollRight
        }
    }
}
