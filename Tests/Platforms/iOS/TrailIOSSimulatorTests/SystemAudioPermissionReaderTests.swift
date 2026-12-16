import Foundation
import Testing
import TrailRuntime
@testable import TrailIOSSimulator

@Suite("System Audio Recording permission")
struct SystemAudioPermissionReaderTests {
    @Test("what macOS has on record, and nothing for a value Trail does not know", arguments: [
        (0, .granted), (1, .denied), (2, .notDetermined), (3, nil), (-1, nil),
    ] as [(Int32, SystemAudioPermission?)])
    func preflightValues(value: Int32, expected: SystemAudioPermission?) {
        #expect(SystemAudioPermissionReader.permission(preflight: value) == expected)
    }

    // A tap without the permission runs and delivers zeros: a silent track was saved as the device's sound.
    @Test("a recording with no sound is a refusal only when macOS has not granted the permission", arguments: [
        (false, .notDetermined, true), (false, .denied, true),
        (false, .granted, false), (false, nil, false),
        (true, .notDetermined, false), (true, .denied, false), (true, .granted, false), (true, nil, false),
    ] as [(Bool, SystemAudioPermission?, Bool)])
    func refusal(heardSound: Bool, onRecord: SystemAudioPermission?, expected: Bool) {
        #expect(SystemAudioTapEvidence.isRefusal(heardSound: heardSound, onRecord: onRecord) == expected)
    }

    @Test("sound proves the permission; silence only repeats what macOS has on record", arguments: [
        (true, .notDetermined, .granted), (true, nil, .granted),
        (false, .notDetermined, .notDetermined), (false, .granted, .granted), (false, nil, nil),
    ] as [(Bool, SystemAudioPermission?, SystemAudioPermission?)])
    func provedPermission(heardSound: Bool, onRecord: SystemAudioPermission?, expected: SystemAudioPermission?) {
        #expect(SystemAudioTapEvidence.permission(heardSound: heardSound, onRecord: onRecord) == expected)
    }

    @Test("a block has sound when any sample is not zero")
    func soundInBlock() {
        let silent: [Float] = [0, -0.0, 0, 0]
        let faint: [Float] = [0, 0, 0.000_01, 0]
        #expect(!SystemAudioTapEvidence.hasSound(silent.withUnsafeBytes { Data($0) }, format: .float32))
        #expect(SystemAudioTapEvidence.hasSound(faint.withUnsafeBytes { Data($0) }, format: .float32))
        #expect(!SystemAudioTapEvidence.hasSound(Data(count: 8), format: .int16))
        #expect(SystemAudioTapEvidence.hasSound(Data([0, 0, 1, 0]), format: .int16))
        #expect(!SystemAudioTapEvidence.hasSound(Data(), format: .float32))
    }
}
