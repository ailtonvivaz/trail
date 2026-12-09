import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Runtime screen reader state (D9)")
struct RuntimeScreenReaderStateTests {
    @Test("Every input receipt carries the reader state")
    func receiptCarriesState() async throws {
        let fixture = try Self.makeFixture(reader: ScreenReaderState(enabled: true, reader: .talkBack))
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("receipt")
        ) { access in
            try await access.performInput(try Self.tap())
        }
        #expect(receipt.screenReader == ScreenReaderState(enabled: true, reader: .talkBack))
    }

    @Test("A matching expectation runs the action")
    func matchingExpectation() async throws {
        let fixture = try Self.makeFixture(reader: ScreenReaderState(enabled: false, reader: .voiceOver))
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("match")
        ) { access in
            try await access.performInput(try Self.tap(expect: .off))
        }
        #expect(receipt.screenReader?.enabled == false)
        #expect(await fixture.adapter.recordedEvents().contains { $0.stage == .input })
    }

    @Test(
        "A different state fails typed and nothing reaches the device",
        arguments: [
            (state: ScreenReaderState?(ScreenReaderState(enabled: true, reader: .voiceOver)), expect: ScreenReaderExpectation.off, actual: "on"),
            (state: ScreenReaderState?(ScreenReaderState(enabled: false, reader: .talkBack)), expect: .on, actual: "off"),
            (state: ScreenReaderState?.none, expect: .on, actual: "off"),
        ]
    )
    func mismatch(state: ScreenReaderState?, expect: ScreenReaderExpectation, actual: String) async throws {
        let fixture = try Self.makeFixture(reader: state)
        let error = await Self.captureTrailError {
            try await fixture.runtime.withSession(
                deviceID: fixture.device.deviceID,
                owner: try Self.owner("mismatch")
            ) { access in
                try await access.performInput(try Self.tap(expect: expect))
            }
        }
        #expect(error.code == .screenReaderStateMismatch)
        #expect(error.details.contains(.init(key: "expected", value: expect.rawValue)))
        #expect(error.details.contains(.init(key: "actual", value: actual)))
        #expect(!(await fixture.adapter.recordedEvents().contains { $0.stage == .input }))
    }

    @Test("A device without a reader reads as off and leaves the receipt field out")
    func noReader() async throws {
        let fixture = try Self.makeFixture(reader: nil)
        let receipt = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("none")
        ) { access in
            try await access.performInput(try Self.tap(expect: .off))
        }
        #expect(receipt.screenReader == nil)
    }

    @Test("A scroll swipe reaches the platform marked to go past the reader; only a swipe may be")
    func scrollsPastScreenReader() async throws {
        let fixture = try Self.makeFixture(reader: ScreenReaderState(enabled: true, reader: .talkBack))
        let swipe = PhysicalInputAction.swipe(
            from: try NormalizedPoint(x: 0.5, y: 0.7),
            to: try NormalizedPoint(x: 0.5, y: 0.3),
            duration: try InputDuration(milliseconds: 300)
        )
        _ = try await fixture.runtime.withSession(
            deviceID: fixture.device.deviceID,
            owner: try Self.owner("past-reader")
        ) { access in
            try await access.performInput(try InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .physical(swipe),
                scrollsPastScreenReader: true
            ))
        }
        let inputs = await fixture.adapter.recordedEvents().filter { $0.stage == .input }
        #expect(inputs.map(\.detail) == ["physical:swipe+pastScreenReader"])

        #expect(throws: TrailError.self) {
            try InputActionRequest(
                actionID: UUID().uuidString.lowercased(),
                action: .physical(.tap(point: try NormalizedPoint(x: 0.5, y: 0.5))),
                scrollsPastScreenReader: true
            )
        }
    }

    // MARK: - Fixture

    private struct Fixture {
        let device: DeviceDescriptor
        let adapter: FakeSessionAdapter
        let runtime: RuntimeCoordinator
    }

    private static func makeFixture(reader: ScreenReaderState?) throws -> Fixture {
        let device = try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "reader-device"),
            platform: .iOS,
            environment: .simulator,
            name: "Reader Device",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-reader",
            observedMonotonicNanoseconds: 1
        )
        let point = try NormalizedPoint(x: 0.5, y: 0.5)
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            pixelSize: ScreenPixelSize(width: 200, height: 400),
            scale: 2
        )
        var input = FakeInputFixture(
            result: PlatformActionResult(
                resolution: InputResolution(method: .explicitPoint, point: point, geometry: geometry),
                resolutionNanoseconds: 10,
                dispatchNanoseconds: 20
            )
        )
        input.screenReader = reader
        let adapter = FakeSessionAdapter(devices: [device], inputFixture: input)
        return Fixture(
            device: device,
            adapter: adapter,
            runtime: try RuntimeCoordinator(
                daemonBootID: "daemon-reader",
                adapters: [adapter],
                idGenerator: FakeIDGenerator()
            )
        )
    }

    private static func tap(expect: ScreenReaderExpectation? = nil) throws -> InputActionRequest {
        try InputActionRequest(
            actionID: UUID().uuidString.lowercased(),
            action: .physical(.tap(point: NormalizedPoint(x: 0.5, y: 0.5))),
            expectScreenReader: expect
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "screen-reader-runtime-tests",
            operation: "input",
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
