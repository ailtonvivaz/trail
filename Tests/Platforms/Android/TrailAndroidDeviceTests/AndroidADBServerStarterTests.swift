import Foundation
import Testing

@testable import TrailAndroidDevice

@Suite("Who started the adb server")
struct AndroidADBServerStarterTests {
    private let started = Date(timeIntervalSince1970: 1_000)
    private var me: AndroidProcessIdentity { AndroidProcessIdentity(pid: 10, startedAt: started) }

    private func record(server: Int32 = 500, starter: AndroidProcessIdentity) -> AndroidADBServerRecord {
        AndroidADBServerRecord(serverPID: server, starter: starter)
    }

    @Test("no record means another program started the server")
    func noRecord() {
        #expect(AndroidADBServerStarter.classify(record: nil, listeningPID: 500, me: me, isAlive: { _ in true })
            == .otherProgram)
    }

    @Test("a record of another server process means another program restarted it since")
    func recordOfAnotherServer() {
        let record = record(server: 400, starter: me)
        #expect(AndroidADBServerStarter.classify(record: record, listeningPID: 500, me: me, isAlive: { _ in true })
            == .otherProgram)
    }

    @Test("nothing listening is not anyone's server")
    func nothingListening() {
        #expect(AndroidADBServerStarter.classify(record: record(starter: me), listeningPID: nil, me: me,
                                                 isAlive: { _ in true }) == .otherProgram)
    }

    @Test("this daemon started the server that listens")
    func thisTrail() {
        #expect(AndroidADBServerStarter.classify(record: record(starter: me), listeningPID: 500, me: me,
                                                 isAlive: { _ in true }) == .thisTrail)
    }

    @Test("a Trail daemon that started it and is still running is another Trail")
    func otherTrailAlive() {
        let other = AndroidProcessIdentity(pid: 20, startedAt: started)
        #expect(AndroidADBServerStarter.classify(record: record(starter: other), listeningPID: 500, me: me,
                                                 isAlive: { $0 == other }) == .otherTrail)
    }

    @Test("a Trail daemon that started it and quit leaves a server Trail may restart")
    func trailGone() {
        let other = AndroidProcessIdentity(pid: 20, startedAt: started)
        #expect(AndroidADBServerStarter.classify(record: record(starter: other), listeningPID: 500, me: me,
                                                 isAlive: { _ in false }) == .trailGone)
    }

    @Test("the starter's PID reused by another process still counts as gone")
    func reusedPID() {
        let other = AndroidProcessIdentity(pid: 20, startedAt: started)
        let reused = AndroidProcessIdentity(pid: 20, startedAt: started.addingTimeInterval(60))
        #expect(AndroidADBServerStarter.classify(record: record(starter: other), listeningPID: 500, me: me,
                                                 isAlive: { $0 == reused }) == .trailGone)
    }

    @Test("the record survives a round trip through its file")
    func recordFileRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("adb-record-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AndroidADBServerRecordStore(file: directory.appendingPathComponent("adb-server.json"))
        #expect(store.read() == nil)
        let written = record(starter: me)
        try store.write(written)
        #expect(store.read() == written)
    }
}
