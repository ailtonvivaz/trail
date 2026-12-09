import TrailAndroidShared
import TrailRuntime

/// One currently running Android Emulator instance resolved from a stable AVD identity.
package typealias AndroidEmulatorRunningInstance = AndroidRunningInstance

/// Resolves the ephemeral ADB serial for one stable Android Emulator `DeviceID`.
///
/// Resolution fails closed: every visible emulator must be correlated before uniqueness can be
/// proven, and a Session boot fence is checked against the kernel boot identity immediately before
/// the instance is returned.
package struct AndroidEmulatorInstanceResolver: Sendable {
    private static let defaultCommandTimeoutNanoseconds: UInt64 = 15_000_000_000

    private let adbPath: String
    private let executor: any AndroidCommandExecuting
    private let parser: AndroidEmulatorDiscoveryParser
    private let commandTimeoutNanoseconds: UInt64

    package init(
        adbPath: String,
        executor: any AndroidCommandExecuting,
        parser: AndroidEmulatorDiscoveryParser = AndroidEmulatorDiscoveryParser(),
        commandTimeoutNanoseconds: UInt64 = Self.defaultCommandTimeoutNanoseconds
    ) {
        self.adbPath = adbPath
        self.executor = executor
        self.parser = parser
        self.commandTimeoutNanoseconds = commandTimeoutNanoseconds
    }

    package func resolve(
        _ deviceID: DeviceID,
        expectedBootIdentity: String? = nil
    ) async throws -> AndroidEmulatorRunningInstance {
        guard deviceID.namespace == .androidEmulator else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the Android Emulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        let deviceListOutput = try await execute(
            arguments: ["devices", "-l"],
            source: "adb devices -l"
        )
        let records = try parser.parseADBDevices(deviceListOutput)
        var matches: [AndroidADBDeviceRecord] = []

        for record in records {
            let avdNameOutput = try await execute(
                arguments: ["-s", record.serial, "emu", "avd", "name"],
                source: "adb emu avd name",
                serial: record.serial
            )
            guard let avdName = parser.parseAVDName(avdNameOutput) else {
                throw transportUnavailable(
                    message: "ADB returned an invalid Android Emulator AVD identity.",
                    source: "adb emu avd name",
                    serial: record.serial
                )
            }
            if avdName == deviceID.nativeIdentifier {
                matches.append(record)
            }
        }

        guard !matches.isEmpty else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No running Android Emulator instance matches the requested AVD.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard matches.count == 1, let match = matches.first else {
            throw TrailError(
                code: .deviceAmbiguous,
                message: "Multiple running Android Emulator instances match the requested AVD.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serials", value: matches.map(\.serial).sorted().joined(separator: ",")),
                ]
            )
        }
        guard !match.hasConflictingStates, match.soleState == "device" else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator instance is not ready for commands.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: match.serial),
                    .init(key: "adbStates", value: match.states.joined(separator: ",")),
                ]
            )
        }

        let readinessOutput = try await execute(
            arguments: ["-s", match.serial, "shell", "getprop", "sys.boot_completed"],
            source: "adb shell getprop sys.boot_completed",
            serial: match.serial
        )
        var bootCompletion = parser.bootCompletionState(readinessOutput)
        if bootCompletion == .unknown {
            let legacyReadinessOutput = try await execute(
                arguments: ["-s", match.serial, "shell", "getprop", "dev.bootcomplete"],
                source: "adb shell getprop dev.bootcomplete",
                serial: match.serial
            )
            bootCompletion = parser.bootCompletionState(legacyReadinessOutput)
        }
        guard bootCompletion == .complete else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator has not completed booting.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: match.serial),
                ]
            )
        }

        let bootIdentityOutput = try await execute(
            arguments: [
                "-s", match.serial, "shell", "cat", "/proc/sys/kernel/random/boot_id",
            ],
            source: "adb shell cat /proc/sys/kernel/random/boot_id",
            serial: match.serial
        )
        guard let bootIdentity = parser.parseBootIdentity(bootIdentityOutput) else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android Emulator boot instance could not be identified.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: match.serial),
                ]
            )
        }

        if let expectedBootIdentity,
           bootIdentity != expectedBootIdentity.lowercased()
        {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android Emulator boot identity changed before Session setup.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serial", value: match.serial),
                    .init(key: "expectedBootIdentity", value: expectedBootIdentity.lowercased()),
                    .init(key: "actualBootIdentity", value: bootIdentity),
                ]
            )
        }

        return AndroidEmulatorRunningInstance(
            deviceID: deviceID,
            serial: match.serial,
            bootIdentity: bootIdentity
        )
    }

    /// Resolves only the ephemeral ADB serial needed by a lifecycle command. Unlike Session
    /// resolution, this intentionally accepts an emulator that is still booting.
    package func resolveLifecycleSerial(_ deviceID: DeviceID) async throws -> String {
        guard deviceID.namespace == .androidEmulator else {
            throw TrailError(
                code: .deviceNotFound,
                message: "The device does not belong to the Android Emulator adapter.",
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }

        let deviceListOutput = try await execute(
            arguments: ["devices", "-l"],
            source: "adb devices -l"
        )
        let records = try parser.parseADBDevices(deviceListOutput)
        var matches: [AndroidADBDeviceRecord] = []
        for record in records where !record.hasConflictingStates && record.soleState == "device" {
            let avdNameOutput = try await execute(
                arguments: ["-s", record.serial, "emu", "avd", "name"],
                source: "adb emu avd name",
                serial: record.serial
            )
            if parser.parseAVDName(avdNameOutput) == deviceID.nativeIdentifier {
                matches.append(record)
            }
        }

        guard !matches.isEmpty else {
            throw TrailError(
                code: .deviceNotFound,
                message: "No command-ready Android Emulator instance matches the requested AVD.",
                retryable: true,
                details: [.init(key: "deviceId", value: deviceID.rawValue)]
            )
        }
        guard matches.count == 1, let match = matches.first else {
            throw TrailError(
                code: .deviceAmbiguous,
                message: "Multiple Android Emulator instances match the requested AVD.",
                details: [
                    .init(key: "deviceId", value: deviceID.rawValue),
                    .init(key: "serials", value: matches.map(\.serial).sorted().joined(separator: ",")),
                ]
            )
        }
        return match.serial
    }

    private func execute(
        arguments: [String],
        source: String,
        serial: String? = nil
    ) async throws -> String {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: adbPath, arguments: arguments),
                timeoutNanoseconds: commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                throw transportUnavailable(
                    message: "An ADB instance-resolution command failed.",
                    source: source,
                    serial: serial
                )
            }
            return result.standardOutput
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw transportUnavailable(
                message: "An ADB instance-resolution command could not be executed.",
                source: source,
                serial: serial,
                cause: error.code
            )
        } catch {
            throw transportUnavailable(
                message: "An ADB instance-resolution command could not be executed.",
                source: source,
                serial: serial
            )
        }
    }

    private func transportUnavailable(
        message: String,
        source: String,
        serial: String? = nil,
        cause: TrailErrorCode? = nil
    ) -> TrailError {
        var details = [TrailErrorDetail(key: "source", value: source)]
        if let serial {
            details.append(.init(key: "serial", value: serial))
        }
        return TrailError(
            code: .hostTransportUnavailable,
            message: message,
            retryable: true,
            details: details,
            causes: cause.map { [$0] } ?? []
        )
    }
}
