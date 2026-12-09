import Foundation

/// One named bit of the iOS `traitsRaw` mask.
///
/// `traitsRaw` is the UIKit `UIAccessibilityTraits` mask exactly as AXPTranslator returns it, so a
/// bit carries the name Apple gives the matching `UIAccessibilityTrait…` symbol. The name is
/// platform data, shown as is and never translated.
struct DesktopIOSAccessibilityTraitDefinition: Hashable, Sendable {
    /// Whether the symbol is in the iOS SDK (`UIKit.tbd`) or only in the runtime.
    enum Availability: Hashable, Sendable {
        case sdk
        case privateRuntime
    }

    let bit: Int
    /// Apple's symbol name without the `UIAccessibilityTrait` prefix, first letter lowered.
    let name: String
    let availability: Availability
    /// `false` when the bit says nothing about the element: it is shown, never interpreted.
    let isSignal: Bool
    /// Other Apple names for the same bit (bit 53 is both `Toggle` and `ToggleButton`).
    let aliases: [String]
    /// Search-only words that are not Apple names (`disabled` finds `notEnabled`).
    let searchSynonyms: [String]
    let systemImage: String

    init(
        _ bit: Int,
        _ name: String,
        _ availability: Availability,
        systemImage: String,
        aliases: [String] = [],
        searchSynonyms: [String] = [],
        isSignal: Bool = true
    ) {
        self.bit = bit
        self.name = name
        self.availability = availability
        self.isSignal = isSignal
        self.aliases = aliases
        self.searchSynonyms = searchSynonyms
        self.systemImage = systemImage
    }

    /// `staticText` → `static text`, so both spellings find the trait.
    var searchText: String {
        (([name] + aliases).flatMap { [$0, Self.spaced($0)] } + searchSynonyms)
            .joined(separator: " ")
    }

    private static func spaced(_ camelCase: String) -> String {
        var words = ""
        for character in camelCase {
            if character.isUppercase, !words.isEmpty { words.append(" ") }
            words.append(Character(character.lowercased()))
        }
        return words
    }
}

/// Every `UIAccessibilityTrait…` bit with a name in the iOS runtime.
///
/// Measured inside the app process on iOS 26.2 and again on iOS 27.2, with identical names and
/// values: private trait
/// symbols are 0 until accessibility loads in the process, so they cannot be read from outside.
/// A bit missing here has no name in those runtimes and stays unknown; never invent one.
/// Re-measure on a new iOS major before trusting this table there.
enum DesktopIOSAccessibilityTraitTable {
    static let definitions: [DesktopIOSAccessibilityTraitDefinition] = [
        .init(0, "button", .sdk, systemImage: "cursorarrow.click"),
        .init(1, "link", .sdk, systemImage: "link"),
        .init(2, "image", .sdk, systemImage: "photo"),
        .init(3, "selected", .sdk, systemImage: "checkmark.circle"),
        .init(4, "playsSound", .sdk, systemImage: "speaker.wave.2"),
        .init(5, "keyboardKey", .sdk, systemImage: "keyboard"),
        .init(6, "staticText", .sdk, systemImage: "textformat"),
        .init(7, "summaryElement", .sdk, systemImage: "text.alignleft"),
        .init(8, "notEnabled", .sdk, systemImage: "nosign", searchSynonyms: ["disabled"]),
        .init(9, "updatesFrequently", .sdk, systemImage: "arrow.clockwise"),
        .init(10, "searchField", .sdk, systemImage: "magnifyingglass"),
        .init(11, "startsMediaSession", .sdk, systemImage: "play.circle"),
        .init(12, "adjustable", .sdk, systemImage: "slider.horizontal.3"),
        .init(13, "allowsDirectInteraction", .sdk, systemImage: "hand.draw"),
        .init(14, "causesPageTurn", .sdk, systemImage: "book.pages"),
        .init(15, "tabBar", .sdk, systemImage: "rectangle.bottomthird.inset.filled"),
        .init(16, "header", .sdk, systemImage: "textformat.size"),
        .init(17, "webContent", .privateRuntime, systemImage: "globe"),
        .init(18, "textEntry", .privateRuntime, systemImage: "character.cursor.ibeam"),
        .init(19, "pickerElement", .privateRuntime, systemImage: "filemenu.and.selection"),
        .init(20, "radioButton", .privateRuntime, systemImage: "smallcircle.filled.circle"),
        .init(21, "isEditing", .privateRuntime, systemImage: "pencil"),
        .init(22, "launchIcon", .privateRuntime, systemImage: "app"),
        .init(23, "statusBarElement", .privateRuntime, systemImage: "menubar.rectangle"),
        .init(24, "secureTextField", .privateRuntime, systemImage: "lock"),
        .init(25, "inactive", .privateRuntime, systemImage: "moon.zzz"),
        .init(27, "backButton", .privateRuntime, systemImage: "chevron.backward"),
        .init(28, "tabButton", .privateRuntime, systemImage: "rectangle.split.3x1"),
        .init(30, "deleteKey", .privateRuntime, systemImage: "delete.left"),
        .init(31, "selectionDismissesItem", .privateRuntime, systemImage: "xmark.circle"),
        .init(32, "visited", .privateRuntime, systemImage: "clock.arrow.circlepath"),
        // Reported on every SwiftUI element measured, so it carries no information about one.
        .init(33, "scrollable", .privateRuntime, systemImage: "scroll", isSignal: false),
        .init(34, "spacer", .privateRuntime, systemImage: "arrow.left.and.right"),
        .init(35, "tableIndex", .privateRuntime, systemImage: "list.number"),
        .init(36, "map", .privateRuntime, systemImage: "map"),
        .init(37, "textOperationsAvailable", .privateRuntime, systemImage: "doc.on.clipboard"),
        .init(38, "draggable", .privateRuntime, systemImage: "hand.point.up.left"),
        .init(39, "gesturePracticeRegion", .privateRuntime, systemImage: "hand.tap"),
        .init(40, "popupButton", .privateRuntime, systemImage: "chevron.up.chevron.down"),
        .init(41, "allowsNativeSliding", .privateRuntime, systemImage: "slider.horizontal.below.rectangle"),
        .init(45, "touchContainer", .privateRuntime, systemImage: "hand.raised"),
        .init(46, "supportsZoom", .sdk, systemImage: "plus.magnifyingglass"),
        .init(48, "bookContent", .privateRuntime, systemImage: "book"),
        .init(50, "folderIcon", .privateRuntime, systemImage: "folder"),
        .init(52, "menuItem", .privateRuntime, systemImage: "filemenu.and.cursorarrow"),
        // `ToggleButton` is the SDK name; the runtime also exports `Toggle` with the same value.
        .init(53, "toggleButton", .sdk, systemImage: "switch.2", aliases: ["toggle"]),
        .init(56, "alert", .privateRuntime, systemImage: "exclamationmark.bubble"),
        .init(58, "allowsLayoutChangeInStatusBar", .privateRuntime, systemImage: "menubar.arrow.up.rectangle"),
    ]

    static let byBit: [Int: DesktopIOSAccessibilityTraitDefinition] = Dictionary(
        uniqueKeysWithValues: definitions.map { ($0.bit, $0) }
    )

    static let unknownSystemImage = "questionmark.circle"
}
