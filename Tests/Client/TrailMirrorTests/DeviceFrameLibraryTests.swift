import CoreGraphics
import Foundation
import Testing
import TrailMirror


@MainActor
@Suite("Device frame library")
struct DeviceFrameLibraryTests {
    @Test("A stored shell survives a new library on the same directory")
    func persistsAcrossInstances() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-frame-library-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let frame = shell(orientation: "portrait")

        DeviceFrameLibrary(directory: directory).store(frame, for: "ios-simulator:ABC")

        let reopened = DeviceFrameLibrary(directory: directory)
        let file = directory.appendingPathComponent("ios-simulator_ABC.json")
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(reopened.frame(for: "ios-simulator:ABC") == frame)
        #expect(reopened.frame(for: "ios-simulator:OTHER") == nil)
    }

    @Test("A rotated live frame is never remembered as the device shell")
    func ignoresRotatedFrames() {
        let library = DeviceFrameLibrary()
        library.store(shell(orientation: "landscape"), for: "device")
        #expect(library.frame(for: "device") == nil)
    }

    private func shell(orientation: String) -> MirrorDeviceFrame {
        MirrorDeviceFrame(
            revision: "shell-\(orientation)",
            screenGeometry: MirrorScreenGeometry(
                viewportX: 0,
                viewportY: 0,
                viewportWidth: 402,
                viewportHeight: 874,
                pixelWidth: 1_206,
                pixelHeight: 2_622,
                scale: 3,
                orientation: orientation,
                physicalOrientation: nil
            ),
            frameSize: CGSize(width: 872, height: 1_816),
            displayRect: CGRect(x: 34, y: 34, width: 804, height: 1_748),
            cornerRadii: MirrorDeviceFrameCornerRadii(
                topLeft: 92,
                topRight: 92,
                bottomRight: 92,
                bottomLeft: 92
            ),
            layers: [
                MirrorDeviceFrameLayer(
                    role: .shellUnderlay,
                    maskPolarity: nil,
                    pixelSize: CGSize(width: 872, height: 1_816),
                    sourceRect: CGRect(x: 0, y: 0, width: 872, height: 1_816),
                    destinationRect: CGRect(x: 0, y: 0, width: 872, height: 1_816),
                    contentType: "image/png",
                    data: Data([0x89, 0x50, 0x4E]),
                    sha256: String(repeating: "a", count: 64)
                ),
            ]
        )
    }
}
