import Foundation

@testable import TrailIOSDevice

/// Raw DTX frames recorded from a real iPhone.
struct RemoteAXFixture {
    struct Entry: Decodable {
        let n: Int
        let dir: String
        let file: String
        let selector: String
        let step: String
        let bytes: Int
        let fragment: Int?
        let fragments: Int?
    }

    private struct Index: Decodable { let frames: [Entry] }

    let entries: [Entry]
    let directory: URL

    init(_ name: String) throws {
        directory = Bundle.module.url(forResource: "Fixtures", withExtension: nil)!
            .appendingPathComponent("RemoteAX").appendingPathComponent(name)
        entries = try JSONDecoder().decode(Index.self, from: Data(contentsOf: directory.appendingPathComponent("index.json")))
            .frames
    }

    func bytes(_ entry: Entry) throws -> Data { try Data(contentsOf: directory.appendingPathComponent(entry.file)) }

    func entries(direction: String) -> [Entry] { entries.filter { $0.dir == direction } }
}
