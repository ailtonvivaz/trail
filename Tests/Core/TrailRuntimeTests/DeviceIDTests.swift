import Testing
@testable import TrailRuntime

struct DeviceIDTests {
    struct ValidCase: Sendable, CustomTestStringConvertible {
        let namespace: DeviceNamespace
        let native: String
        let expected: String

        var testDescription: String { expected }
    }

    @Test(
        "Device IDs round-trip in canonical form",
        arguments: [
            ValidCase(
                namespace: .iOSSimulator,
                native: "11111111-2222-3333-4444-555555555555",
                expected: "ios-simulator:11111111-2222-3333-4444-555555555555"
            ),
            ValidCase(
                namespace: .androidEmulator,
                native: "serial:with spaces/and-ç",
                expected: "android-emulator:serial%3Awith%20spaces%2Fand-%C3%A7"
            ),
        ]
    )
    func roundTrip(_ testCase: ValidCase) throws {
        let created = try DeviceID(
            namespace: testCase.namespace,
            nativeIdentifier: testCase.native
        )
        let parsed = try DeviceID(validating: testCase.expected)

        #expect(created.rawValue == testCase.expected)
        #expect(parsed == created)
        #expect(parsed.nativeIdentifier == testCase.native)
    }

    @Test(
        "Malformed or non-canonical IDs are rejected",
        arguments: [
            "missing-separator",
            "unknown:value",
            "ios-simulator:",
            "ios-simulator:raw space",
            "ios-simulator:%zz",
            "ios-simulator:%2f",
            "ios-simulator:%FF",
        ]
    )
    func rejectsInvalidValues(_ value: String) {
        #expect(throws: TrailError.self) {
            try DeviceID(validating: value)
        }
        #expect(DeviceID(rawValue: value) == nil)
    }
}
