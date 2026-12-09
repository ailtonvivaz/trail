import Foundation
import TrailIOSShared
import Synchronization
import Testing
import TrailIOSAccessibility
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailIOSDevice

@Suite("Physical iOS device perception through the remote AX service", .timeLimit(.minutes(1)))
struct IOSDeviceSessionPerceptionTests {
    private static let udid = "00008130-001A2B3C4D5E6F78"
    private static let bundleID = "com.example.app"
    private static let bundlePath = "/private/var/containers/Bundle/Application/ABC/Example.app"
    private static let appPID: UInt32 = 4242
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)

    private struct Rig {
        let connection: IOSDeviceSessionConnection
        let generation: FakeGeneration
        let ax: FakeRemoteAXService
        let services: FakeIOSDeviceServices
        let clock: FakeRuntimeClock
    }

    /// A connection over a fake generation with a small tree: window-less app root with a button and a text.
    private static func rig(
        lock: DeviceLockState? = .unlocked,
        running: Bool = true,
        timeouts: (request: Duration, probe: Duration)? = (.milliseconds(150), .milliseconds(150))
    ) -> Rig {
        let generation = FakeGeneration(transport: .usb, lock: lock, events: { _ in })
        let services = FakeIOSDeviceServices(
            .init(
                apps: [IOSDeviceInstalledApp(bundleIdentifier: bundleID, name: "Example", path: bundlePath)],
                foregroundProcesses: running
                    ? [
                        IOSDeviceForegroundProcess(
                            pid: appPID, name: "Example", realAppName: bundlePath + "/Example", isApplication: true,
                            foregroundRunning: true)
                    ] : []))
        let ax = FakeRemoteAXService(pid: Int64(appPID))
        ax.add(
            1,
            .init(
                label: "Example", frame: (0, 0, 402, 874), children: [2, 3],
                automationType: Int64(IOSAutomationElementType.application.rawValue)))
        ax.add(
            2,
            .init(
                label: "Pay", identifier: "pay", frame: (20, 100, 120, 44),
                automationType: Int64(IOSAutomationElementType.button.rawValue)))
        ax.add(
            3,
            .init(
                label: "Total", frame: (20, 160, 200, 20),
                automationType: Int64(IOSAutomationElementType.staticText.rawValue)))
        ax.setAppRoot(1)
        generation.attach(services: services)
        generation.attach(remoteAX: ax)
        let clock = FakeRuntimeClock()
        let connection = IOSDeviceSessionConnection(
            deviceID: deviceID,
            udid: udid,
            generation: generation,
            lockSignals: IOSSignalBroadcast(),
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation,
                deviceID: deviceID,
                marker: IOSDeviceMediaMarker(directory: nil, udid: udid),
                clock: clock,
                screenGeometry: { try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: deviceID) }
            ),
            clock: clock,
            onShutdown: {},
            remoteAXTimeouts: timeouts
        )
        connection.bindSession(
            SessionConnectionContext(selectedApplicationID: { bundleID }, requireConfirmation: { _ in }))
        return Rig(connection: connection, generation: generation, ax: ax, services: services, clock: clock)
    }

    private static func request() throws -> PerceptionRequest { try PerceptionRequest(applicationID: bundleID) }

    private static func reason(_ error: TrailError) -> String? { error.details.first { $0.key == "reason" }?.value }

    private static func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 250 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("A capture maps the app's tree to roles, labels and frames")
    func snapshot() async throws {
        let rig = Self.rig()
        let observation = try await rig.connection.capturePerception(Self.request())

        #expect(rig.connection.perceptionScope == .application)
        #expect(observation.applicationID == Self.bundleID)
        #expect(observation.nodes.map(\.role) == [.application, .button, .text])
        #expect(observation.nodes.map(\.label) == ["Example", "Pay", "Total"])
        #expect(observation.nodes[1].accessibilityIdentifier == "pay")
        #expect(observation.nodes.map(\.parentIndex) == [nil, 0, 0])
        let frame = observation.nodes[1].frameInScreenPoints
        #expect(frame.x == 20 && frame.y == 100 && frame.width == 120 && frame.height == 44)
        #expect(observation.geometry.viewportInScreenPoints.width == 402)
        #expect(!observation.truncated)
        // The pid came from the process list, and only the app's own root was asked for.
        #expect(rig.ax.requestedPIDs == [Int64(Self.appPID)])
        _ = await rig.connection.shutdown()
    }

    @Test("A system alert over the app is the screen: a window owned by SpringBoard with the alert's buttons")
    func systemAlertOverTheApp() async throws {
        let rig = Self.rig()
        let springBoard: Int64 = 99
        rig.services.update {
            $0.foregroundProcesses.append(.init(
                pid: UInt32(springBoard), name: "SpringBoard",
                realAppName: "/System/Library/CoreServices/SpringBoard.app/SpringBoard"))
        }
        rig.ax.add(
            10,
            .init(
                label: "SpringBoard", children: [11, 12],
                automationType: Int64(IOSAutomationElementType.application.rawValue)))
        rig.ax.add(
            11,
            .init(
                label: "Permitir que o app acesse os contatos?", frame: (40, 380, 320, 60),
                automationType: Int64(IOSAutomationElementType.staticText.rawValue)))
        rig.ax.add(
            12,
            .init(
                label: "Continuar", frame: (200, 526, 140, 48),
                automationType: Int64(IOSAutomationElementType.button.rawValue)))
        rig.ax.setAppRoot(10, pid: springBoard)
        rig.ax.setOwner(12, pid: springBoard)
        rig.ax.setHit { _ in 12 }

        let observation = try await rig.connection.capturePerception(Self.request())
        #expect(observation.nodes.map(\.role) == [.window, .text, .button])
        #expect(observation.nodes[0].systemOwner == "com.apple.springboard")
        #expect(observation.nodes[2].label == "Continuar")
        // The hit test was asked at the centre of the app, and SpringBoard's root only after it answered there.
        #expect(rig.ax.hitPoints == [CGPoint(x: 201, y: 437)])
        #expect(rig.ax.requestedPIDs == [Int64(Self.appPID), springBoard])
        _ = await rig.connection.shutdown()
    }

    @Test("An unknown centre hit never opens a foreign process root or reads its attributes")
    func unknownCentreHit() async throws {
        let rig = Self.rig()
        rig.ax.add(4, .init(label: "Unidentified", frame: (100, 300, 200, 300)))
        rig.ax.setOwner(4, pid: 99)
        rig.ax.setHit { _ in 4 }

        let observation = try await rig.connection.capturePerception(Self.request())
        #expect(observation.nodes.map(\.role) == [.application, .button, .text])
        #expect(rig.ax.requestedPIDs == [Int64(Self.appPID)])
        #expect(rig.ax.requestTypes.filter { $0 == AXPRequestType.attributes.rawValue }.count == 3)
        _ = await rig.connection.shutdown()
    }

    @Test("A sideways interface turns the geometry like the simulator's: landscape viewport, panel's rotation")
    func turnedGeometry() throws {
        func panel(_ held: DevicePhysicalOrientation) throws -> ScreenGeometry {
            try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
                pixelSize: ScreenPixelSize(width: 1179, height: 2556), scale: 3, devicePhysicalOrientation: held)
        }
        let left = try IOSDeviceSessionConnection.turned(try panel(.landscapeLeft))
        #expect(left.viewportInScreenPoints.width == 852 && left.viewportInScreenPoints.height == 393)
        #expect(left.pixelSize == (try ScreenPixelSize(width: 2556, height: 1179)))
        #expect(left.display?.contentRotation == 3)
        #expect(left.display?.nativePixelSize == (try ScreenPixelSize(width: 1179, height: 2556)))
        #expect(left.devicePhysicalOrientation == .landscapeLeft)
        let right = try IOSDeviceSessionConnection.turned(try panel(.landscapeRight))
        #expect(right.display?.contentRotation == 1)
    }

    @Test("The app's own element at its centre is no overlay: only the app's tree is read")
    func appOnTop() async throws {
        let rig = Self.rig()
        rig.ax.setHit { _ in 2 }
        let observation = try await rig.connection.capturePerception(Self.request())
        #expect(observation.nodes.map(\.role) == [.application, .button, .text])
        #expect(rig.ax.requestedPIDs == [Int64(Self.appPID)])
        _ = await rig.connection.shutdown()
    }

    @Test("A visible hit omitted from the app tree keeps its role alongside the native controls")
    func visibleHitMissingFromTree() async throws {
        let rig = Self.rig()
        rig.services.update { $0.foregroundProcesses.append(.init(pid: 99, name: "com.apple.WebKit.WebContent")) }
        rig.ax.setOwner(4, pid: 99)
        rig.ax.add(4, .init(label: "Simulate", frame: (16, 655, 110, 48),
                            automationType: Int64(IOSAutomationElementType.button.rawValue)))
        rig.ax.setHit { point in point.x < 100 && point.y > 500 ? 4 : 2 }
        let observation = try await rig.connection.capturePerception(Self.request())
        #expect(observation.nodes.map(\.role) == [.application, .button, .text, .button])
        #expect(observation.nodes.last?.label == "Simulate")
        #expect(observation.truncationReason == "hit_test_only")
        #expect(rig.ax.requestedPIDs == [Int64(Self.appPID)])
        _ = await rig.connection.shutdown()
    }

    @Test("Relaunch clears the cached AX PID before the next read")
    func relaunchClearsCachedPID() async throws {
        let rig = Self.rig()
        let lookup = try #require(rig.connection.processLookup)
        #expect(try await lookup.processID(of: Self.bundleID) == Self.appPID)
        let nextPID = Self.appPID + 1
        rig.services.update {
            $0.foregroundProcesses = [
                .init(pid: nextPID, name: "Example", realAppName: Self.bundlePath + "/Example", foregroundRunning: true)
            ]
        }
        try await rig.connection.launchApplication(Self.bundleID, options: .init(relaunch: true))
        #expect(try await lookup.processID(of: Self.bundleID) == nextPID)
        _ = await rig.connection.shutdown()
    }

    @Test("A locked device is refused device_locked before any AX request")
    func locked() async throws {
        let rig = Self.rig(lock: .locked)
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded on a lock screen")
        } catch let error as TrailError {
            #expect(error.code == .deviceNotReady)
            #expect(Self.reason(error) == "device_locked")
        }
        #expect(rig.ax.requestCount == 0)
        #expect(rig.ax.transports.isEmpty, "the service is not even opened")
        _ = await rig.connection.shutdown()
    }

    @Test("An app root that is not visible and has no children is not in the foreground")
    func notForeground() async throws {
        let rig = Self.rig()
        rig.ax.add(1, .init(label: "", children: [], automationType: 2, isVisible: false))
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded for a background app")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotForeground)
        }
        // Only the root was read: no walk of a background app.
        #expect(rig.ax.requestTypes == [AXPRequestType.applicationObject.rawValue, AXPRequestType.attributes.rawValue])
        _ = await rig.connection.shutdown()
    }

    @Test("An app absent from the process list is not running, and nothing is asked of the service")
    func notRunning() async throws {
        let rig = Self.rig(running: false)
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded for an app that is not running")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotRunning)
        }
        #expect(rig.ax.requestCount == 0)
        _ = await rig.connection.shutdown()
    }

    @Test("A pid the service has no root for is not running")
    func rootGone() async throws {
        let rig = Self.rig()
        rig.generation.attach(remoteAX: FakeRemoteAXService(pid: Int64(Self.appPID)))
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded without a root")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotRunning)
        }
        _ = await rig.connection.shutdown()
    }

    @Test("A service that never answers is accessibility_service_unresponsive, after a fresh connection was tried")
    func silentService() async throws {
        let rig = Self.rig()
        rig.ax.setSilent(true)
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded against a silent service")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(Self.reason(error) == PhysicalDeviceDiagnostic.accessibilityServiceUnresponsive.rawValue)
            #expect(error.retryable)
        }
        #expect(rig.ax.transports.count == 2, "the first connection, then the probe's fresh one")
        _ = await rig.connection.shutdown()
    }

    @Test("Shutdown tells the phone accessibility is no longer needed, then closes the channel")
    func shutdownSaysGoodbye() async throws {
        let rig = Self.rig()
        _ = try await rig.connection.capturePerception(Self.request())
        let transport = try #require(rig.ax.transports.first)
        #expect(transport.selectors.filter { $0 == "clientNeedsAccessibility:" }.count == 1)

        _ = await rig.connection.shutdown()

        let calls = transport.written.filter { $0.selector == "clientNeedsAccessibility:" }
        #expect(calls.count == 2)
        if let argument = calls.last?.arguments.first { #expect(try KeyedArchive.decode(argument) == .bool(false)) }
        #expect(transport.isClosed)
        await #expect(throws: TrailError.self) { try await rig.connection.capturePerception(Self.request()) }
    }

    @Test("A connection whose generation offers no service has no accessibility tree")
    func noService() async throws {
        let rig = Self.rig()
        rig.generation.attach(remoteAX: nil)
        do {
            _ = try await rig.connection.capturePerception(Self.request())
            Issue.record("the capture succeeded without the service")
        } catch let error as TrailError {
            #expect(error.code == .capabilityUnavailable)
            #expect(Self.reason(error) == PhysicalDeviceDiagnostic.developerDiskImageMissing.rawValue)
        }
        _ = await rig.connection.shutdown()
    }

    @Test("Content changes signal when the tree differs between polls, and nothing is polled without a subscriber")
    func contentChanges() async throws {
        let rig = Self.rig()
        #expect(rig.ax.requestCount == 0)
        let stream = try await rig.connection.screenContentChanges()
        let yields = Mutex(0)
        let consumer = Task {
            for await _ in stream { yields.withLock { $0 += 1 } }
        }
        let interval: UInt64 = 1_000_000_000

        // The first poll only sets the baseline.
        await rig.clock.waitForSleep(untilMonotonicNanoseconds: interval)
        let baseline = rig.ax.requestCount
        #expect(baseline > 0)
        #expect(yields.withLock { $0 } == 0)

        // An unchanged tree does not signal.
        rig.clock.advance(to: interval)
        await rig.clock.waitForSleep(untilMonotonicNanoseconds: 2 * interval)
        #expect(rig.ax.requestCount > baseline)
        #expect(yields.withLock { $0 } == 0)

        // A changed label does.
        rig.ax.update(3) { $0.label = "Total: 12" }
        rig.clock.advance(to: 2 * interval)
        await Self.waitUntil { yields.withLock { $0 } == 1 }
        #expect(yields.withLock { $0 } == 1)

        // Dropping the subscriber stops the polling.
        await rig.clock.waitForSleep(untilMonotonicNanoseconds: 3 * interval)
        consumer.cancel()
        await consumer.value
        try? await Task.sleep(for: .milliseconds(50))
        let stopped = rig.ax.requestCount
        rig.clock.advance(to: 10 * interval)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(rig.ax.requestCount == stopped)
        _ = await rig.connection.shutdown()
    }
}
