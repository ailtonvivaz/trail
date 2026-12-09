import Testing
@testable import TrailRuntime

/// J9: whether a screen has finished arriving, read from the snapshot's own nodes.
@Suite("Perception readiness")
struct PerceptionReadinessTests {
    @Test("only structure is blank; an identifier on a container is not content")
    func blank() throws {
        #expect(try readiness([
            node(1, parent: 0, role: .window),
            node(2, parent: 1, role: .other, identifier: "android:id/content"),
        ]) == .blank)
        #expect(try readiness([
            node(1, parent: 0, role: .other),
            node(2, parent: 1, role: .image, identifier: "LaunchLogo"),
        ]) == .ready)
    }

    @Test("a spinner is loading; a progress bar is not; text never decides readiness")
    func loading() throws {
        #expect(try readiness([node(1, parent: 0, role: .progressIndicator)]) == .loading)
        #expect(try readiness([node(1, parent: 0, role: .progressIndicator, value: "50%")]) == .ready)
        // iOS 26.2 spinner: value "1" while animating.
        #expect(try readiness([node(1, parent: 0, role: .progressIndicator, label: "In progress", value: "1")]) == .loading)
        // Words in any language are data, not signals (a production iOS 27.2 app's loaders): structurally ready.
        #expect(try readiness([node(1, parent: 0, role: .text, label: "Sincronizando…")]) == .ready)
        #expect(try readiness([node(1, parent: 0, role: .text, label: "Loading...")]) == .ready)
        #expect(try readiness([
            node(1, parent: 0, role: .other, label: "Um momento, estamos selecionando seu voo.",
                 value: "busy", identifier: "fare-select-loading-wrapper"),
        ]) == .ready)
        // A spinner scrolled off screen does not hold the screen.
        #expect(try readiness([
            node(1, parent: 0, role: .text, label: "Trips"),
            node(2, parent: 0, role: .progressIndicator, y: 2_000),
        ]) == .ready)
    }

    @Test("a screen sliding out past the left edge over another branch is transitioning (B1)")
    func transitioning() throws {
        // iOS push: the leaving screen at x=-105 while the new one is drawn at x=0.
        let push = [
            node(1, parent: 0, role: .other),
            node(2, parent: 1, role: .button, label: "Form and focus", x: -105, width: 300),
            node(3, parent: 0, role: .other),
            node(4, parent: 3, role: .text, label: "Profile", x: 16, width: 200),
        ]
        #expect(try readiness(push) == .transitioning)
        // It wins over loading.
        #expect(try readiness(push + [node(5, parent: 3, role: .progressIndicator)]) == .transitioning)
    }

    @Test("a carousel peeking at the edge or a background layer is not a transition")
    func notTransitioning() throws {
        // Carousel item past the left edge, inside its own list, overlapping nothing else.
        #expect(try readiness([
            node(1, parent: 0, role: .scrollView),
            node(2, parent: 1, role: .button, label: "Previous card", x: -40, y: 300, width: 120),
            node(3, parent: 1, role: .button, label: "Current card", x: 90, y: 300, width: 220),
            node(4, parent: 0, role: .text, label: "Header", x: 16, y: 100, width: 200),
        ]) == .ready)
        // A full-screen background without content under it.
        #expect(try readiness([
            node(1, parent: 0, role: .image, x: -10, y: 0, width: 420, height: 800),
            node(2, parent: 0, role: .text, label: "Welcome", x: 16, y: 100, width: 200),
        ]) == .ready)
    }

    private func readiness(_ nodes: [PlatformPerceptionNode]) throws -> PerceptionReadiness {
        let geometry = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 400, height: 800),
            scale: 3
        )
        let root = PlatformPerceptionNode(
            index: 0,
            parentIndex: nil,
            role: .application,
            platformRole: "Application",
            frameInScreenPoints: try ScreenRect(x: 0, y: 0, width: 400, height: 800),
            enabled: true
        )
        return try PerceptionSnapshotBuilder.build(
            observation: PlatformPerceptionObservation(
                applicationID: "app.readiness",
                geometry: geometry,
                nodes: [root] + nodes,
                truncated: false,
                truncationReason: nil
            ),
            request: PerceptionRequest(applicationID: "app.readiness"),
            snapshotID: "snapshot-readiness",
            deviceID: try DeviceID(namespace: .iOSSimulator, nativeIdentifier: "readiness"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 1,
            capturedAtMonotonicNanoseconds: 1
        ).readiness
    }

    private func node(
        _ index: Int,
        parent: Int,
        role: PerceptionRole,
        label: String? = nil,
        value: String? = nil,
        identifier: String? = nil,
        heading: Bool? = nil,
        x: Double = 16,
        y: Double = 120,
        width: Double = 200,
        height: Double = 44
    ) -> PlatformPerceptionNode {
        PlatformPerceptionNode(
            index: index,
            parentIndex: parent,
            role: role,
            platformRole: role.rawValue,
            accessibilityIdentifier: identifier,
            label: label,
            value: value,
            frameInScreenPoints: try! ScreenRect(x: x, y: y, width: width, height: height),
            enabled: true,
            heading: heading
        )
    }
}
