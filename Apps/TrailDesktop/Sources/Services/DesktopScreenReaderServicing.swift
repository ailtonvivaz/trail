import Foundation
import TrailClient

/// The device's real screen reader, the same operations as
/// `trail screen-reader` and the MCP `trail_screen_reader`. Speech is read by mark: each read
/// returns `next`, and the next read from it never repeats a phrase. Its state, cursor and speech
/// come by observation topic: the inspector never reads them on a timer.
/// One reading of the reader: on/off and which, plus its speech rate and caption panel where the
/// device can read and set them.
struct DesktopScreenReaderReading: Sendable, Hashable {
    let state: ScreenReaderState
    let speechRate: ScreenReaderSpeechRate?
    let captionPanel: Bool?

    init(state: ScreenReaderState, speechRate: ScreenReaderSpeechRate? = nil, captionPanel: Bool? = nil) {
        self.state = state
        self.speechRate = speechRate
        self.captionPanel = captionPanel
    }

    init(_ result: ScreenReaderStateResult) {
        self.init(state: result.state, speechRate: result.speechRate, captionPanel: result.captionPanel)
    }
}

protocol DesktopScreenReaderServicing: Sendable {
    /// Reads the reader, or turns it on or off when `enabled` is given.
    func screenReaderState(deviceID: String, enabled: Bool?) async throws -> DesktopScreenReaderReading
    /// Writes the reader's speech rate in its own scale and returns the reading after it.
    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> DesktopScreenReaderReading
    /// Shows or hides the reader's own caption panel and returns the reading after it.
    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> DesktopScreenReaderReading
    func performScreenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult
    /// Moves the reader's cursor to an element or a point.
    func moveScreenReaderCursor(
        deviceID: String,
        to target: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult
    func readScreenReader(
        deviceID: String,
        _ read: ScreenReaderReadKind,
        since: UInt64?
    ) async throws -> ScreenReaderReadResult

    /// The reader's state the daemon pushes (`screenReader` topic): the current reading, then every
    /// switch, made by anyone. A failed reading is a value, not the end.
    func observeScreenReader(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopScreenReaderReading, any Error>>, any Error>

    /// The element under the reader's cursor (`screenReaderCursor` topic), after every command and
    /// whenever the reader speaks. Unavailable while the reader is off.
    func observeScreenReaderCursor(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<ScreenReaderCursor?, any Error>>, any Error>

    /// Every phrase the reader says from now on (`screenReaderSpeech` topic), in mark order.
    func observeScreenReaderSpeech(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error>
}

extension DesktopScreenReaderServicing {
    func screenReaderState(deviceID: String, enabled: Bool?) async throws -> DesktopScreenReaderReading {
        throw Self.screenReaderUnavailable
    }

    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> DesktopScreenReaderReading {
        throw Self.screenReaderUnavailable
    }

    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> DesktopScreenReaderReading {
        throw Self.screenReaderUnavailable
    }

    func performScreenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult {
        throw Self.screenReaderUnavailable
    }

    func moveScreenReaderCursor(
        deviceID: String,
        to target: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult {
        throw Self.screenReaderUnavailable
    }

    func readScreenReader(
        deviceID: String,
        _ read: ScreenReaderReadKind,
        since: UInt64?
    ) async throws -> ScreenReaderReadResult {
        throw Self.screenReaderUnavailable
    }

    /// Services without the observation channel: one reading, then the end. Never a timer.
    func observeScreenReader(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopScreenReaderReading, any Error>>, any Error> {
        let service = self
        return Self.singleReading { try await service.screenReaderState(deviceID: deviceID, enabled: nil) }
    }

    func observeScreenReaderCursor(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<ScreenReaderCursor?, any Error>>, any Error> {
        let service = self
        return Self.singleReading { try await service.readScreenReader(deviceID: deviceID, .cursor, since: nil).cursor }
    }

    /// Without the channel nothing is followed: the receipts of the inspector's own commands are all.
    func observeScreenReaderSpeech(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    private static func singleReading<Value: Sendable>(
        _ read: @escaping @Sendable () async throws -> Value
    ) -> AsyncThrowingStream<DesktopObserved<Result<Value, any Error>>, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(.value(.success(try await read())))
                } catch {
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private static var screenReaderUnavailable: TrailClientError {
        TrailClientError(code: .capabilityUnavailable, message: "This service has no screen reader.")
    }
}

extension TrailDesktopService: DesktopScreenReaderServicing {
    func screenReaderState(deviceID: String, enabled: Bool?) async throws -> DesktopScreenReaderReading {
        DesktopScreenReaderReading(try await client.screenReaderState(deviceID: deviceID, enabled: enabled))
    }

    func setScreenReaderSpeechRate(deviceID: String, value: Double) async throws -> DesktopScreenReaderReading {
        DesktopScreenReaderReading(try await client.setScreenReaderSpeechRate(deviceID: deviceID, value: value))
    }

    func setScreenReaderCaptionPanel(deviceID: String, shown: Bool) async throws -> DesktopScreenReaderReading {
        DesktopScreenReaderReading(try await client.setScreenReaderCaptionPanel(deviceID: deviceID, shown: shown))
    }

    func performScreenReaderCommand(
        deviceID: String,
        command: ScreenReaderCommand
    ) async throws -> ScreenReaderCommandResult {
        try await client.performScreenReaderCommand(deviceID: deviceID, command: command)
    }

    func moveScreenReaderCursor(
        deviceID: String,
        to target: ScreenReaderCursorTarget
    ) async throws -> ScreenReaderCommandResult {
        try await client.moveScreenReaderCursor(deviceID: deviceID, to: target)
    }

    func readScreenReader(
        deviceID: String,
        _ read: ScreenReaderReadKind,
        since: UInt64?
    ) async throws -> ScreenReaderReadResult {
        try await client.readScreenReader(deviceID: deviceID, read, since: since)
    }

    func observeScreenReader(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopScreenReaderReading, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ScreenReaderStateResult>>.screenReader(
                deviceID: deviceID
            )),
            topic: "screenReader"
        ) { (reading: TrailObservedReading<ScreenReaderStateResult>) -> Result<DesktopScreenReaderReading, any Error> in
            switch reading {
            case let .available(result): .success(DesktopScreenReaderReading(result))
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func observeScreenReaderCursor(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<ScreenReaderCursor?, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<ScreenReaderReadResult>>.screenReaderCursor(
                deviceID: deviceID
            )),
            topic: "screenReaderCursor"
        ) { (reading: TrailObservedReading<ScreenReaderReadResult>) -> Result<ScreenReaderCursor?, any Error> in
            switch reading {
            case let .available(result): .success(result.cursor)
            case let .unavailable(error): .failure(error)
            }
        }
    }

    func observeScreenReaderSpeech(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<ScreenReaderUtterance>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<ScreenReaderUtterance>.screenReaderSpeech(deviceID: deviceID)),
            topic: "screenReaderSpeech"
        ) { $0 }
    }
}
