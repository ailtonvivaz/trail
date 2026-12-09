import Foundation
import Testing
@testable import TrailTools

/// Which FSEvents batches are worth a signal. The kernel stream itself is proven in
/// `FileTreeWatcherTests`; every decision on the paths it reports lives here.
private let root = "/private/var/folders/watch/"

@Suite("Folder watcher relevance")
struct FileTreeWatcherRelevanceTests {
    struct Example: CustomTestStringConvertible, Sendable {
        let name: String
        let paths: [String]
        let relevant: Bool
        var testDescription: String { name }
    }

    @Test("Files", arguments: [
        Example(name: "A file in the folder", paths: [root + "prefs.plist"], relevant: true),
        Example(name: "A file deep inside", paths: [root + "Library/Caches/a.db"], relevant: true),
        Example(name: "A file under the ignored prefix", paths: [root + "tmp/scratch"], relevant: false),
        Example(name: "A file deep under the ignored prefix", paths: [root + "tmp/a/b"], relevant: false),
        Example(name: "The ignored name below the top level", paths: [root + "data/tmp/x"], relevant: true),
        Example(name: "A name that only starts like the prefix", paths: [root + "tmpfile"], relevant: true),
        Example(name: "An ignored and a kept file together", paths: [root + "tmp/x", root + "a"], relevant: true),
        Example(name: "The folder itself moved away", paths: ["/private/var/folders/watch"], relevant: true),
        Example(name: "No paths", paths: [], relevant: false),
    ])
    func files(example: Example) {
        #expect(FileTreeWatcher.isRelevant(example.paths, root: root, depth: .files(ignoring: ["tmp/"])) == example.relevant)
    }

    @Test("Files with nothing ignored: a file under tmp signals")
    func filesNothingIgnored() {
        #expect(FileTreeWatcher.isRelevant([root + "tmp/scratch"], root: root, depth: .files(ignoring: [])))
    }

    @Test("Entries", arguments: [
        Example(name: "An entry came or went (the root changed)", paths: [root], relevant: true),
        Example(name: "A write inside an item (the item changed)", paths: [root + "one.trailcapture"], relevant: false),
        Example(name: "A write deep inside an item", paths: [root + "one.trailcapture/frames"], relevant: false),
        Example(name: "An item and the root together", paths: [root + "one.trailcapture", root], relevant: true),
        Example(name: "The folder itself moved away", paths: ["/private/var/folders/watch"], relevant: true),
        Example(name: "No paths", paths: [], relevant: false),
    ])
    func entries(example: Example) {
        #expect(FileTreeWatcher.isRelevant(example.paths, root: root, depth: .entries) == example.relevant)
    }

    // The root has to be spelled the way FSEvents reports paths, or every path falls outside it
    // and every write signals. FSEvents reports real paths: `/private/var`, not `/var`.
    #if os(macOS)
    @Test("The watched root is the real path, as FSEvents reports it")
    func canonicalRoot() {
        #expect(FileTreeWatcher.canonicalPath(URL(fileURLWithPath: "/var/tmp")) == "/private/var/tmp")
    }
    #endif

    @Test("A folder that does not exist yet keeps its standardized path")
    func canonicalMissingFolder() {
        #expect(FileTreeWatcher.canonicalPath(URL(fileURLWithPath: "/no-such-trail-folder/a/../b")) == "/no-such-trail-folder/b")
    }
}
