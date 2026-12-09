import Foundation
import Testing
import TrailRuntime
import TrailAPITypes
@testable import TrailDaemon

@Suite("Daemon device fold wire")
struct DaemonDeviceFoldWireTests {
    @Test("A fold change names exactly one of posture, pose or angle")
    func changeRequestExclusivity() throws {
        func request(
            posture: Components.Schemas.DevicePosture? = nil,
            pose: Components.Schemas.DevicePose? = nil,
            angle: Double? = nil,
            orientation: Components.Schemas.DevicePhysicalOrientation? = nil,
            sweep: Int? = nil
        ) -> Components.Schemas.DeviceFoldChangeRequest {
            .init(
                deviceId: "ios-simulator:duo",
                clientKind: .cli,
                clientInstanceId: "cli-1",
                posture: posture,
                pose: pose,
                angleDegrees: angle,
                orientation: orientation,
                sweepMilliseconds: sweep
            )
        }
        let posture = try DaemonWireMapper.deviceFoldChange(request(posture: .unfolded))
        #expect(posture.target == .posture(.unfolded))
        #expect(posture.sweepMilliseconds == DeviceFoldChangeRequest.defaultSweepMilliseconds)
        let angle = try DaemonWireMapper.deviceFoldChange(request(angle: 95, sweep: 0))
        #expect(angle.target == .angle(95))
        #expect(angle.sweepMilliseconds == 0)
        for (wire, pose) in zip(
            Components.Schemas.DevicePose.allCases,
            [DevicePose.closed, .tent, .laptop, .book, .open]
        ) {
            #expect(try DaemonWireMapper.deviceFoldChange(request(pose: wire)).target == .pose(pose))
        }

        for invalid in [
            request(),
            request(posture: .folded, angle: 10),
            request(posture: .folded, pose: .tent),
            request(pose: .book, angle: 130),
            request(angle: 200),
            request(posture: .folded, sweep: -1),
            request(posture: .folded, sweep: 9_000),
        ] {
            #expect(throws: TrailError.self) {
                try DaemonWireMapper.deviceFoldChange(invalid)
            }
        }
    }

    @Test("A pose can be held another way; without it, it keeps its own")
    func changeRequestOrientation() throws {
        func request(
            orientation: Components.Schemas.DevicePhysicalOrientation?
        ) -> Components.Schemas.DeviceFoldChangeRequest {
            .init(
                deviceId: "ios-simulator:duo",
                clientKind: .desktop,
                clientInstanceId: "desktop-1",
                pose: .book,
                orientation: orientation
            )
        }
        let held = try DaemonWireMapper.deviceFoldChange(
            request(orientation: .landscapeLeft)
        )
        #expect(held.target == .pose(.book))
        #expect(held.orientation == .landscapeLeft)
        let own = try DaemonWireMapper.deviceFoldChange(
            request(orientation: nil)
        )
        #expect(own.orientation == DevicePose.book.preset.orientation)
        #expect(throws: TrailError.self) {
            try DaemonWireMapper.deviceFoldChange(
                request(orientation: .faceUp)
            )
        }
    }

    @Test("Screen info carries the display and fold receipts carry both states")
    func responses() throws {
        let display = try ScreenDisplay(
            identifier: 3, panelCount: 2, posture: .unfolded,
            nativePixelSize: ScreenPixelSize(width: 2006, height: 2852),
            contentRotation: 1
        )
        let info = try ScreenInfo(
            deviceID: DeviceID(namespace: .iOSSimulator, nativeIdentifier: "duo"),
            geometry: ScreenGeometry(
                viewportInScreenPoints: ScreenRect(x: 0, y: 0, width: 2852.0 / 3, height: 2006.0 / 3),
                pixelSize: ScreenPixelSize(width: 2852, height: 2006),
                scale: 3,
                display: display
            ),
            sessionID: "session-1",
            generation: 1,
            capturedAtMonotonicNanoseconds: 1
        )
        let wire = try DaemonWireMapper.screenInfo(
            info,
            correlationID: "corr-1",
            protocolVersion: .current
        )
        #expect(wire.geometry.display?.identifier == 3)
        #expect(wire.geometry.display?.posture == .unfolded)
        #expect(wire.geometry.display?.contentRotation == 1)
        #expect(wire.geometry.display?.nativePixelSize.width == 2006)

        let folded = try DeviceFoldState(
            posture: .folded, hingeAngleDegrees: nil, displayIdentifier: 1, panelCount: 2, supportedPoses: DevicePose.allCases
        )
        let unfolded = try DeviceFoldState(
            posture: .unfolded, hingeAngleDegrees: 110, displayIdentifier: 3, panelCount: 2,
            orientation: .landscapeLeft, supportedPoses: [.closed, .laptop, .book, .open]
        )
        let receipt = DeviceFoldReceipt(
            deviceID: info.deviceID,
            sessionID: "session-1",
            generation: 1,
            sequence: 4,
            before: folded,
            after: unfolded,
            durationNanoseconds: 1_534_000_000
        )
        let change = try DaemonWireMapper.deviceFoldChange(
            receipt,
            correlationID: "corr-2",
            protocolVersion: .current
        )
        #expect(change.before.posture == .folded)
        #expect(change.before.hingeAngleDegrees == nil)
        #expect(change.after.displayIdentifier == 3)
        #expect(change.after.orientation == .landscapeLeft)
        #expect(change.after.pose == .laptop)
        #expect(change.before.orientation == nil)
        #expect(change.before.pose == nil)
        #expect(change.durationMilliseconds == 1_534)
        #expect(change.sequence == 4)
        #expect(change.before.supportedPoses == [.closed, .tent, .laptop, .book, .open])
        #expect(change.after.supportedPoses == [.closed, .laptop, .book, .open])
    }
}
