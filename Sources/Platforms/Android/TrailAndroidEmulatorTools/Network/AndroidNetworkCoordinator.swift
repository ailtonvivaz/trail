import Foundation
import TrailAndroidEmulator
import TrailAndroidShared
import TrailRuntime
import TrailTools

struct AndroidNetworkOwnerIdentity: Sendable, Hashable {
    let sessionID: String
    let generation: UInt64
}

/// Owns the process-global Android proxy and CA mounts for all Tool Sessions.
///
/// Android exposes these settings at device scope, not process scope. The actor therefore keeps
/// one explicit owner per AVD and fences stale Session generations before touching native state.
/// Actor isolation alone is insufficient because subprocess awaits are reentrant; the per-device
/// transaction gate keeps configure/clear/probe linearizable without blocking unrelated AVDs.
actor AndroidNetworkCoordinator {
    typealias CertificateFileNameResolver = @Sendable (String) async throws -> String
    typealias InstanceConfirmation = @Sendable () async throws -> Void

    private static let caStagingDirectory = "/data/local/tmp/trail-cacerts"
    private static let caSecurityContext = "u:object_r:system_security_cacerts_file:s0"
    private static let logger = TrailLogger(.android, "network")

    private struct ActiveNetworkState: Sendable {
        let owner: AndroidNetworkOwnerIdentity
        let serial: String
        let bootIdentity: String
        let proxy: String
        let trafficID: String
        let applicationID: String
        let caTarget: String?
    }

    private struct ProxySnapshot: Sendable {
        let value: String?
    }

    private struct CAMutation: Sendable {
        let targetDirectory: String
        let target: String
        let mountedNamespacePIDs: [String]
        let installedNewStore: Bool
    }

    private struct TransactionWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    private let adbPath: String
    private let commandExecutor: any AndroidCommandExecuting
    private let timeoutNanoseconds: UInt64
    private let certificateFileNameResolver: CertificateFileNameResolver

    private var activeByDevice: [DeviceID: ActiveNetworkState] = [:]
    private var releasedByDevice: [DeviceID: AndroidNetworkOwnerIdentity] = [:]
    private var transactions: [DeviceID: UUID] = [:]
    private var transactionWaiters: [DeviceID: [TransactionWaiter]] = [:]

    init(
        adbPath: String,
        commandExecutor: any AndroidCommandExecuting,
        timeoutNanoseconds: UInt64,
        certificateFileNameResolver: CertificateFileNameResolver? = nil,
    ) {
        let effectiveTimeout = max(1, timeoutNanoseconds)
        self.adbPath = adbPath
        self.commandExecutor = commandExecutor
        self.timeoutNanoseconds = effectiveTimeout
        if let certificateFileNameResolver {
            self.certificateFileNameResolver = certificateFileNameResolver
        } else {
            self.certificateFileNameResolver = { certificatePath in
                try await Self.defaultCertificateFileName(
                    certificatePath,
                    executor: commandExecutor,
                    timeoutNanoseconds: effectiveTimeout,
                )
            }
        }
    }

    func configure(
        instance: AndroidEmulatorRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        request: NetworkProxyConfiguration,
        confirmInstance: InstanceConfirmation = {},
    ) async throws -> NetworkProxyConfigurationPayload {
        let transactionID = try await beginTransaction(instance.deviceID)
        defer { endTransaction(instance.deviceID, transactionID: transactionID) }

        try validateClaim(owner, deviceID: instance.deviceID)
        let apiLevel = try await readAPILevel(instance)
        let mechanism = interceptionMechanism(apiLevel: apiLevel)
        let requiresRelaunchByDefault = apiLevel >= 24
        let proxy = "\(request.host):\(request.port)"

        if request.caCertificatePath != nil {
            let imageFlavor = try await readImageFlavorBestEffort(instance)
            try requireSupportedImage(imageFlavor, instance: instance)
        }

        let previousProxy = try await readProxySnapshot(instance)

        var caMutation: CAMutation?
        var mountedAppNamespaces: [String] = []
        do {
            if let certificatePath = request.caCertificatePath {
                caMutation = try await ensureCertificateAuthority(
                    certificatePath: certificatePath,
                    apiLevel: apiLevel,
                    instance: instance,
                )
            }

            try await putProxy(proxy, instance: instance)

            var targetProcessVerified = false
            if let caMutation {
                let appPIDs = try await applicationPIDs(
                    request.applicationID,
                    instance: instance,
                )
                if !appPIDs.isEmpty {
                    if try await !caIsVisible(
                        target: caMutation.target,
                        namespacePIDs: appPIDs,
                        instance: instance,
                    ) {
                        mountedAppNamespaces = try await mountCAInNamespaces(
                            targetDirectory: caMutation.targetDirectory,
                            namespacePIDs: appPIDs,
                            instance: instance,
                        )
                    }
                    targetProcessVerified = try await caIsVisible(
                        target: caMutation.target,
                        namespacePIDs: appPIDs,
                        instance: instance,
                    )
                }
            }

            try await requireBootFence(instance, operation: "network.configure")
            try Task.checkCancellation()
            try await confirmInstance()
            try Task.checkCancellation()

            activeByDevice[instance.deviceID] = ActiveNetworkState(
                owner: owner,
                serial: instance.serial,
                bootIdentity: instance.bootIdentity,
                proxy: proxy,
                trafficID: request.trafficID,
                applicationID: request.applicationID,
                caTarget: caMutation?.target,
            )
            releasedByDevice.removeValue(forKey: instance.deviceID)
            return NetworkProxyConfigurationPayload(
                proxy: proxy,
                mechanism: mechanism,
                caInstalled: request.caCertificatePath != nil,
                requiresRelaunch: requiresRelaunchByDefault && !targetProcessVerified,
            )
        } catch {
            await rollbackConfiguration(
                previousProxy: previousProxy,
                caMutation: caMutation,
                additionalNamespacePIDs: mountedAppNamespaces,
                instance: instance,
            )
            throw error
        }
    }

    func clear(
        instance: AndroidEmulatorRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        confirmInstance: InstanceConfirmation = {},
    ) async throws {
        let transactionID = try await beginTransaction(instance.deviceID)
        defer { endTransaction(instance.deviceID, transactionID: transactionID) }

        guard let active = activeByDevice[instance.deviceID] else {
            if releasedByDevice[instance.deviceID] == owner {
                try Task.checkCancellation()
                try await confirmInstance()
                try Task.checkCancellation()
                return
            }
            // No capture is recorded for this device (the daemon restarted, or another generation
            // released it). The proxy setting a capture wrote lives in the guest's user data and
            // outlives both, so the app keeps sending everything to a port nobody serves. An
            // explicit clear removes it.
            try await clearLeakedProxy(instance: instance, owner: owner, confirmInstance: confirmInstance)
            return
        }
        if active.bootIdentity != instance.bootIdentity || active.serial != instance.serial {
            // The recorded capture belongs to an emulator boot that is gone, so its owner can never
            // match again; the proxy it wrote is still set in the guest.
            activeByDevice.removeValue(forKey: instance.deviceID)
            try await clearLeakedProxy(instance: instance, owner: owner, confirmInstance: confirmInstance)
            return
        }
        try requireOwner(owner, active: active, deviceID: instance.deviceID)

        let previousProxy = try await readProxySnapshot(instance)
        do {
            try await clearProxySetting(instance)
            try await requireBootFence(instance, operation: "network.clear")
            try Task.checkCancellation()
            try await confirmInstance()
            try Task.checkCancellation()
            activeByDevice.removeValue(forKey: instance.deviceID)
            releasedByDevice[instance.deviceID] = owner
        } catch {
            await restoreProxyIfSameBootUncancelled(
                previousProxy,
                operation: "network.clear-rollback",
                instance: instance,
            )
            throw error
        }
    }

    private func clearLeakedProxy(
        instance: AndroidEmulatorRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        confirmInstance: InstanceConfirmation,
    ) async throws {
        try await clearProxySetting(instance)
        try await requireBootFence(instance, operation: "network.clear")
        try Task.checkCancellation()
        try await confirmInstance()
        try Task.checkCancellation()
        releasedByDevice[instance.deviceID] = owner
    }

    func probe(
        instance: AndroidEmulatorRunningInstance,
        owner: AndroidNetworkOwnerIdentity,
        request: NetworkProxyProbeRequest,
        confirmInstance: InstanceConfirmation = {},
    ) async throws -> NetworkProxyProbePayload {
        let transactionID = try await beginTransaction(instance.deviceID)
        defer { endTransaction(instance.deviceID, transactionID: transactionID) }

        guard let active = activeByDevice[instance.deviceID] else {
            throw missingOwnerError(deviceID: instance.deviceID)
        }
        try requireOwner(owner, active: active, deviceID: instance.deviceID)

        let payload: NetworkProxyProbePayload = if active.trafficID != request.trafficID
            || active.applicationID != request.applicationID
        {
            NetworkProxyProbePayload(
                verified: false,
                reason: "network-traffic-mismatch",
            )
        } else if active.serial != instance.serial {
            NetworkProxyProbePayload(
                verified: false,
                reason: "device-instance-changed",
            )
        } else if active.bootIdentity != instance.bootIdentity {
            NetworkProxyProbePayload(
                verified: false,
                reason: "device-boot-changed",
            )
        } else {
            try await probeNativeState(
                active: active,
                request: request,
                instance: instance,
            )
        }

        try Task.checkCancellation()
        try await confirmInstance()
        try Task.checkCancellation()
        return payload
    }

    private func probeNativeState(
        active: ActiveNetworkState,
        request: NetworkProxyProbeRequest,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> NetworkProxyProbePayload {
        do {
            let observedProxy = try await readProxySnapshot(instance).value
            guard observedProxy == active.proxy else {
                return NetworkProxyProbePayload(
                    verified: false,
                    reason: "android-global-proxy-mismatch",
                )
            }

            let appPIDs = try await applicationPIDs(active.applicationID, instance: instance)
            if let caTarget = active.caTarget {
                let visible: Bool = if appPIDs.isEmpty {
                    try await caIsVisibleInZygotes(
                        target: caTarget,
                        instance: instance,
                    )
                } else {
                    try await caIsVisible(
                        target: caTarget,
                        namespacePIDs: appPIDs,
                        instance: instance,
                    )
                }
                guard visible else {
                    return NetworkProxyProbePayload(
                        verified: false,
                        reason: "android-certificate-authority-unavailable",
                    )
                }
            }

            try await requireBootFence(instance, operation: "network.probe")
            try Task.checkCancellation()
            return NetworkProxyProbePayload(
                verified: true,
                trafficID: request.trafficID,
                processID: appPIDs.first.flatMap(Int.init),
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError where error.code == .deviceChanged {
            return NetworkProxyProbePayload(verified: false, reason: "device-boot-changed")
        } catch let error as TrailError {
            throw error
        } catch {
            Self.logger.debug(
                "Android Network probe failed before native state could be proven",
                [
                    "device": .public(instance.deviceID),
                    "error.type": .type(of: error),
                ]
            )
            throw transportError(operation: "network.probe", instance: instance)
        }
    }
}

private extension AndroidNetworkCoordinator {
    func validateClaim(
        _ owner: AndroidNetworkOwnerIdentity,
        deviceID: DeviceID,
    ) throws {
        guard let active = activeByDevice[deviceID], active.owner != owner else { return }
        if owner.generation < active.owner.generation {
            throw staleOwnerError(active: active, deviceID: deviceID)
        }
        guard owner.generation > active.owner.generation else {
            throw TrailError(
                code: .claimConflict,
                message: "Android Network is already owned by another Session.",
                details: ownerDetails(active: active, deviceID: deviceID),
            )
        }
    }

    private func requireOwner(
        _ owner: AndroidNetworkOwnerIdentity,
        active: ActiveNetworkState,
        deviceID: DeviceID,
    ) throws {
        guard active.owner == owner else {
            throw staleOwnerError(active: active, deviceID: deviceID)
        }
    }

    func missingOwnerError(deviceID: DeviceID) -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "Android Network has no owner in this provider generation.",
            details: [
                .init(key: "deviceId", value: deviceID.rawValue),
                .init(key: "capability", value: ToolCapabilityID.network.rawValue),
            ],
        )
    }

    private func staleOwnerError(
        active: ActiveNetworkState,
        deviceID: DeviceID,
    ) -> TrailError {
        TrailError(
            code: .sessionStale,
            message: "Android Network belongs to another Session generation.",
            details: ownerDetails(active: active, deviceID: deviceID),
        )
    }

    private func ownerDetails(
        active: ActiveNetworkState,
        deviceID: DeviceID,
    ) -> [TrailErrorDetail] {
        [
            .init(key: "deviceId", value: deviceID.rawValue),
            .init(key: "capability", value: ToolCapabilityID.network.rawValue),
            .init(key: "sessionId", value: active.owner.sessionID),
            .init(key: "generation", value: String(active.owner.generation)),
        ]
    }

    func readAPILevel(_ instance: AndroidEmulatorRunningInstance) async throws -> Int {
        let result = try await requireSuccess(
            adbCommand(
                instance,
                ["shell", "getprop", "ro.build.version.sdk"],
            ),
            operation: "network.api-level",
            instance: instance,
        )
        guard let value = Int(result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)),
              value > 0
        else {
            throw TrailError(
                code: .deviceNotReady,
                message: "The Android API level could not be determined.",
                retryable: true,
                details: [.init(key: "deviceId", value: instance.deviceID.rawValue)],
            )
        }
        return value
    }

    func readImageFlavorBestEffort(
        _ instance: AndroidEmulatorRunningInstance,
    ) async throws -> String {
        var values: [String] = []
        for property in ["ro.build.flavor", "ro.product.name", "ro.product.system.name"] {
            do {
                let result = try await requireSuccess(
                    adbCommand(instance, ["shell", "getprop", property]),
                    operation: "network.image-flavor",
                    instance: instance,
                )
                let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { values.append(value) }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                Self.logger.debug(
                    "Android image flavor probe failed; continuing with the proven ADB-root check",
                    [
                        "device": .public(instance.deviceID),
                        "property": .private(property),
                        "error.type": .type(of: error),
                    ]
                )
            }
        }
        return values.joined(separator: " ")
    }

    func requireSupportedImage(
        _ imageFlavor: String,
        instance: AndroidEmulatorRunningInstance,
    ) throws {
        guard !imageFlavor.localizedCaseInsensitiveContains("play") else {
            throw TrailError(
                code: .capabilityUnavailable,
                message:
                "Android Network interception requires a google_apis/userdebug image; Google Play images block ADB root.",
                details: [
                    .init(key: "deviceId", value: instance.deviceID.rawValue),
                    .init(key: "imageFlavor", value: imageFlavor),
                ],
            )
        }
    }

    func interceptionMechanism(apiLevel: Int) -> String {
        if apiLevel < 24 { return "android-user-ca" }
        if apiLevel <= 33 { return "android-system-ca" }
        return "android-apex-nsenter"
    }

    func caDirectory(apiLevel: Int) -> String {
        apiLevel >= 34
            ? "/apex/com.android.conscrypt/cacerts"
            : "/system/etc/security/cacerts"
    }

    func certificateFileName(_ certificatePath: String) async throws -> String {
        do {
            return try await certificateFileNameResolver(certificatePath)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch {
            Self.logger.debug(
                "Android CA subject hash could not be computed",
                ["error.type": .type(of: error)]
            )
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android certificate filename could not be computed.",
                retryable: true,
                details: [.init(key: "source", value: "openssl subject_hash_old")],
            )
        }
    }

    static func defaultCertificateFileName(
        _ certificatePath: String,
        executor: any AndroidCommandExecuting,
        timeoutNanoseconds: UInt64,
    ) async throws -> String {
        let result = try await executor.run(
            AndroidCommand(
                executable: "openssl",
                arguments: [
                    "x509", "-inform", "PEM", "-subject_hash_old", "-in",
                    certificatePath, "-noout",
                ],
                outputLimitBytes: 64 * 1024,
            ),
            timeoutNanoseconds: timeoutNanoseconds,
        )
        guard result.termination.succeeded,
              let hash = result.standardOutput
              .split(whereSeparator: \.isNewline)
              .first
              .map(String.init)?
              .trimmingCharacters(in: .whitespacesAndNewlines),
              !hash.isEmpty,
              hash.utf8.allSatisfy({ byte in
                  (0x30 ... 0x39).contains(byte)
                      || (0x41 ... 0x46).contains(byte)
                      || (0x61 ... 0x66).contains(byte)
              })
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "OpenSSL returned an invalid Android CA subject hash.",
                retryable: true,
                details: [.init(key: "source", value: "openssl subject_hash_old")],
            )
        }
        return "\(hash).0"
    }
}

private extension AndroidNetworkCoordinator {
    private func ensureCertificateAuthority(
        certificatePath: String,
        apiLevel: Int,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> CAMutation {
        try await ensureADBRoot(instance)
        let fileName = try await certificateFileName(certificatePath)
        let targetDirectory = caDirectory(apiLevel: apiLevel)
        let target = "\(targetDirectory)/\(fileName)"
        if try await caIsVisibleInZygotes(target: target, instance: instance) {
            return CAMutation(
                targetDirectory: targetDirectory,
                target: target,
                mountedNamespacePIDs: [],
                installedNewStore: false,
            )
        }

        let zygotePIDs = try await zygotePIDs(instance)
        guard !zygotePIDs.isEmpty else {
            throw TrailError(
                code: .deviceNotReady,
                message: "Android Network CA provisioning requires a live zygote mount namespace.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: instance.deviceID.rawValue),
                    .init(key: "operation", value: "network.zygote-pids"),
                ],
            )
        }
        var mountedGlobally = false
        var mountedNamespaces: [String] = []
        do {
            try await runShellScript(
                "rm -rf '\(Self.caStagingDirectory)' && mkdir -p '\(Self.caStagingDirectory)' && cp '\(targetDirectory)'/* '\(Self.caStagingDirectory)'/ 2>/dev/null || true",
                operation: "network.ca-stage",
                instance: instance,
            )
            _ = try await requireSuccess(
                adbCommand(
                    instance,
                    ["push", certificatePath, "\(Self.caStagingDirectory)/\(fileName)"],
                ),
                operation: "network.ca-push",
                instance: instance,
            )
            try await runShellScript(
                "chmod 644 '\(Self.caStagingDirectory)'/* && chown root:root '\(Self.caStagingDirectory)'/* 2>/dev/null || true",
                operation: "network.ca-permissions",
                instance: instance,
            )
            try await runShellScript(
                "chcon -R '\(Self.caSecurityContext)' '\(Self.caStagingDirectory)' 2>/dev/null || true",
                operation: "network.ca-selinux",
                instance: instance,
            )
            try await runShellScript(
                "mount -o bind '\(Self.caStagingDirectory)' '\(targetDirectory)'",
                operation: "network.ca-mount-global",
                instance: instance,
            )
            mountedGlobally = true

            for pid in zygotePIDs {
                try await runShellScript(
                    "nsenter --mount=/proc/\(pid)/ns/mnt -- mount -o bind '\(Self.caStagingDirectory)' '\(targetDirectory)'",
                    operation: "network.ca-mount-zygote",
                    instance: instance,
                )
                mountedNamespaces.append(pid)
            }

            guard try await pathExists(target, instance: instance) else {
                throw TrailError(
                    code: .capabilityUnavailable,
                    message: "The Trail CA did not become visible in the Android system store.",
                    details: [
                        .init(key: "deviceId", value: instance.deviceID.rawValue),
                        .init(key: "apiLevel", value: String(apiLevel)),
                    ],
                )
            }
            return CAMutation(
                targetDirectory: targetDirectory,
                target: target,
                mountedNamespacePIDs: mountedNamespaces,
                installedNewStore: true,
            )
        } catch {
            await rollbackCAMountsIfSameBootUncancelled(
                targetDirectory: targetDirectory,
                namespacePIDs: mountedNamespaces,
                unmountGlobal: mountedGlobally,
                removeStaging: true,
                operation: "network.ca-provision-rollback",
                instance: instance,
            )
            throw error
        }
    }

    func ensureADBRoot(_ instance: AndroidEmulatorRunningInstance) async throws {
        let rootResult: AndroidCommandResult
        do {
            rootResult = try await commandExecutor.run(
                adbCommand(instance, ["root"]),
                timeoutNanoseconds: timeoutNanoseconds,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug(
                "ADB root command could not be executed for Android Network",
                [
                    "device": .public(instance.deviceID),
                    "error.type": .type(of: error),
                ]
            )
            throw transportError(operation: "network.adb-root", instance: instance)
        }
        guard rootResult.termination.succeeded else {
            Self.logger.debug(
                "ADB root is unavailable for Android Network",
                ["device": .public(instance.deviceID)]
            )
            throw rootUnavailableError(instance)
        }

        _ = try await requireSuccess(
            adbCommand(instance, ["wait-for-device"]),
            operation: "network.adb-root-wait",
            instance: instance,
        )
        let identity = try await requireSuccess(
            adbCommand(instance, ["shell", "id"]),
            operation: "network.adb-root-identity",
            instance: instance,
        )
        guard identity.standardOutput.contains("uid=0(root)") else {
            throw rootUnavailableError(instance)
        }
        try await requireBootFence(instance, operation: "network.adb-root")
    }

    func rootUnavailableError(_ instance: AndroidEmulatorRunningInstance) -> TrailError {
        TrailError(
            code: .capabilityUnavailable,
            message:
            "Android Network CA provisioning requires effective ADB root; use a google_apis/userdebug AVD instead of a Google Play/user image.",
            details: [
                .init(key: "deviceId", value: instance.deviceID.rawValue),
                .init(key: "requiredImage", value: "google_apis/userdebug"),
            ],
        )
    }

    func zygotePIDs(_ instance: AndroidEmulatorRunningInstance) async throws -> [String] {
        let result = try await runShellScriptResult(
            "pidof zygote zygote64 2>/dev/null || true",
            operation: "network.zygote-pids",
            instance: instance,
        )
        return try parsePIDs(
            result.standardOutput,
            operation: "network.zygote-pids",
            instance: instance,
        )
    }

    func applicationPIDs(
        _ applicationID: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> [String] {
        let result = try await runShellScriptResult(
            "pidof \(AndroidShell.quote(applicationID)) 2>/dev/null || true",
            operation: "network.application-pids",
            instance: instance,
        )
        return try parsePIDs(
            result.standardOutput,
            operation: "network.application-pids",
            instance: instance,
        )
    }

    func parsePIDs(
        _ output: String,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) throws -> [String] {
        let values = output.split(whereSeparator: \.isWhitespace).map(String.init)
        guard
            values.allSatisfy({ value in
                !value.isEmpty && value.utf8.allSatisfy { (0x30 ... 0x39).contains($0) }
                    && Int(value).map { $0 > 0 } == true
            })
        else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "ADB returned invalid Android process identifiers.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: instance.deviceID.rawValue),
                    .init(key: "operation", value: operation),
                ],
            )
        }
        return values
    }

    func pathExists(
        _ path: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> Bool {
        let result = try await runAllowingNativeFailure(
            shellCommand(instance, script: "[ -e \(AndroidShell.quote(path)) ]"),
            operation: "network.ca-path-exists",
            instance: instance,
        )
        return result.termination.succeeded
    }

    func caIsVisibleInZygotes(
        target: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> Bool {
        guard try await pathExists(target, instance: instance) else { return false }
        let pids = try await zygotePIDs(instance)
        guard !pids.isEmpty else { return false }
        return try await caIsVisible(
            target: target,
            namespacePIDs: pids,
            instance: instance,
        )
    }

    func caIsVisible(
        target: String,
        namespacePIDs: [String],
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> Bool {
        for pid in namespacePIDs {
            let result = try await runAllowingNativeFailure(
                shellCommand(
                    instance,
                    script: "nsenter --mount=/proc/\(pid)/ns/mnt -- ls \(AndroidShell.quote(target))",
                ),
                operation: "network.ca-namespace-probe",
                instance: instance,
            )
            if !result.termination.succeeded { return false }
        }
        return true
    }

    func mountCAInNamespaces(
        targetDirectory: String,
        namespacePIDs: [String],
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> [String] {
        var mounted: [String] = []
        do {
            for pid in namespacePIDs {
                try await runShellScript(
                    "nsenter --mount=/proc/\(pid)/ns/mnt -- mount -o bind '\(Self.caStagingDirectory)' '\(targetDirectory)'",
                    operation: "network.ca-mount-application",
                    instance: instance,
                )
                mounted.append(pid)
            }
            return mounted
        } catch {
            await rollbackCAMountsIfSameBootUncancelled(
                targetDirectory: targetDirectory,
                namespacePIDs: mounted,
                unmountGlobal: false,
                removeStaging: false,
                operation: "network.ca-application-rollback",
                instance: instance,
            )
            throw error
        }
    }

    private func rollbackConfiguration(
        previousProxy: ProxySnapshot,
        caMutation: CAMutation?,
        additionalNamespacePIDs: [String],
        instance: AndroidEmulatorRunningInstance,
    ) async {
        await restoreProxyIfSameBootUncancelled(
            previousProxy,
            operation: "network.configure-proxy-rollback",
            instance: instance,
        )
        guard let caMutation else { return }
        let namespacePIDs = Array(
            Set(caMutation.mountedNamespacePIDs + additionalNamespacePIDs),
        ).sorted()
        if caMutation.installedNewStore {
            await rollbackCAMountsIfSameBootUncancelled(
                targetDirectory: caMutation.targetDirectory,
                namespacePIDs: namespacePIDs,
                unmountGlobal: true,
                removeStaging: true,
                operation: "network.configure-ca-rollback",
                instance: instance,
            )
        } else if !additionalNamespacePIDs.isEmpty {
            await rollbackCAMountsIfSameBootUncancelled(
                targetDirectory: caMutation.targetDirectory,
                namespacePIDs: additionalNamespacePIDs,
                unmountGlobal: false,
                removeStaging: false,
                operation: "network.configure-app-ca-rollback",
                instance: instance,
            )
        }
    }

    private func rollbackCAMountsIfSameBootUncancelled(
        targetDirectory: String,
        namespacePIDs: [String],
        unmountGlobal: Bool,
        removeStaging: Bool,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async {
        await Task {
            guard await rollbackBootMatches(instance, operation: operation) else { return }
            await rollbackCAMounts(
                targetDirectory: targetDirectory,
                namespacePIDs: namespacePIDs,
                unmountGlobal: unmountGlobal,
                removeStaging: removeStaging,
                instance: instance,
            )
        }.value
    }

    func rollbackCAMounts(
        targetDirectory: String,
        namespacePIDs: [String],
        unmountGlobal: Bool,
        removeStaging: Bool,
        instance: AndroidEmulatorRunningInstance,
    ) async {
        for pid in namespacePIDs {
            await runBestEffortShellScript(
                "nsenter --mount=/proc/\(pid)/ns/mnt -- umount '\(targetDirectory)' 2>/dev/null || true",
                operation: "network.rollback-ca-namespace",
                instance: instance,
            )
        }
        if unmountGlobal {
            await runBestEffortShellScript(
                "umount '\(targetDirectory)' 2>/dev/null || true",
                operation: "network.rollback-ca-global",
                instance: instance,
            )
        }
        if removeStaging {
            await runBestEffortShellScript(
                "rm -rf '\(Self.caStagingDirectory)'",
                operation: "network.rollback-ca-staging",
                instance: instance,
            )
        }
    }
}

private extension AndroidNetworkCoordinator {
    private func readProxySnapshot(
        _ instance: AndroidEmulatorRunningInstance,
    ) async throws -> ProxySnapshot {
        let result = try await requireSuccess(
            adbCommand(instance, ["shell", "settings", "get", "global", "http_proxy"]),
            operation: "network.proxy-read",
            instance: instance,
        )
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProxySnapshot(value: value.isEmpty || value == "null" ? nil : value)
    }

    func putProxy(
        _ proxy: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws {
        _ = try await requireSuccess(
            adbCommand(
                instance,
                ["shell", "settings", "put", "global", "http_proxy", AndroidShell.quoteUnlessPlain(proxy)],
            ),
            operation: "network.proxy-configure",
            instance: instance,
        )
    }

    func clearProxySetting(_ instance: AndroidEmulatorRunningInstance) async throws {
        var deleteSucceeded = false
        var resetSucceeded = false
        do {
            let result = try await commandExecutor.run(
                adbCommand(
                    instance,
                    ["shell", "settings", "delete", "global", "http_proxy"],
                ),
                timeoutNanoseconds: timeoutNanoseconds,
            )
            deleteSucceeded = result.termination.succeeded
            if !deleteSucceeded {
                Self.logger.debug(
                    "Android global proxy delete returned a native failure",
                    ["device": .public(instance.deviceID)]
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug(
                "Android global proxy delete could not be executed",
                [
                    "device": .public(instance.deviceID),
                    "error.type": .type(of: error),
                ]
            )
        }

        do {
            let result = try await commandExecutor.run(
                adbCommand(
                    instance,
                    ["shell", "settings", "put", "global", "http_proxy", ":0"],
                ),
                timeoutNanoseconds: timeoutNanoseconds,
            )
            resetSucceeded = result.termination.succeeded
            if !resetSucceeded {
                Self.logger.debug(
                    "Android global proxy reset returned a native failure",
                    ["device": .public(instance.deviceID)]
                )
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            Self.logger.debug(
                "Android global proxy reset could not be executed",
                [
                    "device": .public(instance.deviceID),
                    "error.type": .type(of: error),
                ]
            )
        }

        let observed = try await readProxySnapshot(instance).value
        guard observed == nil || observed == ":0" else {
            throw TrailError(
                code: .hostTransportUnavailable,
                message: "The Android global HTTP proxy could not be cleared.",
                retryable: true,
                details: [.init(key: "deviceId", value: instance.deviceID.rawValue)],
            )
        }
    }

    private func restoreProxyIfSameBootUncancelled(
        _ snapshot: ProxySnapshot,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async {
        await Task {
            guard await rollbackBootMatches(instance, operation: operation) else { return }
            await restoreProxyBestEffort(snapshot, instance: instance)
        }.value
    }

    private func restoreProxyBestEffort(
        _ snapshot: ProxySnapshot,
        instance: AndroidEmulatorRunningInstance,
    ) async {
        do {
            if let value = snapshot.value {
                try await putProxy(value, instance: instance)
            } else {
                _ = try await requireSuccess(
                    adbCommand(
                        instance,
                        ["shell", "settings", "delete", "global", "http_proxy"],
                    ),
                    operation: "network.rollback-proxy",
                    instance: instance,
                )
            }
        } catch {
            Self.logger.debug(
                "Android global proxy rollback failed",
                [
                    "device": .public(instance.deviceID),
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    private func rollbackBootMatches(
        _ instance: AndroidEmulatorRunningInstance,
        operation: String,
    ) async -> Bool {
        do {
            try await requireBootFence(instance, operation: operation)
            return true
        } catch {
            Self.logger.debug(
                "Skipped Android Network rollback because the original Emulator boot could not be confirmed",
                [
                    "device": .public(instance.deviceID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                ]
            )
            return false
        }
    }

    func requireBootFence(
        _ instance: AndroidEmulatorRunningInstance,
        operation: String,
    ) async throws {
        let result = try await requireSuccess(
            adbCommand(
                instance,
                ["shell", "cat", "/proc/sys/kernel/random/boot_id"],
            ),
            operation: operation,
            instance: instance,
        )
        let observed = result.standardOutput
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !observed.isEmpty, observed == instance.bootIdentity.lowercased() else {
            throw TrailError(
                code: .deviceChanged,
                message: "The Android Emulator boot identity changed during Network work.",
                retryable: true,
                details: [
                    .init(key: "deviceId", value: instance.deviceID.rawValue),
                    .init(key: "operation", value: operation),
                    .init(key: "expectedBootIdentity", value: instance.bootIdentity.lowercased()),
                    .init(key: "actualBootIdentity", value: observed),
                ],
            )
        }
    }

    func adbCommand(
        _ instance: AndroidEmulatorRunningInstance,
        _ arguments: [String],
    ) -> AndroidCommand {
        AndroidCommand(
            executable: adbPath,
            arguments: ["-s", instance.serial] + arguments,
            outputLimitBytes: 1 * 1024 * 1024,
        )
    }

    func shellCommand(
        _ instance: AndroidEmulatorRunningInstance,
        script: String,
    ) -> AndroidCommand {
        adbCommand(instance, ["shell", "sh", "-c", AndroidShell.quote(script)])
    }

    func runShellScript(
        _ script: String,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws {
        _ = try await runShellScriptResult(
            script,
            operation: operation,
            instance: instance,
        )
    }

    func runShellScriptResult(
        _ script: String,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> AndroidCommandResult {
        try await requireSuccess(
            shellCommand(instance, script: script),
            operation: operation,
            instance: instance,
        )
    }

    func runBestEffortShellScript(
        _ script: String,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async {
        do {
            _ = try await requireSuccess(
                shellCommand(instance, script: script),
                operation: operation,
                instance: instance,
            )
        } catch {
            Self.logger.debug(
                "Best-effort Android Network cleanup failed",
                [
                    "device": .public(instance.deviceID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                ]
            )
        }
    }

    func requireSuccess(
        _ command: AndroidCommand,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> AndroidCommandResult {
        let result = try await runAllowingNativeFailure(
            command,
            operation: operation,
            instance: instance,
        )
        guard result.termination.succeeded else {
            Self.logger.debug(
                "Android Network command returned a native failure",
                [
                    "device": .public(instance.deviceID),
                    "operation": .private(operation),
                    "termination": .private(result.termination),
                ]
            )
            throw transportError(operation: operation, instance: instance)
        }
        return result
    }

    func runAllowingNativeFailure(
        _ command: AndroidCommand,
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) async throws -> AndroidCommandResult {
        do {
            return try await commandExecutor.run(
                command,
                timeoutNanoseconds: timeoutNanoseconds,
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TrailError {
            throw error
        } catch {
            Self.logger.debug(
                "Android Network command could not be executed",
                [
                    "device": .public(instance.deviceID),
                    "operation": .private(operation),
                    "error.type": .type(of: error),
                ]
            )
            throw transportError(operation: operation, instance: instance)
        }
    }

    func transportError(
        operation: String,
        instance: AndroidEmulatorRunningInstance,
    ) -> TrailError {
        TrailError(
            code: .hostTransportUnavailable,
            message: "An Android Network native command failed.",
            retryable: true,
            details: [
                .init(key: "deviceId", value: instance.deviceID.rawValue),
                .init(key: "operation", value: operation),
            ],
        )
    }
}

extension AndroidNetworkCoordinator {
    private func beginTransaction(_ deviceID: DeviceID) async throws -> UUID {
        try Task.checkCancellation()
        let transactionID = UUID()
        guard transactions[deviceID] != nil else {
            transactions[deviceID] = transactionID
            return transactionID
        }

        try await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                transactionWaiters[deviceID, default: []].append(
                    TransactionWaiter(id: transactionID, continuation: continuation),
                )
            }
            do {
                try Task.checkCancellation()
            } catch {
                cancelTransactionParticipant(transactionID, deviceID: deviceID)
                throw error
            }
        } onCancel: {
            Task {
                await self.cancelQueuedTransactionWaiter(transactionID, deviceID: deviceID)
            }
        }
        return transactionID
    }

    func transactionQueueDepth(for deviceID: DeviceID) -> Int {
        transactionWaiters[deviceID]?.count ?? 0
    }

    private func endTransaction(_ deviceID: DeviceID, transactionID: UUID) {
        guard transactions[deviceID] == transactionID else { return }
        handOffTransaction(deviceID)
    }

    private func cancelTransactionParticipant(_ transactionID: UUID, deviceID: DeviceID) {
        if transactions[deviceID] == transactionID {
            handOffTransaction(deviceID)
            return
        }
        cancelQueuedTransactionWaiter(transactionID, deviceID: deviceID)
    }

    private func cancelQueuedTransactionWaiter(_ transactionID: UUID, deviceID: DeviceID) {
        guard var waiters = transactionWaiters[deviceID],
              let index = waiters.firstIndex(where: { $0.id == transactionID })
        else { return }
        let waiter = waiters.remove(at: index)
        if waiters.isEmpty {
            transactionWaiters.removeValue(forKey: deviceID)
        } else {
            transactionWaiters[deviceID] = waiters
        }
        waiter.continuation.resume()
    }

    private func handOffTransaction(_ deviceID: DeviceID) {
        guard var waiters = transactionWaiters[deviceID], !waiters.isEmpty else {
            transactions.removeValue(forKey: deviceID)
            return
        }
        let waiter = waiters.removeFirst()
        transactions[deviceID] = waiter.id
        if waiters.isEmpty {
            transactionWaiters.removeValue(forKey: deviceID)
        } else {
            transactionWaiters[deviceID] = waiters
        }
        waiter.continuation.resume()
    }
}
