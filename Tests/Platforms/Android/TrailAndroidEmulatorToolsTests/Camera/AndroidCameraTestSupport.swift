import Foundation
import TrailAndroidEmulator
import TrailAndroidEmulatorControl
import TrailAndroidShared
import TrailRuntime
import TrailRuntimeTestSupport
import TrailTools

@testable import TrailAndroidEmulatorTools

/// The canvas camera tests compose on (safe area 36×48): same 3:4 safe-area shape as the Emulator's
/// 640×480, 1/100 of the pixels. Debug swift-png encodes/decodes full-size canvases in seconds.
let androidCameraTestCanvas = AndroidCameraCanvas(width: 64, height: 48, background: .white)

let androidCameraBuiltInID = "1FD4B3A2-236E-492B-8CE5-255DD288CE50"
let androidCameraDeskID = "7626645E-4425-469E-9D8B-97E0FA59AC75"

func androidCameraDefaultHostCameras() -> [AndroidEmulatorHostCamera] {
    [
        AndroidEmulatorHostCamera(id: androidCameraBuiltInID, name: "FaceTime HD"),
        AndroidEmulatorHostCamera(id: androidCameraDeskID, name: "Desk Camera"),
    ]
}

struct AndroidCameraFakeControlFailure: Error {}

/// Stands in for the AVFoundation composer: writes a marker file per compose and records the fit.
actor AndroidCameraFakeVideoPreparer: AndroidCameraVideoPreparing {
    private var composed: [(source: String, fit: CameraSourceFit)] = []
    private var posters: [String] = []

    func compose(
        source: URL,
        to destination: URL,
        canvas _: AndroidCameraCanvas,
        fit: CameraSourceFit,
    ) async throws {
        composed.append((source.path, fit))
        try Data("composed \(fit.rawValue)".utf8).write(to: destination)
    }

    func posterPNG(of video: URL, canvas: AndroidCameraCanvas) async throws -> Data {
        posters.append(video.path)
        return try AndroidCameraPNG.solid(canvas: canvas)
    }

    func composedFits() -> [CameraSourceFit] { composed.map(\.fit) }
    func posterPaths() -> [String] { posters }
}

/// A running Emulator's control endpoint: holds the environment, records every `setEnvironment`.
actor AndroidCameraFakeControl: AndroidEmulatorControlling {
    private var current: [String: String]
    private var cameras: [AndroidEmulatorHostCamera]
    private var failSet = false
    private var failHostCameras = false
    private var reported: AndroidEmulatorCameraScene?
    private var setCalls: [[String: String]] = []
    private var hostCameraCalls = 0

    init(
        scene: AndroidEmulatorCameraScene = .off,
        hostCameras: [AndroidEmulatorHostCamera] = androidCameraDefaultHostCameras(),
    ) {
        current = scene.environment
        cameras = hostCameras
    }

    func environment() async throws -> [String: String] { current }

    func setEnvironment(_ environment: [String: String]) async throws {
        setCalls.append(environment)
        if failSet { throw AndroidCameraFakeControlFailure() }
        // A mismatching Emulator keeps showing its own scene whatever Trail asked for.
        current = reported?.environment ?? environment
    }

    private var gps = (latitude: 37.422, longitude: -122.084)

    func gpsFix() async throws -> (latitude: Double, longitude: Double) { gps }

    private var gpsSets: [(latitude: Double, longitude: Double)] = []
    private var fingerprintCalls: [(fingerID: Int, touching: Bool)] = []
    private var sensorCalls: [(sensor: AndroidEmulatorSensor, values: [Float])] = []
    private var failNextControlCall = false

    func setGpsFix(latitude: Double, longitude: Double) async throws {
        if failNextControlCall { failNextControlCall = false; throw AndroidCameraFakeControlFailure() }
        gpsSets.append((latitude, longitude))
        gps = (latitude, longitude)
    }

    func sendFingerprint(fingerID: Int, touching: Bool) async throws {
        if failNextControlCall { failNextControlCall = false; throw AndroidCameraFakeControlFailure() }
        fingerprintCalls.append((fingerID, touching))
    }

    func setSensor(_ sensor: AndroidEmulatorSensor, values: [Float]) async throws {
        sensorCalls.append((sensor, values))
    }

    func sensorValues(_ sensor: AndroidEmulatorSensor) async throws -> [Float] {
        sensorCalls.last { $0.sensor == sensor }?.values ?? [0, 0, 0]
    }

    func status() async throws -> AndroidEmulatorStatus {
        AndroidEmulatorStatus(version: "fake", uptimeMilliseconds: 0, booted: true, heartbeat: 0)
    }

    nonisolated func logcat() -> AsyncThrowingStream<AndroidEmulatorLogcatEntry, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    nonisolated func audioPackets() -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func failControlCall() { failNextControlCall = true }
    func recordedGpsSets() -> [(latitude: Double, longitude: Double)] { gpsSets }
    func recordedFingerprintCalls() -> [(fingerID: Int, touching: Bool)] { fingerprintCalls }

    /// The device's GPS fix changes outside Trail (`adb emu geo fix`, the extended controls).
    func moveGPS(latitude: Double, longitude: Double) { gps = (latitude, longitude) }

    func hostCameras() async throws -> [AndroidEmulatorHostCamera] {
        hostCameraCalls += 1
        if failHostCameras { throw AndroidCameraFakeControlFailure() }
        return cameras
    }

    /// The scene changes outside Trail (Android Studio, the extended controls).
    func showSceneOutsideTrail(_ scene: AndroidEmulatorCameraScene) { current = scene.environment }
    func failHostCameraCalls(_ fail: Bool = true) { failHostCameras = fail }
    func failNextSets(_ fail: Bool = true) { failSet = fail }
    /// Every later `setEnvironment` ends with the Emulator showing `scene` instead.
    func reportInsteadOfRequested(_ scene: AndroidEmulatorCameraScene?) { reported = scene }

    func recordedSetEnvironments() -> [[String: String]] { setCalls }
    func recordedSceneModes() -> [String] { setCalls.compactMap { $0["scene.mode"] } }
    func hostCameraCallCount() -> Int { hostCameraCalls }
    func shownScene() -> AndroidEmulatorCameraScene { AndroidEmulatorCameraScene(environment: current) }
}

/// A control whose `environment()` blocks until the test resumes that invocation.
actor AndroidCameraBarrierControl: AndroidEmulatorControlling {
    private var invocationCount = 0
    private var blocked: [Int: CheckedContinuation<[String: String], Never>] = [:]
    private var startWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]

    func environment() async throws -> [String: String] {
        let invocation = invocationCount
        invocationCount += 1
        resumeSatisfiedStartWaiters()
        return await withCheckedContinuation { continuation in
            blocked[invocation] = continuation
        }
    }

    func setEnvironment(_: [String: String]) async throws {}
    func gpsFix() async throws -> (latitude: Double, longitude: Double) { (37.422, -122.084) }
    func setGpsFix(latitude _: Double, longitude _: Double) async throws {}
    func sendFingerprint(fingerID _: Int, touching _: Bool) async throws {}
    func setSensor(_: AndroidEmulatorSensor, values _: [Float]) async throws {}
    func sensorValues(_: AndroidEmulatorSensor) async throws -> [Float] { [0, 0, 0] }
    func status() async throws -> AndroidEmulatorStatus {
        AndroidEmulatorStatus(version: "fake", uptimeMilliseconds: 0, booted: true, heartbeat: 0)
    }
    nonisolated func logcat() -> AsyncThrowingStream<AndroidEmulatorLogcatEntry, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    nonisolated func audioPackets() -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error> {
        AsyncThrowingStream { $0.finish() }
    }

    func hostCameras() async throws -> [AndroidEmulatorHostCamera] { [] }

    func waitForInvocationCount(_ expectedCount: Int) async {
        guard invocationCount < expectedCount else { return }
        await withCheckedContinuation { continuation in
            startWaiters[expectedCount, default: []].append(continuation)
        }
    }

    @discardableResult
    func resumeInvocation(_ invocation: Int, scene: AndroidEmulatorCameraScene) -> Bool {
        guard let continuation = blocked.removeValue(forKey: invocation) else { return false }
        continuation.resume(returning: scene.environment)
        return true
    }

    private func resumeSatisfiedStartWaiters() {
        for count in startWaiters.keys.filter({ $0 <= invocationCount }) {
            for continuation in startWaiters.removeValue(forKey: count) ?? [] {
                continuation.resume()
            }
        }
    }
}

/// Answers `target(avdName:)` with whatever the test last chose.
final class AndroidCameraFakeLocator: AndroidCameraEmulatorLocating, @unchecked Sendable {
    private let lock = NSLock()
    private var current: AndroidCameraEmulatorTarget

    init(_ target: AndroidCameraEmulatorTarget) { current = target }

    func target(for _: ToolSessionContext) throws -> AndroidCameraEmulatorTarget { lock.withLock { current } }
    func set(_ target: AndroidCameraEmulatorTarget) { lock.withLock { current = target } }
}

/// Answers the adb calls the provider's boot fence makes; nothing else runs.
actor AndroidCameraTestCommandExecutor: AndroidCommandExecuting {
    private let avdName: String?
    private let serial: String
    private let bootIdentities: [String]
    private var bootIdentityReadCount = 0
    private var commands: [AndroidCommand] = []

    init(
        avdName: String? = nil,
        serial: String = "emulator-5554",
        bootIdentities: [String] = [],
    ) {
        self.avdName = avdName
        self.serial = serial
        self.bootIdentities = bootIdentities
    }

    func run(
        _ command: AndroidCommand,
        timeoutNanoseconds _: UInt64,
    ) async throws -> AndroidCommandResult {
        commands.append(command)
        let standardOutput: String = if avdName != nil, command.arguments == ["devices", "-l"] {
            "List of devices attached\n\(serial) device transport_id:1\n"
        } else if let avdName, command.arguments == ["-s", serial, "emu", "avd", "name"] {
            "\(avdName)\nOK\n"
        } else if avdName != nil,
                  command.arguments == ["-s", serial, "shell", "getprop", "sys.boot_completed"]
        {
            "1\n"
        } else if avdName != nil,
                  command.arguments
                  == ["-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id"]
        {
            "\(nextBootIdentity())\n"
        } else {
            ""
        }
        return AndroidCommandResult(
            termination: .exited(0),
            standardOutput: standardOutput,
            standardError: "",
        )
    }

    func recordedCommands() -> [AndroidCommand] { commands }

    private func nextBootIdentity() -> String {
        guard !bootIdentities.isEmpty else { return "" }
        let index = min(bootIdentityReadCount, bootIdentities.count - 1)
        bootIdentityReadCount += 1
        return bootIdentities[index]
    }
}

let androidCameraTestBootIdentity = "11111111-1111-4111-8111-111111111111"
let androidCameraChangedBootIdentity = "22222222-2222-4222-8222-222222222222"

func androidCameraDeviceID(_ avdName: String = "Pixel_9_API_36") throws -> DeviceID {
    try DeviceID(namespace: .androidEmulator, nativeIdentifier: avdName)
}

/// Opens an `AndroidCameraSessionFixture` for `body` and closes it on every exit path.
func withAndroidCameraSessionFixture(
    avdName: String = "Pixel_9_API_36",
    bootIdentity: String = androidCameraTestBootIdentity,
    _ body: (AndroidCameraSessionFixture) async throws -> Void,
) async throws {
    let fixture = try await AndroidCameraSessionFixture.make(avdName: avdName, bootIdentity: bootIdentity)
    try await closingOnExit(fixture.close) { try await body(fixture) }
}

/// Created only through `withAndroidCameraSessionFixture`, which guarantees the close.
struct AndroidCameraSessionFixture {
    let runtime: RuntimeCoordinator
    let handle: SessionHandle

    var context: ToolSessionContext { ToolSessionContext(access: handle.access) }

    fileprivate static func make(
        avdName: String = "Pixel_9_API_36",
        bootIdentity: String = androidCameraTestBootIdentity,
    ) async throws -> Self {
        let deviceID = try androidCameraDeviceID(avdName)
        let device = try DeviceDescriptor(
            deviceID: deviceID,
            platform: .android,
            environment: .emulator,
            name: "Pixel 9",
            runtime: "Android 16",
            observedState: .started,
            bootIdentity: bootIdentity,
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: 1,
        )
        let adapter = FakeSessionAdapter(
            adapterID: "android-camera-tests",
            namespace: .androidEmulator,
            devices: [device],
        )
        let instanceID = UUID().uuidString
        let runtime = try RuntimeCoordinator(
            daemonBootID: "android-camera-tests-\(instanceID)",
            adapters: [adapter],
        )
        let owner = try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: instanceID,
            operation: "tools.camera",
            correlationID: "camera-\(instanceID)",
        )
        let handle = try await runtime.openSession(deviceID: deviceID, owner: owner)
        return Self(runtime: runtime, handle: handle)
    }

    func close() async {
        await handle.close()
        _ = await runtime.shutdown()
    }
}

func androidCameraHostTools() -> AndroidHostToolResolution {
    AndroidHostToolResolution(
        adb: AndroidResolvedHostTool(
            tool: .adb,
            executablePath: "/test/adb",
            source: .explicitOverride,
            searchAttempts: [],
        ),
        emulator: AndroidResolvedHostTool(
            tool: .emulator,
            executablePath: "/test/emulator",
            source: .explicitOverride,
            searchAttempts: [],
        ),
    )
}

func withCameraSandbox<T>(_ body: (URL) throws -> T) throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-android-camera-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    do {
        let result = try body(directory)
        try FileManager.default.removeItem(at: directory)
        return result
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

func withCameraAsyncSandbox<T>(
    _ body: (URL) async throws -> T,
) async throws -> T {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("trail-android-camera-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    do {
        let result = try await body(directory)
        try FileManager.default.removeItem(at: directory)
        return result
    } catch {
        try? FileManager.default.removeItem(at: directory)
        throw error
    }
}

/// A fixed host camera inventory (the AVFoundation devices the Emulator would also list).
struct AndroidCameraFixedInventory: HostCameraInventory {
    let state: HostCameraAuthorizationState
    let list: [HostCameraInventoryEntry]

    init(state: HostCameraAuthorizationState = .authorized, entries: [HostCameraInventoryEntry]) {
        self.state = state
        list = entries
    }

    func authorization() -> HostCameraAuthorizationState { state }
    func requestAuthorizationIfNeeded() async -> HostCameraAuthorizationState { state }
    func entries() -> [HostCameraInventoryEntry] { list }
}

/// What the host inventory (AVFoundation) reports when the Emulator is not running: the same cameras.
func androidCameraInventory(
    matching cameras: [AndroidEmulatorHostCamera],
    target: CameraFixtureTarget,
    explicit: (any HostCameraInventory)?
) -> (any HostCameraInventory)? {
    if let explicit { return explicit }
    guard case .staged = target else { return nil }
    return AndroidCameraFixedInventory(
        entries: cameras.map { HostCameraInventoryEntry(uniqueID: $0.id, name: $0.name, kind: .unknown) })
}

/// A macOS camera prompt nobody answers: the request never returns.
struct AndroidCameraUnansweredInventory: HostCameraInventory {
    func authorization() -> HostCameraAuthorizationState { .notDetermined }
    func requestAuthorizationIfNeeded() async -> HostCameraAuthorizationState {
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
        return .notDetermined
    }
    func entries() -> [HostCameraInventoryEntry] { [] }
}
