import Foundation
import Testing
import TrailAndroidEmulatorTools
import TrailAndroidShared
import TrailAndroidToolsShared
import TrailTools

/// Trail's speech engine is TalkBack's voice: the Runner's journal says when each phrase began and
/// when the voice stopped it, and the utterance carries both.
@Suite("Android screen reader speech timing")
struct AndroidScreenReaderSpeechTimingTests {
    private static func entries(_ json: String) throws -> [AndroidRunnerScreenReaderEvents.Entry] {
        try JSONDecoder().decode([AndroidRunnerScreenReaderEvents.Entry].self, from: Data(json.utf8))
    }

    @Test("a phrase said to its end begins at its time and ends when the voice stopped")
    func spokenToTheEnd() throws {
        let entries = try Self.entries("""
            [{"mark":1,"kind":"utterance","text":"Save, button","timeMs":1700000000250,\
            "interrupted":false,"endTimeMs":1700000001100}]
            """)
        let utterance = try #require(AndroidEmulatorToolsProvider.utterances(entries).first)
        #expect(utterance.startedAt == Date(timeIntervalSince1970: 1_700_000_000.25))
        #expect(utterance.endedAt == Date(timeIntervalSince1970: 1_700_000_001.1))
        #expect(utterance.interrupted == false)
        #expect(utterance.isSettled)
    }

    @Test("a phrase still being said has begun but has no end")
    func stillSpeaking() throws {
        let entries = try Self.entries("""
            [{"mark":2,"kind":"utterance","text":"Settings","timeMs":1700000000000}]
            """)
        let utterance = try #require(AndroidEmulatorToolsProvider.utterances(entries).first)
        #expect(utterance.startedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(utterance.endedAt == nil)
        #expect(utterance.interrupted == nil)
        #expect(!utterance.isSettled)
    }
}
