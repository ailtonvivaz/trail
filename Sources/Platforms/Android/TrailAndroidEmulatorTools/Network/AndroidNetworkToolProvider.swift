import TrailRuntime
import TrailTools

extension AndroidEmulatorToolsProvider: NetworkToolProvider {
    package func configureNetworkProxy(
        _ request: NetworkProxyConfiguration,
        for context: ToolSessionContext,
    ) async throws -> NetworkProxyConfigurationPayload {
        try validate(context)
        let coordinator = try requireNetworkCoordinator(context)
        let instance = try await requireInstance(for: context)
        return try await coordinator.configure(
            instance: instance,
            owner: networkOwner(context),
            request: request,
            confirmInstance: {
                try await self.confirmInstance(instance, for: context)
            },
        )
    }

    package func clearNetworkProxy(for context: ToolSessionContext) async throws {
        try validate(context)
        let coordinator = try requireNetworkCoordinator(context)
        let instance = try await requireInstance(for: context)
        try await coordinator.clear(
            instance: instance,
            owner: networkOwner(context),
            confirmInstance: {
                try await self.confirmInstance(instance, for: context)
            },
        )
    }

    package func probeNetworkProxy(
        _ request: NetworkProxyProbeRequest,
        for context: ToolSessionContext,
    ) async throws -> NetworkProxyProbePayload {
        try validate(context)
        let coordinator = try requireNetworkCoordinator(context)
        let instance = try await requireInstance(for: context)
        return try await coordinator.probe(
            instance: instance,
            owner: networkOwner(context),
            request: request,
            confirmInstance: {
                try await self.confirmInstance(instance, for: context)
            },
        )
    }
}

extension AndroidEmulatorToolsProvider {
    var networkCapabilities: [ToolCapabilityAvailability] {
        let available = networkCoordinator != nil
        let diagnostic =
            available
                ? networkBootScopedCADiagnostic()
                : networkUnavailableDiagnostic(operation: nil)
        return [
            ToolCapabilityAvailability(
                id: .network,
                status: available ? .degraded : .unavailable,
                operations: ["clear", "configure", "probe"].map { operation in
                    let conditionallyAvailable = available && operation == "configure"
                    return ToolOperationAvailability(
                        id: operation,
                        status: conditionallyAvailable ? .degraded : (available ? .ready : .unavailable),
                        diagnostic: conditionallyAvailable
                            ? networkConfigureConditionalDiagnostic()
                            : (available ? nil : networkUnavailableDiagnostic(operation: operation)),
                    )
                },
                diagnostic: diagnostic,
            ),
        ]
    }

    private func requireNetworkCoordinator(
        _ context: ToolSessionContext,
    ) throws -> AndroidNetworkCoordinator {
        guard let networkCoordinator else {
            throw TrailError(
                code: .capabilityUnavailable,
                message:
                "Android Network is unavailable because Android host tooling could not be resolved.",
                details: [
                    .init(key: "providerId", value: providerID),
                    .init(key: "deviceId", value: context.deviceID.rawValue),
                    .init(key: "capability", value: ToolCapabilityID.network.rawValue),
                ],
                causes: [.hostTransportUnavailable],
            )
        }
        return networkCoordinator
    }

    private func networkOwner(_ context: ToolSessionContext) -> AndroidNetworkOwnerIdentity {
        AndroidNetworkOwnerIdentity(
            sessionID: context.sessionID,
            generation: context.generation,
        )
    }

    private func networkUnavailableDiagnostic(operation: String?) -> SafeDiagnostic {
        var fields = hostToolDiagnostic?.fields ?? []
        fields.append(.init(key: "providerId", value: providerID))
        fields.append(.init(key: "capability", value: ToolCapabilityID.network.rawValue))
        if let operation {
            fields.append(.init(key: "operation", value: operation))
        }
        return SafeDiagnostic(
            code: hostToolDiagnostic?.code ?? "android_network_host_tools_unavailable",
            message: hostToolDiagnostic?.message
                ?? "Android host tooling is unavailable for Network operations.",
            fields: fields,
        )
    }

    private func networkBootScopedCADiagnostic() -> SafeDiagnostic {
        SafeDiagnostic(
            code: "android_network_ca_boot_scoped",
            message:
            "Android Network clear removes the global proxy and Session ownership; an installed CA bind mount remains inert until the emulator boot ends.",
            fields: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.network.rawValue),
                .init(key: "lifecycle", value: "emulator-boot"),
            ],
        )
    }

    private func networkConfigureConditionalDiagnostic() -> SafeDiagnostic {
        SafeDiagnostic(
            code: "android_network_ca_support_conditional",
            message:
            "Android proxy configuration is ready; HTTPS CA injection additionally requires a rootable non-Play system image with a live zygote namespace.",
            fields: [
                .init(key: "providerId", value: providerID),
                .init(key: "capability", value: ToolCapabilityID.network.rawValue),
                .init(key: "operation", value: "configure"),
            ],
        )
    }
}
