import Foundation
import Testing
import TrailRuntimeTestSupport
@testable import TrailRuntime

@Suite("Foldable display and fold", .timeLimit(.minutes(1)))
struct DeviceFoldTests {
    @Test("Only a multi-panel display reports a posture, with a bounded rotation")
    func displayInvariants() throws {
        let native = try ScreenPixelSize(width: 2006, height: 2852)
        let inner = try ScreenDisplay(
            identifier: 3,
            panelCount: 2,
            posture: .unfolded,
            nativePixelSize: native,
            contentRotation: 1
        )
        #expect(inner.isFoldable)
        #expect(throws: TrailError.self) {
            try ScreenDisplay(
                identifier: 1, panelCount: 1, posture: .folded,
                nativePixelSize: native, contentRotation: 0
            )
        }
        #expect(throws: TrailError.self) {
            try ScreenDisplay(
                identifier: 3, panelCount: 2, posture: nil,
                nativePixelSize: native, contentRotation: 0
            )
        }
        #expect(throws: TrailError.self) {
            try ScreenDisplay(
                identifier: 3, panelCount: 2, posture: .unfolded,
                nativePixelSize: native, contentRotation: 4
            )
        }
    }

    @Test("Upright geometry must agree with the rotated native buffer")
    func geometryCoherence() throws {
        let display = try Self.innerDisplay()
        let geometry = try Self.unfoldedGeometry(display: display)
        #expect(geometry.posture == .unfolded)
        #expect(geometry.orientation == .landscape)

        #expect(throws: TrailError.self) {
            // A portrait-shaped upright buffer contradicts a quarter-turned native buffer.
            try ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2006.0 / 3, height: 2852.0 / 3),
                pixelSize: ScreenPixelSize(width: 2006, height: 2852),
                scale: 3,
                display: display
            )
        }
    }

    @Test("Display survives a Codable round trip")
    func codableRoundTrip() throws {
        let geometry = try Self.unfoldedGeometry(display: Self.innerDisplay())
        let decoded = try JSONDecoder().decode(
            ScreenGeometry.self,
            from: JSONEncoder().encode(geometry)
        )
        #expect(decoded == geometry)
        #expect(decoded.display?.identifier == 3)
    }

    @Test("Upright points map back to the native buffer for every rotation")
    func nativeMapping() throws {
        func display(_ rotation: Int) throws -> ScreenDisplay {
            try ScreenDisplay(
                identifier: 1, panelCount: 1, posture: nil,
                nativePixelSize: ScreenPixelSize(width: 10, height: 20),
                contentRotation: rotation
            )
        }
        let point = (x: 0.25, y: 0.75)
        let expected: [(Double, Double)] = [(0.25, 0.75), (0.75, 0.75), (0.75, 0.25), (0.25, 0.25)]
        for rotation in 0 ... 3 {
            let mapped = try display(rotation).nativeNormalized(x: point.x, y: point.y)
            #expect(mapped.x == expected[rotation].0)
            #expect(mapped.y == expected[rotation].1)
        }
        // Measured on iPhone Duo unfolded (rotation 1): the tab bar at upright (0.39, 0.90)
        // is native (0.90, 0.61).
        let duo = try Self.innerDisplay().nativeNormalized(x: 0.39, y: 0.90)
        #expect(abs(duo.x - 0.90) < 1e-9)
        #expect(abs(duo.y - 0.61) < 1e-9)
    }

    @Test("A posture change changes the semantic fingerprint of the same tree")
    func fingerprintTracksPosture() throws {
        let folded = try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 466, height: 678),
            pixelSize: ScreenPixelSize(width: 1398, height: 2034),
            scale: 3,
            display: ScreenDisplay(
                identifier: 1, panelCount: 2, posture: .folded,
                nativePixelSize: ScreenPixelSize(width: 1398, height: 2034),
                contentRotation: 0
            )
        )
        let withoutDisplay = try ScreenGeometry(
            viewportInScreenPoints: folded.viewportInScreenPoints,
            pixelSize: folded.pixelSize,
            scale: 3
        )
        let unfolded = try Self.unfoldedGeometry(display: Self.innerDisplay())
        let a = SemanticFingerprint.snapshot(applicationID: "app", geometry: folded, elements: [])
        let b = SemanticFingerprint.snapshot(
            applicationID: "app", geometry: withoutDisplay, elements: []
        )
        let c = SemanticFingerprint.snapshot(applicationID: "app", geometry: unfolded, elements: [])
        #expect(a != b)
        #expect(a != c)
    }

    @Test("Fold targets map postures and poses and validate angles")
    func targets() throws {
        #expect(DeviceFoldTarget.posture(.folded).angleDegrees == 0)
        #expect(DeviceFoldTarget.posture(.unfolded).angleDegrees == 180)
        #expect(DeviceFoldTarget.posture(.unfolded).expectedPosture == .unfolded)
        #expect(DeviceFoldTarget.posture(.unfolded).orientation == nil)
        #expect(DeviceFoldTarget.angle(95).expectedPosture == nil)
        #expect(DeviceFoldTarget.pose(.laptop).angleDegrees == 110)
        #expect(DeviceFoldTarget.pose(.laptop).expectedPosture == .unfolded)
        #expect(DeviceFoldTarget.pose(.laptop).orientation == .landscapeLeft)
        #expect(DeviceFoldTarget.pose(.tent).isReachedFromClosed)
        #expect(!DeviceFoldTarget.pose(.closed).isReachedFromClosed)
        #expect(!DeviceFoldTarget.posture(.folded).isReachedFromClosed)
        #expect(throws: TrailError.self) { try DeviceFoldChangeRequest(target: .angle(181)) }
        #expect(throws: TrailError.self) { try DeviceFoldChangeRequest(target: .angle(.nan)) }
        #expect(throws: TrailError.self) {
            try DeviceFoldChangeRequest(target: .angle(90), sweepMilliseconds: 5_001)
        }
        #expect(throws: TrailError.self) {
            try DeviceFoldState(
                posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 1, supportedPoses: DevicePose.allCases
            )
        }
    }

    @Test("Pose presets are the five fold shapes; only tent and laptop name an orientation")
    func posePresets() {
        let table: [(DevicePose, Double, DevicePhysicalOrientation?, DevicePosture)] = [
            (.closed, 0, nil, .folded),
            (.tent, 50, .landscapeLeft, .folded),
            (.laptop, 110, .landscapeLeft, .unfolded),
            (.book, 130, nil, .unfolded),
            (.open, 180, nil, .unfolded),
        ]
        #expect(table.map(\.0) == DevicePose.allCases)
        for (pose, angle, orientation, panel) in table {
            #expect(pose.preset.hingeAngleDegrees == angle)
            #expect(pose.preset.orientation == orientation)
            #expect(pose.preset.litPanel == panel)
        }
        // Every pair of presets stays apart under the match tolerance, however it is held.
        for first in DevicePose.allCases {
            for second in DevicePose.allCases where first != second {
                let a = first.preset, b = second.preset
                let separated = a.litPanel != b.litPanel
                    || abs(a.hingeAngleDegrees - b.hingeAngleDegrees) > 2 * DevicePosePreset.matchToleranceDegrees
                #expect(separated, "\(first) and \(second) overlap")
            }
        }
    }

    @Test("A pose leaves the device held as it is unless it is put down on its side")
    func poseOrientation() throws {
        #expect(try DeviceFoldChangeRequest(target: .pose(.open)).orientation == nil)
        #expect(try DeviceFoldChangeRequest(target: .pose(.book)).orientation == nil)
        #expect(try DeviceFoldChangeRequest(target: .pose(.closed)).orientation == nil)
        #expect(try DeviceFoldChangeRequest(target: .pose(.tent)).orientation == .landscapeLeft)
        #expect(try DeviceFoldChangeRequest(target: .pose(.laptop)).orientation == .landscapeLeft)
        #expect(
            try DeviceFoldChangeRequest(target: .pose(.open), orientation: .landscapeRight).orientation
                == .landscapeRight
        )
        #expect(
            try DeviceFoldChangeRequest(target: .pose(.laptop), orientation: .portrait).orientation
                == .portrait
        )
    }

    @Test("A fold state lists the poses it can hold once each, in pose order")
    func supportedPosesOrdered() throws {
        let state = try DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 180, displayIdentifier: 0, panelCount: 2,
            supportedPoses: [.open, .closed, .book, .open, .laptop]
        )
        #expect(state.supportedPoses == [.closed, .laptop, .book, .open])
    }

    @Test("A fold state names the pose it rests in, however it is held")
    func poseDetection() throws {
        func state(
            _ posture: DevicePosture,
            _ angle: Double?,
            _ orientation: DevicePhysicalOrientation?
        ) throws -> DeviceFoldState {
            try DeviceFoldState(
                posture: posture,
                hingeAngleDegrees: angle,
                displayIdentifier: posture == .folded ? 1 : 3,
                panelCount: 2,
                orientation: orientation, supportedPoses: DevicePose.allCases
            )
        }
        #expect(try state(.folded, 2.6, .portrait).pose == .closed)
        #expect(try state(.folded, 51, .landscapeLeft).pose == .tent)
        #expect(try state(.unfolded, 108, .landscapeLeft).pose == .laptop)
        #expect(try state(.unfolded, 130, .portrait).pose == .book)
        #expect(try state(.unfolded, 179.5, .portrait).pose == .open)
        // Coming down from open, 70° keeps the inner panel lit: not a tent.
        #expect(try state(.unfolded, 70, .landscapeLeft).pose == nil)
        // Between presets or without a reading: no pose.
        #expect(try state(.unfolded, 120, .portrait).pose == nil)
        #expect(try state(.folded, nil, .portrait).pose == nil)
        // Open is open held any way, and so is every other pose: the orientation is apart.
        for orientation: DevicePhysicalOrientation? in [
            nil, .portrait, .landscapeLeft, .landscapeRight, .portraitUpsideDown, .faceUp, .unknown,
        ] {
            #expect(try state(.unfolded, 180, orientation).pose == .open)
            #expect(try state(.unfolded, 130, orientation).pose == .book)
            #expect(try state(.unfolded, 110, orientation).pose == .laptop)
            #expect(try state(.folded, 50, orientation).pose == .tent)
            #expect(try state(.folded, 0, orientation).pose == .closed)
        }
    }

    @Test("A Session without a hinge refuses fold reads and changes")
    func foldUnavailable() async throws {
        let device = try Self.device()
        let adapter = FakeSessionAdapter(devices: [device])
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold",
            adapters: [adapter],
            idGenerator: FakeIDGenerator()
        )
        for operation in ["read", "change"] {
            do {
                _ = try await runtime.withSession(
                    deviceID: device.deviceID,
                    owner: try Self.owner(operation)
                ) { access -> UInt64 in
                    if operation == "read" { return try await access.foldState().generation }
                    return try await access.changeFold(
                        DeviceFoldChangeRequest(target: .posture(.unfolded))
                    ).sequence
                }
                Issue.record("Fold \(operation) should fail without a hinge.")
            } catch let error as TrailError {
                #expect(error.code == .capabilityUnavailable)
                #expect(error.details == [.init(key: "capability", value: "fold")])
            }
        }
        _ = await runtime.shutdown()
    }

    @Test("A fold change is an ordered mutation that reports before and after")
    func foldChange() async throws {
        let device = try Self.device()
        let fixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { request, current in
                let lit = request.target.expectedPosture ?? current.posture
                return try DeviceFoldState(
                    posture: lit,
                    hingeAngleDegrees: request.target.angleDegrees,
                    displayIdentifier: lit == .folded ? 1 : 3,
                    panelCount: 2,
                    orientation: request.target.orientation ?? current.orientation, supportedPoses: DevicePose.allCases
                )
            }
        )
        let adapter = FakeSessionAdapter(devices: [device], foldFixture: fixture)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold",
            adapters: [adapter],
            idGenerator: FakeIDGenerator()
        )
        let receipts = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("change")
        ) { access in
            let read = try await access.foldState()
            let unfold = try await access.changeFold(
                DeviceFoldChangeRequest(target: .posture(.unfolded))
            )
            let halfway = try await access.changeFold(
                DeviceFoldChangeRequest(target: .angle(60), sweepMilliseconds: 0)
            )
            let laptop = try await access.changeFold(
                DeviceFoldChangeRequest(target: .pose(.laptop), sweepMilliseconds: 0)
            )
            return (read, unfold, halfway, laptop)
        }
        #expect(receipts.0.state.posture == .folded)
        #expect(receipts.1.before.posture == .folded)
        #expect(receipts.1.after.posture == .unfolded)
        #expect(receipts.1.after.displayIdentifier == 3)
        #expect(receipts.2.after.hingeAngleDegrees == 60)
        #expect(receipts.3.after.pose == .laptop)
        #expect(receipts.3.after.orientation == .landscapeLeft)
        #expect([receipts.1.sequence, receipts.2.sequence, receipts.3.sequence] == [1, 2, 3])
        _ = await runtime.shutdown()
    }

    @Test("A fold drive applies at once as an ordered mutation and rejects invalid values")
    func foldDrive() async throws {
        let device = try Self.device()
        let fixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .unfolded, hingeAngleDegrees: 180, displayIdentifier: 3, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { _, current in current }
        )
        let adapter = FakeSessionAdapter(devices: [device], foldFixture: fixture)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold-drive",
            adapters: [adapter],
            idGenerator: FakeIDGenerator()
        )
        let sequences = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("drive")
        ) { access in
            let hinge = try await access.driveFold(.hinge(degrees: 120))
            let turn = try await access.setDeviceOrientation(.landscapeRight)
            for invalid in [DeviceFoldDrive.hinge(degrees: 190), .hinge(degrees: .nan)] {
                do {
                    try await access.driveFold(invalid)
                    Issue.record("\(invalid) should be rejected.")
                } catch let error as TrailError {
                    #expect(error.code == .invalidArgument)
                }
            }
            do {
                try await access.setDeviceOrientation(.faceUp)
                Issue.record("A flat orientation should be rejected.")
            } catch let error as TrailError {
                #expect(error.code == .invalidArgument)
            }
            return [hinge.sequence, turn.sequence]
        }
        #expect(sequences == [1, 2])
        #expect(fixture.drives == [.hinge(degrees: 120)])
        #expect(fixture.turns == [.landscapeRight])
        _ = await runtime.shutdown()
    }

    @Test("A panel that does not light fails the change instead of hiding it")
    func postureNotReached() async throws {
        let device = try Self.device()
        let fixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { _, _ in
                throw TrailError(code: .timeout, message: "The lit panel did not settle.")
            }
        )
        let adapter = FakeSessionAdapter(devices: [device], foldFixture: fixture)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold",
            adapters: [adapter],
            clock: ShortSleepRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        do {
            _ = try await runtime.withSession(
                deviceID: device.deviceID,
                owner: try Self.owner("stuck")
            ) { try await $0.changeFold(DeviceFoldChangeRequest(target: .pose(.book))) }
            Issue.record("A panel that did not light must fail the change.")
        } catch let error as TrailError {
            #expect(error.code == .timeout)
        }
        _ = await runtime.shutdown()
    }

    @Test("A panel that lights just after the wait gives up completes the change")
    func panelLitLate() async throws {
        let device = try Self.device()
        let fixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { _, _ in
                throw TrailError(code: .timeout, message: "The lit panel did not settle.")
            }
        )
        fixture.lightsLate(try DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 131, displayIdentifier: 3, panelCount: 2, supportedPoses: DevicePose.allCases
        ))
        let adapter = FakeSessionAdapter(devices: [device], foldFixture: fixture)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold",
            adapters: [adapter],
            clock: ShortSleepRuntimeClock(),
            idGenerator: FakeIDGenerator()
        )
        let receipt = try await runtime.withSession(
            deviceID: device.deviceID,
            owner: try Self.owner("late")
        ) { try await $0.changeFold(DeviceFoldChangeRequest(target: .pose(.book))) }
        #expect(receipt.before.posture == .folded)
        #expect(receipt.after.posture == .unfolded)
        #expect(receipt.after.pose == .book)
        _ = await runtime.shutdown()
    }

    @Test("A connection reporting another panel than the one it waited for is a contract break")
    func wrongPanelReported() async throws {
        let device = try Self.device()
        let fixture = FakeFoldFixture(
            initial: try DeviceFoldState(
                posture: .folded, hingeAngleDegrees: 0, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
            ),
            change: { request, current in
                try DeviceFoldState(
                    posture: current.posture,
                    hingeAngleDegrees: request.target.angleDegrees,
                    displayIdentifier: current.displayIdentifier,
                    panelCount: 2, supportedPoses: DevicePose.allCases
                )
            }
        )
        let adapter = FakeSessionAdapter(devices: [device], foldFixture: fixture)
        let runtime = try RuntimeCoordinator(
            daemonBootID: "daemon-fold",
            adapters: [adapter],
            idGenerator: FakeIDGenerator()
        )
        do {
            _ = try await runtime.withSession(
                deviceID: device.deviceID,
                owner: try Self.owner("wrong")
            ) { try await $0.changeFold(DeviceFoldChangeRequest(target: .posture(.unfolded))) }
            Issue.record("A wrong panel must not produce a receipt.")
        } catch let error as TrailError {
            #expect(error.code == .protocolMismatch)
        }
        _ = await runtime.shutdown()
    }

    private static func innerDisplay() throws -> ScreenDisplay {
        try ScreenDisplay(
            identifier: 3,
            panelCount: 2,
            posture: .unfolded,
            nativePixelSize: ScreenPixelSize(width: 2006, height: 2852),
            contentRotation: 1
        )
    }

    private static func unfoldedGeometry(display: ScreenDisplay) throws -> ScreenGeometry {
        try ScreenGeometry(
            viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2852.0 / 3, height: 2006.0 / 3),
            pixelSize: ScreenPixelSize(width: 2852, height: 2006),
            scale: 3,
            display: display
        )
    }

    private static func device() throws -> DeviceDescriptor {
        try DeviceDescriptor(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "duo-device"),
            platform: .iOS,
            environment: .simulator,
            name: "iPhone Duo",
            runtime: "Fake",
            observedState: .started,
            bootIdentity: "boot-duo",
            observedMonotonicNanoseconds: 1
        )
    }

    private static func owner(_ suffix: String) throws -> SessionOwnerRequest {
        try SessionOwnerRequest(
            clientKind: .test,
            clientInstanceID: "fold-\(suffix)",
            operation: "fold.test",
            correlationID: "correlation-\(suffix)"
        )
    }
}
