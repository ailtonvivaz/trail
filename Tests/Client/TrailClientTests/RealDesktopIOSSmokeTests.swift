import Foundation
import Testing
@testable import TrailClient

extension Tag {
    @Tag static var live: Self
}

@Suite(
    "Trail Desktop real iOS smoke", .serialized, .tags(.live),
    .enabled(if: ProcessInfo.processInfo.environment["TRAIL_RUN_DESKTOP_IOS_SMOKE"] == "1")
)
struct RealDesktopIOSSmokeTests {
    @Test("booted iPhone runs core Runtime and Application lifecycle over TrailClient")
    func coreRuntime() async throws {
        let environment = ProcessInfo.processInfo.environment
        let deviceID = try #require(environment["TRAIL_DESKTOP_IOS_DEVICE"])
        let applicationID = try #require(environment["TRAIL_DESKTOP_IOS_APP"])
        let home = try #require(environment["TRAIL_HOME"])
        let client = TrailClient(
            configuration: TrailClientConfiguration(
                dataDirectory: URL(fileURLWithPath: home, isDirectory: true)
            ),
            clientKind: .test,
            clientInstanceID: "desktop-ios-real-smoke"
        )

        let devices = try await Self.stage("devices") {
            try await client.devices().devices
        }
        let device = try #require(devices.first { $0.deviceID == deviceID })
        #expect(device.observedState == .started)

        let applications = try await Self.stage("applications.list") {
            try await client.listApplications(deviceID: deviceID)
        }
        #expect(applications.applications.contains { $0.applicationID == applicationID })
        _ = try await Self.stage("applications.select") {
            try await client.selectApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        _ = try await Self.stage("applications.launch") {
            try await client.launchApplication(
                deviceID: deviceID,
                applicationID: applicationID,
                options: ApplicationLaunchOptions(relaunch: true)
            )
        }

        let stream = try await Self.stage("stream.open") {
            try await client.openScreenStream(deviceID: deviceID)
        }
        let probe = RealScreenStreamProbe()
        let consumer = Task {
            do {
                for try await event in stream.events {
                    await probe.record(event)
                }
            } catch {
                await probe.fail(error)
            }
        }
        defer { consumer.cancel() }

        try await Self.stage("stream.ready") {
            try await Self.waitForReady(probe)
        }
        let screenshot = try await Self.stage("screenshot.capture") {
            try await client.captureScreenImage(deviceID: deviceID)
        }
        #expect(screenshot.deviceID == deviceID)
        #expect(screenshot.png.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(screenshot.sha256.count == 64)
        #expect(screenshot.geometry.pixelSize?.width ?? 0 > 0)
        #expect(screenshot.geometry.pixelSize?.height ?? 0 > 0)

        let swipeDurations = try await Self.stage("pointer.swipe") {
            try await Self.swipe(stream)
        }
        print("REAL_DESKTOP_IOS_POINTER swipeAckMs=\(Self.milliseconds(swipeDurations))")

        let initialSnapshot = try await Self.stage("perception.initial") {
            try await client.capturePerceptionSnapshot(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        let inputField = try #require(initialSnapshot.elements.first {
            $0.accessibilityIdentifier == "input-field"
        })
        let inputPoint = try Self.normalizedCenter(
            inputField.frameInScreenPoints,
            viewport: initialSnapshot.geometry.viewportInScreenPoints
        )
        let tapDurations = try await Self.stage("pointer.tap.input") {
            try await Self.tap(stream, point: inputPoint)
        }
        print("REAL_DESKTOP_IOS_POINTER tapAckMs=\(Self.milliseconds(tapDurations))")
        let typedText = "Trail Desktop runtime smoke"
        try await Self.stage("command.type") {
            try await stream.sendCommand(.type(typedText))
        }
        try await Self.stage("command.type.observed") {
            try await Self.waitForElement(
                client: client,
                deviceID: deviceID,
                applicationID: applicationID,
                identifier: "input-value",
                expectedValue: typedText
            )
        }

        let navigationSnapshot = try await Self.stage("perception.before_back") {
            try await client.capturePerceptionSnapshot(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        let openDetail = try #require(navigationSnapshot.elements.first {
            $0.accessibilityIdentifier == "open-detail-button"
        })
        let detailPoint = try Self.normalizedCenter(
            openDetail.frameInScreenPoints,
            viewport: navigationSnapshot.geometry.viewportInScreenPoints
        )
        _ = try await Self.stage("pointer.tap.open_detail") {
            try await Self.tap(stream, point: detailPoint)
        }
        try await Self.stage("pointer.tap.open_detail.observed") {
            try await Self.waitForElement(
                client: client,
                deviceID: deviceID,
                applicationID: applicationID,
                identifier: "detail-title"
            )
        }
        let backCommandResult: String
        do {
            try await Self.stage("command.back") {
                try await stream.sendCommand(.back)
            }
            backCommandResult = "accepted"
        } catch let error as TrailClientError where error.code == .inputUnsupported {
            backCommandResult = error.code.rawValue
            print(
                "REAL_DESKTOP_IOS_CAPABILITY command.back=unavailable "
                    + "message=\(error.message)"
            )
            _ = try await Self.stage("pointer.edge_back") {
                try await Self.edgeBack(stream)
            }
        }
        var backObserved = false
        do {
            try await Self.stage("command.back.observed") {
                try await Self.waitForElement(
                    client: client,
                    deviceID: deviceID,
                    applicationID: applicationID,
                    identifier: "sample-title"
                )
            }
            backObserved = true
        } catch let error as TrailClientError where error.code == .timeout {
            print("REAL_DESKTOP_IOS_CAPABILITY pointer.edge_back=no_visible_change")
            do {
                _ = try await Self.stage("input.best_effort_back") {
                    try await client.performInput(
                        deviceID: deviceID,
                        action: .physical(.back(bestEffort: true)),
                        completion: try InputCompletionPolicy(
                            mode: .change,
                            signal: .visual,
                            timeoutMilliseconds: 5_000,
                            pollIntervalMilliseconds: 50,
                            quietWindowMilliseconds: 300
                        )
                    )
                }
                try await Self.stage("input.best_effort_back.observed") {
                    try await Self.waitForElement(
                        client: client,
                        deviceID: deviceID,
                        applicationID: applicationID,
                        identifier: "sample-title"
                    )
                }
                backObserved = true
            } catch {
                print(
                    "REAL_DESKTOP_IOS_CAPABILITY input.best_effort_back=no_visible_change "
                        + "error=\(String(describing: error))"
                )
                _ = try await Self.stage("applications.relaunch_after_back_failure") {
                    try await client.launchApplication(
                        deviceID: deviceID,
                        applicationID: applicationID,
                        options: ApplicationLaunchOptions(relaunch: true)
                    )
                }
            }
        }

        let homeStarted = ContinuousClock.now
        try await Self.stage("command.home") {
            try await stream.sendCommand(.home)
        }
        let homeDuration = homeStarted.duration(to: .now)
        _ = try await Self.stage("applications.activate") {
            try await client.activateApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }

        try await Self.stage("stream.close") {
            try await stream.close()
        }
        _ = await consumer.result
        let snapshot = await probe.snapshot()
        #expect(snapshot.ready)
        #expect(snapshot.chunkCount > 0)
        #expect(snapshot.failure == nil)
        #expect(swipeDurations.count >= 3)
        #expect(tapDurations.count == 2)
        print(
            "REAL_DESKTOP_IOS_SMOKE "
                + "chunks=\(snapshot.chunkCount) "
                + "screenshotBytes=\(screenshot.png.count) "
                + "swipeAckMs=\(Self.milliseconds(swipeDurations)) "
                + "tapAckMs=\(Self.milliseconds(tapDurations)) "
                + "homeAckMs=\(Self.milliseconds([homeDuration])) "
                + "backCommand=\(backCommandResult) "
                + "backObserved=\(backObserved)"
        )

        _ = try await Self.stage("applications.open_url") {
            try await client.openURL(
                deviceID: deviceID,
                url: URL(string: "https://example.invalid/trail-desktop-smoke")!
            )
        }
        _ = try await Self.stage("applications.activate_after_url") {
            try await client.activateApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        _ = try await Self.stage("applications.terminate") {
            try await client.terminateApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        _ = try await Self.stage("applications.reset") {
            try await client.resetApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }
        _ = try await Self.stage("applications.launch_after_reset") {
            try await client.launchApplication(
                deviceID: deviceID,
                applicationID: applicationID
            )
        }

        let sessions = try await Self.stage("sessions.final") {
            try await client.sessions().sessions.filter { $0.deviceID == deviceID }
        }
        #expect(sessions.allSatisfy { $0.refcount == 0 && $0.claims.isEmpty })
    }

    private static func stage<Value>(
        _ name: String,
        operation: () async throws -> Value
    ) async throws -> Value {
        print("REAL_DESKTOP_IOS_STAGE begin=\(name)")
        do {
            let value = try await operation()
            print("REAL_DESKTOP_IOS_STAGE pass=\(name)")
            return value
        } catch {
            if let error = error as? TrailClientError {
                let details = error.details
                    .map { "\($0.key)=\($0.value)" }
                    .joined(separator: ",")
                print(
                    "REAL_DESKTOP_IOS_STAGE fail=\(name) "
                        + "code=\(error.code.rawValue) "
                        + "retryable=\(error.retryable) "
                        + "correlationID=\(error.correlationID) "
                        + "details=\(details)"
                )
            } else {
                print("REAL_DESKTOP_IOS_STAGE fail=\(name) error=\(String(describing: error))")
            }
            throw error
        }
    }

    private static func swipe(_ stream: ScreenStream) async throws -> [Duration] {
        let gestureID = "real-swipe-\(UUID().uuidString.lowercased())"
        let points = [
            try NormalizedPoint(x: 0.5, y: 0.72),
            try NormalizedPoint(x: 0.5, y: 0.62),
            try NormalizedPoint(x: 0.5, y: 0.52),
            try NormalizedPoint(x: 0.5, y: 0.42),
            try NormalizedPoint(x: 0.5, y: 0.32),
        ]
        var durations: [Duration] = []
        for (index, point) in points.enumerated() {
            let phase: ScreenPointerPhase = index == 0 ? .began : .moved
            let started = ContinuousClock.now
            try await stream.sendPointer(try ScreenPointerEvent(
                gestureID: gestureID,
                sequence: UInt64(index + 1),
                phase: phase,
                point: point
            ))
            durations.append(started.duration(to: .now))
            try await Task.sleep(for: .milliseconds(16))
        }
        let started = ContinuousClock.now
        try await stream.sendPointer(try ScreenPointerEvent(
            gestureID: gestureID,
            sequence: UInt64(points.count + 1),
            phase: .ended,
            point: try NormalizedPoint(x: 0.5, y: 0.28)
        ))
        durations.append(started.duration(to: .now))
        return durations
    }

    private static func tap(
        _ stream: ScreenStream,
        point: NormalizedPoint
    ) async throws -> [Duration] {
        let gestureID = "real-tap-\(UUID().uuidString.lowercased())"
        var durations: [Duration] = []
        for (sequence, phase) in [(UInt64(1), ScreenPointerPhase.began), (2, .ended)] {
            let started = ContinuousClock.now
            try await stream.sendPointer(try ScreenPointerEvent(
                gestureID: gestureID,
                sequence: sequence,
                phase: phase,
                point: point
            ))
            durations.append(started.duration(to: .now))
        }
        return durations
    }

    private static func edgeBack(_ stream: ScreenStream) async throws -> [Duration] {
        let gestureID = "real-edge-back-\(UUID().uuidString.lowercased())"
        let points = [0.02, 0.12, 0.28, 0.48, 0.66, 0.80]
        var durations: [Duration] = []
        for (index, x) in points.enumerated() {
            let phase: ScreenPointerPhase = index == 0 ? .began : .moved
            let started = ContinuousClock.now
            try await stream.sendPointer(try ScreenPointerEvent(
                gestureID: gestureID,
                sequence: UInt64(index + 1),
                phase: phase,
                point: try NormalizedPoint(x: x, y: 0.5)
            ))
            durations.append(started.duration(to: .now))
            try await Task.sleep(for: .milliseconds(50))
        }
        let started = ContinuousClock.now
        try await stream.sendPointer(try ScreenPointerEvent(
            gestureID: gestureID,
            sequence: UInt64(points.count + 1),
            phase: .ended,
            point: try NormalizedPoint(x: 0.85, y: 0.5)
        ))
        durations.append(started.duration(to: .now))
        return durations
    }

    private static func normalizedCenter(
        _ frame: ScreenRect,
        viewport: ScreenRect
    ) throws -> NormalizedPoint {
        guard viewport.width > 0, viewport.height > 0 else {
            throw TrailClientError(
                code: .protocolMismatch,
                message: "The real iOS smoke received an empty viewport."
            )
        }
        let x = (frame.x + frame.width / 2 - viewport.x) / viewport.width
        let y = (frame.y + frame.height / 2 - viewport.y) / viewport.height
        return try NormalizedPoint(x: min(max(x, 0), 1), y: min(max(y, 0), 1))
    }

    private static func waitForElement(
        client: TrailClient,
        deviceID: String,
        applicationID: String,
        identifier: String,
        expectedValue: String? = nil
    ) async throws {
        for _ in 0 ..< 100 {
            let snapshot = try await client.capturePerceptionSnapshot(
                deviceID: deviceID,
                applicationID: applicationID
            )
            if snapshot.elements.contains(where: { element in
                guard element.accessibilityIdentifier == identifier else { return false }
                return expectedValue == nil || element.value == expectedValue
                    || element.label == expectedValue || element.title == expectedValue
            }) {
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TrailClientError(
            code: .timeout,
            message: "The real iOS smoke did not observe \(identifier) within five seconds.",
            retryable: true
        )
    }

    private static func waitForReady(_ probe: RealScreenStreamProbe) async throws {
        for _ in 0 ..< 200 {
            let snapshot = await probe.snapshot()
            if let failure = snapshot.failure { throw failure }
            if snapshot.ready, snapshot.chunkCount > 0 { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw TrailClientError(
            code: .timeout,
            message: "The real iOS screen stream did not become ready within ten seconds.",
            retryable: true
        )
    }

    private static func milliseconds(_ durations: [Duration]) -> String {
        durations.map { duration in
            let components = duration.components
            let value = Double(components.seconds) * 1_000
                + Double(components.attoseconds) / 1_000_000_000_000_000
            return String(format: "%.2f", value)
        }.joined(separator: ",")
    }
}

private actor RealScreenStreamProbe {
    struct Snapshot: Sendable {
        let ready: Bool
        let chunkCount: Int
        let failure: TrailClientError?
    }

    private var ready = false
    private var chunkCount = 0
    private var failure: TrailClientError?

    func record(_ event: ScreenStreamEvent) {
        switch event {
        case .ready:
            ready = true
        case .chunk:
            chunkCount += 1
        case .opened, .statistics, .companion, .touch, .reconnecting, .closed:
            break
        }
    }

    func fail(_ error: any Error) {
        if let error = error as? TrailClientError {
            failure = error
        } else {
            failure = TrailClientError(
                code: .hostTransportUnavailable,
                message: "The real iOS screen stream failed: \(String(describing: error))",
                retryable: true
            )
        }
    }

    func snapshot() -> Snapshot {
        Snapshot(
            ready: ready,
            chunkCount: chunkCount,
            failure: failure
        )
    }
}
