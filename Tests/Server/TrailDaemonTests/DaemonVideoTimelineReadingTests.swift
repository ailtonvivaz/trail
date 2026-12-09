import Foundation
import Testing
import TrailRuntime

@testable import TrailDaemon

@Suite("Video export timeline turns")
struct DaemonVideoTimelineReadingTests {
    @Test("A physical iPhone turns by the held orientation; lying flat keeps the turn in force")
    func heldOrientationDrivesTurns() throws {
        let url = try Self.write([
            (0, .portrait, 0),
            (100, .landscapeRight, 0),
            (200, .faceUp, 0),
            (300, .landscapeLeft, 0),
            (400, .portraitUpsideDown, 0),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let reading = DaemonVideoTimelineReading.read(url, rotateByHeldOrientation: true)

        #expect(reading.turns.map(\.quarterTurns) == [0, 1, 3, 2])
        #expect(reading.quarterTurns(at: 50) == 0)
        #expect(reading.quarterTurns(at: 150) == 1)
        #expect(reading.quarterTurns(at: 250) == 1)
        #expect(reading.quarterTurns(at: 350) == 3)
        #expect(reading.quarterTurns(at: 450) == 2)
    }

    @Test("Without held-orientation rotation the recorder's upright turns win")
    func uprightTurnsWithoutHeldOrientation() throws {
        let url = try Self.write([
            (0, .landscapeRight, 0),
            (100, .portrait, 3),
            (200, .portrait, -1),
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let reading = DaemonVideoTimelineReading.read(url)

        #expect(reading.turns.map(\.quarterTurns) == [0, 3, 3])
    }

    private static func write(
        _ events: [(t: UInt64, held: DevicePhysicalOrientation, upright: Int)]
    ) throws -> URL {
        let encoder = JSONEncoder()
        var text = ""
        for event in events {
            let geometry = try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 402, height: 874),
                pixelSize: ScreenPixelSize(width: 1206, height: 2622),
                scale: 3,
                devicePhysicalOrientation: event.held
            )
            let line = try encoder.encode(ScreenVideoEvent(
                t: event.t,
                kind: .geometry,
                geometry: geometry,
                uprightQuarterTurns: event.upright
            ))
            text += String(decoding: line, as: UTF8.self) + "\n"
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("timeline-\(UUID().uuidString).jsonl")
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
}
