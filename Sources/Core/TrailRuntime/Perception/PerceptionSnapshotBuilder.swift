enum PerceptionSnapshotBuilder {
    static func build(
        observation: PlatformPerceptionObservation,
        request: PerceptionRequest,
        snapshotID: String,
        deviceID: DeviceID,
        sessionID: String,
        generation: UInt64,
        mutationSequence: UInt64,
        capturedAtMonotonicNanoseconds: UInt64
    ) throws -> PerceptionSnapshot {
        guard observation.applicationID == request.applicationID else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Perception returned a different application identifier."
            )
        }
        guard !snapshotID.isEmpty, !sessionID.isEmpty, generation > 0 else {
            throw TrailError(
                code: .internal,
                message: "Perception provenance is incomplete."
            )
        }
        guard !observation.nodes.isEmpty else {
            throw TrailError(
                code: .capabilityUnavailable,
                message: "Perception returned no application nodes."
            )
        }
        guard observation.nodes.count <= PerceptionLimits.maximumNodes else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Perception exceeded the canonical node limit."
            )
        }
        if observation.truncated {
            guard let reason = normalized(observation.truncationReason),
                  reason.lengthOfBytes(using: .utf8) <= PerceptionLimits.maximumTextBytes
            else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "Truncated perception must include a bounded reason."
                )
            }
        } else if normalized(observation.truncationReason) != nil {
            throw TrailError(
                code: .protocolMismatch,
                message: "Complete perception cannot include a truncation reason."
            )
        }

        var openPreorderPath: [Int] = []
        openPreorderPath.reserveCapacity(observation.nodes.count)
        var elements: [PerceptionElement] = []
        elements.reserveCapacity(observation.nodes.count)
        var identityContext = StableIdentityContext(observation: observation)
        var stableIDs: [Int: String] = [:]

        for (expectedIndex, node) in observation.nodes.enumerated() {
            guard node.index == expectedIndex else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "Perception nodes must use contiguous preorder indices."
                )
            }
            let depth: Int
            if expectedIndex == 0 {
                guard node.parentIndex == nil else {
                    throw TrailError(
                        code: .protocolMismatch,
                        message: "The first perception node must be the root."
                    )
                }
                depth = 0
                openPreorderPath.append(expectedIndex)
            } else {
                guard let parent = node.parentIndex, parent >= 0, parent < expectedIndex else {
                    throw TrailError(
                        code: .protocolMismatch,
                        message: "Perception parents must precede their children."
                    )
                }
                guard let parentDepth = openPreorderPath.lastIndex(of: parent) else {
                    throw TrailError(
                        code: .protocolMismatch,
                        message: "Perception nodes must be emitted in depth-first preorder."
                    )
                }
                depth = parentDepth + 1
                openPreorderPath.removeSubrange((parentDepth + 1)...)
                openPreorderPath.append(expectedIndex)
            }
            try validate(node)
            let parentStableID = node.parentIndex.flatMap { stableIDs[$0] }
            let stableID = identityContext.stableID(
                for: node,
                parentStableID: parentStableID
            )
            stableIDs[node.index] = stableID
            elements.append(
                PerceptionElement(node: node, depth: depth, stableID: stableID)
            )
        }

        let semanticFingerprint = SemanticFingerprint.snapshot(
            applicationID: observation.applicationID,
            geometry: observation.geometry,
            elements: elements
        )

        return PerceptionSnapshot(
            snapshotID: snapshotID,
            deviceID: deviceID,
            applicationID: observation.applicationID,
            geometry: observation.geometry,
            quality: observation.truncated ? .truncated : .complete,
            truncated: observation.truncated,
            truncationReason: normalized(observation.truncationReason),
            keyboardVisible: observation.keyboardVisible,
            readiness: PerceptionReadinessClassifier.readiness(of: elements, geometry: observation.geometry),
            elements: elements,
            sessionID: sessionID,
            generation: generation,
            mutationSequence: mutationSequence,
            capturedAtMonotonicNanoseconds: capturedAtMonotonicNanoseconds,
            semanticFingerprint: semanticFingerprint
        )
    }

    private static func validate(_ node: PlatformPerceptionNode) throws {
        guard let platformRole = normalized(node.platformRole),
              platformRole.lengthOfBytes(using: .utf8) <= PerceptionLimits.maximumPlatformRoleBytes
        else {
            throw TrailError(
                code: .protocolMismatch,
                message: "Perception platform roles must be bounded and non-empty."
            )
        }
        for text in [
            node.accessibilityIdentifier,
            node.label,
            node.title,
            node.value,
            node.placeholder,
        ] {
            guard let text else { continue }
            guard text.lengthOfBytes(using: .utf8) <= PerceptionLimits.maximumTextBytes else {
                throw TrailError(
                    code: .protocolMismatch,
                    message: "Perception text exceeded the per-field limit."
                )
            }
        }
    }

    private static func normalized(_ text: String?) -> String? {
        guard let text else { return nil }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }
}
