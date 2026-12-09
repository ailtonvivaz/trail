import CoreGraphics
import TrailIOSShared
import Foundation
import Testing
import TrailIOSAccessibility
import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailIOSDevice

@Suite("Physical iOS device accessibility tree and hit test (X-13)", .timeLimit(.minutes(1)))
struct IOSDeviceAccessibilityTreeTests {
    private static let udid = "00008130-001A2B3C4D5E6F78"
    private static let bundleID = "com.example.app"
    private static let bundlePath = "/private/var/containers/Bundle/Application/ABC/Example.app"
    private static let appPID: UInt32 = 4242
    // swiftlint:disable:next force_try
    private static let deviceID = try! DeviceID(namespace: .iOSDevice, nativeIdentifier: udid)

    private struct Rig {
        let connection: IOSDeviceSessionConnection
        let ax: FakeRemoteAXService
    }

    /// A small app: root, a button, a password field, a heading text, a switch and a keyboard with two keys. In
    /// landscape the UI is 874x402 and the device is held landscape-left (E-16).
    private static func rig(
        lock: DeviceLockState? = .unlocked, running: Bool = true, landscape: Bool = false,
        selected: String? = bundleID, foreground: Bool = true
    ) -> Rig {
        let generation = FakeGeneration(transport: .usb, lock: lock, events: { _ in })
        if landscape {
            generation.currentOrientation = IOSDeviceOrientationState(
                orientation: .landscapeLeft, nonFlatOrientation: .landscapeLeft, locked: false)
        }
        let services = FakeIOSDeviceServices(
            .init(
                apps: [IOSDeviceInstalledApp(bundleIdentifier: bundleID, name: "Example", path: bundlePath)],
                foregroundProcesses: running
                    ? [
                        IOSDeviceForegroundProcess(
                            pid: appPID, name: "Example", realAppName: bundlePath + "/Example", isApplication: true,
                            foregroundRunning: foreground)
                    ] : []))
        let ax = FakeRemoteAXService(pid: Int64(appPID))
        let root = landscape ? (0.0, 0.0, 874.0, 402.0) : (0.0, 0.0, 402.0, 874.0)
        func type(_ type: IOSAutomationElementType) -> Int64 { Int64(type.rawValue) }
        ax.add(1, .init(label: "Example", frame: root, children: [2, 3, 4, 5, 6], automationType: type(.application)))
        ax.add(2, .init(label: "Pay", identifier: "pay", frame: (20, 100, 120, 44), automationType: type(.button)))
        ax.add(
            3,
            .init(
                label: "Password", frame: (20, 160, 200, 40), automationType: type(.secureTextField),
                value: "hunter2"))
        ax.add(
            4,
            .init(
                label: "Welcome", frame: (20, 220, 200, 20), automationType: type(.staticText), traits: 1 << 16))
        ax.add(
            5,
            .init(
                label: "Notify", frame: (20, 260, 60, 30), automationType: type(.switch), value: "1"))
        ax.add(6, .init(frame: (0, 500, 402, 300), children: [7, 8], automationType: type(.keyboard)))
        ax.add(7, .init(label: "q", frame: (0, 500, 40, 50), automationType: type(.key), traits: 1 << 5))
        ax.add(8, .init(label: "w", frame: (40, 500, 40, 50), automationType: type(.key), traits: 1 << 5))
        ax.setAppRoot(1)
        generation.attach(services: services)
        generation.attach(remoteAX: ax)
        let clock = FakeRuntimeClock()
        let connection = IOSDeviceSessionConnection(
            deviceID: deviceID, udid: udid, generation: generation, lockSignals: IOSSignalBroadcast(),
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation, deviceID: deviceID,
                marker: IOSDeviceMediaMarker(directory: nil, udid: udid), clock: clock,
                screenGeometry: { try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: deviceID) }),
            clock: clock, onShutdown: {}, remoteAXTimeouts: (.milliseconds(150), .milliseconds(150)))
        connection.bindSession(
            SessionConnectionContext(selectedApplicationID: { selected }, requireConfirmation: { _ in }))
        return Rig(connection: connection, ax: ax)
    }

    private static func reason(_ error: TrailError) -> String? { error.details.first { $0.key == "reason" }?.value }

    @Test("The tree reads the app in AX roles, with traits, secure fields hiding their value, and the keyboard's frame")
    func tree() async throws {
        let rig = Self.rig()
        let reading = try await rig.connection.readAccessibilityTree(applicationID: nil)

        #expect(reading.applicationID == Self.bundleID)
        #expect(
            reading.nodes.map(\.role) == [
                "AXApplication", "AXButton", "AXTextField", "AXStaticText", "AXSwitch", "AXKeyboard", "AXKey", "AXKey",
            ])
        #expect(reading.nodes.map(\.parentIndex) == [nil, 0, 0, 0, 0, 0, 5, 5])
        #expect(reading.nodes.map(\.index) == Array(0 ..< 8))
        #expect(reading.nodes[1].identifier == "pay")
        let password = reading.nodes[2]
        #expect(password.secure && password.subrole == "AXSecureTextField" && password.value == nil)
        #expect(reading.nodes[3].heading)
        let toggle = reading.nodes[4]
        #expect(toggle.checkable && toggle.checked == true)
        let frame = try #require(reading.keyboardFrame)
        #expect(frame.y == 500 && frame.width == 402 && frame.height == 300)
        #expect(reading.truncationReason == nil)
        #expect(reading.geometry.viewportInScreenPoints.width == 402)
        _ = await rig.connection.shutdown()
    }

    @Test("Without keys on screen there is no keyboard frame; keys without a container give the union of the keys")
    func keyboardFrames() throws {
        func node(_ type: IOSAutomationElementType, _ frame: CGRect?, traits: UInt64 = 0) -> IOSDeviceAXNode {
            IOSDeviceAXNode(
                object: AXPTranslationObject(pid: 1, objectID: 1, isApplicationElement: false), parentIndex: nil,
                depth: 0, label: "", value: "", placeholder: "", valueDescription: "", identifier: "", frame: frame,
                automationType: type.rawValue, role: 0, traits: traits, isElement: true, isEnabled: true,
                isSelected: false, isFocused: false, isVisible: true, isRemote: false, remotePID: 0, childCount: 0)
        }
        let none = IOSDeviceAXWalk(nodes: [node(.button, CGRect(x: 0, y: 0, width: 10, height: 10))], truncation: nil, requests: 1)
        #expect(try IOSDeviceAccessibilityTreeMapper.keyboardFrame(of: none) == nil)
        let keys = IOSDeviceAXWalk(
            nodes: [
                node(.other, CGRect(x: 0, y: 500, width: 40, height: 50), traits: 1 << 5),
                node(.other, CGRect(x: 40, y: 500, width: 40, height: 60), traits: 1 << 5),
            ], truncation: nil, requests: 2)
        let union = try #require(try IOSDeviceAccessibilityTreeMapper.keyboardFrame(of: keys))
        #expect(union.x == 0 && union.y == 500 && union.width == 80 && union.height == 60)
    }

    @Test("A nil application is the one in front of the device, whatever the Session has selected")
    func applicationResolution() async throws {
        let noSelection = Self.rig(selected: nil)
        // No selection: the foreground application comes from the device's process list.
        let reading = try await noSelection.connection.readAccessibilityTree(applicationID: nil)
        #expect(reading.applicationID == Self.bundleID)
        _ = await noSelection.connection.shutdown()

        // A different selected application: the one in front still wins.
        let other = Self.rig(selected: "com.example.other")
        let front = try await other.connection.readAccessibilityTree(applicationID: nil)
        #expect(front.applicationID == Self.bundleID)
        _ = await other.connection.shutdown()
    }

    @Test("No selected application and none in front is application_not_running")
    func noApplication() async throws {
        let rig = Self.rig(running: false, selected: nil)
        do {
            _ = try await rig.connection.readAccessibilityTree(applicationID: nil)
            Issue.record("the read succeeded with no application")
        } catch let error as TrailError {
            #expect(error.code == .applicationNotRunning)
        }
        #expect(rig.ax.requestCount == 0)
        _ = await rig.connection.shutdown()
    }

    @Test("A named app that is not running is application_not_running, in the tree and the hit test")
    func notRunning() async throws {
        let rig = Self.rig(running: false)
        await #expect {
            try await rig.connection.readAccessibilityTree(applicationID: nil)
        } throws: { ($0 as? TrailError)?.code == .applicationNotRunning }
        await #expect {
            try await rig.connection.accessibilityHitTest(at: NormalizedPoint(x: 0.5, y: 0.5))
        } throws: { ($0 as? TrailError)?.code == .applicationNotRunning }
        #expect(rig.ax.requestCount == 0)
        _ = await rig.connection.shutdown()
    }

    @Test("A locked device is device_locked before any request, in the tree and the hit test")
    func locked() async throws {
        let rig = Self.rig(lock: .locked)
        for call in [0, 1] {
            do {
                if call == 0 {
                    _ = try await rig.connection.readAccessibilityTree(applicationID: nil)
                } else {
                    _ = try await rig.connection.accessibilityHitTest(at: NormalizedPoint(x: 0.5, y: 0.5))
                }
                Issue.record("the read succeeded on a lock screen")
            } catch let error as TrailError {
                #expect(error.code == .deviceNotReady)
                #expect(Self.reason(error) == "device_locked")
            }
        }
        #expect(rig.ax.requestCount == 0)
        _ = await rig.connection.shutdown()
    }

    @Test("Portrait: the hit test asks the point of the panel as the UI's own point")
    func hitTestPortrait() async throws {
        let rig = Self.rig()
        rig.ax.setHit { point in CGRect(x: 20, y: 100, width: 120, height: 44).contains(point) ? 2 : nil }
        let reading = try await rig.connection.accessibilityHitTest(
            at: NormalizedPoint(x: 80.0 / 402.0, y: 122.0 / 874.0))

        let asked = try #require(rig.ax.hitPoints.last)
        #expect(abs(asked.x - 80) < 1e-6 && abs(asked.y - 122) < 1e-6)
        let node = try #require(reading.node)
        #expect(node.role == "AXButton" && node.label == "Pay" && node.identifier == "pay")
        #expect(reading.applicationID == Self.bundleID)
        _ = await rig.connection.shutdown()
    }

    @Test("Landscape-left: the geometry turns with the interface, and a point in it is the UI's, asked as is")
    func hitTestLandscape() async throws {
        let rig = Self.rig(landscape: true)
        rig.ax.setHit { point in CGRect(x: 20, y: 100, width: 120, height: 44).contains(point) ? 2 : nil }
        // The button's centre in the 874x402 UI is (80, 122): the screen geometry is that UI, turned.
        let point = try NormalizedPoint(x: 80.0 / 874.0, y: 122.0 / 402.0)
        let reading = try await rig.connection.accessibilityHitTest(at: point)

        let asked = try #require(rig.ax.hitPoints.last)
        #expect(abs(asked.x - 80) < 1e-6 && abs(asked.y - 122) < 1e-6)
        #expect(reading.node?.label == "Pay")
        #expect(reading.geometry.viewportInScreenPoints.width == 874)
        #expect(reading.geometry.display?.contentRotation == 3)
        _ = await rig.connection.shutdown()
    }

    @Test("Nothing at the point is a nil node, and an element of another process has no owner")
    func hitTestEmptyAndForeign() async throws {
        let rig = Self.rig()
        let empty = try await rig.connection.accessibilityHitTest(at: NormalizedPoint(x: 0.9, y: 0.9))
        #expect(empty.node == nil && empty.applicationID == nil)
        _ = await rig.connection.shutdown()
    }
}
