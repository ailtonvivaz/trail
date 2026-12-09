import TrailClient
import TrailMedia
import Testing
import TrailMirror
@testable import TrailDesktop

/// The desktop draws a foldable on the model the daemon's hardware model names, and offers the
/// poses the daemon says it can hold; nothing is guessed from the device's name.
@Suite("Desktop fold model")
struct DesktopFoldModelTests {
    private func device(name: String, hardwareModel: String?) -> DesktopDevice {
        DesktopDevice(
            id: "device",
            reference: "device",
            platform: .android,
            name: name,
            runtime: nil,
            state: .started,
            readiness: .ready,
            diagnosticCode: nil,
            hardwareModel: hardwareModel
        )
    }

    @Test("The hardware model picks the 3D model; an unknown foldable stays 2D, whatever its name")
    func foldModel() {
        #expect(device(name: "Trail_Fold_Study", hardwareModel: "pixel_9_pro_fold").foldModel == .pixel9ProFold)
        #expect(device(name: "iPhone Duo", hardwareModel: "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo").foldModel == .iPhoneDuo)
        #expect(device(name: "iPhone Duo", hardwareModel: nil).foldModel == nil)
        #expect(device(name: "Pixel Fold", hardwareModel: "pixel_fold").foldModel == .pixelFold)
        #expect(device(name: "Pixel 10 Pro Fold", hardwareModel: "pixel_10_pro_fold").foldModel == .pixel10ProFold)
        #expect(device(name: "Unknown Fold", hardwareModel: "unknown_fold").foldModel == nil)
        #expect(device(name: "Pixel 10 Pro Fold", hardwareModel: "unknown_foldable").foldModel == nil)
    }

    @Test("The daemon's supported poses reach the fold; the Pixel Fold has no tent")
    @MainActor
    func supportedPoses() {
        let fold = MirrorDeviceFold(DeviceFoldState(
            posture: .unfolded,
            hingeAngleDegrees: 180,
            displayIdentifier: 0,
            panelCount: 2,
            pose: .open,
            supportedPoses: [.closed, .laptop, .book, .open]
        ))
        #expect(fold.supportedPoses == [.closed, .laptop, .book, .open])
        #expect(fold.pose == .open)
    }
}
