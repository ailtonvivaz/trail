import TrailIOSDevice
import TrailLogging
import TrailRuntime
import TrailTools

extension IOSDeviceToolsLog {
    static let state = TrailLogger(.ios, "device-state")
}

/// What a physical iPhone offers of the device-state tools, per capability and operation: a pure function of the RSD
/// services the device lists, so the report is tested without a device and the Desktop shows the reason of
/// everything that is not ready.
///
/// - `location`, `performance`: ready with the instruments hub (`com.apple.instruments.dtservicehub`), which exists
///   only while a developer disk image is mounted; without it `unavailable` with `ddi_missing`.
/// - `clipboard`: ready with the pasteboard service; `accessibility` settings with the configuration service
///   (older iOS: `unavailable` with `os_version_unsupported`).
/// - `screenReader`: degraded: VoiceOver state, on/off and all 16 keyboard commands are ready; cursor-move (by point, or by element resolved to its point) is ready
///   only where VoiceOver reads host touches (iOS 27+; on iOS 26 it is `physical_unsupported`); speech and cursor
///   read are ready (VoiceOver's log); the speech stream and announcements are `physical_unsupported`.
/// - `regional`: ready, over lockdown (language, region and, unless the device sets it by itself, time zone).
/// - `permissions`, `biometrics`, `camera`: no channel on real hardware without installing something on
///   the device or signing: `unavailable` with `physical_unsupported`.
enum IOSDeviceStateCapabilities {
    /// Operation ids of the accessibility capability: the settings slice and the tree slice (remote
    /// AX service, automation view). `hitTest` is the name the simulator's Tools and the toolbox use.
    static let accessibilitySettingsOperations = ["settings.read", "settings.restore", "settings.set"]
    static let accessibilityTreeOperations = ["tree", "hitTest"]

    static func report(
        offeredServices: [String],
        voiceOverReadsHostTouch: Bool = true
    ) -> [ToolCapabilityAvailability] {
        let offered = Set(offeredServices)
        let instruments = offered.contains(IOSDeviceServiceName.instruments)
        let pasteboard = offered.contains(IOSDeviceServiceName.pasteboard)
        let configuration = offered.contains(IOSDeviceServiceName.configuration)

        return [
            capability(
                .location,
                available: instruments,
                operations: ["clear", "current", "set"],
                missing: .developerDiskImageMissing,
                service: IOSDeviceServiceName.instruments
            ),
            capability(
                .performance,
                available: instruments,
                operations: ["sample"],
                missing: .developerDiskImageMissing,
                service: IOSDeviceServiceName.instruments
            ),
            capability(
                .clipboard,
                available: pasteboard,
                operations: ["observe", "read", "write"],
                missing: .osVersionUnsupported,
                service: IOSDeviceServiceName.pasteboard
            ),
            // Lockdown only (no tunnel service): ready whenever the Session is.
            ToolCapabilityAvailability(
                id: .regional,
                status: .ready,
                operations: ["get", "set"].map { ToolOperationAvailability(id: $0, status: .ready) }
            ),
            capability(
                .accessibility,
                available: configuration,
                operations: accessibilitySettingsOperations + accessibilityTreeOperations + ["restartService"],
                missing: .osVersionUnsupported,
                service: IOSDeviceServiceName.configuration
            ),
        ] + [screenReader(voiceOverReadsHostTouch: voiceOverReadsHostTouch)] + unsupportedOnPhysicalDevice
    }

    /// The capabilities a physical iPhone has no channel for: every operation says why, with the vocabulary the
    /// Simulator's operations use.
    static var unsupportedOnPhysicalDevice: [ToolCapabilityAvailability] {
        let operations: [(ToolCapabilityID, [String])] = [
            (.permissions, ["list", "reset", "set"]),
            (.biometrics, ["detect-prompt", "get-enrollment", "match", "non-match", "set-enrollment"]),
            (.camera, ["clear", "codes", "confirm", "describe", "health", "host-cameras", "preview", "release", "restart", "set"]),
        ]
        return operations.map { id, names in
            let unsupported = PhysicalDeviceDiagnostic.physicalUnsupported.diagnostic(
                fields: [.init(key: "capability", value: id.rawValue)]
            )
            let items = names.map { name -> ToolOperationAvailability in
                return ToolOperationAvailability(id: name, status: .unavailable, diagnostic: unsupported)
            }
            return ToolCapabilityAvailability(id: id, status: .unavailable, operations: items, diagnostic: unsupported)
        }
    }

    private static func capability(
        _ id: ToolCapabilityID,
        available: Bool,
        operations: [String],
        missing: PhysicalDeviceDiagnostic,
        service: String
    ) -> ToolCapabilityAvailability {
        guard available else {
            let diagnostic = missing.diagnostic(fields: [
                .init(key: "capability", value: id.rawValue),
                .init(key: "service", value: service),
            ])
            return ToolCapabilityAvailability(
                id: id,
                status: .unavailable,
                operations: operations.map { ToolOperationAvailability(id: $0, status: .unavailable, diagnostic: diagnostic) },
                diagnostic: diagnostic
            )
        }
        return ToolCapabilityAvailability(
            id: id,
            status: .ready,
            operations: operations.map { ToolOperationAvailability(id: $0, status: .ready) }
        )
    }
}

extension IOSDeviceToolsProvider {
    /// The device-state part of the capability report: from the RSD services the Session's connection lists. A connection
    /// that has no device tools (a fake) reports them all unavailable.
    func stateCapabilities(for context: ToolSessionContext) async throws -> [ToolCapabilityAvailability] {
        let services: [String]
        let voiceOverReadsHostTouch: Bool
        do {
            let answer = try await context.access.withPlatformConnection(
                as: (any IOSDeviceStateToolsConnection).self
            ) { connection in (services: connection.offeredServices, voiceOverReadsHostTouch: connection.voiceOverReadsHostTouch) }
            services = answer.services
            voiceOverReadsHostTouch = answer.voiceOverReadsHostTouch
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            IOSDeviceToolsLog.state.debug(
                "the device state tools connection is not available for the capability report",
                ["error.type": .type(of: error), "error": .error(error)]
            )
            services = []
            voiceOverReadsHostTouch = true
        }
        return IOSDeviceStateCapabilities.report(
            offeredServices: services,
            voiceOverReadsHostTouch: voiceOverReadsHostTouch
        )
    }
}
