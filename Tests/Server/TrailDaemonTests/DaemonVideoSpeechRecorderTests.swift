import Foundation
import Synchronization
import Testing
@testable import TrailDaemon
import TrailRuntime
import TrailTools

/// What the screen reader said during a video lands on its timeline once the device has settled
/// each phrase, at the time the voice began it.
@Suite("Video speech recorder", .timeLimit(.minutes(1)))
struct DaemonVideoSpeechRecorderTests {
    private static let zero = Date(timeIntervalSince1970: 1_700_000_000)

    /// The device's journal as the recorder reads it again, and the timeline it writes.
    private final class Device: Sendable {
        let journal = Mutex<[ScreenReaderUtterance]>([])
        let written = Mutex<[ScreenVideoEvent]>([])

        func set(_ utterances: [ScreenReaderUtterance]) { journal.withLock { $0 = utterances } }

        func recorder() -> DaemonVideoSpeechRecorder {
            DaemonVideoSpeechRecorder(
                zero: DaemonVideoSpeechRecorderTests.zero,
                read: { since in
                    let all = self.journal.withLock { $0 }
                    let after = all.filter { utterance in since.map { utterance.mark > $0 } ?? true }
                    return ScreenReaderSpeechResult(
                        deviceID: DeviceID(rawValue: "ios-simulator:test")!,
                        sessionID: "s",
                        generation: 1,
                        utterances: after,
                        next: all.last?.mark ?? ScreenReaderSpeechMark(0)
                    )
                },
                write: { event in self.written.withLock { $0.append(event) } }
            )
        }
    }

    private static func phrase(
        _ text: String,
        mark: UInt64,
        asked: TimeInterval,
        group: String? = nil,
        started: TimeInterval? = nil,
        ended: TimeInterval? = nil,
        interrupted: Bool? = nil
    ) -> ScreenReaderUtterance {
        ScreenReaderUtterance(
            text: text,
            timestamp: zero + asked,
            mark: ScreenReaderSpeechMark(mark),
            group: group,
            interrupted: interrupted,
            origin: .element,
            startedAt: started.map { zero + $0 },
            endedAt: ended.map { zero + $0 }
        )
    }

    @Test("a phrase waits for its timing, then is written once at the time the voice began it")
    func waitsForTiming() async {
        let device = Device()
        let recorder = device.recorder()
        let asked = Self.phrase("Settings", mark: 1, asked: 1.0, group: "r1")
        device.set([asked])
        await recorder.take([asked])
        #expect(device.written.withLock { $0 }.isEmpty)

        device.set([Self.phrase("Settings", mark: 1, asked: 1.0, group: "r1", started: 1.2)])
        await recorder.take([])
        #expect(device.written.withLock { $0 }.isEmpty)

        device.set([Self.phrase("Settings", mark: 1, asked: 1.0, group: "r1", started: 1.2, ended: 1.9, interrupted: false)])
        await recorder.take([])
        await recorder.take([])
        #expect(device.written.withLock { $0 } == [
            ScreenVideoEvent(
                t: 1_200_000_000,
                kind: .speech,
                speech: ScreenVideoSpeech(
                    text: "Settings", endT: 1_900_000_000, interrupted: false, group: "r1", origin: .element
                )
            ),
        ])
    }

    @Test("a phrase dropped before the voice began it is never written")
    func droppedIsNotWritten() async {
        let device = Device()
        let recorder = device.recorder()
        let first = Self.phrase("Old", mark: 1, asked: 0.5, group: "r1")
        let second = Self.phrase("New", mark: 2, asked: 0.6, group: "r2", started: 0.61)
        device.set([first, second])
        await recorder.take([first, second])
        device.set([
            Self.phrase("Old", mark: 1, asked: 0.5, group: "r1", interrupted: true),
            Self.phrase("New", mark: 2, asked: 0.6, group: "r2", started: 0.61, ended: 1.0, interrupted: false),
        ])
        await recorder.take([])
        #expect(device.written.withLock { $0 }.compactMap(\.speech?.text) == ["New"])
    }

    @Test("a device that tells no timing writes a phrase when the next piece of feedback comes")
    func noTiming() async {
        let device = Device()
        let recorder = device.recorder()
        let first = Self.phrase("OK", mark: 1, asked: 2.0, group: "g1")
        let role = Self.phrase("Button", mark: 2, asked: 2.0, group: "g1")
        device.set([first, role])
        await recorder.take([first, role])
        #expect(device.written.withLock { $0 }.isEmpty)
        let next = Self.phrase("Cancel", mark: 3, asked: 3.0, group: "g2")
        device.set([first, role, next])
        await recorder.take([next])
        #expect(device.written.withLock { $0 }.map(\.t) == [2_000_000_000, 2_000_000_000])
        #expect(device.written.withLock { $0 }.compactMap(\.speech?.endT).isEmpty)
    }

    @Test("stopping writes what is still waiting and what the follower had not delivered yet")
    func finishFlushes() async {
        let device = Device()
        let recorder = device.recorder()
        let saying = Self.phrase("Long text", mark: 1, asked: 1.0, started: 1.0)
        device.set([saying])
        await recorder.take([saying])
        device.set([saying, Self.phrase("Last", mark: 2, asked: 4.0, started: 4.0)])
        await recorder.finish()
        #expect(device.written.withLock { $0 }.compactMap(\.speech?.text) == ["Long text", "Last"])
    }

    @Test("a recorder stopped before it started following never follows")
    func finishedBeforeStart() async {
        let device = Device()
        let recorder = device.recorder()
        await recorder.finish()
        let (batches, continuation) = AsyncStream<[ScreenReaderUtterance]>.makeStream()
        #expect(await recorder.start(batches) == false)
        continuation.finish()
    }

    @Test("speech before the video began starts at its first instant")
    func beforeZero() async {
        let device = Device()
        let recorder = device.recorder()
        let early = Self.phrase("Early", mark: 1, asked: -1, started: -0.5, ended: 0.4, interrupted: false)
        device.set([early])
        await recorder.take([early])
        #expect(device.written.withLock { $0 }.map(\.t) == [0])
        #expect(device.written.withLock { $0 }.compactMap(\.speech?.endT) == [400_000_000])
    }
}
