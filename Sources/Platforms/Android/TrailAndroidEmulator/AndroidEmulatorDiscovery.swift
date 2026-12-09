import Foundation
import TrailAndroidShared
import TrailRuntime

/// Parsed `adb devices -l` observation for one emulator serial.
///
/// Exact duplicate lines collapse into one record. Conflicting states remain explicit so the
/// merge can fail closed instead of choosing whichever line happened to appear last.
package struct AndroidADBDeviceRecord: Sendable, Equatable {
    package let serial: String
    package let states: [String]

    package var hasConflictingStates: Bool { states.count > 1 }
    package var soleState: String? { states.count == 1 ? states[0] : nil }
}

package enum AndroidBootCompletionState: Sendable, Equatable {
    case complete
    case incomplete
    case unknown
}

/// Pure parsers for the two fleet-level Android SDK commands and the per-device probes.
package struct AndroidEmulatorDiscoveryParser: Sendable {
    package init() {}

    package func parseAVDList(_ output: String) -> [String] {
        Array(
            Set(
                lines(in: output).compactMap { line in
                    let value = trimmed(line)
                    guard !value.isEmpty, !value.hasPrefix("INFO") else { return nil }
                    return value
                }
            )
        ).sorted()
    }

    package func parseADBDevices(_ output: String) throws -> [AndroidADBDeviceRecord] {
        let allLines = lines(in: output)
        guard allLines.contains(where: {
            trimmed($0).hasPrefix("List of devices attached")
        }) else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "ADB returned an unrecognized device list.",
                retryable: true,
                details: [.init(key: "source", value: "adb devices -l")]
            )
        }

        var statesBySerial: [String: Set<String>] = [:]
        for line in allLines {
            let columns = trimmed(line).split(whereSeparator: { $0.isWhitespace })
            guard let serialColumn = columns.first else { continue }
            let serial = String(serialColumn)
            guard serial.hasPrefix("emulator-") else { continue }

            let state = columns.count > 1 ? String(columns[1]) : "<missing>"
            statesBySerial[serial, default: []].insert(state)
        }

        return statesBySerial.keys.sorted().map { serial in
            AndroidADBDeviceRecord(
                serial: serial,
                states: statesBySerial[serial, default: []].sorted()
            )
        }
    }

    package func parseAVDName(_ output: String) -> String? {
        lines(in: output)
            .map(trimmed)
            .first(where: {
                !$0.isEmpty
                    && $0 != "OK"
                    && !$0.hasPrefix("KO:")
                    && !$0.hasPrefix("ERROR")
            })
    }

    package func bootCompletionState(_ output: String) -> AndroidBootCompletionState {
        guard let value = firstNonEmptyLine(in: output) else { return .unknown }
        return value == "1" ? .complete : .incomplete
    }

    package func parseBootIdentity(_ output: String) -> String? {
        guard let value = firstNonEmptyLine(in: output),
              value.utf8.count == 36,
              UUID(uuidString: value) != nil
        else {
            return nil
        }
        return value.lowercased()
    }

    private func firstNonEmptyLine(in output: String) -> String? {
        lines(in: output).map(trimmed).first(where: { !$0.isEmpty })
    }

    private func lines(in output: String) -> [Substring] {
        output.split(omittingEmptySubsequences: false, whereSeparator: \Character.isNewline)
    }

    private func trimmed<S: StringProtocol>(_ value: S) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Deterministic Android Emulator discovery over injected host tooling.
///
/// The two fleet-level commands are authoritative: either failing throws a typed error rather
/// than manufacturing an empty fleet. Per-device failures are isolated into safe descriptors so
/// one transitioning emulator cannot hide every other AVD.
package struct AndroidEmulatorDiscovery: Sendable {
    private static let commandTimeoutNanoseconds: UInt64 = 15_000_000_000

    private let tools: AndroidHostToolResolution
    private let executor: any AndroidCommandExecuting
    private let parser: AndroidEmulatorDiscoveryParser
    private let avdDirectory: URL
    private let emulatorProcessAlive: @Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool
    private let profileCatalog: AndroidDeviceProfileCatalog
    private let avdIsInstalled: @Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool

    package init(
        tools: AndroidHostToolResolution,
        executor: any AndroidCommandExecuting,
        parser: AndroidEmulatorDiscoveryParser = AndroidEmulatorDiscoveryParser(),
        avdDirectory: URL? = nil,
        emulatorProcessAlive: @escaping @Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool =
            AndroidAVDProcessLiveness.isRunning(avdName:in:),
        profileCatalog: AndroidDeviceProfileCatalog = .shared,
        avdIsInstalled: @escaping @Sendable (_ avdName: String, _ avdDirectory: URL) -> Bool =
            { AndroidAVDInstallation.isInstalled(avdName: $0, in: $1) }
    ) {
        self.tools = tools
        self.executor = executor
        self.parser = parser
        self.avdDirectory = avdDirectory ?? AndroidAVDDeviceFrameResolver.defaultAVDDirectory()
        self.emulatorProcessAlive = emulatorProcessAlive
        self.profileCatalog = profileCatalog
        self.avdIsInstalled = avdIsInstalled
    }

    package func discover(
        observedMonotonicNanoseconds: UInt64
    ) async throws -> [DeviceDescriptor] {
        let avdOutput = try await executeRequired(
            executable: tools.emulator.executablePath,
            arguments: ["-list-avds"],
            source: "emulator -list-avds"
        )
        let adbOutput = try await executeRequired(
            executable: tools.adb.executablePath,
            arguments: ["devices", "-l"],
            source: "adb devices -l"
        )

        // `emulator -list-avds` also lists an AVD whose `.avd` folder is gone (only its `.ini`
        // is left): it cannot boot, so it is not a device. A running instance is still real and
        // comes from adb, not from this list.
        let installedAVDs = parser.parseAVDList(avdOutput).filter { avdName in
            guard avdIsInstalled(avdName, avdDirectory) else {
                AndroidLog.device.debug(
                    "Orphan AVD dropped (no config.ini) avd=\(avdName, privacy: .private) avdDirectory=\(avdDirectory.path, privacy: .private)"
                )
                return false
            }
            return true
        }
        let adbDevices = try parser.parseADBDevices(adbOutput)
        var correlated: [CorrelatedObservation] = []
        var uncorrelated: [DeviceDescriptor] = []

        for adbDevice in adbDevices {
            let nameResult = await executeProbe(
                executable: tools.adb.executablePath,
                arguments: ["-s", adbDevice.serial, "emu", "avd", "name"],
                source: "adb emu avd name",
                serial: adbDevice.serial
            )
            guard case .success(let nameOutput) = nameResult,
                  let avdName = parser.parseAVDName(nameOutput)
            else {
                uncorrelated.append(
                    try unavailableDescriptor(
                        nativeIdentifier: adbDevice.serial,
                        name: adbDevice.serial,
                        diagnostic: probeDiagnostic(
                            code: "android_avd_name_unavailable",
                            message: "The Android Emulator instance could not be correlated to an AVD.",
                            source: "adb emu avd name",
                            serial: adbDevice.serial,
                            result: nameResult
                        ),
                        observedMonotonicNanoseconds: observedMonotonicNanoseconds
                    )
                )
                continue
            }

            if adbDevice.hasConflictingStates {
                correlated.append(
                    CorrelatedObservation(
                        avdName: avdName,
                        serial: adbDevice.serial,
                        descriptor: try unavailableDescriptor(
                            nativeIdentifier: avdName,
                            name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                            diagnostic: SafeDiagnostic(
                                code: "android_adb_state_conflict",
                                message: "ADB reported conflicting states for the same Android Emulator.",
                                fields: [
                                    .init(key: "serial", value: adbDevice.serial),
                                    .init(key: "states", value: adbDevice.states.joined(separator: ",")),
                                ]
                            ),
                            observedMonotonicNanoseconds: observedMonotonicNanoseconds
                        )
                    )
                )
                continue
            }

            guard adbDevice.soleState == "device" else {
                // `offline` while the emulator process runs is a boot or a reboot in progress (adb
                // sees the transport before adbd answers): transitioning, not unavailable.
                let booting = adbDevice.soleState == "offline" && emulatorProcessAlive(avdName, avdDirectory)
                correlated.append(
                    CorrelatedObservation(
                        avdName: avdName,
                        serial: adbDevice.serial,
                        descriptor: try (booting ? transitioningDescriptor : unavailableDescriptor)(
                            avdName,
                            avdName,
                            SafeDiagnostic(
                                code: "android_adb_device_unavailable",
                                message: "The Android Emulator is visible to ADB but unavailable.",
                                fields: [
                                    .init(key: "serial", value: adbDevice.serial),
                                    .init(key: "state", value: adbDevice.soleState ?? "unknown"),
                                ]
                            ),
                            observedMonotonicNanoseconds
                        )
                    )
                )
                continue
            }

            correlated.append(
                CorrelatedObservation(
                    avdName: avdName,
                    serial: adbDevice.serial,
                    descriptor: try await probeStartedDevice(
                        avdName: avdName,
                        serial: adbDevice.serial,
                        observedMonotonicNanoseconds: observedMonotonicNanoseconds
                    )
                )
            )
        }

        let merged = try mergeCorrelated(
            correlated,
            installedAVDs: installedAVDs,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
        let devices = (merged + uncorrelated).sorted(by: deterministicLessThan)
        guard devices.contains(where: { $0.hardwareModel != nil }) else { return devices }
        // The AVD's hardware profile named as the SDK (or the user's own profile) names it.
        let profileNames = await profileCatalog.names(
            sdkRoot: URL(fileURLWithPath: tools.sdkRootPath, isDirectory: true),
            userProfiles: avdDirectory.deletingLastPathComponent()
                .appendingPathComponent("devices.xml", isDirectory: false),
            executor: executor
        )
        return try devices.map { device in
            try device.withModelName(device.hardwareModel.flatMap { profileNames[$0] })
        }
    }

    private func probeStartedDevice(
        avdName: String,
        serial: String,
        observedMonotonicNanoseconds: UInt64
    ) async throws -> DeviceDescriptor {
        let readinessResult = await executeProbe(
            executable: tools.adb.executablePath,
            arguments: ["-s", serial, "shell", "getprop", "sys.boot_completed"],
            source: "adb shell getprop sys.boot_completed",
            serial: serial
        )
        guard case .success(let readinessOutput) = readinessResult else {
            return try descriptor(
                nativeIdentifier: avdName,
                name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                observedState: .transitioning,
                sessionReadiness: .failed,
                diagnostic: probeDiagnostic(
                    code: "android_boot_readiness_unavailable",
                    message: "Android boot readiness could not be observed.",
                    source: "adb shell getprop sys.boot_completed",
                    serial: serial,
                    result: readinessResult
                ),
                observedMonotonicNanoseconds: observedMonotonicNanoseconds
            )
        }
        var bootCompletion = parser.bootCompletionState(readinessOutput)
        if bootCompletion == .unknown {
            let legacyReadinessResult = await executeProbe(
                executable: tools.adb.executablePath,
                arguments: ["-s", serial, "shell", "getprop", "dev.bootcomplete"],
                source: "adb shell getprop dev.bootcomplete",
                serial: serial
            )
            guard case .success(let legacyReadinessOutput) = legacyReadinessResult else {
                return try descriptor(
                    nativeIdentifier: avdName,
                    name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                    observedState: .transitioning,
                    sessionReadiness: .failed,
                    diagnostic: probeDiagnostic(
                        code: "android_boot_readiness_unavailable",
                        message: "Android boot readiness could not be observed.",
                        source: "adb shell getprop dev.bootcomplete",
                        serial: serial,
                        result: legacyReadinessResult
                    ),
                    observedMonotonicNanoseconds: observedMonotonicNanoseconds
                )
            }
            bootCompletion = parser.bootCompletionState(legacyReadinessOutput)
        }
        guard bootCompletion == .complete else {
            return try descriptor(
                nativeIdentifier: avdName,
                name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                observedState: .transitioning,
                sessionReadiness: .probing,
                observedMonotonicNanoseconds: observedMonotonicNanoseconds
            )
        }

        let bootIdentityResult = await executeProbe(
            executable: tools.adb.executablePath,
            arguments: [
                "-s", serial, "shell", "cat", "/proc/sys/kernel/random/boot_id",
            ],
            source: "adb shell cat /proc/sys/kernel/random/boot_id",
            serial: serial
        )
        guard case .success(let bootIdentityOutput) = bootIdentityResult,
              let bootIdentity = parser.parseBootIdentity(bootIdentityOutput)
        else {
            return try descriptor(
                nativeIdentifier: avdName,
                name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                observedState: .started,
                sessionReadiness: .failed,
                diagnostic: probeDiagnostic(
                    code: "android_boot_identity_unavailable",
                    message: "The Android Emulator boot instance could not be identified.",
                    source: "adb shell cat /proc/sys/kernel/random/boot_id",
                    serial: serial,
                    result: bootIdentityResult
                ),
                observedMonotonicNanoseconds: observedMonotonicNanoseconds
            )
        }

        return try descriptor(
            nativeIdentifier: avdName,
            name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
            observedState: .started,
            bootIdentity: bootIdentity,
            sessionReadiness: .ready,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    private func mergeCorrelated(
        _ observations: [CorrelatedObservation],
        installedAVDs: [String],
        observedMonotonicNanoseconds: UInt64
    ) throws -> [DeviceDescriptor] {
        let grouped = Dictionary(grouping: observations, by: \CorrelatedObservation.avdName)
        var descriptors: [DeviceDescriptor] = []

        for avdName in grouped.keys.sorted() {
            let group = grouped[avdName, default: []].sorted { $0.serial < $1.serial }
            if group.count == 1, let only = group.first {
                descriptors.append(only.descriptor)
            } else {
                descriptors.append(
                    try unavailableDescriptor(
                        nativeIdentifier: avdName,
                        name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                        diagnostic: SafeDiagnostic(
                            code: "android_avd_identity_conflict",
                            message: "Multiple Android Emulator instances reported the same AVD identity.",
                            fields: [
                                .init(key: "avd", value: avdName),
                                .init(
                                    key: "serials",
                                    value: group.map(\.serial).joined(separator: ",")
                                ),
                            ]
                        ),
                        observedMonotonicNanoseconds: observedMonotonicNanoseconds
                    )
                )
            }
        }

        for avdName in installedAVDs where grouped[avdName] == nil {
            // Not in adb's list, but its emulator process lives: adb is between two transports (a
            // reboot sends an empty list before the new one) or has not seen a starting emulator
            // yet. Calling that `stopped` makes the catalog flicker through "stopped" on a reboot.
            let running = emulatorProcessAlive(avdName, avdDirectory)
            descriptors.append(
                try descriptor(
                    nativeIdentifier: avdName,
                    name: AndroidAVDInstallation.displayName(avdName: avdName, in: avdDirectory),
                    observedState: running ? .transitioning : .stopped,
                    sessionReadiness: running ? .probing : .notProbed,
                    observedMonotonicNanoseconds: observedMonotonicNanoseconds
                )
            )
        }
        return descriptors
    }

    private func transitioningDescriptor(
        nativeIdentifier: String,
        name: String,
        diagnostic: SafeDiagnostic,
        observedMonotonicNanoseconds: UInt64
    ) throws -> DeviceDescriptor {
        try descriptor(
            nativeIdentifier: nativeIdentifier,
            name: name,
            observedState: .transitioning,
            sessionReadiness: .probing,
            diagnostic: diagnostic,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    private func unavailableDescriptor(
        nativeIdentifier: String,
        name: String,
        diagnostic: SafeDiagnostic,
        observedMonotonicNanoseconds: UInt64
    ) throws -> DeviceDescriptor {
        try descriptor(
            nativeIdentifier: nativeIdentifier,
            name: name,
            observedState: .unavailable,
            sessionReadiness: .failed,
            diagnostic: diagnostic,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    private func descriptor(
        nativeIdentifier: String,
        name: String,
        observedState: DeviceObservedState,
        bootIdentity: String? = nil,
        sessionReadiness: SessionReadiness,
        diagnostic: SafeDiagnostic? = nil,
        observedMonotonicNanoseconds: UInt64
    ) throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(
                namespace: .androidEmulator,
                nativeIdentifier: nativeIdentifier
            ),
            platform: .android,
            environment: .emulator,
            name: name,
            runtime: AndroidAVDRuntime.label(forAVDName: nativeIdentifier, in: avdDirectory),
            hardwareModel: AndroidAVDRuntime.hardwareModel(forAVDName: nativeIdentifier, in: avdDirectory),
            observedState: observedState,
            bootIdentity: bootIdentity,
            sessionReadiness: sessionReadiness,
            diagnostic: diagnostic,
            observedMonotonicNanoseconds: observedMonotonicNanoseconds
        )
    }

    private func executeRequired(
        executable: String,
        arguments: [String],
        source: String
    ) async throws -> String {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: executable, arguments: arguments),
                timeoutNanoseconds: Self.commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                throw TrailError(
                    code: .hostTransportUnavailable,
                    message: "Android SDK discovery command failed.",
                    retryable: true,
                    details: [.init(key: "source", value: source)]
                )
            }
            return result.standardOutput
        } catch let error as TrailError {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android SDK discovery command failed.",
                retryable: true,
                details: [.init(key: "source", value: source)],
                causes: [error.code]
            )
        } catch {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "Android SDK discovery command failed.",
                retryable: true,
                details: [.init(key: "source", value: source)]
            )
        }
    }

    private func executeProbe(
        executable: String,
        arguments: [String],
        source: String,
        serial: String
    ) async -> ProbeResult {
        do {
            let result = try await executor.run(
                AndroidCommand(executable: executable, arguments: arguments),
                timeoutNanoseconds: Self.commandTimeoutNanoseconds
            )
            guard result.termination.succeeded else {
                return .failure(cause: .hostTransportUnavailable)
            }
            return .success(result.standardOutput)
        } catch let error as TrailError {
            return .failure(cause: error.code)
        } catch {
            return .failure(cause: .hostTransportUnavailable)
        }
    }

    private func probeDiagnostic(
        code: String,
        message: String,
        source: String,
        serial: String,
        result: ProbeResult
    ) -> SafeDiagnostic {
        var fields = [
            DiagnosticField(key: "serial", value: serial),
            DiagnosticField(key: "source", value: source),
        ]
        if case .failure(let cause) = result {
            fields.append(.init(key: "cause", value: cause.rawValue))
        } else {
            fields.append(.init(key: "cause", value: "invalid_output"))
        }
        return SafeDiagnostic(code: code, message: message, fields: fields)
    }

    private func deterministicLessThan(
        _ lhs: DeviceDescriptor,
        _ rhs: DeviceDescriptor
    ) -> Bool {
        if lhs.name != rhs.name {
            return lhs.name < rhs.name
        }
        return lhs.deviceID < rhs.deviceID
    }
}

private struct CorrelatedObservation: Sendable {
    let avdName: String
    let serial: String
    let descriptor: DeviceDescriptor
}

private enum ProbeResult: Sendable {
    case success(String)
    case failure(cause: TrailErrorCode)
}

/// The system an AVD runs, named like an iOS runtime so every surface shows its version: its
/// `config.ini` `target=android-<API>` read as "Android 16 (API 36)". An AVD whose config cannot
/// be read is just "Android".
package enum AndroidAVDRuntime {
    static let platformName = "Android"

    package static func label(forAVDName avdName: String, in avdDirectory: URL) -> String {
        guard let text = config(forAVDName: avdName, in: avdDirectory),
              let apiLevel = apiLevel(inConfig: text)
        else { return platformName }
        return label(apiLevel: apiLevel)
    }

    /// The AVD's hardware profile (`hw.device.name=pixel_9_pro_fold`); nil without one.
    package static func hardwareModel(forAVDName avdName: String, in avdDirectory: URL) -> String? {
        config(forAVDName: avdName, in: avdDirectory).flatMap(hardwareModel(inConfig:))
    }

    static func hardwareModel(inConfig text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "hw.device.name" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? nil : value
        }
        return nil
    }

    /// The AVD's `config.ini`; nil when it cannot be read (the label and model then stay generic).
    private static func config(forAVDName avdName: String, in avdDirectory: URL) -> String? {
        let config = AndroidAVDDeviceFrameResolver.avdFolder(named: avdName, in: avdDirectory)
            .appendingPathComponent("config.ini", isDirectory: false)
        guard let data = FileManager.default.contents(atPath: config.path) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    package static func label(apiLevel: Int) -> String {
        guard let version = androidVersion(apiLevel: apiLevel) else {
            return "\(platformName) (API \(apiLevel))"
        }
        return "\(platformName) \(version) (API \(apiLevel))"
    }

    /// `target=android-36`, else the system image directory (`system-images/android-36/...`).
    static func apiLevel(inConfig text: String) -> Int? {
        var target: String?
        var systemImage: String?
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("target=") { target = String(line.dropFirst("target=".count)) }
            if line.hasPrefix("image.sysdir.1=") { systemImage = String(line.dropFirst("image.sysdir.1=".count)) }
        }
        for candidate in [target, systemImage].compactMap({ $0 }) {
            if let match = candidate.firstMatch(of: #/android-(\d+)/#), let level = Int(match.1) {
                return level
            }
        }
        return nil
    }

    private static func androidVersion(apiLevel: Int) -> String? {
        switch apiLevel {
        case 36: "16"
        case 35: "15"
        case 34: "14"
        case 33: "13"
        case 32: "12L"
        case 31: "12"
        case 30: "11"
        case 29: "10"
        case 28: "9"
        case 27: "8.1"
        case 26: "8.0"
        case 25: "7.1"
        case 24: "7.0"
        case 23: "6.0"
        default: nil
        }
    }
}

/// Whether an AVD's emulator is running, from the lock the emulator holds in the AVD folder while
/// it runs (`hardware-qemu.ini.lock`, the qemu process id as text). No process is spawned: a lock
/// a crashed emulator left behind names a dead process (or a process that is not qemu).
package enum AndroidAVDProcessLiveness {
    package static func isRunning(avdName: String, in avdDirectory: URL) -> Bool {
        let lock = avdDirectory
            .appendingPathComponent("\(avdName).avd", isDirectory: true)
            .appendingPathComponent("hardware-qemu.ini.lock", isDirectory: false)
        guard let data = FileManager.default.contents(atPath: lock.path),
              let pid = processID(inLock: data)
        else { return false }
        return isQemu(pid)
    }

    /// The decimal process id at the start of the lock (it may end with a NUL or a newline).
    static func processID(inLock data: Data) -> pid_t? {
        let digits = data.prefix(while: { $0 >= 0x30 && $0 <= 0x39 })
        guard !digits.isEmpty, let text = String(data: digits, encoding: .ascii),
              let value = Int32(text), value > 0
        else { return nil }
        return value
    }

    private static func isQemu(_ pid: pid_t) -> Bool {
        #if canImport(Darwin)
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { return false }
            let path = String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
        #else
            guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else {
                return false
            }
        #endif
        return (path as NSString).lastPathComponent.hasPrefix("qemu-system")
    }
}

/// Whether an AVD listed by `emulator -list-avds` still has its folder: the `path=` of
/// `<avdDirectory>/<name>.ini` (or `<avdDirectory>/<name>.avd` without one) must hold a `config.ini`.
package enum AndroidAVDInstallation {
    package static func isInstalled(
        avdName: String,
        in avdDirectory: URL,
        fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) },
        readINI: (URL) -> String? = Self.readINI
    ) -> Bool {
        let folder = avdFolder(avdName: avdName, in: avdDirectory, readINI: readINI)
        return fileExists(folder.appendingPathComponent("config.ini", isDirectory: false).path)
    }

    /// The name a person gave the AVD (`avd.ini.displayname` in its `config.ini`, as Android Studio
    /// shows it); the AVD name when there is none.
    package static func displayName(
        avdName: String,
        in avdDirectory: URL,
        readINI: (URL) -> String? = Self.readINI
    ) -> String {
        let folder = avdFolder(avdName: avdName, in: avdDirectory, readINI: readINI)
        guard let contents = readINI(folder.appendingPathComponent("config.ini", isDirectory: false)) else {
            return avdName
        }
        for line in contents.split(whereSeparator: \Character.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "avd.ini.displayname" else {
                continue
            }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? avdName : value
        }
        return avdName
    }

    static func avdFolder(
        avdName: String,
        in avdDirectory: URL,
        readINI: (URL) -> String? = Self.readINI
    ) -> URL {
        let iniURL = avdDirectory.appendingPathComponent("\(avdName).ini", isDirectory: false)
        if let contents = readINI(iniURL) {
            for line in contents.split(whereSeparator: \Character.isNewline) {
                let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2,
                      parts[0].trimmingCharacters(in: .whitespaces) == "path"
                else { continue }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    return URL(fileURLWithPath: value, isDirectory: true)
                }
            }
        }
        return avdDirectory.appendingPathComponent("\(avdName).avd", isDirectory: true)
    }

    private static func readINI(_ url: URL) -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch {
            AndroidLog.device.debug(
                "AVD ini unreadable, using the default folder \(error: error)"
            )
            return nil
        }
    }
}
