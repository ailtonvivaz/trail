import Synchronization
import TrailRuntime

public protocol PermissionsToolProvider: ToolProvider {
    func listPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload

    func setPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload

    func resetPermissions(
        bundleID: String,
        for context: ToolSessionContext,
    ) async throws -> AppPermissionsProviderPayload
}

public extension TrailToolbox {
    func listPermissions(
        bundleID: String,
        using access: DeviceSessionAccess,
    ) async throws -> AppPermissionsResult {
        try PermissionContract.validate(bundleID: bundleID)
        let context = ToolSessionContext(access: access)
        let payload = try await permissionsProvider(for: context).listPermissions(
            bundleID: bundleID,
            for: context,
        )
        return try permissionsResult(payload, expectedBundleID: bundleID, context: context)
    }

    func setPermission(
        bundleID: String,
        kind: PermissionKind,
        status: PermissionStatus,
        using access: DeviceSessionAccess,
    ) async throws -> PermissionMutationResult {
        try PermissionContract.validate(bundleID: bundleID)
        let context = ToolSessionContext(access: access)
        let provider = try permissionsProvider(for: context)
        let captured = Mutex<AppPermissionsProviderPayload?>(nil)
        _ = try await access.performOrderedMutation(label: "tools.permissions.set") {
            let payload = try await provider.setPermission(
                bundleID: bundleID,
                kind: kind,
                status: status,
                for: context,
            )
            captured.withLock { $0 = payload }
        }
        guard let payload = captured.withLock({ $0 }) else {
            throw TrailError(code: .internal, message: "Permission mutation returned no confirmation.")
        }
        let result = try permissionsResult(payload, expectedBundleID: bundleID, context: context)
        guard result.permissions.contains(where: { $0.kind == kind && $0.status == status }) else {
            throw TrailError(
                code: .actionOutcomeUnknown,
                message: "The requested permission state could not be confirmed.",
                details: [
                    .init(key: "bundleId", value: bundleID),
                    .init(key: "kind", value: kind.rawValue),
                    .init(key: "requestedStatus", value: status.rawValue),
                ],
            )
        }
        return PermissionMutationResult(
            permissions: result,
            kind: kind,
            requestedStatus: status,
        )
    }

    func resetPermissions(
        bundleID: String,
        using access: DeviceSessionAccess,
    ) async throws -> PermissionMutationResult {
        try PermissionContract.validate(bundleID: bundleID)
        let context = ToolSessionContext(access: access)
        let provider = try permissionsProvider(for: context)
        let captured = Mutex<AppPermissionsProviderPayload?>(nil)
        _ = try await access.performOrderedMutation(label: "tools.permissions.reset") {
            let payload = try await provider.resetPermissions(bundleID: bundleID, for: context)
            captured.withLock { $0 = payload }
        }
        guard let payload = captured.withLock({ $0 }) else {
            throw TrailError(code: .internal, message: "Permission reset returned no confirmation.")
        }
        return try PermissionMutationResult(
            permissions: permissionsResult(
                payload,
                expectedBundleID: bundleID,
                context: context,
            ),
            kind: nil,
            requestedStatus: nil,
        )
    }

    private func permissionsProvider(
        for context: ToolSessionContext,
    ) throws -> any PermissionsToolProvider {
        let provider = try provider(for: context)
        guard let permissionsProvider = provider as? any PermissionsToolProvider else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "The Tool provider does not implement application permissions.",
                details: [
                    .init(key: "providerId", value: provider.providerID),
                    .init(key: "capability", value: ToolCapabilityID.permissions.rawValue),
                ],
            )
        }
        return permissionsProvider
    }

    private func permissionsResult(
        _ payload: AppPermissionsProviderPayload,
        expectedBundleID: String,
        context: ToolSessionContext,
    ) throws -> AppPermissionsResult {
        guard payload.bundleID == expectedBundleID else {
            throw TrailError(
                code: .internal,
                message: "Permission provider returned a different application identity.",
            )
        }
        var seenCanonicalKinds: Set<PermissionKind> = []
        var seenNativeIdentifiers: Set<String> = []
        for permission in payload.permissions {
            guard
                permission.kind == .unknown
                || seenCanonicalKinds.insert(permission.kind).inserted,

                Set(permission.settableStatuses).count == permission.settableStatuses.count,
                Set(permission.impacts.keys).isSubset(of: Set(permission.settableStatuses)),
                permission.nativeIdentifiers.allSatisfy({
                    seenNativeIdentifiers.insert($0).inserted
                }),
                permission.kind != .unknown || (
                    permission.nativeIdentifiers.count == 1
                        && permission.settableStatuses.isEmpty
                        && permission.impacts.isEmpty
                )
            else {
                throw TrailError(
                    code: .internal,
                    message: "Permission provider returned an invalid permission catalog.",
                )
            }
        }
        return AppPermissionsResult(
            deviceID: context.deviceID,
            sessionID: context.sessionID,
            generation: context.generation,
            bundleID: payload.bundleID,
            permissions: payload.permissions,
            note: payload.note,
        )
    }
}
