import Foundation
import TrailLogging
import TrailClient

#if os(Windows)
import CRT
#elseif canImport(Darwin)
import Darwin
#else
import Glibc
#endif

actor TrailCLIProgress {
    typealias MonotonicNow = @Sendable () -> UInt64
    typealias Sleep = @Sendable (Duration) async throws -> Void
    typealias Write = @Sendable (String) -> Void

    static let appearanceDelayNanoseconds: UInt64 = 200_000_000
    static let frameIntervalNanoseconds: UInt64 = 100_000_000
    private static let logger = TrailLogger(.cli, "progress")

    private static let frames = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    private static let clearLine = "\r\u{001B}[2K"
    private static let hideCursor = "\u{001B}[?25l"
    private static let showCursor = "\u{001B}[?25h"

    private let enabled: Bool
    private let now: MonotonicNow
    private let sleep: Sleep
    private let write: Write
    private let automaticUpdates: Bool

    private var stage: String?
    private var startedAt: UInt64?
    private var lastFrameAt: UInt64?
    private var frameIndex = 0
    private var isVisible = false
    private var updateTask: Task<Void, Never>?

    init(
        enabled: Bool,
        now: @escaping MonotonicNow = TrailCLIProgress.continuousNow,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
        write: @escaping Write,
        automaticUpdates: Bool = true
    ) {
        self.enabled = enabled
        self.now = now
        self.sleep = sleep
        self.write = write
        self.automaticUpdates = automaticUpdates
    }

    static func isEnabled(
        json: Bool,
        variables: [String: String],
        standardErrorIsTTY: Bool
    ) -> Bool {
        guard !json, standardErrorIsTTY else { return false }
        guard variables["CI"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
        else { return false }
        return variables["TERM"]?.lowercased() != "dumb"
    }

    func start(stage: String) {
        guard enabled, startedAt == nil else { return }
        self.stage = stage
        startedAt = now()
        guard automaticUpdates else { return }
        let sleep = self.sleep
        updateTask = Task { [weak self] in
            do {
                try await sleep(.nanoseconds(Int64(Self.appearanceDelayNanoseconds)))
                while !Task.isCancelled {
                    await self?.renderIfDue()
                    try await sleep(.nanoseconds(Int64(Self.frameIntervalNanoseconds)))
                }
            } catch is CancellationError {
                return
            } catch {
                Self.logger.debug(
                    "Progress renderer stopped unexpectedly.",
                    ["error.type": .type(of: error)]
                )
            }
        }
    }

    func update(stage: String) {
        guard enabled, startedAt != nil else { return }
        self.stage = stage
        renderIfDue(force: true)
    }

    func renderIfDue(force: Bool = false) {
        guard enabled, let startedAt, let stage else { return }
        let current = now()
        guard current >= startedAt,
              current - startedAt >= Self.appearanceDelayNanoseconds
        else { return }
        if !force, let lastFrameAt,
           current >= lastFrameAt,
           current - lastFrameAt < Self.frameIntervalNanoseconds
        {
            return
        }
        let cursor = isVisible ? "" : Self.hideCursor
        write(cursor + Self.clearLine + Self.frames[frameIndex] + " " + stage)
        isVisible = true
        lastFrameAt = current
        frameIndex = (frameIndex + 1) % Self.frames.count
    }

    func finish() {
        updateTask?.cancel()
        updateTask = nil
        guard isVisible else {
            reset()
            return
        }
        write(Self.clearLine + Self.showCursor)
        reset()
    }

    private func reset() {
        stage = nil
        startedAt = nil
        lastFrameAt = nil
        frameIndex = 0
        isVisible = false
    }

    nonisolated private static func continuousNow() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}

enum TrailTerminal {
    static var standardErrorIsTTY: Bool {
        #if os(Windows)
        _isatty(_fileno(stderr)) != 0
        #else
        isatty(STDERR_FILENO) != 0
        #endif
    }
}

extension TrailCommandEnvironment {
    func progress(json: Bool) -> TrailCLIProgress {
        TrailCLIProgress(
            enabled: TrailCLIProgress.isEnabled(
                json: json,
                variables: variables,
                standardErrorIsTTY: standardErrorIsTTY
            ),
            write: writeStandardError
        )
    }
}

func withTrailProgress<Value: Sendable>(
    environment: TrailCommandEnvironment,
    json: Bool,
    stage: String,
    operation: () async throws -> Value
) async throws -> Value {
    let progress = environment.progress(json: json)
    await progress.start(stage: stage)
    // The stages Trail reports inside the operation (the same the MCP server sends as progress)
    // replace the command's own label while they run.
    let reporter = TrailProgressReporter(heartbeat: .seconds(3600)) { update in
        let stage = update.stage
        await progress.update(stage: stage.hasSuffix("…") ? stage : stage + "…")
    }
    do {
        let value = try await TrailProgress.reporting(to: reporter, stage: stage, operation)
        await progress.finish()
        return value
    } catch {
        await progress.finish()
        throw error
    }
}
