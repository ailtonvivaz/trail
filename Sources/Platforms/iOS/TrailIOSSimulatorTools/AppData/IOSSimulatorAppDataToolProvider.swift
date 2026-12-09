import Foundation
import TrailLogging
import TrailIOSSimulator
import TrailRuntime
import TrailTools

extension IOSSimulatorToolsProvider: AppDataToolProvider {
    public func listAppDataSources(
        _ request: AppDataListSourcesRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataSourceListPayload {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        return try await performFileRead { try reader.listSources() }
    }

    public func readAppDataContent(
        _ request: AppDataReadContentRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataContent {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        return try await performFileRead { try reader.readContent(sourceID: request.sourceID) }
    }

    public func readAppDataTable(
        _ request: AppDataReadTableRequest,
        for context: ToolSessionContext
    ) async throws -> AppDataTablePage {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        return try await performFileRead {
            try reader.readTable(
                sourceID: request.sourceID,
                table: request.table,
                offset: request.offset,
                limit: request.limit,
                includeInternal: request.includeInternal
            )
        }
    }
}

extension IOSSimulatorToolsProvider: AppDataChangeObserving {
    /// The app's data container on the host, watched by FSEvents: a write the app makes there
    /// (preferences, a database, its WAL) reaches the observation without a read.
    public func appDataChanges(
        applicationID: String,
        sourceID _: String?,
        for context: ToolSessionContext
    ) async throws -> AsyncStream<Void> {
        let reader = try await appDataReader(applicationID: applicationID, context: context)
        // Files under `tmp/` and `Library/Caches/` are left out: apps write them all the time and
        // no App Data source comes from them.
        return FileTreeWatcher.changes(
            of: reader.containerURL,
            depth: .files(ignoring: ["tmp/", "Library/Caches/"]),
            label: "app-data.\(context.deviceID.nativeIdentifier).\(applicationID)"
        ) ?? AsyncStream { $0.finish() }
    }
}

private extension IOSSimulatorToolsProvider {
    func appDataReader(
        applicationID: String,
        context: ToolSessionContext
    ) async throws -> IOSSimulatorAppDataReader {
        try Task.checkCancellation()
        guard context.deviceID.namespace == namespace else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The iOS Simulator App Data provider cannot serve this device namespace.",
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.appData.rawValue),
                ]
            )
        }

        let result: SimulatorCommandResult
        do {
            result = try await commandExecutor.run(
                SimulatorCommand(
                    executable: configuration.xcrunPath,
                    arguments: [
                        "simctl", "get_app_container", context.deviceID.nativeIdentifier,
                        applicationID, "data",
                    ],
                    outputLimitBytes: 1 * 1_024 * 1_024
                ),
                timeoutNanoseconds: max(1, policy.appDataContainerTimeoutNanoseconds)
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw nativeAppDataError(error, deviceID: context.deviceID)
        }

        guard result.termination.succeeded else {
            IOSSimulatorAppDataLog.native.debug(
                "Could not resolve App Data container for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
            throw TrailError(
                code: .targetNotFound,
                message: "The application data container is unavailable in the iOS Simulator.",
                details: [
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "applicationId", value: applicationID),
                ]
            )
        }

        let path = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), !path.contains("\n") else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "CoreSimulator returned an invalid application data container path.",
                retryable: true,
                details: [.init(key: "deviceId", value: context.deviceID.rawValue)]
            )
        }
        if !result.standardError.isEmpty {
            IOSSimulatorAppDataLog.native.debug(
                "CoreSimulator App Data container diagnostic for \(context.deviceID, privacy: .public); stderr=\(result.standardError, privacy: .private)"
            )
        }
        return IOSSimulatorAppDataReader(
            containerURL: URL(fileURLWithPath: path, isDirectory: true),
            applicationID: applicationID
        )
    }

    func performFileRead<Result: Sendable>(
        _ operation: @escaping @Sendable () throws -> Result
    ) async throws -> Result {
        let task = Task.detached(priority: .userInitiated, operation: operation)
        return try await withTaskCancellationHandler {
            do {
                return try await task.value
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as TrailError {
                throw error
            } catch {
                IOSSimulatorAppDataLog.native.debug(
                    "App Data file read failed; type=\(error: error), cause=\(String(describing: error), privacy: .private)"
                )
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Could not read application data from the iOS Simulator.",
                    retryable: true
                )
            }
        } onCancel: {
            task.cancel()
        }
    }

    func nativeAppDataError(_ error: Error, deviceID: DeviceID) -> TrailError {
        if let error = error as? TrailError, error.code == .cancelled {
            return TrailError(
                code: .cancelled,
                message: "Reading iOS Simulator App Data was cancelled.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        if let error = error as? TrailError, error.code == .timeout {
            IOSSimulatorAppDataLog.native.debug(
                "Resolving App Data container timed out for \(deviceID, privacy: .public); cause=\(error: error)"
            )
            return TrailError(
                code: .timeout,
                message: "Resolving the iOS Simulator App Data container exceeded its deadline.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        IOSSimulatorAppDataLog.native.debug(
            "Resolving App Data container failed for \(deviceID, privacy: .public); type=\(error: error), cause=\(String(describing: error), privacy: .private)"
        )
        return TrailError(
            code: .hostTransportUnavailable,
            message: "Could not resolve the iOS Simulator App Data container.",
            retryable: true,
            details: [.init(key: "deviceId", value: deviceID.rawValue)]
        )
    }
}

private enum IOSSimulatorAppDataLog {
    static let native = TrailLogger(.ios, "app-data.provider")
}
