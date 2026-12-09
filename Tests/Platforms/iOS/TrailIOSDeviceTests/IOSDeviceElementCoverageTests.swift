import CoreGraphics
import TrailIOSShared
import Foundation
import Testing
import TrailRuntime

@testable import TrailIOSDevice

@Suite("Physical iOS device element coverage (X-11)", .timeLimit(.minutes(1)))
struct IOSDeviceElementCoverageTests {
    @Test("The element itself at its point is clear")
    func hit() async throws {
        let rig = ElementInputRig()
        let coverage = try await rig.connection.elementCoverage(of: try rig.pay())
        #expect(coverage == .clear)
        #expect(rig.ax.hitPoints == [ElementInputRig.center(rig.frames.pay)])
        // Reading coverage touches nothing.
        #expect(rig.generation.touches.isEmpty)
        await rig.stop()
    }

    @Test("Something else on top is covered, named by its label")
    func miss() async throws {
        let rig = ElementInputRig()
        rig.coverButton()
        let coverage = try await rig.connection.elementCoverage(of: try rig.pay())
        #expect(coverage == .covered(cause: "Banner"))
        await rig.stop()
    }

    @Test("Nothing accessible at the point does not refute the element")
    func nothingThere() async throws {
        let rig = ElementInputRig()
        rig.ax.setHit { _ in nil }
        #expect(try await rig.connection.elementCoverage(of: try rig.pay()) == .clear)
        await rig.stop()
    }

    @Test("An element off screen cannot be told: nil, and no hit test is asked")
    func offscreen() async throws {
        let rig = ElementInputRig()
        #expect(try await rig.connection.elementCoverage(of: try rig.far()) == nil)
        #expect(rig.ax.hitPoints.isEmpty)
        await rig.stop()
    }

    @Test("In landscape the point is the frame's centre in the UI's own points")
    func landscape() async throws {
        let rig = ElementInputRig(landscape: true)
        #expect(try await rig.connection.elementCoverage(of: try rig.pay()) == .clear)
        #expect(rig.ax.hitPoints == [ElementInputRig.center(rig.frames.pay)])
        await rig.stop()
    }

    @Test("A locked device says nothing about coverage: nil, and nothing is asked of the AX service")
    func lockedCoverage() async throws {
        let rig = ElementInputRig(locked: true)
        #expect(try await rig.connection.elementCoverage(of: try rig.pay()) == nil)
        #expect(rig.ax.hitPoints.isEmpty)
        #expect(rig.ax.requestCount == 0)
        await rig.stop()
    }

    @Test("A locked device refuses a hit test device_locked before asking the AX service")
    func lockedHitTest() async throws {
        let rig = ElementInputRig(locked: true)
        do {
            let occupant = try await rig.connection.hitTestOccupant(atUIPoint: ElementInputRig.center(rig.frames.pay))
            Issue.record("a locked device answered a hit test: \(String(describing: occupant))")
        } catch let error as TrailError {
            #expect(error.details.contains { $0.key == "reason" && $0.value == TrailError.deviceLockedReason })
        }
        #expect(rig.ax.hitPoints.isEmpty)
        #expect(rig.ax.requestCount == 0)
        await rig.stop()
    }

    @Test("A service the phone does not offer is an error, never a guess")
    func noService() async throws {
        let rig = ElementInputRig()
        let generation = FakeGeneration(transport: .usb, lock: .unlocked, events: { _ in })
        let clock = ElementImmediateClock()
        let bare = IOSDeviceSessionConnection(
            deviceID: ElementInputRig.deviceID, udid: ElementInputRig.udid, generation: generation,
            lockSignals: IOSSignalBroadcast(),
            screenStream: IOSDeviceScreenStreamHub(
                generation: generation, deviceID: ElementInputRig.deviceID,
                marker: IOSDeviceMediaMarker(directory: nil, udid: ElementInputRig.udid), clock: clock,
                screenGeometry: { try await IOSDeviceDisplayGeometry.resolve(generation: generation, deviceID: ElementInputRig.deviceID) }),
            clock: clock, onShutdown: {})
        do {
            let coverage = try await bare.elementCoverage(of: try rig.pay())
            Issue.record("a coverage came from a phone with no accessibility service: \(String(describing: coverage))")
        } catch is TrailError {}
        _ = await bare.shutdown()
        await rig.stop()
    }
}
