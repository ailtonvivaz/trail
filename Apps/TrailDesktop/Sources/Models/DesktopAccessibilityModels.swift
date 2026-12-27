import Foundation
import TrailClient
import TrailMirror

struct DesktopAccessibilityCapability: Hashable, Sendable {
    let tree: DesktopToolOperationAvailability
    let hitTest: DesktopToolOperationAvailability
    let settingsRead: DesktopToolOperationAvailability
    let settingsSet: DesktopToolOperationAvailability
    let settingsRestore: DesktopToolOperationAvailability

    var canCaptureTree: Bool { tree.status != .unavailable }
    var canReadSettings: Bool { settingsRead.status != .unavailable }
    var canSetSettings: Bool { settingsSet.status != .unavailable }
    var canRestoreSettings: Bool { settingsRestore.status != .unavailable }
    var isDegraded: Bool {
        [tree, hitTest, settingsRead, settingsSet, settingsRestore]
            .contains { $0.status == .degraded }
    }
}

struct DesktopAccessibilityObservation: Hashable, Sendable {
    let id: UUID
    let sessionID: String
    let generation: UInt64
    /// When the Desktop received this tree.
    let capturedAt: Date
    let geometry: MirrorScreenGeometry
    let nodes: [DesktopAccessibilityNode]
}

struct DesktopAccessibilityTrait: Identifiable, Hashable, Sendable {
    let bit: Int
    /// `nil` when the measured runtime has no name for the bit.
    let definition: DesktopIOSAccessibilityTraitDefinition?

    var id: Int { bit }
    var name: String? { definition?.name }
    var isUnknown: Bool { definition == nil }
}

/// Losslessly projects the iOS `traitsRaw` mask (UIKit `UIAccessibilityTraits`, as AXPTranslator
/// returns it) onto Apple's trait names.
///
/// Every set bit stays in `items`, in bit order. Bits without a name in the measured runtime stay
/// unknown in `items` and `unknownMask`, so a newer iOS cannot silently acquire a false meaning.
struct DesktopIOSAccessibilityTraits: Hashable, Sendable {
    let rawValue: UInt64
    let setBits: [Int]
    let items: [DesktopAccessibilityTrait]
    let unknownMask: UInt64

    init(rawValue: UInt64) {
        self.rawValue = rawValue

        var setBits: [Int] = []
        var items: [DesktopAccessibilityTrait] = []
        var unknownMask: UInt64 = 0
        for bit in 0..<UInt64.bitWidth {
            let mask = UInt64(1) << bit
            guard rawValue & mask != 0 else { continue }
            let definition = DesktopIOSAccessibilityTraitTable.byBit[bit]
            setBits.append(bit)
            items.append(DesktopAccessibilityTrait(bit: bit, definition: definition))
            if definition == nil {
                unknownMask |= mask
            }
        }
        self.setBits = setBits
        self.items = items
        self.unknownMask = unknownMask
    }

    /// The canonical tree names traits, not bits (the trait table of `rust/crates/trail-tools`): Apple's
    /// names except five settled ones. Maps them back onto bits for this view. A canonical
    /// `heading`/`checkable` can also come from the AX role, so its bit may be shown where the
    /// platform set only the role; `nil` when no name maps to a bit.
    static func rawValue(canonicalNames: [String]) -> UInt64? {
        var mask: UInt64 = 0
        for name in canonicalNames {
            let bit: Int?
            if name.hasPrefix("bit"), let number = Int(name.dropFirst(3)) {
                bit = number
            } else {
                let appleName = canonicalToAppleName[name] ?? name
                bit = DesktopIOSAccessibilityTraitTable.definitions.first { $0.name == appleName }?.bit
            }
            if let bit, (0 ..< UInt64.bitWidth).contains(bit) {
                mask |= UInt64(1) << UInt64(bit)
            }
        }
        return mask == 0 ? nil : mask
    }

    private static let canonicalToAppleName: [String: String] = [
        "heading": "header",
        "checkable": "toggleButton",
        "disabled": "notEnabled",
        "secure": "secureTextField",
        "editing": "isEditing",
    ]

    fileprivate var searchText: String {
        let itemText = items.map { item in
            "\(item.definition?.searchText ?? "unknown") bit \(item.bit) bit:\(item.bit)"
        }
        return ([String(rawValue)] + itemText).joined(separator: " ")
    }
}

struct DesktopAccessibilityNode: Identifiable, Hashable, Sendable {
    let index: Int
    let parentIndex: Int?
    let depth: Int
    /// The name the platform gives the role (`AXButton`, `android.widget.Button`).
    let role: String?
    /// Trail's role, the same vocabulary on iOS and Android.
    let canonicalRole: AccessibilityElementRole
    let subrole: String?
    let label: String?
    let identifier: String?
    let value: String?
    let help: String?
    let placeholder: String?
    let roleDescription: String?
    let frame: CGRect?
    let enabled: Bool?
    let focused: Bool?
    let selected: Bool?
    /// Cross-platform semantics; `nil` = not observed (XCUITest path).
    let heading: Bool?
    let checkable: Bool?
    /// Only present when `checkable == true`.
    let checked: Bool?
    let traitsRaw: UInt64?
    let secure: Bool

    var id: Int { index }
    var iOSTraits: DesktopIOSAccessibilityTraits? {
        traitsRaw.map { DesktopIOSAccessibilityTraits(rawValue: $0) }
    }

    init(
        index: Int,
        parentIndex: Int?,
        depth: Int,
        role: String?,
        canonicalRole: AccessibilityElementRole = .other,
        subrole: String?,
        label: String?,
        identifier: String?,
        value: String?,
        help: String?,
        placeholder: String?,
        roleDescription: String?,
        frame: CGRect?,
        enabled: Bool?,
        focused: Bool?,
        selected: Bool?,
        heading: Bool? = nil,
        checkable: Bool? = nil,
        checked: Bool? = nil,
        traitsRaw: UInt64? = nil,
        secure: Bool
    ) {
        self.index = index
        self.parentIndex = parentIndex
        self.depth = depth
        self.role = role
        self.canonicalRole = canonicalRole
        self.subrole = subrole
        self.label = label
        self.identifier = identifier
        self.value = secure ? nil : value
        self.help = help
        self.placeholder = placeholder
        self.roleDescription = roleDescription
        self.frame = frame
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.heading = heading
        self.checkable = checkable
        self.checked = checkable == true ? checked : nil
        self.traitsRaw = traitsRaw
        self.secure = secure
    }

    func matches(query: String) -> Bool {
        let terms = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \Character.isWhitespace)
            .map(String.init)
        guard !terms.isEmpty else { return true }
        let searchable = [
            label,
            identifier,
            role,
            subrole,
            value,
            help,
            placeholder,
            roleDescription,
            iOSTraits?.searchText,
            semanticSearchText,
        ]
            .compactMap { $0 }
            .joined(separator: " ")
        return terms.allSatisfy { searchable.localizedCaseInsensitiveContains($0) }
    }

    /// Positive observations only, so "heading" or "checked" finds what the platform reported.
    private var semanticSearchText: String? {
        var words: [String] = []
        if heading == true { words.append("heading") }
        if checkable == true { words.append("checkable") }
        if let checked { words.append(checked ? "checked" : "unchecked") }
        return words.isEmpty ? nil : words.joined(separator: " ")
    }
}

enum DesktopAccessibilitySettingKey: String, CaseIterable, Identifiable, Hashable, Sendable {
    case appearance
    case textSize = "text-size"
    case displaySize = "display-size"
    case boldText = "bold-text"
    case increaseContrast = "increase-contrast"
    case reduceMotion = "reduce-motion"
    case reduceTransparency = "reduce-transparency"
    case buttonShapes = "button-shapes"
    case invertColors = "invert-colors"
    case colorFilter = "color-filter"

    var id: Self { self }

    var localizedTitle: LocalizedStringResource {
        switch self {
        case .appearance: "accessibility.setting.appearance"
        case .textSize: "accessibility.setting.text_size"
        case .displaySize: "accessibility.setting.display_size"
        case .boldText: "accessibility.setting.bold_text"
        case .increaseContrast: "accessibility.setting.increase_contrast"
        case .reduceMotion: "accessibility.setting.reduce_motion"
        case .reduceTransparency: "accessibility.setting.reduce_transparency"
        case .buttonShapes: "accessibility.setting.button_shapes"
        case .invertColors: "accessibility.setting.invert_colors"
        case .colorFilter: "accessibility.setting.color_filter"
        }
    }
}

enum DesktopAccessibilitySettingKind: Hashable, Sendable {
    case toggle
    case choice
}

struct DesktopAccessibilitySettingDescriptor: Hashable, Sendable {
    let key: DesktopAccessibilitySettingKey
    let kind: DesktopAccessibilitySettingKind
    let acceptedValues: [String]
    let note: String?

    init(
        key: DesktopAccessibilitySettingKey,
        kind: DesktopAccessibilitySettingKind,
        acceptedValues: [String],
        note: String? = nil
    ) {
        self.key = key
        self.kind = kind
        self.acceptedValues = acceptedValues
        self.note = note
    }
}

struct DesktopAccessibilitySettingState: Identifiable, Hashable, Sendable {
    let key: DesktopAccessibilitySettingKey
    let value: String?
    let supported: Bool
    let reasonCode: String?

    var id: DesktopAccessibilitySettingKey { key }
}

struct DesktopAccessibilitySettings: Hashable, Sendable {
    let sessionID: String
    let generation: UInt64
    let catalog: [DesktopAccessibilitySettingDescriptor]
    let settings: [DesktopAccessibilitySettingState]

    func descriptor(for key: DesktopAccessibilitySettingKey) -> DesktopAccessibilitySettingDescriptor? {
        catalog.first { $0.key == key }
    }

    func state(for key: DesktopAccessibilitySettingKey) -> DesktopAccessibilitySettingState? {
        settings.first { $0.key == key }
    }

    func replacing(_ state: DesktopAccessibilitySettingState) -> Self {
        Self(
            sessionID: sessionID,
            generation: generation,
            catalog: catalog,
            settings: settings.map { $0.key == state.key ? state : $0 }
        )
    }
}

struct DesktopAccessibilitySettingMutation: Hashable, Sendable {
    let previous: DesktopAccessibilitySettingState
    let current: DesktopAccessibilitySettingState
}

enum AccessibilityElementsPresentationState: Hashable, Sendable {
    case idle
    case loading
    case live
    case refreshing
    case empty
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum AccessibilitySettingsPresentationState: Hashable, Sendable {
    case idle
    case loading
    case ready
    case unavailable(PresentationError)
    case failed(PresentationError)
}

enum AccessibilityRefreshTier: String, Hashable, Sendable, CaseIterable {
    case fast
    case responsive
    case slow
    case manual

    var targetPeriod: Duration? {
        switch self {
        case .fast: .milliseconds(250)
        case .responsive: .milliseconds(500)
        case .slow: .seconds(1)
        case .manual: nil
        }
    }
}

struct AccessibilityRefreshPolicy: Hashable, Sendable {
    private(set) var recentDurations: [Double] = []
    private(set) var consecutiveFailures = 0
    let sampleLimit: Int

    init(sampleLimit: Int = 8) {
        self.sampleLimit = max(1, sampleLimit)
    }

    mutating func record(durationMilliseconds: Double) -> AccessibilityRefreshTier {
        consecutiveFailures = 0
        recentDurations.append(max(0, durationMilliseconds))
        if recentDurations.count > sampleLimit {
            recentDurations.removeFirst(recentDurations.count - sampleLimit)
        }
        return tier
    }

    mutating func recordFailure() -> AccessibilityRefreshTier {
        consecutiveFailures += 1
        return tier
    }

    var tier: AccessibilityRefreshTier {
        if consecutiveFailures >= 3 { return .manual }
        guard !recentDurations.isEmpty else { return .responsive }
        let ordered = recentDurations.sorted()
        let index = min(ordered.count - 1, Int(ceil(Double(ordered.count) * 0.95)) - 1)
        switch ordered[index] {
        case ...200: return .fast
        case ...500: return .responsive
        case ...1_500: return .slow
        default:
            // A single slow read (the cold first one, a busy host; the Duo reads ~1s) must not
            // stop the live tree for good: pause only when reads are slow as a rule.
            let median = ordered[ordered.count / 2]
            return ordered.count >= 3 && median > 1_500 ? .manual : .slow
        }
    }
}
