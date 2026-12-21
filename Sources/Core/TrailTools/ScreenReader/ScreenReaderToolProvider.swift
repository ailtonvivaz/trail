import Synchronization
import TrailLogging
import TrailRuntime

/// Native access to the device's real screen reader: state, on/off, the command family,
/// cursor, speech and app announcements.
///
/// Providers never turn the reader on or off on their own; only `setScreenReaderEnabled` does,
/// when someone asks for it (D9).
public protocol ScreenReaderToolProvider: ToolProvider {
    func screenReaderState(for context: ToolSessionContext) async throws -> ScreenReaderState

    /// Turns the reader on or off and returns the state read back afterwards.
    func setScreenReaderEnabled(
        _ enabled: Bool,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderState

    /// Sends the command in the device's mutation order; the returned receipt waits for the speech after it.
    func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch

    /// Moves the cursor in the device's mutation order; the returned receipt waits for the speech after it.
    func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch

    func screenReaderCursor(for context: ToolSessionContext) async throws -> ScreenReaderCursor?

    func screenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechProviderPayload

    func applicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ApplicationAnnouncementsProviderPayload

    /// The reader's speech rate in its own scale; nil where the device cannot read and write it.
    func screenReaderSpeechRate(for context: ToolSessionContext) async throws -> ScreenReaderSpeechRate?

    /// Writes the speech rate (already validated against the range the read reported) and returns
    /// it read back. Trail writes it only when asked; it is the person's preference, never restored
    /// when the reader goes off (R5-Q3).
    func setScreenReaderSpeechRate(
        _ value: Double,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechRate

    /// Whether the reader shows what it says in its own caption panel; nil where the device
    /// cannot read and set it.
    func screenReaderCaptionPanel(for context: ToolSessionContext) async throws -> Bool?

    /// Shows or hides the reader's caption panel and returns it read back. Like the speech rate,
    /// it is the person's preference: Trail writes it only when asked and never restores it.
    func setScreenReaderCaptionPanel(
        _ shown: Bool,
        for context: ToolSessionContext
    ) async throws -> Bool
}

public extension ScreenReaderToolProvider {
    func screenReaderSpeechRate(for _: ToolSessionContext) async throws -> ScreenReaderSpeechRate? {
        nil
    }

    func setScreenReaderSpeechRate(
        _: Double,
        for _: ToolSessionContext
    ) async throws -> ScreenReaderSpeechRate {
        throw ScreenReaderSpeechRateSupport.unsupported(providerID: providerID)
    }

    func screenReaderCaptionPanel(for _: ToolSessionContext) async throws -> Bool? {
        nil
    }

    func setScreenReaderCaptionPanel(_: Bool, for _: ToolSessionContext) async throws -> Bool {
        throw ScreenReaderCaptionPanelSupport.unsupported(providerID: providerID)
    }
}

/// Shared answers about the reader's caption panel.
public enum ScreenReaderCaptionPanelSupport {
    static let logger = TrailLogger(.tools, "screen-reader-caption-panel")

    public static func unsupported(providerID: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This device's screen reader has no caption panel Trail can show or hide.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "operation", value: ScreenReaderOperation.captionPanelSet),
            ]
        )
    }
}

/// Shared answers about the speech rate.
public enum ScreenReaderSpeechRateSupport {
    static let logger = TrailLogger(.tools, "screen-reader-speech-rate")

    public static func unsupported(providerID: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "This device cannot read or set the screen reader's speech rate.",
            details: [
                .init(key: "providerId", value: providerID),
                .init(key: "operation", value: ScreenReaderOperation.speechRateSet),
            ]
        )
    }
}

public extension TrailToolbox {
    func screenReaderState(using access: DeviceSessionAccess) async throws -> ScreenReaderStateResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        let state = try await provider.screenReaderState(for: context)
        return ScreenReaderStateResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            state: state,
            speechRate: await Self.speechRate(of: provider, for: context),
            captionPanel: await Self.captionPanel(of: provider, for: context)
        )
    }

    /// Writes the reader's speech rate, in the reader's own scale, and returns the state with the
    /// rate read back. A value outside the range the reader offers fails before anything runs.
    func setScreenReaderSpeechRate(
        _ value: Double,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderStateResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        guard let current = try await provider.screenReaderSpeechRate(for: context) else {
            throw ScreenReaderSpeechRateSupport.unsupported(providerID: provider.providerID)
        }
        try current.validate(value)
        let confirmed = Mutex<ScreenReaderSpeechRate?>(nil)
        _ = try await access.performOrderedMutation(label: "tools.screenReader.speechRate.set") {
            let rate = try await provider.setScreenReaderSpeechRate(value, for: context)
            confirmed.withLock { $0 = rate }
        }
        guard let rate = confirmed.withLock({ $0 }), abs(rate.value - value) <= rate.step / 2 else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The requested speech rate could not be confirmed.",
                details: [.init(key: "requested", value: String(value))]
            )
        }
        return ScreenReaderStateResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            state: try await provider.screenReaderState(for: context),
            speechRate: rate,
            captionPanel: await Self.captionPanel(of: provider, for: context)
        )
    }

    /// Shows or hides the reader's caption panel and returns the state with the panel read back.
    func setScreenReaderCaptionPanel(
        _ shown: Bool,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderStateResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        guard try await provider.screenReaderCaptionPanel(for: context) != nil else {
            throw ScreenReaderCaptionPanelSupport.unsupported(providerID: provider.providerID)
        }
        let confirmed = Mutex<Bool?>(nil)
        _ = try await access.performOrderedMutation(
            label: shown ? "tools.screenReader.captionPanel.show" : "tools.screenReader.captionPanel.hide"
        ) {
            let panel = try await provider.setScreenReaderCaptionPanel(shown, for: context)
            confirmed.withLock { $0 = panel }
        }
        guard let panel = confirmed.withLock({ $0 }), panel == shown else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The requested caption panel state could not be confirmed.",
                details: [.init(key: "requested", value: shown ? "on" : "off")]
            )
        }
        return ScreenReaderStateResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            state: try await provider.screenReaderState(for: context),
            speechRate: await Self.speechRate(of: provider, for: context),
            captionPanel: panel
        )
    }

    /// The caption panel is a detail of the state read, like the speech rate.
    private static func captionPanel(
        of provider: any ScreenReaderToolProvider,
        for context: ToolSessionContext
    ) async -> Bool? {
        do {
            return try await provider.screenReaderCaptionPanel(for: context)
        } catch {
            ScreenReaderCaptionPanelSupport.logger.debug(
                "Caption panel read failed; the state answers without it",
                ["provider": .id(provider.providerID), "error": .error(error)]
            )
            return nil
        }
    }

    /// The rate is a detail of the state read: a device whose rate read fails still answers on/off.
    private static func speechRate(
        of provider: any ScreenReaderToolProvider,
        for context: ToolSessionContext
    ) async -> ScreenReaderSpeechRate? {
        do {
            return try await provider.screenReaderSpeechRate(for: context)
        } catch {
            ScreenReaderSpeechRateSupport.logger.debug(
                "Speech rate read failed; the state answers without it",
                ["provider": .id(provider.providerID), "error": .error(error)]
            )
            return nil
        }
    }

    func setScreenReaderEnabled(
        _ enabled: Bool,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderStateResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        let confirmed = Mutex<ScreenReaderState?>(nil)
        _ = try await access.performOrderedMutation(
            label: enabled ? "tools.screenReader.enable" : "tools.screenReader.disable"
        ) {
            let state = try await provider.setScreenReaderEnabled(enabled, for: context)
            confirmed.withLock { $0 = state }
        }
        guard let state = confirmed.withLock({ $0 }), state.enabled == enabled else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The requested screen reader state could not be confirmed.",
                details: [.init(key: "requested", value: enabled ? "on" : "off")]
            )
        }
        return ScreenReaderStateResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            state: state,
            speechRate: await Self.speechRate(of: provider, for: context),
            captionPanel: await Self.captionPanel(of: provider, for: context)
        )
    }

    func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderCommandResult {
        try await screenReaderReceipt(
            command: command,
            label: "tools.screenReader.\(ScreenReaderOperation.command(command))",
            using: access
        ) { provider, context in
            try await provider.performScreenReaderCommand(command, for: context)
        }
    }

    func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderCommandResult {
        try await screenReaderReceipt(
            command: nil,
            label: "tools.screenReader.\(ScreenReaderOperation.cursorMove)",
            using: access
        ) { provider, context in
            try await provider.moveScreenReaderCursor(to: target, for: context)
        }
    }

    func screenReaderCursor(using access: DeviceSessionAccess) async throws -> ScreenReaderCursorResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let cursor = try await screenReaderProvider(for: context).screenReaderCursor(for: context)
        return ScreenReaderCursorResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            cursor: cursor
        )
    }

    func screenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        using access: DeviceSessionAccess
    ) async throws -> ScreenReaderSpeechResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await screenReaderProvider(for: context).screenReaderSpeech(since: mark, for: context)
        try Self.validateSpeechMarks(payload.utterances.map(\.mark), since: mark, next: payload.next)
        return ScreenReaderSpeechResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            utterances: payload.utterances,
            next: payload.next
        )
    }

    func applicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        using access: DeviceSessionAccess
    ) async throws -> ApplicationAnnouncementsResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let payload = try await screenReaderProvider(for: context).applicationAnnouncements(since: mark, for: context)
        try Self.validateSpeechMarks(payload.announcements.map(\.mark), since: mark, next: payload.next)
        return ApplicationAnnouncementsResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            announcements: payload.announcements,
            next: payload.next
        )
    }

    private func screenReaderReceipt(
        command: ScreenReaderCommand?,
        label: String,
        using access: DeviceSessionAccess,
        operation: @escaping @Sendable (any ScreenReaderToolProvider, ToolSessionContext) async throws
            -> ScreenReaderCommandDispatch
    ) async throws -> ScreenReaderCommandResult {
        try Task.checkCancellation()
        let context = ToolSessionContext(access: access)
        let provider = try screenReaderProvider(for: context)
        let clock = ContinuousClock()
        let started = clock.now
        let produced = Mutex<ScreenReaderCommandDispatch?>(nil)
        // Only sending the command holds the device's order: the wait for its speech does not, so the
        // next command or touch reaches the reader while it still speaks, as a person's would.
        _ = try await access.performOrderedMutation(label: label) {
            let dispatch = try await operation(provider, context)
            produced.withLock { $0 = dispatch }
        }
        guard let dispatch = produced.withLock({ $0 }) else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The screen reader command finished without a receipt."
            )
        }
        let payload = try await dispatch.receipt()
        let elapsed = started.duration(to: clock.now)
        try Self.validateSpeechMarks(payload.utterances.map(\.mark), since: nil, next: nil)
        return ScreenReaderCommandResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            command: command,
            path: payload.path,
            cursor: payload.cursor,
            utterances: payload.utterances,
            effect: payload.effect,
            elapsedMilliseconds: Double(elapsed.components.seconds) * 1_000
                + Double(elapsed.components.attoseconds) / 1e15
        )
    }

    /// Marks must strictly increase, come after `since`, and never pass `next`: reading again
    /// after `next` must never return the same phrase twice. With no mark returned, a `next` before
    /// `since` is a journal that started over (the Runner or the helper was replaced): that is where
    /// to read from now on.
    private static func validateSpeechMarks(
        _ marks: [ScreenReaderSpeechMark],
        since: ScreenReaderSpeechMark?,
        next: ScreenReaderSpeechMark?
    ) throws {
        var previous = since
        for mark in marks {
            if let previous, mark <= previous {
                throw incoherentSpeech("Screen reader speech marks must strictly increase after the requested mark.")
            }
            previous = mark
        }
        guard let next, let last = marks.last else { return }
        // `next` is read "after": it is at least the last returned mark.
        if next < last {
            throw incoherentSpeech("The next screen reader speech mark must follow every returned mark.")
        }
    }

    private static func incoherentSpeech(_ message: String) -> TrailError {
        TrailError(code: .internal, message: message)
    }

    func screenReaderProvider(
        for context: ToolSessionContext
    ) throws -> any ScreenReaderToolProvider {
        let provider = try provider(for: context)
        guard let screenReaderProvider = provider as? any ScreenReaderToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement the screen reader.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.screenReader.rawValue),
                ]
            )
        }
        return screenReaderProvider
    }
}
