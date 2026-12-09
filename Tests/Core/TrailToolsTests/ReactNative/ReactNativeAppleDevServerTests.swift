import Foundation
import Testing

@testable import TrailTools

@Suite("React Native dev server from an Apple app's preferences")
struct ReactNativeAppleDevServerTests {
    private func plist(_ defaults: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: defaults, format: .binary, options: 0)
    }

    @Test("Expo's dev launcher: the dev server opened last, as the iPhone stored it live")
    func expoRecentlyOpened() throws {
        let data = try plist([
            "EXDevLauncherTryToLaunchLastBundle": false,
            "expo.devlauncher.recentlyopenedapps": [
                "http://192.0.2.104:8081": [
                    "isEASUpdate": false, "name": "Trail Sample", "timestamp": 1_795_892_457_544,
                    "url": "http://192.0.2.104:8081",
                ],
                "http://192.0.2.104:8090": [
                    "isEASUpdate": false, "name": "Trail Sample", "timestamp": 1_795_000_000_000,
                    "url": "http://192.0.2.104:8090",
                ],
            ],
        ])
        #expect(ReactNativeAppleDevServer.port(preferences: data) == 8081)
    }

    @Test("RCT_jsLocation wins; a host alone is Metro's default port")
    func jsLocation() throws {
        #expect(ReactNativeAppleDevServer.port(preferences: try plist([
            "RCT_jsLocation": "192.168.0.4:8082",
            "expo.devlauncher.recentlyopenedapps": ["http://x:8081": ["url": "http://x:8081", "timestamp": 1]],
        ])) == 8082)
        #expect(ReactNativeAppleDevServer.port(preferences: try plist(["RCT_jsLocation": "192.168.0.4"])) == 8081)
    }

    @Test("Preferences that name no dev server, or are not a property list, give nil")
    func nothingNamed() throws {
        #expect(ReactNativeAppleDevServer.port(preferences: try plist(["RCTDevMenu": ["shakeToShow": true]])) == nil)
        #expect(ReactNativeAppleDevServer.port(preferences: try plist(["RCT_jsLocation": " "])) == nil)
        #expect(ReactNativeAppleDevServer.port(preferences: Data("not a plist".utf8)) == nil)
    }
}
