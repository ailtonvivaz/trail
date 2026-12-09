import Foundation

/// Darwin notifications posted inside a booted Simulator, as host signals: one resident
/// `xcrun simctl spawn <udid> notifyutil -w <name>…` per watch, no timer. notifyutil prints one
/// line per notification; terminating simctl ends the notifyutil it spawned in the guest
/// (verified on iOS 27.2).
///
/// The power button posts `com.apple.springboard.hasBlankedScreen` ~185 ms
/// later; Trail's own biometric enrollment posts `com.apple.BiometricKit.enrollmentChanged`.
public enum IOSSimulatorDarwinNotificationWatcher {
    /// A signal per notification of any of `names`. The stream ends when the watch process exits
    /// (the device shut down); dropping it, or cancelling its consumer, stops the process.
    public static func changes(udid: String, names: [String]) -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard !names.isEmpty else {
            continuation.finish()
            return stream
        }
        let watch = DarwinNotificationWatchProcess(
            arguments: ["simctl", "spawn", udid, "notifyutil"] + names.flatMap { ["-w", $0] }
        )
        continuation.onTermination = { _ in watch.stop() }
        watch.start(
            onLine: { _ in continuation.yield() },
            onExit: { reason in
                IOSSimulatorLog.runtime.debug(
                    "Darwin notification watch ended reason=\(reason, privacy: .private)"
                )
                continuation.finish()
            }
        )
        return stream
    }
}

private final class DarwinNotificationWatchProcess: @unchecked Sendable {
    private let process = Process()
    private let output = Pipe()
    private let lock = NSLock()
    private var stopped = false

    init(arguments: [String]) {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
    }

    func start(
        onLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (String) -> Void
    ) {
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            for line in chunk.split(whereSeparator: \.isNewline) { onLine(String(line)) }
        }
        process.terminationHandler = { [weak self] process in
            self?.output.fileHandleForReading.readabilityHandler = nil
            onExit("exit_\(process.terminationStatus)")
        }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            onExit("spawn_\(String(reflecting: type(of: error)))")
        }
    }

    func stop() {
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        stopped = true
        lock.unlock()
        if process.isRunning { process.terminate() }
    }
}
