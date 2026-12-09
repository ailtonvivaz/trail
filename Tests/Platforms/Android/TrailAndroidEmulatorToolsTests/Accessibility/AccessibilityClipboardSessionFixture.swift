import TrailRuntime
import TrailRuntimeTestSupport

@testable import TrailAndroidEmulator
@testable import TrailAndroidShared

actor AccessibilityClipboardProbeConnection:
    DeviceSessionConnection,
    AndroidRunnerAccessibilityToolsConnection,
    AndroidRunnerClipboardToolsConnection
{
    private let geometry: ScreenGeometry
    private let nodes: [AndroidRunnerAccessibilityNode]
    private let hitNode: AndroidRunnerAccessibilityNode?
    private let clipboardWriteByteCountAdjustment: Int
    private var clipboard: String
    private var lastHitPoint: NormalizedPoint?
    private var requestedTreeBounds: (nodeCount: Int, depth: Int)?

    init(
        geometry: ScreenGeometry,
        nodes: [AndroidRunnerAccessibilityNode],
        hitNode: AndroidRunnerAccessibilityNode?,
        clipboard: String,
        clipboardWriteByteCountAdjustment: Int = 0,
    ) {
        self.geometry = geometry
        self.nodes = nodes
        self.hitNode = hitNode
        self.clipboard = clipboard
        self.clipboardWriteByteCountAdjustment = clipboardWriteByteCountAdjustment
    }

    func ping() {}

    func shutdown() -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func captureAccessibilityTree(
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) -> AndroidRunnerAccessibilitySnapshot {
        requestedTreeBounds = (maximumNodeCount, maximumDepth)
        return AndroidRunnerAccessibilitySnapshot(geometry: geometry, nodes: nodes)
    }

    func hitTestAccessibility(
        at point: NormalizedPoint,
        maximumNodeCount: Int,
        maximumDepth: Int,
    ) -> AndroidRunnerAccessibilityHitTest {
        lastHitPoint = point
        requestedTreeBounds = (maximumNodeCount, maximumDepth)
        return AndroidRunnerAccessibilityHitTest(geometry: geometry, node: hitNode)
    }

    func readClipboard() -> String { clipboard }

    func writeClipboard(_ text: String) -> Int {
        clipboard = text
        return text.utf8.count + clipboardWriteByteCountAdjustment
    }

    func observedHitPoint() -> NormalizedPoint? { lastHitPoint }

    func observedTreeBounds() -> (nodeCount: Int, depth: Int)? { requestedTreeBounds }
}

struct AccessibilityClipboardProbeAdapter: SessionAdapter {
    let adapterID = "android-tools-accessibility-clipboard-probe"
    let namespace = DeviceNamespace.androidEmulator
    let device: DeviceDescriptor
    let connection: AccessibilityClipboardProbeConnection

    func discoverDevices() async throws -> [DeviceDescriptor] { [device] }

    func resolveDevice(_ deviceID: DeviceID) async throws -> DeviceDescriptor {
        guard deviceID == device.deviceID else {
            throw TrailError(code: .deviceNotFound, message: "Probe device not found.")
        }
        return device
    }

    func createSession(
        for _: DeviceDescriptor,
        token _: GenerationToken,
        policy _: RuntimePolicy,
    ) async throws -> any DeviceSessionConnection {
        connection
    }

    func recoverSessionAbsence(for _: DeviceID) async -> SessionTeardownReport {
        SessionTeardownReport(resourceAbsenceProven: true)
    }

    func shutdownAdapter() async -> [CleanupFailure] { [] }
}

/// Opens an `AccessibilityClipboardSessionFixture` for `body` and closes it on every exit path.
func withAccessibilityClipboardSessionFixture(
    clipboard: String = "seed",
    clipboardWriteByteCountAdjustment: Int = 0,
    _ body: (AccessibilityClipboardSessionFixture) async throws -> Void,
) async throws {
    let fixture = try await AccessibilityClipboardSessionFixture.make(clipboard: clipboard, clipboardWriteByteCountAdjustment: clipboardWriteByteCountAdjustment)
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

/// Created only through `withAccessibilityClipboardSessionFixture`, which guarantees the close.
struct AccessibilityClipboardSessionFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle
    let connection: AccessibilityClipboardProbeConnection

    fileprivate static func make(
        clipboard: String = "seed",
        clipboardWriteByteCountAdjustment: Int = 0,
    ) async throws -> Self {
        let deviceID = try DeviceID(
            namespace: .androidEmulator,
            nativeIdentifier: "Pixel_9_API_36",
        )
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel 9",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: "boot-android-tools-accessibility",
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 360, height: 800),
            pixelSize: ScreenPixelSize(width: 1080, height: 2400),
            scale: 3,
        )
        let root = AndroidRunnerAccessibilityNode(
            index: 0,
            parentIndex: nil,
            depth: 0,
            role: "android.widget.FrameLayout",
            subrole: nil,
            label: "Checkout",
            identifier: "app:id/root",
            value: nil,
            help: nil,
            placeholder: nil,
            roleDescription: "screen",
            frameInScreenPoints: geometry.viewportInScreenPoints,
            enabled: true,
            focused: false,
            selected: false,
            traitsRaw: nil,
            secure: false,
        )
        let password = try AndroidRunnerAccessibilityNode(
            index: 1,
            parentIndex: 0,
            depth: 1,
            role: "android.widget.EditText",
            subrole: "password",
            label: "Password",
            identifier: "app:id/password",
            value: nil,
            help: "Required",
            placeholder: "Enter password",
            roleDescription: "edit box",
            frameInScreenPoints: ScreenRect(x: 24, y: 120, width: 312, height: 48),
            enabled: true,
            focused: true,
            selected: false,
            traitsRaw: nil,
            secure: true,
        )
        let connection = AccessibilityClipboardProbeConnection(
            geometry: geometry,
            nodes: [root, password],
            hitNode: password,
            clipboard: clipboard,
            clipboardWriteByteCountAdjustment: clipboardWriteByteCountAdjustment,
        )
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-android-tools-accessibility",
            adapters: [AccessibilityClipboardProbeAdapter(device: device, connection: connection)],
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "android-tools-accessibility",
            operation: "tools.accessibility",
            correlationID: "correlation-android-tools-accessibility",
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        return Self(runtime: runtime, handle: handle, connection: connection)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}
