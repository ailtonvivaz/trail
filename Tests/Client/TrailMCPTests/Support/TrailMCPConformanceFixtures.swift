import TrailClient

/// Fixtures with every optional field populated, so a schema that forgets a model field
/// fails the conformance tests instead of failing a real client.
enum TrailMCPConformanceFixtures {
    static let fullGeometry = ScreenGeometry(
        viewportInScreenPoints: .init(x: 0, y: 0, width: 390, height: 844),
        pixelSize: .init(width: 1170, height: 2532),
        scale: 3,
        orientation: .portrait,
        devicePhysicalOrientation: .portrait,
        display: ScreenDisplay(
            identifier: 1,
            panelCount: 2,
            posture: .unfolded,
            nativePixelSize: .init(width: 2532, height: 1170),
            contentRotation: 1
        ),
        cornerRadii: ScreenCornerRadii(topLeft: 95, topRight: 96, bottomRight: 97, bottomLeft: 98)
    )

    static let fullAccessibilityNode = AccessibilityNode(
        index: 1,
        parentIndex: 0,
        depth: 1,
        role: "AXButton",
        subrole: "AXToggle",
        label: "Sign in",
        identifier: "sign-in",
        value: "on",
        help: "Signs the user in",
        placeholder: "Email",
        roleDescription: "button",
        frameInScreenPoints: .init(x: 10, y: 20, width: 100, height: 44),
        enabled: true,
        focused: true,
        selected: false,
        traitsRaw: 8,
        secure: true
    )

    static let metadata = ResponseMetadata(
        protocolVersion: .current,
        correlationID: "conformance-correlation"
    )

    static func fullPerceptionSnapshot(
        deviceID: String = "ios-simulator:conformance",
        applicationID: String = "com.example.Sample"
    ) -> PerceptionSnapshot {
        PerceptionSnapshot(
            snapshotID: "snapshot-conformance",
            projection: .agent,
            deviceID: deviceID,
            applicationID: applicationID,
            geometry: fullGeometry,
            quality: .truncated,
            truncated: true,
            truncationReason: "element_limit",
            omittedElementCount: 12,
            elements: [
                PerceptionElement(
                    elementID: "element-1",
                    stableID: "stable-1",
                    // The agent projection is flat: no parent links, depth zero.
                    index: 1,
                    depth: 0,
                    role: .textField,
                    platformRole: "XCUIElementTypeTextField",
                    accessibilityIdentifier: "email",
                    label: "Email",
                    title: "Email address",
                    value: "ada@example.test",
                    placeholder: "Email",
                    frameInScreenPoints: .init(x: 10, y: 20, width: 100, height: 44),
                    enabled: true,
                    focused: true,
                    selected: false
                )
            ],
            sessionID: "session-conformance",
            generation: 4,
            mutationSequence: 7,
            capturedAtMonotonicNanoseconds: 20,
            semanticFingerprint: String(repeating: "b", count: 64),
            metadata: metadata
        )
    }

    static func fullSynchronizationResult(
        deviceID: String = "ios-simulator:conformance",
        applicationID: String = "com.example.Sample"
    ) -> SynchronizationResult {
        let snapshot = fullPerceptionSnapshot(deviceID: deviceID, applicationID: applicationID)
        let visual = VisualObservationReference(
            deviceID: deviceID,
            sessionID: "session-conformance",
            generation: 4,
            mutationSequence: 7,
            epoch: 2,
            sequence: 5,
            fingerprint: String(repeating: "c", count: 64)
        )
        return SynchronizationResult(
            mode: .settled,
            signal: .semanticAndVisual,
            terminal: .timedOut,
            changed: true,
            observationCount: 3,
            baseline: snapshot.reference,
            terminalSnapshot: snapshot,
            visualBaseline: visual,
            terminalVisualObservation: visual,
            timing: SynchronizationTiming(
                firstChangeNanoseconds: 10,
                settleNanoseconds: 20,
                totalNanoseconds: 30
            ),
            failureCode: .timeout
        )
    }
}
