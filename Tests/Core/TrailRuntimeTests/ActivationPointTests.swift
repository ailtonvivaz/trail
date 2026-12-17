import Testing
@testable import TrailRuntime

/// A platform can report an activation point that is not a point of the element: a React Native text
/// field answers `(0, 0)` with the keyboard up. That point belongs to the navigation bar's strip, and
/// a tap on the field would be refused as covered by a bar the field never touches.
@Suite("Activation point")
struct ActivationPointTests {
    private static func snapshot(fieldActivation: ScreenPoint?) throws -> PerceptionSnapshot {
        func node(
            _ index: Int, _ parent: Int?, _ role: PerceptionRole, _ platformRole: String,
            identifier: String? = nil, frame: (Double, Double, Double, Double), activation: ScreenPoint? = nil
        ) throws -> PlatformPerceptionNode {
            PlatformPerceptionNode(
                index: index,
                parentIndex: parent,
                role: role,
                platformRole: platformRole,
                accessibilityIdentifier: identifier,
                frameInScreenPoints: try ScreenRect(x: frame.0, y: frame.1, width: frame.2, height: frame.3),
                enabled: true,
                activationPointInScreenPoints: activation
            )
        }
        let applicationID = "com.example.app"
        let nodes = [
            try node(0, nil, .application, "AXApplication", frame: (0, 0, 390, 844)),
            try node(1, 0, .other, "AXGroup", frame: (0, 0, 390, 844)),
            // The title bar group and its back button, listed before the content.
            try node(2, 1, .other, "AXGroup", identifier: "Details", frame: (0, 47, 390, 54)),
            try node(3, 2, .button, "AXButton", identifier: "BackButton", frame: (16, 47, 44, 44)),
            try node(4, 1, .other, "AXGroup", identifier: "details.screen", frame: (0, 0, 390, 844)),
            try node(5, 4, .textField, "AXTextField", identifier: "details.name",
                     frame: (16, 231, 357, 47), activation: fieldActivation),
        ]
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: applicationID,
                geometry: try ScreenGeometry(
                    viewportInScreenPoints: try ScreenRect(x: 0, y: 0, width: 390, height: 844), scale: 3),
                nodes: nodes
            ),
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: "activation",
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "device"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }

    private static func resolves(in snapshot: PerceptionSnapshot) -> Bool {
        (try? ElementQueryResolver.resolve(ElementQuery(accessibilityIdentifier: "details.name"), in: snapshot)) != nil
    }

    @Test("An activation point outside the element's frame becomes the frame's centre")
    func pointOutsideFrameBecomesTheCentre() throws {
        let snapshot = try Self.snapshot(fieldActivation: try ScreenPoint(x: 0, y: 0))
        let field = try #require(snapshot.elements.first { $0.accessibilityIdentifier == "details.name" })
        #expect(field.activationPointInScreenPoints == (try ScreenPoint(x: 16 + 357 / 2, y: 231 + 47 / 2)))
        #expect(Self.resolves(in: snapshot))
    }

    @Test("An activation point inside the frame is kept")
    func pointInsideFrameIsKept() throws {
        let point = try ScreenPoint(x: 40, y: 250)
        let snapshot = try Self.snapshot(fieldActivation: point)
        let field = try #require(snapshot.elements.first { $0.accessibilityIdentifier == "details.name" })
        #expect(field.activationPointInScreenPoints == point)
        #expect(Self.resolves(in: snapshot))
    }
}
