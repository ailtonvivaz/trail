import CoreGraphics
import Foundation
import TrailIOSShared
import TrailIOSSimulator
import TrailRuntime
import TrailLogging
import TrailTools

/// VoiceOver on the iOS Simulator: the reader's own commands and cursor through the
/// Session's resident helper (SPI), a finger through the Session's HID.
///
/// What VoiceOver SAYS is not read from the helper. Speech, app announcements and the receipt's speech come from the
/// log of VoiceOver's `vot` process (`simctl spawn … log stream`, `IOSSimulatorVoiceOver.speechJournal()`): the same
/// lines as the physical iPhone, journaled by the shared `VoiceOverLogJournal` and mapped by the same code (group
/// `r<request>`, origin, the full text), pushed with no poll. A command receipt waits for the speech by the journal's
/// signal (`VoiceOverReceiptWait`, shared with the physical provider). A log stream that cannot open gives empty
/// speech and a debug log, never a second path. The cursor and the rotor still come from the helper.
extension IOSSimulatorToolsProvider: ScreenReaderToolProvider {
    /// How each command of the family runs on iOS.
    enum VoiceOverCommandPath: Equatable {
        /// A VoiceOver command by its `VOSCommand` name.
        case readerCommand(String)
        /// An accessibility action on the element under the cursor (`press`): the SPI's own
        /// activate taps `{0, 0}` and does nothing.
        case cursorAction(IOSSimulatorVoiceOver.CursorAction)
    }

    static let screenReaderLogger = TrailLogger(.ios, "screen-reader")

    static func voiceOverPath(for command: ScreenReaderCommand) -> VoiceOverCommandPath {
        switch command {
        case .next: .readerCommand("MoveToNextElement")
        case .previous: .readerCommand("MoveToPreviousElement")
        case .first: .readerCommand("MoveToFirstElement")
        case .last: .readerCommand("MoveToLastElement")
        case .activate: .cursorAction(.press)
        // VoiceOver's own long press (double tap and hold) reaches the app; `-[AXElement longPress]`
        // returns without the app seeing it (sample Input actions).
        case .longPress: .readerCommand("PerformLongPress")
        case .rotorNext: .readerCommand("NextRotor")
        case .rotorPrevious: .readerCommand("PreviousRotor")
        // Swipe down in VoiceOver is the rotor's next item (or a smaller value).
        case .rotorDown: .readerCommand("NextRotorItem")
        case .rotorUp: .readerCommand("PreviousRotorItem")
        case .scrollUp: .readerCommand("ScrollUp")
        case .scrollDown: .readerCommand("ScrollDown")
        case .scrollLeft: .readerCommand("ScrollLeft")
        case .scrollRight: .readerCommand("ScrollRight")
        case .escape: .readerCommand("Escape")
        case .magicTap: .readerCommand("MagicTap")
        }
    }

    static var voiceOverCommandNames: [String] {
        ScreenReaderCommand.allCases.compactMap {
            if case let .readerCommand(name) = voiceOverPath(for: $0) { name } else { nil }
        }
    }

    /// iOS 27.2 has every command of the family (`VOSCommand`). App announcements are read from
    /// the `vot` log (a `Received note: Announcement.` line before the speech).
    static func screenReaderAvailability() -> ToolCapabilityAvailability {
        let stream = SafeDiagnostic(
            code: "screen_reader_stream_pending",
            message: "The speech stream is not available yet; read speech by mark."
        )
        let ready = [
            ScreenReaderOperation.state, ScreenReaderOperation.enable, ScreenReaderOperation.disable,
            ScreenReaderOperation.cursorRead, ScreenReaderOperation.cursorMove, ScreenReaderOperation.speechRead,
            ScreenReaderOperation.announcementsRead, ScreenReaderOperation.speechRateSet,
            ScreenReaderOperation.captionPanelSet,
        ] + ScreenReaderCommand.allCases.map(ScreenReaderOperation.command)
        return ToolCapabilityAvailability(
            id: .screenReader,
            status: .degraded,
            operations: ready.map { ToolOperationAvailability(id: $0, status: .ready) } + [
                ToolOperationAvailability(id: ScreenReaderOperation.speechStream, status: .unavailable, diagnostic: stream),
            ],
            diagnostic: stream
        )
    }

    /// The speech after a command: VoiceOver speaks ~100–250 ms after the cursor moves, and a
    /// press that navigates leaves the cursor empty for up to ~1.5 s before the new screen speaks. The wait ends
    /// once VoiceOver has been quiet for `quietSpeech`, at most `speechWait`.
    static let quietSpeech: Duration = .milliseconds(300)
    static let speechWait: Duration = .milliseconds(1_500)
    static let navigatingSpeechWait: Duration = .milliseconds(3_000)

    public func screenReaderState(for context: ToolSessionContext) async throws -> ScreenReaderState {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOver(context)
        return ScreenReaderState(enabled: await voiceOver.observedEnabled(), reader: .voiceOver)
    }

    public func setScreenReaderEnabled(
        _ enabled: Bool,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderState {
        try requireScreenReaderContext(context)
        let state = try await context.access.withPlatformConnection(as: (any IOSScreenReaderConnection).self) {
            try await $0.setVoiceOverEnabled(enabled)
        }
        return ScreenReaderState(enabled: state, reader: .voiceOver)
    }

    /// VoiceOver's speaking rate in percent of its own slider: the helper reads 0...1,
    /// the rotor and Settings say 0%...100% with 50% the default. 5 is the rotor's own step.
    static func speechRate(fromVoiceOver rate: Double) -> ScreenReaderSpeechRate {
        ScreenReaderSpeechRate(
            value: (rate * 100).rounded(),
            scale: .percent,
            minimum: 0,
            maximum: 100,
            step: 5,
            defaultValue: 50
        )
    }

    public func screenReaderSpeechRate(for context: ToolSessionContext) async throws -> ScreenReaderSpeechRate? {
        try requireScreenReaderContext(context)
        return Self.speechRate(fromVoiceOver: try await voiceOver(context).speechRate())
    }

    public func setScreenReaderSpeechRate(
        _ value: Double,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechRate {
        try requireScreenReaderContext(context)
        let confirmed = try await voiceOver(context).setSpeechRate(value / 100)
        return Self.speechRate(fromVoiceOver: confirmed)
    }

    public func screenReaderCaptionPanel(for context: ToolSessionContext) async throws -> Bool? {
        try requireScreenReaderContext(context)
        return try await voiceOver(context).captionPanel()
    }

    public func setScreenReaderCaptionPanel(_ shown: Bool, for context: ToolSessionContext) async throws -> Bool {
        try requireScreenReaderContext(context)
        return try await voiceOver(context).setCaptionPanel(shown)
    }

    public func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOverOn(context)
        // The log stream opens and is subscribed BEFORE the command, so the first command is heard.
        let watch = try await Self.watchSpeech(voiceOver, operation: ScreenReaderOperation.command(command))
        let cursorBefore = await Self.cursorBefore(voiceOver)
        let path = Self.voiceOverPath(for: command)
        switch path {
        case let .readerCommand(name):
            let supported = try await voiceOver.supportedCommands(among: Self.voiceOverCommandNames)
            guard supported.contains(name) else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "This iOS runtime's VoiceOver has no such command.",
                    details: [.init(key: "command", value: command.rawValue)]
                )
            }
            guard try await voiceOver.command(name) else {
                throw TrailError(
                    code: .targetNotActionable,
                    message: "VoiceOver did not take the command.",
                    details: [.init(key: "command", value: command.rawValue)]
                )
            }
        case let .cursorAction(action):
            try await voiceOver.perform(action)
        }
        let reported: ScreenReaderCommandPath = switch path {
        case .readerCommand: .readerCommand
        case .cursorAction: .accessibilityAction
        }
        let wait = command == .activate || command == .escape ? Self.navigatingSpeechWait : Self.speechWait
        return ScreenReaderCommandDispatch { [self] in
            try await receipt(
                path: reported, watch: watch, cursorBefore: cursorBefore, wait: wait, voiceOver: voiceOver, context: context
            )
        }
    }

    public func moveScreenReaderCursor(
        to target: ScreenReaderCursorTarget,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOverOn(context)
        let point: NormalizedPoint = switch target {
        case let .point(point): point
        case let .element(id): try ScreenReaderCursorMatch.activationPoint(ofElement: id, in: try await accessibilityTree(for: context))
        }
        let watch = try await Self.watchSpeech(voiceOver, operation: ScreenReaderOperation.cursorMove)
        let cursorBefore = await Self.cursorBefore(voiceOver)
        // A finger on the element is what a person does: VoiceOver focuses what is under it.
        try await context.access.withPlatformConnection(as: (any IOSScreenReaderConnection).self) {
            try await $0.voiceOverTap(at: point)
        }
        return ScreenReaderCommandDispatch { [self] in
            try await receipt(
                path: .gesture, watch: watch, cursorBefore: cursorBefore, wait: Self.speechWait,
                voiceOver: voiceOver, context: context
            )
        }
    }

    public func screenReaderCursor(for context: ToolSessionContext) async throws -> ScreenReaderCursor? {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOverOn(context)
        return try await cursor(voiceOver.cursor(), context: context)
    }

    public func screenReaderSpeech(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ScreenReaderSpeechProviderPayload {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOver(context)
        guard await voiceOver.observedEnabled() else {
            // Nothing is said with VoiceOver off; no helper is started to say so.
            return ScreenReaderSpeechProviderPayload(utterances: [], next: mark ?? ScreenReaderSpeechMark(0))
        }
        guard let journal = try await Self.journal(voiceOver, operation: ScreenReaderOperation.speechRead) else {
            return ScreenReaderSpeechProviderPayload(utterances: [], next: mark ?? ScreenReaderSpeechMark(0))
        }
        let speech = await journal.speech(since: mark?.value)
        return ScreenReaderSpeechProviderPayload(
            utterances: Self.utterances(speech.phrases),
            next: ScreenReaderSpeechMark(speech.next)
        )
    }

    public func applicationAnnouncements(
        since mark: ScreenReaderSpeechMark?,
        for context: ToolSessionContext
    ) async throws -> ApplicationAnnouncementsProviderPayload {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOver(context)
        let none = ApplicationAnnouncementsProviderPayload(announcements: [], next: mark ?? ScreenReaderSpeechMark(0))
        guard await voiceOver.observedEnabled() else {
            // Nothing is announced with VoiceOver off; no log stream is opened to say so.
            return none
        }
        guard let journal = try await Self.journal(voiceOver, operation: ScreenReaderOperation.announcementsRead) else {
            return none
        }
        let read = await journal.announcements(since: mark?.value)
        return ApplicationAnnouncementsProviderPayload(
            announcements: read.items.map(\.applicationAnnouncement),
            next: ScreenReaderSpeechMark(read.next)
        )
    }

    // MARK: - Receipt

    /// What a command waits on: the journal, the mark before the command and its change signal, subscribed before
    /// the command so a signal it causes is never missed.
    struct SpeechWatch: Sendable {
        let journal: VoiceOverLogJournal
        let since: UInt64
        let signals: AsyncStream<Void>
    }

    /// The journal of the `vot` log, opened; nil (debug-logged) when the log stream cannot open: speech is then
    /// empty. Cancellation is never swallowed.
    private static func journal(_ voiceOver: IOSSimulatorVoiceOver, operation: String) async throws -> VoiceOverLogJournal? {
        do {
            return try await voiceOver.speechJournal()
        } catch {
            if error is CancellationError { throw error }
            screenReaderLogger.debug(
                "VoiceOver log stream unavailable; speech reads empty",
                ["operation": .private(operation), "error.type": .type(of: error), "error": .error(error)]
            )
            return nil
        }
    }

    private static func watchSpeech(_ voiceOver: IOSSimulatorVoiceOver, operation: String) async throws -> SpeechWatch? {
        guard let journal = try await journal(voiceOver, operation: operation) else { return nil }
        let since = await journal.speech(since: nil).next
        return SpeechWatch(journal: journal, since: since, signals: await journal.changes())
    }

    /// The speech since the command, once VoiceOver has been quiet for `quietSpeech` (at most `wait`), and the cursor
    /// after it. Without a log stream the receipt has no speech.
    private func receipt(
        path: ScreenReaderCommandPath,
        watch: SpeechWatch?,
        cursorBefore: IOSSimulatorVoiceOver.Cursor?,
        wait: Duration,
        voiceOver: IOSSimulatorVoiceOver,
        context: ToolSessionContext
    ) async throws -> ScreenReaderCommandProviderPayload {
        var phrases: [VoiceOverPhrase] = []
        if let watch {
            phrases = try await VoiceOverReceiptWait.awaitSpeech(
                since: watch.since, wait: wait, quiet: Self.quietSpeech, reader: watch.journal, signals: watch.signals
            )
        }
        let cursorAfter = try await voiceOver.cursor()
        let utterances = Self.utterances(phrases)
        return ScreenReaderCommandProviderPayload(
            path: path,
            cursor: try await cursor(cursorAfter, context: context),
            utterances: utterances,
            // Without the cursor before the command the move is unknown: no effect claimed.
            effect: cursorBefore.map { before in
                .observed(
                    focusMoved: cursorAfter.frame != nil && cursorAfter.frame != before.frame,
                    // VoiceOver says the new rotor straight to its synthesizer, not in its log (
                    // rotor speech stays out of the speech read): a changed rotor is what it said.
                    spoke: !utterances.isEmpty || cursorAfter.rotor != before.rotor
                )
            }
        )
    }

    /// The cursor before a command, only to tell whether it moved: a failed read never stops the
    /// command, it leaves the receipt's effect unknown.
    private static func cursorBefore(_ voiceOver: IOSSimulatorVoiceOver) async -> IOSSimulatorVoiceOver.Cursor? {
        do {
            return try await voiceOver.cursor()
        } catch {
            screenReaderLogger.debug("VoiceOver cursor before command unreadable cause=\(error: error)")
            return nil
        }
    }

    static func utterances(_ phrases: [VoiceOverPhrase]) -> [ScreenReaderUtterance] {
        phrases.map(\.screenReaderUtterance)
    }

    /// The cursor's element, matched to the accessibility tree by its frame so its id is the
    /// tree's own. Without a match the id is left out; the Trail never guesses by text.
    private func cursor(
        _ cursor: IOSSimulatorVoiceOver.Cursor,
        context: ToolSessionContext
    ) async throws -> ScreenReaderCursor? {
        guard let rect = cursor.frame else {
            guard cursor.label != nil || cursor.bundleID != nil || cursor.rotor != nil else { return nil }
            return ScreenReaderCursor(label: cursor.label, applicationID: cursor.bundleID, rotor: cursor.rotor)
        }
        let tree = try await accessibilityTree(for: context)
        return ScreenReaderCursorMatch.cursor(
            rect: rect,
            label: cursor.label,
            applicationID: cursor.bundleID,
            rotor: cursor.rotor,
            in: tree
        ) { error in
            Self.screenReaderLogger.debug(
                "VoiceOver cursor frame not normalizable rect=\(String(describing: rect), privacy: .private) cause=\(error: error)"
            )
        }
    }

    // MARK: - Support

    private func voiceOver(_ context: ToolSessionContext) async throws -> IOSSimulatorVoiceOver {
        try await context.access.withPlatformConnection(as: (any IOSScreenReaderConnection).self) {
            try await $0.voiceOverController()
        }
    }

    /// The Session's VoiceOver, refusing with `screen_reader_state_mismatch` when it is off.
    private func voiceOverOn(_ context: ToolSessionContext) async throws -> IOSSimulatorVoiceOver {
        let voiceOver = try await voiceOver(context)
        try ScreenReaderExpectation.on.check(
            ScreenReaderState(enabled: await voiceOver.observedEnabled(), reader: .voiceOver)
        )
        return voiceOver
    }

    private func requireScreenReaderContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace.",
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
    }
}

extension IOSSimulatorToolsProvider: ScreenReaderSpeechChangeObserving {
    /// The journal's signal (a new phrase, announcement or cursor line, and the log stream's end), from the `vot`
    /// log (see `IOSSimulatorVoiceOver.speechJournal`). With VoiceOver off the log stream is not opened: no signal
    /// until the observer reopens after the reader is turned on (the state topic reopens the speech observation
    /// then). A log stream that cannot open throws, so the observer retries; it never reads from the helper.
    public func screenReaderSpeechChanges(for context: ToolSessionContext) async throws -> AsyncStream<Void> {
        try requireScreenReaderContext(context)
        let voiceOver = try await voiceOver(context)
        guard await voiceOver.observedEnabled() else {
            throw TrailError(code: .capabilityUnavailable, message: "VoiceOver is off: nothing to follow.")
        }
        let journal = try await voiceOver.speechJournal()
        return await journal.changes()
    }
}
