import Foundation
import Synchronization
import Testing
import TrailRuntime
import TrailRuntimeTestSupport
@testable import TrailTools

@Suite("Trail Tools Screen Reader")
struct ScreenReaderToolTests {
    @Test("Phase-one command family is stable (D14)")
    func stableCommandFamily() {
        #expect(
            ScreenReaderCommand.allCases.map(\.rawValue) == [
                "next", "previous", "first", "last", "activate", "longPress",
                "rotorNext", "rotorPrevious", "rotorDown", "rotorUp",
                "scrollUp", "scrollDown", "scrollLeft", "scrollRight",
                "escape", "magicTap",
            ]
        )
        #expect(ScreenReaderKind.allCases.map(\.rawValue) == ["voiceOver", "talkBack"])
    }

    @Test("Command operations round-trip through their identifiers")
    func commandOperationIdentifiers() {
        for command in ScreenReaderCommand.allCases {
            let id = ScreenReaderOperation.command(command)
            #expect(id == "command.\(command.rawValue)")
            #expect(ScreenReaderOperation.command(named: id) == command)
        }
        #expect(ScreenReaderOperation.command(named: "command.readFromTop") == nil)
        #expect(ScreenReaderOperation.command(named: ScreenReaderOperation.cursorMove) == nil)
    }

    @Test("Cursor targets encode with an explicit kind")
    func cursorTargetCoding() throws {
        let element = ScreenReaderCursorTarget.element(id: "accessibility.announce.now")
        let point = ScreenReaderCursorTarget.point(try NormalizedPoint(x: 0.25, y: 0.75))
        for target in [element, point] {
            let data = try JSONEncoder().encode(target)
            #expect(try JSONDecoder().decode(ScreenReaderCursorTarget.self, from: data) == target)
        }
        let object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(element)) as? [String: Any]
        )
        #expect(object["kind"] as? String == "element")
        #expect(object["elementID"] as? String == "accessibility.announce.now")

        let empty = Data(#"{"kind":"element","elementID":""}"#.utf8)
        #expect(throws: TrailError.self) {
            try JSONDecoder().decode(ScreenReaderCursorTarget.self, from: empty)
        }
    }

    @Test("Speech marks encode as plain numbers and omit unknown fields")
    func utteranceCoding() throws {
        let utterance = ScreenReaderUtterance(
            text: "Trail announcement: saved",
            timestamp: Date(timeIntervalSince1970: 1_000),
            mark: ScreenReaderSpeechMark(7),
            group: "talkback_3"
        )
        let data = try JSONEncoder().encode(utterance)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["mark"] as? Int == 7)
        #expect(object["group"] as? String == "talkback_3")
        #expect(object["interrupted"] == nil)
        #expect(object["origin"] == nil)
        #expect(try JSONDecoder().decode(ScreenReaderUtterance.self, from: data) == utterance)

        let withOrigin = ScreenReaderUtterance(
            text: "saved", timestamp: Date(timeIntervalSince1970: 1_000), mark: ScreenReaderSpeechMark(8),
            origin: .announcement
        )
        let originData = try JSONEncoder().encode(withOrigin)
        let originObject = try #require(JSONSerialization.jsonObject(with: originData) as? [String: Any])
        #expect(originObject["origin"] as? String == "announcement")
        #expect(try JSONDecoder().decode(ScreenReaderUtterance.self, from: originData) == withOrigin)
    }

    @Test("Commands run as ordered mutations and return a receipt with Session identity")
    func commandReceipt() async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-command")
        let provider = FakeScreenReaderProvider()
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("sr-command")
        ) { access in
            let receipt = try await toolbox.performScreenReaderCommand(.next, using: access)
            #expect(receipt.deviceID == access.deviceID)
            #expect(receipt.sessionID == access.sessionID)
            #expect(receipt.generation == access.generation)
            return receipt
        }

        #expect(result.command == .next)
        #expect(result.path == .readerCommand)
        #expect(result.cursor?.label == "Announce now")
        #expect(result.utterances.map(\.text) == ["Announce now, button"])
        #expect(result.elapsedMilliseconds >= 0)
        #expect(provider.calls() == ["command.next"])
    }

    // On the Desktop, Next pressed while VoiceOver still read a long phrase waited until it went quiet: the
    // command's wait for speech held the device's order, so the next command and every touch waited behind it.
    @Test("Waiting for the reader's speech does not hold the device: the next action runs meanwhile", .timeLimit(.minutes(1)))
    func receiptWaitsOutsideOrder() async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-overlap")
        let (waiting, waitingSignal) = AsyncStream<Void>.makeStream()
        let (released, release) = AsyncStream<Void>.makeStream()
        let provider = FakeScreenReaderProvider(receiptWait: {
            waitingSignal.yield()
            for await _ in released { return }
        })
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("sr-overlap")
        ) { access in
            async let receipt = toolbox.performScreenReaderCommand(.next, using: access)
            for await _ in waiting { break }
            _ = try await access.performOrderedMutation(label: "test.next.action") {}
            release.yield()
            return try await receipt
        }

        #expect(result.utterances.map(\.text) == ["Announce now, button"])
    }

    @Test("A cursor move returns a receipt without a command")
    func cursorMoveReceipt() async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-move")
        let provider = FakeScreenReaderProvider()
        let toolbox = try TrailToolbox(providers: [provider])

        let result = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("sr-move")
        ) { access in
            try await toolbox.moveScreenReaderCursor(to: .element(id: "a.b"), using: access)
        }

        #expect(result.command == nil)
        #expect(provider.calls() == ["cursor.move"])
    }

    @Test("Turning the reader on fails when the device does not confirm it")
    func unconfirmedEnable() async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-enable")
        let toolbox = try TrailToolbox(providers: [FakeScreenReaderProvider(confirmsEnable: false)])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("sr-enable")
            ) { access in
                try await toolbox.setScreenReaderEnabled(true, using: access)
            }
        }

        #expect(error.code == .actionOutcomeUnknown)
    }

    @Test(
        "Speech reads reject marks that repeat or skip phrases",
        arguments: [
            (marks: [UInt64](), since: UInt64?(5), next: UInt64(5), valid: true),
            (marks: [6, 7], since: UInt64?(5), next: UInt64(8), valid: true),
            (marks: [5], since: UInt64?(5), next: UInt64(6), valid: false),
            (marks: [7, 6], since: UInt64?.none, next: UInt64(8), valid: false),
            (marks: [6], since: UInt64?(5), next: UInt64(6), valid: true),
            (marks: [6, 7], since: UInt64?(5), next: UInt64(6), valid: false),
            // The journal started over (its Runner was replaced) and is read from there on.
            (marks: [], since: UInt64?(5), next: UInt64(4), valid: true),
            (marks: [], since: UInt64?(5), next: UInt64(0), valid: true),
        ]
    )
    func speechMarkValidation(marks: [UInt64], since: UInt64?, next: UInt64, valid: Bool) async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-speech-\(marks.count)-\(next)-\(valid)")
        let provider = FakeScreenReaderProvider(speechMarks: marks, nextMark: next)
        let toolbox = try TrailToolbox(providers: [provider])

        let outcome: Result<ScreenReaderSpeechResult, TrailError> = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("sr-speech")
        ) { access in
            do {
                return .success(
                    try await toolbox.screenReaderSpeech(since: since.map(ScreenReaderSpeechMark.init), using: access)
                )
            } catch let error as TrailError {
                return .failure(error)
            }
        }

        switch outcome {
        case let .success(result):
            #expect(valid)
            #expect(result.next == ScreenReaderSpeechMark(next))
        case let .failure(error):
            #expect(!valid)
            #expect(error.code == .internal)
        }
    }

    @Test("A provider without the screen reader reports the capability as unavailable")
    func missingProvider() async throws {
        let fixture = try Self.makeFixture(nativeID: "sr-missing")
        let toolbox = try TrailToolbox(providers: [PlainProvider()])

        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("sr-missing")
            ) { access in
                try await toolbox.screenReaderState(using: access)
            }
        }

        #expect(error.code == .capabilityUnavailable)
        #expect(error.details.contains(.init(key: "capability", value: "screenReader")))
    }

    // MARK: - Fixture

    private struct Fixture {
        let device: DeviceDescriptor
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture(nativeID: String) throws -> Fixture {
        let deviceID = try DeviceID(namespace: .iOSSimulator, nativeIdentifier: nativeID)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .iOS,
            environment: .simulator,
            name: "iPhone \(nativeID)",
            runtime: "iOS",
            observedState: .started,
            bootIdentity: "boot-\(nativeID)",
            observedMonotonicNanoseconds: 1
        )
        return Fixture(
            device: device,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-\(nativeID)",
                adapters: [FakeSessionAdapter(devices: [device])],
                clock: FakeRuntimeClock(),
                idGenerator: FakeIDGenerator(),
                lifecycleSink: NoopRuntimeLifecycleEventSink()
            )
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "screen-reader-tests",
            operation: "tools.screenReader",
            correlationID: suffix
        )
    }

    private static func captureTrailError<Result: Sendable>(
        _ operation: @Sendable () async throws -> Result
    ) async -> TrailError {
        do {
            _ = try await operation()
            return TrailError(code: .internal, message: "Expected the operation to fail.")
        } catch let error as TrailError {
            return error
        } catch {
            return TrailError(code: .internal, message: "Expected TrailError, received \(error).")
        }
    }
}

private struct PlainProvider: ToolProvider {
    let providerID = "plain-tools"
    let namespace = DeviceNamespace.iOSSimulator

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] { [] }
}

private final class FakeScreenReaderProvider: ScreenReaderToolProvider, Sendable {
    let providerID = "fake-screen-reader"
    let namespace = DeviceNamespace.iOSSimulator
    private let confirmsEnable: Bool
    private let speechMarks: [UInt64]
    private let nextMark: UInt64
    private let recorded = Mutex<[String]>([])
    /// What the command's receipt waits for after it is sent, standing for the reader's speech.
    private let receiptWait: @Sendable () async -> Void

    init(
        confirmsEnable: Bool = true,
        speechMarks: [UInt64] = [],
        nextMark: UInt64 = 0,
        receiptWait: @escaping @Sendable () async -> Void = {}
    ) {
        self.confirmsEnable = confirmsEnable
        self.speechMarks = speechMarks
        self.nextMark = nextMark
        self.receiptWait = receiptWait
    }

    func calls() -> [String] { recorded.withLock { $0 } }

    func capabilities(for _: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        [
            ToolCapabilityAvailability(
                id: .screenReader,
                status: .ready,
                operations: [ToolOperationAvailability(id: ScreenReaderOperation.state, status: .ready)]
            ),
        ]
    }

    func screenReaderState(for _: ToolSessionContext) async throws -> ScreenReaderState {
        ScreenReaderState(enabled: false, reader: .voiceOver)
    }

    func setScreenReaderEnabled(_ enabled: Bool, for _: ToolSessionContext) async throws -> ScreenReaderState {
        ScreenReaderState(enabled: confirmsEnable ? enabled : !enabled, reader: .voiceOver)
    }

    func performScreenReaderCommand(
        _ command: ScreenReaderCommand,
        for _: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        recorded.withLock { $0.append(ScreenReaderOperation.command(command)) }
        let receiptWait = receiptWait
        return ScreenReaderCommandDispatch {
            await receiptWait()
            return ScreenReaderCommandProviderPayload(
                path: .readerCommand,
                cursor: ScreenReaderCursor(elementID: "accessibility.announce.now", label: "Announce now"),
                utterances: [
                    ScreenReaderUtterance(
                        text: "Announce now, button",
                        timestamp: Date(timeIntervalSince1970: 1),
                        mark: ScreenReaderSpeechMark(1)
                    ),
                ]
            )
        }
    }

    func moveScreenReaderCursor(
        to _: ScreenReaderCursorTarget,
        for _: ToolSessionContext
    ) async throws -> ScreenReaderCommandDispatch {
        recorded.withLock { $0.append(ScreenReaderOperation.cursorMove) }
        return .sent(ScreenReaderCommandProviderPayload(path: .gesture, cursor: nil, utterances: []))
    }

    func screenReaderCursor(for _: ToolSessionContext) async throws -> ScreenReaderCursor? { nil }

    func screenReaderSpeech(
        since _: ScreenReaderSpeechMark?,
        for _: ToolSessionContext
    ) async throws -> ScreenReaderSpeechProviderPayload {
        ScreenReaderSpeechProviderPayload(
            utterances: speechMarks.map {
                ScreenReaderUtterance(
                    text: "phrase \($0)",
                    timestamp: Date(timeIntervalSince1970: Double($0)),
                    mark: ScreenReaderSpeechMark($0)
                )
            },
            next: ScreenReaderSpeechMark(nextMark)
        )
    }

    func applicationAnnouncements(
        since _: ScreenReaderSpeechMark?,
        for _: ToolSessionContext
    ) async throws -> ApplicationAnnouncementsProviderPayload {
        ApplicationAnnouncementsProviderPayload(announcements: [], next: ScreenReaderSpeechMark(nextMark))
    }
}
