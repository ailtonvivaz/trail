import Foundation
import Testing
import TrailRuntime
@testable import TrailAndroidShared

/// What Trail turned on is put back when the daemon stops, or on the next
/// acquisition when the daemon died; a Session that only retires for idleness keeps it.
@Suite("Android TalkBack restore")
struct AndroidTalkBackRestoreTests {
    private static let deviceID = try! DeviceID(namespace: .androidEmulator, nativeIdentifier: "Restore_AVD")
    private static let original = AndroidTalkBackSettings(
        enabledAccessibilityServices: "com.example/.Service",
        accessibilityEnabled: "1",
        defaultSpeechEngine: "com.google.android.tts"
    )

    @Test(
        "Each moment restores only its own records and drops them",
        arguments: [
            (moment: AndroidTalkBackRestoreMoment.acquisition, ownRecord: false, restores: true),
            (moment: .acquisition, ownRecord: true, restores: false),
            (moment: .runtimeShutdown, ownRecord: true, restores: true),
            (moment: .runtimeShutdown, ownRecord: false, restores: false),
        ]
    )
    func momentScope(moment: AndroidTalkBackRestoreMoment, ownRecord: Bool, restores: Bool) async throws {
        let files = try Self.files()
        let owner = ownRecord ? AndroidTalkBackRestoreFiles.processOwner : "dead-daemon"
        try files.save(AndroidTalkBackRestoreRecord(settings: Self.original, owner: owner), for: Self.deviceID)
        let connection = FakeTalkBackConnection()

        let restored = await connection.restoreTalkBack(moment, deviceID: Self.deviceID, files: files)

        #expect(restored == restores)
        #expect(await connection.applied == (restores ? [Self.original] : []))
        #expect((try files.load(Self.deviceID) == nil) == restores)
    }

    @Test("A failed write keeps the record for the next chance")
    func failureKeepsRecord() async throws {
        let files = try Self.files()
        try files.save(AndroidTalkBackRestoreRecord(settings: Self.original, owner: "dead-daemon"), for: Self.deviceID)
        let connection = FakeTalkBackConnection(failApply: true)

        let restored = await connection.restoreTalkBack(.acquisition, deviceID: Self.deviceID, files: files)

        #expect(!restored)
        #expect(try files.load(Self.deviceID)?.settings == Self.original)
    }

    @Test("No record restores nothing")
    func noRecord() async throws {
        let connection = FakeTalkBackConnection()
        #expect(!(await connection.restoreTalkBack(.runtimeShutdown, deviceID: Self.deviceID, files: try Self.files())))
        #expect(await connection.applied.isEmpty)
    }

    @Test("A record round-trips with its owner, nil settings included")
    func roundTrip() throws {
        let files = try Self.files()
        let settings = AndroidTalkBackSettings(
            enabledAccessibilityServices: nil,
            accessibilityEnabled: "0",
            defaultSpeechEngine: nil,
            speechVolume: .original(nil)
        )
        try files.save(AndroidTalkBackRestoreRecord(settings: settings), for: Self.deviceID)
        let record = try #require(try files.load(Self.deviceID))
        #expect(record.settings == settings)
        #expect(record.owner == AndroidTalkBackRestoreFiles.processOwner)
    }

    private static func files() throws -> AndroidTalkBackRestoreFiles {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("talkback-restore-\(UUID().uuidString)", isDirectory: true)
        return AndroidTalkBackRestoreFiles(dataDirectory: directory)
    }
}

private actor FakeTalkBackConnection: AndroidScreenReaderConnection {
    private(set) var applied: [AndroidTalkBackSettings] = []
    private let failApply: Bool

    init(failApply: Bool = false) {
        self.failApply = failApply
    }

    func ping() async throws {}
    func shutdown() async -> SessionTeardownReport { SessionTeardownReport(resourceAbsenceProven: true) }

    func talkBackObservationNow() async throws -> AndroidTalkBackObservation {
        AndroidTalkBackObservation(installedVariants: [.google], enabledVariant: nil, exploresTouch: false)
    }

    func talkBackSettings() async throws -> AndroidTalkBackSettings {
        AndroidTalkBackSettings(enabledAccessibilityServices: nil, accessibilityEnabled: nil, defaultSpeechEngine: nil)
    }

    func prepareTalkBack(_: AndroidTalkBackVariant) async throws {}

    func talkBackVersionName(_: AndroidTalkBackVariant) async throws -> String? { nil }

    func applyTalkBackSettings(_ settings: AndroidTalkBackSettings) async throws {
        if failApply {
            throw TrailError(code: .hostTransportUnavailable, message: "adb did not answer")
        }
        applied.append(settings)
    }

    func sendTalkBackShortcut(_: AndroidTalkBackShortcut) async throws {}
    func speechRateSetting() async throws -> Int { AndroidSpeechRateSetting.normal }
    func setSpeechRateSetting(_: Int) async throws {}
    func talkBackMoveCursor(to _: NormalizedPoint) async throws -> AndroidTalkBackCursorMove { .finger }
    func talkBackTwoFingerSwipe(from _: NormalizedPoint, to _: NormalizedPoint) async throws {}
    func sendSystemBack() async throws {}
}
