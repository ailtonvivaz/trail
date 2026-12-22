import Foundation
import Subprocess
import Synchronization
import TrailRuntime

/// A running command that reads its standard input until it is closed.
package protocol AndroidCommandPipe: Sendable {
    /// Why nothing written now arrives: what the command printed, or that it ended. Nil while it reads.
    var ending: String? { get }
    /// Hands `text` over in order; fails when the command no longer reads.
    func write(_ text: String) throws
    /// Returns once the process is gone.
    func close() async
}

package protocol AndroidCommandPipeOpening: Sendable {
    func open(_ command: AndroidCommand) -> any AndroidCommandPipe
}

package struct AndroidSubprocessPipeOpener: AndroidCommandPipeOpening {
    package init() {}

    package func open(_ command: AndroidCommand) -> any AndroidCommandPipe { AndroidSubprocessPipe(command) }
}

/// For commands that say nothing while they work: anything printed is a failure and ends the pipe.
private final class AndroidSubprocessPipe: AndroidCommandPipe {
    private final class Ending: Sendable {
        let text = Mutex<String?>(nil)
        func set(_ value: String) { text.withLock { if $0 == nil { $0 = value } } }
    }

    private let end = Ending()
    private let input: AsyncStream<String>.Continuation
    private let task: Task<Void, Never>

    var ending: String? { end.text.withLock { $0 } }

    init(_ command: AndroidCommand) {
        let (texts, input) = AsyncStream<String>.makeStream()
        self.input = input
        task = Task { [end] in
            defer {
                end.set("ended")
                input.finish()
            }
            do {
                SpawnLedger.shared.recordStart(executable: command.executable, arguments: command.arguments)
                _ = try await Subprocess.run(
                    .name(command.executable),
                    arguments: Arguments(command.arguments),
                    platformOptions: Self.platformOptions,
                    // A longer read would hold a short message back until the command ends.
                    preferredBufferSize: 1
                ) { _, standardInput, standardOutput, standardError in
                    async let output: Void = Self.watch(standardOutput, end: end, input: input)
                    async let errors: Void = Self.watch(standardError, end: end, input: input)
                    for await text in texts { _ = try await standardInput.write(text) }
                    try await standardInput.finish()
                    _ = try await (output, errors)
                }
            } catch is CancellationError {
                return
            } catch {
                AndroidLog.device.debug(
                    "Android command pipe failed", ["error": .error(error)]
                )
            }
        }
    }

    deinit { input.finish() }

    func write(_ text: String) throws {
        guard ending == nil, case .enqueued = input.yield(text) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android command no longer reads its input.",
                retryable: true
            )
        }
    }

    func close() async {
        end.set("closed")
        input.finish()
        task.cancel()
        await task.value
    }

    /// Ends the pipe at the first line printed, or when the command closes its output.
    private static func watch(
        _ source: AsyncBufferSequence, end: Ending, input: AsyncStream<String>.Continuation
    ) async throws {
        defer { input.finish() }
        var line: [UInt8] = []
        for try await buffer in source {
            line.append(contentsOf: buffer.withUnsafeBytes { Array($0) })
            if line.last == UInt8(ascii: "\n") || line.count >= 240 { break }
        }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        end.set(text.isEmpty ? "ended" : text)
    }

    private static var platformOptions: PlatformOptions {
        var options = PlatformOptions()
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(1))]
        return options
    }
}
