import Foundation

/// One finite run of an Xcode tool (`xcrun simctl …`, `xcodebuild …`) under a developer directory.
public struct XcodeToolInvocation: Sendable, Hashable {
    public var executable: String
    public var arguments: [String]
    /// `DEVELOPER_DIR` for the child: the same Xcode the rest of Trail drives.
    public var developerDirectory: String

    public init(executable: String, arguments: [String], developerDirectory: String) {
        self.executable = executable
        self.arguments = arguments
        self.developerDirectory = developerDirectory
    }
}

public struct XcodeToolOutput: Sendable, Hashable {
    /// `nil` when the process ended by a signal.
    public var exitCode: Int32?
    public var standardOutput: String
    public var standardError: String

    public init(exitCode: Int32?, standardOutput: String, standardError: String) {
        self.exitCode = exitCode
        self.standardOutput = standardOutput
        self.standardError = standardError
    }

    public var succeeded: Bool { exitCode == 0 }
}

/// The seam the setup provider runs Xcode tools through; tests inject a fake.
public protocol XcodeToolRunning: Sendable {
    func run(_ invocation: XcodeToolInvocation, timeoutSeconds: Double) async throws -> XcodeToolOutput
}

/// Production runner on top of the simulator command executor.
public struct SimulatorXcodeToolRunner: XcodeToolRunning {
    private let executor: any SimulatorCommandExecuting

    public init(executor: any SimulatorCommandExecuting = SubprocessCommandExecutor()) {
        self.executor = executor
    }

    public func run(
        _ invocation: XcodeToolInvocation,
        timeoutSeconds: Double
    ) async throws -> XcodeToolOutput {
        let command = SimulatorCommand(
            executable: invocation.executable,
            arguments: invocation.arguments,
            environment: ["DEVELOPER_DIR": invocation.developerDirectory]
        )
        let result = try await executor.run(
            command,
            timeoutNanoseconds: UInt64(max(timeoutSeconds, 1) * 1_000_000_000)
        )
        let exitCode: Int32?
        switch result.termination {
        case let .exited(code): exitCode = code
        case .signaled: exitCode = nil
        }
        return XcodeToolOutput(
            exitCode: exitCode,
            standardOutput: result.standardOutput,
            standardError: result.standardError
        )
    }
}
