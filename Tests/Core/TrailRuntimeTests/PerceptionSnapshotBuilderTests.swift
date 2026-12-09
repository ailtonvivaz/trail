import Testing
@testable import TrailRuntime

struct PerceptionSnapshotBuilderTests {
    @Test("Builder assigns snapshot-scoped node identity and preserves duplicate identifiers")
    func canonicalSnapshot() throws {
        let observation = try Self.observation(nodes: [
            Self.node(index: 0, parent: nil, role: .application, platformRole: "Application"),
            Self.node(
                index: 1,
                parent: 0,
                role: .button,
                platformRole: "Button",
                identifier: "duplicated",
                label: "Continuar 🚀"
            ),
            Self.node(
                index: 2,
                parent: 0,
                role: .button,
                platformRole: "Button",
                identifier: "duplicated",
                label: "Cancelar"
            ),
            Self.node(index: 3, parent: 2, role: .text, platformRole: "StaticText"),
        ])
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let snapshot = try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: request,
            snapshotID: "snapshot-1",
            deviceID: try Self.deviceID(),
            sessionID: "session-1",
            generation: 2,
            mutationSequence: 3,
            capturedAtMonotonicNanoseconds: 100
        )

        #expect(snapshot.snapshotID == "snapshot-1")
        #expect(snapshot.elements.map(\.elementID) == ["node-0", "node-1", "node-2", "node-3"])
        #expect(snapshot.elements.map(\.parentElementID) == [nil, "node-0", "node-0", "node-2"])
        #expect(snapshot.elements.map(\.depth) == [0, 1, 1, 2])
        #expect(snapshot.elements[1].accessibilityIdentifier == "duplicated")
        #expect(snapshot.elements[2].accessibilityIdentifier == "duplicated")
        #expect(snapshot.elements[1].label == "Continuar 🚀")
        #expect(snapshot.quality == .complete)
    }

    @Test("Parents must precede children and indices must be contiguous")
    func hierarchyValidation() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let invalidCases = try [
            Self.observation(nodes: [
                Self.node(index: 1, parent: nil, role: .application, platformRole: "Application"),
            ]),
            Self.observation(nodes: [
                Self.node(index: 0, parent: nil, role: .application, platformRole: "Application"),
                Self.node(index: 1, parent: 1, role: .button, platformRole: "Button"),
            ]),
            Self.observation(nodes: [
                Self.node(index: 0, parent: nil, role: .application, platformRole: "Application"),
                Self.node(index: 1, parent: 0, role: .button, platformRole: "Button"),
                Self.node(index: 2, parent: 0, role: .button, platformRole: "Button"),
                Self.node(index: 3, parent: 1, role: .text, platformRole: "StaticText"),
            ]),
        ]
        for observation in invalidCases {
            #expect(throws: TrailError.self) {
                try PerceptionSnapshotBuilder.build(
                    observation: observation,
                    request: request,
                    snapshotID: "snapshot",
                    deviceID: try Self.deviceID(),
                    sessionID: "session",
                    generation: 1,
                    mutationSequence: 0,
                    capturedAtMonotonicNanoseconds: 1
                )
            }
        }
    }

    @Test("Truncation and bounded text are validated")
    func payloadValidation() throws {
        let request = try PerceptionRequest(applicationID: "app.vivaz.sample")
        let missingReason = try Self.observation(
            nodes: [Self.node(index: 0, parent: nil, role: .application, platformRole: "Application")],
            truncated: true
        )
        #expect(throws: TrailError.self) {
            try PerceptionSnapshotBuilder.build(
                observation: missingReason,
                request: request,
                snapshotID: "snapshot",
                deviceID: try Self.deviceID(),
                sessionID: "session",
                generation: 1,
                mutationSequence: 0,
                capturedAtMonotonicNanoseconds: 1
            )
        }

        let oversized = try Self.observation(nodes: [
            Self.node(
                index: 0,
                parent: nil,
                role: .application,
                platformRole: "Application",
                label: String(repeating: "x", count: PerceptionLimits.maximumTextBytes + 1)
            ),
        ])
        #expect(throws: TrailError.self) {
            try PerceptionSnapshotBuilder.build(
                observation: oversized,
                request: request,
                snapshotID: "snapshot",
                deviceID: try Self.deviceID(),
                sessionID: "session",
                generation: 1,
                mutationSequence: 0,
                capturedAtMonotonicNanoseconds: 1
            )
        }
    }

    @Test("Application identifiers are explicit and whitespace-free")
    func applicationIDValidation() throws {
        #expect(throws: TrailError.self) {
            try PerceptionRequest(applicationID: "  app.vivaz.sample  ")
        }
        #expect(throws: TrailError.self) { try PerceptionRequest(applicationID: "") }
        #expect(throws: TrailError.self) { try PerceptionRequest(applicationID: "app with space") }
    }

    private static func observation(
        nodes: [PlatformPerceptionNode],
        truncated: Bool = false,
        truncationReason: String? = nil
    ) throws -> PlatformPerceptionObservation {
        PlatformPerceptionObservation(
            applicationID: "app.vivaz.sample",
            geometry: try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 393, height: 852),
                scale: 3
            ),
            nodes: nodes,
            truncated: truncated,
            truncationReason: truncationReason
        )
    }

    private static func deviceID() throws -> DeviceID {
        try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "perception-device")
    }

    private static func node(
        index: Int,
        parent: Int?,
        role: PerceptionRole,
        platformRole: String,
        identifier: String? = nil,
        label: String? = nil
    ) -> PlatformPerceptionNode {
        PlatformPerceptionNode(
            index: index,
            parentIndex: parent,
            role: role,
            platformRole: platformRole,
            accessibilityIdentifier: identifier,
            label: label,
            frameInScreenPoints: try! ScreenRect(x: 0, y: 0, width: 10, height: 10),
            enabled: true
        )
    }
}
