import Foundation
import Testing
@testable import TrailClient

struct TrailTextFileTests {
    func temporaryFile(_ data: Data, name: String = "file.trail") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    func failure(_ url: URL, label: String = "file.trail", maximumBytes: Int = TrailTextFile.maximumBytes) -> String? {
        do {
            _ = try TrailTextFile.read(url, label: label, maximumBytes: maximumBytes)
            return nil
        } catch let failure as TrailTextFile.Failure {
            return failure.message
        } catch {
            return "\(error)"
        }
    }

    @Test("A small UTF-8 file reads back as text")
    func readsText() throws {
        let url = try temporaryFile(Data("name: pão\n".utf8))
        #expect(try TrailTextFile.read(url, label: "file.trail") == "name: pão\n")
    }

    @Test("Invalid UTF-8 names the line and column of the first bad byte")
    func invalidUTF8() throws {
        var data = Data("name: S\napp: ã".utf8)
        data.append(0xFF)
        let url = try temporaryFile(data)
        #expect(failure(url) == "file.trail:2:7: The file is not valid UTF-8 text.")
    }

    @Test("A directory, a missing file and an empty path are refused with a message")
    func notAFile() throws {
        let directory = try temporaryFile(Data()).deletingLastPathComponent()
        #expect(failure(directory) == "file.trail is not a regular file.")
        #expect(failure(directory.appendingPathComponent("missing.trail")) != nil)
        #expect(failure(URL(fileURLWithPath: ""), label: "") == "The file path is empty.")
    }

    @Test("A file over the limit is refused before it is read")
    func tooLarge() throws {
        let url = try temporaryFile(Data(count: 11))
        #expect(failure(url, maximumBytes: 10) == "file.trail is 11 bytes; the limit is 10 bytes.")
    }

    @Test("A symlink reads as the file it points to")
    func symlink() throws {
        let url = try temporaryFile(Data("name: S\n".utf8))
        let link = url.deletingLastPathComponent().appendingPathComponent("link.trail")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(try TrailTextFile.read(link, label: "link.trail") == "name: S\n")
    }
}
