import Foundation
import Testing
@testable import TrailAndroidDevice
import TrailAndroidShared
import TrailRuntime

@Suite("Android screenshot visual sampler")
struct AndroidScreenshotVisualSamplerTests {
    @Test("decodes PNG into deterministic 32 by 32 luma and preserves provenance")
    func decodesDeterministicLuma() async throws {
        let png = try #require(Data(base64Encoded: Self.quadrantPNGBase64))
        let executor = ScriptedVisualScreenshotExecutor(results: [Self.result(png)])
        let sampler = AndroidScreenshotVisualSampler(
            capturer: AndroidScreenshotCapturer(executor: executor)
        )
        let geometry = try Self.geometry(width: 2, height: 2)

        let frame = try await sampler.sample(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            geometry: geometry,
            capturedAtMonotonicNanoseconds: 123_456,
            timeoutNanoseconds: 1_000_000_000
        )

        #expect(frame.geometry == geometry)
        #expect(frame.capturedAtMonotonicNanoseconds == 123_456)
        #expect(frame.luma.count == VisualObservationLimits.sampleByteCount)
        #expect(frame.luma[0] == 53)
        #expect(frame.luma[15] == 53)
        #expect(frame.luma[16] == 182)
        #expect(frame.luma[15 * 32] == 53)
        #expect(frame.luma[16 * 32] == 18)
        #expect(frame.luma[16 * 32 + 16] == 255)
        #expect(frame.luma[31 * 32 + 31] == 255)
    }

    @Test("rejects an overlapping capture instead of queueing a stale screenshot")
    func enforcesOneCaptureInFlight() async throws {
        let png = try #require(Data(base64Encoded: Self.quadrantPNGBase64))
        let executor = BlockingVisualScreenshotExecutor(result: Self.result(png))
        let sampler = AndroidScreenshotVisualSampler(
            capturer: AndroidScreenshotCapturer(executor: executor)
        )
        let geometry = try Self.geometry(width: 2, height: 2)
        let first = Task {
            try await sampler.sample(
                adbPath: "/sdk/adb",
                serial: "emulator-5554",
                geometry: geometry,
                capturedAtMonotonicNanoseconds: 1,
                timeoutNanoseconds: 1_000_000_000
            )
        }
        await executor.waitUntilStarted()

        await #expect(throws: TrailError.self) {
            _ = try await sampler.sample(
                adbPath: "/sdk/adb",
                serial: "emulator-5554",
                geometry: geometry,
                capturedAtMonotonicNanoseconds: 2,
                timeoutNanoseconds: 1_000_000_000
            )
        }

        await executor.release()
        _ = try await first.value
        #expect(await executor.callCount == 1)
    }

    @Test("propagates cancellation and releases capture admission")
    func cancellationReleasesAdmission() async throws {
        let png = try #require(Data(base64Encoded: Self.quadrantPNGBase64))
        let executor = CancellableVisualScreenshotExecutor(result: Self.result(png))
        let sampler = AndroidScreenshotVisualSampler(
            capturer: AndroidScreenshotCapturer(executor: executor)
        )
        let geometry = try Self.geometry(width: 2, height: 2)
        let first = Task {
            try await sampler.sample(
                adbPath: "/sdk/adb",
                serial: "emulator-5554",
                geometry: geometry,
                capturedAtMonotonicNanoseconds: 1,
                timeoutNanoseconds: 1_000_000_000
            )
        }
        await executor.waitUntilStarted()
        first.cancel()
        await #expect(throws: CancellationError.self) { _ = try await first.value }

        let frame = try await sampler.sample(
            adbPath: "/sdk/adb",
            serial: "emulator-5554",
            geometry: geometry,
            capturedAtMonotonicNanoseconds: 2,
            timeoutNanoseconds: 1_000_000_000
        )
        #expect(frame.capturedAtMonotonicNanoseconds == 2)
        #expect(await executor.callCount == 2)
    }

    private static let quadrantPNGBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAAAEklEQVR4nGP4z8DwHwyBNBgAAEnICff5q7YNAAAAAElFTkSuQmCC"

    private static func geometry(width: Int, height: Int) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(
                x: 0,
                y: 0,
                width: Double(width),
                height: Double(height)
            ),
            pixelSize: ScreenPixelSize(width: width, height: height),
            scale: 1,
            devicePhysicalOrientation: .portrait
        )
    }

    private static func result(_ png: Data) -> AndroidScreenshotCommandResult {
        AndroidScreenshotCommandResult(
            termination: .exited(0),
            standardOutput: png,
            standardError: Data()
        )
    }
}

private actor ScriptedVisualScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private var results: [AndroidScreenshotCommandResult]
    private(set) var callCount = 0

    init(results: [AndroidScreenshotCommandResult]) {
        self.results = results
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        callCount += 1
        guard !results.isEmpty else { throw CancellationError() }
        return results.removeFirst()
    }
}

private actor BlockingVisualScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private let result: AndroidScreenshotCommandResult
    private var started = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var callCount = 0

    init(result: AndroidScreenshotCommandResult) {
        self.result = result
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        callCount += 1
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        try Task.checkCancellation()
        return result
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private actor CancellableVisualScreenshotExecutor: AndroidScreenshotCommandExecuting {
    private let result: AndroidScreenshotCommandResult
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var callCount = 0

    init(result: AndroidScreenshotCommandResult) {
        self.result = result
    }

    func run(
        _: AndroidScreenshotCommand,
        timeoutNanoseconds _: UInt64
    ) async throws -> AndroidScreenshotCommandResult {
        callCount += 1
        if callCount == 1 {
            started = true
            let waiters = startWaiters
            startWaiters.removeAll()
            for waiter in waiters { waiter.resume() }
            try await Task.sleep(for: .seconds(30))
        }
        try Task.checkCancellation()
        return result
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
}
