import Foundation
import TrailRuntime

/// A running `simctl spawn <udid> log stream …`, its output read line by line as it arrives.
protocol IOSSimulatorLogStream: AnyObject, Sendable {
    /// Every line the process prints, in order; ends when the process exits (throwing when it could not start or
    /// exited with a failure) or after `stop()`.
    var lines: AsyncThrowingStream<String, any Error> { get }
    /// Ends the process; `lines` finishes. Idempotent.
    func stop()
}

protocol IOSSimulatorLogStreamLaunching: Sendable {
    func launch(_ command: SimulatorCommand) -> any IOSSimulatorLogStream
}

struct IOSSimulatorLogStreamLauncher: IOSSimulatorLogStreamLaunching {
    func launch(_ command: SimulatorCommand) -> any IOSSimulatorLogStream {
        IOSSimulatorLogStreamProcess(command: command)
    }
}

/// `log stream` under `Process`: the pipe's readability handler hands over everything that arrived at once, so a
/// chatty process (VoiceOver's `vot` logs ~150 lines a second) is read as fast as it writes, and a quiet one still
/// delivers its last line at once. Bytes are split on newlines before decoding, so a character cut between two reads
/// stays whole.
final class IOSSimulatorLogStreamProcess: IOSSimulatorLogStream, @unchecked Sendable {
    /// A line longer than this is cut; log lines are a few KB.
    static let maximumLineBytes = 1_024 * 1_024

    let lines: AsyncThrowingStream<String, any Error>

    private let process = Process()
    private let output = Pipe()
    private let continuation: AsyncThrowingStream<String, any Error>.Continuation
    private let lock = NSLock()
    private var pending: [UInt8] = []
    private var stopped = false

    init(command: SimulatorCommand) {
        (lines, continuation) = AsyncThrowingStream.makeStream(of: String.self, bufferingPolicy: .unbounded)
        process.executableURL = URL(fileURLWithPath: command.executable)
        process.arguments = command.arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let continuation = continuation
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            for line in self.append(data) { continuation.yield(line) }
        }
        let reading = output.fileHandleForReading
        process.terminationHandler = { [weak self] process in
            // What the process wrote last may still sit in the pipe: read it, and the line it did not end, first.
            reading.readabilityHandler = nil
            if let self {
                let rest: Data
                do {
                    rest = try reading.readToEnd() ?? Data()
                } catch {
                    rest = Data()
                    IOSSimulatorLog.runtime.debug("Simulator log stream tail unreadable: \(error: error)")
                }
                for line in self.append(rest) + self.flushPending() { continuation.yield(line) }
            }
            if process.terminationReason == .exit, process.terminationStatus != 0 {
                continuation.finish(throwing: TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator log stream ended.",
                    details: [.init(key: "status", value: String(process.terminationStatus))]
                ))
            } else {
                continuation.finish()
            }
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        do {
            try process.run()
        } catch {
            output.fileHandleForReading.readabilityHandler = nil
            continuation.finish(throwing: error)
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
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.interrupt() }
        continuation.finish()
    }

    private func flushPending() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard !pending.isEmpty else { return [] }
        defer { pending.removeAll() }
        return [String(decoding: pending, as: UTF8.self)]
    }

    private func append(_ data: Data) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        var lines: [String] = []
        for byte in data {
            if byte == UInt8(ascii: "\n") {
                lines.append(String(decoding: pending, as: UTF8.self))
                pending.removeAll(keepingCapacity: true)
            } else if pending.count < Self.maximumLineBytes {
                pending.append(byte)
            }
        }
        return lines
    }
}
