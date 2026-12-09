import Foundation
import TrailLogging
import TrailRuntime
import TrailTools

package extension AndroidToolsBacking {
    func listAppDataSources(
        _ request: AppDataListSourcesRequest,
        for context: ToolSessionContext,
    ) async throws -> AppDataSourceListPayload {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        let payload = try await performAppDataRead {
            try await reader.listSources()
        }
        return try await AndroidAppDataSourceRegistry.shared.publish(
            payload,
            for: AndroidAppDataSourceScope(
                context: context,
                applicationID: request.applicationID,
            ),
        )
    }

    func readAppDataContent(
        _ request: AppDataReadContentRequest,
        for context: ToolSessionContext,
    ) async throws -> AppDataContent {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        let source = try await AndroidAppDataSourceRegistry.shared.resolve(
            request.sourceID,
            for: AndroidAppDataSourceScope(
                context: context,
                applicationID: request.applicationID,
            ),
        )
        return try await performAppDataRead {
            try await reader.readContent(sourceID: source.relativePath)
        }
    }

    func readAppDataTable(
        _ request: AppDataReadTableRequest,
        for context: ToolSessionContext,
    ) async throws -> AppDataTablePage {
        let reader = try await appDataReader(applicationID: request.applicationID, context: context)
        let source = try await AndroidAppDataSourceRegistry.shared.resolve(
            request.sourceID,
            for: AndroidAppDataSourceScope(
                context: context,
                applicationID: request.applicationID,
            ),
        )
        return try await performAppDataRead {
            try await reader.readTable(
                sourceID: source.relativePath,
                table: request.table,
                offset: request.offset,
                limit: request.limit,
                includeInternal: request.includeInternal,
            )
        }
    }
}

package extension AndroidToolsBacking {
    var appDataCapabilities: [ToolCapabilityAvailability] {
        guard adbExecutablePath != nil else {
            let diagnostic = hostToolDiagnostic ?? SafeDiagnostic(
                code: "android_app_data_adb_unavailable",
                message: "ADB is unavailable for Android App Data.",
            )
            let operations = ["listSources", "readContent", "readTable"].map {
                ToolOperationAvailability(id: $0, status: .unavailable, diagnostic: diagnostic)
            }
            return [ToolCapabilityAvailability(
                id: .appData,
                status: .unavailable,
                operations: operations,
                diagnostic: diagnostic,
            )]
        }

        let runAsDiagnostic = SafeDiagnostic(
            code: "android_app_data_run_as_conditional",
            message: "Android App Data is available only when the selected application permits run-as access.",
        )
        guard AndroidAppDataSQLiteReader.isAvailable else {
            let sqliteDiagnostic = SafeDiagnostic(
                code: "android_app_data_sqlite_unavailable",
                message: "This Trail host cannot open read-only SQLite snapshots.",
            )
            return [ToolCapabilityAvailability(
                id: .appData,
                status: .degraded,
                operations: [
                    ToolOperationAvailability(
                        id: "listSources",
                        status: .degraded,
                        diagnostic: runAsDiagnostic,
                    ),
                    ToolOperationAvailability(
                        id: "readContent",
                        status: .degraded,
                        diagnostic: runAsDiagnostic,
                    ),
                    ToolOperationAvailability(
                        id: "readTable",
                        status: .unavailable,
                        diagnostic: sqliteDiagnostic,
                    ),
                ],
                diagnostic: SafeDiagnostic(
                    code: "android_app_data_partially_available",
                    message: "Android App Data requires run-as access and this host cannot read SQLite snapshots.",
                ),
            )]
        }

        return [ToolCapabilityAvailability(
            id: .appData,
            status: .degraded,
            operations: [
                ToolOperationAvailability(
                    id: "listSources",
                    status: .degraded,
                    diagnostic: runAsDiagnostic,
                ),
                ToolOperationAvailability(
                    id: "readContent",
                    status: .degraded,
                    diagnostic: runAsDiagnostic,
                ),
                ToolOperationAvailability(
                    id: "readTable",
                    status: .degraded,
                    diagnostic: runAsDiagnostic,
                ),
            ],
            diagnostic: runAsDiagnostic,
        )]
    }
}

private extension AndroidToolsBacking {
    func appDataReader(
        applicationID: String,
        context: ToolSessionContext,
    ) async throws -> AndroidAppDataReader {
        try validate(context)
        let instance = try await requireInstance(for: context)
        guard let adbPath = adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for Android App Data.",
                details: [.init(key: "capability", value: ToolCapabilityID.appData.rawValue)],
                causes: [.hostTransportUnavailable],
            )
        }
        return AndroidAppDataReader(
            client: AndroidAppDataCommandClient(
                adbPath: adbPath,
                serial: instance.serial,
                expectedBootIdentity: instance.bootIdentity,
                commandExecutor: commandExecutor,
                binaryExecutor: AndroidAppDataSubprocessBinaryExecutor(),
                timeoutNanoseconds: policy.commandTimeoutNanoseconds,
            ),
            applicationID: applicationID,
            confirmSessionFence: {
                try await self.confirmInstance(instance, for: context)
            },
        )
    }

    func performAppDataRead<Result: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Result,
    ) async throws -> Result {
        do {
            return try await operation()
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch {
            AndroidAppDataLog.reader.debug(
                "Android App Data read failed; type=\(error: error), cause=\(String(describing: error), privacy: .private)"
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Could not read Android application data.",
                retryable: true,
                causes: [.internal],
            )
        }
    }
}
