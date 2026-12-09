/// The one trait vocabulary of the canonical accessibility tree.
///
/// A trait is any yes/no fact about an element, what it is (`heading`, `checkable`, `secure`) and
/// what state it is in (`selected`, `checked`, `disabled`, `focused`). An element lists only the
/// traits that are true; the document's `observedTraits` says which ones the source could see, so
/// a trait missing from an element is `false` when observed and unknown when not (U8 decision A).
///
/// Names follow Apple's `UIAccessibilityTrait…` symbols, the most complete taxonomy and the one
/// VoiceOver speaks, with the five names U8 and this contract settled instead: `heading` (header),
/// `checkable` (toggleButton), `disabled` (notEnabled), `secure` (secureTextField) and `editing`
/// (isEditing). Android booleans map onto the same names. Names are platform data: never
/// translated.
public enum AccessibilityTraitVocabulary {
    /// Traits read from the node's own booleans, on both platforms, in output order.
    public static let observedFlags: [String] = [
        "heading", "checkable", "checked", "selected", "disabled", "focused", "secure",
    ]

    /// Name of an iOS trait bit without a name in the measured runtimes. Only `detail=full` shows it.
    public static func unknownBitName(_ bit: Int) -> String { "bit\(bit)" }
}

/// One named bit of the iOS `UIAccessibilityTraits` mask, as AXPTranslator returns it.
public struct IOSAccessibilityTraitBit: Hashable, Sendable {
    public let bit: Int
    /// Canonical trait name (see `AccessibilityTraitVocabulary`).
    public let name: String
    /// `false` when the bit says nothing about the element (bit 33 is on every SwiftUI element):
    /// only `detail=full` lists it.
    public let isSignal: Bool

    init(_ bit: Int, _ name: String, isSignal: Bool = true) {
        self.bit = bit
        self.name = name
        self.isSignal = isSignal
    }
}

/// Every `UIAccessibilityTrait…` bit with a name in the iOS runtime, under its canonical name.
///
/// Bits and names are the table measured inside the app process on iOS 26.2 and iOS 27.2; the Desktop table carries the same bits with its own UI metadata. A bit missing here stays unknown: never invent a name.
public enum IOSAccessibilityTraitTable {
    public static let bits: [IOSAccessibilityTraitBit] = [
        .init(0, "button"),
        .init(1, "link"),
        .init(2, "image"),
        .init(3, "selected"),
        .init(4, "playsSound"),
        .init(5, "keyboardKey"),
        .init(6, "staticText"),
        .init(7, "summaryElement"),
        .init(8, "disabled"),
        .init(9, "updatesFrequently"),
        .init(10, "searchField"),
        .init(11, "startsMediaSession"),
        .init(12, "adjustable"),
        .init(13, "allowsDirectInteraction"),
        .init(14, "causesPageTurn"),
        .init(15, "tabBar"),
        .init(16, "heading"),
        .init(17, "webContent"),
        .init(18, "textEntry"),
        .init(19, "pickerElement"),
        .init(20, "radioButton"),
        .init(21, "editing"),
        .init(22, "launchIcon"),
        .init(23, "statusBarElement"),
        .init(24, "secure"),
        .init(25, "inactive"),
        .init(27, "backButton"),
        .init(28, "tabButton"),
        .init(30, "deleteKey"),
        .init(31, "selectionDismissesItem"),
        .init(32, "visited"),
        .init(33, "scrollable", isSignal: false),
        .init(34, "spacer"),
        .init(35, "tableIndex"),
        .init(36, "map"),
        .init(37, "textOperationsAvailable"),
        .init(38, "draggable"),
        .init(39, "gesturePracticeRegion"),
        .init(40, "popupButton"),
        .init(41, "allowsNativeSliding"),
        .init(45, "touchContainer"),
        .init(46, "supportsZoom"),
        .init(48, "bookContent"),
        .init(50, "folderIcon"),
        .init(52, "menuItem"),
        .init(53, "checkable"),
        .init(56, "alert"),
        .init(58, "allowsLayoutChangeInStatusBar"),
    ]

    public static let byBit: [Int: IOSAccessibilityTraitBit] = Dictionary(
        uniqueKeysWithValues: bits.map { ($0.bit, $0) }
    )

    /// Trait names of a mask, in bit order. Unknown and non-signal bits only with `includeAll`.
    public static func names(of mask: UInt64, includeAll: Bool) -> [String] {
        var names: [String] = []
        for bit in 0 ..< UInt64.bitWidth where mask & (UInt64(1) << UInt64(bit)) != 0 {
            if let known = byBit[bit] {
                if known.isSignal || includeAll { names.append(known.name) }
            } else if includeAll {
                names.append(AccessibilityTraitVocabulary.unknownBitName(bit))
            }
        }
        return names
    }
}
