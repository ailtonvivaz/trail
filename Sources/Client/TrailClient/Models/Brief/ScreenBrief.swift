import Foundation

/// The brief form of an agent snapshot: the app, the state that departs from the default and the
/// screen as lines. One type serves the snapshot, an action's wait, a
/// synchronization wait and a scroll, so every surface hands the agent the same screen.
///
/// A key at its default value is not encoded: `presence` only when it is not `foreground`,
/// `screenReader` only when on, `keyboard` and `truncated` only when true, `readiness` only when
/// the screen is not ready, `omitted` only when elements were left out. Text in the lines is
/// already cut by the agent projection (80 characters ending in `…`); a query matches the whole
/// text or exactly that cut form.
///
/// With `PerceptionFormat.full` the screen is `elements` (the snapshot tree) instead of `lines`.
public struct ScreenBrief: Codable, Hashable, Sendable {
    public let app: String
    /// The application's presence when it is not `foreground`.
    public let presence: ApplicationPresence?
    /// The device's screen reader, only when it is on. With it on, a tap focuses and a double tap
    /// activates.
    public let screenReader: ScreenReaderKind?
    /// The keyboard is up. Its keys are never lines.
    public let keyboard: Bool
    /// The screen still arriving (`loading`, `blank`, `transitioning`); absent when ready.
    public let readiness: PerceptionReadiness?
    public let truncated: Bool
    /// Useful elements a budget left out; absent when none.
    public let omitted: Int?
    /// The screen, one line per element (`format: compact`).
    public let lines: [String]?
    /// The screen as the snapshot tree (`format: full`).
    public let elements: [PerceptionElement]?

    public init(
        app: String,
        presence: ApplicationPresence? = nil,
        screenReader: ScreenReaderKind? = nil,
        keyboard: Bool = false,
        readiness: PerceptionReadiness? = nil,
        truncated: Bool = false,
        omitted: Int? = nil,
        lines: [String]? = nil,
        elements: [PerceptionElement]? = nil
    ) {
        self.app = app
        self.presence = presence
        self.screenReader = screenReader
        self.keyboard = keyboard
        self.readiness = readiness
        self.truncated = truncated
        self.omitted = omitted
        self.lines = lines
        self.elements = elements
    }

    public init(_ snapshot: PerceptionSnapshot, format: PerceptionFormat = .compact) {
        self.init(
            app: snapshot.applicationID,
            presence: snapshot.presence == .foreground ? nil : snapshot.presence,
            screenReader: snapshot.screenReader?.enabled == true ? snapshot.screenReader?.reader : nil,
            keyboard: snapshot.keyboardVisible == true,
            readiness: snapshot.readiness == .ready ? nil : snapshot.readiness,
            truncated: snapshot.truncated,
            omitted: snapshot.omittedElementCount > 0 ? snapshot.omittedElementCount : nil,
            lines: format == .compact ? PerceptionCompactRenderer.lines(snapshot) : nil,
            elements: format == .full ? snapshot.elements : nil
        )
    }

    private enum CodingKeys: String, CodingKey {
        case app, presence, screenReader, keyboard, readiness, truncated, omitted, lines, elements
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            app: try container.decode(String.self, forKey: .app),
            presence: try container.decodeIfPresent(ApplicationPresence.self, forKey: .presence),
            screenReader: try container.decodeIfPresent(ScreenReaderKind.self, forKey: .screenReader),
            keyboard: try container.decodeIfPresent(Bool.self, forKey: .keyboard) ?? false,
            readiness: try container.decodeIfPresent(PerceptionReadiness.self, forKey: .readiness),
            truncated: try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false,
            omitted: try container.decodeIfPresent(Int.self, forKey: .omitted),
            lines: try container.decodeIfPresent([String].self, forKey: .lines),
            elements: try container.decodeIfPresent([PerceptionElement].self, forKey: .elements)
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(app, forKey: .app)
        try container.encodeIfPresent(presence, forKey: .presence)
        try container.encodeIfPresent(screenReader, forKey: .screenReader)
        if keyboard { try container.encode(true, forKey: .keyboard) }
        try container.encodeIfPresent(readiness, forKey: .readiness)
        if truncated { try container.encode(true, forKey: .truncated) }
        try container.encodeIfPresent(omitted, forKey: .omitted)
        try container.encodeIfPresent(lines, forKey: .lines)
        try container.encodeIfPresent(elements, forKey: .elements)
    }
}
