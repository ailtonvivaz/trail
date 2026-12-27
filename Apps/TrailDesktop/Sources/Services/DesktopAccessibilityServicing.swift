import Foundation
import OSLog
import TrailClient
import TrailMirror

protocol DesktopAccessibilityServicing: Sendable {
    func accessibilityCapability(deviceID: String) async throws -> DesktopAccessibilityCapability
    /// The whole accessibility tree (`detail=full`): the current reading, then every change. The
    /// daemon reads it every `intervalMilliseconds` (clamped to 250...2000) while anyone observes
    /// it with the same parameters; the client reconnects and resubscribes on its own. `include`
    /// keeps the layers the lean default leaves out (keyboard, off screen, status bar).
    func observeAccessibilityTree(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error>
    /// One reading of the whole tree (`detail=full`), for a single question such as which node the
    /// screen reader's cursor is on. `include` as in `observeAccessibilityTree`.
    func captureAccessibilityObservation(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> DesktopAccessibilityObservation
    func accessibilitySettings(deviceID: String) async throws -> DesktopAccessibilitySettings
    /// The device's settings as the daemon follows them (`accessibilitySettings` observation
    /// topic, full read). A failed reading is a `.failure` element, not the end.
    func observeAccessibilitySettings(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error>
    func applyAccessibilitySetting(
        deviceID: String,
        key: DesktopAccessibilitySettingKey,
        value: String
    ) async throws -> DesktopAccessibilitySettingMutation
    func restoreAccessibilitySettings(
        deviceID: String,
        settings: DesktopAccessibilitySettings
    ) async throws -> DesktopAccessibilitySettings
    /// Restarts a physical iPhone's accessibility service that stopped answering (D-AX-4). Needs the
    /// person's yes: without `TrailCallConfirmation` it fails `confirmation_required`, nothing restarted.
    /// `true` when the service answered again.
    func restartAccessibilityService(deviceID: String) async throws -> Bool
}

/// One reading of an accessibility tree observation: the tree, or why there is none right now.
enum DesktopAccessibilityReading: Sendable {
    case available(DesktopAccessibilityObservation)
    case unavailable(PresentationError)
}

extension DesktopAccessibilityServicing {
    /// Finite fallback for services without the observation channel: one reading, then the end.
    /// Never add a timer here: the daemon owns the cadence.
    func observeAccessibilitySettings(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error> {
        let service = self
        return AsyncThrowingStream { continuation in
            let read = Task {
                do {
                    let settings = try await service.accessibilitySettings(deviceID: deviceID)
                    continuation.yield(.value(.success(settings)))
                } catch is CancellationError {
                    DesktopLog.tools.debug("Finite accessibility settings read cancelled")
                } catch {
                    DesktopLog.tools.debug(
                        "Finite accessibility settings read failed code=\(error: error)"
                    )
                    continuation.yield(.value(.failure(error)))
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in read.cancel() }
        }
    }
}

extension TrailDesktopService: DesktopAccessibilityServicing {
    func accessibilityCapability(deviceID: String) async throws -> DesktopAccessibilityCapability {
        let report = try await client.toolCapabilities(deviceID: deviceID)
        guard let capability = report.capabilities.first(where: { $0.capabilityID == .accessibility }) else {
            let missing = DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "accessibility_capability_missing",
                    message: "The selected provider did not report Accessibility."
                )
            )
            return DesktopAccessibilityCapability(
                tree: missing,
                hitTest: missing,
                settingsRead: missing,
                settingsSet: missing,
                settingsRestore: missing
            )
        }
        return DesktopAccessibilityCapability(
            tree: Self.accessibilityOperation("tree", in: capability),
            hitTest: Self.accessibilityOperation("hitTest", in: capability),
            settingsRead: Self.accessibilityOperation("settings.read", in: capability),
            settingsSet: Self.accessibilityOperation("settings.set", in: capability),
            settingsRestore: Self.accessibilityOperation("settings.restore", in: capability)
        )
    }

    func observeAccessibilityTree(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>,
        intervalMilliseconds: Int
    ) async -> AsyncThrowingStream<DesktopObserved<DesktopAccessibilityReading>, any Error> {
        // The inspector shows the whole hierarchy and every platform name: detail=full. The
        // layers are the filter menu's: lean by default, as in the CLI and MCP.
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AccessibilityTreeResult>>.accessibilityTree(
                deviceID: deviceID,
                detail: .full,
                include: include,
                intervalMilliseconds: intervalMilliseconds
            )),
            topic: "accessibilityTree"
        ) { reading in
            switch reading {
            case let .available(result): Self.accessibilityReading(result)
            case let .unavailable(error): .unavailable(PresentationError.map(error))
            }
        }
    }

    func captureAccessibilityObservation(
        deviceID: String,
        include: Set<AccessibilityTreeLayer>
    ) async throws -> DesktopAccessibilityObservation {
        let result = try await client.captureAccessibilityTree(
            deviceID: deviceID,
            detail: .full,
            include: include
        )
        try Task.checkCancellation()
        switch Self.accessibilityReading(result) {
        case let .available(observation): return observation
        case let .unavailable(error): throw error
        }
    }

    static func accessibilityReading(_ result: AccessibilityTreeResult) -> DesktopAccessibilityReading {
        guard let geometry = result.geometry else {
            DesktopLog.tools.debug("A full accessibility tree came without screen geometry")
            return .unavailable(PresentationError.map(TrailClientError(
                code: .protocolMismatch,
                message: "A full accessibility tree came without screen geometry."
            )))
        }
        return .available(DesktopAccessibilityObservation(
            id: UUID(),
            sessionID: result.sessionID,
            generation: result.generation,
            capturedAt: .now,
            geometry: MirrorScreenGeometry(geometry),
            nodes: Self.accessibilityNodes(result, geometry: geometry)
        ))
    }

    /// Flattens the canonical tree back into the inspector's pre-order rows. Frames go back to
    /// screen points through the viewport; a trait reads `nil` (not observed) unless the document
    /// lists it in `observedTraits`.
    static func accessibilityNodes(
        _ result: AccessibilityTreeResult,
        geometry: ScreenGeometry
    ) -> [DesktopAccessibilityNode] {
        let viewport = geometry.viewportInScreenPoints
        let observed = Set(result.observedTraits)
        let isIOS = result.platform == "ios"
        var rows: [DesktopAccessibilityNode] = []

        func flag(_ name: String, in traits: [String]) -> Bool? {
            observed.contains(name) ? traits.contains(name) : nil
        }
        func visit(_ element: AccessibilityTreeElement, parentIndex: Int?, depth: Int) {
            let index = Int(element.id.dropFirst()) ?? rows.count
            let native = element.nativeRole?.split(separator: "/", maxSplits: 1).map(String.init) ?? []
            let checkable = flag("checkable", in: element.traits)
            rows.append(DesktopAccessibilityNode(
                index: index,
                parentIndex: parentIndex,
                depth: depth,
                role: isIOS ? native.first ?? element.role.rawValue : element.nativeRole ?? element.role.rawValue,
                canonicalRole: element.role,
                subrole: isIOS && native.count > 1 ? native[1] : nil,
                label: element.label,
                identifier: element.identifier,
                value: element.value,
                help: element.hint,
                placeholder: element.placeholder,
                roleDescription: element.roleDescription,
                frame: element.frame.map {
                    CGRect(
                        x: viewport.x + $0.x * viewport.width,
                        y: viewport.y + $0.y * viewport.height,
                        width: $0.width * viewport.width,
                        height: $0.height * viewport.height
                    )
                },
                enabled: flag("disabled", in: element.traits).map { !$0 },
                focused: flag("focused", in: element.traits),
                selected: flag("selected", in: element.traits),
                heading: flag("heading", in: element.traits),
                checkable: checkable,
                checked: checkable == true ? flag("checked", in: element.traits) : nil,
                traitsRaw: isIOS ? DesktopIOSAccessibilityTraits.rawValue(canonicalNames: element.traits) : nil,
                secure: element.traits.contains("secure")
            ))
            element.children.forEach { visit($0, parentIndex: index, depth: depth + 1) }
        }
        result.elements.forEach { visit($0, parentIndex: nil, depth: 0) }
        return rows
    }

    func accessibilitySettings(deviceID: String) async throws -> DesktopAccessibilitySettings {
        Self.accessibilitySettings(try await client.accessibilitySettings(deviceID: deviceID, mode: .full))
    }

    func observeAccessibilitySettings(
        deviceID: String
    ) async -> AsyncThrowingStream<DesktopObserved<Result<DesktopAccessibilitySettings, any Error>>, any Error> {
        Self.desktopObservation(
            client.observe(TrailObservationTopic<TrailObservedReading<AccessibilitySettingsResult>>.accessibilitySettings(
                deviceID: deviceID,
                mode: .full
            )),
            topic: "accessibilitySettings"
        ) { reading in
            reading.desktopToolResult { Self.accessibilitySettings($0) }
        }
    }

    func applyAccessibilitySetting(
        deviceID: String,
        key: DesktopAccessibilitySettingKey,
        value: String
    ) async throws -> DesktopAccessibilitySettingMutation {
        let result = try await client.applyAccessibilitySetting(
            deviceID: deviceID,
            key: Self.accessibilitySettingKey(key),
            value: value
        )
        return DesktopAccessibilitySettingMutation(
            previous: Self.accessibilitySettingState(result.previous),
            current: Self.accessibilitySettingState(result.current)
        )
    }

    func restoreAccessibilitySettings(
        deviceID: String,
        settings: DesktopAccessibilitySettings
    ) async throws -> DesktopAccessibilitySettings {
        let result = try await client.restoreAccessibilitySettings(
            deviceID: deviceID,
            settings: settings.settings.map(Self.accessibilitySettingState)
        )
        return Self.accessibilitySettings(result)
    }

    func restartAccessibilityService(deviceID: String) async throws -> Bool {
        try await client.restartAccessibilityService(deviceID: deviceID).recovered
    }

    private static func accessibilityOperation(
        _ operationID: String,
        in capability: ToolCapabilityAvailability
    ) -> DesktopToolOperationAvailability {
        guard let operation = capability.operations.first(where: { $0.operationID == operationID }) else {
            return DesktopToolOperationAvailability(
                status: .unavailable,
                diagnostic: DesktopToolDiagnostic(
                    code: "accessibility_\(operationID)_missing",
                    message: "The selected provider did not report a required Accessibility operation."
                )
            )
        }
        let status: DesktopToolOperationStatus = switch operation.status {
        case .ready: .ready
        case .degraded: .degraded
        case .unavailable: .unavailable
        }
        let diagnostic = operation.diagnostic ?? capability.diagnostic
        return DesktopToolOperationAvailability(
            status: status,
            diagnostic: diagnostic.map { DesktopToolDiagnostic(code: $0.code, message: $0.message) }
        )
    }

    static func accessibilityNode(_ node: AccessibilityNode) -> DesktopAccessibilityNode {
        DesktopAccessibilityNode(
            index: node.index,
            parentIndex: node.parentIndex,
            depth: node.depth,
            role: node.role,
            subrole: node.subrole,
            label: node.label,
            identifier: node.identifier,
            value: node.secure ? nil : node.value,
            help: node.help,
            placeholder: node.placeholder,
            roleDescription: node.roleDescription,
            frame: node.frameInScreenPoints.map {
                CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            },
            enabled: node.enabled,
            focused: node.focused,
            selected: node.selected,
            heading: node.heading,
            checkable: node.checkable,
            checked: node.checked,
            traitsRaw: node.traitsRaw,
            secure: node.secure
        )
    }

    static func accessibilitySettings(_ result: AccessibilitySettingsResult) -> DesktopAccessibilitySettings {
        DesktopAccessibilitySettings(
            sessionID: result.sessionID,
            generation: result.generation,
            catalog: result.catalog.map {
                DesktopAccessibilitySettingDescriptor(
                    key: desktopAccessibilitySettingKey($0.key),
                    kind: $0.kind == .toggle ? .toggle : .choice,
                    acceptedValues: $0.acceptedValues,
                    note: $0.note
                )
            },
            settings: result.settings.map(accessibilitySettingState)
        )
    }

    private static func accessibilitySettingState(
        _ state: AccessibilitySettingState
    ) -> DesktopAccessibilitySettingState {
        DesktopAccessibilitySettingState(
            key: desktopAccessibilitySettingKey(state.key),
            value: state.value,
            supported: state.supported,
            reasonCode: state.reason
        )
    }

    private static func accessibilitySettingState(
        _ state: DesktopAccessibilitySettingState
    ) -> AccessibilitySettingState {
        AccessibilitySettingState(
            key: accessibilitySettingKey(state.key),
            value: state.value,
            supported: state.supported,
            reason: state.reasonCode
        )
    }

    private static func desktopAccessibilitySettingKey(
        _ key: AccessibilitySettingKey
    ) -> DesktopAccessibilitySettingKey {
        switch key {
        case .appearance: .appearance
        case .textSize: .textSize
        case .displaySize: .displaySize
        case .boldText: .boldText
        case .increaseContrast: .increaseContrast
        case .reduceMotion: .reduceMotion
        case .reduceTransparency: .reduceTransparency
        case .buttonShapes: .buttonShapes
        case .invertColors: .invertColors
        case .colorFilter: .colorFilter
        }
    }

    private static func accessibilitySettingKey(
        _ key: DesktopAccessibilitySettingKey
    ) -> AccessibilitySettingKey {
        switch key {
        case .appearance: .appearance
        case .textSize: .textSize
        case .displaySize: .displaySize
        case .boldText: .boldText
        case .increaseContrast: .increaseContrast
        case .reduceMotion: .reduceMotion
        case .reduceTransparency: .reduceTransparency
        case .buttonShapes: .buttonShapes
        case .invertColors: .invertColors
        case .colorFilter: .colorFilter
        }
    }
}
