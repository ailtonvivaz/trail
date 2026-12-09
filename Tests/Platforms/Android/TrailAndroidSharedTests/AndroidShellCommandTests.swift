import Foundation
import Testing

@testable import TrailAndroidShared

@Suite("Android shell command quoting")
struct AndroidShellCommandTests {
    @Test("quote wraps in single quotes, escapes inner quotes and keeps the empty string a word")
    func quoting() {
        #expect(AndroidShell.quote("abc") == "'abc'")
        #expect(AndroidShell.quote("it's") == "'it'\\''s'")
        #expect(AndroidShell.quote("") == "''")
        #expect(AndroidShell.quote("a b") == "'a b'")
    }

    @Test("quoteUnlessPlain leaves package names and PINs alone, quotes anything a shell reads")
    func plainWords() {
        #expect(AndroidShell.quoteUnlessPlain("com.example.App") == "com.example.App")
        #expect(AndroidShell.quoteUnlessPlain("2580") == "2580")
        #expect(AndroidShell.quoteUnlessPlain("") == "''")
        for hostile in ["a&b", "a;b", "$(id)", "`id`", "a'b", "a b", "a#b", "a?b", "a*b", "a|b", "~", "a\nb", "é"] {
            #expect(AndroidShell.quoteUnlessPlain(hostile) == AndroidShell.quote(hostile), "\(hostile)")
        }
    }

    @Test("Only a string literal is trusted; a String variable becomes a quoted value")
    func wordsAndArguments() {
        let url = "sample://x?a=1&b=2"
        let command = AndroidShellCommand("am", "start", "-d", .value(url), .value("com.example.App"))
        #expect(command.adbArguments == ["shell", "am", "start", "-d", "'sample://x?a=1&b=2'", "com.example.App"])
        #expect(command.script == "am start -d 'sample://x?a=1&b=2' com.example.App")
    }

    @Test("Every hostile value comes back from a real shell as one intact token")
    func shellReadsOneToken() throws {
        let values = [
            "https://example.com/a?x=1&y=2", "a;touch /tmp/trail-pwned", "$(touch /tmp/trail-pwned)",
            "`touch /tmp/trail-pwned`", "it's \"quoted\"", "sample://p#frag", "a%20b c", "", "'", "''",
            "back\\slash", "*", "line\nbreak", "~/x", "a|b>c<d",
        ]
        for value in values {
            let word = AndroidShellCommand.Word.value(value).rendered
            #expect(try Self.shellRoundTrip(word) == value, "\(value.debugDescription)")
        }
        #expect(!FileManager.default.fileExists(atPath: "/tmp/trail-pwned"))
    }

    /// Runs `printf %s <word>` in /bin/sh and returns what the shell made of the word.
    static func shellRoundTrip(_ word: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf %s " + word]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }
}
