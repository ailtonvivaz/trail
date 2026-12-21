import Foundation
import Synchronization
import Testing
import TrailRuntime

@testable import TrailAndroidDevice

/// The touches TalkBack reads on a physical device go through a UHID touch screen: injected
/// touches skip its touch exploration (moto g54, TalkBack 17.1).
@Suite("Android scrcpy UHID touch screen")
struct AndroidScrcpyUHIDTouchScreenTests {
    private let hub = ControlRecordingHub()

    private func driver(display: ScreenDisplay? = nil, clock: any RuntimeClock = ImmediateClock()) -> AndroidScrcpyInputDriver {
        AndroidScrcpyInputDriver(
            streamHub: hub,
            geometry: { throw TrailError(code: .internal, message: "No geometry is read here.") },
            clock: clock,
            touchScreen: .init(channels: AndroidScrcpyUHIDChannels(), display: display)
        )
    }

    /// The first finger of each report sent: down, x and y (0...32767).
    private var firstFingers: [[Int]] {
        hub.messages.filter { $0.first == 13 }.map { message in
            let bytes = [UInt8](message.dropFirst(5))
            return [Int(bytes[0]), Int(bytes[2]) | Int(bytes[3]) << 8, Int(bytes[4]) | Int(bytes[5]) << 8]
        }
    }

    @Test("A report has a slot per finger, the unused ones empty, then the contact count")
    func report() throws {
        let report = try AndroidScrcpyUHIDTouchScreen.report([
            .init(id: 0, isDown: true, x: 0, y: 1),
            .init(id: 3, isDown: false, x: 2, y: -1),
        ])
        #expect(report == Data([1, 0, 0, 0, 0xFF, 0x7F, 0, 3, 0xFF, 0x7F, 0, 0]) + Data(count: 18) + Data([2]))
        #expect(throws: TrailError.self) { try AndroidScrcpyUHIDTouchScreen.report([]) }
    }

    @Test("A double tap plugs the touch screen once, then is two fingers down and up")
    func doubleTap() async throws {
        try await driver().perform(.doubleTap(point: NormalizedPoint(x: 0, y: 1)))
        #expect(hub.messages.map(\.first) == [12, 13, 13, 13, 13])
        #expect(firstFingers == [[1, 0, 32767], [0, 0, 32767], [1, 0, 32767], [0, 0, 32767]])
    }

    @Test("A swipe goes from its start to its end and lifts there")
    func swipe() async throws {
        try await driver().perform(.swipe(
            from: NormalizedPoint(x: 0, y: 0), to: NormalizedPoint(x: 1, y: 0), duration: InputDuration(milliseconds: 100)
        ))
        #expect(firstFingers.first == [1, 0, 0])
        #expect(firstFingers.last == [0, 32767, 0])
        #expect(firstFingers.dropLast().allSatisfy { $0[0] == 1 })
    }

    @Test("A gesture cancelled with the finger down lifts it", arguments: [
        PhysicalInputAction.tap(point: try! NormalizedPoint(x: 0, y: 1)),
        .longPress(point: try! NormalizedPoint(x: 0, y: 1), duration: try! InputDuration(milliseconds: 500)),
        .swipe(
            from: try! NormalizedPoint(x: 0, y: 1), to: try! NormalizedPoint(x: 1, y: 1),
            duration: try! InputDuration(milliseconds: 100)
        ),
    ])
    func cancelledFingerLifts(action: PhysicalInputAction) async {
        let clock = CancelledHoldClock()
        await #expect(throws: CancellationError.self) { try await driver(clock: clock).perform(action) }
        #expect(firstFingers == [[1, 0, 32767], [0, 0, 32767]])
    }

    @Test("A turned interface maps the picture's point to the panel's", arguments: [
        (0, [1, 0, 32767]), (1, [1, 32767, 32767]), (2, [1, 32767, 0]), (3, [1, 0, 0]),
    ])
    func turned(contentRotation: Int, expected: [Int]) async throws {
        let display = try ScreenDisplay(
            identifier: 0, panelCount: 1, posture: nil,
            nativePixelSize: ScreenPixelSize(width: 1_080, height: 2_400), contentRotation: contentRotation
        )
        try await driver(display: display).perform(pointerFrame("g", 1, [(0, .began, 0, 1)]))
        #expect(firstFingers == [expected])
    }
}

private struct ImmediateClock: RuntimeClock {
    func now() -> UInt64 { 0 }
    func sleep(untilMonotonicNanoseconds _: UInt64) async throws {}
}

/// Lets the touch screen settle, then cancels the first wait with a finger down.
private final class CancelledHoldClock: RuntimeClock {
    private let sleeps = Mutex(0)
    func now() -> UInt64 { 0 }
    func sleep(untilMonotonicNanoseconds _: UInt64) async throws {
        let count = sleeps.withLock { $0 += 1; return $0 }
        if count > 1 { throw CancellationError() }
    }
}
