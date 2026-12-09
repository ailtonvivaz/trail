import Foundation
import TrailAndroidShared
import TrailRuntime
import TrailTools

package enum AndroidObservabilityLog {
    package static let native = TrailLogger(.android, "observability")
}

package extension AndroidToolsBacking {
    var observabilityCapabilities: [ToolCapabilityAvailability] {
        let status: ToolCapabilityStatus = adbExecutablePath == nil ? .unavailable : .ready
        let diagnostic = adbExecutablePath == nil ? observabilityUnavailableDiagnostic : nil
        return [
            ToolCapabilityAvailability(
                id: .logs,
                status: status,
                operations: ["backfill", "follow"].map {
                    ToolOperationAvailability(id: $0, status: status, diagnostic: diagnostic)
                },
                diagnostic: diagnostic,
            ),
            ToolCapabilityAvailability(
                id: .performance,
                status: status,
                operations: [
                    ToolOperationAvailability(
                        id: "sample",
                        status: status,
                        diagnostic: diagnostic,
                    ),
                ],
                diagnostic: diagnostic,
            ),
        ]
    }

    func runObservabilityADB(
        _ arguments: [String],
        operation: String,
        deviceID: DeviceID,
        outputLimitBytes: Int = LogBackfillLimits.maximumAggregateRawBytes,
    ) async throws -> AndroidCommandResult {
        guard let adbExecutablePath else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "ADB is unavailable for this Android Tool operation.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "operation", value: operation),
                ],
                causes: [.hostTransportUnavailable],
            )
        }

        do {
            return try await commandExecutor.run(
                AndroidCommand(
                    executable: adbExecutablePath,
                    arguments: arguments,
                    outputLimitBytes: outputLimitBytes,
                ),
                timeoutNanoseconds: max(1, policy.commandTimeoutNanoseconds),
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AndroidCommandExecutionError {
            AndroidObservabilityLog.native.debug(
                "Android observability command execution failed.",
                [
                    "device": .public(deviceID),
                    "operation": .private(operation),
                    "error.code": .private(error.diagnostic.code),
                ]
            )
            if case .timedOut = error {
                throw TrailError(
                    code: .timeout,
                    message: "The Android Tool operation exceeded its deadline.",
                    retryable: true,
                    details: [
                        .init(key: "deviceId", value: deviceID.rawValue),
                        .init(key: "operation", value: operation),
                    ],
                )
            }
            throw nativeObservabilityFailure(operation: operation, deviceID: deviceID)
        } catch let error as TrailError where error.code == .timeout {
            AndroidObservabilityLog.native.debug(
                "Android observability command timed out.",
                [
                    "device": .public(deviceID),
                    "operation": .private(operation),
                ]
            )
            throw TrailError(
                code: .timeout,
                message: "The Android Tool operation exceeded its deadline.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "operation", value: operation),
                ],
            )
        } catch {
            AndroidObservabilityLog.native.debug(
                "Android observability command failed.",
                [
                    "device": .public(deviceID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                ]
            )
            throw nativeObservabilityFailure(operation: operation, deviceID: deviceID)
        }
    }

    func nativeObservabilityFailure(operation: String, deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "An Android Tool command could not be completed.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "operation", value: operation),
            ],
        )
    }

    private var observabilityUnavailableDiagnostic: SafeDiagnostic {
        hostToolDiagnostic ?? SafeDiagnostic(
            code: "android_adb_unavailable",
            message: "ADB is unavailable for Android observability Tools.",
            fields: [.init(key: "providerId", value: providerID)],
        )
    }
}
