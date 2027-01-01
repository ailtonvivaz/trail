import Foundation
import TrailLogging
import TrailAPITypes

extension GeneratedModelMapper {
    static func screenReaderSpeechRate(_ source: Components.Schemas.ScreenReaderSpeechRate) -> ScreenReaderSpeechRate {
        ScreenReaderSpeechRate(
            value: source.value,
            scale: source.scale == .percent ? .percent : .multiplier,
            minimum: source.minimum,
            maximum: source.maximum,
            step: source.step,
            defaultValue: source.defaultValue
        )
    }

    static func deviceShellFrameDiagnosis(
        _ source: Components.Schemas.DeviceShellFrameDiagnosis
    ) throws -> DeviceShellFrameDiagnosis {
        guard !source.deviceId.isEmpty,
              let state = DeviceShellFrameState(rawValue: source.state.rawValue)
        else {
            throw invalidOutputValue("deviceShellFrame.diagnosis")
        }
        let reason = try source.unrepairableReason.map { wire in
            guard let reason = DeviceShellFrameUnrepairableReason(rawValue: wire.rawValue) else {
                throw invalidOutputValue("deviceShellFrame.unrepairableReason")
            }
            return reason
        }
        let repair = source.repair.map {
            DeviceShellFrameRepairPlan(
                configPath: $0.configPath,
                lines: $0.lines,
                skinPath: $0.skinPath,
                artSource: $0.artSource
            )
        }
        let consistent = !(state != .available && state != .frameDisabled)
            ? repair == nil && reason == nil
            : (repair == nil) != (reason == nil)
        guard consistent else { throw invalidOutputValue("deviceShellFrame.repair") }
        return DeviceShellFrameDiagnosis(
            deviceID: source.deviceId,
            state: state,
            hardwareModel: source.hardwareModel,
            declaredSkinPath: source.declaredSkinPath,
            repair: repair,
            unrepairableReason: reason
        )
    }

    private static let advisoryLogger = TrailLogger(.client, "doctor")

    /// Advisories are warnings only: one this client can't read is dropped (and logged), never
    /// a reason for the Doctor's verdict to fail.
    static func shellFrameAdvisories(
        _ source: [Components.Schemas.DeviceShellFrameDiagnosis]
    ) -> [DeviceShellFrameDiagnosis] {
        source.compactMap { wire in
            do {
                return try deviceShellFrameDiagnosis(wire)
            } catch {
                advisoryLogger.debug("Shell frame advisory dropped \(error: error)")
                return nil
            }
        }
    }

    static func deviceShellFrameDiagnosisReport(
        _ source: Components.Schemas.DeviceShellFrameDiagnosisResponse
    ) throws -> DeviceShellFrameDiagnosisReport {
        DeviceShellFrameDiagnosisReport(
            diagnosis: try deviceShellFrameDiagnosis(source.diagnosis),
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceShellFrameRepairReport(
        _ source: Components.Schemas.DeviceShellFrameRepairResponse
    ) throws -> DeviceShellFrameRepairReport {
        guard source.applied == (source.backupPath != nil) else {
            throw invalidOutputValue("deviceShellFrame.backupPath")
        }
        return DeviceShellFrameRepairReport(
            diagnosis: try deviceShellFrameDiagnosis(source.diagnosis),
            applied: source.applied,
            backupPath: source.backupPath,
            metadata: try metadata(source.metadata)
        )
    }

    private static func readinessCheck(
        _ source: Components.Schemas.ReadinessCheck
    ) throws -> ReadinessCheck {
        guard !source.code.isEmpty,
              let status = ReadinessCheckStatus(rawValue: source.status.rawValue),
              status == .passed || source.diagnostic != nil
        else {
            throw invalidOutputValue("hostReadiness.check")
        }
        return ReadinessCheck(
            code: source.code,
            status: status,
            diagnostic: source.diagnostic.map(diagnostic)
        )
    }

    static func hostReadiness(
        _ source: Components.Schemas.HostReadinessResponse
    ) throws -> HostReadinessReport {
        let probes = try source.probes.map { probe in
            guard !probe.adapterId.isEmpty,
                  let platform = DevicePlatform(rawValue: probe.platform.rawValue),
                  let status = HostReadinessStatus(rawValue: probe.status.rawValue),
                  probe.availableDeviceCount >= 0
            else {
                throw invalidOutputValue("hostReadiness.probe")
            }
            let diagnostic = probe.diagnostic.map(diagnostic)
            let setupReason = try probe.setupReason.map { wire in
                guard let reason = HostPlatformSetupReason(rawValue: wire.rawValue) else {
                    throw invalidOutputValue("hostReadiness.setupReason")
                }
                return reason
            }
            guard (status == .notConfigured) == (setupReason != nil) else {
                throw invalidOutputValue("hostReadiness.setupReason")
            }
            switch status {
            case .ready:
                guard probe.availableDeviceCount > 0, diagnostic == nil else {
                    throw invalidOutputValue("hostReadiness.ready")
                }
            case .blocked, .unavailable, .notConfigured:
                guard probe.availableDeviceCount == 0, diagnostic != nil else {
                    throw invalidOutputValue("hostReadiness.unavailable")
                }
            }
            let toolchain = try probe.toolchain.map { wire in
                guard !wire.selection.isEmpty, !wire.path.isEmpty, !wire.version.isEmpty else {
                    throw invalidOutputValue("hostReadiness.toolchain")
                }
                let skew = try wire.payloadSkew.map { wire in
                    guard !wire.installedVersion.isEmpty, !wire.repairCommand.isEmpty else {
                        throw invalidOutputValue("hostReadiness.toolchain.payloadSkew")
                    }
                    return HostToolchainPayloadSkew(
                        installedVersion: wire.installedVersion,
                        repairCommand: wire.repairCommand
                    )
                }
                return HostToolchainEvidence(
                    selection: wire.selection,
                    path: wire.path,
                    version: wire.version,
                    build: wire.build,
                    payloadSkew: skew,
                    selectedVersion: wire.selectedVersion,
                    selectedPath: wire.selectedPath
                )
            }
            return HostReadinessProbe(
                adapterID: probe.adapterId,
                platform: platform,
                status: status,
                availableDeviceCount: probe.availableDeviceCount,
                diagnostic: diagnostic,
                setupReason: setupReason,
                toolchain: toolchain,
                shellFrameAdvisories: shellFrameAdvisories(probe.shellFrameAdvisories ?? []),
                environment: try probe.environment.map { wire in
                    guard let environment = DeviceEnvironment(rawValue: wire.rawValue) else {
                        throw invalidOutputValue("hostReadiness.environment")
                    }
                    return environment
                },
                hostChecks: try (probe.hostChecks ?? []).map(readinessCheck),
                physicalDevices: try (probe.physicalDevices ?? []).map { wire in
                    guard !wire.deviceId.isEmpty else {
                        throw invalidOutputValue("hostReadiness.physicalDevices.deviceId")
                    }
                    return PhysicalDeviceReadiness(
                        deviceID: wire.deviceId,
                        name: wire.name,
                        checks: try wire.checks.map(readinessCheck)
                    )
                }
            )
        }
        let deterministicallyOrdered = probes.sorted {
            let lhsPlatform = $0.platform == .ios ? 0 : 1
            let rhsPlatform = $1.platform == .ios ? 0 : 1
            return (lhsPlatform, $0.adapterID) < (rhsPlatform, $1.adapterID)
        }
        guard Set(probes.map(\.adapterID)).count == probes.count,
              probes == deterministicallyOrdered,
              source.canUseTrail == probes.contains(where: { $0.status == .ready }),
              source.configurationRequired != true
              || (!probes.isEmpty && probes.allSatisfy { $0.status == .notConfigured })
        else {
            throw invalidOutputValue("hostReadiness.report")
        }
        return HostReadinessReport(
            canUseTrail: source.canUseTrail,
            configurationRequired: source.configurationRequired ?? false,
            probes: probes,
            pollExceptions: (source.pollExceptions ?? []).map { exception in
                ObservationPollException(
                    code: exception.code,
                    topics: exception.topics,
                    platforms: exception.platforms.map { platform in
                        switch platform {
                        case .ios: .ios
                        case .android: .android
                        }
                    },
                    intervalMilliseconds: exception.intervalMilliseconds,
                    reason: exception.reason
                )
            },
            metadata: try metadata(source.metadata)
        )
    }

    static func devicePrepare(
        _ source: Components.Schemas.DevicePrepareResponse
    ) throws -> DevicePrepareReceipt {
        DevicePrepareReceipt(
            deviceID: source.deviceId,
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceForget(
        _ source: Components.Schemas.DeviceForgetResponse
    ) throws -> DeviceForgetReceipt {
        DeviceForgetReceipt(
            deviceID: source.deviceId,
            metadata: try metadata(source.metadata)
        )
    }

    static func deviceDelete(
        _ source: Components.Schemas.DeviceDeleteResponse
    ) throws -> DeviceDeleteReceipt {
        DeviceDeleteReceipt(
            deviceID: source.deviceId,
            metadata: try metadata(source.metadata)
        )
    }

    static func sessionList(_ source: Components.Schemas.SessionListResponse) throws -> SessionList {
        try SessionList(
            sessions: source.sessions.map(session),
            metadata: metadata(source.metadata),
        )
    }

    static func probe(_ source: Components.Schemas.SessionProbeResponse) throws -> SessionProbeResult {
        try SessionProbeResult(
            session: session(source.session),
            released: source.released,
            roundTripMilliseconds: source.roundTripMilliseconds,
            deviceLock: source.deviceLock.map(deviceLock),
            metadata: metadata(source.metadata),
        )
    }

    static func deviceLock(_ source: Components.Schemas.DeviceLockState) -> DeviceLockState {
        switch source {
        case .locked: .locked
        case .unlocking: .unlocking
        case .unlocked: .unlocked
        }
    }

    static func devicePresentation(
        _ source: Components.Schemas.DevicePresentationResponse
    ) throws -> DevicePresentationResult {
        guard isCanonicalIdentifier(source.deviceId) else {
            throw invalidOutputValue("devicePresentation.deviceId")
        }
        return DevicePresentationResult(
            deviceID: source.deviceId,
            metadata: try metadata(source.metadata)
        )
    }

    static func toolCapabilities(
        _ source: Components.Schemas.ToolCapabilitiesResponse,
    ) throws -> ToolCapabilityReport {
        guard isCanonicalIdentifier(source.providerId),
              isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("toolCapabilities.identity")
        }

        var seen: Set<ToolCapabilityID> = []
        var capabilities: [ToolCapabilityAvailability] = []
        capabilities.reserveCapacity(source.capabilities.count)
        for capability in source.capabilities {
            guard let id = ToolCapabilityID(rawValue: capability.capabilityId.rawValue),
                  let status = ToolCapabilityStatus(rawValue: capability.status.rawValue),
                  seen.insert(id).inserted
            else {
                throw invalidOutputValue("toolCapabilities.capabilities")
            }
            let operations = try capability.operations.map(toolOperationAvailability)
            guard !operations.isEmpty,
                  operations.map(\.operationID) == operations.map(\.operationID).sorted(),
                  Set(operations.map(\.operationID)).count == operations.count
            else {
                throw invalidOutputValue("toolCapabilities.operations")
            }
            let operationStatuses = Set(operations.map(\.status))
            let aggregateStatus: ToolCapabilityStatus = if operationStatuses == [.ready] {
                .ready
            } else if operationStatuses == [.unavailable] {
                .unavailable
            } else {
                .degraded
            }
            guard status == aggregateStatus,
                  status == .ready || capability.diagnostic != nil
            else {
                throw invalidOutputValue("toolCapabilities.status")
            }
            capabilities.append(ToolCapabilityAvailability(
                capabilityID: id,
                status: status,
                operations: operations,
                diagnostic: capability.diagnostic.map(diagnostic),
            ))
        }
        guard capabilities.map(\.capabilityID.rawValue)
            == capabilities.map(\.capabilityID.rawValue).sorted()
        else {
            throw invalidOutputValue("toolCapabilities.order")
        }

        return try ToolCapabilityReport(
            providerID: source.providerId,
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            capabilities: capabilities,
            metadata: metadata(source.metadata),
        )
    }

    static func locationMutation(
        _ source: Components.Schemas.LocationMutationResponse,
    ) throws -> LocationMutationResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let mutation = LocationMutation(rawValue: source.mutation.rawValue),
              (source.latitude == nil) == (source.longitude == nil)
        else {
            throw invalidOutputValue("locationMutation")
        }
        let coordinates: LocationCoordinates?
        if let latitude = source.latitude, let longitude = source.longitude {
            guard mutation == .set else {
                throw invalidOutputValue("locationMutation.coordinates")
            }
            do {
                coordinates = try LocationCoordinates(
                    latitude: latitude,
                    longitude: longitude,
                )
            } catch {
                throw invalidOutputValue("locationMutation.coordinates")
            }
        } else {
            guard mutation == .clear else {
                throw invalidOutputValue("locationMutation.coordinates")
            }
            coordinates = nil
        }
        return try LocationMutationResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            mutation: mutation,
            coordinates: coordinates,
            metadata: metadata(source.metadata),
        )
    }

    static func appPermissions(
        _ source: Components.Schemas.AppPermissionsResponse,
    ) throws -> AppPermissionsResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("appPermissions.identity")
        }
        do {
            try PermissionContract.validate(bundleID: source.bundleId)
        } catch {
            throw invalidOutputValue("appPermissions.bundleId")
        }
        var seenCanonicalKinds: Set<PermissionKind> = []
        var seenNativeIdentifiers: Set<String> = []
        let permissions = try source.permissions.map { wire -> AppPermission in
            guard let kind = PermissionKind(rawValue: wire.kind.rawValue),
                  let status = PermissionStatus(rawValue: wire.status.rawValue),
                  wire.label == kind.label,
                  kind == .unknown || seenCanonicalKinds.insert(kind).inserted
            else {
                throw invalidOutputValue("appPermissions.permission")
            }
            let settable = try wire.settableStatuses.map { value in
                guard let status = PermissionStatus(rawValue: value.rawValue) else {
                    throw invalidOutputValue("appPermissions.settableStatus")
                }
                return status
            }
            guard Set(settable).count == settable.count,
                  wire.nativeIdentifiers == wire.nativeIdentifiers.sorted(),
                  Set(wire.nativeIdentifiers).count == wire.nativeIdentifiers.count,
                  wire.nativeIdentifiers.allSatisfy({
                      seenNativeIdentifiers.insert($0).inserted
                  })
            else {
                throw invalidOutputValue("appPermissions.permissionCatalog")
            }
            var impacts: [PermissionStatus: PermissionChangeImpact] = [:]
            for impact in wire.impacts {
                guard let target = PermissionStatus(rawValue: impact.status.rawValue),
                      let value = PermissionChangeImpact(rawValue: impact.impact.rawValue),
                      settable.contains(target),
                      impacts.updateValue(value, forKey: target) == nil
                else {
                    throw invalidOutputValue("appPermissions.impacts")
                }
            }
            guard kind != .unknown || (
                wire.nativeIdentifiers.count == 1
                    && settable.isEmpty
                    && impacts.isEmpty
            ) else {
                throw invalidOutputValue("appPermissions.unknownPermission")
            }
            return AppPermission(
                kind: kind,
                status: status,
                settableStatuses: settable,
                nativeIdentifiers: wire.nativeIdentifiers,
                impacts: impacts,
                note: wire.note,
            )
        }
        guard permissions == permissions.sorted(by: permissionPrecedes) else {
            throw invalidOutputValue("appPermissions.order")
        }
        return try AppPermissionsResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            bundleID: source.bundleId,
            permissions: permissions,
            note: source.note,
            metadata: metadata(source.metadata),
        )
    }

    private static func permissionPrecedes(_ lhs: AppPermission, _ rhs: AppPermission) -> Bool {
        if lhs.label != rhs.label { return lhs.label < rhs.label }
        if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
        return lhs.nativeIdentifiers.lexicographicallyPrecedes(rhs.nativeIdentifiers)
    }

    static func biometricPrompt(
        _ source: Components.Schemas.BiometricPromptResponse,
    ) throws -> BiometricPromptResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let modality = BiometricModality(rawValue: source.modality.rawValue),
              source.active == (modality != .none),
              source.active || source.anchor == nil
        else {
            throw invalidOutputValue("biometricPrompt")
        }
        let anchor = try source.anchor.map { value in
            guard value.x >= 0, value.y >= 0, value.width >= 0, value.height >= 0,
                  value.x + value.width <= 1.000_001,
                  value.y + value.height <= 1.000_001
            else {
                throw invalidOutputValue("biometricPrompt.anchor")
            }
            return NormalizedRect(
                x: value.x,
                y: value.y,
                width: value.width,
                height: value.height,
            )
        }
        return try BiometricPromptResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            active: source.active,
            modality: modality,
            anchor: anchor,
            purpose: source.purpose == .enrollment ? .enrollment : .authentication,
            metadata: metadata(source.metadata),
        )
    }

    static func biometricEnrollment(
        _ source: Components.Schemas.BiometricEnrollmentResponse,
    ) throws -> BiometricEnrollmentResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("biometricEnrollment")
        }
        return try BiometricEnrollmentResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            enrolled: source.enrolled,
            sensor: source.sensor.flatMap { BiometricModality(rawValue: $0.rawValue) },
            metadata: metadata(source.metadata),
        )
    }

    static func biometricMatch(
        _ source: Components.Schemas.BiometricMatchResponse,
    ) throws -> BiometricMatchResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let outcome = BiometricMatchOutcome(rawValue: source.outcome.rawValue)
        else {
            throw invalidOutputValue("biometricMatch")
        }
        return try BiometricMatchResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            outcome: outcome,
            metadata: metadata(source.metadata),
        )
    }

    static func clipboardRead(
        _ source: Components.Schemas.ClipboardReadResponse,
    ) throws -> ClipboardReadResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.text.utf8.count <= ClipboardContract.maximumUTF8Bytes
        else {
            throw invalidOutputValue("clipboardRead")
        }
        return try ClipboardReadResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            text: source.text,
            metadata: metadata(source.metadata),
        )
    }

    static func clipboardWrite(
        _ source: Components.Schemas.ClipboardWriteResponse,
    ) throws -> ClipboardWriteResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              (0 ... ClipboardContract.maximumUTF8Bytes).contains(source.byteCount)
        else {
            throw invalidOutputValue("clipboardWrite")
        }
        return try ClipboardWriteResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            byteCount: source.byteCount,
            metadata: metadata(source.metadata),
        )
    }

    static func logBackfill(
        _ source: Components.Schemas.LogBackfillResponse,
    ) throws -> LogBackfillResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let scope = LogBackfillScope(rawValue: source.scope.rawValue),
              (1 ... LogBackfillContract.maximumLimit).contains(source.limit),
              (1 ... LogBackfillContract.maximumLookbackSeconds).contains(
                  source.lookbackSeconds,
              ),
              source.entries.count <= source.limit,
              aggregateRawBytesAreBounded(source.entries),
              source.diagnostics.count <= LogBackfillContract.maximumDiagnostics,
              source.droppedLineCount >= 0,
              source.truncated == (source.droppedLineCount > 0),
              LogBackfillContract.isRequestCanonical(
                  scope: scope,
                  applicationID: source.applicationId,
              ),
              !source.metadata.correlationId.isEmpty
        else {
            throw invalidOutputValue("logBackfill.response")
        }

        return try LogBackfillResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            scope: scope,
            applicationID: source.applicationId,
            limit: source.limit,
            lookbackSeconds: source.lookbackSeconds,
            source: source.source.map { $0 == .javascript ? .javascript : .system },
            entries: source.entries.map(logEntry),
            truncated: source.truncated,
            droppedLineCount: source.droppedLineCount,
            diagnostics: source.diagnostics.map(logBackfillDiagnostic),
            coverageStart: source.coverageStart,
            metadata: metadata(source.metadata),
        )
    }

    static func logArchiveExport(
        _ source: Components.Schemas.LogArchiveExportResponse,
    ) throws -> LogArchiveExport {
        guard !source.path.isEmpty, source.bytes >= 0, source.durationMs >= 0,
              !source.metadata.correlationId.isEmpty
        else { throw invalidOutputValue("logArchiveExport.response") }
        return LogArchiveExport(
            path: source.path,
            bytes: source.bytes,
            durationMilliseconds: source.durationMs,
            metadata: try metadata(source.metadata),
        )
    }

    static func appDataSources(
        _ source: Components.Schemas.AppDataSourcesResponse,
    ) throws -> AppDataSourceList {
        guard source.sources.count <= 512,
              appDataTextIsBounded(source.note, maximumBytes: 4096)
        else { throw invalidOutputValue("appData.sources") }
        let generation = try appDataGeneration(source.generation)
        return try AppDataSourceList(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            applicationID: source.applicationId,
            sources: source.sources.map(appDataSource),
            note: source.note,
            truncated: source.truncated,
            metadata: metadata(source.metadata),
        )
    }

    static func appDataContent(
        _ source: Components.Schemas.AppDataContentResponse,
    ) throws -> AppDataContentResult {
        let kind = AppDataContentKind(rawValue: source.kind.rawValue)
        guard let kind,
              kind == .keyValue ? source.tables.isEmpty : source.groups.isEmpty,
              source.groups.count <= 256,
              source.tables.count <= 2048,
              source.groups.allSatisfy({ group in
                  group.name.utf8.count <= 1024
                      && group.entries.count <= 10000
                      && group.entries.allSatisfy { entry in
                          entry.key.utf8.count <= 1024 && entry.value.utf8.count <= 4096
                      }
              }),
              source.tables.allSatisfy({ $0.name.utf8.count <= 1024 && $0.rowCount >= 0 }),
              appDataTextIsBounded(source.note, maximumBytes: 4096)
        else { throw invalidOutputValue("appData.content") }
        return try AppDataContentResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: appDataGeneration(source.generation),
            applicationID: source.applicationId,
            sourceID: source.sourceId,
            kind: kind,
            groups: source.groups.map { group in
                AppDataGroup(
                    name: group.name,
                    entries: group.entries.map {
                        AppDataEntry(
                            key: $0.key,
                            value: $0.value,
                            type: $0._type,
                            truncated: $0.truncated,
                        )
                    },
                    truncated: group.truncated,
                )
            },
            tables: source.tables.map {
                AppDataTable(
                    name: $0.name, rowCount: $0.rowCount, rowCountIsLowerBound: $0.rowCountIsLowerBound,
                    isInternal: $0._internal,
                )
            },
            note: source.note,
            truncated: source.truncated,
            metadata: metadata(source.metadata),
        )
    }

    static func appDataTable(
        _ source: Components.Schemas.AppDataTableResponse,
    ) throws -> AppDataTableResult {
        guard source.offset >= 0,
              source.totalRows >= 0,
              source.columns.count <= 512,
              source.rows.count <= AppDataClientLimits.maximumPageLimit,
              source.rows.allSatisfy({ row in
                  row.count == source.columns.count
                      && row.allSatisfy { $0.utf8.count <= 4096 }
              }),
              source.columns.allSatisfy({ $0.utf8.count <= 1024 }),
              appDataTextIsBounded(source.note, maximumBytes: 4096)
        else { throw invalidOutputValue("appData.table") }
        return try AppDataTableResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: appDataGeneration(source.generation),
            applicationID: source.applicationId,
            sourceID: source.sourceId,
            table: source.table,
            columns: source.columns,
            rows: source.rows,
            totalRows: source.totalRows,
            totalRowsIsLowerBound: source.totalRowsIsLowerBound,
            offset: source.offset,
            truncated: source.truncated,
            note: source.note,
            metadata: metadata(source.metadata),
        )
    }

    private static func appDataSource(
        _ source: Components.Schemas.AppDataSource,
    ) throws -> AppDataSource {
        guard let kind = AppDataSourceKind(rawValue: source.kind.rawValue),
              !source.name.isEmpty,
              source.name.utf8.count <= 1024,
              !source.sourceId.isEmpty,
              source.sourceId.utf8.count <= 4096,
              !source.sourceId.hasPrefix("/"),
              source.sourceId.split(separator: "/", omittingEmptySubsequences: false)
              .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { throw invalidOutputValue("appData.source") }
        return AppDataSource(kind: kind, name: source.name, sourceID: source.sourceId)
    }

    private static func appDataGeneration(_ source: Int) throws -> UInt64 {
        guard let generation = UInt64(exactly: source), generation > 0 else {
            throw invalidOutputValue("appData.generation")
        }
        return generation
    }

    private static func appDataTextIsBounded(_ value: String?, maximumBytes: Int) -> Bool {
        (value?.utf8.count ?? 0) <= maximumBytes
    }

    static func accessibilityTree(
        _ source: Components.Schemas.AccessibilityTreeResponse,
    ) throws -> AccessibilityTreeResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.schemaVersion == 1,
              let detail = AccessibilityTreeDetail(rawValue: source.detail.rawValue),
              source.screen.width > 0,
              source.screen.height > 0,
              (0 ... AccessibilityLimits.maximumNodeCount).contains(source.elementCount)
        else {
            throw invalidOutputValue("accessibilityTree.response")
        }
        var count = 0
        let elements = try source.elements.map { try accessibilityTreeElement($0, depth: 0, count: &count) }
        guard count == source.elementCount else {
            throw invalidOutputValue("accessibilityTree.elementCount")
        }
        return try AccessibilityTreeResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            schemaVersion: source.schemaVersion,
            platform: source.platform.rawValue,
            applicationID: source.applicationId,
            detail: detail,
            screen: AccessibilityScreenSize(width: source.screen.width, height: source.screen.height),
            observedTraits: source.observedTraits,
            elementCount: source.elementCount,
            collapsedElements: source.collapsedElements,
            offscreenElements: source.offscreenElements,
            keyboardElements: source.keyboardElements,
            systemElements: source.systemElements,
            layers: source.layers?.compactMap { AccessibilityTreeLayer(rawValue: $0.rawValue) },
            filter: source.filter.map {
                AccessibilityTreeFilterSummary(
                    applicationID: $0.applicationId,
                    excludedElements: $0.excludedElements
                )
            },
            truncation: source.truncation?.rawValue,
            geometry: source.geometry.map(screenGeometry),
            elements: elements,
            metadata: metadata(source.metadata),
        )
    }

    private static func accessibilityTreeElement(
        _ source: Components.Schemas.AccessibilityTreeElement,
        depth: Int,
        count: inout Int,
    ) throws -> AccessibilityTreeElement {
        guard depth <= AccessibilityLimits.maximumDepth,
              let role = AccessibilityElementRole(rawValue: source.role.rawValue),
              source.readingOrder.map({ $0 >= 1 }) ?? true
        else {
            throw invalidOutputValue("accessibilityTree.element")
        }
        count += 1
        let children = try (source.children ?? []).map {
            try accessibilityTreeElement($0, depth: depth + 1, count: &count)
        }
        return AccessibilityTreeElement(
            id: source.id,
            role: role,
            label: source.label,
            value: source.value,
            hint: source.hint,
            placeholder: source.placeholder,
            roleDescription: source.roleDescription,
            identifier: source.identifier,
            frame: source.frame.map {
                AccessibilityNormalizedFrame(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            traits: source.traits ?? [],
            readingOrder: source.readingOrder,
            applicationID: source.applicationId,
            nativeRole: source.nativeRole,
            coveredBy: source.coveredBy,
            offscreen: source.offscreen?.rawValue,
            children: children
        )
    }

    static func accessibilityHitTest(
        _ source: Components.Schemas.AccessibilityHitTestResponse,
    ) throws -> AccessibilityHitTestResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("accessibilityHitTest.response")
        }
        return try AccessibilityHitTestResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            point: NormalizedPoint(x: source.point.x, y: source.point.y),
            geometry: screenGeometry(source.geometry),
            node: source.node.map(accessibilityNode),
            metadata: metadata(source.metadata),
        )
    }

    private static func accessibilityNode(
        _ source: Components.Schemas.AccessibilityNode,
    ) throws -> AccessibilityNode {
        guard source.index >= 0,
              (0 ... AccessibilityLimits.maximumDepth).contains(source.depth),
              source.parentIndex.map({ $0 >= 0 && $0 < source.index }) ?? true,
              !(source.secure && source.value != nil),
              source.checked == nil || source.checkable == true
        else {
            throw invalidOutputValue("accessibilityNode")
        }
        let traitsRaw: UInt64?
        if let raw = source.traitsRaw {
            guard let value = UInt64(exactly: raw) else {
                throw invalidOutputValue("accessibilityNode.traitsRaw")
            }
            traitsRaw = value
        } else {
            traitsRaw = nil
        }
        return try AccessibilityNode(
            index: source.index,
            parentIndex: source.parentIndex,
            depth: source.depth,
            role: source.role,
            subrole: source.subrole,
            label: source.label,
            identifier: source.identifier,
            value: source.value,
            help: source.help,
            placeholder: source.placeholder,
            roleDescription: source.roleDescription,
            frameInScreenPoints: source.frameInScreenPoints.map {
                try screenRect($0, requiresArea: false)
            },
            activationPointInScreenPoints: source.activationPointInScreenPoints.map {
                try screenPoint($0)
            },
            enabled: source.enabled,
            focused: source.focused,
            selected: source.selected,
            traitsRaw: traitsRaw,
            secure: source.secure,
            heading: source.heading,
            checkable: source.checkable,
            checked: source.checked,
        )
    }

    static func accessibilitySettings(
        _ source: Components.Schemas.AccessibilitySettingsResponse,
    ) throws -> AccessibilitySettingsResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let mode = AccessibilitySettingsReadMode(rawValue: source.mode.rawValue)
        else {
            throw invalidOutputValue("accessibilitySettings.response")
        }
        let catalog = try source.catalog.map(accessibilitySettingDescriptor)
        let settings = try source.settings.map(accessibilitySettingState)
        // The catalog is the device platform's: its settings only, in canonical order.
        let catalogKeys = catalog.map(\.key)
        let expectedKeys = mode == .fast ? catalogKeys.filter(\.isFastHostSetting) : catalogKeys
        guard !catalogKeys.isEmpty,
              AccessibilitySettingKey.isCanonical(catalogKeys),
              settings.map(\.key) == expectedKeys
        else {
            throw invalidOutputValue("accessibilitySettings.catalog")
        }
        let accepted = Dictionary(uniqueKeysWithValues: catalog.map { ($0.key, $0.acceptedValues) })
        guard settings.allSatisfy({ state in
            state.supported == (state.value != nil)
                && (state.value.map { accepted[state.key]?.contains($0) == true } ?? !state.supported)
                && (state.supported || state.reason != nil)
        }) else {
            throw invalidOutputValue("accessibilitySettings.state")
        }
        return try AccessibilitySettingsResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            mode: mode,
            catalog: catalog,
            settings: settings,
            metadata: metadata(source.metadata),
        )
    }

    static func accessibilitySettingMutation(
        _ source: Components.Schemas.AccessibilitySettingMutationResponse,
    ) throws -> AccessibilitySettingMutationResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("accessibilitySettingMutation.response")
        }
        let previous = try accessibilitySettingState(source.previous)
        let current = try accessibilitySettingState(source.current)
        guard previous.key == current.key,
              previous.supported,
              current.supported,
              current.value != nil
        else {
            throw invalidOutputValue("accessibilitySettingMutation.state")
        }
        return try AccessibilitySettingMutationResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            previous: previous,
            current: current,
            metadata: metadata(source.metadata),
        )
    }

    static func accessibilityServiceRestart(
        _ source: Components.Schemas.AccessibilityServiceRestartResponse,
    ) throws -> AccessibilityServiceRestartResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.elapsedMilliseconds >= 0
        else {
            throw invalidOutputValue("accessibilityServiceRestart.response")
        }
        return try AccessibilityServiceRestartResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            recovered: source.recovered,
            elapsedMilliseconds: source.elapsedMilliseconds,
            metadata: metadata(source.metadata),
        )
    }

    static func wireAccessibilitySettingState(
        _ source: AccessibilitySettingState,
    ) throws -> Components.Schemas.AccessibilitySettingState {
        guard let key = Components.Schemas.AccessibilitySettingKey(rawValue: source.key.rawValue)
        else { throw invalidOutputValue("accessibilitySetting.key") }
        return .init(
            key: key,
            value: source.value,
            supported: source.supported,
            reason: source.reason,
        )
    }

    private static func accessibilitySettingDescriptor(
        _ source: Components.Schemas.AccessibilitySettingDescriptor,
    ) throws -> AccessibilitySettingDescriptor {
        guard let key = AccessibilitySettingKey(rawValue: source.key.rawValue),
              let kind = AccessibilitySettingKind(rawValue: source.kind.rawValue),
              Set(source.acceptedValues).count == source.acceptedValues.count
        else { throw invalidOutputValue("accessibilitySettingDescriptor") }
        return AccessibilitySettingDescriptor(
            key: key,
            kind: kind,
            acceptedValues: source.acceptedValues,
            note: source.note,
        )
    }

    private static func accessibilitySettingState(
        _ source: Components.Schemas.AccessibilitySettingState,
    ) throws -> AccessibilitySettingState {
        guard let key = AccessibilitySettingKey(rawValue: source.key.rawValue),
              source.supported == (source.value != nil),
              source.supported || source.reason != nil
        else { throw invalidOutputValue("accessibilitySettingState") }
        return AccessibilitySettingState(
            key: key,
            value: source.value,
            supported: source.supported,
            reason: source.reason,
        )
    }

    static func networkConfiguration(
        _ source: Components.Schemas.NetworkProxyConfigurationResponse,
    ) throws -> NetworkProxyConfigurationResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              !source.proxy.isEmpty,
              !source.mechanism.isEmpty
        else {
            throw invalidOutputValue("network.configuration")
        }
        return try NetworkProxyConfigurationResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            proxy: source.proxy,
            mechanism: source.mechanism,
            caInstalled: source.caInstalled,
            requiresRelaunch: source.requiresRelaunch,
            metadata: metadata(source.metadata),
        )
    }

    static func networkClear(
        _ source: Components.Schemas.NetworkProxyClearResponse,
    ) throws -> NetworkProxyClearResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.cleared
        else {
            throw invalidOutputValue("network.clear")
        }
        return try NetworkProxyClearResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            cleared: source.cleared,
            metadata: metadata(source.metadata),
        )
    }

    static func networkProbe(
        _ source: Components.Schemas.NetworkProxyProbeResponse,
    ) throws -> NetworkProxyProbeResult {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.processId.map({ $0 > 0 }) ?? true,
              source.trafficId.map(isCanonicalIdentifier) ?? true,
              source.reason.map({ !$0.isEmpty }) ?? true,
              source.verified == (source.reason == nil)
        else {
            throw invalidOutputValue("network.probe")
        }
        return try NetworkProxyProbeResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            verified: source.verified,
            trafficID: source.trafficId,
            processID: source.processId,
            reason: source.reason,
            metadata: metadata(source.metadata),
        )
    }

    static func networkTrafficState(
        _ source: Components.Schemas.NetworkTrafficStateResponse,
    ) throws -> NetworkTrafficState {
        guard isCanonicalIdentifier(source.deviceId),
              let lifecycle = NetworkTrafficLifecycle(rawValue: source.lifecycle.rawValue),
              source.trafficId.map(isCanonicalIdentifier) ?? true,
              source.applicationId.map(isCanonicalIdentifier) ?? true,
              source.sessionId.map({ !$0.isEmpty }) ?? true,
              source.generation.map({ $0 > 0 }) ?? true,
              source.proxy.map({ !$0.isEmpty }) ?? true,
              source.mechanism.map({ !$0.isEmpty }) ?? true,
              source.openConnectionCount >= 0,
              source.reason.map({ !$0.isEmpty }) ?? true
        else {
            throw invalidOutputValue("network.captureState")
        }
        let generation: UInt64?
        if let sourceGeneration = source.generation {
            guard let value = UInt64(exactly: sourceGeneration) else {
                throw invalidWireInteger("network.captureState.generation")
            }
            generation = value
        } else {
            generation = nil
        }
        return try NetworkTrafficState(
            deviceID: source.deviceId,
            lifecycle: lifecycle,
            trafficID: source.trafficId,
            applicationID: source.applicationId,
            sessionID: source.sessionId,
            generation: generation,
            proxy: source.proxy,
            mechanism: source.mechanism,
            caInstalled: source.caInstalled,
            requiresRelaunch: source.requiresRelaunch,
            verified: source.verified,
            openConnectionCount: source.openConnectionCount,
            reason: source.reason,
            source: source.source.flatMap { NetworkTrafficSource(rawValue: $0.rawValue) },
            inspector: source.inspector.map {
                NetworkTrafficInspector(endpoint: $0.endpoint, targetID: $0.targetId, reactNativeVersion: $0.reactNativeVersion)
            },
            metadata: metadata(source.metadata),
        )
    }

    static func reactNativeStatus(
        _ source: Components.Schemas.ReactNativeStatusResponse,
    ) throws -> ReactNativeStatus {
        guard isCanonicalIdentifier(source.deviceId),
              let state = ReactNativeInspectionState(rawValue: source.state.rawValue)
        else {
            throw invalidOutputValue("reactNative.status")
        }
        return try ReactNativeStatus(
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            state: state,
            metro: source.metro,
            target: source.target.map { target in
                ReactNativeStatusTarget(
                    id: target.id,
                    deviceName: target.deviceName,
                    capabilities: ReactNativeTargetCapabilities(
                        supportsMultipleDebuggers: target.capabilities.supportsMultipleDebuggers,
                        nativePageReloads: target.capabilities.nativePageReloads
                    ),
                    reactNativeVersion: target.reactNativeVersion
                )
            },
            metadata: metadata(source.metadata)
        )
    }

    static func logEntry(
        _ source: Components.Schemas.LogEntry,
    ) throws -> LogEntry {
        guard let severity = LogSeverity(rawValue: source.severity.rawValue),
              !source.raw.isEmpty,
              source.raw.utf8.count <= LogBackfillContract.maximumRawLineBytes,
              source.message.utf8.count <= LogBackfillContract.maximumMessageBytes,
              stringIsBounded(
                  source.sourceTimestamp,
                  maximumBytes: LogBackfillContract.maximumSourceTimestampBytes,
              ),
              stringIsBounded(
                  source.sourceLevel,
                  maximumBytes: LogBackfillContract.maximumSourceLevelBytes,
              ),
              stringIsBounded(source.tag, maximumBytes: LogBackfillContract.maximumTagBytes),
              stringIsBounded(
                  source.process,
                  maximumBytes: LogBackfillContract.maximumProcessBytes,
              ),
              stringIsBounded(
                  source.subsystem,
                  maximumBytes: LogBackfillContract.maximumSubsystemBytes,
              ),
              stringIsBounded(
                  source.category,
                  maximumBytes: LogBackfillContract.maximumCategoryBytes,
              ),
              source.processId.map({ $0 >= 0 }) ?? true,
              source.threadId.map({ $0 >= 0 }) ?? true
        else {
            throw invalidOutputValue("logBackfill.entry")
        }

        return LogEntry(
            raw: source.raw,
            sourceTimestamp: source.sourceTimestamp,
            sourceLevel: source.sourceLevel,
            severity: severity,
            message: source.message,
            tag: source.tag,
            process: source.process,
            subsystem: source.subsystem,
            category: source.category,
            processID: source.processId,
            threadID: source.threadId,
            source: source.source.map { $0 == .javascript ? .javascript : .system } ?? .system,
            javascript: source.javascript.map {
                JavaScriptLogDetail(
                    consoleType: $0.consoleType,
                    isException: $0.isException,
                    stack: $0.stack.map {
                        JavaScriptStackFrame(
                            functionName: $0.functionName, url: $0.url, line: $0.line, column: $0.column,
                            isInternal: $0._internal ?? false
                        )
                    }
                )
            },
        )
    }

    static func performanceSample(
        _ source: Components.Schemas.PerformanceSampleResponse,
    ) throws -> PerformanceSample {
        guard isCanonicalIdentifier(source.deviceId),
              !source.sessionId.isEmpty,
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              source.applicationId.map({ !$0.isEmpty && $0.utf8.count <= 255 }) ?? true,
              source.selectedProcessId.map({ $0 > 0 }) ?? true,
              source.note.map({ !$0.isEmpty && $0.utf8.count <= 4096 }) ?? true,
              source.diagnostics?.allSatisfy(validDiagnostic) ?? true,
              let targetSource = PerformanceTargetSource(rawValue: source.targetSource.rawValue),
              !source.metadata.correlationId.isEmpty
        else {
            throw invalidOutputValue("performanceSample.response")
        }
        return try PerformanceSample(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            capturedAt: source.capturedAt,
            applicationID: source.applicationId,
            selectedProcessID: source.selectedProcessId,
            targetSource: targetSource,
            metrics: performanceMetrics(source.metrics),
            note: source.note,
            noteCode: source.noteCode?.rawValue,
            diagnostics: source.diagnostics?.map(diagnostic) ?? [],
            metadata: metadata(source.metadata),
        )
    }

    private static func performanceMetrics(_ source: Components.Schemas.PerformanceMetrics) throws -> PerformanceMetrics {
        func bytes(_ value: Int?, minimum: Int = 0) throws -> UInt64? {
            guard let value else { return nil }
            guard value >= minimum, let count = UInt64(exactly: value) else {
                throw invalidOutputValue("performanceSample.response")
            }
            return count
        }

        func validRate(_ value: Double?) -> Bool {
            value.map { $0.isFinite && $0 >= 0 && $0 < Double(Int64.max) } ?? true
        }

        func fits(_ part: Int?, in total: Int?) -> Bool {
            guard let part, let total else { return true }
            return part <= total
        }

        guard source.cpuPercent.map({ $0.isFinite && $0 >= 0 }) ?? true else {
            throw invalidOutputValue("performanceSample.response")
        }
        return try PerformanceMetrics(
            cpuPercent: source.cpuPercent,
            residentMemoryBytes: bytes(source.residentMemoryBytes, minimum: 1),
            memory: source.memory.map { memory in
                guard fits(memory.physicalFootprintBytes, in: memory.peakPhysicalFootprintBytes) else {
                    throw invalidOutputValue("performanceSample.response")
                }
                return try PerformanceMemoryMetrics(
                    physicalFootprintBytes: bytes(memory.physicalFootprintBytes, minimum: 1),
                    peakPhysicalFootprintBytes: bytes(memory.peakPhysicalFootprintBytes, minimum: 1),
                    virtualMemoryBytes: bytes(memory.virtualMemoryBytes, minimum: 1),
                    wiredMemoryBytes: bytes(memory.wiredMemoryBytes),
                    totalPSSBytes: bytes(memory.totalPSSBytes, minimum: 1),
                    javaHeapBytes: bytes(memory.javaHeapBytes),
                    nativeHeapBytes: bytes(memory.nativeHeapBytes),
                    graphicsBytes: bytes(memory.graphicsBytes),
                    codeBytes: bytes(memory.codeBytes),
                    stackBytes: bytes(memory.stackBytes),
                    systemBytes: bytes(memory.systemBytes)
                )
            },
            process: source.process.map { process in
                guard process.threadCount.map({ $0 > 0 }) ?? true,
                      process.runningThreadCount.map({ $0 >= 0 }) ?? true,
                      process.fileDescriptorCount.map({ $0 >= 0 }) ?? true,
                      fits(process.runningThreadCount, in: process.threadCount)
                else { throw invalidOutputValue("performanceSample.response") }
                return PerformanceProcessMetrics(
                    threadCount: process.threadCount,
                    runningThreadCount: process.runningThreadCount,
                    fileDescriptorCount: process.fileDescriptorCount
                )
            },
            diskIO: source.diskIo.map { disk in
                guard validRate(disk.readBytesPerSecond), validRate(disk.writtenBytesPerSecond) else {
                    throw invalidOutputValue("performanceSample.response")
                }
                return try PerformanceDiskIOMetrics(
                    readBytes: bytes(disk.readBytes),
                    writtenBytes: bytes(disk.writtenBytes),
                    readBytesPerSecond: disk.readBytesPerSecond,
                    writtenBytesPerSecond: disk.writtenBytesPerSecond
                )
            },
            network: source.network.map { network in
                guard validRate(network.receivedBytesPerSecond), validRate(network.sentBytesPerSecond),
                      network.openSocketCount.map({ $0 >= 0 }) ?? true,
                      network.establishedConnectionCount.map({ $0 >= 0 }) ?? true,
                      fits(network.establishedConnectionCount, in: network.openSocketCount)
                else { throw invalidOutputValue("performanceSample.response") }
                return PerformanceNetworkMetrics(
                    receivedBytesPerSecond: network.receivedBytesPerSecond,
                    sentBytesPerSecond: network.sentBytesPerSecond,
                    openSocketCount: network.openSocketCount,
                    establishedConnectionCount: network.establishedConnectionCount
                )
            },
            frames: source.frames.map { frames in
                let percentiles = [
                    frames.p50Milliseconds, frames.p90Milliseconds, frames.p95Milliseconds, frames.p99Milliseconds,
                ].compactMap { $0 }
                guard frames.jankPercent.map({ (0 ... 100).contains($0) }) ?? true,
                      frames.droppedFrameCount.map({ $0 >= 0 }) ?? true,
                      frames.totalFrameCount.map({ $0 > 0 }) ?? true,
                      fits(frames.droppedFrameCount, in: frames.totalFrameCount),
                      percentiles.allSatisfy({ $0.isFinite && $0 > 0 }),
                      percentiles == percentiles.sorted(),
                      frames.frameDeadlineMilliseconds.map({ $0.isFinite && $0 > 0 }) ?? true,
                      frames.refreshRateHz.map({ $0.isFinite && $0 > 0 }) ?? true
                else { throw invalidOutputValue("performanceSample.response") }
                return PerformanceFrameMetrics(
                    jankPercent: frames.jankPercent,
                    droppedFrameCount: frames.droppedFrameCount,
                    totalFrameCount: frames.totalFrameCount,
                    p50Milliseconds: frames.p50Milliseconds,
                    p90Milliseconds: frames.p90Milliseconds,
                    p95Milliseconds: frames.p95Milliseconds,
                    p99Milliseconds: frames.p99Milliseconds,
                    frameDeadlineMilliseconds: frames.frameDeadlineMilliseconds,
                    refreshRateHz: frames.refreshRateHz
                )
            },
            hang: source.hang.map { hang in
                guard let state = PerformanceHangState(rawValue: hang.state.rawValue),
                      hang.observedStallMilliseconds.map({ $0.isFinite && $0 >= 0 }) ?? true,
                      hang.reasonCode.map({ !$0.isEmpty && $0.utf8.count <= 256 }) ?? true
                else { throw invalidOutputValue("performanceSample.response") }
                return PerformanceHangMetrics(
                    state: state,
                    observedStallMilliseconds: hang.observedStallMilliseconds,
                    reasonCode: hang.reasonCode
                )
            }
        )
    }

    private static func validDiagnostic(_ source: Components.Schemas.SafeDiagnostic) -> Bool {
        !source.code.isEmpty && !source.message.isEmpty && (source.fields?.allSatisfy { !$0.key.isEmpty } ?? true)
    }

    private static func logBackfillDiagnostic(
        _ source: Components.Schemas.SafeDiagnostic,
    ) throws -> SafeDiagnostic {
        guard validDiagnostic(source) else {
            throw invalidOutputValue("logBackfill.diagnostic")
        }
        return diagnostic(source)
    }

    private static func stringIsBounded(_ value: String?, maximumBytes: Int) -> Bool {
        (value?.utf8.count ?? 0) <= maximumBytes
    }

    /// Caps the aggregate before mapping entries, without allowing a potentially hostile count
    /// accumulation to overflow. Individual `raw` values are checked separately by `logEntry`.
    private static func aggregateRawBytesAreBounded(
        _ entries: [Components.Schemas.LogEntry],
    ) -> Bool {
        var aggregate = 0
        for entry in entries {
            let rawBytes = entry.raw.utf8.count
            guard rawBytes <= LogBackfillContract.maximumAggregateRawBytes - aggregate else {
                return false
            }
            aggregate += rawBytes
        }
        return true
    }

    private static func toolOperationAvailability(
        _ source: Components.Schemas.ToolOperationAvailability,
    ) throws -> ToolOperationAvailability {
        guard isCanonicalIdentifier(source.operationId),
              let status = ToolCapabilityStatus(rawValue: source.status.rawValue),
              status == .ready || source.diagnostic != nil
        else {
            throw invalidOutputValue("toolCapabilities.operation")
        }
        return ToolOperationAvailability(
            operationID: source.operationId,
            status: status,
            diagnostic: source.diagnostic.map(diagnostic),
        )
    }

    static func networkFlowQuery(
        _ source: Components.Schemas.NetworkFlowQueryResponse
    ) throws -> NetworkFlowQueryResult {
        guard let operation = NetworkFlowQueryOperation(rawValue: source.operation.rawValue),
              source.droppedEventCount >= 0,
              source.flows.count <= 100,
              source.events.count <= 4,
              source.schemas.count <= 2
        else { throw invalidOutputValue("networkFlowQuery") }

        let flows = try source.flows.map { value in
            let kinds = try value.eventKinds.map { kind in
                guard let result = NetworkEventKind(rawValue: kind.rawValue) else {
                    throw invalidOutputValue("networkFlowQuery.eventKind")
                }
                return result
            }
            return NetworkFlowSummary(
                flowID: value.flowId,
                observedAt: value.observedAt,
                method: value.method,
                url: value.url,
                status: value.status,
                eventKinds: kinds
            )
        }
        let events = try source.events.map { value in
            guard let kind = NetworkEventKind(rawValue: value.kind.rawValue) else {
                throw invalidOutputValue("networkFlowQuery.event.kind")
            }
            return NetworkFlowEventDetail(
                kind: kind,
                observedAt: value.observedAt,
                monotonicNanoseconds: try wireUInt64(value.monotonicNanoseconds),
                method: value.method,
                url: value.url,
                status: value.status,
                statusText: value.statusText,
                body: try value.body.map { body in
                    try NetworkBodySummary(
                        byteCount: body.byteCount,
                        capturedByteCount: body.capturedByteCount,
                        truncated: body.truncated,
                        contentType: body.contentType
                    )
                },
                timing: try value.timing.map { timing in
                    try NetworkTiming(
                        totalMilliseconds: timing.totalMilliseconds,
                        phases: try timing.phases.map { phase in
                            guard let kind = NetworkTimingPhaseKind(rawValue: phase.kind.rawValue)
                            else { throw invalidOutputValue("networkFlowQuery.timing.kind") }
                            return try NetworkTimingPhase(
                                kind: kind,
                                startMilliseconds: phase.startMilliseconds,
                                durationMilliseconds: phase.durationMilliseconds
                            )
                        }
                    )
                },
                failureStage: value.failureStage.flatMap {
                    NetworkFailureStage(rawValue: $0.rawValue)
                },
                failureKind: value.failureKind.flatMap {
                    NetworkFailureKind(rawValue: $0.rawValue)
                },
                errorCode: value.errorCode,
                errorMessage: value.errorMessage
            )
        }
        let schemas = try source.schemas.map { value in
            guard value.schemaAvailable == false,
                  value.reason == .bodyNotRetained,
                  let direction = NetworkBodyDirection(rawValue: value.direction.rawValue)
            else { throw invalidOutputValue("networkFlowQuery.schema") }
            return NetworkBodySchemaSummary(direction: direction, contentType: value.contentType)
        }
        return NetworkFlowQueryResult(
            deviceID: source.deviceId,
            trafficID: source.trafficId,
            operation: operation,
            active: source.active,
            droppedEventCount: source.droppedEventCount,
            flows: flows,
            events: events,
            schemas: schemas,
            metadata: try metadata(source.metadata)
        )
    }

    static func scrollResult(
        _ source: Components.Schemas.ScrollResponse,
    ) throws -> ScrollResult {
        guard !source.deviceId.isEmpty, !source.applicationId.isEmpty else {
            throw invalidOutputValue("scroll")
        }
        return try ScrollResult(
            deviceID: source.deviceId,
            applicationID: source.applicationId,
            scroll: scrollOutcome(source.scroll),
            element: source.element.map(elementWaitOutcome),
            terminalSnapshot: source.terminalSnapshot.map(perceptionSnapshot),
            screenReader: source.screenReader.map(screenReaderState),
            metadata: metadata(source.metadata),
        )
    }

    static func wireScrollRequest(
        _ source: ScrollRequest,
        deviceID: String,
        clientKind: TrailClientKind,
        clientInstanceID: String,
        perceptionProjection: Components.Schemas.PerceptionProjection?,
    ) -> Components.Schemas.ScrollRequest {
        .init(
            deviceId: deviceID,
            clientKind: Components.Schemas.ClientKind(rawValue: clientKind.rawValue) ?? .unknown,
            clientInstanceId: clientInstanceID,
            applicationId: source.applicationID,
            until: source.until.map(wireElementWaitCondition),
            direction: Components.Schemas.ScrollDirection(rawValue: source.direction.rawValue),
            within: source.within.map { wireElementQuery($0) },
            maxSwipes: source.maxSwipes,
            timeoutMs: Int(source.timeoutMilliseconds),
            perceptionProjection: perceptionProjection,
            expectScreenReader: source.expectScreenReader.map(wireScreenReaderExpectation),
        )
    }

    static func synchronizationWaitResult(
        _ source: Components.Schemas.SynchronizationWaitResponse,
    ) throws -> SynchronizationWaitResult {
        try SynchronizationWaitResult(
            synchronization: synchronizationResult(source.result),
            metadata: metadata(source.metadata),
        )
    }

    static func protectedScreenResult(
        _ source: Components.Schemas.ProtectedScreenResponse
    ) throws -> ProtectedScreenResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0
        else {
            throw invalidOutputValue("protectedScreen.identity")
        }
        return ProtectedScreenResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            protectedScreen: try source.protectedScreen.map(protectedScreen),
            captureShowsProtectedScreens: source.captureShowsProtectedScreens ?? false,
            metadata: try metadata(source.metadata)
        )
    }

    static func protectedScreen(
        _ source: Components.Schemas.ProtectedScreen
    ) throws -> ProtectedScreen {
        let kind: ProtectedScreen.Kind = switch source.kind {
        case .lockScreen: .lockScreen
        case .credentialConfirmation: .credentialConfirmation
        case .biometricPrompt: .biometricPrompt
        case .application: .application
        }
        let credential: ProtectedScreen.Credential? = source.credential.map { credential in
            switch credential {
            case .pin: .pin
            case .password: .password
            case .pattern: .pattern
            case .swipe: .swipe
            }
        }
        // credential belongs to the kinds that ask for it and packageName to the others.
        if credential != nil, !kind.asksForCredential {
            throw invalidOutputValue("protectedScreen.credential")
        }
        if let packageName = source.packageName,
           kind.asksForCredential || packageName.isEmpty {
            throw invalidOutputValue("protectedScreen.packageName")
        }
        return ProtectedScreen(
            kind: kind,
            credential: credential,
            packageName: source.packageName,
            keyboardShown: source.keyboardShown ?? false
        )
    }

    static func captureResult(_ source: Components.Schemas.CaptureResponse) throws -> CaptureResult {
        CaptureResult(capture: try capture(source.capture), metadata: try metadata(source.metadata))
    }

    static func capture(_ source: Components.Schemas.Capture) throws -> Capture {
        guard source.deviceId.map(isCanonicalIdentifier) ?? true,
              !source.captureId.isEmpty,
              let kind = CaptureKind(rawValue: source.kind.rawValue),
              let phase = CapturePhase(rawValue: source.phase.rawValue)
        else {
            throw invalidOutputValue("capture.identity")
        }
        return Capture(
            captureID: source.captureId,
            kind: kind,
            name: source.name,
            title: source.title,
            formatVersion: source.formatVersion,
            writerVersion: source.writerVersion,
            deviceID: source.deviceId,
            deviceName: source.deviceName,
            deviceOS: source.deviceOs,
            applicationID: source.applicationId,
            applicationName: source.applicationName,
            applicationVersion: source.applicationVersion,
            phase: phase,
            createdAt: source.createdAt,
            path: source.path,
            foldable: source.foldable,
            hardwareModel: source.hardwareModel,
            preview: source.preview,
            thumbnail: source.thumbnail,
            previewLook: source.previewLook,
            frame: try source.frame.map { frame in
                CaptureFrame(
                    size: ScreenPixelSize(width: frame.size.width, height: frame.size.height),
                    screenRect: try screenRect(frame.screenRect, requiresArea: true),
                    cornerRadii: [
                        frame.cornerRadii.topLeft,
                        frame.cornerRadii.topRight,
                        frame.cornerRadii.bottomRight,
                        frame.cornerRadii.bottomLeft,
                    ],
                    contentRotation: frame.contentRotation,
                    layers: try frame.layers.map { layer in
                        CaptureFrame.Layer(
                            role: layer.role,
                            maskPolarity: layer.maskPolarity,
                            file: layer.file,
                            source: try screenRect(layer.source, requiresArea: false),
                            destination: try screenRect(layer.destination, requiresArea: false)
                        )
                    }
                )
            },
            image: try source.image.map { image in
                CaptureImage(
                    file: image.file,
                    width: image.width,
                    height: image.height,
                    geometry: try screenGeometry(image.geometry),
                    hingeAngleDegrees: image.hingeAngleDegrees,
                    view: image.view.map(captureView),
                    pageStop: image.pageStop,
                    pageCount: image.pageCount,
                    viewportHeight: image.viewportHeight,
                    fixedTopHeight: image.fixedTopHeight,
                    fixedBottomHeight: image.fixedBottomHeight
                )
            },
            video: try source.video.map { video in
                CaptureVideo(
                    endedAt: video.endedAt,
                    durationMilliseconds: video.durationMilliseconds,
                    timeline: video.timeline,
                    segments: video.segments.map {
                        CaptureSegment(
                            panel: $0.panel,
                            file: $0.file,
                            width: $0.width,
                            height: $0.height,
                            codec: $0.codec,
                            startMilliseconds: $0.startMilliseconds,
                            frames: $0.frames,
                            skippedFrames: $0.skippedFrames,
                            byteCount: $0.byteCount
                        )
                    },
                    sound: try captureVideoSound(video.sound),
                    captions: (video.captions ?? []).map {
                        CaptureCaption(
                            text: $0.text,
                            startMilliseconds: $0.startMilliseconds,
                            endMilliseconds: $0.endMilliseconds,
                            wholeEndMilliseconds: $0.wholeEndMilliseconds
                        )
                    },
                    interruptions: video.interruptions?.map {
                        CaptureInterruption(
                            startMilliseconds: $0.startMilliseconds,
                            durationMilliseconds: $0.durationMilliseconds,
                            code: $0.code.rawValue
                        )
                    },
                    stillStretches: video.stillStretches?.map {
                        CaptureStillStretch(startMilliseconds: $0.startMilliseconds, durationMilliseconds: $0.durationMilliseconds)
                    }
                )
            },
            exports: try source.exports?.map { receipt in
                guard let phase = CaptureExportStatus.Phase(rawValue: receipt.phase.rawValue),
                      let id = UUID(uuidString: receipt.exportId),
                      receipt.progress.map({ (0 ... 100).contains($0) && ($0 != 100 || phase == .completed) }) ?? true,
                      (phase == .completed) == (receipt.result != nil)
                else { throw invalidOutputValue("capture.exports") }
                let result = try receipt.result.map(captureExport)
                if let result {
                    guard result.captureID == source.captureId, result.kind == kind,
                          result.exportID.flatMap(UUID.init(uuidString:)) == id
                    else { throw invalidOutputValue("capture.exports.result") }
                }
                return CaptureExportStatus(
                    exportID: receipt.exportId,
                    phase: phase,
                    startedAt: receipt.startedAt,
                    progress: receipt.progress,
                    result: result
                )
            }
        )
    }

    static func captureVideoSound(_ source: Components.Schemas.CaptureVideoSound) throws -> CaptureVideoSound {
        switch source.state.rawValue {
        case "recorded":
            guard let track = source.track else { throw invalidOutputValue("captureVideo.sound.track") }
            return .recorded(CaptureAudioTrack(
                file: track.file,
                startMilliseconds: track.startMilliseconds,
                codec: track.codec,
                sampleRate: track.sampleRate,
                channels: track.channels,
                byteCount: track.byteCount,
                durationMilliseconds: track.durationMilliseconds,
                gaps: try track.gaps?.map {
                    guard $0.startMilliseconds >= 0, $0.durationMilliseconds > 0 else {
                        throw invalidOutputValue("captureVideo.sound.track.gaps")
                    }
                    return CaptureAudioGap(
                        startMilliseconds: $0.startMilliseconds,
                        durationMilliseconds: $0.durationMilliseconds
                    )
                },
                gapsTruncated: track.gapsTruncated
            ))
        case "off":
            return .off
        case "unavailable":
            guard let reason = source.reason else { throw invalidOutputValue("captureVideo.sound.reason") }
            return .unavailable(reason: reason.rawValue)
        default:
            throw invalidOutputValue("captureVideo.sound.state")
        }
    }

    static func captureView(_ source: Components.Schemas.CaptureView) -> CaptureView {
        CaptureView(
            ageMilliseconds: source.ageMilliseconds,
            hingeAngleDegrees: source.hingeAngleDegrees,
            rotation: source.rotation,
            foldTurnShare: source.foldTurnShare
        )
    }

    static func captureExport(_ source: Components.Schemas.CaptureExport) throws -> CaptureExport {
        guard let kind = CaptureKind(rawValue: source.kind.rawValue) else {
            throw invalidOutputValue("captureExport.kind")
        }
        return CaptureExport(
            captureID: source.captureId,
            kind: kind,
            path: source.path,
            width: source.width,
            height: source.height,
            byteCount: source.byteCount,
            codec: source.codec.flatMap { CaptureCodec(rawValue: $0.rawValue) },
            durationMilliseconds: source.durationMilliseconds,
            frames: source.frames,
            captions: source.captions,
            exportID: source.exportId
        )
    }

    static func deviceOrientationChange(
        _ source: Components.Schemas.DeviceOrientationChangeResponse
    ) throws -> DeviceOrientationChangeResult {
        guard isCanonicalIdentifier(source.deviceId),
              isCanonicalIdentifier(source.sessionId),
              let generation = UInt64(exactly: source.generation),
              generation > 0,
              let sequence = UInt64(exactly: source.sequence),
              sequence > 0,
              source.durationMilliseconds >= 0,
              let orientation = DevicePhysicalOrientation(rawValue: source.orientation.rawValue)
        else {
            throw invalidOutputValue("deviceOrientationChange.identity")
        }
        return DeviceOrientationChangeResult(
            deviceID: source.deviceId,
            sessionID: source.sessionId,
            generation: generation,
            sequence: sequence,
            orientation: orientation,
            durationMilliseconds: source.durationMilliseconds,
            metadata: try metadata(source.metadata)
        )
    }

    static func shutdown(
        _ source: Components.Schemas.ShutdownResponse,
    ) throws -> DaemonShutdownResult {
        try DaemonShutdownResult(
            accepted: source.accepted,
            daemonBootID: source.daemonBootId,
            metadata: metadata(source.metadata),
        )
    }

    static func wireElementWaitCondition(
        _ source: ElementWaitCondition,
    ) -> Components.Schemas.ElementWaitCondition {
        .init(
            query: wireElementQuery(source.query),
            until: Components.Schemas.ElementWaitUntil(rawValue: source.until.rawValue) ?? .appears,
            text: source.text,
        )
    }

    static func wireObservationReference(
        _ source: ObservationReference,
    ) -> Components.Schemas.ObservationReference {
        .init(
            snapshotId: source.snapshotID,
            deviceId: source.deviceID,
            applicationId: source.applicationID,
            sessionId: source.sessionID,
            generation: Int(source.generation),
            mutationSequence: Int(source.mutationSequence),
            semanticFingerprint: source.semanticFingerprint,
        )
    }

    static func wireVisualObservationReference(
        _ source: VisualObservationReference,
    ) -> Components.Schemas.VisualObservationReference {
        .init(
            deviceId: source.deviceID,
            sessionId: source.sessionID,
            generation: Int(source.generation),
            mutationSequence: Int(source.mutationSequence),
            epoch: Int(source.epoch),
            sequence: Int(source.sequence),
            fingerprint: source.fingerprint,
        )
    }

    private static func screenPoint(
        _ source: Components.Schemas.ScreenPoint,
    ) throws -> ScreenPoint {
        guard source.x.isFinite, source.y.isFinite else {
            throw invalidOutputValue("screenPoint")
        }
        return ScreenPoint(x: source.x, y: source.y)
    }
}
