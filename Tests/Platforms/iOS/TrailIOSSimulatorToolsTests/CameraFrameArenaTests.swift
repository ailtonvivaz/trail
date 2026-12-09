import Foundation
import Testing
@testable import TrailIOSSimulatorTools

@Suite("Camera frame arena")
struct CameraFrameArenaTests {
    @Test("TMFR v1 frames retain sequence across writers and never shrink")
    func frameContractAndGrowth() throws {
        let fixture = try CameraRuntimeTemporaryDirectory(name: "arena")
        defer { fixture.remove() }
        let frameURL = fixture.url.appendingPathComponent("camera.frame")

        let first = CameraFrameArena(fileURL: frameURL)
        #expect(try first.publish(width: 1, height: 1, bgra: Data([1, 2, 3, 255])) == 1)
        #expect(
            try first.currentHeader()
                == CameraFrameArena.Header(width: 1, height: 1, bytesPerRow: 4, sequence: 1)
        )

        let second = CameraFrameArena(fileURL: frameURL)
        #expect(try second.reserve(width: 4, height: 3) == 1)
        let grownSize = try FileManager.default.attributesOfItem(atPath: frameURL.path)[.size] as? Int
        #expect(grownSize == CameraFrameArena.headerByteCount + 4 * 3 * 4)
        #expect(
            try second.currentHeader()
                == CameraFrameArena.Header(width: 1, height: 1, bytesPerRow: 4, sequence: 1)
        )

        #expect(try second.publish(width: 1, height: 1, bgra: Data([4, 5, 6, 255])) == 2)
        let retainedSize = try FileManager.default.attributesOfItem(atPath: frameURL.path)[.size] as? Int
        #expect(retainedSize == grownSize)

        let bytes = try Data(contentsOf: frameURL)
        #expect(CameraFrameArena.decodeHeader(bytes) == .init(
            width: 1,
            height: 1,
            bytesPerRow: 4,
            sequence: 2
        ))
        #expect(Array(bytes[32 ..< 36]) == [4, 5, 6, 255])
        #expect(
            try second.currentFrame()
                == CameraFrameArena.Frame(
                    header: .init(width: 1, height: 1, bytesPerRow: 4, sequence: 2),
                    bgra: Data([4, 5, 6, 255])
                )
        )
    }

    @Test("Sequence wraps past zero because zero means no frame to the guest")
    func sequenceSkipsZero() {
        #expect(CameraFrameArena.nextSequence(after: UInt32.max) == 1)
    }

    @Test("Invalid payload is rejected before mutating an existing frame")
    func invalidPayloadDoesNotMutate() throws {
        let fixture = try CameraRuntimeTemporaryDirectory(name: "invalid-payload")
        defer { fixture.remove() }
        let frameURL = fixture.url.appendingPathComponent("camera.frame")
        let arena = CameraFrameArena(fileURL: frameURL)
        _ = try arena.publish(width: 1, height: 1, bgra: Data([1, 2, 3, 255]))
        let before = try Data(contentsOf: frameURL)

        #expect(throws: CameraFrameArena.ArenaError.invalidPayload(expected: 16, actual: 3)) {
            try arena.publish(width: 2, height: 2, bgra: Data([1, 2, 3]))
        }
        #expect(try Data(contentsOf: frameURL) == before)
    }

    @Test("An absent frame is nil without creating an arena file")
    func absentFrame() throws {
        let fixture = try CameraRuntimeTemporaryDirectory(name: "absent-frame")
        defer { fixture.remove() }
        let frameURL = fixture.url.appendingPathComponent("camera.frame")

        #expect(try CameraFrameArena(fileURL: frameURL).currentFrame() == nil)
        #expect(!FileManager.default.fileExists(atPath: frameURL.path))
    }

    @Test("A forged row stride is rejected before allocating its payload")
    func forgedRowStrideIsBounded() throws {
        let fixture = try CameraRuntimeTemporaryDirectory(name: "forged-row-stride")
        defer { fixture.remove() }
        let frameURL = fixture.url.appendingPathComponent("camera.frame")
        let arena = CameraFrameArena(fileURL: frameURL)
        _ = try arena.publish(width: 1, height: 1, bgra: Data([1, 2, 3, 255]))

        var bytes = try Data(contentsOf: frameURL)
        var forged = UInt32.max.littleEndian
        withUnsafeBytes(of: &forged) { bytes.replaceSubrange(16 ..< 20, with: $0) }
        try bytes.write(to: frameURL)

        #expect(try arena.currentFrame() == nil)
    }
}

struct CameraRuntimeTemporaryDirectory {
    let url: URL

    init(name: String) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("trail-camera-tests-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }
}
