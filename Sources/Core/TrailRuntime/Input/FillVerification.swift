import Foundation

/// What the Runtime concluded after reading a filled field back.
///
/// Decided once, here, for every platform and every client: CLI, MCP and the desktop see the
/// same verdict for the same field. A fill never reports success on a field it did not
/// look at, and never calls a field it could not read `matched`.
public enum FillVerificationOutcome: String, Codable, Sendable, Hashable, CaseIterable {
    /// The field reads exactly the requested text (an empty field for a clear).
    case matched
    /// The field reads something else, but the previous value is gone and its letters and
    /// digits are exactly the requested ones: an input mask (CPF, phone, date) formatted it.
    case transformed
    /// The field could not be read honestly (secure entry, no readable value, or the field
    /// left the tree). The fill ran; nobody checked the result.
    case unverifiable
}

public enum FillUnverifiableReason: String, Codable, Sendable, Hashable, CaseIterable {
    /// Secure text entry: its content is never read.
    case secureField
    /// The surface exposes no value for the field, or the read itself failed.
    case unreadable
    /// The field could not be found again after the fill.
    case targetNotFound
    /// The requested text equals the field's placeholder, so a filled field and an empty one
    /// read the same.
    case indistinguishableFromPlaceholder
}

public struct FillVerification: Sendable, Hashable {
    public let outcome: FillVerificationOutcome
    /// The field's content as read, with a showing placeholder reported as empty. Absent when
    /// the outcome is `unverifiable`.
    public let observedValue: String?
    /// Why the field could not be verified; present only for `unverifiable`.
    public let unverifiableReason: FillUnverifiableReason?
    /// How many times the fill was dispatched: 1, or 2 when the first read-back settled on a
    /// different value and the Runtime cleared and inserted again (`FillVerifier.maximumAttempts`).
    public let attempts: Int

    public init(
        outcome: FillVerificationOutcome,
        observedValue: String? = nil,
        unverifiableReason: FillUnverifiableReason? = nil,
        attempts: Int = 1
    ) {
        self.outcome = outcome
        self.observedValue = outcome == .unverifiable ? nil : observedValue
        self.unverifiableReason = outcome == .unverifiable ? unverifiableReason ?? .unreadable : nil
        self.attempts = max(1, attempts)
    }

    func withAttempts(_ attempts: Int) -> FillVerification {
        FillVerification(
            outcome: outcome,
            observedValue: observedValue,
            unverifiableReason: unverifiableReason,
            attempts: attempts
        )
    }
}

/// What a field holds after a `type`, echoed in the receipt.
///
/// Read from the snapshot the action's completion already took after the settle — never an
/// extra round trip — so it exists only when that completion read Perception. A secure field is
/// recognized but never echoed.
public struct TypedFieldReading: Sendable, Hashable {
    /// The field's content, with a showing placeholder reported as empty. Absent for a secure
    /// field. Cut to `maximumCharacters` with a final `…` when longer (`clipped`).
    public let value: String?
    public let secure: Bool
    public let clipped: Bool

    /// Longest echo, in characters; the same bound as a fill's error detail.
    public static let maximumCharacters = FillVerifier.maximumDetailCharacters

    init(element: PerceptionElement) {
        guard element.role != .secureTextField else {
            value = nil
            secure = true
            clipped = false
            return
        }
        let reading = FillVerifier.reading(of: element)
        let placeholder = reading.placeholder.flatMap { $0.isEmpty ? nil : $0 }
        let raw = placeholder != nil && reading.value == placeholder ? "" : reading.value ?? ""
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

/// A fresh read of one text field, from whichever surface the platform resolves elements on.
public struct PlatformElementTextReading: Sendable, Hashable {
    /// The field's raw value as the surface reports it. Some surfaces put the placeholder here
    /// while the field is empty; the classifier treats that as empty.
    public let value: String?
    public let placeholder: String?
    /// Secure text entry. Its value, when present at all, is masked and never compared.
    public let secure: Bool

    public init(value: String?, placeholder: String?, secure: Bool) {
        self.value = secure ? nil : value
        self.placeholder = secure ? nil : placeholder
        self.secure = secure
    }
}

public struct PlatformElementTextReadRequest: Sendable, Hashable {
    public let applicationID: String
    /// The target exactly as it was dispatched.
    public let target: ElementTarget
    /// The query the caller wrote, for surfaces that resolve queries rather than targets.
    public let query: ElementQuery
    /// The original frame is diagnostic only. It cannot establish field identity.
    public let frameInScreenPoints: ScreenRect?

    public init(
        applicationID: String,
        target: ElementTarget,
        query: ElementQuery,
        frameInScreenPoints: ScreenRect?
    ) {
        self.applicationID = applicationID
        self.target = target
        self.query = query
        self.frameInScreenPoints = frameInScreenPoints
    }
}

/// How a provider answers a field read after a fill.
public enum PlatformElementTextRead: Sendable, Hashable {
    /// The provider read the field on its own surface (the one it resolved the element on).
    case observed(PlatformElementTextReading)
    /// The provider resolves elements on Perception's tree; the Runtime reads it there.
    case viaPerception
}

enum FillVerifier {
    enum Verdict: Sendable, Hashable {
        case verified(FillVerification)
        case mismatch(observed: String)
    }

    /// Classifies one read. `nil` means the field could not be read at all.
    static func classify(
        expected: String,
        reading: PlatformElementTextReading?
    ) -> Verdict {
        guard let reading else {
            return .verified(.init(outcome: .unverifiable, unverifiableReason: .unreadable))
        }
        if reading.secure {
            return .verified(.init(outcome: .unverifiable, unverifiableReason: .secureField))
        }
        let placeholder = reading.placeholder.flatMap { $0.isEmpty ? nil : $0 }
        let showsPlaceholder = placeholder != nil && reading.value == placeholder
        if showsPlaceholder, !expected.isEmpty, expected == placeholder {
            return .verified(.init(
                outcome: .unverifiable,
                unverifiableReason: .indistinguishableFromPlaceholder
            ))
        }
        // An empty field reports no value on some surfaces and its placeholder on others.
        let observed = showsPlaceholder ? "" : reading.value ?? ""
        if observed == expected {
            return .verified(.init(outcome: .matched, observedValue: observed))
        }
        // A mask may format what was typed, never add or drop a letter or digit. Any character
        // left over from the previous value would break this equality, so it also proves the
        // old value is gone. A clear has nothing to transform.
        let expectedSignificant = significantCharacters(expected)
        if !expectedSignificant.isEmpty,
           significantCharacters(observed) == expectedSignificant
        {
            return .verified(.init(outcome: .transformed, observedValue: observed))
        }
        return .mismatch(observed: observed)
    }

    /// Letters and digits, case-folded: what an input mask keeps.
    static func significantCharacters(_ text: String) -> String {
        String(text.filter { $0.isLetter || $0.isNumber }).lowercased()
    }

    /// Longest echo of a field's content allowed in an error detail.
    static let maximumDetailCharacters = 512

    static func failure(
        expected: String,
        observed: String,
        actionID: String,
        attempts: Int = 1
    ) -> TrailError {
        TrailError(
            code: .fillVerificationFailed,
            message: expected.isEmpty
                ? "The field still has text after the clear. Read the screen before retrying; the clear already ran."
                : "The field does not hold the requested text after the fill. Read the screen before retrying; the fill already ran.",
            details: [
                .init(key: "actionId", value: actionID),
                .init(key: "expectedText", value: bounded(expected)),
                .init(key: "observedText", value: bounded(observed)),
                .init(key: "attempts", value: String(attempts)),
            ]
        )
    }

    /// A fill is dispatched at most this many times. The second dispatch happens only after the
    /// first read-back settled on a wrong value: the field is already focused then, so the
    /// clear-and-insert runs without the focus change whose app-side handling (a controlled React
    /// Native field re-rendering late) is what overwrote the first keys.
    static let maximumAttempts = 2

    private static func bounded(_ text: String) -> String {
        text.count <= maximumDetailCharacters
            ? text
            : String(text.prefix(maximumDetailCharacters)) + "…"
    }

    static func isTextEntry(_ role: PerceptionRole) -> Bool {
        switch role {
        case .textField, .secureTextField, .textArea, .searchField: true
        default: false
        }
    }

    static func reading(of element: PerceptionElement) -> PlatformElementTextReading {
        PlatformElementTextReading(
            value: element.value,
            placeholder: element.placeholder,
            secure: element.role == .secureTextField
        )
    }
}
