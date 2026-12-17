import Foundation
import TrailRuntime

/// The iOS Simulator side of platform setup: detects what is missing between "Xcode installed"
/// and "an iPhone in the list". Detection only for now.
///
/// Detection is always recomputed, never remembered. Inputs, all under the Xcode Trail already
/// resolved (`IOSSimulatorToolchainResolver`, so the same `DEVELOPER_DIR` as the rest of Trail):
///
/// - `xcrun simctl runtime match list -j`: the runtime build matched to the iphoneos SDK;
/// - `xcrun simctl runtime list -j`: installed images (`state == "Ready"`);
/// - `xcrun simctl list -j runtimes` / `devices` (/ `devicetypes` while the runtime is absent);
/// - Apple's download index (size of that build) and the free disk space.
///
/// Simulators are created in CoreSimulator's default device set, the one
/// `IOSSimulatorDeviceSetWatcher` watches and Trail lists.
public struct IOSPlatformSetupProvider: PlatformSetupProvider {
    public typealias ToolchainResolution = Result<IOSSimulatorToolchain, IOSSimulatorToolchainError>

    /// Peak disk use while installing, in tenths of the download. Measured:
    /// an 8.99 GB runtime took 9.5 GB at peak (≈1.06×); 1.1× leaves a margin.
    static let peakDiskTenths: Int64 = 11
    /// Free space that must remain on top of the peak.
    static let diskHeadroomBytes: Int64 = 2_000_000_000
    static let probeTimeoutSeconds: Double = 30

    public let platform: DevicePlatform = .iOS

    let toolchain: @Sendable () -> ToolchainResolution
    let runner: any XcodeToolRunning
    private let index: SimulatorDownloadIndex
    private let disk: any HostDiskSpaceReading
    private let deviceSetChanges: @Sendable () -> AsyncStream<Void>
    private let runtimeChanges: @Sendable () -> AsyncStream<Void>
    let launcher: any SetupProcessLaunching
    let cancellation: SetupCancellationTimings

    public init(
        toolchain: @escaping @Sendable () -> ToolchainResolution,
        index: SimulatorDownloadIndex,
        runner: any XcodeToolRunning = SimulatorXcodeToolRunner(),
        disk: any HostDiskSpaceReading = SystemHostDiskSpaceReader(),
        deviceSetChanges: @escaping @Sendable () -> AsyncStream<Void> = {
            IOSSimulatorDeviceSetWatcher.changes()
        },
        runtimeChanges: @escaping @Sendable () -> AsyncStream<Void> = {
            IOSSimulatorRuntimeWatcher.changes()
        },
        launcher: any SetupProcessLaunching = PosixSetupProcessLauncher(),
        cancellation: SetupCancellationTimings = .standard
    ) {
        self.runtimeChanges = runtimeChanges
        self.toolchain = toolchain
        self.index = index
        self.runner = runner
        self.disk = disk
        self.deviceSetChanges = deviceSetChanges
        self.launcher = launcher
        self.cancellation = cancellation
    }

    /// A provider that resolves the toolchain with `resolver` on every detection.
    public init(
        resolver: IOSSimulatorToolchainResolver,
        index: SimulatorDownloadIndex,
        runner: any XcodeToolRunning = SimulatorXcodeToolRunner(),
        disk: any HostDiskSpaceReading = SystemHostDiskSpaceReader(),
        launcher: any SetupProcessLaunching = PosixSetupProcessLauncher(),
        cancellation: SetupCancellationTimings = .standard
    ) {
        self.init(
            toolchain: {
                do throws(IOSSimulatorToolchainError) {
                    return .success(try resolver.resolve())
                } catch {
                    return .failure(error)
                }
            },
            index: index,
            runner: runner,
            disk: disk,
            launcher: launcher,
            cancellation: cancellation
        )
    }

    // MARK: - PlatformSetupProvider

    public func detect() async -> PlatformSetupEntry {
        await detect(requested: PlatformSetupRunInput())
    }

    /// `requested.build` (or `requested.systemVersion`, resolved through the catalog) plans for
    /// that runtime instead of the one the SDK matches (`trail setup start ios --build 24C5049d`).
    /// A model, a system version or a name is an add-device request: the plan is that
    /// combination's `[download?, install?, createDevice]` even when the platform is ready.
    public func detect(requested: PlatformSetupRunInput) async -> PlatformSetupEntry {
        var entry: PlatformSetupEntry
        switch toolchain() {
        case let .failure(error):
            entry = Self.entry(forToolchainFailure: error)
        case let .success(resolved):
            entry = await detect(with: resolved, requested: requested)
        }
        entry.components = Self.components(of: entry)
        return entry
    }

    /// The pieces the entry's own facts already name: Xcode (present when it reports a version)
    /// and the target runtime.
    static func components(of entry: PlatformSetupEntry) -> [PlatformComponentFact] {
        var components: [PlatformComponentFact] = []
        if let xcode = entry.toolchain {
            components.append(PlatformComponentFact(
                id: "xcode",
                installed: !xcode.version.isEmpty,
                version: xcode.version.isEmpty ? nil : xcode.version,
                path: xcode.path
            ))
        }
        if let system = entry.system {
            components.append(PlatformComponentFact(
                id: "runtime",
                installed: system.installed,
                version: system.version.isEmpty ? nil : system.version
            ))
        }
        return components
    }

    /// A simulator created or deleted outside Trail (the device set's files), or a runtime
    /// installed or removed outside Trail (the entries of the runtime folders). Both are
    /// push signals by file-system events; nothing polls.
    public func changes() -> AsyncStream<Void> {
        let deviceSet = deviceSetChanges
        let runtimes = runtimeChanges
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let forwarders = [deviceSet(), runtimes()].map { stream in
                Task {
                    for await _ in stream { continuation.yield(()) }
                }
            }
            continuation.onTermination = { _ in
                for forwarder in forwarders { forwarder.cancel() }
            }
        }
    }

    public func run(
        _ step: PlatformSetupStepKind,
        input: PlatformSetupRunInput,
        progress: @escaping @Sendable (PlatformSetupProgress) -> Void
    ) async throws {
        switch step {
        case .download:
            // One `xcodebuild -downloadPlatform` run downloads and installs.
            try await runDownload(input: input, progress: progress)
        case .install:
            // Covered by the download step; the kind stays for the contract.
            IOSSimulatorLog.runtime.debug("Install step skipped: the download run installs the runtime.")
        case .createDevice:
            progress(PlatformSetupProgress(phase: .creating))
            try await createDevice(input: input)
        }
    }

    /// `26.2`: what the contract's `toolchain.minimumVersion` carries on every iOS entry.
    static var minimumXcodeVersionText: String {
        String(describing: IOSSimulatorToolchain.minimumXcodeVersion)
    }

    // MARK: - Toolchain failures

    /// Reuses the resolver's evidence, the same mapping as
    /// `IOSSimulatorAdapter.hostPlatformConfiguration`.
    static func entry(forToolchainFailure error: IOSSimulatorToolchainError) -> PlatformSetupEntry {
        switch error {
        case .developerDirectoryUnavailable, .notAnXcodeInstallation:
            return PlatformSetupEntry(
                platform: .iOS,
                status: .needsAction,
                reason: .xcodeNotInstalled,
                toolchain: PlatformToolchainFact(
                    name: "Xcode",
                    version: "",
                    minimumVersion: Self.minimumXcodeVersionText
                )
            )
        case let .xcodeTooOld(version, directory):
            return PlatformSetupEntry(
                platform: .iOS,
                status: .needsAction,
                reason: .xcodeUnsupported,
                toolchain: PlatformToolchainFact(
                    name: "Xcode",
                    version: version,
                    path: directory,
                    minimumVersion: Self.minimumXcodeVersionText
                )
            )
        case .macOSTooOld:
            return PlatformSetupEntry(platform: .iOS, status: .unsupported, reason: .macOSUnsupported)
        case .xcodeVersionUnreadable, .simulatorKitMissing, .frameworkLoadFailed:
            // Present but unusable: the adapter keeps this "configured" so its own failure
            // surfaces. Setup cannot proceed without a toolchain, so it reports unsupported.
            IOSSimulatorLog.runtime.debug(
                "Xcode is present but unusable for setup: \(error.reason, privacy: .private)"
            )
            return PlatformSetupEntry(platform: .iOS, status: .unsupported, reason: .xcodeUnsupported)
        }
    }

    // MARK: - Detection

    private func detect(with resolved: IOSSimulatorToolchain, requested: PlatformSetupRunInput) async -> PlatformSetupEntry {
        let xcode = PlatformToolchainFact(
            name: "Xcode",
            version: resolved.xcodeVersion,
            path: resolved.developerDirectory,
            minimumVersion: Self.minimumXcodeVersionText
        )
        let free = disk.read()?.freeBytes

        // The facts are independent: ask for all of them at once.
        async let matchEntries = probe([String: IOSSetupProbe.MatchEntry].self,
                                       ["simctl", "runtime", "match", "list", "-j"], resolved)
        async let images = probe([String: IOSSetupProbe.RuntimeImage].self,
                                 ["simctl", "runtime", "list", "-j"], resolved)
        async let runtimes = probe(IOSSetupProbe.RuntimeList.self,
                                   ["simctl", "list", "-j", "runtimes"], resolved)
        async let types = probe(IOSSetupProbe.DeviceTypeList.self,
                                ["simctl", "list", "-j", "devicetypes"], resolved)
        async let devices = probe(IOSSetupProbe.DeviceList.self, ["simctl", "list", "-j", "devices"], resolved)
        async let indexEntries = index.entries()
        let facts = IOSDetectionFacts(
            match: await matchEntries.flatMap(IOSSetupProbe.match),
            images: await images ?? [:],
            runtimes: await runtimes,
            types: await types,
            devices: await devices,
            index: await indexEntries
        )

        let installedRuntimes = facts.runtimes?.runtimes ?? []
        let systems = IOSSetupCatalog.systems(installed: installedRuntimes, index: facts.index, match: facts.match)

        // Default detection is ready as soon as any available iOS simulator exists, whatever iOS
        // runtime it runs on. Explicit requests (a build, version, model or name) plan for that
        // combination instead.
        if !requested.isAddDeviceRequest, requested.build == nil,
           let existing = Self.existingIOSDevice(in: facts, installedRuntimes: installedRuntimes)
        {
            let matchedRuntime = facts.match.flatMap { match in
                installedRuntimes.first { $0.buildversion == match.build && $0.isAvailable != false }
            }
            var candidates = matchedRuntime?.supportedDeviceTypes ?? existing.runtime?.supportedDeviceTypes ?? []
            if candidates.isEmpty, let types = facts.types {
                let catalogVersion = facts.match?.sdkVersion ?? existing.version
                candidates = IOSSetupProbe.deviceTypes(types, supportedBy: catalogVersion)
                if candidates.isEmpty {
                    candidates = types.devicetypes.map {
                        IOSSetupProbe.DeviceTypeRef(
                            name: $0.name, identifier: $0.identifier, productFamily: $0.productFamily
                        )
                    }
                }
            }
            let catalog = PlatformSetupCatalog(
                models: IOSSetupCatalog.models(candidates: candidates, types: facts.types),
                systems: systems
            )
            return PlatformSetupEntry(
                platform: .iOS,
                status: .ready,
                toolchain: xcode,
                system: PlatformSystemFact(
                    name: "iOS",
                    version: existing.version,
                    build: existing.build,
                    installed: true
                ),
                device: PlatformDeviceFact(
                    name: existing.device.name ?? "",
                    modelID: existing.device.deviceTypeIdentifier,
                    exists: true
                ),
                catalog: catalog
            )
        }

        // The build this plan is about: asked for (a build, or a version of the catalog), else the
        // one the SDK matches.
        var targetBuild = facts.match?.build
        var unresolvedRequest = false
        if let build = requested.build {
            targetBuild = build
        } else if let text = requested.systemVersion {
            if let system = IOSSetupCatalog.system(named: text, in: systems), let build = system.build {
                targetBuild = build
            } else {
                IOSSimulatorLog.runtime.debug(
                    "The requested iOS version is in neither the installed runtimes nor the index: \(text, privacy: .private)"
                )
                unresolvedRequest = true
            }
        }

        guard let build = targetBuild, !unresolvedRequest else {
            if !unresolvedRequest {
                IOSSimulatorLog.runtime.debug("No iphoneos runtime build matched the SDK; assuming the runtime is missing.")
            }
            let models = IOSSetupCatalog.models(
                candidates: facts.types?.devicetypes.map {
                    IOSSetupProbe.DeviceTypeRef(name: $0.name, identifier: $0.identifier, productFamily: $0.productFamily)
                } ?? [],
                types: facts.types
            )
            return PlatformSetupEntry(
                platform: .iOS,
                status: .needsAction,
                reason: .runtimeMissing,
                toolchain: xcode,
                // A request the catalog cannot place has no plan: the service answers "nothing to
                // set up" with this entry's status and reason.
                plan: unresolvedRequest ? [] : [
                    PlatformSetupStep(kind: .download), PlatformSetupStep(kind: .install),
                    PlatformSetupStep(kind: .createDevice),
                ],
                catalog: PlatformSetupCatalog(models: models, systems: systems)
            )
        }

        let image = IOSSetupProbe.readyImage(facts.images, build: build)
        let runtime = installedRuntimes.first { $0.buildversion == build && $0.isAvailable != false }
        let installed = image != nil
        let catalogSystem = systems.first { $0.build == build }
        let version = runtime?.version ?? image?.version ?? catalogSystem?.version
            ?? (build == facts.match?.build ? facts.match?.sdkVersion : nil) ?? ""
        let system = PlatformSystemFact(name: "iOS", version: version, build: build, installed: installed)

        // Device types the runtime supports: its own list when installed, else the host's list
        // filtered by the runtime version.
        var candidates = runtime?.supportedDeviceTypes ?? []
        if candidates.isEmpty, let types = facts.types {
            candidates = IOSSetupProbe.deviceTypes(types, supportedBy: version)
        }
        let catalog = PlatformSetupCatalog(
            models: IOSSetupCatalog.models(candidates: candidates, types: facts.types),
            systems: systems
        )
        let defaultType = IOSSetupProbe.defaultDeviceType(candidates)
        let plannedDevice = defaultType.map {
            PlatformDeviceFact(name: $0.name, modelID: $0.identifier, exists: false)
        }

        if requested.isAddDeviceRequest {
            return addDeviceEntry(
                requested: requested, xcode: xcode, system: system, catalog: catalog,
                candidates: candidates, defaultType: defaultType, facts: facts,
                catalogSystem: catalogSystem, free: free
            )
        }

        guard installed else {
            let downloadable = SimulatorDownloadIndex.pick(build: build, from: facts.index)
            return PlatformSetupEntry(
                platform: .iOS,
                status: .needsAction,
                reason: .runtimeMissing,
                toolchain: xcode,
                system: system,
                device: plannedDevice,
                plan: [
                    Self.downloadStep(
                        size: downloadable?.fileSize,
                        free: free,
                        unsupported: catalogSystem?.unsupportedReason
                    ),
                    PlatformSetupStep(kind: .install),
                    PlatformSetupStep(kind: .createDevice),
                ],
                catalog: catalog
            )
        }

        let runtimeID = runtime?.identifier ?? image?.runtimeIdentifier
        let existing = (runtimeID.flatMap { facts.devices?.devices[$0] } ?? [])
            .filter { $0.isAvailable != false }
        if let device = existing.first(where: { $0.state == "Booted" }) ?? existing.first {
            return PlatformSetupEntry(
                platform: .iOS,
                status: .ready,
                toolchain: xcode,
                system: system,
                device: PlatformDeviceFact(
                    name: device.name ?? "",
                    modelID: device.deviceTypeIdentifier,
                    exists: true
                ),
                catalog: catalog
            )
        }
        return PlatformSetupEntry(
            platform: .iOS,
            status: .needsAction,
            reason: .deviceMissing,
            toolchain: xcode,
            system: system,
            device: plannedDevice,
            plan: [PlatformSetupStep(kind: .createDevice)],
            catalog: catalog
        )
    }

    /// "One more device" of a model and a system, whatever the platform's own state: download and
    /// install the runtime when it is not there, then always create the device. The name is the
    /// requested one or the model's, made unique among the Mac's simulators.
    private func addDeviceEntry(
        requested: PlatformSetupRunInput,
        xcode: PlatformToolchainFact,
        system: PlatformSystemFact,
        catalog: PlatformSetupCatalog,
        candidates: [IOSSetupProbe.DeviceTypeRef],
        defaultType: (name: String, identifier: String)?,
        facts: IOSDetectionFacts,
        catalogSystem: PlatformSetupSystem?,
        free: Int64?
    ) -> PlatformSetupEntry {
        let modelID = requested.deviceTypeID ?? defaultType?.identifier
        let modelName = candidates.first { $0.identifier == modelID }?.name
            ?? (requested.deviceTypeID == nil ? defaultType?.name : nil)
            ?? modelID.map { Self.defaultDeviceName(deviceTypeID: $0) }
        let taken = Set((facts.devices?.devices.values.flatMap { $0 } ?? []).compactMap(\.name))
        let name = IOSSetupCatalog.uniqueName(requested.deviceName ?? modelName ?? "iPhone", taken: taken)
        let device = PlatformDeviceFact(name: name, modelID: modelID, exists: false)

        var plan: [PlatformSetupStep] = []
        if !system.installed {
            let downloadable = SimulatorDownloadIndex.pick(build: system.build ?? "", from: facts.index)
            plan.append(Self.downloadStep(
                size: downloadable?.fileSize,
                free: free,
                unsupported: catalogSystem?.unsupportedReason
            ))
            plan.append(PlatformSetupStep(kind: .install))
        }
        plan.append(PlatformSetupStep(kind: .createDevice))
        return PlatformSetupEntry(
            platform: .iOS,
            status: .needsAction,
            reason: system.installed ? .deviceMissing : .runtimeMissing,
            toolchain: xcode,
            system: system,
            device: device,
            plan: plan,
            catalog: catalog
        )
    }

    private struct ExistingIOSDevice {
        var device: IOSSetupProbe.DeviceList.Device
        var runtimeID: String
        var runtime: IOSSetupProbe.RuntimeList.Runtime?
        var version: String
        var build: String?
    }

    /// Any available iOS simulator on the Mac, preferring a booted device, then the runtime that
    /// matches Xcode's SDK, then the newest iOS version.
    private static func existingIOSDevice(
        in facts: IOSDetectionFacts,
        installedRuntimes: [IOSSetupProbe.RuntimeList.Runtime]
    ) -> ExistingIOSDevice? {
        guard let devicesByRuntime = facts.devices?.devices else { return nil }
        let runtimeByID = Dictionary(
            installedRuntimes.compactMap { runtime in runtime.identifier.map { ($0, runtime) } },
            uniquingKeysWith: { first, _ in first }
        )
        let readyImageByRuntimeID = Dictionary(
            facts.images.values.compactMap { image -> (String, IOSSetupProbe.RuntimeImage)? in
                guard image.state == "Ready",
                      (image.platformIdentifier ?? "com.apple.platform.iphonesimulator")
                          == "com.apple.platform.iphonesimulator",
                      let runtimeID = image.runtimeIdentifier
                else { return nil }
                return (runtimeID, image)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let matchedBuild = facts.match?.build

        var best: (candidate: ExistingIOSDevice, booted: Bool, matchesSDK: Bool)?
        for runtimeID in devicesByRuntime.keys.sorted(by: >) {
            guard runtimeID.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") else { continue }
            let runtime = runtimeByID[runtimeID]
            if runtime?.isAvailable == false { continue }
            let image = readyImageByRuntimeID[runtimeID]
            if facts.runtimes != nil, runtime == nil, image == nil { continue }
            let version = runtime?.version ?? image?.version ?? versionFromRuntimeIdentifier(runtimeID) ?? ""
            let build = runtime?.buildversion ?? image?.build
            let matchesSDK = matchedBuild != nil && build == matchedBuild
            let available = (devicesByRuntime[runtimeID] ?? []).filter { $0.isAvailable != false }
            guard let picked = available.first(where: { $0.state == "Booted" }) ?? available.first else { continue }
            let booted = picked.state == "Booted"
            let candidate = ExistingIOSDevice(
                device: picked,
                runtimeID: runtimeID,
                runtime: runtime,
                version: version,
                build: build
            )
            if let current = best {
                if booted != current.booted {
                    if booted { best = (candidate, booted, matchesSDK) }
                    continue
                }
                if matchesSDK != current.matchesSDK {
                    if matchesSDK { best = (candidate, booted, matchesSDK) }
                    continue
                }
                if version.compare(current.candidate.version, options: .numeric) == .orderedDescending {
                    best = (candidate, booted, matchesSDK)
                }
            } else {
                best = (candidate, booted, matchesSDK)
            }
        }
        return best?.candidate
    }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-26-4` -> `"26.4"`.
    private static func versionFromRuntimeIdentifier(_ identifier: String) -> String? {
        guard let range = identifier.range(of: "SimRuntime.iOS-") else { return nil }
        let parts = identifier[range.upperBound...].split(separator: "-").prefix { Int($0) != nil }
        return parts.isEmpty ? nil : parts.joined(separator: ".")
    }

    // TODO: `xcode_needs_first_launch` is not detected: there is no cheap existing signal (it
    // needs `xcodebuild -checkFirstLaunchStatus`, a spawn per detection). Add it when the
    // owner wants the code surfaced.

    /// Disk preflight: `peak = fileSize × 1.1 + headroom`; blocked when free space is short.
    static func downloadStep(
        size: Int64?,
        free: Int64?,
        unsupported: PlatformSetupReason? = nil
    ) -> PlatformSetupStep {
        guard let size else {
            return PlatformSetupStep(kind: .download, blockedBy: unsupported.map { .toolchain(reason: $0) })
        }
        let peak = size * peakDiskTenths / 10 + diskHeadroomBytes
        var block: PlatformSetupBlock?
        if let unsupported {
            block = .toolchain(reason: unsupported)
        } else if let free, free < peak {
            block = .insufficientDisk(needBytes: peak, freeBytes: free)
        }
        return PlatformSetupStep(
            kind: .download,
            downloadBytes: size,
            peakDiskBytes: peak,
            blockedBy: block
        )
    }

    // MARK: - Running probes

    /// Runs `xcrun <arguments>` and decodes its JSON. A failure is logged at debug and answers
    /// `nil`: one missing fact must not fail the whole detection.
    private func probe<Value: Decodable & Sendable>(
        _ type: Value.Type,
        _ arguments: [String],
        _ resolved: IOSSimulatorToolchain
    ) async -> Value? {
        let invocation = XcodeToolInvocation(
            executable: "xcrun",
            arguments: arguments,
            developerDirectory: resolved.developerDirectory
        )
        let output: XcodeToolOutput
        do {
            output = try await runner.run(invocation, timeoutSeconds: Self.probeTimeoutSeconds)
        } catch {
            IOSSimulatorLog.runtime.debug(
                "xcrun \(arguments.joined(separator: " "), privacy: .private) did not run: \(error: error)"
            )
            return nil
        }
        guard output.succeeded else {
            IOSSimulatorLog.runtime.debug(
                "xcrun \(arguments.joined(separator: " "), privacy: .private) exited \(output.exitCode.map { String($0) } ?? "by signal", privacy: .private): \(String(output.standardError.suffix(300)), privacy: .private)"
            )
            return nil
        }
        do {
            return try JSONDecoder().decode(Value.self, from: Data(output.standardOutput.utf8))
        } catch {
            IOSSimulatorLog.runtime.debug(
                "xcrun \(arguments.joined(separator: " "), privacy: .private) printed JSON Trail could not read: \(error: error)"
            )
            return nil
        }
    }
}

/// Everything one detection reads, gathered once.
struct IOSDetectionFacts: Sendable {
    var match: IOSSetupProbe.Match?
    var images: [String: IOSSetupProbe.RuntimeImage]
    var runtimes: IOSSetupProbe.RuntimeList?
    var types: IOSSetupProbe.DeviceTypeList?
    var devices: IOSSetupProbe.DeviceList?
    var index: [SimulatorDownloadable]
}
