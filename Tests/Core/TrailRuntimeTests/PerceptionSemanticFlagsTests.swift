import Foundation
import Testing
@testable import TrailRuntime

/// `heading`/`checkable`/`checked` must never move a stable ID, otherwise a runner that starts
/// observing them would invalidate every saved identity. `heading`/`checkable` describe the element
/// and stay out of the snapshot fingerprint; `checked` is state and enters it, like `selected`
/// (D1: a switch tap that changes only the check state must read as a change).
@Suite("Perception semantic flags (U8)")
struct PerceptionSemanticFlagsTests {
    private struct Flags {
        var heading: Bool?
        var checkable: Bool?
        var checked: Bool?
    }

    @Test("Flags never change stable IDs; only the check state moves the fingerprint")
    func flagsStayOutOfIdentity() throws {
        let unobserved = try Self.snapshot(title: Flags(), toggle: Flags())
        let descriptive = try Self.snapshot(
            title: Flags(heading: true, checkable: false),
            toggle: Flags(heading: false, checkable: true)
        )
        let observedOff = try Self.snapshot(
            title: Flags(heading: false, checkable: false),
            toggle: Flags(heading: false, checkable: true, checked: false)
        )
        let observedOn = try Self.snapshot(
            title: Flags(heading: true, checkable: false),
            toggle: Flags(heading: false, checkable: true, checked: true)
        )

        for other in [descriptive, observedOff, observedOn] {
            #expect(other.elements.map(\.stableID) == unobserved.elements.map(\.stableID))
        }
        #expect(descriptive.semanticFingerprint == unobserved.semanticFingerprint)
        #expect(observedOff.semanticFingerprint != unobserved.semanticFingerprint)
        #expect(observedOn.semanticFingerprint != observedOff.semanticFingerprint)
        #expect(observedOn.elements[1].heading == true)
        #expect(observedOn.elements[2].checked == true)
        #expect(observedOff.elements[2].checked == false)
        #expect(unobserved.elements[1].heading == nil)
    }

    @Test("A check state without a checkable node is not an observation")
    func checkedRequiresCheckable() throws {
        let snapshot = try Self.snapshot(
            title: Flags(heading: true, checkable: false, checked: false),
            toggle: Flags(checkable: nil, checked: true)
        )
        #expect(snapshot.elements[1].checked == nil)
        #expect(snapshot.elements[2].checked == nil)
    }

    @Test("JSON omits unobserved flags and keeps an observed false")
    func encoding() throws {
        let unobserved = try Self.snapshot(title: Flags(), toggle: Flags())
        let observed = try Self.snapshot(
            title: Flags(heading: true, checkable: false),
            toggle: Flags(heading: false, checkable: true, checked: false)
        )
        let plain = try Self.json(unobserved.elements[1])
        #expect(plain["heading"] == nil)
        #expect(plain["checkable"] == nil)
        #expect(plain["checked"] == nil)

        let title = try Self.json(observed.elements[1])
        #expect(title["heading"] as? Bool == true)
        #expect(title["checkable"] as? Bool == false)
        #expect(title["checked"] == nil)
        let toggle = try Self.json(observed.elements[2])
        #expect(toggle["heading"] as? Bool == false)
        #expect(toggle["checked"] as? Bool == false)
    }

    @Test("The agent projection keeps only positive flags and the check state")
    func agentProjection() throws {
        let source = try Self.snapshot(
            title: Flags(heading: true, checkable: false),
            toggle: Flags(heading: false, checkable: true, checked: false)
        )
        let projected = AgentPerceptionProjector().project(source)
        let title = try #require(projected.elements.first { $0.label == "Settings" })
        let toggle = try #require(projected.elements.first { $0.label == "Wi-Fi" })
        #expect(title.heading == true)
        #expect(title.checkable == nil)
        #expect(toggle.heading == nil)
        #expect(toggle.checkable == true)
        #expect(toggle.checked == false)
        #expect(projected.semanticFingerprint == source.semanticFingerprint)
    }

    private static func json(_ element: PerceptionElement) throws -> [String: Any] {
        let data = try JSONEncoder().encode(element)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func snapshot(title: Flags, toggle: Flags) throws -> PerceptionSnapshot {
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
                    role: .text,
                    platformRole: "android.widget.TextView",
                    label: "Settings",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 20, width: 80, height: 30),
                    enabled: true,
                    heading: title.heading,
                    checkable: title.checkable,
                    checked: title.checked
                ),
                PlatformPerceptionNode(
                    index: 2,
                    parentIndex: 0,
                    role: .switch,
                    platformRole: "android.widget.Switch",
                    accessibilityIdentifier: "wifi",
                    label: "Wi-Fi",
                    frameInScreenPoints: try ScreenRect(x: 10, y: 60, width: 80, height: 30),
                    enabled: true,
                    heading: toggle.heading,
                    checkable: toggle.checkable,
                    checked: toggle.checked
                ),
            ]
        )
        return try PerceptionSnapshotBuilder.build(
            observation: observation,
            request: PerceptionRequest(applicationID: applicationID),
            snapshotID: "snapshot",
            deviceID: DeviceID(namespace: .androidEmulator, nativeIdentifier: "emulator-5554"),
            sessionID: "session",
            generation: 1,
            mutationSequence: 0,
            capturedAtMonotonicNanoseconds: 1
        )
    }
}
