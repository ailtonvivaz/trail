import CTrailIDevice
import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging
import TrailRuntime

/// `IOSDeviceGenerationOpening` over the Rust library (`trail_idevice_generation_*`): idevice
/// brings up CoreDeviceProxy, the userspace tunnel and RSD, which Swift cannot do alone.
public struct IDeviceGenerationOpener: IOSDeviceGenerationOpening {
    public init() {}

    public func open(
        udid: String,
        transport: DeviceTransport,
        events: @escaping @Sendable (IOSDeviceGenerationEvent) -> Void
    ) async throws -> any IOSDeviceGeneration {
        guard TrailIDeviceLibrary.isCompatible() else {
            throw IOSDeviceGenerationFailure.other("The physical device library has an unexpected version.")
        }
        let sink = IDeviceGenerationEventSink(events)
        // The Rust call blocks (bounded to 15 s by the library): keep it off the cooperative pool.
        let (handle, json) = await IDeviceGeneration.run {
            IDeviceGeneration.openLibrary(udid: udid, transport: transport, sink: sink)
        }
        let info: IOSDeviceGenerationInfo
        do {
            guard let json else {
                throw IOSDeviceGenerationFailure.other("The physical device library returned nothing.")
            }
            info = try IOSDeviceGenerationJSON.decodeOpen(json)
        } catch {
            if let handle {
                await IDeviceGeneration.run { trail_idevice_generation_close(handle.pointer) }
            }
            sink.release()
            throw error
        }
        guard let handle else {
            sink.release()
            throw IOSDeviceGenerationFailure.other("The session opened without a handle.")
        }
        return IDeviceGeneration(handle: handle, info: info, sink: sink, udid: udid)
    }
}

/// A library generation handle. `OpaquePointer` is not `Sendable`; whoever holds one serializes
/// its use (`IDeviceGeneration` keeps it under a lock and a serial queue).
struct IDeviceGenerationHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Holds the Swift event handler the library calls back on its generation thread. Retained (and
/// passed as the C context) from open until close returns, or until a failed open returns.
final class IDeviceGenerationEventSink: Sendable {
    let handler: @Sendable (IOSDeviceGenerationEvent) -> Void
    private let retained = Mutex<Unmanaged<IDeviceGenerationEventSink>?>(nil)

    init(_ handler: @escaping @Sendable (IOSDeviceGenerationEvent) -> Void) {
        self.handler = handler
    }

    /// Retains the sink for the library and returns the context pointer.
    func retainForLibrary() -> UnsafeMutableRawPointer {
        let unmanaged = Unmanaged.passRetained(self)
        retained.withLock { $0 = unmanaged }
        return unmanaged.toOpaque()
    }

    /// Drops the library's reference; only after the library can no longer call back.
    func release() {
        retained.withLock { retained in
            retained?.release()
            retained = nil
        }
    }
}

/// One generation over the FFI. Every blocking library call runs on this generation's serial
/// queue, so `close` waits for an in-flight `ping` instead of freeing the handle under it.
final class IDeviceGeneration: IOSDeviceGeneration, Sendable {
    private static let logger = TrailLogger(.ios, "idevice-generation")

    let info: IOSDeviceGenerationInfo
    let udid: String
    /// The screen size, read once per generation.
    private let display = Mutex<IOSDeviceDisplayInfo?>(nil)
    let state: Mutex<IDeviceGenerationHandle?>
    private let queue: DispatchQueue
    /// Where the device tools (apps, files, generic CoreDevice calls) run their blocking library calls: concurrent,
    /// so a pull that takes seconds never holds up a touch on `queue`. `close` waits for them with a barrier
    /// before it frees the handle.
    let toolsQueue = DispatchQueue(label: "app.vivaz.trail.idevice-tools", qos: .userInitiated, attributes: .concurrent)
    private let sink: IDeviceGenerationEventSink
    /// The location simulation this generation holds open (T2-a, `IDeviceGeneration+StateTools.swift`); ended at
    /// `close` while the tunnel can still confirm it.
    let locationHold = Mutex<IDeviceLocationHandle?>(nil)

    init(handle: IDeviceGenerationHandle, info: IOSDeviceGenerationInfo, sink: IDeviceGenerationEventSink, udid: String) {
        self.udid = udid
        self.info = info
        state = Mutex(handle)
        queue = DispatchQueue(label: "app.vivaz.trail.idevice-generation", qos: .userInitiated)
        self.sink = sink
    }

    var isAlive: Bool {
        state.withLock { $0.map { trail_idevice_generation_is_alive($0.pointer) } ?? false }
    }

    func lockState() -> DeviceLockState? {
        state.withLock { handle in
            handle.flatMap { IOSDeviceGenerationJSON.lockState(code: trail_idevice_generation_lock_state($0.pointer)) }
        }
    }

    func ping() async throws {
        let json: Data? = await withCheckedContinuation { continuation in
            queue.async {
                // Read under the lock, called outside it: only `close`, on this same serial queue,
                // frees the handle, so it cannot go away mid-call, and the cheap readers
                // (`isAlive`, `lockState`) never wait for a round trip.
                let handle = self.state.withLock { $0 }
                continuation.resume(returning: handle.flatMap {
                    Self.string(trail_idevice_generation_ping_json($0.pointer))
                })
            }
        }
        guard let json else {
            throw IOSDeviceGenerationFailure.unavailable("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodePing(json)
    }

    func mediaStatus() async throws -> IOSDeviceMediaStatus {
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_media_status_json(handle.pointer, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceMediaFailure.tunnelLost("The physical device session is closed.")
        }
        return try IOSDeviceGenerationJSON.decodeMediaStatus(json)
    }

    func openStream(
        clientSessionID: UUID,
        timeout: Duration,
        events: @escaping @Sendable (IOSDeviceStreamEvent) -> Void
    ) async throws -> any IOSDeviceStream {
        let sink = IDeviceStreamEventSink(events)
        let session = clientSessionID.uuidString.lowercased()
        let seconds = UInt64(max(1, timeout.components.seconds))
        // The Rust call blocks (bounded by the library); this generation's queue serializes it with
        // `close`, which joins the generation thread.
        let opened = await onQueue { handle -> (IDeviceStreamHandle?, Data?) in
            let context = sink.retainForLibrary()
            var out: UnsafeMutablePointer<CChar>?
            let stream = session.withCString { session in
                trail_idevice_generation_stream_open(
                    handle.pointer, session, seconds, idevice_stream_event, context, &out
                )
            }
            return (stream.map(IDeviceStreamHandle.init(pointer:)), Self.string(out))
        }
        guard let opened else {
            throw IOSDeviceMediaFailure.tunnelLost("The physical device session is closed.")
        }
        do {
            guard let json = opened.1 else {
                throw IOSDeviceMediaFailure.other("The physical device library returned nothing.")
            }
            let info = try IOSDeviceGenerationJSON.decodeStreamOpen(json)
            Self.logger.debug(
                "physical device stream opened",
                ["payloadType": .public(info.payloadType ?? -1)]
            )
        } catch {
            if let handle = opened.0 {
                // Opened but unreadable: stop it rather than leave a session holding the microphone.
                do {
                    try await IDeviceStream(handle: handle, sink: sink, queue: queue).close()
                } catch {
                    // The orphan marker (Swift side of the mirror) still names it; it ends by its timeout.
                    Self.logger.debug(
                        "an unreadable stream open could not be stopped",
                        [
                            "device": .id(udid),
                            "session": .id(session),
                            "error.type": .type(of: error),
                            "error": .error(error),
                        ]
                    )
                }
            } else {
                sink.release()
            }
            throw error
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IOSDeviceMediaFailure.other("The stream opened without a handle.")
        }
        return IDeviceStream(handle: handle, sink: sink, queue: queue)
    }

    func displayInfo() async throws -> IOSDeviceDisplayInfo {
        if let cached = display.withLock({ $0 }) { return cached }
        let udid = udid
        let transport = TrailIDeviceLibrary.transportCode(info.transport)
        // A lockdown read over the generation's transport (blocking, bounded by the library): off the cooperative pool. It does
        // not touch the generation handle, so it does not wait for the generation's queue.
        let json = await Self.run { () -> Data? in
            udid.withCString { Self.string(trail_idevice_lockdown_display_json($0, transport)) }
        }
        guard let json else {
            throw IOSDeviceGenerationFailure.other("The physical device library returned nothing.")
        }
        let info = try IOSDeviceGenerationJSON.decodeDisplay(json)
        display.withLock { $0 = info }
        return info
    }

    func captureScreenshotPNG() async throws -> Data {
        // The capture takes 0.1-1 s (more for a large PNG over Wi-Fi). It runs on `toolsQueue`, not on the serial
        // queue, so it never holds a touch; `close` waits for it with the barrier. The library serves captures
        // one at a time on its own actor with the service client kept open (capture.rs).
        let outcome = await onTools { handle -> (png: Data?, json: Data?) in
            var data: UnsafeMutablePointer<UInt8>?
            var length = 0
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_screenshot(handle.pointer, &data, &length, &out)
            let png = data.map { pointer -> Data in
                defer { trail_idevice_bytes_free(pointer, length) }
                return Data(bytes: pointer, count: length)
            }
            return (png, Self.string(out))
        }
        guard let outcome else {
            throw IOSDeviceMediaFailure.tunnelLost("The physical device session is closed.")
        }
        guard let json = outcome.json else {
            throw IOSDeviceMediaFailure.other("The physical device library returned nothing.")
        }
        try IOSDeviceGenerationJSON.decodeMediaAck(json)
        guard let png = outcome.png, !png.isEmpty else {
            throw IOSDeviceMediaFailure.other("The screenshot reply carried no image.")
        }
        return png
    }

    func touch(phase: IOSDeviceTouchPhase, point: IOSDevicePanelPoint) async throws {
        // The send is bounded to 2 s by the library; this generation's queue serializes it with `close`.
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_touch_json(handle.pointer, phase.rawValue, point.x, point.y, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func sendTouchContacts(_ contacts: [IOSDeviceTouchContact]) async throws {
        let cContacts = contacts.map {
            TrailIDeviceTouchContact(id: $0.id, touching: $0.touching, x: $0.point.x, y: $0.point.y)
        }
        // The send is bounded to 2 s by the library; this generation's queue serializes it with `close`.
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            cContacts.withUnsafeBufferPointer { buffer in
                trail_idevice_generation_multitouch_json(handle.pointer, buffer.baseAddress, buffer.count, &out)
            }
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func digitizer(phase: IOSDeviceDigitizerPhase, point: IOSDevicePanelPoint, edge: IOSDeviceScreenEdge) async throws {
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_edge_json(handle.pointer, phase.rawValue, point.x, point.y, edge.rawValue, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func button(_ button: IOSDeviceButtonUsage, edge: IOSDeviceInputEdge) async throws {
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_button_json(handle.pointer, button.page, button.usage, edge.rawValue, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func key(usage: UInt16, edge: IOSDeviceInputEdge) async throws {
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_key_json(handle.pointer, usage, edge.rawValue, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func keyChord(_ usages: [UInt16]) async throws {
        // The send is bounded to 5 s by the library; this generation's queue serializes it with `close`.
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            usages.withUnsafeBufferPointer { buffer in
                trail_idevice_generation_key_chord_json(handle.pointer, buffer.baseAddress, buffer.count, &out)
            }
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeTouchAck(json)
    }

    func orientation(_ request: IOSDeviceOrientationRequest) async throws -> IOSDeviceOrientationState {
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            trail_idevice_generation_orientation_json(handle.pointer, request.rawValue, &out)
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceInputFailure.tunnelLost("The physical device session is closed.")
        }
        return try IOSDeviceGenerationJSON.decodeOrientation(json)
    }

    func stopMediaSession(clientSessionID: UUID) async throws {
        let session = clientSessionID.uuidString.lowercased()
        let json = await onQueue { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            session.withCString { session in
                trail_idevice_generation_media_stop_session_json(handle.pointer, session, &out)
            }
            return Self.string(out)
        }
        guard let json = json ?? nil else {
            throw IOSDeviceMediaFailure.tunnelLost("The physical device session is closed.")
        }
        try IOSDeviceGenerationJSON.decodeMediaAck(json)
    }

    /// Runs a blocking library call on this generation's serial queue with the live handle, or answers
    /// `nil` when the generation is closed. Only `close`, on this same queue, frees the handle.
    private func onQueue<Value: Sendable>(
        _ body: @escaping @Sendable (IDeviceGenerationHandle) -> Value
    ) async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            queue.async {
                let handle = self.state.withLock { $0 }
                continuation.resume(returning: handle.map(body))
            }
        }
    }

    func close() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                // Taken under the lock, closed outside it: close joins the generation thread, whose
                // event callback must never wait on this lock.
                if let handle = self.state.withLock({ handle in
                    defer { handle = nil }
                    return handle
                }) {
                    // In-flight tool calls hold the handle on `toolsQueue`: wait for them before freeing it.
                    self.toolsQueue.sync(flags: .barrier) {}
                    // A held location simulation is cleared while the library can still reach the device.
                    self.closeLocationHold()
                    trail_idevice_generation_close(handle.pointer)
                    self.sink.release()
                }
                continuation.resume()
            }
        }
    }

    deinit {
        // A generation dropped without close (a bug): close it rather than leak the tunnel.
        if let handle = state.withLock({ $0 }) {
            Self.logger.warning("physical device generation dropped without close")
            toolsQueue.sync(flags: .barrier) {}
            trail_idevice_generation_close(handle.pointer)
            sink.release()
        }
    }

    /// Runs a blocking library call off the cooperative pool.
    static func run<Value: Sendable>(_ body: @escaping @Sendable () -> Value) async -> Value {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: body())
            }
        }
    }

    static func openLibrary(
        udid: String,
        transport: DeviceTransport,
        sink: IDeviceGenerationEventSink
    ) -> (IDeviceGenerationHandle?, Data?) {
        let context = sink.retainForLibrary()
        var out: UnsafeMutablePointer<CChar>?
        let code = TrailIDeviceLibrary.transportCode(transport)
        let handle = udid.withCString { udid in
            trail_idevice_generation_open(udid, code, idevice_generation_event, context, &out)
        }
        return (handle.map(IDeviceGenerationHandle.init(pointer:)), string(out))
    }

    /// Copies and frees a string the library returned.
    static func string(_ raw: UnsafeMutablePointer<CChar>?) -> Data? {
        guard let raw else { return nil }
        defer { trail_idevice_string_free(raw) }
        return Data(String(cString: raw).utf8)
    }
}

/// The C callback the library calls on its generation thread.
private func idevice_generation_event(
    context: UnsafeMutableRawPointer?,
    event: Int32,
    detail: UnsafePointer<CChar>?
) {
    guard let context,
          let event = IOSDeviceGenerationJSON.event(code: event, detail: detail.map { String(cString: $0) })
    else { return }
    Unmanaged<IDeviceGenerationEventSink>.fromOpaque(context).takeUnretainedValue().handler(event)
}

/// A library stream handle; whoever holds one serializes its use (`IDeviceStream` keeps it under a
/// lock and closes it on its generation's serial queue).
struct IDeviceStreamHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Holds the Swift event handler the library calls back on its generation thread. Retained (and
/// passed as the C context) from open until close returns, or until a failed open returns.
final class IDeviceStreamEventSink: Sendable {
    let handler: @Sendable (IOSDeviceStreamEvent) -> Void
    private let retained = Mutex<Unmanaged<IDeviceStreamEventSink>?>(nil)

    init(_ handler: @escaping @Sendable (IOSDeviceStreamEvent) -> Void) {
        self.handler = handler
    }

    /// Retains the sink for the library and returns the context pointer.
    func retainForLibrary() -> UnsafeMutableRawPointer {
        let unmanaged = Unmanaged.passRetained(self)
        retained.withLock { $0 = unmanaged }
        return unmanaged.toOpaque()
    }

    /// Drops the library's reference; only after the library can no longer call back.
    func release() {
        retained.withLock { retained in
            retained?.release()
            retained = nil
        }
    }
}

/// The open screen stream of a generation over the FFI. Closing runs on the generation's serial queue.
final class IDeviceStream: IOSDeviceStream, Sendable {
    private static let logger = TrailLogger(.ios, "idevice-stream")

    private let state: Mutex<IDeviceStreamHandle?>
    private let queue: DispatchQueue
    private let sink: IDeviceStreamEventSink

    init(handle: IDeviceStreamHandle, sink: IDeviceStreamEventSink, queue: DispatchQueue) {
        state = Mutex(handle)
        self.sink = sink
        self.queue = queue
    }

    func requestKeyframe() {
        // Cheap and non-blocking in the library (it wakes the receive task); `close` takes the handle
        // out under this same lock before it frees it.
        state.withLock { handle in
            if let handle { trail_idevice_stream_request_keyframe(handle.pointer) }
        }
    }

    func openAudio(events: @escaping @Sendable (IOSDeviceAudioEvent) -> Void) async throws -> any IOSDeviceAudioStream {
        let sink = IDeviceAudioEventSink(events)
        // Blocks in the library (bounded to ~15 s): on the generation's serial queue, where `close` also runs, so
        // the stream handle cannot be freed while the open uses it. Read under the lock, used outside it: the
        // lock is never held across the blocking call.
        let opened = await withCheckedContinuation { (continuation: CheckedContinuation<(IDeviceAudioHandle?, Data?)?, Never>) in
            queue.async {
                guard let handle = self.state.withLock({ $0 }) else {
                    continuation.resume(returning: nil)
                    return
                }
                let context = sink.retainForLibrary()
                var out: UnsafeMutablePointer<CChar>?
                let audio = trail_idevice_stream_audio_open(handle.pointer, idevice_audio_event, context, &out)
                continuation.resume(returning: (audio.map(IDeviceAudioHandle.init(pointer:)), IDeviceGeneration.string(out)))
            }
        }
        guard let opened else {
            throw IOSDeviceMediaFailure.other("The screen stream is closed, so no sound can join it.")
        }
        let format: IOSDeviceAudioFormat
        do {
            guard let json = opened.1 else {
                throw IOSDeviceMediaFailure.other("The physical device library returned nothing.")
            }
            format = try IOSDeviceGenerationJSON.decodeAudioOpen(json)
        } catch {
            if let handle = opened.0 {
                // Opened but unreadable: stop it rather than leave the sound holding the microphone.
                do {
                    try await IDeviceAudioStream.close(handle: handle, sink: sink, queue: queue)
                } catch {
                    Self.logger.debug(
                        "an unreadable sound stream open could not be stopped; it ends with the screen stream",
                        ["error.type": .type(of: error), "error": .error(error)]
                    )
                }
            } else {
                // A failed open never calls back: the library's reference can go.
                sink.release()
            }
            throw error
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IOSDeviceMediaFailure.other("The sound stream opened without a handle.")
        }
        Self.logger.debug(
            "physical device sound stream opened",
            ["named": .public(format.remoteSSRC != nil)]
        )
        return IDeviceAudioStream(handle: handle, sink: sink, queue: queue, format: format)
    }

    func close() async throws {
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<(closed: Bool, json: Data?), Never>) in
            queue.async {
                // Taken under the lock, closed outside it: the close joins the stream's receive task,
                // whose callback must never wait on this lock.
                guard let handle = self.state.withLock({ handle in
                    defer { handle = nil }
                    return handle
                }) else {
                    continuation.resume(returning: (false, nil))
                    return
                }
                var out: UnsafeMutablePointer<CChar>?
                trail_idevice_stream_close(handle.pointer, &out)
                self.sink.release()
                continuation.resume(returning: (true, IDeviceGeneration.string(out)))
            }
        }
        // Closed already: nothing left to stop.
        guard outcome.closed else { return }
        guard let json = outcome.json else {
            throw IOSDeviceMediaFailure.other("The physical device library returned nothing.")
        }
        try IOSDeviceGenerationJSON.decodeMediaAck(json)
    }

    deinit {
        // A stream dropped without close (a bug): stop it rather than leave a session on the device. The
        // library close blocks (it waits for the generation thread's answer), and this may run on any thread,
        // the generation thread included: hop to the generation's queue instead of closing here.
        if let handle = state.withLock({ $0 }) {
            Self.logger.warning("physical device stream dropped without close")
            let sink = sink
            queue.async {
                trail_idevice_stream_close(handle.pointer, nil)
                sink.release()
            }
        }
    }
}

/// The C callback the library calls on its generation thread for a stream.
private func idevice_stream_event(
    context: UnsafeMutableRawPointer?,
    kind: Int32,
    data: UnsafePointer<UInt8>?,
    length: Int,
    flags: UInt32,
    timestamp: UInt32
) {
    guard let context else { return }
    // Copied here: the pointer is valid only during the call.
    let payload = data.map { Data(bytes: $0, count: length) } ?? Data()
    let sink = Unmanaged<IDeviceStreamEventSink>.fromOpaque(context).takeUnretainedValue()
    guard let event = IOSDeviceGenerationJSON.streamEvent(kind: kind, data: payload, flags: flags, timestamp: timestamp)
    else {
        sink.handler(.issue("unreadable stream event of kind \(kind)"))
        return
    }
    sink.handler(event)
}

/// A library sound handle; whoever holds one serializes its use (`IDeviceAudioStream` keeps it under a lock and
/// closes it on its generation's serial queue).
struct IDeviceAudioHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Holds the Swift sound handler the library calls back on its generation thread. Retained (and passed as the C
/// context) from open until close returns, or until a failed open returns.
final class IDeviceAudioEventSink: Sendable {
    let handler: @Sendable (IOSDeviceAudioEvent) -> Void
    private let retained = Mutex<Unmanaged<IDeviceAudioEventSink>?>(nil)

    init(_ handler: @escaping @Sendable (IOSDeviceAudioEvent) -> Void) {
        self.handler = handler
    }

    /// Retains the sink for the library and returns the context pointer.
    func retainForLibrary() -> UnsafeMutableRawPointer {
        let unmanaged = Unmanaged.passRetained(self)
        retained.withLock { $0 = unmanaged }
        return unmanaged.toOpaque()
    }

    /// Drops the library's reference; only after the library can no longer call back.
    func release() {
        retained.withLock { retained in
            retained?.release()
            retained = nil
        }
    }
}

/// The device's sound beside an open screen stream, over the FFI. Closing runs on the generation's serial queue.
final class IDeviceAudioStream: IOSDeviceAudioStream, Sendable {
    private static let logger = TrailLogger(.ios, "idevice-audio")

    let format: IOSDeviceAudioFormat
    private let state: Mutex<IDeviceAudioHandle?>
    private let queue: DispatchQueue
    private let sink: IDeviceAudioEventSink

    init(handle: IDeviceAudioHandle, sink: IDeviceAudioEventSink, queue: DispatchQueue, format: IOSDeviceAudioFormat) {
        state = Mutex(handle)
        self.sink = sink
        self.queue = queue
        self.format = format
    }

    func close() async throws {
        guard let handle = state.withLock({ handle in
            defer { handle = nil }
            return handle
        }) else { return }
        try await Self.close(handle: handle, sink: sink, queue: queue)
    }

    /// Closes `handle` on the generation's queue (the library call blocks, bounded to ~5 s) and drops the
    /// library's reference to `sink` once no callback can fire.
    static func close(handle: IDeviceAudioHandle, sink: IDeviceAudioEventSink, queue: DispatchQueue) async throws {
        let json = await withCheckedContinuation { (continuation: CheckedContinuation<Data?, Never>) in
            queue.async {
                var out: UnsafeMutablePointer<CChar>?
                trail_idevice_audio_close(handle.pointer, &out)
                sink.release()
                continuation.resume(returning: IDeviceGeneration.string(out))
            }
        }
        guard let json else {
            throw IOSDeviceMediaFailure.other("The physical device library returned nothing.")
        }
        try IOSDeviceGenerationJSON.decodeMediaAck(json)
    }

    deinit {
        // Dropped without close (a bug): stop it rather than leave the sound holding the microphone. The library
        // close blocks and this may run on the generation thread: hop to the generation's queue.
        if let handle = state.withLock({ $0 }) {
            Self.logger.warning("physical device sound stream dropped without close")
            let sink = sink
            queue.async {
                trail_idevice_audio_close(handle.pointer, nil)
                sink.release()
            }
        }
    }
}

/// The C callback the library calls on its generation thread for a sound stream.
private func idevice_audio_event(
    context: UnsafeMutableRawPointer?,
    kind: Int32,
    data: UnsafePointer<UInt8>?,
    length: Int,
    flags: UInt32,
    rtpTimestamp: UInt32,
    hostNanoseconds: UInt64
) {
    guard let context else { return }
    // Copied here: the pointer is valid only during the call.
    let payload = data.map { Data(bytes: $0, count: length) } ?? Data()
    let sink = Unmanaged<IDeviceAudioEventSink>.fromOpaque(context).takeUnretainedValue()
    guard let event = IOSDeviceGenerationJSON.audioEvent(
        kind: kind,
        data: payload,
        flags: flags,
        rtpTimestamp: rtpTimestamp,
        hostNanoseconds: hostNanoseconds
    ) else {
        sink.handler(.issue("unreadable sound event of kind \(kind)"))
        return
    }
    sink.handler(event)
}
