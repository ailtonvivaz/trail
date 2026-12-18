import Foundation

/// What a field holds after a `type` or a `fill` (a clear included), echoed in the receipt.
///
/// Read from the snapshot the action's completion already took after the settle — never an
/// extra round trip — so it exists only when that completion read Perception. A secure field is
/// recognized but never echoed. Trail reports the value and never compares it with the text it
/// was given: an input mask (CPF, phone, date) may format that text, so judging it is the caller's.
public struct TypedFieldReading: Sendable, Hashable {
    /// The field's content, with a showing placeholder reported as empty. Absent for a secure
    /// field. Cut to `maximumCharacters` with a final `…` when longer (`clipped`).
    public let value: String?
    public let secure: Bool
    public let clipped: Bool

    /// Longest echo, in characters.
    public static let maximumCharacters = 512

    init(element: PerceptionElement) {
        guard element.role != .secureTextField else {
            value = nil
            secure = true
            clipped = false
            return
        }
        // An empty field reports no value on some surfaces and its placeholder on others.
        let placeholder = element.placeholder.flatMap { $0.isEmpty ? nil : $0 }
        let raw = placeholder != nil && element.value == placeholder ? "" : element.value ?? ""
        let shown = AgentTextClip.clip(raw, limit: Self.maximumCharacters)
        value = shown.text
        secure = false
        clipped = shown.clipped
    }

    public init(value: String?, secure: Bool, clipped: Bool = false) {
        self.value = secure ? nil : value
        self.secure = secure
        self.clipped = secure ? false : clipped
    }

    /// Echo only the resolved editor from the completion's own post-action observation.
    static func read(
        field: DirectedTextField,
        synchronization: SynchronizationResult?
    ) -> TypedFieldReading? {
        guard let synchronization,
              synchronization.observationCount > 0,
              let snapshot = synchronization.terminalSnapshot,
              let element = field.locate(in: snapshot)
        else { return nil }
        return TypedFieldReading(element: element)
    }
}

extension PerceptionRole {
    /// A role that takes typed text.
    var isTextEntry: Bool {
        switch self {
        case .textField, .secureTextField, .textArea, .searchField: true
        default: false
        }
    }
}
