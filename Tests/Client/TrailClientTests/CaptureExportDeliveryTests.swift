import Foundation
import Testing
import TrailClient

@Suite("Capture export delivery")
struct CaptureExportDeliveryTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let original = Data("original".utf8)

    private func makeExport(_ kind: CaptureKind = .video) throws -> CaptureExport {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = folder.appendingPathComponent(kind == .video ? "export.mp4" : "export.png")
        try original.write(to: source)
        return CaptureExport(
            captureID: "example", kind: kind, path: source.path, width: 320, height: 640,
            byteCount: original.count, codec: nil, durationMilliseconds: nil, frames: nil
        )
    }

    @Test("The daemon can deliver the same movie twice and edits to either copy stay local")
    func independentCopies() throws {
        let export = try makeExport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = folder.appendingPathComponent("first.mp4")
        let second = folder.appendingPathComponent("second.mp4")
        for file in [first, second] {
            try CaptureExportDelivery.publish(export, to: file, options: .init(mode: .smart))
            #expect(try Data(contentsOf: file) == original)
        }
        let handle = try FileHandle(forWritingTo: first)
        try handle.write(contentsOf: Data("edited".utf8))
        try handle.close()
        #expect(try Data(contentsOf: second) == original)
        #expect(try Data(contentsOf: URL(fileURLWithPath: export.path)) == original)
    }

    @Test("Explicit replacement is available for original video and image exports", arguments: CaptureKind.allCases)
    func allowedReplacement(kind: CaptureKind) throws {
        let export = try makeExport(kind)
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent(kind == .video ? "copy.mp4" : "copy.png")
        try Data("old".utf8).write(to: destination)
        try CaptureExportDelivery.publish(export, to: destination, options: .init(), overwrite: true)
        #expect(try Data(contentsOf: destination) == original)
        #expect(try Data(contentsOf: URL(fileURLWithPath: export.path)) == original)
    }

    @Test("A destination claimed while rendering is preserved")
    func occupiedDuringRender() throws {
        let export = try makeExport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("copy.mp4")
        try CaptureExportDelivery.validate(destination: destination, options: .init())
        let other = Data("other".utf8)
        try other.write(to: destination)
        #expect(throws: TrailClientError.self) {
            try CaptureExportDelivery.publish(export, to: destination, options: .init())
        }
        #expect(try Data(contentsOf: destination) == other)
        #expect(try Data(contentsOf: URL(fileURLWithPath: export.path)) == original)
    }

    @Test("A missing render leaves the previous output untouched")
    func missingSource() throws {
        let export = try makeExport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("previous.mp4")
        try FileManager.default.moveItem(at: URL(fileURLWithPath: export.path), to: destination)
        #expect(throws: TrailClientError.self) {
            try CaptureExportDelivery.publish(export, to: destination, options: .init(), overwrite: true)
        }
        #expect(try Data(contentsOf: destination) == original)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["previous.mp4"])
    }

    @Test("Even explicit replacement protects the daemon file and links to it")
    func sourceAliases() throws {
        let export = try makeExport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = URL(fileURLWithPath: export.path)
        let hardLink = folder.appendingPathComponent("hard.mp4")
        let link = folder.appendingPathComponent("link.mp4")
        try FileManager.default.linkItem(at: source, to: hardLink)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        for file in [source, hardLink, link] {
            #expect(throws: TrailClientError.self) {
                try CaptureExportDelivery.publish(export, to: file, options: .init(), overwrite: true)
            }
        }
        #expect(try Data(contentsOf: source) == original)
    }

    @Test("Neither a package nor its contents can be used as an output through a link")
    func packageAliases() throws {
        let export = try makeExport()
        defer { try? FileManager.default.removeItem(at: folder) }
        let package = folder.appendingPathComponent("Example.TRAILCAPTURE", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let media = package.appendingPathComponent("source.mp4")
        let content = Data("recording".utf8)
        try content.write(to: media)
        let alias = folder.appendingPathComponent("alias", isDirectory: true)
        let link = folder.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: package)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: media)
        for file in [package, media, alias.appendingPathComponent("new.mp4"), link] {
            #expect(throws: TrailClientError.self) {
                try CaptureExportDelivery.publish(export, to: file, options: .init(), overwrite: true)
            }
        }
        #expect(try Data(contentsOf: media) == content)
        #expect(try FileManager.default.contentsOfDirectory(atPath: package.path) == ["source.mp4"])
        #expect(try link.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true)
    }
}
