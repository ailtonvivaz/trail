import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: LocationToolProvider {
    public func setLocation(
        _ coordinates: LocationCoordinates,
        for context: ToolSessionContext
    ) async throws {
        try await runLocationCommand(
            arguments: [
                "location",
                context.deviceID.nativeIdentifier,
                "set",
                "\(coordinates.latitude),\(coordinates.longitude)",
            ],
            operation: "set",
            context: context
        )
    }

    public func clearLocation(for context: ToolSessionContext) async throws {
        try await runLocationCommand(
            arguments: ["location", context.deviceID.nativeIdentifier, "clear"],
            operation: "clear",
            context: context
        )
    }

    private func runLocationCommand(
        arguments: [String],
        operation: String,
        context: ToolSessionContext
    ) async throws {
        try Task.checkCancellation()
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator Tools provider cannot serve this device namespace.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "expectedNamespace", value: namespace.rawValue),
                    .init(key: "actualNamespace", value: context.deviceID.namespace.rawValue),
                ]
            )
        }

        let result: SimulatorCommandResult
        do {
            result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: ["simctl"] + arguments,
                    outputLimitBytes: 64 * 1_024
                ),
                timeoutNanoseconds: max(1, policy.environmentMutationTimeoutNanoseconds)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .timeout {
            IOSSimulatorLocationLog.native.debug(
                "Location \(operation, privacy: .private) timed out for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            throw TrailError(
                code: .timeout,
                message: "Changing the iOS Simulator location exceeded its deadline.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        } catch {
            IOSSimulatorLocationLog.native.debug(
                "Location \(operation, privacy: .private) failed for \(context.deviceID, privacy: .public); cause=\(error: error)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not change the iOS Simulator location.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }

        guard result.termination.succeeded else {
            IOSSimulatorLocationLog.native.debug(
                "Location \(operation, privacy: .private) returned a native failure for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not change the iOS Simulator location.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
        if !result.standardError.isEmpty {
            IOSSimulatorLocationLog.native.debug(
                "Location \(operation, privacy: .private) completed with a diagnostic for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
        }
    }
}

private enum IOSSimulatorLocationLog {
    static let native = TrailLogger(.ios, "location")
}
