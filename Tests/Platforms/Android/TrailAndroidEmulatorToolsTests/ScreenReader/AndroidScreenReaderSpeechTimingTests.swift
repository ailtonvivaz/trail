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

    @Test("the voice can begin playing after TalkBack requested a phrase")
    func spokenToTheEnd() throws {
        let entries = try Self.entries("""
            [{"mark":1,"kind":"utterance","text":"Save, button","timeMs":1700000000250,\
            "interrupted":false,"startTimeMs":1700000000500,"endTimeMs":1700000001100}]
            """)
        let utterance = try #require(AndroidEmulatorToolsProvider.utterances(entries).first)
        #expect(utterance.timestamp == Date(timeIntervalSince1970: 1_700_000_000.25))
        #expect(utterance.startedAt == Date(timeIntervalSince1970: 1_700_000_000.5))
        #expect(utterance.endedAt == Date(timeIntervalSince1970: 1_700_000_001.1))
        #expect(utterance.interrupted == false)
        #expect(utterance.isSettled)
    }

    @Test("a phrase still being said has begun but has no end")
    func stillSpeaking() throws {
        let entries = try Self.entries("""
            [{"mark":2,"kind":"utterance","text":"Settings","timeMs":1700000000000,"startTimeMs":1700000000000}]
            """)
        let utterance = try #require(AndroidEmulatorToolsProvider.utterances(entries).first)
        #expect(utterance.startedAt == Date(timeIntervalSince1970: 1_700_000_000))
        #expect(utterance.endedAt == nil)
        #expect(utterance.interrupted == nil)
        #expect(!utterance.isSettled)
    }

    @Test("a phrase dropped in the queue has no playback times")
    func dropped() throws {
        let entries = try Self.entries("""
            [{"mark":2,"kind":"utterance","text":"Settings","timeMs":200,"interrupted":true}]
            """)
        let phrase = try #require(AndroidEmulatorToolsProvider.utterances(entries).first)
        #expect(phrase.startedAt == nil && phrase.endedAt == nil)
        #expect(phrase.isSettled)
    }

    @Test("a cut hint followed by a new group waits for the replacement to finish")
    func replacement() throws {
        let entries = try Self.entries("""
            [{"mark":45,"kind":"utterance","text":"Hint","timeMs":100,"group":"a","interrupted":true},
             {"mark":46,"kind":"utterance","text":"Item","timeMs":300,"group":"b","interrupted":false},
             {"mark":47,"kind":"utterance","text":"Button","timeMs":600,"group":"b"}]
            """)
        #expect(AndroidEmulatorToolsProvider.feedback(entries) == .speaking)
        #expect(AndroidEmulatorToolsProvider.feedback(Array(entries.prefix(2))) == .ended(46))
    }

    @Test("a later group does not extend a complete receipt")
    func followingGroup() throws {
        let entries = try Self.entries("""
            [{"mark":1,"kind":"utterance","text":"Item","timeMs":100,"group":"a","interrupted":false},
             {"mark":2,"kind":"utterance","text":"Hint","timeMs":300,"group":"b"}]
            """)
        #expect(AndroidEmulatorToolsProvider.feedback(entries) == .followedByAnotherGroup)
    }
}
