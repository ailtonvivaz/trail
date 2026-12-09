import CTrailIDevice
import Foundation
import TrailIOSDevice
import TrailLogging

private let logsLogger = TrailLogger(.ios, "idevice-logs")

/// The device logs over the Rust library (T1-b, ABI 9): the `os_trace_relay` stream as a channel and the archive
/// as a finite call. Blocking calls run on `toolsQueue`, like the other tools.
extension IDeviceGeneration: IOSDeviceLogServices {
    func openLogStream(
        pid: UInt32?,
        events: @escaping @Sendable (IOSDeviceChannelEvent) -> Void
    ) async throws -> any IOSDeviceChannel {
        let sink = IDeviceChannelEventSink(events)
        // The Rust call blocks (bounded by the library); `close` waits for it on `toolsQueue`'s barrier.
        let opened = await onTools { handle -> (IDeviceChannelHandle?, Data?) in
            let context = sink.retainForLibrary()
            var out: UnsafeMutablePointer<CChar>?
            let channel = trail_idevice_generation_os_trace_open(
                handle.pointer, pid.map { Int64($0) } ?? -1, idevice_channel_event, context, &out
            )
            return (channel.map(IDeviceChannelHandle.init(pointer:)), Self.string(out))
        }
        guard let opened else {
            sink.release()
            throw Self.closedFailure
        }
        do {
            guard let json = opened.1 else { throw Self.silentFailure }
            try IOSDeviceServicesJSON.decodeAck(json)
        } catch {
            if let handle = opened.0 {
                // Opened but unreadable: end it rather than leave a stream running on the device.
                do {
                    try await IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue).close()
                } catch {
                    logsLogger.debug(
                        "an unreadable log stream open could not be ended",
                        ["error.type": .type(of: error), "error": .error(error)]
                    )
                }
            } else {
                sink.release()
            }
            throw error
        }
        guard let handle = opened.0 else {
            sink.release()
            throw IOSDeviceServiceFailure.other("The log stream opened without a handle.")
        }
        return IDeviceChannel(handle: handle, sink: sink, queue: toolsQueue)
    }

    func writeLogArchive(since: Date, sizeLimitBytes: UInt64, to destination: URL) async throws -> Int {
        let start = UInt64(max(0, since.timeIntervalSince1970))
        let path = destination.path
        let json = await onTools { handle -> Data? in
            var out: UnsafeMutablePointer<CChar>?
            path.withCString { path in
                trail_idevice_generation_log_archive_write(handle.pointer, start, sizeLimitBytes, path, &out)
            }
            return Self.string(out)
        }
        guard let json = json ?? nil else { throw Self.closedFailure }
        return try IOSDeviceServicesJSON.decodeArchive(json)
    }
}
