import Foundation
import Testing
@testable import TrailDesktop

struct DesktopPhysicalDeviceGuidanceTests {
    @Test(arguments: [
        ("device_untrusted", DesktopDevicePlatform.android, "device_untrusted.android"),
        ("device_untrusted", .iOS, "device_untrusted.ios"),
        ("device_disconnected", .android, "device_disconnected"),
        ("blocked_by_oem", .android, "blocked_by_oem"),
        ("requires_unlock", .android, "requires_unlock"),
        ("screen_off", .iOS, "screen_off"),
        ("developer_mode_disabled", .iOS, "developer_mode_disabled"),
    ])
    func mapsDiagnostic(code: String, platform: DesktopDevicePlatform, key: String) throws {
        let guidance = try #require(DesktopPhysicalDeviceGuidance(code: code, platform: platform))
        #expect(guidance.title.key == "device.unavailable.\(key).title")
        #expect(guidance.detail.key == "device.unavailable.\(key).detail")
    }

    @Test
    func unsupportedVersionTitleCarriesTheDaemonsNumber() throws {
        let ios = try #require(DesktopPhysicalDeviceGuidance(
            code: "os_version_unsupported", platform: .iOS, minimumVersion: 27
        ))
        #expect(ios.title.key == "device.unavailable.os_version_unsupported.ios.title %lld")
        #expect(ios.detail.key == "device.unavailable.os_version_unsupported.ios.detail")
        let android = try #require(DesktopPhysicalDeviceGuidance(
            code: "os_version_unsupported", platform: .android, minimumVersion: 26
        ))
        #expect(android.title.key == "device.unavailable.os_version_unsupported.android.title %@")
        #expect(DesktopPhysicalDeviceGuidance.androidVersionName(sdkLevel: 26) == "8.0")
        #expect(DesktopPhysicalDeviceGuidance.androidVersionName(sdkLevel: 99) == "API 99")
    }

    @Test(arguments: [DesktopDevicePlatform.iOS, .android])
    func unsupportedVersionWithoutANumberSaysANewerVersionIsNeeded(platform: DesktopDevicePlatform) throws {
        let guidance = try #require(DesktopPhysicalDeviceGuidance(code: "os_version_unsupported", platform: platform))
        let name = platform == .iOS ? "ios" : "android"
        #expect(guidance.title.key == "device.unavailable.os_version_unsupported.\(name).title_unversioned")
    }

    @Test
    func unknownAndPlatformMismatchedDiagnosticsHaveNoGuidance() {
        #expect(DesktopPhysicalDeviceGuidance(code: nil, platform: .android) == nil)
        #expect(DesktopPhysicalDeviceGuidance(code: "ddi_missing", platform: .iOS) == nil)
        #expect(DesktopPhysicalDeviceGuidance(code: "developer_mode_disabled", platform: .android) == nil)
        #expect(DesktopPhysicalDeviceGuidance(code: "blocked_by_oem", platform: .iOS) == nil)
    }

    @Test(arguments: [DesktopDeviceState.started, .unavailable, .unknown], [false, true])
    func onlyUnavailablePhysicalDevicesGetGuidance(state: DesktopDeviceState, isPhysical: Bool) {
        let device = DesktopDevice(
            id: "android-device:phone", reference: "phone", platform: .android,
            name: "Phone", runtime: nil, state: state, readiness: .notProbed,
            diagnosticCode: "device_untrusted", isPhysical: isPhysical
        )
        #expect((DesktopPhysicalDeviceGuidance(device: device) != nil) ==
            (isPhysical && state != .started))
    }

    @Test
    func androidUntrustedHasUSBDebuggingSteps() throws {
        let strings = try guidanceCatalog()
        let detail = try catalogValue(strings, "device.unavailable.device_untrusted.android.detail", "en")
        #expect(detail.contains("USB debugging"))
        #expect(detail.contains("Always allow from this computer"))
    }

    @Test
    func iOSUntrustedAsksToTrust() throws {
        let strings = try guidanceCatalog()
        let detail = try catalogValue(strings, "device.unavailable.device_untrusted.ios.detail", "en")
        #expect(detail.contains("Trust"))
    }

    @Test
    func unknownCodeHasNoGuidance() {
        #expect(DesktopPhysicalDeviceGuidance(code: "something_new", platform: .android) == nil)
        #expect(DesktopPhysicalDeviceGuidance(code: "something_new", platform: .iOS) == nil)
    }

    @Test
    func everyVersionedTitleHasCatalogKeys() throws {
        let strings = try guidanceCatalog()
        for (platform, key) in [(DesktopDevicePlatform.iOS, "ios"), (.android, "android")] {
            let guidance = try #require(DesktopPhysicalDeviceGuidance(
                code: "os_version_unsupported", platform: platform, minimumVersion: 27
            ))
            for locale in ["en", "pt-BR", "zh-Hans"] {
                let versioned = try catalogValue(strings, guidance.title.key, locale)
                let unversioned = try catalogValue(
                    strings, "device.unavailable.os_version_unsupported.\(key).title_unversioned", locale
                )
                #expect(!versioned.isEmpty && !unversioned.isEmpty)
            }
        }
    }

    @Test
    func everyCodeHasCatalogKeys() throws {
        let strings = try guidanceCatalog()
        let cases: [(String, DesktopDevicePlatform)] = [
            ("device_untrusted", .android), ("device_untrusted", .iOS),
            ("device_disconnected", .android), ("blocked_by_oem", .android),
            ("requires_unlock", .android), ("screen_off", .iOS), ("developer_mode_disabled", .iOS),
        ]
        for (code, platform) in cases {
            let guidance = try #require(DesktopPhysicalDeviceGuidance(code: code, platform: platform))
            for key in [guidance.title.key, guidance.detail.key] {
                for locale in ["en", "pt-BR", "zh-Hans"] {
                    let value = try catalogValue(strings, key, locale)
                    #expect(!value.isEmpty, "\(key) empty in \(locale)")
                }
            }
        }
    }
}

private func guidanceCatalog() throws -> [String: Any] {
    let sourceFile = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Resources/Localizable.xcstrings")
    let root = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: sourceFile)) as? [String: Any])
    return try #require(root["strings"] as? [String: Any])
}

private func catalogValue(_ strings: [String: Any], _ key: String, _ locale: String) throws -> String {
    let entry = try #require(strings[key] as? [String: Any], "Missing key \(key)")
    let localizations = try #require(entry["localizations"] as? [String: Any])
    let localization = try #require(localizations[locale] as? [String: Any], "Missing \(locale): \(key)")
    let unit = try #require(localization["stringUnit"] as? [String: Any])
    return try #require(unit["value"] as? String)
}
