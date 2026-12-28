import Foundation
import Observation
import TrailClient

private extension ScreenReaderUtterance {
    /// Marks and group identifiers can be reused when the reader restarts.
    func samePhrase(as other: Self, acrossTransports: Bool = false) -> Bool {
        guard mark == other.mark, group == other.group, text == other.text else { return false }
        if timestamp == other.timestamp { return true }
        guard acrossTransports else { return false }
        // The speech topic includes milliseconds. The same phrase in the command or journal
        // may have only whole seconds. Never merge two distinct subsecond observations.
        let lhs = timestamp.timeIntervalSince1970
        let rhs = other.timestamp.timeIntervalSince1970
        return lhs == rhs.rounded(.down) || rhs == lhs.rounded(.down)
    }
}

/// One row of the Speech list: one piece of the reader's feedback, its phrases in order (an
/// element's name and role; its hint is the next row). Why it spoke is not known.
struct ScreenReaderSpeechEntry: Identifiable, Hashable, Sendable {
    let id: String
    /// The reader's group id; nil when it gives none (each phrase is then its own row).
    let group: String?
    var phrases: [String]
    let timestamp: Date
    /// Where the row's first phrase came from; nil when the device does not tell.
    let origin: ScreenReaderUtteranceOrigin?
    /// A phrase was cut by the next one before it ended.
    var interrupted: Bool
}

/// The target's reader, its state, the element under its cursor, the commands and what it
/// says. Everything comes by observation topic, so a switch, a command or a touch made anywhere (CLI,
/// MCP, another Desktop, the device) shows here. The state is followed while the device is in use, so
/// the shortcuts work with the tool closed; the cursor and the speech, while the tool is open. Command
/// receipts and the speech topic can deliver the same phrase. Its mark identifies it within one journal, and a group shares one row.
@MainActor
@Observable
final class ScreenReaderController {
    enum Availability: Equatable {
        case idle
        case loading
        /// The device has no reader (an Android image without TalkBack).
        case noReader
        /// The device has a reader Trail does not drive yet (VoiceOver until the iOS provider).
        case unsupported
        case ready
        case failed(PresentationError)
    }

    private(set) var availability: Availability = .idle
    private(set) var state: ScreenReaderState?
    /// The value the switch was moved to while the device applies it.
    private(set) var pendingEnabled: Bool?
    private(set) var cursor: ScreenReaderCursor?
    /// The Elements tree's node under the cursor, for its role icon and identifier.
    private(set) var cursorNode: DesktopAccessibilityNode?
    /// Newest first.
    private(set) var speech: [ScreenReaderSpeechEntry] = []
    /// The rotor (reading control) option: VoiceOver's own, read with the cursor; TalkBack's as it
    /// last said it (TalkBack does not report it, so it is unknown until the first change).
    private(set) var rotorOption: String?
    /// The newest command whose receipt is still on its way.
    private(set) var runningCommand: ScreenReaderCommand?
    /// Numbers the commands, so only the newest one's receipt moves the cursor and reports an error.
    private var commandSequence: UInt64 = 0
    /// The reader's speech rate on the device, in its own scale; nil where it cannot be read or set.
    private(set) var speechRate: ScreenReaderSpeechRate?
    /// The rate the slider was released on while the device applies it.
    private(set) var pendingSpeechRate: Double?
    /// Whether the reader's own caption panel shows; nil where the device cannot read and set it.
    private(set) var captionPanel: Bool?
    /// The value the caption panel switch was moved to while the device applies it.
    private(set) var pendingCaptionPanel: Bool?
    private(set) var lastError: PresentationError?
    /// Why following the reader's speech or cursor stopped delivering (the reader's log could not be
    /// read, or its format is unknown); cleared by the next value of the stream that failed.
    var followError: PresentationError? { speechFollowError ?? cursorFollowError }
    private var speechFollowError: PresentationError?
    private var cursorFollowError: PresentationError?
    /// Runs when the reader turns on or off, so the capability report can be read again.
    @ObservationIgnored var onEnabledChange: (() -> Void)?
    /// A shortcut failed with the tool closed, where `lastError` does not show.
    @ObservationIgnored var onHiddenError: ((PresentationError) -> Void)?
    /// Arrows alone drive the reader instead of the device's keyboard. Off whenever the reader is.
    private(set) var isQuickNavOn = false
    /// Whether the tool is open: only then are the cursor and the speech followed.
    private var isShown = false
    private var isReconfiguringReads = false
    /// The last command's receipt says the reader did not react (`effect` `none`): neither the
    /// cursor nor the speech changed, so it may not have received the command.
    private(set) var lastCommandHadNoEffect = false

    /// On, as read from the device in use: a reading from before it went away does not count.
    var isEnabled: Bool { availability == .ready && state?.enabled == true }

    static let speechLimit = 200
    /// The operation ids the daemon lists under `screenReader` for the two reads this controller follows.
    static let speechReadOperation = "speech.read"
    static let cursorReadOperation = "cursor.read"

    private let deviceID: String
    let isInstance: Bool
    private(set) var instanceOperations: Set<String> = []

    func setOperations(_ operations: Set<String>?) {
        if isInstance { instanceOperations = operations ?? [] }
    }

    func supports(_ command: ScreenReaderCommand) -> Bool {
        !isInstance || instanceOperations.contains("command." + command.rawValue)
    }

    var supportsCursorMove: Bool {
        !isInstance || instanceOperations.contains("cursor.move")
    }

    private let service: any DesktopScreenReaderServicing & DesktopAccessibilityServicing
    /// Whether the daemon reports the speech and cursor reads ready on this device. Both start true:
    /// until the capability report arrives the topics are followed and a failure shows as the error.
    private var readsSpeech = true
    private var readsCursor = true
    /// Follows the `screenReader` topic while the device is in use.
    private var stateTask: Task<Void, Never>?
    /// Follow the `screenReaderSpeech` and `screenReaderCursor` topics while the reader is on.
    private var speechTask: Task<Void, Never>?
    private var cursorTask: Task<Void, Never>?
    private var speechMark: UInt64?
    /// The highest mark the speech topic delivered. A topic mark below it means the device's journal
    /// started over (helper or Runner restarted: marks begin at 1 again); a command receipt repeats
    /// phrases the topic also delivers, so it cannot tell.
    private var lastTopicPhrase: ScreenReaderUtterance?
    private var journalID: UInt64 = 0
    private struct PendingPhrase {
        let rowID: String
        let phrase: ScreenReaderUtterance
    }
    private var pendingSpeech: [UInt64: PendingPhrase] = [:]
    private var speechRead: Task<Void, Never>?
    private var readAgainThrough: UInt64?
    private var lifecycleRevision: UInt64 = 0
    /// Writes the newest released rate; a release during a write only replaces the next value.
    private var speechRateTask: Task<Void, Never>?
    private var nextSpeechRate: Double?
    /// The newest rate the topic pushed while a write ran: adopted when the writes end, so a failed
    /// write or a change made meanwhile never leaves the slider on a stale value.
    private var observedSpeechRateDuringWrite: ScreenReaderSpeechRate??
    private static let logger = DesktopLog.tools

    init(
        deviceID: String,
        isInstance: Bool = false,
        service: any DesktopScreenReaderServicing & DesktopAccessibilityServicing
    ) {
        self.deviceID = deviceID
        self.isInstance = isInstance
        self.service = service
    }

    /// The daemon's report of which reads the device can do. Following changes to match while the
    /// reader is on; a read that is not ready is not subscribed.
    func setReadable(speech: Bool, cursor: Bool) async {
        guard speech != readsSpeech || cursor != readsCursor else { return }
        readsSpeech = speech
        readsCursor = cursor
        // One reconfiguration at a time: a change that arrives meanwhile is picked up by the loop.
        guard !isReconfiguringReads else { return }
        isReconfiguringReads = true
        defer { isReconfiguringReads = false }
        var applied = (speech: false, cursor: false)
        while isEnabled, applied != (readsSpeech, readsCursor) {
            applied = (readsSpeech, readsCursor)
            await stopFollowing()
            await startFollowing(revision: lifecycleRevision)
        }
    }

    /// The tool is shown: follow the reader's state and, with the reader on, its cursor and speech.
    func activate() async {
        isShown = true
        await followState()
        if isEnabled { await startFollowing(revision: lifecycleRevision) }
    }

    /// The tool is hidden: only the state is followed, for the shortcuts.
    func deactivate() async {
        guard isShown else { return }
        isShown = false
        lastError = nil
        lastCommandHadNoEffect = false
        await stopFollowing()
        // Shown again while the subscriptions ended.
        if isShown, isEnabled { await startFollowing(revision: lifecycleRevision) }
    }

    /// The device is in use: follow whether its reader is on.
    func followState() async {
        guard availability == .idle || isFailed else { return }
        await stopFollowingState()
        lifecycleRevision &+= 1
        let revision = lifecycleRevision
        availability = .loading
        let observation = await service.observeScreenReader(deviceID: deviceID)
        guard revision == lifecycleRevision else { return }
        stateTask = Task { [weak self] in
            do {
                for try await observed in observation {
                    guard let self, revision == self.lifecycleRevision else { return }
                    await self.observedState(observed, revision: revision)
                }
            } catch {
                Self.logger.debug("screen_reader_state_follow_ended error=\(error: error)")
            }
        }
    }

    /// The device goes away. The reader stays as it is.
    func stop() async {
        lifecycleRevision &+= 1
        isShown = false
        isQuickNavOn = false
        await stopFollowingState()
        await stopFollowing()
        availability = .idle
        pendingEnabled = nil
        pendingSpeechRate = nil
        pendingCaptionPanel = nil
        nextSpeechRate = nil
        observedSpeechRateDuringWrite = nil
        speechRateTask?.cancel()
        speechRateTask = nil
        runningCommand = nil
        lastCommandHadNoEffect = false
    }

    /// The slider was released on `value` (the reader's scale). The device gets only the newest
    /// value: one released while a write runs waits for it and replaces any value still waiting.
    func setSpeechRate(_ value: Double) {
        guard let speechRate else { return }
        let value = min(max(value, speechRate.minimum), speechRate.maximum)
        pendingSpeechRate = value
        nextSpeechRate = value
        lastError = nil
        guard speechRateTask == nil else { return }
        let revision = lifecycleRevision
        speechRateTask = Task { [weak self] in
            while let self, revision == self.lifecycleRevision, let value = self.nextSpeechRate {
                self.nextSpeechRate = nil
                do {
                    let reading = try await self.service.setScreenReaderSpeechRate(
                        deviceID: self.deviceID,
                        value: value
                    )
                    guard revision == self.lifecycleRevision else { return }
                    if self.nextSpeechRate == nil { self.observedSpeechRateDuringWrite = .some(reading.speechRate) }
                } catch {
                    guard revision == self.lifecycleRevision else { return }
                    self.report(error)
                }
            }
            guard let self, revision == self.lifecycleRevision else { return }
            // The device's newest word wins: the write's answer, or what the topic pushed after it.
            if let observed = self.observedSpeechRateDuringWrite { self.speechRate = observed }
            self.observedSpeechRateDuringWrite = nil
            self.pendingSpeechRate = nil
            self.speechRateTask = nil
        }
    }

    func setCaptionPanel(_ shown: Bool) {
        guard pendingCaptionPanel == nil, captionPanel != nil, captionPanel != shown else { return }
        pendingCaptionPanel = shown
        lastError = nil
        let revision = lifecycleRevision
        Task {
            defer { if revision == self.lifecycleRevision { self.pendingCaptionPanel = nil } }
            do {
                let reading = try await service.setScreenReaderCaptionPanel(deviceID: deviceID, shown: shown)
                guard revision == lifecycleRevision else { return }
                captionPanel = reading.captionPanel
            } catch {
                guard revision == lifecycleRevision else { return }
                report(error)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard availability == .ready, pendingEnabled == nil, state?.enabled != enabled else { return }
        pendingEnabled = enabled
        lastError = nil
        let revision = lifecycleRevision
        Task {
            do {
                let reading = try await DeviceEffectConfirmation.run(confirmed: true) {
                    try await service.screenReaderState(deviceID: deviceID, enabled: enabled)
                }
                guard revision == lifecycleRevision else { return }
                // Applied: following the cursor and the speech, which starts now, can take seconds more.
                pendingEnabled = nil
                await adopt(reading, revision: revision)
            } catch {
                guard revision == lifecycleRevision else { return }
                pendingEnabled = nil
                report(error)
            }
        }
    }

    /// Every click reaches the reader at once, in order, even while it still speaks: a person swipes again
    /// without waiting, and the reader stops for it. The newest command's receipt is the one shown.
    func perform(_ command: ScreenReaderCommand) {
        guard isEnabled, pendingEnabled == nil, supports(command) else { return }
        commandSequence &+= 1
        let sequence = commandSequence
        runningCommand = command
        lastError = nil
        lastCommandHadNoEffect = false
        let revision = lifecycleRevision
        Task {
            let isNewest = { [weak self] in self?.commandSequence == sequence }
            defer {
                if revision == lifecycleRevision, isNewest() { runningCommand = nil }
            }
            do {
                let receipt = try await service.performScreenReaderCommand(deviceID: deviceID, command: command)
                guard revision == lifecycleRevision else { return }
                append(receipt.utterances)
                if command == .rotorNext || command == .rotorPrevious, let option = receipt.utterances.last?.text {
                    rotorOption = option
                }
                guard isNewest() else { return }
                lastCommandHadNoEffect = receipt.effect == ScreenReaderCommandEffect.none
                await updateCursor(receipt.cursor, revision: revision)
            } catch {
                guard revision == lifecycleRevision, isNewest() else { return }
                report(error)
            }
        }
    }

    // MARK: Shortcuts

    func setQuickNav(_ on: Bool) {
        isQuickNavOn = on && isEnabled
    }

    /// Moves the rate by one tenth of its range, from the value being applied if there is one.
    func stepSpeechRate(up: Bool) {
        guard let speechRate else { return }
        let step = max((speechRate.maximum - speechRate.minimum) / 10, speechRate.step)
        setSpeechRate((pendingSpeechRate ?? speechRate.value) + (up ? step : -step))
    }

    /// The reader speaks an item when its cursor lands on it: move the cursor to where it already is.
    func speakItem() {
        guard supportsCursorMove else { return }
        guard isEnabled, pendingEnabled == nil else { return }
        lastError = nil
        let revision = lifecycleRevision
        Task {
            do {
                let reading = try await service.readScreenReader(deviceID: deviceID, .cursor, since: nil)
                guard revision == lifecycleRevision, let elementID = reading.cursor?.elementID else { return }
                let receipt = try await service.moveScreenReaderCursor(deviceID: deviceID, to: .element(id: elementID))
                guard revision == lifecycleRevision else { return }
                append(receipt.utterances)
            } catch {
                guard revision == lifecycleRevision else { return }
                report(error)
            }
        }
    }

    private func report(_ error: any Error) {
        let error = PresentationError.map(error)
        if isShown { lastError = error } else { onHiddenError?(error) }
    }

    func clearSpeech() {
        discardPendingSpeech()
        speech.removeAll()
    }

    // MARK: Following

    private var isFailed: Bool {
        if case .failed = availability { return true }
        return false
    }

    private func observedState(
        _ observed: DesktopObserved<Result<DesktopScreenReaderReading, any Error>>,
        revision: UInt64
    ) async {
        switch observed {
        case let .value(.success(reading)):
            availability = .ready
            // The switch owns the state while it applies a change; its answer is adopted then.
            guard pendingEnabled == nil else { return }
            await adopt(reading, revision: revision)
        case let .value(.failure(error)):
            // A reading that fails is a fact about the device now; the next reading may bring it back.
            availability = Self.unavailability(error) ?? .failed(PresentationError.map(error))
            isQuickNavOn = false
            await stopFollowing()
        case let .stale(error):
            Self.logger.debug("screen_reader_state_stale error=\(error: error)")
        case .current, .gap:
            break
        }
    }

    private func adopt(_ reading: DesktopScreenReaderReading, revision: UInt64) async {
        let state = reading.state
        if state != self.state { lastCommandHadNoEffect = false }
        if state.enabled != self.state?.enabled { onEnabledChange?() }
        self.state = state
        // The slider owns the rate while a released value applies; the newest reading waits for it.
        if pendingSpeechRate == nil {
            speechRate = reading.speechRate
        } else {
            observedSpeechRateDuringWrite = .some(reading.speechRate)
        }
        if pendingCaptionPanel == nil { captionPanel = reading.captionPanel }
        if state.enabled {
            await startFollowing(revision: revision)
        } else {
            isQuickNavOn = false
            await stopFollowing()
        }
    }

    /// Speech from now on: older phrases belong to before the reader was followed.
    private func startFollowing(revision: UInt64) async {
        guard isShown, speechTask == nil, cursorTask == nil, readsSpeech || readsCursor else { return }
        resetSpeechMarks()
        let followSpeech = readsSpeech
        let followCursor = readsCursor
        let speech = followSpeech ? await service.observeScreenReaderSpeech(deviceID: deviceID) : nil
        let cursor = followCursor ? await service.observeScreenReaderCursor(deviceID: deviceID) : nil
        guard revision == lifecycleRevision, isShown, isEnabled, speechTask == nil, cursorTask == nil else { return }
        if let speech {
            speechTask = speechFollowing(speech, revision: revision)
        }
        if let cursor {
            cursorTask = cursorFollowing(cursor, revision: revision)
        }
    }

    private func speechFollowing(
        _ speech: AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error>,
        revision: UInt64
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await observed in speech {
                    guard let self, revision == self.lifecycleRevision else { return }
                    switch observed {
                    case let .value(utterance):
                        self.speechFollowError = nil
                        self.append([utterance], fromTopic: true)
                    case .gap: Self.logger.debug("screen_reader_speech_gap")
                    case .stale, .current: break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug("screen_reader_speech_follow_ended error=\(error: error)")
                guard let self, revision == self.lifecycleRevision else { return }
                self.speechFollowError = PresentationError.map(error)
            }
        }
    }

    private func cursorFollowing(
        _ cursor: AsyncThrowingStream<DesktopObserved<Result<ScreenReaderCursor?, any Error>>, any Error>,
        revision: UInt64
    ) -> Task<Void, Never> {
        Task { [weak self] in
            do {
                for try await observed in cursor {
                    guard let self, revision == self.lifecycleRevision else { return }
                    switch observed {
                    case let .value(.success(cursor)):
                        self.cursorFollowError = nil
                        await self.updateCursor(cursor, revision: revision)
                    case let .value(.failure(error)):
                        // Off, or the reader moving between states: no cursor to show now.
                        Self.logger.debug("screen_reader_cursor_unavailable error=\(error: error)")
                        await self.updateCursor(nil, revision: revision)
                    case .gap, .stale, .current: break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug("screen_reader_cursor_follow_ended error=\(error: error)")
                guard let self, revision == self.lifecycleRevision else { return }
                self.cursorFollowError = PresentationError.map(error)
            }
        }
    }

    private func stopFollowingState() async {
        let task = stateTask
        stateTask = nil
        task?.cancel()
        await task?.value
    }

    private func stopFollowing() async {
        let speech = speechTask
        let cursor = cursorTask
        speechTask = nil
        cursorTask = nil
        speech?.cancel()
        cursor?.cancel()
        await speech?.value
        await cursor?.value
        self.cursor = nil
        cursorNode = nil
        speechFollowError = nil
        cursorFollowError = nil
        resetSpeechMarks()
    }

    private func resetSpeechMarks() {
        discardPendingSpeech()
        journalID &+= 1
        speechMark = nil
        lastTopicPhrase = nil
    }

    private func discardPendingSpeech() {
        pendingSpeech.removeAll()
        readAgainThrough = nil
        speechRead?.cancel()
    }

    private func append(_ utterances: [ScreenReaderUtterance], fromTopic: Bool = false) {
        if fromTopic, let last = utterances.last {
            if let previous = lastTopicPhrase,
               last.mark < previous.mark || (last.mark == previous.mark && !last.samePhrase(as: previous)) {
                Self.logger.debug(
                    "screen_reader_speech_journal_restarted mark=\(last.mark, privacy: .public) previous=\(previous.mark, privacy: .public)"
                )
                resetSpeechMarks()
            }
            lastTopicPhrase = last
        }
        let previousMark = speechMark
        for utterance in utterances {
            if let speechMark, utterance.mark <= speechMark {
                settle(utterance)
                continue
            }
            // Newest first: a phrase of the newest row's group joins it.
            if speechMark != nil, let group = utterance.group, var newest = speech.first, newest.group == group {
                newest.phrases.append(utterance.text)
                newest.interrupted = newest.interrupted || utterance.interrupted == true
                speech[0] = newest
            } else {
                speech.insert(
                    ScreenReaderSpeechEntry(
                        id: "s\(journalID)-\(utterance.mark)",
                        group: utterance.group,
                        phrases: [utterance.text],
                        timestamp: utterance.timestamp,
                        origin: utterance.origin,
                        interrupted: utterance.interrupted == true
                    ),
                    at: 0
                )
            }
            speechMark = utterance.mark
            if utterance.interrupted == nil, utterance.endedAt == nil {
                pendingSpeech[utterance.mark] = PendingPhrase(rowID: speech[0].id, phrase: utterance)
            }
            // Bound both local state and the portion of the journal a follow-up read can request.
            pendingSpeech = pendingSpeech.filter { utterance.mark - $0.key < 16 }
        }
        if speech.count > Self.speechLimit { speech.removeLast(speech.count - Self.speechLimit) }
        // Prefer the command's own result while it is on the way.
        if let previousMark, !fromTopic || (runningCommand == nil && speechMark != previousMark) {
            readPendingSpeech(through: previousMark)
        }
    }

    private func settle(_ update: ScreenReaderUtterance) {
        guard let pending = pendingSpeech[update.mark],
              pending.phrase.samePhrase(as: update, acrossTransports: true),
              update.interrupted != nil || update.endedAt != nil else { return }
        pendingSpeech[update.mark] = nil
        if update.interrupted == true, let index = speech.firstIndex(where: { $0.id == pending.rowID }) {
            speech[index].interrupted = true
        }
    }

    /// The speech topic publishes a phrase once. Its final timing can come later, when the
    /// next phrase cuts it short. Both readers can publish before playback starts.
    private func readPendingSpeech(through mark: UInt64) {
        guard let oldest = pendingSpeech.keys.min(), oldest <= mark else { return }
        if speechRead != nil {
            readAgainThrough = mark
            return
        }
        speechRead = Task { [weak self, service, deviceID] in
            defer { self?.speechReadFinished() }
            guard !Task.isCancelled else { return }
            do {
                let reading = try await service.readScreenReader(
                    deviceID: deviceID, .speech, since: oldest > 0 ? oldest - 1 : nil
                )
                guard !Task.isCancelled else { return }
                for update in reading.utterances ?? [] { self?.settle(update) }
            } catch {
                Self.logger.debug("screen_reader_speech_timing_unavailable error=\(error: error)")
            }
        }
    }

    private func speechReadFinished() {
        speechRead = nil
        if let mark = readAgainThrough {
            readAgainThrough = nil
            readPendingSpeech(through: mark)
        }
    }

    private func updateCursor(_ cursor: ScreenReaderCursor?, revision: UInt64) async {
        // VoiceOver says its rotor option with the cursor; TalkBack only when it changes.
        if let rotor = cursor?.rotor { rotorOption = rotor }
        guard isShown else { return }
        let changed = cursor?.elementID != self.cursor?.elementID
        self.cursor = cursor
        guard changed else { return }
        cursorNode = nil
        guard let index = cursor?.elementID.flatMap(Self.nodeIndex) else { return }
        do {
            // Every layer: the reader's cursor can sit on the keyboard, the status bar or past the
            // screen, which the lean tree leaves out.
            let observation = try await service.captureAccessibilityObservation(
                deviceID: deviceID,
                include: Set(AccessibilityTreeLayer.allCases)
            )
            guard revision == lifecycleRevision, self.cursor?.elementID == cursor?.elementID else { return }
            cursorNode = observation.nodes.first { $0.index == index }
        } catch {
            Self.logger.debug("screen_reader_cursor_node_failed error=\(error: error)")
        }
    }

    /// `e12` is node 12 of the accessibility tree.
    nonisolated static func nodeIndex(_ elementID: String) -> Int? {
        guard elementID.hasPrefix("e") else { return nil }
        return Int(elementID.dropFirst())
    }

    /// A refusal that is a fact about the device, not a failure: no reader on it (the provider says
    /// `reason` `talkback_not_installed`), or none Trail drives yet (any other capability refusal).
    nonisolated static func unavailability(_ error: any Error) -> Availability? {
        guard let error = error as? TrailClientError, error.code == .capabilityUnavailable else { return nil }
        let reason = error.details.first { $0.key == "reason" }?.value
        return reason == "talkback_not_installed" ? .noReader : .unsupported
    }
}
