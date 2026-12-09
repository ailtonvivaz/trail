import Testing
import TrailIOSShared
@testable import TrailIOSSimulatorTools

struct IOSLogBackfillParserLaunchctlTests {
    @Test("Application PID parsing requires an exact UIKitApplication label and a positive PID")
    func parsesOnlyExactPositiveApplicationProcessIDs() {
        let output = """
        99153\t0\tUIKitApplication:com.example.correct[abc][rb-legacy]
        0\t0\tUIKitApplication:com.example.zero[abc][rb-legacy]
        -11\t0\tUIKitApplication:com.example.negative[abc][rb-legacy]
        123\t0\tUIKitApplication:com.example.correctSuffix[abc][rb-legacy]
        456\t0\tUIKitApplication:com.acme.app+beta[abc][rb-legacy]
        """

        #expect(
            IOSLogBackfillParser.applicationProcessID(
                in: output,
                applicationID: "com.example.correct"
            ) == 99153
        )
        #expect(
            IOSLogBackfillParser.applicationProcessID(
                in: output,
                applicationID: "com.example.zero"
            ) == nil
        )
        #expect(
            IOSLogBackfillParser.applicationProcessID(
                in: output,
                applicationID: "com.example.negative"
            ) == nil
        )
        #expect(
            IOSLogBackfillParser.applicationProcessID(
                in: output,
                applicationID: "com.example.correctSuffix"
            ) == 123
        )
        #expect(
            IOSLogBackfillParser.applicationProcessID(
                in: output,
                applicationID: "com.acme.app+beta"
            ) == 456
        )
    }
}
