import Testing
@testable import TrailRuntime

@Suite("R4 synchronization identity")
struct SynchronizationIdentityTests {
    @Test("Stable IDs and fingerprints ignore capture metadata")
    func deterministicIdentity() throws {
        let first = try Self.snapshot(id: "snapshot-a", mutation: 1, timestamp: 10)
        let second = try Self.snapshot(id: "snapshot-b", mutation: 9, timestamp: 99)

        #expect(first.elements.map(\.stableID) == second.elements.map(\.stableID))
        #expect(first.semanticFingerprint == second.semanticFingerprint)
        #expect(first.reference.snapshotID != second.reference.snapshotID)
        #expect(first.reference.mutationSequence != second.reference.mutationSequence)
    }

    @Test("Subpixel frame noise is quantized but semantic state changes fingerprint")
    func semanticFingerprint() throws {
        let baseline = try Self.snapshot(frameOffset: 0)
        let subpixel = try Self.snapshot(frameOffset: 0.1)
        let moved = try Self.snapshot(frameOffset: 1)
        let changed = try Self.snapshot(primaryLabel: "Continue now")

        #expect(baseline.semanticFingerprint == subpixel.semanticFingerprint)
        #expect(baseline.semanticFingerprint != moved.semanticFingerprint)
        #expect(baseline.semanticFingerprint != changed.semanticFingerprint)
    }

    @Test("Resolver uses stable identity and creates a narrow native target")
    func stableGrounding() throws {
        let baseline = try Self.snapshot()
        let targetStableID = baseline.elements[1].stableID
        let current = try Self.snapshot(primaryLabel: "Localized", frameOffset: 20)
        let grounded = try ElementTargetResolver.resolve(
            ElementTarget(stableID: targetStableID),
            in: current
        )

        #expect(grounded.element.stableID == targetStableID)
        #expect(grounded.element.label == "Localized")
        #expect(grounded.nativeTarget.accessibilityIdentifier == "primary")
        #expect(grounded.nativeTarget.stableID == nil)
    }

    @Test("Resolver refuses absent, ambiguous, disabled, and degenerate targets")
    func safeRefusal() throws {
        let snapshot = try Self.snapshot()
        #expect(throws: TrailError.self) {
            try ElementTargetResolver.resolve(ElementTarget(label: "Missing"), in: snapshot)
        }
        do {
            _ = try ElementTargetResolver.resolve(ElementTarget(role: .button), in: snapshot)
            Issue.record("Role-only target should be ambiguous.")
        } catch let error as TrailError {
            #expect(error.code == .targetAmbiguous)
        }

        let disabled = try Self.snapshot(primaryEnabled: false)
        do {
            _ = try ElementTargetResolver.resolve(
                ElementTarget(accessibilityIdentifier: "primary"),
                in: disabled
            )
            Issue.record("Disabled target should be refused.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
        }

        let degenerate = try Self.snapshot(primaryWidth: 0)
        do {
            _ = try ElementTargetResolver.resolve(
                ElementTarget(accessibilityIdentifier: "primary"),
                in: degenerate
            )
            Issue.record("Degenerate target should be refused.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
        }
    }

    @Test("Public query prioritizes exact accessibility ID over visible text")
    func queryPriority() throws {
        let snapshot = try Self.snapshot(secondaryLabel: "primary")
        let resolved = try ElementQueryResolver.resolve(
            ElementQuery(value: "primary"),
            in: snapshot
        )

        #expect(resolved.element.accessibilityIdentifier == "primary")
        #expect(resolved.element.index == 1)
    }

    @Test("Public query supports exact text, role, index, and typed refusal")
    func publicQuerySemantics() throws {
        let snapshot = try Self.snapshot()
        #expect(
            try ElementQueryResolver.resolve(ElementQuery(value: "Continue"), in: snapshot)
                .element.index == 1
        )
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(role: .button), in: snapshot)
            Issue.record("A role-only query should be ambiguous without an index.")
        } catch let error as TrailError {
            #expect(error.code == .targetAmbiguous)
        }
        #expect(
            try ElementQueryResolver.resolve(
                ElementQuery(role: .button, index: 1),
                in: snapshot
            ).element.index == 2
        )
        do {
            _ = try ElementQueryResolver.resolve(ElementQuery(value: "Missing"), in: snapshot)
            Issue.record("An absent query should fail.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotFound)
        }
        do {
            _ = try ElementQueryResolver.resolve(
                ElementQuery(accessibilityIdentifier: "primary"),
                in: Self.snapshot(primaryEnabled: false)
            )
            Issue.record("A disabled query result should fail.")
        } catch let error as TrailError {
            #expect(error.code == .targetNotActionable)
        }
    }

    private static func snapshot(
        id: String = "snapshot",
        mutation: UInt64 = 0,
        timestamp: UInt64 = 1,
        primaryLabel: String = "Continue",
        secondaryLabel: String = "Secondary",
        primaryEnabled: Bool = true,
        primaryWidth: Double = 40,
        frameOffset: Double = 0
    ) throws -> PerceptionSnapshot {
        let applicationID = "app.trail.fixture"
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 100, height: 200),
            scale: 2
        )
        let observation = PlatformPerceptionObservation(
            applicationID: applicationID,
            geometry: geometry,
            nodes: [
                PlatformPerceptionNode(
                    index: 0,
                    parentIndex: nil,
                    role: .application,
                    platformRole: "Application",
                    frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 100, height: 200),
                    enabled: true
                ),
                PlatformPerceptionNode(
                    index: 1,
                    parentIndex: 0,
                    role: .button,
                    platformRole: "Button",
                    accessibilityIdentifier: "primary",
                    label: primaryLabel,
                    frameInScreenPoints: try ScreenRect(
                        x: 10 + frameOffset,
                        y: 20,
                        width: primaryWidth,
                        height: 30
                    ),
                    enabled: primaryEnabled
                ),
                PlatformPerceptionNode(
                    index: 2,
                    parentIndex: 0,
                    role: .button,
                    platformRole: "Button",
                    label: secondaryLabel,
                    frameInScreenPoints: try ScreenRect(x: 10, y: 60, width: 40, height: 30),
                    enabled: true
                ),
            ]
        )
        return try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: id,
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: mutation,
            capturedAtMonotonicNanoseconds: timestamp
        )
    }
}
