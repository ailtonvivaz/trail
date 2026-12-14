import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import SwiftProtobuf
import Synchronization
import TrailRuntime

/// The one long-lived gRPC connection to a Trail-started Emulator. Every call Trail makes on the
/// Emulator shares its HTTP/2 connection: the screen stream, screenshots, the fold and sensors,
/// the camera scene and the GPS. A hinge sweep sends tens of calls a second and the screen stream
/// lives for the whole Session, which a connection per call cannot sustain.
///
/// The owner (the device Session) closes it; the capability protocols it conforms to do not own
/// its lifetime.
public final class AndroidEmulatorConnection: AndroidEmulatorControlling, AndroidEmulatorScreenCapturing,
    AndroidEmulatorFoldControlling, AndroidEmulatorInputting
{
    private typealias Controller = Android_Emulation_Control_EmulatorController
        .Client<HTTP2ClientTransport.Posix>

    private let client: GRPCClient<HTTP2ClientTransport.Posix>
    private let controller: Controller
    private let metadata: Metadata
    private let timeout: Duration?
    public let avdName: String
    /// `sendTouch`'s coordinate space (`AndroidEmulatorTouchPanel`), read once at open.
    public let touchPanel: AndroidEmulatorTouchPanel?
    /// False when the running Emulator has no audio output (`AndroidEmulatorAudioOutput`), read once at open.
    private let hasAudioOutput: Bool
    /// False when the running Emulator has no hardware keyboard (`AndroidEmulatorHardwareKeyboard`), read once at
    /// open.
    public let hasHardwareKeyboard: Bool
    private let connections: Task<Void, Never>
    /// Open server streams (screen frames, notifications). A graceful shutdown waits for every RPC
    /// in flight and these never end on their own, so `close()` cancels them first.
    private let streams = OpenStreams()

    private final class OpenStreams: Sendable {
        struct State {
            var next = 0
            var tasks: [Int: Task<Void, Never>] = [:]
            var closed = false
        }

        let state = Mutex(State())

        /// Registers a stream task; false when the connection already closed (the task is then
        /// cancelled by the caller).
        func admit(_ makeTask: (_ id: Int) -> Task<Void, Never>) -> Task<Void, Never>? {
            let id = state.withLock { state -> Int in
                state.next += 1
                return state.next
            }
            let task = makeTask(id)
            let accepted = state.withLock { state -> Bool in
                guard !state.closed else { return false }
                state.tasks[id] = task
                return true
            }
            if !accepted {
                task.cancel()
                return nil
            }
            return task
        }

        func remove(_ id: Int) {
            _ = state.withLock { $0.tasks.removeValue(forKey: id) }
        }

        func closeAll() -> [Task<Void, Never>] {
            state.withLock { state in
                state.closed = true
                return Array(state.tasks.values)
            }
        }

        var isClosed: Bool { state.withLock { $0.closed } }
    }

    /// Opens the connection (lazily: the first call connects). `timeout` bounds each unary call;
    /// streams have none. Throws `capability_unavailable` for an Emulator Trail did not start: it
    /// has no token, and its endpoint expects a signed JWT Trail does not mint.
    public init(endpoint: AndroidEmulatorControlEndpoint, timeout: Duration? = .seconds(5)) throws {
        guard let token = endpoint.token else {
            throw Self.tokenUnavailable(avd: endpoint.avdName)
        }
        let transport = try HTTP2ClientTransport.Posix(
            target: .ipv4(address: "127.0.0.1", port: endpoint.port),
            transportSecurity: .plaintext
        )
        let client = GRPCClient(transport: transport)
        var metadata = Metadata()
        metadata.addString("Bearer \(token)", forKey: "authorization")
        self.client = client
        controller = Controller(wrapping: client)
        self.metadata = metadata
        self.timeout = timeout
        avdName = endpoint.avdName
        let avd = endpoint.avdName
        touchPanel = endpoint.avdDirectory.flatMap(AndroidEmulatorTouchPanel.read(avdDirectory:))
        hasAudioOutput = endpoint.avdDirectory.flatMap(AndroidEmulatorAudioOutput.isOn(avdDirectory:)) ?? true
        hasHardwareKeyboard = endpoint.avdDirectory.flatMap(AndroidEmulatorHardwareKeyboard.isOn(avdDirectory:)) ?? true
        if touchPanel == nil {
            // Input then uses the lit panel's own pixels: right on a single-panel device, off on a folded one.
            Self.debugLog(
                "android_emulator_touch_panel_unavailable",
                ["avd": avd, "hasAVDDirectory": String(endpoint.avdDirectory != nil)]
            )
        }
        connections = Task {
            do {
                try await client.runConnections()
            } catch {
                // Calls in flight fail with their own RPC error; this records why the loop ended.
                Self.debugLog(
                    "android_emulator_connection_ended",
                    ["avd": avd, "causeType": String(reflecting: type(of: error))]
                )
            }
        }
    }

    /// Opens a connection for `body` alone and closes it after. For callers that hold no Session
    /// (a tool resolving the Emulator by AVD name); a Session reuses its own connection instead.
    public static func withConnection<Result: Sendable>(
        endpoint: AndroidEmulatorControlEndpoint,
        timeout: Duration? = .seconds(5),
        _ body: (AndroidEmulatorConnection) async throws -> Result
    ) async throws -> Result {
        let connection = try AndroidEmulatorConnection(endpoint: endpoint, timeout: timeout)
        do {
            let result = try await body(connection)
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// Cancels the open streams, lets unary calls in flight finish, and closes the connection.
    /// Idempotent; calls after it fail.
    public func close() async {
        let open = streams.closeAll()
        for task in open { task.cancel() }
        for task in open { await task.value }
        client.beginGracefulShutdown()
        await connections.value
    }

    // MARK: - Environment, cameras, GPS

    public func environment() async throws -> [String: String] {
        try await invoke("getEnvironment") { controller, metadata, options in
            try await controller.getEnvironment(Google_Protobuf_Empty(), metadata: metadata, options: options)
                .environment
        }
    }

    public func setEnvironment(_ environment: [String: String]) async throws {
        let request = Android_Emulation_Control_Environment.with { $0.environment = environment }
        _ = try await invoke("setEnvironment") { controller, metadata, options in
            try await controller.setEnvironment(request, metadata: metadata, options: options)
        }
    }

    public func hostCameras() async throws -> [AndroidEmulatorHostCamera] {
        try await invoke("getHostCameras") { controller, metadata, options in
            try await controller.getHostCameras(Google_Protobuf_Empty(), metadata: metadata, options: options)
                .cameras.map { AndroidEmulatorHostCamera(id: $0.id, name: $0.displayName) }
        }
    }

    public func gpsFix() async throws -> (latitude: Double, longitude: Double) {
        let state = try await invoke("getGps") { controller, metadata, options in
            try await controller.getGps(Google_Protobuf_Empty(), metadata: metadata, options: options)
        }
        return (state.latitude, state.longitude)
    }

    public func setGpsFix(latitude: Double, longitude: Double) async throws {
        let request = Android_Emulation_Control_GpsState.with {
            // Without this the Emulator's location UI keeps overriding the fix at 1 Hz.
            $0.passiveUpdate = true
            $0.latitude = latitude
            $0.longitude = longitude
        }
        _ = try await invoke("setGps") { controller, metadata, options in
            try await controller.setGps(request, metadata: metadata, options: options)
        }
    }

    public func sendFingerprint(fingerID: Int, touching: Bool) async throws {
        let request = Android_Emulation_Control_Fingerprint.with {
            $0.isTouching = touching
            $0.touchID = Int32(clamping: fingerID)
        }
        _ = try await invoke("sendFingerprint") { controller, metadata, options in
            try await controller.sendFingerprint(request, metadata: metadata, options: options)
        }
    }

    public func setSensor(_ sensor: AndroidEmulatorSensor, values: [Float]) async throws {
        let request = Android_Emulation_Control_SensorValue.with {
            $0.target = sensor.wireType
            $0.value = .with { $0.data = values }
        }
        _ = try await invoke("setSensor") { controller, metadata, options in
            try await controller.setSensor(request, metadata: metadata, options: options)
        }
    }

    public func sensorValues(_ sensor: AndroidEmulatorSensor) async throws -> [Float] {
        let request = Android_Emulation_Control_SensorValue.with { $0.target = sensor.wireType }
        let value = try await invoke("getSensor") { controller, metadata, options in
            try await controller.getSensor(request, metadata: metadata, options: options)
        }
        guard value.status == .ok else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android Emulator does not report this sensor.",
                details: [
                    .init(key: "operation", value: "getSensor"),
                    .init(key: "status", value: String(describing: value.status)),
                    .init(key: "avd", value: avdName),
                ]
            )
        }
        return value.value.data
    }

    public func status() async throws -> AndroidEmulatorStatus {
        let status = try await invoke("getStatus") { controller, metadata, options in
            try await controller.getStatus(Google_Protobuf_Empty(), metadata: metadata, options: options)
        }
        return AndroidEmulatorStatus(
            version: status.version,
            uptimeMilliseconds: status.uptime,
            booted: status.booted,
            heartbeat: status.heartbeat
        )
    }

    // MARK: - Logcat

    public func logcat() -> AsyncThrowingStream<AndroidEmulatorLogcatEntry, any Error> {
        let request = Android_Emulation_Control_LogMessage.with { $0.sort = .text }
        return serverStream("streamLogcat", bufferingPolicy: .unbounded) { controller, metadata, yield in
            try await controller.streamLogcat(request, metadata: metadata, options: .defaults) { response in
                for try await message in response.messages {
                    // The Emulator's `Parsed` sort returns no entries on 37.2 (measured); the text
                    // form carries one `threadtime` line per message.
                    let line = message.contents.trimmingCharacters(in: .newlines)
                    if !line.isEmpty { yield(AndroidEmulatorLogcatEntry(threadtimeLine: line)) }
                }
            }
        }
    }

    // MARK: - Audio

    /// The guest's sound as the person hears it (the device volume applies): 48 kHz stereo signed 16-bit PCM,
    /// in real time. Packets can be absent while the guest is quiet. Ends with the connection, the stream's
    /// cancellation or a failure. An Emulator running without audio output fails at once with
    /// `capability_unavailable`: it has no sound to send.
    public func audioPackets() -> AsyncThrowingStream<AndroidEmulatorAudioPacket, any Error> {
        guard hasAudioOutput else {
            return AsyncThrowingStream { $0.finish(throwing: Self.audioOutputOff(avd: avdName)) }
        }
        let request = Android_Emulation_Control_AudioFormat.with {
            $0.samplingRate = 48_000
            $0.channels = .stereo
            $0.format = .audFmtS16
            $0.mode = .modeRealTime
        }
        return serverStream("streamAudio", bufferingPolicy: .unbounded) { controller, metadata, yield in
            try await controller.streamAudio(request, metadata: metadata, options: .defaults) { response in
                for try await packet in response.messages where !packet.audio.isEmpty {
                    yield(AndroidEmulatorAudioPacket(
                        pcm: packet.audio,
                        timestampMicroseconds: packet.timestamp
                    ))
                }
            }
        }
    }

    // MARK: - Screen

    public func screenshot(
        format: AndroidEmulatorScreenPixelFormat,
        maximumWidth: Int = 0,
        maximumHeight: Int = 0,
        display: Int = 0
    ) async throws -> AndroidEmulatorScreenFrame {
        try await screenshot(
            format: format, maximumWidth: maximumWidth, maximumHeight: maximumHeight, display: display,
            timeout: timeout
        )
    }

    /// One frame within the caller's own deadline (a screenshot spends what remains of its budget).
    public func screenshot(
        format: AndroidEmulatorScreenPixelFormat,
        maximumWidth: Int = 0,
        maximumHeight: Int = 0,
        display: Int = 0,
        timeout: Duration?
    ) async throws -> AndroidEmulatorScreenFrame {
        let request = Self.imageFormat(format, maximumWidth, maximumHeight, display)
        let image = try await invoke("getScreenshot", allowingFrames: true, timeout: timeout) {
            controller, metadata, options in
            try await controller.getScreenshot(request, metadata: metadata, options: options)
        }
        return Self.frame(image, receivedAt: Date())
    }

    public func screenFrames(
        format: AndroidEmulatorScreenPixelFormat,
        maximumWidth: Int = 0,
        maximumHeight: Int = 0,
        display: Int = 0,
        sharedMemoryHandle: String? = nil,
        bufferingPolicy: AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error>.Continuation
            .BufferingPolicy = .bufferingNewest(1)
    ) -> AsyncThrowingStream<AndroidEmulatorScreenFrame, any Error> {
        var format = Self.imageFormat(format, maximumWidth, maximumHeight, display)
        if let sharedMemoryHandle {
            format.transport = .with {
                $0.channel = .mmap
                $0.handle = sharedMemoryHandle
            }
        }
        let request = format
        let options = Self.allowingFrames(.defaults)
        return serverStream("streamScreenshot", bufferingPolicy: bufferingPolicy) { controller, metadata, yield in
            try await controller.streamScreenshot(request, metadata: metadata, options: options) { response in
                for try await image in response.messages {
                    yield(Self.frame(image, receivedAt: Date()))
                }
            }
        }
    }

    // MARK: - Input

    public func sendTouch(_ touches: [AndroidEmulatorTouch], display: Int = 0) async throws {
        let request = Android_Emulation_Control_TouchEvent.with {
            $0.display = Int32(clamping: display)
            $0.touches = touches.map { touch in
                .with {
                    $0.x = Int32(clamping: touch.x)
                    $0.y = Int32(clamping: touch.y)
                    $0.identifier = Int32(clamping: touch.identifier)
                    $0.pressure = Int32(clamping: touch.pressure)
                }
            }
        }
        _ = try await invoke("sendTouch") { controller, metadata, options in
            try await controller.sendTouch(request, metadata: metadata, options: options)
        }
    }

    public func sendKey(_ key: AndroidEmulatorKey) async throws {
        let request = Android_Emulation_Control_KeyboardEvent.with {
            switch key {
            case let .press(name):
                $0.eventType = .keypress
                $0.key = name
            case let .down(name):
                $0.eventType = .keydown
                $0.key = name
            case let .up(name):
                $0.eventType = .keyup
                $0.key = name
            case let .text(text):
                $0.text = text
            }
        }
        _ = try await invoke("sendKey") { controller, metadata, options in
            try await controller.sendKey(request, metadata: metadata, options: options)
        }
    }

    // MARK: - Fold and sensors

    public func hingeAngle() async throws -> Double {
        let value = try await physicalModel(.hingeAngle0, operation: "getPhysicalModel.hinge")
        guard let angle = value.value.data.first else {
            throw Self.unexpected("getPhysicalModel.hinge", avd: avdName, reason: "hinge_value_missing")
        }
        return Double(angle)
    }

    public func setHingeAngle(_ degrees: Double) async throws {
        try await setPhysicalModel(.hingeAngle0, [Float(degrees)], operation: "setPhysicalModel.hinge")
    }

    public func posture() async throws -> AndroidEmulatorPosture? {
        let value = try await physicalModel(.posture, operation: "getPhysicalModel.posture")
        return value.value.data.first.flatMap { Self.posture(number: Int($0)) }
    }

    public func setPosture(_ posture: AndroidEmulatorPosture) async throws {
        let request = Android_Emulation_Control_Posture.with { $0.value = Self.postureValue(posture) }
        _ = try await invoke("setPosture") { controller, metadata, options in
            try await controller.setPosture(request, metadata: metadata, options: options)
        }
    }

    public func rotation() async throws -> AndroidEmulatorRotation {
        let value = try await physicalModel(.rotation, operation: "getPhysicalModel.rotation")
        return try Self.rotation(from: value.value.data, avd: avdName)
    }

    public func setRotation(_ rotation: AndroidEmulatorRotation) async throws {
        try await setPhysicalModel(
            .rotation,
            [Float(rotation.x), Float(rotation.y), Float(rotation.z)],
            operation: "setPhysicalModel.rotation"
        )
    }

    public func postureChanges() -> AsyncThrowingStream<AndroidEmulatorPosture?, any Error> {
        serverStream("streamNotification", bufferingPolicy: .unbounded) { controller, metadata, yield in
            try await controller.streamNotification(Google_Protobuf_Empty(), metadata: metadata) { response in
                for try await notification in response.messages {
                    guard case let .posture(posture)? = notification.type else { continue }
                    yield(Self.posture(number: posture.value.rawValue))
                }
            }
        }
    }

    // MARK: - Mapping (pure, unit-tested)

    static func posture(number: Int) -> AndroidEmulatorPosture? {
        switch Android_Emulation_Control_Posture.PostureValue(rawValue: number) {
        case .postureClosed: .closed
        case .postureHalfOpened: .halfOpened
        case .postureOpened: .opened
        case .postureFlipped: .flipped
        case .postureTent: .tent
        default: nil
        }
    }

    static func postureValue(_ posture: AndroidEmulatorPosture) -> Android_Emulation_Control_Posture.PostureValue {
        switch posture {
        case .closed: .postureClosed
        case .halfOpened: .postureHalfOpened
        case .opened: .postureOpened
        case .flipped: .postureFlipped
        case .tent: .postureTent
        }
    }

    static func rotation(from data: [Float], avd: String) throws -> AndroidEmulatorRotation {
        guard data.count >= 3 else {
            throw unexpected("getPhysicalModel.rotation", avd: avd, reason: "rotation_value_incomplete")
        }
        // The model reports -0.0 and angles past ±180 as it accumulated them; Trail keeps them as read.
        return AndroidEmulatorRotation(x: Double(data[0]), y: Double(data[1]), z: Double(data[2]))
    }

    static func imageFormat(
        _ format: AndroidEmulatorScreenPixelFormat,
        _ maximumWidth: Int,
        _ maximumHeight: Int,
        _ display: Int
    ) -> Android_Emulation_Control_ImageFormat {
        .with {
            $0.format = switch format {
            case .rgb888: .rgb888
            case .rgba8888: .rgba8888
            case .png: .png
            }
            $0.width = UInt32(clamping: max(0, maximumWidth))
            $0.height = UInt32(clamping: max(0, maximumHeight))
            $0.display = UInt32(clamping: max(0, display))
        }
    }

    static func frame(_ image: Android_Emulation_Control_Image, receivedAt: Date) -> AndroidEmulatorScreenFrame {
        let format: AndroidEmulatorScreenPixelFormat = switch image.format.format {
        case .rgba8888: .rgba8888
        case .png: .png
        default: .rgb888
        }
        let rotation: AndroidEmulatorScreenRotation = switch image.format.rotation.rotation {
        case .landscape: .landscape
        case .reversePortrait: .reversePortrait
        case .reverseLandscape: .reverseLandscape
        default: .portrait
        }
        return AndroidEmulatorScreenFrame(
            format: format,
            width: Int(image.format.width),
            height: Int(image.format.height),
            pixels: image.image,
            sequence: image.seq,
            producedAtMicroseconds: image.timestampUs,
            rotation: rotation,
            receivedAt: receivedAt
        )
    }

    static func tokenUnavailable(avd: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Emulator was not started by Trail, so its control endpoint "
                + "is not reachable. Turn the device off and on from Trail (a reboot keeps the "
                + "same Emulator).",
            details: [
                .init(key: "reason", value: "emulator_control_token_unavailable"),
                .init(key: "avd", value: avd),
            ]
        )
    }

    private static func audioOutputOff(avd: String) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message: "The Android Emulator runs without audio output (hw.audioOutput=no in the AVD's "
                + "configuration), so it has no sound to record.",
            details: [
                .init(key: "reason", value: "emulator_audio_output_off"),
                .init(key: "avd", value: avd),
            ]
        )
    }

    // MARK: - Calls

    /// A raw 1080×2400 RGBA frame is ~10 MB, past gRPC's 4 MiB default. The transport sizes its
    /// deframer from the request limit, so both are raised.
    private static func allowingFrames(_ options: CallOptions) -> CallOptions {
        var options = options
        options.maxRequestMessageBytes = maximumFrameMessageBytes
        options.maxResponseMessageBytes = maximumFrameMessageBytes
        return options
    }

    private static let maximumFrameMessageBytes = 64 * 1_024 * 1_024

    private func physicalModel(
        _ target: Android_Emulation_Control_PhysicalModelValue.PhysicalType,
        operation: String
    ) async throws -> Android_Emulation_Control_PhysicalModelValue {
        let request = Android_Emulation_Control_PhysicalModelValue.with { $0.target = target }
        let value = try await invoke(operation) { controller, metadata, options in
            try await controller.getPhysicalModel(request, metadata: metadata, options: options)
        }
        guard value.status == .ok else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Android Emulator does not model this device property.",
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "status", value: String(describing: value.status)),
                    .init(key: "avd", value: avdName),
                ]
            )
        }
        return value
    }

    private func setPhysicalModel(
        _ target: Android_Emulation_Control_PhysicalModelValue.PhysicalType,
        _ data: [Float],
        operation: String
    ) async throws {
        let request = Android_Emulation_Control_PhysicalModelValue.with {
            $0.target = target
            $0.value = .with { $0.data = data }
            $0.interpolation = .step
        }
        _ = try await invoke(operation) { controller, metadata, options in
            try await controller.setPhysicalModel(request, metadata: metadata, options: options)
        }
    }

    private func invoke<Result: Sendable>(
        _ operation: String,
        allowingFrames: Bool = false,
        timeout: Duration?? = .none,
        _ body: @Sendable (Controller, Metadata, CallOptions) async throws -> Result
    ) async throws -> Result {
        guard !streams.isClosed else { throw Self.closedError(operation, avd: avdName) }
        var options = CallOptions.defaults
        options.timeout = timeout ?? self.timeout
        if allowingFrames { options = Self.allowingFrames(options) }
        do {
            return try await body(controller, metadata, options)
        } catch {
            throw Self.mapped(error, operation: operation, avd: avdName)
        }
    }

    /// Runs one server stream as a task the connection tracks, so `close()` can end it.
    private func serverStream<Element: Sendable>(
        _ operation: String,
        bufferingPolicy: AsyncThrowingStream<Element, any Error>.Continuation.BufferingPolicy,
        _ body: @escaping @Sendable (Controller, Metadata, @escaping @Sendable (Element) -> Void) async throws -> Void
    ) -> AsyncThrowingStream<Element, any Error> {
        let (stream, continuation) = AsyncThrowingStream<Element, any Error>.makeStream(
            bufferingPolicy: bufferingPolicy
        )
        let controller = controller
        let metadata = metadata
        let avd = avdName
        let streams = streams
        let admitted = streams.admit { id in
            Task {
                defer { streams.remove(id) }
                do {
                    try await body(controller, metadata) { continuation.yield($0) }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch let error as RPCError where error.code == .cancelled && Task.isCancelled {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapped(error, operation: operation, avd: avd))
                }
            }
        }
        guard let admitted else {
            continuation.finish(throwing: Self.closedError(operation, avd: avd))
            return stream
        }
        continuation.onTermination = { _ in admitted.cancel() }
        return stream
    }

    private static func closedError(_ operation: String, avd: String) -> TrailError {
        TrailError(
            code: .runnerUnavailable,
            message: "The Android Emulator connection is closed.",
            details: [.init(key: "operation", value: operation), .init(key: "avd", value: avd)]
        )
    }

    private static func mapped(_ error: any Error, operation: String, avd: String) -> any Error {
        if error is CancellationError || error is TrailError { return error }
        guard let rpc = error as? RPCError else {
            return TrailError(
                code: .hostTransportUnavailable,
                message: "The Android Emulator control call failed.",
                retryable: true,
                details: [
                    .init(key: "operation", value: operation),
                    .init(key: "causeType", value: String(reflecting: type(of: error))),
                    .init(key: "avd", value: avd),
                ]
            )
        }
        return TrailError(
            code: rpc.code == .deadlineExceeded ? .timeout : .hostTransportUnavailable,
            message: "The Android Emulator control call failed.",
            retryable: true,
            details: [
                .init(key: "operation", value: operation),
                .init(key: "rpcCode", value: String(describing: rpc.code)),
                .init(key: "rpcMessage", value: String(rpc.message.prefix(512))),
                .init(key: "avd", value: avd),
            ]
        )
    }

    private static func unexpected(_ operation: String, avd: String, reason: String) -> TrailError {
        TrailError(
            code: .protocolMismatch,
            message: "The Android Emulator answered with an incomplete physical model value.",
            retryable: true,
            details: [
                .init(key: "operation", value: operation),
                .init(key: "reason", value: reason),
                .init(key: "avd", value: avd),
            ]
        )
    }

    private static func debugLog(_ event: StaticString, _ context: [String: String]) {
        let fields = context.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        AndroidEmulatorControlLog.connection.debug("\(event, privacy: .public) \(fields, privacy: .private)")
    }
}

extension AndroidEmulatorSensor {
    fileprivate var wireType: Android_Emulation_Control_SensorValue.SensorType {
        switch self {
        case .acceleration: .acceleration
        case .gyroscope: .gyroscope
        case .magneticField: .magneticField
        case .orientation: .orientation
        case .temperature: .temperature
        case .proximity: .proximity
        case .light: .light
        case .pressure: .pressure
        case .humidity: .humidity
        case .heartRate: .heartRate
        }
    }
}
