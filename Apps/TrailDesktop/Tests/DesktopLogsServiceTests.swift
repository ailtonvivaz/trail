import Foundation
import Testing
import TrailClient
@testable import TrailDesktop

@Suite("Desktop Logs service boundary")
struct DesktopLogsServiceTests {
    @Test("The bridge maps every TrailClient event without exposing client models")
    func mapsEvents() async throws {
        let upstream = AsyncThrowingStream<LogFollowEvent, any Error>.makeStream()
        let closes = CloseRecorder()
        let subscription = await TrailDesktopService.makeLogFollowSubscription(
            sessionID: "logs-session",
            generation: 7,
            events: upstream.stream,
            close: {
                upstream.continuation.finish()
                await closes.record()
            }
        )

        upstream.continuation.yield(.entry(
            sequence: 2,
            entry: LogEntry(
                raw: "raw entry",
                sourceTimestamp: "2026-08-04T10:00:00Z",
                sourceLevel: "WARN",
                severity: .warning,
                message: "Mapped message",
                tag: "Fixture"
            )
        ))
        upstream.continuation.yield(.dropped(
            sequence: 3,
            count: 4,
            reason: .malformedSourceLine
        ))
        upstream.continuation.yield(.closed(sequence: 4, reason: "requested"))
        upstream.continuation.finish()

        var received: [DesktopLogFollowEvent] = []
        for try await event in subscription.events {
            received.append(event)
        }

        #expect(subscription.sessionID == "logs-session")
        #expect(subscription.generation == 7)
        #expect(received == [
            .entry(
                sequence: 2,
                entry: DesktopLogEntry(
                    raw: "raw entry",
                    sourceTimestamp: "2026-08-04T10:00:00Z",
                    sourceLevel: "WARN",
                    severity: .warning,
                    message: "Mapped message",
                    tag: "Fixture"
                )
            ),
            .dropped(sequence: 3, count: 4, reason: .malformedSourceLine),
            .closed(sequence: 4, reason: "requested"),
        ])

        async let firstClose: Void = subscription.close()
        async let secondClose: Void = subscription.close()
        try await firstClose
        try await secondClose
        #expect(await closes.count() == 1)
    }

    @Test("Explicit close cancels and awaits the bridge exactly once")
    func explicitCloseIsIdempotent() async throws {
        let upstream = AsyncThrowingStream<LogFollowEvent, any Error>.makeStream()
        let closes = CloseRecorder()
        let subscription = await TrailDesktopService.makeLogFollowSubscription(
            sessionID: "open-session",
            generation: 8,
            events: upstream.stream,
            close: {
                upstream.continuation.finish()
                await closes.record()
            }
        )
        let consumer = Task { () throws -> [DesktopLogFollowEvent] in
            var received: [DesktopLogFollowEvent] = []
            for try await event in subscription.events {
                received.append(event)
            }
            return received
        }

        async let firstClose: Void = subscription.close()
        async let secondClose: Void = subscription.close()
        try await firstClose
        try await secondClose

        #expect(try await consumer.value.isEmpty)
        #expect(await closes.count() == 1)
    }

    @Test("An upstream end without a terminal event remains a typed stream failure")
    func missingTerminalFails() async throws {
        let upstream = AsyncThrowingStream<LogFollowEvent, any Error>.makeStream()
        let closes = CloseRecorder()
        let subscription = await TrailDesktopService.makeLogFollowSubscription(
            sessionID: "broken-session",
            generation: 9,
            events: upstream.stream,
            close: { await closes.record() }
        )
        upstream.continuation.finish()

        var observedFailure: DesktopLogFollowBridgeError?
        do {
            for try await _ in subscription.events {}
        } catch let error as DesktopLogFollowBridgeError {
            observedFailure = error
        } catch {
            Issue.record("The bridge returned an unexpected error type: \(error)")
        }

        #expect(observedFailure == .endedWithoutTerminalEvent)
        try await subscription.close()
        #expect(await closes.count() == 1)
    }
}

private actor CloseRecorder {
    private var value = 0

    func record() {
        value += 1
    }

    func count() -> Int { value }
}
