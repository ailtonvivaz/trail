import CTrailIDevice
import Foundation
import Synchronization
import TrailIOSDevice
import TrailLogging

private let servicesLogger = TrailLogger(.ios, "idevice-services")

/// The device tools over the Rust library (ABI 9): typed operations (`IOSDeviceServices`) and the generic
/// CoreDevice primitives (`IOSCoreDeviceInvoking`). Their blocking calls run on `toolsQueue`, not on the
/// generation's serial queue, so a slow tool never holds up input; `close` waits for them (barrier).
extension IDeviceGeneration: IOSDeviceServices {
    func installedApps(includeHidden: Bool) async throws -> [IOSDeviceInstalledApp] {
        let json = try await callJSON { handle in
            trail_idevice_generation_apps_json(handle.pointer, includeHidden)
        }
        return try IOSDeviceServicesJSON.decodeApps(json)
    }

    func launchApp(
        bundleIdentifier: String,
        arguments: [String],
        environment: [String: String],
        terminateExisting: Bool
    ) async throws -> IOSDeviceLaunchedProcess {
        let argumentsJSON = try Self.jsonText(arguments, what: "launch arguments")
        let environmentJSON = try Self.jsonText(environment, what: "launch environment")
        let json = try await callJSON { handle in
            bundleIdentifier.withCString { bundle in
                argumentsJSON.withCString { arguments in
                    environmentJSON.withCString { environment in
                        trail_idevice_generation_app_launch_json(
                            handle.pointer, bundle, arguments, environment, terminateExisting
                        )
                    }
                }
            }
        }
        return try IOSDeviceServicesJSON.decodeLaunch(json)
    }

    func runningProcesses() async throws -> [IOSDeviceProcess] {
        let json = try await callJSON { handle in
            trail_idevice_generation_processes_json(handle.pointer)
        }
        return try IOSDeviceServicesJSON.decodeProcesses(json)
    }

    func foregroundProcesses() async throws -> [IOSDeviceForegroundProcess] {
        let json = try await callJSON { handle in
            trail_idevice_generation_foreground_processes_json(handle.pointer)
        }
        return try IOSDeviceServicesJSON.decodeForegroundProcesses(json)
    }

    func signalProcess(pid: UInt32, signal: IOSDeviceSignal) async throws -> IOSDeviceSignalDelivery {
        let json = try await callJSON { handle in
            trail_idevice_generation_process_signal_json(handle.pointer, pid, signal.rawValue)
        }
        return try IOSDeviceServicesJSON.decodeSignal(json)
    }

    func uninstallApp(bundleIdentifier: String) async throws {
        let json = try await callJSON { handle in
            bundleIdentifier.withCString { trail_idevice_generation_app_uninstall_json(handle.pointer, $0) }
        }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    func installApp(at url: URL) async throws {
        let json = try await callJSON { handle in
            url.path.withCString { trail_idevice_generation_app_install_json(handle.pointer, $0) }
        }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    func appDetails(bundleIdentifier: String) async throws -> IOSDeviceAppDetails {
        let json = try await callJSON { handle in
            bundleIdentifier.withCString { trail_idevice_generation_app_details_json(handle.pointer, $0) }
        }
        return try IOSDeviceServicesJSON.decodeDetails(json)
    }

    func appIcon(bundleIdentifier: String, side: Int) async throws -> IOSDeviceAppIcon {
        guard (1...1024).contains(side) else {
            throw IOSDeviceServiceFailure.rejected("The icon side must be 1...1024.")
        }
        let outcome = await onTools { handle -> (png: Data?, json: Data?) in
            var data: UnsafeMutablePointer<UInt8>?
            var length = 0
            var out: UnsafeMutablePointer<CChar>?
            bundleIdentifier.withCString { bundle in
                trail_idevice_generation_app_icon(handle.pointer, bundle, UInt32(side), &data, &length, &out)
            }
            let png = data.map { pointer -> Data in
                defer { trail_idevice_bytes_free(pointer, length) }
                return Data(bytes: pointer, count: length)
            }
            return (png, Self.string(out))
        }
        guard let outcome else { throw Self.closedFailure }
        guard let json = outcome.json else { throw Self.silentFailure }
        return try IOSDeviceServicesJSON.decodeIcon(json, png: outcome.png)
    }

    func listFiles(domain: IOSDeviceFileDomain, path: String) async throws -> [String] {
        let json = try await callJSON { handle in
            domain.wireName.withCString { name in
                domain.identifier.withCString { identifier in
                    path.withCString { path in
                        trail_idevice_generation_file_list_json(handle.pointer, name, identifier, path)
                    }
                }
            }
        }
        return try IOSDeviceServicesJSON.decodeEntries(json)
    }

    /// Largest file a pull accepts unless the caller says otherwise. The callers pull crash reports (`.ips`, tens of
    /// KB to a few MB) and app preference plists (KB); 32 MiB leaves room for a very deep crash report and stays far
    /// from the memory of the daemon, because the library holds the whole file in memory while it arrives.
    static let defaultPullLimitBytes: UInt64 = 32 * 1_024 * 1_024

    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL) async throws -> Int {
        try await pullFile(domain: domain, path: path, to: destination, maxBytes: Self.defaultPullLimitBytes)
    }

    /// `maxBytes` is enforced by the library before the file is allocated or written (kind `other` when exceeded).
    func pullFile(domain: IOSDeviceFileDomain, path: String, to destination: URL, maxBytes: UInt64) async throws -> Int {
        let destinationPath = destination.path
        let json = await onTools { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            domain.wireName.withCString { name in
                domain.identifier.withCString { identifier in
                    path.withCString { path in
                        destinationPath.withCString { destination in
                            trail_idevice_generation_file_pull(
                                handle.pointer, name, identifier, path, destination, maxBytes, &out
                            )
                        }
                    }
                }
            }
            return Self.string(out)
        }
        guard let json = json ?? nil else { throw Self.closedFailure }
        return try IOSDeviceServicesJSON.decodePulled(json)
    }

    // MARK: Plumbing

    static let closedFailure = IOSDeviceServiceFailure.tunnelLost("The physical device session is closed.")
    static let silentFailure = IOSDeviceServiceFailure.other("The physical device library returned nothing.")

    /// Runs a blocking library call on `toolsQueue` with the live handle, or answers `nil` when the generation is
    /// closed. `close` waits for it before it frees the handle.
    func onTools<Value: Sendable>(_ body: @escaping @Sendable (IDeviceGenerationHandle) -> Value) async -> Value? {
        await withCheckedContinuation { (continuation: CheckedContinuation<Value?, Never>) in
            toolsQueue.async {
                let handle = self.state.withLock { $0 }
                continuation.resume(returning: handle.map(body))
            }
        }
    }

    /// One library call that answers a JSON string; throws `IOSDeviceServiceFailure`.
    private func callJSON(
        _ body: @escaping @Sendable (IDeviceGenerationHandle) -> UnsafeMutablePointer<CChar>?
    ) async throws -> Data {
        let json = await onTools { handle -> Data? in Self.string(body(handle)) }
        // `nil` for a closed generation, `nil` inside for a library that returned nothing.
        guard let json = json ?? nil else { throw Self.closedFailure }
        return json
    }

    static func jsonText(_ value: some Encodable, what: String) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            throw IOSDeviceServiceFailure.rejected("The \(what) could not be encoded.")
        }
        return text
    }
}

extension IDeviceGeneration: IOSCoreDeviceInvoking {
    func invoke(service: String, feature: String?, action: String?, input: Data) async throws -> Data {
        let outcome = await onTools { handle -> (plist: Data?, json: Data?) in
            var data: UnsafeMutablePointer<UInt8>?
            var length = 0
            var out: UnsafeMutablePointer<CChar>?
            input.withUnsafeBytes { raw in
                service.withCString { service in
                    Self.withOptionalCString(feature) { feature in
                        Self.withOptionalCString(action) { action in
                            trail_idevice_generation_coredevice_invoke(
                                handle.pointer, service, feature, action,
                                raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                                &data, &length, &out
                            )
                        }
                    }
                }
            }
            let plist = data.map { pointer -> Data in
                defer { trail_idevice_bytes_free(pointer, length) }
                return Data(bytes: pointer, count: length)
            }
            return (plist, Self.string(out))
        }
        guard let outcome else { throw Self.closedFailure }
        guard let json = outcome.json else { throw Self.silentFailure }
        try IOSDeviceServicesJSON.decodeAck(json)
        return outcome.plist ?? Data()
    }

    func openChannel(
        service: String,
        feature: String,
        input: Data,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        let sink = IDeviceChannelEventSink(events)
        // The Rust call blocks (bounded by the library); `close` waits for it on `toolsQueue`'s barrier.
        let opened = await onTools { handle -> (IDeviceChannelHandle?, Data?) in
            let context = sink.retainForLibrary()
            var out: UnsafeMutablePointer<CChar>?
            let channel = input.withUnsafeBytes { raw in
                service.withCString { service in
                    feature.withCString { feature in
                        trail_idevice_generation_coredevice_stream_open(
                            handle.pointer, service, feature,
                            raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                            idevice_channel_event, context, &out
                        )
                    }
                }
            }
            return (channel.map(IDeviceChannelHandle.init(pointer:)), Self.string(out))
        }
        guard let opened else { throw Self.closedFailure }
        do {
            guard let json = opened.1 else { throw Self.silentFailure }
            try IOSDeviceServicesJSON.decodeAck(json)
        } catch {
            if let handle = opened.0 {
                // Opened but unreadable: end it rather than leave a stream running on the device.
                do {
                    try await IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue).close()
                } catch {
                    servicesLogger.debug(
                        "an unreadable channel open could not be ended",
                        ["service": .hash(service), "error.type": .type(of: error), "error": .error(error)]
                    )
                }
            } else {
                sink.release()
            }
            throw error
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IOSDeviceServiceFailure.other("The channel opened without a handle.")
        }
        return IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue)
    }

    private static func withOptionalCString<Result>(
        _ string: String?,
        _ body: (UnsafePointer<CChar>?) -> Result
    ) -> Result {
        guard let string else { return body(nil) }
        return string.withCString { body($0) }
    }
}

/// A library channel handle; whoever holds one serializes its use (`IDeviceChannel` keeps it under a lock).
struct IDeviceChannelHandle: @unchecked Sendable {
    let pointer: OpaquePointer
}

/// Holds the Swift event handler the library calls back on its generation thread. Retained (and passed as the C
/// context) from open until close returns, or until a failed open returns.
final class IDeviceChannelEventSink: Sendable {
    let handler: @Sendable (IOSDeviceChannelEvent) -> Void
    private let retained = Mutex<Unmanaged<IDeviceChannelEventSink>?>(nil)

    init(_ handler: @escaping @Sendable (IOSDeviceChannelEvent) -> Void) {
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

/// An open event channel over the FFI. Closing runs on the generation's `toolsQueue`, so the generation's close
/// waits for it; closing after the generation ended is still fine (the library keeps the handle valid).
final class IDeviceChannel: IOSDeviceChannel, Sendable {
    private static let logger = TrailLogger(.ios, "idevice-channel")

    private let state: Mutex<IDeviceChannelHandle?>
    private let queue: DispatchQueue
    private let sink: IDeviceChannelEventSink

    init(handle: IDeviceChannelHandle, sink: IDeviceChannelEventSink, queue: DispatchQueue) {
        state = Mutex(handle)
        self.sink = sink
        self.queue = queue
    }

    func close() async throws {
        let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<(closed: Bool, json: Data?), Never>) in
            queue.async {
                // Taken under the lock, closed outside it: the close waits for the generation thread, whose
                // callback must never wait on this lock.
                guard let handle = self.state.withLock({ handle in
                    defer { handle = nil }
                    return handle
                }) else {
                    continuation.resume(returning: (false, nil))
                    return
                }
                var out: UnsafeMutablePointer<CChar>?
                trail_idevice_channel_close(handle.pointer, &out)
                self.sink.release()
                continuation.resume(returning: (true, IDeviceGeneration.string(out)))
            }
        }
        // Closed already: nothing left to end.
        guard outcome.closed else { return }
        guard let json = outcome.json else {
            throw IDeviceGeneration.silentFailure
        }
        try IOSDeviceServicesJSON.decodeAck(json)
    }

    deinit {
        // A channel dropped without close (a bug): end it rather than leave a stream running on the device. The
        // library close blocks, and this may run on any thread, the generation thread included: hop to the queue.
        if let handle = state.withLock({ $0 }) {
            Self.logger.warning("physical device channel dropped without close")
            let sink = sink
            queue.async {
                trail_idevice_channel_close(handle.pointer, nil)
                sink.release()
            }
        }
    }
}

/// The C callback the library calls on its generation thread for a channel.
func idevice_channel_event(context: UnsafeMutableRawPointer?, eventJSON: UnsafePointer<CChar>?) {
    guard let context, let eventJSON else { return }
    // Copied here: the pointer is valid only during the call.
    let data = Data(String(cString: eventJSON).utf8)
    let sink = Unmanaged<IDeviceChannelEventSink>.fromOpaque(context).takeUnretainedValue()
    sink.handler(IOSDeviceServicesJSON.decodeChannelEvent(data) ?? .issue("unreadable channel event"))
}
