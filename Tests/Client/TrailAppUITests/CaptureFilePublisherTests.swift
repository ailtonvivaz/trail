import Foundation
import Testing
@testable import TrailAppUI

@Suite("Capture file publisher")
struct CaptureFilePublisherTests {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("publisher-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func names(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test("Two copies with one name in a batch both survive")
    func sameNameInBatch() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try CaptureFilePublisher.save(.data(Data("one".utf8)), into: dir, named: "Example App.png")
        let second = try CaptureFilePublisher.save(.data(Data("two".utf8)), into: dir, named: "Example App.png")
        #expect(first.lastPathComponent == "Example App.png")
        #expect(second.lastPathComponent == "Example App 2.png")
        #expect(try Data(contentsOf: first) == Data("one".utf8))
        #expect(try Data(contentsOf: second) == Data("two".utf8))
        #expect(try names(dir) == ["Example App 2.png", "Example App.png"])
    }

    @Test("A file already in the destination is kept")
    func existingDestination() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let existing = dir.appendingPathComponent("Shot.png")
        try Data("mine".utf8).write(to: existing)
        let saved = try CaptureFilePublisher.save(.data(Data("new".utf8)), into: dir, named: "Shot.png")
        #expect(saved.lastPathComponent == "Shot 2.png")
        #expect(try Data(contentsOf: existing) == Data("mine".utf8))
    }

    @Test("Names the volume treats as equal (case, Unicode) do not replace each other")
    func volumeEquality() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let probe = dir.appendingPathComponent("Probe")
        try Data().write(to: probe)
        let caseInsensitive = FileManager.default.fileExists(atPath: dir.appendingPathComponent("probe").path)
        try FileManager.default.removeItem(at: probe)
        try #require(caseInsensitive, "volume is case-sensitive")

        let composed = "Caf\u{e9}.png"
        let decomposed = "Cafe\u{301}.png"
        let a = try CaptureFilePublisher.save(.data(Data("a".utf8)), into: dir, named: composed)
        let b = try CaptureFilePublisher.save(.data(Data("b".utf8)), into: dir, named: decomposed)
        let c = try CaptureFilePublisher.save(.data(Data("c".utf8)), into: dir, named: "CAFÉ.PNG")
        #expect(try Data(contentsOf: a) == Data("a".utf8))
        #expect(try Data(contentsOf: b) == Data("b".utf8))
        #expect(try Data(contentsOf: c) == Data("c".utf8))
        #expect(try names(dir).count == 3)
    }

    @Test("A copy taken from a missing file fails and leaves the previous file whole")
    func missingSource() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("Clip.mp4")
        try Data("previous".utf8).write(to: target)
        let missing = dir.appendingPathComponent("gone.mp4")
        #expect(throws: (any Error).self) {
            try CaptureFilePublisher.save(.file(missing, consume: true), replacing: target)
        }
        #expect(try Data(contentsOf: target) == Data("previous".utf8))
        #expect(try names(dir) == ["Clip.mp4"])
    }

    @Test("Replacing a chosen file swaps it whole and consumes the source")
    func replaceConsumesSource() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("Clip.mp4")
        try Data("previous".utf8).write(to: target)
        let source = dir.appendingPathComponent("export.mp4")
        try Data("fresh".utf8).write(to: source)
        try CaptureFilePublisher.save(.file(source, consume: true), replacing: target)
        #expect(try Data(contentsOf: target) == Data("fresh".utf8))
        #expect(try names(dir) == ["Clip.mp4"])
    }

    @Test("Racing saves of one name each keep their own content")
    func racing() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let urls = try await withThrowingTaskGroup(of: URL.self) { group in
            for index in 0..<8 {
                group.addTask {
                    try CaptureFilePublisher.save(.data(Data("c\(index)".utf8)), into: dir, named: "Race.png")
                }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }
        #expect(Set(urls.map(\.lastPathComponent)).count == 8)
        let bodies = try urls.map { try String(contentsOf: $0, encoding: .utf8) }
        #expect(Set(bodies).count == 8)
        #expect(try names(dir).count == 8)
    }

    @Test("Replacing through a link at the chosen path writes the file it names")
    func replaceFollowsLink() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.png")
        try Data("old".utf8).write(to: real)
        let link = dir.appendingPathComponent("shot.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        try CaptureFilePublisher.save(.data(Data("new".utf8)), replacing: link)
        #expect(try Data(contentsOf: real) == Data("new".utf8))
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == real.path)
    }
}
