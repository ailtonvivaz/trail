import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Screen Reader controller")
struct ScreenReaderControllerTests {
    @MainActor
    @Test("An app reader ignores unsupported commands even from a keyboard shortcut")
    func simulatedReaderCommands() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .simulated, touchReachesReader: false))
        let controller = ScreenReaderController(deviceID: "android-instance:example", isInstance: true, service: service)
        controller.setOperations(["command.first", "command.next", "command.activate", "cursor.read"])
        await controller.activate()
        #expect(await eventually { controller.isEnabled })
        #expect(controller.supports(.first))
        #expect(!controller.supports(.rotorDown))
        #expect(!controller.supportsCursorMove)
        #expect(InspectorTool.screenReader.localizedTitle(platform: .android, isInstance: true).key == "instance.reader.title")
        controller.perform(.first)
        controller.perform(.rotorDown)
        controller.perform(.longPress)
        controller.perform(.activate)
        #expect(await eventually { controller.runningCommand == nil })
        #expect(await service.snapshot().commands == [.first, .activate])
        await controller.stop()
    }

    @MainActor
    @Test("A command receipt can mark a phrase already shown by the speech topic as interrupted")
    func interruptedReceipt() async throws {
        let phrase = UtterancePayload(text: "Save", timestamp: .now, mark: 5, group: "g1", interrupted: nil)
        var cut = phrase
        cut.interrupted = true
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .voiceOver),
            commandResult: try decodeCommandResult(command: .next, utterances: [cut])
        )
        let controller = ScreenReaderController(deviceID: "ios:sim-1", service: service)
        await controller.activate()
        #expect(await eventually { await service.snapshot().speechSubscriptions == 1 })
        try await service.say(phrase)
        #expect(await eventually { controller.speech.first?.interrupted == false })
        controller.perform(.next)
        #expect(await eventually { controller.runningCommand == nil })
        #expect(controller.speech.map(\.phrases) == [["Save"]])
        #expect(controller.speech.map(\.interrupted) == [true])
        #expect(await service.speechReads == [])
        await controller.stop()
    }

    @MainActor
    @Test("The next group settles a cut even when only the topic has milliseconds",
          arguments: [ScreenReaderKind.voiceOver, .talkBack], [true, false])
    func interruptedGroup(reader: ScreenReaderKind, playing: Bool) async throws {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: reader))
        let controller = ScreenReaderController(deviceID: "example", service: service)
        await controller.activate()
        #expect(await eventually { await service.snapshot().speechSubscriptions == 1 })
        let label = UtterancePayload(text: "Save", timestamp: .now, mark: 4, group: "g1", interrupted: false)
        let role = UtterancePayload(
            text: "Button", timestamp: Date(timeIntervalSince1970: 1_700_000_000.958),
            mark: 5, group: "g1", interrupted: nil, startedAt: playing ? .now : nil
        )
        var cut = role
        cut.interrupted = true
        let next = UtterancePayload(text: "Cancel", timestamp: .now, mark: 6, group: "g2", interrupted: false)
        try await service.say(label)
        try await service.say(role)
        #expect(await eventually { controller.speech.first?.phrases == ["Save", "Button"] })
        await service.setJournal([cut, next])
        try await service.say(next)
        #expect(await eventually { controller.speech.last?.interrupted == true })
        #expect(controller.speech.map(\.phrases) == [["Cancel"], ["Save", "Button"]])
        #expect(controller.speech.map(\.interrupted) == [false, true])
        #expect(await service.speechReads == [4])
        await controller.stop()
    }

    @MainActor
    @Test("A restarted reader can reuse a mark and a group without changing the earlier row",
          arguments: ["First", "Second"])
    func restartedSpeech(newText: String) async throws {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .talkBack))
        let controller = ScreenReaderController(deviceID: "android:example", service: service)
        await controller.activate()
        #expect(await eventually { await service.snapshot().speechSubscriptions == 1 })
        let time = Date(timeIntervalSince1970: 1_700_000_000.125)
        let old = UtterancePayload(text: "First", timestamp: time, mark: 1, group: "g1", interrupted: nil)
        try await service.say(old)
        #expect(await eventually { controller.speech.count == 1 })
        try await service.say(.init(
            text: newText, timestamp: time.addingTimeInterval(0.5), mark: 1, group: "g1", interrupted: true
        ))
        #expect(await eventually { controller.speech.count == 2 })
        #expect(controller.speech.map(\.phrases) == [[newText], ["First"]])
        #expect(controller.speech.map(\.interrupted) == [true, false])
        #expect(Set(controller.speech.map(\.id)).count == 2)
        await controller.stop()
    }

    @MainActor
    // Next pressed while VoiceOver still read a long phrase waited for the first receipt, and an activation
    // pressed then was dropped: a person's swipe interrupts the reader at once.
    @Test("Every click reaches the reader in order without waiting for the last one's speech")
    func clicksDuringSpeech() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .voiceOver))
        let controller = ScreenReaderController(deviceID: "ios:sim-1", service: service)
        await controller.activate()
        #expect(await eventually { controller.isEnabled })

        // No suspension between clicks: the task collecting the first receipt has not run.
        controller.perform(.first)
        controller.perform(.next)
        controller.perform(.previous)
        controller.perform(.activate)
        #expect(await eventually { controller.runningCommand == nil })
        #expect(await service.snapshot().commands == [.first, .next, .previous, .activate])
        await controller.stop()
    }

    @MainActor
    @Test("A failed command does not hold back the next")
    func commandAfterFailure() async {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .talkBack),
            commandError: CancellationError()
        )
        let controller = ScreenReaderController(deviceID: "android:example", service: service)
        await controller.activate()
        #expect(await eventually { controller.isEnabled })
        controller.perform(.next)
        controller.perform(.previous)
        #expect(await eventually { controller.runningCommand == nil })
        #expect(await service.snapshot().commands == [.next, .previous])
        await controller.stop()
    }

    @MainActor
    @Test("A physical iPhone follows speech and cursor like any device and keeps its receipt's phrases")
    func physicalIPhoneFollowsSpeechAndCursor() async throws {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .voiceOver),
            commandResult: try decodeCommandResult(
                command: .next,
                utterances: [UtterancePayload(text: "Inbox", timestamp: .now, mark: 3, group: nil, interrupted: nil)]
            )
        )
        let controller = ScreenReaderController(deviceID: "ios-device:00008150-001", service: service)

        await controller.activate()
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return snapshot.speechSubscriptions == 1 && snapshot.cursorSubscriptions == 1
        })

        controller.perform(.next)
        #expect(await eventually { controller.runningCommand == nil && controller.speech.count == 1 })
        #expect(controller.speech.map(\.phrases) == [["Inbox"]])
        #expect(controller.lastError == nil)

        await controller.stop()
    }

    @MainActor
    @Test("A read the daemon does not report ready is not followed; the other still is")
    func notReadyReadsAreNotFollowed() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .voiceOver))
        let controller = ScreenReaderController(deviceID: "android:example", service: service)
        await controller.setReadable(speech: false, cursor: true)

        await controller.activate()
        #expect(await eventually { await service.snapshot().cursorSubscriptions == 1 })
        #expect(await service.snapshot().speechSubscriptions == 0)

        await controller.setReadable(speech: true, cursor: false)
        #expect(await eventually { await service.snapshot().speechSubscriptions == 1 })
        #expect(await service.snapshot().cursorSubscriptions == 1)

        await controller.stop()
    }

    @MainActor
    @Test("A speech stream that fails shows its error instead of an empty list, and a phrase clears it")
    func speechStreamFailureIsShown() async throws {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .voiceOver))
        let controller = ScreenReaderController(deviceID: "ios-device:1", service: service)

        await controller.activate()
        #expect(await eventually { await service.snapshot().speechSubscriptions == 1 })
        await service.failSpeech(TrailClientError(code: .timeout, message: "Timed out"))
        #expect(await eventually { controller.followError?.technicalCode == "timeout" })
        #expect(controller.speech.isEmpty)

        await controller.stop()
        #expect(controller.followError == nil)
    }

    @MainActor
    @Test("Physical iPhone surfaces command errors on lastError")
    func physicalIPhoneSurfacesCommandError() async {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .voiceOver),
            commandError: TrailClientError(code: .timeout, message: "Timed out")
        )
        let controller = ScreenReaderController(
            deviceID: "ios-device:00008150-001",
            service: service
        )

        await controller.activate()
        #expect(await eventually { controller.availability == .ready && controller.isEnabled })

        controller.perform(.magicTap)
        #expect(await eventually { controller.lastError != nil && controller.runningCommand == nil })
        #expect(controller.lastError?.technicalCode == "timeout")

        await controller.stop()
    }

    @MainActor
    @Test("Simulator observes speech and cursor and adopts command utterances")
    func simulatorObservesSpeechAndCursor() async throws {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .voiceOver),
            commandResult: try decodeCommandResult(
                command: .rotorNext,
                utterances: [
                    UtterancePayload(
                        text: "Headings",
                        timestamp: .now,
                        mark: 1,
                        group: "g1",
                        interrupted: false
                    ),
                ]
            )
        )
        let controller = ScreenReaderController(
            deviceID: "ios:sim-1",
            service: service
        )

        await controller.activate()
        #expect(await eventually {
            let snapshot = await service.snapshot()
            return snapshot.speechSubscriptions == 1 && snapshot.cursorSubscriptions == 1
        })

        controller.perform(.rotorNext)
        #expect(await eventually {
            controller.rotorOption == "Headings" && controller.runningCommand == nil
        })
        #expect(controller.lastError == nil)
        #expect(controller.speech.count == 1)

        await controller.stop()
    }

    @MainActor
    @Test("Speech rate comes with the reading, is written in the reader's scale and clamped to its range")
    func speechRateReadAndWritten() async {
        let rate = ScreenReaderSpeechRate(value: 50, scale: .percent, minimum: 0, maximum: 100, step: 5, defaultValue: 50)
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: false, reader: .voiceOver),
            speechRate: rate
        )
        let controller = ScreenReaderController(deviceID: "ios:sim-1", service: service)

        await controller.activate()
        #expect(await eventually { controller.speechRate == rate })

        controller.setSpeechRate(70)
        #expect(await eventually { controller.pendingSpeechRate == nil && controller.speechRate?.value == 70 })
        controller.setSpeechRate(140)
        #expect(await eventually { controller.pendingSpeechRate == nil && controller.speechRate?.value == 100 })
        #expect(await service.snapshot().speechRateWrites == [70, 100])
        #expect(controller.lastError == nil)

        await controller.stop()
    }

    @MainActor
    @Test("A failed write leaves the slider on the device's rate and says why")
    func failedSpeechRateWrite() async {
        let rate = ScreenReaderSpeechRate(value: 1, scale: .multiplier, minimum: 0.1, maximum: 6, step: 0.1, defaultValue: 1)
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .talkBack),
            speechRate: rate,
            speechRateError: TrailClientError(code: .timeout, message: "Timed out")
        )
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)

        await controller.activate()
        #expect(await eventually { controller.speechRate == rate })
        controller.setSpeechRate(2)
        #expect(await eventually { controller.pendingSpeechRate == nil && controller.lastError != nil })
        #expect(controller.speechRate == rate)

        await controller.stop()
    }

    @MainActor
    @Test("A device without a speech rate offers none to write")
    func noSpeechRate() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .voiceOver))
        let controller = ScreenReaderController(deviceID: "ios-device:1", service: service)

        await controller.activate()
        #expect(await eventually { controller.availability == .ready })
        controller.setSpeechRate(60)
        #expect(controller.pendingSpeechRate == nil)
        #expect(await service.snapshot().speechRateWrites.isEmpty)

        await controller.stop()
    }

    @MainActor
    @Test("The caption panel comes with the reading and is shown and hidden on the device")
    func captionPanelReadAndWritten() async {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .voiceOver),
            captionPanel: false
        )
        let controller = ScreenReaderController(deviceID: "ios:sim-1", service: service)

        await controller.activate()
        #expect(await eventually { controller.captionPanel == false })
        controller.setCaptionPanel(true)
        #expect(controller.pendingCaptionPanel == true)
        #expect(await eventually { controller.pendingCaptionPanel == nil && controller.captionPanel == true })
        #expect(await service.snapshot().captionPanelWrites == [true])
        #expect(controller.lastError == nil)

        await controller.stop()
    }

    @MainActor
    @Test("A device without a caption panel offers none to write")
    func noCaptionPanel() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .talkBack))
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)

        await controller.activate()
        #expect(await eventually { controller.availability == .ready })
        #expect(controller.captionPanel == nil)
        controller.setCaptionPanel(true)
        #expect(controller.pendingCaptionPanel == nil)
        #expect(await service.snapshot().captionPanelWrites.isEmpty)

        await controller.stop()
    }

    @MainActor
    @Test("With the tool closed only the state is followed, commands go out and a failure goes to the window")
    func shortcutsWithToolClosed() async {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .talkBack),
            commandError: TrailClientError(code: .timeout, message: "Timed out")
        )
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)
        var hidden: [String] = []
        controller.onHiddenError = { hidden.append($0.technicalCode) }

        await controller.followState()
        #expect(await eventually { controller.isEnabled })
        controller.perform(.next)
        #expect(await eventually { controller.runningCommand == nil })

        #expect(hidden == ["timeout"])
        #expect(controller.lastError == nil)
        let snapshot = await service.snapshot()
        #expect(snapshot.commands == [.next])
        #expect(snapshot.speechSubscriptions == 0)
        #expect(snapshot.cursorSubscriptions == 0)
        await controller.stop()
    }

    @MainActor
    @Test("Speak Item moves the cursor to the element it is on")
    func speakItemMovesToCurrentElement() async {
        let service = ScreenReaderServiceSpy(
            state: ScreenReaderState(enabled: true, reader: .talkBack),
            cursorElementID: "e7"
        )
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)
        await controller.followState()
        #expect(await eventually { controller.isEnabled })

        controller.speakItem()

        #expect(await eventually { await service.cursorMoves == [.element(id: "e7")] })
        await controller.stop()
    }

    @MainActor
    @Test("Each rate shortcut moves a tenth of the range, on from the rate still being written")
    func speechRateSteps() async {
        let rate = ScreenReaderSpeechRate(value: 50, scale: .percent, minimum: 0, maximum: 100, step: 5, defaultValue: 50)
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .voiceOver), speechRate: rate)
        let controller = ScreenReaderController(deviceID: "ios:sim-1", service: service)
        await controller.followState()
        #expect(await eventually { controller.speechRate == rate })

        controller.stepSpeechRate(up: true)
        controller.stepSpeechRate(up: true)
        #expect(controller.pendingSpeechRate == 70)
        #expect(await eventually { controller.pendingSpeechRate == nil && controller.speechRate?.value == 70 })
        controller.stepSpeechRate(up: false)
        #expect(await eventually { controller.pendingSpeechRate == nil && controller.speechRate?.value == 60 })
        await controller.stop()
    }

    @MainActor
    @Test("Quick Nav needs the reader on and goes off with it")
    func quickNavFollowsReader() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: false, reader: .talkBack))
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)
        await controller.followState()
        #expect(await eventually { controller.availability == .ready })
        controller.setQuickNav(true)
        #expect(!controller.isQuickNavOn)

        controller.setEnabled(true)
        #expect(controller.pendingEnabled == true)
        #expect(await eventually { controller.isEnabled && controller.pendingEnabled == nil })
        controller.setQuickNav(true)
        #expect(controller.isQuickNavOn)

        controller.setEnabled(false)
        #expect(await eventually { !controller.isEnabled && controller.pendingEnabled == nil })
        #expect(!controller.isQuickNavOn)
        await controller.stop()
    }

    @MainActor
    @Test("A device that goes away with its reader on takes no more commands")
    func stoppedDeviceTakesNoCommands() async {
        let service = ScreenReaderServiceSpy(state: ScreenReaderState(enabled: true, reader: .talkBack))
        let controller = ScreenReaderController(deviceID: "android-emulator:a", service: service)
        await controller.followState()
        #expect(await eventually { controller.isEnabled })

        await controller.stop()
        controller.setQuickNav(true)
        controller.perform(.next)

        #expect(!controller.isEnabled)
        #expect(!controller.isQuickNavOn)
        #expect(controller.runningCommand == nil)
    }
}

private actor ScreenReaderServiceSpy: DesktopScreenReaderServicing, DesktopAccessibilityServicing {
    struct Snapshot: Sendable {
        let speechSubscriptions: Int
        let cursorSubscriptions: Int
        let commands: [ScreenReaderCommand]
        let accessibilityCaptures: Int
        let speechRateWrites: [Double]
        let captionPanelWrites: [Bool]
    }

    private var state: ScreenReaderState
    private let cursorElementID: String?
    private(set) var cursorMoves: [ScreenReaderCursorTarget] = []
    private var speechRate: ScreenReaderSpeechRate?
    private var speechRateWrites: [Double] = []
    private var captionPanel: Bool?
    private var captionPanelWrites: [Bool] = []
    private let speechRateError: (any Error)?
    private let commandResult: ScreenReaderCommandResult?
    private let commandError: (any Error)?
    private var speechSubscriptions = 0
    private var speechStream: AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error>.Continuation?
    private var journal: [UtterancePayload] = []
    private(set) var speechReads: [UInt64?] = []
    private var cursorSubscriptions = 0
    private var commands: [ScreenReaderCommand] = []
    private var accessibilityCaptures = 0

    init(
        state: ScreenReaderState,
        speechRate: ScreenReaderSpeechRate? = nil,
        speechRateError: (any Error)? = nil,
        captionPanel: Bool? = nil,
        cursorElementID: String? = nil,
        commandResult: ScreenReaderCommandResult? = nil,
        commandError: (any Error)? = nil
    ) {
        self.state = state
        self.cursorElementID = cursorElementID
        self.speechRate = speechRate
        self.speechRateError = speechRateError
        self.captionPanel = captionPanel
        self.commandResult = commandResult
        self.commandError = commandError
    }

    func screenReaderState(deviceID: String, enabled: Bool?) async throws -> DesktopScreenReaderReading {
        if let enabled { state = ScreenReaderState(enabled: enabled, reader: state.reader) }
        return DesktopScreenReaderReading(state: state, speechRate: speechRate, captionPanel: captionPanel)
    }

    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> DesktopScreenReaderReading {
        speechRateWrites.append(value)
        if let speechRateError { throw speechRateError }
        speechRate = speechRate?.with(value)
        return DesktopScreenReaderReading(state: state, speechRate: speechRate, captionPanel: captionPanel)
    }

    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> DesktopScreenReaderReading {
        captionPanelWrites.append(shown)
        captionPanel = shown
        return DesktopScreenReaderReading(state: state, speechRate: speechRate, captionPanel: captionPanel)
    }

    func performScreenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult {
        commands.append(command)
        if let commandError {
            throw commandError
        }
        if let commandResult {
            return commandResult
        }
        return try decodeCommandResult(command: command)
    }

    func moveScreenReaderCursor(
        deviceID: String,
        to target: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult {
        cursorMoves.append(target)
        return try decodeCommandResult(command: .next)
    }

    func observeScreenReader(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopScreenReaderReading, any Error>>, any Error> {
        let reading = DesktopScreenReaderReading(state: state, speechRate: speechRate, captionPanel: captionPanel)
        return AsyncThrowingStream { continuation in
            continuation.yield(.value(.success(reading)))
        }
    }

    func observeScreenReaderCursor(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<ScreenReaderCursor?, any Error>>, any Error> {
        cursorSubscriptions += 1
        return AsyncThrowingStream { _ in }
    }

    func observeScreenReaderSpeech(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error> {
        speechSubscriptions += 1
        let (stream, continuation) = AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error>.makeStream()
        speechStream = continuation
        return stream
    }

    func say(_ phrase: UtterancePayload) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        let utterance = try decoder.decode(ScreenReaderUtterance.self, from: encoder.encode(phrase))
        speechStream?.yield(.value(utterance))
    }

    func failSpeech(_ error: any Error) {
        speechStream?.finish(throwing: error)
    }

    func setJournal(_ phrases: [UtterancePayload]) {
        journal = phrases
    }

    func readScreenReader(
        deviceID: String, _ read: ScreenReaderReadKind, since: UInt64?
    ) async throws -> ScreenReaderReadResult {
        struct Response: Encodable {
            let deviceId: String
            let sessionId = "session-1"
            let generation = 1
            let read: ScreenReaderReadKind
            let cursor: [String: String]?
            let utterances: [UtterancePayload]
            let metadata = ResponseMetadata(protocolVersion: TrailProtocolVersion(major: 0, minor: 1), correlationID: "c1")
        }
        if read == .speech { speechReads.append(since) }
        let response = Response(
            deviceId: deviceID, read: read, cursor: cursorElementID.map { ["elementId": $0] },
            utterances: journal.filter { $0.mark > (since ?? 0) }
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ScreenReaderReadResult.self, from: encoder.encode(response))
    }

    func accessibilityCapability(deviceID: String) async throws -> DesktopAccessibilityCapability {
        let unavailable = DesktopToolOperationAvailability(status: .unavailable, diagnostic: nil)
        return DesktopAccessibilityCapability(
            tree: unavailable,
            hitTest: unavailable,
            settingsRead: unavailable,
            settingsSet: unavailable,
            settingsRestore: unavailable
        )
    }

    func observeAccessibilityTree(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func captureAccessibilityObservation(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> DesktopAccessibilityObservation {
        accessibilityCaptures += 1
        throw TrailClientError(code: .capabilityUnavailable, message: "No tree")
    }

    func accessibilitySettings(deviceID: String) async throws -> DesktopAccessibilitySettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "No settings")
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: DesktopAccessibilitySettingKey,
        value: String
    ) async throws -> DesktopAccessibilitySettingMutation {
        throw TrailClientError(code: .capabilityUnavailable, message: "No settings")
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: DesktopAccessibilitySettings
    ) async throws -> DesktopAccessibilitySettings {
        throw TrailClientError(code: .capabilityUnavailable, message: "No settings")
    }

    func restartAccessibilityService(deviceID: String) async throws -> Bool {
        throw TrailClientError(code: .capabilityUnavailable, message: "No restart")
    }

    func snapshot() -> Snapshot {
        Snapshot(
            speechSubscriptions: speechSubscriptions,
            cursorSubscriptions: cursorSubscriptions,
            commands: commands,
            accessibilityCaptures: accessibilityCaptures,
            speechRateWrites: speechRateWrites,
            captionPanelWrites: captionPanelWrites
        )
    }
}

private struct UtterancePayload: Encodable, Sendable {
    let text: String
    let timestamp: Date
    let mark: UInt64
    let group: String?
    var interrupted: Bool?
    var startedAt: Date? = nil
}

private func decodeCommandResult(
    command: ScreenReaderCommand,
    utterances: [UtterancePayload] = []
) throws -> ScreenReaderCommandResult {
    struct Payload: Encodable {
        let deviceId: String
        let sessionId: String
        let generation: UInt64
        let command: ScreenReaderCommand
        let path: ScreenReaderCommandPath
        let cursor: ScreenReaderCursor?
        let utterances: [UtterancePayload]
        let elapsedMs: Double
        let metadata: ResponseMetadata
    }

    let payload = Payload(
        deviceId: "device-1",
        sessionId: "session-1",
        generation: 1,
        command: command,
        path: .gesture,
        cursor: nil,
        utterances: utterances,
        elapsedMs: 12,
        metadata: ResponseMetadata(protocolVersion: TrailProtocolVersion(major: 0, minor: 1), correlationID: "c1")
    )
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(ScreenReaderCommandResult.self, from: try encoder.encode(payload))
}

@MainActor
private func eventually(
    attempts: Int = 20_000,
    _ predicate: @MainActor () async -> Bool
) async -> Bool {
    for _ in 0..<attempts {
        if await predicate() { return true }
        await Task.yield()
    }
    return false
}
