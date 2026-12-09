import Foundation
import Synchronization
import Testing
import TrailAndroidShared
import TrailRuntime

@testable import TrailAndroidDevice

private let liveSerial = ProcessInfo.processInfo.environment["TRAIL_LIVE_ANDROID_DEVICE_SERIAL"]

/// The real producer against a plugged device: the pinned jar (downloaded into a temporary cache),
/// the server in forward mode and both sockets opened through the user's adb server. Run with
/// `TRAIL_LIVE_ANDROID_DEVICE_SERIAL=<adb serial> swift test --filter AndroidScrcpyLiveTests`.
@Suite("Android scrcpy live", .enabled(if: liveSerial != nil))
struct AndroidScrcpyLiveTests {
    @Test("The forward tunnel delivers a decoder configuration and a keyframe, and teardown proves absence")
    func forwardTunnelProducesKeyframe() async throws {
        let serial = try #require(liveSerial)
        let adbPath = try AndroidHostToolResolver().resolve(
            overrides: AndroidHostToolOverrides(),
            environment: .process
        ).adb.executablePath
        let cache = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-scrcpy-live-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cache) }
        let store = AndroidScrcpyServerArtifactStore()
        let source = AndroidScrcpyScreenStreamSource(
            adbPath: adbPath,
            serial: serial,
            sessionID: UInt32.random(in: 1 ... 0x7FFF_FFFF),
            artifactProvider: { try await store.materialize(cacheDirectory: cache) },
            startupTimeoutNanoseconds: 30_000_000_000
        )
        let kinds = Mutex<[ScreenStreamChunkKind]>([])
        let terminal = Mutex<TrailError?>(nil)
        let geometry = try await AndroidDisplayGeometryReader(
            adbPath: adbPath,
            serial: serial,
            commandExecutor: AndroidSubprocessCommandExecutor(),
            timeoutNanoseconds: 10_000_000_000
        ).read()
        try source.start(
            declaredGeometry: geometry,
            onEvent: { event in
                if case let .packet(packet) = event { kinds.withLock { $0.append(packet.kind) } }
            },
            onTerminal: { error in terminal.withLock { $0 = error } }
        )
        let started = ContinuousClock.now
        while ContinuousClock.now - started < .seconds(30) {
            let seen = kinds.withLock { $0 }
            if seen.contains(.configuration), seen.contains(.keyframe) { break }
            if terminal.withLock({ $0 }) != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(terminal.withLock { $0 } == nil)
        #expect(kinds.withLock { $0.contains(.configuration) && $0.contains(.keyframe) })
        let control = try await source.controlTarget()
        #expect(control.videoPixelSize.width > 0)
        #expect((await source.stop()).resourceAbsenceProven)
    }
}
