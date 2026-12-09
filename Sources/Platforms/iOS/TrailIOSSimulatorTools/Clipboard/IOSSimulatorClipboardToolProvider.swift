import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: ClipboardToolProvider {
    public func readClipboard(for context: ToolSessionContext) async throws -> String {
        try requireClipboardContext(context)
        let udid = context.deviceID.nativeIdentifier
        let arguments = switch Self.clipboardRoute() {
        case .devicectl:
            ["devicectl", "device", "pasteboard", "paste", "--quiet", "--device", udid]
        case .simctl:
            ["simctl", "pbpaste", udid]
        }
        let result = try await runClipboardCommand(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: arguments,
                outputLimitBytes: ClipboardContract.maximumUTF8Bytes + 1
            ),
            operation: "read",
            context: context
        )
        try ClipboardContract.validate(text: result.standardOutput)
        return result.standardOutput
    }

    public func writeClipboard(
        _ text: String,
        for context: ToolSessionContext
    ) async throws {
        try requireClipboardContext(context)
        try ClipboardContract.validate(text: text)
        let udid = context.deviceID.nativeIdentifier
        let arguments = switch Self.clipboardRoute() {
        case .devicectl:
            ["devicectl", "device", "pasteboard", "copy", "--quiet", "--device", udid]
        case .simctl:
            ["simctl", "pbcopy", udid]
        }
        _ = try await runClipboardCommand(
            SimulatorCommand(
                executable: configuration.xcrunPath,
                arguments: arguments,
                standardInput: Data(text.utf8),
                outputLimitBytes: 64 * 1_024
            ),
            operation: "write",
            context: context
        )
    }
}

extension IOSSimulatorToolsProvider {
    /// How the clipboard reaches the guest.
    enum ClipboardRoute: String, Sendable, Hashable {
        /// `devicectl device pasteboard`, which talks to the guest's `dtpasteboardd`.
        case devicectl
        /// `simctl pbcopy`/`pbpaste`, which predates CoreDevice and needs no guest service.
        case simctl
    }

    /// `devicectl device pasteboard` speaks to `dtpasteboardd` in the guest, and that service is
    /// part of the `dt*` family only Xcode 27's CoreSimulator installs. Xcode 26's `devicectl`
    /// does list simulators, so the binary being there proves nothing — the guest service is the
    /// fact. Without it, the pre-CoreDevice `simctl` route carries the clipboard.
    static func clipboardRoute(
        services: IOSSimulatorGuestServices = IOSSimulatorGuestServices()
    ) -> ClipboardRoute {
        let route: ClipboardRoute = services.availability(of: .pasteboard) == .available
            ? .devicectl
            : .simctl
        IOSSimulatorClipboardLog.native.notice(
            "Clipboard route: \(route, privacy: .private)"
        )
        return route
    }
}

private extension IOSSimulatorToolsProvider {
    func requireClipboardContext(_ context: ToolSessionContext) throws {
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator clipboard provider cannot serve this device namespace."
            )
        }
    }

    func runClipboardCommand(
        _ command: SimulatorCommand,
        operation: String,
        context: ToolSessionContext
    ) async throws -> SimulatorCommandResult {
        do {
            let result = try await commandExecutor.run(
                command,
                timeoutNanoseconds: max(1, policy.environmentMutationTimeoutNanoseconds)
            )
            guard result.termination.succeeded else {
                IOSSimulatorClipboardLog.native.debug(
                    "Clipboard \(operation, privacy: .private) returned a native failure for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "The iOS Simulator clipboard operation failed.",
                    retryable: true
                )
            }
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            IOSSimulatorClipboardLog.native.debug(
                "Clipboard \(operation, privacy: .private) failed for \(context.deviceID, privacy: .public); type=\(error: error) cause=\(String(describing: error), privacy: .private)"
            )
            throw error
        } catch {
            IOSSimulatorClipboardLog.native.debug(
                "Clipboard \(operation, privacy: .private) failed for \(context.deviceID, privacy: .public); type=\(error: error) cause=\(String(describing: error), privacy: .private)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The iOS Simulator clipboard operation failed.",
                retryable: true
            )
        }
    }
}

enum IOSSimulatorClipboardLog {
    static let native = TrailLogger(.ios, "clipboard")
}
