import Testing
@testable import TrailCommandLine

@Suite("Trail Clipboard CLI")
struct TrailClipboardCommandTests {
    @Test("Clipboard read and write expose explicit device, JSON and stdin options")
    func commandSurface() async throws {
        let read = try await TrailCommand.asyncParseAsRoot([
            "clipboard", "read", "--device", "ios:one", "--json",
        ])
        let parsedRead = try #require(read as? ClipboardCommand.Read)
        #expect(parsedRead.device == "ios:one")
        #expect(parsedRead.json)

        let write = try await TrailCommand.asyncParseAsRoot([
            "clipboard", "write", "olá 日本 🎉", "--device", "ios:one",
        ])
        let parsedWrite = try #require(write as? ClipboardCommand.Write)
        #expect(parsedWrite.text == "olá 日本 🎉")
        #expect(!parsedWrite.stdin)

        let stdin = try await TrailCommand.asyncParseAsRoot([
            "clipboard", "write", "--stdin", "--json",
        ])
        let parsedStdin = try #require(stdin as? ClipboardCommand.Write)
        #expect(parsedStdin.text == nil)
        #expect(parsedStdin.stdin)
        #expect(parsedStdin.json)
    }
}
