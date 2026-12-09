import TrailRuntime

/// The one table of verbs: the parser, the writer and the JSON Schema all read it.
public enum ScenarioVerb: String, Sendable, Hashable, CaseIterable, Codable {
    case launch
    case terminate
    case clearData
    case openUrl
    case tap
    case doubleTap
    case longPress
    case fill
    case type
    case clear
    case pressKey
    case back
    case home
    case swipe
    case scroll
    case waitFor
    case assertVisible
    case assertNotVisible
    case assertText

    /// What a plain string after the verb means (`tap: Salvar`, `pressKey: return`).
    public enum ShortForm: Sendable, Hashable {
        /// `value` of the selector.
        case query
        case text
        case url
        case app
        case key
        /// Scroll one page in that direction.
        case direction
    }

    /// The selector keys, in the writer's order. `accessibilityIdentifier` is read as `id`.
    public static let selectorKeys = ["value", "label", "id", "role", "index"]
    static let selectorAliases = ["accessibilityIdentifier": "id"]

    /// Keys every step may carry besides its verb.
    public static let stepModifierKeys = ["id", "title", "timeout"]

    public var shortForm: ShortForm? {
        switch self {
        case .launch, .terminate, .clearData: .app
        case .openUrl: .url
        case .tap, .doubleTap, .longPress, .clear, .waitFor, .assertVisible, .assertNotVisible: .query
        case .type: .text
        case .pressKey: .key
        case .scroll: .direction
        case .fill, .assertText, .swipe, .back, .home: nil
        }
    }

    /// The verb may stand alone (`- back`, `- launch`).
    public var takesNoArguments: Bool {
        switch self {
        case .launch, .terminate, .clearData, .back, .home, .scroll: true
        default: false
        }
    }

    /// Whether the verb's mapping holds selector keys.
    public var usesSelector: Bool {
        switch self {
        case .tap, .doubleTap, .longPress, .fill, .type, .clear, .scroll, .waitFor, .assertVisible,
             .assertNotVisible, .assertText:
            true
        default:
            false
        }
    }

    /// Whether the selector is required when the verb is written as a mapping.
    public var requiresSelector: Bool {
        usesSelector && self != .type && self != .scroll
    }

    /// Keys of the verb's mapping other than the selector, in the writer's order.
    public var fieldKeys: [String] {
        switch self {
        case .launch: ["app", "clearState", "relaunch"]
        case .terminate, .clearData: ["app"]
        case .openUrl: ["url"]
        case .tap, .doubleTap, .clear, .assertVisible, .assertNotVisible: []
        case .longPress: ["duration"]
        case .fill, .type, .assertText: ["text"]
        case .pressKey: ["key"]
        case .back, .home: []
        case .swipe: ["from", "to", "duration"]
        case .scroll: ["until", "text", "direction", "within", "maxSwipes"]
        case .waitFor: ["until", "text"]
        }
    }

    public var allowedKeys: [String] {
        (usesSelector ? Self.selectorKeys + Array(Self.selectorAliases.keys) : []) + fieldKeys
    }

    /// Fields that must be present in the mapping form.
    public var requiredFieldKeys: [String] {
        switch self {
        case .openUrl: ["url"]
        case .fill, .type, .assertText: ["text"]
        case .pressKey: ["key"]
        case .swipe: ["from", "to"]
        default: []
        }
    }

    /// Acts on an element of the app: waits for it to be actionable first.
    var isElementAction: Bool {
        switch self {
        case .tap, .doubleTap, .longPress, .fill, .clear: true
        default: false
        }
    }
}
