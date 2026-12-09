import Foundation
import Synchronization
import TrailRuntime

/// How long a cancelled setup process gets at each step before the next, harder signal.
public struct SetupCancellationTimings: Sendable, Hashable {
    /// SIGINT, then this long until SIGTERM.
    public var interruptToTerminate: Duration
    /// SIGTERM, then this long until SIGKILL.
    public var terminateToKill: Duration

    public init(interruptToTerminate: Duration, terminateToKill: Duration) {
        self.interruptToTerminate = interruptToTerminate
        self.terminateToKill = terminateToKill
    }

    public static let standard = SetupCancellationTimings(
        interruptToTerminate: .seconds(5),
        terminateToKill: .seconds(5)
    )
}

/// Sends SIGINT to the process group when begun, SIGTERM and SIGKILL if it is still alive after
/// each timeout. `finish()` (the process ended) stops the sequence.
private final class SetupCancellationEscalator: Sendable {
    private struct State {
        var task: Task<Void, Never>?
        var finished = false
    }

    private let handle: any SetupProcessHandle
    private let timings: SetupCancellationTimings
    private let state = Mutex(State())

    init(handle: any SetupProcessHandle, timings: SetupCancellationTimings) {
        self.handle = handle
        self.timings = timings
    }

    func begin() {
        state.withLock { state in
            guard state.task == nil, !state.finished else { return }
            state.task = Task { [handle, timings] in
                handle.signalGroup(SIGINT)
                guard await Self.wait(timings.interruptToTerminate) else { return }
                IOSSimulatorLog.runtime.debug("Setup process ignored SIGINT; sending SIGTERM.")
                handle.signalGroup(SIGTERM)
                guard await Self.wait(timings.terminateToKill) else { return }
                IOSSimulatorLog.runtime.debug("Setup process ignored SIGTERM; sending SIGKILL.")
                handle.signalGroup(SIGKILL)
            }
        }
    }

    func finish() {
        state.withLock { state in
            state.finished = true
            state.task?.cancel()
        }
    }

    /// False when the escalation was cancelled while waiting (the process ended).
    private static func wait(_ duration: Duration) async -> Bool {
        // `try?`: the only error is cancellation, which `Task.isCancelled` reports right after.
        try? await Task.sleep(for: duration)
        return !Task.isCancelled
    }
}

/// Splits streamed bytes into lines at `\r` and `\n`: `xcodebuild` redraws its progress line
/// with carriage returns, so a "line" ends at either. Empty lines are dropped.
struct SetupLineSplitter {
    private var pending: [UInt8] = []

    mutating func feed(_ data: Data) -> [String] {
        var lines: [String] = []
        for byte in data {
            if byte == 0x0A || byte == 0x0D {
                if !pending.isEmpty {
                    lines.append(String(decoding: pending, as: UTF8.self))
                    pending.removeAll(keepingCapacity: true)
                }
            } else {
                pending.append(byte)
            }
        }
        return lines
    }

    mutating func flush() -> String? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll(keepingCapacity: true) }
        return String(decoding: pending, as: UTF8.self)
    }
}

extension IOSPlatformSetupProvider {
    /// A stable locale for the child where `xcodebuild` honours it; the parser also accepts the
    /// Mac's own locale (decimal comma).
    static let downloadEnvironment = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
    static let failureTailLines = 20
    static let failureDetailLimit = 400

    static func downloadArguments(build: String?) -> [String] {
        var arguments = ["-downloadPlatform", "iOS", "-architectureVariant", "arm64"]
        if let build, !build.isEmpty { arguments += ["-buildVersion", build] }
        return arguments
    }

    // MARK: - Download

    func runDownload(
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        let developerDirectory = try resolvedDeveloperDirectory()
        var environment = Self.downloadEnvironment
        environment["DEVELOPER_DIR"] = developerDirectory
        // A version (`--api`-style request) names its build through the same catalog detection uses.
        var build = input.build
        if build == nil, input.systemVersion != nil {
            build = await detect(requested: input).system?.build
        }
        let spec = SetupProcessSpec(
            executable: "xcodebuild",
            arguments: Self.downloadArguments(build: build),
            environment: environment
        )
        let handle: any SetupProcessHandle
        do {
            handle = try launcher.launch(spec)
        } catch {
            IOSSimulatorLog.runtime.debug("xcodebuild -downloadPlatform did not launch: \(error: error)")
            throw PlatformSetupRunError.failed(
                XcodeDownloadFailureClassifier.classify(exitCode: nil, stderrTail: "", toolMissing: true),
                detail: "xcodebuild did not launch"
            )
        }

        progress(PlatformSetupProgress(phase: .preparing))
        let escalator = SetupCancellationEscalator(handle: handle, timings: cancellation)
        // Not a child of this task: waiting for the exit must outlive the cancellation.
        let exitTask = Task { await handle.waitForExit() }
        let parser = XcodeDownloadOutputParser()

        let consumed = await withTaskCancellationHandler {
            await Self.consume(handle.output, parser: parser, progress: progress)
        } onCancel: {
            escalator.begin()
        }
        let exit = await exitTask.value
        let cancelled = Task.isCancelled
        escalator.finish()
        if cancelled {
            // The leader is gone; anything it started that ignored SIGINT is not waited for.
            handle.signalGroup(SIGKILL)
            throw CancellationError()
        }

        if consumed.alreadyInstalled { return }
        switch exit {
        case .exited(0):
            return
        case let .exited(code):
            throw Self.failure(exitCode: code, consumed: consumed)
        case let .signaled(signal):
            IOSSimulatorLog.runtime.debug(
                "xcodebuild -downloadPlatform ended by signal \(signal, privacy: .public)"
            )
            throw Self.failure(exitCode: nil, consumed: consumed)
        }
    }

    private struct ConsumedOutput: Sendable {
        var alreadyInstalled = false
        var standardOutputTail: [String] = []
        var standardErrorTail: [String] = []
    }

    private static func consume(
        _ output: AsyncStream<SetupProcessChunk>,
        parser: XcodeDownloadOutputParser,
        progress: @Sendable (PlatformSetupProgress) -> Void
    ) async -> ConsumedOutput {
        var result = ConsumedOutput()
        var splitters: [SetupProcessChunk.Stream: SetupLineSplitter] = [
            .standardOutput: SetupLineSplitter(),
            .standardError: SetupLineSplitter(),
        ]
        func handle(_ line: String, from stream: SetupProcessChunk.Stream) {
            switch stream {
            case .standardOutput: result.standardOutputTail.append(line)
            case .standardError: result.standardErrorTail.append(line)
            }
            if result.standardOutputTail.count > failureTailLines * 4 {
                result.standardOutputTail.removeFirst(failureTailLines)
            }
            if result.standardErrorTail.count > failureTailLines * 4 {
                result.standardErrorTail.removeFirst(failureTailLines)
            }
            guard let event = parser.parse(line) else { return }
            switch event {
            case let .progress(update): progress(update)
            case .alreadyInstalled: result.alreadyInstalled = true
            case .finished: progress(PlatformSetupProgress(phase: .installing))
            }
        }
        for await chunk in output {
            var splitter = splitters[chunk.stream] ?? SetupLineSplitter()
            for line in splitter.feed(chunk.data) { handle(line, from: chunk.stream) }
            splitters[chunk.stream] = splitter
        }
        for (stream, var splitter) in splitters {
            if let line = splitter.flush() { handle(line, from: stream) }
        }
        return result
    }

    private static func failure(exitCode: Int32?, consumed: ConsumedOutput) -> PlatformSetupRunError {
        let errorTail = consumed.standardErrorTail.suffix(failureTailLines).joined(separator: "\n")
        let outputTail = consumed.standardOutputTail.suffix(failureTailLines).joined(separator: "\n")
        let combined = [errorTail, outputTail].filter { !$0.isEmpty }.joined(separator: "\n")
        let failureClass = XcodeDownloadFailureClassifier.classify(exitCode: exitCode, stderrTail: combined)
        return .failed(failureClass, detail: String(combined.suffix(failureDetailLimit)))
    }

    // MARK: - Create device

    func createDevice(input: PlatformSetupRunInput) async throws {
        let developerDirectory = try resolvedDeveloperDirectory()
        let planned = await detect(requested: input)
        // `xcodebuild -downloadPlatform` creates the runtime's default simulators itself (measured
        // 12 devices for iOS 27.3). With one there already, a default request is done.
        if !input.isAddDeviceRequest, planned.device?.exists == true {
            IOSSimulatorLog.runtime.debug("A simulator for the runtime exists already; nothing to create.")
            return
        }
        guard let deviceTypeID = input.deviceTypeID ?? planned.device?.modelID else {
            throw PlatformSetupRunError.failed(.unknown, detail: "no simulator model to create")
        }
        // An add-device request's planned name is already unique among the Mac's simulators.
        let name = (input.isAddDeviceRequest ? planned.device?.name : nil)
            ?? input.deviceName
            ?? (input.deviceTypeID == nil ? planned.device?.name : nil)
            ?? Self.defaultDeviceName(deviceTypeID: deviceTypeID)
        let runtimeID = await runtimeIdentifier(
            build: planned.system?.build,
            developerDirectory: developerDirectory
        )
        let arguments = Self.createArguments(name: name, deviceTypeID: deviceTypeID, runtimeID: runtimeID)
        let output: XcodeToolOutput
        do {
            output = try await runner.run(
                XcodeToolInvocation(
                    executable: "xcrun",
                    arguments: arguments,
                    developerDirectory: developerDirectory
                ),
                timeoutSeconds: Self.createTimeoutSeconds
            )
        } catch {
            try Task.checkCancellation()
            IOSSimulatorLog.runtime.debug("simctl create did not run: \(error: error)")
            throw PlatformSetupRunError.failed(.tool, detail: "simctl create did not run")
        }
        guard output.succeeded else {
            IOSSimulatorLog.runtime.debug(
                "simctl create exited \(output.exitCode.map { String($0) } ?? "by signal", privacy: .private): \(String(output.standardError.suffix(300)), privacy: .private)"
            )
            throw PlatformSetupRunError.failed(
                XcodeDownloadFailureClassifier.classify(
                    exitCode: output.exitCode,
                    stderrTail: output.standardError
                ),
                detail: String(output.standardError.suffix(Self.failureDetailLimit))
            )
        }
    }

    static let createTimeoutSeconds: Double = 60

    /// `simctl create <name> <device type> [<runtime>]`; created in CoreSimulator's default
    /// device set (no `--set`), the one Trail lists and watches.
    static func createArguments(name: String, deviceTypeID: String, runtimeID: String?) -> [String] {
        var arguments = ["simctl", "create", name, deviceTypeID]
        if let runtimeID { arguments.append(runtimeID) }
        return arguments
    }

    /// `com.apple.CoreSimulator.SimDeviceType.iPhone-18-Pro` -> `iPhone 18 Pro`.
    static func defaultDeviceName(deviceTypeID: String) -> String {
        let last = deviceTypeID.split(separator: ".").last.map(String.init) ?? deviceTypeID
        return last.replacingOccurrences(of: "-", with: " ")
    }

    private func runtimeIdentifier(build: String?, developerDirectory: String) async -> String? {
        guard let build else { return nil }
        let invocation = XcodeToolInvocation(
            executable: "xcrun",
            arguments: ["simctl", "list", "-j", "runtimes"],
            developerDirectory: developerDirectory
        )
        let output: XcodeToolOutput
        do {
            output = try await runner.run(invocation, timeoutSeconds: Self.probeTimeoutSeconds)
        } catch {
            IOSSimulatorLog.runtime.debug("Runtime list for simctl create did not run: \(error: error)")
            return nil
        }
        guard output.succeeded else { return nil }
        do {
            let list = try JSONDecoder().decode(IOSSetupProbe.RuntimeList.self, from: Data(output.standardOutput.utf8))
            return list.runtimes.first { $0.buildversion == build && $0.isAvailable != false }?.identifier
        } catch {
            IOSSimulatorLog.runtime.debug("Runtime list for simctl create unreadable: \(error: error)")
            return nil
        }
    }

    private func resolvedDeveloperDirectory() throws -> String {
        switch toolchain() {
        case let .success(resolved):
            return resolved.developerDirectory
        case let .failure(error):
            IOSSimulatorLog.runtime.debug(
                "Setup step cannot run without a toolchain: \(error.reason, privacy: .private)"
            )
            throw PlatformSetupRunError.failed(.tool, detail: "no usable Xcode toolchain")
        }
    }
}
