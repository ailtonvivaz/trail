import Testing
@testable import TrailAndroidShared

/// R5: TalkBack's speech rate is Android's `tts_default_rate` (percent, 100 normal).
@Suite("Android speech rate setting")
struct AndroidSpeechRateSettingTests {
    @Test("An unset or unreadable setting is the normal rate")
    func unsetIsNormal() {
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "null\n") == 100)
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "") == 100)
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "0") == 100)
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "200\r\n") == 200)
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "800") == 600)
        #expect(AndroidSpeechRateSetting.rate(shellOutput: "5") == 10)
    }

    @Test("A write stays inside Android's own slider")
    func writeIsClamped() {
        #expect(AndroidSpeechRateSetting.writeScript(150) == "settings put secure tts_default_rate 150")
        #expect(AndroidSpeechRateSetting.writeScript(1) == "settings put secure tts_default_rate 10")
        #expect(AndroidSpeechRateSetting.writeScript(9_000) == "settings put secure tts_default_rate 600")
    }
}
